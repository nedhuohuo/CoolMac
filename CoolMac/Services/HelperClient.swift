import Foundation
import OSLog
import ServiceManagement
import CoolMacCore

/// Helper 状态查询结果
struct HelperStatusResult: Sendable {
    let manualActive: Bool
    let fanCount: Int
    let lastError: String?
}

/// Helper XPC 调用错误
enum HelperClientError: Error, LocalizedError {
    case xpcError(String)
    case helperRejected(String)

    var errorDescription: String? {
        switch self {
        case .xpcError(let message):
            return "XPC 通信失败: \(message)"
        case .helperRejected(let message):
            return "Helper 执行失败: \(message)"
        }
    }
}

/// SMAppService.daemon 生命周期管理与 XPC 客户端（含 2s 心跳、连接身份校验与中断重同步回调）
final class HelperClient: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.coolmac.app", category: "HelperClient")
    private let service = SMAppService.daemon(plistName: HelperConstants.daemonPlistName)
    private let queue = DispatchQueue(label: "com.coolmac.app.helperClient")

    private var connection: NSXPCConnection?
    /// 单调递增连接令牌，替代 ObjectIdentifier 彻底消除堆地址复用误判风险
    private var connectionToken: UInt64 = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var interruptionCallback: (@Sendable () -> Void)?

    var serviceStatus: SMAppService.Status {
        service.status
    }

    var authState: HelperAuthState {
        switch service.status {
        case .enabled:
            return .authorized
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered, .notFound:
            return .unauthorized
        @unknown default:
            return .error("未知 SMAppService 状态(\(service.status.rawValue))")
        }
    }

    static func describeStatus(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered(0)"
        case .enabled: return "enabled(1)"
        case .requiresApproval: return "requiresApproval(2)"
        case .notFound: return "notFound(3)"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// 设置 XPC 连接中断回调（供上层清理缓存命令并重同步）
    func setConnectionInterruptedHandler(_ handler: (@Sendable () -> Void)?) {
        queue.async {
            self.interruptionCallback = handler
        }
    }

    /// 注册嵌入式 LaunchDaemon
    func registerDaemon() throws -> SMAppService.Status {
        try service.register()
        return service.status
    }

    /// 卸载 LaunchDaemon：先在串行队列完成停心跳与连接失效，再调用 SMAppService.unregister()
    func unregisterDaemon() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = nil
                self.connectionToken &+= 1
                let existing = self.connection
                self.connection = nil
                existing?.invalidate()
                continuation.resume()
            }
        }
        try await service.unregister()
    }

    /// 打开系统设置 → 通用 → 登录项与扩展
    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// 启动 2 秒周期心跳，刷新 Helper 看门狗
    func startHeartbeat() {
        queue.async {
            guard self.heartbeatTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + HelperConstants.heartbeatIntervalSeconds,
                repeating: HelperConstants.heartbeatIntervalSeconds
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard let proxy = self.makeProxyLocked(onError: { err in
                    self.logger.error("心跳 XPC 异常: \(err.localizedDescription, privacy: .public)")
                }) else { return }
                proxy.heartbeat { alive in
                    if !alive {
                        self.logger.warning("Helper 心跳返回 false")
                    }
                }
            }
            timer.resume()
            self.heartbeatTimer = timer
        }
    }

    func stopHeartbeat() {
        queue.async {
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
        }
    }

    func invalidateConnection() {
        queue.async {
            self.connectionToken &+= 1
            let existing = self.connection
            self.connection = nil
            existing?.invalidate()
        }
    }

    func queryStatus() async throws -> HelperStatusResult {
        try await withCheckedThrowingContinuation { continuation in
            let state = ResumeGuard()
            queue.async {
                guard let proxy = self.makeProxyLocked(onError: { error in
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError(error.localizedDescription))
                    }
                }) else {
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError("无法创建 XPC 代理"))
                    }
                    return
                }
                proxy.queryStatus { manualActive, fanCount, lastError in
                    if state.claim() {
                        continuation.resume(
                            returning: HelperStatusResult(
                                manualActive: manualActive,
                                fanCount: fanCount,
                                lastError: lastError
                            )
                        )
                    }
                }
            }
        }
    }

    func applyFanPercent(_ percent: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = ResumeGuard()
            queue.async {
                guard let proxy = self.makeProxyLocked(onError: { error in
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError(error.localizedDescription))
                    }
                }) else {
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError("无法创建 XPC 代理"))
                    }
                    return
                }
                proxy.applyFanPercent(percent) { success, errorMessage in
                    guard state.claim() else { return }
                    if success {
                        continuation.resume()
                    } else {
                        continuation.resume(
                            throwing: HelperClientError.helperRejected(errorMessage ?? "未知错误")
                        )
                    }
                }
            }
        }
    }

    func restoreAutoControl() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = ResumeGuard()
            queue.async {
                guard let proxy = self.makeProxyLocked(onError: { error in
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError(error.localizedDescription))
                    }
                }) else {
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError("无法创建 XPC 代理"))
                    }
                    return
                }
                proxy.restoreAutoControl { success, errorMessage in
                    guard state.claim() else { return }
                    if success {
                        continuation.resume()
                    } else {
                        continuation.resume(
                            throwing: HelperClientError.helperRejected(errorMessage ?? "未知错误")
                        )
                    }
                }
            }
        }
    }

    func sendHeartbeat() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            let state = ResumeGuard()
            queue.async {
                guard let proxy = self.makeProxyLocked(onError: { error in
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError(error.localizedDescription))
                    }
                }) else {
                    if state.claim() {
                        continuation.resume(throwing: HelperClientError.xpcError("无法创建 XPC 代理"))
                    }
                    return
                }
                proxy.heartbeat { alive in
                    if state.claim() {
                        continuation.resume(returning: alive)
                    }
                }
            }
        }
    }

    /// 正常退出或即将休眠前同步归还自动控制（超时防阻塞退出/休眠）
    func restoreAutoControlSynchronously(timeoutSeconds: TimeInterval = 2.0) {
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            guard let proxy = self.makeProxyLocked(onError: { _ in
                semaphore.signal()
            }) else {
                semaphore.signal()
                return
            }
            proxy.restoreAutoControl { _, _ in
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + timeoutSeconds)
    }

    private func makeProxyLocked(onError: @escaping (Error) -> Void) -> CoolMacHelperProtocol? {
        let conn: NSXPCConnection
        if let existing = connection {
            conn = existing
        } else {
            let created = NSXPCConnection(
                machServiceName: HelperConstants.machServiceName,
                options: .privileged
            )
            connectionToken &+= 1
            let token = connectionToken
            created.remoteObjectInterface = NSXPCInterface(with: CoolMacHelperProtocol.self)
            created.invalidationHandler = { [weak self] in
                guard let self else { return }
                self.queue.async {
                    // 仅当失效连接令牌与当前活跃连接一致时才清空，杜绝旧连接回调误清或地址复用
                    if self.connectionToken == token {
                        self.connection = nil
                    }
                }
            }
            created.interruptionHandler = { [weak self] in
                guard let self else { return }
                self.queue.async {
                    self.logger.warning("XPC 连接中断，通知上层清理缓存并重同步")
                    self.interruptionCallback?()
                }
            }
            created.resume()
            self.connection = created
            conn = created
        }
        return conn.remoteObjectProxyWithErrorHandler(onError) as? CoolMacHelperProtocol
    }
}

/// 保证 CheckedContinuation 在 XPC 错误与正常回调竞争时仅 resume 一次
private final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}
