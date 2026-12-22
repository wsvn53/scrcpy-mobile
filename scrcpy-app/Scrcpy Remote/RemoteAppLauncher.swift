//
//  RemoteAppLauncher.swift
//  Scrcpy Remote
//
//  Remote Android app picker & launcher for Virtual Desktop (DeX / --new-display)
//  and standard ADB mirroring sessions:
//  - Queries launchable Android apps via ADBClient (`cmd package query-activities` + `pm list packages`).
//  - Launches selected apps directly inside the active virtual display via scrcpy v4.0's
//    native `SC_CONTROL_MSG_TYPE_START_APP` (so the Android main screen never displays them).
//  - Provides live Virtual Desktop controls (auto-fit window toggle, quick rotate, recents).
//

import Foundation
import SwiftUI
import UIKit

// MARK: - App Model & Parser (Pure & Testable)

public struct AndroidUserProfile: Equatable, Hashable, Codable {
    public let userId: Int
    public let name: String

    public init(userId: Int, name: String) {
        self.userId = userId
        self.name = name
    }

    public var isPrimaryUser: Bool {
        userId == 0
    }

    public var localizedBadgeName: String {
        if userId == 0 { return "" }
        let lower = name.lowercased()
        if userId == 998 || lower == "clone 2" {
            return NSLocalizedString("Clone 2", comment: "Secondary cloned app user profile badge")
        }
        if userId == 999 || lower.contains("multi") || lower.contains("clone") || lower.contains("dual") || lower.contains("parallel") || name.contains("分身") || name.contains("双开") {
            return NSLocalizedString("Clone", comment: "Cloned app user profile badge")
        }
        if lower.contains("work") || name.contains("工作") {
            return NSLocalizedString("Work", comment: "Work profile badge")
        }
        if lower.hasPrefix("profile ") {
            return "U\(userId)"
        }
        return name.isEmpty ? "U\(userId)" : name
    }
}

public struct RemoteAndroidApp: Identifiable, Codable, Equatable, Hashable {
    public var id: String {
        userId == 0 ? packageName : "\(packageName)#u\(userId)"
    }
    public let packageName: String
    public let displayName: String
    public let isSystemApp: Bool
    public let userId: Int
    public let userLabel: String?
    public let launcherActivity: String?

    public var isClonedProfile: Bool {
        userId != 0
    }

    public var fullDisplayName: String {
        guard userId != 0 else { return displayName }
        let badge = (userLabel?.isEmpty == false) ? userLabel! : NSLocalizedString("Clone", comment: "Cloned app badge")
        if displayName.contains(badge) {
            return displayName
        }
        return "\(displayName) (\(badge))"
    }

    public init(
        packageName: String,
        displayName: String,
        isSystemApp: Bool,
        userId: Int = 0,
        userLabel: String? = nil,
        launcherActivity: String? = nil
    ) {
        self.packageName = packageName
        self.displayName = displayName
        self.isSystemApp = isSystemApp
        self.userId = userId
        self.userLabel = userLabel
        self.launcherActivity = launcherActivity
    }
}

