import Foundation
import os
import SystemPermissionsKit
import Testing

private final class MockPermissionProber: PermissionProbing, @unchecked Sendable {
    struct State {
        var inputMonitoring = false
        var accessibility = false
        var automation: PermissionAuthorizationStatus = .notDetermined
        var openedURLs: [URL] = []
        var failPrimaryDeepLink = false
    }

    let lock = OSAllocatedUnfairLock(initialState: State())

    func preflightInputMonitoring() -> Bool {
        lock.withLock { $0.inputMonitoring }
    }

    func requestInputMonitoring() -> Bool {
        lock.withLock { $0.inputMonitoring }
    }

    func preflightAccessibility() -> Bool {
        lock.withLock { $0.accessibility }
    }

    func requestAccessibility() -> Bool {
        lock.withLock { $0.accessibility }
    }

    func preflightFinderAutomation() -> PermissionAuthorizationStatus {
        lock.withLock { $0.automation }
    }

    func requestFinderAutomation() -> PermissionAuthorizationStatus {
        lock.withLock { $0.automation }
    }

    @MainActor
    func openURL(_ url: URL) -> Bool {
        lock.withLock { state in
            state.openedURLs.append(url)
            if state.failPrimaryDeepLink && url != SystemPrivacyPane.generalPrivacyFallbackURL {
                return false
            }
            return true
        }
    }
}

@Suite("SystemPermissionsKit TCC & Bookmark Tests", .serialized)
struct SystemPermissionsKitTests {
    @Test("Snapshot A -> B -> C permission state transitions and deep-link fallback")
    func permissionLifecycleAndFallback() async {
        let prober = MockPermissionProber()
        let manager = SystemPermissionsManager(prober: prober)

        // Snapshot A: fresh clean state -> notDetermined
        let initialInput = await manager.status(for: .inputMonitoring)
        #expect(initialInput == .notDetermined)

        // User requests Input Monitoring while system denies -> opens Privacy_ListenEvent deep link
        prober.lock.withLock { $0.failPrimaryDeepLink = true }
        let afterDeniedRequest = await manager.requestPermission(.inputMonitoring)
        #expect(afterDeniedRequest == .denied)

        let opened = prober.lock.withLock { $0.openedURLs }
        #expect(opened.contains(SystemPrivacyPane.inputMonitoring.deepLinkURL))
        #expect(opened.contains(SystemPrivacyPane.generalPrivacyFallbackURL))

        // Snapshot B: user grants permission in System Settings
        prober.lock.withLock { $0.inputMonitoring = true }
        let grantedStatus = await manager.status(for: .inputMonitoring)
        #expect(grantedStatus == .granted)

        // Snapshot C: user revokes Input Monitoring at runtime
        prober.lock.withLock { $0.inputMonitoring = false }
        let revokedStatus = await manager.status(for: .inputMonitoring)
        #expect(revokedStatus == .revokedAtRuntime)

        manager.stopAllBoundedWatches()
    }

    @Test("Security-Scoped Bookmark survives manager recreation and tracks reference-counted access")
    func securityScopedBookmarkPersistenceAndRefCounting() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderSliceBookmarkTest_\(UUID().uuidString)", isDirectory: true)
        let desktopSim = tempRoot.appendingPathComponent("Desktop", isDirectory: true)
        let downloadsSim = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopSim, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsSim, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let creatorManager = SystemPermissionsManager(prober: MockPermissionProber())
        let desktopBookmark = try creatorManager.createBookmark(for: desktopSim)
        let downloadsBookmark = try creatorManager.createBookmark(for: downloadsSim)
        #expect(!desktopBookmark.isEmpty)
        #expect(!downloadsBookmark.isEmpty)

        // Simulate app restart with a fresh SystemPermissionsManager instance
        let restartedManager = SystemPermissionsManager(prober: MockPermissionProber())
        let (resolvedDesktop, stale1) = try restartedManager.resolveBookmark(desktopBookmark)
        let (resolvedDownloads, stale2) = try restartedManager.resolveBookmark(downloadsBookmark)

        #expect(resolvedDesktop.standardizedFileURL == desktopSim.standardizedFileURL)
        #expect(resolvedDownloads.standardizedFileURL == downloadsSim.standardizedFileURL)
        #expect(!stale1)
        #expect(!stale2)

        // Reference-counted security-scope access
        #expect(restartedManager.beginAccessingSecurityScope(for: resolvedDesktop))
        #expect(restartedManager.beginAccessingSecurityScope(for: resolvedDesktop))
        #expect(restartedManager.activeSecurityScopedURLCount == 1)

