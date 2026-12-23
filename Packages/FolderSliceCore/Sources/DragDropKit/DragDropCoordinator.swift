import AppKit
import Darwin
import FileIndexEngine
import Foundation
import ImageIO
import os
import StorageSettingsKit
import UniformTypeIdentifiers

/// Phase 5 F-31：从 macOS 系统服务（`NSServices`）瞬态 IPC 剪贴板同步提取的不可变负载快照，避免 `@objc` 选择子返回后跨异步 `Task` 访问已失效的服务剪贴板。
public enum ExtractedSystemServicePayload: Sendable, Equatable {
    case fileURLs([URL])
    case inMemoryImage(Data)
    case inMemoryText(String)
}

/// Phase 5 F-30：剪贴板内容分层探测结果（严格优先识别本地文件 URL，防止将 Finder 文件复制附带的图标位图误判为截图）。
public enum ClipboardScratchpadInspection: Sendable, Equatable {
    case copiedFiles([URL])
    case inMemoryImage(pixelWidth: Int, pixelHeight: Int)
    case inMemoryText(characterCount: Int)
    case empty
}

public enum DropFileAction: String, Sendable, Codable, Equatable {
    case move
    case copy
}

public struct DropOperationPlan: Sendable, Equatable {
    public let sourceURLs: [URL]
    public let destinationFolder: URL
    public let isCrossVolume: Bool
    public let resolvedAction: DropFileAction
    public let conflictingNames: [String]

    public init(
        sourceURLs: [URL],
        destinationFolder: URL,
        isCrossVolume: Bool,
        resolvedAction: DropFileAction,
        conflictingNames: [String]
    ) {
        self.sourceURLs = sourceURLs
        self.destinationFolder = destinationFolder
        self.isCrossVolume = isCrossVolume
        self.resolvedAction = resolvedAction
        self.conflictingNames = conflictingNames
    }
}

public enum DragDropError: Error, Sendable, Equatable {
    case destinationNotWritable(URL)
    case crossVolumeMoveDisallowed
    case trashOperationFailed(URL, String)
    case promiseMaterializationFailed(URL, String)
    case invalidFileName(String)
    case renameTargetAlreadyExists(URL)
    case userCancelled
}

@MainActor
public protocol DragDropCoordinating: AnyObject {
    func beginDrag(nodes: [FileNode], from view: NSView, event: NSEvent)
    func evaluateDrop(urls: [URL], into folder: URL, modifiers: NSEvent.ModifierFlags) -> DropOperationPlan
    func commitDrop(plan: DropOperationPlan, policy: ConflictResolutionPolicy) async throws -> [URL]
    func moveToTrash(urls: [URL]) async throws
}

/// iCloud 占位文件命名与按需实体化辅助器（Phase 2 F-20）。
public enum ICloudPlaceholderResolver {
    /// 将 `.MyVideo.mov.icloud` 还原为真实文件名 `MyVideo.mov`。
    public static func logicalFileName(for url: URL) -> String {
        let raw = url.lastPathComponent
        if raw.hasPrefix(".") && raw.lowercased().hasSuffix(".icloud") && raw.count > 8 {
            return String(raw.dropFirst().dropLast(".icloud".count))
        }
        return raw
    }

    public static func logicalMaterializedURL(for placeholderURL: URL) -> URL {
        let standardized = placeholderURL.standardizedFileURL
        let logicalName = logicalFileName(for: standardized)
        if logicalName == standardized.lastPathComponent {
            return standardized
        }
        return standardized.deletingLastPathComponent().appendingPathComponent(logicalName)
    }

    public static func resolvedContentTypeIdentifier(for node: FileNode) -> String {
        let logicalName = logicalFileName(for: node.url)
        let ext = (logicalName as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
            return utType.identifier
        }
        if node.contentTypeIdentifier != UTType.data.identifier && !node.contentTypeIdentifier.isEmpty {
            return node.contentTypeIdentifier
        }
        return UTType.data.identifier
    }

    public static func defaultLiveMaterializer(sourceURL: URL) async throws -> URL {
        let fm = FileManager.default
        let targetURL = logicalMaterializedURL(for: sourceURL)
        try fm.startDownloadingUbiquitousItem(at: sourceURL)

        let deadline = ContinuousClock.now + .seconds(45)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if fm.fileExists(atPath: targetURL.path) {
                var st = Darwin.stat()
                let isStillDataless = (Darwin.lstat(targetURL.path, &st) == 0) && ((st.st_flags & UInt32(SF_DATALESS)) != 0)
                let dlStatus = (try? targetURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
                if !isStillDataless && dlStatus != .notDownloaded {
                    return targetURL
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw DragDropError.promiseMaterializationFailed(sourceURL, "Timed out waiting for iCloud materialization")
    }
}

/// 仅针对未本地化 iCloud 占位文件启用的按需异步 Promise 提供器（架构不变式 C 第二优先级）。
public final class SliceFilePromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    public let sourceNode: FileNode
    public let logicalFileName: String

    public init(
        fileType: String,
        delegate: any NSFilePromiseProviderDelegate,
        sourceNode: FileNode
    ) {
        self.sourceNode = sourceNode
        self.logicalFileName = ICloudPlaceholderResolver.logicalFileName(for: sourceNode.url)
        super.init()
        self.fileType = fileType
        self.delegate = delegate
    }
}

private struct PromiseCompletionBox: @unchecked Sendable {
    let finish: (Error?) -> Void
}

final class SliceFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let operationQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.folderslice.app.filepromise"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 2
        return q
    }()

