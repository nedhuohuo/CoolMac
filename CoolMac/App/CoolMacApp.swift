import AppKit
import Foundation
import CoolMacCore

/// CoolMac 入口：常规启动为菜单栏常驻 App；Stage 0 --poc-* 命令行诊断仅在 DEBUG 构建保留，禁止进入 Release
@main
enum CoolMacAppMain {
    static func main() {
        #if DEBUG
        let args = Array(CommandLine.arguments.dropFirst())
        if let first = args.first, first.hasPrefix("--poc-") {
            let exitCode = runPoCCommand(args: args)
            exit(exitCode)
        }
        #endif

        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    #if DEBUG
    private static func runPoCCommand(args: [String]) -> Int32 {
        switch args[0] {
        case "--poc-sensors":
            return runSensorsPoC()

        case "--poc-processes":
            return runProcessesPoC()

        case "--poc-register":
            return runRegisterPoC()

        case "--poc-fan-test":
            let percent = args.count > 1 ? (Double(args[1]) ?? 55.0) : 55.0
            return runFanTestPoC(percent: percent)

        case "--poc-hold-fan":
            let percent = args.count > 1 ? (Double(args[1]) ?? 60.0) : 60.0
            return runHoldFanPoC(percent: percent)

        default:
            fputs("未知参数: \(args[0])\n", stderr)
            return 2
        }
    }

    /// 验证 ①：非特权 IOHID 温度 + AppleSMC 双风扇读取
    private static func runSensorsPoC() -> Int32 {
        print("=== [Stage 0 验证 ①] 非特权 IOHID 温度 + AppleSMC 风扇读数 ===")
        print("App Bundle: \(Bundle.main.bundlePath)")

        let tempReader = IOHIDTemperatureReader()
        let tempSnapshot = tempReader.readTemperatures()

        if let peak = tempSnapshot.corePeakC {
            print(String(format: "SoC 峰值温度 (soc_peak): %.2f °C", peak))
        } else {
            print("SoC 峰值温度 (soc_peak): 读取失败 (nil)")
        }

        if let battery = tempSnapshot.batteryTempC {
            print(String(format: "电池温度: %.2f °C", battery))
        }
        let dieSensors = tempSnapshot.sensors.filter(\.isDieSensor)
        print("有效传感器总数: \(tempSnapshot.sensors.count) (其中 PMU tdie*: \(dieSensors.count))")
        for sensor in dieSensors.prefix(6) {
            print(String(format: "  - [%@] %@ = %.2f °C", sensor.id, sensor.displayName, sensor.temperatureC))
        }

        do {
            let smcReader = try SMCReader()
            let fans = try smcReader.readFans()
            print("物理风扇数 (FNum): \(fans.count)")
            for fan in fans {
                let targetText = fan.targetRPM.map { String(format: "%.0f", $0) } ?? "N/A"
                print(
                    String(
                        format: "  - Fan %d (%@): current=%.0f RPM, min=%.0f, max=%.0f, mode=%d, target=%@, load=%.1f%%",
                        fan.id, fan.name, fan.currentRPM, fan.minRPM, fan.maxRPM, fan.mode, targetText, fan.loadPercent
                    )
                )
            }
            return (tempSnapshot.corePeakC != nil && !fans.isEmpty) ? 0 : 1
        } catch {
            fputs("SMCReader 失败: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    /// 进程全量采样校验（验证 proc_listallpids 按 PID 个数无截断）
    private static func runProcessesPoC() -> Int32 {
        let sampler = ProcessSampler()
        let samples = sampler.sampleProcesses(appMetadataByPID: [:])
        print("ProcessSampler 可读进程数: \(samples.count)")
        for sample in samples.prefix(5) {
            print("  - pid=\(sample.identity.pid) start=\(sample.identity.startTimeSec).\(sample.identity.startTimeUsec) uid=\(sample.uid) name=\(sample.name)")
        }
        return samples.count > 50 ? 0 : 1
    }

    /// 验证 ②：SMAppService.daemon 注册、状态探测与 XPC 通信校验
    private static func runRegisterPoC() -> Int32 {
        print("=== [Stage 0 验证 ②] SMAppService.daemon 注册与 XPC 校验 ===")
        print("App Bundle: \(Bundle.main.bundlePath)")
        print("Bundle ID: \(Bundle.main.bundleIdentifier ?? "nil")")

        let client = HelperClient()
        let before = client.serviceStatus
        print("注册前 SMAppService.status: \(HelperClient.describeStatus(before))")

        var current = before
        if before != .enabled {
            do {
                current = try client.registerDaemon()
                print("调用 register() 后 SMAppService.status: \(HelperClient.describeStatus(current))")
            } catch {
                let nsErr = error as NSError
                print("register() 抛出错误: domain=\(nsErr.domain) code=\(nsErr.code) desc=\(nsErr.localizedDescription)")
                current = client.serviceStatus
                if current != .requiresApproval && current != .enabled {
                    return 3
                }
            }
        }

        if current == .requiresApproval {
            print("状态为 requiresApproval：需在「系统设置 → 通用 → 登录项与扩展」手动开启 CoolMac 后台项。")
            return 10
        }

        guard current == .enabled else {
            return 3
        }

        return runAsyncBlocking {
            do {
                let status = try await client.queryStatus()
                let alive = try await client.sendHeartbeat()
                print("XPC queryStatus 成功: manualActive=\(status.manualActive), fanCount=\(status.fanCount), lastError=\(status.lastError ?? "nil")")
                print("XPC heartbeat 成功: alive=\(alive)")
                client.invalidateConnection()
                return 0
            } catch {
                fputs("XPC 调用失败: \(error.localizedDescription)\n", stderr)
                client.invalidateConnection()
                return 4
            }
        }
    }

    /// 验证 ③：applyFanPercent 拉升双风扇转速，随后 restoreAutoControl 恢复系统自动
    private static func runFanTestPoC(percent: Double) -> Int32 {
        print("=== [Stage 0 验证 ③] applyFanPercent(\(percent)%) 与 restoreAutoControl ===")
        let client = HelperClient()
        guard client.serviceStatus == .enabled else {
            fputs("Helper 未启用，当前状态: \(HelperClient.describeStatus(client.serviceStatus))\n", stderr)
            return 10
        }

        return runAsyncBlocking {
            do {
                let smcReader = try SMCReader()
                printFans("基线读数", fans: try smcReader.readFans())

                client.startHeartbeat()
                try await client.applyFanPercent(percent)
                try await Task.sleep(nanoseconds: 5_000_000_000)
                printFans("手动控速 5s 后", fans: try smcReader.readFans())

                try await client.restoreAutoControl()
                client.stopHeartbeat()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                printFans("恢复自动 5s 后", fans: try smcReader.readFans())
                client.invalidateConnection()
                return 0
            } catch {
                fputs("验证 ③ 失败: \(error.localizedDescription)\n", stderr)
                try? await client.restoreAutoControl()
                client.stopHeartbeat()
                client.invalidateConnection()
                return 5
            }
        }
    }

    /// 验证 ④ 辅助进程：开启手动控速 + 2s 心跳，常驻等待外部 kill -9 测试 10s 自动交还
    private static func runHoldFanPoC(percent: Double) -> Int32 {
        let client = HelperClient()
        guard client.serviceStatus == .enabled else { return 10 }
        return runAsyncBlocking {
            do {
                try await client.applyFanPercent(percent)
                client.startHeartbeat()
                print("HOLD_READY pid=\(getpid()) percent=\(percent)")
                fflush(stdout)
                try await Task.sleep(nanoseconds: 120_000_000_000)
                try await client.restoreAutoControl()
                client.stopHeartbeat()
                return 0
            } catch {
                fputs("hold-fan 失败: \(error.localizedDescription)\n", stderr)
                return 6
            }
        }
    }

    private static func printFans(_ label: String, fans: [FanMetric]) {
        print("[\(label)]")
        for fan in fans {
            let targetText = fan.targetRPM.map { String(format: "%.0f", $0) } ?? "N/A"
            print(
                String(
                    format: "  - Fan %d (%@): current=%.0f RPM, min=%.0f, max=%.0f, mode=%d, target=%@",
                    fan.id, fan.name, fan.currentRPM, fan.minRPM, fan.maxRPM, fan.mode, targetText
                )
            )
        }
    }

    private static func runAsyncBlocking(_ body: @escaping @Sendable () async -> Int32) -> Int32 {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var value: Int32 = 1 }
        let box = Box()
        Task {
            box.value = await body()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }
    #endif
}
