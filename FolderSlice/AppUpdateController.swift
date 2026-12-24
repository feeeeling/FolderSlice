import AppCore
import Foundation

#if canImport(Sparkle) && !MAS_SANDBOX
import Sparkle
#endif

/// 宿主 App Target 更新桥接器（Phase 2 F-14）：
/// 链接 Sparkle 2 SPM 并驱动 SPUStandardUpdaterController，同时维持 Packages/FolderSliceCore 零外部二进制耦合与无环 DAG。
/// 自动校验 Info.plist 中的 SUPublicEDKey（32 字节 Ed25519 Base64 公钥）与 SUFeedURL，
/// 确保本地未注入正式公钥的开发/VM 构建不弹出误报错误框，而正式签名发布构建完整激活 EdDSA 自动更新链路。
public final class AppUpdateController: AppUpdateCoordinating, @unchecked Sendable {
    /// 供构建与发布核验脚本（`--verify-launch`）在真实进程启动后确认本应用包内嵌的 `@rpath/Sparkle.framework` 已通过 dyld / AMFI Library Validation 加载。
    public static var isSparkleFrameworkLoadedInProcess: Bool {
        #if canImport(Sparkle) && !MAS_SANDBOX
        let sparkleBundle = Bundle(for: SPUStandardUpdaterController.self)
        guard sparkleBundle.isLoaded || NSClassFromString("SPUStandardUpdaterController") != nil else {
            return false
        }
        if let frameworksURL = Bundle.main.privateFrameworksURL?.resolvingSymlinksInPath() {
            let loadedPath = sparkleBundle.bundleURL.resolvingSymlinksInPath().path
            let expectedPrefix = frameworksURL.path.hasSuffix("/") ? frameworksURL.path : frameworksURL.path + "/"
            if FileManager.default.fileExists(atPath: expectedPrefix + "Sparkle.framework") {
                return loadedPath.hasPrefix(expectedPrefix)
            }
        }
        return true
        #else
        return true
        #endif
    }

    public static func isValidEd25519PublicKey(_ rawKey: String?) -> Bool {
        guard let trimmed = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "REPLACE_WITH_SPARKLE_ED25519_PUBLIC_KEY_BASE64",
              let decoded = Data(base64Encoded: trimmed)
        else {
            return false
        }
        return decoded.count == 32
    }

    public static func isValidFeedURL(_ rawURL: String?) -> Bool {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased()
        else {
            return false
        }
        if scheme == "https" {
            return url.host != nil
        }
        // 允许 Mac VM Snapshot E 本地闭环升级测试使用 localhost / 127.0.0.1 HTTP Appcast 服务
        if scheme == "http", let host = url.host?.lowercased() {
            return host == "localhost" || host == "127.0.0.1"
        }
        return false
    }

    #if canImport(Sparkle) && !MAS_SANDBOX
    @MainActor private var updaterController: SPUStandardUpdaterController?

    @MainActor
    private func ensureUpdaterController() -> SPUStandardUpdaterController {
        if let updaterController {
            return updaterController
        }
        let shouldStart = isUpdaterConfiguredAndReady
        let created = SPUStandardUpdaterController(
            startingUpdater: shouldStart,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.updaterController = created
        return created
    }
    #endif

    public init() {}

    @MainActor
    public var configuredFeedURLString: String? {
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
    }

    @MainActor
    public var isUpdaterConfiguredAndReady: Bool {
        #if canImport(Sparkle) && !MAS_SANDBOX
        let pubKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        return Self.isValidEd25519PublicKey(pubKey) && Self.isValidFeedURL(configuredFeedURLString)
        #else
        return false
        #endif
    }

    @MainActor
    public var canCheckForUpdates: Bool {
        #if canImport(Sparkle) && !MAS_SANDBOX
        guard isUpdaterConfiguredAndReady else { return false }
        return ensureUpdaterController().updater.canCheckForUpdates
        #else
        return false
        #endif
    }

    @MainActor
    public var automaticallyChecksForUpdates: Bool {
        get {
            #if canImport(Sparkle) && !MAS_SANDBOX
            guard isUpdaterConfiguredAndReady else { return false }
            return ensureUpdaterController().updater.automaticallyChecksForUpdates
            #else
            return false
            #endif
        }
        set {
            #if canImport(Sparkle) && !MAS_SANDBOX
            guard isUpdaterConfiguredAndReady else { return }
            ensureUpdaterController().updater.automaticallyChecksForUpdates = newValue
            #endif
        }
    }

    @MainActor
    public func checkForUpdates() {
        #if canImport(Sparkle) && !MAS_SANDBOX
        guard isUpdaterConfiguredAndReady else { return }
        ensureUpdaterController().checkForUpdates(nil)
        #endif
    }
}
