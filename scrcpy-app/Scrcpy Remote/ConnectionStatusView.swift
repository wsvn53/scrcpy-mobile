//
//  ConnectionStatusView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//

import SwiftUI

/// Maps common low-level C / ADB / scrcpy / libvncserver progress and error messages
/// into user-friendly localized text while preserving diagnostic context on errors.
enum ScrcpyErrorLocalizer {
    private static let missingSentinel = "\u{0000}__SCRCPY_LOCALIZER_MISSING__\u{0000}"

    private static func exactLocalized(_ key: String, bundle: Bundle) -> String? {
        let value = bundle.localizedString(forKey: key, value: missingSentinel, table: nil)
        return value == missingSentinel ? nil : value
    }

    private static func localized(_ key: String, bundle: Bundle) -> String {
        exactLocalized(key, bundle: bundle) ?? key
    }

    static func localizedMessage(for rawMessage: String, bundle: Bundle = .main) -> String {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawMessage }

        // 1. Direct exact lookup (covers static progress & status strings from C/ObjC/Swift layers,
        //    such as "SDL Inited", "Scrcpy connected", "SDL Window Created", "First frame rendered", etc.)
        if let direct = exactLocalized(trimmed, bundle: bundle) {
            return direct
        }

        // 2. Dynamic progress / connection stage messages (IP:port, device name, stage/percentage, etc.)
        if let progress = localizedProgressMessage(for: trimmed, bundle: bundle) {
            return progress
        }

        // 3. Map high-frequency low-level errors to friendly localized hints.
        let lower = trimmed.lowercased()
        let friendlyPrefix: String?
        if lower.contains("unauthorized") || lower.contains("failed to authenticate") {
            friendlyPrefix = localized(
                "ADB device is unauthorized. Please unlock your Android device and accept the USB/Wireless debugging authorization prompt.",
                bundle: bundle
            )
        } else if lower.contains("device offline") || lower.contains("-> offline") {
            friendlyPrefix = localized(
                "ADB device is offline. Please reconnect wireless debugging or toggle ADB on the Android device.",
                bundle: bundle
            )
        } else if lower.contains("connection refused") || lower.contains("econnrefused") {
            friendlyPrefix = localized(
                "Connection refused by target device. Please verify the IP address, port, and that ADB/VNC service is running.",
                bundle: bundle
            )
        } else if lower.contains("timed out") || lower.contains("timeout") || lower.contains("etimedout") {
            friendlyPrefix = localized(
                "Connection timed out. Please check network connectivity, firewall settings, or Tailscale status.",
                bundle: bundle
            )
        } else if lower.contains("no route to host") || lower.contains("network is unreachable") || lower.contains("host is down") || lower.contains("nodename nor servname") {
            friendlyPrefix = localized(
                "Target device is unreachable on the current network. Please check Wi-Fi, IP address, or Tailscale connection.",
                bundle: bundle
            )
        } else if lower.contains("connection reset by peer") || lower.contains("broken pipe") {
            friendlyPrefix = localized(
                "Connection was interrupted by the remote device.",
                bundle: bundle
            )
        } else if lower.contains("could not find any adb device") || lower.contains("no adb devices") {
            friendlyPrefix = localized(
                "No ADB device was found. Please check that wireless debugging is active and reachable.",
                bundle: bundle
            )
        } else {
            friendlyPrefix = nil
        }

