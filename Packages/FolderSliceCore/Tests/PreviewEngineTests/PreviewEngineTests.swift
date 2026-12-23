import CoreGraphics
import FileIndexEngine
import Foundation
import ImageIO
import PreviewEngine
import StorageSettingsKit
import Testing

@Suite("PreviewEngine Routing & iCloud Dataless Safety Tests", .serialized)
struct PreviewEngineTests {
    private func makeNode(
        name: String,
        isDirectory: Bool = false,
        isPackage: Bool = false,
        isICloudDataless: Bool = false,
        uti: String = "public.data"
    ) -> FileNode {
        let url = URL(fileURLWithPath: "/tmp/\(name)")
        return FileNode(
            id: url.path,
            url: url,
            name: name,
            isDirectory: isDirectory,
            isPackage: isPackage,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: isICloudDataless,
            contentTypeIdentifier: uti,
            fileSize: 1024,
            modifiedAt: Date(),
            createdAt: Date()
        )
    }

    @Test("Renderer router distinguishes iCloud dataless, packages, folders, PDF, media, Markdown, SRT, and QuickLook")
    func rendererRoutingAndDatalessGuard() async {
        let engine = PreviewEngine()

        let datalessVideo = makeNode(name: "footage.mov", isICloudDataless: true, uti: "com.apple.quicktime-movie")
        #expect(engine.resolveRendererKind(for: datalessVideo) == .iCloudPlaceholderNotice)
        // Must NEVER trigger cloud download via QLThumbnailGenerator for dataless nodes
        let datalessThumb = await engine.requestThumbnail(for: datalessVideo, targetSize: CGSize(width: 64, height: 64), scale: 2.0)
        #expect(datalessThumb == nil)

        #expect(engine.resolveRendererKind(for: makeNode(name: "Edit.fcpbundle", isDirectory: true, isPackage: true)) == .packageBundleInspector)
        #expect(engine.resolveRendererKind(for: makeNode(name: "Photos", isDirectory: true)) == .folderSummary)
        #expect(engine.resolveRendererKind(for: makeNode(name: "Spec.pdf", uti: "com.adobe.pdf")) == .pdfDocument)
        #expect(engine.resolveRendererKind(for: makeNode(name: "Clip.mp4", uti: "public.mpeg-4")) == .videoAudioPlayer)
        #expect(engine.resolveRendererKind(for: makeNode(name: "README.md", uti: "net.daringfireball.markdown")) == .markdownRichText)
        #expect(engine.resolveRendererKind(for: makeNode(name: "captions.srt")) == .srtSubtitleTimeline)
        #expect(engine.resolveRendererKind(for: makeNode(name: "poster.png", uti: "public.png")) == .quickLookNative)
    }

