//
//  VirtualDisplayEngine.swift
//  Scrcpy Remote
//
//  Provides:
//  1. Pure iPadOS windowed viewport & touch-coordinate math (strictly scene-bounds based).
//  2. Virtual Desktop (DeX / --new-display) resolution, alignment, and tablet-friendly DPI calculator.
//  3. Debounced dynamic window resize adapter using scrcpy v4.0 SC_CONTROL_MSG_TYPE_RESIZE_DISPLAY.
//  4. Screen rotation controller (SC_CONTROL_MSG_TYPE_ROTATE_DEVICE for main display,
//     seamless aspect-ratio swap via RESIZE_DISPLAY or ROTATE_DEVICE for virtual display).
//

import Foundation
import UIKit

// MARK: - 1. iPadOS Windowed Viewport & Coordinate Mapping (Pure & Testable)

public enum IPadWindowViewportCalculator {
    /// Resolves the authoritative window bounds for iPadOS windowed/Split View/Stage Manager mode.
    /// Never uses UIScreen.main.bounds when valid scene bounds exist.
    public static func resolvedWindowBounds(sceneBounds: CGRect, fallbackBounds: CGRect) -> CGRect {
        if sceneBounds.size.width > 1 && sceneBounds.size.height > 1 {
            return CGRect(origin: .zero, size: sceneBounds.size)
        }
        if fallbackBounds.size.width > 1 && fallbackBounds.size.height > 1 {
            return CGRect(origin: .zero, size: fallbackBounds.size)
        }
        return .zero
    }

    /// Computes the centered aspect-fit video rect inside `windowBounds` so the remote screen
    /// is never clipped, stretched, or pinned into a corner.
    public static func aspectFitVideoRect(videoSize: CGSize, inWindowBounds windowBounds: CGRect) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0,
              windowBounds.width > 0, windowBounds.height > 0 else {
            return CGRect(origin: .zero, size: windowBounds.size)
        }

        let videoAspect = videoSize.width / videoSize.height
        let windowAspect = windowBounds.width / windowBounds.height

        let fittedWidth: CGFloat
        let fittedHeight: CGFloat
        if videoAspect > windowAspect {
            fittedWidth = windowBounds.width
            fittedHeight = windowBounds.width / videoAspect
        } else {
            fittedHeight = windowBounds.height
            fittedWidth = windowBounds.height * videoAspect
        }

        let originX = (windowBounds.width - fittedWidth) * 0.5
        let originY = (windowBounds.height - fittedHeight) * 0.5
        return CGRect(x: originX, y: originY, width: fittedWidth, height: fittedHeight)
    }

    /// Maps a point in iOS window coordinates (points) into remote frame pixel coordinates (1:1).
    public static func mapWindowPointToRemoteFrame(
        point: CGPoint,
        windowBounds: CGRect,
        remoteFrameSize: CGSize
    ) -> CGPoint? {
        guard remoteFrameSize.width > 0, remoteFrameSize.height > 0,
              windowBounds.width > 0, windowBounds.height > 0 else {
            return nil
        }

        let contentRect = aspectFitVideoRect(videoSize: remoteFrameSize, inWindowBounds: windowBounds)
        guard contentRect.width > 0, contentRect.height > 0 else { return nil }

        let normX = min(max((point.x - contentRect.minX) / contentRect.width, 0), 1)
        let normY = min(max((point.y - contentRect.minY) / contentRect.height, 0), 1)
        return CGPoint(
            x: (normX * remoteFrameSize.width).rounded(),
            y: (normY * remoteFrameSize.height).rounded()
        )
    }
}

// MARK: - 2. Virtual Desktop Resolution & DPI Calculator

public enum VirtualDisplayDPIMode: String, Codable, CaseIterable, Identifiable {
    case autoTablet = "auto"
    case compact = "compact"         // 160 dpi (desktop / multi-pane tablet UI)
    case comfortable = "comfortable" // 220 dpi (balanced iPad readability)
    case large = "large"             // 300 dpi (larger UI / iPhone comfort)
    case custom = "custom"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .autoTablet:
            return NSLocalizedString("Auto (Recommended Tablet Density)", comment: "Virtual display DPI mode")
        case .compact:
            return NSLocalizedString("Compact (160 DPI)", comment: "Virtual display DPI mode")
        case .comfortable:
            return NSLocalizedString("Balanced (220 DPI)", comment: "Virtual display DPI mode")
        case .large:
            return NSLocalizedString("Large (300 DPI)", comment: "Virtual display DPI mode")
        case .custom:
            return NSLocalizedString("Custom DPI", comment: "Virtual display DPI mode")
        }
    }

    public var fixedDPI: Int? {
        switch self {
        case .autoTablet, .custom: return nil
        case .compact: return 160
        case .comfortable: return 220
        case .large: return 300
        }
    }
}

