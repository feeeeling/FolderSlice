import Foundation
import os

public enum StorageError: Error, Sendable, Equatable {
    case encodingFailed(String)
    case decodingCorrupted(backupRestored: Bool, details: String)
    case unsupportedFutureSchema(found: Int, supported: Int)
    case atomicWriteFailed(String)
}

public struct SnapshotLoadOutcome: Sendable, Equatable {
    public let snapshot: AppStorageSnapshot
    public let restoredFromBackupURL: URL?

    public init(snapshot: AppStorageSnapshot, restoredFromBackupURL: URL? = nil) {
        self.snapshot = snapshot
        self.restoredFromBackupURL = restoredFromBackupURL
    }
}

public protocol StorageManaging: Sendable {
    func loadSnapshot() async throws -> AppStorageSnapshot
    func saveSnapshot(_ snapshot: AppStorageSnapshot) async throws
    func listBackups() async -> [URL]
    func restoreBackup(from url: URL) async throws -> AppStorageSnapshot
    func clearThumbnailDiskCache() async throws
}

public actor AtomicJSONStorageManager: StorageManaging {
    public static let appDirectoryName = "com.folderslice.app"
    public static let configFileName = "config.v1.json"
    public static let backupsDirectoryName = "backups"
    public static let thumbnailCacheSubpath = "thumbnails"

    private struct SchemaEnvelope: Decodable {
        let schemaVersion: Int
    }

    private let logger = Logger(subsystem: "com.folderslice.app", category: "StorageSettingsKit")
    private let appSupportDirectoryURL: URL
    private let cachesDirectoryURL: URL
    private let maxRetainedBackups: Int
    private var lastRestoredBackupURL: URL?

    public var configFileURL: URL {
        appSupportDirectoryURL.appendingPathComponent(Self.configFileName, isDirectory: false)
    }

    public var backupsDirectoryURL: URL {
        appSupportDirectoryURL.appendingPathComponent(Self.backupsDirectoryName, isDirectory: true)
    }

    public var thumbnailCacheDirectoryURL: URL {
        cachesDirectoryURL.appendingPathComponent(Self.thumbnailCacheSubpath, isDirectory: true)
    }

    public init(
        appSupportDirectoryURL: URL? = nil,
        cachesDirectoryURL: URL? = nil,
        maxRetainedBackups: Int = 5
    ) {
        let fileManager = FileManager.default
        if let appSupportDirectoryURL {
            self.appSupportDirectoryURL = appSupportDirectoryURL
        } else {
            let baseSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.appSupportDirectoryURL = baseSupport.appendingPathComponent(Self.appDirectoryName, isDirectory: true)
        }

        if let cachesDirectoryURL {
            self.cachesDirectoryURL = cachesDirectoryURL
        } else {
            let baseCaches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
            self.cachesDirectoryURL = baseCaches.appendingPathComponent(Self.appDirectoryName, isDirectory: true)
        }

        self.maxRetainedBackups = max(1, maxRetainedBackups)
    }

    public func consumeLastRestoredBackupURL() -> URL? {
        defer { lastRestoredBackupURL = nil }
        return lastRestoredBackupURL
    }

    public func loadSnapshotWithOutcome() throws -> SnapshotLoadOutcome {
        try ensureDirectoriesExist()
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: configFileURL.path) else {
            let initial = AppStorageSnapshot.makeDefault()
            try writeSnapshotAtomically(initial, createBackupOfExisting: false)
            return SnapshotLoadOutcome(snapshot: initial, restoredFromBackupURL: nil)
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: configFileURL)
        } catch {
            return try attemptBackupRollback(reason: "Read failed: \(error.localizedDescription)")
        }

        let decoder = Self.makeDecoder()
        let envelope: SchemaEnvelope
        do {
            envelope = try decoder.decode(SchemaEnvelope.self, from: rawData)
        } catch {
            return try attemptBackupRollback(reason: "Schema envelope corrupted: \(error.localizedDescription)")
        }

        if envelope.schemaVersion > AppStorageSnapshot.currentSchemaVersion {
            logger.error("Refusing to overwrite future schema version \(envelope.schemaVersion, privacy: .public)")
            throw StorageError.unsupportedFutureSchema(
                found: envelope.schemaVersion,
                supported: AppStorageSnapshot.currentSchemaVersion
            )
        }

        if envelope.schemaVersion < AppStorageSnapshot.currentSchemaVersion {
            try createBackupCopy(fromData: rawData, schemaVersion: envelope.schemaVersion, tag: "pre-migration")
            let migratedData = try migrateRawJSONData(rawData, fromVersion: envelope.schemaVersion)
            let snapshot = try decoder.decode(AppStorageSnapshot.self, from: migratedData)
            try writeSnapshotAtomically(snapshot, createBackupOfExisting: false)
            return SnapshotLoadOutcome(snapshot: snapshot, restoredFromBackupURL: nil)
        }

        do {
            let snapshot = try decoder.decode(AppStorageSnapshot.self, from: rawData)
            return SnapshotLoadOutcome(snapshot: snapshot, restoredFromBackupURL: nil)
        } catch {
            return try attemptBackupRollback(reason: "Main config decode failed: \(error.localizedDescription)")
        }
    }

    public func loadSnapshot() async throws -> AppStorageSnapshot {
        let outcome = try loadSnapshotWithOutcome()
        lastRestoredBackupURL = outcome.restoredFromBackupURL
        return outcome.snapshot
    }

    public func saveSnapshot(_ snapshot: AppStorageSnapshot) async throws {
        try ensureDirectoriesExist()
        if FileManager.default.fileExists(atPath: configFileURL.path),
           let existingData = try? Data(contentsOf: configFileURL),
           let envelope = try? Self.makeDecoder().decode(SchemaEnvelope.self, from: existingData),
           envelope.schemaVersion > AppStorageSnapshot.currentSchemaVersion
        {
            logger.error("Refusing to clobber future schema version \(envelope.schemaVersion, privacy: .public) during saveSnapshot")
            throw StorageError.unsupportedFutureSchema(
                found: envelope.schemaVersion,
                supported: AppStorageSnapshot.currentSchemaVersion
            )
        }
        var updated = snapshot
        updated.schemaVersion = AppStorageSnapshot.currentSchemaVersion
        updated.updatedAt = Date()
        try writeSnapshotAtomically(updated, createBackupOfExisting: true)
    }

    public func listBackups() async -> [URL] {
        sortedBackupURLs()
    }

    public func restoreBackup(from url: URL) async throws -> AppStorageSnapshot {
        try ensureDirectoriesExist()
        let decoder = Self.makeDecoder()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw StorageError.decodingCorrupted(backupRestored: false, details: error.localizedDescription)
        }
        let snapshot: AppStorageSnapshot
        do {
            snapshot = try decoder.decode(AppStorageSnapshot.self, from: data)
        } catch {
            throw StorageError.decodingCorrupted(backupRestored: false, details: error.localizedDescription)
        }
        try writeSnapshotAtomically(snapshot, createBackupOfExisting: false)
        return snapshot
    }

    public func clearThumbnailDiskCache() async throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: thumbnailCacheDirectoryURL.path) {
            try fileManager.removeItem(at: thumbnailCacheDirectoryURL)
        }
        try fileManager.createDirectory(at: thumbnailCacheDirectoryURL, withIntermediateDirectories: true)
    }

    // MARK: - Private Helpers

    private func ensureDirectoriesExist() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: appSupportDirectoryURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: backupsDirectoryURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: thumbnailCacheDirectoryURL, withIntermediateDirectories: true)
    }

    private func writeSnapshotAtomically(_ snapshot: AppStorageSnapshot, createBackupOfExisting: Bool) throws {
        let fileManager = FileManager.default
        let decoder = Self.makeDecoder()

        if createBackupOfExisting,
           fileManager.fileExists(atPath: configFileURL.path),
           let existingData = try? Data(contentsOf: configFileURL),
           let validExisting = try? decoder.decode(AppStorageSnapshot.self, from: existingData)
        {
            try? createBackupCopy(fromData: existingData, schemaVersion: validExisting.schemaVersion, tag: "bak")
        }

        let encoder = Self.makeEncoder()
        let encoded: Data
        do {
            encoded = try encoder.encode(snapshot)
        } catch {
            throw StorageError.encodingFailed(error.localizedDescription)
        }

        do {
            try encoded.write(to: configFileURL, options: .atomic)
        } catch {
            throw StorageError.atomicWriteFailed(error.localizedDescription)
        }
    }

    private func createBackupCopy(fromData data: Data, schemaVersion: Int, tag: String) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())
        let suffix = UUID().uuidString.prefix(6)
        let backupName = "config.v\(schemaVersion).\(stamp)-\(suffix).\(tag).json"
        let backupURL = backupsDirectoryURL.appendingPathComponent(backupName, isDirectory: false)
        try data.write(to: backupURL, options: .atomic)
        pruneOldBackups()
    }

    private func pruneOldBackups() {
        let allBackups = sortedBackupURLs()
        guard allBackups.count > maxRetainedBackups else { return }
        for staleURL in allBackups.dropFirst(maxRetainedBackups) {
            try? FileManager.default.removeItem(at: staleURL)
        }
    }

    private func sortedBackupURLs() -> [URL] {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: backupsDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if lDate != rDate {
                    return lDate > rDate
                }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
    }

    private func attemptBackupRollback(reason: String) throws -> SnapshotLoadOutcome {
        let decoder = Self.makeDecoder()
        for candidateURL in sortedBackupURLs() {
            guard let backupData = try? Data(contentsOf: candidateURL),
                  let envelope = try? decoder.decode(SchemaEnvelope.self, from: backupData),
                  envelope.schemaVersion <= AppStorageSnapshot.currentSchemaVersion,
                  let snapshot = try? decoder.decode(AppStorageSnapshot.self, from: backupData)
            else {
                continue
            }

            logger.notice("Recovered corrupted config from backup")
            try writeSnapshotAtomically(snapshot, createBackupOfExisting: false)
            return SnapshotLoadOutcome(snapshot: snapshot, restoredFromBackupURL: candidateURL)
        }

        throw StorageError.decodingCorrupted(backupRestored: false, details: reason)
    }

    private func migrateRawJSONData(_ rawData: Data, fromVersion: Int) throws -> Data {
        // v0 -> v1 保底迁移：补齐 schemaVersion = 1
        guard var jsonObject = try JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            throw StorageError.decodingCorrupted(backupRestored: false, details: "Invalid JSON root during migration from v\(fromVersion)")
        }
        jsonObject["schemaVersion"] = AppStorageSnapshot.currentSchemaVersion
        return try JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// 轻量 UI 偏好存储（包装 UserDefaults，与原子业务配置分离）。
