//
//  RemoteCameraOverlayController.swift
//  Scrcpy Remote
//
//  Draggable, collapsible PiP camera preview overlay, SCMC auto-follow
//  orchestrator, background local-notification fallback, and lifecycle controller
//  bridged to Objective-C (ScrcpyMenuView / SDL_uikitviewcontroller) and Swift
//  (SessionConnectionManager / SettingsView).
//

import UIKit
import AVFoundation
import Combine
import UserNotifications

private extension RemoteCameraLens {
    var avPosition: AVCaptureDevice.Position {
        switch self {
        case .back: return .back
        case .front: return .front
        }
    }

    init(avPosition: AVCaptureDevice.Position) {
        switch avPosition {
        case .front: self = .front
        default: self = .back
        }
    }
}

@objc public final class RemoteCameraOverlayController: NSObject {
    @objc public static let shared = RemoteCameraOverlayController()

    private static let autoFollowNotificationIdentifier = "com.scrcpy.remote.camera.auto_follow"
    private static let autoFollowActionValue = "start_remote_camera"

    private let streamer = RemoteCameraStreamer()
    private let controlClient = RemoteCameraControlClient()
    private var autoFollowStateMachine = RemoteCameraAutoFollowStateMachine()

    private var overlayView: RemoteCameraPiPView?
    private weak var hostWindow: UIWindow?
    private var customHost: String?
    private var customPort: UInt16?
    private var activeSessionHost: String?
    private var isScrcpySessionConnected: Bool = false

