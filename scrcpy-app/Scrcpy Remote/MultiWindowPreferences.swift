//
//  MultiWindowPreferences.swift
//  Scrcpy Remote
//
//  Persistent user preferences for:
//  1. Android App Launcher layout, grid density, sort order, cloned/multi-user visibility,
//     system apps default, and package subtitle display (configured in Settings).
//  2. Multi-Window Floating Control Overlay: expand direction (horizontal / vertical) and
//     customizable Level-1 controls (remaining items automatically flow into Level-2 drawer).
//

import Foundation
import SwiftUI

// MARK: - 1. App Launcher Customization Enums

public enum AppLauncherLayoutStyle: String, Codable, CaseIterable, Identifiable {
    case grid = "grid"
    case list = "list"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .grid:
            return NSLocalizedString("Grid View", comment: "App launcher layout option")
        case .list:
            return NSLocalizedString("List View", comment: "App launcher layout option")
        }
    }
}

public enum AppLauncherGridDensity: String, Codable, CaseIterable, Identifiable {
    case compact = "compact"
    case standard = "standard"
    case large = "large"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .compact:
            return NSLocalizedString("Compact (More Columns)", comment: "App launcher grid density")
        case .standard:
            return NSLocalizedString("Standard (Recommended)", comment: "App launcher grid density")
        case .large:
            return NSLocalizedString("Large Icons", comment: "App launcher grid density")
        }
    }

    public func idealTileWidth(isPad: Bool) -> CGFloat {
        switch self {
        case .compact:
            return isPad ? 92 : 76
        case .standard:
            return isPad ? 114 : 94
        case .large:
            return isPad ? 144 : 118
        }
    }

    public func iconSize(isPad: Bool) -> CGFloat {
        switch self {
        case .compact:
            return isPad ? 48 : 42
        case .standard:
            return isPad ? 58 : 52
        case .large:
            return isPad ? 72 : 62
        }
    }
}

public enum AppLauncherSortOrder: String, Codable, CaseIterable, Identifiable {
    case recentFirst = "recent_first"
    case nameAscending = "name_asc"
    case packageNameAscending = "package_asc"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .recentFirst:
            return NSLocalizedString("Recently Used First", comment: "App launcher sort order")
        case .nameAscending:
            return NSLocalizedString("App Name (A-Z)", comment: "App launcher sort order")
        case .packageNameAscending:
            return NSLocalizedString("Package Name (A-Z)", comment: "App launcher sort order")
        }
    }
}

public enum AppIconSourceMode: String, Codable, CaseIterable, Identifiable {
    case autoIconPack = "auto_icon_pack"
    case customIconPack = "custom_icon_pack"
    case originalAppIcons = "original"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .autoIconPack:
            return NSLocalizedString("Auto Detect Phone Icon Pack (Recommended)", comment: "Icon source mode")
        case .customIconPack:
            return NSLocalizedString("Specific Installed Icon Pack", comment: "Icon source mode")
        case .originalAppIcons:
            return NSLocalizedString("Original App Icons Only", comment: "Icon source mode")
        }
    }
}

// MARK: - 2. Floating Menu Customization Enums

public enum FloatingMenuExpandDirection: String, Codable, CaseIterable, Identifiable {
    case horizontal = "horizontal"
    case vertical = "vertical"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .horizontal:
            return NSLocalizedString("Horizontal", comment: "Floating menu expand direction")
        case .vertical:
            return NSLocalizedString("Vertical", comment: "Floating menu expand direction")
        }
    }

    public var symbolName: String {
        switch self {
        case .horizontal:
            return "rectangle.split.3x1"
        case .vertical:
            return "rectangle.split.1x2"
        }
    }
}

public enum VirtualDisplayResolutionCap: String, Codable, CaseIterable, Identifiable {
    case balanced1280 = "1280"
    case hd1920 = "1920"
    case qhd2432 = "2432"
    case native = "native"

    public var id: String { rawValue }

    public var maxLongEdge: Int {
        switch self {
        case .balanced1280: return 1280
        case .hd1920: return 1920
        case .qhd2432: return 2432
        case .native: return VirtualDisplayResolutionCalculator.maxAllowedLongEdge
        }
    }

