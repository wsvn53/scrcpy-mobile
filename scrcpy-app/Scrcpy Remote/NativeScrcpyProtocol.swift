//
//  NativeScrcpyProtocol.swift
//  Scrcpy Remote
//
//  Self-contained, SDL-free scrcpy v4.0 binary protocol layer and multi-window
//  virtual app transport primitives:
//  - Standard ADB local-daemon TCP protocol (`127.0.0.1:<listenPort>` ->
//    `host:transport:<serial>` -> `shell:` / `localabstract:scrcpy_<scid>`),
//    completely bypassing global locks in `ADBClient` so arbitrary windows stream
//    concurrently without blocking or interfering with each other.
//  - Exact scrcpy v4.0 stream framing (64B device meta, 4B codec id, 12B session
//    header with MSB=1, 12B media packet header with config/keyframe flags + PTS).
//  - Exact scrcpy v4.0 big-endian control message encoding matching `control_msg.c`.
//  - Annex-B to AVCC/HVCC NAL converter & `CMVideoFormatDescription` / `CMSampleBuffer`
//    assembler for low-latency hardware decoding via `AVSampleBufferDisplayLayer`.
//  - `VirtualAppWindowPayload` + `NSUserActivity` drag-and-drop scene serialization.
//

import AVFoundation
import CoreMedia
import Foundation
import UIKit
import VideoToolbox

// MARK: - 1. Multi-Window Drag & Scene Activity Payload

public struct VirtualAppWindowPayload: Codable, Hashable, Identifiable {
    public static let activityType = "com.scrcpy.remote.virtual-app-window"
    public static let sceneGroupID = "native-virtual-app-window"
    public static let payloadUserInfoKey = "virtualAppWindowPayloadJSON"
    public static let targetContentPrefix = "virtual-app:"

    public let windowInstanceID: UUID
    public let sessionID: UUID
    public let host: String
    public let port: String
    public let packageName: String
    public let appLabel: String
    public let deviceDisplayName: String
    public let useTailscale: Bool
    public let forceStopBeforeStart: Bool
    public let userId: Int
    public let userLabel: String?
    public let launcherActivity: String?

    public var id: UUID { windowInstanceID }

    public var serial: String {
        "\(host):\(port)"
    }

    public var isClonedProfile: Bool {
        userId != 0
    }

    public var displayAppTitle: String {
        guard userId != 0 else { return appLabel }
        let badge = (userLabel?.isEmpty == false) ? userLabel! : NSLocalizedString("Clone", comment: "Cloned app badge")
        return "\(appLabel) (\(badge))"
    }

    public var windowTitle: String {
        if deviceDisplayName.isEmpty {
            return displayAppTitle
        }
        return "\(displayAppTitle) · \(deviceDisplayName)"
    }

    public var targetContentIdentifier: String {
        "\(Self.targetContentPrefix)\(windowInstanceID.uuidString)"
    }

