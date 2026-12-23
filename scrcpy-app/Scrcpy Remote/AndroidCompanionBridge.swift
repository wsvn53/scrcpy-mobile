//
//  AndroidCompanionBridge.swift
//  Scrcpy Remote
//
//  Manages auto-deployment, launch, and lock-free `localabstract:scrcpy_companion`
//  communication with the lightweight bundled open-source Android Companion APK
//  (`com.scrcpy.remote.companion`, ~28 KB, v2/v3 signed).
//
//  Mirrors Android-Dex's Feature Hub APK layer:
//  - Runs in a real Android Application context (with `QUERY_ALL_PACKAGES` & authentic OEM
//    system theme Resources/Configuration), unlocking genuine ColorOS/MIUI/OneUI desktop
//    icon-pack rendering and `LauncherApps` cloned-app custom labels (e.g. "微信 大号").
//  - Uses `localabstract:scrcpy_companion` directly over the existing ADB connection
//    (zero Wi-Fi port exposure, zero `adb reverse` setup).
//  - Modular Android source in `AndroidCompanion/` is ready to merge directly into the
//    future `scrcpy-android-cam` receiver app using the exact same socket protocol.
//

import Foundation
import UIKit

public enum AndroidCompanionProtocol {
    public static let packageName = "com.scrcpy.remote.companion"
    public static let camPackageName = "com.fengkaobanli.scrcpycam"
    public static let camDefaultPort: Int = 19527
    public static let serviceComponent = "com.scrcpy.remote.companion/.CompanionService"
    public static let notificationListenerComponent = "com.scrcpy.remote.companion/.CompanionNotificationListener"
    public static let trampolineActivity = "com.scrcpy.remote.companion/.CompanionLaunchActivity"
    public static let socketName = "scrcpy_companion"
    public static let bundledResourceName = "scrcpy-companion-apk"
    public static let remoteTmpApkPath = "/data/local/tmp/scrcpy-companion.apk"
    public static let expectedVersionCode = 3
    public static let expectedVersionName = "1.2.0"

    public static func buildListRequest(extraClones: [String] = []) -> String {
        if extraClones.isEmpty {
            return "LIST\n"
        }
        let cleaned = extraClones.filter { RemoteAppListParser.isValidAndroidPackageName($0) }
        guard !cleaned.isEmpty else { return "LIST\n" }
        return "LIST extra_clones=\(cleaned.joined(separator: ","))\n"
    }

    public static func buildIconsRequest(
        mode: String,
        iconSize: Int = 112,
        includeSystemApps: Bool = false,
        extraClones: [String] = []
    ) -> String {
        let safeMode = mode.replacingOccurrences(of: " ", with: "")
        let clampedSize = max(48, min(192, iconSize))
        let sysFlag = includeSystemApps ? "1" : "0"
        var parts = ["ICONS", "mode=\(safeMode)", "size=\(clampedSize)", "system=\(sysFlag)"]
        let cleaned = extraClones.filter { RemoteAppListParser.isValidAndroidPackageName($0) }
        if !cleaned.isEmpty {
            parts.append("extra_clones=\(cleaned.joined(separator: ","))")
        }
        return parts.joined(separator: " ") + "\n"
    }

    public struct PongInfo: Equatable {
        public let protocolVersion: Int
        public let brand: String
        public let sdkInt: Int
    }

    public static func parsePongLine(_ line: String) -> PongInfo? {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        guard fields.count >= 4, fields[0] == "PONG",
              let proto = Int(fields[1]),
              let sdk = Int(fields[3]) else {
            return nil
        }
        return PongInfo(protocolVersion: proto, brand: fields[2], sdkInt: sdk)
    }

    public static func parsePackageVersionInfo(fromDumpsysOutput output: String) -> (versionCode: Int, versionName: String)? {
        guard !output.isEmpty else { return nil }
        var versionCode = 0
        var versionName = ""
        if let range = output.range(of: "versionCode=") {
            let digits = output[range.upperBound...].prefix { $0.isNumber }
            versionCode = Int(digits) ?? 0
        }
        if let range = output.range(of: "versionName=") {
            let rest = output[range.upperBound...]
            versionName = String(rest.prefix { !$0.isWhitespace && $0 != "\n" && $0 != "\r" })
        }
        guard versionCode > 0 || !versionName.isEmpty else { return nil }
        return (versionCode, versionName)
    }
}

