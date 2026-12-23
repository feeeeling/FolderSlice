import CryptoKit
import Foundation

public enum ScreenEdge: String, Codable, Sendable, Hashable, CaseIterable {
    case left
    case right
    case top
    case bottom

    public var displayName: String {
        switch self {
        case .left: L10n.tr("左侧边缘", "Left Edge")
        case .right: L10n.tr("右侧边缘", "Right Edge")
        case .top: L10n.tr("顶部边缘", "Top Edge")
        case .bottom: L10n.tr("底部边缘", "Bottom Edge")
        }
    }
}

public enum ScreenCorner: String, Codable, Sendable, Hashable, CaseIterable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    public var displayName: String {
        switch self {
        case .topLeft: L10n.tr("左上角", "Top-Left")
        case .topRight: L10n.tr("右上角", "Top-Right")
        case .bottomLeft: L10n.tr("左下角", "Bottom-Left")
        case .bottomRight: L10n.tr("右下角", "Bottom-Right")
        }
    }
}

public enum DoubleTapModifierOption: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case option
    case control
    case command

    public var displayName: String {
        switch self {
        case .none: L10n.tr("不启用双击修饰键", "Disabled")
        case .option: L10n.tr("双击 ⌥ Option", "Double-Tap ⌥ Option")
        case .control: L10n.tr("双击 ⌃ Control", "Double-Tap ⌃ Control")
        case .command: L10n.tr("双击 ⌘ Command", "Double-Tap ⌘ Command")
        }
    }
}

public enum PinWindowLevelMode: String, Codable, Sendable, Equatable, CaseIterable {
    case floating
    case desktopAttached

    public var displayName: String {
        switch self {
        case .floating: L10n.tr("悬浮于窗口之上 (Floating)", "Above Windows (Floating)")
        case .desktopAttached: L10n.tr("贴合桌面层 (Desktop-Attached)", "Desktop Icon Level")
        }
    }
}

public enum ModifiedDateRangeFilter: String, Codable, Sendable, Equatable, CaseIterable {
    case today
    case past7Days
    case past30Days
    case thisYear

    public var displayName: String {
        switch self {
        case .today: L10n.tr("今天", "Today")
        case .past7Days: L10n.tr("近 7 天", "Last 7 Days")
        case .past30Days: L10n.tr("近 30 天", "Last 30 Days")
        case .thisYear: L10n.tr("本年", "This Year")
        }
    }

    public func cutoffDate(relativeTo now: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .today:
            return calendar.startOfDay(for: now)
        case .past7Days:
            return calendar.date(byAdding: .day, value: -7, to: now) ?? now.addingTimeInterval(-7 * 86_400)
        case .past30Days:
            return calendar.date(byAdding: .day, value: -30, to: now) ?? now.addingTimeInterval(-30 * 86_400)
        case .thisYear:
            let comps = calendar.dateComponents([.year], from: now)
            return calendar.date(from: comps) ?? now.addingTimeInterval(-365 * 86_400)
        }
    }
}

public enum FinderTagColor: Int, Codable, Sendable, Hashable, CaseIterable {
    case gray = 1
    case green = 2
    case purple = 3
    case blue = 4
    case yellow = 5
    case red = 6
    case orange = 7

    /// 按 Finder 习惯色序展示：红、橙、黄、绿、蓝、紫、灰
    public static let displayOrdered: [FinderTagColor] = [
        .red, .orange, .yellow, .green, .blue, .purple, .gray,
    ]

    public var displayName: String {
        switch self {
        case .gray: L10n.tr("灰色", "Gray")
        case .green: L10n.tr("绿色", "Green")
        case .purple: L10n.tr("紫色", "Purple")
        case .blue: L10n.tr("蓝色", "Blue")
        case .yellow: L10n.tr("黄色", "Yellow")
        case .red: L10n.tr("红色", "Red")
        case .orange: L10n.tr("橙色", "Orange")
        }
    }
}

public enum PanelViewMode: String, Codable, Sendable, Equatable, CaseIterable {
    case grid
    case list

    public var displayName: String {
        switch self {
        case .grid: L10n.tr("网格", "Grid")
        case .list: L10n.tr("列表", "List")
        }
    }
}

public enum ThumbnailSizeTier: String, Codable, Sendable, Equatable, CaseIterable {
    case compact
    case standard
    case large

