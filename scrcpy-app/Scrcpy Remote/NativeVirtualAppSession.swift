//
//  NativeVirtualAppSession.swift
//  Scrcpy Remote
//
//  Independent, object-oriented, SDL-free multi-instance virtual app streaming engine.
//  Each iPadOS window owns its own `NativeVirtualAppSession` instance with:
//  - Unique 31-bit `scid` allocated via `NativeVirtualAppResourceAllocator`.
//  - Three dedicated POSIX TCP sockets directly connected to the in-process ADB daemon
//    at `127.0.0.1:<ADBClient.shared().listenPort>` (Shell, Video, Control) — zero
//    global lock contention, zero forward-port conflicts, unlimited concurrent windows.
//  - Real-time parsing of the window's own Android `virtualDisplayId` for isolated
//    device-side screenshots (`screencap -d <id>`).
//  - Hardware H.264/H.265 `CMSampleBuffer` output to its window's `AVSampleBufferDisplayLayer`.
//  - Full touch, multi-touch, scroll, keyboard/text, clipboard, resize (`RESIZE_DISPLAY`),
//    rotation, and in-window app switching (`START_APP`) support.
//

import AVFoundation
import CoreMedia
import Darwin
import Foundation
import UIKit

// MARK: - 1. Lightweight Independent POSIX Socket for Local ADB Server

final class ADBPOSIXSocket {
    enum SocketError: LocalizedError {
        case invalidPort
        case socketCreationFailed(Int32)
        case connectFailed(Int32)
        case closed
        case shortRead
        case writeFailed(Int32)
        case protocolError(String)
        case adbFail(String)

        var errorDescription: String? {
            switch self {
            case .invalidPort:
                return NSLocalizedString("Local ADB daemon port is unavailable.", comment: "ADB socket error")
            case .socketCreationFailed(let code):
                return "socket() failed (\(code))"
            case .connectFailed(let code):
                return "connect() failed (\(code))"
            case .closed:
                return NSLocalizedString("Connection closed.", comment: "ADB socket error")
            case .shortRead:
                return NSLocalizedString("Stream ended unexpectedly.", comment: "ADB socket error")
            case .writeFailed(let code):
                return "send() failed (\(code))"
            case .protocolError(let msg):
                return "ADB protocol error: \(msg)"
            case .adbFail(let msg):
                return msg
            }
        }
    }

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var closed = false

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0 && !closed
    }

    deinit {
        close()
    }

    static func connectLocalADB(port: Int, timeoutSeconds: Double = 5.0) throws -> ADBPOSIXSocket {
        guard port > 0 && port <= 65535 else {
            throw SocketError.invalidPort
        }

        let sockFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sockFD >= 0 else {
            throw SocketError.socketCreationFailed(errno)
        }

        // Prevent SIGPIPE crashes when remote closes unexpectedly
        var noSigPipe: Int32 = 1
        setsockopt(sockFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
        )
        setsockopt(sockFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sockFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sockFD, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result != 0 {
            let err = errno
            Darwin.close(sockFD)
            throw SocketError.connectFailed(err)
        }

        let instance = ADBPOSIXSocket()
        instance.fd = sockFD
        return instance
    }

    func setTCPNoDelay(_ enabled: Bool) {
        lock.lock()
        let currentFD = fd
        lock.unlock()
        guard currentFD >= 0 else { return }
        var flag: Int32 = enabled ? 1 : 0
        setsockopt(currentFD, IPPROTO_TCP, TCP_NODELAY, &flag, socklen_t(MemoryLayout<Int32>.size))
    }

    func setReceiveBufferSize(_ bytes: Int) {
        lock.lock()
        let currentFD = fd
        lock.unlock()
        guard currentFD >= 0 else { return }
        var size = Int32(bytes)
        setsockopt(currentFD, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    func setReadTimeout(seconds: Double) {
        lock.lock()
        let currentFD = fd
        lock.unlock()
        guard currentFD >= 0 else { return }
        var tv = timeval(
            tv_sec: Int(seconds),
            tv_usec: __darwin_suseconds_t((seconds - floor(seconds)) * 1_000_000)
        )
        setsockopt(currentFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func writeAll(_ data: Data) throws {
        guard !data.isEmpty else { return }
        lock.lock()
        let currentFD = fd
        let isClosed = closed
        lock.unlock()
        guard currentFD >= 0 && !isClosed else { throw SocketError.closed }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let n = Darwin.send(currentFD, base.advanced(by: totalSent), data.count - totalSent, 0)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw SocketError.writeFailed(errno)
                }
            }
        }
    }

    func readExact(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var buffer = Data(count: count)
        try readExact(into: &buffer, count: count)
        return buffer
    }

    func readExact(into buffer: inout Data, count: Int) throws {
        guard count > 0 else { return }
        lock.lock()
        let currentFD = fd
        let isClosed = closed
        lock.unlock()
        guard currentFD >= 0 && !isClosed else { throw SocketError.closed }

        if buffer.count < count {
            buffer.count = count
        }

        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw SocketError.closed }
            var totalRead = 0
            while totalRead < count {
                let n = Darwin.recv(currentFD, base.advanced(by: totalRead), count - totalRead, 0)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    throw SocketError.shortRead
                } else if errno == EINTR {
                    continue
                } else {
                    throw SocketError.shortRead
                }
            }
        }
    }

    func readChunk(maxBytes: Int = 4096) -> Data? {
        lock.lock()
        let currentFD = fd
        let isClosed = closed
        lock.unlock()
        guard currentFD >= 0 && !isClosed else { return nil }

        var buffer = [UInt8](repeating: 0, count: maxBytes)
        let n = Darwin.recv(currentFD, &buffer, maxBytes, 0)
        if n > 0 {
            return Data(buffer[0..<n])
        }
        return nil
    }

    func sendADBRequest(_ service: String) throws {
        let encoded = ADBSocketProtocol.encodeCommand(service)
        try writeAll(encoded)

        let statusTagData = try readExact(4)
        let tag = String(decoding: statusTagData, as: UTF8.self)
        if tag == "OKAY" {
            return
        }
        if tag == "FAIL" {
            let lenData = try readExact(4)
            let lenHex = String(decoding: lenData, as: UTF8.self)
            let msgLen = Int(lenHex, radix: 16) ?? 0
            if msgLen > 0 && msgLen < 65536 {
                let msgData = try readExact(msgLen)
                let msg = String(decoding: msgData, as: UTF8.self)
                throw SocketError.adbFail(msg)
            }
            throw SocketError.adbFail("ADB request failed: \(service)")
        }
        throw SocketError.protocolError("Unexpected status '\(tag)' for '\(service)'")
    }

    func switchTransport(serial: String) throws {
        try sendADBRequest("host:transport:\(serial)")
    }

    func close() {
        lock.lock()
        let currentFD = fd
        fd = -1
        closed = true
        lock.unlock()

        if currentFD >= 0 {
            Darwin.shutdown(currentFD, SHUT_RDWR)
            Darwin.close(currentFD)
        }
    }
}

// MARK: - 2. Idempotent Server JAR Deployer (Shared Safe Cache Across Windows)

final class NativeScrcpyServerDeployer {
    static let shared = NativeScrcpyServerDeployer()

    private let deployQueue = DispatchQueue(label: "com.scrcpy.remote.native.deployer")
    private var verifiedSerialSizes: [String: UInt64] = [:]

    private init() {}

