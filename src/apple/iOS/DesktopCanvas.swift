import AVFoundation
import KRDeskCore
import SwiftUI
import UIKit

enum DesktopInputMode: String, CaseIterable {
    case touch = "触控"
    case trackpad = "鼠标"
}

struct DesktopCanvas: UIViewRepresentable {
    let client: ClientController
    let configuration: Wire.VideoConfig?
    let mode: DesktopInputMode
    let inputEnabled: Bool
    let zoomReset: Int
    let zoomChanged: (Bool) -> Void

    func makeUIView(context: Context) -> CanvasView { CanvasView(client: client) }

    func updateUIView(_ view: CanvasView, context: Context) {
        view.update(configuration: configuration, mode: mode, inputEnabled: inputEnabled, zoomReset: zoomReset)
        view.zoomChanged = zoomChanged
    }

    static func dismantleUIView(_ view: CanvasView, coordinator: ()) { view.detach() }
}

final class CanvasView: UIView {
    private enum Gesture {
        case pending, moving, dragging, twoFingers, suppressed
    }

    private enum TwoFingerAction {
        case pending, scroll, zoom
    }

    private let client: ClientController
    private let cursorLayer = CALayer()
    private var configuration: Wire.VideoConfig?
    private var mode = DesktopInputMode.touch
    private var inputEnabled = false
    private var zoomReset = 0
    private var viewport = DesktopViewport()
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var sequence: UInt32 = 0
    private var contacts: [UITouch: CGPoint] = [:]
    private var gesture = Gesture.pending
    private var start = CGPoint.zero
    private var last = CGPoint.zero
    private var began: TimeInterval = 0
    private var lastClick: (position: CGPoint, time: TimeInterval)?
    private var twoFingerAction = TwoFingerAction.pending
    private var twoFingerTap = false
    private var liftedFinger = false
    private var startSpan: CGFloat = 0
    private var lastSpan: CGFloat = 0
    private var scrollRemainder = CGPoint.zero
    private let slop: CGFloat = 8
    private let hold: TimeInterval = 0.45
    var zoomChanged: ((Bool) -> Void)?

    private var fit: CGRect {
        guard let configuration, configuration.width > 0, configuration.height > 0, !bounds.isEmpty else { return .zero }
        return AVMakeRect(aspectRatio: CGSize(width: Int(configuration.width), height: Int(configuration.height)), insideRect: bounds)
    }

    private var videoRect: CGRect { viewport.frame(in: bounds, fitting: fit) }

    init(client: ClientController) {
        self.client = client
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        clipsToBounds = true
        layer.addSublayer(client.layer)
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
        cursorLayer.cornerRadius = 8
        cursorLayer.borderWidth = 1.5
        cursorLayer.borderColor = UIColor.white.cgColor
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 1
        cursorLayer.shadowRadius = 2
        cursorLayer.shadowOffset = .zero
        layer.addSublayer(cursorLayer)
    }

    required init?(coder: NSCoder) { nil }

