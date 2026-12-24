import SwiftUI
import CoolMacCore

/// 硬件概览卡片：SoC 核心温度 + 双/单/无风扇自适应 + CPU & 内存压力/Swap
struct HardwareOverviewCard: View {
    let store: CoolMacStore

    @Environment(\.colorSchemeContrast) private var contrast

    private var borderOpacity: Double {
        contrast == .increased ? 0.95 : 0.6
    }

    var body: some View {
        VStack(spacing: 10) {
            if store.isFanlessMac {
                fanlessTemperatureRow
            } else {
                HStack(alignment: .center, spacing: 12) {
                    temperatureHeroBlock
                        .frame(width: 112, alignment: .leading)

                    Divider()
                        .frame(height: store.metrics.fans.count > 1 ? 66 : 44)

                    fansColumn
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if let battery = store.batteryTempC {
                HStack(spacing: 5) {
                    Label("电池温度", systemImage: "battery.75percent")
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1f°C", battery))
                        .monospacedDigit()
                    Spacer()
                    if let floor = store.batteryFloorPercent, !store.isRuntimeHelperErrorActive, !store.isFanlessMac {
                        Text(String(format: "电池调速 · 至少 %.0f%%", floor))
                            .foregroundStyle(.orange)
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .accessibilityElement(children: .combine)
            }

            Divider()

            systemLoadRow
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(borderOpacity), lineWidth: contrast == .increased ? 1 : 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    private var temperatureHeroBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("SoC 核心温度")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(formattedCoreTemp)
                    .font(.system(size: 28, weight: .bold).monospacedDigit())
                    .tracking(-0.5)
                    .foregroundStyle(tempTintColor)
                Text("°C")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            temperatureBadge
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("SoC 核心温度")
        .accessibilityValue("\(formattedCoreTemp) 摄氏度，\(temperatureBadgeInfo.0)")
    }

    private var fanlessTemperatureRow: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(formattedCoreTemp)
                    .font(.system(size: 26, weight: .bold).monospacedDigit())
                    .foregroundStyle(tempTintColor)
                Text("°C")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("SoC 核心温度")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    temperatureBadge
                    Text("无风扇机型")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
            }
            Spacer()
        }
    }

    private var temperatureBadge: some View {
        let (label, color) = temperatureBadgeInfo
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }

    private var fansColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.metrics.fans.isEmpty {
                if store.isFanReadErrorActive {
                    HStack {
                        Text("系统风扇")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("-- RPM")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("系统风扇")
                    .accessibilityValue("读数暂不可用")
                } else {
                    Text("正在读取风扇状态…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(store.metrics.fans) { fan in
                    fanRow(fan)
                }
            }
        }
    }

    private func fanRow(_ fan: FanMetric) -> some View {
        let label = store.metrics.fans.count == 1 ? "系统风扇" : fan.name
        let isError = store.isFanReadErrorActive
        let load = isError ? 0.0 : fan.loadPercent
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(isError ? "-- RPM" : "\(Int(fan.currentRPM.rounded())) RPM")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isError ? .secondary : .primary)
                Text(isError ? "--%" : "\(Int(load.rounded()))%")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 30, alignment: .trailing)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(load >= 90 ? Color.orange : Color.accentColor)
                        .frame(width: max(0, geo.size.width * min(max(load / 100.0, 0), 1)))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(isError ? "读数暂不可用" : "\(Int(fan.currentRPM.rounded())) 转每分，负载 \(Int(load.rounded())) 百分比")
    }

    private var systemLoadRow: some View {
        HStack(alignment: .top, spacing: 12) {
            // CPU 总占用
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("CPU 占用")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.0f%%", store.metrics.cpuTotalPercent))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(store.metrics.cpuTotalPercent >= 80 ? Color.orange : Color.accentColor)
                            .frame(width: max(0, geo.size.width * min(store.metrics.cpuTotalPercent / 100.0, 1)))
                    }
                }
                .frame(height: 4)
            }
            .frame(width: 112)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("整机 CPU 占用")
            .accessibilityValue(String(format: "%.0f 百分比", store.metrics.cpuTotalPercent))

            // 内存压力 + 已用/总量 + Swap
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text("内存压力")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        Circle()
                            .fill(memoryPressureColor)
                            .frame(width: 6, height: 6)
                        Text(memoryPressureLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(memoryPressureColor)
                    }
                    Spacer()
                    if store.isMemoryPressureHigh {
                        Text("内存压力过高")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.14), in: Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text("\(formatBytesGB(store.metrics.memoryUsedBytes)) / \(formatBytesGB(store.metrics.memoryTotalBytes))")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("Swap \(formatBytesCompact(store.metrics.swapUsedBytes))")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("内存压力与交换空间")
            .accessibilityValue("\(memoryPressureLabel)，已用 \(formatBytesGB(store.metrics.memoryUsedBytes))，共 \(formatBytesGB(store.metrics.memoryTotalBytes))，Swap \(formatBytesCompact(store.metrics.swapUsedBytes))\(store.isMemoryPressureHigh ? "，内存压力过高" : "")")
        }
    }

    private var formattedCoreTemp: String {
        guard let temp = store.metrics.coreTempC, temp.isFinite else { return "--" }
        return "\(Int(temp.rounded()))"
    }

    private var tempTintColor: Color {
        if !store.isFanlessMac && store.metrics.safetyOverrideActive { return .red }
        guard let temp = store.metrics.coreTempC else {
            return store.isSensorErrorActive ? .orange : .secondary
        }
        if temp >= 95 { return .red }
        if temp >= 85 { return .orange }
        return .primary
    }

    private var temperatureBadgeInfo: (String, Color) {
        if !store.isFanlessMac && store.metrics.safetyOverrideActive {
            return ("95°C 保护中", .red)
        }
        guard let temp = store.metrics.coreTempC else {
            return store.isSensorErrorActive ? ("读数异常", .orange) : ("采样中", .secondary)
        }
        // 对齐 UI 规范 4.1：<85°C 均为正常态，≥85°C 进入橙色预警，≥95°C 红色高温
        if temp >= 95 { return ("高温红线", .red) }
        if temp >= 85 { return ("高温预警", .orange) }
        return ("散热平稳", .green)
    }

    private var memoryPressureLabel: String {
        switch store.metrics.memoryPressure {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "吃紧"
        }
    }

    private var memoryPressureColor: Color {
        switch store.metrics.memoryPressure {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func formatBytesGB(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.1f GB", gb)
    }

    private func formatBytesCompact(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 {
            return String(format: "%.1f GB", Double(bytes) / 1_073_741_824.0)
        }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.0f MB", mb)
    }
}
