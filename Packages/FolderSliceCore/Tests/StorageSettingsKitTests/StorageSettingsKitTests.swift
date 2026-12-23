import Foundation
import StorageSettingsKit
import Testing

@Suite("StorageSettingsKit Atomic JSON & Schema Tests", .serialized)
struct StorageSettingsKitTests {
    private func makeIsolatedDirectories() throws -> (root: URL, support: URL, caches: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceStorageTests_\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("AppSupport", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        return (root, support, caches)
    }

    @Test("Atomic snapshot round-trip preserves groups, bookmarks, dock modes, and trigger config")
    func atomicRoundTrip() async throws {
        let dirs = try makeIsolatedDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let manager = AtomicJSONStorageManager(
            appSupportDirectoryURL: dirs.support,
            cachesDirectoryURL: dirs.caches
        )

        var snapshot = AppStorageSnapshot.makeDefault()
        let bookmark = BookmarkRecord(
            bookmarkData: Data([0x01, 0x02, 0x03, 0x04]),
            lastKnownPath: "/Users/test/Desktop"
        )
        snapshot.groups[0].name = "设计素材"
        snapshot.groups[0].preferredDockMode = .multiSlot(.left)
        snapshot.groups[0].sources = [
            FolderSource(displayName: "Desktop", bookmark: bookmark),
        ]
        snapshot.triggerConfig.enabledEdges = [.left, .right, .top]
        snapshot.conflictPolicy = .keepBoth

        try await manager.saveSnapshot(snapshot)
        let loaded = try await manager.loadSnapshot()

        #expect(loaded.schemaVersion == AppStorageSnapshot.currentSchemaVersion)
        #expect(loaded.groups.count == 1)
        #expect(loaded.groups[0].name == "设计素材")
        #expect(loaded.groups[0].preferredDockMode == .multiSlot(.left))
        #expect(loaded.groups[0].sources.first?.bookmark.lastKnownPath == "/Users/test/Desktop")
        #expect(loaded.triggerConfig.enabledEdges == [.left, .right, .top])
        #expect(loaded.conflictPolicy == .keepBoth)
    }

    @Test("Corrupted config.v1.json automatically rolls back from latest valid backup")
    func corruptedMainConfigRollsBackFromBackup() async throws {
        let dirs = try makeIsolatedDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let manager = AtomicJSONStorageManager(
            appSupportDirectoryURL: dirs.support,
            cachesDirectoryURL: dirs.caches,
            maxRetainedBackups: 5
        )

        var v1 = AppStorageSnapshot.makeDefault()
        v1.groups[0].name = "BackupGroupAlpha"
        try await manager.saveSnapshot(v1)

        var v2 = v1
        v2.groups[0].name = "BackupGroupBeta"
        try await manager.saveSnapshot(v2) // Creates backup of Alpha

        var v3 = v2
        v3.groups[0].name = "BackupGroupGamma"
        try await manager.saveSnapshot(v3) // Creates backup of Beta

        // Corrupt main config.v1.json simulating sudden power loss / truncated manual edit
        let configURL = await manager.configFileURL
        try Data("{ corrupted_json: [[[".utf8).write(to: configURL)

        let recovered = try await manager.loadSnapshot()
        let restoredURL = await manager.consumeLastRestoredBackupURL()

        #expect(restoredURL != nil)
        #expect(recovered.groups[0].name == "BackupGroupBeta")
    }

    @Test("Future schemaVersion refuses overwrite and throws unsupportedFutureSchema")
    func futureSchemaProtectedFromOverwrite() async throws {
        let dirs = try makeIsolatedDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let manager = AtomicJSONStorageManager(
            appSupportDirectoryURL: dirs.support,
            cachesDirectoryURL: dirs.caches
        )

        let futurePayload = """
        {
          "schemaVersion": 99,
          "futureFeatureFlag": true
        }
        """
        let configURL = await manager.configFileURL
        try Data(futurePayload.utf8).write(to: configURL, options: .atomic)

        await #expect(throws: StorageError.unsupportedFutureSchema(found: 99, supported: 1)) {
            _ = try await manager.loadSnapshot()
        }

        // Regression: saveSnapshot must ALSO refuse to overwrite a future-schema file on disk!
        await #expect(throws: StorageError.unsupportedFutureSchema(found: 99, supported: 1)) {
            try await manager.saveSnapshot(.makeDefault())
        }

