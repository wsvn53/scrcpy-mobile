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
        case .disconnected: return NSLocalizedString("Stopped", comment: "Remote camera status: stopped")
        case .connecting: return NSLocalizedString("Connecting…", comment: "Remote camera status: connecting")
        case .streaming: return NSLocalizedString("LIVE", comment: "Remote camera status: live")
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
    public static let transferModeKey = "settings.remote_camera.transfer_mode"
    public static let resolutionKey = "settings.remote_camera.resolution"
    public static let rotationKey = "settings.remote_camera.rotation"
    public static let mirrorFrontKey = "settings.remote_camera.mirror_front"
    public static let autoFollowCameraKey = "settings.remote_camera.auto_follow_camera"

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

    public static var transferMode: RemoteCameraTransferMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: transferModeKey),
               let mode = RemoteCameraTransferMode(rawValue: raw) {
                return mode
            }
            // Migrate legacy JPEG selection if present; otherwise default to H.264 All-Intra (~20 Mbps).
            let legacyCodecRaw = UserDefaults.standard.integer(forKey: codecKey)
            if legacyCodecRaw == Int(RemoteCameraCodec.jpeg.rawValue) {
                return .jpeg
            }
            return .h264AllIntra
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: transferModeKey)
            UserDefaults.standard.set(Int(newValue.wireCodec.rawValue), forKey: codecKey)
        }
    }

    public static var preferredResolution: RemoteCameraResolution {
        get {
            if let raw = UserDefaults.standard.string(forKey: resolutionKey),
               let res = RemoteCameraResolution(rawValue: raw) {
                return res
            }
            return .p720
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: resolutionKey)
        }
    }

    public static var preferredCodec: RemoteCameraCodec {
        get {
            transferMode.wireCodec
        }
        set {
            switch newValue {
            case .hevc:
                transferMode = .hevcAllIntra
            case .h264:
                if transferMode != .h264AllIntra && transferMode != .h264HighBitrate {
                    transferMode = .h264AllIntra
                }
            case .rawNV12:
                transferMode = .rawNV12
            case .jpeg:
                transferMode = .jpeg
            case .heartbeat:
                break
            }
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

    public static var autoFollowCamera: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoFollowCameraKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoFollowCameraKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoFollowCameraKey)
        }
    }
}

// MARK: - Streamer Implementation

public final class RemoteCameraStreamer: NSObject, ObservableObject {
    // MARK: Published UI State (always mutated on main thread)

    @Published public private(set) var state: RemoteCameraStreamState = .disconnected
    @Published public private(set) var transferMode: RemoteCameraTransferMode = RemoteCameraSettings.transferMode
    @Published public private(set) var resolution: RemoteCameraResolution = RemoteCameraSettings.preferredResolution
    @Published public private(set) var codec: RemoteCameraCodec = RemoteCameraSettings.transferMode.wireCodec
    @Published public private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published public private(set) var isTorchOn: Bool = false
    @Published public private(set) var isTorchAvailable: Bool = false
    @Published public private(set) var rotation: RemoteCameraRotation = RemoteCameraSettings.defaultRotation
    @Published public private(set) var mirrorHorizontal: Bool = false
    @Published public private(set) var targetHost: String = ""
    @Published public private(set) var targetPort: UInt16 = RemoteCameraSettings.defaultPort
    @Published public private(set) var currentFPS: Double = 0
    @Published public private(set) var currentBitrateKbps: Double = 0
    @Published public private(set) var isCaptureRunning: Bool = false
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
    private var hasLoggedFirstCapturedFrame = false
    private var activePosition: AVCaptureDevice.Position = .back
    private var activeResolution: RemoteCameraResolution = RemoteCameraSettings.preferredResolution
    private var frontMirrorEnabled: Bool = RemoteCameraSettings.mirrorFrontCamera
    private var backMirrorEnabled: Bool = false
    private var subjectAreaObserver: NSObjectProtocol?

