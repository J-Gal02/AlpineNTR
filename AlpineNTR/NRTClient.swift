import SwiftUI
import Network
import Combine
import UIKit
import Darwin

// MARK: - NTR Protocol Models

struct NTRPacketHeader {
    let frameId: UInt8
    let isLastPacket: Bool
    let screen: UInt8  // 1 = top screen, 0 = bottom screen
    let packetNumber: UInt8
    
    init(from data: Data) {
        let header = data.withUnsafeBytes { $0.load(as: UInt32.self) }
        // Based on the logs, the structure appears to be:
        // Byte 0: Frame ID (0xD5, 0xD6, 0xD7, etc.)
        // Byte 1: Flags (0x01 = last packet, 0x00 = not last, 0x11 = last packet)
        // Byte 2: Screen (0x02 = bottom screen)
        // Byte 3: Packet number (0x00, 0x01, 0x02, etc.)
        
        frameId = UInt8((header >> 0) & 0xFF)  // First byte
        let flags = UInt8((header >> 8) & 0xFF)  // Second byte
        isLastPacket = (flags & 0x01) == 0x01 || (flags & 0x10) == 0x10  // Check both bit 0 and bit 4
        screen = UInt8((header >> 16) & 0xFF)  // Third byte
        packetNumber = UInt8((header >> 24) & 0xFF)  // Fourth byte
    }
}

// MARK: - NTR Client (Observable Object for SwiftUI)

class NTRClient: ObservableObject {
    @Published var connectionStatus: String = "Disconnected"
    @Published var isConnected: Bool = false
    @Published var isStreaming: Bool = false
    @Published var frameRate: Int = 0
    @Published var errorMessage: String = ""
    @Published var currentFrame: UIImage?
    
    // Track last frame from each screen for debugging
    private var lastTopFrame: UIImage?
    private var lastBottomFrame: UIImage?
    
    // Connection settings
    @Published var ipAddress: String = "192.168.5.134"
    @Published var quality: Double = 90
    @Published var priorityMode: Int = 1  // 1 = top screen priority
    @Published var priorityFactor: Double = 5
    @Published var qosValue: Double = 20
    @Published var displayScreen: Int = 1  // 1 = top screen, 2 = bottom screen (based on actual 3DS values)
    
    // Show both screens simultaneously for debugging
    private var effectiveDisplayScreen: Int {
        // Temporarily show all screens (0 = show all, 1 = top only, 2 = bottom only)
        return 0  // Show all screens
    }
    
    // Network connections
    private var commandConnection: NWConnection?
    private var videoSocket: Int32 = -1
    private let videoQueue = DispatchQueue(label: "ntr.video", qos: .userInteractive)
    
    // Frame processing
    private var frameBuffer: [UInt8: [UInt8: Data]] = [:]
    private var frameCounter = 0
    private var fpsTimer: Timer?
    private var videoTimeoutTimer: Timer?
    private var lastPacketTime: Date = Date()
    private var isVideoReceiving = false
    
    init() {
        setupFPSTimer()
    }
    
    deinit {
        disconnect()
    }
    
    // MARK: - Connection Management
    
    func connect() {
        connectionStatus = "Connecting..."
        errorMessage = ""
        
        // Create command connection (TCP port 8000)
        let commandEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(ipAddress),
            port: NWEndpoint.Port(8000)
        )
        
        commandConnection = NWConnection(to: commandEndpoint, using: .tcp)
        
