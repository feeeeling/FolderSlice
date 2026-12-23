import AppKit
import CoreGraphics
import Foundation
import os
import StorageSettingsKit
import SystemPermissionsKit

public typealias TriggerSource = StorageSettingsKit.TriggerSource
public typealias TriggerEvent = StorageSettingsKit.TriggerEvent

public enum TriggerEngineError: Error, Sendable, Equatable {
    case inputMonitoringDenied
    case accessibilityDenied
    case eventTapCreationFailed
    case hotKeyRegistrationFailed(OSStatus)
}

public struct TriggerRuntimeDiagnostics: Sendable, Equatable {
    public var isEventTapActive: Bool = false
    public var isHotKeyRegistered: Bool = false
    public var isQuickJumpHotKeyRegistered: Bool = false
    public var isMiddleClickTapActive: Bool = false
    public var isQuickJumpDegradedToHotKey: Bool = false
    public var requiresProcessRelaunchForEventTap: Bool = false
    public var isPausedByUser: Bool = false
    public var tapTimeoutRecoveryCount: UInt64 = 0
    public var edgeHoverTriggerCount: Int = 0
    public var edgeFlickTriggerCount: Int = 0
    public var dragToEdgeTriggerCount: Int = 0
    public var hotKeyTriggerCount: Int = 0
    public var quickJumpTriggerCount: Int = 0
    public var suppressedFullScreenDisplayIDs: Set<CGDirectDisplayID> = []
    public var lastCursorAppKitPoint: CGPoint = .zero
    public var lastTriggerEvent: TriggerEvent?

    public init() {}
}

public enum PointerSampleKind: Sendable, Equatable {
    case mouseMoved
    case leftMouseDown
    case leftMouseDragged
    case leftMouseUp
    case middleMouseDown
    case tapDisabledByTimeout
    case tapDisabledByUserInput
    case middleTapDisabledByTimeout
    case middleTapDisabledByUserInput
}

public struct RawPointerSample: Sendable, Equatable {
    public let kind: PointerSampleKind
    public let quartzLocation: CGPoint
    public let timestamp: ContinuousClock.Instant

    public init(
        kind: PointerSampleKind,
        quartzLocation: CGPoint,
        timestamp: ContinuousClock.Instant = .now
    ) {
        self.kind = kind
        self.quartzLocation = quartzLocation
        self.timestamp = timestamp
    }
}

/// 抽象拖拽剪贴板探测（回调外异步核验，区分真实文件拖拽与 macOS 15 Window Tiling 窗口标题栏拖拽）。
public protocol DragPasteboardInspecting: Sendable {
    @MainActor func currentDragChangeCount() -> Int
    @MainActor func dragPasteboardContainsFilePayload() -> Bool
}

public struct LiveDragPasteboardInspector: DragPasteboardInspecting {
    public init() {}

    @MainActor
    public func currentDragChangeCount() -> Int {
        NSPasteboard(name: .drag).changeCount
    }

    @MainActor
    public func dragPasteboardContainsFilePayload() -> Bool {
        let pasteboard = NSPasteboard(name: .drag)
        guard let types = pasteboard.types else { return false }
        return types.contains(.fileURL)
            || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
            || types.contains(NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
    }
}

@MainActor
public protocol TriggerEngineProtocol: AnyObject {
    var events: AsyncStream<TriggerEvent> { get }
    func applyConfig(_ config: TriggerConfig) async
    func startListening() async -> Result<Void, TriggerEngineError>
    func stopListening()
    func updateSuppressionContext(frontmostBundleID: String?, isFullScreenActive: Bool)
}

/// Swift 6 严格并发安全 C 回调桥接盒：使用 OSAllocatedUnfairLock 保护 CFMachPort，搭配最新缓冲有界流确保回调 < 50μs 非阻塞。
final class TapBridgeContext: @unchecked Sendable {
    private let machPortLock = OSAllocatedUnfairLock<CFMachPort?>(uncheckedState: nil)
    private let timeoutCountLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let continuation: AsyncStream<RawPointerSample>.Continuation

    init(continuation: AsyncStream<RawPointerSample>.Continuation) {
        self.continuation = continuation
    }

    func bindMachPort(_ port: CFMachPort?) {
        machPortLock.withLockUnchecked { $0 = port }
    }

    func takeMachPort() -> CFMachPort? {
        machPortLock.withLockUnchecked { port in
            defer { port = nil }
            return port
        }
    }

    func reenableTapOnTimeout() {
        machPortLock.withLockUnchecked { port in
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
        }
        timeoutCountLock.withLock { $0 &+= 1 }
    }

    var timeoutRecoveryCount: UInt64 {
        timeoutCountLock.withLock { $0 }
    }

    func forward(_ sample: RawPointerSample) {
        continuation.yield(sample)
    }

    func finish() {
        continuation.finish()
    }
}

#if !MAS_SANDBOX
private func listenOnlyEventTapCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let context = Unmanaged<TapBridgeContext>.fromOpaque(userInfo).takeUnretainedValue()

    switch type {
    case .tapDisabledByTimeout:
        context.reenableTapOnTimeout()
        context.forward(RawPointerSample(kind: .tapDisabledByTimeout, quartzLocation: event.location))
    case .tapDisabledByUserInput:
        context.forward(RawPointerSample(kind: .tapDisabledByUserInput, quartzLocation: event.location))
    case .mouseMoved:
        context.forward(RawPointerSample(kind: .mouseMoved, quartzLocation: event.location))
    case .leftMouseDown:
        context.forward(RawPointerSample(kind: .leftMouseDown, quartzLocation: event.location))
    case .leftMouseDragged:
        context.forward(RawPointerSample(kind: .leftMouseDragged, quartzLocation: event.location))
    case .leftMouseUp:
        context.forward(RawPointerSample(kind: .leftMouseUp, quartzLocation: event.location))
    default:
        break
    }

    return Unmanaged.passUnretained(event)
}

