import AppKit
import DragDropKit
import FileIndexEngine
import Foundation
import PreviewEngine
import QuartzCore
import StorageSettingsKit
import SwiftUI
import UniformTypeIdentifiers

/// Phase 3 F-22 性能深度调优：按文件类型 (UTI / 扩展名 / 文件夹 / 包) 在内存缓存系统图标，
/// 彻底消除 10,000+ 文件滚动渲染期间每帧在主线程对磁盘路径重复调用 `NSWorkspace.shared.icon(forFile:)` 的同步 `stat()` 开销。
@MainActor
public final class SystemFileIconCache {
    public static let shared = SystemFileIconCache()

    private var cache: [String: NSImage] = [:]
    private var lruKeys: [String] = []
    private let maxEntries = 160

    private init() {}

    public func icon(for node: FileNode) -> NSImage {
        let ext = node.url.pathExtension.lowercased()
        let key: String
        if node.isDirectory && !node.isPackage {
            key = "__folder__"
        } else if node.isPackage {
            key = "pkg:\(ext)"
        } else if !ext.isEmpty {
            key = "ext:\(ext)"
        } else {
            key = "uti:\(node.contentTypeIdentifier)"
        }

        if let hit = cache[key] {
            return hit
        }

        let resolved: NSImage
        if node.isDirectory && !node.isPackage {
            resolved = NSWorkspace.shared.icon(for: .folder)
        } else if node.isPackage {
            if let pkgType = UTType(filenameExtension: ext) ?? UTType(node.contentTypeIdentifier) {
                resolved = NSWorkspace.shared.icon(for: pkgType)
            } else {
                resolved = NSWorkspace.shared.icon(for: .package)
            }
        } else if let utType = (!ext.isEmpty ? UTType(filenameExtension: ext) : nil) ?? UTType(node.contentTypeIdentifier) {
            resolved = NSWorkspace.shared.icon(for: utType)
        } else {
            resolved = NSWorkspace.shared.icon(for: .data)
        }

        cache[key] = resolved
        lruKeys.append(key)
        if lruKeys.count > maxEntries {
            let evicted = lruKeys.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        return resolved
    }

    public func clear() {
        cache.removeAll(keepingCapacity: false)
        lruKeys.removeAll(keepingCapacity: false)
    }
}

@MainActor
public protocol PanelWindowControlling: AnyObject {
    var isVisible: Bool { get }
    var focusMode: PanelFocusMode { get }
    func showPanel(near event: TriggerEvent, mode: PanelDockMode)
    func hidePanel(animated: Bool)
    func transitionFocus(to mode: PanelFocusMode)
    func togglePinToDesktop()
}

@MainActor
public final class PanelWindowController: PanelWindowControlling {
    public let model: PanelPresentationModel
    public let dragDropCoordinator: DragDropCoordinator
    public let previewHostController: PreviewHostPanelController
    public let previewEngine: PreviewEngine
    public let quickJumpController: QuickJumpPanelController
    public let multiSlotHandleController: MultiSlotDockHandleController

    public var folderSummaryProvider: (@Sendable (URL) async -> FolderQuickSummary?)?
    public var autoHideDelayMilliseconds: Int = 350
    public var preferredPanelSize: CGSize?
    public var preferredFreeFloatingOrigin: CGPoint?
    public var onPanelSizeChanged: ((CGSize) -> Void)?
    public var onFreeFloatingOriginChanged: ((CGPoint) -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?
    public var onFocusModeChanged: ((PanelFocusMode) -> Void)?
    public var onPinWindowLevelModeChanged: ((PinWindowLevelMode) -> Void)?
    public var onOutboundDragConcluded: (() -> Void)?
    public var onInboundDragConcluded: ((Bool) -> Void)?
    public private(set) var lastWakeLatencyMilliseconds: Double = 0.0
    public var mouseLocationProvider: @MainActor () -> CGPoint = { NSEvent.mouseLocation }
    public var voiceOverEnabledProvider: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }

    private final class PanelGeometryDelegate: NSObject, NSWindowDelegate {
        weak var owner: PanelWindowController?

        func windowDidResize(_ notification: Notification) {
            guard let owner,
                  !owner.isApplyingProgrammaticFrame,
                  let panel = notification.object as? NSPanel
            else {
                return
            }
            owner.handleUserPanelResize(panel.frame.size)
        }

        func windowDidMove(_ notification: Notification) {
            guard let owner,
                  !owner.isApplyingProgrammaticFrame,
                  let panel = notification.object as? NSPanel
            else {
                return
            }
            owner.handleUserPanelMove(panel.frame)
        }
    }

    private var slicePanel: SlicePanel?
    private var materialContainer: PanelMaterialContainerView?
    private let geometryDelegate = PanelGeometryDelegate()
    private var isApplyingProgrammaticFrame: Bool = false
    private var autoHideTask: Task<Void, Never>?
    private var postWakeGraceTask: Task<Void, Never>?
    private var isPointerInsidePanel: Bool = false
    private var currentDockMode: PanelDockMode = .edgeDrawer(.right)
    private var underlyingUnpinnedDockMode: PanelDockMode = .edgeDrawer(.right)
    nonisolated(unsafe) private var screenParametersObserver: NSObjectProtocol?
    nonisolated(unsafe) private var languageDidChangeObserver: NSObjectProtocol?

    public var isVisible: Bool {
        slicePanel?.isVisible ?? false
    }

    /// 当用户显式重新打开应用（Finder / Spotlight / 启动台 / 单实例唤醒）且主面板已可见时，
    /// 确保面板浮现于普通应用窗口之上（若此前处于 `.desktopAttached` 桌面底层钉驻，临时提升窗口层级至 `.floating`，防止被 Finder 遮挡造成“启动没反应”）。
    public func revealAboveWindowsForExplicitReopen() {
        guard let panel = slicePanel, panel.isVisible else { return }
        if panel.level.rawValue < NSWindow.Level.floating.rawValue {
            panel.level = .floating
        }
        panel.orderFrontRegardless()
    }

    public private(set) var focusMode: PanelFocusMode = .passiveNonActivating {
        didSet {
            model.focusMode = focusMode
            if oldValue != focusMode {
                onFocusModeChanged?(focusMode)
            }
        }
    }

    /// 暴露底层 SlicePanel 供单元测试核验 styleMask、collectionBehavior 与双焦点状态。
    public var underlyingPanelForTesting: SlicePanel {
        ensurePanelCreated()
    }

    public init(
        model: PanelPresentationModel = PanelPresentationModel(),
        dragDropCoordinator: DragDropCoordinator = DragDropCoordinator(),
        previewHostController: PreviewHostPanelController = PreviewHostPanelController(),
        previewEngine: PreviewEngine = PreviewEngine(),
        quickJumpController: QuickJumpPanelController = QuickJumpPanelController(),
        multiSlotHandleController: MultiSlotDockHandleController = MultiSlotDockHandleController()
    ) {
        self.model = model
        self.dragDropCoordinator = dragDropCoordinator
        self.previewHostController = previewHostController
        self.previewEngine = previewEngine
        self.quickJumpController = quickJumpController
        self.multiSlotHandleController = multiSlotHandleController
        self.geometryDelegate.owner = self

        wireModelCallbacks()

        self.screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemScreenParametersChanged()
            }
        }