    public init(
        windowInstanceID: UUID = UUID(),
        sessionID: UUID,
        host: String,
        port: String,
        packageName: String,
        appLabel: String,
        deviceDisplayName: String,
        useTailscale: Bool = false,
        forceStopBeforeStart: Bool = true,
        userId: Int = 0,
        userLabel: String? = nil,
        launcherActivity: String? = nil
    ) {
        self.windowInstanceID = windowInstanceID
        self.sessionID = sessionID
        self.host = host
        self.port = port
        self.packageName = packageName
        self.appLabel = appLabel
        self.deviceDisplayName = deviceDisplayName
        self.useTailscale = useTailscale
        self.forceStopBeforeStart = forceStopBeforeStart
        self.userId = userId
        self.userLabel = userLabel
        self.launcherActivity = launcherActivity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.windowInstanceID = try c.decodeIfPresent(UUID.self, forKey: .windowInstanceID) ?? UUID()
        self.sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID) ?? UUID()
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(String.self, forKey: .port)
        self.packageName = try c.decode(String.self, forKey: .packageName)
        self.appLabel = try c.decodeIfPresent(String.self, forKey: .appLabel) ?? self.packageName
        self.deviceDisplayName = try c.decodeIfPresent(String.self, forKey: .deviceDisplayName) ?? ""
        self.useTailscale = try c.decodeIfPresent(Bool.self, forKey: .useTailscale) ?? false
        self.forceStopBeforeStart = try c.decodeIfPresent(Bool.self, forKey: .forceStopBeforeStart) ?? true
        self.userId = try c.decodeIfPresent(Int.self, forKey: .userId) ?? 0
        self.userLabel = try c.decodeIfPresent(String.self, forKey: .userLabel)
        self.launcherActivity = try c.decodeIfPresent(String.self, forKey: .launcherActivity)
    }

    /// Creates a new payload with a fresh `windowInstanceID` so every drag or
    /// "Open in New Window" action spawns an independent iPadOS scene.
    public func withFreshWindowInstance() -> VirtualAppWindowPayload {
        VirtualAppWindowPayload(
            windowInstanceID: UUID(),
            sessionID: sessionID,
            host: host,
            port: port,
            packageName: packageName,
            appLabel: appLabel,
            deviceDisplayName: deviceDisplayName,
            useTailscale: useTailscale,
            forceStopBeforeStart: forceStopBeforeStart,
            userId: userId,
            userLabel: userLabel,
            launcherActivity: launcherActivity
        )
    }

    public func toUserActivity() -> NSUserActivity {
        let activity = NSUserActivity(activityType: Self.activityType)
        activity.title = windowTitle
        activity.targetContentIdentifier = targetContentIdentifier
        activity.isEligibleForHandoff = false
        var info: [AnyHashable: Any] = [
            "windowInstanceID": windowInstanceID.uuidString,
            "sessionID": sessionID.uuidString,
            "host": host,
            "port": port,
            "packageName": packageName,
            "appLabel": appLabel,
            "deviceDisplayName": deviceDisplayName,
            "useTailscale": useTailscale,
            "forceStopBeforeStart": forceStopBeforeStart,
            "userId": userId
        ]
        if let userLabel { info["userLabel"] = userLabel }
        if let launcherActivity { info["launcherActivity"] = launcherActivity }
        if let jsonData = try? JSONEncoder().encode(self),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            info[Self.payloadUserInfoKey] = jsonString
        }
        activity.addUserInfoEntries(from: info)
        return activity
    }

    public func toItemProvider() -> NSItemProvider {
        let activity = toUserActivity()
        let provider = NSItemProvider(object: activity)
        provider.suggestedName = displayAppTitle
        return provider
    }

    public init?(userActivity: NSUserActivity) {
        guard userActivity.activityType == Self.activityType,
              let info = userActivity.userInfo else {
            return nil
        }

        if let jsonString = info[Self.payloadUserInfoKey] as? String,
           let jsonData = jsonString.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(VirtualAppWindowPayload.self, from: jsonData) {
            self = decoded
            return
        }

        guard let host = info["host"] as? String, !host.isEmpty,
              let port = info["port"] as? String, !port.isEmpty,
              let packageName = info["packageName"] as? String, !packageName.isEmpty else {
            return nil
        }

        let instanceID = (info["windowInstanceID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let sessionUUID = (info["sessionID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let appLabel = (info["appLabel"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? packageName
        let deviceName = (info["deviceDisplayName"] as? String) ?? ""
        let useTailscale = (info["useTailscale"] as? Bool) ?? false
        let forceStop = (info["forceStopBeforeStart"] as? Bool) ?? true
        let userId = (info["userId"] as? Int) ?? 0
        let userLabel = info["userLabel"] as? String
        let launcherActivity = info["launcherActivity"] as? String

        self.init(
            windowInstanceID: instanceID,
            sessionID: sessionUUID,
            host: host,
            port: port,
            packageName: packageName,
            appLabel: appLabel,
            deviceDisplayName: deviceName,
            useTailscale: useTailscale,
            forceStopBeforeStart: forceStop,
            userId: userId,
            userLabel: userLabel,
            launcherActivity: launcherActivity
        )
    }
}

// MARK: - 2. Multi-Instance SCID & Port Isolation Allocator

public final class NativeVirtualAppResourceAllocator {
    public static let shared = NativeVirtualAppResourceAllocator()

    private let lock = NSLock()
    private var activeSCIDs: Set<UInt32> = []
    private var activePorts: Set<UInt16> = []
    private let portRange: ClosedRange<UInt16>

    public init(portRange: ClosedRange<UInt16> = 27200...27500) {
        self.portRange = portRange
    }

    /// Allocates a unique 31-bit non-negative `scid` (matching `scrcpy_generate_scid()`).
    public func allocateSCID() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }

        for _ in 0..<4096 {
            let candidate = UInt32.random(in: 1...0x7FFF_FFFE)
            if !activeSCIDs.contains(candidate) {
                activeSCIDs.insert(candidate)
                return candidate
            }
        }
        // Deterministic fallback scan if RNG somehow collided
        var fallback: UInt32 = 1
        while activeSCIDs.contains(fallback) && fallback < 0x7FFF_FFFF {
            fallback += 1
        }
        activeSCIDs.insert(fallback)
        return fallback
    }

    public func releaseSCID(_ scid: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        activeSCIDs.remove(scid)
    }

    public func activeSCIDCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return activeSCIDs.count
    }

    /// Allocates an isolated local TCP port from `portRange` for fallback adb-forward usage.
    public func allocatePort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        for port in portRange where !activePorts.contains(port) {
            activePorts.insert(port)
            return port
        }
        return nil
    }

    public func releasePort(_ port: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        activePorts.remove(port)
    }

    public static func socketName(forSCID scid: UInt32) -> String {
        String(format: "scrcpy_%08x", scid & 0x7FFF_FFFF)
    }

    public static func hexSCID(_ scid: UInt32) -> String {
        String(format: "%08x", scid & 0x7FFF_FFFF)
    }
}

// MARK: - 3. ADB Local Server Protocol & Command Builder

public enum ADBSocketProtocol {
    public enum Status: Equatable {
        case okay
        case fail(String)
    }

