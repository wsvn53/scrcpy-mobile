//
//  ADBDiscoveryService.swift
//  Scrcpy Remote
//
//  Dual-channel ADB device discovery & auto-sync engine:
//  1. Real-time Bonjour/mDNS browsing across all three standard ADB services:
//     - `_adb-tls-connect._tcp.` (Android 11+ wireless debugging random ports)
//     - `_adb-tls-pairing._tcp.` (Android 11+ wireless pairing services)
//     - `_adb._tcp.`             (Legacy ADB mDNS advertisements)
//  2. Lightweight concurrent Wi-Fi private-subnet TCP 5555 fallback scan.
//  3. Safe, deduplicated auto-add / dynamic-port refresh / user-deletion ignore list.
//

import Combine
import Darwin
import Foundation

// MARK: - Discovery Kind & Model

enum ADBDiscoveryKind: String, Codable, CaseIterable, Hashable {
    case tlsConnect = "mdns_tls"
    case tlsPairing = "mdns_pairing"
    case legacyMDNS = "mdns_legacy"
    case lanPort5555 = "lan_5555"

    var isConnectable: Bool {
        self != .tlsPairing
    }

    var bonjourServiceType: String? {
        switch self {
        case .tlsConnect: return "_adb-tls-connect._tcp."
        case .tlsPairing: return "_adb-tls-pairing._tcp."
        case .legacyMDNS: return "_adb._tcp."
        case .lanPort5555: return nil
        }
    }

    var localizedBadgeTitle: String {
        switch self {
        case .tlsConnect:
            return NSLocalizedString("Wireless ADB", comment: "Discovery source badge: mDNS TLS wireless debugging")
        case .tlsPairing:
            return NSLocalizedString("Ready to Pair", comment: "Discovery source badge: mDNS pairing service")
        case .legacyMDNS:
            return NSLocalizedString("mDNS ADB", comment: "Discovery source badge: legacy _adb._tcp.")
        case .lanPort5555:
            return NSLocalizedString("LAN 5555", comment: "Discovery source badge: subnet port 5555 scan")
        }
    }
}

struct DiscoveredADBService: Identifiable, Equatable, Hashable {
    let kind: ADBDiscoveryKind
    let serviceName: String
    let host: String
    let port: Int
    let txtRecord: [String: String]
    let discoveredAt: Date
    var adbGUID: String? = nil
    var alternateEndpoints: [String] = []

    var id: String {
        let key = serviceName.isEmpty ? "\(host):\(port)" : serviceName.lowercased()
        return "\(kind.rawValue)::\(key)"
    }

    var endpointDisplay: String {
        "\(host):\(port)"
    }

    /// Stable device-level key derived from AOSP mDNS service name or pairing GUID
    /// (e.g. `adb-3B221FDH20001X-aBcDeF` -> `serial:3b221fdh20001x`).
    var canonicalDeviceKey: String? {
        if let guid = adbGUID {
            if let serial = DeviceIdentityResolver.extractADBGUIDSerial(from: guid) {
                return "serial:\(serial.lowercased())"
            }
            if let clean = DeviceIdentityResolver.sanitizeValue(guid) {
                return "guid:\(clean.lowercased())"
            }
        }
        if let serial = DeviceIdentityResolver.extractADBGUIDSerial(from: serviceName) {
            return "serial:\(serial.lowercased())"
        }
        if let txtSerial = DeviceIdentityResolver.sanitizeHardwareSerial(txtRecord["serial"] ?? txtRecord["s"]) {
            return "serial:\(txtSerial.lowercased())"
        }
        return nil
    }

    var inferredIdentity: DeviceIdentity? {
        let txtModel = txtRecord["model"] ?? txtRecord["md"]
        let txtName = txtRecord["name"] ?? txtRecord["n"]
        let txtVersion = txtRecord["v"]
        let extractedSerial = DeviceIdentityResolver.extractADBGUIDSerial(from: adbGUID ?? serviceName)
            ?? DeviceIdentityResolver.sanitizeHardwareSerial(txtRecord["serial"] ?? txtRecord["s"])

        if txtModel != nil || txtName != nil || extractedSerial != nil || adbGUID != nil {
            let inferredMfr = DeviceIdentityResolver.normalizeManufacturer(
                manufacturer: nil,
                brand: nil,
                model: txtModel,
                deviceName: txtName
            )
            let identity = DeviceIdentity(
                manufacturer: inferredMfr,
                model: txtModel,
                deviceName: txtName,
                osVersion: txtVersion,
                hardwareSerial: extractedSerial,
                adbGUID: adbGUID,
                lastUpdatedAt: discoveredAt
            )
            if !identity.isEmpty {
                return identity
            }
        }
        return DeviceIdentityResolver.inferFromHost(host, deviceType: .adb)
    }

    var displayTitle: String {
        if let name = inferredIdentity?.preferredAutoTitle, !name.isEmpty {
            return name
        }
        if !serviceName.isEmpty {
            return serviceName
        }
        return endpointDisplay
    }
}

// MARK: - Pure Subnet & Address Math (Unit-Tested)

enum LANSubnetScannerMath {