    // MARK: Encoding State (encodeQueue only)

    private var activeTransferMode: RemoteCameraTransferMode = RemoteCameraSettings.transferMode
    private var activeCodec: RemoteCameraCodec = RemoteCameraSettings.transferMode.wireCodec
    private var activeRotation: RemoteCameraRotation = RemoteCameraSettings.defaultRotation
    private var activeMirror: Bool = false
    private var compressionSession: VTCompressionSession?
    private var compressionSessionWireCodec: RemoteCameraCodec = .h264
    private var encodedWidth: Int32 = 0
    private var encodedHeight: Int32 = 0
    private var encodedTransferMode: RemoteCameraTransferMode?
    private var forceNextKeyframe: Bool = true
    private var lastJPEGTimeNs: UInt64 = 0
    private let jpegMinIntervalNs: UInt64 = 66_666_667 // ~15 fps
    private let jpegQuality: CGFloat = 0.78
    private lazy var ciContext: CIContext = CIContext(options: [.useSoftwareRenderer: false])
    private let jpegColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    private let streamOriginUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    // MARK: Network State (networkQueue only)

    private var connection: NWConnection?
    private var isStreamingDesired = false
    private var isConnectionReady = false
    private var backpressureQueue = RemoteCameraBackpressureQueue(maxInterFrameQueueDepth: 2)
    private var networkTransferMode: RemoteCameraTransferMode = RemoteCameraSettings.transferMode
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
        reconnectWorkItem?.cancel()
        heartbeatTimer?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
        }
        if let observer = subjectAreaObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
    }

    // MARK: Public Control API

    /// Starts camera capture and connects TCP stream to `host:port`.
    public func start(host: String, port: UInt16, initialPosition: AVCaptureDevice.Position? = nil) {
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

        let initialMode = RemoteCameraSettings.transferMode
        let initialResolution = RemoteCameraSettings.preferredResolution
        let initialRotation = RemoteCameraSettings.defaultRotation
        let initialFrontMirror = RemoteCameraSettings.mirrorFrontCamera

        publishOnMain {
            self.targetHost = trimmedHost
            self.targetPort = port
            self.transferMode = initialMode
            self.resolution = initialResolution
            self.codec = initialMode.wireCodec
            self.rotation = initialRotation
            if let requestedPosition = initialPosition {
                self.cameraPosition = requestedPosition
            }
            self.lastError = nil
            self.state = .connecting
            self.currentFPS = 0
            self.currentBitrateKbps = 0
        }

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeResolution = initialResolution
            self.frontMirrorEnabled = initialFrontMirror
            self.backMirrorEnabled = false
            if let requestedPosition = initialPosition {
                self.activePosition = requestedPosition
            }
        }

        encodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeTransferMode = initialMode
            self.activeCodec = initialMode.wireCodec
            self.activeRotation = initialRotation
            self.destroyCompressionSession()
            self.forceNextKeyframe = true
            self.lastJPEGTimeNs = 0
        }

        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkTransferMode = initialMode
            self.backpressureQueue.clearPending(awaitingKeyframe: !initialMode.isAllIndependentFrames)
        }

        requestCameraAccessAndStart(host: trimmedHost, port: port, initialPosition: initialPosition)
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
            self.isCaptureRunning = false
            self.currentFPS = 0
            self.currentBitrateKbps = 0
            self.state = .disconnected
        }
    }

    /// Cycles among the 3 primary transfer modes live without dropping the TCP connection.
    public func cycleTransferMode() {
        let modes = RemoteCameraTransferMode.primaryModes
        if let idx = modes.firstIndex(of: transferMode) {
            let next = modes[(idx + 1) % modes.count]
            setTransferMode(next)
        } else {
            setTransferMode(.h264AllIntra)
        }
    }

    /// Switches transfer/encoding mode live without dropping the TCP connection.
    public func setTransferMode(_ newMode: RemoteCameraTransferMode) {
        RemoteCameraSettings.transferMode = newMode
        publishOnMain {
            self.transferMode = newMode
            self.codec = newMode.wireCodec
        }
        encodeQueue.async { [weak self] in
            guard let self = self else { return }
            let previousMode = self.activeTransferMode
            self.activeTransferMode = newMode
            self.activeCodec = newMode.wireCodec
            if previousMode != newMode {
                // Rebuild VideoToolbox session cleanly when encoder profile/GOP/mode changes.
                self.destroyCompressionSession()
            }
            self.forceNextKeyframe = true
            self.lastJPEGTimeNs = 0
        }
        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkTransferMode = newMode
            self.backpressureQueue.clearPending(awaitingKeyframe: !newMode.isAllIndependentFrames)
        }
    }

    /// Legacy toggle kept for compatibility; cycles transfer mode.
    public func toggleCodec() {
        cycleTransferMode()
    }

    public func setCodec(_ newCodec: RemoteCameraCodec) {
        switch newCodec {
        case .hevc:
            setTransferMode(.hevcAllIntra)
        case .h264:
            setTransferMode(.h264AllIntra)
        case .rawNV12:
            setTransferMode(.rawNV12)
        case .jpeg:
            setTransferMode(.jpeg)
        case .heartbeat:
            break
        }
    }

    /// Toggles capture resolution between 720p and 1080p live.
    public func toggleResolution() {
        setResolution(resolution.toggled())
    }

    /// Reconfigures capture preset and encoder cleanly for the requested resolution.
    public func setResolution(_ newResolution: RemoteCameraResolution) {
        RemoteCameraSettings.preferredResolution = newResolution
        publishOnMain {
            self.resolution = newResolution
        }
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeResolution = newResolution
            if self.isCaptureConfigured {
                self.applyCaptureResolutionLocked(newResolution)
            }
        }
        encodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.destroyCompressionSession()
            self.forceNextKeyframe = true
            self.lastJPEGTimeNs = 0
        }
        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.backpressureQueue.clearPending(awaitingKeyframe: !self.networkTransferMode.isAllIndependentFrames)
        }
    }

    /// Toggles horizontal mirror flag (`FLAG_MIRROR_HORIZONTAL 0x04`) in real time for the active camera.
    public func toggleMirror() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            let current = (self.activePosition == .front) ? self.frontMirrorEnabled : self.backMirrorEnabled
            self.applyMirrorLocked(!current)
        }
    }

    /// Explicitly sets horizontal mirror flag (`FLAG_MIRROR_HORIZONTAL 0x04`) for the active camera.
    public func setMirrorHorizontal(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            self?.applyMirrorLocked(enabled)
        }
    }

    private func applyMirrorLocked(_ enabled: Bool) {
        if activePosition == .front {
            frontMirrorEnabled = enabled
        } else {
            backMirrorEnabled = enabled
        }
        encodeQueue.async { [weak self] in
            self?.activeMirror = enabled
        }
        publishOnMain {
            self.mirrorHorizontal = enabled
        }
    }

    /// Updates the default front-camera mirror preference and applies immediately if currently on front camera.
    public func setMirrorFrontDefault(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.frontMirrorEnabled = enabled
            if self.activePosition == .front {
                self.applyMirrorLocked(enabled)
            }
        }
    }

    /// Switches between rear and front cameras.
    public func flipCamera() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            let desiredPosition: AVCaptureDevice.Position = (self.activePosition == .back) ? .front : .back
            self.switchCameraLocked(to: desiredPosition)
        }
    }

    /// Explicitly switches the active camera to `.back` or `.front` (no-op if already at that position).
    public func setCameraPosition(_ desiredPosition: AVCaptureDevice.Position) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.isCaptureConfigured {
                self.activePosition = desiredPosition
                let mirror = (desiredPosition == .front) ? self.frontMirrorEnabled : self.backMirrorEnabled
                self.encodeQueue.async { [weak self] in
                    self?.activeMirror = mirror
                }
                self.publishOnMain {
                    self.cameraPosition = desiredPosition
                    self.mirrorHorizontal = mirror
                }
                return
            }
            if self.activeVideoDevice?.position == desiredPosition && self.activePosition == desiredPosition {
                return
            }
            self.switchCameraLocked(to: desiredPosition)
        }
    }

    private func switchCameraLocked(to desiredPosition: AVCaptureDevice.Position) {
        guard let newDevice = Self.cameraDevice(for: desiredPosition) else { return }

        setTorchLocked(false)

        do {
            let newInput = try AVCaptureDeviceInput(device: newDevice)
            captureSession.beginConfiguration()
            if let existingInput = activeVideoInput {
                captureSession.removeInput(existingInput)
            }
            if captureSession.canAddInput(newInput) {
                captureSession.addInput(newInput)
                activeVideoInput = newInput
                activeVideoDevice = newDevice
                activePosition = desiredPosition
                applySessionPresetLocked(for: activeResolution)
                configureCameraContinuousAutoFocus(newDevice)
                configureCameraFrameRate(newDevice, targetFPS: 30)
                installSubjectAreaObserver(for: newDevice)
            } else if let existingInput = activeVideoInput,
                      captureSession.canAddInput(existingInput) {
                captureSession.addInput(existingInput)
            }
            captureSession.commitConfiguration()

            let mirror = (desiredPosition == .front) ? frontMirrorEnabled : backMirrorEnabled
            let torchAvailable = newDevice.hasTorch && newDevice.isTorchAvailable

            encodeQueue.async { [weak self] in
                self?.activeMirror = mirror
                self?.forceNextKeyframe = true
            }

            publishOnMain {
                self.cameraPosition = desiredPosition
                self.mirrorHorizontal = mirror
                self.isTorchOn = false
                self.isTorchAvailable = torchAvailable
            }
        } catch {
            publishOnMain {
                self.lastError = "Camera switch failed: \(error.localizedDescription)"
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

    private func requestCameraAccessAndStart(host: String, port: UInt16, initialPosition: AVCaptureDevice.Position?) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        print("📷 [RemoteCamera] start requested -> \(host):\(port) authStatus=\(status.rawValue) initialPos=\(initialPosition?.rawValue ?? -1)")
        switch status {
        case .authorized:
            startCaptureAndNetwork(host: host, port: port, initialPosition: initialPosition)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self = self else { return }
                print("📷 [RemoteCamera] camera permission prompt result: granted=\(granted)")
                if granted {
                    self.startCaptureAndNetwork(host: host, port: port, initialPosition: initialPosition)
                } else {
                    self.publishOnMain {
                        self.lastError = "Camera permission denied. Enable in Settings."
                        self.state = .failed("Camera Denied")
                    }
                }
            }
        case .denied, .restricted:
            print("⚠️ [RemoteCamera] Camera permission denied or restricted (status=\(status.rawValue))")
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

    private func startCaptureAndNetwork(host: String, port: UInt16, initialPosition: AVCaptureDevice.Position?) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                self.hasLoggedFirstCapturedFrame = false
                if let targetPos = initialPosition {
                    self.activePosition = targetPos
                }
                try self.configureCaptureSessionIfNeeded()
                if let targetPos = initialPosition, self.activeVideoDevice?.position != targetPos {
                    self.switchCameraLocked(to: targetPos)
                }
                self.applyCaptureResolutionLocked(self.activeResolution)
                if !self.captureSession.isRunning {
                    self.captureSession.startRunning()
                }
                self.isCaptureActive = self.captureSession.isRunning
                print("📷 [RemoteCamera] AVCaptureSession running=\(self.captureSession.isRunning) pos=\(self.activePosition.rawValue) preset=\(self.captureSession.sessionPreset.rawValue)")

                let mirror = (self.activePosition == .front) ? self.frontMirrorEnabled : self.backMirrorEnabled
                let torchAvailable = self.activeVideoDevice?.hasTorch == true && self.activeVideoDevice?.isTorchAvailable == true

                self.encodeQueue.async { [weak self] in
                    self?.activeMirror = mirror
                }
                let runningNow = self.captureSession.isRunning
                self.publishOnMain {
                    self.cameraPosition = self.activePosition
                    self.mirrorHorizontal = mirror
                    self.isTorchAvailable = torchAvailable
                    self.isCaptureRunning = runningNow
                }
            } catch {
                print("❌ [RemoteCamera] Capture start failed: \(error.localizedDescription)")
                self.publishOnMain {
                    self.isCaptureRunning = false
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

        // Prevent AVCaptureSession from taking over or reconfiguring AVAudioSession
        // while remote scrcpy/VNC audio or background music is playing.
        captureSession.automaticallyConfiguresApplicationAudioSession = false

        applySessionPresetLocked(for: activeResolution)

        guard let device = Self.cameraDevice(for: activePosition) ?? AVCaptureDevice.default(for: .video) else {
            throw NSError(domain: "RemoteCamera", code: -1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("No camera device available", comment: "Camera error")])
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else {
            throw NSError(domain: "RemoteCamera", code: -2, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Unable to add camera input", comment: "Camera error")])
        }
        captureSession.addInput(input)
        activeVideoDevice = device
        activeVideoInput = input
        activePosition = device.position

        configureCameraContinuousAutoFocus(device)
        configureCameraFrameRate(device, targetFPS: 30)
        installSubjectAreaObserver(for: device)

        videoDataOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(self, queue: encodeQueue)

        guard captureSession.canAddOutput(videoDataOutput) else {
            throw NSError(domain: "RemoteCamera", code: -3, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Unable to add video output", comment: "Camera error")])
        }
        captureSession.addOutput(videoDataOutput)

        isCaptureConfigured = true
    }

    private func applySessionPresetLocked(for resolution: RemoteCameraResolution) {
        let desiredPreset: AVCaptureSession.Preset = (resolution == .p1080) ? .hd1920x1080 : .hd1280x720
        if captureSession.canSetSessionPreset(desiredPreset) {
            captureSession.sessionPreset = desiredPreset
        } else if captureSession.canSetSessionPreset(.hd1280x720) {
            captureSession.sessionPreset = .hd1280x720
        } else if captureSession.canSetSessionPreset(.high) {
            captureSession.sessionPreset = .high
        }
    }

    private func applyCaptureResolutionLocked(_ resolution: RemoteCameraResolution) {
        let desiredPreset: AVCaptureSession.Preset = (resolution == .p1080) ? .hd1920x1080 : .hd1280x720
        if captureSession.sessionPreset == desiredPreset {
            return
        }
        captureSession.beginConfiguration()
        applySessionPresetLocked(for: resolution)
        captureSession.commitConfiguration()
        if let device = activeVideoDevice {
            configureCameraContinuousAutoFocus(device)
            configureCameraFrameRate(device, targetFPS: 30)
        }
    }

    private func configureCameraFrameRate(_ device: AVCaptureDevice, targetFPS: Int32) {
        let targetRate = Double(targetFPS)
        let supportsTarget = device.activeFormat.videoSupportedFrameRateRanges.contains { range in
            range.minFrameRate <= targetRate && targetRate <= range.maxFrameRate
        }
        guard supportsTarget else { return }

        let frameDuration = CMTime(value: 1, timescale: targetFPS)
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            device.unlockForConfiguration()
        } catch {
            // Non-fatal frame rate lock failure.
        }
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

    private func createCompressionSession(
        width: Int32,
        height: Int32,
        codecType: CMVideoCodecType,
        preferHardware: Bool
    ) -> (session: VTCompressionSession?, status: OSStatus) {
        var encoderSpec: CFDictionary?
        if preferHardware {
            if #available(iOS 17.4, *) {
                encoderSpec = [
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue
                ] as CFDictionary
            }
        }

        var sessionOut: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: encoderSpec,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        return (sessionOut, status)
    }

    private func ensureCompressionSession(width: Int32, height: Int32, mode: RemoteCameraTransferMode) -> (session: VTCompressionSession, wireCodec: RemoteCameraCodec)? {
        if let existing = compressionSession,
           encodedWidth == width,
           encodedHeight == height,
           encodedTransferMode == mode {
            return (existing, compressionSessionWireCodec)
        }

        destroyCompressionSession()

        let wantsHEVC = (mode == .hevcAllIntra)
        var createdSession: VTCompressionSession?
        var resolvedWireCodec: RemoteCameraCodec = wantsHEVC ? .hevc : .h264
        var lastStatus: OSStatus = noErr

        if wantsHEVC {
            let hwAttempt = createCompressionSession(width: width, height: height, codecType: kCMVideoCodecType_HEVC, preferHardware: true)
            createdSession = hwAttempt.session
            lastStatus = hwAttempt.status

            if createdSession == nil {
                // Retry HEVC without explicit hardware key.
                let defaultAttempt = createCompressionSession(width: width, height: height, codecType: kCMVideoCodecType_HEVC, preferHardware: false)
                createdSession = defaultAttempt.session
                lastStatus = defaultAttempt.status
            }

            if createdSession == nil {
                // Safe fallback to H.264 All-Intra if HEVC encoder is unavailable on this device.
                print("⚠️ [RemoteCamera] HEVC encoder unavailable (status=\(lastStatus)); falling back to H.264 All-Intra")
                let fallbackAttempt = createCompressionSession(width: width, height: height, codecType: kCMVideoCodecType_H264, preferHardware: true)
                createdSession = fallbackAttempt.session
                lastStatus = fallbackAttempt.status
                resolvedWireCodec = .h264
            }
        } else {
            let attempt = createCompressionSession(width: width, height: height, codecType: kCMVideoCodecType_H264, preferHardware: true)
            createdSession = attempt.session
            lastStatus = attempt.status
            resolvedWireCodec = .h264
        }

        guard lastStatus == noErr, let session = createdSession else {
            publishOnMain {
                self.lastError = "\(wantsHEVC ? "H.265" : "H.264") encoder init failed (\(lastStatus))"
            }
            return nil
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: (resolvedWireCodec == .hevc) ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        )
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 30))

        let resolutionTier: RemoteCameraResolution = (max(width, height) >= 1600) ? .p1080 : .p720
        let effectiveMode: RemoteCameraTransferMode = (wantsHEVC && resolvedWireCodec == .h264) ? .h264AllIntra : mode
        let averageBitrate = effectiveMode.targetBitrateBps(for: resolutionTier) ?? 20_000_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: averageBitrate))

        // Deliberately omit any tight 3 Mbps DataRateLimits cap so high-bitrate All-Intra / HD
        // frames never get dropped (.frameDropped) by VideoToolbox rate-control bursts.
        switch effectiveMode {
        case .hevcAllIntra, .h264AllIntra:
            // Every frame is an independent IDR keyframe (with VPS/SPS/PPS or SPS/PPS prepended).
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 1))
        case .h264HighBitrate:
            // Short 15-frame (0.5 s @ 30fps) GOP with no B-frames for low latency & crisp quality.
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 15))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 0.5))
        case .rawNV12, .jpeg:
            break
        }

        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        compressionSessionWireCodec = resolvedWireCodec
        encodedWidth = width
        encodedHeight = height
        encodedTransferMode = mode
        forceNextKeyframe = true
        return (session, resolvedWireCodec)
    }

    private func destroyCompressionSession() {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        compressionSessionWireCodec = .h264
        encodedWidth = 0
        encodedHeight = 0
        encodedTransferMode = nil
    }

    private func encodeVideoToolbox(pixelBuffer: CVPixelBuffer, pts: CMTime, mode: RemoteCameraTransferMode) {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else { return }

        guard let (session, wireCodec) = ensureCompressionSession(width: width, height: height, mode: mode) else { return }

        let isAllIntra = (mode == .hevcAllIntra || mode == .h264AllIntra)
        var frameProperties: CFDictionary?
        if isAllIntra || forceNextKeyframe {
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
            guard let self = self else { return }

            if encodeStatus != noErr || flags.contains(.frameDropped) || sampleBuffer == nil {
                if !isAllIntra {
                    self.encodeQueue.async { [weak self] in
                        self?.forceNextKeyframe = true
                    }
                    self.networkQueue.async { [weak self] in
                        self?.backpressureQueue.noteEncoderDroppedFrame(isIndependentMode: false)
                    }
                }
                return
            }

            guard let sampleBuffer = sampleBuffer else { return }
            let annexBFrame: RemoteCameraAnnexBFrame?
            if wireCodec == .hevc {
                annexBFrame = RemoteCameraHEVCConverter.extractAnnexB(from: sampleBuffer)
            } else {
                annexBFrame = RemoteCameraH264Converter.extractAnnexB(from: sampleBuffer)
            }
            guard let annexBFrame = annexBFrame, !annexBFrame.data.isEmpty else {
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
                codec: wireCodec,
                flags: packetFlags,
                rotationQuarters: rotationSnapshot,
                width: annexBFrame.width,
                height: annexBFrame.height,
                ptsMs: ptsMs,
                payload: annexBFrame.data
            ) else {
                return
            }

            self.enqueueVideoPacket(
                packet,
                isKeyframe: annexBFrame.isKeyframe,
                isIndependentFrame: isAllIntra
            )
        }

        if status != noErr {
            // Re-create session on transient VideoToolbox error (e.g., background/foreground).
            destroyCompressionSession()
            if !isAllIntra {
                networkQueue.async { [weak self] in
                    self?.backpressureQueue.noteEncoderDroppedFrame(isIndependentMode: false)
                }
            }
        }
    }

    private func encodeRawNV12(pixelBuffer: CVPixelBuffer) {
        guard let extracted = RemoteCameraNV12Packer.extractTightNV12(from: pixelBuffer),
              !extracted.data.isEmpty else {
            return
        }

        var packetFlags: RemoteCameraFlags = [.keyframe]
        if activeMirror {
            packetFlags.insert(.mirrorHorizontal)
        }

        guard let packet = try? RemoteCameraHeader.makePacket(
            codec: .rawNV12,
            flags: packetFlags,
            rotationQuarters: activeRotation,
            width: extracted.width,
            height: extracted.height,
            ptsMs: currentPTSMs(),
            payload: extracted.data
        ) else {
            return
        }

        enqueueVideoPacket(packet, isKeyframe: true, isIndependentFrame: true)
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

        enqueueVideoPacket(packet, isKeyframe: true, isIndependentFrame: true)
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
        parameters.serviceClass = .interactiveVideo
        parameters.prohibitedInterfaceTypes = []

        let endpointHost = NWEndpoint.Host(networkHost)
        let newConnection = NWConnection(host: endpointHost, port: nwPort, using: parameters)
        self.connection = newConnection
        self.isConnectionReady = false
        self.backpressureQueue.reset(awaitingKeyframe: !self.networkTransferMode.isAllIndependentFrames)

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] newState in
            guard let self = self, let conn = newConnection, self.connection === conn else { return }
            self.handleConnectionStateChange(newState)
        }

        newConnection.start(queue: networkQueue)
    }

    private func handleConnectionStateChange(_ newState: NWConnection.State) {
        switch newState {
        case .ready:
            print("✅ [RemoteCamera] SCAM stream TCP connected -> \(networkHost):\(networkPort) mode=\(networkTransferMode.rawValue)")
            isConnectionReady = true
            backpressureQueue.reset(awaitingKeyframe: !networkTransferMode.isAllIndependentFrames)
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
            print("⏳ [RemoteCamera] SCAM stream TCP waiting (\(networkHost):\(networkPort)): \(error.localizedDescription)")
            isConnectionReady = false
            publishOnMain {
                self.lastError = error.localizedDescription
                self.state = .connecting
            }
            scheduleReconnect()

        case .failed(let error):
            print("❌ [RemoteCamera] SCAM stream TCP failed (\(networkHost):\(networkPort)): \(error.localizedDescription)")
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
        backpressureQueue.reset(awaitingKeyframe: !networkTransferMode.isAllIndependentFrames)
        if let conn = connection {
            conn.stateUpdateHandler = nil
            conn.cancel()
            connection = nil
        }
    }

    private func enqueueVideoPacket(_ data: Data, isKeyframe: Bool, isIndependentFrame: Bool) {
        networkQueue.async { [weak self] in
            guard let self = self, self.isStreamingDesired, self.isConnectionReady else { return }
            let incoming = RemoteCameraQueuedPacket(
                data: data,
                isKeyframe: isKeyframe,
                isIndependentFrame: isIndependentFrame,
                isHeartbeat: false
            )
            let result = self.backpressureQueue.enqueueVideo(incoming)
            if result.requestImmediateKeyframe {
                self.encodeQueue.async { [weak self] in
                    self?.forceNextKeyframe = true
                }
            }
            if let immediate = result.packetToSendImmediately {
                self.sendNowLocked(immediate)
            }
        }
    }

    private func enqueueHeartbeatLocked() {
        guard isStreamingDesired, isConnectionReady else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= streamOriginUptimeNs ? (nowNs - streamOriginUptimeNs) : 0
        let ptsMs = UInt32(truncatingIfNeeded: elapsedNs / 1_000_000)
        let packet = RemoteCameraHeader.makeHeartbeatPacket(ptsMs: ptsMs)
        let queued = RemoteCameraQueuedPacket(
            data: packet,
            isKeyframe: false,
            isIndependentFrame: true,
            isHeartbeat: true
        )
        if let immediate = backpressureQueue.enqueueHeartbeat(queued) {
            sendNowLocked(immediate)
        }
    }

    private func sendNowLocked(_ packet: RemoteCameraQueuedPacket) {
        guard let conn = connection, isConnectionReady else {
            backpressureQueue.reset(awaitingKeyframe: !networkTransferMode.isAllIndependentFrames)
            return
        }
        let byteCount = packet.data.count
        let isHeartbeat = packet.isHeartbeat

        conn.send(content: packet.data, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self = self, let conn = conn, self.connection === conn else { return }

            if let error = error {
                self.backpressureQueue.reset(awaitingKeyframe: !self.networkTransferMode.isAllIndependentFrames)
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

            if let next = self.backpressureQueue.onSendCompleted() {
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

        if !hasLoggedFirstCapturedFrame {
            hasLoggedFirstCapturedFrame = true
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            print("🎞️ [RemoteCamera] First camera frame captured: \(w)x\(h) mode=\(activeTransferMode.rawValue)")
        }

        switch activeTransferMode {
        case .hevcAllIntra, .h264AllIntra, .h264HighBitrate:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            encodeVideoToolbox(pixelBuffer: pixelBuffer, pts: pts, mode: activeTransferMode)
        case .rawNV12:
            encodeRawNV12(pixelBuffer: pixelBuffer)
        case .jpeg:
            encodeJPEG(pixelBuffer: pixelBuffer)
        }
    }
}