public final class UIPreferencesStore: @unchecked Sendable {
    private enum Keys {
        static let selectedGroupID = "com.folderslice.ui.selectedGroupID"
        static let panelViewMode = "com.folderslice.ui.panelViewMode"
        static let thumbnailSizeTier = "com.folderslice.ui.thumbnailSizeTier"
        static let fontDensityTier = "com.folderslice.ui.fontDensityTier"
        static let sortField = "com.folderslice.ui.sortField"
        static let sortAscending = "com.folderslice.ui.sortAscending"
        static let directoriesFirst = "com.folderslice.ui.directoriesFirst"
        static let showHiddenFiles = "com.folderslice.ui.showHiddenFiles"
        static let hoverPreviewEnabled = "com.folderslice.ui.hoverPreviewEnabled"
        static let hoverPreviewDelayMs = "com.folderslice.ui.hoverPreviewDelayMs"
        static let showDiagnosticsDrawer = "com.folderslice.ui.showDiagnosticsDrawer"
        static let hasCompletedOnboarding = "com.folderslice.ui.hasCompletedOnboarding"
        static let dismissedPermissionBannerKey = "com.folderslice.ui.dismissedPermissionBanner"
        static let panelWidth = "com.folderslice.ui.panelWidth"
        static let panelHeight = "com.folderslice.ui.panelHeight"
        static let freeFloatingOriginX = "com.folderslice.ui.freeFloatingOriginX"
        static let freeFloatingOriginY = "com.folderslice.ui.freeFloatingOriginY"
        static let pinWindowLevelMode = "com.folderslice.ui.pinWindowLevelMode"
        static let springLoadDelayMs = "com.folderslice.ui.springLoadDelayMs"
        static let languagePreference = "com.folderslice.ui.languagePreference"
        static let scratchpadImageFormat = "com.folderslice.ui.scratchpadImageFormat"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.languagePreference),
           let pref = AppLanguagePreference(rawValue: raw)
        {
            L10n.preference = pref
        }
    }

    public var selectedGroupID: UUID? {
        get {
            guard let str = defaults.string(forKey: Keys.selectedGroupID) else { return nil }
            return UUID(uuidString: str)
        }
        set {
            defaults.set(newValue?.uuidString, forKey: Keys.selectedGroupID)
        }
    }

    public var panelViewMode: PanelViewMode {
        get {
            guard let raw = defaults.string(forKey: Keys.panelViewMode),
                  let mode = PanelViewMode(rawValue: raw)
            else {
                return .list
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.panelViewMode)
        }
    }

    public var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: Keys.hasCompletedOnboarding) }
        set { defaults.set(newValue, forKey: Keys.hasCompletedOnboarding) }
    }

    public var isPermissionWarningDismissed: Bool {
        get { defaults.bool(forKey: Keys.dismissedPermissionBannerKey) }
        set { defaults.set(newValue, forKey: Keys.dismissedPermissionBannerKey) }
    }

    public var thumbnailSizeTier: ThumbnailSizeTier {
        get {
            guard let raw = defaults.string(forKey: Keys.thumbnailSizeTier),
                  let tier = ThumbnailSizeTier(rawValue: raw)
            else {
                return .standard
            }
            return tier
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.thumbnailSizeTier)
        }
    }

    public var fontDensityTier: FontDensityTier {
        get {
            guard let raw = defaults.string(forKey: Keys.fontDensityTier),
                  let tier = FontDensityTier(rawValue: raw)
            else {
                return .standard
            }
            return tier
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.fontDensityTier)
        }
    }

    public var sortField: SortField {
        get {
            guard let raw = defaults.string(forKey: Keys.sortField),
                  let field = SortField(rawValue: raw)
            else {
                return .name
            }
            return field
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.sortField)
        }
    }

    public var sortAscending: Bool {
        get {
            guard defaults.object(forKey: Keys.sortAscending) != nil else { return true }
            return defaults.bool(forKey: Keys.sortAscending)
        }
        set {
            defaults.set(newValue, forKey: Keys.sortAscending)
        }
    }

    public var directoriesFirst: Bool {
        get {
            guard defaults.object(forKey: Keys.directoriesFirst) != nil else { return true }
            return defaults.bool(forKey: Keys.directoriesFirst)
        }
        set {
            defaults.set(newValue, forKey: Keys.directoriesFirst)
        }
    }

    public var showHiddenFiles: Bool {
        get { defaults.bool(forKey: Keys.showHiddenFiles) }
        set { defaults.set(newValue, forKey: Keys.showHiddenFiles) }
    }

    public var hoverPreviewEnabled: Bool {
        get {
            guard defaults.object(forKey: Keys.hoverPreviewEnabled) != nil else { return true }
            return defaults.bool(forKey: Keys.hoverPreviewEnabled)
        }
        set {
            defaults.set(newValue, forKey: Keys.hoverPreviewEnabled)
        }
    }

    public var hoverPreviewDelayMilliseconds: Int {
        get {
            guard defaults.object(forKey: Keys.hoverPreviewDelayMs) != nil else { return 250 }
            return max(100, min(800, defaults.integer(forKey: Keys.hoverPreviewDelayMs)))
        }
        set {
            defaults.set(max(100, min(800, newValue)), forKey: Keys.hoverPreviewDelayMs)
        }
    }

    public var showDiagnosticsDrawer: Bool {
        get { defaults.bool(forKey: Keys.showDiagnosticsDrawer) }
        set { defaults.set(newValue, forKey: Keys.showDiagnosticsDrawer) }
    }

    public var preferredPanelSize: CGSize? {
        get {
            guard defaults.object(forKey: Keys.panelWidth) != nil,
                  defaults.object(forKey: Keys.panelHeight) != nil
            else {
                return nil
            }
            let w = max(280.0, min(640.0, defaults.double(forKey: Keys.panelWidth)))
            let h = max(380.0, min(960.0, defaults.double(forKey: Keys.panelHeight)))
            return CGSize(width: w, height: h)
        }
        set {
            if let newValue {
                defaults.set(max(280.0, min(640.0, Double(newValue.width))), forKey: Keys.panelWidth)
                defaults.set(max(380.0, min(960.0, Double(newValue.height))), forKey: Keys.panelHeight)
            } else {
                defaults.removeObject(forKey: Keys.panelWidth)
                defaults.removeObject(forKey: Keys.panelHeight)
            }
        }
    }

    public var preferredFreeFloatingOrigin: CGPoint? {
        get {
            guard defaults.object(forKey: Keys.freeFloatingOriginX) != nil,
                  defaults.object(forKey: Keys.freeFloatingOriginY) != nil
            else {
                return nil
            }
            return CGPoint(
                x: defaults.double(forKey: Keys.freeFloatingOriginX),
                y: defaults.double(forKey: Keys.freeFloatingOriginY)
            )
        }
        set {
            if let newValue {
                defaults.set(Double(newValue.x), forKey: Keys.freeFloatingOriginX)
                defaults.set(Double(newValue.y), forKey: Keys.freeFloatingOriginY)
            } else {
                defaults.removeObject(forKey: Keys.freeFloatingOriginX)
                defaults.removeObject(forKey: Keys.freeFloatingOriginY)
            }
        }
    }

    public var pinWindowLevelMode: PinWindowLevelMode {
        get {
            guard let raw = defaults.string(forKey: Keys.pinWindowLevelMode),
                  let mode = PinWindowLevelMode(rawValue: raw)
            else {
                return .floating
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.pinWindowLevelMode)
        }
    }

    public var springLoadDelayMilliseconds: Int {
        get {
            guard defaults.object(forKey: Keys.springLoadDelayMs) != nil else { return 600 }
            return max(250, min(1500, defaults.integer(forKey: Keys.springLoadDelayMs)))
        }
        set {
            defaults.set(max(250, min(1500, newValue)), forKey: Keys.springLoadDelayMs)
        }
    }

    public var languagePreference: AppLanguagePreference {
        get {
            guard let raw = defaults.string(forKey: Keys.languagePreference),
                  let pref = AppLanguagePreference(rawValue: raw)
            else {
                return .system
            }
            return pref
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.languagePreference)
            L10n.preference = newValue
        }
    }

    public var scratchpadImageFormat: ScratchpadImageFormat {
        get {
            guard let raw = defaults.string(forKey: Keys.scratchpadImageFormat),
                  let fmt = ScratchpadImageFormat(rawValue: raw)
            else {
                return .png
            }
            return fmt
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.scratchpadImageFormat)
        }
    }
}
