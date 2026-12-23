import CoreGraphics
import Foundation
import os
import StorageSettingsKit
import SystemPermissionsKit
import Testing
import TriggerEngine

private final class StubPermissionManager: SystemPermissionsManaging, @unchecked Sendable {
    let statusLock = OSAllocatedUnfairLock(initialState: PermissionAuthorizationStatus.granted)
    let perKindLock = OSAllocatedUnfairLock<[TCCPermissionKind: PermissionAuthorizationStatus]>(initialState: [:])

    func setStatus(_ status: PermissionAuthorizationStatus, for kind: TCCPermissionKind) {
        perKindLock.withLock { $0[kind] = status }
    }

    var permissionChanges: AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)> {
        AsyncStream { $0.finish() }
    }

    func status(for kind: TCCPermissionKind) async -> PermissionAuthorizationStatus {
        if let override = perKindLock.withLock({ $0[kind] }) {
            return override
        }
        return statusLock.withLock { $0 }
    }

    func requestPermission(_ kind: TCCPermissionKind) async -> PermissionAuthorizationStatus {
        await status(for: kind)
    }

    func createBookmark(for _: URL) throws -> Data { Data() }
    func resolveBookmark(_: Data) throws -> (url: URL, isStale: Bool) { (URL(fileURLWithPath: "/"), false) }
    func openSystemSettingsPane(for _: TCCPermissionKind) async {}
}

@MainActor
private final class MockDragInspector: DragPasteboardInspecting {
    var changeCount: Int = 1
    var hasFiles: Bool = false

    nonisolated init() {}

    func currentDragChangeCount() -> Int { changeCount }
    func dragPasteboardContainsFilePayload() -> Bool { hasFiles }
}

@Suite("TriggerEngine Topology, Coordinates & Hysteresis Tests", .serialized)
struct TriggerEngineTests {
    @Test("Listen-only CGEventMask never subscribes to keyDown or keyUp")
    @MainActor
    func eventMaskExcludesKeyboardEvents() {
        let mask = TriggerEngine.listenOnlyEventMask
        let keyDownBit = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        let keyUpBit = CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue)
        let flagsChangedBit = CGEventMask(1) << CGEventMask(CGEventType.flagsChanged.rawValue)

