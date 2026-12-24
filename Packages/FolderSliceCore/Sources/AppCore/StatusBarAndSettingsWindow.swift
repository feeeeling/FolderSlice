import AppKit
import Foundation
import StorageSettingsKit
import SwiftUI
import SystemPermissionsKit

@MainActor
public final class StatusBarController: NSObject {
    public var onTogglePanelRequested: (() -> Void)?
    public var onSelectGroupRequested: ((UUID) -> Void)?
    public var onAddFolderRequested: (() -> Void)?
    public var onOpenSettingsRequested: (() -> Void)?
    public var onRequestInputMonitoring: (() -> Void)?
    public var onTogglePauseTriggers: (() -> Void)?
    public var onCheckForUpdatesRequested: (() -> Void)?
    public var onQuitRequested: (() -> Void)?

    private var statusItem: NSStatusItem?
    private let contextMenu = NSMenu()

    private var availableGroups: [FolderGroup] = []
    private var activeGroupID: UUID?
    private var inputStatusTitle: String = L10n.tr("输入监听：检测中", "Input Monitoring: Checking")
    private var isTriggersPaused: Bool = false
    private var canCheckUpdates: Bool = false
    private var mainHotKeyDisplay: String = "⌥Space"

    public override init() {
        super.init()
    }

    public func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "folder.badge.gearshape",
                accessibilityDescription: L10n.tr("边匣 (Folder Slice)", "Folder Slice")
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = L10n.tr(
                "边匣 (左键切换面板 · 右键菜单 · ⌥Space)",
                "Folder Slice (Click to toggle panel · Right-click menu · ⌥Space)"
            )
            button.setAccessibilityLabel(L10n.tr("边匣菜单栏按钮", "Folder Slice Status Bar Item"))
            button.target = self
            button.action = #selector(handleStatusButtonAction(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = item
    }

    public func uninstall() {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    public func updateMenuMetadata(
        groups: [FolderGroup] = [],
        activeGroupID: UUID? = nil,
        inputMonitoringStatus: PermissionAuthorizationStatus,
        isEventTapActive: Bool,
        isPaused: Bool,
        canCheckUpdates: Bool,
        mainHotKeyDisplay: String = "⌥Space"
    ) {
        self.availableGroups = groups
        self.activeGroupID = activeGroupID
        self.isTriggersPaused = isPaused
        self.canCheckUpdates = canCheckUpdates
        self.mainHotKeyDisplay = mainHotKeyDisplay

        #if MAS_SANDBOX
        inputStatusTitle = L10n.tr(
            "🟢 MAS Lite 沙盒模式 (\(mainHotKeyDisplay) / 6pt 边缘槽位)",
            "🟢 MAS Lite Sandbox (\(mainHotKeyDisplay) / 6pt Dock Strips)"
        )
        #else
        switch inputMonitoringStatus {
        case .granted:
            inputStatusTitle = isEventTapActive
                ? L10n.tr("🟢 边缘监听运行中", "🟢 Edge Wake Active")
                : L10n.tr("🟠 边缘监听需重启进程生效", "🟠 Relaunch Needed for Edge Wake")
        case .revokedAtRuntime:
            inputStatusTitle = L10n.tr("🟠 输入监听运行期已撤回 (快捷键保底)", "🟠 Input Monitoring Revoked (Hotkey Active)")
        case .denied, .notDetermined:
            inputStatusTitle = L10n.tr("⚪️ 边缘监听未开启 (当前可用 \(mainHotKeyDisplay))", "⚪️ Edge Wake Off (\(mainHotKeyDisplay) Available)")
        }
        #endif
        statusItem?.button?.image?.accessibilityDescription = L10n.tr("边匣 (Folder Slice)", "Folder Slice")
        statusItem?.button?.toolTip = L10n.tr(
            "边匣 (左键切换面板 · 右键菜单 · \(mainHotKeyDisplay))",
            "Folder Slice (Click to toggle panel · Right-click menu · \(mainHotKeyDisplay))"
        )
        statusItem?.button?.setAccessibilityLabel(L10n.tr("边匣菜单栏按钮", "Folder Slice Status Bar Item"))
    }

    public var currentToolTipForTesting: String? {
        statusItem?.button?.toolTip
    }

    public var currentAccessibilityLabelForTesting: String? {
        statusItem?.button?.accessibilityLabel()
    }

    public var currentImageAccessibilityDescriptionForTesting: String? {
        statusItem?.button?.image?.accessibilityDescription
    }

    public func flashHighlightBriefly() {
        guard let button = statusItem?.button else { return }
        button.highlight(true)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            button.highlight(false)
        }
    }

    @objc
    private func handleStatusButtonAction(_: NSStatusBarButton) {
        let eventType = NSApp.currentEvent?.type
        if eventType == .rightMouseUp || (NSApp.currentEvent?.modifierFlags.contains(.control) == true) {
            presentContextMenu()
        } else {
            onTogglePanelRequested?()
        }
    }

    private func presentContextMenu() {
        guard let statusItem else { return }
        rebuildMenu()
        statusItem.menu = contextMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func rebuildMenu() {
        contextMenu.removeAllItems()

        let toggleItem = NSMenuItem(
            title: "\(L10n.tr("显示 / 隐藏悬浮面板", "Show / Hide Floating Panel")) (\(mainHotKeyDisplay))",
            action: #selector(menuTogglePanel),
            keyEquivalent: ""
        )
        toggleItem.target = self
        contextMenu.addItem(toggleItem)

        if !availableGroups.isEmpty {
            let groupSubmenu = NSMenu(title: L10n.tr("切换文件夹分组", "Switch Folder Group"))
            for group in availableGroups {
                let item = NSMenuItem(
                    title: group.name,
                    action: #selector(menuSelectGroup(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = group.id
                item.state = (group.id == activeGroupID) ? .on : .off
                groupSubmenu.addItem(item)
            }
            let groupRoot = NSMenuItem(title: L10n.tr("快速切换分组", "Quick Switch Group"), action: nil, keyEquivalent: "")
            groupRoot.submenu = groupSubmenu
            contextMenu.addItem(groupRoot)
        }

        let addFolderItem = NSMenuItem(
            title: L10n.tr("添加文件夹 (Bookmark)…", "Add Folder (Bookmark)…"),
            action: #selector(menuAddFolder),
            keyEquivalent: "o"
        )
        addFolderItem.target = self
        contextMenu.addItem(addFolderItem)

        contextMenu.addItem(.separator())

        let statusInfoItem = NSMenuItem(title: inputStatusTitle, action: nil, keyEquivalent: "")
        statusInfoItem.isEnabled = false
        contextMenu.addItem(statusInfoItem)

        #if !MAS_SANDBOX
        let requestPermItem = NSMenuItem(
            title: L10n.tr("配置输入监听权限 (系统设置)…", "Configure Input Monitoring (System Settings)…"),
            action: #selector(menuRequestPermission),
            keyEquivalent: ""
        )
        requestPermItem.target = self
        contextMenu.addItem(requestPermItem)

        let pauseItem = NSMenuItem(
            title: L10n.tr("临时暂停边缘悬停唤醒", "Temporarily Pause Edge Wake"),
            action: #selector(menuTogglePause),
            keyEquivalent: ""
        )
        pauseItem.state = isTriggersPaused ? .on : .off
        pauseItem.target = self
        contextMenu.addItem(pauseItem)
        #endif

        contextMenu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L10n.tr("偏好设置…", "Preferences…"),
            action: #selector(menuOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        contextMenu.addItem(settingsItem)

        #if !MAS_SANDBOX
        let updateItem = NSMenuItem(
            title: L10n.tr("检查更新…", "Check for Updates…"),
            action: #selector(menuCheckUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        updateItem.isEnabled = canCheckUpdates
        contextMenu.addItem(updateItem)
        #endif

        contextMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.tr("退出边匣", "Quit Folder Slice"),
            action: #selector(menuQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        contextMenu.addItem(quitItem)
    }

    @objc private func menuTogglePanel() { onTogglePanelRequested?() }
    @objc private func menuSelectGroup(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onSelectGroupRequested?(id)
        }
    }
    @objc private func menuAddFolder() { onAddFolderRequested?() }
    @objc private func menuRequestPermission() { onRequestInputMonitoring?() }
    @objc private func menuTogglePause() { onTogglePauseTriggers?() }
    @objc private func menuOpenSettings() { onOpenSettingsRequested?() }
    @objc private func menuCheckUpdates() { onCheckForUpdatesRequested?() }
    @objc private func menuQuit() { onQuitRequested?() }
}

// MARK: - Settings & Onboarding Window (Temporary .regular Activation Policy)

@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    public var onWindowVisibilityChanged: ((Bool) -> Void)?

    public override init() {
        super.init()
    }

    public var isWindowVisibleForTesting: Bool {
        window?.isVisible == true
    }

    public var underlyingWindowForTesting: NSWindow? {
        window
    }

    public func present<Content: View>(rootView: Content) {
        // 设置窗体例外契约：打开设置时临时切换 .regular 并激活，关闭后立即恢复 .accessory (LSUIElement)
        NSApp.setActivationPolicy(.regular)

        if let existing = window {
            let wasAlreadyOpen = existing.isVisible || existing.isMiniaturized
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.title = Self.localizedWindowTitle
            if wasAlreadyOpen, let existingHosting = existing.contentView as? NSHostingView<Content> {
                // 窗体已处于打开或最小化状态时，原地更新 rootView 以完整保留 SwiftUI @State（当前标签页、Onboarding 步骤与未提交表单输入）
                existingHosting.rootView = rootView
            } else {
                existing.contentView = NSHostingView(rootView: rootView)
            }
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            onWindowVisibilityChanged?(true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 630),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = Self.localizedWindowTitle
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: rootView)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)

        self.window = win
        onWindowVisibilityChanged?(true)
    }

    public func close() {
        guard let existing = window, existing.isVisible else { return }
        existing.close()
    }

    public func refreshLocalizedWindowTitle() {
        window?.title = Self.localizedWindowTitle
    }

    public static var localizedPreferencesCommandTitle: String {
        L10n.tr("偏好设置…", "Preferences…")
    }

    private static var localizedWindowTitle: String {
        L10n.tr(
            "边匣 (Folder Slice) — 偏好设置 (v1.3)",
            "Folder Slice — Preferences (v1.3)"
        )
    }

    public func windowWillClose(_: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onWindowVisibilityChanged?(false)
    }
}