    private var orientationObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var becameActiveObserver: NSObjectProtocol?
    private var lifecycleConfigured = false
    private var pendingNotificationTapLens: RemoteCameraLens?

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
        setupControlClientCallbacks()
    }

    // MARK: - Lifecycle & Notification Wiring

    /// Registers `UNUserNotificationCenterDelegate` and foreground observers. Idempotent.
    public func configureLifecycleAndNotifications() {
        runOnMain {
            guard !self.lifecycleConfigured else { return }
            self.lifecycleConfigured = true

            UNUserNotificationCenter.current().delegate = self

            self.foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncControlChannelConnection()
            }

            self.becameActiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                let requested = self.pendingNotificationTapLens
                self.pendingNotificationTapLens = nil
                self.handleForegroundResume(requestedLens: requested)
            }
        }
    }

    /// Gently requests local notification authorization only if status is `.notDetermined`.
    public func requestNotificationPermissionIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error = error {
                    print("⚠️ [RemoteCamera] Notification permission error: \(error.localizedDescription)")
                } else {
                    print("🔔 [RemoteCamera] Local notification permission granted: \(granted)")
                }
            }
        }
    }

    // MARK: - Scrcpy Session Hooks

    /// Called by `SessionConnectionManager` when an Android Scrcpy session becomes active.
    public func handleScrcpySessionConnected(host: String?) {
        runOnMain {
            self.configureLifecycleAndNotifications()
            let trimmed = host?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.activeSessionHost = (trimmed?.isEmpty == false) ? trimmed : nil
            self.isScrcpySessionConnected = true
            RemoteHapticPlayer.shared.setSessionActive(true)

            if RemoteCameraSettings.autoFollowCamera {
                self.requestNotificationPermissionIfNeeded()
            }
            self.syncControlChannelConnection()
        }
    }

    /// Called by `SessionConnectionManager` when the Scrcpy session disconnects.
    public func handleScrcpySessionDisconnected() {
        runOnMain {
            self.isScrcpySessionConnected = false
            self.activeSessionHost = nil
            self.customHost = nil
            self.customPort = nil
            self.pendingNotificationTapLens = nil
            RemoteHapticPlayer.shared.setSessionActive(false)
            HardwareKeyInjector.shared.cancelPendingInjections()
            self.controlClient.stop()
            self.autoFollowStateMachine.resetAll()
            self.clearBackgroundCameraNotification()
            self.stopAndDismissInternal()
        }
    }

    /// Called when the user toggles「自动跟随 Android 摄像头」in Settings.
    public func setAutoFollowEnabled(_ enabled: Bool) {
        runOnMain {
            RemoteCameraSettings.autoFollowCamera = enabled
            if enabled {
                self.configureLifecycleAndNotifications()
                self.requestNotificationPermissionIfNeeded()
            } else {
                self.autoFollowStateMachine.resetAll()
                self.pendingNotificationTapLens = nil
                self.clearBackgroundCameraNotification()
            }
            self.syncControlChannelConnection()
        }
    }

    /// Called when the user toggles「同步安卓震动反馈」in Settings.
    /// Applies immediately without reconnecting Scrcpy.
    public func setHapticSyncEnabled(_ enabled: Bool) {
        RemoteHapticSettings.syncAndroidHaptics = enabled
        runOnMain {
            let currentEnabled = RemoteHapticSettings.syncAndroidHaptics
            if !currentEnabled {
                RemoteHapticPlayer.shared.stopActiveContinuous()
            } else {
                self.configureLifecycleAndNotifications()
            }
            self.syncControlChannelConnection()
        }
    }

    // MARK: - Public ObjC / Swift Entry Points

    @objc public func toggleOverlay(in window: UIWindow?) {
        runOnMain {
            if self.isActive {
                self.autoFollowStateMachine.onUserManuallyStoppedStream()
                self.stopAndDismissInternal()
            } else {
                self.autoFollowStateMachine.onUserManuallyStartedStream()
                self.clearBackgroundCameraNotification()
                self.showOverlay(in: window, startCollapsed: false, initialPosition: nil)
            }
        }
    }

    @objc public func showOverlay(in window: UIWindow?) {
        runOnMain {
            self.autoFollowStateMachine.onUserManuallyStartedStream()
            self.clearBackgroundCameraNotification()
            self.showOverlay(in: window, startCollapsed: false, initialPosition: nil)
        }
    }

    @objc public func stopAndDismiss() {
        runOnMain {
            self.stopAndDismissInternal()
        }
    }

    /// Re-clamps the PiP overlay inside safe area insets and updates camera orientation
    /// whenever iPad rotates or resizes (Split View / Slide Over / Stage Manager).
    @objc public func handleWindowLayoutChanged() {
        runOnMain {
            guard let pip = self.overlayView else { return }
            pip.updatePreviewOrientation()
            pip.clampToSuperviewBounds(animated: false)
        }
    }

    /// Synchronizes settings changed from SwiftUI SettingsView to an active streamer session & SCMC client.
    public func applyLiveSettings(
        transferMode: RemoteCameraTransferMode,
        resolution: RemoteCameraResolution,
        rotation: RemoteCameraRotation,
        mirrorFront: Bool? = nil,
        port: UInt16? = nil,
        autoFollow: Bool? = nil
    ) {
        runOnMain {
            if let autoFollow = autoFollow {
                self.setAutoFollowEnabled(autoFollow)
            }

            if let port = port, port > 0, self.customPort == nil {
                // Rebuild lightweight control connection when default port changes.
                self.syncControlChannelConnection()
                if self.isActive, !self.streamer.targetHost.isEmpty, self.streamer.targetPort != port {
                    self.streamer.updateEndpoint(host: self.streamer.targetHost, port: port)
                }
            }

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
            if let mirrorFront = mirrorFront {
                self.streamer.setMirrorFrontDefault(mirrorFront)
            }
        }
    }

    // MARK: - Internal Presentation & Teardown

    private func showOverlay(
        in window: UIWindow?,
        startCollapsed: Bool,
        initialPosition: AVCaptureDevice.Position?
    ) {
        guard let targetWindow = window ?? resolveActiveWindow() else {
            print("⚠️ [RemoteCamera] Unable to resolve active UIWindow")
            return
        }

        hostWindow = targetWindow

        let isNewOverlay: Bool
        if overlayView == nil {
            let pip = RemoteCameraPiPView(streamer: streamer, initialCollapsed: startCollapsed)
            pip.onStopTapped = { [weak self] in
                guard let self = self else { return }
                self.autoFollowStateMachine.onUserManuallyStoppedStream()
                self.stopAndDismissInternal()
            }
            pip.onEditEndpointTapped = { [weak self] in
                self?.presentEndpointEditor()
            }
            pip.onSelectModeTapped = { [weak self] sourceView in
                self?.presentTransferModeSelector(sourceView: sourceView)
            }
            pip.onUserFlippedCamera = { [weak self] in
                self?.autoFollowStateMachine.onUserManuallyFlippedCamera()
            }
            overlayView = pip
            isNewOverlay = true
        } else {
            isNewOverlay = false
        }

        guard let pip = overlayView else { return }
        if pip.superview !== targetWindow {
            pip.removeFromSuperview()
            targetWindow.addSubview(pip)
            pip.placeInDefaultCorner(within: targetWindow)
        } else if !isNewOverlay && startCollapsed != pip.isCollapsed {
            pip.setCollapsed(startCollapsed, animated: true)
        }
        targetWindow.bringSubviewToFront(pip)

        if isNewOverlay {
            pip.alpha = 0
            pip.layoutIfNeeded()
            UIView.animate(withDuration: 0.20, delay: 0, options: .curveEaseOut) {
                pip.alpha = 1
            } completion: { _ in
                pip.ensurePreviewLayerAttachedAndSized()
                pip.updatePreviewOrientation()
            }
        } else {
            pip.ensurePreviewLayerAttachedAndSized()
            pip.updatePreviewOrientation()
        }

        installOrientationObserver()
        isActive = true

        let resolvedHost = resolveInitialHost()
        let resolvedPort = customPort ?? RemoteCameraSettings.defaultPort

        if !resolvedHost.isEmpty {
            streamer.start(host: resolvedHost, port: resolvedPort, initialPosition: initialPosition)
        } else if !startCollapsed {
            presentEndpointEditor()
        }
    }

    private func stopAndDismissInternal() {
        let wasActive = isActive || overlayView != nil
        streamer.stop()
        removeOrientationObserver()

        if let pip = overlayView {
            UIView.animate(withDuration: 0.16, animations: {
                pip.alpha = 0
                pip.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            }, completion: { _ in
                pip.removeFromSuperview()
            })
            overlayView = nil
        }

        hostWindow = nil
        if wasActive {
            isActive = false
        }
    }

    // MARK: - SCMC Control Channel (Camera Auto-Follow + Android Haptics)

    private func setupControlClientCallbacks() {
        controlClient.onConnected = { [weak self] in
            self?.autoFollowStateMachine.onControlConnected()
        }

        controlClient.onDisconnected = {
            RemoteHapticPlayer.shared.stopActiveContinuous()
        }

        controlClient.onCameraStateEvent = { [weak self] event in
            self?.handleControlCameraStateEvent(event)
        }

        controlClient.onHapticEvent = { event in
            RemoteHapticPlayer.shared.handleEvent(event)
        }
    }

    /// Keeps SCMC connected during an active ADB session whenever either camera auto-follow
    /// or Android haptic sync is enabled; disconnects cleanly when both are off or session ends.
    private func syncControlChannelConnection() {
        let shouldConnect = SCMCControlPolicy.shouldConnect(
            isScrcpySessionConnected: isScrcpySessionConnected,
            autoFollowCamera: RemoteCameraSettings.autoFollowCamera,
            syncAndroidHaptics: RemoteHapticSettings.syncAndroidHaptics
        )
        guard shouldConnect else {
            controlClient.stop()
            return
        }

        let host = resolveInitialHost()
        let port = customPort ?? RemoteCameraSettings.defaultPort
        guard !host.isEmpty, port > 0 else {
            controlClient.stop()
            return
        }

        controlClient.start(host: host, port: port)
    }

    private func handleControlCameraStateEvent(_ event: RemoteCameraControlEvent) {
        guard isScrcpySessionConnected, RemoteCameraSettings.autoFollowCamera else { return }

        let isAppActive = (UIApplication.shared.applicationState == .active)
        let currentLens = RemoteCameraLens(avPosition: streamer.cameraPosition)
        let commands = autoFollowStateMachine.handleEvent(
            event,
            isStreaming: isActive,
            currentLens: currentLens,
            isAppActive: isAppActive,
            now: Date().timeIntervalSince1970
        )
        executeAutoFollowCommands(commands)
    }

    private func handleForegroundResume(requestedLens: RemoteCameraLens?) {
        guard isScrcpySessionConnected, RemoteCameraSettings.autoFollowCamera else {
            clearBackgroundCameraNotification()
            return
        }

        let currentLens = RemoteCameraLens(avPosition: streamer.cameraPosition)
        let commands = autoFollowStateMachine.onAppBecameActive(
            isStreaming: isActive,
            currentLens: currentLens,
            now: Date().timeIntervalSince1970,
            requestedLens: requestedLens
        )
        executeAutoFollowCommands(commands)
    }

    private func executeAutoFollowCommands(_ commands: [RemoteCameraAutoFollowCommand]) {
        for command in commands {
            switch command {
            case .startAutoStream(let lens, let collapsed):
                print("🤖 [RemoteCameraAutoFollow] Auto-starting stream (lens=\(lens.rawValue), collapsed=\(collapsed))")
                showOverlay(in: nil, startCollapsed: collapsed, initialPosition: lens.avPosition)

            case .switchLens(let lens):
                print("🤖 [RemoteCameraAutoFollow] Auto-switching camera lens -> \(lens.rawValue)")
                streamer.setCameraPosition(lens.avPosition)

            case .stopStream:
                print("🤖 [RemoteCameraAutoFollow] Android camera idle -> auto-stopping stream")
                stopAndDismissInternal()

            case .scheduleBackgroundNotification(let lens):
                print("🔔 [RemoteCameraAutoFollow] App not active -> scheduling local notification for \(lens.rawValue)")
                scheduleBackgroundCameraNotification(for: lens)

            case .clearBackgroundNotification:
                clearBackgroundCameraNotification()
            }
        }
    }

    private func scheduleBackgroundCameraNotification(for lens: RemoteCameraLens) {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Remote Camera Ready", comment: "Remote camera notification title")
        let lensLabel = (lens == .front)
            ? NSLocalizedString("Front Camera", comment: "Front camera lens name")
            : NSLocalizedString("Back Camera", comment: "Back camera lens name")
        content.body = String(
            format: NSLocalizedString("Android is using %@. Tap to start streaming now.", comment: "Remote camera notification body"),
            lensLabel
        )
        content.sound = .default
        content.userInfo = [
            "action": Self.autoFollowActionValue,
            "lens": lens.rawValue
        ]

        let request = UNNotificationRequest(
            identifier: Self.autoFollowNotificationIdentifier,
            content: content,
            trigger: nil // Immediate delivery
        )

        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.autoFollowNotificationIdentifier])
        center.add(request) { error in
            if let error = error {
                print("⚠️ [RemoteCamera] Failed to schedule background notification: \(error.localizedDescription)")
            }
        }
    }

    private func clearBackgroundCameraNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.autoFollowNotificationIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.autoFollowNotificationIdentifier])
    }

    // MARK: - Mode ActionSheet & Endpoint Editor

    private func presentTransferModeSelector(sourceView: UIView) {
        guard let presenter = topMostViewController() else {
            print("⚠️ [RemoteCamera] Unable to resolve topMostViewController for mode selector")
            return
        }
        if presenter is UIAlertController {
            return
        }

        let currentMode = streamer.transferMode
        let sheet = UIAlertController(
            title: NSLocalizedString("Select Transfer Mode & Bitrate", comment: "Remote camera mode sheet title"),
            message: NSLocalizedString("Takes effect immediately and saves automatically", comment: "Remote camera mode sheet message"),
            preferredStyle: .actionSheet
        )

        for mode in RemoteCameraTransferMode.allCases {
            let prefix = (mode == currentMode) ? "✓ " : ""
            let action = UIAlertAction(title: "\(prefix)\(mode.displayName)", style: .default) { [weak self] _ in
                self?.streamer.setTransferMode(mode)
            }
            sheet.addAction(action)
        }

        sheet.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Cancel button"), style: .cancel))

        if let popover = sheet.popoverPresentationController {
            if sourceView.window != nil {
                popover.sourceView = sourceView
                popover.sourceRect = sourceView.bounds
            } else {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY,
                    width: 1,
                    height: 1
                )
            }
            popover.permittedArrowDirections = .any
        }

        presenter.present(sheet, animated: true)
    }

    private func resolveInitialHost() -> String {
        if let custom = customHost, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom
        }
        if let cached = activeSessionHost, !cached.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cached
        }
        if let sessionHost = SessionConnectionManager.shared.defaultRemoteCameraHost(),
           !sessionHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return sessionHost
        }
        return ""
    }

    private func presentEndpointEditor() {
        guard let presenter = topMostViewController() else { return }
        if presenter is UIAlertController {
            return
        }

        let currentHost = !streamer.targetHost.isEmpty ? streamer.targetHost : resolveInitialHost()
        let currentPort = streamer.targetPort > 0 ? streamer.targetPort : (customPort ?? RemoteCameraSettings.defaultPort)

        let alert = UIAlertController(
            title: NSLocalizedString("Remote Camera Endpoint", comment: "Remote camera endpoint alert title"),
            message: NSLocalizedString("Android receiver TCP address (SCAM / SCMC share default port 19527)", comment: "Remote camera endpoint alert message"),
            preferredStyle: .alert
        )

        alert.addTextField { field in
            field.placeholder = NSLocalizedString("Android IP / Host (e.g. 192.168.1.50)", comment: "Remote camera host placeholder")
            field.text = currentHost
            field.keyboardType = .URL
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.clearButtonMode = .whileEditing
        }

        alert.addTextField { field in
            field.placeholder = NSLocalizedString("Port (Default 19527)", comment: "Remote camera port placeholder")
            field.text = "\(currentPort)"
            field.keyboardType = .numberPad
            field.clearButtonMode = .whileEditing
        }

        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Cancel button"), style: .cancel))

        alert.addAction(UIAlertAction(title: NSLocalizedString("Connect", comment: "Connect button"), style: .default) { [weak self] _ in
            guard let self = self else { return }
            let hostText = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let portText = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsedPort = UInt16(portText) ?? RemoteCameraSettings.defaultPort
            guard !hostText.isEmpty, parsedPort > 0 else { return }

            self.customHost = hostText
            self.customPort = parsedPort

            // Rebuild lightweight SCMC control connection when endpoint changes.
            self.syncControlChannelConnection()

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
                if let key = windowScene.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                    return key
                }
                if let normal = windowScene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal }) {
                    return normal
                }
                if let first = windowScene.windows.first(where: { !$0.isHidden }) {
                    return first
                }
            }
        }
        return UIApplication.shared.windows.first(where: { $0.isKeyWindow && !$0.isHidden })
            ?? UIApplication.shared.windows.first(where: { !$0.isHidden })
    }

    private func topMostViewController() -> UIViewController? {
        var candidateWindows: [UIWindow] = []
        if let host = hostWindow, !host.isHidden {
            candidateWindows.append(host)
        }
        if let active = resolveActiveWindow(), !candidateWindows.contains(where: { $0 === active }) {
            candidateWindows.append(active)
        }
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                for w in windowScene.windows where !w.isHidden && !candidateWindows.contains(where: { $0 === w }) {
                    candidateWindows.append(w)
                }
            }
        }

        for window in candidateWindows {
            guard var top = window.rootViewController else { continue }
            while let presented = top.presentedViewController, !presented.isBeingDismissed {
                top = presented
            }
            return top
        }
        return nil
    }

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension RemoteCameraOverlayController: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.identifier == Self.autoFollowNotificationIdentifier {
            // App is already in foreground; auto-follow opens the mini pill directly without banner spam.
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let action = userInfo["action"] as? String, action == Self.autoFollowActionValue {
            let lensRaw = userInfo["lens"] as? String
            let requestedLens = lensRaw.flatMap { RemoteCameraLens(rawValue: $0) }
            runOnMain {
                if UIApplication.shared.applicationState == .active {
                    self.handleForegroundResume(requestedLens: requestedLens)
                } else {
                    self.pendingNotificationTapLens = requestedLens
                }
            }
        }
        completionHandler()
    }
}