public struct VirtualDisplaySpec: Equatable {
    public let width: Int
    public let height: Int
    public let dpi: Int

    public init(width: Int, height: Int, dpi: Int) {
        self.width = width
        self.height = height
        self.dpi = dpi
    }

    public var resolutionLabel: String {
        "\(width)x\(height)"
    }

    public var scrcpyFlagValue: String {
        "\(width)x\(height)/\(dpi)"
    }
}

public enum VirtualDisplayResolutionCalculator {
    public static let defaultAlignment: Int = 16
    public static let minDimension: Int = 480
    public static let defaultMaxLongEdgePhone: Int = 1920
    public static let defaultMaxLongEdgePad: Int = 2048
    public static let maxAllowedLongEdge: Int = 2880

    /// Aligns a dimension to a multiple of `alignment` (typically 8 or 16 for H.264/H.265 encoders)
    /// while respecting minimum bounds.
    public static func align(_ value: CGFloat, alignment: Int = defaultAlignment, minimum: Int = minDimension) -> Int {
        let safeAlign = max(8, alignment)
        let rounded = Int((value / CGFloat(safeAlign)).rounded()) * safeAlign
        let clampedMin = ((minimum + safeAlign - 1) / safeAlign) * safeAlign
        return max(clampedMin, rounded)
    }

    /// Computes an optimal, encoder-aligned virtual display resolution and DPI matching the
    /// live iPad/iPhone window dimensions (Split View, Slide Over, Stage Manager, or full screen).
    public static func calculateSpec(
        forWindowSize windowSizePoints: CGSize,
        scale: CGFloat,
        dpiMode: VirtualDisplayDPIMode = .autoTablet,
        customDPI: Int? = nil,
        maxLongEdge: Int? = nil,
        alignment: Int = defaultAlignment,
        isPad: Bool = (UIDevice.current.userInterfaceIdiom == .pad)
    ) -> VirtualDisplaySpec {
        let safeScale = max(1.0, min(scale, 3.0))
        let safeWindowW = max(240.0, windowSizePoints.width)
        let safeWindowH = max(240.0, windowSizePoints.height)

        var rawW = safeWindowW * safeScale
        var rawH = safeWindowH * safeScale

        let effectiveMaxEdge = min(
            maxAllowedLongEdge,
            max(1080, maxLongEdge ?? (isPad ? defaultMaxLongEdgePad : defaultMaxLongEdgePhone))
        )
        let longEdge = max(rawW, rawH)
        if longEdge > CGFloat(effectiveMaxEdge) {
            let ratio = CGFloat(effectiveMaxEdge) / longEdge
            rawW *= ratio
            rawH *= ratio
        }

        let alignedW = align(rawW, alignment: alignment, minimum: minDimension)
        let alignedH = align(rawH, alignment: alignment, minimum: minDimension)

        let dpi = resolveDPI(
            mode: dpiMode,
            customDPI: customDPI,
            pixelWidth: alignedW,
            pixelHeight: alignedH,
            isPad: isPad
        )
        return VirtualDisplaySpec(width: alignedW, height: alignedH, dpi: dpi)
    }

    /// Calculates tablet-friendly DPI so Android apps recognize >= 600dp smallestWidth on iPad
    /// and automatically activate tablet / landscape / multi-column layouts.
    public static func resolveDPI(
        mode: VirtualDisplayDPIMode,
        customDPI: Int?,
        pixelWidth: Int,
        pixelHeight: Int,
        isPad: Bool
    ) -> Int {
        if let fixed = mode.fixedDPI {
            return fixed
        }
        if mode == .custom, let custom = customDPI, (120...640).contains(custom) {
            return custom
        }

        // Auto mode: target >= 600dp smallest width on iPad / landscape windows so apps use tablet UI.
        let shortSide = min(pixelWidth, pixelHeight)
        if isPad || shortSide >= 960 {
            // smallestWidthDp = shortSide * 160 / dpi.
            // To keep smallestWidthDp around 640-800dp while remaining crisp & readable across
            // both 1280px multi-window panes and full-screen iPad Pro M4 native displays (2420/2752px):
            let idealDPI = Int((Double(shortSide) * 160.0 / 680.0).rounded())
            // Clamp into a comfortable tablet range [160, 420] and round to nearest 20
            let clamped = max(160, min(420, idealDPI))
            return ((clamped + 10) / 20) * 20
        } else {
            // Compact / phone-sized window: crisp phone density
            return 280
        }
    }