    /// Ensures the target Android device is reachable via ADB and has `/data/local/tmp/scrcpy-server.jar`
    /// matching our bundled scrcpy-server binary. Safe to call concurrently from multiple windows.
    func ensureDeviceReadyAndServerDeployed(
        serial: String,
        listenPort: Int,
        forcePush: Bool = false
    ) throws {
        try deployQueue.sync {
            // 1. Fast reachability check via independent TCP transport socket (no ADBClient lock!)
            var transportReachable = false
            if let probe = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.5) {
                defer { probe.close() }
                if (try? probe.switchTransport(serial: serial)) != nil {
                    transportReachable = true
                }
            }

            if !transportReachable {
                var rc: Int32 = -1
                let output = ADBClient.shared().executeADBCommand(["connect", serial], returnCode: &rc)
                // Re-probe transport after connect
                guard let verify = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 3.5) else {
                    throw NSError(
                        domain: "NativeVirtualAppSession",
                        code: 1001,
                        userInfo: [NSLocalizedDescriptionKey: output.isEmpty
                            ? NSLocalizedString("Unable to connect to ADB device.", comment: "ADB connect error")
                            : output]
                    )
                }
                defer { verify.close() }
                do {
                    try verify.switchTransport(serial: serial)
                } catch {
                    let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = detail.isEmpty ? error.localizedDescription : detail
                    throw NSError(
                        domain: "NativeVirtualAppSession",
                        code: 1002,
                        userInfo: [NSLocalizedDescriptionKey: message]
                    )
                }
            }

            // 2. Verify local bundled scrcpy-server exists
            guard let localServerPath = Bundle.main.path(forResource: "scrcpy-server", ofType: ""),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: localServerPath),
                  let localSize = attrs[.size] as? UInt64,
                  localSize > 1024 else {
                throw NSError(
                    domain: "NativeVirtualAppSession",
                    code: 1003,
                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Bundled scrcpy-server binary is missing.", comment: "Missing server binary")]
                )
            }

            // 3. Fast in-memory cache check + lightweight remote file-size check
            if !forcePush && verifiedSerialSizes[serial] == localSize {
                if let remoteSize = queryRemoteFileSize(serial: serial, listenPort: listenPort, path: ScrcpyV4ServerLaunchConfig.deviceJarPath),
                   remoteSize == localSize {
                    return
                }
            } else if !forcePush {
                if let remoteSize = queryRemoteFileSize(serial: serial, listenPort: listenPort, path: ScrcpyV4ServerLaunchConfig.deviceJarPath),
                   remoteSize == localSize {
                    verifiedSerialSizes[serial] = localSize
                    return
                }
            }

            // 4. Push scrcpy-server to `/data/local/tmp/scrcpy-server.jar`
            var pushRC: Int32 = -1
            let pushOut = ADBClient.shared().executeADBCommand(
                ["-s", serial, "push", localServerPath, ScrcpyV4ServerLaunchConfig.deviceJarPath],
                returnCode: &pushRC
            )
            if pushRC != 0 {
                throw NSError(
                    domain: "NativeVirtualAppSession",
                    code: 1004,
                    userInfo: [NSLocalizedDescriptionKey: pushOut.isEmpty
                        ? NSLocalizedString("Failed to push scrcpy-server to Android device.", comment: "Server push failed")
                        : pushOut]
                )
            }
            verifiedSerialSizes[serial] = localSize
        }
    }

    private func queryRemoteFileSize(serial: String, listenPort: Int, path: String) -> UInt64? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.5) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:stat -c %s \(path) 2>/dev/null || wc -c < \(path) 2>/dev/null")
            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 256) {
                collected.append(chunk)
                if collected.count > 128 { break }
            }
            let text = String(decoding: collected, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty }
            return digits.flatMap(UInt64.init)
        } catch {
            return nil
        }
    }
}

// MARK: - 3. Session State & Multi-Window Active Registry

public enum NativeVirtualAppSessionState: Equatable {
    case idle
    case connecting(String)
    case streaming
    case disconnected(String?)
    case failed(String)

    public var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }

    public var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }
}

/// Tracks live native virtual app windows purely for diagnostics / active badge display.
/// Each session remains completely independent with zero shared stream state.
@MainActor
public final class NativeVirtualAppWindowTracker: ObservableObject {
    public static let shared = NativeVirtualAppWindowTracker()

    @Published public private(set) var activeWindowPayloads: [UUID: VirtualAppWindowPayload] = [:]

    private init() {}

    public func register(_ payload: VirtualAppWindowPayload) {
        activeWindowPayloads[payload.windowInstanceID] = payload
    }

    public func unregister(windowInstanceID: UUID) {
        activeWindowPayloads.removeValue(forKey: windowInstanceID)
    }

    public var activeCount: Int {
        activeWindowPayloads.count
    }
}

// MARK: - 3.5 Live DPI & Reconnection Helpers (Pure & Testable)

public enum VirtualAppDPISaveScope: String, CaseIterable, Identifiable {
    case currentApp = "current_app"
    case globalDefault = "global_default"

    public var id: String { rawValue }
}

public enum VirtualAppReconnectionPhase: Equatable {
    case idle
    case phase1QuickReconnect(attempt: Int)
    case phase2FullRestart(attempt: Int, maxAttempts: Int)
    case failed(String)

    public var isRecovering: Bool {
        switch self {
        case .phase1QuickReconnect, .phase2FullRestart:
            return true
        default:
            return false
        }
    }

    public var localizedHeadline: String {
        switch self {
        case .idle:
            return ""
        case .phase1QuickReconnect:
            return NSLocalizedString("Quick Reconnecting...", comment: "Reconnection phase 1 title")
        case .phase2FullRestart(let attempt, let maxAttempts):
            return String(
                format: NSLocalizedString("Full Recovery (Attempt %d/%d)...", comment: "Reconnection phase 2 title"),
                attempt, maxAttempts
            )
        case .failed:
            return NSLocalizedString("Reconnection Failed", comment: "Reconnection failed title")
        }
    }
}

public enum VirtualDisplayShellControlBuilder {
    public static func buildSetDensityCommand(dpi: Int, displayId: String) -> String {
        let clamped = max(120, min(640, dpi))
        let safeId = displayId.filter(\.isNumber)
        return "wm density \(clamped) -d \(safeId) 2>&1 && wm density -d \(safeId) 2>&1"
    }

    public static func buildForceStopCommand(packageName: String, userId: Int) -> String {
        let safePkg = packageName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        if userId > 0 {
            return "am force-stop --user \(userId) \(safePkg) 2>/dev/null || am force-stop \(safePkg) 2>&1"
        }
        return "am force-stop \(safePkg) 2>&1"
    }

    public static func didDensityCommandSucceed(output: String, expectedDPI: Int) -> Bool {
        let lower = output.lowercased()
        if lower.contains("securityexception")
            || lower.contains("permission denial")
            || lower.contains("unknown option")
            || lower.contains("error:")
            || lower.contains("exception") {
            return false
        }
        return output.contains("Override density: \(expectedDPI)") || output.contains("Physical density: \(expectedDPI)")
    }
}

// MARK: - 4. Native Multi-Instance Virtual App Session

@MainActor
public final class NativeVirtualAppSession: ObservableObject, Identifiable {
    public let id: UUID
    public let payload: VirtualAppWindowPayload

    @Published public private(set) var state: NativeVirtualAppSessionState = .idle
    @Published public private(set) var currentAppLabel: String
    @Published public private(set) var currentPackageName: String
    @Published public private(set) var currentUserId: Int
    @Published public private(set) var currentLauncherActivity: String?
    @Published public private(set) var videoSize: CGSize = .zero
    @Published public private(set) var deviceName: String = ""
    @Published public private(set) var virtualDisplayId: String? = nil
    @Published public private(set) var activeDPI: Int = 220
    @Published public private(set) var currentFPS: Int = 0
    @Published public var isAutoResizeEnabled: Bool = true
    @Published public private(set) var resolvedSerial: String = ""
    @Published public private(set) var audioState: VirtualAppAudioState = .muted
    @Published public private(set) var reconnectionPhase: VirtualAppReconnectionPhase = .idle
    @Published public private(set) var isApplyingDPI: Bool = false

    private let audioPlayer = NativeVirtualAppAudioPlayer()
    private var explicitOverrideDPI: Int? = nil
    private var hasEverStreamed: Bool = false
    private var reconnectWorkItem: DispatchWorkItem? = nil
    private var reconnectAttemptCount: Int = 0
    private let maxPhase2Attempts: Int = 2

