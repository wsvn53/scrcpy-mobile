//
//  ADBWirelessPairing.swift
//  Scrcpy Remote
//
//  Android 11+ Wireless Debugging QR Code generator (`WIFI:T:ADB;S:studio-...;P:...;;`),
//  parser & validator, crisp CoreImage QR renderer, dedicated NWBrowser + mDNS pairing
//  listener with re-entrancy guard, `adb pair` command output parser, and end-to-end
//  wireless pairing coordinator.
//

import Combine
import CoreImage
import Darwin
import Foundation
import Network
import Security
import UIKit

// MARK: - QR Payload Model & Error

struct ADBQRPairingPayload: Equatable, Hashable {
    let serviceName: String
    let pairingCode: String
    let rawPayload: String

    /// Convenience alias matching Android Studio / AOSP terminology.
    var password: String { pairingCode }

    /// Standard AOSP / Android Studio QR payload string:
    /// `WIFI:T:ADB;S:studio-<random>;P:<random>;;`
    static func makeStandard(serviceName: String, password: String) -> ADBQRPairingPayload {
        let payloadString = "WIFI:T:ADB;S:\(serviceName);P:\(password);;"
        return ADBQRPairingPayload(
            serviceName: serviceName,
            pairingCode: password,
            rawPayload: payloadString
        )
    }
}

enum ADBQRPairingParseError: Error, Equatable {
    case emptyPayload
    case standardWiFiQRCode
    case notADBPairingCode
    case missingServiceName
    case missingPairingCode

    var localizedMessage: String {
        switch self {
        case .emptyPayload:
            return NSLocalizedString(
                "QR code content is empty. Please scan the pairing QR code shown on your Android device.",
                comment: "QR pairing parse error: empty"
            )
        case .standardWiFiQRCode:
            return NSLocalizedString(
                "This is a standard Wi-Fi QR code, not an Android Wireless Debugging pairing code. On Android, open Developer Options → Wireless debugging → Pair device with QR code.",
                comment: "QR pairing parse error: standard wifi QR"
            )
        case .notADBPairingCode:
            return NSLocalizedString(
                "Unrecognized QR code. Please scan the QR code from Android Developer Options → Wireless debugging → Pair device with QR code.",
                comment: "QR pairing parse error: not ADB QR"
            )
        case .missingServiceName:
            return NSLocalizedString(
                "The ADB pairing QR code is missing a service name. Please reopen the QR code on Android and try again.",
                comment: "QR pairing parse error: missing service name"
            )
        case .missingPairingCode:
            return NSLocalizedString(
                "The ADB pairing QR code is missing a pairing code. Please reopen the QR code on Android and try again.",
                comment: "QR pairing parse error: missing pairing code"
            )
        }
    }
}

// MARK: - Android Studio / AOSP Compatible QR Payload Generator

enum ADBQRPairingGenerator {
    static let serviceNamePrefix = "studio-"
    static let defaultRandomLength = 10
    static let minRandomLength = 10
    static let maxRandomLength = 12

    /// Safe ASCII alphanumeric alphabet (`[a-zA-Z0-9]`).
    /// Deliberately excludes `; : \ , "` so every Android 11+ OEM QR parser decodes it reliably without escaping issues.
    static let safeAlphanumericAlphabet: [Character] = Array(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    )
    private static let safeAlphanumericSet = Set(safeAlphanumericAlphabet)

    /// Generates a cryptographically random Android Studio / AOSP `AdbQrCode.java` compatible payload:
    /// `WIFI:T:ADB;S:studio-<10..12 alnum>;P:<10..12 alnum>;;`
    static func generate(
        serviceRandomLength: Int = defaultRandomLength,
        passwordLength: Int = defaultRandomLength
    ) -> ADBQRPairingPayload {
        let clampedServiceLen = min(max(serviceRandomLength, minRandomLength), maxRandomLength)
        let clampedPasswordLen = min(max(passwordLength, minRandomLength), maxRandomLength)

        let serviceSuffix = secureRandomAlphanumeric(length: clampedServiceLen)
        let password = secureRandomAlphanumeric(length: clampedPasswordLen)
        let serviceName = "\(serviceNamePrefix)\(serviceSuffix)"

        return ADBQRPairingPayload.makeStandard(serviceName: serviceName, password: password)
    }

