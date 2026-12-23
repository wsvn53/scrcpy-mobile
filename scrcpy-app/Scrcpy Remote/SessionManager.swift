//
//  SessionManager.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/14/24.
//

import KeychainSwift
import Foundation
import Security

// VNC压缩等级枚举
enum VNCCompressionLevel: String, Codable, CaseIterable {
    case none = "none"
    case standard = "standard"
    case maximum = "maximum"
    
    var displayName: String {
        switch self {
        case .none:
            return NSLocalizedString("VNC Compression None", comment: "VNC compression level option")
        case .standard:
            return NSLocalizedString("VNC Compression Standard", comment: "VNC compression level option")
        case .maximum:
            return NSLocalizedString("VNC Compression Maximum", comment: "VNC compression level option")
        }
    }
    
    var compressionValue: Int {
        switch self {
        case .none:
            return 0
        case .standard:
            return 6
        case .maximum:
            return 9
        }
    }
}

// VNC质量等级枚举
enum VNCQualityLevel: String, Codable, CaseIterable {
    case lowest = "lowest"      // rfbEncodingQualityLevel0
    case low = "low"           // rfbEncodingQualityLevel2
    case standard = "standard"  // rfbEncodingQualityLevel5
    case high = "high"         // rfbEncodingQualityLevel7
    case highest = "highest"    // rfbEncodingQualityLevel9
    
    var displayName: String {
        switch self {
        case .lowest:
            return NSLocalizedString("VNC Quality Lowest", comment: "VNC quality level option")
        case .low:
            return NSLocalizedString("VNC Quality Low", comment: "VNC quality level option")
        case .standard:
            return NSLocalizedString("VNC Quality Standard", comment: "VNC quality level option")
        case .high:
            return NSLocalizedString("VNC Quality High", comment: "VNC quality level option")
        case .highest:
            return NSLocalizedString("VNC Quality Highest", comment: "VNC quality level option")
        }
    }
    
    var qualityValue: Int {
        switch self {
        case .lowest:
            return 0
        case .low:
            return 2
        case .standard:
            return 5
        case .high:
            return 7
        case .highest:
            return 9
        }
    }
}

// VNC Session Model can be saved to AppStorage
struct VNCSessionOptions: Codable, Identifiable {
    var id = UUID()
    var vncUser: String = ""
    var vncPassword: String = ""
    var compressionLevel: VNCCompressionLevel = .standard
    var qualityLevel: VNCQualityLevel = .standard

    // VNC Audio Streaming Options
    var enableAudio: Bool = false
    var audioPort: String = ""  // Empty means default 4901
    var audioBufferMs: Int = 100  // Audio buffer time in milliseconds

    init() { }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.vncUser = try container.decodeIfPresent(String.self, forKey: .vncUser) ?? ""
        self.vncPassword = try container.decodeIfPresent(String.self, forKey: .vncPassword) ?? ""
        self.compressionLevel = try container.decodeIfPresent(VNCCompressionLevel.self, forKey: .compressionLevel) ?? .standard
        self.qualityLevel = try container.decodeIfPresent(VNCQualityLevel.self, forKey: .qualityLevel) ?? .standard
        self.enableAudio = try container.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? false
        self.audioPort = try container.decodeIfPresent(String.self, forKey: .audioPort) ?? ""
        self.audioBufferMs = try container.decodeIfPresent(Int.self, forKey: .audioBufferMs) ?? 100
    }
}

// Video Codec Enum for ADB Session
enum ADBVideoCodec: String, Codable, CaseIterable {
    case h264 = "h264"
    case h265 = "h265"

    var displayName: String {
        switch self {
        case .h264:
            return "H.264（延迟最短 · 通用稳定）"
        case .h265:
            return "H.265 / HEVC（同码率画质更高 · 均衡推荐）"
        }
    }
}

/// Annotates and ranks Android MediaCodec video encoders with human-readable Chinese
/// quality / latency / hardware-vs-software labels.
struct ADBVideoEncoderAnnotation: Equatable {
    let label: String
    let isSoftware: Bool
    let sortRank: Int

    static let defaultOptionLabel = "默认编码器（自动优先系统硬件编码）"

    static func describe(encoderName: String, mediaType: String = "") -> ADBVideoEncoderAnnotation {
        let trimmed = encoderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ADBVideoEncoderAnnotation(label: defaultOptionLabel, isSoftware: false, sortRank: 0)
        }

        let lower = trimmed.lowercased()
        let mediaLower = mediaType.lowercased()

        // Software encoders (always ranked last)
        if lower.hasPrefix("c2.android.") || lower.hasPrefix("c2.google.") || lower.hasPrefix("omx.google.") {
            return ADBVideoEncoderAnnotation(
                label: "软件编码 · 延迟高/耗电（不推荐）",
                isSoftware: true,
                sortRank: 300
            )
        }

        // Hardware constant-quality HEVC / CQ encoders
        if lower.contains(".hevc.encoder.cq") || lower.hasSuffix(".cq") {
            return ADBVideoEncoderAnnotation(
                label: "硬件编码 · 画质最高（恒定质量，码率波动较大）",
                isSoftware: false,
                sortRank: 120
            )
        }

        // Hardware HEVC encoders (non-CQ)
        if lower.contains("hevc") || lower.contains("h265") || mediaLower.contains("hevc") {
            return ADBVideoEncoderAnnotation(
                label: "硬件编码 · 画质与延迟均衡",
                isSoftware: false,
                sortRank: 100
            )
        }

        // Hardware AVC / H.264 encoders
        if lower.contains("avc") || lower.contains("h264") || mediaLower.contains("avc") {
            return ADBVideoEncoderAnnotation(
                label: "硬件编码 · 延迟最短",
                isSoftware: false,
                sortRank: 90
            )
        }

        // Other hardware video encoders (VP8/VP9/AV1, etc.)
        return ADBVideoEncoderAnnotation(
            label: "硬件编码 · 其他视频格式",
            isSoftware: false,
            sortRank: 150
        )
    }
}

// Audio Codec Enum for ADB Session
enum ADBAudioCodec: String, Codable, CaseIterable {
    case opus = "opus"
    case aac = "aac"
    case flac = "flac"
    case raw = "raw"

    var supportsBitRate: Bool {
        switch self {
        case .opus, .aac:
            return true
        case .flac, .raw:
            return false
        }
    }
}

// Audio Bit Rate Enum for ADB Session (--audio-bit-rate, applies to opus / aac)
enum ADBAudioBitRate: String, Codable, CaseIterable, Identifiable {
    case k128 = "128K"
    case k192 = "192K"
    case k256 = "256K"
    case k320 = "320K"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .k128:
            return NSLocalizedString("128K (Default)", comment: "Audio bit rate option")
        case .k192:
            return "192K"
        case .k256:
            return "256K"
        case .k320:
            return "320K"
        }
    }
}

// Audio Buffer Enum for ADB Session (--audio-buffer, in milliseconds)
enum ADBAudioBuffer: String, Codable, CaseIterable, Identifiable {
    case ms50 = "50"
    case ms100 = "100"
    case ms150 = "150"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ms50:
            return NSLocalizedString("50ms (Low Latency)", comment: "Audio buffer option")
        case .ms100:
            return NSLocalizedString("100ms (Balanced)", comment: "Audio buffer option")
        case .ms150:
            return NSLocalizedString("150ms (Smooth)", comment: "Audio buffer option")
        }
    }
}

// ADB Session Model can be saved to AppStorage
struct ADBSessionOptions: Codable, Identifiable {
    var id = UUID()
    var maxScreenSize: String = ""
    var bitRate: String = ""
    var videoCodec: ADBVideoCodec = .h264
    var videoEncoder: String = ""
    var audioCodec: ADBAudioCodec = .opus
    var audioEncoder: String = ""
    var audioBitRate: String = ADBAudioBitRate.k128.rawValue
    var audioBuffer: String = ADBAudioBuffer.ms150.rawValue
    var maxFPS: String = "60"
    var enableAudio: Bool = false
    var enableClipboardSync: Bool = true
    var volumeScale: Double = 1.0
    
    // 新虚拟显示器 / 虚拟桌面（DeX 模式）选项
    var startNewDisplay: Bool = false
    var displayWidth: String = ""
    var displayHeight: String = ""
    var displayDPI: String = "220"
    var virtualDisplayAutoFitWindow: Bool = true
    var virtualDisplayDPIPreset: String = VirtualDisplayDPIMode.autoTablet.rawValue
    var virtualDisplayKeepContent: Bool = true
    var virtualDisplayLocalIME: Bool = true
    var virtualDisplayStartApp: String = ""