    /// Encodes a standard ADB protocol message: 4 lowercase hex length bytes + UTF-8 payload.
    public static func encodeCommand(_ command: String) -> Data {
        let payload = Data(command.utf8)
        let header = String(format: "%04x", payload.count)
        var data = Data(capacity: 4 + payload.count)
        data.append(contentsOf: header.utf8)
        data.append(payload)
        return data
    }

    /// Decodes an ADB status response (`OKAY` or `FAIL<4hexLen><message>`).
    public static func parseStatus(from data: Data) -> Status? {
        guard data.count >= 4 else { return nil }
        let tag = String(decoding: data.prefix(4), as: UTF8.self)
        if tag == "OKAY" {
            return .okay
        }
        if tag == "FAIL" {
            if data.count >= 8 {
                let lenHex = String(decoding: data[data.startIndex + 4 ..< data.startIndex + 8], as: UTF8.self)
                if let msgLen = Int(lenHex, radix: 16), data.count >= 8 + msgLen {
                    let msgStart = data.startIndex + 8
                    let msg = String(decoding: data[msgStart ..< msgStart + msgLen], as: UTF8.self)
                    return .fail(msg)
                }
            }
            return .fail("ADB server returned FAIL")
        }
        return nil
    }
}

public enum ScrcpyV4VideoCodec: String, Codable, CaseIterable {
    case h264 = "h264"
    case h265 = "h265"

    public var fourCC: UInt32 {
        switch self {
        case .h264: return 0x68323634 // "h264"
        case .h265: return 0x68323635 // "h265"
        }
    }
}

public struct ScrcpyV4ServerLaunchConfig: Equatable {
    /// Dedicated virtual-display server binary (scrcpy v5.2), kept isolated from the
    /// legacy C/SDL3 main-screen mirroring server (`scrcpy-server`, v4.0).
    public static let serverVersion = "5.2"
    public static let bundledResourceName = "scrcpy-server-v52"
    public static let deviceJarPath = "/data/local/tmp/scrcpy-server-v52.jar"

    /// Legacy v4.0 identifiers preserved exclusively for C/SDL3 main-screen mirroring.
    public static let legacyServerVersion = "4.0"
    public static let legacyBundledResourceName = "scrcpy-server"
    public static let legacyDeviceJarPath = "/data/local/tmp/scrcpy-server.jar"

    public let scid: UInt32
    public let displaySpec: VirtualDisplaySpec
    public let videoCodec: ScrcpyV4VideoCodec
    public let videoBitRate: Int
    public let maxFPS: Int
    public let iFrameIntervalSeconds: Int
    public let vdDestroyContent: Bool
    public let vdSystemDecorations: Bool
    public let vdDesktopMode: Bool
    public let flexDisplay: Bool
    public let ignoreVideoEncoderConstraints: Bool
    public let vdName: String?
    public let keepActive: Bool

    public init(
        scid: UInt32,
        displaySpec: VirtualDisplaySpec,
        videoCodec: ScrcpyV4VideoCodec = .h264,
        videoBitRate: Int = 4_000_000,
        maxFPS: Int = 60,
        iFrameIntervalSeconds: Int = 2,
        vdDestroyContent: Bool = true,
        vdSystemDecorations: Bool = false,
        vdDesktopMode: Bool = false,
        flexDisplay: Bool = true,
        ignoreVideoEncoderConstraints: Bool = false,
        vdName: String? = nil,
        keepActive: Bool = true
    ) {
        self.scid = scid & 0x7FFF_FFFF
        self.displaySpec = displaySpec
        self.videoCodec = videoCodec
        self.videoBitRate = max(500_000, videoBitRate)
        self.maxFPS = max(0, maxFPS)
        self.iFrameIntervalSeconds = max(0, iFrameIntervalSeconds)
        self.vdDestroyContent = vdDestroyContent
        self.vdSystemDecorations = vdSystemDecorations
        // scrcpy v5.2 asserts `!vdDesktopMode || vdSystemDecorations`.
        self.vdDesktopMode = vdSystemDecorations && vdDesktopMode
        self.flexDisplay = flexDisplay
        self.ignoreVideoEncoderConstraints = ignoreVideoEncoderConstraints
        let sanitizedName = vdName?.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        self.vdName = (sanitizedName?.isEmpty == false) ? sanitizedName : nil
        self.keepActive = keepActive
    }