        self.languageDidChangeObserver = NotificationCenter.default.addObserver(
            forName: L10n.languageDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.refreshLocalizedMetadata()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.refreshLocalizedMetadata()
                }
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        if let languageDidChangeObserver {
            NotificationCenter.default.removeObserver(languageDidChangeObserver)
        }
    }

    public func showPanel(near event: TriggerEvent, mode: PanelDockMode) {
        let wakeStart = ContinuousClock.now
        cancelAutoHideTimer()
        postWakeGraceTask?.cancel()
        postWakeGraceTask = nil
        quickJumpController.dismiss()
        let panel = ensurePanelCreated()
        let wasVisibleBeforeWake = panel.isVisible

        if mode != .pinnedToDesktop {
            underlyingUnpinnedDockMode = mode
        }
        let effectiveMode: PanelDockMode = model.isPinnedToDesktop ? .pinnedToDesktop : mode
        currentDockMode = effectiveMode
        applyWindowLevelForPinState(on: panel)

        // 若面板已处于 Pin to Desktop 常驻固定且当前可见、用户未通过新的物理边缘手势强制重停靠，
        // 严格保持当前钉驻位置不动，防止通过 Quick Jump 或菜单栏切换分组时钉驻面板突兀跳位！
        let shouldPreservePinnedFrame = model.isPinnedToDesktop && panel.isVisible && event.edge == nil

        if !shouldPreservePinnedFrame {
            let targetScreen = resolveTargetScreen(for: event)
            let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 100, y: 100, width: 1280, height: 800)
            let baseSize = preferredPanelSize ?? panel.frame.size

            var adjustedEvent = event
            if case .multiSlot(let slotEdge) = mode,
               event.source != .edgeHover && event.source != .edgeFlick && event.source != .dragToEdgeWake,
               let activeGroupID = model.activeGroup?.id
            {
                let slotAnchor = MultiSlotLayoutCalculator.computeSlotAnchorPoint(
                    for: activeGroupID,
                    edge: slotEdge,
                    allGroups: model.groups,
                    in: visibleFrame
                )
                adjustedEvent = TriggerEvent(
                    source: event.source,
                    edge: slotEdge,
                    screenDisplayID: event.screenDisplayID,
                    appKitCursorPoint: slotAnchor,
                    timestamp: event.timestamp
                )
            }

            let targetFrame = Self.computePanelFrame(
                in: visibleFrame,
                event: adjustedEvent,
                mode: effectiveMode,
                currentSize: baseSize,
                preferredFreeFloatingOrigin: preferredFreeFloatingOrigin
            )

            isApplyingProgrammaticFrame = true
            panel.setFrame(targetFrame, display: true)
            isApplyingProgrammaticFrame = false
        }

        // 双焦点铁律：默认被动悬停弹出必须锁定 allowKeyFocus = false 并通过 orderFrontRegardless() 呈现，
        // 严禁调用 NSApp.activate(ignoringOtherApps:) 或 makeKeyAndOrderFront(_:)。
        panel.isInlineRenaming = false
        model.renamingNodeID = nil
        focusMode = .passiveNonActivating
        panel.allowKeyFocus = false
        panel.setAccessibilityLabel(L10n.tr("边匣悬浮工作台", "Folder Slice Floating Workspace"))
        model.bumpClipboardInspectionRevision()
        panel.orderFrontRegardless()

        let elapsed = ContinuousClock.now - wakeStart
        let (sec, atto) = elapsed.components
        lastWakeLatencyMilliseconds = Double(sec) * 1000.0 + Double(atto) / 1_000_000_000_000_000.0

        if !wasVisibleBeforeWake {
            NSAccessibility.post(element: panel, notification: .windowCreated)
        }

        // VoiceOver 无障碍自动焦点衔接（F-22）：当系统启用了 VoiceOver 且用户主动按下全局快捷键呼出时，
        // 自动切入受控键入模式（不调用 NSApp.activate，按 Esc 立即归还原应用焦点），支持零鼠标完成“唤醒 -> 搜索 -> Space 预览 -> 右键菜单”。
        if event.source == .globalHotKey && voiceOverEnabledProvider() {
            transitionFocus(to: .explicitKeySearch)
        }

        syncMultiSlotHandles()
        isPointerInsidePanel = panel.frame.contains(mouseLocationProvider())
        onVisibilityChanged?(true)

        // 若为边缘手势/拖拽唤醒且指针因系统菜单栏或 Dock 偏移尚未落入面板矩形内，启动宽限期自动收起兜底，防止用户取消进入后面板永久滞留
        if !isPointerInsidePanel,
           (event.source == .edgeHover || event.source == .edgeFlick || event.source == .dragToEdgeWake)
        {
            let graceMs = max(1_200, autoHideDelayMilliseconds * 3)
            postWakeGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(graceMs))
                guard let self, !Task.isCancelled else { return }
                self.isPointerInsidePanel = self.slicePanel?.frame.contains(self.mouseLocationProvider()) ?? false
                if !self.isPointerInsidePanel {
                    self.scheduleAutoHideIfEligible()
                }
            }
        }
    }

    public func hidePanel(animated _: Bool) {
        cancelAutoHideTimer()
        postWakeGraceTask?.cancel()
        postWakeGraceTask = nil
        dragDropCoordinator.springLoadedController.cancelHover()
        previewHostController.closePreview()
        guard let panel = slicePanel else {
            syncMultiSlotHandles()
            return
        }
        let wasVisible = panel.isVisible

        // KeyFocused -> Hidden 安全退出序列
        panel.isInlineRenaming = false
        model.renamingNodeID = nil
        panel.makeFirstResponder(nil)
        panel.allowKeyFocus = false
        focusMode = .passiveNonActivating
        isPointerInsidePanel = false
        panel.orderOut(nil)
        syncMultiSlotHandles()
        if wasVisible {
            onVisibilityChanged?(false)
        }
    }

    public func transitionFocus(to mode: PanelFocusMode) {
        let panel = ensurePanelCreated()
        switch mode {
        case .passiveNonActivating:
            panel.isInlineRenaming = false
            guard focusMode != .passiveNonActivating || panel.allowKeyFocus || panel.isKeyWindow else {
                return
            }
            // KeyFocused -> VisibleFloating 标准 AppKit 安全焦点归还序列：
            // 1. makeFirstResponder(nil) 提交/清理未完成 IME 组合态
            // 2. allowKeyFocus = false 锁死 canBecomeKey
            // 3. 在零动画事务内 orderOut(nil) + orderFrontRegardless() 促使 WindowServer 立即将键盘焦点归还原前台应用
            // （严禁直接调用 panel.resignKey()）
            panel.makeFirstResponder(nil)
            panel.allowKeyFocus = false
            focusMode = .passiveNonActivating

            if panel.isVisible {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    panel.orderOut(nil)
                    panel.orderFrontRegardless()
                    CATransaction.commit()
                }
                isPointerInsidePanel = panel.frame.contains(mouseLocationProvider())
                if !isPointerInsidePanel && !previewHostController.isPointerInsidePreview {
                    scheduleAutoHideIfEligible()
                }
            }

        case .explicitKeySearch, .explicitKeyRename, .explicitKeyNavigation:
            cancelAutoHideTimer()
            if case .explicitKeyRename = mode {
                panel.isInlineRenaming = true
            } else {
                panel.isInlineRenaming = false
            }
            panel.allowKeyFocus = true
            focusMode = mode
            // 注意：仅调用 panel.makeKey() 接收键盘事件，绝不调用 NSApp.activate，系统菜单栏仍归属原工作应用
            if panel.isVisible {
                panel.makeKey()
                if mode == .explicitKeySearch {
                    // 确保 SwiftUI NSHostingView 已完成首帧子树布局，使 NSSearchField 立即可被定位并挂载 Field Editor (NSTextView)
                    panel.contentView?.layoutSubtreeIfNeeded()
                    if let searchField = Self.findFirstSearchField(in: panel.contentView),
                       panel.firstResponder !== searchField.currentEditor()
                    {
                        panel.makeFirstResponder(searchField)
                    }
                }
            }
        }
    }

    public func togglePinToDesktop() {
        model.isPinnedToDesktop.toggle()
        if let panel = slicePanel {
            applyWindowLevelForPinState(on: panel)
        }
        if model.isPinnedToDesktop {
            cancelAutoHideTimer()
        } else {
            scheduleAutoHideIfEligible()
        }
    }

    public func setPinWindowLevelMode(_ levelMode: PinWindowLevelMode) {
        model.pinWindowLevelMode = levelMode
        if let panel = slicePanel {
            applyWindowLevelForPinState(on: panel)
        }
        onPinWindowLevelModeChanged?(levelMode)
    }

    public func syncMultiSlotHandles(targetVisibleFrame: CGRect? = nil) {
        multiSlotHandleController.syncHandles(
            groups: model.groups,
            activeExpandedGroupID: model.activeGroup?.id,
            isMainPanelVisible: isVisible,
            targetVisibleFrame: targetVisibleFrame
        )
    }

    public func refreshLocalizedMetadata() {
        slicePanel?.setAccessibilityLabel(L10n.tr("边匣悬浮工作台", "Folder Slice Floating Workspace"))
        quickJumpController.refreshLocalizedAccessibility()
        if !multiSlotHandleController.activeHandleGroupIDs.isEmpty {
            syncMultiSlotHandles()
        }
    }

    /// 外接显示器热拔插 / 主屏切换 / 混合 DPI 变更时的安全几何迁移（E-02 / F-13）。
    public func reconcileFramesForDisplayChange(
        availableVisibleFrames: [CGRect],
        primaryVisibleFrame: CGRect
    ) {
        let validFrames = availableVisibleFrames.isEmpty ? [primaryVisibleFrame] : availableVisibleFrames
        quickJumpController.reconcileForScreenChange(
            primaryVisibleFrame: primaryVisibleFrame,
            allVisibleFrames: validFrames
        )
        syncMultiSlotHandles(targetVisibleFrame: primaryVisibleFrame)

        guard let panel = slicePanel else { return }
        let currentRect = panel.frame
        let totalArea = max(1.0, currentRect.width * currentRect.height)
        let maxOverlapRatio = validFrames.map { vf -> CGFloat in
            let inter = vf.intersection(currentRect)
            guard !inter.isNull && !inter.isEmpty else { return 0.0 }
            return (inter.width * inter.height) / totalArea
        }.max() ?? 0.0

        if maxOverlapRatio < 0.45 {
            let modeForEdge = (currentDockMode == .pinnedToDesktop) ? underlyingUnpinnedDockMode : currentDockMode
            let fallbackEdge: ScreenEdge? = switch modeForEdge {
            case .edgeDrawer(let e), .multiSlot(let e): e
            case .freeFloating, .pinnedToDesktop: nil
            }
            let anchorEvent = TriggerEvent(
                source: .statusBarClick,
                edge: fallbackEdge,
                screenDisplayID: CGMainDisplayID(),
                appKitCursorPoint: CGPoint(x: primaryVisibleFrame.midX, y: primaryVisibleFrame.midY)
            )
            let migratedFrame = Self.computePanelFrame(
                in: primaryVisibleFrame,
                event: anchorEvent,
                mode: currentDockMode,
                currentSize: preferredPanelSize ?? currentRect.size,
                preferredFreeFloatingOrigin: nil
            )
            isApplyingProgrammaticFrame = true
            panel.setFrame(migratedFrame, display: true)
            isApplyingProgrammaticFrame = false
        }
    }

    private func handleSystemScreenParametersChanged() {
        let screens = NSScreen.screens
        let visibleFrames = screens.map(\.visibleFrame)
        let primaryVisible = screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        reconcileFramesForDisplayChange(
            availableVisibleFrames: visibleFrames,
            primaryVisibleFrame: primaryVisible
        )
    }

    private func applyWindowLevelForPinState(on panel: SlicePanel) {
        if model.isPinnedToDesktop && model.pinWindowLevelMode == .desktopAttached {
            let desktopAttachedRaw = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            panel.level = NSWindow.Level(rawValue: desktopAttachedRaw)
        } else {
            panel.level = .floating
        }
    }

    public func toggleQuickLookPreview(for node: FileNode) {
        if previewHostController.isVisible
            && previewHostController.activeTriggerMode == .spaceBarPinned
            && previewHostController.activeNode?.id == node.id
        {
            previewHostController.closePreview()
            if focusMode == .explicitKeyNavigation {
                transitionFocus(to: .passiveNonActivating)
            }
        } else if let panel = slicePanel {
            previewHostController.showNodePreview(
                for: node,
                mode: .spaceBarPinned,
                relativeTo: panel.frame,
                mainPanelLevel: panel.level,
                searchHighlightKeyword: model.searchText,
                previewEngine: previewEngine,
                folderSummaryProvider: folderSummaryProvider,
                onEnterFolder: { [weak self] folderURL in
                    self?.model.onEnterSubfolder?(folderURL)
                }
            )
            // 当用户显式打开固定预览子面板（Space / 眼睛按钮 / 右键预览）时，若主面板可见且处于被动模式，
            // 提升至 .explicitKeyNavigation（不调用 NSApp.activate，保留原应用顶部菜单栏），使 ↑/↓/Space/Esc 可直接操控预览并在关闭时归还焦点。
            if panel.isVisible && !focusMode.isExplicitKeyFocused {
                transitionFocus(to: .explicitKeyNavigation)
            }
        }
    }

    public func handleRowHoverChanged(node: FileNode, isHovering: Bool) {
        guard model.hoverPreviewEnabled,
              model.renamingNodeID == nil,
              !dragDropCoordinator.isDraggingSessionActive,
              !model.isInboundDragHovering,
              let panel = slicePanel,
              panel.isVisible
        else {
            if !isHovering {
                previewHostController.cancelHoverPreview(closeIfHoverMode: true)
            }
            return
        }

        if isHovering {
            previewHostController.scheduleHoverPreview(
                for: node,
                relativeTo: panel.frame,
                mainPanelLevel: panel.level,
                delayMilliseconds: model.hoverPreviewDelayMilliseconds,
                searchHighlightKeyword: model.searchText,
                previewEngine: previewEngine,
                folderSummaryProvider: folderSummaryProvider,
                onEnterFolder: { [weak self] folderURL in
                    self?.model.onEnterSubfolder?(folderURL)
                }
            )
        } else {
            previewHostController.cancelHoverPreview(closeIfHoverMode: true)
        }
    }

    public func stepSelection(by direction: PanelArrowDirection) {
        let nodes = model.displayedNodes
        guard !nodes.isEmpty else { return }

        let currentIndex = model.selectedNodeID.flatMap { id in
            nodes.firstIndex(where: { $0.id == id })
        }

        let gridColumns: Int = if model.viewMode == .grid, let panelWidth = slicePanel?.frame.width {
            max(2, Int((panelWidth - 24) / (model.thumbnailSizeTier.pointDimension + 28)))
        } else {
            1
        }

        let targetIndex: Int
        if let currentIndex {
            switch direction {
            case .up:
                targetIndex = max(0, currentIndex - gridColumns)
            case .down:
                targetIndex = min(nodes.count - 1, currentIndex + gridColumns)
            case .left:
                targetIndex = max(0, currentIndex - 1)
            case .right:
                targetIndex = min(nodes.count - 1, currentIndex + 1)
            }
        } else {
            targetIndex = 0
        }

        let targetNode = nodes[targetIndex]
        model.selectSingle(targetNode.id)

        // 若当前 Space 预览已打开，按方向键实时同步刷新预览文件 (TC-PREV-06)
        if previewHostController.isVisible,
           previewHostController.activeTriggerMode == .spaceBarPinned,
           let panel = slicePanel
        {
            previewHostController.showNodePreview(
                for: targetNode,
                mode: .spaceBarPinned,
                relativeTo: panel.frame,
                mainPanelLevel: panel.level,
                searchHighlightKeyword: model.searchText,
                previewEngine: previewEngine,
                folderSummaryProvider: folderSummaryProvider,
                onEnterFolder: { [weak self] folderURL in
                    self?.model.onEnterSubfolder?(folderURL)
                }
            )
        }
    }

    /// 结束外部文件拖入会话；若未落盘取消（ESC / 拖离面板）且此前已发生弹簧加载深入子目录，则安全回退至起始目录（F-20 / TC-DRAG-08）。
    public func handleInboundDragSessionConcluded(didCommitDrop: Bool) {
        model.isAnyFileDragOverPanel = false
        model.isInboundDragHovering = false
        model.hoveredDropFolderNodeID = nil
        if let rollbackOriginURL = dragDropCoordinator.springLoadedController.endSession(didCommitDrop: didCommitDrop) {
            model.onNavigateToBreadcrumbURL?(rollbackOriginURL)
        }
        isPointerInsidePanel = slicePanel?.frame.contains(mouseLocationProvider()) ?? false
        onInboundDragConcluded?(didCommitDrop)
        scheduleAutoHideIfEligible()
    }

    // MARK: - Panel Construction & Wiring

    private func wireModelCallbacks() {
        model.onTogglePinToDesktop = { [weak self] in
            self?.togglePinToDesktop()
        }
        model.onSetPinWindowLevelMode = { [weak self] levelMode in
            guard let self else { return }
            if !self.model.isPinnedToDesktop {
                self.model.isPinnedToDesktop = true
                self.cancelAutoHideTimer()
            }
            self.setPinWindowLevelMode(levelMode)
        }
        dragDropCoordinator.springLoadedController.onArmedFolderChanged = { [weak self] nodeID in
            self?.model.springLoadingFolderNodeID = nodeID
        }
        dragDropCoordinator.springLoadedController.onSpringLoadEnterFolder = { [weak self] folderURL in
            self?.model.onEnterSubfolder?(folderURL)
        }
        previewHostController.onTriggerICloudDownload = { [weak self] url in
            self?.model.onTriggerICloudDownload?(url)
        }
        previewHostController.onExtractImageTextOCRRequested = { [weak self] node in
            self?.model.onInvokeCreatorToolAction?(.recognizeOCR, [node])
        }
        model.onReturnFocusToPreviousApp = { [weak self] in
            self?.model.renamingNodeID = nil
            self?.transitionFocus(to: .passiveNonActivating)
        }
        model.onPromoteToKeyFocusRequested = { [weak self] in
            self?.transitionFocus(to: .explicitKeySearch)
        }
        model.onPromoteToNavigationFocusRequested = { [weak self] in
            guard let self else { return }
            if !self.focusMode.isExplicitKeyFocused {
                self.transitionFocus(to: .explicitKeyNavigation)
            }
        }
        model.onMoveFocusFromSearchToResultsList = { [weak self] in
            guard let self, !self.model.displayedNodes.isEmpty else { return }
            self.slicePanel?.makeFirstResponder(nil)
            self.transitionFocus(to: .explicitKeyNavigation)
            if self.model.selectedNodeID == nil || !self.model.displayedNodes.contains(where: { $0.id == self.model.selectedNodeID }),
               let first = self.model.displayedNodes.first
            {
                self.model.selectSingle(first.id)
            }
        }
        model.onClosePanel = { [weak self] in
            self?.hidePanel(animated: true)
        }
        model.onToggleQuickLook = { [weak self] node in
            self?.toggleQuickLookPreview(for: node)
        }

        dragDropCoordinator.onDraggingSessionActiveChanged = { [weak self] isDragging in
            guard let self else { return }
            self.model.isOutboundDragActive = isDragging
            if isDragging {
                self.cancelAutoHideTimer()
                self.previewHostController.cancelHoverPreview(closeIfHoverMode: true)
            } else {
                self.isPointerInsidePanel = self.slicePanel?.frame.contains(self.mouseLocationProvider()) ?? false
                self.onOutboundDragConcluded?()
                self.scheduleAutoHideIfEligible()
            }
        }

        previewHostController.onPointerHoverChanged = { [weak self] isInsidePreview in
            guard let self else { return }
            if isInsidePreview {
                self.cancelAutoHideTimer()
            } else {
                if self.previewHostController.activeTriggerMode == .hoverDebounced && !self.isPointerInsidePanel {
                    self.previewHostController.closePreview()
                }
                self.scheduleAutoHideIfEligible()
            }
        }

        previewHostController.onCloseRequested = { [weak self] in
            guard let self else { return }
            if self.focusMode == .explicitKeyNavigation {
                self.transitionFocus(to: .passiveNonActivating)
            }
            self.isPointerInsidePanel = self.slicePanel?.frame.contains(self.mouseLocationProvider()) ?? false
            self.scheduleAutoHideIfEligible()
        }

        previewHostController.onNavigatePreviousRequested = { [weak self] in
            self?.stepSelection(by: .left)
        }

        previewHostController.onNavigateNextRequested = { [weak self] in
            self?.stepSelection(by: .right)
        }
    }

    private func ensurePanelCreated() -> SlicePanel {
        if let slicePanel {
            return slicePanel
        }

        let initialSize = preferredPanelSize ?? CGSize(width: 420, height: 590)
        let initialRect = CGRect(origin: CGPoint(x: 200, y: 160), size: initialSize)
        let panel = SlicePanel(contentRect: initialRect)
        panel.minSize = NSSize(width: 280, height: 380)
        panel.maxSize = NSSize(width: 640, height: 960)
        panel.delegate = geometryDelegate

        panel.onDidPromoteToExplicitKeyFocus = { [weak self] in
            guard let self else { return }
            self.cancelAutoHideTimer()
            if !self.focusMode.isExplicitKeyFocused {
                if self.model.renamingNodeID != nil {
                    self.focusMode = .explicitKeyRename(itemID: UUID())
                } else {
                    self.focusMode = .explicitKeySearch
                }
            }
        }

        panel.onEscapeKeyPressed = { [weak self] in
            guard let self else { return }
            if self.model.renamingNodeID != nil {
                self.model.onCancelInlineRename?()
                return
            }
            if self.previewHostController.isVisible {
                let wasSpacePinned = (self.previewHostController.activeTriggerMode == .spaceBarPinned)
                self.previewHostController.closePreview()
                if wasSpacePinned && self.focusMode == .explicitKeyNavigation {
                    self.transitionFocus(to: .passiveNonActivating)
                }
                return
            }
            if self.focusMode.isExplicitKeyFocused {
                self.transitionFocus(to: .passiveNonActivating)
            } else {
                self.hidePanel(animated: true)
            }
        }

        panel.onSpaceKeyPressed = { [weak self] in
            guard let self else { return }
            // 若当前正悬停于弹簧加载文件夹倒计时中，按一次 Space 立即加速进入子层级（F-20）
            if self.dragDropCoordinator.springLoadedController.accelerateImmediately() {
                return
            }
            if let selectedID = self.model.selectedNodeID,
               let node = self.model.displayedNodes.first(where: { $0.id == selectedID })
            {
                self.toggleQuickLookPreview(for: node)
            } else if let first = self.model.displayedNodes.first {
                self.model.selectSingle(first.id)
                self.toggleQuickLookPreview(for: first)
            }
        }

        panel.onArrowNavigationPressed = { [weak self] direction in
            guard let self else { return }
            if !self.focusMode.isExplicitKeyFocused {
                self.transitionFocus(to: .explicitKeyNavigation)
            }
            self.stepSelection(by: direction)
        }

        panel.onReturnKeyPressed = { [weak self] in
            guard let self,
                  let selectedID = self.model.selectedNodeID,
                  let node = self.model.displayedNodes.first(where: { $0.id == selectedID })
            else {
                return
            }
            self.model.onBeginInlineRename?(node)
        }

        panel.onOpenSelectedNodePressed = { [weak self] in
            guard let self,
                  let selectedID = self.model.selectedNodeID,
                  let node = self.model.displayedNodes.first(where: { $0.id == selectedID })
            else {
                return
            }
            self.model.onOpenNode?(node)
        }

        panel.onMoveSelectedToTrashPressed = { [weak self] in
            guard let self else { return }
            let selectedNodes = self.model.displayedNodes.filter { self.model.selectedNodeIDs.contains($0.id) }
            guard !selectedNodes.isEmpty else { return }
            if let batchHandler = self.model.onMoveNodesToTrash {
                batchHandler(selectedNodes)
            } else if let first = selectedNodes.first {
                self.model.onMoveNodeToTrash?(first)
            }
        }

        panel.onNavigateParentFolderPressed = { [weak self] in
            self?.model.onNavigateUpParentFolder?()
        }

        panel.onCreateNewFolderShortcutPressed = { [weak self] in
            self?.model.onCreateNewFolder?()
        }

        panel.onCommandSearchRequested = { [weak self] in
            self?.transitionFocus(to: .explicitKeySearch)
        }

        panel.onCloseWindowShortcutPressed = { [weak self] in
            self?.hidePanel(animated: true)
        }

        panel.onShowContextMenuForSelectedNodePressed = { [weak self] in
            self?.presentContextMenuForSelectedNode()
        }

        panel.onWillPresentContextMenu = { [weak self] in
            self?.model.bumpClipboardInspectionRevision()
        }

        panel.onCycleGroupShortcutPressed = { [weak self] forward in
            self?.cycleActiveGroup(forward: forward)
        }

        // Phase 4 F-26: Native File Clipboard (⌘C / ⌘V / ⌥⌘V), Select All (⌘A), Duplicate (⌘D) & Finder Color Tags (⌃0..⌃7)
        panel.onSelectAllNodesPressed = { [weak self] in
            self?.model.selectAllDisplayedNodes()
        }

        panel.onCopySelectedNodesPressed = { [weak self] in
            guard let self else { return }
            let selected = self.model.selectedDisplayedNodes
            guard !selected.isEmpty else { return }
            self.model.onCopyNodesToClipboard?(selected)
        }

        panel.onPasteFilesPressed = { [weak self] moveInsteadOfCopy in
            self?.model.onPasteFilesFromClipboard?(moveInsteadOfCopy)
        }

        panel.onDuplicateSelectedNodesPressed = { [weak self] in
            guard let self else { return }
            let selected = self.model.selectedDisplayedNodes
            guard !selected.isEmpty else { return }
            self.model.onDuplicateNodes?(selected)
        }

        panel.onToggleFinderTagShortcutPressed = { [weak self] tagColor in
            guard let self else { return }
            var selected = self.model.selectedDisplayedNodes
            if selected.isEmpty, let first = self.model.displayedNodes.first {
                self.model.selectSingle(first.id)
                selected = [first]
            }
            guard !selected.isEmpty else { return }
            if let tagColor {
                self.model.onToggleFinderTagOnNodes?(tagColor, selected)
            } else {
                self.model.onClearFinderTagsOnNodes?(selected)
            }
        }

        let container = PanelMaterialContainerView(frame: CGRect(origin: .zero, size: initialRect.size))
        container.autoresizingMask = [.width, .height]

        container.onPointerHoverChanged = { [weak self] isInside in
            guard let self else { return }
            self.isPointerInsidePanel = isInside
            if isInside {
                self.postWakeGraceTask?.cancel()
                self.postWakeGraceTask = nil
                self.cancelAutoHideTimer()
            } else {
                self.previewHostController.cancelHoverPreview(closeIfHoverMode: true)
                self.scheduleAutoHideIfEligible()
            }
        }

        container.onAnyFileDragOverPanelChanged = { [weak self] isOver in
            guard let self else { return }
            self.model.isAnyFileDragOverPanel = isOver
            if isOver {
                self.cancelAutoHideTimer()
                self.previewHostController.cancelHoverPreview(closeIfHoverMode: true)
            }
        }

        container.onInboundDragHoverChanged = { [weak self] hovering in
            guard let self else { return }
            self.model.isInboundDragHovering = hovering
            if hovering {
                self.cancelAutoHideTimer()
                self.previewHostController.cancelHoverPreview(closeIfHoverMode: true)
            } else {
                self.model.hoveredDropFolderNodeID = nil
            }
        }

        container.onInboundDragSessionConcluded = { [weak self] didCommitDrop in
            self?.handleInboundDragSessionConcluded(didCommitDrop: didCommitDrop)
        }

        container.onEvaluateInboundDragOperation = { [weak self] urls, modifiers, sourceMask in
            guard let self else { return [] }
            if let customEvaluator = self.model.onEvaluateInboundDropOperation {
                return customEvaluator(urls, modifiers, sourceMask)
            }
            return []
        }

        container.onInboundFilesDropped = { [weak self] urls, modifiers in
            self?.model.onInboundFilesDropped?(urls, modifiers) ?? false
        }

        let rootView = SlicePanelRootView(
            model: model,
            dragCoordinator: dragDropCoordinator,
            previewEngine: previewEngine,
            onRowHoverChanged: { [weak self] node, hovering in
                self?.handleRowHoverChanged(node: node, isHovering: hovering)
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]

        container.addSubview(hostingView)
        panel.contentView = container

        self.materialContainer = container
        self.slicePanel = panel
        return panel
    }

    private func scheduleAutoHideIfEligible() {
        cancelAutoHideTimer()
        guard isVisible,
              !model.isPinnedToDesktop,
              !focusMode.isExplicitKeyFocused,
              model.pendingDropConflict == nil,
              !isPointerInsidePanel,
              !previewHostController.isPointerInsidePreview,
              !dragDropCoordinator.isDraggingSessionActive,
              !model.isInboundDragHovering
        else {
            return
        }

        let delayMs = max(100, autoHideDelayMilliseconds)
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            let mouseLoc = self.mouseLocationProvider()
            let physicallyInMain = self.slicePanel?.frame.contains(mouseLoc) ?? false
            let physicallyInPreview = self.previewHostController.panelFrame?.contains(mouseLoc) ?? false
            guard !self.isPointerInsidePanel,
                  !physicallyInMain,
                  !self.previewHostController.isPointerInsidePreview,
                  !physicallyInPreview,
                  !self.dragDropCoordinator.isDraggingSessionActive,
                  !self.model.isInboundDragHovering,
                  !self.model.isPinnedToDesktop,
                  self.model.pendingDropConflict == nil,
                  !self.focusMode.isExplicitKeyFocused
            else {
                return
            }
            self.hidePanel(animated: true)
        }
    }

    private static func findFirstSearchField(in root: NSView?) -> NSSearchField? {
        guard let root else { return nil }
        if let search = root as? NSSearchField {
            return search
        }
        for subview in root.subviews {
            if let found = findFirstSearchField(in: subview) {
                return found
            }
        }
        return nil
    }

    private static func findInteractiveRowView(forNodeID nodeID: String, in root: NSView?) -> OutboundDragOverlay.InteractiveDragRowView? {
        guard let root else { return nil }
        if let row = root as? OutboundDragOverlay.InteractiveDragRowView, row.node?.id == nodeID {
            return row
        }
        for subview in root.subviews {
            if let found = findInteractiveRowView(forNodeID: nodeID, in: subview) {
                return found
            }
        }
        return nil
    }

    /// 键盘 / VoiceOver 无障碍循环切换文件夹分组（⌃Tab / ⌃⇧Tab）。
    public func cycleActiveGroup(forward: Bool) {
        let groups = model.groups
        guard groups.count > 1 else { return }
        let currentIdx = groups.firstIndex(where: { $0.id == model.activeGroup?.id }) ?? 0
        let nextIdx = forward
            ? ((currentIdx + 1) % groups.count)
            : ((currentIdx - 1 + groups.count) % groups.count)
        model.onSelectGroup?(groups[nextIdx].id)
    }

    /// 构造指定文件节点的完整原生上下文菜单（供右键、`VO+Shift+M`、`⌃Return` 键盘菜单与单元测试共用）。
    public func buildContextMenu(for node: FileNode) -> NSMenu {
        let batch = model.nodesForDrag(startingFrom: node)
        let isPinned = model.isNodePinned(node)
        return NodeContextMenuBuilder.shared.buildMenu(
            for: node,
            batch: batch,
            isPinned: isPinned,
            model: model
        )
    }

    /// 键盘 `⌃Return` / `⇧F10` / `⌘⇧M` 为当前选中文件弹出原生上下文菜单（支持无鼠标 VoiceOver 全链路闭环）。
    @discardableResult
    public func presentContextMenuForSelectedNode(actuallyPopUp: Bool = true) -> NSMenu? {
        let targetNode: FileNode? = if let selID = model.selectedNodeID,
                                       let matched = model.displayedNodes.first(where: { $0.id == selID })
        {
            matched
        } else if let first = model.displayedNodes.first {
            {
                model.selectSingle(first.id)
                return first
            }()
        } else {
            nil
        }

        guard let node = targetNode else { return nil }
        let menu = buildContextMenu(for: node)
        guard actuallyPopUp, let panel = slicePanel, panel.isVisible else {
            return menu
        }

        if let rowView = Self.findInteractiveRowView(forNodeID: node.id, in: panel.contentView) {
            menu.popUp(positioning: nil, at: CGPoint(x: 20, y: rowView.bounds.midY), in: rowView)
        } else if let contentView = panel.contentView {
            menu.popUp(positioning: nil, at: CGPoint(x: 36, y: contentView.bounds.midY), in: contentView)
        }
        return menu
    }

    private func cancelAutoHideTimer() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func resolveTargetScreen(for event: TriggerEvent) -> NSScreen? {
        if let matchedByID = NSScreen.screens.first(where: { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            return id == event.screenDisplayID
        }) {
            return matchedByID
        }
        if let matchedByPoint = NSScreen.screens.first(where: { $0.frame.contains(event.appKitCursorPoint) }) {
            return matchedByPoint
        }
        return NSScreen.screens.first
    }

    private func handleUserPanelResize(_ newSize: CGSize) {
        let clamped = CGSize(
            width: max(280, min(640, round(newSize.width))),
            height: max(380, min(960, round(newSize.height)))
        )
        preferredPanelSize = clamped
        onPanelSizeChanged?(clamped)
    }

    private func handleUserPanelMove(_ newFrame: CGRect) {
        guard let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(newFrame) })?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        else {
            return
        }
        let distLeft = abs(newFrame.minX - screenFrame.minX)
        let distRight = abs(screenFrame.maxX - newFrame.maxX)
        let distTop = abs(screenFrame.maxY - newFrame.maxY)
        let distBottom = abs(newFrame.minY - screenFrame.minY)
        let minEdgeDist = min(min(distLeft, distRight), min(distTop, distBottom))

        // 用户将面板拖离屏幕四边超过 32pt（或当前已是自由悬浮模式）时，切换并记忆自由悬浮坐标
        if currentDockMode == .freeFloating || minEdgeDist > 32 {
            currentDockMode = .freeFloating
            let origin = CGPoint(x: round(newFrame.origin.x), y: round(newFrame.origin.y))
            preferredFreeFloatingOrigin = origin
            onFreeFloatingOriginChanged?(origin)
        }
    }

    public static func computePanelFrame(
        in visibleFrame: CGRect,
        event: TriggerEvent,
        mode: PanelDockMode,
        currentSize: CGSize,
        preferredFreeFloatingOrigin: CGPoint? = nil
    ) -> CGRect {
        let width = min(max(currentSize.width, 280), min(640, max(280, visibleFrame.width - 16)))
        let height = min(max(currentSize.height, 380), min(960, max(380, visibleFrame.height - 16)))
        let edgeFlushInset: CGFloat = 2
        let crossMargin: CGFloat = 8

        let effectiveEdge: ScreenEdge? = switch mode {
        case .edgeDrawer(let edge), .multiSlot(let edge):
            event.edge ?? edge
        case .freeFloating, .pinnedToDesktop:
            event.edge
        }

        var originX: CGFloat
        var originY: CGFloat

        if let edge = effectiveEdge {
            switch edge {
            case .left:
                originX = visibleFrame.minX + edgeFlushInset
                originY = event.appKitCursorPoint.y - height / 2
            case .right:
                originX = visibleFrame.maxX - width - edgeFlushInset
                originY = event.appKitCursorPoint.y - height / 2
            case .top:
                originX = event.appKitCursorPoint.x - width / 2
                originY = visibleFrame.maxY - height - edgeFlushInset
            case .bottom:
                originX = event.appKitCursorPoint.x - width / 2
                originY = visibleFrame.minY + edgeFlushInset
            }
            originX = min(max(visibleFrame.minX + edgeFlushInset, originX), visibleFrame.maxX - width - edgeFlushInset)
            originY = min(max(visibleFrame.minY + edgeFlushInset, originY), visibleFrame.maxY - height - edgeFlushInset)
        } else if let savedOrigin = preferredFreeFloatingOrigin {
            originX = min(max(visibleFrame.minX + crossMargin, savedOrigin.x), visibleFrame.maxX - width - crossMargin)
            originY = min(max(visibleFrame.minY + crossMargin, savedOrigin.y), visibleFrame.maxY - height - crossMargin)
        } else {
            originX = min(max(visibleFrame.minX + crossMargin, visibleFrame.maxX - width - 20), visibleFrame.maxX - width - crossMargin)
            originY = min(max(visibleFrame.minY + crossMargin, visibleFrame.midY - height / 2), visibleFrame.maxY - height - crossMargin)
        }

        return CGRect(x: round(originX), y: round(originY), width: width, height: height)
    }
}

