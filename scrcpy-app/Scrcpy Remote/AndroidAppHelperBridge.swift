//
//  AndroidAppHelperBridge.swift
//  Scrcpy Remote
//
//  Deploys and communicates with the bundled lightweight Android companion DEX
//  (`scrcpy-app-helper.jar`, ~16 KB, zero APK install, runs via `adb shell app_process`).
//
//  Inspired by Android-Dex's Logic Engine architecture:
//  - Queries all users (primary 0 + ColorOS/MIUI clone 999 + work profile 10...) directly via
//    Android `UserManager`, `LauncherApps`, and `OplusMultiAppManager` reflection.
//  - Retrieves true user-configured custom names for cloned apps (e.g. "微信 大号").
//  - Discovers active system/third-party icon packs from device Settings & PackageManager.
//  - Renders authentic home-screen icons (OEM theme icon packs, third-party `appfilter.xml`
//    + iconback/iconmask/iconupon, AdaptiveIcons, VectorDrawables, and clone badges) directly
//    on Android Canvas and streams compact 112×112 PNGs over a single ADB socket.
//

import Foundation
import UIKit

// MARK: - 1. Parsed Output Models & Pure Protocol Parser (Testable)

public struct AndroidAppHelperListResult: Equatable {
    public let users: [AndroidUserProfile]
    public let iconPacks: [AndroidIconPackInfo]
    public let activeIconPack: AndroidIconPackInfo?
    public let apps: [RemoteAndroidApp]
}

public struct AndroidAppHelperIconEvent {
    public let userId: Int
    public let packageName: String
    public let pngData: Data
}

public enum AndroidAppHelperProtocolParser {
    public static let deviceHelperJarPath = "/data/local/tmp/scrcpy-app-helper.jar"
    public static let mainClassName = "com.scrcpy.helper.AppHelperMain"

    public static func buildListCommand() -> String {
        "CLASSPATH=\(deviceHelperJarPath) app_process / \(mainClassName) list 2>&1"
    }

    public static func buildIconsCommand(
        mode: String,
        iconSize: Int = 112,
        includeSystemApps: Bool = false
    ) -> String {
        let safeMode = mode.replacingOccurrences(of: "'", with: "")
        let clampedSize = max(48, min(192, iconSize))
        let sysFlag = includeSystemApps ? "1" : "0"
        return "CLASSPATH=\(deviceHelperJarPath) app_process / \(mainClassName) icons mode='\(safeMode)' size=\(clampedSize) system=\(sysFlag) 2>&1"
    }

    /// Parses the stdout of `AppHelperMain list`.
    /// Returns `nil` if the helper handshake marker (`HELPER_OK`) was not received.
    public static func parseListOutput(_ output: String) -> AndroidAppHelperListResult? {
        guard !output.isEmpty else { return nil }
        var sawHandshake = false
        var usersById: [Int: AndroidUserProfile] = [:]
        var iconPacks: [AndroidIconPackInfo] = []
        var activePack: AndroidIconPackInfo? = nil
        var rawApps: [(userId: Int, pkg: String, isSystem: Bool, activity: String, label: String, alias: String)] = []

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .newlines)
            guard !line.isEmpty else { continue }
            let fields = line.components(separatedBy: "\t")
            guard let tag = fields.first else { continue }

