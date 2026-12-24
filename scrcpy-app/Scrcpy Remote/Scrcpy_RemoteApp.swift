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

/// Dedicated root view for the secondary `WindowGroup` that exclusively hosts dragged-out
/// or programmatically spawned independent virtual Android app windows on iPadOS.
private struct DedicatedVirtualAppSceneHostView: View {
    @State private var payload: VirtualAppWindowPayload? = nil

    var body: some View {
        Group {
            if let payload {
                NativeVirtualAppWindowView(
                    payload: payload,
                    isDedicatedWindowScene: true,
                    onDismissInline: {
                        self.payload = nil
                    }
                )
                .id(payload.windowInstanceID)
            } else {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ProgressView()
                        .tint(.white)
                }
            }
        }
        .onContinueUserActivity(VirtualAppWindowPayload.activityType) { activity in
            if let decoded = VirtualAppWindowPayload(userActivity: activity) {
                payload = decoded
            }
        }
    }
}

/// Routes each iPadOS / iOS `UIWindowScene` either to the main Scrcpy hub or (fallback)
/// to a standalone `NativeVirtualAppWindowView` when a user activity lands on the default group.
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
                .id(payload.windowInstanceID)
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

#if DEBUG
/// DEBUG-only simulator UI verification harness gated strictly by `-UI_DEMO_LAUNCHER`.
private struct SimulatorLauncherDemoRootView: View {
    @State private var seeded = false
    private let showSettings: Bool
    private let forceListLayout: Bool

    init() {
        let args = ProcessInfo.processInfo.arguments
        self.showSettings = args.contains("-UI_DEMO_SETTINGS")
        self.forceListLayout = args.contains("-UI_DEMO_LIST")
    }

    private static let demoApps: [RemoteAndroidApp] = [
        RemoteAndroidApp(packageName: "com.tencent.tmgp.sgame", displayName: "王者荣耀", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.tencent.mm", displayName: "微信", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "me.bmax.apatch", displayName: "APatch", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.tencent.mm", displayName: "微信 大号", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.tencent.mobileqq", displayName: "QQ", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.tencent.mobileqq", displayName: "QQ", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.tencent.mm", displayName: "微信", isSystemApp: false, userId: 998, userLabel: NSLocalizedString("Clone 2", comment: "")),
        RemoteAndroidApp(packageName: "com.mfcloudcalculate.networkdisk", displayName: "123云盘", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.alibaba.aliyun", displayName: "阿里云", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.alicloud.databox", displayName: "阿里云盘", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.qiyi.video", displayName: "爱奇艺", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.byyoung.setting", displayName: "爱玩机工具箱", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.anjuke.android.app", displayName: "安居客", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.baidu.searchbox", displayName: "百度", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.baidu.tieba", displayName: "百度贴吧", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "tv.danmaku.bili", displayName: "哔哩哔哩", isSystemApp: false, userId: 0),
        RemoteAndroidApp(packageName: "com.larus.nova", displayName: "豆包", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.quark.browser", displayName: "夸克", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.example.guise", displayName: "Guise", isSystemApp: false, userId: 998, userLabel: NSLocalizedString("Clone 2", comment: "")),
        RemoteAndroidApp(packageName: "com.example.guise", displayName: "Guise", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.netease.uu", displayName: "UU远程", isSystemApp: false, userId: 999, userLabel: NSLocalizedString("Clone", comment: "")),
        RemoteAndroidApp(packageName: "com.android.settings", displayName: "设置", isSystemApp: true, userId: 0),
    ]

    private static let demoRecent: [String] = [
        "com.tencent.tmgp.sgame",
        "com.tencent.mm",
        "me.bmax.apatch",
        "com.tencent.mm#u999",
        "com.tencent.mobileqq",
        "com.tencent.mm#u998",
    ]

    var body: some View {
        NavigationView {
            if showSettings {
                MultiWindowAndLauncherSettingsView()
            } else {
                DeviceAppLauncherView(
                    sessionID: UUID(),
                    host: "192.168.1.235",
                    port: "5555",
                    deviceDisplayName: "风火轮",
                    mode: .multiWindowLauncher,
                    showsDoneButton: false,
                    demoApps: Self.demoApps,
                    demoRecentPackages: Self.demoRecent
                )
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            guard !seeded else { return }
            seeded = true
            MultiWindowPreferencesStore.shared.launcherLayoutStyle = forceListLayout ? .list : .grid
            MultiWindowPreferencesStore.shared.launcherGridDensity = .compact
            MultiWindowPreferencesStore.shared.showPackageSubtitle = true
            AndroidAppIconCache.shared.injectPreviewMetadata(
                activePackName: "Renkin Pack",
                diagnosticSummary: "Companion APK OK · 390 icons · 1 packs · Renkin Pack"
            )
            let demoDirs = [
                ProcessInfo.processInfo.environment["SCRCPY_UI_DEMO_ICONS_DIR"],
                FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("demo_icons").path
            ].compactMap { $0 }
            for dir in demoDirs {
                if let files = try? FileManager.default.contentsOfDirectory(atPath: dir), !files.isEmpty {
                    for file in files where file.hasSuffix(".png") {
                        let full = (dir as NSString).appendingPathComponent(file)
                        guard let img = UIImage(contentsOfFile: full) else { continue }
                        let stem = (file as NSString).deletingPathExtension
                        if let sep = stem.range(of: "__", options: .backwards) {
                            let pkg = String(stem[sep.upperBound...])
                            AndroidAppIconCache.shared.injectPreviewIcon(img, forPackage: pkg, userId: 0)
                        }
                    }
                    break
                }
            }
        }
    }
}
#endif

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
        BackgroundKeepAliveManager.shared.setup()
        RemoteCameraOverlayController.shared.configureLifecycleAndNotifications()
    }

    var body: some Scene {
        // Primary hub window group
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-UI_DEMO_LAUNCHER") {
                SimulatorLauncherDemoRootView()
            } else {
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
            #else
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
            #endif
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "scrcpy-main-hub"))

        // Dedicated secondary WindowGroup specifically matched by dragged-out NSUserActivity
        // items on iPadOS Stage Manager / Split View / Freeform Desktop windowing.
        WindowGroup(id: VirtualAppWindowPayload.sceneGroupID) {
            DedicatedVirtualAppSceneHostView()
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: VirtualAppWindowPayload.activityType, VirtualAppWindowPayload.sceneGroupID))
    }

    private func initializeLogManager() {
        logManager.toggleLogging(appSettings.loggingEnabled)
    }

    private func initializeLiveActivitySupport() {
        if #available(iOS 16.1, *) {
            let authInfo = ActivityAuthorizationInfo()
            print("🎭 [App] Live Activity authorization status: \(authInfo.areActivitiesEnabled)")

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
