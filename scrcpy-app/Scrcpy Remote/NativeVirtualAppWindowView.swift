//
//  NativeVirtualAppWindowView.swift
//  Scrcpy Remote
//
//  Standalone multi-window view hosting an independent `NativeVirtualAppSession`:
//  - Renders hardware-decoded Android app video edge-to-edge inside its own `UIWindowScene`.
//  - Sets `windowScene.title = "<App> · <Device>"` and isolates `activationConditions`
//    so Stage Manager / iPadOS desktop shows each Android app as a distinct native window.
//  - Provides a compact, collapsible floating control pill (Back, Home, Recents, Text/Paste,
//    Rotate, Device Screenshot to Android Photos, Hardware Keys, Switch App, Auto-Fit, Close).
//  - Cleanly shuts down ONLY this window's `scrcpy-server` when closed without affecting
//    any other running windows.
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
        RemoteAppLaunchService.shared.recordRecent(packageName: fresh.packageName)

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
        // Only match this exact window instance so dragging another app always spawns a new scene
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
    @Environment(\.scenePhase) private var scenePhase

    @State private var hostWindow: UIWindow?
    @State private var isToolbarExpanded: Bool = false
    @State private var showTextInputSheet: Bool = false
    @State private var pendingInputText: String = ""
    @State private var showAppSwitcherSheet: Bool = false
    @State private var hasStartedSession: Bool = false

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

                // Connecting / Disconnected / Error overlay (fully opaque to avoid flicker)
                if !session.state.isStreaming {
                    statusOverlayView
                        .transition(.opacity)
                        .zIndex(20)
                }

                // Minimal collapsible floating toolbar pinned at top safe area
                VStack {
                    floatingControlBar
                        .padding(.top, 8)
                        .padding(.horizontal, 12)
                    Spacer()
                }
                .zIndex(30)
            }
            .onAppear {
                guard !hasStartedSession else { return }
                hasStartedSession = true
                let scale = hostWindow?.screen.scale ?? UIScreen.main.scale
                session.start(initialViewportSizePoints: geometry.size, scale: scale)
            }
            .onDisappear {
                session.stop()
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active && session.state.isStreaming {
                    session.resetVideo()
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
    }

    // MARK: - Compact Collapsible Floating Control Bar

    private var floatingControlBar: some View {
        HStack(spacing: 8) {
            if isToolbarExpanded {
                expandedControls
            } else {
                collapsedControlPill
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: isToolbarExpanded)
    }

    private var collapsedControlPill: some View {
        HStack(spacing: 8) {
            Button {
                ScrcpyHaptics.lightImpact()
                isToolbarExpanded = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 7, height: 7)
                    Text(session.currentAppLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .frame(maxWidth: 130, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            // Quick Back & Close pills always one tap away
            HStack(spacing: 6) {
                Button {
                    ScrcpyHaptics.lightImpact()
                    session.sendBack()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                        .environment(\.colorScheme, .dark)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Back"))

                Button {
                    closeThisWindow()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.72), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close Window"))
            }
        }
    }

    private var expandedControls: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Collapse button + title/resolution info
                Button {
                    ScrcpyHaptics.lightImpact()
                    isToolbarExpanded = false
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusIndicatorColor)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.currentAppLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            if session.videoSize.width > 0 {
                                Text("\(Int(session.videoSize.width))×\(Int(session.videoSize.height)) · \(session.currentFPS) FPS")
                                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                                    .foregroundColor(.white.opacity(0.7))
                            }
                        }
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)

                Divider()
                    .frame(height: 18)
                    .background(Color.white.opacity(0.25))

                toolbarIconButton("chevron.backward", label: "Back") {
                    session.sendBack()
                }

                toolbarIconButton("house.fill", label: "Home") {
                    session.sendHome()
                }

                toolbarIconButton("square.on.square", label: "App Switcher") {
                    session.sendAppSwitcher()
                }

                toolbarIconButton("keyboard", label: "Send Text") {
                    showTextInputSheet = true
                }

                toolbarIconButton("rotate.right", label: "Rotate Display") {
                    session.rotateDisplay(inWindow: hostWindow)
                }

                toolbarIconButton("camera.viewfinder", label: "Device Screenshot") {
                    session.captureDeviceScreenshot(inWindow: hostWindow)
                }

                toolbarIconButton("square.grid.2x2", label: "Switch App") {
                    showAppSwitcherSheet = true
                }

                // Collapsible hardware keys & window display options menu
                Menu {
                    Section(header: Text("Hardware Keys")) {
                        Button {
                            session.tapKeycode(AndroidKeycode.volumeUp.rawValue)
                        } label: {
                            Label("Volume Up", systemImage: "speaker.wave.3.fill")
                        }
                        Button {
                            session.tapKeycode(AndroidKeycode.volumeDown.rawValue)
                        } label: {
                            Label("Volume Down", systemImage: "speaker.wave.1.fill")
                        }
                        Button {
                            session.tapKeycode(AndroidKeycode.volumeUp.rawValue, holdMs: 550)
                        } label: {
                            Label("Long Press Volume Up", systemImage: "speaker.plus.fill")
                        }
                        Button {
                            session.tapKeycode(AndroidKeycode.volumeDown.rawValue, holdMs: 550)
                        } label: {
                            Label("Long Press Volume Down", systemImage: "speaker.minus.fill")
                        }
                        Button {
                            session.tapKeycode(AndroidKeycode.power.rawValue)
                        } label: {
                            Label("Power Button", systemImage: "power")
                        }
                        Button {
                            session.tapKeycode(AndroidKeycode.power.rawValue, holdMs: 700)
                        } label: {
                            Label("Long Press Power", systemImage: "power.circle.fill")
                        }
                    }

                    Section(header: Text("Window & Stream")) {
                        Toggle(isOn: Binding(
                            get: { session.isAutoResizeEnabled },
                            set: { session.setAutoResizeEnabled($0) }
                        )) {
                            Label("Auto-Adapt to Window Size", systemImage: "arrow.up.left.and.arrow.down.right")
                        }

                        Button {
                            if let clip = UIPasteboard.general.string, !clip.isEmpty {
                                session.pasteText(clip)
                            }
                        } label: {
                            Label("Paste Clipboard", systemImage: "doc.on.clipboard")
                        }

                        Button {
                            session.resetVideo()
                        } label: {
                            Label("Refresh Video Stream", systemImage: "arrow.clockwise")
                        }

                        Button {
                            session.restart()
                        } label: {
                            Label("Reconnect Window", systemImage: "bolt.horizontal.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                }
                .accessibilityLabel(Text("More Controls"))

                Button {
                    closeThisWindow()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.8), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close Window"))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    private func toolbarIconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            ScrcpyHaptics.lightImpact()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(label)))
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
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(AppBadgeColorPalette.gradient(for: payload.packageName))
                    .frame(width: 68, height: 68)
                Text(String(session.currentAppLabel.prefix(1)).uppercased())
                    .font(.title.weight(.bold))
                    .foregroundColor(.white)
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
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text(msg.isEmpty ? NSLocalizedString("Starting virtual window...", comment: "Starting virtual window") : msg)
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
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