    public var localizedTitle: String {
        switch self {
        case .balanced1280:
            return NSLocalizedString("1280px (Multi-Window Smooth)", comment: "VD resolution cap 1280")
        case .hd1920:
            return NSLocalizedString("1920px (Balanced HD)", comment: "VD resolution cap 1920")
        case .qhd2432:
            return NSLocalizedString("2432px (2K Sharp)", comment: "VD resolution cap 2432")
        case .native:
            return NSLocalizedString("Native (Match iPad Screen)", comment: "VD resolution cap native")
        }
    }

    /// Recommends a healthy minimum encoder bit rate for crisp text at high virtual resolutions.
    public static func recommendedMinimumBitRate(forLongEdge longEdge: Int) -> Int {
        if longEdge >= 2200 { return 12_000_000 }
        if longEdge >= 1600 { return 8_000_000 }
        return 4_000_000
    }
}

public enum FloatingControlItem: String, Codable, CaseIterable, Identifiable {
    case back = "back"
    case home = "home"
    case recents = "recents"
    case rotate = "rotate"
    case dpi = "dpi"
    case audio = "audio"
    case notifications = "notifications"
    case forceStop = "force_stop"
    case switchApp = "switch_app"
    case handBack = "hand_back"
    case textInput = "text_input"
    case pasteClipboard = "paste_clipboard"
    case screenshot = "screenshot"
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case power = "power"
    case autoFit = "auto_fit"
    case refreshVideo = "refresh_video"

    public var id: String { rawValue }

    public static let defaultPrimaryItems: [FloatingControlItem] = [
        .back,
        .home,
        .recents,
        .rotate,
        .dpi,
        .audio
    ]

    public var localizedTitle: String {
        switch self {
        case .back:
            return NSLocalizedString("Back", comment: "Floating control item")
        case .home:
            return NSLocalizedString("Home", comment: "Floating control item")
        case .recents:
            return NSLocalizedString("App Switcher", comment: "Floating control item")
        case .rotate:
            return NSLocalizedString("Rotate Display", comment: "Floating control item")
        case .dpi:
            return NSLocalizedString("Display DPI", comment: "Floating control item")
        case .audio:
            return NSLocalizedString("Window Audio", comment: "Floating control item")
        case .notifications:
            return NSLocalizedString("Notifications", comment: "Floating control item")
        case .forceStop:
            return NSLocalizedString("Force Stop App", comment: "Floating control item")
        case .switchApp:
            return NSLocalizedString("Switch App", comment: "Floating control item")
        case .handBack:
            return NSLocalizedString("Send to Phone", comment: "Floating control item")
        case .textInput:
            return NSLocalizedString("Send Text", comment: "Floating control item")
        case .pasteClipboard:
            return NSLocalizedString("Paste Clipboard", comment: "Floating control item")
        case .screenshot:
            return NSLocalizedString("Device Screenshot", comment: "Floating control item")
        case .volumeUp:
            return NSLocalizedString("Volume Up", comment: "Floating control item")
        case .volumeDown:
            return NSLocalizedString("Volume Down", comment: "Floating control item")
        case .power:
            return NSLocalizedString("Power Button", comment: "Floating control item")
        case .autoFit:
            return NSLocalizedString("Auto-Adapt to Window Size", comment: "Floating control item")
        case .refreshVideo:
            return NSLocalizedString("Refresh Video Stream", comment: "Floating control item")
        }
    }

    public var symbolName: String {
        switch self {
        case .back: return "chevron.backward"
        case .home: return "house.fill"
        case .recents: return "square.on.square"
        case .rotate: return "rotate.right"
        case .dpi: return "textformat.size"
        case .audio: return "speaker.wave.2.fill"
        case .notifications: return "bell.badge.fill"
        case .forceStop: return "xmark.octagon.fill"
        case .switchApp: return "square.grid.2x2"
        case .handBack: return "iphone.and.arrow.forward"
        case .textInput: return "keyboard"
        case .pasteClipboard: return "doc.on.clipboard"
        case .screenshot: return "camera.viewfinder"
        case .volumeUp: return "speaker.wave.3.fill"
        case .volumeDown: return "speaker.wave.1.fill"
        case .power: return "power"
        case .autoFit: return "arrow.up.left.and.arrow.down.right"
        case .refreshVideo: return "arrow.clockwise"
        }
    }

