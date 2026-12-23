import AppKit
import Foundation
import QuartzCore
import StorageSettingsKit
import SwiftUI

// MARK: - 1. Quick Jump Radial / Sector Group Switcher (Phase 2 F-17)

public struct QuickJumpSectorGeometry: Sendable, Equatable {
    public static let maxSectorsPerPage = 8

    /// 根据光标相对于径向中心点的偏移量计算命中的扇区下标 (0 ..< sectorCount)；
    /// 若距离小于内圈死区 (deadZoneRadiusPt)，返回 nil 表示停留在中心区。
    public static func hitTestSectorIndex(
        pointInMenu: CGPoint,
        center: CGPoint,
        sectorCount: Int,
        deadZoneRadiusPt: CGFloat = 28.0,
        outerRadiusPt: CGFloat = 128.0
    ) -> Int? {
        guard sectorCount > 0 else { return nil }
        let dx = pointInMenu.x - center.x
        let dy = pointInMenu.y - center.y
        let distance = hypot(dx, dy)
        guard distance >= deadZoneRadiusPt && distance <= outerRadiusPt else {
            return nil
        }

        // 以正上方 (12 点钟方向) 为 0 度，顺时针递增 [0, 2π)
        // SwiftUI 坐标系 (+X 向右, +Y 向下): 正上方为 (0, -1) -> atan2(dx, -dy)
        var angle = atan2(dx, -dy)
        if angle < 0 {
            angle += 2.0 * .pi
        }
        let step = (2.0 * .pi) / CGFloat(sectorCount)
        // 使第 0 个扇区的中心对准 12 点钟方向
        let shifted = (angle + step / 2.0).truncatingRemainder(dividingBy: 2.0 * .pi)
        let idx = Int(floor(shifted / step)) % sectorCount
        return max(0, min(sectorCount - 1, idx))
    }

    public static func computeClampedMenuFrame(
        aroundCursor appKitCursor: CGPoint,
        in visibleFrame: CGRect,
        menuSize: CGSize = CGSize(width: 268, height: 268)
    ) -> CGRect {
        let margin: CGFloat = 8
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - menuSize.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - menuSize.height - margin)

        let rawX = appKitCursor.x - menuSize.width / 2.0
        let rawY = appKitCursor.y - menuSize.height / 2.0
        return CGRect(
            x: round(min(max(minX, rawX), maxX)),
            y: round(min(max(minY, rawY), maxY)),
            width: menuSize.width,
            height: menuSize.height
        )
    }
}

@MainActor
public final class QuickJumpPanelController {
    private final class QuickJumpHostPanel: NSPanel {
        var allowKeyFocus: Bool = false
        var onNumberKeySelected: ((Int) -> Void)?
        var onEscapePressed: (() -> Void)?

