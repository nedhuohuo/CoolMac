import Testing
@testable import CoolMacCore

@Suite("FanControlEngine 温控算法与安全边界")
struct FanControlEngineTests {
    @Test("基础常量与自动模式返回 restoreAuto")
    func autoModeRestoresAuto() {
        #expect(HelperConstants.machServiceName == "com.coolmac.helper")
        #expect(HelperConstants.heartbeatIntervalSeconds == 2.0)
        #expect(HelperConstants.heartbeatTimeoutSeconds == 10.0)

        var engine = FanControlEngine()
        let autoProfile = FanProfile(mode: .auto)
        let out = engine.step(now: 0, coreTempC: 65, profile: autoProfile)
        #expect(out.command == .restoreAuto)
        #expect(!out.safetyOverrideActive)
        #expect(!out.sensorErrorActive)
    }

    @Test("3 秒滑动平均与 3°C 降速迟滞带防抽风")
    func smoothingAndHysteresisPreventOscillation() {
        var engine = FanControlEngine()
        let profile = FanProfile(mode: .balanced, hysteresisDeltaC: 3.0, smoothingWindowSec: 3.0)
        // balanced: (40°C->20%, 55°C->50%, 68°C->80%, 78°C->100%)

        // t=0: 70°C -> smoothed=70, latched=70, target=80+(70-68)/10*20 = 84%
        let out0 = engine.step(now: 0, coreTempC: 70, profile: profile)
        #expect(out0.latchedTempC == 70)
        guard case .applyPercent(let p0) = out0.command else {
            Issue.record("预期 applyPercent")
            return
        }
        #expect(abs(p0 - 84.0) < 0.01)

        // t=2, t=4: 降温 2°C 到 68°C（仍在 3°C 迟滞带内，latched 应保持 70°C 不降速）
        _ = engine.step(now: 2, coreTempC: 68, profile: profile)
        let out4 = engine.step(now: 4, coreTempC: 68, profile: profile)
        #expect(out4.latchedTempC == 70)
        #expect(out4.command == .applyPercent(p0))

        // 持续低温 60°C 超过 3s 窗口：smoothed 降至 60°C，低于 70-3=67°C，latched 回落至 60+3=63°C
        _ = engine.step(now: 6, coreTempC: 60, profile: profile)
        let out8 = engine.step(now: 8, coreTempC: 60, profile: profile)
        #expect(out8.smoothedTempC == 60)
        #expect(out8.latchedTempC == 63)
        // 验证平滑降速限幅（每周期最多下调 8%），不会瞬间跌穿目标值 68.46%
        guard case .applyPercent(let p8) = out8.command else {
            Issue.record("预期 applyPercent")
            return
        }
        let targetAt63 = FanCurveValidator.interpolate(tempC: 63, curve: PresetCurves.balanced)
        #expect(p8 < p0)
        #expect(p8 > targetAt63)
    }

    @Test("95°C 持续 5 秒硬保护强制 100%，降至 <85°C 才解除")
    func safetyOverride95CTriggersAndReleases() {
        var engine = FanControlEngine()
        // 即使处于 auto 模式，95°C 硬保护也必须生效
        let profile = FanProfile(mode: .auto)

        // t=0..4 尚未满 5s，不触发
        let out0 = engine.step(now: 0, coreTempC: 95, profile: profile)
        let out4 = engine.step(now: 4, coreTempC: 96, profile: profile)
        #expect(!out0.safetyOverrideActive)
        #expect(!out4.safetyOverrideActive)

        // t=5 满 5s，强制 100%
        let out5 = engine.step(now: 5, coreTempC: 95, profile: profile)
        #expect(out5.safetyOverrideActive)
        #expect(out5.command == .applyPercent(100))

        // 降至 86°C（仍 >= 85°C），维持保护不提前解除
        let out7 = engine.step(now: 7, coreTempC: 86, profile: profile)
        #expect(out7.safetyOverrideActive)
        #expect(out7.command == .applyPercent(100))

        // 降至 84.9°C（< 85°C），解除保护恢复 auto
        let out9 = engine.step(now: 9, coreTempC: 84.9, profile: profile)
        #expect(!out9.safetyOverrideActive)
        #expect(out9.command == .restoreAuto)

        // 95°C 计时中途遇单次坏帧（nil）必须清零 over95Since，重新持续满 5s 才触发
        _ = engine.step(now: 20, coreTempC: 96, profile: profile)
        _ = engine.step(now: 23, coreTempC: nil, profile: profile)
        let afterBadFrame = engine.step(now: 26, coreTempC: 96, profile: profile)
        #expect(!afterBadFrame.safetyOverrideActive)
        let fullFiveSecAfterReset = engine.step(now: 31, coreTempC: 96, profile: profile)
        #expect(fullFiveSecAfterReset.safetyOverrideActive)
        #expect(fullFiveSecAfterReset.command == .applyPercent(100))
    }