    public var supportsLongPress: Bool {
        switch self {
        case .volumeUp, .volumeDown, .power:
            return true
        default:
            return false
        }
    }
}

// MARK: - 3. Preferences Store

public final class MultiWindowPreferencesStore: ObservableObject {
    public static let shared = MultiWindowPreferencesStore()

    private enum Keys {
        static let launcherLayout = "settings.multiwindow.launcher.layout"
        static let launcherDensity = "settings.multiwindow.launcher.density"
        static let launcherSortOrder = "settings.multiwindow.launcher.sort_order"
        static let showClonedUsers = "settings.multiwindow.launcher.show_cloned_users"
        static let showSystemApps = "settings.multiwindow.launcher.show_system_apps"
        static let showPackageSubtitle = "settings.multiwindow.launcher.show_package_subtitle"
        static let iconSourceMode = "settings.multiwindow.launcher.icon_source_mode"
        static let selectedIconPackPackage = "settings.multiwindow.launcher.selected_icon_pack"
        static let customAppAliases = "settings.multiwindow.launcher.custom_app_aliases"
        static let floatingExpandDirection = "settings.multiwindow.floating.expand_direction"
        static let floatingPrimaryItems = "settings.multiwindow.floating.primary_items"
        static let floatingPosRatioX = "settings.multiwindow.floating.pos_ratio_x"
        static let floatingPosRatioY = "settings.multiwindow.floating.pos_ratio_y"
        static let defaultVirtualDPI = "settings.multiwindow.virtual_display.default_dpi"
        static let perAppVirtualDPIs = "settings.multiwindow.virtual_display.per_app_dpis"
        static let vdSystemDecorations = "settings.multiwindow.virtual_display.system_decorations"
        static let vdDesktopMode = "settings.multiwindow.virtual_display.desktop_mode"
        static let vdFlexDisplayEnabled = "settings.multiwindow.virtual_display.flex_display"
        static let vdIgnoreEncoderConstraints = "settings.multiwindow.virtual_display.ignore_encoder_constraints"
        static let vdDestroyContentOnClose = "settings.multiwindow.virtual_display.destroy_content_on_close"
        static let vdResolutionCap = "settings.multiwindow.virtual_display.resolution_cap"
        static let showLiveTelemetryInFloatingBar = "settings.multiwindow.floating.show_live_telemetry"
    }

    private let defaults: UserDefaults

    @Published public var launcherLayoutStyle: AppLauncherLayoutStyle {
        didSet { defaults.set(launcherLayoutStyle.rawValue, forKey: Keys.launcherLayout) }
    }

    @Published public var launcherGridDensity: AppLauncherGridDensity {
        didSet { defaults.set(launcherGridDensity.rawValue, forKey: Keys.launcherDensity) }
    }

    @Published public var launcherSortOrder: AppLauncherSortOrder {
        didSet { defaults.set(launcherSortOrder.rawValue, forKey: Keys.launcherSortOrder) }
    }

    @Published public var showClonedUsers: Bool {
        didSet { defaults.set(showClonedUsers, forKey: Keys.showClonedUsers) }
    }

    @Published public var showSystemAppsByDefault: Bool {
        didSet { defaults.set(showSystemAppsByDefault, forKey: Keys.showSystemApps) }
    }

    @Published public var showPackageSubtitle: Bool {
        didSet { defaults.set(showPackageSubtitle, forKey: Keys.showPackageSubtitle) }
    }

    @Published public var iconSourceMode: AppIconSourceMode {
        didSet { defaults.set(iconSourceMode.rawValue, forKey: Keys.iconSourceMode) }
    }

    @Published public var selectedIconPackPackage: String {
        didSet { defaults.set(selectedIconPackPackage, forKey: Keys.selectedIconPackPackage) }
    }

    @Published public var customAppAliases: [String: String] {
        didSet { defaults.set(customAppAliases, forKey: Keys.customAppAliases) }
    }

