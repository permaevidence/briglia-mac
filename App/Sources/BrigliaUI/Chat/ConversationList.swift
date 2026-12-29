import AppKit
import SwiftUI
import ImageIO

/// A round button above the field. Its title is what VoiceOver and the help say.
final class JumpButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        // A title given to a button that shows only its image is drawn over
        // the image. The words belong to the tooltip and to VoiceOver.
        title = ""
        image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: 14, weight: .medium)
        contentTintColor = NSColor(Theme.ink)
        wantsLayer = true
        let shade = NSShadow()
        shade.shadowColor = .black.withAlphaComponent(0.18)
        shade.shadowBlurRadius = 6
        shade.shadowOffset = NSSize(width: 0, height: -1)
        shadow = shade
        setFrameSize(NSSize(width: 34, height: 34))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        NSColor(isHighlighted ? Theme.sunken : Theme.surface).setFill()
        circle.fill()
        NSColor(Theme.line).setStroke()
        circle.stroke()
        super.draw(dirtyRect)
    }
}

private final class ConversationDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class ConversationList: NSView {
    private let l: L
    private var conversation: ConversationWindow
    private let requestOlder: (() -> Void)?
    private var waitingForHistory = false
    private var displayed: ChatPage?
    var outgoing: ((String, ChatRow.Action) -> Void)?
    var seen: ((String) -> Void)?
    var showMore: ((Int) -> Void)?
    /// Nil: this CLI can't be asked. Only the colours of the button depend on it.
    var more: ChatRow.More? = .ready {
        didSet {
            guard more != oldValue else { return }
            for host in messages.values where host.rootView.row.left != nil { host.rootView.more = more }
        }
    }
    private var checkingVisibility = false

    let scroll = NSScrollView()
    let jump = JumpButton(frame: .zero)
    private let document = ConversationDocument()
    private var messages: [ChatRow.ID: NSHostingView<MessageView>] = [:]
    private let decoding = DispatchQueue(label: "Briglia.ChatPictures", qos: .userInitiated)
    private var nearby: [ChatRow.ID: DispatchWorkItem] = [:]
    private var labels: [ChatRow.ID: NSHostingView<DayLabel>] = [:]
    private var workingHost: NSHostingView<ChatWorking>?
    private var textScale: CGFloat = 1
    private var layingOut = false
    private var pageQueued = false
    private typealias Page = (older: Bool, remaining: Int)
    private var page: Page?
    private(set) var longestPieceMS: Double = 0

    #if DEBUG
    func startMeasuring() { longestPieceMS = 0 }
    /// A test program never becomes the active one.
    static var inFrontForTesting: (() -> Bool)?
    #endif

    private func inFront(_ window: NSWindow) -> Bool {
        #if DEBUG
        if let front = Self.inFrontForTesting { return front() }
        #endif
        return window.isKeyWindow && NSApp.isActive
    }