        restartedManager.endAccessingSecurityScope(for: resolvedDesktop)
        #expect(restartedManager.activeSecurityScopedURLCount == 1)
        restartedManager.endAccessingSecurityScope(for: resolvedDesktop)
        #expect(restartedManager.activeSecurityScopedURLCount == 0)
    }

    @Test("Phase 3 F-23: MAS Lite Sandbox Evaluation Matrix, runtime sandbox probe, and real Direct vs MASLite Entitlements/Info.plist compliance audit")
    func masLiteSandboxEvaluationAndRealEntitlementsAudit() throws {
        let report = MASLiteSandboxEvaluator.generateEvaluationReport(environment: [:])
        #if MAS_SANDBOX
        #expect(report.compileTimeTrack == .masLiteSandbox)
        #else
        #expect(report.compileTimeTrack == .directDeveloperID)
        #endif
        #expect(report.runtimeSandboxed == false)
        #expect(report.strategicDecision == .keepDirectPrimaryDeferStandaloneMASListing)
        #expect(report.capabilityMatrix.count == 11)

        // Simulated App Sandbox container environment detection
        let sandboxedReport = MASLiteSandboxEvaluator.generateEvaluationReport(
            environment: ["APP_SANDBOX_CONTAINER_ID": "com.folderslice.app"]
        )
        #expect(sandboxedReport.runtimeSandboxed == true)

        // Verify critical cropped vs preserved capabilities in MAS Lite matrix
        let edgeItem = try #require(report.capabilityMatrix.first(where: { $0.id == "edge_hover_listen_only_tap" }))
        if case .croppedBySandboxRule = edgeItem.masLiteStatus {} else {
            Issue.record("Expected CGEventTap edge hover to be cropped in MAS Lite")
        }
        let sparkleItem = try #require(report.capabilityMatrix.first(where: { $0.id == "sparkle2_self_updater" }))
        if case .croppedBySandboxRule = sparkleItem.masLiteStatus {} else {
            Issue.record("Expected Sparkle 2 to be cropped in MAS Lite")
        }
        let carbonItem = try #require(report.capabilityMatrix.first(where: { $0.id == "carbon_global_hotkeys" }))
        #expect(carbonItem.masLiteStatus == .preservedFull)
        let creatorItem = try #require(report.capabilityMatrix.first(where: { $0.id == "creator_tools_local_offline" }))
        #expect(creatorItem.masLiteStatus == .preservedFull)

        // Audit actual repository FolderSlice.entitlements, FolderSlice-MASLite.entitlements & Info.plist
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SystemPermissionsKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // FolderSliceCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // workspace root

        let directEntData = try Data(contentsOf: repoRoot.appendingPathComponent("FolderSlice/FolderSlice.entitlements"))
        let masLiteEntData = try Data(contentsOf: repoRoot.appendingPathComponent("FolderSlice/FolderSlice-MASLite.entitlements"))
        let directInfoData = try Data(contentsOf: repoRoot.appendingPathComponent("FolderSlice/Info.plist"))
        let masLiteInfoData = try Data(contentsOf: repoRoot.appendingPathComponent("FolderSlice/Info-MASLite.plist"))

        let directEntAudit = try MASLiteSandboxEvaluator.auditEntitlementsPlistData(directEntData, for: .directDeveloperID)
        #expect(directEntAudit.isCompliant == true)
        #expect(directEntAudit.forbiddenPresentKeys.isEmpty)

        // Direct entitlements must fail MAS Lite audit (missing app-sandbox & user-selected.read-write & bookmarks.app-scope, plus forbidden apple-events)
        let directAgainstMAS = try MASLiteSandboxEvaluator.auditEntitlementsPlistData(directEntData, for: .masLiteSandbox)
        #expect(directAgainstMAS.isCompliant == false)
        #expect(directAgainstMAS.missingRequiredKeys.contains("com.apple.security.app-sandbox"))
        #expect(directAgainstMAS.forbiddenPresentKeys.contains("com.apple.security.automation.apple-events"))

        // MAS Lite entitlements template must pass MAS Lite audit 100% and fail Direct audit
        let masEntAudit = try MASLiteSandboxEvaluator.auditEntitlementsPlistData(masLiteEntData, for: .masLiteSandbox)
        #expect(masEntAudit.isCompliant == true)
        #expect(masEntAudit.missingRequiredKeys.isEmpty)
        #expect(masEntAudit.forbiddenPresentKeys.isEmpty)

        let directInfoAudit = try MASLiteSandboxEvaluator.auditInfoPlistData(directInfoData, for: .directDeveloperID)
        #expect(directInfoAudit.isCompliant == true)

        let infoAgainstMAS = try MASLiteSandboxEvaluator.auditInfoPlistData(directInfoData, for: .masLiteSandbox)
        #expect(infoAgainstMAS.isCompliant == false)
        #expect(infoAgainstMAS.forbiddenPresentKeys.contains("SUFeedURL"))
        #expect(infoAgainstMAS.forbiddenPresentKeys.contains("SUPublicEDKey"))
        #expect(infoAgainstMAS.forbiddenPresentKeys.contains("NSAppleEventsUsageDescription"))

        let masInfoAudit = try MASLiteSandboxEvaluator.auditInfoPlistData(masLiteInfoData, for: .masLiteSandbox)
        #expect(masInfoAudit.isCompliant == true)
        #expect(masInfoAudit.missingRequiredKeys.isEmpty)
        #expect(masInfoAudit.forbiddenPresentKeys.isEmpty)

        let masInfoAgainstDirect = try MASLiteSandboxEvaluator.auditInfoPlistData(masLiteInfoData, for: .directDeveloperID)
        #expect(masInfoAgainstDirect.isCompliant == false)
    }
}