    public var pointDimension: CGFloat {
        switch self {
        case .compact: 48
        case .standard: 72
        case .large: 112
        }
    }

    public var displayName: String {
        switch self {
        case .compact: L10n.tr("紧凑 (48pt)", "Compact (48pt)")
        case .standard: L10n.tr("标准 (72pt)", "Standard (72pt)")
        case .large: L10n.tr("大图 (112pt)", "Large (112pt)")
        }
    }
}

public enum FontDensityTier: String, Codable, Sendable, Equatable, CaseIterable {
    case compact
    case standard
    case comfortable

    public var rowFontSize: CGFloat {
        switch self {
        case .compact: 11
        case .standard: 12
        case .comfortable: 13.5
        }
    }

    public var rowVerticalPadding: CGFloat {
        switch self {
        case .compact: 2.5
        case .standard: 4.5
        case .comfortable: 6.5
        }
    }

    public var displayName: String {
        switch self {
        case .compact: L10n.tr("紧凑", "Compact")
        case .standard: L10n.tr("标准", "Standard")
        case .comfortable: L10n.tr("宽松", "Comfortable")
        }
    }
}

public enum SearchScopeMode: String, Codable, Sendable, Equatable, CaseIterable {
    case currentFolder
    case currentGroupAllSources

    public var displayName: String {
        switch self {
        case .currentFolder: L10n.tr("当前目录", "Current Folder")
        case .currentGroupAllSources: L10n.tr("本组全部目录", "All Group Folders")
        }
    }
}

/// 含关联值的枚举不声明 RawValue，由 Swift 编译器自动合成 Codable。
public enum PanelDockMode: Codable, Sendable, Equatable {
    case edgeDrawer(ScreenEdge)
    case freeFloating
    case multiSlot(ScreenEdge)
    case pinnedToDesktop
}

public enum ConflictResolutionPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case ask
    case keepBoth
    case trashAndReplace
    case skip

    public var displayName: String {
        switch self {
        case .ask: L10n.tr("每次询问 (推荐)", "Ask Every Time (Recommended)")
        case .keepBoth: L10n.tr("保留两者 (自动生成副本)", "Keep Both (Auto-Rename Copy)")
        case .trashAndReplace: L10n.tr("移入废纸篓并替换", "Move Existing to Trash & Replace")
        case .skip: L10n.tr("跳过同名文件", "Skip Conflicting Files")
        }
    }
}

public enum SortField: String, Codable, Sendable, Equatable, CaseIterable {
    case name
    case modifiedAt
    case createdAt
    case fileSize
    case contentType

    public var displayName: String {
        switch self {
        case .name: L10n.tr("名称", "Name")
        case .modifiedAt: L10n.tr("修改时间", "Date Modified")
        case .createdAt: L10n.tr("创建时间", "Date Created")
        case .fileSize: L10n.tr("文件大小", "Size")
        case .contentType: L10n.tr("类型", "Kind")
        }
    }
}

public enum FileCategory: String, Codable, Sendable, Hashable, CaseIterable {
    case image
    case video
    case audio
    case document
    case folder
    case packageOrArchive
    case other

    public static let filterableCases: [FileCategory] = [
        .image, .video, .audio, .document, .folder, .packageOrArchive,
    ]

    public var displayName: String {
        switch self {
        case .image: L10n.tr("图片", "Images")
        case .video: L10n.tr("视频", "Videos")
        case .audio: L10n.tr("音频", "Audio")
        case .document: L10n.tr("文档", "Documents")
        case .folder: L10n.tr("文件夹", "Folders")
        case .packageOrArchive: L10n.tr("包/归档", "Packages/Archives")
        case .other: L10n.tr("其他", "Other")
        }
    }

    public var symbolName: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document: "doc.text"
        case .folder: "folder"
        case .packageOrArchive: "shippingbox"
        case .other: "doc"
        }
    }
}

