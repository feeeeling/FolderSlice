import AppKit
import DragDropKit
import FileIndexEngine
import Foundation
import Observation
import StorageSettingsKit
import SystemPermissionsKit
import UniformTypeIdentifiers

public enum PanelFocusMode: Sendable, Equatable {
    case passiveNonActivating
    case explicitKeySearch
    case explicitKeyRename(itemID: UUID)
    case explicitKeyNavigation

    public var isExplicitKeyFocused: Bool {
        switch self {
        case .passiveNonActivating:
            false
        case .explicitKeySearch, .explicitKeyRename, .explicitKeyNavigation:
            true
        }
    }
}

public enum PanelWindowError: Error, Sendable, Equatable {
    case targetScreenUnavailable
    case invalidWindowGeometry
}

public struct PendingDropConflictContext: Sendable, Equatable {
    public let plan: DropOperationPlan

    public init(plan: DropOperationPlan) {
        self.plan = plan
    }

    public var summaryText: String {
        let names = plan.conflictingNames
        if names.count == 1, let first = names.first {
            return L10n.tr("目标目录已存在「\(first)」", "“\(first)” already exists in destination")
        }
        let head = names.prefix(2).joined(separator: L10n.tr("、", ", "))
        return L10n.tr(
            "目标目录存在 \(names.count) 个同名项目（\(head) 等）",
            "\(names.count) conflicting items in destination (\(head), etc.)"
        )
    }
}

public struct BreadcrumbSegment: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let url: URL?

    public init(id: String, title: String, url: URL?) {
        self.id = id
        self.title = title
        self.url = url
    }
}

@MainActor
@Observable
public final class PanelPresentationModel {
    public var focusMode: PanelFocusMode = .passiveNonActivating
    public var isPinnedToDesktop: Bool = false
    public var pinWindowLevelMode: PinWindowLevelMode = .floating
    public var viewMode: PanelViewMode = .list
    public var thumbnailSizeTier: ThumbnailSizeTier = .standard
    public var fontDensityTier: FontDensityTier = .standard
    public var searchText: String = ""
    public var searchScope: SearchScopeMode = .currentFolder

    // Phase 2 F-18: Advanced Multi-Dimensional Filters
    public var isAdvancedFilterBarExpanded: Bool = false
    public var selectedCategories: Set<FileCategory> = []
    public var selectedFinderTagColors: Set<Int> = []
    public var selectedModifiedDateRange: ModifiedDateRangeFilter?
    public var selectedFileExtensions: Set<String> = []
    public var availableTopExtensions: [String] = []

    // Phase 2 F-16: Foreground App Context Switch & Manual Lock
    public var isManualGroupLocked: Bool = false
    public var lastContextSwitchAppName: String?

    public var sortField: SortField = .name
    public var sortAscending: Bool = true
    public var directoriesFirst: Bool = true
    public var showHiddenFiles: Bool = false
    public var hoverPreviewEnabled: Bool = true
    public var hoverPreviewDelayMilliseconds: Int = 250

    public var groups: [FolderGroup] = []
    public var activeGroupID: UUID?
    public var selectedSourceID: UUID?
    public var currentSubfolderURL: URL?
    public var resolvedSourceURLs: [UUID: URL] = [:]
    public var brokenSourceReasons: [UUID: String] = [:]

    public var resolvedPinnedNodes: [UUID: FileNode] = [:]
    public var brokenPinnedReasons: [UUID: String] = [:]

    public var displayedNodes: [FileNode] = []
    public var selectedNodeID: String? {
        didSet {
            if let selectedNodeID {
                if !selectedNodeIDs.contains(selectedNodeID) {
                    selectedNodeIDs = [selectedNodeID]
                }
            } else if !selectedNodeIDs.isEmpty {
                selectedNodeIDs.removeAll()
            }
        }
    }
    public var selectedNodeIDs: Set<String> = []
    public var renamingNodeID: String?
    public var renameDraftText: String = ""

    public var isLoadingDirectory: Bool = false
    public var isOutboundDragActive: Bool = false
    public var isAnyFileDragOverPanel: Bool = false
    public var isInboundDragHovering: Bool = false
    public var hoveredDropFolderNodeID: String?
    public var springLoadingFolderNodeID: String?
    public var pendingDropConflict: PendingDropConflictContext?

    public var inputMonitoringStatus: PermissionAuthorizationStatus = .notDetermined
    public var accessibilityStatus: PermissionAuthorizationStatus = .notDetermined
    public var requiresProcessRelaunchForEventTap: Bool = false
    public var isPermissionBannerDismissed: Bool = false

