import Foundation

/// 告警白名单条目（仍展示在 Top 5 中，但不触发高温满载告警）
public struct WhitelistEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var bundleId: String?
    public var addedAt: Date

    public init(
        id: String,
        displayName: String,
        bundleId: String? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleId = bundleId
        self.addedAt = addedAt
    }

    /// 白名单唯一匹配真源：双方均有非空 bundleId 时严格按 bundleId 匹配，否则按进程名匹配
    public func matches(name: String, bundleId targetBundleId: String?) -> Bool {
        if let entryBid = bundleId, !entryBid.isEmpty,
           let targetBid = targetBundleId, !targetBid.isEmpty {
            return entryBid == targetBid
        }
        return displayName == name
    }
}

/// 满载高温告警与白名单配置（对齐 PRD 3.4 / 3.5）
public struct AlertAndWhitelistConfig: Codable, Equatable, Sendable {
    public var alertEnabled: Bool
    public var alertTempThresholdC: Double
    public var alertDurationSec: Double
    public var alertFanPercentThreshold: Double
    public var alertCooldownSec: Double
    public var whitelist: [WhitelistEntry]

    public init(
        alertEnabled: Bool = true,
        alertTempThresholdC: Double = 85.0,
        alertDurationSec: Double = 120.0,
        alertFanPercentThreshold: Double = 90.0,
        alertCooldownSec: Double = 600.0,
        whitelist: [WhitelistEntry] = []
    ) {
        self.alertEnabled = alertEnabled
        self.alertTempThresholdC = alertTempThresholdC
        self.alertDurationSec = alertDurationSec
        self.alertFanPercentThreshold = alertFanPercentThreshold
        self.alertCooldownSec = alertCooldownSec
        self.whitelist = whitelist
    }
}