        if let prefix = friendlyPrefix, !trimmed.contains(prefix) {
            // Avoid stacking a duplicate network-unreachable hint when ScrcpyADBClient
            // has already appended its own localized guidance block.
            let alreadyHasGuidance =
                trimmed.contains("Tailscale could not reach") ||
                trimmed.contains("Tailscale 无法在 tailnet 内访问") ||
                trimmed.contains("Could not reach the device.") ||
                trimmed.contains("无法连接到目标设备。") ||
                trimmed.contains("Please check and accept the ADB authorization request") ||
                trimmed.contains("请在 Android 设备上查看并允许 ADB 调试授权弹窗")
            if alreadyHasGuidance {
                return trimmed
            }
            return "\(prefix)\n\n\(trimmed)"
        }
        return trimmed
    }

    /// Translates dynamic connection progress sentences emitted by C / ADB / Scrcpy / VNC callbacks.
    private static func localizedProgressMessage(for text: String, bundle: Bundle) -> String? {
        // Case-insensitive exact match for static progress phrases (e.g. "sdl inited", "starting adb...")
        let normalizedKey = text.lowercased()
        let staticAliases: [String: String] = [
            "sdl inited": "SDL Inited",
            "sdl initialized": "SDL Inited",
            "sdl window created": "SDL Window Created",
            "sdl window created successfully": "SDL window created successfully",
            "scrcpy connected": "Scrcpy connected",
            "scrcpy connect failed": "Scrcpy connect failed",
            "scrcpy disconnected": "Scrcpy disconnected",
            "first frame rendered": "First frame rendered",
            "vnc client cleaned up": "VNC client cleaned up",
            "vnc connection cancelled": "VNC connection cancelled",
            "establishing network connection...": "Establishing network connection...",
            "starting adb...": "Starting ADB...",
            "starting adb server...": "Starting ADB...",
            "waiting for device...": "Waiting for device...",
            "authorizing...": "Authorizing...",
            "pushing scrcpy server...": "Pushing scrcpy server...",
            "launching scrcpy...": "Launching scrcpy...",
        ]
        if let canonical = staticAliases[normalizedKey] {
            return localized(canonical, bundle: bundle)
        }

        // 1. "Establishing (network )?connection to <host>:<port>..."
        if let groups = matchRegex(#"^establishing\s+(?:network\s+)?connection\s+to\s+(.+):(\d+)\s*(?:\.{1,3}|…)?$"#, in: text) {
            return String(
                format: localized("Establishing network connection to %@:%@", bundle: bundle),
                groups[0], groups[1]
            )
        }

        // 2. "Connecting to <host>:<port>..."
        if let groups = matchRegex(#"^connecting\s+to\s+(.+):(\d+)\s*(?:\.{1,3}|…)?$"#, in: text) {
            return String(
                format: localized("Connecting to %@:%@", bundle: bundle),
                groups[0], groups[1]
            )
        }

        // 3. "Connecting to <target>..."
        if let groups = matchRegex(#"^connecting\s+to\s+(.+?)\s*(?:\.{1,3}|…)?$"#, in: text) {
            return String(
                format: localized("Connecting to %@", bundle: bundle),
                groups[0]
            )
        }

        // 4. "already connected to <target>"
        if let groups = matchRegex(#"^already\s+connected\s+to\s+(.+?)\s*\.?$"#, in: text) {
            return String(
                format: localized("Already connected to %@", bundle: bundle),
                groups[0]
            )
        }

        // 5. "connected to <target>"
        if let groups = matchRegex(#"^connected\s+to\s+(.+?)\s*\.?$"#, in: text) {
            return String(
                format: localized("Connected to %@", bundle: bundle),
                groups[0]
            )
        }

        // 6. "Pushing scrcpy server (<percent>)..." or "Pushing scrcpy server... <percent>"
        if let groups = matchRegex(#"^pushing\s+scrcpy(?:-|\s+)server(?:\s*\((\d{1,3}%)\)|\s*(?:\.{1,3}|…)?\s*(\d{1,3}%))\s*(?:\.{1,3}|…)?$"#, in: text) {
            let progress = groups[0].isEmpty ? groups[1] : groups[0]
            return String(
                format: localized("Pushing scrcpy server (%@)...", bundle: bundle),
                progress
            )
        }
        if matchRegex(#"^pushing\s+scrcpy(?:-|\s+)server\s*(?:\.{1,3}|…)?$"#, in: text) != nil {
            return localized("Pushing scrcpy server...", bundle: bundle)
        }

        // 7. "Launching scrcpy on <device>..." or "Launching scrcpy..."
        if let groups = matchRegex(#"^launching\s+scrcpy(?:\s+server)?\s+on\s+(.+?)\s*(?:\.{1,3}|…)?$"#, in: text) {
            return String(
                format: localized("Launching scrcpy on %@...", bundle: bundle),
                groups[0]
            )
        }
        if matchRegex(#"^launching\s+scrcpy(?:\s+server)?\s*(?:\.{1,3}|…)?$"#, in: text) != nil {
            return localized("Launching scrcpy...", bundle: bundle)
        }

        // 8. "Waiting for device (<device>)..." or "Waiting for device <device>..."
        if let groups = matchRegex(#"^waiting\s+for\s+device\s*(?:\((.+?)\)|(.+?))\s*(?:\.{1,3}|…)?$"#, in: text) {
            let device = groups[0].isEmpty ? groups[1] : groups[0]
            return String(
                format: localized("Waiting for device (%@)...", bundle: bundle),
                device
            )
        }

        // 9. "Authorizing <device>..."
        if let groups = matchRegex(#"^authorizing\s+(.+?)\s*(?:\.{1,3}|…)?$"#, in: text) {
            return String(
                format: localized("Authorizing %@...", bundle: bundle),
                groups[0]
            )
        }

        // 10. "Establishing <stage>..." (e.g. "Establishing ADB tunnel...", "Establishing video stream (50%)...")
        if let groups = matchRegex(#"^establishing\s+(.+?)\s*(?:\((\d{1,3}%)\))?\s*(?:\.{1,3}|…)?$"#, in: text) {
            let localizedStage = localizedStageName(groups[0], bundle: bundle)
            if groups.count > 1 && !groups[1].isEmpty {
                return String(
                    format: localized("Establishing %@ (%@)...", bundle: bundle),
                    localizedStage, groups[1]
                )
            }
            return String(
                format: localized("Establishing %@...", bundle: bundle),
                localizedStage
            )
        }

        // 11. "Device connect status:\n<serial> -> <rawStatus><tail>"
        if let groups = matchRegex(#"^(?:Device connect status:|设备连接状态：)\n([^\n]+?)\s*->\s*(unauthorized|offline|recovery|bootloader|device|unknown)([\s\S]*)$"#, in: text) {
            let serial = groups[0]
            let rawStatus = groups[1].lowercased()
            let tail = groups[2]
            let statusWord = localized(rawStatus, bundle: bundle)
            return String(
                format: localized("Device connect status:\n%@ -> %@%@", bundle: bundle),
                serial, statusWord, tail
            )
        }

        return nil
    }

    private static func localizedStageName(_ rawStage: String, bundle: Bundle) -> String {
        let lower = rawStage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stageKeyMap: [String: String] = [
            "adb tunnel": "ADB tunnel",
            "adb connection": "ADB connection",
            "video stream": "video stream",
            "audio stream": "audio stream",
            "control channel": "control channel",
            "tailscale tunnel": "Tailscale tunnel",
            "vnc session": "VNC session",
            "vnc connection": "VNC connection",
            "network connection": "network connection",
        ]
        if let canonical = stageKeyMap[lower] {
            return localized(canonical, bundle: bundle)
        }
        return rawStage
    }

    private static func matchRegex(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        var results: [String] = []
        for idx in 1..<match.numberOfRanges {
            let groupRange = match.range(at: idx)
            if groupRange.location != NSNotFound, let swiftRange = Range(groupRange, in: text) {
                results.append(String(text[swiftRange]))
            } else {
                results.append("")
            }
        }
        return results
    }
}

