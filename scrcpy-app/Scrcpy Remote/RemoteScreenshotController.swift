//
//  RemoteScreenshotController.swift
//  Scrcpy Remote
//
//  Triggers device-side screenshots directly on the controlled Android device and
//  saves them to the Android device's own Photos / Gallery (/sdcard/Pictures/Screenshots/),
//  never writing to the controlling iOS/iPadOS Photos library or prompting for iOS Photos access:
//  - Main display mirroring: injects Android native KEYCODE_SYSRQ (120) via scrcpy's
//    SC_CONTROL_MSG_TYPE_INJECT_KEYCODE (ACTION_DOWN -> 45ms -> ACTION_UP), triggering
//    Android's stock screenshot capture & gallery indexing.
//  - Virtual display (--new-display): resolves the active scrcpy virtual display ID via
//    dumpsys and captures directly on-device via `screencap -d <displayId> -p <path>`
//    + MediaStore scan; if an Android 14-and-earlier ROM rejects `screencap -d` on virtual
//    displays, falls back to pushing the live overlay-free virtual display PNG straight to
//    Android's `/sdcard/Pictures/Screenshots/` and triggering Android MediaStore indexing.
//  - VNC sessions: shows a clear notice that device-side screenshots require an ADB device.
//

import Foundation
import Photos
import UIKit

// MARK: - Android Device-Side Screenshot Coordinator (Requirement 1 — Pure & Testable)

public enum DeviceScreenshotTargetMode: Equatable {
    case mainDisplay
    case virtualDisplay(explicitDisplayId: String?)
    case unsupportedVNC
}

public enum DeviceScreenshotOutcome: Equatable {
    case throttled
    case unsupportedVNC
    case triggeredSysRqKeycode
    case savedOnDeviceViaScreencap(remotePath: String, displayId: String?)
    case savedOnDeviceViaFramePush(remotePath: String)
    case failed(String)
}

public protocol AndroidDeviceScreenshotDependencies {
    var isKeyInjectionReady: Bool { get }
    func injectSysRqKey(isDown: Bool) -> Bool
    func resolveVirtualDisplayId() -> String?
    func runDeviceScreencap(displayId: String?, remotePath: String) -> Bool
    func pushCurrentFramePNGToAndroid(remotePath: String) -> Bool
    func triggerAndroidMediaScan(remotePath: String)
}

public enum AndroidScreenshotCommandBuilder {
    public static let androidScreenshotsDir = "/sdcard/Pictures/Screenshots"

    public static func makeRemoteScreenshotPath(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return "\(androidScreenshotsDir)/Scrcpy_\(formatter.string(from: date)).png"
    }

    /// Parses the scrcpy virtual display ID from `dumpsys SurfaceFlinger --displays` or `--display-id`
    /// (preferred on Android 12+ for `screencap -d`) or `dumpsys display` output.
    public static func parseScrcpyVirtualDisplayId(surfaceFlingerOutput: String, dumpsysDisplayOutput: String) -> String? {
        // Pattern 1: SurfaceFlinger `--display-id` or `--displays` line mentioning virtual/scrcpy
        // e.g. "Display 11529215050235899651 (virtual, ...): ... scrcpy"
        let sfLines = surfaceFlingerOutput.components(separatedBy: .newlines)
        var currentSFDisplayId: String? = nil
        for rawLine in sfLines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = line.range(of: #"Display\s+(\d+)"#, options: .regularExpression) {
                let match = String(line[range])
                let digits = match.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
                if !digits.isEmpty {
                    currentSFDisplayId = digits
                }
            }
            let lower = line.lowercased()
            if (lower.contains("scrcpy") || lower.contains("virtual")) && currentSFDisplayId != nil {
                if let id = currentSFDisplayId, id != "0" {
                    return id
                }
            }
        }