        override var canBecomeKey: Bool { allowKeyFocus }
        override var canBecomeMain: Bool { false }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown {
                if event.keyCode == 53 { // Esc
                    onEscapePressed?()
                    return
                }
                if let chars = event.charactersIgnoringModifiers,
                   let digit = chars.first?.wholeNumberValue,
                   (1 ... 9).contains(digit)
                {
                    onNumberKeySelected?(digit)
                    return
                }
            }
            super.sendEvent(event)
        }
    }

    @Observable
    final class RadialMenuState {
        var groups: [FolderGroup] = []
        var activeGroupID: UUID?
        var pageIndex: Int = 0
        var hoveredSectorOffset: Int?

        var totalPages: Int {
            max(1, Int(ceil(Double(max(1, groups.count)) / Double(QuickJumpSectorGeometry.maxSectorsPerPage))))
        }

        var currentPageGroups: [FolderGroup] {
            guard !groups.isEmpty else { return [] }
            let clampedPage = max(0, min(totalPages - 1, pageIndex))
            let start = clampedPage * QuickJumpSectorGeometry.maxSectorsPerPage
            let end = min(groups.count, start + QuickJumpSectorGeometry.maxSectorsPerPage)
            guard start < end else { return [] }
            return Array(groups[start ..< end])
        }
    }

    private let menuSize = CGSize(width: 268, height: 268)
    private var panel: QuickJumpHostPanel?
    private let state = RadialMenuState()
    nonisolated(unsafe) private var globalOutsideClickMonitor: Any?
    nonisolated(unsafe) private var localOutsideClickMonitor: Any?

    public var onSelectGroup: ((FolderGroup, TriggerEvent) -> Void)?
    public var onDismissed: (() -> Void)?

    private var anchorTriggerEvent: TriggerEvent?

    public var isVisible: Bool {
        panel?.isVisible ?? false
    }

    public var panelFrame: CGRect? {
        guard let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    public init() {}

    deinit {
        if let globalOutsideClickMonitor {
            NSEvent.removeMonitor(globalOutsideClickMonitor)
        }
        if let localOutsideClickMonitor {
            NSEvent.removeMonitor(localOutsideClickMonitor)
        }
    }

    public func present(
        groups: [FolderGroup],
        activeGroupID: UUID?,
        near event: TriggerEvent,
        targetVisibleFrame: CGRect? = nil
    ) {
        guard !groups.isEmpty else { return }
        self.anchorTriggerEvent = event
        state.groups = groups
        state.activeGroupID = activeGroupID
        state.pageIndex = 0
        state.hoveredSectorOffset = nil

        let hostPanel = ensurePanelCreated()
        let visible = targetVisibleFrame
            ?? resolveVisibleFrame(for: event)
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = QuickJumpSectorGeometry.computeClampedMenuFrame(
            aroundCursor: event.appKitCursorPoint,
            in: visible,
            menuSize: menuSize
        )
        hostPanel.setFrame(frame, display: true)

        // 允许接收数字键 1-9 与 Esc 瞬切，但不调用 NSApp.activate（保留原前台应用顶部菜单栏），关闭时执行零动画焦点归还
        hostPanel.setAccessibilityLabel(L10n.tr("Quick Jump 径向分组菜单", "Quick Jump Radial Group Switcher"))
        hostPanel.allowKeyFocus = true
        hostPanel.orderFrontRegardless()
        hostPanel.makeKey()
        NSAccessibility.post(element: hostPanel, notification: .windowCreated)
        installOutsideClickDismissMonitors()
    }

    public func refreshLocalizedAccessibility() {
        panel?.setAccessibilityLabel(L10n.tr("Quick Jump 径向分组菜单", "Quick Jump Radial Group Switcher"))
    }

    public func dismiss() {
        removeOutsideClickDismissMonitors()
        guard let panel else { return }
        let wasVisible = panel.isVisible
        panel.makeFirstResponder(nil)
        panel.allowKeyFocus = false
        panel.orderOut(nil)
        state.hoveredSectorOffset = nil
        if wasVisible {
            onDismissed?()
        }
    }

    /// 命中扇区任意点（内圈死区外至外环）单击或轻扫时直接选定对应分组。
    @discardableResult
    public func selectAtMenuPoint(_ pointInMenu: CGPoint) -> FolderGroup? {
        let pageItems = state.currentPageGroups
        guard !pageItems.isEmpty else { return nil }
        let center = CGPoint(x: menuSize.width / 2, y: menuSize.height / 2)
        guard let sectorIdx = QuickJumpSectorGeometry.hitTestSectorIndex(
            pointInMenu: pointInMenu,
            center: center,
            sectorCount: pageItems.count,
            deadZoneRadiusPt: 26,
            outerRadiusPt: menuSize.width / 2
        ) else {
            return nil
        }
        let chosen = pageItems[sectorIdx]
        commitGroupSelection(chosen)
        return chosen
    }

    /// 当外部应用点击或径向菜单外点击发生时自动收起，防止浮窗悬挂滞留。
    public func handleGlobalScreenMouseDown(at appKitScreenPoint: CGPoint) {
        guard let frame = panelFrame else { return }
        if !frame.contains(appKitScreenPoint) {
            dismiss()
        }
    }

    private func installOutsideClickDismissMonitors() {
        removeOutsideClickDismissMonitors()
        globalOutsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            let mousePt = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleGlobalScreenMouseDown(at: mousePt)
            }
        }
        localOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if event.window !== panel {
                self.dismiss()
            }
            return event
        }
    }

    private func removeOutsideClickDismissMonitors() {
        if let globalOutsideClickMonitor {
            NSEvent.removeMonitor(globalOutsideClickMonitor)
            self.globalOutsideClickMonitor = nil
        }
        if let localOutsideClickMonitor {
            NSEvent.removeMonitor(localOutsideClickMonitor)
            self.localOutsideClickMonitor = nil
        }
    }

    /// 供键盘数字键 `1...9` 或单元测试确定性按序号瞬切分组。
    @discardableResult
    public func selectByNumberShortcut(_ number1To9: Int) -> FolderGroup? {
        let pageItems = state.currentPageGroups
        if number1To9 == 9 && state.totalPages > 1 {
            state.pageIndex = (state.pageIndex + 1) % state.totalPages
            return nil
        }
        let idx = number1To9 - 1
        guard idx >= 0 && idx < pageItems.count else { return nil }
        let chosen = pageItems[idx]
        commitGroupSelection(chosen)
        return chosen
    }

    public func reconcileForScreenChange(primaryVisibleFrame: CGRect, allVisibleFrames: [CGRect]) {
        guard let panel, panel.isVisible else { return }
        let stillOnScreen = allVisibleFrames.contains { $0.intersects(panel.frame) }
        if !stillOnScreen {
            let clamped = QuickJumpSectorGeometry.computeClampedMenuFrame(
                aroundCursor: CGPoint(x: primaryVisibleFrame.midX, y: primaryVisibleFrame.midY),
                in: primaryVisibleFrame,
                menuSize: menuSize
            )
            panel.setFrame(clamped, display: true)
        }
    }

    private func commitGroupSelection(_ group: FolderGroup) {
        let trigger = anchorTriggerEvent ?? TriggerEvent(
            source: .quickJumpRadial,
            edge: nil,
            screenDisplayID: CGMainDisplayID(),
            appKitCursorPoint: NSEvent.mouseLocation
        )
        dismiss()
        onSelectGroup?(group, trigger)
    }

    private func ensurePanelCreated() -> QuickJumpHostPanel {
        if let panel {
            return panel
        }

        let host = QuickJumpHostPanel(
            contentRect: CGRect(origin: .zero, size: menuSize),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        host.isFloatingPanel = true
        host.becomesKeyOnlyIfNeeded = true
        host.hidesOnDeactivate = false
        host.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        host.isOpaque = false
        host.backgroundColor = .clear
        host.hasShadow = true

        host.onNumberKeySelected = { [weak self] digit in
            _ = self?.selectByNumberShortcut(digit)
        }
        host.onEscapePressed = { [weak self] in
            self?.dismiss()
        }

        let rootView = QuickJumpRadialMenuView(
            state: state,
            menuSize: menuSize,
            onSelectGroup: { [weak self] grp in
                self?.commitGroupSelection(grp)
            },
            onNextPage: { [weak self] in
                guard let self, self.state.totalPages > 1 else { return }
                self.state.pageIndex = (self.state.pageIndex + 1) % self.state.totalPages
            },
            onCancel: { [weak self] in
                self?.dismiss()
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = CGRect(origin: .zero, size: menuSize)
        hosting.autoresizingMask = [.width, .height]
        host.contentView = hosting

        self.panel = host
        return host
    }

    private func resolveVisibleFrame(for event: TriggerEvent) -> CGRect? {
        if let byID = NSScreen.screens.first(where: { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            return id == event.screenDisplayID
        }) {
            return byID.visibleFrame
        }
        if let byPt = NSScreen.screens.first(where: { $0.frame.contains(event.appKitCursorPoint) }) {
            return byPt.visibleFrame
        }
        return NSScreen.screens.first?.visibleFrame
    }
}

private struct QuickJumpRadialMenuView: View {
    @Bindable var state: QuickJumpPanelController.RadialMenuState
    let menuSize: CGSize
    let onSelectGroup: (FolderGroup) -> Void
    let onNextPage: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let items = state.currentPageGroups
        let count = max(1, items.count)
        let radius: CGFloat = 86
        let center = CGPoint(x: menuSize.width / 2, y: menuSize.height / 2)

        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(
                    Circle()
                        .strokeBorder(Color.secondary.opacity(0.32), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
                .contentShape(Circle())
                .onTapGesture { location in
                    if let hitIdx = QuickJumpSectorGeometry.hitTestSectorIndex(
                        pointInMenu: location,
                        center: center,
                        sectorCount: items.count,
                        deadZoneRadiusPt: 26,
                        outerRadiusPt: menuSize.width / 2
                    ), hitIdx < items.count {
                        onSelectGroup(items[hitIdx])
                    }
                }

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, group in
                let angle = (2.0 * .pi / Double(count)) * Double(idx) - (.pi / 2.0)
                let itemX = center.x + CGFloat(cos(angle)) * radius
                let itemY = center.y + CGFloat(sin(angle)) * radius
                let isHovered = (state.hoveredSectorOffset == idx)
                let isCurrent = (state.activeGroupID == group.id)

                Button {
                    onSelectGroup(group)
                } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 2) {
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(isHovered ? .white : Color.accentColor)
                            Image(systemName: group.symbolName)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(group.name)
                            .font(.system(size: 10, weight: isCurrent ? .bold : .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 68)
                    }
                    .foregroundStyle(isHovered ? Color.white : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                isHovered
                                    ? Color.accentColor
                                    : (isCurrent ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                            )
                    )
                }
                .buttonStyle(.plain)
                .position(x: itemX, y: itemY)
                .accessibilityLabel("\(idx + 1). \(group.name)")
                .accessibilityHint(
                    L10n.tr(
                        "按数字键 \(idx + 1) 或点击立即切换至该文件夹分组",
                        "Press number \(idx + 1) or click to switch to this folder group"
                    )
                )
                .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
            }

            // Center Hub (pagination or close)
            Button {
                if state.totalPages > 1 {
                    onNextPage()
                } else {
                    onCancel()
                }
            } label: {
                VStack(spacing: 1) {
                    Image(systemName: state.totalPages > 1 ? "arrow.triangle.2.circlepath" : "xmark")
                        .font(.system(size: 11, weight: .semibold))
                    Text(state.totalPages > 1 ? "\(state.pageIndex + 1)/\(state.totalPages)" : "Quick")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.secondary.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .position(center)
            .accessibilityLabel(
                state.totalPages > 1
                    ? L10n.tr("切换分组分页（第 \(state.pageIndex + 1) / \(state.totalPages) 页）", "Next Group Page (\(state.pageIndex + 1)/\(state.totalPages))")
                    : L10n.tr("关闭 Quick Jump 菜单", "Close Quick Jump Menu")
            )
        }
        .frame(width: menuSize.width, height: menuSize.height)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                state.hoveredSectorOffset = QuickJumpSectorGeometry.hitTestSectorIndex(
                    pointInMenu: location,
                    center: center,
                    sectorCount: items.count,
                    deadZoneRadiusPt: 26,
                    outerRadiusPt: menuSize.width / 2
                )
            case .ended:
                state.hoveredSectorOffset = nil
            }
        }
    }
}

