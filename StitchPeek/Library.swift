import AppKit
import Observation
import StitchKit
import UniformTypeIdentifiers

extension UTType {
    /// Every type this Mac knows for an extension. Several embroidery apps declare their own
    /// type for .dst and .emb, and which one a file resolves to depends on what's installed, so
    /// the open panel asks the system rather than listing the ones we've met.
    private static func all(forExtension ext: String) -> [UTType] {
        types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
    }
    static var dstTypes: [UTType] { all(forExtension: "dst") }
    /// Wilcom EmbroideryStudio / Hatch design. Opens in its own tab.
    static var embTypes: [UTType] { all(forExtension: "emb") }
}

enum IndexLayout: String, CaseIterable, Identifiable {
    case grid
    case filmstrip

    var id: String { rawValue }

    var label: String {
        switch self {
        case .grid: return "Grid"
        case .filmstrip: return "Filmstrip"
        }
    }

    var systemImage: String {
        switch self {
        case .grid: return "square.grid.2x2"
        case .filmstrip: return "rectangle.grid.1x2"
        }
    }
}

// MARK: - One open design

/// A design open in a window, with its viewer state. Recolours live in the model, so they
/// survive going back to the index and into the design again, and the index thumbnail
/// reflects them.
@MainActor
@Observable
final class OpenDesign: Identifiable {
    let id = UUID()
    let url: URL
    let model: ViewerModel

    var filename: String { url.lastPathComponent }
    var displayName: String { url.deletingPathExtension().lastPathComponent }
    var design: Design { model.design }

    init(url: URL, design: Design) {
        self.url = url
        self.model = ViewerModel(design: design)
        // Markup saved earlier — on this Mac or, through a shared folder, the other one.
        if let loaded = MarkupStore.load(for: url) {
            model.loadAnnotations(loaded.annotations, stale: loaded.isStale)
            if loaded.isStale { staleSHA256 = loaded.annotatedSHA256 }
        }
        model.onMarkupChange = { [weak self] in self?.scheduleMarkupSave() }
    }

    // MARK: Markup persistence

    @ObservationIgnored private var markupSaveTask: Task<Void, Never>?
    /// While the marks are stale, the hash of the file they were made on.
    @ObservationIgnored private var staleSHA256: String?

    /// Debounced, so typing a note doesn't rewrite the files on every keystroke — which
    /// matters when the folder is synced.
    private func scheduleMarkupSave() {
        markupSaveTask?.cancel()
        markupSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.saveMarkupNow()
        }
    }

    /// Writes immediately if a save is pending. Called on window close and at quit.
    func flushMarkup() {
        guard let task = markupSaveTask else { return }
        task.cancel()
        markupSaveTask = nil
        saveMarkupNow()
    }

    private func saveMarkupNow() {
        markupSaveTask = nil
        // Someone confirmed the marks still line up (or cleared them): vouch for this file.
        if !model.markupIsStale { staleSHA256 = nil }
        do {
            try MarkupStore.save(model.annotations, design: model.design, dst: url, annotatedSHA256: staleSHA256)
            model.markupSaveError = nil
        } catch {
            model.markupSaveError = error.localizedDescription
        }
    }

    private struct ThumbnailKey: Equatable {
        var width: Int
        var height: Int
        var colorVersion: Int
        var look: ThreadLook
    }

    // Not observed: it is filled in from inside a view body, and an observed write there
    // would schedule another body evaluation.
    @ObservationIgnored private var cachedThumbnail: (key: ThumbnailKey, image: CGImage)?

    /// A rendered thumbnail at `size` points, cached until the size, colours or look change.
    func thumbnail(size: CGSize, scale: CGFloat) -> CGImage? {
        let key = ThumbnailKey(
            width: Int(size.width * scale),
            height: Int(size.height * scale),
            colorVersion: model.colorVersion,
            look: ThreadLookSetting.shared.look
        )
        if let cachedThumbnail, cachedThumbnail.key == key { return cachedThumbnail.image }

        var options = DesignRenderer.Options()
        options.drawsBorder = false
        options.look = key.look
        options.mesh = model.threadMesh
        // Lines are drawn from the copy that is decimated for very large designs.
        let design = model.drawsThread ? model.design : model.interactiveDesign
        guard let image = DesignRenderer.image(design, size: size, scale: scale, options: options) else {
            return nil
        }
        cachedThumbnail = (key, image)
        return image
    }
}