public struct AppStorageSnapshot: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAt: Date
    public var groups: [FolderGroup]
    public var appContextRules: [AppContextRule]
    public var triggerConfig: TriggerConfig
    public var conflictPolicy: ConflictResolutionPolicy

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        updatedAt: Date = Date(),
        groups: [FolderGroup],
        appContextRules: [AppContextRule] = [],
        triggerConfig: TriggerConfig = .makeDefault(),
        conflictPolicy: ConflictResolutionPolicy = .ask
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.groups = groups
        self.appContextRules = appContextRules
        self.triggerConfig = triggerConfig
        self.conflictPolicy = conflictPolicy
    }

    public static func makeDefault(now: Date = Date()) -> AppStorageSnapshot {
        let defaultGroup = FolderGroup(
            id: UUID(),
            name: L10n.tr("常用文件夹", "Favorites"),
            symbolName: "folder.fill",
            sortOrder: 0,
            sources: [],
            pinnedItems: [],
            preferredViewMode: .list,
            preferredDockMode: .edgeDrawer(.right)
        )
        return AppStorageSnapshot(
            schemaVersion: currentSchemaVersion,
            updatedAt: now,
            groups: [defaultGroup],
            appContextRules: [],
            triggerConfig: .makeDefault(),
            conflictPolicy: .ask
        )
    }
}

public struct FolderGroup: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var symbolName: String
    public var sortOrder: Int
    public var sources: [FolderSource]
    public var pinnedItems: [PinnedItem]
    public var preferredViewMode: PanelViewMode
    public var preferredDockMode: PanelDockMode?
    public var multiSlotIndex: Int

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case symbolName
        case sortOrder
        case sources
        case pinnedItems
        case preferredViewMode
        case preferredDockMode
        case multiSlotIndex
    }

    public init(
        id: UUID = UUID(),
        name: String,
        symbolName: String = "folder.fill",
        sortOrder: Int = 0,
        sources: [FolderSource] = [],
        pinnedItems: [PinnedItem] = [],
        preferredViewMode: PanelViewMode = .list,
        preferredDockMode: PanelDockMode? = nil,
        multiSlotIndex: Int = 0
    ) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.sortOrder = sortOrder
        self.sources = sources
        self.pinnedItems = pinnedItems
        self.preferredViewMode = preferredViewMode
        self.preferredDockMode = preferredDockMode
        self.multiSlotIndex = max(0, multiSlotIndex)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.symbolName = try container.decode(String.self, forKey: .symbolName)
        self.sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        self.sources = try container.decode([FolderSource].self, forKey: .sources)
        self.pinnedItems = try container.decode([PinnedItem].self, forKey: .pinnedItems)
        self.preferredViewMode = try container.decode(PanelViewMode.self, forKey: .preferredViewMode)
        self.preferredDockMode = try container.decodeIfPresent(PanelDockMode.self, forKey: .preferredDockMode)
        self.multiSlotIndex = max(0, try container.decodeIfPresent(Int.self, forKey: .multiSlotIndex) ?? 0)
    }
}

public struct FolderSource: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var displayName: String
    public var bookmark: BookmarkRecord
    public var isDefaultExpanded: Bool
    public var excludedPatterns: [String]

    public init(
        id: UUID = UUID(),
        displayName: String,
        bookmark: BookmarkRecord,
        isDefaultExpanded: Bool = true,
        excludedPatterns: [String] = ["node_modules", ".git", ".DS_Store"]
    ) {
        self.id = id
        self.displayName = displayName
        self.bookmark = bookmark
        self.isDefaultExpanded = isDefaultExpanded
        self.excludedPatterns = excludedPatterns
    }
}

public struct BookmarkRecord: Codable, Sendable, Equatable {
    public let bookmarkID: UUID
    public var bookmarkData: Data
    /// 仅用于失效后展示可读提示，实际解析以 bookmarkData 为准。
    public var lastKnownPath: String
    public var volumeUUID: String?
    public var lastVerifiedAt: Date
    public var isStale: Bool

    public init(
        bookmarkID: UUID = UUID(),
        bookmarkData: Data,
        lastKnownPath: String,
        volumeUUID: String? = nil,
        lastVerifiedAt: Date = Date(),
        isStale: Bool = false
    ) {
        self.bookmarkID = bookmarkID
        self.bookmarkData = bookmarkData
        self.lastKnownPath = lastKnownPath
        self.volumeUUID = volumeUUID
        self.lastVerifiedAt = lastVerifiedAt
        self.isStale = isStale
    }
}