    private let activeTasksLock = OSAllocatedUnfairLock<[UUID: Task<Void, Never>]>(initialState: [:])
    private let materializer: @Sendable (URL) async throws -> URL

    init(materializer: @escaping @Sendable (URL) async throws -> URL) {
        self.materializer = materializer
        super.init()
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType _: String) -> String {
        if let sliceProvider = filePromiseProvider as? SliceFilePromiseProvider {
            return sliceProvider.logicalFileName
        }
        return "FolderSliceItem"
    }

    nonisolated func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue {
        operationQueue
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo destinationURL: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let sliceProvider = filePromiseProvider as? SliceFilePromiseProvider else {
            completionHandler(DragDropError.userCancelled)
            return
        }
        let taskID = UUID()
        let sourceURL = sliceProvider.sourceNode.url
        let mat = materializer
        let tasksLock = activeTasksLock
        let box = PromiseCompletionBox(finish: completionHandler)

        let task = Task.detached(priority: .userInitiated) {
            defer {
                _ = tasksLock.withLock { state in
                    state.removeValue(forKey: taskID)
                }
            }
            do {
                let localSourceURL = try await mat(sourceURL)
                try Task.checkCancellation()
                let parentDir = destinationURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.copyItem(at: localSourceURL, to: destinationURL)
                box.finish(nil)
            } catch {
                box.finish(error)
            }
        }

        tasksLock.withLock { state in
            state[taskID] = task
        }
    }

    nonisolated func fulfillPromiseDirectly(sourceURL: URL, to destinationURL: URL) async throws {
        let localSourceURL = try await materializer(sourceURL)
        try Task.checkCancellation()
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.copyItem(at: localSourceURL, to: destinationURL)
    }

    func cancelAllPendingPromises() {
        let tasks = activeTasksLock.withLock { state -> [Task<Void, Never>] in
            let current = Array(state.values)
            state.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    var activePendingPromiseCount: Int {
        activeTasksLock.withLock { $0.count }
    }
}

/// 悬停弹簧加载文件夹状态机（Phase 2 F-20 / TC-DRAG-08：默认 600ms 自动展开子目录，支持 Space 立即加速与包体保护）。
@MainActor
public final class SpringLoadedFolderController {
    public var delayMilliseconds: Int
    private let sleeper: @Sendable (Int) async -> Void

    public private(set) var armedFolderNodeID: String?
    public private(set) var armedFolderURL: URL?
    public private(set) var sessionOriginDirectoryURL: URL?
    public private(set) var springLoadStepCount: Int = 0

    public var onArmedFolderChanged: ((String?) -> Void)?
    public var onSpringLoadEnterFolder: ((URL) -> Void)?

    private var dwellTask: Task<Void, Never>?

    public init(
        delayMilliseconds: Int = 600,
        sleeper: @escaping @Sendable (Int) async -> Void = { ms in
            try? await Task.sleep(for: .milliseconds(ms))
        }
    ) {
        self.delayMilliseconds = max(150, delayMilliseconds)
        self.sleeper = sleeper
    }

    @discardableResult
    public func armHover(
        targetNode: FileNode,
        draggedURLs: [URL],
        currentDirectoryURL: URL?
    ) -> Bool {
        // 严禁将 .fcpbundle / .app / .xcodeproj 等原子封装包当作普通文件夹弹簧展开（TC-PREV-13）
        guard targetNode.isDirectory, !targetNode.isPackage, !targetNode.isBrokenLink else {
            cancelHover()
            return false
        }

        let targetStandardized = targetNode.url.standardizedFileURL
        let targetPath = targetStandardized.path
        for rawDragged in draggedURLs {
            let src = rawDragged.standardizedFileURL
            let srcPath = src.path
            let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
            if targetPath == srcPath || targetPath.hasPrefix(srcPrefix) {
                cancelHover()
                return false
            }
        }

        if armedFolderNodeID == targetNode.id, dwellTask != nil {
            return true
        }

        cancelHover()
        if sessionOriginDirectoryURL == nil {
            sessionOriginDirectoryURL = currentDirectoryURL?.standardizedFileURL
        }

        armedFolderNodeID = targetNode.id
        armedFolderURL = targetStandardized
        onArmedFolderChanged?(targetNode.id)

        let waitMs = max(150, delayMilliseconds)
        let sleepFn = sleeper
        dwellTask = Task { @MainActor [weak self] in
            await sleepFn(waitMs)
            guard let self, !Task.isCancelled, let destURL = self.armedFolderURL else { return }
            self.commitSpringLoadTransition(to: destURL)
        }
        return true
    }

    /// 拖拽悬停在文件夹上按一次 Space 键立即加速进入子层级（01-product-and-ux.md §3.6）。
    @discardableResult
    public func accelerateImmediately() -> Bool {
        guard let destURL = armedFolderURL else { return false }
        dwellTask?.cancel()
        dwellTask = nil
        commitSpringLoadTransition(to: destURL)
        return true
    }

    public func cancelHover() {
        dwellTask?.cancel()
        dwellTask = nil
        let hadArmed = (armedFolderNodeID != nil)
        armedFolderNodeID = nil
        armedFolderURL = nil
        if hadArmed {
            onArmedFolderChanged?(nil)
        }
    }

    /// 结束整轮拖入会话；若未落盘取消（ESC / 移出面板）且此前已发生过弹簧深入，返回起始目录供可选回退。
    @discardableResult
    public func endSession(didCommitDrop: Bool) -> URL? {
        cancelHover()
        let origin = (!didCommitDrop && springLoadStepCount > 0) ? sessionOriginDirectoryURL : nil
        sessionOriginDirectoryURL = nil
        springLoadStepCount = 0
        return origin
    }

    private func commitSpringLoadTransition(to folderURL: URL) {
        dwellTask = nil
        armedFolderNodeID = nil
        armedFolderURL = nil
        springLoadStepCount += 1
        onArmedFolderChanged?(nil)
        onSpringLoadEnterFolder?(folderURL)
    }
}

/// 架构不变式 C：强制使用 AppKit NSDraggingSource.beginDraggingSession（严禁使用 SwiftUI .onDrag），
/// 本地文件优先写入 public.file-url，未下载 iCloud 占位按需挂接 NSFilePromiseProvider，
/// 并统一采用 FileManager.default.trashItem 防静默覆盖与安全删除。
@MainActor
public final class DragDropCoordinator: NSObject, DragDropCoordinating, NSDraggingSource {
    public private(set) var isDraggingSessionActive: Bool = false
    public var onDraggingSessionActiveChanged: ((Bool) -> Void)?
    public let springLoadedController: SpringLoadedFolderController

    private let promiseDelegate: SliceFilePromiseDelegate

    public init(
        springLoadedController: SpringLoadedFolderController? = nil,
        iCloudMaterializer: @escaping @Sendable (URL) async throws -> URL = ICloudPlaceholderResolver.defaultLiveMaterializer
    ) {
        self.springLoadedController = springLoadedController ?? SpringLoadedFolderController()
        self.promiseDelegate = SliceFilePromiseDelegate(materializer: iCloudMaterializer)
        super.init()
    }

    public override convenience init() {
        self.init(
            springLoadedController: nil,
            iCloudMaterializer: ICloudPlaceholderResolver.defaultLiveMaterializer
        )
    }

    public func draggingSession(
        _: NSDraggingSession,
        willBeginAt _: NSPoint
    ) {
        isDraggingSessionActive = true
        onDraggingSessionActiveChanged?(true)
    }

    public func draggingSession(
        _: NSDraggingSession,
        endedAt _: NSPoint,
        operation: NSDragOperation
    ) {
        if operation == [] {
            // 用户按 ESC 取消拖拽或目标应用拒收时，立即中止未完成的 iCloud Promise 按需下载
            promiseDelegate.cancelAllPendingPromises()
        }
        isDraggingSessionActive = false
        onDraggingSessionActiveChanged?(false)
    }

    public func draggingSession(
        _: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .move, .link]
        case .withinApplication:
            return [.copy, .move, .link]
        @unknown default:
            return [.copy, .link]
        }
    }