    /// Callback invoked DIRECTLY on the background `videoReadQueue` (zero main-thread hop!)
    /// whenever a hardware-decoded `CVPixelBuffer` `CMSampleBuffer` is ready for immediate display.
    public var onVideoSampleBuffer: ((CMSampleBuffer, Bool) -> Void)? {
        didSet {
            runtimeState.setSampleBufferHandler(onVideoSampleBuffer)
        }
    }

    /// Optional callback to capture a clean UIImage fallback frame if needed.
    public var onRequestLayerFlush: (() -> Void)?

    // Per-instance isolated resources (no static/global stream state!)
    private var scid: UInt32 = 0
    private var shellSocket: ADBPOSIXSocket?
    private var videoSocket: ADBPOSIXSocket?
    private var controlSocket: ADBPOSIXSocket?

    private let ioQueue: DispatchQueue
    private let videoReadQueue: DispatchQueue
    private let controlWriteQueue: DispatchQueue
    private let controlReadQueue: DispatchQueue
    private let shellLogQueue: DispatchQueue

    private final class ThreadSafeRuntimeState: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var serverLogTail: [String] = []
        private var videoSize: CGSize = .zero
        private var controlSocket: ADBPOSIXSocket?
        private var onDecodedSampleBuffer: ((CMSampleBuffer, Bool) -> Void)?
        private var pendingMovePackets: [UInt64: Data] = [:]
        private var moveDrainScheduled = false

        func setStopped(_ value: Bool) {
            lock.lock()
            stopped = value
            lock.unlock()
        }

        func isStopped() -> Bool {
            lock.lock()
            let v = stopped
            lock.unlock()
            return v
        }

        func setVideoSize(_ size: CGSize) {
            lock.lock()
            videoSize = size
            lock.unlock()
        }

        func currentVideoSize() -> CGSize {
            lock.lock()
            let s = videoSize
            lock.unlock()
            return s
        }

        func setControlSocket(_ socket: ADBPOSIXSocket?) {
            lock.lock()
            controlSocket = socket
            lock.unlock()
        }

        func currentControlSocket() -> ADBPOSIXSocket? {
            lock.lock()
            let s = controlSocket
            lock.unlock()
            return s
        }

        func setSampleBufferHandler(_ handler: ((CMSampleBuffer, Bool) -> Void)?) {
            lock.lock()
            onDecodedSampleBuffer = handler
            lock.unlock()
        }

        func deliverSampleBuffer(_ buffer: CMSampleBuffer, flushFirst: Bool) {
            lock.lock()
            let handler = onDecodedSampleBuffer
            lock.unlock()
            handler?(buffer, flushFirst)
        }

        /// Coalesces rapid touch-move events per pointer so older drag coordinates never
        /// queue up behind network latency — guarantees crisp, sticky-free touch tracking.
        func storeCoalescedMove(_ packet: Data, pointerId: UInt64) -> Bool {
            lock.lock()
            pendingMovePackets[pointerId] = packet
            let shouldSchedule = !moveDrainScheduled
            if shouldSchedule {
                moveDrainScheduled = true
            }
            lock.unlock()
            return shouldSchedule
        }

        func drainCoalescedMoves() -> [Data] {
            lock.lock()
            let packets = Array(pendingMovePackets.values)
            pendingMovePackets.removeAll(keepingCapacity: true)
            moveDrainScheduled = false
            lock.unlock()
            return packets
        }

        func clearPendingMove(pointerId: UInt64) {
            lock.lock()
            pendingMovePackets.removeValue(forKey: pointerId)
            lock.unlock()
        }

        func appendLogLine(_ line: String) {
            lock.lock()
            serverLogTail.append(line)
            if serverLogTail.count > 12 {
                serverLogTail.removeFirst(serverLogTail.count - 12)
            }
            lock.unlock()
        }

