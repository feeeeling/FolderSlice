import AppKit
import Foundation
import QuartzCore
import StorageSettingsKit

public enum PanelArrowDirection: Sendable, Equatable {
    case up
    case down
    case left
    case right
}

/// 主悬浮面板窗体（架构不变式 A：Dual Focus Contract）
/// - 默认 allowKeyFocus = false，通过 orderFrontRegardless() 呈现，绝不抢占前序应用焦点或菜单栏；
/// - 在 sendEvent(_:) 中拦截命中可编辑文本区的首次左键点击，先于 super.sendEvent 置 allowKeyFocus = true 并 makeKey()；
/// - 严禁调用 NSApp.activate(ignoringOtherApps:) 或直接调用 resignKey()。
@MainActor
public final class SlicePanel: NSPanel {
    public var allowKeyFocus: Bool = false
    public var isInlineRenaming: Bool = false

    /// 供 SwiftUI 自定义输入区域额外注册窗口坐标系（左下原点）交互矩形。
    public var interactiveTextRectsInWindow: [UUID: CGRect] = [:]

    public var onDidPromoteToExplicitKeyFocus: (() -> Void)?
    public var onEscapeKeyPressed: (() -> Void)?
    public var onSpaceKeyPressed: (() -> Void)?
    public var onArrowNavigationPressed: ((PanelArrowDirection) -> Void)?
    public var onReturnKeyPressed: (() -> Void)?
    public var onOpenSelectedNodePressed: (() -> Void)?
    public var onMoveSelectedToTrashPressed: (() -> Void)?
    public var onNavigateParentFolderPressed: (() -> Void)?
    public var onCreateNewFolderShortcutPressed: (() -> Void)?
    public var onCommandSearchRequested: (() -> Void)?
    public var onCloseWindowShortcutPressed: (() -> Void)?
    public var onShowContextMenuForSelectedNodePressed: (() -> Void)?
    public var onCycleGroupShortcutPressed: ((Bool) -> Void)?
    // Phase 4 F-26: File Clipboard (⌘C / ⌘V / ⌥⌘V), Select All (⌘A), Duplicate (⌘D) & Finder Color Tag Shortcuts (⌃0..⌃7)
    public var onSelectAllNodesPressed: (() -> Void)?
    public var onCopySelectedNodesPressed: (() -> Void)?
    public var onPasteFilesPressed: ((Bool) -> Void)?
    public var onDuplicateSelectedNodesPressed: (() -> Void)?
    public var onToggleFinderTagShortcutPressed: ((FinderTagColor?) -> Void)?
    public var onWillPresentContextMenu: (() -> Void)?

    public override var canBecomeKey: Bool {
        allowKeyFocus
    }