/// .defaultTap 鼠标中键拦截回调（仅在用户开启 enableQuickJumpMiddleClick 且已获 Accessibility 授权时启用；
/// 仅拦截 mouseEventButtonNumber == 2 的中键按下/抬起，放行侧键且绝不订阅任何键盘事件）。
private func defaultTapMiddleMouseCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let context = Unmanaged<TapBridgeContext>.fromOpaque(userInfo).takeUnretainedValue()

    switch type {
    case .tapDisabledByTimeout:
        context.reenableTapOnTimeout()
        context.forward(RawPointerSample(kind: .middleTapDisabledByTimeout, quartzLocation: event.location))
        return Unmanaged.passUnretained(event)
    case .tapDisabledByUserInput:
        context.forward(RawPointerSample(kind: .middleTapDisabledByUserInput, quartzLocation: event.location))
        return Unmanaged.passUnretained(event)
    case .otherMouseDown:
        let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
        if buttonNumber == 2 {
            context.forward(RawPointerSample(kind: .middleMouseDown, quartzLocation: event.location))
            return nil
        }
        return Unmanaged.passUnretained(event)
    case .otherMouseUp:
        let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
        if buttonNumber == 2 {
            return nil
        }
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}
#endif

@MainActor
public final class TriggerEngine: TriggerEngineProtocol {
    /// 严格最小化 .listenOnly 事件掩码：绝不订阅 keyDown / keyUp
    public static var listenOnlyEventMask: CGEventMask {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        return types.reduce(CGEventMask(0)) { acc, item in
            acc | (CGEventMask(1) << CGEventMask(item.rawValue))
        }
    }

    /// 严格最小化 .defaultTap 中键拦截掩码：仅监听 otherMouseDown / otherMouseUp，绝不监听任何键盘事件
    public static var middleClickInterceptorEventMask: CGEventMask {
        let types: [CGEventType] = [.otherMouseDown, .otherMouseUp]
        return types.reduce(CGEventMask(0)) { acc, item in
            acc | (CGEventMask(1) << CGEventMask(item.rawValue))
        }
    }

    private let logger = Logger(subsystem: "com.folderslice.app", category: "TriggerEngine")
    private let permissionsManager: any SystemPermissionsManaging
    private let dragInspector: any DragPasteboardInspecting
    private let hotKeyRegistrar: CarbonHotKeyRegistrar
    private let dwellSleeper: @Sendable (Int) async -> Void

    private var config: TriggerConfig = .makeDefault()
    private var topology: DisplayTopology
    private var frontmostBundleID: String?
    private var isGlobalFullScreenFallback: Bool = false
    private var fullScreenDisplayIDs: Set<CGDirectDisplayID> = []

    private var eventContinuations: [UUID: AsyncStream<TriggerEvent>.Continuation] = [:]

    // .listenOnly Event Tap lifecycle (Input Monitoring)
    private var tapBridgePtr: UnsafeMutableRawPointer?
    private var tapBridgeContext: TapBridgeContext?
    private var runLoopSource: CFRunLoopSource?
    private var sampleConsumerTask: Task<Void, Never>?

    // .defaultTap Middle-Click Event Tap lifecycle (Accessibility — Phase 2 F-17)
    private var middleTapBridgePtr: UnsafeMutableRawPointer?
    private var middleTapBridgeContext: TapBridgeContext?
    private var middleRunLoopSource: CFRunLoopSource?
    private var middleSampleConsumerTask: Task<Void, Never>?

    // Optional Double-Tap Modifier monitors (.flagsChanged only — zero character key subscription, Phase 2 F-17)
    nonisolated(unsafe) private var globalFlagsMonitor: Any?
    nonisolated(unsafe) private var localFlagsMonitor: Any?
    private var isTargetModifierCurrentlyDown: Bool = false
    private var targetModifierTaintedByOtherInput: Bool = false
    private var lastCleanModifierPressTimestamp: ContinuousClock.Instant?
    private var lastCleanModifierReleaseTimestamp: ContinuousClock.Instant?

    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    // Dwell & Drag state machine
    private var armedMatch: EdgeHitMatch?
    private var armedCornerDisplayID: CGDirectDisplayID?
    private var armedCornerAppKitPoint: CGPoint?
    private var armedSource: TriggerSource?
    private var dwellTask: Task<Void, Never>?
    private var firedForCurrentEdgeStay: Bool = false
    private var isLeftMouseDown: Bool = false
    private var hadDragMotionDuringMouseDown: Bool = false
    private var nonFileDragReleasePoint: CGPoint?
    private var nonFileDragReleaseTimestamp: ContinuousClock.Instant?
    private var baselineDragChangeCount: Int = 0
    private var lastPostMouseUpDragChangeCount: Int = 0
    private var previousMoveLocation: CGPoint?
    private var previousMoveTimestamp: ContinuousClock.Instant?
    private var lastMainHotKeyPressTimestamp: ContinuousClock.Instant?

    /// 边缘轻扫 (Edge Flick) 正交撞击速度阈值 (pt/s)
    private static let edgeFlickOrthogonalVelocityThresholdPtPerSec: CGFloat = 900.0

    public private(set) var diagnostics = TriggerRuntimeDiagnostics()
    public var onDiagnosticsChanged: (@MainActor (TriggerRuntimeDiagnostics) -> Void)?
    /// Phase 4 F-24：主全局热键松开回调（参数为本次按下到松开的持续毫秒数，供 Hold-to-Peek / Smart Hybrid 判定）。
    public var onMainHotKeyReleased: (@MainActor (Double) -> Void)?
    /// 偏好设置快捷键录制器处于捕获态时临时挂起 Carbon 全局拦截，允许重新录制当前已绑定组合键而不误触发面板。
    public private(set) var isShortcutRecorderActive: Bool = false

