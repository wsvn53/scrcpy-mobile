//
//  MultiWindowSceneCoordinator.swift
//  Scrcpy Remote
//
//  Coordinates iPadOS multi-window scenes safely around the single-instance C/SDL3
//  scrcpy runtime:
//  - Binds each scrcpy session's SDL UIWindow to the exact UIWindowScene that initiated it.
//  - Allows Split View / Slide Over / Stage Manager / multiple browsing windows concurrently.
//  - Prevents concurrent C/SDL static-state collision when a second window starts streaming
//    by prompting the user to safely switch the active streaming session to the requesting window.
//

import Foundation
import UIKit

public enum MultiWindowLaunchDecision: Equatable {
    case allowDirectly
    case confirmSwitchFromAnotherScene(activeSessionTitle: String)
}

/// Pure, injectable state machine for unit testing iPadOS multi-window streaming coordination.
public final class MultiWindowSessionGuard {
    public private(set) var activeStreamingSceneID: String?
    public private(set) var activeSessionTitle: String?

    public init() {}

    public func evaluateLaunch(fromSceneID sceneID: String) -> MultiWindowLaunchDecision {
        guard let activeID = activeStreamingSceneID,
              !activeID.isEmpty,
              activeID != sceneID else {
            return .allowDirectly
        }
        return .confirmSwitchFromAnotherScene(
            activeSessionTitle: activeSessionTitle ?? NSLocalizedString("Active Session", comment: "Fallback active session title")
        )
    }

    public func markStreamingStarted(inSceneID sceneID: String, sessionTitle: String) {
        activeStreamingSceneID = sceneID
        activeSessionTitle = sessionTitle
    }

    public func markStreamingStopped(forSceneID sceneID: String? = nil) {
        if let id = sceneID, activeStreamingSceneID != id {
            return
        }
        activeStreamingSceneID = nil
        activeSessionTitle = nil
    }
}

private final class WeakWindowSceneBox {
    weak var scene: UIWindowScene?
    init(_ scene: UIWindowScene) { self.scene = scene }
}

@MainActor
public final class MultiWindowSceneCoordinator: ObservableObject {
    public static let shared = MultiWindowSceneCoordinator()

    public let sessionGuard = MultiWindowSessionGuard()

    @Published public private(set) var activeStreamingSceneID: String?
    @Published public private(set) var activeSessionTitle: String?

    private var sceneRegistry: [String: WeakWindowSceneBox] = [:]

    private init() {}

    public func register(scene: UIWindowScene) -> String {
        let id = scene.session.persistentIdentifier
        sceneRegistry[id] = WeakWindowSceneBox(scene)
        pruneDisconnectedScenes()
        return id
    }

    public func windowScene(for id: String?) -> UIWindowScene? {
        guard let id = id else { return resolveFallbackActiveScene() }
        pruneDisconnectedScenes()
        if let scene = sceneRegistry[id]?.scene,
           scene.activationState != .unattached {
            return scene
        }
        return resolveFallbackActiveScene()
    }

    public func windowBounds(for sceneID: String?) -> (sizePoints: CGSize, scale: CGFloat) {
        if let scene = windowScene(for: sceneID) {
            let bounds = scene.coordinateSpace.bounds
            let scale = scene.screen.scale
            if bounds.width > 1 && bounds.height > 1 {
                return (bounds.size, scale)
            }
        }
        if let fallbackWindow = WindowUtil.getFrontmostWindow() {
            return (fallbackWindow.bounds.size, fallbackWindow.screen.scale)
        }
        return (CGSize(width: 834, height: 1194), 2.0)
    }

    public func evaluateLaunch(fromSceneID sceneID: String) -> MultiWindowLaunchDecision {
        sessionGuard.evaluateLaunch(fromSceneID: sceneID)
    }

    public func preparePreferredScene(for sceneID: String?) {
        let target = windowScene(for: sceneID)
        ScrcpySetPreferredWindowScene(target)
    }

    public func markStreamingStarted(inSceneID sceneID: String, sessionTitle: String) {
        sessionGuard.markStreamingStarted(inSceneID: sceneID, sessionTitle: sessionTitle)
        activeStreamingSceneID = sessionGuard.activeStreamingSceneID
        activeSessionTitle = sessionGuard.activeSessionTitle
        preparePreferredScene(for: sceneID)
    }

    public func markStreamingStopped() {
        sessionGuard.markStreamingStopped()
        activeStreamingSceneID = nil
        activeSessionTitle = nil
    }

    private func pruneDisconnectedScenes() {
        sceneRegistry = sceneRegistry.filter { _, box in
            guard let scene = box.scene else { return false }
            return scene.activationState != .unattached
        }
    }

    private func resolveFallbackActiveScene() -> UIWindowScene? {
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene, ws.activationState == .foregroundActive {
                return ws
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene, ws.activationState == .foregroundInactive {
                return ws
            }
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}
