import AppKit
import CoreGraphics
import CreatorToolsKit
import Darwin.Mach
import DragDropKit
import FileIndexEngine
import Foundation
import Observation
import os
import PanelWindowKit
import PreviewEngine
import ServiceManagement
import StorageSettingsKit
import SystemPermissionsKit
import TriggerEngine
import UniformTypeIdentifiers

/// Phase 3 F-22 性能深调与内存足迹采样器（读取 Mach 内核 `task_vm_info.phys_footprint` 真实物理常驻内存）。
public enum RuntimePerformanceMonitor {
    public static func currentPhysicalFootprintBytes() -> UInt64 {
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS && vmInfo.phys_footprint > 0 {
            return UInt64(vmInfo.phys_footprint)
        }

        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<natural_t>.stride)
        let basicKr: kern_return_t = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        return (basicKr == KERN_SUCCESS) ? UInt64(basicInfo.resident_size) : 0
    }

    public static func currentPhysicalFootprintMB() -> Double {
        Double(currentPhysicalFootprintBytes()) / (1024.0 * 1024.0)
    }
}

public enum AppLifecycleState: Sendable, Equatable {
    case launching
    case runningIdle
    case panelVisible(triggerSource: TriggerSource)
    case settingsPresented
    case shuttingDown
}

public enum GroupSwitchReason: Sendable, Equatable {
    case userManualSelect
    case groupManagement
    case appContextAutoSwitch(bundleID: String)
    case quickJumpSelect
}

public protocol AppUpdateCoordinating: Sendable {
    @MainActor var canCheckForUpdates: Bool { get }
    @MainActor var automaticallyChecksForUpdates: Bool { get set }
    @MainActor var isUpdaterConfiguredAndReady: Bool { get }
    @MainActor var configuredFeedURLString: String? { get }
    @MainActor var appVersionSummary: String { get }
    @MainActor func checkForUpdates()
}

public extension AppUpdateCoordinating {
    @MainActor var automaticallyChecksForUpdates: Bool {
        get { false }
        set {}
    }
    @MainActor var isUpdaterConfiguredAndReady: Bool { canCheckForUpdates }
    @MainActor var configuredFeedURLString: String? {
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
    }
    @MainActor var appVersionSummary: String {
        let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1000"
        return "v\(ver) (Build \(build))"
    }
}

public struct NoOpAppUpdateCoordinator: AppUpdateCoordinating {
    public init() {}
    @MainActor public var canCheckForUpdates: Bool { false }
    @MainActor public func checkForUpdates() {}
}

public enum AppCoreError: Error, Sendable, Equatable {
    case duplicateInstanceTerminated
    case loginItemRegistrationFailed(String)
    case storageBootstrapFailed(StorageError)
}

@MainActor
public protocol AppCoordinating: AnyObject {
    var lifecycleState: AppLifecycleState { get }
    var activeGroupID: UUID? { get }
    func bootstrap() async throws
    func handleTrigger(_ event: TriggerEvent) async
    func switchActiveGroup(to groupID: UUID, reason: GroupSwitchReason) async
    func setLaunchAtLogin(_ enabled: Bool) throws
}

@MainActor
@Observable
public final class AppCoordinator: AppCoordinating {
    private let logger = Logger(subsystem: "com.folderslice.app", category: "AppCore")

    public let storageManager: AtomicJSONStorageManager
    public let uiPreferences: UIPreferencesStore
    public let permissionsManager: SystemPermissionsManager
    public let triggerEngine: TriggerEngine
    public let fileIndexEngine: FileIndexEngine
    public let previewEngine: PreviewEngine
    public let panelController: PanelWindowController
    public let statusBarController: StatusBarController
    public let settingsWindowController: SettingsWindowController
    public let updateCoordinator: any AppUpdateCoordinating

    /// Phase 3 F-21 / F-22 按需懒加载 CreatorToolsExecutor：未触发创作者工具前零实例化开销，保障冷启动 < 400ms 与空闲内存 < 60MB。
    @ObservationIgnored private var _lazyCreatorToolsExecutor: CreatorToolsExecutor?
    @ObservationIgnored private let creatorToolsFactory: @Sendable () -> CreatorToolsExecutor
    public private(set) var isCreatorToolsLoaded: Bool = false
    public var creatorToolsExecutor: CreatorToolsExecutor {
        if let existing = _lazyCreatorToolsExecutor {
            return existing
        }
        let created = creatorToolsFactory()
        _lazyCreatorToolsExecutor = created
        isCreatorToolsLoaded = true
        return created
    }

    public private(set) var lifecycleState: AppLifecycleState = .launching
    public private(set) var activeGroupID: UUID?
    public private(set) var snapshot: AppStorageSnapshot = .makeDefault()
    public private(set) var inputMonitoringStatus: PermissionAuthorizationStatus = .notDetermined
    public private(set) var accessibilityStatus: PermissionAuthorizationStatus = .notDetermined
    public private(set) var triggerDiagnostics = TriggerRuntimeDiagnostics()
    public private(set) var isReadOnlyFutureSchemaMode: Bool = false
    public private(set) var isShowingFirstLaunchOnboarding: Bool = false
    public private(set) var didHandleServiceDuringBootstrap: Bool = false
    public private(set) var cachedThumbnailDiskBytes: Int64 = 0
    public private(set) var availableBackupURLs: [URL] = []
    public private(set) var languageRevision: UInt64 = L10n.revision
    /// 当前正在执行中的异步 UI 变更/I/O 任务数（用于 `shutdown()` 确定性取消及集成测试无竞态完成等待）。
    public private(set) var activeBackgroundMutationCount: Int = 0
    public var isIdleForTesting: Bool {
        activeBackgroundMutationCount == 0 && !panelModel.isLoadingDirectory
    }
    /// Phase 4 F-26：可注入文件剪贴板（生产环境默认 `.general`，单元测试可绑定独立隔离 `NSPasteboard` 避免污染宿主系统剪贴板）。
    public var fileClipboardPasteboard: NSPasteboard = .general

    private var activeGeneration: UInt64 = 0
    private var trackedUIActionTasks: [UUID: Task<Void, Never>] = [:]
    private var isSettingsWindowPresented: Bool = false
    private var isRelaunchingApplication: Bool = false
    private var lastVisibleTriggerSource: TriggerSource = .statusBarClick
    private var currentHotKeyPressOpenedPanel: Bool = false
    private var pendingHoldToPeekDismissAfterDrag: Bool = false
    private var manualGroupLockUntil: ContinuousClock.Instant?
    private var manualOverrideDuringCurrentPanelSession: Bool = false
    private var currentDirectoryLoadTask: Task<Void, Never>?
    private var activeCreatorToolTask: Task<Void, Never>?
    private var appContextDebounceTask: Task<Void, Never>?
    private var triggerStreamTask: Task<Void, Never>?
    private var permissionStreamTask: Task<Void, Never>?
    private var indexChangesTask: Task<Void, Never>?
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    private var workspaceActivateObserver: NSObjectProtocol?
    private var workspaceActiveSpaceObserver: NSObjectProtocol?
    private var appDidBecomeActiveObserver: NSObjectProtocol?
    private var languageDidChangeObserver: NSObjectProtocol?
    private var pendingPreBootstrapServiceRequests: [(action: SystemServiceActionKind, payload: ExtractedSystemServicePayload)] = []

    public var panelModel: PanelPresentationModel {
        panelController.model
    }

    public var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public init(
        storageManager: AtomicJSONStorageManager = AtomicJSONStorageManager(),
        uiPreferences: UIPreferencesStore = UIPreferencesStore(),
        permissionsManager: SystemPermissionsManager = SystemPermissionsManager(),
        triggerEngine: TriggerEngine? = nil,
        fileIndexEngine: FileIndexEngine = FileIndexEngine(),
        previewEngine: PreviewEngine = PreviewEngine(),
        creatorToolsExecutor: CreatorToolsExecutor? = nil,
        panelController: PanelWindowController? = nil,
        statusBarController: StatusBarController = StatusBarController(),
        settingsWindowController: SettingsWindowController = SettingsWindowController(),
        updateCoordinator: any AppUpdateCoordinating = NoOpAppUpdateCoordinator()
    ) {
        self.storageManager = storageManager
        self.uiPreferences = uiPreferences
        self.permissionsManager = permissionsManager
        self.triggerEngine = triggerEngine ?? TriggerEngine(permissionsManager: permissionsManager)
        self.fileIndexEngine = fileIndexEngine
        self.previewEngine = previewEngine
        self._lazyCreatorToolsExecutor = creatorToolsExecutor
        self.isCreatorToolsLoaded = (creatorToolsExecutor != nil)
        self.creatorToolsFactory = { CreatorToolsExecutor() }
        self.panelController = panelController ?? PanelWindowController(previewEngine: previewEngine)
        self.statusBarController = statusBarController
        self.settingsWindowController = settingsWindowController
        self.updateCoordinator = updateCoordinator

        let idxEngine = self.fileIndexEngine
        self.panelController.folderSummaryProvider = { folderURL in
            await idxEngine.shallowFolderSummary(for: folderURL, maxPreviewItems: 20)
        }

        wirePanelAndStatusBarActions()
    }

    public func bootstrap() async throws {
        lifecycleState = .launching

        // 1. 加载原子 JSON 配置快照 (支持损坏自动从 backups/ 回滚；高版本 Schema 降级进入只读安全默认模式)
        isReadOnlyFutureSchemaMode = false
        do {
            let loaded = try await storageManager.loadSnapshot()
            if loaded.groups.isEmpty {
                snapshot = .makeDefault()
                await persistSnapshotIfWritable()
            } else {
                snapshot = loaded
            }
            if let restoredURL = await storageManager.consumeLastRestoredBackupURL() {
                panelModel.statusBannerMessage = L10n.tr(
                    "已从自动备份恢复配置 (\(restoredURL.lastPathComponent))",
                    "Restored configuration from automatic backup (\(restoredURL.lastPathComponent))"
                )
            }
        } catch StorageError.unsupportedFutureSchema(let found, _) {
            isReadOnlyFutureSchemaMode = true
            snapshot = .makeDefault()
            panelModel.statusBannerMessage = L10n.tr(
                "检测到更高版本配置 (v\(found))，已启用只读安全默认模式以保护原数据",
                "Newer config schema (v\(found)) detected — running in read-only safe default mode"
            )
        } catch let storageErr as StorageError {
            throw AppCoreError.storageBootstrapFailed(storageErr)
        }

        activeGroupID = uiPreferences.selectedGroupID ?? snapshot.groups.first?.id
        if snapshot.groups.first(where: { $0.id == activeGroupID }) == nil {
            activeGroupID = snapshot.groups.first?.id
        }

        syncUIPreferencesToPanelModel()
        panelController.autoHideDelayMilliseconds = snapshot.triggerConfig.autoHideDelayMilliseconds

        // 2. 安装菜单栏常驻入口 (LSUIElement 零 TCC 入口)
        statusBarController.install()

        // 3. 恢复所有已持久化的 Security-Scoped Bookmarks（目录来源与分组置顶项）
        await verifyAndRestoreAllBookmarks()

        // 4. 探测当前 TCC 状态并启动触发引擎（Carbon 热键 100% 启动，CGEventTap 按授权状态自适应）
        inputMonitoringStatus = await permissionsManager.status(for: .inputMonitoring)
        accessibilityStatus = await permissionsManager.status(for: .accessibility)

        triggerEngine.onDiagnosticsChanged = { [weak self] diag in
            guard let self else { return }
            self.triggerDiagnostics = diag
            self.syncDiagnosticsToUI()
        }
        triggerEngine.onMainHotKeyReleased = { [weak self] heldMs in
            self?.handleMainHotKeyReleased(heldMilliseconds: heldMs)
        }

        await triggerEngine.applyConfig(snapshot.triggerConfig)
        let frontApp = NSWorkspace.shared.frontmostApplication
        let fullScreenDisplayIDs = DisplayTopology.captureCurrent().captureFullScreenDisplayIDs(for: frontApp)
        triggerEngine.updateSuppressionContext(
            frontmostBundleID: frontApp?.bundleIdentifier,
            fullScreenDisplayIDs: fullScreenDisplayIDs
        )
        _ = await triggerEngine.startListening()
        triggerDiagnostics = triggerEngine.diagnostics

        // 5. 订阅事件流与系统通知
        startBackgroundEventSubscriptions()
        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
        await refreshMaintenanceMetrics()

        reconcileLifecycleState()

        didHandleServiceDuringBootstrap = !pendingPreBootstrapServiceRequests.isEmpty
        if !pendingPreBootstrapServiceRequests.isEmpty {
            let queuedServices = pendingPreBootstrapServiceRequests
            pendingPreBootstrapServiceRequests.removeAll()
            for req in queuedServices {
                _ = await handleExtractedSystemServicePayload(req.payload, action: req.action)
            }
        }

        // 首次启动时温和展示分步式 Onboarding 向导（可随时跳过，绝不阻塞快捷键或菜单栏使用；
        // 仅在用户点击跳过/完成或主动关闭向导窗口时落盘完成标记，确保步骤 2 重启激活 Input Monitoring 后仍能续接步骤 3）
        if !uiPreferences.hasCompletedOnboarding {
            isShowingFirstLaunchOnboarding = true
            presentSettingsWindow()
        }
    }

    public func completeOnboarding() {
        isShowingFirstLaunchOnboarding = false
        uiPreferences.hasCompletedOnboarding = true
    }