    // Existing display selection (foldable / external secondary screens).
    // Empty = default (display 0). Mapped to scrcpy's --display-id, which
    // determines BOTH the captured video stream and the display that touch
    // events are injected into.
    var displayId: String = ""
    
    // 连接后关闭远程屏幕选项
    var turnScreenOff: Bool = true
    
    // 保持远程设备唤醒选项
    var stayAwake: Bool = false
    
    // 断开连接后关闭远程屏幕选项
    var powerOffOnClose: Bool = false

    // 断开连接后不清理选项（保持屏幕状态）
    var noCleanup: Bool = false

    // 强制 ADB 转发连接选项
    var forceAdbForward: Bool = false
    
    // 自定义标志字典，用于支持额外的 scrcpy 参数
    var customFlags: [String: String] = [:]
    
    // 硬件解码选项，默认启用
    var enableHardwareDecoding: Bool = true

    // 跟随远程设备方向变化选项，默认禁用
    var followRemoteOrientation: Bool = false

    init() { }
    
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Decode with default values for backward compatibility
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.maxScreenSize = try container.decodeIfPresent(String.self, forKey: .maxScreenSize) ?? ""
        self.bitRate = try container.decodeIfPresent(String.self, forKey: .bitRate) ?? ""
        self.videoEncoder = try container.decodeIfPresent(String.self, forKey: .videoEncoder) ?? ""
        self.audioCodec = try container.decodeIfPresent(ADBAudioCodec.self, forKey: .audioCodec) ?? .opus
        self.audioEncoder = try container.decodeIfPresent(String.self, forKey: .audioEncoder) ?? ""
        self.audioBitRate = try container.decodeIfPresent(String.self, forKey: .audioBitRate) ?? ADBAudioBitRate.k128.rawValue
        self.audioBuffer = try container.decodeIfPresent(String.self, forKey: .audioBuffer) ?? ADBAudioBuffer.ms150.rawValue
        self.maxFPS = try container.decodeIfPresent(String.self, forKey: .maxFPS) ?? "60"
        self.enableAudio = try container.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? false
        self.videoCodec = try container.decodeIfPresent(ADBVideoCodec.self, forKey: .videoCodec) ?? .h264
        self.enableClipboardSync = try container.decodeIfPresent(Bool.self, forKey: .enableClipboardSync) ?? true
        self.volumeScale = try container.decodeIfPresent(Double.self, forKey: .volumeScale) ?? 1.0
        
        // 解码新虚拟显示器 / 虚拟桌面（DeX 模式）选项
        self.startNewDisplay = try container.decodeIfPresent(Bool.self, forKey: .startNewDisplay) ?? false
        self.displayWidth = try container.decodeIfPresent(String.self, forKey: .displayWidth) ?? ""
        self.displayHeight = try container.decodeIfPresent(String.self, forKey: .displayHeight) ?? ""
        self.displayDPI = try container.decodeIfPresent(String.self, forKey: .displayDPI) ?? "220"
        self.virtualDisplayAutoFitWindow = try container.decodeIfPresent(Bool.self, forKey: .virtualDisplayAutoFitWindow) ?? true
        self.virtualDisplayDPIPreset = try container.decodeIfPresent(String.self, forKey: .virtualDisplayDPIPreset) ?? VirtualDisplayDPIMode.autoTablet.rawValue
        self.virtualDisplayKeepContent = try container.decodeIfPresent(Bool.self, forKey: .virtualDisplayKeepContent) ?? true
        self.virtualDisplayLocalIME = try container.decodeIfPresent(Bool.self, forKey: .virtualDisplayLocalIME) ?? true
        self.virtualDisplayStartApp = try container.decodeIfPresent(String.self, forKey: .virtualDisplayStartApp) ?? ""

        // 解码已存在显示器 ID 选项（折叠屏/副屏），默认为空（主屏 0）
        self.displayId = try container.decodeIfPresent(String.self, forKey: .displayId) ?? ""
        
        // 解码连接后关闭远程屏幕选项，默认为 true
        self.turnScreenOff = try container.decodeIfPresent(Bool.self, forKey: .turnScreenOff) ?? true
        
        // 解码保持远程设备唤醒选项，默认为 false
        self.stayAwake = try container.decodeIfPresent(Bool.self, forKey: .stayAwake) ?? false
        
        // 解码断开连接后关闭远程屏幕选项，默认为 true
        self.powerOffOnClose = try container.decodeIfPresent(Bool.self, forKey: .powerOffOnClose) ?? true

        // 解码断开连接后不清理选项，默认为 false
        self.noCleanup = try container.decodeIfPresent(Bool.self, forKey: .noCleanup) ?? false

        // 解码强制 ADB 转发连接选项，默认为 false
        self.forceAdbForward = try container.decodeIfPresent(Bool.self, forKey: .forceAdbForward) ?? false
        
        // 解码自定义标志，默认为空字典
        self.customFlags = try container.decodeIfPresent([String: String].self, forKey: .customFlags) ?? [:]
        
        // 解码硬件解码选项，默认为 true
        self.enableHardwareDecoding = try container.decodeIfPresent(Bool.self, forKey: .enableHardwareDecoding) ?? true

        // 解码跟随远程设备方向变化选项，默认为 false
        self.followRemoteOrientation = try container.decodeIfPresent(Bool.self, forKey: .followRemoteOrientation) ?? false
    }
}

// Enum for device types
enum SessionDeviceType: String, Codable, CaseIterable {
    case vnc = "vnc"
    case adb = "adb"
    
    // Objective-C compatible integer representation
    var intValue: Int {
        switch self {
        case .vnc: return 0
        case .adb: return 1
        }
    }
    
    // Create from integer value (for Objective-C bridge)
    init?(intValue: Int) {
        switch intValue {
        case 0: self = .vnc
        case 1: self = .adb
        default: return nil
        }
    }
}

// A ScrcpySession Model can be saved to AppStorage
@objc class ScrcpySessionModel: NSObject, Codable, Identifiable {
    @objc var id = UUID()
    @objc var deviceId = UUID()
    @objc var host: String
    @objc var port: String
    @objc var sessionName: String = ""
    @objc var useTailscale: Bool = false
    /// Automatically discovered device metadata (manufacturer, model, market name, device name).
    var deviceIdentity: DeviceIdentity? = nil
    /// Timestamp of the most recent successful connection.
    var lastConnectedAt: Date? = nil
    /// Explicit flag recording whether the user manually customized `sessionName`.
    /// `nil` for legacy sessions decoded before this field existed.
    var hasCustomSessionName: Bool? = nil
    /// Origin tag for automatically discovered or QR-paired sessions
    /// (e.g. `"mdns_tls"`, `"mdns_legacy"`, `"lan_5555"`, `"qr_paired"`). `nil` for manually added sessions.
    var discoverySource: String? = nil
    /// Bonjour/mDNS service name associated with an auto-discovered wireless ADB session,
    /// used to smoothly track dynamic port changes without duplicating cards.
    var discoveryServiceName: String? = nil
    /// Optional user-assigned folder / group name for organizing devices on the home screen.
    var groupName: String? = nil
    /// Stable device-level identifier (e.g. `serial:<hw>`, `guid:<id>`, `aid:<android_id>`)
    /// so the same physical phone shares one card and configuration across IP / port changes.
    var deviceCanonicalKey: String? = nil
    /// Recent endpoints (`host:port`) observed for this physical device (newest first, capped at 8).
    var knownEndpoints: [String]? = nil

