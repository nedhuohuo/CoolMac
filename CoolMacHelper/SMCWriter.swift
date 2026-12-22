import Foundation
import OSLog

/// 特权 root SMC 写入器（仅运行在 CoolMacHelper 内，严禁向 XPC 暴露裸键写入）
final class SMCWriter {
    private static let smcKeyNotFoundResult: UInt8 = 132
    /// M1 Pro 实机 M0 证实写入 F*Md=1 存在 50ms~200ms 异步提交延迟，轮询上限 500ms
    private static let manualModePollIntervalSeconds: TimeInterval = 0.05
    private static let manualModeMaxPollChecks = 10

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

    /// 切换全部风扇 F{i}Md = 1 并校验生效；兼容 Apple Silicon 异步提交延迟，仅在确实未生效时探测 Ftst 解锁
    private func ensureManualModeEnabled(conn: SMCConnection, fanCount: Int) throws {
        var writeFailures: [String] = []
        for index in 0..<fanCount {
            let key = "F\(index)Md"
            do {
                try conn.writeDouble(key, value: 1)
            } catch {
                writeFailures.append("\(key) 写入失败(\(error.localizedDescription))")
            }
        }

        // 全部写成功时轮询回读，过滤 M1 Pro AppleSMC 50ms~200ms 异步提交窗口
        let initialFailure: String?
        if writeFailures.isEmpty {
            initialFailure = waitForManualModeCommit(conn: conn, fanCount: fanCount)
        } else {
            initialFailure = writeFailures.joined(separator: "; ")
        }

        guard let initialFailure else { return }
        logger.warning("F*Md 直接切换手动模式未生效（\(initialFailure, privacy: .public)），探测 Ftst 解锁")

        // 先单独探测 Ftst 键；无该键（result=132 / 0x84）时保留并抛出原始 F*Md 失败原因
        do {
            _ = try conn.getKeyInfo("Ftst")
        } catch let SMCError.callFailed(key, _, _, smcResult)
            where key == "Ftst" && smcResult == Self.smcKeyNotFoundResult {
            logger.error("本机不支持 Ftst 键 (result=132)，原始失败: \(initialFailure, privacy: .public)")
            throw SMCError.invalidValue(
                key: "F*Md",
                detail: "切换手动模式失败（\(initialFailure)），且本机不支持 Ftst 解锁"
            )
        } catch {
            logger.error("探测 Ftst 失败: \(error.localizedDescription, privacy: .public)；原始失败: \(initialFailure, privacy: .public)")
            throw SMCError.invalidValue(
                key: "F*Md",
                detail: "切换手动模式失败（\(initialFailure)），且探测 Ftst 失败（\(error.localizedDescription)）"
            )
        }

        // 本机支持 Ftst 键（如 M3/M4 thermalmonitord 锁）：写 Ftst = 1 后按 250ms 步进最多重试 5s
        try conn.writeDouble("Ftst", value: 1)
        ftstUnlocked = true
        logger.info("检测到系统锁（\(initialFailure, privacy: .public)），已写入 Ftst=1 解锁")

        let maxAttempts = 20
        var lastRetryFailure = initialFailure
        for attempt in 1...maxAttempts {
            var attemptFailures: [String] = []
            for index in 0..<fanCount {
                let key = "F\(index)Md"
                do {
                    try conn.writeDouble(key, value: 1)
                } catch {
                    attemptFailures.append("\(key) 写入失败(\(error.localizedDescription))")
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
            if attemptFailures.isEmpty {
                attemptFailures = collectManualModeReadbackFailures(conn: conn, fanCount: fanCount)
            }
            if attemptFailures.isEmpty {
                logger.info("Ftst 解锁后第 \(attempt) 次尝试成功进入手动模式")
                return
            }
            lastRetryFailure = attemptFailures.joined(separator: "; ")
        }

        logger.error("写入 Ftst=1 后 5 秒内仍无法切换手动模式: \(lastRetryFailure, privacy: .public)")
        throw SMCError.invalidValue(
            key: "F*Md",
            detail: "写入 Ftst=1 后 5 秒内仍无法切换手动模式（\(lastRetryFailure)）"
        )
    }

    /// 轮询等待 F{i}Md=1 提交生效（已处于手动模式时 0ms 即返回，切换瞬间按 50ms 步进最多等 500ms）
    private func waitForManualModeCommit(conn: SMCConnection, fanCount: Int) -> String? {
        var lastFailures = collectManualModeReadbackFailures(conn: conn, fanCount: fanCount)
        if lastFailures.isEmpty {
            return nil
        }
        for _ in 0..<Self.manualModeMaxPollChecks {
            Thread.sleep(forTimeInterval: Self.manualModePollIntervalSeconds)
            lastFailures = collectManualModeReadbackFailures(conn: conn, fanCount: fanCount)
            if lastFailures.isEmpty {
                return nil
            }
        }
        return lastFailures.joined(separator: "; ")
    }

    /// 回读全部风扇 F{i}Md，收集未生效（!= 1）或回读抛错的真实明细
    private func collectManualModeReadbackFailures(conn: SMCConnection, fanCount: Int) -> [String] {
        var failures: [String] = []
        for index in 0..<fanCount {
            let key = "F\(index)Md"
            do {
                let readBack = Int((try conn.readDouble(key)).rounded())
                if readBack != 1 {
                    failures.append("\(key) 回读=\(readBack)(期望 1)")
                }
            } catch {
                failures.append("\(key) 回读失败(\(error.localizedDescription))")
            }
        }
        return failures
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
