import AppKit
import Darwin
import Foundation
import CoolMacCore

/// 应用元数据轻量映射（仅在主线程采集运行中 GUI 应用的 bundleId 与显示名，不加载图标）
struct RunningAppMetadata: Sendable {
    let bundleId: String?
    let localizedName: String?
}

/// 基于 proc_listallpids + proc_pidinfo(PROC_PIDTASKALLINFO) 的原生进程采样器（单次系统调用 + 进程名缓存）
final class ProcessSampler {
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64
    /// 按进程身份缓存已解析的进程名，避免每 2 秒对全部存活进程重复调用 proc_name 与 UTF-8 解码
    private var nameCache: [ProcessIdentity: String] = [:]

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = UInt64(max(info.numer, 1))
        self.timebaseDenom = UInt64(max(info.denom, 1))
    }

    /// 采集当前全部可读进程的 CPU 累计纳秒、内存、UID 与启动时间
    func sampleProcesses(appMetadataByPID: [Int32: RunningAppMetadata]) -> [RawProcessSample] {
        // proc_listallpids 入参为缓冲区字节数，返回值为 PID 个数（非字节数）
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        // 预留额外槽位避免并发新建进程截断
        let capacity = Int(estimatedCount) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard actualCount > 0 else { return [] }

        let count = min(Int(actualCount), pids.count)
        var results: [RawProcessSample] = []
        results.reserveCapacity(count)

        var nextNameCache: [ProcessIdentity: String] = [:]
        nextNameCache.reserveCapacity(count)

        let allInfoSize = Int32(MemoryLayout<proc_taskallinfo>.size)

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0 else { continue }

            // 单次 PROC_PIDTASKALLINFO 同时获取 bsdinfo 与 taskinfo，系统调用数减半
            var allInfo = proc_taskallinfo()
            let ret = proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &allInfo, allInfoSize)
            guard ret == allInfoSize else { continue }

            let bsdInfo = allInfo.pbsd
            let taskInfo = allInfo.ptinfo
            let totalTicks = taskInfo.pti_total_user &+ taskInfo.pti_total_system
            let totalCpuNs = machTicksToNanoseconds(totalTicks)

            let identity = ProcessIdentity(
                pid: pid,
                startTimeSec: Int64(bsdInfo.pbi_start_tvsec),
                startTimeUsec: Int32(bsdInfo.pbi_start_tvusec)
            )

            let appMeta = appMetadataByPID[pid]
            let procName: String
            if let preferred = appMeta?.localizedName, !preferred.isEmpty {
                procName = preferred
            } else if let cached = nameCache[identity] {
                procName = cached
            } else {
                procName = extractName(pid: pid, bsdInfo: bsdInfo)
            }
            guard !procName.isEmpty else { continue }
            nextNameCache[identity] = procName

            results.append(
                RawProcessSample(
                    identity: identity,
                    uid: bsdInfo.pbi_uid,
                    name: procName,
                    bundleId: appMeta?.bundleId,
                    totalCpuNs: totalCpuNs,
                    memoryBytes: taskInfo.pti_resident_size
                )
            )
        }
        nameCache = nextNameCache
        return results
    }

    /// 避免 UInt64 溢出地将 Mach 绝对时间 ticks 换算为纳秒（Apple Silicon 为 125/3）
    private func machTicksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let (high, low) = ticks.multipliedFullWidth(by: timebaseNumer)
        guard high < timebaseDenom else {
            return (ticks / timebaseDenom) &* timebaseNumer
        }
        return timebaseDenom.dividingFullWidth((high, low)).quotient
    }

    private func extractName(pid: Int32, bsdInfo: proc_bsdinfo) -> String {
        var nameBuf = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        if len > 0 {
            let bytes = nameBuf.prefix(Int(len)).map { UInt8(bitPattern: $0) }
            let resolved = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty { return resolved }
        }
        return withUnsafeBytes(of: bsdInfo.pbi_comm) { raw in
            let prefix = raw.prefix { $0 != 0 }
            return String(decoding: prefix, as: UTF8.self)
        }
    }
}

/// 懒加载应用图标缓存（严格仅在浮窗展开时解析，折叠态零图标开销）
@MainActor
final class ProcessIconCache {
    private var cache: [Int32: NSImage] = [:]

    func icon(for pid: Int32) -> NSImage? {
        if let existing = cache[pid] {
            return existing
        }
        guard let image = NSRunningApplication(processIdentifier: pid)?.icon else {
            return nil
        }
        image.size = NSSize(width: 24, height: 24)
        cache[pid] = image
        return image
    }

    /// 仅保留当前展示列表中的 PID 图标，防止常驻内存增长
    func prune(keeping activePIDs: Set<Int32>) {
        cache = cache.filter { activePIDs.contains($0.key) }
    }

    func clear() {
        cache.removeAll()
    }
}