        func recentErrorSummary() -> String {
            lock.lock()
            let lines = serverLogTail
            lock.unlock()
            if let errLine = lines.last(where: { $0.contains("ERROR") || $0.contains("Exception") }) {
                return errLine
            }
            return lines.last ?? ""
        }
    }

    private let runtimeState = ThreadSafeRuntimeState()
    private var hasStartedInitialApp = false
    private var lastViewportPoints: CGSize = .zero
    private var lastViewportScale: CGFloat = 2.0
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var lastRequestedPixelSize: CGSize = .zero
    private var videoBitRate: Int = 4_000_000
    private var maxFPS: Int = 60
    private var preferredCodec: ScrcpyV4VideoCodec = .h264

    public init(payload: VirtualAppWindowPayload) {
        self.id = payload.windowInstanceID
        self.payload = payload
        self.currentAppLabel = payload.displayAppTitle
        self.currentPackageName = payload.packageName
        self.currentUserId = payload.userId
        self.currentLauncherActivity = payload.launcherActivity
        self.resolvedSerial = payload.serial

        let tag = payload.windowInstanceID.uuidString.prefix(8)
        self.ioQueue = DispatchQueue(label: "com.scrcpy.vapp.\(tag).lifecycle", qos: .userInitiated)
        self.videoReadQueue = DispatchQueue(label: "com.scrcpy.vapp.\(tag).video", qos: .userInteractive)
        self.controlWriteQueue = DispatchQueue(label: "com.scrcpy.vapp.\(tag).ctrl.tx", qos: .userInteractive)
        self.controlReadQueue = DispatchQueue(label: "com.scrcpy.vapp.\(tag).ctrl.rx", qos: .utility)
        self.shellLogQueue = DispatchQueue(label: "com.scrcpy.vapp.\(tag).shell", qos: .utility)

        // Inherit video codec / bitrate preferences from the saved session if present
        if let saved = SessionManager.shared.getSession(id: payload.sessionID) {
            if saved.adbOptions.videoCodec == .h265 {
                self.preferredCodec = .h265
            }
            if let parsedBitrate = Self.parseBitrateString(saved.adbOptions.bitRate) {
                self.videoBitRate = parsedBitrate
            }
            if let parsedFPS = Int(saved.adbOptions.maxFPS), parsedFPS > 0 {
                self.maxFPS = parsedFPS
            }
            self.isAutoResizeEnabled = saved.adbOptions.virtualDisplayAutoFitWindow
        }

        self.audioPlayer.onStateChanged = { [weak self] newState in
            self?.audioState = newState
        }
    }

    deinit {
        let scidToRelease = scid
        audioPlayer.stop()
        shellSocket?.close()
        videoSocket?.close()
        controlSocket?.close()
        if scidToRelease != 0 {
            NativeVirtualAppResourceAllocator.shared.releaseSCID(scidToRelease)
        }
    }

    // MARK: - Lifecycle

    nonisolated private func setStoppedFlag(_ value: Bool) {
        runtimeState.setStopped(value)
    }

    nonisolated private func checkStopped() -> Bool {
        runtimeState.isStopped()
    }

    public func start(initialViewportSizePoints: CGSize, scale: CGFloat) {
        guard state == .idle || state.isDisconnectedOrFailed else { return }

        setStoppedFlag(false)
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        hasStartedInitialApp = false
        lastViewportPoints = initialViewportSizePoints
        lastViewportScale = max(1.0, scale)

        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let rememberedDPI = explicitOverrideDPI
            ?? MultiWindowPreferencesStore.shared.resolvedPreferredDPI(
                forPackage: currentPackageName,
                userId: currentUserId
            )
        let dpiMode: VirtualDisplayDPIMode = (rememberedDPI != nil) ? .custom : .autoTablet

        // Cap virtual window long edge at 1280px (or 1440px max) for silky 60fps low-latency multi-window streaming
        let initialSpec = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: initialViewportSizePoints.width > 120 && initialViewportSizePoints.height > 120
                ? initialViewportSizePoints
                : (isPad ? CGSize(width: 560, height: 740) : UIScreen.main.bounds.size),
            scale: lastViewportScale,
            dpiMode: dpiMode,
            customDPI: rememberedDPI,
            maxLongEdge: isPad ? 1280 : 1152,
            isPad: isPad
        )
        activeDPI = initialSpec.dpi
        lastRequestedPixelSize = CGSize(width: initialSpec.width, height: initialSpec.height)

        let allocatedSCID = NativeVirtualAppResourceAllocator.shared.allocateSCID()
        scid = allocatedSCID
        NativeVirtualAppWindowTracker.shared.register(payload)

        state = .connecting(
            String(
                format: NSLocalizedString("Connecting to %@...", comment: "Native virtual app connecting status"),
                payload.deviceDisplayName.isEmpty ? payload.serial : payload.deviceDisplayName
            )
        )

        let payloadCopy = payload
        let codecCopy = preferredCodec
        let bitRateCopy = videoBitRate
        let maxFPSCopy = maxFPS

        Task {
            // Resolve Tailscale forwarded address if the saved session uses Tailscale
            var effectiveSerial = payloadCopy.serial
            if payloadCopy.useTailscale,
               let savedModel = SessionManager.shared.getSession(id: payloadCopy.sessionID),
               let netInfo = await SessionNetworking.shared.getConnectionInfo(for: savedModel) {
                effectiveSerial = "\(netInfo.host):\(netInfo.port)"
            }
            self.resolvedSerial = effectiveSerial

            self.ioQueue.async { [weak self] in
                guard let self else { return }
                self.runConnectionPipeline(
                    serial: effectiveSerial,
                    scid: allocatedSCID,
                    initialSpec: initialSpec,
                    codec: codecCopy,
                    bitRate: bitRateCopy,
                    maxFPS: maxFPSCopy
                )
            }
        }
    }

    public func restart() {
        let viewport = lastViewportPoints
        let scale = lastViewportScale
        reconnectAttemptCount = 0
        reconnectionPhase = .idle
        stop(silent: true)
        start(initialViewportSizePoints: viewport, scale: scale)
    }

    public func stop(silent: Bool = false) {
        setStoppedFlag(true)
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        audioPlayer.stop()
        if !silent {
            reconnectionPhase = .idle
            hasEverStreamed = false
        }

        let ctrl = controlSocket
        let vid = videoSocket
        let sh = shellSocket
        controlSocket = nil
        videoSocket = nil
        shellSocket = nil
        runtimeState.setControlSocket(nil)

        // Closing control & video sockets immediately causes Android's scrcpy-server
        // for THIS specific `scid` to exit cleanly and release its VirtualDisplay,
        // without affecting any other running virtual app windows.
        ioQueue.async {
            ctrl?.close()
            vid?.close()
            sh?.close()
        }

        if scid != 0 {
            NativeVirtualAppResourceAllocator.shared.releaseSCID(scid)
            scid = 0
        }

        NativeVirtualAppWindowTracker.shared.unregister(windowInstanceID: id)

        if !silent {
            state = .disconnected(nil)
        } else {
            state = .idle
        }
    }

    // MARK: - Background Connection Pipeline (Zero Global Stream State)

    nonisolated private func runConnectionPipeline(
        serial: String,
        scid: UInt32,
        initialSpec: VirtualDisplaySpec,
        codec: ScrcpyV4VideoCodec,
        bitRate: Int,
        maxFPS: Int
    ) {
        // Step 1: Ensure in-process ADB daemon is running and get its local TCP listen port
        let adb = ADBClient.shared()
        guard adb.ensureADBLaunched() else {
            failSession(NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error"))
            return
        }
        let listenPort = Int(adb.listenPort)
        guard listenPort > 0 else {
            failSession(NSLocalizedString("Local ADB daemon port is unavailable.", comment: "ADB port error"))
            return
        }

        // Step 2: Ensure device transport is connected and scrcpy-server.jar is deployed (idempotent)
        updateConnectingMessage(NSLocalizedString("Preparing virtual display...", comment: "Preparing virtual display status"))
        do {
            try NativeScrcpyServerDeployer.shared.ensureDeviceReadyAndServerDeployed(
                serial: serial,
                listenPort: listenPort
            )
        } catch {
            failSession(error.localizedDescription)
            return
        }

        if checkStopped() { return }

        // Step 3: Launch dedicated `scrcpy-server` v4.0 instance on its own shell TCP socket
        let launchConfig = ScrcpyV4ServerLaunchConfig(
            scid: scid,
            displaySpec: initialSpec,
            videoCodec: codec,
            videoBitRate: bitRate,
            maxFPS: maxFPS,
            vdDestroyContent: false,
            keepActive: true
        )
        let shellCmd = launchConfig.buildShellCommand()
        let socketName = NativeVirtualAppResourceAllocator.socketName(forSCID: scid)

        let openedShellSocket: ADBPOSIXSocket
        do {
            openedShellSocket = try ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 5.0)
            try openedShellSocket.switchTransport(serial: serial)
            try openedShellSocket.sendADBRequest("shell:\(shellCmd)")
            openedShellSocket.setReadTimeout(seconds: 0) // blocking read until closed
        } catch {
            failSession(String(
                format: NSLocalizedString("Failed to start virtual display server: %@", comment: "Server launch failed"),
                error.localizedDescription
            ))
            return
        }

        Task { @MainActor [weak self] in
            guard let self, !self.checkStopped() else {
                openedShellSocket.close()
                return
            }
            self.shellSocket = openedShellSocket
        }

        // Drain server stdout/stderr on its own thread and parse `virtualDisplayId`
        startShellLogReader(socket: openedShellSocket)

        // Step 4: Connect Video socket to `localabstract:scrcpy_<scid>` (poll until server binds)
        updateConnectingMessage(
            String(
                format: NSLocalizedString("Starting %@...", comment: "Starting app status"),
                payload.appLabel
            )
        )

        guard let openedVideoSocket = connectAbstractSocketWithRetry(
            listenPort: listenPort,
            serial: serial,
            socketName: socketName,
            expectDummyByte: true,
            maxAttempts: 90,
            delayMs: 80
        ) else {
            if !checkStopped() {
                let tail = recentServerErrorSummary()
                let baseMsg = NSLocalizedString("Timed out connecting to virtual display video stream.", comment: "Video connect timeout")
                failSession(tail.isEmpty ? baseMsg : "\(baseMsg)\n\(tail)")
            }
            openedShellSocket.close()
            return
        }

        // Step 5: Connect Control socket to `localabstract:scrcpy_<scid>`
        guard let openedControlSocket = connectAbstractSocketWithRetry(
            listenPort: listenPort,
            serial: serial,
            socketName: socketName,
            expectDummyByte: false,
            maxAttempts: 25,
            delayMs: 50
        ) else {
            if !checkStopped() {
                failSession(NSLocalizedString("Failed to open virtual display control channel.", comment: "Control connect failed"))
            }
            openedVideoSocket.close()
            openedShellSocket.close()
            return
        }

        openedVideoSocket.setTCPNoDelay(true)
        openedVideoSocket.setReceiveBufferSize(512 * 1024)
        openedVideoSocket.setReadTimeout(seconds: 0)
        openedControlSocket.setTCPNoDelay(true)
        openedControlSocket.setReadTimeout(seconds: 0)
        runtimeState.setControlSocket(openedControlSocket)

        Task { @MainActor [weak self] in
            guard let self, !self.checkStopped() else {
                openedVideoSocket.close()
                openedControlSocket.close()
                openedShellSocket.close()
                return
            }
            self.videoSocket = openedVideoSocket
            self.controlSocket = openedControlSocket
        }

        // Start device-message reader on control socket (drains clipboard/ack messages)
        startControlDeviceMessageReader(socket: openedControlSocket)

        // Step 6: Run video stream handshake + demux + hardware sample buffer loop
        videoReadQueue.async { [weak self] in
            self?.runVideoStreamLoop(videoSocket: openedVideoSocket, controlSocket: openedControlSocket)
        }
    }

    nonisolated private func connectAbstractSocketWithRetry(
        listenPort: Int,
        serial: String,
        socketName: String,
        expectDummyByte: Bool,
        maxAttempts: Int,
        delayMs: UInt32
    ) -> ADBPOSIXSocket? {
        for _ in 0..<maxAttempts {
            if checkStopped() { return nil }
            if let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.0) {
                do {
                    try sock.switchTransport(serial: serial)
                    try sock.sendADBRequest("localabstract:\(socketName)")
                    if expectDummyByte {
                        // In tunnel_forward mode, server sends 1 dummy byte on the first accepted socket
                        _ = try sock.readExact(1)
                    }
                    return sock
                } catch {
                    sock.close()
                }
            }
            usleep(delayMs * 1000)
        }
        return nil
    }

    nonisolated private func startShellLogReader(socket: ADBPOSIXSocket) {
        shellLogQueue.async { [weak self] in
            var lineRemainder = ""
            while let chunk = socket.readChunk(maxBytes: 2048) {
                let text = String(decoding: chunk, as: UTF8.self)
                let combined = lineRemainder + text
                let parts = combined.components(separatedBy: "\n")
                lineRemainder = parts.last ?? ""

                for line in parts.dropLast() {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    self?.recordServerLogLine(trimmed)
                    if let parsedVDId = ScrcpyV4ServerLaunchConfig.parseVirtualDisplayId(fromServerLogLine: trimmed) {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.virtualDisplayId = parsedVDId
                            if let pending = self.pendingClonedAppLaunch {
                                self.pendingClonedAppLaunch = nil
                                self.launchClonedAppViaAM(
                                    packageName: pending.packageName,
                                    userId: pending.userId,
                                    launcherActivity: pending.activity,
                                    displayId: parsedVDId,
                                    forceStop: pending.forceStop
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    nonisolated private func startControlDeviceMessageReader(socket: ADBPOSIXSocket) {
        controlReadQueue.async { [weak self] in
            while let self, !self.checkStopped() {
                do {
                    let typeByte = try socket.readExact(1)[0]
                    switch typeByte {
                    case 0: // DEVICE_MSG_TYPE_CLIPBOARD
                        let lenBytes = try socket.readExact(4)
                        let len = Int(ScrcpyV4StreamParser.readUInt32BE(lenBytes, offset: 0))
                        if len > 0 && len <= 262_144 {
                            let textData = try socket.readExact(len)
                            let text = String(decoding: textData, as: UTF8.self)
                            if !text.isEmpty {
                                DispatchQueue.main.async {
                                    UIPasteboard.general.string = text
                                }
                            }
                        }
                    case 1: // DEVICE_MSG_TYPE_ACK_CLIPBOARD
                        _ = try socket.readExact(8)
                    case 2: // DEVICE_MSG_TYPE_UHID_OUTPUT
                        let header = try socket.readExact(4)
                        let size = Int((UInt16(header[2]) << 8) | UInt16(header[3]))
                        if size > 0 {
                            _ = try socket.readExact(size)
                        }
                    default:
                        return
                    }
                } catch {
                    return
                }
            }
        }
    }

    nonisolated private func runVideoStreamLoop(videoSocket: ADBPOSIXSocket, controlSocket: ADBPOSIXSocket) {
        do {
            // 1. Read 64-byte device name meta
            let deviceMetaData = try videoSocket.readExact(ScrcpyV4StreamParser.deviceMetaLength)
            let parsedDeviceName = ScrcpyV4StreamParser.parseDeviceName(from: deviceMetaData) ?? ""

            // 2. Read 4-byte codec id
            let codecData = try videoSocket.readExact(ScrcpyV4StreamParser.codecIdLength)
            guard let parsedCodec = ScrcpyV4StreamParser.parseCodecId(from: codecData) else {
                failSession(NSLocalizedString("Invalid video codec header from device.", comment: "Codec header error"))
                return
            }

            let activeCodec: ScrcpyV4VideoCodec
            switch parsedCodec {
            case .h264:
                activeCodec = .h264
            case .h265:
                activeCodec = .h265
            case .disabled, .configError:
                failSession(NSLocalizedString("Android device failed to initialize virtual display encoder.", comment: "Encoder init error"))
                return
            default:
                failSession(NSLocalizedString("Unsupported video codec from Android device.", comment: "Unsupported codec error"))
                return
            }

            // 3. Read initial 12-byte session header (MSB=1, width & height)
            var headerBuf = Data(count: ScrcpyV4StreamParser.packetHeaderLength)
            try videoSocket.readExact(into: &headerBuf, count: ScrcpyV4StreamParser.packetHeaderLength)
            guard case let .session(initW, initH, _) = ScrcpyV4StreamParser.parsePacketHeader(from: headerBuf) else {
                failSession(NSLocalizedString("Unexpected stream framing (missing initial session header).", comment: "Missing session header"))
                return
            }

            let initSize = CGSize(width: CGFloat(initW), height: CGFloat(initH))
            runtimeState.setVideoSize(initSize)

            Task { @MainActor [weak self] in
                guard let self, !self.checkStopped() else { return }
                self.deviceName = parsedDeviceName
                self.videoSize = initSize
                self.state = .streaming
                self.hasEverStreamed = true
                self.reconnectAttemptCount = 0
                self.reconnectionPhase = .idle
                self.launchInitialAppIfNeeded()
            }

            let assembler = NativeAnnexBVideoAssembler(codec: activeCodec)
            let hwDecoder = NativeHardwareVideoDecoder()
            var payloadBuf = Data()
            var pendingSessionFlush = true

            var framesInSecond = 0
            var fpsWindowStart = CFAbsoluteTimeGetCurrent()

            hwDecoder.onDecodedSampleBuffer = { [weak self] decodedSample in
                guard let self, !self.checkStopped() else { return }
                let shouldFlush = pendingSessionFlush
                pendingSessionFlush = false
                // Enqueue DIRECTLY on background decode thread — zero MainActor queueing lag!
                self.runtimeState.deliverSampleBuffer(decodedSample, flushFirst: shouldFlush)

                framesInSecond += 1
                let now = CFAbsoluteTimeGetCurrent()
                if now - fpsWindowStart >= 1.0 {
                    let computedFPS = Int((Double(framesInSecond) / (now - fpsWindowStart)).rounded())
                    framesInSecond = 0
                    fpsWindowStart = now
                    Task { @MainActor [weak self] in
                        self?.currentFPS = computedFPS
                    }
                }
            }
            defer { hwDecoder.invalidate() }

            // 4. Main packet demux loop
            while !checkStopped() {
                try videoSocket.readExact(into: &headerBuf, count: ScrcpyV4StreamParser.packetHeaderLength)
                guard let header = ScrcpyV4StreamParser.parsePacketHeader(from: headerBuf) else {
                    break
                }

                switch header {
                case .session(let newW, let newH, _):
                    assembler.resetForNewSession()
                    hwDecoder.resetForNewSession()
                    pendingSessionFlush = true
                    let newSize = CGSize(width: CGFloat(newW), height: CGFloat(newH))
                    runtimeState.setVideoSize(newSize)
                    Task { @MainActor [weak self] in
                        guard let self, !self.checkStopped() else { return }
                        self.videoSize = newSize
                        self.onRequestLayerFlush?()
                    }

                case .media(let ptsUs, let isConfig, let isKeyFrame, let packetSize):
                    guard packetSize > 0 && packetSize <= 32 * 1024 * 1024 else {
                        break
                    }
                    try videoSocket.readExact(into: &payloadBuf, count: Int(packetSize))
                    let packetSlice = payloadBuf.prefix(Int(packetSize))

                    if let compressedSample = assembler.ingestPacket(
                        Data(packetSlice),
                        ptsUs: ptsUs,
                        isConfig: isConfig,
                        isKeyFrame: isKeyFrame
                    ), let formatDesc = assembler.formatDescription {
                        hwDecoder.decode(
                            compressedSampleBuffer: compressedSample,
                            formatDescription: formatDesc,
                            isKeyFrame: isKeyFrame
                        )
                    }
                }
            }
        } catch {
            if !checkStopped() {
                let tail = recentServerErrorSummary()
                let msg = tail.isEmpty ? error.localizedDescription : tail
                Task { @MainActor [weak self] in
                    guard let self, !self.checkStopped() else { return }
                    self.handleUnexpectedStreamLoss(reason: msg)
                }
            }
        }

        // Clean up sockets on stream end
        controlSocket.close()
        videoSocket.close()
    }

    private var pendingClonedAppLaunch: (packageName: String, userId: Int, activity: String?, forceStop: Bool)? = nil

    private func launchInitialAppIfNeeded() {
        guard !hasStartedInitialApp else { return }
        hasStartedInitialApp = true
        let pkg = currentPackageName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkg.isEmpty else { return }
        launchAppOnVirtualDisplay(
            packageName: pkg,
            userId: currentUserId,
            launcherActivity: currentLauncherActivity,
            forceStop: payload.forceStopBeforeStart
        )
    }

    private func launchAppOnVirtualDisplay(
        packageName: String,
        userId: Int,
        launcherActivity: String?,
        forceStop: Bool
    ) {
        let recentKey = userId == 0 ? packageName : "\(packageName)#u\(userId)"
        RemoteAppLaunchService.shared.recordRecent(packageName: recentKey)

        if userId == 0 {
            sendStartApp(packageName: packageName, forceStop: forceStop)
            return
        }

        // Cloned / multi-user app (e.g. user 999 dual WeChat or user 10 work profile):
        // scrcpy's built-in START_APP targets user 0 only, so launch directly onto this
        // window's exact virtualDisplayId via `am start --user <uid> --display <vdId>`.
        if let vdId = virtualDisplayId, !vdId.isEmpty {
            pendingClonedAppLaunch = nil
            launchClonedAppViaAM(
                packageName: packageName,
                userId: userId,
                launcherActivity: launcherActivity,
                displayId: vdId,
                forceStop: forceStop
            )
        } else {
            // Defer until shell stdout delivers `New display: ... (id=X)`
            pendingClonedAppLaunch = (packageName, userId, launcherActivity, forceStop)
        }
    }

    private func launchClonedAppViaAM(
        packageName: String,
        userId: Int,
        launcherActivity: String?,
        displayId: String,
        forceStop: Bool
    ) {
        let serial = resolvedSerial
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, listenPort > 0 else { return }

        DispatchQueue.global(qos: .userInitiated).async {
            let cmd = Self.buildClonedAppLaunchShellCommand(
                packageName: packageName,
                userId: userId,
                launcherActivity: launcherActivity,
                displayId: displayId,
                forceStop: forceStop
            )
            _ = Self.runShellCheck(serial: serial, listenPort: listenPort, command: cmd)
        }
    }

    nonisolated public static func buildClonedAppLaunchShellCommand(
        packageName: String,
        userId: Int,
        launcherActivity: String?,
        displayId: String,
        forceStop: Bool
    ) -> String {
        let safeDisplay = displayId.filter(\.isNumber)
        var parts: [String] = []
        if forceStop {
            parts.append("am force-stop --user \(userId) \(packageName) 2>/dev/null || true")
        }
        if let act = launcherActivity, !act.isEmpty {
            let component = act.contains("/") ? act : "\(packageName)/\(act)"
            parts.append("am start --user \(userId) --display \(safeDisplay) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n \(component)")
        } else {
            parts.append("COMP=$(cmd package resolve-activity --brief --user \(userId) \(packageName) 2>/dev/null | tail -n 1); if [ -n \"$COMP\" ] && [ \"$COMP\" != \"No activity found\" ]; then am start --user \(userId) --display \(safeDisplay) -n \"$COMP\"; else am start --user \(userId) --display \(safeDisplay) -p \(packageName) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER; fi")
        }
        return parts.joined(separator: "; ")
    }

    // MARK: - Control Injection APIs

    nonisolated private func enqueueControlData(_ data: Data) {
        guard let sock = runtimeState.currentControlSocket(), !checkStopped() else { return }
        controlWriteQueue.async {
            try? sock.writeAll(data)
        }
    }

    nonisolated public func sendTouch(
        action: AndroidMotionEventAction,
        pointerId: UInt64,
        remotePoint: CGPoint,
        pressure: Float = 1.0
    ) {
        let size = runtimeState.currentVideoSize()
        guard size.width > 0 && size.height > 0 else { return }
        let w = UInt16(max(1, min(Int(UInt16.max), Int(size.width.rounded()))))
        let h = UInt16(max(1, min(Int(UInt16.max), Int(size.height.rounded()))))
        let clampedX = Int32(max(0, min(Int(w) - 1, Int(remotePoint.x.rounded()))))
        let clampedY = Int32(max(0, min(Int(h) - 1, Int(remotePoint.y.rounded()))))

        let packet = ScrcpyV4ControlMessageEncoder.injectTouch(
            action: action,
            pointerId: pointerId,
            x: clampedX,
            y: clampedY,
            screenWidth: w,
            screenHeight: h,
            pressure: action == .up || action == .cancel ? 0.0 : pressure
        )
        if action == .move {
            // Coalesce back-to-back move frames per finger so touch never lags behind finger motion
            if runtimeState.storeCoalescedMove(packet, pointerId: pointerId) {
                controlWriteQueue.async { [weak self] in
                    guard let self, let sock = self.runtimeState.currentControlSocket(), !self.checkStopped() else { return }
                    for pkt in self.runtimeState.drainCoalescedMoves() {
                        try? sock.writeAll(pkt)
                    }
                }
            }
        } else {
            runtimeState.clearPendingMove(pointerId: pointerId)
            enqueueControlData(packet)
        }
    }

    nonisolated public func sendScroll(remotePoint: CGPoint, hScroll: Float, vScroll: Float) {
        let size = runtimeState.currentVideoSize()
        guard size.width > 0 && size.height > 0 else { return }
        let w = UInt16(max(1, min(Int(UInt16.max), Int(size.width.rounded()))))
        let h = UInt16(max(1, min(Int(UInt16.max), Int(size.height.rounded()))))
        let clampedX = Int32(max(0, min(Int(w) - 1, Int(remotePoint.x.rounded()))))
        let clampedY = Int32(max(0, min(Int(h) - 1, Int(remotePoint.y.rounded()))))

        let packet = ScrcpyV4ControlMessageEncoder.injectScroll(
            x: clampedX,
            y: clampedY,
            screenWidth: w,
            screenHeight: h,
            hScroll: hScroll,
            vScroll: vScroll
        )
        enqueueControlData(packet)
    }

    nonisolated public func currentRemoteVideoSize() -> CGSize {
        runtimeState.currentVideoSize()
    }

    public func sendKeycode(_ keycode: Int32, action: AndroidKeyEventAction, metaState: UInt32 = 0) {
        let packet = ScrcpyV4ControlMessageEncoder.injectKeycode(
            action: action,
            keycode: keycode,
            repeatCount: 0,
            metaState: metaState
        )
        enqueueControlData(packet)
    }

    public func tapKeycode(_ keycode: Int32, metaState: UInt32 = 0, holdMs: UInt64 = 35) {
        sendKeycode(keycode, action: .down, metaState: metaState)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(holdMs))) { [weak self] in
            self?.sendKeycode(keycode, action: .up, metaState: metaState)
        }
    }

    public func sendBack() {
        enqueueControlData(ScrcpyV4ControlMessageEncoder.backOrScreenOn(action: .down))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35)) { [weak self] in
            self?.enqueueControlData(ScrcpyV4ControlMessageEncoder.backOrScreenOn(action: .up))
        }
    }

    public func sendHome() {
        tapKeycode(AndroidKeycode.home.rawValue)
    }

    public func sendAppSwitcher() {
        tapKeycode(AndroidKeycode.appSwitch.rawValue)
    }

    public func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        // Pure ASCII can use INJECT_TEXT directly; CJK / emoji / multiline uses SET_CLIPBOARD with paste=true
        let isSimpleASCII = text.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x20 && $0.value <= 0x7E }
        if isSimpleASCII && text.utf8.count <= ScrcpyV4ControlMessageEncoder.maxInjectTextBytes {
            enqueueControlData(ScrcpyV4ControlMessageEncoder.injectText(text))
        } else {
            pasteText(text)
        }
    }

    public func pasteText(_ text: String) {
        guard !text.isEmpty else { return }
        let seq = UInt64(Date().timeIntervalSince1970 * 1000)
        enqueueControlData(ScrcpyV4ControlMessageEncoder.setClipboard(sequence: seq, text: text, paste: true))
    }

    public func sendStartApp(packageName: String, forceStop: Bool) {
        let arg = forceStop ? "+\(packageName)" : packageName
        enqueueControlData(ScrcpyV4ControlMessageEncoder.startApp(name: arg))
        RemoteAppLaunchService.shared.recordRecent(packageName: packageName)
    }

    public func switchApp(to app: RemoteAndroidApp, forceStop: Bool = true) {
        currentAppLabel = app.fullDisplayName
        currentPackageName = app.packageName
        currentUserId = app.userId
        currentLauncherActivity = app.launcherActivity
        launchAppOnVirtualDisplay(
            packageName: app.packageName,
            userId: app.userId,
            launcherActivity: app.launcherActivity,
            forceStop: forceStop
        )
    }

    nonisolated public func resetVideo() {
        enqueueControlData(ScrcpyV4ControlMessageEncoder.resetVideo())
    }

    public func sendResizeDisplay(width: Int, height: Int) {
        guard width >= 240, height >= 240,
              width <= Int(UInt16.max), height <= Int(UInt16.max) else {
            return
        }
        lastRequestedPixelSize = CGSize(width: width, height: height)
        enqueueControlData(ScrcpyV4ControlMessageEncoder.resizeDisplay(width: UInt16(width), height: UInt16(height)))
    }

    public func rotateDisplay(inWindow window: UIWindow?) {
        let curW = Int(videoSize.width > 0 ? videoSize.width : lastRequestedPixelSize.width)
        let curH = Int(videoSize.height > 0 ? videoSize.height : lastRequestedPixelSize.height)
        if let swapped = VirtualDisplayResolutionCalculator.swappedSizeForRotation(currentWidth: curW, currentHeight: curH),
           swapped.width != curW || swapped.height != curH {
            isAutoResizeEnabled = false
            sendResizeDisplay(width: swapped.width, height: swapped.height)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let label = swapped.width >= swapped.height
                ? NSLocalizedString("Landscape", comment: "Landscape")
                : NSLocalizedString("Portrait", comment: "Portrait")
            let msg = String(
                format: NSLocalizedString("Virtual display rotated to %@ (%dx%d)", comment: "Virtual display rotated toast"),
                label, swapped.width, swapped.height
            )
            RemoteScreenshotController.showToast(
                message: msg,
                systemImage: "rotate.right.fill",
                tint: .systemCyan,
                in: window
            )
        } else {
            enqueueControlData(ScrcpyV4ControlMessageEncoder.rotateDevice())
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    // MARK: - Live Virtual Display DPI Control (`wm density -d` + Rebuild Fallback)

    /// Applies a new virtual display DPI (`nil` restores Auto tablet/phone density).
    /// Tries zero-interruption hot update via `wm density <dpi> -d <virtualDisplayId>` first,
    /// falling back seamlessly to an in-place virtual display rebuild if the OEM blocks it.
    public func applyDPI(
        _ targetDPI: Int?,
        scope: VirtualAppDPISaveScope,
        inWindow window: UIWindow?
    ) {
        let prefs = MultiWindowPreferencesStore.shared
        switch scope {
        case .currentApp:
            prefs.setCustomDPI(targetDPI, forPackage: currentPackageName, userId: currentUserId)
        case .globalDefault:
            prefs.setGlobalDefaultDPI(targetDPI)
            prefs.setCustomDPI(nil, forPackage: currentPackageName, userId: currentUserId)
        }

        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let curW = Int(videoSize.width > 0 ? videoSize.width : max(480, lastRequestedPixelSize.width))
        let curH = Int(videoSize.height > 0 ? videoSize.height : max(480, lastRequestedPixelSize.height))
        let resolvedDPI = targetDPI ?? VirtualDisplayResolutionCalculator.resolveDPI(
            mode: .autoTablet,
            customDPI: nil,
            pixelWidth: curW,
            pixelHeight: curH,
            isPad: isPad
        )
        explicitOverrideDPI = targetDPI

        guard state.isStreaming else {
            activeDPI = resolvedDPI
            return
        }

        let serial = resolvedSerial
        let existingVDId = virtualDisplayId
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, listenPort > 0 else {
            activeDPI = resolvedDPI
            restart()
            return
        }

        isApplyingDPI = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let vdId = existingVDId ?? Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort)
            var hotSucceeded = false
            if let vdId, !vdId.isEmpty {
                let cmd = VirtualDisplayShellControlBuilder.buildSetDensityCommand(dpi: resolvedDPI, displayId: vdId)
                let output = Self.runShellOutput(serial: serial, listenPort: listenPort, command: cmd, timeoutSeconds: 4.0)
                hotSucceeded = VirtualDisplayShellControlBuilder.didDensityCommandSucceed(output: output, expectedDPI: resolvedDPI)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isApplyingDPI = false
                self.activeDPI = resolvedDPI
                if hotSucceeded {
                    let msg = String(
                        format: NSLocalizedString("Virtual display DPI updated to %d", comment: "Hot DPI updated toast"),
                        resolvedDPI
                    )
                    RemoteScreenshotController.showToast(
                        message: msg,
                        systemImage: "textformat.size",
                        tint: .systemGreen,
                        in: window
                    )
                } else {
                    let msg = String(
                        format: NSLocalizedString("Reapplying virtual display at %d DPI...", comment: "Rebuild DPI fallback toast"),
                        resolvedDPI
                    )
                    RemoteScreenshotController.showToast(
                        message: msg,
                        systemImage: "arrow.triangle.2.circlepath",
                        tint: .systemCyan,
                        in: window
                    )
                    self.restart()
                }
            }
        }
    }

    // MARK: - Per-Window Independent On-Demand Audio Control

    public func toggleAudio(inWindow window: UIWindow?) {
        if audioState.isActive {
            audioPlayer.stop()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Window audio muted", comment: "Virtual window audio muted toast"),
                systemImage: "speaker.slash.fill",
                tint: .systemGray,
                in: window
            )
            return
        }

        let serial = resolvedSerial
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, listenPort > 0 else { return }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        audioPlayer.start(serial: serial, listenPort: listenPort)
        RemoteScreenshotController.showToast(
            message: NSLocalizedString("Starting window audio...", comment: "Virtual window audio starting toast"),
            systemImage: "speaker.wave.2.fill",
            tint: .systemBlue,
            in: window
        )
    }

    // MARK: - Force Stop Current App (Shell Logic Engine Command)

    public func forceStopCurrentApp(inWindow window: UIWindow?) {
        let serial = resolvedSerial
        let pkg = currentPackageName
        let uid = currentUserId
        let appTitle = currentAppLabel
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, !pkg.isEmpty, listenPort > 0 else { return }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let cmd = VirtualDisplayShellControlBuilder.buildForceStopCommand(packageName: pkg, userId: uid)

        DispatchQueue.global(qos: .userInitiated).async {
            _ = Self.runShellOutput(serial: serial, listenPort: listenPort, command: cmd, timeoutSeconds: 4.0)
            DispatchQueue.main.async {
                let msg = String(
                    format: NSLocalizedString("Force-stopped %@", comment: "Force stop app toast"),
                    appTitle
                )
                RemoteScreenshotController.showToast(
                    message: msg,
                    systemImage: "xmark.octagon.fill",
                    tint: .systemOrange,
                    in: window
                )
            }
        }
    }

    // MARK: - Two-Phase Auto-Healing Reconnection Manager (Android-Dex Inspired)

    public func handleSceneBecameActive() {
        if state.isStreaming {
            resetVideo()
        } else if hasEverStreamed && !reconnectionPhase.isRecovering && state.isDisconnectedOrFailed {
            triggerAutoReconnect(reason: NSLocalizedString("Resuming session after background...", comment: "Resume auto-reconnect reason"))
        }
    }

    private func handleUnexpectedStreamLoss(reason: String) {
        audioPlayer.stop()
        if hasEverStreamed {
            triggerAutoReconnect(reason: reason)
        } else {
            state = .disconnected(reason)
        }
    }

    private func triggerAutoReconnect(reason: String) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        let nextAttempt = reconnectAttemptCount + 1
        let maxTotalAttempts = 1 + maxPhase2Attempts // Phase 1 (1 try) + Phase 2 (2 tries)
        guard nextAttempt <= maxTotalAttempts else {
            reconnectionPhase = .failed(reason)
            state = .disconnected(reason)
            return
        }

        reconnectAttemptCount = nextAttempt
        let isPhase1 = (nextAttempt == 1)
        if isPhase1 {
            reconnectionPhase = .phase1QuickReconnect(attempt: 1)
        } else {
            reconnectionPhase = .phase2FullRestart(attempt: nextAttempt - 1, maxAttempts: maxPhase2Attempts)
        }
        state = .connecting(reconnectionPhase.localizedHeadline)

        let targetSerial = resolvedSerial
        let delaySeconds: TimeInterval = isPhase1 ? 0.65 : 1.6
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.checkStopped() else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                // Phase 1 & 2: ensure local ADB daemon survived iPadOS backgrounding + reconnect device
                let adb = ADBClient.shared()
                _ = adb.recoverLocalADBDaemonIfNeeded()
                if !targetSerial.isEmpty {
                    var rc: Int32 = -1
                    _ = adb.executeADBCommand(["connect", targetSerial], returnCode: &rc)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.checkStopped() else { return }
                    let savedPhase = self.reconnectionPhase
                    let savedAttempt = self.reconnectAttemptCount
                    let vp = self.lastViewportPoints
                    let sc = self.lastViewportScale
                    self.stop(silent: true)
                    self.reconnectionPhase = savedPhase
                    self.reconnectAttemptCount = savedAttempt
                    self.start(initialViewportSizePoints: vp, scale: sc)
                }
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds, execute: work)
    }

    private static func runShellOutput(
        serial: String,
        listenPort: Int,
        command: String,
        timeoutSeconds: Double = 4.0
    ) -> String {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            return ""
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(command)")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 4096) {
                out.append(chunk)
                if out.count > 16_384 { break }
            }
            return String(decoding: out, as: UTF8.self)
        } catch {
            return ""
        }
    }

    /// Debounced adaptive resize when the user drags / resizes this iPadOS window.
    public func handleViewportSizeChanged(_ sizePoints: CGSize, scale: CGFloat) {
        guard sizePoints.width > 120, sizePoints.height > 120 else { return }
        if abs(sizePoints.width - lastViewportPoints.width) < 2 &&
           abs(sizePoints.height - lastViewportPoints.height) < 2 {
            return
        }
        lastViewportPoints = sizePoints
        lastViewportScale = max(1.0, scale)

        guard state.isStreaming, isAutoResizeEnabled else { return }

        resizeDebounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.state.isStreaming, self.isAutoResizeEnabled else { return }
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            let spec = VirtualDisplayResolutionCalculator.calculateSpec(
                forWindowSize: sizePoints,
                scale: self.lastViewportScale,
                dpiMode: .autoTablet,
                maxLongEdge: isPad ? 1280 : 1152,
                isPad: isPad
            )
            let curW = Int(self.videoSize.width > 0 ? self.videoSize.width : self.lastRequestedPixelSize.width)
            let curH = Int(self.videoSize.height > 0 ? self.videoSize.height : self.lastRequestedPixelSize.height)

            guard VirtualDisplayResolutionCalculator.shouldTriggerAdaptiveResize(
                currentWidth: curW,
                currentHeight: curH,
                targetWidth: spec.width,
                targetHeight: spec.height
            ) else {
                return
            }
            self.sendResizeDisplay(width: spec.width, height: spec.height)
        }
        resizeDebounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: workItem)
    }

    public func setAutoResizeEnabled(_ enabled: Bool) {
        isAutoResizeEnabled = enabled
        if enabled && lastViewportPoints.width > 120 && lastViewportPoints.height > 120 {
            let prev = lastViewportPoints
            lastViewportPoints = .zero
            handleViewportSizeChanged(prev, scale: lastViewportScale)
        }
    }

    /// Captures a device-side screenshot of THIS window's specific virtual display directly
    /// into Android's Photos gallery (`/sdcard/Pictures/Screenshots/`).
    public func captureDeviceScreenshot(inWindow window: UIWindow?) {
        let serial = resolvedSerial
        let vdId = virtualDisplayId
        guard !serial.isEmpty else { return }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let remotePath = AndroidScreenshotCommandBuilder.makeRemoteScreenshotPath()
        let listenPort = Int(ADBClient.shared().listenPort)

        DispatchQueue.global(qos: .userInitiated).async {
            let effectiveDisplayId = vdId ?? Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort)
            let cmd = AndroidScreenshotCommandBuilder.screencapShellCommand(displayId: effectiveDisplayId, remotePath: remotePath)
            let scanCmd = AndroidScreenshotCommandBuilder.mediaScanShellCommand(remotePath: remotePath)
            let ok = Self.runShellCheck(serial: serial, listenPort: listenPort, command: "\(cmd) && echo SCRCPY_SHOT_OK")
            if ok {
                _ = Self.runShellCheck(serial: serial, listenPort: listenPort, command: scanCmd)
            }

            DispatchQueue.main.async {
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    RemoteScreenshotController.showToast(
                        message: NSLocalizedString("Device screenshot saved to Android Photos", comment: "Virtual display screenshot saved"),
                        systemImage: "checkmark.circle.fill",
                        tint: .systemGreen,
                        in: window
                    )
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    RemoteScreenshotController.showToast(
                        message: NSLocalizedString("Unable to save virtual display screenshot to Android Photos.", comment: "Virtual display screenshot error"),
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        in: window
                    )
                }
            }
        }
    }

    // MARK: - Private Helpers

    nonisolated private func updateConnectingMessage(_ message: String) {
        Task { @MainActor [weak self] in
            guard let self, !self.checkStopped() else { return }
            self.state = .connecting(message)
        }
    }

    nonisolated private func failSession(_ message: String) {
        Task { @MainActor [weak self] in
            guard let self, !self.checkStopped() else { return }
            self.state = .failed(message)
        }
    }

    nonisolated private func recordServerLogLine(_ line: String) {
        runtimeState.appendLogLine(line)
    }

    nonisolated private func recentServerErrorSummary() -> String {
        runtimeState.recentErrorSummary()
    }

    nonisolated private static func runShellCheck(serial: String, listenPort: Int, command: String) -> Bool {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 8.0) else {
            return false
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(command)")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 1024) {
                out.append(chunk)
                if out.count > 8192 { break }
            }
            let text = String(decoding: out, as: UTF8.self)
            return text.contains("SCRCPY_SHOT_OK") || !command.contains("SCRCPY_SHOT_OK")
        } catch {
            return false
        }
    }

    nonisolated private static func resolveVirtualDisplayIdViaSocket(serial: String, listenPort: Int) -> String? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 4.0) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:dumpsys SurfaceFlinger --display-id")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 4096) {
                out.append(chunk)
                if out.count > 65536 { break }
            }
            let sf = String(decoding: out, as: UTF8.self)
            return AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
                surfaceFlingerOutput: sf,
                dumpsysDisplayOutput: ""
            )
        } catch {
            return nil
        }
    }

    private static func parseBitrateString(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("M"), let num = Double(trimmed.dropLast()) {
            return Int(num * 1_000_000)
        }
        if trimmed.hasSuffix("K"), let num = Double(trimmed.dropLast()) {
            return Int(num * 1_000)
        }
        return Int(trimmed)
    }
}

private extension NativeVirtualAppSessionState {
    var isDisconnectedOrFailed: Bool {
        switch self {
        case .disconnected, .failed: return true
        default: return false
        }
    }
}
