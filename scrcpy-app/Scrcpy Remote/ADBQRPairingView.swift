//
//  ADBQRPairingView.swift
//  Scrcpy Remote
//
//  Android 11+ Wireless Debugging QR Code & Pairing Code UI.
//  IMPORTANT: The native `AVCaptureVideoPreviewLayer` host view intentionally
//  avoids any `UIGlassEffect` / `.glassEffect` overlay or backdrop so the camera
//  feed always renders cleanly without black frames.
//

import AVFoundation
import SwiftUI
import UIKit

// MARK: - Pairing Mode & State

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

// MARK: - Pure Camera Preview (No Glass Effect on Video Layer)

private final class QRScannerCameraContainerView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported {
            connection.videoOrientation = Self.currentVideoOrientation()
        }
        CATransaction.commit()
    }

    private static func currentVideoOrientation() -> AVCaptureVideoOrientation {
        let interfaceOrientation = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.interfaceOrientation ?? .portrait
        switch interfaceOrientation {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }
}

private struct QRCodeScannerCameraView: UIViewRepresentable {
    let isScanningActive: Bool
    let isTorchOn: Bool
    let onCodeScanned: (String) -> Void
    let onTorchAvailabilityChanged: (Bool) -> Void
    let onCameraUnavailable: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onCodeScanned: onCodeScanned,
            onTorchAvailabilityChanged: onTorchAvailabilityChanged,
            onCameraUnavailable: onCameraUnavailable
        )
    }

    func makeUIView(context: Context) -> QRScannerCameraContainerView {
        let container = QRScannerCameraContainerView()
        context.coordinator.configureAndStart(on: container)
        return container
    }

    func updateUIView(_ uiView: QRScannerCameraContainerView, context: Context) {
        context.coordinator.isScanningActive = isScanningActive
        context.coordinator.setTorch(enabled: isTorchOn)
    }

    static func dismantleUIView(_ uiView: QRScannerCameraContainerView, coordinator: Coordinator) {
        coordinator.stopSession()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "com.scrcpy.remote.qr-scanner.camera")
        private var videoDevice: AVCaptureDevice?
        private var isConfigured = false
        private var lastScannedPayload: String?
        private var lastScanTime: Date = .distantPast

        var isScanningActive: Bool = true
        let onCodeScanned: (String) -> Void
        let onTorchAvailabilityChanged: (Bool) -> Void
        let onCameraUnavailable: () -> Void

        init(
            onCodeScanned: @escaping (String) -> Void,
            onTorchAvailabilityChanged: @escaping (Bool) -> Void,
            onCameraUnavailable: @escaping () -> Void
        ) {
            self.onCodeScanned = onCodeScanned
            self.onTorchAvailabilityChanged = onTorchAvailabilityChanged
            self.onCameraUnavailable = onCameraUnavailable
        }

        func configureAndStart(on container: QRScannerCameraContainerView) {
            container.previewLayer.session = session

            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                guard !self.isConfigured else {
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    return
                }

                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video) else {
                    DispatchQueue.main.async {
                        self.onTorchAvailabilityChanged(false)
                        self.onCameraUnavailable()
                    }
                    return
                }
                self.videoDevice = device

                DispatchQueue.main.async {
                    self.onTorchAvailabilityChanged(device.hasTorch)
                }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .high

                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                    } else {
                        self.session.commitConfiguration()
                        DispatchQueue.main.async { self.onCameraUnavailable() }
                        return
                    }

                    let metadataOutput = AVCaptureMetadataOutput()
                    if self.session.canAddOutput(metadataOutput) {
                        self.session.addOutput(metadataOutput)
                        metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
                        if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                            metadataOutput.metadataObjectTypes = [.qr]
                        }
                    }

                    // Smooth continuous autofocus for fast close-up screen QR scanning
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        try? device.lockForConfiguration()
                        device.focusMode = .continuousAutoFocus
                        if device.isAutoFocusRangeRestrictionSupported {
                            device.autoFocusRangeRestriction = .near
                        }
                        device.unlockForConfiguration()
                    }

                    self.session.commitConfiguration()
                    self.isConfigured = true
                    self.session.startRunning()
                } catch {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async {
                        self.onCameraUnavailable()
                    }
                }
            }
        }

        func setTorch(enabled: Bool) {
            sessionQueue.async { [weak self] in
                guard let device = self?.videoDevice, device.hasTorch else { return }
                let targetMode: AVCaptureDevice.TorchMode = enabled ? .on : .off
                guard device.torchMode != targetMode else { return }
                do {
                    try device.lockForConfiguration()
                    if enabled {
                        try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                    } else {
                        device.torchMode = .off
                    }
                    device.unlockForConfiguration()
                } catch {
                    print("⚠️ [QRScanner] Failed to toggle torch: \(error)")
                }
            }
        }

        func stopSession() {
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                if let device = self.videoDevice, device.hasTorch, device.torchMode != .off {
                    try? device.lockForConfiguration()
                    device.torchMode = .off
                    device.unlockForConfiguration()
                }
                if self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard isScanningActive else { return }
            guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let payload = readable.stringValue,
                  !payload.isEmpty else {
                return
            }

            let now = Date()
            if payload == lastScannedPayload && now.timeIntervalSince(lastScanTime) < 2.0 {
                return
            }
            lastScannedPayload = payload
            lastScanTime = now

            onCodeScanned(payload)
        }
    }
}

