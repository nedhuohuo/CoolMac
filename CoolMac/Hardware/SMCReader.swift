import Foundation
import OSLog
import CoolMacCore

/// 非特权只读 AppleSMC 风扇读数采集器（对齐规格 3.2）
final class SMCReader {
    private let logger = Logger(subsystem: "com.coolmac.app", category: "SMCReader")
    private let connection: SMCConnection

    init() throws {
        self.connection = try SMCConnection()
    }

    /// 读取本机全部物理风扇指标；FNum == 0 返回空数组（无风扇机型）
    func readFans() throws -> [FanMetric] {
        let fanCount = Int(try connection.readDouble("FNum").rounded())
        guard fanCount > 0 else { return [] }

        var fans: [FanMetric] = []
        fans.reserveCapacity(fanCount)

        for index in 0..<fanCount {
            let currentRPM = try connection.readDouble("F\(index)Ac")
            let minRPM = try connection.readDouble("F\(index)Mn")
            let maxRPM = try connection.readDouble("F\(index)Mx")
            let mode = Int((try connection.readDouble("F\(index)Md")).rounded())
            let targetRPM: Double?
            do {
                targetRPM = try connection.readDouble("F\(index)Tg")
            } catch {
                logger.debug("读取 F\(index)Tg 失败: \(error.localizedDescription, privacy: .public)")
                targetRPM = nil
            }

            let name: String
            if fanCount == 2 {
                name = index == 0 ? "左风扇" : "右风扇"
            } else {
                name = "Fan \(index + 1)"
            }

            fans.append(
                FanMetric(
                    id: index,
                    name: name,
                    currentRPM: currentRPM,
                    minRPM: minRPM,
                    maxRPM: maxRPM,
                    targetRPM: targetRPM,
                    mode: mode
                )
            )
        }
        return fans
    }
}