    /// Cryptographically secure unbiased alphanumeric string using `SecRandomCopyBytes` with rejection sampling.
    static func secureRandomAlphanumeric(length: Int) -> String {
        guard length > 0 else { return "" }
        let alphabet = safeAlphanumericAlphabet
        let alphabetCount = alphabet.count // 62
        let upperBound = 256 - (256 % alphabetCount) // 248 (4 * 62), eliminates modulo bias

        var result: [Character] = []
        result.reserveCapacity(length)

        var buffer = [UInt8](repeating: 0, count: max(length * 2, 32))
        var fallbackRNG = SystemRandomNumberGenerator()

        while result.count < length {
            let status = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
            if status == errSecSuccess {
                for byte in buffer where Int(byte) < upperBound {
                    result.append(alphabet[Int(byte) % alphabetCount])
                    if result.count == length { break }
                }
            } else {
                // Unlikely fallback if SecRandomCopyBytes fails
                let idx = Int.random(in: 0..<alphabetCount, using: &fallbackRNG)
                result.append(alphabet[idx])
            }
        }

        return String(result)
    }

    /// Validates that a generated payload conforms strictly to AOSP `AdbQrCode.java` format and safe character set.
    static func isValidGeneratedPayload(_ payload: ADBQRPairingPayload) -> Bool {
        guard payload.serviceName.hasPrefix(serviceNamePrefix) else { return false }
        let suffix = String(payload.serviceName.dropFirst(serviceNamePrefix.count))
        guard (minRandomLength...maxRandomLength).contains(suffix.count),
              suffix.allSatisfy({ safeAlphanumericSet.contains($0) }) else {
            return false
        }

        guard (minRandomLength...maxRandomLength).contains(payload.pairingCode.count),
              payload.pairingCode.allSatisfy({ safeAlphanumericSet.contains($0) }) else {
            return false
        }

        let expectedRaw = "WIFI:T:ADB;S:\(payload.serviceName);P:\(payload.pairingCode);;"
        guard payload.rawPayload == expectedRaw else { return false }

        switch ADBQRPairingParser.parse(payload.rawPayload) {
        case .success(let parsed):
            return parsed.serviceName == payload.serviceName && parsed.pairingCode == payload.pairingCode
        case .failure:
            return false
        }
    }
}

// MARK: - Crisp High-Contrast QR Code Renderer

enum ADBQRCodeImageGenerator {
    enum CorrectionLevel: String {
        case medium = "M"
        case quartile = "Q"
        case high = "H"
    }

    private static let sharedCIContext = CIContext(options: [
        .useSoftwareRenderer: false
    ])

    /// Renders a razor-sharp, pure-black-on-pure-white QR code `UIImage` with an explicit quiet zone.
    /// Uses `CIQRCodeGenerator` + integer-scaled `CGContext` with `.none` interpolation so modules
    /// remain crisp at any display scale and scan reliably on Android cameras even in Dark Mode.
    static func generateQRImage(
        for content: String,
        correctionLevel: CorrectionLevel = .medium,
        targetPixelSize: Int = 640,
        quietZoneModules: Int = 4
    ) -> UIImage? {
        guard !content.isEmpty,
              let data = content.data(using: .utf8),
              let qrFilter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }

        qrFilter.setValue(data, forKey: "inputMessage")
        qrFilter.setValue(correctionLevel.rawValue, forKey: "inputCorrectionLevel")

        guard let rawOutput = qrFilter.outputImage else { return nil }
        let extent = rawOutput.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        // Force pure black foreground on pure white background via CIFalseColor
        let coloredImage: CIImage
        if let falseColor = CIFilter(name: "CIFalseColor") {
            falseColor.setValue(rawOutput, forKey: kCIInputImageKey)
            falseColor.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1), forKey: "inputColor0")
            falseColor.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor1")
            coloredImage = falseColor.outputImage ?? rawOutput
        } else {
            coloredImage = rawOutput
        }

        guard let baseCGImage = sharedCIContext.createCGImage(coloredImage, from: extent) else {
            return nil
        }

        let moduleCount = max(Int(extent.width), 1)
        let quietModules = max(quietZoneModules, 2)
        let totalModules = moduleCount + quietModules * 2
        let pixelsPerModule = max(targetPixelSize / totalModules, 4)
        let canvasPixels = totalModules * pixelsPerModule
        let qrDrawOrigin = quietModules * pixelsPerModule
        let qrDrawSize = moduleCount * pixelsPerModule

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let cgContext = CGContext(
            data: nil,
            width: canvasPixels,
            height: canvasPixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return UIImage(cgImage: baseCGImage)
        }

        // Pure white quiet-zone background (invariant under Dark Mode)
        cgContext.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        cgContext.fill(CGRect(x: 0, y: 0, width: canvasPixels, height: canvasPixels))

        // Nearest-neighbor sharp module blit
        cgContext.interpolationQuality = .none
        cgContext.setShouldAntialias(false)
        cgContext.draw(
            baseCGImage,
            in: CGRect(x: qrDrawOrigin, y: qrDrawOrigin, width: qrDrawSize, height: qrDrawSize)
        )

        guard let finalCGImage = cgContext.makeImage() else {
            return UIImage(cgImage: baseCGImage)
        }

        return UIImage(cgImage: finalCGImage, scale: 1.0, orientation: .up)
    }
}

