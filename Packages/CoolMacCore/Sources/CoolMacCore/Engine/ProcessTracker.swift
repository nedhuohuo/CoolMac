import Foundation

/// 单次原始进程采样数据
public struct RawProcessSample: Sendable {
    public let identity: ProcessIdentity
    public let uid: UInt32
    public let name: String
    public let bundleId: String?
    /// 进程累计 CPU 时间（纳秒，用户态 + 系统态）
    public let totalCpuNs: UInt64
    public let memoryBytes: UInt64

    public init(
        identity: ProcessIdentity,
        uid: UInt32,
        name: String,
        bundleId: String? = nil,
        totalCpuNs: UInt64,
        memoryBytes: UInt64
    ) {
        self.identity = identity
        self.uid = uid
        self.name = name
        self.bundleId = bundleId
        self.totalCpuNs = totalCpuNs
        self.memoryBytes = memoryBytes
    }
}

/// 与 ProcessInfo.ThermalState 对应的纯 Swift 枚举（保持 CoolMacCore 零 AppKit/IOKit 依赖）
public enum SystemThermalLevel: Int, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: SystemThermalLevel, rhs: SystemThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 60 秒持续发热进程追踪器（按 60s 时间窗滑动、PID+StartTime 去重、系统保护与 kernel_task 热节流合成行）
public struct ProcessTracker: Sendable {
    public static let windowDurationSec: Double = 60.0
    public static let topLimit = 5
    /// 仅当热状态 ≥ serious 且整机系统态 CPU ≥ 25% 时，合成 kernel_task 保护行（严禁伪造假百分比）
    public static let kernelThrottleSystemCpuThreshold: Double = 25.0
    public static let protectedProcessNames: Set<String> = ["kernel_task", "WindowServer", "launchd"]

    private struct WindowSlot: Sendable {
        let wallDeltaSec: Double
        let cpuDeltasNs: [ProcessIdentity: UInt64]
    }

    private var slots: [WindowSlot] = []
    /// 增量维护滑窗内各进程累计 CPU 纳秒（O(1) 增减，避免每周期全量重扫）
    private var accumulatedWindowNs: [ProcessIdentity: UInt64] = [:]
    private var totalWindowSec: Double = 0.0
    private var previousCpuTotals: [ProcessIdentity: UInt64] = [:]
    private var lastSampleTime: TimeInterval?
    /// 遇时钟回拨或重复时间戳时返回上次有效快照，防止列表瞬间白屏
    private var lastMetrics: [ProcessMetric] = []

    /// 是否已完成至少 1 次增量采样（用于区分首次加载骨架屏与真实空态）
    public private(set) var hasCompletedFirstDelta = false
    /// 进入 Top 5 展示所需的最低 60s 平均 CPU%（Owner 拍板保留 1.0%，过滤纯空闲进程以呈现空态）
    public let minDisplayAvgCpuPercent: Double

    public init(minDisplayAvgCpuPercent: Double = 1.0) {
        self.minDisplayAvgCpuPercent = minDisplayAvgCpuPercent
    }

    /// 系统关键进程保护唯一判定口径（对齐规格 3.4）
    public static func isSystemProtected(pid: Int32, uid: UInt32, name: String) -> Bool {
        pid <= 1 || uid == 0 || protectedProcessNames.contains(name)
    }

    /// 休眠唤醒后清空前值与 60s 滑动槽，避免休眠时长拉歪平均值
    public mutating func resetForSleepWake() {
        slots.removeAll()
        accumulatedWindowNs.removeAll()
        totalWindowSec = 0.0
        previousCpuTotals.removeAll()
        lastSampleTime = nil
        lastMetrics.removeAll()
        hasCompletedFirstDelta = false
    }

