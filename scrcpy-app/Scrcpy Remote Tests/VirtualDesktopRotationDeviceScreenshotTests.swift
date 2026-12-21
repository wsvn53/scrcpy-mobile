//
//  VirtualDesktopRotationDeviceScreenshotTests.swift
//  Scrcpy Remote Tests
//
//  Comprehensive physical-device unit tests covering:
//  1. Requirement 1: Android device-side screenshot dispatch (main display KEYCODE_SYSRQ 120,
//     virtual display dumpsys ID parsing + `screencap -d` + MediaStore scan + frame push fallback, VNC notice).
//  2. Requirement 2: Screen rotation button & coordinator (main display ROTATE_DEVICE,
//     virtual display seamless W<->H resize swap, VNC handling, floating menu button exposure).
//  3. Requirement 3: Virtual Desktop (DeX / --new-display) resolution/DPI/16px alignment,
//     adaptive resize threshold, scrcpy v4.0 CLI args (--new-display, --flex-display,
//     --no-vd-destroy-content, --display-ime-policy=local, --start-app, --display-id exclusion),
//     remote app list parsing & filtering, and iPadOS multi-window Scene guard & Info.plist.
//  4. iPadOS windowed rendering bugfix: scene-bounds resolution, aspect-fit viewport, and 1:1 touch mapping.
//

import Foundation
import Testing
import UIKit
@testable import Scrcpy_Remote

// MARK: - Mocks

private final class MockAndroidScreenshotDependencies: AndroidDeviceScreenshotDependencies {
    var isKeyInjectionReady: Bool = true
    var sysRqEvents: [Bool] = []
    var virtualDisplayIdToReturn: String? = "11529215050235899651"
    var screencapShouldSucceed: Bool = true
    var framePushShouldSucceed: Bool = true

    var screencapCalls: [(displayId: String?, remotePath: String)] = []
    var framePushPaths: [String] = []
    var mediaScanPaths: [String] = []

    func injectSysRqKey(isDown: Bool) -> Bool {
        sysRqEvents.append(isDown)
        return true
    }

    func resolveVirtualDisplayId() -> String? {
        virtualDisplayIdToReturn
    }

    func runDeviceScreencap(displayId: String?, remotePath: String) -> Bool {
        screencapCalls.append((displayId, remotePath))
        return screencapShouldSucceed
    }

    func pushCurrentFramePNGToAndroid(remotePath: String) -> Bool {
        framePushPaths.append(remotePath)
        return framePushShouldSucceed
    }

    func triggerAndroidMediaScan(remotePath: String) {
        mediaScanPaths.append(remotePath)
    }
}

private final class MockRotationDependencies: ScreenRotationDependencies {
    var isControlChannelReady: Bool = true
    var isVirtualDisplaySession: Bool = false
    var isVirtualDisplayFlexEnabled: Bool = false
    var frameSize: (width: Int, height: Int)? = (1080, 2400)

    var rotateProtocolCalls = 0
    var resizeCalls: [(width: Int, height: Int)] = []

    func currentRemoteFrameSize() -> (width: Int, height: Int)? {
        frameSize
    }

    func sendRotateDeviceControlMessage() -> Bool {
        rotateProtocolCalls += 1
        return true
    }

    func sendResizeVirtualDisplay(width: Int, height: Int) -> Bool {
        resizeCalls.append((width, height))
        return true
    }
}

// MARK: - Test Suite

@Suite(.serialized)
struct VirtualDesktopRotationDeviceScreenshotTests {

    // MARK: - 1. Requirement 1: Android Device-Side Screenshot

