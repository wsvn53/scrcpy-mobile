//
//  ScrcpyMainStreamTelemetryBridge.swift
//  Scrcpy Remote
//
//  Lightweight Objective-C bridge supplying live stream telemetry formatting,
//  preference observation, and lock-free TCP connect RTT probing to the
//  default (C / SDL3) mirroring floating bar (`ScrcpyMenuView`).
//

import Combine
import Foundation

@objcMembers
public final class ScrcpyMainStreamTelemetryBridge: NSObject {
    public static let shared = ScrcpyMainStreamTelemetryBridge()
    public static let preferenceChangedNotification = Notification.Name("ScrcpyLiveTelemetryPreferenceChangedNotification")

    private var cancellable: AnyCancellable?
    private var rttTimer: DispatchSourceTimer?
    private let rttLock = NSLock()
    private var latestRTTMs: Double = 0

    private override init() {
        super.init()
        DispatchQueue.main.async { [weak self] in
            self?.cancellable = MultiWindowPreferencesStore.shared.$showLiveTelemetryInFloatingBar
                .removeDuplicates()
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { _ in
                    NotificationCenter.default.post(
                        name: ScrcpyMainStreamTelemetryBridge.preferenceChangedNotification,
                        object: nil
                    )
                }
        }
    }

    public static func isEnabled() -> Bool {
        if Thread.isMainThread {
            return MultiWindowPreferencesStore.shared.showLiveTelemetryInFloatingBar
        }
        return DispatchQueue.main.sync {
            MultiWindowPreferencesStore.shared.showLiveTelemetryInFloatingBar
        }
    }

    public func currentRTTMs() -> Double {
        rttLock.lock()
        defer { rttLock.unlock() }
        return latestRTTMs
    }

    public func startRTTProbe() {
        stopRTTProbe()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.4, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let endpoint: (host: String, port: Int)? = DispatchQueue.main.sync {
                guard let host = SessionConnectionManager.shared.activeTelemetryHost(),
                      SessionConnectionManager.shared.activeTelemetryPort() > 0 else {
                    return nil
                }
                return (host, SessionConnectionManager.shared.activeTelemetryPort())
            }
            guard let endpoint else {
                self.setRTT(0)
                return
            }
            if let rtt = NativeVirtualAppSession.measureTCPConnectRTTMs(
                host: endpoint.host,
                port: endpoint.port,
                timeoutMs: 1200
            ) {
                self.setRTT(rtt)
            }
        }
        rttLock.lock()
        rttTimer = timer
        rttLock.unlock()
        timer.resume()
    }

    public func stopRTTProbe() {
        rttLock.lock()
        let existing = rttTimer
        rttTimer = nil
        latestRTTMs = 0
        rttLock.unlock()
        existing?.cancel()
    }

    private func setRTT(_ value: Double) {
        rttLock.lock()
        latestRTTMs = value
        rttLock.unlock()
    }

    /// Compact pill text for the collapsed floating handle (e.g. `60fps · 8.4M · 11ms`).
    public static func formatCompactText(
        fps: Double,
        bitrateKbps: Double,
        rttMs: Double,
        decodeLatencyMs: Double
    ) -> String {
        var parts: [String] = []
        let roundedFPS = max(0, Int(fps.rounded()))
        parts.append("\(roundedFPS)fps")
        let kbps = max(0, Int(bitrateKbps.rounded()))
        if kbps > 0 {
            parts.append(VirtualStreamTelemetryFormatter.formatBitrateShort(kbps: kbps))
        }
        if rttMs > 0 {
            parts.append(String(format: "%.0fms", rttMs))
        } else if decodeLatencyMs > 0 {
            parts.append(String(format: "%.1fms", decodeLatencyMs))
        }
        return parts.joined(separator: " · ")
    }

    /// Primary header line for expanded toolbar (e.g. `1080×2400 · 60fps · 8.4 Mbps`).
    public static func formatHeaderPrimary(
        width: Int,
        height: Int,
        fps: Double,
        bitrateKbps: Double,
        droppedFrames: Int
    ) -> String {
        var parts: [String] = []
        if width > 0 && height > 0 {
            parts.append("\(width)×\(height)")
        }
        parts.append("\(max(0, Int(fps.rounded())))fps")
        let kbps = max(0, Int(bitrateKbps.rounded()))
        if kbps > 0 {
            parts.append(VirtualStreamTelemetryFormatter.formatBitrateLong(kbps: kbps))
        }
        if droppedFrames > 0 {
            parts.append(String(format: NSLocalizedString("Drop %d", comment: "Dropped frames count"), droppedFrames))
        }
        return parts.joined(separator: " · ")
    }

    /// Secondary latency line for expanded toolbar (e.g. `Decode 3.2ms · Frame 16.7ms · RTT 11ms`).
    public static func formatHeaderSecondary(
        decodeLatencyMs: Double,
        frameIntervalMs: Double,
        rttMs: Double
    ) -> String {
        var parts: [String] = []
        if decodeLatencyMs > 0 {
            parts.append(String(format: NSLocalizedString("Decode %.1fms", comment: "Decode latency metric"), decodeLatencyMs))
        }
        if frameIntervalMs > 0 {
            parts.append(String(format: NSLocalizedString("Frame %.1fms", comment: "Frame interval metric"), frameIntervalMs))
        }
        if rttMs > 0 {
            parts.append(String(format: NSLocalizedString("RTT %.0fms", comment: "Transport RTT metric"), rttMs))
        }
        return parts.joined(separator: " · ")
    }
}