    /// Builds the exact `app_process` shell command for `scrcpy-server` v5.2.
    /// Uses `cleanup=false` and `power_on=false` so multiple concurrent virtual displays
    /// never delete each other's JAR or wake/touch the Android phone's physical screen.
    public func buildShellCommand() -> String {
        let hexSCID = NativeVirtualAppResourceAllocator.hexSCID(scid)
        var args: [String] = [
            "CLASSPATH=\(Self.deviceJarPath)",
            "app_process",
            "/",
            "com.genymobile.scrcpy.Server",
            Self.serverVersion,
            "scid=\(hexSCID)",
            "log_level=info",
            "video=true",
            "audio=false",
            "control=true",
            "tunnel_forward=true",
            "send_dummy_byte=true",
            "send_device_meta=true",
            "send_stream_meta=true",
            "send_frame_meta=true",
            "new_display=\(displaySpec.scrcpyFlagValue)",
            "display_ime_policy=local",
            "vd_destroy_content=\(vdDestroyContent ? "true" : "false")",
            "vd_system_decorations=\(vdSystemDecorations ? "true" : "false")",
            "power_on=false",
            "cleanup=false",
            "video_codec=\(videoCodec.rawValue)",
            "video_bit_rate=\(videoBitRate)"
        ]
        if flexDisplay {
            args.append("flex_display=true")
        }
        if vdDesktopMode && vdSystemDecorations {
            args.append("vd_desktop_mode=true")
        }
        if ignoreVideoEncoderConstraints {
            args.append("ignore_video_encoder_constraints=true")
        }
        if let vdName, !vdName.isEmpty {
            args.append("vd_name=\(vdName)")
        } else {
            args.append("vd_name=scrcpy_\(hexSCID)")
        }
        if maxFPS > 0 {
            args.append("max_fps=\(maxFPS)")
        }
        // Force zero B-frames + short GOP so hardware encoder outputs every frame immediately
        // without reorder latency, matching DeX-grade low-latency interactive responsiveness.
        var codecOpts: [String] = ["max-bframes=0"]
        if iFrameIntervalSeconds > 0 {
            codecOpts.insert("i-frame-interval=\(iFrameIntervalSeconds)", at: 0)
        }
        args.append("video_codec_options=\(codecOpts.joined(separator: ","))")
        if keepActive {
            args.append("keep_active=true")
        }
        return args.joined(separator: " ")
    }

    /// Extracts the Android virtual display ID from `scrcpy-server` stdout:
    /// `[server] INFO: New display: 1200x1600/220 (id=7)`
    public static func parseVirtualDisplayId(fromServerLogLine line: String) -> String? {
        guard line.contains("New display:") else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"\(id=(\d+)\)"#) else {
            return nil
        }
        let nsLine = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return nsLine.substring(with: match.range(at: 1))
    }
}

// MARK: - 4. scrcpy v4.0 Video Stream Protocol Parser (matches `demuxer.c` & `Streamer.java`)

public enum ScrcpyV4ParsedCodec: Equatable {
    case h264
    case h265
    case av1
    case disabled
    case configError
    case unknown(UInt32)

    public init(rawCodecId: UInt32) {
        switch rawCodecId {
        case 0x68323634: self = .h264
        case 0x68323635: self = .h265
        case 0x00617631: self = .av1
        case 0: self = .disabled
        case 1: self = .configError
        default: self = .unknown(rawCodecId)
        }
    }
}

public enum ScrcpyV4PacketHeader: Equatable {
    /// 12-byte session header (MSB == 1, no payload follows).
    /// Sent at the start of the video stream and on every resize/rotation.
    case session(width: UInt32, height: UInt32, isClientResized: Bool)
    /// 12-byte media packet header (MSB == 0, followed by `packetSize` bytes).
    case media(ptsUs: UInt64, isConfig: Bool, isKeyFrame: Bool, packetSize: UInt32)
}

public enum ScrcpyV4StreamParser {
    public static let deviceMetaLength = 64
    public static let codecIdLength = 4
    public static let packetHeaderLength = 12

    public static let flagSession: UInt64 = UInt64(1) << 63
    public static let flagConfig: UInt64 = UInt64(1) << 62
    public static let flagKeyFrame: UInt64 = UInt64(1) << 61
    public static let ptsMask: UInt64 = (UInt64(1) << 61) - 1

    public static func parseDeviceName(from data: Data) -> String? {
        guard data.count >= deviceMetaLength else { return nil }
        let slice = data.prefix(deviceMetaLength)
        let trimmed: Data
        if let zeroIdx = slice.firstIndex(of: 0) {
            trimmed = slice[slice.startIndex..<zeroIdx]
        } else {
            trimmed = Data(slice)
        }
        return String(decoding: trimmed, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseCodecId(from data: Data) -> ScrcpyV4ParsedCodec? {
        guard data.count >= codecIdLength else { return nil }
        let raw = readUInt32BE(data, offset: 0)
        return ScrcpyV4ParsedCodec(rawCodecId: raw)
    }

    /// Parses a 12-byte scrcpy v4.0 packet header.
    public static func parsePacketHeader(from data: Data) -> ScrcpyV4PacketHeader? {
        guard data.count >= packetHeaderLength else { return nil }
        let base = data.startIndex
        if (data[base] & 0x80) != 0 {
            let isClientResized = (data[base + 3] & 0x01) != 0
            let width = readUInt32BE(data, offset: 4)
            let height = readUInt32BE(data, offset: 8)
            return .session(width: width, height: height, isClientResized: isClientResized)
        } else {
            let ptsAndFlags = readUInt64BE(data, offset: 0)
            let packetSize = readUInt32BE(data, offset: 8)
            let isConfig = (ptsAndFlags & flagConfig) != 0
            let isKeyFrame = (ptsAndFlags & flagKeyFrame) != 0
            let ptsUs = isConfig ? 0 : (ptsAndFlags & ptsMask)
            return .media(ptsUs: ptsUs, isConfig: isConfig, isKeyFrame: isKeyFrame, packetSize: packetSize)
        }
    }

    @inline(__always)
    public static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let idx = data.startIndex + offset
        return (UInt32(data[idx]) << 24)
            | (UInt32(data[idx + 1]) << 16)
            | (UInt32(data[idx + 2]) << 8)
            | UInt32(data[idx + 3])
    }

    @inline(__always)
    public static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, offset: offset))
        let lo = UInt64(readUInt32BE(data, offset: offset + 4))
        return (hi << 32) | lo
    }
}

