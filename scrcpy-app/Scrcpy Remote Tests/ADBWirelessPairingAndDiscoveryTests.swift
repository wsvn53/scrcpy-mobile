//
//  ADBWirelessPairingAndDiscoveryTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests for:
//  1. Android Studio / AOSP `AdbQrCode.java` QR payload generation (`WIFI:T:ADB;S:studio-...;P:...;;`),
//     safe alphanumeric charset, round-trip validation, and crisp CoreImage QR rendering
//  2. Android 11+ Wireless Debugging QR code parsing (standard, escapes, reordering, errors)
//  3. mDNS service-name normalization & one-shot re-entrancy protection (`ADBQRPairingMatchGate`)
//  4. `adb pair` output parsing & GUID extraction
//  5. Private Wi-Fi subnet target calculation & IPv4 preference
//  6. Auto-discovery deduplication, dynamic port refresh, manual-session protection,
//     user deletion ignore list + post-pairing unignore & auto-add, backward-compatible decoding,
//     and Info.plist Bonjour + camera usage descriptions.
//

import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import Scrcpy_Remote

@Suite(.serialized)
struct ADBWirelessPairingAndDiscoveryTests {

    // MARK: - 1. QR Payload Generation, Charset Safety & QR Image Rendering

    @Test func qrGenerator_producesAOSPCompatibleStandardPayloadWithSafeCharset() throws {
        let forbiddenChars = CharacterSet(charactersIn: ";:\\,\"' \t\r\n")
        let allowedChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

        var seenServices = Set<String>()
        var seenPasswords = Set<String>()

        for _ in 0..<20 {
            let payload = ADBQRPairingGenerator.generate()
            #expect(ADBQRPairingGenerator.isValidGeneratedPayload(payload))

            // Format: WIFI:T:ADB;S:studio-<random>;P:<random>;;
            #expect(payload.rawPayload == "WIFI:T:ADB;S:\(payload.serviceName);P:\(payload.pairingCode);;")
            #expect(payload.serviceName.hasPrefix("studio-"))

            let suffix = String(payload.serviceName.dropFirst("studio-".count))
            #expect((10...12).contains(suffix.count))
            #expect((10...12).contains(payload.pairingCode.count))

            #expect(suffix.unicodeScalars.allSatisfy { allowedChars.contains($0) })
            #expect(payload.pairingCode.unicodeScalars.allSatisfy { allowedChars.contains($0) })
            #expect(payload.serviceName.rangeOfCharacter(from: forbiddenChars) == nil)
            #expect(payload.pairingCode.rangeOfCharacter(from: forbiddenChars) == nil)

            // Round-trip parse verification
            let parsed = try ADBQRPairingParser.parse(payload.rawPayload).get()
            #expect(parsed.serviceName == payload.serviceName)
            #expect(parsed.pairingCode == payload.pairingCode)

            seenServices.insert(payload.serviceName)
            seenPasswords.insert(payload.pairingCode)
        }

        // High entropy: 20 consecutive generations must all be unique
        #expect(seenServices.count == 20)
        #expect(seenPasswords.count == 20)

        // Custom length bounds clamping (10..12)
        let custom12 = ADBQRPairingGenerator.generate(serviceRandomLength: 12, passwordLength: 12)
        #expect(custom12.serviceName.count == "studio-".count + 12)
        #expect(custom12.pairingCode.count == 12)
        #expect(ADBQRPairingGenerator.isValidGeneratedPayload(custom12))

        let clampedMin = ADBQRPairingGenerator.generate(serviceRandomLength: 4, passwordLength: 2)
        #expect(clampedMin.serviceName.count == "studio-".count + 10)
        #expect(clampedMin.pairingCode.count == 10)
        #expect(ADBQRPairingGenerator.isValidGeneratedPayload(clampedMin))
    }

