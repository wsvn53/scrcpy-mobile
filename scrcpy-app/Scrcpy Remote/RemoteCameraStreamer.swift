//
//  RemoteCameraStreamer.swift
//  Scrcpy Remote
//
//  Native iOS camera capture (AVFoundation), hardware H.264 (VideoToolbox) /
//  JPEG (CoreImage) encoder, and low-latency TCP streamer (Network.framework)
//  implementing the SCAM v1 wire protocol.
//

import Foundation
import AVFoundation
import VideoToolbox
import CoreImage
import ImageIO
import Network
import UIKit

// MARK: - Stream State & Settings

public enum RemoteCameraStreamState: Equatable {
    case disconnected
    case connecting
    case streaming
    case failed(String)

    public var statusText: String {
        switch self {
        case .disconnected: return "Stopped"
        case .connecting: return "Connecting…"
        case .streaming: return "LIVE"
        case .failed(let message): return message
        }
    }

    public var isActive: Bool {
        switch self {
        case .connecting, .streaming: return true
        case .disconnected, .failed: return false
        }
    }
}

public enum RemoteCameraSettings {
    public static let portKey = "settings.remote_camera.port"
    public static let codecKey = "settings.remote_camera.codec"
    public static let rotationKey = "settings.remote_camera.rotation"
    public static let mirrorFrontKey = "settings.remote_camera.mirror_front"

    public static var defaultPort: UInt16 {
        get {
            let stored = UserDefaults.standard.integer(forKey: portKey)
            if stored > 0 && stored <= Int(UInt16.max) {
                return UInt16(stored)
            }
            return RemoteCameraHeader.defaultPort
        }
        set {
            UserDefaults.standard.set(Int(newValue), forKey: portKey)
        }
    }

    public static var preferredCodec: RemoteCameraCodec {
        get {
            let raw = UserDefaults.standard.integer(forKey: codecKey)
            if let codec = RemoteCameraCodec(rawValue: UInt8(clamping: raw)),
               codec == .h264 || codec == .jpeg {
                return codec
            }
            return .h264
        }
        set {
            guard newValue == .h264 || newValue == .jpeg else { return }
            UserDefaults.standard.set(Int(newValue.rawValue), forKey: codecKey)
        }
    }

    public static var defaultRotation: RemoteCameraRotation {
        get {
            let raw = UserDefaults.standard.integer(forKey: rotationKey)
            return RemoteCameraRotation(rawValue: UInt8(clamping: raw)) ?? .deg0
        }
        set {
            UserDefaults.standard.set(Int(newValue.rawValue), forKey: rotationKey)
        }
    }

    public static var mirrorFrontCamera: Bool {
        get {
            if UserDefaults.standard.object(forKey: mirrorFrontKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: mirrorFrontKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: mirrorFrontKey)
        }
    }
}

// MARK: - Streamer Implementation

public final class RemoteCameraStreamer: NSObject, ObservableObject {
    // MARK: Published UI State (always mutated on main thread)

    @Published public private(set) var state: RemoteCameraStreamState = .disconnected
    @Published public private(set) var codec: RemoteCameraCodec = RemoteCameraSettings.preferredCodec
    @Published public private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published public private(set) var isTorchOn: Bool = false
    @Published public private(set) var isTorchAvailable: Bool = false
    @Published public private(set) var rotation: RemoteCameraRotation = RemoteCameraSettings.defaultRotation
    @Published public private(set) var mirrorHorizontal: Bool = false
    @Published public private(set) var targetHost: String = ""
    @Published public private(set) var targetPort: UInt16 = RemoteCameraSettings.defaultPort
    @Published public private(set) var currentFPS: Double = 0
    @Published public private(set) var currentBitrateKbps: Double = 0
    @Published public private(set) var lastError: String?

    /// Live preview layer bound to the underlying `AVCaptureSession`.
    public let previewLayer: AVCaptureVideoPreviewLayer

    // MARK: Queues (strictly separated to avoid deadlocks)

