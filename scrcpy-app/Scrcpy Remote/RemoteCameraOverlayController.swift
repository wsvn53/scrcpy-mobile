//
//  RemoteCameraOverlayController.swift
//  Scrcpy Remote
//
//  Draggable, collapsible PiP camera preview overlay and lifecycle controller
//  bridged to Objective-C (ScrcpyMenuView / SDL_uikitviewcontroller) and Swift
//  (SessionConnectionManager).
//

import UIKit
import AVFoundation
import Combine

@objc public final class RemoteCameraOverlayController: NSObject {
    @objc public static let shared = RemoteCameraOverlayController()

    private let streamer = RemoteCameraStreamer()
    private var overlayView: RemoteCameraPiPView?
    private weak var hostWindow: UIWindow?
    private var customHost: String?
    private var customPort: UInt16?
    private var orientationObserver: NSObjectProtocol?

    @objc public private(set) var isActive: Bool = false {
        didSet {
            if oldValue != isActive {
                NotificationCenter.default.post(
                    name: Notification.Name(kNotificationRemoteCameraStateChanged),
                    object: nil,
                    userInfo: ["active": isActive]
                )
            }
        }
    }

    private override init() {
        super.init()
    }

    // MARK: - Public ObjC / Swift Entry Points

    @objc public func toggleOverlay(in window: UIWindow?) {
        runOnMain {
            if self.isActive {
                self.stopAndDismiss()
            } else {
                self.showOverlay(in: window)
            }
        }
    }

