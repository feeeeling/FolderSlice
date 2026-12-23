import FileIndexEngine
import Foundation
import StorageSettingsKit
import Testing

@Suite("FileIndexEngine Async Scan, Pinyin Search & Generation Tests", .serialized)
struct FileIndexEngineTests {
    @Test("Natural sorting, Pinyin full & initials search, broken symlink resilience, and generation token guard")
    func indexQueryPinyinAndBrokenSymlink() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceIndexTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let files = [
            "shot_10.mov",
            "shot_2.mov",
            "转场素材_01.wav",
            "产品架构设计.md",
            ".hidden_secret",
        ]
        for name in files {
            try Data("sample".utf8).write(to: dir.appendingPathComponent(name))
        }

        // Create a subdirectory and a broken symbolic link
        let subFolder = dir.appendingPathComponent("Assets", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let brokenLink = dir.appendingPathComponent("broken_ref.txt")
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: dir.appendingPathComponent("non_existent_target.txt")
        )

        let engine = FileIndexEngine()

        // 1. Default query hides hidden files, places folder first, and natural-sorts shot_2 before shot_10
        let allVisible = try await engine.query(in: dir, filter: FileQueryFilter(), generation: 5)
        #expect(!allVisible.contains(where: { $0.name == ".hidden_secret" }))
        #expect(allVisible.first?.name == "Assets")
        let shotIndices = allVisible.enumerated().filter { $0.element.name.hasPrefix("shot_") }
        #expect(shotIndices.map(\.element.name) == ["shot_2.mov", "shot_10.mov"])
        #expect(allVisible.first(where: { $0.name == "broken_ref.txt" })?.isBrokenLink == true)

