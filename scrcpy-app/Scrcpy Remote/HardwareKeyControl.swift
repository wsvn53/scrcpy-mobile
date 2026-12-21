//
//  HardwareKeyControl.swift
//  Scrcpy Remote
//
//  Android physical hardware key definitions, short-press & long-press scrcpy
//  control protocol injection planner/executor, and collapsible floating keypad
//  panel anchored to the Hardware Keys button inside ScrcpyMenuView.
//

import Foundation
import UIKit

// MARK: - Press Mode & Hardware Key Model

@objc public enum HardwareKeyPressMode: Int, CaseIterable {
    case shortPress = 0
    case longPress = 1

    public var localizedTitle: String {
        switch self {
        case .shortPress:
            return NSLocalizedString("Press", comment: "Hardware key mode: short press")
        case .longPress:
            return NSLocalizedString("Long Press", comment: "Hardware key mode: long press")
        }
    }

    public var accentColor: UIColor {
        switch self {
        case .shortPress:
            return .systemBlue
        case .longPress:
            return .systemOrange
        }
    }
}

public enum AndroidHardwareKey: Int32, CaseIterable, Identifiable, Equatable {
    case power = 26         // KEYCODE_POWER
    case volumeUp = 24      // KEYCODE_VOLUME_UP
    case volumeDown = 25    // KEYCODE_VOLUME_DOWN
    case volumeMute = 164   // KEYCODE_VOLUME_MUTE
    case wakeup = 224       // KEYCODE_WAKEUP
    case sleep = 223        // KEYCODE_SLEEP
    case assist = 219       // KEYCODE_ASSIST
    case camera = 27        // KEYCODE_CAMERA

    public var id: Int32 { rawValue }

    public var androidKeycode: Int32 { rawValue }

    public var localizationKey: String {
        switch self {
        case .power: return "Power"
        case .volumeUp: return "Volume +"
        case .volumeDown: return "Volume -"
        case .volumeMute: return "Mute"
        case .wakeup: return "Wake Up"
        case .sleep: return "Sleep / Lock"
        case .assist: return "Assistant"
        case .camera: return "Camera Shutter"
        }
    }

    public var localizedTitle: String {
        NSLocalizedString(localizationKey, comment: "Android physical hardware key label")
    }

    public var primarySymbolName: String {
        switch self {
        case .power: return "power"
        case .volumeUp: return "speaker.plus.fill"
        case .volumeDown: return "speaker.minus.fill"
        case .volumeMute: return "speaker.slash.fill"
        case .wakeup: return "sun.max.fill"
        case .sleep: return "moon.fill"
        case .assist: return "mic.fill"
        case .camera: return "camera.shutter.button.fill"
        }
    }

    public var fallbackSymbolName: String {
        switch self {
        case .power: return "power"
        case .volumeUp: return "speaker.wave.3.fill"
        case .volumeDown: return "speaker.wave.1.fill"
        case .volumeMute: return "speaker.slash.fill"
        case .wakeup: return "sun.max.fill"
        case .sleep: return "moon.fill"
        case .assist: return "mic.fill"
        case .camera: return "camera.aperture"
        }
    }

    public var tintColor: UIColor {
        switch self {
        case .power: return .systemRed
        case .volumeUp, .volumeDown: return .systemBlue
        case .volumeMute: return .systemIndigo
        case .wakeup: return .systemYellow
        case .sleep: return .systemPurple
        case .assist: return .systemTeal
        case .camera: return .systemGreen
        }
    }

    public func symbolImage(pointSize: CGFloat = 18) -> UIImage? {
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        return UIImage(systemName: primarySymbolName, withConfiguration: cfg)
            ?? UIImage(systemName: fallbackSymbolName, withConfiguration: cfg)
    }

