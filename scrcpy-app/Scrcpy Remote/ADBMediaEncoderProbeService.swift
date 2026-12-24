//
//  ADBMediaEncoderProbeService.swift
//  Scrcpy Remote
//
//  Unified, lock-aware ADB media encoder probe service.
//  Guarantees host normalization (`adb://` / `vnc://` stripping, IPv6 bracketing),
//  live session / Tailscale / mDNS latest-endpoint resolution, explicit ADB connection
//  establishment before `dumpsys media.player`, and lock-free POSIX socket querying.
//

import Foundation

public struct ADBMediaEncoderProbeContext {
    public let sessionId: UUID
    public let sessionName: String
    public let rawHost: String
    public let port: Int
    public let useTailscale: Bool
    public let canonicalDeviceKey: String?
    public let discoveryServiceName: String?

    public init(
        sessionId: UUID,
        sessionName: String,
        rawHost: String,
        port: Int,
        useTailscale: Bool,
        canonicalDeviceKey: String?,
        discoveryServiceName: String?
    ) {
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.rawHost = rawHost
        self.port = port
        self.useTailscale = useTailscale
        self.canonicalDeviceKey = canonicalDeviceKey
        self.discoveryServiceName = discoveryServiceName
    }
}

public struct ADBMediaEncoderProbeResult {
    public let encoders: [ADBMediaEncoder]
    public let resolvedSerial: String
    public let usedLiveSession: Bool
    public let rawOutputEmpty: Bool
}

public enum ADBMediaEncoderProbeError: LocalizedError {
    case invalidEndpoint
    case adbNotReady
    case tailscaleTunnelFailed
    case unauthorized(serial: String, diagnostic: String)
    case offline(serial: String, diagnostic: String)
    case connectionFailed(serial: String, message: String, diagnostic: String)
    case timedOut(serial: String)
    case queryFailed(serial: String, message: String, diagnostic: String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return NSLocalizedString("Invalid host or port (1-65535).", comment: "Invalid endpoint")
        case .adbNotReady:
            return NSLocalizedString("ADB service is not ready yet. Please try again in a moment.", comment: "ADB not ready")
        case .tailscaleTunnelFailed:
            return NSLocalizedString("Failed to establish Tailscale tunnel before querying encoders.", comment: "Tailscale tunnel failed")
        case .unauthorized:
            return NSLocalizedString("Device authorization required. Please allow USB debugging on the device.", comment: "Unauthorized")
        case .offline:
            return NSLocalizedString("Device is offline. Please reconnect Wireless Debugging and try again.", comment: "Offline")
        case .connectionFailed(_, let message, _):
            return message
        case .timedOut:
            return NSLocalizedString("Connection timed out. Please verify both devices are on the same network.", comment: "Timed out")
        case .queryFailed(_, let message, _):
            return message
        }
    }

    public var diagnosticOutput: String? {
        switch self {
        case .unauthorized(_, let d),
             .offline(_, let d),
             .connectionFailed(_, _, let d),
             .queryFailed(_, _, let d):
            let trimmed = d.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }
}

public final class ADBMediaEncoderProbeService {
    public static let shared = ADBMediaEncoderProbeService()

    private let workQueue = DispatchQueue(label: "com.scrcpy.remote.encoder.probe", qos: .userInitiated)
    private let cacheLock = NSLock()
    private var cache: [String: (timestamp: Date, result: ADBMediaEncoderProbeResult)] = [:]
    private let cacheTTL: TimeInterval = 60.0

    private init() {}

    // MARK: - Pure Helpers (Unit-Testable)