    /// 协商非破坏性引用型投放动作（如「拖入置顶栏」或「空面板拖入文件夹挂载书签」）：
    /// 优先返回 `.link`，若外部拖放源仅声明 `.copy` / `.generic` / `.move`（如只读卷、浏览器下载项或第三方应用）则自动回退兼容动作，避免因掩码不相交被 AppKit 拒收。
    public nonisolated static func negotiateBookmarkOrPinDropOperation(
        sourceMask: NSDragOperation
    ) -> NSDragOperation {
        if sourceMask.contains(.link) {
            return .link
        }
        if sourceMask.contains(.copy) {
            return .copy
        }
        if sourceMask.contains(.generic) {
            return .generic
        }
        if sourceMask.contains(.move) {
            return .move
        }
        return []
    }

    /// 按架构不变式 C 生成剪贴板写入器列表：
    /// 1. 已在本地实体化的文件/文件夹/包 -> 直接使用 NSURL (public.file-url)
    /// 2. 未下载的 iCloud 云端占位文件 -> 使用 SliceFilePromiseProvider (NSFilePromiseProvider) 按需异步落地
    /// 3. 损坏符号链接 -> 自动剔除
    public func makePasteboardWriters(for nodes: [FileNode]) -> [(node: FileNode, writer: any NSPasteboardWriting)] {
        nodes.compactMap { node in
            if node.isBrokenLink {
                return nil
            }
            if node.isLocalMaterialized {
                return (node, node.url as NSURL)
            }
            if node.isICloudDataless {
                let fileType = ICloudPlaceholderResolver.resolvedContentTypeIdentifier(for: node)
                let provider = SliceFilePromiseProvider(
                    fileType: fileType,
                    delegate: promiseDelegate,
                    sourceNode: node
                )
                return (node, provider)
            }
            return nil
        }
    }

    public func fulfillPromiseForTesting(_ provider: SliceFilePromiseProvider, to destinationURL: URL) async throws {
        let sourceURL = provider.sourceNode.url
        try await promiseDelegate.fulfillPromiseDirectly(sourceURL: sourceURL, to: destinationURL)
    }

    public func cancelAllPendingPromises() {
        promiseDelegate.cancelAllPendingPromises()
    }

    public var activePendingPromiseCount: Int {
        promiseDelegate.activePendingPromiseCount
    }

