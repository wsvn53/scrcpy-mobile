//
//  SessionCreateView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/8/24.
//

import SwiftUI
import UIKit

struct SessionCreateView: View {
    @State var sessionModel = ScrcpySessionModel()
    // Local input state so device type reacts instantly
    @State private var hostInput: String = ""
    @State private var portInput: String = ""
    @State private var groupNameInput: String = ""
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var appSettings: AppSettings
    @State private var showingTailscaleAuth = false
    @State private var returnedFromTailscaleAuth = false
    @State private var showingValidationError = false
    @State private var validationErrorMessage = ""
    @State private var forceVNCMode = false
    // Local state for picker selections to ensure UI refresh
    @State private var selectedCompressionLevel: VNCCompressionLevel = .standard
    @State private var selectedQualityLevel: VNCQualityLevel = .standard
    @State private var selectedVideoCodec: ADBVideoCodec = .h264
    @State private var selectedAudioCodec: ADBAudioCodec = .opus
    @State private var selectedAudioBitRate: ADBAudioBitRate = .k128
    @State private var selectedAudioBuffer: ADBAudioBuffer = .ms150
    @State private var selectedVolumeScale: Double = 1.0
    // Local state for toggles that control show/hide to ensure UI refresh
    @State private var useTailscale: Bool = false
    @State private var enableVNCaudio: Bool = false
    @State private var enableADBaudio: Bool = false
    @State private var startNewDisplay: Bool = false
    @State private var virtualDisplayAutoFit: Bool = true
    @State private var virtualDisplayDPIMode: VirtualDisplayDPIMode = .autoTablet
    @State private var showingStartAppPicker: Bool = false
    @State private var isProbingIdentity: Bool = false
    @State private var recognizedIdentity: DeviceIdentity? = nil
    @State private var identityProbeStatusMessage: String? = nil
    @State private var identityProbeSucceeded: Bool = true
    @State private var showingQRPairing: Bool = false
    @ObservedObject private var discoveryService = ADBDiscoveryService.shared
    private let isEditMode: Bool
    
    // Check if ADB is auto-selected based on input (not forced by user)
    private var isADBAutoSelected: Bool {
        // Only show force VNC option if:
        // 1. No explicit scheme in host
        // 2. Port would normally trigger ADB detection
        // 3. Not already in force VNC mode
        if hostInput.starts(with: "vnc://") || hostInput.starts(with: "adb://") {
            return false
        }
        if let portNumber = Int(portInput) {
            let wouldBeVNC = portNumber < 5555 ||
                           (portNumber >= 5900 && portNumber <= 5909) ||
                           (portNumber >= 15900 && portNumber <= 15909) ||
                           (portNumber >= 25900 && portNumber <= 25909)
            return !wouldBeVNC && !forceVNCMode
        }
        return false
    }
    
    // Get effective device type based on current input
    private var effectiveDeviceType: SessionDeviceType {
        let detected = detectDeviceType(host: hostInput, port: portInput)
        // Only allow force override when no explicit scheme and ADB would be selected
        let hasScheme = hostInput.starts(with: "vnc://") || hostInput.starts(with: "adb://")
        if !hasScheme && forceVNCMode && detected == .adb { return .vnc }
        return detected
    }
    
    init() {
        isEditMode = false
    }

    init(sessionModel: ScrcpySessionModel) {
        _sessionModel = State(initialValue: sessionModel)
        _hostInput = State(initialValue: sessionModel.host)
        _portInput = State(initialValue: sessionModel.port)
        _groupNameInput = State(initialValue: sessionModel.groupName ?? "")
        _selectedCompressionLevel = State(initialValue: sessionModel.vncOptions.compressionLevel)
        _selectedQualityLevel = State(initialValue: sessionModel.vncOptions.qualityLevel)
        _selectedVideoCodec = State(initialValue: sessionModel.adbOptions.videoCodec)
        _selectedAudioCodec = State(initialValue: sessionModel.adbOptions.audioCodec)
        _selectedAudioBitRate = State(initialValue: ADBAudioBitRate(rawValue: sessionModel.adbOptions.audioBitRate) ?? .k128)
        _selectedAudioBuffer = State(initialValue: ADBAudioBuffer(rawValue: sessionModel.adbOptions.audioBuffer) ?? .ms150)
        _selectedVolumeScale = State(initialValue: sessionModel.adbOptions.volumeScale)
        // Initialize toggle states
        _useTailscale = State(initialValue: sessionModel.useTailscale)
        _enableVNCaudio = State(initialValue: sessionModel.vncOptions.enableAudio)
        _enableADBaudio = State(initialValue: sessionModel.adbOptions.enableAudio)
        _startNewDisplay = State(initialValue: sessionModel.adbOptions.startNewDisplay)
        _virtualDisplayAutoFit = State(initialValue: sessionModel.adbOptions.virtualDisplayAutoFitWindow)
        _virtualDisplayDPIMode = State(initialValue: VirtualDisplayDPIMode(rawValue: sessionModel.adbOptions.virtualDisplayDPIPreset) ?? .autoTablet)
        _recognizedIdentity = State(initialValue: sessionModel.effectiveIdentity)
        isEditMode = true
    }

    private var currentBrandProfile: DeviceBrandProfile {
        DeviceIdentityResolver.brandProfile(
            for: recognizedIdentity?.resolvedManufacturer,
            deviceType: effectiveDeviceType
        )
    }

    private var canProbeIdentity: Bool {
        !hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        isValidPort(portInput)
    }
    
