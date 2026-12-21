//
//  DeviceIdentityTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests for automatic device recognition (manufacturer, model/market name,
//  device name), ADB CNXN/getprop/settings parsing, VNC/mDNS parsing,
//  backward-compatible session decoding, and custom session name preservation.
//

import Foundation
import Testing
@testable import Scrcpy_Remote

@Suite(.serialized)
struct DeviceIdentityTests {

    // MARK: - 1. ADB CNXN Banner & `adb devices -l` Parsing

    @Test func parseADBCNXNBanner_extractsModelAndManufacturer() {
        let pixelBanner = "device::ro.product.name=cheetah;ro.product.model=Pixel 7 Pro;ro.product.device=cheetah;features=shell_v2,cmd"
        let pixel = DeviceIdentityResolver.parseADBCNXNBanner(pixelBanner)
        #expect(pixel != nil)
        #expect(pixel?.model == "Pixel 7 Pro")
        #expect(pixel?.resolvedManufacturer == "Google")

        let samsungBanner = "device::ro.product.model=SM-S9280;ro.product.name=e3qzcx;ro.product.device=e3q"
        let samsung = DeviceIdentityResolver.parseADBCNXNBanner(samsungBanner)
        #expect(samsung != nil)
        #expect(samsung?.model == "SM-S9280")
        #expect(samsung?.resolvedManufacturer == "Samsung")

        let unknownBanner = "device::ro.product.model=CustomBoard99;ro.product.device=board99"
        let unknown = DeviceIdentityResolver.parseADBCNXNBanner(unknownBanner)
        #expect(unknown != nil)
        #expect(unknown?.model == "CustomBoard99")
        #expect(unknown?.resolvedManufacturer == nil)
    }

    @Test func parseADBDevicesLongOutput_matchesSerialAndDecodesUnderscores() {
        let output = """
        List of devices attached
        192.168.1.50:5555      device product:husky model:Pixel_8_Pro device:husky transport_id:1
        192.168.1.60:5555      device product:kalama model:PJZ110 device:OP5929L1 transport_id:2
        """

        let pixel = DeviceIdentityResolver.parseADBDevicesLongOutput(output, matchingSerial: "192.168.1.50:5555")
        #expect(pixel?.model == "Pixel 8 Pro")
        #expect(pixel?.resolvedManufacturer == "Google")

        let oplus = DeviceIdentityResolver.parseADBDevicesLongOutput(output, matchingSerial: "192.168.1.60:5555")
        #expect(oplus?.model == "PJZ110")

        let missing = DeviceIdentityResolver.parseADBDevicesLongOutput(output, matchingSerial: "192.168.1.99:5555")
        #expect(missing == nil)
    }

    // MARK: - 2. `getprop` & `settings` Priority Parsing