    /// Parses a dotted IPv4 string into a host-order UInt32.
    static func parseIPv4(_ ip: String) -> UInt32? {
        let parts = ip.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  let octet = UInt32(part), octet <= 255 else {
                return nil
            }
            // Reject leading zeros like "01" except plain "0"
            if part.count > 1 && part.first == "0" {
                return nil
            }
            value = (value << 8) | octet
        }
        return value
    }

    static func formatIPv4(_ value: UInt32) -> String {
        let a = (value >> 24) & 0xFF
        let b = (value >> 16) & 0xFF
        let c = (value >> 8) & 0xFF
        let d = value & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    /// Strict RFC 1918 private IPv4 check (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`).
    /// Rejects loopback (`127.x`), link-local (`169.254.x`), CGNAT, and all public IPs.
    static func isPrivateIPv4(_ ip: String) -> Bool {
        guard let addr = parseIPv4(ip) else { return false }
        return isPrivateIPv4(addr)
    }

    static func isPrivateIPv4(_ addr: UInt32) -> Bool {
        let first = (addr >> 24) & 0xFF
        let second = (addr >> 16) & 0xFF
        if first == 10 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 192 && second == 168 { return true }
        return false
    }

    /// Validates that a netmask is a contiguous CIDR mask (e.g. `255.255.255.0`).
    static func isValidContiguousNetmask(_ mask: UInt32) -> Bool {
        guard mask != 0 else { return false }
        let inverted = ~mask
        return (inverted & (inverted &+ 1)) == 0
    }

    /// Computes candidate IPv4 hosts in the local private Wi-Fi subnet.
    /// - Strictly rejects non-private IPv4 addresses or invalid netmasks.
    /// - Caps large subnets (e.g. `/16` or `/22`) to the local `/24` block so at most `maxHosts` (254) hosts are scanned.
    /// - Excludes network address, broadcast address, and `localIP` itself.
    static func computeScanTargets(
        localIP: String,
        netmask: String,
        maxHosts: Int = 254
    ) -> [String] {
        guard maxHosts > 0,
              let ipVal = parseIPv4(localIP),
              let rawMask = parseIPv4(netmask),
              isPrivateIPv4(ipVal),
              isValidContiguousNetmask(rawMask) else {
            return []
        }

        // If subnet is larger than /24, clamp to the local /24 so scan stays fast & bounded
        let slash24Mask: UInt32 = 0xFFFF_FF00
        let effectiveMask: UInt32 = rawMask < slash24Mask ? slash24Mask : rawMask

        let network = ipVal & effectiveMask
        let broadcast = network | ~effectiveMask

        // /31 or /32 has no usable host range
        guard broadcast > network &+ 1 else {
            return []
        }

        var targets: [String] = []
        let hostCount = Int(min(UInt64(broadcast - network - 1), UInt64(maxHosts)))
        targets.reserveCapacity(hostCount)

        var candidate = network &+ 1
        while candidate < broadcast && targets.count < maxHosts {
            if candidate != ipVal {
                targets.append(formatIPv4(candidate))
            }
            candidate &+= 1
        }

        return targets
    }

    /// Strips any IPv6 interface scope suffix (`%en0`) and chooses the best usable address:
    /// 1. Private IPv4
    /// 2. Any non-loopback IPv4
    /// 3. Non-link-local, non-loopback IPv6 (without `%scope`)
    static func selectPreferredAddress(from rawAddresses: [String]) -> String? {
        var privateIPv4s: [String] = []
        var otherIPv4s: [String] = []
        var usableIPv6s: [String] = []

        for raw in rawAddresses {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Strip scope identifier like `fe80::1%en0`
            let cleaned = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed
            guard !cleaned.isEmpty else { continue }

            if let v4 = parseIPv4(cleaned) {
                let firstOctet = (v4 >> 24) & 0xFF
                if v4 == 0 || firstOctet == 127 { continue }
                if firstOctet == 169 && ((v4 >> 16) & 0xFF) == 254 { continue }
                if isPrivateIPv4(v4) {
                    privateIPv4s.append(cleaned)
                } else {
                    otherIPv4s.append(cleaned)
                }
            } else if cleaned.contains(":") {
                let lower = cleaned.lowercased()
                if lower == "::1" || lower == "::" || lower.hasPrefix("fe80:") {
                    continue
                }
                usableIPv6s.append(cleaned)
            }
        }

        return privateIPv4s.first ?? otherIPv4s.first ?? usableIPv6s.first
    }
}

// MARK: - Deleted Auto-Discovered Device Ignore Store

final class ADBIgnoredDeviceStore {
    private let defaults: UserDefaults
    private let hostsKey: String
    private let serviceNamesKey: String
    private let lock = NSLock()

    init(
        defaults: UserDefaults = .standard,
        keyPrefix: String = "com.scrcpy.remote.adb.discovery.ignored"
    ) {
        self.defaults = defaults
        self.hostsKey = "\(keyPrefix).hosts"
        self.serviceNamesKey = "\(keyPrefix).services"
    }

    var ignoredHosts: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(defaults.stringArray(forKey: hostsKey) ?? [])
    }

    var ignoredServiceNames: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(defaults.stringArray(forKey: serviceNamesKey) ?? [])
    }

    var totalIgnoredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let hosts = Set(defaults.stringArray(forKey: hostsKey) ?? [])
        let services = Set(defaults.stringArray(forKey: serviceNamesKey) ?? [])
        return max(hosts.count, services.count)
    }

    func ignore(host: String?, serviceName: String?) {
        lock.lock()
        defer { lock.unlock() }

        if let normalizedHost = Self.normalize(host) {
            var hosts = Set(defaults.stringArray(forKey: hostsKey) ?? [])
            hosts.insert(normalizedHost)
            defaults.set(Array(hosts), forKey: hostsKey)
        }
        if let normalizedService = Self.normalize(serviceName) {
            var services = Set(defaults.stringArray(forKey: serviceNamesKey) ?? [])
            services.insert(normalizedService)
            defaults.set(Array(services), forKey: serviceNamesKey)
        }
    }

    func unignore(host: String?, serviceName: String?) {
        lock.lock()
        defer { lock.unlock() }

        if let normalizedHost = Self.normalize(host) {
            var hosts = Set(defaults.stringArray(forKey: hostsKey) ?? [])
            hosts.remove(normalizedHost)
            defaults.set(Array(hosts), forKey: hostsKey)
        }
        if let normalizedService = Self.normalize(serviceName) {
            var services = Set(defaults.stringArray(forKey: serviceNamesKey) ?? [])
            services.remove(normalizedService)
            defaults.set(Array(services), forKey: serviceNamesKey)
        }
    }

    func isIgnored(host: String?, serviceName: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let normalizedService = Self.normalize(serviceName) {
            let services = Set(defaults.stringArray(forKey: serviceNamesKey) ?? [])
            if services.contains(normalizedService) {
                return true
            }
        }
        if let normalizedHost = Self.normalize(host) {
            let hosts = Set(defaults.stringArray(forKey: hostsKey) ?? [])
            if hosts.contains(normalizedHost) {
                return true
            }
        }
        return false
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: hostsKey)
        defaults.removeObject(forKey: serviceNamesKey)
    }

    static func normalize(_ value: String?) -> String? {
        guard let raw = value else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "adb://", with: "")
            .replacingOccurrences(of: "vnc://", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return cleaned.isEmpty ? nil : cleaned
    }
}

// MARK: - Pure Session Auto-Sync Policy (Unit-Tested)

enum SessionDiscoverySyncDecision: Equatable {
    case ignoreNotConnectable
    case ignoreDeleted
    case noChange(existingSessionId: UUID)
    case updateEndpoint(existingSessionId: UUID, newHost: String, newPort: String, newServiceName: String?)
    case addNew(host: String, port: String, discoverySource: String, serviceName: String?)
}

enum SessionDiscoverySyncPolicy {

