import AppKit
import CoreGraphics
import Foundation
import StorageSettingsKit

public struct DisplayDescriptor: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let quartzFrame: CGRect
    public let appKitFrame: CGRect
    public let visibleAppKitFrame: CGRect
    public let backingScaleFactor: CGFloat
    public let isPrimary: Bool
    public let hasNotch: Bool
    public let menuBarHeight: CGFloat
    public let auxiliaryTopLeftQuartzXRange: ClosedRange<CGFloat>?
    public let auxiliaryTopRightQuartzXRange: ClosedRange<CGFloat>?

    public var notchCutoutQuartzXRange: ClosedRange<CGFloat>? {
        guard hasNotch,
              let left = auxiliaryTopLeftQuartzXRange,
              let right = auxiliaryTopRightQuartzXRange,
              left.upperBound < right.lowerBound
        else {
            return nil
        }
        return left.upperBound ... right.lowerBound
    }

    public init(
        displayID: CGDirectDisplayID,
        quartzFrame: CGRect,
        appKitFrame: CGRect,
        visibleAppKitFrame: CGRect,
        backingScaleFactor: CGFloat = 2.0,
        isPrimary: Bool,
        hasNotch: Bool = false,
        menuBarHeight: CGFloat? = nil,
        auxiliaryTopLeftQuartzXRange: ClosedRange<CGFloat>? = nil,
        auxiliaryTopRightQuartzXRange: ClosedRange<CGFloat>? = nil
    ) {
        self.displayID = displayID
        self.quartzFrame = quartzFrame
        self.appKitFrame = appKitFrame
        self.visibleAppKitFrame = visibleAppKitFrame
        self.backingScaleFactor = backingScaleFactor
        self.isPrimary = isPrimary
        self.hasNotch = hasNotch
        self.menuBarHeight = menuBarHeight ?? max(0, appKitFrame.maxY - visibleAppKitFrame.maxY)
        self.auxiliaryTopLeftQuartzXRange = auxiliaryTopLeftQuartzXRange
        self.auxiliaryTopRightQuartzXRange = auxiliaryTopRightQuartzXRange
    }
}

public struct EdgeHitMatch: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let edge: ScreenEdge
    public let quartzPoint: CGPoint
    public let appKitPoint: CGPoint

    public init(
        displayID: CGDirectDisplayID,
        edge: ScreenEdge,
        quartzPoint: CGPoint,
        appKitPoint: CGPoint
    ) {
        self.displayID = displayID
        self.edge = edge
        self.quartzPoint = quartzPoint
        self.appKitPoint = appKitPoint
    }
}

public enum DisplayCoordinateConverter {
    /// Quartz 点 (左上原点, +Y 向下) -> AppKit 点 (主屏左下原点, +Y 向上)
    public static func quartzToAppKit(_ quartzPoint: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: quartzPoint.x, y: primaryScreenHeight - quartzPoint.y)
    }

    /// AppKit 点 (主屏左下原点, +Y 向上) -> Quartz 点 (主屏左上原点, +Y 向下)
    public static func appKitToQuartz(_ appKitPoint: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryScreenHeight - appKitPoint.y)
    }

    /// Quartz 矩形 -> AppKit NSRect
    public static func quartzToAppKit(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - (quartzRect.origin.y + quartzRect.size.height),
            width: quartzRect.size.width,
            height: quartzRect.size.height
        )
    }

    /// AppKit NSRect -> Quartz 矩形
    public static func appKitToQuartz(_ appKitRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: appKitRect.origin.x,
            y: primaryScreenHeight - (appKitRect.origin.y + appKitRect.size.height),
            width: appKitRect.size.width,
            height: appKitRect.size.height
        )
    }
}

public struct DisplayTopology: Sendable, Equatable {
    public let displays: [DisplayDescriptor]
    public let primaryScreenHeight: CGFloat

    public init(displays: [DisplayDescriptor], primaryScreenHeight: CGFloat? = nil) {
        self.displays = displays
        if let primaryScreenHeight {
            self.primaryScreenHeight = primaryScreenHeight
        } else if let primary = displays.first(where: \.isPrimary) ?? displays.first {
            self.primaryScreenHeight = primary.appKitFrame.height
        } else {
            self.primaryScreenHeight = max(1.0, CGDisplayBounds(CGMainDisplayID()).height)
        }
    }

