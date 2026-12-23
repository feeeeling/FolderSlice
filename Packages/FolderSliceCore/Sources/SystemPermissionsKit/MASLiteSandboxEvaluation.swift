import Foundation

/// Phase 3 F-23：分发轨道枚举（Direct DMG 独立分发主轨道 vs Mac App Store `MAS Lite` 沙盒受限评估轨道）。
public enum DistributionTrack: String, Sendable, Codable, Equatable, CaseIterable {
    case directDeveloperID
    case masLiteSandbox

    public var displayName: String {
        switch self {
        case .directDeveloperID:
            "Direct Distribution (Developer ID + Notarization + Sparkle 2)"
        case .masLiteSandbox:
            "Mac App Store (MAS Lite — App Sandbox)"
        }
    }
}

public enum MASLiteCapabilityStatus: Sendable, Equatable {
    case preservedFull
    case degradedToSandboxAlternative(String)
    case croppedBySandboxRule(String)
}

public struct MASLiteCapabilityAuditItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let capabilityName: String
    public let directTrackSupported: Bool
    public let masLiteStatus: MASLiteCapabilityStatus
    public let compileConditionFlag: String
    public let constraintReference: String

    public init(
        id: String,
        capabilityName: String,
        directTrackSupported: Bool,
        masLiteStatus: MASLiteCapabilityStatus,
        compileConditionFlag: String,
        constraintReference: String
    ) {
        self.id = id
        self.capabilityName = capabilityName
        self.directTrackSupported = directTrackSupported
        self.masLiteStatus = masLiteStatus
        self.compileConditionFlag = compileConditionFlag
        self.constraintReference = constraintReference
    }
}

public struct MASLitePlistAuditResult: Sendable, Equatable {
    public let track: DistributionTrack
    public let isCompliant: Bool
    public let missingRequiredKeys: [String]
    public let forbiddenPresentKeys: [String]

    public init(
        track: DistributionTrack,
        isCompliant: Bool,
        missingRequiredKeys: [String],
        forbiddenPresentKeys: [String]
    ) {
        self.track = track
        self.isCompliant = isCompliant
        self.missingRequiredKeys = missingRequiredKeys
        self.forbiddenPresentKeys = forbiddenPresentKeys
    }
}

public enum MASLiteStrategicDecision: String, Sendable, Codable, Equatable {
    /// 保持 Direct DMG 为旗舰主发行版；暂不单独上架阉割全局边缘触发的 MAS Lite，但通过 `#if MAS_SANDBOX` 保持编译兼容随时可衍生。
    case keepDirectPrimaryDeferStandaloneMASListing
    case proceedDualTrackListing
}

public struct MASLiteEvaluationReport: Sendable, Equatable {
    public let compileTimeTrack: DistributionTrack
    public let runtimeSandboxed: Bool
    public let strategicDecision: MASLiteStrategicDecision
    public let capabilityMatrix: [MASLiteCapabilityAuditItem]
    public let directRequiredEntitlements: [String]
    public let directForbiddenEntitlements: [String]
    public let masLiteRequiredEntitlements: [String]
    public let masLiteForbiddenEntitlements: [String]
    public let masLiteForbiddenInfoPlistKeys: [String]
    public let executiveSummary: String

    public init(
        compileTimeTrack: DistributionTrack,
        runtimeSandboxed: Bool,
        strategicDecision: MASLiteStrategicDecision,
        capabilityMatrix: [MASLiteCapabilityAuditItem],
        directRequiredEntitlements: [String],
        directForbiddenEntitlements: [String],
        masLiteRequiredEntitlements: [String],
        masLiteForbiddenEntitlements: [String],
        masLiteForbiddenInfoPlistKeys: [String],
        executiveSummary: String
    ) {
        self.compileTimeTrack = compileTimeTrack
        self.runtimeSandboxed = runtimeSandboxed
        self.strategicDecision = strategicDecision
        self.capabilityMatrix = capabilityMatrix
        self.directRequiredEntitlements = directRequiredEntitlements
        self.directForbiddenEntitlements = directForbiddenEntitlements
        self.masLiteRequiredEntitlements = masLiteRequiredEntitlements
        self.masLiteForbiddenEntitlements = masLiteForbiddenEntitlements
        self.masLiteForbiddenInfoPlistKeys = masLiteForbiddenInfoPlistKeys
        self.executiveSummary = executiveSummary
    }
}

