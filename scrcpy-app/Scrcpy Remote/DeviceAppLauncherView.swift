//
//  DeviceAppLauncherView.swift
//  Scrcpy Remote
//
//  Modern iPadOS & iPhone Android App Launcher supporting:
//  - Direct access from any ADB device card on the home screen (without needing to mirror
//    the phone's main screen first).
//  - Native iPadOS Drag-to-Create Window (`.onDrag` with `NSUserActivity` item provider):
//    long-press any Android app icon and drag it onto the iPad desktop / Split View /
//    Stage Manager to spawn an independent native virtual-display window running that app!
//  - Multiple Android apps running simultaneously in separate desktop windows, completely
//    independent of SDL3, without showing on the phone's physical main screen.
//  - Seamless single-window full-screen fallback on iPhone.
//

import SwiftUI
import UIKit

public enum DeviceAppLauncherMode {
    /// Standard multi-window launcher: drag or tap opens an independent virtual app window.
    case multiWindowLauncher
    /// Switch the running app inside an already-open virtual app window.
    case switchInsideExistingWindow(onSelect: (RemoteAndroidApp, Bool) -> Void)
}

public struct DeviceAppLauncherView: View {
    public let sessionID: UUID
    public let host: String
    public let port: String
    public let deviceDisplayName: String
    public let useTailscale: Bool
    public let mode: DeviceAppLauncherMode
    public let onDismiss: () -> Void

    @ObservedObject private var windowTracker = NativeVirtualAppWindowTracker.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var apps: [RemoteAndroidApp] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var searchText: String = ""
    @State private var showSystemApps: Bool = false
    @State private var forceReopenInVirtualDisplay: Bool = true
    @State private var isGridLayout: Bool = UIDevice.current.userInterfaceIdiom == .pad
    @State private var inlinePresentedPayload: VirtualAppWindowPayload? = nil
    @State private var recentPackages: [String] = RemoteAppLaunchService.shared.recentPackages

    private var supportsMultiWindow: Bool {
        UIApplication.shared.supportsMultipleScenes
    }

    private var isSwitchMode: Bool {
        if case .switchInsideExistingWindow = mode { return true }
        return false
    }

    private var filteredApps: [RemoteAndroidApp] {
        RemoteAppListParser.filter(
            apps: apps,
            query: searchText,
            includeSystemApps: showSystemApps,
            recentPackageNames: recentPackages
        )
    }

    private var recentApps: [RemoteAndroidApp] {
        let lookup = Dictionary(uniqueKeysWithValues: apps.map { ($0.packageName, $0) })
        return recentPackages.compactMap { lookup[$0] }
    }

    public init(
        sessionID: UUID,
        host: String,
        port: String,
        deviceDisplayName: String,
        useTailscale: Bool = false,
        mode: DeviceAppLauncherMode = .multiWindowLauncher,
        onDismiss: @escaping () -> Void
    ) {
        self.sessionID = sessionID
        self.host = host
        self.port = port
        self.deviceDisplayName = deviceDisplayName
        self.useTailscale = useTailscale
        self.mode = mode
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationView {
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
                ToolbarItemGroup(placement: .navigationBarLeading) {
                    Button {
                        ScrcpyHaptics.lightImpact()
                        loadApps(forceRefresh: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                    .accessibilityLabel(Text("Refresh Apps"))

                    Button {
                        ScrcpyHaptics.selectionChanged()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isGridLayout.toggle()
                        }
                    } label: {
                        Image(systemName: isGridLayout ? "list.bullet" : "square.grid.2x2")
                    }
                    .accessibilityLabel(Text(isGridLayout ? "List View" : "Grid View"))
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        onDismiss()
                    }
                    .font(.headline)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            recentPackages = RemoteAppLaunchService.shared.recentPackages
            if apps.isEmpty {
                loadApps(forceRefresh: false)
            }
        }
        .fullScreenCover(item: $inlinePresentedPayload) { payload in
            NativeVirtualAppWindowView(
                payload: payload,
                isDedicatedWindowScene: false,
                onDismissInline: {
                    inlinePresentedPayload = nil
                }
            )
        }
    }

    // MARK: - Main Content

    private var contentScrollView: some View {
        GeometryReader { geometry in
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            let columnCount = max(3, min(6, Int((geometry.size.width - 32) / (isPad ? 116 : 96))))
            let columns = Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: columnCount)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if supportsMultiWindow && !isSwitchMode {
                        multiWindowDragTipBanner
                    }

                    optionsBar

                    if !recentApps.isEmpty && searchText.isEmpty {
                        recentAppsSection
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(String(format: NSLocalizedString("Android Apps (%d)", comment: "App count header"), filteredApps.count))
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                                .textCase(.uppercase)
                            Spacer()
                            if windowTracker.activeCount > 0 && !isSwitchMode {
                                Label(
                                    String(format: NSLocalizedString("%d Active Windows", comment: "Active virtual windows count"), windowTracker.activeCount),
                                    systemImage: "macwindow.on.rectangle"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.accentColor)
                            }
                        }
                        .padding(.horizontal, 4)

                        if filteredApps.isEmpty {
                            Text("No matching apps found")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 32)
                        } else if isGridLayout {
                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(filteredApps) { app in
                                    appGridTile(app)
                                }
                            }
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(filteredApps) { app in
                                    appListRow(app)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
        }
    }

