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
    
    // Connection settings
    @Published var ipAddress: String = "192.168.5.134"
    @Published var quality: Double = 90
    @Published var priorityMode: Int = 1  // 1 = top screen priority
    @Published var priorityFactor: Double = 5
    @Published var qosValue: Double = 20
    @Published var displayScreen: Int = 1  // 1 = top screen, 2 = bottom screen (based on actual 3DS values)
    
    // Computed property to automatically match display screen to priority
    private var effectiveDisplayScreen: Int {
        // When priority is top screen (1), display top screen (1)
        // When priority is bottom screen (0), display bottom screen (2)
        return priorityMode == 1 ? 1 : 2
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
                self.errorMessage = "Failed to create video socket"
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
            DispatchQueue.main.async {
                self.errorMessage = "Failed to bind video socket"
            }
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
    
    func initializeRemoteplay() {
        guard let connection = commandConnection else { return }
        
        connectionStatus = "Initializing streaming..."
        
        // Build NTR initialization packet
        var packet = Data()
        
        // Base packet header (NTR protocol header)
        let baseHeader: [UInt8] = [
            0x78, 0x56, 0x34, 0x12, 0xB8, 0x0B, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x85, 0x03, 0x00, 0x00
        ]
        packet.append(contentsOf: baseHeader)
        
        // Parameters
        packet.append(UInt8(priorityFactor))
        packet.append(UInt8(priorityMode))
        packet.append(contentsOf: [0x00, 0x00])
        packet.append(UInt8(quality))
        packet.append(contentsOf: Array(repeating: 0x00, count: 6))
        packet.append(UInt8(qosValue * 2))
        
        print("Sending initialization packet - Size: \(packet.count), Quality: \(quality), Priority: \(priorityMode)")
        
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
        
        // Filter by screen - only display the screen we want
        if screen != effectiveDisplayScreen {
            print("Skipping frame \(frameId) from screen \(screen) (wanting screen \(effectiveDisplayScreen), priority: \(priorityMode))")
            frameBuffer.removeValue(forKey: frameId)
            return
        }
        
        print("Processing frame \(frameId) from screen \(screen) (matches display screen \(effectiveDisplayScreen))")
        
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
                self.currentFrame = rotatedImage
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
        // 3DS screens are typically rotated 90 degrees clockwise
        // We need to rotate them back to the correct orientation
        let rotatedImage = UIImage(cgImage: image.cgImage!, scale: image.scale, orientation: .left)
        return rotatedImage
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
