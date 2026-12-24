//
//  AndroidCompanionHubClient.swift
//  Scrcpy Remote
//
//  iOS-side real-time client for Android Companion APK v3 over the single
//  `localabstract:scrcpy_companion` socket (`SUBSCRIBE` JSON-Lines stream + `CMD <json>`).
//  Provides Android-Dex-class device telemetry, live notifications, media playback
//  control with artwork, stream volume sliders, screen power toggle, and silent
//  `cmd notification allow_listener` auto-grant with settings fallback.
//

import Foundation
import SwiftUI
import UIKit

// MARK: - 1. Models (Pure & Testable)

public struct CompanionBatteryInfo: Equatable {
    public let percentage: Int
    public let charging: Bool
    public let plugged: Int
    public let temperatureC: Double
    public let voltageV: Double
    public let currentMa: Int
    public let batterySaver: Bool

    public init(
        percentage: Int = 0,
        charging: Bool = false,
        plugged: Int = 0,
        temperatureC: Double = 0,
        voltageV: Double = 0,
        currentMa: Int = 0,
        batterySaver: Bool = false
    ) {
        self.percentage = percentage
        self.charging = charging
        self.plugged = plugged
        self.temperatureC = temperatureC
        self.voltageV = voltageV
        self.currentMa = currentMa
        self.batterySaver = batterySaver
    }
}

public struct CompanionDeviceStates: Equatable {
    public let wifi: Bool
    public let wifiName: String
    public let bluetooth: Bool
    public let airplane: Bool
    public let mute: Bool
    public let rotationLock: Bool
    public let screenOn: Bool

    public init(
        wifi: Bool = false,
        wifiName: String = "",
        bluetooth: Bool = false,
        airplane: Bool = false,
        mute: Bool = false,
        rotationLock: Bool = false,
        screenOn: Bool = true
    ) {
        self.wifi = wifi
        self.wifiName = wifiName
        self.bluetooth = bluetooth
        self.airplane = airplane
        self.mute = mute
        self.rotationLock = rotationLock
        self.screenOn = screenOn
    }
}

public struct CompanionVolumeStream: Identifiable, Equatable {
    public var id: String { stream }
    public let stream: String // "music", "ring", "notification", "alarm"
    public let current: Int
    public let max: Int

    public var localizedName: String {
        switch stream {
        case "music": return NSLocalizedString("Media", comment: "Volume stream name")
        case "ring": return NSLocalizedString("Ring", comment: "Volume stream name")
        case "notification": return NSLocalizedString("Notification", comment: "Volume stream name")
        case "alarm": return NSLocalizedString("Alarm", comment: "Volume stream name")
        default: return stream.capitalized
        }
    }

    public var symbolName: String {
        switch stream {
        case "music": return "music.note"
        case "ring": return "bell.fill"
        case "notification": return "message.badge.filled.fill"
        case "alarm": return "alarm.fill"
        default: return "speaker.wave.2.fill"
        }
    }
}

public struct CompanionTelemetrySnapshot: Equatable {
    public let battery: CompanionBatteryInfo
    public let states: CompanionDeviceStates
    public let volumes: [CompanionVolumeStream]
}

public struct CompanionNotificationItem: Identifiable, Equatable {
    public var id: String { key }
    public let key: String
    public let packageName: String
    public let appName: String
    public let title: String
    public let text: String
    public let postTimeMs: Int64
    public let isOngoing: Bool
    public let isClearable: Bool

    public var relativeTimeText: String {
        guard postTimeMs > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(postTimeMs) / 1000.0)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

public struct CompanionMediaState: Equatable {
    public let active: Bool
    public let packageName: String
    public let appName: String
    public let title: String
    public let artist: String
    public let album: String
    public let isPlaying: Bool
    public let positionMs: Int64
    public let durationMs: Int64
    public let artworkData: Data?

    public static let inactive = CompanionMediaState(
        active: false,
        packageName: "",
        appName: "",
        title: "",
        artist: "",
        album: "",
        isPlaying: false,
        positionMs: 0,
        durationMs: 0,
        artworkData: nil
    )
}

public struct CompanionPermissionsState: Equatable {
    public let notificationListenerEnabled: Bool
    public let postNotificationsEnabled: Bool
    public let companionVersion: Int

