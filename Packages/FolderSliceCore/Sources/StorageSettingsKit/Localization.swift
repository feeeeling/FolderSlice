import Foundation
import os

public enum AppLanguageCode: String, Codable, Sendable, Equatable, CaseIterable {
    case zhHans = "zh-Hans"
    case en = "en"

    public var displayName: String {
        switch self {
        case .zhHans:
            "简体中文"
        case .en:
            "English"
        }
    }
}

public enum AppLanguagePreference: String, Codable, Sendable, Equatable, CaseIterable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    public var displayName: String {
        switch self {
        case .system:
            L10n.tr("跟随系统 (System)", "Follow System")
        case .zhHans:
            "简体中文"
        case .en:
            "English"
        }
    }
}

/// 跨模块零开销双语本地化解析器（Phase 3 F-22）：
/// - 在宿主 `.app` 内优先联动 `Localizable.xcstrings` 编译产物（`zh-Hans.lproj` / `en.lproj`）；
/// - 在 SwiftPM 独立测试或应用内动态切语言时，即时无重启切换中英双语且 100% 并发安全。
public enum L10n {
    private struct State: Sendable {
        var preference: AppLanguagePreference = .system
        var revision: UInt64 = 0
    }

    private static let stateLock = OSAllocatedUnfairLock(initialState: State())

    public static let languageDidChangeNotification = Notification.Name("com.folderslice.app.languageDidChange")

    public static var preference: AppLanguagePreference {
        get {
            stateLock.withLock { $0.preference }
        }
        set {
            let changed = stateLock.withLock { state -> Bool in
                guard state.preference != newValue else { return false }
                state.preference = newValue
                state.revision &+= 1
                return true
            }
            if changed {
                NotificationCenter.default.post(name: languageDidChangeNotification, object: newValue)
            }
        }
    }

    public static var revision: UInt64 {
        stateLock.withLock { $0.revision }
    }

    public static var activeLanguage: AppLanguageCode {
        let pref = stateLock.withLock { $0.preference }
        switch pref {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            // 在 .app 宿主内跟随 macOS 系统首选语言；在未打包的 swift test CLI 下保持 Package defaultLocalization (zh-Hans) 确定性
            if Bundle.main.bundleURL.pathExtension.lowercased() == "app" {
                return resolveSystemLanguage(preferredLanguages: Locale.preferredLanguages)
            }
            return .zhHans
        }
    }

    public static func resolveSystemLanguage(preferredLanguages: [String]) -> AppLanguageCode {
        for rawTag in preferredLanguages {
            let lower = rawTag.lowercased()
            if lower.hasPrefix("zh") {
                return .zhHans
            }
            if lower.hasPrefix("en") {
                return .en
            }
        }
        return .en
    }

    public static func tr(_ zhHans: String, _ en: String) -> String {
        let lang = activeLanguage
        if let lprojPath = Bundle.main.path(forResource: lang.rawValue, ofType: "lproj"),
           let lprojBundle = Bundle(path: lprojPath)
        {
            let sentinel = "\u{0007}__UNTRANSLATED__\u{0007}"
            let lookedUp = lprojBundle.localizedString(forKey: zhHans, value: sentinel, table: "Localizable")
            if lookedUp != sentinel {
                return lookedUp
            }
        }
        switch lang {
        case .zhHans:
            return zhHans
        case .en:
            return en
        }
    }
}