public struct AndroidCompanionAppStatus: Equatable {
    public let packageName: String
    public let isInstalled: Bool
    public let versionCode: Int
    public let versionName: String
    public let expectedVersionCode: Int
    public let expectedVersionName: String
    public let isServiceRunning: Bool
    public let protocolVersion: Int
    public let notificationAccessGranted: Bool

    public var needsUpgrade: Bool {
        isInstalled && versionCode < expectedVersionCode
    }
}

public struct AndroidCamAppStatus: Equatable {
    public let packageName: String
    public let isInstalled: Bool
    public let versionCode: Int
    public let versionName: String
    public let port: Int
    public let isPortReachable: Bool
}

public struct AndroidEcosystemStatusReport: Equatable {
    public let checkedAt: Date
    public let serial: String
    public let companion: AndroidCompanionAppStatus
    public let cam: AndroidCamAppStatus
    /// True once the Android side merges Companion into `com.fengkaobanli.scrcpycam`.
    public var isUnifiedApp: Bool {
        cam.isInstalled && companion.isServiceRunning && !companion.isInstalled
    }
}

public final class AndroidCompanionBridge {
    public static let shared = AndroidCompanionBridge()

    private let lifecycleQueue = DispatchQueue(label: "com.scrcpy.remote.companion.lifecycle")
    private let diagLock = NSLock()
    private var _lastStatusNote: String = ""

    // Per-serial circuit breaker so unreachable/offline/unauthorized devices never spin
    // blocking `ADBClient.executeADBCommand(["push", ...])` every few seconds.
    private struct FailureBackoffState {
        var failureCount: Int
        var nextRetryAt: Date
        var lastError: String
    }
    private let backoffLock = NSLock()
    private var failureBackoffs: [String: FailureBackoffState] = [:]

    public var lastStatusNote: String {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _lastStatusNote
    }

    private func setStatusNote(_ note: String) {
        diagLock.lock()
        _lastStatusNote = note
        diagLock.unlock()
    }

    /// Clears failure backoff for a serial (e.g. when the user manually refreshes or reconnects).
    public func resetFailureBackoff(for serial: String) {
        backoffLock.lock()
        failureBackoffs.removeValue(forKey: serial)
        backoffLock.unlock()
    }

    /// Exposed for unit testing of circuit-breaker cooldown calculation.
    public static func cooldownSeconds(forFailureCount count: Int) -> TimeInterval {
        switch count {
        case ...0: return 0
        case 1: return 15
        case 2: return 45
        case 3: return 120
        default: return 300
        }
    }

    private func remainingBackoff(for serial: String) -> (seconds: TimeInterval, lastError: String)? {
        backoffLock.lock()
        defer { backoffLock.unlock() }
        guard let state = failureBackoffs[serial] else { return nil }
        let remaining = state.nextRetryAt.timeIntervalSinceNow
        return remaining > 0 ? (remaining, state.lastError) : nil
    }

    private func recordFailure(for serial: String, error: String) {
        backoffLock.lock()
        let prev = failureBackoffs[serial]?.failureCount ?? 0
        let count = prev + 1
        let cooldown = Self.cooldownSeconds(forFailureCount: count)
        failureBackoffs[serial] = FailureBackoffState(
            failureCount: count,
            nextRetryAt: Date().addingTimeInterval(cooldown),
            lastError: error
        )
        backoffLock.unlock()
        setStatusNote(error)
    }

    private func recordSuccess(for serial: String) {
        backoffLock.lock()
        failureBackoffs.removeValue(forKey: serial)
        backoffLock.unlock()
    }

