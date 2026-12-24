//
//  DeviceControlCenterBar.swift
//  Scrcpy Remote
//
//  Compact collapsible Android-Dex-style Device Control Center, Notifications Sheet,
//  and Virtual Display Live DPI Adjustment Sheet:
//  - Embedded unobtrusively at the top of `DeviceAppLauncherView` (collapsed by default
//    to a sleek single telemetry/media/notification strip).
//  - Reuses `AndroidCompanionHubClient` (`localabstract:scrcpy_companion` SUBSCRIBE + CMD).
//  - Tapping any live Android notification immediately spawns that app in an independent
//    virtual app window!
//

import SwiftUI
import UIKit

// MARK: - 1. Collapsible Compact Device Control Center Bar

public struct DeviceControlCenterBar: View {
    public let serial: String
    public let onOpenAppPackage: (_ packageName: String, _ appName: String) -> Void

    @ObservedObject private var hub: AndroidCompanionHubClient
    @State private var isExpanded: Bool = false
    @State private var showNotificationsSheet: Bool = false
    @State private var localVolumeDrafts: [String: Double] = [:]
    @State private var retainedHubSerial: String? = nil

    public init(
        serial: String,
        onOpenAppPackage: @escaping (_ packageName: String, _ appName: String) -> Void
    ) {
        self.serial = serial
        self.onOpenAppPackage = onOpenAppPackage
        self._hub = ObservedObject(wrappedValue: AndroidCompanionHubRegistry.shared.client(forSerial: serial))
    }

    private var unreadNotificationCount: Int {
        hub.notifications.count
    }

    private func syncRetainedHub(for targetSerial: String) {
        if retainedHubSerial == targetSerial { return }
        if let prev = retainedHubSerial {
            AndroidCompanionHubRegistry.shared.client(forSerial: prev).releaseSubscription()
        }
        retainedHubSerial = targetSerial
        if !targetSerial.isEmpty {
            AndroidCompanionHubRegistry.shared.client(forSerial: targetSerial).retainSubscription()
        }
    }

