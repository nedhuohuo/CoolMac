import Foundation

/// 菜单栏展示形态（3 种样式 × 3 种状态色）
public enum MenuBarStyle: String, Codable, CaseIterable, Sendable {
    case iconOnly
    case iconAndTemp
    case iconTempAndRpm
}

/// 通用偏好设置
public struct AppPreferences: Codable, Equatable, Sendable {
    public var launchAtLogin: Bool
    public var menuBarStyle: MenuBarStyle

    /// 默认开机不自启，菜单栏默认展示「图标+温度」
    public init(
        launchAtLogin: Bool = false,
        menuBarStyle: MenuBarStyle = .iconAndTemp
    ) {
        self.launchAtLogin = launchAtLogin
        self.menuBarStyle = menuBarStyle
    }
}

/// 本地持久化根配置（~/Library/Application Support/CoolMac/config.json）
public struct PersistedConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var fanProfile: FanProfile
    public var alertConfig: AlertAndWhitelistConfig
    public var preferences: AppPreferences

    public init(
        schemaVersion: Int = PersistedConfig.currentSchemaVersion,
        fanProfile: FanProfile = FanProfile(),
        alertConfig: AlertAndWhitelistConfig = AlertAndWhitelistConfig(),
        preferences: AppPreferences = AppPreferences()
    ) {
        self.schemaVersion = schemaVersion
        self.fanProfile = fanProfile
        self.alertConfig = alertConfig
        self.preferences = preferences
    }
}