// MARK: - Native AppKit NSSearchField Wrapper for Dual Focus First-Click & IME Esc Guard

struct DualFocusSearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onPromoteToKeyFocus: () -> Void
    var onTextChange: (String) -> Void
    var onMoveToResultsList: () -> Void
    var onEscapeExitFocus: () -> Void

    final class AccessibilityAwareSearchField: NSSearchField {
        var onPromoteToKeyFocus: (() -> Void)?

        override func accessibilityPerformPress() -> Bool {
            onPromoteToKeyFocus?()
            window?.makeFirstResponder(self)
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> AccessibilityAwareSearchField {
        let searchField = AccessibilityAwareSearchField(frame: .zero)
        searchField.onPromoteToKeyFocus = onPromoteToKeyFocus
        searchField.placeholderString = placeholder
        searchField.delegate = context.coordinator
        searchField.focusRingType = .exterior
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.font = .systemFont(ofSize: 12.5)
        searchField.setAccessibilityLabel(L10n.tr("搜索文件", "Search Files"))
        searchField.setAccessibilityHelp(
            L10n.tr(
                "支持文件名、中文拼音与首字母检索；按向下方向键移至文件列表，按 Esc 归还前序应用键盘焦点",
                "Search by filename or Pinyin; press Down Arrow to focus file list, Esc to return focus to previous app"
            )
        )
        searchField.setAccessibilityIdentifier("panel.searchField")
        return searchField
    }

    func updateNSView(_ nsView: AccessibilityAwareSearchField, context: Context) {
        context.coordinator.parent = self
        nsView.onPromoteToKeyFocus = onPromoteToKeyFocus
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        nsView.setAccessibilityLabel(L10n.tr("搜索文件", "Search Files"))
        nsView.setAccessibilityHelp(
            L10n.tr(
                "支持文件名、中文拼音与首字母检索；按向下方向键移至文件列表，按 Esc 归还前序应用键盘焦点",
                "Search by filename or Pinyin; press Down Arrow to focus file list, Esc to return focus to previous app"
            )
        )
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: DualFocusSearchField

        init(_ parent: DualFocusSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            let value = field.stringValue
            parent.text = value
            parent.onTextChange(value)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if textView.hasMarkedText() {
                    return false
                }
                parent.onEscapeExitFocus()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                if textView.hasMarkedText() {
                    return false
                }
                parent.onMoveToResultsList()
                return true
            }
            return false
        }
    }
}

// MARK: - Native Inline Rename TextField (Dual Focus KeyFocused + UTF-16 Stem Selection + Esc/Return/Blur)

struct InlineRenameTextField: NSViewRepresentable {
    @Binding var text: String
    let isPlainDirectory: Bool
    var selectEntireText: Bool = false
    var onCommit: (String) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: 12, weight: .medium)
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .exterior
        field.lineBreakMode = .byTruncatingTail

        DispatchQueue.main.async {
            guard let window = field.window else { return }
            window.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                if selectEntireText {
                    editor.selectedRange = NSRange(location: 0, length: (field.stringValue as NSString).length)
                } else {
                    editor.selectedRange = PanelPresentationModel.initialRenameSelectionRange(
                        for: field.stringValue,
                        isPlainDirectory: isPlainDirectory
                    )
                }
            }
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineRenameTextField
        private var didFinish = false

        init(_ parent: InlineRenameTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !didFinish else { return }
            didFinish = true
            guard let field = obj.object as? NSTextField else {
                parent.onCancel()
                return
            }
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                parent.onCancel()
            } else {
                parent.onCommit(field.stringValue)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if textView.hasMarkedText() { return false }
                guard !didFinish else { return true }
                didFinish = true
                parent.onCommit(control.stringValue)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if textView.hasMarkedText() { return false }
                guard !didFinish else { return true }
                didFinish = true
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

// MARK: - Async QLThumbnailGenerator Thumbnail View

struct FileThumbnailView: View {
    let node: FileNode
    let size: CGFloat
    let previewEngine: PreviewEngine

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnailImage: NSImage?

    var body: some View {
        Group {
            if let thumbnailImage {
                Image(nsImage: thumbnailImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: size >= 48 ? 6 : 3, style: .continuous))
            } else {
                Image(nsImage: SystemFileIconCache.shared.icon(for: node))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: "\(node.id)_\(Int(size))_\(Int((displayScale * 10).rounded()))_\(Int(node.modifiedAt.timeIntervalSince1970))") {
            guard node.isLocalMaterialized, !(node.isDirectory && !node.isPackage) else {
                thumbnailImage = nil
                return
            }
            let target = CGSize(width: size, height: size)
            let effectiveScale = max(1.0, displayScale)
            if let cgImg = await previewEngine.requestThumbnail(for: node, targetSize: target, scale: effectiveScale) {
                thumbnailImage = NSImage(cgImage: cgImg, size: NSSize(width: size, height: size))
            }
        }
    }
}

// MARK: - Unified Localized Context Menu & Creator Tools Submenu Builder (Phase 1 F-11 & Phase 3 F-21/F-22)

@MainActor
final class NodeContextMenuBuilder: NSObject {
    static let shared = NodeContextMenuBuilder()

    private final class ClosureMenuActionBox: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
    }

    @objc
    private func invokeMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ClosureMenuActionBox else { return }
        box.handler()
    }

    private func makeActionItem(
        title: String,
        image: NSImage? = nil,
        state: NSControl.StateValue = .off,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(invokeMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.image = image
        item.state = state
        item.representedObject = ClosureMenuActionBox(action)
        return item
    }

    private static func makeFinderTagSwatchImage(for color: FinderTagColor) -> NSImage {
        let nsColor: NSColor = switch color {
        case .gray: .systemGray
        case .green: .systemGreen
        case .purple: .systemPurple
        case .blue: .systemBlue
        case .yellow: .systemYellow
        case .red: .systemRed
        case .orange: .systemOrange
        }
        return NSImage(size: NSSize(width: 11, height: 11), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            nsColor.setFill()
            circle.fill()
            return true
        }
    }

    func buildMenu(
        for node: FileNode,
        batch: [FileNode],
        isPinned: Bool,
        model: PanelPresentationModel
    ) -> NSMenu {
        let effectiveBatch = batch.isEmpty ? [node] : batch
        return buildMenuWithClosures(
            node: node,
            batch: effectiveBatch,
            isPinned: isPinned,
            onOpen: { model.onOpenNode?(node) },
            onOpenWithApp: { appURL in model.onOpenNodeWithApplication?(node, appURL) },
            onQuickLook: {
                model.selectSingle(node.id)
                model.onToggleQuickLook?(node)
            },
            onTogglePin: { model.onTogglePinNode?(node) },
            onRevealInFinder: { model.onRevealInFinder?(node) },
            onCopyFilesToClipboard: { model.onCopyNodesToClipboard?(effectiveBatch) },
            onDuplicateFiles: { model.onDuplicateNodes?(effectiveBatch) },
            onToggleFinderTag: { color, targets in model.onToggleFinderTagOnNodes?(color, targets) },
            onClearFinderTags: { targets in model.onClearFinderTagsOnNodes?(targets) },
            onCopyPOSIX: { model.onCopyPath?(node) },
            onCopyEscaped: { model.onCopyEscapedPath?(node) },
            onCopyName: { model.onCopyFileName?(node) },
            onInvokeCreatorTool: { action, targetBatch in
                model.onInvokeCreatorToolAction?(action, targetBatch)
            },
            onBeginRename: { model.onBeginInlineRename?(node) },
            onCreateNewFolder: { model.onCreateNewFolder?() },
            onMoveToTrash: {
                if let batchTrash = model.onMoveNodesToTrash {
                    batchTrash(effectiveBatch)
                } else {
                    model.onMoveNodeToTrash?(node)
                }
            }
        )
    }

    func buildMenuWithClosures(
        node: FileNode,
        batch: [FileNode],
        isPinned: Bool,
        onOpen: @escaping @MainActor () -> Void,
        onOpenWithApp: (@MainActor (URL) -> Void)? = nil,
        onQuickLook: @escaping @MainActor () -> Void,
        onTogglePin: @escaping @MainActor () -> Void,
        onRevealInFinder: @escaping @MainActor () -> Void,
        onCopyFilesToClipboard: (@MainActor () -> Void)? = nil,
        onDuplicateFiles: (@MainActor () -> Void)? = nil,
        onToggleFinderTag: (@MainActor (FinderTagColor, [FileNode]) -> Void)? = nil,
        onClearFinderTags: (@MainActor ([FileNode]) -> Void)? = nil,
        onCopyPOSIX: @escaping @MainActor () -> Void,
        onCopyEscaped: @escaping @MainActor () -> Void,
        onCopyName: @escaping @MainActor () -> Void,
        onInvokeCreatorTool: (@MainActor (CreatorToolQuickAction, [FileNode]) -> Void)?,
        onBeginRename: (@MainActor () -> Void)?,
        onCreateNewFolder: (@MainActor () -> Void)?,
        onMoveToTrash: (@MainActor () -> Void)?
    ) -> NSMenu {
        let isPlainFolder = node.isDirectory && !node.isPackage
        let effectiveBatch = batch.isEmpty ? [node] : batch
        let contextMenu = NSMenu(title: L10n.tr("文件操作", "File Actions"))

        contextMenu.addItem(
            makeActionItem(
                title: isPlainFolder
                    ? L10n.tr("在面板中进入此文件夹", "Enter Folder in Panel")
                    : L10n.tr("打开文件", "Open File"),
                action: onOpen
            )
        )

        // Phase 4 F-26: 原生「打开方式 (Open With)」应用生态联动子菜单（仅针对单个本地文件或 Package 包按需懒查询）
        if effectiveBatch.count == 1,
           !isPlainFolder,
           node.isLocalMaterialized,
           let onOpenWithApp
        {
            let candidateApps = NSWorkspace.shared.urlsForApplications(toOpen: node.url)
            if !candidateApps.isEmpty {
                let openWithSubmenu = NSMenu(title: L10n.tr("打开方式", "Open With"))
                let defaultAppURL = NSWorkspace.shared.urlForApplication(toOpen: node.url)?.standardizedFileURL
                let orderedApps = candidateApps.sorted { lhs, rhs in
                    let lhsDefault = (lhs.standardizedFileURL == defaultAppURL)
                    let rhsDefault = (rhs.standardizedFileURL == defaultAppURL)
                    if lhsDefault != rhsDefault { return lhsDefault }
                    return lhs.deletingPathExtension().lastPathComponent
                        .localizedStandardCompare(rhs.deletingPathExtension().lastPathComponent) == .orderedAscending
                }
                for (index, appURL) in orderedApps.prefix(10).enumerated() {
                    let baseName = appURL.deletingPathExtension().lastPathComponent
                    let isDefault = (index == 0 && appURL.standardizedFileURL == defaultAppURL)
                    let title = isDefault
                        ? "\(baseName) (\(L10n.tr("默认", "Default")))"
                        : baseName
                    let icon = (NSWorkspace.shared.icon(forFile: appURL.path).copy() as? NSImage)
                    icon?.size = NSSize(width: 16, height: 16)
                    openWithSubmenu.addItem(
                        makeActionItem(title: title, image: icon) {
                            onOpenWithApp(appURL)
                        }
                    )
                }
                let openWithRoot = NSMenuItem(
                    title: L10n.tr("打开方式", "Open With"),
                    action: nil,
                    keyEquivalent: ""
                )
                openWithRoot.submenu = openWithSubmenu
                contextMenu.addItem(openWithRoot)
            }
        }

        contextMenu.addItem(
            makeActionItem(
                title: L10n.tr("快速预览 (Space)", "Quick Preview (Space)"),
                action: onQuickLook
            )
        )
        contextMenu.addItem(
            makeActionItem(
                title: isPinned
                    ? L10n.tr("从置顶栏移除", "Remove from Pinned Strip")
                    : L10n.tr("固定到当前分组置顶栏", "Pin to Current Group"),
                action: onTogglePin
            )
        )

        // Phase 4 F-26: Finder 7 色标签直接编辑子菜单（支持单选与批量，保留自定义文字标签，支持 ⌃1..⌃7 快捷键）
        if let onToggleFinderTag, let onClearFinderTags, effectiveBatch.contains(where: \.isLocalMaterialized) {
            let tagSubmenu = NSMenu(title: L10n.tr("Finder 标签", "Finder Tags"))
            for (idx, tagColor) in FinderTagColor.displayOrdered.enumerated() {
                let matchingCount = effectiveBatch.filter { $0.finderTagColors.contains(tagColor.rawValue) }.count
                let itemState: NSControl.StateValue = if matchingCount == effectiveBatch.count {
                    .on
                } else if matchingCount > 0 {
                    .mixed
                } else {
                    .off
                }
                let shortcutHint = "⌃\(idx + 1)"
                tagSubmenu.addItem(
                    makeActionItem(
                        title: "\(tagColor.displayName) (\(shortcutHint))",
                        image: Self.makeFinderTagSwatchImage(for: tagColor),
                        state: itemState
                    ) {
                        onToggleFinderTag(tagColor, effectiveBatch)
                    }
                )
            }
            let anyHasColorTag = effectiveBatch.contains { !$0.finderTagColors.isEmpty }
            if anyHasColorTag {
                tagSubmenu.addItem(.separator())
                tagSubmenu.addItem(
                    makeActionItem(title: L10n.tr("清除颜色标签 (⌃0)", "Clear Color Tags (⌃0)")) {
                        onClearFinderTags(effectiveBatch)
                    }
                )
            }
            let tagRoot = NSMenuItem(
                title: L10n.tr("Finder 标签", "Finder Tags"),
                action: nil,
                keyEquivalent: ""
            )
            tagRoot.submenu = tagSubmenu
            contextMenu.addItem(tagRoot)
        }

        // Phase 3 F-21: 100% 本地离线创作者工具子菜单（按选中文件类型自适应呈现）
        let creatorActions = PanelPresentationModel.supportedCreatorToolActions(for: effectiveBatch)
        if !creatorActions.isEmpty, let onInvokeCreatorTool {
            contextMenu.addItem(.separator())
            let creatorSubmenu = NSMenu(title: L10n.tr("创作者工具 (本地离线)", "Creator Tools (Local Offline)"))
            for toolAction in creatorActions {
                let itemTitle: String = if effectiveBatch.count > 1 {
                    "\(toolAction.displayTitle) (\(effectiveBatch.count))"
                } else {
                    toolAction.displayTitle
                }
                creatorSubmenu.addItem(
                    makeActionItem(title: itemTitle) {
                        onInvokeCreatorTool(toolAction, effectiveBatch)
                    }
                )
            }
            let creatorRoot = NSMenuItem(
                title: L10n.tr("创作者工具 (本地离线)", "Creator Tools (Local Offline)"),
                action: nil,
                keyEquivalent: ""
            )
            creatorRoot.submenu = creatorSubmenu
            contextMenu.addItem(creatorRoot)
        }

        contextMenu.addItem(.separator())

        if let onCopyFilesToClipboard {
            let copyTitle = effectiveBatch.count > 1
                ? L10n.tr("拷贝 \(effectiveBatch.count) 个项目 (⌘C)", "Copy \(effectiveBatch.count) Items (⌘C)")
                : L10n.tr("拷贝项目 (⌘C)", "Copy Item (⌘C)")
            contextMenu.addItem(makeActionItem(title: copyTitle, action: onCopyFilesToClipboard))
        }

        if let onDuplicateFiles {
            let dupTitle = effectiveBatch.count > 1
                ? L10n.tr("创建 \(effectiveBatch.count) 个项目的副本 (⌘D)", "Duplicate \(effectiveBatch.count) Items (⌘D)")
                : L10n.tr("创建副本 (⌘D)", "Duplicate (⌘D)")
            contextMenu.addItem(makeActionItem(title: dupTitle, action: onDuplicateFiles))
        }

        contextMenu.addItem(
            makeActionItem(
                title: L10n.tr("在 Finder 中显示", "Show in Finder"),
                action: onRevealInFinder
            )
        )

        let copySubmenu = NSMenu(title: L10n.tr("复制路径", "Copy Path"))
        copySubmenu.addItem(makeActionItem(title: L10n.tr("复制 POSIX 路径", "Copy POSIX Path"), action: onCopyPOSIX))
        copySubmenu.addItem(makeActionItem(title: L10n.tr("复制终端转义路径", "Copy Shell-Escaped Path"), action: onCopyEscaped))
        copySubmenu.addItem(makeActionItem(title: L10n.tr("仅复制文件名", "Copy Filename Only"), action: onCopyName))

        let copyRootItem = NSMenuItem(
            title: L10n.tr("复制路径与名称", "Copy Path & Name"),
            action: nil,
            keyEquivalent: ""
        )
        copyRootItem.submenu = copySubmenu
        contextMenu.addItem(copyRootItem)

        if onBeginRename != nil || onCreateNewFolder != nil {
            contextMenu.addItem(.separator())
            if let onBeginRename {
                contextMenu.addItem(
                    makeActionItem(
                        title: L10n.tr("重命名… (Return)", "Rename… (Return)"),
                        action: onBeginRename
                    )
                )
            }
            if let onCreateNewFolder {
                contextMenu.addItem(
                    makeActionItem(
                        title: L10n.tr("新建文件夹 (⇧⌘N)", "New Folder (⇧⌘N)"),
                        action: onCreateNewFolder
                    )
                )
            }
        }
        if let onMoveToTrash {
            contextMenu.addItem(.separator())
            contextMenu.addItem(
                makeActionItem(
                    title: L10n.tr("移到废纸篓", "Move to Trash"),
                    action: onMoveToTrash
                )
            )
        }

        return contextMenu
    }
}