// MARK: - Draggable & Collapsible PiP Overlay View

final class RemoteCameraPiPView: UIView, UIGestureRecognizerDelegate {
    private static let expandedSize = CGSize(width: 228, height: 304)
    private static let collapsedSize = CGSize(width: 204, height: 36)
    private static let edgePadding: CGFloat = 12

    var onStopTapped: (() -> Void)?
    var onEditEndpointTapped: (() -> Void)?
    var onSelectModeTapped: ((UIView) -> Void)?
    var onUserFlippedCamera: (() -> Void)?

    private let streamer: RemoteCameraStreamer
    private var cancellables = Set<AnyCancellable>()
    private(set) var isCollapsed: Bool

    // Gesture recognizers
    private var panGesture: UIPanGestureRecognizer?
    private var headerTapGesture: UITapGestureRecognizer?
    private var previewTapGesture: UITapGestureRecognizer?

    // Container layers
    let cardView = UIView()
    private let headerBar = UIView()
    private let statusDot = UIView()
    private let statusLabel = UILabel()
    private let collapseButton = UIButton(type: .system)
    private let stopMiniButton = UIButton(type: .system)

    // Preview section (intentionally free of any UIGlassEffect/UIVisualEffectView ancestor or sibling
    // so iOS 26/27 Liquid Glass compositing never occludes or blacks out AVCaptureVideoPreviewLayer)
    let previewContainer = UIView()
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

