import Foundation

/// 温控模式（主面板 3 档 + 后台系统自动接管）
public enum FanMode: String, Codable, CaseIterable, Sendable {
    case auto
    case silent
    case balanced
    case fullSpeed

    /// 主面板分段切换条展示的 3 档可控模式
    public static let mainPanelModes: [FanMode] = [.silent, .balanced, .fullSpeed]

    public var displayName: String {
        switch self {
        case .auto: return "系统自动"
        case .silent: return "日常静音"
        case .balanced: return "均衡散热"
        case .fullSpeed: return "极速散热"
        }
    }
}

/// 支持在设置中编辑温控曲线的模式（编译期约束合法编辑目标）
public enum EditableFanMode: String, CaseIterable, Equatable, Sendable {
    case silent
    case balanced

    public var fanMode: FanMode {
        switch self {
        case .silent: return .silent
        case .balanced: return .balanced
        }
    }
}

/// 温控曲线节点：温度(°C) → 目标转速百分比(0~100)
public struct CurvePoint: Codable, Equatable, Sendable {
    public var tempC: Double
    public var fanPercent: Double

    public init(tempC: Double, fanPercent: Double) {
        self.tempC = tempC
        self.fanPercent = fanPercent
    }
}

/// 预设默认曲线（统一分段线性插值真源）
public enum PresetCurves {
    public static let defaultSensorId = "soc_peak"

    /// 电池温度单独计算转速下限，不参与主传感器平滑或 SoC 硬保护。
    public static let batteryFloor = [
        CurvePoint(tempC: 35, fanPercent: 0),
        CurvePoint(tempC: 38, fanPercent: 50),
        CurvePoint(tempC: 40, fanPercent: 75),
        CurvePoint(tempC: 43, fanPercent: 100)
    ]

    public static let silent: [CurvePoint] = [
        CurvePoint(tempC: 45, fanPercent: 15),
        CurvePoint(tempC: 60, fanPercent: 40),
        CurvePoint(tempC: 75, fanPercent: 75),
        CurvePoint(tempC: 85, fanPercent: 100)
    ]

    public static let balanced: [CurvePoint] = [
        CurvePoint(tempC: 40, fanPercent: 20),
        CurvePoint(tempC: 55, fanPercent: 50),
        CurvePoint(tempC: 68, fanPercent: 80),
        CurvePoint(tempC: 78, fanPercent: 100)
    ]

    public static func defaultCurve(for mode: EditableFanMode) -> [CurvePoint] {
        switch mode {
        case .silent: return silent
        case .balanced: return balanced
        }
    }
}

/// 温控配置（本地持久化）
public struct FanProfile: Codable, Equatable, Sendable {
    public var mode: FanMode
    public var sensorId: String
    public var silentCurve: [CurvePoint]
    public var balancedCurve: [CurvePoint]
    public var hysteresisDeltaC: Double
    public var smoothingWindowSec: Double

    public init(
        mode: FanMode = .balanced,
        sensorId: String = PresetCurves.defaultSensorId,
        silentCurve: [CurvePoint] = PresetCurves.silent,
        balancedCurve: [CurvePoint] = PresetCurves.balanced,
        hysteresisDeltaC: Double = 3.0,
        smoothingWindowSec: Double = 3.0
    ) {
        self.mode = mode
        self.sensorId = sensorId
        self.silentCurve = silentCurve
        self.balancedCurve = balancedCurve
        self.hysteresisDeltaC = hysteresisDeltaC
        self.smoothingWindowSec = smoothingWindowSec
    }

    public func curve(for mode: EditableFanMode) -> [CurvePoint] {
        switch mode {
        case .silent: return silentCurve
        case .balanced: return balancedCurve
        }
    }

    public mutating func setCurve(_ points: [CurvePoint], for mode: EditableFanMode) {
        switch mode {
        case .silent:
            silentCurve = points
        case .balanced:
            balancedCurve = points
        }
    }
}