public struct PinnedItem: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var groupID: UUID
    public var bookmark: BookmarkRecord
    public var customLabel: String?
    public var sortOrder: Int
    public var pinnedAt: Date

    public init(
        id: UUID = UUID(),
        groupID: UUID,
        bookmark: BookmarkRecord,
        customLabel: String? = nil,
        sortOrder: Int = 0,
        pinnedAt: Date = Date()
    ) {
        self.id = id
        self.groupID = groupID
        self.bookmark = bookmark
        self.customLabel = customLabel
        self.sortOrder = sortOrder
        self.pinnedAt = pinnedAt
    }
}

public struct AppContextRule: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var targetBundleID: String
    public var targetAppName: String
    public var targetGroupID: UUID
    public var isEnabled: Bool
    public var priority: Int

    public init(
        id: UUID = UUID(),
        targetBundleID: String,
        targetAppName: String,
        targetGroupID: UUID,
        isEnabled: Bool = true,
        priority: Int = 0
    ) {
        self.id = id
        self.targetBundleID = targetBundleID
        self.targetAppName = targetAppName
        self.targetGroupID = targetGroupID
        self.isEnabled = isEnabled
        self.priority = priority
    }
}

public struct TriggerConfig: Codable, Sendable, Equatable {
    /// Carbon 默认组合键 ⌥Space (kVK_Space = 0x31 = 49, optionKey = 0x0800 = 2048)
    public static let defaultHotKeyCode: UInt32 = 49
    public static let defaultHotKeyModifiers: UInt32 = 2048
    /// Quick Jump 零 TCC 快捷键保底 ⌃⌥Space (kVK_Space = 49, controlKey | optionKey = 0x1000 | 0x0800 = 6144)
    public static let defaultQuickJumpHotKeyCode: UInt32 = 49
    public static let defaultQuickJumpHotKeyModifiers: UInt32 = 6144

    public var enabledEdges: Set<ScreenEdge>
    public var hoverDwellMilliseconds: Int
    public var autoHideDelayMilliseconds: Int
    public var cornerBlindZonePt: Double
    public var onlyOuterDisplayEdges: Bool
    public var enableDragToEdgeWake: Bool
    public var enableEdgeFlick: Bool
    public var suppressInFullScreen: Bool
    public var avoidMacOS15WindowTilingConflict: Bool
    public var edgeActiveSpanStartRatio: Double
    public var edgeActiveSpanEndRatio: Double
    public var hotKeyCode: UInt32?
    public var hotKeyModifiers: UInt32?
    public var enableQuickJumpMiddleClick: Bool
    public var quickJumpDoubleTapModifier: DoubleTapModifierOption
    public var quickJumpCorner: ScreenCorner?
    public var quickJumpHotKeyCode: UInt32?
    public var quickJumpHotKeyModifiers: UInt32?
    public var manualGroupOverrideLockSeconds: Int
    public var excludedBundleIDs: Set<String>

    private enum CodingKeys: String, CodingKey {
        case enabledEdges
        case hoverDwellMilliseconds
        case autoHideDelayMilliseconds
        case cornerBlindZonePt
        case onlyOuterDisplayEdges
        case enableDragToEdgeWake
        case enableEdgeFlick
        case suppressInFullScreen
        case avoidMacOS15WindowTilingConflict
        case edgeActiveSpanStartRatio
        case edgeActiveSpanEndRatio
        case hotKeyCode
        case hotKeyModifiers
        case enableQuickJumpMiddleClick
        case quickJumpDoubleTapModifier
        case quickJumpCorner
        case quickJumpHotKeyCode
        case quickJumpHotKeyModifiers
        case manualGroupOverrideLockSeconds
        case excludedBundleIDs
    }