// MARK: - A window's worth of designs

/// Everything one window shows: the designs from one open action, which layout the index
/// is in, and how far into a design the window has navigated.
@MainActor
@Observable
final class DesignCollection: Identifiable {
    let id = UUID()
    var designs: [OpenDesign] = []
    var failures: [LoadFailure] = []
    var layout: IndexLayout = .grid
    /// Tile size in the index, changed with ⌘+ / ⌘− the way Finder and Photos do.
    var tileScale: CGFloat = 1

    static let tileScaleRange: ClosedRange<CGFloat> = 0.6...2.4

    func enlargeTiles() {
        tileScale = min(tileScale * 1.2, Self.tileScaleRange.upperBound)
    }

    func shrinkTiles() {
        tileScale = max(tileScale / 1.2, Self.tileScaleRange.lowerBound)
    }

    /// The design the window is showing, or nil when it is on the index.
    var visibleDesign: OpenDesign? {
        path.last.flatMap { design($0) }
    }
    /// Empty shows the index; one id shows that design. Only single-design tabs show a design:
    /// clicking one in a batch's index opens a tab of its own (`Library.openInTab`).
    var path: [OpenDesign.ID] = []
    var isLoading = false

    struct LoadFailure: Identifiable {
        let id = UUID()
        let url: URL
        let message: String
    }

    /// The folder the designs came from, when they share one — for a batch that is
    /// usually the order name. A single design is titled by its own name.
    /// The window and tab title. A batch is named for the folder it came from — for an order
    /// that's usually the order's name — unless another open tab already has that name, in
    /// which case its first design is named instead so tabs side by side stay tellable apart.
    var title: String {
        let base = baseTitle
        guard designs.count > 1,
              Library.shared.collections.values.contains(where: { $0 !== self && $0.baseTitle == base }),
              let first = designs.first
        else { return base }
        return "\(first.displayName) + \(designs.count - 1) more"
    }

    var baseTitle: String {
        if designs.count == 1, let only = designs.first { return only.displayName }
        let folders = Set(designs.map { $0.url.deletingLastPathComponent() })
        if folders.count == 1, let folder = folders.first { return folder.lastPathComponent }
        return "Designs"
    }

    var subtitle: String {
        guard !designs.isEmpty else { return "" }
        return "\(designs.count) design\(designs.count == 1 ? "" : "s")  ·  \(totalStitches.formatted()) stitches"
    }

    var totalStitches: Int { designs.reduce(0) { $0 + $1.design.stitchCount } }

    func design(_ id: OpenDesign.ID) -> OpenDesign? {
        designs.first { $0.id == id }
    }

    func remove(_ id: OpenDesign.ID) {
        designs.removeAll { $0.id == id }
        path.removeAll { $0 == id }
    }

    /// Snapshot for the exporters, which draw without touching observable state.
    var sheetItems: [ContactSheet.Item] {
        designs.map { ContactSheet.Item(design: $0.design, displayName: $0.displayName, filename: $0.filename) }
    }
}

// MARK: - The library

/// Owns every open collection and routes newly opened files to windows.
///
/// The model is Preview.app's: each open action — a Finder double-click on a selection,
/// the open panel, a drop — becomes one window holding that batch. An empty window that is
/// already showing is reused rather than left behind.
@MainActor
@Observable
final class Library {
    static let shared = Library()

    private(set) var collections: [UUID: DesignCollection] = [:]

    /// Set by the first window to appear; `WindowGroup` only hands this action to views.
    @ObservationIgnored var openWindow: (@MainActor (UUID) -> Void)?