    @Test func qrImageGenerator_rendersCrispNonEmptyImageWithPureWhiteQuietZone() throws {
        let payload = ADBQRPairingGenerator.generate()
        let image = try #require(
            ADBQRCodeImageGenerator.generateQRImage(
                for: payload.rawPayload,
                correctionLevel: .medium,
                targetPixelSize: 512,
                quietZoneModules: 4
            )
        )
        let cgImage = try #require(image.cgImage)
        #expect(cgImage.width >= 256)
        #expect(cgImage.height >= 256)
        #expect(cgImage.width == cgImage.height)

        // Verify top-left corner pixel is pure white (quiet zone invariant under Dark Mode)
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        #expect(pixel[0] == 255)
        #expect(pixel[1] == 255)
        #expect(pixel[2] == 255)
        #expect(pixel[3] == 255)

        // Empty content must safely return nil
        #expect(ADBQRCodeImageGenerator.generateQRImage(for: "") == nil)
    }

    // MARK: - 2. QR Code Parsing & Service Name Matching / Re-Entrancy Protection

    @Test func qrParser_standardAndroidWirelessDebuggingFormat() throws {
        let raw = "WIFI:T:ADB;S:studio-AbCd1234Ef;P:ZyXw9876Vu;;"
        let result = ADBQRPairingParser.parse(raw)
        let payload = try result.get()
        #expect(payload.serviceName == "studio-AbCd1234Ef")
        #expect(payload.pairingCode == "ZyXw9876Vu")
    }

    @Test func qrParser_handlesEscapedCharactersOrderAndCaseVariations() throws {
        // Reordered fields, lowercase prefix/keys, escaped semicolons/colons/backslashes, missing trailing ;;
        let raw = "  wifi:p:ab\\;cd\\:ef\\\\9;s:my\\;phone\\:01;t:adb  "
        let result = ADBQRPairingParser.parse(raw)
        let payload = try result.get()
        #expect(payload.serviceName == "my;phone:01")
        #expect(payload.pairingCode == "ab;cd:ef\\9")
    }

    @Test func qrParser_handlesSingleTrailingSemicolonAndWhitespace() throws {
        let raw = "\nWIFI:S:studio-xyz;T:ADB;P:019283;\n"
        let payload = try ADBQRPairingParser.parse(raw).get()
        #expect(payload.serviceName == "studio-xyz")
        #expect(payload.pairingCode == "019283")
    }

    @Test func qrParser_rejectsNonADBAndMalformedQRCodes() {
        #expect(ADBQRPairingParser.parse("   ") == .failure(.emptyPayload))
        #expect(ADBQRPairingParser.parse("WIFI:T:WPA;S:HomeRouter;P:supersecret;;") == .failure(.standardWiFiQRCode))
        #expect(ADBQRPairingParser.parse("WIFI:T:nopass;S:GuestWiFi;;") == .failure(.standardWiFiQRCode))
        #expect(ADBQRPairingParser.parse("https://github.com/Genymobile/scrcpy") == .failure(.notADBPairingCode))
        #expect(ADBQRPairingParser.parse("WIFI:T:ADB;P:123456;;") == .failure(.missingServiceName))
        #expect(ADBQRPairingParser.parse("WIFI:T:ADB;S:studio-1234567890;;") == .failure(.missingPairingCode))
        #expect(ADBQRPairingParser.parse("WIFI:T:ADB;S:;P:123456;;") == .failure(.missingServiceName))

        #expect(!ADBQRPairingParseError.standardWiFiQRCode.localizedMessage.isEmpty)
        #expect(!ADBQRPairingParseError.notADBPairingCode.localizedMessage.isEmpty)
    }

    @Test func qrMatchGate_matchesTrailingDomainsAndPreventsDuplicateReentrancy() {
        #expect(ADBQRPairingParser.matchesServiceName("studio-Ab12Cd34Ef", expected: "studio-ab12cd34ef"))
        #expect(ADBQRPairingParser.matchesServiceName(
            "studio-Ab12Cd34Ef._adb-tls-pairing._tcp.local.",
            expected: "studio-Ab12Cd34Ef"
        ))
        #expect(!ADBQRPairingParser.matchesServiceName("studio-Ab12Cd34Ef", expected: "studio-9999999999"))

        let gate = ADBQRPairingMatchGate(expectedServiceName: "studio-Ab12Cd34Ef")

        // Unrelated broadcast is rejected
        #expect(!gate.isEligibleMatch("studio-OtherPhone1"))
        #expect(!gate.tryAcquireMatch(discoveredServiceName: "studio-OtherPhone1"))

        // First matching broadcast (even with trailing Bonjour domain) succeeds once
        #expect(gate.isEligibleMatch("studio-Ab12Cd34Ef._adb-tls-pairing._tcp.local."))
        #expect(gate.tryAcquireMatch(discoveredServiceName: "studio-Ab12Cd34Ef._adb-tls-pairing._tcp.local."))
        #expect(gate.hasTriggered(serviceName: "studio-Ab12Cd34Ef"))

        // Subsequent duplicate callbacks for the same serviceName must be blocked (re-entrancy protection)
        #expect(!gate.isEligibleMatch("studio-Ab12Cd34Ef"))
        #expect(!gate.tryAcquireMatch(discoveredServiceName: "studio-Ab12Cd34Ef"))
        #expect(!gate.tryAcquireMatch(discoveredServiceName: "studio-ab12cd34ef._adb-tls-pairing._tcp."))

        // Refreshing the QR code sets a new serviceName which is eligible exactly once
        gate.setExpected(serviceName: "studio-NewCode7890")
        #expect(!gate.tryAcquireMatch(discoveredServiceName: "studio-Ab12Cd34Ef"))
        #expect(gate.tryAcquireMatch(discoveredServiceName: "studio-NewCode7890"))
        #expect(!gate.tryAcquireMatch(discoveredServiceName: "studio-NewCode7890"))
    }

    // MARK: - 3. `adb pair` Command Output Parsing

    @Test func pairCommandParser_successAndFailureClassification() {
        let ok = ADBPairingCommandParser.parse(
            output: "Successfully paired to 192.168.1.50:37891 [guid=adb-19071FDA600789-XyZ123]\n",
            returnCode: 0
        )
        #expect(ok == .success(
            deviceGUID: "adb-19071FDA600789-XyZ123",
            rawOutput: "Successfully paired to 192.168.1.50:37891 [guid=adb-19071FDA600789-XyZ123]"
        ))

        let wrongCode = ADBPairingCommandParser.parse(
            output: "Failed: Wrong password or connection was dropped.",
            returnCode: 0
        )
        #expect(wrongCode == .failure(.wrongPairingCodeOrDropped, rawOutput: "Failed: Wrong password or connection was dropped."))

        let badPort = ADBPairingCommandParser.parse(
            output: "Invalid port while parsing address [192.168.1.50:99999]",
            returnCode: 1
        )
        #expect(badPort == .failure(.invalidAddress, rawOutput: "Invalid port while parsing address [192.168.1.50:99999]"))

        let unreachable = ADBPairingCommandParser.parse(
            output: "Failed: Unable to start pairing client.",
            returnCode: 1
        )
        #expect(unreachable == .failure(.unreachable, rawOutput: "Failed: Unable to start pairing client."))
    }

    // MARK: - 4. Subnet Math & Address Selection

    @Test func subnetMath_strictRFC1918PrivateIPv4Validation() {
        #expect(LANSubnetScannerMath.isPrivateIPv4("10.0.0.1"))
        #expect(LANSubnetScannerMath.isPrivateIPv4("172.16.0.1"))
        #expect(LANSubnetScannerMath.isPrivateIPv4("172.31.255.254"))
        #expect(LANSubnetScannerMath.isPrivateIPv4("192.168.1.42"))

        #expect(!LANSubnetScannerMath.isPrivateIPv4("172.15.255.1"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("172.32.0.1"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("8.8.8.8"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("127.0.0.1"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("169.254.10.20"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("192.168.01.1"))
        #expect(!LANSubnetScannerMath.isPrivateIPv4("not-an-ip"))
    }

    @Test func subnetMath_computesBoundedHostsAndExcludesSelfNetworkBroadcast() {
        let targets24 = LANSubnetScannerMath.computeScanTargets(localIP: "192.168.1.100", netmask: "255.255.255.0")
        #expect(targets24.count == 253)
        #expect(targets24.first == "192.168.1.1")
        #expect(targets24.last == "192.168.1.254")
        #expect(!targets24.contains("192.168.1.0"))
        #expect(!targets24.contains("192.168.1.255"))
        #expect(!targets24.contains("192.168.1.100"))

        let targets16 = LANSubnetScannerMath.computeScanTargets(localIP: "10.20.30.5", netmask: "255.255.0.0")
        #expect(targets16.count == 253)
        #expect(targets16.first == "10.20.30.1")
        #expect(targets16.last == "10.20.30.254")
        #expect(!targets16.contains("10.20.30.5"))

        let targets30 = LANSubnetScannerMath.computeScanTargets(localIP: "192.168.50.1", netmask: "255.255.255.252")
        #expect(targets30 == ["192.168.50.2"])

        #expect(LANSubnetScannerMath.computeScanTargets(localIP: "8.8.8.8", netmask: "255.255.255.0").isEmpty)
        #expect(LANSubnetScannerMath.computeScanTargets(localIP: "192.168.1.10", netmask: "255.0.255.0").isEmpty)
        #expect(LANSubnetScannerMath.computeScanTargets(localIP: "192.168.1.10", netmask: "255.255.255.255").isEmpty)
    }

    @Test func subnetMath_prefersPrivateIPv4AndStripsIPv6Scope() {
        let chosen = LANSubnetScannerMath.selectPreferredAddress(from: [
            "fe80::1234:abcd%en0",
            "127.0.0.1",
            "2409:8a1e:1234::5%en0",
            "192.168.31.88"
        ])
        #expect(chosen == "192.168.31.88")

        let ipv6Fallback = LANSubnetScannerMath.selectPreferredAddress(from: [
            "fe80::1%en0",
            "::1",
            "2001:db8::42%en0"
        ])
        #expect(ipv6Fallback == "2001:db8::42")
    }

    // MARK: - 5. Auto-Discovery Reconciliation, Port Refresh & Ignore Store

    @Test func syncPolicy_dedupesRefreshesDynamicPortsAndProtectsManualSessions() {
        let now = Date()

        let pairingSvc = DiscoveredADBService(
            kind: .tlsPairing, serviceName: "studio-testpair01", host: "192.168.1.50", port: 37111, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: pairingSvc, existingSessions: [], ignoredHosts: [], ignoredServiceNames: []
        ) == .ignoreNotConnectable)

        let tlsSvc = DiscoveredADBService(
            kind: .tlsConnect, serviceName: "adb-SN001-abc", host: "192.168.1.50", port: 41234, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [], ignoredHosts: [], ignoredServiceNames: []
        ) == .addNew(host: "192.168.1.50", port: "41234", discoverySource: "mdns_tls", serviceName: "adb-SN001-abc"))

        let existingAuto = ScrcpySessionModel(host: "adb://192.168.1.50", port: "39000", sessionName: "")
        existingAuto.discoverySource = "mdns_tls"
        existingAuto.discoveryServiceName = "adb-SN001-abc"

        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .updateEndpoint(existingSessionId: existingAuto.id, newHost: "192.168.1.50", newPort: "41234", newServiceName: "adb-SN001-abc"))

        existingAuto.port = "41234"
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .noChange(existingSessionId: existingAuto.id))

        let manual5555 = ScrcpySessionModel(host: "192.168.1.223", port: "5555", sessionName: "My Fixed Phone")
        manual5555.hasCustomSessionName = true

        let lan5555Svc = DiscoveredADBService(
            kind: .lanPort5555, serviceName: "", host: "192.168.1.223", port: 5555, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: lan5555Svc, existingSessions: [manual5555], ignoredHosts: [], ignoredServiceNames: []
        ) == .noChange(existingSessionId: manual5555.id))

        let tlsOnSameHost = DiscoveredADBService(
            kind: .tlsConnect, serviceName: "adb-manual-host", host: "192.168.1.223", port: 44882, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsOnSameHost, existingSessions: [manual5555], ignoredHosts: [], ignoredServiceNames: []
        ) == .addNew(host: "192.168.1.223", port: "44882", discoverySource: "mdns_tls", serviceName: "adb-manual-host"))

        let lan5555OnAutoHost = DiscoveredADBService(
            kind: .lanPort5555, serviceName: "", host: "192.168.1.50", port: 5555, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: lan5555OnAutoHost, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .noChange(existingSessionId: existingAuto.id))
    }

    @Test func ignoreStore_persistsAndUnignoresOnActivePairing() throws {
        let suiteName = "com.scrcpy.remote.tests.ignore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ADBIgnoredDeviceStore(defaults: defaults)
        #expect(store.totalIgnoredCount == 0)

        store.ignore(host: "adb://192.168.1.77", serviceName: "adb-SN777-xyz")
        #expect(store.isIgnored(host: "192.168.1.77", serviceName: nil))
        #expect(store.isIgnored(host: "192.168.1.99", serviceName: "ADB-SN777-XYZ"))
        #expect(store.totalIgnoredCount == 1)

        let discovered = DiscoveredADBService(
            kind: .tlsConnect, serviceName: "adb-SN777-xyz", host: "192.168.1.77", port: 40001, txtRecord: [:], discoveredAt: Date()
        )
        let blocked = SessionDiscoverySyncPolicy.reconcile(
            discovered: discovered,
            existingSessions: [],
            ignoredHosts: store.ignoredHosts,
            ignoredServiceNames: store.ignoredServiceNames
        )
        #expect(blocked == .ignoreDeleted)

        // Unignoring via explicit QR pairing allows re-adding
        store.unignore(host: "192.168.1.77", serviceName: "adb-SN777-xyz")
        #expect(!store.isIgnored(host: "192.168.1.77", serviceName: "adb-SN777-xyz"))
        let allowed = SessionDiscoverySyncPolicy.reconcile(
            discovered: discovered,
            existingSessions: [],
            ignoredHosts: store.ignoredHosts,
            ignoredServiceNames: store.ignoredServiceNames
        )
        #expect(allowed == .addNew(host: "192.168.1.77", port: "40001", discoverySource: "mdns_tls", serviceName: "adb-SN777-xyz"))
    }

    @Test @MainActor func discoveryService_upsertPairedSessionClearsIgnoreAndAddsSession() {
        let testHost = "10.254.254.199"
        let testService = "adb-unit-test-\(UUID().uuidString.prefix(8))"

        // Simulate a previously auto-discovered session deleted by the user
        let removedSession = ScrcpySessionModel(host: "adb://\(testHost)", port: "41000", sessionName: "")
        removedSession.discoverySource = ADBDiscoveryKind.tlsConnect.rawValue
        removedSession.discoveryServiceName = testService
        ADBDiscoveryService.shared.markSessionDeleted(removedSession)

        // Active QR pairing must clear the ignore state and save the paired device to SessionManager
        let added = ADBDiscoveryService.shared.upsertPairedSession(
            host: testHost,
            port: 42345,
            serviceName: testService,
            inferredIdentity: DeviceIdentity(manufacturer: "Xiaomi", model: "24129PN74C", deviceName: "Xiaomi 15", osVersion: "15"),
            source: "qr_paired"
        )
        defer {
            SessionManager.shared.deleteSession(id: added.id)
            ADBDiscoveryService.shared.unignorePairedDevice(host: testHost, serviceName: testService)
        }

        let persisted = SessionManager.shared.getSession(id: added.id)
        #expect(persisted != nil)
        #expect(persisted?.hostReal == testHost)
        #expect(persisted?.port == "42345")
        #expect(persisted?.discoverySource == "qr_paired")
        #expect(persisted?.deviceIdentity?.manufacturer == "Xiaomi")

        // Verify the device is no longer ignored in the default store
        let defaultIgnoreStore = ADBIgnoredDeviceStore()
        #expect(!defaultIgnoreStore.isIgnored(host: testHost, serviceName: testService))

        // Re-upserting on a new wireless port updates the existing auto session in place (no duplicates)
        let updated = ADBDiscoveryService.shared.upsertPairedSession(
            host: testHost,
            port: 43456,
            serviceName: testService,
            inferredIdentity: nil,
            source: "qr_paired"
        )
        #expect(updated.id == added.id)
        #expect(updated.port == "43456")
    }

    @Test func sessionModel_backwardCompatibleDecodingWithoutDiscoveryFields() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "host": "192.168.1.223",
          "port": "5555",
          "sessionName": "Legacy Phone"
        }
        """
        let decoded = try JSONDecoder().decode(ScrcpySessionModel.self, from: Data(legacyJSON.utf8))
        #expect(decoded.host == "192.168.1.223")
        #expect(decoded.port == "5555")
        #expect(decoded.discoverySource == nil)
        #expect(decoded.discoveryServiceName == nil)
        #expect(decoded.isAutoDiscovered == false)
        #expect(decoded.isWirelessDebuggingAutoSession == false)
    }

    @Test func infoPlist_containsAllThreeADBBonjourServicesAndCameraUsageDescription() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let services = try #require(appBundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String])
        #expect(services.contains("_adb-tls-pairing._tcp"))
        #expect(services.contains("_adb-tls-connect._tcp"))
        #expect(services.contains("_adb._tcp"))

        // Remote virtual camera still requires NSCameraUsageDescription
        let cameraUsage = try #require(appBundle.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String)
        #expect(!cameraUsage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: - Unified Physical Device Identity & Explicit LAN Save Tests

    @Test func deviceIdentity_extractsHardwareSerialAndroidIdAndGUIDSerial() {
        #expect(DeviceIdentityResolver.extractADBGUIDSerial(from: "adb-3B221FDH20001X-aBcDeF") == "3B221FDH20001X")
        #expect(DeviceIdentityResolver.extractADBGUIDSerial(from: "adb-3B221FDH20001X-aBcDeF._adb-tls-connect._tcp.local.") == "3B221FDH20001X")
        #expect(DeviceIdentityResolver.extractADBGUIDSerial(from: "adb-0123456789ABCDEF-aBcDeF") == nil)
        #expect(DeviceIdentityResolver.sanitizeHardwareSerial("emulator-5554") == nil)
        #expect(DeviceIdentityResolver.sanitizeAndroidId("0000000000000000") == nil)
        #expect(DeviceIdentityResolver.sanitizeAndroidId("a1b2c3d4e5f60789") == "a1b2c3d4e5f60789")

        let probeOut = """
        @@IDK:manufacturer=OnePlus@@
        @@IDK:model=PKX110@@
        @@IDK:serialno=9f8e7d6c@@
        @@IDK:android_id=deadbeef12345678@@
        """
        let parsed = DeviceIdentityResolver.parseADBGetpropOutput(probeOut)
        #expect(parsed?.hardwareSerial == "9f8e7d6c")
        #expect(parsed?.androidId == "deadbeef12345678")
        #expect(parsed?.canonicalDeviceKey == "serial:9f8e7d6c")

        let guidOnly = DeviceIdentity(adbGUID: "adb-9F8E7D6C-xYz123")
        #expect(guidOnly.canonicalDeviceKey == "serial:9f8e7d6c")

        let aidOnly = DeviceIdentity(androidId: "DEADBEEF12345678")
        #expect(aidOnly.canonicalDeviceKey == "aid:deadbeef12345678")
    }

    @Test func sessionConsolidation_mergesSameDeviceAcrossIPsAndNeverMergesDistinctDevices() {
        let olderCustom = ScrcpySessionModel(host: "adb://192.168.1.20", port: "38111", sessionName: "My OnePlus")
        olderCustom.hasCustomSessionName = true
        olderCustom.groupName = "Daily"
        olderCustom.adbOptions.maxFPS = "120"
        olderCustom.deviceIdentity = DeviceIdentity(manufacturer: "OnePlus", model: "PKX110", hardwareSerial: "SER12345")
        olderCustom.deviceCanonicalKey = "serial:ser12345"
        olderCustom.lastConnectedAt = Date(timeIntervalSince1970: 1_700_000_000)

        let newerIP = ScrcpySessionModel(host: "adb://10.0.0.88", port: "42999", sessionName: "")
        newerIP.hasCustomSessionName = false
        newerIP.discoverySource = "mdns_tls"
        newerIP.discoveryServiceName = "adb-SER12345-qwe987"
        newerIP.deviceIdentity = DeviceIdentity(manufacturer: "OnePlus", model: "PKX110", osVersion: "17", hardwareSerial: "SER12345")
        newerIP.lastConnectedAt = Date(timeIntervalSince1970: 1_700_010_000)

        // Same model, NO canonical key -> MUST NOT be merged!
        let unkeyedA = ScrcpySessionModel(host: "adb://192.168.1.30", port: "5555", sessionName: "Phone A")
        unkeyedA.deviceIdentity = DeviceIdentity(manufacturer: "OnePlus", model: "PKX110")
        let unkeyedB = ScrcpySessionModel(host: "adb://192.168.1.31", port: "5555", sessionName: "Phone B")
        unkeyedB.deviceIdentity = DeviceIdentity(manufacturer: "OnePlus", model: "PKX110")

        // Same model, DIFFERENT serial -> MUST NOT be merged!
        let differentSerial = ScrcpySessionModel(host: "adb://192.168.1.40", port: "5555", sessionName: "Backup OnePlus")
        differentSerial.deviceCanonicalKey = "serial:other999"

        let result = SessionDeviceIdentityOperations.consolidate([olderCustom, newerIP, unkeyedA, unkeyedB, differentSerial])
        #expect(result.didMerge == true)
        #expect(result.sessions.count == 4)

        let merged = result.sessions.first { $0.effectiveCanonicalDeviceKey == "serial:ser12345" }
        #expect(merged?.sessionName == "My OnePlus")
        #expect(merged?.normalizedGroupName == "Daily")
        #expect(merged?.adbOptions.maxFPS == "120")
        #expect(merged?.hostReal == "10.0.0.88")
        #expect(merged?.port == "42999")
        #expect(merged?.deviceIdentity?.osVersion == "17")
        #expect(merged?.normalizedKnownEndpoints.contains("192.168.1.20:38111") == true)
        #expect(merged?.normalizedKnownEndpoints.contains("10.0.0.88:42999") == true)
    }

    @Test @MainActor func discoveryService_makeTemporarySessionDoesNotPersistAndReconcilesByCanonicalKey() {
        let host = "10.253.253.44"
        let svc = DiscoveredADBService(
            kind: .tlsConnect,
            serviceName: "adb-TEMPKEY888-abc123",
            host: host,
            port: 39123,
            txtRecord: ["model": "Pixel 9"],
            discoveredAt: Date()
        )
        let beforeCount = SessionManager.shared.loadSessions().count
        let temp = ADBDiscoveryService.shared.makeTemporarySession(for: svc)
        #expect(temp.deviceCanonicalKey == "serial:tempkey888")
        #expect(SessionManager.shared.getSession(id: temp.id) == nil)
        #expect(SessionManager.shared.loadSessions().count == beforeCount)

        // Reconciliation policy matches saved device across a completely different IP via canonical serial
        let saved = ScrcpySessionModel(host: "adb://192.168.99.10", port: "40000", sessionName: "My Pixel")
        saved.deviceCanonicalKey = "serial:tempkey888"
        saved.discoverySource = "mdns_tls"
        let decision = SessionDiscoverySyncPolicy.reconcile(
            discovered: svc,
            existingSessions: [saved],
            ignoredHosts: [],
            ignoredServiceNames: []
        )
        #expect(decision == .updateEndpoint(
            existingSessionId: saved.id,
            newHost: host,
            newPort: "39123",
            newServiceName: "adb-TEMPKEY888-abc123"
        ))
    }
}