    public var statusBannerMessage: String?
    public var triggerBadgeText: String = L10n.tr("待命", "Standby")
    public var showDiagnosticsDrawer: Bool = false
    public var diagnosticsMetrics: [String] = []

    // Phase 3 F-21 & F-22: Creator Tools State & Live Localization Revision
    public var languageRevision: UInt64 = L10n.revision
    public var activeCreatorToolTitle: String?
    public var creatorToolProgress: Double = 0.0
    public var creatorToolInspectorResult: CreatorToolInspectorPayload?

    // Phase 4 F-24 ~ F-27: Daily-Driver UX Evolution State
    public var isRecentsModeActive: Bool = false
    public var formattedMainHotKeyText: String = "⌥Space"

    // Phase 5 F-29 & F-30: Per-Source Layout Memory & Clipboard Scratchpad State
    public var scratchpadDefaultImageFormat: ScratchpadImageFormat = .png
    public var clipboardInspectionRevision: UInt64 = 0

    // Action closures wired by AppCore
    public var onSearchTextChanged: ((String) -> Void)?
    public var onSetSearchScope: ((SearchScopeMode) -> Void)?
    public var onToggleRecentsMode: (() -> Void)?
    public var onSelectGroup: ((UUID) -> Void)?
    public var onCreateGroup: ((String) -> Void)?
    public var onRenameGroup: ((UUID, String) -> Void)?
    public var onSetGroupSymbol: ((UUID, String) -> Void)?
    public var onMoveGroupOrder: ((UUID, Int) -> Void)?
    public var onDeleteGroup: ((UUID) -> Void)?

    public var onSelectSource: ((UUID) -> Void)?
    public var onEnterSubfolder: ((URL) -> Void)?
    public var onNavigateToBreadcrumbURL: ((URL?) -> Void)?
    public var onNavigateUpParentFolder: (() -> Void)?

    public var onAddFolderSource: (() -> Void)?
    public var onAddFolderPreset: ((StandardFolderPreset) -> Void)?
    public var onDropFoldersToBindGroup: (([URL]) -> Bool)?
    public var onRelinkFolderSource: ((UUID) -> Void)?
    public var onRemoveFolderSource: ((UUID) -> Void)?

    public var onToggleViewMode: (() -> Void)?
    public var onSetViewMode: ((PanelViewMode) -> Void)?
    public var onSetThumbnailSizeTier: ((ThumbnailSizeTier) -> Void)?
    public var onSetFontDensityTier: ((FontDensityTier) -> Void)?
    public var onUpdateSort: ((SortField, Bool) -> Void)?
    public var onToggleDirectoriesFirst: (() -> Void)?
    public var onToggleShowHiddenFiles: (() -> Void)?

    public var onTogglePinToDesktop: (() -> Void)?
    public var onSetPinWindowLevelMode: ((PinWindowLevelMode) -> Void)?
    public var onSetActiveGroupDockMode: ((PanelDockMode) -> Void)?
    public var onToggleManualGroupLock: (() -> Void)?

    public var onToggleFilterCategory: ((FileCategory) -> Void)?
    public var onToggleFilterFinderTag: ((Int) -> Void)?
    public var onSetModifiedDateRangeFilter: ((ModifiedDateRangeFilter?) -> Void)?
    public var onToggleFilterExtension: ((String) -> Void)?
    public var onClearAllAdvancedFilters: (() -> Void)?
    public var onTriggerICloudDownload: ((URL) -> Void)?

    public var onOpenSettings: (() -> Void)?
    public var onRequestInputMonitoring: (() -> Void)?
    public var onOpenInputMonitoringSettings: (() -> Void)?
    public var onRelaunchApplication: (() -> Void)?
    public var onDismissPermissionBanner: (() -> Void)?
    public var onReturnFocusToPreviousApp: (() -> Void)?
    public var onPromoteToKeyFocusRequested: (() -> Void)?
    public var onPromoteToNavigationFocusRequested: (() -> Void)?
    public var onMoveFocusFromSearchToResultsList: (() -> Void)?
    public var onReloadDirectoryRequested: (() -> Void)?
    public var onClosePanel: (() -> Void)?

    public var onOpenNode: ((FileNode) -> Void)?
    public var onRevealInFinder: ((FileNode) -> Void)?
    public var onCopyPath: ((FileNode) -> Void)?
    public var onCopyEscapedPath: ((FileNode) -> Void)?
    public var onCopyFileName: ((FileNode) -> Void)?
    public var onToggleQuickLook: ((FileNode) -> Void)?
    public var onTogglePinNode: ((FileNode) -> Void)?
    public var onBatchPinNodes: (([FileNode]) -> Void)?
    public var onDropURLsToPinStrip: (([URL]) -> Bool)?
    public var onMovePinnedItemOrder: ((UUID, Int) -> Void)?
    public var onUnpinItem: ((UUID) -> Void)?
    public var onRelinkPinnedItem: ((UUID) -> Void)?