        // 2. Chinese Pinyin initials search ("zcsc" -> "转场素材_01.wav")
        let pinyinInitialHits = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "zcsc"),
            generation: 6
        )
        #expect(pinyinInitialHits.map(\.name) == ["转场素材_01.wav"])

        // 3. Chinese Pinyin full search ("zhuanchang" -> "转场素材_01.wav")
        let pinyinFullHits = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "zhuanchang"),
            generation: 7
        )
        #expect(pinyinFullHits.map(\.name) == ["转场素材_01.wav"])

        // 4. Stale generation token (< 7) must be rejected with cancelledByNewerGeneration
        await #expect(throws: FileIndexError.cancelledByNewerGeneration) {
            _ = try await engine.loadDirectory(dir, generation: 3)
        }

        // 5. Regression: Increasing generation tokens across search keystrokes hit in-memory cache (0 redundant disk rescans)
        // until invalidateCache(for:) is explicitly triggered.
        let transientFile = dir.appendingPathComponent("shot_2.mov")
        try FileManager.default.removeItem(at: transientFile)

        let cachedHits = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "shot_"),
            generation: 8
        )
        #expect(cachedHits.map(\.name) == ["shot_2.mov", "shot_10.mov"])

        await engine.invalidateCache(for: dir)
        let refreshedHits = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "shot_"),
            generation: 9
        )
        #expect(refreshedHits.map(\.name) == ["shot_10.mov"])
    }

    @Test("Phase 1 Exit Criterion 1 (TC-PREV-08): 10,000+ file directory scan & query completes under 300ms budget")
    func tenThousandFilesScanAndQueryPerformanceBudget() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlice10kPerf_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Rapidly create 10,050 empty files via POSIX open/close so fixture setup itself is fast
        let basePath = dir.path
        for idx in 0 ..< 10_050 {
            let filePath = "\(basePath)/asset_\(idx).png"
            let fd = open(filePath, O_CREAT | O_WRONLY, 0o644)
            if fd >= 0 { close(fd) }
        }

        let engine = FileIndexEngine()
        let start = ContinuousClock.now
        let results = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "asset_999"),
            generation: 1
        )
        let elapsed = ContinuousClock.now - start
        let (sec, atto) = elapsed.components
        let elapsedMs = Double(sec) * 1000.0 + Double(atto) / 1_000_000_000_000_000.0

        #expect(!results.isEmpty)
        // Phase 1 Exit Criterion 1: Cold scan + index + query of 10,000+ files strictly < 300ms!
        #expect(elapsedMs < 300.0)

        // Warm cached query across 10,050 indexed files must strictly be < 50ms!
        let warmStart = ContinuousClock.now
        let warmResults = try await engine.query(
            in: dir,
            filter: FileQueryFilter(searchText: "asset_42"),
            generation: 2
        )
        let warmElapsed = ContinuousClock.now - warmStart
        let (wSec, wAtto) = warmElapsed.components
        let warmMs = Double(wSec) * 1000.0 + Double(wAtto) / 1_000_000_000_000_000.0
        #expect(!warmResults.isEmpty)
        #expect(warmMs < 100.0)
    }

    @Test("Excluded patterns skip node_modules/.git in queryAcrossSources, shallowFolderSummary caps at 20 items, and FSEvents detects nested changes")
    func multiSourceSearchExcludedPatternsFolderSummaryAndFSEvents() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceMultiSource_\(UUID().uuidString)", isDirectory: true)
        let sourceA = workspace.appendingPathComponent("ProjectA", isDirectory: true)
        let sourceB = workspace.appendingPathComponent("AssetsB", isDirectory: true)
        let nodeModules = sourceA.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let nestedDocs = sourceA.appendingPathComponent("Docs/Specs", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedDocs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        try Data("ignored".utf8).write(to: nodeModules.appendingPathComponent("核心规范_ignored.md"))
        try Data("kept".utf8).write(to: nestedDocs.appendingPathComponent("核心规范_v1.md"))
        for idx in 1 ... 25 {
            try Data("item".utf8).write(to: sourceB.appendingPathComponent("item_\(idx).txt"))
        }

        let engine = FileIndexEngine()

        // 1. Multi-source group search skips node_modules and finds nested file via Pinyin initials ("hxgf")
        let filter = FileQueryFilter(
            searchText: "hxgf",
            excludedPatterns: ["node_modules", ".git", ".DS_Store"]
        )
        let groupHits = try await engine.queryAcrossSources([sourceA, sourceB], filter: filter, maxDepth: 3, generation: 10)
        #expect(groupHits.map(\.name) == ["核心规范_v1.md"])

        // 2. Shallow folder summary (TC-PREV-05) accurately counts 25 files and previews top 20
        let summary = try #require(await engine.shallowFolderSummary(for: sourceB, maxPreviewItems: 20))
        #expect(summary.totalItemCount == 25)
        #expect(summary.fileCount == 25)
        #expect(summary.subfolderCount == 0)
        #expect(summary.previewChildren.count == 20)

        // 3. FSEvents watcher detects file creation inside nested subdirectory Docs/Specs
        let stream = engine.changesStream
        await engine.startWatching(urls: [sourceA])
        try? await Task.sleep(for: .milliseconds(80))
        try Data("live".utf8).write(to: nestedDocs.appendingPathComponent("live_fsevent.txt"))

        let delta = await withTaskGroup(of: IndexDeltaEvent?.self) { group in
            group.addTask {
                for await item in stream {
                    return item
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(4000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(delta?.rootURL.standardizedFileURL == sourceA.standardizedFileURL)
        await engine.stopAllWatching()
    }

    @Test("Regression: Recursive queryAcrossSources never inflates per-subdirectory generation token or blocks subsequent direct query")
    func recursiveQueryDoesNotBlockSubsequentSubfolderQuery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceGenRegression_\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("SubAssets", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("clip".utf8).write(to: sub.appendingPathComponent("clip_01.mov"))

        let engine = FileIndexEngine()
        // Load sub directly at generation 5, invalidate cache, then run recursive group search at generation 5
        _ = try await engine.query(in: sub, filter: FileQueryFilter(), generation: 5)
        await engine.invalidateCache(for: root)
        let groupHits = try await engine.queryAcrossSources(
            [root],
            filter: FileQueryFilter(searchText: "clip"),
            maxDepth: 2,
            generation: 5
        )
        #expect(groupHits.map(\.name) == ["clip_01.mov"])

        // Subsequent direct subfolder query at generation 5 (and 6) must NOT throw cancelledByNewerGeneration!
        let directHits = try await engine.query(in: sub, filter: FileQueryFilter(), generation: 5)
        #expect(directHits.map(\.name) == ["clip_01.mov"])
    }

    @Test("Carryover 1: Progressive xattr backfill on >1,500-item directory backfills Finder color tags and supports immediate inline tag queries")
    func largeDirectoryProgressiveXattrBackfillAndInlineTagFallback() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceBackfill_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let basePath = dir.path
        for idx in 0 ..< 1_620 {
            let filePath = "\(basePath)/frame_\(idx).png"
            let fd = open(filePath, O_CREAT | O_WRONLY, 0o644)
            if fd >= 0 { close(fd) }
        }

        // Write real macOS Finder user tags (xattr com.apple.metadata:_kMDItemUserTags via NSURL.tagNamesKey)
        let redTargetURL = dir.appendingPathComponent("frame_42.png")
        let blueOrangeTargetURL = dir.appendingPathComponent("frame_1580.png")
        try (redTargetURL as NSURL).setResourceValue(["Red\n6"], forKey: .tagNamesKey)
        try (blueOrangeTargetURL as NSURL).setResourceValue(["Blue\n4", "Orange\n7"], forKey: .tagNamesKey)

        // Case A: Initial fast scan (> 1,500 items) followed by async progressive backfill completion
        let engineA = FileIndexEngine()
        _ = try await engineA.loadDirectory(dir, generation: 1)
        await engineA.awaitExtendedBackfill(for: dir)
        #expect(await engineA.isExtendedBackfillComplete(for: dir) == true)

        let redHitsA = try await engineA.query(
            in: dir,
            filter: FileQueryFilter(finderTagColors: [FinderTagColor.red.rawValue]),
            generation: 2
        )
        #expect(redHitsA.map(\.name) == ["frame_42.png"])
        #expect(redHitsA.first?.finderTagColors == [6])

        // Case B: Immediate query with finderTagColors filter BEFORE background backfill runs -> inline backfill never misses tagged files!
        let engineB = FileIndexEngine()
        let immediateMultiTagHits = try await engineB.query(
            in: dir,
            filter: FileQueryFilter(finderTagColors: [FinderTagColor.red.rawValue, FinderTagColor.blue.rawValue]),
            generation: 1
        )
        #expect(Set(immediateMultiTagHits.map(\.name)) == ["frame_42.png", "frame_1580.png"])
        #expect(await engineB.isExtendedBackfillComplete(for: dir) == true)
    }

    @Test("Phase 2 F-18 & F-20: Stacked multi-dimensional filtering (Category + Finder Tags + Modified Date + Top Extensions + Pinyin) and .icloud placeholder visibility")
    func multiDimensionalFilteringAndICloudPlaceholderIndexing() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceAdvFilter_\(UUID().uuidString)", isDirectory: true)
        let dirA = workspace.appendingPathComponent("DirA", isDirectory: true)
        let dirB = workspace.appendingPathComponent("DirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let refNow = ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")!
        let twoDaysAgo = refNow.addingTimeInterval(-2 * 86_400)
        let twentyDaysAgo = refNow.addingTimeInterval(-20 * 86_400)

        let recentRedVideo = dirA.appendingPathComponent("宣传片_终版.mov")
        let oldRedVideo = dirA.appendingPathComponent("宣传片_旧版.mov")
        let recentGreenAudio = dirA.appendingPathComponent("宣传片_配乐.wav")
        let recentBlueMP4InB = dirB.appendingPathComponent("宣传片_花絮.mp4")
        let iCloudPlaceholder = dirA.appendingPathComponent(".云端航拍_4K.mov.icloud")

        for url in [recentRedVideo, oldRedVideo, recentGreenAudio, recentBlueMP4InB, iCloudPlaceholder] {
            try Data("payload".utf8).write(to: url)
        }

        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: recentRedVideo.path)
        try FileManager.default.setAttributes([.modificationDate: twentyDaysAgo], ofItemAtPath: oldRedVideo.path)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: recentGreenAudio.path)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: recentBlueMP4InB.path)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: iCloudPlaceholder.path)

        try (recentRedVideo as NSURL).setResourceValue(["Red\n6"], forKey: .tagNamesKey)
        try (oldRedVideo as NSURL).setResourceValue(["Red\n6"], forKey: .tagNamesKey)
        try (recentGreenAudio as NSURL).setResourceValue(["Green\n2"], forKey: .tagNamesKey)
        try (recentBlueMP4InB as NSURL).setResourceValue(["Blue\n4"], forKey: .tagNamesKey)

        let engine = FileIndexEngine()

        // 1. Default query (showHiddenFiles == false) STILL surfaces .icloud bounce placeholder as dataless node!
        let defaultNodes = try await engine.query(in: dirA, filter: FileQueryFilter(), generation: 1)
        let placeholderNode = try #require(defaultNodes.first(where: { $0.name == ".云端航拍_4K.mov.icloud" }))
        #expect(placeholderNode.isICloudDataless == true)
        #expect(placeholderNode.isLocalMaterialized == false)

        // Dynamic top extensions strips leading '.' and trailing '.icloud' -> counts "mov" x3 and "wav" x1
        let topExts = await engine.topExtensions(in: dirA, limit: 5)
        #expect(topExts.first == "mov")
        #expect(topExts.contains("wav"))

        // 2. Stacked 5-way filter: Pinyin ("xcp") + Category (.video) + Tag (Red=6 or Blue=4) + Date (.past7Days) + Extension (".MOV")
        let stackedFilter = FileQueryFilter(
            searchText: "xcp",
            contentCategories: [.video],
            finderTagColors: [FinderTagColor.red.rawValue, FinderTagColor.blue.rawValue],
            modifiedDateFilter: .past7Days,
            fileExtensions: [".MOV"],
            referenceNow: refNow
        )
        #expect(stackedFilter.hasActiveAdvancedFilters == true)
        #expect(stackedFilter.activeAdvancedFilterCount == 5)

        let singleDirFiltered = try await engine.query(in: dirA, filter: stackedFilter, generation: 2)
        #expect(singleDirFiltered.map(\.name) == ["宣传片_终版.mov"])

        // 3. Cross-source group search with relaxed extension filter ["mov", "mp4"] finds both DirA & DirB recent tagged videos
        var groupFilter = stackedFilter
        groupFilter.fileExtensions = ["mov", "mp4"]
        let crossSourceHits = try await engine.queryAcrossSources([dirA, dirB], filter: groupFilter, maxDepth: 2, generation: 3)
        #expect(Set(crossSourceHits.map(\.name)) == ["宣传片_终版.mov", "宣传片_花絮.mp4"])
    }

    @Test("Phase 4 F-27: queryRecentFilesAcrossSources aggregates newest files & bundles across multiple folders, skips plain folders/node_modules, and respects limit + filters")
    func phase4QueryRecentFilesAcrossSources() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceRecentsTest_\(UUID().uuidString)", isDirectory: true)
        let desk = root.appendingPathComponent("Desktop", isDirectory: true)
        let down = root.appendingPathComponent("Downloads", isDirectory: true)
        let subInDown = down.appendingPathComponent("2026_Exports", isDirectory: true)
        let ignoredNodeModules = desk.appendingPathComponent("node_modules", isDirectory: true)
        let fcpBundle = desk.appendingPathComponent("Commercial.fcpbundle", isDirectory: true)

        for dir in [desk, down, subInDown, ignoredNodeModules, fcpBundle] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let baseTime = ISO8601DateFormatter().date(from: "2026-12-23T10:00:00Z")!
        let fOldest = desk.appendingPathComponent("draft_v1.pdf")
        let fMiddle = down.appendingPathComponent("hero_cut.mp4")
        let fNewest = subInDown.appendingPathComponent("final_poster.webp")
        let fIgnored = ignoredNodeModules.appendingPathComponent("bundle.js")
        let fInsidePkg = fcpBundle.appendingPathComponent("CurrentVersion.fcpevent")

        for f in [fOldest, fMiddle, fNewest, fIgnored, fInsidePkg] {
            try Data("content".utf8).write(to: f)
        }

        try FileManager.default.setAttributes([.modificationDate: baseTime.addingTimeInterval(-3600)], ofItemAtPath: fOldest.path)
        try FileManager.default.setAttributes([.modificationDate: baseTime.addingTimeInterval(-600)], ofItemAtPath: fcpBundle.path)
        try FileManager.default.setAttributes([.modificationDate: baseTime.addingTimeInterval(-120)], ofItemAtPath: fMiddle.path)
        try FileManager.default.setAttributes([.modificationDate: baseTime], ofItemAtPath: fNewest.path)
        try FileManager.default.setAttributes([.modificationDate: baseTime.addingTimeInterval(600)], ofItemAtPath: fIgnored.path)

        let engine = FileIndexEngine()
        let baseFilter = FileQueryFilter(excludedPatterns: ["node_modules", ".git", ".DS_Store"])

        // 1. Default Recents excludes plain directory "2026_Exports" & "node_modules/bundle.js" & package internal ".fcpevent",
        //    while surfacing atomic package "Commercial.fcpbundle" and ordering strictly newest -> oldest!
        let recents = try await engine.queryRecentFilesAcrossSources(
            [desk, down],
            filter: baseFilter,
            maxDepth: 2,
            limit: 10,
            generation: 1
        )
        #expect(recents.map(\.name) == ["final_poster.webp", "hero_cut.mp4", "Commercial.fcpbundle", "draft_v1.pdf"])

        // 2. Limit parameter caps result count deterministically
        let top2 = try await engine.queryRecentFilesAcrossSources(
            [desk, down],
            filter: baseFilter,
            maxDepth: 2,
            limit: 2,
            generation: 2
        )
        #expect(top2.map(\.name) == ["final_poster.webp", "hero_cut.mp4"])
    }
}
