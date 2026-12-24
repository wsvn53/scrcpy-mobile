//
//  ScreenshotHardwareKeyIPadTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests covering:
//  1. Android physical hardware keys catalog, short/long press injection plans & executor
//  2. Remote screenshot save state machine (throttling, auth statuses, fallback share)
//  3. Floating menu bar button visibility (ADB vs VNC) and HardwareKeyPanelView mode toggle
//  4. iPadOS adaptive grid columns, QR canvas sizing, and floating panel safe-area clamping
//  5. Info.plist & bilingual UTF-16 BE localization verification
//

import Foundation
import Testing
import UIKit
@testable import Scrcpy_Remote

private final class MockScreenshotDependencies: ScreenshotCaptureAndSaveDependencies {
    var imageToReturn: UIImage?
    var authStatus: ScreenshotPhotoAuthStatus = .authorized
    var requestedAuthResult: ScreenshotPhotoAuthStatus = .authorized
    var saveResult: Result<Void, Error> = .success(())

    var captureCalls = 0
    var requestAuthCalls = 0
    var saveCalls = 0

    func captureRemoteImage() -> UIImage? {
        captureCalls += 1
        return imageToReturn
    }

    func currentPhotoAuthorizationStatus() -> ScreenshotPhotoAuthStatus {
        authStatus
    }

    func requestPhotoAddAuthorization(_ completion: @escaping (ScreenshotPhotoAuthStatus) -> Void) {
        requestAuthCalls += 1
        completion(requestedAuthResult)
    }

    func saveImageToPhotoLibrary(_ image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        saveCalls += 1
        completion(saveResult)
    }
}