    @Published public var floatingExpandDirection: FloatingMenuExpandDirection {
        didSet { defaults.set(floatingExpandDirection.rawValue, forKey: Keys.floatingExpandDirection) }
    }

    @Published public var primaryFloatingControls: [FloatingControlItem] {
        didSet {
            let rawList = primaryFloatingControls.map(\.rawValue)
            defaults.set(rawList, forKey: Keys.floatingPrimaryItems)
        }
    }

    /// Global default virtual display DPI (`0` means Auto tablet/phone density).
    @Published public var defaultVirtualDisplayDPI: Int {
        didSet { defaults.set(defaultVirtualDisplayDPI, forKey: Keys.defaultVirtualDPI) }
    }

    /// Per-app remembered virtual display DPI keyed by `"<packageName>"` (user 0) or `"<packageName>#u<userId>"`.
    @Published public var perAppVirtualDisplayDPIs: [String: Int] {
        didSet { defaults.set(perAppVirtualDisplayDPIs, forKey: Keys.perAppVirtualDPIs) }
    }

    /// scrcpy v5.2 / OpenDeX compatibility flags for OEM ROMs (ColorOS / HyperOS / Android 17+).
    @Published public var vdSystemDecorations: Bool {
        didSet {
            defaults.set(vdSystemDecorations, forKey: Keys.vdSystemDecorations)
            if !vdSystemDecorations && vdDesktopMode {
                vdDesktopMode = false
            }
        }
    }

    @Published public var vdDesktopMode: Bool {
        didSet { defaults.set(vdDesktopMode, forKey: Keys.vdDesktopMode) }
    }

    @Published public var vdFlexDisplayEnabled: Bool {
        didSet { defaults.set(vdFlexDisplayEnabled, forKey: Keys.vdFlexDisplayEnabled) }
    }

    @Published public var vdIgnoreEncoderConstraints: Bool {
        didSet { defaults.set(vdIgnoreEncoderConstraints, forKey: Keys.vdIgnoreEncoderConstraints) }
    }

    @Published public var vdDestroyContentOnClose: Bool {
        didSet { defaults.set(vdDestroyContentOnClose, forKey: Keys.vdDestroyContentOnClose) }
    }

    @Published public var virtualDisplayResolutionCap: VirtualDisplayResolutionCap {
        didSet { defaults.set(virtualDisplayResolutionCap.rawValue, forKey: Keys.vdResolutionCap) }
    }

    @Published public var showLiveTelemetryInFloatingBar: Bool {
        didSet { defaults.set(showLiveTelemetryInFloatingBar, forKey: Keys.showLiveTelemetryInFloatingBar) }
    }

