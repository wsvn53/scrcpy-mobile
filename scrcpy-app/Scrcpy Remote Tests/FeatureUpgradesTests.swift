//
//  FeatureUpgradesTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests covering:
//  1. Comprehensive Simplified Chinese localization & Live Activity status classification
//  2. Android 3-button navigation bar styles, ordering, and invariant logical identifiers
//  3. Audio coexistence (DuckOthers fix) & ADB --audio-bit-rate / --audio-buffer mapping
//  4. Screen edge gesture anti-accidental-touch toggle default & persistence
//

import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Scrcpy_Remote

@Suite(.serialized)
struct FeatureUpgradesTests {

    // MARK: - 1. ADB Audio Parameters & Backward Compatibility

    @Test func adbSessionOptions_legacyDecodeDefaults() throws {
        // Legacy JSON missing audioBitRate and audioBuffer fields
        let legacyJSON = """
        {
            "maxScreenSize": "1280",
            "bitRate": "4M",
            "maxFPS": "60",
            "enableAudio": true,
            "audioCodec": "opus"
        }
        """
        let decoded = try JSONDecoder().decode(ADBSessionOptions.self, from: Data(legacyJSON.utf8))
        #expect(decoded.audioBitRate == "128K")
        #expect(decoded.audioBuffer == "150")
        #expect(decoded.audioCodec == .opus)
        #expect(decoded.enableAudio == true)
    }

    @Test func scrcpyArgs_audioBitRateAndBufferMapping() {
        // Opus with custom bit rate and low-latency buffer
        let opusArgs = ScrcpyADBClient.buildScrcpyArgs(
            forSerial: "192.168.1.50:5555",
            sessionArguments: [
                "adbOptions": [
                    "enableAudio": true,
                    "audioCodec": "opus",
                    "audioBitRate": "256K",
                    "audioBuffer": "50"
                ]
            ]
        )
        #expect(opusArgs.contains("--audio-codec=opus"))
        #expect(opusArgs.contains("--audio-bit-rate=256K"))
        #expect(opusArgs.contains("--audio-buffer=50"))
        #expect(!opusArgs.contains("--no-audio"))

        // AAC with 320K and 100ms buffer
        let aacArgs = ScrcpyADBClient.buildScrcpyArgs(
            forSerial: "192.168.1.50:5555",
            sessionArguments: [
                "adbOptions": [
                    "enableAudio": true,
                    "audioCodec": "aac",
                    "audioBitRate": "320K",
                    "audioBuffer": "100"
                ]
            ]
        )
        #expect(aacArgs.contains("--audio-codec=aac"))
        #expect(aacArgs.contains("--audio-bit-rate=320K"))
        #expect(aacArgs.contains("--audio-buffer=100"))

        // Lossless codecs (flac / raw) must NOT receive --audio-bit-rate
        let flacArgs = ScrcpyADBClient.buildScrcpyArgs(
            forSerial: "192.168.1.50:5555",
            sessionArguments: [
                "adbOptions": [
                    "enableAudio": true,
                    "audioCodec": "flac",
                    "audioBitRate": "320K",
                    "audioBuffer": "150"
                ]
            ]
        )
        #expect(flacArgs.contains("--audio-codec=flac"))
        #expect(!flacArgs.contains(where: { $0.hasPrefix("--audio-bit-rate=") }))
        #expect(flacArgs.contains("--audio-buffer=150"))

        // Disabled audio passes --no-audio and omits --audio-bit-rate
        let mutedArgs = ScrcpyADBClient.buildScrcpyArgs(
            forSerial: "192.168.1.50:5555",
            sessionArguments: [
                "adbOptions": [
                    "enableAudio": false,
                    "audioCodec": "opus",
                    "audioBitRate": "192K"
                ]
            ]
        )
        #expect(mutedArgs.contains("--no-audio"))
        #expect(!mutedArgs.contains(where: { $0.hasPrefix("--audio-bit-rate=") }))
    }

    // MARK: - 2. Audio Coexistence Mode (DuckOthers Fix)

