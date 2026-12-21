import Darwin
import Foundation
import OSLog
import CoolMacCore

/// 单次整机负载与内存压力采样结果
struct SystemLoadSnapshot: Sendable {
    /// 整机 CPU 总占用（0...100%）
    let cpuTotalPercent: Double
    /// 整机系统态 CPU 占比（0...100%，用于 kernel_task 热节流判定）
    let systemCpuPercent: Double
    let memoryPressure: MemoryPressureLevel
    let memoryUsedBytes: UInt64
    let memoryTotalBytes: UInt64
    let swapUsedBytes: UInt64

    /// Owner 已拍板：仅当原生内存压力为 critical（红）且 Swap ≥ 1 GiB 时显示「内存压力过高」
    var isMemoryPressureHigh: Bool {
        memoryPressure == .critical && swapUsedBytes >= 1_073_741_824
    }
}

/// 基于 host_processor_info / host_statistics64 / sysctl 的原生系统负载采集器（缓存单一 hostPort 杜绝句柄泄漏）
final class SystemLoadReader {
    private struct CPUBaseline {
        let user: UInt64
        let system: UInt64
        let idle: UInt64
        let nice: UInt64
    }

    private let logger = Logger(subsystem: "com.coolmac.app", category: "SystemLoad")
    private let hostPort: mach_port_t
    private let pageSizeBytes: UInt64
    private let totalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    private var previousCPU: CPUBaseline?

    init() {
        let port = mach_host_self()
        self.hostPort = port
        var ps: vm_size_t = 0
        let kr = host_page_size(port, &ps)
        if kr != KERN_SUCCESS || ps == 0 {
            logger.error("host_page_size 失败 (kr=\(kr))，改用 sysconf(_SC_PAGESIZE)")
            let fallback = sysconf(_SC_PAGESIZE)
            self.pageSizeBytes = fallback > 0 ? UInt64(fallback) : 16_384
        } else {
            self.pageSizeBytes = UInt64(ps)
        }
    }

    deinit {
        if hostPort != mach_port_t(MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self_, hostPort)
        }
    }

    /// 休眠唤醒后清除 CPU 差分基线，避免休眠期间计入异常跳变
    func resetBaseline() {
        previousCPU = nil
    }

    func readSnapshot() -> SystemLoadSnapshot {
        let (cpuTotal, sysCpu) = readCPUUsage()
        let usedMem = readUsedMemoryBytes()
        let pressure = readMemoryPressureLevel()
        let swapUsed = readSwapUsedBytes()

        return SystemLoadSnapshot(
            cpuTotalPercent: cpuTotal,
            systemCpuPercent: sysCpu,
            memoryPressure: pressure,
            memoryUsedBytes: usedMem,
            memoryTotalBytes: totalMemoryBytes,
            swapUsedBytes: swapUsed
        )
    }

    private func readCPUUsage() -> (total: Double, system: Double) {
        var numCPUs: natural_t = 0
        var cpuInfoPtr: processor_info_array_t?
        var cpuInfoCount: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfoPtr,
            &cpuInfoCount
        )
        guard kr == KERN_SUCCESS, let cpuInfo = cpuInfoPtr else {
            logger.error("host_processor_info 失败 (kr=\(kr))")
            return (0, 0)
        }
        defer {
            let byteSize = vm_size_t(cpuInfoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: cpuInfo), byteSize)
        }

        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0

        let stride = Int(CPU_STATE_MAX)
        for core in 0..<Int(numCPUs) {
            let base = core * stride
            user &+= UInt64(UInt32(bitPattern: cpuInfo[base + Int(CPU_STATE_USER)]))
            system &+= UInt64(UInt32(bitPattern: cpuInfo[base + Int(CPU_STATE_SYSTEM)]))
            idle &+= UInt64(UInt32(bitPattern: cpuInfo[base + Int(CPU_STATE_IDLE)]))
            nice &+= UInt64(UInt32(bitPattern: cpuInfo[base + Int(CPU_STATE_NICE)]))
        }

        let current = CPUBaseline(user: user, system: system, idle: idle, nice: nice)
        defer { previousCPU = current }
        guard let prev = previousCPU else {
            return (0, 0)
        }

        let dUser = current.user >= prev.user ? (current.user - prev.user) : 0
        let dSystem = current.system >= prev.system ? (current.system - prev.system) : 0
        let dIdle = current.idle >= prev.idle ? (current.idle - prev.idle) : 0
        let dNice = current.nice >= prev.nice ? (current.nice - prev.nice) : 0
        let dTotal = dUser + dSystem + dIdle + dNice
        guard dTotal > 0 else { return (0, 0) }

        let totalPct = min(max(Double(dUser + dSystem + dNice) / Double(dTotal) * 100.0, 0.0), 100.0)
        let sysPct = min(max(Double(dSystem) / Double(dTotal) * 100.0, 0.0), 100.0)
        return (totalPct, sysPct)
    }

    private func readUsedMemoryBytes() -> UInt64 {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            logger.error("host_statistics64 失败 (kr=\(kr))")
            return 0
        }

        // 对齐活动监视器常用口径：active + wired + compressor
        let usedPages = UInt64(vmStats.active_count)
            + UInt64(vmStats.wire_count)
            + UInt64(vmStats.compressor_page_count)
        return min(usedPages * pageSizeBytes, totalMemoryBytes)
    }

    private func readMemoryPressureLevel() -> MemoryPressureLevel {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            logger.debug("sysctl kern.memorystatus_vm_pressure_level 失败 (errno=\(errno))")
            return .normal
        }
        switch level {
        case 4:
            return .critical
        case 2:
            return .warning
        default:
            return .normal
        }
    }

    private func readSwapUsedBytes() -> UInt64 {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else {
            logger.debug("sysctl vm.swapusage 失败 (errno=\(errno))")
            return 0
        }
        return swap.xsu_used
    }
}