    public override var canBecomeMain: Bool {
        false
    }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = true
        self.hidesOnDeactivate = false
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.animationBehavior = .utilityWindow
        self.setAccessibilityLabel(L10n.tr("文件夹夹悬浮工作台", "Folder Slice Floating Workspace"))
        self.setAccessibilityIdentifier("panel.sliceWindow")
    }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            onWillPresentContextMenu?()
        }
        if event.type == .leftMouseDown, !allowKeyFocus {
            if shouldPromoteToKeyFocus(forWindowPoint: event.locationInWindow) {
                allowKeyFocus = true
                makeKey()
                onDidPromoteToExplicitKeyFocus?()
            }
        }

        if event.type == .keyDown {
            // Esc (keyCode 53): 若中文输入法正处于未上屏组合态 (hasMarkedText)，交由 NSTextView 消化候选框
            if event.keyCode == 53 {
                if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
                    super.sendEvent(event)
                    return
                }
                onEscapeKeyPressed?()
                return
            }

            // ⌃Tab / ⌃⇧Tab：键盘无障碍循环切换文件夹分组
            if event.keyCode == 48, event.modifierFlags.contains(.control), !isInlineRenaming {
                let forward = !event.modifierFlags.contains(.shift)
                onCycleGroupShortcutPressed?(forward)
                return
            }

            // 非文本编辑态下的面板快捷键导航（空格预览、方向键移动选区、回车重命名、⌃回车/⇧F10打开右键菜单、⌘↓打开、退格返回上层、/ 搜索）
            if !(firstResponder is NSTextView), !isInlineRenaming {
                let cmdHeld = event.modifierFlags.contains(.command)
                let ctrlHeld = event.modifierFlags.contains(.control)
                let shiftHeld = event.modifierFlags.contains(.shift)
                switch event.keyCode {
                case 49: // Space
                    onSpaceKeyPressed?()
                    return
                case 126: // Up
                    if cmdHeld {
                        onNavigateParentFolderPressed?()
                    } else {
                        onArrowNavigationPressed?(.up)
                    }
                    return
                case 125: // Down
                    if cmdHeld {
                        onOpenSelectedNodePressed?()
                    } else {
                        onArrowNavigationPressed?(.down)
                    }
                    return
                case 123: // Left
                    onArrowNavigationPressed?(.left)
                    return
                case 124: // Right
                    onArrowNavigationPressed?(.right)
                    return
                case 36, 76: // Return / Enter -> ⌃Return 弹出右键上下文菜单 (macOS 无障碍标准)，单按 Return 内联重命名
                    if ctrlHeld {
                        onShowContextMenuForSelectedNodePressed?()
                    } else {
                        onReturnKeyPressed?()
                    }
                    return
                case 109: // F10 -> ⇧F10 弹出右键菜单
                    if shiftHeld {
                        onShowContextMenuForSelectedNodePressed?()
                        return
                    }
                case 51: // Delete / Backspace -> ⌘⌫ 移入废纸篓，单按 ⌫ 返回上级子目录
                    if cmdHeld {
                        onMoveSelectedToTrashPressed?()
                    } else {
                        onNavigateParentFolderPressed?()
                    }
                    return
                default:
                    if !cmdHeld, event.charactersIgnoringModifiers == "/" {
                        onCommandSearchRequested?()
                        return
                    }
                }
            }
        }

        super.sendEvent(event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let normalizedFlags = flags.subtracting([.numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if normalizedFlags == .command {
            if !(firstResponder is NSTextView), !isInlineRenaming {
                switch event.keyCode {
                case 125: // ⌘↓ 打开文件夹或文件
                    onOpenSelectedNodePressed?()
                    return true
                case 126: // ⌘↑ 返回上级子目录
                    onNavigateParentFolderPressed?()
                    return true
                case 51: // ⌘⌫ 移到废纸篓
                    onMoveSelectedToTrashPressed?()
                    return true
                default:
                    break
                }
            }

            switch key {
            case "f":
                onCommandSearchRequested?()
                return true
            case "w":
                onCloseWindowShortcutPressed?()
                return true
            case "o":
                if !(firstResponder is NSTextView), !isInlineRenaming {
                    onOpenSelectedNodePressed?()
                    return true
                }
            case "[":
                if !(firstResponder is NSTextView), !isInlineRenaming {
                    onNavigateParentFolderPressed?()
                    return true
                }
            default:
                break
            }

            // LSUIElement + .nonactivatingPanel 模式下系统顶部菜单栏归属原前台应用，
            // 显式路由标准编辑快捷键至当前活跃 NSTextView Field Editor，确保 ⌘A/⌘C/⌘V/⌘X/⌘Z 100% 可用且零焦点抢占；
            // 当焦点处于文件列表导航态（非 NSTextView 编辑）时，路由为原生文件全选/拷贝文件/粘贴文件/创建副本。
            if let textView = firstResponder as? NSTextView {
                switch key {
                case "a":
                    textView.selectAll(nil)
                    return true
                case "c":
                    textView.copy(nil)
                    return true
                case "v" where textView.isEditable:
                    textView.paste(nil)
                    return true
                case "x" where textView.isEditable:
                    textView.cut(nil)
                    return true
                case "z" where textView.isEditable:
                    textView.undoManager?.undo()
                    return true
                default:
                    break
                }
            } else if !isInlineRenaming {
                switch key {
                case "a":
                    onSelectAllNodesPressed?()
                    return true
                case "c":
                    onCopySelectedNodesPressed?()
                    return true
                case "v":
                    onPasteFilesPressed?(false)
                    return true
                case "d":
                    onDuplicateSelectedNodesPressed?()
                    return true
                default:
                    break
                }
            }
        } else if normalizedFlags == [.command, .option] {
            if key == "v", !(firstResponder is NSTextView), !isInlineRenaming {
                onPasteFilesPressed?(true)
                return true
            }
        } else if normalizedFlags == [.command, .shift] {
            if key == "n", !isInlineRenaming {
                onCreateNewFolderShortcutPressed?()
                return true
            }
            if key == "m", !(firstResponder is NSTextView), !isInlineRenaming {
                onShowContextMenuForSelectedNodePressed?()
                return true
            }
            if key == "z",
               let textView = firstResponder as? NSTextView,
               textView.isEditable
            {
                textView.undoManager?.redo()
                return true
            }
        } else if normalizedFlags == [.control], !isInlineRenaming {
            if event.keyCode == 48 {
                onCycleGroupShortcutPressed?(true)
                return true
            }
            if !(firstResponder is NSTextView) {
                if key == "0" {
                    onToggleFinderTagShortcutPressed?(nil)
                    return true
                }
                if let digit = key.first?.wholeNumberValue, (1 ... 7).contains(digit) {
                    let ordered = FinderTagColor.displayOrdered
                    onToggleFinderTagShortcutPressed?(ordered[digit - 1])
                    return true
                }
            }
        } else if normalizedFlags == [.control, .shift], event.keyCode == 48, !isInlineRenaming {
            onCycleGroupShortcutPressed?(false)
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    /// 供单元测试与事件预钩子复用的文本输入区命中检测。
    public func shouldPromoteToKeyFocus(forWindowPoint windowPoint: CGPoint) -> Bool {
        if interactiveTextRectsInWindow.values.contains(where: { $0.contains(windowPoint) }) {
            return true
        }

        guard let rootView = contentView else { return false }
        // AppKit NSView.hitTest(_:) 接收的是 rootView.superview 坐标系中的点
        let pointInSuperview = rootView.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let hitView = rootView.hitTest(pointInSuperview) else { return false }

        var cursor: NSView? = hitView
        while let current = cursor {
            if let searchField = current as? NSSearchField, searchField.isEnabled {
                return true
            }
            if let textField = current as? NSTextField, textField.isEditable && textField.isEnabled {
                return true
            }
            if let textView = current as? NSTextView, textView.isEditable {
                return true
            }
            cursor = current.superview
        }
        return false
    }
}

/// 承载材质背景、全天候指针进出追踪 (.activeAlways) 与外部文件拖入接收 (NSDraggingDestination) 的宿主容器。
@MainActor
public final class PanelMaterialContainerView: NSVisualEffectView {
    public var onPointerHoverChanged: ((Bool) -> Void)?
    public var onAnyFileDragOverPanelChanged: ((Bool) -> Void)?
    public var onInboundDragHoverChanged: ((Bool) -> Void)?
    public var onInboundDragSessionConcluded: ((Bool) -> Void)?
    public var onEvaluateInboundDragOperation: (([URL], NSEvent.ModifierFlags, NSDragOperation) -> NSDragOperation)?
    public var onInboundFilesDropped: (([URL], NSEvent.ModifierFlags) -> Bool)?

    private var trackingAreaRef: NSTrackingArea?
    private var didCommitDropDuringCurrentSession: Bool = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureMaterial()
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureMaterial() {
        self.blendingMode = .behindWindow
        // 非激活面板必须显式锁定 .active，否则未激活态下毛玻璃会退化为灰底
        self.state = .active
        if #available(macOS 26.0, *) {
            self.material = .hudWindow
        } else {
            self.material = .sidebar
        }
        self.wantsLayer = true
        self.layer?.cornerRadius = 14
        self.layer?.cornerCurve = .continuous
        self.layer?.masksToBounds = true
        self.layer?.borderWidth = 0.8
        self.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerHoverChanged?(true)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerHoverChanged?(false)
    }

    // MARK: - NSDraggingDestination

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        didCommitDropDuringCurrentSession = false
        onPointerHoverChanged?(true)
        let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
        onAnyFileDragOverPanelChanged?(!urls.isEmpty)
        guard !urls.isEmpty else {
            onInboundDragHoverChanged?(false)
            return []
        }
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let operation = resolveInboundOperation(
            urls: urls,
            modifiers: modifiers,
            sourceMask: sender.draggingSourceOperationMask
        )
        onInboundDragHoverChanged?(operation != [])
        return operation
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onPointerHoverChanged?(true)
        let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
        onAnyFileDragOverPanelChanged?(!urls.isEmpty)
        guard !urls.isEmpty else {
            onInboundDragHoverChanged?(false)
            return []
        }
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let operation = resolveInboundOperation(
            urls: urls,
            modifiers: modifiers,
            sourceMask: sender.draggingSourceOperationMask
        )
        onInboundDragHoverChanged?(operation != [])
        return operation
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        let mouseLoc = NSEvent.mouseLocation
        let stillInsideWindow = window.map { $0.frame.insetBy(dx: 1, dy: 1).contains(mouseLoc) } ?? false
        let isMouseStillDragging = (NSEvent.pressedMouseButtons & 1) != 0
        onPointerHoverChanged?(stillInsideWindow)

        // 若指针仍位于 SlicePanel 窗口内部且左键仍在拖拽（例如移入子文件夹卡片或顶部分组 Tab 的子级 NSDraggingDestination），
        // 绝不能误终止弹簧加载会话（保留 sessionOriginDirectoryURL 供取消时回退）！
        if !stillInsideWindow || !isMouseStillDragging {
            onAnyFileDragOverPanelChanged?(false)
            onInboundDragHoverChanged?(false)
            onInboundDragSessionConcluded?(false)
        }
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onAnyFileDragOverPanelChanged?(false)
        onInboundDragHoverChanged?(false)
        let stillInside = window.map { $0.frame.contains(NSEvent.mouseLocation) } ?? false
        onPointerHoverChanged?(stillInside)
        let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else {
            onInboundDragSessionConcluded?(false)
            return false
        }
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let accepted = onInboundFilesDropped?(urls, modifiers) ?? false
        didCommitDropDuringCurrentSession = accepted
        onInboundDragSessionConcluded?(accepted)
        return accepted
    }

    public override func draggingEnded(_: any NSDraggingInfo) {
        let stillInside = window.map { $0.frame.contains(NSEvent.mouseLocation) } ?? false
        onPointerHoverChanged?(stillInside)
        onAnyFileDragOverPanelChanged?(false)
        onInboundDragHoverChanged?(false)
        if !didCommitDropDuringCurrentSession {
            onInboundDragSessionConcluded?(false)
        }
        didCommitDropDuringCurrentSession = false
    }

    private func resolveInboundOperation(
        urls: [URL],
        modifiers: NSEvent.ModifierFlags,
        sourceMask: NSDragOperation
    ) -> NSDragOperation {
        if let onEvaluateInboundDragOperation {
            return onEvaluateInboundDragOperation(urls, modifiers, sourceMask)
        }
        if modifiers.contains(.option) {
            return sourceMask.contains(.copy) ? .copy : []
        }
        if modifiers.contains(.command) {
            return sourceMask.contains(.move) ? .move : []
        }
        return sourceMask.intersection([.move, .copy, .generic])
    }

    private static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let classes: [AnyClass] = [NSURL.self]
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        return (pasteboard.readObjects(forClasses: classes, options: options) as? [URL]) ?? []
    }
}