        // Pattern 2: `dumpsys display` logical displayId for `"scrcpy"` virtual display
        // e.g. DisplayDeviceInfo{"scrcpy": uniqueId="virtual:...", ...} or mDisplayId=2 ... "scrcpy"
        let displayLines = dumpsysDisplayOutput.components(separatedBy: .newlines)
        for idx in 0..<displayLines.count {
            let line = displayLines[idx]
            if line.localizedCaseInsensitiveContains("\"scrcpy\"") || line.localizedCaseInsensitiveContains("virtual:com.genymobile.scrcpy") {
                let windowStart = max(0, idx - 6)
                let windowEnd = min(displayLines.count - 1, idx + 6)
                for scanIdx in windowStart...windowEnd {
                    let scanLine = displayLines[scanIdx]
                    if let id = extractDisplayId(from: scanLine), id != "0" {
                        return id
                    }
                }
            }
        }
        return nil
    }

    private static func extractDisplayId(from line: String) -> String? {
        let patterns = [
            #"displayId\s*=?\s*(\d+)"#,
            #"mDisplayId\s*=\s*(\d+)"#,
            #"Display\s+(\d+)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let nsLine = line as NSString
                if let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)),
                   match.numberOfRanges >= 2 {
                    return nsLine.substring(with: match.range(at: 1))
                }
            }
        }
        return nil
    }

    public static func screencapShellCommand(displayId: String?, remotePath: String) -> String {
        let quotedPath = shellSingleQuoted(remotePath)
        let dirQuoted = shellSingleQuoted(androidScreenshotsDir)
        if let displayId = displayId?.trimmingCharacters(in: .whitespacesAndNewlines), !displayId.isEmpty {
            let safeId = displayId.filter { $0.isNumber }
            if !safeId.isEmpty {
                return "mkdir -p \(dirQuoted) && screencap -d \(safeId) -p \(quotedPath) && test -s \(quotedPath)"
            }
        }
        return "mkdir -p \(dirQuoted) && screencap -p \(quotedPath) && test -s \(quotedPath)"
    }

    public static func mediaScanShellCommand(remotePath: String) -> String {
        let quotedPath = shellSingleQuoted(remotePath)
        let uriQuoted = shellSingleQuoted("file://\(remotePath)")
        // Combine Android 10+ MediaStore content call with legacy MEDIA_SCANNER_SCAN_FILE broadcast
        return "content call --uri content://media --method scan_file --arg \(quotedPath) >/dev/null 2>&1 || true; am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(uriQuoted) >/dev/null 2>&1 || true"
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

/// Pure, injectable coordinator deciding how to trigger an Android device-side screenshot
/// without ever writing to the controlling iOS/iPadOS Photos library.
public final class AndroidDeviceScreenshotCoordinator {
    public static let androidKeycodeSysRq: Int32 = 120

    private let dependencies: AndroidDeviceScreenshotDependencies
    private let cooldownSeconds: TimeInterval
    private let keyUpDelaySeconds: TimeInterval
    private let nowProvider: () -> TimeInterval
    private let remotePathProvider: () -> String
    private let dispatchQueue: DispatchQueue

    private var isInFlight: Bool = false
    private var lastCompletedTimestamp: TimeInterval = -.infinity

    public init(
        dependencies: AndroidDeviceScreenshotDependencies,
        cooldownSeconds: TimeInterval = 0.65,
        keyUpDelaySeconds: TimeInterval = 0.045,
        nowProvider: @escaping () -> TimeInterval = { CFAbsoluteTimeGetCurrent() },
        remotePathProvider: @escaping () -> String = { AndroidScreenshotCommandBuilder.makeRemoteScreenshotPath() },
        dispatchQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated)
    ) {
        self.dependencies = dependencies
        self.cooldownSeconds = cooldownSeconds
        self.keyUpDelaySeconds = keyUpDelaySeconds
        self.nowProvider = nowProvider
        self.remotePathProvider = remotePathProvider
        self.dispatchQueue = dispatchQueue
    }

    public func triggerScreenshot(
        mode: DeviceScreenshotTargetMode,
        completion: @escaping (DeviceScreenshotOutcome) -> Void
    ) {
        if case .unsupportedVNC = mode {
            completion(.unsupportedVNC)
            return
        }

        let now = nowProvider()
        if isInFlight || (now - lastCompletedTimestamp) < cooldownSeconds {
            completion(.throttled)
            return
        }
        isInFlight = true

        let finish: (DeviceScreenshotOutcome) -> Void = { [weak self] outcome in
            guard let self = self else { return }
            self.isInFlight = false
            self.lastCompletedTimestamp = self.nowProvider()
            completion(outcome)
        }

        switch mode {
        case .unsupportedVNC:
            finish(.unsupportedVNC)

        case .mainDisplay:
            // Primary path: inject Android native KEYCODE_SYSRQ (120) so the Android system
            // captures and saves the screenshot directly into the Android device's own Gallery.
            if dependencies.isKeyInjectionReady && dependencies.injectSysRqKey(isDown: true) {
                dispatchQueue.asyncAfter(deadline: .now() + keyUpDelaySeconds) { [weak self] in
                    _ = self?.dependencies.injectSysRqKey(isDown: false)
                    finish(.triggeredSysRqKeycode)
                }
                return
            }

            // Fallback when control channel is unavailable: device-side `screencap -p` into Android Gallery
            let remotePath = remotePathProvider()
            dispatchQueue.async { [weak self] in
                guard let self = self else { return }
                if self.dependencies.runDeviceScreencap(displayId: nil, remotePath: remotePath) {
                    self.dependencies.triggerAndroidMediaScan(remotePath: remotePath)
                    finish(.savedOnDeviceViaScreencap(remotePath: remotePath, displayId: nil))
                } else {
                    finish(.failed(NSLocalizedString("Unable to capture screenshot on Android device.", comment: "Device screenshot failure")))
                }
            }

        case .virtualDisplay(let explicitDisplayId):
            // Virtual display path: KEYCODE_SYSRQ on Android captures display 0 or is ignored on virtual displays,
            // so capture the virtual display directly on Android into Android's Gallery.
            let remotePath = remotePathProvider()
            dispatchQueue.async { [weak self] in
                guard let self = self else { return }
                let resolvedId: String?
                if let explicit = explicitDisplayId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !explicit.isEmpty, explicit != "0" {
                    resolvedId = explicit
                } else {
                    resolvedId = self.dependencies.resolveVirtualDisplayId()
                }

                if let vdId = resolvedId,
                   self.dependencies.runDeviceScreencap(displayId: vdId, remotePath: remotePath) {
                    self.dependencies.triggerAndroidMediaScan(remotePath: remotePath)
                    finish(.savedOnDeviceViaScreencap(remotePath: remotePath, displayId: vdId))
                    return
                }

                // Fallback for Android 14-and-earlier ROMs where `screencap -d` fails on VirtualDisplay:
                // push the clean live virtual-display PNG frame straight into Android's Screenshots folder
                // and index it into Android's Gallery (never saved to iOS Photos).
                if self.dependencies.pushCurrentFramePNGToAndroid(remotePath: remotePath) {
                    self.dependencies.triggerAndroidMediaScan(remotePath: remotePath)
                    finish(.savedOnDeviceViaFramePush(remotePath: remotePath))
                    return
                }

                finish(.failed(NSLocalizedString("Unable to save virtual display screenshot to Android Photos.", comment: "Virtual display screenshot error")))
            }
        }
    }
}

