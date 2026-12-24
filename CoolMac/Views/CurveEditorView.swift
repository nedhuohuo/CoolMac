import SwiftUI
import CoolMacCore

/// 设置子页：温控曲线配置（在「日常静音」与「均衡散热」间切换编辑各自曲线及触发温度源）
struct CurveSettingsView: View {
    let store: CoolMacStore
    var enableEscapeBack: Bool = true

    @State private var editingMode: EditableFanMode
    @Environment(\.colorSchemeContrast) private var contrast

    init(store: CoolMacStore, enableEscapeBack: Bool = true) {
        self.store = store
        self.enableEscapeBack = enableEscapeBack
        _editingMode = State(initialValue: store.config.fanProfile.mode == .silent ? .silent : .balanced)
    }

    private var borderOpacity: Double {
        contrast == .increased ? 0.95 : 0.6
    }

    private var isEditingActiveMode: Bool {
        store.metrics.helperAuthState == .authorized
            && store.config.fanProfile.mode == editingMode.fanMode
    }

    private var statusHint: String {
        if store.metrics.helperAuthState != .authorized {
            return "当前未授权后台控速服务，修改将实时保存并在授权启用后生效"
        }
        if isEditingActiveMode {
            return "当前正在使用该模式，修改松手后立即生效"
        }
        return "修改将实时保存，切至该模式后生效"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Picker("编辑温控曲线", selection: $editingMode) {
                    Text(FanMode.silent.displayName).tag(EditableFanMode.silent)
                    Text(FanMode.balanced.displayName).tag(EditableFanMode.balanced)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("选择要编辑曲线的温控模式")

                CurveEditorView(store: store, editingMode: editingMode)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                Color(nsColor: .separatorColor).opacity(borderOpacity),
                                lineWidth: contrast == .increased ? 1 : 0.5
                            )
                    )

