import SwiftUI
import UIKit

// Build 57 (Scott 2026-12-24 「不能全局像字幕设置那样浮动？」):
// 播放页所有自有面板统一为字幕设定同款浮动毛玻璃面板，不再用
// 全屏 sheet。样式参数与字幕面板一致（ultraThinMaterial、圆角
// 28、白 0.18 描边、阴影、底部浮起 76、点外关闭），抽成共用
// 容器 + floatingPanelStyle()，字幕面板/更多选单也走同一份参数。
// 系统级表面保持系统：投屏路由选择器（AVRoutePickerView）、
// 系统取色器（ColorPicker）、分享面板、删除确认
// bottomConfirmationDialog（本身已是底部浮动样式）。
//
// 两档（Scott 同日追加「画的全屏 回到顶部缩回」「滑动的时候
// 放大页面」）：内容多的面板（影片详情/选集）expandable，
// 上滑跟手连续放大展开全屏、下滑跟手缩回，松手吸附到最近档；
// 浮动态再下拉关闭。内容滚到顶部时在内容上同样可下拉缩回/
// 关闭，滚动中途不触发。内容少的面板（报告问题/模型选择，
// 及倍速/适配/更多选单）保持浮动一档。
//
// 全局规则（Scott 2026-12-24 13:59「那都不用原生
// 保持风格一致」，撤销 13:57 系统原生方案）：所有选项
// 弹出统一本浮动毛玻璃面板——缩窄、锚触发按钮、手指
// 范围、按内容自适应高度（倍速/画面适配/字幕/选集/
// 更多选单/顶栏长按替换等），与大面积面板（影片详情/
// AI 字幕/字幕设定/报告问题/模型选择）同风格。系统级
// 表面保留系统：投屏路由选择器、取色器、分享。

/// 字幕面板同款毛玻璃样式（单一来源，勿各处复制参数）。
/// Build 57 底色统一（Scott 2026-12-24）：毛玻璃之上
/// 染资源库页面底色（--bg #101014 夜间 / #f4f5f7
/// 浅色），浮动态保留一点透光层次，展开全屏
/// （expandedProgress=1）时实色，与资源库主页底色
/// 完全一致，不再是系统 material 的灰。
private struct FloatingPanelStyle: ViewModifier {
    var expandedProgress: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        // Swipe-expand to full screen (Scott 2026-12-24
        // 滑动全屏效果）: corner radius interpolates to
        // 0 and the tint to solid (below), so the top
        // detent is a true full-screen page, not a
        // rounded card; shrinking reverses smoothly.
        let radius = 28 * (1 - expandedProgress)
        return content
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: radius)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: radius)
                        .fill(AppTheme.pageBackground(colorScheme)
                            .opacity(0.82
                                     + 0.18 * expandedProgress))
                }
            }
            // 内容按面板圆角裁切，选中行底色不溢出圆角外
            // （Scott 2026-12-24「色彩超范围了」）。
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius)
                .stroke(colorScheme == .dark
                        ? AppTheme.line(.dark)
                        : .white.opacity(0.18)))
            .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
            .foregroundStyle(.primary)
            .tint(AppTheme.accent)
    }
}

extension Color {
    /// 选中/高亮行（Scott 2026-12-24 14:21「蓝色配色
    /// 不好看 改成更深的灰色凸显」）：深灰底 + 白字，
    /// 不用蓝色；深浅模式一致凸显。
    static let panelSelection = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 58/255, green: 58/255,
                      blue: 70/255, alpha: 1)  // #3a3a46 预览选中段
            : UIColor(white: 0.30, alpha: 1)
    })
}

extension View {
    func floatingPanelStyle(
        expandedProgress: CGFloat = 0) -> some View {
        modifier(FloatingPanelStyle(
            expandedProgress: expandedProgress))
    }
    /// Global option surfaces (player, album long-press,
    /// move/category, rename/delete): one frosted panel,
    /// accent selection (#FF9F0A dark / #f5b301 light),
    /// primary/white text and linear icons.
    func optionPanelStyle() -> some View {
        floatingPanelStyle()
            .foregroundStyle(.primary)
            .tint(AppTheme.accent)
    }
}