// MARK: - 5. scrcpy v4.0 Control Message Binary Encoder (exact match with `control_msg.h/c`)

public enum ScrcpyV4ControlMessageType: UInt8 {
    case injectKeycode = 0
    case injectText = 1
    case injectTouchEvent = 2
    case injectScrollEvent = 3
    case backOrScreenOn = 4
    case expandNotificationPanel = 5
    case expandSettingsPanel = 6
    case collapsePanels = 7
    case getClipboard = 8
    case setClipboard = 9
    case setDisplayPower = 10
    case rotateDevice = 11
    case uhidCreate = 12
    case uhidInput = 13
    case uhidDestroy = 14
    case openHardKeyboardSettings = 15
    case startApp = 16
    case resetVideo = 17
    case cameraSetTorch = 18
    case cameraZoomIn = 19
    case cameraZoomOut = 20
    case resizeDisplay = 21
}

public enum AndroidKeyEventAction: UInt8 {
    case down = 0
    case up = 1
}

public enum AndroidMotionEventAction: UInt8 {
    case down = 0
    case up = 1
    case move = 2
    case cancel = 3
    case hoverMove = 7
}

public enum AndroidKeycode: Int32 {
    case home = 3
    case back = 4
    case dpadUp = 19
    case dpadDown = 20
    case dpadLeft = 21
    case dpadRight = 22
    case volumeUp = 24
    case volumeDown = 25
    case power = 26
    case tab = 61
    case space = 62
    case enter = 66
    case del = 67          // Backspace
    case escape = 111
    case forwardDel = 112
    case sysRq = 120       // Screenshot
    case appSwitch = 187   // Recents
    case copy = 278
    case paste = 279
}

public enum ScrcpyV4ControlMessageEncoder {
    public static let maxInjectTextBytes = 300
    public static let maxStartAppBytes = 255
    public static let maxClipboardBytes = (1 << 18) - 14

    public static let pointerIdMouse: UInt64 = UInt64.max
    public static let pointerIdGenericFinger: UInt64 = UInt64.max - 1