    public func feedbackMessage(for mode: HardwareKeyPressMode) -> String {
        switch mode {
        case .shortPress:
            return String(
                format: NSLocalizedString("Pressed %@", comment: "Hardware key short press toast"),
                localizedTitle
            )
        case .longPress:
            return String(
                format: NSLocalizedString("Long-pressed %@", comment: "Hardware key long press toast"),
                localizedTitle
            )
        }
    }
}

// MARK: - Testable Key Injection Sequence Planner

public struct HardwareKeyInjectionStep: Equatable {
    public let keycode: Int32
    public let isDown: Bool
    public let repeatCount: UInt32
    public let delaySeconds: TimeInterval

    public init(keycode: Int32, isDown: Bool, repeatCount: UInt32, delaySeconds: TimeInterval) {
        self.keycode = keycode
        self.isDown = isDown
        self.repeatCount = repeatCount
        self.delaySeconds = delaySeconds
    }
}

/// Pure planner generating the exact scrcpy `SC_CONTROL_MSG_TYPE_INJECT_KEYCODE` sequence.
/// - Short press: ACTION_DOWN (repeat=0) -> 40ms -> ACTION_UP (repeat=0).
/// - Long press:  ACTION_DOWN (repeat=0) -> periodic repeat frames -> 750ms -> ACTION_UP (repeat=0),
///   satisfying both Android's SingleKeyGestureDetector long-press timeout (>= 500ms for Power menu)
///   and repeat-based key handlers (volume ramping, onKeyLongPress).
public enum HardwareKeyEventPlanner {
    public static let shortPressDuration: TimeInterval = 0.04
    public static let longPressDuration: TimeInterval = 0.75

    public static func steps(
        for key: AndroidHardwareKey,
        mode: HardwareKeyPressMode
    ) -> [HardwareKeyInjectionStep] {
        let code = key.androidKeycode
        switch mode {
        case .shortPress:
            return [
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 0, delaySeconds: 0.0),
                HardwareKeyInjectionStep(keycode: code, isDown: false, repeatCount: 0, delaySeconds: shortPressDuration)
            ]
        case .longPress:
            return [
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 0, delaySeconds: 0.0),
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 1, delaySeconds: 0.20),
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 2, delaySeconds: 0.35),
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 3, delaySeconds: 0.50),
                HardwareKeyInjectionStep(keycode: code, isDown: true, repeatCount: 4, delaySeconds: 0.65),
                HardwareKeyInjectionStep(keycode: code, isDown: false, repeatCount: 0, delaySeconds: longPressDuration)
            ]
        }
    }
}

// MARK: - Hardware Key Injector

public final class HardwareKeyInjector {
    public typealias SendKeyClosure = (_ keycode: Int32, _ isDown: Bool, _ repeatCount: UInt32) -> Bool
    public typealias ReadinessClosure = () -> Bool

    public static let shared = HardwareKeyInjector()

    private let isReadyProvider: ReadinessClosure
    private let sendKey: SendKeyClosure
    private let dispatchQueue: DispatchQueue
    private var pendingWorkItems: [DispatchWorkItem] = []

    public init(
        isReadyProvider: @escaping ReadinessClosure = { ScrcpyCoreIsHardwareKeyInjectionReady() },
        sendKey: @escaping SendKeyClosure = { keycode, isDown, repeatCount in
            ScrcpyCoreInjectAndroidKeycode(keycode, isDown, repeatCount)
        },
        dispatchQueue: DispatchQueue = .main
    ) {
        self.isReadyProvider = isReadyProvider
        self.sendKey = sendKey
        self.dispatchQueue = dispatchQueue
    }

    public var isReady: Bool {
        isReadyProvider()
    }

