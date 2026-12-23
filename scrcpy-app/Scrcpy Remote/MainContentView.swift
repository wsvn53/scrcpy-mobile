//
//  ContentView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/5/24.
//

import SwiftUI
import UIKit

/// Invisible helper view that captures the enclosing UIWindowScene identifier so
/// each iPadOS multi-window instance binds scrcpy sessions strictly to its own scene.
private struct WindowSceneTrackerView: UIViewRepresentable {
    let onResolveScene: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = SceneObservingView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onWindowAttached = onResolveScene
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let scene = uiView.window?.windowScene {
            onResolveScene(scene)
        }
    }

    private final class SceneObservingView: UIView {
        var onWindowAttached: ((UIWindowScene) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene {
                onWindowAttached?(scene)
            }
        }
    }
}

struct MainContentView: View {
    @StateObject private var connectionManager = SessionConnectionManager.shared
    @ObservedObject private var discoveryService = ADBDiscoveryService.shared
    @ObservedObject private var multiWindowCoordinator = MultiWindowSceneCoordinator.shared
    @ObservedObject private var windowTracker = NativeVirtualAppWindowTracker.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var currentSceneID: String = UUID().uuidString
    @State private var pendingSceneSwitchRequest: (session: ScrcpySession, virtualDesktop: Bool, activeTitle: String)? = nil
    @State private var showSceneSwitchConfirmation: Bool = false
    @State private var isActiveWindowsSheetPresented: Bool = false

    @State private var selectedTab = 0
    @State private var isSettingsPresented = false
    @State private var isSessionCreatePresented = false
    @State private var isQRPairingPresented = false
    @State private var qrPairingInitialMode: ADBPairingEntryMode = .qrCode
    @State private var qrPairingPrefillHost: String = ""
    @State private var qrPairingPrefillPort: String = ""
    @State private var isNearbyDevicesPresented = false
    @State private var isNewActionPresented = false
    @State private var editingSession: ScrcpySession? = nil
    @State private var appLauncherSession: ScrcpySession? = nil
    @State private var isAppLauncherPushed: Bool = false
    @State private var savedSessions: [ScrcpySession] = []
    @State private var currentStatusMessage: String?
    @State private var isNavigationBarHidden: Bool = false
    @State private var userDismissedConnection: Bool = false
    @State private var showMigrationAlert: Bool = false
    @State private var legacyDeviceInfo: (host: String, port: String)?
    @EnvironmentObject var appSettings: AppSettings

    init(sessions: [ScrcpySession] = []) {
        self._savedSessions = State(initialValue: sessions)

        // On iOS 26+, let the native Liquid Glass navigation bar and floating tab bar
        // render with system glass materials rather than overriding with legacy blur.
        if #available(iOS 26.0, *) {
            // System default Liquid Glass bars
        } else if #available(iOS 15.0, *) {
            let appearance = UINavigationBarAppearance()
            appearance.configureWithDefaultBackground()
            appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
            appearance.shadowColor = UIColor.separator.withAlphaComponent(0.35)
            UINavigationBar.appearance().standardAppearance = appearance
            UINavigationBar.appearance().compactAppearance = appearance
            UINavigationBar.appearance().scrollEdgeAppearance = appearance

