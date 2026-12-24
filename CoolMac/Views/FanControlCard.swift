import SwiftUI
import CoolMacCore

/// 温控模式 3 档分段切换卡片（日常静音 / 均衡散热 / 极速散热；未授权时只读锁定，点击唤起授权引导）
struct FanControlCard: View {
    let store: CoolMacStore

    @Environment(\.colorSchemeContrast) private var contrast

    private var isLocked: Bool {
        store.metrics.helperAuthState != .authorized
    }

    /// 锁定只读态在展示层统一呈现系统自动（不篡改持久化的 config.fanProfile.mode）
    private var displayMode: FanMode {
        isLocked ? .auto : store.config.fanProfile.mode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("温控模式")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                statusBadge
            }

            modeSegmentedBar
                .opacity(isLocked ? 0.52 : 1.0)

            Text(footerDescription)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.95 : 0.6), lineWidth: contrast == .increased ? 1 : 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    @ViewBuilder
    private var statusBadge: some View {
        if store.isRuntimeHelperErrorActive {
            Label("控速异常 · 只读回退", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.orange)
        } else if isLocked {
            Label("未授权 · 只读锁定", systemImage: "lock.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.orange)
        } else if displayMode == .auto {
            Text("系统自动 · 已暂停接管")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
        } else if displayMode == .fullSpeed {
            Text("恒定 100% 满速")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.orange)
        } else {
            let smoothing = Int(store.config.fanProfile.smoothingWindowSec.rounded())
            let hysteresis = Int(store.config.fanProfile.hysteresisDeltaC.rounded())
            Text("\(smoothing)s 平滑 · \(hysteresis)°C 迟滞")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
        }
    }

    private var modeSegmentedBar: some View {
        HStack(spacing: 3) {
            ForEach(FanMode.mainPanelModes, id: \.self) { mode in
                let selected = (displayMode == mode)
                Button {
                    store.selectFanMode(mode)
                } label: {
                    Text(mode.displayName)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? Color.accentColor : Color.clear)
                        )
                        .foregroundStyle(selected ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("温控模式：\(mode.displayName)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(
                    store.isRuntimeHelperErrorActive
                        ? "控速异常，点击重新尝试接管"
                        : (isLocked ? "未授权，点击查看后台服务授权引导" : modeDescription(mode))
                )
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
    }

    /// 控速异常/未授权时区分展示回退说明；已授权时展示当前档位说明
    private var footerDescription: String {
        if store.isRuntimeHelperErrorActive {
            return "后台温控服务写入异常，已临时回退至 macOS 原生 SMC 自动温控；点击上方任意模式或顶部「重试控速」可重新尝试接管。"
        }
        if isLocked {
            return "当前未授权后台控速服务，由 macOS 原生 SMC 自动温控（无法强制控速或触发 95°C 满速保护），点击上方任意模式可查看授权引导。"
        }
        return modeDescription(displayMode)
    }

    private func modeDescription(_ mode: FanMode) -> String {
        switch mode {
        case .auto:
            return "当前已暂停接管，由 macOS 原生 SMC 自动温控（点击上方任意模式恢复接管；95°C 仍强制满速保护）。"
        case .silent:
            return curveSummary(prefix: "静音优先", curve: store.config.fanProfile.curve(for: .silent))
        case .balanced:
            return curveSummary(prefix: "均衡散热", curve: store.config.fanProfile.curve(for: .balanced))
        case .fullSpeed:
            return "立即恒定 100% 全速散热，快速压低机身与核心温度；切换模式或退出 App 立即恢复。"
        }
    }

    private func curveSummary(prefix: String, curve: [CurvePoint]) -> String {
        guard let first = curve.first, let last = curve.last else {
            return "\(prefix)（可在「设置」微调曲线）。"
        }
        let startTemp = Int(first.tempC.rounded())
        let startPct = Int(first.fanPercent.rounded())
        let endTemp = Int(last.tempC.rounded())
        let endPct = Int(last.fanPercent.rounded())
        let endText = endPct >= 100 ? "\(endTemp)°C 满速" : "\(endTemp)°C 达 \(endPct)%"
        let summary = "\(prefix) · \(startTemp)°C 为 \(startPct)%，\(endText)。"
        guard store.batteryTempC != nil else { return summary }
        return summary + "主温度与电池温度分别计算，取较高转速。"
    }
}
