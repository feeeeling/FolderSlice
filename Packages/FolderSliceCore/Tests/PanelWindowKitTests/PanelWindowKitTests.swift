import AppKit
import FileIndexEngine
import Foundation
import PanelWindowKit
import StorageSettingsKit
import Testing

@Suite("PanelWindowKit Dual Focus Contract & Geometry Tests", .serialized)
struct PanelWindowKitTests {
    @Test("SlicePanel strictly enforces nonactivatingPanel, fullScreenAuxiliary, and allowKeyFocus lock")
    @MainActor
    func slicePanelDualFocusInvariants() {
        let controller = PanelWindowController()
        let panel = controller.underlyingPanelForTesting

        // 1. StyleMask & CollectionBehavior architectural invariants
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.becomesKeyOnlyIfNeeded == true)
        #expect(panel.isFloatingPanel == true)
        #expect(panel.hidesOnDeactivate == false)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))
        #expect(panel.canBecomeMain == false)

        // 2. Passive mode default lock
        #expect(panel.allowKeyFocus == false)
        #expect(panel.canBecomeKey == false)
        #expect(controller.focusMode == .passiveNonActivating)

        let event = TriggerEvent(
            source: .edgeHover,
            edge: .right,
            screenDisplayID: 1,
            appKitCursorPoint: CGPoint(x: 1439, y: 450)
        )
        controller.showPanel(near: event, mode: .edgeDrawer(.right))
        #expect(controller.isVisible == true)
        #expect(controller.focusMode == .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)
        #expect(panel.canBecomeKey == false)

        // 3. Explicit Keyboard Mode promotion & safe return to Passive VisibleFloating (with observer callbacks)
        var observedFocusModes: [PanelFocusMode] = []
        var observedVisibility: [Bool] = []
        controller.onFocusModeChanged = { observedFocusModes.append($0) }
        controller.onVisibilityChanged = { observedVisibility.append($0) }

        controller.transitionFocus(to: .explicitKeySearch)
        #expect(controller.focusMode == .explicitKeySearch)
        #expect(panel.allowKeyFocus == true)
        #expect(panel.canBecomeKey == true)

        controller.transitionFocus(to: .passiveNonActivating)
        #expect(controller.focusMode == .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)
        #expect(panel.canBecomeKey == false)
        #expect(controller.isVisible == true)
        #expect(observedFocusModes == [.explicitKeySearch, .passiveNonActivating])

        // 4. Real AppKit view hierarchy hit-testing pre-hook on live NSSearchField inside NSHostingView
        panel.contentView?.layoutSubtreeIfNeeded()
        func findSearchField(in view: NSView?) -> NSSearchField? {
            guard let view else { return nil }
            if let sf = view as? NSSearchField { return sf }
            for sub in view.subviews {
                if let found = findSearchField(in: sub) { return found }
            }
            return nil
        }
        if let liveSearchField = findSearchField(in: panel.contentView) {
            let centerInWindow = liveSearchField.convert(
                CGPoint(x: liveSearchField.bounds.midX, y: liveSearchField.bounds.midY),
                to: nil
            )
            #expect(panel.shouldPromoteToKeyFocus(forWindowPoint: centerInWindow) == true)
        }

        // 5. Custom interactive text rect hit-testing pre-hook verification
        let rectID = UUID()
        panel.interactiveTextRectsInWindow[rectID] = CGRect(x: 20, y: 480, width: 280, height: 28)
        #expect(panel.shouldPromoteToKeyFocus(forWindowPoint: CGPoint(x: 100, y: 492)) == true)
        #expect(panel.shouldPromoteToKeyFocus(forWindowPoint: CGPoint(x: 4, y: 4)) == false)
        panel.interactiveTextRectsInWindow.removeValue(forKey: rectID)

