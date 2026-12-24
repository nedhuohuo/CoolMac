import Foundation

/// 温控引擎向执行层发出的动作指令
public enum FanControlCommand: Equatable, Sendable {
    case restoreAuto
    case applyPercent(Double)
}

/// 单次采样周期温控评估结果
public struct FanControlOutput: Equatable, Sendable {
    public let command: FanControlCommand
    /// 仅当电池曲线要求比主曲线更高的转速时返回。
    public let batteryFloorPercent: Double?
    public let smoothedTempC: Double?
    public let latchedTempC: Double?
    public let sensorErrorActive: Bool
    public let safetyOverrideActive: Bool

    public init(
        command: FanControlCommand,
        smoothedTempC: Double?,
        latchedTempC: Double?,
        sensorErrorActive: Bool,
        safetyOverrideActive: Bool,
        batteryFloorPercent: Double? = nil
    ) {
        self.command = command
        self.batteryFloorPercent = batteryFloorPercent
        self.smoothedTempC = smoothedTempC
        self.latchedTempC = latchedTempC
        self.sensorErrorActive = sensorErrorActive
        self.safetyOverrideActive = safetyOverrideActive
    }
}

/// 温控核心状态机（唯一真源：默认 3s 可配平滑窗 + 3°C迟滞 + 8%/周期平滑降速 + 连续3次异常降级 + 95°C持续5s硬保护）
public struct FanControlEngine: Sendable {
    public static let validTemperatureRange = 5.0...125.0
    public static let consecutiveFailuresThreshold = 3
    public static let safetyTriggerTempC = 95.0
    public static let safetyTriggerDurationSec = 5.0
    public static let safetyReleaseTempC = 85.0
    /// 降速平滑步进上限：每 2s 周期最多下调 8%
    public static let maxRampDownStepPercent = 8.0

    private struct TempSample: Sendable {
        let timestamp: TimeInterval
        let tempC: Double
    }

    private var tempWindow: [TempSample] = []
    private var latchedTempC: Double?
    private var lastOutputPercent: Double?
    private var activeControlSensorId: String?
    private var consecutiveSensorFailures = 0
    private var over95Since: TimeInterval?

    public private(set) var sensorErrorActive = false
    public private(set) var safetyOverrideActive = false

    public init() {}

    /// 休眠唤醒时清空旧滑窗、迟滞锁存与异常计数，避免唤醒瞬时跳变或误保护
    public mutating func resetForSleepWake() {
        tempWindow.removeAll()
        latchedTempC = nil
        lastOutputPercent = nil
        activeControlSensorId = nil
        consecutiveSensorFailures = 0
        over95Since = nil
        sensorErrorActive = false
        safetyOverrideActive = false
    }