    @Test func deviceScreenshot_mainDisplayInjectsSysRqDownAndUp() async {
        let deps = MockAndroidScreenshotDependencies()
        deps.isKeyInjectionReady = true

        let coordinator = AndroidDeviceScreenshotCoordinator(
            dependencies: deps,
            cooldownSeconds: 0.5,
            keyUpDelaySeconds: 0.01,
            nowProvider: { 100.0 },
            dispatchQueue: DispatchQueue(label: "test.screenshot.main")
        )

        let outcome: DeviceScreenshotOutcome = await withCheckedContinuation { continuation in
            coordinator.triggerScreenshot(mode: .mainDisplay) { result in
                continuation.resume(returning: result)
            }
        }

        #expect(outcome == .triggeredSysRqKeycode)
        #expect(deps.sysRqEvents == [true, false])
        #expect(deps.screencapCalls.isEmpty)
        #expect(deps.framePushPaths.isEmpty)
        #expect(AndroidDeviceScreenshotCoordinator.androidKeycodeSysRq == 120)
    }

    @Test func deviceScreenshot_mainDisplayFallsBackToOnDeviceScreencapWhenControlUnavailable() async {
        let deps = MockAndroidScreenshotDependencies()
        deps.isKeyInjectionReady = false
        let fixedPath = "/sdcard/Pictures/Screenshots/Scrcpy_TestMain.png"

        let coordinator = AndroidDeviceScreenshotCoordinator(
            dependencies: deps,
            cooldownSeconds: 0.5,
            nowProvider: { 150.0 },
            remotePathProvider: { fixedPath },
            dispatchQueue: DispatchQueue(label: "test.screenshot.main.fallback")
        )

        let outcome: DeviceScreenshotOutcome = await withCheckedContinuation { continuation in
            coordinator.triggerScreenshot(mode: .mainDisplay) { result in
                continuation.resume(returning: result)
            }
        }

        #expect(outcome == .savedOnDeviceViaScreencap(remotePath: fixedPath, displayId: nil))
        #expect(deps.screencapCalls.count == 1)
        #expect(deps.screencapCalls.first?.displayId == nil)
        #expect(deps.mediaScanPaths == [fixedPath])
    }

    @Test func deviceScreenshot_virtualDisplayUsesScreencapWithDisplayIdAndFallsBackToAndroidPush() async {
        // Case A: screencap -d succeeds directly on Android
        let depsA = MockAndroidScreenshotDependencies()
        depsA.virtualDisplayIdToReturn = "4619827259835644673"
        depsA.screencapShouldSucceed = true
        let pathA = "/sdcard/Pictures/Screenshots/Scrcpy_VD_A.png"

        let coordA = AndroidDeviceScreenshotCoordinator(
            dependencies: depsA,
            cooldownSeconds: 0.5,
            nowProvider: { 200.0 },
            remotePathProvider: { pathA },
            dispatchQueue: DispatchQueue(label: "test.screenshot.vd.a")
        )

        let outcomeA: DeviceScreenshotOutcome = await withCheckedContinuation { continuation in
            coordA.triggerScreenshot(mode: .virtualDisplay(explicitDisplayId: nil)) { result in
                continuation.resume(returning: result)
            }
        }

        #expect(outcomeA == .savedOnDeviceViaScreencap(remotePath: pathA, displayId: "4619827259835644673"))
        #expect(depsA.sysRqEvents.isEmpty) // Virtual display does NOT rely on display-0 SYSRQ
        #expect(depsA.screencapCalls.first?.displayId == "4619827259835644673")
        #expect(depsA.mediaScanPaths == [pathA])

        // Case B: Android 14 ROM rejects screencap -d -> pushes clean virtual frame PNG to Android Gallery
        let depsB = MockAndroidScreenshotDependencies()
        depsB.virtualDisplayIdToReturn = "2"
        depsB.screencapShouldSucceed = false
        depsB.framePushShouldSucceed = true
        let pathB = "/sdcard/Pictures/Screenshots/Scrcpy_VD_B.png"

        let coordB = AndroidDeviceScreenshotCoordinator(
            dependencies: depsB,
            cooldownSeconds: 0.5,
            nowProvider: { 210.0 },
            remotePathProvider: { pathB },
            dispatchQueue: DispatchQueue(label: "test.screenshot.vd.b")
        )

        let outcomeB: DeviceScreenshotOutcome = await withCheckedContinuation { continuation in
            coordB.triggerScreenshot(mode: .virtualDisplay(explicitDisplayId: nil)) { result in
                continuation.resume(returning: result)
            }
        }

        #expect(outcomeB == .savedOnDeviceViaFramePush(remotePath: pathB))
        #expect(depsB.framePushPaths == [pathB])
        #expect(depsB.mediaScanPaths == [pathB])
    }