    public static let unknown = CompanionPermissionsState(
        notificationListenerEnabled: false,
        postNotificationsEnabled: false,
        companionVersion: 0
    )
}

public enum CompanionHubEvent: Equatable {
    case telemetry(CompanionTelemetrySnapshot)
    case notifications(enabled: Bool, items: [CompanionNotificationItem])
    case media(CompanionMediaState)
    case permissions(CompanionPermissionsState)
}

// MARK: - 2. Pure JSON-Lines Event Parser & Command Builder (Testable)

public enum CompanionHubProtocolParser {
    public static let notificationListenerComponent = "com.scrcpy.remote.companion/.CompanionNotificationListener"

    public static func buildAllowNotificationListenerShellCommand() -> String {
        "cmd notification allow_listener \(notificationListenerComponent) 2>&1"
    }

    public static func buildCommandLine(action: String, extras: [String: Any] = [:]) -> String {
        var payload = extras
        payload["action"] = action
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return "CMD {\"action\":\"\(action)\"}\n"
        }
        return "CMD \(json)\n"
    }

    public static func parseEventLine(_ line: String) -> CompanionHubEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "telemetry":
            let b = obj["battery"] as? [String: Any] ?? [:]
            let battery = CompanionBatteryInfo(
                percentage: intVal(b["percentage"]),
                charging: boolVal(b["charging"]),
                plugged: intVal(b["plugged"]),
                temperatureC: doubleVal(b["temperature"]),
                voltageV: doubleVal(b["voltage"]),
                currentMa: intVal(b["current_ma"]),
                batterySaver: boolVal(b["battery_saver"])
            )
            let s = obj["states"] as? [String: Any] ?? [:]
            let states = CompanionDeviceStates(
                wifi: boolVal(s["wifi"]),
                wifiName: (s["wifi_name"] as? String) ?? "",
                bluetooth: boolVal(s["bluetooth"]),
                airplane: boolVal(s["airplane"]),
                mute: boolVal(s["mute"]),
                rotationLock: boolVal(s["rotation_lock"]),
                screenOn: s["screen_on"] == nil ? true : boolVal(s["screen_on"])
            )
            let rawVols = obj["volumes"] as? [[String: Any]] ?? []
            let volumes: [CompanionVolumeStream] = rawVols.compactMap { v in
                guard let name = v["stream"] as? String, !name.isEmpty else { return nil }
                return CompanionVolumeStream(
                    stream: name,
                    current: intVal(v["current"]),
                    max: max(1, intVal(v["max"]))
                )
            }
            return .telemetry(CompanionTelemetrySnapshot(battery: battery, states: states, volumes: volumes))

        case "notifications":
            let enabled = boolVal(obj["enabled"])
            let rawItems = obj["items"] as? [[String: Any]] ?? []
            let items: [CompanionNotificationItem] = rawItems.compactMap { item in
                guard let key = item["key"] as? String, !key.isEmpty,
                      let pkg = item["package"] as? String, !pkg.isEmpty else { return nil }
                return CompanionNotificationItem(
                    key: key,
                    packageName: pkg,
                    appName: (item["app_name"] as? String) ?? pkg,
                    title: (item["title"] as? String) ?? "",
                    text: (item["text"] as? String) ?? "",
                    postTimeMs: int64Val(item["post_time"]),
                    isOngoing: boolVal(item["ongoing"]),
                    isClearable: item["clearable"] == nil ? true : boolVal(item["clearable"])
                )
            }
            return .notifications(enabled: enabled, items: items)

        case "media":
            let active = boolVal(obj["active"])
            let artworkB64 = (obj["artwork_b64"] as? String) ?? ""
            let artworkData = artworkB64.isEmpty ? nil : Data(base64Encoded: artworkB64, options: .ignoreUnknownCharacters)
            return .media(CompanionMediaState(
                active: active,
                packageName: (obj["package"] as? String) ?? "",
                appName: (obj["app_name"] as? String) ?? "",
                title: (obj["title"] as? String) ?? "",
                artist: (obj["artist"] as? String) ?? "",
                album: (obj["album"] as? String) ?? "",
                isPlaying: boolVal(obj["playing"]),
                positionMs: int64Val(obj["position_ms"]),
                durationMs: int64Val(obj["duration_ms"]),
                artworkData: artworkData
            ))

        case "permissions":
            return .permissions(CompanionPermissionsState(
                notificationListenerEnabled: boolVal(obj["notification_listener"]),
                postNotificationsEnabled: boolVal(obj["post_notifications"]),
                companionVersion: intVal(obj["companion_version"])
            ))