    @Test("传感器连续 3 次异常降级自动控制，恢复 1 次有效采样自动接管")
    func sensorConsecutiveFailuresDegradeAndRecover() {
        var engine = FanControlEngine()
        let profile = FanProfile(mode: .balanced)

        let baseline = engine.step(now: 0, coreTempC: 70, profile: profile)
        guard case .applyPercent(let baselinePct) = baseline.command else {
            Issue.record("预期初始 applyPercent")
            return
        }

        // 第 1、2 次非法读数（nil 与 200°C 极值）丢弃，维持原输出且不报异常
        let fail1 = engine.step(now: 2, coreTempC: nil, profile: profile)
        let fail2 = engine.step(now: 4, coreTempC: 200, profile: profile)
        #expect(!fail1.sensorErrorActive)
        #expect(!fail2.sensorErrorActive)
        #expect(fail2.command == .applyPercent(baselinePct))

        // 第 3 次连续失败（6s）：触发 sensorErrorActive 并交还自动控制
        let fail3 = engine.step(now: 6, coreTempC: .nan, profile: profile)
        #expect(fail3.sensorErrorActive)
        #expect(fail3.command == .restoreAuto)

        // 恢复 1 次有效采样即解除异常并重新接管
        let recovered = engine.step(now: 8, coreTempC: 70, profile: profile)
        #expect(!recovered.sensorErrorActive)
        if case .applyPercent(let pct) = recovered.command {
            #expect(pct > 0)
        } else {
            Issue.record("恢复有效采样后应重新下发 applyPercent")
        }
    }

    @Test("休眠唤醒重置清除旧滑窗与锁存状态")
    func sleepWakeResetClearsState() {
        var engine = FanControlEngine()
        let profile = FanProfile(mode: .balanced)

        _ = engine.step(now: 0, coreTempC: 80, profile: profile)
        engine.resetForSleepWake()

        // 唤醒后低温 40°C 不受休眠前 80°C 迟滞锁存影响（新版 balanced 40°C -> 20%）
        let woke = engine.step(now: 100, coreTempC: 40, profile: profile)
        #expect(woke.latchedTempC == 40)
        #expect(woke.command == .applyPercent(20))
    }

    @Test("极速散热立即满速 100%，切回均衡散热受 8%/周期平滑降速保护")
    func fullSpeedOutputs100ImmediatelyAndRampsDownWhenSwitchingBack() {
        var engine = FanControlEngine()
        let fullSpeed = FanProfile(mode: .fullSpeed)
        let balanced = FanProfile(mode: .balanced)

        // 极速散热绕过曲线与平滑，低温下也立即输出 100% 且持续刷新温窗与锁存
        let out0 = engine.step(now: 0, coreTempC: 45, profile: fullSpeed)
        #expect(out0.command == .applyPercent(100))
        #expect(out0.latchedTempC == 45)

        // 切回 balanced（45°C 对应 30%），受每周期最多降 8% 限幅，不骤降
        let out2 = engine.step(now: 2, coreTempC: 45, profile: balanced)
        #expect(out2.command == .applyPercent(92))

        let out4 = engine.step(now: 4, coreTempC: 45, profile: balanced)
        #expect(out4.command == .applyPercent(84))
    }

