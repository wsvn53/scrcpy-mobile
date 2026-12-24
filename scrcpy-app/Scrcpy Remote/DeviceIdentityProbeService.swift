//
//  DeviceIdentityProbeService.swift
//  Scrcpy Remote
//
//  Lightweight, non-blocking device identity prober for ADB and VNC sessions.
//  Supports both automatic background sync after a session connects and
//  explicit user-triggered probes with structured success/failure feedback.
//

import Foundation

// MARK: - Structured Probe Result & Error Reasons

enum DeviceIdentityProbeFailureReason: Equatable {
    case adbNotReady
    case invalidEndpoint
    case tailscaleNotConfigured
    case tailscaleTunnelFailed
    case unreachable
    case unauthorized
    case offline
    case timedOut
    case noIdentityData
    case vncRequiresActiveConnection
    case alreadyInProgress

    var localizedMessage: String {
        switch self {
        case .adbNotReady:
            return NSLocalizedString("ADB service is not ready yet. Please try again.", comment: "Probe error: ADB not ready")
        case .invalidEndpoint:
            return NSLocalizedString("Please enter a valid host and port first.", comment: "Probe error: invalid host/port")
        case .tailscaleNotConfigured:
            return NSLocalizedString("Tailscale is not configured. Please set Auth Key in Settings.", comment: "Probe error: tailscale not configured")
        case .tailscaleTunnelFailed:
            return NSLocalizedString("Could not establish Tailscale tunnel to this device.", comment: "Probe error: tailscale tunnel failed")
        case .unreachable:
            return NSLocalizedString("Unable to reach device. Check IP, port, and wireless debugging.", comment: "Probe error: unreachable")
        case .unauthorized:
            return NSLocalizedString("Device unauthorized. Please allow USB/wireless debugging on Android.", comment: "Probe error: unauthorized")
        case .offline:
            return NSLocalizedString("Device is offline. Please reconnect wireless debugging.", comment: "Probe error: offline")
        case .timedOut:
            return NSLocalizedString("Device identification timed out. Please verify network connectivity.", comment: "Probe error: timed out")
        case .noIdentityData:
            return NSLocalizedString("Connected, but the device did not report model details.", comment: "Probe error: empty identity")
        case .vncRequiresActiveConnection:
            return NSLocalizedString("VNC device name will be detected automatically after connecting.", comment: "Probe info: VNC requires active connection")
        case .alreadyInProgress:
            return NSLocalizedString("Device identification is already in progress.", comment: "Probe info: already running")
        }
    }
}

enum DeviceIdentityProbeOutcome: Equatable {
    case success(DeviceIdentity)
    case failure(DeviceIdentityProbeFailureReason)
}

// MARK: - Probe Service

final class DeviceIdentityProbeService: @unchecked Sendable {
    static let shared = DeviceIdentityProbeService()

    private let probeQueue = DispatchQueue(label: "com.scrcpy.remote.device-identity-probe", qos: .userInitiated)
    private let stateLock = NSLock()
    private var inFlightSessionIDs: Set<UUID> = []
    private var lastProbeTimestamps: [UUID: Date] = [:]

    /// Minimum interval between automatic background probes for the same session.
    private let autoProbeCooldown: TimeInterval = 20.0
    /// Per-step timeouts tuned for LAN + Tailscale + sleeping Android devices.
    private let connectTimeout: TimeInterval = 6.0
    private let devicesTimeout: TimeInterval = 4.0
    private let fastPropTimeout: TimeInterval = 4.0
    private let deviceNameTimeout: TimeInterval = 3.5

    private init() {}