/// Phase 3 F-23：Mac App Store (`MAS Lite`) 沙盒受限分支可行性、条件编译宏（`#if MAS_SANDBOX`）与 Entitlements/Info.plist 差异审计器。
public enum MASLiteSandboxEvaluator {
    public static var currentCompileTimeTrack: DistributionTrack {
        #if MAS_SANDBOX
        return .masLiteSandbox
        #else
        return .directDeveloperID
        #endif
    }

    public static func isRunningInsideAppSandbox(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let containerID = environment["APP_SANDBOX_CONTAINER_ID"], !containerID.isEmpty {
            return true
        }
        return false
    }

    public static let directRequiredEntitlements: [String] = [
        "com.apple.security.automation.apple-events",
    ]

    public static let directForbiddenEntitlements: [String] = [
        "com.apple.security.app-sandbox",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.allow-jit",
        "com.apple.security.cs.allow-dyld-environment-variables",
    ]

    public static let masLiteRequiredEntitlements: [String] = [
        "com.apple.security.app-sandbox",
        "com.apple.security.files.user-selected.read-write",
        "com.apple.security.files.bookmarks.app-scope",
    ]

    public static let masLiteForbiddenEntitlements: [String] = [
        "com.apple.security.automation.apple-events",
        "com.apple.security.temporary-exception.apple-events",
        "com.apple.security.temporary-exception.files.all.read-write",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.allow-jit",
        "com.apple.security.cs.allow-dyld-environment-variables",
    ]

    public static let masLiteForbiddenInfoPlistKeys: [String] = [
        "SUFeedURL",
        "SUPublicEDKey",
        "SUEnableAutomaticChecks",
        "SUScheduledCheckInterval",
        "SUAllowsAutomaticUpdates",
        "NSAppleEventsUsageDescription",
    ]