    @Test("极速散热下连续 3 次传感器异常仍保持 100% 且如实暴露 sensorErrorActive")
    func fullSpeedMaintains100UnderSensorFailuresWhileExposingError() {
        var engine = FanControlEngine()
        let fullSpeed = FanProfile(mode: .fullSpeed)

        let f1 = engine.step(now: 0, coreTempC: nil, profile: fullSpeed)
        let f2 = engine.step(now: 2, coreTempC: .nan, profile: fullSpeed)
        let f3 = engine.step(now: 4, coreTempC: 200, profile: fullSpeed)

        #expect(f1.command == .applyPercent(100) && !f1.sensorErrorActive)
        #expect(f2.command == .applyPercent(100) && !f2.sensorErrorActive)
        #expect(f3.command == .applyPercent(100) && f3.sensorErrorActive)
    }

    @Test("日常静音与均衡散热均按各自持久化曲线插值生效")
    func silentAndBalancedUsePersistedCurves() {
        let customSilent = [
            CurvePoint(tempC: 40, fanPercent: 10),
            CurvePoint(tempC: 80, fanPercent: 90)
        ]
        let customBalanced = [
            CurvePoint(tempC: 40, fanPercent: 30),
            CurvePoint(tempC: 80, fanPercent: 95)
        ]

        var silentEngine = FanControlEngine()
        let silentProfile = FanProfile(mode: .silent, silentCurve: customSilent, balancedCurve: customBalanced)
        let silentOut = silentEngine.step(now: 0, coreTempC: 60, profile: silentProfile)
        #expect(silentOut.command == .applyPercent(50))

        var balancedEngine = FanControlEngine()
        let balancedProfile = FanProfile(mode: .balanced, silentCurve: customSilent, balancedCurve: customBalanced)
        let balancedOut = balancedEngine.step(now: 0, coreTempC: 60, profile: balancedProfile)
        #expect(balancedOut.command == .applyPercent(62.5))
    }

    @Test("静音/均衡选用独立传感器时严格用 controlTempC、缺失不回退 coreTempC，95°C 硬保护仍触发")
    func customSensorFailureDoesNotFallbackWhileCoreSafetyStillProtects() {
        for mode in [FanMode.silent, FanMode.balanced] {
            var engine = FanControlEngine()
            let profile = FanProfile(mode: mode, sensorId: "hid:PMU tdev1#1")

            // 有效读数严格取 controlTempC=55°C，忽略 coreTempC=80°C
            let validOut = engine.step(now: 0, coreTempC: 80, controlTempC: 55, profile: profile)
            #expect(validOut.smoothedTempC == 55)

            // 连续 3 次自定义传感器缺失（coreTempC 正常 60°C）-> 触发传感器异常降级，严禁回退 coreTempC
            _ = engine.step(now: 2, coreTempC: 60, controlTempC: nil, profile: profile)
            _ = engine.step(now: 4, coreTempC: 60, controlTempC: nil, profile: profile)
            let fail3 = engine.step(now: 6, coreTempC: 60, controlTempC: nil, profile: profile)
            #expect(fail3.sensorErrorActive)
            #expect(fail3.command == .restoreAuto)

            // 若此时核心温度持续 ≥95°C 达 5s，95°C 硬保护仍优先拉满 100%
            _ = engine.step(now: 8, coreTempC: 96, controlTempC: nil, profile: profile)
            let hot = engine.step(now: 13, coreTempC: 96, controlTempC: nil, profile: profile)
            #expect(hot.safetyOverrideActive)
            #expect(hot.command == .applyPercent(100))
        }
    }