// MARK: - Live Android Device Screenshot Dependencies

private struct LiveAndroidDeviceScreenshotDependencies: AndroidDeviceScreenshotDependencies {
    let deviceSerial: String

    var isKeyInjectionReady: Bool {
        ScrcpyCoreIsHardwareKeyInjectionReady()
    }

    func injectSysRqKey(isDown: Bool) -> Bool {
        ScrcpyCoreInjectAndroidKeycode(AndroidDeviceScreenshotCoordinator.androidKeycodeSysRq, isDown, 0)
    }

    func resolveVirtualDisplayId() -> String? {
        guard !deviceSerial.isEmpty else { return nil }
        let adb = ADBClient.shared()

        var rcSF: Int32 = -1
        let sfOutput = adb.executeADBCommand(
            ["-s", deviceSerial, "shell", "dumpsys", "SurfaceFlinger", "--display-id"],
            returnCode: &rcSF
        )
        if let id = AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: sfOutput,
            dumpsysDisplayOutput: ""
        ) {
            return id
        }

        var rcDisp: Int32 = -1
        let displayOutput = adb.executeADBCommand(
            ["-s", deviceSerial, "shell", "dumpsys", "display"],
            returnCode: &rcDisp
        )
        return AndroidScreenshotCommandBuilder.parseScrcpyVirtualDisplayId(
            surfaceFlingerOutput: sfOutput,
            dumpsysDisplayOutput: displayOutput
        )
    }

    func runDeviceScreencap(displayId: String?, remotePath: String) -> Bool {
        guard !deviceSerial.isEmpty else { return false }
        let cmd = AndroidScreenshotCommandBuilder.screencapShellCommand(displayId: displayId, remotePath: remotePath)
        var rc: Int32 = -1
        _ = ADBClient.shared().executeADBCommand(["-s", deviceSerial, "shell", cmd], returnCode: &rc)
        return rc == 0
    }

    func pushCurrentFramePNGToAndroid(remotePath: String) -> Bool {
        guard !deviceSerial.isEmpty,
              let image = ScrcpyCaptureLatestADBFrameImage(),
              let pngData = image.pngData() else {
            return false
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scrcpy_vd_shot_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try pngData.write(to: tempURL, options: .atomic)
        } catch {
            return false
        }

        let adb = ADBClient.shared()
        var mkdirRC: Int32 = -1
        _ = adb.executeADBCommand(
            ["-s", deviceSerial, "shell", "mkdir", "-p", AndroidScreenshotCommandBuilder.androidScreenshotsDir],
            returnCode: &mkdirRC
        )
        var pushRC: Int32 = -1
        _ = adb.executeADBCommand(
            ["-s", deviceSerial, "push", tempURL.path, remotePath],
            returnCode: &pushRC
        )
        return pushRC == 0
    }

    func triggerAndroidMediaScan(remotePath: String) {
        guard !deviceSerial.isEmpty else { return }
        let cmd = AndroidScreenshotCommandBuilder.mediaScanShellCommand(remotePath: remotePath)
        var rc: Int32 = -1
        _ = ADBClient.shared().executeADBCommand(["-s", deviceSerial, "shell", cmd], returnCode: &rc)
    }
}