    /// Schedules the key injection sequence. Returns `true` if the initial ACTION_DOWN
    /// was accepted by the control channel.
    @discardableResult
    public func inject(
        key: AndroidHardwareKey,
        mode: HardwareKeyPressMode,
        onCompleted: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard isReadyProvider() else {
            onCompleted?(false)
            return false
        }

        let sequence = HardwareKeyEventPlanner.steps(for: key, mode: mode)
        guard let first = sequence.first else {
            onCompleted?(false)
            return false
        }

        let firstOK = sendKey(first.keycode, first.isDown, first.repeatCount)
        guard firstOK else {
            onCompleted?(false)
            return false
        }

        let remaining = Array(sequence.dropFirst())
        if remaining.isEmpty {
            onCompleted?(true)
            return true
        }

        for (index, step) in remaining.enumerated() {
            let isLast = (index == remaining.count - 1)
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let sent = self.sendKey(step.keycode, step.isDown, step.repeatCount)
                if isLast {
                    onCompleted?(sent)
                }
            }
            pendingWorkItems.append(workItem)
            dispatchQueue.asyncAfter(deadline: .now() + step.delaySeconds, execute: workItem)
        }
        return true
    }

    public func cancelPendingInjections() {
        for item in pendingWorkItems {
            item.cancel()
        }
        pendingWorkItems.removeAll()
    }
}

// MARK: - Collapsible Hardware Key Floating Panel (Bridged to Objective-C ScrcpyMenuView)

@objc public final class HardwareKeyPanelView: UIView {
    @objc public private(set) var pressMode: HardwareKeyPressMode = .shortPress
    @objc public var onRequestDismiss: (() -> Void)?

    private let effectContainer = UIView()
    private var effectView: UIVisualEffectView?
    private let headerLabel = UILabel()
    private let modeSegmentedControl = UISegmentedControl()
    private let modeHintLabel = UILabel()
    private let gridContainer = UIView()
    private var keyButtons: [UIButton] = []

    private var currentColumns: Int = 2

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Preferred panel size tailored for compact (iPhone 2x4) vs wide (iPad 4x2) layouts.
    @objc public static func preferredSize(forWindowBounds bounds: CGRect, isPad: Bool) -> CGSize {
        let useWideGrid = isPad && bounds.width >= 600
        if useWideGrid {
            return CGSize(width: 416, height: 228)
        }
        let compactWidth = min(312, max(256, bounds.width - 24))
        return CGSize(width: compactWidth, height: 326)
    }

    /// Computes and applies the panel frame safely clamped within `safeAreaInsets`.
    @objc(updatePlacementAnchoredTo:menuRect:in:)
    public func updatePlacement(
        anchoredTo anchorRect: CGRect,
        menuRect: CGRect,
        in window: UIWindow
    ) {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let targetSize = Self.preferredSize(forWindowBounds: window.bounds, isPad: isPad)
        let placement = IPadLayoutMetrics.popupPlacement(
            panelSize: targetSize,
            anchorRect: anchorRect,
            menuRect: menuRect,
            in: window.bounds,
            safeAreaInsets: window.safeAreaInsets,
            spacing: 10,
            margin: 10
        )
        currentColumns = (placement.frame.width >= 360) ? 4 : 2
        frame = placement.frame
        setNeedsLayout()
        layoutIfNeeded()
    }

    @objc public func updatePressMode(_ mode: HardwareKeyPressMode) {
        pressMode = mode
        modeSegmentedControl.selectedSegmentIndex = mode.rawValue
        updateModeAppearance()
    }

    private func setupUI() {
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.36
        layer.shadowOffset = CGSize(width: 0, height: 8)
        layer.shadowRadius = 18

        effectContainer.layer.cornerRadius = 22
        effectContainer.layer.cornerCurve = .continuous
        effectContainer.clipsToBounds = true
        addSubview(effectContainer)

        let visualEffect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            glass.tintColor = UIColor(white: 0.08, alpha: 0.48)
            visualEffect = glass
        } else {
            visualEffect = UIBlurEffect(style: .systemThickMaterialDark)
        }
        let ev = UIVisualEffectView(effect: visualEffect)
        ev.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        effectContainer.addSubview(ev)
        effectView = ev