// MARK: - 2. Four-Edge Multi-Slot Dock Handles & Slot Layout (Phase 2 F-15)

public enum MultiSlotLayoutCalculator {
    public static let handleThicknessPt: CGFloat = 6.0
    public static let handleLengthPt: CGFloat = 68.0
    public static let handleSpacingPt: CGFloat = 14.0

    /// 为所有配置为 `.multiSlot(edge)` 的分组计算非重叠的 6pt 屏幕边缘停靠指示条矩形。
    public static func computeCollapsedHandleFrames(
        groups: [FolderGroup],
        in visibleFrame: CGRect,
        hiddenExpandedGroupID: UUID? = nil,
        cornerInsetPt: CGFloat = 24.0
    ) -> [UUID: CGRect] {
        var groupsByEdge: [ScreenEdge: [FolderGroup]] = [:]
        for group in groups {
            guard case .multiSlot(let edge) = group.preferredDockMode else { continue }
            groupsByEdge[edge, default: []].append(group)
        }

        var result: [UUID: CGRect] = [:]
        for (edge, edgeGroups) in groupsByEdge {
            let ordered = edgeGroups.sorted { lhs, rhs in
                if lhs.multiSlotIndex != rhs.multiSlotIndex {
                    return lhs.multiSlotIndex < rhs.multiSlotIndex
                }
                return lhs.sortOrder < rhs.sortOrder
            }
            let count = ordered.count
            guard count > 0 else { continue }

            let trackSpan: CGFloat = switch edge {
            case .left, .right: visibleFrame.height
            case .top, .bottom: visibleFrame.width
            }
            let usableTrack = max(24.0, trackSpan - cornerInsetPt * 2.0)
            let effectiveSpacing = min(handleSpacingPt, max(4.0, usableTrack / CGFloat(max(2, count * 4))))
            let maxPerHandle = (usableTrack - effectiveSpacing * CGFloat(max(0, count - 1))) / CGFloat(count)
            let effectiveLength = max(16.0, min(handleLengthPt, floor(maxPerHandle)))

            for (offset, group) in ordered.enumerated() {
                if group.id == hiddenExpandedGroupID {
                    continue
                }
                let centerRatio = slotCenterRatio(
                    slotOffset: offset,
                    totalSlots: count,
                    trackSpan: trackSpan,
                    cornerInsetPt: cornerInsetPt,
                    handleLength: effectiveLength,
                    spacing: effectiveSpacing
                )
                result[group.id] = handleFrame(
                    for: edge,
                    centerRatio: centerRatio,
                    handleLength: effectiveLength,
                    in: visibleFrame,
                    cornerInsetPt: cornerInsetPt
                )
            }
        }
        return result
    }