    @Test func parseADBGetpropOutput_marketNameAndDeviceNamePriority() {
        // Case A: OPLUS / OnePlus uses `ro.vendor.oplus.market.name` and `settings_device_name`
        let onePlusOutput = """
        manufacturer=OnePlus
        brand=OnePlus
        model=PJZ110
        marketname=
        vendor_marketname=
        oplus_marketname=OnePlus 13
        marketing_name=
        odm_marketname=
        persist_device_name=Fallback Name
        os_version=15
        settings_device_name=Ethan's OnePlus 13
        settings_bluetooth_name=BT OnePlus
        """
        let onePlus = DeviceIdentityResolver.parseADBGetpropOutput(onePlusOutput)
        #expect(onePlus?.resolvedManufacturer == "OnePlus")
        #expect(onePlus?.model == "PJZ110")
        #expect(onePlus?.marketName == "OnePlus 13")
        #expect(onePlus?.resolvedModelDisplay == "OnePlus 13")
        #expect(onePlus?.distinctModelCode == "PJZ110")
        #expect(onePlus?.resolvedDeviceName == "Ethan's OnePlus 13")
        #expect(onePlus?.osVersion == "15")

        // Case B: Xiaomi sub-brand Redmi with `ro.product.marketname` taking priority over vendor/odm
        let redmiOutput = """
        manufacturer=Xiaomi
        brand=Redmi
        model=23113RKC6C
        marketname=Redmi K70
        vendor_marketname=Redmi K70 Vendor
        persist_device_name=My K70
        settings_device_name=null
        settings_bluetooth_name=K70 BT
        """
        let redmi = DeviceIdentityResolver.parseADBGetpropOutput(redmiOutput)
        #expect(redmi?.resolvedManufacturer == "Redmi")
        #expect(redmi?.resolvedModelDisplay == "Redmi K70")
        // `settings_device_name=null` is sanitized away, falling back to `persist_device_name`
        #expect(redmi?.resolvedDeviceName == "My K70")

        // Case C: Huawei `ro.config.marketing_name` + bluetooth_name fallback when others fail
        let huaweiOutput = """
        manufacturer=HUAWEI
        brand=HUAWEI
        model=ALN-AL00
        marketing_name=HUAWEI Mate 60 Pro
        settings_device_name=Exception occurred while executing 'get': Permission denied
        persist_device_name=unknown
        settings_bluetooth_name=Mate 60 Pro
        """
        let huawei = DeviceIdentityResolver.parseADBGetpropOutput(huaweiOutput)
        #expect(huawei?.resolvedManufacturer == "Huawei")
        #expect(huawei?.resolvedModelDisplay == "HUAWEI Mate 60 Pro")
        #expect(huawei?.resolvedDeviceName == "Mate 60 Pro")

        // Case D: Plain `getprop` bracket syntax `[key]: [value]`
        let bracketOutput = """
        [ro.product.manufacturer]: [vivo]
        [ro.product.brand]: [iQOO]
        [ro.product.model]: [V2408A]
        [ro.product.odm.marketname]: [iQOO 13]
        """
        let iqoo = DeviceIdentityResolver.parseADBGetpropOutput(bracketOutput)
        #expect(iqoo?.resolvedManufacturer == "iQOO")
        #expect(iqoo?.resolvedModelDisplay == "iQOO 13")
        #expect(iqoo?.model == "V2408A")
    }

    // MARK: - 3. Manufacturer Normalization & Conservative Fallbacks