            switch tag {
            case "HELPER_OK":
                sawHandshake = true

            case "USER":
                guard fields.count >= 3, let uid = Int(fields[1]) else { continue }
                let name = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
                usersById[uid] = AndroidUserProfile(userId: uid, name: name)

            case "PACK":
                guard fields.count >= 4 else { continue }
                let pkg = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard RemoteAppListParser.isValidAndroidPackageName(pkg) else { continue }
                let label = decodeBase64UTF8(fields[2]) ?? RemoteAppListParser.friendlyDisplayName(for: pkg)
                let isActive = (fields[3].trimmingCharacters(in: .whitespacesAndNewlines) == "1")
                let info = AndroidIconPackInfo(packageName: pkg, displayName: label.isEmpty ? pkg : label, apkPath: "")
                iconPacks.append(info)
                if isActive && activePack == nil {
                    activePack = info
                }

            case "APP":
                guard fields.count >= 7, let uid = Int(fields[1]) else { continue }
                let pkg = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
                guard RemoteAppListParser.isValidAndroidPackageName(pkg) else { continue }
                let isSys = (fields[3].trimmingCharacters(in: .whitespacesAndNewlines) == "1")
                let activity = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
                let label = decodeBase64UTF8(fields[5]) ?? ""
                let alias = decodeBase64UTF8(fields[6]) ?? ""
                rawApps.append((uid, pkg, isSys, activity, label, alias))

            default:
                continue
            }
        }

        guard sawHandshake else { return nil }

        if usersById[0] == nil {
            usersById[0] = AndroidUserProfile(userId: 0, name: "Owner")
        }
        let sortedUsers = usersById.values.sorted { $0.userId < $1.userId }

        var apps: [RemoteAndroidApp] = []
        apps.reserveCapacity(rawApps.count)
        for item in rawApps {
            let profile = usersById[item.userId]
            let chosenLabel: String
            if item.userId != 0 && !item.alias.isEmpty {
                chosenLabel = item.alias
            } else if !item.label.isEmpty {
                chosenLabel = item.label
            } else {
                chosenLabel = RemoteAppListParser.friendlyDisplayName(for: item.pkg)
            }

            // If a cloned app already has a real custom name from the phone (e.g. "微信 大号"),
            // store it directly as displayName and keep its profile badge for filtering/UI.
            apps.append(RemoteAndroidApp(
                packageName: item.pkg,
                displayName: chosenLabel,
                isSystemApp: item.isSystem,
                userId: item.userId,
                userLabel: item.userId == 0 ? nil : (profile?.localizedBadgeName ?? NSLocalizedString("Clone", comment: "Clone badge")),
                launcherActivity: item.activity.isEmpty ? nil : item.activity
            ))
        }

        apps.sort { lhs, rhs in
            if lhs.isSystemApp != rhs.isSystemApp {
                return !lhs.isSystemApp
            }
            if lhs.userId != rhs.userId && lhs.packageName == rhs.packageName {
                return lhs.userId < rhs.userId
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return AndroidAppHelperListResult(
            users: sortedUsers,
            iconPacks: iconPacks,
            activeIconPack: activePack,
            apps: apps
        )
    }

    /// Parses a single `HELPER_ICONS_BEGIN\t<packPkg>\t<packLabelB64>` line.
    public static func parseIconsBeginLine(_ line: String) -> (packPackage: String, packLabel: String)? {
        let fields = line.components(separatedBy: "\t")
        guard fields.count >= 3, fields[0] == "HELPER_ICONS_BEGIN" else { return nil }
        let pkg = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let label = decodeBase64UTF8(fields[2]) ?? pkg
        return (pkg, label)
    }

    /// Parses a single `ICON\t<userId>\t<packageName>\t<pngBase64>` line.
    public static func parseIconLine(_ line: String) -> AndroidAppHelperIconEvent? {
        let fields = line.components(separatedBy: "\t")
        guard fields.count >= 4, fields[0] == "ICON",
              let uid = Int(fields[1]) else {
            return nil
        }
        let pkg = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkg.isEmpty,
              let png = Data(base64Encoded: fields[3], options: .ignoreUnknownCharacters),
              png.count >= 32 else {
            return nil
        }
        return AndroidAppHelperIconEvent(userId: uid, packageName: pkg, pngData: png)
    }

    private static func decodeBase64UTF8(_ b64: String) -> String? {
        let trimmed = b64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
            return nil
        }
        let str = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? nil : str
    }
}

// MARK: - 2. Idempotent Deployer & Streaming Executor

public final class AndroidAppHelperBridge {
    public static let shared = AndroidAppHelperBridge()

    private let deployQueue = DispatchQueue(label: "com.scrcpy.remote.apphelper.deploy")
    private var verifiedSerialSizes: [String: UInt64] = [:]
    private let diagLock = NSLock()
    private var _lastDiagnosticError: String = ""

    public var lastDiagnosticError: String {
        diagLock.lock()
        defer { diagLock.unlock() }
        return _lastDiagnosticError
    }

    private func setLastDiagnosticError(_ msg: String) {
        diagLock.lock()
        _lastDiagnosticError = msg
        diagLock.unlock()
    }

    private init() {}