/// Shared 44pt option row. Selected = deep-grey pill,
/// white title, accent linear icon/check; destructive red.
struct OptionPanelRow: View {
    var icon: String? = nil
    var title: String
    var subtitle: String? = nil
    var trailing: String? = nil
    var selected = false
    var destructive = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let icon {
                    Image(systemName: icon)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(destructive ? .red
                            : selected ? AppTheme.accent : .primary)
                        .frame(width: 26)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body)
                        .foregroundStyle(destructive ? .red
                            : selected ? .white : .primary)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.caption)
                            .foregroundStyle(selected
                                ? .white.opacity(0.75) : .secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing).font(.footnote)
                        .foregroundStyle(selected
                            ? .white.opacity(0.75) : .secondary)
                        .monospacedDigit()
                }
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(selected ? Color.panelSelection : .clear,
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 底部浮起的浮动毛玻璃面板：标题行（标题 + 向下箭头关闭，
/// 同字幕设定页）、点面板外关闭、内容限高可滚（内容自带
/// ScrollView）、键盘弹出时面板上移到键盘上方不被遮。
/// expandable 时顶部有抓手条，拖动进度（0 浮动 ↔ 1 全屏）
/// 直接插值面板宽度/高度/底距，连续跟手；contentAtTop 由
/// 内容 ScrollView 上报。
struct FloatingPanel<Content: View>: View {
    var title: String
    var closeLabel: String = "关闭"
    var maxWidth: CGFloat = 420
    /// 浮动态宽度占屏宽比例（横屏由 maxWidth 封顶，
    /// 不成横 slab）。大面积面板默认 0.92，手指范围
    /// 小面板传 ~0.6-0.78。
    var widthFraction: CGFloat = 0.92
    var maxHeightFraction: CGFloat = 0.72
    var bottomPadding: CGFloat = 76
    /// 靠右边缘浮现（手指范围小面板）；false = 居中
    /// 大面积面板。放大到全屏时右边距插值到 0。
    var trailingAnchored: Bool = false
    var trailingPadding: CGFloat = 12
    /// 顶栏按钮（…/画面适配/长按替换）的面板从按钮下方
    /// 浮出：顶部锚定、右对齐，scale 锚点朝向按钮。
    var topAnchored: Bool = false
    /// 触发按钮的全局 frame：非零时面板底边浮在按钮
    /// 上方 8pt（选项就在手指上方），不用固定底距。
    var anchorFrame: CGRect = .zero
    /// Long-press anchor (album cell / finger): panel
    /// floats beside the pressed cell, flipping above/
    /// below at screen edges and clamping horizontally
    /// so it never leaves the screen or covers the
    /// finger. Zero = legacy bottom/top anchoring.
    var pointAnchor: CGRect = .zero
    /// 浮现 scale 锚点（朝向触发按钮，bottomTrailing
    /// 附近）；仅 trailingAnchored 时用。
    var transitionAnchor: UnitPoint = .bottomTrailing
    var expandable: Bool = false
    /// Build 61 (Scott 2026-12-24 15:42「影片详情全屏页，
    /// 顶部下拉关闭」): true full-screen page from the
    /// start (solid library background, full width), not
    /// a floating detent. Return is pull-down from the
    /// top: header drag always, content drag only once
    /// scrolled to the top, so mid-scroll never closes.
    var fullScreen: Bool = false
    /// 内容自然高度（Scott 2026-12-24 13:55「根据列表
    /// 大小自动调」）：ScrollView 是贪高视图，只给
    /// maxHeight 时 1 集的选集也占大半屏。给了自然
    /// 高度就按它矮下来（封顶仍是 maxHeightFraction，
    /// 超出滚动），展开全屏时插值到全屏高。nil =
    /// 内容本身长（详情/字幕设定），保持封顶高度。
    var preferredContentHeight: CGFloat? = nil
    var contentAtTop: Bool = true
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardHeight: CGFloat = 0
    @State private var expanded = false
    /// 当前拖动位移（正=下拉）；展开进度由此连续推导。
    @State private var dragTranslation: CGFloat = 0
    /// 浮动↔全屏的拖动行程（pt）。
    private let expandTravel: CGFloat = 260

    private var panelAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28,
                                    dampingFraction: 0.9)
    }

    /// 0 = 浮动态，1 = 全屏态；拖动中连续变化（跟手放大）。
    private var progress: CGFloat {
        if fullScreen { return 1 }
        guard expandable else { return 0 }
        let base: CGFloat = expanded ? 1 : 0
        return min(1, max(0, base - dragTranslation / expandTravel))
    }

    /// 已缩回浮动态后继续下拉的超出量：面板整体跟手下移，
    /// 松手超过阈值关闭。
    private var pullDownExcess: CGFloat {
        if fullScreen { return max(0, dragTranslation) }
        let shrinkTravel = expandable && expanded ? expandTravel : 0
        return max(0, dragTranslation - shrinkTravel)
    }

    private func close() {
        withAnimation(panelAnimation) { onClose() }
    }

    /// 松手吸附：超出下拉阈值关闭，否则吸附到最近档。
    private func settleDrag() {
        let shouldClose = pullDownExcess > 90
        let targetExpanded = progress > 0.5
        withAnimation(panelAnimation) {
            dragTranslation = 0
            if shouldClose {
                onClose()
            } else if expandable && !fullScreen {
                expanded = targetExpanded
            }
        }
    }

    private func lerp(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        from + (to - from) * progress
    }

    /// 内容区高度：浮动态按自然高度自适应（少则矮，
    /// 锚在触发按钮上方），封顶 maxHeightFraction
    /// 超出滚动；展开进度插值到全屏封顶。键盘/锚点
    /// 约束始终生效。
    private func contentHeight(geo: GeometryProxy,
                               anchoredBottom: CGFloat,
                               anchoredTop: CGFloat = 0) -> CGFloat {
        if fullScreen {
            // Header (grabber + title) plus safe areas;
            // keyboard shortens the scroll area instead
            // of lifting the whole page off the bottom.
            return max(140, geo.size.height
                       - geo.safeAreaInsets.top
                       - 59 - keyboardHeight)
        }
        let cap = max(80, min(geo.size.height
                                * lerp(maxHeightFraction, 0.92),
                              geo.size.height - keyboardHeight - 120,
                              geo.size.height
                                - lerp(anchoredBottom, 0)
                                - anchoredTop - 72))
        guard let preferred = preferredContentHeight else {
            return max(140, cap)
        }
        return min(cap, lerp(min(preferred, cap), cap))
    }

    var body: some View {
        GeometryReader { geo in
            // 锚定触发按钮时底距由按钮位置推导（按钮上方
            // 8pt），否则用固定 bottomPadding；钳制避免
            // frame 过期（旋转/控件隐藏）时面板飞出屏外。
            let anchoredBottom = anchorFrame == .zero
                ? bottomPadding
                : min(max(geo.frame(in: .global).maxY
                              - anchorFrame.minY + 8,
                          bottomPadding),
                      geo.size.height * 0.35)
            let anchoredTop = !topAnchored ? 0
                : anchorFrame == .zero ? 64
                : min(max(anchorFrame.maxY
                              - geo.frame(in: .global).minY + 6,
                          56),
                      geo.size.height * 0.35)
            let pointAnchored = pointAnchor != .zero
                && !fullScreen && !expandable
            let panelWidth = pointAnchored
                ? min(maxWidth, geo.size.width * 0.82)
                : lerp(min(maxWidth,
                           geo.size.width * widthFraction),
                       geo.size.width)
            let rawContentH = contentHeight(
                geo: geo,
                anchoredBottom: topAnchored || pointAnchored
                    ? 0 : anchoredBottom,
                anchoredTop: pointAnchored ? 0 : anchoredTop)
            let panelHeight = min(rawContentH + 56,
                                  geo.size.height - 96)
            let contentH = pointAnchored
                ? max(80, panelHeight - 56) : rawContentH
            let globalOriginY = geo.frame(in: .global).minY
            let anchorMinY = pointAnchor.minY - globalOriginY
            let anchorMaxY = pointAnchor.maxY - globalOriginY
            let panelX = min(
                max(pointAnchor.midX
                    - geo.frame(in: .global).minX
                    - panelWidth / 2, 12),
                max(12, geo.size.width - panelWidth - 12))
            let aboveY = anchorMinY - panelHeight - 8
            let belowY = anchorMaxY + 8
            let panelY = aboveY >= geo.safeAreaInsets.top + 8
                ? aboveY
                : min(belowY,
                      max(geo.safeAreaInsets.top + 8,
                          geo.size.height - panelHeight - 12))
            let pointTransitionAnchor = UnitPoint(
                x: min(1, max(0, (pointAnchor.midX
                    - geo.frame(in: .global).minX
                    - panelX) / max(panelWidth, 1))),
                y: panelY < anchorMinY ? 1 : 0)
            ZStack(alignment: pointAnchored ? .topLeading
                    : topAnchored
                    ? (trailingAnchored ? .topTrailing : .top)
                    : (trailingAnchored
                       ? .bottomTrailing : .bottom)) {
                Color.black.opacity(fullScreen ? 0 : 0.25)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .accessibilityLabel(closeLabel)
                    .accessibilityAddTraits(.isButton)
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if expandable || fullScreen {
                            Capsule()
                                .fill(.secondary.opacity(0.55))
                                .frame(width: 40, height: 5)
                                .padding(.top, 8)
                                .accessibilityLabel(
                                    fullScreen ? "下拉关闭"
                                    : expanded ? "缩回浮动面板"
                                             : "展开全屏浏览")
                                .accessibilityAddTraits(.isButton)
                                .onTapGesture {
                                    if fullScreen {
                                        close()
                                    } else {
                                        withAnimation(panelAnimation) {
                                            expanded.toggle()
                                        }
                                    }
                                }
                        }
                        HStack {
                            Text(title).font(.headline).foregroundStyle(.primary)
                            Spacer()
                            // Full-screen detail returns by
                            // pull-down (grabber tap is the
                            // accessible equivalent); no
                            // chevron competing with it.
                            if !fullScreen {
                            Button { close() } label: {
                                Image(systemName: "chevron.down")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(closeLabel)
                            }
                        }
                        .frame(minHeight: 44)
                        .padding(.horizontal, 20)
                        .padding(.top, expandable || fullScreen
                                 ? 2 : 8)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                dragTranslation =
                                    value.translation.height
                            }
                            .onEnded { _ in settleDrag() })
                    content()
                        // Explicit width = current panel
                        // width: during swipe-expand the
                        // content reflows with the panel
                        // instead of keeping an intrinsic
                        // wider width (overflow/jump).
                        .frame(width: panelWidth)
                        .frame(height: contentH)
                }
                .frame(width: panelWidth)
                // Safe-area top padding inside the style
                // so the full-screen solid background
                // reaches the top edge, not just below it.
                .padding(.top, fullScreen
                         ? geo.safeAreaInsets.top : 0)
                .floatingPanelStyle(expandedProgress: progress)
                .foregroundStyle(.primary)
                .tint(AppTheme.accent)
                .padding(.trailing, pointAnchored ? 0
                         : trailingAnchored
                         ? lerp(trailingPadding, 0) : 0)
                .padding(.top, pointAnchored ? 0
                         : topAnchored ? anchoredTop : 0)
                .padding(.bottom, pointAnchored ? 0
                         : fullScreen ? 0
                         : topAnchored ? 0
                         : keyboardHeight > 0
                         ? max(lerp(anchoredBottom, 0),
                               keyboardHeight
                                   - geo.safeAreaInsets.bottom + 12)
                         : lerp(anchoredBottom, 0))
                .offset(x: pointAnchored ? panelX : 0,
                        y: pointAnchored ? panelY
                            : pullDownExcess)
                .transition(pointAnchored
                    ? AnyTransition.scale(
                        scale: 0.92,
                        anchor: pointTransitionAnchor)
                        .combined(with: .opacity)
                    : trailingAnchored || topAnchored
                    ? AnyTransition.scale(
                        scale: 0.92,
                        anchor: topAnchored
                            ? UnitPoint(x: transitionAnchor.x, y: 0)
                            : transitionAnchor)
                        .combined(with: .opacity)
                    : AnyTransition.move(edge: .bottom)
                        .combined(with: .opacity))
                // 内容区下拉：仅内容滚到顶部时跟手缩回/关闭，
                // 滚动中途不触发，避免与内容滚动冲突。
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard expandable || fullScreen,
                                  contentAtTop,
                                  value.translation.height > 0
                            else { return }
                            dragTranslation =
                                value.translation.height * 0.7
                        }
                        .onEnded { _ in
                            guard expandable || fullScreen,
                                  contentAtTop,
                                  dragTranslation > 0 else { return }
                            settleDrag()
                        })
            }
            .animation(panelAnimation, value: keyboardHeight)
            .animation(panelAnimation, value: expanded)
        }
        .ignoresSafeArea(edges: fullScreen ? .all : [])
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let frame = note.userInfo?[
                UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                keyboardHeight = max(
                    0, UIScreen.main.bounds.height - frame.origin.y)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardHeight = 0
        }
    }
}
