//
//  RemoteHapticPlayer.swift
//  Scrcpy Remote
//
//  CoreHaptics renderer for SCMC v1 EVT_HAPTIC (0x11) events forwarded from Android.
//  Explicitly configures `CHHapticEngine.playsHapticsOnly = true` so CoreHaptics
//  never touches `AVAudioSession` or disturbs background music / SDL3 audio mix mode.
//

import CoreHaptics
import Foundation
import UIKit

// MARK: - Haptic Settings & Parameter Math

public enum RemoteHapticSettings {
    public static let syncEnabledKey = "settings.haptics.sync_android"
    public static let intensityScaleKey = "settings.haptics.intensity_scale"

    public static let defaultSyncEnabled: Bool = true
    public static let defaultIntensityScale: Double = 1.0

    public static var syncAndroidHaptics: Bool {
        get {
            if UserDefaults.standard.object(forKey: syncEnabledKey) == nil {
                return defaultSyncEnabled
            }
            return UserDefaults.standard.bool(forKey: syncEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: syncEnabledKey)
        }
    }

    public static var intensityScale: Double {
        get {
            if UserDefaults.standard.object(forKey: intensityScaleKey) == nil {
                return defaultIntensityScale
            }
            return RemoteHapticMath.clampScale(UserDefaults.standard.double(forKey: intensityScaleKey))
        }
        set {
            UserDefaults.standard.set(RemoteHapticMath.clampScale(newValue), forKey: intensityScaleKey)
        }
    }
}

public struct RemoteHapticResolvedParameters: Equatable, Sendable {
    public let intensity: Float
    public let sharpness: Float
    public let duration: TimeInterval

    public init(intensity: Float, sharpness: Float, duration: TimeInterval) {
        self.intensity = intensity
        self.sharpness = sharpness
        self.duration = duration
    }
}

public enum RemoteHapticMath {
    public static let minIntensity: Float = 0.05
    public static let maxIntensity: Float = 1.0
    public static let minScale: Double = 0.5
    public static let maxScale: Double = 1.5
    public static let minContinuousDuration: TimeInterval = 0.03
    public static let maxContinuousDuration: TimeInterval = 5.0

    public static func clampScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return RemoteHapticSettings.defaultIntensityScale }
        return min(maxScale, max(minScale, scale))
    }

    public static func resolve(
        intensityByte: UInt8,
        sharpnessByte: UInt8,
        durationMs: UInt16,
        userScale: Double
    ) -> RemoteHapticResolvedParameters {
        let clampedScale = Float(clampScale(userScale))
        let rawIntensity = (Float(intensityByte) / 255.0) * clampedScale
        let intensity = min(maxIntensity, max(minIntensity, rawIntensity))
        let sharpness = min(1.0, max(0.0, Float(sharpnessByte) / 255.0))
        let rawDuration = Double(durationMs) / 1000.0
        let duration = max(minContinuousDuration, min(maxContinuousDuration, rawDuration))
        return RemoteHapticResolvedParameters(
            intensity: intensity,
            sharpness: sharpness,
            duration: duration
        )
    }

    public static func resolve(
        event: RemoteHapticEvent,
        userScale: Double
    ) -> RemoteHapticResolvedParameters {
        resolve(
            intensityByte: event.intensity,
            sharpnessByte: event.sharpness,
            durationMs: event.durationMs,
            userScale: userScale
        )
    }
}

// MARK: - CoreHaptics Player

public final class RemoteHapticPlayer {
    public static let shared = RemoteHapticPlayer()

    private let supportsCoreHaptics: Bool
    private var engine: CHHapticEngine?
    private var isEngineRunning: Bool = false
    private var isSessionActive: Bool = false

    private var activeContinuousPlayer: CHHapticAdvancedPatternPlayer?
    private var activeContinuousExpiry: TimeInterval?
    private var activeContinuousToken: UInt64 = 0

    private var resignActiveObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    private init() {
        self.supportsCoreHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
        registerLifecycleObservers()
    }