    public var secondaryFloatingControls: [FloatingControlItem] {
        let primarySet = Set(primaryFloatingControls)
        return FloatingControlItem.allCases.filter { !primarySet.contains($0) }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults

        let defaultLayout: AppLauncherLayoutStyle = (UIDevice.current.userInterfaceIdiom == .pad) ? .grid : .list
        if let raw = userDefaults.string(forKey: Keys.launcherLayout),
           let parsed = AppLauncherLayoutStyle(rawValue: raw) {
            self.launcherLayoutStyle = parsed
        } else {
            self.launcherLayoutStyle = defaultLayout
        }

        if let raw = userDefaults.string(forKey: Keys.launcherDensity),
           let parsed = AppLauncherGridDensity(rawValue: raw) {
            self.launcherGridDensity = parsed
        } else {
            self.launcherGridDensity = .standard
        }

        if let raw = userDefaults.string(forKey: Keys.launcherSortOrder),
           let parsed = AppLauncherSortOrder(rawValue: raw) {
            self.launcherSortOrder = parsed
        } else {
            self.launcherSortOrder = .recentFirst
        }

        if userDefaults.object(forKey: Keys.showClonedUsers) != nil {
            self.showClonedUsers = userDefaults.bool(forKey: Keys.showClonedUsers)
        } else {
            self.showClonedUsers = true
        }

        if userDefaults.object(forKey: Keys.showSystemApps) != nil {
            self.showSystemAppsByDefault = userDefaults.bool(forKey: Keys.showSystemApps)
        } else {
            self.showSystemAppsByDefault = false
        }

        if userDefaults.object(forKey: Keys.showPackageSubtitle) != nil {
            self.showPackageSubtitle = userDefaults.bool(forKey: Keys.showPackageSubtitle)
        } else {
            self.showPackageSubtitle = false
        }

        if let raw = userDefaults.string(forKey: Keys.iconSourceMode),
           let parsed = AppIconSourceMode(rawValue: raw) {
            self.iconSourceMode = parsed
        } else {
            self.iconSourceMode = .autoIconPack
        }

        self.selectedIconPackPackage = userDefaults.string(forKey: Keys.selectedIconPackPackage) ?? ""
        self.customAppAliases = (userDefaults.dictionary(forKey: Keys.customAppAliases) as? [String: String]) ?? [:]

        if let raw = userDefaults.string(forKey: Keys.floatingExpandDirection),
           let parsed = FloatingMenuExpandDirection(rawValue: raw) {
            self.floatingExpandDirection = parsed
        } else {
            self.floatingExpandDirection = .horizontal
        }

        if let rawItems = userDefaults.stringArray(forKey: Keys.floatingPrimaryItems) {
            let decoded = Self.sanitizedPrimaryItems(from: rawItems)
            self.primaryFloatingControls = decoded.isEmpty ? FloatingControlItem.defaultPrimaryItems : decoded
        } else {
            self.primaryFloatingControls = FloatingControlItem.defaultPrimaryItems
        }

        let storedDefaultDPI = userDefaults.integer(forKey: Keys.defaultVirtualDPI)
        self.defaultVirtualDisplayDPI = (120...640).contains(storedDefaultDPI) ? storedDefaultDPI : 0
        self.perAppVirtualDisplayDPIs = (userDefaults.dictionary(forKey: Keys.perAppVirtualDPIs) as? [String: Int]) ?? [:]

        let storedSystemDecorations = userDefaults.object(forKey: Keys.vdSystemDecorations) != nil
            ? userDefaults.bool(forKey: Keys.vdSystemDecorations)
            : false
        self.vdSystemDecorations = storedSystemDecorations
        let storedDesktopMode = userDefaults.object(forKey: Keys.vdDesktopMode) != nil
            ? userDefaults.bool(forKey: Keys.vdDesktopMode)
            : false
        self.vdDesktopMode = storedSystemDecorations && storedDesktopMode
        self.vdFlexDisplayEnabled = userDefaults.object(forKey: Keys.vdFlexDisplayEnabled) != nil
            ? userDefaults.bool(forKey: Keys.vdFlexDisplayEnabled)
            : true
        self.vdIgnoreEncoderConstraints = userDefaults.object(forKey: Keys.vdIgnoreEncoderConstraints) != nil
            ? userDefaults.bool(forKey: Keys.vdIgnoreEncoderConstraints)
            : false
        self.vdDestroyContentOnClose = userDefaults.object(forKey: Keys.vdDestroyContentOnClose) != nil
            ? userDefaults.bool(forKey: Keys.vdDestroyContentOnClose)
            : true
        if let rawCap = userDefaults.string(forKey: Keys.vdResolutionCap),
           let parsedCap = VirtualDisplayResolutionCap(rawValue: rawCap) {
            self.virtualDisplayResolutionCap = parsedCap
        } else {
            self.virtualDisplayResolutionCap = .native
        }
        self.showLiveTelemetryInFloatingBar = userDefaults.object(forKey: Keys.showLiveTelemetryInFloatingBar) != nil
            ? userDefaults.bool(forKey: Keys.showLiveTelemetryInFloatingBar)
            : true
    }

    public func resetVirtualDisplayCompatToDefault() {
        vdSystemDecorations = false
        vdDesktopMode = false
        vdFlexDisplayEnabled = true
        vdIgnoreEncoderConstraints = false
        vdDestroyContentOnClose = true
    }

    public static func sanitizedPrimaryItems(from rawValues: [String]) -> [FloatingControlItem] {
        var seen = Set<FloatingControlItem>()
        var ordered: [FloatingControlItem] = []
        for raw in rawValues {
            if let item = FloatingControlItem(rawValue: raw), !seen.contains(item) {
                seen.insert(item)
                ordered.append(item)
            }
        }
        return ordered
    }