    @MainActor
    public static func captureCurrent() -> DisplayTopology {
        let screens = NSScreen.screens
        guard let primaryScreen = screens.first else {
            let mainID = CGMainDisplayID()
            let bounds = CGDisplayBounds(mainID)
            let fallbackHeight = max(1.0, bounds.height)
            let appKitRect = CGRect(x: 0, y: 0, width: max(1.0, bounds.width), height: fallbackHeight)
            let descriptor = DisplayDescriptor(
                displayID: mainID,
                quartzFrame: CGRect(x: 0, y: 0, width: appKitRect.width, height: appKitRect.height),
                appKitFrame: appKitRect,
                visibleAppKitFrame: appKitRect,
                backingScaleFactor: 2.0,
                isPrimary: true
            )
            return DisplayTopology(displays: [descriptor], primaryScreenHeight: fallbackHeight)
        }

        let primaryHeight = primaryScreen.frame.height
        let descriptors: [DisplayDescriptor] = screens.enumerated().map { index, screen in
            let screenNumber = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? CGMainDisplayID()
            let appKitFrame = screen.frame
            let quartzFrame = DisplayCoordinateConverter.appKitToQuartz(appKitFrame, primaryScreenHeight: primaryHeight)

            let topLeftAux = screen.auxiliaryTopLeftArea
            let topRightAux = screen.auxiliaryTopRightArea
            let safeTop = screen.safeAreaInsets.top
            let hasNotch = (topLeftAux != nil || topRightAux != nil || safeTop > 28)
            let computedMenuBarHeight = max(safeTop, max(0, appKitFrame.maxY - screen.visibleFrame.maxY))

            return DisplayDescriptor(
                displayID: screenNumber,
                quartzFrame: quartzFrame,
                appKitFrame: appKitFrame,
                visibleAppKitFrame: screen.visibleFrame,
                backingScaleFactor: screen.backingScaleFactor,
                isPrimary: index == 0,
                hasNotch: hasNotch,
                menuBarHeight: computedMenuBarHeight,
                auxiliaryTopLeftQuartzXRange: topLeftAux.map { $0.minX ... $0.maxX },
                auxiliaryTopRightQuartzXRange: topRightAux.map { $0.minX ... $0.maxX }
            )
        }

        return DisplayTopology(displays: descriptors, primaryScreenHeight: primaryHeight)
    }

    public func quartzToAppKit(_ point: CGPoint) -> CGPoint {
        DisplayCoordinateConverter.quartzToAppKit(point, primaryScreenHeight: primaryScreenHeight)
    }

    public func appKitToQuartz(_ point: CGPoint) -> CGPoint {
        DisplayCoordinateConverter.appKitToQuartz(point, primaryScreenHeight: primaryScreenHeight)
    }

    public func display(containingQuartzPoint point: CGPoint) -> DisplayDescriptor? {
        // 使用闭区间包含判定，避免 y_q == 0 或 x_q == maxX 物理边界落入 CGRect.contains 半开区间盲区
        displays.first { desc in
            let f = desc.quartzFrame
            return point.x >= f.minX && point.x <= f.maxX && point.y >= f.minY && point.y <= f.maxY
        }
    }

