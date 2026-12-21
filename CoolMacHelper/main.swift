import Foundation
import OSLog
import CoolMacCore

/// 包装 Objective-C XPC 回调以消除 Swift 6 严格并发捕获告警（XPC reply 块本身线程安全）
private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// XPC 服务实现（全部操作串行派发至单一控制队列，保障 SMC 状态与看门狗无竞态）
final class CoolMacHelperService: NSObject, CoolMacHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.coolmac.helper", category: "Service")
    private let controlQueue = DispatchQueue(label: "com.coolmac.helper.control", qos: .userInitiated)
    private let smcWriter = SMCWriter()
    private var activeConnections: Set<ObjectIdentifier> = []
    private lazy var watchdog = HeartbeatWatchdog(queue: controlQueue) { [weak self] in
        self?.forceRestoreAutoLocked(reason: "heartbeat-timeout")
    }

    /// 调用方签名需求：仅放行同 Team ID 的 com.coolmac.app（构建后将由 codesign -dr 实测复核）
    private static let clientCodeSigningRequirement =
        #"identifier "\#(HelperConstants.appBundleIdentifier)" and anchor apple generic and certificate leaf[subject.OU] = "\#(HelperConstants.teamIdentifier)""#

    override init() {
        super.init()
        controlQueue.sync {
            watchdog.start()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // 强制调用方代码签名校验（macOS 13+ 原生 XPC 鉴权）
        newConnection.setCodeSigningRequirement(Self.clientCodeSigningRequirement)
        newConnection.exportedInterface = NSXPCInterface(with: CoolMacHelperProtocol.self)
        newConnection.exportedObject = self

        let pid = newConnection.processIdentifier
        let connectionID = ObjectIdentifier(newConnection)
        controlQueue.async {
            self.activeConnections.insert(connectionID)
        }

        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.controlQueue.async {
                self.activeConnections.remove(connectionID)
                self.logger.warning("XPC 连接断开 (pid=\(pid), remaining=\(self.activeConnections.count))")
                if self.activeConnections.isEmpty {
                    self.forceRestoreAutoLocked(reason: "xpc-invalidation")
                }
            }
        }
        newConnection.interruptionHandler = { [weak self] in
            guard let self else { return }
            self.logger.warning("XPC 连接中断 (pid=\(pid))")
        }

        newConnection.resume()
        logger.info("已接受来自 pid=\(pid) 的 XPC 连接")
        return true
    }

    func queryStatus(reply: @escaping (Bool, Int, String?) -> Void) {
        let replyBox = SendableBox(value: reply)
        controlQueue.async {
            let fanCount = self.smcWriter.probeFanCount()
            replyBox.value(self.smcWriter.manualActive, fanCount, self.smcWriter.lastError)
        }
    }

    func applyFanPercent(_ percent: Double, reply: @escaping (Bool, String?) -> Void) {
        let replyBox = SendableBox(value: reply)
        controlQueue.async {
            do {
                try self.smcWriter.applyFanPercent(percent)
                self.watchdog.recordHeartbeatLocked(monitoring: self.smcWriter.hasModifiedHardware)
                replyBox.value(true, nil)
            } catch {
                // 若部分写入失败且即时回滚未成功，保持武装看门狗等待兜底重试
                if self.smcWriter.hasModifiedHardware {
                    self.watchdog.recordHeartbeatLocked(monitoring: true)
                } else {
                    self.watchdog.disarmLocked()
                }
                self.logger.error("applyFanPercent 失败: \(error.localizedDescription, privacy: .public)")
                replyBox.value(false, error.localizedDescription)
            }
        }
    }

    func restoreAutoControl(reply: @escaping (Bool, String?) -> Void) {
        let replyBox = SendableBox(value: reply)
        controlQueue.async {
            do {
                try self.smcWriter.restoreAutoControl()
                self.watchdog.disarmLocked()
                replyBox.value(true, nil)
            } catch {
                self.logger.error("restoreAutoControl 失败: \(error.localizedDescription, privacy: .public)")
                replyBox.value(false, error.localizedDescription)
            }
        }
    }

    func heartbeat(reply: @escaping (Bool) -> Void) {
        let replyBox = SendableBox(value: reply)
        controlQueue.async {
            self.watchdog.recordHeartbeatLocked()
            replyBox.value(true)
        }
    }

    private func forceRestoreAutoLocked(reason: String) {
        guard smcWriter.hasModifiedHardware else {
            watchdog.disarmLocked()
            return
        }
        do {
            try smcWriter.restoreAutoControl()
            watchdog.disarmLocked()
            logger.notice("安全兜底完成 (reason=\(reason, privacy: .public))：已恢复系统自动温控")
        } catch {
            // 归还失败时重置看门狗计时并保持武装，约 11 秒后再次重试
            watchdog.recordHeartbeatLocked(monitoring: true)
            logger.fault("安全兜底恢复失败，将在下次看门狗周期重试 (reason=\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }
}

let bootLogger = Logger(subsystem: "com.coolmac.helper", category: "Main")
bootLogger.notice("CoolMacHelper 启动，监听 MachService: \(HelperConstants.machServiceName, privacy: .public)")

let service = CoolMacHelperService()
let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
listener.delegate = service
listener.resume()

RunLoop.current.run()