    /// 计算某个 `.multiSlot(edge)` 分组展开主面板时的对齐锚点（AppKit 屏幕坐标）。
    public static func computeSlotAnchorPoint(
        for groupID: UUID,
        edge: ScreenEdge,
        allGroups: [FolderGroup],
        in visibleFrame: CGRect
    ) -> CGPoint {
        let siblings = allGroups
            .filter {
                if case .multiSlot(let e) = $0.preferredDockMode, e == edge { return true }
                return false
            }
            .sorted { lhs, rhs in
                if lhs.multiSlotIndex != rhs.multiSlotIndex {
                    return lhs.multiSlotIndex < rhs.multiSlotIndex
                }
                return lhs.sortOrder < rhs.sortOrder
            }

        let index = siblings.firstIndex(where: { $0.id == groupID }) ?? 0
        let total = max(1, siblings.count)
        let trackSpan: CGFloat = switch edge {
        case .left, .right: visibleFrame.height
        case .top, .bottom: visibleFrame.width
        }
        let usableTrack = max(24.0, trackSpan - 48.0)
        let effectiveSpacing = min(handleSpacingPt, max(4.0, usableTrack / CGFloat(max(2, total * 4))))
        let maxPerHandle = (usableTrack - effectiveSpacing * CGFloat(max(0, total - 1))) / CGFloat(total)
        let effectiveLength = max(16.0, min(handleLengthPt, floor(maxPerHandle)))
        let ratio = slotCenterRatio(
            slotOffset: index,
            totalSlots: total,
            trackSpan: trackSpan,
            cornerInsetPt: 24.0,
            handleLength: effectiveLength,
            spacing: effectiveSpacing
        )

        switch edge {
        case .left:
            // AppKit Y 轴向上：0 号槽位靠上方 (1 - ratio)
            return CGPoint(
                x: visibleFrame.minX + 2,
                y: visibleFrame.minY + visibleFrame.height * (1.0 - ratio)
            )
        case .right:
            return CGPoint(
                x: visibleFrame.maxX - 2,
                y: visibleFrame.minY + visibleFrame.height * (1.0 - ratio)
            )
        case .top:
            return CGPoint(
                x: visibleFrame.minX + visibleFrame.width * ratio,
                y: visibleFrame.maxY - 2
            )
        case .bottom:
            return CGPoint(
                x: visibleFrame.minX + visibleFrame.width * ratio,
                y: visibleFrame.minY + 2
            )
        }
    }

