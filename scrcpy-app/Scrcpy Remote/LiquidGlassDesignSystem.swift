//
//  LiquidGlassDesignSystem.swift
//  Scrcpy Remote
//
//  Unified Apple iOS 26 / iOS 27 Liquid Glass design tokens, adaptive glass
//  surfaces, concentric card styles, and graceful fallbacks for earlier iOS versions.
//

import SwiftUI
import UIKit

// MARK: - Design Tokens

enum ScrcpyDesign {
    static let cardCornerRadius: CGFloat = 22
    static let badgeCornerRadius: CGFloat = 14
    static let innerCornerRadius: CGFloat = 14
    static let controlCornerRadius: CGFloat = 12
    static let gridSpacing: CGFloat = 14
    static let pageHorizontalPadding: CGFloat = 16
}

// MARK: - Haptic Feedback Helper

enum ScrcpyHaptics {
    static func lightImpact() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
    }

    static func mediumImpact() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
    }

    static func selectionChanged() {
        let generator = UISelectionFeedbackGenerator()
        generator.selectionChanged()
    }
}

// MARK: - Adaptive Glass Container

/// Wraps grouped interactive glass controls inside `GlassEffectContainer` on iOS 26+,
/// falling back transparently on earlier OS versions.
struct AdaptiveGlassContainer<Content: View>: View {
    let spacing: CGFloat?
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Adaptive Surface Modifiers

private struct AdaptiveGlassCapsuleModifier: ViewModifier {
    let tint: Color?
    let interactive: Bool
    @Environment(\.colorScheme) private var colorScheme

    @available(iOS 26.0, *)
    private func makeGlass() -> Glass {
        var glass: Glass = .regular
        if let tint = tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(makeGlass(), in: Capsule())
        } else {
            content
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Capsule()
                                .fill((tint ?? .clear).opacity(colorScheme == .dark ? 0.22 : 0.14))
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            colorScheme == .dark
                                ? Color.white.opacity(0.16)
                                : Color.black.opacity(0.08),
                            lineWidth: 0.6
                        )
                )
        }
    }
}

private struct AdaptiveGlassRoundedModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool
    @Environment(\.colorScheme) private var colorScheme

    @available(iOS 26.0, *)
    private func makeGlass() -> Glass {
        var glass: Glass = .regular
        if let tint = tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content.glassEffect(makeGlass(), in: shape)
        } else {
            content
                .background(
                    shape
                        .fill(.regularMaterial)
                        .overlay(
                            shape
                                .fill((tint ?? .clear).opacity(colorScheme == .dark ? 0.20 : 0.10))
                        )
                )
                .overlay(
                    shape
                        .strokeBorder(
                            colorScheme == .dark
                                ? Color.white.opacity(0.15)
                                : Color.black.opacity(0.07),
                            lineWidth: 0.6
                        )
                )
        }
    }
}

/// Content-layer elevated card surface following Apple HIG:
/// Keeps primary content highly legible in both Light and Dark mode, with continuous
/// rounded corners, subtle top highlight hairline, and soft ambient elevation.
private struct ElevatedCardSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let accentColor: Color?
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(
                ZStack {
                    shape
                        .fill(Color(UIColor.secondarySystemGroupedBackground))
                    if let accent = accentColor {
                        shape
                            .fill(
                                LinearGradient(
                                    colors: [
                                        accent.opacity(colorScheme == .dark ? 0.14 : 0.06),
                                        accent.opacity(0.0)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    }
                }
            )
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.16), Color.white.opacity(0.05)]
                                : [Color.black.opacity(0.07), Color.black.opacity(0.03)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
            .shadow(
                color: colorScheme == .dark
                    ? Color.black.opacity(0.32)
                    : Color.black.opacity(0.06),
                radius: colorScheme == .dark ? 12 : 10,
                x: 0,
                y: 4
            )
    }
}

private struct AdaptiveProminentCapsuleButtonModifier: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glassProminent)
                .tint(tint)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(tint)
        }
    }
}

private struct AdaptiveGlassCapsuleButtonModifier: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let tint = tint {
                content
                    .buttonStyle(.glass)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.glass)
            }
        } else {
            if let tint = tint {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
            }
        }
    }
}

extension View {
    func adaptiveGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(AdaptiveGlassCapsuleModifier(tint: tint, interactive: interactive))
    }

    func adaptiveGlassRounded(
        cornerRadius: CGFloat = ScrcpyDesign.cardCornerRadius,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(AdaptiveGlassRoundedModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }

    func elevatedCardSurface(
        cornerRadius: CGFloat = ScrcpyDesign.cardCornerRadius,
        accentColor: Color? = nil
    ) -> some View {
        modifier(ElevatedCardSurfaceModifier(cornerRadius: cornerRadius, accentColor: accentColor))
    }

    func adaptiveProminentCapsuleButton(tint: Color = .accentColor) -> some View {
        modifier(AdaptiveProminentCapsuleButtonModifier(tint: tint))
    }

    func adaptiveGlassCapsuleButton(tint: Color? = nil) -> some View {
        modifier(AdaptiveGlassCapsuleButtonModifier(tint: tint))
    }
}

// MARK: - Subtle Press Scale Button Style

struct CardPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .opacity(configuration.isPressed ? 0.96 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

// MARK: - Settings Icon Badge (Modern Apple Settings Style)

struct SettingsIconBadge: View {
    let systemName: String
    let color: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [color.opacity(0.86), color],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 28, height: 28)
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
        }
    }
}

// MARK: - Metadata Pill Tag

struct MetadataCapsuleTag: View {
    let text: String
    let systemImage: String?
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: String, systemImage: String? = nil, tint: Color = .secondary) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage = systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(tint.opacity(colorScheme == .dark ? 0.20 : 0.11))
        )
    }
}
