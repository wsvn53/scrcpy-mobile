//
//  DeviceAppLauncherView.swift
//  Scrcpy Remote
//
//  Modern iPadOS & iPhone Android App Launcher supporting:
//  - Real Android app icons fetched lazily via zero-APK-download remote ZIP range reads
//    and cached permanently on disk (`AndroidAppIconCache`).
//  - Real localized app labels via `scrcpy-server 4.0 list_apps=true`.
//  - Multi-user & Cloned / Dual Apps (`pm list users` -> user 0, user 999 clone, work profile)
//    with distinct clone badges and direct virtual-display launch (`am start --user <uid> --display <vdId>`).
//  - Customizable layout, grid density, sort order, and visibility from Settings
//    (`MultiWindowPreferencesStore`).
//  - Native UIKit `UIDragInteraction` (hosted outside modal sheets inside the main NavigationStack)
//    packaging `NSUserActivity` with `sessionIsRestrictedToDraggingApplication = false` so dragging
//    any app tile onto the iPadOS desktop / Split View / Stage Manager spawns a brand-new window!
//

import SwiftUI
import UIKit

public enum DeviceAppLauncherMode {
    /// Standard multi-window launcher: drag or tap opens an independent virtual app window.
    case multiWindowLauncher
    /// Switch the running app inside an already-open virtual app window.
    case switchInsideExistingWindow(onSelect: (RemoteAndroidApp, Bool) -> Void)
}

// MARK: - Native UIKit Multi-Window Drag + Tap + ContextMenu Wrapper

/// Bridges SwiftUI card content into a UIKit view with native `UIDragInteraction` +
/// `UIContextMenuInteraction` + `UITapGestureRecognizer` so iPadOS Stage Manager and
/// Freeform Windowing recognize `NSUserActivity` drags out of the window onto the desktop.
private struct NativeDraggableAppTileWrapper<Content: View>: UIViewRepresentable {
    let supportsDrag: Bool
    let payloadProvider: () -> VirtualAppWindowPayload
    let onTap: () -> Void
    let onOpenInNewWindow: () -> Void
    let onReopenInVirtualDisplay: () -> Void
    let onRenameApp: (() -> Void)?
    let onCopyPackageName: () -> Void
    let secondaryActionTitle: String?
    let onSecondaryAction: (() -> Void)?
    let content: Content

    init(
        supportsDrag: Bool,
        payloadProvider: @escaping () -> VirtualAppWindowPayload,
        onTap: @escaping () -> Void,
        onOpenInNewWindow: @escaping () -> Void,
        onReopenInVirtualDisplay: @escaping () -> Void,
        onRenameApp: (() -> Void)? = nil,
        onCopyPackageName: @escaping () -> Void,
        secondaryActionTitle: String? = nil,
        onSecondaryAction: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.supportsDrag = supportsDrag
        self.payloadProvider = payloadProvider
        self.onTap = onTap
        self.onOpenInNewWindow = onOpenInNewWindow
        self.onReopenInVirtualDisplay = onReopenInVirtualDisplay
        self.onRenameApp = onRenameApp
        self.onCopyPackageName = onCopyPackageName
        self.secondaryActionTitle = secondaryActionTitle
        self.onSecondaryAction = onSecondaryAction
        self.content = content()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> HostingContainerView {
        let container = HostingContainerView()
        container.backgroundColor = .clear
        container.clipsToBounds = true
        container.layer.cornerRadius = 16
        container.layer.cornerCurve = .continuous

        let hosting = UIHostingController(rootView: content)
        hosting.view.backgroundColor = .clear
        hosting.view.clipsToBounds = true
        if #available(iOS 16.4, *) {
            hosting.safeAreaRegions = []
        }
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        container.hostingController = hosting
        container.addSubview(hosting.view)

        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        container.addGestureRecognizer(tap)

        let contextMenu = UIContextMenuInteraction(delegate: context.coordinator)
        container.addInteraction(contextMenu)

        if supportsDrag {
            let drag = UIDragInteraction(delegate: context.coordinator)
            drag.isEnabled = true
            container.addInteraction(drag)
            container.dragInteraction = drag
        }

        return container
    }

    func updateUIView(_ uiView: HostingContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.hostingController?.rootView = content
        uiView.hostingController?.view.setNeedsLayout()
    }

    final class HostingContainerView: UIView {
        var hostingController: UIHostingController<Content>?
        var dragInteraction: UIDragInteraction?

        override func layoutSubviews() {
            super.layoutSubviews()
            hostingController?.view.frame = bounds
        }
    }

    final class Coordinator: NSObject, UIDragInteractionDelegate, UIContextMenuInteractionDelegate {
        var parent: NativeDraggableAppTileWrapper

        init(parent: NativeDraggableAppTileWrapper) {
            self.parent = parent
        }

        @objc func handleTap() {
            parent.onTap()
        }

        // MARK: UIDragInteractionDelegate (Native iPadOS Desktop / Stage Manager Window Spawning)

        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
            let freshPayload = parent.payloadProvider().withFreshWindowInstance()
            let activity = freshPayload.toUserActivity()
            let provider = NSItemProvider(object: activity)
            provider.suggestedName = freshPayload.displayAppTitle

            let item = UIDragItem(itemProvider: provider)
            item.localObject = freshPayload
            return [item]
        }