    @Test("切换自定义传感器清空旧温窗/锁存/失败计数，但保留 95°C 硬保护状态")
    func switchingCustomSensorClearsWindowAndPreservesSafetyOverride() {
        var engine = FanControlEngine()
        let sensorA = FanProfile(mode: .balanced, sensorId: "hid:PMU tdev1#1")
        let sensorB = FanProfile(mode: .balanced, sensorId: "hid:PMU tdev2#1")

        // 在传感器 A 上锁存 80°C，同时触发核心 95°C 保护
        _ = engine.step(now: 0, coreTempC: 96, controlTempC: 80, profile: sensorA)
        let triggered = engine.step(now: 5, coreTempC: 96, controlTempC: 80, profile: sensorA)
        #expect(triggered.safetyOverrideActive)
        #expect(triggered.latchedTempC == 80)

        // 切换到传感器 B（温度仅 45°C），但核心仍为 90°C（未 <85°C）
        let switchedHot = engine.step(now: 7, coreTempC: 90, controlTempC: 45, profile: sensorB)
        #expect(switchedHot.latchedTempC == 45) // 旧 80°C 锁存已清空
        #expect(switchedHot.safetyOverrideActive) // 95°C 硬保护保留
        #expect(switchedHot.command == .applyPercent(100))

        // 传感器 B 连续失败 2 次后切回传感器 A，失败计数清零不误报异常
        _ = engine.step(now: 9, coreTempC: 70, controlTempC: nil, profile: sensorB)
        _ = engine.step(now: 11, coreTempC: 70, controlTempC: nil, profile: sensorB)
        let switchedBack = engine.step(now: 13, coreTempC: 70, controlTempC: nil, profile: sensorA)
        #expect(!switchedBack.sensorErrorActive) // 切换后重计为第 1 次失败
    }

    @Test("默认传感器与非曲线模式严格使用 coreTempC，忽略 controlTempC")
    func defaultSensorAndNonCurveModesIgnoreControlTemp() {
        var engine = FanControlEngine()
        let balancedDefault = FanProfile(mode: .balanced, sensorId: PresetCurves.defaultSensorId)

        // controlTempC 传入极端高温 92°C，默认传感器下必须仅使用 coreTempC=40°C（对应 20%）
        let out = engine.step(now: 0, coreTempC: 40, controlTempC: 92, profile: balancedDefault)
        #expect(out.smoothedTempC == 40)
        #expect(out.command == .applyPercent(20))

        // fullSpeed 即使 profile.sensorId 为自定义传感器也使用 coreTempC 刷新温窗
        var fullEngine = FanControlEngine()
        let fullProfile = FanProfile(mode: .fullSpeed, sensorId: "hid:PMU tdev1#1")
        let fullOut = fullEngine.step(now: 0, coreTempC: 52, controlTempC: 90, profile: fullProfile)
        #expect(fullOut.smoothedTempC == 52)
        #expect(fullOut.command == .applyPercent(100))
    }

    @Test("非法 silentCurve / balancedCurve 安全降级 restoreAuto，且首帧异常无前值时返回 restoreAuto")
    func invalidCurvesAndFirstFrameFailureDegradeToRestoreAuto() {
        // 仅 1 个节点的非法 silentCurve -> 必须安全降级 restoreAuto，禁止回退预设
        var silentEngine = FanControlEngine()
        let invalidSilentProfile = FanProfile(
            mode: .silent,
            silentCurve: [CurvePoint(tempC: 50, fanPercent: 30)]
        )
        let invalidSilentOut = silentEngine.step(now: 0, coreTempC: 70, profile: invalidSilentProfile)
        #expect(invalidSilentOut.command == .restoreAuto)

        // 转速递减的非法 balancedCurve -> 必须安全降级 restoreAuto，禁止回退预设
        var balancedEngine = FanControlEngine()
        let invalidBalancedProfile = FanProfile(
            mode: .balanced,
            balancedCurve: [
                CurvePoint(tempC: 45, fanPercent: 60),
                CurvePoint(tempC: 75, fanPercent: 40)
            ]
        )
        let invalidBalancedOut = balancedEngine.step(now: 0, coreTempC: 70, profile: invalidBalancedProfile)
        #expect(invalidBalancedOut.command == .restoreAuto)

        // 全新引擎第 1~2 次采样即缺失（无前值）-> 返回 restoreAuto 且未触发 sensorErrorActive
        var fresh = FanControlEngine()
        let balanced = FanProfile(mode: .balanced)
        let firstFail = fresh.step(now: 0, coreTempC: nil, profile: balanced)
        let secondFail = fresh.step(now: 2, coreTempC: nil, profile: balanced)
        #expect(!firstFail.sensorErrorActive && firstFail.command == .restoreAuto)
        #expect(!secondFail.sensorErrorActive && secondFail.command == .restoreAuto)
    }
}
