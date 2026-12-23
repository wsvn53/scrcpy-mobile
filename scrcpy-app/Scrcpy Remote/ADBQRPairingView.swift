//
//  ADBQRPairingView.swift
//  Scrcpy Remote
//
//  Android 11+ Wireless Debugging Pairing UI:
//  1. QR Code Pairing (default): iPhone displays a crisp, high-contrast
//     `WIFI:T:ADB;S:studio-...;P:...;;` QR code on a forced pure-white card for
//     the Android device to scan (Settings → Developer options → Wireless debugging
//     → Pair device with QR code). No iPhone camera permission is required.
//     A dedicated fresh `NWBrowser` listens for the matching `_adb-tls-pairing._tcp.`
//     mDNS broadcast and automatically runs `adb pair`, discovers the wireless
//     connect port, adds the device to Home, and probes manufacturer/model & logo.
//  2. Pairing Code Pairing (fallback): Lists nearby `_adb-tls-pairing._tcp.` devices
//     for one-tap IP/port fill or accepts manual IP:port + 6-digit pairing code.
//

import SwiftUI
import UIKit

// MARK: - Pairing Mode & Flow State

enum ADBPairingEntryMode: String, CaseIterable, Identifiable {
    case qrCode
    case pairingCode

    var id: String { rawValue }
}

private enum PairingFlowState: Equatable {
    case idle
    case inProgress(ADBPairingProgressStage)
    case succeeded(
        sessionId: UUID?,
        displayTitle: String,
        subtitle: String?,
        addressDisplay: String?,
        brandLogo: ManufacturerLogo,
        accentHex: UInt32
    )
    case failed(title: String, message: String)
}

// MARK: - Main Wireless Pairing View