    private var formContent: some View {
        Form {
            if !isEditMode {
                Section(
                    header: HStack {
                        Text("Quick Add (Recommended)")
                        Spacer()
                        Button {
                            ScrcpyHaptics.lightImpact()
                            discoveryService.triggerManualFullScan()
                        } label: {
                            HStack(spacing: 4) {
                                if discoveryService.isScanningLAN {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                }
                                Text("Scan")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .disabled(discoveryService.isScanningLAN)
                    },
                    footer: Text("Show a pairing QR code for your Android device to scan, or tap a discovered device below to auto-fill IP and port.")
                ) {
                    Button {
                        ScrcpyHaptics.lightImpact()
                        showingQRPairing = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "qrcode.viewfinder", color: .accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("QR Code Pairing")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                Text("Pair Android 11+ wireless debugging without typing IP")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                    }

                    if discoveryService.connectableDevices.isEmpty {
                        HStack(spacing: 8) {
                            if discoveryService.isScanningLAN {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Scanning local Wi-Fi for ADB devices...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text("No nearby ADB devices found yet")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    } else {
                        ForEach(discoveryService.connectableDevices) { service in
                            Button {
                                applyDiscoveredService(service)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "smartphone")
                                        .font(.body)
                                        .foregroundColor(.green)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(service.displayTitle)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text(service.endpointDisplay)
                                                .font(.caption.monospaced())
                                                .foregroundColor(.secondary)
                                            MetadataCapsuleTag(service.kind.localizedBadgeTitle, tint: .green)
                                        }
                                    }
                                    Spacer()
                                    Text("Fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
            }

            if let identity = recognizedIdentity, !identity.isEmpty {
                Section(header: Text("Recognized Device")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            let profile = currentBrandProfile
                            ManufacturerLogoBadgeView(
                                brandProfile: profile,
                                size: 44,
                                cornerRadius: 12
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(identity.resolvedDeviceName ?? identity.resolvedModelDisplay ?? profile.localizedDisplayName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                if isProbingIdentity {
                                    HStack(spacing: 5) {
                                        ProgressView()
                                            .controlSize(.mini)
                                        Text("Identifying device...")
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                    }
                                } else if let summary = identity.summarySubtitle(excludingTitle: identity.resolvedDeviceName) {
                                    Text(summary)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            Button {
                                ScrcpyHaptics.lightImpact()
                                probeCurrentDeviceIdentity()
                            } label: {
                                if isProbingIdentity {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(isProbingIdentity || !canProbeIdentity)
                            .accessibilityLabel(Text("Identify Device"))
                        }

                        Divider()

                        if let mfr = identity.localizedManufacturerName {
                            deviceMetadataRow(label: LocalizedStringKey("Manufacturer"), value: mfr)
                        }
                        if let market = identity.marketName {
                            deviceMetadataRow(label: LocalizedStringKey("Device Model"), value: market)
                        }
                        if let modelCode = identity.model,
                           modelCode.caseInsensitiveCompare(identity.marketName ?? "") != .orderedSame {
                            deviceMetadataRow(label: LocalizedStringKey("Model Code"), value: modelCode)
                        }
                        if let devName = identity.resolvedDeviceName {
                            deviceMetadataRow(label: LocalizedStringKey("Device Name"), value: devName)
                        }
                        if let osVer = identity.osVersion {
                            deviceMetadataRow(label: LocalizedStringKey("Android Version"), value: "Android \(osVer)")
                        }

                        if let statusMessage = identityProbeStatusMessage {
                            HStack(spacing: 6) {
                                Image(systemName: identityProbeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundColor(identityProbeSucceeded ? .green : .orange)
                                Text(statusMessage)
                                    .font(.caption)
                                    .foregroundColor(identityProbeSucceeded ? .secondary : .orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 2)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section(header: HStack {
                Text("Remote Device")
                Spacer()
                MetadataCapsuleTag(
                    effectiveDeviceType == .adb ? "ADB" : "VNC",
                    systemImage: effectiveDeviceType == .adb ? "smartphone" : "desktopcomputer",
                    tint: effectiveDeviceType == .adb ? .green : .blue
                )
            }) {
                TextField("Session Name (Optional)", text: $sessionModel.sessionName)
                    .autocorrectionDisabled()
                TextField("Group Name (Optional)", text: $groupNameInput)
                    .autocorrectionDisabled()

                let existingGroups = SessionListOperations.availableCustomGroups(
                    in: SessionManager.shared.loadSessions(),
                    preferredOrder: SessionListPreferencesStore.shared.customGroupOrder
                )
                if !existingGroups.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(existingGroups, id: \.self) { group in
                                let isChosen = groupNameInput.trimmingCharacters(in: .whitespacesAndNewlines) == group
                                Button {
                                    ScrcpyHaptics.selectionChanged()
                                    groupNameInput = isChosen ? "" : group
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 10))
                                        Text(group)
                                            .font(.caption.weight(.medium))
                                    }
                                    .foregroundColor(isChosen ? .white : .accentColor)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule()
                                            .fill(isChosen ? Color.accentColor : Color.accentColor.opacity(0.12))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                TextField("Host or vnc://host or adb://host", text: $hostInput)
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                    .autocapitalization(.none)
                TextField("Port", text: $portInput)
                    .keyboardType(.numberPad)

                Button {
                    ScrcpyHaptics.lightImpact()
                    probeCurrentDeviceIdentity()
                } label: {
                    HStack(spacing: 8) {
                        if isProbingIdentity {
                            ProgressView()
                                .controlSize(.small)
                            Text("Identifying device...")
                                .foregroundColor(.secondary)
                        } else {
                            Image(systemName: "sparkles")
                                .foregroundColor(.accentColor)
                            Text("Identify Device")
                                .foregroundColor(.accentColor)
                        }
                        Spacer()
                    }
                }
                .disabled(isProbingIdentity || !canProbeIdentity)

                if (recognizedIdentity == nil || recognizedIdentity?.isEmpty == true),
                   let statusMessage = identityProbeStatusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: identityProbeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(identityProbeSucceeded ? .green : .orange)
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundColor(identityProbeSucceeded ? .secondary : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
                
                // Show force VNC mode option when ADB is auto-selected
                if isADBAutoSelected {
                    Section {
                        Toggle("Force Switch to VNC mode", isOn: $forceVNCMode)
                    }
                }
                
                Section(header: Text("Connection Options")) {
                    Toggle("Connect over Tailscale", isOn: $useTailscale.animation())
                        .onChange(of: useTailscale) { newValue in
                            sessionModel.useTailscale = newValue
                            if newValue {
                                // Check if Tailscale Auth Key is set
                                if appSettings.tailscaleAuthKey.isEmpty {
                                    // If not set, show Tailscale Auth settings
                                    showingTailscaleAuth = true
                                    // Temporarily disable the toggle until auth is set
                                    useTailscale = false
                                    sessionModel.useTailscale = false
                                }
                            }
                        }

                    if !useTailscale {
                        Text("Please ensure you have a Tailscale account and the target device is connected to your Tailscale network.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.top, 2)
                    }

                    if useTailscale {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Tailscale Authentication Configured")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                            Text("This session will connect through Tailscale network")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    
                    if effectiveDeviceType == .adb {
                        Toggle("Force Connect ADB Forward", isOn: $sessionModel.adbOptions.forceAdbForward)
                    }
                }
                
                if effectiveDeviceType == .vnc {
                    Section(header: Text("VNC Session Options")) {
                        TextField("VNC User (Optional)", text: $sessionModel.vncOptions.vncUser)
                            .textContentType(.username)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)
                        SecureField("VNC Password", text: $sessionModel.vncOptions.vncPassword)
                            .textContentType(.password)

                        Picker("Compress Level", selection: $selectedCompressionLevel) {
                            ForEach(VNCCompressionLevel.allCases, id: \.self) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedCompressionLevel) { newValue in
                            sessionModel.vncOptions.compressionLevel = newValue
                        }

                        Picker("Quality Level", selection: $selectedQualityLevel) {
                            ForEach(VNCQualityLevel.allCases, id: \.self) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedQualityLevel) { newValue in
                            sessionModel.vncOptions.qualityLevel = newValue
                        }

                        Toggle("Enable Audio Streaming", isOn: $enableVNCaudio.animation())
                            .onChange(of: enableVNCaudio) { newValue in
                                sessionModel.vncOptions.enableAudio = newValue
                            }

                        if enableVNCaudio {
                            TextField("Audio Port (Default: 4901)", text: $sessionModel.vncOptions.audioPort)
                                .keyboardType(.numberPad)

                            Stepper(value: $sessionModel.vncOptions.audioBufferMs, in: 50...500, step: 50) {
                                Text(String(
                                    format: NSLocalizedString("Buffer: %d ms", comment: "VNC audio buffer stepper"),
                                    sessionModel.vncOptions.audioBufferMs
                                ))
                            }

                            Text("Receives MP3 audio stream over TCP. Increase buffer if audio breaks.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                if effectiveDeviceType == .adb {
                    Section(header: Text("ADB Session Options")) {
                        TextField("Max Screen Size", text: $sessionModel.adbOptions.maxScreenSize)
                            .keyboardType(.numberPad)
                        ADBVideoBitRateSliderRow(bitRateString: $sessionModel.adbOptions.bitRate)
                        Picker("Video Codec", selection: $selectedVideoCodec) {
                            ForEach(ADBVideoCodec.allCases, id: \.self) { codec in
                                Text(codec.displayName).tag(codec)
                            }
                        }
                        .onChange(of: selectedVideoCodec) { newValue in
                            sessionModel.adbOptions.videoCodec = newValue
                        }
                        // navigation with link to baidu.com
                        if !canProbeIdentity {
                            HStack {
                                Text("Video Encoder")
                                Spacer()
                                Text("Enter host and port first")
                                    .foregroundColor(.secondary)
                            }
                            .foregroundColor(.secondary)
                        } else if let validPort = ADBMediaEncoderProbeService.parseValidPort(portInput) {
                            NavigationLink(destination: VideoEncoderSelectionView(
                                selectedEncoder: $sessionModel.adbOptions.videoEncoder,
                                probeContext: ADBMediaEncoderProbeContext(
                                    sessionId: sessionModel.id,
                                    sessionName: sessionModel.sessionName,
                                    rawHost: hostInput,
                                    port: validPort,
                                    useTailscale: sessionModel.useTailscale,
                                    canonicalDeviceKey: sessionModel.effectiveCanonicalDeviceKey,
                                    discoveryServiceName: sessionModel.discoveryServiceName
                                )
                            )) {
                                HStack {
                                    Text("Video Encoder")
                                    Spacer()
                                    Text(sessionModel.adbOptions.videoEncoder.isEmpty ? "默认（自动硬件编码）" : sessionModel.adbOptions.videoEncoder)
                                        .foregroundColor(sessionModel.adbOptions.videoEncoder.isEmpty ? .secondary : .primary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        TextField("Max FPS, Default: 60", text: $sessionModel.adbOptions.maxFPS)
                            .keyboardType(.numberPad)
                        Toggle("Enable Audio (Android 11+)", isOn: $enableADBaudio.animation())
                            .onChange(of: enableADBaudio) { newValue in
                                sessionModel.adbOptions.enableAudio = newValue
                            }
                        if enableADBaudio {
                            Picker("Audio Codec", selection: $selectedAudioCodec) {
                                ForEach(ADBAudioCodec.allCases, id: \.self) { codec in
                                    Text(codec.rawValue).tag(codec)
                                }
                            }
                            .onChange(of: selectedAudioCodec) { newValue in
                                sessionModel.adbOptions.audioCodec = newValue
                            }
                            if selectedAudioCodec.supportsBitRate {
                                Picker("Audio Bit Rate", selection: $selectedAudioBitRate) {
                                    ForEach(ADBAudioBitRate.allCases) { bitRate in
                                        Text(bitRate.displayName).tag(bitRate)
                                    }
                                }
                                .onChange(of: selectedAudioBitRate) { newValue in
                                    sessionModel.adbOptions.audioBitRate = newValue.rawValue
                                }
                            }
                            Picker("Audio Buffer", selection: $selectedAudioBuffer) {
                                ForEach(ADBAudioBuffer.allCases) { buffer in
                                    Text(buffer.displayName).tag(buffer)
                                }
                            }
                            .onChange(of: selectedAudioBuffer) { newValue in
                                sessionModel.adbOptions.audioBuffer = newValue.rawValue
                            }
                            if !canProbeIdentity {
                                HStack {
                                    Text("Audio Encoder")
                                    Spacer()
                                    Text("Enter host and port first")
                                        .foregroundColor(.secondary)
                                }
                                .foregroundColor(.secondary)
                            } else if let validPort = ADBMediaEncoderProbeService.parseValidPort(portInput) {
                                NavigationLink(destination: AudioEncoderSelectionView(
                                    selectedEncoder: $sessionModel.adbOptions.audioEncoder,
                                    probeContext: ADBMediaEncoderProbeContext(
                                        sessionId: sessionModel.id,
                                        sessionName: sessionModel.sessionName,
                                        rawHost: hostInput,
                                        port: validPort,
                                        useTailscale: sessionModel.useTailscale,
                                        canonicalDeviceKey: sessionModel.effectiveCanonicalDeviceKey,
                                        discoveryServiceName: sessionModel.discoveryServiceName
                                    )
                                )) {
                                    HStack {
                                        Text("Audio Encoder")
                                        Spacer()
                                        Text(sessionModel.adbOptions.audioEncoder.isEmpty ? NSLocalizedString("Default", comment: "Default option label") : sessionModel.adbOptions.audioEncoder)
                                            .foregroundColor(sessionModel.adbOptions.audioEncoder.isEmpty ? .secondary : .primary)
                                    }
                                }
                            }
                            HStack {
                                Text("Volume Scale")
                                Spacer()
                                Text(String(format: "%.1fx", selectedVolumeScale))
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $selectedVolumeScale, in: 0...50, step: 0.1)
                                .onChange(of: selectedVolumeScale) { newValue in
                                    sessionModel.adbOptions.volumeScale = newValue
                                }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Enable Clipboard Sync", isOn: $sessionModel.adbOptions.enableClipboardSync)
                            Text("Disable on rooted devices or custom ROMs if the connection drops immediately after connect (clipboard SecurityException).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        
                        Toggle("Turn Remote Screen Off After Connected", isOn: $sessionModel.adbOptions.turnScreenOff)
                        
                        Toggle("Lock Remote Screen After Disconnected (Press Power)", isOn: $sessionModel.adbOptions.powerOffOnClose)

                        Toggle("No Cleanup After Disconnected (Keep Screen State)", isOn: $sessionModel.adbOptions.noCleanup)

                        Toggle("Keep Remote Device Awake During Use", isOn: $sessionModel.adbOptions.stayAwake)
                        
                        Toggle("Enable Hardware Decoding", isOn: $sessionModel.adbOptions.enableHardwareDecoding)

                        Toggle("Follow Remote Orientation Change", isOn: $sessionModel.adbOptions.followRemoteOrientation)

                        if !startNewDisplay {
                            HStack {
                                Text("Display ID")
                                Spacer()
                                TextField("0", text: $sessionModel.adbOptions.displayId)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 120)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Virtual Desktop Mode (DeX / Independent Display)", isOn: $startNewDisplay.animation())
                                .onChange(of: startNewDisplay) { newValue in
                                    sessionModel.adbOptions.startNewDisplay = newValue
                                }
                            Text("Runs Android apps on an independent virtual display without showing them on the phone's main screen, and adapts cleanly to iPad Split View and Stage Manager windows.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if startNewDisplay {
                            Toggle("Auto-Adapt to Window Size", isOn: $virtualDisplayAutoFit.animation())
                                .onChange(of: virtualDisplayAutoFit) { newValue in
                                    sessionModel.adbOptions.virtualDisplayAutoFitWindow = newValue
                                }

                            if !virtualDisplayAutoFit {
                                HStack {
                                    Text("Size:")
                                    TextField("Width", text: $sessionModel.adbOptions.displayWidth)
                                        .keyboardType(.numberPad)
                                        .multilineTextAlignment(.center)
                                    Text("x")
                                        .foregroundColor(.secondary)
                                    TextField("Height", text: $sessionModel.adbOptions.displayHeight)
                                        .keyboardType(.numberPad)
                                        .multilineTextAlignment(.center)
                                    Button("Sync Window Size") {
                                        setLocalScreenSize()
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.blue)
                                    .frame(minWidth: 130)
                                    .multilineTextAlignment(.center)
                                }
                            }

                            Picker("Display Density (DPI)", selection: $virtualDisplayDPIMode) {
                                ForEach(VirtualDisplayDPIMode.allCases) { mode in
                                    Text(mode.localizedTitle).tag(mode)
                                }
                            }
                            .onChange(of: virtualDisplayDPIMode) { newMode in
                                sessionModel.adbOptions.virtualDisplayDPIPreset = newMode.rawValue
                                if let fixed = newMode.fixedDPI {
                                    sessionModel.adbOptions.displayDPI = String(fixed)
                                }
                            }

                            if virtualDisplayDPIMode == .custom {
                                HStack {
                                    Text("Custom DPI")
                                    Spacer()
                                    TextField("220", text: $sessionModel.adbOptions.displayDPI)
                                        .keyboardType(.numberPad)
                                        .multilineTextAlignment(.trailing)
                                        .frame(maxWidth: 120)
                                }
                            }

                            Toggle("Keep App State on Resize / Disconnect", isOn: $sessionModel.adbOptions.virtualDisplayKeepContent)

                            Toggle("Show Soft Keyboard Inside Virtual Display", isOn: $sessionModel.adbOptions.virtualDisplayLocalIME)

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Startup App (Optional)")
                                    Spacer()
                                    if canProbeIdentity {
                                        Button("Browse Apps") {
                                            showingStartAppPicker = true
                                        }
                                        .font(.caption.weight(.semibold))
                                        .buttonStyle(.plain)
                                        .foregroundColor(.accentColor)
                                    }
                                }
                                TextField("e.g. com.android.chrome or +com.tencent.mm", text: $sessionModel.adbOptions.virtualDisplayStartApp)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                                    .font(.callout.monospaced())
                            }
                        }
                    }
                }
                
                Section {
                    Button(action: {
                        saveAndDismissIfValid()
                    }) {
                        Text("Save Session")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 4)
                    }
                    .adaptiveProminentCapsuleButton()
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                }
            }
            .navigationBarTitle(isEditMode ? LocalizedStringKey("Edit Session") : LocalizedStringKey("Create Session"), displayMode: .inline)
            .onAppear {
                // Always initialize local inputs from session model when view appears.
                // This ensures values are populated when reopening the editor.
                hostInput = sessionModel.host
                portInput = sessionModel.port

                // Initialize picker state variables
                selectedCompressionLevel = sessionModel.vncOptions.compressionLevel
                selectedQualityLevel = sessionModel.vncOptions.qualityLevel
                selectedVideoCodec = sessionModel.adbOptions.videoCodec
                selectedAudioCodec = sessionModel.adbOptions.audioCodec
                selectedAudioBitRate = ADBAudioBitRate(rawValue: sessionModel.adbOptions.audioBitRate) ?? .k128
                selectedAudioBuffer = ADBAudioBuffer(rawValue: sessionModel.adbOptions.audioBuffer) ?? .ms150
                selectedVolumeScale = sessionModel.adbOptions.volumeScale

                // Initialize toggle state variables
                useTailscale = sessionModel.useTailscale
                enableVNCaudio = sessionModel.vncOptions.enableAudio
                enableADBaudio = sessionModel.adbOptions.enableAudio
                startNewDisplay = sessionModel.adbOptions.startNewDisplay
                virtualDisplayAutoFit = sessionModel.adbOptions.virtualDisplayAutoFitWindow
                virtualDisplayDPIMode = VirtualDisplayDPIMode(rawValue: sessionModel.adbOptions.virtualDisplayDPIPreset) ?? .autoTablet
                recognizedIdentity = sessionModel.effectiveIdentity
            }
            .onChange(of: hostInput) { newValue in
                // If user types explicit scheme, ignore any previous force toggle
                let lower = newValue.lowercased()
                if lower.hasPrefix("adb://") || lower.hasPrefix("vnc://") {
                    forceVNCMode = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        saveAndDismissIfValid()
                    }
                    .font(.headline)
                }
            }
    }

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                NavigationStack {
                    formContent
                }
            } else {
                NavigationView {
                    formContent
                }
                .navigationViewStyle(StackNavigationViewStyle())
            }
        }
        .sheet(isPresented: $showingStartAppPicker) {
            let cleanHost = hostInput
                .replacingOccurrences(of: "adb://", with: "")
                .replacingOccurrences(of: "vnc://", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
            RemoteAppLauncherSheet(
                deviceSerial: "\(cleanHost):\(cleanPort)",
                isSelectionOnlyMode: true,
                targetWindow: nil,
                onSelectPackage: { selectedApp in
                    sessionModel.adbOptions.virtualDisplayStartApp = "+\(selectedApp.packageName)"
                },
                onDismiss: {
                    showingStartAppPicker = false
                }
            )
            .adaptiveIPadSheetSizing()
        }
        .sheet(isPresented: $showingQRPairing) {
            ADBQRPairingView(
                onPairingCompleted: { pairedSession in
                    if pairedSession != nil {
                        dismiss()
                    }
                }
            )
            .adaptiveIPadSheetSizing()
        }
        .sheet(isPresented: $showingTailscaleAuth) {
            NavigationView {
                TailscaleAuthSettingsView()
                    .navigationBarTitle("Tailscale Auth", displayMode: .inline)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") {
                                showingTailscaleAuth = false
                                returnedFromTailscaleAuth = true
                            }
                        }
                    }
            }
            .navigationViewStyle(StackNavigationViewStyle())
            .environmentObject(appSettings)
            .adaptiveIPadSheetSizing()
        }
        .alert("Validation Error", isPresented: $showingValidationError) {
            Button("OK") { }
        } message: {
            Text(validationErrorMessage)
        }
        .onChange(of: showingTailscaleAuth) { isShowing in
            if !isShowing && returnedFromTailscaleAuth {
                // Check if auth key was set after returning from Tailscale Auth
                if !appSettings.tailscaleAuthKey.isEmpty {
                    useTailscale = true
                    sessionModel.useTailscale = true
                }
                returnedFromTailscaleAuth = false
            }
        }
        .onAppear {
            // On view appear, if this is edit mode and Tailscale auth key is set,
            // keep the current useTailscale state. If it's create mode and auth key is set,
            // we can optionally suggest using Tailscale but don't force it.
            if isEditMode && sessionModel.useTailscale && appSettings.tailscaleAuthKey.isEmpty {
                // If editing a session that had Tailscale enabled but auth key is now missing,
                // disable Tailscale for safety
                useTailscale = false
                sessionModel.useTailscale = false
            }
            if !isEditMode {
                discoveryService.startMonitoring(triggerLANScan: true)
            }
        }
    }

    private func applyDiscoveredService(_ service: DiscoveredADBService) {
        ScrcpyHaptics.lightImpact()
        hostInput = "adb://\(service.host)"
        portInput = String(service.port)
        forceVNCMode = false
        sessionModel.discoverySource = service.kind.rawValue
        if !service.serviceName.isEmpty {
            sessionModel.discoveryServiceName = service.serviceName
        }
        if let inferred = service.inferredIdentity, !inferred.isEmpty {
            sessionModel.deviceIdentity = inferred
            recognizedIdentity = inferred
        }
        probeCurrentDeviceIdentity()
    }
    
    private func setLocalScreenSize() {
        // Compute aligned dimensions from the active window scene bounds (never UIScreen.main.bounds)
        let (winSize, scale) = MultiWindowSceneCoordinator.shared.windowBounds(for: nil)
        let spec = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: winSize,
            scale: scale,
            dpiMode: virtualDisplayDPIMode,
            customDPI: Int(sessionModel.adbOptions.displayDPI)
        )
        sessionModel.adbOptions.displayWidth = String(spec.width)
        sessionModel.adbOptions.displayHeight = String(spec.height)
        sessionModel.adbOptions.displayDPI = String(spec.dpi)
    }
    
    private func setDefaultDisplayDimensions() {
        // Set default display dimensions based on current device screen
        let screen = UIScreen.main
        let bounds = screen.bounds
        
        // Calculate pixel dimensions (points * scale = pixels)
        let pixelWidth = bounds.width
        let pixelHeight = bounds.height
        
        // Set default values if they're empty
        if sessionModel.adbOptions.displayWidth.isEmpty {
            sessionModel.adbOptions.displayWidth = String(Int(pixelWidth))
        }
        if sessionModel.adbOptions.displayHeight.isEmpty {
            sessionModel.adbOptions.displayHeight = String(Int(pixelHeight))
        }
    }
    
    // MARK: - Validation Methods
    
    private func validateSession() -> Bool {
        // Check host
        if hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validationErrorMessage = NSLocalizedString("Please enter a valid host address.", comment: "Validation: invalid host")
            return false
        }
        
        // Check port
        if portInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validationErrorMessage = NSLocalizedString("Please enter a port number.", comment: "Validation: empty port")
            return false
        }
        
        if !isValidPort(portInput) {
            validationErrorMessage = NSLocalizedString("Please enter a valid port number (1-65535).", comment: "Validation: invalid port range")
            return false
        }
        
        // Check device-specific fields
        if effectiveDeviceType == .vnc {
            // VNC User is optional, only check password
            if sessionModel.vncOptions.vncPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                validationErrorMessage = NSLocalizedString("Please enter a VNC password.", comment: "Validation: empty VNC password")
                return false
            }
        }
        
        if effectiveDeviceType == .adb {
            // Validate new display settings if enabled
            if sessionModel.adbOptions.startNewDisplay {
                if !sessionModel.adbOptions.virtualDisplayAutoFitWindow {
                    if sessionModel.adbOptions.displayWidth.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                       !isValidPositiveInteger(sessionModel.adbOptions.displayWidth) {
                        validationErrorMessage = NSLocalizedString("Please enter a valid display width.", comment: "Validation: invalid width")
                        return false
                    }
                    
                    if sessionModel.adbOptions.displayHeight.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                       !isValidPositiveInteger(sessionModel.adbOptions.displayHeight) {
                        validationErrorMessage = NSLocalizedString("Please enter a valid display height.", comment: "Validation: invalid height")
                        return false
                    }
                }
                
                if virtualDisplayDPIMode == .custom &&
                   !sessionModel.adbOptions.displayDPI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                   !isValidPositiveInteger(sessionModel.adbOptions.displayDPI) {
                    validationErrorMessage = NSLocalizedString("Please enter a valid display DPI.", comment: "Validation: invalid DPI")
                    return false
                }
            }
            
            // Validate max FPS if provided
            if !sessionModel.adbOptions.maxFPS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
               !isValidPositiveInteger(sessionModel.adbOptions.maxFPS) {
                validationErrorMessage = NSLocalizedString("Please enter a valid max FPS value.", comment: "Validation: invalid fps")
                return false
            }
            
            // Validate max screen size if provided
            if !sessionModel.adbOptions.maxScreenSize.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
               !isValidPositiveInteger(sessionModel.adbOptions.maxScreenSize) {
                validationErrorMessage = NSLocalizedString("Please enter a valid max screen size.", comment: "Validation: invalid max screen size")
                return false
            }
        }
        
        // Check Tailscale configuration
        if sessionModel.useTailscale && appSettings.tailscaleAuthKey.isEmpty {
            validationErrorMessage = NSLocalizedString("Tailscale authentication is required but not configured.", comment: "Validation: tailscale not configured")
            return false
        }
        
        return true
    }
    
    private func isValidPort(_ port: String) -> Bool {
        guard let portNumber = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return portNumber >= 1 && portNumber <= 65535
    }
    
    private func isValidPositiveInteger(_ value: String) -> Bool {
        guard let intValue = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return intValue > 0
    }
    
    private func detectDeviceType(host: String, port: String) -> SessionDeviceType {
        // Respect explicit scheme first
        if host.starts(with: "vnc://") { return .vnc }
        if host.starts(with: "adb://") { return .adb }
        // Fallback to port-based detection
        if let portNumber = Int(port) {
            if portNumber < 5555 ||
               (portNumber >= 5900 && portNumber <= 5909) ||
               (portNumber >= 15900 && portNumber <= 15909) ||
               (portNumber >= 25900 && portNumber <= 25909) {
                return .vnc
            }
            return .adb
        }
        return .vnc
    }
    
    private func deviceMetadataRow(label: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func probeCurrentDeviceIdentity() {
        guard canProbeIdentity else {
            identityProbeSucceeded = false
            identityProbeStatusMessage = DeviceIdentityProbeFailureReason.invalidEndpoint.localizedMessage
            return
        }

        isProbingIdentity = true
        identityProbeStatusMessage = nil

        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)

        DeviceIdentityProbeService.shared.refreshIdentityWithOutcome(
            for: sessionModel,
            overrideHost: trimmedHost,
            overridePort: trimmedPort,
            overrideDeviceType: effectiveDeviceType,
            overrideUseTailscale: useTailscale,
            persistToStore: isEditMode
        ) { outcome in
            isProbingIdentity = false
            switch outcome {
            case .success(let identity):
                let merged = sessionModel.deviceIdentity?.merged(with: identity) ?? identity
                sessionModel.deviceIdentity = merged
                recognizedIdentity = merged
                identityProbeSucceeded = true
                let summary = merged.summarySubtitle() ?? merged.resolvedDeviceName ?? merged.resolvedModelDisplay ?? trimmedHost
                identityProbeStatusMessage = String(
                    format: NSLocalizedString("Identified: %@", comment: "Device identity probe succeeded banner"),
                    summary
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .failure(let reason):
                identityProbeSucceeded = false
                identityProbeStatusMessage = reason.localizedMessage
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    private func saveAndDismissIfValid() {
        if validateSession() {
            ScrcpyHaptics.lightImpact()
            syncInputsToSessionModel()
            applyForceVNCMode()
            SessionManager.shared.saveSession(sessionModel)
            dismiss()
        } else {
            showingValidationError = true
        }
    }

    private func syncInputsToSessionModel() {
        sessionModel.host = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionModel.port = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = sessionModel.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionModel.sessionName = trimmedName
        sessionModel.hasCustomSessionName = !trimmedName.isEmpty
        let trimmedGroup = groupNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionModel.groupName = trimmedGroup.isEmpty ? nil : trimmedGroup
        if !trimmedGroup.isEmpty {
            SessionListPreferencesStore.shared.registerCustomGroupIfNeeded(trimmedGroup)
        }
        if sessionModel.deviceIdentity == nil,
           let inferred = DeviceIdentityResolver.inferFromHost(sessionModel.host, deviceType: effectiveDeviceType) {
            sessionModel.deviceIdentity = inferred
        }
    }
    
    private func applyForceVNCMode() {
        if forceVNCMode {
            // Add vnc:// prefix to force VNC mode in the saved session
            if !sessionModel.host.starts(with: "vnc://") && !sessionModel.host.starts(with: "adb://") {
                sessionModel.host = "vnc://" + sessionModel.host
            }
        }
    }
}

struct VideoEncoderSelectionView: View {
    @Binding var selectedEncoder: String
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = false
    @State private var encoders: [ADBMediaEncoder] = []
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var resolvedTargetText: String = ""
    @State private var emptyResultMessage: String?
    @State private var activeRequestID = UUID()

    let probeContext: ADBMediaEncoderProbeContext
    
    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Detecting Video Encoders...")
                        .font(.headline)
                    Text(String(
                        format: NSLocalizedString("Connecting to %@", comment: "Connecting to endpoint"),
                        resolvedTargetText.isEmpty ? ADBMediaEncoderProbeService.formatSerial(host: probeContext.rawHost, port: probeContext.port) : resolvedTargetText
                    ))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    Section(header: Text("推荐默认选项")) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(ADBVideoEncoderAnnotation.defaultOptionLabel)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Text("由 scrcpy 自动匹配当前编码格式最优硬件编码器")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if selectedEncoder.isEmpty {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                            impactFeedback.impactOccurred()
                            
                            selectedEncoder = ""
                            dismiss()
                        }
                        .padding(.vertical, 8)
                        .background(
                            selectedEncoder.isEmpty ? 
                            Color.blue.opacity(0.1) : Color.clear
                        )
                        .cornerRadius(8)
                        
                        TextField("Enter custom encoder name", text: $selectedEncoder)
                            .autocorrectionDisabled()
                    }
                    
                    if !encoders.isEmpty {
                        Section(header: Text("已检测到的编码器（硬件优先 · 软编沉底）")) {
                            ForEach(encoders, id: \.self) { encoder in
                                let info = ADBVideoEncoderAnnotation.describe(
                                    encoderName: encoder.encoderName,
                                    mediaType: encoder.mediaType
                                )
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(encoder.encoderName)
                                            .font(.body)
                                            .foregroundColor(info.isSoftware ? .secondary : .primary)
                                        Text(info.label)
                                            .font(.caption)
                                            .fontWeight(.medium)
                                            .foregroundColor(info.isSoftware ? .orange : .green)
                                        Text(encoder.mediaType)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if selectedEncoder == encoder.encoderName {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                    impactFeedback.impactOccurred()
                                    
                                    selectedEncoder = encoder.encoderName
                                    dismiss()
                                }
                                .padding(.vertical, 8)
                                .background(
                                    selectedEncoder == encoder.encoderName ? 
                                    Color.blue.opacity(0.1) : Color.clear
                                )
                                .cornerRadius(8)
                            }
                        }
                    } else if let emptyResultMessage {
                        Section {
                            Text(emptyResultMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Section {
                        Button("Refresh Encoders") {
                            detectEncoders(forceRefresh: true)
                        }
                        .disabled(isLoading)
                    }
                }
            }
        }
        .navigationBarTitle("Select Video Encoder", displayMode: .inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Done") {
                    dismiss()
                }
                .disabled(isLoading)
            }
        }
        .alert("Detection Failed", isPresented: $showingError) {
            Button("OK") { }
            Button("Retry") {
                detectEncoders(forceRefresh: true)
            }
        } message: {
            Text(errorMessage ?? NSLocalizedString("Failed to detect encoders", comment: "Fallback detection error message"))
        }
        .onAppear {
            detectEncoders(forceRefresh: false)
        }
    }
    
    private func detectEncoders(forceRefresh: Bool) {
        let reqID = UUID()
        activeRequestID = reqID
        isLoading = true
        errorMessage = nil
        emptyResultMessage = nil

        ADBMediaEncoderProbeService.shared.probeEncoders(
            context: probeContext,
            forceRefresh: forceRefresh,
            onTargetResolved: { serial in
                guard activeRequestID == reqID else { return }
                resolvedTargetText = serial
            }
        ) { result in
            guard activeRequestID == reqID else { return }
            isLoading = false
            switch result {
            case .success(let probeResult):
                resolvedTargetText = probeResult.resolvedSerial
                let videoEncoders = probeResult.encoders
                    .filter { $0.mediaType.lowercased().hasPrefix("video/") }
                    .sorted { lhs, rhs in
                        let leftInfo = ADBVideoEncoderAnnotation.describe(encoderName: lhs.encoderName, mediaType: lhs.mediaType)
                        let rightInfo = ADBVideoEncoderAnnotation.describe(encoderName: rhs.encoderName, mediaType: rhs.mediaType)
                        if leftInfo.sortRank != rightInfo.sortRank {
                            return leftInfo.sortRank < rightInfo.sortRank
                        }
                        return lhs.encoderName.localizedCaseInsensitiveCompare(rhs.encoderName) == .orderedAscending
                    }
                encoders = videoEncoders
                if videoEncoders.isEmpty {
                    emptyResultMessage = probeResult.rawOutputEmpty
                        ? NSLocalizedString("No response from device. Please check your connection and try again.", comment: "Empty encoder dump")
                        : NSLocalizedString("Connected, but no video encoders were returned by this device.", comment: "No video encoders")
                }
            case .failure(let error):
                var fullErrorMessage = error.localizedDescription
                if let adbOutput = error.diagnosticOutput {
                    fullErrorMessage += "\n\n" + NSLocalizedString("Diagnostic info:", comment: "Label for additional diagnostic information") + "\n\(adbOutput)"
                }
                errorMessage = fullErrorMessage
                showingError = true
            }
        }
    }
}

struct AudioEncoderSelectionView: View {
    @Binding var selectedEncoder: String
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = false
    @State private var encoders: [ADBMediaEncoder] = []
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var resolvedTargetText: String = ""
    @State private var emptyResultMessage: String?
    @State private var activeRequestID = UUID()

    let probeContext: ADBMediaEncoderProbeContext
    
    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Detecting Audio Encoders...")
                        .font(.headline)
                    Text(String(
                        format: NSLocalizedString("Connecting to %@", comment: "Connecting to endpoint"),
                        resolvedTargetText.isEmpty ? ADBMediaEncoderProbeService.formatSerial(host: probeContext.rawHost, port: probeContext.port) : resolvedTargetText
                    ))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    Section(header: Text("Encoder Options")) {
                        HStack {
                            Text("Default Encoder")
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            if selectedEncoder.isEmpty {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // Add haptic feedback
                            let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                            impactFeedback.impactOccurred()
                            
                            selectedEncoder = ""
                            dismiss()
                        }
                        .padding(.vertical, 8)
                        .background(
                            selectedEncoder.isEmpty ? 
                            Color.blue.opacity(0.1) : Color.clear
                        )
                        .cornerRadius(8)
                        
                        TextField("Enter custom encoder name", text: $selectedEncoder)
                            .autocorrectionDisabled()
                    }
                    
                    if !encoders.isEmpty {
                        Section(header: Text("Detected Audio Encoders")) {
                            ForEach(encoders, id: \.self) { encoder in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(encoder.encoderName)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                        Text(encoder.mediaType)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if selectedEncoder == encoder.encoderName {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    // Add haptic feedback
                                    let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                    impactFeedback.impactOccurred()
                                    
                                    selectedEncoder = encoder.encoderName
                                    dismiss()
                                }
                                .padding(.vertical, 8)
                                .background(
                                    selectedEncoder == encoder.encoderName ? 
                                    Color.blue.opacity(0.1) : Color.clear
                                )
                                .cornerRadius(8)
                            }
                        }
                    } else if let emptyResultMessage {
                        Section {
                            Text(emptyResultMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Section {
                        Button("Refresh Encoders") {
                            detectEncoders(forceRefresh: true)
                        }
                        .disabled(isLoading)
                    }
                }
            }
        }
        .navigationBarTitle("Select Audio Encoder", displayMode: .inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Done") {
                    dismiss()
                }
                .disabled(isLoading)
            }
        }
        .alert("Detection Failed", isPresented: $showingError) {
            Button("OK") { }
            Button("Retry") {
                detectEncoders(forceRefresh: true)
            }
        } message: {
            Text(errorMessage ?? NSLocalizedString("Failed to detect encoders", comment: "Fallback detection error message"))
        }
        .onAppear {
            detectEncoders(forceRefresh: false)
        }
    }
    
    private func detectEncoders(forceRefresh: Bool) {
        let reqID = UUID()
        activeRequestID = reqID
        isLoading = true
        errorMessage = nil
        emptyResultMessage = nil

        ADBMediaEncoderProbeService.shared.probeEncoders(
            context: probeContext,
            forceRefresh: forceRefresh,
            onTargetResolved: { serial in
                guard activeRequestID == reqID else { return }
                resolvedTargetText = serial
            }
        ) { result in
            guard activeRequestID == reqID else { return }
            isLoading = false
            switch result {
            case .success(let probeResult):
                resolvedTargetText = probeResult.resolvedSerial
                let audioEncoders = probeResult.encoders.filter { $0.mediaType.lowercased().hasPrefix("audio/") }
                encoders = audioEncoders
                if audioEncoders.isEmpty {
                    emptyResultMessage = probeResult.rawOutputEmpty
                        ? NSLocalizedString("No response from device. Please check your connection and try again.", comment: "Empty encoder dump")
                        : NSLocalizedString("Connected, but no audio encoders were returned by this device.", comment: "No audio encoders")
                }
            case .failure(let error):
                var fullErrorMessage = error.localizedDescription
                if let adbOutput = error.diagnosticOutput {
                    fullErrorMessage += "\n\n" + NSLocalizedString("Diagnostic info:", comment: "Label for additional diagnostic information") + "\n\(adbOutput)"
                }
                errorMessage = fullErrorMessage
                showingError = true
            }
        }
    }
}

struct CreateSessionView_Previews: PreviewProvider {
    static var previews: some View {
        SessionCreateView()
    }
}

public enum ADBVideoBitRatePresets {
    public struct Step: Equatable, Identifiable {
        public let id: String
        public let valueString: String
        public let bitsPerSecond: Int
        public let isUnlimited: Bool

        public var localizedLabel: String {
            if isUnlimited {
                return NSLocalizedString("Unlimited (Max 100M)", comment: "Unlimited video bit rate slider preset")
            }
            return "\(bitsPerSecond / 1_000_000) Mbps"
        }
    }

    public static let steps: [Step] = [
        Step(id: "1M", valueString: "1M", bitsPerSecond: 1_000_000, isUnlimited: false),
        Step(id: "2M", valueString: "2M", bitsPerSecond: 2_000_000, isUnlimited: false),
        Step(id: "4M", valueString: "4M", bitsPerSecond: 4_000_000, isUnlimited: false),
        Step(id: "6M", valueString: "6M", bitsPerSecond: 6_000_000, isUnlimited: false),
        Step(id: "8M", valueString: "8M", bitsPerSecond: 8_000_000, isUnlimited: false),
        Step(id: "12M", valueString: "12M", bitsPerSecond: 12_000_000, isUnlimited: false),
        Step(id: "16M", valueString: "16M", bitsPerSecond: 16_000_000, isUnlimited: false),
        Step(id: "24M", valueString: "24M", bitsPerSecond: 24_000_000, isUnlimited: false),
        Step(id: "32M", valueString: "32M", bitsPerSecond: 32_000_000, isUnlimited: false),
        Step(id: "48M", valueString: "48M", bitsPerSecond: 48_000_000, isUnlimited: false),
        Step(id: "64M", valueString: "64M", bitsPerSecond: 64_000_000, isUnlimited: false),
        // scrcpy server passes KEY_BIT_RATE directly to MediaCodec (0 is invalid / falls back to 8M in C client).
        // Use 100M as a safe maximum ceiling while clearly labeling it as Unlimited.
        Step(id: "100M", valueString: "100M", bitsPerSecond: 100_000_000, isUnlimited: true)
    ]

    public static let defaultIndex: Int = 2 // 4M

    public static func parseBitsPerSecond(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("M"), let n = Double(trimmed.dropLast()), n > 0 {
            return Int((n * 1_000_000.0).rounded())
        }
        if trimmed.hasSuffix("K"), let n = Double(trimmed.dropLast()), n > 0 {
            return Int((n * 1_000.0).rounded())
        }
        if let n = Int(trimmed), n > 0 {
            return n
        }
        return nil
    }

    public static func nearestStepIndex(for raw: String) -> Int {
        guard let bps = parseBitsPerSecond(raw) else { return defaultIndex }
        var bestIdx = defaultIndex
        var bestDiff = Int.max
        for (idx, step) in steps.enumerated() {
            let diff = abs(step.bitsPerSecond - bps)
            if diff < bestDiff {
                bestDiff = diff
                bestIdx = idx
            }
        }
        return bestIdx
    }
}

private struct ADBVideoBitRateSliderRow: View {
    @Binding var bitRateString: String
    @State private var sliderIndex: Double = Double(ADBVideoBitRatePresets.defaultIndex)

    private var currentStep: ADBVideoBitRatePresets.Step {
        let idx = max(0, min(ADBVideoBitRatePresets.steps.count - 1, Int(sliderIndex.rounded())))
        return ADBVideoBitRatePresets.steps[idx]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(NSLocalizedString("Video Bit Rate", comment: "Video bit rate slider title"))
                Spacer()
                Text(currentStep.localizedLabel)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundColor(currentStep.isUnlimited ? .orange : .accentColor)
            }

            HStack(spacing: 8) {
                Text("1M")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                Slider(
                    value: $sliderIndex,
                    in: 0...Double(ADBVideoBitRatePresets.steps.count - 1),
                    step: 1
                )
                .onChange(of: sliderIndex) { newValue in
                    let idx = max(0, min(ADBVideoBitRatePresets.steps.count - 1, Int(newValue.rounded())))
                    bitRateString = ADBVideoBitRatePresets.steps[idx].valueString
                }
                Text(NSLocalizedString("Max", comment: "Max bit rate label"))
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.orange)
            }

            Text(currentStep.isUnlimited
                 ? NSLocalizedString("Requests 100 Mbps ceiling (scrcpy/MediaCodec does not accept 0); actual rate depends on hardware encoder and Wi-Fi.", comment: "Unlimited bitrate note")
                 : NSLocalizedString("Higher bit rate improves sharpness for 2K/Native displays; lower saves Wi-Fi bandwidth.", comment: "Bitrate slider note"))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .onAppear {
            sliderIndex = Double(ADBVideoBitRatePresets.nearestStepIndex(for: bitRateString))
        }
    }
}

private func filterBitRateInput(_ input: String) -> String {
    // If it's a valid number, return as is
    if let _ = Int(input) {
        return input
    }
    
    // Check if it ends with K or M (case insensitive)
    let upperInput = input.uppercased()
    if upperInput.hasSuffix("K") || upperInput.hasSuffix("M") {
        let numberPart = String(input.dropLast())
        if let _ = Int(numberPart) {
            return input
        }
    }
    
    // Filter out invalid characters, keeping only numbers and K/M
    let filtered = input.filter { char in
        char.isNumber || char.uppercased() == "K" || char.uppercased() == "M"
    }
    
    // If the filtered string ends with K or M, ensure there are numbers before it
    if filtered.uppercased().hasSuffix("K") || filtered.uppercased().hasSuffix("M") {
        let numberPart = String(filtered.dropLast())
        if let _ = Int(numberPart) {
            return filtered
        }
    }
    
    // If we have numbers, return just the numbers
    if let _ = Int(filtered) {
        return filtered
    }
    
    return ""
}
