import AppKit
import Foundation
import os

public struct RunningInstancePeer: Sendable, Equatable {
    public let processIdentifier: pid_t
    public let isTerminated: Bool

    public init(processIdentifier: pid_t, isTerminated: Bool = false) {
        self.processIdentifier = processIdentifier
        self.isTerminated = isTerminated
    }
}

public enum SingleInstanceDecision: Sendable, Equatable {
    case primaryInstanceProceed
    case duplicateDetectedShouldTerminate(existingPID: pid_t)
}

@MainActor
public final class SingleInstanceGuard {
    public static let wakeNotificationName = Notification.Name("com.folderslice.app.wakeExistingInstance")

    private let logger = Logger(subsystem: "com.folderslice.app", category: "SingleInstanceGuard")
    private var distributedObserver: NSObjectProtocol?

    public init() {}

    /// 纯逻辑判定函数，支持单元测试确定性验证防双开逻辑。
    public nonisolated static func evaluatePeers(
        _ peers: [RunningInstancePeer],
        currentPID: pid_t
    ) -> SingleInstanceDecision {
        if let existing = peers.first(where: { $0.processIdentifier != currentPID && !$0.isTerminated }) {
            return .duplicateDetectedShouldTerminate(existingPID: existing.processIdentifier)
        }
        return .primaryInstanceProceed
    }

    /// 在 applicationWillFinishLaunching 最早期调用（早于 CGEventTap、文件监听与 config.v1.json 写锁）。
    /// 返回 true 表示当前为主实例可继续启动；返回 false 表示已唤醒既有实例并请求退出。
    @discardableResult
    public func enforcePrimaryInstanceOrWakeExisting(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        terminateOnDuplicate: Bool = true
    ) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return true
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let peers = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .map { RunningInstancePeer(processIdentifier: $0.processIdentifier, isTerminated: $0.isTerminated) }

        switch Self.evaluatePeers(peers, currentPID: currentPID) {
        case .primaryInstanceProceed:
            return true

        case .duplicateDetectedShouldTerminate(let existingPID):
            logger.notice("Existing instance detected (pid=\(existingPID, privacy: .public)); posting wake notification and terminating")
            DistributedNotificationCenter.default().postNotificationName(
                Self.wakeNotificationName,
                object: bundleIdentifier,
                userInfo: nil,
                deliverImmediately: true
            )
            if terminateOnDuplicate {
                NSApp.terminate(nil)
            }
            return false
        }
    }

    public func startObservingWakeNotifications(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        onWakeSignal: @escaping @MainActor () -> Void
    ) {
        stopObservingWakeNotifications()
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.wakeNotificationName,
            object: bundleIdentifier,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onWakeSignal()
            }
        }
    }

    public func stopObservingWakeNotifications() {
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
            self.distributedObserver = nil
        }
    }
}