    /// Pure reconciliation decision between a newly discovered ADB service and the user's saved sessions.
    /// Rules:
    /// 1. Pairing-only services (`_adb-tls-pairing._tcp.`) are never added as connectable cards.
    /// 2. Respects the user's deleted-device ignore list (unless explicitly cleared or QR-paired).
    /// 3. Never duplicates an existing `host + port` ADB session (manual or automatic).
    /// 4. Smoothly updates dynamic random ports on existing auto-discovered wireless ADB sessions
    ///    matched by `discoveryServiceName` or same-host wireless auto-session.
    /// 5. Protects manually created sessions: never silently mutates a manual session's port.
    /// 6. Treats LAN 5555 fallback scans conservatively: if the same host already has any ADB session
    ///    (manual or auto wireless), does not spawn a redundant 5555 duplicate card.
    static func reconcile(
        discovered: DiscoveredADBService,
        existingSessions: [ScrcpySessionModel],
        ignoredHosts: Set<String>,
        ignoredServiceNames: Set<String>
    ) -> SessionDiscoverySyncDecision {
        guard discovered.kind.isConnectable else {
            return .ignoreNotConnectable
        }

        let cleanHost = discovered.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostLower = cleanHost.lowercased()
        let portString = String(discovered.port)
        let serviceName = discovered.serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let serviceLower = serviceName.lowercased()

        guard !cleanHost.isEmpty, discovered.port > 0, discovered.port <= 65535 else {
            return .ignoreNotConnectable
        }

        if ignoredHosts.contains(hostLower) || (!serviceLower.isEmpty && ignoredServiceNames.contains(serviceLower)) {
            return .ignoreDeleted
        }

        let adbSessions = existingSessions.filter { $0.deviceType == .adb && !$0.useTailscale }

        // Rule 0: Canonical physical device match (survives DHCP IP changes & dynamic port rotations!)
        if let canonicalKey = discovered.canonicalDeviceKey,
           let matchedPhysical = adbSessions.first(where: { $0.isSamePhysicalDevice(as: canonicalKey) }) {
            let sameEndpoint = matchedPhysical.hostReal.lowercased() == hostLower &&
                matchedPhysical.port.trimmingCharacters(in: .whitespacesAndNewlines) == portString
            if sameEndpoint {
                return .noChange(existingSessionId: matchedPhysical.id)
            }
            if matchedPhysical.isAutoDiscovered || discovered.kind == .tlsConnect {
                return .updateEndpoint(
                    existingSessionId: matchedPhysical.id,
                    newHost: cleanHost,
                    newPort: portString,
                    newServiceName: serviceName.isEmpty ? matchedPhysical.discoveryServiceName : serviceName
                )
            }
        }

        // Rule 1: Exact host + port match (manual or automatic) -> reuse, never duplicate
        if let exact = adbSessions.first(where: {
            $0.hostReal.lowercased() == hostLower && $0.port.trimmingCharacters(in: .whitespacesAndNewlines) == portString
        }) {
            return .noChange(existingSessionId: exact.id)
        }

        // Rule 2: Same Bonjour serviceName on an existing auto-discovered session -> smooth host/port update
        if !serviceLower.isEmpty,
           let matchedByService = adbSessions.first(where: {
               $0.isAutoDiscovered &&
               ($0.discoveryServiceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == serviceLower)
           }) {
            return .updateEndpoint(
                existingSessionId: matchedByService.id,
                newHost: cleanHost,
                newPort: portString,
                newServiceName: serviceName
            )
        }

        // Rule 3: Same host with an existing auto-discovered wireless TLS session -> update its random port
        if discovered.kind == .tlsConnect,
           let wirelessAuto = adbSessions.first(where: {
               $0.hostReal.lowercased() == hostLower && $0.isWirelessDebuggingAutoSession
           }) {
            return .updateEndpoint(
                existingSessionId: wirelessAuto.id,
                newHost: cleanHost,
                newPort: portString,
                newServiceName: serviceName.isEmpty ? wirelessAuto.discoveryServiceName : serviceName
            )
        }

        // Rule 4: Legacy mDNS `_adb._tcp.` on same host with an existing auto legacy session -> update port
        if discovered.kind == .legacyMDNS,
           let legacyAuto = adbSessions.first(where: {
               $0.hostReal.lowercased() == hostLower && $0.discoverySource == ADBDiscoveryKind.legacyMDNS.rawValue
           }) {
            return .updateEndpoint(
                existingSessionId: legacyAuto.id,
                newHost: cleanHost,
                newPort: portString,
                newServiceName: serviceName.isEmpty ? legacyAuto.discoveryServiceName : serviceName
            )
        }

        // Rule 5: LAN 5555 fallback scan does not add a duplicate card if the same host already has any ADB session
        if discovered.kind == .lanPort5555,
           let existingOnHost = adbSessions.first(where: { $0.hostReal.lowercased() == hostLower }) {
            return .noChange(existingSessionId: existingOnHost.id)
        }

        // Rule 6: Otherwise add as a new auto-discovered ADB session (leaving any manual session untouched)
        return .addNew(
            host: cleanHost,
            port: portString,
            discoverySource: discovered.kind.rawValue,
            serviceName: serviceName.isEmpty ? nil : serviceName
        )
    }
}

// MARK: - Runtime Discovery & Auto-Sync Service

final class ADBDiscoveryService: NSObject, ObservableObject, @unchecked Sendable {
    static let shared = ADBDiscoveryService()

    @Published private(set) var discoveredServices: [DiscoveredADBService] = []
    @Published private(set) var isBrowsingMDNS: Bool = false
    @Published private(set) var isScanningLAN: Bool = false
    @Published private(set) var lastScanDate: Date? = nil
    @Published private(set) var recentAutoAddedMessage: String? = nil
    @Published private(set) var ignoredDeviceCount: Int = 0
    @Published private(set) var lastLANScanNote: String? = nil

    var connectableServices: [DiscoveredADBService] {
        discoveredServices
            .filter { $0.kind.isConnectable }
            .sorted { lhs, rhs in
                if lhs.kind != rhs.kind {
                    return sortPriority(lhs.kind) < sortPriority(rhs.kind)
                }
                return lhs.host < rhs.host
            }
    }

    /// Deduplicated LAN ADB devices grouped by canonical device key (fallback: host IP),
    /// preferring TLS Connect > legacy mDNS > port 5555 so one phone never shows multiple rows.
    var connectableDevices: [DiscoveredADBService] {
        let sorted = connectableServices
        var grouped: [String: DiscoveredADBService] = [:]
        var orderedKeys: [String] = []

        for service in sorted {
            let key = service.canonicalDeviceKey ?? "host:\(service.host.lowercased())"
            if var existing = grouped[key] {
                if existing.endpointDisplay != service.endpointDisplay,
                   !existing.alternateEndpoints.contains(service.endpointDisplay) {
                    existing.alternateEndpoints.append(service.endpointDisplay)
                }
                if existing.adbGUID == nil, let g = service.adbGUID {
                    existing.adbGUID = g
                }
                grouped[key] = existing
            } else {
                var copy = service
                copy.alternateEndpoints = []
                grouped[key] = copy
                orderedKeys.append(key)
            }
        }
        return orderedKeys.compactMap { grouped[$0] }
    }

    /// Connectable LAN devices that are NOT yet saved to the user's persistent list.
    func unsavedConnectableDevices(excluding savedSessions: [ScrcpySessionModel]) -> [DiscoveredADBService] {
        connectableDevices.filter { service in
            !ignoredStore.isIgnored(host: service.host, serviceName: service.serviceName) &&
            matchingSavedSession(for: service, in: savedSessions) == nil
        }
    }