    var normalizedGroupName: String? {
        let trimmed = (groupName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var effectiveCanonicalDeviceKey: String? {
        if let explicit = deviceCanonicalKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit.lowercased()
        }
        if let fromIdentity = deviceIdentity?.canonicalDeviceKey {
            return fromIdentity
        }
        if let fromService = DeviceIdentityResolver.extractADBGUIDSerial(from: discoveryServiceName) {
            return "serial:\(fromService.lowercased())"
        }
        return nil
    }

    var normalizedKnownEndpoints: [String] {
        var result: [String] = []
        var seen = Set<String>()
        let current = "\(hostReal):\(port)".trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostReal.isEmpty && !port.isEmpty && current != ":" {
            result.append(current)
            seen.insert(current.lowercased())
        }
        for ep in (knownEndpoints ?? []) {
            let trimmed = ep.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != ":" else { continue }
            let lower = trimmed.lowercased()
            if !seen.contains(lower) {
                seen.insert(lower)
                result.append(trimmed)
            }
        }
        return Array(result.prefix(8))
    }

    /// Updates active endpoint while recording the previous/new endpoints for multi-IP continuity.
    func recordEndpoint(host newHost: String, port newPort: String) {
        let cleanHost = newHost
            .replacingOccurrences(of: "adb://", with: "")
            .replacingOccurrences(of: "vnc://", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = newPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanPort.isEmpty else { return }

        var history = normalizedKnownEndpoints
        let prefix = deviceType == .vnc ? "vnc://" : "adb://"
        self.host = "\(prefix)\(cleanHost)"
        self.port = cleanPort

        let active = "\(cleanHost):\(cleanPort)"
        history.removeAll { $0.lowercased() == active.lowercased() }
        history.insert(active, at: 0)
        self.knownEndpoints = Array(history.prefix(8))
    }

    func isSamePhysicalDevice(as otherCanonicalKey: String?) -> Bool {
        guard let mine = effectiveCanonicalDeviceKey,
              let theirs = otherCanonicalKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !theirs.isEmpty else {
            return false
        }
        return mine == theirs
    }

    /// True if this session was added via mDNS auto-discovery, LAN 5555 scan, or QR pairing.
    var isAutoDiscovered: Bool {
        guard let source = discoverySource, !source.isEmpty else { return false }
        return true
    }

    /// True if this session tracks an Android 11+ wireless debugging random-port endpoint.
    var isWirelessDebuggingAutoSession: Bool {
        discoverySource == "mdns_tls" || discoverySource == "qr_paired"
    }
    
    var hostReal: String {
        get {
            // Strip vnc:// and adb://
            return host.replacingOccurrences(of: "vnc://", with: "").replacingOccurrences(of: "adb://", with: "")
        }
    }

    /// Effective device identity combining persisted probe data with conservative offline hostname inference.
    var effectiveIdentity: DeviceIdentity? {
        if let identity = deviceIdentity, !identity.isEmpty {
            return identity
        }
        return DeviceIdentityResolver.inferFromHost(host, deviceType: deviceType)
    }

    /// True if the user explicitly set a custom session title that should never be overwritten.
    var isCustomNamed: Bool {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let explicit = hasCustomSessionName {
            return explicit
        }
        let defaultHostPort = "\(hostReal):\(port)"
        if trimmed == defaultHostPort || trimmed == hostReal || trimmed == host {
            return false
        }
        return true
    }

    /// Primary display title for UI:
    /// 1. User's custom session name (always respected)
    /// 2. Auto-discovered device name / market model name
    /// 3. Fallback `host:port`
    var displayTitle: String {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        if isCustomNamed {
            return trimmed
        }
        if let autoTitle = effectiveIdentity?.preferredAutoTitle, !autoTitle.isEmpty {
            return autoTitle
        }
        if !trimmed.isEmpty {
            return trimmed
        }
        return "\(hostReal):\(port)"
    }

    /// Brand visual profile (accent color, icon, localized brand display name).
    var brandProfile: DeviceBrandProfile {
        DeviceIdentityResolver.brandProfile(
            for: effectiveIdentity?.resolvedManufacturer,
            deviceType: deviceType
        )
    }

    // Objective-C compatible accessor for hostReal
    @objc var hostRealValue: String {
        return hostReal
    }

    var deviceType: SessionDeviceType {
        get {
            // If host has explicit scheme prefix, use it
            if host.starts(with: "vnc://") {
                return .vnc
            }
            if host.starts(with: "adb://") {
                return .adb
            }

            // Auto-detect based on port number
            if let portNumber = Int(port) {
                // VNC ports: < 5555, 590x (5900-5909), 1590x (15900-15909), or 2590x (25900-25909)
                if portNumber < 5555 ||
                   (portNumber >= 5900 && portNumber <= 5909) ||
                   (portNumber >= 15900 && portNumber <= 15909) ||
                   (portNumber >= 25900 && portNumber <= 25909) {
                    return .vnc
                }
                // All other ports default to ADB
                return .adb
            }

            // Default fallback to VNC if port is not a valid number
            return .vnc
        }
    }

    // Objective-C compatible accessor for device type
    @objc var deviceTypeIntValue: Int {
        return deviceType.intValue
    }

    var vncOptions: VNCSessionOptions = VNCSessionOptions()
    var adbOptions: ADBSessionOptions = ADBSessionOptions()
    
    override init() {
        host = ""
        port = ""
        sessionName = ""
        useTailscale = false
        vncOptions = VNCSessionOptions()
        adbOptions = ADBSessionOptions()
        super.init()
    }
    
    init(host: String, port: String) {
        self.host = host
        self.port = port
        self.sessionName = ""
        self.useTailscale = false
        self.vncOptions = VNCSessionOptions()
        self.adbOptions = ADBSessionOptions()
        super.init()
    }
    
    init(host: String, port: String, sessionName: String = "") {
        self.host = host
        self.port = port
        self.sessionName = sessionName
        self.useTailscale = false
        self.vncOptions = VNCSessionOptions()
        self.adbOptions = ADBSessionOptions()
        super.init()
    }
    
    // Custom decoder for backward compatibility
    required init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Decode required fields
        self.id = try container.decode(UUID.self, forKey: .id)
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(String.self, forKey: .port)
        
        // Decode optional fields with default values for backward compatibility
        // For backward compatibility: if deviceId is not present, use the existing id as deviceId
        self.deviceId = try container.decodeIfPresent(UUID.self, forKey: .deviceId) ?? self.id
        self.sessionName = try container.decodeIfPresent(String.self, forKey: .sessionName) ?? ""
        self.useTailscale = try container.decodeIfPresent(Bool.self, forKey: .useTailscale) ?? false
        self.deviceIdentity = try container.decodeIfPresent(DeviceIdentity.self, forKey: .deviceIdentity)
        self.lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        self.hasCustomSessionName = try container.decodeIfPresent(Bool.self, forKey: .hasCustomSessionName)
        self.discoverySource = try container.decodeIfPresent(String.self, forKey: .discoverySource)
        self.discoveryServiceName = try container.decodeIfPresent(String.self, forKey: .discoveryServiceName)
        self.groupName = try container.decodeIfPresent(String.self, forKey: .groupName)
        self.deviceCanonicalKey = try container.decodeIfPresent(String.self, forKey: .deviceCanonicalKey)
        self.knownEndpoints = try container.decodeIfPresent([String].self, forKey: .knownEndpoints)
        
        // Decode nested objects with error handling
        do {
            self.vncOptions = try container.decode(VNCSessionOptions.self, forKey: .vncOptions)
        } catch {
            self.vncOptions = VNCSessionOptions()
        }
        
        do {
            self.adbOptions = try container.decode(ADBSessionOptions.self, forKey: .adbOptions)
        } catch {
            self.adbOptions = ADBSessionOptions()
        }
        
        super.init()
    }
    
    func toDict() -> [String: Any] {
        do {
            let jsonData = try JSONEncoder().encode(self)
            guard var dictionary = try JSONSerialization.jsonObject(with: jsonData, options: .allowFragments) as? [String: Any] else {
                return [:]
            }
            dictionary["hostReal"] = hostReal
            dictionary["deviceType"] = deviceType.rawValue
            dictionary["deviceId"] = deviceId.uuidString
            return dictionary
        } catch {
            print("Error encoding or serializing: \(error)")
            return [:]
        }
    }
}

enum SessionListSortOrder: String, CaseIterable, Identifiable {
    case custom
    case recentConnected
    case nameAscending
    case nameDescending
    case adbFirst
    case addressAscending

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .custom:
            return NSLocalizedString("Custom Order", comment: "Session list sort order")
        case .recentConnected:
            return NSLocalizedString("Recently Connected", comment: "Session list sort order")
        case .nameAscending:
            return NSLocalizedString("Name (A–Z)", comment: "Session list sort order")
        case .nameDescending:
            return NSLocalizedString("Name (Z–A)", comment: "Session list sort order")
        case .adbFirst:
            return NSLocalizedString("Protocol (ADB First)", comment: "Session list sort order")
        case .addressAscending:
            return NSLocalizedString("Host Address", comment: "Session list sort order")
        }
    }

    var shortBadgeTitle: String {
        switch self {
        case .custom:
            return NSLocalizedString("Custom", comment: "Short sort pill label")
        case .recentConnected:
            return NSLocalizedString("Recent", comment: "Short sort pill label")
        case .nameAscending:
            return "A–Z"
        case .nameDescending:
            return "Z–A"
        case .adbFirst:
            return "ADB"
        case .addressAscending:
            return NSLocalizedString("Host", comment: "Short sort pill label")
        }
    }

    var symbolName: String {
        switch self {
        case .custom: return "line.3.horizontal"
        case .recentConnected: return "clock.arrow.circlepath"
        case .nameAscending: return "textformat.abc"
        case .nameDescending: return "textformat.abc"
        case .adbFirst: return "smartphone"
        case .addressAscending: return "network"
        }
    }
}