            let tabBarAppearance = UITabBarAppearance()
            tabBarAppearance.configureWithDefaultBackground()
            tabBarAppearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
            UITabBar.appearance().standardAppearance = tabBarAppearance
            UITabBar.appearance().scrollEdgeAppearance = tabBarAppearance
        }
    }

    func reloadSessions() {
        savedSessions = SessionManager.shared.loadSessions().map {
            ScrcpySession(sessionModel: $0)
        }
        print("Reloaded sessions:", savedSessions.count)
    }

    /// 连接到指定会话（带 iPadOS 多窗口安全隔离检查；DeX 虚拟桌面模式直接弹出 App 选择页）
    private func connectToSession(_ session: ScrcpySession, virtualDesktopOverride: Bool = false) {
        // Dismiss any active search keyboard before opening a session or app picker
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        if virtualDesktopOverride || (session.sessionModel.deviceType == .adb && session.sessionModel.adbOptions.startNewDisplay) {
            ScrcpyHaptics.lightImpact()
            appLauncherSession = session
            isAppLauncherPushed = true
            return
        }

        let decision = multiWindowCoordinator.evaluateLaunch(fromSceneID: currentSceneID)
        if case .confirmSwitchFromAnotherScene(let activeTitle) = decision,
           connectionManager.connectionStatus.isActive || connectionManager.isConnecting {
            pendingSceneSwitchRequest = (session, virtualDesktopOverride, activeTitle)
            showSceneSwitchConfirmation = true
            return
        }
        performConnectToSession(session, virtualDesktopOverride: virtualDesktopOverride)
    }

    private func performConnectToSession(_ session: ScrcpySession, virtualDesktopOverride: Bool = false) {
        print("Connecting to session:", session.title, "virtualDesktop:", virtualDesktopOverride)
        ScrcpyHaptics.mediumImpact()

        // 重置用户关闭标志，允许显示新的连接状态
        userDismissedConnection = false

        // 使用 SessionConnectionManager 进行连接，绑定到当前窗口 Scene
        SessionConnectionManager.shared.connectToSession(
            session.sessionModel,
            sceneID: currentSceneID,
            virtualDesktopOverride: virtualDesktopOverride,
            statusCallback: { status, message, isConnecting in
                DispatchQueue.main.async {
                    print("📝 [MainContentView] Status callback received - Status: \(status.description), Message: \(message ?? "nil"), IsConnecting: \(isConnecting)")
                    self.currentStatusMessage = message
                }

                switch status {
                case ScrcpyStatusSDLWindowCreated, ScrcpyStatusSDLWindowAppeared:
                    print("✅ Connected to session:", session.title)
                case ScrcpyStatusConnectingFailed:
                    print("❌ Failed to connect to session:", session.title)
                default:
                    print("🔄 Connection status update:", status.description)
                }
            },
            errorCallback: { title, message in
                print("❌ [MainContentView] Connection error: \(title) - \(message)")
            }
        )
    }

    // MARK: - Migration Methods

    private func checkForMigration() {
        DispatchQueue.main.async {
            if SessionManager.shared.shouldShowMigrationPrompt() {
                self.legacyDeviceInfo = SessionManager.shared.getLegacyDeviceInfo()
                self.showMigrationAlert = true
            }
        }
    }

    private func performMigration() {
        SessionManager.shared.performUserRequestedMigration()
        reloadSessions()
        showMigrationAlert = false
    }

    private func declineMigration() {
        SessionManager.shared.declineMigration()
        showMigrationAlert = false
    }

    // MARK: - Computed Properties

    /// 判断是否应该显示连接状态视图
    /// 注意：一旦进入 ScrcpyStatusSDLWindowCreated 或 ScrcpyStatusSDLWindowAppeared，
    /// 立即收起连接覆盖层，彻底避免 iPadOS 窗口化缩放时底层滞留「正在创建投屏窗口」；
    /// 且多窗口模式下仅在发起连接的 Scene 内显示遮罩，不干扰其他浏览窗口。
    private var shouldShowConnectionStatusView: Bool {
        guard !userDismissedConnection else {
            return false
        }

        if let activeScene = connectionManager.activeSceneID, activeScene != currentSceneID {
            return false
        }

        let status = connectionManager.connectionStatus
        if status == ScrcpyStatusSDLWindowCreated || status == ScrcpyStatusSDLWindowAppeared {
            return false
        }

        if status == ScrcpyStatusConnectingFailed {
            return currentStatusMessage != nil
        }

        if connectionManager.isConnecting {
            return true
        }

        if connectionManager.currentSession != nil {
            return status == ScrcpyStatusConnecting
                || status == ScrcpyStatusADBConnected
                || status == ScrcpyStatusSDLInited
                || status == ScrcpyStatusConnected
        }

        return false
    }

    @ViewBuilder
    private var tabContent: some View {
        TabView(selection: $selectedTab) {
            SessionsView(
                savedSessions: $savedSessions,
                onDeleteSession: { id in
                    print("Deleting session:", id)
                    if let deleted = SessionManager.shared.getSession(id: id) {
                        ADBDiscoveryService.shared.markSessionDeleted(deleted)
                    }
                    SessionManager.shared.deleteSession(id: id)
                    reloadSessions()
                },
                onDeleteSessions: { ids in
                    print("Batch deleting sessions:", ids.count)
                    for id in ids {
                        if let deleted = SessionManager.shared.getSession(id: id) {
                            ADBDiscoveryService.shared.markSessionDeleted(deleted)
                        }
                    }
                    SessionManager.shared.deleteSessions(ids: ids)
                    reloadSessions()
                },
                onReorderSessions: { orderedIds in
                    SessionManager.shared.reorderSessions(orderedIds: orderedIds)
                    reloadSessions()
                },
                onAssignGroup: { groupName, ids in
                    SessionManager.shared.assignGroup(groupName, to: ids)
                    reloadSessions()
                },
                onRenameGroup: { oldName, newName in
                    SessionManager.shared.renameGroup(from: oldName, to: newName)
                    reloadSessions()
                },
                onClearGroup: { groupName in
                    SessionManager.shared.clearGroup(groupName)
                    reloadSessions()
                },
                onConnectSession: { session in
                    connectToSession(session)
                },
                onConnectVirtualDesktop: { session in
                    // Do not spawn an empty desktop first — jump straight to the device's app picker
                    ScrcpyHaptics.lightImpact()
                    appLauncherSession = session
                    isAppLauncherPushed = true
                },
                onOpenAppLauncher: { session in
                    ScrcpyHaptics.lightImpact()
                    appLauncherSession = session
                    isAppLauncherPushed = true
                },
                onEditSession: { session in
                    print("Editing session:", session.title)
                    editingSession = session
                },
                onDuplicateSession: { duplicatedSession in
                    print("Duplicating session:", duplicatedSession.title)
                    SessionManager.shared.saveSession(duplicatedSession.sessionModel)
                    reloadSessions()
                },
                onCreateSession: {
                    isSessionCreatePresented = true
                },
                onQRPairing: {
                    openQRPairing(mode: .qrCode)
                },
                onOpenNearbyDevices: {
                    isNearbyDevicesPresented = true
                },
                onSaveDiscoveredDevice: { service in
                    _ = ADBDiscoveryService.shared.saveDiscoveredServiceToList(service)
                    reloadSessions()
                }
            )
            .tabItem {
                Label("Sessions", systemImage: "rectangle.stack.fill")
            }
            .tag(0)

            ActionsView(onCreateAction: {
                isNewActionPresented = true
            })
            .tabItem {
                Label("Actions", systemImage: "bolt.square.fill")
            }
            .tag(1)
        }
    }

    private func openQRPairing(mode: ADBPairingEntryMode = .qrCode, host: String = "", port: String = "") {
        qrPairingInitialMode = mode
        qrPairingPrefillHost = host
        qrPairingPrefillPort = port
        isQRPairingPresented = true
    }

    private func handleCancelConnection() {
        print("🚫 [MainContentView] User dismissed connection, restoring navigation bar")
        ScrcpyHaptics.lightImpact()
        userDismissedConnection = true

        withAnimation(.easeInOut(duration: 0.25)) {
            isNavigationBarHidden = false
        }
        currentStatusMessage = nil

        SessionConnectionManager.shared.disconnectCurrent()

        if connectionManager.connectionStatus == ScrcpyStatusConnectingFailed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                SessionConnectionManager.shared.clearCurrentSession()
            }
        }
    }

    var body: some View {
        ZStack {
            WindowSceneTrackerView { scene in
                let registeredID = multiWindowCoordinator.register(scene: scene)
                if currentSceneID != registeredID {
                    currentSceneID = registeredID
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)

            mainNavigationContent

            if shouldShowConnectionStatusView {
                ConnectionStatusView(
                    session: ScrcpySession(sessionModel: connectionManager.currentSession ?? ScrcpySessionModel()),
                    connectionStatus: connectionManager.connectionStatus,
                    statusMessage: currentStatusMessage,
                    onCancel: handleCancelConnection
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: shouldShowConnectionStatusView)
        .alert("Active Session in Another Window", isPresented: $showSceneSwitchConfirmation) {
            Button("Switch to This Window") {
                if let req = pendingSceneSwitchRequest {
                    pendingSceneSwitchRequest = nil
                    performConnectToSession(req.session, virtualDesktopOverride: req.virtualDesktop)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingSceneSwitchRequest = nil
            }
        } message: {
            Text(String(
                format: NSLocalizedString("Another window is currently streaming \"%@\". Because the scrcpy engine supports one active stream at a time, switching here will cleanly disconnect the other window first.", comment: "Multi-window switch streaming confirmation"),
                pendingSceneSwitchRequest?.activeTitle ?? ""
            ))
        }
    }

    @ViewBuilder
    private var mainNavigationContent: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                tabContent
                    .navigationTitle(
                        selectedTab == 0 ? LocalizedStringKey("Scrcpy Sessions") : LocalizedStringKey("Scrcpy Actions")
                    )
                    .navigationBarTitleDisplayMode(.large)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button(action: {
                                ScrcpyHaptics.lightImpact()
                                isSettingsPresented.toggle()
                            }) {
                                Image(systemName: "gearshape")
                                    .font(.body.weight(.medium))
                            }
                            .accessibilityLabel(Text("Settings"))
                            .disabled(connectionManager.isConnecting)
                        }
                        ToolbarItemGroup(placement: .navigationBarTrailing) {
                            if windowTracker.activeCount > 0 {
                                Button(action: {
                                    ScrcpyHaptics.lightImpact()
                                    isActiveWindowsSheetPresented = true
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "macwindow.on.rectangle")
                                            .font(.caption.weight(.semibold))
                                        Text("\(windowTracker.activeCount)")
                                            .font(.caption.weight(.bold).monospacedDigit())
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                                }
                                .accessibilityLabel(Text(String(format: NSLocalizedString("%d Active Windows", comment: "Active virtual windows count"), windowTracker.activeCount)))
                            }

                            if selectedTab == 0 {
                                Button(action: {
                                    ScrcpyHaptics.lightImpact()
                                    openQRPairing(mode: .qrCode)
                                }) {
                                    Image(systemName: "qrcode.viewfinder")
                                        .font(.body.weight(.medium))
                                }
                                .accessibilityLabel(Text("QR Code Pairing"))
                                .disabled(connectionManager.isConnecting)

                                Button(action: {
                                    ScrcpyHaptics.lightImpact()
                                    discoveryService.triggerManualFullScan()
                                    isNearbyDevicesPresented = true
                                }) {
                                    if discoveryService.isScanningLAN {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "antenna.radiowaves.left.and.right")
                                            .font(.body.weight(.medium))
                                    }
                                }
                                .accessibilityLabel(Text("Scan Nearby Devices"))
                                .disabled(connectionManager.isConnecting)
                            }

                            Button(action: {
                                ScrcpyHaptics.lightImpact()
                                if selectedTab == 0 {
                                    isSessionCreatePresented.toggle()
                                } else if selectedTab == 1 {
                                    isNewActionPresented.toggle()
                                }
                            }) {
                                Image(systemName: "plus")
                                    .font(.body.weight(.semibold))
                            }
                            .accessibilityLabel(selectedTab == 0 ? Text("Create Session") : Text("New Action"))
                            .disabled(connectionManager.isConnecting)
                        }
                    }
                    .navigationBarHidden(isNavigationBarHidden)
                    .sheet(isPresented: $isSettingsPresented) {
                        SettingsView()
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isActiveWindowsSheetPresented) {
                        ActiveVirtualWindowsSheet()
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isQRPairingPresented, onDismiss: {
                        reloadSessions()
                    }) {
                        ADBQRPairingView(
                            initialMode: qrPairingInitialMode,
                            prefilledHost: qrPairingPrefillHost,
                            prefilledPort: qrPairingPrefillPort,
                            onPairedAndConnect: { session in
                                reloadSessions()
                                connectToSession(session)
                            },
                            onPairingCompleted: { _ in
                                reloadSessions()
                            }
                        )
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isNearbyDevicesPresented, onDismiss: {
                        reloadSessions()
                    }) {
                        NearbyADBDevicesSheet(
                            onConnectSession: { session in
                                reloadSessions()
                                connectToSession(session)
                            },
                            onOpenQRPairing: { mode, host, port in
                                openQRPairing(mode: mode, host: host, port: port)
                            }
                        )
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isSessionCreatePresented, onDismiss: {
                        editingSession = nil
                        reloadSessions()
                    }) {
                        SessionCreateView()
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isNewActionPresented) {
                        NewActionView { action in
                            ActionManager.shared.saveAction(action)
                        }
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(item: $editingSession, onDismiss: {
                        editingSession = nil
                        reloadSessions()
                    }) { item in
                        SessionCreateView(sessionModel: item.sessionModel)
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    // Push inside root NavigationStack (NOT modal .sheet) so iPadOS native
                    // UIDragInteraction can drag Android app icons directly onto the desktop
                    // or Split View to spawn independent windows!
                    .navigationDestination(isPresented: $isAppLauncherPushed) {
                        if let item = appLauncherSession {
                            DeviceAppLauncherView(
                                sessionID: item.sessionModel.id,
                                host: item.sessionModel.hostReal,
                                port: item.sessionModel.port,
                                deviceDisplayName: item.title,
                                useTailscale: item.sessionModel.useTailscale,
                                mode: .multiWindowLauncher,
                                showsDoneButton: false,
                                onDismiss: {
                                    isAppLauncherPushed = false
                                    appLauncherSession = nil
                                }
                            )
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .startSchemeConnection)) { notification in
                        guard let session = notification.userInfo?["session"] as? ScrcpySessionModel else {
                            return
                        }
                        let scrcpySession = ScrcpySession(sessionModel: session)
                        connectToSession(scrcpySession)
                        selectedTab = 0
                    }
                    .onAppear {
                        if savedSessions.isEmpty {
                            reloadSessions()
                        }
                        checkForMigration()
                        discoveryService.startMonitoring(triggerLANScan: true)
                    }
                    .onChange(of: scenePhase) { newPhase in
                        switch newPhase {
                        case .active:
                            discoveryService.startMonitoring(triggerLANScan: false)
                        case .background:
                            discoveryService.stopMonitoring()
                        default:
                            break
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ScrcpySessionStoreChanged"))) { _ in
                        reloadSessions()
                    }
                    .onChange(of: connectionManager.isConnecting) { isConnecting in
                        if isConnecting {
                            isNavigationBarHidden = true
                        }
                        if !isConnecting && connectionManager.connectionStatus != ScrcpyStatusConnectingFailed {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                currentStatusMessage = nil
                            }
                        }
                    }
                    .onChange(of: connectionManager.connectionStatus) { newStatus in
                        switch newStatus {
                        case ScrcpyStatusSDLWindowCreated, ScrcpyStatusSDLWindowAppeared:
                            isNavigationBarHidden = false
                            userDismissedConnection = false
                            currentStatusMessage = nil
                        case ScrcpyStatusConnected:
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                currentStatusMessage = nil
                            }
                        case ScrcpyStatusConnectingFailed:
                            isNavigationBarHidden = true
                        case ScrcpyStatusDisconnected:
                            isNavigationBarHidden = false
                            userDismissedConnection = false
                            currentStatusMessage = nil
                        default:
                            break
                        }
                    }
                    .alert("Legacy Data Found", isPresented: $showMigrationAlert) {
                        Button("Migrate") {
                            performMigration()
                        }
                        Button("Skip", role: .cancel) {
                            declineMigration()
                        }
                    } message: {
                        if let deviceInfo = legacyDeviceInfo {
                            Text(String(
                                format: NSLocalizedString("We found device settings from the previous versions:\n\n📱 Device: %@:%@\n\nWould you like to migrate this device to the new app? A new ADB device will be created with your previous settings.", comment: "Legacy migration prompt with device info"),
                                deviceInfo.host,
                                deviceInfo.port
                            ))
                        } else {
                            Text("We found settings from the previous versions. Would you like to migrate them to the new version?")
                        }
                    }
            }
        } else {
            NavigationView {
                tabContent
                    .navigationBarTitle(
                        selectedTab == 0 ? LocalizedStringKey("Scrcpy Sessions") : LocalizedStringKey("Scrcpy Actions"),
                        displayMode: .inline
                    )
                    .navigationBarItems(
                        leading: Button(action: {
                            isSettingsPresented.toggle()
                        }) {
                            Image(systemName: "gearshape")
                        }.disabled(connectionManager.isConnecting),
                        trailing: HStack(spacing: 14) {
                            if selectedTab == 0 {
                                Button(action: {
                                    openQRPairing(mode: .qrCode)
                                }) {
                                    Image(systemName: "qrcode.viewfinder")
                                }.disabled(connectionManager.isConnecting)

                                Button(action: {
                                    discoveryService.triggerManualFullScan()
                                    isNearbyDevicesPresented = true
                                }) {
                                    Image(systemName: "antenna.radiowaves.left.and.right")
                                }.disabled(connectionManager.isConnecting)
                            }
                            Button(action: {
                                if selectedTab == 0 {
                                    isSessionCreatePresented.toggle()
                                } else if selectedTab == 1 {
                                    isNewActionPresented.toggle()
                                }
                            }) {
                                Image(systemName: "plus")
                            }.disabled(connectionManager.isConnecting)
                        }
                    )
                    .navigationBarHidden(isNavigationBarHidden)
                    .sheet(isPresented: $isSettingsPresented) {
                        SettingsView()
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isActiveWindowsSheetPresented) {
                        ActiveVirtualWindowsSheet()
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isQRPairingPresented, onDismiss: {
                        reloadSessions()
                    }) {
                        ADBQRPairingView(
                            initialMode: qrPairingInitialMode,
                            prefilledHost: qrPairingPrefillHost,
                            prefilledPort: qrPairingPrefillPort,
                            onPairedAndConnect: { session in
                                reloadSessions()
                                connectToSession(session)
                            },
                            onPairingCompleted: { _ in
                                reloadSessions()
                            }
                        )
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isNearbyDevicesPresented, onDismiss: {
                        reloadSessions()
                    }) {
                        NearbyADBDevicesSheet(
                            onConnectSession: { session in
                                reloadSessions()
                                connectToSession(session)
                            },
                            onOpenQRPairing: { mode, host, port in
                                openQRPairing(mode: mode, host: host, port: port)
                            }
                        )
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isSessionCreatePresented, onDismiss: {
                        editingSession = nil
                        reloadSessions()
                    }) {
                        SessionCreateView()
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(isPresented: $isNewActionPresented) {
                        NewActionView { action in
                            ActionManager.shared.saveAction(action)
                        }
                        .adaptiveIPadSheetSizing()
                    }
                    .sheet(item: $editingSession, onDismiss: {
                        editingSession = nil
                        reloadSessions()
                    }) { item in
                        SessionCreateView(sessionModel: item.sessionModel)
                            .environmentObject(appSettings)
                            .adaptiveIPadSheetSizing()
                    }
                    .sheet(item: $appLauncherSession) { item in
                        NavigationView {
                            DeviceAppLauncherView(
                                sessionID: item.sessionModel.id,
                                host: item.sessionModel.hostReal,
                                port: item.sessionModel.port,
                                deviceDisplayName: item.title,
                                useTailscale: item.sessionModel.useTailscale,
                                mode: .multiWindowLauncher,
                                showsDoneButton: true,
                                onDismiss: {
                                    appLauncherSession = nil
                                }
                            )
                        }
                        .navigationViewStyle(StackNavigationViewStyle())
                        .adaptiveIPadSheetSizing()
                    }
                    .onAppear {
                        if savedSessions.isEmpty {
                            reloadSessions()
                        }
                        checkForMigration()
                        discoveryService.startMonitoring(triggerLANScan: true)
                    }
                    .onChange(of: scenePhase) { newPhase in
                        switch newPhase {
                        case .active:
                            discoveryService.startMonitoring(triggerLANScan: false)
                        case .background:
                            discoveryService.stopMonitoring()
                        default:
                            break
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ScrcpySessionStoreChanged"))) { _ in
                        reloadSessions()
                    }
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
    }
}

#Preview {
    MainContentView(sessions: [
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "192.168.1.50", port: "5555", sessionName: "Work Phone")),
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "vnc://macbook-pro.local", port: "5900", sessionName: "Mac Studio"))
    ])
    .environmentObject(AppSettings())
}