    private static func slotCenterRatio(
        slotOffset: Int,
        totalSlots: Int,
        trackSpan: CGFloat,
        cornerInsetPt: CGFloat,
        handleLength: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        guard totalSlots > 1, trackSpan > 1 else { return 0.5 }
        let minCenterRatio = min(0.45, (cornerInsetPt + handleLength / 2.0) / trackSpan)
        let maxCenterRatio = max(0.55, 1.0 - minCenterRatio)
        let preferredStart = max(minCenterRatio, 0.22)
        let preferredEnd = min(maxCenterRatio, 0.78)
        let neededCenterSpanPt = CGFloat(totalSlots - 1) * (handleLength + spacing)
        let preferredSpanPt = max(0, (preferredEnd - preferredStart) * trackSpan)

        let bandStart: CGFloat
        let bandEnd: CGFloat
        if neededCenterSpanPt <= preferredSpanPt {
            bandStart = preferredStart
            bandEnd = preferredEnd
        } else {
            let expandedHalfRatio = min((maxCenterRatio - minCenterRatio) / 2.0, (neededCenterSpanPt / trackSpan) / 2.0)
            bandStart = max(minCenterRatio, 0.5 - expandedHalfRatio)
            bandEnd = min(maxCenterRatio, 0.5 + expandedHalfRatio)
        }
        let step = (bandEnd - bandStart) / CGFloat(totalSlots - 1)
        return bandStart + step * CGFloat(slotOffset)
    }

