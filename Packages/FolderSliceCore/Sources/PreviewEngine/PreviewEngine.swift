import AppKit
@preconcurrency import AVFoundation
@preconcurrency import AVKit
import CoreGraphics
import CryptoKit
import FileIndexEngine
import Foundation
import ImageIO
@preconcurrency import PDFKit
@preconcurrency import Quartz
@preconcurrency import QuickLookThumbnailing
import StorageSettingsKit
import SwiftUI
import UniformTypeIdentifiers

public enum PreviewRendererKind: Sendable, Equatable {
    case quickLookNative
    case videoAudioPlayer
    case pdfDocument
    case markdownRichText
    case srtSubtitleTimeline
    case midiAudioSequence
    case cameraRAWImage
    case folderSummary
    case packageBundleInspector
    case iCloudPlaceholderNotice
}

public enum PreviewTriggerMode: String, Sendable, Equatable {
    case hoverDebounced
    case spaceBarPinned
}

public struct PreviewRequest: Sendable, Equatable {
    public let node: FileNode
    public let triggerMode: PreviewTriggerMode
    public let anchorRectInScreen: CGRect
    public let generation: UInt64

    public init(
        node: FileNode,
        triggerMode: PreviewTriggerMode,
        anchorRectInScreen: CGRect,
        generation: UInt64
    ) {
        self.node = node
        self.triggerMode = triggerMode
        self.anchorRectInScreen = anchorRectInScreen
        self.generation = generation
    }
}

public enum PreviewEngineError: Error, Sendable, Equatable {
    case thumbnailGenerationFailed(URL)
    case unsupportedOrCorruptFile(URL)
    case iCloudFileNotDownloaded(URL)
}

public struct ThumbnailCacheDiagnostics: Sendable, Equatable {
    public let memoryEntryCount: Int
    public let memoryHitCount: Int
    public let diskHitCount: Int
    public let coalescedInFlightCount: Int

    public init(
        memoryEntryCount: Int,
        memoryHitCount: Int,
        diskHitCount: Int,
        coalescedInFlightCount: Int
    ) {
        self.memoryEntryCount = memoryEntryCount
        self.memoryHitCount = memoryHitCount
        self.diskHitCount = diskHitCount
        self.coalescedInFlightCount = coalescedInFlightCount
    }
}

public protocol PreviewProviding: Sendable {
    func requestThumbnail(for node: FileNode, targetSize: CGSize, scale: CGFloat) async -> CGImage?
    nonisolated func resolveRendererKind(for node: FileNode) -> PreviewRendererKind
    func evictThumbnailCache(olderThan days: Int?) async
}