// MARK: - Legacy Local Photo Library Coordinator (Retained for API/Test Compatibility, Not Used by Default Button)

public enum ScreenshotPhotoAuthStatus: Equatable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    init(phStatus: PHAuthorizationStatus) {
        switch phStatus {
        case .notDetermined: self = .notDetermined
        case .authorized: self = .authorized
        case .limited: self = .limited
        case .denied: self = .denied
        case .restricted: self = .restricted
        @unknown default: self = .denied
        }
    }

    public var canWriteToLibrary: Bool {
        self == .authorized || self == .limited
    }
}

public enum ScreenshotSaveOutcome: Equatable {
    case throttled
    case noFrameAvailable
    case savedToPhotos
    case permissionDeniedFallbackRequired
    case saveFailedFallbackRequired(String)
}

public protocol ScreenshotCaptureAndSaveDependencies {
    func captureRemoteImage() -> UIImage?
    func currentPhotoAuthorizationStatus() -> ScreenshotPhotoAuthStatus
    func requestPhotoAddAuthorization(_ completion: @escaping (ScreenshotPhotoAuthStatus) -> Void)
    func saveImageToPhotoLibrary(_ image: UIImage, completion: @escaping (Result<Void, Error>) -> Void)
}

public final class ScreenshotSaveCoordinator {
    private let dependencies: ScreenshotCaptureAndSaveDependencies
    private let cooldownSeconds: TimeInterval
    private let nowProvider: () -> TimeInterval

    private var isInFlight: Bool = false
    private var lastCompletedTimestamp: TimeInterval = -.infinity

    public init(
        dependencies: ScreenshotCaptureAndSaveDependencies,
        cooldownSeconds: TimeInterval = 0.65,
        nowProvider: @escaping () -> TimeInterval = { CFAbsoluteTimeGetCurrent() }
    ) {
        self.dependencies = dependencies
        self.cooldownSeconds = cooldownSeconds
        self.nowProvider = nowProvider
    }