    public static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = host.lowercased()
        if lower.hasPrefix("adb://") || lower.hasPrefix("vnc://") {
            host = String(host.dropFirst(6))
        }
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slashIdx = host.firstIndex(of: "/") {
            host = String(host[..<slashIdx])
        }
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        return host
    }

    public static func parseValidPort(_ rawPort: String) -> Int? {
        let trimmed = rawPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(trimmed), port >= 1 && port <= 65535 else {
            return nil
        }
        return port
    }

    public static func formatSerial(host: String, port: Int) -> String {
        let cleanHost = normalizeHost(host)
        if cleanHost.contains(":") {
            return "[\(cleanHost)]:\(port)"
        }
        return "\(cleanHost):\(port)"
    }

    public static func connectOutputIndicatesFailure(_ output: String) -> Bool {
        let lower = output.lowercased()
        let markers = [
            "failed to connect",
            "cannot connect",
            "unable to connect",
            "connection refused",
            "cannot resolve",
            "no route to host",
            "timed out",
            "network is unreachable",
            "failed to authenticate",
            "unauthorized",
            "offline",
            "bad port"
        ]
        return markers.contains { lower.contains($0) }
    }

    private static func friendlyConnectError(from output: String) -> String {
        let lower = output.lowercased()
        if lower.contains("unauthorized") || lower.contains("failed to authenticate") {
            return NSLocalizedString("Device authorization required. Please allow USB debugging on the device.", comment: "Unauthorized")
        }
        if lower.contains("connection refused") {
            return NSLocalizedString("Connection refused. Please verify Wireless Debugging is enabled and the host/port are correct.", comment: "Connection refused")
        }
        if lower.contains("cannot resolve") {
            return NSLocalizedString("Cannot resolve host address. Please check the hostname or IP.", comment: "Cannot resolve")
        }
        if lower.contains("timed out") || lower.contains("no route to host") || lower.contains("network is unreachable") {
            return NSLocalizedString("Connection timed out. Please verify both devices are on the same network.", comment: "Timed out")
        }
        if lower.contains("offline") {
            return NSLocalizedString("Device is offline. Please reconnect Wireless Debugging and try again.", comment: "Offline")
        }
        return NSLocalizedString("Unable to establish ADB connection before querying encoders.", comment: "Connect failed")
    }

    private static func cacheKey(for context: ADBMediaEncoderProbeContext) -> String {
        if let canonical = context.canonicalDeviceKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !canonical.isEmpty {
            return "canonical:\(canonical.lowercased())"
        }
        return "endpoint:\(formatSerial(host: context.rawHost, port: context.port).lowercased())"
    }

    // MARK: - Probe Entry Point

    public func probeEncoders(
        context: ADBMediaEncoderProbeContext,
        forceRefresh: Bool = false,
        onTargetResolved: ((String) -> Void)? = nil,
        completion: @escaping (Result<ADBMediaEncoderProbeResult, ADBMediaEncoderProbeError>) -> Void
    ) {
        let cleanHost = Self.normalizeHost(context.rawHost)
        guard !cleanHost.isEmpty, context.port >= 1, context.port <= 65535 else {
            DispatchQueue.main.async { completion(.failure(.invalidEndpoint)) }
            return
        }

        let key = Self.cacheKey(for: context)
        if !forceRefresh {
            cacheLock.lock()
            let cached = cache[key]
            cacheLock.unlock()
            if let cached, Date().timeIntervalSince(cached.timestamp) < cacheTTL {
                DispatchQueue.main.async {
                    onTargetResolved?(cached.result.resolvedSerial)
                    completion(.success(cached.result))
                }
                return
            }
        }

        Task {
            let candidates = await self.resolveCandidateSerials(context: context, cleanHost: cleanHost)
            guard let primary = candidates.first else {
                await MainActor.run {
                    completion(.failure(context.useTailscale ? .tailscaleTunnelFailed : .invalidEndpoint))
                }
                return
            }
            await MainActor.run { onTargetResolved?(primary.serial) }

            self.workQueue.async {
                let outcome = self.executeProbeAcrossCandidates(candidates)
                if case .success(let result) = outcome {
                    self.cacheLock.lock()
                    self.cache[key] = (Date(), result)
                    self.cacheLock.unlock()
                }
                DispatchQueue.main.async {
                    if case .success(let result) = outcome {
                        onTargetResolved?(result.resolvedSerial)
                    }
                    completion(outcome)
                }
            }
        }
    }

    // MARK: - Endpoint Resolution

    private struct SerialCandidate {
        let serial: String
        let connectFirst: Bool
        let isLiveSession: Bool
    }

    @MainActor
    private func resolveCandidateSerials(
        context: ADBMediaEncoderProbeContext,
        cleanHost: String
    ) async -> [SerialCandidate] {
        var candidates: [SerialCandidate] = []
        var seen = Set<String>()

        func appendCandidate(_ serial: String, connectFirst: Bool, isLiveSession: Bool) {
            let lower = serial.lowercased()
            guard !lower.isEmpty, !seen.contains(lower) else { return }
            seen.insert(lower)
            candidates.append(SerialCandidate(serial: serial, connectFirst: connectFirst, isLiveSession: isLiveSession))
        }

        // 1. Live active session transport (reuses active TCP / Tailscale tunnel directly)
        let manager = SessionConnectionManager.shared
        if manager.currentSession?.id == context.sessionId,
           manager.currentSession?.deviceType == .adb,
           manager.connectionStatus != ScrcpyStatusDisconnected,
           manager.connectionStatus != ScrcpyStatusConnectingFailed,
           let liveHost = manager.actualHost?.trimmingCharacters(in: .whitespacesAndNewlines), !liveHost.isEmpty,
           let livePortStr = manager.actualPort?.trimmingCharacters(in: .whitespacesAndNewlines),
           let livePort = Int(livePortStr), livePort >= 1, livePort <= 65535 {
            appendCandidate(Self.formatSerial(host: liveHost, port: livePort), connectFirst: false, isLiveSession: true)
            return candidates
        }

        // 2. Tailscale tunnel resolution
        if context.useTailscale {
            let tempSession = ScrcpySessionModel(host: cleanHost, port: String(context.port), sessionName: context.sessionName)
            tempSession.id = context.sessionId
            tempSession.useTailscale = true
            guard let info = await SessionNetworking.shared.getConnectionInfo(for: tempSession),
                  let infoPort = Self.parseValidPort(info.port) else {
                return []
            }
            appendCandidate(Self.formatSerial(host: info.host, port: infoPort), connectFirst: true, isLiveSession: false)
            return candidates
        }

        // 3. Latest mDNS discovered endpoint for this physical device (avoids stale random port)
        let lookupSession = ScrcpySessionModel(host: cleanHost, port: String(context.port), sessionName: context.sessionName)
        lookupSession.id = context.sessionId
        lookupSession.deviceCanonicalKey = context.canonicalDeviceKey
        lookupSession.discoveryServiceName = context.discoveryServiceName
        if let discovered = ADBDiscoveryService.shared.activeDiscoveredEndpoint(for: lookupSession),
           discovered.port >= 1, discovered.port <= 65535 {
            appendCandidate(Self.formatSerial(host: discovered.host, port: discovered.port), connectFirst: true, isLiveSession: false)
        }

        // 4. Configured / entered endpoint fallback
        appendCandidate(Self.formatSerial(host: cleanHost, port: context.port), connectFirst: true, isLiveSession: false)
        return candidates
    }

    // MARK: - ADB Connection & Lock-Free Query

    private func executeProbeAcrossCandidates(_ candidates: [SerialCandidate]) -> Result<ADBMediaEncoderProbeResult, ADBMediaEncoderProbeError> {
        guard ADBClient.shared().ensureADBLaunched() else {
            return .failure(.adbNotReady)
        }
        var lastError: ADBMediaEncoderProbeError = .invalidEndpoint
        for candidate in candidates {
            let result = executeSingleProbe(candidate)
            switch result {
            case .success:
                return result
            case .failure(let err):
                lastError = err
                if case .unauthorized = err {
                    return .failure(err)
                }
            }
        }
        return .failure(lastError)
    }

    private func executeSingleProbe(_ candidate: SerialCandidate) -> Result<ADBMediaEncoderProbeResult, ADBMediaEncoderProbeError> {
        let serial = candidate.serial
        let listenPort = Int(ADBClient.shared().listenPort)

        // Fast lock-free transport probe first (never contends with ADBClient.commandLock)
        var transportOnline = isTransportOnline(serial: serial, listenPort: listenPort)

        if !transportOnline && candidate.connectFirst {
            if case .completed(let devicesOut, let code) = executeADBWithTimeout(["devices", "-l"], timeout: 4.0),
               code == 0 {
                let state = DeviceIdentityResolver.parseADBDeviceState(devicesOut, matchingSerial: serial)
                switch state {
                case .device:
                    transportOnline = isTransportOnline(serial: serial, listenPort: listenPort)
                case .unauthorized:
                    return .failure(.unauthorized(serial: serial, diagnostic: devicesOut))
                case .offline:
                    _ = executeADBWithTimeout(["disconnect", serial], timeout: 3.0)
                default:
                    break
                }
            }

            if !transportOnline {
                switch executeADBWithTimeout(["connect", serial], timeout: 6.5) {
                case .timedOut:
                    return .failure(.timedOut(serial: serial))
                case .completed(let out, let rc):
                    if rc != 0 || Self.connectOutputIndicatesFailure(out) {
                        let lower = out.lowercased()
                        if lower.contains("unauthorized") || lower.contains("failed to authenticate") {
                            return .failure(.unauthorized(serial: serial, diagnostic: out))
                        }
                        if lower.contains("offline") {
                            return .failure(.offline(serial: serial, diagnostic: out))
                        }
                        return .failure(.connectionFailed(
                            serial: serial,
                            message: Self.friendlyConnectError(from: out),
                            diagnostic: out
                        ))
                    }
                }
                transportOnline = isTransportOnline(serial: serial, listenPort: listenPort)
                if !transportOnline {
                    if case .completed(let devicesOut, let code) = executeADBWithTimeout(["devices", "-l"], timeout: 4.0),
                       code == 0 {
                        let state = DeviceIdentityResolver.parseADBDeviceState(devicesOut, matchingSerial: serial)
                        if state == .unauthorized {
                            return .failure(.unauthorized(serial: serial, diagnostic: devicesOut))
                        }
                        if state == .offline {
                            return .failure(.offline(serial: serial, diagnostic: devicesOut))
                        }
                        if state == .device {
                            transportOnline = true
                        }
                    }
                }
            }
        }

        guard transportOnline else {
            return .failure(.connectionFailed(
                serial: serial,
                message: NSLocalizedString("Unable to establish ADB connection before querying encoders.", comment: "Connect failed"),
                diagnostic: "Transport offline for \(serial)"
            ))
        }

        // Query via lock-free POSIX socket directly (no ADBClient.commandLock contention!)
        let dumpOutput: String
        if let socketOut = runDumpsysViaSocket(serial: serial, listenPort: listenPort, timeoutSeconds: 8.0) {
            dumpOutput = socketOut
        } else {
            switch executeADBWithTimeout(["-s", serial, "shell", "dumpsys", "media.player"], timeout: 8.0) {
            case .timedOut:
                return .failure(.timedOut(serial: serial))
            case .completed(let out, let rc):
                if rc != 0 {
                    return .failure(.queryFailed(
                        serial: serial,
                        message: Self.friendlyConnectError(from: out),
                        diagnostic: out
                    ))
                }
                dumpOutput = out
            }
        }

        let trimmed = dumpOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .success(ADBMediaEncoderProbeResult(
                encoders: [],
                resolvedSerial: serial,
                usedLiveSession: candidate.isLiveSession,
                rawOutputEmpty: true
            ))
        }

        let detector = ADBMediaDetector()
        detector.parseMediaCodecs(fromOutput: dumpOutput)
        return .success(ADBMediaEncoderProbeResult(
            encoders: detector.mediaEncoders,
            resolvedSerial: serial,
            usedLiveSession: candidate.isLiveSession,
            rawOutputEmpty: false
        ))
    }

    private func isTransportOnline(serial: String, listenPort: Int) -> Bool {
        guard listenPort > 0,
              let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 1.5) else {
            return false
        }
        defer { sock.close() }
        return (try? sock.switchTransport(serial: serial)) != nil
    }

    private func runDumpsysViaSocket(serial: String, listenPort: Int, timeoutSeconds: Double) -> String? {
        guard listenPort > 0,
              let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:dumpsys media.player")
            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 16_384) {
                collected.append(chunk)
                if collected.count > 4 * 1024 * 1024 { break }
            }
            return String(decoding: collected, as: UTF8.self)
        } catch {
            return nil
        }
    }

    private enum ADBExecOutcome {
        case completed(output: String, returnCode: Int32)
        case timedOut
    }

    private func executeADBWithTimeout(_ args: [String], timeout: TimeInterval) -> ADBExecOutcome {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var output = ""
        var returnCode: Int32 = -1
        var didComplete = false

        ADBClient.shared().executeADBCommandAsync(args) { out, rc in
            lock.lock()
            if !didComplete {
                didComplete = true
                output = out ?? ""
                returnCode = rc
            }
            lock.unlock()
            sem.signal()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            return .timedOut
        }
        lock.lock()
        let finalOut = output
        let finalRC = returnCode
        lock.unlock()
        return .completed(output: finalOut, returnCode: finalRC)
    }
}
