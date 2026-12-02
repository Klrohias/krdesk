import SwiftUI

enum DesktopKeyboardMode: String, CaseIterable, Identifiable {
    case ime = "输入法"
    case standard = "键盘"
    var id: String { rawValue }
}

struct KeyboardDock: View {
    let client: ClientController
    let mode: DesktopKeyboardMode
    let availableHeight: CGFloat
    let choose: (DesktopKeyboardMode) -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(DesktopKeyboardMode.allCases) { item in
                    Button(item.rawValue) { choose(item) }
                        .buttonStyle(.borderedProminent)
                        .tint(item == mode ? .accentColor : .secondary.opacity(0.3))
                        .disabled(item == .ime && !client.supportsTextInput)
                        .accessibilityAddTraits(item == mode ? .isSelected : [])
                        .accessibilityIdentifier(item == .ime ? "keyboard-mode-ime" : "keyboard-mode-standard")
                }
                Spacer()
                Button("收起", action: close).buttonStyle(.bordered)
                    .accessibilityIdentifier("keyboard-dismiss")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            if mode == .standard {
                StandardKeyboard(client: client, availableHeight: availableHeight)
            }
        }
        .background(alignment: .bottomLeading) {
            if mode == .ime, client.supportsTextInput {
                RemoteKeyboard(client: client, close: close)
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
            }
        }
        .background(.regularMaterial)
    }
}

private struct RemoteKey: Identifiable {
    let label: String
    let usage: UInt16
    var shifted: String? = nil
    var width: CGFloat = 1
    var modifier = false
    var id: UInt16 { usage }
}

private struct StandardKeyboard: View {
    let client: ClientController
    let availableHeight: CGFloat
    @State private var modifiers = Set<UInt16>()
    @State private var caps = false

    private static let rows: [[RemoteKey]] = [
        [RemoteKey(label: "Esc", usage: 41)] + (1...12).map { RemoteKey(label: "F\($0)", usage: UInt16(57 + $0)) },
        [RemoteKey(label: "`", usage: 53, shifted: "~")] + zip("1234567890", "!@#$%^&*()").enumerated().map { index, pair in
            RemoteKey(label: String(pair.0), usage: UInt16(30 + index), shifted: String(pair.1))
        } + [RemoteKey(label: "-", usage: 45, shifted: "_"), RemoteKey(label: "=", usage: 46, shifted: "+"),
             RemoteKey(label: "⌫", usage: 42, width: 1.4)],
        [RemoteKey(label: "Tab", usage: 43, width: 1.35)] + letters("qwertyuiop") + [
            RemoteKey(label: "[", usage: 47, shifted: "{"), RemoteKey(label: "]", usage: 48, shifted: "}"),
            RemoteKey(label: "\\", usage: 49, shifted: "|")],
        [RemoteKey(label: "Caps", usage: 57, width: 1.45)] + letters("asdfghjkl") + [
            RemoteKey(label: ";", usage: 51, shifted: ":"), RemoteKey(label: "'", usage: 52, shifted: "\""),
            RemoteKey(label: "↵", usage: 40, width: 1.4)],
        [RemoteKey(label: "⇧", usage: 225, width: 1.25, modifier: true)] + letters("zxcvbnm") + [
            RemoteKey(label: ",", usage: 54, shifted: "<"), RemoteKey(label: ".", usage: 55, shifted: ">"),
            RemoteKey(label: "/", usage: 56, shifted: "?"), RemoteKey(label: "Home", usage: 74), RemoteKey(label: "End", usage: 77)],
        [RemoteKey(label: "Ctrl", usage: 224, modifier: true), RemoteKey(label: "Alt", usage: 226, modifier: true),
         RemoteKey(label: "⌘", usage: 227, modifier: true), RemoteKey(label: "空格", usage: 44, width: 3.3),
         RemoteKey(label: "Del", usage: 76), RemoteKey(label: "←", usage: 80), RemoteKey(label: "↑", usage: 82),
         RemoteKey(label: "↓", usage: 81), RemoteKey(label: "→", usage: 79),
         RemoteKey(label: "PgUp", usage: 75, width: 1.2), RemoteKey(label: "PgDn", usage: 78, width: 1.2)],
    ]

    var body: some View {
        let height = min(40, max(25, availableHeight * 0.054))
        GeometryReader { geometry in
            VStack(spacing: 3) {
                ForEach(Self.rows.indices, id: \.self) { index in
                    let row = Self.rows[index]
                    let unit = max(0, geometry.size.width - CGFloat(row.count - 1) * 3) / row.reduce(0) { $0 + $1.width }
                    HStack(spacing: 3) {
                        ForEach(row) { key in
                            keyButton(key).frame(width: unit * key.width, height: height)
                        }
                    }
                }
            }
        }
        .frame(height: height * CGFloat(Self.rows.count) + 3 * CGFloat(Self.rows.count - 1))
        .padding(.horizontal, 5)
        .padding(.bottom, 6)
    }

    private func keyButton(_ key: RemoteKey) -> some View {
        let selected = modifiers.contains(key.usage) || key.usage == 57 && caps
        let shifted = modifiers.contains(225)
        let letter = (4...29).contains(key.usage)
        let label = letter && shifted != caps ? key.label.uppercased() : shifted ? key.shifted ?? key.label : key.label
        return Button {
            if key.modifier {
                if selected { modifiers.remove(key.usage) } else { modifiers.insert(key.usage) }
            } else {
                if key.usage == 57 { caps.toggle() }
                client.keyStroke(key.usage, modifiers: modifiers.sorted())
                modifiers.removeAll()
            }
        } label: {
            Text(label).font(.system(size: label.count > 2 ? 11 : 15))
                .lineLimit(1).minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(selected ? Color.accentColor : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(key.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("remote-key-\(key.usage)")
    }

    private static func letters(_ row: String) -> [RemoteKey] {
        row.utf8.map { RemoteKey(label: String(UnicodeScalar($0)), usage: UInt16($0 - 97 + 4)) }
    }
}