    public init(
        enabledEdges: Set<ScreenEdge> = [.right, .left],
        hoverDwellMilliseconds: Int = 150,
        autoHideDelayMilliseconds: Int = 350,
        cornerBlindZonePt: Double = 16.0,
        onlyOuterDisplayEdges: Bool = true,
        enableDragToEdgeWake: Bool = true,
        enableEdgeFlick: Bool = true,
        suppressInFullScreen: Bool = false,
        avoidMacOS15WindowTilingConflict: Bool = true,
        edgeActiveSpanStartRatio: Double = 0.0,
        edgeActiveSpanEndRatio: Double = 1.0,
        hotKeyCode: UInt32? = Self.defaultHotKeyCode,
        hotKeyModifiers: UInt32? = Self.defaultHotKeyModifiers,
        enableQuickJumpMiddleClick: Bool = false,
        quickJumpDoubleTapModifier: DoubleTapModifierOption = .none,
        quickJumpCorner: ScreenCorner? = nil,
        quickJumpHotKeyCode: UInt32? = nil,
        quickJumpHotKeyModifiers: UInt32? = nil,
        manualGroupOverrideLockSeconds: Int = 30,
        excludedBundleIDs: Set<String> = []
    ) {
        self.enabledEdges = enabledEdges
        self.hoverDwellMilliseconds = hoverDwellMilliseconds
        self.autoHideDelayMilliseconds = autoHideDelayMilliseconds
        self.cornerBlindZonePt = cornerBlindZonePt
        self.onlyOuterDisplayEdges = onlyOuterDisplayEdges
        self.enableDragToEdgeWake = enableDragToEdgeWake
        self.enableEdgeFlick = enableEdgeFlick
        self.suppressInFullScreen = suppressInFullScreen
        self.avoidMacOS15WindowTilingConflict = avoidMacOS15WindowTilingConflict
        self.edgeActiveSpanStartRatio = max(0.0, min(1.0, edgeActiveSpanStartRatio))
        self.edgeActiveSpanEndRatio = max(0.0, min(1.0, edgeActiveSpanEndRatio))
        self.hotKeyCode = hotKeyCode
        self.hotKeyModifiers = hotKeyModifiers
        self.enableQuickJumpMiddleClick = enableQuickJumpMiddleClick
        self.quickJumpDoubleTapModifier = quickJumpDoubleTapModifier
        self.quickJumpCorner = quickJumpCorner
        self.quickJumpHotKeyCode = quickJumpHotKeyCode
        self.quickJumpHotKeyModifiers = quickJumpHotKeyModifiers
        self.manualGroupOverrideLockSeconds = max(5, min(3600, manualGroupOverrideLockSeconds))
        self.excludedBundleIDs = excludedBundleIDs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabledEdges = try container.decode(Set<ScreenEdge>.self, forKey: .enabledEdges)
        self.hoverDwellMilliseconds = try container.decode(Int.self, forKey: .hoverDwellMilliseconds)
        self.autoHideDelayMilliseconds = try container.decode(Int.self, forKey: .autoHideDelayMilliseconds)
        self.cornerBlindZonePt = try container.decode(Double.self, forKey: .cornerBlindZonePt)
        self.onlyOuterDisplayEdges = try container.decode(Bool.self, forKey: .onlyOuterDisplayEdges)
        self.enableDragToEdgeWake = try container.decode(Bool.self, forKey: .enableDragToEdgeWake)
        self.enableEdgeFlick = try container.decodeIfPresent(Bool.self, forKey: .enableEdgeFlick) ?? true
        self.suppressInFullScreen = try container.decodeIfPresent(Bool.self, forKey: .suppressInFullScreen) ?? false
        self.avoidMacOS15WindowTilingConflict = try container.decodeIfPresent(Bool.self, forKey: .avoidMacOS15WindowTilingConflict) ?? true
        let startRatio = try container.decodeIfPresent(Double.self, forKey: .edgeActiveSpanStartRatio) ?? 0.0
        let endRatio = try container.decodeIfPresent(Double.self, forKey: .edgeActiveSpanEndRatio) ?? 1.0
        self.edgeActiveSpanStartRatio = max(0.0, min(1.0, startRatio))
        self.edgeActiveSpanEndRatio = max(0.0, min(1.0, endRatio))
        self.hotKeyCode = try container.decodeIfPresent(UInt32.self, forKey: .hotKeyCode)
        self.hotKeyModifiers = try container.decodeIfPresent(UInt32.self, forKey: .hotKeyModifiers)
        self.enableQuickJumpMiddleClick = try container.decode(Bool.self, forKey: .enableQuickJumpMiddleClick)
        self.quickJumpDoubleTapModifier = try container.decodeIfPresent(DoubleTapModifierOption.self, forKey: .quickJumpDoubleTapModifier) ?? .none
        self.quickJumpCorner = try container.decodeIfPresent(ScreenCorner.self, forKey: .quickJumpCorner)
        if container.contains(.quickJumpHotKeyCode) {
            self.quickJumpHotKeyCode = try container.decodeIfPresent(UInt32.self, forKey: .quickJumpHotKeyCode)
            self.quickJumpHotKeyModifiers = try container.decodeIfPresent(UInt32.self, forKey: .quickJumpHotKeyModifiers)
        } else {
            // Phase 0 / Phase 1 旧配置平滑升级时自动挂载零 TCC Quick Jump 保底热键 (⌃⌥Space)
            self.quickJumpHotKeyCode = Self.defaultQuickJumpHotKeyCode
            self.quickJumpHotKeyModifiers = Self.defaultQuickJumpHotKeyModifiers
        }
        let rawLockSec = try container.decodeIfPresent(Int.self, forKey: .manualGroupOverrideLockSeconds) ?? 30
        self.manualGroupOverrideLockSeconds = max(5, min(3600, rawLockSec))
        self.excludedBundleIDs = try container.decode(Set<String>.self, forKey: .excludedBundleIDs)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabledEdges, forKey: .enabledEdges)
        try container.encode(hoverDwellMilliseconds, forKey: .hoverDwellMilliseconds)
        try container.encode(autoHideDelayMilliseconds, forKey: .autoHideDelayMilliseconds)
        try container.encode(cornerBlindZonePt, forKey: .cornerBlindZonePt)
        try container.encode(onlyOuterDisplayEdges, forKey: .onlyOuterDisplayEdges)
        try container.encode(enableDragToEdgeWake, forKey: .enableDragToEdgeWake)
        try container.encode(enableEdgeFlick, forKey: .enableEdgeFlick)
        try container.encode(suppressInFullScreen, forKey: .suppressInFullScreen)
        try container.encode(avoidMacOS15WindowTilingConflict, forKey: .avoidMacOS15WindowTilingConflict)
        try container.encode(edgeActiveSpanStartRatio, forKey: .edgeActiveSpanStartRatio)
        try container.encode(edgeActiveSpanEndRatio, forKey: .edgeActiveSpanEndRatio)
        try container.encodeIfPresent(hotKeyCode, forKey: .hotKeyCode)
        try container.encodeIfPresent(hotKeyModifiers, forKey: .hotKeyModifiers)
        try container.encode(enableQuickJumpMiddleClick, forKey: .enableQuickJumpMiddleClick)
        try container.encode(quickJumpDoubleTapModifier, forKey: .quickJumpDoubleTapModifier)
        try container.encodeIfPresent(quickJumpCorner, forKey: .quickJumpCorner)
        // 显式写入 key（即使为 null），以区分“从 Phase 1 升级缺失字段”与“用户在 Phase 2 主动关闭 Quick Jump 快捷键”
        if let quickJumpHotKeyCode {
            try container.encode(quickJumpHotKeyCode, forKey: .quickJumpHotKeyCode)
        } else {
            try container.encodeNil(forKey: .quickJumpHotKeyCode)
        }
        if let quickJumpHotKeyModifiers {
            try container.encode(quickJumpHotKeyModifiers, forKey: .quickJumpHotKeyModifiers)
        } else {
            try container.encodeNil(forKey: .quickJumpHotKeyModifiers)
        }
        try container.encode(manualGroupOverrideLockSeconds, forKey: .manualGroupOverrideLockSeconds)
        try container.encode(excludedBundleIDs, forKey: .excludedBundleIDs)
    }

    public static func makeDefault() -> TriggerConfig {
        TriggerConfig(
            quickJumpHotKeyCode: defaultQuickJumpHotKeyCode,
            quickJumpHotKeyModifiers: defaultQuickJumpHotKeyModifiers
        )
    }
}

