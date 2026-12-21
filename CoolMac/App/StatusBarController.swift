import AppKit
import SwiftUI
import CoolMacCore

/// 菜单栏状态项与 360pt 浮窗宿主（折叠态销毁 SwiftUI 托管视图以守住 <1% CPU / <60MB 内存红线）
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let store: CoolMacStore
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var eventMonitor: Any?
    private var lastRenderedVisual: MenuBarVisualStatus?
    private var lastRenderedTitle: String?
    private var lastRenderedA11yLabel: String?

    init(store: CoolMacStore) {
        self.store = store
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        // 使用 applicationDefined 配合 mouseDown 与全局外部点击监听，杜绝 .transient 下点击图标先关再开的竞态
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        configureStatusButton()
        store.onStatusBarUpdate = { [weak self] in
            self?.refreshStatusItem()
        }
        refreshStatusItem()
    }

    func openAndHighlight(pid: Int32?) {
        if !popover.isShown {
            showPopover()
        }
        if let pid {
            store.highlightProcess(pid: pid)
        }
    }

    func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func tearDown() {
        removeEventMonitor()
        popover.contentViewController = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    // MARK: - Status Item Rendering (3 样式 × 3 状态色)

    func refreshStatusItem() {
        guard let button = statusItem.button else { return }
        let style = store.config.preferences.menuBarStyle
        let visual = store.menuBarVisualStatus
        let coreTemp = store.metrics.coreTempC
        let fans = store.metrics.fans

        // VoiceOver 动态标签独立于视觉文本去重，确保仅图标模式下温度/转速变化仍实时播报
        let a11yLabel = makeAccessibilityLabel(coreTempC: coreTemp, fans: fans, visual: visual)
        if lastRenderedA11yLabel != a11yLabel {
            lastRenderedA11yLabel = a11yLabel
            button.setAccessibilityLabel(a11yLabel)
        }

        let titleText = makeStatusTitle(style: style, coreTempC: coreTemp, fans: fans)
        if lastRenderedVisual == visual && lastRenderedTitle == titleText {
            return
        }
        lastRenderedVisual = visual
        lastRenderedTitle = titleText

        let icon = makeStatusIcon(for: visual)
        button.image = icon
        button.imagePosition = titleText.isEmpty ? .imageOnly : .imageLeading
        button.attributedTitle = makeAttributedTitle(titleText, visual: visual)
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        let hosting = NSHostingController(
            rootView: MainPopoverView(
                store: store,
                onRequestClose: { [weak self] in
                    self?.closePopover()
                },
                onRequestQuit: {
                    NSApplication.shared.terminate(nil)
                }
            )
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        store.setPopoverVisible(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        installOutsideClickMonitor()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        removeEventMonitor()
        store.setPopoverVisible(false)
        popover.contentViewController = nil
    }

    // MARK: - Visual Helpers

    private func makeStatusIcon(for visual: MenuBarVisualStatus) -> NSImage? {
        let symbolName: String
        switch visual {
        case .normal:
            symbolName = "fanblades"
        case .warning:
            symbolName = "fanblades.fill"
        case .critical:
            symbolName = "exclamationmark.triangle.fill"
        }

        let baseConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        guard let rawImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: "CoolMac") else {
            return nil
        }

        switch visual {
        case .normal:
            let configured = rawImage.withSymbolConfiguration(baseConfig) ?? rawImage
            configured.isTemplate = true
            return configured

        case .warning:
            let colorConfig = baseConfig.applying(.init(paletteColors: [.systemOrange]))
            let configured = rawImage.withSymbolConfiguration(colorConfig) ?? rawImage
            configured.isTemplate = false
            return configured

        case .critical:
            let colorConfig = baseConfig.applying(.init(paletteColors: [.systemRed]))
            let configured = rawImage.withSymbolConfiguration(colorConfig) ?? rawImage
            configured.isTemplate = false
            return configured
        }
    }

    private func makeStatusTitle(style: MenuBarStyle, coreTempC: Double?, fans: [FanMetric]) -> String {
        switch style {
        case .iconOnly:
            return ""

        case .iconAndTemp:
            return " \(formatTemp(coreTempC))"

        case .iconTempAndRpm:
            let tempPart = formatTemp(coreTempC)
            guard !fans.isEmpty else {
                return " \(tempPart)"
            }
            if store.isFanReadErrorActive {
                return " \(tempPart) · -- RPM"
            }
            let avgRPM = Int((fans.reduce(0.0) { $0 + $1.currentRPM } / Double(fans.count)).rounded())
            return " \(tempPart) · \(avgRPM) RPM"
        }
    }

    private func makeAttributedTitle(_ text: String, visual: MenuBarVisualStatus) -> NSAttributedString {
        guard !text.isEmpty else { return NSAttributedString(string: "") }
        let color: NSColor
        switch visual {
        case .normal: color = .labelColor
        case .warning: color = .systemOrange
        case .critical: color = .systemRed
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: color
        ]
        return NSAttributedString(string: text, attributes: attrs)
    }

    private func formatTemp(_ tempC: Double?) -> String {
        guard let tempC, tempC.isFinite else { return "--°C" }
        return "\(Int(tempC.rounded()))°C"
    }

    private func makeAccessibilityLabel(
        coreTempC: Double?,
        fans: [FanMetric],
        visual: MenuBarVisualStatus
    ) -> String {
        var parts = ["CoolMac"]
        if let tempC = coreTempC {
            parts.append("核心温度 \(Int(tempC.rounded())) 摄氏度")
        } else {
            parts.append("核心温度暂不可用")
        }
        if !fans.isEmpty {
            if store.isFanReadErrorActive {
                parts.append("风扇转速暂不可用")
            } else {
                let avgRPM = Int((fans.reduce(0.0) { $0 + $1.currentRPM } / Double(fans.count)).rounded())
                parts.append("风扇 \(avgRPM) 转每分")
            }
        }
        switch visual {
        case .normal:
            parts.append("散热平稳")
        case .warning:
            parts.append("高温预警")
        case .critical:
            parts.append(store.metrics.safetyOverrideActive ? "已触发 95 度高温保护" : "风扇满载持续高温预警")
        }
        return parts.joined(separator: "，")
    }

    private func installOutsideClickMonitor() {
        removeEventMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.closePopover()
            }
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }
}
