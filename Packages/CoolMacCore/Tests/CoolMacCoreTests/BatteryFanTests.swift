import Testing
@testable import CoolMacCore

@Suite("电池与主温控曲线联动")
struct BatteryFanTests {
    @Test("电池转速下限按节点线性插值，主温度要求更高时不减速", arguments: [FanMode.silent, .balanced])
    func higherTarget(mode: FanMode) {
        let profile = FanProfile(mode: mode, smoothingWindowSec: 0)
        var engine = FanControlEngine()
        let base = mode == .silent ? 15.0 : 20.0
        for (index, pair) in [(35.0, base), (38, 50), (39, 62.5), (40, 75), (43, 100), (48, 100)].enumerated() {
            let out = engine.step(now: Double(index * 2), coreTempC: 40, batteryTempC: pair.0, profile: profile)
            #expect(out.command == .applyPercent(pair.1))
            #expect(out.batteryFloorPercent == (pair.1 > base ? pair.1 : nil))
            #expect(!out.safetyOverrideActive)
        }
        let hot = engine.step(now: 14, coreTempC: 90, batteryTempC: 38, profile: profile)
        #expect(hot.command == .applyPercent(100))
        #expect(hot.batteryFloorPercent == nil)
    }

    @Test("电池降温或掉线时平滑降速，唤醒不沿用旧读数")
    func coolingAndReset() {
        var engine = FanControlEngine()
        let profile = FanProfile(mode: .silent)
        _ = engine.step(now: 0, coreTempC: 40, batteryTempC: 43, profile: profile)
        let cool = engine.step(now: 2, coreTempC: 40, batteryTempC: 40, profile: profile)
        #expect(cool.command == .applyPercent(92))
        let lost = engine.step(now: 4, coreTempC: 40, batteryTempC: nil, profile: profile)
        #expect(lost.command == .applyPercent(84))
        #expect(lost.batteryFloorPercent == nil)
        _ = engine.step(now: 6, coreTempC: 40, batteryTempC: 43, profile: profile)
        engine.resetForSleepWake()
        for invalid in [Double.nan, .infinity, -1, 3040] {
            let out = engine.step(now: 8, coreTempC: 40, batteryTempC: invalid, profile: profile)
            #expect(out.command == .applyPercent(15))
            #expect(!out.sensorErrorActive)
        }
    }

    @Test("自定义传感器短暂掉线仍能提速，连续三次异常归还系统")
    func customSensorFailure() {
        var engine = FanControlEngine()
        let profile = FanProfile(mode: .balanced, sensorId: "custom")
        let first = engine.step(now: 0, coreTempC: 70, controlTempC: 40, batteryTempC: 38, profile: profile)
        #expect(first.command == .applyPercent(50))
        for time in [2.0, 4.0] {
            let out = engine.step(now: time, coreTempC: 70, batteryTempC: 43, profile: profile)
            #expect(out.command == .applyPercent(100))
        }
        let failed = engine.step(now: 6, coreTempC: 70, batteryTempC: 43, profile: profile)
        #expect(failed.command == .restoreAuto)
        #expect(failed.sensorErrorActive)
        #expect(failed.batteryFloorPercent == nil)
    }

    @Test("系统自动、极速、无效曲线和 SoC 硬保护均保持原优先级")
    func precedence() {
        var engine = FanControlEngine()
        let auto = FanProfile(mode: .auto)
        let full = FanProfile(mode: .fullSpeed)
        let invalid = FanProfile(mode: .silent, silentCurve: [])
        #expect(engine.step(now: 0, coreTempC: 50, batteryTempC: 44, profile: auto).command == .restoreAuto)
        #expect(engine.step(now: 2, coreTempC: 50, batteryTempC: 30, profile: full).command == .applyPercent(100))
        #expect(engine.step(now: 4, coreTempC: 50, batteryTempC: 44, profile: invalid).command == .restoreAuto)
        _ = engine.step(now: 6, coreTempC: 96, batteryTempC: 40, profile: auto)
        let forced = engine.step(now: 12, coreTempC: 96, batteryTempC: 30, profile: auto)
        #expect(forced.safetyOverrideActive)
        #expect(forced.command == .applyPercent(100))
        #expect(forced.batteryFloorPercent == nil)
    }
}
