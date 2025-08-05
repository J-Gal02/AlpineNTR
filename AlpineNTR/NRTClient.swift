import SwiftUI
import Network
import Combine
import Darwin

#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Cross-Platform Image Type

#if os(iOS) || os(tvOS)
typealias PlatformImage = UIImage
#elseif os(macOS)
typealias PlatformImage = NSImage
#endif

// MARK: - NTR Protocol Models

struct NTRPacketHeader {
    let frameId: UInt8
    let isLastPacket: Bool
    let screen: UInt8  // 0 = bottom screen, 1 = top screen (from lower 4 bits of flags)
    let packetNumber: UInt8
    
    init(frameId: UInt8, isLastPacket: Bool, screen: UInt8, packetNumber: UInt8) {
        self.frameId = frameId
        self.isLastPacket = isLastPacket
        self.screen = screen
        self.packetNumber = packetNumber
    }
    
    init(from data: Data) {
        guard data.count >= 4 else {
            // Fallback values
            frameId = 0
            isLastPacket = false
            screen = 0
            packetNumber = 0
            return
        }
        
        let bytes = Array(data.prefix(4))
        
        // Based on cuteNTR implementation:
        // Byte 0: Frame ID
        // Byte 1: Flags (lower 4 bits = screen, upper 4 bits = last packet flag)
        // Byte 2: Unknown/unused
        // Byte 3: Packet number
        
        frameId = bytes[0]
        let flags = bytes[1]
        let screenBits = flags & 0x0F  // Lower 4 bits = screen (0 = bottom, 1 = top)
        let lastPacketBits = flags & 0xF0  // Upper 4 bits = last packet flag
        
        isLastPacket = (lastPacketBits == 0x10)  // 0x10 indicates last packet
        screen = screenBits  // 0 = bottom screen, 1 = top screen
        packetNumber = bytes[3]
    }
}

// MARK: - NTR Client (Observable Object for SwiftUI)

class NTRClient: ObservableObject {
    @Published var connectionStatus: String = "Disconnected"
    @Published var isConnected: Bool = false
    @Published var isStreaming: Bool = false
    @Published var frameRate: Int = 0
    @Published var errorMessage: String = ""
    @Published var currentFrame: PlatformImage?
    @Published var topFrameRate: Int = 0
    @Published var bottomFrameRate: Int = 0
    
    // Display mode enum
    enum DisplayMode: Int, CaseIterable {
        case topOnly = 0
        case bottomOnly = 1
        case sideBySide = 2
        
        var description: String {
            switch self {
            case .topOnly: return "Top Screen Only"
            case .bottomOnly: return "Bottom Screen Only"
            case .sideBySide: return "Side By Side"
            }
        }
    }
    
    @Published var displayMode: DisplayMode = .sideBySide
    
    // Track frames from each screen separately like cuteNTR-OSX
    private var lastTopFrame: PlatformImage?
    private var lastBottomFrame: PlatformImage?
    private var topFrameCounter: Int = 0
    private var bottomFrameCounter: Int = 0
    
    // Track frame timing to prevent alternating issues
    private var lastTopFrameTime: Date = Date()
    private var lastBottomFrameTime: Date = Date()
    
    // Frame buffering to prevent flickering
    private var frameBuffer: [UInt8: PlatformImage] = [:]
    private var frameTimestamps: [UInt8: Date] = [:]
    private let maxFrameAge: TimeInterval = 0.5 // 500ms
    
    // Frame synchronization
    private var lastProcessedFrameId: UInt8 = 0
    private var frameSequence: [UInt8] = []
    private let maxFrameSequenceLength = 10
    
    // Connection settings
    @Published var ipAddress: String = "192.168.5.134"
    @Published var quality: Double = 90
    @Published var priorityMode: Int = 1  // 1 = top screen priority
    @Published var priorityFactor: Double = 5
    @Published var qosValue: Double = 20
    @Published var displayScreen: Int = 1  // 1 = top screen, 2 = bottom screen (based on actual 3DS values)
    
    // Track both screens separately like cuteNTR-OSX
    private var effectiveDisplayScreen: Int {
        // Always show all screens - we'll handle them separately
        return 0  // Show all screens
    }
    
    // Network connections
    private var commandConnection: NWConnection?
    private var videoSocket: Int32 = -1
    private let videoQueue = DispatchQueue(label: "ntr.video", qos: .userInteractive)
    

    
    // Frame processing - separate buffers for each screen like cuteNTR-OSX
    private var topFrameBuffer: [UInt8: [UInt8: Data]] = [:]
    private var bottomFrameBuffer: [UInt8: [UInt8: Data]] = [:]
    private var frameCounter = 0
    private var fpsTimer: Timer?
    private var videoTimeoutTimer: Timer?
    private var lastPacketTime: Date = Date()
    private var isVideoReceiving = false
    private var hasDetectedStream = false  // Prevent handshake when stream is detected
    
    init() {
        setupFPSTimer()
    }
    
    deinit {
        disconnect()
    }
    
    // MARK: - Connection Management
    
    func connect() {
        print("🔄 [BUTTON] Connect button pressed - IP: \(ipAddress)")
        connectionStatus = "Connecting..."
        errorMessage = ""
        
        // Create command connection (TCP port 8000)
        let commandEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(ipAddress),
            port: NWEndpoint.Port(8000)
        )
        
