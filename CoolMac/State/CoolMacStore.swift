import AppKit
import Foundation
import Observation
import OSLog
import ServiceManagement
import CoolMacCore

/// 浮窗内当前导航层级（二级页面就地切换，不另开窗口）
enum ActivePopoverView: Equatable {
    case main
    case whitelist
    case settings
    case curveSettings
}

/// 菜单栏 3 级语义状态色（对齐 UI 规范 4.1）
enum MenuBarVisualStatus: Equatable {
    case normal
    case warning
    case critical
}

/// 后台采样线程产出的不可变硬件快照（统一使用 systemUptime 单调时钟，免疫 NTP 墙钟回拨）
private struct RawHardwareTick: Sendable {
    let uptime: TimeInterval
    let tempSnapshot: TemperatureSnapshot
    let fans: [FanMetric]
    let fanReadFailed: Bool
    let fanReadErrorDescription: String?
    let systemLoad: SystemLoadSnapshot
    let processes: [RawProcessSample]
    let thermalLevel: SystemThermalLevel
}

/// 仅在 samplerQueue 内串行访问的硬件采集盒
private final class HardwareSamplerBox: @unchecked Sendable {
    let tempReader = IOHIDTemperatureReader()
    var smcReader: SMCReader?
    let systemLoadReader = SystemLoadReader()
    let processSampler = ProcessSampler()

    func collectTick(
        appMetadata: [Int32: RunningAppMetadata],
        thermalLevel: SystemThermalLevel,
        dieSensorsOnly: Bool,
        includeProcesses: Bool
    ) -> RawHardwareTick {
        let now = ProcessInfo.processInfo.systemUptime
        let tempSnapshot = tempReader.readTemperatures(dieOnly: dieSensorsOnly)

        var fans: [FanMetric] = []
        var fanReadFailed = false
        var fanReadErrorDescription: String?
        do {
            let reader: SMCReader
            if let existing = smcReader {
                reader = existing
            } else {
                let created = try SMCReader()
                smcReader = created
                reader = created
            }
            fans = try reader.readFans()
        } catch {
            fanReadFailed = true
            fanReadErrorDescription = error.localizedDescription
            smcReader = nil
        }

        let systemLoad = systemLoadReader.readSnapshot()
        let processes = includeProcesses ? processSampler.sampleProcesses(appMetadataByPID: appMetadata) : []

        return RawHardwareTick(
            uptime: now,
            tempSnapshot: tempSnapshot,
            fans: fans,
            fanReadFailed: fanReadFailed,
            fanReadErrorDescription: fanReadErrorDescription,
            systemLoad: systemLoad,
            processes: processes,
            thermalLevel: thermalLevel
        )
    }

    func resetLoadBaseline() {
        systemLoadReader.resetBaseline()
    }

    func invalidateTemperatureCache() {
        tempReader.invalidateServiceCache()
    }
}

/// 全局唯一状态源与 2 秒采样协调器（@MainActor @Observable）
@MainActor
@Observable
final class CoolMacStore {
    private let logger = Logger(subsystem: "com.coolmac.app", category: "Store")

    // MARK: - Dependencies
    private let configStore: ConfigStore
    private let helperClient: HelperClient
    private let terminator: ProcessTerminator
    private let notificationManager: NotificationManager
    private let conflictDetector: ConflictDetector
    private let iconCache = ProcessIconCache()
    private let samplerQueue = DispatchQueue(label: "com.coolmac.app.sampler", qos: .utility)
    private let samplerBox = HardwareSamplerBox()

    // 核心纯算法引擎
    private var fanEngine = FanControlEngine()
    private var processTracker = ProcessTracker()
    private var alertCoordinator = AlertCoordinator()

    // 生命周期定时与观察器
    private var samplingTimer: DispatchSourceTimer?
    private var wakeResumeWorkItem: DispatchWorkItem?
    private var sleepWakeObserver: SleepWakeObserver?
    private var appActiveObserver: NSObjectProtocol?
    private var terminateTimeoutTasks: [ProcessIdentity: Task<Void, Never>] = [:]
    private var highlightClearTask: Task<Void, Never>?
    private var toastClearTask: Task<Void, Never>?

    // 采样与下发串行化状态
    private var isSamplingInFlight = false
    private var pendingSampleRefresh = false
    private var isSleeping = false
    private var sampleTickCount = 0
    private var cachedAppMetadata: [Int32: RunningAppMetadata] = [:]
    private var latestTempSnapshot: TemperatureSnapshot?

    private var consecutiveFanReadFailures = 0
    private var consecutiveHelperErrors = 0
    private var runtimeHelperError: String?
    /// SMAppService 注册失败错误独立保留，避免定期同步在非 authorized 态将其洗回 unauthorized
    private var registerError: String?

    /// 串行 XPC 命令队列与任务代次令牌，彻底消除并发乱序与旧任务 defer 误清新建句柄
    private var fanCommandGeneration: UInt64 = 0
    private var fanCommandTaskToken: UInt64 = 0
    private var desiredFanCommand: FanControlCommand?
    private var fanCommandTask: Task<Void, Never>?
    private var lastAppliedPercent: Double?
    private var lastSentAutoRestore = false
    /// 记录暂停接管前最近一次可控档位，恢复接管时切回该档位
    private var lastTakeoverMode: FanMode = .balanced