        // Verify original future config on disk was never clobbered
        let preservedText = try String(contentsOf: configURL, encoding: .utf8)
        #expect(preservedText.contains("\"schemaVersion\": 99"))
        #expect(preservedText.contains("\"futureFeatureFlag\": true"))
    }

    @Test("Backup retention keeps at most 5 backups and privacy redactor produces 8-char hex digest")
    func backupPruningAndPrivacyHash() async throws {
        let dirs = try makeIsolatedDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let manager = AtomicJSONStorageManager(
            appSupportDirectoryURL: dirs.support,
            cachesDirectoryURL: dirs.caches,
            maxRetainedBackups: 5
        )

        var snap = AppStorageSnapshot.makeDefault()
        for idx in 0 ..< 9 {
            snap.groups[0].name = "Iteration-\(idx)"
            try await manager.saveSnapshot(snap)
        }

        let backups = await manager.listBackups()
        #expect(backups.count <= 5)

        let digest = PrivacyLogRedactor.directoryDigest(for: URL(fileURLWithPath: "/Users/secret/Documents"))
        #expect(digest.count == 8)
        #expect(!digest.contains("secret"))
    }

    @Test("Phase 0 legacy config.v1.json decodes cleanly with Phase 1 TriggerConfig defaults, and UIPreferencesStore persists all Phase 1 settings")
    func legacyPhase0ConfigBackwardCompatibilityAndUIPreferences() throws {
        let legacyJSON = """
        {
          "conflictPolicy" : "ask",
          "appContextRules" : [],
          "groups" : [],
          "schemaVersion" : 1,
          "triggerConfig" : {
            "autoHideDelayMilliseconds" : 350,
            "cornerBlindZonePt" : 16,
            "enableDragToEdgeWake" : true,
            "enableQuickJumpMiddleClick" : false,
            "enabledEdges" : [ "right", "left" ],
            "excludedBundleIDs" : [],
            "hotKeyCode" : 49,
            "hotKeyModifiers" : 2048,
            "hoverDwellMilliseconds" : 150,
            "onlyOuterDisplayEdges" : true
          },
          "updatedAt" : "2026-12-22T06:00:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AppStorageSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(decoded.triggerConfig.enableEdgeFlick == true)
        #expect(decoded.triggerConfig.suppressInFullScreen == false)
        #expect(decoded.triggerConfig.edgeActiveSpanStartRatio == 0.0)
        #expect(decoded.triggerConfig.edgeActiveSpanEndRatio == 1.0)

        let suiteName = "com.folderslice.tests.uiprefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UIPreferencesStore(defaults: defaults)
        store.panelViewMode = .grid
        store.thumbnailSizeTier = .large
        store.fontDensityTier = .comfortable
        store.sortField = .modifiedAt
        store.sortAscending = false
        store.directoriesFirst = false
        store.showHiddenFiles = true
        store.hoverPreviewEnabled = false
        store.hoverPreviewDelayMilliseconds = 420
        store.showDiagnosticsDrawer = true

        #expect(store.panelViewMode == .grid)
        #expect(store.thumbnailSizeTier == .large)
        #expect(store.fontDensityTier == .comfortable)
        #expect(store.sortField == .modifiedAt)
        #expect(store.sortAscending == false)
        #expect(store.directoriesFirst == false)
        #expect(store.showHiddenFiles == true)
        #expect(store.hoverPreviewEnabled == false)
        #expect(store.hoverPreviewDelayMilliseconds == 420)
        #expect(store.showDiagnosticsDrawer == true)
    }

    @Test("Phase 1 Exit Criterion 3: 50 concurrent group CRUD mutations maintain zero JSON corruption and survive truncated crash via backup")
    func concurrent50GroupMutationsZeroCorruptionStress() async throws {
        let dirs = try makeIsolatedDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let manager = AtomicJSONStorageManager(
            appSupportDirectoryURL: dirs.support,
            cachesDirectoryURL: dirs.caches,
            maxRetainedBackups: 5
        )

        await withTaskGroup(of: Void.self) { taskGroup in
            for idx in 0 ..< 50 {
                taskGroup.addTask {
                    var snap = AppStorageSnapshot.makeDefault()
                    let grpID = UUID()
                    let pinRecord = BookmarkRecord(bookmarkData: Data([UInt8(idx % 255)]), lastKnownPath: "/tmp/pin_\(idx)")
                    snap.groups = [
                        FolderGroup(
                            id: grpID,
                            name: "ConcurrentGroup-\(idx)",
                            sortOrder: idx,
                            sources: [],
                            pinnedItems: [PinnedItem(groupID: grpID, bookmark: pinRecord, customLabel: "Pin-\(idx)")],
                            preferredViewMode: idx.isMultiple(of: 2) ? .grid : .list
                        ),
                    ]
                    try? await manager.saveSnapshot(snap)
                }
            }
        }

        let intactLoaded = try await manager.loadSnapshot()
        #expect(intactLoaded.groups.count == 1)
        #expect(intactLoaded.groups[0].name.hasPrefix("ConcurrentGroup-"))
        #expect(intactLoaded.groups[0].pinnedItems.count == 1)

        // Simulate abrupt SIGKILL mid-manual edit leaving partial bytes, then verify clean recovery
        let configURL = await manager.configFileURL
        try Data("{\"schemaVersion\": 1, \"groups\": [{\"broken".utf8).write(to: configURL)
        let recovered = try await manager.loadSnapshot()
        #expect(recovered.groups.count == 1)
        #expect(recovered.groups[0].name.hasPrefix("ConcurrentGroup-"))
    }

    @Test("Phase 2 schema backward compatibility (multiSlotIndex, Quick Jump, Window Tiling, override lock) and Phase 2 UIPreferencesStore")
    func phase2SchemaBackwardCompatibilityAndFilters() throws {
        let phase1JSON = """
        {
          "appContextRules" : [
            {
              "id" : "11111111-1111-1111-1111-111111111111",
              "isEnabled" : true,
              "priority" : 10,
              "targetAppName" : "Final Cut Pro",
              "targetBundleID" : "com.apple.FinalCut",
              "targetGroupID" : "22222222-2222-2222-2222-222222222222"
            }
          ],
          "conflictPolicy" : "keepBoth",
          "groups" : [
            {
              "id" : "22222222-2222-2222-2222-222222222222",
              "name" : "视频素材",
              "pinnedItems" : [],
              "preferredViewMode" : "grid",
              "sortOrder" : 0,
              "sources" : [],
              "symbolName" : "film"
            }
          ],
          "schemaVersion" : 1,
          "triggerConfig" : {
            "autoHideDelayMilliseconds" : 350,
            "cornerBlindZonePt" : 16,
            "edgeActiveSpanEndRatio" : 1,
            "edgeActiveSpanStartRatio" : 0,
            "enableDragToEdgeWake" : true,
            "enableEdgeFlick" : true,
            "enableQuickJumpMiddleClick" : false,
            "enabledEdges" : [ "right" ],
            "excludedBundleIDs" : [],
            "hotKeyCode" : 49,
            "hotKeyModifiers" : 2048,
            "hoverDwellMilliseconds" : 150,
            "onlyOuterDisplayEdges" : true,
            "suppressInFullScreen" : true
          },
          "updatedAt" : "2026-12-22T08:00:00Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AppStorageSnapshot.self, from: Data(phase1JSON.utf8))
        #expect(decoded.groups.count == 1)
        #expect(decoded.groups[0].multiSlotIndex == 0)
        #expect(decoded.triggerConfig.avoidMacOS15WindowTilingConflict == true)
        #expect(decoded.triggerConfig.quickJumpCorner == nil)
        #expect(decoded.triggerConfig.quickJumpHotKeyCode == TriggerConfig.defaultQuickJumpHotKeyCode)
        #expect(decoded.triggerConfig.quickJumpHotKeyModifiers == TriggerConfig.defaultQuickJumpHotKeyModifiers)
        #expect(decoded.triggerConfig.manualGroupOverrideLockSeconds == 30)

        // Explicitly disabling quickJumpHotKeyCode in Phase 2 encodes null and round-trips as nil (does NOT revert to default)
        var disabledQJ = decoded
        disabledQJ.triggerConfig.quickJumpHotKeyCode = nil
        disabledQJ.triggerConfig.quickJumpHotKeyModifiers = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let reencoded = try encoder.encode(disabledQJ)
        let redecoded = try decoder.decode(AppStorageSnapshot.self, from: reencoded)
        #expect(redecoded.triggerConfig.quickJumpHotKeyCode == nil)
        #expect(redecoded.triggerConfig.quickJumpHotKeyModifiers == nil)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let refNow = ISO8601DateFormatter().date(from: "2026-12-22T15:30:00Z")!
        #expect(ModifiedDateRangeFilter.today.cutoffDate(relativeTo: refNow, calendar: cal) == ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z")!)
        #expect(ModifiedDateRangeFilter.past7Days.cutoffDate(relativeTo: refNow, calendar: cal) == ISO8601DateFormatter().date(from: "2026-12-15T15:30:00Z")!)
        #expect(ModifiedDateRangeFilter.thisYear.cutoffDate(relativeTo: refNow, calendar: cal) == ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z")!)
        #expect(FinderTagColor.displayOrdered.count == 7)
        #expect(FinderTagColor(rawValue: 6) == .red)

        let suiteName = "com.folderslice.tests.phase2prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UIPreferencesStore(defaults: defaults)
        #expect(store.pinWindowLevelMode == .floating)
        #expect(store.springLoadDelayMilliseconds == 600)
        store.pinWindowLevelMode = .desktopAttached
        store.springLoadDelayMilliseconds = 450
        #expect(store.pinWindowLevelMode == .desktopAttached)
        #expect(store.springLoadDelayMilliseconds == 450)
    }

    @Test("Phase 4 F-24 & F-25: HotKeyInteractionMode backward compatibility, CarbonHotKeyFormatter validation, StandardFolderPreset, and FinderTagColor aliases")
    func phase4HotKeyFormatterPresetsAndTagAliases() throws {
        try L10n.withIsolatedLanguageScope(initial: .zhHans) {
            try runPhase4HotKeyFormatterPresetsAndTagAliases()
        }
    }

    private func runPhase4HotKeyFormatterPresetsAndTagAliases() throws {

        // 1. Default TriggerConfig formatting & backward compatibility
        let defaultCfg = TriggerConfig.makeDefault()
        #expect(defaultCfg.hotKeyInteractionMode == .toggle)
        #expect(defaultCfg.formattedMainHotKeyDisplay == "⌥Space")
        #expect(defaultCfg.formattedQuickJumpHotKeyDisplay == "⌃⌥Space")

        // 2. CarbonHotKeyFormatter rejects unsafe bare typing keys & Esc, accepts valid modifier combos and F-keys
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 0, modifiers: 0) == false) // bare 'A'
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 49, modifiers: 0) == false) // bare Space
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 0, modifiers: CarbonHotKeyFormatter.carbonShiftKey) == false) // Shift+A
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 53, modifiers: CarbonHotKeyFormatter.carbonCmdKey) == false) // Cmd+Esc disallowed
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 111, modifiers: 0) == true) // F12 allowed without modifier
        #expect(CarbonHotKeyFormatter.format(keyCode: 111, modifiers: 0) == "F12")

        let cmdShiftMods = CarbonHotKeyFormatter.carbonModifiers(command: true, option: false, control: false, shift: true)
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 3, modifiers: cmdShiftMods) == true) // ⇧⌘F
        #expect(CarbonHotKeyFormatter.format(keyCode: 3, modifiers: cmdShiftMods) == "⇧⌘F")
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 10, modifiers: CarbonHotKeyFormatter.carbonOptionKey) == true) // ISO ⌥§
        #expect(CarbonHotKeyFormatter.format(keyCode: 10, modifiers: CarbonHotKeyFormatter.carbonOptionKey) == "⌥§")
        #expect(CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: 83, modifiers: CarbonHotKeyFormatter.carbonCmdKey) == true) // Extended ⌘Keypad 1
        #expect(CarbonHotKeyFormatter.format(keyCode: 83, modifiers: CarbonHotKeyFormatter.carbonCmdKey) == "⌘Keypad 1")
        #expect(CarbonHotKeyFormatter.format(keyCode: nil, modifiers: nil) == "未设置")

        // 3. Codable round-trip for HotKeyInteractionMode (.holdToPeek / .smartHybrid)
        var snap = AppStorageSnapshot.makeDefault()
        snap.triggerConfig.hotKeyInteractionMode = .smartHybrid
        snap.triggerConfig.hotKeyCode = 3
        snap.triggerConfig.hotKeyModifiers = cmdShiftMods
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(snap)
        let roundTripped = try decoder.decode(AppStorageSnapshot.self, from: data)
        #expect(roundTripped.triggerConfig.hotKeyInteractionMode == .smartHybrid)
        #expect(roundTripped.triggerConfig.formattedMainHotKeyDisplay == "⇧⌘F")

        // 4. FinderTagColor alias recognition & custom non-color tag preservation check
        #expect(FinderTagColor.recognizedColor(fromRawTagName: "Red\n6") == .red)
        #expect(FinderTagColor.recognizedColor(fromRawTagName: "红色") == .red)
        #expect(FinderTagColor.recognizedColor(fromRawTagName: "grey") == .gray)
        #expect(FinderTagColor.recognizedColor(fromRawTagName: "Project_Deliverable") == nil)
        #expect(FolderGroup.curatedSymbolPalette.count >= 10)
        #expect(StandardFolderPreset.allCases.count == 4)
        for preset in StandardFolderPreset.allCases {
            #expect(!preset.resolvedDirectoryURL().path.isEmpty)
        }
    }

    @Test("Phase 5 F-28 ~ F-31: SanitizedWorkspaceProfile strips bookmarkData & prevents /Users/alice2 prefix bug, FolderSource layout overrides backward compatibility, Scratchpad prefs, and FolderSliceURLCommand validation")
    func phase5WorkspaceProfilePerSourceOverridesScratchpadAndURLCommands() throws {
        // 1. WorkspaceProfilePortablePath tilde abbreviation & expansion (including /Users/alice vs /Users/alice2 boundary guard!)
        let aliceHome = "/Users/alice"
        #expect(WorkspaceProfilePortablePath.abbreviateHomePath("/Users/alice", homeDirectoryPath: aliceHome) == "~")
        #expect(WorkspaceProfilePortablePath.abbreviateHomePath("/Users/alice/Downloads/Shots", homeDirectoryPath: aliceHome) == "~/Downloads/Shots")
        #expect(WorkspaceProfilePortablePath.abbreviateHomePath("/Users/alice2/Secrets", homeDirectoryPath: aliceHome) == "/Users/alice2/Secrets")
        #expect(WorkspaceProfilePortablePath.abbreviateHomePath("/Volumes/SSD/Assets", homeDirectoryPath: aliceHome) == "/Volumes/SSD/Assets")

        #expect(WorkspaceProfilePortablePath.expandTildePath("~", homeDirectoryPath: "/Users/bob") == "/Users/bob")
        #expect(WorkspaceProfilePortablePath.expandTildePath("~/Downloads/Shots", homeDirectoryPath: "/Users/bob") == "/Users/bob/Downloads/Shots")
        #expect(WorkspaceProfilePortablePath.expandTildePath("/Volumes/SSD/Assets", homeDirectoryPath: "/Users/bob") == "/Volumes/SSD/Assets")

        // 2. Legacy FolderSource JSON without Phase 5 layout override fields decodes cleanly with nil overrides
        let legacySourceJSON = """
        {
          "bookmark" : {
            "bookmarkData" : "U0VDUkVUX0JPT0tNQVJLX0JZVEVT",
            "bookmarkID" : "33333333-3333-3333-3333-333333333333",
            "isStale" : false,
            "lastKnownPath" : "/Users/alice/Screenshots",
            "lastVerifiedAt" : "2026-12-23T08:00:00Z"
          },
          "displayName" : "Screenshots",
          "excludedPatterns" : [ ".DS_Store" ],
          "id" : "44444444-4444-4444-4444-444444444444",
          "isDefaultExpanded" : true
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var source = try decoder.decode(FolderSource.self, from: Data(legacySourceJSON.utf8))
        #expect(source.hasCustomLayoutOverride == false)
        #expect(source.preferredViewModeOverride == nil)
        #expect(source.preferredSortFieldOverride == nil)
        #expect(source.preferredSortAscendingOverride == nil)
        #expect(source.preferredThumbnailSizeTierOverride == nil)

        // Apply per-source custom view & sort overrides and verify SanitizedWorkspaceProfile strips 100% of bookmarkData
        source.preferredViewModeOverride = .grid
        source.preferredSortFieldOverride = .modifiedAt
        source.preferredSortAscendingOverride = false
        source.preferredThumbnailSizeTierOverride = .large
        #expect(source.hasCustomLayoutOverride == true)

        let groupID = UUID()
        let pinRecord = BookmarkRecord(
            bookmarkData: Data("SENSITIVE_DEVICE_TOKEN_999".utf8),
            lastKnownPath: "/Users/alice/Documents/Contract.pdf"
        )
        var snap = AppStorageSnapshot.makeDefault()
        snap.groups = [
            FolderGroup(
                id: groupID,
                name: "创作台",
                symbolName: "photo.on.rectangle.angled",
                sortOrder: 0,
                sources: [source],
                pinnedItems: [PinnedItem(groupID: groupID, bookmark: pinRecord, customLabel: "Contract.pdf")],
                preferredViewMode: .list,
                preferredDockMode: .edgeDrawer(.left)
            ),
        ]
        snap.appContextRules = [
            AppContextRule(targetBundleID: "com.figma.Desktop", targetAppName: "Figma", targetGroupID: groupID, priority: 8),
        ]

        let sanitized = SanitizedWorkspaceProfile.fromSnapshot(
            snap,
            appMarketingVersion: "1.3.0",
            homeDirectoryPath: aliceHome
        )
        let exportedData = try sanitized.encodePrettyJSON()
        let exportedJSONText = try #require(String(data: exportedData, encoding: .utf8))

        // Critical privacy invariant: ZERO bookmarkData keys or secret bytes in exported profile JSON!
        #expect(!exportedJSONText.contains("bookmarkData"))
        #expect(!exportedJSONText.contains("SENSITIVE_DEVICE_TOKEN_999"))
        #expect(!exportedJSONText.contains("U0VDUkVUX0JPT0tNQVJLX0JZVEVT"))
        #expect(!exportedJSONText.contains("/Users/alice/"))
        #expect(exportedJSONText.contains("~/Screenshots"))
        #expect(exportedJSONText.contains("~/Documents/Contract.pdf"))

        let decodedProfile = try SanitizedWorkspaceProfile.decode(from: exportedData)
        #expect(decodedProfile == sanitized)
        #expect(decodedProfile.groups.first?.sources.first?.preferredViewModeOverride == .grid)
        #expect(decodedProfile.groups.first?.sources.first?.preferredSortFieldOverride == .modifiedAt)
        #expect(decodedProfile.groups.first?.sources.first?.preferredSortAscendingOverride == false)
        #expect(decodedProfile.groups.first?.sources.first?.preferredThumbnailSizeTierOverride == .large)

        source.clearCustomLayoutOverrides()
        #expect(source.hasCustomLayoutOverride == false)

        // Future profileVersion > 1 throws unsupportedFutureSchema; invalid profileVersion 0 throws decodingCorrupted
        let futureProfileJSON = Data(#"{"profileVersion": 42}"#.utf8)
        #expect(throws: StorageError.unsupportedFutureSchema(found: 42, supported: 1)) {
            _ = try SanitizedWorkspaceProfile.decode(from: futureProfileJSON)
        }
        let zeroProfileJSON = Data(#"{"profileVersion": 0}"#.utf8)
        #expect(throws: StorageError.self) {
            _ = try SanitizedWorkspaceProfile.decode(from: zeroProfileJSON)
        }

        // 3. UIPreferencesStore scratchpadImageFormat default & persistence
        let suiteName = "com.folderslice.tests.phase5prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = UIPreferencesStore(defaults: defaults)
        #expect(prefs.scratchpadImageFormat == .png)
        prefs.scratchpadImageFormat = .webp
        #expect(prefs.scratchpadImageFormat == .webp)

        // 4. FolderSliceURLCommand parser coverage & adversarial input rejection
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://toggle")!) == .toggle)
        #expect(FolderSliceURLCommand.parse(URL(string: "FOLDERSLICE://SHOW")!) == .show)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://hide")!) == .hide)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://recents")!) == .recents)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://scratchpad")!) == .materializeClipboard)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://group?name=Video%20Assets")!) == .switchGroupByName("Video Assets"))
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://group?index=3")!) == .switchGroupByIndex(3))
        #expect(
            FolderSliceURLCommand.parse(
                URL(string: "folderslice://pin?path=~/Desktop/demo.png&path=/tmp/spec.pdf")!,
                homeDirectoryPath: "/Users/alice"
            ) == .pinPaths(["/Users/alice/Desktop/demo.png", URL(fileURLWithPath: "/tmp/spec.pdf").standardizedFileURL.path])
        )
        #expect(
            FolderSliceURLCommand.parse(
                URL(string: "folderslice://bind-folder?path=~/Downloads")!,
                homeDirectoryPath: "/Users/alice"
            ) == .bindFolders(["/Users/alice/Downloads"])
        )

        // Reject invalid schemes, empty hosts, non-positive group indices, and relative path-traversal attempts
        #expect(FolderSliceURLCommand.parse(URL(string: "https://folderslice.app/toggle")!) == nil)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://unknown-cmd")!) == nil)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://group?index=0")!) == nil)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://group?index=-2")!) == nil)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://group?name=%20%20")!) == nil)
        #expect(FolderSliceURLCommand.parse(URL(string: "folderslice://pin?path=../../etc/passwd")!) == nil)
    }

    @Test("Concurrent L10n.withIsolatedLanguageScope tasks isolate zh-Hans vs en mutations without polluting global preference")
    func concurrentTaskLocalLanguageIsolation() async {
        let baselineGlobal = L10n.preference
        let mismatchCount = await withTaskGroup(of: Int.self) { group in
            for idx in 0 ..< 24 {
                let targetPref: AppLanguagePreference = idx.isMultiple(of: 2) ? .zhHans : .en
                let expectedText = (targetPref == .zhHans) ? "右侧边缘" : "Right Edge"
                group.addTask {
                    await L10n.withIsolatedLanguageScope(initial: .system) {
                        L10n.preference = targetPref
                        // Yield across cooperative pool to interleave zh-Hans and en tasks
                        await Task.yield()
                        try? await Task.sleep(for: .milliseconds(5))
                        let childObserved = await Task {
                            ScreenEdge.right.displayName
                        }.value
                        return (ScreenEdge.right.displayName == expectedText && childObserved == expectedText) ? 0 : 1
                    }
                }
            }
            var errors = 0
            for await item in group {
                errors += item
            }
            return errors
        }
        #expect(mismatchCount == 0)
        #expect(L10n.preference == baselineGlobal)
    }
}