    public func beginDrag(nodes: [FileNode], from view: NSView, event: NSEvent) {
        let prepared = makePasteboardWriters(for: nodes)
        guard !prepared.isEmpty else { return }

        let totalCount = prepared.count
        let hasValidBounds = view.bounds.width > 1 && view.bounds.height > 1
        let localAnchor = hasValidBounds ? view.convert(event.locationInWindow, from: nil) : .zero
        let draggingItems: [NSDraggingItem] = prepared.enumerated().map { index, entry in
            let item = NSDraggingItem(pasteboardWriter: entry.writer)
            let baseIcon = entry.node.isICloudDataless
                ? (NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: entry.node.name)
                    ?? NSWorkspace.shared.icon(forFile: entry.node.url.path))
                : NSWorkspace.shared.icon(forFile: entry.node.url.path)
            let dragImage: NSImage
            if index == 0 && totalCount > 1 {
                dragImage = Self.composeBadgedDragPreview(icon: baseIcon, count: totalCount)
            } else {
                let copy = (baseIcon.copy() as? NSImage) ?? baseIcon
                copy.size = NSSize(width: 36, height: 36)
                dragImage = copy
            }
            let offset = CGFloat(min(index, 4)) * 4.0
            let originX = hasValidBounds ? (localAnchor.x - dragImage.size.width / 2 + offset) : offset
            let originY = hasValidBounds ? (localAnchor.y - dragImage.size.height / 2 + offset) : offset
            let frame = NSRect(x: originX, y: originY, width: dragImage.size.width, height: dragImage.size.height)
            item.setDraggingFrame(frame, contents: dragImage)
            return item
        }

        let session = view.beginDraggingSession(with: draggingItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .pile
    }

    /// 校验外部（或面板内部）拖拽文件列表是否可合法投递至目标目录：
    /// 1. 严禁将文件夹拖入其自身或其任何后代子目录（防目录树无限嵌套环）；
    /// 2. 屏蔽将当前目录内文件原地拖回同一父目录背景的空操作（避免面板内部起拖时误点亮整个面板蓝色拖入框）。
    public func canAcceptDrop(
        urls: [URL],
        into folder: URL
    ) -> Bool {
        guard !urls.isEmpty else { return false }
        let fileManager = FileManager.default
        let standardizedDest = folder.standardizedFileURL
        guard fileManager.isWritableFile(atPath: standardizedDest.path) else {
            return false
        }
        let destPath = standardizedDest.path

        for rawURL in urls {
            let src = rawURL.standardizedFileURL
            let srcPath = src.path
            let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
            if destPath == srcPath || destPath.hasPrefix(srcPrefix) {
                return false
            }
        }

        let allAlreadyImmediateChildren = urls.allSatisfy { rawURL in
            rawURL.standardizedFileURL.deletingLastPathComponent().standardizedFileURL == standardizedDest
        }
        if allAlreadyImmediateChildren {
            return false
        }

        return true
    }

    public func evaluateDrop(
        urls: [URL],
        into folder: URL,
        modifiers: NSEvent.ModifierFlags
    ) -> DropOperationPlan {
        let fileManager = FileManager.default
        let standardizedDest = folder.standardizedFileURL
        let destVolume = try? standardizedDest.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject

        let allSameVolume: Bool = !urls.isEmpty && urls.allSatisfy { srcURL in
            let srcVol = try? srcURL.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
            guard let srcVol, let destVolume else { return false }
            return srcVol.isEqual(destVolume)
        }

        let canRemoveAllSources: Bool = !urls.isEmpty && urls.allSatisfy { srcURL in
            let srcParent = srcURL.standardizedFileURL.deletingLastPathComponent()
            return fileManager.isWritableFile(atPath: srcParent.path)
        }

        let isCrossVolume = !allSameVolume
        let resolvedAction: DropFileAction
        if modifiers.contains(.option) {
            resolvedAction = .copy
        } else if modifiers.contains(.command) {
            // 仅在有权限移除源文件时 ⌘ 强制移动才生效，只读卷（如 .dmg）自动安全降级为复制
            resolvedAction = canRemoveAllSources ? .move : .copy
        } else {
            resolvedAction = (isCrossVolume || !canRemoveAllSources) ? .copy : .move
        }

        var seenBatchNamesLower = Set<String>()
        var conflictOrdered: [String] = []
        var conflictRecordedLower = Set<String>()

        for srcURL in urls {
            let standardizedSrc = srcURL.standardizedFileURL
            let name = standardizedSrc.lastPathComponent
            let lowerName = name.lowercased()
            let target = standardizedDest.appendingPathComponent(name)

            let collidesWithDisk = (target.standardizedFileURL != standardizedSrc) && fileManager.fileExists(atPath: target.path)
            let collidesWithinBatch = !seenBatchNamesLower.insert(lowerName).inserted

            if (collidesWithDisk || collidesWithinBatch), conflictRecordedLower.insert(lowerName).inserted {
                conflictOrdered.append(name)
            }
        }

        return DropOperationPlan(
            sourceURLs: urls,
            destinationFolder: standardizedDest,
            isCrossVolume: isCrossVolume,
            resolvedAction: resolvedAction,
            conflictingNames: conflictOrdered
        )
    }

    /// 诊断与单元测试探针：记录最近一次 `commitDrop` 实际执行磁盘 I/O 时是否位于主线程（实例级可选探针初始为 `nil`，彻底消除跨 Suite 静态共享与默认 `false` 假阳性）。
    private let instanceCommitThreadLock = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    public nonisolated var lastCommitDropThreadWasMain: Bool? {
        instanceCommitThreadLock.withLock { $0 }
    }