    /// 喂入一次进程全量采样并输出 Top 5 持续发热元凶
    public mutating func recordSample(
        now: TimeInterval,
        samples: [RawProcessSample],
        whitelist: [WhitelistEntry],
        thermalState: SystemThermalLevel,
        systemCpuPercent: Double,
        terminateStates: [ProcessIdentity: TerminateState] = [:]
    ) -> [ProcessMetric] {
        guard let lastTime = lastSampleTime else {
            // 首次采样仅建立基线累计 CPU 时间，不产假增量
            var initialTotals: [ProcessIdentity: UInt64] = [:]
            initialTotals.reserveCapacity(samples.count)
            for sample in samples {
                initialTotals[sample.identity] = sample.totalCpuNs
            }
            previousCpuTotals = initialTotals
            lastSampleTime = now
            return []
        }

        let deltaWallSec = now - lastTime
        // 非正向时间间隔（如时钟回拨/重复时间戳）不覆盖现有窗口与列表，直接返回上次快照
        guard deltaWallSec > 0 else { return lastMetrics }
        lastSampleTime = now
        hasCompletedFirstDelta = true

        // 1. 计算本次增量 CPU 纳秒（仅对同一 identity 差分，PID 复用自然隔离）
        var currentDeltas: [ProcessIdentity: UInt64] = [:]
        var nextTotals: [ProcessIdentity: UInt64] = [:]
        currentDeltas.reserveCapacity(samples.count)
        nextTotals.reserveCapacity(samples.count)

        for sample in samples {
            nextTotals[sample.identity] = sample.totalCpuNs
            if let prev = previousCpuTotals[sample.identity], sample.totalCpuNs >= prev {
                let delta = sample.totalCpuNs - prev
                if delta > 0 {
                    currentDeltas[sample.identity] = delta
                }
            }
        }
        previousCpuTotals = nextTotals

        // 2. 按 60s 时间窗推入并淘汰队首：仅当移除队首后剩余时长仍 ≥ 60s 时才淘汰，防止 6s↔2s 切换锯齿缩水
        slots.append(WindowSlot(wallDeltaSec: deltaWallSec, cpuDeltasNs: currentDeltas))
        totalWindowSec += deltaWallSec
        for (identity, deltaNs) in currentDeltas {
            accumulatedWindowNs[identity, default: 0] &+= deltaNs
        }
        while slots.count > 1,
              let oldest = slots.first,
              (totalWindowSec - oldest.wallDeltaSec) >= Self.windowDurationSec - 0.001 {
            let removed = slots.removeFirst()
            totalWindowSec -= removed.wallDeltaSec
            for (identity, deltaNs) in removed.cpuDeltasNs {
                let current = accumulatedWindowNs[identity] ?? 0
                if current <= deltaNs {
                    accumulatedWindowNs.removeValue(forKey: identity)
                } else {
                    accumulatedWindowNs[identity] = current - deltaNs
                }
            }
        }

        // 启动预热期（<60s）按 max(totalWindowSec, 2.0) 均摊；满 60s 后按实际滑窗时长 max(totalWindowSec, 60.0) 均摊，避免跨槽锯齿与大跨度虚高
        let avgDenominatorSec = totalWindowSec < Self.windowDurationSec
            ? max(totalWindowSec, 2.0)
            : max(totalWindowSec, Self.windowDurationSec)

        var metrics: [ProcessMetric] = []
        var hasReadableKernelTask = false

        for sample in samples {
            if sample.identity.pid == 0 || sample.name == "kernel_task" {
                hasReadableKernelTask = true
            }
            let totalNsInWindow = accumulatedWindowNs[sample.identity] ?? 0
            let avgCpu60s = (Double(totalNsInWindow) / (avgDenominatorSec * 1_000_000_000.0)) * 100.0
            guard avgCpu60s >= minDisplayAvgCpuPercent else { continue }

            let liveDeltaNs = currentDeltas[sample.identity] ?? 0
            let liveCpu = (Double(liveDeltaNs) / (deltaWallSec * 1_000_000_000.0)) * 100.0
            let isProtected = Self.isSystemProtected(
                pid: sample.identity.pid,
                uid: sample.uid,
                name: sample.name
            )
            // 使用 WhitelistEntry.matches 唯一真源
            let isWhitelisted = whitelist.contains {
                $0.matches(name: sample.name, bundleId: sample.bundleId)
            }

            metrics.append(
                ProcessMetric(
                    identity: sample.identity,
                    name: sample.name,
                    bundleId: sample.bundleId,
                    avgCpu60s: avgCpu60s,
                    liveCpu: liveCpu,
                    memoryBytes: sample.memoryBytes,
                    isSystemProtected: isProtected,
                    isWhitelisted: isWhitelisted,
                    isThermalThrottleSynthetic: false,
                    terminateState: terminateStates[sample.identity] ?? .idle
                )
            )
        }

        // 按 60s 平均 CPU% 降序，同值按 PID 升序保证稳定顺序
        metrics.sort { lhs, rhs in
            let lAvg = lhs.avgCpu60s ?? -1
            let rAvg = rhs.avgCpu60s ?? -1
            if lAvg != rAvg { return lAvg > rAvg }
            return lhs.pid < rhs.pid
        }

        // 3. Owner 已拍板：用户态无法读取 PID 0 时，仅在 thermalState >= serious 且系统态 CPU >= 25% 插入只读合成行
        let shouldInsertSyntheticKernelTask = !hasReadableKernelTask
            && thermalState >= .serious
            && systemCpuPercent >= Self.kernelThrottleSystemCpuThreshold

        let result: [ProcessMetric]
        if shouldInsertSyntheticKernelTask {
            let synthetic = ProcessMetric(
                identity: ProcessIdentity(pid: 0, startTimeSec: 0, startTimeUsec: 0),
                name: "kernel_task",
                bundleId: nil,
                avgCpu60s: nil,
                liveCpu: nil,
                memoryBytes: 0,
                isSystemProtected: true,
                isWhitelisted: false,
                isThermalThrottleSynthetic: true,
                terminateState: .idle
            )
            result = [synthetic] + Array(metrics.prefix(Self.topLimit - 1))
        } else {
            result = Array(metrics.prefix(Self.topLimit))
        }

        lastMetrics = result
        return result
    }
}