    private static func handleFrame(
        for edge: ScreenEdge,
        centerRatio: CGFloat,
        handleLength: CGFloat,
        in visibleFrame: CGRect,
        cornerInsetPt: CGFloat
    ) -> CGRect {
        let t = handleThicknessPt
        let len = handleLength
        switch edge {
        case .left:
            let centerY = visibleFrame.minY + visibleFrame.height * (1.0 - centerRatio)
            let clampedY = min(
                max(visibleFrame.minY + cornerInsetPt, centerY - len / 2),
                max(visibleFrame.minY + cornerInsetPt, visibleFrame.maxY - cornerInsetPt - len)
            )
            return CGRect(x: visibleFrame.minX, y: round(clampedY), width: t, height: len)

        case .right:
            let centerY = visibleFrame.minY + visibleFrame.height * (1.0 - centerRatio)
            let clampedY = min(
                max(visibleFrame.minY + cornerInsetPt, centerY - len / 2),
                max(visibleFrame.minY + cornerInsetPt, visibleFrame.maxY - cornerInsetPt - len)
            )
            return CGRect(x: visibleFrame.maxX - t, y: round(clampedY), width: t, height: len)

        case .top:
            let centerX = visibleFrame.minX + visibleFrame.width * centerRatio
            let clampedX = min(
                max(visibleFrame.minX + cornerInsetPt, centerX - len / 2),
                max(visibleFrame.minX + cornerInsetPt, visibleFrame.maxX - cornerInsetPt - len)
            )
            return CGRect(x: round(clampedX), y: visibleFrame.maxY - t, width: len, height: t)

        case .bottom:
            let centerX = visibleFrame.minX + visibleFrame.width * centerRatio
            let clampedX = min(
                max(visibleFrame.minX + cornerInsetPt, centerX - len / 2),
                max(visibleFrame.minX + cornerInsetPt, visibleFrame.maxX - cornerInsetPt - len)
            )
            return CGRect(x: round(clampedX), y: visibleFrame.minY, width: len, height: t)
        }
    }
}

@MainActor
public final class MultiSlotDockHandleController {
    private final class HandlePanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class HandlePillView: NSView {
        var groupID: UUID
        var edge: ScreenEdge
        var tooltipTitle: String
        var onActivateSlot: ((UUID, ScreenEdge, CGPoint, CGDirectDisplayID) -> Void)?

        private var trackingRef: NSTrackingArea?
        private var hoverTask: Task<Void, Never>?
        private var isHovered: Bool = false {
            didSet { needsDisplay = true }
        }

        init(frame: NSRect, groupID: UUID, edge: ScreenEdge, tooltipTitle: String) {
            self.groupID = groupID
            self.edge = edge
            self.tooltipTitle = tooltipTitle
            super.init(frame: frame)
            self.wantsLayer = true
            self.toolTip = tooltipTitle
            registerForDraggedTypes([.fileURL])
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

        override func isAccessibilityElement() -> Bool { true }

        override func accessibilityRole() -> NSAccessibility.Role? { .button }

        override func accessibilityLabel() -> String? { tooltipTitle }

        override func accessibilityHelp() -> String? {
            L10n.tr("点击、悬停或拖入文件以展开此分组悬浮面板", "Click, hover, or drag files to expand this folder group panel")
        }

        override func accessibilityPerformPress() -> Bool {
            hoverTask?.cancel()
            hoverTask = nil
            fireActivation()
            return true
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingRef {
                removeTrackingArea(trackingRef)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingRef = area
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            let radius = min(bounds.width, bounds.height) / 2.0
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            let fill = isHovered
                ? NSColor.controlAccentColor.withAlphaComponent(0.88)
                : NSColor.labelColor.withAlphaComponent(0.28)
            fill.setFill()
            path.fill()
        }

        override func mouseEntered(with _: NSEvent) {
            isHovered = true
            hoverTask?.cancel()
            hoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                self.fireActivation()
            }
        }

        override func mouseExited(with _: NSEvent) {
            isHovered = false
            hoverTask?.cancel()
            hoverTask = nil
        }

        override func mouseDown(with _: NSEvent) {
            hoverTask?.cancel()
            hoverTask = nil
            fireActivation()
        }

        override func draggingEntered(_: any NSDraggingInfo) -> NSDragOperation {
            isHovered = true
            hoverTask?.cancel()
            hoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.fireActivation()
            }
            return .generic
        }