        default:
            return nil
        }
    }

    private static func intVal(_ any: Any?) -> Int {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String, let v = Int(s) { return v }
        return 0
    }

    private static func int64Val(_ any: Any?) -> Int64 {
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String, let v = Int64(s) { return v }
        return 0
    }

    private static func doubleVal(_ any: Any?) -> Double {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String, let v = Double(s) { return v }
        return 0
    }

    private static func boolVal(_ any: Any?) -> Bool {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.boolValue }
        if let s = any as? String { return s == "true" || s == "1" }
        return false
    }
}

// MARK: - 3. Live Per-Device Companion Hub Client & Shared Registry

@MainActor
public final class AndroidCompanionHubClient: ObservableObject {
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var telemetry: CompanionTelemetrySnapshot? = nil
    @Published public private(set) var notificationsEnabled: Bool = false
    @Published public private(set) var notifications: [CompanionNotificationItem] = []
    @Published public private(set) var mediaState: CompanionMediaState = .inactive
    @Published public private(set) var permissions: CompanionPermissionsState = .unknown
    @Published public private(set) var lastStatusMessage: String = ""

    public let serial: String

    private final class StreamStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var generation: UInt64 = 0
        private var socket: ADBPOSIXSocket? = nil

        func startNewGeneration() -> UInt64? {
            lock.lock()
            defer { lock.unlock() }
            if running { return nil }
            running = true
            generation &+= 1
            return generation
        }

        func stopAndTakeSocket() -> ADBPOSIXSocket? {
            lock.lock()
            defer { lock.unlock() }
            running = false
            generation &+= 1
            let s = socket
            socket = nil
            return s
        }

        func isActive(generation expected: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return running && generation == expected
        }

        func setSocket(_ sock: ADBPOSIXSocket?, forGeneration expected: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard running && generation == expected else { return false }
            socket = sock
            return true
        }