        func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
            // CRITICAL: returning false allows dragging the item outside the app window onto the
            // iPadOS desktop / Split View / Stage Manager to create a brand-new UIWindowScene.
            false
        }

        func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: UIDragSession) -> Bool {
            true
        }

        func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: UIDragSession) -> UITargetedDragPreview? {
            guard let view = interaction.view else { return nil }
            let params = UIDragPreviewParameters()
            params.backgroundColor = .clear
            params.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 16)
            return UITargetedDragPreview(view: view, parameters: params)
        }

        // MARK: UIContextMenuInteractionDelegate

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return UIMenu(children: []) }
                var actions: [UIMenuElement] = []

                if UIApplication.shared.supportsMultipleScenes {
                    actions.append(UIAction(
                        title: NSLocalizedString("Open in New Window", comment: "Context menu"),
                        image: UIImage(systemName: "macwindow.badge.plus")
                    ) { _ in
                        self.parent.onOpenInNewWindow()
                    })
                }

                if let secondaryTitle = self.parent.secondaryActionTitle,
                   let secondaryAction = self.parent.onSecondaryAction {
                    actions.append(UIAction(
                        title: secondaryTitle,
                        image: UIImage(systemName: "arrow.triangle.2.circlepath")
                    ) { _ in
                        secondaryAction()
                    })
                } else if !UIApplication.shared.supportsMultipleScenes {
                    actions.append(UIAction(
                        title: NSLocalizedString("Open in Virtual Window", comment: "Context menu"),
                        image: UIImage(systemName: "app.badge.checkmark")
                    ) { _ in
                        self.parent.onOpenInNewWindow()
                    })
                }

                actions.append(UIAction(
                    title: NSLocalizedString("Reopen in Virtual Display", comment: "Context menu"),
                    image: UIImage(systemName: "arrow.uturn.forward.square")
                ) { _ in
                    self.parent.onReopenInVirtualDisplay()
                })

                if let onRename = self.parent.onRenameApp {
                    actions.append(UIAction(
                        title: NSLocalizedString("Rename Display Label", comment: "Context menu"),
                        image: UIImage(systemName: "pencil")
                    ) { _ in
                        onRename()
                    })
                }

                let copyMenu = UIMenu(options: .displayInline, children: [
                    UIAction(
                        title: NSLocalizedString("Copy Package Name", comment: "Context menu"),
                        image: UIImage(systemName: "doc.on.clipboard")
                    ) { _ in
                        self.parent.onCopyPackageName()
                    }
                ])
                actions.append(copyMenu)

                return UIMenu(children: actions)
            }
        }
    }
}

// MARK: - Real Android App Icon View (with Clone Badge & Clean Fallback)

public struct RealAndroidAppIconView: View {
    public let app: RemoteAndroidApp
    public let serial: String
    public let size: CGFloat
    public let resolvedImage: UIImage?

    @ObservedObject private var iconCache = AndroidAppIconCache.shared

    public init(app: RemoteAndroidApp, serial: String, size: CGFloat, resolvedImage: UIImage? = nil) {
        self.app = app
        self.serial = serial
        self.size = size
        self.resolvedImage = resolvedImage
    }

    public var body: some View {
        let _ = iconCache.revision
        let cachedImage = resolvedImage ?? iconCache.cachedIcon(forPackage: app.packageName, userId: app.userId)
        let corner = size * 0.22

        ZStack(alignment: .bottomTrailing) {
            Group {
                if let uiImage = cachedImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: corner, style: .continuous)
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
                        )
                } else {
                    // Clean, honest letter-badge placeholder (never shows misleading generic
                    // chat/video symbols that look like misidentified app icons).
                    ZStack {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .fill(AppBadgeColorPalette.gradient(for: app.packageName))
                            .frame(width: size, height: size)
                        Text(String(app.displayName.prefix(1)).uppercased())
                            .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                    }
                }
            }
            .frame(width: size, height: size)

            // Distinct Dual-App / Work Profile badge overlay for non-primary userId
            if app.isClonedProfile {
                ZStack {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: max(18, size * 0.34), height: max(18, size * 0.34))
                        .overlay(
                            Circle()
                                .stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 2)
                        )
                    Image(systemName: "person.2.fill")
                        .font(.system(size: max(9, size * 0.16), weight: .bold))
                        .foregroundColor(.white)
                }
                .offset(x: 3, y: 3)
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            if cachedImage == nil {
                iconCache.requestIconIfNeeded(
                    packageName: app.packageName,
                    userId: app.userId,
                    serial: serial,
                    launcherActivity: app.launcherActivity
                )
            }
        }
    }
}

// MARK: - Persistent App List Cache (Stale-While-Revalidate for Instant Launcher Opening)

public struct CachedRemoteAppList: Codable, Equatable {
    public let apps: [RemoteAndroidApp]
    public let users: [AndroidUserProfile]
    public let updatedAt: Date
}

public final class RemoteAppListCacheStore {
    public static let shared = RemoteAppListCacheStore()
    public static let defaultTTL: TimeInterval = 300.0 // 5 minutes

    private let lock = NSLock()
    private var memoryCache: [String: CachedRemoteAppList] = [:]
    private let cacheDirectory: URL