        commandConnection?.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                self?.handleCommandConnectionState(state)
            }
        }
        
        commandConnection?.start(queue: DispatchQueue.global())
    }
    
    private func handleCommandConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connectionStatus = "Connected"
            isConnected = true
            setupVideoConnection()
            
            // Follow cuteNTR-OSX pattern: send Hello command first, then PidList
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.sendHelloCommand()
            }
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                self.sendPidListCommand()
            }
            

            
        case .failed(let error):
            connectionStatus = "Connection Failed"
            errorMessage = "Failed to connect: \(error.localizedDescription)"
            
        case .cancelled:
            connectionStatus = "Disconnected"
            isConnected = false
            isStreaming = false
            
        default:
            break
        }
    }
    
    private func setupVideoConnection() {
        // Create UDP socket for video reception
        videoSocket = socket(AF_INET, SOCK_DGRAM, 0)
        if videoSocket == -1 {
            DispatchQueue.main.async {
                self.errorMessage = "Failed to create video socket: \(errno)"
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
            DispatchQueue.main.async {
                self.errorMessage = "Failed to bind video socket: \(errorCode) - \(String(cString: strerror(errorCode)))"
            }
            print("Video socket bind failed with error: \(errorCode)")
            close(videoSocket)
            videoSocket = -1
            return
        }
        
        print("Video socket bound to port 8001")
        startVideoReceiver()
    }
    
    private func startVideoReceiver() {
        isVideoReceiving = true
        
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            
            var buffer = [UInt8](repeating: 0, count: 2048)
            
            while self.isVideoReceiving {
                let bytesRead = recv(self.videoSocket, &buffer, buffer.count, 0)
                
                if bytesRead > 0 {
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
            }
        }
    }
    
    private func sendHelloCommand() {
        guard let connection = commandConnection else { return }
        
        print("Sending Hello command (command 3)")
        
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
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error = error {
                print("Hello command failed: \(error)")
            } else {
                print("Hello command sent successfully")
            }
        })
    }
    
    private func sendPidListCommand() {
        guard let connection = commandConnection else { return }
        
        print("Sending PidList command (following cuteNTR-OSX pattern)")
        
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
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error = error {
                print("PidList command failed: \(error)")
            } else {
                print("PidList command sent successfully")
            }
        })
    }
    
    func initializeRemoteplay() {
        guard let connection = commandConnection else { return }
        
        connectionStatus = "Initializing streaming..."
        
        // Build NTR initialization packet based on cuteNTR-OSX implementation
        // Packet structure: 21 uint32_t values (84 bytes total)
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
        
        // QoS value (shifted by 17) - 4 bytes
        let qosValueShifted: UInt32 = UInt32(qosValue) << 17
        packet.append(contentsOf: withUnsafeBytes(of: qosValueShifted.littleEndian) { Array($0) })
        
        // Zero padding - 4 bytes
        let zero: UInt32 = 0
        packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        
        // Remaining 13 uint32_t values (52 bytes) - all zeros
        for _ in 0..<13 {
            packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        }
        
        // Data length (0) - 4 bytes
        packet.append(contentsOf: withUnsafeBytes(of: zero.littleEndian) { Array($0) })
        
        print("Sending initialization packet - Size: \(packet.count), Quality: \(quality), Priority: \(priorityMode), Command: 901")
        
        // Send packet
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.errorMessage = "Failed to initialize: \(error.localizedDescription)"
                    print("Initialization failed: \(error)")
                } else {
                    self?.connectionStatus = "Streaming"
                    self?.isStreaming = true
                    print("Initialization packet sent successfully")
                    
                    // Start timeout timer to detect if no video packets are received
                    self?.startVideoTimeoutTimer()
                }
            }
        })
    }
    
    private func startVideoTimeoutTimer() {
        videoTimeoutTimer?.invalidate()
        videoTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                let timeSinceLastPacket = Date().timeIntervalSince(self?.lastPacketTime ?? Date())
                if timeSinceLastPacket > 3.0 {
                    self?.errorMessage = "No video packets received. Check 3DS connection and NTR CFW."
                    print("Video timeout - no packets received for \(timeSinceLastPacket) seconds")
                }
            }
        }
    }
    
    private func processVideoPacket(_ data: Data) {
        guard data.count >= 4 else { 
            print("Received packet too small: \(data.count) bytes")
            return 
        }
        
        lastPacketTime = Date()
        
        // Debug: Print raw header bytes
        let headerBytes = Array(data.prefix(4))
        print("Raw header: \(headerBytes.map { String(format: "0x%02X", $0) }.joined(separator: " "))")
        
        let header = NTRPacketHeader(from: data)
        let jpegData = data.dropFirst(4)
        
        print("Parsed - Frame: \(header.frameId), Packet: \(header.packetNumber), Screen: \(header.screen), Last: \(header.isLastPacket), Data size: \(jpegData.count)")
        
        // Store packet in frame buffer
        if frameBuffer[header.frameId] == nil {
            frameBuffer[header.frameId] = [:]
        }
        frameBuffer[header.frameId]?[header.packetNumber] = jpegData
        
        // Check if frame is complete (we have the last packet)
        if header.isLastPacket {
            // Assemble frame immediately (reverted from delay)
            assembleAndDisplayFrame(frameId: header.frameId, screen: header.screen)
        }
    }
    
    private func assembleAndDisplayFrame(frameId: UInt8, screen: UInt8) {
        guard let packets = frameBuffer[frameId] else { return }
        
        // Show all screens for debugging
        if effectiveDisplayScreen == 0 {
            // Show all screens
            print("DEBUG: Processing frame \(frameId) from screen \(screen) (showing all screens, priority: \(priorityMode))")
        } else {
            // Filter by specific screen
            if screen != effectiveDisplayScreen {
                print("DEBUG: Skipping frame \(frameId) from screen \(screen) (wanting screen \(effectiveDisplayScreen), priority: \(priorityMode))")
                frameBuffer.removeValue(forKey: frameId)
                return
            }
            print("DEBUG: Processing frame \(frameId) from screen \(screen) (effective display: \(effectiveDisplayScreen), priority: \(priorityMode))")
        }
        
        let sortedPackets = packets.sorted { $0.key < $1.key }
        var completeJpegData = Data()
        
        print("Assembling frame \(frameId) with \(sortedPackets.count) packets from screen \(screen)")
        print("Packet numbers: \(sortedPackets.map { $0.key })")
        
        for (packetNum, packetData) in sortedPackets {
            completeJpegData.append(packetData)
        }
        
        frameBuffer.removeValue(forKey: frameId)
        
        print("Assembling frame \(frameId) with \(sortedPackets.count) packets, total size: \(completeJpegData.count)")
        
        // Check if we have enough data for a valid JPEG
        if completeJpegData.count < 100 {
            print("Frame too small, likely incomplete: \(completeJpegData.count) bytes")
            return
        }
        
        // Check for JPEG header
        let jpegHeader = completeJpegData.prefix(2)
        if jpegHeader != Data([0xFF, 0xD8]) {
            print("Invalid JPEG header: \(jpegHeader.map { String(format: "0x%02X", $0) })")
            // Debug: Print first 16 bytes to see what we're getting
            let firstBytes = completeJpegData.prefix(16)
            print("First 16 bytes: \(firstBytes.map { String(format: "0x%02X", $0) })")
            return
        }
        
        if let image = UIImage(data: completeJpegData) {
            DispatchQueue.main.async {
                // Fix rotation - 3DS screens are typically rotated 90 degrees clockwise
                let rotatedImage = self.fixImageRotation(image)
                
                // Store frame by screen for debugging
                if screen == 1 {
                    self.lastTopFrame = rotatedImage
                } else if screen == 2 {
                    self.lastBottomFrame = rotatedImage
                }
                
                // Show both screens if debugging
                if self.effectiveDisplayScreen == 0 {
                    // Create a combined image showing both screens
                    if let combinedImage = self.createCombinedImage(topFrame: self.lastTopFrame, bottomFrame: self.lastBottomFrame) {
                        self.currentFrame = combinedImage
                    } else {
                        // Fallback to showing the most recent frame
                        self.currentFrame = rotatedImage
                    }
                } else {
                    // Show single screen as before
                    self.currentFrame = rotatedImage
                }
                
                self.frameCounter += 1
                print("Successfully created image from frame \(frameId) (screen \(screen))")
            }
        } else {
            print("Failed to create image from JPEG data (size: \(completeJpegData.count))")
            // Debug: Save the data to see what we're getting
            if let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let debugFile = documentsPath.appendingPathComponent("debug_frame_\(frameId).jpg")
                try? completeJpegData.write(to: debugFile)
                print("Saved debug frame to: \(debugFile.path)")
            }
        }
    }
    
    private func fixImageRotation(_ image: UIImage) -> UIImage {
        // Based on cuteNTR-OSX implementation, 3DS screens need 90-degree counter-clockwise rotation
        // QTransform xform(0, -1, 1, 0, 0, 0) = 90° counter-clockwise
        let rotatedImage = UIImage(cgImage: image.cgImage!, scale: image.scale, orientation: .left)
        return rotatedImage
    }
    
    private func createCombinedImage(topFrame: UIImage?, bottomFrame: UIImage?) -> UIImage? {
        // Create a combined image showing both screens side by side
        let topWidth: CGFloat = topFrame?.size.width ?? 400
        let topHeight: CGFloat = topFrame?.size.height ?? 240
        let bottomWidth: CGFloat = bottomFrame?.size.width ?? 320
        let bottomHeight: CGFloat = bottomFrame?.size.height ?? 240
        
        let combinedWidth = topWidth + bottomWidth
        let combinedHeight = max(topHeight, bottomHeight)
        
        UIGraphicsBeginImageContextWithOptions(CGSize(width: combinedWidth, height: combinedHeight), false, 0)
        defer { UIGraphicsEndImageContext() }
        
        guard let context = UIGraphicsGetCurrentContext() else { return nil }
        
        // Draw background
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: combinedWidth, height: combinedHeight))
        
        // Draw top screen on the left
        if let topFrame = topFrame {
            topFrame.draw(at: CGPoint(x: 0, y: 0))
        } else {
            // Draw placeholder for top screen
            let placeholderRect = CGRect(x: 0, y: 0, width: topWidth, height: topHeight)
            context.setFillColor(UIColor.gray.cgColor)
            context.fill(placeholderRect)
            
            // Add text label
            let text = "TOP SCREEN (NO DATA)"
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 16)
            ]
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: (topWidth - textSize.width) / 2, 
                                y: (topHeight - textSize.height) / 2, 
                                width: textSize.width, 
                                height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        }
        
        // Draw bottom screen on the right
        if let bottomFrame = bottomFrame {
            bottomFrame.draw(at: CGPoint(x: topWidth, y: 0))
        } else {
            // Draw placeholder for bottom screen
            let placeholderRect = CGRect(x: topWidth, y: 0, width: bottomWidth, height: bottomHeight)
            context.setFillColor(UIColor.gray.cgColor)
            context.fill(placeholderRect)
            
            // Add text label
            let text = "BOTTOM SCREEN (NO DATA)"
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 16)
            ]
            let textSize = text.size(withAttributes: attributes)
            let textRect = CGRect(x: topWidth + (bottomWidth - textSize.width) / 2, 
                                y: (bottomHeight - textSize.height) / 2, 
                                width: textSize.width, 
                                height: textSize.height)
            text.draw(in: textRect, withAttributes: attributes)
        }
        
        return UIGraphicsGetImageFromCurrentImageContext()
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
                self?.frameCounter = 0
            }
        }
    }
    
    func disconnect() {
        commandConnection?.cancel()
        isVideoReceiving = false
        
        if videoSocket != -1 {
            close(videoSocket)
            videoSocket = -1
        }
        
        videoTimeoutTimer?.invalidate()
        
        commandConnection = nil
        videoTimeoutTimer = nil
        
        isConnected = false
        isStreaming = false
        connectionStatus = "Disconnected"
        frameRate = 0
        frameBuffer.removeAll()
    }
}