public enum TriggerSource: String, Sendable, Codable, CaseIterable {
    case edgeHover
    case edgeFlick
    case dragToEdgeWake
    case globalHotKey
    case quickJumpRadial
    case statusBarClick

    public var displayLabel: String {
        switch self {
        case .edgeHover: L10n.tr("边缘悬停", "Edge Hover")
        case .edgeFlick: L10n.tr("边缘轻扫", "Edge Flick")
        case .dragToEdgeWake: L10n.tr("拖拽触边唤醒", "Drag-to-Edge")
        case .globalHotKey: L10n.tr("全局快捷键", "Global Hotkey")
        case .quickJumpRadial: "Quick Jump"
        case .statusBarClick: L10n.tr("菜单栏点击", "Menu Bar")
        }
    }
}

/// Phase 3 F-21：面板右键与快捷栏触发的本地离线创作者工具动作枚举（零云端请求）。
public enum CreatorToolQuickAction: String, Codable, Sendable, Equatable, CaseIterable {
    case recognizeOCR
    case convertImageWebP80
    case convertImageJPEG80
    case convertImageHEIC82
    case convertImagePNGLossless
    case resizeImageMax1920JPEG
    case stripImageMetadata
    case extractAudioM4A
    case convertVideoToGIF
    case compressVideoH2641080p
    case compressVideoHEVC720p
    case inspectMediaMetadata

