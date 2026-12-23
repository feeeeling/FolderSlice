import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

public enum TCCPermissionKind: String, Sendable, CaseIterable {
    case inputMonitoring
    case accessibility
    case automationFinder

    public var displayName: String {
        switch self {
        case .inputMonitoring:
            "输入监听 (Input Monitoring)"
        case .accessibility:
            "辅助功能 (Accessibility)"
        case .automationFinder:
            "Finder 自动化 (Automation)"
        }
    }
}

public enum PermissionAuthorizationStatus: String, Sendable, Equatable {
    case granted
    case denied
    case notDetermined
    case revokedAtRuntime
}

public enum PermissionError: Error, Sendable, Equatable {
    case bookmarkCreationFailed(URL)
    case bookmarkResolutionFailed(UUID)
    case bookmarkStaleRequiresRelink(UUID)
    case securityScopeAccessDenied(URL)
}

public enum SystemPrivacyPane: String, Sendable, CaseIterable {
    case inputMonitoring
    case accessibility
    case filesAndFolders
    case automation
    case fullDiskAccess

    public var deepLinkURL: URL {
        let uri: String = switch self {
        case .inputMonitoring:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        case .accessibility:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .filesAndFolders:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        case .automation:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        case .fullDiskAccess:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        }
        return URL(string: uri)!
    }

    public static var generalPrivacyFallbackURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!
    }

    public static func pane(for permission: TCCPermissionKind) -> SystemPrivacyPane {
        switch permission {
        case .inputMonitoring: .inputMonitoring
        case .accessibility: .accessibility
        case .automationFinder: .automation
        }
    }
}

/// 抽象系统底层 TCC C API，支持在单元测试中确定性模拟 Snapshot A / B / C 状态切换。
public protocol PermissionProbing: Sendable {
    func preflightInputMonitoring() -> Bool
    func requestInputMonitoring() -> Bool
    func preflightAccessibility() -> Bool
    func requestAccessibility() -> Bool
    func preflightFinderAutomation() -> PermissionAuthorizationStatus
    func requestFinderAutomation() -> PermissionAuthorizationStatus
    @MainActor func openURL(_ url: URL) -> Bool
}

public struct LivePermissionProber: PermissionProbing {
    public init() {}

    public func preflightInputMonitoring() -> Bool {
        #if MAS_SANDBOX
        return false
        #else
        return CGPreflightListenEventAccess()
        #endif
    }

    public func requestInputMonitoring() -> Bool {
        #if MAS_SANDBOX
        return false
        #else
        return CGRequestListenEventAccess()
        #endif
    }

    public func preflightAccessibility() -> Bool {
        #if MAS_SANDBOX
        return false
        #else
        return AXIsProcessTrusted()
        #endif
    }

    public func requestAccessibility() -> Bool {
        #if MAS_SANDBOX
        return false
        #else
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        return AXIsProcessTrustedWithOptions(options)
        #endif
    }

    public func preflightFinderAutomation() -> PermissionAuthorizationStatus {
        #if MAS_SANDBOX
        return .denied
        #else
        return queryFinderAutomation(askUserIfNeeded: false)
        #endif
    }

    public func requestFinderAutomation() -> PermissionAuthorizationStatus {
        #if MAS_SANDBOX
        return .denied
        #else
        return queryFinderAutomation(askUserIfNeeded: true)
        #endif
    }

    @MainActor
    public func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    #if !MAS_SANDBOX
    private func queryFinderAutomation(askUserIfNeeded: Bool) -> PermissionAuthorizationStatus {
        var targetDesc = AEAddressDesc()
        let finderBundleID = "com.apple.finder"
        let status = finderBundleID.utf8CString.withUnsafeBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return OSStatus(paramErr) }
            let createErr = AECreateDesc(DescType(typeApplicationBundleID), base, buffer.count - 1, &targetDesc)
            guard createErr == noErr else { return OSStatus(createErr) }
            defer { AEDisposeDesc(&targetDesc) }
            return AEDeterminePermissionToAutomateTarget(&targetDesc, typeWildCard, typeWildCard, askUserIfNeeded)
        }

        switch Int(status) {
        case Int(noErr):
            return .granted
        case Int(errAEEventNotPermitted):
            return .denied
        case Int(errAEEventWouldRequireUserConsent), Int(procNotFound):
            return .notDetermined
        default:
            return .notDetermined
        }
    }
    #endif
}