        print("🔗 [CONNECTION] Creating TCP connection to \(ipAddress):8000")
        commandConnection = NWConnection(to: commandEndpoint, using: .tcp)
        
        commandConnection?.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                self?.handleCommandConnectionState(state)
            }
        }
        
        print("🚀 [CONNECTION] Starting TCP connection...")
        commandConnection?.start(queue: DispatchQueue.global())
    }
    
    // Reconnect function that checks for existing streams
    func reconnect() {
        print("🔄 [RECONNECT] Reconnect button pressed")
        connectionStatus = "Checking for existing stream..."
        
        // If we're already receiving video, jump straight to streaming
        if isVideoReceiving && videoSocket != -1 {
            print("✅ [RECONNECT] Already receiving video, jumping to streaming...")
            DispatchQueue.main.async {
                self.connectionStatus = "Streaming (already receiving)"
                self.isStreaming = true
                self.hasDetectedStream = true
                self.startVideoTimeoutTimer()
            }
            return
        }
        
        // Check for existing stream first
        checkForExistingStream()
    }
    
    private func handleCommandConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            print("✅ [CONNECTION] TCP connection established successfully")
            
            connectionStatus = "Connected"
            isConnected = true
            
            setupVideoConnection()
            
            // Follow cuteNTR-OSX pattern: only send PidList (no Hello)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                self.sendPidListCommand()
            }
            
        case .failed(let error):
            print("❌ [CONNECTION] TCP connection failed: \(error.localizedDescription)")
            
            connectionStatus = "Connection Failed"
            errorMessage = "Failed to connect: \(error.localizedDescription)"
            
        case .cancelled:
            print("🛑 [CONNECTION] TCP connection cancelled")
            
            connectionStatus = "Disconnected"
            isConnected = false
            isStreaming = false
            
        default:
            print("ℹ️ [CONNECTION] TCP connection state: \(state)")
            break
        }
    }
    
    private func setupVideoConnection() {
        print("🎥 [VIDEO] Setting up UDP video connection on port 8001")
        
        // Only create socket if it doesn't exist
        if videoSocket == -1 {
            // Create UDP socket for video reception
            videoSocket = socket(AF_INET, SOCK_DGRAM, 0)
            if videoSocket == -1 {
                let errorCode = errno
                print("❌ [VIDEO] Failed to create video socket: \(errorCode)")
                DispatchQueue.main.async {
                    self.errorMessage = "Failed to create video socket: \(errorCode)"
                }
                return
            }
            
            // Set socket options
            var reuseAddr: Int32 = 1
            setsockopt(videoSocket, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
            
            // Bind to port 8001
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(8001).bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    bind(videoSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            
            if bindResult == -1 {
                let errorCode = errno
                print("❌ [VIDEO] Failed to bind video socket: \(errorCode) - \(String(cString: strerror(errorCode)))")
                DispatchQueue.main.async {
                    self.errorMessage = "Failed to bind video socket: \(errorCode) - \(String(cString: strerror(errorCode)))"
                }
                close(videoSocket)
                videoSocket = -1
                return
            }
            
            print("✅ [VIDEO] Video socket bound to port 8001 successfully")
            startVideoReceiver()
        } else {
            print("✅ [VIDEO] Video socket already exists, skipping setup")
        }
    }
    

    
    private func startVideoReceiver() {
        isVideoReceiving = true
        
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            
            var buffer = [UInt8](repeating: 0, count: 2048)
            var packetCount = 0
            
            while self.isVideoReceiving {
                let bytesRead = recv(self.videoSocket, &buffer, buffer.count, 0)
                
                if bytesRead > 0 {
                    packetCount += 1
                    let data = Data(buffer.prefix(bytesRead))
                    DispatchQueue.main.async {
                        self.processVideoPacket(data)
                    }
                } else if bytesRead == -1 {
                    if errno != EAGAIN && errno != EWOULDBLOCK {
                        print("Video socket error: \(errno)")
                        break
                    }
                }
                
                // Log packet count every 10 packets
                if packetCount % 10 == 0 && packetCount > 0 {
                    print("📦 [VIDEO] Received \(packetCount) packets so far")
                }
            }
        }
    }
    
    private func sendHelloCommand() {
        guard let connection = commandConnection else { 
            print("❌ [COMMAND] No connection available for Hello command")
            return 
        }
        
        print("👋 [COMMAND] Sending Hello command (command 3)")
        
        // Build Hello packet (command 3)
        var packet = Data()
        
        // Magic number (0x12345678) - 4 bytes
        packet.append(contentsOf: [0x78, 0x56, 0x34, 0x12])
        
        // Sequence number (incremented by 1000) - 4 bytes
        let sequence: UInt32 = 1500
        packet.append(contentsOf: withUnsafeBytes(of: sequence.littleEndian) { Array($0) })
        
        // Type (0) - 4 bytes
        let type: UInt32 = 0
        packet.append(contentsOf: withUnsafeBytes(of: type.littleEndian) { Array($0) })
        
        // Command (3 for Hello) - 4 bytes
        let command: UInt32 = 3
        packet.append(contentsOf: withUnsafeBytes(of: command.littleEndian) { Array($0) })
        
        // Remaining 17 uint32_t values (68 bytes) - all zeros
        let zero: UInt32 = 0
        for _ in 0..<17 {
            packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        }
        
        // Data length (0) - 4 bytes
        packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        
        // Send packet
        print("📤 [COMMAND] Sending Hello packet...")
        connection.send(content: packet, completion: .contentProcessed { error in
            if let error = error {
                print("❌ [COMMAND] Hello command failed: \(error)")
            } else {
                print("✅ [COMMAND] Hello command sent successfully")
            }
        })
    }
    
    private func sendPidListCommand() {
        guard let connection = commandConnection else { 
            print("❌ [COMMAND] No connection available for PidList command")
            return 
        }
        
        print("📋 [COMMAND] Sending PidList command (following cuteNTR-OSX pattern)")
        
        // Build PidList packet (command 5)
        var packet = Data()
        
        // Magic number (0x12345678) - 4 bytes
        packet.append(contentsOf: [0x78, 0x56, 0x34, 0x12])
        
        // Sequence number (incremented by 1000) - 4 bytes
        let sequence: UInt32 = 2000
        packet.append(contentsOf: withUnsafeBytes(of: sequence.littleEndian) { Array($0) })
        
        // Type (0) - 4 bytes
        let type: UInt32 = 0
        packet.append(contentsOf: withUnsafeBytes(of: type.littleEndian) { Array($0) })
        
        // Command (5 for PidList) - 4 bytes
        let command: UInt32 = 5
        packet.append(contentsOf: withUnsafeBytes(of: command.littleEndian) { Array($0) })
        
        // Remaining 17 uint32_t values (68 bytes) - all zeros
        let zero: UInt32 = 0
        for _ in 0..<17 {
            packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        }
        
        // Data length (0) - 4 bytes
        packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        
        // Send packet
        print("📤 [COMMAND] Sending PidList packet...")
        connection.send(content: packet, completion: .contentProcessed { error in
            if let error = error {
                print("❌ [COMMAND] PidList command failed: \(error)")
            } else {
                print("✅ [COMMAND] PidList command sent successfully")
            }
        })
    }
    
    private func buildRemotePlayPacket() -> Data {
        var packet = Data()
        
        // Magic number (0x12345678) - 4 bytes
        packet.append(contentsOf: [0x78, 0x56, 0x34, 0x12])
        
        // Sequence number (incremented by 1000) - 4 bytes
        let sequence: UInt32 = 3000
        packet.append(contentsOf: withUnsafeBytes(of: sequence.littleEndian) { Array($0) })
        
        // Type (0) - 4 bytes
        let type: UInt32 = 0
        packet.append(contentsOf: withUnsafeBytes(of: type.littleEndian) { Array($0) })
        
        // Command (901 for remote play) - 4 bytes
        let command: UInt32 = 901
        packet.append(contentsOf: withUnsafeBytes(of: command.littleEndian) { Array($0) })
        
        // Priority: (mode << 8) | prifact - 4 bytes
        let priority: UInt32 = (UInt32(priorityMode) << 8) | UInt32(priorityFactor)
        packet.append(contentsOf: withUnsafeBytes(of: priority.littleEndian) { Array($0) })
        
        // JPEG quality - 4 bytes
        let jpegQuality: UInt32 = UInt32(quality)
        packet.append(contentsOf: withUnsafeBytes(of: jpegQuality.littleEndian) { Array($0) })
        
        // QoS value (doubled, as in Snickerstream) - 4 bytes
        let qosValueDoubled: UInt32 = UInt32(qosValue * 2)
        packet.append(contentsOf: withUnsafeBytes(of: qosValueDoubled.littleEndian) { Array($0) })
        
        // 13 more uint32_t zeros (52 bytes)
        let zero: UInt32 = 0
        for _ in 0..<13 {
            packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        }
        
        // Data length (0) - 4 bytes
        packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        
        return packet
    }
    
    func initializeRemoteplay() {
        print("🎬 [BUTTON] Start Streaming button pressed - Priority: \(priorityMode), Quality: \(quality)")
        
        // Smart detection: check if video is already streaming
        checkForExistingStream()
    }
    
    private func performRemotePlayInitialization() {
        // Check if we've already detected a stream
        if hasDetectedStream {
            print("⚠️ [REMOTEPLAY] Stream already detected, skipping handshake...")
            return
        }
        
        print("🎬 [REMOTEPLAY] Starting remote play initialization...")
        connectionStatus = "Initializing remote play..."
        
        // Step 1: Connect and send remote play packet
        let remotePlayPacket = buildRemotePlayPacket()
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ipAddress), port: NWEndpoint.Port(8000))
        let connection = NWConnection(to: endpoint, using: .tcp)
        
        print("🔗 [REMOTEPLAY] Connecting to send remote play packet...")
        connection.start(queue: .global())
        
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                print("✅ [REMOTEPLAY] TCP connection ready, sending remote play packet...")
                connection.send(content: remotePlayPacket, completion: .contentProcessed { error in
                    if let error = error {
                        print("❌ [REMOTEPLAY] Failed to send remote play packet: \(error)")
                        DispatchQueue.main.async { self?.connectionStatus = "Failed to send remote play packet" }
                        connection.cancel()
                        return
                    }
                    print("✅ [REMOTEPLAY] Remote play packet sent, disconnecting...")
                    connection.cancel()
                    // Step 2: Wait 3 seconds, then reconnect
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        self?.remotePlayReconnect()
                    }
                })
            case .failed(let error):
                print("❌ [REMOTEPLAY] TCP connection failed: \(error)")
                DispatchQueue.main.async { self?.connectionStatus = "Remote play connection failed" }
            default: break
            }
        }
    }
    
    private func remotePlayReconnect() {
        print("🔄 [REMOTEPLAY] Reconnecting for NTR handshake...")
        connectionStatus = "Reconnecting for NTR handshake..."
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ipAddress), port: NWEndpoint.Port(8000))
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.start(queue: .global())
        
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                print("✅ [REMOTEPLAY] Reconnected, disconnecting immediately (per NTR protocol)...")
                connection.cancel()
                // Step 3: Start streaming after a short delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    print("🎬 [STREAMING] Starting video streaming...")
                    self?.connectionStatus = "Streaming"
                    self?.isStreaming = true
                    self?.startVideoTimeoutTimer()
                }
            case .failed(let error):
                print("❌ [REMOTEPLAY] Reconnect failed: \(error)")
                DispatchQueue.main.async { self?.connectionStatus = "Remote play reconnect failed" }
            default: break
            }
        }
    }
    
    // Smart detection: if we're already receiving video, jump straight to streaming
    private func checkForExistingStream() {
        print("🔍 [SMART] Checking for existing video stream...")
        DispatchQueue.main.async {
            self.connectionStatus = "Checking for existing stream..."
        }
        
        // Check if we already have a video socket - if so, use it for checking
        if videoSocket != -1 {
            print("⚠️ [SMART] Video socket exists, checking if it's receiving data...")
            
            // Use the existing video socket to check for packets
            var buffer = [UInt8](repeating: 0, count: 2048)
            let startTime = Date()
            var packetReceived = false
            
            // Set non-blocking mode on existing socket
            let flags = fcntl(videoSocket, F_GETFL, 0)
            _ = fcntl(videoSocket, F_SETFL, flags | O_NONBLOCK)
            
            DispatchQueue.global(qos: .userInteractive).async {
                while Date().timeIntervalSince(startTime) < 2.0 && !packetReceived {
                    let bytesRead = recv(self.videoSocket, &buffer, buffer.count, 0)
                    if bytesRead > 0 {
                        print("✅ [SMART] Detected existing video stream on existing socket! Jumping to streaming...")
                        packetReceived = true
                        DispatchQueue.main.async {
                            self.connectionStatus = "Streaming (detected existing)"
                            self.isStreaming = true
                            self.hasDetectedStream = true
                            self.startVideoTimeoutTimer()
                            // Make sure video receiver is running
                            if !self.isVideoReceiving {
                                self.startVideoReceiver()
                            }
                        }
                        break
                    } else if bytesRead == -1 {
                        // Handle socket errors
                        if errno != EAGAIN && errno != EWOULDBLOCK {
                            print("❌ [SMART] Socket error during check: \(errno)")
                            break
                        }
                    }
                    usleep(10000) // 10ms delay
                }
                
                if !packetReceived {
                    print("❌ [SMART] No existing stream detected on existing socket, proceeding with remote play initialization...")
                    DispatchQueue.main.async {
                        self.connectionStatus = "No existing stream, initializing..."
                        self.performRemotePlayInitialization()
                    }
                }
            }
            return
        }
        
        // If no existing socket, create a new one for checking
        let checkSocket = socket(AF_INET, SOCK_DGRAM, 0)
        if checkSocket == -1 {
            print("❌ [SMART] Failed to create check socket")
            DispatchQueue.main.async {
                self.connectionStatus = "Failed to create check socket"
            }
            return
        }
        
        // Set socket options
        var reuseAddr: Int32 = 1
        setsockopt(checkSocket, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
        
        // Bind to port 8001
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(8001).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(checkSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        
        if bindResult == -1 {
            let errorCode = errno
            print("❌ [SMART] Failed to bind check socket: \(errorCode)")
            close(checkSocket)
            DispatchQueue.main.async {
                self.connectionStatus = "Failed to bind check socket: \(errorCode)"
            }
            return
        }
        
        // Set non-blocking mode
        let flags = fcntl(checkSocket, F_GETFL, 0)
        _ = fcntl(checkSocket, F_SETFL, flags | O_NONBLOCK)
        
        // Check for packets for 2 seconds
        var buffer = [UInt8](repeating: 0, count: 2048)
        let startTime = Date()
        var packetReceived = false
        
        DispatchQueue.global(qos: .userInteractive).async {
            while Date().timeIntervalSince(startTime) < 2.0 && !packetReceived {
                let bytesRead = recv(checkSocket, &buffer, buffer.count, 0)
                if bytesRead > 0 {
                    print("✅ [SMART] Detected existing video stream! Jumping to streaming...")
                    packetReceived = true
                    DispatchQueue.main.async {
                        self.connectionStatus = "Streaming (detected existing)"
                        self.isStreaming = true
                        self.hasDetectedStream = true  // Mark that we detected a stream
                        self.startVideoTimeoutTimer()
                        // Set up the main video receiver
                        self.setupVideoConnection()
                        // Make sure video receiver is running
                        if !self.isVideoReceiving {
                            self.startVideoReceiver()
                        }
                    }
                    break
                } else if bytesRead == -1 {
                    // Handle socket errors
                    if errno != EAGAIN && errno != EWOULDBLOCK {
                        print("❌ [SMART] Socket error during check: \(errno)")
                        break
                    }
                }
                usleep(10000) // 10ms delay
            }
            
            close(checkSocket)
            
            if !packetReceived {
                print("❌ [SMART] No existing stream detected, proceeding with remote play initialization...")
                DispatchQueue.main.async {
                    self.connectionStatus = "No existing stream, initializing..."
                    self.performRemotePlayInitialization()
                }
            }
        }
        
        // Fallback: if check takes too long, proceed with normal initialization
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if self.connectionStatus == "Checking for existing stream..." {
                print("⏰ [SMART] Check timeout, proceeding with normal initialization...")
                self.connectionStatus = "Check timeout, initializing..."
                self.performRemotePlayInitialization()
            }
        }
    }
    
    private func startVideoTimeoutTimer() {
        videoTimeoutTimer?.invalidate()
        videoTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                let timeSinceLastPacket = Date().timeIntervalSince(self?.lastPacketTime ?? Date())
                if timeSinceLastPacket > 3.0 {
                    self?.errorMessage = "No video packets received. Check 3DS connection and NTR CFW."
                    print("Video timeout - no packets received for \(timeSinceLastPacket) seconds")
                    // If we're not receiving packets, we should try to restart the video receiver
                    if self?.isStreaming == true && self?.isVideoReceiving == false {
                        print("🔄 [TIMEOUT] No video packets, restarting video receiver...")
                        self?.startVideoReceiver()
                    }
                }
            }
        }
    }
    
    private func processVideoPacket(_ data: Data) {
        guard data.count >= 4 else { 
            print("❌ [VIDEO] Received packet too small: \(data.count) bytes")
            return 
        }
        
        lastPacketTime = Date()
        
        // Debug: Print raw header bytes
        let headerBytes = Array(data.prefix(4))
        print("📦 [VIDEO] Raw header: \(headerBytes.map { String(format: "0x%02X", $0) }.joined(separator: " "))")
        
        let header = NTRPacketHeader(from: data)
        let jpegData = data.dropFirst(4)
        
        // Debug: Show the flags breakdown
        let flags = headerBytes[1]
        let screenBits = flags & 0x0F
        let lastPacketBits = flags & 0xF0
        print("🔍 [DEBUG] Flags: 0x\(String(format: "%02X", flags)) (Screen: \(screenBits), LastPacket: 0x\(String(format: "%02X", lastPacketBits)))")
        
        print("📊 [VIDEO] Parsed - Frame: \(header.frameId), Packet: \(header.packetNumber), Screen: \(header.screen), Last: \(header.isLastPacket), Data size: \(jpegData.count)")
        
        // Store packet in separate frame buffers for each screen like cuteNTR-OSX
        if header.screen == 1 {
            // Top screen (1)
            if topFrameBuffer[header.frameId] == nil {
                topFrameBuffer[header.frameId] = [:]
            }
            topFrameBuffer[header.frameId]?[header.packetNumber] = jpegData
            print("📱 [TOP] Stored packet \(header.packetNumber) for frame \(header.frameId)")
        } else if header.screen == 0 {
            // Bottom screen (0)
            if bottomFrameBuffer[header.frameId] == nil {
                bottomFrameBuffer[header.frameId] = [:]
            }
            bottomFrameBuffer[header.frameId]?[header.packetNumber] = jpegData
            print("📱 [BOTTOM] Stored packet \(header.packetNumber) for frame \(header.frameId)")
        } else {
            print("❓ [VIDEO] Unknown screen value: \(header.screen)")
        }
        
        // Check if frame is complete (we have the last packet)
        if header.isLastPacket {
            print("🎯 [VIDEO] Last packet received for frame \(header.frameId) (screen \(header.screen))")
            // Add to frame sequence for synchronization
            addToFrameSequence(frameId: header.frameId)
            // Assemble frame immediately
            assembleAndDisplayFrame(frameId: header.frameId, screen: header.screen)
        }
    }
    
    private func assembleAndDisplayFrame(frameId: UInt8, screen: UInt8) {
        // Get packets from the appropriate buffer based on screen
        let packets: [UInt8: Data]?
        if screen == 1 {
            packets = topFrameBuffer[frameId]
        } else if screen == 0 {
            packets = bottomFrameBuffer[frameId]
        } else {
            print("Unknown screen: \(screen)")
            return
        }
        
        guard let packets = packets else { return }
        
        // Process all frames like cuteNTR-OSX - no filtering
        print("🖼️ [FRAME] Processing frame \(frameId) from screen \(screen) (priority: \(priorityMode))")
        
        let sortedPackets = packets.sorted { $0.key < $1.key }
        var completeJpegData = Data()
        
        print("🔧 [FRAME] Assembling frame \(frameId) with \(sortedPackets.count) packets from screen \(screen)")
        print("📋 [FRAME] Packet numbers: \(sortedPackets.map { $0.key })")
        
        for (_, packetData) in sortedPackets {
            completeJpegData.append(packetData)
        }
        
        // Remove from appropriate buffer
        if screen == 1 {
            topFrameBuffer.removeValue(forKey: frameId)
        } else if screen == 0 {
            bottomFrameBuffer.removeValue(forKey: frameId)
        }
        
        print("📏 [FRAME] Assembling frame \(frameId) with \(sortedPackets.count) packets, total size: \(completeJpegData.count)")
        
        // Check if we have enough data for a valid JPEG
        if completeJpegData.count < 100 {
            print("❌ [FRAME] Frame too small, likely incomplete: \(completeJpegData.count) bytes")
            return
        }
        
        // Check for JPEG header and footer (like cuteNTR)
        let jpegHeader = completeJpegData.prefix(2)
        let jpegFooter = completeJpegData.suffix(2)
        if jpegHeader != Data([0xFF, 0xD8]) || jpegFooter != Data([0xFF, 0xD9]) {
            print("❌ [FRAME] Invalid JPEG format - Header: \(jpegHeader.map { String(format: "0x%02X", $0) }), Footer: \(jpegFooter.map { String(format: "0x%02X", $0) })")
            // Debug: Print first and last 16 bytes to see what we're getting
            let firstBytes = completeJpegData.prefix(16)
            let lastBytes = completeJpegData.suffix(16)
            print("🔍 [FRAME] First 16 bytes: \(firstBytes.map { String(format: "0x%02X", $0) })")
            print("🔍 [FRAME] Last 16 bytes: \(lastBytes.map { String(format: "0x%02X", $0) })")
            return
        }
        
        if let image = PlatformImage(data: completeJpegData) {
            DispatchQueue.main.async {
                // Fix rotation - 3DS screens are typically rotated 90 degrees clockwise
                let rotatedImage = self.fixImageRotation(image)
                
                // Store frame by screen separately like cuteNTR-OSX
                let now = Date()
                if screen == 1 {
                    self.lastTopFrame = rotatedImage
                    self.lastTopFrameTime = now
                    self.topFrameCounter += 1
                    print("📱 [TOP] Frame \(self.topFrameCounter) received and stored at \(self.lastTopFrameTime)")
                } else if screen == 0 {
                    self.lastBottomFrame = rotatedImage
                    self.lastBottomFrameTime = now
                    self.bottomFrameCounter += 1
                    print("📱 [BOTTOM] Frame \(self.bottomFrameCounter) received and stored at \(self.lastBottomFrameTime)")
                }
                
                // Store in frame buffer with timestamp
                self.frameBuffer[frameId] = rotatedImage
                self.frameTimestamps[frameId] = now
                
                // Create display based on selected mode
                // Use buffered frames to prevent flickering
                let topTimeDiff = now.timeIntervalSince(self.lastTopFrameTime)
                let bottomTimeDiff = now.timeIntervalSince(self.lastBottomFrameTime)
                
                // Clean up old frames from buffer
                self.cleanupOldFrames(currentTime: now)
                
                // Display based on selected mode
                switch self.displayMode {
                case .topOnly:
                    if let topFrame = self.lastTopFrame, topTimeDiff < self.maxFrameAge {
                        self.currentFrame = topFrame
                        print("🖼️ [DISPLAY] Top screen only mode - showing top frame")
                    } else {
                        // Fallback to current frame if no recent top frame
                        self.currentFrame = rotatedImage
                        print("🖼️ [DISPLAY] Top screen only mode - fallback to current frame")
                    }
                    
                case .bottomOnly:
                    if let bottomFrame = self.lastBottomFrame, bottomTimeDiff < self.maxFrameAge {
                        self.currentFrame = bottomFrame
                        print("🖼️ [DISPLAY] Bottom screen only mode - showing bottom frame")
                    } else {
                        // Fallback to current frame if no recent bottom frame
                        self.currentFrame = rotatedImage
                        print("🖼️ [DISPLAY] Bottom screen only mode - fallback to current frame")
                    }
                    
                case .sideBySide:
                    // If we have both frames and they're recent (within 500ms), show combined
                    if let combinedImage = self.createCombinedImage(topFrame: self.lastTopFrame, bottomFrame: self.lastBottomFrame),
                       topTimeDiff < self.maxFrameAge && bottomTimeDiff < self.maxFrameAge {
                        self.currentFrame = combinedImage
                        print("🖼️ [DISPLAY] Side by side mode - combined image displayed (top: \(topTimeDiff)s ago, bottom: \(bottomTimeDiff)s ago)")
                    } else {
                        // Show the most recent frame based on timing (top screen priority)
                        if topTimeDiff < bottomTimeDiff && self.lastTopFrame != nil {
                            self.currentFrame = self.lastTopFrame
                            print("🖼️ [DISPLAY] Side by side mode - showing top frame (most recent)")
                        } else if self.lastBottomFrame != nil {
                            self.currentFrame = self.lastBottomFrame
                            print("🖼️ [DISPLAY] Side by side mode - showing bottom frame (most recent)")
                        } else {
                            self.currentFrame = rotatedImage
                            print("🖼️ [DISPLAY] Side by side mode - fallback to current frame")
                        }
                    }
                }
                
                self.frameCounter += 1
                print("✅ [FRAME] Successfully created image from frame \(frameId) (screen \(screen))")
            }
        } else {
            print("❌ [FRAME] Failed to create image from JPEG data (size: \(completeJpegData.count))")
            // Debug: Save the data to see what we're getting
            if let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let debugFile = documentsPath.appendingPathComponent("debug_frame_\(frameId).jpg")
                try? completeJpegData.write(to: debugFile)
                print("💾 [DEBUG] Saved debug frame to: \(debugFile.path)")
            }
        }
    }
    
    private func fixImageRotation(_ image: PlatformImage) -> PlatformImage {
        // Based on cuteNTR-OSX implementation, 3DS screens need 90-degree counter-clockwise rotation
        #if os(iOS) || os(tvOS)
        // QTransform xform(0, -1, 1, 0, 0, 0) = 90° counter-clockwise
        let rotatedImage = UIImage(cgImage: image.cgImage!, scale: image.scale, orientation: .left)
        return rotatedImage
        #elseif os(macOS)
        // For macOS, we need to handle NSImage rotation differently
        // For now, return the original image as NSImage rotation is more complex
        return image
        #endif
    }
    
    private func createCombinedImage(topFrame: PlatformImage?, bottomFrame: PlatformImage?) -> PlatformImage? {
        // Create a combined image showing both screens side by side
        let topWidth: CGFloat = topFrame?.size.width ?? 400
        let topHeight: CGFloat = topFrame?.size.height ?? 240
        let bottomWidth: CGFloat = bottomFrame?.size.width ?? 320
        let bottomHeight: CGFloat = bottomFrame?.size.height ?? 240
        
        let combinedWidth = topWidth + bottomWidth
        let combinedHeight = max(topHeight, bottomHeight)
        
        #if os(iOS) || os(tvOS)
        UIGraphicsBeginImageContextWithOptions(CGSize(width: combinedWidth, height: combinedHeight), false, 0)
        defer { UIGraphicsEndImageContext() }
        
        guard let context = UIGraphicsGetCurrentContext() else { return nil }
        #elseif os(macOS)
        // For macOS, we need to use NSImage and Core Graphics differently
        let size = CGSize(width: combinedWidth, height: combinedHeight)
        let image = NSImage(size: size)
        image.lockFocus()
        guard let context = NSGraphicsContext.current?.cgContext else { 
            image.unlockFocus()
            return nil 
        }
        defer { image.unlockFocus() }
        #endif
        
        // Draw background
        #if os(iOS) || os(tvOS)
        context.setFillColor(UIColor.black.cgColor)
        #elseif os(macOS)
        context.setFillColor(NSColor.black.cgColor)
        #endif
        context.fill(CGRect(x: 0, y: 0, width: combinedWidth, height: combinedHeight))
        
        // Draw top screen on the left
        if let topFrame = topFrame {
            #if os(iOS) || os(tvOS)
            topFrame.draw(at: CGPoint(x: 0, y: 0))
            #elseif os(macOS)
            if let cgImage = topFrame.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: topWidth, height: topHeight))
            }
            #endif
            
            // Add frame counter overlay
            let text = "TOP: \(topFrameRate) FPS"
            #if os(iOS) || os(tvOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 12),
                .strokeColor: UIColor.black,
                .strokeWidth: -2.0
            ]
            #elseif os(macOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: 12),
                .strokeColor: NSColor.black,
                .strokeWidth: -2.0
            ]
            #endif
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: 5, y: 5, width: textSize.width, height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        } else {
            // Draw placeholder for top screen
            let placeholderRect = CGRect(x: 0, y: 0, width: topWidth, height: topHeight)
            #if os(iOS) || os(tvOS)
            context.setFillColor(UIColor.gray.cgColor)
            #elseif os(macOS)
            context.setFillColor(NSColor.gray.cgColor)
            #endif
            context.fill(placeholderRect)
            
            // Add text label
            let text = "TOP SCREEN (NO DATA)"
            #if os(iOS) || os(tvOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 16)
            ]
            #elseif os(macOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: 16)
            ]
            #endif
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: (topWidth - textSize.width) / 2, 
                                y: (topHeight - textSize.height) / 2, 
                                width: textSize.width, 
                                height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        }
        
        // Draw bottom screen on the right
        if let bottomFrame = bottomFrame {
            #if os(iOS) || os(tvOS)
            bottomFrame.draw(at: CGPoint(x: topWidth, y: 0))
            #elseif os(macOS)
            if let cgImage = bottomFrame.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                context.draw(cgImage, in: CGRect(x: topWidth, y: 0, width: bottomWidth, height: bottomHeight))
            }
            #endif
            
            // Add frame counter overlay
            let text = "BOTTOM: \(bottomFrameRate) FPS"
            #if os(iOS) || os(tvOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 12),
                .strokeColor: UIColor.black,
                .strokeWidth: -2.0
            ]
            #elseif os(macOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: 12),
                .strokeColor: NSColor.black,
                .strokeWidth: -2.0
            ]
            #endif
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: topWidth + 5, y: 5, width: textSize.width, height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        } else {
            // Draw placeholder for bottom screen
            let placeholderRect = CGRect(x: topWidth, y: 0, width: bottomWidth, height: bottomHeight)
            #if os(iOS) || os(tvOS)
            context.setFillColor(UIColor.gray.cgColor)
            #elseif os(macOS)
            context.setFillColor(NSColor.gray.cgColor)
            #endif
            context.fill(placeholderRect)
            
            // Add text label
            let text = "BOTTOM SCREEN (NO DATA)"
            #if os(iOS) || os(tvOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 16)
            ]
            #elseif os(macOS)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: 16)
            ]
            #endif
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: topWidth + (bottomWidth - textSize.width) / 2, 
                                y: (bottomHeight - textSize.height) / 2, 
                                width: textSize.width, 
                                height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        }
        
        #if os(iOS) || os(tvOS)
        return UIGraphicsGetImageFromCurrentImageContext()
        #elseif os(macOS)
        return image
        #endif
    }
    
    func sendTouchInput(x: Double, y: Double, isPressed: Bool) {
        guard isConnected else { return }
        
        let dsX = UInt16(x * 320)
        let dsY = UInt16(y * 240)
        
        var touchPacket = Data()
        touchPacket.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        touchPacket.append(contentsOf: withUnsafeBytes(of: dsX.littleEndian) { Array($0) })
        touchPacket.append(contentsOf: withUnsafeBytes(of: dsY.littleEndian) { Array($0) })
        touchPacket.append(isPressed ? 0x01 : 0x00)
        
        commandConnection?.send(content: touchPacket, completion: .idempotent)
    }
    
    private func setupFPSTimer() {
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                self?.frameRate = self?.frameCounter ?? 0
                self?.topFrameRate = self?.topFrameCounter ?? 0
                self?.bottomFrameRate = self?.bottomFrameCounter ?? 0
                self?.frameCounter = 0
                self?.topFrameCounter = 0
                self?.bottomFrameCounter = 0
                
                // Clean up old frame buffers to prevent memory issues
                self?.cleanupOldFrameBuffers()
            }
        }
    }
    
    private func cleanupOldFrameBuffers() {
        _ = Date()
        _ = 5.0 // 5 seconds
        
        // Clean up top frame buffer
        let oldTopFrames = topFrameBuffer.keys.filter { frameId in
            // Simple heuristic: if we haven't received a packet for this frame in 5 seconds, remove it
            return true // For now, just clean all old frames
        }
        for frameId in oldTopFrames {
            topFrameBuffer.removeValue(forKey: frameId)
        }
        
        // Clean up bottom frame buffer
        let oldBottomFrames = bottomFrameBuffer.keys.filter { frameId in
            // Simple heuristic: if we haven't received a packet for this frame in 5 seconds, remove it
            return true // For now, just clean all old frames
        }
        for frameId in oldBottomFrames {
            bottomFrameBuffer.removeValue(forKey: frameId)
        }
        
        if !oldTopFrames.isEmpty || !oldBottomFrames.isEmpty {
            print("🧹 [CLEANUP] Cleaned up \(oldTopFrames.count) top frames and \(oldBottomFrames.count) bottom frames")
        }
    }
    
    private func cleanupOldFrames(currentTime: Date) {
        let oldFrameIds = frameTimestamps.keys.filter { frameId in
            guard let timestamp = frameTimestamps[frameId] else { return true }
            return currentTime.timeIntervalSince(timestamp) > maxFrameAge
        }
        
        for frameId in oldFrameIds {
            frameBuffer.removeValue(forKey: frameId)
            frameTimestamps.removeValue(forKey: frameId)
        }
        
        if !oldFrameIds.isEmpty {
            print("🧹 [FRAME_CLEANUP] Cleaned up \(oldFrameIds.count) old frames")
        }
    }
    
    private func addToFrameSequence(frameId: UInt8) {
        frameSequence.append(frameId)
        
        // Keep only the last N frames
        if frameSequence.count > maxFrameSequenceLength {
            frameSequence.removeFirst()
        }
        
        // Check for frame sequence issues
        if frameSequence.count >= 3 {
            let recentFrames = Array(frameSequence.suffix(3))
            print("📊 [SEQUENCE] Recent frame sequence: \(recentFrames.map { String(format: "0x%02X", $0) })")
            
            // Check if frames are incrementing properly
            let isSequential = recentFrames.enumerated().dropFirst().allSatisfy { index, frameId in
                let expectedFrameId = recentFrames[index - 1] &+ 1
                return frameId == expectedFrameId
            }
            
            if !isSequential {
                print("⚠️ [SEQUENCE] Frame sequence is not sequential - possible packet loss or reordering")
            }
        }
    }
    

    
    func disconnect() {
        print("🛑 [DISCONNECT] Disconnecting from 3DS...")
        commandConnection?.cancel()
        isVideoReceiving = false
        
        if videoSocket != -1 {
            print("🛑 [VIDEO] Closing UDP video socket")
            close(videoSocket)
            videoSocket = -1
        }
        
        videoTimeoutTimer?.invalidate()
        
        commandConnection = nil
        videoTimeoutTimer = nil
        
        isConnected = false
        isStreaming = false
        hasDetectedStream = false  // Reset detection flag
        connectionStatus = "Disconnected"
        frameRate = 0
        topFrameRate = 0
        bottomFrameRate = 0
        topFrameBuffer.removeAll()
        bottomFrameBuffer.removeAll()
        frameBuffer.removeAll()
        frameTimestamps.removeAll()
        lastTopFrame = nil
        lastBottomFrame = nil
        currentFrame = nil
        print("✅ [DISCONNECT] Disconnection complete")
    }
    
    func disconnectCommandOnly() {
        print("🛑 [COMMAND] Disconnecting command connection only (keeping UDP video socket open)...")
        commandConnection?.cancel()
        commandConnection = nil
        isConnected = false
        print("✅ [COMMAND] Command connection closed")
    }
}
