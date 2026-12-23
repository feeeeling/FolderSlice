import AppKit
import DragDropKit
import FileIndexEngine
import Foundation
import os
import StorageSettingsKit
import Testing

@Suite("DragDropKit Volume Detection & Conflict Safety Tests")
struct DragDropKitTests {
    @Test("Same-volume drop defaults to move, Option forces copy, and conflict policies never silently overwrite")
    @MainActor
    func sameVolumeAndConflictSafety() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceDragDropTest_\(UUID().uuidString)", isDirectory: true)
        let srcDir = root.appendingPathComponent("Source", isDirectory: true)
        let dstDir = root.appendingPathComponent("Dest", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let srcFile = srcDir.appendingPathComponent("report.txt")
        let existingDstFile = dstDir.appendingPathComponent("report.txt")
        try Data("new_content".utf8).write(to: srcFile)
        try Data("original_protected_content".utf8).write(to: existingDstFile)

        let coordinator = DragDropCoordinator()

        // 1. Same volume without modifiers -> .move, detects conflicting "report.txt"
        let defaultPlan = coordinator.evaluateDrop(urls: [srcFile], into: dstDir, modifiers: [])
        #expect(!defaultPlan.isCrossVolume)
        #expect(defaultPlan.resolvedAction == .move)
        #expect(defaultPlan.conflictingNames == ["report.txt"])

        // 2. Option modifier overrides same-volume action to .copy
        let copyPlan = coordinator.evaluateDrop(urls: [srcFile], into: dstDir, modifiers: [.option])
        #expect(copyPlan.resolvedAction == .copy)

        // 3. Policy .ask refuses to silently overwrite
        await #expect(throws: DragDropError.userCancelled) {
            _ = try await coordinator.commitDrop(plan: copyPlan, policy: .ask)
        }
        #expect(try String(contentsOf: existingDstFile, encoding: .utf8) == "original_protected_content")