    private nonisolated static let lastCommitOnMainThreadLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    public nonisolated static var lastCommitDropExecutedOnMainThread: Bool {
        lastCommitOnMainThreadLock.withLock { $0 }
    }

    public func commitDrop(
        plan: DropOperationPlan,
        policy: ConflictResolutionPolicy
    ) async throws -> [URL] {
        let probeLock = instanceCommitThreadLock
        return try await Task.detached(priority: .userInitiated) {
            try Self.performCommitDropOffMainActor(plan: plan, policy: policy, instanceProbeLock: probeLock)
        }.value
    }

    private nonisolated static func performCommitDropOffMainActor(
        plan: DropOperationPlan,
        policy: ConflictResolutionPolicy,
        instanceProbeLock: OSAllocatedUnfairLock<Bool?>
    ) throws -> [URL] {
        let onMain = (pthread_main_np() != 0)
        instanceProbeLock.withLock { $0 = onMain }
        lastCommitOnMainThreadLock.withLock { $0 = onMain }

        let fileManager = FileManager()
        guard fileManager.isWritableFile(atPath: plan.destinationFolder.path) else {
            throw DragDropError.destinationNotWritable(plan.destinationFolder)
        }

        if !plan.conflictingNames.isEmpty && policy == .ask {
            throw DragDropError.userCancelled
        }

        var producedURLs: [URL] = []
        let destPath = plan.destinationFolder.standardizedFileURL.path
        for sourceURL in plan.sourceURLs {
            try Task.checkCancellation()
            let standardizedSource = sourceURL.standardizedFileURL
            let srcPath = standardizedSource.path
            let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
            if destPath == srcPath || destPath.hasPrefix(srcPrefix) {
                throw DragDropError.invalidFileName(standardizedSource.lastPathComponent)
            }
            var targetURL = plan.destinationFolder.appendingPathComponent(standardizedSource.lastPathComponent)

            if targetURL.standardizedFileURL == standardizedSource {
                producedURLs.append(targetURL)
                continue
            }

            if fileManager.fileExists(atPath: targetURL.path) {
                switch policy {
                case .skip:
                    continue
                case .keepBoth:
                    targetURL = Self.uniqueNonCollidingURL(for: targetURL, fileManager: fileManager)
                case .trashAndReplace:
                    do {
                        try fileManager.trashItem(at: targetURL, resultingItemURL: nil)
                    } catch {
                        throw DragDropError.trashOperationFailed(targetURL, error.localizedDescription)
                    }
                case .ask:
                    throw DragDropError.userCancelled
                }
            }

            switch plan.resolvedAction {
            case .copy:
                try fileManager.copyItem(at: standardizedSource, to: targetURL)
            case .move:
                try fileManager.moveItem(at: standardizedSource, to: targetURL)
            }
            producedURLs.append(targetURL)
        }

        return producedURLs
    }

    public func moveToTrash(urls: [URL]) async throws {
        try await Task.detached(priority: .userInitiated) {
            try Self.performMoveToTrashOffMainActor(urls: urls)
        }.value
    }

    private nonisolated static func performMoveToTrashOffMainActor(urls: [URL]) throws {
        let fileManager = FileManager()
        for url in urls {
            try Task.checkCancellation()
            do {
                try fileManager.trashItem(at: url, resultingItemURL: nil)
            } catch {
                throw DragDropError.trashOperationFailed(url, error.localizedDescription)
            }
        }
    }

    public func createNewFolder(
        in parentFolder: URL,
        baseName: String = L10n.tr("新建文件夹", "New Folder")
    ) throws -> URL {
        let fileManager = FileManager.default
        let standardizedParent = parentFolder.standardizedFileURL
        guard fileManager.isWritableFile(atPath: standardizedParent.path) else {
            throw DragDropError.destinationNotWritable(standardizedParent)
        }
        let cleanBase = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = cleanBase.isEmpty ? L10n.tr("新建文件夹", "New Folder") : cleanBase
        var targetURL = standardizedParent.appendingPathComponent(effectiveBase, isDirectory: true)
        if fileManager.fileExists(atPath: targetURL.path) {
            targetURL = Self.uniqueNonCollidingURL(for: targetURL, fileManager: fileManager)
        }
        try fileManager.createDirectory(at: targetURL, withIntermediateDirectories: false)
        return targetURL.standardizedFileURL
    }

    public func renameItem(at sourceURL: URL, to proposedName: String) throws -> URL {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains(":")
        else {
            throw DragDropError.invalidFileName(proposedName)
        }

        let standardizedSource = sourceURL.standardizedFileURL
        let parentDir = standardizedSource.deletingLastPathComponent()
        let fileManager = FileManager.default
        guard fileManager.isWritableFile(atPath: parentDir.path) else {
            throw DragDropError.destinationNotWritable(parentDir)
        }

        let targetURL = parentDir.appendingPathComponent(trimmed).standardizedFileURL
        if targetURL == standardizedSource {
            return standardizedSource
        }

        // 区分仅大小写变更（APFS 默认大小写不敏感但保留大小写）与真实同名文件冲突
        let isCaseOnlyRename = (targetURL.path.lowercased() == standardizedSource.path.lowercased())
        if !isCaseOnlyRename && fileManager.fileExists(atPath: targetURL.path) {
            throw DragDropError.renameTargetAlreadyExists(targetURL)
        }

        try fileManager.moveItem(at: standardizedSource, to: targetURL)
        return targetURL
    }

