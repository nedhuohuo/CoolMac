import Foundation

/// 自定义曲线校验与钳制单点真相（对齐规格 3.3 & UI 规范 7）
public enum FanCurveValidator {
    public static let minPointCount = 2
    public static let maxPointCount = 5
    public static let minTempC = 30.0
    /// 95°C 及以上为不可编辑硬安全保护区
    public static let maxTempC = 94.0
    public static let minTempStepC = 3.0
    public static let minFanPercent = 0.0
    public static let maxFanPercent = 100.0
    /// ≥90°C 节点强制最低 80% 转速，与 95°C 100% 硬保护衔接
    public static let highTempFloorTempC = 90.0
    public static let highTempFloorPercent = 80.0

    public enum ValidationError: Error, Equatable, Sendable {
        case pointCountOutOfRange(Int)
        case nonFiniteValue(index: Int)
        case temperatureOutOfRange(index: Int, tempC: Double)
        case fanPercentOutOfRange(index: Int, percent: Double)
        case temperatureSpacingTooSmall(index: Int, deltaC: Double)
        case fanPercentDecreasing(index: Int)
        case highTempFloorViolated(index: Int, tempC: Double, percent: Double)
    }

    /// 严格校验整条曲线，返回全部违规项（空数组即合法）
    public static func validate(_ points: [CurvePoint]) -> [ValidationError] {
        var errors: [ValidationError] = []
        if points.count < minPointCount || points.count > maxPointCount {
            errors.append(.pointCountOutOfRange(points.count))
        }

        for index in points.indices {
            let point = points[index]
            if !point.tempC.isFinite || !point.fanPercent.isFinite {
                errors.append(.nonFiniteValue(index: index))
                continue
            }
            if point.tempC < minTempC || point.tempC > maxTempC {
                errors.append(.temperatureOutOfRange(index: index, tempC: point.tempC))
            }
            if point.fanPercent < minFanPercent || point.fanPercent > maxFanPercent {
                errors.append(.fanPercentOutOfRange(index: index, percent: point.fanPercent))
            }
            if point.tempC >= highTempFloorTempC && point.fanPercent < highTempFloorPercent {
                errors.append(.highTempFloorViolated(index: index, tempC: point.tempC, percent: point.fanPercent))
            }
            if index > 0 {
                let prev = points[index - 1]
                if prev.tempC.isFinite && prev.fanPercent.isFinite {
                    let deltaT = point.tempC - prev.tempC
                    if deltaT < minTempStepC {
                        errors.append(.temperatureSpacingTooSmall(index: index, deltaC: deltaT))
                    }
                    if point.fanPercent < prev.fanPercent {
                        errors.append(.fanPercentDecreasing(index: index))
                    }
                }
            }
        }
        return errors
    }

    public static func isValid(_ points: [CurvePoint]) -> Bool {
        validate(points).isEmpty
    }

    /// 实时编辑（拖拽或步进）单个节点时按相邻边界与 ≥90°C≥80% 规则钳制，输出保证合法
    public static func clampNode(at index: Int, proposed: CurvePoint, in points: [CurvePoint]) -> [CurvePoint] {
        guard points.indices.contains(index), proposed.tempC.isFinite, proposed.fanPercent.isFinite else {
            return points
        }

        var updated = points
        let lowerTemp = index > 0 ? updated[index - 1].tempC + minTempStepC : minTempC
        let upperTemp = index + 1 < updated.count ? updated[index + 1].tempC - minTempStepC : maxTempC
        guard lowerTemp <= upperTemp else { return points }

        let clampedTemp = min(max(proposed.tempC, lowerTemp), upperTemp)

        var lowerPercent = index > 0 ? updated[index - 1].fanPercent : minFanPercent
        let upperPercent = index + 1 < updated.count ? updated[index + 1].fanPercent : maxFanPercent
        if clampedTemp >= highTempFloorTempC {
            lowerPercent = max(lowerPercent, highTempFloorPercent)
        }

        // 若因高温下限抬高导致 lowerPercent > upperPercent，同步抬高后续节点满足非递减
        var clampedPercent = min(max(proposed.fanPercent, lowerPercent), max(lowerPercent, upperPercent))
        clampedPercent = min(clampedPercent, maxFanPercent)
        updated[index] = CurvePoint(tempC: clampedTemp, fanPercent: clampedPercent)

        if index + 1 < updated.count {
            for next in (index + 1)..<updated.count {
                if updated[next].fanPercent < updated[next - 1].fanPercent {
                    updated[next].fanPercent = updated[next - 1].fanPercent
                }
            }
        }
        return updated
    }

    /// 能否在当前曲线中插入新节点（节点数 < 5 且存在 ≥6°C 间隔段）
    public static func canAddPoint(to points: [CurvePoint]) -> Bool {
        insertPoint(into: points) != nil
    }

    /// 在温度间隔最大的区间中点插入新节点，自动满足 ≥3°C 间距与 ≥90°C≥80% 约束
    public static func insertPoint(into points: [CurvePoint]) -> [CurvePoint]? {
        guard points.count >= minPointCount, points.count < maxPointCount else { return nil }

        var bestGapIndex: Int?
        var bestGap = 0.0
        for i in 0..<(points.count - 1) {
            let gap = points[i + 1].tempC - points[i].tempC
            if gap >= minTempStepC * 2.0 && gap > bestGap {
                bestGap = gap
                bestGapIndex = i
            }
        }
        guard let idx = bestGapIndex else { return nil }

        let left = points[idx]
        let right = points[idx + 1]
        let midTemp = ((left.tempC + right.tempC) / 2.0).rounded()
        var midPercent = ((left.fanPercent + right.fanPercent) / 2.0).rounded()
        if midTemp >= highTempFloorTempC {
            midPercent = max(midPercent, highTempFloorPercent)
        }
        midPercent = min(max(midPercent, left.fanPercent), right.fanPercent)

        var nextPoints = points
        nextPoints.insert(CurvePoint(tempC: midTemp, fanPercent: midPercent), at: idx + 1)
        return isValid(nextPoints) ? nextPoints : nil
    }

    /// 删除指定节点（至少保留 2 个节点）
    public static func removePoint(at index: Int, from points: [CurvePoint]) -> [CurvePoint]? {
        guard points.count > minPointCount, points.indices.contains(index) else { return nil }
        var nextPoints = points
        nextPoints.remove(at: index)
        return isValid(nextPoints) ? nextPoints : nil
    }

    /// 分段线性插值（低于首点取首点转速，高于末点取末点转速）
    public static func interpolate(tempC: Double, curve: [CurvePoint]) -> Double {
        guard let first = curve.first, let last = curve.last else { return 0.0 }
        if tempC <= first.tempC {
            return min(max(first.fanPercent, minFanPercent), maxFanPercent)
        }
        if tempC >= last.tempC {
            return min(max(last.fanPercent, minFanPercent), maxFanPercent)
        }

        for i in 0..<(curve.count - 1) {
            let p0 = curve[i]
            let p1 = curve[i + 1]
            if tempC >= p0.tempC && tempC <= p1.tempC {
                let span = p1.tempC - p0.tempC
                guard span > 0 else { return p1.fanPercent }
                let t = (tempC - p0.tempC) / span
                let raw = p0.fanPercent + (p1.fanPercent - p0.fanPercent) * t
                return min(max(raw, minFanPercent), maxFanPercent)
            }
        }
        return min(max(last.fanPercent, minFanPercent), maxFanPercent)
    }
}