    /// Swaps width and height with encoder alignment for smooth virtual display orientation toggle.
    public static func swappedSizeForRotation(
        currentWidth: Int,
        currentHeight: Int,
        alignment: Int = defaultAlignment
    ) -> (width: Int, height: Int)? {
        guard currentWidth >= minDimension / 2, currentHeight >= minDimension / 2 else {
            return nil
        }
        let w = align(CGFloat(currentHeight), alignment: alignment, minimum: minDimension)
        let h = align(CGFloat(currentWidth), alignment: alignment, minimum: minDimension)
        return (w, h)
    }

    /// Returns true if the difference between current and target virtual display dimensions
    /// exceeds the debounce/hysteresis threshold (avoiding thrashing on tiny layout jitter).
    public static func shouldTriggerAdaptiveResize(
        currentWidth: Int,
        currentHeight: Int,
        targetWidth: Int,
        targetHeight: Int,
        minDeltaPx: Int = 48,
        minAspectDelta: Double = 0.04
    ) -> Bool {
        guard currentWidth > 0, currentHeight > 0, targetWidth > 0, targetHeight > 0 else {
            return true
        }
        if currentWidth == targetWidth && currentHeight == targetHeight {
            return false
        }
        let dw = abs(targetWidth - currentWidth)
        let dh = abs(targetHeight - currentHeight)
        let currentAspect = Double(currentWidth) / Double(currentHeight)
        let targetAspect = Double(targetWidth) / Double(targetHeight)
        let aspectDiff = abs(targetAspect - currentAspect) / max(currentAspect, 0.01)

        return dw >= minDeltaPx || dh >= minDeltaPx || aspectDiff >= minAspectDelta
    }
}

// MARK: - 3. Screen Rotation Controller (Requirement 2)

public enum ScreenRotationOutcome: Equatable {
    case rotatedMainDisplayViaProtocol
    case rotatedVirtualDisplayByResize(width: Int, height: Int)
    case rotatedVirtualDisplayViaProtocol
    case unsupportedVNC
    case controlChannelUnavailable
}

public protocol ScreenRotationDependencies {
    var isControlChannelReady: Bool { get }
    var isVirtualDisplaySession: Bool { get }
    var isVirtualDisplayFlexEnabled: Bool { get }
    func currentRemoteFrameSize() -> (width: Int, height: Int)?
    func sendRotateDeviceControlMessage() -> Bool
    func sendResizeVirtualDisplay(width: Int, height: Int) -> Bool
}

public final class ScreenRotationCoordinator {
    private let dependencies: ScreenRotationDependencies

    public init(dependencies: ScreenRotationDependencies) {
        self.dependencies = dependencies
    }

    public func rotate(deviceType: ScrcpyDeviceType) -> ScreenRotationOutcome {
        guard deviceType == .ADB else {
            return .unsupportedVNC
        }
        guard dependencies.isControlChannelReady else {
            return .controlChannelUnavailable
        }

        if dependencies.isVirtualDisplaySession && dependencies.isVirtualDisplayFlexEnabled,
           let current = dependencies.currentRemoteFrameSize(),
           let swapped = VirtualDisplayResolutionCalculator.swappedSizeForRotation(
               currentWidth: current.width,
               currentHeight: current.height
           ),
           swapped.width != current.width || swapped.height != current.height {
            if dependencies.sendResizeVirtualDisplay(width: swapped.width, height: swapped.height) {
                return .rotatedVirtualDisplayByResize(width: swapped.width, height: swapped.height)
            }
        }

        if dependencies.sendRotateDeviceControlMessage() {
            return dependencies.isVirtualDisplaySession
                ? .rotatedVirtualDisplayViaProtocol
                : .rotatedMainDisplayViaProtocol
        }
        return .controlChannelUnavailable
    }
}

private struct LiveScreenRotationDependencies: ScreenRotationDependencies {
    var isControlChannelReady: Bool {
        ScrcpyCoreIsHardwareKeyInjectionReady()
    }

    var isVirtualDisplaySession: Bool {
        VirtualDisplayWindowAdapter.shared.isVirtualDisplaySession
    }

    var isVirtualDisplayFlexEnabled: Bool {
        VirtualDisplayWindowAdapter.shared.isFlexResizeSupported
    }