    deinit {
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Session & Lifecycle Control

    public func setSessionActive(_ active: Bool) {
        runOnMain {
            self.isSessionActive = active
            if !active {
                self.stopActiveContinuousLocked()
                self.stopEngineLocked()
            }
        }
    }

    /// Immediately interrupts any in-flight continuous vibration (e.g. when toggled off or disconnected).
    public func stopActiveContinuous() {
        runOnMain {
            self.stopActiveContinuousLocked()
        }
    }

    /// Stops any active continuous vibration and shuts down the haptic engine.
    public func stopAll() {
        runOnMain {
            self.stopActiveContinuousLocked()
            self.stopEngineLocked()
        }
    }

    // MARK: - Event Dispatch

    public func handleEvent(_ event: RemoteHapticEvent) {
        runOnMain {
            if event.kind == .stop {
                self.stopActiveContinuousLocked()
                return
            }

            guard self.isSessionActive,
                  RemoteHapticSettings.syncAndroidHaptics,
                  UIApplication.shared.applicationState == .active else {
                return
            }

            let params = RemoteHapticMath.resolve(
                event: event,
                userScale: RemoteHapticSettings.intensityScale
            )

            guard self.supportsCoreHaptics else {
                self.playFallbackImpactLocked(params: params, kind: event.kind)
                return
            }

            switch event.kind {
            case .stop:
                self.stopActiveContinuousLocked()
            case .transient:
                self.playTransientLocked(params: params)
            case .continuous:
                self.playContinuousLocked(params: params)
            }
        }
    }

    // MARK: - CoreHaptics Engine Management (Main Thread Only)

    private func registerLifecycleObservers() {
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopActiveContinuousLocked()
        }

        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopActiveContinuousLocked()
            self?.stopEngineLocked()
        }
    }

    private func ensureEngineRunningLocked() -> CHHapticEngine? {
        guard supportsCoreHaptics else { return nil }

        if engine == nil {
            do {
                let newEngine = try CHHapticEngine()
                // CRITICAL: Never touch AVAudioSession so background music / SDL3 audio mix mode stays intact.
                newEngine.playsHapticsOnly = true
                newEngine.isAutoShutdownEnabled = true

                newEngine.stoppedHandler = { [weak self] reason in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.isEngineRunning = false
                        self.activeContinuousPlayer = nil
                        self.activeContinuousExpiry = nil
                        print("ℹ️ [RemoteHaptic] Engine stopped (reason=\(reason.rawValue))")
                    }
                }

                newEngine.resetHandler = { [weak self] in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.isEngineRunning = false
                        self.activeContinuousPlayer = nil
                        self.activeContinuousExpiry = nil
                        print("🔄 [RemoteHaptic] Engine reset; will restart on next foreground haptic")
                    }
                }

                self.engine = newEngine
                self.isEngineRunning = false
            } catch {
                print("⚠️ [RemoteHaptic] Failed to create CHHapticEngine: \(error.localizedDescription)")
                return nil
            }
        }

        guard let currentEngine = engine else { return nil }
        if !isEngineRunning {
            do {
                try currentEngine.start()
                isEngineRunning = true
            } catch {
                print("⚠️ [RemoteHaptic] Failed to start CHHapticEngine: \(error.localizedDescription)")
                isEngineRunning = false
                return nil
            }
        }

        return currentEngine
    }

    private func stopEngineLocked() {
        isEngineRunning = false
        guard let currentEngine = engine else { return }
        currentEngine.stop { error in
            if let error = error {
                print("⚠️ [RemoteHaptic] Engine stop error: \(error.localizedDescription)")
            }
        }
    }

    private func playTransientLocked(params: RemoteHapticResolvedParameters, allowRetry: Bool = true) {
        guard let currentEngine = ensureEngineRunningLocked() else { return }

        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: params.intensity)
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: params.sharpness)
        let event = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [intensityParam, sharpnessParam],
            relativeTime: 0
        )

        do {
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try currentEngine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            if allowRetry && shouldRestartEngine(after: error) {
                isEngineRunning = false
                playTransientLocked(params: params, allowRetry: false)
            } else {
                print("⚠️ [RemoteHaptic] Transient playback failed: \(error.localizedDescription)")
            }
        }
    }

    private func playContinuousLocked(params: RemoteHapticResolvedParameters, allowRetry: Bool = true) {
        // Always interrupt any in-flight continuous vibration first to prevent overlap.
        stopActiveContinuousLocked()

        guard let currentEngine = ensureEngineRunningLocked() else { return }

        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: params.intensity)
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: params.sharpness)
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [intensityParam, sharpnessParam],
            relativeTime: 0,
            duration: params.duration
        )

        do {
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try currentEngine.makeAdvancedPlayer(with: pattern)
            activeContinuousToken &+= 1
            let token = activeContinuousToken
            let expiry = CACurrentMediaTime() + params.duration
            activeContinuousPlayer = player
            activeContinuousExpiry = expiry

            player.completionHandler = { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.activeContinuousToken == token else { return }
                    self.activeContinuousPlayer = nil
                    self.activeContinuousExpiry = nil
                }
            }

            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            activeContinuousPlayer = nil
            activeContinuousExpiry = nil
            if allowRetry && shouldRestartEngine(after: error) {
                isEngineRunning = false
                playContinuousLocked(params: params, allowRetry: false)
            } else {
                print("⚠️ [RemoteHaptic] Continuous playback failed: \(error.localizedDescription)")
            }
        }
    }

    private func stopActiveContinuousLocked() {
        activeContinuousToken &+= 1
        let player = activeContinuousPlayer
        let expiry = activeContinuousExpiry
        activeContinuousPlayer = nil
        activeContinuousExpiry = nil

        guard let player else { return }
        if let expiry, CACurrentMediaTime() >= expiry + 0.05 {
            // Already finished naturally; ignore stop error cleanly.
            try? player.stop(atTime: CHHapticTimeImmediate)
            return
        }
        do {
            try player.stop(atTime: CHHapticTimeImmediate)
        } catch {
            // Engine may already have stopped/reset; safe to ignore.
        }
    }

    private func shouldRestartEngine(after error: Error) -> Bool {
        if let hapticError = error as? CHHapticError {
            return hapticError.code == .engineNotRunning || hapticError.code == .serverInterrupted
        }
        let nsError = error as NSError
        guard nsError.domain == CHHapticError.errorDomain else { return false }
        let code = CHHapticError.Code(rawValue: nsError.code)
        return code == .engineNotRunning || code == .serverInterrupted
    }

    // MARK: - Fallback for Hardware Without CoreHaptics

    private func playFallbackImpactLocked(params: RemoteHapticResolvedParameters, kind: RemoteHapticKind) {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        switch kind {
        case .continuous:
            style = .medium
        case .transient:
            if params.intensity < 0.35 {
                style = .light
            } else if params.intensity < 0.72 {
                style = .medium
            } else {
                style = .heavy
            }
        case .stop:
            return
        }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred(intensity: CGFloat(params.intensity))
    }

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
