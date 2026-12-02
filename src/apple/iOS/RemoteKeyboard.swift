import SwiftUI
import UIKit

struct RemoteKeyboard: UIViewRepresentable {
    let client: ClientController
    let close: () -> Void

    func makeUIView(context: Context) -> RemoteTextView { RemoteTextView(client: client, close: close) }
    func updateUIView(_ view: RemoteTextView, context: Context) { view.close = close }

    static func dismantleUIView(_ view: RemoteTextView, coordinator: ()) {
        view.dismissKeyboard()
    }
}

final class RemoteTextView: UITextView, UITextViewDelegate {
    private let client: ClientController
    private let placeholder = "\u{200B}"
    private var dismissing = false
    private var updatingComposition = false
    var close: () -> Void

    init(client: ClientController, close: @escaping () -> Void) {
        self.client = client
        self.close = close
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        autocorrectionType = .no
        autocapitalizationType = .none
        smartDashesType = .no
        smartQuotesType = .no
        smartInsertDeleteType = .no
        isScrollEnabled = false
        delegate = self
        resetText()
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !dismissing else { return }
        Task { @MainActor [weak self] in
            guard let self, self.window != nil, !self.dismissing else { return }
            self.becomeFirstResponder()
        }
    }

    func dismissKeyboard() {
        dismissing = true
        resignFirstResponder()
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        updatingComposition = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        updatingComposition = false
        sendCommittedText()
    }

    override func unmarkText() {
        super.unmarkText()
        sendCommittedText()
    }

    override func deleteBackward() {
        if markedTextRange == nil, text == placeholder {
            client.tapKey(42)
        } else {
            super.deleteBackward()
        }
    }

    func textViewDidChange(_ textView: UITextView) { sendCommittedText() }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard !dismissing else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.dismissing, !self.isFirstResponder else { return }
            self.close()
        }
    }

    private func sendCommittedText() {
        guard !dismissing, !updatingComposition, markedTextRange == nil,
              let text, text != placeholder else { return }
        // Keep one character in the editor so the system keyboard can delete in an empty field.
        let committed = text.hasPrefix(placeholder) ? String(text.dropFirst()) : text
        resetText()
        if !committed.isEmpty { client.commitText(committed) }
    }

    private func resetText() {
        text = placeholder
        selectedRange = NSRange(location: placeholder.utf16.count, length: 0)
    }
}

extension ClientController {
    func tapKey(_ usage: UInt16) {
        input(.init(.key, key: usage, down: true))
        input(.init(.key, key: usage, down: false))
    }

    func keyStroke(_ usage: UInt16, modifiers: [UInt16]) {
        for modifier in modifiers { input(.init(.key, key: modifier, down: true)) }
        tapKey(usage)
        for modifier in modifiers.reversed() { input(.init(.key, key: modifier, down: false)) }
    }
}