        override func draggingExited(_: (any NSDraggingInfo)?) {
            isHovered = false
            hoverTask?.cancel()
            hoverTask = nil
        }

        private func fireActivation() {
            let anchor = window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? NSEvent.mouseLocation
            let screen = window?.screen ?? NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.screens.first
            let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? CGMainDisplayID()
            onActivateSlot?(groupID, edge, anchor, displayID)
        }
    }

    private var handlePanels: [UUID: HandlePanel] = [:]
    public var onSlotActivated: ((UUID, ScreenEdge, CGPoint) -> Void)?
    public var onSlotActivatedOnDisplay: ((UUID, ScreenEdge, CGPoint, CGDirectDisplayID) -> Void)?

    public var activeHandleGroupIDs: Set<UUID> {
        Set(handlePanels.filter { $0.value.isVisible }.map(\.key))
    }

    public var activeHandleTooltipsForTesting: [UUID: String] {
        var result: [UUID: String] = [:]
        for (id, panel) in handlePanels where panel.isVisible {
            if let pill = panel.contentView as? HandlePillView {
                result[id] = pill.toolTip
            }
        }
        return result
    }

    public init() {}

    public func syncHandles(
        groups: [FolderGroup],
        activeExpandedGroupID: UUID?,
        isMainPanelVisible: Bool,
        targetVisibleFrame: CGRect? = nil
    ) {
        let visibleFrame = targetVisibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hiddenID = isMainPanelVisible ? activeExpandedGroupID : nil
        let desiredFrames = MultiSlotLayoutCalculator.computeCollapsedHandleFrames(
            groups: groups,
            in: visibleFrame,
            hiddenExpandedGroupID: hiddenID
        )

        // 移除不再需要显示的槽位指示条
        for existingID in Array(handlePanels.keys) where desiredFrames[existingID] == nil {
            if let oldPanel = handlePanels.removeValue(forKey: existingID) {
                oldPanel.orderOut(nil)
            }
        }

        // 创建或更新需要展示的 6pt 半透明槽位指示条
        for group in groups {
            guard case .multiSlot(let edge) = group.preferredDockMode,
                  let targetRect = desiredFrames[group.id]
            else {
                continue
            }

            let panel: HandlePanel
            if let existing = handlePanels[group.id] {
                panel = existing
                panel.setFrame(targetRect, display: true)
                if let pill = panel.contentView as? HandlePillView {
                    pill.edge = edge
                    pill.tooltipTitle = "\(L10n.tr("边匣", "Folder Slice")) · \(group.name)"
                    pill.toolTip = pill.tooltipTitle
                }
            } else {
                let created = HandlePanel(
                    contentRect: targetRect,
                    styleMask: [.nonactivatingPanel, .borderless],
                    backing: .buffered,
                    defer: false
                )
                created.isFloatingPanel = true
                created.becomesKeyOnlyIfNeeded = true
                created.hidesOnDeactivate = false
                created.level = .floating
                created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                created.isOpaque = false
                created.backgroundColor = .clear
                created.hasShadow = false

                let pill = HandlePillView(
                    frame: CGRect(origin: .zero, size: targetRect.size),
                    groupID: group.id,
                    edge: edge,
                    tooltipTitle: "\(L10n.tr("边匣", "Folder Slice")) · \(group.name)"
                )
                pill.autoresizingMask = [.width, .height]
                pill.onActivateSlot = { [weak self] gID, slotEdge, pt, dispID in
                    self?.onSlotActivated?(gID, slotEdge, pt)
                    self?.onSlotActivatedOnDisplay?(gID, slotEdge, pt, dispID)
                }
                created.contentView = pill
                handlePanels[group.id] = created
                panel = created
            }

            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }
    }

    public func hideAllHandles() {
        for (_, panel) in handlePanels {
            panel.orderOut(nil)
        }
        handlePanels.removeAll()
    }
}
