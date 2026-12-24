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
    private var inFlightCount: Int = 0

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0 && !closed
    }

    deinit {
        close()
    }

    private func retainActiveFD() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 && !closed else { return nil }
        inFlightCount += 1
        return fd
    }

    private func releaseActiveFD() {
        var fdToClose: Int32 = -1
        lock.lock()
        inFlightCount = max(0, inFlightCount - 1)
        if closed && inFlightCount == 0 && fd >= 0 {
            fdToClose = fd
            fd = -1
        }
        lock.unlock()
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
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

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        // Use non-blocking connect + poll so connect timeout is strictly enforced.
        let origFlags = Darwin.fcntl(sockFD, F_GETFL, 0)
        if origFlags >= 0 {
            _ = Darwin.fcntl(sockFD, F_SETFL, origFlags | O_NONBLOCK)
        }

        let timeoutMs = Int32(max(100, min(60_000, Int(timeoutSeconds * 1000.0))))
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sockFD, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectRC != 0 {
            let err = errno
            if err == EINPROGRESS {
                var pfd = pollfd(fd: sockFD, events: Int16(POLLOUT), revents: 0)
                var pollRC: Int32 = 0
                repeat {
                    pollRC = Darwin.poll(&pfd, 1, timeoutMs)
                } while pollRC < 0 && errno == EINTR

                if pollRC <= 0 {
                    let finalErr = (pollRC == 0) ? ETIMEDOUT : errno
                    Darwin.close(sockFD)
                    throw SocketError.connectFailed(finalErr)
                }
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(sockFD, SOL_SOCKET, SO_ERROR, &soErr, &len) != 0 || soErr != 0 {
                    Darwin.close(sockFD)
                    throw SocketError.connectFailed(soErr != 0 ? soErr : ECONNREFUSED)
                }
            } else {
                Darwin.close(sockFD)
                throw SocketError.connectFailed(err)
            }
        }

        // Restore blocking mode for predictable readExact/writeAll semantics
        if origFlags >= 0 {
            _ = Darwin.fcntl(sockFD, F_SETFL, origFlags)
        }

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
        )
        setsockopt(sockFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sockFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let instance = ADBPOSIXSocket()
        instance.fd = sockFD
        return instance
    }

    func setTCPNoDelay(_ enabled: Bool) {
        guard let currentFD = retainActiveFD() else { return }
        defer { releaseActiveFD() }
        var flag: Int32 = enabled ? 1 : 0
        setsockopt(currentFD, IPPROTO_TCP, TCP_NODELAY, &flag, socklen_t(MemoryLayout<Int32>.size))
    }

    func setReceiveBufferSize(_ bytes: Int) {
        guard let currentFD = retainActiveFD() else { return }
        defer { releaseActiveFD() }
        var size = Int32(bytes)
        setsockopt(currentFD, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    func setReadTimeout(seconds: Double) {
        guard let currentFD = retainActiveFD() else { return }
        defer { releaseActiveFD() }
        var tv = timeval(
            tv_sec: Int(seconds),
            tv_usec: __darwin_suseconds_t((seconds - floor(seconds)) * 1_000_000)
        )
        setsockopt(currentFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func writeAll(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard let currentFD = retainActiveFD() else { throw SocketError.closed }
        defer { releaseActiveFD() }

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
        guard let currentFD = retainActiveFD() else { throw SocketError.closed }
        defer { releaseActiveFD() }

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
        guard let currentFD = retainActiveFD() else { return nil }
        defer { releaseActiveFD() }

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
        var fdToShutdown: Int32 = -1
        var fdToClose: Int32 = -1
        lock.lock()
        if !closed {
            closed = true
            fdToShutdown = fd
            if inFlightCount == 0 && fd >= 0 {
                fdToClose = fd
                fd = -1
            }
        }
        lock.unlock()

        if fdToShutdown >= 0 {
            // Wake any thread currently blocked in recv()/send() without reusing fd yet.
            Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }
}

// MARK: - 2. Idempotent Server JAR Deployer (Shared Safe Cache Across Windows)

final class NativeScrcpyServerDeployer {
    static let shared = NativeScrcpyServerDeployer()

    private let deployQueue = DispatchQueue(label: "com.scrcpy.remote.native.deployer")
    private var verifiedSerialSizes: [String: UInt64] = [:]

    private init() {}

    /// Ensures the target Android device is reachable via ADB and has the requested bundled
    /// scrcpy-server binary deployed at `remoteJarPath`. Safe to call concurrently from multiple windows.
    func ensureDeviceReadyAndServerDeployed(
        serial: String,
        listenPort: Int,
        bundledResourceName: String = ScrcpyV4ServerLaunchConfig.bundledResourceName,
        remoteJarPath: String = ScrcpyV4ServerLaunchConfig.deviceJarPath,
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
            guard let localServerPath = Bundle.main.path(forResource: bundledResourceName, ofType: ""),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: localServerPath),
                  let localSize = attrs[.size] as? UInt64,
                  localSize > 1024 else {
                throw NSError(
                    domain: "NativeVirtualAppSession",
                    code: 1003,
                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Bundled scrcpy-server binary is missing.", comment: "Missing server binary")]
                )
            }

            // 3. Fast in-memory cache check + lightweight remote file-size check (scoped per jar path)
            let cacheKey = "\(serial)|\(remoteJarPath)"
            if !forcePush && verifiedSerialSizes[cacheKey] == localSize {
                if let remoteSize = queryRemoteFileSize(serial: serial, listenPort: listenPort, path: remoteJarPath),
                   remoteSize == localSize {
                    return
                }
            } else if !forcePush {
                if let remoteSize = queryRemoteFileSize(serial: serial, listenPort: listenPort, path: remoteJarPath),
                   remoteSize == localSize {
                    verifiedSerialSizes[cacheKey] = localSize
                    return
                }
            }

            // 4. Push scrcpy-server binary to `remoteJarPath`
            var pushRC: Int32 = -1
            let pushOut = ADBClient.shared().executeADBCommand(
                ["-s", serial, "push", localServerPath, remoteJarPath],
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
            verifiedSerialSizes[cacheKey] = localSize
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

/// Live metadata snapshot for an open virtual app window (safe for SwiftUI rendering & tests).
public struct NativeVirtualAppWindowRecord: Identifiable, Equatable {
    public var id: UUID { windowInstanceID }
    public let windowInstanceID: UUID
    public let payload: VirtualAppWindowPayload
    public var appLabel: String
    public var serial: String
    public var scidHex: String
    public var virtualDisplayId: String?
    public var state: NativeVirtualAppSessionState
    public var isAudioActive: Bool
    public var isBackgrounded: Bool
    public var sceneSessionID: String?
    public var startedAt: Date
}

/// Tracks live native virtual app windows, binds them to iPadOS `UIScene` lifecycle events
/// (`UIScene.didDisconnectNotification`), and enables deterministic forced teardown & remote cleanup.
@MainActor
public final class NativeVirtualAppWindowTracker: ObservableObject {
    public static let shared = NativeVirtualAppWindowTracker()

    @Published public private(set) var activeWindowPayloads: [UUID: VirtualAppWindowPayload] = [:]
    @Published public private(set) var windowRecords: [UUID: NativeVirtualAppWindowRecord] = [:]
    @Published public private(set) var lastCleanupSummary: String? = nil

    private final class WeakSessionRef {
        weak var session: NativeVirtualAppSession?
        init(_ session: NativeVirtualAppSession) {
            self.session = session
        }
    }

    private var sessionRefs: [UUID: WeakSessionRef] = [:]
    private var sceneDisconnectObserver: NSObjectProtocol? = nil

    private init() {
        sceneDisconnectObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let scene = notification.object as? UIScene else { return }
            let persistentID = scene.session.persistentIdentifier
            Task { @MainActor [weak self] in
                self?.handleSceneDisconnected(persistentID: persistentID)
            }
        }
    }

    public var orderedRecords: [NativeVirtualAppWindowRecord] {
        windowRecords.values.sorted { $0.startedAt > $1.startedAt }
    }

    public var activeCount: Int {
        activeWindowPayloads.count
    }

    public func register(_ payload: VirtualAppWindowPayload) {
        activeWindowPayloads[payload.windowInstanceID] = payload
        if windowRecords[payload.windowInstanceID] == nil {
            windowRecords[payload.windowInstanceID] = NativeVirtualAppWindowRecord(
                windowInstanceID: payload.windowInstanceID,
                payload: payload,
                appLabel: payload.displayAppTitle,
                serial: payload.serial,
                scidHex: "",
                virtualDisplayId: nil,
                state: .connecting(""),
                isAudioActive: false,
                isBackgrounded: false,
                sceneSessionID: nil,
                startedAt: Date()
            )
        }
    }

    public func registerSession(
        _ session: NativeVirtualAppSession,
        scid: UInt32,
        serial: String,
        sceneSessionID: String? = nil
    ) {
        let id = session.id
        sessionRefs[id] = WeakSessionRef(session)
        activeWindowPayloads[id] = session.payload
        let scidHex = scid == 0 ? "" : String(format: "%08x", scid & 0x7FFF_FFFF)
        var record = windowRecords[id] ?? NativeVirtualAppWindowRecord(
            windowInstanceID: id,
            payload: session.payload,
            appLabel: session.currentAppLabel,
            serial: serial,
            scidHex: scidHex,
            virtualDisplayId: session.virtualDisplayId,
            state: session.state,
            isAudioActive: session.audioState.isActive,
            isBackgrounded: false,
            sceneSessionID: sceneSessionID,
            startedAt: Date()
        )
        record.appLabel = session.currentAppLabel
        record.serial = serial
        if !scidHex.isEmpty { record.scidHex = scidHex }
        record.virtualDisplayId = session.virtualDisplayId
        record.state = session.state
        record.isAudioActive = session.audioState.isActive
        if let sceneSessionID, !sceneSessionID.isEmpty {
            record.sceneSessionID = sceneSessionID
        }
        windowRecords[id] = record
    }

    public func updateWindow(
        windowInstanceID: UUID,
        appLabel: String? = nil,
        serial: String? = nil,
        virtualDisplayId: String? = nil,
        state: NativeVirtualAppSessionState? = nil,
        isAudioActive: Bool? = nil,
        isBackgrounded: Bool? = nil,
        sceneSessionID: String? = nil
    ) {
        guard var record = windowRecords[windowInstanceID] else { return }
        if let appLabel { record.appLabel = appLabel }
        if let serial, !serial.isEmpty { record.serial = serial }
        if let virtualDisplayId { record.virtualDisplayId = virtualDisplayId }
        if let state { record.state = state }
        if let isAudioActive { record.isAudioActive = isAudioActive }
        if let isBackgrounded { record.isBackgrounded = isBackgrounded }
        if let sceneSessionID, !sceneSessionID.isEmpty { record.sceneSessionID = sceneSessionID }
        windowRecords[windowInstanceID] = record
    }

    public func unregister(windowInstanceID: UUID) {
        activeWindowPayloads.removeValue(forKey: windowInstanceID)
        windowRecords.removeValue(forKey: windowInstanceID)
        sessionRefs.removeValue(forKey: windowInstanceID)
    }

    /// Deterministically tears down any virtual app session attached to a disconnected `UIScene`.
    public func handleSceneDisconnected(persistentID: String) {
        let matchingIDs = windowRecords.values
            .filter { $0.sceneSessionID == persistentID }
            .map(\.windowInstanceID)

        for id in matchingIDs {
            print("🧹 [WindowTracker] Scene disconnected (\(persistentID)); force-stopping window \(id)")
            forceClose(windowInstanceID: id, destroySceneSession: false)
        }
    }

    /// Brings an existing dedicated virtual window scene to the foreground.
    public func focusWindow(windowInstanceID: UUID) {
        guard let record = windowRecords[windowInstanceID] else { return }
        let matchedSession = UIApplication.shared.openSessions.first { session in
            if let expected = record.sceneSessionID, !expected.isEmpty {
                return session.persistentIdentifier == expected
            }
            if let activity = session.stateRestorationActivity,
               let decoded = VirtualAppWindowPayload(userActivity: activity) {
                return decoded.windowInstanceID == windowInstanceID
            }
            return false
        }
        let options = UIScene.ActivationRequestOptions()
        options.requestingScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        UIApplication.shared.requestSceneSessionActivation(
            matchedSession,
            userActivity: matchedSession == nil ? record.payload.toUserActivity() : nil,
            options: options
        ) { error in
            print("⚠️ [WindowTracker] Failed to focus window \(windowInstanceID): \(error.localizedDescription)")
        }
    }

    /// Force-stops a single virtual app window, kills its remote `scrcpy-server` scid,
    /// unregisters it, and optionally destroys its iPadOS `UISceneSession`.
    public func forceClose(windowInstanceID: UUID, destroySceneSession: Bool = true) {
        let record = windowRecords[windowInstanceID]
        let session = sessionRefs[windowInstanceID]?.session

        if let session {
            session.stop()
        } else if let record, !record.serial.isEmpty, !record.scidHex.isEmpty {
            NativeVirtualAppSession.killRemoteServer(serial: record.serial, scidHex: record.scidHex)
        }

        if destroySceneSession,
           UIApplication.shared.supportsMultipleScenes,
           let sceneID = record?.sceneSessionID,
           let sceneSession = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == sceneID }) {
            let options = UIWindowSceneDestructionRequestOptions()
            options.windowDismissalAnimation = .standard
            UIApplication.shared.requestSceneSessionDestruction(sceneSession, options: options) { error in
                print("⚠️ [WindowTracker] Scene destruction error: \(error.localizedDescription)")
            }
        }

        unregister(windowInstanceID: windowInstanceID)
    }

    /// Closes every tracked virtual app window and cleans up each window's remote `scrcpy-server` process.
    @discardableResult
    public func closeAllWindowsAndCleanupRemote() -> Int {
        let ids = Array(Set(Array(activeWindowPayloads.keys) + Array(windowRecords.keys)))
        for id in ids {
            forceClose(windowInstanceID: id, destroySceneSession: true)
        }
        let summary = String(
            format: NSLocalizedString("Closed %d virtual window(s) and cleaned remote servers", comment: "Close all windows summary"),
            ids.count
        )
        lastCleanupSummary = summary
        if activeCount == 0 && SessionConnectionManager.shared.connectionStatus == ScrcpyStatusDisconnected {
            BackgroundKeepAliveManager.shared.sessionDisconnected()
        }
        return ids.count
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
    private static let plausiblePhoneOverrideRange = 320...700

    /// Returns true strictly for non-zero numeric virtual display IDs (protects Display 0).
    public static func isValidVirtualDisplayId(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let safeId = raw.filter(\.isNumber)
        return !safeId.isEmpty && safeId != "0"
    }

    /// Returns true when too few new frames arrived after a hot `wm density -d` + `resetVideo`
    /// cycle, indicating a stalled or black virtual display that needs self-healing.
    public static func shouldRecoverAfterHotDPI(
        framesBefore: UInt64,
        framesAfter: UInt64,
        minimumNewFrames: UInt64 = 2
    ) -> Bool {
        let delta = framesAfter >= framesBefore ? (framesAfter - framesBefore) : 0
        return delta < minimumNewFrames
    }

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

    public static func buildKillCachedProcessCommand(packageName: String, userId: Int) -> String {
        let safePkg = packageName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        if userId > 0 {
            return "am kill --user \(userId) \(safePkg) 2>/dev/null || am kill \(safePkg) 2>&1"
        }
        return "am kill \(safePkg) 2>&1"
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

    /// Parses Display 0 effective density from `wm density` using OpenDeX's rule:
    /// a plausible override (320...700) wins, otherwise Physical density, avoiding leaked virtual DPI values.
    public static func parsePhysicalDensity(fromWmDensityOutput output: String) -> Int? {
        func extractInt(pattern: String) -> Int? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
                  let range = Range(match.range(at: 1), in: output) else {
                return nil
            }
            return Int(output[range])
        }
        let overrideDPI = extractInt(pattern: #"Override density:\s*(\d+)"#)
        let physicalDPI = extractInt(pattern: #"Physical density:\s*(\d+)"#)
        if let overrideDPI, plausiblePhoneOverrideRange.contains(overrideDPI) {
            return overrideDPI
        }
        return physicalDPI ?? overrideDPI
    }

    /// Splits a `dumpsys activity activities` dump into `{displayId: sectionText}` strictly by display header.
    public static func activitiesByDisplay(fromActivitiesDump dump: String) -> [String: String] {
        guard !dump.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"(?:Display\s*#|Display:\s*mDisplayId=)(\d+)"#) else {
            return [:]
        }
        let nsDump = dump as NSString
        let matches = regex.matches(in: dump, range: NSRange(location: 0, length: nsDump.length))
        guard !matches.isEmpty else { return [:] }

        var sections: [String: String] = [:]
        for (idx, match) in matches.enumerated() {
            let idRange = match.range(at: 1)
            let displayId = nsDump.substring(with: idRange)
            let contentStart = match.range.location + match.range.length
            let contentEnd = (idx + 1 < matches.count) ? matches[idx + 1].range.location : nsDump.length
            let length = max(0, contentEnd - contentStart)
            let section = nsDump.substring(with: NSRange(location: contentStart, length: length))
            if let existing = sections[displayId] {
                sections[displayId] = existing + "\n" + section
            } else {
                sections[displayId] = section
            }
        }
        return sections
    }

    /// Extracts the most recent task id for `packageName` strictly inside `displayId`'s section
    /// (no cross-display fallback, matching OpenDeX's strict `find_task_id_for_package`).
    public static func parseTaskID(
        forPackage packageName: String,
        displayId: String,
        fromActivitiesDump dump: String
    ) -> String? {
        let safeDisplay = displayId.filter(\.isNumber)
        let safePkg = packageName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        guard !safeDisplay.isEmpty, !safePkg.isEmpty else { return nil }
        guard let section = activitiesByDisplay(fromActivitiesDump: dump)[safeDisplay], !section.isEmpty else {
            return nil
        }

        let escapedPkg = NSRegularExpression.escapedPattern(for: safePkg)
        // Prefer ActivityRecord's `t<id>` token, then Task header `#<id>`.
        let patterns = [
            #"ActivityRecord\{[^}]*?"# + escapedPkg + #"[^}]*?\st(\d+)\}"#,
            #"Task\{[a-f0-9]+\s+#(\d+)[^}]*?"# + escapedPkg
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: section, range: NSRange(section.startIndex..., in: section)),
                  let idRange = Range(match.range(at: 1), in: section) else {
                continue
            }
            return String(section[idRange])
        }
        return nil
    }

    public static func buildMoveTaskToDisplayCommand(taskId: String, displayId: String) -> String {
        let safeTask = taskId.filter(\.isNumber)
        let safeDisp = displayId.filter(\.isNumber)
        return "am display move-stack \(safeTask) \(safeDisp) 2>&1"
    }

    /// Builds an explicit Display 0 hand-back `am start` fallback command.
    /// Single-quotes the component name so `$InnerClass` survives Android `/system/bin/sh` expansion.
    public static func buildHandBackStartCommand(
        packageName: String,
        userId: Int,
        component: String?
    ) -> String {
        let safePkg = packageName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        let userArg = userId > 0 ? "--user \(userId) " : ""
        let rawComponent: String? = {
            guard let component, !component.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.contains("/") ? trimmed : "\(safePkg)/\(trimmed)"
        }()
        if let comp = rawComponent {
            let singleQuoted = "'" + comp.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "am start \(userArg)--display 0 -f 0x10020000 --activity-reorder-to-front -n \(singleQuoted) 2>&1"
        }
        return "COMP=$(cmd package resolve-activity --brief \(userArg)\(safePkg) 2>/dev/null | tail -n 1); if [ -n \"$COMP\" ] && [ \"$COMP\" != \"No activity found\" ]; then am start \(userArg)--display 0 -f 0x10020000 --activity-reorder-to-front -n \"$COMP\" 2>&1; else am start \(userArg)--display 0 -f 0x10020000 --activity-reorder-to-front -p \(safePkg) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>&1; fi"
    }
}

/// Immutable snapshot of user-configurable scrcpy v5.2 virtual display compatibility switches.
private struct VirtualDisplayCompatSnapshot: Sendable {
    let vdSystemDecorations: Bool
    let vdDesktopMode: Bool
    let flexDisplay: Bool
    let ignoreVideoEncoderConstraints: Bool
    let vdDestroyContent: Bool
}

public enum VirtualStreamTelemetryFormatter {
    public static func formatBitrateShort(kbps: Int) -> String {
        guard kbps > 0 else { return "0K" }
        if kbps >= 1000 {
            return String(format: "%.1fM", Double(kbps) / 1000.0)
        }
        return "\(kbps)K"
    }

    public static func formatBitrateLong(kbps: Int) -> String {
        guard kbps > 0 else { return "0 kbps" }
        if kbps >= 1000 {
            return String(format: "%.1f Mbps", Double(kbps) / 1000.0)
        }
        return "\(kbps) kbps"
    }

    public static func formatCompactHandleMetrics(bitrateKbps: Int, rttMs: Double) -> String {
        var parts: [String] = []
        if bitrateKbps > 0 {
            parts.append(formatBitrateShort(kbps: bitrateKbps))
        }
        if rttMs > 0 {
            parts.append(String(format: "%.0fms", rttMs))
        }
        return parts.joined(separator: " · ")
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
    @Published public private(set) var currentBitrateKbps: Int = 0
    @Published public private(set) var currentDecodeLatencyMs: Double = 0
    @Published public private(set) var currentFrameIntervalMs: Double = 0
    @Published public private(set) var currentTransportRTTMs: Double = 0
    @Published public var isAutoResizeEnabled: Bool = true
    @Published public private(set) var resolvedSerial: String = ""
    @Published public private(set) var audioState: VirtualAppAudioState = .muted
    @Published public private(set) var reconnectionPhase: VirtualAppReconnectionPhase = .idle
    @Published public private(set) var isApplyingDPI: Bool = false
    /// Records whether this device supports zero-interruption hot `wm density -d` updates.
    @Published public private(set) var supportsHotDPI: Bool? = nil

    private let audioPlayer = NativeVirtualAppAudioPlayer()
    private var explicitOverrideDPI: Int? = nil
    private var forceNoStopOnNextLaunch: Bool = false
    private var isDPIOperationInFlight: Bool = false
    private var pendingDPITarget: (dpi: Int?, scope: VirtualAppDPISaveScope, silentToast: Bool, preferRebuild: Bool)? = nil
    private weak var lastDPIOverlayWindow: UIWindow? = nil
    private var dpiWatchdogWorkItem: DispatchWorkItem? = nil
    private var rttProbeTimer: DispatchSourceTimer? = nil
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
        private var generation: UInt64 = 0
        private var resolvedSerial: String = ""
        private var serverLogTail: [String] = []
        private var videoSize: CGSize = .zero
        private var controlSocket: ADBPOSIXSocket?
        private weak var activeDecoder: NativeHardwareVideoDecoder?
        private var decodedFrameCount: UInt64 = 0
        private var onDecodedSampleBuffer: ((CMSampleBuffer, Bool) -> Void)?
        private var pendingMovePackets: [UInt64: Data] = [:]
        private var moveDrainScheduled = false

        func advanceGeneration(stopped: Bool) -> UInt64 {
            lock.lock()
            generation &+= 1
            self.stopped = stopped
            let gen = generation
            if stopped {
                controlSocket = nil
                activeDecoder = nil
                pendingMovePackets.removeAll(keepingCapacity: true)
                moveDrainScheduled = false
            }
            lock.unlock()
            return gen
        }

        func isActive(generation expected: UInt64) -> Bool {
            lock.lock()
            let active = (!stopped && generation == expected)
            lock.unlock()
            return active
        }

        func currentGeneration() -> UInt64 {
            lock.lock()
            let g = generation
            lock.unlock()
            return g
        }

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

        func setResolvedSerial(_ serial: String) {
            lock.lock()
            resolvedSerial = serial
            lock.unlock()
        }

        func currentResolvedSerial() -> String {
            lock.lock()
            let s = resolvedSerial
            lock.unlock()
            return s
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

        func setActiveDecoder(_ decoder: NativeHardwareVideoDecoder?) {
            lock.lock()
            activeDecoder = decoder
            lock.unlock()
        }

        func currentActiveDecoder() -> NativeHardwareVideoDecoder? {
            lock.lock()
            let d = activeDecoder
            lock.unlock()
            return d
        }

        func incrementDecodedFrameCount() {
            lock.lock()
            decodedFrameCount &+= 1
            lock.unlock()
        }

        func currentDecodedFrameCount() -> UInt64 {
            lock.lock()
            let count = decodedFrameCount
            lock.unlock()
            return count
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
        self.runtimeState.setResolvedSerial(payload.serial)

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
            guard let self else { return }
            self.audioState = newState
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: self.id,
                isAudioActive: newState.isActive
            )
        }
    }

    private var isWindowBackgrounded: Bool = false
    private var attachedSceneSessionID: String? = nil

    public func attachSceneSessionID(_ persistentID: String?) {
        guard let persistentID, !persistentID.isEmpty else { return }
        attachedSceneSessionID = persistentID
        NativeVirtualAppWindowTracker.shared.updateWindow(
            windowInstanceID: id,
            sceneSessionID: persistentID
        )
    }

    public func handleSceneEnteredBackground() {
        isWindowBackgrounded = true
        stopTransportRTTProbe()
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        runtimeState.currentActiveDecoder()?.suspendForBackground()
        NativeVirtualAppWindowTracker.shared.updateWindow(
            windowInstanceID: id,
            isBackgrounded: true
        )
    }

    /// Sends a best-effort asynchronous `pkill -f 'scid=<hex>'` so orphaned Android
    /// `scrcpy-server` processes and virtual displays never survive window close.
    nonisolated public static func killRemoteServer(serial: String, scidHex: String) {
        let safeHex = scidHex.filter { $0.isHexDigit }
        guard !serial.isEmpty, !safeHex.isEmpty else { return }
        let listenPort = Int(ADBClient.shared().listenPort)
        guard listenPort > 0 else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let killer = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.0) else {
                return
            }
            defer { killer.close() }
            try? killer.switchTransport(serial: serial)
            try? killer.sendADBRequest("shell:pkill -f 'scid=\(safeHex)' >/dev/null 2>&1 || true")
            _ = killer.readChunk(maxBytes: 256)
        }
    }

    deinit {
        let scidToRelease = scid
        let serialToKill = runtimeState.currentResolvedSerial()
        let sh = shellSocket
        let vid = videoSocket
        let ctrl = controlSocket
        audioPlayer.stop()
        if scidToRelease != 0 {
            let scidHex = String(format: "%08x", scidToRelease & 0x7FFF_FFFF)
            NativeVirtualAppResourceAllocator.shared.releaseSCID(scidToRelease)
            if !serialToKill.isEmpty {
                Self.killRemoteServer(serial: serialToKill, scidHex: scidHex)
            }
        }
        DispatchQueue.global(qos: .utility).async {
            ctrl?.close()
            vid?.close()
            sh?.close()
        }
    }

    // MARK: - Lifecycle

    nonisolated private func setStoppedFlag(_ value: Bool) {
        runtimeState.setStopped(value)
    }

    nonisolated private func checkStopped() -> Bool {
        runtimeState.isStopped()
    }

    nonisolated private func isGenerationActive(_ generation: UInt64) -> Bool {
        runtimeState.isActive(generation: generation)
    }

    public func start(initialViewportSizePoints: CGSize, scale: CGFloat) {
        guard state == .idle || state.isDisconnectedOrFailed else { return }

        let activeGeneration = runtimeState.advanceGeneration(stopped: false)
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        hasStartedInitialApp = false
        isWindowBackgrounded = false
        lastViewportPoints = initialViewportSizePoints
        lastViewportScale = max(1.0, scale)

        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let rememberedDPI = explicitOverrideDPI
            ?? MultiWindowPreferencesStore.shared.resolvedPreferredDPI(
                forPackage: currentPackageName,
                userId: currentUserId
            )
        let dpiMode: VirtualDisplayDPIMode = (rememberedDPI != nil) ? .custom : .autoTablet

        let prefs = MultiWindowPreferencesStore.shared
        let maxLongEdge = prefs.virtualDisplayResolutionCap.maxLongEdge
        let initialSpec = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: initialViewportSizePoints.width > 120 && initialViewportSizePoints.height > 120
                ? initialViewportSizePoints
                : (isPad ? CGSize(width: 560, height: 740) : UIScreen.main.bounds.size),
            scale: lastViewportScale,
            dpiMode: dpiMode,
            customDPI: rememberedDPI,
            maxLongEdge: maxLongEdge,
            isPad: isPad
        )
        activeDPI = initialSpec.dpi
        lastRequestedPixelSize = CGSize(width: initialSpec.width, height: initialSpec.height)

        let allocatedSCID = NativeVirtualAppResourceAllocator.shared.allocateSCID()
        scid = allocatedSCID
        let connectingState: NativeVirtualAppSessionState = .connecting(
            String(
                format: NSLocalizedString("Connecting to %@...", comment: "Native virtual app connecting status"),
                payload.deviceDisplayName.isEmpty ? payload.serial : payload.deviceDisplayName
            )
        )
        state = connectingState
        NativeVirtualAppWindowTracker.shared.registerSession(
            self,
            scid: allocatedSCID,
            serial: resolvedSerial,
            sceneSessionID: attachedSceneSessionID
        )

        let payloadCopy = payload
        let codecCopy = preferredCodec
        let longEdge = max(initialSpec.width, initialSpec.height)
        let bitRateCopy = max(
            videoBitRate,
            VirtualDisplayResolutionCap.recommendedMinimumBitRate(forLongEdge: longEdge)
        )
        let maxFPSCopy = maxFPS
        let effectiveDesktopMode = prefs.vdDesktopMode && !forceDisableDesktopModeForSession
        activeSessionDesktopMode = effectiveDesktopMode
        let compatSnapshot = VirtualDisplayCompatSnapshot(
            vdSystemDecorations: prefs.vdSystemDecorations,
            vdDesktopMode: effectiveDesktopMode,
            flexDisplay: prefs.vdFlexDisplayEnabled,
            ignoreVideoEncoderConstraints: prefs.vdIgnoreEncoderConstraints,
            vdDestroyContent: prefs.vdDestroyContentOnClose
        )

        Task {
            // Resolve Tailscale forwarded address if the saved session uses Tailscale
            var effectiveSerial = payloadCopy.serial
            if payloadCopy.useTailscale,
               let savedModel = SessionManager.shared.getSession(id: payloadCopy.sessionID),
               let netInfo = await SessionNetworking.shared.getConnectionInfo(for: savedModel) {
                effectiveSerial = "\(netInfo.host):\(netInfo.port)"
            }
            guard self.isGenerationActive(activeGeneration) else { return }
            self.resolvedSerial = effectiveSerial
            self.runtimeState.setResolvedSerial(effectiveSerial)
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: self.id,
                serial: effectiveSerial
            )

            self.ioQueue.async { [weak self] in
                guard let self, self.isGenerationActive(activeGeneration) else { return }
                self.runConnectionPipeline(
                    generation: activeGeneration,
                    serial: effectiveSerial,
                    scid: allocatedSCID,
                    initialSpec: initialSpec,
                    codec: codecCopy,
                    bitRate: bitRateCopy,
                    maxFPS: maxFPSCopy,
                    compat: compatSnapshot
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

    public func stop(silent: Bool = false, skipCachedProcessKill: Bool = false) {
        _ = runtimeState.advanceGeneration(stopped: true)
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        dpiWatchdogWorkItem?.cancel()
        dpiWatchdogWorkItem = nil
        appLaunchVerifyWorkItem?.cancel()
        appLaunchVerifyWorkItem = nil
        stopTransportRTTProbe()
        isDPIOperationInFlight = false
        pendingDPITarget = nil
        currentBitrateKbps = 0
        currentDecodeLatencyMs = 0
        currentFrameIntervalMs = 0
        currentTransportRTTMs = 0
        audioPlayer.stop()
        if !silent {
            reconnectionPhase = .idle
            hasEverStreamed = false
        }

        let ctrl = controlSocket
        let vid = videoSocket
        let sh = shellSocket
        let scidToRelease = scid
        let serialToKill = resolvedSerial
        let pkgToClean = currentPackageName
        let uidToClean = currentUserId
        let shouldKillCachedProcess = !silent && !skipCachedProcessKill && explicitOverrideDPI != nil && !pkgToClean.isEmpty
        controlSocket = nil
        videoSocket = nil
        shellSocket = nil
        scid = 0

        // Close sockets off the blocked serial `ioQueue` so in-flight connect/read loops unwind IMMEDIATELY.
        DispatchQueue.global(qos: .userInitiated).async {
            ctrl?.close()
            vid?.close()
            sh?.close()
        }

        if scidToRelease != 0 {
            let scidHex = String(format: "%08x", scidToRelease & 0x7FFF_FFFF)
            NativeVirtualAppResourceAllocator.shared.releaseSCID(scidToRelease)
            if !serialToKill.isEmpty {
                Self.killRemoteServer(serial: serialToKill, scidHex: scidHex)
                if shouldKillCachedProcess {
                    // OpenDeX technique: drop cached process born under custom virtual DPI on true close.
                    let listenPort = Int(ADBClient.shared().listenPort)
                    if listenPort > 0 {
                        let killCmd = VirtualDisplayShellControlBuilder.buildKillCachedProcessCommand(
                            packageName: pkgToClean,
                            userId: uidToClean
                        )
                        DispatchQueue.global(qos: .utility).async {
                            _ = Self.runShellOutput(serial: serialToKill, listenPort: listenPort, command: killCmd, timeoutSeconds: 3.0)
                        }
                    }
                }
            }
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
        generation: UInt64,
        serial: String,
        scid: UInt32,
        initialSpec: VirtualDisplaySpec,
        codec: ScrcpyV4VideoCodec,
        bitRate: Int,
        maxFPS: Int,
        compat: VirtualDisplayCompatSnapshot
    ) {
        guard isGenerationActive(generation) else { return }

        // Step 1: Ensure in-process ADB daemon is running and get its local TCP listen port
        let adb = ADBClient.shared()
        guard adb.ensureADBLaunched() else {
            failSession(NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error"), generation: generation)
            return
        }
        let listenPort = Int(adb.listenPort)
        guard listenPort > 0 else {
            failSession(NSLocalizedString("Local ADB daemon port is unavailable.", comment: "ADB port error"), generation: generation)
            return
        }

        // Step 2: Ensure device transport is connected and scrcpy-server.jar is deployed (idempotent)
        updateConnectingMessage(NSLocalizedString("Preparing virtual display...", comment: "Preparing virtual display status"), generation: generation)
        do {
            try NativeScrcpyServerDeployer.shared.ensureDeviceReadyAndServerDeployed(
                serial: serial,
                listenPort: listenPort
            )
        } catch {
            failSession(error.localizedDescription, generation: generation)
            return
        }

        if !isGenerationActive(generation) { return }

        // Step 3: Launch dedicated `scrcpy-server` v5.2 instance on its own shell TCP socket
        let hexSCID = NativeVirtualAppResourceAllocator.hexSCID(scid)
        let launchConfig = ScrcpyV4ServerLaunchConfig(
            scid: scid,
            displaySpec: initialSpec,
            videoCodec: codec,
            videoBitRate: bitRate,
            maxFPS: maxFPS,
            vdDestroyContent: compat.vdDestroyContent,
            vdSystemDecorations: compat.vdSystemDecorations,
            vdDesktopMode: compat.vdDesktopMode,
            flexDisplay: compat.flexDisplay,
            ignoreVideoEncoderConstraints: compat.ignoreVideoEncoderConstraints,
            vdName: "scrcpy_\(hexSCID)",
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
            ), generation: generation)
            return
        }

        Task { @MainActor [weak self] in
            guard let self, self.isGenerationActive(generation) else {
                openedShellSocket.close()
                return
            }
            self.shellSocket = openedShellSocket
        }

        // Drain server stdout/stderr on its own thread and parse `virtualDisplayId`
        startShellLogReader(socket: openedShellSocket, generation: generation)

        // Step 4: Connect Video socket to `localabstract:scrcpy_<scid>` (poll until server binds)
        updateConnectingMessage(
            String(
                format: NSLocalizedString("Starting %@...", comment: "Starting app status"),
                payload.appLabel
            ),
            generation: generation
        )

        guard let openedVideoSocket = connectAbstractSocketWithRetry(
            generation: generation,
            listenPort: listenPort,
            serial: serial,
            socketName: socketName,
            expectDummyByte: true,
            maxAttempts: 90,
            delayMs: 80
        ) else {
            if isGenerationActive(generation) {
                let tail = recentServerErrorSummary()
                let baseMsg = NSLocalizedString("Timed out connecting to virtual display video stream.", comment: "Video connect timeout")
                failSession(tail.isEmpty ? baseMsg : "\(baseMsg)\n\(tail)", generation: generation)
            }
            openedShellSocket.close()
            return
        }

        // Step 5: Connect Control socket to `localabstract:scrcpy_<scid>`
        guard let openedControlSocket = connectAbstractSocketWithRetry(
            generation: generation,
            listenPort: listenPort,
            serial: serial,
            socketName: socketName,
            expectDummyByte: false,
            maxAttempts: 25,
            delayMs: 50
        ) else {
            if isGenerationActive(generation) {
                failSession(NSLocalizedString("Failed to open virtual display control channel.", comment: "Control connect failed"), generation: generation)
            }
            openedVideoSocket.close()
            openedShellSocket.close()
            return
        }

        guard isGenerationActive(generation) else {
            openedVideoSocket.close()
            openedControlSocket.close()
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
            guard let self, self.isGenerationActive(generation) else {
                openedVideoSocket.close()
                openedControlSocket.close()
                openedShellSocket.close()
                return
            }
            self.videoSocket = openedVideoSocket
            self.controlSocket = openedControlSocket
        }

        // Start device-message reader on control socket (drains clipboard/ack messages)
        startControlDeviceMessageReader(socket: openedControlSocket, generation: generation)

        // Step 6: Run video stream handshake + demux + hardware sample buffer loop
        videoReadQueue.async { [weak self] in
            self?.runVideoStreamLoop(
                generation: generation,
                videoSocket: openedVideoSocket,
                controlSocket: openedControlSocket,
                shellSocket: openedShellSocket
            )
        }
    }

    nonisolated private func connectAbstractSocketWithRetry(
        generation: UInt64,
        listenPort: Int,
        serial: String,
        socketName: String,
        expectDummyByte: Bool,
        maxAttempts: Int,
        delayMs: UInt32
    ) -> ADBPOSIXSocket? {
        for _ in 0..<maxAttempts {
            if !isGenerationActive(generation) { return nil }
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

    nonisolated private func startShellLogReader(socket: ADBPOSIXSocket, generation: UInt64) {
        shellLogQueue.async { [weak self] in
            var lineRemainder = ""
            while let self, self.isGenerationActive(generation), let chunk = socket.readChunk(maxBytes: 2048) {
                let text = String(decoding: chunk, as: UTF8.self)
                let combined = lineRemainder + text
                let parts = combined.components(separatedBy: "\n")
                lineRemainder = parts.last ?? ""

                for line in parts.dropLast() {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    self.recordServerLogLine(trimmed)
                    if Self.serverLogIndicatesAppLaunchFailure(trimmed) {
                        NSLog("[NativeVirtualAppSession] App launch error from server log: %@", trimmed)
                        Task { @MainActor [weak self] in
                            guard let self, self.isGenerationActive(generation) else { return }
                            self.handleDetectedAppLaunchFailure(reason: trimmed, generation: generation)
                        }
                    }
                    if let parsedVDId = ScrcpyV4ServerLaunchConfig.parseVirtualDisplayId(fromServerLogLine: trimmed) {
                        Task { @MainActor [weak self] in
                            guard let self, self.isGenerationActive(generation) else { return }
                            self.virtualDisplayId = parsedVDId
                            NativeVirtualAppWindowTracker.shared.updateWindow(
                                windowInstanceID: self.id,
                                virtualDisplayId: parsedVDId
                            )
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

    nonisolated private func startControlDeviceMessageReader(socket: ADBPOSIXSocket, generation: UInt64) {
        controlReadQueue.async { [weak self] in
            while let self, self.isGenerationActive(generation) {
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

    nonisolated private func runVideoStreamLoop(
        generation: UInt64,
        videoSocket: ADBPOSIXSocket,
        controlSocket: ADBPOSIXSocket,
        shellSocket: ADBPOSIXSocket
    ) {
        defer {
            controlSocket.close()
            videoSocket.close()
            shellSocket.close()
        }
        do {
            // 1. Read 64-byte device name meta
            let deviceMetaData = try videoSocket.readExact(ScrcpyV4StreamParser.deviceMetaLength)
            let parsedDeviceName = ScrcpyV4StreamParser.parseDeviceName(from: deviceMetaData) ?? ""

            // 2. Read 4-byte codec id
            let codecData = try videoSocket.readExact(ScrcpyV4StreamParser.codecIdLength)
            guard let parsedCodec = ScrcpyV4StreamParser.parseCodecId(from: codecData) else {
                failSession(NSLocalizedString("Invalid video codec header from device.", comment: "Codec header error"), generation: generation)
                return
            }

            let activeCodec: ScrcpyV4VideoCodec
            switch parsedCodec {
            case .h264:
                activeCodec = .h264
            case .h265:
                activeCodec = .h265
            case .disabled, .configError:
                failSession(NSLocalizedString("Android device failed to initialize virtual display encoder.", comment: "Encoder init error"), generation: generation)
                return
            default:
                failSession(NSLocalizedString("Unsupported video codec from Android device.", comment: "Unsupported codec error"), generation: generation)
                return
            }

            // 3. Read initial 12-byte session header (MSB=1, width & height)
            var headerBuf = Data(count: ScrcpyV4StreamParser.packetHeaderLength)
            try videoSocket.readExact(into: &headerBuf, count: ScrcpyV4StreamParser.packetHeaderLength)
            guard case let .session(initW, initH, _) = ScrcpyV4StreamParser.parsePacketHeader(from: headerBuf) else {
                failSession(NSLocalizedString("Unexpected stream framing (missing initial session header).", comment: "Missing session header"), generation: generation)
                return
            }

            let initSize = CGSize(width: CGFloat(initW), height: CGFloat(initH))
            runtimeState.setVideoSize(initSize)

            Task { @MainActor [weak self] in
                guard let self, self.isGenerationActive(generation) else { return }
                self.deviceName = parsedDeviceName
                self.videoSize = initSize
                self.state = .streaming
                self.hasEverStreamed = true
                self.reconnectAttemptCount = 0
                self.reconnectionPhase = .idle
                self.startTransportRTTProbe(generation: generation)
                NativeVirtualAppWindowTracker.shared.updateWindow(
                    windowInstanceID: self.id,
                    state: .streaming
                )
                self.launchInitialAppIfNeeded()
            }

            final class FlushFlagBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value = true
                func set(_ v: Bool) {
                    lock.lock()
                    value = v
                    lock.unlock()
                }
                func consume() -> Bool {
                    lock.lock()
                    let v = value
                    value = false
                    lock.unlock()
                    return v
                }
            }

            final class StreamMetricsBox: @unchecked Sendable {
                private let lock = NSLock()
                var bytesInWindow: Int64 = 0
                var framesInWindow: Int = 0
                var lastPacketTime: CFAbsoluteTime = 0
                var emaFrameIntervalMs: Double = 0
                var emaDecodeLatencyMs: Double = 0
                var windowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

                func recordBytes(_ count: Int, isMediaFrame: Bool) {
                    lock.lock()
                    bytesInWindow += Int64(count)
                    if isMediaFrame {
                        let now = CFAbsoluteTimeGetCurrent()
                        if lastPacketTime > 0 {
                            let deltaMs = (now - lastPacketTime) * 1000.0
                            if deltaMs > 0.5 && deltaMs < 1000.0 {
                                emaFrameIntervalMs = emaFrameIntervalMs == 0
                                    ? deltaMs
                                    : (emaFrameIntervalMs * 0.8 + deltaMs * 0.2)
                            }
                        }
                        lastPacketTime = now
                    }
                    lock.unlock()
                }

                func recordDecodeLatency(_ ms: Double) {
                    lock.lock()
                    emaDecodeLatencyMs = emaDecodeLatencyMs == 0
                        ? ms
                        : (emaDecodeLatencyMs * 0.75 + ms * 0.25)
                    lock.unlock()
                }

                func recordDecodedFrameAndFlushIfDue() -> (fps: Int, bitrateKbps: Int, frameIntervalMs: Double, decodeMs: Double)? {
                    lock.lock()
                    framesInWindow += 1
                    let now = CFAbsoluteTimeGetCurrent()
                    let elapsed = now - windowStart
                    guard elapsed >= 1.0 else {
                        lock.unlock()
                        return nil
                    }
                    let fps = Int((Double(framesInWindow) / elapsed).rounded())
                    let kbps = Int((Double(bytesInWindow) * 8.0 / elapsed / 1000.0).rounded())
                    let fi = emaFrameIntervalMs
                    let dec = emaDecodeLatencyMs
                    framesInWindow = 0
                    bytesInWindow = 0
                    windowStart = now
                    lock.unlock()
                    return (fps, kbps, fi, dec)
                }
            }

            let assembler = NativeAnnexBVideoAssembler(codec: activeCodec)
            let hwDecoder = NativeHardwareVideoDecoder()
            var payloadBuf = Data()
            let pendingSessionFlush = FlushFlagBox()
            let metrics = StreamMetricsBox()

            runtimeState.setActiveDecoder(hwDecoder)
            hwDecoder.onDecodeLatencySample = { ms in
                metrics.recordDecodeLatency(ms)
            }
            hwDecoder.onDecodeErrorNeedsReset = { [weak self] in
                guard let self, self.isGenerationActive(generation) else { return }
                self.resetVideo()
            }
            hwDecoder.onDecodedSampleBuffer = { [weak self] decodedSample in
                guard let self, self.isGenerationActive(generation) else { return }
                let shouldFlush = pendingSessionFlush.consume()
                self.runtimeState.incrementDecodedFrameCount()
                // Enqueue DIRECTLY on background decode thread — zero MainActor queueing lag!
                self.runtimeState.deliverSampleBuffer(decodedSample, flushFirst: shouldFlush)

                if let snapshot = metrics.recordDecodedFrameAndFlushIfDue() {
                    Task { @MainActor [weak self] in
                        guard let self, self.isGenerationActive(generation) else { return }
                        self.currentFPS = snapshot.fps
                        self.currentBitrateKbps = snapshot.bitrateKbps
                        self.currentFrameIntervalMs = snapshot.frameIntervalMs
                        self.currentDecodeLatencyMs = snapshot.decodeMs
                    }
                }
            }
            defer {
                runtimeState.setActiveDecoder(nil)
                hwDecoder.invalidate()
            }

            // 4. Main packet demux loop
            while isGenerationActive(generation) {
                try videoSocket.readExact(into: &headerBuf, count: ScrcpyV4StreamParser.packetHeaderLength)
                guard let header = ScrcpyV4StreamParser.parsePacketHeader(from: headerBuf) else {
                    break
                }

                switch header {
                case .session(let newW, let newH, _):
                    assembler.resetForNewSession()
                    hwDecoder.resetForNewSession()
                    pendingSessionFlush.set(true)
                    let newSize = CGSize(width: CGFloat(newW), height: CGFloat(newH))
                    runtimeState.setVideoSize(newSize)
                    Task { @MainActor [weak self] in
                        guard let self, self.isGenerationActive(generation) else { return }
                        self.videoSize = newSize
                        self.onRequestLayerFlush?()
                    }

                case .media(let ptsUs, let isConfig, let isKeyFrame, let packetSize):
                    guard packetSize > 0 && packetSize <= 32 * 1024 * 1024 else {
                        break
                    }
                    try videoSocket.readExact(into: &payloadBuf, count: Int(packetSize))
                    metrics.recordBytes(Int(packetSize) + ScrcpyV4StreamParser.packetHeaderLength, isMediaFrame: !isConfig)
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
            if isGenerationActive(generation) {
                let tail = recentServerErrorSummary()
                let msg = tail.isEmpty ? error.localizedDescription : tail
                Task { @MainActor [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    self.handleUnexpectedStreamLoss(reason: msg)
                }
            }
        }
    }

    private var pendingClonedAppLaunch: (packageName: String, userId: Int, activity: String?, forceStop: Bool)? = nil
    private var forceDisableDesktopModeForSession = false
    private var activeSessionDesktopMode = false
    private var desktopModeFallbackTriggered = false
    private var desktopModeFallbackAttemptedForPkg: String? = nil
    private var appLaunchVerifyWorkItem: DispatchWorkItem? = nil

    nonisolated public static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated public static func serverLogIndicatesAppLaunchFailure(_ line: String) -> Bool {
        let lower = line.lowercased()
        let markers = [
            "securityexception",
            "safeactivityoptions",
            "could not invoke method",
            "no known display id",
            "no app found",
            "cannot create launch intent"
        ]
        return markers.contains { lower.contains($0) }
    }

    nonisolated public static func shellOutputIndicatesAMStartFailure(_ output: String) -> Bool {
        let lower = output.lowercased()
        guard !lower.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        // Benign informational warning when intent is already foregrounded.
        if lower.contains("warning: activity not started, intent has been delivered") && !lower.contains("error:") && !lower.contains("exception") {
            return false
        }
        let markers = [
            "error:",
            "securityexception",
            "exception",
            "does not exist",
            "unable to resolve",
            "error type",
            "failure ["
        ]
        return markers.contains { lower.contains($0) }
    }

    nonisolated public static func shouldFallbackFromDesktopMode(
        desktopModeActive: Bool,
        hasTargetPackage: Bool,
        launchErrorObserved: Bool,
        taskVisibleOnVirtualDisplay: Bool
    ) -> Bool {
        guard desktopModeActive, hasTargetPackage else { return false }
        return launchErrorObserved || !taskVisibleOnVirtualDisplay
    }

    private func launchInitialAppIfNeeded() {
        guard !hasStartedInitialApp else { return }
        hasStartedInitialApp = true
        let pkg = currentPackageName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkg.isEmpty else { return }
        let shouldForceStop = forceNoStopOnNextLaunch ? false : payload.forceStopBeforeStart
        forceNoStopOnNextLaunch = false
        launchAppOnVirtualDisplay(
            packageName: pkg,
            userId: currentUserId,
            launcherActivity: currentLauncherActivity,
            forceStop: shouldForceStop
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
        appLaunchVerifyWorkItem?.cancel()
        appLaunchVerifyWorkItem = nil
        desktopModeFallbackAttemptedForPkg = nil

        if userId == 0 {
            sendStartApp(packageName: packageName, forceStop: forceStop)
            if activeSessionDesktopMode {
                scheduleDesktopModeLaunchVerification(
                    packageName: packageName,
                    userId: 0,
                    launcherActivity: launcherActivity,
                    generation: runtimeState.currentGeneration()
                )
            }
            return
        }

        // Cloned / multi-user app (e.g. user 999 dual WeChat or user 10 work profile):
        // scrcpy's built-in START_APP targets user 0 only, so launch directly onto this
        // window's exact virtualDisplayId via `am start --user <uid> --display <vdId>`.
        if let vdId = virtualDisplayId, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(vdId) {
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

    private func handleDetectedAppLaunchFailure(reason: String, generation: UInt64) {
        let pkg = currentPackageName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkg.isEmpty else { return }

        if activeSessionDesktopMode && !desktopModeFallbackTriggered {
            fallbackOutOfDesktopModeAndRestart(packageName: pkg, reason: reason)
            return
        }

        // Non-desktop-mode fallback: attempt direct `am start --display <vdId>` once per package.
        guard desktopModeFallbackAttemptedForPkg != pkg else { return }
        desktopModeFallbackAttemptedForPkg = pkg
        if let vdId = virtualDisplayId, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(vdId) {
            launchClonedAppViaAM(
                packageName: pkg,
                userId: currentUserId,
                launcherActivity: currentLauncherActivity,
                displayId: vdId,
                forceStop: false
            )
        } else {
            let serial = resolvedSerial
            let listenPort = Int(ADBClient.shared().listenPort)
            let userId = currentUserId
            let activity = currentLauncherActivity
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let resolvedVD = Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort),
                      VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(resolvedVD) else {
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    self.virtualDisplayId = resolvedVD
                    self.launchClonedAppViaAM(
                        packageName: pkg,
                        userId: userId,
                        launcherActivity: activity,
                        displayId: resolvedVD,
                        forceStop: false
                    )
                }
            }
        }
    }

    private func scheduleDesktopModeLaunchVerification(
        packageName: String,
        userId: Int,
        launcherActivity: String?,
        generation: UInt64
    ) {
        let serial = resolvedSerial
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, listenPort > 0 else { return }

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isGenerationActive(generation), self.activeSessionDesktopMode else { return }
            let knownVD = self.virtualDisplayId
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let vdId: String?
                if let knownVD, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(knownVD) {
                    vdId = knownVD
                } else {
                    vdId = Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort)
                }
                guard let vdId, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(vdId) else {
                    return
                }
                let dump = Self.runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys activity activities 2>/dev/null", timeoutSeconds: 5.0)
                let taskOnVD = VirtualDisplayShellControlBuilder.parseTaskID(forPackage: packageName, displayId: vdId, fromActivitiesDump: dump) != nil
                if taskOnVD {
                    return
                }

                // Step 1: retry via explicit shell `am start --user <uid> --display <vdId>` (no force-stop)
                let amCmd = Self.buildClonedAppLaunchShellCommand(
                    packageName: packageName,
                    userId: userId,
                    launcherActivity: launcherActivity,
                    displayId: vdId,
                    forceStop: false
                )
                let amOut = amCmd.isEmpty ? "Error: invalid displayId" : Self.runShellOutput(serial: serial, listenPort: listenPort, command: amCmd, timeoutSeconds: 6.0)
                let amFailed = Self.shellOutputIndicatesAMStartFailure(amOut)
                if !amFailed {
                    usleep(900_000)
                    let dump2 = Self.runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys activity activities 2>/dev/null", timeoutSeconds: 5.0)
                    if VirtualDisplayShellControlBuilder.parseTaskID(forPackage: packageName, displayId: vdId, fromActivitiesDump: dump2) != nil {
                        return
                    }
                }

                // Step 2: Android 17 / OEM ROM blocked or ignored app launch in desktop mode -> auto fallback.
                Task { @MainActor [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    if Self.shouldFallbackFromDesktopMode(
                        desktopModeActive: self.activeSessionDesktopMode,
                        hasTargetPackage: !packageName.isEmpty,
                        launchErrorObserved: amFailed,
                        taskVisibleOnVirtualDisplay: false
                    ) && !self.desktopModeFallbackTriggered {
                        self.fallbackOutOfDesktopModeAndRestart(
                            packageName: packageName,
                            reason: amOut.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                }
            }
        }
        appLaunchVerifyWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: item)
    }

    private func fallbackOutOfDesktopModeAndRestart(packageName: String, reason: String) {
        guard !desktopModeFallbackTriggered else { return }
        desktopModeFallbackTriggered = true
        forceDisableDesktopModeForSession = true
        appLaunchVerifyWorkItem?.cancel()
        appLaunchVerifyWorkItem = nil
        NSLog("[NativeVirtualAppSession] Desktop mode blocked launching %@ (%@); falling back to vd_desktop_mode=false", packageName, reason)
        let viewport = lastViewportPoints
        let scale = lastViewportScale
        RemoteScreenshotController.showToast(
            message: NSLocalizedString("Desktop Mode blocked launching this app; switching to compatible mode...", comment: "Desktop mode fallback toast"),
            systemImage: "arrow.triangle.2.circlepath",
            tint: .systemOrange,
            in: nil
        )
        stop(silent: true, skipCachedProcessKill: true)
        forceNoStopOnNextLaunch = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.start(initialViewportSizePoints: viewport, scale: scale)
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
        let cmd = Self.buildClonedAppLaunchShellCommand(
            packageName: packageName,
            userId: userId,
            launcherActivity: launcherActivity,
            displayId: displayId,
            forceStop: forceStop
        )
        guard !cmd.isEmpty else { return }
        let gen = runtimeState.currentGeneration()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let out = Self.runShellOutput(serial: serial, listenPort: listenPort, command: cmd, timeoutSeconds: 8.0)
            if Self.shellOutputIndicatesAMStartFailure(out) {
                NSLog("[NativeVirtualAppSession] am start failed for %@ (u%d, d%@): %@", packageName, userId, displayId, out)
                Task { @MainActor [weak self] in
                    guard let self, self.isGenerationActive(gen) else { return }
                    if self.activeSessionDesktopMode && !self.desktopModeFallbackTriggered {
                        self.fallbackOutOfDesktopModeAndRestart(packageName: packageName, reason: out)
                    }
                }
            }
        }
    }

    nonisolated public static func buildClonedAppLaunchShellCommand(
        packageName: String,
        userId: Int,
        launcherActivity: String?,
        displayId: String,
        forceStop: Bool
    ) -> String {
        guard VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(displayId) else {
            return ""
        }
        let safeDisplay = displayId.filter(\.isNumber)
        let safePkg = packageName.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        guard !safePkg.isEmpty else { return "" }
        var parts: [String] = []
        if forceStop {
            parts.append("am force-stop --user \(userId) \(safePkg) 2>/dev/null || true")
        }
        if let act = launcherActivity, !act.isEmpty {
            let component = act.contains("/") ? act : "\(safePkg)/\(act)"
            let quotedComponent = shellSingleQuote(component)
            parts.append("am start --user \(userId) --display \(safeDisplay) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n \(quotedComponent) 2>&1")
        } else {
            parts.append("COMP=$(cmd package resolve-activity --brief --user \(userId) \(safePkg) 2>/dev/null | tail -n 1); if [ -n \"$COMP\" ] && [ \"$COMP\" != \"No activity found\" ]; then am start --user \(userId) --display \(safeDisplay) -n \"$COMP\" 2>&1; else am start --user \(userId) --display \(safeDisplay) -p \(safePkg) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>&1; fi")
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

    // MARK: - Live Virtual Display DPI Control (Safe Hot Update + Frame Watchdog + Clean Rebuild)

    /// Re-syncs decoder and encoder immediately to clear stalled/black frames without restarting the window.
    public func forceRefreshVideoFrame() {
        runtimeState.currentActiveDecoder()?.invalidate()
        onRequestLayerFlush?()
        resetVideo()
    }

    /// Applies a new virtual display DPI (`nil` restores Auto tablet/phone density).
    /// Serializes requests so rapid drags never bombard Android with overlapping `wm density` calls,
    /// triggers `invalidate() + resetVideo()` after hot updates, and runs a frame watchdog that
    /// auto-recovers stalled/black screens via task relaunch or clean native `new_display=WxH/DPI` rebuild.
    public func applyDPI(
        _ targetDPI: Int?,
        scope: VirtualAppDPISaveScope,
        inWindow window: UIWindow?,
        silentToast: Bool = false,
        preferRebuild: Bool = false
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
        lastDPIOverlayWindow = window

        guard state.isStreaming else {
            activeDPI = resolvedDPI
            return
        }

        if isDPIOperationInFlight {
            pendingDPITarget = (targetDPI, scope, silentToast, preferRebuild)
            return
        }

        if preferRebuild || supportsHotDPI == false {
            rebuildForDPI(resolvedDPI: resolvedDPI, inWindow: window, silentToast: silentToast)
            return
        }

        let serial = resolvedSerial
        let existingVDId = virtualDisplayId
        let listenPort = Int(ADBClient.shared().listenPort)
        guard !serial.isEmpty, listenPort > 0 else {
            rebuildForDPI(resolvedDPI: resolvedDPI, inWindow: window, silentToast: silentToast)
            return
        }

        isDPIOperationInFlight = true
        isApplyingDPI = true
        dpiWatchdogWorkItem?.cancel()
        dpiWatchdogWorkItem = nil
        if !silentToast {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }

        let activeGen = runtimeState.currentGeneration()
        let framesBeforeChange = runtimeState.currentDecodedFrameCount()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let vdId = existingVDId ?? Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort)
            var hotSucceeded = false
            if let vdId, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(vdId) {
                let cmd = VirtualDisplayShellControlBuilder.buildSetDensityCommand(dpi: resolvedDPI, displayId: vdId)
                let output = Self.runShellOutput(serial: serial, listenPort: listenPort, command: cmd, timeoutSeconds: 4.0)
                hotSucceeded = VirtualDisplayShellControlBuilder.didDensityCommandSucceed(output: output, expectedDPI: resolvedDPI)
            }

            DispatchQueue.main.async {
                guard let self, self.isGenerationActive(activeGen) else { return }
                self.isDPIOperationInFlight = false
                self.activeDPI = resolvedDPI

                // Drain latest queued target before running watchdog if user picked a newer DPI meanwhile
                if let next = self.pendingDPITarget {
                    self.pendingDPITarget = nil
                    self.isApplyingDPI = false
                    self.applyDPI(next.dpi, scope: next.scope, inWindow: self.lastDPIOverlayWindow, silentToast: next.silentToast, preferRebuild: next.preferRebuild)
                    return
                }

                if hotSucceeded {
                    // Kick SurfaceEncoder & VideoToolbox cleanly after Android finishes display density reconfig.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                        guard let self, self.isGenerationActive(activeGen), self.state.isStreaming else { return }
                        self.forceRefreshVideoFrame()
                    }
                    self.scheduleHotDPIFrameWatchdog(
                        generation: activeGen,
                        resolvedDPI: resolvedDPI,
                        vdId: vdId,
                        framesBefore: framesBeforeChange,
                        inWindow: window,
                        silentToast: silentToast
                    )
                } else {
                    self.isApplyingDPI = false
                    self.supportsHotDPI = false
                    self.rebuildForDPI(resolvedDPI: resolvedDPI, inWindow: window, silentToast: silentToast)
                }
            }
        }
    }

    private func scheduleHotDPIFrameWatchdog(
        generation: UInt64,
        resolvedDPI: Int,
        vdId: String?,
        framesBefore: UInt64,
        inWindow window: UIWindow?,
        silentToast: Bool
    ) {
        dpiWatchdogWorkItem?.cancel()
        let stage1 = DispatchWorkItem { [weak self] in
            guard let self, self.isGenerationActive(generation), self.state.isStreaming else { return }
            let framesNow = self.runtimeState.currentDecodedFrameCount()
            if !VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: framesBefore, framesAfter: framesNow) {
                self.isApplyingDPI = false
                self.supportsHotDPI = true
                if !silentToast {
                    RemoteScreenshotController.showToast(
                        message: String(format: NSLocalizedString("Virtual display DPI updated to %d", comment: "Hot DPI updated toast"), resolvedDPI),
                        systemImage: "textformat.size",
                        tint: .systemGreen,
                        in: window
                    )
                }
                return
            }

            // Stage 1 self-heal: ensure the app task survived density change and request a fresh IDR keyframe.
            let serial = self.resolvedSerial
            let pkg = self.currentPackageName
            let uid = self.currentUserId
            let act = self.currentLauncherActivity
            let listenPort = Int(ADBClient.shared().listenPort)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                if !serial.isEmpty, listenPort > 0, let vdId, VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(vdId), !pkg.isEmpty {
                    let dump = Self.runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys activity activities 2>/dev/null", timeoutSeconds: 3.0)
                    if VirtualDisplayShellControlBuilder.parseTaskID(forPackage: pkg, displayId: vdId, fromActivitiesDump: dump) == nil {
                        let relaunch = Self.buildClonedAppLaunchShellCommand(
                            packageName: pkg,
                            userId: uid,
                            launcherActivity: act,
                            displayId: vdId,
                            forceStop: false
                        )
                        _ = Self.runShellOutput(serial: serial, listenPort: listenPort, command: relaunch, timeoutSeconds: 4.0)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isGenerationActive(generation), self.state.isStreaming else { return }
                    self.forceRefreshVideoFrame()

                    // Stage 2: if frames STILL stall after task relaunch + IDR reset, mark hot DPI unsupported
                    // and fall back to a clean native `new_display=WxH/DPI` rebuild.
                    let stage2 = DispatchWorkItem { [weak self] in
                        guard let self, self.isGenerationActive(generation), self.state.isStreaming else { return }
                        let framesAfterHeal = self.runtimeState.currentDecodedFrameCount()
                        self.isApplyingDPI = false
                        if VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: framesBefore, framesAfter: framesAfterHeal) {
                            self.supportsHotDPI = false
                            self.rebuildForDPI(resolvedDPI: resolvedDPI, inWindow: window, silentToast: false)
                        } else {
                            self.supportsHotDPI = true
                        }
                    }
                    self.dpiWatchdogWorkItem = stage2
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: stage2)
                }
            }
        }
        dpiWatchdogWorkItem = stage1
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: stage1)
    }

    private func rebuildForDPI(resolvedDPI: Int, inWindow window: UIWindow?, silentToast: Bool) {
        let viewport = lastViewportPoints
        let scale = lastViewportScale
        activeDPI = resolvedDPI
        isApplyingDPI = false
        if !silentToast {
            RemoteScreenshotController.showToast(
                message: String(
                    format: NSLocalizedString("Reapplying virtual display at %d DPI...", comment: "Rebuild DPI fallback toast"),
                    resolvedDPI
                ),
                systemImage: "arrow.triangle.2.circlepath",
                tint: .systemCyan,
                in: window
            )
        }
        stop(silent: true, skipCachedProcessKill: true)
        forceNoStopOnNextLaunch = true
        // Wait briefly so the previous scrcpy-server exits cleanly and frees the hardware encoder slot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.start(initialViewportSizePoints: viewport, scale: scale)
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

    // MARK: - Hand-Back / Send to Phone Display 0 (OpenDeX Pattern)

    /// Moves the running Android app task from this virtual display back to Display 0:
    /// 1. Reads Display 0's effective physical density and performs Reverse Stealth DPI if customized.
    /// 2. Finds `taskId` strictly scoped to `virtualDisplayId` and runs `am display move-stack <taskId> 0`.
    /// 3. Falls back to quoted explicit-component `am start --display 0 -f 0x10020000 --activity-reorder-to-front`.
    public func handBackToPhoneMainDisplay(
        inWindow window: UIWindow?,
        onComplete: @escaping () -> Void
    ) {
        let serial = resolvedSerial
        let pkg = currentPackageName
        let uid = currentUserId
        let appTitle = currentAppLabel
        let component = currentLauncherActivity
        let existingVDId = virtualDisplayId
        let hadCustomDPI = (explicitOverrideDPI != nil)
        let listenPort = Int(ADBClient.shared().listenPort)

        guard !serial.isEmpty, !pkg.isEmpty, listenPort > 0 else {
            RemoteScreenshotController.showToast(
                message: String(
                    format: NSLocalizedString("Unable to move %@ to phone display", comment: "Hand-back failed toast"),
                    appTitle
                ),
                systemImage: "exclamationmark.triangle.fill",
                tint: .systemOrange,
                in: window
            )
            return
        }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        DispatchQueue.global(qos: .userInitiated).async {
            let vdId = existingVDId ?? Self.resolveVirtualDisplayIdViaSocket(serial: serial, listenPort: listenPort)

            // Step 1: Reverse Stealth DPI on the virtual display before teleporting back to Display 0.
            if hadCustomDPI, let vdId, !vdId.isEmpty {
                let densityRaw = Self.runShellOutput(serial: serial, listenPort: listenPort, command: "wm density 2>&1", timeoutSeconds: 3.0)
                if let phoneDPI = VirtualDisplayShellControlBuilder.parsePhysicalDensity(fromWmDensityOutput: densityRaw) {
                    let restoreCmd = VirtualDisplayShellControlBuilder.buildSetDensityCommand(dpi: phoneDPI, displayId: vdId)
                    _ = Self.runShellOutput(serial: serial, listenPort: listenPort, command: restoreCmd, timeoutSeconds: 3.0)
                }
            }

            // Step 2: Strictly locate the task on this window's virtual display and move-stack to 0.
            var moved = false
            if let vdId, !vdId.isEmpty {
                let dump = Self.runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys activity activities 2>/dev/null", timeoutSeconds: 4.0)
                if let taskId = VirtualDisplayShellControlBuilder.parseTaskID(forPackage: pkg, displayId: vdId, fromActivitiesDump: dump) {
                    let moveCmd = VirtualDisplayShellControlBuilder.buildMoveTaskToDisplayCommand(taskId: taskId, displayId: "0")
                    let moveOut = Self.runShellOutput(serial: serial, listenPort: listenPort, command: moveCmd, timeoutSeconds: 4.0)
                    let lower = moveOut.lowercased()
                    if (!lower.contains("error") && !lower.contains("exception") && !lower.contains("unknown") && !lower.contains("not found"))
                        || lower.contains("current taskdisplayarea")
                        || lower.contains("to its current") {
                        moved = true
                    }
                }
            }

            // Step 3: Fallback explicit-component `am start --display 0` (single-quoted for `$InnerClass`).
            if !moved {
                let startCmd = VirtualDisplayShellControlBuilder.buildHandBackStartCommand(
                    packageName: pkg,
                    userId: uid,
                    component: component
                )
                let startOut = Self.runShellOutput(serial: serial, listenPort: listenPort, command: startCmd, timeoutSeconds: 4.0)
                let lower = startOut.lowercased()
                moved = !lower.contains("error:") && !lower.contains("exception") && !lower.contains("does not exist")
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if moved {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    RemoteScreenshotController.showToast(
                        message: String(
                            format: NSLocalizedString("Sent %@ to phone display", comment: "Hand-back success toast"),
                            appTitle
                        ),
                        systemImage: "iphone.and.arrow.forward",
                        tint: .systemGreen,
                        in: window
                    )
                    self.stop(silent: false, skipCachedProcessKill: true)
                    onComplete()
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    RemoteScreenshotController.showToast(
                        message: String(
                            format: NSLocalizedString("Unable to move %@ to phone display", comment: "Hand-back failed toast"),
                            appTitle
                        ),
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        in: window
                    )
                }
            }
        }
    }

    // MARK: - Two-Phase Auto-Healing Reconnection Manager (Android-Dex Inspired)

    public func handleSceneBecameActive() {
        isWindowBackgrounded = false
        NativeVirtualAppWindowTracker.shared.updateWindow(
            windowInstanceID: id,
            isBackgrounded: false
        )
        if state.isStreaming {
            startTransportRTTProbe(generation: runtimeState.currentGeneration())
            // Re-sync cleanly after backgrounding (decoder may have been suspended to prevent -12903).
            runtimeState.currentActiveDecoder()?.invalidate()
            resetVideo()
        } else if hasEverStreamed && !reconnectionPhase.isRecovering && state.isDisconnectedOrFailed {
            triggerAutoReconnect(reason: NSLocalizedString("Resuming session after background...", comment: "Resume auto-reconnect reason"))
        }
    }

    /// Lightweight non-blocking TCP SYN/SYN-ACK RTT probe to measure live transport latency
    /// without touching ADBClient's global lock or disturbing the active video/control sockets.
    private func startTransportRTTProbe(generation: UInt64) {
        stopTransportRTTProbe()
        let serial = resolvedSerial
        guard let colonIdx = serial.lastIndex(of: ":"),
              let port = Int(serial[serial.index(after: colonIdx)...]),
              port > 0, port <= 65535 else {
            return
        }
        let host = String(serial[..<colonIdx])
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.5, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.isGenerationActive(generation) else { return }
            if let rtt = Self.measureTCPConnectRTTMs(host: host, port: port, timeoutMs: 1200) {
                Task { @MainActor [weak self] in
                    guard let self, self.isGenerationActive(generation) else { return }
                    self.currentTransportRTTMs = rtt
                }
            }
        }
        rttProbeTimer = timer
        timer.resume()
    }

    private func stopTransportRTTProbe() {
        rttProbeTimer?.cancel()
        rttProbeTimer = nil
    }

    nonisolated public static func measureTCPConnectRTTMs(host: String, port: Int, timeoutMs: Int32) -> Double? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let addrInfo = res else {
            return nil
        }
        defer { freeaddrinfo(res) }

        let fd = Darwin.socket(addrInfo.pointee.ai_family, addrInfo.pointee.ai_socktype, addrInfo.pointee.ai_protocol)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let start = CFAbsoluteTimeGetCurrent()
        let rc = Darwin.connect(fd, addrInfo.pointee.ai_addr, addrInfo.pointee.ai_addrlen)
        if rc == 0 {
            return max(0.1, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        }
        guard errno == EINPROGRESS else { return nil }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRC = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRC > 0 else { return nil }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else { return nil }
        return max(0.1, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
    }

    private func handleUnexpectedStreamLoss(reason: String) {
        audioPlayer.stop()
        if isWindowBackgrounded {
            state = .disconnected(reason)
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: id,
                state: .disconnected(reason),
                isAudioActive: false,
                isBackgrounded: true
            )
            return
        }
        if hasEverStreamed {
            triggerAutoReconnect(reason: reason)
        } else {
            state = .disconnected(reason)
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: id,
                state: .disconnected(reason),
                isAudioActive: false
            )
        }
    }

    private func triggerAutoReconnect(reason: String) {
        guard !isWindowBackgrounded else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        let nextAttempt = reconnectAttemptCount + 1
        let maxTotalAttempts = 1 + maxPhase2Attempts // Phase 1 (1 try) + Phase 2 (2 tries)
        guard nextAttempt <= maxTotalAttempts else {
            reconnectionPhase = .failed(reason)
            state = .disconnected(reason)
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: id,
                state: .disconnected(reason)
            )
            return
        }

        reconnectAttemptCount = nextAttempt
        let isPhase1 = (nextAttempt == 1)
        if isPhase1 {
            reconnectionPhase = .phase1QuickReconnect(attempt: 1)
        } else {
            reconnectionPhase = .phase2FullRestart(attempt: nextAttempt - 1, maxAttempts: maxPhase2Attempts)
        }
        let connectingState: NativeVirtualAppSessionState = .connecting(reconnectionPhase.localizedHeadline)
        state = connectingState
        NativeVirtualAppWindowTracker.shared.updateWindow(
            windowInstanceID: id,
            state: connectingState
        )

        let targetSerial = resolvedSerial
        let delaySeconds: TimeInterval = isPhase1 ? 0.65 : 1.6
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.checkStopped(), !self.isWindowBackgrounded else { return }
            let capturedGen = self.runtimeState.advanceGeneration(stopped: false)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, self.isGenerationActive(capturedGen) else { return }
                let adb = ADBClient.shared()
                if !adb.isLocalADBDaemonAlive() {
                    _ = adb.recoverLocalADBDaemonIfNeeded()
                }
                guard self.isGenerationActive(capturedGen) else { return }
                if !targetSerial.isEmpty {
                    let listenPort = Int(adb.listenPort)
                    var reachable = false
                    if listenPort > 0,
                       let probe = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 1.5) {
                        defer { probe.close() }
                        reachable = (try? probe.switchTransport(serial: targetSerial)) != nil
                    }
                    if !reachable && self.isGenerationActive(capturedGen) {
                        var rc: Int32 = -1
                        _ = adb.executeADBCommand(["connect", targetSerial], returnCode: &rc)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isGenerationActive(capturedGen), !self.isWindowBackgrounded else { return }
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

    nonisolated private static func runShellOutput(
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
            let prefs = MultiWindowPreferencesStore.shared
            let rememberedDPI = self.explicitOverrideDPI
                ?? prefs.resolvedPreferredDPI(forPackage: self.currentPackageName, userId: self.currentUserId)
            let spec = VirtualDisplayResolutionCalculator.calculateSpec(
                forWindowSize: sizePoints,
                scale: self.lastViewportScale,
                dpiMode: (rememberedDPI != nil) ? .custom : .autoTablet,
                customDPI: rememberedDPI,
                maxLongEdge: prefs.virtualDisplayResolutionCap.maxLongEdge,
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

    nonisolated private func updateConnectingMessage(_ message: String, generation: UInt64) {
        Task { @MainActor [weak self] in
            guard let self, self.isGenerationActive(generation) else { return }
            let nextState: NativeVirtualAppSessionState = .connecting(message)
            self.state = nextState
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: self.id,
                state: nextState
            )
        }
    }

    nonisolated private func failSession(_ message: String, generation: UInt64) {
        Task { @MainActor [weak self] in
            guard let self, self.isGenerationActive(generation) else { return }
            let ctrl = self.controlSocket
            let vid = self.videoSocket
            let sh = self.shellSocket
            self.controlSocket = nil
            self.videoSocket = nil
            self.shellSocket = nil
            let scidToRelease = self.scid
            let serialToKill = self.resolvedSerial
            self.scid = 0
            self.audioPlayer.stop()
            DispatchQueue.global(qos: .utility).async {
                ctrl?.close()
                vid?.close()
                sh?.close()
            }
            if scidToRelease != 0 {
                let scidHex = String(format: "%08x", scidToRelease & 0x7FFF_FFFF)
                NativeVirtualAppResourceAllocator.shared.releaseSCID(scidToRelease)
                if !serialToKill.isEmpty {
                    Self.killRemoteServer(serial: serialToKill, scidHex: scidHex)
                }
            }
            let failedState: NativeVirtualAppSessionState = .failed(message)
            self.state = failedState
            NativeVirtualAppWindowTracker.shared.updateWindow(
                windowInstanceID: self.id,
                state: failedState,
                isAudioActive: false
            )
        }
    }

    nonisolated private func recordServerLogLine(_ line: String) {
        runtimeState.appendLogLine(line)
    }

    nonisolated private func recentServerErrorSummary() -> String {
        runtimeState.recentErrorSummary()
    }

    nonisolated private static func runShellCheck(serial: String, listenPort: Int, command: String) -> Bool {
        let text = runShellOutput(serial: serial, listenPort: listenPort, command: command, timeoutSeconds: 8.0)
        return text.contains("SCRCPY_SHOT_OK") || !command.contains("SCRCPY_SHOT_OK")
    }

    nonisolated private static func resolveVirtualDisplayIdViaSocket(serial: String, listenPort: Int) -> String? {
        let sf = runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys SurfaceFlinger --display-id 2>/dev/null", timeoutSeconds: 4.0)
        if let parsed = AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: sf,
            dumpsysDisplayOutput: ""
        ) {
            return parsed
        }
        let dispDump = runShellOutput(serial: serial, listenPort: listenPort, command: "dumpsys display 2>/dev/null", timeoutSeconds: 4.0)
        return AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: sf,
            dumpsysDisplayOutput: dispDump
        )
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