// MARK: - Phase 4 F-24: Native AppKit Global Shortcut Recorder View

struct CarbonShortcutRecorderView: NSViewRepresentable {
    let formattedDisplay: String
    var onRecordingStateChanged: ((Bool) -> Void)? = nil
    let onRecordShortcut: (UInt32, UInt32) -> Void

    func makeNSView(context _: Context) -> ShortcutCaptureButton {
        ShortcutCaptureButton()
    }

    func updateNSView(_ nsView: ShortcutCaptureButton, context _: Context) {
        nsView.formattedDisplay = formattedDisplay
        nsView.onRecordingStateChanged = onRecordingStateChanged
        nsView.onRecordShortcut = onRecordShortcut
        nsView.refreshDisplayTitle()
    }

    final class ShortcutCaptureButton: NSButton {
        var formattedDisplay: String = "⌥Space"
        var onRecordingStateChanged: ((Bool) -> Void)?
        var onRecordShortcut: ((UInt32, UInt32) -> Void)?
        private var isRecording: Bool = false {
            didSet {
                if oldValue != isRecording {
                    onRecordingStateChanged?(isRecording)
                }
            }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            bezelStyle = .rounded
            font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
            target = self
            action = #selector(toggleRecording)
            refreshDisplayTitle()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var acceptsFirstResponder: Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil && isRecording {
                isRecording = false
                refreshDisplayTitle()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc
        private func toggleRecording() {
            isRecording.toggle()
            if isRecording {
                window?.makeFirstResponder(self)
            }
            refreshDisplayTitle()
        }

        override func resignFirstResponder() -> Bool {
            isRecording = false
            refreshDisplayTitle()
            return super.resignFirstResponder()
        }

        func refreshDisplayTitle() {
            if isRecording {
                title = L10n.tr("按下快捷键… (Esc取消)", "Press keys… (Esc)")
            } else {
                title = "⌨️ \(formattedDisplay)"
            }
        }

        override func keyDown(with event: NSEvent) {
            guard isRecording else {
                super.keyDown(with: event)
                return
            }
            if event.keyCode == 53 { // Esc -> cancel recording
                isRecording = false
                refreshDisplayTitle()
                return
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let carbonMods = CarbonHotKeyFormatter.carbonModifiers(
                command: flags.contains(.command),
                option: flags.contains(.option),
                control: flags.contains(.control),
                shift: flags.contains(.shift)
            )
            let code = UInt32(event.keyCode)
            guard CarbonHotKeyFormatter.isValidGlobalHotKey(keyCode: code, modifiers: carbonMods) else {
                NSSound.beep()
                return
            }
            isRecording = false
            refreshDisplayTitle()
            onRecordShortcut?(code, carbonMods)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if isRecording {
                keyDown(with: event)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }
}

struct SettingsAndOnboardingView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var onboardingStep: Int = 1
    @State private var newGroupTitle: String = ""
    @State private var customRuleBundleID: String = ""
    @State private var customRuleAppName: String = ""
    @State private var selectedRuleGroupID: UUID?
    @State private var customExcludedBundleID: String = ""

    var body: some View {
        let _ = coordinator.languageRevision
        VStack(spacing: 0) {
            if coordinator.isShowingFirstLaunchOnboarding {
                firstLaunchOnboardingBanner
                Divider()
            }

            TabView {
                generalAndTriggersTab
                    .tabItem {
                        Label(L10n.tr("触发与通用", "Triggers & General"), systemImage: "cursorarrow.motionlines")
                    }

                groupsAndFoldersTab
                    .tabItem {
                        Label(L10n.tr("分组与目录", "Groups & Folders"), systemImage: "folder.badge.gearshape")
                    }

                previewAndSafetyTab
                    .tabItem {
                        Label(L10n.tr("预览与创作者工具", "Preview & Creator Tools"), systemImage: "eye.square")
                    }

                permissionsAndDiagnosticsTab
                    .tabItem {
                        Label(L10n.tr("权限与诊断", "Permissions & Diagnostics"), systemImage: "checkmark.shield")
                    }
            }
            .padding(14)
        }
        .frame(minWidth: 660, minHeight: 540)
    }

    // MARK: - Skippable 3-Step First-Launch Onboarding Guide (Phase 1 F-12)

    private var firstLaunchOnboardingBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(
                    L10n.tr("欢迎使用「边匣」— 3 步快速开始（支持随时跳过）", "Welcome to Folder Slice — 3-Step Quick Start (Skippable)"),
                    systemImage: "sparkles"
                )
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(L10n.tr("步骤 \(onboardingStep) / 3", "Step \(onboardingStep) / 3"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button(L10n.tr("跳过引导", "Skip")) {
                    coordinator.completeOnboarding()
                }
                .controlSize(.small)
            }

            Group {
                if onboardingStep == 1 {
                    let hkText = coordinator.snapshot.triggerConfig.formattedMainHotKeyDisplay
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                L10n.tr(
                                    "第 1 步：零权限全局快捷键 \(hkText) 已自动就绪（可在下方录制自定义组合键）",
                                    "Step 1: Zero-TCC Global Hotkey \(hkText) is Ready (Customizable Below)"
                                )
                            )
                                .font(.system(size: 12, weight: .semibold))
                            Text(
                                L10n.tr(
                                    "即使不授予任何系统隐私权限，您也可以随时按 \(hkText) 或点击右上角菜单栏呼出悬浮面板，且默认不抢占当前前台软件光标与菜单栏。",
                                    "Even without any privacy permissions, press \(hkText) or click the menu bar icon anytime to summon the floating panel without stealing frontmost app focus."
                                )
                            )
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.tr("下一步：边缘唤醒 →", "Next: Edge Wake →")) {
                            onboardingStep = 2
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else if onboardingStep == 2 {
                    #if MAS_SANDBOX
                    let mainHkText = coordinator.snapshot.triggerConfig.formattedMainHotKeyDisplay
                    let qjHkText = coordinator.snapshot.triggerConfig.formattedQuickJumpHotKeyDisplay
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                L10n.tr(
                                    "第 2 步：配置 6pt Multi-slot 边缘停靠槽位与 \(qjHkText) Quick Jump",
                                    "Step 2: Use 6pt Multi-slot Edge Strips & \(qjHkText) Quick Jump"
                                )
                            )
                                .font(.system(size: 12, weight: .semibold))
                            Text(
                                L10n.tr(
                                    "App Sandbox 模式下无需申请全局输入监听，可通过 \(mainHkText)、\(qjHkText) 径向菜单或自有 6pt 屏幕边缘停靠条悬停/拖入唤醒。",
                                    "In App Sandbox mode, global Input Monitoring is not required — summon via \(mainHkText), \(qjHkText) Quick Jump, or 6pt Multi-slot edge dock strips."
                                )
                            )
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.tr("下一步：添加目录 →", "Next: Add Folders →")) {
                            onboardingStep = 3
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    #else
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                L10n.tr(
                                    "第 2 步（可选）：开启屏幕边缘悬停 & 拖拽文件触边唤醒",
                                    "Step 2 (Optional): Enable Screen Edge Hover & Drag-to-Edge Wake"
                                )
                            )
                                .font(.system(size: 12, weight: .semibold))
                            Text(
                                L10n.tr(
                                    "需要 macOS「输入监听 (Input Monitoring)」权限以只读检测鼠标触碰屏幕边缘（绝不监听任何键盘输入）。若暂不开启可直接跳过。",
                                    "Requires macOS Input Monitoring (.listenOnly pointer coordinates only; zero keyboard monitoring). Skip anytime if you prefer hotkey mode."
                                )
                            )
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.tr("开启输入监听", "Grant Input Monitoring")) {
                            Task { await coordinator.requestInputMonitoringAuthorization() }
                        }
                        .controlSize(.small)
                        Button(L10n.tr("下一步：添加目录 →", "Next: Add Folders →")) {
                            onboardingStep = 3
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    #endif
                } else {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                L10n.tr(
                                    "第 3 步：挂载您的常用文件夹（桌面 / 下载 / 项目素材）",
                                    "Step 3: Bind Your Favorite Folders (Desktop / Downloads / Assets)"
                                )
                            )
                                .font(.system(size: 12, weight: .semibold))
                            Text(
                                L10n.tr(
                                    "使用系统文件选择器按需授权（不索取完全磁盘访问权限），重启系统后自动持久恢复。",
                                    "Authorized on demand via NSOpenPanel Security-Scoped Bookmarks (no Full Disk Access needed); survives system restarts."
                                )
                            )
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.tr("选择文件夹…", "Choose Folder…")) {
                            Task { await coordinator.promptAndAddFolderSources() }
                        }
                        .controlSize(.small)
                        Button(L10n.tr("完成并呼出面板", "Finish & Open Panel")) {
                            coordinator.completeOnboarding()
                            Task { await coordinator.togglePanelFromStatusBar() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.09))
    }

    // MARK: - Tab 1: General & Triggers

    private var generalAndTriggersTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox(L10n.tr("屏幕边缘唤醒与 DragToEdgeWake", "Screen Edge Wake & DragToEdgeWake")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 16) {
                            Text(L10n.tr("启用边缘热区：", "Active Edges:"))
                                .font(.system(size: 12, weight: .medium))
                            ForEach(ScreenEdge.allCases, id: \.self) { edge in
                                Toggle(
                                    edge.displayName,
                                    isOn: Binding(
                                        get: { coordinator.snapshot.triggerConfig.enabledEdges.contains(edge) },
                                        set: { enabled in
                                            Task { await coordinator.setEdgeEnabled(edge, enabled: enabled) }
                                        }
                                    )
                                )
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                            }
                        }

                        HStack(spacing: 18) {
                            Toggle(
                                L10n.tr("拖拽文件触边唤醒 (DragToEdgeWake)", "Drag Files to Edge Wake (DragToEdgeWake)"),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.enableDragToEdgeWake },
                                    set: { val in Task { await coordinator.setDragToEdgeWakeEnabled(val) } }
                                )
                            )
                            .font(.system(size: 12))

