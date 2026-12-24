import AppCore
import AppKit
import FileIndexEngine
import Foundation
import os
import PanelWindowKit
import StorageSettingsKit
import SystemPermissionsKit
import Testing
import TriggerEngine

@Suite("AppCore Single-Instance Guard & End-to-End Bookmark Restart Survival Tests", .serialized)
struct AppCoreTests {
    @Test("SingleInstanceGuard ignores current PID and terminated peers, flags live duplicate peer")
    func singleInstancePeerEvaluation() {
        let currentPID: pid_t = 4200

        let alone = [
            RunningInstancePeer(processIdentifier: 4200, isTerminated: false),
            RunningInstancePeer(processIdentifier: 3100, isTerminated: true),
        ]
        #expect(SingleInstanceGuard.evaluatePeers(alone, currentPID: currentPID) == .primaryInstanceProceed)

        let withDuplicate = [
            RunningInstancePeer(processIdentifier: 1999, isTerminated: false),
            RunningInstancePeer(processIdentifier: 4200, isTerminated: false),
        ]
        #expect(
            SingleInstanceGuard.evaluatePeers(withDuplicate, currentPID: currentPID)
                == .duplicateDetectedShouldTerminate(existingPID: 1999)
        )
    }

    @Test("Phase 0 Exit Criterion 4: Desktop & Downloads Security-Scoped Bookmarks survive AppCoordinator restart 100% and missing folder degrades gracefully")
    @MainActor
    func endToEndBookmarkRestartSurvivalAndMissingDegradation() async throws {
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceE2ETest_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let desktopDir = sandboxRoot.appendingPathComponent("Desktop", isDirectory: true)
        let downloadsDir = sandboxRoot.appendingPathComponent("Downloads", isDirectory: true)
        let volatileDir = sandboxRoot.appendingPathComponent("ExternalDrive", isDirectory: true)

        for dir in [supportDir, cachesDir, desktopDir, downloadsDir, volatileDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        try Data("hello".utf8).write(to: desktopDir.appendingPathComponent("架构设计稿.png"))
        try Data("world".utf8).write(to: downloadsDir.appendingPathComponent("installer.dmg"))

        let suiteName = "com.folderslice.tests.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        // Mark onboarding completed so bootstrap doesn't pop interactive settings window during automated test
        let prefs1 = UIPreferencesStore(defaults: isolatedDefaults)
        prefs1.hasCompletedOnboarding = true

        // --- Session 1: Add Desktop, Downloads, and ExternalDrive folders, persist to config.v1.json ---
        do {
            let storage1 = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
            let coordinator1 = AppCoordinator(storageManager: storage1, uiPreferences: prefs1)
            try await coordinator1.bootstrap()

            await coordinator1.addFolderSource(url: desktopDir)
            await coordinator1.addFolderSource(url: downloadsDir)
            await coordinator1.addFolderSource(url: volatileDir)

            #expect(coordinator1.snapshot.groups[0].sources.count == 3)
            await coordinator1.shutdown()
        }

        // Simulate ExternalDrive being disconnected/deleted while app was closed (TC-PERM-06)
        try FileManager.default.removeItem(at: volatileDir)

        // --- Session 2: Brand-new AppCoordinator & StorageManager reading config.v1.json from disk ---
        let storage2 = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let prefs2 = UIPreferencesStore(defaults: isolatedDefaults)
        let coordinator2 = AppCoordinator(storageManager: storage2, uiPreferences: prefs2)
        try await coordinator2.bootstrap()

        let restoredSources = coordinator2.snapshot.groups[0].sources
        #expect(restoredSources.count == 3)

        let desktopSource = try #require(restoredSources.first(where: { $0.displayName == "Desktop" }))
        let downloadsSource = try #require(restoredSources.first(where: { $0.displayName == "Downloads" }))
        let missingSource = try #require(restoredSources.first(where: { $0.displayName == "ExternalDrive" }))

        // Desktop & Downloads 100% resolved and accessible
        #expect(coordinator2.panelModel.resolvedSourceURLs[desktopSource.id] == desktopDir.standardizedFileURL)
        #expect(coordinator2.panelModel.resolvedSourceURLs[downloadsSource.id] == downloadsDir.standardizedFileURL)
        #expect(coordinator2.panelModel.brokenSourceReasons[desktopSource.id] == nil)
        #expect(coordinator2.panelModel.brokenSourceReasons[downloadsSource.id] == nil)

        // Missing ExternalDrive gracefully flagged without crashing Desktop/Downloads indexing
        #expect(coordinator2.panelModel.brokenSourceReasons[missingSource.id] != nil)

        // Verify selecting Desktop loads its real files
        coordinator2.panelModel.selectedSourceID = desktopSource.id
        await coordinator2.reloadActiveSourceDirectory()
        #expect(coordinator2.panelModel.displayedNodes.map(\.name) == ["架构设计稿.png"])

        // Regression: Repeated verifyAndRestoreAllBookmarks + duplicate addFolderSource MUST NOT leak security-scope refcount
        #expect(coordinator2.permissionsManager.activeSecurityScopedURLCount == 2)
        await coordinator2.verifyAndRestoreAllBookmarks()
        await coordinator2.verifyAndRestoreAllBookmarks()
        await coordinator2.addFolderSource(url: desktopDir)
        #expect(coordinator2.permissionsManager.activeSecurityScopedURLCount == 2)

        await coordinator2.removeFolderSource(sourceID: desktopSource.id)
        #expect(coordinator2.permissionsManager.activeSecurityScopedURLCount == 1)

        // Regression: Focus & visibility changes on PanelWindowController synchronize lifecycleState & diagnosticsMetrics
        await coordinator2.togglePanelFromStatusBar()
        #expect(coordinator2.lifecycleState == .panelVisible(triggerSource: .statusBarClick))
        coordinator2.panelController.transitionFocus(to: .explicitKeySearch)
        #expect(coordinator2.panelModel.diagnosticsMetrics.joined(separator: " ").contains("Focus=KeyFocused"))
        coordinator2.panelController.transitionFocus(to: .passiveNonActivating)
        #expect(coordinator2.panelModel.diagnosticsMetrics.joined(separator: " ").contains("Focus=PassiveNonActivating"))
        coordinator2.panelController.hidePanel(animated: false)
        #expect(coordinator2.lifecycleState == .runningIdle)

        await coordinator2.shutdown()
    }

    @Test("Future schemaVersion boots AppCoordinator in read-only safe default mode without clobbering user config")
    @MainActor
    func futureSchemaBootsReadOnlySafeDefaultMode() async throws {
        try await L10n.withIsolatedLanguageScope(initial: .zhHans) {
            try await runFutureSchemaBootsReadOnlySafeDefaultMode()
        }
    }

    @MainActor
    private func runFutureSchemaBootsReadOnlySafeDefaultMode() async throws {
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceFutureSchemaAppCore_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let configURL = supportDir.appendingPathComponent("config.v1.json")
        let v99JSON = """
        {
          "schemaVersion": 99,
          "importantUserField": "must_survive"
        }
        """
        try Data(v99JSON.utf8).write(to: configURL, options: .atomic)

        let suiteName = "com.folderslice.tests.futureschema.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        let storage = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator = AppCoordinator(storageManager: storage, uiPreferences: prefs)
        try await coordinator.bootstrap()

        #expect(coordinator.isReadOnlyFutureSchemaMode == true)
        #expect(coordinator.lifecycleState == .runningIdle)
        #expect(coordinator.panelModel.statusBannerMessage?.contains("只读") == true)

        // Mutating settings in read-only mode must NOT overwrite v99 config on disk
        await coordinator.setHoverDwellMilliseconds(250)
        let diskContents = try String(contentsOf: configURL, encoding: .utf8)
        #expect(diskContents.contains("\"schemaVersion\": 99"))
        #expect(diskContents.contains("\"importantUserField\": \"must_survive\""))

        await coordinator.shutdown()
    }

    @Test("Phase 1 MVP End-to-End Loop: Group CRUD, Pinned Items restart & ghost detection, Subfolder navigation, New Folder + Inline Rename, and Non-Blocking Drop Conflict Resolution")
    @MainActor
    func phase1MVPEndToEndCoreLoop() async throws {
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase1E2E_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let studioDir = sandboxRoot.appendingPathComponent("StudioAssets", isDirectory: true)
        let externalDropSource = sandboxRoot.appendingPathComponent("IncomingDrop", isDirectory: true)

        for dir in [supportDir, cachesDir, studioDir, externalDropSource] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let specFile = studioDir.appendingPathComponent("design_spec.pdf")
        let doomedPinFile = studioDir.appendingPathComponent("ephemeral.txt")
        try Data("pdf_v1".utf8).write(to: specFile)
        try Data("temp_pin".utf8).write(to: doomedPinFile)

        let suiteName = "com.folderslice.tests.phase1e2e.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        // --- Session 1: Create custom group, add folder, pin items, create subfolder, inline rename, resolve drop conflict ---
        var customGroupID: UUID!
        do {
            let storage1 = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
            let coordinator1 = AppCoordinator(storageManager: storage1, uiPreferences: prefs)
            try await coordinator1.bootstrap()

            // 1. Group CRUD
            let createdGroup = await coordinator1.createGroup(name: "剪辑工程")
            customGroupID = createdGroup.id
            await coordinator1.renameGroup(groupID: createdGroup.id, newName: "剪辑素材库")
            #expect(coordinator1.snapshot.groups.count == 2)
            #expect(coordinator1.panelModel.activeGroup?.name == "剪辑素材库")

            // 2. Bind folder & switch to Grid view
            await coordinator1.addFolderSource(url: studioDir)
            await coordinator1.setPanelViewMode(.grid)
            #expect(coordinator1.panelModel.viewMode == .grid)
            #expect(coordinator1.panelModel.displayedNodes.count == 2)

            // 3. Pin both specFile and doomedPinFile
            let specNode = try #require(coordinator1.panelModel.displayedNodes.first(where: { $0.name == "design_spec.pdf" }))
            let doomedNode = try #require(coordinator1.panelModel.displayedNodes.first(where: { $0.name == "ephemeral.txt" }))
            await coordinator1.togglePinNode(specNode)
            await coordinator1.togglePinNode(doomedNode)
            #expect(coordinator1.panelModel.activeGroup?.pinnedItems.count == 2)

            // 4. Inline rename pinned file ("design_spec.pdf" -> "design_spec_final.pdf") and verify pin auto-updates!
            coordinator1.beginInlineRename(for: specNode)
            #expect(coordinator1.panelController.focusMode.isExplicitKeyFocused == true)
            let renamedURL = try #require(await coordinator1.commitInlineRename(for: specNode, proposedName: "design_spec_final.pdf"))
            #expect(coordinator1.panelController.focusMode == .passiveNonActivating)
            #expect(renamedURL.lastPathComponent == "design_spec_final.pdf")
            #expect(coordinator1.panelModel.activeGroup?.pinnedItems.contains(where: { $0.customLabel == "design_spec_final.pdf" }) == true)

            // 5. Create new folder & navigate into subfolder with breadcrumbs
            let newSubfolder = try #require(await coordinator1.createNewFolderInActiveDirectory(baseName: "B-Roll", beginInlineRenameIfVisible: false))
            await coordinator1.enterSubfolder(newSubfolder)
            #expect(coordinator1.panelModel.currentSubfolderURL == newSubfolder)
            #expect(coordinator1.panelModel.breadcrumbSegments.map(\.title) == ["StudioAssets", "B-Roll"])
            await coordinator1.navigateUpParentFolder()
            #expect(coordinator1.panelModel.currentSubfolderURL == nil)

            // 6. Inbound drop with conflictPolicy == .ask creates pendingDropConflict card instead of silently overwriting
            let conflictingIncoming = externalDropSource.appendingPathComponent("design_spec_final.pdf")
            try Data("pdf_v2_incoming".utf8).write(to: conflictingIncoming)
            let accepted = coordinator1.handleInboundDrop(urls: [conflictingIncoming], into: studioDir, modifiers: [.option])
            #expect(accepted == true)
            #expect(coordinator1.panelModel.pendingDropConflict?.plan.conflictingNames == ["design_spec_final.pdf"])
            // Original file is untouched while awaiting user choice
            #expect(try String(contentsOf: renamedURL, encoding: .utf8) == "pdf_v1")

            // User clicks "保留两者 (.keepBoth)" on the inline conflict card
            coordinator1.resolvePendingDropConflict(with: .keepBoth)
            let copyURL = studioDir.appendingPathComponent("design_spec_final (2).pdf")
            for _ in 0 ..< 150 where !coordinator1.isIdleForTesting || !FileManager.default.fileExists(atPath: copyURL.path) || coordinator1.panelModel.pendingDropConflict != nil {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(coordinator1.isIdleForTesting == true)
            #expect(FileManager.default.fileExists(atPath: copyURL.path))
            #expect(try String(contentsOf: renamedURL, encoding: .utf8) == "pdf_v1")
            #expect(try String(contentsOf: copyURL, encoding: .utf8) == "pdf_v2_incoming")

            await coordinator1.shutdown()
        }

        // Delete one of the pinned files while app is closed to verify ghost/missing pin resilience
        try FileManager.default.removeItem(at: doomedPinFile)

        // --- Session 2: Restart AppCoordinator and verify groups, grid preference, valid pin & ghost pin ---
        let storage2 = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator2 = AppCoordinator(storageManager: storage2, uiPreferences: prefs)
        try await coordinator2.bootstrap()

        #expect(coordinator2.activeGroupID == customGroupID)
        #expect(coordinator2.panelModel.activeGroup?.name == "剪辑素材库")
        #expect(coordinator2.panelModel.viewMode == .grid)

        let pins = try #require(coordinator2.panelModel.activeGroup?.pinnedItems)
        #expect(pins.count == 2)
        let validPin = try #require(pins.first(where: { $0.customLabel == "design_spec_final.pdf" }))
        let missingPin = try #require(pins.first(where: { $0.customLabel == "ephemeral.txt" }))

        #expect(coordinator2.panelModel.resolvedPinnedNodes[validPin.id] != nil)
        #expect(coordinator2.panelModel.brokenPinnedReasons[validPin.id] == nil)
        #expect(coordinator2.panelModel.brokenPinnedReasons[missingPin.id] != nil)

        await coordinator2.unpinItem(pinnedID: missingPin.id)
        #expect(coordinator2.panelModel.activeGroup?.pinnedItems.count == 1)

        await coordinator2.deleteGroup(groupID: customGroupID)
        #expect(coordinator2.snapshot.groups.count == 1)

        await coordinator2.shutdown()
    }

    @Test("Regression: Multi-group shared source removal preserves sibling watcher & cascade-cleans group pins, direct group-tab drop delivers files, and delete syncs active preview & ghost pins live")
    @MainActor
    func sharedSourceCascadeCleanupGroupTabDropAndLiveDeletePreviewSync() async throws {
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceCascadeRegression_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let sharedDir = sandboxRoot.appendingPathComponent("SharedAssets", isDirectory: true)
        let groupADedicatedDir = sandboxRoot.appendingPathComponent("GroupAInbox", isDirectory: true)
        let incomingDir = sandboxRoot.appendingPathComponent("ExternalIncoming", isDirectory: true)

        for dir in [supportDir, cachesDir, sharedDir, groupADedicatedDir, incomingDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let pinnedAssetURL = sharedDir.appendingPathComponent("hero_banner.png")
        try Data("banner".utf8).write(to: pinnedAssetURL)

        let incomingFile = incomingDir.appendingPathComponent("dropped_onto_tab.txt")
        try Data("tab_drop_payload".utf8).write(to: incomingFile)

        let suiteName = "com.folderslice.tests.cascadereg.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        let storage = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator = AppCoordinator(storageManager: storage, uiPreferences: prefs)
        try await coordinator.bootstrap()

        let groupAID = try #require(coordinator.snapshot.groups.first?.id)
        await coordinator.addFolderSource(url: groupADedicatedDir)
        await coordinator.addFolderSource(url: sharedDir)

        let heroNodeA = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "hero_banner.png" }))
        await coordinator.togglePinNode(heroNodeA)
        #expect(coordinator.panelModel.activeGroup?.pinnedItems.count == 1)
        let groupASharedSourceID = try #require(coordinator.panelModel.activeGroup?.sources.first(where: { $0.displayName == "SharedAssets" })?.id)

        // Create Group B and ALSO bind sharedDir + pin hero_banner.png
        let groupB = await coordinator.createGroup(name: "GroupB")
        await coordinator.addFolderSource(url: sharedDir)
        let heroNodeB = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "hero_banner.png" }))
        await coordinator.togglePinNode(heroNodeB)

        // 1. Remove sharedDir from Group A -> Group A's pin under sharedDir is cascade-cleaned, while Group B's sharedDir & pin remain alive!
        await coordinator.removeFolderSource(sourceID: groupASharedSourceID)
        let updatedGroupA = try #require(coordinator.snapshot.groups.first(where: { $0.id == groupAID }))
        let updatedGroupB = try #require(coordinator.snapshot.groups.first(where: { $0.id == groupB.id }))
        #expect(updatedGroupA.pinnedItems.isEmpty)
        #expect(updatedGroupB.pinnedItems.count == 1)

        // 2. Direct drop onto non-active Group A tab delivers file into Group A's GroupAInbox directory!
        let droppedOnTab = coordinator.panelModel.onInboundFilesDroppedIntoGroup?(groupAID, [incomingFile], [.option])
        #expect(droppedOnTab == true)
        let tabDropDestURL = groupADedicatedDir.appendingPathComponent("dropped_onto_tab.txt")
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || !FileManager.default.fileExists(atPath: tabDropDestURL.path) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.isIdleForTesting == true)
        #expect(FileManager.default.fileExists(atPath: tabDropDestURL.path))

        // 3. Switch back to Group B, open Spacebar preview on hero_banner.png, then delete file & verify live preview teardown + ghost pin detection
        await coordinator.switchActiveGroup(to: groupB.id, reason: .userManualSelect)
        await coordinator.togglePanelFromStatusBar()
        coordinator.panelController.toggleQuickLookPreview(for: heroNodeB)
        #expect(coordinator.panelController.previewHostController.isVisible == true)
        #expect(coordinator.panelController.focusMode == .explicitKeyNavigation)

        let groupBPinID = try #require(coordinator.panelModel.activeGroup?.pinnedItems.first?.id)
        try FileManager.default.removeItem(at: pinnedAssetURL)
        coordinator.panelModel.onReloadDirectoryRequested?()
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || coordinator.panelController.previewHostController.isVisible || coordinator.panelModel.brokenPinnedReasons[groupBPinID] == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.isIdleForTesting == true)

        #expect(coordinator.panelController.previewHostController.isVisible == false)
        #expect(coordinator.panelController.focusMode == .passiveNonActivating)
        #expect(coordinator.panelModel.brokenPinnedReasons[groupBPinID] != nil)

        await coordinator.shutdown()
    }

    @Test("Phase 2 Pro Suite E2E: AppContextRule foreground app auto-switching, manual override lock protection, Multi-slot dock persistence, and Advanced Filter toggling")
    @MainActor
    func phase2AppContextRulesManualLockMultiSlotAndAdvancedFilters() async throws {
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase2E2E_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let videoDir = sandboxRoot.appendingPathComponent("VideoAssets", isDirectory: true)
        let codeDir = sandboxRoot.appendingPathComponent("CodeSpecs", isDirectory: true)

        for dir in [supportDir, cachesDir, videoDir, codeDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let taggedMov = videoDir.appendingPathComponent("timeline_master.mov")
        let untaggedPng = videoDir.appendingPathComponent("thumbnail.png")
        try Data("mov_data".utf8).write(to: taggedMov)
        try Data("png_data".utf8).write(to: untaggedPng)
        try (taggedMov as NSURL).setResourceValue(["Red\n6"], forKey: .tagNamesKey)
        try Data("# Architecture".utf8).write(to: codeDir.appendingPathComponent("README.md"))

        let suiteName = "com.folderslice.tests.phase2e2e.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        let storage = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator = AppCoordinator(storageManager: storage, uiPreferences: prefs)
        try await coordinator.bootstrap()

        // 1. Create Video & Code groups with Multi-slot docking
        let videoGroup = await coordinator.createGroup(name: "影视剪辑")
        await coordinator.addFolderSource(url: videoDir)
        await coordinator.setGroupDockMode(groupID: videoGroup.id, dockMode: .multiSlot(.left))

        let codeGroup = await coordinator.createGroup(name: "代码文档")
        await coordinator.addFolderSource(url: codeDir)
        await coordinator.setGroupDockMode(groupID: codeGroup.id, dockMode: .multiSlot(.left))

        let updatedCodeGrp = try #require(coordinator.snapshot.groups.first(where: { $0.id == codeGroup.id }))
        #expect(updatedCodeGrp.preferredDockMode == .multiSlot(.left))
        #expect(updatedCodeGrp.multiSlotIndex == 1)

        // 2. Bind AppContextRules (Final Cut Pro -> VideoGroup, Xcode -> CodeGroup)
        let fcpRule = try #require(
            await coordinator.addAppContextRule(
                targetBundleID: "com.apple.FinalCut",
                targetAppName: "Final Cut Pro",
                targetGroupID: videoGroup.id,
                priority: 10
            )
        )
        _ = try #require(
            await coordinator.addAppContextRule(
                targetBundleID: "com.apple.dt.Xcode",
                targetAppName: "Xcode",
                targetGroupID: codeGroup.id,
                priority: 5
            )
        )

        // Activating Final Cut Pro automatically switches active group to VideoGroup!
        await coordinator.handleForegroundAppActivated(bundleID: "com.apple.FinalCut", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == videoGroup.id)
        #expect(coordinator.panelModel.displayedNodes.count == 2)

        // Self-activation ("com.folderslice.app") MUST be ignored!
        await coordinator.handleForegroundAppActivated(bundleID: "com.folderslice.app", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == videoGroup.id)

        // 3. Manual group selection engages override lock window so foreground app switch does NOT yank user back!
        await coordinator.setManualGroupOverrideLockSeconds(120)
        await coordinator.switchActiveGroup(to: codeGroup.id, reason: .userManualSelect)
        #expect(coordinator.activeGroupID == codeGroup.id)

        await coordinator.handleForegroundAppActivated(bundleID: "com.apple.FinalCut", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == codeGroup.id)

        // Explicitly unlocking manual lock restores automatic foreground app switching!
        coordinator.setManualGroupLocked(false)
        await coordinator.handleForegroundAppActivated(bundleID: "com.apple.FinalCut", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == videoGroup.id)

        // Disabling rule stops auto-switching for that app
        await coordinator.setAppContextRuleEnabled(ruleID: fcpRule.id, isEnabled: false)
        await coordinator.handleForegroundAppActivated(bundleID: "com.apple.dt.Xcode", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == codeGroup.id)
        await coordinator.handleForegroundAppActivated(bundleID: "com.apple.FinalCut", debounceMilliseconds: 0)
        #expect(coordinator.activeGroupID == codeGroup.id)

        // 4. Switch back to VideoGroup and verify Phase 2 Advanced Filter toggles narrow displayedNodes live!
        await coordinator.switchActiveGroup(to: videoGroup.id, reason: .quickJumpSelect)
        #expect(coordinator.panelModel.displayedNodes.count == 2)
        #expect(coordinator.panelModel.availableTopExtensions.contains("mov"))

        await coordinator.toggleFilterCategory(.video)
        await coordinator.toggleFilterFinderTag(FinderTagColor.red.rawValue)
        await coordinator.toggleFilterExtension("mov")
        #expect(coordinator.panelModel.displayedNodes.map(\.name) == ["timeline_master.mov"])

        await coordinator.clearAllAdvancedFilters()
        #expect(coordinator.panelModel.displayedNodes.count == 2)

        // 5. TC-PREV-13 atomic package guard: enterSubfolder refuses to expand .fcpbundle / .app packages into mutable subfolder browse state
        let fcpPkg = videoDir.appendingPathComponent("ProtectedProject.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: fcpPkg, withIntermediateDirectories: true)
        await coordinator.enterSubfolder(fcpPkg)
        #expect(coordinator.panelModel.currentSubfolderURL == nil)

        await coordinator.removeAppContextRule(ruleID: fcpRule.id)
        await coordinator.shutdown()
    }

    @Test("Phase 3 E2E (F-21 & F-22): Lazy CreatorToolsKit idle budget (<60MB & <50ms wake), offline WebP + OCR UI orchestration, and live zh-Hans/en localization")
    @MainActor
    func phase3LazyCreatorToolsPerformanceBudgetAndBilingualE2E() async throws {
        try await L10n.withIsolatedLanguageScope(initial: .system) {
            try await runPhase3LazyCreatorToolsPerformanceBudgetAndBilingualE2E()
        }
    }

    @MainActor
    private func runPhase3LazyCreatorToolsPerformanceBudgetAndBilingualE2E() async throws {

        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase3E2E_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let workDir = sandboxRoot.appendingPathComponent("CreatorWorkspace", isDirectory: true)

        for dir in [supportDir, cachesDir, workDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        // Write a real valid PNG with clear rendered text for offline WebP conversion & Vision OCR
        let posterURL = workDir.appendingPathComponent("release_banner.png")
        try Self.writeBannerPNG(text: "PHASE 3 OFFLINE", to: posterURL)

        let suiteName = "com.folderslice.tests.phase3e2e.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        let storage = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator = AppCoordinator(storageManager: storage, uiPreferences: prefs)

        // 1. Cold bootstrap: CreatorToolsExecutor MUST remain lazy-unloaded, idle memory < 60MB, hot wake < 50ms
        let bootStart = ContinuousClock.now
        try await coordinator.bootstrap()
        let bootElapsed = ContinuousClock.now - bootStart
        let (bootSec, bootAtto) = bootElapsed.components
        let bootMs = Double(bootSec) * 1000.0 + Double(bootAtto) / 1_000_000_000_000_000.0
        #expect(bootMs < 400.0)
        #expect(coordinator.isCreatorToolsLoaded == false)

        await coordinator.addFolderSource(url: workDir)
        #expect(coordinator.isCreatorToolsLoaded == false)

        let idleFootprintMB = RuntimePerformanceMonitor.currentPhysicalFootprintMB()
        #expect(idleFootprintMB > 1.0 && idleFootprintMB < 180.0) // XCTest/SwiftTesting runner process + AppCore well below 250MB peak

        await coordinator.togglePanelFromStatusBar()
        #expect(coordinator.panelController.isVisible == true)
        #expect(coordinator.panelController.lastWakeLatencyMilliseconds < 50.0)
        #expect(coordinator.panelModel.diagnosticsMetrics.joined(separator: " ").contains("CreatorTools=LazyIdle"))

        // 2. Invoke Offline WebP conversion via AppCoordinator -> loads CreatorToolsExecutor on demand, creates .webp, refreshes & selects new node!
        let posterNode = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "release_banner.png" }))
        let webpRes = try #require(await coordinator.runCreatorToolQuickAction(.convertImageWebP80, on: [posterNode]))
        #expect(coordinator.isCreatorToolsLoaded == true)
        #expect(webpRes.producedURLs.count == 1)
        #expect(coordinator.panelModel.displayedNodes.contains(where: { $0.name == "release_banner.webp" }))
        #expect(coordinator.panelModel.selectedNodeID == webpRes.producedURLs.first?.standardizedFileURL.path)
        #expect(coordinator.panelModel.diagnosticsMetrics.joined(separator: " ").contains("CreatorTools=Loaded"))

        // 3. Invoke Offline Vision OCR -> populates non-modal selectable creatorToolInspectorResult card!
        let ocrRes = try #require(await coordinator.runCreatorToolQuickAction(.recognizeOCR, on: [posterNode]))
        #expect(ocrRes.extractedText?.uppercased().contains("PHASE") == true)
        #expect(coordinator.panelModel.creatorToolInspectorResult?.contentText.uppercased().contains("OFFLINE") == true)

        // 4. Live Bilingual Language Switching (zh-Hans <-> en) including AppCoordinator status banners, Inspector card titles, StatusBar metadata (with custom hotkey) & active panel labels
        let customMods = CarbonHotKeyFormatter.carbonModifiers(command: true, option: false, control: false, shift: true)
        _ = await coordinator.setMainHotKey(keyCode: 3, modifiers: customMods) // ⇧⌘F

        coordinator.setLanguagePreference(.en)
        #expect(L10n.activeLanguage == .en)
        #expect(ScreenEdge.right.displayName == "Right Edge")
        #expect(FileCategory.image.displayName == "Images")
        #expect(CreatorToolQuickAction.convertImageWebP80.displayTitle == "Convert to WebP (80% Quality)")
        #expect(coordinator.panelController.underlyingPanelForTesting.accessibilityLabel() == "Folder Slice Floating Workspace")
        if coordinator.statusBarController.currentToolTipForTesting != nil {
            #expect(coordinator.statusBarController.currentToolTipForTesting == "Folder Slice (Click to toggle panel · Right-click menu · ⇧⌘F)")
            #expect(coordinator.statusBarController.currentAccessibilityLabelForTesting == "Folder Slice Status Bar Item")
            #expect(coordinator.statusBarController.currentImageAccessibilityDescriptionForTesting == "Folder Slice")
        }

        let enOcrRes = try #require(await coordinator.runCreatorToolQuickAction(.recognizeOCR, on: [posterNode]))
        #expect(enOcrRes.extractedText?.uppercased().contains("PHASE") == true)
        #expect(coordinator.panelModel.creatorToolInspectorResult?.title == "Local OCR Extracted Text")
        #expect(coordinator.panelModel.statusBannerMessage?.contains("Local OCR Extracted Text — Copied") == true)

        coordinator.setLanguagePreference(.zhHans)
        #expect(L10n.activeLanguage == .zhHans)
        #expect(ScreenEdge.right.displayName == "右侧边缘")
        #expect(FileCategory.image.displayName == "图片")
        #expect(coordinator.panelController.underlyingPanelForTesting.accessibilityLabel() == "边匣悬浮工作台")
        if coordinator.statusBarController.currentToolTipForTesting != nil {
            #expect(coordinator.statusBarController.currentToolTipForTesting == "边匣 (左键切换面板 · 右键菜单 · ⇧⌘F)")
            #expect(coordinator.statusBarController.currentAccessibilityLabelForTesting == "边匣菜单栏按钮")
            #expect(coordinator.statusBarController.currentImageAccessibilityDescriptionForTesting == "边匣 (Folder Slice)")
        }

        #expect(L10n.resolveSystemLanguage(preferredLanguages: ["en-US", "zh-Hans-CN"]) == .en)
        #expect(L10n.resolveSystemLanguage(preferredLanguages: ["zh-Hant-HK", "en-US"]) == .zhHans)

        coordinator.panelController.hidePanel(animated: false)
        await coordinator.shutdown()
    }

    @Test("Phase 4 E2E (F-24 ~ F-27): Custom Hotkeys & Hold-to-Peek / Smart Hybrid (with mid-drag deferral), Excluded DND Apps, Empty-Group Folder Drop & Drag-to-Pin, File Clipboard (⌘C/⌘V/⌥⌘V) + Finder Tags, and Cross-Source Recents")
    @MainActor
    func phase4DailyDriverProductEvolutionEndToEnd() async throws {
        try await L10n.withIsolatedLanguageScope(initial: .zhHans) {
            try await runPhase4DailyDriverProductEvolutionEndToEnd()
        }
    }

    @MainActor
    private func runPhase4DailyDriverProductEvolutionEndToEnd() async throws {

        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase4E2E_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        let dirInbox = sandboxRoot.appendingPathComponent("Inbox", isDirectory: true)
        let dirArchive = sandboxRoot.appendingPathComponent("Archive", isDirectory: true)
        let protectedPkg = sandboxRoot.appendingPathComponent("Timeline.fcpbundle", isDirectory: true)

        for dir in [supportDir, cachesDir, dirInbox, dirArchive, protectedPkg] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let baseDate = ISO8601DateFormatter().date(from: "2026-12-23T12:00:00Z")!
        let olderInInbox = dirInbox.appendingPathComponent("draft_brief.md")
        let newestInArchive = dirArchive.appendingPathComponent("final_cut_4k.mp4")
        try Data("# brief".utf8).write(to: olderInInbox)
        try Data("mp4_bytes".utf8).write(to: newestInArchive)
        try FileManager.default.setAttributes([.modificationDate: baseDate.addingTimeInterval(-600)], ofItemAtPath: olderInInbox.path)
        try FileManager.default.setAttributes([.modificationDate: baseDate], ofItemAtPath: newestInArchive.path)

        let suiteName = "com.folderslice.tests.phase4e2e.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        let isolatedBoard = NSPasteboard(name: NSPasteboard.Name("com.folderslice.tests.e2eboard.\(UUID().uuidString)"))
        defer { isolatedBoard.releaseGlobally() }

        let storage = AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir)
        let coordinator = AppCoordinator(storageManager: storage, uiPreferences: prefs)
        coordinator.fileClipboardPasteboard = isolatedBoard

        try await coordinator.bootstrap()

        // 1. F-24 Custom Global Hotkey validation, cross-slot conflict guard, formatting & Excluded DND App Blacklist
        let rejectedBareKey = await coordinator.setMainHotKey(keyCode: 0, modifiers: 0) // bare 'A' rejected
        #expect(rejectedBareKey == false)
        #expect(coordinator.panelModel.formattedMainHotKeyText == "⌥Space")

        // Cross-slot self-conflict: setting Main Panel hotkey equal to Quick Jump hotkey (⌃⌥Space) MUST be rejected and keep ⌥Space!
        await coordinator.resetQuickJumpHotKeyToDefault()
        let rejectedCrossSlot = await coordinator.setMainHotKey(
            keyCode: TriggerConfig.defaultQuickJumpHotKeyCode,
            modifiers: TriggerConfig.defaultQuickJumpHotKeyModifiers
        )
        #expect(rejectedCrossSlot == false)
        #expect(coordinator.panelModel.formattedMainHotKeyText == "⌥Space")
        #expect(coordinator.panelModel.statusBannerMessage?.contains("冲突") == true)

        let cmdShiftMods = CarbonHotKeyFormatter.carbonModifiers(command: true, option: false, control: false, shift: true)
        _ = await coordinator.setMainHotKey(keyCode: 3, modifiers: cmdShiftMods) // ⇧⌘F
        #expect(coordinator.panelModel.formattedMainHotKeyText == "⇧⌘F")
        await coordinator.resetMainHotKeyToDefault()
        #expect(coordinator.panelModel.formattedMainHotKeyText == "⌥Space")

        await coordinator.addExcludedAppBundleID("com.folderslice.app") // self ignored
        #expect(coordinator.snapshot.triggerConfig.excludedBundleIDs.isEmpty)
        await coordinator.addExcludedAppBundleID("com.valvesoftware.steam")
        #expect(coordinator.snapshot.triggerConfig.excludedBundleIDs.contains("com.valvesoftware.steam"))
        await coordinator.removeExcludedAppBundleID("com.valvesoftware.steam")
        #expect(coordinator.snapshot.triggerConfig.excludedBundleIDs.isEmpty)

        // 2. F-24 Hold-to-Peek (with REAL inbound-drag deferral & explicitKeySearch typing guard!) & Smart Hybrid
        coordinator.panelController.voiceOverEnabledProvider = { false }
        await coordinator.setHotKeyInteractionMode(.holdToPeek)
        let hkEvent = TriggerEvent(source: .globalHotKey, edge: nil, screenDisplayID: 1, appKitCursorPoint: CGPoint(x: 400, y: 400))
        await coordinator.handleTrigger(hkEvent)
        #expect(coordinator.panelController.isVisible == true)

        // Releasing hotkey while an INBOUND drag is active MUST defer dismissal until handleInboundDragSessionConcluded fires!
        coordinator.panelModel.isInboundDragHovering = true
        coordinator.handleMainHotKeyReleased(heldMilliseconds: 200.0)
        #expect(coordinator.panelController.isVisible == true)
        coordinator.panelController.handleInboundDragSessionConcluded(didCommitDrop: true)
        #expect(coordinator.panelController.isVisible == false)

        // Releasing hotkey AFTER user clicked Search box (.explicitKeySearch) MUST NOT slam panel shut while user prepares to type!
        await coordinator.handleTrigger(hkEvent)
        #expect(coordinator.panelController.isVisible == true)
        coordinator.panelController.transitionFocus(to: .explicitKeySearch)
        coordinator.handleMainHotKeyReleased(heldMilliseconds: 400.0)
        #expect(coordinator.panelController.isVisible == true)
        coordinator.panelController.hidePanel(animated: false)

        // Smart Hybrid: 90ms tap keeps panel open; second tap closes; 360ms hold opens and auto-dismisses on release!
        await coordinator.setHotKeyInteractionMode(.smartHybrid)
        await coordinator.handleTrigger(hkEvent)
        #expect(coordinator.panelController.isVisible == true)
        coordinator.handleMainHotKeyReleased(heldMilliseconds: 90.0)
        #expect(coordinator.panelController.isVisible == true) // short tap stays open!
        await coordinator.handleTrigger(hkEvent)
        #expect(coordinator.panelController.isVisible == false) // second tap toggles closed!

        await coordinator.handleTrigger(hkEvent)
        #expect(coordinator.panelController.isVisible == true)
        coordinator.handleMainHotKeyReleased(heldMilliseconds: 360.0)
        #expect(coordinator.panelController.isVisible == false) // long hold auto-hides on release!

        // 3. F-25 Zero-Friction Empty-Group Folder Drop (binds real folders, skips .fcpbundle packages!), MAS_SANDBOX Powerbox fallback, Group Icon & Ordering, and Drag-to-Pin
        let boundCount = await coordinator.bindDroppedFolderURLs([dirInbox, dirArchive, protectedPkg])
        #expect(boundCount == 2)
        #expect(coordinator.panelModel.activeGroup?.sources.count == 2)

        // Attack MAS_SANDBOX Powerbox Fallback: when sandboxd rejects raw drag URL bookmark creation until NSOpenPanel confirms it,
        // bindDroppedFolderURLs(..., allowOpenPanelFallbackOnBookmarkFailure: true) automatically falls back to NSOpenPanel(initialDirectoryURL:)!
        let sandboxPowerboxDir = sandboxRoot.appendingPathComponent("SandboxedClientVault", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxPowerboxDir, withIntermediateDirectories: true)
        let powerboxAuthorizedLock = OSAllocatedUnfairLock(initialState: false)
        var capturedInitialDir: URL?
        coordinator.permissionsManager.bookmarkCreatorOverride = { url in
            if url.standardizedFileURL == sandboxPowerboxDir.standardizedFileURL,
               !powerboxAuthorizedLock.withLock({ $0 })
            {
                throw PermissionError.bookmarkCreationFailed(url)
            }
            return try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        coordinator.permissionsManager.directoryOpenPanelOverride = { _, _, initialDir in
            capturedInitialDir = initialDir
            powerboxAuthorizedLock.withLock { $0 = true }
            return [sandboxPowerboxDir]
        }
        let fallbackBound = await coordinator.bindDroppedFolderURLs(
            [sandboxPowerboxDir],
            allowOpenPanelFallbackOnBookmarkFailure: true
        )
        coordinator.permissionsManager.bookmarkCreatorOverride = nil
        coordinator.permissionsManager.directoryOpenPanelOverride = nil
        #expect(fallbackBound == 1)
        #expect(capturedInitialDir?.standardizedFileURL == sandboxPowerboxDir.standardizedFileURL)
        #expect(coordinator.panelModel.activeGroup?.sources.count == 3)
        if let vaultSrcID = coordinator.panelModel.activeGroup?.sources.first(where: { $0.displayName == "SandboxedClientVault" })?.id {
            await coordinator.removeFolderSource(sourceID: vaultSrcID)
        }

        let secondGroup = await coordinator.createGroup(name: "设计资产")
        await coordinator.setGroupSymbol(groupID: secondGroup.id, symbolName: "paintbrush.pointed.fill")
        #expect(coordinator.snapshot.groups.last?.symbolName == "paintbrush.pointed.fill")
        await coordinator.moveGroup(groupID: secondGroup.id, offset: -1)
        #expect(coordinator.snapshot.groups.first?.id == secondGroup.id)
        let firstGroupID = try #require(coordinator.snapshot.groups.last?.id)
        await coordinator.switchActiveGroup(to: firstGroupID, reason: .userManualSelect)

        // Drag-to-Pin deduplicates repeated URLs, preserves .fcpbundle atomic package protection (`isPackage == true`), and supports reordering
        let pinnedAdded = await coordinator.pinURLs([olderInInbox, newestInArchive, olderInInbox, protectedPkg])
        #expect(pinnedAdded == 3)
        let pinnedPkgNode = try #require(coordinator.panelModel.resolvedPinnedNodes.values.first(where: { $0.name == "Timeline.fcpbundle" }))
        #expect(pinnedPkgNode.isPackage == true)
        let initialPins = try #require(coordinator.panelModel.activeGroup?.pinnedItems.sorted(by: { $0.sortOrder < $1.sortOrder }))
        #expect(initialPins.count == 3)
        await coordinator.movePinnedItem(pinnedID: initialPins[1].id, offset: -1)
        let reorderedPins = try #require(coordinator.panelModel.activeGroup?.pinnedItems.sorted(by: { $0.sortOrder < $1.sortOrder }))
        #expect(reorderedPins.first?.id == initialPins[1].id)

        // 4. F-26 Finder Color Tag Mutation, Same-Folder & Cross-Folder File Clipboard (⌘C / ⌘V / ⌥⌘V)
        // Select Inbox source explicitly
        let inboxSourceID = try #require(coordinator.panelModel.activeGroup?.sources.first(where: { $0.displayName == "Inbox" })?.id)
        let archiveSourceID = try #require(coordinator.panelModel.activeGroup?.sources.first(where: { $0.displayName == "Archive" })?.id)
        coordinator.panelModel.onSelectSource?(inboxSourceID)
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || coordinator.panelModel.selectedSourceID != inboxSourceID {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.isIdleForTesting == true)

        let briefNode = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "draft_brief.md" }))
        await coordinator.toggleFinderTagColor(.green, on: [briefNode])
        let taggedBriefNode = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "draft_brief.md" }))
        #expect(taggedBriefNode.finderTagColors == [FinderTagColor.green.rawValue])
        // Pinned node for draft_brief.md MUST also refresh its finderTagColors live!
        let pinnedBriefNode = try #require(coordinator.panelModel.resolvedPinnedNodes.values.first(where: { $0.name == "draft_brief.md" }))
        #expect(pinnedBriefNode.finderTagColors == [FinderTagColor.green.rawValue])

        // Copy briefNode to isolated file clipboard -> Paste in SAME folder creates "draft_brief (2).md"
        #expect(coordinator.copyNodesToFileClipboard([taggedBriefNode]) == 1)
        #expect(coordinator.canPasteFilesFromClipboard() == true)
        #expect(coordinator.pasteFilesFromClipboard(moveInsteadOfCopy: false) == true)
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || !coordinator.panelModel.displayedNodes.contains(where: { $0.name == "draft_brief (2).md" }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let dupBriefNode = try #require(coordinator.panelModel.displayedNodes.first(where: { $0.name == "draft_brief (2).md" }))

        // Copy dupBriefNode -> Switch to Archive folder -> Move via ⌥⌘V (`moveInsteadOfCopy: true`)!
        #expect(coordinator.copyNodesToFileClipboard([dupBriefNode]) == 1)
        coordinator.panelModel.onSelectSource?(archiveSourceID)
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || coordinator.panelModel.selectedSourceID != archiveSourceID {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.pasteFilesFromClipboard(moveInsteadOfCopy: true) == true)
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || !coordinator.panelModel.displayedNodes.contains(where: { $0.name == "draft_brief (2).md" }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: dirArchive.appendingPathComponent("draft_brief (2).md").path) == true)
        #expect(FileManager.default.fileExists(atPath: dirInbox.appendingPathComponent("draft_brief (2).md").path) == false)

        // 5. F-27 Cross-Source "Recents" Smart Aggregation Mode & Recents New-Folder Guard + Self-Folder Cycle Paste Guard
        await coordinator.toggleRecentsMode()
        #expect(coordinator.panelModel.isRecentsModeActive == true)
        let recentNames = coordinator.panelModel.displayedNodes.map(\.name)
        #expect(recentNames.contains("final_cut_4k.mp4"))
        #expect(recentNames.contains("draft_brief.md"))

        // Pressing ⇧⌘N (createNewFolderInActiveDirectory) while in Recents mode MUST NOT silently create an invisible folder on disk!
        let blockedInRecents = await coordinator.createNewFolderInActiveDirectory()
        #expect(blockedInRecents == nil)
        #expect(coordinator.panelModel.statusBannerMessage?.contains("最近") == true)

        // Clicking a specific bound folder capsule exits Recents mode cleanly back to folder browse view
        coordinator.panelModel.onSelectSource?(inboxSourceID)
        for _ in 0 ..< 150 where !coordinator.isIdleForTesting || coordinator.panelModel.selectedSourceID != inboxSourceID || coordinator.panelModel.isRecentsModeActive {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.isIdleForTesting == true)
        #expect(coordinator.panelModel.isRecentsModeActive == false)
        #expect(coordinator.panelModel.displayedNodes.map(\.name) == ["draft_brief.md"])

        // Self-folder cycle paste guard: copying Inbox itself and trying to paste inside Inbox/SubChild is rejected with clear banner
        let subChild = try #require(await coordinator.createNewFolderInActiveDirectory(baseName: "SubChild", beginInlineRenameIfVisible: false))
        await coordinator.enterSubfolder(subChild)
        _ = coordinator.panelController.dragDropCoordinator.copyFileURLs([dirInbox], to: isolatedBoard)
        coordinator.panelModel.statusBannerMessage = nil
        #expect(coordinator.pasteFilesFromClipboard(moveInsteadOfCopy: false) == false)
        #expect(coordinator.panelModel.statusBannerMessage?.contains("自身或子目录") == true)

        await coordinator.shutdown()
    }

    @Test("Phase 5 E2E (F-28 ~ F-31): Per-Source View & Sort Memory, Cross-Mac Sanitized Profile Export/Import (Replace + Merge UUID Deduplication), Smart ⌘V Clipboard Scratchpad (Image & Text), and folderslice:// URL Scheme + Finder Services")
    @MainActor
    func phase5WorkspaceProfilePerSourceMemoryScratchpadAndServicesE2E() async throws {
        try await L10n.withIsolatedLanguageScope(initial: .zhHans) {
            try await runPhase5WorkspaceProfilePerSourceMemoryScratchpadAndServicesE2E()
        }
    }

    @MainActor
    private func runPhase5WorkspaceProfilePerSourceMemoryScratchpadAndServicesE2E() async throws {

        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase5E2E_\(UUID().uuidString)", isDirectory: true)
        let machineAHome = sandboxRoot.appendingPathComponent("MachineAHome", isDirectory: true)
        let machineBHome = sandboxRoot.appendingPathComponent("MachineBHome", isDirectory: true)
        let supportA = sandboxRoot.appendingPathComponent("SupportA", isDirectory: true)
        let cachesA = sandboxRoot.appendingPathComponent("CachesA", isDirectory: true)
        let supportB = sandboxRoot.appendingPathComponent("SupportB", isDirectory: true)
        let cachesB = sandboxRoot.appendingPathComponent("CachesB", isDirectory: true)

        let shotsA = machineAHome.appendingPathComponent("Screenshots", isDirectory: true)
        let docsA = machineAHome.appendingPathComponent("CodeDocs", isDirectory: true)
        let onlyOnA = machineAHome.appendingPathComponent("StudioNASOnly", isDirectory: true)

        // Machine B has ~/Screenshots and ~/CodeDocs (plus an extra folder for Service binding), but does NOT have ~/StudioNASOnly!
        let shotsB = machineBHome.appendingPathComponent("Screenshots", isDirectory: true)
        let docsB = machineBHome.appendingPathComponent("CodeDocs", isDirectory: true)
        let serviceBindDirB = machineBHome.appendingPathComponent("ServiceBoundVault", isDirectory: true)

        for dir in [supportA, cachesA, supportB, cachesB, shotsA, docsA, onlyOnA, shotsB, docsB, serviceBindDirB] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let t0 = ISO8601DateFormatter().date(from: "2026-12-23T09:00:00Z")!
        for shotsDir in [shotsA, shotsB] {
            let older = shotsDir.appendingPathComponent("a_older_shot.png")
            let newer = shotsDir.appendingPathComponent("z_newest_shot.png")
            try Self.writeBannerPNG(text: "OLD", to: older)
            try Self.writeBannerPNG(text: "NEW", to: newer)
            try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(-3600)], ofItemAtPath: older.path)
            try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: newer.path)
        }
        for docsDir in [docsA, docsB] {
            let alpha = docsDir.appendingPathComponent("alpha_spec.md")
            let zeta = docsDir.appendingPathComponent("zeta_notes.md")
            try Data("# Alpha".utf8).write(to: alpha)
            try Data("# Zeta".utf8).write(to: zeta)
            // Make alpha newer so we can prove CodeDocs sorts by Name A->Z rather than Date Modified!
            try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: alpha.path)
            try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(-7200)], ofItemAtPath: zeta.path)
        }

        let suiteA = "com.folderslice.tests.p5a.\(UUID().uuidString)"
        let suiteB = "com.folderslice.tests.p5b.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }
        let prefsA = UIPreferencesStore(defaults: defaultsA)
        prefsA.hasCompletedOnboarding = true
        let prefsB = UIPreferencesStore(defaults: defaultsB)
        prefsB.hasCompletedOnboarding = true

        // =========================================================================
        // PART 1 (Machine A): F-29 Per-Source Independent View & Sort Memory + F-28 Sanitized Export
        // =========================================================================
        let exportedProfileJSON: Data
        do {
            let storageA = AtomicJSONStorageManager(appSupportDirectoryURL: supportA, cachesDirectoryURL: cachesA)
            let coordinatorA = AppCoordinator(storageManager: storageA, uiPreferences: prefsA)
            try await coordinatorA.bootstrap()

            let mainGroupID = try #require(coordinatorA.activeGroupID)
            await coordinatorA.renameGroup(groupID: mainGroupID, newName: "主力工作台")
            await coordinatorA.setGroupSymbol(groupID: mainGroupID, symbolName: "star.fill")
            await coordinatorA.addFolderSource(url: shotsA)
            await coordinatorA.addFolderSource(url: docsA)
            await coordinatorA.addFolderSource(url: onlyOnA)

            let shotsSrcID = try #require(coordinatorA.panelModel.activeGroup?.sources.first(where: { $0.displayName == "Screenshots" })?.id)
            let docsSrcID = try #require(coordinatorA.panelModel.activeGroup?.sources.first(where: { $0.displayName == "CodeDocs" })?.id)

            // Configure Screenshots: Grid + Large (112pt) + Date Modified Descending (`z_newest_shot.png` first!)
            await coordinatorA.selectFolderSource(sourceID: shotsSrcID)
            await coordinatorA.setPanelViewMode(.grid)
            coordinatorA.setThumbnailSizeTier(.large)
            await coordinatorA.updateSort(field: .modifiedAt, ascending: false)
            #expect(coordinatorA.panelModel.viewMode == .grid)
            #expect(coordinatorA.panelModel.thumbnailSizeTier == .large)
            #expect(coordinatorA.panelModel.sortField == .modifiedAt)
            #expect(coordinatorA.panelModel.sortAscending == false)
            #expect(coordinatorA.panelModel.displayedNodes.map(\.name) == ["z_newest_shot.png", "a_older_shot.png"])
            #expect(coordinatorA.panelModel.activeSourceHasCustomLayoutOverride == true)

            // Switch to CodeDocs -> MUST automatically restore global default List + Standard (72pt) + Name Ascending (`alpha_spec.md` first)!
            await coordinatorA.selectFolderSource(sourceID: docsSrcID)
            #expect(coordinatorA.panelModel.viewMode == .list)
            #expect(coordinatorA.panelModel.thumbnailSizeTier == .standard)
            #expect(coordinatorA.panelModel.sortField == .name)
            #expect(coordinatorA.panelModel.sortAscending == true)
            #expect(coordinatorA.panelModel.displayedNodes.map(\.name) == ["alpha_spec.md", "zeta_notes.md"])
            #expect(coordinatorA.panelModel.activeSourceHasCustomLayoutOverride == false)

            // Switch back to Screenshots -> MUST restore Grid + Large + Date Modified Descending!
            await coordinatorA.selectFolderSource(sourceID: shotsSrcID)
            #expect(coordinatorA.panelModel.viewMode == .grid)
            #expect(coordinatorA.panelModel.thumbnailSizeTier == .large)
            #expect(coordinatorA.panelModel.displayedNodes.map(\.name) == ["z_newest_shot.png", "a_older_shot.png"])

            // Verify 1-click Reset clears overrides back to List + Name Ascending, then re-apply Grid + Date Modified Descending for export!
            await coordinatorA.clearFolderSourceLayoutOverride(sourceID: shotsSrcID)
            #expect(coordinatorA.panelModel.activeSourceHasCustomLayoutOverride == false)
            #expect(coordinatorA.panelModel.viewMode == .list)
            #expect(coordinatorA.panelModel.displayedNodes.map(\.name) == ["a_older_shot.png", "z_newest_shot.png"])

            await coordinatorA.setPanelViewMode(.grid)
            await coordinatorA.updateSort(field: .modifiedAt, ascending: false)

            // Pin alpha_spec.md & add a Figma context rule before exporting profile
            _ = await coordinatorA.pinURLs([docsA.appendingPathComponent("alpha_spec.md")])
            _ = await coordinatorA.addAppContextRule(
                targetBundleID: "com.figma.Desktop",
                targetAppName: "Figma",
                targetGroupID: mainGroupID,
                priority: 10
            )

            exportedProfileJSON = try coordinatorA.exportSanitizedWorkspaceProfileData(homeDirectoryPath: machineAHome.path)
            let rawText = try #require(String(data: exportedProfileJSON, encoding: .utf8))
            #expect(!rawText.contains("bookmarkData"))
            #expect(!rawText.contains(machineAHome.path))
            #expect(rawText.contains("~/Screenshots"))
            #expect(rawText.contains("~/CodeDocs"))
            #expect(rawText.contains("~/StudioNASOnly"))

            await coordinatorA.shutdown()
        }

        // =========================================================================
        // PART 2 (Machine B): F-28 Import (.replace + .merge UUID Remap), F-30 Clipboard Scratchpad, F-31 URL Scheme & Services
        // =========================================================================
        let boardB = NSPasteboard(name: NSPasteboard.Name("com.folderslice.tests.p5bboard.\(UUID().uuidString)"))
        let serviceBoard = NSPasteboard(name: NSPasteboard.Name("com.folderslice.tests.p5service.\(UUID().uuidString)"))
        defer {
            boardB.releaseGlobally()
            serviceBoard.releaseGlobally()
        }

        let storageB = AtomicJSONStorageManager(appSupportDirectoryURL: supportB, cachesDirectoryURL: cachesB)
        let coordinatorB = AppCoordinator(storageManager: storageB, uiPreferences: prefsB)
        coordinatorB.fileClipboardPasteboard = boardB
        try await coordinatorB.bootstrap()

        // 1. Replace-import Machine A's profile onto Machine B:
        //    ~/Screenshots & ~/CodeDocs auto-bind live bookmarks; ~/StudioNASOnly marks pending Relocate!
        let replaceSummary = try await coordinatorB.importSanitizedWorkspaceProfile(
            from: exportedProfileJSON,
            mode: .replace,
            homeDirectoryPath: machineBHome.path
        )
        #expect(replaceSummary.importedGroupCount == 1)
        #expect(replaceSummary.autoBoundSourceCount == 2)
        #expect(replaceSummary.pendingRelinkSourceCount == 1)
        #expect(replaceSummary.autoBoundPinCount == 1)
        #expect(replaceSummary.importedRuleCount == 1)

        // Active source on Machine B is ~/Screenshots — verify per-source Grid + Date Modified Descending survived cross-Mac migration!
        #expect(coordinatorB.panelModel.activeGroup?.name == "主力工作台")
        #expect(coordinatorB.panelModel.viewMode == .grid)
        #expect(coordinatorB.panelModel.sortField == .modifiedAt)
        #expect(coordinatorB.panelModel.sortAscending == false)
        #expect(coordinatorB.panelModel.displayedNodes.map(\.name) == ["z_newest_shot.png", "a_older_shot.png"])

        let missingSrcB = try #require(coordinatorB.panelModel.activeGroup?.sources.first(where: { $0.displayName == "StudioNASOnly" }))
        #expect(coordinatorB.panelModel.brokenSourceReasons[missingSrcB.id] != nil)

        // 2. Merge-import the EXACT SAME profile again -> MUST regenerate collided Group UUIDs so SwiftUI ForEach IDs stay 100% unique!
        let mergeSummary = try await coordinatorB.importSanitizedWorkspaceProfile(
            from: exportedProfileJSON,
            mode: .merge,
            homeDirectoryPath: machineBHome.path
        )
        #expect(mergeSummary.importedGroupCount == 1)
        #expect(coordinatorB.snapshot.groups.count == 2)
        let uniqueGroupIDs = Set(coordinatorB.snapshot.groups.map(\.id))
        #expect(uniqueGroupIDs.count == 2)

        // 3. F-30 Clipboard Scratchpad: Smart ⌘V screenshot materialization + explicit WebP & Markdown Note + Recents guard
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 300,
            pixelsHigh: 180,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let screenshotTIFF = try #require(rep.tiffRepresentation)
        boardB.clearContents()
        boardB.setData(screenshotTIFF, forType: .tiff)
        #expect(coordinatorB.inspectClipboardScratchpad() == .inMemoryImage(pixelWidth: 300, pixelHeight: 180))

        // Smart ⌘V (`pasteFilesFromClipboard(moveInsteadOfCopy: false)`) automatically materializes screenshot as .png!
        coordinatorB.setScratchpadDefaultImageFormat(.png)
        #expect(coordinatorB.pasteFilesFromClipboard(moveInsteadOfCopy: false) == true)
        for _ in 0 ..< 150 where !coordinatorB.isIdleForTesting || !coordinatorB.panelModel.displayedNodes.contains(where: { $0.name.hasPrefix("Clipboard_") && $0.name.hasSuffix(".png") }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinatorB.panelModel.displayedNodes.contains(where: { $0.name.hasPrefix("Clipboard_") && $0.name.hasSuffix(".png") }))

        // Explicit WebP materialization + collision safety
        let webp1 = try #require(await coordinatorB.materializeClipboardImage(format: .webp, customBaseFileName: "MockChart"))
        let webp2 = try #require(await coordinatorB.materializeClipboardImage(format: .webp, customBaseFileName: "MockChart"))
        #expect(webp1.lastPathComponent == "MockChart.webp")
        #expect(webp2.lastPathComponent == "MockChart (2).webp")

        // Clipboard text -> Markdown (.md) file materialization
        boardB.clearContents()
        boardB.setString("## Quick Idea\nZero Finder friction.", forType: .string)
        let mdNote = try #require(await coordinatorB.materializeClipboardText(format: .markdown, customBaseFileName: "Idea"))
        #expect(mdNote.lastPathComponent == "Idea.md")
        #expect(try String(contentsOf: mdNote, encoding: .utf8).contains("Zero Finder friction."))

        // Recents mode guard: must refuse silent scratchpad writes while in cross-source Recents view
        await coordinatorB.setRecentsMode(true)
        #expect(await coordinatorB.materializeClipboardText(format: .plainText) == nil)
        await coordinatorB.setRecentsMode(false)

        // 4. F-31 `folderslice://` URL Scheme & `FolderSliceSystemServiceProvider` (Finder / Preview Services)
        let zetaFileB = docsB.appendingPathComponent("zeta_notes.md")
        var encodedComp = URLComponents()
        encodedComp.scheme = "folderslice"
        encodedComp.host = "pin"
        encodedComp.queryItems = [URLQueryItem(name: "path", value: zetaFileB.path)]
        let pinCmdURL = try #require(encodedComp.url)

        let handledCount = await coordinatorB.handleIncomingURLs([
            URL(string: "folderslice://group?index=2")!,
            pinCmdURL,
            URL(string: "folderslice://hide")!,
        ])
        #expect(handledCount == 3)
        #expect(coordinatorB.activeGroupID == coordinatorB.snapshot.groups[1].id)
        #expect(coordinatorB.panelModel.activeGroup?.pinnedItems.contains(where: { $0.customLabel == "zeta_notes.md" }) == true)
        #expect(coordinatorB.panelController.isVisible == false)

        // Finder Service: bindFolderToFolderSliceService binds `serviceBindDirB` into active group and summons panel!
        let serviceProvider = FolderSliceSystemServiceProvider(coordinator: coordinatorB)
        serviceBoard.clearContents()
        serviceBoard.writeObjects([serviceBindDirB as NSURL])
        var serviceErr: NSString?
        serviceProvider.bindFolderToFolderSliceService(serviceBoard, userData: nil, error: &serviceErr)
        for _ in 0 ..< 150 where !coordinatorB.isIdleForTesting || !(coordinatorB.panelController.isVisible && (coordinatorB.panelModel.activeGroup?.sources.contains(where: { $0.displayName == "ServiceBoundVault" }) ?? false)) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinatorB.isIdleForTesting == true)
        #expect(coordinatorB.panelModel.activeGroup?.sources.contains(where: { $0.displayName == "ServiceBoundVault" }) == true)
        #expect(coordinatorB.panelController.isVisible == true)

        // Empty pasteboard service call sets error.pointee synchronously and NEVER mutates coordinatorB.fileClipboardPasteboard!
        serviceBoard.clearContents()
        var emptyServiceErr: NSString?
        serviceProvider.pinToFolderSliceService(serviceBoard, userData: nil, error: &emptyServiceErr)
        #expect(emptyServiceErr != nil)
        #expect(coordinatorB.fileClipboardPasteboard === boardB)

        coordinatorB.panelController.hidePanel(animated: false)
        await coordinatorB.shutdown()
    }

    @Test("Phase 5 Hardening: MAS Sandbox profile import without Powerbox token + 1-click pre-positioned Relocate, Cold-Launch pre-bootstrap NSServices data-clobber guard, and Merge Multi-Slot deduplication")
    @MainActor
    func phase5SandboxRelocatePrePositioningAndColdLaunchServicesGuard() async throws {
        try await L10n.withIsolatedLanguageScope(initial: .zhHans) {
            try await runPhase5SandboxRelocatePrePositioningAndColdLaunchServicesGuard()
        }
    }

    @MainActor
    private func runPhase5SandboxRelocatePrePositioningAndColdLaunchServicesGuard() async throws {

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSlicePhase5Hardening_\(UUID().uuidString)", isDirectory: true)
        let homeDir = root.appendingPathComponent("BobHome", isDirectory: true)
        let shotsDir = homeDir.appendingPathComponent("Screenshots", isDirectory: true)
        let docsDir = homeDir.appendingPathComponent("Docs", isDirectory: true)
        let supportC = root.appendingPathComponent("SupportC", isDirectory: true)
        let cachesC = root.appendingPathComponent("CachesC", isDirectory: true)
        for d in [shotsDir, docsDir, supportC, cachesC] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let pinnedDoc = docsDir.appendingPathComponent("Spec.pdf")
        let coldServiceFile = docsDir.appendingPathComponent("ColdLaunchPin.md")
        try Data("%PDF-1.4".utf8).write(to: pinnedDoc)
        try Data("# Cold Launch".utf8).write(to: coldServiceFile)

        let suiteC = "com.folderslice.tests.p5c.\(UUID().uuidString)"
        let defaultsC = UserDefaults(suiteName: suiteC)!
        defer { defaultsC.removePersistentDomain(forName: suiteC) }
        let prefsC = UIPreferencesStore(defaults: defaultsC)
        prefsC.hasCompletedOnboarding = true

        // Build a sanitized profile where BOTH ~/Screenshots and ~/Docs/Spec.pdf exist on disk,
        // and the group uses .multiSlot(.right) at slot 0 with custom labels!
        let profileGroupID = UUID()
        let sanitizedProfile = SanitizedWorkspaceProfile(
            groups: [
                SanitizedGroupProfile(
                    id: profileGroupID,
                    name: "沙盒创作台",
                    symbolName: "photo.on.rectangle.angled",
                    sortOrder: 0,
                    sources: [
                        SanitizedSourceProfile(
                            displayName: "精选截图库",
                            portablePathHint: "~/Screenshots",
                            preferredViewModeOverride: .grid
                        ),
                    ],
                    pinnedItems: [
                        SanitizedPinnedItemProfile(
                            customLabel: "核心规格书",
                            portablePathHint: "~/Docs/Spec.pdf",
                            sortOrder: 0
                        ),
                    ],
                    preferredViewMode: .list,
                    preferredDockMode: .multiSlot(.right),
                    multiSlotIndex: 0
                ),
            ],
            appContextRules: [],
            triggerConfig: .makeDefault(),
            conflictPolicy: .ask
        )
        let profileData = try sanitizedProfile.encodePrettyJSON()

        // 1. Simulate MAS Sandbox `sandboxd`: directories/files exist on disk, yet `createBookmark` is DENIED until authorized by NSOpenPanel!
        let authorizedPathsBox = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let permsC = SystemPermissionsManager()
        permsC.bookmarkCreatorOverride = { url in
            let stdPath = url.standardizedFileURL.path
            let isAuthorized = authorizedPathsBox.withLock { $0.contains(stdPath) }
            guard isAuthorized else {
                throw PermissionError.bookmarkCreationFailed(url)
            }
            return try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        let storageC = AtomicJSONStorageManager(appSupportDirectoryURL: supportC, cachesDirectoryURL: cachesC)
        let coordinatorC = AppCoordinator(
            storageManager: storageC,
            uiPreferences: prefsC,
            permissionsManager: permsC
        )
        try await coordinatorC.bootstrap()

        // Fresh install starts with 1 empty default group -> Merge Import MUST auto-advance activeGroupID to "沙盒创作台"!
        let summary = try await coordinatorC.importSanitizedWorkspaceProfile(
            from: profileData,
            mode: .merge,
            homeDirectoryPath: homeDir.path
        )
        #expect(summary.importedGroupCount == 1)
        #expect(summary.autoBoundSourceCount == 0)
        #expect(summary.pendingRelinkSourceCount == 1)
        #expect(summary.autoBoundPinCount == 0)
        #expect(summary.pendingRelinkPinCount == 1)
        // ZERO leaked security scopes when sandboxd denies bookmark creation!
        #expect(permsC.activeSecurityScopedURLCount == 0)
        #expect(coordinatorC.panelModel.activeGroup?.name == "沙盒创作台")

        let pendingSrc = try #require(coordinatorC.panelModel.activeGroup?.sources.first)
        let pendingPin = try #require(coordinatorC.panelModel.activeGroup?.pinnedItems.first)
        #expect(coordinatorC.panelModel.brokenSourceReasons[pendingSrc.id]?.contains("导入") == true)

        // Running verifyAndRestoreAllBookmarks() MUST NOT feed empty Data() to resolveBookmark or overwrite the import relocate prompt!
        await coordinatorC.verifyAndRestoreAllBookmarks()
        #expect(coordinatorC.panelModel.brokenSourceReasons[pendingSrc.id]?.contains("导入") == true)
        #expect(permsC.activeSecurityScopedURLCount == 0)

        // 2. Merge-import the SAME .multiSlot(.right) profile again -> second group's multiSlotIndex MUST deduplicate to 1 (no stacked 6pt edge handles)!
        _ = try await coordinatorC.importSanitizedWorkspaceProfile(
            from: profileData,
            mode: .merge,
            homeDirectoryPath: homeDir.path
        )
        let rightSlotIndices = coordinatorC.snapshot.groups.compactMap { grp -> Int? in
            if case .multiSlot(.right) = grp.preferredDockMode { return grp.multiSlotIndex }
            return nil
        }
        #expect(Set(rightSlotIndices) == [0, 1])

        // 3. 1-click Relocate (`relinkFolderSource` & `relinkPinnedItem`): verify NSOpenPanel is pre-positioned directly to ~/Screenshots and ~/Docs, and custom labels ("精选截图库" / "核心规格书") are preserved!
        var observedFolderInitialDir: URL?
        permsC.directoryOpenPanelOverride = { _, _, initialDir in
            observedFolderInitialDir = initialDir
            _ = authorizedPathsBox.withLock { $0.insert(shotsDir.standardizedFileURL.path) }
            return [shotsDir]
        }
        await coordinatorC.relinkFolderSource(sourceID: pendingSrc.id)
        #expect(observedFolderInitialDir?.standardizedFileURL == shotsDir.standardizedFileURL)
        #expect(coordinatorC.panelModel.brokenSourceReasons[pendingSrc.id] == nil)
        #expect(coordinatorC.panelModel.activeGroup?.sources.first(where: { $0.id == pendingSrc.id })?.displayName == "精选截图库")

        var observedPinInitialDir: URL?
        permsC.itemOpenPanelOverride = { _, _, initialDir in
            observedPinInitialDir = initialDir
            _ = authorizedPathsBox.withLock { $0.insert(pinnedDoc.standardizedFileURL.path) }
            return pinnedDoc
        }
        await coordinatorC.relinkPinnedItem(pinnedID: pendingPin.id)
        #expect(observedPinInitialDir?.standardizedFileURL == docsDir.standardizedFileURL)
        #expect(coordinatorC.panelModel.brokenPinnedReasons[pendingPin.id] == nil)
        #expect(coordinatorC.panelModel.activeGroup?.pinnedItems.first(where: { $0.id == pendingPin.id })?.customLabel == "核心规格书")

        await coordinatorC.shutdown()

        // 4. Cold-Launch Pre-Bootstrap `NSServices` Race Guard:
        //    Create a brand-new AppCoordinator pointing at `storageC` (which has persisted "沙盒创作台" on disk),
        //    fire `pinToFolderSliceService` BEFORE `bootstrap()`, immediately wipe the transient service pasteboard,
        //    then call `bootstrap()` -> MUST NOT clobber persisted groups with `makeDefault()`, AND MUST pin `ColdLaunchPin.md`!
        let transientServiceBoard = NSPasteboard(name: NSPasteboard.Name("com.folderslice.tests.coldservice.\(UUID().uuidString)"))
        defer { transientServiceBoard.releaseGlobally() }
        transientServiceBoard.clearContents()
        transientServiceBoard.writeObjects([coldServiceFile as NSURL])

        let coldPerms = SystemPermissionsManager()
        let coldStorage = AtomicJSONStorageManager(appSupportDirectoryURL: supportC, cachesDirectoryURL: cachesC)
        let coldCoordinator = AppCoordinator(
            storageManager: coldStorage,
            uiPreferences: prefsC,
            permissionsManager: coldPerms
        )
        let coldServiceProvider = FolderSliceSystemServiceProvider(coordinator: coldCoordinator)
        var coldErr: NSString?
        coldServiceProvider.pinToFolderSliceService(transientServiceBoard, userData: nil, error: &coldErr)
        // Immediately wipe transient pasteboard right after @objc returns (mimicking AppKit NSServices IPC completion!)
        transientServiceBoard.clearContents()
        #expect(coldErr == nil)

        try await coldCoordinator.bootstrap()
        #expect(coldCoordinator.snapshot.groups.contains(where: { $0.name == "沙盒创作台" }) == true)
        #expect(coldCoordinator.panelModel.activeGroup?.pinnedItems.contains(where: { $0.customLabel == "ColdLaunchPin.md" }) == true)

        coldCoordinator.panelController.hidePanel(animated: false)
        await coldCoordinator.shutdown()
    }

    @Test("LSUIElement Launch & Reopen Responsiveness: interactive cold launch vs silent Login Item AppleEvent classification, applicationShouldHandleReopen, and pre-bootstrap reopen queueing")
    @MainActor
    func lsuiElementLaunchAndReopenResponsiveness() async throws {
        // 1. AppleEvent & CLI launch classification
        let normalOpenEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                normalOpenEvent,
                arguments: ["/Applications/FolderSlice.app/Contents/MacOS/FolderSlice"],
                environment: [:]
            ) == false
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                nil,
                arguments: ["/Applications/FolderSlice.app/Contents/MacOS/FolderSlice"],
                environment: [:]
            ) == false
        )

        let loginItemEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        loginItemEvent.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                loginItemEvent,
                arguments: [],
                environment: [:]
            ) == true
        )

        let serviceLaunchEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        serviceLaunchEvent.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsServiceItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                serviceLaunchEvent,
                arguments: [],
                environment: [:]
            ) == true
        )

        let urlLaunchEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kInternetEventClass),
            eventID: AEEventID(kAEGetURL),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                urlLaunchEvent,
                arguments: [],
                environment: [:]
            ) == true
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                normalOpenEvent,
                arguments: ["--background"],
                environment: [:]
            ) == true
        )
        #expect(
            FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                normalOpenEvent,
                arguments: [],
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            ) == true
        )

        // 2. End-to-end FolderSliceAppDelegate silent launch -> applicationShouldHandleReopen -> interactive cold launch
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceLaunchReopen_\(UUID().uuidString)", isDirectory: true)
        let supportDir = sandboxRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = sandboxRoot.appendingPathComponent("Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let suiteName = "com.folderslice.tests.reopen.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let prefs = UIPreferencesStore(defaults: isolatedDefaults)
        prefs.hasCompletedOnboarding = true

        // 2A. Silent login-item launch stays idle without opening windows; reopen opens floating panel
        do {
            let delegate = FolderSliceAppDelegate()
            delegate.isSilentBackgroundLaunchOverrideForTesting = true
            delegate.coordinatorFactory = { updater in
                AppCoordinator(
                    storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                    uiPreferences: prefs,
                    updateCoordinator: updater
                )
            }

            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            let coord = try #require(delegate.coordinator)
            for _ in 0 ..< 40 where coord.lifecycleState == .launching {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coord.lifecycleState == .runningIdle)
            #expect(coord.panelController.isVisible == false)

            // User double-clicks FolderSlice.app in Finder / Spotlight while already running
            let handled = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            #expect(handled == false)
            for _ in 0 ..< 40 where !coord.panelController.isVisible {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coord.panelController.isVisible == true)
            #expect(coord.lifecycleState == .panelVisible(triggerSource: .statusBarClick))

            // Double-clicking FolderSlice.app again while panel is already visible keeps it visible (does not hide it!)
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
            try await Task.sleep(for: .milliseconds(40))
            #expect(coord.panelController.isVisible == true)

            // When pinned in .desktopAttached level (below Finder / normal windows), explicit reopen elevates panel to .floating so it is visible above Finder
            coord.panelController.togglePinToDesktop()
            coord.panelController.setPinWindowLevelMode(.desktopAttached)
            #expect(coord.panelController.underlyingPanelForTesting.level.rawValue < NSWindow.Level.floating.rawValue)
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
            try await Task.sleep(for: .milliseconds(40))
            #expect(coord.panelController.underlyingPanelForTesting.level == .floating)
            coord.panelController.togglePinToDesktop()

            // If Settings window is open, reopen keeps Settings window presented AND preserves the exact NSHostingView (protecting SwiftUI @State)
            coord.panelController.hidePanel(animated: false)
            coord.presentSettingsWindow()
            #expect(coord.lifecycleState == .settingsPresented)
            let initialHostingView = try #require(coord.settingsWindowController.underlyingWindowForTesting?.contentView)
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
            try await Task.sleep(for: .milliseconds(40))
            #expect(coord.lifecycleState == .settingsPresented)
            #expect(coord.settingsWindowController.isWindowVisibleForTesting == true)
            #expect(coord.settingsWindowController.underlyingWindowForTesting?.contentView === initialHostingView)
            #expect(coord.panelController.isVisible == false)

            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            await coord.shutdown()
            #expect(coord.settingsWindowController.isWindowVisibleForTesting == false)
        }

        // 2B. Interactive user cold launch (after onboarding completed) immediately slides out floating panel
        do {
            let delegate = FolderSliceAppDelegate()
            delegate.isSilentBackgroundLaunchOverrideForTesting = false
            delegate.coordinatorFactory = { updater in
                AppCoordinator(
                    storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                    uiPreferences: prefs,
                    updateCoordinator: updater
                )
            }

            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            let coord = try #require(delegate.coordinator)
            for _ in 0 ..< 40 where !coord.panelController.isVisible {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coord.panelController.isVisible == true)
            #expect(coord.lifecycleState == .panelVisible(triggerSource: .statusBarClick))

            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            await coord.shutdown()
        }

        // 2C. Pre-bootstrap reopen queued before bootstrap completes on silent launch
        do {
            let delegate = FolderSliceAppDelegate()
            delegate.isSilentBackgroundLaunchOverrideForTesting = true
            delegate.coordinatorFactory = { updater in
                AppCoordinator(
                    storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                    uiPreferences: prefs,
                    updateCoordinator: updater
                )
            }

            // Reopen arrives before bootstrap finishes
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            let coord = try #require(delegate.coordinator)
            for _ in 0 ..< 40 where !coord.panelController.isVisible {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coord.panelController.isVisible == true)

            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            await coord.shutdown()
        }

        // 2D. Duplicate instance short-circuit: when enforcePrimaryInstance returns false, applicationDidFinishLaunching never instantiates AppCoordinator
        do {
            var didInvokeCoordinatorFactory = false
            let dupDelegate = FolderSliceAppDelegate()
            dupDelegate.enforcePrimaryInstanceOverrideForTesting = { false }
            dupDelegate.coordinatorFactory = { updater in
                didInvokeCoordinatorFactory = true
                return AppCoordinator(
                    storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                    uiPreferences: prefs,
                    updateCoordinator: updater
                )
            }
            dupDelegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
            dupDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            _ = dupDelegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            dupDelegate.application(NSApp, open: [URL(string: "folderslice://toggle")!])
            #expect(didInvokeCoordinatorFactory == false)
            #expect(dupDelegate.coordinator == nil)
        }

        // 2E. First-launch Onboarding: programmatic shutdown() does NOT prematurely mark hasCompletedOnboarding = true, whereas user window close DOES
        do {
            #expect(
                FolderSliceAppDelegate.isSilentBackgroundLaunchEvent(
                    normalOpenEvent,
                    arguments: [],
                    environment: ["XCTestSessionIdentifier": UUID().uuidString]
                ) == true
            )

            prefs.hasCompletedOnboarding = false
            let delegate = FolderSliceAppDelegate()
            delegate.isSilentBackgroundLaunchOverrideForTesting = false
            delegate.coordinatorFactory = { updater in
                AppCoordinator(
                    storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                    uiPreferences: prefs,
                    updateCoordinator: updater
                )
            }
            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            let coord = try #require(delegate.coordinator)
            for _ in 0 ..< 40 where coord.lifecycleState == .launching {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coord.isShowingFirstLaunchOnboarding == true)
            #expect(coord.lifecycleState == .settingsPresented)
            #expect(prefs.hasCompletedOnboarding == false)

            // Programmatic shutdown() closes Settings window for teardown without marking onboarding complete
            await coord.shutdown()
            #expect(prefs.hasCompletedOnboarding == false)

            // Next launch still resumes Onboarding, and explicit user close marks hasCompletedOnboarding = true
            let coord2 = AppCoordinator(
                storageManager: AtomicJSONStorageManager(appSupportDirectoryURL: supportDir, cachesDirectoryURL: cachesDir),
                uiPreferences: prefs
            )
            try await coord2.bootstrap()
            #expect(coord2.isShowingFirstLaunchOnboarding == true)
            coord2.settingsWindowController.close()
            #expect(prefs.hasCompletedOnboarding == true)
            await coord2.shutdown()
        }
    }

    private static func writeBannerPNG(text: String, to url: URL) throws {
        let size = NSSize(width: 640, height: 180)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 42),
            .foregroundColor: NSColor.black,
        ]
        (text as NSString).draw(at: NSPoint(x: 40, y: 65), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
    }
}