    public var displayTitle: String {
        switch self {
        case .recognizeOCR:
            L10n.tr("提取图中文字 (本地 OCR 并复制)", "Extract Text (Local OCR & Copy)")
        case .convertImageWebP80:
            L10n.tr("转为 WebP (80% 质量)", "Convert to WebP (80% Quality)")
        case .convertImageJPEG80:
            L10n.tr("转为 JPEG (80% 兼容导出)", "Convert to JPEG (80% Compatible)")
        case .convertImageHEIC82:
            L10n.tr("转为 HEIC (高效体积)", "Convert to HEIC (High Efficiency)")
        case .convertImagePNGLossless:
            L10n.tr("转为 PNG (无损)", "Convert to PNG (Lossless)")
        case .resizeImageMax1920JPEG:
            L10n.tr("压缩至长边 1920px (JPEG)", "Resize to Max 1920px (JPEG)")
        case .stripImageMetadata:
            L10n.tr("去除 EXIF / GPS 隐私元数据", "Strip EXIF / GPS Privacy Metadata")
        case .extractAudioM4A:
            L10n.tr("提取纯音频 (.m4a)", "Extract Audio Only (.m4a)")
        case .convertVideoToGIF:
            L10n.tr("视频转轻量 GIF 动图 (.gif)", "Video to Lightweight GIF (.gif)")
        case .compressVideoH2641080p:
            L10n.tr("压缩视频 H.264 1080p 分享版 (.mp4)", "Compress Video H.264 1080p (.mp4)")
        case .compressVideoHEVC720p:
            L10n.tr("压缩视频 HEVC 720p 轻量版 (.mp4)", "Compress Video HEVC 720p (.mp4)")
        case .inspectMediaMetadata:
            L10n.tr("查看并复制编解码元数据卡片", "Inspect & Copy Codec Metadata Card")
        }
    }
}

/// Phase 3 F-21：面板内非模态可选择/可复制的 OCR 文本或音视频元数据检视卡片载体。
public struct CreatorToolInspectorPayload: Sendable, Equatable {
    public let title: String
    public let subtitle: String
    public let contentText: String
    public let sourceURL: URL

    public init(title: String, subtitle: String, contentText: String, sourceURL: URL) {
        self.title = title
        self.subtitle = subtitle
        self.contentText = contentText
        self.sourceURL = sourceURL
    }
}

public struct TriggerEvent: Sendable, Equatable {
    public let source: TriggerSource
    public let edge: ScreenEdge?
    public let screenDisplayID: UInt32
    public let appKitCursorPoint: CGPoint
    public let timestamp: ContinuousClock.Instant

    public init(
        source: TriggerSource,
        edge: ScreenEdge?,
        screenDisplayID: UInt32,
        appKitCursorPoint: CGPoint,
        timestamp: ContinuousClock.Instant = .now
    ) {
        self.source = source
        self.edge = edge
        self.screenDisplayID = screenDisplayID
        self.appKitCursorPoint = appKitCursorPoint
        self.timestamp = timestamp
    }

    public static func == (lhs: TriggerEvent, rhs: TriggerEvent) -> Bool {
        lhs.source == rhs.source
            && lhs.edge == rhs.edge
            && lhs.screenDisplayID == rhs.screenDisplayID
            && lhs.appKitCursorPoint.x == rhs.appKitCursorPoint.x
            && lhs.appKitCursorPoint.y == rhs.appKitCursorPoint.y
            && lhs.timestamp == rhs.timestamp
    }
}

public enum PrivacyLogRedactor {
    /// 生成路径单向 SHA-256 前 8 位十六进制摘要，用于公开日志关联而绝不泄露用户目录路径。
    public static func directoryDigest(for url: URL) -> String {
        let normalized = url.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
