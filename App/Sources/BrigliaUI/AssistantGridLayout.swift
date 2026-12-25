import AppKit
import SwiftUI

/// SwiftUI uses the ideal size only when a window first opens, and this one opens with one assistant.
/// Make room when the list appears or grows. A size the user chose for as many assistants comes back.
/// Messages above the list borrow the height they lack, and give it back when they go.
struct GridWindowSize: NSViewRepresentable {
    let grid: AssistantGridSnapshot?
    var notices: CGFloat = 0

    func makeNSView(context: Context) -> Sizer { Sizer(frame: .zero) }
    func updateNSView(_ view: Sizer, context: Context) { view.show(grid, notices: notices) }

    final class Sizer: NSView {
        private var count = 1
        private var chosen: [Int: CGSize] = [:]
        private var notices: CGFloat = 0
        private var lent: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSWindow.didEndLiveResizeNotification,
                                                   object: window)
        }

        @objc private func resized() {
            lent = 0
            if count > 1, let window { chosen[count] = window.frame.size }
        }

        func show(_ grid: AssistantGridSnapshot?, notices: CGFloat = 0) {
            let next = grid?.rows.count ?? 1
            let opens = next != count
            guard opens || notices != self.notices else { return }
            (count, self.notices) = (next, notices)
            guard let grid, next > 1 else { return }
            // The window has to know the limits of its new content first.
            DispatchQueue.main.async { [weak self] in
                if opens { self?.fit(grid) }
                self?.lend(grid)
            }
        }

        private func lend(_ grid: AssistantGridSnapshot) {
            guard grid.rows.count == count, let window, !window.styleMask.contains(.fullScreen), !window.inLiveResize,
                  let room = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
            var frame = window.frame
            let own = frame.height - lent
            let bar = max(0, frame.height - window.contentLayoutRect.height)
            let missing = grid.missingHeight(notices: notices, in: CGSize(width: frame.width, height: own - bar))
            let next = min(missing, max(0, room.height - own))
            guard next != lent else { return }
            lent = next
            let top = frame.maxY
            frame.size.height = own + next
            frame.origin.y = max(min(room.minY, frame.minY), top - frame.height)
            window.setFrame(frame, display: true)
        }

        private func fit(_ grid: AssistantGridSnapshot) {
            lent = 0
            guard grid.rows.count == count, let window, !window.styleMask.contains(.fullScreen),
                  let room = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
            var frame = window.frame
            // What the title bar covers is not the content's.
            let bar = max(0, frame.height - window.contentLayoutRect.height)
            let size = grid.constrainedSize(available: CGSize(width: room.width, height: room.height - bar))
            let wanted = chosen[count] ?? CGSize(width: size.width, height: size.height + bar)
            let top = frame.maxY
            frame.size = CGSize(width: min(wanted.width, room.width), height: min(wanted.height, room.height))
            frame.origin.x = max(room.minX, min(frame.minX, room.maxX - frame.width))
            frame.origin.y = max(room.minY, min(top, room.maxY) - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}

extension AssistantGridSnapshot {
    /// Content sizes in points for a hidden-title-bar window. Solo still
    /// measures its intrinsic messages in MainWindowFit.
    public var preferredSize: CGSize {
        switch rows.count {
        case 1: return Theme.mainSize
        case 2: return CGSize(width: 480, height: 394)
        case 3...4: return CGSize(width: 480, height: 610)
        case 5...6: return CGSize(width: 630, height: 582)
        default: return CGSize(width: 780, height: 566)
        }
    }

    public static let minimumGridSize = CGSize(width: 320, height: 320)

    /// What a content of this size lacks to show every tile whole below messages of this height.
    func missingHeight(notices: CGFloat, in size: CGSize) -> CGFloat {
        let layout = AssistantGridLayout(count: rows.count, size: size)
        return min(ceil(notices), layout.height(notices: ceil(notices)) - layout.viewport)
    }

    public func constrainedSize(available: CGSize) -> CGSize {
        let preferred = preferredSize
        guard rows.count > 1 else { return preferred }
        let minimum = Self.minimumGridSize
        return CGSize(width: max(minimum.width, min(preferred.width, available.width)),
                      height: max(minimum.height, min(preferred.height, available.height)))
    }
}

/// One flat collection keeps the same playback and keyboard identity when
/// the available width changes or a tile moves to another row.
struct AssistantGridLayout: Layout {
    static let header: CGFloat = 121
    static let footer: CGFloat = 60
    static let nameHeight: CGFloat = 24
    static let statusHeight: CGFloat = 22
    static let providerHeight: CGFloat = 26
    static let labels = nameHeight + statusHeight + providerHeight
    static let minimumSide: CGFloat = 72
    static let cellPadding: CGFloat = 4
    let count: Int
    let columns: Int
    let viewport: CGFloat
    let maxSide: CGFloat
    let inset: CGFloat

    init(count: Int, size: CGSize) {
        self.count = count
        inset = size.width < 460 ? 12 : 24
        let preferredColumns = count <= 4 ? 2 : (count <= 6 ? 3 : 4)
        let contentWidth = size.width - 2 * inset
        columns = (1...preferredColumns).last { CGFloat($0) * 160 <= contentWidth } ?? 1
        viewport = max(0, size.height - Self.header - Self.footer)
        maxSide = count <= 4 ? 132 : (count <= 6 ? 120 : 112)
    }

    var lines: Int { (count + columns - 1) / columns }

    /// Only the illustration gives up space. Below 72 pt let the document
    /// extend past the viewport, keeping all labels and actions intact.
    func side(cellHeight: CGFloat) -> CGFloat {
        let available = cellHeight - Self.labels - 2 * Self.cellPadding
        return min(maxSide, max(Self.minimumSide, floor(available)))
    }

    func height(notices: CGFloat) -> CGFloat {
        let minimum = Self.minimumSide + Self.labels + 2 * Self.cellPadding
        return max(viewport, notices + CGFloat(lines) * minimum)
    }

    func cell(_ index: Int, in bounds: CGRect, notices: CGFloat) -> CGRect {
        let line = index / columns
        let occupied = min(columns, count - line * columns)
        let width = bounds.width / CGFloat(columns)
        let height = (bounds.height - notices) / CGFloat(lines)
        let left = bounds.midX - CGFloat(occupied) * width / 2
        return CGRect(x: left + CGFloat(index % columns) * width,
                      y: bounds.minY + notices + CGFloat(line) * height, width: width, height: height)
    }

    // Measure the actual translated status, update and banner before
    // proposing a height to any tile. The first child is always this stack.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? CGFloat(columns) * 180
        let notices = subviews[0].sizeThatFits(.init(width: width, height: nil))
        return CGSize(width: width, height: height(notices: ceil(notices.height)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measure = ProposedViewSize(width: bounds.width, height: nil)
        let notices = ceil(subviews[0].sizeThatFits(measure).height)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: measure)
        for (index, tile) in subviews.dropFirst().enumerated() {
            let rect = cell(index, in: bounds, notices: notices)
            tile.place(at: rect.origin, anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}