enum SessionListGroupingMode: String, CaseIterable, Identifiable {
    case none
    case customGroup
    case protocolType
    case manufacturer

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .none:
            return NSLocalizedString("No Grouping", comment: "Session grouping mode")
        case .customGroup:
            return NSLocalizedString("Custom Groups", comment: "Session grouping mode")
        case .protocolType:
            return NSLocalizedString("By Protocol (ADB / VNC)", comment: "Session grouping mode")
        case .manufacturer:
            return NSLocalizedString("By Brand", comment: "Session grouping mode")
        }
    }

    var shortBadgeTitle: String {
        switch self {
        case .none:
            return NSLocalizedString("Group", comment: "Short group button label")
        case .customGroup:
            return NSLocalizedString("Groups", comment: "Short active custom group label")
        case .protocolType:
            return NSLocalizedString("Protocol", comment: "Short active protocol group label")
        case .manufacturer:
            return NSLocalizedString("Brand", comment: "Short active brand group label")
        }
    }

    var symbolName: String {
        switch self {
        case .none: return "rectangle.grid.2x2"
        case .customGroup: return "folder"
        case .protocolType: return "cable.connector.horizontal"
        case .manufacturer: return "building.2"
        }
    }
}

struct SessionGroupSection: Identifiable {
    let id: String
    let title: String
    let symbolName: String
    let isCustomGroup: Bool
    let isUngroupedBucket: Bool
    let sessions: [ScrcpySession]
}

final class SessionListPreferencesStore: ObservableObject {
    static let shared = SessionListPreferencesStore()

    private let sortModeKey = "sessions.list.sort_mode"
    private let groupingModeKey = "sessions.list.grouping_mode"
    private let customGroupOrderKey = "sessions.list.custom_group_order"
    private let collapsedGroupIDsKey = "sessions.list.collapsed_group_ids"

    @Published var sortOrder: SessionListSortOrder {
        didSet { UserDefaults.standard.set(sortOrder.rawValue, forKey: sortModeKey) }
    }

    @Published var groupingMode: SessionListGroupingMode {
        didSet { UserDefaults.standard.set(groupingMode.rawValue, forKey: groupingModeKey) }
    }

    @Published var customGroupOrder: [String] {
        didSet { UserDefaults.standard.set(customGroupOrder, forKey: customGroupOrderKey) }
    }

    @Published var collapsedGroupIDs: Set<String> {
        didSet { UserDefaults.standard.set(Array(collapsedGroupIDs), forKey: collapsedGroupIDsKey) }
    }

    private init() {
        let savedSort = UserDefaults.standard.string(forKey: sortModeKey)
        self.sortOrder = savedSort.flatMap(SessionListSortOrder.init(rawValue:)) ?? .custom

        let savedGroup = UserDefaults.standard.string(forKey: groupingModeKey)
        self.groupingMode = savedGroup.flatMap(SessionListGroupingMode.init(rawValue:)) ?? .none

        self.customGroupOrder = UserDefaults.standard.stringArray(forKey: customGroupOrderKey) ?? []
        self.collapsedGroupIDs = Set(UserDefaults.standard.stringArray(forKey: collapsedGroupIDsKey) ?? [])
    }

    func toggleCollapsed(groupID: String) {
        if collapsedGroupIDs.contains(groupID) {
            collapsedGroupIDs.remove(groupID)
        } else {
            collapsedGroupIDs.insert(groupID)
        }
    }

    func registerCustomGroupIfNeeded(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !customGroupOrder.contains(trimmed) else { return }
        customGroupOrder.append(trimmed)
    }

    func renameCustomGroup(from oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = customGroupOrder.firstIndex(of: oldName) {
            if customGroupOrder.contains(trimmed) {
                customGroupOrder.remove(at: idx)
            } else {
                customGroupOrder[idx] = trimmed
            }
        } else {
            registerCustomGroupIfNeeded(trimmed)
        }
        let oldID = "custom:\(oldName)"
        let newID = "custom:\(trimmed)"
        if collapsedGroupIDs.remove(oldID) != nil {
            collapsedGroupIDs.insert(newID)
        }
    }

    func removeCustomGroup(_ name: String) {
        customGroupOrder.removeAll { $0 == name }
        collapsedGroupIDs.remove("custom:\(name)")
    }

    func moveCustomGroup(_ name: String, by delta: Int, activeGroupNames: [String]) {
        // Sync order with all currently active custom groups first
        var merged = customGroupOrder.filter { activeGroupNames.contains($0) }
        for g in activeGroupNames where !merged.contains(g) {
            merged.append(g)
        }
        guard let fromIdx = merged.firstIndex(of: name) else { return }
        let targetIdx = max(0, min(merged.count - 1, fromIdx + delta))
        guard targetIdx != fromIdx else { return }
        let item = merged.remove(at: fromIdx)
        merged.insert(item, at: targetIdx)
        customGroupOrder = merged
    }
}

enum SessionListOperations {
    /// Returns a new array removing all sessions whose IDs are in `ids`.
    static func removing(ids: Set<UUID>, from sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        guard !ids.isEmpty else { return sessions }
        return sessions.filter { !ids.contains($0.id) }
    }

    /// Assigns (or clears when nil/empty) `groupName` on all sessions matching `ids`.
    static func assigningGroup(_ groupName: String?, to ids: Set<UUID>, in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        guard !ids.isEmpty else { return sessions }
        let trimmed = (groupName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        for s in sessions where ids.contains(s.id) {
            s.groupName = normalized
        }
        return sessions
    }

    /// Renames a custom group across all sessions.
    static func renamingGroup(from oldName: String, to newName: String, in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sessions }
        for s in sessions where s.normalizedGroupName == oldName {
            s.groupName = trimmed
        }
        return sessions
    }

    /// Clears a custom group name from all sessions belonging to it (devices remain intact).
    static func clearingGroup(_ groupName: String, in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        for s in sessions where s.normalizedGroupName == groupName {
            s.groupName = nil
        }
        return sessions
    }