struct ADBQRPairingView: View {
    var initialMode: ADBPairingEntryMode = .qrCode
    var prefilledHost: String = ""
    var prefilledPort: String = ""
    var onPairedAndConnect: ((ScrcpySession) -> Void)? = nil
    var onPairingCompleted: ((ScrcpySessionModel?) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var discoveryService = ADBDiscoveryService.shared
    @StateObject private var qrListener = ADBQRPairingListener()

    @State private var entryMode: ADBPairingEntryMode = .qrCode
    @State private var qrPayload: ADBQRPairingPayload = ADBQRPairingGenerator.generate()
    @State private var qrImage: UIImage? = nil
    @State private var flowState: PairingFlowState = .idle
    @State private var activePairingTask: Task<Void, Never>? = nil
    @State private var pairedSessionResult: ScrcpySessionModel? = nil
    @State private var pulseListeningDot: Bool = false

    // Manual 6-digit pairing code inputs
    @State private var manualHost: String = ""
    @State private var manualPort: String = ""
    @State private var manualCode: String = ""

    var body: some View {
        NavigationView {
            ZStack {
                Color(UIColor.systemGroupedBackground)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    // Segmented mode switcher (QR Code default / Pairing Code fallback)
                    modeSegmentedHeader
                        .frame(maxWidth: horizontalSizeClass == .regular ? IPadLayoutMetrics.maxCardContainerWidth : .infinity)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 10)

                    if entryMode == .qrCode {
                        qrDisplayScene
                    } else {
                        manualPairingScene
                    }
                }

                // Multi-stage progress, success, and error overlay cards
                if case .inProgress(let stage) = flowState {
                    progressOverlayCard(stage: stage)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .zIndex(50)
                } else if case .succeeded(let sessionId, let title, let subtitle, let address, let logo, let accentHex) = flowState {
                    successOverlayCard(
                        sessionId: sessionId,
                        title: title,
                        subtitle: subtitle,
                        addressDisplay: address,
                        logo: logo,
                        accentColor: Color(pairingHex: accentHex)
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .zIndex(50)
                } else if case .failed(let title, let message) = flowState {
                    failureOverlayCard(title: title, message: message)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .zIndex(50)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: flowState)
            .navigationBarTitle("Wireless Pairing", displayMode: .inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") {
                        ScrcpyHaptics.lightImpact()
                        stopAllPairingActivity()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            entryMode = initialMode
            if !prefilledHost.isEmpty {
                manualHost = prefilledHost
            }
            if !prefilledPort.isEmpty {
                manualPort = prefilledPort
            }
            discoveryService.startMonitoring(triggerLANScan: false)

            if qrImage == nil {
                regenerateQRCode(startListening: entryMode == .qrCode)
            } else if entryMode == .qrCode {
                startQRPairingListener(for: qrPayload)
            }
        }
        .onDisappear {
            stopAllPairingActivity()
        }
        .onChange(of: entryMode) { newMode in
            if newMode == .qrCode {
                if flowState == .idle {
                    if qrImage == nil {
                        regenerateQRCode(startListening: true)
                    } else {
                        startQRPairingListener(for: qrPayload)
                    }
                }
            } else {
                qrListener.stop()
                discoveryService.restartPairingBrowser()
            }
        }
    }

    // MARK: - Segmented Mode Switcher

    private var modeSegmentedHeader: some View {
        Picker("Pairing Mode", selection: $entryMode) {
            Text("QR Code Pairing").tag(ADBPairingEntryMode.qrCode)
            Text("Pairing Code").tag(ADBPairingEntryMode.pairingCode)
        }
        .pickerStyle(.segmented)
        .disabled(flowState != .idle)
    }

    // MARK: - Mode 1: QR Code Display Scene (Android Scans iPhone)

    private var qrDisplayScene: some View {
        GeometryReader { geometry in
            let isRegular = horizontalSizeClass == .regular
            let qrDimension = IPadLayoutMetrics.qrCanvasDimension(
                availableWidth: geometry.size.width,
                availableHeight: geometry.size.height,
                isRegularWidth: isRegular
            )

            ScrollView {
                VStack(spacing: 16) {
                    // Local network permission or browser error banner (if applicable)
                    if case .localNetworkDenied = qrListener.status {
                        localNetworkDeniedCard
                    } else if case .networkError(let message) = qrListener.status {
                        networkErrorCard(message: message)
                    }

                    // Forced pure-white, high-contrast QR Code Card (even in Dark Mode)
                    qrCodeCard(dimension: qrDimension)

                    // Real-time status capsule
                    qrStatusCapsule

                    // Clear 3-step guidance for Android 11+ wireless debugging
                    qrGuidanceCard
                }
                .frame(maxWidth: isRegular ? IPadLayoutMetrics.maxCardContainerWidth : .infinity)
                .padding(.horizontal, isRegular ? 24 : 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func qrCodeCard(dimension: CGFloat) -> some View {
        VStack(spacing: 14) {
            // Forced pure-white canvas with generous quiet zone and sharp pixel rendering
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.10), radius: 14, x: 0, y: 6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )

                if let image = qrImage {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(14)
                        .accessibilityLabel(Text("Android wireless debugging pairing QR code"))
                } else {
                    ProgressView()
                        .tint(.black)
                }
            }
            .frame(width: dimension, height: dimension)
            .environment(\.colorScheme, .light)

            // Service identifier badge + Refresh QR Code button
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "qrcode")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                    Text(qrPayload.serviceName)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(UIColor.tertiarySystemFill))
                )

                Button {
                    ScrcpyHaptics.lightImpact()
                    regenerateQRCode(startListening: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                        Text("Refresh QR Code")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .adaptiveGlassCapsuleButton()
                .disabled(flowState != .idle)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    private var qrStatusCapsule: some View {
        let descriptor = currentStatusCapsuleDescriptor

        return HStack(spacing: 10) {
            if descriptor.showsSpinner {
                ProgressView()
                    .controlSize(.small)
                    .tint(descriptor.tint)
            } else {
                ZStack {
                    if descriptor.pulses {
                        Circle()
                            .fill(descriptor.tint.opacity(0.28))
                            .frame(width: 16, height: 16)
                            .scaleEffect(pulseListeningDot ? 1.35 : 0.85)
                            .opacity(pulseListeningDot ? 0.15 : 0.75)
                    }
                    Circle()
                        .fill(descriptor.tint)
                        .frame(width: 8, height: 8)
                }
                .frame(width: 16, height: 16)
                .onAppear {
                    withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                        pulseListeningDot = true
                    }
                }
            }

            Text(descriptor.text)
                .font(.footnote.weight(.medium))
                .foregroundColor(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(descriptor.tint.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(descriptor.tint.opacity(0.25), lineWidth: 0.75)
                )
        )
    }

    private struct StatusCapsuleDescriptor {
        let text: String
        let tint: Color
        let showsSpinner: Bool
        let pulses: Bool
    }

    private var currentStatusCapsuleDescriptor: StatusCapsuleDescriptor {
        switch flowState {
        case .inProgress(let stage):
            switch stage {
            case .searchingPairingService:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Device found, resolving local address...", comment: "QR status capsule: resolving"),
                    tint: .accentColor,
                    showsSpinner: true,
                    pulses: false
                )
            case .pairing(let host, let port):
                return StatusCapsuleDescriptor(
                    text: String(
                        format: NSLocalizedString("Device found (%@:%d), pairing...", comment: "QR status capsule: pairing"),
                        host, port
                    ),
                    tint: .accentColor,
                    showsSpinner: true,
                    pulses: false
                )
            case .locatingConnectService:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Paired successfully! Discovering wireless debugging port...", comment: "QR status capsule: locating connect port"),
                    tint: .green,
                    showsSpinner: true,
                    pulses: false
                )
            case .identifyingDevice:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Connected! Identifying device brand and model...", comment: "QR status capsule: identifying"),
                    tint: .green,
                    showsSpinner: true,
                    pulses: false
                )
            }

        case .succeeded:
            return StatusCapsuleDescriptor(
                text: NSLocalizedString("Pairing complete and device added to Home.", comment: "QR status capsule: done"),
                tint: .green,
                showsSpinner: false,
                pulses: false
            )

        case .failed:
            return StatusCapsuleDescriptor(
                text: NSLocalizedString("Pairing failed. Refresh the QR code and try again.", comment: "QR status capsule: failed"),
                tint: .orange,
                showsSpinner: false,
                pulses: false
            )

        case .idle:
            switch qrListener.status {
            case .localNetworkDenied:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Local Network permission is restricted. Enable it in Settings to receive Android pairing broadcasts.", comment: "QR status capsule: local network denied"),
                    tint: .orange,
                    showsSpinner: false,
                    pulses: false
                )
            case .networkError(let message):
                return StatusCapsuleDescriptor(
                    text: String(
                        format: NSLocalizedString("Network listener error: %@", comment: "QR status capsule: network error"),
                        message
                    ),
                    tint: .orange,
                    showsSpinner: false,
                    pulses: false
                )
            case .resolving:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Device found, pairing...", comment: "QR status capsule: device found resolving"),
                    tint: .accentColor,
                    showsSpinner: true,
                    pulses: false
                )
            case .starting, .idle:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Starting local network listener for Android pairing broadcast...", comment: "QR status capsule: starting"),
                    tint: .accentColor,
                    showsSpinner: true,
                    pulses: false
                )
            case .listening:
                return StatusCapsuleDescriptor(
                    text: NSLocalizedString("Waiting for Android device to scan the QR code... (listening for LAN pairing broadcast)", comment: "QR status capsule: waiting for scan"),
                    tint: .green,
                    showsSpinner: false,
                    pulses: true
                )
            }
        }
    }

    private var qrGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "list.number")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                Text("How to Pair")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
            }

            guidanceStepRow(
                number: "1",
                text: LocalizedStringKey("Make sure your iPhone and Android device are connected to the same Wi-Fi network.")
            )
            guidanceStepRow(
                number: "2",
                text: LocalizedStringKey("On Android, open Settings → Developer options → Wireless debugging → Pair device with QR code.")
            )
            guidanceStepRow(
                number: "3",
                text: LocalizedStringKey("Point your Android camera at the QR code above. iPhone will automatically pair and add your device.")
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }

    private func guidanceStepRow(number: String, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))

            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var localNetworkDeniedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.headline)
                    .foregroundColor(.orange)
                Text("Local Network Access Required")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
            }

            Text("iPhone needs Local Network permission to detect Android's wireless pairing broadcast. Please enable Local Network in Settings, then tap Retry.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(settingsURL)
                    }
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .adaptiveProminentCapsuleButton(tint: .orange)

                Button {
                    ScrcpyHaptics.lightImpact()
                    regenerateQRCode(startListening: true)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .adaptiveGlassCapsuleButton()
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
                )
        )
    }

    private func networkErrorCard(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("Unable to Listen on Local Network")
                    .font(.subheadline.weight(.semibold))
            }

            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                ScrcpyHaptics.lightImpact()
                regenerateQRCode(startListening: true)
            } label: {
                Label("Refresh QR & Retry", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .adaptiveProminentCapsuleButton()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
                )
        )
    }

    // MARK: - Mode 2: 6-Digit Pairing Code Scene (Fallback)

    private var manualPairingScene: some View {
        Form {
            Section(
                header: HStack {
                    Text("Nearby Pairing Devices")
                    Spacer()
                    Button {
                        ScrcpyHaptics.lightImpact()
                        discoveryService.restartPairingBrowser()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                },
                footer: Text("On Android, open Developer Options → Wireless debugging → Pair device with pairing code. Devices on the same Wi-Fi will appear here automatically.")
            ) {
                if discoveryService.pairingServices.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Listening for Android pairing services on local Wi-Fi...")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(discoveryService.pairingServices) { service in
                        Button {
                            ScrcpyHaptics.lightImpact()
                            manualHost = service.host
                            manualPort = String(service.port)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "iphone.radiowaves.left.and.right")
                                    .font(.title3)
                                    .foregroundColor(.accentColor)
                                    .frame(width: 30)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(service.displayTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(service.endpointDisplay)
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                if manualHost == service.host && manualPort == String(service.port) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.green)
                                } else {
                                    Text("Fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
            }

            Section(header: Text("Pairing Details")) {
                TextField("IP Address (e.g. 192.168.1.50)", text: $manualHost)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .autocapitalization(.none)

                TextField("Pairing Port (e.g. 37123)", text: $manualPort)
                    .keyboardType(.numberPad)

                TextField("6-Digit Wi-Fi Pairing Code", text: $manualCode)
                    .keyboardType(.numberPad)
            }

            Section {
                Button {
                    startManualPairing()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "link.badge.plus")
                        Text("Pair Device")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .adaptiveProminentCapsuleButton()
                .disabled(!canSubmitManualPairing)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
        }
    }

    private var canSubmitManualPairing: Bool {
        let hostOK = !manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let portNum = Int(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let codeOK = !manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hostOK && portNum > 0 && portNum <= 65535 && codeOK && flowState == .idle
    }

    // MARK: - Multi-Stage Progress & Result Overlay Cards

    private func progressOverlayCard(stage: ADBPairingProgressStage) -> some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView()
                    .scaleEffect(1.3)
                    .tint(.accentColor)

                VStack(spacing: 6) {
                    Text(stageTitle(for: stage))
                        .font(.headline)
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)

                    Text(stageSubtitle(for: stage))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: 8) {
                    stepRow(
                        title: LocalizedStringKey("Detect Android pairing broadcast"),
                        state: stepState(index: 0, current: stageIndex(stage))
                    )
                    stepRow(
                        title: LocalizedStringKey("Pair via ADB wireless TLS"),
                        state: stepState(index: 1, current: stageIndex(stage))
                    )
                    stepRow(
                        title: LocalizedStringKey("Discover wireless port & device model"),
                        state: stepState(index: 2, current: stageIndex(stage))
                    )
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemGroupedBackground))
                )

                Button(role: .cancel) {
                    ScrcpyHaptics.lightImpact()
                    activePairingTask?.cancel()
                    activePairingTask = nil
                    flowState = .idle
                    if entryMode == .qrCode {
                        regenerateQRCode(startListening: true)
                    }
                } label: {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .adaptiveGlassCapsuleButton()
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 28)
            .frame(maxWidth: 400)
        }
    }

    private func successOverlayCard(
        sessionId: UUID?,
        title: String,
        subtitle: String?,
        addressDisplay: String?,
        logo: ManufacturerLogo,
        accentColor: Color
    ) -> some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack(alignment: .bottomTrailing) {
                    ManufacturerLogoBadgeView(
                        logo: logo,
                        size: 68,
                        cornerRadius: 18,
                        showsShadow: true
                    )
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.green)
                        .background(Circle().fill(Color(UIColor.secondarySystemGroupedBackground)).padding(2))
                        .offset(x: 6, y: 6)
                }

                VStack(spacing: 6) {
                    Text("Pairing Successful")
                        .font(.title3.weight(.bold))
                        .foregroundColor(.primary)

                    Text(title)
                        .font(.headline)
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if let addressDisplay {
                        Text(addressDisplay)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(Color(UIColor.tertiarySystemFill))
                            )
                            .padding(.top, 2)
                    }

                    Text(sessionId != nil
                         ? LocalizedStringKey("Paired and ready in LAN Devices. Long-press to save to your list.")
                         : LocalizedStringKey("Pairing succeeded. Keep Wireless debugging enabled and the device will appear in LAN Devices."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }

                VStack(spacing: 10) {
                    if let session = pairedSessionResult {
                        Button {
                            ScrcpyHaptics.mediumImpact()
                            let target = ScrcpySession(sessionModel: session)
                            onPairingCompleted?(session)
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                onPairedAndConnect?(target)
                            }
                        } label: {
                            Label("Connect Now", systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .adaptiveProminentCapsuleButton(tint: accentColor)
                        .controlSize(.large)
                    }

                    Button {
                        ScrcpyHaptics.lightImpact()
                        onPairingCompleted?(pairedSessionResult)
                        dismiss()
                    } label: {
                        Text("Done")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .adaptiveGlassCapsuleButton()
                }
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 28)
            .frame(maxWidth: 400)
        }
    }

    private func failureOverlayCard(title: String, message: String) -> some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40))
                    .foregroundColor(.orange)

                VStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)

                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 10) {
                    Button {
                        ScrcpyHaptics.lightImpact()
                        flowState = .idle
                        if entryMode == .qrCode {
                            regenerateQRCode(startListening: true)
                        }
                    } label: {
                        Label(
                            entryMode == .qrCode
                                ? LocalizedStringKey("Refresh QR & Retry")
                                : LocalizedStringKey("Try Again"),
                            systemImage: "arrow.clockwise"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .adaptiveProminentCapsuleButton()

                    if entryMode == .qrCode {
                        Button {
                            ScrcpyHaptics.selectionChanged()
                            flowState = .idle
                            entryMode = .pairingCode
                        } label: {
                            Text("Use 6-Digit Pairing Code Instead")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .adaptiveGlassCapsuleButton()
                    }
                }
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 28)
            .frame(maxWidth: 400)
        }
    }

    // MARK: - Pairing Actions

    private func regenerateQRCode(startListening: Bool) {
        activePairingTask?.cancel()
        activePairingTask = nil
        qrListener.stop()

        let newPayload = ADBQRPairingGenerator.generate()
        qrPayload = newPayload
        qrImage = ADBQRCodeImageGenerator.generateQRImage(
            for: newPayload.rawPayload,
            correctionLevel: .medium,
            targetPixelSize: 640,
            quietZoneModules: 4
        )
        flowState = .idle

        if startListening {
            startQRPairingListener(for: newPayload)
        }
    }

    private func startQRPairingListener(for payload: ADBQRPairingPayload) {
        let expectedPayload = payload
        qrListener.startListening(for: expectedPayload) { peer in
            handleDiscoveredQRPairingPeer(peer, payload: expectedPayload)
        }
    }

    private func handleDiscoveredQRPairingPeer(_ peer: DiscoveredADBService, payload: ADBQRPairingPayload) {
        guard flowState == .idle else { return }
        ScrcpyHaptics.mediumImpact()

        activePairingTask?.cancel()
        activePairingTask = Task {
            let result = await ADBPairingService.shared.pairDiscoveredPeer(
                peer,
                pairingCode: payload.pairingCode
            ) { stage in
                self.flowState = .inProgress(stage)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                handlePairingServiceResult(result)
            }
        }
    }

    private func startManualPairing() {
        let cleanHost = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNum = Int(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)),
              portNum > 0, portNum <= 65535 else {
            flowState = .failed(
                title: NSLocalizedString("Pairing Failed", comment: "Pairing error title"),
                message: ADBPairingFailureReason.invalidAddress.localizedMessage
            )
            return
        }

        ScrcpyHaptics.mediumImpact()
        activePairingTask?.cancel()
        activePairingTask = Task {
            let result = await ADBPairingService.shared.pairDirect(
                host: cleanHost,
                port: portNum,
                pairingCode: cleanCode
            ) { stage in
                self.flowState = .inProgress(stage)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                handlePairingServiceResult(result)
            }
        }
    }

    private func stopAllPairingActivity() {
        qrListener.stop()
        activePairingTask?.cancel()
        activePairingTask = nil
    }

    private func handlePairingServiceResult(_ result: Result<ADBPairingCompletionResult, ADBPairingFailureReason>) {
        switch result {
        case .success(let completion):
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            pairedSessionResult = completion.session
            let brand = DeviceIdentityResolver.brandProfile(
                for: completion.identity?.resolvedManufacturer,
                deviceType: .adb
            )
            let displayTitle = completion.session?.displayTitle
                ?? completion.identity?.preferredAutoTitle
                ?? completion.pairedHost
            let subtitle = completion.identity?.summarySubtitle(excludingTitle: displayTitle)
                ?? (completion.deviceGUID.map { "GUID: \($0)" })
            let addressDisplay: String?
            if let cHost = completion.connectHost, let cPort = completion.connectPort {
                addressDisplay = "\(cHost):\(cPort)"
            } else {
                addressDisplay = "\(completion.pairedHost):\(completion.pairedPort)"
            }

            flowState = .succeeded(
                sessionId: completion.session?.id,
                displayTitle: displayTitle,
                subtitle: subtitle,
                addressDisplay: addressDisplay,
                brandLogo: brand.logo,
                accentHex: brand.accentHex
            )

        case .failure(let reason):
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            flowState = .failed(
                title: NSLocalizedString("Pairing Failed", comment: "Pairing error title"),
                message: reason.localizedMessage
            )
        }
    }

    // MARK: - Stage Helpers

    private func stageIndex(_ stage: ADBPairingProgressStage) -> Int {
        switch stage {
        case .searchingPairingService: return 0
        case .pairing: return 1
        case .locatingConnectService, .identifyingDevice: return 2
        }
    }

    private enum StepRowState {
        case pending, active, completed
    }

    private func stepState(index: Int, current: Int) -> StepRowState {
        if index < current { return .completed }
        if index == current { return .active }
        return .pending
    }

    private func stepRow(title: LocalizedStringKey, state: StepRowState) -> some View {
        HStack(spacing: 10) {
            switch state {
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundColor(.green)
            case .active:
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 16, height: 16)
            case .pending:
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1.5)
                    .frame(width: 15, height: 15)
            }

            Text(title)
                .font(.caption.weight(state == .active ? .semibold : .regular))
                .foregroundColor(state == .pending ? .secondary : .primary)
        }
    }

    private func stageTitle(for stage: ADBPairingProgressStage) -> LocalizedStringKey {
        switch stage {
        case .searchingPairingService:
            return "Finding Pairing Service..."
        case .pairing:
            return "Pairing with Android Device..."
        case .locatingConnectService:
            return "Finding Wireless Debug Port..."
        case .identifyingDevice:
            return "Identifying Device..."
        }
    }

    private func stageSubtitle(for stage: ADBPairingProgressStage) -> String {
        switch stage {
        case .searchingPairingService(let name):
            return String(
                format: NSLocalizedString("Searching local network for \"%@\"...", comment: "Stage subtitle: searching mDNS"),
                name
            )
        case .pairing(let host, let port):
            return String(
                format: NSLocalizedString("Authenticating with %@:%d...", comment: "Stage subtitle: executing adb pair"),
                host, port
            )
        case .locatingConnectService(let host):
            return String(
                format: NSLocalizedString("Waiting for wireless debugging port on %@...", comment: "Stage subtitle: waiting connect service"),
                host
            )
        case .identifyingDevice(let host, let port):
            return String(
                format: NSLocalizedString("Reading device model from %@:%d...", comment: "Stage subtitle: probing identity"),
                host, port
            )
        }
    }
}

private extension Color {
    init(pairingHex hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }
}
