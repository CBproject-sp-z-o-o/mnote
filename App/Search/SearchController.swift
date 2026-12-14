// mnote — GPL-3.0-or-later.
import Foundation
import CoreSpotlight
import Observation
import MnoteEngine
import MnoteIO

extension Notification.Name {
    /// Posted whenever an engine's find highlights change; the overlay redraws.
    static let mnoteHighlightsChanged = Notification.Name("mnote.find.highlights")
}

/// Find matches drawn by the overlay (document coordinates). Stored on the engine so the overlay needs no other wiring.
@MainActor final class FindHighlights {
    var rects: [CGRect] = [] { didSet { NotificationCenter.default.post(name: .mnoteHighlightsChanged, object: nil) } }
    var current: Int?
}

private nonisolated(unsafe) var highlightsKey: UInt8 = 0

extension Engine {
    var findHighlights: FindHighlights {
        if let h = objc_getAssociatedObject(self, &highlightsKey) as? FindHighlights { return h }
        let h = FindHighlights()
        objc_setAssociatedObject(self, &highlightsKey, h, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return h
    }
}

/// Per-window search state: lazily OCRs the document, finds matches, navigates the camera, and donates the text to Spotlight.
@MainActor @Observable
final class SearchController {
    let document: MnoteDocument
    var isOpen = false
    var isIndexing = false
    var query = "" { didSet { if query != oldValue { refresh(jump: true) } } }
    private(set) var matches: [CGRect] = []
    private(set) var current = 0
    private(set) var focusToken = 0
    @ObservationIgnored var fileURL: URL?
    @ObservationIgnored private var index: OCRIndex?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastDonated: String?
    @ObservationIgnored private var started = false

    private var engine: Engine { document.engine }
    init(document: MnoteDocument) { self.document = document }

    func open() {
        isOpen = true
        focusToken += 1
        schedule(after: .zero)
    }

    func close() {
        isOpen = false
        engine.findHighlights.rects = []
    }

    /// Watches the document so the index follows edits (debounced; slower while the find bar is closed).
    func start() {
        guard !started else { return }
        started = true
        observe()
        schedule(after: .seconds(10))
    }

    private func observe() {
        withObservationTracking { _ = engine.store } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observe()
                self.schedule(after: self.isOpen ? .seconds(1) : .seconds(10))
            }
        }
    }

    func schedule(after delay: Duration) {
        task?.cancel()
        task = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            isIndexing = isOpen
            defer { isIndexing = false }
            guard let idx = try? await OCRIndex.build(engine.store), !Task.isCancelled else { return }
            index = idx
            refresh(jump: false)
            if let url = fileURL, idx.hash != lastDonated {
                lastDonated = idx.hash
                await Self.donate(idx, url: url)
            }
        }
    }

    private static func donate(_ index: OCRIndex, url: URL) async {
        let attrs = CSSearchableItemAttributeSet(contentType: .rnote)
        attrs.title = url.deletingPathExtension().lastPathComponent
        attrs.displayName = url.lastPathComponent
        attrs.textContent = index.plainText
        attrs.contentDescription = String(index.plainText.prefix(200))
        attrs.contentURL = url
        let item = CSSearchableItem(uniqueIdentifier: url.path, domainIdentifier: "dev.borovas.mnote.documents", attributeSet: attrs)
        try? await CSSearchableIndex.default().indexSearchableItems([item])
    }

    private func refresh(jump: Bool) {
        matches = isOpen ? (index?.search(query) ?? []) : []
        current = matches.isEmpty ? 0 : min(current, matches.count - 1)
        if jump { current = 0 }
        publish()
        if jump, let r = matches.first { reveal(r) }
    }

    func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        current = (current + delta + matches.count) % matches.count
        publish()
        reveal(matches[current])
    }

    private func publish() {
        let h = engine.findHighlights
        h.current = matches.isEmpty ? nil : current
        h.rects = matches
    }

    /// Centres the camera on `rect`.
    private func reveal(_ rect: CGRect) {
        let c = engine.camera
        engine.setOffset(CGPoint(x: rect.midX * c.zoom - c.size.width / 2, y: rect.midY * c.zoom - c.size.height / 2))
    }
}