    private func isTransportOnline(serial: String, listenPort: Int) -> Bool {
        guard listenPort > 0,
              let probe = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 1.5) else {
            return false
        }
        defer { probe.close() }
        return (try? probe.switchTransport(serial: serial)) != nil
    }

    private init() {}

    /// Ensures the Companion APK is installed on the Android device and `CompanionService`
    /// is actively listening on `localabstract:scrcpy_companion`.
    public func ensureCompanionReady(serial: String, listenPort: Int, forceReinstall: Bool = false) -> AndroidCompanionProtocol.PongInfo? {
        if forceReinstall {
            resetFailureBackoff(for: serial)
        }
        return lifecycleQueue.sync {
            // 0. Circuit breaker: skip repeated failing push/install loops until cooldown expires.
            if !forceReinstall, let backoff = remainingBackoff(for: serial) {
                setStatusNote(backoff.lastError)
                return nil
            }

            // 1. Fast path (~15ms): already running with matching or newer protocol version!
            if !forceReinstall,
               let pong = ping(serial: serial, listenPort: listenPort),
               pong.protocolVersion >= AndroidCompanionProtocol.expectedVersionCode {
                recordSuccess(for: serial)
                setStatusNote("Companion APK v\(pong.protocolVersion) active (\(pong.brand) API \(pong.sdkInt))")
                return pong
            }

            // 1.5. Fast lock-free transport probe BEFORE touching `ADBClient.executeADBCommand` (`push`).
            // Prevents offline / unpaired / unreachable devices from starving ADBClient.commandLock!
            guard isTransportOnline(serial: serial, listenPort: listenPort) else {
                recordFailure(for: serial, error: "Device offline or unreachable")
                return nil
            }

            // 2. Check if installed with expected versionCode
            let installedVersion = queryInstalledVersionCode(serial: serial, listenPort: listenPort)
            if forceReinstall || installedVersion < AndroidCompanionProtocol.expectedVersionCode {
                guard installBundledCompanionAPK(serial: serial, listenPort: listenPort) else {
                    recordFailure(for: serial, error: lastStatusNote)
                    return nil
                }
            }

            // 3. Launch CompanionService (foreground service first, translucent trampoline fallback)
            _ = runShell(
                serial: serial,
                listenPort: listenPort,
                command: "am start-foreground-service -n \(AndroidCompanionProtocol.serviceComponent) 2>&1 || am startservice -n \(AndroidCompanionProtocol.serviceComponent) 2>&1",
                timeoutSeconds: 4.0
            )
            if let pong = waitForPing(serial: serial, listenPort: listenPort, attempts: 10, delayMs: 120) {
                recordSuccess(for: serial)
                setStatusNote("Companion APK active (\(pong.brand) API \(pong.sdkInt))")
                return pong
            }

            // Fallback trampoline Activity for strict OEM background-service restrictions (Android 14–16)
            _ = runShell(
                serial: serial,
                listenPort: listenPort,
                command: "am start -n \(AndroidCompanionProtocol.trampolineActivity) 2>&1",
                timeoutSeconds: 4.0
            )
            if let pong = waitForPing(serial: serial, listenPort: listenPort, attempts: 14, delayMs: 140) {
                recordSuccess(for: serial)
                setStatusNote("Companion APK active (\(pong.brand) API \(pong.sdkInt))")
                return pong
            }

            recordFailure(for: serial, error: "Companion APK installed but service did not respond")
            return nil
        }
    }

    public func ping(serial: String, listenPort: Int) -> AndroidCompanionProtocol.PongInfo? {
        guard let sock = openCompanionSocket(serial: serial, listenPort: listenPort, timeoutSeconds: 1.5) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.writeAll(Data("PING\n".utf8))
            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 512) {
                collected.append(chunk)
                if collected.contains(0x0A) || collected.count > 256 { break }
            }
            let text = String(decoding: collected, as: UTF8.self)
            return AndroidCompanionProtocol.parsePongLine(text)
        } catch {
            return nil
        }
    }

    /// Fetches all users, cloned apps, real custom clone labels, and icon packs from the
    /// Companion APK running in a genuine Android Application context.
    public func fetchAppsAndProfiles(
        serial: String,
        listenPort: Int,
        extraClones: [String] = []
    ) -> AndroidAppHelperListResult? {
        guard ensureCompanionReady(serial: serial, listenPort: listenPort) != nil else {
            return nil
        }
        guard let sock = openCompanionSocket(serial: serial, listenPort: listenPort, timeoutSeconds: 12.0) else {
            setStatusNote("Companion socket unavailable")
            return nil
        }
        defer { sock.close() }

        do {
            let req = AndroidCompanionProtocol.buildListRequest(extraClones: extraClones)
            try sock.writeAll(Data(req.utf8))

            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 16_384) {
                collected.append(chunk)
                if collected.count > 4 * 1024 * 1024 { break }
            }
            let output = String(decoding: collected, as: UTF8.self)
            if let parsed = AndroidAppHelperProtocolParser.parseListOutput(output) {
                return parsed
            }
            setStatusNote("Companion LIST parse failed")
            return nil
        } catch {
            setStatusNote("Companion LIST error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Streams authentic home-screen / icon-pack / badged icons rendered inside the
    /// Companion APK's Android Application context over `localabstract:scrcpy_companion`.
    @discardableResult
    public func streamRenderedIcons(
        serial: String,
        listenPort: Int,
        mode: String,
        iconSize: Int = 112,
        includeSystemApps: Bool = false,
        extraClones: [String] = [],
        onBegin: ((String, String) -> Void)? = nil,
        onIcon: (AndroidAppHelperIconEvent) -> Void
    ) -> Int {
        guard ensureCompanionReady(serial: serial, listenPort: listenPort) != nil else {
            return 0
        }
        guard let sock = openCompanionSocket(serial: serial, listenPort: listenPort, timeoutSeconds: 60.0) else {
            return 0
        }
        defer { sock.close() }

        var count = 0
        do {
            let req = AndroidCompanionProtocol.buildIconsRequest(
                mode: mode,
                iconSize: iconSize,
                includeSystemApps: includeSystemApps,
                extraClones: extraClones
            )
            try sock.writeAll(Data(req.utf8))

            var remainder = ""
            while let chunk = sock.readChunk(maxBytes: 32_768) {
                let text = String(decoding: chunk, as: UTF8.self)
                let combined = remainder + text
                let lines = combined.components(separatedBy: "\n")
                remainder = lines.last ?? ""

                for line in lines.dropLast() {
                    let clean = line.trimmingCharacters(in: .newlines)
                    if clean.hasPrefix("HELPER_ICONS_BEGIN\t") {
                        if let begin = AndroidAppHelperProtocolParser.parseIconsBeginLine(clean) {
                            onBegin?(begin.packPackage, begin.packLabel)
                        }
                    } else if clean.hasPrefix("ICON\t") {
                        if let event = AndroidAppHelperProtocolParser.parseIconLine(clean) {
                            count += 1
                            onIcon(event)
                        }
                    } else if clean == "HELPER_ICONS_END" {
                        return count
                    }
                }
            }
            if !remainder.isEmpty && remainder.hasPrefix("ICON\t"),
               let event = AndroidAppHelperProtocolParser.parseIconLine(remainder) {
                count += 1
                onIcon(event)
            }
        } catch {
            return count
        }
        return count
    }

    // MARK: - Private Helpers

    private func openCompanionSocket(serial: String, listenPort: Int, timeoutSeconds: Double) -> ADBPOSIXSocket? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("localabstract:\(AndroidCompanionProtocol.socketName)")
            return sock
        } catch {
            sock.close()
            return nil
        }
    }

    private func waitForPing(serial: String, listenPort: Int, attempts: Int, delayMs: UInt32) -> AndroidCompanionProtocol.PongInfo? {
        for _ in 0..<attempts {
            if let pong = ping(serial: serial, listenPort: listenPort) {
                return pong
            }
            usleep(delayMs * 1000)
        }
        return nil
    }

    public func queryInstalledVersionCode(serial: String, listenPort: Int) -> Int {
        let out = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "dumpsys package \(AndroidCompanionProtocol.packageName) 2>/dev/null | grep -m1 'versionCode='",
            timeoutSeconds: 4.0
        )
        return AndroidCompanionProtocol.parsePackageVersionInfo(fromDumpsysOutput: out)?.versionCode ?? 0
    }

    /// Lightweight read-only inspection of both `Scrcpy Companion` and `Scrcpy Cam` installation,
    /// versions, running state, notification permission, and TCP port 19527 reachability.
    public func inspectEcosystemStatus(serial: String, host: String, listenPort: Int) -> AndroidEcosystemStatusReport {
        let compDump = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "dumpsys package \(AndroidCompanionProtocol.packageName) 2>/dev/null | grep -E 'versionCode=|versionName=' | head -n 4",
            timeoutSeconds: 4.0
        )
        let camDump = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "dumpsys package \(AndroidCompanionProtocol.camPackageName) 2>/dev/null | grep -E 'versionCode=|versionName=' | head -n 4",
            timeoutSeconds: 4.0
        )
        let listenersOut = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "settings get secure enabled_notification_listeners 2>/dev/null",
            timeoutSeconds: 3.0
        )

        let compInfo = AndroidCompanionProtocol.parsePackageVersionInfo(fromDumpsysOutput: compDump)
        let camInfo = AndroidCompanionProtocol.parsePackageVersionInfo(fromDumpsysOutput: camDump)
        let pong = ping(serial: serial, listenPort: listenPort)
        let notifGranted = listenersOut.contains(AndroidCompanionProtocol.packageName)
            || listenersOut.contains(AndroidCompanionProtocol.camPackageName)
        let camPortOpen = Self.probeTCPPortOpen(host: host, port: AndroidCompanionProtocol.camDefaultPort, timeoutSeconds: 1.0)

        let compStatus = AndroidCompanionAppStatus(
            packageName: AndroidCompanionProtocol.packageName,
            isInstalled: compInfo != nil,
            versionCode: compInfo?.versionCode ?? 0,
            versionName: compInfo?.versionName ?? "",
            expectedVersionCode: AndroidCompanionProtocol.expectedVersionCode,
            expectedVersionName: AndroidCompanionProtocol.expectedVersionName,
            isServiceRunning: pong != nil,
            protocolVersion: pong?.protocolVersion ?? 0,
            notificationAccessGranted: notifGranted
        )
        let camStatus = AndroidCamAppStatus(
            packageName: AndroidCompanionProtocol.camPackageName,
            isInstalled: camInfo != nil,
            versionCode: camInfo?.versionCode ?? 0,
            versionName: camInfo?.versionName ?? "",
            port: AndroidCompanionProtocol.camDefaultPort,
            isPortReachable: camPortOpen
        )
        return AndroidEcosystemStatusReport(
            checkedAt: Date(),
            serial: serial,
            companion: compStatus,
            cam: camStatus
        )
    }

    public func grantNotificationListenerPermission(serial: String, listenPort: Int) -> Bool {
        let out = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "cmd notification allow_listener \(AndroidCompanionProtocol.notificationListenerComponent) 2>&1",
            timeoutSeconds: 4.0
        )
        let lower = out.lowercased()
        return !lower.contains("error") && !lower.contains("exception") && !lower.contains("denied")
    }

    public static func probeTCPPortOpen(host: String, port: Int, timeoutSeconds: Double = 1.0) -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(cleanHost, String(port), &hints, &res) == 0, let addrInfo = res else {
            return false
        }
        defer { freeaddrinfo(res) }
        let fd = Darwin.socket(addrInfo.pointee.ai_family, addrInfo.pointee.ai_socktype, addrInfo.pointee.ai_protocol)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let rc = Darwin.connect(fd, addrInfo.pointee.ai_addr, addrInfo.pointee.ai_addrlen)
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let timeoutMs = Int32(max(100, min(10_000, Int(timeoutSeconds * 1000.0))))
        let pollRC = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRC > 0 else { return false }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0
    }

    private func installBundledCompanionAPK(serial: String, listenPort: Int) -> Bool {
        guard let localPath = Bundle.main.path(forResource: AndroidCompanionProtocol.bundledResourceName, ofType: "")
            ?? Bundle.main.path(forResource: AndroidCompanionProtocol.bundledResourceName, ofType: "apk") else {
            setStatusNote("Bundled Companion APK missing")
            return false
        }

        var pushRC: Int32 = -1
        let pushOut = ADBClient.shared().executeADBCommand(
            ["-s", serial, "push", localPath, AndroidCompanionProtocol.remoteTmpApkPath],
            returnCode: &pushRC
        )
        guard pushRC == 0 else {
            setStatusNote("Companion APK push failed: \(pushOut.prefix(80))")
            return false
        }

        var installOut = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "pm install -r -g \(AndroidCompanionProtocol.remoteTmpApkPath) 2>&1",
            timeoutSeconds: 20.0
        )
        if !installOut.contains("Success") {
            installOut = runShell(
                serial: serial,
                listenPort: listenPort,
                command: "pm install -r \(AndroidCompanionProtocol.remoteTmpApkPath) 2>&1",
                timeoutSeconds: 20.0
            )
        }
        _ = runShell(
            serial: serial,
            listenPort: listenPort,
            command: "rm -f \(AndroidCompanionProtocol.remoteTmpApkPath)",
            timeoutSeconds: 3.0
        )

        if installOut.contains("Success") {
            return true
        }
        let reason = installOut.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)
        setStatusNote("Companion APK install blocked: \(reason.isEmpty ? "enable Install via USB" : String(reason))")
        return false
    }

    private func runShell(serial: String, listenPort: Int, command: String, timeoutSeconds: Double) -> String {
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
                if out.count > 65_536 { break }
            }
            return String(decoding: out, as: UTF8.self)
        } catch {
            return ""
        }
    }
}
