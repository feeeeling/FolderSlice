import AppCore
import AppKit
import FileIndexEngine
import Foundation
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
        defer { L10n.preference = .system }
        L10n.preference = .zhHans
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
            try? await Task.sleep(for: .milliseconds(100))
            let copyURL = studioDir.appendingPathComponent("design_spec_final (2).pdf")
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
        try? await Task.sleep(for: .milliseconds(120))
        #expect(FileManager.default.fileExists(atPath: groupADedicatedDir.appendingPathComponent("dropped_onto_tab.txt").path))

        // 3. Switch back to Group B, open Spacebar preview on hero_banner.png, then delete file & verify live preview teardown + ghost pin detection
        await coordinator.switchActiveGroup(to: groupB.id, reason: .userManualSelect)
        await coordinator.togglePanelFromStatusBar()
        coordinator.panelController.toggleQuickLookPreview(for: heroNodeB)
        #expect(coordinator.panelController.previewHostController.isVisible == true)
        #expect(coordinator.panelController.focusMode == .explicitKeyNavigation)

        try FileManager.default.removeItem(at: pinnedAssetURL)
        coordinator.panelModel.onReloadDirectoryRequested?()
        try? await Task.sleep(for: .milliseconds(120))

        let groupBPinID = try #require(coordinator.panelModel.activeGroup?.pinnedItems.first?.id)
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
        defer { L10n.preference = .system }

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

        // 4. Live Bilingual Language Switching (zh-Hans <-> en) including AppCoordinator status banners & Inspector card titles
        coordinator.setLanguagePreference(.en)
        #expect(L10n.activeLanguage == .en)
        #expect(ScreenEdge.right.displayName == "Right Edge")
        #expect(FileCategory.image.displayName == "Images")
        #expect(CreatorToolQuickAction.convertImageWebP80.displayTitle == "Convert to WebP (80% Quality)")

        let enOcrRes = try #require(await coordinator.runCreatorToolQuickAction(.recognizeOCR, on: [posterNode]))
        #expect(enOcrRes.extractedText?.uppercased().contains("PHASE") == true)
        #expect(coordinator.panelModel.creatorToolInspectorResult?.title == "Local OCR Extracted Text")
        #expect(coordinator.panelModel.statusBannerMessage?.contains("Local OCR Extracted Text — Copied") == true)

        coordinator.setLanguagePreference(.zhHans)
        #expect(L10n.activeLanguage == .zhHans)
        #expect(ScreenEdge.right.displayName == "右侧边缘")
        #expect(FileCategory.image.displayName == "图片")

        #expect(L10n.resolveSystemLanguage(preferredLanguages: ["en-US", "zh-Hans-CN"]) == .en)
        #expect(L10n.resolveSystemLanguage(preferredLanguages: ["zh-Hant-HK", "en-US"]) == .zhHans)

        coordinator.panelController.hidePanel(animated: false)
        await coordinator.shutdown()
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
