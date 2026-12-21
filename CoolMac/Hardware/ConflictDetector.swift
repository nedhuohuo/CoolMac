import AppKit
import Foundation

/// 第三方风扇控速软件活跃检测器（仅检测正在运行的控速主程序，避免已退出软件的闲置 LaunchDaemon 误报）
@MainActor
final class ConflictDetector {
    private struct KnownTool {
        let displayName: String
        let bundleIdPrefixes: [String]
        let nameMatches: [String]
    }

    /// Owner 已拍板：严格仅检测 Macs Fan Control 与 TG Pro
    private static let knownTools: [KnownTool] = [
        KnownTool(
            displayName: "Macs Fan Control",
            bundleIdPrefixes: ["com.crystalidea.macsfancontrol"],
            nameMatches: ["Macs Fan Control"]
        ),
        KnownTool(
            displayName: "TG Pro",
            bundleIdPrefixes: ["com.tunabellysoftware.tgpro"],
            nameMatches: ["TG Pro"]
        )
    ]

    /// 返回当前正在运行的第三方控速软件名称列表（按固定顺序去重）
    func detectRunningConflictApps() -> [String] {
        let runningApps = NSWorkspace.shared.runningApplications
        var detected: [String] = []

        for tool in Self.knownTools {
            let matched = runningApps.contains { app in
                guard !app.isTerminated else { return false }
                if let bid = app.bundleIdentifier?.lowercased() {
                    if tool.bundleIdPrefixes.contains(where: { bid.hasPrefix($0) }) {
                        return true
                    }
                }
                if let name = app.localizedName {
                    if tool.nameMatches.contains(where: { name.caseInsensitiveCompare($0) == .orderedSame }) {
                        return true
                    }
                }
                return false
            }
            if matched {
                detected.append(tool.displayName)
            }
        }
        return detected
    }
}