    private func releaseRetainedHub() {
        if let prev = retainedHubSerial {
            AndroidCompanionHubRegistry.shared.client(forSerial: prev).releaseSubscription()
            retainedHubSerial = nil
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            collapsedHeaderStrip

            if isExpanded {
                expandedControlBody
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: isExpanded)
        .onAppear {
            syncRetainedHub(for: serial)
        }
        .onChange(of: serial) { newSerial in
            syncRetainedHub(for: newSerial)
        }
        .onDisappear {
            releaseRetainedHub()
        }
        .sheet(isPresented: $showNotificationsSheet) {
            DeviceNotificationsSheet(
                hub: hub,
                serial: serial,
                onOpenAppPackage: { pkg, name in
                    showNotificationsSheet = false
                    onOpenAppPackage(pkg, name)
                }
            )
        }
    }

    // MARK: - Collapsed Single-Line Telemetry + Mini Media + Notifications Strip

    private var collapsedHeaderStrip: some View {
        HStack(spacing: 10) {
            // Connection & Battery pill
            HStack(spacing: 6) {
                Circle()
                    .fill(hub.isConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)

                if let bat = hub.telemetry?.battery {
                    Image(systemName: batterySymbol(for: bat))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(batteryColor(for: bat))
                    Text("\(bat.percentage)%")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundColor(.primary)
                    if bat.temperatureC > 5 {
                        Text(String(format: "%.0f°C", bat.temperatureC))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text(hub.isConnected
                         ? NSLocalizedString("Device Control", comment: "Control center compact title")
                         : NSLocalizedString("Connecting Companion...", comment: "Control center connecting"))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }

            // Wi-Fi & Bluetooth compact indicators
            if let states = hub.telemetry?.states {
                HStack(spacing: 5) {
                    Image(systemName: states.wifi ? "wifi" : "wifi.slash")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(states.wifi ? .blue : .secondary.opacity(0.5))
                    if states.bluetooth {
                        Image(systemName: "wave.3.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.indigo)
                    }
                }
            }

            Spacer(minLength: 4)

            // Mini Media Controls when active
            if hub.mediaState.active && !hub.mediaState.title.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "music.note")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.pink)
                    Text(hub.mediaState.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: 110, alignment: .leading)

                    Button {
                        ScrcpyHaptics.lightImpact()
                        hub.toggleMediaPlayPause()
                    } label: {
                        Image(systemName: hub.mediaState.isPlaying ? "pause.fill" : "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.primary)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        ScrcpyHaptics.lightImpact()
                        hub.mediaNext()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.primary)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.pink.opacity(0.10), in: Capsule())
            }

            // Notifications Button with Badge
            Button {
                ScrcpyHaptics.lightImpact()
                showNotificationsSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: unreadNotificationCount > 0 ? "bell.badge.fill" : "bell.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(unreadNotificationCount > 0 ? .orange : .secondary)
                    if unreadNotificationCount > 0 {
                        Text("\(unreadNotificationCount)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundColor(.orange)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(unreadNotificationCount > 0 ? Color.orange.opacity(0.14) : Color.primary.opacity(0.06))
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Notifications"))

            // Expand / Collapse Chevron
            Button {
                ScrcpyHaptics.selectionChanged()
                isExpanded.toggle()
            } label: {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isExpanded ? "Collapse Control Center" : "Expand Control Center"))
        }
    }

    // MARK: - Expanded Panel (Status + Power + Media Card + Volume Sliders)

    private var expandedControlBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()

            // Quick status + phone screen power button
            HStack(spacing: 8) {
                if let states = hub.telemetry?.states {
                    if states.wifi && !states.wifiName.isEmpty {
                        Label(states.wifiName, systemImage: "wifi")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.blue.opacity(0.10), in: Capsule())
                    }
                    if let bat = hub.telemetry?.battery, bat.charging {
                        Label(NSLocalizedString("Charging", comment: "Charging badge"), systemImage: "bolt.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    }
                }

                Spacer()

                Button {
                    ScrcpyHaptics.mediumImpact()
                    hub.togglePhoneScreenPower()
                } label: {
                    Label(
                        (hub.telemetry?.states.screenOn ?? true)
                            ? NSLocalizedString("Sleep Phone", comment: "Turn off phone screen")
                            : NSLocalizedString("Wake Phone", comment: "Turn on phone screen"),
                        systemImage: (hub.telemetry?.states.screenOn ?? true) ? "moon.fill" : "sun.max.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Full Media Playback Card
            if hub.mediaState.active && !hub.mediaState.title.isEmpty {
                HStack(spacing: 12) {
                    if let data = hub.mediaState.artworkData, let img = UIImage(data: data) {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.pink.opacity(0.18))
                                .frame(width: 44, height: 44)
                            Image(systemName: "music.note")
                                .font(.headline)
                                .foregroundColor(.pink)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(hub.mediaState.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text(hub.mediaState.artist.isEmpty ? hub.mediaState.appName : hub.mediaState.artist)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button {
                            ScrcpyHaptics.lightImpact()
                            hub.mediaPrevious()
                        } label: {
                            Image(systemName: "backward.fill")
                                .font(.subheadline)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)

                        Button {
                            ScrcpyHaptics.mediumImpact()
                            hub.toggleMediaPlayPause()
                        } label: {
                            Image(systemName: hub.mediaState.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)

                        Button {
                            ScrcpyHaptics.lightImpact()
                            hub.mediaNext()
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.subheadline)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemFill).opacity(0.6))
                )
            }

            // Stream Volume Sliders
            if let volumes = hub.telemetry?.volumes, !volumes.isEmpty {
                VStack(spacing: 8) {
                    ForEach(volumes) { stream in
                        HStack(spacing: 10) {
                            Image(systemName: stream.symbolName)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 18)

                            Text(stream.localizedName)
                                .font(.caption.weight(.medium))
                                .foregroundColor(.secondary)
                                .frame(width: 48, alignment: .leading)

                            Slider(
                                value: Binding(
                                    get: { localVolumeDrafts[stream.stream] ?? Double(stream.current) },
                                    set: { newVal in
                                        localVolumeDrafts[stream.stream] = newVal
                                    }
                                ),
                                in: 0...Double(max(1, stream.max)),
                                step: 1,
                                onEditingChanged: { editing in
                                    if !editing {
                                        let target = Int((localVolumeDrafts[stream.stream] ?? Double(stream.current)).rounded())
                                        localVolumeDrafts.removeValue(forKey: stream.stream)
                                        hub.setVolume(stream: stream.stream, value: target)
                                    }
                                }
                            )
                            .tint(.accentColor)

                            Text("\(Int((localVolumeDrafts[stream.stream] ?? Double(stream.current)).rounded()))/\(stream.max)")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }

    private func batterySymbol(for bat: CompanionBatteryInfo) -> String {
        if bat.charging { return "battery.100.bolt" }
        switch bat.percentage {
        case 80...100: return "battery.100"
        case 50..<80: return "battery.75"
        case 25..<50: return "battery.50"
        case 10..<25: return "battery.25"
        default: return "battery.0"
        }
    }

    private func batteryColor(for bat: CompanionBatteryInfo) -> Color {
        if bat.charging { return .green }
        if bat.percentage <= 15 { return .red }
        if bat.percentage <= 30 { return .orange }
        return .green
    }
}

// MARK: - 2. Real-Time Phone Notifications Sheet (Tap -> Open App in Virtual Window)

public struct DeviceNotificationsSheet: View {
    @ObservedObject public var hub: AndroidCompanionHubClient
    public let serial: String
    public let onOpenAppPackage: (_ packageName: String, _ appName: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var iconCache = AndroidAppIconCache.shared

    public init(
        hub: AndroidCompanionHubClient,
        serial: String,
        onOpenAppPackage: @escaping (_ packageName: String, _ appName: String) -> Void
    ) {
        self.hub = hub
        self.serial = serial
        self.onOpenAppPackage = onOpenAppPackage
    }

    public var body: some View {
        NavigationView {
            List {
                if !hub.notificationsEnabled {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Notification Access Required", systemImage: "bell.slash.fill")
                                .font(.headline)
                                .foregroundColor(.orange)
                            Text("Grant Scrcpy Companion notification access on your Android phone to receive real-time notifications and media controls.")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            HStack(spacing: 10) {
                                Button {
                                    ScrcpyHaptics.mediumImpact()
                                    hub.grantNotificationListenerAccessSilently(openSettingsOnFailure: true)
                                } label: {
                                    Label("Auto-Grant via ADB", systemImage: "wand.and.stars")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    ScrcpyHaptics.lightImpact()
                                    hub.openNotificationListenerSettings()
                                } label: {
                                    Text("Open Phone Settings")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }

                if hub.notifications.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "bell.badge")
                                .font(.largeTitle)
                                .foregroundColor(.secondary.opacity(0.6))
                            Text("No Active Notifications")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    }
                } else {
                    Section(
                        header: Text(String(
                            format: NSLocalizedString("Active Notifications (%d)", comment: "Notifications section title"),
                            hub.notifications.count
                        )),
                        footer: Text("Tap any notification to open that app in a virtual window.")
                    ) {
                        ForEach(hub.notifications) { item in
                            Button {
                                ScrcpyHaptics.mediumImpact()
                                onOpenAppPackage(item.packageName, item.appName)
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    notificationIcon(for: item)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(item.appName)
                                                .font(.caption.weight(.semibold))
                                                .foregroundColor(.accentColor)
                                                .lineLimit(1)
                                            Spacer()
                                            if !item.relativeTimeText.isEmpty {
                                                Text(item.relativeTimeText)
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                        if !item.title.isEmpty {
                                            Text(item.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundColor(.primary)
                                                .lineLimit(1)
                                        }
                                        if !item.text.isEmpty {
                                            Text(item.text)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(3)
                                        }
                                    }

                                    if item.isClearable {
                                        Button {
                                            ScrcpyHaptics.lightImpact()
                                            hub.dismissNotification(key: item.key)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundColor(.secondary.opacity(0.6))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("Phone Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !hub.notifications.isEmpty {
                        Button("Clear All") {
                            ScrcpyHaptics.lightImpact()
                            hub.clearAllNotifications()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    @ViewBuilder
    private func notificationIcon(for item: CompanionNotificationItem) -> some View {
        let _ = iconCache.revision
        if let img = iconCache.cachedIcon(forPackage: item.packageName, userId: 0) {
            Image(uiImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(AppBadgeColorPalette.gradient(for: item.packageName))
                    .frame(width: 36, height: 36)
                Text(String(item.appName.prefix(1)).uppercased())
                    .font(.headline.weight(.bold))
                    .foregroundColor(.white)
            }
        }
    }
}

// MARK: - 3. Virtual Window Transparent Live DPI Preview Overlay

/// Compact, translucent floating overlay that lets users preview DPI changes directly
/// over the live virtual display without blocking the app behind a modal sheet.
public struct VirtualDisplayDPIOverlay: View {
    @ObservedObject public var session: NativeVirtualAppSession
    public let hostWindow: UIWindow?
    public let onClose: () -> Void

    @ObservedObject private var prefs = MultiWindowPreferencesStore.shared

    @State private var sliderDPI: Double
    @State private var selectedScope: VirtualAppDPISaveScope = .currentApp
    @State private var dockAtTop: Bool = false
    @State private var lastAppliedDPI: Int? = nil

    private let presets: [(label: String, dpi: Int?)] = [
        (NSLocalizedString("Auto", comment: "Auto DPI preset"), nil),
        ("160", 160),
        ("200", 200),
        ("240", 240),
        ("280", 280),
        ("320", 320),
        ("360", 360)
    ]

    public init(
        session: NativeVirtualAppSession,
        hostWindow: UIWindow?,
        onClose: @escaping () -> Void
    ) {
        self.session = session
        self.hostWindow = hostWindow
        self.onClose = onClose
        self._sliderDPI = State(initialValue: Double(max(120, min(480, session.activeDPI))))
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !dockAtTop {
                Spacer(minLength: 0)
            }

            overlayPanel
                .padding(.horizontal, 14)
                .padding(.top, dockAtTop ? 12 : 0)
                .padding(.bottom, dockAtTop ? 0 : 18)

            if dockAtTop {
                Spacer(minLength: 0)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: dockAtTop)
        .onChange(of: session.activeDPI) { newValue in
            let clamped = Double(max(120, min(480, newValue)))
            if abs(sliderDPI - clamped) >= 10 {
                sliderDPI = clamped
            }
        }
    }

    private var overlayPanel: some View {
        VStack(spacing: 10) {
            // Top bar: current metrics + hot-preview indicator + dock toggle + close
            HStack(spacing: 8) {
                Image(systemName: "textformat.size")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.cyan)

                Text(String(format: "%d DPI", Int(sliderDPI.rounded())))
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundColor(.white)

                if session.videoSize.width > 0 && session.videoSize.height > 0 {
                    Text("· \(Int(session.videoSize.width))×\(Int(session.videoSize.height))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white.opacity(0.65))
                }

                if session.isApplyingDPI {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.cyan)
                } else if session.supportsHotDPI == true {
                    Text(NSLocalizedString("Live", comment: "Hot DPI live preview badge"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.18), in: Capsule())
                } else if session.supportsHotDPI == false {
                    Text(NSLocalizedString("Rebuild", comment: "DPI rebuild mode badge"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                }

                Spacer(minLength: 4)

                Button {
                    ScrcpyHaptics.lightImpact()
                    session.forceRefreshVideoFrame()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NSLocalizedString("Refresh Frame", comment: "Force video IDR refresh")))

                Button {
                    ScrcpyHaptics.selectionChanged()
                    dockAtTop.toggle()
                } label: {
                    Image(systemName: dockAtTop ? "arrow.down.to.line.compact" : "arrow.up.to.line.compact")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(dockAtTop
                    ? NSLocalizedString("Move to Bottom", comment: "Move DPI bar to bottom")
                    : NSLocalizedString("Move to Top", comment: "Move DPI bar to top")))

                Button {
                    ScrcpyHaptics.lightImpact()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NSLocalizedString("Close", comment: "Close DPI overlay")))
            }

            // Compact slider with live hot-preview debounce when supported
            HStack(spacing: 10) {
                Text("120")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(.white.opacity(0.55))

                Slider(
                    value: $sliderDPI,
                    in: 120...480,
                    step: 10,
                    onEditingChanged: { editing in
                        if !editing {
                            let target = Int(sliderDPI.rounded())
                            lastAppliedDPI = target
                            // Apply once on release so rapid drags never bombard Android apps with repeated wm density reloads.
                            session.applyDPI(target, scope: selectedScope, inWindow: hostWindow, silentToast: true)
                        }
                    }
                )
                .tint(.cyan)

                Text("480")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(.white.opacity(0.55))
            }

            // Quick preset chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(presets, id: \.label) { preset in
                        let isActive: Bool = {
                            if let d = preset.dpi { return Int(sliderDPI.rounded()) == d }
                            return prefs.customDPI(forPackage: session.currentPackageName, userId: session.currentUserId) == nil
                                && prefs.defaultVirtualDisplayDPI == 0
                        }()
                        Button {
                            ScrcpyHaptics.selectionChanged()
                            if let d = preset.dpi {
                                sliderDPI = Double(d)
                                lastAppliedDPI = d
                                session.applyDPI(d, scope: selectedScope, inWindow: hostWindow, silentToast: true)
                            } else {
                                lastAppliedDPI = nil
                                session.applyDPI(nil, scope: selectedScope, inWindow: hostWindow, silentToast: true)
                            }
                        } label: {
                            Text(preset.label)
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundColor(isActive ? .black : .white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(isActive ? Color.cyan : Color.white.opacity(0.14))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Scope toggle + explicit save/close hint
            HStack(spacing: 8) {
                scopeChip(
                    title: NSLocalizedString("This App", comment: "Short scope chip for current app"),
                    scope: .currentApp
                )
                scopeChip(
                    title: NSLocalizedString("All Windows", comment: "Short scope chip for all windows"),
                    scope: .globalDefault
                )

                Spacer(minLength: 4)

                Button {
                    ScrcpyHaptics.mediumImpact()
                    let target = Int(sliderDPI.rounded())
                    lastAppliedDPI = target
                    session.applyDPI(target, scope: selectedScope, inWindow: hostWindow, silentToast: false, preferRebuild: true)
                } label: {
                    Text(NSLocalizedString("Safe Rebuild", comment: "Clean rebuild virtual display at DPI"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                }
                .buttonStyle(.plain)

                Button {
                    ScrcpyHaptics.mediumImpact()
                    let target = Int(sliderDPI.rounded())
                    if lastAppliedDPI != target {
                        lastAppliedDPI = target
                        session.applyDPI(target, scope: selectedScope, inWindow: hostWindow, silentToast: false)
                    }
                    onClose()
                } label: {
                    Text(NSLocalizedString("Done", comment: "Done adjusting DPI"))
                        .font(.caption.weight(.bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.cyan))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 460)
        .background(.ultraThinMaterial.opacity(0.92), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
    }

    private func scopeChip(title: String, scope: VirtualAppDPISaveScope) -> some View {
        let active = (selectedScope == scope)
        return Button {
            ScrcpyHaptics.selectionChanged()
            selectedScope = scope
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(active ? .cyan : .white.opacity(0.75))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(active ? Color.cyan.opacity(0.20) : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 4. Virtual Window Live DPI Adjustment Sheet (Retained for Compatibility)

public struct VirtualDisplayDPISheet: View {
    @ObservedObject public var session: NativeVirtualAppSession
    public let hostWindow: UIWindow?

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prefs = MultiWindowPreferencesStore.shared

    @State private var sliderDPI: Double
    @State private var selectedScope: VirtualAppDPISaveScope = .currentApp

    private let presets: [(label: String, dpi: Int?)] = [
        (NSLocalizedString("Auto", comment: "Auto DPI preset"), nil),
        ("160", 160),
        ("220", 220),
        ("280", 280),
        ("360", 360)
    ]

    public init(session: NativeVirtualAppSession, hostWindow: UIWindow?) {
        self.session = session
        self.hostWindow = hostWindow
        self._sliderDPI = State(initialValue: Double(max(120, min(480, session.activeDPI))))
    }

    public var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("Current Virtual Display"),
                    footer: Text("Lower DPI fits more desktop/tablet content on screen; higher DPI makes text and controls larger. Changes apply live without disconnecting when supported by Android.")
                ) {
                    HStack {
                        Label("Resolution & DPI", systemImage: "display")
                        Spacer()
                        let w = Int(session.videoSize.width)
                        let h = Int(session.videoSize.height)
                        Text(w > 0 && h > 0 ? "\(w) × \(h) · \(session.activeDPI) DPI" : "\(session.activeDPI) DPI")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundColor(.accentColor)
                    }

                    // Quick presets
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(presets, id: \.label) { preset in
                                let isActive: Bool = {
                                    if let d = preset.dpi { return Int(sliderDPI.rounded()) == d }
                                    return prefs.customDPI(forPackage: session.currentPackageName, userId: session.currentUserId) == nil
                                        && prefs.defaultVirtualDisplayDPI == 0
                                }()
                                Button {
                                    ScrcpyHaptics.selectionChanged()
                                    if let d = preset.dpi {
                                        sliderDPI = Double(d)
                                        session.applyDPI(d, scope: selectedScope, inWindow: hostWindow)
                                    } else {
                                        session.applyDPI(nil, scope: selectedScope, inWindow: hostWindow)
                                    }
                                } label: {
                                    Text(preset.dpi == nil ? preset.label : "\(preset.label) DPI")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(isActive ? .white : .primary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            Capsule().fill(isActive ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    // Precision slider
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Custom Density")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(sliderDPI.rounded())) DPI")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                        Slider(value: $sliderDPI, in: 120...480, step: 10)
                            .tint(.accentColor)
                    }
                    .padding(.vertical, 2)
                }

                Section(header: Text("Remember Setting For")) {
                    Picker("Save Scope", selection: $selectedScope) {
                        Text(String(
                            format: NSLocalizedString("This App Only (%@)", comment: "Save DPI for current app"),
                            session.currentAppLabel
                        ))
                        .tag(VirtualAppDPISaveScope.currentApp)

                        Text("Global Default (All Virtual Windows)")
                            .tag(VirtualAppDPISaveScope.globalDefault)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Section {
                    Button {
                        ScrcpyHaptics.mediumImpact()
                        let target = Int(sliderDPI.rounded())
                        session.applyDPI(target, scope: selectedScope, inWindow: hostWindow)
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            if session.isApplyingDPI {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Text(String(
                                format: NSLocalizedString("Apply %d DPI Now", comment: "Apply DPI button"),
                                Int(sliderDPI.rounded())
                            ))
                            .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(session.isApplyingDPI)
                }
            }
            .navigationTitle("Virtual Display DPI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
