import CoreGraphics

struct DesktopViewport {
    private(set) var scale: CGFloat = 1
    private var center = CGPoint(x: 0.5, y: 0.5)

    func frame(in canvas: CGRect, fitting fit: CGRect) -> CGRect {
        let width = fit.width * scale
        let height = fit.height * scale
        return CGRect(x: origin(canvas.midX, canvas.width, width, center.x),
                      y: origin(canvas.midY, canvas.height, height, center.y), width: width, height: height)
    }

    mutating func zoom(in canvas: CGRect, fitting fit: CGRect, from previous: CGPoint, to current: CGPoint, factor: CGFloat) {
        let old = frame(in: canvas, fitting: fit)
        guard !old.isEmpty, factor.isFinite, factor > 0 else { return }
        scale = min(4, max(1, scale * factor))
        if scale == 1 { self = Self(); return }
        center = CGPoint(x: (previous.x - old.minX) / old.width + (canvas.midX - current.x) / (fit.width * scale),
                         y: (previous.y - old.minY) / old.height + (canvas.midY - current.y) / (fit.height * scale))
        center = normalized(canvas.center, in: frame(in: canvas, fitting: fit))
    }

    mutating func follow(_ pointer: CGPoint, in canvas: CGRect, fitting fit: CGRect) {
        let desktop = frame(in: canvas, fitting: fit)
        let visible = desktop.intersection(canvas)
        guard scale > 1, !visible.isEmpty else { return }
        let x = desktop.minX + desktop.width * pointer.x
        let y = desktop.minY + desktop.height * pointer.y
        let marginX = min(40, visible.width / 2)
        let marginY = min(40, visible.height / 2)
        let targetX = min(max(x, visible.minX + marginX), visible.maxX - marginX)
        let targetY = min(max(y, visible.minY + marginY), visible.maxY - marginY)
        center = normalized(canvas.center, in: desktop.offsetBy(dx: targetX - x, dy: targetY - y))
    }

    private func origin(_ midpoint: CGFloat, _ available: CGFloat, _ extent: CGFloat, _ center: CGFloat) -> CGFloat {
        if extent <= available { return midpoint - extent / 2 }
        return min(midpoint - available / 2, max(midpoint + available / 2 - extent, midpoint - extent * center))
    }
}

func normalized(_ point: CGPoint, in frame: CGRect) -> CGPoint {
    clampedPointer(CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height))
}

func clampedPointer(_ point: CGPoint) -> CGPoint {
    CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