    // MARK: - Observable State
    var config: PersistedConfig
    var metrics = RuntimeMetrics()
    var activeView: ActivePopoverView = .main
    var isPopoverVisible = false
    var hasCompletedFirstProcessSample = false
    private(set) var batteryTempC: Double?
    private(set) var batteryFloorPercent: Double?
    var isSensorErrorActive = false
    var isFanReadErrorActive = false
    var isMemoryPressureHigh = false
    var activeAlertCulprit: ProcessMetric?
    var conflictDismissed = false
    var highlightedPID: Int32?
    var pendingForceTerminate: ProcessMetric?
    var showingAuthGuide = false
    var showingUninstallHelperConfirm = false
    var showingResetConfigConfirm = false
    var isUninstallingHelper = false
    var isNotificationPermissionDenied = false
    var launchAtLoginError: String?
    var processToastMessage: String?
    var lastHelperActionError: String?

    /// 供 StatusBarController 订阅轻量刷新（折叠态不触发浮窗重渲染）
    var onStatusBarUpdate: (@MainActor () -> Void)?

    /// 进程退出中 / 超时状态表（严格按 ProcessIdentity 索引，杜绝 PID 复用串号）
    private var terminateStates: [ProcessIdentity: TerminateState] = [:]

    /// 是否带物理风扇（首次采样未完成前默认视为有风扇；FNum == 0 确认无风扇后隐藏控速区）
    private var hasDetectedFansOnce = false
    var isFanlessMac: Bool {
        hasDetectedFansOnce && metrics.fans.isEmpty
    }

    /// SMAppService 已启用但 Helper 运行时 SMC 写入失败（用于区分「未授权」与「控速异常」）
    var isRuntimeHelperErrorActive: Bool {
        helperClient.serviceStatus == .enabled && runtimeHelperError != nil
    }

    var menuBarVisualStatus: MenuBarVisualStatus {
        if (!isFanlessMac && metrics.safetyOverrideActive) || activeAlertCulprit != nil {
            return .critical
        }
        if let temp = metrics.coreTempC, temp >= 85.0 {
            return .warning
        }
        return .normal
    }