    func currentRemoteFrameSize() -> (width: Int, height: Int)? {
        var w: Int32 = 0
        var h: Int32 = 0
        if ScrcpyCoreGetCurrentFrameSize(&w, &h), w > 0, h > 0 {
            return (Int(w), Int(h))
        }
        if GetCurrentRemoteOrientation(&w, &h), w > 0, h > 0 {
            return (Int(w), Int(h))
        }
        let tracked = VirtualDisplayWindowAdapter.shared.activeDisplayPixelSize
        if tracked.width > 0 && tracked.height > 0 {
            return (Int(tracked.width), Int(tracked.height))
        }
        return nil
    }

    func sendRotateDeviceControlMessage() -> Bool {
        ScrcpyCoreRotateDevice()
    }

    func sendResizeVirtualDisplay(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, width <= Int(UInt16.max), height <= Int(UInt16.max) else {
            return false
        }
        return ScrcpyCoreResizeVirtualDisplay(UInt16(width), UInt16(height))
    }
}

@objc public final class ScreenRotationController: NSObject {
    @objc public static let shared = ScreenRotationController()

    private override init() {
        super.init()
    }

    @objc public func rotateRemoteScreen(
        forDeviceType deviceType: ScrcpyDeviceType,
        inWindow window: UIWindow?
    ) {
        let coordinator = ScreenRotationCoordinator(dependencies: LiveScreenRotationDependencies())
        let outcome = coordinator.rotate(deviceType: deviceType)

        switch outcome {
        case .rotatedMainDisplayViaProtocol, .rotatedVirtualDisplayViaProtocol:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Rotated remote screen", comment: "Rotate button toast"),
                systemImage: "rotate.right.fill",
                tint: .systemBlue,
                in: window
            )

        case .rotatedVirtualDisplayByResize(let width, let height):
            // Mark the new virtual display resolution and pause auto-fit briefly so the user's
            // manual orientation choice is preserved until they resize the iPad window again.
            VirtualDisplayWindowAdapter.shared.recordManualRotationSize(width: width, height: height)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let orientationLabel = width >= height
                ? NSLocalizedString("Landscape", comment: "Landscape orientation")
                : NSLocalizedString("Portrait", comment: "Portrait orientation")
            let msg = String(
                format: NSLocalizedString("Virtual display rotated to %@ (%dx%d)", comment: "Virtual display rotated toast"),
                orientationLabel, width, height
            )
            RemoteScreenshotController.showToast(
                message: msg,
                systemImage: "rotate.right.fill",
                tint: .systemCyan,
                in: window
            )

        case .unsupportedVNC:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Screen rotation is only supported for ADB devices", comment: "Rotate unsupported VNC toast"),
                systemImage: "info.circle.fill",
                tint: .systemOrange,
                in: window
            )

        case .controlChannelUnavailable:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Device control channel is not ready yet", comment: "Control channel unavailable toast"),
                systemImage: "exclamationmark.triangle.fill",
                tint: .systemOrange,
                in: window
            )
        }
    }
}

// MARK: - 4. Dynamic Window Resize Adapter for Virtual Desktop (Requirement 3)

@objc public final class VirtualDisplayWindowAdapter: NSObject, ObservableObject {
    @objc public static let shared = VirtualDisplayWindowAdapter()

    @Published public private(set) var isVirtualDisplaySession: Bool = false
    @Published public private(set) var isFlexResizeSupported: Bool = false
    @Published public var isAutoAdaptEnabled: Bool = true
    @Published public private(set) var activeDisplayPixelSize: CGSize = .zero
    @Published public private(set) var activeDPI: Int = 220

    private var dpiMode: VirtualDisplayDPIMode = .autoTablet
    private var customDPI: Int? = nil
    private var pendingResizeWorkItem: DispatchWorkItem?
    private var lastObservedWindowPointsSize: CGSize = .zero
    private let debounceInterval: TimeInterval = 0.50

    private override init() {
        super.init()
    }

    public func configureForSession(
        isVirtualDisplay: Bool,
        flexEnabled: Bool,
        autoAdaptWindow: Bool,
        initialSpec: VirtualDisplaySpec?,
        dpiMode: VirtualDisplayDPIMode,
        customDPI: Int?
    ) {
        DispatchQueue.main.async {
            self.pendingResizeWorkItem?.cancel()
            self.pendingResizeWorkItem = nil
            self.isVirtualDisplaySession = isVirtualDisplay
            self.isFlexResizeSupported = isVirtualDisplay && flexEnabled
            self.isAutoAdaptEnabled = autoAdaptWindow
            self.dpiMode = dpiMode
            self.customDPI = customDPI
            self.lastObservedWindowPointsSize = .zero
            if let spec = initialSpec {
                self.activeDisplayPixelSize = CGSize(width: spec.width, height: spec.height)
                self.activeDPI = spec.dpi
            } else {
                self.activeDisplayPixelSize = .zero
            }
        }
    }

