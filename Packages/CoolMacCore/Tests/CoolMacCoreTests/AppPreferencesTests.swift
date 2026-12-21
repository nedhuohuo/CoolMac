import Foundation
import Testing
@testable import CoolMacCore

@Suite("AppPreferences 菜单栏默认样式与兼容编解码")
struct AppPreferencesTests {
    @Test("AppPreferences 默认菜单栏样式为图标+温度")
    func defaultAppPreferencesMenuBarStyleIsIconAndTemp() {
        let preferences = AppPreferences()
        #expect(preferences.menuBarStyle == .iconAndTemp)
    }

    @Test("PersistedConfig 默认版本为 v2，温控默认均衡散热与 3s 平滑，菜单栏样式为图标+温度")
    func defaultPersistedConfigMenuBarStyleIsIconAndTemp() {
        #expect(PersistedConfig.currentSchemaVersion == 2)
        let config = PersistedConfig()
        #expect(config.schemaVersion == 2)
        #expect(config.fanProfile.mode == .balanced)
        #expect(config.fanProfile.smoothingWindowSec == 3.0)
        #expect(config.preferences.menuBarStyle == .iconAndTemp)
    }

    @Test("iconTempAndRpm 枚举选项保留且 Codable 往返兼容")
    func iconTempAndRpmRemainsAvailableAndCodableCompatible() throws {
        #expect(MenuBarStyle.allCases.contains(.iconTempAndRpm))
        #expect(MenuBarStyle.iconTempAndRpm.rawValue == "iconTempAndRpm")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let styleData = try encoder.encode(MenuBarStyle.iconTempAndRpm)
        let decodedStyle = try decoder.decode(MenuBarStyle.self, from: styleData)
        #expect(decodedStyle == .iconTempAndRpm)

        // 验证已持久化的 iconTempAndRpm 配置在升级后仍可正常编解码
        let config = PersistedConfig(
            preferences: AppPreferences(menuBarStyle: .iconTempAndRpm)
        )
        let configData = try encoder.encode(config)
        let decodedConfig = try decoder.decode(PersistedConfig.self, from: configData)
        #expect(decodedConfig.preferences.menuBarStyle == .iconTempAndRpm)
    }
}