    public func shutdown() async {
        lifecycleState = .shuttingDown
        for (_, task) in trackedUIActionTasks {
            task.cancel()
        }
        trackedUIActionTasks.removeAll()
        activeBackgroundMutationCount = 0
        currentDirectoryLoadTask?.cancel()
        activeCreatorToolTask?.cancel()
        activeCreatorToolTask = nil
        if let loadedCreatorTools = _lazyCreatorToolsExecutor {
            await loadedCreatorTools.cancelAllActiveExports()
        }
        appContextDebounceTask?.cancel()
        triggerStreamTask?.cancel()
        permissionStreamTask?.cancel()
        indexChangesTask?.cancel()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivateObserver)
            self.workspaceActivateObserver = nil
        }
        if let workspaceActiveSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActiveSpaceObserver)
            self.workspaceActiveSpaceObserver = nil
        }
        if let appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(appDidBecomeActiveObserver)
            self.appDidBecomeActiveObserver = nil
        }
        if let languageDidChangeObserver {
            NotificationCenter.default.removeObserver(languageDidChangeObserver)
            self.languageDidChangeObserver = nil
        }
        triggerEngine.stopListening()
        await fileIndexEngine.stopAllWatching()
        panelController.quickJumpController.dismiss()
        panelController.multiSlotHandleController.hideAllHandles()
        settingsWindowController.close()
        panelController.hidePanel(animated: false)
        statusBarController.uninstall()
        permissionsManager.stopAllBoundedWatches()
        permissionsManager.stopAllSecurityScopes()
        panelModel.resolvedSourceURLs.removeAll()
        panelModel.resolvedPinnedNodes.removeAll()
    }

    public func handleTrigger(_ event: TriggerEvent) async {
        await recheckPermissionsAndRecoverTapIfNeeded()

        panelModel.triggerBadgeText = if let edge = event.edge {
            "\(event.source.displayLabel) · \(edge.rawValue)"
        } else {
            event.source.displayLabel
        }

        if event.source == .quickJumpRadial {
            if panelController.quickJumpController.isVisible {
                panelController.quickJumpController.dismiss()
            } else {
                panelController.quickJumpController.present(
                    groups: snapshot.groups,
                    activeGroupID: activeGroupID,
                    near: event
                )
            }
            syncDiagnosticsToUI()
            return
        }

        if event.source == .statusBarClick {
            currentHotKeyPressOpenedPanel = false
            pendingHoldToPeekDismissAfterDrag = false
            if panelController.isVisible {
                panelController.hidePanel(animated: true)
                reconcileLifecycleState()
                syncDiagnosticsToUI()
                return
            }
        } else if event.source == .globalHotKey {
            pendingHoldToPeekDismissAfterDrag = false
            switch snapshot.triggerConfig.hotKeyInteractionMode {
            case .toggle, .smartHybrid:
                if panelController.isVisible {
                    currentHotKeyPressOpenedPanel = false
                    panelController.hidePanel(animated: true)
                    reconcileLifecycleState()
                    syncDiagnosticsToUI()
                    return
                }
                currentHotKeyPressOpenedPanel = true
            case .holdToPeek:
                currentHotKeyPressOpenedPanel = true
                if panelController.isVisible {
                    reconcileLifecycleState()
                    syncDiagnosticsToUI()
                    return
                }
            }
        } else {
            currentHotKeyPressOpenedPanel = false
        }

        lastVisibleTriggerSource = event.source
        let preferredDock = activeGroup?.preferredDockMode
            ?? (event.edge.map { .edgeDrawer($0) } ?? .freeFloating)
        panelController.showPanel(near: event, mode: preferredDock)
        reconcileLifecycleState()
        syncDiagnosticsToUI()
    }

    /// Phase 4 F-24：响应主全局热键松开事件（支持 Hold-to-Peek 按住预览松开即收、Smart Hybrid ≥280ms 长按预览，以及跨应用拖拽中途松键防断流延迟收起）。
    public func handleMainHotKeyReleased(heldMilliseconds: Double) {
        let mode = snapshot.triggerConfig.hotKeyInteractionMode
        let shouldDismissOnRelease: Bool = switch mode {
        case .toggle:
            false
        case .holdToPeek:
            true
        case .smartHybrid:
            currentHotKeyPressOpenedPanel && heldMilliseconds >= 280.0
        }
        currentHotKeyPressOpenedPanel = false
        guard shouldDismissOnRelease,
              panelController.isVisible,
              !panelModel.isPinnedToDesktop,
              !panelController.focusMode.isExplicitKeyFocused
        else {
            pendingHoldToPeekDismissAfterDrag = false
            return
        }

        if panelController.dragDropCoordinator.isDraggingSessionActive
            || panelModel.isOutboundDragActive
            || panelModel.isInboundDragHovering
            || panelModel.isAnyFileDragOverPanel
            || panelModel.pendingDropConflict != nil
        {
            pendingHoldToPeekDismissAfterDrag = true
            return
        }

        pendingHoldToPeekDismissAfterDrag = false
        panelController.hidePanel(animated: true)
        reconcileLifecycleState()
        syncDiagnosticsToUI()
    }

    private func drainPendingHoldToPeekDismissIfEligible() {
        guard pendingHoldToPeekDismissAfterDrag else { return }
        guard !panelController.dragDropCoordinator.isDraggingSessionActive,
              !panelModel.isOutboundDragActive,
              !panelModel.isInboundDragHovering,
              !panelModel.isAnyFileDragOverPanel,
              panelModel.pendingDropConflict == nil
        else {
            return
        }
        pendingHoldToPeekDismissAfterDrag = false
        if panelController.isVisible
            && !panelModel.isPinnedToDesktop
            && !panelController.focusMode.isExplicitKeyFocused
        {
            panelController.hidePanel(animated: true)
            reconcileLifecycleState()
            syncDiagnosticsToUI()
        }
    }

    public func togglePanelFromStatusBar() async {
        let cursor = NSEvent.mouseLocation
        let currentTopology = DisplayTopology.captureCurrent()
        let quartzCursor = currentTopology.appKitToQuartz(cursor)
        let displayID = currentTopology.display(containingQuartzPoint: quartzCursor)?.displayID ?? CGMainDisplayID()
        let event = TriggerEvent(
            source: .statusBarClick,
            edge: nil,
            screenDisplayID: displayID,
            appKitCursorPoint: cursor
        )
        await handleTrigger(event)
    }

    public func switchActiveGroup(to groupID: UUID, reason: GroupSwitchReason) async {
        guard let targetGroup = snapshot.groups.first(where: { $0.id == groupID }) else { return }
        switch reason {
        case .userManualSelect:
            let lockSeconds = max(5, snapshot.triggerConfig.manualGroupOverrideLockSeconds)
            manualGroupLockUntil = ContinuousClock.now + .seconds(lockSeconds)
            if panelController.isVisible {
                manualOverrideDuringCurrentPanelSession = true
            }
            panelModel.lastContextSwitchAppName = nil
        case .quickJumpSelect:
            let lockSeconds = max(5, snapshot.triggerConfig.manualGroupOverrideLockSeconds)
            manualGroupLockUntil = ContinuousClock.now + .seconds(lockSeconds)
            manualOverrideDuringCurrentPanelSession = true
            panelModel.lastContextSwitchAppName = nil
        case .groupManagement:
            panelModel.lastContextSwitchAppName = nil
        case .appContextAutoSwitch(let bundleID):
            if panelModel.isManualGroupLocked || manualOverrideDuringCurrentPanelSession {
                return
            }
            if let lockUntil = manualGroupLockUntil, ContinuousClock.now < lockUntil {
                return
            }
            let matchedAppName = snapshot.appContextRules
                .first(where: { $0.isEnabled && $0.targetBundleID == bundleID && $0.targetGroupID == groupID })?
                .targetAppName ?? bundleID
            panelModel.lastContextSwitchAppName = matchedAppName
            if activeGroupID != groupID {
                panelModel.statusBannerMessage = L10n.tr(
                    "已随前景应用「\(matchedAppName)」自动切至「\(targetGroup.name)」",
                    "Auto-switched to “\(targetGroup.name)” for frontmost app “\(matchedAppName)”"
                )
            }
        }

        guard activeGroupID != groupID || panelModel.activeGroup?.id != groupID else {
            syncSnapshotToPanelModel()
            return
        }

        activeGroupID = groupID
        uiPreferences.selectedGroupID = groupID
        panelModel.currentSubfolderURL = nil
        panelModel.renamingNodeID = nil
        panelModel.selectedFileExtensions.removeAll()
        panelModel.selectedSourceID = targetGroup.sources.first?.id
        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
    }

    public func setLaunchAtLogin(_ enabled: Bool) throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            throw AppCoreError.loginItemRegistrationFailed(error.localizedDescription)
        }
    }

    // MARK: - Group CRUD (Phase 1 F-07)

    @discardableResult
    public func createGroup(name: String, symbolName: String = "folder.fill") async -> FolderGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty
            ? L10n.tr("分组 \(snapshot.groups.count + 1)", "Group \(snapshot.groups.count + 1)")
            : trimmed
        let newGroup = FolderGroup(
            name: finalName,
            symbolName: symbolName,
            sortOrder: snapshot.groups.count,
            sources: [],
            pinnedItems: [],
            preferredViewMode: panelModel.viewMode,
            preferredDockMode: .edgeDrawer(.right)
        )
        snapshot.groups.append(newGroup)
        await persistSnapshotIfWritable()
        await switchActiveGroup(to: newGroup.id, reason: .groupManagement)
        return newGroup
    }

    public func renameGroup(groupID: UUID, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = snapshot.groups.firstIndex(where: { $0.id == groupID })
        else {
            return
        }
        snapshot.groups[idx].name = trimmed
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
    }

    public func setGroupSymbol(groupID: UUID, symbolName: String) async {
        let trimmed = symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = snapshot.groups.firstIndex(where: { $0.id == groupID })
        else {
            return
        }
        snapshot.groups[idx].symbolName = trimmed
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
    }

    public func moveGroup(groupID: UUID, offset: Int) async {
        guard offset != 0,
              let currentIdx = snapshot.groups.firstIndex(where: { $0.id == groupID })
        else {
            return
        }
        let targetIdx = max(0, min(snapshot.groups.count - 1, currentIdx + offset))
        guard targetIdx != currentIdx else { return }
        let moved = snapshot.groups.remove(at: currentIdx)
        snapshot.groups.insert(moved, at: targetIdx)
        for i in snapshot.groups.indices {
            snapshot.groups[i].sortOrder = i
        }
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
    }

    public func deleteGroup(groupID: UUID) async {
        guard snapshot.groups.count > 1,
              let idx = snapshot.groups.firstIndex(where: { $0.id == groupID })
        else {
            return
        }
        let removedGroup = snapshot.groups.remove(at: idx)
        for source in removedGroup.sources {
            if let existingURL = panelModel.resolvedSourceURLs.removeValue(forKey: source.id) {
                permissionsManager.endAccessingSecurityScope(for: existingURL)
                let stillUsed = panelModel.resolvedSourceURLs.values.contains { $0.standardizedFileURL == existingURL.standardizedFileURL }
                if !stillUsed {
                    await fileIndexEngine.stopWatching(urls: [existingURL])
                }
            }
            panelModel.brokenSourceReasons.removeValue(forKey: source.id)
        }
        for pin in removedGroup.pinnedItems {
            if let pinNode = panelModel.resolvedPinnedNodes.removeValue(forKey: pin.id) {
                permissionsManager.endAccessingSecurityScope(for: pinNode.url)
            }
            panelModel.brokenPinnedReasons.removeValue(forKey: pin.id)
        }

        if activeGroupID == groupID {
            activeGroupID = snapshot.groups.first?.id
            uiPreferences.selectedGroupID = activeGroupID
            panelModel.currentSubfolderURL = nil
            panelModel.selectedSourceID = activeGroup?.sources.first?.id
        }
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
    }

    // MARK: - Subfolder Navigation & File Opening

    public func enterSubfolder(_ folderURL: URL) async {
        let standardized = folderURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else {
            return
        }
        // 严禁进入 .fcpbundle / .app / .xcodeproj 等 macOS 原子封装包内部目录（TC-PREV-13：零误展开、零写入破坏风险）
        let isPkg = FileIndexEngine.isKnownPackageExtension(standardized.pathExtension)
            || ((try? standardized.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
        guard !isPkg else {
            panelModel.statusBannerMessage = L10n.tr(
                "「\(standardized.lastPathComponent)」为受保护原子包，请按 Space 使用只读包检视器查看",
                "“\(standardized.lastPathComponent)” is a protected package bundle — press Space for read-only inspection"
            )
            return
        }
        panelModel.currentSubfolderURL = standardized
        panelModel.renamingNodeID = nil
        panelModel.selectedNodeID = nil
        await reloadActiveSourceDirectory()
    }

    public func navigateToBreadcrumbURL(_ targetURL: URL?) async {
        if let targetURL,
           let source = panelModel.activeSource,
           let rootURL = panelModel.resolvedSourceURLs[source.id]?.standardizedFileURL,
           targetURL.standardizedFileURL == rootURL
        {
            panelModel.currentSubfolderURL = nil
        } else {
            panelModel.currentSubfolderURL = targetURL?.standardizedFileURL
        }
        panelModel.renamingNodeID = nil
        panelModel.selectedNodeID = nil
        await reloadActiveSourceDirectory()
    }

    public func navigateUpParentFolder() async {
        guard let currentSub = panelModel.currentSubfolderURL?.standardizedFileURL,
              let source = panelModel.activeSource,
              let rootURL = panelModel.resolvedSourceURLs[source.id]?.standardizedFileURL
        else {
            return
        }
        let parent = currentSub.deletingLastPathComponent().standardizedFileURL
        if parent == rootURL || !parent.path.hasPrefix(rootURL.path) {
            panelModel.currentSubfolderURL = nil
        } else {
            panelModel.currentSubfolderURL = parent
        }
        panelModel.renamingNodeID = nil
        panelModel.selectedNodeID = nil
        await reloadActiveSourceDirectory()
    }

    public func openNode(_ node: FileNode) async {
        if node.isDirectory && !node.isPackage {
            await enterSubfolder(node.url)
        } else {
            NSWorkspace.shared.open(node.url)
        }
    }

    // MARK: - Pinned Items CRUD & Bookmark Persistence (Phase 1 F-07)

    public func togglePinNode(_ node: FileNode) async {
        guard let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }) else { return }
        let standardized = node.url.standardizedFileURL

        if let existingIdx = snapshot.groups[gIdx].pinnedItems.firstIndex(where: { item in
            let resolvedPath = panelModel.resolvedPinnedNodes[item.id]?.url.standardizedFileURL.path ?? item.bookmark.lastKnownPath
            return URL(fileURLWithPath: resolvedPath).standardizedFileURL == standardized
        }) {
            let removed = snapshot.groups[gIdx].pinnedItems.remove(at: existingIdx)
            if let removedNode = panelModel.resolvedPinnedNodes.removeValue(forKey: removed.id) {
                permissionsManager.endAccessingSecurityScope(for: removedNode.url)
            }
            panelModel.brokenPinnedReasons.removeValue(forKey: removed.id)
            panelModel.statusBannerMessage = L10n.tr("已取消置顶「\(node.name)」", "Unpinned “\(node.name)”")
        } else {
            guard let bookmarkData = try? permissionsManager.createBookmark(for: standardized) else {
                panelModel.statusBannerMessage = L10n.tr("无法创建置顶项安全书签", "Unable to create security-scoped bookmark for pinned item")
                return
            }
            _ = permissionsManager.beginAccessingSecurityScope(for: standardized)
            let record = BookmarkRecord(
                bookmarkData: bookmarkData,
                lastKnownPath: standardized.path,
                lastVerifiedAt: Date(),
                isStale: false
            )
            let pinned = PinnedItem(
                groupID: snapshot.groups[gIdx].id,
                bookmark: record,
                customLabel: node.name,
                sortOrder: snapshot.groups[gIdx].pinnedItems.count
            )
            snapshot.groups[gIdx].pinnedItems.append(pinned)
            panelModel.resolvedPinnedNodes[pinned.id] = node
            panelModel.brokenPinnedReasons.removeValue(forKey: pinned.id)
            panelModel.statusBannerMessage = L10n.tr("已置顶「\(node.name)」", "Pinned “\(node.name)”")
        }

        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
    }

    @discardableResult
    public func pinURLs(_ urls: [URL]) async -> Int {
        guard let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }) else { return 0 }
        var addedCount = 0
        for rawURL in urls {
            let standardized = rawURL.standardizedFileURL
            guard FileManager.default.fileExists(atPath: standardized.path) else { continue }
            let alreadyPinned = snapshot.groups[gIdx].pinnedItems.contains { item in
                let resolvedPath = panelModel.resolvedPinnedNodes[item.id]?.url.standardizedFileURL.path
                    ?? item.bookmark.lastKnownPath
                return URL(fileURLWithPath: resolvedPath).standardizedFileURL == standardized
            }
            guard !alreadyPinned,
                  let bookmarkData = try? permissionsManager.createBookmark(for: standardized)
            else {
                continue
            }
            _ = permissionsManager.beginAccessingSecurityScope(for: standardized)
            let record = BookmarkRecord(
                bookmarkData: bookmarkData,
                lastKnownPath: standardized.path,
                lastVerifiedAt: Date(),
                isStale: false
            )
            let node = Self.buildLightweightNode(for: standardized)
            let pinned = PinnedItem(
                groupID: snapshot.groups[gIdx].id,
                bookmark: record,
                customLabel: node.name,
                sortOrder: snapshot.groups[gIdx].pinnedItems.count
            )
            snapshot.groups[gIdx].pinnedItems.append(pinned)
            panelModel.resolvedPinnedNodes[pinned.id] = node
            panelModel.brokenPinnedReasons.removeValue(forKey: pinned.id)
            addedCount += 1
        }
        if addedCount > 0 {
            await persistSnapshotIfWritable()
            syncSnapshotToPanelModel()
            syncDiagnosticsToUI()
            panelModel.statusBannerMessage = L10n.tr(
                "已固定 \(addedCount) 个项目到置顶栏",
                "Pinned \(addedCount) item(s) to current group"
            )
        }
        return addedCount
    }

    public func movePinnedItem(pinnedID: UUID, offset: Int) async {
        guard offset != 0 else { return }
        for gIdx in snapshot.groups.indices {
            var sorted = snapshot.groups[gIdx].pinnedItems.sorted(by: { $0.sortOrder < $1.sortOrder })
            guard let pIdx = sorted.firstIndex(where: { $0.id == pinnedID }) else { continue }
            let targetIdx = max(0, min(sorted.count - 1, pIdx + offset))
            guard targetIdx != pIdx else { return }
            let moved = sorted.remove(at: pIdx)
            sorted.insert(moved, at: targetIdx)
            for i in sorted.indices {
                sorted[i].sortOrder = i
            }
            snapshot.groups[gIdx].pinnedItems = sorted
            await persistSnapshotIfWritable()
            syncSnapshotToPanelModel()
            syncDiagnosticsToUI()
            return
        }
    }

    public func unpinItem(pinnedID: UUID) async {
        for gIdx in snapshot.groups.indices {
            if let pIdx = snapshot.groups[gIdx].pinnedItems.firstIndex(where: { $0.id == pinnedID }) {
                snapshot.groups[gIdx].pinnedItems.remove(at: pIdx)
                if let oldNode = panelModel.resolvedPinnedNodes.removeValue(forKey: pinnedID) {
                    permissionsManager.endAccessingSecurityScope(for: oldNode.url)
                }
                panelModel.brokenPinnedReasons.removeValue(forKey: pinnedID)
                break
            }
        }
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
    }

    public func relinkPinnedItem(pinnedID: UUID) async {
        let existingPin = snapshot.groups.lazy
            .flatMap(\.pinnedItems)
            .first(where: { $0.id == pinnedID })
        let initialDir = Self.bestInitialDirectoryURL(forLastKnownPath: existingPin?.bookmark.lastKnownPath)
        guard let newURL = permissionsManager.presentSingleItemOpenPanel(
            title: L10n.tr("重新定位已移动的置顶项目", "Relocate Moved Pinned Item"),
            prompt: L10n.tr("重新绑定", "Relink"),
            initialDirectoryURL: initialDir
        ) else {
            return
        }
        guard let newData = try? permissionsManager.createBookmark(for: newURL) else { return }

        for gIdx in snapshot.groups.indices {
            if let pIdx = snapshot.groups[gIdx].pinnedItems.firstIndex(where: { $0.id == pinnedID }) {
                if let oldNode = panelModel.resolvedPinnedNodes.removeValue(forKey: pinnedID) {
                    permissionsManager.endAccessingSecurityScope(for: oldNode.url)
                }
                let previousExpectedPath = URL(
                    fileURLWithPath: snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath
                ).standardizedFileURL.path
                let existingLabel = snapshot.groups[gIdx].pinnedItems[pIdx].customLabel?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                _ = permissionsManager.beginAccessingSecurityScope(for: newURL)
                if newURL.path != previousExpectedPath || (existingLabel?.isEmpty ?? true) {
                    snapshot.groups[gIdx].pinnedItems[pIdx].customLabel = newURL.lastPathComponent
                }
                snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.bookmarkData = newData
                snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath = newURL.path
                snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastVerifiedAt = Date()
                snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = false

                panelModel.resolvedPinnedNodes[pinnedID] = Self.buildLightweightNode(for: newURL)
                panelModel.brokenPinnedReasons.removeValue(forKey: pinnedID)
                break
            }
        }
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
    }

    // MARK: - Inline Rename & New Folder (Phase 1 F-11)

    @discardableResult
    public func createNewFolderInActiveDirectory(
        baseName: String = L10n.tr("新建文件夹", "New Folder"),
        beginInlineRenameIfVisible: Bool = true
    ) async -> URL? {
        guard !panelModel.isRecentsModeActive else {
            panelModel.statusBannerMessage = L10n.tr(
                "请先退出「最近」聚合视图进入具体目录后再新建文件夹",
                "Exit Recents view into a specific folder before creating a new folder"
            )
            return nil
        }
        guard let parentURL = panelModel.activeBrowseDirectoryURL else { return nil }
        do {
            let createdURL = try panelController.dragDropCoordinator.createNewFolder(
                in: parentURL,
                baseName: baseName
            )
            await fileIndexEngine.invalidateCache(for: parentURL)
            await reloadActiveSourceDirectory()
            panelModel.selectSingle(createdURL.path)
            if beginInlineRenameIfVisible,
               panelController.isVisible,
               let createdNode = panelModel.displayedNodes.first(where: { $0.id == createdURL.path })
            {
                beginInlineRename(for: createdNode)
            } else {
                panelModel.statusBannerMessage = L10n.tr(
                    "已新建「\(createdURL.lastPathComponent)」",
                    "Created folder “\(createdURL.lastPathComponent)”"
                )
            }
            return createdURL
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "新建文件夹失败：目标目录不可写",
                "Failed to create folder: destination directory is not writable"
            )
            return nil
        }
    }

    public func beginInlineRename(for node: FileNode) {
        panelModel.selectSingle(node.id)
        panelModel.renamingNodeID = node.id
        panelModel.renameDraftText = node.name
        panelController.transitionFocus(to: .explicitKeyRename(itemID: UUID()))
    }

    public func cancelInlineRename() {
        panelModel.renamingNodeID = nil
        panelModel.renameDraftText = ""
        panelController.transitionFocus(to: .passiveNonActivating)
    }

    @discardableResult
    public func commitInlineRename(for node: FileNode, proposedName: String) async -> URL? {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        panelModel.renamingNodeID = nil
        panelModel.renameDraftText = ""
        panelController.transitionFocus(to: .passiveNonActivating)

        guard !trimmed.isEmpty, trimmed != node.name else {
            return node.url
        }

        do {
            let newURL = try panelController.dragDropCoordinator.renameItem(at: node.url, to: trimmed)
            // 同步更新任何指向原路径的置顶项
            var didUpdatePin = false
            for gIdx in snapshot.groups.indices {
                for pIdx in snapshot.groups[gIdx].pinnedItems.indices {
                    let pinID = snapshot.groups[gIdx].pinnedItems[pIdx].id
                    let knownPath = panelModel.resolvedPinnedNodes[pinID]?.url.standardizedFileURL.path
                        ?? snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath
                    if URL(fileURLWithPath: knownPath).standardizedFileURL == node.url.standardizedFileURL,
                       let updatedBookmark = try? permissionsManager.createBookmark(for: newURL)
                    {
                        permissionsManager.endAccessingSecurityScope(for: node.url)
                        _ = permissionsManager.beginAccessingSecurityScope(for: newURL)
                        snapshot.groups[gIdx].pinnedItems[pIdx].customLabel = newURL.lastPathComponent
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.bookmarkData = updatedBookmark
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath = newURL.path
                        panelModel.resolvedPinnedNodes[pinID] = Self.buildLightweightNode(for: newURL)
                        didUpdatePin = true
                    }
                }
            }
            if didUpdatePin {
                await persistSnapshotIfWritable()
                syncSnapshotToPanelModel()
            }

            await previewEngine.evictThumbnails(underDirectory: node.url)
            await fileIndexEngine.invalidateCache(for: newURL.deletingLastPathComponent())
            if !didUpdatePin {
                await verifyAndRestoreAllBookmarks()
            }
            await reloadActiveSourceDirectory()
            await reconcileActivePreviewAfterFileChange()
            panelModel.selectSingle(newURL.path)
            panelModel.statusBannerMessage = L10n.tr(
                "已重命名为「\(newURL.lastPathComponent)」",
                "Renamed to “\(newURL.lastPathComponent)”"
            )
            return newURL
        } catch DragDropError.renameTargetAlreadyExists {
            panelModel.statusBannerMessage = L10n.tr(
                "重命名取消：已存在同名项目「\(trimmed)」",
                "Rename cancelled: “\(trimmed)” already exists"
            )
            return nil
        } catch DragDropError.invalidFileName {
            panelModel.statusBannerMessage = L10n.tr(
                "重命名失败：文件名不能包含 / 或 :",
                "Rename failed: filename cannot contain / or :"
            )
            return nil
        } catch {
            panelModel.statusBannerMessage = L10n.tr("重命名失败", "Rename failed")
            return nil
        }
    }

    // MARK: - Folder Sources & Security-Scoped Bookmarks

    public func promptAndAddFolderSources() async {
        let urls = permissionsManager.presentDirectoryOpenPanel(
            title: L10n.tr("选择要加入「边匣」的目录", "Choose Folders to Add to Folder Slice"),
            prompt: L10n.tr("添加文件夹", "Add Folder")
        )
        guard !urls.isEmpty else { return }
        for url in urls {
            await addFolderSource(url: url)
        }
    }

    public func promptAndAddFolderPreset(_ preset: StandardFolderPreset) async {
        let targetDir = preset.resolvedDirectoryURL()
        let urls = permissionsManager.presentDirectoryOpenPanel(
            title: L10n.tr("授权添加「\(preset.displayName)」目录", "Authorize “\(preset.displayName)” Folder"),
            prompt: L10n.tr("添加文件夹", "Add Folder"),
            initialDirectoryURL: targetDir
        )
        guard !urls.isEmpty else { return }
        for url in urls {
            await addFolderSource(url: url)
        }
    }

    @discardableResult
    public func bindDroppedFolderURLs(
        _ urls: [URL],
        allowOpenPanelFallbackOnBookmarkFailure: Bool = false
    ) async -> Int {
        var validDirs: [URL] = []
        for rawURL in urls {
            let standardized = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir),
                  isDir.boolValue
            else {
                continue
            }
            let isPkg = FileIndexEngine.isKnownPackageExtension(standardized.pathExtension)
                || ((try? standardized.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
            if !isPkg {
                validDirs.append(standardized)
            }
        }
        guard !validDirs.isEmpty else { return 0 }

        var boundCount = 0
        for dirURL in validDirs {
            let countBefore = activeGroup?.sources.count ?? 0
            await addFolderSource(
                url: dirURL,
                allowOpenPanelFallbackOnBookmarkFailure: allowOpenPanelFallbackOnBookmarkFailure
            )
            let countAfter = activeGroup?.sources.count ?? 0
            if countAfter > countBefore || (activeGroup?.sources.contains(where: { panelModel.resolvedSourceURLs[$0.id]?.standardizedFileURL == dirURL }) == true) {
                boundCount += 1
            }
        }
        if boundCount > 0 {
            panelModel.statusBannerMessage = L10n.tr(
                "已挂载 \(boundCount) 个目录到当前分组",
                "Bound \(boundCount) folder(s) to current group"
            )
        }
        return boundCount
    }

    public func addFolderSource(
        url: URL,
        allowOpenPanelFallbackOnBookmarkFailure: Bool = false
    ) async {
        let standardized = url.standardizedFileURL
        if snapshot.groups.isEmpty {
            snapshot = .makeDefault()
        }
        let groupIndex = snapshot.groups.firstIndex(where: { $0.id == activeGroupID }) ?? 0

        if let existing = snapshot.groups[groupIndex].sources.first(where: { src in
            let knownURL = panelModel.resolvedSourceURLs[src.id]?.standardizedFileURL
                ?? URL(fileURLWithPath: src.bookmark.lastKnownPath).standardizedFileURL
            return knownURL == standardized
        }) {
            panelModel.selectedSourceID = existing.id
            panelModel.currentSubfolderURL = nil
            syncSnapshotToPanelModel()
            syncDiagnosticsToUI()
            await reloadActiveSourceDirectory()
            return
        }

        _ = permissionsManager.probeImmediateDirectoryReadAccess(standardized)

        guard let bookmarkData = try? permissionsManager.createBookmark(for: standardized) else {
            if allowOpenPanelFallbackOnBookmarkFailure {
                // App Sandbox (MAS Lite) 下直接从 Finder 拖入未授权目录时，若 sandboxd 要求显式 Powerbox 令牌才能签发持久化安全书签，
                // 自动弹出预定位到该目录的 NSOpenPanel 一键确认授权。
                let authorizedURLs = permissionsManager.presentDirectoryOpenPanel(
                    title: L10n.tr(
                        "确认授权挂载目录「\(standardized.lastPathComponent)」",
                        "Authorize Folder “\(standardized.lastPathComponent)”"
                    ),
                    prompt: L10n.tr("授权挂载", "Authorize"),
                    initialDirectoryURL: standardized
                )
                if !authorizedURLs.isEmpty {
                    for authURL in authorizedURLs {
                        await addFolderSource(url: authURL, allowOpenPanelFallbackOnBookmarkFailure: false)
                    }
                    return
                }
            }
            panelModel.statusBannerMessage = L10n.tr("无法创建目录安全书签", "Unable to create security-scoped folder bookmark")
            return
        }

        _ = permissionsManager.beginAccessingSecurityScope(for: standardized)

        let record = BookmarkRecord(
            bookmarkData: bookmarkData,
            lastKnownPath: standardized.path,
            lastVerifiedAt: Date(),
            isStale: false
        )
        let newSource = FolderSource(
            displayName: standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent,
            bookmark: record
        )

        snapshot.groups[groupIndex].sources.append(newSource)
        panelModel.resolvedSourceURLs[newSource.id] = standardized
        panelModel.brokenSourceReasons.removeValue(forKey: newSource.id)
        panelModel.selectedSourceID = newSource.id
        panelModel.currentSubfolderURL = nil
        await persistSnapshotIfWritable()

        await fileIndexEngine.invalidateCache(for: standardized)
        await fileIndexEngine.startWatching(urls: [standardized])
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
    }

    public func relinkFolderSource(sourceID: UUID) async {
        let existingSource = snapshot.groups.lazy
            .flatMap(\.sources)
            .first(where: { $0.id == sourceID })
        let initialDir = Self.bestInitialDirectoryURL(forLastKnownPath: existingSource?.bookmark.lastKnownPath)
        let selected = permissionsManager.presentDirectoryOpenPanel(
            title: L10n.tr("重新定位已移动的文件夹", "Relocate Moved Folder"),
            prompt: L10n.tr("重新绑定", "Relink"),
            initialDirectoryURL: initialDir
        )
        guard let newURL = selected.first else { return }
        _ = permissionsManager.probeImmediateDirectoryReadAccess(newURL)
        guard let newData = try? permissionsManager.createBookmark(for: newURL) else { return }

        for gIdx in snapshot.groups.indices {
            if let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == sourceID }) {
                let oldURL = panelModel.resolvedSourceURLs.removeValue(forKey: sourceID)
                if let oldURL {
                    permissionsManager.endAccessingSecurityScope(for: oldURL)
                    let stillUsed = panelModel.resolvedSourceURLs.values.contains {
                        $0.standardizedFileURL == oldURL.standardizedFileURL
                    }
                    if !stillUsed {
                        await fileIndexEngine.stopWatching(urls: [oldURL])
                    }
                }

                let previousExpectedPath = URL(
                    fileURLWithPath: snapshot.groups[gIdx].sources[sIdx].bookmark.lastKnownPath
                ).standardizedFileURL.path
                let existingName = snapshot.groups[gIdx].sources[sIdx].displayName
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                _ = permissionsManager.beginAccessingSecurityScope(for: newURL)
                if newURL.path != previousExpectedPath || existingName.isEmpty {
                    snapshot.groups[gIdx].sources[sIdx].displayName = newURL.lastPathComponent
                }
                snapshot.groups[gIdx].sources[sIdx].bookmark.bookmarkData = newData
                snapshot.groups[gIdx].sources[sIdx].bookmark.lastKnownPath = newURL.path
                snapshot.groups[gIdx].sources[sIdx].bookmark.lastVerifiedAt = Date()
                snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = false

                panelModel.resolvedSourceURLs[sourceID] = newURL
                panelModel.brokenSourceReasons.removeValue(forKey: sourceID)
                panelModel.currentSubfolderURL = nil
                await persistSnapshotIfWritable()
                await fileIndexEngine.invalidateCache(for: newURL)
                await fileIndexEngine.startWatching(urls: [newURL])
                break
            }
        }

        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
    }

    private static func bestInitialDirectoryURL(forLastKnownPath rawPath: String?) -> URL? {
        guard let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        var candidate = URL(fileURLWithPath: rawPath).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        for _ in 0 ..< 8 {
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    let isPkg = FileIndexEngine.isKnownPackageExtension(candidate.pathExtension)
                        || ((try? candidate.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                    return isPkg ? candidate.deletingLastPathComponent().standardizedFileURL : candidate
                }
                return candidate.deletingLastPathComponent().standardizedFileURL
            }
            let parent = candidate.deletingLastPathComponent().standardizedFileURL
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return nil
    }

    public func removeFolderSource(sourceID: UUID) async {
        let removedURL = panelModel.resolvedSourceURLs.removeValue(forKey: sourceID)
            ?? snapshot.groups.lazy
                .flatMap(\.sources)
                .first(where: { $0.id == sourceID })
                .map { URL(fileURLWithPath: $0.bookmark.lastKnownPath).standardizedFileURL }

        if let existingURL = removedURL {
            permissionsManager.endAccessingSecurityScope(for: existingURL)
            let stillUsed = panelModel.resolvedSourceURLs.values.contains {
                $0.standardizedFileURL == existingURL.standardizedFileURL
            }
            if !stillUsed {
                await fileIndexEngine.stopWatching(urls: [existingURL])
                await fileIndexEngine.invalidateCache(for: existingURL)
            }
            await previewEngine.evictThumbnails(underDirectory: existingURL)
        }
        panelModel.brokenSourceReasons.removeValue(forKey: sourceID)

        let removedPath = removedURL?.standardizedFileURL.path
        let removedPrefix = removedPath.map { $0.hasSuffix("/") ? $0 : $0 + "/" }

        for gIdx in snapshot.groups.indices {
            let hadSource = snapshot.groups[gIdx].sources.contains(where: { $0.id == sourceID })
            snapshot.groups[gIdx].sources.removeAll(where: { $0.id == sourceID })

            // 单目录移除级联清理关联 PinnedItem 及安全书签访问计数（03-permissions-and-distribution.md §5.2）
            if hadSource, let removedPath, let removedPrefix {
                let remainingSourcesInGroup = snapshot.groups[gIdx].sources
                let removedPins = snapshot.groups[gIdx].pinnedItems.filter { pin in
                    let pinPath = panelModel.resolvedPinnedNodes[pin.id]?.url.standardizedFileURL.path
                        ?? URL(fileURLWithPath: pin.bookmark.lastKnownPath).standardizedFileURL.path
                    let underRemoved = (pinPath == removedPath || pinPath.hasPrefix(removedPrefix))
                    guard underRemoved else { return false }
                    // 若同分组内仍有其他源覆盖该路径，则保留置顶项
                    let coveredBySibling = remainingSourcesInGroup.contains { sibling in
                        let sibPath = panelModel.resolvedSourceURLs[sibling.id]?.standardizedFileURL.path
                            ?? URL(fileURLWithPath: sibling.bookmark.lastKnownPath).standardizedFileURL.path
                        let sibPrefix = sibPath.hasSuffix("/") ? sibPath : sibPath + "/"
                        return pinPath == sibPath || pinPath.hasPrefix(sibPrefix)
                    }
                    return !coveredBySibling
                }
                if !removedPins.isEmpty {
                    let removedPinIDs = Set(removedPins.map(\.id))
                    snapshot.groups[gIdx].pinnedItems.removeAll { removedPinIDs.contains($0.id) }
                    for pin in removedPins {
                        if let pinNode = panelModel.resolvedPinnedNodes.removeValue(forKey: pin.id) {
                            permissionsManager.endAccessingSecurityScope(for: pinNode.url)
                        }
                        panelModel.brokenPinnedReasons.removeValue(forKey: pin.id)
                    }
                }
            }
        }

        if panelModel.selectedSourceID == sourceID {
            panelModel.selectedSourceID = activeGroup?.sources.first?.id
            panelModel.currentSubfolderURL = nil
        }

        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
        await reconcileActivePreviewAfterFileChange()
    }

    public func verifyAndRestoreAllBookmarks() async {
        var didRefreshAnyStaleBookmark = false
        var watchURLs: [URL] = []

        for gIdx in snapshot.groups.indices {
            // 1. 恢复分组绑定的文件夹来源 Bookmarks
            for sIdx in snapshot.groups[gIdx].sources.indices {
                let source = snapshot.groups[gIdx].sources[sIdx]
                let previousURL = panelModel.resolvedSourceURLs[source.id]
                if source.bookmark.bookmarkData.isEmpty {
                    let hintPath = source.bookmark.lastKnownPath
                    let candidateURL = URL(fileURLWithPath: hintPath).standardizedFileURL
                    var isDir: ObjCBool = false
                    let existsAsPlainDir: Bool = {
                        guard !hintPath.isEmpty,
                              FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir),
                              isDir.boolValue
                        else { return false }
                        let isPkg = FileIndexEngine.isKnownPackageExtension(candidateURL.pathExtension)
                            || ((try? candidateURL.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                        return !isPkg
                    }()

                    if existsAsPlainDir,
                       let healedData = try? permissionsManager.createBookmark(for: candidateURL)
                    {
                        if let previousURL, previousURL != candidateURL {
                            permissionsManager.endAccessingSecurityScope(for: previousURL)
                            await fileIndexEngine.stopWatching(urls: [previousURL])
                        }
                        if previousURL != candidateURL {
                            _ = permissionsManager.beginAccessingSecurityScope(for: candidateURL)
                        }
                        snapshot.groups[gIdx].sources[sIdx].bookmark.bookmarkData = healedData
                        snapshot.groups[gIdx].sources[sIdx].bookmark.lastKnownPath = candidateURL.path
                        snapshot.groups[gIdx].sources[sIdx].bookmark.lastVerifiedAt = Date()
                        snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = false
                        panelModel.resolvedSourceURLs[source.id] = candidateURL
                        panelModel.brokenSourceReasons.removeValue(forKey: source.id)
                        watchURLs.append(candidateURL)
                        didRefreshAnyStaleBookmark = true
                    } else {
                        if let previousURL {
                            panelModel.resolvedSourceURLs.removeValue(forKey: source.id)
                            permissionsManager.endAccessingSecurityScope(for: previousURL)
                            await fileIndexEngine.stopWatching(urls: [previousURL])
                        }
                        snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = true
                        panelModel.brokenSourceReasons[source.id] = L10n.tr(
                            "从配置方案导入，请点击「重新定位」授权目录",
                            "Imported from profile — click Relocate to authorize folder"
                        )
                    }
                    continue
                }
                do {
                    let (resolvedURL, isStale) = try permissionsManager.resolveBookmark(
                        source.bookmark.bookmarkData,
                        bookmarkID: source.bookmark.bookmarkID
                    )

                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir),
                          isDir.boolValue
                    else {
                        if let previousURL {
                            panelModel.resolvedSourceURLs.removeValue(forKey: source.id)
                            permissionsManager.endAccessingSecurityScope(for: previousURL)
                            await fileIndexEngine.stopWatching(urls: [previousURL])
                        }
                        snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = true
                        panelModel.brokenSourceReasons[source.id] = L10n.tr(
                            "目标目录不存在或外置卷未挂载",
                            "Folder missing or external volume unmounted"
                        )
                        continue
                    }

                    if previousURL != resolvedURL {
                        if let previousURL {
                            permissionsManager.endAccessingSecurityScope(for: previousURL)
                            await fileIndexEngine.stopWatching(urls: [previousURL])
                        }
                        _ = permissionsManager.beginAccessingSecurityScope(for: resolvedURL)
                        panelModel.resolvedSourceURLs[source.id] = resolvedURL
                    }
                    panelModel.brokenSourceReasons.removeValue(forKey: source.id)
                    watchURLs.append(resolvedURL)

                    if isStale, let refreshedData = try? permissionsManager.createBookmark(for: resolvedURL) {
                        snapshot.groups[gIdx].sources[sIdx].displayName = resolvedURL.lastPathComponent
                        snapshot.groups[gIdx].sources[sIdx].bookmark.bookmarkData = refreshedData
                        snapshot.groups[gIdx].sources[sIdx].bookmark.lastKnownPath = resolvedURL.path
                        snapshot.groups[gIdx].sources[sIdx].bookmark.lastVerifiedAt = Date()
                        snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = false
                        didRefreshAnyStaleBookmark = true
                    }
                } catch {
                    if let previousURL {
                        panelModel.resolvedSourceURLs.removeValue(forKey: source.id)
                        permissionsManager.endAccessingSecurityScope(for: previousURL)
                        await fileIndexEngine.stopWatching(urls: [previousURL])
                    }
                    snapshot.groups[gIdx].sources[sIdx].bookmark.isStale = true
                    panelModel.brokenSourceReasons[source.id] = L10n.tr(
                        "书签解析失败，请重新定位",
                        "Bookmark resolution failed — please relocate"
                    )
                }
            }

            // 2. 恢复分组内的置顶项目 (PinnedItem) Bookmarks
            for pIdx in snapshot.groups[gIdx].pinnedItems.indices {
                let pinned = snapshot.groups[gIdx].pinnedItems[pIdx]
                let previousPinURL = panelModel.resolvedPinnedNodes[pinned.id]?.url
                if pinned.bookmark.bookmarkData.isEmpty {
                    let hintPath = pinned.bookmark.lastKnownPath
                    let candidateURL = URL(fileURLWithPath: hintPath).standardizedFileURL
                    if !hintPath.isEmpty,
                       FileManager.default.fileExists(atPath: candidateURL.path),
                       let healedData = try? permissionsManager.createBookmark(for: candidateURL)
                    {
                        if let previousPinURL, previousPinURL != candidateURL {
                            permissionsManager.endAccessingSecurityScope(for: previousPinURL)
                        }
                        if previousPinURL != candidateURL {
                            _ = permissionsManager.beginAccessingSecurityScope(for: candidateURL)
                        }
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.bookmarkData = healedData
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath = candidateURL.path
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastVerifiedAt = Date()
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = false
                        panelModel.resolvedPinnedNodes[pinned.id] = Self.buildLightweightNode(for: candidateURL)
                        panelModel.brokenPinnedReasons.removeValue(forKey: pinned.id)
                        didRefreshAnyStaleBookmark = true
                    } else {
                        if let previousPinURL {
                            panelModel.resolvedPinnedNodes.removeValue(forKey: pinned.id)
                            permissionsManager.endAccessingSecurityScope(for: previousPinURL)
                        }
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = true
                        panelModel.brokenPinnedReasons[pinned.id] = L10n.tr(
                            "从配置方案导入，请点击重新定位原文件",
                            "Imported from profile — click to relocate item"
                        )
                    }
                    continue
                }
                do {
                    let (resolvedURL, isStale) = try permissionsManager.resolveBookmark(
                        pinned.bookmark.bookmarkData,
                        bookmarkID: pinned.bookmark.bookmarkID
                    )
                    guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
                        if let previousPinURL {
                            panelModel.resolvedPinnedNodes.removeValue(forKey: pinned.id)
                            permissionsManager.endAccessingSecurityScope(for: previousPinURL)
                        }
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = true
                        panelModel.brokenPinnedReasons[pinned.id] = L10n.tr(
                            "原文件已移动或缺失",
                            "Original item moved or missing"
                        )
                        continue
                    }

                    if previousPinURL != resolvedURL {
                        if let previousPinURL {
                            permissionsManager.endAccessingSecurityScope(for: previousPinURL)
                        }
                        _ = permissionsManager.beginAccessingSecurityScope(for: resolvedURL)
                    }
                    panelModel.resolvedPinnedNodes[pinned.id] = Self.buildLightweightNode(for: resolvedURL)
                    panelModel.brokenPinnedReasons.removeValue(forKey: pinned.id)

                    if isStale, let refreshedData = try? permissionsManager.createBookmark(for: resolvedURL) {
                        snapshot.groups[gIdx].pinnedItems[pIdx].customLabel = resolvedURL.lastPathComponent
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.bookmarkData = refreshedData
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastKnownPath = resolvedURL.path
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.lastVerifiedAt = Date()
                        snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = false
                        didRefreshAnyStaleBookmark = true
                    }
                } catch {
                    if let previousPinURL {
                        panelModel.resolvedPinnedNodes.removeValue(forKey: pinned.id)
                        permissionsManager.endAccessingSecurityScope(for: previousPinURL)
                    }
                    snapshot.groups[gIdx].pinnedItems[pIdx].bookmark.isStale = true
                    panelModel.brokenPinnedReasons[pinned.id] = L10n.tr(
                        "置顶书签已失效",
                        "Pinned item bookmark is stale"
                    )
                }
            }
        }

        if didRefreshAnyStaleBookmark {
            await persistSnapshotIfWritable()
        }
        if !watchURLs.isEmpty {
            await fileIndexEngine.startWatching(urls: watchURLs)
        }
        syncDiagnosticsToUI()
    }

    // MARK: - Inbound Drop & Non-Blocking Conflict Resolution (Phase 1 F-10)

    @discardableResult
    public func handleInboundDrop(
        urls: [URL],
        into destinationFolder: URL,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        let standardizedDest = destinationFolder.standardizedFileURL
        guard FileManager.default.isWritableFile(atPath: standardizedDest.path) else {
            panelModel.statusBannerMessage = L10n.tr(
                "目标目录只读，无法放入文件",
                "Destination folder is read-only — cannot drop files here"
            )
            return false
        }
        guard panelController.dragDropCoordinator.canAcceptDrop(urls: urls, into: standardizedDest) else {
            return false
        }

        let plan = panelController.dragDropCoordinator.evaluateDrop(
            urls: urls,
            into: standardizedDest,
            modifiers: modifiers
        )

        // 当策略为“每次询问 (.ask)”且存在同名冲突时，弹出非阻塞内联冲突决策卡片，绝不静默覆盖！
        if !plan.conflictingNames.isEmpty && snapshot.conflictPolicy == .ask {
            panelModel.pendingDropConflict = PendingDropConflictContext(plan: plan)
            return true
        }

        executeDropCommit(plan: plan, policy: snapshot.conflictPolicy)
        return true
    }

    public func resolvePendingDropConflict(with chosenPolicy: ConflictResolutionPolicy?) {
        guard let pending = panelModel.pendingDropConflict else { return }
        panelModel.pendingDropConflict = nil
        guard let chosenPolicy else {
            panelModel.statusBannerMessage = L10n.tr(
                "已取消冲突文件拖入操作",
                "Cancelled conflicting file drop operation"
            )
            drainPendingHoldToPeekDismissIfEligible()
            return
        }
        executeDropCommit(plan: pending.plan, policy: chosenPolicy)
        drainPendingHoldToPeekDismissIfEligible()
    }

    private func launchTrackedUIAction(_ operation: @escaping @MainActor (AppCoordinator) async -> Void) {
        guard lifecycleState != .shuttingDown else { return }
        let actionID = UUID()
        activeBackgroundMutationCount += 1
        let task = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.trackedUIActionTasks.removeValue(forKey: actionID)
                    self.activeBackgroundMutationCount = max(0, self.activeBackgroundMutationCount - 1)
                }
            }
            guard let self, !Task.isCancelled, self.lifecycleState != .shuttingDown else { return }
            await operation(self)
        }
        trackedUIActionTasks[actionID] = task
    }

    private func executeDropCommit(plan: DropOperationPlan, policy: ConflictResolutionPolicy) {
        launchTrackedUIAction { coordinator in
            do {
                let committed = try await coordinator.panelController.dragDropCoordinator.commitDrop(
                    plan: plan,
                    policy: policy
                )
                guard !Task.isCancelled, coordinator.lifecycleState != .shuttingDown else { return }
                await coordinator.fileIndexEngine.invalidateCache(for: plan.destinationFolder)
                let sourceParents = Set(plan.sourceURLs.map { $0.standardizedFileURL.deletingLastPathComponent() })
                if plan.resolvedAction == .move {
                    for srcParent in sourceParents {
                        await coordinator.fileIndexEngine.invalidateCache(for: srcParent)
                    }
                }
                for src in plan.sourceURLs {
                    await coordinator.previewEngine.evictThumbnails(underDirectory: src)
                }
                let destName = plan.destinationFolder.lastPathComponent
                coordinator.panelModel.statusBannerMessage = (plan.resolvedAction == .move)
                    ? L10n.tr("已移动 \(committed.count) 个项目至「\(destName)」", "Moved \(committed.count) item(s) into “\(destName)”")
                    : L10n.tr("已复制 \(committed.count) 个项目至「\(destName)」", "Copied \(committed.count) item(s) into “\(destName)”")
                guard !Task.isCancelled, coordinator.lifecycleState != .shuttingDown else { return }
                await coordinator.verifyAndRestoreAllBookmarks()
                await coordinator.reloadActiveSourceDirectory()
                await coordinator.reconcileActivePreviewAfterFileChange()
            } catch {
                coordinator.panelModel.statusBannerMessage = L10n.tr(
                    "拖入处理未完成：\(error.localizedDescription)",
                    "Drop operation incomplete: \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Phase 2 F-15/F-16/F-17/F-18/F-20 Pro Suite Mutations

    public func setGroupDockMode(
        groupID: UUID,
        dockMode: PanelDockMode?,
        multiSlotIndex: Int? = nil
    ) async {
        guard let idx = snapshot.groups.firstIndex(where: { $0.id == groupID }) else { return }
        snapshot.groups[idx].preferredDockMode = dockMode
        if let multiSlotIndex {
            snapshot.groups[idx].multiSlotIndex = max(0, multiSlotIndex)
        } else if case .multiSlot(let edge) = dockMode {
            let existingOnEdge = snapshot.groups.enumerated().filter { offset, grp in
                guard offset != idx else { return false }
                if case .multiSlot(let e) = grp.preferredDockMode, e == edge { return true }
                return false
            }.count
            snapshot.groups[idx].multiSlotIndex = existingOnEdge
        }
        await persistSnapshotIfWritable()
        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
    }

    public func setPinWindowLevelMode(_ levelMode: PinWindowLevelMode) {
        uiPreferences.pinWindowLevelMode = levelMode
        panelController.setPinWindowLevelMode(levelMode)
        syncDiagnosticsToUI()
    }

    @discardableResult
    public func addAppContextRule(
        targetBundleID: String,
        targetAppName: String,
        targetGroupID: UUID,
        priority: Int = 0
    ) async -> AppContextRule? {
        let cleanBundleID = targetBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBundleID.isEmpty,
              snapshot.groups.contains(where: { $0.id == targetGroupID })
        else {
            return nil
        }
        let cleanName = targetAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? cleanBundleID : cleanName

        if let existingIdx = snapshot.appContextRules.firstIndex(where: { $0.targetBundleID == cleanBundleID }) {
            snapshot.appContextRules[existingIdx].targetAppName = finalName
            snapshot.appContextRules[existingIdx].targetGroupID = targetGroupID
            snapshot.appContextRules[existingIdx].priority = priority
            snapshot.appContextRules[existingIdx].isEnabled = true
            let updated = snapshot.appContextRules[existingIdx]
            await persistSnapshotIfWritable()
            return updated
        }

        let rule = AppContextRule(
            targetBundleID: cleanBundleID,
            targetAppName: finalName,
            targetGroupID: targetGroupID,
            isEnabled: true,
            priority: priority
        )
        snapshot.appContextRules.append(rule)
        await persistSnapshotIfWritable()
        return rule
    }

    public func setAppContextRuleEnabled(ruleID: UUID, isEnabled: Bool) async {
        guard let idx = snapshot.appContextRules.firstIndex(where: { $0.id == ruleID }) else { return }
        snapshot.appContextRules[idx].isEnabled = isEnabled
        await persistSnapshotIfWritable()
    }

    public func removeAppContextRule(ruleID: UUID) async {
        snapshot.appContextRules.removeAll { $0.id == ruleID }
        await persistSnapshotIfWritable()
    }

    public func toggleManualGroupLock() {
        setManualGroupLocked(!panelModel.isManualGroupLocked)
    }

    public func setManualGroupLocked(_ locked: Bool) {
        panelModel.isManualGroupLocked = locked
        if !locked {
            manualGroupLockUntil = nil
            manualOverrideDuringCurrentPanelSession = false
        }
        panelModel.statusBannerMessage = locked
            ? L10n.tr("已锁定当前分组（暂停随前景应用自动切换）", "Locked current group (foreground app auto-switch paused)")
            : L10n.tr("已恢复前景应用自动切组", "Resumed foreground app auto-switching")
    }

    public func setManualGroupOverrideLockSeconds(_ seconds: Int) async {
        snapshot.triggerConfig.manualGroupOverrideLockSeconds = max(5, min(3600, seconds))
        await applyAndPersistTriggerConfig()
    }

    /// 处理前景应用激活上下文（带可选防抖，忽略本应用自身 Bundle ID，严格遵守手动锁定窗口）。
    public func handleForegroundAppActivated(
        bundleID: String?,
        debounceMilliseconds: Int = 0
    ) async {
        guard let bundleID,
              !bundleID.isEmpty,
              bundleID != Bundle.main.bundleIdentifier,
              bundleID != "com.folderslice.app"
        else {
            return
        }

        appContextDebounceTask?.cancel()
        if debounceMilliseconds > 0 {
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                guard let self, !Task.isCancelled else { return }
                await self.applyMatchedAppContextRule(for: bundleID)
            }
            appContextDebounceTask = task
            await task.value
        } else {
            await applyMatchedAppContextRule(for: bundleID)
        }
    }

    private func applyMatchedAppContextRule(for bundleID: String) async {
        guard let matchedRule = snapshot.appContextRules
            .filter({ $0.isEnabled && $0.targetBundleID == bundleID })
            .sorted(by: { $0.priority > $1.priority })
            .first
        else {
            return
        }
        await switchActiveGroup(
            to: matchedRule.targetGroupID,
            reason: .appContextAutoSwitch(bundleID: bundleID)
        )
    }

    public func requestAccessibilityAuthorization() async {
        accessibilityStatus = await permissionsManager.requestPermission(.accessibility)
        await triggerEngine.applyConfig(snapshot.triggerConfig)
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    public func setQuickJumpMiddleClickEnabled(_ enabled: Bool, promptAccessibilityIfNeeded: Bool = false) async {
        snapshot.triggerConfig.enableQuickJumpMiddleClick = enabled
        if enabled {
            let currentAX = await permissionsManager.status(for: .accessibility)
            accessibilityStatus = currentAX
            if currentAX != .granted && promptAccessibilityIfNeeded {
                accessibilityStatus = await permissionsManager.requestPermission(.accessibility)
            }
        }
        await applyAndPersistTriggerConfig()
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    public func setQuickJumpCorner(_ corner: ScreenCorner?) async {
        snapshot.triggerConfig.quickJumpCorner = corner
        await applyAndPersistTriggerConfig()
    }

    public func setQuickJumpDoubleTapModifier(_ option: DoubleTapModifierOption) async {
        snapshot.triggerConfig.quickJumpDoubleTapModifier = option
        await applyAndPersistTriggerConfig()
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    public func setQuickJumpHotKeyEnabled(_ enabled: Bool) async {
        if enabled {
            snapshot.triggerConfig.quickJumpHotKeyCode = TriggerConfig.defaultQuickJumpHotKeyCode
            snapshot.triggerConfig.quickJumpHotKeyModifiers = TriggerConfig.defaultQuickJumpHotKeyModifiers
        } else {
            snapshot.triggerConfig.quickJumpHotKeyCode = nil
            snapshot.triggerConfig.quickJumpHotKeyModifiers = nil
        }
        await applyAndPersistTriggerConfig()
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    public func setAvoidMacOS15WindowTilingConflict(_ enabled: Bool) async {
        snapshot.triggerConfig.avoidMacOS15WindowTilingConflict = enabled
        await applyAndPersistTriggerConfig()
    }

    public func setSpringLoadDelayMilliseconds(_ ms: Int) {
        let clamped = max(250, min(1500, ms))
        uiPreferences.springLoadDelayMilliseconds = clamped
        panelController.dragDropCoordinator.springLoadedController.delayMilliseconds = clamped
    }

    public func toggleFilterCategory(_ category: FileCategory) async {
        if panelModel.selectedCategories.contains(category) {
            panelModel.selectedCategories.remove(category)
        } else {
            panelModel.selectedCategories.insert(category)
        }
        await reloadActiveSourceDirectory()
    }

    public func toggleFilterFinderTag(_ tagColorCode: Int) async {
        if panelModel.selectedFinderTagColors.contains(tagColorCode) {
            panelModel.selectedFinderTagColors.remove(tagColorCode)
        } else {
            panelModel.selectedFinderTagColors.insert(tagColorCode)
        }
        await reloadActiveSourceDirectory()
    }

    public func setModifiedDateRangeFilter(_ rangeFilter: ModifiedDateRangeFilter?) async {
        panelModel.selectedModifiedDateRange = rangeFilter
        await reloadActiveSourceDirectory()
    }

    public func toggleFilterExtension(_ ext: String) async {
        let normalized = ext.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return }
        if panelModel.selectedFileExtensions.contains(normalized) {
            panelModel.selectedFileExtensions.remove(normalized)
        } else {
            panelModel.selectedFileExtensions.insert(normalized)
        }
        await reloadActiveSourceDirectory()
    }

    public func clearAllAdvancedFilters() async {
        panelModel.selectedCategories.removeAll()
        panelModel.selectedFinderTagColors.removeAll()
        panelModel.selectedModifiedDateRange = nil
        panelModel.selectedFileExtensions.removeAll()
        await reloadActiveSourceDirectory()
    }

    public func triggerICloudDownload(for url: URL) {
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            let logicalName = ICloudPlaceholderResolver.logicalFileName(for: url)
            panelModel.statusBannerMessage = L10n.tr(
                "已请求 iCloud Drive 下载「\(logicalName)」",
                "Requested iCloud Drive download for “\(logicalName)”"
            )
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "请求 iCloud 下载失败：\(error.localizedDescription)",
                "Failed to request iCloud download: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Permissions, Settings & Maintenance Mutations

    public func requestInputMonitoringAuthorization() async {
        uiPreferences.isPermissionWarningDismissed = false
        panelModel.isPermissionBannerDismissed = false
        inputMonitoringStatus = await permissionsManager.requestPermission(.inputMonitoring)
        if inputMonitoringStatus == .granted {
            _ = await triggerEngine.startListening()
        }
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    public func openPrivacyPane(_ pane: SystemPrivacyPane) async {
        await permissionsManager.openPrivacyPane(pane)
    }

    public func openSystemSettingsForPermission(_ permission: TCCPermissionKind) async {
        await permissionsManager.openSystemSettingsPane(for: permission)
    }

    public func setEdgeEnabled(_ edge: ScreenEdge, enabled: Bool) async {
        if enabled {
            snapshot.triggerConfig.enabledEdges.insert(edge)
        } else {
            snapshot.triggerConfig.enabledEdges.remove(edge)
        }
        await applyAndPersistTriggerConfig()
    }

    public func setDragToEdgeWakeEnabled(_ enabled: Bool) async {
        snapshot.triggerConfig.enableDragToEdgeWake = enabled
        await applyAndPersistTriggerConfig()
    }

    public func setEdgeFlickEnabled(_ enabled: Bool) async {
        snapshot.triggerConfig.enableEdgeFlick = enabled
        await applyAndPersistTriggerConfig()
    }

    public func setOnlyOuterEdges(_ enabled: Bool) async {
        snapshot.triggerConfig.onlyOuterDisplayEdges = enabled
        await applyAndPersistTriggerConfig()
    }

    public func setSuppressInFullScreen(_ enabled: Bool) async {
        snapshot.triggerConfig.suppressInFullScreen = enabled
        await applyAndPersistTriggerConfig()
    }

    public func setHoverDwellMilliseconds(_ ms: Int) async {
        snapshot.triggerConfig.hoverDwellMilliseconds = max(50, min(500, ms))
        await applyAndPersistTriggerConfig()
    }

    public func setAutoHideDelayMilliseconds(_ ms: Int) async {
        snapshot.triggerConfig.autoHideDelayMilliseconds = max(150, min(1500, ms))
        await applyAndPersistTriggerConfig()
    }

    public func setConflictResolutionPolicy(_ policy: ConflictResolutionPolicy) async {
        snapshot.conflictPolicy = policy
        await persistSnapshotIfWritable()
    }

    public func setPanelViewMode(_ mode: PanelViewMode) async {
        panelModel.viewMode = mode
        if !panelModel.isRecentsModeActive,
           let activeSourceID = panelModel.activeSource?.id,
           let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }),
           let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == activeSourceID })
        {
            snapshot.groups[gIdx].sources[sIdx].preferredViewModeOverride = mode
            panelModel.groups = snapshot.groups
            await persistSnapshotIfWritable()
            return
        }

        uiPreferences.panelViewMode = mode
        if let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }) {
            snapshot.groups[gIdx].preferredViewMode = mode
            panelModel.groups = snapshot.groups
            await persistSnapshotIfWritable()
        }
    }

    public func setGlobalDefaultPanelViewMode(_ mode: PanelViewMode) async {
        uiPreferences.panelViewMode = mode
        if let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }) {
            snapshot.groups[gIdx].preferredViewMode = mode
            await persistSnapshotIfWritable()
        }
        syncSnapshotToPanelModel()
    }

    public func setThumbnailSizeTier(_ tier: ThumbnailSizeTier) {
        panelModel.thumbnailSizeTier = tier
        if !panelModel.isRecentsModeActive,
           let activeSourceID = panelModel.activeSource?.id,
           let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }),
           let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == activeSourceID })
        {
            snapshot.groups[gIdx].sources[sIdx].preferredThumbnailSizeTierOverride = tier
            panelModel.groups = snapshot.groups
            Task { @MainActor [weak self] in
                await self?.persistSnapshotIfWritable()
            }
            return
        }
        uiPreferences.thumbnailSizeTier = tier
    }

    public func setGlobalDefaultThumbnailSizeTier(_ tier: ThumbnailSizeTier) {
        uiPreferences.thumbnailSizeTier = tier
        applyActiveSourceLayoutPreferencesToPanelModel()
    }

    public func updateSort(field: SortField, ascending: Bool) async {
        panelModel.sortField = field
        panelModel.sortAscending = ascending
        if !panelModel.isRecentsModeActive,
           let activeSourceID = panelModel.activeSource?.id,
           let gIdx = snapshot.groups.firstIndex(where: { $0.id == activeGroup?.id }),
           let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == activeSourceID })
        {
            snapshot.groups[gIdx].sources[sIdx].preferredSortFieldOverride = field
            snapshot.groups[gIdx].sources[sIdx].preferredSortAscendingOverride = ascending
            panelModel.groups = snapshot.groups
            await persistSnapshotIfWritable()
        } else {
            uiPreferences.sortField = field
            uiPreferences.sortAscending = ascending
        }
        await reloadActiveSourceDirectory()
    }

    public func selectFolderSource(sourceID: UUID) async {
        panelModel.isRecentsModeActive = false
        panelModel.selectedSourceID = sourceID
        panelModel.currentSubfolderURL = nil
        panelModel.clearSelection()
        applyActiveSourceLayoutPreferencesToPanelModel()
        await reloadActiveSourceDirectory()
    }

    public func setFolderSourceLayoutOverride(
        sourceID: UUID,
        viewMode: PanelViewMode? = nil,
        sortField: SortField? = nil,
        sortAscending: Bool? = nil,
        thumbnailSizeTier: ThumbnailSizeTier? = nil
    ) async {
        for gIdx in snapshot.groups.indices {
            guard let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == sourceID }) else { continue }
            if let viewMode {
                snapshot.groups[gIdx].sources[sIdx].preferredViewModeOverride = viewMode
            }
            if let sortField {
                snapshot.groups[gIdx].sources[sIdx].preferredSortFieldOverride = sortField
            }
            if let sortAscending {
                snapshot.groups[gIdx].sources[sIdx].preferredSortAscendingOverride = sortAscending
            }
            if let thumbnailSizeTier {
                snapshot.groups[gIdx].sources[sIdx].preferredThumbnailSizeTierOverride = thumbnailSizeTier
            }
            await persistSnapshotIfWritable()
            syncSnapshotToPanelModel()
            if panelModel.activeSource?.id == sourceID {
                await reloadActiveSourceDirectory()
            }
            return
        }
    }

    public func clearFolderSourceLayoutOverride(sourceID: UUID) async {
        for gIdx in snapshot.groups.indices {
            guard let sIdx = snapshot.groups[gIdx].sources.firstIndex(where: { $0.id == sourceID }) else { continue }
            let folderName = snapshot.groups[gIdx].sources[sIdx].displayName
            snapshot.groups[gIdx].sources[sIdx].clearCustomLayoutOverrides()
            await persistSnapshotIfWritable()
            syncSnapshotToPanelModel()
            panelModel.statusBannerMessage = L10n.tr(
                "已重置「\(folderName)」的独立视图与排序记忆",
                "Reset custom view & sort memory for “\(folderName)”"
            )
            if panelModel.activeSource?.id == sourceID {
                await reloadActiveSourceDirectory()
            }
            return
        }
    }

    public func setFontDensityTier(_ tier: FontDensityTier) {
        panelModel.fontDensityTier = tier
        uiPreferences.fontDensityTier = tier
    }

    public func setHoverPreviewEnabled(_ enabled: Bool) {
        panelModel.hoverPreviewEnabled = enabled
        uiPreferences.hoverPreviewEnabled = enabled
        if !enabled {
            panelController.previewHostController.cancelHoverPreview(closeIfHoverMode: true)
        }
    }

    public func setHoverPreviewDelayMilliseconds(_ ms: Int) {
        let clamped = max(120, min(700, ms))
        panelModel.hoverPreviewDelayMilliseconds = clamped
        uiPreferences.hoverPreviewDelayMilliseconds = clamped
    }

    public func setShowDiagnosticsDrawer(_ show: Bool) {
        panelModel.showDiagnosticsDrawer = show
        uiPreferences.showDiagnosticsDrawer = show
    }

    public func clearAllThumbnailCaches() async {
        await previewEngine.evictThumbnailCache(olderThan: nil)
        try? await storageManager.clearThumbnailDiskCache()
        await refreshMaintenanceMetrics()
        panelModel.statusBannerMessage = L10n.tr("已清理缩略图内存与磁盘缓存", "Cleared thumbnail memory and disk caches")
    }

    public func restoreFromBackupURL(_ backupURL: URL) async {
        guard !isReadOnlyFutureSchemaMode else { return }
        do {
            let restored = try await storageManager.restoreBackup(from: backupURL)
            snapshot = restored.groups.isEmpty ? .makeDefault() : restored
            activeGroupID = snapshot.groups.first?.id
            panelModel.currentSubfolderURL = nil
            await verifyAndRestoreAllBookmarks()
            await triggerEngine.applyConfig(snapshot.triggerConfig)
            syncSnapshotToPanelModel()
            await reloadActiveSourceDirectory()
            await refreshMaintenanceMetrics()
            panelModel.statusBannerMessage = L10n.tr(
                "已恢复备份：\(backupURL.lastPathComponent)",
                "Restored backup: \(backupURL.lastPathComponent)"
            )
        } catch {
            panelModel.statusBannerMessage = L10n.tr("恢复备份失败", "Failed to restore backup")
        }
    }

    public func refreshMaintenanceMetrics() async {
        cachedThumbnailDiskBytes = await previewEngine.diskCacheSizeBytes()
        availableBackupURLs = await storageManager.listBackups()
    }

    public func presentSettingsWindow() {
        Task { @MainActor in
            await refreshMaintenanceMetrics()
        }
        let view = SettingsAndOnboardingView(coordinator: self)
        settingsWindowController.present(rootView: view)
    }

    public func setLanguagePreference(_ preference: AppLanguagePreference) {
        uiPreferences.languagePreference = preference
        languageRevision = L10n.revision
        panelModel.languageRevision = L10n.revision
        settingsWindowController.refreshLocalizedWindowTitle()
        panelController.refreshLocalizedMetadata()
        syncDiagnosticsToUI()
    }

    // MARK: - Phase 3 F-21: Local Offline Creator Tools Orchestration (Lazy-Loaded, Cancellable, Zero-Network)

    public func cancelActiveCreatorTool() {
        activeCreatorToolTask?.cancel()
        activeCreatorToolTask = nil
        if let loadedExecutor = _lazyCreatorToolsExecutor {
            Task {
                await loadedExecutor.cancelAllActiveExports()
            }
        }
        panelModel.activeCreatorToolTitle = nil
        panelModel.creatorToolProgress = 0.0
        panelModel.statusBannerMessage = L10n.tr("已取消创作者工具任务", "Creator Tool task cancelled")
    }

    @discardableResult
    public func runCreatorToolQuickAction(
        _ action: CreatorToolQuickAction,
        on nodes: [FileNode]
    ) async -> CreatorToolResult? {
        guard let primary = nodes.first else { return nil }
        activeCreatorToolTask?.cancel()

        let taskToRun: CreatorToolTask
        let urls = nodes.map(\.url)

        switch action {
        case .recognizeOCR:
            taskToRun = .recognizeTextOCR(imageURL: primary.url, languages: [])
        case .convertImageWebP80:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: .webp, quality: 0.80))
        case .convertImageJPEG80:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: .jpeg, quality: 0.80))
        case .convertImageHEIC82:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: .heic, quality: 0.82))
        case .convertImagePNGLossless:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: .png, quality: 1.0))
        case .resizeImageMax1920JPEG:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: .jpeg, quality: 0.82, maxPixelDimension: 1920))
        case .stripImageMetadata:
            taskToRun = .transformImages(urls: urls, options: ImageTransformOptions(format: nil, quality: 0.90, stripMetadata: true))
        case .extractAudioM4A:
            taskToRun = .transcodeMedia(url: primary.url, preset: .audioM4A)
        case .convertVideoToGIF:
            taskToRun = .transcodeMedia(url: primary.url, preset: .animatedGIF)
        case .compressVideoH2641080p:
            taskToRun = .transcodeMedia(url: primary.url, preset: .videoH2641080p)
        case .compressVideoHEVC720p:
            taskToRun = .transcodeMedia(url: primary.url, preset: .videoHEVC720p)
        case .inspectMediaMetadata:
            taskToRun = .inspectMediaMetadata(url: primary.url)
        }

        let executor = self.creatorToolsExecutor
        panelModel.activeCreatorToolTitle = action.displayTitle
        panelModel.creatorToolProgress = 0.02
        syncDiagnosticsToUI()

        var capturedResult: CreatorToolResult?
        let job = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await executor.execute(taskToRun) { [weak self] frac in
                    Task { @MainActor [weak self] in
                        guard let self, self.panelModel.activeCreatorToolTitle != nil else { return }
                        self.panelModel.creatorToolProgress = max(0.02, min(1.0, frac))
                    }
                }
                guard !Task.isCancelled else { return }
                capturedResult = res
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0

                if let extractedText = res.extractedText, !extractedText.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(extractedText, forType: .string)
                    let cardTitle = (action == .recognizeOCR)
                        ? L10n.tr("本地 OCR 识别结果", "Local OCR Extracted Text")
                        : L10n.tr("音视频编解码元数据", "Media Codec Metadata")
                    let lineCount = extractedText.components(separatedBy: .newlines).count
                    let subtitle = L10n.tr(
                        "已自动复制 · \(lineCount) 行 · \(res.durationMilliseconds)ms 离线完成",
                        "Copied · \(lineCount) lines · \(res.durationMilliseconds)ms offline"
                    )
                    self.panelModel.creatorToolInspectorResult = CreatorToolInspectorPayload(
                        title: cardTitle,
                        subtitle: subtitle,
                        contentText: extractedText,
                        sourceURL: primary.url
                    )
                    self.panelModel.statusBannerMessage = "\(cardTitle) — \(subtitle)"
                } else if !res.producedURLs.isEmpty {
                    let parentDirs = Set(res.producedURLs.map { $0.deletingLastPathComponent().standardizedFileURL })
                    for dir in parentDirs {
                        await self.fileIndexEngine.invalidateCache(for: dir)
                    }
                    await self.reloadActiveSourceDirectory()
                    let producedIDs = Set(res.producedURLs.map { $0.standardizedFileURL.path })
                    if let firstProduced = res.producedURLs.first?.standardizedFileURL.path {
                        self.panelModel.selectedNodeIDs = producedIDs
                        self.panelModel.selectedNodeID = firstProduced
                    }
                    if res.producedURLs.count == 1, let only = res.producedURLs.first {
                        self.panelModel.statusBannerMessage = L10n.tr(
                            "离线生成「\(only.lastPathComponent)」(\(res.durationMilliseconds)ms)",
                            "Created “\(only.lastPathComponent)” offline (\(res.durationMilliseconds)ms)"
                        )
                    } else {
                        self.panelModel.statusBannerMessage = L10n.tr(
                            "离线批量生成 \(res.producedURLs.count) 个文件 (\(res.durationMilliseconds)ms)",
                            "Created \(res.producedURLs.count) files offline (\(res.durationMilliseconds)ms)"
                        )
                    }
                }
                self.syncDiagnosticsToUI()
            } catch CreatorToolError.cancelled {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
                self.panelModel.statusBannerMessage = L10n.tr("已取消创作者工具任务", "Creator Tool task cancelled")
            } catch is CancellationError {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
            } catch CreatorToolError.ocrRecognitionEmpty {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
                self.panelModel.statusBannerMessage = L10n.tr("未在图片中识别到可提取文字", "No recognizable text found in image")
            } catch CreatorToolError.unsupportedInputFormat(let badURL) {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
                self.panelModel.statusBannerMessage = L10n.tr(
                    "不支持的输入格式：\(badURL.lastPathComponent)",
                    "Unsupported input format: \(badURL.lastPathComponent)"
                )
            } catch CreatorToolError.exportSessionFailed(let detail) {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
                self.panelModel.statusBannerMessage = L10n.tr(
                    "离线处理未完成：\(detail)",
                    "Offline processing failed: \(detail)"
                )
            } catch {
                self.panelModel.activeCreatorToolTitle = nil
                self.panelModel.creatorToolProgress = 0.0
                self.panelModel.statusBannerMessage = L10n.tr(
                    "离线处理异常：\(error.localizedDescription)",
                    "Offline tool error: \(error.localizedDescription)"
                )
            }
        }
        activeCreatorToolTask = job
        await job.value
        return capturedResult
    }

    // MARK: - Phase 4 F-24 / F-26 / F-27 Daily-Driver Product Evolution APIs

    @discardableResult
    public func setMainHotKey(keyCode: UInt32?, modifiers: UInt32?) async -> Bool {
        let prevCode = snapshot.triggerConfig.hotKeyCode
        let prevMods = snapshot.triggerConfig.hotKeyModifiers
        let wasPreviouslyRegistered = triggerEngine.diagnostics.isHotKeyRegistered

        if let keyCode {
            let mods = modifiers ?? 0
            guard CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: keyCode, modifiers: mods) else {
                panelModel.statusBannerMessage = L10n.tr(
                    "无效快捷键：请包含 ⌘ / ⌥ / ⌃ 修饰键或使用功能键 F1–F20",
                    "Invalid hotkey: include ⌘ / ⌥ / ⌃ modifier or use F1–F20"
                )
                return false
            }
            if let qjCode = snapshot.triggerConfig.quickJumpHotKeyCode,
               qjCode == keyCode,
               (snapshot.triggerConfig.quickJumpHotKeyModifiers ?? 0) == mods
            {
                panelModel.statusBannerMessage = L10n.tr(
                    "快捷键冲突：该组合键已分配给 Quick Jump 径向菜单",
                    "Hotkey conflict: already assigned to Quick Jump radial menu"
                )
                return false
            }
            snapshot.triggerConfig.hotKeyCode = keyCode
            snapshot.triggerConfig.hotKeyModifiers = mods
        } else {
            snapshot.triggerConfig.hotKeyCode = nil
            snapshot.triggerConfig.hotKeyModifiers = nil
        }

        await applyAndPersistTriggerConfig()
        triggerDiagnostics = triggerEngine.diagnostics

        if keyCode != nil && !triggerDiagnostics.isHotKeyRegistered {
            if wasPreviouslyRegistered, let prevCode {
                snapshot.triggerConfig.hotKeyCode = prevCode
                snapshot.triggerConfig.hotKeyModifiers = prevMods
                await applyAndPersistTriggerConfig()
                triggerDiagnostics = triggerEngine.diagnostics
                panelModel.statusBannerMessage = L10n.tr(
                    "快捷键被系统或其他应用占用，已自动恢复原快捷键",
                    "Shortcut is reserved by macOS or another app — restored previous hotkey"
                )
            } else {
                panelModel.statusBannerMessage = L10n.tr(
                    "快捷键可能与系统或其他应用冲突，当前未能激活",
                    "Shortcut conflicts with macOS or another app and could not be activated"
                )
            }
            syncDiagnosticsToUI()
            return false
        }

        syncDiagnosticsToUI()
        return true
    }

    public func resetMainHotKeyToDefault() async {
        _ = await setMainHotKey(
            keyCode: TriggerConfig.defaultHotKeyCode,
            modifiers: TriggerConfig.defaultHotKeyModifiers
        )
    }

    public func setHotKeyInteractionMode(_ mode: HotKeyInteractionMode) async {
        snapshot.triggerConfig.hotKeyInteractionMode = mode
        currentHotKeyPressOpenedPanel = false
        pendingHoldToPeekDismissAfterDrag = false
        await applyAndPersistTriggerConfig()
    }

    @discardableResult
    public func setQuickJumpCustomHotKey(keyCode: UInt32?, modifiers: UInt32?) async -> Bool {
        let prevCode = snapshot.triggerConfig.quickJumpHotKeyCode
        let prevMods = snapshot.triggerConfig.quickJumpHotKeyModifiers
        let wasPreviouslyRegistered = triggerEngine.diagnostics.isQuickJumpHotKeyRegistered

        if let keyCode {
            let mods = modifiers ?? 0
            guard CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: keyCode, modifiers: mods) else {
                panelModel.statusBannerMessage = L10n.tr(
                    "无效快捷键：请包含 ⌘ / ⌥ / ⌃ 修饰键或使用功能键 F1–F20",
                    "Invalid hotkey: include ⌘ / ⌥ / ⌃ modifier or use F1–F20"
                )
                return false
            }
            if let mainCode = snapshot.triggerConfig.hotKeyCode,
               mainCode == keyCode,
               (snapshot.triggerConfig.hotKeyModifiers ?? 0) == mods
            {
                panelModel.statusBannerMessage = L10n.tr(
                    "快捷键冲突：该组合键已分配给主悬浮面板",
                    "Hotkey conflict: already assigned to Main Floating Panel"
                )
                return false
            }
            snapshot.triggerConfig.quickJumpHotKeyCode = keyCode
            snapshot.triggerConfig.quickJumpHotKeyModifiers = mods
        } else {
            snapshot.triggerConfig.quickJumpHotKeyCode = nil
            snapshot.triggerConfig.quickJumpHotKeyModifiers = nil
        }

        await applyAndPersistTriggerConfig()
        triggerDiagnostics = triggerEngine.diagnostics

        if keyCode != nil && !triggerDiagnostics.isQuickJumpHotKeyRegistered {
            if wasPreviouslyRegistered, let prevCode {
                snapshot.triggerConfig.quickJumpHotKeyCode = prevCode
                snapshot.triggerConfig.quickJumpHotKeyModifiers = prevMods
                await applyAndPersistTriggerConfig()
                triggerDiagnostics = triggerEngine.diagnostics
                panelModel.statusBannerMessage = L10n.tr(
                    "Quick Jump 快捷键冲突，已自动恢复原快捷键",
                    "Quick Jump shortcut conflict — restored previous hotkey"
                )
            }
            syncDiagnosticsToUI()
            return false
        }

        syncDiagnosticsToUI()
        return true
    }

    public func resetQuickJumpHotKeyToDefault() async {
        _ = await setQuickJumpCustomHotKey(
            keyCode: TriggerConfig.defaultQuickJumpHotKeyCode,
            modifiers: TriggerConfig.defaultQuickJumpHotKeyModifiers
        )
    }

    public func addExcludedAppBundleID(_ bundleID: String) async {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != Bundle.main.bundleIdentifier,
              trimmed != "com.folderslice.app"
        else {
            return
        }
        snapshot.triggerConfig.excludedBundleIDs.insert(trimmed)
        await applyAndPersistTriggerConfig()
    }

    public func removeExcludedAppBundleID(_ bundleID: String) async {
        snapshot.triggerConfig.excludedBundleIDs.remove(bundleID)
        await applyAndPersistTriggerConfig()
    }

    public func promptAndAddExcludedApplicationBundles() async {
        let appURLs = permissionsManager.presentApplicationBundleOpenPanel(
            title: L10n.tr("选择要加入边缘唤醒免打扰名单的应用 (.app)", "Choose Apps to Exclude from Edge Wake (.app)"),
            prompt: L10n.tr("添加免打扰应用", "Add Excluded App")
        )
        var didChange = false
        for url in appURLs {
            if let bundleID = Bundle(url: url)?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !bundleID.isEmpty,
               bundleID != Bundle.main.bundleIdentifier,
               bundleID != "com.folderslice.app"
            {
                snapshot.triggerConfig.excludedBundleIDs.insert(bundleID)
                didChange = true
            }
        }
        if didChange {
            await applyAndPersistTriggerConfig()
        }
    }

    public func toggleRecentsMode() async {
        await setRecentsMode(!panelModel.isRecentsModeActive)
    }

    public func setRecentsMode(_ active: Bool) async {
        guard panelModel.isRecentsModeActive != active else { return }
        panelModel.isRecentsModeActive = active
        panelModel.selectedNodeID = nil
        await reloadActiveSourceDirectory()
    }

    @discardableResult
    public func copyNodesToFileClipboard(_ nodes: [FileNode]) -> Int {
        let localURLs = nodes.filter(\.isLocalMaterialized).map(\.url)
        let count = panelController.dragDropCoordinator.copyFileURLs(localURLs, to: fileClipboardPasteboard)
        if count > 0 {
            panelModel.statusBannerMessage = L10n.tr(
                "已拷贝 \(count) 个项目至剪贴板（可跨应用粘贴或按 ⌘V / ⌥⌘V）",
                "Copied \(count) item(s) to clipboard (⌘V to paste · ⌥⌘V to move)"
            )
        }
        return count
    }

    public func canPasteFilesFromClipboard() -> Bool {
        !panelController.dragDropCoordinator.readFileURLs(from: fileClipboardPasteboard).isEmpty
    }

    @discardableResult
    public func pasteFilesFromClipboard(moveInsteadOfCopy: Bool) -> Bool {
        guard !panelModel.isRecentsModeActive,
              let source = panelModel.activeSource,
              panelModel.brokenSourceReasons[source.id] == nil,
              let destURL = panelModel.activeBrowseDirectoryURL?.standardizedFileURL
        else {
            if panelModel.isRecentsModeActive {
                panelModel.statusBannerMessage = L10n.tr(
                    "请先退出「最近」聚合视图进入具体目标目录后再粘贴",
                    "Exit Recents view into a specific destination folder before pasting"
                )
            }
            return false
        }

        let urls = panelController.dragDropCoordinator.readFileURLs(from: fileClipboardPasteboard)
        if urls.isEmpty {
            // Phase 5 F-30: 当剪贴板不含本地实体文件 URL 且用户按下 ⌘V（非移动）时，若剪贴板内有截图或复制的内存图片，自动一键离线落盘！
            if !moveInsteadOfCopy,
               case .inMemoryImage = panelController.dragDropCoordinator.inspectClipboard(from: fileClipboardPasteboard)
            {
                let targetFormat = uiPreferences.scratchpadImageFormat
                launchTrackedUIAction { coordinator in
                    _ = await coordinator.materializeClipboardImage(format: targetFormat)
                }
                return true
            }
            return false
        }

        // 同目录内 ⌘C -> ⌘V 粘贴副本（对齐 macOS Finder 习惯：直接原地生成不重名副本）
        let allImmediateChildren = urls.allSatisfy {
            $0.standardizedFileURL.deletingLastPathComponent().standardizedFileURL == destURL
        }
        if allImmediateChildren {
            if moveInsteadOfCopy {
                panelModel.statusBannerMessage = L10n.tr("项目已位于当前目录中", "Items are already in this folder")
                return false
            }
            let stubNodes = urls.map { Self.buildLightweightNode(for: $0) }
            launchTrackedUIAction { coordinator in
                _ = await coordinator.duplicateNodesInPlace(stubNodes)
            }
            return true
        }

        let modifiers: NSEvent.ModifierFlags = moveInsteadOfCopy ? [.command] : [.option]
        let accepted = handleInboundDrop(urls: urls, into: destURL, modifiers: modifiers)
        if !accepted && panelModel.statusBannerMessage == nil {
            panelModel.statusBannerMessage = L10n.tr(
                "无法将文件夹粘贴或移动到其自身或子目录中",
                "Cannot paste or move a folder into itself or its subfolder"
            )
        }
        return accepted
    }

    @discardableResult
    public func duplicateNodesInPlace(_ nodes: [FileNode]) async -> [URL] {
        let localURLs = nodes.filter(\.isLocalMaterialized).map(\.url)
        guard !localURLs.isEmpty else { return [] }
        do {
            let created = try await panelController.dragDropCoordinator.duplicateItemsAsync(at: localURLs)
            let parentDirs = Set(created.map { $0.deletingLastPathComponent().standardizedFileURL })
            for dir in parentDirs {
                await fileIndexEngine.invalidateCache(for: dir)
            }
            await reloadActiveSourceDirectory()
            if !created.isEmpty {
                let ids = Set(created.map(\.path))
                panelModel.selectedNodeIDs = ids
                panelModel.selectedNodeID = created.first?.path
                panelModel.statusBannerMessage = (created.count == 1)
                    ? L10n.tr("已创建副本「\(created[0].lastPathComponent)」", "Duplicated “\(created[0].lastPathComponent)”")
                    : L10n.tr("已创建 \(created.count) 个项目的副本", "Duplicated \(created.count) items")
            }
            return created
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "创建副本失败：目标目录不可写",
                "Failed to duplicate item(s): directory is not writable"
            )
            return []
        }
    }

    public func toggleFinderTagColor(_ color: FinderTagColor, on nodes: [FileNode]) async {
        let localURLs = nodes.filter(\.isLocalMaterialized).map(\.url)
        guard !localURLs.isEmpty else { return }
        do {
            let didAdd = try panelController.dragDropCoordinator.toggleFinderTagColor(color, on: localURLs)
            refreshResolvedPinnedNodes(matching: localURLs)
            let parentDirs = Set(localURLs.map { $0.deletingLastPathComponent().standardizedFileURL })
            for dir in parentDirs {
                await fileIndexEngine.invalidateCache(for: dir)
            }
            await reloadActiveSourceDirectory()
            panelModel.statusBannerMessage = didAdd
                ? L10n.tr("已标记 Finder 标签「\(color.displayName)」", "Applied Finder tag “\(color.displayName)”")
                : L10n.tr("已移除 Finder 标签「\(color.displayName)」", "Removed Finder tag “\(color.displayName)”")
        } catch {
            panelModel.statusBannerMessage = L10n.tr("更新 Finder 标签失败", "Failed to update Finder tag")
        }
    }

    public func clearFinderTagColors(on nodes: [FileNode]) async {
        let localURLs = nodes.filter(\.isLocalMaterialized).map(\.url)
        guard !localURLs.isEmpty else { return }
        do {
            try panelController.dragDropCoordinator.clearFinderTagColors(on: localURLs)
            refreshResolvedPinnedNodes(matching: localURLs)
            let parentDirs = Set(localURLs.map { $0.deletingLastPathComponent().standardizedFileURL })
            for dir in parentDirs {
                await fileIndexEngine.invalidateCache(for: dir)
            }
            await reloadActiveSourceDirectory()
            panelModel.statusBannerMessage = L10n.tr("已清除颜色标签", "Cleared Finder color tags")
        } catch {
            panelModel.statusBannerMessage = L10n.tr("清除 Finder 标签失败", "Failed to clear Finder color tags")
        }
    }

    private func refreshResolvedPinnedNodes(matching mutatedURLs: [URL]) {
        let standardizedSet = Set(mutatedURLs.map { $0.standardizedFileURL.path })
        guard !standardizedSet.isEmpty else { return }
        for (pinID, existingNode) in Array(panelModel.resolvedPinnedNodes) {
            let stdPath = existingNode.url.standardizedFileURL.path
            if standardizedSet.contains(stdPath) {
                panelModel.resolvedPinnedNodes[pinID] = Self.buildLightweightNode(for: existingNode.url)
            }
        }
    }

    public func openNode(_ node: FileNode, withApplicationAt appURL: URL) {
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([node.url], withApplicationAt: appURL, configuration: config)
    }

    // MARK: - Phase 5 F-28 / F-30 / F-31: Workspace Profile Import/Export, Clipboard Scratchpad & System Services / URL Scheme

    public func setScratchpadDefaultImageFormat(_ format: ScratchpadImageFormat) {
        uiPreferences.scratchpadImageFormat = format
        panelModel.scratchpadDefaultImageFormat = format
    }

    public func inspectClipboardScratchpad(from pasteboard: NSPasteboard? = nil) -> ClipboardScratchpadInspection {
        panelController.dragDropCoordinator.inspectClipboard(from: pasteboard ?? fileClipboardPasteboard)
    }

    public func inspectClipboardCompanionTextCount(from pasteboard: NSPasteboard? = nil) -> Int? {
        panelController.dragDropCoordinator.extractCompanionTextCharacterCount(from: pasteboard ?? fileClipboardPasteboard)
    }

    @discardableResult
    public func materializeClipboardImage(
        format: ScratchpadImageFormat? = nil,
        customBaseFileName: String? = nil,
        from pasteboard: NSPasteboard? = nil
    ) async -> URL? {
        guard let rawImageData = panelController.dragDropCoordinator.extractInMemoryImageData(
            from: pasteboard ?? fileClipboardPasteboard
        ) else {
            if panelModel.isRecentsModeActive {
                panelModel.statusBannerMessage = L10n.tr(
                    "请先退出「最近」聚合视图进入具体目标目录后再落盘剪贴板图片",
                    "Exit Recents view into a specific folder before saving clipboard image"
                )
            } else {
                panelModel.statusBannerMessage = L10n.tr(
                    "剪贴板中未检测到可落盘的内存图片",
                    "No in-memory image found on clipboard"
                )
            }
            return nil
        }
        return await materializeClipboardImageData(
            rawImageData,
            format: format,
            customBaseFileName: customBaseFileName
        )
    }

    @discardableResult
    public func materializeClipboardImageData(
        _ rawImageData: Data,
        format: ScratchpadImageFormat? = nil,
        customBaseFileName: String? = nil
    ) async -> URL? {
        guard !panelModel.isRecentsModeActive,
              let source = panelModel.activeSource,
              panelModel.brokenSourceReasons[source.id] == nil,
              let destURL = panelModel.activeBrowseDirectoryURL?.standardizedFileURL
        else {
            if panelModel.isRecentsModeActive {
                panelModel.statusBannerMessage = L10n.tr(
                    "请先退出「最近」聚合视图进入具体目标目录后再落盘剪贴板图片",
                    "Exit Recents view into a specific folder before saving clipboard image"
                )
            }
            return nil
        }

        let chosenFormat = format ?? uiPreferences.scratchpadImageFormat
        let exportFormat: ExportImageFormat
        let quality: Double
        switch chosenFormat {
        case .png:
            exportFormat = .png
            quality = 1.0
        case .webp:
            exportFormat = .webp
            quality = 0.85
        case .jpeg:
            exportFormat = .jpeg
            quality = 0.88
        }

        let baseName = customBaseFileName ?? Self.makeTimestampedScratchpadStem(prefix: "Clipboard")
        let executor = self.creatorToolsExecutor
        do {
            let res = try await executor.execute(
                .materializeImageData(
                    imageData: rawImageData,
                    destinationDirectory: destURL,
                    baseFileName: baseName,
                    format: exportFormat,
                    quality: quality
                ),
                progress: { _ in }
            )
            guard let createdURL = res.producedURLs.first?.standardizedFileURL else {
                return nil
            }
            await fileIndexEngine.invalidateCache(for: destURL)
            await reloadActiveSourceDirectory()
            panelModel.selectSingle(createdURL.path)
            panelModel.statusBannerMessage = L10n.tr(
                "已将剪贴板图片保存为「\(createdURL.lastPathComponent)」(\(res.durationMilliseconds)ms)",
                "Saved clipboard image as “\(createdURL.lastPathComponent)” (\(res.durationMilliseconds)ms)"
            )
            syncDiagnosticsToUI()
            return createdURL
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "剪贴板图片落盘失败：\(error.localizedDescription)",
                "Failed to save clipboard image: \(error.localizedDescription)"
            )
            return nil
        }
    }

    @discardableResult
    public func materializeClipboardText(
        format: ScratchpadTextFormat = .markdown,
        customBaseFileName: String? = nil,
        from pasteboard: NSPasteboard? = nil
    ) async -> URL? {
        guard let text = panelController.dragDropCoordinator.extractInMemoryText(
            from: pasteboard ?? fileClipboardPasteboard
        ) else {
            if panelModel.isRecentsModeActive {
                panelModel.statusBannerMessage = L10n.tr(
                    "请先退出「最近」聚合视图进入具体目标目录后再保存剪贴板文本",
                    "Exit Recents view into a specific folder before saving clipboard text"
                )
            } else {
                panelModel.statusBannerMessage = L10n.tr(
                    "剪贴板中未检测到可保存的文本内容",
                    "No plain text found on clipboard"
                )
            }
            return nil
        }
        return await materializeClipboardTextContent(
            text,
            format: format,
            customBaseFileName: customBaseFileName
        )
    }

    @discardableResult
    public func materializeClipboardTextContent(
        _ text: String,
        format: ScratchpadTextFormat = .markdown,
        customBaseFileName: String? = nil
    ) async -> URL? {
        guard !panelModel.isRecentsModeActive,
              let source = panelModel.activeSource,
              panelModel.brokenSourceReasons[source.id] == nil,
              let destURL = panelModel.activeBrowseDirectoryURL?.standardizedFileURL
        else {
            if panelModel.isRecentsModeActive {
                panelModel.statusBannerMessage = L10n.tr(
                    "请先退出「最近」聚合视图进入具体目标目录后再保存剪贴板文本",
                    "Exit Recents view into a specific folder before saving clipboard text"
                )
            }
            return nil
        }

        let baseName = customBaseFileName ?? Self.makeTimestampedScratchpadStem(prefix: "Clipboard_Note")
        do {
            let createdURL = try await panelController.dragDropCoordinator.writeTextScratchpadFileAsync(
                text: text,
                to: destURL,
                baseFileName: baseName,
                fileExtension: format.fileExtension
            )
            await fileIndexEngine.invalidateCache(for: destURL)
            await reloadActiveSourceDirectory()
            panelModel.selectSingle(createdURL.path)
            panelModel.statusBannerMessage = L10n.tr(
                "已将剪贴板文本保存为「\(createdURL.lastPathComponent)」",
                "Saved clipboard text as “\(createdURL.lastPathComponent)”"
            )
            return createdURL
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "剪贴板文本保存失败：目标目录不可写",
                "Failed to save clipboard text: destination folder is not writable"
            )
            return nil
        }
    }

    private static func makeTimestampedScratchpadStem(prefix: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)_\(formatter.string(from: now))"
    }

    /// 导出脱敏跨设备工作台配置方案 JSON（彻底剥离二进制 `bookmarkData`，将用户目录路径转换为 `~/...` 提示路径）。
    public func exportSanitizedWorkspaceProfileData(
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    ) throws -> Data {
        let resolvedSourcePaths = panelModel.resolvedSourceURLs.mapValues { $0.standardizedFileURL.path }
        let resolvedPinnedPaths = panelModel.resolvedPinnedNodes.mapValues { $0.url.standardizedFileURL.path }
        let rawVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.3.0"
        let profile = SanitizedWorkspaceProfile.fromSnapshot(
            snapshot,
            resolvedSourcePaths: resolvedSourcePaths,
            resolvedPinnedPaths: resolvedPinnedPaths,
            appMarketingVersion: rawVersion,
            homeDirectoryPath: homeDirectoryPath
        )
        return try profile.encodePrettyJSON()
    }

    /// 导入脱敏工作台配置方案（支持 `.merge` 合并追加与 `.replace` 全量替换；自动重绑本机存在且可签发书签的目录，缺失或沙盒待授权项自动标记为待一键重定位状态）。
    @discardableResult
    public func importSanitizedWorkspaceProfile(
        from data: Data,
        mode: WorkspaceProfileImportMode,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    ) async throws -> WorkspaceProfileImportSummary {
        if isReadOnlyFutureSchemaMode {
            throw StorageError.unsupportedFutureSchema(
                found: snapshot.schemaVersion,
                supported: AppStorageSnapshot.currentSchemaVersion
            )
        }

        let profile = try SanitizedWorkspaceProfile.decode(from: data)
        var autoBoundSources = 0
        var pendingRelinkSources = 0
        var autoBoundPins = 0
        var pendingRelinkPins = 0
        var newlyWatchedURLs: [URL] = []

        let wasActiveGroupCompletelyEmpty: Bool = {
            guard mode == .merge, let currentActive = activeGroup else { return false }
            return currentActive.sources.isEmpty && currentActive.pinnedItems.isEmpty
        }()

        if mode == .replace {
            panelController.previewHostController.closePreview()
            await fileIndexEngine.stopAllWatching()
            permissionsManager.stopAllSecurityScopes()
            panelModel.resolvedSourceURLs.removeAll()
            panelModel.brokenSourceReasons.removeAll()
            panelModel.resolvedPinnedNodes.removeAll()
            panelModel.brokenPinnedReasons.removeAll()
            panelModel.currentSubfolderURL = nil
            panelModel.renamingNodeID = nil
            panelModel.renameDraftText = ""
            panelModel.pendingDropConflict = nil
            panelModel.clearSelection()
            panelModel.isRecentsModeActive = false
        }

        let existingGroupIDs: Set<UUID> = (mode == .merge)
            ? Set(snapshot.groups.map(\.id))
            : []
        var occupiedMultiSlotIndices: [ScreenEdge: Set<Int>] = [:]
        if mode == .merge {
            for grp in snapshot.groups {
                if case .multiSlot(let edge) = grp.preferredDockMode {
                    occupiedMultiSlotIndices[edge, default: []].insert(max(0, grp.multiSlotIndex))
                }
            }
        }
        var remappedGroupIDs: [UUID: UUID] = [:]
        var builtGroups: [FolderGroup] = []
        var usedGroupIDs = existingGroupIDs

        for (offset, sanitizedGroup) in profile.groups.enumerated() {
            let finalGroupID: UUID
            if usedGroupIDs.contains(sanitizedGroup.id) {
                finalGroupID = UUID()
            } else {
                finalGroupID = sanitizedGroup.id
            }
            usedGroupIDs.insert(finalGroupID)
            remappedGroupIDs[sanitizedGroup.id] = finalGroupID

            var builtSources: [FolderSource] = []
            for srcProfile in sanitizedGroup.sources {
                let expandedPath = WorkspaceProfilePortablePath.expandTildePath(
                    srcProfile.portablePathHint,
                    homeDirectoryPath: homeDirectoryPath
                )
                let expandedURL = URL(fileURLWithPath: expandedPath).standardizedFileURL
                let srcID = UUID()

                var isDir: ObjCBool = false
                let existsAsPlainDir: Bool = {
                    guard FileManager.default.fileExists(atPath: expandedURL.path, isDirectory: &isDir),
                          isDir.boolValue
                    else { return false }
                    let isPkg = FileIndexEngine.isKnownPackageExtension(expandedURL.pathExtension)
                        || ((try? expandedURL.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                    return !isPkg
                }()

                if existsAsPlainDir,
                   let liveBookmarkData = try? permissionsManager.createBookmark(for: expandedURL)
                {
                    _ = permissionsManager.beginAccessingSecurityScope(for: expandedURL)
                    let record = BookmarkRecord(
                        bookmarkData: liveBookmarkData,
                        lastKnownPath: expandedURL.path,
                        lastVerifiedAt: Date(),
                        isStale: false
                    )
                    let folderSource = FolderSource(
                        id: srcID,
                        displayName: srcProfile.displayName.isEmpty ? expandedURL.lastPathComponent : srcProfile.displayName,
                        bookmark: record,
                        isDefaultExpanded: srcProfile.isDefaultExpanded,
                        excludedPatterns: srcProfile.excludedPatterns,
                        preferredViewModeOverride: srcProfile.preferredViewModeOverride,
                        preferredSortFieldOverride: srcProfile.preferredSortFieldOverride,
                        preferredSortAscendingOverride: srcProfile.preferredSortAscendingOverride,
                        preferredThumbnailSizeTierOverride: srcProfile.preferredThumbnailSizeTierOverride
                    )
                    builtSources.append(folderSource)
                    panelModel.resolvedSourceURLs[srcID] = expandedURL
                    panelModel.brokenSourceReasons.removeValue(forKey: srcID)
                    newlyWatchedURLs.append(expandedURL)
                    autoBoundSources += 1
                } else {
                    let record = BookmarkRecord(
                        bookmarkData: Data(),
                        lastKnownPath: expandedURL.path,
                        lastVerifiedAt: Date(),
                        isStale: true
                    )
                    let folderSource = FolderSource(
                        id: srcID,
                        displayName: srcProfile.displayName.isEmpty ? expandedURL.lastPathComponent : srcProfile.displayName,
                        bookmark: record,
                        isDefaultExpanded: srcProfile.isDefaultExpanded,
                        excludedPatterns: srcProfile.excludedPatterns,
                        preferredViewModeOverride: srcProfile.preferredViewModeOverride,
                        preferredSortFieldOverride: srcProfile.preferredSortFieldOverride,
                        preferredSortAscendingOverride: srcProfile.preferredSortAscendingOverride,
                        preferredThumbnailSizeTierOverride: srcProfile.preferredThumbnailSizeTierOverride
                    )
                    builtSources.append(folderSource)
                    panelModel.brokenSourceReasons[srcID] = L10n.tr(
                        "从配置方案导入，请点击「重新定位」授权目录",
                        "Imported from profile — click Relocate to authorize folder"
                    )
                    pendingRelinkSources += 1
                }
            }

            var builtPins: [PinnedItem] = []
            for (pinOffset, pinProfile) in sanitizedGroup.pinnedItems.enumerated() {
                let expandedPath = WorkspaceProfilePortablePath.expandTildePath(
                    pinProfile.portablePathHint,
                    homeDirectoryPath: homeDirectoryPath
                )
                let expandedURL = URL(fileURLWithPath: expandedPath).standardizedFileURL
                let pinID = UUID()

                if FileManager.default.fileExists(atPath: expandedURL.path),
                   let liveBookmarkData = try? permissionsManager.createBookmark(for: expandedURL)
                {
                    _ = permissionsManager.beginAccessingSecurityScope(for: expandedURL)
                    let record = BookmarkRecord(
                        bookmarkData: liveBookmarkData,
                        lastKnownPath: expandedURL.path,
                        lastVerifiedAt: Date(),
                        isStale: false
                    )
                    let node = Self.buildLightweightNode(for: expandedURL)
                    let pinned = PinnedItem(
                        id: pinID,
                        groupID: finalGroupID,
                        bookmark: record,
                        customLabel: pinProfile.customLabel ?? node.name,
                        sortOrder: pinOffset
                    )
                    builtPins.append(pinned)
                    panelModel.resolvedPinnedNodes[pinID] = node
                    panelModel.brokenPinnedReasons.removeValue(forKey: pinID)
                    autoBoundPins += 1
                } else {
                    let record = BookmarkRecord(
                        bookmarkData: Data(),
                        lastKnownPath: expandedURL.path,
                        lastVerifiedAt: Date(),
                        isStale: true
                    )
                    let fallbackLabel = pinProfile.customLabel
                        ?? (expandedURL.lastPathComponent.isEmpty ? pinProfile.portablePathHint : expandedURL.lastPathComponent)
                    let pinned = PinnedItem(
                        id: pinID,
                        groupID: finalGroupID,
                        bookmark: record,
                        customLabel: fallbackLabel,
                        sortOrder: pinOffset
                    )
                    builtPins.append(pinned)
                    panelModel.brokenPinnedReasons[pinID] = L10n.tr(
                        "从配置方案导入，请点击重新定位原文件",
                        "Imported from profile — click to relocate item"
                    )
                    pendingRelinkPins += 1
                }
            }

            let baseSortOrder = (mode == .merge) ? (snapshot.groups.count + offset) : offset
            let safeSymbol = sanitizedGroup.symbolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "folder.fill"
                : sanitizedGroup.symbolName
            let safeName = sanitizedGroup.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? L10n.tr("导入分组 \(offset + 1)", "Imported Group \(offset + 1)")
                : sanitizedGroup.name

            var effectiveMultiSlotIndex = max(0, sanitizedGroup.multiSlotIndex)
            if case .multiSlot(let edge) = sanitizedGroup.preferredDockMode {
                while occupiedMultiSlotIndices[edge, default: []].contains(effectiveMultiSlotIndex) {
                    effectiveMultiSlotIndex += 1
                }
                occupiedMultiSlotIndices[edge, default: []].insert(effectiveMultiSlotIndex)
            }

            builtGroups.append(
                FolderGroup(
                    id: finalGroupID,
                    name: safeName,
                    symbolName: safeSymbol,
                    sortOrder: baseSortOrder,
                    sources: builtSources,
                    pinnedItems: builtPins,
                    preferredViewMode: sanitizedGroup.preferredViewMode,
                    preferredDockMode: sanitizedGroup.preferredDockMode,
                    multiSlotIndex: effectiveMultiSlotIndex
                )
            )
        }

        if mode == .replace {
            snapshot.groups = builtGroups.isEmpty ? AppStorageSnapshot.makeDefault().groups : builtGroups
            var sanitizedTrigger = Self.sanitizeImportedTriggerConfig(profile.triggerConfig)
            sanitizedTrigger.excludedBundleIDs.remove("com.folderslice.app")
            if let selfBid = Bundle.main.bundleIdentifier {
                sanitizedTrigger.excludedBundleIDs.remove(selfBid)
            }
            snapshot.triggerConfig = sanitizedTrigger
            snapshot.conflictPolicy = profile.conflictPolicy
            snapshot.appContextRules = []
        } else {
            snapshot.groups.append(contentsOf: builtGroups)
            for idx in snapshot.groups.indices {
                snapshot.groups[idx].sortOrder = idx
            }
            for bid in profile.triggerConfig.excludedBundleIDs
                where !bid.isEmpty && bid != "com.folderslice.app" && bid != Bundle.main.bundleIdentifier
            {
                snapshot.triggerConfig.excludedBundleIDs.insert(bid)
            }
        }

        let allValidGroupIDs = Set(snapshot.groups.map(\.id))
        let rulesCountBeforeImport = snapshot.appContextRules.count
        for rawRule in profile.appContextRules {
            let cleanBid = rawRule.targetBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanBid.isEmpty,
                  cleanBid != "com.folderslice.app",
                  cleanBid != Bundle.main.bundleIdentifier
            else { continue }
            let mappedGroupID = remappedGroupIDs[rawRule.targetGroupID] ?? rawRule.targetGroupID
            guard allValidGroupIDs.contains(mappedGroupID) else { continue }

            if let existingIdx = snapshot.appContextRules.firstIndex(where: { $0.targetBundleID == cleanBid }) {
                if mode == .replace {
                    snapshot.appContextRules[existingIdx] = AppContextRule(
                        targetBundleID: cleanBid,
                        targetAppName: rawRule.targetAppName.isEmpty ? cleanBid : rawRule.targetAppName,
                        targetGroupID: mappedGroupID,
                        isEnabled: rawRule.isEnabled,
                        priority: rawRule.priority
                    )
                }
            } else {
                snapshot.appContextRules.append(
                    AppContextRule(
                        targetBundleID: cleanBid,
                        targetAppName: rawRule.targetAppName.isEmpty ? cleanBid : rawRule.targetAppName,
                        targetGroupID: mappedGroupID,
                        isEnabled: rawRule.isEnabled,
                        priority: rawRule.priority
                    )
                )
            }
        }
        let importedRulesCount = max(0, snapshot.appContextRules.count - rulesCountBeforeImport)

        if mode == .replace || activeGroupID == nil || !allValidGroupIDs.contains(activeGroupID!) {
            activeGroupID = snapshot.groups.first?.id
            uiPreferences.selectedGroupID = activeGroupID
            panelModel.selectedSourceID = activeGroup?.sources.first?.id
        } else if wasActiveGroupCompletelyEmpty,
                  let firstPopulatedImported = builtGroups.first(where: { !$0.sources.isEmpty || !$0.pinnedItems.isEmpty })
        {
            activeGroupID = firstPopulatedImported.id
            uiPreferences.selectedGroupID = activeGroupID
            panelModel.selectedSourceID = firstPopulatedImported.sources.first?.id
        }

        panelController.autoHideDelayMilliseconds = snapshot.triggerConfig.autoHideDelayMilliseconds
        await triggerEngine.applyConfig(snapshot.triggerConfig)
        triggerDiagnostics = triggerEngine.diagnostics
        await persistSnapshotIfWritable()

        if !newlyWatchedURLs.isEmpty {
            await fileIndexEngine.startWatching(urls: newlyWatchedURLs)
        }

        syncSnapshotToPanelModel()
        panelController.syncMultiSlotHandles()
        syncDiagnosticsToUI()
        await reloadActiveSourceDirectory()
        await refreshMaintenanceMetrics()

        let summary = WorkspaceProfileImportSummary(
            importedGroupCount: builtGroups.count,
            autoBoundSourceCount: autoBoundSources,
            pendingRelinkSourceCount: pendingRelinkSources,
            autoBoundPinCount: autoBoundPins,
            pendingRelinkPinCount: pendingRelinkPins,
            importedRuleCount: importedRulesCount
        )
        panelModel.statusBannerMessage = L10n.tr(
            "已导入 \(summary.importedGroupCount) 个分组（自动绑定 \(summary.autoBoundSourceCount) 个目录，\(summary.pendingRelinkSourceCount) 个待重定位）",
            "Imported \(summary.importedGroupCount) group(s) (\(summary.autoBoundSourceCount) auto-bound, \(summary.pendingRelinkSourceCount) pending relocate)"
        )
        return summary
    }

    private static func sanitizeImportedTriggerConfig(_ raw: TriggerConfig) -> TriggerConfig {
        var cfg = raw
        if let mainCode = cfg.hotKeyCode {
            let mods = cfg.hotKeyModifiers ?? 0
            if !CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: mainCode, modifiers: mods) {
                cfg.hotKeyCode = TriggerConfig.defaultHotKeyCode
                cfg.hotKeyModifiers = TriggerConfig.defaultHotKeyModifiers
            }
        }
        if let qjCode = cfg.quickJumpHotKeyCode {
            let qjMods = cfg.quickJumpHotKeyModifiers ?? 0
            if !CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: qjCode, modifiers: qjMods)
                || (cfg.hotKeyCode == qjCode && (cfg.hotKeyModifiers ?? 0) == qjMods)
            {
                cfg.quickJumpHotKeyCode = nil
                cfg.quickJumpHotKeyModifiers = nil
            }
        }
        return cfg
    }

    public func promptExportWorkspaceProfile() {
        let savePanel = NSSavePanel()
        savePanel.title = L10n.tr("导出脱敏工作台配置方案", "Export Sanitized Workspace Profile")
        savePanel.prompt = L10n.tr("导出方案", "Export")
        savePanel.nameFieldStringValue = "FolderSlice-Workspace-Profile.json"
        savePanel.allowedContentTypes = [.json]
        savePanel.canCreateDirectories = true
        guard savePanel.runModal() == .OK, let targetURL = savePanel.url else { return }
        do {
            let jsonData = try exportSanitizedWorkspaceProfileData()
            try jsonData.write(to: targetURL, options: .atomic)
            panelModel.statusBannerMessage = L10n.tr(
                "已导出脱敏配置方案「\(targetURL.lastPathComponent)」",
                "Exported sanitized workspace profile “\(targetURL.lastPathComponent)”"
            )
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "导出配置方案失败：\(error.localizedDescription)",
                "Failed to export workspace profile: \(error.localizedDescription)"
            )
        }
    }

    public func promptImportWorkspaceProfile(mode: WorkspaceProfileImportMode) async {
        let openPanel = NSOpenPanel()
        openPanel.title = L10n.tr("导入工作台配置方案 (.json)", "Import Workspace Profile (.json)")
        openPanel.prompt = mode.displayName
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.allowedContentTypes = [.json]
        guard openPanel.runModal() == .OK, let sourceURL = openPanel.url else { return }
        do {
            let rawData = try Data(contentsOf: sourceURL)
            _ = try await importSanitizedWorkspaceProfile(from: rawData, mode: mode)
        } catch {
            panelModel.statusBannerMessage = L10n.tr(
                "导入配置方案失败：文件格式不兼容或已损坏",
                "Failed to import workspace profile: incompatible or corrupted JSON"
            )
        }
    }

    // MARK: - Phase 5 F-31: URL Scheme (`folderslice://`) & System Services Execution

    @discardableResult
    public func handleIncomingURLs(_ urls: [URL]) async -> Int {
        var handled = 0
        for url in urls {
            if let cmd = FolderSliceURLCommand.parse(url),
               await handleURLCommand(cmd)
            {
                handled += 1
            }
        }
        return handled
    }

    @discardableResult
    public func handleURLCommand(_ command: FolderSliceURLCommand) async -> Bool {
        switch command {
        case .toggle:
            await togglePanelFromStatusBar()
            return true

        case .show:
            if !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return true

        case .hide:
            if panelController.isVisible {
                panelController.hidePanel(animated: true)
                reconcileLifecycleState()
                syncDiagnosticsToUI()
            }
            return true

        case .recents:
            await setRecentsMode(true)
            if !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return true

        case .switchGroupByName(let targetName):
            let normalized = targetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let matched = snapshot.groups.first(where: { $0.name.lowercased() == normalized })
                ?? snapshot.groups.first(where: { $0.name.lowercased().contains(normalized) })
            else {
                return false
            }
            await switchActiveGroup(to: matched.id, reason: .userManualSelect)
            if !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return true

        case .switchGroupByIndex(let oneBasedIndex):
            let idx = oneBasedIndex - 1
            guard snapshot.groups.indices.contains(idx) else { return false }
            await switchActiveGroup(to: snapshot.groups[idx].id, reason: .userManualSelect)
            if !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return true

        case .pinPaths(let rawPaths):
            let fileURLs = rawPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            let added = await pinURLs(fileURLs)
            if added > 0 && !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return added > 0

        case .bindFolders(let rawPaths):
            let folderURLs = rawPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            let bound = await bindDroppedFolderURLs(
                folderURLs,
                allowOpenPanelFallbackOnBookmarkFailure: true
            )
            if bound > 0 && !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return bound > 0

        case .materializeClipboard:
            switch inspectClipboardScratchpad() {
            case .inMemoryImage:
                let created = await materializeClipboardImage()
                if created != nil && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return created != nil
            case .inMemoryText:
                let created = await materializeClipboardText(format: .markdown)
                if created != nil && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return created != nil
            case .copiedFiles:
                let ok = pasteFilesFromClipboard(moveInsteadOfCopy: false)
                if ok && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return ok
            case .empty:
                return false
            }
        }
    }

    /// 同步从 `NSServices` 剪贴板提取快照并排队或执行（绝不跨 `await` 改写 `self.fileClipboardPasteboard`，且在冷启动 `bootstrap()` 完成前自动缓冲保护既有 `config.v1.json`）。
    public func enqueueOrDispatchSystemServicePayload(
        _ payload: ExtractedSystemServicePayload,
        action: SystemServiceActionKind
    ) {
        if lifecycleState == .launching {
            pendingPreBootstrapServiceRequests.append((action: action, payload: payload))
            return
        }
        launchTrackedUIAction { coordinator in
            _ = await coordinator.handleExtractedSystemServicePayload(payload, action: action)
        }
    }

    @discardableResult
    public func handleSystemServicePasteboard(
        _ pasteboard: NSPasteboard,
        action: SystemServiceActionKind
    ) async -> Bool {
        let requiresFiles = (action == .pinItems || action == .bindFolders)
        guard let payload = panelController.dragDropCoordinator.extractSystemServicePayload(
            from: pasteboard,
            requiresFileURLs: requiresFiles
        ) else {
            return false
        }
        if lifecycleState == .launching {
            pendingPreBootstrapServiceRequests.append((action: action, payload: payload))
            return true
        }
        return await handleExtractedSystemServicePayload(payload, action: action)
    }

    @discardableResult
    public func handleExtractedSystemServicePayload(
        _ payload: ExtractedSystemServicePayload,
        action: SystemServiceActionKind
    ) async -> Bool {
        switch action {
        case .pinItems:
            guard case .fileURLs(let urls) = payload, !urls.isEmpty else { return false }
            let added = await pinURLs(urls)
            if added > 0 && !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return added > 0

        case .bindFolders:
            guard case .fileURLs(let urls) = payload, !urls.isEmpty else { return false }
            let bound = await bindDroppedFolderURLs(
                urls,
                allowOpenPanelFallbackOnBookmarkFailure: true
            )
            if bound > 0 && !panelController.isVisible {
                await togglePanelFromStatusBar()
            }
            return bound > 0

        case .saveClipboardImageOrText:
            switch payload {
            case .inMemoryImage(let rawImageData):
                let created = await materializeClipboardImageData(rawImageData)
                if created != nil && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return created != nil
            case .inMemoryText(let text):
                let created = await materializeClipboardTextContent(text, format: .markdown)
                if created != nil && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return created != nil
            case .fileURLs(let urls):
                let added = await pinURLs(urls)
                if added > 0 && !panelController.isVisible {
                    await togglePanelFromStatusBar()
                }
                return added > 0
            }
        }
    }

    /// 当用户主动从访达 / 启动台 / Spotlight 点击打开或重新点击已后台驻留的 `LSUIElement` 应用时，
    /// 立即提供明确视觉反馈（菜单栏高亮提示 + 前置已有偏好设置/向导窗体，或滑出主悬浮工作台），消除无 Dock 图标应用的“启动没反应”盲区。
    public func presentOnExplicitUserLaunchOrReopen() async {
        statusBarController.flashHighlightBriefly()
        if lifecycleState == .settingsPresented || isShowingFirstLaunchOnboarding {
            presentSettingsWindow()
            return
        }
        if !panelController.isVisible {
            await togglePanelFromStatusBar()
        } else {
            panelController.revealAboveWindowsForExplicitReopen()
        }
    }

    public func relaunchApplication() {
        isRelaunchingApplication = true
        let bundleURL = Bundle.main.bundleURL
        let exitingPID = String(ProcessInfo.processInfo.processIdentifier)
        Task { @MainActor in
            await persistSnapshotIfWritable()
            await shutdown()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                "i=0; while [ \"$i\" -lt 100 ]; do kill -0 \"$1\" 2>/dev/null || break; sleep 0.05; i=$((i + 1)); done; /usr/bin/open -n \"$2\"",
                "folderslice-relaunch",
                exitingPID,
                bundleURL.path,
            ]
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    // MARK: - Directory Query with Generation Token Cancellation Protection

    public func reloadActiveSourceDirectory() async {
        currentDirectoryLoadTask?.cancel()
        activeGeneration &+= 1
        let token = activeGeneration

        let groupSourceURLs: [URL] = (activeGroup?.sources ?? []).compactMap { src in
            guard panelModel.brokenSourceReasons[src.id] == nil else { return nil }
            return panelModel.resolvedSourceURLs[src.id]
        }

        if panelModel.isRecentsModeActive && !groupSourceURLs.isEmpty {
            let mergedExcluded = Array(
                Set((activeGroup?.sources ?? []).flatMap(\.excludedPatterns))
            )
            let filter = FileQueryFilter(
                searchText: panelModel.searchText,
                sortField: .modifiedAt,
                sortAscending: false,
                contentCategories: panelModel.selectedCategories,
                finderTagColors: panelModel.selectedFinderTagColors,
                modifiedDateFilter: panelModel.selectedModifiedDateRange,
                fileExtensions: panelModel.selectedFileExtensions,
                showHiddenFiles: panelModel.showHiddenFiles,
                directoriesFirst: false,
                excludedPatterns: mergedExcluded
            )
            panelModel.isLoadingDirectory = true
            let recentsTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let nodes = try await self.fileIndexEngine.queryRecentFilesAcrossSources(
                        groupSourceURLs,
                        filter: filter,
                        maxDepth: 2,
                        limit: 100,
                        generation: token
                    )
                    guard token == self.activeGeneration else { return }
                    self.panelModel.availableTopExtensions = FileIndexEngine.extractTopExtensions(from: nodes, limit: 8)
                    self.panelModel.displayedNodes = nodes
                    self.panelModel.pruneSelectionToDisplayedNodes()
                    self.panelModel.isLoadingDirectory = false
                    self.syncDiagnosticsToUI()
                } catch is CancellationError {
                    guard token == self.activeGeneration else { return }
                    self.panelModel.isLoadingDirectory = false
                } catch FileIndexError.cancelledByNewerGeneration {
                    if token == self.activeGeneration {
                        self.panelModel.isLoadingDirectory = false
                    }
                } catch {
                    guard token == self.activeGeneration else { return }
                    self.panelModel.displayedNodes = []
                    self.panelModel.clearSelection()
                    self.panelModel.isLoadingDirectory = false
                }
            }
            currentDirectoryLoadTask = recentsTask
            await recentsTask.value
            return
        }

        guard let source = panelModel.activeSource,
              panelModel.brokenSourceReasons[source.id] == nil,
              let rootFolderURL = panelModel.resolvedSourceURLs[source.id]
        else {
            panelModel.displayedNodes = []
            panelModel.clearSelection()
            panelModel.isLoadingDirectory = false
            return
        }

        let browseURL = panelModel.currentSubfolderURL ?? rootFolderURL
        let filter = FileQueryFilter(
            searchText: panelModel.searchText,
            sortField: panelModel.sortField,
            sortAscending: panelModel.sortAscending,
            contentCategories: panelModel.selectedCategories,
            finderTagColors: panelModel.selectedFinderTagColors,
            modifiedDateFilter: panelModel.selectedModifiedDateRange,
            fileExtensions: panelModel.selectedFileExtensions,
            showHiddenFiles: panelModel.showHiddenFiles,
            directoriesFirst: panelModel.directoriesFirst,
            excludedPatterns: source.excludedPatterns
        )
        let isGroupWideSearch = !panelModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && panelModel.searchScope == .currentGroupAllSources

        panelModel.isLoadingDirectory = true

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let nodes: [FileNode]
                if isGroupWideSearch && !groupSourceURLs.isEmpty {
                    nodes = try await self.fileIndexEngine.queryAcrossSources(
                        groupSourceURLs,
                        filter: filter,
                        maxDepth: 3,
                        generation: token
                    )
                } else {
                    nodes = try await self.fileIndexEngine.query(
                        in: browseURL,
                        filter: filter,
                        generation: token
                    )
                }
                guard token == self.activeGeneration else { return }
                let topExts = await self.fileIndexEngine.topExtensions(in: browseURL, limit: 8)
                guard token == self.activeGeneration else { return }
                self.panelModel.availableTopExtensions = topExts
                self.panelModel.displayedNodes = nodes
                self.panelModel.pruneSelectionToDisplayedNodes()
                self.panelModel.isLoadingDirectory = false
                self.syncDiagnosticsToUI()
            } catch is CancellationError {
                guard token == self.activeGeneration else { return }
                self.panelModel.isLoadingDirectory = false
            } catch FileIndexError.cancelledByNewerGeneration {
                if token == self.activeGeneration {
                    self.panelModel.isLoadingDirectory = false
                }
                return
            } catch FileIndexError.permissionDenied {
                guard token == self.activeGeneration else { return }
                self.panelModel.brokenSourceReasons[source.id] = L10n.tr(
                    "系统未授予该目录读取权限",
                    "macOS denied read permission for this folder"
                )
                self.panelModel.displayedNodes = []
                self.panelModel.clearSelection()
                self.panelModel.isLoadingDirectory = false
            } catch {
                guard token == self.activeGeneration else { return }
                if self.panelModel.currentSubfolderURL != nil {
                    self.panelModel.currentSubfolderURL = nil
                    await self.reloadActiveSourceDirectory()
                } else {
                    self.panelModel.brokenSourceReasons[source.id] = L10n.tr(
                        "目录当前不可访问",
                        "Folder is currently unreachable"
                    )
                    self.panelModel.displayedNodes = []
                    self.panelModel.clearSelection()
                    self.panelModel.isLoadingDirectory = false
                }
            }
        }
        currentDirectoryLoadTask = task
        await task.value
    }

    // MARK: - Private Wiring & Subscriptions

    private var activeGroup: FolderGroup? {
        guard let activeGroupID else { return snapshot.groups.first }
        return snapshot.groups.first(where: { $0.id == activeGroupID }) ?? snapshot.groups.first
    }

    private func syncUIPreferencesToPanelModel() {
        panelModel.fontDensityTier = uiPreferences.fontDensityTier
        panelModel.directoriesFirst = uiPreferences.directoriesFirst
        panelModel.showHiddenFiles = uiPreferences.showHiddenFiles
        panelModel.hoverPreviewEnabled = uiPreferences.hoverPreviewEnabled
        panelModel.hoverPreviewDelayMilliseconds = uiPreferences.hoverPreviewDelayMilliseconds
        panelModel.showDiagnosticsDrawer = uiPreferences.showDiagnosticsDrawer
        panelModel.isPermissionBannerDismissed = uiPreferences.isPermissionWarningDismissed
        panelModel.pinWindowLevelMode = uiPreferences.pinWindowLevelMode
        panelModel.scratchpadDefaultImageFormat = uiPreferences.scratchpadImageFormat
        applyActiveSourceLayoutPreferencesToPanelModel()
        panelController.setPinWindowLevelMode(uiPreferences.pinWindowLevelMode)
        panelController.dragDropCoordinator.springLoadedController.delayMilliseconds = uiPreferences.springLoadDelayMilliseconds
        panelController.preferredPanelSize = uiPreferences.preferredPanelSize
        panelController.preferredFreeFloatingOrigin = uiPreferences.preferredFreeFloatingOrigin
    }

    private func applyActiveSourceLayoutPreferencesToPanelModel() {
        let source = panelModel.activeSource
        panelModel.viewMode = source?.preferredViewModeOverride
            ?? activeGroup?.preferredViewMode
            ?? uiPreferences.panelViewMode
        panelModel.thumbnailSizeTier = source?.preferredThumbnailSizeTierOverride
            ?? uiPreferences.thumbnailSizeTier
        panelModel.sortField = source?.preferredSortFieldOverride
            ?? uiPreferences.sortField
        panelModel.sortAscending = source?.preferredSortAscendingOverride
            ?? uiPreferences.sortAscending
    }

    private func persistSnapshotIfWritable() async {
        guard !isReadOnlyFutureSchemaMode else { return }
        try? await storageManager.saveSnapshot(snapshot)
    }

    private func reconcileLifecycleState() {
        guard lifecycleState != .shuttingDown else { return }
        if isSettingsWindowPresented {
            lifecycleState = .settingsPresented
        } else if panelController.isVisible {
            lifecycleState = .panelVisible(triggerSource: lastVisibleTriggerSource)
        } else {
            lifecycleState = .runningIdle
        }
    }

    private func applyAndPersistTriggerConfig() async {
        panelController.autoHideDelayMilliseconds = snapshot.triggerConfig.autoHideDelayMilliseconds
        await triggerEngine.applyConfig(snapshot.triggerConfig)
        await persistSnapshotIfWritable()
        syncDiagnosticsToUI()
    }

    private func recheckPermissionsAndRecoverTapIfNeeded() async {
        let latestInput = await permissionsManager.status(for: .inputMonitoring)
        let latestAX = await permissionsManager.status(for: .accessibility)
        inputMonitoringStatus = latestInput
        accessibilityStatus = latestAX

        if latestInput == .granted && !triggerEngine.diagnostics.isEventTapActive {
            _ = await triggerEngine.startListening()
        } else if latestInput != .granted && triggerEngine.diagnostics.isEventTapActive {
            _ = await triggerEngine.startListening()
        }
        triggerDiagnostics = triggerEngine.diagnostics
        syncDiagnosticsToUI()
    }

    private func wirePanelAndStatusBarActions() {
        statusBarController.onTogglePanelRequested = { [weak self] in
            Task { await self?.togglePanelFromStatusBar() }
        }
        statusBarController.onSelectGroupRequested = { [weak self] groupID in
            Task { await self?.switchActiveGroup(to: groupID, reason: .userManualSelect) }
        }
        statusBarController.onAddFolderRequested = { [weak self] in
            Task { await self?.promptAndAddFolderSources() }
        }
        statusBarController.onOpenSettingsRequested = { [weak self] in
            self?.presentSettingsWindow()
        }
        statusBarController.onRequestInputMonitoring = { [weak self] in
            Task { await self?.requestInputMonitoringAuthorization() }
        }
        statusBarController.onTogglePauseTriggers = { [weak self] in
            guard let self else { return }
            self.triggerEngine.setPaused(!self.triggerEngine.diagnostics.isPausedByUser)
            self.triggerDiagnostics = self.triggerEngine.diagnostics
            self.syncDiagnosticsToUI()
        }
        statusBarController.onCheckForUpdatesRequested = { [weak self] in
            self?.updateCoordinator.checkForUpdates()
        }
        statusBarController.onQuitRequested = { [weak self] in
            Task { @MainActor in
                await self?.shutdown()
                NSApp.terminate(nil)
            }
        }

        settingsWindowController.onWindowVisibilityChanged = { [weak self] isShown in
            guard let self else { return }
            self.isSettingsWindowPresented = isShown
            if !isShown {
                if self.isShowingFirstLaunchOnboarding
                    && !self.isRelaunchingApplication
                    && self.lifecycleState != .shuttingDown
                {
                    self.uiPreferences.hasCompletedOnboarding = true
                }
                self.isShowingFirstLaunchOnboarding = false
            }
            self.reconcileLifecycleState()
        }

        panelController.onPanelSizeChanged = { [weak self] newSize in
            self?.uiPreferences.preferredPanelSize = newSize
        }

        panelController.onFreeFloatingOriginChanged = { [weak self] newOrigin in
            self?.uiPreferences.preferredFreeFloatingOrigin = newOrigin
        }

        panelController.onVisibilityChanged = { [weak self] isShown in
            guard let self else { return }
            if !isShown {
                self.manualOverrideDuringCurrentPanelSession = false
                // Phase 3 F-22 内存预算保护：面板隐藏进入后台驻留时，若物理内存超过 48MB 则自动收敛一半内存缩略图缓存
                if RuntimePerformanceMonitor.currentPhysicalFootprintMB() > 48.0 {
                    Task {
                        await self.previewEngine.trimMemoryCache(toFraction: 0.5)
                    }
                }
            }
            self.reconcileLifecycleState()
            self.syncDiagnosticsToUI()
        }

        panelController.onFocusModeChanged = { [weak self] _ in
            self?.syncDiagnosticsToUI()
        }

        panelController.onPinWindowLevelModeChanged = { [weak self] levelMode in
            self?.uiPreferences.pinWindowLevelMode = levelMode
        }

        panelController.onOutboundDragConcluded = { [weak self] in
            self?.drainPendingHoldToPeekDismissIfEligible()
        }

        panelController.onInboundDragConcluded = { [weak self] _ in
            self?.drainPendingHoldToPeekDismissIfEligible()
        }

        panelController.quickJumpController.onSelectGroup = { [weak self] chosenGroup, triggerEvent in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.switchActiveGroup(to: chosenGroup.id, reason: .quickJumpSelect)
                self.lastVisibleTriggerSource = .quickJumpRadial
                let preferredDock = chosenGroup.preferredDockMode ?? .freeFloating
                self.panelController.showPanel(near: triggerEvent, mode: preferredDock)
                self.reconcileLifecycleState()
                self.syncDiagnosticsToUI()
            }
        }

        panelController.multiSlotHandleController.onSlotActivatedOnDisplay = { [weak self] groupID, slotEdge, anchorPt, displayID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.switchActiveGroup(to: groupID, reason: .userManualSelect)
                let slotEvent = TriggerEvent(
                    source: .edgeHover,
                    edge: slotEdge,
                    screenDisplayID: displayID,
                    appKitCursorPoint: anchorPt
                )
                self.lastVisibleTriggerSource = .edgeHover
                self.panelController.showPanel(near: slotEvent, mode: .multiSlot(slotEdge))
                self.reconcileLifecycleState()
                self.syncDiagnosticsToUI()
            }
        }

        panelModel.onSetActiveGroupDockMode = { [weak self] dockMode in
            guard let self, let groupID = self.activeGroupID else { return }
            Task { await self.setGroupDockMode(groupID: groupID, dockMode: dockMode) }
        }
        panelModel.onToggleManualGroupLock = { [weak self] in
            self?.toggleManualGroupLock()
        }
        panelModel.onToggleFilterCategory = { [weak self] cat in
            Task { await self?.toggleFilterCategory(cat) }
        }
        panelModel.onToggleFilterFinderTag = { [weak self] code in
            Task { await self?.toggleFilterFinderTag(code) }
        }
        panelModel.onSetModifiedDateRangeFilter = { [weak self] range in
            Task { await self?.setModifiedDateRangeFilter(range) }
        }
        panelModel.onToggleFilterExtension = { [weak self] ext in
            Task { await self?.toggleFilterExtension(ext) }
        }
        panelModel.onClearAllAdvancedFilters = { [weak self] in
            Task { await self?.clearAllAdvancedFilters() }
        }
        panelModel.onTriggerICloudDownload = { [weak self] url in
            self?.triggerICloudDownload(for: url)
        }

        panelModel.onOpenSettings = { [weak self] in
            self?.presentSettingsWindow()
        }
        panelModel.onReloadDirectoryRequested = { [weak self] in
            self?.launchTrackedUIAction { coordinator in
                await coordinator.reconcileActivePreviewAfterFileChange()
                if let dir = coordinator.panelModel.activeBrowseDirectoryURL {
                    await coordinator.fileIndexEngine.invalidateCache(for: dir)
                }
                guard !Task.isCancelled, coordinator.lifecycleState != .shuttingDown else { return }
                await coordinator.verifyAndRestoreAllBookmarks()
                await coordinator.reloadActiveSourceDirectory()
                await coordinator.reconcileActivePreviewAfterFileChange()
            }
        }
        panelModel.onSearchTextChanged = { [weak self] _ in
            Task { await self?.reloadActiveSourceDirectory() }
        }
        panelModel.onSetSearchScope = { [weak self] scope in
            guard let self else { return }
            self.panelModel.searchScope = scope
            Task { await self.reloadActiveSourceDirectory() }
        }
        panelModel.onToggleRecentsMode = { [weak self] in
            Task { await self?.toggleRecentsMode() }
        }
        panelModel.onToggleViewMode = { [weak self] in
            guard let self else { return }
            let next: PanelViewMode = (self.panelModel.viewMode == .list) ? .grid : .list
            Task { await self.setPanelViewMode(next) }
        }
        panelModel.onSetViewMode = { [weak self] mode in
            Task { await self?.setPanelViewMode(mode) }
        }
        panelModel.onSetThumbnailSizeTier = { [weak self] tier in
            self?.setThumbnailSizeTier(tier)
        }
        panelModel.onSetFontDensityTier = { [weak self] tier in
            self?.setFontDensityTier(tier)
        }
        panelModel.onUpdateSort = { [weak self] field, asc in
            Task { await self?.updateSort(field: field, ascending: asc) }
        }
        panelModel.onToggleDirectoriesFirst = { [weak self] in
            guard let self else { return }
            self.panelModel.directoriesFirst.toggle()
            self.uiPreferences.directoriesFirst = self.panelModel.directoriesFirst
            Task { await self.reloadActiveSourceDirectory() }
        }
        panelModel.onToggleShowHiddenFiles = { [weak self] in
            guard let self else { return }
            self.panelModel.showHiddenFiles.toggle()
            self.uiPreferences.showHiddenFiles = self.panelModel.showHiddenFiles
            Task { await self.reloadActiveSourceDirectory() }
        }

        panelModel.onAddFolderSource = { [weak self] in
            Task { await self?.promptAndAddFolderSources() }
        }
        panelModel.onAddFolderPreset = { [weak self] preset in
            Task { await self?.promptAndAddFolderPreset(preset) }
        }
        panelModel.onDropFoldersToBindGroup = { [weak self] urls in
            guard let self else { return false }
            let hasValidDir = urls.contains { url in
                var isDir: ObjCBool = false
                let standardized = url.standardizedFileURL
                guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir),
                      isDir.boolValue
                else { return false }
                let isPkg = FileIndexEngine.isKnownPackageExtension(standardized.pathExtension)
                    || ((try? standardized.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                return !isPkg
            }
            guard hasValidDir else { return false }
            Task { @MainActor [weak self] in
                _ = await self?.bindDroppedFolderURLs(
                    urls,
                    allowOpenPanelFallbackOnBookmarkFailure: true
                )
            }
            return true
        }
        panelModel.onSelectGroup = { [weak self] groupID in
            Task { await self?.switchActiveGroup(to: groupID, reason: .userManualSelect) }
        }
        panelModel.onCreateGroup = { [weak self] name in
            Task { await self?.createGroup(name: name) }
        }
        panelModel.onRenameGroup = { [weak self] groupID, newName in
            Task { await self?.renameGroup(groupID: groupID, newName: newName) }
        }
        panelModel.onSetGroupSymbol = { [weak self] groupID, symbol in
            Task { await self?.setGroupSymbol(groupID: groupID, symbolName: symbol) }
        }
        panelModel.onMoveGroupOrder = { [weak self] groupID, offset in
            Task { await self?.moveGroup(groupID: groupID, offset: offset) }
        }
        panelModel.onDeleteGroup = { [weak self] groupID in
            Task { await self?.deleteGroup(groupID: groupID) }
        }

        panelModel.onSelectSource = { [weak self] sourceID in
            self?.launchTrackedUIAction { coordinator in
                await coordinator.selectFolderSource(sourceID: sourceID)
            }
        }
        panelModel.onEnterSubfolder = { [weak self] folderURL in
            self?.launchTrackedUIAction { coordinator in
                await coordinator.enterSubfolder(folderURL)
            }
        }
        panelModel.onNavigateToBreadcrumbURL = { [weak self] targetURL in
            self?.launchTrackedUIAction { coordinator in
                await coordinator.navigateToBreadcrumbURL(targetURL)
            }
        }
        panelModel.onNavigateUpParentFolder = { [weak self] in
            self?.launchTrackedUIAction { coordinator in
                await coordinator.navigateUpParentFolder()
            }
        }

        panelModel.onRelinkFolderSource = { [weak self] sourceID in
            Task { await self?.relinkFolderSource(sourceID: sourceID) }
        }
        panelModel.onRemoveFolderSource = { [weak self] sourceID in
            Task { await self?.removeFolderSource(sourceID: sourceID) }
        }
        panelModel.onRequestInputMonitoring = { [weak self] in
            Task { await self?.requestInputMonitoringAuthorization() }
        }
        panelModel.onRelaunchApplication = { [weak self] in
            self?.relaunchApplication()
        }
        panelModel.onDismissPermissionBanner = { [weak self] in
            self?.uiPreferences.isPermissionWarningDismissed = true
            self?.panelModel.isPermissionBannerDismissed = true
        }

        panelModel.onOpenNode = { [weak self] node in
            Task { await self?.openNode(node) }
        }
        panelModel.onRevealInFinder = { node in
            NSWorkspace.shared.activateFileViewerSelecting([node.url])
        }
        panelModel.onCopyPath = { [weak self] node in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.url.path, forType: .string)
            self?.panelModel.statusBannerMessage = L10n.tr("已复制 POSIX 路径", "Copied POSIX path")
        }
        panelModel.onCopyEscapedPath = { [weak self] node in
            let escaped = DragDropCoordinator.escapedShellPath(for: node.url)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(escaped, forType: .string)
            self?.panelModel.statusBannerMessage = L10n.tr("已复制终端转义路径", "Copied shell-escaped path")
        }
        panelModel.onCopyFileName = { [weak self] node in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.name, forType: .string)
            self?.panelModel.statusBannerMessage = L10n.tr("已复制文件名「\(node.name)」", "Copied filename “\(node.name)”")
        }

        panelModel.onTogglePinNode = { [weak self] node in
            Task { await self?.togglePinNode(node) }
        }
        panelModel.onBatchPinNodes = { [weak self] nodes in
            Task { await self?.pinURLs(nodes.map(\.url)) }
        }
        panelModel.onDropURLsToPinStrip = { [weak self] urls in
            guard let self, !urls.isEmpty else { return false }
            Task { @MainActor [weak self] in
                _ = await self?.pinURLs(urls)
            }
            return true
        }
        panelModel.onMovePinnedItemOrder = { [weak self] pinID, offset in
            Task { await self?.movePinnedItem(pinnedID: pinID, offset: offset) }
        }
        panelModel.onUnpinItem = { [weak self] pinID in
            Task { await self?.unpinItem(pinnedID: pinID) }
        }
        panelModel.onRelinkPinnedItem = { [weak self] pinID in
            Task { await self?.relinkPinnedItem(pinnedID: pinID) }
        }

        // Phase 4 F-26: Native File Clipboard, Duplicate, Finder Tags & Open With callbacks
        panelModel.onCopyNodesToClipboard = { [weak self] nodes in
            _ = self?.copyNodesToFileClipboard(nodes)
        }
        panelModel.onCanPasteFilesFromClipboard = { [weak self] in
            self?.canPasteFilesFromClipboard() ?? false
        }
        panelModel.onPasteFilesFromClipboard = { [weak self] moveInsteadOfCopy in
            _ = self?.pasteFilesFromClipboard(moveInsteadOfCopy: moveInsteadOfCopy)
        }
        panelModel.onDuplicateNodes = { [weak self] nodes in
            Task { await self?.duplicateNodesInPlace(nodes) }
        }
        panelModel.onToggleFinderTagOnNodes = { [weak self] color, nodes in
            Task { await self?.toggleFinderTagColor(color, on: nodes) }
        }
        panelModel.onClearFinderTagsOnNodes = { [weak self] nodes in
            Task { await self?.clearFinderTagColors(on: nodes) }
        }
        panelModel.onOpenNodeWithApplication = { [weak self] node, appURL in
            self?.openNode(node, withApplicationAt: appURL)
        }

        // Phase 5 F-29 & F-30: Per-Source Layout Reset & Clipboard Scratchpad Callbacks
        panelModel.onResetSourceLayoutOverride = { [weak self] sourceID in
            Task { await self?.clearFolderSourceLayoutOverride(sourceID: sourceID) }
        }
        panelModel.onInspectClipboardScratchpad = { [weak self] in
            self?.inspectClipboardScratchpad() ?? .empty
        }
        panelModel.onInspectClipboardCompanionTextCount = { [weak self] in
            self?.inspectClipboardCompanionTextCount()
        }
        panelModel.onMaterializeClipboardImage = { [weak self] format in
            Task { _ = await self?.materializeClipboardImage(format: format) }
        }
        panelModel.onMaterializeClipboardText = { [weak self] format in
            Task { _ = await self?.materializeClipboardText(format: format) }
        }
        panelModel.onSetScratchpadDefaultImageFormat = { [weak self] format in
            self?.setScratchpadDefaultImageFormat(format)
        }

        panelModel.onBeginInlineRename = { [weak self] node in
            self?.beginInlineRename(for: node)
        }
        panelModel.onCommitInlineRename = { [weak self] node, proposedName in
            Task { await self?.commitInlineRename(for: node, proposedName: proposedName) }
        }
        panelModel.onCancelInlineRename = { [weak self] in
            self?.cancelInlineRename()
        }
        panelModel.onCreateNewFolder = { [weak self] in
            Task { await self?.createNewFolderInActiveDirectory() }
        }

        panelModel.onInvokeCreatorToolAction = { [weak self] action, targetNodes in
            guard let self else { return }
            Task { @MainActor in
                _ = await self.runCreatorToolQuickAction(action, on: targetNodes)
            }
        }
        panelModel.onCancelActiveCreatorTool = { [weak self] in
            self?.cancelActiveCreatorTool()
        }
        panelModel.onCopyCreatorToolText = { [weak self] text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self?.panelModel.statusBannerMessage = L10n.tr("已复制到剪贴板", "Copied to clipboard")
        }

        let moveNodesToTrashHandler: @MainActor ([FileNode]) -> Void = { [weak self] nodes in
            guard let self, !nodes.isEmpty else { return }
            self.launchTrackedUIAction { coordinator in
                do {
                    try await coordinator.panelController.dragDropCoordinator.moveToTrash(urls: nodes.map(\.url))
                    guard !Task.isCancelled, coordinator.lifecycleState != .shuttingDown else { return }
                    for node in nodes {
                        await coordinator.previewEngine.evictThumbnails(underDirectory: node.url)
                    }
                    if let browseURL = coordinator.panelModel.activeBrowseDirectoryURL {
                        await coordinator.fileIndexEngine.invalidateCache(for: browseURL)
                    }
                    coordinator.panelModel.selectedNodeID = nil
                    coordinator.panelModel.statusBannerMessage = L10n.tr(
                        "已将 \(nodes.count) 个项目移入系统废纸篓",
                        "Moved \(nodes.count) item(s) to System Trash"
                    )
                    guard !Task.isCancelled, coordinator.lifecycleState != .shuttingDown else { return }
                    await coordinator.verifyAndRestoreAllBookmarks()
                    await coordinator.reloadActiveSourceDirectory()
                    await coordinator.reconcileActivePreviewAfterFileChange()
                } catch {
                    coordinator.panelModel.statusBannerMessage = L10n.tr("移入废纸篓失败", "Failed to move item(s) to Trash")
                }
            }
        }
        panelModel.onMoveNodesToTrash = moveNodesToTrashHandler
        panelModel.onMoveNodeToTrash = { node in
            moveNodesToTrashHandler([node])
        }

        panelModel.onEvaluateInboundDropOperation = { [weak self] urls, modifiers, sourceMask in
            guard let self else { return [] }
            if self.panelModel.activeSource == nil {
                let negotiated = DragDropCoordinator.negotiateBookmarkOrPinDropOperation(sourceMask: sourceMask)
                guard negotiated != [] else { return [] }
                let hasPlainDir = urls.contains { url in
                    var isDir: ObjCBool = false
                    let std = url.standardizedFileURL
                    guard FileManager.default.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue else { return false }
                    let isPkg = FileIndexEngine.isKnownPackageExtension(std.pathExtension)
                        || ((try? std.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                    return !isPkg
                }
                return hasPlainDir ? negotiated : []
            }
            guard !self.panelModel.isRecentsModeActive,
                  let source = self.panelModel.activeSource,
                  self.panelModel.brokenSourceReasons[source.id] == nil,
                  let destURL = self.panelModel.activeBrowseDirectoryURL
            else {
                return []
            }
            return self.evaluateDragOperation(urls: urls, into: destURL, modifiers: modifiers, sourceMask: sourceMask)
        }

        panelModel.onEvaluateInboundDropIntoFolder = { [weak self] urls, folderURL, modifiers, sourceMask in
            guard let self else { return [] }
            return self.evaluateDragOperation(urls: urls, into: folderURL, modifiers: modifiers, sourceMask: sourceMask)
        }

        panelModel.onEvaluateInboundDropIntoGroup = { [weak self] groupID, urls, modifiers, sourceMask in
            guard let self,
                  let folderURL = self.resolveDefaultDropFolder(forGroupID: groupID)
            else {
                return []
            }
            return self.evaluateDragOperation(urls: urls, into: folderURL, modifiers: modifiers, sourceMask: sourceMask)
        }

        panelModel.onInboundFilesDropped = { [weak self] urls, modifiers in
            guard let self else { return false }
            if self.panelModel.activeSource == nil {
                return self.panelModel.onDropFoldersToBindGroup?(urls) ?? false
            }
            guard !self.panelModel.isRecentsModeActive,
                  let source = self.panelModel.activeSource,
                  self.panelModel.brokenSourceReasons[source.id] == nil,
                  let destURL = self.panelModel.activeBrowseDirectoryURL
            else {
                return false
            }
            return self.handleInboundDrop(urls: urls, into: destURL, modifiers: modifiers)
        }

        panelModel.onInboundFilesDroppedIntoFolder = { [weak self] urls, folderURL, modifiers in
            guard let self else { return false }
            return self.handleInboundDrop(urls: urls, into: folderURL, modifiers: modifiers)
        }

        panelModel.onInboundFilesDroppedIntoGroup = { [weak self] groupID, urls, modifiers in
            guard let self,
                  let folderURL = self.resolveDefaultDropFolder(forGroupID: groupID)
            else {
                return false
            }
            if self.activeGroupID != groupID {
                self.launchTrackedUIAction { coordinator in
                    await coordinator.switchActiveGroup(to: groupID, reason: .userManualSelect)
                }
            }
            return self.handleInboundDrop(urls: urls, into: folderURL, modifiers: modifiers)
        }

        panelModel.onResolvePendingDropConflict = { [weak self] chosenPolicy in
            self?.resolvePendingDropConflict(with: chosenPolicy)
        }
    }

    private func resolveDefaultDropFolder(forGroupID groupID: UUID) -> URL? {
        guard let group = snapshot.groups.first(where: { $0.id == groupID }) else { return nil }
        if groupID == activeGroupID,
           let source = panelModel.activeSource,
           panelModel.brokenSourceReasons[source.id] == nil,
           let dest = panelModel.activeBrowseDirectoryURL
        {
            return dest
        }
        for src in group.sources where panelModel.brokenSourceReasons[src.id] == nil {
            if let resolved = panelModel.resolvedSourceURLs[src.id] {
                return resolved
            }
        }
        return nil
    }

    private func evaluateDragOperation(
        urls: [URL],
        into destURL: URL,
        modifiers: NSEvent.ModifierFlags,
        sourceMask: NSDragOperation
    ) -> NSDragOperation {
        guard panelController.dragDropCoordinator.canAcceptDrop(urls: urls, into: destURL) else {
            return []
        }
        let plan = panelController.dragDropCoordinator.evaluateDrop(
            urls: urls,
            into: destURL,
            modifiers: modifiers
        )
        switch plan.resolvedAction {
        case .move:
            if sourceMask.contains(.move) {
                return .move
            }
            return sourceMask.contains(.copy) ? .copy : []
        case .copy:
            return sourceMask.contains(.copy) ? .copy : []
        }
    }

    private func startBackgroundEventSubscriptions() {
        triggerStreamTask?.cancel()
        triggerStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in self.triggerEngine.events {
                if Task.isCancelled { break }
                await self.handleTrigger(event)
            }
        }

        permissionStreamTask?.cancel()
        permissionStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await (kind, status) in self.permissionsManager.permissionChanges {
                if Task.isCancelled { break }
                switch kind {
                case .inputMonitoring:
                    self.inputMonitoringStatus = status
                    _ = await self.triggerEngine.startListening()
                    self.triggerDiagnostics = self.triggerEngine.diagnostics
                case .accessibility:
                    self.accessibilityStatus = status
                    await self.triggerEngine.applyConfig(self.snapshot.triggerConfig)
                    self.triggerDiagnostics = self.triggerEngine.diagnostics
                case .automationFinder:
                    break
                }
                self.syncDiagnosticsToUI()
            }
        }

        indexChangesTask?.cancel()
        indexChangesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await delta in self.fileIndexEngine.changesStream {
                if Task.isCancelled { break }
                let watchedPath = delta.rootURL.standardizedFileURL.path
                if let subURL = self.panelModel.currentSubfolderURL,
                   !FileManager.default.fileExists(atPath: subURL.path)
                {
                    self.panelModel.currentSubfolderURL = nil
                }
                await self.reconcileActivePreviewAfterFileChange()
                await self.verifyAndRestoreAllBookmarks()
                var shouldReloadActiveView = false
                if let browsePath = self.panelModel.activeBrowseDirectoryURL?.standardizedFileURL.path,
                   browsePath == watchedPath || browsePath.hasPrefix(watchedPath + "/") || watchedPath.hasPrefix(browsePath + "/")
                {
                    shouldReloadActiveView = true
                } else if self.panelModel.searchScope == .currentGroupAllSources || self.panelModel.isRecentsModeActive {
                    let groupRootPaths = (self.activeGroup?.sources ?? []).compactMap {
                        self.panelModel.resolvedSourceURLs[$0.id]?.standardizedFileURL.path
                    }
                    shouldReloadActiveView = groupRootPaths.contains { rootPath in
                        watchedPath == rootPath || watchedPath.hasPrefix(rootPath + "/") || rootPath.hasPrefix(watchedPath + "/")
                    }
                }
                if shouldReloadActiveView {
                    await self.reloadActiveSourceDirectory()
                }
                await self.reconcileActivePreviewAfterFileChange()
            }
        }

        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                let fullScreenDisplays = DisplayTopology.captureCurrent().captureFullScreenDisplayIDs(for: app)
                self.triggerEngine.updateSuppressionContext(
                    frontmostBundleID: bundleID,
                    fullScreenDisplayIDs: fullScreenDisplays
                )
                await self.handleForegroundAppActivated(bundleID: bundleID, debounceMilliseconds: 180)
            }
        }

        workspaceActiveSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let frontApp = NSWorkspace.shared.frontmostApplication
                let fullScreenDisplays = DisplayTopology.captureCurrent().captureFullScreenDisplayIDs(for: frontApp)
                self.triggerEngine.updateSuppressionContext(
                    frontmostBundleID: frontApp?.bundleIdentifier,
                    fullScreenDisplayIDs: fullScreenDisplays
                )
            }
        }

        appDidBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.recheckPermissionsAndRecoverTapIfNeeded()
            }
        }

        languageDidChangeObserver = NotificationCenter.default.addObserver(
            forName: L10n.languageDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.languageRevision = L10n.revision
                self.panelModel.languageRevision = L10n.revision
                self.settingsWindowController.refreshLocalizedWindowTitle()
                self.panelController.refreshLocalizedMetadata()
                self.syncDiagnosticsToUI()
            }
        }

        // Phase 3 F-22 系统内存压力监听：收到 .warning 或 .critical 时自动回收内存缩略图与图标缓冲池
        memoryPressureSource?.cancel()
        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            guard let self, let pressureSource else { return }
            let event = pressureSource.data
            let fraction = event.contains(.critical) ? 0.0 : 0.25
            Task { @MainActor in
                if event.contains(.critical) {
                    SystemFileIconCache.shared.clear()
                }
                await self.previewEngine.trimMemoryCache(toFraction: fraction)
                self.syncDiagnosticsToUI()
            }
        }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource
    }

    private func syncSnapshotToPanelModel() {
        panelModel.groups = snapshot.groups
        panelModel.activeGroupID = activeGroupID
        if panelModel.selectedSourceID == nil || !(activeGroup?.sources.contains(where: { $0.id == panelModel.selectedSourceID }) ?? false) {
            panelModel.selectedSourceID = activeGroup?.sources.first?.id
            panelModel.currentSubfolderURL = nil
        }
        applyActiveSourceLayoutPreferencesToPanelModel()
    }

    private func syncDiagnosticsToUI() {
        panelModel.inputMonitoringStatus = inputMonitoringStatus
        panelModel.accessibilityStatus = accessibilityStatus
        panelModel.requiresProcessRelaunchForEventTap = triggerDiagnostics.requiresProcessRelaunchForEventTap
        let mainHotKeyText = snapshot.triggerConfig.formattedMainHotKeyDisplay
        panelModel.formattedMainHotKeyText = mainHotKeyText

        statusBarController.updateMenuMetadata(
            groups: snapshot.groups,
            activeGroupID: activeGroupID,
            inputMonitoringStatus: inputMonitoringStatus,
            isEventTapActive: triggerDiagnostics.isEventTapActive,
            isPaused: triggerDiagnostics.isPausedByUser,
            canCheckUpdates: updateCoordinator.canCheckForUpdates,
            mainHotKeyDisplay: mainHotKeyText
        )

        let bookmarkCount = snapshot.groups.reduce(0) { $0 + $1.sources.count }
        let pinnedCount = snapshot.groups.reduce(0) { $0 + $1.pinnedItems.count }
        let activeScopes = permissionsManager.activeSecurityScopedURLCount
        let qjModeText = triggerDiagnostics.isMiddleClickTapActive
            ? "MiddleClick+HotKey"
            : (triggerDiagnostics.isQuickJumpDegradedToHotKey ? "DegradedHotKeyOnly" : "HotKey/Corner")
        let footprintMB = String(format: "%.1f", RuntimePerformanceMonitor.currentPhysicalFootprintMB())
        let wakeMs = String(format: "%.2f", panelController.lastWakeLatencyMilliseconds)
        let trackCode = MASLiteSandboxEvaluator.currentCompileTimeTrack == .masLiteSandbox ? "MASLite" : "Direct"
        panelModel.diagnosticsMetrics = [
            "TCC InputMonitoring=\(inputMonitoringStatus.rawValue) | Accessibility=\(accessibilityStatus.rawValue) | EventTap=\(triggerDiagnostics.isEventTapActive ? "ON" : "OFF") | QuickJump=\(qjModeText)",
            "Triggers: EdgeHover=\(triggerDiagnostics.edgeHoverTriggerCount) | EdgeFlick=\(triggerDiagnostics.edgeFlickTriggerCount) | DragToEdgeWake=\(triggerDiagnostics.dragToEdgeTriggerCount) | HotKey=\(triggerDiagnostics.hotKeyTriggerCount) | QuickJump=\(triggerDiagnostics.quickJumpTriggerCount)",
            "Bookmarks: Persisted=\(bookmarkCount) | Pinned=\(pinnedCount) | ActiveScopes=\(activeScopes) | Focus=\(panelController.focusMode.isExplicitKeyFocused ? "KeyFocused" : "PassiveNonActivating")",
            "Perf: Footprint=\(footprintMB)MB (<60MB) | Wake=\(wakeMs)ms (<50ms) | CreatorTools=\(isCreatorToolsLoaded ? "Loaded" : "LazyIdle") | Track=\(trackCode) | Lang=\(L10n.activeLanguage.rawValue)",
        ]
    }

    private func reconcileActivePreviewAfterFileChange() async {
        let previewHost = panelController.previewHostController
        guard previewHost.isVisible,
              let previewedNode = previewHost.activeNode,
              let mode = previewHost.activeTriggerMode
        else {
            return
        }

        let targetURL = previewedNode.url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            previewHost.closePreview()
            if panelController.focusMode == .explicitKeyNavigation {
                panelController.transitionFocus(to: .passiveNonActivating)
            }
            return
        }

        let latestNode = panelModel.displayedNodes.first(where: { $0.url.standardizedFileURL == targetURL })
            ?? Self.buildLightweightNode(for: targetURL)
        if latestNode.modifiedAt != previewedNode.modifiedAt || latestNode.fileSize != previewedNode.fileSize {
            await previewEngine.evictThumbnails(underDirectory: targetURL)
            if let mainFrame = panelController.underlyingPanelForTesting.isVisible
                ? Optional(panelController.underlyingPanelForTesting.frame)
                : previewHost.panelFrame
            {
                previewHost.showNodePreview(
                    for: latestNode,
                    mode: mode,
                    relativeTo: mainFrame,
                    mainPanelLevel: panelController.underlyingPanelForTesting.level,
                    searchHighlightKeyword: panelModel.searchText,
                    previewEngine: previewEngine,
                    folderSummaryProvider: panelController.folderSummaryProvider,
                    onEnterFolder: { [weak self] folderURL in
                        self?.panelModel.onEnterSubfolder?(folderURL)
                    }
                )
            }
        }
    }

    private static func buildLightweightNode(for url: URL) -> FileNode {
        let standardized = url.standardizedFileURL
        let rawName = standardized.lastPathComponent
        let vals = try? standardized.resourceValues(forKeys: [
            .nameKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey,
            .contentTypeKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey,
            .ubiquitousItemDownloadingStatusKey,
        ])
        let isDir = vals?.isDirectory ?? false
        let isPkg = (vals?.isPackage ?? false)
            || (isDir && FileIndexEngine.isKnownPackageExtension(standardized.pathExtension))
        let isLink = (vals?.isSymbolicLink == true) || (vals?.isAliasFile == true)
        let isBroken = isLink && !FileManager.default.fileExists(atPath: standardized.resolvingSymlinksInPath().path)
        let isDataless = (rawName.hasPrefix(".") && rawName.hasSuffix(".icloud"))
            || (vals?.ubiquitousItemDownloadingStatus == .notDownloaded)
        let uti = vals?.contentType?.identifier
            ?? UTType(filenameExtension: standardized.pathExtension)?.identifier
            ?? (isDir ? UTType.folder.identifier : UTType.data.identifier)
        let finderTagRawCodes = isBroken ? [] : DragDropCoordinator.readFinderTagColors(at: standardized).map(\.rawValue)
        return FileNode(
            id: standardized.path,
            url: standardized,
            name: vals?.name ?? rawName,
            isDirectory: isDir,
            isPackage: isPkg,
            isSymlinkOrAlias: isLink,
            isBrokenLink: isBroken,
            isICloudDataless: isDataless,
            contentTypeIdentifier: uti,
            fileSize: Int64(vals?.fileSize ?? 0),
            modifiedAt: vals?.contentModificationDate ?? Date(),
            createdAt: vals?.creationDate ?? Date(),
            finderTagColors: finderTagRawCodes
        )
    }
}

