import Testing
@testable import CoolMacCore

@Suite("AlertCoordinator 满载高温告警与 10 分钟冷却")
struct AlertCoordinatorTests {
    private let hotFans = [
        FanMetric(id: 0, name: "左风扇", currentRPM: 5500, minRPM: 1200, maxRPM: 5779),
        FanMetric(id: 1, name: "右风扇", currentRPM: 6000, minRPM: 1200, maxRPM: 6241)
    ]

    private func makeProcess(
        pid: Int32,
        name: String,
        bundleId: String? = nil,
        protected: Bool = false,
        whitelisted: Bool = false
    ) -> ProcessMetric {
        ProcessMetric(
            pid: pid,
            name: name,
            bundleId: bundleId,
            avgCpu60s: 160,
            liveCpu: 180,
            memoryBytes: 512 * 1_048_576,
            isSystemProtected: protected,
            isWhitelisted: whitelisted
        )
    }

    @Test("告警阈值校验与步进钳制（70~92°C 步进 1°C，30~300s 步进 30s）")
    func thresholdValidationAndClamping() {
        #expect(AlertCoordinator.isValidThresholds(tempC: 85, durationSec: 120))
        #expect(AlertCoordinator.isValidThresholds(tempC: 70, durationSec: 30))
        #expect(AlertCoordinator.isValidThresholds(tempC: 92, durationSec: 300))
        #expect(!AlertCoordinator.isValidThresholds(tempC: 69, durationSec: 120))
        #expect(!AlertCoordinator.isValidThresholds(tempC: 93, durationSec: 120))
        #expect(!AlertCoordinator.isValidThresholds(tempC: 85, durationSec: 45))

        #expect(AlertCoordinator.clampTempThreshold(60) == 70)
        #expect(AlertCoordinator.clampTempThreshold(95) == 92)
        #expect(AlertCoordinator.clampDurationSec(10) == 30)
        #expect(AlertCoordinator.clampDurationSec(76) == 90)
        #expect(AlertCoordinator.clampDurationSec(400) == 300)
    }

    @Test("满载 ≥90% + 高温持续达标触发告警，同一主因 10 分钟冷却防轰炸")
    func triggersAfterSustainedDurationAndRespectsCooldown() {
        var coordinator = AlertCoordinator()
        let config = AlertAndWhitelistConfig(
            alertEnabled: true,
            alertTempThresholdC: 85,
            alertDurationSec: 120,
            alertFanPercentThreshold: 90,
            alertCooldownSec: 600
        )
        let culprit = makeProcess(pid: 400, name: "Chrome Helper", bundleId: "com.google.Chrome.helper")

        // t=0 开始计持续时长，t=118 仍未满 120s
        let e0 = coordinator.evaluate(now: 0, coreTempC: 88, fans: hotFans, topProcesses: [culprit], config: config)
        let e118 = coordinator.evaluate(now: 118, coreTempC: 88, fans: hotFans, topProcesses: [culprit], config: config)
        #expect(!e0.shouldSendNotification && e0.activeCulprit == nil)
        #expect(!e118.shouldSendNotification && e118.activeCulprit == nil)

        // t=120 满 120s -> 触发首次通知
        let e120 = coordinator.evaluate(now: 120, coreTempC: 88, fans: hotFans, topProcesses: [culprit], config: config)
        #expect(e120.shouldSendNotification)
        #expect(e120.activeCulprit?.pid == 400)

        // t=300 仍在 600s 冷却期内 -> 保持 P2 横幅 activeCulprit，但不重复发通知
        let e300 = coordinator.evaluate(now: 300, coreTempC: 89, fans: hotFans, topProcesses: [culprit], config: config)
        #expect(!e300.shouldSendNotification)
        #expect(e300.activeCulprit?.pid == 400)

        // t=720 超过 600s 冷却期 -> 允许再次发送通知
        let e720 = coordinator.evaluate(now: 720, coreTempC: 89, fans: hotFans, topProcesses: [culprit], config: config)
        #expect(e720.shouldSendNotification)
    }

    @Test("白名单、系统保护进程、无风扇机型与休眠重置均不触发误告警")
    func suppressesAlertForWhitelistProtectedFanlessAndSleepWake() {
        var coordinator = AlertCoordinator()
        let config = AlertAndWhitelistConfig(alertTempThresholdC: 85, alertDurationSec: 30)

        let whitelisted = makeProcess(pid: 500, name: "Xcode", bundleId: "com.apple.dt.Xcode", whitelisted: true)
        let protected = makeProcess(pid: 100, name: "WindowServer", protected: true)

        // Top 5 全部是白名单或系统保护 -> 不告警
        _ = coordinator.evaluate(now: 0, coreTempC: 90, fans: hotFans, topProcesses: [whitelisted, protected], config: config)
        let onlySafe = coordinator.evaluate(now: 60, coreTempC: 90, fans: hotFans, topProcesses: [whitelisted, protected], config: config)
        #expect(!onlySafe.shouldSendNotification && onlySafe.activeCulprit == nil)

        // 无风扇机型（fans = []）-> 不告警
        let normal = makeProcess(pid: 600, name: "Runaway")
        _ = coordinator.evaluate(now: 100, coreTempC: 90, fans: [], topProcesses: [normal], config: config)
        let fanless = coordinator.evaluate(now: 160, coreTempC: 90, fans: [], topProcesses: [normal], config: config)
        #expect(!fanless.shouldSendNotification && fanless.activeCulprit == nil)

        // 休眠重置会清空持续计时器
        _ = coordinator.evaluate(now: 200, coreTempC: 90, fans: hotFans, topProcesses: [normal], config: config)
        coordinator.resetForSleepWake()
        let afterWake = coordinator.evaluate(now: 240, coreTempC: 90, fans: hotFans, topProcesses: [normal], config: config)
        #expect(!afterWake.shouldSendNotification && afterWake.activeCulprit == nil)
    }
}