    public init(cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = base.appendingPathComponent("AndroidAppLists", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    public static func cacheKey(sessionID: UUID, host: String, port: String) -> String {
        if let saved = SessionManager.shared.getSession(id: sessionID),
           let canonical = saved.effectiveCanonicalDeviceKey, !canonical.isEmpty {
            return canonical
        }
        return "\(host.lowercased()):\(port)"
    }

    private func fileURL(for key: String) -> URL {
        let safe = key.map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
        return cacheDirectory.appendingPathComponent("\(String(safe)).json")
    }

    public func load(forKey key: String) -> CachedRemoteAppList? {
        lock.lock()
        if let mem = memoryCache[key] {
            lock.unlock()
            return mem
        }
        lock.unlock()

        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CachedRemoteAppList.self, from: data),
              !decoded.apps.isEmpty else {
            return nil
        }
        lock.lock()
        memoryCache[key] = decoded
        lock.unlock()
        return decoded
    }

    public func save(apps: [RemoteAndroidApp], users: [AndroidUserProfile], forKey key: String, date: Date = Date()) {
        guard !apps.isEmpty else { return }
        let entry = CachedRemoteAppList(apps: apps, users: users, updatedAt: date)
        lock.lock()
        memoryCache[key] = entry
        lock.unlock()
        let url = fileURL(for: key)
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(entry) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    public func isFresh(_ entry: CachedRemoteAppList, ttl: TimeInterval = defaultTTL, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.updatedAt) < ttl
    }
}

// MARK: - DeviceAppLauncherView

public struct DeviceAppLauncherView: View {
    public let sessionID: UUID
    public let host: String
    public let port: String
    public let deviceDisplayName: String
    public let useTailscale: Bool
    public let mode: DeviceAppLauncherMode
    public let showsDoneButton: Bool
    public let onDismiss: () -> Void

    @ObservedObject private var windowTracker = NativeVirtualAppWindowTracker.shared
    @ObservedObject private var prefs = MultiWindowPreferencesStore.shared
    @ObservedObject private var iconCache = AndroidAppIconCache.shared

    @State private var apps: [RemoteAndroidApp] = []
    @State private var detectedUsers: [AndroidUserProfile] = []
    @State private var resolvedSerial: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var searchText: String = ""
    @State private var showSystemApps: Bool = MultiWindowPreferencesStore.shared.showSystemAppsByDefault
    @State private var forceReopenInVirtualDisplay: Bool = true
    @State private var inlinePresentedPayload: VirtualAppWindowPayload? = nil
    @State private var recentPackages: [String] = RemoteAppLaunchService.shared.recentPackages
    @State private var showLauncherSettingsSheet: Bool = false
    @State private var showActiveWindowsSheet: Bool = false
    @State private var loadGeneration: UInt64 = 0
    @State private var renamingApp: RemoteAndroidApp? = nil
    @State private var renameDraftText: String = ""
    @AppStorage("launcher.dragTipDismissed") private var dragTipDismissed: Bool = false
    private let demoApps: [RemoteAndroidApp]?
    private let demoRecentPackages: [String]?

    private var supportsMultiWindow: Bool {
        UIApplication.shared.supportsMultipleScenes
    }

    private var isSwitchMode: Bool {
        if case .switchInsideExistingWindow = mode { return true }
        return false
    }

    private var activeSerial: String {
        resolvedSerial.isEmpty ? "\(host):\(port)" : resolvedSerial
    }

    private var resolvedAppsWithAliases: [RemoteAndroidApp] {
        apps.map { app in
            if let alias = prefs.customAlias(forAppID: app.id) {
                return RemoteAndroidApp(
                    packageName: app.packageName,
                    displayName: alias,
                    isSystemApp: app.isSystemApp,
                    userId: app.userId,
                    userLabel: app.userLabel,
                    launcherActivity: app.launcherActivity
                )
            }
            return app
        }
    }

    private var filteredApps: [RemoteAndroidApp] {
        RemoteAppListParser.filter(
            apps: resolvedAppsWithAliases,
            query: searchText,
            includeSystemApps: showSystemApps,
            recentPackageNames: recentPackages,
            includeClonedUsers: prefs.showClonedUsers,
            sortOrder: prefs.launcherSortOrder
        )
    }

    private var clonedApps: [RemoteAndroidApp] {
        resolvedAppsWithAliases.filter { $0.isClonedProfile && (showSystemApps || !$0.isSystemApp) }
    }

    private var recentApps: [RemoteAndroidApp] {
        var lookup: [String: RemoteAndroidApp] = [:]
        for app in resolvedAppsWithAliases {
            lookup[app.id] = app
            if app.userId == 0 {
                lookup[app.packageName] = app
            }
        }
        return recentPackages.compactMap { lookup[$0] }
    }

    private var clonedAppCount: Int {
        clonedApps.count
    }

    public init(
        sessionID: UUID,
        host: String,
        port: String,
        deviceDisplayName: String,
        useTailscale: Bool = false,
        mode: DeviceAppLauncherMode = .multiWindowLauncher,
        showsDoneButton: Bool = false,
        onDismiss: @escaping () -> Void = {},
        demoApps: [RemoteAndroidApp]? = nil,
        demoRecentPackages: [String]? = nil
    ) {
        self.sessionID = sessionID
        self.host = host
        self.port = port
        self.deviceDisplayName = deviceDisplayName
        self.useTailscale = useTailscale
        self.mode = mode
        self.showsDoneButton = showsDoneButton
        self.onDismiss = onDismiss
        self.demoApps = demoApps
        self.demoRecentPackages = demoRecentPackages
    }