    public static func capabilityComparisonMatrix() -> [MASLiteCapabilityAuditItem] {
        [
            MASLiteCapabilityAuditItem(
                id: "edge_hover_listen_only_tap",
                capabilityName: "全局屏幕边缘悬停/轻扫唤醒 (CGEvent.tapCreate .listenOnly)",
                directTrackSupported: true,
                masLiteStatus: .croppedBySandboxRule(
                    "App Sandbox 阻断全局 CGEventTap；降级为 Carbon 全局热键 + 菜单栏 + Multi-slot 窗口内边缘指示条"
                ),
                compileConditionFlag: "#if !MAS_SANDBOX",
                constraintReference: "App Sandbox Entitlement Policy & Guideline 2.4.5(iii)"
            ),
            MASLiteCapabilityAuditItem(
                id: "drag_to_edge_wake",
                capabilityName: "外部拖拽文件触边唤醒 (DragToEdgeWake)",
                directTrackSupported: true,
                masLiteStatus: .degradedToSandboxAlternative(
                    "禁用无窗口全局 .leftMouseDragged 钩子；仅保留拖拽悬停至已显示的 6pt Multi-slot 指示条窗口唤醒或先按 ⌥Space 再拖入"
                ),
                compileConditionFlag: "#if !MAS_SANDBOX",
                constraintReference: "App Sandbox CGEventTap Restriction"
            ),
            MASLiteCapabilityAuditItem(
                id: "middle_click_interceptor",
                capabilityName: "全局鼠标中键拦截呼出 Quick Jump (CGEvent.tapCreate .defaultTap)",
                directTrackSupported: true,
                masLiteStatus: .croppedBySandboxRule(
                    "App Sandbox 严禁辅助功能拦截并吞并其他前台应用的输入事件；仅保留 ⌃⌥Space Carbon 快捷键呼出 Quick Jump"
                ),
                compileConditionFlag: "#if !MAS_SANDBOX",
                constraintReference: "App Store Review Guideline 2.4.5(v) Accessibility Abuse"
            ),
            MASLiteCapabilityAuditItem(
                id: "carbon_global_hotkeys",
                capabilityName: "零权限全局组合快捷键 (Carbon RegisterEventHotKey: ⌥Space / ⌃⌥Space)",
                directTrackSupported: true,
                masLiteStatus: .preservedFull,
                compileConditionFlag: "Always Enabled",
                constraintReference: "Carbon Event Manager (App Sandbox Compatible)"
            ),
            MASLiteCapabilityAuditItem(
                id: "menu_bar_and_multi_slot_strips",
                capabilityName: "菜单栏常驻入口 (NSStatusItem) 与 6pt Multi-slot 自有窗口边缘槽位",
                directTrackSupported: true,
                masLiteStatus: .preservedFull,
                compileConditionFlag: "Always Enabled",
                constraintReference: "AppKit NSPanel NSTrackingArea (Own-Window Tracking Allowed)"
            ),
            MASLiteCapabilityAuditItem(
                id: "dual_focus_nonactivating_panel",
                capabilityName: ".nonactivatingPanel 双焦点悬浮面板与 Space 独立预览子窗体",
                directTrackSupported: true,
                masLiteStatus: .preservedFull,
                compileConditionFlag: "Always Enabled",
                constraintReference: "AppKit NSPanel & QLPreviewView Public API"
            ),
            MASLiteCapabilityAuditItem(
                id: "security_scoped_bookmarks",
                capabilityName: "NSOpenPanel 用户授权目录 + App-Scoped Security-Scoped Bookmarks",
                directTrackSupported: true,
                masLiteStatus: .degradedToSandboxAlternative(
                    "强制 100% 依赖 user-selected.read-write + bookmarks.app-scope；无法预置未显式经 NSOpenPanel 选取的任何外部路径"
                ),
                compileConditionFlag: "Unified Security-Scoped Bookmark Pipeline",
                constraintReference: "com.apple.security.files.bookmarks.app-scope"
            ),
            MASLiteCapabilityAuditItem(
                id: "outbound_and_inbound_drag_drop",
                capabilityName: "AppKit beginDraggingSession 跨应用拖出 & NSDraggingDestination 拖入",
                directTrackSupported: true,
                masLiteStatus: .degradedToSandboxAlternative(
                    "拖出已授权目录内文件与拖入已授权目录完全可用；跨未授权父目录同卷移动受沙盒写权限边界约束"
                ),
                compileConditionFlag: "Always Enabled",
                constraintReference: "Powerbox Pasteboard Drag Grant"
            ),
            MASLiteCapabilityAuditItem(
                id: "finder_apple_events_automation",
                capabilityName: "读取当前 Finder 活跃窗口路径 (AppleEvents Automation)",
                directTrackSupported: true,
                masLiteStatus: .croppedBySandboxRule(
                    "MAS 审核对通用 Finder AppleEvents 临时例外极严，MAS Lite 编译期直接裁剪自动化探针与权限键"
                ),
                compileConditionFlag: "#if !MAS_SANDBOX",
                constraintReference: "App Store Review Guideline 2.4.5(iv) Scripting"
            ),
            MASLiteCapabilityAuditItem(
                id: "sparkle2_self_updater",
                capabilityName: "Sparkle 2 独立增量更新与 EdDSA 验签",
                directTrackSupported: true,
                masLiteStatus: .croppedBySandboxRule(
                    "Mac App Store 严禁内置第三方自更新机制，必须在 MAS Lite 移除 Sparkle.framework 与全部 SU* Info.plist 键"
                ),
                compileConditionFlag: "#if canImport(Sparkle) && !MAS_SANDBOX",
                constraintReference: "App Store Review Guideline 2.5.2 Self-Update Prohibition"
            ),
            MASLiteCapabilityAuditItem(
                id: "creator_tools_local_offline",
                capabilityName: "本地离线创作者工具集 (ImageIO/Vision OCR/AVFoundation/WebP)",
                directTrackSupported: true,
                masLiteStatus: .preservedFull,
                compileConditionFlag: "Always Enabled",
                constraintReference: "100% On-Device Frameworks inside Authorized Directory Scope"
            ),
        ]
    }