    /// Encodes `SC_CONTROL_MSG_TYPE_INJECT_KEYCODE` (14 bytes).
    public static func injectKeycode(
        action: AndroidKeyEventAction,
        keycode: Int32,
        repeatCount: UInt32 = 0,
        metaState: UInt32 = 0
    ) -> Data {
        var buf = Data(capacity: 14)
        buf.append(ScrcpyV4ControlMessageType.injectKeycode.rawValue)
        buf.append(action.rawValue)
        appendUInt32BE(&buf, UInt32(bitPattern: keycode))
        appendUInt32BE(&buf, repeatCount)
        appendUInt32BE(&buf, metaState)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_INJECT_TEXT` (`1 + 4 + utf8Len`).
    public static func injectText(_ text: String) -> Data {
        let utf8 = truncatedUTF8(text, maxBytes: maxInjectTextBytes)
        var buf = Data(capacity: 5 + utf8.count)
        buf.append(ScrcpyV4ControlMessageType.injectText.rawValue)
        appendUInt32BE(&buf, UInt32(utf8.count))
        buf.append(utf8)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_INJECT_TOUCH_EVENT` (32 bytes).
    public static func injectTouch(
        action: AndroidMotionEventAction,
        pointerId: UInt64,
        x: Int32,
        y: Int32,
        screenWidth: UInt16,
        screenHeight: UInt16,
        pressure: Float = 1.0,
        actionButton: UInt32 = 0,
        buttons: UInt32 = 0
    ) -> Data {
        var buf = Data(capacity: 32)
        buf.append(ScrcpyV4ControlMessageType.injectTouchEvent.rawValue)
        buf.append(action.rawValue)
        appendUInt64BE(&buf, pointerId)
        appendUInt32BE(&buf, UInt32(bitPattern: x))
        appendUInt32BE(&buf, UInt32(bitPattern: y))
        appendUInt16BE(&buf, screenWidth)
        appendUInt16BE(&buf, screenHeight)
        appendUInt16BE(&buf, floatToU16FP(pressure))
        appendUInt32BE(&buf, actionButton)
        appendUInt32BE(&buf, buttons)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_INJECT_SCROLL_EVENT` (21 bytes).
    /// `hScroll` and `vScroll` are in range `[-16, 16]` (normalized to `[-1, 1]` before i16fp conversion).
    public static func injectScroll(
        x: Int32,
        y: Int32,
        screenWidth: UInt16,
        screenHeight: UInt16,
        hScroll: Float,
        vScroll: Float,
        buttons: UInt32 = 0
    ) -> Data {
        var buf = Data(capacity: 21)
        buf.append(ScrcpyV4ControlMessageType.injectScrollEvent.rawValue)
        appendUInt32BE(&buf, UInt32(bitPattern: x))
        appendUInt32BE(&buf, UInt32(bitPattern: y))
        appendUInt16BE(&buf, screenWidth)
        appendUInt16BE(&buf, screenHeight)
        let hNorm = max(-1.0, min(1.0, hScroll / 16.0))
        let vNorm = max(-1.0, min(1.0, vScroll / 16.0))
        appendUInt16BE(&buf, UInt16(bitPattern: floatToI16FP(hNorm)))
        appendUInt16BE(&buf, UInt16(bitPattern: floatToI16FP(vNorm)))
        appendUInt32BE(&buf, buttons)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_BACK_OR_SCREEN_ON` (2 bytes).
    public static func backOrScreenOn(action: AndroidKeyEventAction) -> Data {
        Data([ScrcpyV4ControlMessageType.backOrScreenOn.rawValue, action.rawValue])
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_SET_CLIPBOARD` (`1 + 8 + 1 + 4 + utf8Len`).
    public static func setClipboard(sequence: UInt64 = 0, text: String, paste: Bool) -> Data {
        let utf8 = truncatedUTF8(text, maxBytes: maxClipboardBytes)
        var buf = Data(capacity: 14 + utf8.count)
        buf.append(ScrcpyV4ControlMessageType.setClipboard.rawValue)
        appendUInt64BE(&buf, sequence)
        buf.append(paste ? 1 : 0)
        appendUInt32BE(&buf, UInt32(utf8.count))
        buf.append(utf8)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_ROTATE_DEVICE` (1 byte).
    public static func rotateDevice() -> Data {
        Data([ScrcpyV4ControlMessageType.rotateDevice.rawValue])
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_START_APP` (`1 + 1 + utf8Len`, uses tiny 1-byte length prefix).
    public static func startApp(name: String) -> Data {
        let utf8 = truncatedUTF8(name, maxBytes: maxStartAppBytes)
        var buf = Data(capacity: 2 + utf8.count)
        buf.append(ScrcpyV4ControlMessageType.startApp.rawValue)
        buf.append(UInt8(utf8.count))
        buf.append(utf8)
        return buf
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_RESET_VIDEO` (1 byte).
    public static func resetVideo() -> Data {
        Data([ScrcpyV4ControlMessageType.resetVideo.rawValue])
    }

    /// Encodes `SC_CONTROL_MSG_TYPE_RESIZE_DISPLAY` (5 bytes: `[21, width(2BE), height(2BE)]`).
    public static func resizeDisplay(width: UInt16, height: UInt16) -> Data {
        var buf = Data(capacity: 5)
        buf.append(ScrcpyV4ControlMessageType.resizeDisplay.rawValue)
        appendUInt16BE(&buf, width)
        appendUInt16BE(&buf, height)
        return buf
    }

    // MARK: Fixed-Point & Endian Helpers (matches `util/binary.h`)

    public static func floatToU16FP(_ value: Float) -> UInt16 {
        let clamped = max(0.0, min(1.0, value))
        let u = UInt32(clamped * 65536.0)
        return u >= 0xFFFF ? 0xFFFF : UInt16(u)
    }

    public static func floatToI16FP(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        let i = Int32(clamped * 32768.0)
        if i >= 0x7FFF { return 0x7FFF }
        if i <= -0x8000 { return -0x8000 }
        return Int16(i)
    }

    public static func truncatedUTF8(_ string: String, maxBytes: Int) -> Data {
        let raw = Data(string.utf8)
        if raw.count <= maxBytes {
            return raw
        }
        var end = maxBytes
        // Backtrack over UTF-8 continuation bytes (10xxxxxx) so we never split a codepoint
        while end > 0 && (raw[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return raw.prefix(end)
    }

    @inline(__always)
    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    private static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        appendUInt32BE(&data, UInt32((value >> 32) & 0xFFFF_FFFF))
        appendUInt32BE(&data, UInt32(value & 0xFFFF_FFFF))
    }
}

// MARK: - 6. Annex-B -> AVCC/HVCC NAL Parser & Hardware CMSampleBuffer Assembler

public final class NativeAnnexBVideoAssembler {
    public let codec: ScrcpyV4VideoCodec

    private var h264SPS: Data?
    private var h264PPS: Data?

    private var h265VPS: Data?
    private var h265SPS: Data?
    private var h265PPS: Data?

    public private(set) var formatDescription: CMVideoFormatDescription?

    public init(codec: ScrcpyV4VideoCodec) {
        self.codec = codec
    }

    public func resetForNewSession() {
        h264SPS = nil
        h264PPS = nil
        h265VPS = nil
        h265SPS = nil
        h265PPS = nil
        formatDescription = nil
    }

    /// Splits an Annex-B bitstream (`00 00 01` or `00 00 00 01` start codes) into raw NAL units
    /// without start code prefixes using zero-copy pointer scanning.
    public static func extractAnnexBNALUnits(from data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let count = raw.count
            var starts: [(prefixStart: Int, payloadStart: Int)] = []
            starts.reserveCapacity(6)

            var i = 0
            while i + 2 < count {
                if ptr[i] == 0 && ptr[i + 1] == 0 {
                    if ptr[i + 2] == 1 {
                        starts.append((i, i + 3))
                        i += 3
                        continue
                    } else if i + 3 < count && ptr[i + 2] == 0 && ptr[i + 3] == 1 {
                        starts.append((i, i + 4))
                        i += 4
                        continue
                    }
                }
                i += 1
            }

            if starts.isEmpty {
                return [data]
            }

            var units: [Data] = []
            units.reserveCapacity(starts.count)
            for idx in 0..<starts.count {
                let start = starts[idx].payloadStart
                let end = (idx + 1 < starts.count) ? starts[idx + 1].prefixStart : count
                if end > start {
                    units.append(Data(bytes: ptr.advanced(by: start), count: end - start))
                }
            }
            return units
        }
    }

    /// Converts raw NAL units into AVCC/HVCC length-prefixed format (4-byte big-endian length).
    public static func packLengthPrefixedNALUnits(_ units: [Data]) -> Data {
        let totalBytes = units.reduce(0) { $0 + 4 + $1.count }
        var output = Data(capacity: totalBytes)
        for nal in units where !nal.isEmpty {
            let len = UInt32(nal.count)
            output.append(UInt8((len >> 24) & 0xFF))
            output.append(UInt8((len >> 16) & 0xFF))
            output.append(UInt8((len >> 8) & 0xFF))
            output.append(UInt8(len & 0xFF))
            output.append(nal)
        }
        return output
    }

    /// Ingests a raw scrcpy packet (config or media). Updates `formatDescription` whenever
    /// SPS/PPS (H.264) or VPS/SPS/PPS (H.265) arrive, and returns a ready-to-enqueue
    /// `CMSampleBuffer` for displayable video slice packets.
    public func ingestPacket(
        _ payload: Data,
        ptsUs: UInt64,
        isConfig: Bool,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        let nalUnits = Self.extractAnnexBNALUnits(from: payload)
        guard !nalUnits.isEmpty else { return nil }

        var sliceUnits: [Data] = []
        sliceUnits.reserveCapacity(nalUnits.count)
        var parameterSetsUpdated = false

        switch codec {
        case .h264:
            for nal in nalUnits {
                guard let first = nal.first else { continue }
                let nalType = first & 0x1F
                switch nalType {
                case 7: // SPS
                    if h264SPS != nal {
                        h264SPS = nal
                        parameterSetsUpdated = true
                    }
                case 8: // PPS
                    if h264PPS != nal {
                        h264PPS = nal
                        parameterSetsUpdated = true
                    }
                case 9: // AUD
                    continue
                default:
                    sliceUnits.append(nal)
                }
            }
            if parameterSetsUpdated || formatDescription == nil {
                rebuildH264FormatDescription()
            }

        case .h265:
            for nal in nalUnits {
                guard let first = nal.first else { continue }
                let nalType = (first >> 1) & 0x3F
                switch nalType {
                case 32: // VPS
                    if h265VPS != nal {
                        h265VPS = nal
                        parameterSetsUpdated = true
                    }
                case 33: // SPS
                    if h265SPS != nal {
                        h265SPS = nal
                        parameterSetsUpdated = true
                    }
                case 34: // PPS
                    if h265PPS != nal {
                        h265PPS = nal
                        parameterSetsUpdated = true
                    }
                case 35: // AUD
                    continue
                default:
                    sliceUnits.append(nal)
                }
            }
            if parameterSetsUpdated || formatDescription == nil {
                rebuildH265FormatDescription()
            }
        }

        if isConfig || sliceUnits.isEmpty {
            return nil
        }

        guard let formatDesc = formatDescription else {
            return nil
        }

        let avccData = Self.packLengthPrefixedNALUnits(sliceUnits)
        guard !avccData.isEmpty else { return nil }

        return makeSampleBuffer(
            avccData: avccData,
            formatDescription: formatDesc,
            ptsUs: ptsUs,
            isKeyFrame: isKeyFrame
        )
    }

    private func rebuildH264FormatDescription() {
        guard let sps = h264SPS, let pps = h264PPS else { return }
        var created: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &created
                        )
                    }
                }
            }
        }
        if status == noErr, let created {
            self.formatDescription = created
        }
    }

    private func rebuildH265FormatDescription() {
        guard let vps = h265VPS, let sps = h265SPS, let pps = h265PPS else { return }
        var created: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &created
                            )
                        }
                    }
                }
            }
        }
        if status == noErr, let created {
            self.formatDescription = created
        }
    }

    private func makeSampleBuffer(
        avccData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: UInt64,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        let dataLength = avccData.count
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        let replaceStatus: OSStatus = avccData.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: dataLength
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = dataLength
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isKeyFrame {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        return sampleBuffer
    }
}