// MARK: - Phase 5 F-31: macOS System Services Provider & Reusable NSApplicationDelegate Host

public enum SystemServiceActionKind: String, Sendable, Equatable {
    case pinItems
    case bindFolders
    case saveClipboardImageOrText
}

/// 供 macOS 系统「服务 (Finder / Safari / Preview Services)」调用的 Objective-C 选择子宿主。
@MainActor
public final class FolderSliceSystemServiceProvider: NSObject {
    public weak var coordinator: AppCoordinator?

    public init(coordinator: AppCoordinator? = nil) {
        self.coordinator = coordinator
        super.init()
    }

    @objc(pinToFolderSliceService:userData:error:)
    public func pinToFolderSliceService(
        _ pboard: NSPasteboard,
        userData _: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        dispatchServiceSynchronouslyExtractingPayload(
            from: pboard,
            action: .pinItems,
            requiresFileURLs: true,
            error: error
        )
    }

    @objc(bindFolderToFolderSliceService:userData:error:)
    public func bindFolderToFolderSliceService(
        _ pboard: NSPasteboard,
        userData _: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        dispatchServiceSynchronouslyExtractingPayload(
            from: pboard,
            action: .bindFolders,
            requiresFileURLs: true,
            error: error
        )
    }

    @objc(saveToFolderSliceScratchpadService:userData:error:)
    public func saveToFolderSliceScratchpadService(
        _ pboard: NSPasteboard,
        userData _: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        dispatchServiceSynchronouslyExtractingPayload(
            from: pboard,
            action: .saveClipboardImageOrText,
            requiresFileURLs: false,
            error: error
        )
    }