        // 4. Policy .keepBoth generates "report (2).txt" and preserves original untouched
        let produced = try await coordinator.commitDrop(plan: copyPlan, policy: .keepBoth)
        #expect(produced.count == 1)
        #expect(produced[0].lastPathComponent == "report (2).txt")
        #expect(try String(contentsOf: existingDstFile, encoding: .utf8) == "original_protected_content")
        #expect(try String(contentsOf: produced[0], encoding: .utf8) == "new_content")
    }

    @Test("createNewFolder avoids collisions, renameItem enforces collision & path-traversal safety, and escapedShellPath quotes spaces & quotes")
    @MainActor
    func folderCreationSafeRenameAndShellPathEscaping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceRenameTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = DragDropCoordinator()

        // 1. Non-colliding folder creation
        let f1 = try coordinator.createNewFolder(in: dir, baseName: "新建文件夹")
        let f2 = try coordinator.createNewFolder(in: dir, baseName: "新建文件夹")
        #expect(f1.lastPathComponent == "新建文件夹")
        #expect(f2.lastPathComponent == "新建文件夹 (2)")

        // 2. Rename validation & collision protection
        let fileA = dir.appendingPathComponent("alpha.txt")
        let fileB = dir.appendingPathComponent("beta.txt")
        try Data("A".utf8).write(to: fileA)
        try Data("B".utf8).write(to: fileB)

        #expect(throws: DragDropError.invalidFileName("   ")) {
            _ = try coordinator.renameItem(at: fileA, to: "   ")
        }
        #expect(throws: DragDropError.invalidFileName("../escape")) {
            _ = try coordinator.renameItem(at: fileA, to: "../escape")
        }
        #expect(throws: DragDropError.invalidFileName("bad:name")) {
            _ = try coordinator.renameItem(at: fileA, to: "bad:name")
        }

        // Colliding target MUST throw renameTargetAlreadyExists and preserve beta.txt untouched
        #expect(throws: DragDropError.renameTargetAlreadyExists(fileB.standardizedFileURL)) {
            _ = try coordinator.renameItem(at: fileA, to: "beta.txt")
        }
        #expect(try String(contentsOf: fileB, encoding: .utf8) == "B")

        let renamed = try coordinator.renameItem(at: fileA, to: "gamma.txt")
        #expect(renamed.lastPathComponent == "gamma.txt")
        #expect(FileManager.default.fileExists(atPath: renamed.path))

        // 3. Shell path escaping
        #expect(DragDropCoordinator.escapedShellPath(for: URL(fileURLWithPath: "/Users/dev/project/file_1.swift")) == "/Users/dev/project/file_1.swift")
        #expect(DragDropCoordinator.escapedShellPath(for: URL(fileURLWithPath: "/Users/dev/My Folder/Bob's Spec.pdf")) == "'/Users/dev/My Folder/Bob'\\''s Spec.pdf'")
    }

    @Test("Regression: Folder cycle / same-parent drop rejection, intra-batch duplicate filename conflict detection, and read-only source Cmd-move fallback")
    @MainActor
    func folderCycleIntraBatchConflictAndReadOnlySourceGuard() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceDragEdgeRegression_\(UUID().uuidString)", isDirectory: true)
        let folderA = root.appendingPathComponent("FolderA", isDirectory: true)
        let childOfA = folderA.appendingPathComponent("Child", isDirectory: true)
        let batchSrc1 = root.appendingPathComponent("Src1", isDirectory: true)
        let batchSrc2 = root.appendingPathComponent("Src2", isDirectory: true)
        let readOnlySrc = root.appendingPathComponent("ReadOnlyMount", isDirectory: true)
        let destDir = root.appendingPathComponent("Dest", isDirectory: true)

        for dir in [folderA, childOfA, batchSrc1, batchSrc2, readOnlySrc, destDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlySrc.path)
            try? FileManager.default.removeItem(at: root)
        }

        let coordinator = DragDropCoordinator()

        // 1. Folder cannot be dropped onto itself or into its own descendant subdirectory
        #expect(coordinator.canAcceptDrop(urls: [folderA], into: folderA) == false)
        #expect(coordinator.canAcceptDrop(urls: [folderA], into: childOfA) == false)

        let cyclePlan = DropOperationPlan(
            sourceURLs: [folderA],
            destinationFolder: childOfA,
            isCrossVolume: false,
            resolvedAction: .copy,
            conflictingNames: []
        )
        await #expect(throws: DragDropError.invalidFileName("FolderA")) {
            _ = try await coordinator.commitDrop(plan: cyclePlan, policy: .keepBoth)
        }

        // 2. Intra-panel drag of a file over its own immediate parent directory is rejected as an inbound drop
        let existingInDest = destDir.appendingPathComponent("local.txt")
        try Data("local".utf8).write(to: existingInDest)
        #expect(coordinator.canAcceptDrop(urls: [existingInDest], into: destDir) == false)

        // 3. Two files with the same name from different source folders in a single drop batch are detected as conflicting!
        let dup1 = batchSrc1.appendingPathComponent("duplicate.png")
        let dup2 = batchSrc2.appendingPathComponent("duplicate.png")
        try Data("img1".utf8).write(to: dup1)
        try Data("img2".utf8).write(to: dup2)

        let batchPlan = coordinator.evaluateDrop(urls: [dup1, dup2], into: destDir, modifiers: [.option])
        #expect(batchPlan.conflictingNames == ["duplicate.png"])

        let committedDupes = try await coordinator.commitDrop(plan: batchPlan, policy: .keepBoth)
        #expect(committedDupes.map(\.lastPathComponent) == ["duplicate.png", "duplicate (2).png"])

        // 4. Holding Command (⌘) when dragging from a read-only source directory safely falls back to .copy
        let roFile = readOnlySrc.appendingPathComponent("installer.pkg")
        try Data("pkg".utf8).write(to: roFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlySrc.path)

        // Only assert if non-root user (where isWritableFile honors 0o555)
        if !FileManager.default.isWritableFile(atPath: readOnlySrc.path) {
            let cmdFromReadOnlyPlan = coordinator.evaluateDrop(urls: [roFile], into: destDir, modifiers: [.command])
            #expect(cmdFromReadOnlyPlan.resolvedAction == .copy)
        }
    }

    @Test("Phase 2 F-20 (TC-DRAG-08): SpringLoadedFolderController 600ms dwell, Space instant acceleration, package/cycle rejection, and origin rollback")
    @MainActor
    func springLoadedFolderStateMachineAndPackageGuard() async {
        let originRoot = URL(fileURLWithPath: "/tmp/WorkspaceRoot")
        let level1URL = URL(fileURLWithPath: "/tmp/WorkspaceRoot/Shots")
        let level2URL = URL(fileURLWithPath: "/tmp/WorkspaceRoot/Shots/Day1")
        let fcpPkgURL = URL(fileURLWithPath: "/tmp/WorkspaceRoot/Project.fcpbundle")

        func makeFolderNode(url: URL, isPackage: Bool = false) -> FileNode {
            FileNode(
                id: url.path,
                url: url,
                name: url.lastPathComponent,
                isDirectory: true,
                isPackage: isPackage,
                isSymlinkOrAlias: false,
                isBrokenLink: false,
                isICloudDataless: false,
                contentTypeIdentifier: isPackage ? "com.apple.package" : "public.folder",
                fileSize: 0,
                modifiedAt: Date(),
                createdAt: Date()
            )
        }

        var recordedSleeps: [Int] = []
        var enteredFolders: [URL] = []
        var armedIDs: [String?] = []

        let spring = SpringLoadedFolderController(delayMilliseconds: 600) { ms in
            await MainActor.run { recordedSleeps.append(ms) }
            try? await Task.sleep(for: .milliseconds(35))
        }
        spring.onArmedFolderChanged = { armedIDs.append($0) }
        spring.onSpringLoadEnterFolder = { enteredFolders.append($0) }

        // 1. Atomic package (.fcpbundle / .app) MUST NEVER spring-load open (TC-PREV-13 / TC-DRAG-08)
        let pkgNode = makeFolderNode(url: fcpPkgURL, isPackage: true)
        #expect(spring.armHover(targetNode: pkgNode, draggedURLs: [URL(fileURLWithPath: "/tmp/in.mov")], currentDirectoryURL: originRoot) == false)

        // 2. Dragging a folder onto itself or its own descendant MUST NEVER spring-load open
        let level1Node = makeFolderNode(url: level1URL)
        let level2Node = makeFolderNode(url: level2URL)
        #expect(spring.armHover(targetNode: level1Node, draggedURLs: [level1URL], currentDirectoryURL: originRoot) == false)
        #expect(spring.armHover(targetNode: level2Node, draggedURLs: [level1URL], currentDirectoryURL: level1URL) == false)

        // 3. Sub-threshold hover cancelled before dwell completes -> 0 entries
        #expect(spring.armHover(targetNode: level1Node, draggedURLs: [URL(fileURLWithPath: "/tmp/clip.mov")], currentDirectoryURL: originRoot) == true)
        spring.cancelHover()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(enteredFolders.isEmpty)

        // 4. Full 600ms dwell enters Level 1, followed by Space-accelerated instant entry into Level 2
        #expect(spring.armHover(targetNode: level1Node, draggedURLs: [URL(fileURLWithPath: "/tmp/clip.mov")], currentDirectoryURL: originRoot) == true)
        for _ in 0 ..< 40 where enteredFolders.isEmpty {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(recordedSleeps.last == 600)
        #expect(enteredFolders == [level1URL.standardizedFileURL])
        #expect(spring.springLoadStepCount == 1)

        // Arm Level 2 and press Space immediately (accelerateImmediately) without waiting
        let slowSpring = SpringLoadedFolderController(delayMilliseconds: 600) { _ in
            try? await Task.sleep(for: .seconds(5))
        }
        var spaceEntered: [URL] = []
        slowSpring.onSpringLoadEnterFolder = { spaceEntered.append($0) }
        #expect(slowSpring.armHover(targetNode: level2Node, draggedURLs: [URL(fileURLWithPath: "/tmp/clip.mov")], currentDirectoryURL: originRoot) == true)
        #expect(slowSpring.accelerateImmediately() == true)
        #expect(spaceEntered == [level2URL.standardizedFileURL])
        #expect(slowSpring.springLoadStepCount == 1)

        // 5. Cancelling drop (ESC / drag exited without commit) returns sessionOriginDirectoryURL for clean rollback
        let rollbackOrigin = slowSpring.endSession(didCommitDrop: false)
        #expect(rollbackOrigin == originRoot.standardizedFileURL)
        #expect(!armedIDs.isEmpty)
    }

    @Test("Phase 2 F-20: Mixed local NSURL + iCloud dataless SliceFilePromiseProvider writers, async materialization, and ESC cancellation")
    @MainActor
    func iCloudFilePromiseMixedBatchMaterializationAndCancellation() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePromiseTest_\(UUID().uuidString)", isDirectory: true)
        let cloudDir = sandbox.appendingPathComponent("iCloudDrive", isDirectory: true)
        let dropDestDir = sandbox.appendingPathComponent("DropTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dropDestDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        #expect(ICloudPlaceholderResolver.logicalFileName(for: URL(fileURLWithPath: "/tmp/.Drone_4K.mov.icloud")) == "Drone_4K.mov")
        #expect(ICloudPlaceholderResolver.logicalFileName(for: URL(fileURLWithPath: "/tmp/.gitignore")) == ".gitignore")

        let localURL1 = cloudDir.appendingPathComponent("local_a.png")
        let localURL2 = cloudDir.appendingPathComponent("local_b.png")
        let placeholderURL = cloudDir.appendingPathComponent(".Drone_4K.mov.icloud")
        let materializedCloudSource = cloudDir.appendingPathComponent("Drone_4K.mov")
        try Data("png_a".utf8).write(to: localURL1)
        try Data("png_b".utf8).write(to: localURL2)
        try Data("icloud_stub".utf8).write(to: placeholderURL)

        let now = Date()
        let nodes: [FileNode] = [
            FileNode(id: localURL1.path, url: localURL1, name: "local_a.png", isDirectory: false, isPackage: false, isSymlinkOrAlias: false, isBrokenLink: false, isICloudDataless: false, contentTypeIdentifier: "public.png", fileSize: 5, modifiedAt: now, createdAt: now),
            FileNode(id: localURL2.path, url: localURL2, name: "local_b.png", isDirectory: false, isPackage: false, isSymlinkOrAlias: false, isBrokenLink: false, isICloudDataless: false, contentTypeIdentifier: "public.png", fileSize: 5, modifiedAt: now, createdAt: now),
            FileNode(id: placeholderURL.path, url: placeholderURL, name: ".Drone_4K.mov.icloud", isDirectory: false, isPackage: false, isSymlinkOrAlias: false, isBrokenLink: false, isICloudDataless: true, contentTypeIdentifier: "public.data", fileSize: 128, modifiedAt: now, createdAt: now),
            FileNode(id: "/tmp/dead", url: URL(fileURLWithPath: "/tmp/dead"), name: "dead_link", isDirectory: false, isPackage: false, isSymlinkOrAlias: true, isBrokenLink: true, isICloudDataless: false, contentTypeIdentifier: "public.data", fileSize: 0, modifiedAt: now, createdAt: now),
        ]

        let coordinator = DragDropCoordinator(
            iCloudMaterializer: { requestedURL in
                #expect(requestedURL == placeholderURL)
                try Data("hydrated_4k_video_stream".utf8).write(to: materializedCloudSource)
                return materializedCloudSource
            }
        )

        // 1. Mixed batch produces 2 direct NSURL writers (Architecture Invariant C priority 1) + 1 SliceFilePromiseProvider (priority 2), dropping broken link
        let writers = coordinator.makePasteboardWriters(for: nodes)
        #expect(writers.count == 3)
        #expect(writers[0].writer is NSURL)
        #expect(writers[1].writer is NSURL)
        let promiseProvider = try #require(writers[2].writer as? SliceFilePromiseProvider)
        #expect(promiseProvider.logicalFileName == "Drone_4K.mov")

        // 2. Async fulfillment materializes cloud file and writes clean "Drone_4K.mov" into target app's drop destination
        let promisedOutputURL = dropDestDir.appendingPathComponent(promiseProvider.logicalFileName)
        try await coordinator.fulfillPromiseForTesting(promiseProvider, to: promisedOutputURL)
        #expect(try String(contentsOf: promisedOutputURL, encoding: .utf8) == "hydrated_4k_video_stream")

        // 3. ESC / cancelAllPendingPromises cleanly aborts in-flight slow download
        let slowCoordinator = DragDropCoordinator(
            iCloudMaterializer: { url in
                try await Task.sleep(for: .seconds(10))
                return url
            }
        )
        let slowWriters = slowCoordinator.makePasteboardWriters(for: [nodes[2]])
        let slowProvider = try #require(slowWriters.first?.writer as? SliceFilePromiseProvider)
        let slowDest = dropDestDir.appendingPathComponent("cancelled_Drone_4K.mov")
        let errorBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        slowProvider.delegate?.filePromiseProvider(slowProvider, writePromiseTo: slowDest) { err in
            errorBox.withLock { $0 = err }
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(slowCoordinator.activePendingPromiseCount == 1)
        slowCoordinator.cancelAllPendingPromises()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(slowCoordinator.activePendingPromiseCount == 0)
        #expect(errorBox.withLock { $0 } is CancellationError)
        #expect(!FileManager.default.fileExists(atPath: slowDest.path))
    }
}
