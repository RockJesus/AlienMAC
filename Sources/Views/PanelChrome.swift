//
//  PanelChrome.swift
//  AlienMAC
//
//  统一面板外观：外设页那套页头 + 分组卡片 + 胶囊按钮，所有侧边栏页共用。
//

import SwiftUI

/// 页头：标题 + 一句副标题 + 右侧操作（与外设页「外设控制台」一致）
struct PanelPageHeader<Trailing: View>: View {
    let title: String
    var subtitle: String = ""
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension PanelPageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String = "") {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// 全局面板栅格：所有侧边栏页共用同一套边距与间距，避免每页各写一套
enum PanelMetrics {
    /// 页面左右/上下内边距
    static let pagePadding: CGFloat = 18
    /// 页头到内容的距离
    static let headerGap: CGFloat = 10
    /// 卡片之间的间距
    static let cardSpacing: CGFloat = 14
    /// 卡片内部元素间距
    static let innerSpacing: CGFloat = 10
    /// 滚动内容底部留白（交给底栏呼吸，不被切掉）
    static let bottomInset: CGFloat = 12
    /// 滚动内容右侧留白：让系统滚动条不压在卡片描边上
    static let scrollGutter: CGFloat = 6
}

/// 胶囊小按钮：主操作青色底、次操作白底（与外设页「全套应用」「关灯」一致）
struct PanelPillButton: View {
    enum Kind { case primary, plain }
    let title: String
    var icon: String? = nil
    var kind: Kind = .plain
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 10 * AppTheme.fontScale))
                }
                if !title.isEmpty {
                    Text(title).font(.system(size: 11 * AppTheme.fontScale, weight: kind == .primary ? .medium : .regular))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(kind == .primary ? Color.cyan.opacity(0.18) : Color.white.opacity(0.07), in: Capsule())
            .foregroundColor(kind == .primary ? .cyan : Color.secondary.opacity(0.9))
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

/// 胶囊分段控件：替掉系统 segmented picker。
/// 系统那套在深色面板里是方角灰块，和顶栏/侧栏的胶囊完全是两种语言，一眼就能看出「不是一套」。
struct PillSegmented<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let active = option.value == selection
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: (compact ? 10 : 11) * AppTheme.fontScale,
                                      weight: active ? .semibold : .regular))
                        .foregroundColor(active ? .cyan : Color.secondary.opacity(0.85))
                        .lineLimit(1)
                        .padding(.horizontal, compact ? 8 : 11)
                        .padding(.vertical, compact ? 3 : 4.5)
                        .background(Capsule(style: .continuous)
                            .fill(active ? Color.cyan.opacity(0.18) : Color.clear))
                        .overlay(Capsule(style: .continuous)
                            .stroke(active ? Color.cyan.opacity(0.5) : Color.clear, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }
}

/// 胶囊按钮样式：替掉系统 bordered / borderedProminent 的方角块。
/// 系统那两套在深色面板里是灰方块，和全站胶囊不是一套语言，统一换成胶囊才不跳。
struct AlienPillButtonStyle: ButtonStyle {
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let tint: Color = prominent ? .cyan : .white
        return configuration.label
            .font(.system(size: 11.5 * AppTheme.fontScale, weight: prominent ? .medium : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule(style: .continuous)
                .fill(tint.opacity(configuration.isPressed ? 0.26 : (prominent ? 0.18 : 0.08))))
            .overlay(Capsule(style: .continuous)
                .stroke(tint.opacity(prominent ? 0.5 : 0.14), lineWidth: 1))
            .foregroundColor(prominent ? .cyan : Color.primary.opacity(0.85))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    /// 胶囊小按钮的通用底：白/青两档 + 细描边 + 按下微亮，替代各处自己写的圆角矩形。
    /// 全界面按钮统一胶囊是这个 App 的视觉基线，方角块只在卡片上用。
    func pillSurface(_ tint: Color = Color.white, active: Bool = false) -> some View {
        self
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(Capsule(style: .continuous).fill(tint.opacity(active ? 0.18 : 0.07)))
            .overlay(Capsule(style: .continuous)
                .stroke(tint.opacity(active ? 0.55 : 0.12), lineWidth: 1))
            .foregroundColor(active ? tint : Color.secondary.opacity(0.9))
            .contentShape(Capsule())
    }

    /// 分组卡片：浅白底 + 细描边 + 10 圆角（外设页每块都长这样）
    func panelCard(padding: CGFloat = 11) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            )
    }

    /// 滚动内容右侧留白：系统滚动条落在留白里，不压卡片描边
    func panelScrollGutter() -> some View {
        self.padding(.trailing, PanelMetrics.scrollGutter)
    }
}

