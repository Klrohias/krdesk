import AppKit
import AVFoundation
import KRDeskCore
import SwiftUI

struct ViewerCanvas: NSViewRepresentable {
    let client: ClientController
    let configuration: Wire.VideoConfig?

    func makeNSView(context: Context) -> RemoteCanvas {
        RemoteCanvas(client: client)
    }

    func updateNSView(_ view: RemoteCanvas, context: Context) {
        view.configuration = configuration
    }
}

@MainActor
final class RemoteCanvas: NSView {
    weak var client: ClientController?
    var configuration: Wire.VideoConfig?
    private var tracker: NSTrackingArea?
    private var modifiers = Set<UInt16>()
    private var pointerSequence: UInt32 = 0
    private var lastMove: UInt64 = 0
    private var lastPointer: Wire.Pointer?
    private var scrollRemainder = CGVector.zero

    init(client: ClientController) {
        self.client = client
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(client.layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(client:)") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        client?.layer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracker { removeTrackingArea(tracker) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracker = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            window.isRestorable = false
            window.acceptsMouseMovedEvents = true
            NotificationCenter.default.addObserver(self, selector: #selector(releaseInput),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        } else {
            releaseInput()
        }
    }

    override func resignFirstResponder() -> Bool {
        releaseInput()
        return super.resignFirstResponder()
    }

    @objc private func releaseInput() {
        modifiers.removeAll()
        scrollRemainder = .zero
        client?.input(.init(.releaseAll))
    }

    override func keyDown(with event: NSEvent) { sendKey(event, down: true) }
    override func keyUp(with event: NSEvent) { sendKey(event, down: false) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, client?.canInput == true,
              HIDKeys.usage(macKey: event.keyCode) != nil else { return super.performKeyEquivalent(with: event) }
        sendKey(event, down: true)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard let usage = HIDKeys.usage(macKey: event.keyCode), let modifier = HIDKeys.modifier(usage: usage) else { return }
        let present = event.modifierFlags.rawValue & UInt(modifier.rawValue) != 0
        let holdsOther = modifiers.contains { $0 != usage && HIDKeys.modifier(usage: $0) == modifier }
        let down = present && (!holdsOther || !modifiers.contains(usage))
        if down { modifiers.insert(usage) } else { modifiers.remove(usage) }
        client?.input(.init(.key, key: usage, down: down))
    }

    override func mouseMoved(with event: NSEvent) { sendMove(event) }
    override func mouseDragged(with event: NSEvent) { sendMove(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMove(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMove(event) }
    override func mouseDown(with event: NSEvent) { sendButton(event, button: 0, down: true) }
    override func mouseUp(with event: NSEvent) { sendButton(event, button: 0, down: false) }
    override func rightMouseDown(with event: NSEvent) { sendButton(event, button: 1, down: true) }
    override func rightMouseUp(with event: NSEvent) { sendButton(event, button: 1, down: false) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { sendButton(event, button: 2, down: true) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { sendButton(event, button: 2, down: false) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let client, client.canInput, let pointer = point(event) else { return }
        // The wire uses pixels. Match the Windows viewer's 40 px per wheel tick.
        let pixelsPerUnit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 40
        func delta(_ value: CGFloat, remainder: inout CGFloat) -> Int16 {
            guard value.isFinite else { return 0 }
            let total = value + remainder
            let whole = total.rounded(.towardZero)
            remainder = total - whole
            return Int16(min(CGFloat(Int16.max), max(CGFloat(Int16.min), whole)))
        }
        let dx = delta(event.scrollingDeltaX * pixelsPerUnit, remainder: &scrollRemainder.dx)
        let dy = delta(event.scrollingDeltaY * pixelsPerUnit, remainder: &scrollRemainder.dy)
        if dx != 0 || dy != 0 { client.input(.init(.scroll, pointer: pointer, dx: dx, dy: dy)) }
    }

    private func sendKey(_ event: NSEvent, down: Bool) {
        if let usage = HIDKeys.usage(macKey: event.keyCode) { client?.input(.init(.key, key: usage, down: down)) }
    }

    private func sendMove(_ event: NSEvent) {
        let now = uptimeMicroseconds()
        guard now - lastMove >= 4_000, let pointer = point(event) else { return }
        lastMove = now
        client?.pointer(pointer)
    }

    private func sendButton(_ event: NSEvent, button: UInt8, down: Bool) {
        if down { window?.makeFirstResponder(self) }
        guard let pointer = point(event) ?? (down ? nil : lastPointer) else { return }
        client?.input(.init(.button, down: down, button: button, pointer: pointer, clicks: UInt8(clamping: event.clickCount)))
    }

    private func point(_ event: NSEvent) -> Wire.Pointer? {
        guard let configuration, bounds.width > 0, bounds.height > 0 else { return nil }
        let target = AVMakeRect(aspectRatio: NSSize(width: Int(configuration.width), height: Int(configuration.height)),
                                insideRect: bounds)
        let location = convert(event.locationInWindow, from: nil)
        guard target.contains(location), target.width > 0, target.height > 0 else { return nil }
        pointerSequence &+= 1
        let x = UInt16(clamping: Int(((location.x - target.minX) / target.width * 65_535).rounded()))
        let y = UInt16(clamping: Int(((target.maxY - location.y) / target.height * 65_535).rounded()))
        let pointer = Wire.Pointer(sequence: pointerSequence, x: x, y: y)
        lastPointer = pointer
        return pointer
    }
}