    /// Returns the saved session matching a discovered LAN service by canonical device key first,
    /// then mDNS service name, then exact endpoint.
    func matchingSavedSession(
        for service: DiscoveredADBService,
        in sessions: [ScrcpySessionModel]
    ) -> ScrcpySessionModel? {
        let adbSessions = sessions.filter { $0.deviceType == .adb && !$0.useTailscale }
        if let key = service.canonicalDeviceKey,
           let matched = adbSessions.first(where: { $0.isSamePhysicalDevice(as: key) }) {
            return matched
        }
        let serviceLower = service.serviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !serviceLower.isEmpty,
           let matched = adbSessions.first(where: {
               $0.discoveryServiceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == serviceLower
           }) {
            return matched
        }
        let hostLower = service.host.lowercased()
        let portString = String(service.port)
        return adbSessions.first(where: {
            $0.hostReal.lowercased() == hostLower &&
            $0.port.trimmingCharacters(in: .whitespacesAndNewlines) == portString
        })
    }

    /// Returns the currently online LAN endpoint matching a saved device card, if any.
    func activeDiscoveredEndpoint(for session: ScrcpySessionModel) -> DiscoveredADBService? {
        guard session.deviceType == .adb && !session.useTailscale else { return nil }
        if let key = session.effectiveCanonicalDeviceKey,
           let byKey = connectableDevices.first(where: {
               $0.canonicalDeviceKey == key ||
               (knownIdentityByEndpoint[$0.endpointDisplay.lowercased()]?.canonicalDeviceKey == key)
           }) {
            return byKey
        }
        let serviceLower = session.discoveryServiceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !serviceLower.isEmpty,
           let byService = connectableDevices.first(where: {
               $0.serviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == serviceLower
           }) {
            return byService
        }
        let hostLower = session.hostReal.lowercased()
        let portString = session.port.trimmingCharacters(in: .whitespacesAndNewlines)
        return connectableDevices.first(where: {
            $0.host.lowercased() == hostLower && String($0.port) == portString
        })
    }

    private var knownGUIDByHost: [String: String] = [:]
    private var knownIdentityByEndpoint: [String: DeviceIdentity] = [:]
    private var knownMDNSConnectableHosts: Set<String> = []

