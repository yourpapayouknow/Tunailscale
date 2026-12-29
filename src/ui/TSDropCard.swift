// 移植自 lwbatcntdwn 042693b 的 LBHudCtl.viewDidLoad。
// SPDX-License-Identifier: AGPL-3.0
import SwiftUI

// 打开文件 App 中本次实际落盘的目录。
extension TSDropBatch {
    @MainActor static func shwfls(_ directory: URL) async -> Bool {
        var components = URLComponents(url: directory, resolvingAgainstBaseURL: false)
        components?.scheme = "shareddocuments"
        guard let url = components?.url else { return false }
        let opened = await UIApplication.shared.open(url)
        TSLogs.trace("open downloads success=\(opened)", in: nil)
        return opened
    }
}

// 原版深色系统材质与一物理像素描边。
struct TSDropGlass: UIViewRepresentable {
    // 创建 HUD 卡片背景。
    func makeUIView(context: Context) -> UIVisualEffectView {
        let card = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
        card.layer.cornerRadius = 20
        card.layer.masksToBounds = true
        card.layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor
        card.isUserInteractionEnabled = false
        return card
    }

    // 按当前屏幕倍率更新细线。
    func updateUIView(_ card: UIVisualEffectView, context: Context) {
        card.layer.borderWidth = 1 / context.environment.displayScale
    }
}

// 读取文件行的实际排版高度，包括减少动态效果时的换行。
private struct TSDropHeights: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]

    // 按原始顺序记录行高。
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, height in height })
    }
}

// 显示本批文件，只有清单超出可用区域时才翻页。
struct TSDropCard: View {
    let files: [TSDropFile]
    let decide: (Bool) -> Void
    @State private var page = 0
    @State private var heights: [Int: CGFloat] = [:]
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ScaledMetric(relativeTo: .body) private var actionLine: CGFloat = 22
    private let gap: CGFloat = 8
    private let target: CGFloat = 44

