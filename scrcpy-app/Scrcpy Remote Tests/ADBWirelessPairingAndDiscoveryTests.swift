//
//  ADBWirelessPairingAndDiscoveryTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests for:
//  1. Android 11+ Wireless Debugging QR code parsing (standard, escapes, reordering, errors)
//  2. `adb pair` output parsing & GUID extraction
//  3. Private Wi-Fi subnet target calculation & IPv4 preference
//  4. Auto-discovery deduplication, dynamic port refresh, manual-session protection,
//     user deletion ignore list, backward-compatible session decoding, and Info.plist Bonjour services.
//

import Foundation
import Testing
@testable import Scrcpy_Remote

@Suite(.serialized)
struct ADBWirelessPairingAndDiscoveryTests {

    // MARK: - 1. QR Code Parsing

    @Test func qrParser_standardAndroidWirelessDebuggingFormat() throws {
        let raw = "WIFI:T:ADB;S:ADB_WIFI_a1b2c3d4;P:482910;;"
        let result = ADBQRPairingParser.parse(raw)
        let payload = try result.get()
        #expect(payload.serviceName == "ADB_WIFI_a1b2c3d4")
        #expect(payload.pairingCode == "482910")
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
        #expect(ADBQRPairingParser.parse("WIFI:T:ADB;S:ADB_WIFI_test;;") == .failure(.missingPairingCode))
        #expect(ADBQRPairingParser.parse("WIFI:T:ADB;S:;P:123456;;") == .failure(.missingServiceName))

        // Ensure error messages are non-empty user-facing strings
        #expect(!ADBQRPairingParseError.standardWiFiQRCode.localizedMessage.isEmpty)
        #expect(!ADBQRPairingParseError.notADBPairingCode.localizedMessage.isEmpty)
    }

    @Test func qrParser_serviceNameMatchingNormalizesBonjourSuffixes() {
        #expect(ADBQRPairingParser.matchesServiceName("ADB_WIFI_1234", expected: "adb_wifi_1234"))
        #expect(ADBQRPairingParser.matchesServiceName("ADB_WIFI_1234._adb-tls-pairing._tcp.local.", expected: "ADB_WIFI_1234"))
        #expect(!ADBQRPairingParser.matchesServiceName("ADB_WIFI_1234", expected: "ADB_WIFI_9999"))
    }

    // MARK: - 2. `adb pair` Command Output Parsing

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

    // MARK: - 3. Subnet Math & Address Selection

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

        // Large /16 private subnet clamps to local /24 (max 253 peers, never 65,534 hosts)
        let targets16 = LANSubnetScannerMath.computeScanTargets(localIP: "10.20.30.5", netmask: "255.255.0.0")
        #expect(targets16.count == 253)
        #expect(targets16.first == "10.20.30.1")
        #expect(targets16.last == "10.20.30.254")
        #expect(!targets16.contains("10.20.30.5"))

        // Small /30 subnet (4 addresses: .0 net, .1 host, .2 host, .3 bcast) -> only 1 peer
        let targets30 = LANSubnetScannerMath.computeScanTargets(localIP: "192.168.50.1", netmask: "255.255.255.252")
        #expect(targets30 == ["192.168.50.2"])

        // Public IP or invalid netmask -> empty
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

    // MARK: - 4. Auto-Discovery Reconciliation, Port Refresh & Ignore Store

    @Test func syncPolicy_dedupesRefreshesDynamicPortsAndProtectsManualSessions() {
        let now = Date()

        // A. Pairing-only mDNS service is never added as a connectable session
        let pairingSvc = DiscoveredADBService(
            kind: .tlsPairing, serviceName: "adb-pair-1", host: "192.168.1.50", port: 37111, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: pairingSvc, existingSessions: [], ignoredHosts: [], ignoredServiceNames: []
        ) == .ignoreNotConnectable)

        // B. Brand new TLS wireless service -> addNew
        let tlsSvc = DiscoveredADBService(
            kind: .tlsConnect, serviceName: "adb-SN001-abc", host: "192.168.1.50", port: 41234, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [], ignoredHosts: [], ignoredServiceNames: []
        ) == .addNew(host: "192.168.1.50", port: "41234", discoverySource: "mdns_tls", serviceName: "adb-SN001-abc"))

        // C. Existing auto wireless session with changed random port -> smooth updateEndpoint (no duplicate!)
        let existingAuto = ScrcpySessionModel(host: "adb://192.168.1.50", port: "39000", sessionName: "")
        existingAuto.discoverySource = "mdns_tls"
        existingAuto.discoveryServiceName = "adb-SN001-abc"

        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .updateEndpoint(existingSessionId: existingAuto.id, newHost: "192.168.1.50", newPort: "41234", newServiceName: "adb-SN001-abc"))

        // D. Exact host + port match -> noChange
        existingAuto.port = "41234"
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: tlsSvc, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .noChange(existingSessionId: existingAuto.id))

        // E. Protect manual fixed 5555 session:
        //    - LAN 5555 scan reuses manual 5555 session (no duplicate)
        //    - TLS wireless random port does NOT silently overwrite manual 5555 session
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

        // F. LAN 5555 fallback scan skips creating duplicate if same host already has an auto wireless session
        let lan5555OnAutoHost = DiscoveredADBService(
            kind: .lanPort5555, serviceName: "", host: "192.168.1.50", port: 5555, txtRecord: [:], discoveredAt: now
        )
        #expect(SessionDiscoverySyncPolicy.reconcile(
            discovered: lan5555OnAutoHost, existingSessions: [existingAuto], ignoredHosts: [], ignoredServiceNames: []
        ) == .noChange(existingSessionId: existingAuto.id))
    }

    @Test func ignoreStore_persistsAndRespectsDeletedAutoDiscoveredDevices() throws {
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

        // Unignoring (e.g. via explicit QR pairing) allows re-adding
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

    @Test func infoPlist_containsAllThreeStandardADBBonjourServices() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let services = try #require(appBundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String])
        #expect(services.contains("_adb-tls-pairing._tcp"))
        #expect(services.contains("_adb-tls-connect._tcp"))
        #expect(services.contains("_adb._tcp"))
    }
}