    func recordPairedDeviceGUID(_ guid: String?, forHost host: String) {
        guard let guid = DeviceIdentityResolver.sanitizeValue(guid) else { return }
        let hostLower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !hostLower.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.knownGUIDByHost[hostLower] = guid
            for (k, var svc) in self.servicesByKey where svc.host.lowercased() == hostLower {
                if svc.adbGUID == nil {
                    svc.adbGUID = guid
                    self.servicesByKey[k] = svc
                }
            }
            self.publishSortedServicesOnMain()
        }
    }

    func recordDiscoveredIdentity(_ identity: DeviceIdentity?, forHost host: String, port: Int) {
        guard let identity, !identity.isEmpty else { return }
        let epKey = "\(host.trimmingCharacters(in: .whitespacesAndNewlines)):\(port)".lowercased()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let merged = self.knownIdentityByEndpoint[epKey]?.merged(with: identity) ?? identity
            self.knownIdentityByEndpoint[epKey] = merged
            if let guid = merged.adbGUID {
                self.knownGUIDByHost[host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = guid
            }
            self.publishSortedServicesOnMain()
        }
    }

    /// Creates a transient, UNSAVED `ScrcpySessionModel` for direct LAN connection without
    /// persisting anything into `SessionManager`.
    func makeTemporarySession(for service: DiscoveredADBService) -> ScrcpySessionModel {
        let model = ScrcpySessionModel(host: "adb://\(service.host)", port: String(service.port), sessionName: "")
        model.hasCustomSessionName = false
        model.discoverySource = service.kind.rawValue
        model.discoveryServiceName = service.serviceName.isEmpty ? nil : service.serviceName
        let epIdentity = knownIdentityByEndpoint[service.endpointDisplay.lowercased()]
        let merged = epIdentity?.merged(with: service.inferredIdentity ?? DeviceIdentity()) ?? service.inferredIdentity
        model.deviceIdentity = merged
        model.deviceCanonicalKey = merged?.canonicalDeviceKey ?? service.canonicalDeviceKey
        model.knownEndpoints = [service.endpointDisplay] + service.alternateEndpoints
        return model
    }

    /// Explicitly saves a discovered LAN device into the user's persistent list
    /// (called ONLY on deliberate user action such as long-press -> "Save to List").
    @MainActor
    @discardableResult
    func saveDiscoveredServiceToList(_ service: DiscoveredADBService) -> ScrcpySessionModel {
        let epIdentity = knownIdentityByEndpoint[service.endpointDisplay.lowercased()]
        let mergedIdentity = [service.inferredIdentity, epIdentity]
            .compactMap { $0 }
            .reduce(nil) { acc, next in acc?.merged(with: next) ?? next }
        let saved = upsertPairedSession(
            host: service.host,
            port: service.port,
            serviceName: service.serviceName.isEmpty ? nil : service.serviceName,
            inferredIdentity: mergedIdentity,
            source: service.kind.rawValue,
            canonicalKey: mergedIdentity?.canonicalDeviceKey ?? service.canonicalDeviceKey
        )
        DeviceIdentityProbeService.shared.refreshIdentityWithOutcome(for: saved) { _ in }
        return saved
    }

    /// Hides a discovered LAN device from the LAN Devices section without touching saved sessions.
    func ignoreDiscoveredService(_ service: DiscoveredADBService) {
        ignoredStore.ignore(host: service.host, serviceName: service.serviceName.isEmpty ? nil : service.serviceName)
        DispatchQueue.main.async { [weak self] in
            self?.ignoredDeviceCount = self?.ignoredStore.totalIgnoredCount ?? 0
            self?.publishSortedServicesOnMain()
        }
    }

    var pairingServices: [DiscoveredADBService] {
        discoveredServices
            .filter { $0.kind == .tlsPairing }
            .sorted { $0.discoveredAt > $1.discoveredAt }
    }

    var isScanningAny: Bool {
        isScanningLAN
    }

    private let ignoredStore = ADBIgnoredDeviceStore()
    private let scanQueue = DispatchQueue(label: "com.scrcpy.remote.adb-discovery.lan", qos: .utility, attributes: .concurrent)
    private let verifyQueue = DispatchQueue(label: "com.scrcpy.remote.adb-discovery.verify", qos: .utility)
    private let stateLock = NSLock()

    private var browsers: [ADBDiscoveryKind: NetServiceBrowser] = [:]
    private var browserKindByObjectID: [ObjectIdentifier: ADBDiscoveryKind] = [:]
    private var resolvingServices: Set<NetService> = []
    private var serviceKindByObjectID: [ObjectIdentifier: ADBDiscoveryKind] = [:]
    private var servicesByKey: [String: DiscoveredADBService] = [:]
    private var hasStartedOnce = false
    private let lanScanTokenLock = NSLock()
    private var activeLANScanToken = UUID()

    private func setActiveLANScanToken(_ token: UUID) {
        lanScanTokenLock.lock()
        activeLANScanToken = token
        lanScanTokenLock.unlock()
    }
    private var recentBannerDismissWorkItem: DispatchWorkItem?

    private override init() {
        super.init()
        ignoredDeviceCount = ignoredStore.totalIgnoredCount
    }

    // MARK: - Public Lifecycle & Scanning API

    func startMonitoring(triggerLANScan: Bool = true) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ignoredDeviceCount = self.ignoredStore.totalIgnoredCount
            if !self.isBrowsingMDNS {
                self.startBonjourBrowsingOnMain()
            }
            if triggerLANScan && (!self.hasStartedOnce || !self.isScanningLAN) {
                self.hasStartedOnce = true
                self.triggerLANPort5555Scan()
            }
        }
    }

    func stopMonitoring() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopBonjourBrowsingOnMain()
            self.setActiveLANScanToken(UUID())
            self.isScanningLAN = false
        }
    }

    func restartBonjourBrowsing() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopBonjourBrowsingOnMain()
            self.startBonjourBrowsingOnMain()
        }
    }

    func restartPairingBrowser() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !self.isBrowsingMDNS {
                self.startBonjourBrowsingOnMain()
            } else {
                self.restartSingleBrowserOnMain(for: .tlsPairing)
            }
        }
    }

    func restartConnectBrowsers() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !self.isBrowsingMDNS {
                self.startBonjourBrowsingOnMain()
            } else {
                self.restartSingleBrowserOnMain(for: .tlsConnect)
                self.restartSingleBrowserOnMain(for: .legacyMDNS)
            }
        }
    }

    /// Explicitly removes a host (and optional service name) from the manual-deletion ignore store.
    /// Used when the user actively initiates QR or pairing-code pairing with a previously removed device.
    @MainActor
    func unignorePairedDevice(host: String?, serviceName: String?) {
        ignoredStore.unignore(host: host, serviceName: serviceName)
        ignoredDeviceCount = ignoredStore.totalIgnoredCount
    }

    /// Manually triggered scan from toolbar / sheet: refreshes all 3 mDNS channels and runs a bounded Wi-Fi 5555 sweep.
    func triggerManualFullScan() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ignoredDeviceCount = self.ignoredStore.totalIgnoredCount
            self.restartBonjourBrowsing()
            self.triggerLANPort5555Scan(force: true)
        }
    }

    /// Records user's intentional deletion of an auto-discovered session so it is not immediately re-added.
    func markSessionDeleted(_ session: ScrcpySessionModel) {
        guard session.isAutoDiscovered else { return }
        ignoredStore.ignore(host: session.hostReal, serviceName: session.discoveryServiceName)
        DispatchQueue.main.async { [weak self] in
            self?.ignoredDeviceCount = self?.ignoredStore.totalIgnoredCount ?? 0
        }
    }

    /// Clears the user-deleted ignore list and immediately rescans (never auto-saves new devices).
    func restoreIgnoredDevicesAndRescan() {
        ignoredStore.clearAll()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ignoredDeviceCount = 0
            let current = Array(self.servicesByKey.values)
            for service in current where service.kind.isConnectable {
                self.updateSavedDeviceEndpointIfMatched(service)
            }
            self.publishSortedServicesOnMain()
            self.triggerManualFullScan()
        }
    }

    func dismissAutoAddedBanner() {
        DispatchQueue.main.async { [weak self] in
            self?.recentBannerDismissWorkItem?.cancel()
            self?.recentAutoAddedMessage = nil
        }
    }

    /// Explicitly adds or updates a discovered/paired device (used by QR pairing or manual tap in Nearby Devices).
    /// Clears any previous deletion ignore state for this device since the user explicitly requested it.
    @MainActor
    @discardableResult
    func upsertPairedSession(
        host: String,
        port: Int,
        serviceName: String?,
        inferredIdentity: DeviceIdentity?,
        source: String = "qr_paired",
        canonicalKey: String? = nil
    ) -> ScrcpySessionModel {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let portString = String(port)
        ignoredStore.unignore(host: cleanHost, serviceName: serviceName)
        ignoredDeviceCount = ignoredStore.totalIgnoredCount

        let existingSessions = SessionManager.shared.loadSessions()
        let hostLower = cleanHost.lowercased()
        let serviceLower = serviceName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedKey = canonicalKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? inferredIdentity?.canonicalDeviceKey
            ?? DeviceIdentityResolver.extractADBGUIDSerial(from: serviceName).map { "serial:\($0.lowercased())" }

        // 0. Canonical physical device match (keeps user configuration unified across IP/port changes)
        if let resolvedKey, !resolvedKey.isEmpty,
           let physicalMatch = existingSessions.first(where: {
               $0.deviceType == .adb && !$0.useTailscale && $0.isSamePhysicalDevice(as: resolvedKey)
           }) {
            physicalMatch.recordEndpoint(host: cleanHost, port: portString)
            physicalMatch.deviceCanonicalKey = resolvedKey
            if physicalMatch.isAutoDiscovered {
                physicalMatch.discoverySource = source
            }
            if let serviceName, !serviceName.isEmpty {
                physicalMatch.discoveryServiceName = serviceName
            }
            if let inferredIdentity, !inferredIdentity.isEmpty {
                physicalMatch.deviceIdentity = physicalMatch.deviceIdentity?.merged(with: inferredIdentity) ?? inferredIdentity
            }
            SessionManager.shared.saveSession(physicalMatch)
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
            return physicalMatch
        }

        // 1. Exact host + port match
        if let exact = existingSessions.first(where: {
            $0.deviceType == .adb && !$0.useTailscale &&
            $0.hostReal.lowercased() == hostLower && $0.port == portString
        }) {
            if exact.isAutoDiscovered {
                exact.discoverySource = source
                if let serviceName, !serviceName.isEmpty {
                    exact.discoveryServiceName = serviceName
                }
            }
            if let resolvedKey, !resolvedKey.isEmpty {
                exact.deviceCanonicalKey = resolvedKey
            }
            if let inferredIdentity, !inferredIdentity.isEmpty {
                exact.deviceIdentity = exact.deviceIdentity?.merged(with: inferredIdentity) ?? inferredIdentity
            }
            exact.recordEndpoint(host: cleanHost, port: portString)
            SessionManager.shared.saveSession(exact)
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
            return exact
        }

        // 2. Existing auto wireless session on same service or host -> update port cleanly
        if let autoMatch = existingSessions.first(where: {
            $0.deviceType == .adb && !$0.useTailscale && $0.isAutoDiscovered && (
                (serviceLower != nil && $0.discoveryServiceName?.lowercased() == serviceLower) ||
                ($0.hostReal.lowercased() == hostLower && $0.isWirelessDebuggingAutoSession)
            )
        }) {
            autoMatch.recordEndpoint(host: cleanHost, port: portString)
            autoMatch.discoverySource = source
            if let resolvedKey, !resolvedKey.isEmpty {
                autoMatch.deviceCanonicalKey = resolvedKey
            }
            if let serviceName, !serviceName.isEmpty {
                autoMatch.discoveryServiceName = serviceName
            }
            if let inferredIdentity, !inferredIdentity.isEmpty {
                autoMatch.deviceIdentity = autoMatch.deviceIdentity?.merged(with: inferredIdentity) ?? inferredIdentity
            }
            SessionManager.shared.saveSession(autoMatch)
            NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
            return autoMatch
        }

        // 3. Create new session
        let newSession = ScrcpySessionModel(host: "adb://\(cleanHost)", port: portString, sessionName: "")
        newSession.hasCustomSessionName = false
        newSession.discoverySource = source
        newSession.discoveryServiceName = serviceName
        newSession.deviceIdentity = inferredIdentity
        newSession.deviceCanonicalKey = resolvedKey
        newSession.recordEndpoint(host: cleanHost, port: portString)
        SessionManager.shared.saveSession(newSession)
        NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
        return newSession
    }

    // MARK: - Async Waiters for QR Pairing Flow

    /// Waits for a `_adb-tls-pairing._tcp.` service matching the QR code's `serviceName`.
    func waitForPairingService(
        matching expectedServiceName: String,
        timeout: TimeInterval = 15.0
    ) async -> DiscoveredADBService? {
        await MainActor.run {
            if !self.isBrowsingMDNS {
                self.startBonjourBrowsingOnMain()
            } else {
                // Re-kick pairing browser to elicit a fresh mDNS query response
                self.restartSingleBrowserOnMain(for: .tlsPairing)
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return nil }
            let found = await MainActor.run { () -> DiscoveredADBService? in
                self.pairingServices.first {
                    ADBQRPairingParser.matchesServiceName($0.serviceName, expected: expectedServiceName)
                }
            }
            if let found {
                return found
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return nil
    }

    /// After successful `adb pair`, waits for the device's `_adb-tls-connect._tcp.` or `_adb._tcp.`
    /// broadcast on the same host (falling back to checking port 5555 on that host).
    func waitForConnectableService(
        onHost host: String,
        deviceGUID: String?,
        timeout: TimeInterval = 9.0
    ) async -> DiscoveredADBService? {
        let hostLower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let guidLower = deviceGUID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let startDate = Date()
        let deadline = startDate.addingTimeInterval(timeout)
        var rekickedBrowsers = false
        var checked5555Fallback = false

        while Date() < deadline {
            if Task.isCancelled { return nil }

            let matched = await MainActor.run { () -> DiscoveredADBService? in
                let candidates = self.connectableServices
                // Prefer TLS wireless connect matching host or GUID
                if let tlsMatch = candidates.first(where: {
                    $0.kind == .tlsConnect && (
                        $0.host.lowercased() == hostLower ||
                        (guidLower != nil && $0.serviceName.lowercased().contains(guidLower!))
                    )
                }) {
                    return tlsMatch
                }
                if let anyMatch = candidates.first(where: { $0.host.lowercased() == hostLower }) {
                    return anyMatch
                }
                return nil
            }

            if let matched {
                return matched
            }

            let elapsed = Date().timeIntervalSince(startDate)

            // Re-kick connect browsers around 2.5s in case Android finishes tearing down
            // its pairing service before announcing `_adb-tls-connect._tcp.`.
            if !rekickedBrowsers && elapsed >= 2.5 {
                rekickedBrowsers = true
                restartConnectBrowsers()
            }

            // After 4.0 seconds of waiting for mDNS, also probe port 5555 on the same host as a fallback
            if !checked5555Fallback && elapsed >= 4.0 {
                checked5555Fallback = true
                if await Self.probeTCPPortOpenAsync(host: host, port: 5555, timeoutMs: 450) {
                    return DiscoveredADBService(
                        kind: .lanPort5555,
                        serviceName: "",
                        host: host,
                        port: 5555,
                        txtRecord: [:],
                        discoveredAt: Date()
                    )
                }
            }

            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // One final fallback check on port 5555 if not yet checked
        if !checked5555Fallback {
            let is5555Open = await Self.probeTCPPortOpenAsync(host: host, port: 5555, timeoutMs: 450)
            if is5555Open {
                return DiscoveredADBService(
                    kind: .lanPort5555,
                    serviceName: "",
                    host: host,
                    port: 5555,
                    txtRecord: [:],
                    discoveredAt: Date()
                )
            }
        }

        return nil
    }

    // MARK: - Bonjour / mDNS Browsing (Main Thread RunLoop)

    private func startBonjourBrowsingOnMain() {
        let kinds: [ADBDiscoveryKind] = [.tlsConnect, .tlsPairing, .legacyMDNS]
        for kind in kinds {
            startSingleBrowserOnMain(for: kind)
        }
        isBrowsingMDNS = true
    }

    private func startSingleBrowserOnMain(for kind: ADBDiscoveryKind) {
        guard let serviceType = kind.bonjourServiceType else { return }
        let browser = NetServiceBrowser()
        browser.includesPeerToPeer = false
        browser.delegate = self
        browsers[kind] = browser
        browserKindByObjectID[ObjectIdentifier(browser)] = kind
        browser.searchForServices(ofType: serviceType, inDomain: "local.")
    }

    private func restartSingleBrowserOnMain(for kind: ADBDiscoveryKind) {
        if let existing = browsers.removeValue(forKey: kind) {
            existing.stop()
            existing.delegate = nil
            browserKindByObjectID.removeValue(forKey: ObjectIdentifier(existing))
        }
        startSingleBrowserOnMain(for: kind)
    }

    private func stopBonjourBrowsingOnMain() {
        for (_, browser) in browsers {
            browser.stop()
            browser.delegate = nil
        }
        browsers.removeAll()
        browserKindByObjectID.removeAll()

        for service in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        serviceKindByObjectID.removeAll()
        isBrowsingMDNS = false
    }

    // MARK: - Wi-Fi Private Subnet TCP 5555 Fallback Scan

    func triggerLANPort5555Scan(force: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isScanningLAN && !force {
                return
            }

            guard let wifiInfo = Self.activeWiFiIPv4Interface() else {
                self.isScanningLAN = false
                self.lastLANScanNote = NSLocalizedString(
                    "Connect to a local Wi-Fi network to scan nearby devices.",
                    comment: "LAN scan skipped: not on private Wi-Fi"
                )
                return
            }

            let targets = LANSubnetScannerMath.computeScanTargets(
                localIP: wifiInfo.ip,
                netmask: wifiInfo.netmask,
                maxHosts: 254
            )
            guard !targets.isEmpty else {
                self.isScanningLAN = false
                return
            }

            let token = UUID()
            self.setActiveLANScanToken(token)
            self.isScanningLAN = true
            self.lastLANScanNote = nil

            print("🔎 [ADBDiscovery] Starting Wi-Fi 5555 fallback scan on \(wifiInfo.interfaceName) (\(wifiInfo.ip)), \(targets.count) hosts")

            self.scanQueue.async { [weak self] in
                guard let self = self else { return }
                let semaphore = DispatchSemaphore(value: 40)
                let group = DispatchGroup()
                let foundLock = NSLock()
                var openHosts: [String] = []

                for ip in targets {
                    if !self.isTokenActive(token) { break }
                    semaphore.wait()
                    group.enter()
                    self.scanQueue.async {
                        defer {
                            semaphore.signal()
                            group.leave()
                        }
                        if !self.isTokenActive(token) { return }
                        if Self.probeTCPPortOpenSync(host: ip, port: 5555, timeoutMs: 380) {
                            foundLock.lock()
                            openHosts.append(ip)
                            foundLock.unlock()
                        }
                    }
                }

                group.wait()

                guard self.isTokenActive(token) else { return }

                print("🔎 [ADBDiscovery] Wi-Fi 5555 sweep found \(openHosts.count) open host(s): \(openHosts)")

                if openHosts.isEmpty {
                    DispatchQueue.main.async {
                        guard self.isTokenActive(token) else { return }
                        self.isScanningLAN = false
                        self.lastScanDate = Date()
                    }
                    return
                }

                // Verify open port 5555 hosts via lightweight ADB check before auto-adding
                self.verifyQueue.async {
                    for host in openHosts {
                        guard self.isTokenActive(token) else { break }
                        self.verifyAndRegisterLAN5555Host(host)
                    }
                    DispatchQueue.main.async {
                        guard self.isTokenActive(token) else { return }
                        self.isScanningLAN = false
                        self.lastScanDate = Date()
                    }
                }
            }
        }
    }

    private func isTokenActive(_ token: UUID) -> Bool {
        lanScanTokenLock.lock()
        let active = (activeLANScanToken == token)
        lanScanTokenLock.unlock()
        return active
    }

    private func verifyAndRegisterLAN5555Host(_ host: String) {
        let serial = "\(host):5555"

        // If already saved as an ADB session on this host:5555, register directly without heavy probing
        let savedSessions = SessionManager.shared.loadSessions()
        let alreadySaved = savedSessions.contains {
            $0.deviceType == .adb && !$0.useTailscale &&
            $0.hostReal.lowercased() == host.lowercased() && $0.port == "5555"
        }

        // Skip speculative TCP 5555 `adb connect` on hosts already advertising mDNS ADB
        // (avoids unnecessary offline reconnect storms on Android 11+ wireless debugging devices).
        stateLock.lock()
        let hasMDNSForHost = knownMDNSConnectableHosts.contains(host.lowercased())
        stateLock.unlock()
        if hasMDNSForHost && !alreadySaved {
            return
        }

        var isConfirmedADB = alreadySaved
        var attemptedADBConnect = false

        if !isConfirmedADB {
            guard ADBClient.shared().ensureADBLaunched() else { return }
            let listenPort = Int(ADBClient.shared().listenPort)

            // First check lock-free over direct local ADB smartsocket in case transport is already attached
            if listenPort > 0,
               let probe = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 1.5) {
                defer { probe.close() }
                if (try? probe.switchTransport(serial: serial)) != nil {
                    isConfirmedADB = true
                }
            }
        }

        if !isConfirmedADB {
            attemptedADBConnect = true
            final class StringOutcomeBox: @unchecked Sendable {
                private let lock = NSLock()
                var value: String = ""
                func set(_ newValue: String) {
                    lock.lock()
                    value = newValue
                    lock.unlock()
                }
                func get() -> String {
                    lock.lock()
                    defer { lock.unlock() }
                    return value
                }
            }

            let connectSem = DispatchSemaphore(value: 0)
            let connectBox = StringOutcomeBox()
            ADBClient.shared().executeADBCommandAsync(["connect", serial]) { output, _ in
                connectBox.set(output ?? "")
                connectSem.signal()
            }
            _ = connectSem.wait(timeout: .now() + 2.5)

            let lowerConnect = connectBox.get().lowercased()
            if lowerConnect.contains("connected to") || lowerConnect.contains("already connected") {
                isConfirmedADB = true
            } else {
                // Double-check `adb devices -l` (covers unauthorized devices waiting for Android consent)
                let listSem = DispatchSemaphore(value: 0)
                let listBox = StringOutcomeBox()
                ADBClient.shared().executeADBCommandAsync(["devices", "-l"]) { output, _ in
                    listBox.set(output ?? "")
                    listSem.signal()
                }
                _ = listSem.wait(timeout: .now() + 2.0)

                let state = DeviceIdentityResolver.parseADBDeviceState(listBox.get(), matchingSerial: serial)
                if state == .device || state == .unauthorized {
                    isConfirmedADB = true
                }
            }
        }

        guard isConfirmedADB else {
            // Immediately disconnect failed speculative endpoints so libadb never spins in a
            // tight `Connection reset by peer` reconnect loop spamming logs and CPU.
            if attemptedADBConnect {
                ADBClient.shared().executeADBCommandAsync(["disconnect", serial]) { _, _ in }
            }
            print("ℹ️ [ADBDiscovery] Host \(serial) has TCP 5555 open but did not verify as ADB; skipping.")
            return
        }

        let discovered = DiscoveredADBService(
            kind: .lanPort5555,
            serviceName: "",
            host: host,
            port: 5555,
            txtRecord: [:],
            discoveredAt: Date()
        )
        DispatchQueue.main.async { [weak self] in
            self?.registerResolvedServiceOnMain(discovered)
        }
    }

    // MARK: - Registration & Saved-Device Endpoint Refresh (Never Auto-Saves New Devices)

    private func registerResolvedServiceOnMain(_ service: DiscoveredADBService) {
        var enriched = service
        let hostLower = service.host.lowercased()
        if enriched.adbGUID == nil, let cachedGUID = knownGUIDByHost[hostLower] {
            enriched.adbGUID = cachedGUID
        }
        servicesByKey[enriched.id] = enriched
        let mdnsHosts = Set(
            servicesByKey.values
                .filter { $0.kind.isConnectable && $0.kind != .lanPort5555 }
                .map { $0.host.lowercased() }
        )
        stateLock.lock()
        knownMDNSConnectableHosts = mdnsHosts
        stateLock.unlock()
        publishSortedServicesOnMain()

        if enriched.kind.isConnectable {
            updateSavedDeviceEndpointIfMatched(enriched)
        }
    }

    private func publishSortedServicesOnMain() {
        discoveredServices = Array(servicesByKey.values).sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return sortPriority(lhs.kind) < sortPriority(rhs.kind)
            }
            if lhs.host != rhs.host {
                return lhs.host < rhs.host
            }
            return lhs.port < rhs.port
        }
    }

    /// Updates ONLY already-saved matching devices when their IP or dynamic wireless port rotates.
    /// Newly discovered LAN devices remain strictly in `discoveredServices` until the user explicitly
    /// saves them via long-press -> "Save to List".
    private func updateSavedDeviceEndpointIfMatched(_ service: DiscoveredADBService) {
        guard !ignoredStore.isIgnored(host: service.host, serviceName: service.serviceName) else {
            return
        }
        let epIdentity = knownIdentityByEndpoint[service.endpointDisplay.lowercased()]
        let mergedIdentity = [service.inferredIdentity, epIdentity]
            .compactMap { $0 }
            .reduce(nil) { acc, next in acc?.merged(with: next) ?? next }
        let canonicalKey = mergedIdentity?.canonicalDeviceKey ?? service.canonicalDeviceKey

        guard let updated = SessionManager.shared.updateEndpointForSavedDevice(
            canonicalKey: canonicalKey,
            host: service.host,
            port: String(service.port),
            serviceName: service.serviceName.isEmpty ? nil : service.serviceName,
            inferredIdentity: mergedIdentity
        ) else {
            return
        }

        if updated.deviceIdentity == nil || updated.deviceIdentity?.isEmpty == true || updated.deviceCanonicalKey == nil {
            DeviceIdentityProbeService.shared.refreshIdentityWithOutcome(for: updated) { _ in }
        }
    }

    private func showAutoDiscoveryBanner(_ message: String) {
        recentBannerDismissWorkItem?.cancel()
        recentAutoAddedMessage = message
        let workItem = DispatchWorkItem { [weak self] in
            self?.recentAutoAddedMessage = nil
        }
        recentBannerDismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: workItem)
    }

    private func sortPriority(_ kind: ADBDiscoveryKind) -> Int {
        switch kind {
        case .tlsConnect: return 0
        case .legacyMDNS: return 1
        case .lanPort5555: return 2
        case .tlsPairing: return 3
        }
    }

    // MARK: - Low-Level Wi-Fi Interface & Non-Blocking TCP Probe

    private struct WiFiInterfaceInfo {
        let interfaceName: String
        let ip: String
        let netmask: String
    }

    /// Reads the active local Wi-Fi IPv4 interface (`en0` preferred). Never returns cellular (`pdp_ip*`) or public IPs.
    private static func activeWiFiIPv4Interface() -> WiFiInterfaceInfo? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return nil
        }
        defer { freeifaddrs(ifaddr) }

        var preferredEn0: WiFiInterfaceInfo?
        var fallbackEn: WiFiInterfaceInfo?

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, isRunning, !isLoopback else { continue }

            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  let maskAddr = current.pointee.ifa_netmask else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            // Strictly allow Ethernet/Wi-Fi interfaces (`en*`); exclude cellular (`pdp_ip*`), VPN (`utun*`), AWDL, etc.
            guard name.hasPrefix("en") else { continue }

            var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var maskBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))

            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var sinMask = maskAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }

            guard inet_ntop(AF_INET, &sin, &ipBuffer, socklen_t(INET_ADDRSTRLEN)) != nil,
                  inet_ntop(AF_INET, &sinMask, &maskBuffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }

            let ipString = String(cString: ipBuffer)
            let maskString = String(cString: maskBuffer)
            guard LANSubnetScannerMath.isPrivateIPv4(ipString) else { continue }

            let info = WiFiInterfaceInfo(interfaceName: name, ip: ipString, netmask: maskString)
            if name == "en0" {
                preferredEn0 = info
                break
            } else if fallbackEn == nil {
                fallbackEn = info
            }
        }

        return preferredEn0 ?? fallbackEn
    }

    static func probeTCPPortOpenAsync(host: String, port: UInt16, timeoutMs: Int32) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let open = probeTCPPortOpenSync(host: host, port: port, timeoutMs: timeoutMs)
                continuation.resume(returning: open)
            }
        }
    }

    static func probeTCPPortOpenSync(host: String, port: UInt16, timeoutMs: Int32) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        let ptonResult = host.withCString { cStr in
            inet_pton(AF_INET, cStr, &addr.sin_addr)
        }
        guard ptonResult == 1 else { return false }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        // Prevent SIGPIPE on closed sockets
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Set non-blocking mode
        let currentFlags = fcntl(fd, F_GETFL, 0)
        guard currentFlags >= 0, fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
            return false
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectResult == 0 {
            return true
        }

        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollResult > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else {
            return false
        }
        return soError == 0
    }

    private static func extractAddresses(from netService: NetService) -> [String] {
        guard let addressDatas = netService.addresses else { return [] }
        var results: [String] = []

        for data in addressDatas {
            data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
                if family == UInt8(AF_INET), rawBuffer.count >= MemoryLayout<sockaddr_in>.size {
                    var sin = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        results.append(String(cString: buf))
                    }
                } else if family == UInt8(AF_INET6), rawBuffer.count >= MemoryLayout<sockaddr_in6>.size {
                    var sin6 = base.assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        results.append(String(cString: buf))
                    }
                }
            }
        }
        return results
    }

    private static func parseTXTRecord(_ data: Data?) -> [String: String] {
        guard let data = data, !data.isEmpty else { return [:] }
        let dict = NetService.dictionary(fromTXTRecord: data)
        var parsed: [String: String] = [:]
        for (key, valueData) in dict {
            if let str = String(data: valueData, encoding: .utf8), !str.isEmpty {
                parsed[key] = str
            }
        }
        return parsed
    }
}