public protocol SystemPermissionsManaging: Sendable {
    func status(for permission: TCCPermissionKind) async -> PermissionAuthorizationStatus
    func requestPermission(_ permission: TCCPermissionKind) async -> PermissionAuthorizationStatus
    func createBookmark(for url: URL) throws -> Data
    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool)
    func openSystemSettingsPane(for permission: TCCPermissionKind) async
    var permissionChanges: AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)> { get }
}

public final class SystemPermissionsManager: SystemPermissionsManaging, @unchecked Sendable {
    private struct MutableState {
        var lastKnownStatuses: [TCCPermissionKind: PermissionAuthorizationStatus] = [:]
        var hasEverPrompted: Set<TCCPermissionKind> = []
        var activeSecurityScopes: [URL: Int] = [:]
        var continuations: [UUID: AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)>.Continuation] = [:]
        var pollingTasks: [TCCPermissionKind: Task<Void, Never>] = [:]
    }

    private let logger = Logger(subsystem: "com.folderslice.app", category: "SystemPermissionsKit")
    private let prober: any PermissionProbing
    private let stateLock = OSAllocatedUnfairLock(initialState: MutableState())

    /// 供自动化测试模拟 App Sandbox 下未获 Powerbox 令牌时 `bookmarkData(options: [.withSecurityScope])` 被拒绝的场景。
    public var bookmarkCreatorOverride: (@Sendable (URL) throws -> Data)?
    /// 供自动化测试无模态验证 `NSOpenPanel` Powerbox 回退授权流程。
    @MainActor public var directoryOpenPanelOverride: (@MainActor (String, String, URL?) -> [URL])?
    /// 供自动化测试无模态验证置顶文件/目录一键重定位 `NSOpenPanel` 预定位路径与回退授权流程。
    @MainActor public var itemOpenPanelOverride: (@MainActor (String, String, URL?) -> URL?)?

    public init(prober: any PermissionProbing = LivePermissionProber()) {
        self.prober = prober
    }

    deinit {
        stopAllBoundedWatches()
        stopAllSecurityScopes()
    }

    public var permissionChanges: AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            stateLock.withLock { state in
                state.continuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.stateLock.withLock { state in
                    _ = state.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    public func status(for permission: TCCPermissionKind) async -> PermissionAuthorizationStatus {
        let computed = evaluateCurrentStatus(for: permission)
        recordAndBroadcastIfChanged(permission: permission, newStatus: computed)
        return computed
    }

    public func refreshAllStatuses() async -> [TCCPermissionKind: PermissionAuthorizationStatus] {
        var result: [TCCPermissionKind: PermissionAuthorizationStatus] = [:]
        for kind in TCCPermissionKind.allCases {
            result[kind] = await status(for: kind)
        }
        return result
    }

    public func requestPermission(_ permission: TCCPermissionKind) async -> PermissionAuthorizationStatus {
        stateLock.withLock { state in
            _ = state.hasEverPrompted.insert(permission)
        }

        let newStatus: PermissionAuthorizationStatus
        switch permission {
        case .inputMonitoring:
            let granted = prober.requestInputMonitoring()
            newStatus = granted ? .granted : .denied
            if !granted {
                await openSystemSettingsPane(for: .inputMonitoring)
            }
        case .accessibility:
            let granted = prober.requestAccessibility()
            newStatus = granted ? .granted : .denied
            if !granted {
                startBoundedAuthorizationWatch(for: .accessibility)
            }
        case .automationFinder:
            newStatus = prober.requestFinderAutomation()
        }

        recordAndBroadcastIfChanged(permission: permission, newStatus: newStatus)
        return newStatus
    }

    /// 当运行期收到 kCGEventTapDisabledByUserInput 且探针确认已被撤权时由 TriggerEngine / AppCore 标记。
    public func markRuntimeRevocationIfDenied(for permission: TCCPermissionKind) -> PermissionAuthorizationStatus {
        let current = evaluateCurrentStatus(for: permission)
        guard current != .granted else {
            recordAndBroadcastIfChanged(permission: permission, newStatus: .granted)
            return .granted
        }
        recordAndBroadcastIfChanged(permission: permission, newStatus: .revokedAtRuntime)
        return .revokedAtRuntime
    }

    public func openSystemSettingsPane(for permission: TCCPermissionKind) async {
        let pane = SystemPrivacyPane.pane(for: permission)
        await openPrivacyPane(pane)
        startBoundedAuthorizationWatch(for: permission)
    }

    public func openPrivacyPane(_ pane: SystemPrivacyPane) async {
        let openedPrimary = await prober.openURL(pane.deepLinkURL)
        if !openedPrimary {
            logger.warning("Primary privacy deep link failed for \(pane.rawValue, privacy: .public); opening fallback pane")
            _ = await prober.openURL(SystemPrivacyPane.generalPrivacyFallbackURL)
        }
    }

    // MARK: - Bounded Observation Polling (Max 120s @ 1.5s, Zero Steady-State CPU)

    public func startBoundedAuthorizationWatch(
        for permission: TCCPermissionKind,
        maxDurationSeconds: TimeInterval = 120.0,
        intervalMilliseconds: Int = 1500
    ) {
        let task = Task { [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now + .milliseconds(Int(maxDurationSeconds * 1000))
            while !Task.isCancelled && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(intervalMilliseconds))
                if Task.isCancelled { break }
                let latest = await self.status(for: permission)
                if latest == .granted {
                    break
                }
            }
            self.stateLock.withLock { state in
                _ = state.pollingTasks.removeValue(forKey: permission)
            }
        }

        stateLock.withLock { state in
            state.pollingTasks[permission]?.cancel()
            state.pollingTasks[permission] = task
        }
    }

    public func stopAllBoundedWatches() {
        let tasks = stateLock.withLock { state -> [Task<Void, Never>] in
            let active = Array(state.pollingTasks.values)
            state.pollingTasks.removeAll()
            return active
        }
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Security-Scoped Bookmarks & Access Lifecycle

    public func createBookmark(for url: URL) throws -> Data {
        let standardized = url.standardizedFileURL
        if let bookmarkCreatorOverride {
            return try bookmarkCreatorOverride(standardized)
        }
        do {
            return try standardized.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            let nsErr = error as NSError
            logger.error(
                "Failed to create security-scoped bookmark for \(standardized.path, privacy: .private) (domain=\(nsErr.domain, privacy: .public) code=\(nsErr.code, privacy: .public)): \(error.localizedDescription, privacy: .private)"
            )
            throw PermissionError.bookmarkCreationFailed(standardized)
        }
    }

    public func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let resolved = try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return (resolved.standardizedFileURL, isStale)
    }

    public func resolveBookmark(_ data: Data, bookmarkID: UUID) throws -> (url: URL, isStale: Bool) {
        do {
            return try resolveBookmark(data)
        } catch {
            throw PermissionError.bookmarkResolutionFailed(bookmarkID)
        }
    }

    @discardableResult
    public func beginAccessingSecurityScope(for url: URL) -> Bool {
        let key = url.standardizedFileURL
        return stateLock.withLock { state in
            if let existingCount = state.activeSecurityScopes[key], existingCount > 0 {
                state.activeSecurityScopes[key] = existingCount + 1
                return true
            }
            let started = key.startAccessingSecurityScopedResource()
            if started {
                state.activeSecurityScopes[key] = 1
            }
            return started
        }
    }

    public func endAccessingSecurityScope(for url: URL) {
        let key = url.standardizedFileURL
        stateLock.withLock { state in
            guard let existingCount = state.activeSecurityScopes[key] else { return }
            if existingCount <= 1 {
                state.activeSecurityScopes.removeValue(forKey: key)
                key.stopAccessingSecurityScopedResource()
            } else {
                state.activeSecurityScopes[key] = existingCount - 1
            }
        }
    }

    public func stopAllSecurityScopes() {
        let urls = stateLock.withLock { state -> [URL] in
            let keys = Array(state.activeSecurityScopes.keys)
            state.activeSecurityScopes.removeAll()
            return keys
        }
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    public var activeSecurityScopedURLCount: Int {
        stateLock.withLock { $0.activeSecurityScopes.count }
    }

    /// 在用户通过 NSOpenPanel 刚选中目录后立即执行一次轻量读取，使系统 Files & Folders TCC 弹窗在因果时间上紧贴添加动作。
    public func probeImmediateDirectoryReadAccess(_ url: URL) -> Bool {
        let accessed = beginAccessingSecurityScope(for: url)
        defer {
            if accessed {
                endAccessingSecurityScope(for: url)
            }
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            return true
        } catch {
            let nsErr = error as NSError
            logger.warning(
                "Directory access probe failed for \(url.path, privacy: .private) (domain=\(nsErr.domain, privacy: .public) code=\(nsErr.code, privacy: .public)): \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }

    @MainActor
    public func presentDirectoryOpenPanel(
        title: String = "选择要加入「文件夹夹」的目录",
        prompt: String = "添加文件夹",
        initialDirectoryURL: URL? = nil
    ) -> [URL] {
        if let directoryOpenPanelOverride {
            return directoryOpenPanelOverride(title, prompt, initialDirectoryURL).map(\.standardizedFileURL)
        }
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.resolvesAliases = true
        if let initialDirectoryURL {
            panel.directoryURL = initialDirectoryURL
        }

        let response = panel.runModal()
        guard response == .OK else { return [] }
        return panel.urls.map(\.standardizedFileURL)
    }

    @MainActor
    public func presentSingleItemOpenPanel(
        title: String,
        prompt: String,
        initialDirectoryURL: URL? = nil
    ) -> URL? {
        if let itemOpenPanelOverride {
            return itemOpenPanelOverride(title, prompt, initialDirectoryURL)?.standardizedFileURL
        }
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        if let initialDirectoryURL {
            panel.directoryURL = initialDirectoryURL
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.standardizedFileURL
    }

    @MainActor
    public func presentApplicationBundleOpenPanel(
        title: String = "选择要加入边缘免打扰名单的应用 (.app)",
        prompt: String = "添加免打扰应用"
    ) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        let response = panel.runModal()
        guard response == .OK else { return [] }
        return panel.urls.map(\.standardizedFileURL)
    }

    // MARK: - Private Evaluation

    private func evaluateCurrentStatus(for permission: TCCPermissionKind) -> PermissionAuthorizationStatus {
        let (previousStatus, hasPrompted) = stateLock.withLock { state in
            (state.lastKnownStatuses[permission], state.hasEverPrompted.contains(permission))
        }

        switch permission {
        case .inputMonitoring:
            if prober.preflightInputMonitoring() {
                return .granted
            }
            if previousStatus == .granted || previousStatus == .revokedAtRuntime {
                return .revokedAtRuntime
            }
            return hasPrompted ? .denied : .notDetermined

        case .accessibility:
            if prober.preflightAccessibility() {
                return .granted
            }
            if previousStatus == .granted || previousStatus == .revokedAtRuntime {
                return .revokedAtRuntime
            }
            return hasPrompted ? .denied : .notDetermined

        case .automationFinder:
            let probed = prober.preflightFinderAutomation()
            if probed != .granted && (previousStatus == .granted || previousStatus == .revokedAtRuntime) {
                return .revokedAtRuntime
            }
            return probed
        }
    }

    private func recordAndBroadcastIfChanged(
        permission: TCCPermissionKind,
        newStatus: PermissionAuthorizationStatus
    ) {
        let continuationsToNotify = stateLock.withLock { state -> [AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)>.Continuation] in
            let oldStatus = state.lastKnownStatuses[permission]
            state.lastKnownStatuses[permission] = newStatus
            guard oldStatus != newStatus else { return [] }
            return Array(state.continuations.values)
        }

        for continuation in continuationsToNotify {
            continuation.yield((permission, newStatus))
        }
    }
}
