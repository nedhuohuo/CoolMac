import SwiftUI
import CoolMacCore

/// 二级视图：白名单管理（顶部 ‹ 返回栏 + 列表/空态 + 单项移除）
struct WhitelistView: View {
    let store: CoolMacStore
    var enableEscapeBack: Bool = true

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("白名单进程仍会保留在 Top 5 列表供观察，但不再触发满载高温告警。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if store.config.alertConfig.whitelist.isEmpty {
                    emptyState
                } else {
                    VStack(spacing: 6) {
                        ForEach(store.config.alertConfig.whitelist) { entry in
                            HStack(spacing: 8) {
                                Image(systemName: "shield.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text("\(entry.bundleId ?? "本地进程") · \(Self.dateFormatter.string(from: entry.addedAt))")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("移除") {
                                    store.removeWhitelistEntry(id: entry.id)
                                }
                                .controlSize(.small)
                                .accessibilityLabel("将 \(entry.displayName) 移出白名单")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                            )
                        }
                    }
                }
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

            Text("白名单管理")
                .font(.system(size: 12.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Color.clear.frame(width: 44, height: 1)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "shield")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text("暂无白名单进程")
                .font(.system(size: 12, weight: .medium))
            Text("在主面板 Top 5 中点击进程旁的盾牌图标即可加入白名单。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

/// 仅在无上层遮罩时为二级页返回按钮绑定 Esc 快捷键，保证三级 Esc 逐层关闭
struct OptionalCancelShortcutModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(.cancelAction)
        } else {
            content
        }
    }
}
