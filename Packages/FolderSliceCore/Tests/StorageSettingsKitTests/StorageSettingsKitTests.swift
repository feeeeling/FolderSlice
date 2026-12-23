import Foundation
import StorageSettingsKit
import Testing

@Suite("StorageSettingsKit Atomic JSON & Schema Tests")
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
}
