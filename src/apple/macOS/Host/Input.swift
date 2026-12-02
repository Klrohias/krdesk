import AppKit
import CoreGraphics
import KRDeskCore

enum HIDKeys {
    private static let mapping: [UInt16: UInt16] = [
        0: 4, 1: 22, 2: 7, 3: 9, 4: 11, 5: 10, 6: 29, 7: 27, 8: 6, 9: 25,
        10: 100, 11: 5, 12: 20, 13: 26, 14: 8, 15: 21, 16: 28, 17: 23,
        18: 30, 19: 31, 20: 32, 21: 33, 22: 35, 23: 34, 24: 46, 25: 38,
        26: 36, 27: 45, 28: 37, 29: 39, 30: 48, 31: 18, 32: 24, 33: 47,
        34: 12, 35: 19, 36: 40, 37: 15, 38: 13, 39: 52, 40: 14, 41: 51,
        42: 49, 43: 54, 44: 56, 45: 17, 46: 16, 47: 55, 48: 43, 49: 44,
        50: 53, 51: 42, 53: 41, 54: 231, 55: 227, 56: 225, 57: 57, 58: 226,
        59: 224, 60: 229, 61: 230, 62: 228, 64: 108, 65: 99, 67: 85, 69: 87,
        71: 83, 75: 84, 76: 88, 78: 86, 79: 109, 80: 110, 81: 103,
        82: 98, 83: 89, 84: 90, 85: 91, 86: 92, 87: 93, 88: 94, 89: 95,
        90: 111, 91: 96, 92: 97, 96: 62, 97: 63, 98: 64, 99: 60, 100: 65,
        101: 66, 103: 68, 105: 104, 106: 107, 107: 105, 109: 67, 111: 69, 113: 106,
        114: 73, 115: 74, 116: 75, 117: 76, 118: 61, 119: 77, 120: 59,
        121: 78, 122: 58, 123: 80, 124: 79, 125: 81, 126: 82,
    ]
    private static let inverse = Dictionary(uniqueKeysWithValues: mapping.map { ($0.value, $0.key) })

    static func usage(macKey: UInt16) -> UInt16? { mapping[macKey] }
    static func macKey(usage: UInt16) -> UInt16? { inverse[usage] }

    static func modifier(usage: UInt16) -> CGEventFlags? {
        switch usage {
        case 224, 228: .maskControl
        case 225, 229: .maskShift
        case 226, 230: .maskAlternate
        case 227, 231: .maskCommand
        case 57: .maskAlphaShift
        default: nil
        }
    }
}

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
