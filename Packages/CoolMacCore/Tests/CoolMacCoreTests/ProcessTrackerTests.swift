import Testing
@testable import CoolMacCore

@Suite("ProcessTracker 60s 持续发热与防 PID 复用")
struct ProcessTrackerTests {
    private func makeSample(
        pid: Int32,
        startSec: Int64 = 1000,
        uid: UInt32 = 501,
        name: String,
        bundleId: String? = nil,
        totalCpuSec: Double,
        memoryMB: UInt64 = 100
    ) -> RawProcessSample {
        RawProcessSample(
            identity: ProcessIdentity(pid: pid, startTimeSec: startSec, startTimeUsec: 0),
            uid: uid,
            name: name,
            bundleId: bundleId,
            totalCpuNs: UInt64(totalCpuSec * 1_000_000_000.0),
            memoryBytes: memoryMB * 1_048_576
        )
    }

    @Test("60s 滑动窗口过滤瞬时峰值，持续发热进程稳居榜首")
    func sustainedProcessBeatsTransientSpike() {
        var tracker = ProcessTracker()
        let sustainedPid: Int32 = 200
        let spikePid: Int32 = 201

        // 建立基线 t=0，然后跑满 30 个 2s 周期（60s）
        var sustainedCpu = 0.0
        var spikeCpu = 0.0
        _ = tracker.recordSample(
            now: 0,
            samples: [
                makeSample(pid: sustainedPid, name: "Docker", bundleId: "com.docker.docker", totalCpuSec: 0),
                makeSample(pid: spikePid, name: "QuickSpike", totalCpuSec: 0)
            ],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )

        var latest: [ProcessMetric] = []
        for step in 1...30 {
            let now = Double(step * 2)
            // sustained 持续占用 50% 单核（每 2s 增 1.0s CPU）
            sustainedCpu += 1.0
            // spike 仅在最后 1 个周期爆出 200%（2s 内增 4.0s CPU，折合 60s 均值仅 6.67%）
            if step == 30 {
                spikeCpu += 4.0
            }
            latest = tracker.recordSample(
                now: now,
                samples: [
                    makeSample(pid: sustainedPid, name: "Docker", bundleId: "com.docker.docker", totalCpuSec: sustainedCpu),
                    makeSample(pid: spikePid, name: "QuickSpike", totalCpuSec: spikeCpu)
                ],
                whitelist: [],
                thermalState: .nominal,
                systemCpuPercent: 5
            )
        }

        #expect(latest.count == 2)
        #expect(latest[0].name == "Docker")
        #expect(abs((latest[0].avgCpu60s ?? 0) - 50.0) < 0.5)
        #expect(latest[1].name == "QuickSpike")
        #expect(abs((latest[1].avgCpu60s ?? 0) - (4.0 / 60.0 * 100.0)) < 0.5)
    }