    init(
        configStore: ConfigStore = ConfigStore(),
        helperClient: HelperClient = HelperClient(),
        terminator: ProcessTerminator = ProcessTerminator(),
        notificationManager: NotificationManager = NotificationManager(),
        conflictDetector: ConflictDetector = ConflictDetector()
    ) {
        self.configStore = configStore
        self.helperClient = helperClient
        self.terminator = terminator
        self.notificationManager = notificationManager
        self.conflictDetector = conflictDetector
        self.config = configStore.load()
        if self.config.fanProfile.mode != .auto {
            self.lastTakeoverMode = self.config.fanProfile.mode
        }
        self.metrics.helperAuthState = helperClient.authState

        // XPC 连接意外中断时清理命令缓存并触发下一拍重同步
        self.helperClient.setConnectionInterruptedHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastAppliedPercent = nil
                self.lastSentAutoRestore = false
                self.refreshHelperStatus()
                self.reapplyFanControlFromLatestSample()
            }
        }
    }

    // MARK: - Lifecycle

    func configureNotifications(onTap: @escaping @MainActor (_ pid: Int32?) -> Void) {
        notificationManager.onNotificationTapped = onTap
        notificationManager.configure()
        Task { [weak self] in
            await self?.refreshNotificationPermission()
        }
    }

    func refreshNotificationPermission() async {
        await notificationManager.refreshAuthorizationStatus()
        isNotificationPermissionDenied = notificationManager.isPermissionDenied
    }

    func start() {
        refreshHelperStatus()
        syncLaunchAtLoginStatus()
        setupSleepWakeObserver()
        setupAppActiveObserver()
        startSamplingTimer(immediate: true)
    }

    func stopForTermination() {
        wakeResumeWorkItem?.cancel()
        wakeResumeWorkItem = nil
        fanCommandTaskToken &+= 1
        fanCommandTask?.cancel()
        fanCommandTask = nil
        desiredFanCommand = nil
        stopSamplingTimer()
        sleepWakeObserver?.stop()
        sleepWakeObserver = nil
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        for task in terminateTimeoutTasks.values {
            task.cancel()
        }
        terminateTimeoutTasks.removeAll()
        helperClient.stopHeartbeat()
        if helperClient.serviceStatus == .enabled {
            helperClient.restoreAutoControlSynchronously()
        }
        helperClient.invalidateConnection()
    }

    func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            refreshHelperStatus()
            syncLaunchAtLoginStatus()
            Task { [weak self] in
                await self?.refreshNotificationPermission()
            }
            triggerSampleTick()
        } else {
            activeView = .main
            pendingForceTerminate = nil
            showingAuthGuide = false
            showingUninstallHelperConfirm = false
            showingResetConfigConfirm = false
            launchAtLoginError = nil
            iconCache.clear()
        }
    }

    /// 懒加载应用图标：仅在浮窗展开态调用，折叠态直接返回 nil
    func processIcon(for pid: Int32) -> NSImage? {
        guard isPopoverVisible, pid > 0 else { return nil }
        return iconCache.icon(for: pid)
    }

    // MARK: - Helper Auth & Fan Control Actions

    func refreshHelperStatus() {
        let baseState = helperClient.authState
        let resolvedState: HelperAuthState
        switch baseState {
        case .authorized:
            registerError = nil
            if let runtimeErr = runtimeHelperError {
                resolvedState = .error(runtimeErr)
            } else {
                resolvedState = .authorized
            }
        case .requiresApproval:
            registerError = nil
            runtimeHelperError = nil
            consecutiveHelperErrors = 0
            resolvedState = .requiresApproval
        case .unauthorized:
            runtimeHelperError = nil
            consecutiveHelperErrors = 0
            if let regErr = registerError {
                resolvedState = .error(regErr)
            } else {
                resolvedState = .unauthorized
            }
        case .error:
            runtimeHelperError = nil
            consecutiveHelperErrors = 0
            resolvedState = baseState
        }

        if metrics.helperAuthState != resolvedState {
            metrics.helperAuthState = resolvedState
            if resolvedState != .authorized {
                helperClient.stopHeartbeat()
                lastAppliedPercent = nil
            }
            recomputeActiveBanner()
            onStatusBarUpdate?()
        }
    }

    func selectFanMode(_ mode: FanMode) {
        let recoveringFromRuntimeError = isRuntimeHelperErrorActive
        if recoveringFromRuntimeError {
            // 已授权但运行时控速异常时，点击任意模式直接清错并重新尝试接管，不弹未授权引导
            runtimeHelperError = nil
            consecutiveHelperErrors = 0
            lastAppliedPercent = nil
            lastSentAutoRestore = false
            refreshHelperStatus()
        } else if mode != .auto && metrics.helperAuthState != .authorized {
            // 未授权时点击非自动档位不报错，直接唤起浮窗内授权说明卡片
            showingAuthGuide = true
            return
        }

        if config.fanProfile.mode != mode {
            config.fanProfile.mode = mode
            if mode == .auto {
                conflictDismissed = false
            } else {
                lastTakeoverMode = mode
            }
            persistConfig()
        } else if !recoveringFromRuntimeError {
            return
        }

        recomputeActiveBanner()
        reapplyFanControlFromLatestSample()
    }

    /// 设置页「暂停风扇接管」开关：开启交还系统自动，关闭恢复最近一次可控档位
    func setAutoTakeoverPaused(_ paused: Bool) {
        if paused {
            selectFanMode(.auto)
        } else {
            selectFanMode(lastTakeoverMode)
        }
    }

    /// 拖拽曲线节点期间仅做内存更新（值未变则跳过），不写盘也不触发进程/引擎采样
    func previewCurve(_ points: [CurvePoint], for mode: EditableFanMode) {
        guard FanCurveValidator.isValid(points), points != config.fanProfile.curve(for: mode) else { return }
        config.fanProfile.setCurve(points, for: mode)
    }

    /// 拖拽结束或步进按钮确认后落盘；若正编辑当前激活模式则立即重算温控目标，不驱动 ProcessTracker 滑窗
    func commitCurve(_ points: [CurvePoint], for mode: EditableFanMode) {
        guard FanCurveValidator.isValid(points) else { return }
        config.fanProfile.setCurve(points, for: mode)
        persistConfig()
        if config.fanProfile.mode == mode.fanMode {
            reapplyFanControlFromLatestSample()
        }
    }

    func resetCurve(for mode: EditableFanMode) {
        commitCurve(PresetCurves.defaultCurve(for: mode), for: mode)
    }

    func updateControlSensor(_ sensorId: String) {
        guard config.fanProfile.sensorId != sensorId else { return }
        config.fanProfile.sensorId = sensorId
        persistConfig()
        if config.fanProfile.mode == .silent || config.fanProfile.mode == .balanced {
            reapplyFanControlFromLatestSample()
        }
    }

    /// 运行时 SMC 控速异常后手动清除错误态并重新尝试下发温控指令
    func retryFanControl() {
        runtimeHelperError = nil
        consecutiveHelperErrors = 0
        lastAppliedPercent = nil
        lastSentAutoRestore = false
        refreshHelperStatus()
        reapplyFanControlFromLatestSample()
    }

    func requestHelperAuthorization() {
        showingAuthGuide = false
        lastHelperActionError = nil
        registerError = nil
        runtimeHelperError = nil
        consecutiveHelperErrors = 0
        do {
            let status = try helperClient.registerDaemon()
            logger.notice("SMAppService.register 状态: \(HelperClient.describeStatus(status), privacy: .public)")
            refreshHelperStatus()
            if status == .requiresApproval {
                helperClient.openLoginItemsSettings()
            } else if status == .enabled {
                reapplyFanControlFromLatestSample()
            }
        } catch {
            if helperClient.serviceStatus == .requiresApproval {
                refreshHelperStatus()
                helperClient.openLoginItemsSettings()
            } else {
                lastHelperActionError = error.localizedDescription
                registerError = error.localizedDescription
                refreshHelperStatus()
                logger.error("Helper 注册失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func openLoginItemsSettings() {
        helperClient.openLoginItemsSettings()
    }

    func dismissConflictBanner() {
        conflictDismissed = true
        recomputeActiveBanner()
    }

    // MARK: - Process Actions

    func terminateGracefully(_ process: ProcessMetric) {
        let result = terminator.terminateGracefully(process)
        switch result {
        case .sent:
            terminateStates[process.identity] = .terminating
            updateProcessTerminateStateInMetrics(identity: process.identity, state: .terminating)
            scheduleTerminateTimeout(for: process.identity)

        case .alreadyExited:
            clearTerminateTracking(identity: process.identity)
            metrics.topProcesses.removeAll { $0.identity == process.identity }
            showProcessToast("进程已退出，已刷新")
            triggerSampleTick()

        case .permissionDenied:
            clearTerminateTracking(identity: process.identity)
            showProcessToast("权限不足，无法结束")

        case .systemProtected:
            showProcessToast("系统关键进程受保护，无法结束")

        case .failed(let message):
            clearTerminateTracking(identity: process.identity)
            showProcessToast("退出失败：\(message)")
        }
    }

    func requestForceTerminate(_ process: ProcessMetric) {
        guard !process.isSystemProtected else { return }
        pendingForceTerminate = process
    }

    func cancelForceTerminate() {
        pendingForceTerminate = nil
    }

    func confirmForceTerminate() {
        guard let process = pendingForceTerminate else { return }
        pendingForceTerminate = nil

        let result = terminator.forceTerminate(process)
        clearTerminateTracking(identity: process.identity)
        switch result {
        case .sent:
            metrics.topProcesses.removeAll { $0.identity == process.identity }
            triggerSampleTick()

        case .alreadyExited:
            metrics.topProcesses.removeAll { $0.identity == process.identity }
            showProcessToast("进程已退出，已刷新")
            triggerSampleTick()

        case .permissionDenied:
            showProcessToast("权限不足，无法结束")

        case .systemProtected:
            showProcessToast("系统关键进程受保护，无法结束")

        case .failed(let message):
            showProcessToast("强制结束失败：\(message)")
        }
    }

    func toggleWhitelist(for process: ProcessMetric) {
        guard !process.isSystemProtected else { return }
        if let existingIndex = config.alertConfig.whitelist.firstIndex(where: {
            $0.matches(name: process.name, bundleId: process.bundleId)
        }) {
            config.alertConfig.whitelist.remove(at: existingIndex)
        } else {
            let entry = WhitelistEntry(
                id: UUID().uuidString,
                displayName: process.name,
                bundleId: process.bundleId,
                addedAt: Date()
            )
            config.alertConfig.whitelist.append(entry)
        }
        persistConfig()
        refreshWhitelistFlagsInCurrentMetrics()
    }

    func removeWhitelistEntry(id: String) {
        config.alertConfig.whitelist.removeAll { $0.id == id }
        persistConfig()
        refreshWhitelistFlagsInCurrentMetrics()
    }

    func highlightProcess(pid: Int32) {
        activeView = .main
        highlightedPID = pid
        highlightClearTask?.cancel()
        highlightClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.highlightedPID = nil
        }
    }

    // MARK: - Settings & Lifecycle Controls

    func syncLaunchAtLoginStatus() {
        let actualEnabled = (SMAppService.mainApp.status == .enabled)
        if config.preferences.launchAtLogin != actualEnabled {
            config.preferences.launchAtLogin = actualEnabled
            persistConfig()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            syncLaunchAtLoginStatus()
            if enabled && !config.preferences.launchAtLogin {
                launchAtLoginError = "需要在「系统设置 → 登录项与扩展」确认启用 CoolMac 开机启动"
            }
        } catch {
            syncLaunchAtLoginStatus()
            launchAtLoginError = "切换开机自启失败：\(error.localizedDescription)"
            logger.error("切换 SMAppService.mainApp 失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    func updateMenuBarStyle(_ style: MenuBarStyle) {
        let effectiveStyle: MenuBarStyle = (isFanlessMac && style == .iconTempAndRpm) ? .iconAndTemp : style
        config.preferences.menuBarStyle = effectiveStyle
        persistConfig()
        onStatusBarUpdate?()
    }

    func updateAlertConfig(_ updated: AlertAndWhitelistConfig) {
        var sanitized = updated
        sanitized.alertTempThresholdC = AlertCoordinator.clampTempThreshold(updated.alertTempThresholdC)
        sanitized.alertDurationSec = AlertCoordinator.clampDurationSec(updated.alertDurationSec)
        config.alertConfig = sanitized
        persistConfig()
    }

    /// 卸载后台特权 Helper：先拦截在途下发并归还系统自动温控，再注销 SMAppService.daemon 并切回只读降级态
    func confirmUninstallHelper() {
        showingUninstallHelperConfirm = false
        guard !isUninstallingHelper else { return }
        isUninstallingHelper = true
        lastHelperActionError = nil
        registerError = nil
        runtimeHelperError = nil
        consecutiveHelperErrors = 0

        // 使在途温控命令全部作废，防止卸载期间并发写入
        fanCommandGeneration &+= 1
        fanCommandTaskToken &+= 1
        desiredFanCommand = nil
        fanCommandTask?.cancel()
        fanCommandTask = nil

        Task { [weak self] in
            guard let self else { return }
            defer { self.isUninstallingHelper = false }

            if self.helperClient.serviceStatus == .enabled {
                do {
                    try await self.helperClient.restoreAutoControl()
                } catch {
                    self.logger.error("卸载前归还自动温控失败: \(error.localizedDescription, privacy: .public)")
                }
            }
            self.lastAppliedPercent = nil
            self.lastSentAutoRestore = true

            do {
                try await self.helperClient.unregisterDaemon()
                self.logger.notice("已卸载 CoolMac 后台温控服务 (SMAppService.daemon)")
            } catch {
                self.lastHelperActionError = "卸载服务失败：\(error.localizedDescription)"
                self.logger.error("卸载 SMAppService.daemon 失败: \(error.localizedDescription, privacy: .public)")
            }
            self.refreshHelperStatus()
            self.recomputeActiveBanner()
            self.onStatusBarUpdate?()
        }
    }

    func confirmResetDefaultConfig() {
        showingResetConfigConfirm = false
        launchAtLoginError = nil
        if SMAppService.mainApp.status == .enabled {
            do {
                try SMAppService.mainApp.unregister()
            } catch {
                launchAtLoginError = "取消开机自启失败：\(error.localizedDescription)"
                logger.error("恢复默认配置时取消 SMAppService.mainApp 失败: \(error.localizedDescription, privacy: .public)")
            }
        }
        config = PersistedConfig()
        lastTakeoverMode = .balanced
        syncLaunchAtLoginStatus()
        conflictDismissed = false
        persistConfig()
        refreshWhitelistFlagsInCurrentMetrics()
        recomputeActiveBanner()
        onStatusBarUpdate?()
        reapplyFanControlFromLatestSample()
    }

    // MARK: - Sampling Pipeline

    private func startSamplingTimer(immediate: Bool) {
        stopSamplingTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: immediate ? .now() : .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.triggerSampleTick()
        }
        timer.resume()
        samplingTimer = timer
    }

    private func stopSamplingTimer() {
        samplingTimer?.cancel()
        samplingTimer = nil
    }

    private func triggerSampleTick() {
        guard !isSleeping else { return }
        if isSamplingInFlight {
            pendingSampleRefresh = true
            return
        }
        isSamplingInFlight = true
        pendingSampleRefresh = false
        sampleTickCount &+= 1

        // Owner 拍板：折叠态默认 6 秒采进程以守住 <1% CPU；当核心温度 ≥80°C 或最大风扇负载 ≥80% 或浮窗展开时自动切回 2 秒
        let maxFanLoad = metrics.fans.map(\.loadPercent).max() ?? 0.0
        let isHighThermalLoad = (metrics.coreTempC ?? 0.0) >= 80.0 || maxFanLoad >= 80.0
        let shouldSampleProcesses = isPopoverVisible
            || !hasCompletedFirstProcessSample
            || isHighThermalLoad
            || (sampleTickCount % 3 == 1)

        if shouldSampleProcesses {
            cachedAppMetadata = buildRunningAppMetadata()
        }
        let appMetadata = cachedAppMetadata
        let thermalLevel = mapThermalState(ProcessInfo.processInfo.thermalState)
        let usesCustomSensor = metrics.helperAuthState == .authorized
            && (config.fanProfile.mode == .silent || config.fanProfile.mode == .balanced)
            && config.fanProfile.sensorId != PresetCurves.defaultSensorId
        let dieOnly = !isPopoverVisible && !usesCustomSensor
        let box = samplerBox

        samplerQueue.async { [weak self] in
            let tick = box.collectTick(
                appMetadata: appMetadata,
                thermalLevel: thermalLevel,
                dieSensorsOnly: dieOnly,
                includeProcesses: shouldSampleProcesses
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSamplingInFlight = false
                guard !self.isSleeping else {
                    self.pendingSampleRefresh = false
                    return
                }
                self.applyHardwareTick(tick, includedProcesses: shouldSampleProcesses)
                if self.pendingSampleRefresh {
                    self.pendingSampleRefresh = false
                    self.triggerSampleTick()
                }
            }
        }
    }

    private func applyHardwareTick(_ tick: RawHardwareTick, includedProcesses: Bool) {
        // 每 6 秒（3 拍）自动同步一次系统登录项状态，感知用户在系统设置中开启或关闭 CoolMac 开关
        if sampleTickCount % 3 == 1 {
            refreshHelperStatus()
        }

        // 风扇 SMC 读取连续 3 次失败标脏并记录日志，避免长期显示陈旧转速
        if tick.fanReadFailed {
            consecutiveFanReadFailures += 1
            logger.error("读取 SMC 风扇失败 (第 \(self.consecutiveFanReadFailures) 次): \(tick.fanReadErrorDescription ?? "未知错误", privacy: .public)")
            if consecutiveFanReadFailures >= 3 {
                isFanReadErrorActive = true
            }
        } else {
            consecutiveFanReadFailures = 0
            isFanReadErrorActive = false
            hasDetectedFansOnce = true
            metrics.fans = tick.fans
        }

        latestTempSnapshot = tick.tempSnapshot
        if isPopoverVisible || !tick.tempSnapshot.sensors.isEmpty {
            metrics.sensors = tick.tempSnapshot.sensors
        }
        metrics.cpuTotalPercent = tick.systemLoad.cpuTotalPercent
        metrics.memoryPressure = tick.systemLoad.memoryPressure
        metrics.memoryUsedBytes = tick.systemLoad.memoryUsedBytes
        metrics.memoryTotalBytes = tick.systemLoad.memoryTotalBytes
        metrics.swapUsedBytes = tick.systemLoad.swapUsedBytes
        isMemoryPressureHigh = tick.systemLoad.isMemoryPressureHigh

        // 1. 进程 60s 持续发热追踪与第三方冲突检测
        if includedProcesses {
            let aliveIdentities = Set(tick.processes.map(\.identity))
            for trackedIdentity in Array(terminateStates.keys) where !aliveIdentities.contains(trackedIdentity) {
                clearTerminateTracking(identity: trackedIdentity)
            }

            let topProcesses = processTracker.recordSample(
                now: tick.uptime,
                samples: tick.processes,
                whitelist: config.alertConfig.whitelist,
                thermalState: tick.thermalLevel,
                systemCpuPercent: tick.systemLoad.systemCpuPercent,
                terminateStates: terminateStates
            )
            hasCompletedFirstProcessSample = processTracker.hasCompletedFirstDelta
            metrics.topProcesses = topProcesses

            if isPopoverVisible {
                iconCache.prune(keeping: Set(topProcesses.map(\.pid)))
            }

            let detectedConflicts = conflictDetector.detectRunningConflictApps()
            metrics.conflictApps = detectedConflicts
            if detectedConflicts.isEmpty {
                conflictDismissed = false
            }
        }

        // 2. 温控核心状态机（未授权时按只读自动档仅监测核心温度；已授权且静音/均衡选用自定义传感器时传入对应读数）
        let engineOutput = evaluateFanEngine(now: tick.uptime, snapshot: tick.tempSnapshot)

        // 3. 满载高温告警状态机 + 本地系统通知（风扇读数标脏时传空数组，防旧高转速误触告警）
        let alertEval = alertCoordinator.evaluate(
            now: tick.uptime,
            coreTempC: tick.tempSnapshot.corePeakC,
            fans: isFanReadErrorActive ? [] : metrics.fans,
            topProcesses: metrics.topProcesses,
            config: config.alertConfig
        )
        activeAlertCulprit = alertEval.activeCulprit
        if alertEval.shouldSendNotification,
           let culprit = alertEval.activeCulprit,
           let coreTemp = tick.tempSnapshot.corePeakC {
            notificationManager.sendSustainedHighTempAlert(
                coreTempC: coreTemp,
                durationSec: config.alertConfig.alertDurationSec,
                culprit: culprit
            )
        }

        // 4. 计算顶部优先级提示条（P1 > P2 > P3 > P4 > P5）
        recomputeActiveBanner()

        // 5. 若有风扇且 Helper 可用，串行下发温控指令
        enqueueFanCommandIfAuthorized(engineOutput.command)

        // 6. 仅通知菜单栏做轻量刷新
        onStatusBarUpdate?()
    }

    /// 配置变更（切档/确认曲线/切换传感器）后仅重算温控，绝不驱动 ProcessTracker 产生伪短槽
    private func reapplyFanControlFromLatestSample() {
        guard !isSleeping, !isUninstallingHelper, let snapshot = latestTempSnapshot else { return }
        let output = evaluateFanEngine(now: ProcessInfo.processInfo.systemUptime, snapshot: snapshot)
        recomputeActiveBanner()
        enqueueFanCommandIfAuthorized(output.command)
        onStatusBarUpdate?()
    }

    private func evaluateFanEngine(now: TimeInterval, snapshot: TemperatureSnapshot) -> FanControlOutput {
        let profileForEngine: FanProfile
        let controlTempC: Double?
        if metrics.helperAuthState == .authorized {
            profileForEngine = config.fanProfile
            if (config.fanProfile.mode == .silent || config.fanProfile.mode == .balanced)
                && config.fanProfile.sensorId != PresetCurves.defaultSensorId {
                controlTempC = snapshot.sensors.first(where: { $0.id == config.fanProfile.sensorId })?.temperatureC
            } else {
                controlTempC = nil
            }
        } else {
            // 未授权只读态不篡改持久化配置，仅以自动档+默认核心传感器做 95°C 硬保护监测，避免自定义传感器缺失污染主读数
            var readOnlyProfile = config.fanProfile
            readOnlyProfile.mode = .auto
            readOnlyProfile.sensorId = PresetCurves.defaultSensorId
            profileForEngine = readOnlyProfile
            controlTempC = nil
        }

        let engineOutput = fanEngine.step(
            now: now,
            coreTempC: snapshot.corePeakC,
            controlTempC: controlTempC,
            batteryTempC: snapshot.batteryTempC,
            profile: profileForEngine
        )
        batteryTempC = snapshot.batteryTempC
        batteryFloorPercent = engineOutput.batteryFloorPercent
        isSensorErrorActive = engineOutput.sensorErrorActive
        metrics.coreTempC = engineOutput.sensorErrorActive ? nil : snapshot.corePeakC
        metrics.safetyOverrideActive = engineOutput.safetyOverrideActive
        return engineOutput
    }

    /// 单串行队列 + 代次校验下发 Helper 温控指令，杜绝并发逆序覆盖与卸载/休眠重入
    private func enqueueFanCommandIfAuthorized(_ command: FanControlCommand) {
        guard !isUninstallingHelper, !isSleeping else { return }
        guard !metrics.fans.isEmpty, helperClient.serviceStatus == .enabled else { return }

        desiredFanCommand = command
        fanCommandGeneration &+= 1
        guard fanCommandTask == nil else { return }

        fanCommandTaskToken &+= 1
        let taskToken = fanCommandTaskToken
        fanCommandTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.fanCommandTaskToken == taskToken {
                    self.fanCommandTask = nil
                }
            }

            while let nextCommand = self.desiredFanCommand {
                self.desiredFanCommand = nil
                let gen = self.fanCommandGeneration
                guard !self.isUninstallingHelper, !self.isSleeping else { return }
                guard self.helperClient.serviceStatus == .enabled else { return }

                switch nextCommand {
                case .restoreAuto:
                    self.helperClient.stopHeartbeat()
                    self.lastAppliedPercent = nil
                    if self.lastSentAutoRestore { continue }
                    do {
                        try await self.helperClient.restoreAutoControl()
                        guard gen == self.fanCommandGeneration else { continue }
                        self.lastSentAutoRestore = true
                        // 归还系统自动成功不代表手动控速已恢复，严禁清除 runtimeHelperError（避免 6s 闪烁振荡）
                        if self.runtimeHelperError == nil {
                            self.consecutiveHelperErrors = 0
                        }
                    } catch {
                        guard gen == self.fanCommandGeneration else { continue }
                        self.lastSentAutoRestore = false
                        self.recordRuntimeHelperError(error.localizedDescription)
                        self.logger.error("下发 restoreAutoControl 失败: \(error.localizedDescription, privacy: .public)")
                    }

                case .applyPercent(let percent):
                    self.lastSentAutoRestore = false
                    self.helperClient.startHeartbeat()
                    // 到达满速时即使差值不足 0.5%，也要下发精确的 100%。
                    if let last = self.lastAppliedPercent, abs(last - percent) < 0.5,
                       percent < 100 || last == 100 {
                        continue
                    }
                    do {
                        try await self.helperClient.applyFanPercent(percent)
                        guard gen == self.fanCommandGeneration else { continue }
                        self.lastAppliedPercent = percent
                        self.clearRuntimeHelperErrorIfNeeded()
                    } catch {
                        guard gen == self.fanCommandGeneration else { continue }
                        self.lastAppliedPercent = nil
                        self.recordRuntimeHelperError(error.localizedDescription)
                        self.logger.error("下发 applyFanPercent(\(percent)) 失败: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
    }

    private func recordRuntimeHelperError(_ message: String) {
        consecutiveHelperErrors += 1
        if consecutiveHelperErrors >= 2 {
            runtimeHelperError = message
            refreshHelperStatus()
        }
    }

    private func clearRuntimeHelperErrorIfNeeded() {
        consecutiveHelperErrors = 0
        if runtimeHelperError != nil {
            runtimeHelperError = nil
            refreshHelperStatus()
        }
    }

    private func recomputeActiveBanner() {
        // P1 > P2 > P3 > P4 > P5；无风扇机型不展示与风扇控速相关的 P1/P4/P5
        if !isFanlessMac && metrics.safetyOverrideActive {
            metrics.activeBanner = .safetyOverride95C
        } else if let culprit = activeAlertCulprit {
            metrics.activeBanner = .sustainedHighTempAlert(processName: culprit.name)
        } else if isSensorErrorActive {
            metrics.activeBanner = .sensorFailure
        } else if !isFanlessMac
                    && metrics.helperAuthState == .authorized
                    && !metrics.conflictApps.isEmpty
                    && config.fanProfile.mode != .auto
                    && !conflictDismissed {
            metrics.activeBanner = .thirdPartyConflict(apps: metrics.conflictApps)
        } else if !isFanlessMac && metrics.helperAuthState != .authorized {
            metrics.activeBanner = .helperUnavailable(metrics.helperAuthState)
        } else {
            metrics.activeBanner = nil
        }
    }

    // MARK: - Sleep / Wake & App Activation

    private func setupSleepWakeObserver() {
        let observer = SleepWakeObserver(
            onWillSleep: { [weak self] in
                self?.handleWillSleep()
            },
            onDidWake: { [weak self] in
                self?.handleDidWake()
            }
        )
        observer.start()
        self.sleepWakeObserver = observer
    }

    private func setupAppActiveObserver() {
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshHelperStatus()
                self?.syncLaunchAtLoginStatus()
            }
        }
    }

    private func handleWillSleep() {
        logger.notice("系统即将休眠：同步交还自动温控并暂停 2s 采样")
        isSleeping = true
        pendingSampleRefresh = false
        wakeResumeWorkItem?.cancel()
        wakeResumeWorkItem = nil
        fanCommandGeneration &+= 1
        fanCommandTaskToken &+= 1
        desiredFanCommand = nil
        fanCommandTask?.cancel()
        fanCommandTask = nil
        stopSamplingTimer()
        helperClient.stopHeartbeat()
        lastAppliedPercent = nil
        lastSentAutoRestore = true
        if helperClient.serviceStatus == .enabled {
            helperClient.restoreAutoControlSynchronously(timeoutSeconds: 1.5)
        }
    }

    private func handleDidWake() {
        logger.notice("系统唤醒：清窗复位并重建 HID 缓存，2 秒后平滑恢复采样")
        latestTempSnapshot = nil
        batteryTempC = nil
        batteryFloorPercent = nil
        fanEngine.resetForSleepWake()
        processTracker.resetForSleepWake()
        alertCoordinator.resetForSleepWake()
        let box = samplerBox
        samplerQueue.async {
            box.resetLoadBaseline()
            box.invalidateTemperatureCache()
        }
        hasCompletedFirstProcessSample = false
        isSensorErrorActive = false
        activeAlertCulprit = nil
        lastAppliedPercent = nil
        lastSentAutoRestore = false
        // 休眠唤醒后清除历史运行时控速错误，允许下一拍重新试探接管
        runtimeHelperError = nil
        consecutiveHelperErrors = 0
        refreshHelperStatus()
        recomputeActiveBanner()

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isSleeping = false
            self.startSamplingTimer(immediate: true)
        }
        wakeResumeWorkItem?.cancel()
        wakeResumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: item)
    }

    // MARK: - Helpers

    private func persistConfig() {
        configStore.save(config)
    }

    private func refreshWhitelistFlagsInCurrentMetrics() {
        let whitelist = config.alertConfig.whitelist
        metrics.topProcesses = metrics.topProcesses.map { proc in
            let isWL = whitelist.contains { $0.matches(name: proc.name, bundleId: proc.bundleId) }
            return ProcessMetric(
                identity: proc.identity,
                name: proc.name,
                bundleId: proc.bundleId,
                avgCpu60s: proc.avgCpu60s,
                liveCpu: proc.liveCpu,
                memoryBytes: proc.memoryBytes,
                isSystemProtected: proc.isSystemProtected,
                isWhitelisted: isWL,
                isThermalThrottleSynthetic: proc.isThermalThrottleSynthetic,
                terminateState: proc.terminateState
            )
        }
    }

    private func buildRunningAppMetadata() -> [Int32: RunningAppMetadata] {
        var map: [Int32: RunningAppMetadata] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            map[pid] = RunningAppMetadata(
                bundleId: app.bundleIdentifier,
                localizedName: app.localizedName
            )
        }
        return map
    }

    private func mapThermalState(_ state: ProcessInfo.ThermalState) -> SystemThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    private func scheduleTerminateTimeout(for identity: ProcessIdentity) {
        terminateTimeoutTasks[identity]?.cancel()
        terminateTimeoutTasks[identity] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.terminator.isProcessAlive(identity: identity) {
                self.terminateStates[identity] = .timedOut
                self.updateProcessTerminateStateInMetrics(identity: identity, state: .timedOut)
            } else {
                self.clearTerminateTracking(identity: identity)
            }
        }
    }

    private func clearTerminateTracking(identity: ProcessIdentity) {
        terminateTimeoutTasks[identity]?.cancel()
        terminateTimeoutTasks.removeValue(forKey: identity)
        terminateStates.removeValue(forKey: identity)
    }

    private func updateProcessTerminateStateInMetrics(identity: ProcessIdentity, state: TerminateState) {
        guard let idx = metrics.topProcesses.firstIndex(where: { $0.identity == identity }) else { return }
        let old = metrics.topProcesses[idx]
        metrics.topProcesses[idx] = ProcessMetric(
            identity: old.identity,
            name: old.name,
            bundleId: old.bundleId,
            avgCpu60s: old.avgCpu60s,
            liveCpu: old.liveCpu,
            memoryBytes: old.memoryBytes,
            isSystemProtected: old.isSystemProtected,
            isWhitelisted: old.isWhitelisted,
            isThermalThrottleSynthetic: old.isThermalThrottleSynthetic,
            terminateState: state
        )
    }

    private func showProcessToast(_ message: String) {
        processToastMessage = message
        toastClearTask?.cancel()
        toastClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            self?.processToastMessage = nil
        }
    }
}
