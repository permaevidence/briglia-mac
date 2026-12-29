import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI

/// The buttons at the top of Settings, clicked with the mouse. Found on a clean Mac: between the icon and the word a
/// click did nothing, and the section stayed closed.
@MainActor
final class SettingsTabTests: XCTestCase {
    /// The window of a test is never the active one, and a first click only activates.
    private final class Host: NSHostingView<SettingsView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    /// Everything on the page that says its place, with its name, in the window's own coordinates.
    private func place(_ title: String, in host: NSView, of window: NSWindow) -> NSRect? {
        typealias Frame = @convention(c) (NSObject, Selector) -> NSRect
        let children = NSSelectorFromString("accessibilityChildren"), frame = NSSelectorFromString("accessibilityFrame")
        let names = ["accessibilityLabel", "accessibilityTitle"].map(NSSelectorFromString)
        var seen = Set<ObjectIdentifier>()
        func look(_ element: NSObject) -> NSRect? {
            guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
            for name in names where element.responds(to: name) {
                let value = element.perform(name)?.takeUnretainedValue()
                if (value as? NSAttributedString)?.string == title || value as? String == title, element.responds(to: frame) {
                    return window.convertFromScreen(unsafeBitCast(element.method(for: frame), to: Frame.self)(element, frame))
                }
            }
            guard element.responds(to: children) else { return nil }
            for child in element.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                if let found = look(child) { return found }
            }
            return nil
        }
        return look(host)
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }

    func testEveryPlaceOfAButtonOpensItsSection() throws {
        NSApplication.shared.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        guard let display = NSScreen.main else { throw XCTSkip("No screen") }
        var opened: [SettingsPane] = []
        let state = SettingsState(pane: .general, name: "Bree")
        let host = Host(rootView: SettingsView(state: state, lang: .en) { if case .pane(let pane) = $0 { opened.append(pane) } })
        host.frame = NSRect(origin: .zero, size: SettingsView.size)
        let window = NSWindow(contentRect: NSRect(origin: display.visibleFrame.origin, size: SettingsView.size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        settle(host)
        for (pane, title) in [(SettingsPane.channels, "iPhone & Telegram"), (.providers, "Providers"), (.keys, "API keys"),
                              (.permissions, "Permissions"), (.advanced, "Advanced")] {
            let place = try XCTUnwrap(self.place(title, in: host, of: window), title)
            XCTAssertGreaterThan(place.height, 40, title)
            // From the upper edge to the lower one, in the middle and near both sides: icon, gap, word and the empty corners.
            for across in [0.08, 0.5, 0.92] {
                for down in stride(from: 0.06, through: 0.94, by: 0.08) {
                    opened = []
                    try click(NSPoint(x: place.minX + place.width * across, y: place.minY + place.height * down), in: window)
                    settle(host)
                    XCTAssertEqual(opened, [pane], "\(title) at \(across), \(down)")
                }
            }
        }
    }
}
