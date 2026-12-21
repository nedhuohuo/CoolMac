import AppKit
import Darwin
import Foundation
import CoolMacCore

/// 进程退出/强杀执行结果
enum ProcessTerminationResult: Equatable, Sendable {
    case sent
    case alreadyExited
    case permissionDenied
    case systemProtected
    case failed(String)
}

/// 进程止血执行器（按 ProcessIdentity 实时核验启动时间与实时进程名，防 PID 复用误杀与陈旧快照越权）
@MainActor
final class ProcessTerminator {
    private enum LiveVerification {
        case verifiedSafe
        case alreadyExited
        case permissionDenied
        case systemProtected
    }

    /// 温和退出：实时核验身份与保护态后，优先 NSRunningApplication.terminate()，否则发送 SIGTERM
    func terminateGracefully(_ process: ProcessMetric) -> ProcessTerminationResult {
        guard !process.isSystemProtected else { return .systemProtected }
        switch verifyLiveTarget(process.identity) {
        case .alreadyExited:
            return .alreadyExited
        case .permissionDenied:
            return .permissionDenied
        case .systemProtected:
            return .systemProtected
        case .verifiedSafe:
            break
        }

        if let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated {
            if app.terminate() {
                return .sent
            }
        }
        return sendPOSIXSignal(SIGTERM, to: process.pid)
    }

    /// 强制结束：需经 UI 二次确认后调用，实时核验身份与保护态后执行 forceTerminate() / SIGKILL
    func forceTerminate(_ process: ProcessMetric) -> ProcessTerminationResult {
        guard !process.isSystemProtected else { return .systemProtected }
        switch verifyLiveTarget(process.identity) {
        case .alreadyExited:
            return .alreadyExited
        case .permissionDenied:
            return .permissionDenied
        case .systemProtected:
            return .systemProtected
        case .verifiedSafe:
            break
        }

        if let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated {
            if app.forceTerminate() {
                return .sent
            }
        }
        return sendPOSIXSignal(SIGKILL, to: process.pid)
    }

    /// 检查同一身份（PID + 启动时间戳）进程是否仍存活；PID 已退出或被新进程复用均返回 false
    func isProcessAlive(identity: ProcessIdentity) -> Bool {
        guard identity.pid > 0 else { return false }
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size) == size else {
            return false
        }
        return Int64(bsdInfo.pbi_start_tvsec) == identity.startTimeSec
            && Int32(bsdInfo.pbi_start_tvusec) == identity.startTimeUsec
    }

    /// 发信号前实时核验 proc_bsdinfo 的启动时间戳、UID 与实时进程名
    private func verifyLiveTarget(_ identity: ProcessIdentity) -> LiveVerification {
        guard identity.pid > 1 else { return .systemProtected }

        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard ret == size else {
            if kill(identity.pid, 0) != 0 && errno == ESRCH {
                return .alreadyExited
            }
            return (errno == EPERM) ? .permissionDenied : .alreadyExited
        }

        // 启动时间失配说明原进程已退出且 PID 被复用，立即按已退出处理杜绝误杀
        guard Int64(bsdInfo.pbi_start_tvsec) == identity.startTimeSec,
              Int32(bsdInfo.pbi_start_tvusec) == identity.startTimeUsec
        else {
            return .alreadyExited
        }

        let liveName = extractLiveProcessName(pid: identity.pid, bsdInfo: bsdInfo)
        if ProcessTracker.isSystemProtected(pid: identity.pid, uid: bsdInfo.pbi_uid, name: liveName) {
            return .systemProtected
        }
        return .verifiedSafe
    }

    private func extractLiveProcessName(pid: Int32, bsdInfo: proc_bsdinfo) -> String {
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

    private func sendPOSIXSignal(_ signal: Int32, to pid: Int32) -> ProcessTerminationResult {
        if kill(pid, signal) == 0 {
            return .sent
        }
        switch errno {
        case ESRCH:
            return .alreadyExited
        case EPERM:
            return .permissionDenied
        default:
            return .failed(String(cString: strerror(errno)))
        }
    }
}
