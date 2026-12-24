//
//  NativeVirtualAppWindowView.swift
//  Scrcpy Remote
//
//  Standalone multi-window view hosting an independent `NativeVirtualAppSession`:
//  - Renders hardware-decoded Android app video edge-to-edge inside its own `UIWindowScene`
//    with ZERO obstructive top status bar or corner chrome.
//  - Compact, draggable, auto-dimming floating handle (matching ScrcpyMenuView's tiny footprint)
//    that expands into a customizable two-level control menu:
//      • Level 1: user-chosen primary controls + fold/expand toggle + close window button.
//      • Level 2: all remaining controls + hardware key long-presses + resolution/FPS badge.
//      • Supports both Horizontal and Vertical expansion configured in Settings.
//  - Sets `windowScene.title = "<App> · <Device>"` and isolates `activationConditions`.
//

import SwiftUI
import UIKit

// MARK: - Unified Multi-Window Opener

@MainActor
public enum MultiWindowVirtualAppOpener {
    /// Opens a virtual Android app in a brand-new iPadOS desktop window (when multiple scenes
    /// are supported) or triggers `fallbackInlinePresent` on iPhone single-window devices.
    public static func open(
        payload: VirtualAppWindowPayload,
        fallbackInlinePresent: ((VirtualAppWindowPayload) -> Void)? = nil
    ) {
        let fresh = payload.withFreshWindowInstance()
        let recentKey = fresh.userId == 0 ? fresh.packageName : "\(fresh.packageName)#u\(fresh.userId)"
        RemoteAppLaunchService.shared.recordRecent(packageName: recentKey)

        if UIApplication.shared.supportsMultipleScenes {
            let activity = fresh.toUserActivity()
            let options = UIScene.ActivationRequestOptions()
            options.requestingScene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }

            UIApplication.shared.requestSceneSessionActivation(
                nil,
                userActivity: activity,
                options: options
            ) { error in
                print("⚠️ [MultiWindowVirtualAppOpener] Scene activation failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    fallbackInlinePresent?(fresh)
                }
            }
        } else {
            fallbackInlinePresent?(fresh)
        }
    }
}

// MARK: - Window Scene Configurator Helper

private struct VirtualAppSceneConfiguratorView: UIViewRepresentable {
    let title: String
    let targetContentIdentifier: String
    let onWindowResolved: (UIWindow) -> Void

    func makeUIView(context: Context) -> ObservingView {
        let view = ObservingView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onAttach = { window in
            applySceneConfiguration(window: window)
            onWindowResolved(window)
        }
        return view
    }

    func updateUIView(_ uiView: ObservingView, context: Context) {
        if let window = uiView.window {
            applySceneConfiguration(window: window)
            onWindowResolved(window)
        }
    }

    private func applySceneConfiguration(window: UIWindow) {
        guard let scene = window.windowScene else { return }
        if scene.title != title {
            scene.title = title
        }
        let exact = NSPredicate(format: "SELF == %@", targetContentIdentifier)
        scene.activationConditions.canActivateForTargetContentIdentifierPredicate = exact
        scene.activationConditions.prefersToActivateForTargetContentIdentifierPredicate = exact
    }

    final class ObservingView: UIView {
        var onAttach: ((UIWindow) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window {
                onAttach?(window)
            }
        }
    }
}

// MARK: - Main Standalone Virtual App Window View

public struct NativeVirtualAppWindowView: View {
    public let payload: VirtualAppWindowPayload
    public let isDedicatedWindowScene: Bool
    public let onDismissInline: (() -> Void)?

    @StateObject private var session: NativeVirtualAppSession
    @ObservedObject private var prefs = MultiWindowPreferencesStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var hostWindow: UIWindow?
    @State private var showTextInputSheet: Bool = false
    @State private var pendingInputText: String = ""
    @State private var showAppSwitcherSheet: Bool = false
    @State private var showDPISheet: Bool = false
    @State private var showNotificationsSheet: Bool = false
    @State private var activeNotificationHub: AndroidCompanionHubClient? = nil
    @State private var hasStartedSession: Bool = false

    // Compact draggable floating handle & two-level menu state
    @State private var isMenuExpanded: Bool = false
    @State private var isSecondaryExpanded: Bool = false
    @State private var isHandleDimmed: Bool = false
    @State private var handleRatio: CGPoint = MultiWindowPreferencesStore.shared.loadFloatingPositionRatio()
    @State private var dragTranslation: CGSize = .zero
    @State private var dimWorkItem: DispatchWorkItem? = nil

