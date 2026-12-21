//
//  RemoteScreenshotController.swift
//  Scrcpy Remote
//
//  Captures the remote device screen directly from the decoded video/VNC frame
//  (never including iOS floating menus or remote camera PiP overlays), saves to
//  the system Photos library with anti-double-tap throttling, soft visual/haptic
//  feedback, and an iPad-safe share sheet fallback when Photos permission is denied.
//

import Foundation
import Photos
import UIKit

// MARK: - Testable Screenshot Permission & Save State Machine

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

/// Pure, injectable coordinator encapsulating throttling, capture validation,
/// authorization transitions, and fallback decisions for unit testing.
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

// MARK: - Live Production Dependencies

private struct LiveRemoteScreenshotDependencies: ScreenshotCaptureAndSaveDependencies {
    let deviceType: ScrcpyDeviceType

    func captureRemoteImage() -> UIImage? {
        switch deviceType {
        case .ADB:
            return ScrcpyCaptureLatestADBFrameImage()
        case .VNC:
            return VNCRuntimeCaptureLatestFrameImage()
        @unknown default:
            return ScrcpyCaptureLatestADBFrameImage()
        }
    }

    func currentPhotoAuthorizationStatus() -> ScreenshotPhotoAuthStatus {
        ScreenshotPhotoAuthStatus(phStatus: PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    func requestPhotoAddAuthorization(_ completion: @escaping (ScreenshotPhotoAuthStatus) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            completion(ScreenshotPhotoAuthStatus(phStatus: status))
        }
    }

    func saveImageToPhotoLibrary(_ image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { success, error in
            if success {
                completion(.success(()))
            } else {
                let err = error ?? NSError(
                    domain: "com.scrcpy.remote.screenshot",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Unable to save screenshot to Photos.", comment: "Screenshot save error")]
                )
                completion(.failure(err))
            }
        }
    }
}

// MARK: - Runtime Controller (Bridged to Objective-C ScrcpyMenuView)

@objc public final class RemoteScreenshotController: NSObject {
    @objc public static let shared = RemoteScreenshotController()

    private let captureQueue = DispatchQueue(label: "com.scrcpy.remote.screenshot.capture", qos: .userInitiated)
    private var isCapturing: Bool = false
    private var lastCaptureTime: TimeInterval = 0
    private let cooldownInterval: TimeInterval = 0.65

    private override init() {
        super.init()
    }

    /// Captures the current remote frame (ADB or VNC), runs feedback, and saves to Photos
    /// (with share sheet fallback if Photos access is denied).
    @objc public func captureRemoteScreenshot(
        forDeviceType deviceType: ScrcpyDeviceType,
        inWindow window: UIWindow?,
        sourceView: UIView?,
        completion: ((Bool) -> Void)?
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        if isCapturing || (now - lastCaptureTime) < cooldownInterval {
            completion?(false)
            return
        }

        isCapturing = true
        lastCaptureTime = now

        let dependencies = LiveRemoteScreenshotDependencies(deviceType: deviceType)

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            let image = dependencies.captureRemoteImage()

            DispatchQueue.main.async {
                guard let capturedImage = image,
                      capturedImage.size.width > 0,
                      capturedImage.size.height > 0 else {
                    self.isCapturing = false
                    let warningHaptic = UINotificationFeedbackGenerator()
                    warningHaptic.notificationOccurred(.warning)
                    Self.showToast(
                        message: NSLocalizedString("No remote frame available yet", comment: "Screenshot empty frame toast"),
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        in: window
                    )
                    completion?(false)
                    return
                }

                // Soft flash & tactile confirmation AFTER frame capture so local UI never appears in the image
                Self.playSoftCaptureFlash(in: window)
                let impact = UIImpactFeedbackGenerator(style: .medium)
                impact.impactOccurred()

                let saveFlow: (ScreenshotPhotoAuthStatus) -> Void = { authStatus in
                    guard authStatus.canWriteToLibrary else {
                        DispatchQueue.main.async {
                            self.isCapturing = false
                            self.presentPermissionDeniedAlertWithShareFallback(
                                image: capturedImage,
                                in: window,
                                sourceView: sourceView
                            )
                            completion?(false)
                        }
                        return
                    }

                    dependencies.saveImageToPhotoLibrary(capturedImage) { result in
                        DispatchQueue.main.async {
                            self.isCapturing = false
                            switch result {
                            case .success:
                                let successHaptic = UINotificationFeedbackGenerator()
                                successHaptic.notificationOccurred(.success)
                                Self.showToast(
                                    message: NSLocalizedString("Screenshot saved to Photos", comment: "Screenshot saved toast"),
                                    systemImage: "checkmark.circle.fill",
                                    tint: .systemGreen,
                                    in: window
                                )
                                completion?(true)

                            case .failure(let error):
                                let errHaptic = UINotificationFeedbackGenerator()
                                errHaptic.notificationOccurred(.error)
                                self.presentSaveFailedAlertWithShareFallback(
                                    image: capturedImage,
                                    errorMessage: error.localizedDescription,
                                    in: window,
                                    sourceView: sourceView
                                )
                                completion?(false)
                            }
                        }
                    }
                }

                let currentStatus = dependencies.currentPhotoAuthorizationStatus()
                if currentStatus == .notDetermined {
                    dependencies.requestPhotoAddAuthorization(saveFlow)
                } else {
                    saveFlow(currentStatus)
                }
            }
        }
    }

