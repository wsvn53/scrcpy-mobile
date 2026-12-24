//
//  MultiWindowSettingsView.swift
//  Scrcpy Remote
//
//  Settings screen for customizing:
//  1. Android App Launcher layout, grid density, sort order, cloned/multi-user visibility,
//     package subtitles, and cached app icons.
//  2. Multi-Window Floating Control Overlay: horizontal vs. vertical expansion and
//     customizing which controls appear on Level 1 vs. folded Level 2.
//

import SwiftUI

public struct MultiWindowAndLauncherSettingsView: View {
    @ObservedObject private var prefs = MultiWindowPreferencesStore.shared
    @ObservedObject private var iconCache = AndroidAppIconCache.shared
    @State private var cachedIconCount: Int = AndroidAppIconCache.shared.cachedDiskIconCount()
    @State private var showClearedAlert: Bool = false
    @State private var selectedEcoSessionID: UUID? = nil
    @State private var ecosystemReport: AndroidEcosystemStatusReport? = nil
    @State private var isCheckingEcosystem: Bool = false
    @State private var ecosystemActionNote: String? = nil

    private var savedADBSessions: [ScrcpySessionModel] {
        SessionManager.shared.loadSessions().filter { $0.deviceType == .adb }
    }

    public init() {}

    public var body: some View {
        Form {
            // MARK: - App List Arrangement
            Section(
                header: Text("App List Arrangement"),
                footer: Text("Customize how Android apps and cloned/multi-user profiles are displayed and sorted.")
            ) {
                Picker("Layout Style", selection: $prefs.launcherLayoutStyle) {
                    ForEach(AppLauncherLayoutStyle.allCases) { style in
                        Text(style.localizedTitle).tag(style)
                    }
                }

                if prefs.launcherLayoutStyle == .grid {
                    Picker("Grid Density", selection: $prefs.launcherGridDensity) {
                        ForEach(AppLauncherGridDensity.allCases) { density in
                            Text(density.localizedTitle).tag(density)
                        }
                    }
                }

                Picker("Sort Order", selection: $prefs.launcherSortOrder) {
                    ForEach(AppLauncherSortOrder.allCases) { order in
                        Text(order.localizedTitle).tag(order)
                    }
                }

                Toggle("Show Cloned / Multi-User Apps", isOn: $prefs.showClonedUsers)

                Toggle("Show System Apps by Default", isOn: $prefs.showSystemAppsByDefault)

                Toggle("Show Package Name Subtitle", isOn: $prefs.showPackageSubtitle)

                Picker("App Icon Source", selection: $prefs.iconSourceMode) {
                    ForEach(AppIconSourceMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }

                if prefs.iconSourceMode == .customIconPack && !iconCache.discoveredIconPacks.isEmpty {
                    Picker("Icon Pack", selection: $prefs.selectedIconPackPackage) {
                        ForEach(iconCache.discoveredIconPacks) { pack in
                            Text(pack.displayName).tag(pack.packageName)
                        }
                    }
                } else if let activePack = iconCache.activeIconPackName, prefs.iconSourceMode != .originalAppIcons {
                    HStack {
                        Text("Active Icon Pack")
                        Spacer()
                        Text(activePack)
                            .foregroundColor(.purple)
                            .font(.subheadline.weight(.medium))
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    Text("Companion Engine")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(
                        iconCache.helperDiagnosticSummary.isEmpty
                            ? NSLocalizedString("Ready (connects on app list refresh)", comment: "Companion engine idle state")
                            : iconCache.helperDiagnosticSummary
                    )
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(3)
                }

                Button {
                    AndroidAppIconCache.shared.clearAllCachedIcons()
                    cachedIconCount = AndroidAppIconCache.shared.cachedDiskIconCount()
                    showClearedAlert = true
                } label: {
                    HStack {
                        Label("Clear App Icon Cache", systemImage: "trash")
                            .foregroundColor(.primary)
                        Spacer()
                        Text("\(cachedIconCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }

            // MARK: - Virtual Display Compatibility (scrcpy v5.2)
            Section(
                header: Text(NSLocalizedString("Virtual Display Compatibility (v5.2)", comment: "VD compat section header")),
                footer: Text(NSLocalizedString("Native matches your iPad's full pixel resolution (up to 2880px). If running 3+ windows at once stalls or hits encoder limits, lower the cap to 1280px or 1920px.", comment: "VD compat section footer"))
            ) {
                Picker(NSLocalizedString("Resolution Cap", comment: "VD resolution cap picker"), selection: $prefs.virtualDisplayResolutionCap) {
                    ForEach(VirtualDisplayResolutionCap.allCases) { cap in
                        Text(cap.localizedTitle).tag(cap)
                    }
                }
                Toggle(NSLocalizedString("Dynamic Flex Display", comment: "Flex display toggle"), isOn: $prefs.vdFlexDisplayEnabled)
                Toggle(NSLocalizedString("Ignore Encoder Size Constraints", comment: "Ignore encoder constraints toggle"), isOn: $prefs.vdIgnoreEncoderConstraints)
                Toggle(NSLocalizedString("Show System Decorations", comment: "VD system decorations toggle"), isOn: $prefs.vdSystemDecorations)
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(NSLocalizedString("Android 17+ Desktop Mode", comment: "VD desktop mode toggle"), isOn: $prefs.vdDesktopMode)
                        .disabled(!prefs.vdSystemDecorations)
                    if !prefs.vdSystemDecorations {
                        Text(NSLocalizedString("Enable \"Show System Decorations\" above first (required by scrcpy v5.2).", comment: "Why desktop mode is disabled"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else if prefs.vdDesktopMode {
                        Text(NSLocalizedString("Best for desktop launcher windows. Some Android 17 / OEM ROMs block direct app launches; this app will automatically fall back to compatible mode if blocked.", comment: "Desktop mode compatibility note"))
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
                Toggle(NSLocalizedString("Destroy App Task on Close", comment: "VD destroy content toggle"), isOn: $prefs.vdDestroyContentOnClose)

                Button {
                    ScrcpyHaptics.lightImpact()
                    prefs.resetVirtualDisplayCompatToDefault()
                } label: {
                    Text(NSLocalizedString("Restore Recommended Defaults", comment: "Reset VD compat defaults"))
                }
            }

            // MARK: - Companion App & Remote Camera Status
            Section(
                header: Text(NSLocalizedString("Companion & Remote Cam", comment: "Unified companion and cam section header")),
                footer: Text(NSLocalizedString("Inspects both Scrcpy Companion and Scrcpy Cam versions and running status on your Android device. Unified APK packaging is managed on the Android branch.", comment: "Unified companion and cam footer"))
            ) {
                let adbSessions = savedADBSessions
                if adbSessions.isEmpty {
                    Text(NSLocalizedString("Save an ADB device first to inspect Companion & Cam status.", comment: "No saved ADB device hint"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Picker(NSLocalizedString("Target Device", comment: "Ecosystem check target device"), selection: Binding(
                        get: { selectedEcoSessionID ?? adbSessions.first?.id },
                        set: { selectedEcoSessionID = $0 }
                    )) {
                        ForEach(adbSessions, id: \.id) { s in
                            Text("\(s.displayTitle) (\(s.hostReal):\(s.port))").tag(Optional(s.id))
                        }
                    }

                    if let report = ecosystemReport {
                        companionStatusRow(report.companion, isUnified: report.isUnifiedApp)
                        camStatusRow(report.cam)
                    }

                    if let note = ecosystemActionNote, !note.isEmpty {
                        Text(note)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    HStack(spacing: 12) {
                        Button {
                            guard let target = adbSessions.first(where: { $0.id == (selectedEcoSessionID ?? adbSessions.first?.id) }) else { return }
                            checkEcosystemStatus(for: target)
                        } label: {
                            HStack(spacing: 6) {
                                if isCheckingEcosystem {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "stethoscope")
                                }
                                Text(NSLocalizedString("Check Status & Version", comment: "Check companion and cam status"))
                            }
                        }
                        .disabled(isCheckingEcosystem)

                        Spacer()

                        if let target = adbSessions.first(where: { $0.id == (selectedEcoSessionID ?? adbSessions.first?.id) }),
                           let report = ecosystemReport,
                           (!report.companion.isInstalled || report.companion.needsUpgrade || !report.companion.isServiceRunning) {
                            Button(NSLocalizedString(report.companion.isInstalled && !report.companion.needsUpgrade ? "Start Service" : "Install / Upgrade", comment: "Install or start companion")) {
                                installOrStartCompanion(for: target)
                            }
                            .disabled(isCheckingEcosystem)
                        }
                    }

                    if let target = adbSessions.first(where: { $0.id == (selectedEcoSessionID ?? adbSessions.first?.id) }),
                       let report = ecosystemReport,
                       report.companion.isInstalled && !report.companion.notificationAccessGranted {
                        Button(NSLocalizedString("Grant Notification Access", comment: "Grant notification listener permission")) {
                            grantNotificationAccess(for: target)
                        }
                        .disabled(isCheckingEcosystem)
                    }
                }
            }

            // MARK: - Floating Control Overlay Direction
            Section(
                header: Text("Floating Control Window"),
                footer: Text("Choose whether the multi-window floating bar expands horizontally or vertically, and whether live bitrate and latency telemetry appear.")
            ) {
                Picker("Expand Direction", selection: $prefs.floatingExpandDirection) {
                    ForEach(FloatingMenuExpandDirection.allCases) { direction in
                        Label(direction.localizedTitle, systemImage: direction.symbolName)
                            .tag(direction)
                    }
                }
                Toggle(NSLocalizedString("Show Live Bitrate & Latency", comment: "Live telemetry toggle"), isOn: $prefs.showLiveTelemetryInFloatingBar)
            }

            // MARK: - Level 1 Primary Controls (Customizable & Reorderable)
            Section(
                header: Text("Level 1 Quick Controls"),
                footer: Text("These buttons appear directly on the first level of the floating bar. Tap arrows to reorder or remove items to move them into the folded Level 2 drawer.")
            ) {
                ForEach(Array(prefs.primaryFloatingControls.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 12) {
                        Image(systemName: item.symbolName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .frame(width: 24)

                        Text(item.localizedTitle)
                            .font(.body)

                        Spacer()

                        if index > 0 {
                            Button {
                                ScrcpyHaptics.selectionChanged()
                                prefs.movePrimaryItems(from: IndexSet(integer: index), to: index - 1)
                            } label: {
                                Image(systemName: "arrow.up.circle")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        if index < prefs.primaryFloatingControls.count - 1 {
                            Button {
                                ScrcpyHaptics.selectionChanged()
                                prefs.movePrimaryItems(from: IndexSet(integer: index), to: index + 2)
                            } label: {
                                Image(systemName: "arrow.down.circle")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            ScrcpyHaptics.lightImpact()
                            prefs.setPrimary(item, enabled: false)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundColor(prefs.primaryFloatingControls.count > 1 ? .red : .gray.opacity(0.4))
                        }
                        .buttonStyle(.plain)
                        .disabled(prefs.primaryFloatingControls.count <= 1)
                    }
                }
                .onMove { source, destination in
                    prefs.movePrimaryItems(from: source, to: destination)
                }
            }

            // MARK: - Level 2 Folded Controls
            if !prefs.secondaryFloatingControls.isEmpty {
                Section(
                    header: Text("Level 2 Folded Controls"),
                    footer: Text("These controls live inside the collapsible second-level drawer. Tap + to promote any control to Level 1.")
                ) {
                    ForEach(prefs.secondaryFloatingControls) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.symbolName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 24)

                            Text(item.localizedTitle)
                                .font(.body)
                                .foregroundColor(.primary)

                            Spacer()

                            Button {
                                ScrcpyHaptics.lightImpact()
                                prefs.setPrimary(item, enabled: true)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundColor(.green)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    ScrcpyHaptics.lightImpact()
                    prefs.resetFloatingControlsToDefault()
                } label: {
                    HStack {
                        Spacer()
                        Text("Reset Floating Controls to Default")
                        Spacer()
                    }
                }
            }
        }
        .navigationTitle("App List & Floating Controls")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            cachedIconCount = AndroidAppIconCache.shared.cachedDiskIconCount()
        }
        .alert("Icon Cache Cleared", isPresented: $showClearedAlert) {
            Button("OK") {}
        } message: {
            Text("Cached Android app icons have been cleared and will reload automatically next time you open an app list.")
        }
    }

    private func companionStatusRow(_ status: AndroidCompanionAppStatus, isUnified: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Scrcpy Companion")
                    .font(.subheadline.weight(.semibold))
                if isUnified {
                    Text(NSLocalizedString("Unified", comment: "Unified companion+cam badge"))
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                }
                Spacer()
                Text(status.isServiceRunning
                     ? NSLocalizedString("Running", comment: "Service running")
                     : (status.isInstalled ? NSLocalizedString("Installed (Idle)", comment: "Installed idle") : NSLocalizedString("Not Installed", comment: "Not installed")))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(status.isServiceRunning ? .green : (status.isInstalled ? .orange : .red))
            }
            if status.isInstalled {
                Text("v\(status.versionName.isEmpty ? "-" : status.versionName) (code \(status.versionCode)) / \(NSLocalizedString("target", comment: "Target version")) v\(status.expectedVersionName) (\(status.expectedVersionCode))")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(status.needsUpgrade ? .orange : .secondary)
                Text(status.notificationAccessGranted
                     ? NSLocalizedString("Notification Access: Granted", comment: "Notif granted")
                     : NSLocalizedString("Notification Access: Not Granted", comment: "Notif denied"))
                    .font(.caption2)
                    .foregroundColor(status.notificationAccessGranted ? .green : .orange)
            } else {
                Text("\(NSLocalizedString("Bundled", comment: "Bundled version")): v\(status.expectedVersionName) (code \(status.expectedVersionCode))")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func camStatusRow(_ status: AndroidCamAppStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Scrcpy Cam")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(status.isPortReachable
                     ? NSLocalizedString("Port 19527 Active", comment: "Cam port active")
                     : (status.isInstalled ? NSLocalizedString("Installed (Idle)", comment: "Installed idle") : NSLocalizedString("Not Installed", comment: "Not installed")))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(status.isPortReachable ? .green : (status.isInstalled ? .orange : .secondary))
            }
            Text(status.isInstalled
                 ? "v\(status.versionName.isEmpty ? "-" : status.versionName) (code \(status.versionCode)) · \(status.packageName)"
                 : status.packageName)
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func checkEcosystemStatus(for session: ScrcpySessionModel) {
        isCheckingEcosystem = true
        ecosystemActionNote = nil
        let serial = "\(session.hostReal):\(session.port)"
        let host = session.hostReal
        DispatchQueue.global(qos: .userInitiated).async {
            let adb = ADBClient.shared()
            guard adb.ensureADBLaunched(), adb.listenPort > 0 else {
                DispatchQueue.main.async {
                    isCheckingEcosystem = false
                    ecosystemActionNote = NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error")
                }
                return
            }
            let listenPort = Int(adb.listenPort)
            var rc: Int32 = -1
            _ = adb.executeADBCommand(["connect", serial], returnCode: &rc)
            let report = AndroidCompanionBridge.shared.inspectEcosystemStatus(serial: serial, host: host, listenPort: listenPort)
            DispatchQueue.main.async {
                isCheckingEcosystem = false
                ecosystemReport = report
            }
        }
    }

    private func installOrStartCompanion(for session: ScrcpySessionModel) {
        isCheckingEcosystem = true
        ecosystemActionNote = nil
        let serial = "\(session.hostReal):\(session.port)"
        let host = session.hostReal
        let shouldForceReinstall = ecosystemReport?.companion.needsUpgrade == true
        DispatchQueue.global(qos: .userInitiated).async {
            let adb = ADBClient.shared()
            guard adb.ensureADBLaunched(), adb.listenPort > 0 else {
                DispatchQueue.main.async {
                    isCheckingEcosystem = false
                    ecosystemActionNote = NSLocalizedString("Local ADB service failed to start.", comment: "ADB start error")
                }
                return
            }
            let listenPort = Int(adb.listenPort)
            AndroidCompanionBridge.shared.resetFailureBackoff(for: serial)
            _ = AndroidCompanionBridge.shared.ensureCompanionReady(serial: serial, listenPort: listenPort, forceReinstall: shouldForceReinstall)
            let note = AndroidCompanionBridge.shared.lastStatusNote
            let report = AndroidCompanionBridge.shared.inspectEcosystemStatus(serial: serial, host: host, listenPort: listenPort)
            DispatchQueue.main.async {
                isCheckingEcosystem = false
                ecosystemReport = report
                ecosystemActionNote = note.isEmpty ? nil : note
            }
        }
    }

    private func grantNotificationAccess(for session: ScrcpySessionModel) {
        isCheckingEcosystem = true
        let serial = "\(session.hostReal):\(session.port)"
        let host = session.hostReal
        DispatchQueue.global(qos: .userInitiated).async {
            let listenPort = Int(ADBClient.shared().listenPort)
            let ok = AndroidCompanionBridge.shared.grantNotificationListenerPermission(serial: serial, listenPort: listenPort)
            let report = AndroidCompanionBridge.shared.inspectEcosystemStatus(serial: serial, host: host, listenPort: listenPort)
            DispatchQueue.main.async {
                isCheckingEcosystem = false
                ecosystemReport = report
                ecosystemActionNote = ok ? nil : NSLocalizedString("Auto-grant failed. Please allow notification access in Android Settings.", comment: "Auto grant failed")
            }
        }
    }
}
