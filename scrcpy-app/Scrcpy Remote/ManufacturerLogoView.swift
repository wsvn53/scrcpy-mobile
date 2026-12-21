//
//  ManufacturerLogoView.swift
//  Scrcpy Remote
//
//  Offline vector manufacturer logos backed by template SVG assets in Assets.xcassets
//  (sourced from Simple Icons / official vector specifications) with graceful SF Symbol
//  fallbacks for Apple and generic Android / VNC desktop devices.
//

import SwiftUI
import UIKit

// MARK: - Manufacturer Logo Catalog

enum ManufacturerLogo: String, CaseIterable, Equatable, Hashable {
    case onePlus = "OnePlus"
    case oppo = "OPPO"
    case xiaomi = "Xiaomi"
    case redmi = "Redmi"
    case poco = "POCO"
    case huawei = "Huawei"
    case honor = "Honor"
    case vivo = "vivo"
    case iqoo = "iQOO"
    case realme = "realme"
    case samsung = "Samsung"
    case google = "Google"
    case apple = "Apple"
    case sony = "Sony"
    case motorola = "Motorola"
    case meizu = "Meizu"
    case nubia = "Nubia"
    case nothing = "Nothing"
    case asus = "ASUS"
    case lenovo = "Lenovo"
    case zte = "ZTE"
    case nokia = "Nokia"
    case lg = "LG"
    case htc = "HTC"
    case microsoft = "Microsoft"
    case linux = "Linux"
    case raspberryPi = "Raspberry Pi"
    case genericAndroid = "Android"
    case genericDesktop = "VNC"

    /// Resolves a raw or canonical manufacturer string plus device type into a `ManufacturerLogo`.
    static func resolve(manufacturer: String?, deviceType: SessionDeviceType) -> ManufacturerLogo {
        if let raw = manufacturer, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = DeviceIdentityResolver.normalizeManufacturer(
                manufacturer: raw,
                brand: nil,
                model: raw,
                deviceName: nil
            ) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)

            if let matched = matchCanonical(normalized) {
                return matched
            }
        }
        return deviceType == .vnc ? .genericDesktop : .genericAndroid
    }

    private static func matchCanonical(_ canonical: String) -> ManufacturerLogo? {
        switch canonical.lowercased() {
        case "oneplus", "one plus": return .onePlus
        case "oppo", "oplus": return .oppo
        case "xiaomi": return .xiaomi
        case "redmi": return .redmi
        case "poco": return .poco
        case "huawei": return .huawei
        case "honor": return .honor
        case "vivo": return .vivo
        case "iqoo": return .iqoo
        case "realme": return .realme
        case "samsung": return .samsung
        case "google": return .google
        case "apple": return .apple
        case "sony": return .sony
        case "motorola", "moto": return .motorola
        case "meizu": return .meizu
        case "nubia", "redmagic": return .nubia
        case "nothing": return .nothing
        case "asus": return .asus
        case "lenovo": return .lenovo
        case "zte": return .zte
        case "nokia", "hmd": return .nokia
        case "lg", "lge": return .lg
        case "htc": return .htc
        case "microsoft": return .microsoft
        case "linux": return .linux
        case "raspberry pi", "raspberrypi": return .raspberryPi
        default: return nil
        }
    }

    /// Name of the single-scale vector SVG image set in `Assets.xcassets`, or `nil` when using an SF Symbol.
    var assetName: String? {
        switch self {
        case .onePlus: return "brand_logo_oneplus"
        case .oppo: return "brand_logo_oppo"
        case .xiaomi: return "brand_logo_xiaomi"
        case .redmi: return "brand_logo_redmi"
        case .poco: return "brand_logo_poco"
        case .huawei: return "brand_logo_huawei"
        case .honor: return "brand_logo_honor"
        case .vivo: return "brand_logo_vivo"
        case .iqoo: return "brand_logo_iqoo"
        case .realme: return "brand_logo_realme"
        case .samsung: return "brand_logo_samsung"
        case .google: return "brand_logo_google"
        case .sony: return "brand_logo_sony"
        case .motorola: return "brand_logo_motorola"
        case .meizu: return "brand_logo_meizu"
        case .nubia: return "brand_logo_nubia"
        case .nothing: return "brand_logo_nothing"
        case .asus: return "brand_logo_asus"
        case .lenovo: return "brand_logo_lenovo"
        case .zte: return "brand_logo_zte"
        case .nokia: return "brand_logo_nokia"
        case .lg: return "brand_logo_lg"
        case .htc: return "brand_logo_htc"
        case .microsoft: return "brand_logo_microsoft"
        case .linux: return "brand_logo_linux"
        case .raspberryPi: return "brand_logo_raspberrypi"
        case .apple, .genericAndroid, .genericDesktop:
            return nil
        }
    }

    /// SF Symbol used for Apple or generic fallback devices (also serves as graceful fallback if an asset is ever missing).
    var fallbackSymbolName: String {
        switch self {
        case .apple:
            return "apple.logo"
        case .genericDesktop:
            return "desktopcomputer"
        default:
            return "smartphone"
        }
    }

    /// Whether this logo is a wide horizontal wordmark (gets tighter horizontal inset inside square badges).
    var isWordmark: Bool {
        switch self {
        case .oppo, .redmi, .poco, .honor, .vivo, .iqoo, .realme,
             .samsung, .sony, .nubia, .nothing, .asus, .lenovo,
             .zte, .nokia, .htc:
            return true
        case .onePlus, .xiaomi, .huawei, .google, .apple, .motorola,
             .meizu, .lg, .microsoft, .linux, .raspberryPi,
             .genericAndroid, .genericDesktop:
            return false
        }
    }

    /// Whether this logo represents an identified brand rather than a generic fallback.
    var isBrandSpecific: Bool {
        switch self {
        case .genericAndroid, .genericDesktop:
            return false
        default:
            return true
        }
    }

    /// Primary solid background hex for the rounded brand badge.
    var badgeBackgroundHex: UInt32 {
        switch self {
        case .onePlus: return 0xEB0028
        case .oppo: return 0x1A9E5C
        case .xiaomi: return 0xFF6900
        case .redmi: return 0xE60042
        case .poco: return 0xF5C400
        case .huawei: return 0xCF0A2C
        case .honor: return 0x2563EB
        case .vivo: return 0x415FFF
        case .iqoo: return 0x18181B
        case .realme: return 0xFFC915
        case .samsung: return 0x1428A0
        case .google: return 0x4285F4
        case .apple: return 0x27272A
        case .sony: return 0x1E293B
        case .motorola: return 0x0284C7
        case .meizu: return 0x008CFF
        case .nubia: return 0xDC2626
        case .nothing: return 0x18181B
        case .asus: return 0x0284C7
        case .lenovo: return 0xE2231A
        case .zte: return 0x0072CE
        case .nokia: return 0x124191
        case .lg: return 0xA50034
        case .htc: return 0x69B40F
        case .microsoft: return 0x0078D4
        case .linux: return 0xEA580C
        case .raspberryPi: return 0xC51A4A
        case .genericAndroid: return 0x10B981
        case .genericDesktop: return 0x2563EB
        }
    }

    /// High-contrast foreground hex for rendering the logo glyph inside `badgeBackgroundHex`.
    var badgeForegroundHex: UInt32 {
        switch self {
        case .poco, .realme:
            return 0x141416
        case .iqoo:
            return 0xFFC800
        default:
            return 0xFFFFFF
        }
    }

    var badgeBackgroundColor: Color {
        Color(logoHex: badgeBackgroundHex)
    }

    var badgeForegroundColor: Color {
        Color(logoHex: badgeForegroundHex)
    }
}

