//
//  DeviceIdentityResolver.swift
//  Scrcpy Remote
//
//  Automatic device manufacturer, model/market name, and device name
//  recognition & normalization across ADB (CNXN banner / getprop / settings),
//  VNC desktop names, and mDNS/Bonjour hostnames.
//

import Foundation
import SwiftUI

// MARK: - Device Brand Visual Profile

struct DeviceBrandProfile: Equatable {
    let canonicalName: String
    let localizedKey: String
    let symbolName: String
    let accentHex: UInt32
    let badgeTintHex: UInt32
    let logo: ManufacturerLogo

    init(
        canonicalName: String,
        localizedKey: String,
        symbolName: String,
        accentHex: UInt32,
        badgeTintHex: UInt32,
        logo: ManufacturerLogo? = nil
    ) {
        self.canonicalName = canonicalName
        self.localizedKey = localizedKey
        self.symbolName = symbolName
        self.accentHex = accentHex
        self.badgeTintHex = badgeTintHex
        self.logo = logo ?? ManufacturerLogo.resolve(
            manufacturer: canonicalName,
            deviceType: canonicalName == "VNC" ? .vnc : .adb
        )
    }

    var accentColor: Color {
        Color(hex: accentHex)
    }

    var badgeTintColor: Color {
        Color(hex: badgeTintHex)
    }

    var localizedDisplayName: String {
        NSLocalizedString(localizedKey, comment: "Device manufacturer display name")
    }
}

private extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Persisted Device Identity Model

/// Stores automatically discovered metadata for a remote device.
/// All properties are optional for strict backward compatibility with older saved sessions.
struct DeviceIdentity: Codable, Equatable {
    /// Normalized canonical manufacturer/brand name (e.g. "OnePlus", "Xiaomi", "Samsung").
    var manufacturer: String?
    /// Raw manufacturer string from device (e.g. `ro.product.manufacturer`).
    var rawManufacturer: String?
    /// Raw brand string from device (e.g. `ro.product.brand`).
    var brand: String?
    /// Raw model identifier (e.g. `ro.product.model` or ADB `CNXN` model field).
    var model: String?
    /// Human-readable marketing name (e.g. `ro.product.marketname`, `ro.vendor.oplus.market.name`).
    var marketName: String?
    /// User-assigned device name (e.g. `settings get global device_name`, VNC desktop name).
    var deviceName: String?
    /// Android OS version or platform version if reported (e.g. "15").
    var osVersion: String?
    /// Hardware serial number (e.g. `ro.serialno` / `ro.boot.serialno`) — stable across IP/port changes.
    var hardwareSerial: String?
    /// Android `settings get secure android_id` fallback when serial number is unavailable.
    var androidId: String?
    /// AOSP wireless debugging GUID (e.g. `adb-3B221FDH20001X-aBcDeF`).
    var adbGUID: String?
    /// Timestamp when this identity was last refreshed.
    var lastUpdatedAt: Date?

    init(
        manufacturer: String? = nil,
        rawManufacturer: String? = nil,
        brand: String? = nil,
        model: String? = nil,
        marketName: String? = nil,
        deviceName: String? = nil,
        osVersion: String? = nil,
        hardwareSerial: String? = nil,
        androidId: String? = nil,
        adbGUID: String? = nil,
        lastUpdatedAt: Date? = nil
    ) {
        self.manufacturer = DeviceIdentityResolver.sanitizeValue(manufacturer)
        self.rawManufacturer = DeviceIdentityResolver.sanitizeValue(rawManufacturer)
        self.brand = DeviceIdentityResolver.sanitizeValue(brand)
        self.model = DeviceIdentityResolver.sanitizeValue(model)
        self.marketName = DeviceIdentityResolver.sanitizeValue(marketName)
        self.deviceName = DeviceIdentityResolver.sanitizeValue(deviceName)
        self.osVersion = DeviceIdentityResolver.sanitizeValue(osVersion)
        self.hardwareSerial = DeviceIdentityResolver.sanitizeHardwareSerial(hardwareSerial)
        self.androidId = DeviceIdentityResolver.sanitizeAndroidId(androidId)
        self.adbGUID = DeviceIdentityResolver.sanitizeValue(adbGUID)
        self.lastUpdatedAt = lastUpdatedAt
    }

    var isEmpty: Bool {
        resolvedManufacturer == nil &&
        resolvedModelDisplay == nil &&
        resolvedDeviceName == nil &&
        canonicalDeviceKey == nil
    }

    /// Stable device-level identity key shared across Wi-Fi IPs, DHCP renewals, and dynamic ADB ports.
    /// Deliberately excludes IP/port and model names so two identical phone models never collide.
    var canonicalDeviceKey: String? {
        if let serial = DeviceIdentityResolver.sanitizeHardwareSerial(hardwareSerial) {
            return "serial:\(serial.lowercased())"
        }
        if let guid = DeviceIdentityResolver.sanitizeValue(adbGUID) {
            if let extracted = DeviceIdentityResolver.extractADBGUIDSerial(from: guid) {
                return "serial:\(extracted.lowercased())"
            }
            return "guid:\(guid.lowercased())"
        }
        if let aid = DeviceIdentityResolver.sanitizeAndroidId(androidId) {
            return "aid:\(aid.lowercased())"
        }
        return nil
    }

    /// Canonical normalized manufacturer name.
    var resolvedManufacturer: String? {
        if let normalized = DeviceIdentityResolver.normalizeManufacturer(
            manufacturer: manufacturer ?? rawManufacturer,
            brand: brand,
            model: marketName ?? model,
            deviceName: deviceName
        ) {
            return normalized
        }
        return DeviceIdentityResolver.sanitizeValue(manufacturer ?? rawManufacturer ?? brand)
    }