                            Toggle(
                                L10n.tr("高速撞边轻扫加速 (Edge Flick 60ms)", "Fast Edge Flick Acceleration (60ms)"),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.enableEdgeFlick },
                                    set: { val in Task { await coordinator.setEdgeFlickEnabled(val) } }
                                )
                            )
                            .font(.system(size: 12))
                        }

                        HStack(spacing: 18) {
                            Toggle(
                                L10n.tr("多显示器仅最外侧物理边缘触发", "Outer Display Edges Only (Multi-Monitor)"),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.onlyOuterDisplayEdges },
                                    set: { val in Task { await coordinator.setOnlyOuterEdges(val) } }
                                )
                            )
                            .font(.system(size: 12))

                            Toggle(
                                L10n.tr("前台全屏应用逐屏免打扰抑制", "Per-Display Full-Screen Suppression"),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.suppressInFullScreen },
                                    set: { val in Task { await coordinator.setSuppressInFullScreen(val) } }
                                )
                            )
                            .font(.system(size: 12))
                        }

                        Toggle(
                            L10n.tr(
                                "macOS 15 Sequoia 边缘窗口平铺 (Window Tiling) 智能避让防冲突",
                                "macOS 15 Sequoia Window Tiling Edge Conflict Avoidance"
                            ),
                            isOn: Binding(
                                get: { coordinator.snapshot.triggerConfig.avoidMacOS15WindowTilingConflict },
                                set: { val in Task { await coordinator.setAvoidMacOS15WindowTilingConflict(val) } }
                            )
                        )
                        .font(.system(size: 12))

                        HStack {
                            Text(
                                L10n.tr(
                                    "悬停防误触驻留阈值：\(coordinator.snapshot.triggerConfig.hoverDwellMilliseconds) ms",
                                    "Hover Dwell Delay: \(coordinator.snapshot.triggerConfig.hoverDwellMilliseconds) ms"
                                )
                            )
                                .font(.system(size: 12))
                                .frame(width: 230, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(coordinator.snapshot.triggerConfig.hoverDwellMilliseconds) },
                                    set: { val in Task { await coordinator.setHoverDwellMilliseconds(Int(val)) } }
                                ),
                                in: 50 ... 500,
                                step: 25
                            )
                        }

                        HStack {
                            Text(
                                L10n.tr(
                                    "指针离开自动收起延迟：\(coordinator.snapshot.triggerConfig.autoHideDelayMilliseconds) ms",
                                    "Auto-Hide Delay: \(coordinator.snapshot.triggerConfig.autoHideDelayMilliseconds) ms"
                                )
                            )
                                .font(.system(size: 12))
                                .frame(width: 230, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(coordinator.snapshot.triggerConfig.autoHideDelayMilliseconds) },
                                    set: { val in Task { await coordinator.setAutoHideDelayMilliseconds(Int(val)) } }
                                ),
                                in: 150 ... 1200,
                                step: 50
                            )
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("全局快捷键录制、Hold-to-Peek 模式、语言与启动 (Phase 4 F-24)", "Global Hotkey Recorder, Hold-to-Peek, Language & Login (Phase 4 F-24)")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(L10n.tr("主悬浮面板全局热键：", "Main Panel Global Hotkey:"))
                                .font(.system(size: 12, weight: .medium))

                            CarbonShortcutRecorderView(
                                formattedDisplay: coordinator.snapshot.triggerConfig.formattedMainHotKeyDisplay,
                                onRecordingStateChanged: { recording in
                                    coordinator.triggerEngine.setShortcutRecorderSuspended(recording)
                                }
                            ) { code, mods in
                                Task { _ = await coordinator.setMainHotKey(keyCode: code, modifiers: mods) }
                            }
                            .frame(width: 168, height: 24)
                            .help(L10n.tr("点击后直接按下新的组合键以规避与 Raycast / Alfred 等快捷键冲突", "Click and press a new key combination to avoid Raycast / Alfred conflicts"))

                            Button(L10n.tr("恢复默认 (⌥Space)", "Reset (⌥Space)")) {
                                Task { await coordinator.resetMainHotKeyToDefault() }
                            }
                            .controlSize(.mini)

                            if coordinator.snapshot.triggerConfig.hotKeyCode != nil {
                                Button(L10n.tr("停用", "Disable")) {
                                    Task { _ = await coordinator.setMainHotKey(keyCode: nil, modifiers: nil) }
                                }
                                .controlSize(.mini)
                            }

                            Spacer()
                            statusPill(
                                coordinator.triggerDiagnostics.isHotKeyRegistered
                                    ? L10n.tr("已激活", "Active")
                                    : (coordinator.snapshot.triggerConfig.hotKeyCode == nil
                                        ? L10n.tr("已停用", "Disabled")
                                        : L10n.tr("未注册 / 快捷键冲突", "Conflict / Inactive")),
                                color: coordinator.triggerDiagnostics.isHotKeyRegistered ? .green : .orange
                            )
                        }

                        HStack(spacing: 12) {
                            Picker(
                                L10n.tr("快捷键呼出交互模式：", "Hotkey Behavior Mode:"),
                                selection: Binding(
                                    get: { coordinator.snapshot.triggerConfig.hotKeyInteractionMode },
                                    set: { mode in Task { await coordinator.setHotKeyInteractionMode(mode) } }
                                )
                            ) {
                                ForEach(HotKeyInteractionMode.allCases, id: \.self) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .frame(maxWidth: 460)
                            Spacer()
                        }

                        HStack(spacing: 16) {
                            Picker(
                                L10n.tr("界面语言 (Language)：", "Interface Language:"),
                                selection: Binding(
                                    get: { coordinator.uiPreferences.languagePreference },
                                    set: { pref in coordinator.setLanguagePreference(pref) }
                                )
                            ) {
                                ForEach(AppLanguagePreference.allCases, id: \.self) { pref in
                                    Text(pref.displayName).tag(pref)
                                }
                            }
                            .frame(maxWidth: 300)
                            .accessibilityIdentifier("settings.languagePicker")

                            Spacer()
                        }

                        HStack {
                            Toggle(
                                L10n.tr("登录 macOS 时自动启动 (SMAppService.mainApp)", "Launch at Login (SMAppService.mainApp)"),
                                isOn: Binding(
                                    get: { coordinator.isLaunchAtLoginEnabled },
                                    set: { enabled in try? coordinator.setLaunchAtLogin(enabled) }
                                )
                            )
                            .font(.system(size: 12))

                            Spacer()

                            Button(L10n.tr("立即呼出 / 隐藏悬浮面板", "Toggle Floating Panel Now")) {
                                Task { await coordinator.togglePanelFromStatusBar() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("Quick Jump 径向分组快捷菜单 (Phase 2 F-17)", "Quick Jump Radial Group Switcher (Phase 2 F-17)")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Toggle(
                                L10n.tr(
                                    "启用零权限 Quick Jump 组合键 (数字键 1–9 瞬切)：",
                                    "Enable Zero-TCC Quick Jump Hotkey (Press 1–9):"
                                ),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.quickJumpHotKeyCode != nil },
                                    set: { enabled in Task { await coordinator.setQuickJumpHotKeyEnabled(enabled) } }
                                )
                            )
                            .font(.system(size: 12))

                            if coordinator.snapshot.triggerConfig.quickJumpHotKeyCode != nil {
                                CarbonShortcutRecorderView(
                                    formattedDisplay: coordinator.snapshot.triggerConfig.formattedQuickJumpHotKeyDisplay,
                                    onRecordingStateChanged: { recording in
                                        coordinator.triggerEngine.setShortcutRecorderSuspended(recording)
                                    }
                                ) { code, mods in
                                    Task { _ = await coordinator.setQuickJumpCustomHotKey(keyCode: code, modifiers: mods) }
                                }
                                .frame(width: 150, height: 24)

                                Button(L10n.tr("默认 (⌃⌥Space)", "Default (⌃⌥Space)")) {
                                    Task { await coordinator.resetQuickJumpHotKeyToDefault() }
                                }
                                .controlSize(.mini)
                            }

                            Spacer()
                            statusPill(
                                coordinator.triggerDiagnostics.isQuickJumpHotKeyRegistered
                                    ? L10n.tr("已激活", "Active")
                                    : L10n.tr("未启用", "Disabled"),
                                color: coordinator.triggerDiagnostics.isQuickJumpHotKeyRegistered ? .green : .secondary
                            )
                        }

                        #if !MAS_SANDBOX
                        HStack(spacing: 16) {
                            Text(L10n.tr("屏幕角落悬停呼出：", "Screen Corner Hover:"))
                                .font(.system(size: 12))
                            Picker(
                                "",
                                selection: Binding<ScreenCorner?>(
                                    get: { coordinator.snapshot.triggerConfig.quickJumpCorner },
                                    set: { corner in Task { await coordinator.setQuickJumpCorner(corner) } }
                                )
                            ) {
                                Text(L10n.tr("不启用角落触发", "Disabled")).tag(ScreenCorner?.none)
                                ForEach(ScreenCorner.allCases, id: \.self) { corner in
                                    Text(corner.displayName).tag(Optional(corner))
                                }
                            }
                            .frame(width: 150)

                            Text(L10n.tr("双击修饰键呼出：", "Double-Tap Modifier:"))
                                .font(.system(size: 12))
                            Picker(
                                "",
                                selection: Binding<DoubleTapModifierOption>(
                                    get: { coordinator.snapshot.triggerConfig.quickJumpDoubleTapModifier },
                                    set: { opt in Task { await coordinator.setQuickJumpDoubleTapModifier(opt) } }
                                )
                            ) {
                                ForEach(DoubleTapModifierOption.allCases, id: \.self) { opt in
                                    Text(opt.displayName).tag(opt)
                                }
                            }
                            .frame(width: 160)
                            Spacer()
                        }

                        Divider()

                        HStack {
                            Toggle(
                                L10n.tr(
                                    "启用全局鼠标中键单击呼出 Quick Jump（需辅助功能拦截中键粘贴/关标签）",
                                    "Enable Global Middle-Click for Quick Jump (Requires Accessibility to intercept middle-click)"
                                ),
                                isOn: Binding(
                                    get: { coordinator.snapshot.triggerConfig.enableQuickJumpMiddleClick },
                                    set: { enabled in
                                        Task {
                                            await coordinator.setQuickJumpMiddleClickEnabled(
                                                enabled,
                                                promptAccessibilityIfNeeded: enabled
                                            )
                                        }
                                    }
                                )
                            )
                            .font(.system(size: 12))
                            Spacer()
                        }

                        if coordinator.snapshot.triggerConfig.enableQuickJumpMiddleClick && coordinator.accessibilityStatus != .granted {
                            let qjHkLabel = coordinator.snapshot.triggerConfig.formattedQuickJumpHotKeyDisplay
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(.orange)
                                Text(
                                    L10n.tr(
                                        "未授予辅助功能权限，已自动安全降级为 \(qjHkLabel) 快捷键呼出 Quick Jump（不影响边缘悬停，也不拦截原生鼠标中键）。",
                                        "Accessibility not granted — safely degraded to \(qjHkLabel) hotkey for Quick Jump (edge wake & native middle-click unaffected)."
                                    )
                                )
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button(L10n.tr("授权辅助功能", "Grant Accessibility")) {
                                    Task { await coordinator.requestAccessibilityAuthorization() }
                                }
                                .controlSize(.mini)
                            }
                        }
                        #endif
                    }
                    .padding(8)
                }

                #if !MAS_SANDBOX
                GroupBox(L10n.tr("边缘唤醒免打扰应用黑名单 (Do-Not-Disturb Excluded Apps — Phase 4 F-24)", "Edge-Wake Do-Not-Disturb App Blacklist (Phase 4 F-24)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(
                            L10n.tr(
                                "当以下任一应用处于前台（例如游戏、远程桌面、全屏观影播放器）时，自动暂停屏幕边缘悬停与 DragToEdgeWake 防误触，全局快捷键仍可随时呼出。",
                                "When any listed app is frontmost (e.g. games, remote desktop, media players), screen edge wake & DragToEdgeWake pause automatically while global hotkeys remain active."
                            )
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            TextField(
                                L10n.tr("输入应用 Bundle ID (如 com.valvesoftware.steam)…", "Enter App Bundle ID (e.g. com.valvesoftware.steam)…"),
                                text: $customExcludedBundleID
                            )
                            .textFieldStyle(.roundedBorder)

                            Button(L10n.tr("添加", "Add")) {
                                let bid = customExcludedBundleID
                                customExcludedBundleID = ""
                                Task { await coordinator.addExcludedAppBundleID(bid) }
                            }
                            .controlSize(.small)
                            .disabled(customExcludedBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Menu(L10n.tr("从运行中应用选取…", "From Running Apps…")) {
                                let runningApps = NSWorkspace.shared.runningApplications.filter {
                                    $0.activationPolicy == .regular
                                        && $0.bundleIdentifier != nil
                                        && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                                }
                                ForEach(runningApps, id: \.processIdentifier) { app in
                                    let bid = app.bundleIdentifier ?? ""
                                    let name = app.localizedName ?? bid
                                    Button("\(name) (\(bid))") {
                                        Task { await coordinator.addExcludedAppBundleID(bid) }
                                    }
                                }
                            }
                            .controlSize(.small)
                            .frame(width: 145)

                            Button(L10n.tr("浏览应用程序…", "Browse Apps…")) {
                                Task { await coordinator.promptAndAddExcludedApplicationBundles() }
                            }
                            .controlSize(.small)
                        }

                        let excludedSorted = coordinator.snapshot.triggerConfig.excludedBundleIDs.sorted()
                        if excludedSorted.isEmpty {
                            Text(L10n.tr("当前未配置任何边缘免打扰应用。", "No excluded Do-Not-Disturb apps configured."))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(excludedSorted, id: \.self) { bundleID in
                                HStack {
                                    Image(systemName: "moon.zzz.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.orange)
                                    Text(bundleID)
                                        .font(.system(size: 11.5, design: .monospaced))
                                    Spacer()
                                    Button(L10n.tr("移除", "Remove")) {
                                        Task { await coordinator.removeExcludedAppBundleID(bundleID) }
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                    .padding(8)
                }
                #endif
            }
            .padding(6)
        }
    }

    // MARK: - Tab 2: Groups, Sources & Pinned Items

    private var groupsAndFoldersTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox(L10n.tr("文件夹分组 (Folder Groups)", "Folder Groups")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField(
                                L10n.tr("输入新分组名称（例如：视频素材 / 设计资产）…", "Enter new group name (e.g. Video Assets / Design)…"),
                                text: $newGroupTitle
                            )
                                .textFieldStyle(.roundedBorder)
                            Button(L10n.tr("新建分组", "New Group")) {
                                let name = newGroupTitle
                                newGroupTitle = ""
                                Task { await coordinator.createGroup(name: name) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        ForEach(Array(coordinator.snapshot.groups.enumerated()), id: \.element.id) { gIdx, group in
                            let isCurrent = (coordinator.activeGroupID == group.id)
                            HStack(spacing: 6) {
                                Menu {
                                    ForEach(FolderGroup.curatedSymbolPalette, id: \.self) { symbol in
                                        Button {
                                            Task { await coordinator.setGroupSymbol(groupID: group.id, symbolName: symbol) }
                                        } label: {
                                            Label(symbol, systemImage: symbol)
                                        }
                                    }
                                } label: {
                                    Image(systemName: group.symbolName)
                                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                                }
                                .menuStyle(.borderlessButton)
                                .frame(width: 24)
                                .help(L10n.tr("更换分组图标", "Change Group Icon"))

                                Text(group.name)
                                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                Text(
                                    L10n.tr(
                                        "(\(group.sources.count) 个目录 · \(group.pinnedItems.count) 个置顶)",
                                        "(\(group.sources.count) folders · \(group.pinnedItems.count) pinned)"
                                    )
                                )
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if coordinator.snapshot.groups.count > 1 {
                                    Button {
                                        Task { await coordinator.moveGroup(groupID: group.id, offset: -1) }
                                    } label: {
                                        Image(systemName: "arrow.up")
                                    }
                                    .controlSize(.mini)
                                    .disabled(gIdx == 0)

                                    Button {
                                        Task { await coordinator.moveGroup(groupID: group.id, offset: 1) }
                                    } label: {
                                        Image(systemName: "arrow.down")
                                    }
                                    .controlSize(.mini)
                                    .disabled(gIdx == coordinator.snapshot.groups.count - 1)
                                }
                                Menu(dockModeDisplayLabel(group.preferredDockMode)) {
                                    Section(L10n.tr("边缘滑出抽屉", "Edge Slide-Out Drawer")) {
                                        ForEach(ScreenEdge.allCases, id: \.self) { edge in
                                            Button("\(L10n.tr("抽屉", "Drawer")): \(edge.displayName)") {
                                                Task { await coordinator.setGroupDockMode(groupID: group.id, dockMode: .edgeDrawer(edge)) }
                                            }
                                        }
                                    }
                                    Section(L10n.tr("Multi-slot 停靠槽位 (收起保留 6pt 指示条)", "Multi-slot Dock (6pt Edge Handle)")) {
                                        ForEach(ScreenEdge.allCases, id: \.self) { edge in
                                            Button("\(L10n.tr("槽位", "Slot")): \(edge.displayName)") {
                                                Task { await coordinator.setGroupDockMode(groupID: group.id, dockMode: .multiSlot(edge)) }
                                            }
                                        }
                                    }
                                    Divider()
                                    Button(L10n.tr("自由悬浮窗 (Free Floating)", "Free Floating Window")) {
                                        Task { await coordinator.setGroupDockMode(groupID: group.id, dockMode: .freeFloating) }
                                    }
                                }
                                .controlSize(.mini)
                                .frame(width: 138)
                                if !isCurrent {
                                    Button(L10n.tr("设为当前", "Set Active")) {
                                        Task { await coordinator.switchActiveGroup(to: group.id, reason: .userManualSelect) }
                                    }
                                    .controlSize(.mini)
                                } else {
                                    statusPill(L10n.tr("当前激活", "Active"), color: .accentColor)
                                }
                                if coordinator.snapshot.groups.count > 1 {
                                    Button(L10n.tr("删除", "Delete")) {
                                        Task { await coordinator.deleteGroup(groupID: group.id) }
                                    }
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("当前分组已绑定目录 (Security-Scoped Bookmarks)", "Bound Folders in Active Group (Security-Scoped Bookmarks)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        let sources = coordinator.panelModel.activeGroup?.sources ?? []
                        if sources.isEmpty {
                            Text(L10n.tr("当前分组尚未绑定任何目录。点击下方按钮添加常用文件夹。", "No folders bound to this group yet. Click below to add favorite folders."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(sources) { source in
                                let brokenReason = coordinator.panelModel.brokenSourceReasons[source.id]
                                HStack {
                                    Image(systemName: brokenReason == nil ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(brokenReason == nil ? .green : .orange)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Text(source.displayName)
                                                .font(.system(size: 12, weight: .semibold))
                                            if source.hasCustomLayoutOverride {
                                                statusPill(L10n.tr("独立视图/排序", "Custom View/Sort"), color: .blue)
                                            }
                                        }
                                        Text(brokenReason ?? source.bookmark.lastKnownPath)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(brokenReason == nil ? Color.secondary : Color.orange)
                                    }
                                    Spacer()
                                    if source.hasCustomLayoutOverride {
                                        Button(L10n.tr("重置视图", "Reset View")) {
                                            Task { await coordinator.clearFolderSourceLayoutOverride(sourceID: source.id) }
                                        }
                                        .controlSize(.mini)
                                    }
                                    if brokenReason != nil {
                                        Button(L10n.tr("重新定位", "Relocate")) {
                                            Task { await coordinator.relinkFolderSource(sourceID: source.id) }
                                        }
                                        .controlSize(.mini)
                                    }
                                    Button(L10n.tr("移除", "Remove")) {
                                        Task { await coordinator.removeFolderSource(sourceID: source.id) }
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }

                        HStack {
                            Button(L10n.tr("添加文件夹到当前分组…", "Add Folder to Active Group…")) {
                                Task { await coordinator.promptAndAddFolderSources() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(L10n.tr("校验全部书签状态", "Verify All Bookmarks")) {
                                Task { await coordinator.verifyAndRestoreAllBookmarks() }
                            }
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("前景应用感知自动切换分组 (Bundle ID Context Rules — Phase 2 F-16)", "Foreground App Context Auto-Switching (Bundle ID Rules — Phase 2 F-16)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(
                            L10n.tr(
                                "当您切换到指定软件（如 Final Cut Pro / Figma / Xcode）时自动激活对应分组，零 TCC 权限；手动切组后将在保护窗口期内防跳回。",
                                "Automatically activates the linked folder group when switching to specified apps (e.g. Final Cut Pro / Figma / Xcode) with zero TCC permissions; manual selection engages a lock window."
                            )
                        )
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            TextField(L10n.tr("Bundle ID (如 com.apple.FinalCut)", "Bundle ID (e.g. com.apple.FinalCut)"), text: $customRuleBundleID)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 190)
                            TextField(L10n.tr("显示名称", "App Name"), text: $customRuleAppName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)

                            Menu(L10n.tr("从已运行应用选取…", "Pick Running App…")) {
                                let runningApps = NSWorkspace.shared.runningApplications.filter {
                                    $0.activationPolicy == .regular
                                        && $0.bundleIdentifier != nil
                                        && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                                }
                                ForEach(runningApps, id: \.processIdentifier) { app in
                                    let bID = app.bundleIdentifier ?? ""
                                    let name = app.localizedName ?? bID
                                    Button("\(name) (\(bID))") {
                                        customRuleBundleID = bID
                                        customRuleAppName = name
                                    }
                                }
                            }
                            .controlSize(.small)
                            .frame(width: 140)

                            Picker(
                                "",
                                selection: Binding<UUID>(
                                    get: { selectedRuleGroupID ?? coordinator.activeGroupID ?? coordinator.snapshot.groups.first?.id ?? UUID() },
                                    set: { selectedRuleGroupID = $0 }
                                )
                            ) {
                                ForEach(coordinator.snapshot.groups) { grp in
                                    Text(grp.name).tag(grp.id)
                                }
                            }
                            .frame(width: 115)

                            Button(L10n.tr("添加规则", "Add Rule")) {
                                let targetGrp = selectedRuleGroupID ?? coordinator.activeGroupID ?? coordinator.snapshot.groups.first?.id
                                guard let targetGrp else { return }
                                let bID = customRuleBundleID
                                let name = customRuleAppName
                                customRuleBundleID = ""
                                customRuleAppName = ""
                                Task {
                                    _ = await coordinator.addAppContextRule(
                                        targetBundleID: bID,
                                        targetAppName: name,
                                        targetGroupID: targetGrp
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(customRuleBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if coordinator.snapshot.appContextRules.isEmpty {
                            Text(L10n.tr("暂未配置前景应用自动切组规则。", "No foreground app auto-switching rules configured."))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(coordinator.snapshot.appContextRules) { rule in
                                let targetGroupName = coordinator.snapshot.groups.first(where: { $0.id == rule.targetGroupID })?.name
                                    ?? L10n.tr("已删除分组", "Deleted Group")
                                HStack {
                                    Toggle(
                                        "",
                                        isOn: Binding(
                                            get: { rule.isEnabled },
                                            set: { val in Task { await coordinator.setAppContextRuleEnabled(ruleID: rule.id, isEnabled: val) } }
                                        )
                                    )
                                    .labelsHidden()
                                    Text(rule.targetAppName)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text("(\(rule.targetBundleID))")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    statusPill(targetGroupName, color: .accentColor)
                                    Spacer()
                                    Button(L10n.tr("移除", "Remove")) {
                                        Task { await coordinator.removeAppContextRule(ruleID: rule.id) }
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }

                        HStack {
                            Text(
                                L10n.tr(
                                    "手动切换分组后的防打扰锁定窗口：\(coordinator.snapshot.triggerConfig.manualGroupOverrideLockSeconds) 秒",
                                    "Manual Override Lock Window: \(coordinator.snapshot.triggerConfig.manualGroupOverrideLockSeconds) s"
                                )
                            )
                                .font(.system(size: 11.5))
                                .frame(width: 240, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(coordinator.snapshot.triggerConfig.manualGroupOverrideLockSeconds) },
                                    set: { val in Task { await coordinator.setManualGroupOverrideLockSeconds(Int(val)) } }
                                ),
                                in: 10 ... 300,
                                step: 10
                            )
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("跨设备脱敏工作台方案导入与导出 (Workspace Profile — Phase 5 F-28)", "Sanitized Cross-Device Workspace Profile Import & Export (Phase 5 F-28)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(
                            L10n.tr(
                                "导出方案时会自动剥离设备绑定的二进制安全书签 (bookmarkData) 并将主目录路径脱敏为 ~/ 相对提示，保护隐私且支持多台 Mac 迁移分组拓扑、图标、快捷键、每目录视图/排序记忆与自动切组规则；导入时本机同名目录将自动绑定，缺失目录支持一键重定位。",
                                "Exporting strips device-bound binary bookmarkData and converts home paths to portable ~/ hints for safe multi-Mac migration of groups, icons, shortcuts, per-folder view/sort memory, and app rules; importing auto-binds matching local folders and marks missing ones for 1-click relocate."
                            )
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            Button(L10n.tr("导出脱敏配置方案 (.json)…", "Export Sanitized Profile (.json)…")) {
                                coordinator.promptExportWorkspaceProfile()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(L10n.tr("合并导入方案…", "Merge Import Profile…")) {
                                Task { await coordinator.promptImportWorkspaceProfile(mode: .merge) }
                            }
                            .controlSize(.small)

                            Button(L10n.tr("覆盖替换导入…", "Replace Import Profile…")) {
                                Task { await coordinator.promptImportWorkspaceProfile(mode: .replace) }
                            }
                            .controlSize(.small)

                            Spacer()
                        }
                    }
                    .padding(8)
                }
            }
            .padding(6)
        }
    }

    // MARK: - Tab 3: Preview, Appearance & Conflict Safety

    private var previewAndSafetyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox(L10n.tr("快速预览与视图外观", "Quick Preview & Appearance")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 20) {
                            Picker(
                                L10n.tr("默认视图模式：", "Default View:"),
                                selection: Binding(
                                    get: { coordinator.uiPreferences.panelViewMode },
                                    set: { mode in Task { await coordinator.setGlobalDefaultPanelViewMode(mode) } }
                                )
                            ) {
                                ForEach(PanelViewMode.allCases, id: \.self) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .frame(width: 190)

                            Picker(
                                L10n.tr("网格缩略图尺寸：", "Grid Thumbnails:"),
                                selection: Binding(
                                    get: { coordinator.uiPreferences.thumbnailSizeTier },
                                    set: { tier in coordinator.setGlobalDefaultThumbnailSizeTier(tier) }
                                )
                            ) {
                                ForEach(ThumbnailSizeTier.allCases, id: \.self) { tier in
                                    Text(tier.displayName).tag(tier)
                                }
                            }
                            .frame(width: 220)
                        }

                        HStack(spacing: 16) {
                            Picker(
                                L10n.tr("剪贴板截图 ⌘V 默认落盘格式：", "Default ⌘V Clipboard Image Format:"),
                                selection: Binding(
                                    get: { coordinator.panelModel.scratchpadDefaultImageFormat },
                                    set: { fmt in coordinator.setScratchpadDefaultImageFormat(fmt) }
                                )
                            ) {
                                ForEach(ScratchpadImageFormat.allCases, id: \.self) { fmt in
                                    Text(fmt.displayName).tag(fmt)
                                }
                            }
                            .frame(maxWidth: 380)
                            Spacer()
                        }

                        Toggle(
                            L10n.tr(
                                "启用指针悬停自动轻量预览（独立非激活子面板，严禁调用 QLPreviewPanel.shared）",
                                "Enable Hover Peek Preview (Independent non-activating child panel; never calls QLPreviewPanel.shared)"
                            ),
                            isOn: Binding(
                                get: { coordinator.panelModel.hoverPreviewEnabled },
                                set: { enabled in coordinator.setHoverPreviewEnabled(enabled) }
                            )
                        )
                        .font(.system(size: 12))

                        if coordinator.panelModel.hoverPreviewEnabled {
                            HStack {
                                Text(
                                    L10n.tr(
                                        "悬停预览防抖延迟：\(coordinator.panelModel.hoverPreviewDelayMilliseconds) ms",
                                        "Hover Preview Delay: \(coordinator.panelModel.hoverPreviewDelayMilliseconds) ms"
                                    )
                                )
                                    .font(.system(size: 12))
                                    .frame(width: 200, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { Double(coordinator.panelModel.hoverPreviewDelayMilliseconds) },
                                        set: { val in coordinator.setHoverPreviewDelayMilliseconds(Int(val)) }
                                    ),
                                    in: 150 ... 600,
                                    step: 25
                                )
                            }
                        }

                        Divider()

                        HStack(spacing: 18) {
                            Picker(
                                L10n.tr("Pin to Desktop 常驻层级：", "Pin to Desktop Level:"),
                                selection: Binding(
                                    get: { coordinator.panelModel.pinWindowLevelMode },
                                    set: { mode in coordinator.setPinWindowLevelMode(mode) }
                                )
                            ) {
                                ForEach(PinWindowLevelMode.allCases, id: \.self) { levelMode in
                                    Text(levelMode.displayName).tag(levelMode)
                                }
                            }
                            .frame(width: 310)
                            Spacer()
                        }

                        HStack {
                            let springDelay = coordinator.uiPreferences.springLoadDelayMilliseconds
                            Text(
                                L10n.tr(
                                    "拖拽悬停弹簧加载文件夹延迟 (Spring-loaded)：\(springDelay) ms",
                                    "Spring-Loaded Folder Hover Delay: \(springDelay) ms"
                                )
                            )
                                .font(.system(size: 12))
                                .frame(width: 290, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(coordinator.uiPreferences.springLoadDelayMilliseconds) },
                                    set: { val in coordinator.setSpringLoadDelayMilliseconds(Int(val)) }
                                ),
                                in: 300 ... 1200,
                                step: 50
                            )
                        }

                        Text(
                            L10n.tr(
                                "已内置扩展预览路由：图片/GIF · 视频/音频 · PDF · Markdown 富文本 · .srt/.vtt 字幕时间轴 (UTF-8/GB18030) · MIDI 合成试听 · 相机 RAW + EXIF · .fcpbundle/.app/.xcodeproj 原子包只读检视 · iCloud 占位零流量提示与 NSFilePromiseProvider 按需拖拽。",
                                "Built-in preview routers: Images/GIF · Video/Audio · PDF · Rich Markdown · .srt/.vtt Subtitle Timeline (UTF-8/GB18030) · MIDI Synth · Camera RAW + EXIF · .fcpbundle/.app/.xcodeproj Read-Only Bundle Inspector · Zero-Traffic iCloud Placeholder & NSFilePromiseProvider Drag."
                            )
                        )
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)

                        Divider()

                        HStack {
                            let cacheSizeText = ByteCountFormatter.string(
                                fromByteCount: coordinator.cachedThumbnailDiskBytes,
                                countStyle: .file
                            )
                            Text(
                                L10n.tr(
                                    "缩略图磁盘 LRU 缓存占用：\(cacheSizeText)",
                                    "Thumbnail Disk LRU Cache Size: \(cacheSizeText)"
                                )
                            )
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.tr("一键清理缩略图缓存", "Clear Thumbnail Cache")) {
                                Task { await coordinator.clearAllThumbnailCaches() }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("本地离线创作者工具集 (CreatorToolsKit — Phase 3 F-21)", "Local Offline Creator Tools (CreatorToolsKit — Phase 3 F-21)")) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(
                                L10n.tr("100% 本机 CPU/GPU/ANE 离线执行 · 零云端上传 · 按需懒加载", "100% On-Device Offline Execution · Zero Network · Lazy-Loaded"),
                                systemImage: "wand.and.stars"
                            )
                            .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            statusPill(
                                coordinator.isCreatorToolsLoaded
                                    ? L10n.tr("已按需加载", "Loaded on Demand")
                                    : L10n.tr("待命零占用 (<60MB)", "Idle Zero-Footprint"),
                                color: coordinator.isCreatorToolsLoaded ? .blue : .green
                            )
                        }
                        Text(
                            L10n.tr(
                                "• 批量图片转换与压缩：在面板右键选中图片（支持多选），一键导出 WebP (RFC 9649 VP8L)、JPEG、HEIC、PNG、限制长边 1920px 或剥离 EXIF/GPS 隐私元数据。\n• 本地图片文字 OCR：基于 Vision (VNRecognizeTextRequest) 离线识别中英日韩文字并自动写入剪贴板，也可在 Space 图片预览顶栏一键触发。\n• 音视频快捷处理：基于 AVFoundation 离线提取纯音频 (.m4a)、视频转轻量 GIF 动图、压缩 H.264 1080p / HEVC 720p 并复制编解码器详情卡片。",
                                "• Batch Image Compression & Conversion: Right-click image(s) to export WebP (RFC 9649 VP8L), JPEG, HEIC, PNG, resize to max 1920px, or strip EXIF/GPS metadata.\n• Local Offline OCR: Vision VNRecognizeTextRequest recognizes CJK & English text offline, copies to clipboard, and opens an inline selectable card.\n• Audio/Video Quick Tools: AVFoundation offline audio extraction (.m4a), lightweight GIF clip export, H.264 1080p / HEVC 720p compression, and codec metadata card."
                            )
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("拖拽同名冲突与原子备份保护", "Drop Conflict Safety & Atomic JSON Backups")) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker(
                            L10n.tr("外部拖入遇到同名文件时：", "When Dropping Duplicate Filenames:"),
                            selection: Binding(
                                get: { coordinator.snapshot.conflictPolicy },
                                set: { policy in Task { await coordinator.setConflictResolutionPolicy(policy) } }
                            )
                        ) {
                            ForEach(ConflictResolutionPolicy.allCases, id: \.self) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }

                        Text(
                            L10n.tr(
                                "安全保证：任何替换或右键删除操作均统一调用系统废纸篓 (FileManager.trashItem)，严禁静默覆盖或永久 unlink。",
                                "Safety Guarantee: All replacements and deletions strictly use System Trash (FileManager.trashItem) — never silent overwrite or permanent unlink."
                            )
                        )
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Divider()

                        Text(
                            L10n.tr(
                                "最近原子 JSON 自动备份快照 (backups/ 保留最近 5 份)：",
                                "Recent Atomic JSON Automatic Backups (backups/ retains latest 5):"
                            )
                        )
                            .font(.system(size: 11.5, weight: .medium))

                        if coordinator.availableBackupURLs.isEmpty {
                            Text(L10n.tr("暂无历史备份快照", "No backup snapshots yet"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(coordinator.availableBackupURLs.prefix(5), id: \.path) { backupURL in
                                HStack {
                                    Text(backupURL.lastPathComponent)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button(L10n.tr("恢复此快照", "Restore Snapshot")) {
                                        Task { await coordinator.restoreFromBackupURL(backupURL) }
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                    .padding(8)
                }
            }
            .padding(6)
        }
    }

    // MARK: - Tab 4: TCC Permissions & Live Runtime Diagnostics

    private var permissionsAndDiagnosticsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                #if !MAS_SANDBOX
                GroupBox(L10n.tr("系统隐私权限 (TCC) 状态与降级保护", "macOS Privacy Permissions (TCC) & Graceful Degradation")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("输入监听 (Input Monitoring) — 边缘悬停 & DragToEdgeWake", "Input Monitoring — Screen Edge Hover & DragToEdgeWake"))
                                    .font(.system(size: 12, weight: .semibold))
                                Text(L10n.tr("仅使用 .listenOnly 只读监听鼠标移动与拖拽，零键盘监听。", "Uses .listenOnly pointer coordinates only; zero keyboard monitoring."))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            statusPill(
                                labelForPermission(coordinator.inputMonitoringStatus),
                                color: coordinator.inputMonitoringStatus == .granted ? .green : .orange
                            )
                            Button(L10n.tr("请求 / 打开设置", "Request / Open Settings")) {
                                Task { await coordinator.requestInputMonitoringAuthorization() }
                            }
                            .controlSize(.small)
                        }

                        if coordinator.triggerDiagnostics.requiresProcessRelaunchForEventTap {
                            HStack {
                                Text(
                                    L10n.tr(
                                        "检测到 macOS TCC 进程缓存尚未刷新，重启应用即可立即激活边缘唤醒。",
                                        "macOS TCC process cache requires a relaunch to activate edge wake."
                                    )
                                )
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button(L10n.tr("一键重启生效", "Relaunch Now")) {
                                    coordinator.relaunchApplication()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(
                                    L10n.tr(
                                        "辅助功能 (Accessibility) — 鼠标中键拦截 Quick Jump 可选权限",
                                        "Accessibility — Optional Middle-Click Quick Jump Interceptor"
                                    )
                                )
                                    .font(.system(size: 12, weight: .semibold))
                                Text(
                                    L10n.tr(
                                        "仅在开启鼠标中键拦截时按需申请；未授予时自动无感降级为 ⌃⌥Space 快捷键，边缘悬停完全不受影响。",
                                        "Requested on demand only for middle-click interception; falls back to ⌃⌥Space hotkey without affecting edge wake."
                                    )
                                )
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            statusPill(
                                labelForPermission(coordinator.accessibilityStatus),
                                color: coordinator.accessibilityStatus == .granted ? .green : .secondary
                            )
                            Button(L10n.tr("请求 / 打开设置", "Request / Open Settings")) {
                                Task { await coordinator.requestAccessibilityAuthorization() }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("版本与 Sparkle 2 自动更新 (Direct Distribution — Phase 2 F-14)", "Version & Sparkle 2 Auto-Update (Direct Distribution — Phase 2 F-14)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(
                                L10n.tr(
                                    "当前应用版本：\(coordinator.updateCoordinator.appVersionSummary)",
                                    "App Version: \(coordinator.updateCoordinator.appVersionSummary)"
                                ),
                                systemImage: "checkmark.seal.fill"
                            )
                                .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            statusPill(
                                coordinator.updateCoordinator.isUpdaterConfiguredAndReady
                                    ? L10n.tr("Sparkle 2 已就绪", "Sparkle 2 Ready")
                                    : L10n.tr("本地构建 / 待配置公钥", "Local Build / Public Key Pending"),
                                color: coordinator.updateCoordinator.isUpdaterConfiguredAndReady ? .green : .secondary
                            )
                            Button(L10n.tr("立即检查更新…", "Check for Updates…")) {
                                coordinator.updateCoordinator.checkForUpdates()
                            }
                            .controlSize(.small)
                            .disabled(!coordinator.updateCoordinator.canCheckForUpdates)
                        }

                        if let feedURL = coordinator.updateCoordinator.configuredFeedURLString {
                            Text(
                                L10n.tr(
                                    "Appcast 更新源 (HTTPS + EdDSA 验签)：\(feedURL)",
                                    "Appcast Feed (HTTPS + EdDSA Signature): \(feedURL)"
                                )
                            )
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                }
                #endif

                GroupBox(L10n.tr("分发轨道与 MAS Lite 沙盒受限分支评估 (Phase 3 F-23)", "Distribution Track & MAS Lite Sandbox Evaluation (Phase 3 F-23)")) {
                    let report = MASLiteSandboxEvaluator.generateEvaluationReport()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(
                                "\(L10n.tr("当前编译分发轨道", "Active Build Track")): \(report.compileTimeTrack.displayName)",
                                systemImage: "shippingbox.and.arrow.backward.fill"
                            )
                            .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            statusPill(
                                (report.compileTimeTrack == .masLiteSandbox || report.runtimeSandboxed) ? "MAS Sandbox" : "Direct Flagship",
                                color: (report.compileTimeTrack == .masLiteSandbox || report.runtimeSandboxed) ? .orange : .green
                            )
                        }
                        Text(
                            L10n.tr(
                                report.executiveSummary,
                                "Architectural & build evaluation: App Sandbox blocks windowless global CGEventTap edge hover and DragToEdgeWake (our core muscle-memory differentiators). Decision: retain Direct DMG + Notarization + Sparkle 2 as the flagship release, while maintaining `#if MAS_SANDBOX`, `FolderSlice-MASLite.entitlements`, and `Info-MASLite.plist` ready for zero-refactor MAS Lite builds."
                            )
                        )
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(8)
                }

                GroupBox(L10n.tr("运行期实时诊断计数器", "Live Runtime Diagnostics")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(
                            L10n.tr("在悬浮面板底部显示实时诊断探针栏", "Show Live Diagnostics Probe Footer in Floating Panel"),
                            isOn: Binding(
                                get: { coordinator.panelModel.showDiagnosticsDrawer },
                                set: { show in coordinator.setShowDiagnosticsDrawer(show) }
                            )
                        )
                        .font(.system(size: 12))

                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(coordinator.panelModel.diagnosticsMetrics, id: \.self) { metric in
                                Text(metric)
                                    .font(.system(size: 11, design: .monospaced))
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .padding(8)
                }
            }
            .padding(6)
        }
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func labelForPermission(_ status: PermissionAuthorizationStatus) -> String {
        switch status {
        case .granted: L10n.tr("已授权", "Granted")
        case .denied: L10n.tr("已拒绝", "Denied")
        case .notDetermined: L10n.tr("未决定", "Not Determined")
        case .revokedAtRuntime: L10n.tr("运行期已撤回", "Revoked")
        }
    }

    private func dockModeDisplayLabel(_ mode: PanelDockMode?) -> String {
        switch mode {
        case .edgeDrawer(let edge):
            "\(L10n.tr("抽屉", "Drawer")) · \(edge.displayName)"
        case .multiSlot(let edge):
            "\(L10n.tr("槽位", "Slot")) · \(edge.displayName)"
        case .freeFloating:
            L10n.tr("自由悬浮", "Free Floating")
        case .pinnedToDesktop:
            L10n.tr("桌面常驻", "Pinned")
        case nil:
            "\(L10n.tr("抽屉", "Drawer")) · \(ScreenEdge.right.displayName)"
        }
    }
}
