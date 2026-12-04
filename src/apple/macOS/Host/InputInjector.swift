import CoreGraphics
import KRDeskCore

@MainActor
final class InputInjector {
    private let source = CGEventSource(stateID: .privateState)
    private var keys = Set<UInt16>()
    private var buttons = Set<UInt8>()
    private var position: CGPoint?
    private var pointerSequence: UInt32?
    private var bounds: CGRect

    init(display: CGDirectDisplayID) { bounds = CGDisplayBounds(display) }

    func receive(_ event: Wire.Input) {
        switch event.kind {
        case .key:
            if let usage = event.key, let down = event.down { keyboard(usage, down: down) }
        case .button:
            if let button = event.button, let down = event.down, let pointer = event.pointer, button <= 2 {
                move(pointer, post: false)
                mouse(button, down: down, point: coordinates(pointer), clicks: event.clicks ?? 1)
            }
        case .scroll:
            if let pointer = event.pointer { move(pointer) }
            if let dx = event.dx, let dy = event.dy {
                let scroll = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                     wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
                scroll?.flags = flags
                scroll?.post(tap: .cghidEventTap)
            }
        case .releaseAll: releaseAll()
        case .text: if let text = event.text { insertText(text) }
        }
    }

    private func insertText(_ text: String) {
        var units: [UInt16] = []
        func flush() {
            guard !units.isEmpty else { return }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.flags = []
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                event.post(tap: .cghidEventTap)
            }
            units.removeAll(keepingCapacity: true)
        }
        for character in text {
            if let usage: UInt16 = switch character {
            case "\t": 43
            case "\n", "\r", "\r\n": 40
            default: nil
            } {
                flush()
                keyboard(usage, down: true)
                keyboard(usage, down: false)
                continue
            }
            for scalar in character.unicodeScalars {
                let scalarUnits = String(scalar).utf16
                if units.count + scalarUnits.count > 20 { flush() }
                units.append(contentsOf: scalarUnits)
            }
        }
        flush()
    }

    func move(_ pointer: Wire.Pointer, post: Bool = true) {
        if let sequence = pointerSequence, Int32(bitPattern: pointer.sequence &- sequence) <= 0 { return }
        pointerSequence = pointer.sequence
        let point = coordinates(pointer)
        position = point
        guard post else { return }
        let button = buttons.min() ?? 0
        let type: CGEventType = buttons.isEmpty ? .mouseMoved : (button == 0 ? .leftMouseDragged : button == 1 ? .rightMouseDragged : .otherMouseDragged)
        postMouse(type: type, button: button, point: point)
    }

    func releaseAll() {
        for button in buttons.sorted() { mouse(button, down: false) }
        for usage in keys.sorted() { keyboard(usage, down: false) }
    }

    private var flags: CGEventFlags {
        keys.reduce(into: CGEventFlags()) { result, usage in
            if let modifier = HIDKeys.modifier(usage: usage) { result.insert(modifier) }
        }
    }

    private func keyboard(_ usage: UInt16, down: Bool) {
        guard let key = HIDKeys.macKey(usage: usage) else { return }
        let isRepeat = down && keys.contains(usage)
        if down { keys.insert(usage) }
        else if keys.remove(usage) == nil { return }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
        if HIDKeys.modifier(usage: usage) != nil { event.type = .flagsChanged }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
        event.post(tap: .cghidEventTap)
    }

    private func coordinates(_ pointer: Wire.Pointer) -> CGPoint {
        CGPoint(x: bounds.minX + max(0, bounds.width - 1) * Double(pointer.x) / 65_535,
                y: bounds.minY + max(0, bounds.height - 1) * Double(pointer.y) / 65_535)
    }

    private func mouse(_ button: UInt8, down: Bool, point: CGPoint? = nil, clicks: UInt8 = 1) {
        guard let position = point ?? position else { return }
        if down { buttons.insert(button) }
        else if buttons.remove(button) == nil { return }
        let type: CGEventType
        switch (button, down) {
        case (0, true): type = .leftMouseDown
        case (0, false): type = .leftMouseUp
        case (1, true): type = .rightMouseDown
        case (1, false): type = .rightMouseUp
        case (_, true): type = .otherMouseDown
        case (_, false): type = .otherMouseUp
        }
        postMouse(type: type, button: button, point: position, clicks: clicks)
    }

    private func postMouse(type: CGEventType, button: UInt8, point: CGPoint, clicks: UInt8 = 0) {
        guard let mouse = CGMouseButton(rawValue: UInt32(button)),
              let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: mouse)
        else { return }
        event.flags = flags
        event.setIntegerValueField(.mouseEventClickState, value: Int64(min(clicks, 3)))
        event.post(tap: .cghidEventTap)
    }
}