// MARK: - 7. Per-Instance Zero-Latency VideoToolbox Hardware Decoder (CVPixelBuffer Output)

/// Decodes H.264 / H.265 `CMSampleBuffer` frames directly into uncompressed `CVPixelBuffer`
/// image sample buffers via an isolated `VTDecompressionSession` (`RealTime = true`).
/// Mirrors the main screen's `ScrcpyRuntime.m` rendering pipeline so `AVSampleBufferDisplayLayer`
/// never stalls on compressed reference frames or PTS jitter.
public final class NativeHardwareVideoDecoder {
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var activeFormatDescription: CMVideoFormatDescription?
    private var waitingForKeyFrame = true
    private var lastErrorResetTime: CFAbsoluteTime = 0
    private let errorResetCooldownSeconds: CFAbsoluteTime = 1.0

    public var onDecodedSampleBuffer: ((CMSampleBuffer) -> Void)?
    /// Reports real per-frame VideoToolbox hardware decode latency in milliseconds.
    public var onDecodeLatencySample: ((Double) -> Void)?
    /// Invoked (rate-limited) when VideoToolbox hits `kVTInvalidSessionErr (-12903)` or
    /// another fatal decode error so the stream requests a fresh IDR keyframe immediately.
    public var onDecodeErrorNeedsReset: (() -> Void)?