    /// Returns all unique non-empty custom group names ordered by `preferredOrder` then alphabetical.
    static func availableCustomGroups(in sessions: [ScrcpySessionModel], preferredOrder: [String] = []) -> [String] {
        let activeSet = Set(sessions.compactMap(\.normalizedGroupName))
        var ordered: [String] = []
        for g in preferredOrder where activeSet.contains(g) && !ordered.contains(g) {
            ordered.append(g)
        }
        for g in activeSet.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) where !ordered.contains(g) {
            ordered.append(g)
        }
        return ordered
    }

    /// Moves the session with `sourceId` to the position of `targetId`.
    static func moving(sourceId: UUID, toTargetId targetId: UUID, in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        guard sourceId != targetId,
              let fromIdx = sessions.firstIndex(where: { $0.id == sourceId }),
              let toIdx = sessions.firstIndex(where: { $0.id == targetId }) else {
            return sessions
        }
        var updated = sessions
        let item = updated.remove(at: fromIdx)
        updated.insert(item, at: toIdx)
        return updated
    }

    /// Moves the session with `id` by `delta` (-1 = earlier, +1 = later, Int.min = top).
    static func moving(id: UUID, by delta: Int, in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        guard let fromIdx = sessions.firstIndex(where: { $0.id == id }) else { return sessions }
        let targetIdx: Int
        if delta == Int.min {
            targetIdx = 0
        } else {
            targetIdx = max(0, min(sessions.count - 1, fromIdx + delta))
        }
        guard targetIdx != fromIdx else { return sessions }
        var updated = sessions
        let item = updated.remove(at: fromIdx)
        updated.insert(item, at: targetIdx)
        return updated
    }

    /// Reorders `sessions` according to `orderedIds` (preserving any unlisted items at the end).
    static func reordering(by orderedIds: [UUID], in sessions: [ScrcpySessionModel]) -> [ScrcpySessionModel] {
        let lookup = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var result: [ScrcpySessionModel] = []
        var placed = Set<UUID>()
        for id in orderedIds {
            if let model = lookup[id], placed.insert(id).inserted {
                result.append(model)
            }
        }
        for model in sessions where !placed.contains(model.id) {
            result.append(model)
        }
        return result
    }

    /// Sorts sessions using the chosen sort order (`.custom` preserves saved manual order).
    static func sorted(_ sessions: [ScrcpySessionModel], by order: SessionListSortOrder) -> [ScrcpySessionModel] {
        guard order != .custom else { return sessions }
        return sessions.sorted { lhs, rhs in
            switch order {
            case .custom:
                return false
            case .nameAscending:
                let cmp = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
                return cmp == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : cmp == .orderedAscending
            case .nameDescending:
                let cmp = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
                return cmp == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : cmp == .orderedDescending
            case .recentConnected:
                let lDate = lhs.lastConnectedAt ?? .distantPast
                let rDate = rhs.lastConnectedAt ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
            case .adbFirst:
                if lhs.deviceType != rhs.deviceType {
                    return lhs.deviceType == .adb
                }
                return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
            case .addressAscending:
                let lAddr = "\(lhs.hostReal):\(lhs.port)"
                let rAddr = "\(rhs.hostReal):\(rhs.port)"
                let cmp = lAddr.localizedStandardCompare(rAddr)
                return cmp == .orderedSame ? lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending : cmp == .orderedAscending
            }
        }
    }

    /// Groups already-sorted sessions into ordered sections according to `groupingMode`.
    static func groupedSections(
        sessions: [ScrcpySession],
        groupingMode: SessionListGroupingMode,
        customGroupOrder: [String] = []
    ) -> [SessionGroupSection] {
        switch groupingMode {
        case .none:
            return [
                SessionGroupSection(
                    id: "all",
                    title: "",
                    symbolName: "rectangle.grid.2x2",
                    isCustomGroup: false,
                    isUngroupedBucket: false,
                    sessions: sessions
                )
            ]

        case .customGroup:
            var buckets: [String: [ScrcpySession]] = [:]
            var ungrouped: [ScrcpySession] = []
            for s in sessions {
                if let g = s.sessionModel.normalizedGroupName {
                    buckets[g, default: []].append(s)
                } else {
                    ungrouped.append(s)
                }
            }
            let orderedNames = availableCustomGroups(
                in: sessions.map(\.sessionModel),
                preferredOrder: customGroupOrder
            )
            var result: [SessionGroupSection] = orderedNames.compactMap { name in
                guard let items = buckets[name], !items.isEmpty else { return nil }
                return SessionGroupSection(
                    id: "custom:\(name)",
                    title: name,
                    symbolName: "folder.fill",
                    isCustomGroup: true,
                    isUngroupedBucket: false,
                    sessions: items
                )
            }
            if !ungrouped.isEmpty {
                result.append(
                    SessionGroupSection(
                        id: "custom:__ungrouped__",
                        title: NSLocalizedString("Ungrouped", comment: "Ungrouped devices section title"),
                        symbolName: "tray",
                        isCustomGroup: false,
                        isUngroupedBucket: true,
                        sessions: ungrouped
                    )
                )
            }
            return result

        case .protocolType:
            let adb = sessions.filter { $0.sessionModel.deviceType == .adb }
            let vnc = sessions.filter { $0.sessionModel.deviceType == .vnc }
            var result: [SessionGroupSection] = []
            if !adb.isEmpty {
                result.append(SessionGroupSection(
                    id: "proto:adb",
                    title: NSLocalizedString("ADB Devices", comment: "ADB group section header"),
                    symbolName: "smartphone",
                    isCustomGroup: false,
                    isUngroupedBucket: false,
                    sessions: adb
                ))
            }
            if !vnc.isEmpty {
                result.append(SessionGroupSection(
                    id: "proto:vnc",
                    title: NSLocalizedString("VNC Devices", comment: "VNC group section header"),
                    symbolName: "desktopcomputer",
                    isCustomGroup: false,
                    isUngroupedBucket: false,
                    sessions: vnc
                ))
            }
            return result

        case .manufacturer:
            var buckets: [String: [ScrcpySession]] = [:]
            var orderKeys: [String] = []
            let unknownLabel = NSLocalizedString("Other Devices", comment: "Unknown brand group section header")
            for s in sessions {
                let key = s.deviceIdentity?.localizedManufacturerName ?? unknownLabel
                if buckets[key] == nil {
                    orderKeys.append(key)
                }
                buckets[key, default: []].append(s)
            }
            let sortedKeys = orderKeys.sorted { lhs, rhs in
                if lhs == unknownLabel { return false }
                if rhs == unknownLabel { return true }
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            return sortedKeys.compactMap { key in
                guard let items = buckets[key], !items.isEmpty else { return nil }
                return SessionGroupSection(
                    id: "brand:\(key)",
                    title: key,
                    symbolName: "building.2.fill",
                    isCustomGroup: false,
                    isUngroupedBucket: key == unknownLabel,
                    sessions: items
                )
            }
        }
    }
}

enum SessionDeviceIdentityOperations {
    /// Merges duplicate saved ADB sessions that share the same non-nil canonical physical device key,
    /// preserving the strongest user-customized configuration (alias, group, options, deviceId)
    /// while keeping the most recent active endpoint and full endpoint history.
    /// Sessions without a canonical key are NEVER merged so distinct phones cannot collide.
    static func consolidate(_ sessions: [ScrcpySessionModel]) -> (sessions: [ScrcpySessionModel], didMerge: Bool) {
        var result: [ScrcpySessionModel] = []
        var indexByCanonicalKey: [String: Int] = [:]
        var didMerge = false

        for session in sessions {
            guard session.deviceType == .adb,
                  !session.useTailscale,
                  let key = session.effectiveCanonicalDeviceKey else {
                result.append(session)
                continue
            }

            if let existingIndex = indexByCanonicalKey[key] {
                didMerge = true
                result[existingIndex] = mergePair(result[existingIndex], session, canonicalKey: key)
            } else {
                if session.deviceCanonicalKey == nil {
                    session.deviceCanonicalKey = key
                }
                indexByCanonicalKey[key] = result.count
                result.append(session)
            }
        }
        return (result, didMerge)
    }

    private static func mergePair(
        _ first: ScrcpySessionModel,
        _ second: ScrcpySessionModel,
        canonicalKey: String
    ) -> ScrcpySessionModel {
        // Choose the configuration winner: custom-named > grouped > manual > most recently connected > first.
        func configScore(_ s: ScrcpySessionModel) -> Int {
            var score = 0
            if s.isCustomNamed { score += 100 }
            if s.normalizedGroupName != nil { score += 40 }
            if !s.isAutoDiscovered { score += 20 }
            if s.lastConnectedAt != nil { score += 10 }
            return score
        }

        let primary: ScrcpySessionModel
        let secondary: ScrcpySessionModel
        if configScore(second) > configScore(first) {
            primary = second
            secondary = first
        } else {
            primary = first
            secondary = second
        }

        // Preserve newest connection timestamp and endpoint freshness
        let newestDate: Date? = {
            switch (primary.lastConnectedAt, secondary.lastConnectedAt) {
            case let (a?, b?): return max(a, b)
            case let (a?, nil): return a
            case let (nil, b?): return b
            case (nil, nil): return nil
            }
        }()

        let secondaryHasNewerConnection: Bool = {
            guard let sd = secondary.lastConnectedAt else { return false }
            guard let pd = primary.lastConnectedAt else { return true }
            return sd > pd
        }()

        let mergedIdentity: DeviceIdentity? = {
            switch (primary.deviceIdentity, secondary.deviceIdentity) {
            case let (a?, b?): return a.merged(with: b)
            case let (a?, nil): return a
            case let (nil, b?): return b
            case (nil, nil): return nil
            }
        }()

        let combinedEndpoints = mergeEndpoints(primary: primary, secondary: secondary, preferSecondaryFirst: secondaryHasNewerConnection)

        primary.deviceCanonicalKey = canonicalKey
        primary.deviceIdentity = mergedIdentity
        primary.lastConnectedAt = newestDate
        if primary.normalizedGroupName == nil {
            primary.groupName = secondary.normalizedGroupName
        }
        if (primary.discoveryServiceName ?? "").isEmpty, let svc = secondary.discoveryServiceName, !svc.isEmpty {
            primary.discoveryServiceName = svc
        }
        if secondaryHasNewerConnection && !secondary.hostReal.isEmpty && !secondary.port.isEmpty {
            primary.host = "adb://\(secondary.hostReal)"
            primary.port = secondary.port
        }
        primary.knownEndpoints = Array(combinedEndpoints.prefix(8))
        return primary
    }

    private static func mergeEndpoints(
        primary: ScrcpySessionModel,
        secondary: ScrcpySessionModel,
        preferSecondaryFirst: Bool
    ) -> [String] {
        let lists = preferSecondaryFirst
            ? [secondary.normalizedKnownEndpoints, primary.normalizedKnownEndpoints]
            : [primary.normalizedKnownEndpoints, secondary.normalizedKnownEndpoints]
        var seen = Set<String>()
        var out: [String] = []
        for list in lists {
            for ep in list {
                let lower = ep.lowercased()
                if !seen.contains(lower) {
                    seen.insert(lower)
                    out.append(ep)
                }
            }
        }
        return out
    }
}

class SessionManager {
    static let shared = SessionManager()
    private let keychain = KeychainSwift()
    