// MARK: - NetServiceBrowserDelegate & NetServiceDelegate

extension ADBDiscoveryService: NetServiceBrowserDelegate, NetServiceDelegate {

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard let kind = browserKindByObjectID[ObjectIdentifier(browser)] else { return }
        service.delegate = self
        resolvingServices.insert(service)
        serviceKindByObjectID[ObjectIdentifier(service)] = kind
        service.resolve(withTimeout: 8.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard let kind = browserKindByObjectID[ObjectIdentifier(browser)] else { return }
        let key = "\(kind.rawValue)::\(service.name.lowercased())"
        if servicesByKey.removeValue(forKey: key) != nil {
            publishSortedServicesOnMain()
        }
        resolvingServices.remove(service)
        serviceKindByObjectID.removeValue(forKey: ObjectIdentifier(service))
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        let kind = browserKindByObjectID[ObjectIdentifier(browser)]?.rawValue ?? "unknown"
        print("⚠️ [ADBDiscovery] NetServiceBrowser didNotSearch (\(kind)): \(errorDict)")
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        defer {
            resolvingServices.remove(sender)
        }
        guard let kind = serviceKindByObjectID.removeValue(forKey: ObjectIdentifier(sender)) else {
            return
        }

        let port = sender.port
        guard port > 0 && port <= 65535 else { return }

        let rawAddresses = Self.extractAddresses(from: sender)
        guard let preferredHost = LANSubnetScannerMath.selectPreferredAddress(from: rawAddresses) else {
            return
        }

        let txt = Self.parseTXTRecord(sender.txtRecordData())
        let discovered = DiscoveredADBService(
            kind: kind,
            serviceName: sender.name,
            host: preferredHost,
            port: port,
            txtRecord: txt,
            discoveredAt: Date()
        )

        print("📡 [ADBDiscovery] Resolved mDNS [\(kind.rawValue)] \(sender.name) → \(preferredHost):\(port) txt=\(txt)")
        registerResolvedServiceOnMain(discovered)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolvingServices.remove(sender)
        serviceKindByObjectID.removeValue(forKey: ObjectIdentifier(sender))
        print("⚠️ [ADBDiscovery] Failed to resolve mDNS service \(sender.name): \(errorDict)")
    }
}