    /// Ensures `/data/local/tmp/scrcpy-app-helper.jar` is present and matches our bundled 16 KB DEX.
    public func ensureHelperDeployed(serial: String, listenPort: Int) -> Bool {
        deployQueue.sync {
            guard let localPath = Bundle.main.path(forResource: "scrcpy-app-helper", ofType: "")
                ?? Bundle.main.path(forResource: "scrcpy-app-helper", ofType: "jar"),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: localPath),
                  let localSize = attrs[.size] as? UInt64,
                  localSize > 512 else {
                return false
            }

            if verifiedSerialSizes[serial] == localSize,
               queryRemoteFileSize(serial: serial, listenPort: listenPort, path: AndroidAppHelperProtocolParser.deviceHelperJarPath) == localSize {
                return true
            }

            if queryRemoteFileSize(serial: serial, listenPort: listenPort, path: AndroidAppHelperProtocolParser.deviceHelperJarPath) == localSize {
                verifiedSerialSizes[serial] = localSize
                return true
            }

            var rc: Int32 = -1
            _ = ADBClient.shared().executeADBCommand(
                ["-s", serial, "push", localPath, AndroidAppHelperProtocolParser.deviceHelperJarPath],
                returnCode: &rc
            )
            if rc == 0 {
                verifiedSerialSizes[serial] = localSize
                return true
            }
            return false
        }
    }

    /// Runs `AppHelperMain list` in a single fast ADB shell roundtrip (~0.3-0.6s).
    public func fetchAppsAndProfiles(
        serial: String,
        listenPort: Int,
        timeoutSeconds: Double = 14.0
    ) -> AndroidAppHelperListResult? {
        guard ensureHelperDeployed(serial: serial, listenPort: listenPort) else {
            setLastDiagnosticError("DEX deploy failed")
            return nil
        }
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            setLastDiagnosticError("ADB socket unavailable")
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(AndroidAppHelperProtocolParser.buildListCommand())")
            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 16_384) {
                collected.append(chunk)
                if collected.count > 4 * 1024 * 1024 { break }
            }
            let output = String(decoding: collected, as: UTF8.self)
            if let parsed = AndroidAppHelperProtocolParser.parseListOutput(output) {
                setLastDiagnosticError("")
                return parsed
            }
            let errLine = output
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { $0.contains("HELPER_ERR") || $0.contains("Exception") || $0.contains("Error") }
                ?? output.prefix(120).trimmingCharacters(in: .whitespacesAndNewlines)
            setLastDiagnosticError(errLine.isEmpty ? "No HELPER_OK handshake" : errLine)
            return nil
        } catch {
            setLastDiagnosticError(error.localizedDescription)
            return nil
        }
    }

    /// Streams Android-native rendered icons (`112×112` PNGs with OEM theme, icon pack,
    /// AdaptiveIcon, VectorDrawable, and clone badges) over a single ADB socket.
    @discardableResult
    public func streamRenderedIcons(
        serial: String,
        listenPort: Int,
        mode: String,
        iconSize: Int = 112,
        includeSystemApps: Bool = false,
        onBegin: ((String, String) -> Void)? = nil,
        onIcon: (AndroidAppHelperIconEvent) -> Void
    ) -> Int {
        guard ensureHelperDeployed(serial: serial, listenPort: listenPort) else {
            return 0
        }
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 20.0) else {
            return 0
        }
        defer { sock.close() }

        var count = 0
        do {
            try sock.switchTransport(serial: serial)
            let cmd = AndroidAppHelperProtocolParser.buildIconsCommand(
                mode: mode,
                iconSize: iconSize,
                includeSystemApps: includeSystemApps
            )
            try sock.sendADBRequest("shell:\(cmd)")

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

            if !remainder.isEmpty && remainder.hasPrefix("ICON\t") {
                if let event = AndroidAppHelperProtocolParser.parseIconLine(remainder) {
                    count += 1
                    onIcon(event)
                }
            }
        } catch {
            return count
        }

        return count
    }

    private func queryRemoteFileSize(serial: String, listenPort: Int, path: String) -> UInt64? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.5) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:stat -c %s \(path) 2>/dev/null || wc -c < \(path) 2>/dev/null")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 256) {
                out.append(chunk)
                if out.count > 128 { break }
            }
            let text = String(decoding: out, as: UTF8.self)
            let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty }
            return digits.flatMap(UInt64.init)
        } catch {
            return nil
        }
    }
}