    @Test func normalizeManufacturer_knownBrandsSubBrandsAndUnknowns() {
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "OPPO", brand: "OPPO") == "OPPO")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "OPPO", brand: "OnePlus") == "OnePlus")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "OPPO", brand: "realme") == "realme")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "Xiaomi", brand: "Xiaomi") == "Xiaomi")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "Xiaomi", brand: "Redmi") == "Redmi")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "Xiaomi", brand: "POCO") == "POCO")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "HONOR", brand: "HONOR") == "Honor")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "samsung", brand: "samsung") == "Samsung")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "Sony", brand: "Sony") == "Sony")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "meizu", brand: "meizu") == "Meizu")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "nubia", brand: "nubia") == "Nubia")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "motorola", brand: "motorola") == "Motorola")

        // Verified hardware model prefixes
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: nil, brand: nil, model: "SM-S928U") == "Samsung")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: nil, brand: nil, model: "XQ-DQ72") == "Sony")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: nil, brand: nil, model: "RMX3888") == "realme")
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: nil, brand: nil, model: "XT2401-2") == "Motorola")

        // Unknown / empty values must not fabricate a manufacturer
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: nil, brand: nil, model: "XYZ9999") == nil)
        #expect(DeviceIdentityResolver.normalizeManufacturer(manufacturer: "unknown", brand: "null", model: "") == nil)
    }

    // MARK: - 4. VNC Desktop Name & mDNS Host Inference

    @Test func parseVNCDesktopNameAndMDNSHost() {
        let mac = DeviceIdentityResolver.parseVNCDesktopName("Ethan's MacBook Pro:0", host: "192.168.1.20")
        #expect(mac?.resolvedDeviceName == "Ethan's MacBook Pro")
        #expect(mac?.resolvedManufacturer == "Apple")

        let win = DeviceIdentityResolver.parseVNCDesktopName("DESKTOP-OFFICE (192.168.1.30)", host: "192.168.1.30")
        #expect(win?.resolvedDeviceName == "DESKTOP-OFFICE")
        #expect(win?.resolvedManufacturer == "Microsoft")

        let linux = DeviceIdentityResolver.parseVNCDesktopName("ubuntu-dev:1", host: "10.0.0.8")
        #expect(linux?.resolvedDeviceName == "ubuntu-dev")
        #expect(linux?.resolvedManufacturer == "Linux")

        // mDNS local hostname inference
        let mdns = DeviceIdentityResolver.inferFromHost("adb://Galaxy-S24-Ultra.local", deviceType: .adb)
        #expect(mdns?.resolvedDeviceName == "Galaxy S24 Ultra")
        #expect(mdns?.resolvedManufacturer == "Samsung")

        // Raw IP address must never fabricate a device identity
        #expect(DeviceIdentityResolver.inferFromHost("192.168.1.55", deviceType: .adb) == nil)
        #expect(DeviceIdentityResolver.inferFromHost("adb://10.0.0.12", deviceType: .adb) == nil)
    }

    // MARK: - 5. Session Backward Compatibility & Custom Name Preservation

    @Test func sessionModel_backwardCompatibleDecodeAndIdentityMerge() throws {
        // Legacy session JSON without `deviceIdentity`, `lastConnectedAt`, `hasCustomSessionName`
        let id = UUID()
        let legacyJSON = """
        {
            "id": "\(id.uuidString)",
            "host": "192.168.1.88",
            "port": "5555",
            "sessionName": "",
            "useTailscale": false,
            "vncOptions": {},
            "adbOptions": {}
        }
        """
        let decoded = try JSONDecoder().decode(ScrcpySessionModel.self, from: Data(legacyJSON.utf8))
        #expect(decoded.id == id)
        #expect(decoded.deviceIdentity == nil)
        #expect(decoded.lastConnectedAt == nil)
        #expect(decoded.hasCustomSessionName == nil)
        #expect(decoded.displayTitle == "192.168.1.88:5555")

        // Attach discovered identity: unnamed session upgrades displayTitle automatically
        decoded.deviceIdentity = DeviceIdentity(
            manufacturer: "Xiaomi",
            model: "23127PN0CC",
            marketName: "Xiaomi 14",
            deviceName: "客厅小米 14",
            osVersion: "15"
        )
        #expect(decoded.isCustomNamed == false)
        #expect(decoded.displayTitle == "客厅小米 14")

        // Encode & decode round-trip preserves all new metadata fields
        let encoded = try JSONEncoder().encode(decoded)
        let roundTrip = try JSONDecoder().decode(ScrcpySessionModel.self, from: encoded)
        #expect(roundTrip.deviceIdentity?.resolvedManufacturer == "Xiaomi")
        #expect(roundTrip.deviceIdentity?.resolvedModelDisplay == "Xiaomi 14")
        #expect(roundTrip.deviceIdentity?.resolvedDeviceName == "客厅小米 14")
        #expect(roundTrip.deviceIdentity?.osVersion == "15")

        // Custom user title is strictly respected and never overridden by probed identity
        let customSession = ScrcpySessionModel(host: "192.168.1.88", port: "5555", sessionName: "测试主力机")
        customSession.hasCustomSessionName = true
        customSession.deviceIdentity = decoded.deviceIdentity
        #expect(customSession.isCustomNamed == true)
        #expect(customSession.displayTitle == "测试主力机")

        // Partial merge preserves existing rich fields
        let partialUpdate = DeviceIdentity(model: "23127PN0CC")
        let merged = decoded.deviceIdentity!.merged(with: partialUpdate)
        #expect(merged.marketName == "Xiaomi 14")
        #expect(merged.deviceName == "客厅小米 14")
        #expect(merged.resolvedManufacturer == "Xiaomi")
    }

    // MARK: - 6. New UI Localization Keys Verification

    @Test func deviceIdentityLocalizationKeys_presentInEnAndZhHans() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let enURL = try #require(appBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "en.lproj"))
        let zhURL = try #require(appBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "zh-Hans.lproj"))
        let enDict = try #require(NSDictionary(contentsOf: enURL) as? [String: String])
        let zhDict = try #require(NSDictionary(contentsOf: zhURL) as? [String: String])

        #expect(Set(enDict.keys) == Set(zhDict.keys))
        #expect(zhDict["Recognized Device"] == "已识别设备")
        #expect(zhDict["Manufacturer"] == "设备厂商")
        #expect(zhDict["Device Model"] == "设备型号")
        #expect(zhDict["Device Name"] == "设备名称")
        #expect(zhDict["Brand OnePlus"] == "一加")
        #expect(zhDict["Brand Xiaomi"] == "小米")
        #expect(zhDict["Brand Samsung"] == "三星")
        #expect(zhDict["Identify Device"] == "识别设备信息")
    }
}