    /// Same, for `.emb` files, which open one window per file (see `EMBWindow`).
    @ObservationIgnored var openEMBWindow: (@MainActor (URL) -> Void)?
    @ObservationIgnored private var pendingEMB: [URL] = []

    /// Collections that arrived before any window could take them (launch by double-click).
    @ObservationIgnored private var pending: [DesignCollection] = []
    /// Empty windows waiting for content, keyed by a per-window token.
    @ObservationIgnored private var adopters: [UUID: @MainActor (DesignCollection) -> Void] = [:]
    /// How each empty window closes itself when an .emb tab takes its place instead.
    @ObservationIgnored private var replacers: [UUID: @MainActor () -> Void] = [:]
    /// Registration order, newest last, so a batch fills the empty tab opened most recently.
    @ObservationIgnored private var adopterOrder: [UUID] = []
    /// Collections whose window has actually appeared — the check behind `requestWindow`.
    @ObservationIgnored private var appeared: Set<UUID> = []

    private init() {}

    func collection(_ id: UUID) -> DesignCollection? { collections[id] }

    /// True while some window is showing the empty state and waiting for a batch.
    var hasEmptyWindow: Bool { !adopters.isEmpty }

    @ObservationIgnored private let createdAt = Date()
    /// The first few seconds after launch, when SwiftUI's and macOS's own windows are still
    /// arriving. `Library.shared` is first touched by the scene at launch.
    var isLaunching: Bool { Date().timeIntervalSince(createdAt) < 3 }
    /// True while any window is showing a batch.
    var hasOpenCollections: Bool { !collections.isEmpty }

    func forget(_ id: UUID) {
        collections[id]?.designs.forEach { $0.flushMarkup() }
        collections[id] = nil
    }

    /// Saves any markup still waiting on its debounce. Called at quit.
    func flushAllMarkup() {
        collections.values.forEach { $0.designs.forEach { $0.flushMarkup() } }
    }

    // MARK: Opening

    /// The single entry point for every way files arrive. One window per call.
    func open(_ urls: [URL]) {
        openEMB(urls.filter { $0.pathExtension.lowercased() == "emb" })
        let accepted = urls.filter { $0.pathExtension.lowercased() == "dst" }
        guard !accepted.isEmpty else { return }
        let collection = DesignCollection()
        collections[collection.id] = collection
        load(accepted, into: collection)
        place(collection)
    }

    /// Opens one design from a batch's index in its own tab, or brings that tab forward if it
    /// is already open. The tab shares the batch's `OpenDesign`, so recolors and markup show on
    /// the index tile too, and there is never a second copy writing the same markup file.
    func openInTab(_ openDesign: OpenDesign) {
        if let existing = collections.values.first(where: { $0.path == [openDesign.id] }) {
            openWindow?(existing.id)
            return
        }
        let collection = DesignCollection()
        collection.designs = [openDesign]
        collection.path = [openDesign.id]
        collections[collection.id] = collection
        requestWindow(for: collection)
    }

    func add(_ urls: [URL], to collection: DesignCollection) {
        let accepted = urls.filter { $0.pathExtension.lowercased() == "dst" }
        guard !accepted.isEmpty else { return }
        load(accepted, into: collection)
    }

    /// Wilcom files have no stitches to browse, so each opens in a tab of its own (EMBWindow).
    /// If an empty tab is showing, the first .emb takes its place, as a .dst batch would.
    private func openEMB(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls {
            RecentDocuments.shared.note(url)
            if let openEMBWindow {
                openEMBWindow(url)
            } else {
                pendingEMB.append(url)
            }
        }
        if openEMBWindow != nil, let token = adopterOrder.last(where: { replacers[$0] != nil }),
           let replace = replacers[token] {
            unregisterEmptyWindow(token: token)
            // After the new tab has joined the empty window's group, so it inherits its place.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { replace() }
        }
    }

