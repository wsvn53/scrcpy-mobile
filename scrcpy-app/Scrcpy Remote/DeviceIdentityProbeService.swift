//
//  DeviceIdentityProbeService.swift
//  Scrcpy Remote
//
//  Lightweight, non-blocking background identity prober for ADB and VNC sessions.
//  Never blocks session launch or rendering; silently ignores failures and timeouts.
//

import Foundation

final class DeviceIdentityProbeService: @unchecked Sendable {
    static let shared = DeviceIdentityProbeService()

    private let probeQueue = DispatchQueue(label: "com.scrcpy.remote.device-identity-probe", qos: .utility)
    private let stateLock = NSLock()
    private var inFlightSessionIDs: Set<UUID> = []
    private var lastProbeTimestamps: [UUID: Date] = [:]

    /// Minimum interval between automatic background probes for the same session.
    private let autoProbeCooldown: TimeInterval = 30.0
    /// Hard timeout per ADB shell command so a sluggish device never stalls the probe queue.
    private let commandTimeout: TimeInterval = 2.5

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

            let identity = self.runADBProbe(serial: trimmedSerial, connectFirst: false)
            if let identity = identity, !identity.isEmpty {
                SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: identity)
            }
            if let completion = completion {
                DispatchQueue.main.async {
                    completion(identity)
                }
            }
        }
    }

    /// Manually refreshes device identity for a session from the Home card context menu or editor.
    /// For ADB sessions, ensures `adb connect` is attempted first (with short timeout).
    func refreshIdentity(
        for session: ScrcpySessionModel,
        completion: @escaping (DeviceIdentity?) -> Void
    ) {
        guard beginProbeIfAllowed(sessionId: session.id, force: true) else {
            DispatchQueue.main.async { completion(session.deviceIdentity) }
            return
        }

        let sessionId = session.id
        let deviceType = session.deviceType
        let host = session.hostReal
        let port = session.port

        if deviceType == .vnc {
            probeQueue.async { [weak self] in
                guard let self = self else { return }
                defer { self.endProbe(sessionId: sessionId) }

                let inferred = DeviceIdentityResolver.inferFromHost(host, deviceType: .vnc)
                if let inferred = inferred, !inferred.isEmpty {
                    SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: inferred)
                }
                DispatchQueue.main.async {
                    completion(inferred ?? session.deviceIdentity)
                }
            }
            return
        }

        // ADB session: resolve Tailscale proxy if enabled, then probe
        Task {
            let targetHost: String
            let targetPort: String
            if session.useTailscale,
               let info = await SessionNetworking.shared.getConnectionInfo(for: session) {
                targetHost = info.host
                targetPort = info.port
            } else {
                targetHost = host
                targetPort = port
            }

            let serial = "\(targetHost):\(targetPort)"
            self.probeQueue.async { [weak self] in
                guard let self = self else { return }
                defer { self.endProbe(sessionId: sessionId) }

                let identity = self.runADBProbe(serial: serial, connectFirst: true)
                if let identity = identity, !identity.isEmpty {
                    SessionManager.shared.updateDeviceIdentity(for: sessionId, identity: identity)
                }
                DispatchQueue.main.async {
                    completion(identity)
                }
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

    private func runADBProbe(serial: String, connectFirst: Bool) -> DeviceIdentity? {
        guard ADBClient.shared().isADBLaunched else {
            return nil
        }

        if connectFirst {
            _ = executeADBWithTimeout(["connect", serial], timeout: commandTimeout)
        }

        var mergedIdentity: DeviceIdentity? = nil

        // Step 1: Parse `adb devices -l` (reads CNXN banner model metadata without shell overhead)
        if let longOutput = executeADBWithTimeout(["devices", "-l"], timeout: commandTimeout),
           let bannerIdentity = DeviceIdentityResolver.parseADBDevicesLongOutput(longOutput, matchingSerial: serial) {
            mergedIdentity = bannerIdentity
        }

        // Step 2: Single lightweight read-only shell invocation for full manufacturer/marketName/deviceName
        if let propOutput = executeADBWithTimeout(["-s", serial, "shell", DeviceIdentityResolver.adbProbeShellCommand], timeout: commandTimeout),
           let propIdentity = DeviceIdentityResolver.parseADBGetpropOutput(propOutput) {
            if let existing = mergedIdentity {
                mergedIdentity = existing.merged(with: propIdentity)
            } else {
                mergedIdentity = propIdentity
            }
        }

        return mergedIdentity
    }

    private func executeADBWithTimeout(_ args: [String], timeout: TimeInterval) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var capturedOutput: String?
        var capturedCode: Int32 = -1

        ADBClient.shared().executeADBCommandAsync(args) { output, returnCode in
            capturedOutput = output
            capturedCode = returnCode
            semaphore.signal()
        }

        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            print("⏱️ [DeviceIdentityProbe] Timed out waiting for adb \(args.first ?? "")")
            return nil
        }
        guard capturedCode == 0, let output = capturedOutput, !output.isEmpty else {
            return nil
        }
        return output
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