    func update(configuration: Wire.VideoConfig?, mode: DesktopInputMode, inputEnabled: Bool, zoomReset: Int) {
        let formatChanged = configuration?.width != self.configuration?.width || configuration?.height != self.configuration?.height
        let modeChanged = mode != self.mode
        if modeChanged || formatChanged || !inputEnabled && self.inputEnabled { cancelInput() }
        if modeChanged || formatChanged || zoomReset != self.zoomReset { viewport = DesktopViewport() }
        if configuration == nil { cursor = CGPoint(x: 0.5, y: 0.5) }
        self.configuration = configuration
        self.mode = mode
        self.inputEnabled = inputEnabled
        self.zoomReset = zoomReset
        if formatChanged && viewport.scale == 1 {
            // Avoid publishing SwiftUI state during updateUIView.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.zoomChanged?(self.viewport.scale > 1)
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if gesture != .twoFingers || twoFingerAction != .zoom { followCursor() }
        positionLayers()
    }

    func detach() {
        cancelInput()
        if client.layer.superlayer === layer { client.layer.removeFromSuperlayer() }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard inputEnabled, client.canInput, !fit.isEmpty else { return }
        let time = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
        if contacts.isEmpty, let touch = touches.first {
            start = touch.location(in: self)
            if mode == .touch, !videoRect.contains(start), touches.count == 1 { gesture = .suppressed }
            else { gesture = .pending }
            last = start
            began = time
        }
        for touch in touches { contacts[touch] = touch.location(in: self) }
        if contacts.count > 2 {
            endDrag()
            gesture = .suppressed
        } else if contacts.count == 2, gesture != .suppressed, let pair = pairGeometry() {
            if gesture != .twoFingers {
                twoFingerTap = gesture == .pending
                endDrag()
                twoFingerAction = .pending
                gesture = .twoFingers
            } else {
                twoFingerTap = false
            }
            start = pair.center
            last = pair.center
            startSpan = pair.span
            lastSpan = pair.span
            liftedFinger = false
            scrollRemainder = .zero
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where contacts[touch] != nil { contacts[touch] = touch.location(in: self) }
        if contacts.count == 2, gesture == .twoFingers, let pair = pairGeometry() {
            updatePair(center: pair.center, span: pair.span)
        } else if contacts.count == 1, let position = contacts.values.first {
            updateOneFinger(at: position, time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touches.contains(where: { contacts[$0] != nil }) else { return }
        touchesMoved(touches, with: event)
        for touch in touches { contacts.removeValue(forKey: touch) }
        if gesture == .twoFingers, !contacts.isEmpty { liftedFinger = true }
        guard contacts.isEmpty else { return }
        let time = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
        switch gesture {
        case .pending:
            click(at: last, time: time, right: time - began >= hold)
        case .dragging: endDrag()
        case .twoFingers:
            if twoFingerAction == .pending, twoFingerTap, time - began < hold { click(at: start, time: time, right: true) }
            if twoFingerAction == .zoom { followCursor(); positionLayers() }
        default: break
        }
        gesture = .suppressed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelInput() }

    private func updateOneFinger(at position: CGPoint, time: TimeInterval) {
        guard position != last else { return }
        if gesture == .pending {
            guard distance(start, position) >= slop else { return }
            lastClick = nil
            if mode == .touch || time - began >= hold {
                gesture = .dragging
                if mode == .touch { cursor = normalized(start, in: videoRect) }
                sendButton(0, down: true)
            } else {
                gesture = .moving
            }
        }
        guard gesture == .moving || gesture == .dragging else { return }
        if mode == .touch {
            cursor = normalized(position, in: videoRect)
        } else {
            let rect = videoRect
            cursor = clampedPointer(CGPoint(x: cursor.x + (position.x - last.x) * 1.25 / rect.width,
                                            y: cursor.y + (position.y - last.y) * 1.25 / rect.height))
            followCursor()
        }
        last = position
        positionLayers()
        client.pointer(pointer())
    }

    private func updatePair(center: CGPoint, span: CGFloat) {
        guard !liftedFinger else { return }
        if twoFingerAction == .pending {
            let expansion = abs(span - startSpan) / 2
            let translation = distance(start, center)
            if mode == .trackpad, expansion >= slop, expansion >= translation, startSpan > 0 {
                twoFingerAction = .zoom
            } else if translation >= slop || expansion >= slop {
                twoFingerAction = .scroll
            } else { return }
            twoFingerTap = false
            lastClick = nil
        }
        if twoFingerAction == .zoom, span > 0, lastSpan > 0 {
            let wasZoomed = viewport.scale > 1
            viewport.zoom(in: bounds, fitting: fit, from: last, to: center, factor: span / lastSpan)
            positionLayers()
            if wasZoomed != (viewport.scale > 1) { zoomChanged?(viewport.scale > 1) }
        } else if twoFingerAction == .scroll {
            if mode == .touch { cursor = normalized(start, in: videoRect) }
            scrollRemainder.x += center.x - last.x
            scrollRemainder.y += center.y - last.y
            let dx = Int16(clamping: Int(scrollRemainder.x))
            let dy = Int16(clamping: Int(scrollRemainder.y))
            if dx != 0 || dy != 0 {
                scrollRemainder.x -= CGFloat(dx)
                scrollRemainder.y -= CGFloat(dy)
                client.input(.init(.scroll, pointer: pointer(), dx: dx, dy: dy))
            }
        }
        last = center
        lastSpan = span
    }

    private func click(at position: CGPoint, time: TimeInterval, right: Bool) {
        if mode == .touch { cursor = normalized(position, in: videoRect) }
        let isDouble = !right && lastClick.map { time - $0.time < 0.32 && distance(position, $0.position) < 24 } == true
        lastClick = right || isDouble ? nil : (position, time)
        let button: UInt8 = right ? 1 : 0
        let point = pointer()
        let count: UInt8 = isDouble ? 2 : 1
        client.input(.init(.button, down: true, button: button, pointer: point, clicks: count))
        client.input(.init(.button, down: false, button: button, pointer: point, clicks: count))
    }

    private func pointer() -> Wire.Pointer {
        sequence &+= 1
        return Wire.Pointer(sequence: sequence, x: UInt16((cursor.x * 65_535).rounded()), y: UInt16((cursor.y * 65_535).rounded()))
    }

    private func sendButton(_ button: UInt8, down: Bool) {
        client.input(.init(.button, down: down, button: button, pointer: pointer()))
    }

    private func endDrag() {
        if gesture == .dragging { sendButton(0, down: false); gesture = .suppressed }
    }

    private func cancelInput() {
        endDrag()
        contacts.removeAll()
        lastClick = nil
        gesture = .suppressed
    }

    private func followCursor() {
        if mode == .trackpad, !fit.isEmpty { viewport.follow(cursor, in: bounds, fitting: fit) }
    }

    private func positionLayers() {
        let rect = videoRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        client.layer.frame = rect
        cursorLayer.position = CGPoint(x: rect.minX + rect.width * cursor.x, y: rect.minY + rect.height * cursor.y)
        cursorLayer.isHidden = mode != .trackpad || !inputEnabled || rect.isEmpty
        CATransaction.commit()
    }

    private func pairGeometry() -> (center: CGPoint, span: CGFloat)? {
        var points = contacts.values.makeIterator()
        guard let a = points.next(), let b = points.next() else { return nil }
        return (CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), distance(a, b))
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