        #expect((mask & keyDownBit) == 0)
        #expect((mask & keyUpBit) == 0)
        #expect((mask & flagsChangedBit) == 0)
    }

    @Test("Quartz <-> AppKit coordinate round-trip, y_q=0 top closed interval, corner blind zones & Notch cutout")
    func coordinateConversionAndSingleScreenZones() {
        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            appKitFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1512, height: 944),
            backingScaleFactor: 2.0,
            isPrimary: true,
            hasNotch: true,
            auxiliaryTopLeftQuartzXRange: 0 ... 620,
            auxiliaryTopRightQuartzXRange: 892 ... 1512
        )
        let topology = DisplayTopology(displays: [primary])
        let config = TriggerConfig(
            enabledEdges: [.left, .right, .top, .bottom],
            cornerBlindZonePt: 16.0,
            onlyOuterDisplayEdges: true
        )

        // 1. Top physical edge y_q = 0.0 in auxiliary safe zone MUST hit .top (closed interval check)
        let topSafeHit = topology.hitTestEdge(quartzPoint: CGPoint(x: 300, y: 0.0), config: config)
        #expect(topSafeHit?.edge == .top)
        #expect(topSafeHit?.appKitPoint == CGPoint(x: 300, y: 982))

        // 2. Top physical edge inside hardware Notch center [621...891] MUST be suppressed
        let notchDeadZone = topology.hitTestEdge(quartzPoint: CGPoint(x: 756, y: 0.0), config: config)
        #expect(notchDeadZone == nil)

        // 3. All four 16pt x 16pt corners MUST be suppressed for macOS Hot Corners
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 2, y: 2), config: config) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1510, y: 4), config: config) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1, y: 980), config: config) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1511, y: 975), config: config) == nil)

        // 4. Right outer edge outside blind zone hits .right
        let rightHit = topology.hitTestEdge(quartzPoint: CGPoint(x: 1511.5, y: 400), config: config)
        #expect(rightHit?.edge == .right)
        #expect(rightHit?.appKitPoint == CGPoint(x: 1511.5, y: 582))
    }

    @Test("Multi-display inner shared seam is suppressed while asymmetric negative-coordinate outer edges trigger")
    func multiDisplayOuterEdgeFiltering() {
        // Primary: (0, 0, 1920, 1080)
        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1055),
            backingScaleFactor: 2.0,
            isPrimary: true
        )
        // Secondary placed to the LEFT of primary (negative X: -1440..0)
        let leftSecondary = DisplayDescriptor(
            displayID: 2,
            quartzFrame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: -1440, y: 180, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: -1440, y: 180, width: 1440, height: 875),
            backingScaleFactor: 1.0,
            isPrimary: false
        )

        let topology = DisplayTopology(displays: [primary, leftSecondary])
        let config = TriggerConfig(
            enabledEdges: [.left, .right, .top, .bottom],
            cornerBlindZonePt: 16.0,
            onlyOuterDisplayEdges: true
        )

        // Shared inner seam around x = 0 (y = 400 overlaps both displays): MUST NOT trigger!
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 0.5, y: 400), config: config) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: -0.5, y: 400), config: config) == nil)

        // Exposed lower-left segment of primary below secondary (y = 980 > 900): IS an outer physical edge!
        let exposedLowerLeft = topology.hitTestEdge(quartzPoint: CGPoint(x: 0.5, y: 980), config: config)
        #expect(exposedLowerLeft?.edge == .left)
        #expect(exposedLowerLeft?.displayID == 1)

        // Far-left outer physical edge of secondary (x = -1440): MUST trigger!
        let farLeftOuter = topology.hitTestEdge(quartzPoint: CGPoint(x: -1439.5, y: 450), config: config)
        #expect(farLeftOuter?.edge == .left)
        #expect(farLeftOuter?.displayID == 2)
    }

    @Test("Hysteresis cancels quick pass-through, fires 200 edge hovers & 50 file DragToEdgeWake, ignores window-tiling drags")
    @MainActor
    func dwellStressAndDragToEdgeWakeVerification() async {
        let perms = StubPermissionManager()
        let dragInspector = MockDragInspector()
        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragInspector,
            initialTopology: DisplayTopology(displays: [primary])
        )

        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right, .left],
                hoverDwellMilliseconds: 300,
                cornerBlindZonePt: 16.0,
                enableDragToEdgeWake: true,
                hotKeyCode: nil,
                hotKeyModifiers: nil
            )
        )

        // 1. Real wall-clock hysteresis: sub-threshold quick swipe (< 300ms) then move away -> 0 triggers even after full window elapses.
        // Yield on @MainActor (without vacating to the global timer queue) so dwellTask enters Task.sleep(300ms) deterministically
        // without allowing a concurrent suite's cold AppKit initialization to stall @MainActor past the 300ms deadline.
        var realIterator = engine.events.makeAsyncIterator()
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        await Task.yield()
        await Task.yield()
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 800, y: 400)))
        try? await Task.sleep(for: .milliseconds(340))
        #expect(engine.diagnostics.edgeHoverTriggerCount == 0)

        // 1b. Positive real wall-clock dwell verification: staying at edge beyond 60ms fires .edgeHover via default Task.sleep sleeper
        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right, .left],
                hoverDwellMilliseconds: 60,
                cornerBlindZonePt: 16.0,
                enableDragToEdgeWake: true,
                hotKeyCode: nil,
                hotKeyModifiers: nil
            )
        )
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        let realWallClockWake = await realIterator.next()
        #expect(realWallClockWake?.source == .edgeHover)
        #expect(realWallClockWake?.edge == .right)
        #expect(engine.diagnostics.edgeHoverTriggerCount == 1)
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 800, y: 400)))

        // 2. macOS 15 Window Tiling simulation: leftMouseDown + leftMouseDragged to edge WITHOUT file drag pasteboard change -> 0 triggers
        let fastEngine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragInspector,
            initialTopology: DisplayTopology(displays: [primary]),
            dwellSleeper: { _ in await Task.yield() }
        )
        await fastEngine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right, .left],
                hoverDwellMilliseconds: 150,
                cornerBlindZonePt: 16.0,
                enableDragToEdgeWake: true,
                hotKeyCode: nil,
                hotKeyModifiers: nil
            )
        )

        var iterator = fastEngine.events.makeAsyncIterator()

        dragInspector.changeCount = 10
        dragInspector.hasFiles = false
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 500, y: 400)))
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        await Task.yield()
        await Task.yield()
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        #expect(fastEngine.diagnostics.dragToEdgeTriggerCount == 0)

        // 2b. Regression: macOS 15 Window Tiling drag AFTER a prior file drag left stale .fileURL types on NSDragPboard
        // (changeCount stays 10, hasFiles remains true from previous session) -> MUST NOT false-trigger!
        dragInspector.changeCount = 10
        dragInspector.hasFiles = true
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 500, y: 400)))
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        await Task.yield()
        await Task.yield()
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        #expect(fastEngine.diagnostics.dragToEdgeTriggerCount == 0)

        // 2c. Regression: Non-file plain-text drag increments changeCount (10 -> 11) but hasFiles == false -> MUST NOT trigger!
        dragInspector.changeCount = 10
        dragInspector.hasFiles = false
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 500, y: 400)))
        dragInspector.changeCount = 11
        dragInspector.hasFiles = false
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        await Task.yield()
        await Task.yield()
        await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 1439.5, y: 400)))
        #expect(fastEngine.diagnostics.dragToEdgeTriggerCount == 0)

        // 3. Phase 0 Exit Criterion 3: 200 consecutive Edge Hover triggers verified via AsyncStream<TriggerEvent>
        for _ in 0 ..< 200 {
            await fastEngine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450)))
            let emitted = await iterator.next()
            #expect(emitted?.source == .edgeHover)
            #expect(emitted?.edge == .right)
            await fastEngine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 700, y: 450)))
        }
        #expect(fastEngine.diagnostics.edgeHoverTriggerCount == 200)

        // 4. Phase 0 Exit Criterion 3: 50 consecutive DragToEdgeWake triggers with file drag payload verified via AsyncStream<TriggerEvent>
        for idx in 0 ..< 50 {
            dragInspector.changeCount = 100 + idx
            dragInspector.hasFiles = false
            await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 600, y: 450)))
            // Simulate Finder writing dragged file URLs to NSPasteboard(name: .drag)
            dragInspector.changeCount = 101 + idx
            dragInspector.hasFiles = true
            await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 0.5, y: 450)))
            let emitted = await iterator.next()
            #expect(emitted?.source == .dragToEdgeWake)
            #expect(emitted?.edge == .left)
            await fastEngine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 0.5, y: 450)))
            await fastEngine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 600, y: 450)))
        }
        #expect(fastEngine.diagnostics.dragToEdgeTriggerCount == 50)
    }

    @Test("Phase 1 Edge Flick acceleration, CGWarp cursor-jump immunity, segmented span, and full-screen suppression")
    @MainActor
    func edgeFlickSegmentedSpanAndFullScreenSuppression() async {
        let perms = StubPermissionManager()
        let dragInspector = MockDragInspector()
        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let topology = DisplayTopology(displays: [primary])

        // 1. Segmented edge hot zone [0.25 ... 0.75] filters out upper/lower 25% of right edge
        let spanConfig = TriggerConfig(
            enabledEdges: [.right],
            hoverDwellMilliseconds: 150,
            enableEdgeFlick: true,
            suppressInFullScreen: true,
            edgeActiveSpanStartRatio: 0.25,
            edgeActiveSpanEndRatio: 0.75,
            hotKeyCode: nil,
            hotKeyModifiers: nil
        )
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1439.5, y: 100), config: spanConfig) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1439.5, y: 800), config: spanConfig) == nil)
        #expect(topology.hitTestEdge(quartzPoint: CGPoint(x: 1439.5, y: 450), config: spanConfig)?.edge == .right)

        var recordedSleepMs: [Int] = []
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragInspector,
            initialTopology: topology,
            dwellSleeper: { ms in
                await MainActor.run { recordedSleepMs.append(ms) }
                await Task.yield()
            }
        )
        await engine.applyConfig(spanConfig)
        var iterator = engine.events.makeAsyncIterator()

        // 2. Realistic fast physical flick (48pt in 12ms = 4,000 pt/s) -> emits .edgeFlick with 60ms dwell
        let t0 = ContinuousClock.now
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1391.5, y: 450), timestamp: t0)
        )
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450), timestamp: t0 + .milliseconds(12))
        )
        let flickEvent = await iterator.next()
        #expect(flickEvent?.source == .edgeFlick)
        #expect(flickEvent?.edge == .right)
        #expect(recordedSleepMs.last == 60)
        #expect(engine.diagnostics.edgeFlickTriggerCount == 1)

        // Move away from edge
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 600, y: 450), timestamp: t0 + .milliseconds(40))
        )

        // 3. Cursor warp (> 300pt instantaneous jump in 10ms) must NOT be misclassified as .edgeFlick
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450), timestamp: t0 + .milliseconds(50))
        )
        let hoverEvent = await iterator.next()
        #expect(hoverEvent?.source == .edgeHover)
        #expect(recordedSleepMs.last == 150)

        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 600, y: 450), timestamp: t0 + .milliseconds(80))
        )

        // 4. Full-screen suppression blocks edge wake when frontmost app is full-screen and suppressInFullScreen == true
        let beforeHoverCount = engine.diagnostics.edgeHoverTriggerCount
        engine.updateSuppressionContext(frontmostBundleID: "com.apple.QuickTimePlayerX", isFullScreenActive: true)
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450), timestamp: t0 + .milliseconds(100))
        )
        await Task.yield()
        await Task.yield()
        #expect(engine.diagnostics.edgeHoverTriggerCount == beforeHoverCount)
    }

    @Test("Regression: DragToEdgeWake survives async race when source app writes file drag pasteboard on mouseDown before async sample consumer runs")
    @MainActor
    func dragToEdgeWakeSurvivesSynchronousMouseDownPasteboardRace() async {
        let perms = StubPermissionManager()
        let dragInspector = MockDragInspector()
        dragInspector.changeCount = 40
        dragInspector.hasFiles = false

        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragInspector,
            initialTopology: DisplayTopology(displays: [primary]),
            dwellSleeper: { _ in await Task.yield() }
        )
        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right],
                hoverDwellMilliseconds: 150,
                enableDragToEdgeWake: true,
                hotKeyCode: nil,
                hotKeyModifiers: nil
            )
        )
        var iterator = engine.events.makeAsyncIterator()

        // Finder / quick-drag source increments NSDragPboard changeCount (40 -> 41) & writes file URLs BEFORE .leftMouseDown is consumed
        dragInspector.changeCount = 41
        dragInspector.hasFiles = true
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 700, y: 450)))
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 1439.5, y: 450)))

        let wakeEvent = await iterator.next()
        #expect(wakeEvent?.source == .dragToEdgeWake)
        #expect(wakeEvent?.edge == .right)
        #expect(engine.diagnostics.dragToEdgeTriggerCount == 1)

        await engine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 1439.5, y: 450)))

        // Subsequent macOS 15 Window Tiling drag (changeCount remains 41, stale hasFiles remains true) must NOT false-trigger
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 700, y: 20)))
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 1439.5, y: 450)))
        await Task.yield()
        await Task.yield()
        #expect(engine.diagnostics.dragToEdgeTriggerCount == 1)
    }

    @Test("Phase 2 F-13 & Carryover 2: Exposed outer edge segments, per-display full-screen suppression, and macOS 15 post-tiling release cooldown")
    @MainActor
    func phase2ExposedOuterSegmentsPerDisplayFullScreenAndTilingCooldown() async {
        // Primary 2560x1440 with hardware Notch [1080...1480], Secondary 1920x1080 to the right (x: 2560..4480, y: 0..1080)
        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            appKitFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 2560, height: 1402),
            backingScaleFactor: 2.0,
            isPrimary: true,
            hasNotch: true,
            auxiliaryTopLeftQuartzXRange: 0 ... 1080,
            auxiliaryTopRightQuartzXRange: 1480 ... 2560
        )
        let secondary = DisplayDescriptor(
            displayID: 2,
            quartzFrame: CGRect(x: 2560, y: 0, width: 1920, height: 1080),
            appKitFrame: CGRect(x: 2560, y: 360, width: 1920, height: 1080),
            visibleAppKitFrame: CGRect(x: 2560, y: 360, width: 1920, height: 1055),
            backingScaleFactor: 1.0,
            isPrimary: false
        )
        let topology = DisplayTopology(displays: [primary, secondary])

        // 1. Exposed outer edge segments:
        // Primary's right edge shares [0...1080] with Secondary, leaving only [1080...1440] exposed!
        let primaryRightSegments = topology.exposedOuterEdgeSegments(for: 1, edge: .right)
        #expect(primaryRightSegments == [1080.0 ... 1440.0])

        // Primary's top edge subtracts the hardware Notch [1080...1480], leaving left & right auxiliary ranges!
        let primaryTopSegments = topology.exposedOuterEdgeSegments(for: 1, edge: .top)
        #expect(primaryTopSegments == [0.0 ... 1080.0, 1480.0 ... 2560.0])

        // Secondary's left edge is completely shared with Primary -> 0 exposed outer segments!
        #expect(topology.exposedOuterEdgeSegments(for: 2, edge: .left).isEmpty)

        // 2. Carryover 2: Per-display full-screen window detection from CGWindowList dictionary info
        let ownerPID: pid_t = 8842
        let windowInfoList: [[String: Any]] = [
            // Primary display has only a normal non-fullscreen editor window (1400x900)
            [
                kCGWindowOwnerPID as String: ownerPID,
                kCGWindowLayer as String: 0,
                kCGWindowBounds as String: ["X": 200.0, "Y": 120.0, "Width": 1400.0, "Height": 900.0],
            ],
            // Secondary display has a full-screen presentation window covering (2560, 0, 1920, 1080)
            [
                kCGWindowOwnerPID as String: ownerPID,
                kCGWindowLayer as String: 0,
                kCGWindowBounds as String: ["X": 2560.0, "Y": 0.0, "Width": 1920.0, "Height": 1080.0],
            ],
        ]
        let detectedFS = DisplayTopology.detectFullScreenDisplayIDs(
            windowInfoList: windowInfoList,
            ownerPID: ownerPID,
            displays: [primary, secondary]
        )
        #expect(detectedFS == [2])

        let perms = StubPermissionManager()
        let dragInspector = MockDragInspector()
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragInspector,
            initialTopology: topology,
            dwellSleeper: { _ in await Task.yield() }
        )
        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.left, .right],
                hoverDwellMilliseconds: 150,
                suppressInFullScreen: true,
                avoidMacOS15WindowTilingConflict: true,
                hotKeyCode: nil,
                hotKeyModifiers: nil
            )
        )
        var iterator = engine.events.makeAsyncIterator()

        // Suppress ONLY Display 2 (full-screen), while Display 1 remains active!
        engine.updateSuppressionContext(frontmostBundleID: "com.apple.Keynote", fullScreenDisplayIDs: detectedFS)
        #expect(engine.diagnostics.suppressedFullScreenDisplayIDs == [2])

        // Hover on Display 2's outer right edge (x = 4479.5, y = 500) -> MUST be suppressed!
        let t0 = ContinuousClock.now
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 4479.5, y: 500), timestamp: t0))
        await Task.yield()
        await Task.yield()
        #expect(engine.diagnostics.edgeHoverTriggerCount == 0)

        // Hover on Display 1's outer left edge (x = 0.5, y = 700) -> MUST wake normally!
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 0.5, y: 700), timestamp: t0 + .milliseconds(30)))
        let primaryWake = await iterator.next()
        #expect(primaryWake?.source == .edgeHover)
        #expect(primaryWake?.screenDisplayID == 1)
        #expect(engine.diagnostics.edgeHoverTriggerCount == 1)

        // Move away to center
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 900, y: 700), timestamp: t0 + .milliseconds(60)))

        // 3. macOS 15 Sequoia Window Tiling post-release micro-jitter suppression:
        // Drag a non-file window titlebar to Display 1's exposed lower-right edge (x = 2559.5, y = 1250) and release
        dragInspector.changeCount = 50
        dragInspector.hasFiles = false
        let tRelease = t0 + .milliseconds(100)
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDown, quartzLocation: CGPoint(x: 1200, y: 500), timestamp: t0 + .milliseconds(80)))
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseDragged, quartzLocation: CGPoint(x: 2559.5, y: 1250), timestamp: t0 + .milliseconds(90)))
        await engine.processPointerSample(RawPointerSample(kind: .leftMouseUp, quartzLocation: CGPoint(x: 2559.5, y: 1250), timestamp: tRelease))

        // Post-release trackpad jitter 8pt away within 120ms (< 24pt, <= 450ms) -> suppressed!
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 2559.5, y: 1258), timestamp: tRelease + .milliseconds(120))
        )
        await Task.yield()
        await Task.yield()
        #expect(engine.diagnostics.edgeHoverTriggerCount == 1)

        // After 500ms (> 450ms cooldown), hovering at the same outer edge wakes normally!
        await engine.processPointerSample(
            RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 2559.5, y: 1260), timestamp: tRelease + .milliseconds(500))
        )
        let postCooldownWake = await iterator.next()
        #expect(postCooldownWake?.source == .edgeHover)
        #expect(postCooldownWake?.edge == .right)
        #expect(engine.diagnostics.edgeHoverTriggerCount == 2)
    }

    @Test("Phase 2 F-17 & TC-PERM-04: Middle-click interceptor zero-keyboard mask, Accessibility denial degradation, runtime revocation, and Quick Jump hot corner")
    @MainActor
    func quickJumpMiddleClickPermissionDegradationAndHotCorner() async {
        // 1. Security invariant: .defaultTap middle-click mask MUST NOT subscribe to any keyboard events
        let midMask = TriggerEngine.middleClickInterceptorEventMask
        let keyDownBit = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        let keyUpBit = CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue)
        let flagsChangedBit = CGEventMask(1) << CGEventMask(CGEventType.flagsChanged.rawValue)
        #expect((midMask & keyDownBit) == 0)
        #expect((midMask & keyUpBit) == 0)
        #expect((midMask & flagsChangedBit) == 0)

        // 2. TC-PERM-04: Input Monitoring GRANTED, Accessibility DENIED
        let perms = StubPermissionManager()
        perms.setStatus(.granted, for: .inputMonitoring)
        perms.setStatus(.denied, for: .accessibility)

        let primary = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: MockDragInspector(),
            initialTopology: DisplayTopology(displays: [primary]),
            dwellSleeper: { _ in await Task.yield() }
        )

        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right],
                hoverDwellMilliseconds: 120,
                cornerBlindZonePt: 16.0,
                hotKeyCode: nil,
                hotKeyModifiers: nil,
                enableQuickJumpMiddleClick: true,
                quickJumpCorner: .bottomLeft,
                quickJumpHotKeyCode: nil,
                quickJumpHotKeyModifiers: nil
            )
        )
        var iterator = engine.events.makeAsyncIterator()

        #expect(await engine.canInterceptMiddleMouseClick() == false)
        #expect(engine.diagnostics.isMiddleClickTapActive == false)
        #expect(engine.diagnostics.isQuickJumpDegradedToHotKey == true)

        // Middle click while Accessibility is denied -> MUST NOT intercept or trigger Quick Jump
        await engine.processPointerSample(RawPointerSample(kind: .middleMouseDown, quartzLocation: CGPoint(x: 700, y: 450)))
        #expect(engine.diagnostics.quickJumpTriggerCount == 0)

        // Edge Hover (.listenOnly via Input Monitoring) MUST remain completely unaffected!
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450)))
        let edgeWake = await iterator.next()
        #expect(edgeWake?.source == .edgeHover)

        // Quick Jump Hot Corner (.bottomLeft in Quartz: x <= 16, y >= 884) also works via .listenOnly!
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 4, y: 896)))
        let cornerQJ = await iterator.next()
        #expect(cornerQJ?.source == .quickJumpRadial)
        #expect(engine.diagnostics.quickJumpTriggerCount == 1)

        // Move out of corner
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 500, y: 450)))

        // 3. Grant Accessibility -> middle-click interception becomes active and emits .quickJumpRadial
        perms.setStatus(.granted, for: .accessibility)
        #expect(await engine.canInterceptMiddleMouseClick() == true)
        await engine.processPointerSample(RawPointerSample(kind: .middleMouseDown, quartzLocation: CGPoint(x: 640, y: 420)))
        let middleQJ = await iterator.next()
        #expect(middleQJ?.source == .quickJumpRadial)
        #expect(middleQJ?.appKitCursorPoint == CGPoint(x: 640, y: 480))
        #expect(engine.diagnostics.quickJumpTriggerCount == 2)

        // 4. Runtime revocation of Accessibility (.middleTapDisabledByUserInput) degrades cleanly
        perms.setStatus(.denied, for: .accessibility)
        await engine.processPointerSample(RawPointerSample(kind: .middleTapDisabledByUserInput, quartzLocation: CGPoint(x: 640, y: 420)))
        #expect(engine.diagnostics.isMiddleClickTapActive == false)
        #expect(engine.diagnostics.isQuickJumpDegradedToHotKey == true)

        // 5. Optional Double-Tap Modifier (⌥ Option) Quick Jump & taint/combo immunity
        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right],
                hotKeyCode: nil,
                hotKeyModifiers: nil,
                enableQuickJumpMiddleClick: false,
                quickJumpDoubleTapModifier: .option,
                quickJumpHotKeyCode: nil,
                quickJumpHotKeyModifiers: nil
            )
        )
        let baseQJCount = engine.diagnostics.quickJumpTriggerCount
        let m0 = ContinuousClock.now

        // Tainted combo (⌥ pressed -> ⌥⌘ held -> released -> ⌥ tapped) MUST NOT trigger
        engine.processModifierFlagsChanged(flags: [.option], appKitCursorLocation: CGPoint(x: 400, y: 400), timestamp: m0)
        engine.processModifierFlagsChanged(flags: [.option, .command], appKitCursorLocation: CGPoint(x: 400, y: 400), timestamp: m0 + .milliseconds(40))
        engine.processModifierFlagsChanged(flags: [], appKitCursorLocation: CGPoint(x: 400, y: 400), timestamp: m0 + .milliseconds(70))
        engine.processModifierFlagsChanged(flags: [.option], appKitCursorLocation: CGPoint(x: 400, y: 400), timestamp: m0 + .milliseconds(140))
        engine.processModifierFlagsChanged(flags: [], appKitCursorLocation: CGPoint(x: 400, y: 400), timestamp: m0 + .milliseconds(180))
        #expect(engine.diagnostics.quickJumpTriggerCount == baseQJCount)

        // Clean double-tap ⌥ within 160ms gap after clean reset -> emits .quickJumpRadial!
        let m1 = m0 + .milliseconds(700)
        engine.processModifierFlagsChanged(flags: [.option], appKitCursorLocation: CGPoint(x: 520, y: 360), timestamp: m1)
        engine.processModifierFlagsChanged(flags: [], appKitCursorLocation: CGPoint(x: 520, y: 360), timestamp: m1 + .milliseconds(60))
        engine.processModifierFlagsChanged(flags: [.option], appKitCursorLocation: CGPoint(x: 520, y: 360), timestamp: m1 + .milliseconds(170))
        engine.processModifierFlagsChanged(flags: [], appKitCursorLocation: CGPoint(x: 520, y: 360), timestamp: m1 + .milliseconds(220))
        let doubleTapQJ = await iterator.next()
        #expect(doubleTapQJ?.source == .quickJumpRadial)
        #expect(doubleTapQJ?.appKitCursorPoint == CGPoint(x: 520, y: 360))
        #expect(engine.diagnostics.quickJumpTriggerCount == baseQJCount + 1)

        // Notch screen with narrowed auxiliaryTopRightArea (status bar icons occupying 2280..2560) excludes both Notch and status bar zone
        let narrowedNotchDisplay = DisplayDescriptor(
            displayID: 9,
            quartzFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            appKitFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 2560, height: 1402),
            isPrimary: true,
            hasNotch: true,
            auxiliaryTopLeftQuartzXRange: 120 ... 1080,
            auxiliaryTopRightQuartzXRange: 1480 ... 2280
        )
        let narrowedTopSegments = DisplayTopology(displays: [narrowedNotchDisplay]).exposedOuterEdgeSegments(for: 9, edge: .top)
        #expect(narrowedTopSegments == [120.0 ... 1080.0, 1480.0 ... 2280.0])
    }

    @Test("Phase 4 F-24: Main HotKey press/release duration tracking (Hold-to-Peek / Smart Hybrid) and Excluded DND App Blacklist suppression")
    @MainActor
    func phase4HotKeyHoldDurationAndExcludedAppSuppression() async {
        let perms = StubPermissionManager()
        let dragMock = MockDragInspector()
        let singleDisplay = DisplayDescriptor(
            displayID: 1,
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleAppKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let engine = TriggerEngine(
            permissionsManager: perms,
            dragInspector: dragMock,
            initialTopology: DisplayTopology(displays: [singleDisplay]),
            dwellSleeper: { _ in }
        )

        var recordedHoldDurations: [Double] = []
        engine.onMainHotKeyReleased = { heldMs in
            recordedHoldDurations.append(heldMs)
        }

        await engine.applyConfig(
            TriggerConfig(
                enabledEdges: [.right],
                hotKeyCode: nil,
                hotKeyModifiers: nil,
                hotKeyInteractionMode: .smartHybrid,
                quickJumpHotKeyCode: nil,
                quickJumpHotKeyModifiers: nil,
                excludedBundleIDs: ["com.valvesoftware.steam"]
            )
        )

        var iterator = engine.events.makeAsyncIterator()

        // 1. Orphan release without preceding press is safely ignored
        let t0 = ContinuousClock.now
        engine.simulateMainHotKeyRelease(at: t0)
        #expect(recordedHoldDurations.isEmpty)

        // 2. Short tap (75ms) emits .globalHotKey and delivers exact 75ms hold duration
        engine.simulateMainHotKeyPress(at: t0)
        let pressEvent1 = await iterator.next()
        #expect(pressEvent1?.source == .globalHotKey)
        engine.simulateMainHotKeyRelease(at: t0 + .milliseconds(75))
        #expect(recordedHoldDurations.count == 1)
        #expect(recordedHoldDurations[0] >= 74.0 && recordedHoldDurations[0] <= 76.0)

        // 3. Long hold (620ms) WITH synthetic/Karabiner key-repeat press at 420ms before release:
        //    MUST ignore repeat press (no duplicate .globalHotKey) and report full 620ms hold duration!
        let t1 = t0 + .milliseconds(500)
        engine.simulateMainHotKeyPress(at: t1)
        _ = await iterator.next()
        engine.simulateMainHotKeyPress(at: t1 + .milliseconds(420)) // synthetic key-repeat while still held
        #expect(engine.diagnostics.hotKeyTriggerCount == 2)
        engine.simulateMainHotKeyRelease(at: t1 + .milliseconds(620))
        #expect(recordedHoldDurations.count == 2)
        #expect(recordedHoldDurations[1] >= 619.0 && recordedHoldDurations[1] <= 621.0)
        #expect(engine.diagnostics.hotKeyTriggerCount == 2)

        // 4. Shortcut recorder suspension blocks hotkey triggers while capturing in Preferences, then resumes cleanly
        engine.setShortcutRecorderSuspended(true)
        #expect(engine.isShortcutRecorderActive == true)
        engine.simulateMainHotKeyPress(at: t1 + .milliseconds(800))
        engine.simulateMainHotKeyRelease(at: t1 + .milliseconds(860))
        #expect(engine.diagnostics.hotKeyTriggerCount == 2)
        #expect(recordedHoldDurations.count == 2)
        engine.setShortcutRecorderSuspended(false)
        #expect(engine.isShortcutRecorderActive == false)

        // 5. Excluded DND app ("com.valvesoftware.steam") suppresses edge hover & DragToEdgeWake while frontmost,
        //    and immediately resumes edge wake once switched to a normal app ("com.apple.TextEdit")
        engine.updateSuppressionContext(frontmostBundleID: "com.valvesoftware.steam", fullScreenDisplayIDs: [])
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450)))
        #expect(engine.diagnostics.edgeHoverTriggerCount == 0)

        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 800, y: 450)))
        engine.updateSuppressionContext(frontmostBundleID: "com.apple.TextEdit", fullScreenDisplayIDs: [])
        await engine.processPointerSample(RawPointerSample(kind: .mouseMoved, quartzLocation: CGPoint(x: 1439.5, y: 450)))
        let resumedWake = await iterator.next()
        #expect(resumedWake?.source == .edgeHover)
        #expect(engine.diagnostics.edgeHoverTriggerCount == 1)
    }
}