        controller.hidePanel(animated: false)
        #expect(controller.isVisible == false)
        #expect(observedVisibility == [false])
    }

    @Test("Panel frame calculation clamps within visibleFrame across all four edges")
    @MainActor
    func panelFrameClamping() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let panelSize = CGSize(width: 400, height: 560)

        for edge in ScreenEdge.allCases {
            let extremePoint = CGPoint(x: 0, y: 900)
            let event = TriggerEvent(
                source: .edgeHover,
                edge: edge,
                screenDisplayID: 1,
                appKitCursorPoint: extremePoint
            )
            let computed = PanelWindowController.computePanelFrame(
                in: visibleFrame,
                event: event,
                mode: .edgeDrawer(edge),
                currentSize: panelSize
            )
            #expect(visibleFrame.contains(computed))
        }
    }

    @Test("SlicePanel performKeyEquivalent handles Cmd+F search promotion and Cmd+W panel close without activating NSApp")
    @MainActor
    func slicePanelKeyEquivalentsAndInboundDropRouting() {
        let controller = PanelWindowController()
        let panel = controller.underlyingPanelForTesting

        let event = TriggerEvent(
            source: .globalHotKey,
            edge: nil,
            screenDisplayID: 1,
            appKitCursorPoint: CGPoint(x: 600, y: 500)
        )
        controller.showPanel(near: event, mode: .freeFloating)
        #expect(controller.isVisible == true)
        #expect(controller.focusMode == .passiveNonActivating)

        if let cmdF = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ) {
            #expect(panel.performKeyEquivalent(with: cmdF) == true)
            #expect(controller.focusMode == .explicitKeySearch)
            #expect(panel.allowKeyFocus == true)
        }

        if let cmdW = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ) {
            #expect(panel.performKeyEquivalent(with: cmdW) == true)
            #expect(controller.isVisible == false)
            #expect(controller.focusMode == .passiveNonActivating)
            #expect(panel.allowKeyFocus == false)
        }
    }

    @Test("Multi-selection (Cmd/Shift), batch drag list, breadcrumb path generation, arrow navigation, and inline rename Dual Focus guard")
    @MainActor
    func multiSelectionBreadcrumbsAndInlineRenameFocusGuard() {
        let controller = PanelWindowController()
        let model = controller.model
        let panel = controller.underlyingPanelForTesting

        let nodes = (1 ... 4).map { idx in
            FileNode(
                id: "/tmp/root/file_\(idx).png",
                url: URL(fileURLWithPath: "/tmp/root/file_\(idx).png"),
                name: "file_\(idx).png",
                isDirectory: false,
                isPackage: false,
                isSymlinkOrAlias: false,
                isBrokenLink: false,
                isICloudDataless: false,
                contentTypeIdentifier: "public.png",
                fileSize: 100,
                modifiedAt: Date(),
                createdAt: Date()
            )
        }
        model.displayedNodes = nodes

        // 1. Shift-range selection & Cmd-toggle selection
        model.handleRowClick(for: nodes[0].id, modifiers: [])
        #expect(model.selectedNodeIDs == [nodes[0].id])

        model.handleRowClick(for: nodes[2].id, modifiers: [.shift])
        #expect(model.selectedNodeIDs == [nodes[0].id, nodes[1].id, nodes[2].id])

        model.handleRowClick(for: nodes[1].id, modifiers: [.command])
        #expect(model.selectedNodeIDs == [nodes[0].id, nodes[2].id])

        // Dragging from one of the selected nodes drags the entire multi-selection in display order
        let dragBatch = model.nodesForDrag(startingFrom: nodes[2])
        #expect(dragBatch.map(\.name) == ["file_1.png", "file_3.png"])

        // 2. Arrow key stepping
        controller.stepSelection(by: .right)
        #expect(model.selectedNodeID == nodes[3].id)
        controller.stepSelection(by: .left)
        #expect(model.selectedNodeID == nodes[2].id)

        // 3. Breadcrumb segments from source root to nested subfolder
        let src = FolderSource(
            displayName: "Projects",
            bookmark: BookmarkRecord(bookmarkData: Data(), lastKnownPath: "/tmp/root")
        )
        let grp = FolderGroup(name: "Work", sources: [src])
        model.groups = [grp]
        model.activeGroupID = grp.id
        model.selectedSourceID = src.id
        model.resolvedSourceURLs[src.id] = URL(fileURLWithPath: "/tmp/root")
        model.currentSubfolderURL = URL(fileURLWithPath: "/tmp/root/Assets/Icons")

        let crumbs = model.breadcrumbSegments
        #expect(crumbs.map(\.title) == ["Projects", "Assets", "Icons"])
        #expect(crumbs[0].url == nil)
        #expect(crumbs[1].url?.path == "/tmp/root/Assets")
        #expect(crumbs[2].url?.path == "/tmp/root/Assets/Icons")

        // 4. Inline rename mode sets isInlineRenaming = true so Space key is NOT intercepted as QuickLook toggle
        controller.transitionFocus(to: .explicitKeyRename(itemID: UUID()))
        #expect(panel.allowKeyFocus == true)
        #expect(panel.isInlineRenaming == true)

        var spaceTriggeredDuringRename = false
        panel.onSpaceKeyPressed = { spaceTriggeredDuringRename = true }
        if let spaceEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ) {
            panel.sendEvent(spaceEvent)
        }
        #expect(spaceTriggeredDuringRename == false)

        controller.transitionFocus(to: .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)
        #expect(panel.isInlineRenaming == false)
    }

    @Test("Regression: UTF-16 Emoji & Package rename stem selection, Cmd+Down/Cmd+Up/Cmd+O/Cmd+Delete shortcuts, Space preview focus lifecycle, and persisted size/origin geometry")
    @MainActor
    func utf16StemSelectionFinderShortcutsPreviewFocusAndPersistedGeometry() {
        // 1. UTF-16 safe stem selection for astral emoji, ZWJ family emoji, Package bundles, dotfiles, and plain folders
        let rocketName = "🚀_宣传片.mp4"
        let rocketRange = PanelPresentationModel.initialRenameSelectionRange(for: rocketName, isPlainDirectory: false)
        #expect((rocketName as NSString).substring(with: rocketRange) == "🚀_宣传片")

        let familyName = "👨‍👩‍👧‍👦_家庭照.heic"
        let familyRange = PanelPresentationModel.initialRenameSelectionRange(for: familyName, isPlainDirectory: false)
        #expect((familyName as NSString).substring(with: familyRange) == "👨‍👩‍👧‍👦_家庭照")

        let pkgName = "Timeline.fcpbundle"
        let pkgRange = PanelPresentationModel.initialRenameSelectionRange(for: pkgName, isPlainDirectory: false)
        #expect((pkgName as NSString).substring(with: pkgRange) == "Timeline")

        let plainFolderName = "v1.2_素材目录"
        let folderRange = PanelPresentationModel.initialRenameSelectionRange(for: plainFolderName, isPlainDirectory: true)
        #expect((plainFolderName as NSString).substring(with: folderRange) == "v1.2_素材目录")

        let dotfileName = ".gitignore"
        let dotRange = PanelPresentationModel.initialRenameSelectionRange(for: dotfileName, isPlainDirectory: false)
        #expect((dotfileName as NSString).substring(with: dotRange) == ".gitignore")

        // 2. Persisted user resize (e.g. 300x430 & 620x800) and free-floating origin restoration
        let visible = CGRect(x: 0, y: 30, width: 1440, height: 870)
        let hotKeyEvent = TriggerEvent(
            source: .globalHotKey,
            edge: nil,
            screenDisplayID: 1,
            appKitCursorPoint: CGPoint(x: 500, y: 500)
        )
        let restoredFloating = PanelWindowController.computePanelFrame(
            in: visible,
            event: hotKeyEvent,
            mode: .freeFloating,
            currentSize: CGSize(width: 620, height: 800),
            preferredFreeFloatingOrigin: CGPoint(x: 180, y: 60)
        )
        #expect(restoredFloating.size == CGSize(width: 620, height: 800))
        #expect(restoredFloating.origin == CGPoint(x: 180, y: 60))

        // 3. Finder shortcuts (⌘↓ / ⌘O open node, NOT inline rename; ⌘↑ parent; ⌘⌫ trash) & Space preview focus lifecycle
        let controller = PanelWindowController()
        let model = controller.model
        let panel = controller.underlyingPanelForTesting

        let folderNode = FileNode(
            id: "/tmp/Sub",
            url: URL(fileURLWithPath: "/tmp/Sub"),
            name: "Sub",
            isDirectory: true,
            isPackage: false,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "public.folder",
            fileSize: 0,
            modifiedAt: Date(),
            createdAt: Date()
        )
        model.displayedNodes = [folderNode]
        model.selectSingle(folderNode.id)

        var openedNodeCount = 0
        var renameTriggeredCount = 0
        var parentNavCount = 0
        var trashBatchCount = 0
        model.onOpenNode = { _ in openedNodeCount += 1 }
        model.onBeginInlineRename = { _ in renameTriggeredCount += 1 }
        model.onNavigateUpParentFolder = { parentNavCount += 1 }
        model.onMoveNodesToTrash = { trashBatchCount += $0.count }

        controller.showPanel(near: hotKeyEvent, mode: .freeFloating)
        #expect(controller.focusMode == .passiveNonActivating)

        // Opening pinned Space preview promotes passive panel to .explicitKeyNavigation; Esc closes preview and restores .passiveNonActivating
        controller.toggleQuickLookPreview(for: folderNode)
        #expect(controller.previewHostController.isVisible == true)
        #expect(controller.focusMode == .explicitKeyNavigation)
        #expect(panel.allowKeyFocus == true)

        if let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            panel.sendEvent(escEvent)
        }
        #expect(controller.previewHostController.isVisible == false)
        #expect(controller.focusMode == .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)

        // Verify ⌘↓ (with .numericPad/.function flags attached by macOS hardware) opens folder rather than renaming
        if let cmdDown = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .numericPad, .function],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 125
        ) {
            #expect(panel.performKeyEquivalent(with: cmdDown) == true)
        }
        #expect(openedNodeCount == 1)
        #expect(renameTriggeredCount == 0)

        if let cmdUp = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .numericPad, .function],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 126
        ) {
            #expect(panel.performKeyEquivalent(with: cmdUp) == true)
        }
        #expect(parentNavCount == 1)

        if let cmdDelete = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\u{7f}",
            charactersIgnoringModifiers: "\u{7f}",
            isARepeat: false,
            keyCode: 51
        ) {
            #expect(panel.performKeyEquivalent(with: cmdDelete) == true)
        }
        #expect(trashBatchCount == 1)

        controller.hidePanel(animated: false)
    }

    @Test("Phase 2 F-13/F-15/F-17: Quick Jump radial sector geometry & >8-group pagination, Multi-slot 6pt non-overlapping handles, PinWindowLevelMode, and hot-unplug display migration")
    @MainActor
    func phase2QuickJumpMultiSlotPinLevelAndDisplayHotUnplug() {
        // 1. Quick Jump Radial Sector Geometry (12 o'clock = sector 0, clockwise) & dead zone
        let center = CGPoint(x: 134, y: 134)
        #expect(QuickJumpSectorGeometry.hitTestSectorIndex(pointInMenu: CGPoint(x: 134, y: 130), center: center, sectorCount: 4) == nil)
        #expect(QuickJumpSectorGeometry.hitTestSectorIndex(pointInMenu: CGPoint(x: 134, y: 40), center: center, sectorCount: 4) == 0)
        #expect(QuickJumpSectorGeometry.hitTestSectorIndex(pointInMenu: CGPoint(x: 220, y: 134), center: center, sectorCount: 4) == 1)
        #expect(QuickJumpSectorGeometry.hitTestSectorIndex(pointInMenu: CGPoint(x: 134, y: 220), center: center, sectorCount: 4) == 2)
        #expect(QuickJumpSectorGeometry.hitTestSectorIndex(pointInMenu: CGPoint(x: 45, y: 134), center: center, sectorCount: 4) == 3)

        // 10 groups -> 2 pages (8 + 2); shortcut 9 advances page 1 -> page 2, shortcut 1 picks group 9
        let tenGroups = (1 ... 10).map { idx in
            FolderGroup(name: "Group-\(idx)", sortOrder: idx)
        }
        let qjController = QuickJumpPanelController()
        var chosenFromQJ: FolderGroup?
        qjController.onSelectGroup = { grp, _ in chosenFromQJ = grp }
        let qjEvent = TriggerEvent(
            source: .quickJumpRadial,
            edge: nil,
            screenDisplayID: 1,
            appKitCursorPoint: CGPoint(x: 10, y: 10)
        )
        let primaryVisible = CGRect(x: 0, y: 30, width: 1440, height: 870)
        qjController.present(groups: tenGroups, activeGroupID: tenGroups[0].id, near: qjEvent, targetVisibleFrame: primaryVisible)
        #expect(qjController.isVisible == true)
        #expect(primaryVisible.contains(qjController.panelFrame!))
        // Press 9 to flip to page 2 (remains visible), then press 1 to select Group-9 and auto-dismiss
        #expect(qjController.selectByNumberShortcut(9) == nil)
        #expect(qjController.isVisible == true)
        let picked = qjController.selectByNumberShortcut(1)
        #expect(picked?.name == "Group-9")
        #expect(chosenFromQJ?.name == "Group-9")
        #expect(qjController.isVisible == false)

        // 2. Multi-slot 6pt collapsed edge handles across left & right edges without overlap
        let gLeft0 = FolderGroup(name: "Left0", sortOrder: 0, preferredDockMode: .multiSlot(.left), multiSlotIndex: 0)
        let gLeft1 = FolderGroup(name: "Left1", sortOrder: 1, preferredDockMode: .multiSlot(.left), multiSlotIndex: 1)
        let gTop0 = FolderGroup(name: "Top0", sortOrder: 2, preferredDockMode: .multiSlot(.top), multiSlotIndex: 0)
        let handleFrames = MultiSlotLayoutCalculator.computeCollapsedHandleFrames(
            groups: [gLeft0, gLeft1, gTop0],
            in: primaryVisible
        )
        #expect(handleFrames.count == 3)
        let r0 = handleFrames[gLeft0.id]!
        let r1 = handleFrames[gLeft1.id]!
        let rTop = handleFrames[gTop0.id]!
        #expect(r0.width == 6.0)
        #expect(r1.width == 6.0)
        #expect(rTop.height == 6.0)
        #expect(!r0.intersects(r1))

        let withExpandedHidden = MultiSlotLayoutCalculator.computeCollapsedHandleFrames(
            groups: [gLeft0, gLeft1, gTop0],
            in: primaryVisible,
            hiddenExpandedGroupID: gLeft0.id
        )
        #expect(withExpandedHidden[gLeft0.id] == nil)
        #expect(withExpandedHidden[gLeft1.id] != nil)

        // 3. Pin to Desktop dual window levels (.floating vs .desktopAttached) + preview panel level invariant
        let controller = PanelWindowController()
        let panel = controller.underlyingPanelForTesting
        controller.showPanel(near: qjEvent, mode: .freeFloating)
        controller.togglePinToDesktop()
        #expect(controller.model.isPinnedToDesktop == true)
        #expect(panel.level == .floating)

        controller.setPinWindowLevelMode(.desktopAttached)
        let expectedDesktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        #expect(panel.level == expectedDesktopLevel)

        // 4. External monitor hot-unplug migration (E-02): place panel on unplugged secondary screen (x: 2600), reconcile -> migrates onto primaryVisible!
        panel.setFrame(CGRect(x: 2600, y: 200, width: 420, height: 560), display: false)
        controller.reconcileFramesForDisplayChange(
            availableVisibleFrames: [primaryVisible],
            primaryVisibleFrame: primaryVisible
        )
        #expect(primaryVisible.intersects(panel.frame))
        #expect(panel.frame.maxX <= primaryVisible.maxX)

        // 5. Regression: Pinned panel preserves its pinned frame across non-edge Quick Jump / status-bar triggers
        let customPinnedFrame = CGRect(x: 44, y: 120, width: 400, height: 520)
        panel.setFrame(customPinnedFrame, display: false)
        controller.showPanel(near: qjEvent, mode: .edgeDrawer(.right))
        #expect(panel.frame == customPinnedFrame)

        // 6. Regression: Quick Jump radial wedge click outside tiny label pill selects sector, and click outside menu dismisses
        qjController.present(groups: Array(tenGroups.prefix(4)), activeGroupID: tenGroups[0].id, near: qjEvent, targetVisibleFrame: primaryVisible)
        #expect(qjController.isVisible == true)
        let wedgePicked = qjController.selectAtMenuPoint(CGPoint(x: 245, y: 134)) // Outer right wedge (sector 1 -> Group-2)
        #expect(wedgePicked?.name == "Group-2")
        #expect(qjController.isVisible == false)

        qjController.present(groups: Array(tenGroups.prefix(4)), activeGroupID: tenGroups[0].id, near: qjEvent, targetVisibleFrame: primaryVisible)
        #expect(qjController.isVisible == true)
        qjController.handleGlobalScreenMouseDown(at: CGPoint(x: 1300, y: 800))
        #expect(qjController.isVisible == false)

        // 7. Regression: 9 Multi-slot groups on the same edge dynamically fit without any handle overlap
        let nineLeftGroups = (0 ..< 9).map { idx in
            FolderGroup(name: "DenseSlot-\(idx)", sortOrder: idx, preferredDockMode: .multiSlot(.left), multiSlotIndex: idx)
        }
        let denseFrames = Array(MultiSlotLayoutCalculator.computeCollapsedHandleFrames(groups: nineLeftGroups, in: primaryVisible).values)
        #expect(denseFrames.count == 9)
        for i in 0 ..< denseFrames.count {
            for j in (i + 1) ..< denseFrames.count {
                #expect(!denseFrames[i].intersects(denseFrames[j]))
            }
        }

        // 8. Regression: Spring-loaded folder cancellation rolls back PanelWindowController via onNavigateToBreadcrumbURL, while committed drop preserves folder
        var rollbackTarget: URL? = URL(fileURLWithPath: "/sentinel")
        controller.model.onNavigateToBreadcrumbURL = { rollbackTarget = $0 }
        let originDir = URL(fileURLWithPath: "/tmp/OriginRoot")
        let subFolderNode = FileNode(
            id: "/tmp/OriginRoot/SubA",
            url: URL(fileURLWithPath: "/tmp/OriginRoot/SubA"),
            name: "SubA",
            isDirectory: true,
            isPackage: false,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "public.folder",
            fileSize: 0,
            modifiedAt: Date(),
            createdAt: Date()
        )
        #expect(controller.dragDropCoordinator.springLoadedController.armHover(
            targetNode: subFolderNode,
            draggedURLs: [URL(fileURLWithPath: "/tmp/incoming.png")],
            currentDirectoryURL: originDir
        ) == true)
        #expect(controller.dragDropCoordinator.springLoadedController.accelerateImmediately() == true)
        controller.handleInboundDragSessionConcluded(didCommitDrop: false)
        #expect(rollbackTarget == originDir.standardizedFileURL)

        controller.hidePanel(animated: false)
    }

    @Test("Phase 3 F-21 & F-22: VoiceOver full keyboard loop (Wake -> Search -> Space Preview -> Keyboard Context Menu -> Creator Tools submenu) & bilingual zh-Hans/en switching")
    @MainActor
    func phase3VoiceOverKeyboardLoopCreatorToolsMenuAndBilingualSwitching() throws {
        defer { L10n.preference = .system }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PanelVoiceOverTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imgURL = tempDir.appendingPathComponent("design_mock.png")
        let vidURL = tempDir.appendingPathComponent("promo_cut.mp4")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: vidURL)

        let imageNode = FileNode(
            id: imgURL.path,
            url: imgURL,
            name: "design_mock.png",
            isDirectory: false,
            isPackage: false,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "public.png",
            fileSize: 2048,
            modifiedAt: Date(),
            createdAt: Date()
        )
        let videoNode = FileNode(
            id: vidURL.path,
            url: vidURL,
            name: "promo_cut.mp4",
            isDirectory: false,
            isPackage: false,
            isSymlinkOrAlias: false,
            isBrokenLink: false,
            isICloudDataless: false,
            contentTypeIdentifier: "public.mpeg-4",
            fileSize: 8192,
            modifiedAt: Date(),
            createdAt: Date()
        )

        let controller = PanelWindowController()
        let model = controller.model
        let panel = controller.underlyingPanelForTesting

        let src1 = FolderSource(
            displayName: "Designs",
            bookmark: BookmarkRecord(bookmarkData: Data(), lastKnownPath: tempDir.path)
        )
        let g1 = FolderGroup(name: "设计组", sources: [src1])
        let g2 = FolderGroup(name: "视频组")
        model.groups = [g1, g2]
        model.activeGroupID = g1.id
        model.selectedSourceID = src1.id
        model.resolvedSourceURLs[src1.id] = tempDir
        model.displayedNodes = [imageNode, videoNode]

        var switchedGroupID: UUID?
        model.onSelectGroup = { switchedGroupID = $0 }

        var invokedAction: CreatorToolQuickAction?
        var invokedBatch: [FileNode] = []
        model.onInvokeCreatorToolAction = { act, batch in
            invokedAction = act
            invokedBatch = batch
        }

        // 1. Hotkey Wake (< 50ms budget) & Accessibility Window Label
        L10n.preference = .zhHans
        let wakeEvent = TriggerEvent(
            source: .globalHotKey,
            edge: nil,
            screenDisplayID: 1,
            appKitCursorPoint: CGPoint(x: 640, y: 480)
        )
        controller.showPanel(near: wakeEvent, mode: .freeFloating)
        #expect(controller.isVisible == true)
        #expect(controller.lastWakeLatencyMilliseconds < 50.0)
        #expect(panel.accessibilityLabel() == "文件夹夹悬浮工作台")

        // 2. Search promotion (⌘F) -> Search field accessibility identifier -> Move focus down to file list
        controller.transitionFocus(to: .explicitKeySearch)
        #expect(controller.focusMode == .explicitKeySearch)
        panel.contentView?.layoutSubtreeIfNeeded()
        model.onMoveFocusFromSearchToResultsList?()
        #expect(controller.focusMode == .explicitKeyNavigation)
        #expect(model.selectedNodeID == imageNode.id)

        // 3. Spacebar Preview -> opens independent non-activating preview child panel -> Esc closes it
        if let spaceKey = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ) {
            panel.sendEvent(spaceKey)
        }
        #expect(controller.previewHostController.isVisible == true)
        #expect(controller.previewHostController.activeNode?.id == imageNode.id)
        controller.previewHostController.closePreview()
        #expect(controller.previewHostController.isVisible == false)

        // 4. Keyboard Context Menu (zh-Hans) on selected image node -> verify Creator Tools submenu & action dispatch
        let zhImageMenu = try #require(controller.presentContextMenuForSelectedNode(actuallyPopUp: false))
        let zhCreatorItem = try #require(zhImageMenu.items.first(where: { $0.title == "创作者工具 (本地离线)" }))
        let zhCreatorSubmenu = try #require(zhCreatorItem.submenu)
        #expect(zhCreatorSubmenu.items.count == 7) // OCR + WebP + JPEG + HEIC + PNG + 1920px + Strip EXIF
        let webpMenuItem = try #require(zhCreatorSubmenu.items.first(where: { $0.title.contains("WebP") }))
        _ = webpMenuItem.target?.perform(webpMenuItem.action, with: webpMenuItem)
        #expect(invokedAction == .convertImageWebP80)
        #expect(invokedBatch.map(\.name) == ["design_mock.png"])

        // 5. Switch to English live (`L10n.preference = .en`) and verify video node context menu translates cleanly without truncation
        L10n.preference = .en
        model.selectSingle(videoNode.id)
        let enVideoMenu = try #require(controller.presentContextMenuForSelectedNode(actuallyPopUp: false))
        #expect(enVideoMenu.items.contains(where: { $0.title == "Quick Preview (Space)" }))
        let enCreatorItem = try #require(enVideoMenu.items.first(where: { $0.title == "Creator Tools (Local Offline)" }))
        let enCreatorSubmenu = try #require(enCreatorItem.submenu)
        #expect(enCreatorSubmenu.items.count == 5) // Metadata + Audio M4A + GIF + H.264 1080p + HEVC 720p
        #expect(enCreatorSubmenu.items.contains(where: { $0.title.contains("GIF") }))

        // 6. Keyboard Group Cycling (⌃Tab -> keyCode 48 with .control)
        if let ctrlTab = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        ) {
            #expect(panel.performKeyEquivalent(with: ctrlTab) == true)
        }
        #expect(switchedGroupID == g2.id)

        // 7. SystemFileIconCache O(1) hit verification
        let icon1 = SystemFileIconCache.shared.icon(for: imageNode)
        let icon2 = SystemFileIconCache.shared.icon(for: imageNode)
        #expect(icon1 === icon2)

        // 8. Regression: Zero-mouse VoiceOver accessibilityPerformPress promotes passive SlicePanel to explicitKeySearch / explicitKeyNavigation
        controller.transitionFocus(to: .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)
        panel.contentView?.layoutSubtreeIfNeeded()

        func findSubview(in root: NSView?, matching predicate: (NSView) -> Bool) -> NSView? {
            guard let root else { return nil }
            if predicate(root) { return root }
            for child in root.subviews {
                if let hit = findSubview(in: child, matching: predicate) {
                    return hit
                }
            }
            return nil
        }

        let liveSearchField = try #require(findSubview(in: panel.contentView, matching: { $0 is NSSearchField }))
        #expect(liveSearchField.accessibilityPerformPress() == true)
        #expect(controller.focusMode == .explicitKeySearch)
        #expect(panel.allowKeyFocus == true)

        controller.transitionFocus(to: .passiveNonActivating)
        #expect(panel.allowKeyFocus == false)
        panel.displayIfNeeded()
        panel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        let liveFileRow = try #require(
            findSubview(in: panel.contentView, matching: { $0.accessibilityIdentifier() == "panel.fileItem.design_mock.png" })
        )
        #expect(liveFileRow.accessibilityCustomActions()?.count == 3)
        #expect(liveFileRow.accessibilityPerformPress() == true)
        #expect(controller.focusMode == .explicitKeyNavigation)
        #expect(panel.allowKeyFocus == true)
        #expect(model.selectedNodeID == imageNode.id)

        // 9. Regression: MAS_SANDBOX suppresses Input Monitoring warning banner while Direct track shows it when denied
        model.inputMonitoringStatus = .denied
        model.isPermissionBannerDismissed = false
        #if MAS_SANDBOX
        #expect(model.shouldShowInputMonitoringBanner == false)
        #else
        #expect(model.shouldShowInputMonitoringBanner == true)
        #endif

        controller.hidePanel(animated: false)
    }
}