    func presentOpenPanel(addingTo collection: DesignCollection? = nil) {
        let panel = NSOpenPanel()
        // Adding to an existing window is DST only: an EMB would open a window of its own.
        panel.allowedContentTypes = collection == nil ? UTType.dstTypes + UTType.embTypes : UTType.dstTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = collection == nil ? "Choose one or more DST designs." : "Choose designs to add to this window."
        panel.begin { response in
            guard response == .OK else { return }
            if let collection {
                self.add(panel.urls, to: collection)
            } else {
                self.open(panel.urls)
            }
        }
    }

    // MARK: Window placement

    private func place(_ collection: DesignCollection) {
        if let token = adopterOrder.last(where: { adopters[$0] != nil }), let adopt = adopters[token] {
            adopters[token] = nil
            replacers[token] = nil
            adopterOrder.removeAll { $0 == token }
            adopt(collection)
        } else if openWindow != nil {
            requestWindow(for: collection)
        } else {
            pending.append(collection)
        }
    }

    /// Opens a window for `collection` — exactly once. `openWindow` is never re-issued for
    /// the same batch: SwiftUI does not reliably dedupe a `WindowGroup(for:)` value while its
    /// first window is still being created, and a retry produced a duplicate window in
    /// testing. If the window has not appeared after a generous wait (an `openWindow` issued
    /// while the scene system is still starting up can be dropped), the batch goes back to
    /// `pending`, where the next empty window picks it up.
    private func requestWindow(for collection: DesignCollection) {
        openWindow?(collection.id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self,
                  self.collections[collection.id] != nil,
                  !self.appeared.contains(collection.id),
                  !self.pending.contains(where: { $0.id == collection.id })
            else { return }
            self.pending.append(collection)
        }
    }

    /// Called once `openWindow` is available: show every batch that arrived before it was.
    func flushPending() {
        if let openEMBWindow, !pendingEMB.isEmpty {
            let waiting = pendingEMB
            pendingEMB.removeAll()
            for url in waiting { openEMBWindow(url) }
        }
        guard openWindow != nil, !pending.isEmpty else { return }
        let waiting = pending
        pending.removeAll()
        for collection in waiting { requestWindow(for: collection) }
    }

    func windowDidAppear(for id: UUID) {
        appeared.insert(id)
    }

    /// A batch that arrived before any window could show it — the launch-by-double-click
    /// case, where the delegate runs before SwiftUI has made a window.
    func takePending() -> DesignCollection? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    /// An empty window announces itself and waits for the next batch.
    func registerEmptyWindow(
        token: UUID,
        adopt: @escaping @MainActor (DesignCollection) -> Void,
        replace: @escaping @MainActor () -> Void
    ) {
        adopters[token] = adopt
        replacers[token] = replace
        adopterOrder.removeAll { $0 == token }
        adopterOrder.append(token)
    }

    func unregisterEmptyWindow(token: UUID) {
        adopters[token] = nil
        replacers[token] = nil
        adopterOrder.removeAll { $0 == token }
    }

    // MARK: Loading

    private func load(_ urls: [URL], into collection: DesignCollection) {
        let wasEmpty = collection.designs.isEmpty
        collection.isLoading = true

        Task {
            // Parse off the main thread, concurrently, then rebuild the original order so a
            // batch shows up the way Finder had it sorted.
            let results = await withTaskGroup(of: (Int, Result<Design, any Error>).self) { group in
                for (index, url) in urls.enumerated() {
                    group.addTask {
                        (index, Result { try DSTParser.parse(contentsOf: url) })
                    }
                }
                var collected: [(Int, Result<Design, any Error>)] = []
                for await result in group { collected.append(result) }
                return collected.sorted { $0.0 < $1.0 }
            }

            for (index, result) in results {
                let url = urls[index]
                switch result {
                case .success(let design):
                    collection.designs.append(OpenDesign(url: url, design: design))
                    RecentDocuments.shared.note(url)
                case .failure(let error):
                    collection.failures.append(.init(url: url, message: error.localizedDescription))
                }
            }
            collection.isLoading = false

            // A single design goes straight to the detail view; a grid of one is a detour.
            if wasEmpty, collection.designs.count == 1, collection.path.isEmpty, let only = collection.designs.first {
                collection.path = [only.id]
            }
        }
    }
}