    @objc public func resetSession() {
        DispatchQueue.main.async {
            self.pendingResizeWorkItem?.cancel()
            self.pendingResizeWorkItem = nil
            self.isVirtualDisplaySession = false
            self.isFlexResizeSupported = false
            self.activeDisplayPixelSize = .zero
            self.lastObservedWindowPointsSize = .zero
        }
    }

    public func recordManualRotationSize(width: Int, height: Int) {
        DispatchQueue.main.async {
            self.pendingResizeWorkItem?.cancel()
            self.pendingResizeWorkItem = nil
            self.activeDisplayPixelSize = CGSize(width: width, height: height)
            // Lock auto-fit after an explicit manual rotation so the user's chosen aspect stays put;
            // user can re-enable auto-fit anytime in the Remote Apps / Virtual Display panel.
            self.isAutoAdaptEnabled = false
        }
    }

    public func setAutoAdaptEnabled(_ enabled: Bool, immediateWindow: UIWindow? = nil) {
        isAutoAdaptEnabled = enabled
        if enabled, let win = immediateWindow ?? ScrcpyResolveSDLUIWindow() {
            let size = win.bounds.size
            let scale = win.screen.scale
            scheduleAdaptiveResizeIfNeeded(windowSizePoints: size, scale: scale, window: win, debounce: 0.15)
        }
    }

    /// Called by `SDL_uikitviewcontroller+Extend.m` whenever the iPadOS/iOS window bounds change.
    @objc public func handleWindowSizeChanged(
        _ windowSizePoints: CGSize,
        scale: CGFloat,
        inWindow window: UIWindow?
    ) {
        guard windowSizePoints.width > 100, windowSizePoints.height > 100 else { return }
        guard isVirtualDisplaySession, isFlexResizeSupported, isAutoAdaptEnabled else {
            lastObservedWindowPointsSize = windowSizePoints
            return
        }

        // Ignore duplicate callbacks for identical window sizes
        if abs(windowSizePoints.width - lastObservedWindowPointsSize.width) < 2 &&
           abs(windowSizePoints.height - lastObservedWindowPointsSize.height) < 2 {
            return
        }
        lastObservedWindowPointsSize = windowSizePoints

        scheduleAdaptiveResizeIfNeeded(
            windowSizePoints: windowSizePoints,
            scale: scale,
            window: window,
            debounce: debounceInterval
        )
    }

    private func scheduleAdaptiveResizeIfNeeded(
        windowSizePoints: CGSize,
        scale: CGFloat,
        window: UIWindow?,
        debounce: TimeInterval
    ) {
        pendingResizeWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self, weak window] in
            guard let self = self else { return }
            guard self.isVirtualDisplaySession, self.isFlexResizeSupported, self.isAutoAdaptEnabled else { return }
            guard ScrcpyCoreIsHardwareKeyInjectionReady() else { return }

            let spec = VirtualDisplayResolutionCalculator.calculateSpec(
                forWindowSize: windowSizePoints,
                scale: scale,
                dpiMode: self.dpiMode,
                customDPI: self.customDPI
            )

            var curW: Int32 = Int32(self.activeDisplayPixelSize.width)
            var curH: Int32 = Int32(self.activeDisplayPixelSize.height)
            var liveW: Int32 = 0
            var liveH: Int32 = 0
            if ScrcpyCoreGetCurrentFrameSize(&liveW, &liveH), liveW > 0, liveH > 0 {
                curW = liveW
                curH = liveH
            }

            guard VirtualDisplayResolutionCalculator.shouldTriggerAdaptiveResize(
                currentWidth: Int(curW),
                currentHeight: Int(curH),
                targetWidth: spec.width,
                targetHeight: spec.height
            ) else {
                return
            }

            let sent = ScrcpyCoreResizeVirtualDisplay(UInt16(spec.width), UInt16(spec.height))
            if sent {
                self.activeDisplayPixelSize = CGSize(width: spec.width, height: spec.height)
                let msg = String(
                    format: NSLocalizedString("Virtual display adapted to %dx%d", comment: "Virtual display adaptive resize toast"),
                    spec.width, spec.height
                )
                RemoteScreenshotController.showToast(
                    message: msg,
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    tint: .systemCyan,
                    in: window
                )
            }
        }

        pendingResizeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: workItem)
    }

    @objc public var isActiveVirtualDisplay: Bool {
        isVirtualDisplaySession
    }
}