// MARK: - Pure QR Code Parser

enum ADBQRPairingParser {

    private static let standardWiFiTypes: Set<String> = [
        "WPA", "WPA2", "WPA3", "WEP", "NOPASS", "SAE", "WPA2-EAP"
    ]

    /// Parses an Android 11+ wireless debugging QR string:
    /// `WIFI:T:ADB;S:<service_name>;P:<pairing_code>;;`
    /// Tolerates arbitrary field order, case differences, escaped characters (`\;`, `\:`, `\\`),
    /// missing trailing `;;`, and extra surrounding whitespace.
    static func parse(_ raw: String) -> Result<ADBQRPairingPayload, ADBQRPairingParseError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyPayload)
        }

        // Case-insensitive `WIFI:` prefix check
        let prefixRange = trimmed.startIndex..<trimmed.index(
            trimmed.startIndex,
            offsetBy: min(5, trimmed.count)
        )
        guard trimmed[prefixRange].uppercased() == "WIFI:" else {
            return .failure(.notADBPairingCode)
        }

        let body = String(trimmed[prefixRange.upperBound...])
        let segments = splitUnescaped(body, separator: ";")

        var fields: [String: String] = [:]
        for segment in segments {
            let trimmedSegment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSegment.isEmpty else { continue }
            guard let (rawKey, rawValue) = splitFirstUnescaped(trimmedSegment, separator: ":") else {
                continue
            }
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !key.isEmpty else { continue }
            let unescapedValue = unescapeWiFiQRValue(rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
            if fields[key] == nil || fields[key]?.isEmpty == true {
                fields[key] = unescapedValue
            }
        }

        guard let typeValue = fields["T"], !typeValue.isEmpty else {
            return .failure(.notADBPairingCode)
        }

        let upperType = typeValue.uppercased()
        if standardWiFiTypes.contains(upperType) {
            return .failure(.standardWiFiQRCode)
        }
        guard upperType == "ADB" else {
            return .failure(.notADBPairingCode)
        }

        guard let serviceName = fields["S"], !serviceName.isEmpty else {
            return .failure(.missingServiceName)
        }

        guard let pairingCode = fields["P"], !pairingCode.isEmpty else {
            return .failure(.missingPairingCode)
        }

        return .success(ADBQRPairingPayload(
            serviceName: serviceName,
            pairingCode: pairingCode,
            rawPayload: trimmed
        ))
    }

    /// Checks whether a discovered Bonjour/mDNS pairing service name matches the QR `S:` field.
    static func matchesServiceName(_ discoveredName: String, expected: String) -> Bool {
        let cleanDiscovered = normalizeServiceName(discoveredName)
        let cleanExpected = normalizeServiceName(expected)
        guard !cleanDiscovered.isEmpty, !cleanExpected.isEmpty else { return false }
        return cleanDiscovered.caseInsensitiveCompare(cleanExpected) == .orderedSame
    }

    static func normalizeServiceName(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            "._adb-tls-pairing._tcp.local.",
            "._adb-tls-pairing._tcp.local",
            "._adb-tls-pairing._tcp.",
            "._adb-tls-pairing._tcp",
            ".local.",
            ".local"
        ]
        for suffix in suffixes {
            if result.lowercased().hasSuffix(suffix) {
                result = String(result.dropLast(suffix.count))
                break
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    private static func splitUnescaped(_ input: String, separator: Character) -> [String] {
        var result: [String] = []
        var current = ""
        var escaping = false

        for ch in input {
            if escaping {
                current.append("\\")
                current.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == separator {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }

        if escaping {
            current.append("\\")
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func splitFirstUnescaped(_ input: String, separator: Character) -> (String, String)? {
        var escaping = false
        for idx in input.indices {
            let ch = input[idx]
            if escaping {
                escaping = false
                continue
            }
            if ch == "\\" {
                escaping = true
                continue
            }
            if ch == separator {
                let left = String(input[..<idx])
                let nextIdx = input.index(after: idx)
                let right = String(input[nextIdx...])
                return (left, right)
            }
        }
        return nil
    }

    private static func unescapeWiFiQRValue(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var escaping = false

        for ch in input {
            if escaping {
                result.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                result.append(ch)
            }
        }

        if escaping {
            result.append("\\")
        }
        return result
    }
}

// MARK: - Re-Entrancy Guard for mDNS QR Pairing Matches

/// Thread-safe gate ensuring each QR `serviceName` triggers `adb pair` at most once,
/// even when `NWBrowser` and `NetServiceBrowser` emit duplicate or repeated browse callbacks.
final class ADBQRPairingMatchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var expectedServiceName: String = ""
    private var triggeredNormalizedNames: Set<String> = []

    init(expectedServiceName: String = "") {
        self.expectedServiceName = expectedServiceName
    }

    func setExpected(serviceName: String) {
        lock.lock()
        defer { lock.unlock() }
        expectedServiceName = serviceName
    }

    var currentExpectedServiceName: String {
        lock.lock()
        defer { lock.unlock() }
        return expectedServiceName
    }

    /// Returns `true` if `discoveredServiceName` matches the active expected service name and has not yet been triggered.
    func isEligibleMatch(_ discoveredServiceName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !expectedServiceName.isEmpty else { return false }
        guard ADBQRPairingParser.matchesServiceName(discoveredServiceName, expected: expectedServiceName) else {
            return false
        }
        let normalizedKey = ADBQRPairingParser.normalizeServiceName(discoveredServiceName).lowercased()
        return !triggeredNormalizedNames.contains(normalizedKey)
    }

    /// Atomically checks match eligibility and claims the one-shot pairing slot for `discoveredServiceName`.
    func tryAcquireMatch(discoveredServiceName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !expectedServiceName.isEmpty else { return false }
        guard ADBQRPairingParser.matchesServiceName(discoveredServiceName, expected: expectedServiceName) else {
            return false
        }
        let normalizedKey = ADBQRPairingParser.normalizeServiceName(discoveredServiceName).lowercased()
        guard !triggeredNormalizedNames.contains(normalizedKey) else {
            return false
        }
        triggeredNormalizedNames.insert(normalizedKey)
        return true
    }

    func hasTriggered(serviceName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let normalizedKey = ADBQRPairingParser.normalizeServiceName(serviceName).lowercased()
        return triggeredNormalizedNames.contains(normalizedKey)
    }
}

// MARK: - Dedicated Real-Time Pairing Broadcast Listener (Clean NWBrowser + Pure mDNS Resolver)

enum ADBQRListenerStatus: Equatable {
    case idle
    case starting
    case listening
    case resolving(serviceName: String)
    case localNetworkDenied
    case networkError(message: String)
}

/// Dedicated listener for QR-displayed pairing sessions:
/// - Spawns a fresh `NWBrowser` on `_adb-tls-pairing._tcp` whenever the pairing view opens
///   or the user refreshes the QR code, avoiding stale iOS `NWBrowser` state caches.
/// - Also listens to `ADBDiscoveryService.shared` as a secondary channel.
/// - Resolves matching endpoints via pure Bonjour mDNS (`NetService.resolve`) — never opens
///   a probe TCP socket against Android's one-shot TLS pairing port — and prefers IPv4.
/// - Enforces strict one-shot re-entrancy protection per `serviceName` via `ADBQRPairingMatchGate`.
final class ADBQRPairingListener: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var status: ADBQRListenerStatus = .idle

    private let matchGate = ADBQRPairingMatchGate()
    private let browserQueue = DispatchQueue(label: "com.scrcpy.remote.qr-pairing.nwbrowser", qos: .userInitiated)
    private var nwBrowser: NWBrowser?
    private var discoveryCancellable: AnyCancellable?
    private var resolvingServices: Set<NetService> = []
    private var activeToken = UUID()
    private var onMatchedPeer: (@MainActor (DiscoveredADBService) -> Void)?

    deinit {
        stop()
    }

    func startListening(
        for payload: ADBQRPairingPayload,
        onMatchedPeer: @escaping @MainActor (DiscoveredADBService) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopOnMain()

            let token = UUID()
            self.activeToken = token
            self.onMatchedPeer = onMatchedPeer
            self.matchGate.setExpected(serviceName: payload.serviceName)
            self.status = .starting

            print("📡 [QRPairingListener] Listening on _adb-tls-pairing._tcp. for \(payload.serviceName)")

            // 1. Refresh shared discovery pairing browser and subscribe as a complementary source
            ADBDiscoveryService.shared.startMonitoring(triggerLANScan: false)
            ADBDiscoveryService.shared.restartPairingBrowser()

            self.discoveryCancellable = ADBDiscoveryService.shared.$discoveredServices
                .receive(on: DispatchQueue.main)
                .sink { [weak self] services in
                    guard let self = self, self.activeToken == token else { return }
                    self.checkSharedDiscoveryServices(services, token: token)
                }

            // Check if a matching broadcast is already cached in shared discovery
            self.checkSharedDiscoveryServices(ADBDiscoveryService.shared.discoveredServices, token: token)

            // 2. Launch a brand-new, clean NWBrowser dedicated to `_adb-tls-pairing._tcp`
            let descriptor = NWBrowser.Descriptor.bonjour(type: "_adb-tls-pairing._tcp", domain: "local.")
            let parameters = NWParameters()
            parameters.includePeerToPeer = false

            let browser = NWBrowser(for: descriptor, using: parameters)
            self.nwBrowser = browser

            browser.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    guard let self = self, self.activeToken == token else { return }
                    self.handleBrowserState(state)
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, changes in
                DispatchQueue.main.async {
                    guard let self = self, self.activeToken == token else { return }
                    self.handleBrowseResults(results, changes: changes, token: token)
                }
            }

            browser.start(queue: self.browserQueue)
        }
    }

    func stop() {
        if Thread.isMainThread {
            stopOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopOnMain()
            }
        }
    }

    private func stopOnMain() {
        activeToken = UUID()
        onMatchedPeer = nil
        discoveryCancellable?.cancel()
        discoveryCancellable = nil

        if let browser = nwBrowser {
            browser.stateUpdateHandler = nil
            browser.browseResultsChangedHandler = nil
            browser.cancel()
            nwBrowser = nil
        }

        for svc in resolvingServices {
            svc.stop()
            svc.delegate = nil
        }
        resolvingServices.removeAll()
        status = .idle
    }

    private func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            if case .resolving = status { return }
            status = .listening
        case .waiting(let error):
            if Self.isLocalNetworkPermissionError(error) {
                status = .localNetworkDenied
            } else {
                status = .networkError(message: error.localizedDescription)
            }
        case .failed(let error):
            if Self.isLocalNetworkPermissionError(error) {
                status = .localNetworkDenied
            } else {
                status = .networkError(message: error.localizedDescription)
            }
        case .setup:
            status = .starting
        case .cancelled:
            break
        @unknown default:
            break
        }
    }

    private func handleBrowseResults(
        _ results: Set<NWBrowser.Result>,
        changes: Set<NWBrowser.Result.Change>,
        token: UUID
    ) {
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            guard matchGate.isEligibleMatch(name) else { continue }

            print("🎯 [QRPairingListener] NWBrowser matched pairing broadcast: \(name) (\(type) in \(domain))")

            // Fast path: reuse already resolved host/port from ADBDiscoveryService if present
            if let alreadyResolved = ADBDiscoveryService.shared.pairingServices.first(where: {
                ADBQRPairingParser.matchesServiceName($0.serviceName, expected: name)
            }) {
                deliverMatchedServiceIfUnique(alreadyResolved, token: token)
                return
            }

            // Pure mDNS SRV/A/AAAA resolution (zero TCP probe connection to Android's TLS pairing port)
            let alreadyResolving = resolvingServices.contains {
                ADBQRPairingParser.matchesServiceName($0.name, expected: name)
            }
            guard !alreadyResolving else { continue }

            status = .resolving(serviceName: name)
            let cleanDomain = domain.isEmpty ? "local." : domain
            let cleanType = type.hasSuffix(".") ? type : "\(type)."
            let netService = NetService(domain: cleanDomain, type: cleanType, name: name)
            netService.delegate = self
            resolvingServices.insert(netService)
            netService.resolve(withTimeout: 8.0)
        }
    }

    private func checkSharedDiscoveryServices(_ services: [DiscoveredADBService], token: UUID) {
        guard let matched = services.first(where: {
            $0.kind == .tlsPairing && matchGate.isEligibleMatch($0.serviceName)
        }) else {
            return
        }
        deliverMatchedServiceIfUnique(matched, token: token)
    }

    private func deliverMatchedServiceIfUnique(_ service: DiscoveredADBService, token: UUID) {
        guard activeToken == token else { return }
        guard matchGate.tryAcquireMatch(discoveredServiceName: service.serviceName) else {
            return
        }

        print("✅ [QRPairingListener] Acquired one-shot pairing match: \(service.serviceName) → \(service.host):\(service.port)")
        let callback = onMatchedPeer
        stopOnMain()
        if let callback {
            Task { @MainActor in
                callback(service)
            }
        }
    }

    private static func isLocalNetworkPermissionError(_ error: NWError) -> Bool {
        switch error {
        case .dns(let dnsError):
            // kDNSServiceErr_PolicyDenied == -65570 (iOS Local Network permission denied)
            return dnsError == -65570
        case .posix(let posixError):
            return posixError == .EACCES || posixError == .EPERM
        default:
            return false
        }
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
}

