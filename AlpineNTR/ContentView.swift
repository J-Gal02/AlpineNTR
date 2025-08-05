//
//  ContentView.swift
//  AlpineNTR
//
//  Created by Jared on 5/8/2025.
//

import SwiftUI

struct ContentView: View {
    @StateObject private var ntrClient = NTRClient()
    @State private var showSettings = false
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            if ntrClient.isStreaming {
                // Fullscreen streaming view
                StreamingView(ntrClient: ntrClient)
            } else {
                // Connection and settings view
                ConnectionView(ntrClient: ntrClient, showSettings: $showSettings)
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Streaming View (Fullscreen)

struct StreamingView: View {
    @ObservedObject var ntrClient: NTRClient
    @State private var dragLocation: CGPoint = .zero
    @State private var isDragging = false
    
    // Helper function to get appropriate aspect ratio for display mode
    private func getAspectRatio(for displayMode: NTRClient.DisplayMode) -> CGFloat {
        switch displayMode {
        case .topOnly:
            return 400/240 // 3DS top screen ratio (5:3)
        case .bottomOnly:
            return 320/240 // 3DS bottom screen ratio (4:3)
        case .sideBySide:
            return 720/240 // Combined width (400+320) / height (240)
        }
    }
    
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // 3DS Screen Display
                if let frame = ntrClient.currentFrame {
                    #if os(iOS) || os(tvOS)
                    Image(uiImage: frame)
                        .resizable()
                        .aspectRatio(getAspectRatio(for: ntrClient.displayMode), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                    #elseif os(macOS)
                    Image(nsImage: frame)
                        .resizable()
                        .aspectRatio(getAspectRatio(for: ntrClient.displayMode), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                    #endif
                } else {
                    // Placeholder when no frame
                    Rectangle()
                        .fill(Color.gray.opacity(0.3))
                        .aspectRatio(getAspectRatio(for: ntrClient.displayMode), contentMode: .fit)
                        .overlay(
                            Text("Waiting for video stream...")
                                .foregroundColor(.white)
                        )
                }
                
                // Touch overlay for input - tvOS uses focus-based navigation instead of touch
                #if os(iOS)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let x = value.location.x / geometry.size.width
                                let y = value.location.y / geometry.size.height
                                ntrClient.sendTouchInput(x: x, y: y, isPressed: true)
                                isDragging = true
                            }
                            .onEnded { value in
                                let x = value.location.x / geometry.size.width
                                let y = value.location.y / geometry.size.height
                                ntrClient.sendTouchInput(x: x, y: y, isPressed: false)
                                isDragging = false
                            }
                    )
                #endif
                
                // Status overlay (top)
                VStack {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(ntrClient.frameRate) FPS")
                                .font(.caption)
                                .foregroundColor(.white)
                            
                            if ntrClient.displayMode == .sideBySide {
                                Text("Top: \(ntrClient.topFrameRate) | Bottom: \(ntrClient.bottomFrameRate)")
                                    .font(.caption2)
                                    .foregroundColor(.gray)
                            } else {
                                Text(ntrClient.displayMode == .topOnly ? "Top Screen" : "Bottom Screen")
                                    .font(.caption2)
                                    .foregroundColor(.gray)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(8)
                        
                        // Display Mode Selector
                        Picker("Display Mode", selection: $ntrClient.displayMode) {
                            ForEach(NTRClient.DisplayMode.allCases, id: \.self) { mode in
                                Text(mode.description).tag(mode)
                            }
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .frame(width: 200)
                        .scaleEffect(0.8)
                        
                        Spacer()
                        
                        Button("Disconnect") {
                            ntrClient.disconnect()
                        }
                        .font(.caption)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.red.opacity(0.8))
                        .cornerRadius(8)
                    }
                    .padding()
                    
                    Spacer()
                }
            }
        }
        #if os(iOS) || os(tvOS)
        .navigationBarHidden(true)
        #if os(iOS)
        .statusBarHidden()
        #endif
        #endif
    }
}

// MARK: - Connection View

struct ConnectionView: View {
    @ObservedObject var ntrClient: NTRClient
    @Binding var showSettings: Bool
    
    var body: some View {
        VStack(spacing: 20) {
            // Header
            VStack {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 60))
                    .foregroundColor(.blue)
                
                Text("NTR Stream Viewer")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                    .foregroundColor(.white)
                
                Text("Connect to your New 3DS running NTR CFW")
                    .font(.subheadline)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 50)
            
            Spacer()
            
