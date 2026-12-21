import Foundation
import OSLog
import CoolMacCore

/// 本地配置原子持久化（~/Library/Application Support/CoolMac/config.json，损坏或版本不匹配时备份并重置）
final class ConfigStore {
    private enum ConfigError: Error {
        case unsupportedSchemaVersion(Int)
    }

    private let logger = Logger(subsystem: "com.coolmac.app", category: "ConfigStore")
    private let fileManager = FileManager.default
    private let directoryURL: URL
    private let configURL: URL
    private let corruptBackupURL: URL

    init(baseDirectory: URL? = nil) {
        let dir: URL
        if let baseDirectory {
            dir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            dir = appSupport.appendingPathComponent("CoolMac", isDirectory: true)
        }
        self.directoryURL = dir
        self.configURL = dir.appendingPathComponent("config.json", isDirectory: false)
        self.corruptBackupURL = dir.appendingPathComponent("config.corrupt.json", isDirectory: false)
    }

    func load() -> PersistedConfig {
        guard fileManager.fileExists(atPath: configURL.path) else {
            return PersistedConfig()
        }

        do {
            let data = try Data(contentsOf: configURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(PersistedConfig.self, from: data)
            guard decoded.schemaVersion == PersistedConfig.currentSchemaVersion else {
                throw ConfigError.unsupportedSchemaVersion(decoded.schemaVersion)
            }
            return sanitizeLoaded(decoded)
        } catch {
            logger.error("读取 config.json 失败或版本不兼容，备份至 config.corrupt.json 并重置默认值: \(error.localizedDescription, privacy: .public)")
            backupCorruptFile()
            let defaults = PersistedConfig()
            save(defaults)
            return defaults
        }
    }

    func save(_ config: PersistedConfig) {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(config)
            try data.write(to: configURL, options: .atomic)
        } catch {
            logger.error("原子保存 config.json 失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func sanitizeLoaded(_ loaded: PersistedConfig) -> PersistedConfig {
        var config = loaded
        if !FanCurveValidator.isValid(config.fanProfile.silentCurve) {
            logger.warning("持久化的日常静音曲线不合法，已重置为默认静音曲线")
            config.fanProfile.silentCurve = PresetCurves.silent
        }
        if !FanCurveValidator.isValid(config.fanProfile.balancedCurve) {
            logger.warning("持久化的均衡散热曲线不合法，已重置为默认均衡曲线")
            config.fanProfile.balancedCurve = PresetCurves.balanced
        }
        if !config.fanProfile.hysteresisDeltaC.isFinite || !(0.0...10.0).contains(config.fanProfile.hysteresisDeltaC) {
            logger.warning("持久化 hysteresisDeltaC 越界，重置为 3.0°C")
            config.fanProfile.hysteresisDeltaC = 3.0
        }
        if !config.fanProfile.smoothingWindowSec.isFinite || !(0.0...30.0).contains(config.fanProfile.smoothingWindowSec) {
            logger.warning("持久化 smoothingWindowSec 越界，重置为 3.0s")
            config.fanProfile.smoothingWindowSec = 3.0
        }
        config.alertConfig.alertTempThresholdC = AlertCoordinator.clampTempThreshold(config.alertConfig.alertTempThresholdC)
        config.alertConfig.alertDurationSec = AlertCoordinator.clampDurationSec(config.alertConfig.alertDurationSec)
        if !config.alertConfig.alertFanPercentThreshold.isFinite || !(50.0...100.0).contains(config.alertConfig.alertFanPercentThreshold) {
            logger.warning("持久化 alertFanPercentThreshold 越界，重置为 90%")
            config.alertConfig.alertFanPercentThreshold = 90.0
        }
        if !config.alertConfig.alertCooldownSec.isFinite || !(60.0...3600.0).contains(config.alertConfig.alertCooldownSec) {
            logger.warning("持久化 alertCooldownSec 越界，重置为 600s")
            config.alertConfig.alertCooldownSec = 600.0
        }
        return config
    }

    private func backupCorruptFile() {
        do {
            if fileManager.fileExists(atPath: corruptBackupURL.path) {
                try fileManager.removeItem(at: corruptBackupURL)
            }
            try fileManager.copyItem(at: configURL, to: corruptBackupURL)
        } catch {
            logger.error("备份损坏配置文件失败: \(error.localizedDescription, privacy: .public)")
        }
    }
}
