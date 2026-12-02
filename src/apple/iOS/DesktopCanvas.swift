import AVFoundation
import KRDeskCore
import SwiftUI
import UIKit

struct DesktopCanvas: UIViewRepresentable {
    let client: ClientController
    let configuration: Wire.VideoConfig?

    func makeUIView(context: Context) -> CanvasView { CanvasView(client: client) }

    func updateUIView(_ view: CanvasView, context: Context) {
        view.configuration = configuration
    }

    static func dismantleUIView(_ view: CanvasView, coordinator: ()) {
        view.releaseDrag()
        view.detachDisplay()
    }
}

final class CanvasView: UIView, UIGestureRecognizerDelegate {
    private let client: ClientController
    var configuration: Wire.VideoConfig? {
        didSet { setNeedsLayout() }
    }
    private var sequence: UInt32 = 0
    private var dragPoint: Wire.Pointer?
    private var scrollPoint: Wire.Pointer?

    private var videoRect: CGRect {
        guard let configuration, !bounds.isEmpty else { return .zero }
        return AVMakeRect(aspectRatio: CGSize(width: Int(configuration.width), height: Int(configuration.height)),
                          insideRect: bounds)
    }

    init(client: ClientController) {
        self.client = client
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        layer.addSublayer(client.layer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(click))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(click))
        doubleTap.numberOfTapsRequired = 2
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightClick))
        rightTap.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(rightClick))
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        tap.require(toFail: doubleTap)
        tap.require(toFail: rightTap)
        for gesture in [tap, doubleTap, rightTap, hold, drag, scroll] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        client.layer.frame = videoRect
        CATransaction.commit()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        client.canInput && videoRect.contains(gestureRecognizer.location(in: self))
    }

    func detachDisplay() {
        if client.layer.superlayer === layer { client.layer.removeFromSuperlayer() }
    }

    func releaseDrag() {
        guard let dragPoint else { return }
        self.dragPoint = nil
        let pointer = Wire.Pointer(sequence: nextSequence(), x: dragPoint.x, y: dragPoint.y)
        client.input(.init(.button, down: false, button: 0, pointer: pointer))
    }

    @objc private func click(_ gesture: UITapGestureRecognizer) {
        guard let pointer = point(gesture.location(in: self)) else { return }
        for count in 1...gesture.numberOfTapsRequired {
            sendClick(button: 0, at: pointer, clicks: UInt8(count))
        }
    }

    @objc private func rightClick(_ gesture: UIGestureRecognizer) {
        guard gesture.state == .began || gesture is UITapGestureRecognizer,
              let pointer = point(gesture.location(in: self)) else { return }
        sendClick(button: 1, at: pointer)
    }

    private func sendClick(button: UInt8, at pointer: Wire.Pointer, clicks: UInt8 = 1) {
        client.input(.init(.button, down: true, button: button, pointer: pointer, clicks: clicks))
        client.input(.init(.button, down: false, button: button, pointer: pointer, clicks: clicks))
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            let translation = gesture.translation(in: self)
            let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            guard let pointer = point(start) else { return }
            dragPoint = pointer
            client.input(.init(.button, down: true, button: 0, pointer: pointer))
        case .changed:
            guard dragPoint != nil, let pointer = point(location, clamp: true) else { return }
            dragPoint = pointer
            client.pointer(pointer)
        case .ended:
            if dragPoint != nil, let pointer = point(location, clamp: true) { dragPoint = pointer }
            releaseDrag()
        case .cancelled, .failed:
            releaseDrag()
        default:
            break
        }
    }

    @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            scrollPoint = point(gesture.location(in: self))
            gesture.setTranslation(.zero, in: self)
        case .changed:
            guard let scrollPoint else { return }
            let translation = gesture.translation(in: self)
            let dx = Int16(clamping: Int(translation.x.rounded(.towardZero)))
            let dy = Int16(clamping: Int(translation.y.rounded(.towardZero)))
            guard dx != 0 || dy != 0 else { return }
            gesture.setTranslation(CGPoint(x: translation.x - CGFloat(dx), y: translation.y - CGFloat(dy)), in: self)
            let pointer = Wire.Pointer(sequence: nextSequence(), x: scrollPoint.x, y: scrollPoint.y)
            client.input(.init(.scroll, pointer: pointer, dx: dx, dy: dy))
        default:
            scrollPoint = nil
        }
    }

    private func point(_ location: CGPoint, clamp: Bool = false) -> Wire.Pointer? {
        let rect = videoRect
        guard !rect.isEmpty, clamp || rect.contains(location) else { return nil }
        let x = Int(((location.x - rect.minX) / rect.width * 65_535).rounded())
        let y = Int(((location.y - rect.minY) / rect.height * 65_535).rounded())
        return Wire.Pointer(sequence: nextSequence(), x: UInt16(clamping: x), y: UInt16(clamping: y))
    }

    private func nextSequence() -> UInt32 {
        sequence &+= 1
        return sequence
    }
}