struct ConnectionStatusView: View {
    let session: ScrcpySession
    let connectionStatus: ScrcpyStatus
    let statusMessage: String?
    let onCancel: () -> Void
    
    @ObservedObject private var connectionManager = SessionConnectionManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    
    @State private var animationPhase: Int = 0
    @State private var pulseScale: CGFloat = 1.0
    @State private var rotationAngle: Double = 0
    @State private var glowOpacity: Double = 0.3
    @State private var breathingScale: CGFloat = 1.0
    
    // 使用 State 来控制 Timer 的生命周期
    @State private var isTimerActive: Bool = true
    
    // 添加状态跟踪，用于检测状态变化
    @State private var previousConnectionStatus: ScrcpyStatus?
    
    // 新增：动画重置控制
    @State private var animationResetTrigger: Bool = false
    @State private var currentIconName: String = ""
    @State private var currentIconColor: Color = .gray
    
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    
    var body: some View {
        ZStack {
            // 100% 不透明实底背景（彻底遮挡底层主页内容，兼容浅色/深色模式）
            backgroundGradient
            
            // 主要内容
            VStack(spacing: 14) {
                Spacer()

                // 顶部设备信息
                deviceInfoSection
                
                Spacer()
                
                // 连接状态动画区域
                connectionAnimationSection
                
                // 连接过程状态
                connectionProgressSection
                
                Spacer()
                Spacer()

                // 取消按钮
                cancelButton
                
                Spacer()
            }
            .frame(maxWidth: horizontalSizeClass == .regular ? IPadLayoutMetrics.maxCardContainerWidth : .infinity)
            .padding(.horizontal, horizontalSizeClass == .regular ? 40 : 28)
            .padding(.vertical, 48)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(opaqueBaseBackgroundColor.ignoresSafeArea())
        .ignoresSafeArea()
        .onReceive(timer) { _ in
            // 只有在 Timer 激活且视图仍然需要时才更新动画
            if isTimerActive && shouldContinueAnimating {
                updateAnimations()
            }
        }
        .onAppear {
            // 视图出现时激活 Timer
            isTimerActive = true
            // 初始化动画状态
            resetAnimationState()
            previousConnectionStatus = connectionStatus
            currentIconName = connectionStatusIcon
            currentIconColor = connectionStatusColor
            print("🎭 [ConnectionStatusView] View appeared for session: \(displaySession.title)")
        }
        .onDisappear {
            // 视图消失时停止 Timer 和动画
            isTimerActive = false
            print("🎭 [ConnectionStatusView] View disappeared for session: \(displaySession.title)")
        }
        .onChange(of: connectionStatus) { newStatus in
            // 检测状态变化
            if let previousStatus = previousConnectionStatus, previousStatus != newStatus {
                print("🔄 [ConnectionStatusView] Status changed from \(previousStatus.description) to \(newStatus.description)")
                
                // 获取新的图标信息
                let newIconName = connectionStatusIcon
                let newIconColor = connectionStatusColor
                
                // 只有当图标类型真正发生变化时才重置动画
                let iconTypeChanged = currentIconName != newIconName
                
                if iconTypeChanged {
                    print("🎭 [ConnectionStatusView] Icon type changed from \(currentIconName) to \(newIconName), resetting animation")
                    
                    // 重置动画状态
                    resetAnimationState()
                    
                    // 触发动画重置
                    animationResetTrigger.toggle()
                    
                    // 短暂延迟后重新开始动画（如果需要）
                    if shouldContinueAnimating {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            isTimerActive = true
                        }
                    }
                } else {
                    print("🎭 [ConnectionStatusView] Icon type unchanged (\(currentIconName)), keeping animation smooth")
                }
                
                // 更新当前图标信息
                currentIconName = newIconName
                currentIconColor = newIconColor
            }
            
            // 更新前一个状态
            previousConnectionStatus = newStatus
            
            // 当连接成功时，准备停止动画
            if newStatus.isFullyConnected {
                print("✅ [ConnectionStatusView] Connection successful, preparing to stop animations")
                // 延迟停止 Timer，给用户一个短暂的视觉反馈
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    isTimerActive = false
                    print("⏹️ [ConnectionStatusView] Stopped animations after successful connection")
                }
            } else if newStatus == ScrcpyStatusConnectingFailed {
                // 连接失败时，保持动画一段时间让用户看到错误信息
                print("❌ [ConnectionStatusView] Connection failed, keeping animations for error visibility")
                // 延迟停止动画，给用户时间看到错误信息
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    isTimerActive = false
                    print("⏹️ [ConnectionStatusView] Stopped animations after connection failure")
                }
            }
        }
    }
    
    // MARK: - Animation Reset Function
    private func resetAnimationState() {
        withAnimation(.easeInOut(duration: 0.2)) {
            pulseScale = 1.0
            breathingScale = 1.0
            rotationAngle = 0
            glowOpacity = 0.3
        }
        animationPhase = 0
        print("🔄 [ConnectionStatusView] Animation state reset")
    }
    
    // MARK: - Computed Properties
    
    /// 获取要显示的会话信息（优先使用connectingSession，如果没有则使用传入的session）
    private var displaySession: ScrcpySession {
        if let connectingSessionModel = connectionManager.connectingSession {
            return ScrcpySession(sessionModel: connectingSessionModel)
        }
        return session
    }
    
    /// 判断是否应该继续运行动画
    private var shouldContinueAnimating: Bool {
        // 只有在连接中或连接失败时才继续动画
        // 连接失败时也继续动画，给用户时间看到错误信息
        return connectionStatus.isConnecting
    }
    
    // MARK: - Opaque Theme Colors

    /// 100% opaque base background color guaranteeing zero bleed-through of underlying views.
    private var opaqueBaseBackgroundColor: Color {
        if colorScheme == .dark {
            return Color(red: 0.05, green: 0.055, blue: 0.085)
        } else {
            return Color(UIColor.systemGroupedBackground)
        }
    }

    private var primaryTextColor: Color {
        colorScheme == .dark ? .white : .primary
    }

    private var secondaryTextColor: Color {
        colorScheme == .dark ? .white.opacity(0.74) : .secondary
    }

    private var brandAccentColor: Color {
        displaySession.brandProfile.badgeTintColor
    }

    // MARK: - Background Gradient
    private var backgroundGradient: some View {
        let isDark = colorScheme == .dark
        let accent = displaySession.brandProfile.accentColor

        return ZStack {
            // Layer 1: 100% opaque solid foundation (never transparent)
            opaqueBaseBackgroundColor

            // Layer 2: Subtle vertical depth wash (still over 100% solid base)
            LinearGradient(
                gradient: Gradient(colors: isDark
                    ? [
                        Color(red: 0.07, green: 0.075, blue: 0.115),
                        Color(red: 0.045, green: 0.05, blue: 0.08),
                        Color(red: 0.03, green: 0.032, blue: 0.055)
                    ]
                    : [
                        Color(red: 0.965, green: 0.97, blue: 0.985),
                        Color(red: 0.945, green: 0.95, blue: 0.97)
                    ]
                ),
                startPoint: .top,
                endPoint: .bottom
            )

            // Layer 3: Soft brand ambient aura behind the top device logo
            RadialGradient(
                gradient: Gradient(colors: [
                    accent.opacity(isDark ? 0.24 : 0.11),
                    accent.opacity(isDark ? 0.07 : 0.03),
                    Color.clear
                ]),
                center: UnitPoint(x: 0.5, y: 0.24),
                startRadius: 16,
                endRadius: 320
            )

            // Layer 4: Gentle radial breathing glow around the connection spinner
            if isTimerActive && shouldContinueAnimating {
                RadialGradient(
                    gradient: Gradient(colors: [
                        accent.opacity(isDark ? 0.18 : 0.09),
                        Color.clear
                    ]),
                    center: .center,
                    startRadius: 12,
                    endRadius: 280
                )
                .scaleEffect(pulseScale)
                .opacity(glowOpacity)
                .animation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), value: pulseScale)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Device Info Section
    private var deviceInfoSection: some View {
        let isDark = colorScheme == .dark

        return VStack(spacing: 12) {
            // 大号厂商矢量 Logo 徽章
            deviceTypeIcon

            // 设备名称
            Text(displaySession.title)
                .font(.title2.weight(.bold))
                .foregroundColor(primaryTextColor)
                .multilineTextAlignment(.center)

            // 识别到的厂商 / 机型信息
            if let subtitle = displaySession.identitySubtitle {
                Text(subtitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(secondaryTextColor)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 8) {
                Text(displaySession.addressDisplay)
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundColor(isDark ? .white.opacity(0.82) : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(isDark ? Color.white.opacity(0.10) : Color(UIColor.secondarySystemGroupedBackground))
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                                        lineWidth: 0.75
                                    )
                            )
                    )

                if displaySession.sessionModel.useTailscale {
                    tailscaleIndicator
                }
            }
        }
    }

    // MARK: - Device Type Icon
    private var deviceTypeIcon: some View {
        ManufacturerLogoBadgeView(
            brandProfile: displaySession.brandProfile,
            size: 78,
            cornerRadius: 22,
            showsShadow: true
        )
    }

    // MARK: - Tailscale Indicator
    private var tailscaleIndicator: some View {
        let isDark = colorScheme == .dark
        let tint: Color = isDark ? .cyan : .blue

        return HStack(spacing: 5) {
            Image(systemName: "network")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(tint)

            Text("Tailscale")
                .font(.caption.weight(.semibold))
                .foregroundColor(tint)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(tint.opacity(isDark ? 0.18 : 0.12))
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(isDark ? 0.30 : 0.22), lineWidth: 0.75)
                )
        )
    }

    // MARK: - Connection Animation Section
    private var connectionAnimationSection: some View {
        let isDark = colorScheme == .dark
        let ringColor = brandAccentColor

        return VStack(spacing: 14) {
            ZStack {
                if isTimerActive && shouldContinueAnimating && connectionStatus.isConnecting {
                    Circle()
                        .stroke(ringColor.opacity(isDark ? 0.38 : 0.28), lineWidth: 2.5)
                        .frame(width: 96, height: 96)
                        .scaleEffect(pulseScale)
                        .animation(.easeInOut(duration: 2).repeatForever(autoreverses: true), value: pulseScale)

                    Circle()
                        .fill(ringColor.opacity(isDark ? 0.16 : 0.12))
                        .frame(width: 60, height: 60)
                        .scaleEffect(breathingScale)
                        .animation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true), value: breathingScale)
                }

                if connectionStatus.isConnecting {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: isDark ? .white : ringColor))
                        .scaleEffect(1.35)
                } else {
                    Image(systemName: currentIconName)
                        .font(.system(size: 42, weight: .medium))
                        .foregroundColor(currentIconColor)
                        .scaleEffect(connectionStatus.isFullyConnected ? 1.15 : 1.0)
                        .animation(.spring(response: 0.45, dampingFraction: 0.65), value: connectionStatus.isFullyConnected)
                }
            }
            .frame(height: 104)

            Text(connectionStatusText)
                .font(.headline.weight(.semibold))
                .foregroundColor(primaryTextColor)
        }
    }

    // MARK: - Connection Progress Section
    private var connectionProgressSection: some View {
        let isDark = colorScheme == .dark
        let isFailed = connectionStatus == ScrcpyStatusConnectingFailed
        let messageText: String = {
            if let message = statusMessage, !message.isEmpty {
                return ScrcpyErrorLocalizer.localizedMessage(for: message)
            } else if isFailed {
                return NSLocalizedString("Connection failed. Please check your network settings and try again.", comment: "Connection failed fallback")
            } else {
                return defaultStatusMessage
            }
        }()

        let panelFill: Color = {
            if isFailed {
                return Color.red.opacity(isDark ? 0.20 : 0.10)
            }
            return isDark ? Color.white.opacity(0.08) : Color(UIColor.secondarySystemGroupedBackground)
        }()

        let panelBorder: Color = {
            if isFailed {
                return Color.red.opacity(isDark ? 0.45 : 0.30)
            }
            return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
        }()

        return VStack(spacing: 10) {
            Text(messageText)
                .font(.subheadline.weight(.medium))
                .foregroundColor(isDark ? .white.opacity(0.92) : .primary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 20)
                .padding(.vertical, 15)
                .frame(minHeight: 62)
                .frame(maxWidth: 380)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(panelFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(panelBorder, lineWidth: 0.85)
                        )
                        .shadow(
                            color: isDark ? Color.black.opacity(0.24) : Color.black.opacity(0.05),
                            radius: 10,
                            x: 0,
                            y: 4
                        )
                )
        }
    }

    // MARK: - Cancel Button
    private var cancelButton: some View {
        Button(action: onCancel) {
            HStack(spacing: 8) {
                Image(systemName: connectionStatus == ScrcpyStatusConnectingFailed ? "xmark" : "xmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                Text(connectionStatus == ScrcpyStatusConnectingFailed ? LocalizedStringKey("Dismiss") : LocalizedStringKey("Cancel Connection"))
                    .font(.body.weight(.semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 26)
            .padding(.vertical, 13)
            .background(
                Capsule()
                    .fill(Color(red: 0.85, green: 0.18, blue: 0.24))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
                    )
                    .shadow(
                        color: Color(red: 0.85, green: 0.18, blue: 0.24).opacity(colorScheme == .dark ? 0.35 : 0.26),
                        radius: 10,
                        x: 0,
                        y: 4
                    )
            )
        }
        .buttonStyle(.plain)
        .adaptivePointerHover(.highlight)
    }
    
    // MARK: - Computed Properties
    private var connectionStatusIcon: String {
        switch connectionStatus {
        case ScrcpyStatusConnecting, ScrcpyStatusADBConnected, ScrcpyStatusSDLInited:
            return "inset.filled.circle"
        case ScrcpyStatusConnected, ScrcpyStatusSDLWindowCreated, ScrcpyStatusSDLWindowAppeared:
            return "checkmark.circle.fill"
        case ScrcpyStatusConnectingFailed:
            return "xmark.circle.fill"
        default:
            return "inset.filled.circle"
        }
    }
    
    private var connectionStatusColor: Color {
        switch connectionStatus {
        case ScrcpyStatusConnecting, ScrcpyStatusADBConnected, ScrcpyStatusSDLInited:
            return .blue
        case ScrcpyStatusConnected, ScrcpyStatusSDLWindowCreated, ScrcpyStatusSDLWindowAppeared:
            return .green
        case ScrcpyStatusConnectingFailed:
            return .red
        default:
            return .gray
        }
    }
    
    private var connectionStatusText: String {
        switch connectionStatus {
        case ScrcpyStatusConnecting:
            return NSLocalizedString("Initializing Connection", comment: "Connection status title")
        case ScrcpyStatusADBConnected:
            return NSLocalizedString("ADB Connected", comment: "Connection status title")
        case ScrcpyStatusSDLInited:
            return NSLocalizedString("Initializing Display", comment: "Connection status title")
        case ScrcpyStatusSDLWindowCreated:
            return NSLocalizedString("Creating Display Window", comment: "Connection status title")
        case ScrcpyStatusConnected, ScrcpyStatusSDLWindowAppeared:
            return NSLocalizedString("Connected Successfully", comment: "Connection status title")
        case ScrcpyStatusConnectingFailed:
            return NSLocalizedString("Connection Failed", comment: "Connection status title")
        default:
            return NSLocalizedString("Preparing Connection", comment: "Connection status title")
        }
    }
    
    private var defaultStatusMessage: String {
        switch connectionStatus {
        case ScrcpyStatusConnecting:
            return String(
                format: NSLocalizedString("Establishing network connection to %@:%@", comment: "Connection status message"),
                displaySession.sessionModel.hostReal,
                displaySession.sessionModel.port
            )
        case ScrcpyStatusADBConnected:
            return NSLocalizedString("ADB protocol connection established successfully", comment: "Connection status message")
        case ScrcpyStatusSDLInited:
            return NSLocalizedString("Initializing display engine...", comment: "Connection status message")
        case ScrcpyStatusSDLWindowCreated:
            return NSLocalizedString("Creating display window for remote screen", comment: "Connection status message")
        case ScrcpyStatusConnected, ScrcpyStatusSDLWindowAppeared:
            return NSLocalizedString("Connection established successfully", comment: "Connection status message")
        case ScrcpyStatusConnectingFailed:
            return NSLocalizedString("Failed to establish connection", comment: "Connection status message")
        default:
            return NSLocalizedString("Preparing connection...", comment: "Connection status message")
        }
    }
    
    
    // MARK: - Animation Updates
    private func updateAnimations() {
        // 只有在 Timer 激活且需要继续动画时才更新
        guard isTimerActive && shouldContinueAnimating else { 
            // 如果不需要动画，确保状态重置
            if !shouldContinueAnimating {
                resetAnimationState()
            }
            return 
        }
        
        animationPhase = (animationPhase + 1) % 100
        
        // 更新外层脉冲环动画 - 较慢的节奏
        if animationPhase % 30 == 0 {
            withAnimation(.easeInOut(duration: 2)) {
                pulseScale = pulseScale == 1.0 ? 1.15 : 1.0
            }
        }
        
        // 更新内层呼吸灯动画 - 中等节奏
        if connectionStatus.isConnecting && animationPhase % 20 == 0 {
            withAnimation(.easeInOut(duration: 1.5)) {
                breathingScale = breathingScale == 1.0 ? 1.3 : 1.0
            }
        }
        
        // 更新中心圆点透明度 - 较快的节奏，营造柔和的呼吸效果
        if connectionStatus.isConnecting && animationPhase % 12 == 0 {
            withAnimation(.easeInOut(duration: 1.2)) {
                glowOpacity = glowOpacity == 0.3 ? 0.9 : 0.3
            }
        }
    }
}


// MARK: - Preview
struct ConnectionStatusView_Previews: PreviewProvider {
    static var previews: some View {
        ConnectionStatusView(
            session: ScrcpySession(sessionModel: ScrcpySessionModel(host: "test.example.com", port: "5555", sessionName: "Test Device")),
            connectionStatus: ScrcpyStatusConnecting,
            statusMessage: "Establishing network connection...",
            onCancel: {}
        )
    }
} 