    /// 推进一个采样周期
    /// - Parameters:
    ///   - now: 单调递增时间戳（秒）
    ///   - coreTempC: SoC 核心峰值温度（始终用于 95°C 硬保护，以及默认传感器与非曲线模式的温度输入）
    ///   - controlTempC: 静音/均衡模式选用自定义传感器时的实时温度（未启用自定义传感器时忽略，缺失时不回退 coreTempC）
    ///   - batteryTempC: 电池包温度，缺失时仅使用原曲线
    ///   - profile: 当前温控配置
    public mutating func step(
        now: TimeInterval,
        coreTempC: Double?,
        controlTempC: Double? = nil,
        batteryTempC: Double? = nil,
        profile: FanProfile
    ) -> FanControlOutput {
        // 1. 最高优先级：始终监测 SoC 核心温度的 95°C 硬安全保护
        updateSafetyOverride(now: now, coreTempC: coreTempC)

        // 2. 仅静音/均衡模式支持自定义传感器；切换传感器时清滑窗、锁存与异常计数，但保留 95°C 硬保护状态
        let usesCurveMode = profile.mode == .silent || profile.mode == .balanced
        let batteryFloor = validateSample(batteryTempC).map {
            FanCurveValidator.interpolate(tempC: $0, curve: PresetCurves.batteryFloor)
        } ?? 0
        let targetSensorId = usesCurveMode ? profile.sensorId : PresetCurves.defaultSensorId
        if let active = activeControlSensorId, active != targetSensorId {
            tempWindow.removeAll()
            latchedTempC = nil
            consecutiveSensorFailures = 0
            sensorErrorActive = false
        }
        activeControlSensorId = targetSensorId

        // 3. 严格按模式与传感器配置选择温度输入：静音/均衡选用自定义传感器时严格取 controlTempC，不做静默回退
        let inputTempC: Double?
        if usesCurveMode && profile.sensorId != PresetCurves.defaultSensorId {
            inputTempC = controlTempC
        } else {
            inputTempC = coreTempC
        }

        guard let validTempC = validateSample(inputTempC) else {
            // 单次非法/缺失读数直接丢弃，不喂给平滑器
            consecutiveSensorFailures += 1
            if consecutiveSensorFailures >= Self.consecutiveFailuresThreshold {
                sensorErrorActive = true
            }

            if safetyOverrideActive {
                lastOutputPercent = 100.0
                return makeOutput(command: .applyPercent(100.0), smoothedTempC: currentSmoothedTemp())
            }
            // 极速散热不依赖温度插值且满速即最安全散热态，仍如实向外暴露 sensorErrorActive
            if profile.mode == .fullSpeed {
                lastOutputPercent = 100.0
                return makeOutput(command: .applyPercent(100.0), smoothedTempC: currentSmoothedTemp())
            }
            if sensorErrorActive {
                lastOutputPercent = nil
                return makeOutput(command: .restoreAuto, smoothedTempC: nil)
            }
            // 第 1~2 次异常维持前值输出；若无前值或当前为自动模式则安全归还自动
            if profile.mode == .auto {
                lastOutputPercent = nil
                return makeOutput(command: .restoreAuto, smoothedTempC: currentSmoothedTemp())
            }
            if let prev = lastOutputPercent {
                // 短暂丢失主传感器时仍允许电池升温提速。
                return applyCurveTarget(prev, batteryFloor: batteryFloor, smoothedTempC: currentSmoothedTemp())
            }
            return makeOutput(command: .restoreAuto, smoothedTempC: currentSmoothedTemp())
        }

        // 恢复 1 次有效采样即立即解除传感器异常降级
        consecutiveSensorFailures = 0
        sensorErrorActive = false

        // 4. 可配滑动平均温度窗（默认 3s；极速模式下也持续刷新，避免切回曲线模式时拿到陈旧温度）
        let windowSec = max(profile.smoothingWindowSec, 0.0)
        tempWindow.append(TempSample(timestamp: now, tempC: validTempC))
        let cutoff = now - windowSec
        tempWindow.removeAll { $0.timestamp < cutoff }
        let smoothed = tempWindow.reduce(0.0) { $0 + $1.tempC } / Double(tempWindow.count)

        // 5. 3°C 降速迟滞带（升温即时跟随，降温需低于锁存温 3°C 后回落）
        let hysteresis = max(profile.hysteresisDeltaC, 0.0)
        let latched: Double
        if let existing = latchedTempC {
            if smoothed > existing {
                latched = smoothed
            } else if smoothed < existing - hysteresis {
                latched = smoothed + hysteresis
            } else {
                latched = existing
            }
        } else {
            latched = smoothed
        }
        latchedTempC = latched

        // 6. 若 95°C 硬保护已激活，强制 100% 覆盖全部模式
        if safetyOverrideActive {
            lastOutputPercent = 100.0
            return makeOutput(command: .applyPercent(100.0), smoothedTempC: smoothed)
        }

        // 7. 系统自动模式立即释放手动接管
        if profile.mode == .auto {
            lastOutputPercent = nil
            return makeOutput(command: .restoreAuto, smoothedTempC: smoothed)
        }

        // 8. 极速散热直接恒定 100% 满速（绕过曲线插值与平滑限幅；切回曲线模式时从 100% 平滑降速）
        if profile.mode == .fullSpeed {
            lastOutputPercent = 100.0
            return makeOutput(command: .applyPercent(100.0), smoothedTempC: smoothed)
        }

        // 9. 非法曲线严禁静默回退预设曲线，直接安全降级交还系统自动控制
        guard let curve = resolveCurve(for: profile) else {
            lastOutputPercent = nil
            return makeOutput(command: .restoreAuto, smoothedTempC: smoothed)
        }

        // 10. 分段线性插值 + 平滑降速限幅（升速直接跟随，降速每周期最多下调 8%）
        let target = FanCurveValidator.interpolate(tempC: latched, curve: curve)
        return applyCurveTarget(target, batteryFloor: batteryFloor, smoothedTempC: smoothed)
    }

    private mutating func applyCurveTarget(
        _ target: Double, batteryFloor: Double, smoothedTempC: Double?
    ) -> FanControlOutput {
        let rawTarget = max(target, batteryFloor)
        let finalTarget: Double
        if let prev = lastOutputPercent, rawTarget < prev {
            finalTarget = max(rawTarget, prev - Self.maxRampDownStepPercent)
        } else {
            finalTarget = rawTarget
        }
        lastOutputPercent = finalTarget
        return makeOutput(
            command: .applyPercent(finalTarget),
            smoothedTempC: smoothedTempC,
            batteryFloorPercent: batteryFloor > target ? batteryFloor : nil
        )
    }

    private mutating func updateSafetyOverride(now: TimeInterval, coreTempC: Double?) {
        guard let validCore = validateSample(coreTempC) else {
            // 未触发保护时遇坏帧清零计时起点；已触发保护时不擅自解除
            if !safetyOverrideActive {
                over95Since = nil
            }
            return
        }

        if validCore >= Self.safetyTriggerTempC {
            if over95Since == nil {
                over95Since = now
            }
            if let since = over95Since, now - since >= Self.safetyTriggerDurationSec {
                safetyOverrideActive = true
            }
        } else {
            over95Since = nil
            if safetyOverrideActive && validCore < Self.safetyReleaseTempC {
                safetyOverrideActive = false
            }
        }
    }

    private func validateSample(_ tempC: Double?) -> Double? {
        guard let tempC, tempC.isFinite, Self.validTemperatureRange.contains(tempC) else {
            return nil
        }
        return tempC
    }

    private func currentSmoothedTemp() -> Double? {
        guard !tempWindow.isEmpty else { return nil }
        return tempWindow.reduce(0.0) { $0 + $1.tempC } / Double(tempWindow.count)
    }

    private func resolveCurve(for profile: FanProfile) -> [CurvePoint]? {
        switch profile.mode {
        case .auto, .fullSpeed:
            return nil
        case .silent:
            return FanCurveValidator.isValid(profile.silentCurve) ? profile.silentCurve : nil
        case .balanced:
            return FanCurveValidator.isValid(profile.balancedCurve) ? profile.balancedCurve : nil
        }
    }

    private func makeOutput(
        command: FanControlCommand, smoothedTempC: Double?, batteryFloorPercent: Double? = nil
    ) -> FanControlOutput {
        FanControlOutput(
            command: command,
            smoothedTempC: smoothedTempC,
            latchedTempC: latchedTempC,
            sensorErrorActive: sensorErrorActive,
            safetyOverrideActive: safetyOverrideActive,
            batteryFloorPercent: batteryFloorPercent
        )
    }
}