    public init(
        permissionsManager: any SystemPermissionsManaging,
        dragInspector: any DragPasteboardInspecting = LiveDragPasteboardInspector(),
        initialTopology: DisplayTopology? = nil,
        dwellSleeper: @escaping @Sendable (Int) async -> Void = { ms in
            try? await Task.sleep(for: .milliseconds(ms))
        }
    ) {
        self.permissionsManager = permissionsManager
        self.dragInspector = dragInspector
        self.hotKeyRegistrar = CarbonHotKeyRegistrar()
        self.topology = initialTopology ?? DisplayTopology.captureCurrent()
        self.dwellSleeper = dwellSleeper
        let initialDragCount = dragInspector.currentDragChangeCount()
        self.baselineDragChangeCount = initialDragCount
        self.lastPostMouseUpDragChangeCount = initialDragCount

        self.screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDisplayTopology()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
        }
    }

    public var events: AsyncStream<TriggerEvent> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            self.eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.eventContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    public func refreshDisplayTopology(_ overrideTopology: DisplayTopology? = nil) {
        topology = overrideTopology ?? DisplayTopology.captureCurrent()
        cancelArmedDwell()
    }

    public func setPaused(_ paused: Bool) {
        diagnostics.isPausedByUser = paused
        if paused {
            cancelArmedDwell()
        }
        notifyDiagnostics()
    }

    public func setShortcutRecorderSuspended(_ suspended: Bool) {
        guard isShortcutRecorderActive != suspended else { return }
        isShortcutRecorderActive = suspended
        lastMainHotKeyPressTimestamp = nil
        if suspended {
            hotKeyRegistrar.unregister()
        } else {
            registerConfiguredHotKey()
            registerConfiguredQuickJumpHotKey()
        }
    }

    public func applyConfig(_ config: TriggerConfig) async {
        self.config = config
        lastMainHotKeyPressTimestamp = nil
        cancelArmedDwell()
        resetDoubleTapModifierState()
        if !isShortcutRecorderActive {
            registerConfiguredHotKey()
            registerConfiguredQuickJumpHotKey()
        }
        reconcileDoubleTapModifierMonitors()
        await reconcileMiddleClickInterceptorTap()
    }

    public func startListening() async -> Result<Void, TriggerEngineError> {
        // 1. 始终先确保零 TCC 的 Carbon 全局快捷键与 Quick Jump 兜底快捷键生效（Snapshot A / TC-PERM-04 保底契约）
        let hotKeyResult = registerConfiguredHotKey()
        if case .failure(let status) = hotKeyResult {
            logger.error("Carbon hotkey registration failed: \(status, privacy: .public)")
        }
        registerConfiguredQuickJumpHotKey()

        // 2. 按需配置中键拦截 (.defaultTap -> Accessibility，独立于 Input Monitoring，TC-PERM-04) 与可选双击修饰键
        reconcileDoubleTapModifierMonitors()
        await reconcileMiddleClickInterceptorTap()

        // 3. 静默检查 Input Monitoring，绝不在此处弹系统授权框
        let inputStatus = await permissionsManager.status(for: .inputMonitoring)
        guard inputStatus == .granted else {
            tearDownEventTapOnly()
            diagnostics.requiresProcessRelaunchForEventTap = false
            notifyDiagnostics()
            return .failure(.inputMonitoringDenied)
        }

        if !isLeftMouseDown {
            let idleCount = dragInspector.currentDragChangeCount()
            baselineDragChangeCount = idleCount
            lastPostMouseUpDragChangeCount = idleCount
        }

        // 4. 创建 .listenOnly CGEventTap
        return startListenOnlyEventTap()
    }

    public func stopListening() {
        lastMainHotKeyPressTimestamp = nil
        isShortcutRecorderActive = false
        cancelArmedDwell()
        tearDownEventTapOnly()
        tearDownMiddleClickTapOnly()
        tearDownDoubleTapModifierMonitors()
        hotKeyRegistrar.unregister()
        diagnostics.isHotKeyRegistered = false
        diagnostics.isQuickJumpHotKeyRegistered = false
        diagnostics.isQuickJumpDegradedToHotKey = false
        notifyDiagnostics()
    }

    public func updateSuppressionContext(frontmostBundleID: String?, isFullScreenActive: Bool) {
        self.frontmostBundleID = frontmostBundleID
        self.isGlobalFullScreenFallback = isFullScreenActive
        self.fullScreenDisplayIDs = isFullScreenActive ? Set(topology.displays.map(\.displayID)) : []
        diagnostics.suppressedFullScreenDisplayIDs = self.fullScreenDisplayIDs
        if isAppBundleExcluded || (config.suppressInFullScreen && isFullScreenActive) {
            cancelArmedDwell()
        }
        notifyDiagnostics()
    }

    /// 逐屏全屏免打扰更新：仅抑制存在全屏前台窗口的显示器边缘唤醒，其余空闲工作显示器保持正常边缘响应。
    public func updateSuppressionContext(
        frontmostBundleID: String?,
        fullScreenDisplayIDs: Set<CGDirectDisplayID>
    ) {
        self.frontmostBundleID = frontmostBundleID
        self.isGlobalFullScreenFallback = false
        self.fullScreenDisplayIDs = fullScreenDisplayIDs
        diagnostics.suppressedFullScreenDisplayIDs = fullScreenDisplayIDs
        if isAppBundleExcluded {
            cancelArmedDwell()
        } else if config.suppressInFullScreen {
            if let armedDisp = armedMatch?.displayID ?? armedCornerDisplayID,
               fullScreenDisplayIDs.contains(armedDisp)
            {
                cancelArmedDwell()
            }
        }
        notifyDiagnostics()
    }

    /// 供测试与设置界面核验当前中键点击是否应当被拦截吞吐（TC-PERM-04）。
    public func canInterceptMiddleMouseClick() async -> Bool {
        guard config.enableQuickJumpMiddleClick else { return false }
        return await permissionsManager.status(for: .accessibility) == .granted
    }

    // MARK: - Deterministic Pointer Sample Processing (Shared by Live Tap & Unit Tests)

    public func processPointerSample(_ sample: RawPointerSample) async {
        switch sample.kind {
        case .tapDisabledByTimeout:
            diagnostics.tapTimeoutRecoveryCount = tapBridgeContext?.timeoutRecoveryCount
                ?? (diagnostics.tapTimeoutRecoveryCount + 1)
            notifyDiagnostics()

        case .tapDisabledByUserInput:
            let status = await permissionsManager.status(for: .inputMonitoring)
            if status != .granted {
                logger.warning("Input Monitoring revoked at runtime; degrading cleanly to Carbon hotkey")
                if let concrete = permissionsManager as? SystemPermissionsManager {
                    _ = concrete.markRuntimeRevocationIfDenied(for: .inputMonitoring)
                }
                cancelArmedDwell()
                tearDownEventTapOnly()
                notifyDiagnostics()
            } else if let port = tapBridgeContext?.takeMachPort() {
                CGEvent.tapEnable(tap: port, enable: true)
                tapBridgeContext?.bindMachPort(port)
            }

        case .middleTapDisabledByTimeout:
            diagnostics.tapTimeoutRecoveryCount &+= 1
            notifyDiagnostics()

        case .middleTapDisabledByUserInput:
            let axStatus = await permissionsManager.status(for: .accessibility)
            if axStatus != .granted {
                logger.warning("Accessibility revoked at runtime; degrading Quick Jump middle-click to Carbon hotkey")
                if let concrete = permissionsManager as? SystemPermissionsManager {
                    _ = concrete.markRuntimeRevocationIfDenied(for: .accessibility)
                }
                tearDownMiddleClickTapOnly()
                diagnostics.isQuickJumpDegradedToHotKey = config.enableQuickJumpMiddleClick
                notifyDiagnostics()
            } else if let port = middleTapBridgeContext?.takeMachPort() {
                CGEvent.tapEnable(tap: port, enable: true)
                middleTapBridgeContext?.bindMachPort(port)
            }

        case .middleMouseDown:
            targetModifierTaintedByOtherInput = true
            lastCleanModifierReleaseTimestamp = nil
            diagnostics.lastCursorAppKitPoint = topology.quartzToAppKit(sample.quartzLocation)
            guard !diagnostics.isPausedByUser, config.enableQuickJumpMiddleClick else { return }
            let axStatus = await permissionsManager.status(for: .accessibility)
            guard axStatus == .granted else {
                diagnostics.isMiddleClickTapActive = false
                diagnostics.isQuickJumpDegradedToHotKey = true
                notifyDiagnostics()
                return
            }
            let displayID = topology.display(containingQuartzPoint: sample.quartzLocation)?.displayID ?? CGMainDisplayID()
            guard !isSuppressed(onDisplayID: displayID) else { return }
            diagnostics.quickJumpTriggerCount += 1
            let event = TriggerEvent(
                source: .quickJumpRadial,
                edge: nil,
                screenDisplayID: displayID,
                appKitCursorPoint: topology.quartzToAppKit(sample.quartzLocation),
                timestamp: sample.timestamp
            )
            emit(event)

        case .leftMouseDown:
            targetModifierTaintedByOtherInput = true
            lastCleanModifierReleaseTimestamp = nil
            isLeftMouseDown = true
            hadDragMotionDuringMouseDown = false
            nonFileDragReleasePoint = nil
            nonFileDragReleaseTimestamp = nil
            let liveCount = dragInspector.currentDragChangeCount()
            let liveHasFiles = dragInspector.dragPasteboardContainsFilePayload()
            if !liveHasFiles || liveCount == lastPostMouseUpDragChangeCount {
                baselineDragChangeCount = liveCount
                lastPostMouseUpDragChangeCount = liveCount
            } else {
                // 源应用（如 Finder / 快捷拖放控件）在 mouseDown 同步启动了文件拖拽并抢在异步队列前递增了 changeCount：
                // 保留上一次松开鼠标后的空闲基线，避免 baseline 被提前覆盖导致 DragToEdgeWake 漏触发。
                baselineDragChangeCount = lastPostMouseUpDragChangeCount
            }
            diagnostics.lastCursorAppKitPoint = topology.quartzToAppKit(sample.quartzLocation)

        case .leftMouseUp:
            let wasDragging = hadDragMotionDuringMouseDown
            isLeftMouseDown = false
            hadDragMotionDuringMouseDown = false
            let releasedCount = dragInspector.currentDragChangeCount()
            let hasFiles = dragInspector.dragPasteboardContainsFilePayload()
            let wasFileDrag = (releasedCount != baselineDragChangeCount) && hasFiles
            if wasDragging && !wasFileDrag && config.avoidMacOS15WindowTilingConflict,
               topology.hitTestEdge(quartzPoint: sample.quartzLocation, config: config) != nil
            {
                // macOS 15 Sequoia Window Tiling 保护：刚在屏幕边缘松开普通窗口平铺拖拽后，屏蔽 450ms 内原地 (< 24pt) 的微抖动悬停误唤醒
                nonFileDragReleasePoint = sample.quartzLocation
                nonFileDragReleaseTimestamp = sample.timestamp
            }
            lastPostMouseUpDragChangeCount = releasedCount
            baselineDragChangeCount = releasedCount
            if armedSource == .dragToEdgeWake {
                cancelArmedDwell()
            }
            diagnostics.lastCursorAppKitPoint = topology.quartzToAppKit(sample.quartzLocation)

        case .mouseMoved:
            diagnostics.lastCursorAppKitPoint = topology.quartzToAppKit(sample.quartzLocation)
            let prevLoc = previousMoveLocation
            let prevTime = previousMoveTimestamp
            previousMoveLocation = sample.quartzLocation
            previousMoveTimestamp = sample.timestamp
            guard !diagnostics.isPausedByUser, !isAppBundleExcluded else {
                cancelArmedDwell()
                return
            }
            if isWithinPostTilingReleaseCooldown(at: sample.quartzLocation, timestamp: sample.timestamp) {
                cancelArmedDwell()
                return
            }
            evaluateEdgeContact(
                quartzPoint: sample.quartzLocation,
                sampleTimestamp: sample.timestamp,
                previousLocation: prevLoc,
                previousTimestamp: prevTime,
                isDragging: false
            )

        case .leftMouseDragged:
            targetModifierTaintedByOtherInput = true
            lastCleanModifierReleaseTimestamp = nil
            hadDragMotionDuringMouseDown = true
            diagnostics.lastCursorAppKitPoint = topology.quartzToAppKit(sample.quartzLocation)
            guard !diagnostics.isPausedByUser, !isAppBundleExcluded, config.enableDragToEdgeWake else {
                cancelArmedDwell()
                return
            }
            evaluateEdgeContact(
                quartzPoint: sample.quartzLocation,
                sampleTimestamp: sample.timestamp,
                previousLocation: nil,
                previousTimestamp: nil,
                isDragging: true
            )
        }
    }

    // MARK: - Optional Double-Tap Modifier Quick Jump (Phase 2 F-17)

    public func processModifierFlagsChanged(
        flags: NSEvent.ModifierFlags,
        appKitCursorLocation: CGPoint? = nil,
        timestamp: ContinuousClock.Instant = .now
    ) {
        let option = config.quickJumpDoubleTapModifier
        guard option != .none, !diagnostics.isPausedByUser else {
            resetDoubleTapModifierState()
            return
        }

        let targetFlag: NSEvent.ModifierFlags = switch option {
        case .none: []
        case .option: .option
        case .control: .control
        case .command: .command
        }
        let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let activeRelevant = flags.intersection(relevantMask)

        if activeRelevant == targetFlag {
            if !isTargetModifierCurrentlyDown {
                isTargetModifierCurrentlyDown = true
                targetModifierTaintedByOtherInput = false
                lastCleanModifierPressTimestamp = timestamp
            }
            return
        }

        if activeRelevant.isEmpty {
            if isTargetModifierCurrentlyDown {
                isTargetModifierCurrentlyDown = false
                guard !targetModifierTaintedByOtherInput,
                      let pressStart = lastCleanModifierPressTimestamp
                else {
                    targetModifierTaintedByOtherInput = false
                    lastCleanModifierReleaseTimestamp = nil
                    return
                }
                let holdMs = Self.elapsedMilliseconds(from: pressStart, to: timestamp)
                guard holdMs <= 260.0 else {
                    lastCleanModifierReleaseTimestamp = nil
                    return
                }

                if let prevRelease = lastCleanModifierReleaseTimestamp {
                    let gapMs = Self.elapsedMilliseconds(from: prevRelease, to: timestamp)
                    if gapMs >= 30.0 && gapMs <= 360.0 {
                        lastCleanModifierReleaseTimestamp = nil
                        let cursorPt = appKitCursorLocation ?? NSEvent.mouseLocation
                        let quartzPt = topology.appKitToQuartz(cursorPt)
                        let dispID = topology.display(containingQuartzPoint: quartzPt)?.displayID ?? CGMainDisplayID()
                        guard !isSuppressed(onDisplayID: dispID) else { return }
                        diagnostics.quickJumpTriggerCount += 1
                        emit(
                            TriggerEvent(
                                source: .quickJumpRadial,
                                edge: nil,
                                screenDisplayID: dispID,
                                appKitCursorPoint: cursorPt,
                                timestamp: timestamp
                            )
                        )
                        return
                    }
                }
                lastCleanModifierReleaseTimestamp = timestamp
            }
            return
        }

        // 同时按下了其他修饰键（例如 ⌥⌘ 组合键）：标记污染，绝不误触发双击单修饰键
        targetModifierTaintedByOtherInput = true
        lastCleanModifierReleaseTimestamp = nil
    }

    private static func elapsedMilliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let dt = end - start
        let (sec, atto) = dt.components
        return Double(sec) * 1000.0 + Double(atto) / 1_000_000_000_000_000.0
    }

    private func resetDoubleTapModifierState() {
        isTargetModifierCurrentlyDown = false
        targetModifierTaintedByOtherInput = false
        lastCleanModifierPressTimestamp = nil
        lastCleanModifierReleaseTimestamp = nil
    }

    private func reconcileDoubleTapModifierMonitors() {
        #if MAS_SANDBOX
        tearDownDoubleTapModifierMonitors()
        return
        #else
        guard config.quickJumpDoubleTapModifier != .none else {
            tearDownDoubleTapModifierMonitors()
            return
        }
        if globalFlagsMonitor == nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                let flags = event.modifierFlags
                Task { @MainActor [weak self] in
                    self?.processModifierFlagsChanged(flags: flags)
                }
            }
        }
        if localFlagsMonitor == nil {
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.processModifierFlagsChanged(flags: event.modifierFlags)
                return event
            }
        }
        #endif
    }

    private func tearDownDoubleTapModifierMonitors() {
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
        resetDoubleTapModifierState()
    }

    // MARK: - Private Event Tap & HotKey Setup

    @discardableResult
    private func registerConfiguredHotKey() -> Result<Void, TriggerEngineError> {
        guard let keyCode = config.hotKeyCode, let modifiers = config.hotKeyModifiers else {
            hotKeyRegistrar.unregister(slot: .mainPanel)
            diagnostics.isHotKeyRegistered = false
            notifyDiagnostics()
            return .success(())
        }

        let result = hotKeyRegistrar.register(
            slot: .mainPanel,
            keyCode: keyCode,
            modifiers: modifiers,
            onPressed: { [weak self] in
                guard let self else { return }
                self.handleCarbonHotKeyPressed()
            },
            onReleased: { [weak self] in
                guard let self else { return }
                self.handleCarbonHotKeyReleased()
            }
        )

        switch result {
        case .success:
            diagnostics.isHotKeyRegistered = true
        case .failure:
            diagnostics.isHotKeyRegistered = false
        }
        notifyDiagnostics()
        return result
    }

    @discardableResult
    private func registerConfiguredQuickJumpHotKey() -> Result<Void, TriggerEngineError> {
        guard let keyCode = config.quickJumpHotKeyCode, let modifiers = config.quickJumpHotKeyModifiers else {
            hotKeyRegistrar.unregister(slot: .quickJump)
            diagnostics.isQuickJumpHotKeyRegistered = false
            notifyDiagnostics()
            return .success(())
        }

        let result = hotKeyRegistrar.register(slot: .quickJump, keyCode: keyCode, modifiers: modifiers) { [weak self] in
            guard let self else { return }
            self.handleCarbonQuickJumpHotKeyPressed()
        }

        switch result {
        case .success:
            diagnostics.isQuickJumpHotKeyRegistered = true
        case .failure:
            diagnostics.isQuickJumpHotKeyRegistered = false
        }
        notifyDiagnostics()
        return result
    }

    public func simulateMainHotKeyPress(at timestamp: ContinuousClock.Instant = .now) {
        handleCarbonHotKeyPressed(at: timestamp)
    }

    public func simulateMainHotKeyRelease(at timestamp: ContinuousClock.Instant = .now) {
        handleCarbonHotKeyReleased(at: timestamp)
    }

    private func handleCarbonHotKeyPressed(at timestamp: ContinuousClock.Instant = .now) {
        guard !isShortcutRecorderActive else { return }
        // 防键盘长按连发 / Karabiner 合成重复按下：在收到 kEventHotKeyReleased 之前（10 秒窗口内）忽略重复按下事件，
        // 避免长按 >400ms 时误二次触发收起面板或重置按住计时起点。
        if let existingPress = lastMainHotKeyPressTimestamp {
            let heldSoFarMs = Self.elapsedMilliseconds(from: existingPress, to: timestamp)
            if heldSoFarMs >= 0.0 && heldSoFarMs < 10_000.0 {
                return
            }
        }
        lastMainHotKeyPressTimestamp = timestamp
        let appKitCursor = NSEvent.mouseLocation
        let quartzCursor = topology.appKitToQuartz(appKitCursor)
        let displayID = topology.display(containingQuartzPoint: quartzCursor)?.displayID ?? CGMainDisplayID()

        diagnostics.hotKeyTriggerCount += 1
        let event = TriggerEvent(
            source: .globalHotKey,
            edge: nil,
            screenDisplayID: displayID,
            appKitCursorPoint: appKitCursor,
            timestamp: timestamp
        )
        emit(event)
    }

    private func handleCarbonHotKeyReleased(at timestamp: ContinuousClock.Instant = .now) {
        guard !isShortcutRecorderActive else {
            lastMainHotKeyPressTimestamp = nil
            return
        }
        guard let pressStart = lastMainHotKeyPressTimestamp else { return }
        lastMainHotKeyPressTimestamp = nil
        let heldMs = max(0.0, Self.elapsedMilliseconds(from: pressStart, to: timestamp))
        onMainHotKeyReleased?(heldMs)
    }

    private func handleCarbonQuickJumpHotKeyPressed() {
        guard !isShortcutRecorderActive else { return }
        let appKitCursor = NSEvent.mouseLocation
        let quartzCursor = topology.appKitToQuartz(appKitCursor)
        let displayID = topology.display(containingQuartzPoint: quartzCursor)?.displayID ?? CGMainDisplayID()

        diagnostics.quickJumpTriggerCount += 1
        let event = TriggerEvent(
            source: .quickJumpRadial,
            edge: nil,
            screenDisplayID: displayID,
            appKitCursorPoint: appKitCursor
        )
        emit(event)
    }

    private func reconcileMiddleClickInterceptorTap() async {
        guard config.enableQuickJumpMiddleClick else {
            tearDownMiddleClickTapOnly()
            diagnostics.isQuickJumpDegradedToHotKey = false
            notifyDiagnostics()
            return
        }

        let axStatus = await permissionsManager.status(for: .accessibility)
        guard axStatus == .granted else {
            // TC-PERM-04：Accessibility 未授权时严禁强启全局中键拦截，不吞掉原生中键，静默降级至 Quick Jump 快捷键
            tearDownMiddleClickTapOnly()
            diagnostics.isQuickJumpDegradedToHotKey = true
            notifyDiagnostics()
            return
        }

        startMiddleClickInterceptorTap()
    }

    private func startMiddleClickInterceptorTap() {
        tearDownMiddleClickTapOnly()

        #if MAS_SANDBOX
        diagnostics.isMiddleClickTapActive = false
        diagnostics.isQuickJumpDegradedToHotKey = true
        notifyDiagnostics()
        return
        #else
        var streamContinuation: AsyncStream<RawPointerSample>.Continuation!
        let sampleStream = AsyncStream<RawPointerSample>(bufferingPolicy: .bufferingNewest(32)) { continuation in
            streamContinuation = continuation
        }

        let context = TapBridgeContext(continuation: streamContinuation)
        let retainedPtr = Unmanaged.passRetained(context).toOpaque()

        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.middleClickInterceptorEventMask,
            callback: defaultTapMiddleMouseCallback,
            userInfo: retainedPtr
        ) else {
            context.finish()
            Unmanaged<TapBridgeContext>.fromOpaque(retainedPtr).release()
            diagnostics.isMiddleClickTapActive = false
            diagnostics.isQuickJumpDegradedToHotKey = true
            notifyDiagnostics()
            logger.warning("Middle-click .defaultTap creation returned nil; degrading Quick Jump to Carbon hotkey")
            return
        }

        context.bindMachPort(machPort)
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0) else {
            CFMachPortInvalidate(machPort)
            _ = context.takeMachPort()
            context.finish()
            Unmanaged<TapBridgeContext>.fromOpaque(retainedPtr).release()
            diagnostics.isMiddleClickTapActive = false
            diagnostics.isQuickJumpDegradedToHotKey = true
            notifyDiagnostics()
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)

        self.middleTapBridgeContext = context
        self.middleTapBridgePtr = retainedPtr
        self.middleRunLoopSource = source
        self.diagnostics.isMiddleClickTapActive = true
        self.diagnostics.isQuickJumpDegradedToHotKey = false
        notifyDiagnostics()

        self.middleSampleConsumerTask = Task { @MainActor [weak self] in
            for await sample in sampleStream {
                guard let self, !Task.isCancelled else { break }
                await self.processPointerSample(sample)
            }
        }
        #endif
    }

    private func tearDownMiddleClickTapOnly() {
        middleSampleConsumerTask?.cancel()
        middleSampleConsumerTask = nil

        if let middleRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), middleRunLoopSource, .commonModes)
            self.middleRunLoopSource = nil
        }

        if let context = middleTapBridgeContext {
            if let port = context.takeMachPort() {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
            }
            context.finish()
            self.middleTapBridgeContext = nil
        }

        if let ptr = middleTapBridgePtr {
            Unmanaged<TapBridgeContext>.fromOpaque(ptr).release()
            self.middleTapBridgePtr = nil
        }

        diagnostics.isMiddleClickTapActive = false
    }

    private func startListenOnlyEventTap() -> Result<Void, TriggerEngineError> {
        tearDownEventTapOnly()

        #if MAS_SANDBOX
        diagnostics.isEventTapActive = false
        diagnostics.requiresProcessRelaunchForEventTap = false
        notifyDiagnostics()
        return .failure(.inputMonitoringDenied)
        #else
        var streamContinuation: AsyncStream<RawPointerSample>.Continuation!
        let sampleStream = AsyncStream<RawPointerSample>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            streamContinuation = continuation
        }

        let context = TapBridgeContext(continuation: streamContinuation)
        let retainedPtr = Unmanaged.passRetained(context).toOpaque()

        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: Self.listenOnlyEventMask,
            callback: listenOnlyEventTapCallback,
            userInfo: retainedPtr
        ) else {
            context.finish()
            Unmanaged<TapBridgeContext>.fromOpaque(retainedPtr).release()
            // macOS TCC 进程缓存特性：CGPreflightListenEventAccess 为 true 但当前进程尚未重启时 tapCreate 可能返回 nil
            diagnostics.isEventTapActive = false
            diagnostics.requiresProcessRelaunchForEventTap = true
            notifyDiagnostics()
            logger.warning("CGEvent.tapCreate returned nil despite preflight granted (process relaunch required)")
            return .failure(.eventTapCreationFailed)
        }

        context.bindMachPort(machPort)
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0) else {
            CFMachPortInvalidate(machPort)
            _ = context.takeMachPort()
            context.finish()
            Unmanaged<TapBridgeContext>.fromOpaque(retainedPtr).release()
            diagnostics.isEventTapActive = false
            notifyDiagnostics()
            return .failure(.eventTapCreationFailed)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)

        self.tapBridgeContext = context
        self.tapBridgePtr = retainedPtr
        self.runLoopSource = source
        self.diagnostics.isEventTapActive = true
        self.diagnostics.requiresProcessRelaunchForEventTap = false
        notifyDiagnostics()

        self.sampleConsumerTask = Task { @MainActor [weak self] in
            for await sample in sampleStream {
                guard let self, !Task.isCancelled else { break }
                await self.processPointerSample(sample)
            }
        }

        return .success(())
        #endif
    }

    private func tearDownEventTapOnly() {
        sampleConsumerTask?.cancel()
        sampleConsumerTask = nil

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }

        if let context = tapBridgeContext {
            if let port = context.takeMachPort() {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
            }
            context.finish()
            self.tapBridgeContext = nil
        }

        if let ptr = tapBridgePtr {
            Unmanaged<TapBridgeContext>.fromOpaque(ptr).release()
            self.tapBridgePtr = nil
        }

        diagnostics.isEventTapActive = false
    }

    // MARK: - Edge Dwell, Quick Jump Corner & DragToEdgeWake Hysteresis

    private var isAppBundleExcluded: Bool {
        guard let frontmostBundleID else { return false }
        return config.excludedBundleIDs.contains(frontmostBundleID)
    }

    private func isSuppressed(onDisplayID displayID: CGDirectDisplayID) -> Bool {
        if isAppBundleExcluded {
            return true
        }
        if config.suppressInFullScreen {
            if isGlobalFullScreenFallback || fullScreenDisplayIDs.contains(displayID) {
                return true
            }
        }
        return false
    }

    private func isWithinPostTilingReleaseCooldown(
        at quartzPoint: CGPoint,
        timestamp: ContinuousClock.Instant
    ) -> Bool {
        guard config.avoidMacOS15WindowTilingConflict,
              let releasePoint = nonFileDragReleasePoint,
              let releaseTimestamp = nonFileDragReleaseTimestamp
        else {
            return false
        }
        if topology.hitTestEdge(quartzPoint: quartzPoint, config: config) == nil {
            nonFileDragReleasePoint = nil
            nonFileDragReleaseTimestamp = nil
            return false
        }
        let dist = hypot(quartzPoint.x - releasePoint.x, quartzPoint.y - releasePoint.y)
        let dt = timestamp - releaseTimestamp
        let (sec, atto) = dt.components
        let elapsedMs = Double(sec) * 1000.0 + Double(atto) / 1_000_000_000_000_000.0
        if dist >= 24.0 || elapsedMs > 450.0 {
            nonFileDragReleasePoint = nil
            nonFileDragReleaseTimestamp = nil
            return false
        }
        return true
    }

    private func isFastFlickIntoEdge(
        edge: ScreenEdge,
        currentPoint: CGPoint,
        currentTimestamp: ContinuousClock.Instant,
        previousPoint: CGPoint?,
        previousTimestamp: ContinuousClock.Instant?
    ) -> Bool {
        guard config.enableEdgeFlick,
              let previousPoint,
              let previousTimestamp
        else {
            return false
        }
        let dt = currentTimestamp - previousTimestamp
        let (sec, atto) = dt.components
        let elapsedSeconds = Double(sec) + Double(atto) / 1_000_000_000_000_000_000.0
        // Ignore stale previous sample (> 120ms old) or sub-millisecond synthetic same-tick noise (< 2ms)
        guard elapsedSeconds >= 0.002 && elapsedSeconds <= 0.120 else {
            return false
        }
        let dx = currentPoint.x - previousPoint.x
        let dy = currentPoint.y - previousPoint.y
        // Require a realistic physical mouse approach stroke (18pt...280pt) rather than tiny jitter or >300pt CGWarpMouseCursorPosition teleports
        let approachDeltaPt: CGFloat = switch edge {
        case .left: -dx
        case .right: dx
        case .top: -dy
        case .bottom: dy
        }
        guard approachDeltaPt >= 18.0 && approachDeltaPt <= 280.0 else { return false }
        let orthogonalVelocity = approachDeltaPt / CGFloat(elapsedSeconds)
        return orthogonalVelocity >= Self.edgeFlickOrthogonalVelocityThresholdPtPerSec
            && orthogonalVelocity <= 15_000.0
    }

    private func evaluateEdgeContact(
        quartzPoint: CGPoint,
        sampleTimestamp: ContinuousClock.Instant,
        previousLocation: CGPoint?,
        previousTimestamp: ContinuousClock.Instant?,
        isDragging: Bool
    ) {
        // 1. 若用户启用了 Quick Jump 角落触发（且非拖拽中），优先命中配置的 16pt × 16pt 物理角落
        if !isDragging,
           let qjCorner = config.quickJumpCorner,
           let cornerHit = topology.hitTestQuickJumpCorner(
               quartzPoint: quartzPoint,
               corner: qjCorner,
               cornerZonePt: max(16.0, CGFloat(config.cornerBlindZonePt)),
               onlyOuterDisplayEdges: config.onlyOuterDisplayEdges
           )
        {
            guard !isSuppressed(onDisplayID: cornerHit.displayID) else {
                cancelArmedDwell()
                return
            }
            if firedForCurrentEdgeStay,
               armedSource == .quickJumpRadial,
               armedCornerDisplayID == cornerHit.displayID
            {
                return
            }
            if dwellTask != nil,
               armedSource == .quickJumpRadial,
               armedCornerDisplayID == cornerHit.displayID
            {
                armedCornerAppKitPoint = cornerHit.appKitPoint
                return
            }
            cancelArmedDwell()
            armedCornerDisplayID = cornerHit.displayID
            armedCornerAppKitPoint = cornerHit.appKitPoint
            armedSource = .quickJumpRadial
            let dwellMs = max(10, config.hoverDwellMilliseconds)
            let sleeper = self.dwellSleeper
            dwellTask = Task { @MainActor [weak self] in
                await sleeper(dwellMs)
                guard let self, !Task.isCancelled else { return }
                guard self.armedSource == .quickJumpRadial,
                      let dispID = self.armedCornerDisplayID,
                      let appKitPt = self.armedCornerAppKitPoint
                else {
                    return
                }
                self.diagnostics.quickJumpTriggerCount += 1
                self.firedForCurrentEdgeStay = true
                self.dwellTask = nil
                self.emit(
                    TriggerEvent(
                        source: .quickJumpRadial,
                        edge: nil,
                        screenDisplayID: dispID,
                        appKitCursorPoint: appKitPt
                    )
                )
            }
            return
        }

        guard let hit = topology.hitTestEdge(quartzPoint: quartzPoint, config: config) else {
            // 鼠标离开边缘热区 -> 立即取消尚未到期的驻留计时并重置单次停留锁
            cancelArmedDwell()
            firedForCurrentEdgeStay = false
            return
        }

        guard !isSuppressed(onDisplayID: hit.displayID) else {
            cancelArmedDwell()
            return
        }

        let isFlick = !isDragging && isFastFlickIntoEdge(
            edge: hit.edge,
            currentPoint: quartzPoint,
            currentTimestamp: sampleTimestamp,
            previousPoint: previousLocation,
            previousTimestamp: previousTimestamp
        )

        let desiredSource: TriggerSource = if isDragging {
            .dragToEdgeWake
        } else if isFlick {
            .edgeFlick
        } else {
            .edgeHover
        }

        // 已经在同一边缘触发过且尚未离开热区，不重复连发
        if firedForCurrentEdgeStay,
           armedMatch?.edge == hit.edge,
           armedMatch?.displayID == hit.displayID,
           (armedSource == desiredSource || (!isDragging && (armedSource == .edgeHover || armedSource == .edgeFlick)))
        {
            return
        }

        // 已处于同一边缘同一模式的驻留倒计时中（若未升级为更快的 edgeFlick），更新最新命中点但保持原计时器
        if dwellTask != nil,
           armedMatch?.edge == hit.edge,
           armedMatch?.displayID == hit.displayID,
           (armedSource == desiredSource || (armedSource == .edgeFlick && desiredSource == .edgeHover))
        {
            armedMatch = hit
            return
        }

        cancelArmedDwell()
        armedMatch = hit
        armedSource = desiredSource

        // DragToEdgeWake 驻留阈值 <= 100ms；EdgeFlick 高速撞击驻留阈值缩短至 <= 60ms
        let baseHoverMs = max(10, config.hoverDwellMilliseconds)
        let dwellMs: Int = switch desiredSource {
        case .dragToEdgeWake:
            min(100, baseHoverMs)
        case .edgeFlick:
            min(60, baseHoverMs)
        default:
            baseHoverMs
        }
        let sleeper = self.dwellSleeper

        dwellTask = Task { @MainActor [weak self] in
            await sleeper(dwellMs)
            guard let self, !Task.isCancelled else { return }
            guard let finalMatch = self.armedMatch, let source = self.armedSource else { return }

            switch source {
            case .dragToEdgeWake:
                // 在回调外异步核验 NSPasteboard(name: .drag)，必须同时满足 changeCount 增量与有效文件载荷：
                // - 避免历史文件拖拽残留在 NSDragPboard 中的类型导致 macOS 15 Window Tiling 窗口标题栏拖拽误唤醒；
                // - 避免普通纯文本或应用内非文件拖拽触发面板。
                let currentDragCount = self.dragInspector.currentDragChangeCount()
                let hasFilePayload = self.dragInspector.dragPasteboardContainsFilePayload()
                guard currentDragCount != self.baselineDragChangeCount && hasFilePayload else {
                    self.dwellTask = nil
                    return
                }
                self.diagnostics.dragToEdgeTriggerCount += 1
            case .edgeFlick:
                self.diagnostics.edgeFlickTriggerCount += 1
            default:
                self.diagnostics.edgeHoverTriggerCount += 1
            }

            self.firedForCurrentEdgeStay = true
            self.dwellTask = nil

            let event = TriggerEvent(
                source: source,
                edge: finalMatch.edge,
                screenDisplayID: finalMatch.displayID,
                appKitCursorPoint: finalMatch.appKitPoint
            )
            self.emit(event)
        }
    }

    private func cancelArmedDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        armedMatch = nil
        armedCornerDisplayID = nil
        armedCornerAppKitPoint = nil
        armedSource = nil
    }

    private func emit(_ event: TriggerEvent) {
        diagnostics.lastTriggerEvent = event
        diagnostics.lastCursorAppKitPoint = event.appKitCursorPoint
        notifyDiagnostics()
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func notifyDiagnostics() {
        onDiagnosticsChanged?(diagnostics)
    }
}
