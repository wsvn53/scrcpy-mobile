//
//  ADBWirelessPairing.swift
//  Scrcpy Remote
//
//  Android 11+ Wireless Debugging QR Code parser, `adb pair` command output parser,
//  and end-to-end wireless pairing coordinator.
//

import Foundation

// MARK: - QR Payload Model & Error

struct ADBQRPairingPayload: Equatable, Hashable {
    let serviceName: String
    let pairingCode: String
    let rawPayload: String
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

    private static func normalizeServiceName(_ value: String) -> String {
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

    /// Runs the full QR pairing pipeline:
    /// 1. Locate `_adb-tls-pairing._tcp.` service matching the QR `serviceName`
    /// 2. Execute `adb pair host:pairPort pairingCode`
    /// 3. Locate `_adb-tls-connect._tcp.` (or `_adb._tcp.` / 5555 fallback) on the same host
    /// 4. Auto-add/update session in `SessionManager` and probe device identity
    func pairUsingQRPayload(
        _ payload: ADBQRPairingPayload,
        serviceLookupTimeout: TimeInterval = 15.0,
        pairTimeout: TimeInterval = 15.0,
        postPairLookupTimeout: TimeInterval = 8.0,
        onStageChange: @escaping @MainActor (ADBPairingProgressStage) -> Void
    ) async -> Result<ADBPairingCompletionResult, ADBPairingFailureReason> {
        await onStageChange(.searchingPairingService(serviceName: payload.serviceName))

        guard let service = await ADBDiscoveryService.shared.waitForPairingService(
            matching: payload.serviceName,
            timeout: serviceLookupTimeout
        ) else {
            return .failure(.serviceNotFound(serviceName: payload.serviceName))
        }

        return await pairDirect(
            host: service.host,
            port: service.port,
            pairingCode: payload.pairingCode,
            pairTimeout: pairTimeout,
            postPairLookupTimeout: postPairLookupTimeout,
            onStageChange: onStageChange
        )
    }

    /// Executes `adb pair` directly against a known `(host, port)` and 6-digit pairing code,
    /// then automatically locates the wireless connect port, saves the session, and probes device identity.
    func pairDirect(
        host: String,
        port: Int,
        pairingCode: String,
        pairTimeout: TimeInterval = 15.0,
        postPairLookupTimeout: TimeInterval = 8.0,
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

        await onStageChange(.locatingConnectService(host: cleanHost))

        // Refresh mDNS browsing immediately so we catch the freshly authorized `_adb-tls-connect._tcp.` endpoint
        await MainActor.run {
            ADBDiscoveryService.shared.restartBonjourBrowsing()
        }

        let connectEndpoint = await ADBDiscoveryService.shared.waitForConnectableService(
            onHost: cleanHost,
            deviceGUID: deviceGUID,
            timeout: postPairLookupTimeout
        )

        guard let endpoint = connectEndpoint else {
            // Pairing succeeded, even if wireless debugging port hasn't broadcast yet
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

        let savedSession = await MainActor.run {
            ADBDiscoveryService.shared.upsertPairedSession(
                host: endpoint.host,
                port: endpoint.port,
                serviceName: endpoint.serviceName.isEmpty ? nil : endpoint.serviceName,
                inferredIdentity: endpoint.inferredIdentity
            )
        }

        let probedIdentity = await probeIdentityWithTimeout(for: savedSession, timeout: 6.5)
        let latestSession = SessionManager.shared.getSession(id: savedSession.id) ?? savedSession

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
