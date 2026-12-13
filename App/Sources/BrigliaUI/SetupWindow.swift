import AppKit
import SwiftUI

enum SetupWindowFrame {
    /// AppKit coordinates grow upwards. Keep the title bar accessible even when
    /// the fixed-size content is taller than the space above the Dock.
    static func frame(size: CGSize, visible: CGRect) -> CGRect {
        let x = visible.minX + max(0, (visible.width - size.width) / 2)
        let top = visible.maxY - max(0, (visible.height - size.height) / 2)
        return CGRect(origin: CGPoint(x: x, y: top - size.height), size: size)
    }
}

/// Attached only while the main window shows setup. SwiftUI can resize the window
/// after the view appears, especially when it replaces the smaller placement view.
struct SetupWindowPosition: NSViewRepresentable {
    func makeNSView(context: Context) -> Observer { Observer(frame: .zero) }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        private var positioned = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                center.removeObserver(self, name: name, object: nil)
                if let window { center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window) }
            }
            positioned = false
            if window != nil { positionAfterLayout() }
        }

        @objc private func changed(_ note: Notification) {
            if note.name == NSWindow.willCloseNotification || window?.isVisible != true {
                positioned = false
                return
            }
            if !positioned || note.name == NSWindow.didResizeNotification { positionAfterLayout() }
        }

        private func positionAfterLayout() {
            // Let SwiftUI finish applying the frame before reading its size.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.isVisible,
                      let screen = window.screen ?? NSScreen.main else { return }
                let frame = SetupWindowFrame.frame(size: window.frame.size, visible: screen.visibleFrame)
                self.positioned = true
                if frame.origin != window.frame.origin { window.setFrameOrigin(frame.origin) }
            }
        }
    }
}