    init(streamer: RemoteCameraStreamer, initialCollapsed: Bool = false) {
        self.streamer = streamer
        self.isCollapsed = initialCollapsed
        let initialSize = initialCollapsed ? Self.collapsedSize : Self.expandedSize
        super.init(frame: CGRect(origin: .zero, size: initialSize))
        setupUI()
        setupGestures()
        bindStreamer()
        applyCollapsedAppearance()
        updatePreviewOrientation()
        updatePreviewMirroring()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        ensurePreviewLayerAttachedAndSized()
        updatePreviewOrientation()
        updatePreviewMirroring()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cardView.frame = bounds
        layoutCardContents()
    }

    func ensurePreviewLayerAttachedAndSized() {
        if streamer.previewLayer.superlayer !== previewContainer.layer {
            streamer.previewLayer.removeFromSuperlayer()
            streamer.previewLayer.videoGravity = .resizeAspectFill
            previewContainer.layer.insertSublayer(streamer.previewLayer, at: 0)
        }
        if let connection = streamer.previewLayer.connection {
            connection.isEnabled = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        streamer.previewLayer.frame = previewContainer.bounds
        CATransaction.commit()
    }

    // MARK: UI Construction

    private func setupUI() {
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.42
        layer.shadowOffset = CGSize(width: 0, height: 6)
        layer.shadowRadius = 14

        // Use a solid dark chrome surface rather than UIGlassEffect behind/around AVCaptureVideoPreviewLayer.
        // On iOS 26/27 mounted over SDL's Metal UIWindow, full-card UIGlassEffect breaks hardware camera
        // layer compositing and produces a black preview.
        cardView.backgroundColor = UIColor(white: 0.08, alpha: 0.94)
        cardView.layer.cornerRadius = isCollapsed ? (Self.collapsedSize.height / 2) : 16
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.8
        cardView.layer.borderColor = UIColor(white: 1.0, alpha: 0.20).cgColor
        cardView.clipsToBounds = true
        addSubview(cardView)

        // Header bar (serves as Mini Pill when collapsed, title bar when expanded)
        headerBar.backgroundColor = UIColor(white: 0.14, alpha: 0.92)
        cardView.addSubview(headerBar)

        statusDot.layer.cornerRadius = 4
        statusDot.backgroundColor = .systemOrange
        headerBar.addSubview(statusDot)

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.text = "连接中…"
        statusLabel.lineBreakMode = .byTruncatingTail
        headerBar.addSubview(statusLabel)

        collapseButton.tintColor = .white
        collapseButton.accessibilityLabel = "折叠或展开浮窗"
        collapseButton.addTarget(self, action: #selector(handleToggleCollapse), for: .touchUpInside)
        headerBar.addSubview(collapseButton)

        stopMiniButton.tintColor = .systemRed
        stopMiniButton.accessibilityLabel = "停止远程摄像头"
        stopMiniButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        stopMiniButton.addTarget(self, action: #selector(handleStop), for: .touchUpInside)
        stopMiniButton.isHidden = !isCollapsed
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
        controlsContainer.backgroundColor = UIColor(white: 0.11, alpha: 0.95)
        cardView.addSubview(controlsContainer)

        // Mode/Bitrate selector button: explicit touchUpInside -> UIAlertController ActionSheet
        // (avoids UIMenu/showsMenuAsPrimaryAction unresponsive bug when mounted directly on UIWindow).
        configureCompactPillButton(modeButton, title: "\(streamer.transferMode.shortLabel) ▾", imageName: nil)
        modeButton.accessibilityLabel = "选择传输模式与码率"
        modeButton.addTarget(self, action: #selector(handleSelectModeTapped), for: .touchUpInside)
        controlsContainer.addSubview(modeButton)

        configureCompactPillButton(resolutionButton, title: streamer.resolution.shortLabel, imageName: nil)
        resolutionButton.accessibilityLabel = "切换分辨率"
        resolutionButton.addTarget(self, action: #selector(handleToggleResolution), for: .touchUpInside)
        controlsContainer.addSubview(resolutionButton)

        configureCompactPillButton(flipButton, title: nil, imageName: "arrow.triangle.2.circlepath.camera")
        flipButton.accessibilityLabel = "切换前后摄像头"
        flipButton.addTarget(self, action: #selector(handleFlipCamera), for: .touchUpInside)
        controlsContainer.addSubview(flipButton)

        configureCompactPillButton(mirrorButton, title: nil, imageName: nil)
        mirrorButton.accessibilityLabel = "水平镜像"
        mirrorButton.addTarget(self, action: #selector(handleToggleMirror), for: .touchUpInside)
        controlsContainer.addSubview(mirrorButton)

        configureCompactPillButton(torchButton, title: nil, imageName: "flashlight.off.fill")
        torchButton.accessibilityLabel = "闪光灯"
        torchButton.addTarget(self, action: #selector(handleToggleTorch), for: .touchUpInside)
        controlsContainer.addSubview(torchButton)

        configureCompactPillButton(rotateButton, title: "0°", imageName: nil)
        rotateButton.accessibilityLabel = "画面旋转"
        rotateButton.addTarget(self, action: #selector(handleCycleRotation), for: .touchUpInside)
        controlsContainer.addSubview(rotateButton)

        endpointButton.backgroundColor = UIColor(white: 1.0, alpha: 0.10)
        endpointButton.layer.cornerRadius = 7
        endpointButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        endpointButton.titleLabel?.lineBreakMode = .byTruncatingMiddle
        endpointButton.setTitleColor(UIColor(white: 0.92, alpha: 1.0), for: .normal)
        endpointButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        endpointButton.setTitle("点击设置地址", for: .normal)
        endpointButton.addTarget(self, action: #selector(handleEditEndpoint), for: .touchUpInside)
        controlsContainer.addSubview(endpointButton)

        stopButton.backgroundColor = UIColor.systemRed.withAlphaComponent(0.88)
        stopButton.layer.cornerRadius = 7
        stopButton.tintColor = .white
        stopButton.accessibilityLabel = "停止串流"
        stopButton.setImage(UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
        stopButton.addTarget(self, action: #selector(handleStop), for: .touchUpInside)
        controlsContainer.addSubview(stopButton)

        // Enable iPadOS trackpad/mouse pointer hover feedback on interactive controls
        for button in [collapseButton, stopMiniButton, modeButton, resolutionButton, flipButton, mirrorButton, torchButton, rotateButton, endpointButton, stopButton] {
            ScrcpyIPadLayoutBridge.installPointerHover(on: button)
        }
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

    private func applyCollapsedAppearance() {
        let iconName = isCollapsed ? "chevron.down.circle.fill" : "chevron.up.circle.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        collapseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        cardView.layer.cornerRadius = isCollapsed ? (Self.collapsedSize.height / 2) : 16
        renderCurrentStatus()
    }

    private func layoutCardContents() {
        let w = bounds.width
        let h = bounds.height

        if isCollapsed {
            headerBar.frame = bounds
            statusDot.frame = CGRect(x: 11, y: (h - 8) / 2, width: 8, height: 8)
            stopMiniButton.isHidden = false
            stopMiniButton.frame = CGRect(x: w - 30, y: 2, width: 26, height: h - 4)
            collapseButton.frame = CGRect(x: w - 56, y: 2, width: 24, height: h - 4)
            statusLabel.frame = CGRect(x: 24, y: 0, width: max(20, w - 82), height: h)
            previewContainer.isHidden = true
            controlsContainer.isHidden = true
            return
        }

        let headerH: CGFloat = 30
        let controlsH: CGFloat = 102
        let previewH = max(40, h - headerH - controlsH)

        headerBar.frame = CGRect(x: 0, y: 0, width: w, height: headerH)
        statusDot.frame = CGRect(x: 9, y: (headerH - 8) / 2, width: 8, height: 8)
        stopMiniButton.isHidden = true
        collapseButton.frame = CGRect(x: w - 30, y: 2, width: 26, height: headerH - 4)
        statusLabel.frame = CGRect(x: 22, y: 0, width: w - 56, height: headerH)

        previewContainer.isHidden = false
        previewContainer.frame = CGRect(x: 0, y: headerH, width: w, height: previewH)
        ensurePreviewLayerAttachedAndSized()

        errorBannerLabel.frame = CGRect(x: 0, y: previewH - 28, width: w, height: 28)

        controlsContainer.isHidden = false
        controlsContainer.frame = CGRect(x: 0, y: headerH + previewH, width: w, height: controlsH)

        let pad: CGFloat = 6
        let gap: CGFloat = 5
        let rowH: CGFloat = 27
        let innerW = w - pad * 2

        // Row 1: Transfer Mode (ActionSheet) | Resolution (720p/1080p)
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

    // MARK: Gestures & Delegate (Never swallow UIControl taps)

    private func setupGestures() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)
        panGesture = pan

        let tapFocus = UITapGestureRecognizer(target: self, action: #selector(handlePreviewTap(_:)))
        tapFocus.delegate = self
        tapFocus.require(toFail: pan)
        previewContainer.addGestureRecognizer(tapFocus)
        previewTapGesture = tapFocus

        let tapHeader = UITapGestureRecognizer(target: self, action: #selector(handleHeaderTap(_:)))
        tapHeader.delegate = self
        tapHeader.require(toFail: pan)
        headerBar.addGestureRecognizer(tapHeader)
        headerTapGesture = tapHeader
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Never intercept touches targeting UIControl (buttons, sliders, etc.) or their subviews.
        var currentView = touch.view
        while let view = currentView {
            if view is UIControl {
                return false
            }
            if view === self {
                break
            }
            currentView = view.superview
        }
        return true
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
            setCollapsed(false, animated: true)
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

    // MARK: Placement, Collapse/Expand & Orientation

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

    func setCollapsed(_ collapsed: Bool, animated: Bool) {
        guard isCollapsed != collapsed else { return }
        isCollapsed = collapsed
        applyCollapsedAppearance()

        let targetSize = isCollapsed ? Self.collapsedSize : Self.expandedSize
        let anchorRight: Bool
        if let superview = superview {
            anchorRight = frame.midX >= superview.bounds.midX
        } else {
            anchorRight = true
        }
        let newOriginX = anchorRight ? (frame.maxX - targetSize.width) : frame.minX
        let targetFrame = CGRect(x: newOriginX, y: frame.origin.y, width: targetSize.width, height: targetSize.height)

        if animated {
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                usingSpringWithDamping: 0.85,
                initialSpringVelocity: 0.3,
                options: .curveEaseInOut,
                animations: {
                    self.frame = targetFrame
                    self.layoutIfNeeded()
                },
                completion: { _ in
                    self.clampToSuperviewBounds(animated: true)
                    if !self.isCollapsed {
                        self.ensurePreviewLayerAttachedAndSized()
                        self.updatePreviewOrientation()
                        self.updatePreviewMirroring()
                    }
                }
            )
        } else {
            frame = targetFrame
            layoutIfNeeded()
            clampToSuperviewBounds(animated: false)
            if !isCollapsed {
                ensurePreviewLayerAttachedAndSized()
                updatePreviewOrientation()
                updatePreviewMirroring()
            }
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
        setCollapsed(!isCollapsed, animated: true)
    }

    @objc private func handleSelectModeTapped() {
        onSelectModeTapped?(modeButton)
    }

    @objc private func handleToggleResolution() {
        streamer.toggleResolution()
    }

    @objc private func handleFlipCamera() {
        onUserFlippedCamera?()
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
        streamer.$isCaptureRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRunning in
                guard let self = self, isRunning else { return }
                self.ensurePreviewLayerAttachedAndSized()
                self.updatePreviewOrientation()
                self.updatePreviewMirroring()
            }
            .store(in: &cancellables)

        streamer.$state
            .combineLatest(streamer.$currentFPS, streamer.$currentBitrateKbps, streamer.$cameraPosition)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _, _ in
                self?.renderCurrentStatus()
            }
            .store(in: &cancellables)

        streamer.$transferMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self = self else { return }
                self.modeButton.setTitle("\(mode.shortLabel) ▾", for: .normal)
                switch mode {
                case .hevcAllIntra:
                    self.modeButton.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.45)
                case .h264AllIntra:
                    self.modeButton.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.34)
                case .h264HighBitrate:
                    self.modeButton.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.38)
                case .rawNV12:
                    self.modeButton.backgroundColor = UIColor.systemPurple.withAlphaComponent(0.42)
                case .jpeg:
                    self.modeButton.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.38)
                }
                self.renderCurrentStatus()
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
                    self?.endpointButton.setTitle("设置 Android 地址…", for: .normal)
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

    private func renderCurrentStatus() {
        let state = streamer.state
        let fps = streamer.currentFPS
        let kbps = streamer.currentBitrateKbps
        let lensLabel = RemoteCameraLens(avPosition: streamer.cameraPosition).chineseShortLabel
        let modeShort = streamer.transferMode.shortLabel

        switch state {
        case .streaming:
            statusDot.backgroundColor = .systemGreen
            if isCollapsed {
                if fps >= 0.5 {
                    statusLabel.text = String(format: "%@ · %.0ffps · %@", lensLabel, fps, modeShort)
                } else {
                    statusLabel.text = "\(lensLabel) · LIVE · \(modeShort)"
                }
            } else if kbps >= 1000 {
                statusLabel.text = String(format: "%@ · %.0ffps · %.1fMb/s", lensLabel, fps, kbps / 1000.0)
            } else {
                statusLabel.text = String(format: "%@ · %.0ffps · %.0fkb/s", lensLabel, fps, kbps)
            }
        case .connecting:
            statusDot.backgroundColor = .systemOrange
            statusLabel.text = isCollapsed ? "\(lensLabel) · 连接中 · \(modeShort)" : "\(lensLabel) · 连接中…"
        case .disconnected:
            statusDot.backgroundColor = .systemGray
            statusLabel.text = "已停止"
        case .failed(let msg):
            statusDot.backgroundColor = .systemRed
            statusLabel.text = isCollapsed ? "\(lensLabel) · \(msg)" : msg
        }
    }
}