extension ADBQRPairingListener: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        let token = activeToken
        resolvingServices.remove(sender)
        sender.delegate = nil

        let port = sender.port
        guard port > 0 && port <= 65535 else { return }

        let rawAddresses = Self.extractAddresses(from: sender)
        guard let preferredHost = LANSubnetScannerMath.selectPreferredAddress(from: rawAddresses) else {
            return
        }

        let discovered = DiscoveredADBService(
            kind: .tlsPairing,
            serviceName: sender.name,
            host: preferredHost,
            port: port,
            txtRecord: [:],
            discoveredAt: Date()
        )
        deliverMatchedServiceIfUnique(discovered, token: token)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolvingServices.remove(sender)
        sender.delegate = nil
        print("⚠️ [QRPairingListener] NetService failed to resolve \(sender.name): \(errorDict)")
        if case .resolving = status {
            status = .listening
        }
    }
}

// MARK: - `adb pair` Command Output Parser

enum ADBPairingFailureReason: Error, Equatable {
    case invalidAddress
    case wrongPairingCodeOrDropped
    case unreachable
    case adbNotReady
    case timedOut
    case serviceNotFound(serviceName: String)
    case commandFailed(details: String)

    var localizedMessage: String {
        switch self {
        case .invalidAddress:
            return NSLocalizedString(
                "Invalid pairing IP address or port. Please verify the address shown on your Android device.",
                comment: "ADB pairing error: invalid address"
            )
        case .wrongPairingCodeOrDropped:
            return NSLocalizedString(
                "Pairing failed: wrong pairing code or the pairing dialog on Android was closed. Keep the pairing screen open and try again.",
                comment: "ADB pairing error: wrong code or dropped"
            )
        case .unreachable:
            return NSLocalizedString(
                "Could not reach the Android pairing service. Make sure your iPhone and Android device are on the same Wi-Fi network.",
                comment: "ADB pairing error: unreachable"
            )
        case .adbNotReady:
            return NSLocalizedString(
                "ADB service is not ready yet. Please try again in a moment.",
                comment: "ADB pairing error: ADB not ready"
            )
        case .timedOut:
            return NSLocalizedString(
                "Pairing timed out. Ensure Wireless debugging is enabled and both devices are on the same Wi-Fi network.",
                comment: "ADB pairing error: timed out"
            )
        case .serviceNotFound(let serviceName):
            return String(
                format: NSLocalizedString(
                    "Could not find pairing service \"%@\" on the local network. Make sure both devices are on the same Wi-Fi and keep the QR pairing screen open on Android.",
                    comment: "ADB pairing error: mDNS service not found"
                ),
                serviceName
            )
        case .commandFailed(let details):
            if details.isEmpty {
                return NSLocalizedString(
                    "Wireless debugging pairing failed. Please try again.",
                    comment: "ADB pairing error: generic"
                )
            }
            return String(
                format: NSLocalizedString(
                    "Wireless debugging pairing failed: %@",
                    comment: "ADB pairing error: with details"
                ),
                details
            )
        }
    }
}