    /// Localized manufacturer display name for UI badges and metadata.
    var localizedManufacturerName: String? {
        guard let canonical = resolvedManufacturer else { return nil }
        return DeviceIdentityResolver.brandProfile(for: canonical, deviceType: .adb).localizedDisplayName
    }

    /// Human-readable device model: prefers marketing name, falls back to raw model code.
    var resolvedModelDisplay: String? {
        if let market = DeviceIdentityResolver.sanitizeValue(marketName) {
            return market
        }
        return DeviceIdentityResolver.sanitizeValue(model)
    }

    /// Raw model code when it provides extra technical context beyond `marketName`.
    var distinctModelCode: String? {
        guard let code = DeviceIdentityResolver.sanitizeValue(model) else { return nil }
        guard let market = DeviceIdentityResolver.sanitizeValue(marketName) else { return nil }
        if code.caseInsensitiveCompare(market) == .orderedSame {
            return nil
        }
        if market.localizedCaseInsensitiveContains(code) {
            return nil
        }
        return code
    }

    /// User-configured device name.
    var resolvedDeviceName: String? {
        DeviceIdentityResolver.sanitizeValue(deviceName)
    }

    /// Best automatic title when the user has not explicitly named the session.
    var preferredAutoTitle: String? {
        if let name = resolvedDeviceName {
            return name
        }
        if let modelDisplay = resolvedModelDisplay {
            if let mfr = resolvedManufacturer,
               !modelDisplay.localizedCaseInsensitiveContains(mfr) {
                return "\(mfr) \(modelDisplay)"
            }
            return modelDisplay
        }
        return resolvedManufacturer
    }

    /// Concise metadata line (e.g., "OnePlus · OnePlus 13" or "Xiaomi · 24117RK2CC").
    func summarySubtitle(excludingTitle title: String? = nil) -> String? {
        var parts: [String] = []
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let mfr = localizedManufacturerName {
            parts.append(mfr)
        }

        if let modelDisplay = resolvedModelDisplay {
            let duplicateOfMfr = parts.last?.caseInsensitiveCompare(modelDisplay) == .orderedSame
            let alreadyContainsModel = !trimmedTitle.isEmpty && trimmedTitle.caseInsensitiveCompare(modelDisplay) == .orderedSame
            if !duplicateOfMfr && (!alreadyContainsModel || parts.isEmpty) {
                if let last = parts.last,
                   modelDisplay.localizedCaseInsensitiveContains(last) {
                    parts[parts.count - 1] = modelDisplay
                } else {
                    parts.append(modelDisplay)
                }
            }
        }

        if let code = distinctModelCode, parts.count < 3 {
            parts.append(code)
        }

        if parts.isEmpty, let name = resolvedDeviceName, name.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
            parts.append(name)
        }

        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Merges newly probed information into existing cached identity, preserving non-nil values
    /// when a partial probe returns fewer fields.
    func merged(with newer: DeviceIdentity) -> DeviceIdentity {
        let mergedManufacturer = newer.manufacturer ?? self.manufacturer
        let mergedRawManufacturer = newer.rawManufacturer ?? self.rawManufacturer
        let mergedBrand = newer.brand ?? self.brand
        let mergedModel = newer.model ?? self.model
        let mergedMarketName = newer.marketName ?? self.marketName
        let mergedDeviceName = newer.deviceName ?? self.deviceName
        let mergedOSVersion = newer.osVersion ?? self.osVersion
        let mergedSerial = newer.hardwareSerial ?? self.hardwareSerial
        let mergedAndroidId = newer.androidId ?? self.androidId
        let mergedGUID = newer.adbGUID ?? self.adbGUID

        let normalizedMfr = DeviceIdentityResolver.normalizeManufacturer(
            manufacturer: mergedManufacturer ?? mergedRawManufacturer,
            brand: mergedBrand,
            model: mergedMarketName ?? mergedModel,
            deviceName: mergedDeviceName
        ) ?? mergedManufacturer

        return DeviceIdentity(
            manufacturer: normalizedMfr,
            rawManufacturer: mergedRawManufacturer,
            brand: mergedBrand,
            model: mergedModel,
            marketName: mergedMarketName,
            deviceName: mergedDeviceName,
            osVersion: mergedOSVersion,
            hardwareSerial: mergedSerial,
            androidId: mergedAndroidId,
            adbGUID: mergedGUID,
            lastUpdatedAt: newer.lastUpdatedAt ?? Date()
        )
    }
}

// MARK: - Device Identity Resolver

enum DeviceIdentityResolver {

    /// Junk / placeholder values emitted by Android `settings` or `getprop` that should be ignored.
    private static let invalidTokens: Set<String> = [
        "", "null", "unknown", "none", "n/a", "default", "undefined", "(null)", "<null>", "android", "generic"
    ]