    private let sessionKey = "scrcpy.sessions"
    private let migrationKey = "scrcpy.migration.completed"

    // Thread-safe in-memory snapshot + serial background persistence queue.
    // Prevents synchronous iCloud Keychain (`SecItemDelete`/`SecItemAdd`) IPC calls
    // on the main thread that triggered 5.0s 0x8BADF00D watchdog kills.
    private let cacheLock = NSLock()
    private let persistenceQueue = DispatchQueue(label: "com.scrcpy.remote.sessionmanager.persistence", qos: .utility)
    private var cachedSessionsData: Data? = nil
    private var hasLoadedSessionsFromKeychain = false
    private var pendingSessionsWriteData: Data? = nil
    private var hasPendingSessionsDelete = false
    private var isSessionsFlushScheduled = false
    private var cachedMigrationProcessed: Bool? = nil
    
    private init() {
        keychain.synchronizable = true
        checkAndPerformMigration()
    }

    /// Ensures the in-memory snapshot is populated once from Keychain.
    /// Returns the snapshot `Data` (or `nil` when no sessions are stored).
    private func readSessionsDataSnapshot() -> Data? {
        cacheLock.lock()
        if hasLoadedSessionsFromKeychain {
            let data = cachedSessionsData
            cacheLock.unlock()
            return data
        }
        cacheLock.unlock()

        // Serialize initial Keychain fetch behind pending writes so order is strictly preserved.
        let loaded: Data? = persistenceQueue.sync {
            keychain.getData(sessionKey)
        }

        cacheLock.lock()
        if !hasLoadedSessionsFromKeychain {
            cachedSessionsData = loaded
            hasLoadedSessionsFromKeychain = true
        }
        let result = cachedSessionsData
        cacheLock.unlock()
        return result
    }

    /// Immediately updates the in-memory snapshot and schedules a coalesced background
    /// Keychain write without ever blocking the caller (especially the main thread).
    private func writeSessionsDataAsync(_ data: Data?) {
        cacheLock.lock()
        cachedSessionsData = data
        hasLoadedSessionsFromKeychain = true
        if let data {
            pendingSessionsWriteData = data
            hasPendingSessionsDelete = false
        } else {
            pendingSessionsWriteData = nil
            hasPendingSessionsDelete = true
        }
        let shouldSchedule = !isSessionsFlushScheduled
        if shouldSchedule {
            isSessionsFlushScheduled = true
        }
        cacheLock.unlock()

        if shouldSchedule {
            persistenceQueue.async { [weak self] in
                self?.drainPendingSessionPersistence()
            }
        }
    }

    private func drainPendingSessionPersistence() {
        while true {
            cacheLock.lock()
            let dataToWrite = pendingSessionsWriteData
            let shouldDelete = hasPendingSessionsDelete
            pendingSessionsWriteData = nil
            hasPendingSessionsDelete = false
            if dataToWrite == nil && !shouldDelete {
                isSessionsFlushScheduled = false
                cacheLock.unlock()
                return
            }
            cacheLock.unlock()

            if shouldDelete {
                keychain.delete(sessionKey)
            } else if let dataToWrite {
                keychain.set(dataToWrite, forKey: sessionKey)
            }
        }
    }

