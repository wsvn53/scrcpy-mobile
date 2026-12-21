//
//  NativeVirtualAppDisplayView.swift
//  Scrcpy Remote
//
//  Native UIKit video display surface backed by `AVSampleBufferDisplayLayer`:
//  - Completely independent of SDL3; each iPadOS window instantiates its own view
//    and hardware decoder layer.
//  - 100% bound to its enclosing `UIWindowScene` bounds with `.resizeAspect` fit.
//  - Full multi-touch tracking (`UITouch` -> unique `pointerId` -> `INJECT_TOUCH_EVENT`).
//  - iPadOS trackpad/scroll-wheel two-finger scroll -> `INJECT_SCROLL_EVENT`.
//  - Hardware keyboard mapping (`UIKeyboardHIDUsage` -> Android keycode / text).
//  - Automatic viewport resize reporting and decode-error recovery.
//

import AVFoundation
import CoreMedia
import SwiftUI
import UIKit

public final class NativeVirtualAppDisplayUIView: UIView {
    public weak var session: NativeVirtualAppSession?

    public let displayLayer: AVSampleBufferDisplayLayer = {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        return layer
    }()

    private var touchPointerMap: [ObjectIdentifier: UInt64] = [:]
    private var lastTouchMoveTimestamps: [UInt64: CFTimeInterval] = [:]
    private let minTouchMoveInterval: CFTimeInterval = 1.0 / 60.0 // Cap 120/240Hz ProMotion flood to crisp 60Hz
    private var nextPointerId: UInt64 = 1
    private var lastReportedBoundsSize: CGSize = .zero
    private var isForegroundObserverInstalled = false
    private let layerLock = NSLock()
    private var stallStartTime: CFAbsoluteTime = 0
    private var lastRecoveryTime: CFAbsoluteTime = 0

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func commonInit() {
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        layer.addSublayer(displayLayer)

        // Trackpad / mouse scroll wheel support for iPadOS
        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleTrackpadScroll(_:)))
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.maximumNumberOfTouches = 0 // Scroll wheel / indirect trackpad scroll only
        scrollPan.cancelsTouchesInView = false
        addGestureRecognizer(scrollPan)

        if !isForegroundObserverInstalled {
            isForegroundObserverInstalled = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDidBecomeActive),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
        }
    }

    public override var canBecomeFirstResponder: Bool {
        true
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()

        let currentSize = bounds.size
        if currentSize.width > 100, currentSize.height > 100,
           (abs(currentSize.width - lastReportedBoundsSize.width) >= 1 ||
            abs(currentSize.height - lastReportedBoundsSize.height) >= 1) {
            lastReportedBoundsSize = currentSize
            let scale = window?.screen.scale ?? UIScreen.main.scale
            session?.handleViewportSizeChanged(currentSize, scale: scale)
        }
    }

    /// Thread-safe background enqueue for uncompressed `CVPixelBuffer` sample buffers.
    /// Mirrors `ScrcpyRuntime.m`'s proven tier-1/tier-2 policy:
    /// - Never flushes on transient backpressure (drops display frame while `VTDecompressionSession`
    ///   keeps all H.264/H.265 reference frames intact).
    /// - Only triggers `flush + resetVideo` if the queue remains stalled continuously for >= 2.0s
    ///   or enters `.failed` state.
    nonisolated public func enqueueDecodedFrame(_ sampleBuffer: CMSampleBuffer, flushFirst: Bool) {
        layerLock.lock()
        var needsVideoReset = false
        let now = CFAbsoluteTimeGetCurrent()

        let layer = displayLayer
        if #available(iOS 17.0, *) {
            let renderer = layer.sampleBufferRenderer
            if flushFirst || renderer.status == .failed {
                if renderer.status == .failed && (now - lastRecoveryTime) > 1.5 {
                    lastRecoveryTime = now
                    needsVideoReset = true
                }
                renderer.flush()
                stallStartTime = 0
            }
            if !renderer.isReadyForMoreMediaData {
                if stallStartTime == 0 {
                    stallStartTime = now
                } else if (now - stallStartTime) >= 2.0 && (now - lastRecoveryTime) > 1.5 {
                    renderer.flush()
                    stallStartTime = 0
                    lastRecoveryTime = now
                    needsVideoReset = true
                }
                layerLock.unlock()
                if needsVideoReset {
                    session?.resetVideo()
                }
                return
            }
            stallStartTime = 0
            renderer.enqueue(sampleBuffer)
            if renderer.status == .failed {
                renderer.flush()
            }
        } else {
            if flushFirst || layer.status == .failed {
                if layer.status == .failed && (now - lastRecoveryTime) > 1.5 {
                    lastRecoveryTime = now
                    needsVideoReset = true
                }
                layer.flush()
                stallStartTime = 0
            }
            if !layer.isReadyForMoreMediaData {
                if stallStartTime == 0 {
                    stallStartTime = now
                } else if (now - stallStartTime) >= 2.0 && (now - lastRecoveryTime) > 1.5 {
                    layer.flush()
                    stallStartTime = 0
                    lastRecoveryTime = now
                    needsVideoReset = true
                }
                layerLock.unlock()
                if needsVideoReset {
                    session?.resetVideo()
                }
                return
            }
            stallStartTime = 0
            layer.enqueue(sampleBuffer)
            if layer.status == .failed {
                layer.flush()
            }
        }
        layerLock.unlock()

        if needsVideoReset {
            session?.resetVideo()
        }
    }

    public func flushLayer() {
        layerLock.lock()
        defer { layerLock.unlock() }
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush()
        } else {
            displayLayer.flush()
        }
    }

    @objc private func handleDidBecomeActive() {
        if displayLayer.status == .failed {
            displayLayer.flush()
            session?.resetVideo()
        }
    }

    // MARK: - Coordinate Mapping

    private func mappedRemotePoint(for locationInView: CGPoint) -> CGPoint? {
        guard let session else { return nil }
        let remoteSize = session.currentRemoteVideoSize()
        guard remoteSize.width > 0, remoteSize.height > 0 else {
            return nil
        }
        return IPadWindowViewportCalculator.mapWindowPointToRemoteFrame(
            point: locationInView,
            windowBounds: bounds,
            remoteFrameSize: remoteSize
        )
    }

    // MARK: - Multi-Touch Handling

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for touch in touches {
            let key = ObjectIdentifier(touch)
            let pid: UInt64
            if let existing = touchPointerMap[key] {
                pid = existing
            } else {
                pid = nextPointerId
                nextPointerId += 1
                if nextPointerId > 1_000_000 { nextPointerId = 1 }
                touchPointerMap[key] = pid
            }
            guard let remotePt = mappedRemotePoint(for: touch.location(in: self)) else { continue }
            session?.sendTouch(action: .down, pointerId: pid, remotePoint: remotePt, pressure: 1.0)
        }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        let now = CACurrentMediaTime()
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = touchPointerMap[key] else { continue }
            if let last = lastTouchMoveTimestamps[pid], (now - last) < minTouchMoveInterval {
                continue
            }
            guard let remotePt = mappedRemotePoint(for: touch.location(in: self)) else { continue }
            lastTouchMoveTimestamps[pid] = now
            session?.sendTouch(action: .move, pointerId: pid, remotePoint: remotePt, pressure: 1.0)
        }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = touchPointerMap.removeValue(forKey: key) else { continue }
            lastTouchMoveTimestamps.removeValue(forKey: pid)
            guard let remotePt = mappedRemotePoint(for: touch.location(in: self)) else { continue }
            session?.sendTouch(action: .up, pointerId: pid, remotePoint: remotePt, pressure: 0.0)
        }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = touchPointerMap.removeValue(forKey: key) else { continue }
            lastTouchMoveTimestamps.removeValue(forKey: pid)
            guard let remotePt = mappedRemotePoint(for: touch.location(in: self)) else { continue }
            session?.sendTouch(action: .up, pointerId: pid, remotePoint: remotePt, pressure: 0.0)
        }
    }

    // MARK: - iPadOS Trackpad / Scroll Wheel

    @objc private func handleTrackpadScroll(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .changed else { return }
        let translation = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        guard let remotePt = mappedRemotePoint(for: gesture.location(in: self)) else { return }

        // Scale points to Android scroll ticks within [-16, 16]
        let hScroll = max(-16.0, min(16.0, Float(translation.x / 24.0)))
        let vScroll = max(-16.0, min(16.0, Float(translation.y / 24.0)))
        guard abs(hScroll) > 0.01 || abs(vScroll) > 0.01 else { return }
        session?.sendScroll(remotePoint: remotePt, hScroll: hScroll, vScroll: vScroll)
    }

    // MARK: - Hardware Keyboard Support (iPad Magic Keyboard / Bluetooth Keyboard)

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }

            // Cmd+V pastes iPad clipboard into the Android virtual app
            if key.modifierFlags.contains(.command) && key.keyCode == .keyboardV {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    session?.pasteText(text)
                }
                handled = true
                continue
            }

            if let androidCode = Self.androidKeycode(for: key.keyCode) {
                session?.sendKeycode(androidCode, action: .down)
                handled = true
            } else if !key.characters.isEmpty,
                      !key.modifierFlags.contains(.command),
                      !key.modifierFlags.contains(.control) {
                session?.sendText(key.characters)
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let androidCode = Self.androidKeycode(for: key.keyCode) {
                session?.sendKeycode(androidCode, action: .up)
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    private static func androidKeycode(for usage: UIKeyboardHIDUsage) -> Int32? {
        switch usage {
        case .keyboardReturnOrEnter, .keypadEnter:
            return AndroidKeycode.enter.rawValue
        case .keyboardDeleteOrBackspace:
            return AndroidKeycode.del.rawValue
        case .keyboardDeleteForward:
            return AndroidKeycode.forwardDel.rawValue
        case .keyboardTab:
            return AndroidKeycode.tab.rawValue
        case .keyboardEscape:
            return AndroidKeycode.back.rawValue
        case .keyboardUpArrow:
            return AndroidKeycode.dpadUp.rawValue
        case .keyboardDownArrow:
            return AndroidKeycode.dpadDown.rawValue
        case .keyboardLeftArrow:
            return AndroidKeycode.dpadLeft.rawValue
        case .keyboardRightArrow:
            return AndroidKeycode.dpadRight.rawValue
        default:
            return nil
        }
    }
}

// MARK: - SwiftUI Representable Bridge

struct NativeVirtualAppDisplayRepresentable: UIViewRepresentable {
    @ObservedObject var session: NativeVirtualAppSession
    var onResolveWindow: ((UIWindow?) -> Void)?

    func makeUIView(context: Context) -> NativeVirtualAppDisplayUIView {
        let view = NativeVirtualAppDisplayUIView()
        view.session = session
        session.onVideoSampleBuffer = { [weak view] sampleBuffer, flushFirst in
            view?.enqueueDecodedFrame(sampleBuffer, flushFirst: flushFirst)
        }
        session.onRequestLayerFlush = { [weak view] in
            view?.flushLayer()
        }
        return view
    }

    func updateUIView(_ uiView: NativeVirtualAppDisplayUIView, context: Context) {
        uiView.session = session
        if let win = uiView.window {
            onResolveWindow?(win)
        }
    }

    static func dismantleUIView(_ uiView: NativeVirtualAppDisplayUIView, coordinator: ()) {
        uiView.flushLayer()
    }
}