    public func triggerScreenshot(
        completion: @escaping (ScreenshotSaveOutcome, UIImage?) -> Void
    ) {
        let now = nowProvider()
        if isInFlight || (now - lastCompletedTimestamp) < cooldownSeconds {
            completion(.throttled, nil)
            return
        }

        isInFlight = true
        guard let image = dependencies.captureRemoteImage(),
              image.size.width > 0,
              image.size.height > 0 else {
            isInFlight = false
            completion(.noFrameAvailable, nil)
            return
        }

        let finish: (ScreenshotSaveOutcome) -> Void = { [weak self] outcome in
            guard let self = self else { return }
            self.isInFlight = false
            self.lastCompletedTimestamp = self.nowProvider()
            completion(outcome, image)
        }

        let handleAuth: (ScreenshotPhotoAuthStatus) -> Void = { [weak self] status in
            guard let self = self else { return }
            guard status.canWriteToLibrary else {
                finish(.permissionDeniedFallbackRequired)
                return
            }

            self.dependencies.saveImageToPhotoLibrary(image) { result in
                switch result {
                case .success:
                    finish(.savedToPhotos)
                case .failure(let error):
                    finish(.saveFailedFallbackRequired(error.localizedDescription))
                }
            }
        }

        let currentStatus = dependencies.currentPhotoAuthorizationStatus()
        if currentStatus == .notDetermined {
            dependencies.requestPhotoAddAuthorization(handleAuth)
        } else {
            handleAuth(currentStatus)
        }
    }
}

// MARK: - Runtime Controller (Bridged to Objective-C ScrcpyMenuView)

@objc public final class RemoteScreenshotController: NSObject {
    @objc public static let shared = RemoteScreenshotController()

    private let workQueue = DispatchQueue(label: "com.scrcpy.remote.device.screenshot", qos: .userInitiated)
    private var lastTriggerTime: TimeInterval = 0
    private var isInFlight: Bool = false
    private let cooldownInterval: TimeInterval = 0.65

    private override init() {
        super.init()
    }

