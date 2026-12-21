import Foundation

/// Helper 服务与 XPC 通信的唯一真相常量
public enum HelperConstants {
    public static let machServiceName = "com.coolmac.helper"
    public static let daemonPlistName = "com.coolmac.helper.plist"
    public static let appBundleIdentifier = "com.coolmac.app"
    public static let teamIdentifier = "3G49MP67QS"

    /// 主 App 发送心跳周期（秒）
    public static let heartbeatIntervalSeconds: TimeInterval = 2.0
    /// Helper 心跳超时交还系统温控阈值（秒）
    public static let heartbeatTimeoutSeconds: TimeInterval = 10.0
}

/// 特权 Helper 暴露的最小权限 XPC 协议（严禁暴露任意 SMC 键写入接口）
@objc(CoolMacHelperProtocol)
public protocol CoolMacHelperProtocol {
    /// 查询 Helper 当前是否处于手动接管态、探测到的物理风扇数及最近错误
    func queryStatus(reply: @escaping (_ manualActive: Bool, _ fanCount: Int, _ lastError: String?) -> Void)

    /// 按统一目标转速百分比（Helper 内部强制钳制 0.0...100.0）联动设置所有物理风扇
    /// 各风扇目标 RPM = minRPM + (maxRPM - minRPM) * (percent / 100.0)
    func applyFanPercent(_ percent: Double, reply: @escaping (_ success: Bool, _ errorMessage: String?) -> Void)

    /// 立即交还 macOS 系统自动温控（所有风扇 F{i}Md = 0，若解锁过 Ftst 则复位 Ftst = 0）
    func restoreAutoControl(reply: @escaping (_ success: Bool, _ errorMessage: String?) -> Void)

    /// 主 App 每 2s 发送一次心跳，刷新 Helper 单调时钟看门狗
    func heartbeat(reply: @escaping (_ alive: Bool) -> Void)
}
