import Testing
@testable import CoolMacCore

@Suite("FanCurveValidator 曲线校验与插值")
struct FanCurveValidatorTests {
    @Test("预设曲线均合法且 defaultCurve 映射正确")
    func presetCurvesAreValid() {
        #expect(FanCurveValidator.isValid(PresetCurves.silent))
        #expect(FanCurveValidator.isValid(PresetCurves.balanced))
        #expect(PresetCurves.defaultCurve(for: .silent) == PresetCurves.silent)
        #expect(PresetCurves.defaultCurve(for: .balanced) == PresetCurves.balanced)
    }

    @Test("节点数量越界（<2 或 >5）被拒绝")
    func rejectsPointCountOutOfRange() {
        let tooFew = [CurvePoint(tempC: 50, fanPercent: 30)]
        #expect(FanCurveValidator.validate(tooFew).contains(.pointCountOutOfRange(1)))

        let tooMany = [
            CurvePoint(tempC: 40, fanPercent: 10),
            CurvePoint(tempC: 50, fanPercent: 25),
            CurvePoint(tempC: 60, fanPercent: 40),
            CurvePoint(tempC: 70, fanPercent: 60),
            CurvePoint(tempC: 80, fanPercent: 80),
            CurvePoint(tempC: 90, fanPercent: 95)
        ]
        #expect(FanCurveValidator.validate(tooMany).contains(.pointCountOutOfRange(6)))
    }

    @Test("温度范围、相邻 ΔT≥3°C、非递减转速与 ≥90°C≥80% 校验")
    func validatesAllConstraints() {
        // 温度低于 30°C 或高于 94°C（95°C 属不可编辑硬保护区）
        let outOfRange = [
            CurvePoint(tempC: 29, fanPercent: 10),
            CurvePoint(tempC: 95, fanPercent: 100)
        ]
        let rangeErrors = FanCurveValidator.validate(outOfRange)
        #expect(rangeErrors.contains(.temperatureOutOfRange(index: 0, tempC: 29)))
        #expect(rangeErrors.contains(.temperatureOutOfRange(index: 1, tempC: 95)))

        // 相邻温差 < 3°C
        let tooClose = [
            CurvePoint(tempC: 60, fanPercent: 20),
            CurvePoint(tempC: 62, fanPercent: 40)
        ]
        #expect(FanCurveValidator.validate(tooClose).contains(.temperatureSpacingTooSmall(index: 1, deltaC: 2)))

        // 转速递减
        let decreasing = [
            CurvePoint(tempC: 50, fanPercent: 50),
            CurvePoint(tempC: 70, fanPercent: 40)
        ]
        #expect(FanCurveValidator.validate(decreasing).contains(.fanPercentDecreasing(index: 1)))

        // ≥90°C 低于 80% 转速下限
        let unsafeHighTemp = [
            CurvePoint(tempC: 50, fanPercent: 20),
            CurvePoint(tempC: 90, fanPercent: 79)
        ]
        #expect(FanCurveValidator.validate(unsafeHighTemp).contains(.highTempFloorViolated(index: 1, tempC: 90, percent: 79)))

        // 90°C 恰好 80% 合法
        let exactBoundary = [
            CurvePoint(tempC: 50, fanPercent: 20),
            CurvePoint(tempC: 90, fanPercent: 80)
        ]
        #expect(FanCurveValidator.isValid(exactBoundary))
    }

    @Test("拖拽单节点钳制遵守相邻间距、非递减与 ≥90°C≥80%")
    func clampsDraggedNodeSafely() {
        let base = [
            CurvePoint(tempC: 45, fanPercent: 15),
            CurvePoint(tempC: 65, fanPercent: 45),
            CurvePoint(tempC: 80, fanPercent: 75),
            CurvePoint(tempC: 90, fanPercent: 90)
        ]

        // 把节点 1 拖过节点 2 温度并低于节点 0 转速
        let moved1 = FanCurveValidator.clampNode(at: 1, proposed: CurvePoint(tempC: 85, fanPercent: 5), in: base)
        #expect(moved1[1].tempC == 77) // 80 - 3
        #expect(moved1[1].fanPercent == 15) // >= prev(15)
        #expect(FanCurveValidator.isValid(moved1))

        // 把末节点（90°C）往下拖到 50%，应被锁定在 80%
        let movedLast = FanCurveValidator.clampNode(at: 3, proposed: CurvePoint(tempC: 92, fanPercent: 50), in: base)
        #expect(movedLast[3].tempC == 92)
        #expect(movedLast[3].fanPercent == 80)
        #expect(FanCurveValidator.isValid(movedLast))

        // 新版静音曲线拖拽同样满足边界约束
        let movedSilent = FanCurveValidator.clampNode(at: 1, proposed: CurvePoint(tempC: 80, fanPercent: 10), in: PresetCurves.silent)
        #expect(movedSilent[1].tempC == 72) // 75 - 3
        #expect(movedSilent[1].fanPercent == 15) // >= prev(15)
        #expect(FanCurveValidator.isValid(movedSilent))
    }

    @Test("增删节点与分段线性插值")
    func insertRemoveAndInterpolate() {
        let two = [CurvePoint(tempC: 50, fanPercent: 0), CurvePoint(tempC: 82, fanPercent: 100)]
        #expect(FanCurveValidator.removePoint(at: 0, from: two) == nil)
        let three = FanCurveValidator.insertPoint(into: two)
        #expect(three?.count == 3)
        #expect(three != nil && FanCurveValidator.isValid(three!))

        #expect(FanCurveValidator.interpolate(tempC: 40, curve: two) == 0)
        #expect(FanCurveValidator.interpolate(tempC: 66, curve: two) == 50)
        #expect(FanCurveValidator.interpolate(tempC: 95, curve: two) == 100)
    }
}