    /// Triggers a device-side screenshot on the controlled Android device (saved directly to
    /// the Android device's own Photos/Gallery, never writing to iOS Photos or requesting
    /// iOS Photo Library permissions).
    @objc public func captureRemoteScreenshot(
        forDeviceType deviceType: ScrcpyDeviceType,
        inWindow window: UIWindow?,
        sourceView: UIView?,
        completion: ((Bool) -> Void)?
    ) {
        if deviceType != .ADB {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            Self.showToast(
                message: NSLocalizedString("Device screenshot is only supported for ADB devices", comment: "VNC device screenshot unsupported toast"),
                systemImage: "info.circle.fill",
                tint: .systemOrange,
                in: window
            )
            completion?(false)
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if isInFlight || (now - lastTriggerTime) < cooldownInterval {
            completion?(false)
            return
        }
        isInFlight = true
        lastTriggerTime = now

        let manager = SessionConnectionManager.shared
        let host = manager.actualHost ?? manager.currentSession?.hostReal ?? ""
        let port = manager.actualPort ?? manager.currentSession?.port ?? ""
        let serial = (!host.isEmpty && !port.isEmpty) ? "\(host):\(port)" : ""

        let sessionOptions = manager.currentSession?.adbOptions
        let isVirtualDisplay = VirtualDisplayWindowAdapter.shared.isVirtualDisplaySession
            || (sessionOptions?.startNewDisplay ?? false)
        let explicitDisplayId = sessionOptions?.displayId.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetMode: DeviceScreenshotTargetMode
        if isVirtualDisplay {
            targetMode = .virtualDisplay(explicitDisplayId: nil)
        } else if let explicit = explicitDisplayId, !explicit.isEmpty, explicit != "0" {
            targetMode = .virtualDisplay(explicitDisplayId: explicit)
        } else {
            targetMode = .mainDisplay
        }

        let deps = LiveAndroidDeviceScreenshotDependencies(deviceSerial: serial)
        let coordinator = AndroidDeviceScreenshotCoordinator(
            dependencies: deps,
            cooldownSeconds: 0,
            dispatchQueue: workQueue
        )

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        coordinator.triggerScreenshot(mode: targetMode) { [weak self] outcome in
            DispatchQueue.main.async {
                self?.isInFlight = false
                switch outcome {
                case .triggeredSysRqKeycode:
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Self.showToast(
                        message: NSLocalizedString("Device screenshot triggered (saved to Android Photos)", comment: "Device screenshot triggered toast"),
                        systemImage: "checkmark.circle.fill",
                        tint: .systemGreen,
                        in: window
                    )
                    completion?(true)

                case .savedOnDeviceViaScreencap, .savedOnDeviceViaFramePush:
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Self.showToast(
                        message: NSLocalizedString("Device screenshot saved to Android Photos", comment: "Virtual display device screenshot saved toast"),
                        systemImage: "checkmark.circle.fill",
                        tint: .systemGreen,
                        in: window
                    )
                    completion?(true)

                case .unsupportedVNC:
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    Self.showToast(
                        message: NSLocalizedString("Device screenshot is only supported for ADB devices", comment: "VNC device screenshot unsupported toast"),
                        systemImage: "info.circle.fill",
                        tint: .systemOrange,
                        in: window
                    )
                    completion?(false)

                case .throttled:
                    completion?(false)

                case .failed(let reason):
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    Self.showToast(
                        message: reason,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        in: window
                    )
                    completion?(false)
                }
            }
        }
    }

    // MARK: - Visual Toast Feedback

    @objc public static func showToast(
        message: String,
        systemImage: String,
        tint: UIColor,
        in window: UIWindow?
    ) {
        guard let targetWindow = window ?? resolveActiveWindow() else { return }

        let toastTag = 984_211
        targetWindow.viewWithTag(toastTag)?.removeFromSuperview()

        let container = UIView()
        container.tag = toastTag
        container.isUserInteractionEnabled = false
        container.layer.cornerRadius = 22
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true

        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.tintColor = UIColor(white: 0.08, alpha: 0.52)
            effect = glass
        } else {
            effect = UIBlurEffect(style: .systemThickMaterialDark)
        }
        let effectView = UIVisualEffectView(effect: effect)
        effectView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(effectView)

        let iconView = UIImageView()
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        iconView.image = UIImage(systemName: systemImage, withConfiguration: iconConfig)
        iconView.tintColor = tint
        iconView.contentMode = .scaleAspectFit

        let label = UILabel()
        label.text = message
        label.textColor = .white
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [iconView, label])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -11)
        ])

        let maxToastWidth = min(380, targetWindow.bounds.width - 40)
        let fittingSize = container.systemLayoutSizeFitting(
            CGSize(width: maxToastWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .fittingSizeLevel,
            verticalFittingPriority: .fittingSizeLevel
        )
        let toastWidth = min(maxToastWidth, max(160, fittingSize.width))
        let toastHeight = max(44, fittingSize.height)

        let safeTop = max(targetWindow.safeAreaInsets.top, 16) + 12
        let toastFrame = CGRect(
            x: (targetWindow.bounds.width - toastWidth) / 2.0,
            y: safeTop,
            width: toastWidth,
            height: toastHeight
        )
        container.frame = toastFrame
        effectView.frame = container.bounds
        container.alpha = 0
        container.transform = CGAffineTransform(translationX: 0, y: -12).scaledBy(x: 0.94, y: 0.94)

        targetWindow.addSubview(container)

        UIView.animate(
            withDuration: 0.24,
            delay: 0,
            usingSpringWithDamping: 0.82,
            initialSpringVelocity: 0.4,
            options: .curveEaseOut
        ) {
            container.alpha = 1
            container.transform = .identity
        } completion: { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                UIView.animate(withDuration: 0.2, animations: {
                    container.alpha = 0
                    container.transform = CGAffineTransform(translationX: 0, y: -8).scaledBy(x: 0.96, y: 0.96)
                }) { _ in
                    container.removeFromSuperview()
                }
            }
        }
    }

    private static func resolveActiveWindow() -> UIWindow? {
        if let sdl = ScrcpyResolveSDLUIWindow(), !sdl.isHidden {
            return sdl
        }
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene,
               windowScene.activationState == .foregroundActive {
                if let key = windowScene.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                    return key
                }
                if let visible = windowScene.windows.first(where: { !$0.isHidden }) {
                    return visible
                }
            }
        }
        return UIApplication.shared.windows.first(where: { !$0.isHidden })
    }
}