    @objc public func showOverlay(in window: UIWindow?) {
        runOnMain {
            guard let targetWindow = window ?? self.resolveActiveWindow() else {
                print("⚠️ [RemoteCamera] Unable to resolve active UIWindow")
                return
            }

            self.hostWindow = targetWindow

            if self.overlayView == nil {
                let pip = RemoteCameraPiPView(streamer: self.streamer)
                pip.onStopTapped = { [weak self] in
                    self?.stopAndDismiss()
                }
                pip.onEditEndpointTapped = { [weak self] in
                    self?.presentEndpointEditor()
                }
                self.overlayView = pip
            }

            guard let pip = self.overlayView else { return }
            if pip.superview !== targetWindow {
                pip.removeFromSuperview()
                targetWindow.addSubview(pip)
                pip.placeInDefaultCorner(within: targetWindow)
            }
            targetWindow.bringSubviewToFront(pip)
            pip.alpha = 0
            pip.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.4, options: .curveEaseOut) {
                pip.alpha = 1
                pip.transform = .identity
            }

            self.installOrientationObserver()
            self.isActive = true

            let resolvedHost = self.resolveInitialHost()
            let resolvedPort = self.customPort ?? RemoteCameraSettings.defaultPort

            if !resolvedHost.isEmpty {
                self.streamer.start(host: resolvedHost, port: resolvedPort)
            } else {
                self.presentEndpointEditor()
            }
        }
    }

    @objc public func stopAndDismiss() {
        runOnMain {
            let wasActive = self.isActive || self.overlayView != nil
            self.streamer.stop()
            self.removeOrientationObserver()
            self.customHost = nil
            self.customPort = nil

            if let pip = self.overlayView {
                UIView.animate(withDuration: 0.16, animations: {
                    pip.alpha = 0
                    pip.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
                }, completion: { _ in
                    pip.removeFromSuperview()
                })
                self.overlayView = nil
            }

            self.hostWindow = nil
            if wasActive {
                self.isActive = false
            }
        }
    }

    /// Synchronizes settings changed from SwiftUI SettingsView to an active streamer session.
    public func applyLiveSettings(
        transferMode: RemoteCameraTransferMode,
        resolution: RemoteCameraResolution,
        rotation: RemoteCameraRotation
    ) {
        runOnMain {
            guard self.isActive else { return }
            if self.streamer.transferMode != transferMode {
                self.streamer.setTransferMode(transferMode)
            }
            if self.streamer.resolution != resolution {
                self.streamer.setResolution(resolution)
            }
            if self.streamer.rotation != rotation {
                self.streamer.setRotation(rotation)
            }
        }
    }

    // MARK: - Endpoint Resolution & Editor

    private func resolveInitialHost() -> String {
        if let custom = customHost, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom
        }
        if let sessionHost = SessionConnectionManager.shared.defaultRemoteCameraHost(),
           !sessionHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return sessionHost
        }
        return ""
    }

    private func presentEndpointEditor() {
        guard let presenter = topMostViewController() else { return }

        let currentHost = !streamer.targetHost.isEmpty ? streamer.targetHost : resolveInitialHost()
        let currentPort = streamer.targetPort > 0 ? streamer.targetPort : (customPort ?? RemoteCameraSettings.defaultPort)

        let alert = UIAlertController(
            title: "Remote Camera Target",
            message: "Android receiver TCP address (SCAM v1, default port 19527).",
            preferredStyle: .alert
        )

        alert.addTextField { field in
            field.placeholder = "Android IP / Host (e.g. 192.168.1.50)"
            field.text = currentHost
            field.keyboardType = .URL
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.clearButtonMode = .whileEditing
        }

        alert.addTextField { field in
            field.placeholder = "Port (default 19527)"
            field.text = "\(currentPort)"
            field.keyboardType = .numberPad
            field.clearButtonMode = .whileEditing
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        alert.addAction(UIAlertAction(title: "Connect", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let hostText = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let portText = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsedPort = UInt16(portText) ?? RemoteCameraSettings.defaultPort
            guard !hostText.isEmpty, parsedPort > 0 else { return }

            self.customHost = hostText
            self.customPort = parsedPort

            if self.streamer.state.isActive {
                self.streamer.updateEndpoint(host: hostText, port: parsedPort)
            } else {
                self.streamer.start(host: hostText, port: parsedPort)
            }
        })

        presenter.present(alert, animated: true)
    }

    // MARK: - Orientation & Window Helpers

    private func installOrientationObserver() {
        removeOrientationObserver()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, let pip = self.overlayView else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                pip.updatePreviewOrientation()
                pip.clampToSuperviewBounds(animated: true)
            }
        }
    }

    private func removeOrientationObserver() {
        if let observer = orientationObserver {
            NotificationCenter.default.removeObserver(observer)
            orientationObserver = nil
        }
    }

    private func resolveActiveWindow() -> UIWindow? {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene,
               windowScene.activationState == .foregroundActive {
                if let key = windowScene.windows.first(where: { $0.isKeyWindow }) {
                    return key
                }
                if let first = windowScene.windows.first {
                    return first
                }
            }
        }
        return UIApplication.shared.windows.first(where: { $0.isKeyWindow }) ?? UIApplication.shared.windows.first
    }

    private func topMostViewController() -> UIViewController? {
        guard let window = hostWindow ?? resolveActiveWindow(),
              var top = window.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - Draggable & Collapsible PiP Overlay View

private final class RemoteCameraPiPView: UIView {
    private static let expandedSize = CGSize(width: 224, height: 298)
    private static let collapsedSize = CGSize(width: 156, height: 34)
    private static let edgePadding: CGFloat = 12

    var onStopTapped: (() -> Void)?
    var onEditEndpointTapped: (() -> Void)?

    private let streamer: RemoteCameraStreamer
    private var cancellables = Set<AnyCancellable>()
    private var isCollapsed = false

    // Container layers
    private let cardView = UIView()
    private let headerBar = UIView()
    private let statusDot = UIView()
    private let statusLabel = UILabel()
    private let collapseButton = UIButton(type: .system)
    private let stopMiniButton = UIButton(type: .system)

    // Preview section
    private let previewContainer = UIView()
    private let focusIndicatorView = UIView()
    private let errorBannerLabel = UILabel()

    // Controls section
    private let controlsContainer = UIView()
    private let modeButton = UIButton(type: .system)
    private let resolutionButton = UIButton(type: .system)
    private let flipButton = UIButton(type: .system)
    private let mirrorButton = UIButton(type: .system)
    private let torchButton = UIButton(type: .system)
    private let rotateButton = UIButton(type: .system)
    private let endpointButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)

    init(streamer: RemoteCameraStreamer) {
        self.streamer = streamer
        super.init(frame: CGRect(origin: .zero, size: Self.expandedSize))
        setupUI()
        setupGestures()
        bindStreamer()
        updatePreviewOrientation()
        updatePreviewMirroring()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cardView.frame = bounds
        layoutCardContents()
    }

    // MARK: UI Construction

    private func setupUI() {
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowRadius = 10

        cardView.backgroundColor = UIColor(white: 0.10, alpha: 0.90)
        cardView.layer.cornerRadius = 14
        cardView.layer.borderWidth = 0.8
        cardView.layer.borderColor = UIColor(white: 1.0, alpha: 0.18).cgColor
        cardView.clipsToBounds = true
        addSubview(cardView)

        // Header bar (always visible in expanded & collapsed states)
        headerBar.backgroundColor = UIColor(white: 0.15, alpha: 0.85)
        cardView.addSubview(headerBar)

        statusDot.layer.cornerRadius = 4
        statusDot.backgroundColor = .systemOrange
        headerBar.addSubview(statusDot)

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.text = "Connecting…"
        statusLabel.lineBreakMode = .byTruncatingTail
        headerBar.addSubview(statusLabel)

        collapseButton.tintColor = .white
        collapseButton.setImage(UIImage(systemName: "chevron.down.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)), for: .normal)
        collapseButton.addTarget(self, action: #selector(handleToggleCollapse), for: .touchUpInside)
        headerBar.addSubview(collapseButton)

        stopMiniButton.tintColor = .systemRed
        stopMiniButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
        stopMiniButton.addTarget(self, action: #selector(handleStop), for: .touchUpInside)
        stopMiniButton.isHidden = true
        headerBar.addSubview(stopMiniButton)

        // Preview container
        previewContainer.backgroundColor = .black
        previewContainer.clipsToBounds = true
        cardView.addSubview(previewContainer)

        streamer.previewLayer.removeFromSuperlayer()
        streamer.previewLayer.videoGravity = .resizeAspectFill
        previewContainer.layer.addSublayer(streamer.previewLayer)

        focusIndicatorView.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        focusIndicatorView.layer.borderColor = UIColor.systemYellow.cgColor
        focusIndicatorView.layer.borderWidth = 1.5
        focusIndicatorView.layer.cornerRadius = 6
        focusIndicatorView.backgroundColor = .clear
        focusIndicatorView.alpha = 0
        focusIndicatorView.isUserInteractionEnabled = false
        previewContainer.addSubview(focusIndicatorView)

        errorBannerLabel.font = .systemFont(ofSize: 10, weight: .medium)
        errorBannerLabel.textColor = .white
        errorBannerLabel.backgroundColor = UIColor.systemRed.withAlphaComponent(0.82)
        errorBannerLabel.textAlignment = .center
        errorBannerLabel.numberOfLines = 2
        errorBannerLabel.isHidden = true
        previewContainer.addSubview(errorBannerLabel)

        // Controls container
        controlsContainer.backgroundColor = UIColor(white: 0.12, alpha: 0.94)
        cardView.addSubview(controlsContainer)

        configureCompactPillButton(modeButton, title: "I-264 ▾", imageName: nil)
        modeButton.showsMenuAsPrimaryAction = true
        modeButton.accessibilityLabel = "Transfer Mode"
        rebuildModeMenu(selected: streamer.transferMode)
        controlsContainer.addSubview(modeButton)

        configureCompactPillButton(resolutionButton, title: streamer.resolution.shortLabel, imageName: nil)
        resolutionButton.accessibilityLabel = "Resolution"
        resolutionButton.addTarget(self, action: #selector(handleToggleResolution), for: .touchUpInside)
        controlsContainer.addSubview(resolutionButton)

        configureCompactPillButton(flipButton, title: nil, imageName: "arrow.triangle.2.circlepath.camera")
        flipButton.accessibilityLabel = "Switch Camera"
        flipButton.addTarget(self, action: #selector(handleFlipCamera), for: .touchUpInside)
        controlsContainer.addSubview(flipButton)

        configureCompactPillButton(mirrorButton, title: nil, imageName: nil)
        mirrorButton.accessibilityLabel = "Horizontal Mirror"
        mirrorButton.addTarget(self, action: #selector(handleToggleMirror), for: .touchUpInside)
        controlsContainer.addSubview(mirrorButton)

        configureCompactPillButton(torchButton, title: nil, imageName: "flashlight.off.fill")
        torchButton.accessibilityLabel = "Torch"
        torchButton.addTarget(self, action: #selector(handleToggleTorch), for: .touchUpInside)
        controlsContainer.addSubview(torchButton)

        configureCompactPillButton(rotateButton, title: "0°", imageName: nil)
        rotateButton.accessibilityLabel = "Rotation"
        rotateButton.addTarget(self, action: #selector(handleCycleRotation), for: .touchUpInside)
        controlsContainer.addSubview(rotateButton)

        endpointButton.backgroundColor = UIColor(white: 1.0, alpha: 0.10)
        endpointButton.layer.cornerRadius = 7
        endpointButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        endpointButton.titleLabel?.lineBreakMode = .byTruncatingMiddle
        endpointButton.setTitleColor(UIColor(white: 0.92, alpha: 1.0), for: .normal)
        endpointButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        endpointButton.setTitle("Tap to set host", for: .normal)
        endpointButton.addTarget(self, action: #selector(handleEditEndpoint), for: .touchUpInside)
        controlsContainer.addSubview(endpointButton)

        stopButton.backgroundColor = UIColor.systemRed.withAlphaComponent(0.88)
        stopButton.layer.cornerRadius = 7
        stopButton.tintColor = .white
        stopButton.setImage(UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
        stopButton.addTarget(self, action: #selector(handleStop), for: .touchUpInside)
        controlsContainer.addSubview(stopButton)
    }

    private func rebuildModeMenu(selected: RemoteCameraTransferMode) {
        let actions: [UIAction] = RemoteCameraTransferMode.allCases.map { mode in
            UIAction(
                title: mode.displayName,
                subtitle: mode.detailDescription,
                state: (mode == selected) ? .on : .off
            ) { [weak self] _ in
                self?.streamer.setTransferMode(mode)
            }
        }
        modeButton.menu = UIMenu(title: "Encoding Mode", children: actions)
    }

    private func mirrorButtonImage(isMirrored: Bool) -> UIImage? {
        let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let primaryName = isMirrored
            ? "arrow.left.and.right.righttriangle.left.righttriangle.right.fill"
            : "arrow.left.and.right.righttriangle.left.righttriangle.right"
        return UIImage(systemName: primaryName, withConfiguration: cfg)
            ?? UIImage(systemName: "arrow.left.and.right", withConfiguration: cfg)
    }

    private func configureCompactPillButton(_ button: UIButton, title: String?, imageName: String?) {
        button.backgroundColor = UIColor(white: 1.0, alpha: 0.12)
        button.layer.cornerRadius = 7
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        if let title = title {
            button.setTitle(title, for: .normal)
        }
        if let imageName = imageName {
            let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            button.setImage(UIImage(systemName: imageName, withConfiguration: cfg), for: .normal)
        }
    }

    private func layoutCardContents() {
        let w = bounds.width
        let h = bounds.height

        if isCollapsed {
            headerBar.frame = bounds
            statusDot.frame = CGRect(x: 10, y: (h - 8) / 2, width: 8, height: 8)
            stopMiniButton.isHidden = false
            stopMiniButton.frame = CGRect(x: w - 28, y: 3, width: 24, height: h - 6)
            collapseButton.frame = CGRect(x: w - 52, y: 3, width: 24, height: h - 6)
            statusLabel.frame = CGRect(x: 23, y: 0, width: max(20, w - 78), height: h)
            previewContainer.isHidden = true
            controlsContainer.isHidden = true
            return
        }

        let headerH: CGFloat = 28
        let controlsH: CGFloat = 100
        let previewH = max(40, h - headerH - controlsH)

        headerBar.frame = CGRect(x: 0, y: 0, width: w, height: headerH)
        statusDot.frame = CGRect(x: 9, y: (headerH - 8) / 2, width: 8, height: 8)
        stopMiniButton.isHidden = true
        collapseButton.frame = CGRect(x: w - 28, y: 2, width: 24, height: headerH - 4)
        statusLabel.frame = CGRect(x: 22, y: 0, width: w - 54, height: headerH)

        previewContainer.isHidden = false
        previewContainer.frame = CGRect(x: 0, y: headerH, width: w, height: previewH)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        streamer.previewLayer.frame = previewContainer.bounds
        CATransaction.commit()

        errorBannerLabel.frame = CGRect(x: 0, y: previewH - 28, width: w, height: 28)

        controlsContainer.isHidden = false
        controlsContainer.frame = CGRect(x: 0, y: headerH + previewH, width: w, height: controlsH)

        let pad: CGFloat = 6
        let gap: CGFloat = 5
        let rowH: CGFloat = 26
        let innerW = w - pad * 2

        // Row 1: Transfer Mode (menu) | Resolution (720p/1080p)
        let resW: CGFloat = 62
        let modeW = innerW - gap - resW
        modeButton.frame = CGRect(x: pad, y: pad, width: modeW, height: rowH)
        resolutionButton.frame = CGRect(x: pad + modeW + gap, y: pad, width: resW, height: rowH)

        // Row 2: Flip Camera | Horizontal Mirror | Torch | Rotate
        let row2Y = pad + rowH + gap
        let btnW = floor((innerW - gap * 3) / 4)
        var x = pad
        flipButton.frame = CGRect(x: x, y: row2Y, width: btnW, height: rowH)
        x += btnW + gap
        mirrorButton.frame = CGRect(x: x, y: row2Y, width: btnW, height: rowH)
        x += btnW + gap
        torchButton.frame = CGRect(x: x, y: row2Y, width: btnW, height: rowH)
        x += btnW + gap
        rotateButton.frame = CGRect(x: x, y: row2Y, width: w - pad - x, height: rowH)

        // Row 3: Host:Port button + Stop button
        let row3Y = row2Y + rowH + gap
        let stopW: CGFloat = 38
        let endpointW = innerW - gap - stopW
        endpointButton.frame = CGRect(x: pad, y: row3Y, width: endpointW, height: rowH)
        stopButton.frame = CGRect(x: pad + endpointW + gap, y: row3Y, width: stopW, height: rowH)
    }

    // MARK: Gestures

    private func setupGestures() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)

        let tapFocus = UITapGestureRecognizer(target: self, action: #selector(handlePreviewTap(_:)))
        previewContainer.addGestureRecognizer(tapFocus)

        let tapHeader = UITapGestureRecognizer(target: self, action: #selector(handleHeaderTap(_:)))
        headerBar.addGestureRecognizer(tapHeader)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let superview = superview else { return }
        let translation = gesture.translation(in: superview)

        switch gesture.state {
        case .changed:
            center = CGPoint(x: center.x + translation.x, y: center.y + translation.y)
            gesture.setTranslation(.zero, in: superview)
        case .ended, .cancelled:
            clampToSuperviewBounds(animated: true)
        default:
            break
        }
    }

    @objc private func handlePreviewTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: previewContainer)
        let devicePoint = streamer.previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        streamer.focus(at: devicePoint)
        animateFocusIndicator(at: point)
    }

    @objc private func handleHeaderTap(_ gesture: UITapGestureRecognizer) {
        if isCollapsed {
            handleToggleCollapse()
        }
    }

    private func animateFocusIndicator(at point: CGPoint) {
        focusIndicatorView.layer.removeAllAnimations()
        focusIndicatorView.center = point
        focusIndicatorView.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
        focusIndicatorView.alpha = 1.0

        UIView.animate(withDuration: 0.22, animations: {
            self.focusIndicatorView.transform = .identity
        }) { _ in
            UIView.animate(withDuration: 0.3, delay: 0.55, options: .curveEaseOut, animations: {
                self.focusIndicatorView.alpha = 0
            })
        }
    }

    // MARK: Placement & Orientation

    func placeInDefaultCorner(within window: UIWindow) {
        let safe = window.safeAreaInsets
        let size = isCollapsed ? Self.collapsedSize : Self.expandedSize
        let x = window.bounds.width - size.width - max(safe.right, Self.edgePadding)
        let y = max(safe.top, Self.edgePadding) + 8
        frame = CGRect(x: max(Self.edgePadding, x), y: y, width: size.width, height: size.height)
    }

    func clampToSuperviewBounds(animated: Bool) {
        guard let superview = superview else { return }
        let safe = superview.safeAreaInsets
        let minX = max(safe.left, Self.edgePadding)
        let maxX = max(minX, superview.bounds.width - bounds.width - max(safe.right, Self.edgePadding))
        let minY = max(safe.top, Self.edgePadding)
        let maxY = max(minY, superview.bounds.height - bounds.height - max(safe.bottom, Self.edgePadding))

        let clampedX = min(max(frame.origin.x, minX), maxX)
        let clampedY = min(max(frame.origin.y, minY), maxY)
        let targetFrame = CGRect(x: clampedX, y: clampedY, width: bounds.width, height: bounds.height)

        if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) {
                self.frame = targetFrame
            }
        } else {
            frame = targetFrame
        }
    }

    func updatePreviewOrientation() {
        guard let connection = streamer.previewLayer.connection,
              connection.isVideoOrientationSupported else {
            return
        }
        let interfaceOrientation = window?.windowScene?.interfaceOrientation ?? .portrait
        switch interfaceOrientation {
        case .portrait:
            connection.videoOrientation = .portrait
        case .portraitUpsideDown:
            connection.videoOrientation = .portraitUpsideDown
        case .landscapeLeft:
            connection.videoOrientation = .landscapeLeft
        case .landscapeRight:
            connection.videoOrientation = .landscapeRight
        default:
            connection.videoOrientation = .portrait
        }
        updatePreviewMirroring()
    }

    func updatePreviewMirroring() {
        guard let connection = streamer.previewLayer.connection,
              connection.isVideoMirroringSupported else {
            return
        }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = streamer.mirrorHorizontal
    }

    // MARK: Actions

    @objc private func handleToggleCollapse() {
        isCollapsed.toggle()
        let iconName = isCollapsed ? "chevron.up.circle.fill" : "chevron.down.circle.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        collapseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)

        let targetSize = isCollapsed ? Self.collapsedSize : Self.expandedSize
        let currentRight = frame.maxX
        let newOriginX = currentRight - targetSize.width

        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.3, options: .curveEaseInOut, animations: {
            self.frame = CGRect(x: newOriginX, y: self.frame.origin.y, width: targetSize.width, height: targetSize.height)
            self.layoutIfNeeded()
        }, completion: { _ in
            self.clampToSuperviewBounds(animated: true)
        })
    }

    @objc private func handleToggleResolution() {
        streamer.toggleResolution()
    }

    @objc private func handleFlipCamera() {
        streamer.flipCamera()
    }

    @objc private func handleToggleMirror() {
        streamer.toggleMirror()
    }

    @objc private func handleToggleTorch() {
        streamer.toggleTorch()
    }

    @objc private func handleCycleRotation() {
        streamer.cycleRotation()
    }

    @objc private func handleEditEndpoint() {
        onEditEndpointTapped?()
    }

    @objc private func handleStop() {
        onStopTapped?()
    }

    // MARK: Reactive Streamer Bindings

    private func bindStreamer() {
        streamer.$state
            .combineLatest(streamer.$currentFPS, streamer.$currentBitrateKbps)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, fps, kbps in
                self?.renderStatus(state: state, fps: fps, kbps: kbps)
            }
            .store(in: &cancellables)

        streamer.$transferMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self = self else { return }
                self.modeButton.setTitle("\(mode.shortLabel) ▾", for: .normal)
                self.rebuildModeMenu(selected: mode)
                switch mode {
                case .h264AllIntra:
                    self.modeButton.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.32)
                case .h264HighBitrate:
                    self.modeButton.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.38)
                case .rawNV12:
                    self.modeButton.backgroundColor = UIColor.systemPurple.withAlphaComponent(0.42)
                case .jpeg:
                    self.modeButton.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.38)
                }
            }
            .store(in: &cancellables)

        streamer.$resolution
            .receive(on: DispatchQueue.main)
            .sink { [weak self] res in
                guard let self = self else { return }
                self.resolutionButton.setTitle(res.shortLabel, for: .normal)
                self.resolutionButton.backgroundColor = (res == .p1080)
                    ? UIColor.systemTeal.withAlphaComponent(0.36)
                    : UIColor(white: 1.0, alpha: 0.12)
            }
            .store(in: &cancellables)

        streamer.$mirrorHorizontal
            .combineLatest(streamer.$cameraPosition, streamer.$state)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isMirrored, _, _ in
                guard let self = self else { return }
                self.mirrorButton.setImage(self.mirrorButtonImage(isMirrored: isMirrored), for: .normal)
                self.mirrorButton.tintColor = isMirrored ? .systemCyan : .white
                self.mirrorButton.backgroundColor = isMirrored
                    ? UIColor.systemCyan.withAlphaComponent(0.28)
                    : UIColor(white: 1.0, alpha: 0.12)
                self.mirrorButton.layer.borderWidth = isMirrored ? 1.0 : 0.0
                self.mirrorButton.layer.borderColor = isMirrored
                    ? UIColor.systemCyan.withAlphaComponent(0.75).cgColor
                    : nil
                self.updatePreviewMirroring()
                // Re-apply shortly after camera input swap in case AVCaptureSession resets connection flags.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.updatePreviewMirroring()
                }
            }
            .store(in: &cancellables)

        streamer.$isTorchOn
            .combineLatest(streamer.$isTorchAvailable)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isOn, isAvailable in
                guard let self = self else { return }
                let iconName = isOn ? "flashlight.on.fill" : "flashlight.off.fill"
                let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                self.torchButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
                self.torchButton.tintColor = isOn ? .systemYellow : .white
                self.torchButton.backgroundColor = isOn
                    ? UIColor.systemYellow.withAlphaComponent(0.25)
                    : UIColor(white: 1.0, alpha: 0.12)
                self.torchButton.isEnabled = isAvailable
                self.torchButton.alpha = isAvailable ? 1.0 : 0.4
            }
            .store(in: &cancellables)

        streamer.$rotation
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rotation in
                self?.rotateButton.setTitle(rotation.label, for: .normal)
            }
            .store(in: &cancellables)

        streamer.$targetHost
            .combineLatest(streamer.$targetPort)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] host, port in
                if host.isEmpty {
                    self?.endpointButton.setTitle("Set Android IP…", for: .normal)
                } else {
                    self?.endpointButton.setTitle("\(host):\(port)", for: .normal)
                }
            }
            .store(in: &cancellables)

        streamer.$lastError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in
                guard let self = self else { return }
                if let error = error, !error.isEmpty {
                    self.errorBannerLabel.text = error
                    self.errorBannerLabel.isHidden = false
                } else {
                    self.errorBannerLabel.isHidden = true
                }
            }
            .store(in: &cancellables)
    }

    private func renderStatus(state: RemoteCameraStreamState, fps: Double, kbps: Double) {
        switch state {
        case .streaming:
            statusDot.backgroundColor = .systemGreen
            if isCollapsed {
                statusLabel.text = String(format: "CAM %.0ffps", fps)
            } else if kbps >= 1000 {
                statusLabel.text = String(format: "LIVE · %.0ffps · %.1fMb/s", fps, kbps / 1000.0)
            } else {
                statusLabel.text = String(format: "LIVE · %.0ffps · %.0fkb/s", fps, kbps)
            }
        case .connecting:
            statusDot.backgroundColor = .systemOrange
            statusLabel.text = isCollapsed ? "CAM …" : "Connecting…"
        case .disconnected:
            statusDot.backgroundColor = .systemGray
            statusLabel.text = "Stopped"
        case .failed(let msg):
            statusDot.backgroundColor = .systemRed
            statusLabel.text = msg
        }
    }
}