    public func isPrimary(_ item: FloatingControlItem) -> Bool {
        primaryFloatingControls.contains(item)
    }

    public func setPrimary(_ item: FloatingControlItem, enabled: Bool) {
        if enabled {
            if !primaryFloatingControls.contains(item) {
                primaryFloatingControls.append(item)
            }
        } else {
            // Keep at least 1 primary item so the first-level bar is never empty
            if primaryFloatingControls.count > 1 {
                primaryFloatingControls.removeAll { $0 == item }
            }
        }
    }

    public func movePrimaryItems(from source: IndexSet, to destination: Int) {
        primaryFloatingControls.move(fromOffsets: source, toOffset: destination)
    }

    public func customAlias(forAppID appID: String) -> String? {
        let value = customAppAliases[appID]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    public func setCustomAlias(_ alias: String?, forAppID appID: String) {
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            customAppAliases.removeValue(forKey: appID)
        } else {
            customAppAliases[appID] = trimmed
        }
    }

    // MARK: - Virtual Display DPI Memory (Per-App & Global Default)

    public static func appDPIKey(packageName: String, userId: Int) -> String {
        userId == 0 ? packageName : "\(packageName)#u\(userId)"
    }

    public func customDPI(forPackage packageName: String, userId: Int = 0) -> Int? {
        let key = Self.appDPIKey(packageName: packageName, userId: userId)
        if let specific = perAppVirtualDisplayDPIs[key], (120...640).contains(specific) {
            return specific
        }
        if userId != 0, let base = perAppVirtualDisplayDPIs[packageName], (120...640).contains(base) {
            return base
        }
        return nil
    }

    public func setCustomDPI(_ dpi: Int?, forPackage packageName: String, userId: Int = 0) {
        let key = Self.appDPIKey(packageName: packageName, userId: userId)
        if let dpi, (120...640).contains(dpi) {
            perAppVirtualDisplayDPIs[key] = dpi
        } else {
            perAppVirtualDisplayDPIs.removeValue(forKey: key)
        }
    }

    /// Resolves the effective DPI override for a virtual app window:
    /// 1) Per-app remembered DPI -> 2) Global default DPI -> 3) nil (Auto tablet/phone density).
    public func resolvedPreferredDPI(forPackage packageName: String, userId: Int = 0) -> Int? {
        if let perApp = customDPI(forPackage: packageName, userId: userId) {
            return perApp
        }
        if (120...640).contains(defaultVirtualDisplayDPI) {
            return defaultVirtualDisplayDPI
        }
        return nil
    }

    public func setGlobalDefaultDPI(_ dpi: Int?) {
        if let dpi, (120...640).contains(dpi) {
            defaultVirtualDisplayDPI = dpi
        } else {
            defaultVirtualDisplayDPI = 0
        }
    }

    public func resetFloatingControlsToDefault() {
        primaryFloatingControls = FloatingControlItem.defaultPrimaryItems
        floatingExpandDirection = .horizontal
    }

    public func loadFloatingPositionRatio() -> CGPoint {
        if defaults.object(forKey: Keys.floatingPosRatioX) != nil,
           defaults.object(forKey: Keys.floatingPosRatioY) != nil {
            let x = CGFloat(defaults.double(forKey: Keys.floatingPosRatioX))
            let y = CGFloat(defaults.double(forKey: Keys.floatingPosRatioY))
            return CGPoint(x: max(0.02, min(0.98, x)), y: max(0.04, min(0.96, y)))
        }
        // Default: compact handle tucked neatly near bottom-right corner (non-intrusive)
        return CGPoint(x: 0.92, y: 0.86)
    }

    public func saveFloatingPositionRatio(_ ratio: CGPoint) {
        defaults.set(Double(max(0.02, min(0.98, ratio.x))), forKey: Keys.floatingPosRatioX)
        defaults.set(Double(max(0.04, min(0.96, ratio.y))), forKey: Keys.floatingPosRatioY)
    }
}