public enum RemoteAppListParser {
    /// Friendly built-in labels for popular Android apps (Chinese & international)
    /// so users immediately recognize apps without waiting for slow APK label extraction.
    private static let knownAppNames: [String: String] = [
        "com.tencent.mm": "WeChat · 微信",
        "com.tencent.mobileqq": "QQ",
        "tv.danmaku.bili": "Bilibili · 哔哩哔哩",
        "com.bilibili.app.in": "Bilibili",
        "com.ss.android.ugc.aweme": "Douyin · 抖音",
        "com.xingin.xhs": "Xiaohongshu · 小红书",
        "com.zhihu.android": "Zhihu · 知乎",
        "com.taobao.taobao": "Taobao · 淘宝",
        "com.jingdong.app.mall": "JD · 京东",
        "com.eg.android.AlipayGphone": "Alipay · 支付宝",
        "com.netease.cloudmusic": "NetEase Music · 网易云音乐",
        "com.tencent.qqmusic": "QQ Music · QQ音乐",
        "com.sina.weibo": "Weibo · 微博",
        "com.autonavi.minimap": "Amap · 高德地图",
        "com.baidu.BaiduMap": "Baidu Map · 百度地图",
        "com.sankuai.meituan": "Meituan · 美团",
        "com.xunmeng.pinduoduo": "Pinduoduo · 拼多多",
        "com.tencent.wework": "WeCom · 企业微信",
        "com.alibaba.android.rimet": "DingTalk · 钉钉",
        "com.ss.android.lark": "Feishu · 飞书",
        "com.android.chrome": "Chrome",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.emmx": "Edge",
        "com.google.android.youtube": "YouTube",
        "org.telegram.messenger": "Telegram",
        "com.whatsapp": "WhatsApp",
        "com.twitter.android": "X (Twitter)",
        "com.instagram.android": "Instagram",
        "com.spotify.music": "Spotify",
        "com.netflix.mediaclient": "Netflix",
        "com.google.android.apps.docs": "Google Drive",
        "com.google.android.gm": "Gmail",
        "com.google.android.apps.maps": "Google Maps",
        "com.android.settings": "Settings · 设置",
        "com.android.vending": "Google Play",
        "com.coolapk.market": "CoolApk · 酷安",
        "com.termux": "Termux",
        "com.tencent.docs": "Tencent Docs · 腾讯文档",
        "cn.wps.moffice_eng": "WPS Office",
        "com.microsoft.office.officehubrow": "Microsoft 365",
        "com.quark.browser": "Quark · 夸克",
        "com.UCMobile": "UC Browser",
        "com.baidu.searchbox": "Baidu · 百度",
        "com.douban.frodo": "Douban · 豆瓣",
        "com.dragon.read": "Fanqie Novel · 番茄小说",
        "com.qidian.QDReader": "Qidian · 起点读书",
        "com.tencent.qqlive": "Tencent Video · 腾讯视频",
        "com.qiyi.video": "iQIYI · 爱奇艺",
        "com.youku.phone": "Youku · 优酷",
        "com.mihoyo.yuanshen": "Genshin Impact · 原神",
        "com.tencent.tmgp.sgame": "Honor of Kings · 王者荣耀",
        "com.tencent.tmgp.pubgmhd": "Peacekeeper Elite · 和平精英",
    ]

