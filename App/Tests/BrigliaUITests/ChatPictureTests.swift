#if DEBUG
import AppKit
import SwiftUI
import ChatTestSupport
import XCTest
@testable import BrigliaUI

@MainActor
final class ChatPictureTests: XCTestCase {
    func testSixtyTwelveMegapixelPhotosReleaseThumbnailsAndKeepReadingPosition() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("No screen") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try autoreleasepool { () throws -> Data in
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4000, pixelsHigh: 3000,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            return try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8]))
        }
        let rows: [ChatRow] = try (0..<60).map { i in
            let url = folder.appendingPathComponent("image-\(i).jpg")
            try data.write(to: url)
            return ChatRow(id: String(i), sender: .assistant, text: "", date: .now, files: [
                .init(name: url.lastPathComponent, kind: .picture(pixels: CGSize(width: 4000, height: 3000)), url: url)
            ])
        }
        let frame = NSRect(origin: screen.visibleFrame.origin, size: NSSize(width: 840, height: 560))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        let list = ConversationList(frame: NSRect(origin: .zero, size: frame.size), rows: rows, l: L(.en))
        window.contentView = list
        window.orderFront(nil)
        list.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(list.scroll.documentView)
        let hosts = document.subviews.compactMap { $0 as? NSHostingView<MessageView> }.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(hosts.count, 60)
        let height = document.frame.height
        var longest = 0.0
        func waitForImage(_ index: Int) throws {
            let end = Date().addingTimeInterval(20)
            repeat {
                let start = ProcessInfo.processInfo.systemUptime
                RunLoop.current.run(until: Date().addingTimeInterval(0.002))
                window.displayIfNeeded()
                longest = max(longest, 1000 * (ProcessInfo.processInfo.systemUptime - start))
                guard Date() < end else { throw POSIXError(.ETIMEDOUT) }
            } while hosts[index].rootView.pictures.isEmpty
        }
        try waitForImage(59)
        weak var lastImage = hosts[59].rootView.pictures[0]
        XCTAssertNotNil(lastImage)
        XCTAssertLessThanOrEqual(lastImage?.representations.first?.pixelsWide ?? Int.max, 600)
        longest = 0
        for i in stride(from: 57, through: 0, by: -3) {
            let y = hosts[i].frame.minY
            let start = ProcessInfo.processInfo.systemUptime
            list.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            list.scroll.reflectScrolledClipView(list.scroll.contentView)
            longest = max(longest, 1000 * (ProcessInfo.processInfo.systemUptime - start))
            try waitForImage(i)
            XCTAssertEqual(document.frame.height, height)
            XCTAssertEqual(list.scroll.contentView.bounds.minY, y, accuracy: 1)
            XCTAssertLessThanOrEqual(hosts.filter { !$0.rootView.pictures.isEmpty }.count, 9)
        }
        XCTAssertTrue(hosts[59].rootView.pictures.isEmpty)
        XCTAssertNil(lastImage, "The original decoded thumbnail stayed resident after scrolling away")
        XCTAssertLessThan(longest, ChatTestListener.smoothMS)
    }
}
#endif