    // 采用系统文件大小格式，保留空文件的实际大小。
    private func mnt(_ file: TSDropFile) -> Text {
        let locale = TSLocalization.isChinese ? Locale(identifier: "zh_CN") : .current
        return Text(file.size.formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale)))
            .font(TSTheme.detailFont).foregroundColor(.secondary)
    }

    // 换行后单个名称仍超过一整页时，仅缩放名称，保留完整操作区。
    @ViewBuilder private func nm(_ name: String, limit: CGFloat) -> some View {
        let font = files.count == 1 ? TSTheme.menuFont : TSTheme.bodyFont
        let alignment: Alignment = files.count == 1 ? .center : .leading
        if reduced {
            Text(name).font(font).minimumScaleFactor(min(0.8, 22 / actionLine))
                .frame(maxWidth: .infinity, maxHeight: max(0, limit), alignment: alignment)
        } else {
            TSScrollText(text: name, font: font, alignment: alignment)
        }
    }

    // 单件居中，多件对齐大小列，辅助功能大字改成上下两行。
    @ViewBuilder private func rw(_ file: TSDropFile, limit: CGFloat) -> some View {
        if files.count == 1 || typeSize.isAccessibilitySize {
            VStack(alignment: files.count == 1 ? .center : .leading, spacing: 4) {
                nm(file.name, limit: limit - actionLine - 4)
                mnt(file)
            }.multilineTextAlignment(files.count == 1 ? .center : .leading)
        } else {
            HStack(spacing: 12) {
                nm(file.name, limit: limit)
                mnt(file).fixedSize()
            }
        }
    }

    // 先试整批，确实溢出后再为双向翻页保留一行。
    private func pgs(_ available: CGFloat, limit: CGFloat) -> [Range<Int>] {
        guard let first = heights[0] else { return [files.prefix(1).indices] }
        // 单行清单均分到最少页数，避免末页只剩一项。
        if !reduced {
            let stride = first + gap
            guard CGFloat(files.count) * stride - gap > available else { return [files.indices] }
            let capacity = max(1, Int((limit + gap) / stride))
            let count = (files.count - 1) / capacity + 1
            let base = files.count / count, extra = files.count % count
            return (0..<count).map { index in
                let start = index * base + min(index, extra)
                return start..<(start + base + (index < extra ? 1 : 0))
            }
        }
        // 换行清单按实测高度分组，同一文件的名称和大小始终在同页。
        guard heights.values.reduce(0, +) + gap * CGFloat(files.count - 1) > available else { return [files.indices] }
        var pages: [Range<Int>] = []
        var start = 0
        var used: CGFloat = 0
        for index in files.indices {
            let height = heights[index] ?? first
            if index > start, used + height > limit {
                pages.append(start..<index)
                start = index
                used = 0
            }
            used += height + gap
        }
        pages.append(start..<files.count)
        return pages
    }

    // 普通字号复用单行高度，换行模式测量各文件的完整高度。
    private func lst(_ range: Range<Int>, slots: Int, limit: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(reduced ? files.indices : range, id: \.self) { index in
                let visible = range.contains(index)
                rw(files[index], limit: limit)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { row in
                        if reduced || index == range.lowerBound {
                            Color.clear.preference(key: TSDropHeights.self, value: [(reduced ? index : 0): row.size.height])
                        }
                    })
                    .frame(height: visible ? nil : 0)
                    .clipped()
                    .accessibilityHidden(!visible)
                    .padding(.top, visible && index != range.lowerBound ? gap : 0)
            }
        }
        .padding(.bottom, !reduced && range.count < slots ? (heights[0] ?? 0) + gap : 0)
        .onPreferenceChange(TSDropHeights.self) { heights = $0 }
    }

    // 左右按钮使用原生命中区域，在首尾页停用对应方向。
    private func pgr(_ current: Int, _ count: Int) -> some View {
        HStack(spacing: gap) {
            TSDropButton(title: TSLocalization.tr("Previous page"), symbol: "chevron.left") { page -= 1 }
                .frame(width: target, height: target).disabled(current == 0)
            Text("\(current + 1)/\(count)").font(TSTheme.detailFont).monospacedDigit()
            TSDropButton(title: TSLocalization.tr("Next page"), symbol: "chevron.right") { page += 1 }
                .frame(width: target, height: target).disabled(current == count - 1)
        }
    }

    // 让底部操作的触控留白计入卡片边距。
    var body: some View {
        GeometryReader { area in
            let width = min(area.size.width * 0.84, 380)
            let controls = max(target, actionLine + TSTheme.margin)
            let available = area.size.height - 3 * TSTheme.margin - 4 - controls - gap
            let limit = files.count == 1 ? available : available - max(target, actionLine) - gap
            let pages = pgs(available, limit: limit)
            let current = min(max(0, page), pages.count - 1)
            ZStack {
                Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                VStack(spacing: gap) {
                    lst(pages[current], slots: pages[0].count, limit: limit)
                    if pages.count > 1 { pgr(current, pages.count) }
                    HStack(spacing: TSTheme.margin) {
                        TSDropButton(title: TSLocalization.tr(files.count == 1 ? "Decline" : "Decline all")) { decide(false) }
                            .frame(minWidth: 0, maxWidth: .infinity)
                        TSDropButton(title: TSLocalization.tr(files.count == 1 ? "Accept" : "Accept all"), primary: true) { decide(true) }
                            .frame(minWidth: 0, maxWidth: .infinity)
                    }.frame(height: controls)
                }
                .padding([.horizontal, .top], TSTheme.margin)
                .padding(.bottom, 4)
                .frame(width: width)
                .background(TSDropGlass())
                .onChange(of: pages.count) { count in page = min(page, count - 1) }
            }.frame(width: area.size.width, height: area.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

// 为系统窗口提供原生命中目标，应用内也使用同一按钮。
private struct TSDropButton: UIViewRepresentable {
    let title: String
    var primary = false
    var symbol: String?
    let action: () -> Void

    // 固定唯一的点击处理器。
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        return button
    }

    // 跟随主题与系统文字大小更新按钮。
    func updateUIView(_ button: UIButton, context: Context) {
        button.accessibilityLabel = title
        button.isEnabled = context.environment.isEnabled
        if let symbol {
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body)), for: .normal)
        } else {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
            button.role = primary ? .primary : .destructive
            if !primary {
                button.setTitleColor(UIColor(TSTheme.danger), for: .normal)
                button.accessibilityHint = TSLocalization.tr("Remove files")
            }
        }
    }
}