    /// Parses `pm list users` AND/OR `dumpsys user` output (e.g. `UserInfo{0:Owner:c13}`, `UserInfo{999:MultiApp:4000010}`).
    public static func parseUsers(pmListUsersOutput: String, dumpsysUserOutput: String = "") -> [AndroidUserProfile] {
        var profiles: [AndroidUserProfile] = []
        var seen = Set<Int>()
        let combined = pmListUsersOutput + "\n" + dumpsysUserOutput
        let pattern = #"UserInfo\{(\d+):([^:]*):"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for rawLine in combined.components(separatedBy: .newlines) {
                let nsLine = rawLine as NSString
                let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
                for match in matches where match.numberOfRanges >= 3 {
                    let idStr = nsLine.substring(with: match.range(at: 1))
                    let name = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let uid = Int(idStr), !seen.contains(uid) {
                        seen.insert(uid)
                        profiles.append(AndroidUserProfile(userId: uid, name: name))
                    }
                }
            }
        }
        if !seen.contains(0) {
            profiles.insert(AndroidUserProfile(userId: 0, name: "Owner"), at: 0)
        }
        return profiles.sorted { $0.userId < $1.userId }
    }

    /// Parses ColorOS / OnePlus `settings get secure clone_app_list` or similar OEM clone settings
    /// (formats seen across ColorOS 12–16: `com.tencent.mm;com.tencent.mobileqq`, comma-separated, or JSON arrays).
    public static func parseCloneAppListSetting(_ output: String) -> Set<String> {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "null" else { return [] }
        let separators = CharacterSet(charactersIn: ";, \t\r\n[]\"'{}:")
        var packages = Set<String>()
        for token in trimmed.components(separatedBy: separators) {
            let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidAndroidPackageName(clean) {
                packages.insert(clean)
            }
        }
        return packages
    }

    /// Extracts custom cloned-app aliases (e.g. ColorOS / OnePlus user-renamed clone such as
    /// `"微信 大号"` for `com.tencent.mm`) from `settings list` / `dumpsys` outputs, including:
    /// - JSON pairs: `"com.tencent.mm":"微信 大号"`
    /// - Java HashMap.toString(): `{com.tencent.mm=微信 大号, com.tencent.mobileqq=QQ小号}`
    /// - Key=Value / colon formats: `com.tencent.mm=微信 大号` or `com.tencent.mm : 微信 大号`
    public static func parseClonedAppCustomNames(from output: String) -> [String: String] {
        var result: [String: String] = [:]
        guard !output.isEmpty else { return result }

        // Pattern A: JSON-like `"com.tencent.mm":"微信 大号"`
        if let jsonPairRegex = try? NSRegularExpression(pattern: #""([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)"\s*:\s*"([^"]+)""#) {
            let ns = output as NSString
            for match in jsonPairRegex.matches(in: output, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 3 {
                let pkg = ns.substring(with: match.range(at: 1))
                let alias = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidAndroidPackageName(pkg), !alias.isEmpty, !isValidAndroidPackageName(alias) {
                    result[pkg] = alias
                }
            }
        }

        // Pattern B: Java HashMap.toString() blocks `{com.tencent.mm=微信 大号, com.tencent.mobileqq=QQ 小号}`
        if let mapBlockRegex = try? NSRegularExpression(pattern: #"\{([^{}]+)\}"#) {
            let ns = output as NSString
            for blockMatch in mapBlockRegex.matches(in: output, range: NSRange(location: 0, length: ns.length)) where blockMatch.numberOfRanges >= 2 {
                let inner = ns.substring(with: blockMatch.range(at: 1))
                for entry in inner.components(separatedBy: ",") {
                    let pair = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let eq = pair.firstIndex(of: "=") else { continue }
                    let pkg = String(pair[..<eq]).trimmingCharacters(in: .whitespaces)
                    let alias = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if isValidAndroidPackageName(pkg), !alias.isEmpty, alias.lowercased() != "null", !isValidAndroidPackageName(alias) {
                        result[pkg] = alias
                    }
                }
            }
        }

        // Pattern C: Settings/dumpsys lines like `multi_app_rename_com.tencent.mm=微信 大号` or `com.tencent.mm : 微信 大号`
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eqIdx = line.firstIndex(of: "=") {
                let lhs = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let rhs = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rhs.isEmpty, rhs.lowercased() != "null", rhs != "0", rhs != "1", !rhs.contains("{"), !rhs.contains(";") else { continue }

                if isValidAndroidPackageName(lhs) && !isValidAndroidPackageName(rhs) {
                    result[lhs] = rhs
                } else if let pkgRegex = try? NSRegularExpression(pattern: #"([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+){2,})"#) {
                    let nsLhs = lhs as NSString
                    if let match = pkgRegex.firstMatch(in: lhs, range: NSRange(location: 0, length: nsLhs.length)),
                       match.numberOfRanges >= 2 {
                        let pkg = nsLhs.substring(with: match.range(at: 1))
                        if !isValidAndroidPackageName(rhs) {
                            result[pkg] = rhs
                        }
                    }
                }
            } else if let colonRange = line.range(of: " : ") {
                let lhs = String(line[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rhs = String(line[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if isValidAndroidPackageName(lhs), !rhs.isEmpty, !isValidAndroidPackageName(rhs) {
                    result[lhs] = rhs
                }
            }
        }

        return result
    }

    /// Parses localized app labels from `scrcpy-server 4.0 list_apps=true`:
    /// ` * WeChat                         com.tencent.mm`
    /// ` - Settings                       com.android.settings`
    public static func parseScrcpyListAppsLabels(_ output: String) -> [String: String] {
        var labels: [String: String] = [:]
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("* ") || trimmed.hasPrefix("- ") else { continue }
            let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            // Package name is the last whitespace-delimited token
            guard let lastSpace = body.lastIndex(where: { $0.isWhitespace }) else { continue }
            let pkg = String(body[body.index(after: lastSpace)...]).trimmingCharacters(in: .whitespaces)
            let label = String(body[..<lastSpace]).trimmingCharacters(in: .whitespaces)
            if isValidAndroidPackageName(pkg), !label.isEmpty {
                labels[pkg] = label
            }
        }
        return labels
    }

    /// Parses `pm list packages -f` output into `[packageName: apkPath]`.
    public static func parsePackageAPKPaths(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("package:") else { continue }
            let body = String(line.dropFirst("package:".count))
            guard let eqIdx = body.lastIndex(of: "=") else { continue }
            let apkPath = String(body[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let pkg = String(body[body.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if isValidAndroidPackageName(pkg), apkPath.hasPrefix("/") {
                result[pkg] = apkPath
            }
        }
        return result
    }

    /// Parses package names and launcher activities from `cmd package query-activities --brief`
    /// for a specific Android user profile (0 = primary, 999/10/etc. = cloned/work profile).
    public static func parse(
        launcherActivitiesOutput: String,
        thirdPartyPackagesOutput: String,
        userId: Int = 0,
        userLabel: String? = nil,
        localizedLabels: [String: String] = [:],
        extraKnownPackages: Set<String> = [],
        clonedCustomNames: [String: String] = [:]
    ) -> [RemoteAndroidApp] {
        let thirdPartySet = parsePackageList(thirdPartyPackagesOutput).union(extraKnownPackages)
        var discoveredActivities: [String: String] = [:] // pkg -> component/activity

        for rawLine in launcherActivitiesOutput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let slashIdx = line.firstIndex(of: "/") {
                let pkg = String(line[..<slashIdx]).trimmingCharacters(in: .whitespaces)
                let activity = String(line[line.index(after: slashIdx)...]).trimmingCharacters(in: .whitespaces)
                if isValidAndroidPackageName(pkg) && discoveredActivities[pkg] == nil {
                    discoveredActivities[pkg] = activity
                }
            } else if line.hasPrefix("package:") {
                let pkg = String(line.dropFirst("package:".count)).trimmingCharacters(in: .whitespaces)
                if isValidAndroidPackageName(pkg) && discoveredActivities[pkg] == nil {
                    discoveredActivities[pkg] = ""
                }
            }
        }

        // For secondary / cloned users (e.g. user 999), also include all third-party & clone-list packages
        // even when ColorOS / OEM ROMs restrict `cmd package query-activities --user 999`.
        if discoveredActivities.isEmpty {
            for pkg in thirdPartySet {
                discoveredActivities[pkg] = ""
            }
        } else if userId != 0 {
            for pkg in thirdPartySet where discoveredActivities[pkg] == nil {
                discoveredActivities[pkg] = ""
            }
        }

        return discoveredActivities.map { (pkg, activity) in
            let isSystem = !thirdPartySet.isEmpty ? !thirdPartySet.contains(pkg) : isLikelySystemPackage(pkg)
            let customCloneAlias = (userId != 0) ? clonedCustomNames[pkg] : nil
            let resolvedLabel = customCloneAlias ?? localizedLabels[pkg] ?? friendlyDisplayName(for: pkg)
            return RemoteAndroidApp(
                packageName: pkg,
                displayName: resolvedLabel,
                isSystemApp: isSystem,
                userId: userId,
                userLabel: userId == 0 ? nil : userLabel,
                launcherActivity: activity.isEmpty ? nil : activity
            )
        }
        .sorted { lhs, rhs in
            if lhs.isSystemApp != rhs.isSystemApp {
                return !lhs.isSystemApp
            }
            if lhs.userId != rhs.userId && lhs.packageName == rhs.packageName {
                return lhs.userId < rhs.userId
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    public static func parsePackageList(_ output: String) -> Set<String> {
        var result = Set<String>()
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let pkg = line.hasPrefix("package:")
                ? String(line.dropFirst("package:".count)).trimmingCharacters(in: .whitespaces)
                : line
            if isValidAndroidPackageName(pkg) {
                result.insert(pkg)
            }
        }
        return result
    }

    public static func isValidAndroidPackageName(_ candidate: String) -> Bool {
        guard candidate.contains("."), !candidate.contains(" "), candidate.count >= 3 else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._"))
        return candidate.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    public static func friendlyDisplayName(for packageName: String) -> String {
        if let mapped = knownAppNames[packageName] {
            return mapped
        }
        let ignoredTokens: Set<String> = [
            "com", "org", "net", "cn", "io", "tv", "me", "co", "app", "android", "mobile", "client", "main", "release"
        ]
        let segments = packageName.split(separator: ".").map(String.init)
        let meaningful = segments.reversed().first { !ignoredTokens.contains($0.lowercased()) }
            ?? segments.last
            ?? packageName
        let spaced = meaningful
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    public static func filter(
        apps: [RemoteAndroidApp],
        query: String,
        includeSystemApps: Bool,
        recentPackageNames: [String],
        includeClonedUsers: Bool = true,
        sortOrder: AppLauncherSortOrder = .recentFirst
    ) -> [RemoteAndroidApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let recentRank: [String: Int] = Dictionary(
            uniqueKeysWithValues: recentPackageNames.enumerated().map { ($0.element, $0.offset) }
        )

        return apps.filter { app in
            if !includeSystemApps && app.isSystemApp {
                return false
            }
            if !includeClonedUsers && app.isClonedProfile {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            if app.displayName.lowercased().contains(trimmed)
                || app.fullDisplayName.lowercased().contains(trimmed)
                || app.packageName.lowercased().contains(trimmed) {
                return true
            }
            if app.isClonedProfile {
                if trimmed.contains("分身") || trimmed.contains("双开") || trimmed.contains("clone") || trimmed == "\(app.userId)" {
                    return true
                }
            }
            return false
        }
        .sorted { lhs, rhs in
            switch sortOrder {
            case .recentFirst:
                let lr = recentRank[lhs.id] ?? recentRank[lhs.packageName]
                let rr = recentRank[rhs.id] ?? recentRank[rhs.packageName]
                switch (lr, rr) {
                case let (a?, b?):
                    if a != b { return a < b }
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
                if lhs.isSystemApp != rhs.isSystemApp {
                    return !lhs.isSystemApp
                }
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.userId < rhs.userId

            case .nameAscending:
                if lhs.isSystemApp != rhs.isSystemApp {
                    return !lhs.isSystemApp
                }
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.userId < rhs.userId

            case .packageNameAscending:
                let cmp = lhs.packageName.localizedCaseInsensitiveCompare(rhs.packageName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.userId < rhs.userId
            }
        }
    }

    private static func isLikelySystemPackage(_ pkg: String) -> Bool {
        pkg.hasPrefix("com.android.") || pkg.hasPrefix("android.") || pkg.hasPrefix("com.google.android.")
    }
}

// MARK: - Live Service (ADB Query & Native Scrcpy App Launch)

public final class RemoteAppLaunchService: ObservableObject {
    public static let shared = RemoteAppLaunchService()

    @Published public private(set) var apps: [RemoteAndroidApp] = []
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var recentPackages: [String] = []

    private let recentDefaultsKey = "remote_app_launcher.recent_packages"
    private let maxRecentCount = 12
    private var lastLoadedSerial: String?

    private init() {
        recentPackages = UserDefaults.standard.stringArray(forKey: recentDefaultsKey) ?? []
    }

    public func loadInstalledApps(forSerial serial: String, forceRefresh: Bool = false) {
        let trimmedSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSerial.isEmpty else {
            lastError = NSLocalizedString("No connected ADB device", comment: "Remote app list error")
            return
        }
        if !forceRefresh && lastLoadedSerial == trimmedSerial && !apps.isEmpty {
            return
        }

        isLoading = true
        lastError = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let adb = ADBClient.shared()
            var rcLauncher: Int32 = -1
            let launcherOut = adb.executeADBCommand(
                ["-s", trimmedSerial, "shell", "cmd", "package", "query-activities", "--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"],
                returnCode: &rcLauncher
            )

            var rcThirdParty: Int32 = -1
            let thirdPartyOut = adb.executeADBCommand(
                ["-s", trimmedSerial, "shell", "pm", "list", "packages", "-3"],
                returnCode: &rcThirdParty
            )

            let parsed = RemoteAppListParser.parse(
                launcherActivitiesOutput: launcherOut,
                thirdPartyPackagesOutput: thirdPartyOut
            )

            DispatchQueue.main.async {
                self.isLoading = false
                if parsed.isEmpty {
                    self.lastError = NSLocalizedString("Unable to retrieve installed apps from the device.", comment: "Remote app list empty error")
                } else {
                    self.apps = parsed
                    self.lastLoadedSerial = trimmedSerial
                    self.lastError = nil
                }
            }
        }
    }

    public func recordRecent(packageName: String) {
        var updated = recentPackages.filter { $0 != packageName }
        updated.insert(packageName, at: 0)
        if updated.count > maxRecentCount {
            updated = Array(updated.prefix(maxRecentCount))
        }
        recentPackages = updated
        UserDefaults.standard.set(updated, forKey: recentDefaultsKey)
    }

    /// Launches an Android app directly on the active display (main or virtual display)
    /// using scrcpy v4.0's native `SC_CONTROL_MSG_TYPE_START_APP`.
    /// When `forceStopBeforeStart` is true, prefixes '+' so apps already open on the phone's
    /// main screen cleanly reopen inside the virtual desktop without showing on the main screen.
    public func launchApp(
        _ app: RemoteAndroidApp,
        forceStopBeforeStart: Bool,
        serial: String?,
        inWindow window: UIWindow?,
        completion: ((Bool) -> Void)? = nil
    ) {
        recordRecent(packageName: app.packageName)
        let startArg = forceStopBeforeStart ? "+\(app.packageName)" : app.packageName

        if ScrcpyCoreIsHardwareKeyInjectionReady() && ScrcpyCoreStartApp(startArg) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let toast = String(
                format: NSLocalizedString("Opening %@...", comment: "Remote app launch toast"),
                app.displayName
            )
            RemoteScreenshotController.showToast(
                message: toast,
                systemImage: "app.badge.checkmark.fill",
                tint: .systemGreen,
                in: window
            )
            completion?(true)
            return
        }

        // Fallback via ADB shell monkey if control channel is momentarily unavailable
        guard let serial = serial, !serial.isEmpty else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            completion?(false)
            return
        }

        ADBClient.shared().executeADBCommandAsync(
            ["-s", serial, "shell", "monkey", "-p", app.packageName, "-c", "android.intent.category.LAUNCHER", "1"]
        ) { _, returnCode in
            DispatchQueue.main.async {
                let ok = (returnCode == 0)
                if ok {
                    let toast = String(
                        format: NSLocalizedString("Opening %@...", comment: "Remote app launch toast"),
                        app.displayName
                    )
                    RemoteScreenshotController.showToast(
                        message: toast,
                        systemImage: "app.badge.checkmark.fill",
                        tint: .systemGreen,
                        in: window
                    )
                }
                completion?(ok)
            }
        }
    }
}

// MARK: - SwiftUI Remote App Launcher Sheet

struct RemoteAppLauncherSheet: View {
    let deviceSerial: String
    let isSelectionOnlyMode: Bool
    let targetWindow: UIWindow?
    let onSelectPackage: ((RemoteAndroidApp) -> Void)?
    let onDismiss: () -> Void

    @ObservedObject private var service = RemoteAppLaunchService.shared
    @ObservedObject private var vdAdapter = VirtualDisplayWindowAdapter.shared

    @State private var searchText: String = ""
    @State private var showSystemApps: Bool = false
    @State private var forceMoveToVirtualDisplay: Bool = true

    private var filteredApps: [RemoteAndroidApp] {
        RemoteAppListParser.filter(
            apps: service.apps,
            query: searchText,
            includeSystemApps: showSystemApps,
            recentPackageNames: service.recentPackages
        )
    }

    private var recentApps: [RemoteAndroidApp] {
        let lookup = Dictionary(uniqueKeysWithValues: service.apps.map { ($0.packageName, $0) })
        return service.recentPackages.compactMap { lookup[$0] }
    }

    var body: some View {
        NavigationView {
            List {
                if !isSelectionOnlyMode && vdAdapter.isVirtualDisplaySession {
                    virtualDesktopControlSection
                }

                if !isSelectionOnlyMode && !recentApps.isEmpty && searchText.isEmpty {
                    Section(header: Text("Recently Opened")) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(recentApps.prefix(8)) { app in
                                    Button {
                                        handleAppTap(app)
                                    } label: {
                                        VStack(spacing: 6) {
                                            ZStack {
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .fill(Color.accentColor.opacity(0.15))
                                                    .frame(width: 44, height: 44)
                                                Text(String(app.displayName.prefix(1)).uppercased())
                                                    .font(.headline.weight(.bold))
                                                    .foregroundColor(.accentColor)
                                            }
                                            Text(app.displayName)
                                                .font(.caption2.weight(.medium))
                                                .foregroundColor(.primary)
                                                .lineLimit(1)
                                                .frame(width: 68)
                                        }
                                        .padding(.vertical, 4)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !isSelectionOnlyMode && vdAdapter.isVirtualDisplaySession {
                    Section {
                        Toggle(isOn: $forceMoveToVirtualDisplay) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Reopen in Virtual Display")
                                    .font(.subheadline.weight(.medium))
                                Text("Restart apps already open on the phone's main screen so they move into this virtual desktop.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Toggle("Show System Apps", isOn: $showSystemApps)
                }

                Section(header: Text(String(format: NSLocalizedString("Android Apps (%d)", comment: "App count header"), filteredApps.count))) {
                    if service.isLoading && service.apps.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading installed apps...")
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else if let error = service.lastError, service.apps.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error)
                                .font(.subheadline)
                                .foregroundColor(.orange)
                            Button("Retry") {
                                service.loadInstalledApps(forSerial: deviceSerial, forceRefresh: true)
                            }
                        }
                        .padding(.vertical, 6)
                    } else if filteredApps.isEmpty {
                        Text("No matching apps found")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredApps) { app in
                            remoteAppRow(app)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: Text("Search app name or package"))
            .navigationTitle(isSelectionOnlyMode ? Text("Choose Startup App") : Text("Remote Apps"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        service.loadInstalledApps(forSerial: deviceSerial, forceRefresh: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(service.isLoading)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        onDismiss()
                    }
                    .font(.headline)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            service.loadInstalledApps(forSerial: deviceSerial, forceRefresh: false)
        }
    }

    private var virtualDesktopControlSection: some View {
        Section(header: Text("Virtual Desktop Controls")) {
            HStack {
                Label("Current Resolution", systemImage: "display")
                Spacer()
                let w = Int(vdAdapter.activeDisplayPixelSize.width)
                let h = Int(vdAdapter.activeDisplayPixelSize.height)
                Text(w > 0 && h > 0 ? "\(w) × \(h) · \(vdAdapter.activeDPI) DPI" : NSLocalizedString("Active", comment: "Active status"))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            Toggle(isOn: Binding(
                get: { vdAdapter.isAutoAdaptEnabled },
                set: { vdAdapter.setAutoAdaptEnabled($0, immediateWindow: targetWindow) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Adapt to Window Size")
                    Text("Automatically resize the virtual display when resizing Split View or Stage Manager windows.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 12) {
                Button {
                    ScreenRotationController.shared.rotateRemoteScreen(forDeviceType: .ADB, inWindow: targetWindow)
                } label: {
                    Label("Rotate Display", systemImage: "rotate.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    onDismiss()
                    ScrcpySendKeycodeEvent(SDL_SCANCODE_S, SDLK_S, SDL_Keymod(SDL_KMOD_LCTRL))
                } label: {
                    Label("App Switcher", systemImage: "square.on.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func remoteAppRow(_ app: RemoteAndroidApp) -> some View {
        let row = Button {
            handleAppTap(app)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AppBadgeColorPalette.gradient(for: app.packageName))
                        .frame(width: 36, height: 36)
                    if let symbol = AppBadgeColorPalette.symbolName(for: app.packageName, isSystemApp: app.isSystemApp) {
                        Image(systemName: symbol)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    } else {
                        Text(String(app.displayName.prefix(1)).uppercased())
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.displayName)
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(app.packageName)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: isSelectionOnlyMode ? "checkmark.circle" : "arrow.up.forward.app")
                    .font(.subheadline)
                    .foregroundColor(.accentColor)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !isSelectionOnlyMode, let payload = buildMultiWindowPayload(for: app) {
                Button {
                    onDismiss()
                    MultiWindowVirtualAppOpener.open(payload: payload)
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                }
            }
            Button {
                handleAppTap(app)
            } label: {
                Label("Open in Current Display", systemImage: "arrow.up.forward.app")
            }
        }

        if !isSelectionOnlyMode, UIApplication.shared.supportsMultipleScenes, let payload = buildMultiWindowPayload(for: app) {
            row.onDrag {
                payload.toItemProvider()
            }
        } else {
            row
        }
    }

    private func buildMultiWindowPayload(for app: RemoteAndroidApp) -> VirtualAppWindowPayload? {
        let manager = SessionConnectionManager.shared
        guard let session = manager.currentSession else {
            let parts = deviceSerial.split(separator: ":")
            guard parts.count == 2 else { return nil }
            return VirtualAppWindowPayload(
                sessionID: UUID(),
                host: String(parts[0]),
                port: String(parts[1]),
                packageName: app.packageName,
                appLabel: app.displayName,
                deviceDisplayName: deviceSerial,
                useTailscale: false,
                forceStopBeforeStart: forceMoveToVirtualDisplay
            )
        }
        return VirtualAppWindowPayload(
            sessionID: session.id,
            host: session.hostReal,
            port: session.port,
            packageName: app.packageName,
            appLabel: app.displayName,
            deviceDisplayName: session.displayTitle,
            useTailscale: session.useTailscale,
            forceStopBeforeStart: forceMoveToVirtualDisplay
        )
    }

    private func handleAppTap(_ app: RemoteAndroidApp) {
        if isSelectionOnlyMode {
            onSelectPackage?(app)
            onDismiss()
            return
        }
        onDismiss()
        RemoteAppLaunchService.shared.launchApp(
            app,
            forceStopBeforeStart: vdAdapter.isVirtualDisplaySession && forceMoveToVirtualDisplay,
            serial: deviceSerial,
            inWindow: targetWindow
        )
    }
}

// MARK: - Objective-C Presenter Bridge (for ScrcpyMenuView)

@objc public final class RemoteAppLauncherPresenter: NSObject {
    @objc public static let shared = RemoteAppLauncherPresenter()

    private override init() {
        super.init()
    }

    @objc public func presentRemoteAppLauncher(
        forDeviceType deviceType: ScrcpyDeviceType,
        inWindow window: UIWindow?
    ) {
        guard deviceType == .ADB else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("Remote App Launcher is only supported for ADB devices", comment: "App launcher VNC warning"),
                systemImage: "info.circle.fill",
                tint: .systemOrange,
                in: window
            )
            return
        }

        let manager = SessionConnectionManager.shared
        let host = manager.actualHost ?? manager.currentSession?.hostReal ?? ""
        let port = manager.actualPort ?? manager.currentSession?.port ?? ""
        let serial = (!host.isEmpty && !port.isEmpty) ? "\(host):\(port)" : ""

        guard !serial.isEmpty else {
            RemoteScreenshotController.showToast(
                message: NSLocalizedString("No connected ADB device", comment: "No ADB device toast"),
                systemImage: "exclamationmark.triangle.fill",
                tint: .systemOrange,
                in: window
            )
            return
        }

        let targetWindow = window ?? ScrcpyResolveSDLUIWindow() ?? WindowUtil.getFrontmostWindow()
        guard let rootVC = targetWindow?.rootViewController else { return }
        var topVC = rootVC
        while let presented = topVC.presentedViewController, !presented.isBeingDismissed {
            topVC = presented
        }

        var hostingRef: UIHostingController<RemoteAppLauncherSheet>?
        let sheet = RemoteAppLauncherSheet(
            deviceSerial: serial,
            isSelectionOnlyMode: false,
            targetWindow: targetWindow,
            onSelectPackage: nil,
            onDismiss: {
                hostingRef?.dismiss(animated: true)
            }
        )
        let hosting = UIHostingController(rootView: sheet)
        hostingRef = hosting
        hosting.modalPresentationStyle = UIDevice.current.userInterfaceIdiom == .pad ? .formSheet : .pageSheet
        topVC.present(hosting, animated: true)
    }
}