public actor PreviewEngine: PreviewProviding {
    private let cacheDirectoryURL: URL
    private let maxMemoryEntries: Int
    private let maxDiskEntries: Int

    private var memoryCache: [String: CGImage] = [:]
    private var memoryLRUOrder: [String] = []
    private var knownCacheKeys: Set<String> = []
    private var inFlightTasks: [String: Task<CGImage?, Never>] = [:]

    private var memoryHitCount: Int = 0
    private var diskHitCount: Int = 0
    private var coalescedInFlightCount: Int = 0

    public init(
        cacheDirectoryURL: URL? = nil,
        maxMemoryEntries: Int = 240,
        maxDiskEntries: Int = 400
    ) {
        if let cacheDirectoryURL {
            self.cacheDirectoryURL = cacheDirectoryURL
        } else {
            let baseCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
            self.cacheDirectoryURL = baseCaches
                .appendingPathComponent(AtomicJSONStorageManager.appDirectoryName, isDirectory: true)
                .appendingPathComponent(AtomicJSONStorageManager.thumbnailCacheSubpath, isDirectory: true)
        }
        self.maxMemoryEntries = max(16, maxMemoryEntries)
        self.maxDiskEntries = max(32, maxDiskEntries)
    }

    public func cacheDiagnostics() -> ThumbnailCacheDiagnostics {
        ThumbnailCacheDiagnostics(
            memoryEntryCount: memoryCache.count,
            memoryHitCount: memoryHitCount,
            diskHitCount: diskHitCount,
            coalescedInFlightCount: coalescedInFlightCount
        )
    }

    public func diskCacheSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return urls.reduce(Int64(0)) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }
    }

    nonisolated public func resolveRendererKind(for node: FileNode) -> PreviewRendererKind {
        if node.isICloudDataless {
            return .iCloudPlaceholderNotice
        }
        if node.isPackage {
            return .packageBundleInspector
        }
        if node.isDirectory {
            return .folderSummary
        }

        let ext = node.url.pathExtension.lowercased()
        if ext == "md" || ext == "markdown" {
            return .markdownRichText
        }
        if ext == "srt" || ext == "vtt" {
            return .srtSubtitleTimeline
        }
        if ext == "mid" || ext == "midi" {
            return .midiAudioSequence
        }
        if RAWImageInspector.isCameraRAWFile(url: node.url, contentTypeIdentifier: node.contentTypeIdentifier) {
            return .cameraRAWImage
        }
        if ext == "pdf" {
            return .pdfDocument
        }

        if let utType = UTType(node.contentTypeIdentifier) {
            if utType.conforms(to: .pdf) {
                return .pdfDocument
            }
            if utType.identifier == "public.midi-audio" {
                return .midiAudioSequence
            }
            if utType.conforms(to: .movie) || utType.conforms(to: .video) || utType.conforms(to: .audio) {
                return .videoAudioPlayer
            }
        }

        return .quickLookNative
    }

    public func requestThumbnail(for node: FileNode, targetSize: CGSize, scale: CGFloat) async -> CGImage? {
        // 严禁对未下载 iCloud 占位文件或损坏符号链接触发缩略图解码，防止静默触发数 GB 云端拉取或阻塞
        guard node.isLocalMaterialized else { return nil }

        let clampedScale = max(1.0, scale)
        let pixelW = max(16, Int((targetSize.width * clampedScale).rounded()))
        let pixelH = max(16, Int((targetSize.height * clampedScale).rounded()))
        let cacheKey = Self.makeCacheKey(for: node, pixelWidth: pixelW, pixelHeight: pixelH)

        // 1. 内存 LRU 命中
        if let cached = memoryCache[cacheKey] {
            memoryHitCount += 1
            touchMemoryLRU(cacheKey)
            return cached
        }

        // 2. 在途请求去重合并（防止快速滚动同一文件并发触发多次 QLThumbnailGenerator）
        if let existingTask = inFlightTasks[cacheKey] {
            coalescedInFlightCount += 1
            return await existingTask.value
        }

        let diskFileURL = diskCacheFileURL(forKey: cacheKey)
        let cacheDir = cacheDirectoryURL
        let nodeURL = node.url
        let maxPixels = max(pixelW, pixelH)

        let generationTask = Task<CGImage?, Never> {
            // 3. 磁盘 PNG 缓存命中
            if let diskImage = Self.loadCGImageFromDisk(at: diskFileURL) {
                return (diskImage)
            }

            // 4. 图片类优先使用 ImageIO 降采样快速解码（避免超大 40MP+ 原图撑爆内存），其余调用 QLThumbnailGenerator
            if let utType = UTType(node.contentTypeIdentifier), utType.conforms(to: .image),
               let fastThumb = Self.downsampleImageThumbnail(at: nodeURL, maxPixelDimension: maxPixels)
            {
                Self.writeCGImageToDisk(fastThumb, to: diskFileURL, directory: cacheDir)
                return fastThumb
            }

            let request = QLThumbnailGenerator.Request(
                fileAt: nodeURL,
                size: targetSize,
                scale: clampedScale,
                representationTypes: .all
            )
            do {
                let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
                let cgImg = representation.cgImage
                Self.writeCGImageToDisk(cgImg, to: diskFileURL, directory: cacheDir)
                return cgImg
            } catch {
                return nil
            }
        }

        let hadDiskFileBefore = FileManager.default.fileExists(atPath: diskFileURL.path)
        inFlightTasks[cacheKey] = generationTask
        let produced = await generationTask.value
        inFlightTasks.removeValue(forKey: cacheKey)

        if let produced {
            knownCacheKeys.insert(cacheKey)
            if hadDiskFileBefore {
                diskHitCount += 1
            } else {
                pruneDiskCacheIfNeeded()
            }
            storeInMemoryLRU(produced, forKey: cacheKey)
        }
        return produced
    }

    /// 当移除某个文件夹来源或某个文件被移入废纸篓/重命名时，按路径前缀级联清理内存与磁盘缩略图缓存（03-permissions-and-distribution.md §5.2）。
    public func evictThumbnails(underDirectory directoryURL: URL) async {
        let standardizedPath = directoryURL.standardizedFileURL.path
        let exactPrefix = standardizedPath + "|"
        let subtreePrefix = standardizedPath.hasSuffix("/") ? standardizedPath : standardizedPath + "/"

        let allKnownKeys = knownCacheKeys.union(memoryCache.keys)
        let matchedKeys = allKnownKeys.filter { key in
            key.hasPrefix(exactPrefix) || key.hasPrefix(subtreePrefix)
        }
        guard !matchedKeys.isEmpty else { return }

        let fm = FileManager.default
        for key in matchedKeys {
            memoryCache.removeValue(forKey: key)
            knownCacheKeys.remove(key)
            let diskURL = diskCacheFileURL(forKey: key)
            try? fm.removeItem(at: diskURL)
        }
        let matchedSet = Set(matchedKeys)
        memoryLRUOrder.removeAll { matchedSet.contains($0) }
    }

    /// Phase 3 F-22 内存压力收敛：按比例裁剪内存中的 CGImage LRU 缓存（0.0 = 清空全部内存缓存，保留磁盘缓存以便毫秒级重读）。
    public func trimMemoryCache(toFraction fraction: Double = 0.0) {
        let clamped = max(0.0, min(1.0, fraction))
        let targetCount = Int((Double(maxMemoryEntries) * clamped).rounded(.down))
        if targetCount <= 0 {
            memoryCache.removeAll(keepingCapacity: false)
            memoryLRUOrder.removeAll(keepingCapacity: false)
            return
        }
        while memoryLRUOrder.count > targetCount {
            let oldest = memoryLRUOrder.removeFirst()
            memoryCache.removeValue(forKey: oldest)
        }
    }

    public func evictThumbnailCache(olderThan days: Int?) async {
        memoryCache.removeAll()
        memoryLRUOrder.removeAll()
        if days == nil || (days ?? 0) <= 0 {
            knownCacheKeys.removeAll()
        }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: cacheDirectoryURL.path) else { return }

        guard let days, days > 0 else {
            try? fileManager.removeItem(at: cacheDirectoryURL)
            try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
            return
        }

        let cutoffDate = Date().addingTimeInterval(-Double(days) * 86_400)
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for fileURL in files {
            let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoffDate {
                try? fileManager.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Private Cache Helpers

    private func touchMemoryLRU(_ key: String) {
        if let idx = memoryLRUOrder.firstIndex(of: key) {
            memoryLRUOrder.remove(at: idx)
        }
        memoryLRUOrder.append(key)
    }

    private func storeInMemoryLRU(_ image: CGImage, forKey key: String) {
        memoryCache[key] = image
        touchMemoryLRU(key)
        while memoryLRUOrder.count > maxMemoryEntries {
            let oldest = memoryLRUOrder.removeFirst()
            memoryCache.removeValue(forKey: oldest)
        }
    }

    private func diskCacheFileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return cacheDirectoryURL.appendingPathComponent("\(hex).png", isDirectory: false)
    }

    private func pruneDiskCacheIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxDiskEntries else {
            return
        }

        let sortedOldestFirst = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        let excess = urls.count - maxDiskEntries
        for staleURL in sortedOldestFirst.prefix(excess) {
            try? fm.removeItem(at: staleURL)
        }
    }

    private static func makeCacheKey(for node: FileNode, pixelWidth: Int, pixelHeight: Int) -> String {
        let modStamp = Int64(node.modifiedAt.timeIntervalSince1970 * 1000)
        return "\(node.url.standardizedFileURL.path)|\(node.fileSize)|\(modStamp)|\(pixelWidth)x\(pixelHeight)"
    }

    private static func loadCGImageFromDisk(at fileURL: URL) -> CGImage? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
        return image
    }

    private static func writeCGImageToDisk(_ image: CGImage, to fileURL: URL, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        _ = CGImageDestinationFinalize(dest)
    }

    private static func downsampleImageThumbnail(at url: URL, maxPixelDimension: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelDimension),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }
}