    // MARK: - Phase 4 F-26: In-Place Duplicate (⌘D), Finder Color Tags Read/Write & Native File Clipboard (⌘C / ⌘V / ⌥⌘V)

    /// 在原文件所在目录创建不冲突副本（`⌘D`），支持单文件、多文件、文件夹及 Package 包。
    public func duplicateItems(at urls: [URL]) throws -> [URL] {
        try Self.performDuplicateItems(at: urls, checkCancellation: false)
    }

    /// 在后台脱离 `@MainActor` 执行文件/目录深拷贝创建副本，防止大体积视频或多文件目录阻塞主线程 UI 与动画。
    public nonisolated func duplicateItemsAsync(at urls: [URL]) async throws -> [URL] {
        try await Task.detached(priority: .userInitiated) {
            try Self.performDuplicateItems(at: urls, checkCancellation: true)
        }.value
    }

    private nonisolated static func performDuplicateItems(
        at urls: [URL],
        checkCancellation: Bool
    ) throws -> [URL] {
        let fileManager = FileManager.default
        var duplicatedURLs: [URL] = []
        for rawURL in urls {
            if checkCancellation {
                try Task.checkCancellation()
            }
            let source = rawURL.standardizedFileURL
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let parentDir = source.deletingLastPathComponent()
            guard fileManager.isWritableFile(atPath: parentDir.path) else {
                throw DragDropError.destinationNotWritable(parentDir)
            }
            let targetURL = Self.uniqueNonCollidingURL(for: source, fileManager: fileManager)
            try fileManager.copyItem(at: source, to: targetURL)
            duplicatedURLs.append(targetURL.standardizedFileURL)
        }
        return duplicatedURLs
    }

    /// 从磁盘实时读取单个本地 URL 的完整原始 Finder 标签字符串列表（主动清理传入 URL 的底层 `NSURL` 资源缓存，杜绝跨引用旧缓存误读）。
    public nonisolated static func readAllFinderTagNames(at url: URL) -> [String] {
        (url as NSURL).removeCachedResourceValue(forKey: .tagNamesKey)
        let freshNSURL = NSURL(fileURLWithPath: url.standardizedFileURL.path)
        freshNSURL.removeCachedResourceValue(forKey: .tagNamesKey)
        var rawObj: AnyObject?
        _ = try? freshNSURL.getResourceValue(&rawObj, forKey: .tagNamesKey)
        return (rawObj as? [String]) ?? []
    }

    /// 读取单个本地 URL 当前的 Finder 颜色标签列表（与 Finder `NSURLTagNamesKey` 实时同步）。
    public nonisolated static func readFinderTagColors(at url: URL) -> [FinderTagColor] {
        let names = readAllFinderTagNames(at: url)
        guard !names.isEmpty else { return [] }
        var result: [FinderTagColor] = []
        for name in names {
            if let recognized = FinderTagColor.recognizedColor(fromRawTagName: name),
               !result.contains(recognized)
            {
                result.append(recognized)
            }
        }
        return result
    }

    /// 切换一组文件/文件夹的 Finder 颜色标签（若全量已含该色标则移除，否则补齐；完整保留用户自定义非颜色文字标签）。
    /// 返回 `true` 表示本次为添加标签，`false` 表示本次为移除标签。
    @discardableResult
    public func toggleFinderTagColor(_ color: FinderTagColor, on urls: [URL]) throws -> Bool {
        let validURLs = urls.filter { FileManager.default.fileExists(atPath: $0.standardizedFileURL.path) }
        guard !validURLs.isEmpty else { return false }

        let allAlreadyHaveColor = validURLs.allSatisfy { Self.readFinderTagColors(at: $0).contains(color) }
        let shouldAdd = !allAlreadyHaveColor

        for rawURL in validURLs {
            let existingTags = Self.readAllFinderTagNames(at: rawURL)

            var updatedTags: [String] = []
            var didIncludeTargetColor = false
            for tag in existingTags {
                if let recognized = FinderTagColor.recognizedColor(fromRawTagName: tag) {
                    if recognized == color {
                        if shouldAdd && !didIncludeTargetColor {
                            updatedTags.append(tag)
                            didIncludeTargetColor = true
                        }
                        // 若 !shouldAdd 则跳过以移除该颜色
                    } else {
                        updatedTags.append(tag)
                    }
                } else {
                    // 保留自定义非颜色 Finder 标签
                    updatedTags.append(tag)
                }
            }
            if shouldAdd && !didIncludeTargetColor {
                updatedTags.append(color.canonicalFinderTagName)
            }

            let freshNSURL = NSURL(fileURLWithPath: rawURL.standardizedFileURL.path)
            try freshNSURL.setResourceValue(updatedTags as NSArray, forKey: .tagNamesKey)
            freshNSURL.removeCachedResourceValue(forKey: .tagNamesKey)
            (rawURL as NSURL).removeCachedResourceValue(forKey: .tagNamesKey)
        }
        return shouldAdd
    }