    /// 在 Quartz 闭区间坐标系内执行边缘热区命中判定，统一处理：
    /// 1. 顶部 y_q = 0 闭区间边界
    /// 2. 四角 cornerBlindZonePt (默认 16pt × 16pt) 系统触发角盲区避让
    /// 3. 刘海屏 (Notch) 顶部硬件盲区避让
    /// 4. 多显示器内侧拼接接缝剔除 (onlyOuterDisplayEdges)
    public func hitTestEdge(
        quartzPoint point: CGPoint,
        config: TriggerConfig,
        edgeThicknessPt: CGFloat = 3.0
    ) -> EdgeHitMatch? {
        guard !config.enabledEdges.isEmpty else { return nil }
        let thickness = max(1.0, edgeThicknessPt)
        let blindZone = max(0.0, CGFloat(config.cornerBlindZonePt))

        for display in displays {
            let f = display.quartzFrame
            guard point.x >= f.minX, point.x <= f.maxX,
                  point.y >= f.minY, point.y <= f.maxY
            else {
                continue
            }

            // 1. 四角盲区避让 (Hot Corners)
            if isInCornerBlindZone(point: point, frame: f, blindZone: blindZone) {
                continue
            }

            // 2. 候选四边闭区间检测
            var matchedEdge: ScreenEdge?
            if config.enabledEdges.contains(.left),
               point.x >= f.minX, point.x <= f.minX + thickness
            {
                matchedEdge = .left
            } else if config.enabledEdges.contains(.right),
                      point.x >= f.maxX - thickness, point.x <= f.maxX
            {
                matchedEdge = .right
            } else if config.enabledEdges.contains(.top),
                      point.y >= f.minY, point.y <= f.minY + thickness
            {
                matchedEdge = .top
            } else if config.enabledEdges.contains(.bottom),
                      point.y >= f.maxY - thickness, point.y <= f.maxY
            {
                matchedEdge = .bottom
            }

            guard let edge = matchedEdge else { continue }

            // 2b. 分段热区跨度过滤 (edgeActiveSpanStartRatio ... edgeActiveSpanEndRatio)
            let spanMin = CGFloat(min(config.edgeActiveSpanStartRatio, config.edgeActiveSpanEndRatio))
            let spanMax = CGFloat(max(config.edgeActiveSpanStartRatio, config.edgeActiveSpanEndRatio))
            if spanMin > 0.0 || spanMax < 1.0 {
                let normalizedAlongEdge: CGFloat
                switch edge {
                case .left, .right:
                    normalizedAlongEdge = f.height > 0 ? (point.y - f.minY) / f.height : 0.5
                case .top, .bottom:
                    normalizedAlongEdge = f.width > 0 ? (point.x - f.minX) / f.width : 0.5
                }
                if normalizedAlongEdge < spanMin || normalizedAlongEdge > spanMax {
                    continue
                }
            }

            // 3. 刘海屏顶部硬件死区避让
            if edge == .top, display.hasNotch {
                if display.auxiliaryTopLeftQuartzXRange != nil || display.auxiliaryTopRightQuartzXRange != nil {
                    let inLeftSafe = display.auxiliaryTopLeftQuartzXRange?.contains(point.x) ?? false
                    let inRightSafe = display.auxiliaryTopRightQuartzXRange?.contains(point.x) ?? false
                    if !inLeftSafe && !inRightSafe {
                        continue
                    }
                } else {
                    // safeAreaInsets.top > 28 但未暴露辅助区的兼容模拟环境：默认剔除顶部正中 220pt 摄像头盲区
                    let midX = f.midX
                    if point.x >= midX - 110 && point.x <= midX + 110 {
                        continue
                    }
                }
            }

            // 4. 多屏外侧物理边缘过滤（剔除与相邻屏幕共享的内侧接缝）
            if config.onlyOuterDisplayEdges,
               isSharedInnerSeam(point: point, edge: edge, on: display, seamTolerancePt: max(2.0, thickness))
            {
                continue
            }

            return EdgeHitMatch(
                displayID: display.displayID,
                edge: edge,
                quartzPoint: point,
                appKitPoint: quartzToAppKit(point)
            )
        }

        return nil
    }

    private func isInCornerBlindZone(point: CGPoint, frame: CGRect, blindZone: CGFloat) -> Bool {
        guard blindZone > 0 else { return false }
        let nearLeft = point.x < frame.minX + blindZone
        let nearRight = point.x > frame.maxX - blindZone
        let nearTop = point.y < frame.minY + blindZone
        let nearBottom = point.y > frame.maxY - blindZone
        return (nearLeft || nearRight) && (nearTop || nearBottom)
    }

    private func isSharedInnerSeam(
        point: CGPoint,
        edge: ScreenEdge,
        on display: DisplayDescriptor,
        seamTolerancePt: CGFloat
    ) -> Bool {
        let f = display.quartzFrame
        for other in displays where other.displayID != display.displayID {
            let of = other.quartzFrame
            switch edge {
            case .left:
                let gap = abs(f.minX - of.maxX)
                let overlapsY = point.y >= max(f.minY, of.minY) && point.y <= min(f.maxY, of.maxY)
                if gap <= seamTolerancePt && overlapsY { return true }
            case .right:
                let gap = abs(f.maxX - of.minX)
                let overlapsY = point.y >= max(f.minY, of.minY) && point.y <= min(f.maxY, of.maxY)
                if gap <= seamTolerancePt && overlapsY { return true }
            case .top:
                let gap = abs(f.minY - of.maxY)
                let overlapsX = point.x >= max(f.minX, of.minX) && point.x <= min(f.maxX, of.maxX)
                if gap <= seamTolerancePt && overlapsX { return true }
            case .bottom:
                let gap = abs(f.maxY - of.minY)
                let overlapsX = point.x >= max(f.minX, of.minX) && point.x <= min(f.maxX, of.maxX)
                if gap <= seamTolerancePt && overlapsX { return true }
            }
        }
        return false
    }

