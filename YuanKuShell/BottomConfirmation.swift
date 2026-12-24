import SwiftUI
import UIKit

// iOS 26/27 起系统 confirmationDialog 改为锚定触发按钮的 popover 样式
// （顶部中间带箭头），Scott 不接受。全 App 统一改走这里：底部 action sheet
// 呈现，签名与 confirmationDialog 一致，调用点只换名字。
// 用 UIHostingController 从最上层 VC 呈现，避免同一视图链多个 .sheet
// 互相吞掉；按钮点击由容器 simultaneousGesture 兜底关闭（等价系统自动关闭）。
extension View {
    func bottomConfirmationDialog<Actions: View, Message: View>(
        _ title: String,
        isPresented: Binding<Bool>,
        titleVisibility: Visibility = .visible,
        @ViewBuilder actions: @escaping () -> Actions,
        @ViewBuilder message: @escaping () -> Message
    ) -> some View {
        modifier(BottomConfirmationModifier(
            title: title,
            isPresented: isPresented,
            titleVisibility: titleVisibility,
            actions: actions,
            message: message))
    }
}

private struct BottomConfirmationModifier<Actions: View, Message: View>: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    let titleVisibility: Visibility
    let actions: () -> Actions
    let message: () -> Message

    @State private var host: UIHostingController<AnyView>?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, presented in
                if presented {
                    present(attempt: 0)
                } else {
                    dismissHost()
                }
            }
    }

    private func present(attempt: Int) {
        guard host == nil, isPresented else { return }
        guard let top = Self.topViewController(), top.presentedViewController == nil else {
            // 上一个弹窗还在关闭动画中，等它落定再呈现（链式确认）。
            if attempt < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    present(attempt: attempt + 1)
                }
            } else {
                isPresented = false
            }
            return
        }
        let dismiss = { [self] in
            if isPresented { isPresented = false }
            dismissHost()
        }
        let sheet = BottomConfirmationSheet(
            title: title,
            titleVisibility: titleVisibility,
            actions: actions,
            message: message,
            onDismiss: dismiss)
        let vc = UIHostingController(rootView: AnyView(sheet))
        vc.modalPresentationStyle = .overFullScreen
        vc.view.backgroundColor = .clear
        host = vc
        top.present(vc, animated: false)
    }

    private func dismissHost() {
        guard let vc = host else { return }
        host = nil
        vc.dismiss(animated: false)
    }

    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

private struct BottomConfirmationSheet<Actions: View, Message: View>: View {
    let title: String
    let titleVisibility: Visibility
    let actions: () -> Actions
    let message: () -> Message
    let onDismiss: () -> Void

    @State private var shown = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(shown ? 0.35 : 0)
                .ignoresSafeArea()
                .onTapGesture { close() }
            VStack(spacing: 8) {
                VStack(spacing: 6) {
                    if titleVisibility == .visible {
                        Text(title)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                    }
                    message()
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 6)

                VStack(spacing: 8) {
                    actions()
                }
                .buttonStyle(BottomConfirmationButtonStyle())
                // 任一按钮点击后关闭（系统 confirmationDialog 的自动关闭语义）；
                // 稍延迟让按钮 action 先执行。
                .simultaneousGesture(TapGesture().onEnded {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { close() }
                })
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            // Build 57 底色统一：regularMaterial 之上染
            // 资源库页面底色（--bg），与各页一致。
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 28,
                                     style: .continuous)
                        .fill(.regularMaterial)
                    RoundedRectangle(cornerRadius: 28,
                                     style: .continuous)
                        .fill(AppTheme.pageBackground(colorScheme)
                            .opacity(0.88))
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .offset(y: shown ? 0 : 420)
            .gesture(
                DragGesture(minimumDistance: 24)
                    .onEnded { value in
                        if value.translation.height > 40 { close() }
                    })
        }
        .onAppear {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                shown = true
            }
        }
    }

    private func close() {
        withAnimation(.easeIn(duration: 0.22)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { onDismiss() }
    }
}

private struct BottomConfirmationButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(configuration.role == .cancel ? .semibold : .regular))
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.secondary.opacity(configuration.isPressed ? 0.28 : 0.16)))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
