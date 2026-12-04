import SwiftUI

struct WindowAttachment: NSViewRepresentable {
    let didAttach: (NSWindow) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(didAttach: didAttach) }

    func updateNSView(_ view: ObserverView, context: Context) {}

    final class ObserverView: NSView {
        let didAttach: (NSWindow) -> Void

        init(didAttach: @escaping (NSWindow) -> Void) {
            self.didAttach = didAttach
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(didAttach:)") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { didAttach(window) }
        }
    }
}