    // Phase 4 F-26: Native File Clipboard, Duplicate, Finder Tags & Open With
    public var onCopyNodesToClipboard: (([FileNode]) -> Void)?
    public var onPasteFilesFromClipboard: ((Bool) -> Void)?
    public var onCanPasteFilesFromClipboard: (() -> Bool)?
    public var onDuplicateNodes: (([FileNode]) -> Void)?
    public var onToggleFinderTagOnNodes: ((FinderTagColor, [FileNode]) -> Void)?
    public var onClearFinderTagsOnNodes: (([FileNode]) -> Void)?
    public var onOpenNodeWithApplication: ((FileNode, URL) -> Void)?

    // Phase 5 F-29 & F-30: Per-Source View/Sort Memory Reset & Clipboard Scratchpad Materialization
    public var onResetSourceLayoutOverride: ((UUID) -> Void)?
    public var onInspectClipboardScratchpad: (() -> ClipboardScratchpadInspection)?
    public var onInspectClipboardCompanionTextCount: (() -> Int?)?
    public var onMaterializeClipboardImage: ((ScratchpadImageFormat) -> Void)?
    public var onMaterializeClipboardText: ((ScratchpadTextFormat) -> Void)?
    public var onSetScratchpadDefaultImageFormat: ((ScratchpadImageFormat) -> Void)?

    public var onBeginInlineRename: ((FileNode) -> Void)?
    public var onCommitInlineRename: ((FileNode, String) -> Void)?
    public var onCancelInlineRename: (() -> Void)?
    public var onCreateNewFolder: (() -> Void)?
    public var onMoveNodesToTrash: (([FileNode]) -> Void)?
    public var onMoveNodeToTrash: ((FileNode) -> Void)?

    // Phase 3 F-21: Offline Creator Tools callbacks
    public var onInvokeCreatorToolAction: ((CreatorToolQuickAction, [FileNode]) -> Void)?
    public var onCancelActiveCreatorTool: (() -> Void)?
    public var onCopyCreatorToolText: ((String) -> Void)?