    /// Fast pure-`getprop` shell probe wrapped in unique `@@IDK:key=val@@` sentinels
    /// and filtered through `tr -d '%'` so `adb-mobile`'s `capture_printf` never treats
    /// payload text as printf format specifiers and stray heap tail bytes cannot corrupt keys.
    static let adbFastGetpropShellCommand: String = {
        let fields: [(String, String)] = [
            ("manufacturer", "ro.product.manufacturer"),
            ("brand", "ro.product.brand"),
            ("model", "ro.product.model"),
            ("marketname", "ro.product.marketname"),
            ("vendor_marketname", "ro.product.vendor.marketname"),
            ("oplus_marketname", "ro.vendor.oplus.market.name"),
            ("marketing_name", "ro.config.marketing_name"),
            ("odm_marketname", "ro.product.odm.marketname"),
            ("vivo_marketname", "ro.vivo.market.name"),
            ("oppo_marketname", "ro.oppo.market.name"),
            ("persist_device_name", "persist.sys.device_name"),
            ("os_version", "ro.build.version.release"),
            ("serialno", "ro.serialno"),
            ("boot_serialno", "ro.boot.serialno")
        ]
        let body = fields
            .map { "printf '@@IDK:\($0.0)=%s@@\\n' \"$(getprop \($0.1))\"" }
            .joined(separator: "; ")
        return "(\(body)) | tr -d '%'"
    }()

    /// Separate lightweight probe for user-assigned Android device name and `android_id` via `settings`.
    /// Executed independently so slow/restricted `settings` never blocks core `getprop` recognition.
    static let adbDeviceNameShellCommand: String = {
        let body = [
            "printf '@@IDK:settings_device_name=%s@@\\n' \"$(settings get global device_name 2>/dev/null)\"",
            "printf '@@IDK:settings_bluetooth_name=%s@@\\n' \"$(settings get secure bluetooth_name 2>/dev/null)\"",
            "printf '@@IDK:android_id=%s@@\\n' \"$(settings get secure android_id 2>/dev/null)\""
        ].joined(separator: "; ")
        return "(\(body)) | tr -d '%'"
    }()

    /// Combined shell command retained for callers/tests that perform a single round-trip.
    static let adbProbeShellCommand: String = {
        let fields: [(String, String)] = [
            ("manufacturer", "ro.product.manufacturer"),
            ("brand", "ro.product.brand"),
            ("model", "ro.product.model"),
            ("marketname", "ro.product.marketname"),
            ("vendor_marketname", "ro.product.vendor.marketname"),
            ("oplus_marketname", "ro.vendor.oplus.market.name"),
            ("marketing_name", "ro.config.marketing_name"),
            ("odm_marketname", "ro.product.odm.marketname"),
            ("vivo_marketname", "ro.vivo.market.name"),
            ("oppo_marketname", "ro.oppo.market.name"),
            ("persist_device_name", "persist.sys.device_name"),
            ("os_version", "ro.build.version.release"),
            ("serialno", "ro.serialno"),
            ("boot_serialno", "ro.boot.serialno")
        ]
        var statements = fields.map { "printf '@@IDK:\($0.0)=%s@@\\n' \"$(getprop \($0.1))\"" }
        statements.append("printf '@@IDK:settings_device_name=%s@@\\n' \"$(settings get global device_name 2>/dev/null)\"")
        statements.append("printf '@@IDK:settings_bluetooth_name=%s@@\\n' \"$(settings get secure bluetooth_name 2>/dev/null)\"")
        statements.append("printf '@@IDK:android_id=%s@@\\n' \"$(settings get secure android_id 2>/dev/null)\"")
        return "(\(statements.joined(separator: "; "))) | tr -d '%'"
    }()

    // MARK: - Value Sanitization