    public init() {}

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        let old = session
        session = nil
        activeFormatDescription = nil
        waitingForKeyFrame = true
        lock.unlock()

        if let old {
            VTDecompressionSessionInvalidate(old)
        }
    }

    /// Tears down the hardware session proactively before iOS background suspension
    /// reclaims accelerator contexts (prevents `-12903` black frames on resume).
    public func suspendForBackground() {
        invalidate()
    }

    public func resetForNewSession() {
        invalidate()
    }

    private func handleDecodeFailure(status: OSStatus, notifyReset: Bool) {
        let isInvalidSession = (status == kVTInvalidSessionErr) || (status == kVTVideoDecoderMalfunctionErr)
        var shouldReset = false
        var oldSession: VTDecompressionSession? = nil

        lock.lock()
        if isInvalidSession || status != noErr {
            oldSession = session
            session = nil
            activeFormatDescription = nil
            waitingForKeyFrame = true
        }
        if notifyReset {
            let now = CFAbsoluteTimeGetCurrent()
            if (now - lastErrorResetTime) >= errorResetCooldownSeconds {
                lastErrorResetTime = now
                shouldReset = true
            }
        }
        lock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }
        if shouldReset {
            onDecodeErrorNeedsReset?()
        }
    }

    public func decode(
        compressedSampleBuffer: CMSampleBuffer,
        formatDescription: CMVideoFormatDescription,
        isKeyFrame: Bool
    ) {
        lock.lock()
        let needsRecreate = (session == nil) || !CMFormatDescriptionEqual(activeFormatDescription, otherFormatDescription: formatDescription)
        lock.unlock()

        if needsRecreate {
            recreateSession(for: formatDescription)
        }

        lock.lock()
        if waitingForKeyFrame {
            guard isKeyFrame else {
                lock.unlock()
                return
            }
            waitingForKeyFrame = false
        }
        guard let vtSession = session else {
            lock.unlock()
            return
        }
        lock.unlock()

        let decodeSubmitTime = CFAbsoluteTimeGetCurrent()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            vtSession,
            sampleBuffer: compressedSampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status != noErr {
                self.handleDecodeFailure(status: status, notifyReset: true)
                return
            }
            guard let pixelBuffer = imageBuffer else { return }
            let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - decodeSubmitTime) * 1000.0)
            self.onDecodeLatencySample?(elapsedMs)
            guard let imageSample = Self.wrapPixelBufferForImmediateDisplay(pixelBuffer) else { return }
            self.onDecodedSampleBuffer?(imageSample)
        }

        if decodeStatus != noErr {
            // Immediately invalidate & rebuild on next keyframe, and ask Android encoder for a fresh IDR.
            handleDecodeFailure(status: decodeStatus, notifyReset: true)
        }
    }

    private func recreateSession(for formatDescription: CMVideoFormatDescription) {
        lock.lock()
        let old = session
        session = nil
        activeFormatDescription = nil
        waitingForKeyFrame = true
        lock.unlock()

        if let old {
            VTDecompressionSessionInvalidate(old)
        }

        // Match scrcpy-server SurfaceEncoder's COLOR_RANGE_LIMITED (VideoRange) natively
        // so VideoToolbox performs zero software color-range conversion on every frame.
        let imageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: imageBufferAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else {
            return
        }

        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        lock.lock()
        session = created
        activeFormatDescription = formatDescription
        lock.unlock()
    }

    public static func wrapPixelBufferForImmediateDisplay(_ pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        return sampleBuffer
    }
}

