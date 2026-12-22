import SwiftUI
import CoolMacCore

/// 二级视图：设置页（开机自启 SMAppService.mainApp / 菜单栏样式 / 温控曲线与暂停接管 / 告警阈值与拒权提示 / Helper 授权与卸载 / 恢复默认）
struct SettingsView: View {
    let store: CoolMacStore
    var enableEscapeBack: Bool = true

    @Environment(\.colorSchemeContrast) private var contrast

    private var borderOpacity: Double {
        contrast == .increased ? 0.95 : 0.6
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            VStack(spacing: 10) {
                generalAndMenuBarSection
                if !store.isFanlessMac {
                    fanControlSection
                }
                alertSection
                helperSection

                HStack {
                    Button("恢复默认配置") {
                        store.showingResetConfigConfirm = true
                    }
                    .controlSize(.small)
                    .accessibilityHint("打开确认浮层，恢复全部默认曲线、告警与偏好设置")

                    Spacer()

                    Text("CoolMac 0.1 · 零网络访问")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var headerBar: some View {
        HStack {
            Button {
                store.activeView = .main
            } label: {
                Label("返回", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回主面板")
            .modifier(OptionalCancelShortcutModifier(enabled: enableEscapeBack))

            Spacer()

            Text("设置")
                .font(.system(size: 12.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Color.clear.frame(width: 44, height: 1)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var generalAndMenuBarSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("开机自动启动", isOn: Binding(
                get: { store.config.preferences.launchAtLogin },
                set: { store.setLaunchAtLogin($0) }
            ))
            .font(.system(size: 11.5, weight: .semibold))
            .accessibilityHint("使用 macOS 登录项在开机时自动启动 CoolMac")

            if let errorMsg = store.launchAtLoginError {
                Text(errorMsg)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Text("菜单栏显示样式")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            Picker("菜单栏显示样式", selection: Binding(
                get: {
                    let current = store.config.preferences.menuBarStyle
                    return (store.isFanlessMac && current == .iconTempAndRpm) ? .iconAndTemp : current
                },
                set: { store.updateMenuBarStyle($0) }
            )) {
                Text("仅图标").tag(MenuBarStyle.iconOnly)
                Text("图标+温度").tag(MenuBarStyle.iconAndTemp)
                if !store.isFanlessMac {
                    Text("图标+温度+转速").tag(MenuBarStyle.iconTempAndRpm)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("菜单栏显示样式")
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var fanControlSection: some View {
        let isUnauthorized = store.metrics.helperAuthState != .authorized
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                store.activeView = .curveSettings
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("温控曲线配置")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("微调「日常静音」与「均衡散热」的温度-转速曲线")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("温控曲线配置")
            .accessibilityHint("进入二级页面微调日常静音与均衡散热的温度转速曲线")

            Divider()

            Toggle("暂停风扇接管（交还系统自动）", isOn: Binding(
                get: { isUnauthorized ? true : store.config.fanProfile.mode == .auto },
                set: { store.setAutoTakeoverPaused($0) }
            ))
            .font(.system(size: 11.5, weight: .semibold))
            .disabled(isUnauthorized)

            if isUnauthorized {
                Text(
                    store.isRuntimeHelperErrorActive
                        ? "后台控速异常时已临时回退系统自动控速，可点击下方「重试控速」恢复"
                        : "未授权后台服务时默认由 macOS 系统自动控速"
                )
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var alertSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("满载仍高温主动告警", isOn: Binding(
                get: { store.config.alertConfig.alertEnabled },
                set: { enabled in
                    var next = store.config.alertConfig
                    next.alertEnabled = enabled
                    store.updateAlertConfig(next)
                }
            ))
            .font(.system(size: 11.5, weight: .semibold))

            if store.isNotificationPermissionDenied {
                Text("系统通知权限未开启，当前仅菜单栏与浮窗内红标提示")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("触发温度阈值")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Stepper(
                    value: Binding(
                        get: { store.config.alertConfig.alertTempThresholdC },
                        set: { value in
                            var next = store.config.alertConfig
                            next.alertTempThresholdC = value
                            store.updateAlertConfig(next)
                        }
                    ),
                    in: AlertCoordinator.tempThresholdRange,
                    step: AlertCoordinator.tempThresholdStep
                ) {
                    Text("\(Int(store.config.alertConfig.alertTempThresholdC.rounded()))°C")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
                .controlSize(.small)
                .accessibilityLabel("满载告警触发温度阈值")
                .accessibilityValue("\(Int(store.config.alertConfig.alertTempThresholdC.rounded())) 摄氏度")
                .accessibilityHint("可调范围 70 至 92 摄氏度，步进 1 摄氏度")
            }

            HStack {
                Text("持续时长阈值")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Stepper(
                    value: Binding(
                        get: { store.config.alertConfig.alertDurationSec },
                        set: { value in
                            var next = store.config.alertConfig
                            next.alertDurationSec = value
                            store.updateAlertConfig(next)
                        }
                    ),
                    in: AlertCoordinator.durationRange,
                    step: AlertCoordinator.durationStep
                ) {
                    Text("\(Int(store.config.alertConfig.alertDurationSec.rounded())) 秒")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
                .controlSize(.small)
                .accessibilityLabel("满载告警持续时长阈值")
                .accessibilityValue("\(Int(store.config.alertConfig.alertDurationSec.rounded())) 秒")
                .accessibilityHint("可调范围 30 至 300 秒，步进 30 秒")
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var helperSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("后台温控服务 (Helper)")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Text(helperStatusLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(helperStatusColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(helperStatusColor.opacity(0.14), in: Capsule())
            }

            Text("退出 App 立即归还系统温控；异常崩溃 10 秒内心跳超时自动交还。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            if let err = store.lastHelperActionError {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if store.isRuntimeHelperErrorActive {
                    Button("重试控速") {
                        store.retryFanControl()
                    }
                    .controlSize(.small)
                } else {
                    Button(store.metrics.helperAuthState == .requiresApproval ? "前往系统设置开启" : "重新授权") {
                        if store.metrics.helperAuthState == .requiresApproval {
                            store.openLoginItemsSettings()
                        } else {
                            store.requestHelperAuthorization()
                        }
                    }
                    .controlSize(.small)
                }

                if store.metrics.helperAuthState == .authorized
                    || store.metrics.helperAuthState == .requiresApproval
                    || store.isRuntimeHelperErrorActive {
                    Button("卸载后台控速服务") {
                        store.showingUninstallHelperConfirm = true
                    }
                    .controlSize(.small)
                    .disabled(store.isUninstallingHelper)
                    .accessibilityHint("先交还系统自动温控，再卸载后台 Helper 服务并切换为只读监控")
                }

                Spacer()
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(borderOpacity), lineWidth: contrast == .increased ? 1 : 0.5)
    }

    private var helperStatusLabel: String {
        switch store.metrics.helperAuthState {
        case .authorized: return "已授权"
        case .requiresApproval: return "待在登录项开启"
        case .unauthorized: return "未授权"
        case .error: return "服务异常"
        }
    }

    private var helperStatusColor: Color {
        switch store.metrics.helperAuthState {
        case .authorized: return .green
        case .requiresApproval: return .orange
        case .unauthorized: return .secondary
        case .error: return .red
        }
    }
}