        if #available(iOS 26.0, *) {
            // Liquid Glass provides specular edge highlight
        } else {
            effectContainer.layer.borderWidth = 0.75
            effectContainer.layer.borderColor = UIColor(white: 1.0, alpha: 0.18).cgColor
        }

        headerLabel.text = NSLocalizedString("Hardware Keys", comment: "Hardware keys panel title")
        headerLabel.textColor = .white
        headerLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        effectContainer.addSubview(headerLabel)

        modeSegmentedControl.insertSegment(withTitle: HardwareKeyPressMode.shortPress.localizedTitle, at: 0, animated: false)
        modeSegmentedControl.insertSegment(withTitle: HardwareKeyPressMode.longPress.localizedTitle, at: 1, animated: false)
        modeSegmentedControl.selectedSegmentIndex = 0
        modeSegmentedControl.backgroundColor = UIColor(white: 1.0, alpha: 0.12)
        modeSegmentedControl.setTitleTextAttributes([
            .foregroundColor: UIColor(white: 0.85, alpha: 1.0),
            .font: UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        ], for: .normal)
        modeSegmentedControl.setTitleTextAttributes([
            .foregroundColor: UIColor.white,
            .font: UIFont.systemFont(ofSize: 12.5, weight: .bold)
        ], for: .selected)
        modeSegmentedControl.addTarget(self, action: #selector(handleModeChanged), for: .valueChanged)
        effectContainer.addSubview(modeSegmentedControl)

        modeHintLabel.font = .systemFont(ofSize: 11, weight: .medium)
        modeHintLabel.textColor = UIColor(white: 0.78, alpha: 1.0)
        modeHintLabel.textAlignment = .left
        effectContainer.addSubview(modeHintLabel)

        gridContainer.backgroundColor = .clear
        effectContainer.addSubview(gridContainer)

        for key in AndroidHardwareKey.allCases {
            let button = makeKeyButton(for: key)
            keyButtons.append(button)
            gridContainer.addSubview(button)
        }

        updateModeAppearance()
    }

    private func makeKeyButton(for key: AndroidHardwareKey) -> UIButton {
        let button = UIButton(type: .custom)
        button.tag = Int(key.androidKeycode)
        button.accessibilityIdentifier = "hw_key_\(key.androidKeycode)"
        button.accessibilityLabel = key.localizedTitle
        button.backgroundColor = UIColor(white: 1.0, alpha: 0.11)
        button.layer.cornerRadius = 13
        button.layer.cornerCurve = .continuous
        button.layer.borderWidth = 0.65
        button.layer.borderColor = UIColor(white: 1.0, alpha: 0.14).cgColor

        let iconView = UIImageView(image: key.symbolImage(pointSize: 17))
        iconView.tintColor = key.tintColor
        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        iconView.tag = 101

        let titleLabel = UILabel()
        titleLabel.text = key.localizedTitle
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.8
        titleLabel.isUserInteractionEnabled = false
        titleLabel.tag = 102

        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.heightAnchor.constraint(equalToConstant: 20),
            stack.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: button.centerYAnchor)
        ])

        button.addTarget(self, action: #selector(keyButtonTouchDown(_:)), for: .touchDown)
        button.addTarget(self, action: #selector(keyButtonTouchUp(_:)), for: [.touchUpOutside, .touchCancel])
        button.addTarget(self, action: #selector(keyButtonTapped(_:)), for: .touchUpInside)

        ScrcpyIPadLayoutBridge.installPointerHover(on: button)
        return button
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        effectContainer.frame = bounds
        effectView?.frame = effectContainer.bounds

        let pad: CGFloat = 14
        let innerW = bounds.width - pad * 2

        headerLabel.frame = CGRect(x: pad, y: 12, width: innerW, height: 18)
        modeSegmentedControl.frame = CGRect(x: pad, y: 36, width: innerW, height: 32)
        modeHintLabel.frame = CGRect(x: pad, y: 73, width: innerW, height: 15)

        let gridTop: CGFloat = 94
        let gridHeight = max(80, bounds.height - gridTop - pad)
        gridContainer.frame = CGRect(x: pad, y: gridTop, width: innerW, height: gridHeight)

        let cols = max(2, currentColumns)
        let rows = Int(ceil(Double(keyButtons.count) / Double(cols)))
        let gap: CGFloat = 8
        let cellW = floor((innerW - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = floor((gridHeight - CGFloat(rows - 1) * gap) / CGFloat(rows))

        for (index, button) in keyButtons.enumerated() {
            let row = index / cols
            let col = index % cols
            let x = CGFloat(col) * (cellW + gap)
            let y = CGFloat(row) * (cellH + gap)
            button.frame = CGRect(x: x, y: y, width: cellW, height: cellH)
        }
    }

    private func updateModeAppearance() {
        modeSegmentedControl.selectedSegmentTintColor = pressMode.accentColor
        switch pressMode {
        case .shortPress:
            modeHintLabel.text = NSLocalizedString("Tap a key to send a short press", comment: "Hardware key short press hint")
            modeHintLabel.textColor = UIColor(white: 0.78, alpha: 1.0)
        case .longPress:
            modeHintLabel.text = NSLocalizedString("Tap a key to hold (~0.75s, e.g. Power menu)", comment: "Hardware key long press hint")
            modeHintLabel.textColor = UIColor.systemOrange
        }

        let borderColor = (pressMode == .longPress)
            ? UIColor.systemOrange.withAlphaComponent(0.35).cgColor
            : UIColor(white: 1.0, alpha: 0.14).cgColor
        for button in keyButtons {
            button.layer.borderColor = borderColor
        }
    }

    @objc private func handleModeChanged() {
        pressMode = (modeSegmentedControl.selectedSegmentIndex == 1) ? .longPress : .shortPress
        let selection = UISelectionFeedbackGenerator()
        selection.selectionChanged()
        updateModeAppearance()
    }

    @objc private func keyButtonTouchDown(_ sender: UIButton) {
        UIView.animate(withDuration: 0.08) {
            sender.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
            sender.backgroundColor = self.pressMode.accentColor.withAlphaComponent(0.35)
        }
    }

    @objc private func keyButtonTouchUp(_ sender: UIButton) {
        UIView.animate(withDuration: 0.12) {
            sender.transform = .identity
            sender.backgroundColor = UIColor(white: 1.0, alpha: 0.11)
        }
    }

    @objc private func keyButtonTapped(_ sender: UIButton) {
        keyButtonTouchUp(sender)
        guard let key = AndroidHardwareKey(rawValue: Int32(sender.tag)) else { return }

        let currentMode = pressMode
        let accepted = HardwareKeyInjector.shared.inject(key: key, mode: currentMode)

        if accepted {
            let impact = UIImpactFeedbackGenerator(style: currentMode == .longPress ? .medium : .light)
            impact.impactOccurred()

            if currentMode == .longPress {
                // Visual pulse while the 750ms hold is active
                UIView.animate(withDuration: 0.14, animations: {
                    sender.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.42)
                }) { _ in
                    UIView.animate(withDuration: 0.35, delay: 0.45, options: .curveEaseOut) {
                        sender.backgroundColor = UIColor(white: 1.0, alpha: 0.11)
                    }
                }
            }

            RemoteScreenshotController.showToast(
                message: key.feedbackMessage(for: currentMode),
                systemImage: currentMode == .longPress ? "hand.tap.fill" : key.fallbackSymbolName,
                tint: currentMode == .longPress ? .systemOrange : key.tintColor,
                in: window
            )
        } else {
            let warning = UINotificationFeedbackGenerator()
            warning.notificationOccurred(.warning)
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Device control channel is not ready", comment: "Hardware key channel unavailable toast"),
                systemImage: "exclamationmark.triangle.fill",
                tint: .systemOrange,
                in: window
            )
        }
    }
}
