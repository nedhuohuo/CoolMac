import Foundation
import OSLog
import CoolMacCore

/// Helper 10 秒安全兜底看门狗（所有状态与 SMC 写操作串行在 queue 内执行）
final class HeartbeatWatchdog {
    private let logger = Logger(subsystem: "com.coolmac.helper", category: "Watchdog")
    private let queue: DispatchQueue
    private let timeoutNanoseconds: UInt64
    private let onTimeoutRestore: () -> Void

    private var timer: DispatchSourceTimer?
    private var lastHeartbeatNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var isMonitoring = false

    init(
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval = HelperConstants.heartbeatTimeoutSeconds,
        onTimeoutRestore: @escaping () -> Void
    ) {
        self.queue = queue
        self.timeoutNanoseconds = UInt64(timeoutSeconds * 1_000_000_000)
        self.onTimeoutRestore = onTimeoutRestore
    }

    /// 必须在 queue 内调用：启动 1 秒周期单调时钟检查
    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        source.setEventHandler { [weak self] in
            self?.checkTimeoutLocked()
        }
        source.resume()
        self.timer = source
    }

    /// 必须在 queue 内调用：收到心跳或进入手动控速时刷新单调时钟
    func recordHeartbeatLocked(monitoring: Bool? = nil) {
        lastHeartbeatNs = DispatchTime.now().uptimeNanoseconds
        if let monitoring {
            isMonitoring = monitoring
        }
    }

    /// 必须在 queue 内调用：已交还自动控制后关闭看门狗触发条件
    func disarmLocked() {
        isMonitoring = false
    }

    private func checkTimeoutLocked() {
        guard isMonitoring else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastHeartbeatNs ? (now - lastHeartbeatNs) : 0
        if elapsed > timeoutNanoseconds {
            let elapsedSec = Double(elapsed) / 1_000_000_000.0
            logger.fault("主 App 心跳超时 \(elapsedSec, format: .fixed(precision: 2))s，强制交还 macOS 自动温控")
            // 不提前解除武装；由回调在归还真正成功后调用 disarmLocked()，失败时下一秒继续重试
            onTimeoutRestore()
        }
    }
}
