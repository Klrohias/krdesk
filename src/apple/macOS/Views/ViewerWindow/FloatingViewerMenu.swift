import SwiftUI

struct FloatingViewerMenu<Content: View>: View {
    @Binding var isPresented: Bool
    let onOpen: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var edge: Edge = .trailing
    @State private var edgeFraction: CGFloat = 0.42
    @GestureState private var dragLocation: CGPoint?
    @Namespace private var dragSpace
    private let diameter: CGFloat = 48

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Button {
                if !isPresented { onOpen() }
                isPresented.toggle()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(iconOffset)
                    .frame(width: diameter, height: diameter)
                    .background(DeskStyle.accent, in: .circle)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("远程控制菜单")
            .accessibilityHint("拖动可将菜单移到画面边缘")
            .popover(isPresented: $isPresented, arrowEdge: edge, content: content)
            .highPriorityGesture(drag(in: size))
            .position(position(in: size))
        }
        .coordinateSpace(name: dragSpace)
        .clipped()
    }

    private var iconOffset: CGSize {
        if dragLocation != nil { return .zero }
        switch edge {
        case .leading: return CGSize(width: 11, height: 0)
        case .trailing: return CGSize(width: -11, height: 0)
        case .top: return CGSize(width: 0, height: 11)
        case .bottom: return .zero
        }
    }

    private func position(in size: CGSize) -> CGPoint {
        if let dragLocation {
            return CGPoint(x: min(max(dragLocation.x, 0), size.width), y: min(max(dragLocation.y, 0), size.height))
        }
        if edge == .top {
            return CGPoint(x: edgeCoordinate(in: size.width), y: 0)
        }
        return CGPoint(x: edge == .leading ? 0 : size.width, y: edgeCoordinate(in: size.height))
    }

    private func edgeCoordinate(in length: CGFloat) -> CGFloat {
        let inset = min(diameter / 2 + 8, length / 2)
        return min(max(edgeFraction * length, inset), length - inset)
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 7, coordinateSpace: .named(dragSpace))
            .updating($dragLocation) { value, location, _ in location = value.location }
            .onChanged { _ in if isPresented { isPresented = false } }
            .onEnded { value in
                let point = value.location
                let distanceToLeft = point.x
                let distanceToRight = size.width - point.x
                withAnimation(.easeOut(duration: 0.18)) {
                    if point.y <= min(distanceToLeft, distanceToRight) {
                        edge = .top
                        edgeFraction = point.x / max(1, size.width)
                    } else {
                        edge = distanceToLeft <= distanceToRight ? .leading : .trailing
                        edgeFraction = point.y / max(1, size.height)
                    }
                }
            }
    }
}