    /// 清除一组文件/文件夹上的全部 7 种标准颜色标签（保留用户自定义非颜色文字标签）。
    public func clearFinderTagColors(on urls: [URL]) throws {
        let validURLs = urls.filter { FileManager.default.fileExists(atPath: $0.standardizedFileURL.path) }
        for rawURL in validURLs {
            let existingTags = Self.readAllFinderTagNames(at: rawURL)
            let customOnly = existingTags.filter { FinderTagColor.recognizedColor(fromRawTagName: $0) == nil }
            let freshNSURL = NSURL(fileURLWithPath: rawURL.standardizedFileURL.path)
            try freshNSURL.setResourceValue(customOnly as NSArray, forKey: .tagNamesKey)
            freshNSURL.removeCachedResourceValue(forKey: .tagNamesKey)
            (rawURL as NSURL).removeCachedResourceValue(forKey: .tagNamesKey)
        }
    }

    /// 将本地实体文件 URL 写入剪贴板（`public.file-url`），可直接跨应用粘贴至 Finder / 微信 / Slack / Keynote 或在面板其他目录粘贴。
    @discardableResult
    public func copyFileURLs(_ urls: [URL], to pasteboard: NSPasteboard = .general) -> Int {
        var seen = Set<String>()
        var nsURLs: [NSURL] = []
        for rawURL in urls {
            let standardized = rawURL.standardizedFileURL
            guard FileManager.default.fileExists(atPath: standardized.path),
                  seen.insert(standardized.path).inserted
            else {
                continue
            }
            nsURLs.append(standardized as NSURL)
        }
        guard !nsURLs.isEmpty else { return 0 }
        pasteboard.clearContents()
        let ok = pasteboard.writeObjects(nsURLs)
        return ok ? nsURLs.count : 0
    }

    /// 从剪贴板读取有效的本地文件 URL 列表（供 `⌘V` 粘贴副本与 `⌥⌘V` 移动项目使用）。
    public func readFileURLs(from pasteboard: NSPasteboard = .general) -> [URL] {
        let classes: [AnyClass] = [NSURL.self]
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let rawURLs = pasteboard.readObjects(forClasses: classes, options: options) as? [URL] else {
            return []
        }
        var seen = Set<String>()
        var valid: [URL] = []
        for raw in rawURLs {
            let standardized = raw.standardizedFileURL
            if FileManager.default.fileExists(atPath: standardized.path),
               seen.insert(standardized.path).inserted
            {
                valid.append(standardized)
            }
        }
        return valid
    }

    // MARK: - Phase 5 F-30: Clipboard Scratchpad Inspection & Payload Extraction

    /// 分层探测当前剪贴板负载：
    /// 1. 若存在有效本地文件 URL（`public.file-url`），返回 `.copiedFiles`（避免将 Finder 附带的文件图标 TIFF 误识别为截图）；
    /// 2. 否则若存在内存位图（如 `⌘⌃⇧4` 截图、Safari/Preview/Figma 复制的图片），仅解析头部返回像素尺寸 `.inMemoryImage`；
    /// 3. 否则若存在非空纯文本片段，返回 `.inMemoryText`；
    /// 4. 否则返回 `.empty`。
    public func inspectClipboard(from pasteboard: NSPasteboard = .general) -> ClipboardScratchpadInspection {
        let fileURLs = readFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            return .copiedFiles(fileURLs)
        }

        if let rawImageData = extractInMemoryImageData(from: pasteboard),
           let dimensions = Self.probeImageHeaderDimensions(from: rawImageData)
        {
            return .inMemoryImage(pixelWidth: dimensions.width, pixelHeight: dimensions.height)
        }

        if let text = extractInMemoryText(from: pasteboard) {
            return .inMemoryText(characterCount: text.count)
        }

