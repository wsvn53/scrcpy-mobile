//
//  NearbyADBDevicesSheet.swift
//  Scrcpy Remote
//
//  Interactive nearby ADB discovery panel showing real-time Bonjour/mDNS devices
//  (`_adb-tls-connect._tcp.`, `_adb._tcp.`, `_adb-tls-pairing._tcp.`) and Wi-Fi
//  subnet 5555 fallback results, with one-tap pairing, connect, rescan, and
//  ignored-device management.
//

import SwiftUI

struct NearbyADBDevicesSheet: View {
    var onConnectSession: ((ScrcpySession) -> Void)? = nil
    var onOpenQRPairing: ((ADBPairingEntryMode, String, String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var discoveryService = ADBDiscoveryService.shared

    var body: some View {
        NavigationView {
            List {
                // Status & Quick Actions Section
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(0.14))
                                .frame(width: 42, height: 42)
                            if discoveryService.isScanningLAN {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundColor(.accentColor)
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(discoveryService.isScanningLAN
                                 ? LocalizedStringKey("Scanning Local Wi-Fi...")
                                 : LocalizedStringKey("Auto-Discovery Active"))
                                .font(.headline)

                            if let note = discoveryService.lastLANScanNote {
                                Text(note)
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            } else {
                                Text("Monitoring wireless ADB (mDNS) and local port 5555 devices automatically.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 10) {
                        Button {
                            ScrcpyHaptics.lightImpact()
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                onOpenQRPairing?(.qrCode, "", "")
                            }
                        } label: {
                            Label("QR Code Pairing", systemImage: "qrcode.viewfinder")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .adaptiveProminentCapsuleButton()

                        Button {
                            ScrcpyHaptics.lightImpact()
                            discoveryService.triggerManualFullScan()
                        } label: {
                            Label("Rescan", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .adaptiveGlassCapsuleButton()
                        .disabled(discoveryService.isScanningLAN)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                }

                // Connectable ADB Devices
                Section(
                    header: Text("Ready to Connect"),
                    footer: Text("Connecting to a LAN device does not save it automatically. Long-press any device and choose \"Save to List\" to keep it with persistent settings.")
                ) {
                    if discoveryService.connectableDevices.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                            Text("No connectable ADB devices detected yet. Enable Wireless debugging on Android or tap QR Code Pairing.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(discoveryService.connectableDevices) { service in
                            connectableRow(for: service)
                        }
                    }
                }

                // Devices Broadcasting Pairing Mode
                if !discoveryService.pairingServices.isEmpty {
                    Section(
                        header: Text("Waiting to Pair"),
                        footer: Text("Tap a device to enter its 6-digit pairing code directly.")
                    ) {
                        ForEach(discoveryService.pairingServices) { service in
                            Button {
                                ScrcpyHaptics.lightImpact()
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    onOpenQRPairing?(.pairingCode, service.host, String(service.port))
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "qrcode")
                                        .font(.title3)
                                        .foregroundColor(.orange)
                                        .frame(width: 32)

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

                                    MetadataCapsuleTag(service.kind.localizedBadgeTitle, tint: .orange)
                                }
                            }
                        }
                    }
                }

                // Ignored (Previously Deleted) Auto-Discovered Devices
                if discoveryService.ignoredDeviceCount > 0 {
                    Section(header: Text("Previously Removed Devices")) {
                        Button {
                            ScrcpyHaptics.lightImpact()
                            discoveryService.restoreIgnoredDevicesAndRescan()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.uturn.backward.circle")
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(String(
                                        format: NSLocalizedString("Restore %d ignored device(s) & rescan", comment: "Restore ignored auto-discovered devices"),
                                        discoveryService.ignoredDeviceCount
                                    ))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.primary)
                                    Text("Devices you manually deleted are not re-added until restored or paired again.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationBarTitle("Nearby ADB Devices", displayMode: .inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            discoveryService.startMonitoring(triggerLANScan: true)
        }
    }

    private func connectableRow(for service: DiscoveredADBService) -> some View {
        let savedSessions = SessionManager.shared.loadSessions()
        let matchingSession = discoveryService.matchingSavedSession(for: service, in: savedSessions)
        let brand = matchingSession?.brandProfile ?? DeviceIdentityResolver.brandProfile(
            for: service.inferredIdentity?.resolvedManufacturer,
            deviceType: .adb
        )
        let title = matchingSession?.displayTitle ?? service.displayTitle

        return HStack(spacing: 12) {
            ManufacturerLogoBadgeView(
                brandProfile: brand,
                size: 40,
                cornerRadius: 11
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(service.endpointDisplay)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                    MetadataCapsuleTag(service.kind.localizedBadgeTitle, tint: .green)
                    if matchingSession != nil {
                        MetadataCapsuleTag(NSLocalizedString("Saved", comment: "LAN device already saved badge"), tint: .accentColor)
                    }
                }
            }

            Spacer(minLength: 6)

            Button {
                ScrcpyHaptics.mediumImpact()
                let sessionModel: ScrcpySessionModel
                if let matchingSession {
                    sessionModel = matchingSession
                } else {
                    sessionModel = discoveryService.makeTemporarySession(for: service)
                }
                let wrapped = ScrcpySession(sessionModel: sessionModel)
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onConnectSession?(wrapped)
                }
            } label: {
                Text(LocalizedStringKey("Connect"))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .adaptiveProminentCapsuleButton(tint: brand.accentColor)
            .adaptivePointerHover(.highlight)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                ScrcpyHaptics.mediumImpact()
                let target = matchingSession ?? discoveryService.makeTemporarySession(for: service)
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onConnectSession?(ScrcpySession(sessionModel: target))
                }
            } label: {
                Label("Connect", systemImage: "play.fill")
            }

            if matchingSession == nil {
                Button {
                    ScrcpyHaptics.lightImpact()
                    _ = discoveryService.saveDiscoveredServiceToList(service)
                } label: {
                    Label(NSLocalizedString("Save to List", comment: "Save LAN device to persistent list"), systemImage: "bookmark.fill")
                }
            }

            Button {
                UIPasteboard.general.string = service.endpointDisplay
                ScrcpyHaptics.lightImpact()
            } label: {
                Label("Copy Address", systemImage: "doc.on.doc")
            }

            if matchingSession == nil {
                Button(role: .destructive) {
                    ScrcpyHaptics.lightImpact()
                    discoveryService.ignoreDiscoveredService(service)
                } label: {
                    Label(NSLocalizedString("Hide Device", comment: "Hide discovered LAN device"), systemImage: "eye.slash")
                }
            }
        }
    }
}