    @Test("Thumbnail pipeline caches to memory LRU & disk PNG, coalesces concurrent requests, and evicts cleanly")
    func thumbnailMemoryDiskCacheAndEviction() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceThumbTest_\(UUID().uuidString)", isDirectory: true)
        let cacheDir = sandbox.appendingPathComponent("ThumbCache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // Create a real 64x64 RGBA PNG file on disk
        let pngURL = sandbox.appendingPathComponent("sample.png")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil,
                width: 64,
                height: 64,
                bitsPerComponent: 8,
                bytesPerRow: 256,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let cgImage = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest) == true)

        let attrs = try FileManager.default.attributesOfItem(atPath: pngURL.path)
        let fileSize = (attrs[.size] as? Int64) ?? 512
        let modDate = (attrs[.modificationDate] as? Date) ?? Date()

        let node = FileNode(
            id: pngURL.path,
            url: pngURL,
            name: "sample.png",
            isDirectory: false,
            isPackage: false,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "public.png",
            fileSize: fileSize,
            modifiedAt: modDate,
            createdAt: modDate
        )

        let engine1 = PreviewEngine(cacheDirectoryURL: cacheDir, maxMemoryEntries: 32, maxDiskEntries: 64)

        // Fire 6 concurrent requests for the exact same file
        let images = await withTaskGroup(of: CGImage?.self) { group in
            for _ in 0 ..< 6 {
                group.addTask {
                    await engine1.requestThumbnail(for: node, targetSize: CGSize(width: 48, height: 48), scale: 2.0)
                }
            }
            var out: [CGImage?] = []
            for await img in group {
                out.append(img)
            }
            return out
        }
        #expect(images.compactMap { $0 }.count == 6)

        // Second request hits memory LRU
        let memHit = await engine1.requestThumbnail(for: node, targetSize: CGSize(width: 48, height: 48), scale: 2.0)
        #expect(memHit != nil)
        let diag1 = await engine1.cacheDiagnostics()
        #expect(diag1.memoryEntryCount == 1)
        #expect(diag1.memoryHitCount >= 1)
        #expect(await engine1.diskCacheSizeBytes() > 0)

        // Brand-new PreviewEngine instance hits disk cache without re-decoding original
        let engine2 = PreviewEngine(cacheDirectoryURL: cacheDir)
        let diskHit = await engine2.requestThumbnail(for: node, targetSize: CGSize(width: 48, height: 48), scale: 2.0)
        #expect(diskHit != nil)
        let diag2 = await engine2.cacheDiagnostics()
        #expect(diag2.diskHitCount == 1)

        // Evict wipes both memory and disk cache
        await engine2.evictThumbnailCache(olderThan: nil)
        #expect(await engine2.diskCacheSizeBytes() == 0)
        #expect(await engine2.cacheDiagnostics().memoryEntryCount == 0)
    }

    @Test("TC-PREV-06: Hover preview debounce ignores 20 rapid file sweeps, opens non-activating panel after dwell, and Space mode upgrades cleanly")
    @MainActor
    func hoverPreviewDebounceAndNonActivatingHostLifecycle() async throws {
        @MainActor final class MousePointBox {
            var point = CGPoint(x: 1050, y: 420)
        }
        let mouseBox = MousePointBox() // Inside mainRect, outside preview card
        let host = PreviewHostPanelController()
        host.mouseLocationProvider = { mouseBox.point }
        let engine = PreviewEngine()
        let mainRect = CGRect(x: 900, y: 200, width: 400, height: 560)

        // Rapidly sweep across 20 files without dwelling -> 0 preview flashes even after dwell window elapses post-cancel
        for idx in 0 ..< 20 {
            let node = makeNode(name: "rapid_\(idx).md", uti: "net.daringfireball.markdown")
            host.scheduleHoverPreview(
                for: node,
                relativeTo: mainRect,
                delayMilliseconds: 90,
                previewEngine: engine
            )
            #expect(host.isVisible == false)
        }
        host.cancelHoverPreview(closeIfHoverMode: true)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(host.isVisible == false)

        // Dwell on a folder node beyond threshold -> non-activating hover card appears
        // Use bounded condition polling so cold-boot QLPreviewView/NSPanel creation or high @MainActor CI load never flakes
        let folderNode = makeNode(name: "DesignDocs", isDirectory: true)
        host.scheduleHoverPreview(
            for: folderNode,
            relativeTo: mainRect,
            delayMilliseconds: 90,
            previewEngine: engine
        )
        #expect(host.isVisible == false)
        for _ in 0 ..< 150 where !host.isVisible {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(host.isVisible == true)
        #expect(host.activeTriggerMode == .hoverDebounced)
        #expect(host.activeRendererKind == .folderSummary)
        #expect(host.isPointerInsidePreview == false)

        // Dismiss open .hoverDebounced card deterministically when pointer is outside preview panel,
        // and verify pointer-inside-preview guard preserves hover card when cursor enters preview panel!
        host.cancelHoverPreview(closeIfHoverMode: true)
        #expect(host.isVisible == false)

        // Re-open with simulated cursor inside computed preview card frame -> cancelHoverPreview keeps card open
        mouseBox.point = CGPoint(x: 700, y: 450)
        host.showNodePreview(for: folderNode, mode: .hoverDebounced, relativeTo: mainRect, previewEngine: engine)
        if let livePreviewFrame = host.panelFrame {
            mouseBox.point = CGPoint(x: livePreviewFrame.midX, y: livePreviewFrame.midY)
            host.showNodePreview(for: folderNode, mode: .hoverDebounced, relativeTo: mainRect, previewEngine: engine)
        }
        #expect(host.isPointerInsidePreview == true)
        host.cancelHoverPreview(closeIfHoverMode: true)
        #expect(host.isVisible == true)

        // Move cursor back out of preview card and close, then arm an in-flight hover debounce right before Spacebar upgrade
        mouseBox.point = CGPoint(x: 1050, y: 420)
        host.closePreview()
        host.scheduleHoverPreview(
            for: folderNode,
            relativeTo: mainRect,
            delayMilliseconds: 80,
            previewEngine: engine
        )

        // Upgrade to Spacebar pinned mode on an iCloud dataless node -> cancels in-flight hover task & shows safe notice card
        let dataless = makeNode(name: "cloud_4k.mov", isICloudDataless: true, uti: "com.apple.quicktime-movie")
        host.showNodePreview(for: dataless, mode: .spaceBarPinned, relativeTo: mainRect, previewEngine: engine)
        #expect(host.isVisible == true)
        #expect(host.activeTriggerMode == .spaceBarPinned)
        #expect(host.activeRendererKind == .iCloudPlaceholderNotice)

        // Boundary guard: sub-minimum delay (0ms clamped to 80ms) MUST NOT downgrade .spaceBarPinned even after >80ms elapses WITHOUT cancelHoverPreview!
        host.scheduleHoverPreview(
            for: folderNode,
            relativeTo: mainRect,
            delayMilliseconds: 0,
            previewEngine: engine
        )
        try? await Task.sleep(for: .milliseconds(120))
        #expect(host.isVisible == true)
        #expect(host.activeTriggerMode == .spaceBarPinned)
        #expect(host.activeNode?.id == dataless.id)
        host.cancelHoverPreview(closeIfHoverMode: true)
        #expect(host.isVisible == true)
        #expect(host.activeTriggerMode == .spaceBarPinned)
        #expect(host.activeNode?.id == dataless.id)

        // Verify Task.detached inside .packageBundleInspector preserves L10n.withIsolatedLanguageScope (.en) instead of reverting to global zh-Hans
        let pkgSandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePreviewDetachedL10n_\(UUID().uuidString)", isDirectory: true)
        let fcpURL = pkgSandbox.appendingPathComponent("DetachedScope.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: fcpURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pkgSandbox) }

        let fcpNode = FileNode(
            id: fcpURL.path,
            url: fcpURL,
            name: "DetachedScope.fcpbundle",
            isDirectory: true,
            isPackage: true,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "com.apple.package",
            fileSize: 0,
            modifiedAt: Date(),
            createdAt: Date()
        )
        await L10n.withIsolatedLanguageScope(initial: .en) {
            host.showNodePreview(for: fcpNode, mode: .spaceBarPinned, relativeTo: mainRect, previewEngine: engine)
            for _ in 0 ..< 150 where host.lastLoadedPackageSummary == nil {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(host.lastLoadedPackageSummary?.packageKindLabel == "Final Cut Pro Library Bundle")
        }

        host.closePreview()
        #expect(host.isVisible == false)
        #expect(host.activeNode == nil)
    }

    @Test("Directory-scoped evictThumbnails removes removed-source thumbnails from memory and disk without affecting sibling sources")
    func directoryScopedThumbnailEviction() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceScopedEvict_\(UUID().uuidString)", isDirectory: true)
        let dirA = sandbox.appendingPathComponent("SourceA", isDirectory: true)
        let dirB = sandbox.appendingPathComponent("SourceB", isDirectory: true)
        let cacheDir = sandbox.appendingPathComponent("Cache", isDirectory: true)
        for d in [dirA, dirB, cacheDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandbox) }

        func writeTinyPNG(to url: URL) throws -> FileNode {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try #require(
                CGContext(
                    data: nil,
                    width: 32,
                    height: 32,
                    bitsPerComponent: 8,
                    bytesPerRow: 128,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            let img = try #require(ctx.makeImage())
            let dst = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dst, img, nil)
            #expect(CGImageDestinationFinalize(dst) == true)
            let now = Date()
            return FileNode(
                id: url.path,
                url: url,
                name: url.lastPathComponent,
                isDirectory: false,
                isPackage: false,
                isSymlinkOrAlias: false,
                isBrokenLink: false,
                isICloudDataless: false,
                contentTypeIdentifier: "public.png",
                fileSize: 256,
                modifiedAt: now,
                createdAt: now
            )
        }

        let nodeA = try writeTinyPNG(to: dirA.appendingPathComponent("a.png"))
        let nodeB = try writeTinyPNG(to: dirB.appendingPathComponent("b.png"))

        let engine = PreviewEngine(cacheDirectoryURL: cacheDir)
        #expect(await engine.requestThumbnail(for: nodeA, targetSize: CGSize(width: 48, height: 48), scale: 2.0) != nil)
        #expect(await engine.requestThumbnail(for: nodeB, targetSize: CGSize(width: 48, height: 48), scale: 2.0) != nil)
        #expect(await engine.cacheDiagnostics().memoryEntryCount == 2)

        await engine.evictThumbnails(underDirectory: dirA)
        #expect(await engine.cacheDiagnostics().memoryEntryCount == 1)
        #expect(await engine.diskCacheSizeBytes() > 0)
    }

    @Test("Phase 2 F-19 (TC-PREV-04/11/12/13): Extended routing, GB18030 & 50KB cap, Markdown AST, SRT/VTT timeline, binary SMF MIDI, RAW EXIF, and .fcpbundle inspector")
    func phase2ExtendedPreviewParsersAndInspectors() throws {
        let engine = PreviewEngine()
        #expect(engine.resolveRendererKind(for: makeNode(name: "theme.mid")) == .midiAudioSequence)
        #expect(engine.resolveRendererKind(for: makeNode(name: "symphony.midi", uti: "public.midi-audio")) == .midiAudioSequence)
        #expect(engine.resolveRendererKind(for: makeNode(name: "A7R5_001.ARW")) == .cameraRAWImage)
        #expect(engine.resolveRendererKind(for: makeNode(name: "shoot.dng", uti: "com.adobe.raw-image")) == .cameraRAWImage)
        #expect(engine.resolveRendererKind(for: makeNode(name: "subtitles.vtt")) == .srtSubtitleTimeline)

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase2Preview_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // 1. GB18030 non-UTF-8 Chinese subtitle decoding + >2MB large file 50KB truncation guard
        let gb18030Encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        let chineseSRT = """
        1
        00:00:01,250 --> 00:00:04,500
        欢迎使用文件夹夹专业版
        Welcome to Folder Slice Pro

        2
        00:00:05,000 --> 00:00:08,100
        支持多屏边缘唤醒与非激活预览
        """
        let gbData = try #require(chineseSRT.data(using: gb18030Encoding))
        let gbFileURL = sandbox.appendingPathComponent("gbk_caption.srt")
        try gbData.write(to: gbFileURL)

        let decodedGB = TextEncodingDetector.readAndDecode(from: gbFileURL)
        #expect(decodedGB.encodingName == "GB18030")
        #expect(decodedGB.isTruncated == false)
        #expect(decodedGB.text.contains("欢迎使用文件夹夹专业版"))

        let cues = SRTSubtitleParser.parse(decodedGB.text)
        #expect(cues.count == 2)
        #expect(cues[0].sequenceNumber == 1)
        #expect(abs(cues[0].startSeconds - 1.25) < 0.001)
        #expect(abs(cues[0].endSeconds - 4.50) < 0.001)
        #expect(cues[0].text.contains("Welcome to Folder Slice Pro"))

        // Subtitle keyword filtering & rich-text match highlighting (01-product-and-ux.md §3.4)
        let filteredCues = SRTSubtitleParser.filterCues(cues, matching: "folder slice")
        #expect(filteredCues.map(\.sequenceNumber) == [1])
        let highlightedAttr = SRTSubtitleParser.highlightedSubtitleText(cues[0].text, matching: "Folder Slice")
        let emphasizedRuns = highlightedAttr.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(emphasizedRuns.count == 1)

        let vttCues = SRTSubtitleParser.parse("WEBVTT\n\n00:01:02.500 --> 00:01:05.000 line:90%\nWebVTT 字幕行\n")
        #expect(vttCues.count == 1)
        #expect(abs(vttCues[0].startSeconds - 62.5) < 0.001)

        // > 2MB Markdown file truncated safely at 51,200 bytes without crashing mid-UTF8 sequence
        let hugeChunk = String(repeating: "多屏与上下文感知架构说明行。\n", count: 60_000)
        let hugeURL = sandbox.appendingPathComponent("huge_log.md")
        try Data(hugeChunk.utf8).write(to: hugeURL)
        let truncatedSnippet = TextEncodingDetector.readAndDecode(from: hugeURL)
        #expect(truncatedSnippet.isTruncated == true)
        #expect(truncatedSnippet.encodingName == "UTF-8")
        #expect(truncatedSnippet.text.utf8.count <= 51_200)

        // 2. Structured Markdown Parser (Headings, Fenced Code, Pipe Table, Blockquote, Task List)
        let sampleMD = """
        # Folder Slice v1.0 RC

        > 非激活悬浮双焦点架构

        | 模块 | 状态 |
        | :--- | :---: |
        | TriggerEngine | Ready |
        | PreviewEngine | Ready |

        - [x] 完成多屏外边缘过滤
        - [ ] 进入 Phase 3 创作者工具

        ```swift
        let panel = SlicePanel()
        ```
        """
        let mdBlocks = MarkdownDocumentParser.parse(sampleMD)
        #expect(mdBlocks.contains { if case .heading(_, 1, "Folder Slice v1.0 RC") = $0 { return true }; return false })
        #expect(mdBlocks.contains { if case .blockquote(_, let q) = $0 { return q.contains("双焦点") }; return false })
        #expect(mdBlocks.contains {
            if case .table(_, let headers, let rows) = $0 {
                return headers == ["模块", "状态"] && rows.count == 2
            }
            return false
        })
        #expect(mdBlocks.contains { if case .listItem(_, nil, true, _) = $0 { return true }; return false })
        #expect(mdBlocks.contains { if case .codeBlock(_, "swift", let c) = $0 { return c.contains("SlicePanel") }; return false })

        // 3. Binary Standard MIDI File (SMF Format 1, 2 tracks, 480 TPQN, 150.0 BPM, 3/4 time signature, 2 notes)
        var midiBytes: [UInt8] = [
            // MThd + length 6 + format 1 + 2 tracks + 480 ticks/quarter (0x01E0)
            0x4D, 0x54, 0x68, 0x64, 0x00, 0x00, 0x00, 0x06,
            0x00, 0x01, 0x00, 0x02, 0x01, 0xE0,
        ]
        let track0Events: [UInt8] = [
            // Delta 0, Tempo Meta (0xFF 0x51 0x03) = 400,000 us/qn (0x061A80 -> 150.0 BPM)
            0x00, 0xFF, 0x51, 0x03, 0x06, 0x1A, 0x80,
            // Delta 0, Time Signature (0xFF 0x58 0x04) = 3 / 2^2 (3/4)
            0x00, 0xFF, 0x58, 0x04, 0x03, 0x02, 0x18, 0x08,
            // End of Track
            0x00, 0xFF, 0x2F, 0x00,
        ]
        let track1Events: [UInt8] = [
            // Delta 0, Note On C4 vel 100
            0x00, 0x90, 0x3C, 0x64,
            // Delta 480 (VLQ: 0x83 0x60), Note Off C4
            0x83, 0x60, 0x80, 0x3C, 0x00,
            // Delta 0, Note On E4 vel 96
            0x00, 0x90, 0x40, 0x60,
            // Delta 480 (VLQ: 0x83 0x60), Note Off E4
            0x83, 0x60, 0x80, 0x40, 0x00,
            // End of Track
            0x00, 0xFF, 0x2F, 0x00,
        ]
        midiBytes.append(contentsOf: [0x4D, 0x54, 0x72, 0x6B, 0x00, 0x00, 0x00, UInt8(track0Events.count)])
        midiBytes.append(contentsOf: track0Events)
        midiBytes.append(contentsOf: [0x4D, 0x54, 0x72, 0x6B, 0x00, 0x00, 0x00, UInt8(track1Events.count)])
        midiBytes.append(contentsOf: track1Events)

        let parsedMIDI = try #require(MIDIFileParser.parse(data: Data(midiBytes)))
        #expect(parsedMIDI.format == 1)
        #expect(parsedMIDI.trackCount == 2)
        #expect(parsedMIDI.ticksPerQuarterNote == 480)
        #expect(parsedMIDI.tempoBPM == 150.0)
        #expect(parsedMIDI.timeSignature == "3/4")
        #expect(parsedMIDI.noteEventCount == 2)
        // 960 ticks / 480 tpqn = 2 quarter notes * 0.4s = 0.8s
        #expect(abs(parsedMIDI.estimatedDurationSeconds - 0.8) < 0.01)

        // 4. Camera RAW EXIF Metadata & Downsampled Image Inspector (TC-PREV-12)
        let rawFixtureURL = sandbox.appendingPathComponent("DSC00123.dng")
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil,
                width: 120,
                height: 80,
                bitsPerComponent: 8,
                bytesPerRow: 480,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let sampleImg = try #require(ctx.makeImage())
        let tiffDest = try #require(CGImageDestinationCreateWithURL(rawFixtureURL as CFURL, "public.tiff" as CFString, 1, nil))
        let imageProps: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Sony",
                kCGImagePropertyTIFFModel: "ILCE-7RM5",
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "FE 50mm F1.2 GM",
                kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifExposureTime: 0.004,
                kCGImagePropertyExifISOSpeedRatings: [400],
                kCGImagePropertyExifFocalLength: 50.0,
            ],
        ]
        CGImageDestinationAddImage(tiffDest, sampleImg, imageProps as CFDictionary)
        #expect(CGImageDestinationFinalize(tiffDest) == true)

        #expect(RAWImageInspector.isCameraRAWFile(url: rawFixtureURL, contentTypeIdentifier: "public.tiff") == true)
        let rawMeta = RAWImageInspector.extractMetadata(at: rawFixtureURL)
        #expect(rawMeta.cameraDisplayName == "Sony ILCE-7RM5")
        #expect(rawMeta.lensModel == "FE 50mm F1.2 GM")
        #expect(rawMeta.apertureText == "f/2.8")
        #expect(rawMeta.shutterSpeedText == "1/250s")
        #expect(rawMeta.isoText == "ISO 400")
        #expect(rawMeta.focalLengthText == "50mm")
        #expect(rawMeta.pixelWidth == 120)
        #expect(rawMeta.pixelHeight == 80)
        #expect(RAWImageInspector.decodeDownsampledRAWPreview(at: rawFixtureURL, preferEmbeddedOnly: true) != nil)

        // 5. Atomic Package Bundle Read-Only Inspector (.fcpbundle / .app — TC-PREV-13)
        let fcpBundleURL = sandbox.appendingPathComponent("CommercialEdit.fcpbundle", isDirectory: true)
        let contentsDir = fcpBundleURL.appendingPathComponent("Contents", isDirectory: true)
        let mediaDir = fcpBundleURL.appendingPathComponent("Original Media", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let plistDict: [String: Any] = [
            "CFBundleIdentifier": "com.studio.commercialedit",
            "CFBundleShortVersionString": "10.8",
            "CFBundleVersion": "405000",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))
        try Data(repeating: 0xAB, count: 4096).write(to: mediaDir.appendingPathComponent("ClipA.mov"))

        let pkgSummary = PackageBundleInspector.inspect(at: fcpBundleURL)
        #expect(pkgSummary.packageName == "CommercialEdit.fcpbundle")
        #expect(pkgSummary.bundleIdentifier == "com.studio.commercialedit")
        #expect(pkgSummary.shortVersion == "10.8")
        #expect(pkgSummary.totalSizeBytes >= 4096)
        #expect(!pkgSummary.readOnlyEntries.isEmpty)
    }
}