private func makeSampleRemoteImage(width: CGFloat = 120, height: CGFloat = 240) -> UIImage {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
    return renderer.image { ctx in
        UIColor.systemIndigo.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

@Suite(.serialized)
struct ScreenshotHardwareKeyIPadTests {

    // MARK: - 1. Hardware Keys Definitions & Injection Sequences

    @Test func hardwareKeys_completeCatalogAndExactAndroidKeycodes() {
        let keys = AndroidHardwareKey.allCases
        #expect(keys.count == 8)

        let expectedCodes: [(AndroidHardwareKey, Int32)] = [
            (.power, 26),
            (.volumeUp, 24),
            (.volumeDown, 25),
            (.volumeMute, 164),
            (.wakeup, 224),
            (.sleep, 223),
            (.assist, 219),
            (.camera, 27),
        ]
        for (key, expected) in expectedCodes {
            #expect(key.androidKeycode == expected)
            #expect(key.symbolImage() != nil)
            #expect(!key.localizedTitle.isEmpty)
        }
    }

    @Test func hardwareKeyEventPlanner_shortPressAndLongPressTiming() {
        let shortSteps = HardwareKeyEventPlanner.steps(for: .volumeUp, mode: .shortPress)
        #expect(shortSteps.count == 2)
        #expect(shortSteps[0] == HardwareKeyInjectionStep(keycode: 24, isDown: true, repeatCount: 0, delaySeconds: 0.0))
        #expect(shortSteps[1] == HardwareKeyInjectionStep(keycode: 24, isDown: false, repeatCount: 0, delaySeconds: 0.04))

        let longSteps = HardwareKeyEventPlanner.steps(for: .power, mode: .longPress)
        #expect(longSteps.count == 6)
        #expect(longSteps.first == HardwareKeyInjectionStep(keycode: 26, isDown: true, repeatCount: 0, delaySeconds: 0.0))
        #expect(longSteps.last == HardwareKeyInjectionStep(keycode: 26, isDown: false, repeatCount: 0, delaySeconds: 0.75))

        // Repeat frames must monotonically increment before release, and total duration >= 500ms
        let repeatCounts = longSteps.dropFirst().dropLast().map(\.repeatCount)
        #expect(repeatCounts == [1, 2, 3, 4])
        #expect(longSteps.dropFirst().dropLast().allSatisfy { $0.isDown })
        #expect((longSteps.last?.delaySeconds ?? 0) >= 0.75)
    }

    @Test func hardwareKeyInjector_dispatchesShortPressAndHandlesUnavailableChannel() async {
        // Not ready -> returns false and sends no events
        var sentWhenNotReady = 0
        let unavailableInjector = HardwareKeyInjector(
            isReadyProvider: { false },
            sendKey: { _, _, _ in
                sentWhenNotReady += 1
                return true
            }
        )
        #expect(unavailableInjector.inject(key: .power, mode: .shortPress) == false)
        #expect(sentWhenNotReady == 0)

        // Ready -> dispatches ACTION_DOWN then ACTION_UP
        var recorded: [(Int32, Bool, UInt32)] = []
        let lock = NSLock()
        let injector = HardwareKeyInjector(
            isReadyProvider: { true },
            sendKey: { code, isDown, repeatCount in
                lock.lock()
                recorded.append((code, isDown, repeatCount))
                lock.unlock()
                return true
            },
            dispatchQueue: DispatchQueue(label: "test.hwkey.injector")
        )

        let completed: Bool = await withCheckedContinuation { continuation in
            let accepted = injector.inject(key: .volumeDown, mode: .shortPress) { ok in
                continuation.resume(returning: ok)
            }
            #expect(accepted == true)
        }
        #expect(completed == true)

        let snapshot = lock.withLock { recorded }
        #expect(snapshot.count == 2)
        #expect(snapshot[0].0 == 25 && snapshot[0].1 == true && snapshot[0].2 == 0)
        #expect(snapshot[1].0 == 25 && snapshot[1].1 == false && snapshot[1].2 == 0)
    }

    // MARK: - 2. Screenshot Save State Machine & Permission Branches

    @Test func screenshotCoordinator_authorizedAndLimitedSaveSuccessfully() {
        for status in [ScreenshotPhotoAuthStatus.authorized, .limited] {
            let deps = MockScreenshotDependencies()
            deps.imageToReturn = makeSampleRemoteImage()
            deps.authStatus = status
            let coordinator = ScreenshotSaveCoordinator(dependencies: deps, cooldownSeconds: 0.5, nowProvider: { 100.0 })

            var outcome: ScreenshotSaveOutcome?
            var returnedImage: UIImage?
            coordinator.triggerScreenshot { o, img in
                outcome = o
                returnedImage = img
            }

            #expect(outcome == .savedToPhotos)
            #expect(returnedImage != nil)
            #expect(deps.saveCalls == 1)
            #expect(deps.requestAuthCalls == 0)
        }
    }

    @Test func screenshotCoordinator_notDeterminedRequestsAuthAndHandlesGrantOrDeny() {
        // Granted after prompt
        let grantedDeps = MockScreenshotDependencies()
        grantedDeps.imageToReturn = makeSampleRemoteImage()
        grantedDeps.authStatus = .notDetermined
        grantedDeps.requestedAuthResult = .authorized
        let grantedCoord = ScreenshotSaveCoordinator(dependencies: grantedDeps, nowProvider: { 200.0 })

        var grantedOutcome: ScreenshotSaveOutcome?
        grantedCoord.triggerScreenshot { o, _ in grantedOutcome = o }
        #expect(grantedOutcome == .savedToPhotos)
        #expect(grantedDeps.requestAuthCalls == 1)
        #expect(grantedDeps.saveCalls == 1)

        // Denied after prompt -> share fallback required with valid captured image
        let deniedDeps = MockScreenshotDependencies()
        deniedDeps.imageToReturn = makeSampleRemoteImage()
        deniedDeps.authStatus = .notDetermined
        deniedDeps.requestedAuthResult = .denied
        let deniedCoord = ScreenshotSaveCoordinator(dependencies: deniedDeps, nowProvider: { 200.0 })

        var deniedOutcome: ScreenshotSaveOutcome?
        var fallbackImage: UIImage?
        deniedCoord.triggerScreenshot { o, img in
            deniedOutcome = o
            fallbackImage = img
        }
        #expect(deniedOutcome == .permissionDeniedFallbackRequired)
        #expect(fallbackImage != nil)
        #expect(deniedDeps.requestAuthCalls == 1)
        #expect(deniedDeps.saveCalls == 0)
    }

    @Test func screenshotCoordinator_deniedRestrictedEmptyFrameFailureAndCooldownThrottling() {
        // Denied / restricted skip photo library save
        for status in [ScreenshotPhotoAuthStatus.denied, .restricted] {
            let deps = MockScreenshotDependencies()
            deps.imageToReturn = makeSampleRemoteImage()
            deps.authStatus = status
            let coord = ScreenshotSaveCoordinator(dependencies: deps, nowProvider: { 300.0 })
            var outcome: ScreenshotSaveOutcome?
            coord.triggerScreenshot { o, _ in outcome = o }
            #expect(outcome == .permissionDeniedFallbackRequired)
            #expect(deps.saveCalls == 0)
        }

        // Empty frame
        let emptyDeps = MockScreenshotDependencies()
        emptyDeps.imageToReturn = nil
        let emptyCoord = ScreenshotSaveCoordinator(dependencies: emptyDeps, nowProvider: { 300.0 })
        var emptyOutcome: ScreenshotSaveOutcome?
        emptyCoord.triggerScreenshot { o, _ in emptyOutcome = o }
        #expect(emptyOutcome == .noFrameAvailable)

        // Save error falls back to share sheet
        let errDeps = MockScreenshotDependencies()
        errDeps.imageToReturn = makeSampleRemoteImage()
        errDeps.authStatus = .authorized
        errDeps.saveResult = .failure(NSError(domain: "test", code: 42, userInfo: [NSLocalizedDescriptionKey: "Disk full"]))
        let errCoord = ScreenshotSaveCoordinator(dependencies: errDeps, nowProvider: { 300.0 })
        var errOutcome: ScreenshotSaveOutcome?
        errCoord.triggerScreenshot { o, _ in errOutcome = o }
        #expect(errOutcome == .saveFailedFallbackRequired("Disk full"))

        // Anti-double-tap throttling within cooldown window
        var clock: TimeInterval = 500.0
        let throttleDeps = MockScreenshotDependencies()
        throttleDeps.imageToReturn = makeSampleRemoteImage()
        let throttleCoord = ScreenshotSaveCoordinator(dependencies: throttleDeps, cooldownSeconds: 0.65, nowProvider: { clock })

        var first: ScreenshotSaveOutcome?
        var second: ScreenshotSaveOutcome?
        var third: ScreenshotSaveOutcome?
        throttleCoord.triggerScreenshot { o, _ in first = o }
        clock += 0.2
        throttleCoord.triggerScreenshot { o, _ in second = o }
        clock += 0.6
        throttleCoord.triggerScreenshot { o, _ in third = o }

        #expect(first == .savedToPhotos)
        #expect(second == .throttled)
        #expect(third == .savedToPhotos)
        #expect(throttleDeps.captureCalls == 2)
    }

    // MARK: - 3. Floating Menu Buttons & HardwareKeyPanelView

    @Test @MainActor func menuView_exposesCollapsedHardwareKeyAndScreenshotButtons() {
        let menuView = ScrcpyMenuView(frame: .zero)

        // ADB mode: includes hardware_keys, screenshot, camera, and preserves 3-button nav prefix
        menuView.configure(for: .ADB)
        let adbIDs = menuView.visibleMenuButtons().compactMap(\.accessibilityIdentifier)
        #expect(adbIDs.contains(kButtonTypeHardwareKeys))
        #expect(adbIDs.contains(kButtonTypeScreenshot))
        #expect(adbIDs.contains(kButtonTypeCamera))
        #expect(!adbIDs.contains(kButtonTypeClipboardSync))

        // VNC mode: hides hardware_keys & camera, retains screenshot & clipboard_sync
        menuView.configure(for: .VNC)
        let vncIDs = menuView.visibleMenuButtons().compactMap(\.accessibilityIdentifier)
        #expect(!vncIDs.contains(kButtonTypeHardwareKeys))
        #expect(vncIDs.contains(kButtonTypeScreenshot))
        #expect(!vncIDs.contains(kButtonTypeCamera))
        #expect(vncIDs.contains(kButtonTypeClipboardSync))

        // HardwareKeyPanelView mode toggle & responsive sizing
        let panel = HardwareKeyPanelView(frame: .zero)
        #expect(panel.pressMode == .shortPress)
        panel.updatePressMode(.longPress)
        #expect(panel.pressMode == .longPress)

        let padSize = HardwareKeyPanelView.preferredSize(forWindowBounds: CGRect(x: 0, y: 0, width: 1194, height: 834), isPad: true)
        let phoneSize = HardwareKeyPanelView.preferredSize(forWindowBounds: CGRect(x: 0, y: 0, width: 393, height: 852), isPad: false)
        #expect(padSize.width > phoneSize.width)
        #expect(padSize.height < phoneSize.height)
    }

    // MARK: - 4. iPadOS Layout Columns, QR Sizing & Safe-Area Clamping

    @Test func iPadLayoutMetrics_gridColumnsAndQRCanvasSizing() {
        // Compact always 1 column
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 393, isRegularWidth: false) == 1)
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 800, isRegularWidth: false) == 1)

        // iPad portrait (regular width ~768-834pt) -> 2 columns
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 768, isRegularWidth: true) == 2)
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 834, isRegularWidth: true) == 2)

        // iPad landscape / Pro 11" & 13" (>= 980pt) -> 3 columns
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 1024, isRegularWidth: true) == 3)
        #expect(IPadLayoutMetrics.sessionGridColumnCount(containerWidth: 1194, isRegularWidth: true) == 3)

        // QR canvas never exceeds safe bounds or clips in short landscape sheets
        let shortLandscapeQR = IPadLayoutMetrics.qrCanvasDimension(availableWidth: 640, availableHeight: 500, isRegularWidth: true)
        #expect(shortLandscapeQR >= 180 && shortLandscapeQR <= 280)
        #expect(shortLandscapeQR <= 500 * 0.42 + 1)

        let tallPadQR = IPadLayoutMetrics.qrCanvasDimension(availableWidth: 680, availableHeight: 900, isRegularWidth: true)
        #expect(tallPadQR == 280)
    }

    @Test func iPadLayoutMetrics_safeAreaClampingAndPopupDirectionSelection() {
        let bounds = CGRect(x: 0, y: 0, width: 1194, height: 834)
        let safeInsets = UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)

        // Clamping out-of-bounds top-left & bottom-right rects
        let topLeftClamped = IPadLayoutMetrics.clampedFloatingRect(
            CGRect(x: -40, y: -15, width: 220, height: 180),
            within: bounds,
            safeAreaInsets: safeInsets,
            margin: 10
        )
        #expect(topLeftClamped.minX >= 10)
        #expect(topLeftClamped.minY >= 24)

        let bottomRightClamped = IPadLayoutMetrics.clampedFloatingRect(
            CGRect(x: 1100, y: 780, width: 220, height: 180),
            within: bounds,
            safeAreaInsets: safeInsets,
            margin: 10
        )
        #expect(bottomRightClamped.maxX <= bounds.width - 10)
        #expect(bottomRightClamped.maxY <= bounds.height - 20)

        // Menu near bottom -> expands ABOVE
        let bottomMenu = CGRect(x: 340, y: 730, width: 520, height: 60)
        let bottomAnchor = CGRect(x: 640, y: 730, width: 56, height: 60)
        let abovePlacement = IPadLayoutMetrics.popupPlacement(
            panelSize: CGSize(width: 416, height: 228),
            anchorRect: bottomAnchor,
            menuRect: bottomMenu,
            in: bounds,
            safeAreaInsets: safeInsets
        )
        #expect(abovePlacement.direction == .above)
        #expect(abovePlacement.frame.maxY <= bottomMenu.minY)
        #expect(abovePlacement.frame.minY >= safeInsets.top)

        // Menu near top -> expands BELOW
        let topMenu = CGRect(x: 340, y: 34, width: 520, height: 60)
        let topAnchor = CGRect(x: 640, y: 34, width: 56, height: 60)
        let belowPlacement = IPadLayoutMetrics.popupPlacement(
            panelSize: CGSize(width: 416, height: 228),
            anchorRect: topAnchor,
            menuRect: topMenu,
            in: bounds,
            safeAreaInsets: safeInsets
        )
        #expect(belowPlacement.direction == .below)
        #expect(belowPlacement.frame.minY >= topMenu.maxY)
        #expect(belowPlacement.frame.maxY <= bounds.height - safeInsets.bottom)
    }

    // MARK: - 5. Info.plist & Localization Verification

    @Test func infoPlistAndLocalization_iPadOrientationsPhotosPermissionAndNewKeys() throws {
        let appBundle = Bundle(for: ScrcpySessionModel.self)
        let info = try #require(appBundle.infoDictionary)

        let photoDesc = info["NSPhotoLibraryAddUsageDescription"] as? String
        #expect(photoDesc?.isEmpty == false)

        let rawPlist = NSDictionary(contentsOf: appBundle.bundleURL.appendingPathComponent("Info.plist")) as? [String: Any]
        let ipadOrientations = (info["UISupportedInterfaceOrientations~ipad"] as? [String])
            ?? (rawPlist?["UISupportedInterfaceOrientations~ipad"] as? [String])
            ?? []
        #expect(ipadOrientations.contains("UIInterfaceOrientationPortrait"))
        #expect(ipadOrientations.contains("UIInterfaceOrientationPortraitUpsideDown"))
        #expect(ipadOrientations.contains("UIInterfaceOrientationLandscapeLeft"))
        #expect(ipadOrientations.contains("UIInterfaceOrientationLandscapeRight"))

        let requiresFullScreen = info["UIRequiresFullScreen"] as? Bool
        #expect(requiresFullScreen != true)

        func loadDict(_ lproj: String, _ table: String) throws -> [String: String] {
            let url = try #require(appBundle.url(forResource: table, withExtension: "strings", subdirectory: "\(lproj).lproj"))
            return try #require(NSDictionary(contentsOf: url) as? [String: String])
        }

        let enLoc = try loadDict("en", "Localizable")
        let zhLoc = try loadDict("zh-Hans", "Localizable")
        #expect(Set(enLoc.keys) == Set(zhLoc.keys))
        #expect(zhLoc["Screenshot saved to Photos"] == "截图已保存到相册")
        #expect(zhLoc["Hardware Keys"] == "物理按键")
        #expect(zhLoc["Press"] == "按下")
        #expect(zhLoc["Long Press"] == "长按")
        #expect(zhLoc["Power"] == "电源键")

        let enInfo = try loadDict("en", "InfoPlist")
        let zhInfo = try loadDict("zh-Hans", "InfoPlist")
        #expect(Set(enInfo.keys) == Set(zhInfo.keys))
        #expect(zhInfo["NSPhotoLibraryAddUsageDescription"]?.isEmpty == false)
    }
}