// MARK: - Native Outbound Drag + Inbound Folder Drop + Context Menu Overlay

struct OutboundDragOverlay: NSViewRepresentable {
    let node: FileNode
    let isPinned: Bool
    let isSelected: Bool
    let coordinator: DragDropCoordinator
    let nodesToDragProvider: () -> [FileNode]
    let onClick: (NSEvent.ModifierFlags) -> Void
    var onAccessibilityActivateFocus: (() -> Void)? = nil
    let onDoubleClick: () -> Void
    let onHoverChanged: (Bool) -> Void
    var onOpenWithApp: (@MainActor (URL) -> Void)? = nil
    let onQuickLook: () -> Void
    let onTogglePin: () -> Void
    let onRevealInFinder: () -> Void
    var onCopyFilesToClipboard: (@MainActor ([FileNode]) -> Void)? = nil
    var onDuplicateFiles: (@MainActor ([FileNode]) -> Void)? = nil
    var onToggleFinderTag: (@MainActor (FinderTagColor, [FileNode]) -> Void)? = nil
    var onClearFinderTags: (@MainActor ([FileNode]) -> Void)? = nil
    let onCopyPOSIXPath: () -> Void
    let onCopyEscapedPath: () -> Void
    let onCopyFileName: () -> Void
    let onInvokeCreatorTool: (@MainActor (CreatorToolQuickAction, [FileNode]) -> Void)?
    let onBeginRename: (@MainActor () -> Void)?
    let onCreateNewFolder: (@MainActor () -> Void)?
    let onMoveToTrash: (@MainActor () -> Void)?
    let currentDirectoryProvider: (() -> URL?)?
    let onFolderDropHoverChanged: ((Bool) -> Void)?
    let onEvaluateDropIntoFolder: (([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
    let onFilesDroppedIntoFolder: (([URL], NSEvent.ModifierFlags) -> Bool)?

    func makeNSView(context _: Context) -> InteractiveDragRowView {
        let view = InteractiveDragRowView()
        view.coordinator = coordinator
        return view
    }

    func updateNSView(_ nsView: InteractiveDragRowView, context _: Context) {
        nsView.node = node
        nsView.isPinned = isPinned
        nsView.isRowSelected = isSelected
        nsView.coordinator = coordinator
        nsView.nodesToDragProvider = nodesToDragProvider
        nsView.onClick = onClick
        nsView.onAccessibilityActivateFocus = onAccessibilityActivateFocus
        nsView.onDoubleClick = onDoubleClick
        nsView.onHoverChanged = onHoverChanged
        nsView.onOpenWithApp = onOpenWithApp
        nsView.onQuickLook = onQuickLook
        nsView.onTogglePin = onTogglePin
        nsView.onRevealInFinder = onRevealInFinder
        nsView.onCopyFilesToClipboard = onCopyFilesToClipboard
        nsView.onDuplicateFiles = onDuplicateFiles
        nsView.onToggleFinderTag = onToggleFinderTag
        nsView.onClearFinderTags = onClearFinderTags
        nsView.onCopyPOSIXPath = onCopyPOSIXPath
        nsView.onCopyEscapedPath = onCopyEscapedPath
        nsView.onCopyFileName = onCopyFileName
        nsView.onInvokeCreatorTool = onInvokeCreatorTool
        nsView.onBeginRename = onBeginRename
        nsView.onCreateNewFolder = onCreateNewFolder
        nsView.onMoveToTrash = onMoveToTrash
        nsView.currentDirectoryProvider = currentDirectoryProvider
        nsView.onFolderDropHoverChanged = onFolderDropHoverChanged
        nsView.onEvaluateDropIntoFolder = onEvaluateDropIntoFolder
        nsView.onFilesDroppedIntoFolder = onFilesDroppedIntoFolder
        nsView.syncDropRegistration()
    }

    final class InteractiveDragRowView: NSView {
        var node: FileNode?
        var isPinned: Bool = false
        var isRowSelected: Bool = false
        weak var coordinator: DragDropCoordinator?
        var nodesToDragProvider: (() -> [FileNode])?
        var onClick: ((NSEvent.ModifierFlags) -> Void)?
        var onAccessibilityActivateFocus: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        var onHoverChanged: ((Bool) -> Void)?
        var onOpenWithApp: (@MainActor (URL) -> Void)?
        var onQuickLook: (() -> Void)?
        var onTogglePin: (() -> Void)?
        var onRevealInFinder: (() -> Void)?
        var onCopyFilesToClipboard: (@MainActor ([FileNode]) -> Void)?
        var onDuplicateFiles: (@MainActor ([FileNode]) -> Void)?
        var onToggleFinderTag: (@MainActor (FinderTagColor, [FileNode]) -> Void)?
        var onClearFinderTags: (@MainActor ([FileNode]) -> Void)?
        var onCopyPOSIXPath: (() -> Void)?
        var onCopyEscapedPath: (() -> Void)?
        var onCopyFileName: (() -> Void)?
        var onInvokeCreatorTool: (@MainActor (CreatorToolQuickAction, [FileNode]) -> Void)?
        var onBeginRename: (@MainActor () -> Void)?
        var onCreateNewFolder: (@MainActor () -> Void)?
        var onMoveToTrash: (@MainActor () -> Void)?
        var currentDirectoryProvider: (() -> URL?)?
        var onFolderDropHoverChanged: ((Bool) -> Void)?
        var onEvaluateDropIntoFolder: (([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
        var onFilesDroppedIntoFolder: (([URL], NSEvent.ModifierFlags) -> Bool)?

        private var downEvent: NSEvent?
        private var didStartDrag = false
        private var trackingAreaRef: NSTrackingArea?
        private var isRegisteredForFolderDrop = false

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            // 允许在非激活态面板中无需先激活窗口即可单次按下直接拖出文件！
            true
        }

        // MARK: - Phase 3 F-22: VoiceOver & Keyboard Accessibility Support

        override func isAccessibilityElement() -> Bool { true }

        override func accessibilityRole() -> NSAccessibility.Role? { .button }

        override func accessibilityIdentifier() -> String {
            "panel.fileItem.\(node?.name ?? "unknown")"
        }

        override func accessibilityLabel() -> String? {
            guard let node else { return nil }
            var parts: [String] = [node.name]
            if node.isPackage {
                parts.append(L10n.tr("原子包", "Package Bundle"))
            } else if node.isDirectory {
                parts.append(L10n.tr("文件夹", "Folder"))
            } else {
                parts.append(ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file))
            }
            if isPinned {
                parts.append(L10n.tr("已置顶", "Pinned"))
            }
            if node.isICloudDataless {
                parts.append(L10n.tr("iCloud 云端占位未下载", "iCloud Not Downloaded"))
            } else if node.isBrokenLink {
                parts.append(L10n.tr("失效链接", "Broken Link"))
            }
            if isRowSelected {
                parts.append(L10n.tr("已选中", "Selected"))
            }
            return parts.joined(separator: ", ")
        }

        override func accessibilityHelp() -> String? {
            L10n.tr(
                "点击选中，双击或按 ⌘↓ 打开，按 Space 快速预览，按 ⌃Return 或 VO+Shift+M 打开右键与离线创作者工具菜单",
                "Click to select, double-click or press ⌘↓ to open, Space for Quick Preview, ⌃Return or VO+Shift+M for context & Creator Tools menu"
            )
        }

        override func accessibilityPerformPress() -> Bool {
            onClick?([])
            onAccessibilityActivateFocus?()
            return true
        }

        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            guard let node else { return nil }
            let isPlainFolder = node.isDirectory && !node.isPackage
            let previewAction = NSAccessibilityCustomAction(
                name: L10n.tr("快速预览 (Space)", "Quick Preview (Space)")
            ) { [weak self] in
                self?.onClick?([])
                self?.onAccessibilityActivateFocus?()
                self?.onQuickLook?()
                return true
            }
            let openAction = NSAccessibilityCustomAction(
                name: isPlainFolder
                    ? L10n.tr("在面板中进入此文件夹", "Enter Folder in Panel")
                    : L10n.tr("打开文件", "Open File")
            ) { [weak self] in
                self?.onDoubleClick?()
                return true
            }
            let pinAction = NSAccessibilityCustomAction(
                name: isPinned
                    ? L10n.tr("从置顶栏移除", "Remove from Pinned Strip")
                    : L10n.tr("固定到当前分组置顶栏", "Pin to Current Group")
            ) { [weak self] in
                self?.onTogglePin?()
                return true
            }
            return [previewAction, openAction, pinAction]
        }

        override func accessibilityPerformShowMenu() -> Bool {
            guard let contextMenu = buildRowMenu() else { return false }
            contextMenu.popUp(positioning: nil, at: CGPoint(x: 18, y: bounds.midY), in: self)
            return true
        }

        func syncDropRegistration() {
            let canAcceptFolderDrop = (node?.isDirectory == true) && (node?.isPackage == false) && (onFilesDroppedIntoFolder != nil)
            if canAcceptFolderDrop && !isRegisteredForFolderDrop {
                registerForDraggedTypes([.fileURL])
                isRegisteredForFolderDrop = true
            } else if !canAcceptFolderDrop && isRegisteredForFolderDrop {
                unregisterDraggedTypes()
                isRegisteredForFolderDrop = false
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingAreaRef {
                removeTrackingArea(trackingAreaRef)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            onHoverChanged?(false)
        }

        override func mouseDown(with event: NSEvent) {
            downEvent = event
            didStartDrag = false
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // 若当前已多选且不带修饰键按下准备拖拽，延后至 mouseUp 再收窄为单选，避免按下瞬间冲掉多选集
            if !flags.contains(.command) && !flags.contains(.shift) {
                let candidateCount = nodesToDragProvider?().count ?? 1
                if candidateCount <= 1 {
                    onClick?(flags)
                }
            } else {
                onClick?(flags)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag,
                  let start = downEvent,
                  let node,
                  let coordinator
            else {
                return
            }
            let dx = event.locationInWindow.x - start.locationInWindow.x
            let dy = event.locationInWindow.y - start.locationInWindow.y
            if hypot(dx, dy) >= 3.0 {
                didStartDrag = true
                onHoverChanged?(false)
                let batch = nodesToDragProvider?() ?? [node]
                coordinator.beginDrag(nodes: batch, from: self, event: start)
            }
        }

        override func mouseUp(with event: NSEvent) {
            if !didStartDrag {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if !flags.contains(.command) && !flags.contains(.shift) {
                    onClick?(flags)
                }
                if event.clickCount == 2 {
                    onDoubleClick?()
                }
            }
            downEvent = nil
            didStartDrag = false
        }

        // MARK: - Subfolder Card NSDraggingDestination + 600ms Spring-Loaded Folder (Phase 2 F-20)

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
            guard !urls.isEmpty, let evaluator = onEvaluateDropIntoFolder else { return [] }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            let op = evaluator(urls, modifiers, sender.draggingSourceOperationMask)
            onFolderDropHoverChanged?(op != [])
            if op != [], let node {
                _ = coordinator?.springLoadedController.armHover(
                    targetNode: node,
                    draggedURLs: urls,
                    currentDirectoryURL: currentDirectoryProvider?()
                )
            } else {
                coordinator?.springLoadedController.cancelHover()
            }
            return op
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
            guard !urls.isEmpty, let evaluator = onEvaluateDropIntoFolder else { return [] }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            let op = evaluator(urls, modifiers, sender.draggingSourceOperationMask)
            onFolderDropHoverChanged?(op != [])
            if op != [], let node {
                _ = coordinator?.springLoadedController.armHover(
                    targetNode: node,
                    draggedURLs: urls,
                    currentDirectoryURL: currentDirectoryProvider?()
                )
            } else {
                coordinator?.springLoadedController.cancelHover()
            }
            return op
        }

        override func draggingExited(_: (any NSDraggingInfo)?) {
            coordinator?.springLoadedController.cancelHover()
            onFolderDropHoverChanged?(false)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            _ = coordinator?.springLoadedController.endSession(didCommitDrop: true)
            onFolderDropHoverChanged?(false)
            let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            return onFilesDroppedIntoFolder?(urls, modifiers) ?? false
        }

        private static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
            let classes: [AnyClass] = [NSURL.self]
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            return (pasteboard.readObjects(forClasses: classes, options: options) as? [URL]) ?? []
        }

        // MARK: - Native Lightweight Context Menu + Phase 3 Creator Tools Submenu (F-11 / F-21)

        private func buildRowMenu() -> NSMenu? {
            guard let node else { return nil }
            let currentDragBatch = nodesToDragProvider?() ?? []
            let effectiveBatch: [FileNode]
            if currentDragBatch.contains(where: { $0.id == node.id }) {
                effectiveBatch = currentDragBatch
            } else {
                onClick?([])
                effectiveBatch = [node]
            }

            let copyClosure: (@MainActor () -> Void)? = if let cb = onCopyFilesToClipboard {
                { @MainActor in cb(effectiveBatch) }
            } else {
                nil
            }
            let dupClosure: (@MainActor () -> Void)? = if let cb = onDuplicateFiles {
                { @MainActor in cb(effectiveBatch) }
            } else {
                nil
            }

            return NodeContextMenuBuilder.shared.buildMenuWithClosures(
                node: node,
                batch: effectiveBatch,
                isPinned: isPinned,
                onOpen: { [weak self] in self?.onDoubleClick?() },
                onOpenWithApp: onOpenWithApp,
                onQuickLook: { [weak self] in self?.onQuickLook?() },
                onTogglePin: { [weak self] in self?.onTogglePin?() },
                onRevealInFinder: { [weak self] in self?.onRevealInFinder?() },
                onCopyFilesToClipboard: copyClosure,
                onDuplicateFiles: dupClosure,
                onToggleFinderTag: onToggleFinderTag,
                onClearFinderTags: onClearFinderTags,
                onCopyPOSIX: { [weak self] in self?.onCopyPOSIXPath?() },
                onCopyEscaped: { [weak self] in self?.onCopyEscapedPath?() },
                onCopyName: { [weak self] in self?.onCopyFileName?() },
                onInvokeCreatorTool: onInvokeCreatorTool,
                onBeginRename: onBeginRename,
                onCreateNewFolder: onCreateNewFolder,
                onMoveToTrash: onMoveToTrash
            )
        }

        override func menu(for _: NSEvent) -> NSMenu? {
            buildRowMenu()
        }
    }
}

// MARK: - Group Tab 400ms Drag-Hover Auto-Switch & Direct Drop Overlay

struct GroupTabDragHoverOverlay: NSViewRepresentable {
    let groupName: String
    let currentSymbolName: String
    let isActiveGroup: Bool
    let canMoveLeft: Bool
    let canMoveRight: Bool
    let onSelect: () -> Void
    let onRenamePrompt: () -> Void
    let onSelectSymbol: ((String) -> Void)?
    let onMoveLeft: (() -> Void)?
    let onMoveRight: (() -> Void)?
    let onDeleteGroup: (() -> Void)?
    let onDragHoverChanged: (Bool) -> Void
    let onEvaluateDrop: ([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation
    let onPerformDrop: ([URL], NSEvent.ModifierFlags) -> Bool

    func makeNSView(context _: Context) -> TabHoverDestinationView {
        TabHoverDestinationView()
    }

    func updateNSView(_ nsView: TabHoverDestinationView, context _: Context) {
        nsView.groupName = groupName
        nsView.currentSymbolName = currentSymbolName
        nsView.isActiveGroup = isActiveGroup
        nsView.canMoveLeft = canMoveLeft
        nsView.canMoveRight = canMoveRight
        nsView.onSelect = onSelect
        nsView.onRenamePrompt = onRenamePrompt
        nsView.onSelectSymbol = onSelectSymbol
        nsView.onMoveLeft = onMoveLeft
        nsView.onMoveRight = onMoveRight
        nsView.onDeleteGroup = onDeleteGroup
        nsView.onDragHoverChanged = onDragHoverChanged
        nsView.onEvaluateDrop = onEvaluateDrop
        nsView.onPerformDrop = onPerformDrop
    }

    final class TabHoverDestinationView: NSView {
        var groupName: String = ""
        var currentSymbolName: String = "folder.fill"
        var isActiveGroup: Bool = false
        var canMoveLeft: Bool = false
        var canMoveRight: Bool = false
        var onSelect: (() -> Void)?
        var onRenamePrompt: (() -> Void)?
        var onSelectSymbol: ((String) -> Void)?
        var onMoveLeft: (() -> Void)?
        var onMoveRight: (() -> Void)?
        var onDeleteGroup: (() -> Void)?
        var onDragHoverChanged: ((Bool) -> Void)?
        var onEvaluateDrop: (([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
        var onPerformDrop: (([URL], NSEvent.ModifierFlags) -> Bool)?
        private var switchTask: Task<Void, Never>?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            registerForDraggedTypes([.fileURL])
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

        override func isAccessibilityElement() -> Bool { true }

        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }

        override func accessibilityLabel() -> String? {
            "\(L10n.tr("文件夹分组", "Folder Group")): \(groupName)"
        }

        override func accessibilityValue() -> Any? {
            isActiveGroup ? 1 : 0
        }

        override func accessibilityHelp() -> String? {
            L10n.tr("点击切换至此分组，按 ⌃Tab 可循环切换分组，或将文件直接拖放到此标签", "Click to activate group, press ⌃Tab to cycle groups, or drop files onto this tab")
        }

        override func accessibilityPerformPress() -> Bool {
            onSelect?()
            return true
        }

        override func accessibilityPerformShowMenu() -> Bool {
            guard let tabMenu = buildTabMenu() else { return false }
            tabMenu.popUp(positioning: nil, at: CGPoint(x: bounds.midX, y: bounds.midY), in: self)
            return true
        }

        override func mouseDown(with _: NSEvent) {
            onSelect?()
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onDragHoverChanged?(true)
            switchTask?.cancel()
            switchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled else { return }
                self.onSelect?()
            }
            return evaluateTabDrop(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onDragHoverChanged?(true)
            return evaluateTabDrop(sender)
        }

        override func draggingExited(_: (any NSDraggingInfo)?) {
            switchTask?.cancel()
            switchTask = nil
            onDragHoverChanged?(false)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            switchTask?.cancel()
            switchTask = nil
            onDragHoverChanged?(false)
            let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            onSelect?()
            return onPerformDrop?(urls, modifiers) ?? false
        }

        private func evaluateTabDrop(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
            guard !urls.isEmpty else { return [] }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            if let evaluated = onEvaluateDrop?(urls, modifiers, sender.draggingSourceOperationMask),
               evaluated != []
            {
                return evaluated
            }
            // 若目标分组尚未绑定目录，仍返回 .generic 以允许悬停 400ms 自动切入该分组查看状态
            return .generic
        }

        private static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
            let classes: [AnyClass] = [NSURL.self]
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            return (pasteboard.readObjects(forClasses: classes, options: options) as? [URL]) ?? []
        }

        private func buildTabMenu() -> NSMenu? {
            let menu = NSMenu(title: L10n.tr("分组操作", "Group Actions"))
            let renameItem = NSMenuItem(
                title: L10n.tr("重命名此分组…", "Rename Group…"),
                action: #selector(handleRename),
                keyEquivalent: ""
            )
            renameItem.target = self
            menu.addItem(renameItem)

            if onSelectSymbol != nil {
                let iconSubmenu = NSMenu(title: L10n.tr("更换分组图标", "Change Group Icon"))
                for symbol in FolderGroup.curatedSymbolPalette {
                    let item = NSMenuItem(
                        title: symbol,
                        action: #selector(handleSelectSymbol(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = symbol
                    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)
                    item.state = (symbol == currentSymbolName) ? .on : .off
                    iconSubmenu.addItem(item)
                }
                let iconRoot = NSMenuItem(
                    title: L10n.tr("更换分组图标", "Change Group Icon"),
                    action: nil,
                    keyEquivalent: ""
                )
                iconRoot.submenu = iconSubmenu
                menu.addItem(iconRoot)
            }

            if canMoveLeft || canMoveRight {
                menu.addItem(.separator())
                if canMoveLeft {
                    let leftItem = NSMenuItem(
                        title: L10n.tr("向左移动分组", "Move Group Left"),
                        action: #selector(handleMoveLeft),
                        keyEquivalent: ""
                    )
                    leftItem.target = self
                    menu.addItem(leftItem)
                }
                if canMoveRight {
                    let rightItem = NSMenuItem(
                        title: L10n.tr("向右移动分组", "Move Group Right"),
                        action: #selector(handleMoveRight),
                        keyEquivalent: ""
                    )
                    rightItem.target = self
                    menu.addItem(rightItem)
                }
            }

            if onDeleteGroup != nil {
                menu.addItem(.separator())
                let deleteItem = NSMenuItem(
                    title: L10n.tr("删除此分组", "Delete Group"),
                    action: #selector(handleDelete),
                    keyEquivalent: ""
                )
                deleteItem.target = self
                menu.addItem(deleteItem)
            }
            return menu
        }

        override func menu(for _: NSEvent) -> NSMenu? {
            buildTabMenu()
        }

        @objc private func handleRename() { onRenamePrompt?() }
        @objc private func handleSelectSymbol(_ sender: NSMenuItem) {
            if let sym = sender.representedObject as? String {
                onSelectSymbol?(sym)
            }
        }
        @objc private func handleMoveLeft() { onMoveLeft?() }
        @objc private func handleMoveRight() { onMoveRight?() }
        @objc private func handleDelete() { onDeleteGroup?() }
    }
}

// MARK: - Phase 4 F-25: Dedicated AppKit File/Folder Drop Zone (Drag-to-Pin & Empty-Group Folder Bind)

struct FileURLDropZoneOverlay: NSViewRepresentable {
    let requiresDirectoriesOnly: Bool
    let onHoverChanged: (Bool) -> Void
    let onDropURLs: ([URL]) -> Bool
    var onConcludePanelDragHover: (() -> Void)? = nil

    func makeNSView(context _: Context) -> DropZoneNSView {
        DropZoneNSView()
    }

    func updateNSView(_ nsView: DropZoneNSView, context _: Context) {
        nsView.requiresDirectoriesOnly = requiresDirectoriesOnly
        nsView.onHoverChanged = onHoverChanged
        nsView.onDropURLs = onDropURLs
        nsView.onConcludePanelDragHover = onConcludePanelDragHover
    }

    final class DropZoneNSView: NSView {
        var requiresDirectoriesOnly: Bool = false
        var onHoverChanged: ((Bool) -> Void)?
        var onDropURLs: (([URL]) -> Bool)?
        var onConcludePanelDragHover: (() -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            registerForDraggedTypes([.fileURL])
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            evaluateDrop(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            evaluateDrop(sender)
        }

        override func draggingExited(_: (any NSDraggingInfo)?) {
            onHoverChanged?(false)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            onHoverChanged?(false)
            onConcludePanelDragHover?()
            let negotiated = DragDropCoordinator.negotiateBookmarkOrPinDropOperation(
                sourceMask: sender.draggingSourceOperationMask
            )
            guard negotiated != [] else { return false }
            let valid = extractEligibleURLs(from: sender.draggingPasteboard)
            guard !valid.isEmpty else { return false }
            return onDropURLs?(valid) ?? false
        }

        override func draggingEnded(_: any NSDraggingInfo) {
            onHoverChanged?(false)
        }

        private func evaluateDrop(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let negotiated = DragDropCoordinator.negotiateBookmarkOrPinDropOperation(
                sourceMask: sender.draggingSourceOperationMask
            )
            guard negotiated != [] else {
                onHoverChanged?(false)
                return []
            }
            let valid = extractEligibleURLs(from: sender.draggingPasteboard)
            let ok = !valid.isEmpty
            onHoverChanged?(ok)
            return ok ? negotiated : []
        }

        private func extractEligibleURLs(from pasteboard: NSPasteboard) -> [URL] {
            let classes: [AnyClass] = [NSURL.self]
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            let urls = (pasteboard.readObjects(forClasses: classes, options: options) as? [URL]) ?? []
            guard requiresDirectoriesOnly else { return urls }
            return urls.filter { url in
                let standardized = url.standardizedFileURL
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir),
                      isDir.boolValue
                else {
                    return false
                }
                let isPkg = FileIndexEngine.isKnownPackageExtension(standardized.pathExtension)
                    || ((try? standardized.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true)
                return !isPkg
            }
        }
    }
}

// MARK: - Phase 5 F-30: Zero-Polling Live AppKit Clipboard Scratchpad Menu Button

struct ClipboardScratchpadMenuButton: NSViewRepresentable {
    let isDisabled: Bool
    let model: PanelPresentationModel

    func makeNSView(context _: Context) -> ScratchpadPopUpButton {
        ScratchpadPopUpButton()
    }

    func updateNSView(_ nsView: ScratchpadPopUpButton, context _: Context) {
        nsView.model = model
        nsView.isEnabled = !isDisabled
        nsView.toolTip = L10n.tr(
            "剪贴板贴纸槽：将截图/内存图片或文本直接落盘为文件 (⌘V)",
            "Clipboard Scratchpad: Save clipboard screenshot/image or text directly as a file (⌘V)"
        )
        nsView.setAccessibilityLabel(L10n.tr("剪贴板临时贴纸槽菜单", "Clipboard Scratchpad Menu"))
    }

    final class ScratchpadPopUpButton: NSButton {
        weak var model: PanelPresentationModel?

        private final class ActionBox: NSObject {
            let run: @MainActor () -> Void
            init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            isBordered = false
            bezelStyle = .inline
            image = NSImage(
                systemSymbolName: "clipboard",
                accessibilityDescription: L10n.tr("剪贴板贴纸槽", "Clipboard Scratchpad")
            )
            imagePosition = .imageOnly
            contentTintColor = .secondaryLabelColor
            target = self
            action = #selector(presentDynamicMenu)
            setAccessibilityIdentifier("panel.clipboardScratchpadButton")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

        @objc
        private func invokeBoxedItem(_ sender: NSMenuItem) {
            (sender.representedObject as? ActionBox)?.run()
        }

        private func makeMenuItem(
            title: String,
            state: NSControl.StateValue = .off,
            enabled: Bool = true,
            action: (@MainActor () -> Void)? = nil
        ) -> NSMenuItem {
            let item = NSMenuItem(
                title: title,
                action: (enabled && action != nil) ? #selector(invokeBoxedItem(_:)) : nil,
                keyEquivalent: ""
            )
            item.target = self
            item.state = state
            item.isEnabled = enabled && (action != nil)
            if let action {
                item.representedObject = ActionBox(action)
            }
            return item
        }

        @objc
        func presentDynamicMenu() {
            guard let model else { return }
            let menu = buildScratchpadMenu(for: model)
            menu.popUp(positioning: nil, at: CGPoint(x: 0, y: bounds.height + 2), in: self)
        }

        func buildScratchpadMenu(for model: PanelPresentationModel) -> NSMenu {
            let menu = NSMenu(title: L10n.tr("剪贴板贴纸槽", "Clipboard Scratchpad"))
            let inspection = model.onInspectClipboardScratchpad?() ?? .empty

            switch inspection {
            case .copiedFiles(let urls):
                menu.addItem(
                    makeMenuItem(
                        title: L10n.tr(
                            "粘贴剪贴板中的 \(urls.count) 个文件 (⌘V)",
                            "Paste \(urls.count) Copied File(s) (⌘V)"
                        )
                    ) {
                        model.onPasteFilesFromClipboard?(false)
                    }
                )
                menu.addItem(
                    makeMenuItem(
                        title: L10n.tr(
                            "移动剪贴板中的 \(urls.count) 个文件至此 (⌥⌘V)",
                            "Move \(urls.count) Copied File(s) Here (⌥⌘V)"
                        )
                    ) {
                        model.onPasteFilesFromClipboard?(true)
                    }
                )

            case .inMemoryImage(let width, let height):
                let header = NSMenuItem(
                    title: L10n.tr(
                        "检测到剪贴板截图/位图 (\(width)×\(height))",
                        "Clipboard Image Detected (\(width)×\(height))"
                    ),
                    action: nil,
                    keyEquivalent: ""
                )
                header.isEnabled = false
                menu.addItem(header)

                for fmt in ScratchpadImageFormat.allCases {
                    let isDefault = (model.scratchpadDefaultImageFormat == fmt)
                    let suffix = isDefault ? " (⌘V)" : ""
                    menu.addItem(
                        makeMenuItem(
                            title: L10n.tr(
                                "落盘保存为 .\(fmt.fileExtension) — \(fmt.displayName)\(suffix)",
                                "Save Here as .\(fmt.fileExtension) — \(fmt.displayName)\(suffix)"
                            )
                        ) {
                            model.onMaterializeClipboardImage?(fmt)
                        }
                    )
                }

                if let companionChars = model.onInspectClipboardCompanionTextCount?(), companionChars > 0 {
                    menu.addItem(.separator())
                    let companionHeader = NSMenuItem(
                        title: L10n.tr(
                            "同时检测到伴随文本 (\(companionChars) 字符)",
                            "Companion Text Also Detected (\(companionChars) chars)"
                        ),
                        action: nil,
                        keyEquivalent: ""
                    )
                    companionHeader.isEnabled = false
                    menu.addItem(companionHeader)

                    for txtFmt in ScratchpadTextFormat.allCases {
                        menu.addItem(
                            makeMenuItem(
                                title: L10n.tr(
                                    "落盘保存为 \(txtFmt.displayName)",
                                    "Save Here as \(txtFmt.displayName)"
                                )
                            ) {
                                model.onMaterializeClipboardText?(txtFmt)
                            }
                        )
                    }
                }

            case .inMemoryText(let charCount):
                let header = NSMenuItem(
                    title: L10n.tr(
                        "检测到剪贴板文本 (\(charCount) 字符)",
                        "Clipboard Text Detected (\(charCount) chars)"
                    ),
                    action: nil,
                    keyEquivalent: ""
                )
                header.isEnabled = false
                menu.addItem(header)

                for txtFmt in ScratchpadTextFormat.allCases {
                    menu.addItem(
                        makeMenuItem(
                            title: L10n.tr(
                                "落盘保存为 \(txtFmt.displayName)",
                                "Save Here as \(txtFmt.displayName)"
                            )
                        ) {
                            model.onMaterializeClipboardText?(txtFmt)
                        }
                    )
                }

            case .empty:
                let emptyItem = NSMenuItem(
                    title: L10n.tr(
                        "剪贴板暂无可落盘的文件、截图或文本",
                        "Clipboard has no files, screenshot, or text"
                    ),
                    action: nil,
                    keyEquivalent: ""
                )
                emptyItem.isEnabled = false
                menu.addItem(emptyItem)
            }

            menu.addItem(.separator())
            let formatSubmenu = NSMenu(title: L10n.tr("⌘V 截图默认落盘格式", "Default ⌘V Screenshot Format"))
            for fmt in ScratchpadImageFormat.allCases {
                formatSubmenu.addItem(
                    makeMenuItem(
                        title: fmt.displayName,
                        state: model.scratchpadDefaultImageFormat == fmt ? .on : .off
                    ) {
                        model.onSetScratchpadDefaultImageFormat?(fmt)
                    }
                )
            }
            let formatRoot = NSMenuItem(
                title: L10n.tr("⌘V 截图默认落盘格式", "Default ⌘V Screenshot Format"),
                action: nil,
                keyEquivalent: ""
            )
            formatRoot.submenu = formatSubmenu
            menu.addItem(formatRoot)
            return menu
        }
    }
}

// MARK: - SwiftUI Floating Panel Content (Phase 1 MVP Complete Loop)

struct SlicePanelRootView: View {
    @Bindable var model: PanelPresentationModel
    let dragCoordinator: DragDropCoordinator
    let previewEngine: PreviewEngine
    let onRowHoverChanged: (FileNode, Bool) -> Void

    @State private var isAddingGroupInlineShown = false
    @State private var newGroupNameDraft = ""
    @State private var renamingGroupID: UUID?
    @State private var renameGroupDraft = ""
    @State private var hoveredDragGroupID: UUID?
    @State private var isPinDropZoneHovered = false
    @State private var isEmptyFolderBindDropHovered = false

    var body: some View {
        let _ = model.languageRevision
        VStack(spacing: 0) {
            headerSection

            if model.shouldShowInputMonitoringBanner {
                permissionDegradationBanner
            }

            if let toolTitle = model.activeCreatorToolTitle {
                creatorToolProgressBanner(title: toolTitle, progress: model.creatorToolProgress)
            }

            if let conflict = model.pendingDropConflict {
                inlineConflictResolutionCard(conflict)
            }

            if let inspectorPayload = model.creatorToolInspectorResult {
                creatorToolInspectorCard(inspectorPayload)
            }

            if let bannerMessage = model.statusBannerMessage {
                infoNoticeBanner(bannerMessage)
            }

            groupTabsStrip

            if isAddingGroupInlineShown || renamingGroupID != nil {
                inlineGroupEditorBar
            }

            searchAndToolbarSection

            if let group = model.activeGroup,
               (!group.pinnedItems.isEmpty
                   || (model.activeSource != nil
                       && (model.isInboundDragHovering
                           || model.isAnyFileDragOverPanel
                           || model.isOutboundDragActive
                           || isPinDropZoneHovered)))
            {
                pinnedItemsStrip(group: group)
            }

            if !model.breadcrumbSegments.isEmpty && !model.isRecentsModeActive {
                subfolderBreadcrumbBar
            }

            Divider()
                .opacity(0.45)

            mainContentArea

            if model.activeSource != nil {
                Divider()
                    .opacity(0.45)
                workspaceStatusFooter
            }

            if model.showDiagnosticsDrawer {
                Divider()
                    .opacity(0.45)
                diagnosticsFooter
            }
        }
        .overlay {
            if model.isInboundDragHovering
                && model.hoveredDropFolderNodeID == nil
                && !isPinDropZoneHovered
                && !isEmptyFolderBindDropHovered
                && hoveredDragGroupID == nil
            {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.07))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - 1. Top Header

    private var headerSection: some View {
        HStack(spacing: 7) {
            Image(systemName: "folder.fill.badge.gearshape")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityHidden(true)

            Text(L10n.tr("边匣", "Folder Slice"))
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            focusStateBadge

            Spacer(minLength: 4)

            Text(model.triggerBadgeText)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .lineLimit(1)
                .accessibilityLabel("\(L10n.tr("当前触发来源", "Trigger Source")): \(model.triggerBadgeText)")

            Button {
                let nextMode: PanelViewMode = (model.viewMode == .list) ? .grid : .list
                model.onSetViewMode?(nextMode)
            } label: {
                Image(systemName: model.viewMode == .grid ? "square.grid.2x2.fill" : "list.bullet")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("切换列表 / 网格视图", "Toggle List / Grid View"))
            .accessibilityLabel(L10n.tr("切换列表与网格视图", "Toggle List and Grid View"))
            .accessibilityValue(model.viewMode.displayName)
            .accessibilityIdentifier("panel.toggleViewModeButton")

            Button {
                model.onTogglePinToDesktop?()
            } label: {
                Image(systemName: model.isPinnedToDesktop ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.isPinnedToDesktop ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(
                model.isPinnedToDesktop
                    ? L10n.tr("取消桌面固定 (\(model.pinWindowLevelMode.displayName))", "Unpin Panel (\(model.pinWindowLevelMode.displayName))")
                    : L10n.tr("固定面板 (不自动收起)", "Pin Panel to Desktop (Disable Auto-Hide)")
            )
            .accessibilityLabel(
                model.isPinnedToDesktop
                    ? L10n.tr("取消桌面常驻固定", "Unpin Panel from Desktop")
                    : L10n.tr("固定面板到桌面", "Pin Panel to Desktop")
            )
            .accessibilityAddTraits(model.isPinnedToDesktop ? [.isSelected] : [])
            .accessibilityIdentifier("panel.pinButton")

            Menu {
                Section(L10n.tr("固定模式 (Pin to Desktop)", "Pin to Desktop Mode")) {
                    Button {
                        model.onTogglePinToDesktop?()
                    } label: {
                        Text(
                            model.isPinnedToDesktop
                                ? L10n.tr("✓ 已锁定常驻 (点击取消固定)", "✓ Pinned (Click to Unpin)")
                                : L10n.tr("启用常驻固定 (不自动收起)", "Enable Pin to Desktop")
                        )
                    }
                    ForEach(PinWindowLevelMode.allCases, id: \.self) { levelMode in
                        Button {
                            model.onSetPinWindowLevelMode?(levelMode)
                        } label: {
                            let isSelected = model.isPinnedToDesktop && model.pinWindowLevelMode == levelMode
                            Text(isSelected ? "✓ \(levelMode.displayName)" : levelMode.displayName)
                        }
                    }
                }
                Divider()
                Section(L10n.tr("当前分组停靠布局 (Multi-slot / 抽屉)", "Current Group Dock Layout")) {
                    ForEach(ScreenEdge.allCases, id: \.self) { edge in
                        Button {
                            model.onSetActiveGroupDockMode?(.edgeDrawer(edge))
                        } label: {
                            let isMatch = (model.activeGroup?.preferredDockMode == .edgeDrawer(edge))
                            let prefix = isMatch ? "✓ " : ""
                            Text("\(prefix)\(L10n.tr("边缘滑出抽屉", "Edge Drawer")): \(edge.displayName)")
                        }
                    }
                    Divider()
                    ForEach(ScreenEdge.allCases, id: \.self) { edge in
                        Button {
                            model.onSetActiveGroupDockMode?(.multiSlot(edge))
                        } label: {
                            let isMatch = (model.activeGroup?.preferredDockMode == .multiSlot(edge))
                            let prefix = isMatch ? "✓ " : ""
                            Text("\(prefix)\(L10n.tr("Multi-slot 停靠槽位", "Multi-slot Dock")): \(edge.displayName)")
                        }
                    }
                    Divider()
                    Button {
                        model.onSetActiveGroupDockMode?(.freeFloating)
                    } label: {
                        let isMatch = (model.activeGroup?.preferredDockMode == .freeFloating)
                        Text(
                            isMatch
                                ? L10n.tr("✓ 自由悬浮窗 (Free Floating)", "✓ Free Floating Window")
                                : L10n.tr("自由悬浮窗 (Free Floating)", "Free Floating Window")
                        )
                    }
                }
            } label: {
                Image(systemName: "rectangle.dock")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 18)
            .help(L10n.tr("Multi-slot 停靠槽位与桌面固定层级", "Multi-slot Docking & Pin Window Level"))
            .accessibilityLabel(L10n.tr("停靠位置与桌面层级菜单", "Docking & Window Level Menu"))

            Button {
                model.onOpenSettings?()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("打开偏好设置 (⌘,)", "Open Preferences (⌘,)"))
            .accessibilityLabel(L10n.tr("打开偏好设置", "Open Preferences"))
            .accessibilityIdentifier("panel.settingsButton")

            Button {
                model.onClosePanel?()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("隐藏面板 (Esc)", "Hide Panel (Esc)"))
            .accessibilityLabel(L10n.tr("隐藏悬浮面板", "Hide Floating Panel"))
            .accessibilityIdentifier("panel.closeButton")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var focusStateBadge: some View {
        let isKey = model.focusMode.isExplicitKeyFocused
        let badgeText = isKey
            ? L10n.tr("键入态 (Esc归还)", "Key Focus (Esc)")
            : L10n.tr("零焦点抢占", "Passive Focus")
        return HStack(spacing: 4) {
            Circle()
                .fill(isKey ? Color.blue : Color.green)
                .frame(width: 6, height: 6)
            Text(badgeText)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background((isKey ? Color.blue : Color.green).opacity(0.14), in: Capsule())
        .onTapGesture {
            if isKey {
                model.onReturnFocusToPreviousApp?()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(L10n.tr("焦点状态", "Focus Mode")): \(badgeText)")
        .accessibilityHint(
            isKey
                ? L10n.tr("点击或按 Esc 将键盘焦点立即归还前序工作应用", "Click or press Esc to return keyboard focus to the frontmost app")
                : L10n.tr("当前未抢占前台应用光标与菜单栏", "Preserving frontmost application cursor and menu bar")
        )
    }

    // MARK: - 2. Non-Blocking Status, Creator Tools & Conflict Banners

    private func creatorToolProgressBanner(title: String, progress: Double) -> some View {
        let pct = Int((max(0.0, min(1.0, progress)) * 100.0).rounded())
        return HStack(spacing: 8) {
            ProgressView(value: max(0.03, min(1.0, progress)), total: 1.0)
                .progressViewStyle(.linear)
                .frame(width: 72)
            Text("\(title) (\(pct)%)")
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(L10n.tr("取消", "Cancel")) {
                model.onCancelActiveCreatorTool?()
            }
            .controlSize(.mini)
            .accessibilityLabel(L10n.tr("取消正在运行的创作者工具任务", "Cancel running Creator Tool task"))
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color.accentColor.opacity(0.13))
        .accessibilityElement(children: .contain)
    }

    private func creatorToolInspectorCard(_ payload: CreatorToolInspectorPayload) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                Text(payload.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text("· \(payload.subtitle)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(L10n.tr("复制全文", "Copy All")) {
                    model.onCopyCreatorToolText?(payload.contentText)
                }
                .controlSize(.mini)
                .buttonStyle(.borderedProminent)

                Button {
                    model.creatorToolInspectorResult = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("关闭创作者工具结果卡片", "Dismiss Creator Tool Result Card"))
            }

            ScrollView {
                Text(payload.contentText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(maxHeight: 110)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.09))
    }

    private var permissionDegradationBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)

            if model.requiresProcessRelaunchForEventTap {
                Text(L10n.tr("输入监听已授权，重启后激活边缘唤醒", "Input Monitoring granted — relaunch to activate edge wake"))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(L10n.tr("立即重启生效", "Relaunch Now")) {
                    model.onRelaunchApplication?()
                }
                .controlSize(.mini)
                .buttonStyle(.borderedProminent)
            } else {
                Text(
                    L10n.tr(
                        "边缘悬停未授权 · 当前可用 \(model.formattedMainHotKeyText) 呼出",
                        "Edge wake off · Use \(model.formattedMainHotKeyText) hotkey"
                    )
                )
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(L10n.tr("开启权限", "Grant")) {
                    model.onRequestInputMonitoring?()
                }
                .controlSize(.mini)
                Button {
                    model.onDismissPermissionBanner?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("关闭权限提示横幅", "Dismiss Permission Banner"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Color.orange.opacity(0.14))
    }

    private func inlineConflictResolutionCard(_ conflict: PendingDropConflictContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text(conflict.summaryText)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(conflict.plan.resolvedAction == .move ? L10n.tr("移动冲突", "Move Conflict") : L10n.tr("复制冲突", "Copy Conflict"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Button(L10n.tr("保留两者", "Keep Both")) {
                    model.onResolvePendingDropConflict?(.keepBoth)
                }
                .controlSize(.mini)
                .buttonStyle(.borderedProminent)

                Button(L10n.tr("移入废纸篓替换", "Trash & Replace")) {
                    model.onResolvePendingDropConflict?(.trashAndReplace)
                }
                .controlSize(.mini)

                Button(L10n.tr("跳过", "Skip")) {
                    model.onResolvePendingDropConflict?(.skip)
                }
                .controlSize(.mini)

                Spacer()

                Button(L10n.tr("取消", "Cancel")) {
                    model.onResolvePendingDropConflict?(nil)
                }
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.16))
    }

    private func infoNoticeBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.blue)
            Text(message)
                .font(.system(size: 11))
                .lineLimit(1)
            Spacer()
            Button {
                model.statusBannerMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("关闭状态提示", "Dismiss Status Notice"))
        }
        .padding(.horizontal, 10)
        .frame(height: 25)
        .background(Color.blue.opacity(0.12))
    }

    // MARK: - 3. Folder Group Tabs Strip

    private var groupTabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(model.groups.enumerated()), id: \.element.id) { gIndex, group in
                    let isActive = (model.activeGroup?.id == group.id)
                    let isDragHovered = (hoveredDragGroupID == group.id)
                    HStack(spacing: 4) {
                        Image(systemName: group.symbolName)
                            .font(.system(size: 10))
                        Text(group.name)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .accessibilityHidden(true)
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                isDragHovered
                                    ? Color.accentColor.opacity(0.28)
                                    : (isActive ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08))
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isDragHovered
                                    ? Color.accentColor
                                    : (isActive ? Color.accentColor.opacity(0.45) : Color.clear),
                                lineWidth: isDragHovered ? 1.5 : 1
                            )
                    )
                    .overlay {
                        GroupTabDragHoverOverlay(
                            groupName: group.name,
                            currentSymbolName: group.symbolName,
                            isActiveGroup: isActive,
                            canMoveLeft: gIndex > 0,
                            canMoveRight: gIndex < model.groups.count - 1,
                            onSelect: {
                                model.onSelectGroup?(group.id)
                            },
                            onRenamePrompt: {
                                isAddingGroupInlineShown = false
                                renameGroupDraft = group.name
                                renamingGroupID = group.id
                                model.onPromoteToKeyFocusRequested?()
                            },
                            onSelectSymbol: { newSymbol in
                                model.onSetGroupSymbol?(group.id, newSymbol)
                            },
                            onMoveLeft: gIndex > 0 ? {
                                model.onMoveGroupOrder?(group.id, -1)
                            } : nil,
                            onMoveRight: gIndex < model.groups.count - 1 ? {
                                model.onMoveGroupOrder?(group.id, 1)
                            } : nil,
                            onDeleteGroup: model.groups.count > 1 ? {
                                model.onDeleteGroup?(group.id)
                            } : nil,
                            onDragHoverChanged: { hovering in
                                if hovering {
                                    hoveredDragGroupID = group.id
                                    model.isInboundDragHovering = true
                                } else {
                                    if hoveredDragGroupID == group.id {
                                        hoveredDragGroupID = nil
                                    }
                                    model.isInboundDragHovering = false
                                }
                            },
                            onEvaluateDrop: { urls, modifiers, mask in
                                model.onEvaluateInboundDropIntoGroup?(group.id, urls, modifiers, mask) ?? []
                            },
                            onPerformDrop: { urls, modifiers in
                                model.onInboundFilesDroppedIntoGroup?(group.id, urls, modifiers) ?? false
                            }
                        )
                    }
                }

                Button {
                    renamingGroupID = nil
                    newGroupNameDraft = L10n.tr("新建分组 \(model.groups.count + 1)", "Group \(model.groups.count + 1)")
                    isAddingGroupInlineShown = true
                    model.onPromoteToKeyFocusRequested?()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("新建分组 Tab", "Create New Group Tab"))
                .accessibilityLabel(L10n.tr("新建文件夹分组", "Create New Folder Group"))

                Button {
                    model.onToggleManualGroupLock?()
                } label: {
                    Image(systemName: model.isManualGroupLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(model.isManualGroupLocked ? .orange : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            (model.isManualGroupLocked ? Color.orange : Color.secondary).opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                }
                .buttonStyle(.plain)
                .help(
                    model.isManualGroupLocked
                        ? L10n.tr("已手动锁定当前分组（暂停随前景应用自动切组）", "Group Locked (Auto-switching paused)")
                        : L10n.tr("锁定当前分组（防止随前景应用自动切换）", "Lock Current Group (Pause foreground app auto-switch)")
                )
                .accessibilityLabel(
                    model.isManualGroupLocked
                        ? L10n.tr("解锁前景应用自动切组", "Unlock Foreground App Auto-Switch")
                        : L10n.tr("锁定当前文件夹分组", "Lock Current Folder Group")
                )
                .accessibilityAddTraits(model.isManualGroupLocked ? [.isSelected] : [])
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
    }

    private var inlineGroupEditorBar: some View {
        let isCreating = isAddingGroupInlineShown
        return HStack(spacing: 6) {
            Image(systemName: isCreating ? "folder.badge.plus" : "pencil")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)

            Text(isCreating ? L10n.tr("新建分组：", "New Group:") : L10n.tr("重命名分组：", "Rename Group:"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            InlineRenameTextField(
                text: isCreating ? $newGroupNameDraft : $renameGroupDraft,
                isPlainDirectory: true,
                selectEntireText: true,
                onCommit: { committedText in
                    let trimmed = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isCreating {
                        isAddingGroupInlineShown = false
                        if !trimmed.isEmpty {
                            model.onCreateGroup?(trimmed)
                        }
                    } else if let targetID = renamingGroupID {
                        renamingGroupID = nil
                        if !trimmed.isEmpty {
                            model.onRenameGroup?(targetID, trimmed)
                        }
                    }
                    model.onReturnFocusToPreviousApp?()
                },
                onCancel: {
                    isAddingGroupInlineShown = false
                    renamingGroupID = nil
                    model.onReturnFocusToPreviousApp?()
                }
            )
            .frame(height: 21)

            Button(isCreating ? L10n.tr("创建", "Create") : L10n.tr("保存", "Save")) {
                if isCreating {
                    let draft = newGroupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    isAddingGroupInlineShown = false
                    if !draft.isEmpty {
                        model.onCreateGroup?(draft)
                    }
                } else if let targetID = renamingGroupID {
                    let draft = renameGroupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    renamingGroupID = nil
                    if !draft.isEmpty {
                        model.onRenameGroup?(targetID, draft)
                    }
                }
                model.onReturnFocusToPreviousApp?()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)

            Button(L10n.tr("取消", "Cancel")) {
                isAddingGroupInlineShown = false
                renamingGroupID = nil
                model.onReturnFocusToPreviousApp?()
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.09))
    }

    // MARK: - 4. Search, Scope, Sort/Density & Folder Sources Toolbar

    private var searchAndToolbarSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                DualFocusSearchField(
                    text: $model.searchText,
                    placeholder: L10n.tr("搜索文件 (支持中文拼音/首字母，Esc 归还焦点)…", "Search files (Name / Pinyin, Esc returns focus)…"),
                    onPromoteToKeyFocus: {
                        model.onPromoteToKeyFocusRequested?()
                    },
                    onTextChange: { newValue in
                        model.onSearchTextChanged?(newValue)
                    },
                    onMoveToResultsList: {
                        model.onMoveFocusFromSearchToResultsList?()
                    },
                    onEscapeExitFocus: {
                        model.onReturnFocusToPreviousApp?()
                    }
                )
                .frame(height: 24)

                if !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   (model.activeGroup?.sources.count ?? 0) > 0
                {
                    Button {
                        let next: SearchScopeMode = (model.searchScope == .currentFolder)
                            ? .currentGroupAllSources
                            : .currentFolder
                        model.onSetSearchScope?(next)
                    } label: {
                        Text(model.searchScope == .currentFolder ? L10n.tr("本目录", "Folder") : L10n.tr("全分组", "Group"))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                model.searchScope == .currentGroupAllSources
                                    ? Color.accentColor.opacity(0.22)
                                    : Color.secondary.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("切换搜索范围：仅当前目录 / 当前分组全部已绑定目录", "Toggle Search Scope: Current Folder / All Folders in Group"))
                    .accessibilityLabel(L10n.tr("切换搜索范围", "Toggle Search Scope"))
                    .accessibilityValue(model.searchScope.displayName)
                }

                // Phase 4 F-27: 跨绑定目录一键「最近修改 (Recents)」智能聚合视图切换
                if (model.activeGroup?.sources.count ?? 0) > 0 {
                    Button {
                        model.onToggleRecentsMode?()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(L10n.tr("最近", "Recents"))
                                .font(.system(size: 10, weight: model.isRecentsModeActive ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(model.isRecentsModeActive ? .white : .primary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 3)
                        .background(
                            model.isRecentsModeActive ? Color.accentColor : Color.secondary.opacity(0.13),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("最近修改：聚合当前分组全部已绑定目录中最近修改的文件", "Recents: Aggregate recently modified files across all folders in this group"))
                    .accessibilityLabel(L10n.tr("最近修改文件聚合视图", "Recently Modified Files View"))
                    .accessibilityAddTraits(model.isRecentsModeActive ? [.isSelected] : [])
                    .accessibilityIdentifier("panel.recentsToggle")
                }

                Button {
                    model.isAdvancedFilterBarExpanded.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: (model.isAdvancedFilterBarExpanded || model.hasActiveAdvancedFilters)
                            ? "line.3.horizontal.decrease.circle.fill"
                            : "line.3.horizontal.decrease.circle")
                            .font(.system(size: 13))
                        if model.activeAdvancedFilterCount > 0 {
                            Text("\(model.activeAdvancedFilterCount)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        }
                    }
                    .foregroundStyle(model.hasActiveAdvancedFilters ? Color.accentColor : .primary)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("高级筛选：类型、修改时间、Finder 颜色标签、高频扩展名", "Advanced Filters: Kind, Date Modified, Finder Tags, Extensions"))
                .accessibilityLabel(L10n.tr("展开或折叠高级筛选栏", "Toggle Advanced Filter Bar"))
                .accessibilityValue(
                    model.activeAdvancedFilterCount > 0
                        ? L10n.tr("已启用 \(model.activeAdvancedFilterCount) 项筛选", "\(model.activeAdvancedFilterCount) active filters")
                        : L10n.tr("未筛选", "No active filters")
                )
                .accessibilityIdentifier("panel.advancedFilterToggle")

                Menu {
                    Section(L10n.tr("排序字段", "Sort By")) {
                        ForEach(SortField.allCases, id: \.self) { field in
                            Button {
                                let nextAsc = (model.sortField == field) ? !model.sortAscending : true
                                model.onUpdateSort?(field, nextAsc)
                            } label: {
                                HStack {
                                    Text(field.displayName)
                                    if model.sortField == field {
                                        Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        model.onToggleDirectoriesFirst?()
                    } label: {
                        Text(
                            model.directoriesFirst
                                ? L10n.tr("✓ 文件夹与包置顶", "✓ Keep Folders on Top")
                                : L10n.tr("文件夹与包置顶", "Keep Folders on Top")
                        )
                    }
                    Button {
                        model.onToggleShowHiddenFiles?()
                    } label: {
                        Text(
                            model.showHiddenFiles
                                ? L10n.tr("✓ 显示隐藏文件 (.)", "✓ Show Hidden Files (.)")
                                : L10n.tr("显示隐藏文件 (.)", "Show Hidden Files (.)")
                        )
                    }
                    Divider()
                    Section(L10n.tr("视图与密度", "View & Density")) {
                        ForEach(PanelViewMode.allCases, id: \.self) { mode in
                            Button {
                                model.onSetViewMode?(mode)
                            } label: {
                                let prefix = (model.viewMode == mode) ? "✓ " : ""
                                Text("\(prefix)\(mode.displayName)")
                            }
                        }
                        if model.viewMode == .grid {
                            Divider()
                            ForEach(ThumbnailSizeTier.allCases, id: \.self) { tier in
                                Button {
                                    model.onSetThumbnailSizeTier?(tier)
                                } label: {
                                    let prefix = (model.thumbnailSizeTier == tier) ? "✓ " : ""
                                    Text("\(prefix)\(L10n.tr("缩略图", "Thumbnails")): \(tier.displayName)")
                                }
                            }
                        } else {
                            Divider()
                            ForEach(FontDensityTier.allCases, id: \.self) { density in
                                Button {
                                    model.onSetFontDensityTier?(density)
                                } label: {
                                    let prefix = (model.fontDensityTier == density) ? "✓ " : ""
                                    Text("\(prefix)\(L10n.tr("行距", "Row Density")): \(density.displayName)")
                                }
                            }
                        }
                    }
                    if let activeSource = model.activeSource, !model.isRecentsModeActive {
                        Divider()
                        if activeSource.hasCustomLayoutOverride {
                            Button {
                                model.onResetSourceLayoutOverride?(activeSource.id)
                            } label: {
                                Text(
                                    L10n.tr(
                                        "↺ 重置「\(activeSource.displayName)」独立视图与排序",
                                        "↺ Reset Custom View & Sort for “\(activeSource.displayName)”"
                                    )
                                )
                            }
                        } else {
                            Text(
                                L10n.tr(
                                    "当前目录将自动独立记忆视图与排序",
                                    "View & Sort changes memorize per folder"
                                )
                            )
                        }
                    }
                } label: {
                    Image(systemName: model.activeSourceHasCustomLayoutOverride ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(model.activeSourceHasCustomLayoutOverride ? Color.accentColor : .primary)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 22)
                .help(L10n.tr("排序、过滤与按目录独立视图记忆", "Sort, Filter & Per-Folder View Memory"))
                .accessibilityLabel(L10n.tr("排序与视图密度菜单", "Sort & View Density Menu"))

                ClipboardScratchpadMenuButton(
                    isDisabled: model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive,
                    model: model
                )
                .frame(width: 18, height: 18)

                Button {
                    model.onCreateNewFolder?()
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("在当前目录新建文件夹 (⇧⌘N)", "New Folder in Current Directory (⇧⌘N)"))
                .accessibilityLabel(L10n.tr("新建文件夹", "New Folder"))
                .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)

                Button {
                    model.onAddFolderSource?()
                } label: {
                    Image(systemName: "plus.rectangle.on.folder")
                        .font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("导入并绑定新的常用目录 (Security-Scoped Bookmark)", "Add Folder Source (Security-Scoped Bookmark)"))
                .accessibilityLabel(L10n.tr("添加常用文件夹", "Add Folder Source"))
            }

            if model.isAdvancedFilterBarExpanded || model.hasActiveAdvancedFilters {
                advancedFilterChipsBar
            }

            if let group = model.activeGroup, !group.sources.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(group.sources) { source in
                            let isSelected = (model.activeSource?.id == source.id)
                            let isBroken = model.brokenSourceReasons[source.id] != nil
                            Button {
                                model.onSelectSource?(source.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isBroken ? "exclamationmark.triangle.fill" : "folder.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(isBroken ? .orange : (isSelected ? .white : .secondary))
                                    Text(source.displayName)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? .white : .primary)
                                        .lineLimit(1)
                                    if source.hasCustomLayoutOverride {
                                        Image(systemName: "slider.horizontal.2.square")
                                            .font(.system(size: 8.5))
                                            .foregroundStyle(isSelected ? .white.opacity(0.88) : Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    isSelected ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(L10n.tr("已绑定目录", "Bound Folder")): \(source.displayName)")
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                            .contextMenu {
                                if let url = model.resolvedSourceURLs[source.id] {
                                    Button(L10n.tr("在 Finder 中显示", "Show in Finder")) {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                }
                                if source.hasCustomLayoutOverride {
                                    Button(L10n.tr("重置此目录独立视图与排序", "Reset Custom View & Sort")) {
                                        model.onResetSourceLayoutOverride?(source.id)
                                    }
                                }
                                Button(L10n.tr("重新定位目录…", "Relocate Folder…")) {
                                    model.onRelinkFolderSource?(source.id)
                                }
                                Divider()
                                Button(L10n.tr("从当前分组移除", "Remove from Current Group"), role: .destructive) {
                                    model.onRemoveFolderSource?(source.id)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - 4b. Phase 2 Advanced Filter Chips Bar (F-18)

    private var advancedFilterChipsBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Row 1: Content categories + Clear button
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(FileCategory.filterableCases, id: \.self) { category in
                        let active = model.selectedCategories.contains(category)
                        Button {
                            model.onToggleFilterCategory?(category)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: category.symbolName)
                                    .font(.system(size: 9.5))
                                Text(category.displayName)
                                    .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                            }
                            .foregroundStyle(active ? .white : .primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                active ? Color.accentColor : Color.secondary.opacity(0.13),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(L10n.tr("筛选类型", "Filter by Kind")): \(category.displayName)")
                        .accessibilityAddTraits(active ? [.isSelected] : [])
                    }

                    if model.hasActiveAdvancedFilters {
                        Button {
                            model.onClearAllAdvancedFilters?()
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 9.5))
                                Text(L10n.tr("清除筛选", "Clear Filters"))
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.tr("清除全部高级筛选条件", "Clear All Advanced Filters"))
                    }
                }
            }

            // Row 2: Modified Date Ranges + 7 Finder Color Tag Dots
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(ModifiedDateRangeFilter.allCases, id: \.self) { dateRange in
                        let active = (model.selectedModifiedDateRange == dateRange)
                        Button {
                            let next: ModifiedDateRangeFilter? = active ? nil : dateRange
                            model.onSetModifiedDateRangeFilter?(next)
                        } label: {
                            Text(dateRange.displayName)
                                .font(.system(size: 10, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? .white : .secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(
                                    active ? Color.accentColor : Color.secondary.opacity(0.11),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(L10n.tr("修改时间筛选", "Filter by Date")): \(dateRange.displayName)")
                        .accessibilityAddTraits(active ? [.isSelected] : [])
                    }

                    Divider().frame(height: 12)

                    HStack(spacing: 5) {
                        ForEach(FinderTagColor.displayOrdered, id: \.rawValue) { tag in
                            let selected = model.selectedFinderTagColors.contains(tag.rawValue)
                            Button {
                                model.onToggleFilterFinderTag?(tag.rawValue)
                            } label: {
                                Circle()
                                    .fill(Self.colorForFinderTag(tag.rawValue))
                                    .frame(width: 11, height: 11)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(selected ? Color.primary : Color.clear, lineWidth: 1.8)
                                            .padding(-2)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("\(L10n.tr("筛选 Finder 标签", "Filter Finder Tag")): \(tag.displayName)")
                            .accessibilityLabel("\(L10n.tr("Finder 标签颜色", "Finder Color Tag")): \(tag.displayName)")
                            .accessibilityAddTraits(selected ? [.isSelected] : [])
                        }
                    }
                    .padding(.horizontal, 3)
                }
            }

            // Row 3: Dynamic High-Frequency Extension Capsules
            if !model.availableTopExtensions.isEmpty || !model.selectedFileExtensions.isEmpty {
                let mergedExts = Array(
                    NSOrderedSet(array: model.availableTopExtensions + model.selectedFileExtensions.sorted())
                ).compactMap { $0 as? String }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text(L10n.tr("后缀", "Ext"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        ForEach(mergedExts, id: \.self) { ext in
                            let active = model.selectedFileExtensions.contains(ext)
                            Button {
                                model.onToggleFilterExtension?(ext)
                            } label: {
                                Text(".\(ext)")
                                    .font(.system(size: 10, weight: active ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(active ? .white : .secondary)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(
                                        active ? Color.accentColor : Color.secondary.opacity(0.11),
                                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(L10n.tr("筛选文件扩展名", "Filter Extension")): .\(ext)")
                            .accessibilityAddTraits(active ? [.isSelected] : [])
                        }
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - 5. Pinned Items Strip (Phase 1 F-07)

    private func pinnedItemsStrip(group: FolderGroup) -> some View {
        let sortedPins = group.pinnedItems.sorted(by: { $0.sortOrder < $1.sortOrder })
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.accentColor)
                Text(L10n.tr("置顶快捷区", "Pinned Items"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(sortedPins.enumerated()), id: \.element.id) { idx, item in
                        pinnedItemChip(
                            item,
                            canMoveLeft: idx > 0,
                            canMoveRight: idx < sortedPins.count - 1
                        )
                    }

                    // Phase 4 F-25: 拖入置顶接收槽（支持从面板内部或外部 Finder 直接拖放任意文件/目录完成置顶）
                    HStack(spacing: 4) {
                        Image(systemName: isPinDropZoneHovered ? "pin.fill" : "plus.circle.dashed")
                            .font(.system(size: 10))
                        Text(L10n.tr("拖入置顶", "Drop to Pin"))
                            .font(.system(size: 10, weight: isPinDropZoneHovered ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isPinDropZoneHovered ? Color.accentColor : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isPinDropZoneHovered ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isPinDropZoneHovered ? Color.accentColor : Color.secondary.opacity(0.28),
                                style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                            )
                    )
                    .overlay {
                        FileURLDropZoneOverlay(
                            requiresDirectoriesOnly: false,
                            onHoverChanged: { hovering in
                                isPinDropZoneHovered = hovering
                            },
                            onDropURLs: { urls in
                                model.onDropURLsToPinStrip?(urls) ?? false
                            },
                            onConcludePanelDragHover: {
                                model.isInboundDragHovering = false
                                model.isAnyFileDragOverPanel = false
                            }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 5)
            }
        }
    }

    @ViewBuilder
    private func pinnedItemChip(
        _ item: PinnedItem,
        canMoveLeft: Bool = false,
        canMoveRight: Bool = false
    ) -> some View {
        let resolvedNode = model.resolvedPinnedNodes[item.id]
        let isMissing = (resolvedNode == nil) || (model.brokenPinnedReasons[item.id] != nil)
        let label = item.customLabel
            ?? resolvedNode?.name
            ?? URL(fileURLWithPath: item.bookmark.lastKnownPath).lastPathComponent

        HStack(spacing: 5) {
            if let node = resolvedNode, !isMissing {
                Image(nsImage: SystemFileIconCache.shared.icon(for: node))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: "questionmark.folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isMissing ? .secondary : .primary)
                .lineLimit(1)

            if isMissing {
                Text(L10n.tr("已缺失", "Missing"))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityHidden(!isMissing)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isMissing ? Color.orange.opacity(0.10) : Color.accentColor.opacity(0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isMissing ? Color.orange.opacity(0.45) : Color.accentColor.opacity(0.25),
                    style: StrokeStyle(lineWidth: 1, dash: isMissing ? [3, 2] : [])
                )
        )
        .overlay {
            if let node = resolvedNode, !isMissing {
                OutboundDragOverlay(
                    node: node,
                    isPinned: true,
                    isSelected: false,
                    coordinator: dragCoordinator,
                    nodesToDragProvider: { [node] },
                    onClick: { _ in
                        model.onOpenNode?(node)
                    },
                    onAccessibilityActivateFocus: {
                        model.onPromoteToNavigationFocusRequested?()
                    },
                    onDoubleClick: {
                        model.onOpenNode?(node)
                    },
                    onHoverChanged: { hovering in
                        onRowHoverChanged(node, hovering)
                    },
                    onOpenWithApp: { appURL in
                        model.onOpenNodeWithApplication?(node, appURL)
                    },
                    onQuickLook: {
                        model.onToggleQuickLook?(node)
                    },
                    onTogglePin: {
                        model.onUnpinItem?(item.id)
                    },
                    onRevealInFinder: {
                        model.onRevealInFinder?(node)
                    },
                    onCopyFilesToClipboard: { batch in
                        model.onCopyNodesToClipboard?(batch)
                    },
                    onDuplicateFiles: { batch in
                        model.onDuplicateNodes?(batch)
                    },
                    onToggleFinderTag: { color, batch in
                        model.onToggleFinderTagOnNodes?(color, batch)
                    },
                    onClearFinderTags: { batch in
                        model.onClearFinderTagsOnNodes?(batch)
                    },
                    onCopyPOSIXPath: {
                        model.onCopyPath?(node)
                    },
                    onCopyEscapedPath: {
                        model.onCopyEscapedPath?(node)
                    },
                    onCopyFileName: {
                        model.onCopyFileName?(node)
                    },
                    onInvokeCreatorTool: { action, batch in
                        model.onInvokeCreatorToolAction?(action, batch)
                    },
                    onBeginRename: nil,
                    onCreateNewFolder: nil,
                    onMoveToTrash: nil,
                    currentDirectoryProvider: { [weak model] in model?.activeBrowseDirectoryURL },
                    onFolderDropHoverChanged: nil,
                    onEvaluateDropIntoFolder: (node.isDirectory && !node.isPackage) ? { urls, modifiers, mask in
                        model.onEvaluateInboundDropIntoFolder?(urls, node.url, modifiers, mask) ?? []
                    } : nil,
                    onFilesDroppedIntoFolder: (node.isDirectory && !node.isPackage) ? { urls, modifiers in
                        model.onInboundFilesDroppedIntoFolder?(urls, node.url, modifiers) ?? false
                    } : nil
                )
            }
        }
        .onTapGesture {
            if isMissing {
                model.onRelinkPinnedItem?(item.id)
            }
        }
        .accessibilityElement(children: isMissing ? .combine : .contain)
        .accessibilityAddTraits(isMissing ? [.isButton] : [])
        .accessibilityLabel(isMissing ? "\(label), \(L10n.tr("置顶文件已缺失，点击重新定位", "Pinned item missing, press to relocate"))" : "")
        .accessibilityAction {
            if isMissing {
                model.onRelinkPinnedItem?(item.id)
            }
        }
        .contextMenu {
            if isMissing {
                Button(L10n.tr("重新定位原文件…", "Relocate Original Item…")) {
                    model.onRelinkPinnedItem?(item.id)
                }
            } else if let node = resolvedNode {
                Button(node.isDirectory && !node.isPackage ? L10n.tr("在面板中进入此目录", "Enter Folder in Panel") : L10n.tr("打开", "Open")) {
                    model.onOpenNode?(node)
                }
                Button(L10n.tr("在 Finder 中显示", "Show in Finder")) {
                    model.onRevealInFinder?(node)
                }
            }
            if canMoveLeft || canMoveRight {
                Divider()
                if canMoveLeft {
                    Button(L10n.tr("向左移动置顶项", "Move Pinned Item Left")) {
                        model.onMovePinnedItemOrder?(item.id, -1)
                    }
                }
                if canMoveRight {
                    Button(L10n.tr("向右移动置顶项", "Move Pinned Item Right")) {
                        model.onMovePinnedItemOrder?(item.id, 1)
                    }
                }
            }
            Divider()
            Button(L10n.tr("取消置顶", "Unpin"), role: .destructive) {
                model.onUnpinItem?(item.id)
            }
        }
    }

    // MARK: - 6. Subfolder Breadcrumb Navigation Bar

    private var subfolderBreadcrumbBar: some View {
        HStack(spacing: 6) {
            Button {
                model.onNavigateUpParentFolder?()
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text(L10n.tr("上级", "Up"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(L10n.tr("返回上一级目录 (⌘[ 或 ⌫)", "Go to Parent Folder (⌘[ or ⌫)"))
            .accessibilityLabel(L10n.tr("返回上一级目录", "Go to Parent Folder"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let segments = model.breadcrumbSegments
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, segment in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        let isCurrent = (idx == segments.count - 1)
                        Button {
                            model.onNavigateToBreadcrumbURL?(segment.url)
                        } label: {
                            Text(segment.title)
                                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(L10n.tr("路径节点", "Breadcrumb")): \(segment.title)")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: - 7. Main Directory Content (List & Grid Views)

    @ViewBuilder
    private var mainContentArea: some View {
        if let source = model.activeSource {
            if let brokenReason = model.brokenSourceReasons[source.id] {
                staleBookmarkRepairView(source: source, reason: brokenReason)
            } else if model.isLoadingDirectory && model.displayedNodes.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.tr("正在异步索引目录…", "Indexing directory asynchronously…"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.displayedNodes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: (model.searchText.isEmpty && !model.hasActiveAdvancedFilters) ? "tray" : "magnifyingglass")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(
                        (model.searchText.isEmpty && !model.hasActiveAdvancedFilters)
                            ? L10n.tr("此文件夹为空（可直接从外部拖入文件或新建文件夹）", "Folder is empty (drag files here or create a new folder)")
                            : L10n.tr("无匹配当前搜索或筛选条件的文件", "No files match current search or filter criteria")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                    if model.hasActiveAdvancedFilters {
                        Button(L10n.tr("一键清除高级筛选条件", "Clear Advanced Filters")) {
                            model.onClearAllAdvancedFilters?()
                        }
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .contextMenu {
                    directoryBackgroundContextMenuItems
                }
            } else if model.viewMode == .grid {
                gridContentView
                    .contextMenu {
                        directoryBackgroundContextMenuItems
                    }
            } else {
                listContentView
                    .contextMenu {
                        directoryBackgroundContextMenuItems
                    }
            }
        } else {
            emptyBookmarksOnboardingView
        }
    }

    @ViewBuilder
    private var directoryBackgroundContextMenuItems: some View {
        let _ = model.clipboardInspectionRevision
        Button(L10n.tr("新建文件夹 (⇧⌘N)", "New Folder (⇧⌘N)")) {
            model.onCreateNewFolder?()
        }
        .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)

        if model.onCanPasteFilesFromClipboard?() == true {
            Button(L10n.tr("粘贴所拷贝项目 (⌘V)", "Paste Copied Items (⌘V)")) {
                model.onPasteFilesFromClipboard?(false)
            }
            .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)

            Button(L10n.tr("移动所拷贝项目至此 (⌥⌘V)", "Move Copied Items Here (⌥⌘V)")) {
                model.onPasteFilesFromClipboard?(true)
            }
            .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)
        } else if let inspection = model.onInspectClipboardScratchpad?() {
            switch inspection {
            case .inMemoryImage(let w, let h):
                Button(L10n.tr("剪贴板截图落盘为 PNG (\(w)×\(h), ⌘V)", "Save Clipboard Image as PNG (\(w)×\(h), ⌘V)")) {
                    model.onMaterializeClipboardImage?(.png)
                }
                .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)
                Button(L10n.tr("剪贴板截图落盘为 WebP (离线轻量)", "Save Clipboard Image as WebP")) {
                    model.onMaterializeClipboardImage?(.webp)
                }
                .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)
                if let companionChars = model.onInspectClipboardCompanionTextCount?(), companionChars > 0 {
                    Button(L10n.tr("将剪贴板文本保存为 Markdown (.md)", "Save Clipboard Text as Markdown (.md)")) {
                        model.onMaterializeClipboardText?(.markdown)
                    }
                    .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)
                }
            case .inMemoryText:
                Button(L10n.tr("将剪贴板文本保存为 Markdown (.md)", "Save Clipboard Text as Markdown (.md)")) {
                    model.onMaterializeClipboardText?(.markdown)
                }
                .disabled(model.activeBrowseDirectoryURL == nil || model.isRecentsModeActive)
            case .copiedFiles, .empty:
                EmptyView()
            }
        }

        if let dirURL = model.activeBrowseDirectoryURL {
            Button(L10n.tr("在 Finder 中显示当前目录", "Show Current Folder in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([dirURL])
            }
        }

        Divider()

        Button(L10n.tr("重新扫描并刷新目录", "Rescan & Refresh Directory")) {
            model.onReloadDirectoryRequested?()
        }
    }

    private var listContentView: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(model.displayedNodes) { node in
                    fileListRow(node)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private var gridContentView: some View {
        let thumbDim = model.thumbnailSizeTier.pointDimension
        let cellMinWidth = max(84, thumbDim + 24)
        let columns = [GridItem(.adaptive(minimum: cellMinWidth, maximum: cellMinWidth + 36), spacing: 8)]

        return ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(model.displayedNodes) { node in
                    fileGridTile(node, thumbSize: thumbDim)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func fileListRow(_ node: FileNode) -> some View {
        let isSelected = model.selectedNodeIDs.contains(node.id)
        let isFolderDropTarget = (model.hoveredDropFolderNodeID == node.id)
        let isSpringLoading = (model.springLoadingFolderNodeID == node.id)
        let isRenaming = (model.renamingNodeID == node.id)
        let isPinned = model.isNodePinned(node)
        let density = model.fontDensityTier

        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                FileThumbnailView(node: node, size: 22, previewEngine: previewEngine)

                VStack(alignment: .leading, spacing: 1.5) {
                    if isRenaming {
                        InlineRenameTextField(
                            text: $model.renameDraftText,
                            isPlainDirectory: node.isDirectory && !node.isPackage,
                            onCommit: { newName in
                                model.onCommitInlineRename?(node, newName)
                            },
                            onCancel: {
                                model.onCancelInlineRename?()
                            }
                        )
                        .frame(height: 20)
                    } else {
                        HStack(spacing: 4) {
                            Text(node.name)
                                .font(.system(size: density.rowFontSize, weight: .medium))
                                .lineLimit(1)
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(Color.accentColor)
                            }
                            if !node.finderTagColors.isEmpty {
                                finderTagDots(node.finderTagColors)
                            }
                            if node.isPackage {
                                badgeTag(L10n.tr("包", "Pkg"), color: .purple)
                            } else if node.isBrokenLink {
                                badgeTag(L10n.tr("失效链接", "Broken"), color: .red)
                            } else if node.isICloudDataless {
                                badgeTag(L10n.tr("iCloud未下载", "iCloud"), color: .blue)
                            }
                            if isSpringLoading {
                                badgeTag(L10n.tr("弹簧展开…", "Spring…"), color: .green)
                            }
                        }
                    }

                    Text(formatSubtitle(for: node))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .accessibilityHidden(!isRenaming)
            .overlay {
                if !isRenaming {
                    nodeInteractiveOverlay(for: node, isPinned: isPinned, isSelected: isSelected)
                }
            }

            Button {
                model.selectSingle(node.id)
                model.onToggleQuickLook?(node)
            } label: {
                Image(systemName: "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("独立子面板快速预览 (Space)", "Quick Preview in Child Panel (Space)"))
            .accessibilityLabel("\(L10n.tr("快速预览", "Quick Preview")): \(node.name)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, density.rowVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    isFolderDropTarget
                        ? Color.accentColor.opacity(0.28)
                        : (isSelected ? Color.accentColor.opacity(0.20) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isFolderDropTarget ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
    }

    private func fileGridTile(_ node: FileNode, thumbSize: CGFloat) -> some View {
        let isSelected = model.selectedNodeIDs.contains(node.id)
        let isFolderDropTarget = (model.hoveredDropFolderNodeID == node.id)
        let isRenaming = (model.renamingNodeID == node.id)
        let isPinned = model.isNodePinned(node)

        return VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                FileThumbnailView(node: node, size: thumbSize, previewEngine: previewEngine)
                    .padding(.top, 4)

                HStack(spacing: 2) {
                    if isPinned {
                        Image(systemName: "pin.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor)
                    }
                    if node.isICloudDataless {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 11))
                            .foregroundStyle(.blue)
                    } else if node.isBrokenLink {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
            }

            if isRenaming {
                InlineRenameTextField(
                    text: $model.renameDraftText,
                    isPlainDirectory: node.isDirectory && !node.isPackage,
                    onCommit: { newName in
                        model.onCommitInlineRename?(node, newName)
                    },
                    onCancel: {
                        model.onCancelInlineRename?()
                    }
                )
                .frame(height: 20)
            } else {
                Text(node.name)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }

            HStack(spacing: 3) {
                if !node.finderTagColors.isEmpty {
                    finderTagDots(node.finderTagColors)
                }
                Text(shortSizeLabel(for: node))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityHidden(!isRenaming)
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    isFolderDropTarget
                        ? Color.accentColor.opacity(0.28)
                        : (isSelected ? Color.accentColor.opacity(0.20) : Color.secondary.opacity(0.05))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isFolderDropTarget ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .overlay {
            if !isRenaming {
                nodeInteractiveOverlay(for: node, isPinned: isPinned, isSelected: isSelected)
            }
        }
    }

    private func nodeInteractiveOverlay(for node: FileNode, isPinned: Bool, isSelected: Bool) -> some View {
        let isPlainFolder = node.isDirectory && !node.isPackage
        return OutboundDragOverlay(
            node: node,
            isPinned: isPinned,
            isSelected: isSelected,
            coordinator: dragCoordinator,
            nodesToDragProvider: {
                model.nodesForDrag(startingFrom: node)
            },
            onClick: { modifiers in
                model.handleRowClick(for: node.id, modifiers: modifiers)
            },
            onAccessibilityActivateFocus: {
                model.onPromoteToNavigationFocusRequested?()
            },
            onDoubleClick: {
                model.onOpenNode?(node)
            },
            onHoverChanged: { hovering in
                onRowHoverChanged(node, hovering)
            },
            onOpenWithApp: { appURL in
                model.onOpenNodeWithApplication?(node, appURL)
            },
            onQuickLook: {
                model.selectSingle(node.id)
                model.onToggleQuickLook?(node)
            },
            onTogglePin: {
                model.onTogglePinNode?(node)
            },
            onRevealInFinder: {
                model.onRevealInFinder?(node)
            },
            onCopyFilesToClipboard: { batch in
                model.onCopyNodesToClipboard?(batch)
            },
            onDuplicateFiles: { batch in
                model.onDuplicateNodes?(batch)
            },
            onToggleFinderTag: { color, batch in
                model.onToggleFinderTagOnNodes?(color, batch)
            },
            onClearFinderTags: { batch in
                model.onClearFinderTagsOnNodes?(batch)
            },
            onCopyPOSIXPath: {
                model.onCopyPath?(node)
            },
            onCopyEscapedPath: {
                model.onCopyEscapedPath?(node)
            },
            onCopyFileName: {
                model.onCopyFileName?(node)
            },
            onInvokeCreatorTool: { action, batch in
                model.onInvokeCreatorToolAction?(action, batch)
            },
            onBeginRename: {
                model.onBeginInlineRename?(node)
            },
            onCreateNewFolder: model.isRecentsModeActive ? nil : { @MainActor in
                model.onCreateNewFolder?()
            },
            onMoveToTrash: {
                let batch = model.nodesForDrag(startingFrom: node)
                if let batchHandler = model.onMoveNodesToTrash {
                    batchHandler(batch)
                } else {
                    model.onMoveNodeToTrash?(node)
                }
            },
            currentDirectoryProvider: { [weak model] in
                model?.activeBrowseDirectoryURL
            },
            onFolderDropHoverChanged: isPlainFolder ? { hovering in
                if hovering {
                    model.hoveredDropFolderNodeID = node.id
                } else if model.hoveredDropFolderNodeID == node.id {
                    model.hoveredDropFolderNodeID = nil
                }
            } : nil,
            onEvaluateDropIntoFolder: isPlainFolder ? { urls, modifiers, mask in
                model.onEvaluateInboundDropIntoFolder?(urls, node.url, modifiers, mask) ?? []
            } : nil,
            onFilesDroppedIntoFolder: isPlainFolder ? { urls, modifiers in
                model.onInboundFilesDroppedIntoFolder?(urls, node.url, modifiers) ?? false
            } : nil
        )
    }

    private func finderTagDots(_ codes: [Int]) -> some View {
        HStack(spacing: 2) {
            ForEach(codes.prefix(3), id: \.self) { code in
                Circle()
                    .fill(Self.colorForFinderTag(code))
                    .frame(width: 6, height: 6)
            }
        }
    }

    private static func colorForFinderTag(_ code: Int) -> Color {
        switch code {
        case 1: .gray
        case 2: .green
        case 3: .purple
        case 4: .blue
        case 5: .yellow
        case 6: .red
        case 7: .orange
        default: .secondary
        }
    }

    private func staleBookmarkRepairView(source: FolderSource, reason: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 28))
                .foregroundStyle(.orange)
            Text(L10n.tr("目录已移动或授权失效", "Folder Moved or Access Stale"))
                .font(.system(size: 13, weight: .semibold))
            Text("\(source.bookmark.lastKnownPath)\n(\(reason))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            HStack(spacing: 10) {
                Button(L10n.tr("重新定位文件夹", "Relocate Folder")) {
                    model.onRelinkFolderSource?(source.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(L10n.tr("移除此来源", "Remove Source")) {
                    model.onRemoveFolderSource?(source.id)
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyBookmarksOnboardingView: some View {
        VStack(spacing: 11) {
            VStack(spacing: 7) {
                Image(systemName: isEmptyFolderBindDropHovered ? "arrow.down.doc.fill" : "folder.badge.plus")
                    .font(.system(size: 30))
                    .foregroundStyle(Color.accentColor)
                Text(
                    isEmptyFolderBindDropHovered
                        ? L10n.tr("松手即可将文件夹挂载到当前分组", "Release to Bind Folder(s) to This Group")
                        : L10n.tr("向此分组添加常用文件夹", "Add Favorite Folders to This Group")
                )
                .font(.system(size: 13, weight: .semibold))
                Text(
                    L10n.tr(
                        "直接从 Finder 将文件夹拖入此处快速挂载，或点击下方常用目录预设一键授权。",
                        "Drag folder(s) from Finder here to bind instantly, or click a preset below to authorize."
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isEmptyFolderBindDropHovered ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isEmptyFolderBindDropHovered ? Color.accentColor : Color.secondary.opacity(0.28),
                        style: StrokeStyle(lineWidth: isEmptyFolderBindDropHovered ? 2 : 1.2, dash: [5, 3])
                    )
            )
            .overlay {
                FileURLDropZoneOverlay(
                    requiresDirectoriesOnly: true,
                    onHoverChanged: { hovering in
                        isEmptyFolderBindDropHovered = hovering
                    },
                    onDropURLs: { urls in
                        model.onDropFoldersToBindGroup?(urls) ?? false
                    },
                    onConcludePanelDragHover: {
                        model.isInboundDragHovering = false
                        model.isAnyFileDragOverPanel = false
                    }
                )
            }
            .padding(.horizontal, 18)

            HStack(spacing: 6) {
                ForEach(StandardFolderPreset.allCases, id: \.self) { preset in
                    Button {
                        model.onAddFolderPreset?(preset)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: preset.symbolName)
                                .font(.system(size: 10))
                            Text(preset.displayName)
                                .font(.system(size: 11, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(L10n.tr("快速添加", "Quick Add")): \(preset.displayName)")
                }
            }

            Button(L10n.tr("浏览其他文件夹 (NSOpenPanel)…", "Browse Folder (NSOpenPanel)…")) {
                model.onAddFolderSource?()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .accessibilityIdentifier("panel.emptyChooseFolderButton")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 8. Phase 4 F-27 Workspace Status & Multi-Select Batch Action Footer

    private var workspaceStatusFooter: some View {
        let selectedNodes = model.selectedDisplayedNodes
        let selectedCount = selectedNodes.count
        let batchCreatorActions = PanelPresentationModel.supportedCreatorToolActions(for: selectedNodes)

        return HStack(spacing: 6) {
            if selectedCount > 1 {
                let totalBytesText = ByteCountFormatter.string(
                    fromByteCount: model.selectedTotalFileBytes,
                    countStyle: .file
                )
                Text(
                    L10n.tr(
                        "已选 \(selectedCount) 项 (\(totalBytesText))",
                        "\(selectedCount) selected (\(totalBytesText))"
                    )
                )
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)

                Spacer(minLength: 4)

                Button(L10n.tr("拷贝", "Copy")) {
                    model.onCopyNodesToClipboard?(selectedNodes)
                }
                .controlSize(.mini)

                Button(L10n.tr("置顶", "Pin")) {
                    model.onBatchPinNodes?(selectedNodes)
                }
                .controlSize(.mini)

                Menu(L10n.tr("标签", "Tag")) {
                    ForEach(FinderTagColor.displayOrdered, id: \.self) { tagColor in
                        Button(tagColor.displayName) {
                            model.onToggleFinderTagOnNodes?(tagColor, selectedNodes)
                        }
                    }
                    Divider()
                    Button(L10n.tr("清除颜色标签", "Clear Color Tags")) {
                        model.onClearFinderTagsOnNodes?(selectedNodes)
                    }
                }
                .controlSize(.mini)
                .fixedSize()

                if !batchCreatorActions.isEmpty {
                    Menu(L10n.tr("转换", "Convert")) {
                        ForEach(batchCreatorActions, id: \.self) { action in
                            Button(action.displayTitle) {
                                model.onInvokeCreatorToolAction?(action, selectedNodes)
                            }
                        }
                    }
                    .controlSize(.mini)
                    .fixedSize()
                }

                Button(L10n.tr("废纸篓", "Trash")) {
                    model.onMoveNodesToTrash?(selectedNodes)
                }
                .controlSize(.mini)

                Button {
                    model.clearSelection()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("取消多选", "Clear Selection"))
            } else {
                let count = model.displayedNodes.count
                if model.isRecentsModeActive {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.accentColor)
                    Text(L10n.tr("最近修改聚合 · \(count) 项", "Recents · \(count) items"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(L10n.tr("共 \(count) 项", "\(count) items"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let single = selectedNodes.first, !(single.isDirectory && !single.isPackage) {
                    Text("· \(ByteCountFormatter.string(fromByteCount: single.fileSize, countStyle: .file))")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text(L10n.tr("Space 预览 · ⌘C 拷贝 · ⌘V 粘贴", "Space Preview · ⌘C Copy · ⌘V Paste"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(.black.opacity(0.035))
    }

    private func badgeTag(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
    }

    private var diagnosticsFooter: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(L10n.tr("运行期诊断探针", "Runtime Diagnostics Probe"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.tr("隐藏探针", "Hide")) {
                    model.showDiagnosticsDrawer = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
            ForEach(model.diagnosticsMetrics, id: \.self) { line in
                Text(line)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.06))
    }

    private func shortSizeLabel(for node: FileNode) -> String {
        if node.isDirectory && !node.isPackage {
            return L10n.tr("文件夹", "Folder")
        }
        return ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file)
    }

    private func formatSubtitle(for node: FileNode) -> String {
        let sizeText = shortSizeLabel(for: node)
        let isCrossSourceView = model.isRecentsModeActive
            || (!model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && model.searchScope == .currentGroupAllSources)
        let folderPrefix: String = if isCrossSourceView {
            "\(node.url.deletingLastPathComponent().lastPathComponent) · "
        } else {
            ""
        }
        if node.modifiedAt > .distantPast {
            let dateStr = Self.shortDateFormatter.string(from: node.modifiedAt)
            return "\(folderPrefix)\(sizeText) · \(dateStr)"
        }
        return "\(folderPrefix)\(sizeText)"
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}
