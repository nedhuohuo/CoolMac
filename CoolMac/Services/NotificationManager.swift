import Foundation
import OSLog
import UserNotifications
import CoolMacCore

/// macOS 本地系统通知管理器（满载持续高温预警 + 点击展开高亮进程 + 拒权静默降级）
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private let logger = Logger(subsystem: "com.coolmac.app", category: "Notification")
    private nonisolated static let culpritPIDKey = "coolmac.culprit.pid"

    private var hasRequestedAuthorizationThisSession = false
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// 点击通知后的回调（传入触发告警的主因进程 PID）
    var onNotificationTapped: (@MainActor (_ pid: Int32?) -> Void)?

    /// 用户是否已明确拒绝系统通知权限（设置页展示降级说明，且绝不再循环索权）
    var isPermissionDenied: Bool {
        authorizationStatus == .denied
    }

    /// 绑定代理并异步探测当前授权状态（仅在 GUI 应用启动时调用，不阻塞启动）
    func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { [weak self] in
            await self?.refreshAuthorizationStatus()
        }
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    /// 发送满载持续高温本地通知；被拒权时静默返回（由红菜单栏与 P2 顶部红条兜底）
    func sendSustainedHighTempAlert(
        coreTempC: Double,
        durationSec: Double,
        culprit: ProcessMetric
    ) {
        Task { [weak self] in
            guard let self else { return }
            await self.deliverAlertIfPermitted(coreTempC: coreTempC, durationSec: durationSec, culprit: culprit)
        }
    }

    private func deliverAlertIfPermitted(
        coreTempC: Double,
        durationSec: Double,
        culprit: ProcessMetric
    ) async {
        let center = UNUserNotificationCenter.current()
        await refreshAuthorizationStatus()

        switch authorizationStatus {
        case .notDetermined:
            // 仅首次未决定时申请一次，拒绝后不再反复弹窗索权
            guard !hasRequestedAuthorizationThisSession else { return }
            hasRequestedAuthorizationThisSession = true
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                await refreshAuthorizationStatus()
                guard granted else {
                    logger.notice("用户拒绝通知权限，降级为仅菜单栏与浮窗内告警")
                    return
                }
            } catch {
                logger.error("请求通知权限失败: \(error.localizedDescription, privacy: .public)")
                return
            }

        case .denied:
            return

        case .authorized, .provisional, .ephemeral:
            break

        @unknown default:
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Mac 持续高温预警"
        let tempInt = Int(coreTempC.rounded())
        let durationInt = Int(durationSec.rounded())
        content.body = "风扇已接近满载，当前温度 \(tempInt)°C（已持续 \(durationInt) 秒），主要发热来源：\(culprit.name)"
        content.sound = .default
        content.userInfo = [Self.culpritPIDKey: Int(culprit.pid)]

        let request = UNNotificationRequest(
            identifier: "coolmac.sustained.hightemp.\(culprit.pid)",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            logger.notice("已发送满载高温告警通知 culprit=\(culprit.name, privacy: .public) pid=\(culprit.pid) temp=\(tempInt)°C")
        } catch {
            logger.error("发送本地通知失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let pidNumber = response.notification.request.content.userInfo[Self.culpritPIDKey] as? Int
        let pid: Int32? = pidNumber.map { Int32($0) }
        await MainActor.run { [weak self] in
            self?.onNotificationTapped?(pid)
        }
    }
}