        func clearSocketIfMatching(_ sock: ADBPOSIXSocket) {
            lock.lock()
            if socket === sock {
                socket = nil
            }
            lock.unlock()
        }
    }

    private let ioQueue = DispatchQueue(label: "com.scrcpy.remote.companion.hub", qos: .utility)
    private let streamBox = StreamStateBox()
    private var subscriberCount: Int = 0
    private var isAppInBackground: Bool = false
    private var attemptedSilentPermissionGrant: Bool = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private static let maxConsecutiveFailures = 5

    public init(serial: String) {
        self.serial = serial
        self.isAppInBackground = (UIApplication.shared.applicationState == .background)
        let bg = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEnteredBackground()
            }
        }
        let fg = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillEnterForeground()
            }
        }
        lifecycleObservers = [bg, fg]
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        streamBox.stopAndTakeSocket()?.close()
    }

    private func handleEnteredBackground() {
        isAppInBackground = true
        stopSubscriptionLoop()
    }

    private func handleWillEnterForeground() {
        isAppInBackground = false
        if subscriberCount > 0 {
            startSubscriptionLoop()
        }
    }

    public func retainSubscription() {
        subscriberCount += 1
        if subscriberCount == 1 && !isAppInBackground {
            startSubscriptionLoop()
        }
    }

    public func releaseSubscription() {
        subscriberCount = max(0, subscriberCount - 1)
        if subscriberCount == 0 {
            stopSubscriptionLoop()
        }
    }

    public func forceReconnect() {
        AndroidCompanionBridge.shared.resetFailureBackoff(for: serial)
        stopSubscriptionLoop()
        if subscriberCount > 0 && !isAppInBackground {
            startSubscriptionLoop()
        }
    }

    private func startSubscriptionLoop() {
        guard let gen = streamBox.startNewGeneration() else { return }
        let targetSerial = serial
        let box = streamBox
        ioQueue.async { [weak self] in
            self?.runSubscribeLoop(serial: targetSerial, generation: gen, box: box)
        }
    }

    private func stopSubscriptionLoop() {
        let sock = streamBox.stopAndTakeSocket()
        if let sock {
            DispatchQueue.global(qos: .utility).async {
                sock.close()
            }
        }
        isConnected = false
    }

    /// Interruptible sleep so `stopSubscriptionLoop()` exits promptly instead of stalling for seconds.
    private nonisolated static func sleepInterruptible(milliseconds: UInt32, box: StreamStateBox, generation: UInt64) {
        let sliceMs: UInt32 = 100
        var elapsed: UInt32 = 0
        while elapsed < milliseconds && box.isActive(generation: generation) {
            let step = min(sliceMs, milliseconds - elapsed)
            usleep(step * 1000)
            elapsed += step
        }
    }

    private nonisolated func runSubscribeLoop(serial: String, generation: UInt64, box: StreamStateBox) {
        var backoffMs: UInt32 = 2_000
        var consecutiveFailures = 0

        while box.isActive(generation: generation) {
            let adb = ADBClient.shared()
            guard adb.ensureADBLaunched() else {
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maxConsecutiveFailures { break }
                Self.sleepInterruptible(milliseconds: 2_500, box: box, generation: generation)
                continue
            }
            let listenPort = Int(adb.listenPort)

            guard AndroidCompanionBridge.shared.ensureCompanionReady(serial: serial, listenPort: listenPort) != nil else {
                consecutiveFailures += 1
                let note = AndroidCompanionBridge.shared.lastStatusNote
                DispatchQueue.main.async { [weak self] in
                    self?.isConnected = false
                    self?.lastStatusMessage = note
                }
                if consecutiveFailures >= Self.maxConsecutiveFailures {
                    break
                }
                Self.sleepInterruptible(milliseconds: backoffMs, box: box, generation: generation)
                backoffMs = min(backoffMs * 2, 30_000)
                continue
            }

            guard box.isActive(generation: generation) else { break }

            // Connect long-lived SUBSCRIBE stream on `localabstract:scrcpy_companion`
            guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 8.0) else {
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maxConsecutiveFailures { break }
                Self.sleepInterruptible(milliseconds: backoffMs, box: box, generation: generation)
                backoffMs = min(backoffMs * 2, 30_000)
                continue
            }

            do {
                try sock.switchTransport(serial: serial)
                try sock.sendADBRequest("localabstract:\(AndroidCompanionProtocol.socketName)")
                try sock.writeAll(Data("SUBSCRIBE\n".utf8))
                // Clear read timeout so the idle SUBSCRIBE stream never drops every 12 seconds!
                sock.setReadTimeout(seconds: 0)

                guard box.setSocket(sock, forGeneration: generation) else {
                    sock.close()
                    break
                }
                backoffMs = 2_000
                consecutiveFailures = 0

                DispatchQueue.main.async { [weak self] in
                    self?.isConnected = true
                    self?.lastStatusMessage = NSLocalizedString("Companion connected", comment: "Companion hub connected")
                }

                var remainder = ""
                while box.isActive(generation: generation) {
                    guard let chunk = sock.readChunk(maxBytes: 32_768) else { break }
                    let text = String(decoding: chunk, as: UTF8.self)
                    let combined = remainder + text
                    let lines = combined.components(separatedBy: "\n")
                    remainder = lines.last ?? ""

                    var events: [CompanionHubEvent] = []
                    for line in lines.dropLast() {
                        if let event = CompanionHubProtocolParser.parseEventLine(line) {
                            events.append(event)
                        }
                    }
                    if !events.isEmpty {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            for event in events {
                                self.applyEvent(event)
                            }
                        }
                    }
                }
            } catch {
                consecutiveFailures += 1
            }

            sock.close()
            box.clearSocketIfMatching(sock)

            DispatchQueue.main.async { [weak self] in
                self?.isConnected = false
            }

            if consecutiveFailures >= Self.maxConsecutiveFailures {
                break
            }
            if box.isActive(generation: generation) {
                Self.sleepInterruptible(milliseconds: backoffMs, box: box, generation: generation)
                backoffMs = min(backoffMs * 2, 30_000)
            }
        }
    }

    private func applyEvent(_ event: CompanionHubEvent) {
        switch event {
        case .telemetry(let snap):
            telemetry = snap
        case .notifications(let enabled, let items):
            notificationsEnabled = enabled
            notifications = items
            if !enabled {
                attemptSilentNotificationPermissionGrantIfNeeded()
            }
        case .media(let media):
            mediaState = media
        case .permissions(let perms):
            permissions = perms
            notificationsEnabled = perms.notificationListenerEnabled
            if !perms.notificationListenerEnabled {
                attemptSilentNotificationPermissionGrantIfNeeded()
            }
        }
    }

    private func attemptSilentNotificationPermissionGrantIfNeeded() {
        guard !attemptedSilentPermissionGrant else { return }
        attemptedSilentPermissionGrant = true
        grantNotificationListenerAccessSilently()
    }

    /// Attempts silent ADB grant (`cmd notification allow_listener ...`) so users don't have
    /// to dig through Android Settings menus; falls back to opening Settings if OEM blocks it.
    public func grantNotificationListenerAccessSilently(openSettingsOnFailure: Bool = false) {
        let targetSerial = serial
        DispatchQueue.global(qos: .userInitiated).async {
            let listenPort = Int(ADBClient.shared().listenPort)
            guard listenPort > 0,
                  let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 4.0) else { return }
            defer { sock.close() }
            do {
                try sock.switchTransport(serial: targetSerial)
                try sock.sendADBRequest("shell:\(CompanionHubProtocolParser.buildAllowNotificationListenerShellCommand())")
                var out = Data()
                while let c = sock.readChunk(maxBytes: 2048) {
                    out.append(c)
                    if out.count > 8192 { break }
                }
                let text = String(decoding: out, as: UTF8.self).lowercased()
                let looksBlocked = text.contains("securityexception") || text.contains("permission denial") || text.contains("not allowed")
                if looksBlocked && openSettingsOnFailure {
                    Task { @MainActor [weak self] in
                        self?.openNotificationListenerSettings()
                    }
                }
            } catch {
                if openSettingsOnFailure {
                    Task { @MainActor [weak self] in
                        self?.openNotificationListenerSettings()
                    }
                }
            }
        }
    }

    // MARK: - Control Commands (`CMD <json>` & Shell Power Control)

    public func sendCompanionCommand(action: String, extras: [String: Any] = [:]) {
        let targetSerial = serial
        let cmdLine = CompanionHubProtocolParser.buildCommandLine(action: action, extras: extras)
        DispatchQueue.global(qos: .userInitiated).async {
            let listenPort = Int(ADBClient.shared().listenPort)
            guard listenPort > 0,
                  let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 4.0) else { return }
            defer { sock.close() }
            do {
                try sock.switchTransport(serial: targetSerial)
                try sock.sendADBRequest("localabstract:\(AndroidCompanionProtocol.socketName)")
                try sock.writeAll(Data(cmdLine.utf8))
                _ = sock.readChunk(maxBytes: 512)
            } catch {}
        }
    }

    public func toggleMediaPlayPause() {
        sendCompanionCommand(action: "media_play_pause")
    }

    public func mediaNext() {
        sendCompanionCommand(action: "media_next")
    }

    public func mediaPrevious() {
        sendCompanionCommand(action: "media_prev")
    }

    public func setVolume(stream: String, value: Int) {
        sendCompanionCommand(action: "set_volume", extras: ["stream": stream, "value": value])
    }

    public func dismissNotification(key: String) {
        notifications.removeAll { $0.key == key }
        sendCompanionCommand(action: "dismiss_notification", extras: ["key": key])
    }

    public func clearAllNotifications() {
        notifications.removeAll { $0.isClearable }
        sendCompanionCommand(action: "clear_all_notifications")
    }

    public func openNotificationListenerSettings() {
        sendCompanionCommand(action: "open_notification_settings")
    }

    /// Toggles the Android phone's physical screen wake/sleep via ADB shell keyevent 26 (POWER).
    public func togglePhoneScreenPower() {
        let targetSerial = serial
        DispatchQueue.global(qos: .userInitiated).async {
            let listenPort = Int(ADBClient.shared().listenPort)
            guard listenPort > 0,
                  let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 3.0) else { return }
            defer { sock.close() }
            try? sock.switchTransport(serial: targetSerial)
            try? sock.sendADBRequest("shell:input keyevent 26")
            _ = sock.readChunk(maxBytes: 256)
        }
    }
}

@MainActor
public final class AndroidCompanionHubRegistry {
    public static let shared = AndroidCompanionHubRegistry()
    private var clients: [String: AndroidCompanionHubClient] = [:]

    private init() {}

    public func client(forSerial serial: String) -> AndroidCompanionHubClient {
        if let existing = clients[serial] {
            return existing
        }
        let created = AndroidCompanionHubClient(serial: serial)
        clients[serial] = created
        return created
    }
}
