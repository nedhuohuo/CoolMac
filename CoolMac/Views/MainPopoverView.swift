import SwiftUI
import CoolMacCore

/// 360pt 固定宽主浮窗根容器：顶部优先级提示条 + 硬件/温控/发热榜 + 底部栏 + 浮窗内焦点隔离确认遮罩
struct MainPopoverView: View {
    let store: CoolMacStore
    let onRequestClose: () -> Void
    let onRequestQuit: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var hasActiveOverlay: Bool {
        store.pendingForceTerminate != nil
            || store.showingAuthGuide
            || store.showingUninstallHelperConfirm
            || store.showingResetConfigConfirm
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                switch store.activeView {
                case .main:
                    mainContent
                case .whitelist:
                    WhitelistView(store: store, enableEscapeBack: !hasActiveOverlay)
                case .settings:
                    SettingsView(store: store, enableEscapeBack: !hasActiveOverlay)
                case .curveSettings:
                    CurveSettingsView(store: store, enableEscapeBack: !hasActiveOverlay)
                }
            }
            // 确认遮罩弹出时隔离底层焦点与 VoiceOver 穿透
            .disabled(hasActiveOverlay)
            .accessibilityHidden(hasActiveOverlay)

            if store.activeView == .main && !hasActiveOverlay {
                // 主面板无遮罩态绑定 Esc 关闭浮窗，与遮罩取消、二级页返回组成严格三级 Esc
                Button("") {
                    onRequestClose()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }

            if let target = store.pendingForceTerminate {
                ConfirmCardOverlay(
                    title: "强制结束「\(target.name)」？",
                    message: "强制结束会立即终止该进程，可能导致未保存的数据丢失。",
                    cancelTitle: "取消",
                    confirmTitle: "强制结束",
                    isDestructive: true,
                    onCancel: { store.cancelForceTerminate() },
                    onConfirm: { store.confirmForceTerminate() }
                )
            } else if store.showingAuthGuide {
                ConfirmCardOverlay(
                    title: "启用后台风扇控制服务",
                    message: "写入 Apple Silicon 风扇目标转速需要开启 CoolMac 官方后台服务（SMAppService）。点击下方按钮后，请在「系统设置 → 通用 → 登录项与扩展」打开 CoolMac 开关。未开启前仍可正常使用只读监控与进程止血。",
                    cancelTitle: "暂不开启",
                    confirmTitle: "前往系统设置开启",
                    isDestructive: false,
                    onCancel: { store.showingAuthGuide = false },
                    onConfirm: { store.requestHelperAuthorization() }
                )
            } else if store.showingUninstallHelperConfirm {
                ConfirmCardOverlay(
                    title: "卸载后台温控服务？",
                    message: "将先交还 macOS 系统自动温控，再注销 CoolMac 后台服务并切换为只读监控模式。后续可随时重新授权启用。",
                    cancelTitle: "取消",
                    confirmTitle: "确认卸载",
                    isDestructive: true,
                    onCancel: { store.showingUninstallHelperConfirm = false },
                    onConfirm: { store.confirmUninstallHelper() }
                )
            } else if store.showingResetConfigConfirm {
                ConfirmCardOverlay(
                    title: "恢复默认配置？",
                    message: "将重置温控模式与各档曲线、告警阈值、菜单栏样式与白名单为初始默认值。",
                    cancelTitle: "取消",
                    confirmTitle: "确认重置",
                    isDestructive: true,
                    onCancel: { store.showingResetConfigConfirm = false },
                    onConfirm: { store.confirmResetDefaultConfig() }
                )
            }
        }
        .frame(width: 360)
        .background(popoverBackground)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.activeView)
        .onExitCommand {
            handleEscapeKey()
        }
    }

    @ViewBuilder
    private var popoverBackground: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            Rectangle().fill(.regularMaterial)
        }
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                if let banner = store.metrics.activeBanner {
                    priorityBannerView(banner)
                }

                HardwareOverviewCard(store: store)

                if !store.isFanlessMac {
                    FanControlCard(store: store)
                }

                TopProcessesCard(store: store)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            footerToolbar
        }
    }

    private var footerToolbar: some View {
        HStack(spacing: 12) {
            Button {
                store.activeView = .whitelist
            } label: {
                Label("白名单(\(store.config.alertConfig.whitelist.count))", systemImage: "shield")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("白名单管理，当前 \(store.config.alertConfig.whitelist.count) 项")

            Button {
                store.activeView = .settings
            } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开设置")

            Spacer()

            Button {
                onRequestQuit()
            } label: {
                Label("退出 CoolMac", systemImage: "power")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出 CoolMac")
            .accessibilityHint("退出前立即交还 macOS 系统自动温控")
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    // MARK: - Top Priority Banner (P1 > P2 > P3 > P4 > P5)

    @ViewBuilder
    private func priorityBannerView(_ banner: BannerState) -> some View {
        switch banner {
        case .safetyOverride95C:
            if store.metrics.helperAuthState == .authorized {
                bannerCard(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    title: "已触发 95°C 高温硬保护",
                    detail: "已强制拉满风扇至 100%，降至 85°C 以下自动恢复原模式。"
                ) {
                    EmptyView()
                }
            } else {
                // 未授权只读态如实告知无法拉满风扇并提供授权入口
                let isApproval = (store.metrics.helperAuthState == .requiresApproval)
                bannerCard(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    title: "核心温度持续 ≥95°C（未授权无法控速）",
                    detail: "已触发高温红线，但当前处于只读态无法强制拉满风扇，请尽快授权或排查高负载进程。"
                ) {
                    Button(isApproval ? "前往开启" : "启用风扇控制") {
                        if isApproval {
                            store.openLoginItemsSettings()
                        } else {
                            store.showingAuthGuide = true
                        }
                    }
                    .controlSize(.mini)
                }
            }

        case .sustainedHighTempAlert(let processName):
            bannerCard(
                icon: "flame.fill",
                color: .red,
                title: "风扇已满载但温度仍持续过高",
                detail: "主要发热来源：\(processName)，建议下方退出或加入白名单。"
            ) {
                if let culprit = store.activeAlertCulprit {
                    Button("定位") {
                        store.highlightProcess(pid: culprit.pid)
                    }
                    .controlSize(.mini)
                    .accessibilityLabel("高亮定位发热进程 \(culprit.name)")
                }
            }

        case .sensorFailure:
            let isFullSpeedActive = !store.isFanlessMac
                && store.metrics.helperAuthState == .authorized
                && store.config.fanProfile.mode == .fullSpeed
            bannerCard(
                icon: "exclamationmark.circle.fill",
                color: .orange,
                title: "传感器读数暂时异常",
                detail: isFullSpeedActive
                    ? "极速散热将继续保持 100% 满速，待传感器读数恢复。"
                    : "已丢弃异常采样并交还 macOS 系统自动温控，恢复后自动接管。"
            ) {
                EmptyView()
            }

        case .thirdPartyConflict(let apps):
            bannerCard(
                icon: "exclamationmark.triangle.fill",
                color: .orange,
                title: "检测到 \(apps.joined(separator: " / ")) 正在运行",
                detail: "可能争抢风扇控制权，建议退出第三方软件或切为自动。"
            ) {
                HStack(spacing: 6) {
                    Button("切为系统自动") {
                        store.selectFanMode(.auto)
                    }
                    .controlSize(.mini)
                    Button("忽略提示") {
                        store.dismissConflictBanner()
                    }
                    .controlSize(.mini)
                }
            }

        case .helperUnavailable(let state):
            switch state {
            case .requiresApproval:
                bannerCard(
                    icon: "lock.shield.fill",
                    color: .orange,
                    title: "待在系统设置开启 CoolMac 后台温控",
                    detail: "请前往「系统设置 → 通用 → 登录项与扩展」打开 CoolMac 开关。"
                ) {
                    Button("前往开启") {
                        store.openLoginItemsSettings()
                    }
                    .controlSize(.mini)
                }

            case .unauthorized:
                bannerCard(
                    icon: "lock.shield.fill",
                    color: .accentColor,
                    title: "尚未授权风扇控制 · 当前为只读监控",
                    detail: "监控与发热排障可正常使用；开启后台服务后可解锁 3 档动态调速与曲线微调。"
                ) {
                    Button("启用风扇控制") {
                        store.showingAuthGuide = true
                    }
                    .controlSize(.mini)
                }

            case .error(let reason):
                bannerCard(
                    icon: "exclamationmark.shield.fill",
                    color: .orange,
                    title: "后台温控服务异常 · 当前只读监控",
                    detail: reason
                ) {
                    if store.isRuntimeHelperErrorActive {
                        Button("重试控速") {
                            store.retryFanControl()
                        }
                        .controlSize(.mini)
                    } else {
                        Button("重新授权") {
                            store.requestHelperAuthorization()
                        }
                        .controlSize(.mini)
                    }
                }

            case .authorized:
                EmptyView()
            }
        }
    }

    private func bannerCard<Actions: View>(
        icon: String,
        color: Color,
        title: String,
        detail: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(color)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(color)
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            actions()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(color.opacity(contrast == .increased ? 0.7 : 0.35), lineWidth: contrast == .increased ? 1 : 0.5)
        )
        .accessibilityElement(children: .contain)
    }

    private func handleEscapeKey() {
        if store.pendingForceTerminate != nil {
            store.cancelForceTerminate()
        } else if store.showingAuthGuide {
            store.showingAuthGuide = false
        } else if store.showingUninstallHelperConfirm {
            store.showingUninstallHelperConfirm = false
        } else if store.showingResetConfigConfirm {
            store.showingResetConfigConfirm = false
        } else if store.activeView == .curveSettings {
            store.activeView = .settings
        } else if store.activeView != .main {
            store.activeView = .main
        } else {
            onRequestClose()
        }
    }
}

/// 浮窗内二次确认轻浮层（弹出时默认聚焦安全的取消按钮，Esc 仅关闭当前遮罩）
private struct ConfirmCardOverlay: View {
    let title: String
    let message: String
    let cancelTitle: String
    let confirmTitle: String
    let isDestructive: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var cancelFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(.system(size: 11.2))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    Button(cancelTitle, action: onCancel)
                        .keyboardShortcut(.cancelAction)
                        .focused($cancelFocused)

                    if isDestructive {
                        Button(confirmTitle, action: onConfirm)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(.isButton)
                    } else {
                        Button(confirmTitle, action: onConfirm)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(14)
            .frame(width: 312)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.9 : 0.4), lineWidth: 1)
            )
            .shadow(radius: 12)
            .accessibilityElement(children: .contain)
        }
        .onAppear {
            cancelFocused = true
        }
    }
}
