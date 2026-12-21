import Foundation

/// 满载高温告警评估结果
public struct AlertEvaluation: Equatable, Sendable {
    /// 本周期是否应发送一次系统通知（已过 10 分钟冷却）
    public let shouldSendNotification: Bool
    /// 当前持续满足告警条件的主因进程（用于展示 P2 顶部红条与通知内容）
    public let activeCulprit: ProcessMetric?
    /// 主因进程冷却键（优先 bundleId，否则进程名）
    public let culpritKey: String?

    public init(
        shouldSendNotification: Bool,
        activeCulprit: ProcessMetric?,
        culpritKey: String?
    ) {
        self.shouldSendNotification = shouldSendNotification
        self.activeCulprit = activeCulprit
        self.culpritKey = culpritKey
    }
}

/// 满载仍高温主动告警状态机（对齐 PRD 3.4 / 3.5 & 规格 3.4）
public struct AlertCoordinator: Sendable {
    public static let tempThresholdRange = 70.0...92.0
    public static let tempThresholdStep = 1.0
    public static let durationRange = 30.0...300.0
    public static let durationStep = 30.0

    private var sustainedSince: TimeInterval?
    private var lastNotifiedAtByCulprit: [String: TimeInterval] = [:]

    public init() {}

    /// 校验告警温度与持续时长是否在合法配置范围及步进内
    public static func isValidThresholds(tempC: Double, durationSec: Double) -> Bool {
        guard tempC.isFinite, durationSec.isFinite else { return false }
        guard tempThresholdRange.contains(tempC), durationRange.contains(durationSec) else { return false }
        let tempRemainder = (tempC - tempThresholdRange.lowerBound).truncatingRemainder(dividingBy: tempThresholdStep)
        let durRemainder = (durationSec - durationRange.lowerBound).truncatingRemainder(dividingBy: durationStep)
        return abs(tempRemainder) < 1e-6 && abs(durRemainder) < 1e-6
    }

    /// 钳制并按步进对齐温度阈值（70~92°C，步进 1°C）
    public static func clampTempThreshold(_ tempC: Double) -> Double {
        guard tempC.isFinite else { return 85.0 }
        let clamped = min(max(tempC, tempThresholdRange.lowerBound), tempThresholdRange.upperBound)
        return clamped.rounded()
    }

    /// 钳制并按步进对齐持续时长（30~300s，步进 30s）
    public static func clampDurationSec(_ durationSec: Double) -> Double {
        guard durationSec.isFinite else { return 120.0 }
        let clamped = min(max(durationSec, durationRange.lowerBound), durationRange.upperBound)
        let steps = ((clamped - durationRange.lowerBound) / durationStep).rounded()
        return durationRange.lowerBound + steps * durationStep
    }

    /// 休眠唤醒后清空持续高温计时器，避免唤醒瞬间误触发
    public mutating func resetForSleepWake() {
        sustainedSince = nil
    }

    /// 评估当前周期是否触发满载高温告警
    public mutating func evaluate(
        now: TimeInterval,
        coreTempC: Double?,
        fans: [FanMetric],
        topProcesses: [ProcessMetric],
        config: AlertAndWhitelistConfig
    ) -> AlertEvaluation {
        guard config.alertEnabled else {
            sustainedSince = nil
            return AlertEvaluation(shouldSendNotification: false, activeCulprit: nil, culpritKey: nil)
        }

        // 条件 ①：带风扇机型且最高风扇负载 ≥ 阈值（默认 90%）
        guard let maxFanLoad = fans.map(\.loadPercent).max(),
              maxFanLoad >= config.alertFanPercentThreshold
        else {
            sustainedSince = nil
            return AlertEvaluation(shouldSendNotification: false, activeCulprit: nil, culpritKey: nil)
        }

        // 条件 ②：核心温度 ≥ 告警阈值
        guard let coreTempC, coreTempC.isFinite, coreTempC >= config.alertTempThresholdC else {
            sustainedSince = nil
            return AlertEvaluation(shouldSendNotification: false, activeCulprit: nil, culpritKey: nil)
        }

        // 条件 ③：Top 5 中存在至少 1 个非系统保护、非白名单的普通进程
        guard let culprit = topProcesses.first(where: { !$0.isSystemProtected && !$0.isWhitelisted }) else {
            sustainedSince = nil
            return AlertEvaluation(shouldSendNotification: false, activeCulprit: nil, culpritKey: nil)
        }

        if sustainedSince == nil {
            sustainedSince = now
        }
        guard let since = sustainedSince, now - since >= config.alertDurationSec else {
            return AlertEvaluation(shouldSendNotification: false, activeCulprit: nil, culpritKey: nil)
        }

        let key = culprit.bundleId ?? culprit.name
        let shouldNotify: Bool
        if let lastTime = lastNotifiedAtByCulprit[key] {
            if now - lastTime >= config.alertCooldownSec {
                lastNotifiedAtByCulprit[key] = now
                shouldNotify = true
            } else {
                shouldNotify = false
            }
        } else {
            lastNotifiedAtByCulprit[key] = now
            shouldNotify = true
        }

        return AlertEvaluation(
            shouldSendNotification: shouldNotify,
            activeCulprit: culprit,
            culpritKey: key
        )
    }
}