    private var multiWindowDragTipBanner: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 40, height: 40)
                Image(systemName: "hand.draw.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.accentColor)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Drag Apps to iPad Desktop")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Text("Long-press and drag any app icon onto the iPad desktop or side to open an independent window. Multiple Android apps can run simultaneously without showing on your phone screen.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    private var optionsBar: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $forceReopenInVirtualDisplay) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reopen in Virtual Display")
                        .font(.subheadline.weight(.medium))
                    Text("Restart apps already open on the phone's main screen so they move into this virtual window.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            Toggle("Show System Apps", isOn: $showSystemApps)
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    private var recentAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recently Opened")
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(recentApps.prefix(10)) { app in
                        appGridTile(app, compactWidth: 82)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - App Grid Tile & List Row (with Native iPadOS `.onDrag` Scene Creation)

    @ViewBuilder
    private func appGridTile(_ app: RemoteAndroidApp, compactWidth: CGFloat? = nil) -> some View {
        let tile = Button {
            handleAppAction(app)
        } label: {
            VStack(spacing: 8) {
                appIconBadge(for: app, size: 58)
                    .shadow(color: .black.opacity(0.14), radius: 5, y: 3)

                VStack(spacing: 2) {
                    Text(app.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if compactWidth == nil {
                        Text(app.packageName)
                            .font(.system(size: 9).monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .frame(width: compactWidth)
            .frame(maxWidth: compactWidth == nil ? .infinity : nil)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            appContextMenu(for: app)
        }

        if supportsMultiWindow {
            tile.onDrag {
                makePayload(for: app).toItemProvider()
            } preview: {
                appDragPreview(for: app)
            }
        } else {
            tile
        }
    }

    @ViewBuilder
    private func appListRow(_ app: RemoteAndroidApp) -> some View {
        let row = Button {
            handleAppAction(app)
        } label: {
            HStack(spacing: 12) {
                appIconBadge(for: app, size: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.displayName)
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(app.packageName)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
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
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            appContextMenu(for: app)
        }

        if supportsMultiWindow {
            row.onDrag {
                makePayload(for: app).toItemProvider()
            } preview: {
                appDragPreview(for: app)
            }
        } else {
            row
        }
    }

    private func appIconBadge(for app: RemoteAndroidApp, size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(AppBadgeColorPalette.gradient(for: app.packageName))
                .frame(width: size, height: size)

            if let symbol = AppBadgeColorPalette.symbolName(for: app.packageName, isSystemApp: app.isSystemApp) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.white)
            } else {
                Text(String(app.displayName.prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
            }
        }
    }

    private func appDragPreview(for app: RemoteAndroidApp) -> some View {
        HStack(spacing: 10) {
            appIconBadge(for: app, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Text("Drop to open window")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.trailing, 8)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemBackground))
        )
    }

    @ViewBuilder
    private func appContextMenu(for app: RemoteAndroidApp) -> some View {
        if supportsMultiWindow {
            Button {
                openInNewWindow(app, forceStop: forceReopenInVirtualDisplay)
            } label: {
                Label("Open in New Window", systemImage: "macwindow.badge.plus")
            }
        }

        if case .switchInsideExistingWindow(let onSelect) = mode {
            Button {
                onSelect(app, forceReopenInVirtualDisplay)
            } label: {
                Label("Switch in This Window", systemImage: "arrow.triangle.2.circlepath")
            }
        } else if !supportsMultiWindow {
            Button {
                openInNewWindow(app, forceStop: forceReopenInVirtualDisplay)
            } label: {
                Label("Open in Virtual Window", systemImage: "app.badge.checkmark")
            }
        }

        Button {
            openInNewWindow(app, forceStop: true)
        } label: {
            Label("Reopen in Virtual Display", systemImage: "arrow.uturn.forward.square")
        }

        Divider()

        Button {
            UIPasteboard.general.string = app.packageName
        } label: {
            Label("Copy Package Name", systemImage: "doc.on.clipboard")
        }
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

    // MARK: - Actions & Independent Socket App Discovery

    private func makePayload(for app: RemoteAndroidApp, forceStop: Bool? = nil) -> VirtualAppWindowPayload {
        VirtualAppWindowPayload(
            sessionID: sessionID,
            host: host,
            port: port,
            packageName: app.packageName,
            appLabel: app.displayName,
            deviceDisplayName: deviceDisplayName,
            useTailscale: useTailscale,
            forceStopBeforeStart: forceStop ?? forceReopenInVirtualDisplay
        )
    }

    private func handleAppAction(_ app: RemoteAndroidApp) {
        ScrcpyHaptics.mediumImpact()
        RemoteAppLaunchService.shared.recordRecent(packageName: app.packageName)
        recentPackages = RemoteAppLaunchService.shared.recentPackages

        switch mode {
        case .switchInsideExistingWindow(let onSelect):
            onSelect(app, forceReopenInVirtualDisplay)
        case .multiWindowLauncher:
            openInNewWindow(app, forceStop: forceReopenInVirtualDisplay)
        }
    }

    private func openInNewWindow(_ app: RemoteAndroidApp, forceStop: Bool) {
        let payload = makePayload(for: app, forceStop: forceStop)
        RemoteAppLaunchService.shared.recordRecent(packageName: app.packageName)
        recentPackages = RemoteAppLaunchService.shared.recentPackages

        MultiWindowVirtualAppOpener.open(payload: payload) { fallbackPayload in
            inlinePresentedPayload = fallbackPayload
        }
    }

    private func loadApps(forceRefresh: Bool) {
        isLoading = true
        errorMessage = nil

        let capturedSessionID = sessionID
        let capturedHost = host
        let capturedPort = port
        let capturedTailscale = useTailscale

        Task {
            var effectiveSerial = "\(capturedHost):\(capturedPort)"
            if capturedTailscale,
               let saved = SessionManager.shared.getSession(id: capturedSessionID),
               let netInfo = await SessionNetworking.shared.getConnectionInfo(for: saved) {
                effectiveSerial = "\(netInfo.host):\(netInfo.port)"
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let adb = ADBClient.shared()
                guard adb.ensureADBLaunched() else {
                    DispatchQueue.main.async {
                        self.isLoading = false
                        self.errorMessage = NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error")
                    }
                    return
                }
                let listenPort = Int(adb.listenPort)

                // Fast transport check; connect via ADB only if device isn't already attached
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

                // Query apps via lock-free independent ADB sockets so running virtual app windows never stutter
                let launcherOut = Self.runShellQuery(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    command: "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER"
                )
                let thirdPartyOut = Self.runShellQuery(
                    serial: effectiveSerial,
                    listenPort: listenPort,
                    command: "pm list packages -3"
                )

                let parsed = RemoteAppListParser.parse(
                    launcherActivitiesOutput: launcherOut,
                    thirdPartyPackagesOutput: thirdPartyOut
                )

                DispatchQueue.main.async {
                    self.isLoading = false
                    if parsed.isEmpty {
                        self.errorMessage = NSLocalizedString("Unable to retrieve installed apps from the device. Make sure ADB debugging is connected and authorized.", comment: "Remote app list empty error")
                    } else {
                        self.apps = parsed
                        self.errorMessage = nil
                    }
                }
            }
        }
    }

    private static func runShellQuery(serial: String, listenPort: Int, command: String) -> String {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 6.0) else {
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