    public var body: some View {
        Group {
            if isLoading && apps.isEmpty {
                loadingStateView
            } else if let error = errorMessage, apps.isEmpty {
                errorStateView(error)
            } else {
                contentScrollView
            }
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .searchable(text: $searchText, prompt: Text("Search app name or package"))
        .navigationTitle(isSwitchMode ? Text("Switch App") : Text(deviceDisplayName.isEmpty ? NSLocalizedString("Android Apps", comment: "Android apps title") : deviceDisplayName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    ScrcpyHaptics.lightImpact()
                    AndroidAppIconCache.shared.resetTransientFailures()
                    loadApps(forceRefresh: true)
                } label: {
                    if isLoading && !apps.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isLoading)
                .accessibilityLabel(Text("Refresh Apps"))

                Button {
                    ScrcpyHaptics.lightImpact()
                    showLauncherSettingsSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel(Text("App List & Floating Controls Settings"))

                if showsDoneButton {
                    Button("Done") {
                        onDismiss()
                    }
                    .font(.headline)
                }
            }
        }
        .onAppear {
            if let demoApps {
                self.apps = demoApps
                self.recentPackages = demoRecentPackages ?? []
                self.isLoading = false
                return
            }
            recentPackages = RemoteAppLaunchService.shared.recentPackages
            showSystemApps = prefs.showSystemAppsByDefault
            if apps.isEmpty {
                loadApps(forceRefresh: false)
            }
        }
        .onChange(of: prefs.showSystemAppsByDefault) { newValue in
            showSystemApps = newValue
        }
        .onChange(of: prefs.iconSourceMode) { _ in
            loadApps(forceRefresh: true)
        }
        .onChange(of: showSystemApps) { newValue in
            if newValue && !apps.isEmpty {
                loadApps(forceRefresh: true)
            }
        }
        .onChange(of: prefs.selectedIconPackPackage) { _ in
            if prefs.iconSourceMode == .customIconPack {
                loadApps(forceRefresh: true)
            }
        }
        .alert("Rename Display Label", isPresented: Binding(
            get: { renamingApp != nil },
            set: { if !$0 { renamingApp = nil } }
        )) {
            TextField("Custom name (e.g. WeChat Main)", text: $renameDraftText)
            Button("Save") {
                if let app = renamingApp {
                    prefs.setCustomAlias(renameDraftText, forAppID: app.id)
                }
                renamingApp = nil
            }
            Button("Reset", role: .destructive) {
                if let app = renamingApp {
                    prefs.setCustomAlias(nil, forAppID: app.id)
                }
                renamingApp = nil
            }
            Button("Cancel", role: .cancel) {
                renamingApp = nil
            }
        } message: {
            Text("Set a custom display name for this app or cloned profile on this iPad/iPhone.")
        }
        .sheet(isPresented: $showLauncherSettingsSheet) {
            NavigationView {
                MultiWindowAndLauncherSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                showLauncherSettingsSheet = false
                            }
                        }
                    }
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
        .sheet(isPresented: $showActiveWindowsSheet) {
            ActiveVirtualWindowsSheet()
                .adaptiveIPadSheetSizing()
        }
        .fullScreenCover(item: $inlinePresentedPayload) { payload in
            NativeVirtualAppWindowView(
                payload: payload,
                isDedicatedWindowScene: false,
                onDismissInline: {
                    inlinePresentedPayload = nil
                }
            )
            .id(payload.windowInstanceID)
        }
    }

    // MARK: - Main Scroll Content

    private var contentScrollView: some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let minTileWidth = max(108, prefs.launcherGridDensity.idealTileWidth(isPad: isPad))
        let adaptiveColumns = [GridItem(.adaptive(minimum: minTileWidth, maximum: minTileWidth + 48), spacing: 14, alignment: .top)]

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !isSwitchMode && demoApps == nil {
                    DeviceControlCenterBar(serial: activeSerial) { pkg, appName in
                        let target = resolvedAppsWithAliases.first(where: { $0.packageName == pkg && $0.userId == 0 })
                            ?? RemoteAndroidApp(packageName: pkg, displayName: appName, isSystemApp: false)
                        openInNewWindow(target, forceStop: forceReopenInVirtualDisplay)
                    }
                }

                if supportsMultiWindow && !isSwitchMode && !dragTipDismissed {
                    multiWindowDragTipBanner
                }

                compactControlsBar

                if !clonedApps.isEmpty && prefs.showClonedUsers && searchText.isEmpty {
                    clonedAppsSection
                }

                if !recentApps.isEmpty && searchText.isEmpty && prefs.launcherSortOrder == .recentFirst {
                    recentAppsSection
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text(String(format: NSLocalizedString("Android Apps (%d)", comment: "App count header"), filteredApps.count))
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.secondary)
                            .textCase(.uppercase)

                        if clonedAppCount > 0 && prefs.showClonedUsers {
                            Text(String(format: NSLocalizedString("%d Cloned", comment: "Cloned app count badge"), clonedAppCount))
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }

                        if let packName = iconCache.activeIconPackName {
                            Label(packName, systemImage: "paintbrush.pointed.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.purple)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.purple.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                        }

                        Spacer()

                        if windowTracker.activeCount > 0 && !isSwitchMode {
                            Button {
                                ScrcpyHaptics.lightImpact()
                                showActiveWindowsSheet = true
                            } label: {
                                Label(
                                    String(format: NSLocalizedString("%d Active Windows", comment: "Active virtual windows count"), windowTracker.activeCount),
                                    systemImage: "macwindow.on.rectangle"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)

                    if filteredApps.isEmpty {
                        Text("No matching apps found")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 32)
                    } else if prefs.launcherLayoutStyle == .grid {
                        LazyVGrid(columns: adaptiveColumns, spacing: 14) {
                            ForEach(filteredApps) { app in
                                appGridTile(app)
                            }
                        }
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(filteredApps) { app in
                                appListRow(app)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    private var multiWindowDragTipBanner: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 34, height: 34)
                Image(systemName: "hand.draw.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Drag Apps to iPad Desktop")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Text("Long-press and drag any app icon onto the iPad desktop or side to open an independent window.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    dragTipDismissed = true
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    private var compactControlsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Button {
                    ScrcpyHaptics.selectionChanged()
                    forceReopenInVirtualDisplay.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: forceReopenInVirtualDisplay ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(forceReopenInVirtualDisplay ? .accentColor : .secondary)
                        Text("Reopen in Virtual Display")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(forceReopenInVirtualDisplay ? Color.accentColor.opacity(0.14) : Color(UIColor.secondarySystemGroupedBackground))
                    )
                    .overlay(
                        Capsule()
                            .stroke(forceReopenInVirtualDisplay ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    ScrcpyHaptics.selectionChanged()
                    showSystemApps.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showSystemApps ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(showSystemApps ? .accentColor : .secondary)
                        Text("Show System Apps")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(showSystemApps ? Color.accentColor.opacity(0.14) : Color(UIColor.secondarySystemGroupedBackground))
                    )
                    .overlay(
                        Capsule()
                            .stroke(showSystemApps ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)
        }
    }

    private var clonedAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.orange)
                Text("Cloned / Dual Apps")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
            }
            .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(clonedApps) { app in
                        appStripTile(app)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
        }
    }

    private var recentAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recently Opened")
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(recentApps.prefix(10)) { app in
                        appStripTile(app)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Clean Horizontal Strip Tile (Zero Overlap, Crisp Badge, Single-Line Title)

    private func appStripTile(_ app: RemoteAndroidApp) -> some View {
        let _ = iconCache.revision
        let resolvedImg = iconCache.cachedIcon(forPackage: app.packageName, userId: app.userId)
        let cardWidth: CGFloat = 108
        let cardHeight: CGFloat = 114

        let visualContent = VStack(spacing: 7) {
            RealAndroidAppIconView(app: app, serial: activeSerial, size: 50, resolvedImage: resolvedImg)

            Text(app.displayName)
                .font(.caption.weight(.semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)

            if app.isClonedProfile {
                Text(app.userLabel ?? NSLocalizedString("Clone", comment: "Clone badge"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.orange)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(width: cardWidth, height: cardHeight, alignment: .center)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )

        return NativeDraggableAppTileWrapper(
            supportsDrag: supportsMultiWindow && !isSwitchMode,
            payloadProvider: { makePayload(for: app) },
            onTap: { handleAppAction(app) },
            onOpenInNewWindow: { openInNewWindow(app, forceStop: forceReopenInVirtualDisplay) },
            onReopenInVirtualDisplay: { openInNewWindow(app, forceStop: true) },
            onRenameApp: {
                renameDraftText = app.displayName
                renamingApp = app
            },
            onCopyPackageName: { UIPasteboard.general.string = app.packageName },
            secondaryActionTitle: isSwitchMode ? NSLocalizedString("Switch in This Window", comment: "Switch app") : nil,
            onSecondaryAction: isSwitchMode ? { handleAppAction(app) } : nil
        ) {
            visualContent
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Draggable Grid Tile & List Row (Native UIKit UIDragInteraction)

    private func appGridTile(_ app: RemoteAndroidApp) -> some View {
        let _ = iconCache.revision
        let resolvedImg = iconCache.cachedIcon(forPackage: app.packageName, userId: app.userId)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let iconSide = prefs.launcherGridDensity.iconSize(isPad: isPad)
        let showPkg = prefs.showPackageSubtitle
        let cardHeight: CGFloat = iconSide + (showPkg ? 66 : 52)

        let visualContent = VStack(spacing: 7) {
            RealAndroidAppIconView(app: app, serial: activeSerial, size: iconSide, resolvedImage: resolvedImg)

            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Text(app.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if app.isClonedProfile {
                    Text(app.userLabel ?? NSLocalizedString("Clone", comment: "Clone badge"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                } else if showPkg {
                    Text(app.packageName)
                        .font(.system(size: 9).monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )

        return NativeDraggableAppTileWrapper(
            supportsDrag: supportsMultiWindow && !isSwitchMode,
            payloadProvider: { makePayload(for: app) },
            onTap: { handleAppAction(app) },
            onOpenInNewWindow: { openInNewWindow(app, forceStop: forceReopenInVirtualDisplay) },
            onReopenInVirtualDisplay: { openInNewWindow(app, forceStop: true) },
            onRenameApp: {
                renameDraftText = app.displayName
                renamingApp = app
            },
            onCopyPackageName: { UIPasteboard.general.string = app.packageName },
            secondaryActionTitle: isSwitchMode ? NSLocalizedString("Switch in This Window", comment: "Switch app") : nil,
            onSecondaryAction: isSwitchMode ? { handleAppAction(app) } : nil
        ) {
            visualContent
        }
        .frame(height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func appListRow(_ app: RemoteAndroidApp) -> some View {
        let _ = iconCache.revision
        let resolvedImg = iconCache.cachedIcon(forPackage: app.packageName, userId: app.userId)
        let visualContent = HStack(spacing: 12) {
            RealAndroidAppIconView(app: app, serial: activeSerial, size: 42, resolvedImage: resolvedImg)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.displayName)
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    if app.isClonedProfile {
                        Text(app.userLabel ?? NSLocalizedString("Clone", comment: "Clone badge"))
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                    }
                }

                if prefs.showPackageSubtitle {
                    Text(app.isClonedProfile ? "\(app.packageName) · user \(app.userId)" : app.packageName)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if supportsMultiWindow && !isSwitchMode {
                Image(systemName: "macwindow.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
            } else {
                Image(systemName: "arrow.up.forward.app")
                    .font(.subheadline)
                    .foregroundColor(.accentColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )

        return NativeDraggableAppTileWrapper(
            supportsDrag: supportsMultiWindow && !isSwitchMode,
            payloadProvider: { makePayload(for: app) },
            onTap: { handleAppAction(app) },
            onOpenInNewWindow: { openInNewWindow(app, forceStop: forceReopenInVirtualDisplay) },
            onReopenInVirtualDisplay: { openInNewWindow(app, forceStop: true) },
            onRenameApp: {
                renameDraftText = app.displayName
                renamingApp = app
            },
            onCopyPackageName: { UIPasteboard.general.string = app.packageName },
            secondaryActionTitle: isSwitchMode ? NSLocalizedString("Switch in This Window", comment: "Switch app") : nil,
            onSecondaryAction: isSwitchMode ? { handleAppAction(app) } : nil
        ) {
            visualContent
        }
        .frame(height: prefs.showPackageSubtitle ? 64 : 58)
    }

    // MARK: - Loading & Error States

    private var loadingStateView: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("Loading installed apps...")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorStateView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "apps.iphone.badge.plus")
                .font(.system(size: 38, weight: .medium))
                .foregroundColor(.orange)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button {
                loadApps(forceRefresh: true)
            } label: {
                Label("Retry", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions & Multi-User + Real Labels + APK Path Discovery

    private func makePayload(for app: RemoteAndroidApp, forceStop: Bool? = nil) -> VirtualAppWindowPayload {
        VirtualAppWindowPayload(
            sessionID: sessionID,
            host: host,
            port: port,
            packageName: app.packageName,
            appLabel: app.displayName,
            deviceDisplayName: deviceDisplayName,
            useTailscale: useTailscale,
            forceStopBeforeStart: forceStop ?? forceReopenInVirtualDisplay,
            userId: app.userId,
            userLabel: app.userLabel,
            launcherActivity: app.launcherActivity
        )
    }

    private func handleAppAction(_ app: RemoteAndroidApp) {
        ScrcpyHaptics.mediumImpact()
        RemoteAppLaunchService.shared.recordRecent(packageName: app.id)
        recentPackages = RemoteAppLaunchService.shared.recentPackages

        switch mode {
        case .switchInsideExistingWindow(let onSelect):
            onSelect(app, forceReopenInVirtualDisplay)
        case .multiWindowLauncher:
            openInNewWindow(app, forceStop: forceReopenInVirtualDisplay)
        }
    }

    private func openInNewWindow(_ app: RemoteAndroidApp, forceStop: Bool) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        let payload = makePayload(for: app, forceStop: forceStop)
        RemoteAppLaunchService.shared.recordRecent(packageName: app.id)
        recentPackages = RemoteAppLaunchService.shared.recentPackages

        MultiWindowVirtualAppOpener.open(payload: payload) { fallbackPayload in
            inlinePresentedPayload = fallbackPayload
        }
    }

    private func loadApps(forceRefresh: Bool) {
        loadGeneration &+= 1
        let activeLoadGen = loadGeneration
        let cacheKey = RemoteAppListCacheStore.cacheKey(sessionID: sessionID, host: host, port: port)

        // Instant Stale-While-Revalidate: render cached list & disk icons at 0ms.
        if let cached = RemoteAppListCacheStore.shared.load(forKey: cacheKey), !cached.apps.isEmpty {
            if apps.isEmpty {
                detectedUsers = cached.users
                apps = cached.apps
                errorMessage = nil
            }
            if !forceRefresh && RemoteAppListCacheStore.shared.isFresh(cached) {
                isLoading = false
                if resolvedSerial.isEmpty {
                    resolvedSerial = "\(host):\(port)"
                }
                return
            }
        }

        isLoading = true
        errorMessage = nil

        let capturedSessionID = sessionID
        let capturedHost = host
        let capturedPort = port
        let capturedTailscale = useTailscale
        let capturedShowSystemApps = showSystemApps

        Task {
            var effectiveSerial = "\(capturedHost):\(capturedPort)"
            if capturedTailscale,
               let saved = SessionManager.shared.getSession(id: capturedSessionID),
               let netInfo = await SessionNetworking.shared.getConnectionInfo(for: saved) {
                effectiveSerial = "\(netInfo.host):\(netInfo.port)"
            }
            guard await MainActor.run(body: { activeLoadGen == self.loadGeneration }) else { return }
            await MainActor.run {
                self.resolvedSerial = effectiveSerial
            }

            if forceRefresh {
                AndroidCompanionBridge.shared.resetFailureBackoff(for: effectiveSerial)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let adb = ADBClient.shared()
                guard adb.ensureADBLaunched() else {
                    DispatchQueue.main.async {
                        guard activeLoadGen == self.loadGeneration else { return }
                        self.isLoading = false
                        self.errorMessage = NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error")
                    }
                    return
                }
                let listenPort = Int(adb.listenPort)

                // Fast reachability check via independent TCP socket; connect only if needed
                var connected = false
                if let probe = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.5) {
                    defer { probe.close() }
                    if (try? probe.switchTransport(serial: effectiveSerial)) != nil {
                        connected = true
                    }
                }
                if !connected {
                    var rc: Int32 = -1
                    _ = adb.executeADBCommand(["connect", effectiveSerial], returnCode: &rc)
                }

                // PRIMARY PATH (Android-Dex Feature Hub APK Architecture):
                // Auto-install/start our lightweight open-source Companion APK (`com.scrcpy.remote.companion`, 28 KB)
                // running in a real Android Application context (authentic OEM theme icons + LauncherApps clone labels).
                let cloneHintOut = Self.runShellQuery(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    command: "pm list packages -3 --user 999 2>/dev/null; settings get secure clone_app_list 2>/dev/null",
                    timeoutSeconds: 2.5
                )
                let extraCloneHints = Array(
                    RemoteAppListParser.parsePackageList(cloneHintOut)
                        .union(RemoteAppListParser.parseCloneAppListSetting(cloneHintOut))
                )

                if let companionResult = AndroidCompanionBridge.shared.fetchAppsAndProfiles(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    extraClones: extraCloneHints
                ), !companionResult.apps.isEmpty {
                    RemoteAppListCacheStore.shared.save(apps: companionResult.apps, users: companionResult.users, forKey: cacheKey)
                    let includeSys = capturedShowSystemApps || MultiWindowPreferencesStore.shared.showSystemAppsByDefault
                    DispatchQueue.main.async {
                        guard activeLoadGen == self.loadGeneration else { return }
                        self.isLoading = false
                        self.detectedUsers = companionResult.users
                        self.apps = companionResult.apps
                        self.errorMessage = nil
                    }

                    AndroidAppIconCache.shared.startHelperIconStream(
                        serial: effectiveSerial,
                        listenPort: listenPort,
                        discoveredPacks: companionResult.iconPacks,
                        detectedActivePack: companionResult.activeIconPack,
                        includeSystemApps: includeSys,
                        useCompanionAPK: true,
                        extraClones: extraCloneHints
                    )
                    return
                }

                // SECONDARY PATH (Zero-install DEX Helper via `app_process` if phone blocked USB APK install):
                if let helperResult = AndroidAppHelperBridge.shared.fetchAppsAndProfiles(
                    serial: effectiveSerial,
                    listenPort: listenPort
                ), !helperResult.apps.isEmpty {
                    RemoteAppListCacheStore.shared.save(apps: helperResult.apps, users: helperResult.users, forKey: cacheKey)
                    let includeSys = capturedShowSystemApps || MultiWindowPreferencesStore.shared.showSystemAppsByDefault
                    DispatchQueue.main.async {
                        guard activeLoadGen == self.loadGeneration else { return }
                        self.isLoading = false
                        self.detectedUsers = helperResult.users
                        self.apps = helperResult.apps
                        self.errorMessage = nil
                    }

                    AndroidAppIconCache.shared.startHelperIconStream(
                        serial: effectiveSerial,
                        listenPort: listenPort,
                        discoveredPacks: helperResult.iconPacks,
                        detectedActivePack: helperResult.activeIconPack,
                        includeSystemApps: includeSys,
                        useCompanionAPK: false
                    )
                    return
                } else {
                    let compNote = AndroidCompanionBridge.shared.lastStatusNote
                    let dexNote = AndroidAppHelperBridge.shared.lastDiagnosticError
                    let combined = [compNote, dexNote].filter { !$0.isEmpty }.joined(separator: " | ")
                    if !combined.isEmpty {
                        AndroidAppIconCache.shared.updateHelperDiagnostic(combined)
                    }
                }

                // FALLBACK PATH (if an unusual OEM blocks `app_process`):
                // 1. Discover ALL Android users via `pm list users` + `dumpsys user`
                let usersOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "pm list users 2>/dev/null")
                let dumpsysUsersOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "dumpsys user 2>/dev/null | grep -E 'UserInfo\\{'")
                var users = RemoteAppListParser.parseUsers(pmListUsersOutput: usersOut, dumpsysUserOutput: dumpsysUsersOut)

                // 2. Fetch ColorOS/OEM clone allowlist & custom cloned app names (e.g. "微信 大号")
                let cloneSettingOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "settings get secure clone_app_list 2>/dev/null")
                let colorOSClonePackages = RemoteAppListParser.parseCloneAppListSetting(cloneSettingOut)

                let cloneAliasesOut = Self.runShellQuery(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    command: "(settings list system 2>/dev/null; settings list secure 2>/dev/null; settings list global 2>/dev/null) | grep -iE 'multi.?app|clone|dual|rename|oplus_multi' | head -n 80"
                )
                let dumpsysMultiAppOut = Self.runShellQuery(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    command: "dumpsys oplus_multi_app 2>/dev/null; dumpsys oplus_multiapp 2>/dev/null; dumpsys multiapp 2>/dev/null; content query --uri content://com.oplus.multiapp.provider/multiapp 2>/dev/null | head -n 50"
                )
                let clonedCustomNames = RemoteAppListParser.parseClonedAppCustomNames(from: cloneAliasesOut + "\n" + dumpsysMultiAppOut)

                // 3. Actively probe common OEM dual-app / work-profile user IDs even if hidden from `pm list users`
                let existingUserIDs = Set(users.map(\.userId))
                let commonOEMCloneUserIDs = [999, 10, 11, 12, 95, 128]
                for candidateUID in commonOEMCloneUserIDs where !existingUserIDs.contains(candidateUID) {
                    let probeOut = Self.runShellQuery(
                        serial: effectiveSerial,
                        listenPort: listenPort,
                        command: "pm list packages --user \(candidateUID) 2>/dev/null | head -n 5",
                        timeoutSeconds: 2.5
                    )
                    let probed = RemoteAppListParser.parsePackageList(probeOut)
                    if !probed.isEmpty || (candidateUID == 999 && !colorOSClonePackages.isEmpty) {
                        let fallbackName = (candidateUID == 999) ? "MultiApp" : "User \(candidateUID)"
                        users.append(AndroidUserProfile(userId: candidateUID, name: fallbackName))
                    }
                }
                users.sort { $0.userId < $1.userId }

                // 4. Fetch APK paths in one shot so real icon extraction skips per-app `pm path` roundtrips
                let pathsOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "pm list packages -f 2>/dev/null")
                let apkPathMap = RemoteAppListParser.parsePackageAPKPaths(pathsOut)
                AndroidAppIconCache.shared.registerAPKPaths(apkPathMap, forSerial: effectiveSerial)

                // 5. Query true localized app names via scrcpy-server `list_apps=true`
                var localizedLabels: [String: String] = [:]
                if (try? NativeScrcpyServerDeployer.shared.ensureDeviceReadyAndServerDeployed(serial: effectiveSerial, listenPort: listenPort)) != nil {
                    let listAppsCmd = "CLASSPATH=\(ScrcpyV4ServerLaunchConfig.deviceJarPath) app_process / com.genymobile.scrcpy.Server \(ScrcpyV4ServerLaunchConfig.serverVersion) list_apps=true cleanup=false 2>/dev/null"
                    let listAppsOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: listAppsCmd, timeoutSeconds: 8.0)
                    localizedLabels = RemoteAppListParser.parseScrcpyListAppsLabels(listAppsOut)
                }

                // 5.5 Discover installed third-party Android icon packs and build active appfilter.xml index
                AndroidAppIconCache.shared.discoverAndLoadIconPacks(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    localizedLabels: localizedLabels,
                    apkPathMap: apkPathMap
                )

                // 6. Query primary user 0 first so we know the authoritative third-party package set & launcher activities
                var allApps: [RemoteAndroidApp] = []
                var primaryThirdPartyPackages = Set<String>()
                var primaryLauncherActivities: [String: String] = [:]

                for user in users {
                    let launcherCmd = "cmd package query-activities --brief --user \(user.userId) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null"
                    let thirdPartyCmd = "pm list packages -3 --user \(user.userId) 2>/dev/null"
                    let launcherOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: launcherCmd)
                    let thirdPartyOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: thirdPartyCmd)

                    var extraClonedPkgs = Set<String>()
                    if user.userId == 0 {
                        primaryThirdPartyPackages = RemoteAppListParser.parsePackageList(thirdPartyOut)
                    } else {
                        // On ColorOS / OnePlus (user 999), `pm list packages -3 --user 999` or `query-activities --user 999`
                        // can be partially filtered. Intersecting `pm list packages --user <uid>` with user 0's third-party
                        // packages + ColorOS `clone_app_list` guarantees 100% cloned-app discovery with zero system noise!
                        let allUserPkgsOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "pm list packages --user \(user.userId) 2>/dev/null")
                        let allUserPkgs = RemoteAppListParser.parsePackageList(allUserPkgsOut)
                        let intersectedThirdParty = allUserPkgs.intersection(primaryThirdPartyPackages)
                        extraClonedPkgs.formUnion(intersectedThirdParty)

                        if user.userId == 999 {
                            extraClonedPkgs.formUnion(colorOSClonePackages)
                            extraClonedPkgs.formUnion(clonedCustomNames.keys)
                        }

                        let userPathsOut = Self.runShellQuery(serial: effectiveSerial, listenPort: listenPort, command: "pm list packages -f --user \(user.userId) 2>/dev/null")
                        let userPaths = RemoteAppListParser.parsePackageAPKPaths(userPathsOut)
                        if !userPaths.isEmpty {
                            AndroidAppIconCache.shared.registerAPKPaths(userPaths, forSerial: effectiveSerial)
                        }
                    }

                    var parsedUserApps = RemoteAppListParser.parse(
                        launcherActivitiesOutput: launcherOut,
                        thirdPartyPackagesOutput: thirdPartyOut,
                        userId: user.userId,
                        userLabel: user.localizedBadgeName,
                        localizedLabels: localizedLabels,
                        extraKnownPackages: extraClonedPkgs,
                        clonedCustomNames: clonedCustomNames
                    )

                    if user.userId == 0 {
                        for app in parsedUserApps {
                            if let act = app.launcherActivity, !act.isEmpty {
                                primaryLauncherActivities[app.packageName] = act
                            }
                        }
                    } else {
                        // Inherit known main launcher activity from user 0 when OEM restricted `query-activities --user <uid>`
                        parsedUserApps = parsedUserApps.map { app in
                            if app.launcherActivity == nil, let inherited = primaryLauncherActivities[app.packageName] {
                                return RemoteAndroidApp(
                                    packageName: app.packageName,
                                    displayName: app.displayName,
                                    isSystemApp: app.isSystemApp,
                                    userId: app.userId,
                                    userLabel: app.userLabel,
                                    launcherActivity: inherited
                                )
                            }
                            return app
                        }
                    }

                    allApps.append(contentsOf: parsedUserApps)
                }

                DispatchQueue.main.async {
                    guard activeLoadGen == self.loadGeneration else { return }
                    self.isLoading = false
                    self.detectedUsers = users
                    if allApps.isEmpty {
                        self.errorMessage = NSLocalizedString("Unable to retrieve installed apps from the device. Make sure ADB debugging is connected and authorized.", comment: "Remote app list empty error")
                    } else {
                        RemoteAppListCacheStore.shared.save(apps: allApps, users: users, forKey: cacheKey)
                        self.apps = allApps
                        self.errorMessage = nil
                    }
                }
            }
        }
    }

    private static func runShellQuery(
        serial: String,
        listenPort: Int,
        command: String,
        timeoutSeconds: Double = 6.0
    ) -> String {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            return ""
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(command)")
            var collected = Data()
            while let chunk = sock.readChunk(maxBytes: 8192) {
                collected.append(chunk)
                if collected.count > 2_000_000 { break }
            }
            return String(decoding: collected, as: UTF8.self)
        } catch {
            return ""
        }
    }
}
