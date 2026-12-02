import SwiftUI

struct FloatingDesktopMenu: View {
    @Binding var onRight: Bool
    @Binding var fraction: Double
    let area: CGSize
    let open: () -> Void

    @GestureState private var translation: CGSize = .zero
    private let margin: CGFloat = 34

    var body: some View {
        let left = min(margin, area.width / 2)
        let right = max(left, area.width - margin)
        let top = min(margin, area.height / 2)
        let bottom = max(top, area.height - margin)
        let resting = CGPoint(x: onRight ? right : left, y: top + (bottom - top) * fraction)
        let placement: (CGSize) -> CGPoint = { delta in
            CGPoint(x: min(right, max(left, resting.x + delta.width)),
                    y: min(bottom, max(top, resting.y + delta.height)))
        }
        Button(action: open) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Color.accentColor, in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.24)) }
                .contentShape(Circle())
                .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($translation) { value, state, _ in state = value.translation }
            .onEnded { value in
                let point = placement(value.translation)
                withAnimation(.easeOut(duration: 0.18)) {
                    onRight = point.x >= area.width / 2
                    if bottom > top { fraction = (point.y - top) / (bottom - top) }
                }
            })
        .position(placement(translation))
        .accessibilityLabel("打开远程菜单")
        .accessibilityIdentifier("desktop-menu-button")
    }
}

struct DesktopDrawer: View {
    let client: ClientController
    let mode: DesktopInputMode
    let zoomed: Bool
    let close: () -> Void
    let chooseMode: (DesktopInputMode) -> Void
    let openKeyboard: () -> Void
    let openQuality: () -> Void
    let resetZoom: () -> Void
    let disconnect: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("远程控制").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text(client.status).font(.caption).foregroundStyle(.secondary)
                        if !client.stats.isEmpty { Text(client.stats).font(.caption).foregroundStyle(.secondary) }
                        if !client.error.isEmpty { Text(client.error).font(.caption).foregroundStyle(.red) }
                    }
                    Spacer(minLength: 4)
                    Button("收起", action: close).accessibilityIdentifier("desktop-menu-close")
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("操作模式").font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        modeButton(.touch, icon: "hand.tap")
                        modeButton(.trackpad, icon: "cursorarrow")
                    }
                    Text(mode == .touch ? "轻点画面 · 滑动拖动 · 长按右键" : "滑动移动光标 · 轻点左键 · 长按后滑动拖动")
                    Text(mode == .touch ? "双指滑动滚动 · 双指轻点右键" : "双指捏合缩放 · 双指滑动滚动 · 双指轻点右键")
                }
                .font(.caption)
                .padding(12)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                .disabled(!client.canInput)
                HStack(spacing: 8) {
                    action("键盘", icon: "keyboard", id: "desktop-open-keyboard", openKeyboard)
                    action("画质", icon: "slider.horizontal.3", id: "desktop-quality", openQuality)
                }
                .disabled(!client.canInput)
                if zoomed { action("重置画面缩放", icon: "arrow.counterclockwise", id: "desktop-reset-zoom", resetZoom) }
                action(client.muted ? "恢复声音" : "静音", icon: client.muted ? "speaker.slash" : "speaker.wave.2",
                       id: "desktop-audio") { client.muted.toggle() }
                action("断开连接", icon: "xmark.circle", id: "desktop-disconnect", disconnect)
                    .tint(.red)
            }
            .padding(18)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .shadow(color: .black.opacity(0.35), radius: 12)
        .accessibilityIdentifier("desktop-drawer")
    }

    private func modeButton(_ value: DesktopInputMode, icon: String) -> some View {
        Button { chooseMode(value) } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(value.rawValue).font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(value == mode ? Color.accentColor.opacity(0.65) : .white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(value == mode ? .isSelected : [])
        .accessibilityIdentifier(value == .touch ? "desktop-mode-touch" : "desktop-mode-trackpad")
    }

    private func action(_ title: String, icon: String, id: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon).font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier(id)
    }
}