    static func sanitizeValue(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        // Strip surrounding quotes if present
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
           (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = value.lowercased()
        if invalidTokens.contains(lower) {
            return nil
        }
        // Reject error outputs from `settings` or `sh`
        if lower.contains("exception") ||
           lower.contains("inaccessible") ||
           lower.contains("not found") ||
           lower.contains("permission denied") ||
           lower.hasPrefix("error:") ||
           lower.hasPrefix("cmd:") {
            return nil
        }
        return value
    }

    private static let placeholderSerials: Set<String> = [
        "0123456789abcdef", "0000000000000000", "1234567890abcdef",
        "unknown", "null", "none", "default", "emulator", "generic"
    ]

    /// Validates an Android hardware serial (`ro.serialno` / `ro.boot.serialno` or mDNS serial segment).
    static func sanitizeHardwareSerial(_ raw: String?) -> String? {
        guard let clean = sanitizeValue(raw) else { return nil }
        let lower = clean.lowercased()
        guard clean.count >= 4,
              !placeholderSerials.contains(lower),
              !lower.hasPrefix("emulator-"),
              clean.allSatisfy({ !$0.isWhitespace }) else {
            return nil
        }
        return clean
    }

    /// Validates Android `settings get secure android_id`.
    static func sanitizeAndroidId(_ raw: String?) -> String? {
        guard let clean = sanitizeValue(raw) else { return nil }
        let lower = clean.lowercased()
        guard clean.count >= 8,
              lower.allSatisfy({ $0.isHexDigit }),
              Set(lower) != ["0"] else {
            return nil
        }
        return lower
    }

    /// Extracts the stable hardware serial embedded in AOSP wireless debugging mDNS names / pairing GUIDs:
    /// e.g. `adb-3B221FDH20001X-aBcDeF` -> `3B221FDH20001X`.
    static func extractADBGUIDSerial(from raw: String?) -> String? {
        guard let clean = sanitizeValue(raw) else { return nil }
        // Strip optional Bonjour service suffix like `._adb-tls-connect._tcp.local.`
        var base = clean
        if let dotIdx = base.range(of: "._adb", options: .caseInsensitive)?.lowerBound {
            base = String(base[..<dotIdx])
        }
        guard base.lowercased().hasPrefix("adb-") else { return nil }
        let remainder = String(base.dropFirst(4))
        guard let lastDash = remainder.lastIndex(of: "-") else { return nil }
        let serialCandidate = String(remainder[..<lastDash])
        let suffix = String(remainder[remainder.index(after: lastDash)...])
        // Standard AOSP suffix is 6 alphanumeric characters (accept 4...12 for OEM variance).
        guard suffix.count >= 4 && suffix.count <= 12,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return sanitizeHardwareSerial(serialCandidate)
    }

    // MARK: - Manufacturer Normalization

    /// Normalizes manufacturer/brand strings into canonical brand names.
    /// Sub-brands (e.g. Redmi, POCO, iQOO, Honor, OnePlus, realme) take precedence over parent OEMs
    /// when explicitly present in `brand` or `manufacturer`.
    static func normalizeManufacturer(
        manufacturer: String?,
        brand: String? = nil,
        model: String? = nil,
        deviceName: String? = nil
    ) -> String? {
        let mfrClean = sanitizeValue(manufacturer)
        let brandClean = sanitizeValue(brand)

        // 1. Check sub-brands in `brand` first (e.g. brand="Redmi" with manufacturer="Xiaomi")
        if let brandStr = brandClean, let matchedSubBrand = matchSubBrand(brandStr) {
            return matchedSubBrand
        }
        if let mfrStr = mfrClean, let matchedSubBrand = matchSubBrand(mfrStr) {
            return matchedSubBrand
        }

        // 2. Check canonical manufacturer / brand tables
        if let mfrStr = mfrClean, let canonical = matchKnownBrand(mfrStr) {
            return canonical
        }
        if let brandStr = brandClean, let canonical = matchKnownBrand(brandStr) {
            return canonical
        }

        // 3. Conservative inference from model identifier or device name (strict verified prefixes/keywords only)
        if let modelStr = sanitizeValue(model), let inferred = inferManufacturerFromText(modelStr) {
            return inferred
        }
        if let nameStr = sanitizeValue(deviceName), let inferred = inferManufacturerFromText(nameStr) {
            return inferred
        }

        // 4. Fall back to cleaned raw manufacturer/brand if it looks meaningful
        if let mfrStr = mfrClean {
            return formatFallbackBrandName(mfrStr)
        }
        if let brandStr = brandClean {
            return formatFallbackBrandName(brandStr)
        }
        return nil
    }

    private static func matchSubBrand(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if lower == "redmi" || lower.contains("redmi") { return "Redmi" }
        if lower == "poco" || lower.contains("poco") { return "POCO" }
        if lower == "iqoo" || lower.contains("iqoo") { return "iQOO" }
        if lower == "oneplus" || lower.contains("oneplus") || lower.contains("one plus") { return "OnePlus" }
        if lower == "realme" || lower.contains("realme") { return "realme" }
        if lower == "honor" || lower.contains("honor") { return "Honor" }
        if lower == "redmagic" || lower.contains("redmagic") || lower.contains("nubia") { return "Nubia" }
        return nil
    }

    private static func matchKnownBrand(_ raw: String) -> String? {
        let lower = raw.lowercased()
        let exactOrContains: [(keywords: [String], canonical: String)] = [
            (["oppo", "oplus"], "OPPO"),
            (["oneplus", "one plus"], "OnePlus"),
            (["xiaomi", "miui"], "Xiaomi"),
            (["redmi"], "Redmi"),
            (["poco"], "POCO"),
            (["huawei"], "Huawei"),
            (["honor"], "Honor"),
            (["iqoo"], "iQOO"),
            (["vivo"], "vivo"),
            (["samsung"], "Samsung"),
            (["google"], "Google"),
            (["sony"], "Sony"),
            (["realme"], "realme"),
            (["meizu"], "Meizu"),
            (["nubia", "redmagic"], "Nubia"),
            (["motorola", "moto"], "Motorola"),
            (["apple"], "Apple"),
            (["nothing"], "Nothing"),
            (["asus"], "ASUS"),
            (["lenovo"], "Lenovo"),
            (["zte"], "ZTE"),
            (["htc"], "HTC"),
            (["lg ", "lge"], "LG"),
            (["nokia", "hmd"], "Nokia"),
            (["blackshark", "black shark"], "Black Shark"),
            (["microsoft"], "Microsoft"),
            (["raspberry"], "Raspberry Pi"),
        ]

        for entry in exactOrContains {
            for kw in entry.keywords {
                if lower == kw || lower.contains(kw) {
                    return entry.canonical
                }
            }
        }
        if lower == "lg" { return "LG" }
        return nil
    }

    private static func inferManufacturerFromText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let upper = trimmed.uppercased()

        // Explicit brand words inside model / device name
        if lower.contains("oneplus") || lower.contains("一加") { return "OnePlus" }
        if lower.contains("redmi") || lower.contains("红米") { return "Redmi" }
        if lower.contains("poco") { return "POCO" }
        if lower.contains("xiaomi") || lower.contains("小米") || lower.hasPrefix("mi ") { return "Xiaomi" }
        if lower.contains("oppo") || lower.contains("find x") || lower.contains("reno") { return "OPPO" }
        if lower.contains("iqoo") { return "iQOO" }
        if lower.contains("vivo") { return "vivo" }
        if lower.contains("honor") || lower.contains("荣耀") { return "Honor" }
        if lower.contains("huawei") || lower.contains("华为") { return "Huawei" }
        if lower.contains("samsung") || lower.contains("galaxy") || lower.contains("三星") { return "Samsung" }
        if lower.contains("pixel") || lower.contains("google") { return "Google" }
        if lower.contains("xperia") || lower.contains("sony") || lower.contains("索尼") { return "Sony" }
        if lower.contains("realme") || lower.contains("真我") { return "realme" }
        if lower.contains("meizu") || lower.contains("魅族") { return "Meizu" }
        if lower.contains("nubia") || lower.contains("redmagic") || lower.contains("努比亚") || lower.contains("红魔") { return "Nubia" }
        if lower.contains("motorola") || lower.hasPrefix("moto ") || lower.contains("摩托罗拉") { return "Motorola" }
        if lower.contains("nothing phone") { return "Nothing" }
        if lower.contains("rog phone") || lower.contains("zenfone") || lower.contains("asus") { return "ASUS" }
        if lower.contains("macbook") || lower.contains("imac") || lower.contains("mac mini") || lower.contains("mac studio") || lower.contains("mac pro") || lower.contains("iphone") || lower.contains("ipad") || lower.contains("macos") {
            return "Apple"
        }
        if lower.contains("windows") || lower.hasPrefix("desktop-") || lower.hasPrefix("win-") {
            return "Microsoft"
        }
        if lower.contains("ubuntu") || lower.contains("debian") || lower.contains("fedora") || lower.contains("archlinux") || lower.contains("linux") {
            return "Linux"
        }
        if lower.contains("raspberry") || lower.contains("raspi") {
            return "Raspberry Pi"
        }

        // Strict, verified hardware model prefixes only (never guess unknown prefixes)
        if upper.hasPrefix("SM-") { return "Samsung" }
        if upper.hasPrefix("XQ-") { return "Sony" }
        if upper.hasPrefix("RMX") && upper.count >= 7 { return "realme" }
        if upper.range(of: #"^XT\d{4}"#, options: .regularExpression) != nil { return "Motorola" }
        if upper.range(of: #"^NX\d{3}[A-Z]"#, options: .regularExpression) != nil { return "Nubia" }

        return nil
    }

    private static func formatFallbackBrandName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == trimmed.uppercased(), trimmed.count > 4 {
            return trimmed.capitalized
        }
        return trimmed
    }

    // MARK: - Brand Visual Profile

    static func brandProfile(for manufacturer: String?, deviceType: SessionDeviceType) -> DeviceBrandProfile {
        let canonical = manufacturer ?? ""
        switch canonical {
        case "OPPO":
            return DeviceBrandProfile(canonicalName: "OPPO", localizedKey: "Brand OPPO", symbolName: "smartphone", accentHex: 0x1A9E5C, badgeTintHex: 0x1A9E5C)
        case "OnePlus":
            return DeviceBrandProfile(canonicalName: "OnePlus", localizedKey: "Brand OnePlus", symbolName: "smartphone", accentHex: 0xEB0028, badgeTintHex: 0xEB0028)
        case "Xiaomi":
            return DeviceBrandProfile(canonicalName: "Xiaomi", localizedKey: "Brand Xiaomi", symbolName: "smartphone", accentHex: 0xFF6900, badgeTintHex: 0xFF6900)
        case "Redmi":
            return DeviceBrandProfile(canonicalName: "Redmi", localizedKey: "Brand Redmi", symbolName: "smartphone", accentHex: 0xF05423, badgeTintHex: 0xF05423)
        case "POCO":
            return DeviceBrandProfile(canonicalName: "POCO", localizedKey: "Brand POCO", symbolName: "smartphone", accentHex: 0xE5A800, badgeTintHex: 0xE5A800)
        case "Huawei":
            return DeviceBrandProfile(canonicalName: "Huawei", localizedKey: "Brand Huawei", symbolName: "smartphone", accentHex: 0xCF0A2C, badgeTintHex: 0xCF0A2C)
        case "Honor":
            return DeviceBrandProfile(canonicalName: "Honor", localizedKey: "Brand Honor", symbolName: "smartphone", accentHex: 0x2563EB, badgeTintHex: 0x2563EB)
        case "vivo":
            return DeviceBrandProfile(canonicalName: "vivo", localizedKey: "Brand vivo", symbolName: "smartphone", accentHex: 0x415FFF, badgeTintHex: 0x415FFF)
        case "iQOO":
            return DeviceBrandProfile(canonicalName: "iQOO", localizedKey: "Brand iQOO", symbolName: "bolt.horizontal.fill", accentHex: 0xF59E0B, badgeTintHex: 0xF59E0B)
        case "Samsung":
            return DeviceBrandProfile(canonicalName: "Samsung", localizedKey: "Brand Samsung", symbolName: "smartphone", accentHex: 0x1428A0, badgeTintHex: 0x2B59FF)
        case "Google":
            return DeviceBrandProfile(canonicalName: "Google", localizedKey: "Brand Google", symbolName: "smartphone", accentHex: 0x4285F4, badgeTintHex: 0x4285F4)
        case "Sony":
            return DeviceBrandProfile(canonicalName: "Sony", localizedKey: "Brand Sony", symbolName: "smartphone", accentHex: 0x475569, badgeTintHex: 0x64748B)
        case "realme":
            return DeviceBrandProfile(canonicalName: "realme", localizedKey: "Brand realme", symbolName: "smartphone", accentHex: 0xEAB308, badgeTintHex: 0xEAB308)
        case "Meizu":
            return DeviceBrandProfile(canonicalName: "Meizu", localizedKey: "Brand Meizu", symbolName: "smartphone", accentHex: 0x008CFF, badgeTintHex: 0x008CFF)
        case "Nubia":
            return DeviceBrandProfile(canonicalName: "Nubia", localizedKey: "Brand Nubia", symbolName: "smartphone", accentHex: 0xDC2626, badgeTintHex: 0xDC2626)
        case "Motorola":
            return DeviceBrandProfile(canonicalName: "Motorola", localizedKey: "Brand Motorola", symbolName: "smartphone", accentHex: 0x0284C7, badgeTintHex: 0x0284C7)
        case "Nothing":
            return DeviceBrandProfile(canonicalName: "Nothing", localizedKey: "Brand Nothing", symbolName: "smartphone", accentHex: 0x6B7280, badgeTintHex: 0x6B7280)
        case "ASUS":
            return DeviceBrandProfile(canonicalName: "ASUS", localizedKey: "Brand ASUS", symbolName: "smartphone", accentHex: 0x0EA5E9, badgeTintHex: 0x0EA5E9)
        case "Lenovo":
            return DeviceBrandProfile(canonicalName: "Lenovo", localizedKey: "Brand Lenovo", symbolName: "smartphone", accentHex: 0xE11D48, badgeTintHex: 0xE11D48, logo: .lenovo)
        case "ZTE":
            return DeviceBrandProfile(canonicalName: "ZTE", localizedKey: "Brand ZTE", symbolName: "smartphone", accentHex: 0x0284C7, badgeTintHex: 0x0284C7, logo: .zte)
        case "Nokia":
            return DeviceBrandProfile(canonicalName: "Nokia", localizedKey: "Nokia", symbolName: "smartphone", accentHex: 0x124191, badgeTintHex: 0x3B82F6, logo: .nokia)
        case "LG":
            return DeviceBrandProfile(canonicalName: "LG", localizedKey: "LG", symbolName: "smartphone", accentHex: 0xA50034, badgeTintHex: 0xE11D48, logo: .lg)
        case "HTC":
            return DeviceBrandProfile(canonicalName: "HTC", localizedKey: "HTC", symbolName: "smartphone", accentHex: 0x69B40F, badgeTintHex: 0x69B40F, logo: .htc)
        case "Apple":
            return DeviceBrandProfile(canonicalName: "Apple", localizedKey: "Brand Apple", symbolName: "apple.logo", accentHex: 0x6366F1, badgeTintHex: 0x6366F1, logo: .apple)
        case "Microsoft":
            return DeviceBrandProfile(canonicalName: "Microsoft", localizedKey: "Brand Microsoft", symbolName: "pc", accentHex: 0x0078D4, badgeTintHex: 0x0078D4, logo: .microsoft)
        case "Linux":
            return DeviceBrandProfile(canonicalName: "Linux", localizedKey: "Brand Linux", symbolName: "terminal.fill", accentHex: 0xEA580C, badgeTintHex: 0xEA580C, logo: .linux)
        case "Raspberry Pi":
            return DeviceBrandProfile(canonicalName: "Raspberry Pi", localizedKey: "Brand Raspberry Pi", symbolName: "cpu.fill", accentHex: 0xC51A4A, badgeTintHex: 0xC51A4A, logo: .raspberryPi)
        default:
            if !canonical.isEmpty {
                return DeviceBrandProfile(
                    canonicalName: canonical,
                    localizedKey: canonical,
                    symbolName: deviceType == .vnc ? "desktopcomputer" : "smartphone",
                    accentHex: deviceType == .vnc ? 0x2563EB : 0x10B981,
                    badgeTintHex: deviceType == .vnc ? 0x2563EB : 0x10B981,
                    logo: deviceType == .vnc ? .genericDesktop : .genericAndroid
                )
            }
            if deviceType == .vnc {
                return DeviceBrandProfile(
                    canonicalName: "VNC",
                    localizedKey: "VNC Desktop",
                    symbolName: "desktopcomputer",
                    accentHex: 0x2563EB,
                    badgeTintHex: 0x2563EB,
                    logo: .genericDesktop
                )
            }
            return DeviceBrandProfile(
                canonicalName: "Android",
                localizedKey: "Android Device",
                symbolName: "smartphone",
                accentHex: 0x10B981,
                badgeTintHex: 0x10B981,
                logo: .genericAndroid
            )
        }
    }

    // MARK: - Parsers

    /// Parses an ADB `CNXN` handshake banner string, e.g.:
    /// `device::ro.product.name=cheetah;ro.product.model=Pixel 7 Pro;ro.product.device=cheetah;features=shell_v2,...`
    static func parseADBCNXNBanner(_ banner: String, now: Date = Date()) -> DeviceIdentity? {
        let trimmed = banner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip leading "device::" or "host::" prefix if present
        let payload: String
        if let range = trimmed.range(of: "::") {
            payload = String(trimmed[range.upperBound...])
        } else {
            payload = trimmed
        }

        var fields: [String: String] = [:]
        for part in payload.split(separator: ";") {
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(part[part.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !value.isEmpty {
                fields[key] = value
            }
        }

        let model = sanitizeValue(fields["ro.product.model"])
        let rawManufacturer = sanitizeValue(fields["ro.product.manufacturer"])
        let brand = sanitizeValue(fields["ro.product.brand"])
        let productName = sanitizeValue(fields["ro.product.name"])

        guard model != nil || rawManufacturer != nil || brand != nil else {
            return nil
        }

        let normalizedMfr = normalizeManufacturer(
            manufacturer: rawManufacturer,
            brand: brand,
            model: model,
            deviceName: productName
        )

        return DeviceIdentity(
            manufacturer: normalizedMfr,
            rawManufacturer: rawManufacturer,
            brand: brand,
            model: model,
            marketName: nil,
            deviceName: nil,
            osVersion: nil,
            lastUpdatedAt: now
        )
    }

    /// Parses `adb devices -l` output and returns the identity for a matching target serial.
    /// Example line:
    /// `192.168.1.50:5555      device product:kalama model:PJD110 device:OP5929L1 transport_id:1`
    static func parseADBDevicesLongOutput(_ output: String, matchingSerial serial: String, now: Date = Date()) -> DeviceIdentity? {
        let targetSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetSerial.isEmpty else { return nil }

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.lowercased().hasPrefix("list of devices") else {
                continue
            }

            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2 else { continue }
            guard tokens[0] == targetSerial else { continue }

            var kv: [String: String] = [:]
            for token in tokens.dropFirst(2) {
                if let colonIdx = token.firstIndex(of: ":") {
                    let key = String(token[..<colonIdx])
                    let val = String(token[token.index(after: colonIdx)...])
                    kv[key] = val
                }
            }

            // `adb devices -l` encodes spaces in model names as underscores (e.g. "Pixel_8_Pro")
            let rawModel = kv["model"].map { decodeADBDeviceToken($0) }
            let cleanModel = sanitizeValue(rawModel)
            guard cleanModel != nil else { return nil }

            let inferredMfr = normalizeManufacturer(
                manufacturer: nil,
                brand: nil,
                model: cleanModel,
                deviceName: nil
            )

            return DeviceIdentity(
                manufacturer: inferredMfr,
                rawManufacturer: nil,
                brand: nil,
                model: cleanModel,
                marketName: nil,
                deviceName: nil,
                osVersion: nil,
                lastUpdatedAt: now
            )
        }
        return nil
    }

    private static func decodeADBDeviceToken(_ token: String) -> String {
        // ADB replaces spaces with '_' in `adb devices -l` model fields.
        token.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum ADBListedDeviceState: Equatable {
        case device
        case unauthorized
        case offline
        case other(String)
        case notFound
    }

    /// Inspects `adb devices -l` output and returns the connection state for `serial`.
    static func parseADBDeviceState(_ output: String, matchingSerial serial: String) -> ADBListedDeviceState {
        let targetSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetSerial.isEmpty else { return .notFound }

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.lowercased().hasPrefix("list of devices") else {
                continue
            }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2, tokens[0] == targetSerial else { continue }
            switch tokens[1].lowercased() {
            case "device": return .device
            case "unauthorized": return .unauthorized
            case "offline": return .offline
            default: return .other(tokens[1])
            }
        }
        return .notFound
    }

    /// Parses the key=value output produced by `adbFastGetpropShellCommand`, `adbProbeShellCommand`,
    /// or raw `getprop` lines. Resilient against stray heap garbage inserted between chunks by `adb-mobile`.
    static func parseADBGetpropOutput(_ output: String, now: Date = Date()) -> DeviceIdentity? {
        var values: [String: String] = [:]

        // Pass 1: Extract sentinel-delimited `@@IDK:<key>=<value>@@` tokens anywhere in the buffer.
        // This is 100% immune to stray chunk-tail bytes emitted by adb-mobile's capture_printf.
        if let regex = try? NSRegularExpression(pattern: #"@@IDK:([a-zA-Z0-9_.]+)=([^@\r\n]*)@@"#, options: []) {
            let nsOutput = output as NSString
            let matches = regex.matches(in: output, options: [], range: NSRange(location: 0, length: nsOutput.length))
            for match in matches where match.numberOfRanges == 3 {
                let key = nsOutput.substring(with: match.range(at: 1))
                let val = nsOutput.substring(with: match.range(at: 2))
                if let clean = sanitizeValue(val) {
                    values[key] = clean
                }
            }
        }

        // Pass 2: Standard line-based parsing for `[key]: [value]` and plain `key=value` formats,
        // plus suffix recovery for known keys if a line was prefixed with stray chunk-tail bytes.
        let knownKeys: [String] = [
            "manufacturer", "brand", "model", "marketname",
            "vendor_marketname", "oplus_marketname", "marketing_name",
            "odm_marketname", "vivo_marketname", "oppo_marketname",
            "persist_device_name", "os_version",
            "serialno", "boot_serialno", "android_id",
            "settings_device_name", "settings_bluetooth_name"
        ]

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            // Support `[ro.product.model]: [Pixel 8 Pro]` format from plain `getprop`
            if line.hasPrefix("["), let sepRange = line.range(of: "]: [") {
                let key = String(line[line.index(after: line.startIndex)..<sepRange.lowerBound])
                var val = String(line[sepRange.upperBound...])
                if val.hasSuffix("]") {
                    val = String(val.dropLast())
                }
                if values[key] == nil, let clean = sanitizeValue(val) {
                    values[key] = clean
                }
                continue
            }

            // Skip sentinel lines already extracted above
            if line.contains("@@IDK:") {
                continue
            }

            // Support `key=value` format from plain shell output
            if let eqIdx = line.firstIndex(of: "=") {
                let rawKey = String(line[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(line[line.index(after: eqIdx)...])
                if knownKeys.contains(rawKey) || rawKey.hasPrefix("ro.") || rawKey.hasPrefix("persist.") {
                    if values[rawKey] == nil, let clean = sanitizeValue(val) {
                        values[rawKey] = clean
                    }
                    continue
                }
            }

            // Recover known keys even when prefixed by garbage bytes containing earlier `=` signs
            // (e.g. `$(getprop ...); echo brand=$(getprop ...)oplus_marketname=一加 13T`)
            if let lastEqIdx = line.lastIndex(of: "=") {
                let rawKey = String(line[..<lastEqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(line[line.index(after: lastEqIdx)...])
                for key in knownKeys {
                    if rawKey.hasSuffix(key), values[key] == nil, let clean = sanitizeValue(val) {
                        values[key] = clean
                        break
                    }
                }
            }
        }

        let rawManufacturer = values["manufacturer"] ?? values["ro.product.manufacturer"]
        let brand = values["brand"] ?? values["ro.product.brand"]
        let model = values["model"] ?? values["ro.product.model"]
        let osVersion = values["os_version"] ?? values["ro.build.version.release"]

        // Priority order for marketing name across Xiaomi/OPPO/OnePlus/Huawei/Honor/vivo/ODM ROMs
        let marketNameCandidates: [String?] = [
            values["marketname"],
            values["ro.product.marketname"],
            values["vendor_marketname"],
            values["ro.product.vendor.marketname"],
            values["oplus_marketname"],
            values["ro.vendor.oplus.market.name"],
            values["marketing_name"],
            values["ro.config.marketing_name"],
            values["odm_marketname"],
            values["ro.product.odm.marketname"],
            values["vivo_marketname"],
            values["ro.vivo.market.name"],
            values["oppo_marketname"],
            values["ro.oppo.market.name"]
        ]
        let marketName = marketNameCandidates.compactMap { sanitizeValue($0) }.first

        // Priority order for user-assigned device name
        let deviceNameCandidates: [String?] = [
            values["settings_device_name"],
            values["persist_device_name"],
            values["persist.sys.device_name"],
            values["settings_bluetooth_name"]
        ]
        let deviceName = deviceNameCandidates.compactMap { sanitizeValue($0) }.first

        let normalizedMfr = normalizeManufacturer(
            manufacturer: rawManufacturer,
            brand: brand,
            model: marketName ?? model,
            deviceName: deviceName
        )

        let hardwareSerial = sanitizeHardwareSerial(
            values["serialno"] ?? values["ro.serialno"] ?? values["boot_serialno"] ?? values["ro.boot.serialno"]
        )
        let androidId = sanitizeAndroidId(values["android_id"])

        let identity = DeviceIdentity(
            manufacturer: normalizedMfr,
            rawManufacturer: rawManufacturer,
            brand: brand,
            model: model,
            marketName: marketName,
            deviceName: deviceName,
            osVersion: osVersion,
            hardwareSerial: hardwareSerial,
            androidId: androidId,
            lastUpdatedAt: now
        )

        return identity.isEmpty ? nil : identity
    }

    /// Parses a VNC server desktop name (e.g., "MacBook Pro", "ethan@ubuntu:1", "DESKTOP-WORK (10.0.0.5)").
    static func parseVNCDesktopName(_ desktopName: String?, host: String? = nil, now: Date = Date()) -> DeviceIdentity? {
        guard var cleaned = sanitizeValue(desktopName) else {
            return host.flatMap { inferFromHost($0, deviceType: .vnc, now: now) }
        }

        // Remove trailing " (IP)" or ":0" display suffix commonly appended by VNC servers
        if let parenRange = cleaned.range(of: #"\s*\(\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\)$"#, options: .regularExpression) {
            cleaned.removeSubrange(parenRange)
        }
        if let displayRange = cleaned.range(of: #":\d+$"#, options: .regularExpression) {
            cleaned.removeSubrange(displayRange)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else {
            return host.flatMap { inferFromHost($0, deviceType: .vnc, now: now) }
        }

        let inferredMfr = normalizeManufacturer(
            manufacturer: nil,
            brand: nil,
            model: nil,
            deviceName: cleaned
        ) ?? host.flatMap { inferManufacturerFromText($0) }

        return DeviceIdentity(
            manufacturer: inferredMfr,
            rawManufacturer: nil,
            brand: nil,
            model: nil,
            marketName: nil,
            deviceName: cleaned,
            osVersion: nil,
            lastUpdatedAt: now
        )
    }

    /// Lightweight offline inference from mDNS/Bonjour or descriptive hostnames (e.g. `Galaxy-S24.local`).
    /// Returns nil for bare IP addresses so unknown devices are never mislabeled.
    static func inferFromHost(_ rawHost: String, deviceType: SessionDeviceType, now: Date = Date()) -> DeviceIdentity? {
        var host = rawHost
            .replacingOccurrences(of: "adb://", with: "")
            .replacingOccurrences(of: "vnc://", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !host.isEmpty else { return nil }

        // Ignore raw IPv4 / IPv6 addresses
        if isIPAddress(host) {
            return nil
        }

        let isMDNS = host.lowercased().hasSuffix(".local")
        if isMDNS {
            host = String(host.dropLast(6))
        } else if let dotIndex = host.firstIndex(of: ".") {
            host = String(host[..<dotIndex])
        }

        let readable = host
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let cleanName = sanitizeValue(readable) else { return nil }
        let inferredMfr = inferManufacturerFromText(cleanName)

        // Only produce an offline identity if it's an mDNS host or matched a verified manufacturer keyword
        guard isMDNS || inferredMfr != nil else { return nil }

        return DeviceIdentity(
            manufacturer: inferredMfr,
            rawManufacturer: nil,
            brand: nil,
            model: nil,
            marketName: nil,
            deviceName: cleanName,
            osVersion: nil,
            lastUpdatedAt: now
        )
    }

    private static func isIPAddress(_ host: String) -> Bool {
        // IPv4 check
        let v4Parts = host.split(separator: ".")
        if v4Parts.count == 4 && v4Parts.allSatisfy({ part in
            guard let n = Int(part), n >= 0 && n <= 255 else { return false }
            return true
        }) {
            return true
        }
        // IPv6 check
        if host.contains(":") {
            return true
        }
        return false
    }
}