    public var onEvaluateInboundDropOperation: (([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
    public var onEvaluateInboundDropIntoFolder: (([URL], URL, NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
    public var onEvaluateInboundDropIntoGroup: ((UUID, [URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
    public var onInboundFilesDropped: (([URL], NSEvent.ModifierFlags) -> Bool)?
    public var onInboundFilesDroppedIntoFolder: (([URL], URL, NSEvent.ModifierFlags) -> Bool)?
    public var onInboundFilesDroppedIntoGroup: ((UUID, [URL], NSEvent.ModifierFlags) -> Bool)?
    public var onResolvePendingDropConflict: ((ConflictResolutionPolicy?) -> Void)?

    @ObservationIgnored nonisolated(unsafe) private var languageObserver: NSObjectProtocol?

    public init() {
        self.languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.languageDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.languageRevision = L10n.revision
            }
        }
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    public var activeGroup: FolderGroup? {
        guard let activeGroupID else { return groups.first }
        return groups.first(where: { $0.id == activeGroupID }) ?? groups.first
    }

    public var activeSource: FolderSource? {
        guard let group = activeGroup else { return nil }
        if let selectedSourceID,
           let matched = group.sources.first(where: { $0.id == selectedSourceID })
        {
            return matched
        }
        return group.sources.first
    }

    public var activeSourceHasCustomLayoutOverride: Bool {
        activeSource?.hasCustomLayoutOverride ?? false
    }

    public func bumpClipboardInspectionRevision() {
        clipboardInspectionRevision &+= 1
    }

    public var activeBrowseDirectoryURL: URL? {
        if let currentSubfolderURL {
            return currentSubfolderURL
        }
        guard let source = activeSource else { return nil }
        return resolvedSourceURLs[source.id]
    }

    public var breadcrumbSegments: [BreadcrumbSegment] {
        guard let source = activeSource,
              let rootURL = resolvedSourceURLs[source.id]?.standardizedFileURL
        else {
            return []
        }
        guard let subURL = currentSubfolderURL?.standardizedFileURL,
              subURL != rootURL,
              subURL.path.hasPrefix(rootURL.path + "/")
        else {
            return []
        }

        var segments: [BreadcrumbSegment] = [
            BreadcrumbSegment(id: rootURL.path, title: source.displayName, url: nil),
        ]
        let relative = String(subURL.path.dropFirst(rootURL.path.count + 1))
        let parts = relative.split(separator: "/").map(String.init)
        var cursor = rootURL
        for part in parts {
            cursor = cursor.appendingPathComponent(part, isDirectory: true)
            segments.append(BreadcrumbSegment(id: cursor.path, title: part, url: cursor))
        }
        return segments
    }

    public var shouldShowInputMonitoringBanner: Bool {
        #if MAS_SANDBOX
        return false
        #else
        if requiresProcessRelaunchForEventTap {
            return true
        }
        return inputMonitoringStatus != .granted && !isPermissionBannerDismissed
        #endif
    }

    public var activeAdvancedFilterCount: Int {
        selectedCategories.count
            + selectedFinderTagColors.count
            + selectedFileExtensions.count
            + (selectedModifiedDateRange == nil ? 0 : 1)
    }

    public var hasActiveAdvancedFilters: Bool {
        activeAdvancedFilterCount > 0
    }

    // MARK: - Selection Management (Single / Cmd-Toggle / Shift-Range)

    public func selectSingle(_ nodeID: String) {
        selectedNodeIDs = [nodeID]
        selectedNodeID = nodeID
    }

    public func selectAllDisplayedNodes() {
        guard !displayedNodes.isEmpty else { return }
        selectedNodeIDs = Set(displayedNodes.map(\.id))
        if selectedNodeID == nil || !selectedNodeIDs.contains(selectedNodeID!) {
            selectedNodeID = displayedNodes.first?.id
        }
    }

    public func clearSelection() {
        selectedNodeIDs.removeAll()
        selectedNodeID = nil
    }

    /// 当 `displayedNodes` 因目录切换、搜索、高级筛选或删除发生变化后，裁剪不在当前可见集内的残留选区并自动修复主焦点锚点。
    public func pruneSelectionToDisplayedNodes() {
        guard !selectedNodeIDs.isEmpty else {
            if selectedNodeID != nil {
                selectedNodeID = nil
            }
            return
        }
        let visibleIDSet = Set(displayedNodes.map(\.id))
        let pruned = selectedNodeIDs.intersection(visibleIDSet)
        if pruned.isEmpty {
            selectedNodeIDs.removeAll()
            selectedNodeID = nil
            return
        }
        selectedNodeIDs = pruned
        if let anchor = selectedNodeID, pruned.contains(anchor) {
            return
        }
        selectedNodeID = displayedNodes.first(where: { pruned.contains($0.id) })?.id
    }

    public var selectedDisplayedNodes: [FileNode] {
        guard !selectedNodeIDs.isEmpty else { return [] }
        return displayedNodes.filter { selectedNodeIDs.contains($0.id) }
    }

    public var selectedTotalFileBytes: Int64 {
        selectedDisplayedNodes.reduce(0) { acc, node in
            (node.isDirectory && !node.isPackage) ? acc : (acc + max(0, node.fileSize))
        }
    }

    public func handleRowClick(for nodeID: String, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selectedNodeIDs.contains(nodeID) {
                selectedNodeIDs.remove(nodeID)
                if selectedNodeID == nodeID {
                    selectedNodeID = selectedNodeIDs.first
                }
            } else {
                selectedNodeIDs.insert(nodeID)
                selectedNodeID = nodeID
            }
        } else if modifiers.contains(.shift),
                  let anchorID = selectedNodeID,
                  let anchorIndex = displayedNodes.firstIndex(where: { $0.id == anchorID }),
                  let targetIndex = displayedNodes.firstIndex(where: { $0.id == nodeID })
        {
            let lower = min(anchorIndex, targetIndex)
            let upper = max(anchorIndex, targetIndex)
            let rangeIDs = displayedNodes[lower ... upper].map(\.id)
            selectedNodeIDs.formUnion(rangeIDs)
            selectedNodeID = nodeID
        } else {
            selectSingle(nodeID)
        }
    }

    public func nodesForDrag(startingFrom clickedNode: FileNode) -> [FileNode] {
        if selectedNodeIDs.contains(clickedNode.id), selectedNodeIDs.count > 1 {
            let ordered = displayedNodes.filter { selectedNodeIDs.contains($0.id) }
            if !ordered.isEmpty {
                return ordered
            }
        }
        selectSingle(clickedNode.id)
        return [clickedNode]
    }

    public func isNodePinned(_ node: FileNode) -> Bool {
        guard let group = activeGroup else { return false }
        let standardizedPath = node.url.standardizedFileURL.path
        return group.pinnedItems.contains { item in
            let resolvedPath = resolvedPinnedNodes[item.id]?.url.standardizedFileURL.path ?? item.bookmark.lastKnownPath
            return URL(fileURLWithPath: resolvedPath).standardizedFileURL.path == standardizedPath
        }
    }

    /// 计算内联重命名初始选中文本的 UTF-16 NSRange：
    /// - 普通文件夹或以 `.` 开头的单点隐藏文件（如 `.gitignore`）全选；
    /// - 普通文件及 macOS Package 包（如 `.fcpbundle` / `.app`）仅选中最后一个 `.` 之前的主文件名，避免误删包扩展名；
    /// - 严格使用 UTF-16 偏移（NSRange(_:in:)），杜绝 Emoji / 复合字形簇（如 👨‍👩‍👧‍👦 / 🚀）导致的代理对截断错位。
    public nonisolated static func initialRenameSelectionRange(
        for fileName: String,
        isPlainDirectory: Bool
    ) -> NSRange {
        let fullUTF16Length = (fileName as NSString).length
        guard !isPlainDirectory,
              let dotRange = fileName.range(of: ".", options: .backwards),
              dotRange.lowerBound > fileName.startIndex
        else {
            return NSRange(location: 0, length: fullUTF16Length)
        }
        let dotUTF16Range = NSRange(dotRange, in: fileName)
        guard dotUTF16Range.location > 0, dotUTF16Range.location <= fullUTF16Length else {
            return NSRange(location: 0, length: fullUTF16Length)
        }
        return NSRange(location: 0, length: dotUTF16Range.location)
    }

    // MARK: - Phase 3 F-21: Supported Offline Creator Tools Classification

    private nonisolated static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tif", "tiff", "bmp", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
    ]

    private nonisolated static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v",
    ]

    private nonisolated static let supportedAudioExtensions: Set<String> = [
        "mp3", "wav", "m4a", "aac", "flac", "aiff", "aif", "caf",
    ]

    public nonisolated static func isCreatorImageNode(_ node: FileNode) -> Bool {
        guard node.isLocalMaterialized, !node.isDirectory, !node.isPackage else { return false }
        let ext = node.url.pathExtension.lowercased()
        if supportedImageExtensions.contains(ext) { return true }
        if let ut = UTType(node.contentTypeIdentifier), ut.conforms(to: .image) {
            return true
        }
        return false
    }

    public nonisolated static func isCreatorVideoNode(_ node: FileNode) -> Bool {
        guard node.isLocalMaterialized, !node.isDirectory, !node.isPackage else { return false }
        let ext = node.url.pathExtension.lowercased()
        if supportedVideoExtensions.contains(ext) { return true }
        if let ut = UTType(node.contentTypeIdentifier), (ut.conforms(to: .movie) || ut.conforms(to: .video)) {
            return true
        }
        return false
    }

    public nonisolated static func isCreatorAudioNode(_ node: FileNode) -> Bool {
        guard node.isLocalMaterialized, !node.isDirectory, !node.isPackage else { return false }
        let ext = node.url.pathExtension.lowercased()
        if supportedAudioExtensions.contains(ext) { return true }
        if let ut = UTType(node.contentTypeIdentifier), ut.conforms(to: .audio), ext != "mid", ext != "midi" {
            return true
        }
        return false
    }

    public nonisolated static func supportedCreatorToolActions(for nodes: [FileNode]) -> [CreatorToolQuickAction] {
        guard !nodes.isEmpty else { return [] }
        let allImages = nodes.allSatisfy { isCreatorImageNode($0) }
        if allImages {
            var actions: [CreatorToolQuickAction] = []
            if nodes.count == 1 {
                actions.append(.recognizeOCR)
            }
            actions.append(contentsOf: [
                .convertImageWebP80,
                .convertImageJPEG80,
                .convertImageHEIC82,
                .convertImagePNGLossless,
                .resizeImageMax1920JPEG,
                .stripImageMetadata,
            ])
            return actions
        }

        if nodes.count == 1, let single = nodes.first {
            if isCreatorVideoNode(single) {
                return [
                    .inspectMediaMetadata,
                    .extractAudioM4A,
                    .convertVideoToGIF,
                    .compressVideoH2641080p,
                    .compressVideoHEVC720p,
                ]
            }
            if isCreatorAudioNode(single) {
                return [
                    .inspectMediaMetadata,
                    .extractAudioM4A,
                ]
            }
        }
        return []
    }
}
