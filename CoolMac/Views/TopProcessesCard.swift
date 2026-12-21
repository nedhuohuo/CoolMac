import SwiftUI
import CoolMacCore

/// 60 秒持续发热元凶 Top 5 列表卡片（覆盖普通行、退出中、5s 超时待强杀、白名单、系统保护、kernel_task 热节流、骨架屏与空态）
struct TopProcessesCard: View {
    let store: CoolMacStore

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("持续发热元凶 Top 5")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("60s 平均 CPU")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }

            if !store.hasCompletedFirstProcessSample {
                loadingSkeleton
            } else if store.metrics.topProcesses.isEmpty {
                emptyCoolState
            } else {
                VStack(spacing: 6) {
                    ForEach(store.metrics.topProcesses) { proc in
                        processRow(proc)
                    }
                }
            }

            if let toast = store.processToastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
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

    private var loadingSkeleton: some View {
        VStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 110, height: 10)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 80, height: 8)
                    }
                    Spacer()
                }
                .padding(.vertical, 3)
            }
        }
    }

    private var emptyCoolState: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("当前无持续高负载进程")
                    .font(.system(size: 11.5, weight: .medium))
                Text("最近 60 秒系统运行凉爽平稳")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }

    private func processRow(_ proc: ProcessMetric) -> some View {
        let isHighlighted = store.highlightedPID == proc.pid
        let isTimedOut = proc.terminateState == .timedOut

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                processIconView(proc)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(proc.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if proc.isSystemProtected {
                            capsuleBadge("系统保护", color: .secondary)
                        } else if proc.isWhitelisted {
                            capsuleBadge("白名单", color: .accentColor)
                        }
                        if isTimedOut {
                            capsuleBadge("未响应", color: .orange)
                        }
                    }

                    if proc.isThermalThrottleSynthetic {
                        Text("系统热节流态")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    } else {
                        Text(subMetricsText(proc))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let avg = proc.avgCpu60s {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(String(format: "%.0f%%", avg))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(cpuValueColor(avg))

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(cpuValueColor(avg))
                                    .frame(width: max(2, geo.size.width * min(avg / 200.0, 1.0)))
                            }
                        }
                        .frame(width: 34, height: 3)
                    }
                }

                if !proc.isSystemProtected {
                    actionControls(for: proc)
                }
            }

            if proc.name == "kernel_task" {
                Text("系统正在通过热节流保护硬件，请检查下方高负载应用、充电状态或散热通风口，勿尝试结束此进程。")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isTimedOut ? Color.orange.opacity(0.10) : (isHighlighted ? Color.red.opacity(0.10) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isHighlighted ? Color.red.opacity(0.85) : (isTimedOut ? Color.orange.opacity(0.6) : Color.clear),
                    lineWidth: isHighlighted ? 1.5 : 1
                )
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isHighlighted)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rowAccessibilitySummary(proc))
    }

    @ViewBuilder
    private func processIconView(_ proc: ProcessMetric) -> some View {
        if let nsImage = store.processIcon(for: proc.pid) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 24, height: 24)
        } else {
            Image(systemName: proc.isSystemProtected ? "gearshape.fill" : "app.fill")
                .font(.system(size: 13))
                .foregroundStyle(proc.isSystemProtected ? Color.secondary : Color.accentColor)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }

    private func actionControls(for proc: ProcessMetric) -> some View {
        HStack(spacing: 4) {
            Button {
                store.toggleWhitelist(for: proc)
            } label: {
                Image(systemName: proc.isWhitelisted ? "shield.fill" : "shield")
                    .font(.system(size: 11.5))
                    .foregroundStyle(proc.isWhitelisted ? Color.accentColor : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(proc.isWhitelisted ? "将 \(proc.name) 移出白名单" : "将 \(proc.name) 加入白名单")

            switch proc.terminateState {
            case .idle:
                Button("退出") {
                    store.terminateGracefully(proc)
                }
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .buttonStyle(.plain)
                .accessibilityLabel("温和退出 \(proc.name)")

            case .terminating:
                Text("退出中…")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            case .timedOut:
                Button("强制结束") {
                    store.requestForceTerminate(proc)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .buttonStyle(.plain)
                .accessibilityLabel("强制结束 \(proc.name)")
            }
        }
    }

    private func capsuleBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func subMetricsText(_ proc: ProcessMetric) -> String {
        let liveText = proc.liveCpu.map { String(format: "实时 %.0f%%", $0) } ?? "实时 --%"
        let memText = formatMemory(proc.memoryBytes)
        return "\(liveText) · \(memText)"
    }

    private func formatMemory(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 {
            return String(format: "%.1f GB", Double(bytes) / 1_073_741_824.0)
        }
        return String(format: "%.0f MB", Double(bytes) / 1_048_576.0)
    }

    private func cpuValueColor(_ avg: Double) -> Color {
        if avg >= 150 { return .red }
        if avg >= 80 { return .orange }
        return .primary
    }

    private func rowAccessibilitySummary(_ proc: ProcessMetric) -> String {
        if proc.isThermalThrottleSynthetic {
            return "\(proc.name)，系统保护进程，系统热节流态"
        }
        let avgText = proc.avgCpu60s.map { String(format: "60 秒平均 CPU %.0f 百分比", $0) } ?? ""
        let roleText = proc.isSystemProtected ? "系统保护" : (proc.isWhitelisted ? "已加白名单" : "")
        return [proc.name, roleText, avgText].filter { !$0.isEmpty }.joined(separator: "，")
    }
}