    /// 计算指定屏幕某条边剔除相邻屏幕共享接缝（及顶部刘海硬件死区）后暴露在桌面物理最外侧的有效坐标区间列表。
    public func exposedOuterEdgeSegments(
        for displayID: CGDirectDisplayID,
        edge: ScreenEdge,
        seamTolerancePt: CGFloat = 3.0
    ) -> [ClosedRange<CGFloat>] {
        guard let display = displays.first(where: { $0.displayID == displayID }) else {
            return []
        }
        let f = display.quartzFrame
        var segments: [ClosedRange<CGFloat>] = switch edge {
        case .left, .right:
            f.height > 0 ? [f.minY ... f.maxY] : []
        case .top, .bottom:
            f.width > 0 ? [f.minX ... f.maxX] : []
        }

        // 1. 减去相邻屏幕共享拼接边
        for other in displays where other.displayID != display.displayID {
            let of = other.quartzFrame
            switch edge {
            case .left where abs(f.minX - of.maxX) <= seamTolerancePt:
                segments = Self.subtractInterval(of.minY ... of.maxY, from: segments)
            case .right where abs(f.maxX - of.minX) <= seamTolerancePt:
                segments = Self.subtractInterval(of.minY ... of.maxY, from: segments)
            case .top where abs(f.minY - of.maxY) <= seamTolerancePt:
                segments = Self.subtractInterval(of.minX ... of.maxX, from: segments)
            case .bottom where abs(f.maxY - of.minY) <= seamTolerancePt:
                segments = Self.subtractInterval(of.minX ... of.maxX, from: segments)
            default:
                break
            }
        }

        // 2. 顶部边缘若带刘海则同步约束至左右辅助安全区间（与 hitTestEdge 严格对齐）或剔除中央刘海死区
        if edge == .top, display.hasNotch {
            let safeAuxRanges = [display.auxiliaryTopLeftQuartzXRange, display.auxiliaryTopRightQuartzXRange].compactMap { $0 }
            if !safeAuxRanges.isEmpty {
                segments = Self.intersectIntervals(segments, with: safeAuxRanges)
            } else {
                segments = Self.subtractInterval((f.midX - 110) ... (f.midX + 110), from: segments)
            }
        }

        return segments
    }

    /// 命中检测指定 Quick Jump 触发角（默认 16pt × 16pt 角落热区，支持过滤多屏内侧拼接角）。
    public func hitTestQuickJumpCorner(
        quartzPoint point: CGPoint,
        corner: ScreenCorner,
        cornerZonePt: CGFloat = 16.0,
        onlyOuterDisplayEdges: Bool = true
    ) -> (displayID: CGDirectDisplayID, appKitPoint: CGPoint)? {
        let zone = max(6.0, cornerZonePt)
        for display in displays {
            let f = display.quartzFrame
            guard point.x >= f.minX, point.x <= f.maxX,
                  point.y >= f.minY, point.y <= f.maxY
            else {
                continue
            }

            let inCorner: Bool
            let edgeA: ScreenEdge
            let edgeB: ScreenEdge
            switch corner {
            case .topLeft:
                inCorner = (point.x <= f.minX + zone) && (point.y <= f.minY + zone)
                edgeA = .left
                edgeB = .top
            case .topRight:
                inCorner = (point.x >= f.maxX - zone) && (point.y <= f.minY + zone)
                edgeA = .right
                edgeB = .top
            case .bottomLeft:
                inCorner = (point.x <= f.minX + zone) && (point.y >= f.maxY - zone)
                edgeA = .left
                edgeB = .bottom
            case .bottomRight:
                inCorner = (point.x >= f.maxX - zone) && (point.y >= f.maxY - zone)
                edgeA = .right
                edgeB = .bottom
            }

            guard inCorner else { continue }
            if onlyOuterDisplayEdges {
                if isSharedInnerSeam(point: point, edge: edgeA, on: display, seamTolerancePt: 3.0)
                    || isSharedInnerSeam(point: point, edge: edgeB, on: display, seamTolerancePt: 3.0)
                {
                    continue
                }
            }
            return (display.displayID, quartzToAppKit(point))
        }
        return nil
    }