    // MARK: - Visual Feedback & Share Fallback (iPad Popover Safe)

    private static func playSoftCaptureFlash(in window: UIWindow?) {
        guard let targetWindow = window ?? resolveActiveWindow() else { return }
        let flashView = UIView(frame: targetWindow.bounds)
        flashView.backgroundColor = .white
        flashView.alpha = 0
        flashView.isUserInteractionEnabled = false
        flashView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        targetWindow.addSubview(flashView)

        UIView.animate(withDuration: 0.08, animations: {
            flashView.alpha = 0.42
        }) { _ in
            UIView.animate(withDuration: 0.24, delay: 0.02, options: .curveEaseOut, animations: {
                flashView.alpha = 0
            }) { _ in
                flashView.removeFromSuperview()
            }
        }
    }

    @objc public static func showToast(
        message: String,
        systemImage: String,
        tint: UIColor,
        in window: UIWindow?
    ) {
        guard let targetWindow = window ?? resolveActiveWindow() else { return }

        // Remove any previous active toast tag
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

        let maxToastWidth = min(360, targetWindow.bounds.width - 40)
        let fittingSize = container.systemLayoutSizeFitting(
            CGSize(width: maxToastWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .fittingSizeLevel,
            verticalFittingPriority: .fittingSizeLevel
        )
        let toastWidth = min(maxToastWidth, max(150, fittingSize.width))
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                UIView.animate(withDuration: 0.2, animations: {
                    container.alpha = 0
                    container.transform = CGAffineTransform(translationX: 0, y: -8).scaledBy(x: 0.96, y: 0.96)
                }) { _ in
                    container.removeFromSuperview()
                }
            }
        }
    }

    private func presentPermissionDeniedAlertWithShareFallback(
        image: UIImage,
        in window: UIWindow?,
        sourceView: UIView?
    ) {
        guard let presenter = Self.topMostViewController(in: window) else { return }
        let alert = UIAlertController(
            title: NSLocalizedString("Photo Library Access Denied", comment: "Screenshot permission denied title"),
            message: NSLocalizedString("Allow Photos access in Settings to save screenshots directly, or share the captured image now.", comment: "Screenshot permission denied message"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Share / Save Image", comment: "Fallback share screenshot button"),
            style: .default
        ) { _ in
            Self.presentShareSheet(for: image, from: presenter, in: window, sourceView: sourceView)
        })
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Open Settings", comment: "Open settings button"),
            style: .default
        ) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Cancel", comment: "Cancel button"),
            style: .cancel
        ))
        presenter.present(alert, animated: true)
    }

    private func presentSaveFailedAlertWithShareFallback(
        image: UIImage,
        errorMessage: String,
        in window: UIWindow?,
        sourceView: UIView?
    ) {
        guard let presenter = Self.topMostViewController(in: window) else { return }
        let alert = UIAlertController(
            title: NSLocalizedString("Failed to Save Screenshot", comment: "Screenshot save failed title"),
            message: errorMessage,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Share / Save Image", comment: "Fallback share screenshot button"),
            style: .default
        ) { _ in
            Self.presentShareSheet(for: image, from: presenter, in: window, sourceView: sourceView)
        })
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Cancel", comment: "Cancel button"),
            style: .cancel
        ))
        presenter.present(alert, animated: true)
    }

    private static func presentShareSheet(
        for image: UIImage,
        from presenter: UIViewController,
        in window: UIWindow?,
        sourceView: UIView?
    ) {
        let activityVC = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        // Mandatory on iPadOS to prevent NSGenericException popover crash
        if let popover = activityVC.popoverPresentationController {
            if let anchor = sourceView, anchor.window != nil {
                popover.sourceView = anchor
                popover.sourceRect = anchor.bounds
                popover.permittedArrowDirections = .any
            } else {
                let fallbackView = presenter.view ?? window
                popover.sourceView = fallbackView
                let bounds = fallbackView?.bounds ?? CGRect(x: 0, y: 0, width: 320, height: 320)
                popover.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        presenter.present(activityVC, animated: true)
    }

    private static func resolveActiveWindow() -> UIWindow? {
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

    private static func topMostViewController(in window: UIWindow?) -> UIViewController? {
        guard let targetWindow = window ?? resolveActiveWindow(),
              var top = targetWindow.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