    init(frame: NSRect, rows: [ChatRow], l: L, hasOlder: Bool = false, page: ChatPage? = nil, requestOlder: (() -> Void)? = nil) {
        self.l = l
        displayed = page
        conversation = page.map { ConversationWindow($0, including: rows) } ?? ConversationWindow(rows, hasOlder: hasOlder)
        self.requestOlder = requestOlder
        super.init(frame: frame)

        // Without this the background below also covers the header and the column.
        clipsToBounds = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        // A change in document height must not resize or shift any host.
        document.autoresizesSubviews = false
        scroll.documentView = document
        addSubview(scroll)

        let latest = l("Jump to latest", "Vai all’ultimo messaggio")
        jump.toolTip = latest
        jump.setAccessibilityLabel(latest)
        jump.target = self
        jump.action = #selector(jumpToLatest)
        jump.isHidden = true
        addSubview(jump)

        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        if page != nil {
            for name in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(checkVisibility), name: name, object: nil)
            }
        }
        needsLayout = true
    }

    /// Check again after layout. The window or the selection may already
    /// have changed by the time SwiftUI can accept a read mark.
    @objc private func checkVisibility() {
        guard seen != nil, !checkingVisibility else { return }
        checkingVisibility = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.checkingVisibility = false
            guard let window = self.window, self.inFront(window), window.isVisible,
                  !window.isMiniaturized, !self.isHiddenOrHasHiddenAncestor,
                  self.viewport.height > 0, self.atBottom, let id = self.displayed?.last?.id else { return }
            self.seen?(id)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Theme.paper).setFill()
        dirtyRect.intersection(bounds).fill()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if scroll.frame.size != bounds.size { needsLayout = true }
    }

    override func layout() {
        super.layout()
        guard !layingOut, scroll.frame != bounds else { return }
        let point = readingPoint()
        layingOut = true
        scroll.frame = bounds
        scroll.layoutSubtreeIfNeeded()
        jump.setFrameOrigin(NSPoint(x: floor((bounds.width - jump.frame.width) / 2), y: 12))
        arrange(keeping: point)
        layingOut = false
        checkEdges()
    }

    /// Apply a complete screen, including edits and removals. A timer label
    /// or film frame must never cause a new measurement of the messages.
    func display(_ rows: [ChatRow], scale: CGFloat, working: ChatWorking?, publication: ChatPage? = nil) {
        let start = ProcessInfo.processInfo.systemUptime
        defer { longestPieceMS = max(longestPieceMS, (ProcessInfo.processInfo.systemUptime - start) * 1000) }
        let changed: Bool
        if let publication {
            changed = displayed !== publication || !conversation.matchesTail(rows, from: publication.rows.count)
        } else {
            changed = !conversation.matches(rows)
        }
        let resized = scale != textScale
        let footerChanged = (workingHost == nil) != (working == nil)
        if let working {
            if let host = workingHost {
                if host.rootView != working { host.rootView = working }
            } else {
                let host = NSHostingView(rootView: working)
                host.sizingOptions = []
                document.addSubview(host)
                workingHost = host
            }
        } else {
            workingHost?.removeFromSuperview()
            workingHost = nil
        }
        guard changed || resized || footerChanged else { return }
        // More of an answer grows below what was read last, also at the end.
        var point = readingPoint(atEnd: changed && continues(publication))
        if let old = point, let publication, let i = publication.index[old.id], publication.rows[i].id != old.id,
           let height = messages[old.id]?.frame.height {
            // The beginning of this part was loaded: it is one message now.
            point = ReadingPoint(id: publication.rows[i].id, offset: old.offset, end: old.offset + height)
        }
        textScale = scale
        if changed {
            page = nil
            if publication != nil { waitingForHistory = false }
            displayed = publication
            conversation.replace(rows, following: point == nil, page: publication)
        }
        redraw(keeping: point)
    }

    private func continues(_ page: ChatPage?) -> Bool {
        guard let displayed, let open = displayed.open, let page else { return false }
        let old = displayed.rows[open]
        guard let i = page.index[old.id], page.rows[i].id == old.id else { return false }
        let new = page.rows[i].text
        return new.utf8.count > old.text.utf8.count && new.hasPrefix(old.text)
    }

    func receive(_ rows: [ChatRow]) {
        let point = readingPoint()
        conversation.receive(rows, following: point == nil)
        redraw(keeping: point)
    }

    func receiveHistory(_ rows: [ChatRow], hasOlder: Bool) {
        waitingForHistory = false
        conversation.prepend(rows, hasOlder: hasOlder)
        checkEdges()
    }

    func showPicture(_ image: NSImage, for id: ChatRow.ID, fileAt index: Int) {
        guard let host = messages[id], host.rootView.row.files.indices.contains(index),
              case .picture = host.rootView.row.files[index].kind else { return }
        var view = host.rootView
        view.pictures[index] = image
        host.rootView = view
    }

    @objc private func jumpToLatest() {
        page = nil
        conversation.jumpToLatest()
        redraw(keeping: nil)
    }

    private var viewport: NSRect { scroll.contentView.bounds }
    private var messageWidth: CGFloat { min(640, max(1, floor(viewport.width) - 40)) }
    private var nearTop: Bool { viewport.minY <= 3 * viewport.height }
    private var nearBottom: Bool { document.frame.height - viewport.maxY <= 3 * viewport.height }
    private var atBottom: Bool {
        !conversation.canShowNewer && document.frame.height - viewport.maxY <= 1
    }

    private struct ReadingPoint {
        let id: ChatRow.ID
        let offset: CGFloat
        /// Set when only the end of the message is the same.
        var end: CGFloat?
    }

    /// Nil follows the end. Measure the message itself, because a day label
    /// above the first message can disappear when its predecessor returns.
    private func readingPoint(atEnd: Bool = false) -> ReadingPoint? {
        guard atEnd || !atBottom else { return nil }
        let top = viewport.minY
        for row in conversation.shown where row.history == nil {
            if let frame = messages[row.id]?.frame, frame.maxY > top {
                return ReadingPoint(id: row.id, offset: frame.minY - top)
            }
        }
        return nil
    }

    @objc private func scrolled(_ notification: Notification) {
        if !layingOut { checkEdges() }
    }

    private var nextPage: Page? {
        // Finish a page even after its first few rows push the edge away.
        // At capacity, stop before we evict rows the reader returned to.
        if let page {
            let reversed = page.older ? nearBottom && !nearTop : nearTop && !nearBottom
            if !reversed || conversation.shown.count + page.remaining <= ConversationWindow.capacity { return page }
        }
        if nearTop && conversation.canShowOlder { return (true, ConversationWindow.pageSize) }
        if nearBottom && conversation.canShowNewer { return (false, ConversationWindow.pageSize) }
        return nil
    }

    private var shouldRequestHistory: Bool {
        nearTop && conversation.needsHistory && !waitingForHistory && requestOlder != nil
    }

    /// Only keep decoded thumbnails for the viewport and one screen on
    /// either side. Cancel queued decodes when a fast scroll passes them.
    private func updatePictures() {
        let near = viewport.insetBy(dx: 0, dy: -viewport.height)
        for (id, host) in messages where !host.rootView.row.files.isEmpty {
            guard host.frame.intersects(near) else {
                if let work = nearby.removeValue(forKey: id) {
                    work.cancel()
                    host.rootView.pictures = [:]
                }
                continue
            }
            guard nearby[id] == nil else { continue }
            let files = host.rootView.row.files
            guard files.contains(where: { $0.url != nil }) else { continue }
            let work = DispatchWorkItem { [weak self, weak host] in
                for (i, file) in files.enumerated() {
                    guard let url = file.url else { continue }
                    let exists = FileManager.default.fileExists(atPath: url.path)
                    var thumbnail: CGImage?
                    if exists, case .picture = file.kind,
                       let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                        thumbnail = ChatPictures.thumbnail(source, limit: 600)
                    }
                    DispatchQueue.main.async { [weak self, weak host, thumbnail] in
                        guard let self, let host, self.messages[id] === host, self.nearby[id] != nil else { return }
                        if let thumbnail { self.showPicture(NSImage(cgImage: thumbnail, size: .zero), for: id, fileAt: i) }
                        if !exists { host.rootView.missing.insert(i) }
                        else if host.rootView.missing.contains(i) { host.rootView.missing.remove(i) }
                    }
                }
            }
            nearby[id] = work
            decoding.async(execute: work)
        }
    }

    private func checkEdges() {
        guard viewport.width > 0, viewport.height > 0 else { return }
        updatePictures()
        jump.isHidden = atBottom
        if atBottom { checkVisibility() }
        guard !pageQueued, page != nil || nextPage != nil || shouldRequestHistory else { return }

        // Give AppKit a turn between portions, including during tracking.
        pageQueued = true
        let timer = Timer(timeInterval: 0.001, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pageAtEdge() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pageAtEdge() {
        pageQueued = false
        guard viewport.width > 0, viewport.height > 0 else { return }
        let start = ProcessInfo.processInfo.systemUptime
        guard var portion = nextPage else {
            page = nil
            if shouldRequestHistory {
                waitingForHistory = true
                requestOlder?()
            }
            return
        }
        // Capture the offset again after every yield. Never save a scroll
        // position or a measured width across an event or a resize.
        let point = readingPoint()
        layingOut = true
        let width = messageWidth
        for _ in 0..<min(4, portion.remaining) {
            if portion.older {
                conversation.showOlder(1)
            } else {
                conversation.showNewer(1)
            }
            let rows = conversation.shown
            if let row = portion.older ? rows.first : rows.last {
                _ = makeHost(for: row, width: width)
            }
            portion.remaining -= 1
            if !(portion.older ? conversation.canShowOlder : conversation.canShowNewer) {
                portion.remaining = 0
                break
            }
            // Leave time for moving the other hosts and updating the clip.
            if ProcessInfo.processInfo.systemUptime - start >= 0.005 { break }
        }
        page = portion.remaining > 0 ? portion : nil
        arrange(keeping: point, paging: true)
        layingOut = false
        checkEdges()
        longestPieceMS = max(longestPieceMS, (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    private func redraw(keeping point: ReadingPoint?) {
        layingOut = true
        arrange(keeping: point)
        layingOut = false
        checkEdges()
    }

    private func makeHost(for row: ChatRow, width: CGFloat) -> NSHostingView<MessageView> {
        var view = MessageView(row: row, width: width, l: l, scale: textScale, retry: requestOlder, outgoing: outgoing)
        view.more = more
        view.showMore = showMore
        nearby.removeValue(forKey: row.id)?.cancel()
        if let old = messages[row.id] {
            if old.rootView.row.files == row.files { view.pictures = old.rootView.pictures }
            old.removeFromSuperview()
        }
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        host.setFrameSize(NSSize(width: width, height: ceil(host.fittingSize.height)))
        document.addSubview(host)
        messages[row.id] = host
        return host
    }

    /// Surviving rows keep their measured heights and text selections when
    /// a neighbouring page changes.
    private func arrange(keeping point: ReadingPoint?, paging: Bool = false) {
        let size = viewport.size
        guard size.width > 0, size.height > 0 else { return }
        let width = messageWidth
        let x = floor((size.width - width) / 2)
        let rows = conversation.shown
        let starts = ChatDays.starts(in: rows)
        let ids = Set(rows.map(\.id))
        for id in messages.keys where !ids.contains(id) {
            nearby.removeValue(forKey: id)?.cancel()
            messages.removeValue(forKey: id)?.removeFromSuperview()
        }
        for id in labels.keys where !starts.contains(id) {
            labels.removeValue(forKey: id)?.removeFromSuperview()
        }

        let now = Date()
        var y: CGFloat = 0
        for row in rows {
            if starts.contains(row.id) {
                let title = ChatDays.title(of: row.date, now: now, l: l)
                if labels[row.id]?.rootView.title != title || labels[row.id]?.rootView.scale != textScale {
                    labels[row.id]?.removeFromSuperview()
                    let label = NSHostingView(rootView: DayLabel(title: title, scale: textScale))
                    document.addSubview(label)
                    labels[row.id] = label
                }
                labels[row.id]?.frame = NSRect(x: x, y: y, width: width, height: 24 * textScale)
                y += 36 * textScale
            }
            let host: NSHostingView<MessageView>
            if let old = messages[row.id], paging || (old.rootView.row == row && old.rootView.width == width && old.rootView.scale == textScale) {
                host = old
            } else {
                host = makeHost(for: row, width: width)
            }
            host.setFrameOrigin(NSPoint(x: x, y: y))
            y += host.frame.height + 20
        }

        var height = max(0, y - 20)
        if let host = workingHost {
            host.isHidden = conversation.canShowNewer
            if !host.isHidden {
                host.frame = NSRect(x: x, y: y, width: width, height: ChatWorking.height)
                height = host.frame.maxY
            }
        }
        let inset = max(0, size.height - height)
        if inset > 0 {
            if let host = workingHost { host.frame.origin.y += inset }
            for host in messages.values { host.frame.origin.y += inset }
            for label in labels.values { label.frame.origin.y += inset }
        }
        document.setFrameSize(NSSize(width: size.width, height: max(height, size.height)))
        let bottom = document.frame.height - size.height
        var target = bottom
        if let point, let frame = messages[point.id]?.frame {
            // A narrower or wider window can rewrap one very tall message.
            let offset = point.end.map { $0 - frame.height } ?? (point.offset <= -frame.height ? 0 : point.offset)
            target = min(bottom, max(0, frame.minY - offset))
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}