    /// Waits for queued background Keychain writes to complete (useful for tests).
    func flushPersistenceForTesting(timeout: TimeInterval = 5.0) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        persistenceQueue.async {
            sem.signal()
        }
        return sem.wait(timeout: .now() + timeout) == .success
    }

    /// Sets `migrationKey` asynchronously off the main thread.
    private func setMigrationProcessedAsync(_ processed: Bool) {
        cacheLock.lock()
        cachedMigrationProcessed = processed
        cacheLock.unlock()
        persistenceQueue.async { [weak self] in
            guard let self else { return }
            self.keychain.set(processed, forKey: self.migrationKey)
        }
    }

    private func isMigrationProcessed() -> Bool {
        cacheLock.lock()
        if let cached = cachedMigrationProcessed {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let value = persistenceQueue.sync {
            keychain.getBool(migrationKey) == true
        }
        cacheLock.lock()
        cachedMigrationProcessed = value
        cacheLock.unlock()
        return value
    }

    private func mutateSessions(_ mutator: (inout [ScrcpySessionModel]) -> Void) {
        var sessions = loadSessions()
        mutator(&sessions)
        if let data = try? JSONEncoder().encode(sessions) {
            writeSessionsDataAsync(data)
        }
    }
    
    func saveSession(_ session: ScrcpySessionModel) {
        mutateSessions { sessions in
            if let index = sessions.firstIndex(where: { $0.id == session.id }) {
                print("Updating session at index:", index)
                sessions[index] = session
            } else {
                sessions.append(session)
            }
        }
    }

    func saveSessions(_ sessions: [ScrcpySessionModel]) {
        if let data = try? JSONEncoder().encode(sessions) {
            writeSessionsDataAsync(data)
        }
    }

    func deleteSessions(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let updated = SessionListOperations.removing(ids: ids, from: loadSessions())
        saveSessions(updated)
    }

    func reorderSessions(orderedIds: [UUID]) {
        let updated = SessionListOperations.reordering(by: orderedIds, in: loadSessions())
        saveSessions(updated)
    }

    func sortSessions(by order: SessionListSortOrder) {
        let updated = SessionListOperations.sorted(loadSessions(), by: order)
        saveSessions(updated)
    }

    func assignGroup(_ groupName: String?, to ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let updated = SessionListOperations.assigningGroup(groupName, to: ids, in: loadSessions())
        saveSessions(updated)
        if let g = groupName?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            SessionListPreferencesStore.shared.registerCustomGroupIfNeeded(g)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        }
    }

    func renameGroup(from oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, oldName != trimmed else { return }
        let updated = SessionListOperations.renamingGroup(from: oldName, to: trimmed, in: loadSessions())
        saveSessions(updated)
        SessionListPreferencesStore.shared.renameCustomGroup(from: oldName, to: trimmed)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        }
    }

    func clearGroup(_ groupName: String) {
        let updated = SessionListOperations.clearingGroup(groupName, in: loadSessions())
        saveSessions(updated)
        SessionListPreferencesStore.shared.removeCustomGroup(groupName)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        }
    }
    
    func loadSessions() -> [ScrcpySessionModel] {
        // Load saved sessions from in-memory snapshot (populated once from Keychain off main)
        if let data = readSessionsDataSnapshot() {
            do {
                let decoded = try JSONDecoder().decode([ScrcpySessionModel].self, from: data)
                let consolidated = SessionDeviceIdentityOperations.consolidate(decoded)
                if consolidated.didMerge, let mergedData = try? JSONEncoder().encode(consolidated.sessions) {
                    writeSessionsDataAsync(mergedData)
                }
                return consolidated.sessions
            } catch {
                print("Failed to decode sessions:", error)
                return []
            }
        }
        return []
    }
    
    func getSession(at index: Int) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        if index >= 0 && index < sessions.count {
            return sessions[index]
        }
        return nil
    }
    
    func getSession(id: UUID) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        return sessions.first { $0.id == id }
    }
    
    func getSession(byName name: String) -> ScrcpySessionModel? {
        let sessions = loadSessions()
        return sessions.first { $0.sessionName.lowercased() == name.lowercased() }
    }
    
    func getSessions(host: String, port: String) -> [ScrcpySessionModel] {
        let sessions = loadSessions()
        return sessions.filter { $0.host == host && $0.port == port }
    }
    
    func deleteSession(id: UUID) {
        mutateSessions { sessions in
            sessions.removeAll { $0.id == id }
        }
    }
    
    func deleteSession(at index: Int) {
        mutateSessions { sessions in
            guard index >= 0 && index < sessions.count else { return }
            sessions.remove(at: index)
        }
    }
    
    func updateSession(at index: Int, with session: ScrcpySessionModel) {
        mutateSessions { sessions in
            guard index >= 0 && index < sessions.count else { return }
            sessions[index] = session
        }
    }
    
    func clearSessions() {
        writeSessionsDataAsync(nil)
    }

    /// Merges newly discovered device metadata into an existing saved session without overwriting
    /// user-customized session names, persists asynchronously to Keychain, consolidates duplicates
    /// that resolve to the same physical device key, and notifies UI views.
    @discardableResult
    func updateDeviceIdentity(for sessionId: UUID, identity: DeviceIdentity) -> ScrcpySessionModel? {
        guard !identity.isEmpty else { return nil }
        var sessions = loadSessions()
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else {
            return nil
        }

        let session = sessions[index]
        if let existing = session.deviceIdentity {
            session.deviceIdentity = existing.merged(with: identity)
        } else {
            session.deviceIdentity = identity
        }
        if let key = session.deviceIdentity?.canonicalDeviceKey {
            session.deviceCanonicalKey = key
        }
        sessions[index] = session

        let targetKey = session.effectiveCanonicalDeviceKey
        let consolidated = SessionDeviceIdentityOperations.consolidate(sessions)
        if let data = try? JSONEncoder().encode(consolidated.sessions) {
            writeSessionsDataAsync(data)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        }
        if let targetKey,
           let merged = consolidated.sessions.first(where: { $0.effectiveCanonicalDeviceKey == targetKey }) {
            return merged
        }
        return consolidated.sessions.first(where: { $0.id == sessionId }) ?? session
    }

    /// Updates ONLY an already-saved matching physical device's live endpoint without creating
    /// any new card. Returns the updated session if a saved match existed, or `nil` otherwise.
    @discardableResult
    func updateEndpointForSavedDevice(
        canonicalKey: String?,
        host: String,
        port: String,
        serviceName: String?,
        inferredIdentity: DeviceIdentity?
    ) -> ScrcpySessionModel? {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanPort.isEmpty else { return nil }

        var sessions = loadSessions()
        let serviceLower = serviceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let matchedIndex: Int? = {
            if let key = canonicalKey?.lowercased(), !key.isEmpty,
               let idx = sessions.firstIndex(where: {
                   $0.deviceType == .adb && !$0.useTailscale && $0.isSamePhysicalDevice(as: key)
               }) {
                return idx
            }
            if let serviceLower, !serviceLower.isEmpty,
               let idx = sessions.firstIndex(where: {
                   $0.deviceType == .adb && !$0.useTailscale &&
                   ($0.discoveryServiceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == serviceLower)
               }) {
                return idx
            }
            return nil
        }()

        guard let idx = matchedIndex else { return nil }
        let existing = sessions[idx]
        var changed = false

        if existing.hostReal.lowercased() != cleanHost.lowercased() || existing.port != cleanPort {
            existing.recordEndpoint(host: cleanHost, port: cleanPort)
            changed = true
        }
        if let key = canonicalKey?.lowercased(), !key.isEmpty, existing.deviceCanonicalKey != key {
            existing.deviceCanonicalKey = key
            changed = true
        }
        if let serviceName, !serviceName.isEmpty, existing.discoveryServiceName != serviceName {
            existing.discoveryServiceName = serviceName
            changed = true
        }
        if let inferred = inferredIdentity, !inferred.isEmpty {
            let merged = existing.deviceIdentity?.merged(with: inferred) ?? inferred
            if merged != existing.deviceIdentity {
                existing.deviceIdentity = merged
                if let mergedKey = merged.canonicalDeviceKey {
                    existing.deviceCanonicalKey = mergedKey
                }
                changed = true
            }
        }

        if changed {
            sessions[idx] = existing
            if let data = try? JSONEncoder().encode(sessions) {
                writeSessionsDataAsync(data)
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
            }
        }
        return existing
    }

    /// Records the most recent successful connection timestamp for a saved session without blocking main thread.
    func recordConnectionTimestamp(for sessionId: UUID, date: Date = Date()) {
        var sessions = loadSessions()
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else {
            return
        }
        sessions[index].lastConnectedAt = date
        if let data = try? JSONEncoder().encode(sessions) {
            writeSessionsDataAsync(data)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        }
    }
    
    // MARK: - Migration Logic
    
    private func checkAndPerformMigration() {
        // Check if migration has already been completed or declined
        if isMigrationProcessed() {
            print("📱 [SessionManager] Migration already processed, skipping")
            return
        }
        
        print("📱 [SessionManager] Checking for old scrcpy-ios data...")
        
        // Check if legacy data exists but don't auto-migrate
        if hasLegacyData() {
            print("📱 [SessionManager] Found legacy data, waiting for user decision...")
            // Don't auto-migrate, let UI handle the user prompt
        } else {
            print("📱 [SessionManager] No legacy data found")
            // Mark as processed to avoid future checks
            setMigrationProcessedAsync(true)
        }
    }
    
    private func hasLegacyData() -> Bool {
        // Check for legacy keychain keys that indicate old scrcpy-ios data
        let legacyKeys = ["adb-host", "adb-port", "max-size", "video-bit-rate", "max-fps"]
        
        for key in legacyKeys {
            if getLegacyKeychainValue(for: key) != nil {
                return true
            }
        }
        
        return false
    }
    
    private func performMigration() {
        // Extract legacy settings from keychain using old KFKeychain format
        let legacyHost = getLegacyKeychainValue(for: "adb-host") ?? ""
        let legacyPort = getLegacyKeychainValue(for: "adb-port") ?? "5555"
        
        // Only create migration session if we have meaningful host data
        guard !legacyHost.isEmpty else {
            print("📱 [SessionManager] No valid host found in legacy data, skipping migration")
            return
        }
        
        print("📱 [SessionManager] Migrating legacy device: \(legacyHost):\(legacyPort)")
        
        // Create new ADB session from legacy data
        var migratedSession = ScrcpySessionModel(
            host: "adb://\(legacyHost)",
            port: legacyPort,
            sessionName: "Migrated Device"
        )
        
        // Migrate ADB options
        migratedSession.adbOptions = createADBOptionsFromLegacy()
        
        // Save the migrated session
        saveSession(migratedSession)
        
        print("📱 [SessionManager] Successfully created migrated session: \(migratedSession.sessionName)")
    }
    
    private func createADBOptionsFromLegacy() -> ADBSessionOptions {
        var adbOptions = ADBSessionOptions()
        
        // Migrate text-based settings with defaults using legacy keychain format
        adbOptions.maxScreenSize = getLegacyKeychainValue(for: "max-size") ?? ""
        adbOptions.bitRate = getLegacyKeychainValue(for: "video-bit-rate") ?? ""
        adbOptions.maxFPS = getLegacyKeychainValue(for: "max-fps") ?? "60"
        
        // Migrate boolean settings using legacy keychain format
        adbOptions.turnScreenOff = getLegacyBoolFromKeychain("turn-screen-off", defaultValue: true)
        adbOptions.stayAwake = getLegacyBoolFromKeychain("stay-awake", defaultValue: false)
        adbOptions.forceAdbForward = getLegacyBoolFromKeychain("force-adb-forward", defaultValue: false)
        adbOptions.powerOffOnClose = getLegacyBoolFromKeychain("power-off-on-close", defaultValue: false)
        adbOptions.enableAudio = getLegacyBoolFromKeychain("enable-audio", defaultValue: false)
        adbOptions.enableClipboardSync = true // Default for new sessions
        
        return adbOptions
    }
    
    private func getBoolFromKeychain(_ key: String, defaultValue: Bool) -> Bool {
        if let stringValue = keychain.get(key) {
            // Handle both string and number representations
            if stringValue.lowercased() == "true" || stringValue == "1" {
                return true
            } else if stringValue.lowercased() == "false" || stringValue == "0" {
                return false
            }
        }
        return defaultValue
    }
    
    // MARK: - Public Migration Methods
    
    func shouldShowMigrationPrompt() -> Bool {
        // Show prompt if migration hasn't been processed and legacy data exists
        return !isMigrationProcessed() && hasLegacyData()
    }
    
    func getLegacyDeviceInfo() -> (host: String, port: String)? {
        guard hasLegacyData() else { return nil }
        
        let host = getLegacyKeychainValue(for: "adb-host") ?? ""
        let port = getLegacyKeychainValue(for: "adb-port") ?? "5555"
        
        guard !host.isEmpty else { return nil }
        
        return (host: host, port: port)
    }
    
    func performUserRequestedMigration() {
        guard hasLegacyData() else {
            print("📱 [SessionManager] No legacy data to migrate")
            return
        }
        
        print("📱 [SessionManager] User requested migration, performing...")
        performMigration()
        
        // Mark migration as completed
        setMigrationProcessedAsync(true)
        print("📱 [SessionManager] User-requested migration completed successfully")
    }
    
    func declineMigration() {
        // Mark migration as processed (declined) to avoid showing prompt again
        setMigrationProcessedAsync(true)
        print("📱 [SessionManager] User declined migration")
    }
    
    // MARK: - Legacy Keychain Access (KFKeychain compatible)
    
    private func getLegacyKeychainValue(for key: String) -> String? {
        let query = createLegacyKeychainQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        
        // Try to unarchive the data using NSKeyedUnarchiver (like KFKeychain does)
        do {
            if let unarchivedObject = try NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(data) {
                return unarchivedObject as? String
            }
        } catch {
            // If unarchiving fails, try to read as plain string
            return String(data: data, encoding: .utf8)
        }
        
        return nil
    }
    
    private func getLegacyBoolFromKeychain(_ key: String, defaultValue: Bool) -> Bool {
        if let value = getLegacyKeychainValue(for: key) {
            // Handle both string and number representations
            if value.lowercased() == "true" || value == "1" {
                return true
            } else if value.lowercased() == "false" || value == "0" {
                return false
            }
        }
        return defaultValue
    }
    
    private func createLegacyKeychainQuery(for key: String) -> NSMutableDictionary {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: key,
            kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
    }
}