enum ADBPairingCommandOutcome: Equatable {
    case success(deviceGUID: String?, rawOutput: String)
    case failure(ADBPairingFailureReason, rawOutput: String)
}

enum ADBPairingCommandParser {
    static func parse(output: String, returnCode: Int32) -> ADBPairingCommandOutcome {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if lower.contains("successfully paired") {
            let guid = extractGUID(from: trimmed)
            return .success(deviceGUID: guid, rawOutput: trimmed)
        }

        if lower.contains("adb service is not ready") || lower.contains("not launched") {
            return .failure(.adbNotReady, rawOutput: trimmed)
        }
        if lower.contains("invalid port") || lower.contains("failed to parse address") || lower.contains("invalid pairing host") {
            return .failure(.invalidAddress, rawOutput: trimmed)
        }
        if lower.contains("wrong password") || lower.contains("connection was dropped") {
            return .failure(.wrongPairingCodeOrDropped, rawOutput: trimmed)
        }
        if lower.contains("unable to start pairing client") ||
            lower.contains("connection refused") ||
            lower.contains("no route to host") ||
            lower.contains("timed out") ||
            lower.contains("failed to connect") {
            return .failure(.unreachable, rawOutput: trimmed)
        }

        if returnCode == 0 && !trimmed.isEmpty && !lower.contains("failed") && !lower.contains("error") {
            return .success(deviceGUID: extractGUID(from: trimmed), rawOutput: trimmed)
        }

        return .failure(.commandFailed(details: trimmed), rawOutput: trimmed)
    }