        return .empty
    }

    /// 提取剪贴板中的纯内存图片字节（当且仅当剪贴板中不含本地实体文件 URL 时有效）。
    public func extractInMemoryImageData(from pasteboard: NSPasteboard = .general) -> Data? {
        guard readFileURLs(from: pasteboard).isEmpty else {
            return nil
        }

        let candidateTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            NSPasteboard.PasteboardType(UTType.bmp.identifier),
        ]

        for type in candidateTypes {
            if let data = pasteboard.data(forType: type),
               !data.isEmpty,
               Self.probeImageHeaderDimensions(from: data) != nil
            {
                return data
            }
        }

        if let nsImage = NSImage(pasteboard: pasteboard),
           let tiffData = nsImage.tiffRepresentation,
           !tiffData.isEmpty,
           Self.probeImageHeaderDimensions(from: tiffData) != nil
        {
            return tiffData
        }
        return nil
    }

    /// 提取剪贴板中的非空纯文本内容（当且仅当剪贴板中不含本地实体文件 URL 时有效；兼容现代 UTI 与经典 Cocoa `NSStringPboardType`）。
    public func extractInMemoryText(from pasteboard: NSPasteboard = .general) -> String? {
        guard readFileURLs(from: pasteboard).isEmpty else {
            return nil
        }
        let raw = pasteboard.string(forType: .string)
            ?? pasteboard.string(forType: NSPasteboard.PasteboardType(UTType.plainText.identifier))
            ?? pasteboard.string(forType: NSPasteboard.PasteboardType("NSStringPboardType"))
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return raw
    }

    /// 当剪贴板同时携带内存预览位图与纯文本（如从 Numbers / Excel / Keynote / Safari 复制单元格或富文本块）时，返回伴随纯文本字符数，使贴纸槽菜单可同时暴露「落盘为图片」与「落盘为文本」选项。
    public func extractCompanionTextCharacterCount(from pasteboard: NSPasteboard = .general) -> Int? {
        guard case .inMemoryImage = inspectClipboard(from: pasteboard),
              let text = extractInMemoryText(from: pasteboard)
        else {
            return nil
        }
        return text.count
    }

    /// 供 `NSServices` `@objc` 入口在同步返回 AppKit 前一次性提取剪贴板快照（杜绝异步 `Task` 延迟读取瞬态服务剪贴板）。
    public func extractSystemServicePayload(
        from pasteboard: NSPasteboard,
        requiresFileURLs: Bool = false
    ) -> ExtractedSystemServicePayload? {
        let urls = readFileURLs(from: pasteboard)
        if !urls.isEmpty {
            return .fileURLs(urls)
        }
        guard !requiresFileURLs else {
            return nil
        }
        if let imageData = extractInMemoryImageData(from: pasteboard) {
            return .inMemoryImage(imageData)
        }
        if let text = extractInMemoryText(from: pasteboard) {
            return .inMemoryText(text)
        }
        return nil
    }

    /// 脱离 `@MainActor` 在后台将剪贴板文本片段原子写入不重名的 `.md` 或 `.txt` 文件。
    public nonisolated func writeTextScratchpadFileAsync(
        text: String,
        to destinationDirectory: URL,
        baseFileName: String,
        fileExtension: String
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let fileManager = FileManager()
            let standardizedDir = destinationDirectory.standardizedFileURL
            guard fileManager.isWritableFile(atPath: standardizedDir.path) else {
                throw DragDropError.destinationNotWritable(standardizedDir)
            }

            let cleanBase = baseFileName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let effectiveBase = (cleanBase.isEmpty || cleanBase == "." || cleanBase == "..")
                ? "Clipboard_Note"
                : cleanBase
            let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let initialName = cleanExt.isEmpty ? effectiveBase : "\(effectiveBase).\(cleanExt)"
            var finalURL = standardizedDir.appendingPathComponent(initialName)
            if fileManager.fileExists(atPath: finalURL.path) {
                finalURL = Self.uniqueNonCollidingURL(for: finalURL, fileManager: fileManager)
            }

            let tempURL = standardizedDir.appendingPathComponent(".\(UUID().uuidString).part.\(cleanExt.isEmpty ? "txt" : cleanExt)")
            defer {
                try? fileManager.removeItem(at: tempURL)
            }
            try Data(text.utf8).write(to: tempURL, options: .atomic)
            try Task.checkCancellation()
            try fileManager.moveItem(at: tempURL, to: finalURL)
            return finalURL.standardizedFileURL
        }.value
    }

    private nonisolated static func probeImageHeaderDimensions(from data: Data) -> (width: Int, height: Int)? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary),
              CGImageSourceGetCount(src) > 0
        else {
            return nil
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, opts as CFDictionary) as? [CFString: Any]) ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        if w > 0 && h > 0 {
            return (w, h)
        }
        if let img = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary), img.width > 0, img.height > 0 {
            return (img.width, img.height)
        }
        return nil
    }

    public static func escapedShellPath(for url: URL) -> String {
        let raw = url.standardizedFileURL.path
        guard !raw.isEmpty else { return "''" }
        let safeCharset = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+@"))
        if raw.unicodeScalars.allSatisfy({ safeCharset.contains($0) }) {
            return raw
        }
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func composeBadgedDragPreview(icon: NSImage, count: Int) -> NSImage {
        let canvasSize = NSSize(width: 44, height: 44)
        return NSImage(size: canvasSize, flipped: false) { _ in
            icon.draw(
                in: NSRect(x: 2, y: 2, width: 34, height: 34),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )

            let badgeText = "\(count)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let textSize = badgeText.size(withAttributes: attrs)
            let pillWidth = max(18, textSize.width + 8)
            let pillRect = NSRect(
                x: canvasSize.width - pillWidth - 1,
                y: canvasSize.height - 19,
                width: pillWidth,
                height: 17
            )
            let path = NSBezierPath(roundedRect: pillRect, xRadius: 8.5, yRadius: 8.5)
            NSColor.controlAccentColor.setFill()
            path.fill()
            badgeText.draw(
                at: NSPoint(
                    x: pillRect.midX - textSize.width / 2,
                    y: pillRect.midY - textSize.height / 2
                ),
                withAttributes: attrs
            )
            return true
        }
    }

    public nonisolated static func uniqueNonCollidingURL(for proposedURL: URL, fileManager: FileManager = .default) -> URL {
        let directory = proposedURL.deletingLastPathComponent()
        let ext = proposedURL.pathExtension
        let baseName = proposedURL.deletingPathExtension().lastPathComponent

        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(ext)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            counter += 1
        }
    }
}

/// AppKit 原生拖出容器视图：位移超过 3pt 阈值后直接启动 NSDraggingSession。
public final class DragSourceContainerView: NSView {
    public var nodesProvider: (() -> [FileNode])?
    public weak var coordinator: DragDropCoordinator?

    private var mouseDownEvent: NSEvent?

    public override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        super.mouseDown(with: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let startEvent = mouseDownEvent,
              let coordinator,
              let nodes = nodesProvider?(),
              !nodes.isEmpty
        else {
            super.mouseDragged(with: event)
            return
        }

        let dx = event.locationInWindow.x - startEvent.locationInWindow.x
        let dy = event.locationInWindow.y - startEvent.locationInWindow.y
        if hypot(dx, dy) >= 3.0 {
            mouseDownEvent = nil
            coordinator.beginDrag(nodes: nodes, from: self, event: startEvent)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        super.mouseUp(with: event)
    }
}