    @Test func audioMixMode_avAudioSessionOptionsAndSDLResolution() {
        // AVAudioSession options
        #expect(AudioMixMode.mix.avAudioSessionCategoryOptions == [.mixWithOthers])
        #expect(!AudioMixMode.mix.avAudioSessionCategoryOptions.contains(.duckOthers))
        #expect(AudioMixMode.duck.avAudioSessionCategoryOptions == [.mixWithOthers, .duckOthers])
        #expect(AudioMixMode.solo.avAudioSessionCategoryOptions.isEmpty)

        // ObjC / SDL hint resolution
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: nil) == "mix")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "") == "mix")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "unknown") == "mix")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "mix") == "mix")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "duck") == "duck")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "DUCK") == "duck")
        #expect(ScrcpyADBClient.resolvedAudioMixMode(forRawValue: "solo") == "solo")

        // Persistence via UserDefaults
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: kUserDefaultsAudioMixMode)
        defer {
            if let original { defaults.set(original, forKey: kUserDefaultsAudioMixMode) }
            else { defaults.removeObject(forKey: kUserDefaultsAudioMixMode) }
        }

        defaults.removeObject(forKey: kUserDefaultsAudioMixMode)
        #expect(AudioMixMode.current == .mix)

        defaults.set(AudioMixMode.duck.rawValue, forKey: kUserDefaultsAudioMixMode)
        #expect(AudioMixMode.current == .duck)

        defaults.set(AudioMixMode.solo.rawValue, forKey: kUserDefaultsAudioMixMode)
        #expect(AudioMixMode.current == .solo)
    }

    // MARK: - 3. Android 3-Button Nav Bar Style, Order & Logical IDs

    @Test @MainActor func navBarIcons_classicRenderingAndOrderWithInvariantIDs() {
        // CoreGraphics template icons for all three buttons
        for buttonType in [kButtonTypeBack, kButtonTypeHome, kButtonTypeSwitch] {
            let icon = ScrcpyMenuView.classicNavIcon(forButtonType: buttonType)
            #expect(icon.renderingMode == .alwaysTemplate)
            #expect(icon.size.width == 22.0)
            #expect(icon.size.height == 22.0)
        }

        // Ordering helper
        #expect(ScrcpyMenuView.orderedNavButtonTypes(forOrder: nil) == [kButtonTypeBack, kButtonTypeHome, kButtonTypeSwitch])
        #expect(ScrcpyMenuView.orderedNavButtonTypes(forOrder: kNavBarButtonOrderBackLeft) == [kButtonTypeBack, kButtonTypeHome, kButtonTypeSwitch])
        #expect(ScrcpyMenuView.orderedNavButtonTypes(forOrder: kNavBarButtonOrderBackRight) == [kButtonTypeSwitch, kButtonTypeHome, kButtonTypeBack])

        // Live ScrcpyMenuView button ordering & invariant accessibilityIdentifier
        let defaults = UserDefaults.standard
        let oldStyle = defaults.object(forKey: kUserDefaultsNavBarIconStyle)
        let oldOrder = defaults.object(forKey: kUserDefaultsNavBarButtonOrder)
        defer {
            if let oldStyle { defaults.set(oldStyle, forKey: kUserDefaultsNavBarIconStyle) }
            else { defaults.removeObject(forKey: kUserDefaultsNavBarIconStyle) }
            if let oldOrder { defaults.set(oldOrder, forKey: kUserDefaultsNavBarButtonOrder) }
            else { defaults.removeObject(forKey: kUserDefaultsNavBarButtonOrder) }
        }

        defaults.set(kNavBarIconStyleClassic, forKey: kUserDefaultsNavBarIconStyle)
        defaults.set(kNavBarButtonOrderBackLeft, forKey: kUserDefaultsNavBarButtonOrder)

        let menuView = ScrcpyMenuView(frame: .zero)
        menuView.configure(for: .ADB)

        let leftOrderIDs = menuView.visibleMenuButtons().prefix(3).compactMap { $0.accessibilityIdentifier }
        #expect(leftOrderIDs == [kButtonTypeBack, kButtonTypeHome, kButtonTypeSwitch])

        // Switch style to original AND order to back_right, then refresh live
        defaults.set(kNavBarIconStyleOriginal, forKey: kUserDefaultsNavBarIconStyle)
        defaults.set(kNavBarButtonOrderBackRight, forKey: kUserDefaultsNavBarButtonOrder)
        menuView.refreshNavBarAppearanceAndOrder()

        let rightOrderIDs = menuView.visibleMenuButtons().prefix(3).compactMap { $0.accessibilityIdentifier }
        #expect(rightOrderIDs == [kButtonTypeSwitch, kButtonTypeHome, kButtonTypeBack])
    }

    // MARK: - 4. Edge Gesture Anti-Accidental-Touch Toggle

    @Test func deferEdgeGestures_defaultAndPersistence() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: kUserDefaultsDeferEdgeGestures)
        defer {
            if let original { defaults.set(original, forKey: kUserDefaultsDeferEdgeGestures) }
            else { defaults.removeObject(forKey: kUserDefaultsDeferEdgeGestures) }
        }

        defaults.removeObject(forKey: kUserDefaultsDeferEdgeGestures)
        let settings = AppSettings()
        #expect(settings.deferEdgeGestures == true)

        settings.deferEdgeGestures = false
        #expect(defaults.bool(forKey: kUserDefaultsDeferEdgeGestures) == false)

        settings.deferEdgeGestures = true
        #expect(defaults.bool(forKey: kUserDefaultsDeferEdgeGestures) == true)
    }

    @Test @MainActor func hapticSettings_defaultsPersistenceAndClamping() {
        let defaults = UserDefaults.standard
        let originalSync = defaults.object(forKey: RemoteHapticSettings.syncEnabledKey)
        let originalScale = defaults.object(forKey: RemoteHapticSettings.intensityScaleKey)
        defer {
            if let originalSync { defaults.set(originalSync, forKey: RemoteHapticSettings.syncEnabledKey) }
            else { defaults.removeObject(forKey: RemoteHapticSettings.syncEnabledKey) }
            if let originalScale { defaults.set(originalScale, forKey: RemoteHapticSettings.intensityScaleKey) }
            else { defaults.removeObject(forKey: RemoteHapticSettings.intensityScaleKey) }
        }

        defaults.removeObject(forKey: RemoteHapticSettings.syncEnabledKey)
        defaults.removeObject(forKey: RemoteHapticSettings.intensityScaleKey)

        // Defaults: enabled = true, intensityScale = 1.0 (100%)
        #expect(RemoteHapticSettings.syncAndroidHaptics == true)
        #expect(abs(RemoteHapticSettings.intensityScale - 1.0) < 0.0001)

        let settings = AppSettings()
        #expect(settings.syncAndroidHaptics == true)
        #expect(abs(settings.hapticIntensityScale - 1.0) < 0.0001)

        // Toggle & scale persistence
        settings.syncAndroidHaptics = false
        #expect(RemoteHapticSettings.syncAndroidHaptics == false)
        #expect(defaults.bool(forKey: RemoteHapticSettings.syncEnabledKey) == false)

        settings.syncAndroidHaptics = true
        #expect(RemoteHapticSettings.syncAndroidHaptics == true)

        settings.hapticIntensityScale = 1.3
        #expect(abs(RemoteHapticSettings.intensityScale - 1.3) < 0.0001)

        // Clamping out-of-range values
        RemoteHapticSettings.intensityScale = 2.2
        #expect(abs(RemoteHapticSettings.intensityScale - 1.5) < 0.0001)

        RemoteHapticSettings.intensityScale = 0.1
        #expect(abs(RemoteHapticSettings.intensityScale - 0.5) < 0.0001)
    }

    // MARK: - 5. Localization & Live Activity Status Classification

    @Test func liveActivityStatusClassification_connectingAndFailedNotTreatedAsConnected() {
        if #available(iOS 16.1, *) {
            let connecting = ScrcpyLiveActivityAttributes.ContentState(
                sessionName: "Pixel",
                deviceType: "adb",
                hostAddress: "192.168.1.2",
                port: "5555",
                connectionStatus: "Connecting",
                connectionStatusCode: 4, // connecting
                isConnected: false
            )
            #expect(connecting.isConnectingState == true)
            #expect(connecting.isConnectedState == false)
            #expect(connecting.isFailedState == false)

            let failed = ScrcpyLiveActivityAttributes.ContentState(
                sessionName: "Pixel",
                deviceType: "adb",
                hostAddress: "192.168.1.2",
                port: "5555",
                connectionStatus: "Connection Failed",
                connectionStatusCode: 5, // connectingFailed
                isConnected: false
            )
            #expect(failed.isFailedState == true)
            #expect(failed.isConnectedState == false)
            #expect(failed.isConnectingState == false)

            let connected = ScrcpyLiveActivityAttributes.ContentState(
                sessionName: "Pixel",
                deviceType: "adb",
                hostAddress: "192.168.1.2",
                port: "5555",
                connectionStatus: "Connected",
                connectionStatusCode: 7, // sdlWindowAppeared
                isConnected: true
            )
            #expect(connected.isConnectedState == true)
            #expect(connected.isFailedState == false)
            #expect(connected.isConnectingState == false)
        }
    }

    @Test func errorLocalizer_friendlyGuidanceForLowLevelErrors() {
        let refused = ScrcpyErrorLocalizer.localizedMessage(for: "unable to connect to 192.168.1.10:5555: Connection refused")
        #expect(refused.contains("Connection refused"))
        #expect(refused.count > "unable to connect to 192.168.1.10:5555: Connection refused".count)

        let unauthorized = ScrcpyErrorLocalizer.localizedMessage(for: "device unauthorized")
        #expect(unauthorized.contains("device unauthorized"))
        #expect(unauthorized.count > "device unauthorized".count)

        let timeout = ScrcpyErrorLocalizer.localizedMessage(for: "Operation timed out")
        #expect(timeout.contains("Operation timed out"))
        #expect(timeout.count > "Operation timed out".count)
    }

    @Test func localizationBundles_enAndZhHansParityAndInfoPlist() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)

        func loadStringsDict(lproj: String, table: String) throws -> [String: String] {
            let url = try #require(appBundle.url(forResource: table, withExtension: "strings", subdirectory: "\(lproj).lproj"))
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String])
            return dict
        }

        let enStrings = try loadStringsDict(lproj: "en", table: "Localizable")
        let zhStrings = try loadStringsDict(lproj: "zh-Hans", table: "Localizable")
        #expect(enStrings.count > 600)
        #expect(Set(enStrings.keys) == Set(zhStrings.keys))
        #expect(zhStrings["Navigation Bar Icon Style"] == "导航栏图标样式")
        #expect(zhStrings["Audio & Background Music"] == "音频与背景音乐共存")
        #expect(zhStrings["Prevent Accidental Edge Gestures (Swipe Twice to Exit)"] == "投屏防误触边缘手势（需二次滑动退出）")
        #expect(zhStrings["Remote Camera"] == "远端相机")
        #expect(zhStrings["Sync Android Haptics"] == "同步安卓震动反馈")
        #expect(zhStrings["Haptic Intensity"] == "震动强度")

        let enInfo = try loadStringsDict(lproj: "en", table: "InfoPlist")
        let zhInfo = try loadStringsDict(lproj: "zh-Hans", table: "InfoPlist")
        #expect(Set(enInfo.keys) == Set(zhInfo.keys))
        #expect(zhInfo["NSCameraUsageDescription"]?.isEmpty == false)
        #expect(zhInfo["NSLocalNetworkUsageDescription"]?.isEmpty == false)
        #expect(zhInfo["NSBluetoothAlwaysUsageDescription"]?.isEmpty == false)
    }

    // MARK: - 6. Connection Progress & Status Localization

    private func localizedBundle(for lproj: String) throws -> Bundle {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let path = try #require(appBundle.path(forResource: lproj, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    @Test func connectionProgressLocalizer_staticCAndVNCMessages() throws {
        let zhBundle = try localizedBundle(for: "zh-Hans")
        let enBundle = try localizedBundle(for: "en")

        let expectedZh: [(String, String)] = [
            ("SDL Inited", "显示引擎已初始化"),
            ("Scrcpy connected", "Scrcpy 已连接"),
            ("SDL Window Created", "投屏窗口已创建"),
            ("SDL window created successfully", "投屏窗口已创建"),
            ("First frame rendered", "首帧画面已渲染"),
            ("Scrcpy connect failed", "Scrcpy 连接失败"),
            ("Scrcpy disconnected", "Scrcpy 已断开连接"),
            ("VNC client cleaned up", "VNC 客户端已清理"),
            ("VNC connection cancelled", "已取消 VNC 连接"),
            ("Starting ADB...", "正在启动 ADB 服务..."),
            ("Waiting for device...", "正在等待设备响应..."),
            ("Authorizing...", "正在请求设备授权..."),
            ("Pushing scrcpy server...", "正在推送 scrcpy 服务端..."),
            ("Launching scrcpy...", "正在启动 scrcpy 投屏服务..."),
            ("Preparing connection...", "正在准备连接..."),
            ("Connecting to ADB device", "正在连接 ADB 设备"),
            ("SDL initialized successfully", "SDL 初始化成功"),
            ("VNC client connected successfully", "VNC 客户端连接成功"),
        ]

        for (raw, expected) in expectedZh {
            let localized = ScrcpyErrorLocalizer.localizedMessage(for: raw, bundle: zhBundle)
            #expect(localized == expected, "Expected '\(raw)' -> '\(expected)', got '\(localized)'")
        }

        // Verify English locale stays natural and non-empty
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: "SDL Inited", bundle: enBundle) == "Display engine initialized")
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: "SDL Window Created", bundle: enBundle) == "Display window created")
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: "Scrcpy connected", bundle: enBundle) == "Scrcpy connected")
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: "First frame rendered", bundle: enBundle) == "First frame rendered")
    }

    @Test func connectionProgressLocalizer_dynamicParametersAndStages() throws {
        let zhBundle = try localizedBundle(for: "zh-Hans")
        let enBundle = try localizedBundle(for: "en")

        // IP:port
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Connecting to 192.168.1.100:5555...", bundle: zhBundle)
                == "正在连接 192.168.1.100:5555"
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Connecting to 192.168.1.100:5555...", bundle: enBundle)
                == "Connecting to 192.168.1.100:5555"
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Establishing network connection to 10.0.0.8:5900...", bundle: zhBundle)
                == "正在建立到 10.0.0.8:5900 的网络连接"
        )

        // Device name / serial
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Connecting to Pixel 8 Pro...", bundle: zhBundle)
                == "正在连接 Pixel 8 Pro"
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "connected to 192.168.1.100:5555", bundle: zhBundle)
                == "已连接到 192.168.1.100:5555"
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "already connected to 192.168.1.100:5555", bundle: zhBundle)
                == "已连接到 192.168.1.100:5555"
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Waiting for device (192.168.1.88:5555)...", bundle: zhBundle)
                == "正在等待设备 (192.168.1.88:5555)..."
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Authorizing Pixel 8...", bundle: zhBundle)
                == "正在向 Pixel 8 请求授权..."
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Launching scrcpy on Xiaomi 14...", bundle: zhBundle)
                == "正在 Xiaomi 14 上启动 scrcpy..."
        )

        // Stage & percentage
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Pushing scrcpy server (68%)...", bundle: zhBundle)
                == "正在推送 scrcpy 服务端 (68%)..."
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Pushing scrcpy server... 100%", bundle: zhBundle)
                == "正在推送 scrcpy 服务端 (100%)..."
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Establishing ADB tunnel...", bundle: zhBundle)
                == "正在建立ADB 隧道..."
        )
        #expect(
            ScrcpyErrorLocalizer.localizedMessage(for: "Establishing video stream (50%)...", bundle: zhBundle)
                == "正在建立视频流 (50%)..."
        )

        // ADB device connect status line
        let deviceStatus = ScrcpyErrorLocalizer.localizedMessage(
            for: "Device connect status:\n192.168.1.100:5555 -> unauthorized",
            bundle: zhBundle
        )
        #expect(deviceStatus.contains("192.168.1.100:5555"))
        #expect(deviceStatus.contains("未授权"))
        #expect(!deviceStatus.contains("-> unauthorized"))

        // Low-level error in zh-Hans includes Chinese guidance and keeps raw diagnostic detail
        let refusedZh = ScrcpyErrorLocalizer.localizedMessage(
            for: "unable to connect to 192.168.1.10:5555: Connection refused",
            bundle: zhBundle
        )
        #expect(refusedZh.contains("目标设备拒绝了连接"))
        #expect(refusedZh.contains("Connection refused"))

        // Already-guided ADB unreachable / Tailscale / auth errors must not stack duplicate guidance
        let preGuided = "failed to connect to '192.168.1.10:5555': Connection refused\n\n无法连接到目标设备。请检查 IP 与端口是否正确、设备是否处于同一网络，以及无线调试（ADB over TCP）是否已开启。"
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: preGuided, bundle: zhBundle) == preGuided)

        let preGuidedAuth = "failed to authenticate to 192.168.1.10:5555\n\n请在 Android 设备上查看并允许 ADB 调试授权弹窗。"
        #expect(ScrcpyErrorLocalizer.localizedMessage(for: preGuidedAuth, bundle: zhBundle) == preGuidedAuth)
    }

    @Test func scrcpyStatusSDLInited_isConnectingAndHasLocalizedDescription() {
        #expect(ScrcpyStatusSDLInited.isConnecting == true)
        #expect(ScrcpyStatusSDLInited.isActive == true)
        #expect(!ScrcpyStatusSDLInited.description.contains("Unknown"))
        #expect(!ScrcpyStatusSDLInited.description.contains("未知状态"))
    }
}