    @Test func deviceScreenshot_vncUnsupportedAndDumpsysParsersAndShellCommands() async {
        let deps = MockAndroidScreenshotDependencies()
        let coord = AndroidDeviceScreenshotCoordinator(dependencies: deps)
        let outcome: DeviceScreenshotOutcome = await withCheckedContinuation { continuation in
            coord.triggerScreenshot(mode: .unsupportedVNC) { result in
                continuation.resume(returning: result)
            }
        }
        #expect(outcome == .unsupportedVNC)
        #expect(deps.sysRqEvents.isEmpty)

        // SurfaceFlinger --display-id virtual display parsing
        let sfOutput = """
        Display 4630946446063164545 (HWC display 0): port=129 pnpId=QCM displayName="Built-in Screen"
        Display 11529215050235899651 (virtual, scrcpy): displayName="scrcpy"
        """
        let parsedSF = AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: sfOutput,
            dumpsysDisplayOutput: ""
        )
        #expect(parsedSF == "11529215050235899651")

        // Fallback dumpsys display parsing
        let displayDump = """
        DisplayDeviceInfo{"Built-in Screen": uniqueId="local:0", displayId 0}
        DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.genymobile.scrcpy", mDisplayId=3}
        """
        let parsedDump = AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: "",
            dumpsysDisplayOutput: displayDump
        )
        #expect(parsedDump == "3")

        // Shell command safety
        let cmd = AndroidScreenshotCommandBuilder.screencapShellCommand(
            displayId: "3; rm -rf /",
            remotePath: "/sdcard/Pictures/Screenshots/Scrcpy_1.png"
        )
        #expect(cmd.contains("screencap -d 3 -p '/sdcard/Pictures/Screenshots/Scrcpy_1.png'"))
        #expect(!cmd.contains("rm -rf"))

        let scanCmd = AndroidScreenshotCommandBuilder.mediaScanShellCommand(
            remotePath: "/sdcard/Pictures/Screenshots/Scrcpy_1.png"
        )
        #expect(scanCmd.contains("content call --uri content://media --method scan_file"))
        #expect(scanCmd.contains("MEDIA_SCANNER_SCAN_FILE"))
    }

    // MARK: - 2. Requirement 2: Screen Rotation & Menu Bar Exposure

    @Test func screenRotation_mainDisplayVirtualFlexSwapAndVNC() {
        // Main display -> SC_CONTROL_MSG_TYPE_ROTATE_DEVICE
        let mainDeps = MockRotationDependencies()
        mainDeps.isVirtualDisplaySession = false
        let mainCoord = ScreenRotationCoordinator(dependencies: mainDeps)
        #expect(mainCoord.rotate(deviceType: .ADB) == .rotatedMainDisplayViaProtocol)
        #expect(mainDeps.rotateProtocolCalls == 1)
        #expect(mainDeps.resizeCalls.isEmpty)

        // Virtual display with flex enabled -> swaps 1100x1600 -> 1600x1104 (16px aligned)
        let vdDeps = MockRotationDependencies()
        vdDeps.isVirtualDisplaySession = true
        vdDeps.isVirtualDisplayFlexEnabled = true
        vdDeps.frameSize = (1104, 1600)
        let vdCoord = ScreenRotationCoordinator(dependencies: vdDeps)
        #expect(vdCoord.rotate(deviceType: .ADB) == .rotatedVirtualDisplayByResize(width: 1600, height: 1104))
        #expect(vdDeps.resizeCalls.count == 1)
        #expect(vdDeps.resizeCalls.first?.width == 1600 && vdDeps.resizeCalls.first?.height == 1104)

        // Virtual display without flex -> falls back to ROTATE_DEVICE
        let vdNoFlex = MockRotationDependencies()
        vdNoFlex.isVirtualDisplaySession = true
        vdNoFlex.isVirtualDisplayFlexEnabled = false
        let vdNoFlexCoord = ScreenRotationCoordinator(dependencies: vdNoFlex)
        #expect(vdNoFlexCoord.rotate(deviceType: .ADB) == .rotatedVirtualDisplayViaProtocol)
        #expect(vdNoFlex.rotateProtocolCalls == 1)

        // VNC -> unsupportedVNC
        #expect(mainCoord.rotate(deviceType: .VNC) == .unsupportedVNC)

        // Control channel unavailable
        mainDeps.isControlChannelReady = false
        #expect(mainCoord.rotate(deviceType: .ADB) == .controlChannelUnavailable)
    }

    @Test @MainActor func menuView_exposesRotateAndAppsButtonsInADBAndHidesInVNC() {
        let menuView = ScrcpyMenuView(frame: .zero)

        menuView.configure(for: .ADB)
        let adbIDs = menuView.visibleMenuButtons().compactMap(\.accessibilityIdentifier)
        #expect(adbIDs.contains(kButtonTypeRotate))
        #expect(adbIDs.contains(kButtonTypeApps))
        #expect(adbIDs.contains(kButtonTypeScreenshot))
        #expect(adbIDs.contains(kButtonTypeHardwareKeys))
        #expect(adbIDs.contains(kButtonTypeCamera))

        menuView.configure(for: .VNC)
        let vncIDs = menuView.visibleMenuButtons().compactMap(\.accessibilityIdentifier)
        #expect(!vncIDs.contains(kButtonTypeRotate))
        #expect(!vncIDs.contains(kButtonTypeApps))
        #expect(vncIDs.contains(kButtonTypeClipboardSync))
    }

    // MARK: - 3. Requirement 3: Virtual Display Resolution, CLI Args, Remote Apps & Multi-Window

    @Test func virtualDisplayCalculator_alignmentTabletDPIAndAdaptiveResizeThresholds() {
        // iPad Pro 11" landscape full screen (1194x834 @2x -> capped to 2048 long edge, 16px aligned)
        let padLandscape = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 1194, height: 834),
            scale: 2.0,
            dpiMode: .autoTablet,
            isPad: true
        )
        #expect(padLandscape.width % 16 == 0)
        #expect(padLandscape.height % 16 == 0)
        #expect(padLandscape.width > padLandscape.height)
        #expect(max(padLandscape.width, padLandscape.height) <= 2048)
        // Smallest width dp = min(w,h) * 160 / dpi >= 600dp so Android apps enable tablet layouts
        let smallestWidthDp = Double(min(padLandscape.width, padLandscape.height)) * 160.0 / Double(padLandscape.dpi)
        #expect(smallestWidthDp >= 600.0)

        // iPad Split View 50/50 (~590x834 @2x -> portrait aspect)
        let padSplit = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 590, height: 834),
            scale: 2.0,
            dpiMode: .autoTablet,
            isPad: true
        )
        #expect(padSplit.width % 16 == 0)
        #expect(padSplit.height % 16 == 0)
        #expect(padSplit.height > padSplit.width)

        // Custom DPI respected
        let customSpec = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 900, height: 650),
            scale: 2.0,
            dpiMode: .custom,
            customDPI: 180,
            isPad: true
        )
        #expect(customSpec.dpi == 180)

        // Adaptive resize threshold ignores tiny jitter, triggers on real resize / aspect shift
        #expect(VirtualDisplayResolutionCalculator.shouldTriggerAdaptiveResize(
            currentWidth: 1920, currentHeight: 1344, targetWidth: 1936, targetHeight: 1344
        ) == false)
        #expect(VirtualDisplayResolutionCalculator.shouldTriggerAdaptiveResize(
            currentWidth: 1920, currentHeight: 1344, targetWidth: 1184, targetHeight: 1664
        ) == true)
    }

    @Test func scrcpyADBClient_buildsVirtualDesktopV4FlagsAndExcludesDisplayIdConflict() {
        let session = ScrcpySessionModel(host: "192.168.1.223", port: "5555", sessionName: "OnePlus")
        session.adbOptions.startNewDisplay = true
        session.adbOptions.displayWidth = "2048"
        session.adbOptions.displayHeight = "1424"
        session.adbOptions.displayDPI = "220"
        session.adbOptions.displayId = "1" // Must be ignored when --new-display is active
        session.adbOptions.virtualDisplayKeepContent = true
        session.adbOptions.virtualDisplayLocalIME = true
        session.adbOptions.virtualDisplayStartApp = "+com.android.chrome"

        let args = ScrcpyADBClient.buildScrcpyArgs(forSerial: "192.168.1.223:5555", sessionArguments: session.toDict())
        #expect(args.contains("--new-display=2048x1424/220"))
        #expect(args.contains("--flex-display"))
        #expect(args.contains("--render-fit=letterbox"))
        #expect(args.contains("--no-vd-destroy-content"))
        #expect(args.contains("--display-ime-policy=local"))
        #expect(args.contains("--start-app=+com.android.chrome"))
        #expect(!args.contains(where: { $0.hasPrefix("--display-id") }))
    }

    @Test func remoteAppListParser_parsesDeduplicatesFiltersAndPrioritizesRecents() {
        let launcherOut = """
        priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
          com.tencent.mm/.ui.LauncherUI
          tv.danmaku.bili/.MainActivityV2
          com.android.settings/.Settings
          com.tencent.mm/.ui.LauncherUI
          com.example.custom_notes/.MainActivity
        """
        let thirdPartyOut = """
        package:com.tencent.mm
        package:tv.danmaku.bili
        package:com.example.custom_notes
        """

        let apps = RemoteAppListParser.parse(
            launcherActivitiesOutput: launcherOut,
            thirdPartyPackagesOutput: thirdPartyOut
        )
        #expect(apps.count == 4)
        #expect(apps.first(where: { $0.packageName == "com.tencent.mm" })?.displayName.contains("微信") == true)
        #expect(apps.first(where: { $0.packageName == "com.android.settings" })?.isSystemApp == true)
        #expect(apps.first(where: { $0.packageName == "com.example.custom_notes" })?.displayName == "Custom notes")

        // Filter excluding system apps & prioritizing recent package
        let filtered = RemoteAppListParser.filter(
            apps: apps,
            query: "",
            includeSystemApps: false,
            recentPackageNames: ["tv.danmaku.bili"]
        )
        #expect(filtered.count == 3)
        #expect(filtered.first?.packageName == "tv.danmaku.bili")

        // Search by Chinese label or package name
        let byQuery = RemoteAppListParser.filter(
            apps: apps,
            query: "哔哩",
            includeSystemApps: true,
            recentPackageNames: []
        )
        #expect(byQuery.map(\.packageName) == ["tv.danmaku.bili"])
    }

    @Test func multiWindowSessionGuard_preventsConcurrentStreamingCollisionAcrossScenes() {
        let guardMachine = MultiWindowSessionGuard()

        // No active stream -> allow directly
        #expect(guardMachine.evaluateLaunch(fromSceneID: "scene-A") == .allowDirectly)

        // Scene A starts streaming
        guardMachine.markStreamingStarted(inSceneID: "scene-A", sessionTitle: "OnePlus 13T")
        #expect(guardMachine.evaluateLaunch(fromSceneID: "scene-A") == .allowDirectly)

        // Scene B tries to stream while Scene A is active -> requires safe switch confirmation
        #expect(
            guardMachine.evaluateLaunch(fromSceneID: "scene-B")
            == .confirmSwitchFromAnotherScene(activeSessionTitle: "OnePlus 13T")
        )

        // Stopping Scene B does not clear Scene A
        guardMachine.markStreamingStopped(forSceneID: "scene-B")
        #expect(guardMachine.activeStreamingSceneID == "scene-A")

        // Stopping active stream releases lock
        guardMachine.markStreamingStopped()
        #expect(guardMachine.evaluateLaunch(fromSceneID: "scene-B") == .allowDirectly)
    }

    // MARK: - 4. iPadOS Windowed Rendering Viewport & Touch Mapping Bugfix

    @Test func iPadWindowViewportCalculator_aspectFitAndExactTouchMappingAcrossWindowResizes() {
        // Scene bounds always win over stale fallback bounds (never UIScreen.main.bounds)
        let resolved = IPadWindowViewportCalculator.resolvedWindowBounds(
            sceneBounds: CGRect(x: 40, y: 20, width: 640, height: 780),
            fallbackBounds: CGRect(x: 0, y: 0, width: 1194, height: 834)
        )
        #expect(resolved == CGRect(x: 0, y: 0, width: 640, height: 780))

        // Portrait phone (1080x2400) inside wide iPad freeform window (900x700): centered, full height, unclipped
        let windowBounds = CGRect(x: 0, y: 0, width: 900, height: 700)
        let phoneFrame = CGSize(width: 1080, height: 2400)
        let videoRect = IPadWindowViewportCalculator.aspectFitVideoRect(videoSize: phoneFrame, inWindowBounds: windowBounds)

        #expect(abs(videoRect.height - 700) < 0.5)
        #expect(abs(videoRect.width - 315) < 0.5)
        #expect(abs(videoRect.midX - 450) < 0.5)
        #expect(abs(videoRect.minY) < 0.5)

        // Center touch maps exactly to (540, 1200)
        let centerMapped = IPadWindowViewportCalculator.mapWindowPointToRemoteFrame(
            point: CGPoint(x: 450, y: 350),
            windowBounds: windowBounds,
            remoteFrameSize: phoneFrame
        )
        #expect(centerMapped == CGPoint(x: 540, y: 1200))

        // After resizing window to narrower freeform size (420x800), mapping stays 1:1 exact
        let resizedBounds = CGRect(x: 0, y: 0, width: 420, height: 800)
        let topLeftOfVideo = IPadWindowViewportCalculator.aspectFitVideoRect(videoSize: phoneFrame, inWindowBounds: resizedBounds).origin
        let mappedOrigin = IPadWindowViewportCalculator.mapWindowPointToRemoteFrame(
            point: topLeftOfVideo,
            windowBounds: resizedBounds,
            remoteFrameSize: phoneFrame
        )
        #expect(mappedOrigin == CGPoint(x: 0, y: 0))
    }

    // MARK: - 5. Multi-Window Info.plist & Bilingual Localization Parity

    @Test func infoPlistAndLocalization_multiWindowAndNewFeatureKeys() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let info = try #require(appBundle.infoDictionary)

        let sceneManifest = try #require(info["UIApplicationSceneManifest"] as? [String: Any])
        #expect((sceneManifest["UIApplicationSupportsMultipleScenes"] as? Bool) == true)

        func loadDict(_ lproj: String) throws -> [String: String] {
            let url = try #require(appBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "\(lproj).lproj"))
            return try #require(NSDictionary(contentsOf: url) as? [String: String])
        }

        let en = try loadDict("en")
        let zh = try loadDict("zh-Hans")
        #expect(Set(en.keys) == Set(zh.keys))
        #expect(zh["Device screenshot triggered (saved to Android Photos)"] == "已触发设备截屏（保存至安卓相册）")
        #expect(zh["Rotate Screen"] == "旋转屏幕")
        #expect(zh["Virtual Desktop Mode (DeX / Independent Display)"] == "虚拟桌面模式（DeX / 独立副屏）")
        #expect(zh["Remote Apps"] == "远程应用")
        #expect(zh["Active Session in Another Window"] == "另一个窗口正在投屏")
    }
}