    private let captureQueue = DispatchQueue(label: "com.scrcpy.remote.camera.capture", qos: .userInteractive)
    private let encodeQueue = DispatchQueue(label: "com.scrcpy.remote.camera.encode", qos: .userInitiated)
    private let networkQueue = DispatchQueue(label: "com.scrcpy.remote.camera.network", qos: .userInitiated)

    // MARK: Capture State (captureQueue only)

    private let captureSession = AVCaptureSession()
    private var activeVideoDevice: AVCaptureDevice?
    private var activeVideoInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private var isCaptureConfigured = false
    private var isCaptureActive = false
    private var activePosition: AVCaptureDevice.Position = .back
    private var subjectAreaObserver: NSObjectProtocol?

    // MARK: Encoding State (encodeQueue only)

    private var activeCodec: RemoteCameraCodec = RemoteCameraSettings.preferredCodec
    private var activeRotation: RemoteCameraRotation = RemoteCameraSettings.defaultRotation
    private var activeMirror: Bool = false
    private var compressionSession: VTCompressionSession?
    private var encodedWidth: Int32 = 0
    private var encodedHeight: Int32 = 0
    private var forceNextKeyframe: Bool = true
    private var lastJPEGTimeNs: UInt64 = 0
    private let jpegMinIntervalNs: UInt64 = 66_666_667 // ~15 fps
    private let jpegQuality: CGFloat = 0.78
    private lazy var ciContext: CIContext = CIContext(options: [.useSoftwareRenderer: false])
    private let jpegColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    private let streamOriginUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    // MARK: Network State (networkQueue only)

    private struct PendingPacket {
        let data: Data
        let isKeyframe: Bool
        let isHeartbeat: Bool
    }

    private var connection: NWConnection?
    private var isStreamingDesired = false
    private var isConnectionReady = false
    private var isSending = false
    private var pendingPacket: PendingPacket?
    private var networkHost: String = ""
    private var networkPort: UInt16 = RemoteCameraHeader.defaultPort
    private var reconnectAttempt: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastPacketSentNs: UInt64 = 0

    // Stats counters (networkQueue only, flushed every 1s)
    private var framesSentInWindow: Int = 0
    private var bytesSentInWindow: Int = 0
    private var statsWindowStartNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    // MARK: Lifecycle

    public override init() {
        self.previewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
        self.previewLayer.videoGravity = .resizeAspectFill
        super.init()
    }

    deinit {
        stop()
    }

    // MARK: Public Control API

    /// Starts camera capture and connects TCP stream to `host:port`.
    public func start(host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            publishOnMain {
                self.lastError = "Target host is empty"
                self.state = .failed("No Host")
            }
            return
        }
        guard port > 0 else {
            publishOnMain {
                self.lastError = "Invalid port"
                self.state = .failed("Invalid Port")
            }
            return
        }

        let initialCodec = RemoteCameraSettings.preferredCodec
        let initialRotation = RemoteCameraSettings.defaultRotation

        publishOnMain {
            self.targetHost = trimmedHost
            self.targetPort = port
            self.codec = initialCodec
            self.rotation = initialRotation
            self.lastError = nil
            self.state = .connecting
            self.currentFPS = 0
            self.currentBitrateKbps = 0
        }

        encodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeCodec = initialCodec
            self.activeRotation = initialRotation
            self.forceNextKeyframe = true
            self.lastJPEGTimeNs = 0
        }

        requestCameraAccessAndStart(host: trimmedHost, port: port)
    }

    /// Updates target endpoint and reconnects if currently active.
    public func updateEndpoint(host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0 else { return }

        publishOnMain {
            self.targetHost = trimmedHost
            self.targetPort = port
            self.lastError = nil
        }

        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkHost = trimmedHost
            self.networkPort = port
            if self.isStreamingDesired {
                self.reconnectAttempt = 0
                self.teardownConnectionOnly()
                self.publishOnMain { self.state = .connecting }
                self.openConnection()
            }
        }
    }

    /// Cleanly stops TCP connection, VideoToolbox encoder, and AVCaptureSession without blocking caller.
    public func stop() {
        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.isStreamingDesired = false
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.stopHeartbeatTimer()
            self.teardownConnectionOnly()
            self.framesSentInWindow = 0
            self.bytesSentInWindow = 0
        }

        encodeQueue.async { [weak self] in
            self?.destroyCompressionSession()
        }

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.setTorchLocked(false)
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            self.isCaptureActive = false
            self.removeSubjectAreaObserver()
        }

        publishOnMain {
            self.isTorchOn = false
            self.currentFPS = 0
            self.currentBitrateKbps = 0
            self.state = .disconnected
        }
    }

    /// Toggles between H.264 (`0x01`) and JPEG (`0x02`) live without dropping the TCP connection.
    public func toggleCodec() {
        let next: RemoteCameraCodec = (codec == .h264) ? .jpeg : .h264
        setCodec(next)
    }

    public func setCodec(_ newCodec: RemoteCameraCodec) {
        guard newCodec == .h264 || newCodec == .jpeg else { return }
        RemoteCameraSettings.preferredCodec = newCodec
        publishOnMain {
            self.codec = newCodec
        }
        encodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeCodec = newCodec
            if newCodec == .h264 {
                self.forceNextKeyframe = true
            } else {
                self.destroyCompressionSession()
                self.lastJPEGTimeNs = 0
            }
        }
    }

    /// Switches between rear and front cameras.
    public func flipCamera() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            let desiredPosition: AVCaptureDevice.Position = (self.activePosition == .back) ? .front : .back
            guard let newDevice = Self.cameraDevice(for: desiredPosition) else { return }

            self.setTorchLocked(false)

            do {
                let newInput = try AVCaptureDeviceInput(device: newDevice)
                self.captureSession.beginConfiguration()
                if let existingInput = self.activeVideoInput {
                    self.captureSession.removeInput(existingInput)
                }
                if self.captureSession.canAddInput(newInput) {
                    self.captureSession.addInput(newInput)
                    self.activeVideoInput = newInput
                    self.activeVideoDevice = newDevice
                    self.activePosition = desiredPosition
                    self.configureCameraContinuousAutoFocus(newDevice)
                    self.installSubjectAreaObserver(for: newDevice)
                } else if let existingInput = self.activeVideoInput,
                          self.captureSession.canAddInput(existingInput) {
                    self.captureSession.addInput(existingInput)
                }
                self.captureSession.commitConfiguration()

                let mirror = (desiredPosition == .front) && RemoteCameraSettings.mirrorFrontCamera
                let torchAvailable = newDevice.hasTorch && newDevice.isTorchAvailable

                self.encodeQueue.async { [weak self] in
                    self?.activeMirror = mirror
                    self?.forceNextKeyframe = true
                }

                self.publishOnMain {
                    self.cameraPosition = desiredPosition
                    self.mirrorHorizontal = mirror
                    self.isTorchOn = false
                    self.isTorchAvailable = torchAvailable
                }
            } catch {
                self.publishOnMain {
                    self.lastError = "Camera switch failed: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Toggles flashlight torch (rear camera only).
    public func toggleTorch() {
        captureQueue.async { [weak self] in
            guard let self = self, let device = self.activeVideoDevice, device.hasTorch else { return }
            let nextState = (device.torchMode == .off)
            self.setTorchLocked(nextState)
        }
    }

    /// Cycles clockwise rotation 0° -> 90° -> 180° -> 270° -> 0°.
    public func cycleRotation() {
        let next = rotation.next()
        setRotation(next)
    }

    public func setRotation(_ newRotation: RemoteCameraRotation) {
        RemoteCameraSettings.defaultRotation = newRotation
        publishOnMain {
            self.rotation = newRotation
        }
        encodeQueue.async { [weak self] in
            self?.activeRotation = newRotation
        }
    }

    /// Tap-to-focus & auto-expose at a normalized device point `(0..1, 0..1)` from `previewLayer.captureDevicePointConverted(fromLayerPoint:)`.
    public func focus(at devicePoint: CGPoint) {
        captureQueue.async { [weak self] in
            guard let self = self, let device = self.activeVideoDevice else { return }
            let clamped = CGPoint(
                x: min(max(devicePoint.x, 0.0), 1.0),
                y: min(max(devicePoint.y, 0.0), 1.0)
            )
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clamped
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = clamped
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            } catch {
                // Ignore transient focus lock errors.
            }
        }
    }

    // MARK: Camera Permission & Capture Setup

    private func requestCameraAccessAndStart(host: String, port: UInt16) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            startCaptureAndNetwork(host: host, port: port)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    self.startCaptureAndNetwork(host: host, port: port)
                } else {
                    self.publishOnMain {
                        self.lastError = "Camera permission denied. Enable in Settings."
                        self.state = .failed("Camera Denied")
                    }
                }
            }
        case .denied, .restricted:
            publishOnMain {
                self.lastError = "Camera permission denied. Enable in Settings."
                self.state = .failed("Camera Denied")
            }
        @unknown default:
            publishOnMain {
                self.lastError = "Camera unavailable"
                self.state = .failed("Camera Error")
            }
        }
    }

    private func startCaptureAndNetwork(host: String, port: UInt16) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.configureCaptureSessionIfNeeded()
                if !self.captureSession.isRunning {
                    self.captureSession.startRunning()
                }
                self.isCaptureActive = true

                let mirror = (self.activePosition == .front) && RemoteCameraSettings.mirrorFrontCamera
                let torchAvailable = self.activeVideoDevice?.hasTorch == true && self.activeVideoDevice?.isTorchAvailable == true

                self.encodeQueue.async { [weak self] in
                    self?.activeMirror = mirror
                }
                self.publishOnMain {
                    self.cameraPosition = self.activePosition
                    self.mirrorHorizontal = mirror
                    self.isTorchAvailable = torchAvailable
                }
            } catch {
                self.publishOnMain {
                    self.lastError = "Camera error: \(error.localizedDescription)"
                    self.state = .failed("Camera Error")
                }
                return
            }

            self.networkQueue.async { [weak self] in
                guard let self = self else { return }
                self.networkHost = host
                self.networkPort = port
                self.isStreamingDesired = true
                self.reconnectAttempt = 0
                self.teardownConnectionOnly()
                self.startHeartbeatTimer()
                self.openConnection()
            }
        }
    }

    private func configureCaptureSessionIfNeeded() throws {
        if isCaptureConfigured {
            return
        }

        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        if captureSession.canSetSessionPreset(.hd1280x720) {
            captureSession.sessionPreset = .hd1280x720
        } else if captureSession.canSetSessionPreset(.high) {
            captureSession.sessionPreset = .high
        }

        guard let device = Self.cameraDevice(for: activePosition) ?? AVCaptureDevice.default(for: .video) else {
            throw NSError(domain: "RemoteCamera", code: -1, userInfo: [NSLocalizedDescriptionKey: "No camera device available"])
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else {
            throw NSError(domain: "RemoteCamera", code: -2, userInfo: [NSLocalizedDescriptionKey: "Unable to add camera input"])
        }
        captureSession.addInput(input)
        activeVideoDevice = device
        activeVideoInput = input
        activePosition = device.position

        configureCameraContinuousAutoFocus(device)
        installSubjectAreaObserver(for: device)

        videoDataOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(self, queue: encodeQueue)

        guard captureSession.canAddOutput(videoDataOutput) else {
            throw NSError(domain: "RemoteCamera", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unable to add video output"])
        }
        captureSession.addOutput(videoDataOutput)

        isCaptureConfigured = true
    }

    private static func cameraDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return wide
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInDualCamera, .builtInTripleCamera],
            mediaType: .video,
            position: position
        )
        return discovery.devices.first
    }

    private func configureCameraContinuousAutoFocus(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        } catch {
            // Non-fatal configuration failure.
        }
    }

    private func installSubjectAreaObserver(for device: AVCaptureDevice) {
        removeSubjectAreaObserver()
        subjectAreaObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceSubjectAreaDidChange,
            object: device,
            queue: nil
        ) { [weak self] _ in
            self?.captureQueue.async {
                guard let self = self, let current = self.activeVideoDevice else { return }
                self.configureCameraContinuousAutoFocus(current)
            }
        }
    }

    private func removeSubjectAreaObserver() {
        if let observer = subjectAreaObserver {
            NotificationCenter.default.removeObserver(observer)
            subjectAreaObserver = nil
        }
    }

    private func setTorchLocked(_ on: Bool) {
        guard let device = activeVideoDevice, device.hasTorch else {
            publishOnMain { self.isTorchOn = false }
            return
        }
        do {
            try device.lockForConfiguration()
            if on && device.isTorchModeSupported(.on) {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
            } else if device.isTorchModeSupported(.off) {
                device.torchMode = .off
            }
            let actualOn = device.torchMode == .on
            device.unlockForConfiguration()
            publishOnMain { self.isTorchOn = actualOn }
        } catch {
            publishOnMain { self.isTorchOn = false }
        }
    }

    // MARK: Video Encoding (encodeQueue only)

    private func currentPTSMs() -> UInt32 {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= streamOriginUptimeNs ? (nowNs - streamOriginUptimeNs) : 0
        return UInt32(truncatingIfNeeded: elapsedNs / 1_000_000)
    }

    private func ensureCompressionSession(width: Int32, height: Int32) -> VTCompressionSession? {
        if let existing = compressionSession, encodedWidth == width, encodedHeight == height {
            return existing
        }

        destroyCompressionSession()

        var sessionOut: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )

        guard status == noErr, let session = sessionOut else {
            publishOnMain {
                self.lastError = "H.264 encoder init failed (\(status))"
            }
            return nil
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)

        let averageBitrate: Int = 2_000_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: averageBitrate))

        let byteLimitPerSec = NSNumber(value: 3_000_000 / 8)
        let oneSecond = NSNumber(value: 1)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [byteLimitPerSec, oneSecond] as CFArray)

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 30))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 30))

        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        encodedWidth = width
        encodedHeight = height
        forceNextKeyframe = true
        return session
    }

    private func destroyCompressionSession() {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        encodedWidth = 0
        encodedHeight = 0
    }

    private func encodeH264(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else { return }

        guard let session = ensureCompressionSession(width: width, height: height) else { return }

        var frameProperties: CFDictionary?
        if forceNextKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceNextKeyframe = false
        }

        let rotationSnapshot = activeRotation
        let mirrorSnapshot = activeMirror
        let ptsMs = currentPTSMs()

        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: &infoFlags
        ) { [weak self] encodeStatus, flags, sampleBuffer in
            guard let self = self,
                  encodeStatus == noErr,
                  !flags.contains(.frameDropped),
                  let sampleBuffer = sampleBuffer else {
                return
            }

            guard let annexBFrame = RemoteCameraH264Converter.extractAnnexB(from: sampleBuffer),
                  !annexBFrame.data.isEmpty else {
                return
            }

            var packetFlags: RemoteCameraFlags = []
            if annexBFrame.isKeyframe {
                packetFlags.insert(.keyframe)
            }
            if mirrorSnapshot {
                packetFlags.insert(.mirrorHorizontal)
            }

            guard let packet = try? RemoteCameraHeader.makePacket(
                codec: .h264,
                flags: packetFlags,
                rotationQuarters: rotationSnapshot,
                width: annexBFrame.width,
                height: annexBFrame.height,
                ptsMs: ptsMs,
                payload: annexBFrame.data
            ) else {
                return
            }

            self.enqueueVideoPacket(packet, isKeyframe: annexBFrame.isKeyframe)
        }

        if status != noErr {
            // Re-create session on transient VideoToolbox error (e.g., background/foreground).
            destroyCompressionSession()
        }
    }

    private func encodeJPEG(pixelBuffer: CVPixelBuffer) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if lastJPEGTimeNs > 0 && nowNs - lastJPEGTimeNs < jpegMinIntervalNs {
            return
        }
        lastJPEGTimeNs = nowNs

        let width = UInt16(clamping: CVPixelBufferGetWidth(pixelBuffer))
        let height = UInt16(clamping: CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): jpegQuality
        ]

        guard let jpegData = ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: jpegColorSpace,
            options: options
        ), !jpegData.isEmpty else {
            return
        }

        var packetFlags: RemoteCameraFlags = [.keyframe]
        if activeMirror {
            packetFlags.insert(.mirrorHorizontal)
        }

        guard let packet = try? RemoteCameraHeader.makePacket(
            codec: .jpeg,
            flags: packetFlags,
            rotationQuarters: activeRotation,
            width: width,
            height: height,
            ptsMs: currentPTSMs(),
            payload: jpegData
        ) else {
            return
        }

        enqueueVideoPacket(packet, isKeyframe: true)
    }

    // MARK: Network Transport & Backpressure (networkQueue only)

    private func openConnection() {
        guard isStreamingDesired else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: networkPort) else {
            publishOnMain {
                self.lastError = "Invalid port \(self.networkPort)"
                self.state = .failed("Invalid Port")
            }
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.prohibitedInterfaceTypes = []

        let endpointHost = NWEndpoint.Host(networkHost)
        let newConnection = NWConnection(host: endpointHost, port: nwPort, using: parameters)
        self.connection = newConnection
        self.isConnectionReady = false
        self.isSending = false
        self.pendingPacket = nil

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] newState in
            guard let self = self, let conn = newConnection, self.connection === conn else { return }
            self.handleConnectionStateChange(newState)
        }

        newConnection.start(queue: networkQueue)
    }

    private func handleConnectionStateChange(_ newState: NWConnection.State) {
        switch newState {
        case .ready:
            isConnectionReady = true
            reconnectAttempt = 0
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            lastPacketSentNs = 0
            statsWindowStartNs = DispatchTime.now().uptimeNanoseconds
            framesSentInWindow = 0
            bytesSentInWindow = 0

            encodeQueue.async { [weak self] in
                self?.forceNextKeyframe = true
            }

            publishOnMain {
                self.lastError = nil
                self.state = .streaming
            }

            // Kick off an immediate heartbeat so the receiver knows we connected even before the first frame arrives.
            enqueueHeartbeatLocked()

        case .waiting(let error):
            isConnectionReady = false
            publishOnMain {
                self.lastError = error.localizedDescription
                self.state = .connecting
            }
            scheduleReconnect()

        case .failed(let error):
            isConnectionReady = false
            publishOnMain {
                self.lastError = error.localizedDescription
                if self.isStreamingDesired {
                    self.state = .connecting
                } else {
                    self.state = .failed(error.localizedDescription)
                }
            }
            scheduleReconnect()

        case .cancelled:
            isConnectionReady = false

        default:
            break
        }
    }

    private func scheduleReconnect() {
        guard isStreamingDesired else { return }
        teardownConnectionOnly()

        let delays: [TimeInterval] = [0.5, 1.0, 2.0, 4.0, 5.0]
        let delay = delays[min(reconnectAttempt, delays.count - 1)]
        reconnectAttempt += 1

        reconnectWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.isStreamingDesired else { return }
            self.openConnection()
        }
        reconnectWorkItem = workItem
        networkQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func teardownConnectionOnly() {
        isConnectionReady = false
        isSending = false
        pendingPacket = nil
        if let conn = connection {
            conn.stateUpdateHandler = nil
            conn.cancel()
            connection = nil
        }
    }

    private func enqueueVideoPacket(_ data: Data, isKeyframe: Bool) {
        networkQueue.async { [weak self] in
            guard let self = self, self.isStreamingDesired, self.isConnectionReady else { return }
            let incoming = PendingPacket(data: data, isKeyframe: isKeyframe, isHeartbeat: false)

            if self.isSending {
                // Drop-oldest backpressure: never grow a latency queue.
                // Prefer preserving an unsent keyframe unless replaced by a newer keyframe.
                if let existing = self.pendingPacket, existing.isKeyframe && !incoming.isKeyframe {
                    return
                }
                self.pendingPacket = incoming
            } else {
                self.sendNowLocked(incoming)
            }
        }
    }

    private func enqueueHeartbeatLocked() {
        guard isStreamingDesired, isConnectionReady else { return }
        if isSending || pendingPacket != nil {
            return
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= streamOriginUptimeNs ? (nowNs - streamOriginUptimeNs) : 0
        let ptsMs = UInt32(truncatingIfNeeded: elapsedNs / 1_000_000)
        let packet = RemoteCameraHeader.makeHeartbeatPacket(ptsMs: ptsMs)
        sendNowLocked(PendingPacket(data: packet, isKeyframe: false, isHeartbeat: true))
    }

    private func sendNowLocked(_ packet: PendingPacket) {
        guard let conn = connection, isConnectionReady else { return }
        isSending = true
        let byteCount = packet.data.count
        let isHeartbeat = packet.isHeartbeat

        conn.send(content: packet.data, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self = self, let conn = conn, self.connection === conn else { return }
            self.isSending = false

            if let error = error {
                self.publishOnMain {
                    self.lastError = error.localizedDescription
                    if self.isStreamingDesired {
                        self.state = .connecting
                    }
                }
                self.scheduleReconnect()
                return
            }

            self.lastPacketSentNs = DispatchTime.now().uptimeNanoseconds
            if !isHeartbeat {
                self.framesSentInWindow += 1
            }
            self.bytesSentInWindow += byteCount

            if let next = self.pendingPacket {
                self.pendingPacket = nil
                self.sendNowLocked(next)
            }
        })
    }

    private func startHeartbeatTimer() {
        stopHeartbeatTimer()
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isStreamingDesired else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds

            // 1. Flush FPS & bitrate stats once per second.
            let elapsedStatsNs = nowNs >= self.statsWindowStartNs ? (nowNs - self.statsWindowStartNs) : 0
            if elapsedStatsNs >= 500_000_000 {
                let elapsedSec = Double(elapsedStatsNs) / 1_000_000_000.0
                let fps = Double(self.framesSentInWindow) / elapsedSec
                let kbps = (Double(self.bytesSentInWindow) * 8.0 / 1000.0) / elapsedSec
                self.framesSentInWindow = 0
                self.bytesSentInWindow = 0
                self.statsWindowStartNs = nowNs
                self.publishOnMain {
                    self.currentFPS = fps
                    self.currentBitrateKbps = kbps
                }
            }

            // 2. Send 0x7F heartbeat if no packet was transmitted in the last ~950 ms.
            if self.isConnectionReady {
                let sinceLastSendNs = (self.lastPacketSentNs > 0 && nowNs >= self.lastPacketSentNs)
                    ? (nowNs - self.lastPacketSentNs)
                    : UInt64.max
                if sinceLastSendNs >= 950_000_000 {
                    self.enqueueHeartbeatLocked()
                }
            }
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeatTimer() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    // MARK: Helper

    private func publishOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension RemoteCameraStreamer: AVCaptureVideoDataOutputSampleBufferDelegate {
    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        switch activeCodec {
        case .h264:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            encodeH264(pixelBuffer: pixelBuffer, pts: pts)
        case .jpeg:
            encodeJPEG(pixelBuffer: pixelBuffer)
        case .heartbeat:
            break
        }
    }
}