    /// 逐屏全屏窗口检测（Phase 2 多屏独立免打扰）：
    /// 根据 Quartz 坐标系下的 CGWindowList 信息，精确判定前台进程在哪些显示器上处于全屏覆盖状态，
    /// 避免单主屏尺寸假设导致副屏全屏漏检或大尺寸外接屏普通窗口误判为全屏。
    public static func detectFullScreenDisplayIDs(
        windowInfoList: [[String: Any]],
        ownerPID: pid_t?,
        displays: [DisplayDescriptor]
    ) -> Set<CGDirectDisplayID> {
        guard let ownerPID, !displays.isEmpty else { return [] }
        var matchedDisplays = Set<CGDirectDisplayID>()
        let tolerance: CGFloat = 2.0

        for info in windowInfoList {
            let pidValue: pid_t? = if let p = info[kCGWindowOwnerPID as String] as? pid_t {
                p
            } else if let num = info[kCGWindowOwnerPID as String] as? NSNumber {
                pid_t(num.int32Value)
            } else if let i = info[kCGWindowOwnerPID as String] as? Int {
                pid_t(i)
            } else {
                nil
            }
            guard pidValue == ownerPID else { continue }

            let layerValue: Int? = if let l = info[kCGWindowLayer as String] as? Int {
                l
            } else if let num = info[kCGWindowLayer as String] as? NSNumber {
                num.intValue
            } else {
                nil
            }
            let minFullScreenGameLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
            guard let layerValue, (layerValue == 0 || layerValue >= minFullScreenGameLayer) else { continue }

            guard let winRect = parseQuartzWindowBounds(info[kCGWindowBounds as String]) else {
                continue
            }

            for display in displays {
                let df = display.quartzFrame
                guard df.width > 0, df.height > 0 else { continue }
                let coversHorizontal = (winRect.minX <= df.minX + tolerance) && (winRect.maxX >= df.maxX - tolerance)
                let coversVertical = (winRect.minY <= df.minY + tolerance) && (winRect.maxY >= df.maxY - tolerance)
                if coversHorizontal && coversVertical {
                    matchedDisplays.insert(display.displayID)
                }
            }
        }
        return matchedDisplays
    }

    public func captureFullScreenDisplayIDs(for app: NSRunningApplication?) -> Set<CGDirectDisplayID> {
        guard let pid = app?.processIdentifier,
              let windowList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]]
        else {
            return []
        }
        return Self.detectFullScreenDisplayIDs(
            windowInfoList: windowList,
            ownerPID: pid,
            displays: displays
        )
    }

    private static func parseQuartzWindowBounds(_ rawValue: Any?) -> CGRect? {
        if let dict = rawValue as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: dict)
        {
            return rect
        }
        if let swiftDict = rawValue as? [String: Double],
           let x = swiftDict["X"], let y = swiftDict["Y"],
           let w = swiftDict["Width"], let h = swiftDict["Height"]
        {
            return CGRect(x: x, y: y, width: w, height: h)
        }
        return nil
    }

    private static func intersectIntervals(
        _ source: [ClosedRange<CGFloat>],
        with masks: [ClosedRange<CGFloat>]
    ) -> [ClosedRange<CGFloat>] {
        var output: [ClosedRange<CGFloat>] = []
        for seg in source {
            for mask in masks {
                let lower = max(seg.lowerBound, mask.lowerBound)
                let upper = min(seg.upperBound, mask.upperBound)
                if lower < upper {
                    output.append(lower ... upper)
                }
            }
        }
        return output
    }

    private static func subtractInterval(
        _ cut: ClosedRange<CGFloat>,
        from intervals: [ClosedRange<CGFloat>]
    ) -> [ClosedRange<CGFloat>] {
        guard cut.lowerBound < cut.upperBound else { return intervals }
        var output: [ClosedRange<CGFloat>] = []
        for seg in intervals {
            if cut.upperBound <= seg.lowerBound || cut.lowerBound >= seg.upperBound {
                output.append(seg)
            } else {
                if seg.lowerBound < cut.lowerBound {
                    output.append(seg.lowerBound ... cut.lowerBound)
                }
                if cut.upperBound < seg.upperBound {
                    output.append(cut.upperBound ... seg.upperBound)
                }
            }
        }
        return output
    }
}