    private func dispatchServiceSynchronouslyExtractingPayload(
        from pboard: NSPasteboard,
        action: SystemServiceActionKind,
        requiresFileURLs: Bool,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let coordinator else {
            error.pointee = L10n.tr("边匣尚未就绪", "Folder Slice is not ready") as NSString
            return
        }
        guard let payload = coordinator.panelController.dragDropCoordinator.extractSystemServicePayload(
            from: pboard,
            requiresFileURLs: requiresFileURLs
        ) else {
            error.pointee = L10n.tr(
                "未在服务请求中找到可处理的文件、图片或文本",
                "No supported files, image, or text found in service request"
            ) as NSString
            return
        }
        coordinator.enqueueOrDispatchSystemServicePayload(payload, action: action)
    }
}

@MainActor
public final class FolderSliceAppDelegate: NSObject, NSApplicationDelegate {
    public let singleInstanceGuard = SingleInstanceGuard()
    public private(set) var coordinator: AppCoordinator?
    public private(set) var systemServiceProvider: FolderSliceSystemServiceProvider?
    public var updateCoordinatorFactory: (@MainActor () -> any AppUpdateCoordinating)?
    public var coordinatorFactory: (@MainActor (any AppUpdateCoordinating) -> AppCoordinator)?
    public var isSilentBackgroundLaunchOverrideForTesting: Bool?
    public var enforcePrimaryInstanceOverrideForTesting: (@MainActor () -> Bool)?

