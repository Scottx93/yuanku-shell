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

extension View {
    /// 字幕面板同款毛玻璃样式（单一来源，勿各处复制参数）。
    func floatingPanelStyle() -> some View {
        self
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 28))
            .overlay(RoundedRectangle(cornerRadius: 28)
                .stroke(.white.opacity(0.18)))
            .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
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
    var maxHeightFraction: CGFloat = 0.72
    var bottomPadding: CGFloat = 76
    var expandable: Bool = false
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
        reduceMotion ? nil : .spring(response: 0.38,
                                    dampingFraction: 0.9)
    }

    /// 0 = 浮动态，1 = 全屏态；拖动中连续变化（跟手放大）。
    private var progress: CGFloat {
        guard expandable else { return 0 }
        let base: CGFloat = expanded ? 1 : 0
        return min(1, max(0, base - dragTranslation / expandTravel))
    }

    /// 已缩回浮动态后继续下拉的超出量：面板整体跟手下移，
    /// 松手超过阈值关闭。
    private var pullDownExcess: CGFloat {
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
            } else if expandable {
                expanded = targetExpanded
            }
        }
    }

    private func lerp(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        from + (to - from) * progress
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .accessibilityLabel(closeLabel)
                    .accessibilityAddTraits(.isButton)
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if expandable {
                            Capsule()
                                .fill(.secondary.opacity(0.55))
                                .frame(width: 40, height: 5)
                                .padding(.top, 8)
                                .accessibilityLabel(
                                    expanded ? "缩回浮动面板"
                                             : "展开全屏浏览")
                                .accessibilityAddTraits(.isButton)
                                .onTapGesture {
                                    withAnimation(panelAnimation) {
                                        expanded.toggle()
                                    }
                                }
                        }
                        HStack {
                            Text(title).font(.headline)
                            Spacer()
                            Button { close() } label: {
                                Image(systemName: "chevron.down")
                                    .font(.body.weight(.semibold))
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(closeLabel)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, expandable ? 2 : 8)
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
                        .frame(maxHeight: max(
                            140,
                            min(geo.size.height
                                    * lerp(maxHeightFraction, 0.92),
                                geo.size.height - keyboardHeight - 120)))
                }
                .frame(width: lerp(min(maxWidth, geo.size.width * 0.92),
                                   geo.size.width))
                .floatingPanelStyle()
                .padding(.bottom, keyboardHeight > 0
                         ? max(lerp(bottomPadding, 0),
                               keyboardHeight
                                   - geo.safeAreaInsets.bottom + 12)
                         : lerp(bottomPadding, 0))
                .offset(y: pullDownExcess)
                .transition(.move(edge: .bottom)
                    .combined(with: .opacity))
                // 内容区下拉：仅内容滚到顶部时跟手缩回/关闭，
                // 滚动中途不触发，避免与内容滚动冲突。
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard expandable, contentAtTop,
                                  value.translation.height > 0
                            else { return }
                            dragTranslation =
                                value.translation.height * 0.7
                        }
                        .onEnded { _ in
                            guard expandable, contentAtTop,
                                  dragTranslation > 0 else { return }
                            settleDrag()
                        })
            }
            .animation(panelAnimation, value: keyboardHeight)
            .animation(panelAnimation, value: expanded)
        }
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