    @Test("PID 复用时通过 startTime 联合键防串号")
    func pidReuseDoesNotLeakPreviousCpuHistory() {
        var tracker = ProcessTracker()
        let reusedPid: Int32 = 555

        // 旧进程累计 500s CPU
        _ = tracker.recordSample(
            now: 0,
            samples: [makeSample(pid: reusedPid, startSec: 100, name: "OldHeavyApp", totalCpuSec: 500)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        _ = tracker.recordSample(
            now: 2,
            samples: [makeSample(pid: reusedPid, startSec: 100, name: "OldHeavyApp", totalCpuSec: 502)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )

        // 同 PID 被新进程复用（startSec 变化），首次出现累计 10s CPU，不应把旧进程的 2s 历史或差值算入新进程
        let res = tracker.recordSample(
            now: 4,
            samples: [makeSample(pid: reusedPid, startSec: 999, name: "NewQuietApp", totalCpuSec: 10)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        #expect(res.isEmpty)
    }

    @Test("系统关键进程保护与白名单标记")
    func systemProtectionAndWhitelistFlags() {
        var tracker = ProcessTracker()
        let whitelist = [WhitelistEntry(id: "wl-1", displayName: "Xcode", bundleId: "com.apple.dt.Xcode")]

        _ = tracker.recordSample(
            now: 0,
            samples: [
                makeSample(pid: 120, uid: 88, name: "WindowServer", totalCpuSec: 10),
                makeSample(pid: 300, uid: 501, name: "Xcode", bundleId: "com.apple.dt.Xcode", totalCpuSec: 10),
                makeSample(pid: 1, uid: 0, name: "launchd", totalCpuSec: 10)
            ],
            whitelist: whitelist,
            thermalState: .nominal,
            systemCpuPercent: 10
        )

        let res = tracker.recordSample(
            now: 2,
            samples: [
                makeSample(pid: 120, uid: 88, name: "WindowServer", totalCpuSec: 12),
                makeSample(pid: 300, uid: 501, name: "Xcode", bundleId: "com.apple.dt.Xcode", totalCpuSec: 13),
                makeSample(pid: 1, uid: 0, name: "launchd", totalCpuSec: 11)
            ],
            whitelist: whitelist,
            thermalState: .nominal,
            systemCpuPercent: 10
        )

        let ws = res.first { $0.name == "WindowServer" }
        let xcode = res.first { $0.name == "Xcode" }
        let launchd = res.first { $0.name == "launchd" }
        #expect(ws?.isSystemProtected == true)
        #expect(launchd?.isSystemProtected == true)
        #expect(xcode?.isSystemProtected == false)
        #expect(xcode?.isWhitelisted == true)
    }

    @Test("kernel_task 热节流合成行：仅在 serious+ 且系统态 CPU≥25% 展示，且绝不伪造百分比")
    func syntheticKernelTaskOnlyDuringThermalThrottle() {
        var tracker = ProcessTracker()
        _ = tracker.recordSample(now: 0, samples: [], whitelist: [], thermalState: .nominal, systemCpuPercent: 10)

        // 热状态 serious 但系统态 CPU 20% < 25% -> 不插入
        let lowSys = tracker.recordSample(now: 2, samples: [], whitelist: [], thermalState: .serious, systemCpuPercent: 20)
        #expect(lowSys.isEmpty)

        // 热状态 serious 且系统态 CPU 30% >= 25% -> 插入只读合成行，avgCpu60s & liveCpu 为 nil
        let throttled = tracker.recordSample(now: 4, samples: [], whitelist: [], thermalState: .serious, systemCpuPercent: 30)
        #expect(throttled.count == 1)
        #expect(throttled[0].name == "kernel_task")
        #expect(throttled[0].isSystemProtected)
        #expect(throttled[0].isThermalThrottleSynthetic)
        #expect(throttled[0].avgCpu60s == nil)
        #expect(throttled[0].liveCpu == nil)
    }

    @Test("6s 折叠态与 2s 展开态混采及高频短槽不缩水、不分母锯齿跳变")
    func mixedSixSecAndTwoSecAndShortSlotsKeepStableAverage() {
        var tracker = ProcessTracker()
        let pid: Int32 = 700
        var cpu = 0.0
        var now = 0.0

        _ = tracker.recordSample(
            now: now,
            samples: [makeSample(pid: pid, name: "SteadyWorker", totalCpuSec: cpu)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )

        // 先按折叠态 6s 采满 60s（恒定 50% CPU）
        for _ in 0..<10 {
            now += 6.0
            cpu += 3.0 // 50% of 6s
            let out = tracker.recordSample(
                now: now,
                samples: [makeSample(pid: pid, name: "SteadyWorker", totalCpuSec: cpu)],
                whitelist: [],
                thermalState: .nominal,
                systemCpuPercent: 5
            )
            #expect(abs((out.first?.avgCpu60s ?? 0) - 50.0) < 0.5)
        }

        // 展开浮窗切回 2s 周期 + 插入若干 0.5s 高频短槽，均值应始终平稳保持 50% 左右，不出现锯齿缩水
        let deltas: [Double] = [2.0, 2.0, 2.0, 0.5, 0.5, 0.5, 0.5, 2.0, 2.0, 2.0]
        for dt in deltas {
            now += dt
            cpu += dt * 0.5
            let out = tracker.recordSample(
                now: now,
                samples: [makeSample(pid: pid, name: "SteadyWorker", totalCpuSec: cpu)],
                whitelist: [],
                thermalState: .nominal,
                systemCpuPercent: 5
            )
            let avg = out.first?.avgCpu60s ?? 0
            #expect(abs(avg - 50.0) < 0.5)
        }
    }

    @Test("超大跨度 deltaWallSec>60s 不虚高，NTP 回拨 deltaWallSec<=0 不白屏清空")
    func largeWallDeltaAndClockRollbackPreserveValidity() {
        var tracker = ProcessTracker()
        let pid: Int32 = 800

        _ = tracker.recordSample(
            now: 100,
            samples: [makeSample(pid: pid, name: "Compiler", totalCpuSec: 10)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )

        // 单次 90s 大跨度内消耗 45s CPU -> 真实均值应为 50%，绝不按 60s 除出 75%
        let afterLargeGap = tracker.recordSample(
            now: 190,
            samples: [makeSample(pid: pid, name: "Compiler", totalCpuSec: 55)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        #expect(afterLargeGap.count == 1)
        #expect(abs((afterLargeGap[0].avgCpu60s ?? 0) - 50.0) < 0.5)

        // NTP 回拨（now=180 < 190）与重复时间戳（now=190）不得清空列表
        let onRollback = tracker.recordSample(
            now: 180,
            samples: [makeSample(pid: pid, name: "Compiler", totalCpuSec: 56)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        let onDuplicate = tracker.recordSample(
            now: 190,
            samples: [makeSample(pid: pid, name: "Compiler", totalCpuSec: 56)],
            whitelist: [],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        #expect(onRollback.count == 1 && onRollback[0].name == "Compiler")
        #expect(onDuplicate.count == 1 && onDuplicate[0].name == "Compiler")
    }

    @Test("WhitelistEntry.matches 唯一真源：同名不同 bundleId 严格隔离")
    func whitelistMatchesStrictlyIsolatesDifferentBundleIdsWithSameName() {
        let entry = WhitelistEntry(id: "w1", displayName: "Helper", bundleId: "com.vendorA.helper")
        #expect(entry.matches(name: "Helper", bundleId: "com.vendorA.helper"))
        #expect(!entry.matches(name: "Helper", bundleId: "com.vendorB.helper"))
        #expect(entry.matches(name: "Helper", bundleId: nil))

        var tracker = ProcessTracker()
        _ = tracker.recordSample(
            now: 0,
            samples: [
                makeSample(pid: 901, name: "Helper", bundleId: "com.vendorA.helper", totalCpuSec: 0),
                makeSample(pid: 902, name: "Helper", bundleId: "com.vendorB.helper", totalCpuSec: 0)
            ],
            whitelist: [entry],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        let res = tracker.recordSample(
            now: 2,
            samples: [
                makeSample(pid: 901, name: "Helper", bundleId: "com.vendorA.helper", totalCpuSec: 1),
                makeSample(pid: 902, name: "Helper", bundleId: "com.vendorB.helper", totalCpuSec: 1)
            ],
            whitelist: [entry],
            thermalState: .nominal,
            systemCpuPercent: 5
        )
        let a = res.first { $0.bundleId == "com.vendorA.helper" }
        let b = res.first { $0.bundleId == "com.vendorB.helper" }
        #expect(a?.isWhitelisted == true)
        #expect(b?.isWhitelisted == false)
    }
}