// MARK: - Action Manager

@objc class ActionManager: NSObject, ObservableObject {
    @objc static let shared = ActionManager()
    
    private let actionsKey = "ScrcpyActions"
    
    @Published var actions: [ScrcpyAction] = []
    
    private override init() {
        super.init()
        loadActions()
    }
    
    func loadActions() {
        if let data = UserDefaults.standard.data(forKey: actionsKey) {
            do {
                let decoder = JSONDecoder()
                actions = try decoder.decode([ScrcpyAction].self, from: data)
                print("📋 [ActionManager] Loaded \(actions.count) actions")
                
                // Debug: Print all loaded action names and IDs
                for (index, action) in actions.enumerated() {
                    print("📋 [ActionManager] Loaded Action[\(index)]: '\(action.name)' (ID: \(action.id))")
                }
                
                // Fix duplicate IDs if any exist
                fixDuplicateIds()
                
            } catch {
                print("❌ [ActionManager] Failed to decode actions: \(error)")
                actions = []
            }
        } else {
            print("📋 [ActionManager] No saved actions found, starting with empty array")
            actions = []
        }
    }
    
    private func fixDuplicateIds() {
        var seenIds = Set<UUID>()
        var needsSave = false
        
        for action in actions {
            if seenIds.contains(action.id) {
                let oldId = action.id
                action.id = UUID()
                print("🔧 [ActionManager] Fixed duplicate ID for '\(action.name)': \(oldId) -> \(action.id)")
                needsSave = true
            } else {
                seenIds.insert(action.id)
            }
        }
        
        if needsSave {
            print("🔧 [ActionManager] Saving actions after fixing duplicate IDs")
            saveActions()
        }
    }
    
    func saveAction(_ action: ScrcpyAction) {
        print("📝 [ActionManager] saveAction called with: '\(action.name)' (ID: \(action.id), deviceId: \(action.deviceId?.uuidString ?? "nil"))")

        // Ensure we're on the main thread for @Published to work properly
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            // Update existing action or add new one
            if let index = self.actions.firstIndex(where: { $0.id == action.id }) {
                print("📝 [ActionManager] Updating existing action at index \(index): '\(action.name)' (ID: \(action.id))")
                print("📝 [ActionManager] Old deviceId: \(self.actions[index].deviceId?.uuidString ?? "nil"), New deviceId: \(action.deviceId?.uuidString ?? "nil")")

                // Replace with new action object
                self.actions[index] = action
            } else {
                print("📝 [ActionManager] Adding new action: '\(action.name)' (ID: \(action.id))")
                self.actions.append(action)
            }

            // Save to persistent storage
            self.saveActions()

            // Verify the save immediately
            if let savedAction = self.actions.first(where: { $0.id == action.id }) {
                print("✅ [ActionManager] Action in memory: '\(savedAction.name)' (deviceId: \(savedAction.deviceId?.uuidString ?? "nil"))")
            } else {
                print("❌ [ActionManager] Failed to find saved action with ID: \(action.id)")
            }

            // Force SwiftUI to detect the change by triggering objectWillChange
            self.objectWillChange.send()

            print("🔄 [ActionManager] Triggered objectWillChange to force UI refresh")
        }
    }
    
    func deleteAction(id: UUID) {
        actions.removeAll { $0.id == id }
        saveActions()
        
        // Force UI refresh by creating a new array reference
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let currentActions = self.actions
            self.actions = []  // Clear first
            self.actions = currentActions  // Then reassign to trigger @Published
            print("🔄 [ActionManager] Forced UI refresh after deletion")
        }
    }

    func duplicateAction(_ action: ScrcpyAction) {
        // Create a deep copy using JSON encoding/decoding
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(action)
            
            let decoder = JSONDecoder()
            let newAction = try decoder.decode(ScrcpyAction.self, from: data)
            
            // Assign new unique properties
            let oldId = newAction.id
            newAction.id = UUID() // Assign a new ID
            let newId = newAction.id
            print("🆔 [ActionManager] Changing ID from \(oldId) to \(newId)")
            
            newAction.name = findNextAvailableName(for: action.name, excluding: action.id)
            newAction.createdAt = Date() // Update creation date
            
            print("📋 [ActionManager] Duplicating: '\(action.name)' -> '\(newAction.name)' (New ID: \(newAction.id))")
            
            actions.append(newAction)
            saveActions()
            
            // Force UI refresh by creating a new array reference
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let currentActions = self.actions
                self.actions = []  // Clear first
                self.actions = currentActions  // Then reassign to trigger @Published
                print("🔄 [ActionManager] Forced UI refresh after duplication")
            }
            
            print("📋 [ActionManager] Successfully duplicated action: '\(action.name)' -> '\(newAction.name)'")
        } catch {
            print("❌ [ActionManager] Failed to duplicate action: \(error)")
        }
    }

    private func findNextAvailableName(for baseName: String, excluding excludeId: UUID? = nil) -> String {
        // Filter out the action being duplicated to avoid self-reference
        let existingNames = Set(actions.compactMap { action -> String? in
            if let excludeId = excludeId, action.id == excludeId {
                return nil // Exclude the original action
            }
            return action.name
        })
        
        // Regex to find a number suffix like " (1)"
        let regex = try! NSRegularExpression(pattern: "^(.*?)(?:\\s*\\(\\d+\\))?$")
        let baseNameMatches = regex.matches(in: baseName, range: NSRange(baseName.startIndex..., in: baseName))
        
        var coreName = baseName
        if let match = baseNameMatches.first {
            if let coreRange = Range(match.range(at: 1), in: baseName) {
                coreName = String(baseName[coreRange])
            }
        }
        
        // Clean up trailing spaces from the core name
        coreName = coreName.trimmingCharacters(in: .whitespaces)
        
        // For duplication, always start with (1) suffix
        var counter = 1
        var newName: String
        
        while true {
            newName = "\(coreName) (\(counter))"
            
            if !existingNames.contains(newName) {
                return newName
            }
            counter += 1
        }
    }
    
    private func saveActions() {
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(actions)
            UserDefaults.standard.set(data, forKey: actionsKey)
            print("💾 [ActionManager] Saved \(actions.count) actions")
            
            // Debug: Print all action names and IDs
            for (index, action) in actions.enumerated() {
                print("💾 [ActionManager] Action[\(index)]: '\(action.name)' (ID: \(action.id))")
            }
        } catch {
            print("❌ [ActionManager] Failed to encode actions: \(error)")
        }
    }
    
    @objc func getActionBy(_ id: UUID) -> ScrcpyAction? {
        return actions.first { $0.id == id }
    }

    @objc func getActionsFor(_ deviceId: UUID) -> [ScrcpyAction] {
        return actions.filter { $0.deviceId == deviceId }
    }

    /// Get actions for a specific device plus "any device" actions that match the device type
    func getActionsForDeviceAndType(_ deviceId: UUID, deviceType: SessionDeviceType) -> [ScrcpyAction] {
        return actions.filter { action in
            // Include if action is for this specific device
            if action.deviceId == deviceId {
                return true
            }
            // Include if action is an "any device" action matching this device type
            if action.deviceId == nil && action.deviceType == deviceType {
                return true
            }
            return false
        }
    }

    /// Get "any device" actions for a specific device type
    func getAnyDeviceActionsFor(deviceType: SessionDeviceType) -> [ScrcpyAction] {
        return actions.filter { $0.deviceId == nil && $0.deviceType == deviceType }
    }

    /// Get "any device" actions by device type using Int (for ObjC bridge)
    @objc func getAnyDeviceActionsForType(_ deviceTypeInt: Int) -> [ScrcpyAction] {
        guard let deviceType = SessionDeviceType(intValue: deviceTypeInt) else {
            return []
        }
        return getAnyDeviceActionsFor(deviceType: deviceType)
    }

    /// Get actions for a specific device plus "any device" actions using Int (for ObjC bridge)
    @objc func getActionsForDeviceAndTypeInt(_ deviceId: UUID, deviceTypeInt: Int) -> [ScrcpyAction] {
        guard let deviceType = SessionDeviceType(intValue: deviceTypeInt) else {
            return getActionsFor(deviceId)
        }
        return getActionsForDeviceAndType(deviceId, deviceType: deviceType)
    }
}