// MARK: - Main QR & Manual Pairing View

struct ADBQRPairingView: View {
    var initialMode: ADBPairingEntryMode = .qrCode
    var prefilledHost: String = ""
    var prefilledPort: String = ""
    var onPairedAndConnect: ((ScrcpySession) -> Void)? = nil
    var onPairingCompleted: ((ScrcpySessionModel?) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var discoveryService = ADBDiscoveryService.shared

    @State private var entryMode: ADBPairingEntryMode = .qrCode
    @State private var cameraAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isCameraAvailable: Bool = true
    @State private var isTorchAvailable: Bool = false
    @State private var isTorchOn: Bool = false
    @State private var flowState: PairingFlowState = .idle
    @State private var activePairingTask: Task<Void, Never>? = nil
    @State private var pairedSessionResult: ScrcpySessionModel? = nil

    // Manual pairing inputs
    @State private var manualHost: String = ""
    @State private var manualPort: String = ""
    @State private var manualCode: String = ""

    // Scan line animation
    @State private var scanLineOffset: CGFloat = -95

    private var isScanningActive: Bool {
        entryMode == .qrCode && flowState == .idle && cameraAuthStatus == .authorized && isCameraAvailable
    }

    var body: some View {
        ZStack {
            if entryMode == .qrCode {
                qrScannerScene
            } else {
                manualPairingScene
            }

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
        .onAppear {
            entryMode = initialMode
            if !prefilledHost.isEmpty {
                manualHost = prefilledHost
            }
            if !prefilledPort.isEmpty {
                manualPort = prefilledPort
            }
            discoveryService.startMonitoring(triggerLANScan: false)
            refreshCameraPermission()
        }
        .onDisappear {
            activePairingTask?.cancel()
            activePairingTask = nil
            isTorchOn = false
        }
    }

    // MARK: - QR Scanner Scene (Pure Unobstructed Camera Preview)

    private var qrScannerScene: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if cameraAuthStatus == .authorized && isCameraAvailable {
                // Pure AVCaptureVideoPreviewLayer with zero UIGlassEffect overlay/backdrop
                QRCodeScannerCameraView(
                    isScanningActive: isScanningActive,
                    isTorchOn: isTorchOn,
                    onCodeScanned: handleScannedQRCode,
                    onTorchAvailabilityChanged: { available in
                        isTorchAvailable = available
                    },
                    onCameraUnavailable: {
                        isCameraAvailable = false
                    }
                )
                .ignoresSafeArea()

                // Lightweight transparent viewfinder guide (stroke-only, never blurs or blocks camera)
                qrViewfinderGuide
            } else {
                cameraUnavailablePlaceholder
            }

            // Floating peripheral controls & bottom guidance
            VStack(spacing: 0) {
                topFloatingBar
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                Spacer()

                if flowState == .idle && cameraAuthStatus == .authorized && isCameraAvailable {
                    bottomQRHintCard
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
            }
        }
    }

    private var qrViewfinderGuide: some View {
        GeometryReader { geo in
            let frameSize = min(geo.size.width * 0.68, 260.0)
            ZStack {
                ViewfinderCornerShape()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .frame(width: frameSize, height: frameSize)

                if isScanningActive {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.0), Color.accentColor, Color.accentColor.opacity(0.0)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: frameSize - 28, height: 2.5)
                        .offset(y: scanLineOffset)
                        .onAppear {
                            scanLineOffset = -(frameSize * 0.40)
                            withAnimation(.easeInOut(duration: 2.0).repeatForever(autoreverses: true)) {
                                scanLineOffset = frameSize * 0.40
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }
    }

    private var topFloatingBar: some View {
        HStack(spacing: 10) {
            Button {
                ScrcpyHaptics.lightImpact()
                activePairingTask?.cancel()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.55)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.75))
            }
            .accessibilityLabel(Text("Close"))

            Spacer(minLength: 8)

            modePillSwitcher(darkBackdrop: true)

            Spacer(minLength: 8)

            if isTorchAvailable && cameraAuthStatus == .authorized && isCameraAvailable {
                Button {
                    ScrcpyHaptics.lightImpact()
                    isTorchOn.toggle()
                } label: {
                    Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(isTorchOn ? .yellow : .white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.75))
                }
                .accessibilityLabel(Text(isTorchOn ? "Turn Off Flashlight" : "Turn On Flashlight"))
            } else {
                Color.clear.frame(width: 40, height: 40)
            }
        }
    }

    private var bottomQRHintCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scan Android Wireless Debugging QR Code")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                    Text("On Android: Developer Options → Wireless debugging → Pair device with QR code")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !discoveryService.pairingServices.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text(String(
                        format: NSLocalizedString("%d Android device(s) broadcasting pairing mode nearby", comment: "QR scanner pairing services count"),
                        discoveryService.pairingServices.count
                    ))
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.green)
                    Spacer()
                }
            }

            Button {
                ScrcpyHaptics.selectionChanged()
                isTorchOn = false
                entryMode = .pairingCode
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "number.square")
                        .font(.caption.weight(.semibold))
                    Text("Use 6-Digit Pairing Code Instead")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.16))
                )
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(white: 0.10).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                )
        )
    }

    private var cameraUnavailablePlaceholder: some View {
        VStack(spacing: 18) {
            Image(systemName: cameraAuthStatus == .denied || cameraAuthStatus == .restricted ? "camera.fill" : "video.slash.fill")
                .font(.system(size: 44, weight: .medium))
                .foregroundColor(.white.opacity(0.85))

            VStack(spacing: 8) {
                Text(cameraAuthStatus == .denied || cameraAuthStatus == .restricted
                     ? LocalizedStringKey("Camera Permission Required")
                     : LocalizedStringKey("Camera Unavailable"))
                    .font(.title3.weight(.bold))
                    .foregroundColor(.white)

                Text(cameraAuthStatus == .denied || cameraAuthStatus == .restricted
                     ? LocalizedStringKey("Allow camera access in Settings to scan Android wireless debugging QR codes, or switch to manual 6-digit pairing code mode.")
                     : LocalizedStringKey("Camera preview is not available on this device. You can pair using the 6-digit pairing code instead."))
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            VStack(spacing: 10) {
                if cameraAuthStatus == .denied || cameraAuthStatus == .restricted {
                    Button {
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(settingsURL)
                        }
                    } label: {
                        Label("Open Settings", systemImage: "gear")
                            .font(.headline)
                            .frame(maxWidth: 260)
                    }
                    .adaptiveProminentCapsuleButton()
                    .controlSize(.large)
                }

                Button {
                    ScrcpyHaptics.selectionChanged()
                    entryMode = .pairingCode
                } label: {
                    Label("Use Pairing Code", systemImage: "number.square")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: 260)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(28)
    }

    // MARK: - Manual Pairing Code Scene

    private var manualPairingScene: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        Spacer()
                        modePillSwitcher(darkBackdrop: false)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                Section(
                    header: HStack {
                        Text("Nearby Pairing Devices")
                        Spacer()
                        Button {
                            ScrcpyHaptics.lightImpact()
                            discoveryService.restartBonjourBrowsing()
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
            .navigationBarTitle("Wireless Pairing", displayMode: .inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        activePairingTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var canSubmitManualPairing: Bool {
        let hostOK = !manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let portNum = Int(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let codeOK = !manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hostOK && portNum > 0 && portNum <= 65535 && codeOK && flowState == .idle
    }

    // MARK: - Mode Switcher

    private func modePillSwitcher(darkBackdrop: Bool) -> some View {
        HStack(spacing: 4) {
            modeButton(
                titleKey: "QR Code",
                systemImage: "qrcode.viewfinder",
                mode: .qrCode,
                darkBackdrop: darkBackdrop
            )
            modeButton(
                titleKey: "Pairing Code",
                systemImage: "number.square",
                mode: .pairingCode,
                darkBackdrop: darkBackdrop
            )
        }
        .padding(4)
        .background(
            Capsule()
                .fill(darkBackdrop ? Color.black.opacity(0.55) : Color(UIColor.tertiarySystemFill))
        )
        .overlay(
            Capsule()
                .strokeBorder(darkBackdrop ? Color.white.opacity(0.18) : Color.clear, lineWidth: 0.75)
        )
    }

    private func modeButton(
        titleKey: LocalizedStringKey,
        systemImage: String,
        mode: ADBPairingEntryMode,
        darkBackdrop: Bool
    ) -> some View {
        let selected = entryMode == mode
        return Button {
            ScrcpyHaptics.selectionChanged()
            if mode == .pairingCode {
                isTorchOn = false
            }
            entryMode = mode
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(titleKey)
                    .font(.caption.weight(.semibold))
            }
            .foregroundColor(selected ? .white : (darkBackdrop ? .white.opacity(0.8) : .primary))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(selected ? Color.accentColor : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Multi-Stage Progress & Result Overlay Cards

    private func progressOverlayCard(stage: ADBPairingProgressStage) -> some View {
        ZStack {
            Color.black.opacity(0.68).ignoresSafeArea()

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
                        title: LocalizedStringKey("Find pairing service on LAN"),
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
            Color.black.opacity(0.68).ignoresSafeArea()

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
                         ? LocalizedStringKey("Device has been automatically added to your Home list.")
                         : LocalizedStringKey("Pairing succeeded. Keep Wireless debugging enabled and the device will appear automatically on Home."))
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
                        Text("Back to Home")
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
            Color.black.opacity(0.68).ignoresSafeArea()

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
                    } label: {
                        Label(
                            entryMode == .qrCode ? LocalizedStringKey("Scan Again") : LocalizedStringKey("Try Again"),
                            systemImage: entryMode == .qrCode ? "qrcode.viewfinder" : "arrow.clockwise"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .adaptiveProminentCapsuleButton()

                    if entryMode == .qrCode {
                        Button {
                            ScrcpyHaptics.selectionChanged()
                            isTorchOn = false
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

    private func refreshCameraPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraAuthStatus = status
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    cameraAuthStatus = granted ? .authorized : .denied
                }
            }
        }
    }

    private func handleScannedQRCode(_ rawCode: String) {
        guard flowState == .idle else { return }
        ScrcpyHaptics.mediumImpact()

        switch ADBQRPairingParser.parse(rawCode) {
        case .failure(let parseError):
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            flowState = .failed(
                title: NSLocalizedString("Invalid Pairing QR Code", comment: "QR scan invalid alert title"),
                message: parseError.localizedMessage
            )

        case .success(let payload):
            isTorchOn = false
            activePairingTask?.cancel()
            activePairingTask = Task {
                let result = await ADBPairingService.shared.pairUsingQRPayload(payload) { stage in
                    self.flowState = .inProgress(stage)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    handlePairingServiceResult(result)
                }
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

// MARK: - Viewfinder Corner Shape & Helper

private struct ViewfinderCornerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let len = min(rect.width, rect.height) * 0.16
        let r: CGFloat = 14
        var path = Path()

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))

        return path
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