    private var isPrimaryInstance: Bool = true
    private var hasCompletedBootstrap: Bool = false
    private var pendingReopenRequested: Bool = false
    private var pendingIncomingURLs: [URL] = []
    private let logger = Logger(subsystem: "com.folderslice.app", category: "AppDelegate")

    public override init() {
        super.init()
    }

    /// 识别当前启动是否为无需主动弹窗的静默后台拉起（开机登录项 `SMAppService`、系统右键服务 `NSServices`、`folderslice://` URL Scheme、`--background` 或 XCTest / XCUITest 宿主）。
    public nonisolated static func isSilentBackgroundLaunchEvent(
        _ appleEvent: NSAppleEventDescriptor?,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if arguments.contains("--background") {
            return true
        }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || environment["XCTestBundlePath"] != nil
        {
            return true
        }
        if let appleEvent {
            if appleEvent.eventID == AEEventID(kAEGetURL) || appleEvent.eventID == AEEventID(kAEOpenDocuments) {
                return true
            }
            if let prop = appleEvent.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue,
               prop == OSType(keyAELaunchedAsLogInItem) || prop == OSType(keyAELaunchedAsServiceItem)
            {
                return true
            }
        }
        return false
    }

    public func applicationWillFinishLaunching(_: Notification) {
        let isPrimary = enforcePrimaryInstanceOverrideForTesting?()
            ?? singleInstanceGuard.enforcePrimaryInstanceOrWakeExisting()
        self.isPrimaryInstance = isPrimary
        guard isPrimary else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    public func applicationDidFinishLaunching(_: Notification) {
        guard isPrimaryInstance else { return }
        let isSilentLaunch = isSilentBackgroundLaunchOverrideForTesting
            ?? Self.isSilentBackgroundLaunchEvent(NSAppleEventManager.shared().currentAppleEvent)

        let updater = updateCoordinatorFactory?() ?? NoOpAppUpdateCoordinator()
        let appCoordinator = coordinatorFactory?(updater) ?? AppCoordinator(updateCoordinator: updater)
        self.coordinator = appCoordinator

        let serviceProvider = FolderSliceSystemServiceProvider(coordinator: appCoordinator)
        self.systemServiceProvider = serviceProvider
        NSApp.servicesProvider = serviceProvider

        singleInstanceGuard.startObservingWakeNotifications { [weak self] in
            guard let self, self.isPrimaryInstance else { return }
            if let coordinator = self.coordinator, self.hasCompletedBootstrap {
                Task { @MainActor in
                    await coordinator.presentOnExplicitUserLaunchOrReopen()
                }
            } else {
                self.pendingReopenRequested = true
            }
        }

        Task { @MainActor [weak self] in
            do {
                try await appCoordinator.bootstrap()
                guard let self, self.isPrimaryInstance else { return }
                self.hasCompletedBootstrap = true
                if !self.pendingIncomingURLs.isEmpty {
                    let queued = self.pendingIncomingURLs
                    self.pendingIncomingURLs.removeAll()
                    self.pendingReopenRequested = false
                    _ = await appCoordinator.handleIncomingURLs(queued)
                } else if self.pendingReopenRequested {
                    self.pendingReopenRequested = false
                    await appCoordinator.presentOnExplicitUserLaunchOrReopen()
                } else if !isSilentLaunch && !appCoordinator.didHandleServiceDuringBootstrap {
                    if appCoordinator.isShowingFirstLaunchOnboarding && appCoordinator.lifecycleState == .settingsPresented {
                        // bootstrap() 已弹出首启向导窗体，仅补充菜单栏高亮提示，避免重复 presentSettingsWindow()
                        appCoordinator.statusBarController.flashHighlightBriefly()
                    } else {
                        await appCoordinator.presentOnExplicitUserLaunchOrReopen()
                    }
                }
            } catch {
                let nsErr = error as NSError
                self?.logger.error("Bootstrap failed (domain=\(nsErr.domain, privacy: .public) code=\(nsErr.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
                appCoordinator.statusBarController.install()
                let env = ProcessInfo.processInfo.environment
                if env["XCTestConfigurationFilePath"] == nil && env["XCTestSessionIdentifier"] == nil {
                    self?.presentBootstrapFailureAlert(for: error)
                }
            }
        }
    }

    public func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        guard isPrimaryInstance else { return false }
        guard let coordinator, hasCompletedBootstrap else {
            pendingReopenRequested = true
            return false
        }
        Task { @MainActor in
            await coordinator.presentOnExplicitUserLaunchOrReopen()
        }
        return false
    }

    public func application(_: NSApplication, open urls: [URL]) {
        guard isPrimaryInstance else { return }
        guard let coordinator, hasCompletedBootstrap else {
            pendingIncomingURLs.append(contentsOf: urls)
            return
        }
        Task { @MainActor in
            _ = await coordinator.handleIncomingURLs(urls)
        }
    }

    public func applicationWillTerminate(_: Notification) {
        singleInstanceGuard.stopObservingWakeNotifications()
    }

    private func presentBootstrapFailureAlert(for error: Error) {
        NSApp.setActivationPolicy(.regular)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("边匣启动初始化遇到问题", "Folder Slice Encountered a Startup Issue")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.tr("好", "OK"))
        NSApp.activate(ignoringOtherApps: true)
        _ = alert.runModal()
        NSApp.setActivationPolicy(.accessory)
    }
}