            // Connection Status
            VStack(spacing: 10) {
                HStack {
                    Circle()
                        .fill(ntrClient.isConnected ? Color.green : Color.red)
                        .frame(width: 12, height: 12)
                    
                    Text(ntrClient.connectionStatus)
                        .foregroundColor(.white)
                        .font(.headline)
                }
                
                if ntrClient.isConnected && ntrClient.frameRate > 0 {
                    Text("\(ntrClient.frameRate) FPS")
                        .foregroundColor(.gray)
                        .font(.subheadline)
                }
            }
            
            // Settings Section
            if showSettings || !ntrClient.isConnected {
                VStack(spacing: 15) {
                    // IP Address
                    VStack(alignment: .leading) {
                        Text("3DS IP Address")
                            .foregroundColor(.white)
                            .font(.caption)
                        
                        #if os(iOS)
                        TextField("192.168.1.100", text: $ntrClient.ipAddress)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .disabled(ntrClient.isConnected)
                        #else
                        TextField("192.168.1.100", text: $ntrClient.ipAddress)
                            .textFieldStyle(PlainTextFieldStyle())
                            .padding()
                            .background(Color.gray.opacity(0.3))
                            .cornerRadius(8)
                            .disabled(ntrClient.isConnected)
                        #endif
                    }
                    
                    // Quality Slider
                    VStack(alignment: .leading) {
                        Text("Quality: \(Int(ntrClient.quality))%")
                            .foregroundColor(.white)
                            .font(.caption)
                        
                        #if os(iOS)
                        Slider(value: $ntrClient.quality, in: 10...100, step: 1)
                            .disabled(ntrClient.isStreaming)
                        #else
                        // tvOS doesn't have Slider, so we'll use buttons for quality adjustment
                        HStack {
                            Button("-") {
                                if ntrClient.quality > 10 {
                                    ntrClient.quality -= 10
                                }
                            }
                            .disabled(ntrClient.isStreaming || ntrClient.quality <= 10)
                            .frame(width: 50, height: 40)
                            .background(Color.blue)
                            .cornerRadius(8)
                            
                            Text("\(Int(ntrClient.quality))%")
                                .foregroundColor(.white)
                                .frame(width: 80)
                            
                            Button("+") {
                                if ntrClient.quality < 100 {
                                    ntrClient.quality += 10
                                }
                            }
                            .disabled(ntrClient.isStreaming || ntrClient.quality >= 100)
                            .frame(width: 50, height: 40)
                            .background(Color.blue)
                            .cornerRadius(8)
                        }
                        #endif
                    }
                    
                    // Priority Settings
                    VStack(alignment: .leading) {
                        Text("Priority Screen")
                            .foregroundColor(.white)
                            .font(.caption)
                        
                        Picker("Priority Screen", selection: $ntrClient.priorityMode) {
                            Text("Top Screen").tag(1)
                            Text("Bottom Screen").tag(0)
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .disabled(ntrClient.isStreaming)
                    }
                    
                    // Display Mode Settings
                    VStack(alignment: .leading) {
                        Text("Display Mode")
                            .foregroundColor(.white)
                            .font(.caption)
                        
                        Picker("Display Mode", selection: $ntrClient.displayMode) {
                            ForEach(NTRClient.DisplayMode.allCases, id: \.self) { mode in
                                Text(mode.description).tag(mode)
                            }
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .disabled(ntrClient.isStreaming)
                    }
                }
                .padding()
                .background(Color.gray.opacity(0.2))
                .cornerRadius(12)
            }
            
            Spacer()
            
            // Action Buttons
            VStack(spacing: 15) {
                if !ntrClient.isConnected {
                    Button("Connect to 3DS") {
                        ntrClient.connect()
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.blue)
                    .cornerRadius(12)
                    
                } else if !ntrClient.isStreaming {
                    // Show both Connect and Reconnect options
                    VStack(spacing: 10) {
                        Button("Start Streaming") {
                            ntrClient.initializeRemoteplay()
                        }
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.green)
                        .cornerRadius(12)
                        
                        Button("Reconnect (Check Existing Stream)") {
                            ntrClient.reconnect()
                        }
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.orange)
                        .cornerRadius(12)
                    }
                    
                } else {
                    Button("Disconnect") {
                        ntrClient.disconnect()
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.red)
                    .cornerRadius(12)
                }
                
                // Settings Toggle
                if ntrClient.isConnected && !ntrClient.isStreaming {
                    Button(showSettings ? "Hide Settings" : "Show Settings") {
                        showSettings.toggle()
                    }
                    .font(.subheadline)
                    .foregroundColor(.blue)
                }
            }
            
            // Error Message
            if !ntrClient.errorMessage.isEmpty {
                Text(ntrClient.errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(Color.red.opacity(0.2))
                    .cornerRadius(8)
            }
        }
        .padding()
    }
}