    static func extractGUID(from output: String) -> String? {
        guard let startRange = output.range(of: "[guid=", options: .caseInsensitive) else {
            return nil
        }
        let after = output[startRange.upperBound...]
        guard let endIndex = after.firstIndex(of: "]") else {
            return nil
        }
        let value = String(after[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

// MARK: - Pairing Coordinator Service

struct ADBPairingCompletionResult {
    let session: ScrcpySessionModel?
    let identity: DeviceIdentity?
    let pairedHost: String
    let pairedPort: Int
    let connectHost: String?
    let connectPort: Int?
    let deviceGUID: String?
}

enum ADBPairingProgressStage: Equatable {
    case searchingPairingService(serviceName: String)
    case pairing(host: String, port: Int)
    case locatingConnectService(host: String)
    case identifyingDevice(host: String, port: Int)
}

final class ADBPairingService: @unchecked Sendable {
    static let shared = ADBPairingService()

    private init() {}

    /// Runs the full QR pairing pipeline when starting from a payload (waits for matching mDNS broadcast first).
    func pairUsingQRPayload(
        _ payload: ADBQRPairingPayload,
        serviceLookupTimeout: TimeInterval = 15.0,
        pairTimeout: TimeInterval = 15.0,
        postPairLookupTimeout: TimeInterval = 9.0,
        onStageChange: @escaping @MainActor (ADBPairingProgressStage) -> Void
    ) async -> Result<ADBPairingCompletionResult, ADBPairingFailureReason> {
        await onStageChange(.searchingPairingService(serviceName: payload.serviceName))

        guard let service = await ADBDiscoveryService.shared.waitForPairingService(
            matching: payload.serviceName,
            timeout: serviceLookupTimeout
        ) else {
            return .failure(.serviceNotFound(serviceName: payload.serviceName))
        }

        return await pairDiscoveredPeer(
            service,
            pairingCode: payload.pairingCode,
            pairTimeout: pairTimeout,
            postPairLookupTimeout: postPairLookupTimeout,
            onStageChange: onStageChange
        )
    }

    /// Pairs immediately with an already-resolved `_adb-tls-pairing._tcp.` peer discovered after Android scanned iPhone's QR code.
    func pairDiscoveredPeer(
        _ service: DiscoveredADBService,
        pairingCode: String,
        pairTimeout: TimeInterval = 15.0,
        postPairLookupTimeout: TimeInterval = 9.0,
        onStageChange: @escaping @MainActor (ADBPairingProgressStage) -> Void
    ) async -> Result<ADBPairingCompletionResult, ADBPairingFailureReason> {
        await pairDirect(
            host: service.host,
            port: service.port,
            pairingCode: pairingCode,
            pairTimeout: pairTimeout,
            postPairLookupTimeout: postPairLookupTimeout,
            onStageChange: onStageChange
        )
    }

    /// Executes `adb pair` directly against a known `(host, port)` and pairing password/code,
    /// then clears any ignore state, locates the wireless connect port, saves the session,
    /// and probes device identity (manufacturer, model, Android version, vector logo).
    func pairDirect(
        host: String,
        port: Int,
        pairingCode: String,
        pairTimeout: TimeInterval = 15.0,
        postPairLookupTimeout: TimeInterval = 9.0,
        onStageChange: @escaping @MainActor (ADBPairingProgressStage) -> Void
    ) async -> Result<ADBPairingCompletionResult, ADBPairingFailureReason> {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else {
            return .failure(.invalidAddress)
        }
        guard !cleanCode.isEmpty else {
            return .failure(.wrongPairingCodeOrDropped)
        }

        await onStageChange(.pairing(host: cleanHost, port: port))

        let pairOutcome = await executeADBPair(
            host: cleanHost,
            port: port,
            pairingCode: cleanCode,
            timeout: pairTimeout
        )

        let deviceGUID: String?
        switch pairOutcome {
        case .success(let guid, _):
            deviceGUID = guid
        case .failure(let reason, _):
            return .failure(reason)
        }

        // Active user pairing must always clear any prior manual-deletion ignore state for this device
        await MainActor.run {
            ADBDiscoveryService.shared.unignorePairedDevice(host: cleanHost, serviceName: deviceGUID)
        }

        await onStageChange(.locatingConnectService(host: cleanHost))

        // Refresh mDNS connect browsing immediately so we catch the freshly authorized `_adb-tls-connect._tcp.` endpoint
        await MainActor.run {
            ADBDiscoveryService.shared.restartConnectBrowsers()
        }

        let connectEndpoint = await ADBDiscoveryService.shared.waitForConnectableService(
            onHost: cleanHost,
            deviceGUID: deviceGUID,
            timeout: postPairLookupTimeout
        )

        guard let endpoint = connectEndpoint else {
            // Pairing succeeded, even if wireless debugging connect port hasn't broadcast yet
            return .success(ADBPairingCompletionResult(
                session: nil,
                identity: nil,
                pairedHost: cleanHost,
                pairedPort: port,
                connectHost: nil,
                connectPort: nil,
                deviceGUID: deviceGUID
            ))
        }

        await onStageChange(.identifyingDevice(host: endpoint.host, port: endpoint.port))

        // Record pairing GUID for cross-IP device unification, then return a saved match
        // (updating its endpoint) OR a transient unsaved session so newly paired LAN devices
        // are only persisted when the user explicitly chooses "Save to List".
        let tempSession = await MainActor.run { () -> ScrcpySessionModel in
            ADBDiscoveryService.shared.recordPairedDeviceGUID(deviceGUID, forHost: endpoint.host)
            var enrichedEndpoint = endpoint
            if enrichedEndpoint.adbGUID == nil {
                enrichedEndpoint.adbGUID = deviceGUID
            }
            if let existing = ADBDiscoveryService.shared.matchingSavedSession(
                for: enrichedEndpoint,
                in: SessionManager.shared.loadSessions()
            ) {
                existing.recordEndpoint(host: endpoint.host, port: String(endpoint.port))
                if let key = enrichedEndpoint.canonicalDeviceKey {
                    existing.deviceCanonicalKey = key
                }
                if !endpoint.serviceName.isEmpty {
                    existing.discoveryServiceName = endpoint.serviceName
                }
                SessionManager.shared.saveSession(existing)
                NotificationCenter.default.post(name: Notification.Name("ScrcpySessionStoreChanged"), object: nil)
                return existing
            }
            return ADBDiscoveryService.shared.makeTemporarySession(for: enrichedEndpoint)
        }

        let probedIdentity = await probeIdentityWithTimeout(for: tempSession, timeout: 6.5)
        if let probedIdentity, !probedIdentity.isEmpty {
            tempSession.deviceIdentity = tempSession.deviceIdentity?.merged(with: probedIdentity) ?? probedIdentity
            if let key = tempSession.deviceIdentity?.canonicalDeviceKey {
                tempSession.deviceCanonicalKey = key
            }
            ADBDiscoveryService.shared.recordDiscoveredIdentity(probedIdentity, forHost: endpoint.host, port: endpoint.port)
        }
        let latestSession = SessionManager.shared.getSession(id: tempSession.id) ?? tempSession

        return .success(ADBPairingCompletionResult(
            session: latestSession,
            identity: probedIdentity ?? latestSession.effectiveIdentity,
            pairedHost: cleanHost,
            pairedPort: port,
            connectHost: endpoint.host,
            connectPort: endpoint.port,
            deviceGUID: deviceGUID
        ))
    }

    // MARK: - Private Helpers

    private func executeADBPair(
        host: String,
        port: Int,
        pairingCode: String,
        timeout: TimeInterval
    ) async -> ADBPairingCommandOutcome {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false

            let finish: (ADBPairingCommandOutcome) -> Void = { outcome in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(returning: outcome)
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                finish(.failure(.timedOut, rawOutput: "Timed out waiting for adb pair"))
            }

            ADBClient.shared().pairDevice(withHost: host, port: port, pairingCode: pairingCode) { output, returnCode in
                let parsed = ADBPairingCommandParser.parse(output: output ?? "", returnCode: returnCode)
                finish(parsed)
            }
        }
    }

    private func probeIdentityWithTimeout(
        for session: ScrcpySessionModel,
        timeout: TimeInterval
    ) async -> DeviceIdentity? {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false

            let finish: (DeviceIdentity?) -> Void = { identity in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(returning: identity)
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                finish(session.effectiveIdentity)
            }

            DeviceIdentityProbeService.shared.refreshIdentityWithOutcome(
                for: session,
                persistToStore: true
            ) { outcome in
                switch outcome {
                case .success(let identity):
                    finish(identity)
                case .failure:
                    finish(session.effectiveIdentity)
                }
            }
        }
    }
}
