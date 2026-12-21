import Foundation

/// 可选温度传感器读数（id 区分多 PMU 下同名实例，绝不按 product 覆盖）
public struct SensorOption: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let temperatureC: Double
    public let isDieSensor: Bool

    public init(id: String, displayName: String, temperatureC: Double, isDieSensor: Bool) {
        self.id = id
        self.displayName = displayName
        self.temperatureC = temperatureC
        self.isDieSensor = isDieSensor
    }
}

/// 单个物理风扇实时指标
public struct FanMetric: Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let currentRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let targetRPM: Double?
    /// AppleSMC F{i}Md 模式值（0 = 自动，1 = 手动，3 = M3/M4 系统锁）
    public let mode: Int

    public init(
        id: Int,
        name: String,
        currentRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        targetRPM: Double? = nil,
        mode: Int = 0
    ) {
        self.id = id
        self.name = name
        self.currentRPM = currentRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.mode = mode
    }

    /// 映射至 0~100% 负载百分比
    public var loadPercent: Double {
        let span = maxRPM - minRPM
        guard span > 0 else { return 0 }
        let ratio = (currentRPM - minRPM) / span
        return min(max(ratio * 100.0, 0.0), 100.0)
    }
}

/// 原生内存压力等级（对齐 kern.memorystatus_vm_pressure_level）
public enum MemoryPressureLevel: String, Equatable, Sendable {
    case normal
    case warning
    case critical
}

/// 进程退出交互态
public enum TerminateState: Equatable, Sendable {
    case idle
    case terminating
    case timedOut
}

/// 进程唯一身份键（PID + 启动时间戳，防止 PID 复用串号与误杀）
public struct ProcessIdentity: Hashable, Sendable {
    public let pid: Int32
    public let startTimeSec: Int64
    public let startTimeUsec: Int32

    public init(pid: Int32, startTimeSec: Int64, startTimeUsec: Int32) {
        self.pid = pid
        self.startTimeSec = startTimeSec
        self.startTimeUsec = startTimeUsec
    }
}

/// 持续发热进程条目（以 ProcessIdentity 作为唯一标识，杜绝 PID 复用串行）
public struct ProcessMetric: Equatable, Identifiable, Sendable {
    public let identity: ProcessIdentity
    public let name: String
    public let bundleId: String?
    public let avgCpu60s: Double?
    public let liveCpu: Double?
    public let memoryBytes: UInt64
    public let isSystemProtected: Bool
    public let isWhitelisted: Bool
    public let isThermalThrottleSynthetic: Bool
    public let terminateState: TerminateState

    public var id: ProcessIdentity { identity }
    public var pid: Int32 { identity.pid }

    public init(
        identity: ProcessIdentity,
        name: String,
        bundleId: String? = nil,
        avgCpu60s: Double?,
        liveCpu: Double?,
        memoryBytes: UInt64,
        isSystemProtected: Bool,
        isWhitelisted: Bool,
        isThermalThrottleSynthetic: Bool = false,
        terminateState: TerminateState = .idle
    ) {
        self.identity = identity
        self.name = name
        self.bundleId = bundleId
        self.avgCpu60s = avgCpu60s
        self.liveCpu = liveCpu
        self.memoryBytes = memoryBytes
        self.isSystemProtected = isSystemProtected
        self.isWhitelisted = isWhitelisted
        self.isThermalThrottleSynthetic = isThermalThrottleSynthetic
        self.terminateState = terminateState
    }

    public init(
        pid: Int32,
        startTimeSec: Int64 = 0,
        startTimeUsec: Int32 = 0,
        name: String,
        bundleId: String? = nil,
        avgCpu60s: Double?,
        liveCpu: Double?,
        memoryBytes: UInt64,
        isSystemProtected: Bool,
        isWhitelisted: Bool,
        isThermalThrottleSynthetic: Bool = false,
        terminateState: TerminateState = .idle
    ) {
        self.init(
            identity: ProcessIdentity(pid: pid, startTimeSec: startTimeSec, startTimeUsec: startTimeUsec),
            name: name,
            bundleId: bundleId,
            avgCpu60s: avgCpu60s,
            liveCpu: liveCpu,
            memoryBytes: memoryBytes,
            isSystemProtected: isSystemProtected,
            isWhitelisted: isWhitelisted,
            isThermalThrottleSynthetic: isThermalThrottleSynthetic,
            terminateState: terminateState
        )
    }
}

/// 特权 Helper 授权状态
public enum HelperAuthState: Equatable, Sendable {
    case authorized
    case requiresApproval
    case unauthorized
    case error(String)
}

/// 顶部提示条（P1 > P2 > P3 > P4 > P5，同一时刻仅显示最高优先级 1 条）
public enum BannerState: Equatable, Sendable {
    case safetyOverride95C
    case sustainedHighTempAlert(processName: String)
    case sensorFailure
    case thirdPartyConflict(apps: [String])
    case helperUnavailable(HelperAuthState)
}

/// 纯内存运行态快照（不落盘）
public struct RuntimeMetrics: Equatable, Sendable {
    public var coreTempC: Double?
    public var sensors: [SensorOption]
    public var fans: [FanMetric]
    public var cpuTotalPercent: Double
    public var memoryPressure: MemoryPressureLevel
    public var memoryUsedBytes: UInt64
    public var memoryTotalBytes: UInt64
    public var swapUsedBytes: UInt64
    public var topProcesses: [ProcessMetric]
    public var helperAuthState: HelperAuthState
    public var safetyOverrideActive: Bool
    public var conflictApps: [String]
    public var activeBanner: BannerState?

    public init(
        coreTempC: Double? = nil,
        sensors: [SensorOption] = [],
        fans: [FanMetric] = [],
        cpuTotalPercent: Double = 0,
        memoryPressure: MemoryPressureLevel = .normal,
        memoryUsedBytes: UInt64 = 0,
        memoryTotalBytes: UInt64 = 0,
        swapUsedBytes: UInt64 = 0,
        topProcesses: [ProcessMetric] = [],
        helperAuthState: HelperAuthState = .unauthorized,
        safetyOverrideActive: Bool = false,
        conflictApps: [String] = [],
        activeBanner: BannerState? = nil
    ) {
        self.coreTempC = coreTempC
        self.sensors = sensors
        self.fans = fans
        self.cpuTotalPercent = cpuTotalPercent
        self.memoryPressure = memoryPressure
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.topProcesses = topProcesses
        self.helperAuthState = helperAuthState
        self.safetyOverrideActive = safetyOverrideActive
        self.conflictApps = conflictApps
        self.activeBanner = activeBanner
    }
}