    public init(
        payload: VirtualAppWindowPayload,
        isDedicatedWindowScene: Bool,
        onDismissInline: (() -> Void)? = nil
    ) {
        self.payload = payload
        self.isDedicatedWindowScene = isDedicatedWindowScene
        self.onDismissInline = onDismissInline
        self._session = StateObject(wrappedValue: NativeVirtualAppSession(payload: payload))
    }

    private var windowDisplayTitle: String {
        if payload.deviceDisplayName.isEmpty {
            return session.currentAppLabel
        }
        return "\(session.currentAppLabel) · \(payload.deviceDisplayName)"
    }

    public var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                if isDedicatedWindowScene {
                    VirtualAppSceneConfiguratorView(
                        title: windowDisplayTitle,
                        targetContentIdentifier: payload.targetContentIdentifier
                    ) { window in
                        if hostWindow !== window {
                            hostWindow = window
                        }
                        if let sceneSessionID = window.windowScene?.session.persistentIdentifier {
                            session.attachSceneSessionID(sceneSessionID)
                        }
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                }

                // Native hardware-decoded video layer + touch/scroll/keyboard surface
                NativeVirtualAppDisplayRepresentable(session: session) { window in
                    if let window, hostWindow !== window {
                        hostWindow = window
                    }
                }
                .ignoresSafeArea()

                // Connecting / Disconnected / Error overlay (fully opaque)
                if !session.state.isStreaming {
                    statusOverlayView
                        .transition(.opacity)
                        .zIndex(20)
                }

                // Tap-outside dismiss backdrop when floating menu is expanded
                if isMenuExpanded {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture {
                            collapseFloatingMenu()
                        }
                        .zIndex(25)
                }

                // Compact draggable floating handle + customizable two-level panel
                floatingMenuLayer(in: geometry)
                    .zIndex(30)

                // Transparent floating live DPI preview bar (never covers the screen with a modal sheet)
                if showDPISheet {
                    VirtualDisplayDPIOverlay(
                        session: session,
                        hostWindow: hostWindow,
                        onClose: {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                showDPISheet = false
                            }
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(35)
                }
            }
            .onAppear {
                if let sceneSessionID = hostWindow?.windowScene?.session.persistentIdentifier {
                    session.attachSceneSessionID(sceneSessionID)
                }
                guard !hasStartedSession else { return }
                hasStartedSession = true
                let scale = hostWindow?.screen.scale ?? UIScreen.main.scale
                session.start(initialViewportSizePoints: geometry.size, scale: scale)
                scheduleHandleDim()
            }
            .onDisappear {
                dimWorkItem?.cancel()
                // Dedicated iPadOS window scenes are deterministically torn down by close button,
                // ActiveVirtualWindowsSheet, or `UIScene.didDisconnectNotification` — never prematurely
                // stopped on transient SwiftUI layout transitions. Inline iPhone sheets stop on disappear.
                if !isDedicatedWindowScene {
                    session.stop()
                }
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active {
                    session.handleSceneBecameActive()
                } else if newPhase == .background {
                    session.handleSceneEnteredBackground()
                }
            }
        }
        .statusBarHidden(false)
        .sheet(isPresented: $showTextInputSheet) {
            textInputSheetView
        }
        .sheet(isPresented: $showAppSwitcherSheet) {
            inWindowAppSwitcherSheet
        }
        .sheet(isPresented: $showNotificationsSheet) {
            if let hub = activeNotificationHub {
                DeviceNotificationsSheet(
                    hub: hub,
                    serial: hub.serial,
                    onOpenAppPackage: { pkg, appName in
                        showNotificationsSheet = false
                        let targetPayload = VirtualAppWindowPayload(
                            sessionID: payload.sessionID,
                            host: payload.host,
                            port: payload.port,
                            packageName: pkg,
                            appLabel: appName,
                            deviceDisplayName: payload.deviceDisplayName,
                            useTailscale: payload.useTailscale,
                            forceStopBeforeStart: true,
                            userId: 0
                        )
                        MultiWindowVirtualAppOpener.open(payload: targetPayload) { _ in
                            session.switchApp(
                                to: RemoteAndroidApp(packageName: pkg, displayName: appName, isSystemApp: false),
                                forceStop: true
                            )
                        }
                    }
                )
                .onAppear { hub.retainSubscription() }
                .onDisappear {
                    hub.releaseSubscription()
                    activeNotificationHub = nil
                }
            }
        }
    }

    // MARK: - Compact Floating Handle & Customizable Two-Level Menu

    private func floatingMenuLayer(in geometry: GeometryProxy) -> some View {
        let size = geometry.size
        let safe = geometry.safeAreaInsets
        let margin: CGFloat = 10
        let handleW: CGFloat = 46
        let handleH: CGFloat = 24

        let minX = safe.leading + margin + handleW / 2
        let maxX = max(minX, size.width - safe.trailing - margin - handleW / 2)
        let minY = safe.top + margin + handleH / 2
        let maxY = max(minY, size.height - safe.bottom - margin - handleH / 2)

        let baseX = minX + (maxX - minX) * handleRatio.x
        let baseY = minY + (maxY - minY) * handleRatio.y
        let clampedX = min(max(baseX + dragTranslation.width, minX), maxX)
        let clampedY = min(max(baseY + dragTranslation.height, minY), maxY)

        return ZStack {
            if isMenuExpanded {
                expandedFloatingPanel(
                    anchorPoint: CGPoint(x: clampedX, y: clampedY),
                    containerSize: size,
                    safeInsets: safe
                )
                .transition(.scale(scale: 0.88).combined(with: .opacity))
            } else {
                compactFloatingHandle
                    .position(x: clampedX, y: clampedY)
                    .gesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                cancelHandleDim()
                                dragTranslation = value.translation
                            }
                            .onEnded { value in
                                let finalX = min(max(baseX + value.translation.width, minX), maxX)
                                let finalY = min(max(baseY + value.translation.height, minY), maxY)
                                let newRatio = CGPoint(
                                    x: maxX > minX ? (finalX - minX) / (maxX - minX) : 0.9,
                                    y: maxY > minY ? (finalY - minY) / (maxY - minY) : 0.85
                                )
                                handleRatio = newRatio
                                dragTranslation = .zero
                                prefs.saveFloatingPositionRatio(newRatio)
                                scheduleHandleDim()
                            }
                    )
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: isMenuExpanded)
        .animation(.spring(response: 0.26, dampingFraction: 0.84), value: isSecondaryExpanded)
    }

    private var compactFloatingHandle: some View {
        let metricsText = (prefs.showLiveTelemetryInFloatingBar && session.state.isStreaming)
            ? VirtualStreamTelemetryFormatter.formatCompactHandleMetrics(
                bitrateKbps: session.currentBitrateKbps,
                rttMs: session.currentTransportRTTMs
            )
            : ""
        return Button {
            ScrcpyHaptics.lightImpact()
            cancelHandleDim()
            isMenuExpanded = true
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 6, height: 6)
                if !metricsText.isEmpty {
                    Text(metricsText)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                } else {
                    Capsule()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: 18, height: 3.5)
                }
            }
            .padding(.horizontal, metricsText.isEmpty ? 0 : 9)
            .frame(minWidth: 46, minHeight: 24)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
            )
            .environment(\.colorScheme, .dark)
            .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .opacity(isHandleDimmed ? 0.34 : 0.86)
        .accessibilityLabel(Text("Floating Controls"))
    }

    @ViewBuilder
    private func expandedFloatingPanel(
        anchorPoint: CGPoint,
        containerSize: CGSize,
        safeInsets: EdgeInsets
    ) -> some View {
        let primaryItems = prefs.primaryFloatingControls
        let secondaryItems = prefs.secondaryFloatingControls
        let isVertical = (prefs.floatingExpandDirection == .vertical)

        let panelContent = Group {
            if isVertical {
                verticalMenuContent(primary: primaryItems, secondary: secondaryItems)
            } else {
                horizontalMenuContent(primary: primaryItems, secondary: secondaryItems)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)

        // Position near the handle while keeping 100% inside safe area
        let horizontalAlign: Alignment = anchorPoint.x < containerSize.width * 0.5 ? .leading : .trailing
        let verticalAlign: Alignment = anchorPoint.y < containerSize.height * 0.5 ? .top : .bottom
        let cornerAlignment: Alignment = {
            switch (horizontalAlign, verticalAlign) {
            case (.leading, .top): return .topLeading
            case (.trailing, .top): return .topTrailing
            case (.leading, .bottom): return .bottomLeading
            default: return .bottomTrailing
            }
        }()

        ZStack(alignment: cornerAlignment) {
            Color.clear
            panelContent
                .padding(.top, safeInsets.top + 10)
                .padding(.bottom, safeInsets.bottom + 12)
                .padding(.leading, safeInsets.leading + 10)
                .padding(.trailing, safeInsets.trailing + 10)
        }
        .frame(width: containerSize.width, height: containerSize.height)
    }

    private func horizontalMenuContent(
        primary: [FloatingControlItem],
        secondary: [FloatingControlItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Level 1: Customizable primary controls + fold button + collapse + close
            HStack(spacing: 6) {
                ForEach(primary) { item in
                    floatingControlButton(item, compact: true)
                }

                if !secondary.isEmpty {
                    foldToggleButton(isVertical: false)
                }

                Divider()
                    .frame(height: 22)
                    .background(Color.white.opacity(0.22))

                Button {
                    collapseFloatingMenu()
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Minimize Controls"))

                Button {
                    closeThisWindow()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.82), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close Window"))
            }

            // Level 2: Folded secondary controls & window status
            if isSecondaryExpanded {
                Divider()
                    .background(Color.white.opacity(0.18))

                VStack(alignment: .leading, spacing: 8) {
                    statusHeaderRow

                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(64), spacing: 6), count: min(max(3, primary.count + 1), 5)),
                        spacing: 8
                    ) {
                        ForEach(secondary) { item in
                            floatingSecondaryTile(item)
                        }
                    }

                    quickDirectionAndReconnectFooter
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func verticalMenuContent(
        primary: [FloatingControlItem],
        secondary: [FloatingControlItem]
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            // Level 2 drawer opens cleanly beside Level 1 column when expanded
            if isSecondaryExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    statusHeaderRow

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(
                            columns: [GridItem(.fixed(66), spacing: 6), GridItem(.fixed(66), spacing: 6)],
                            spacing: 8
                        ) {
                            ForEach(secondary) { item in
                                floatingSecondaryTile(item)
                            }
                        }
                    }
                    .frame(maxHeight: 280)

                    quickDirectionAndReconnectFooter
                }
                .frame(width: 142)
                .padding(.trailing, 4)
                .transition(.opacity.combined(with: .move(edge: .trailing)))

                Divider()
                    .frame(maxHeight: 320)
                    .background(Color.white.opacity(0.18))
            }

            // Level 1 vertical column: customizable primary controls + fold toggle + collapse + close
            VStack(spacing: 6) {
                ForEach(primary) { item in
                    floatingControlButton(item, compact: true)
                }

                if !secondary.isEmpty {
                    foldToggleButton(isVertical: true)
                }

                Divider()
                    .frame(width: 24)
                    .background(Color.white.opacity(0.22))

                Button {
                    collapseFloatingMenu()
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Minimize Controls"))

                Button {
                    closeThisWindow()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.red.opacity(0.82), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close Window"))
            }
        }
    }

    private func foldToggleButton(isVertical: Bool) -> some View {
        Button {
            ScrcpyHaptics.selectionChanged()
            isSecondaryExpanded.toggle()
        } label: {
            Image(systemName: isVertical
                  ? (isSecondaryExpanded ? "chevron.right" : "chevron.left")
                  : (isSecondaryExpanded ? "chevron.up" : "chevron.down"))
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(isSecondaryExpanded ? .cyan : .white)
                .frame(width: 34, height: 34)
                .background(
                    (isSecondaryExpanded ? Color.cyan.opacity(0.22) : Color.white.opacity(0.12)),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("More Controls"))
    }

    private func effectiveSymbolName(for item: FloatingControlItem) -> String {
        if item == .audio {
            return session.audioState.isActive ? "speaker.wave.2.fill" : "speaker.slash.fill"
        }
        return item.symbolName
    }

    private func isControlHighlighted(_ item: FloatingControlItem) -> Bool {
        if item == .autoFit { return session.isAutoResizeEnabled }
        if item == .audio { return session.audioState.isActive }
        return false
    }

    private func floatingControlButton(_ item: FloatingControlItem, compact: Bool) -> some View {
        let isHighlighted = isControlHighlighted(item)
        let activeColor: Color = (item == .audio) ? .green : .cyan
        return Image(systemName: effectiveSymbolName(for: item))
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(isHighlighted ? activeColor : .white)
            .frame(width: compact ? 36 : 40, height: compact ? 36 : 40)
            .background(
                (isHighlighted ? activeColor.opacity(0.22) : Color.white.opacity(0.11)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                triggerControlItem(item, longPress: false)
            }
            .onLongPressGesture(minimumDuration: 0.45) {
                if item.supportsLongPress {
                    triggerControlItem(item, longPress: true)
                }
            }
            .accessibilityLabel(Text(item.localizedTitle))
    }

    private func floatingSecondaryTile(_ item: FloatingControlItem) -> some View {
        let isHighlighted = isControlHighlighted(item)
        let activeColor: Color = (item == .audio) ? .green : .cyan
        return VStack(spacing: 4) {
            Image(systemName: effectiveSymbolName(for: item))
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(isHighlighted ? activeColor : .white)
            Text(item == .dpi ? "\(session.activeDPI) DPI" : item.localizedTitle)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.white.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(width: 64, height: 48)
        .background(
            (isHighlighted ? activeColor.opacity(0.20) : Color.white.opacity(0.09)),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            triggerControlItem(item, longPress: false)
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            if item.supportsLongPress {
                triggerControlItem(item, longPress: true)
            }
        }
    }

    private var statusHeaderRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 7, height: 7)
                Text(session.currentAppLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if session.videoSize.width > 0 {
                    let rateText = session.currentBitrateKbps > 0
                        ? " · \(VirtualStreamTelemetryFormatter.formatBitrateLong(kbps: session.currentBitrateKbps))"
                        : ""
                    Text("\(Int(session.videoSize.width))×\(Int(session.videoSize.height)) · \(session.activeDPI)dpi · \(session.currentFPS)fps\(rateText)")
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }

            if session.state.isStreaming && (session.currentDecodeLatencyMs > 0 || session.currentFrameIntervalMs > 0 || session.currentTransportRTTMs > 0) {
                HStack(spacing: 8) {
                    if session.currentDecodeLatencyMs > 0 {
                        Text(String(format: NSLocalizedString("Decode %.1fms", comment: "Decode latency metric"), session.currentDecodeLatencyMs))
                    }
                    if session.currentFrameIntervalMs > 0 {
                        Text(String(format: NSLocalizedString("Frame %.1fms", comment: "Frame interval metric"), session.currentFrameIntervalMs))
                    }
                    if session.currentTransportRTTMs > 0 {
                        Text(String(format: NSLocalizedString("RTT %.0fms", comment: "Transport RTT metric"), session.currentTransportRTTMs))
                    }
                }
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundColor(.cyan.opacity(0.9))
                .lineLimit(1)
            }
        }
    }

    private var quickDirectionAndReconnectFooter: some View {
        HStack(spacing: 6) {
            Button {
                ScrcpyHaptics.selectionChanged()
                prefs.floatingExpandDirection = (prefs.floatingExpandDirection == .horizontal) ? .vertical : .horizontal
            } label: {
                Label(
                    prefs.floatingExpandDirection == .horizontal
                        ? NSLocalizedString("Vertical", comment: "Switch to vertical")
                        : NSLocalizedString("Horizontal", comment: "Switch to horizontal"),
                    systemImage: prefs.floatingExpandDirection == .horizontal ? "rectangle.split.1x2" : "rectangle.split.3x1"
                )
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.11), in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                collapseFloatingMenu()
                session.restart()
            } label: {
                Label("Reconnect", systemImage: "bolt.horizontal.circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func triggerControlItem(_ item: FloatingControlItem, longPress: Bool) {
        if longPress {
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        } else {
            ScrcpyHaptics.lightImpact()
        }

        switch item {
        case .back:
            session.sendBack()
        case .home:
            session.sendHome()
        case .recents:
            session.sendAppSwitcher()
        case .rotate:
            session.rotateDisplay(inWindow: hostWindow)
        case .dpi:
            collapseFloatingMenu()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                showDPISheet = true
            }
        case .audio:
            session.toggleAudio(inWindow: hostWindow)
        case .notifications:
            collapseFloatingMenu()
            activeNotificationHub = AndroidCompanionHubRegistry.shared.client(forSerial: session.resolvedSerial)
            showNotificationsSheet = true
        case .forceStop:
            collapseFloatingMenu()
            session.forceStopCurrentApp(inWindow: hostWindow)
        case .switchApp:
            collapseFloatingMenu()
            showAppSwitcherSheet = true
        case .handBack:
            collapseFloatingMenu()
            session.handBackToPhoneMainDisplay(inWindow: hostWindow) {
                closeThisWindow()
            }
        case .textInput:
            collapseFloatingMenu()
            showTextInputSheet = true
        case .pasteClipboard:
            if let clip = UIPasteboard.general.string, !clip.isEmpty {
                session.pasteText(clip)
            }
            collapseFloatingMenu()
        case .screenshot:
            collapseFloatingMenu()
            session.captureDeviceScreenshot(inWindow: hostWindow)
        case .volumeUp:
            session.tapKeycode(AndroidKeycode.volumeUp.rawValue, holdMs: longPress ? 550 : 35)
        case .volumeDown:
            session.tapKeycode(AndroidKeycode.volumeDown.rawValue, holdMs: longPress ? 550 : 35)
        case .power:
            session.tapKeycode(AndroidKeycode.power.rawValue, holdMs: longPress ? 700 : 35)
        case .autoFit:
            session.setAutoResizeEnabled(!session.isAutoResizeEnabled)
        case .refreshVideo:
            session.resetVideo()
            collapseFloatingMenu()
        }
    }

    private func collapseFloatingMenu() {
        isSecondaryExpanded = false
        isMenuExpanded = false
        scheduleHandleDim()
    }

    private func cancelHandleDim() {
        dimWorkItem?.cancel()
        dimWorkItem = nil
        isHandleDimmed = false
    }

    private func scheduleHandleDim() {
        dimWorkItem?.cancel()
        let item = DispatchWorkItem {
            if !isMenuExpanded {
                withAnimation(.easeInOut(duration: 0.35)) {
                    isHandleDimmed = true
                }
            }
        }
        dimWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    private var statusIndicatorColor: Color {
        switch session.state {
        case .streaming: return .green
        case .connecting: return .orange
        case .idle, .disconnected, .failed: return .red
        }
    }

    // MARK: - Connection / Error Overlay

    private var statusOverlayView: some View {
        VStack(spacing: 16) {
            if let realIcon = AndroidAppIconCache.shared.cachedIcon(forPackage: payload.packageName) {
                Image(uiImage: realIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 68, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(AppBadgeColorPalette.gradient(for: payload.packageName))
                        .frame(width: 68, height: 68)
                    Text(String(session.currentAppLabel.prefix(1)).uppercased())
                        .font(.title.weight(.bold))
                        .foregroundColor(.white)
                }
            }

            Text(session.currentAppLabel)
                .font(.title3.weight(.semibold))
                .foregroundColor(.white)

            if !payload.deviceDisplayName.isEmpty {
                Text(payload.deviceDisplayName)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.7))
            }

            switch session.state {
            case .idle:
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text(NSLocalizedString("Starting virtual window...", comment: "Starting virtual window"))
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 4)

            case .connecting(let msg):
                VStack(spacing: 10) {
                    if session.reconnectionPhase.isRecovering {
                        Label(session.reconnectionPhase.localizedHeadline, systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                    }
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text(msg.isEmpty ? NSLocalizedString("Starting virtual window...", comment: "Starting virtual window") : msg)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 4)

            case .disconnected(let reason):
                VStack(spacing: 12) {
                    Text(reason ?? NSLocalizedString("Virtual window disconnected", comment: "Disconnected status"))
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)

                    HStack(spacing: 12) {
                        Button {
                            session.restart()
                        } label: {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)

                        Button(role: .destructive) {
                            closeThisWindow()
                        } label: {
                            Label("Close Window", systemImage: "xmark")
                        }
                        .buttonStyle(.bordered)
                    }
                }

            case .failed(let message):
                VStack(spacing: 12) {
                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)

                    HStack(spacing: 12) {
                        Button {
                            session.restart()
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)

                        Button(role: .destructive) {
                            closeThisWindow()
                        } label: {
                            Label("Close Window", systemImage: "xmark")
                        }
                        .buttonStyle(.bordered)
                    }
                }

            case .streaming:
                EmptyView()
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.07).ignoresSafeArea())
    }

    // MARK: - Text Input Sheet

    @ViewBuilder
    private var textInputSheetView: some View {
        let content = NavigationView {
            VStack(spacing: 16) {
                if #available(iOS 16.0, *) {
                    TextField("Type text to send to Android app...", text: $pendingInputText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(3...6)
                        .padding(.horizontal)
                } else {
                    TextField("Type text to send to Android app...", text: $pendingInputText)
                        .textFieldStyle(.roundedBorder)
                        .padding(.horizontal)
                }

                HStack(spacing: 12) {
                    Button {
                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                            session.pasteText(clip)
                            showTextInputSheet = false
                        }
                    } label: {
                        Label("Paste Clipboard", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        let text = pendingInputText
                        guard !text.isEmpty else { return }
                        session.sendText(text)
                        pendingInputText = ""
                        showTextInputSheet = false
                    } label: {
                        Label("Send", systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pendingInputText.isEmpty)
                }
                .padding(.horizontal)

                Spacer()
            }
            .padding(.top, 20)
            .navigationTitle("Send Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showTextInputSheet = false
                    }
                }
            }
        }
        if #available(iOS 16.0, *) {
            content.presentationDetents([.medium])
        } else {
            content
        }
    }

    // MARK: - In-Window App Switcher Sheet

    private var inWindowAppSwitcherSheet: some View {
        NavigationView {
            DeviceAppLauncherView(
                sessionID: payload.sessionID,
                host: payload.host,
                port: payload.port,
                deviceDisplayName: payload.deviceDisplayName,
                useTailscale: payload.useTailscale,
                mode: .switchInsideExistingWindow { selectedApp, forceStop in
                    session.switchApp(to: selectedApp, forceStop: forceStop)
                    showAppSwitcherSheet = false
                },
                onDismiss: {
                    showAppSwitcherSheet = false
                }
            )
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    // MARK: - Close Window

    private func closeThisWindow() {
        ScrcpyHaptics.lightImpact()
        session.stop()

        if isDedicatedWindowScene,
           let sceneSession = hostWindow?.windowScene?.session,
           UIApplication.shared.supportsMultipleScenes {
            let options = UIWindowSceneDestructionRequestOptions()
            options.windowDismissalAnimation = .standard
            UIApplication.shared.requestSceneSessionDestruction(sceneSession, options: options) { error in
                print("⚠️ [NativeVirtualAppWindowView] Scene destruction failed: \(error.localizedDescription)")
            }
        } else {
            onDismissInline?()
        }
    }
}

// MARK: - Shared App Icon Badge Color Palette

public enum AppBadgeColorPalette {
    private static let palette: [(Color, Color)] = [
        (Color(red: 0.16, green: 0.52, blue: 0.96), Color(red: 0.08, green: 0.34, blue: 0.80)),
        (Color(red: 0.14, green: 0.72, blue: 0.45), Color(red: 0.06, green: 0.50, blue: 0.32)),
        (Color(red: 0.96, green: 0.42, blue: 0.28), Color(red: 0.80, green: 0.22, blue: 0.22)),
        (Color(red: 0.56, green: 0.36, blue: 0.94), Color(red: 0.38, green: 0.20, blue: 0.76)),
        (Color(red: 0.95, green: 0.62, blue: 0.14), Color(red: 0.82, green: 0.38, blue: 0.08)),
        (Color(red: 0.12, green: 0.68, blue: 0.78), Color(red: 0.06, green: 0.46, blue: 0.62)),
        (Color(red: 0.90, green: 0.30, blue: 0.56), Color(red: 0.68, green: 0.16, blue: 0.42)),
    ]

    public static func gradient(for packageName: String) -> LinearGradient {
        let lower = packageName.lowercased()
        if lower.contains("tencent.mm") {
            return LinearGradient(colors: [Color(red: 0.13, green: 0.76, blue: 0.36), Color(red: 0.05, green: 0.56, blue: 0.24)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if lower.contains("bili") {
            return LinearGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.60), Color(red: 0.86, green: 0.26, blue: 0.44)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if lower.contains("youtube") || lower.contains("xhs") {
            return LinearGradient(colors: [Color(red: 0.96, green: 0.22, blue: 0.24), Color(red: 0.74, green: 0.10, blue: 0.16)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if lower.contains("alipay") || lower.contains("zhihu") || lower.contains("telegram") || lower.contains("lark") {
            return LinearGradient(colors: [Color(red: 0.12, green: 0.56, blue: 0.98), Color(red: 0.05, green: 0.36, blue: 0.82)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }

        var hash: UInt64 = 5381
        for byte in packageName.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let pair = palette[Int(hash % UInt64(palette.count))]
        return LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    public static func symbolName(for packageName: String, isSystemApp: Bool) -> String? {
        let lower = packageName.lowercased()
        if lower.contains("settings") { return "gearshape.fill" }
        if lower.contains("camera") { return "camera.fill" }
        if lower.contains("chrome") || lower.contains("firefox") || lower.contains("browser") || lower.contains("emmx") || lower.contains("quark") {
            return "globe"
        }
        if lower.contains("music") || lower.contains("spotify") { return "music.note" }
        if lower.contains("maps") || lower.contains("minimap") { return "map.fill" }
        if lower.contains("tencent.mm") || lower.contains("telegram") || lower.contains("whatsapp") || lower.contains("mobileqq") || lower.contains("lark") || lower.contains("wework") || lower.contains("rimet") {
            return "bubble.left.and.bubble.right.fill"
        }
        if lower.contains("youtube") || lower.contains("bili") || lower.contains("qqlive") || lower.contains("qiyi") || lower.contains("netflix") || lower.contains("aweme") {
            return "play.rectangle.fill"
        }
        if lower.contains("termux") { return "terminal.fill" }
        if lower.contains("docs") || lower.contains("wps") || lower.contains("office") { return "doc.text.fill" }
        if isSystemApp { return "gearshape.2.fill" }
        return nil
    }
}

// MARK: - Active Virtual Windows Manager Sheet

/// Lists every open or backgrounded virtual Android app window with live status,
/// SCID, virtual display ID, audio state, bring-to-front focus, per-window force close,
/// and one-tap close-all + remote `scrcpy-server` cleanup.
public struct ActiveVirtualWindowsSheet: View {
    @ObservedObject private var tracker = NativeVirtualAppWindowTracker.shared
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        NavigationView {
            List {
                if tracker.orderedRecords.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "macwindow.badge.plus")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text(NSLocalizedString("No active virtual windows", comment: "Empty active windows list"))
                            .font(.headline)
                        Text(NSLocalizedString("All virtual app windows and their remote display sessions are closed.", comment: "All virtual windows closed detail"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(tracker.orderedRecords) { record in
                            windowRow(record)
                        }
                    } header: {
                        Text(String(format: NSLocalizedString("%d Active Windows", comment: "Active virtual windows count"), tracker.activeCount))
                    } footer: {
                        Text(NSLocalizedString("Force-closing a window immediately shuts down its sockets, audio stream, and remote Android virtual display process.", comment: "Force close explanation footer"))
                    }

                    Section {
                        Button(role: .destructive) {
                            ScrcpyHaptics.mediumImpact()
                            _ = tracker.closeAllWindowsAndCleanupRemote()
                        } label: {
                            HStack {
                                Spacer()
                                Label(
                                    NSLocalizedString("Close All Windows & Clean Remote", comment: "Close all windows button"),
                                    systemImage: "xmark.circle.fill"
                                )
                                .font(.body.weight(.semibold))
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(NSLocalizedString("Active Windows", comment: "Active windows sheet title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("Done", comment: "Done button")) {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func windowRow(_ record: NativeVirtualAppWindowRecord) -> some View {
        HStack(spacing: 12) {
            statusBadgeDot(for: record)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.appLabel)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if record.isAudioActive {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                }

                Text(subtitleText(for: record))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(statusText(for: record))
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(statusColor(for: record))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(statusColor(for: record).opacity(0.14), in: Capsule())

                    if !record.scidHex.isEmpty {
                        Text("scid=\(record.scidHex)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    if let vdId = record.virtualDisplayId, !vdId.isEmpty {
                        Text("vd=\(vdId)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer(minLength: 4)

            if UIApplication.shared.supportsMultipleScenes {
                Button {
                    ScrcpyHaptics.lightImpact()
                    tracker.focusWindow(windowInstanceID: record.windowInstanceID)
                    dismiss()
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.body.weight(.medium))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(NSLocalizedString("Focus Window", comment: "Focus virtual window")))
            }

            Button(role: .destructive) {
                ScrcpyHaptics.mediumImpact()
                tracker.forceClose(windowInstanceID: record.windowInstanceID, destroySceneSession: true)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundColor(.red.opacity(0.85))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(NSLocalizedString("Force Close", comment: "Force close virtual window")))
        }
        .padding(.vertical, 4)
    }

    private func subtitleText(for record: NativeVirtualAppWindowRecord) -> String {
        let device = record.payload.deviceDisplayName.isEmpty ? record.serial : record.payload.deviceDisplayName
        return "\(device) · \(record.payload.packageName)"
    }

    private func statusText(for record: NativeVirtualAppWindowRecord) -> String {
        if record.isBackgrounded {
            return NSLocalizedString("Backgrounded", comment: "Window state backgrounded")
        }
        switch record.state {
        case .streaming:
            return NSLocalizedString("Streaming", comment: "Window state streaming")
        case .connecting:
            return NSLocalizedString("Connecting", comment: "Window state connecting")
        case .failed:
            return NSLocalizedString("Error", comment: "Window state error")
        case .disconnected:
            return NSLocalizedString("Disconnected", comment: "Window state disconnected")
        case .idle:
            return NSLocalizedString("Idle", comment: "Window state idle")
        }
    }

    private func statusColor(for record: NativeVirtualAppWindowRecord) -> Color {
        if record.isBackgrounded { return .orange }
        switch record.state {
        case .streaming: return .green
        case .connecting: return .blue
        case .failed, .disconnected: return .red
        case .idle: return .secondary
        }
    }

    private func statusBadgeDot(for record: NativeVirtualAppWindowRecord) -> some View {
        Circle()
            .fill(statusColor(for: record))
            .frame(width: 10, height: 10)
    }
}