    public static func generateEvaluationReport(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MASLiteEvaluationReport {
        MASLiteEvaluationReport(
            compileTimeTrack: currentCompileTimeTrack,
            runtimeSandboxed: isRunningInsideAppSandbox(environment: environment),
            strategicDecision: .keepDirectPrimaryDeferStandaloneMASListing,
            capabilityMatrix: capabilityComparisonMatrix(),
            directRequiredEntitlements: directRequiredEntitlements,
            directForbiddenEntitlements: directForbiddenEntitlements,
            masLiteRequiredEntitlements: masLiteRequiredEntitlements,
            masLiteForbiddenEntitlements: masLiteForbiddenEntitlements,
            masLiteForbiddenInfoPlistKeys: masLiteForbiddenInfoPlistKeys,
            executiveSummary: "经架构与编译验证：App Sandbox 强制阻断全局无窗口边缘悬停与 DragToEdgeWake（本产品的核心差异化肌肉记忆），若现阶段直接上架受限版易造成用户预期落差。决策保持 Direct DMG + Notarization + Sparkle 2 为唯一旗舰主发行版；同时全工程已固化 `#if MAS_SANDBOX` 条件编译边界与 `FolderSlice-MASLite.entitlements`，随时可零重构构建纯热键+边缘槽位形态的 MAS Lite 分支。"
        )
    }

    public static func auditEntitlementsPlistData(
        _ plistData: Data,
        for track: DistributionTrack
    ) throws -> MASLitePlistAuditResult {
        let rawObj = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        let dict = (rawObj as? [String: Any]) ?? [:]

        let requiredKeys = (track == .directDeveloperID) ? directRequiredEntitlements : masLiteRequiredEntitlements
        let forbiddenKeys = (track == .directDeveloperID) ? directForbiddenEntitlements : masLiteForbiddenEntitlements

        let missing = requiredKeys.filter { key in
            (dict[key] as? Bool) != true
        }
        let forbidden = forbiddenKeys.filter { key in
            if let boolVal = dict[key] as? Bool {
                return boolVal
            }
            return dict[key] != nil
        }

        return MASLitePlistAuditResult(
            track: track,
            isCompliant: missing.isEmpty && forbidden.isEmpty,
            missingRequiredKeys: missing,
            forbiddenPresentKeys: forbidden
        )
    }

    public static func auditInfoPlistData(
        _ plistData: Data,
        for track: DistributionTrack
    ) throws -> MASLitePlistAuditResult {
        let rawObj = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        let dict = (rawObj as? [String: Any]) ?? [:]

        switch track {
        case .directDeveloperID:
            let required = ["LSUIElement", "SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks"]
            let missing = required.filter { dict[$0] == nil }
            return MASLitePlistAuditResult(
                track: track,
                isCompliant: missing.isEmpty,
                missingRequiredKeys: missing,
                forbiddenPresentKeys: []
            )
        case .masLiteSandbox:
            let required = ["LSUIElement"]
            let missing = required.filter { dict[$0] == nil }
            let forbidden = masLiteForbiddenInfoPlistKeys.filter { dict[$0] != nil }
            return MASLitePlistAuditResult(
                track: track,
                isCompliant: missing.isEmpty && forbidden.isEmpty,
                missingRequiredKeys: missing,
                forbiddenPresentKeys: forbidden
            )
        }
    }
}