/// 独立非激活多格式预览子面板控制器（架构不变式 B：显式禁用 QLPreviewPanel.shared()）。
/// 同时承接：
/// 1. 250ms 防抖轻量悬停预览卡片 (.hoverDebounced)
/// 2. Space 键可交互固定预览子面板 (.spaceBarPinned)，支持图片/GIF、PDFKit、AVPlayerView、文件夹速览、包体与 iCloud 占位安全检视。
@MainActor
public final class PreviewHostPanelController: NSObject {
    private final class NonActivatingPreviewPanel: NSPanel {
        var allowKeyFocus: Bool = false
        var allowInteractiveTextPromotion: Bool = false
        var onEscapePressed: (() -> Void)?

        override var canBecomeKey: Bool { allowKeyFocus }
        override var canBecomeMain: Bool { false }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown, !allowKeyFocus, allowInteractiveTextPromotion {
                if hitsEditableTextInput(atWindowPoint: event.locationInWindow) {
                    allowKeyFocus = true
                    makeKey()
                }
            }
            if event.type == .keyDown, event.keyCode == 53 { // Esc
                if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
                    super.sendEvent(event)
                    return
                }
                if firstResponder is NSTextView {
                    relinquishPreviewKeyFocus()
                    return
                }
                onEscapePressed?()
                return
            }
            super.sendEvent(event)
        }

        func relinquishPreviewKeyFocus() {
            makeFirstResponder(nil)
            guard allowKeyFocus || isKeyWindow else { return }
            allowKeyFocus = false
            if isVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    orderOut(nil)
                    orderFrontRegardless()
                }
            }
        }

        private func hitsEditableTextInput(atWindowPoint windowPoint: CGPoint) -> Bool {
            guard let rootView = contentView else { return false }
            let pt = rootView.superview?.convert(windowPoint, from: nil) ?? windowPoint
            guard let hitView = rootView.hitTest(pt) else { return false }
            var cursor: NSView? = hitView
            while let current = cursor {
                if let sf = current as? NSSearchField, sf.isEnabled { return true }
                if let tf = current as? NSTextField, tf.isEditable && tf.isEnabled { return true }
                if let tv = current as? NSTextView, tv.isEditable { return true }
                cursor = current.superview
            }
            return false
        }
    }

    private final class PreviewTrackingContainerView: NSVisualEffectView {
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingAreaRef: NSTrackingArea?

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
    }

    private final class FirstMouseButton: NSButton {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private let headerHeight: CGFloat = 34
    private var previewPanel: NonActivatingPreviewPanel?
    private var contentHostContainer: NSView?
    private var qlPreviewView: QLPreviewView?
    private var activePlayerView: AVPlayerView?
    private var activePlayer: AVPlayer?
    private var activeMIDIPlayer: AVMIDIPlayer?
    private var activePDFView: PDFView?
    private var activeAnimatedImageView: NSImageView?
    private var activeSwiftUIHostingView: NSView?

    private var titleLabel: NSTextField?
    private var subtitleBadgeLabel: NSTextField?
    private var ocrActionButton: FirstMouseButton?
    private var prevButton: FirstMouseButton?
    private var nextButton: FirstMouseButton?
    private var closeButton: FirstMouseButton?

    private var hoverDebounceTask: Task<Void, Never>?
    private var folderLoadTask: Task<Void, Never>?

    public private(set) var activeNode: FileNode?
    public private(set) var activeTriggerMode: PreviewTriggerMode?
    public private(set) var activeRendererKind: PreviewRendererKind?
    public private(set) var isPointerInsidePreview: Bool = false
    public private(set) var lastLoadedPackageSummary: PackageBundleSummary?

    /// 可注入屏幕鼠标坐标提供器（生产环境默认读取 `NSEvent.mouseLocation`，测试环境可注入确定性坐标消除宿主光标位置耦合）。
    public var mouseLocationProvider: @MainActor () -> CGPoint = { NSEvent.mouseLocation }

    public var onPointerHoverChanged: ((Bool) -> Void)?
    public var onCloseRequested: (( ) -> Void)?
    public var onNavigatePreviousRequested: (() -> Void)?
    public var onNavigateNextRequested: (() -> Void)?
    public var onTriggerICloudDownload: ((URL) -> Void)?
    public var onExtractImageTextOCRRequested: ((FileNode) -> Void)?

    public var isVisible: Bool {
        previewPanel?.isVisible ?? false
    }

    public var panelFrame: CGRect? {
        guard let previewPanel, previewPanel.isVisible else { return nil }
        return previewPanel.frame
    }

    public override init() {
        super.init()
    }

    /// 兼容调用入口：根据 URL 构造轻量节点并以 Space 交互模式展示预览。
    public func showQuickLookPreview(
        for url: URL,
        relativeTo mainPanelFrame: CGRect,
        mainPanelLevel: NSWindow.Level = .floating
    ) {
        let standardized = url.standardizedFileURL
        let rawName = standardized.lastPathComponent
        let vals = try? standardized.resourceValues(forKeys: [
            .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey, .contentTypeKey, .ubiquitousItemDownloadingStatusKey,
        ])
        let isDir = vals?.isDirectory ?? false
        let isPkg = vals?.isPackage ?? false
        let isLink = (vals?.isSymbolicLink == true) || (vals?.isAliasFile == true)
        let isBroken = isLink && !FileManager.default.fileExists(atPath: standardized.resolvingSymlinksInPath().path)
        let isDataless = (rawName.hasPrefix(".") && rawName.hasSuffix(".icloud"))
            || (vals?.ubiquitousItemDownloadingStatus == .notDownloaded)
        let size = Int64(vals?.fileSize ?? 0)
        let uti = vals?.contentType?.identifier
            ?? UTType(filenameExtension: standardized.pathExtension)?.identifier
            ?? (isDir ? UTType.folder.identifier : UTType.data.identifier)
        let node = FileNode(
            id: standardized.path,
            url: standardized,
            name: rawName,
            isDirectory: isDir,
            isPackage: isPkg,
            isSymlinkOrAlias: isLink,
            isBrokenLink: isBroken,
            isICloudDataless: isDataless,
            contentTypeIdentifier: uti,
            fileSize: size,
            modifiedAt: Date(),
            createdAt: Date()
        )
        showNodePreview(
            for: node,
            mode: .spaceBarPinned,
            relativeTo: mainPanelFrame,
            mainPanelLevel: mainPanelLevel,
            previewEngine: PreviewEngine(),
            folderSummaryProvider: nil,
            onEnterFolder: nil
        )
    }

    /// 调度 250ms 防抖轻量悬停预览（若当前已处于 Space 固定预览模式，则不降级覆盖）。
    public func scheduleHoverPreview(
        for node: FileNode,
        relativeTo mainPanelFrame: CGRect,
        mainPanelLevel: NSWindow.Level = .floating,
        delayMilliseconds: Int = 250,
        searchHighlightKeyword: String = "",
        previewEngine: PreviewEngine,
        folderSummaryProvider: (@Sendable (URL) async -> FolderQuickSummary?)? = nil,
        onEnterFolder: (@MainActor (URL) -> Void)? = nil
    ) {
        hoverDebounceTask?.cancel()
        if isVisible && activeTriggerMode == .spaceBarPinned {
            return
        }
        if isVisible && activeTriggerMode == .hoverDebounced && activeNode?.id == node.id {
            return
        }

        let clampedDelay = max(80, delayMilliseconds)
        hoverDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(clampedDelay))
            guard let self, !Task.isCancelled else { return }
            if self.isVisible && self.activeTriggerMode == .spaceBarPinned {
                return
            }
            self.showNodePreview(
                for: node,
                mode: .hoverDebounced,
                relativeTo: mainPanelFrame,
                mainPanelLevel: mainPanelLevel,
                searchHighlightKeyword: searchHighlightKeyword,
                previewEngine: previewEngine,
                folderSummaryProvider: folderSummaryProvider,
                onEnterFolder: onEnterFolder
            )
        }
    }

    public func cancelHoverPreview(closeIfHoverMode: Bool = true) {
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        if closeIfHoverMode && activeTriggerMode == .hoverDebounced && !isPointerInsidePreview {
            closePreview()
        }
    }

    public func showNodePreview(
        for node: FileNode,
        mode: PreviewTriggerMode,
        relativeTo mainPanelFrame: CGRect,
        mainPanelLevel: NSWindow.Level = .floating,
        searchHighlightKeyword: String = "",
        previewEngine: PreviewEngine,
        folderSummaryProvider: (@Sendable (URL) async -> FolderQuickSummary?)? = nil,
        onEnterFolder: (@MainActor (URL) -> Void)? = nil
    ) {
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        folderLoadTask?.cancel()
        folderLoadTask = nil

        let desiredSize = (mode == .hoverDebounced)
            ? CGSize(width: 360, height: 300)
            : CGSize(width: 540, height: 450)

        let panel = ensurePanel(mainPanelLevel: mainPanelLevel, defaultSize: desiredSize)
        panel.makeFirstResponder(nil)
        panel.allowKeyFocus = false
        panel.allowInteractiveTextPromotion = (mode == .spaceBarPinned)
        let shouldResize = !panel.isVisible || activeTriggerMode != mode
        let frameSize = shouldResize ? desiredSize : panel.frame.size
        let targetFrame = computePreviewFrame(relativeTo: mainPanelFrame, size: frameSize)
        panel.setFrame(targetFrame, display: true)

        activeNode = node
        activeTriggerMode = mode

        let rendererKind = previewEngine.resolveRendererKind(for: node)
        activeRendererKind = rendererKind

        titleLabel?.stringValue = node.name
        panel.setAccessibilityLabel("\(L10n.tr("快速预览子面板", "Quick Preview Panel")) — \(node.name)")
        let isOCRCompatibleImage = node.isLocalMaterialized
            && !node.isDirectory
            && !node.isPackage
            && ((UTType(node.contentTypeIdentifier)?.conforms(to: .image) == true) || rendererKind == .cameraRAWImage)
        ocrActionButton?.isHidden = (mode == .hoverDebounced) || !isOCRCompatibleImage || (onExtractImageTextOCRRequested == nil)
        ocrActionButton?.toolTip = L10n.tr("提取图中文字 (本地离线 OCR)", "Extract Text (Local Offline OCR)")
        ocrActionButton?.setAccessibilityLabel(L10n.tr("提取图中文字 (本地 OCR)", "Extract Text via Local OCR"))
        prevButton?.isHidden = (mode == .hoverDebounced)
        prevButton?.toolTip = L10n.tr("上一个文件 (← / ↑)", "Previous File (← / ↑)")
        prevButton?.setAccessibilityLabel(L10n.tr("上一个文件", "Previous File"))
        nextButton?.isHidden = (mode == .hoverDebounced)
        nextButton?.toolTip = L10n.tr("下一个文件 (→ / ↓)", "Next File (→ / ↓)")
        nextButton?.setAccessibilityLabel(L10n.tr("下一个文件", "Next File"))
        closeButton?.toolTip = L10n.tr("关闭预览 (Space / Esc)", "Close Preview (Space / Esc)")
        closeButton?.setAccessibilityLabel(L10n.tr("关闭预览", "Close Preview"))

        mountRendererContent(
            for: node,
            kind: rendererKind,
            mode: mode,
            searchHighlightKeyword: searchHighlightKeyword,
            folderSummaryProvider: folderSummaryProvider,
            onEnterFolder: onEnterFolder
        )

        let wasAlreadyVisible = panel.isVisible
        panel.orderFrontRegardless()
        if !wasAlreadyVisible {
            NSAccessibility.post(element: panel, notification: .windowCreated)
        }
        isPointerInsidePreview = panel.frame.contains(mouseLocationProvider())
    }

    public func closePreview() {
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        folderLoadTask?.cancel()
        folderLoadTask = nil

        tearDownActiveMediaAndViews()
        activeNode = nil
        activeTriggerMode = nil
        activeRendererKind = nil
        isPointerInsidePreview = false
        previewPanel?.makeFirstResponder(nil)
        previewPanel?.allowKeyFocus = false
        previewPanel?.allowInteractiveTextPromotion = false
        previewPanel?.orderOut(nil)
    }

    // MARK: - Private Renderer Mounting & Resource Teardown

    private func tearDownActiveMediaAndViews() {
        lastLoadedPackageSummary = nil
        // 1. 立即暂停并释放音视频与 MIDI 解码/合成器，杜绝关闭预览后后台残留声音 (TC-PREV-02 / TC-PREV-12)
        if let player = activePlayer {
            player.pause()
            player.replaceCurrentItem(with: nil)
            activePlayer = nil
        }
        if let midi = activeMIDIPlayer {
            midi.stop()
            activeMIDIPlayer = nil
        }
        if let playerView = activePlayerView {
            playerView.player = nil
            playerView.removeFromSuperview()
            activePlayerView = nil
        }
        if let pdfView = activePDFView {
            pdfView.document = nil
            pdfView.removeFromSuperview()
            activePDFView = nil
        }
        if let animView = activeAnimatedImageView {
            animView.image = nil
            animView.removeFromSuperview()
            activeAnimatedImageView = nil
        }
        if let swiftUIView = activeSwiftUIHostingView {
            swiftUIView.removeFromSuperview()
            activeSwiftUIHostingView = nil
        }
        // 2. 显式置 previewItem = nil 释放底层 QuickLook 渲染进程缓冲
        if let ql = qlPreviewView {
            ql.previewItem = nil
            ql.isHidden = true
        }
    }

    private func mountRendererContent(
        for node: FileNode,
        kind: PreviewRendererKind,
        mode: PreviewTriggerMode,
        searchHighlightKeyword: String,
        folderSummaryProvider: (@Sendable (URL) async -> FolderQuickSummary?)?,
        onEnterFolder: (@MainActor (URL) -> Void)?
    ) {
        tearDownActiveMediaAndViews()
        guard let host = contentHostContainer else { return }

        if node.isBrokenLink {
            subtitleBadgeLabel?.stringValue = L10n.tr("失效链接", "Broken Link")
            mountSwiftUICard(
                StatusNoticePreviewCard(
                    icon: "link.badge.plus",
                    tint: .red,
                    title: L10n.tr("符号链接或替身目标已失效", "Symbolic Link or Alias Target Missing"),
                    detail: node.url.path
                ),
                in: host
            )
            return
        }

        switch kind {
        case .iCloudPlaceholderNotice:
            subtitleBadgeLabel?.stringValue = L10n.tr("iCloud 未下载", "iCloud Not Downloaded")
            mountSwiftUICard(
                ICloudPlaceholderPreviewCard(
                    node: node,
                    onDownloadRequested: onTriggerICloudDownload
                ),
                in: host
            )

        case .packageBundleInspector:
            subtitleBadgeLabel?.stringValue = L10n.tr("原子包检视…", "Inspecting Bundle…")
            mountSwiftUICard(
                FolderSummaryLoadingView(folderName: node.name),
                in: host
            )
            let pkgURL = node.url
            let maxFiles = (mode == .hoverDebounced) ? 600 : 2_000
            let maxEntries = (mode == .hoverDebounced) ? 12 : 40
            let allowInspect = (mode == .spaceBarPinned)
            let capturedLangScope = L10n.currentIsolatedScope
            folderLoadTask = Task { @MainActor [weak self] in
                let pkgSummary = await Task.detached(priority: .userInitiated) {
                    L10n.withExistingIsolatedScope(capturedLangScope) {
                        PackageBundleInspector.inspect(
                            at: pkgURL,
                            maxScannedFiles: maxFiles,
                            maxListedReadOnlyEntries: maxEntries
                        )
                    }
                }.value
                guard let self, !Task.isCancelled, self.activeNode?.url == pkgURL, let host = self.contentHostContainer else {
                    return
                }
                self.lastLoadedPackageSummary = pkgSummary
                let verBadge = pkgSummary.shortVersion.map { " · v\($0)" } ?? ""
                self.subtitleBadgeLabel?.stringValue = "\(L10n.tr("原子包", "Bundle"))\(verBadge)"
                self.activeSwiftUIHostingView?.removeFromSuperview()
                self.mountSwiftUICard(
                    PackageBundlePreviewCard(
                        summary: pkgSummary,
                        allowInteractiveReadOnlyInspect: allowInspect
                    ),
                    in: host
                )
            }

        case .folderSummary:
            subtitleBadgeLabel?.stringValue = L10n.tr("文件夹速览", "Folder Peek")
            mountSwiftUICard(
                FolderSummaryLoadingView(folderName: node.name),
                in: host
            )
            let targetURL = node.url
            folderLoadTask = Task { @MainActor [weak self] in
                let summary: FolderQuickSummary?
                if let folderSummaryProvider {
                    summary = await folderSummaryProvider(targetURL)
                } else {
                    let tempEngine = FileIndexEngine()
                    summary = await tempEngine.shallowFolderSummary(for: targetURL, maxPreviewItems: 20)
                }
                guard let self, !Task.isCancelled, self.activeNode?.url == targetURL, let host = self.contentHostContainer else {
                    return
                }
                if let summary {
                    self.subtitleBadgeLabel?.stringValue = L10n.tr("共 \(summary.totalItemCount) 项", "\(summary.totalItemCount) items")
                    self.activeSwiftUIHostingView?.removeFromSuperview()
                    self.mountSwiftUICard(
                        FolderQuickPreviewCard(
                            summary: summary,
                            onEnterFolder: { [weak self] url in
                                onEnterFolder?(url)
                                if self?.activeTriggerMode == .hoverDebounced {
                                    self?.closePreview()
                                }
                            }
                        ),
                        in: host
                    )
                }
            }

        case .pdfDocument:
            let pdfView = PDFView(frame: host.bounds)
            pdfView.autoresizingMask = [.width, .height]
            pdfView.autoScales = true
            pdfView.displayMode = .singlePageContinuous
            pdfView.displaysPageBreaks = true
            if let doc = PDFDocument(url: node.url) {
                pdfView.document = doc
                subtitleBadgeLabel?.stringValue = L10n.tr("PDF · \(doc.pageCount) 页", "PDF · \(doc.pageCount) pp")
            } else {
                subtitleBadgeLabel?.stringValue = "PDF"
            }
            host.addSubview(pdfView)
            activePDFView = pdfView

        case .videoAudioPlayer:
            let player = AVPlayer(url: node.url)
            // 悬停轻量预览默认静音自动预览首段，Space 固定预览允许有声进度交互
            player.isMuted = (mode == .hoverDebounced)
            let playerView = AVPlayerView(frame: host.bounds)
            playerView.autoresizingMask = [.width, .height]
            playerView.controlsStyle = .inline
            playerView.player = player
            let sizeStr = ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file)
            subtitleBadgeLabel?.stringValue = (mode == .hoverDebounced)
                ? "\(L10n.tr("媒体静音预览", "Muted Preview")) · \(sizeStr)"
                : "\(L10n.tr("音视频播放", "Media Player")) · \(sizeStr)"
            host.addSubview(playerView)
            activePlayer = player
            activePlayerView = playerView
            player.play()

        case .markdownRichText:
            let snippet = TextEncodingDetector.readAndDecode(from: node.url)
            let blocks = MarkdownDocumentParser.parse(snippet.text)
            subtitleBadgeLabel?.stringValue = "Markdown · \(snippet.encodingName)"
            mountSwiftUICard(
                MarkdownRichPreviewCard(fileURL: node.url, snippet: snippet, blocks: blocks),
                in: host
            )

        case .srtSubtitleTimeline:
            let snippet = TextEncodingDetector.readAndDecode(from: node.url)
            let cues = SRTSubtitleParser.parse(snippet.text)
            subtitleBadgeLabel?.stringValue = L10n.tr(
                "字幕 · \(cues.count) 条 · \(snippet.encodingName)",
                "Subtitles · \(cues.count) · \(snippet.encodingName)"
            )
            mountSwiftUICard(
                SubtitleTimelinePreviewCard(
                    cues: cues,
                    encodingName: snippet.encodingName,
                    initialFilterKeyword: searchHighlightKeyword,
                    allowInteractiveSearch: mode == .spaceBarPinned
                ),
                in: host
            )

        case .midiAudioSequence:
            let midiSummary = MIDIFileParser.parse(at: node.url)
            if let midiSummary {
                subtitleBadgeLabel?.stringValue = L10n.tr(
                    "MIDI · \(Int(midiSummary.tempoBPM))BPM · \(midiSummary.trackCount)轨",
                    "MIDI · \(Int(midiSummary.tempoBPM))BPM · \(midiSummary.trackCount) trk"
                )
            } else {
                subtitleBadgeLabel?.stringValue = L10n.tr("MIDI 序列", "MIDI Sequence")
            }
            var startedInitialPlayback = false
            if mode == .spaceBarPinned,
               let midiPlayer = try? AVMIDIPlayer(contentsOf: node.url, soundBankURL: nil)
            {
                midiPlayer.prepareToPlay()
                midiPlayer.play(nil)
                activeMIDIPlayer = midiPlayer
                startedInitialPlayback = midiPlayer.isPlaying
            }
            let targetURL = node.url
            mountSwiftUICard(
                MIDIPreviewCard(
                    fileName: node.name,
                    summary: midiSummary,
                    isPlayingInitial: startedInitialPlayback,
                    onTogglePlayback: { [weak self] in
                        guard let self else { return false }
                        if let existing = self.activeMIDIPlayer {
                            if existing.isPlaying {
                                existing.stop()
                                return false
                            } else {
                                existing.currentPosition = 0
                                existing.play(nil)
                                return existing.isPlaying
                            }
                        } else if let created = try? AVMIDIPlayer(contentsOf: targetURL, soundBankURL: nil) {
                            created.prepareToPlay()
                            created.play(nil)
                            self.activeMIDIPlayer = created
                            return created.isPlaying
                        }
                        return false
                    }
                ),
                in: host
            )

        case .cameraRAWImage:
            let rawMeta = RAWImageInspector.extractMetadata(at: node.url)
            let extUpper = node.url.pathExtension.uppercased()
            let dimBadge = (rawMeta.pixelWidth != nil && rawMeta.pixelHeight != nil)
                ? " · \(rawMeta.pixelWidth!)×\(rawMeta.pixelHeight!)"
                : ""
            subtitleBadgeLabel?.stringValue = "RAW (\(extUpper))\(dimBadge)"
            mountSwiftUICard(
                RAWImagePreviewCard(fileURL: node.url, metadata: rawMeta),
                in: host
            )

        case .quickLookNative:
            let ext = node.url.pathExtension.lowercased()
            let utType = UTType(node.contentTypeIdentifier)
            if ext == "gif" || utType?.conforms(to: .gif) == true {
                let imgView = NSImageView(frame: host.bounds)
                imgView.autoresizingMask = [.width, .height]
                imgView.imageScaling = .scaleProportionallyUpOrDown
                imgView.animates = true
                imgView.image = NSImage(contentsOf: node.url)
                subtitleBadgeLabel?.stringValue = Self.imageMetadataSubtitle(for: node)
                host.addSubview(imgView)
                activeAnimatedImageView = imgView
            } else if utType?.conforms(to: .image) == true,
                      let downsampled = Self.downsamplePreviewNSImage(at: node.url, maxPixelDimension: 2200)
            {
                let imgView = NSImageView(frame: host.bounds)
                imgView.autoresizingMask = [.width, .height]
                imgView.imageScaling = .scaleProportionallyUpOrDown
                imgView.image = downsampled
                subtitleBadgeLabel?.stringValue = Self.imageMetadataSubtitle(for: node)
                host.addSubview(imgView)
                activeAnimatedImageView = imgView
            } else if let ql = qlPreviewView {
                let sizeStr = ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file)
                subtitleBadgeLabel?.stringValue = (mode == .hoverDebounced)
                    ? "\(L10n.tr("悬停速览", "Hover Peek")) · \(sizeStr)"
                    : "QuickLook · \(sizeStr)"
                ql.frame = host.bounds
                ql.isHidden = false
                ql.previewItem = node.url as NSURL
            }
        }
    }

    private func mountSwiftUICard<V: View>(_ view: V, in host: NSView) {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = host.bounds
        hosting.autoresizingMask = [.width, .height]
        host.addSubview(hosting)
        activeSwiftUIHostingView = hosting
    }

    @objc
    private func handleCloseButtonClicked() {
        closePreview()
        onCloseRequested?()
    }

    @objc
    private func handlePrevButtonClicked() {
        onNavigatePreviousRequested?()
    }

    @objc
    private func handleNextButtonClicked() {
        onNavigateNextRequested?()
    }

    @objc
    private func handleOCRButtonClicked() {
        guard let activeNode else { return }
        onExtractImageTextOCRRequested?(activeNode)
    }

    private func ensurePanel(mainPanelLevel: NSWindow.Level, defaultSize: CGSize) -> NonActivatingPreviewPanel {
        if let existing = previewPanel {
            existing.level = NSWindow.Level(
                rawValue: max(mainPanelLevel.rawValue + 1, NSWindow.Level.floating.rawValue)
            )
            return existing
        }

        let panel = NonActivatingPreviewPanel(
            contentRect: CGRect(origin: .zero, size: defaultSize),
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.minSize = NSSize(width: 300, height: 240)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.level = NSWindow.Level(
            rawValue: max(mainPanelLevel.rawValue + 1, NSWindow.Level.floating.rawValue)
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.onEscapePressed = { [weak self] in
            self?.handleCloseButtonClicked()
        }

        let effectView = PreviewTrackingContainerView(frame: CGRect(origin: .zero, size: defaultSize))
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 12
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.8
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        effectView.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.isPointerInsidePreview = inside
            self.onPointerHoverChanged?(inside)
        }

        let label = NSTextField(labelWithString: L10n.tr("快速预览", "Quick Preview"))
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.frame = CGRect(x: 12, y: defaultSize.height - headerHeight + 8, width: defaultSize.width - 234, height: 18)
        label.autoresizingMask = [.width, .minYMargin]
        effectView.addSubview(label)
        self.titleLabel = label

        let badge = NSTextField(labelWithString: "")
        badge.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.alignment = .right
        badge.lineBreakMode = .byTruncatingTail
        badge.frame = CGRect(x: defaultSize.width - 220, y: defaultSize.height - headerHeight + 9, width: 112, height: 16)
        badge.autoresizingMask = [.minXMargin, .minYMargin]
        effectView.addSubview(badge)
        self.subtitleBadgeLabel = badge

        let ocrBtn = FirstMouseButton(frame: CGRect(x: defaultSize.width - 102, y: defaultSize.height - headerHeight + 7, width: 20, height: 20))
        ocrBtn.bezelStyle = .inline
        ocrBtn.isBordered = false
        ocrBtn.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: L10n.tr("提取图中文字 (OCR)", "Extract Text (OCR)"))
        ocrBtn.contentTintColor = .controlAccentColor
        ocrBtn.target = self
        ocrBtn.action = #selector(handleOCRButtonClicked)
        ocrBtn.autoresizingMask = [.minXMargin, .minYMargin]
        ocrBtn.isHidden = true
        ocrBtn.setAccessibilityIdentifier("preview.ocrButton")
        effectView.addSubview(ocrBtn)
        self.ocrActionButton = ocrBtn

        let prevBtn = FirstMouseButton(frame: CGRect(x: defaultSize.width - 78, y: defaultSize.height - headerHeight + 7, width: 20, height: 20))
        prevBtn.bezelStyle = .inline
        prevBtn.isBordered = false
        prevBtn.image = NSImage(systemSymbolName: "chevron.up.circle", accessibilityDescription: L10n.tr("上一个文件", "Previous File"))
        prevBtn.contentTintColor = .secondaryLabelColor
        prevBtn.target = self
        prevBtn.action = #selector(handlePrevButtonClicked)
        prevBtn.autoresizingMask = [.minXMargin, .minYMargin]
        prevBtn.setAccessibilityIdentifier("preview.previousButton")
        effectView.addSubview(prevBtn)
        self.prevButton = prevBtn

        let nextBtn = FirstMouseButton(frame: CGRect(x: defaultSize.width - 54, y: defaultSize.height - headerHeight + 7, width: 20, height: 20))
        nextBtn.bezelStyle = .inline
        nextBtn.isBordered = false
        nextBtn.image = NSImage(systemSymbolName: "chevron.down.circle", accessibilityDescription: L10n.tr("下一个文件", "Next File"))
        nextBtn.contentTintColor = .secondaryLabelColor
        nextBtn.target = self
        nextBtn.action = #selector(handleNextButtonClicked)
        nextBtn.autoresizingMask = [.minXMargin, .minYMargin]
        nextBtn.setAccessibilityIdentifier("preview.nextButton")
        effectView.addSubview(nextBtn)
        self.nextButton = nextBtn

        let closeBtn = FirstMouseButton(frame: CGRect(x: defaultSize.width - 28, y: defaultSize.height - headerHeight + 7, width: 20, height: 20))
        closeBtn.bezelStyle = .inline
        closeBtn.isBordered = false
        closeBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.tr("关闭预览", "Close Preview"))
        closeBtn.contentTintColor = .secondaryLabelColor
        closeBtn.target = self
        closeBtn.action = #selector(handleCloseButtonClicked)
        closeBtn.autoresizingMask = [.minXMargin, .minYMargin]
        closeBtn.setAccessibilityIdentifier("preview.closeButton")
        effectView.addSubview(closeBtn)
        self.closeButton = closeBtn

        let bodyRect = CGRect(x: 0, y: 0, width: defaultSize.width, height: defaultSize.height - headerHeight)
        let hostContainer = NSView(frame: bodyRect)
        hostContainer.autoresizingMask = [.width, .height]
        effectView.addSubview(hostContainer)
        self.contentHostContainer = hostContainer

        if let preview = QLPreviewView(frame: hostContainer.bounds, style: .normal) {
            preview.autoresizingMask = [.width, .height]
            preview.autostarts = true
            preview.isHidden = true
            hostContainer.addSubview(preview)
            self.qlPreviewView = preview
        }

        panel.contentView = effectView
        self.previewPanel = panel
        return panel
    }

    private func computePreviewFrame(relativeTo mainPanelFrame: CGRect, size: CGSize) -> CGRect {
        let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(mainPanelFrame) })?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let gap: CGFloat = 12
        var originX = mainPanelFrame.minX - size.width - gap
        if originX < screenFrame.minX + 8 {
            originX = min(screenFrame.maxX - size.width - 8, mainPanelFrame.maxX + gap)
        }
        let originY = min(
            max(screenFrame.minY + 8, mainPanelFrame.midY - size.height / 2),
            screenFrame.maxY - size.height - 8
        )
        return CGRect(origin: CGPoint(x: round(originX), y: round(originY)), size: size)
    }

    private static func downsamplePreviewNSImage(at url: URL, maxPixelDimension: Int) -> NSImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
    }

    private static func imageMetadataSubtitle(for node: FileNode) -> String {
        let sizeStr = ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file)
        guard let src = CGImageSourceCreateWithURL(node.url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int
        else {
            return sizeStr
        }
        return "\(w)×\(h) · \(sizeStr)"
    }

    private static func readSafeTextSnippet(from url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return L10n.tr("无法读取文本内容", "Unable to read text content")
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        if let utf8 = String(data: data, encoding: .utf8) {
            return data.count >= maxBytes
                ? utf8 + "\n\n" + L10n.tr("… (仅预览前 48KB)", "… (Previewing first 48KB only)")
                : utf8
        }
        if let latin = String(data: data, encoding: .isoLatin1) {
            return latin
        }
        return L10n.tr("暂不支持的文本编码", "Unsupported text encoding")
    }
}