/// 卡片内的分区小标题（原面板里的灰色小标题统一成这个）
struct PanelSectionLabel: View {
    let title: String
    var note: String = ""

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                .foregroundColor(.secondary)
            if !note.isEmpty {
                Text(note)
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
    }
}

/// 键值行：左标签 + 右等宽值，各面板统一这一种排法
struct PanelInfoRow: View {
    let label: String
    let value: String
    var labelWidth: CGFloat = 96

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.85))
                .frame(width: labelWidth, alignment: .leading)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(Color.primary.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// 浮层胶囊（顶栏 / 视角组 / 底部状态条）：跟面板胶囊同一套比例，只是垫了毛玻璃
struct GlassPill: View {
    enum Kind { case normal, active, accent }
    let title: String
    var icon: String? = nil
    var kind: Kind = .normal
    /// 悬停提示，留空时用 title
    var hint: String = ""
    var action: (() -> Void)? = nil

    var body: some View {
        let content = HStack(spacing: 5) {
            if let icon {
                Image(systemName: icon).font(.system(size: 10 * AppTheme.fontScale))
            }
            if !title.isEmpty {
                Text(title).font(.system(size: 11.5 * AppTheme.fontScale, weight: kind == .normal ? .regular : .medium))
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(fill, in: Capsule())
        .foregroundColor(foreground)

        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .help(hint.isEmpty ? title : hint)
        } else {
            content.help(hint.isEmpty ? title : hint)
        }
    }

    private var fill: Color {
        switch kind {
        case .normal: return Color.white.opacity(0.05)
        case .active: return Color.white.opacity(0.16)
        case .accent: return Color.cyan.opacity(0.22)
        }
    }

    private var foreground: Color {
        switch kind {
        case .normal: return Color.secondary.opacity(0.9)
        case .active: return .primary
        case .accent: return .cyan
        }
    }
}

/// 一组浮层胶囊：一个毛玻璃外壳，里面按顺序排胶囊
struct GlassPillGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(3)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
    }
}

/// 搜索框：胶囊形，和胶囊按钮同一套底与描边（机型库 / 外设库等列表页共用）
struct PanelSearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.8))
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5 * AppTheme.fontScale))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("清空搜索")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
    }
}

/// 带标题的分组卡片（具名参数写法，外设页沿用）；可带一个前置图标（设置页各段）
@ViewBuilder
func sectionCard<Content: View>(title: String, subtitle: String = "",
                                icon: String? = nil,
                                @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: PanelMetrics.innerSpacing) {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                Text(title)
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
            }
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        content()
    }
    .panelCard()
}

/// 主操作胶囊（青色），外设页「全套应用」等沿用
func primaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
    PanelPillButton(title: title, icon: icon, kind: .primary, action: action)
}

/// 次操作胶囊（白底），外设页「关灯」等沿用
func plainButton(_ title: String, action: @escaping () -> Void) -> some View {
    PanelPillButton(title: title, kind: .plain, action: action)
}

/// 带标题的分组卡片：外设页每块都是这个形状
@ViewBuilder
func sectionCard<Content: View>(_ title: String, _ subtitle: String = "",
                                @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: PanelMetrics.innerSpacing) {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        content()
    }
    .panelCard()
}