    /// Automatically probes an already-connected ADB device (e.g. right after Scrcpy/ADB connects).
    /// Non-blocking, deduplicated, and rate-limited.
    func probeConnectedADBDevice(
        sessionId: UUID,
        serial: String,
        force: Bool = false,
        completion: ((DeviceIdentity?) -> Void)? = nil
    ) {
        let trimmedSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSerial.isEmpty else {
            completion?(nil)
            return
        }

        if !beginProbeIfAllowed(sessionId: sessionId, force: force) {
            completion?(nil)
            return
        }

        probeQueue.async { [weak self] in
            guard let self = self else { return }
            defer { self.endProbe(sessionId: sessionId) }

            let outcome = self.runADBProbe(serial: trimmedSerial, connectFirst: false)
            var resolved: DeviceIdentity? = nil
            if case .success(let identity) = outcome, !identity.isEmpty {
                resolved = identity
                SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: identity)
                // Also inform LAN discovery cache so unsaved LAN entries deduplicate by hardware serial
                if let colonIdx = trimmedSerial.lastIndex(of: ":"),
                   let portInt = Int(trimmedSerial[trimmedSerial.index(after: colonIdx)...]) {
                    let hostPart = String(trimmedSerial[..<colonIdx])
                    ADBDiscoveryService.shared.recordDiscoveredIdentity(identity, forHost: hostPart, port: portInt)
                }
            }
            if let completion = completion {
                DispatchQueue.main.async {
                    completion(resolved)
                }
            }
        }
    }

    /// Manually refreshes device identity for a session from the Home card or editor,
    /// returning a structured outcome with user-facing failure reasons when unreachable/unauthorized.
    func refreshIdentityWithOutcome(
        for session: ScrcpySessionModel,
        overrideHost: String? = nil,
        overridePort: String? = nil,
        overrideDeviceType: SessionDeviceType? = nil,
        overrideUseTailscale: Bool? = nil,
        persistToStore: Bool = true,
        completion: @escaping (DeviceIdentityProbeOutcome) -> Void
    ) {
        let sessionId = session.id
        let rawHost = (overrideHost ?? session.host).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = rawHost
            .replacingOccurrences(of: "adb://", with: "")
            .replacingOccurrences(of: "vnc://", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = (overridePort ?? session.port).trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceType = overrideDeviceType ?? session.deviceType
        let useTailscale = overrideUseTailscale ?? session.useTailscale

        guard !cleanHost.isEmpty, !cleanPort.isEmpty else {
            DispatchQueue.main.async { completion(.failure(.invalidEndpoint)) }
            return
        }

        guard beginProbeIfAllowed(sessionId: sessionId, force: true) else {
            DispatchQueue.main.async { completion(.failure(.alreadyInProgress)) }
            return
        }

        if deviceType == .vnc {
            probeQueue.async { [weak self] in
                guard let self = self else { return }
                defer { self.endProbe(sessionId: sessionId) }

                if let inferred = DeviceIdentityResolver.inferFromHost(rawHost, deviceType: .vnc), !inferred.isEmpty {
                    if persistToStore {
                        SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: inferred)
                    }
                    DispatchQueue.main.async {
                        completion(.success(inferred))
                    }
                } else if let existing = session.deviceIdentity, !existing.isEmpty {
                    DispatchQueue.main.async {
                        completion(.success(existing))
                    }
                } else {
                    DispatchQueue.main.async {
                        completion(.failure(.vncRequiresActiveConnection))
                    }
                }
            }
            return
        }

        // Check if this session is already actively connected so we reuse its live ADB transport
        // without running a redundant `adb connect` that might disturb an active Scrcpy stream.
        let activeConnection = activeADBConnectionSerial(for: sessionId)

        Task {
            let targetSerial: String
            let shouldConnectFirst: Bool

            if let liveSerial = activeConnection {
                targetSerial = liveSerial
                shouldConnectFirst = false
            } else if useTailscale {
                guard TailscaleManager.shared.isConfigurationValid() else {
                    self.endProbe(sessionId: sessionId)
                    await MainActor.run { completion(.failure(.tailscaleNotConfigured)) }
                    return
                }
                let probeSession = ScrcpySessionModel(host: rawHost, port: cleanPort, sessionName: session.sessionName)
                probeSession.id = session.id
                probeSession.useTailscale = true
                guard let info = await SessionNetworking.shared.getConnectionInfo(for: probeSession) else {
                    self.endProbe(sessionId: sessionId)
                    await MainActor.run { completion(.failure(.tailscaleTunnelFailed)) }
                    return
                }
                targetSerial = "\(info.host):\(info.port)"
                shouldConnectFirst = true
            } else {
                targetSerial = "\(cleanHost):\(cleanPort)"
                shouldConnectFirst = true
            }

            self.probeQueue.async { [weak self] in
                guard let self = self else { return }
                defer { self.endProbe(sessionId: sessionId) }

                let outcome = self.runADBProbe(serial: targetSerial, connectFirst: shouldConnectFirst)
                if case .success(let identity) = outcome, !identity.isEmpty {
                    if let portInt = Int(cleanPort) {
                        ADBDiscoveryService.shared.recordDiscoveredIdentity(identity, forHost: cleanHost, port: portInt)
                    }
                    if persistToStore {
                        SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: identity)
                    }
                }
                DispatchQueue.main.async {
                    completion(outcome)
                }
            }
        }
    }

    /// Legacy convenience wrapper returning `DeviceIdentity?`.
    func refreshIdentity(
        for session: ScrcpySessionModel,
        completion: @escaping (DeviceIdentity?) -> Void
    ) {
        refreshIdentityWithOutcome(for: session) { outcome in
            switch outcome {
            case .success(let identity):
                completion(identity)
            case .failure:
                completion(nil)
            }
        }
    }

    /// Processes a VNC desktop name received from libvncclient and persists it onto the matching session.
    func recordVNCDesktopName(_ desktopName: String, forSessionId sessionId: UUID, host: String?) {
        guard let identity = DeviceIdentityResolver.parseVNCDesktopName(desktopName, host: host),
              !identity.isEmpty else {
            return
        }
        SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: identity)
    }

    // MARK: - Private Probe Execution

    private func activeADBConnectionSerial(for sessionId: UUID) -> String? {
        let manager = SessionConnectionManager.shared
        guard manager.currentSession?.id == sessionId,
              manager.currentSession?.deviceType == .adb,
              manager.connectionStatus != ScrcpyStatusDisconnected,
              manager.connectionStatus != ScrcpyStatusConnectingFailed,
              let host = manager.actualHost, !host.isEmpty,
              let port = manager.actualPort, !port.isEmpty else {
            return nil
        }
        return "\(host):\(port)"
    }

    private enum ADBExecOutcome {
        case completed(output: String, returnCode: Int32)
        case timedOut
    }

    private func runADBProbe(serial: String, connectFirst: Bool) -> DeviceIdentityProbeOutcome {
        guard ADBClient.shared().ensureADBLaunched() else {
            return .failure(.adbNotReady)
        }

        var hadConnectTimeout = false
        var connectOutputLower = ""

        if connectFirst {
            // Check if already attached & authorized first to avoid redundant reconnects
            let preCheck = executeADBWithTimeout(["devices", "-l"], timeout: devicesTimeout)
            var alreadyDevice = false
            if case .completed(let out, let code) = preCheck, code == 0 {
                if DeviceIdentityResolver.parseADBDeviceState(out, matchingSerial: serial) == .device {
                    alreadyDevice = true
                }
            }

            if !alreadyDevice {
                switch executeADBWithTimeout(["connect", serial], timeout: connectTimeout) {
                case .timedOut:
                    hadConnectTimeout = true
                case .completed(let out, _):
                    connectOutputLower = out.lowercased()
                }
            }
        }

        var mergedIdentity: DeviceIdentity? = nil
        var listedState: DeviceIdentityResolver.ADBListedDeviceState = .notFound

        // Step 1: Parse `adb devices -l` (reads CNXN banner model metadata + authoritative device state)
        switch executeADBWithTimeout(["devices", "-l"], timeout: devicesTimeout) {
        case .completed(let longOutput, let code) where code == 0:
            listedState = DeviceIdentityResolver.parseADBDeviceState(longOutput, matchingSerial: serial)
            if let bannerIdentity = DeviceIdentityResolver.parseADBDevicesLongOutput(longOutput, matchingSerial: serial) {
                mergedIdentity = bannerIdentity
            }
        case .timedOut:
            if hadConnectTimeout {
                return .failure(.timedOut)
            }
        default:
            break
        }

        if listedState == .unauthorized {
            return .failure(.unauthorized)
        }
        if listedState == .offline {
            return .failure(.offline)
        }

        if listedState == .notFound {
            if hadConnectTimeout {
                return .failure(.timedOut)
            }
            if Self.isUnreachableADBMessage(connectOutputLower) {
                return .failure(.unreachable)
            }
            return .failure(.unreachable)
        }

        // Step 2: Fast pure-getprop shell round-trip (sentinel-delimited, immune to adb-mobile chunk tail garbage)
        var propTimedOut = false
        switch executeADBWithTimeout(["-s", serial, "shell", DeviceIdentityResolver.adbFastGetpropShellCommand], timeout: fastPropTimeout) {
        case .completed(let propOutput, _):
            if let propIdentity = DeviceIdentityResolver.parseADBGetpropOutput(propOutput) {
                mergedIdentity = mergedIdentity?.merged(with: propIdentity) ?? propIdentity
            } else if let fallbackFailure = Self.classifyADBErrorOutput(propOutput) {
                if mergedIdentity == nil {
                    return .failure(fallbackFailure)
                }
            }
        case .timedOut:
            propTimedOut = true
        }

        // Step 3: Lightweight independent query for user-assigned device name (`settings get global device_name`)
        // Failures or timeouts here never discard the fast `getprop` manufacturer/marketName identity.
        if case .completed(let nameOutput, _) = executeADBWithTimeout(["-s", serial, "shell", DeviceIdentityResolver.adbDeviceNameShellCommand], timeout: deviceNameTimeout),
           let nameIdentity = DeviceIdentityResolver.parseADBGetpropOutput(nameOutput) {
            mergedIdentity = mergedIdentity?.merged(with: nameIdentity) ?? nameIdentity
        }

        if let identity = mergedIdentity, !identity.isEmpty {
            return .success(identity)
        }
        return .failure(propTimedOut ? .timedOut : .noIdentityData)
    }

    private func executeADBWithTimeout(_ args: [String], timeout: TimeInterval) -> ADBExecOutcome {
        final class OutcomeBox: @unchecked Sendable {
            private let lock = NSLock()
            var output: String = ""
            var code: Int32 = -1
            func set(output: String, code: Int32) {
                lock.lock()
                self.output = output
                self.code = code
                lock.unlock()
            }
            func get() -> (String, Int32) {
                lock.lock()
                defer { lock.unlock() }
                return (output, code)
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        let box = OutcomeBox()

        ADBClient.shared().executeADBCommandAsync(args) { output, returnCode in
            box.set(output: output ?? "", code: returnCode)
            semaphore.signal()
        }

        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            print("⏱️ [DeviceIdentityProbe] Timed out waiting for adb \(args.first ?? "")")
            return .timedOut
        }
        let (capturedOutput, capturedCode) = box.get()
        return .completed(output: capturedOutput, returnCode: capturedCode)
    }

    static func isUnreachableADBMessage(_ lowercasedOutput: String) -> Bool {
        lowercasedOutput.contains("failed to connect") ||
        lowercasedOutput.contains("connection refused") ||
        lowercasedOutput.contains("cannot connect") ||
        lowercasedOutput.contains("unable to connect") ||
        lowercasedOutput.contains("no route to host") ||
        lowercasedOutput.contains("timed out")
    }

    static func classifyADBErrorOutput(_ output: String) -> DeviceIdentityProbeFailureReason? {
        let lower = output.lowercased()
        if lower.contains("unauthorized") {
            return .unauthorized
        }
        if lower.contains("device offline") || lower.contains("offline") {
            return .offline
        }
        if lower.contains("not found") || isUnreachableADBMessage(lower) {
            return .unreachable
        }
        return nil
    }

    private func beginProbeIfAllowed(sessionId: UUID, force: Bool) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }

        if inFlightSessionIDs.contains(sessionId) {
            return false
        }
        if !force,
           let last = lastProbeTimestamps[sessionId],
           Date().timeIntervalSince(last) < autoProbeCooldown {
            return false
        }
        inFlightSessionIDs.insert(sessionId)
        lastProbeTimestamps[sessionId] = Date()
        return true
    }

    private func endProbe(sessionId: UUID) {
        stateLock.lock()
        inFlightSessionIDs.remove(sessionId)
        stateLock.unlock()
    }
}