// MARK: - Custom Non-Activating Preview Cards

private struct FolderSummaryLoadingView: View {
    let folderName: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(L10n.tr("正在读取「\(folderName)」浅层速览…", "Loading shallow peek for “\(folderName)”…"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FolderQuickPreviewCard: View {
    let summary: FolderQuickSummary
    let onEnterFolder: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.folderName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(
                        L10n.tr(
                            "共 \(summary.totalItemCount) 项（\(summary.subfolderCount) 个子文件夹 · \(summary.fileCount) 个文件）",
                            "\(summary.totalItemCount) items (\(summary.subfolderCount) folders · \(summary.fileCount) files)"
                        )
                    )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.tr("进入此文件夹", "Enter Folder")) {
                    onEnterFolder(summary.folderURL)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            Divider()

            if summary.previewChildren.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text(L10n.tr("此文件夹为空", "Folder is empty"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(summary.previewChildren) { child in
                            HStack(spacing: 7) {
                                Image(systemName: (child.isDirectory && !child.isPackage) ? "folder.fill" : "doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle((child.isDirectory && !child.isPackage) ? Color.accentColor : .secondary)
                                    .frame(width: 14)
                                Text(child.name)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                Spacer()
                                if !(child.isDirectory && !child.isPackage) {
                                    Text(ByteCountFormatter.string(fromByteCount: child.fileSize, countStyle: .file))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                        }
                        if summary.totalItemCount > summary.previewChildren.count {
                            let remainingCount = summary.totalItemCount - summary.previewChildren.count
                            Text(
                                L10n.tr(
                                    "… 还有 \(remainingCount) 个项目未展开",
                                    "… \(remainingCount) more items not shown"
                                )
                            )
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StatusNoticePreviewCard: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TextSnippetPreviewCard: View {
    let title: String
    let badge: String
    let content: String

    var body: some View {
        ScrollView {
            Text(content)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