private extension Color {
    init(logoHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Bare Vector Logo Glyph

/// Renders the pure vector manufacturer glyph (no badge container), tinted to `foregroundColor`.
struct ManufacturerLogoGlyphView: View {
    let logo: ManufacturerLogo
    var foregroundColor: Color = .primary

    var body: some View {
        if let assetName = logo.assetName, UIImage(named: assetName) != nil {
            Image(assetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundColor(foregroundColor)
        } else {
            Image(systemName: logo.fallbackSymbolName)
                .resizable()
                .scaledToFit()
                .font(.system(size: 24, weight: .semibold))
                .foregroundColor(foregroundColor)
        }
    }
}

// MARK: - Rounded Brand Badge

/// Renders a crisp, high-contrast rounded brand badge with the manufacturer's official
/// offline vector logo centered at optically balanced proportions (16pt - 80pt+).
struct ManufacturerLogoBadgeView: View {
    let logo: ManufacturerLogo
    var size: CGFloat = 48
    var cornerRadius: CGFloat? = nil
    var showsShadow: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    init(logo: ManufacturerLogo, size: CGFloat = 48, cornerRadius: CGFloat? = nil, showsShadow: Bool = false) {
        self.logo = logo
        self.size = size
        self.cornerRadius = cornerRadius
        self.showsShadow = showsShadow
    }

    init(brandProfile: DeviceBrandProfile, size: CGFloat = 48, cornerRadius: CGFloat? = nil, showsShadow: Bool = false) {
        self.logo = brandProfile.logo
        self.size = size
        self.cornerRadius = cornerRadius
        self.showsShadow = showsShadow
    }

    private var resolvedCornerRadius: CGFloat {
        cornerRadius ?? (size * 0.28)
    }

    private var glyphPadding: CGFloat {
        if logo.isWordmark {
            return size * 0.115
        }
        switch logo {
        case .onePlus:
            return size * 0.19
        case .xiaomi:
            return size * 0.20
        case .huawei, .google, .motorola, .meizu, .microsoft:
            return size * 0.18
        case .apple, .genericAndroid, .genericDesktop:
            return size * 0.23
        default:
            return size * 0.19
        }
    }

    private var badgeTopColor: Color {
        logo.badgeBackgroundColor
    }

    private var badgeBottomColor: Color {
        // Subtle vertical depth gradient while keeping brand hue crisp and 100% opaque
        logo.badgeBackgroundColor
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: resolvedCornerRadius, style: .continuous)

        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [badgeTopColor, badgeBottomColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    shape
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.16),
                                    Color.clear,
                                    Color.black.opacity(0.12)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
                .overlay(
                    shape
                        .strokeBorder(
                            Color.white.opacity(colorScheme == .dark ? 0.22 : 0.28),
                            lineWidth: size >= 64 ? 1.0 : 0.75
                        )
                )

            ManufacturerLogoGlyphView(
                logo: logo,
                foregroundColor: logo.badgeForegroundColor
            )
            .padding(glyphPadding)
        }
        .frame(width: size, height: size)
        .shadow(
            color: showsShadow
                ? logo.badgeBackgroundColor.opacity(colorScheme == .dark ? 0.42 : 0.28)
                : .clear,
            radius: showsShadow ? 14 : 0,
            x: 0,
            y: showsShadow ? 6 : 0
        )
        .accessibilityHidden(true)
    }
}
