import Foundation
import OSLog

/// 特权 root SMC 写入器（仅运行在 CoolMacHelper 内，严禁向 XPC 暴露裸键写入）
final class SMCWriter {
    private let logger = Logger(subsystem: "com.coolmac.helper", category: "SMCWriter")
    private var connection: SMCConnection?

    /// 本会话是否主动写过 Ftst = 1 解锁（恢复自动时必须同步复位 Ftst = 0）
    private var ftstUnlocked = false

    private(set) var manualActive = false
    private(set) var lastError: String?

    /// 是否存在任何尚未归还的硬件写态（含部分写入失败残留，用于看门狗与断连兜底判断）
    var hasModifiedHardware: Bool {
        manualActive || ftstUnlocked
    }

    /// 探测物理风扇数（不产生写操作）
    func probeFanCount() -> Int {
        do {
            let conn = try ensureConnection()
            let count = Int((try conn.readDouble("FNum")).rounded())
            return max(0, count)
        } catch {
            // 连接异常时置空，便于下次调用自动重连 AppleSMC
            connection = nil
            lastError = error.localizedDescription
            logger.error("读取 FNum 失败: \(error.localizedDescription, privacy: .public)")
            return 0
        }
    }

    /// 按统一目标百分比（强制钳制 0...100）联动设置全部物理风扇转速
    func applyFanPercent(_ percent: Double) throws {
        guard percent.isFinite else {
            throw SMCError.invalidValue(key: "percent", detail: "目标百分比非有限值")
        }
        let clamped = min(max(percent, 0.0), 100.0)
        let conn: SMCConnection
        let fanCount: Int
        var targets: [Double] = []

        do {
            conn = try ensureConnection()
            fanCount = Int((try conn.readDouble("FNum")).rounded())
            guard fanCount > 0 else {
                manualActive = false
                return
            }

            // 写入硬件前先完整校验每个风扇的 min/max 与目标 RPM 合法区间，防止异常值锁死风扇
            targets.reserveCapacity(fanCount)
            for index in 0..<fanCount {
                let minRPM = try conn.readDouble("F\(index)Mn")
                let maxRPM = try conn.readDouble("F\(index)Mx")
                guard minRPM.isFinite, maxRPM.isFinite, minRPM >= 0, maxRPM > minRPM else {
                    throw SMCError.invalidValue(
                        key: "F\(index)Mn/Mx",
                        detail: "风扇转速区间异常 min=\(minRPM) max=\(maxRPM)"
                    )
                }
                let targetRPM = minRPM + (maxRPM - minRPM) * (clamped / 100.0)
                guard targetRPM.isFinite, targetRPM >= minRPM, targetRPM <= maxRPM else {
                    throw SMCError.invalidValue(
                        key: "F\(index)Tg",
                        detail: "目标转速越界 target=\(targetRPM) range=[\(minRPM), \(maxRPM)]"
                    )
                }
                targets.append(targetRPM)
            }
        } catch {
            connection = nil
            lastError = error.localizedDescription
            throw error
        }

        // 在开始任何 F{i}Md=1 / Ftst=1 写操作前即标脏，确保中途失败也能被看门狗或回滚兜底
        manualActive = true
        do {
            try ensureManualModeEnabled(conn: conn, fanCount: fanCount)
            for index in 0..<fanCount {
                try conn.writeDouble("F\(index)Tg", value: targets[index])
            }
            lastError = nil
            logger.info("已下发手动控速 percent=\(clamped, format: .fixed(precision: 1))% fanCount=\(fanCount)")
        } catch {
            connection = nil
            lastError = error.localizedDescription
            logger.error("下发手动控速中途失败，立即尝试回滚自动温控: \(error.localizedDescription, privacy: .public)")
            do {
                try restoreAutoControl()
            } catch let rollbackError {
                // 回滚亦失败时保留脏态（manualActive/ftstUnlocked），由看门狗后续周期持续重试归还
                lastError = "控速失败(\(error.localizedDescription))且回滚失败(\(rollbackError.localizedDescription))"
                logger.fault("中途失败回滚未成功，保持脏态等待看门狗重试: \(rollbackError.localizedDescription, privacy: .public)")
            }
            throw error
        }
    }

    /// 立即交还 macOS 系统自动温控（写 F{i}Md = 0，若本会话解锁过 Ftst 则同步复位 Ftst = 0）
    func restoreAutoControl() throws {
        let conn: SMCConnection
        let fanCount: Int
        do {
            conn = try ensureConnection()
            fanCount = Int((try conn.readDouble("FNum")).rounded())
        } catch {
            connection = nil
            lastError = error.localizedDescription
            throw error
        }

        var firstError: Error?
        for index in 0..<max(0, fanCount) {
            do {
                try conn.writeDouble("F\(index)Md", value: 0)
            } catch {
                if firstError == nil { firstError = error }
                logger.error("恢复 F\(index)Md=0 失败: \(error.localizedDescription, privacy: .public)")
            }
        }

        if ftstUnlocked {
            do {
                try conn.writeDouble("Ftst", value: 0)
                ftstUnlocked = false
                logger.info("已复位 Ftst=0")
            } catch {
                if firstError == nil { firstError = error }
                logger.error("复位 Ftst=0 失败: \(error.localizedDescription, privacy: .public)")
            }
        }

        if let firstError {
            connection = nil
            lastError = firstError.localizedDescription
            throw firstError
        }

        manualActive = false
        lastError = nil
        logger.info("已恢复 macOS 系统自动温控 fanCount=\(fanCount)")
    }

    /// 切换全部风扇 F{i}Md = 1；若写错或回读 F{i}Md != 1（如 M3/M4 thermalmonitord 锁）则探测并写 Ftst = 1 后短重试
    private func ensureManualModeEnabled(conn: SMCConnection, fanCount: Int) throws {
        var needsFtstUnlock = false
        for index in 0..<fanCount {
            let key = "F\(index)Md"
            do {
                try conn.writeDouble(key, value: 1)
                let readBack = Int((try conn.readDouble(key)).rounded())
                if readBack != 1 {
                    needsFtstUnlock = true
                }
            } catch {
                needsFtstUnlock = true
            }
        }

        guard needsFtstUnlock else { return }

        // 探测 Ftst 键是否存在；存在则写 Ftst = 1 并按 250ms 步进最多重试 5s
        _ = try conn.getKeyInfo("Ftst")
        try conn.writeDouble("Ftst", value: 1)
        ftstUnlocked = true
        logger.info("检测到系统锁（F*Md 拒写或回读 != 1），已写入 Ftst=1 解锁")

        let maxAttempts = 20
        for attempt in 1...maxAttempts {
            var allManual = true
            for index in 0..<fanCount {
                let key = "F\(index)Md"
                try? conn.writeDouble(key, value: 1)
                let readBack = Int(((try? conn.readDouble(key)) ?? -1).rounded())
                if readBack != 1 {
                    allManual = false
                }
            }
            if allManual {
                logger.info("Ftst 解锁后第 \(attempt) 次尝试成功进入手动模式")
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }

        throw SMCError.invalidValue(key: "F*Md", detail: "写入 Ftst=1 后 5 秒内仍无法切换手动模式")
    }

    private func ensureConnection() throws -> SMCConnection {
        if let connection {
            return connection
        }
        let created = try SMCConnection()
        self.connection = created
        return created
    }
}
