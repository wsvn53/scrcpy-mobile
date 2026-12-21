//
//  Scrcpy_RemoteApp.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/5/24.
//

import SwiftUI
import UIKit
import ActivityKit
import WidgetKit

/// Configures the main hub window's `UISceneActivationConditions` so iPadOS never
/// hijacks the hub window when the user drags an Android app onto the desktop or taps
/// "Open in New Window" (whose `targetContentIdentifier` starts with `virtual-app:`).
private struct MainHubSceneActivationConfigurator: UIViewRepresentable {
    func makeUIView(context: Context) -> ObservingView {
        let view = ObservingView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onAttach = { scene in
            configureHubActivationConditions(for: scene)
        }
        return view
    }

    func updateUIView(_ uiView: ObservingView, context: Context) {
        if let scene = uiView.window?.windowScene {
            configureHubActivationConditions(for: scene)
        }
    }

    private func configureHubActivationConditions(for scene: UIWindowScene) {
        let predicate = NSPredicate(
            format: "NOT (SELF BEGINSWITH %@)",
            VirtualAppWindowPayload.targetContentPrefix
        )
        scene.activationConditions.canActivateForTargetContentIdentifierPredicate = predicate
        scene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate = NSPredicate(
            format: "SELF == 'scrcpy-main-hub'"
        )
    }

    final class ObservingView: UIView {
        var onAttach: ((UIWindowScene) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene {
                onAttach?(scene)
            }
        }
    }
}

/// Routes each iPadOS / iOS `UIWindowScene` either to the main Scrcpy hub or to a
/// dedicated standalone `NativeVirtualAppWindowView` spawned via Drag & Drop or
/// `requestSceneSessionActivation(userActivity:)`.
private struct SceneRootRouterView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @EnvironmentObject private var schemeManager: AppSchemeManagerV2

    let onInitializeAppServices: () -> Void
    let onDidBecomeActive: () -> Void
    let onWillEnterForeground: () -> Void

    @State private var dedicatedVirtualAppPayload: VirtualAppWindowPayload? = nil

    var body: some View {
        Group {
            if let payload = dedicatedVirtualAppPayload {
                NativeVirtualAppWindowView(
                    payload: payload,
                    isDedicatedWindowScene: true,
                    onDismissInline: {
                        dedicatedVirtualAppPayload = nil
                    }
                )
            } else {
                ZStack {
                    MainHubSceneActivationConfigurator()
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)

                    MainContentView()
                        .environmentObject(appSettings)
                        .environmentObject(schemeManager)
                }
                .onAppear {
                    onInitializeAppServices()
                }
                .onOpenURL { url in
                    print("📱 [App] Received URL: \(url)")
                    _ = schemeManager.handleURL(url)
                }
                .alert("URL Scheme Connection",
                       isPresented: $schemeManager.shouldShowConnectionAlert) {
                    Button("OK") {
                        schemeManager.shouldShowConnectionAlert = false
                    }
                } message: {
                    Text(schemeManager.connectionMessage)
                }
            }
        }
        .onContinueUserActivity(VirtualAppWindowPayload.activityType) { activity in
            if let payload = VirtualAppWindowPayload(userActivity: activity) {
                dedicatedVirtualAppPayload = payload
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            onDidBecomeActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            onWillEnterForeground()
        }
    }
}

@main
struct Scrcpy_RemoteApp: App {
    @StateObject private var appSettings = AppSettings()
    @StateObject private var logManager = AppLogManager.shared
    @StateObject private var schemeManager = AppSchemeManagerV2.shared

    init() {
        #if DEBUG
        // DEBUG-only: JSON-RPC harness at http://<device-ip>:6321/
        // (logs, view tree, sessions/actions CRUD; GET / for method help)
        DebugHarnessServer.shared.start()
        #endif
        // Wire up the silent-audio keep-alive observer (no-op until a
        // session connects). Required because SDL's default AVAudioSession
        // category is .ambient, which iOS immediately suspends in
        // background even with UIBackgroundModes=audio.
        BackgroundKeepAliveManager.shared.setup()

        // Register UNUserNotificationCenterDelegate and foreground observers
        // for SCMC remote-camera auto-follow background notification resume.
        RemoteCameraOverlayController.shared.configureLifecycleAndNotifications()
    }

    var body: some Scene {
        WindowGroup {
            SceneRootRouterView(
                onInitializeAppServices: {
                    appSettings.applyTheme()
                    initializeLogManager()
                    initializeLiveActivitySupport()
                },
                onDidBecomeActive: {
                    appSettings.applyTheme()
                    if appSettings.loggingEnabled {
                        logManager.startLogging()
                    }
                },
                onWillEnterForeground: {
                    appSettings.applyTheme()
                }
            )
            .environmentObject(appSettings)
            .environmentObject(schemeManager)
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "*", VirtualAppWindowPayload.activityType))
    }

    private func initializeLogManager() {
        // 同步日志管理器和设置的状态
        logManager.toggleLogging(appSettings.loggingEnabled)
    }

    private func initializeLiveActivitySupport() {
        // 检查 Live Activity 支持
        if #available(iOS 16.1, *) {
            let authInfo = ActivityAuthorizationInfo()
            print("🎭 [App] Live Activity authorization status: \(authInfo.areActivitiesEnabled)")

            // 清理任何遗留的 Live Activities
            Task {
                for activity in Activity<ScrcpyLiveActivityAttributes>.activities {
                    await activity.end(dismissalPolicy: .immediate)
                    print("🧹 [App] Cleaned up orphaned Live Activity: \(activity.id)")
                }
            }
        } else {
            print("ℹ️ [App] Live Activities not available on this iOS version")
        }
    }
}