                if store.batteryTempC != nil {
                    let points = PresetCurves.batteryFloor.map {
                        "\(Int($0.tempC))°C → \(Int($0.fanPercent))%"
                    }.joined(separator: " · ")
                    Text("电池转速下限（与上方曲线取较高值）\n\(points)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(statusHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var headerBar: some View {
        HStack {
            Button {
                store.activeView = .settings
            } label: {
                Label("返回", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回设置页")
            .modifier(OptionalCancelShortcutModifier(enabled: enableEscapeBack))

            Spacer()

            Text("温控曲线配置")
                .font(.system(size: 12.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Color.clear.frame(width: 44, height: 1)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
}

/// 温控曲线交互编辑器（拖拽 + ± 精准步进，实时走 FanCurveValidator SSOT，展示 95°C 硬保护红区）
struct CurveEditorView: View {
    let store: CoolMacStore
    let editingMode: EditableFanMode

    @State private var selectedIndex: Int = 0

    private let minXTemp = 30.0
    private let maxXTemp = 100.0
    private let safetyZoneTemp = 95.0

    private var curve: [CurvePoint] {
        store.config.fanProfile.curve(for: editingMode)
    }

    private var safeSelectedIndex: Int {
        guard !curve.isEmpty else { return 0 }
        return min(max(selectedIndex, 0), curve.count - 1)
    }

    private var liveTempForChart: Double? {
        if store.config.fanProfile.sensorId == PresetCurves.defaultSensorId {
            return store.metrics.coreTempC
        }
        return store.metrics.sensors.first(where: { $0.id == store.config.fanProfile.sensorId })?.temperatureC
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            sensorPickerRow
            interactiveChart
            nodeControlsBar
        }
        .onChange(of: editingMode) { _, _ in
            selectedIndex = 0
        }
    }

    /// 优先展示 die 传感器且不截断；已持久化但当前未采到的 sensorId 保留只读占位项
    private var sortedSensors: [SensorOption] {
        store.metrics.sensors.sorted { lhs, rhs in
            if lhs.isDieSensor != rhs.isDieSensor { return lhs.isDieSensor && !rhs.isDieSensor }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private var hasMissingPersistedSensor: Bool {
        let currentId = store.config.fanProfile.sensorId
        guard currentId != PresetCurves.defaultSensorId else { return false }
        return !store.metrics.sensors.contains(where: { $0.id == currentId })
    }

    private var sensorPickerRow: some View {
        HStack(spacing: 6) {
            Text("触发温度源")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer()

            Picker("触发温度源", selection: Binding(
                get: { store.config.fanProfile.sensorId },
                set: { store.updateControlSensor($0) }
            )) {
                Text("SoC 综合峰值（默认）").tag(PresetCurves.defaultSensorId)
                if hasMissingPersistedSensor {
                    Text("已保存传感器（暂不可用）").tag(store.config.fanProfile.sensorId)
                }
                ForEach(sortedSensors) { sensor in
                    Text("\(sensor.displayName) (\(Int(sensor.temperatureC.rounded()))°C)")
                        .tag(sensor.id)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 195)
        }
    }

    private var interactiveChart: some View {
        GeometryReader { geo in
            let plotRect = CGRect(
                x: 28,
                y: 8,
                width: max(geo.size.width - 36, 40),
                height: max(geo.size.height - 26, 40)
            )

            ZStack {
                Canvas { context, size in
                    drawChart(context: &context, size: size, plot: plotRect)
                }

                // 交互节点圆点（支持点击选中 + 拖拽实时钳制）
                ForEach(Array(curve.enumerated()), id: \.offset) { idx, point in
                    let pos = pointPosition(point, in: plotRect)
                    let isSelected = idx == safeSelectedIndex
                    Circle()
                        .fill(isSelected ? Color.accentColor : Color(nsColor: .windowBackgroundColor))
                        .overlay(
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2.5 : 2)
                        )
                        .frame(width: isSelected ? 13 : 10, height: isSelected ? 13 : 10)
                        .position(pos)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    selectedIndex = idx
                                    let proposed = curvePoint(from: value.location, in: plotRect)
                                    let clamped = FanCurveValidator.clampNode(at: idx, proposed: proposed, in: curve)
                                    // 拖拽中仅内存预览，不写盘也不驱动采样引擎
                                    store.previewCurve(clamped, for: editingMode)
                                }
                                .onEnded { _ in
                                    store.commitCurve(curve, for: editingMode)
                                }
                        )
                        .accessibilityElement()
                        .accessibilityLabel("曲线节点 \(idx + 1)，\(Int(point.tempC.rounded())) 度对应 \(Int(point.fanPercent.rounded())) 百分比转速")
                        .accessibilityAdjustableAction { direction in
                            selectedIndex = idx
                            switch direction {
                            case .increment:
                                adjustSelectedNode(deltaTemp: 0, deltaPercent: 5)
                            case .decrement:
                                adjustSelectedNode(deltaTemp: 0, deltaPercent: -5)
                            @unknown default:
                                break
                            }
                        }
                }
            }
        }
        .frame(height: 132)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    @ViewBuilder
    private var nodeControlsBar: some View {
        let idx = safeSelectedIndex
        if curve.indices.contains(idx) {
            let point = curve[idx]
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("节点 \(idx + 1)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    // 温度步进（±1°C）
                    HStack(spacing: 3) {
                        stepButton(label: "−", accessibility: "降低节点温度") {
                            adjustSelectedNode(deltaTemp: -1, deltaPercent: 0)
                        }
                        Text("\(Int(point.tempC.rounded()))°C")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .frame(width: 34)
                        stepButton(label: "+", accessibility: "提高节点温度") {
                            adjustSelectedNode(deltaTemp: 1, deltaPercent: 0)
                        }
                    }

                    // 转速步进（±5%）
                    HStack(spacing: 3) {
                        stepButton(label: "−", accessibility: "降低节点转速") {
                            adjustSelectedNode(deltaTemp: 0, deltaPercent: -5)
                        }
                        Text("\(Int(point.fanPercent.rounded()))%")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .frame(width: 34)
                        stepButton(label: "+", accessibility: "提高节点转速") {
                            adjustSelectedNode(deltaTemp: 0, deltaPercent: 5)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button("+ 节点") {
                        if let updated = FanCurveValidator.insertPoint(into: curve) {
                            store.commitCurve(updated, for: editingMode)
                            selectedIndex = min(updated.count - 1, idx + 1)
                        }
                    }
                    .disabled(!FanCurveValidator.canAddPoint(to: curve))
                    .controlSize(.mini)
                    .accessibilityLabel("新增曲线节点")

                    Button("删除") {
                        if let updated = FanCurveValidator.removePoint(at: idx, from: curve) {
                            store.commitCurve(updated, for: editingMode)
                            selectedIndex = max(0, min(idx, updated.count - 1))
                        }
                    }
                    .disabled(curve.count <= FanCurveValidator.minPointCount)
                    .controlSize(.mini)
                    .accessibilityLabel("删除当前选中节点")

                    Spacer()

                    Button("重置曲线") {
                        store.resetCurve(for: editingMode)
                        selectedIndex = 0
                    }
                    .controlSize(.mini)
                    .accessibilityLabel("重置\(editingMode.fanMode.displayName)曲线为默认值")
                }
            }
        }
    }

    private func stepButton(label: String, accessibility: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 20)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }

    private func adjustSelectedNode(deltaTemp: Double, deltaPercent: Double) {
        let idx = safeSelectedIndex
        guard curve.indices.contains(idx) else { return }
        let current = curve[idx]
        let proposed = CurvePoint(
            tempC: current.tempC + deltaTemp,
            fanPercent: current.fanPercent + deltaPercent
        )
        let clamped = FanCurveValidator.clampNode(at: idx, proposed: proposed, in: curve)
        store.commitCurve(clamped, for: editingMode)
    }

    // MARK: - Coordinate Mapping & Canvas Drawing

    private func xCoord(for tempC: Double, in plot: CGRect) -> CGFloat {
        let ratio = (tempC - minXTemp) / (maxXTemp - minXTemp)
        return plot.minX + CGFloat(min(max(ratio, 0), 1)) * plot.width
    }

    private func yCoord(for percent: Double, in plot: CGRect) -> CGFloat {
        let ratio = percent / 100.0
        return plot.maxY - CGFloat(min(max(ratio, 0), 1)) * plot.height
    }

    private func pointPosition(_ point: CurvePoint, in plot: CGRect) -> CGPoint {
        CGPoint(x: xCoord(for: point.tempC, in: plot), y: yCoord(for: point.fanPercent, in: plot))
    }

    private func curvePoint(from location: CGPoint, in plot: CGRect) -> CurvePoint {
        let xRatio = Double((location.x - plot.minX) / max(plot.width, 1))
        let yRatio = Double((plot.maxY - location.y) / max(plot.height, 1))
        let temp = (minXTemp + xRatio * (maxXTemp - minXTemp)).rounded()
        let pct = (yRatio * 100.0).rounded()
        return CurvePoint(tempC: temp, fanPercent: pct)
    }

    private func drawChart(context: inout GraphicsContext, size: CGSize, plot: CGRect) {
        // 网格线与刻度（Y: 0/50/100%, X: 30/50/70/90/100°C）
        let gridStyle = StrokeStyle(lineWidth: 0.5)
        for pct in [0.0, 50.0, 100.0] {
            let y = yCoord(for: pct, in: plot)
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y))
            line.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(line, with: .color(Color.primary.opacity(0.08)), style: gridStyle)

            let text = Text("\(Int(pct))%")
                .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            context.draw(text, at: CGPoint(x: 14, y: y), anchor: .center)
        }

        for temp in [30.0, 50.0, 70.0, 90.0] {
            let x = xCoord(for: temp, in: plot)
            let text = Text("\(Int(temp))°")
                .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            context.draw(text, at: CGPoint(x: x, y: plot.maxY + 10), anchor: .center)
        }

        // ≥95°C 不可编辑硬保护红区
        let safetyX = xCoord(for: safetyZoneTemp, in: plot)
        let redZone = CGRect(x: safetyX, y: plot.minY, width: plot.maxX - safetyX, height: plot.height)
        context.fill(Path(redZone), with: .color(Color.red.opacity(0.14)))

        var safetyDash = Path()
        safetyDash.move(to: CGPoint(x: safetyX, y: plot.minY))
        safetyDash.addLine(to: CGPoint(x: safetyX, y: plot.maxY))
        context.stroke(safetyDash, with: .color(Color.red.opacity(0.75)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))

        let safetyLabel = Text("95°")
            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
            .foregroundStyle(.red)
        context.draw(safetyLabel, at: CGPoint(x: safetyX, y: plot.maxY + 10), anchor: .center)

        // 温控曲线折线 + 浅蓝底填充
        guard let first = curve.first, let last = curve.last else { return }
        var curvePath = Path()
        let startEdge = CGPoint(x: plot.minX, y: yCoord(for: first.fanPercent, in: plot))
        curvePath.move(to: startEdge)
        for pt in curve {
            curvePath.addLine(to: pointPosition(pt, in: plot))
        }
        // 末节点到 95°C 保持末节点水平，95°C 跃升至 100% 硬保护线
        curvePath.addLine(to: CGPoint(x: safetyX, y: yCoord(for: last.fanPercent, in: plot)))
        curvePath.addLine(to: CGPoint(x: safetyX, y: plot.minY))
        curvePath.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))

        var fillPath = curvePath
        fillPath.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        fillPath.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        fillPath.closeSubpath()
        context.fill(fillPath, with: .color(Color.accentColor.opacity(0.12)))
        context.stroke(curvePath, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))

        // 实时温度垂直橙色虚线与目标转速交点
        if let liveTemp = liveTempForChart, liveTemp.isFinite {
            let lx = xCoord(for: liveTemp, in: plot)
            var liveLine = Path()
            liveLine.move(to: CGPoint(x: lx, y: plot.minY))
            liveLine.addLine(to: CGPoint(x: lx, y: plot.maxY))
            context.stroke(liveLine, with: .color(Color.orange.opacity(0.8)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            let targetPct = liveTemp >= safetyZoneTemp ? 100.0 : FanCurveValidator.interpolate(tempC: liveTemp, curve: curve)
            let dotCenter = CGPoint(x: lx, y: yCoord(for: targetPct, in: plot))
            let dotRect = CGRect(x: dotCenter.x - 3.5, y: dotCenter.y - 3.5, width: 7, height: 7)
            context.fill(Path(ellipseIn: dotRect), with: .color(.orange))
        }
    }
}
