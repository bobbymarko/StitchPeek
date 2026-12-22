import CoreGraphics
import Foundation
import Observation
import StitchKit

/// Canvas and inspector state for one open design.
///
/// `scale` is output points per 0.1 mm unit, so a scale of 1 is the "100%" the spec means by
/// one screen point per 0.1 mm. `center` is the design-space point sitting at the middle of
/// the view. Keeping the state in these terms makes fit, zoom-to-cursor, and the 100% command
/// all trivial.
@MainActor
@Observable
final class ViewerModel {
    /// Mutable so block colors can be re-assigned. DST stores no colors at all, so a
    /// recolor is a display choice, not an edit to the file — nothing is written back and
    /// nothing is persisted. Reopening the file returns to the palette assignment.
    private(set) var design: Design
    /// A decimated copy drawn during live pan and zoom on very large designs, so dragging
    /// stays smooth. The full design is drawn as soon as the gesture settles.
    private(set) var interactiveDesign: Design

    var scale: CGFloat = 1
    var center: CGPoint = .zero
    var viewSize: CGSize = .zero

    var showsJumps = false
    var isolatedBlockIndex: Int?
    /// Number of stitches drawn, for the scrubber. `nil` draws the whole design.
    var stitchLimit: Int?
    var isPlaying = false
    /// True while a scroll or magnify gesture is in flight.
    var isInteracting = false

    private var hasFitted = false

    /// Above this many points, live gestures draw the decimated copy.
    private static let interactiveThreshold = 60_000

    init(design: Design) {
        self.design = design
        if design.renderedPointCount > Self.interactiveThreshold {
            let longestSide = max(design.bounds.width, design.bounds.height)
            self.interactiveDesign = longestSide > 0 ? design.decimated(tolerance: longestSide / 1400) : design
        } else {
            self.interactiveDesign = design
        }
        self.center = CGPoint(x: design.bounds.midX, y: design.bounds.midY)
    }

    /// The design actually handed to the renderer this frame.
    /// Realistic thread is drawn from a mesh on the GPU, which needs no lighter copy.
    var renderableDesign: Design {
        isInteracting && !drawsThread ? interactiveDesign : design
    }

    var drawsThread: Bool { ThreadLookSetting.shared.isRealistic && ThreadRenderer.isAvailable }

    @ObservationIgnored private var cachedMesh: (colorVersion: Int, mesh: ThreadMesh)?
    /// The design laid out for the GPU, rebuilt only when a colour changes.
    var threadMesh: ThreadMesh? {
        guard drawsThread else { return nil }
        if let cachedMesh, cachedMesh.colorVersion == colorVersion { return cachedMesh.mesh }
        let mesh = ThreadMesh(design)
        cachedMesh = (colorVersion, mesh)
        return mesh
    }

    // MARK: - Zoom

    var fitScale: CGFloat {
        guard viewSize.width > 0, viewSize.height > 0 else { return 1 }
        let inset = min(viewSize.width, viewSize.height) * 0.04
        let width = max(design.bounds.width, 1)
        let height = max(design.bounds.height, 1)
        return min((viewSize.width - 2 * inset) / width, (viewSize.height - 2 * inset) / height)
    }

    /// Zoom shown to the user, where 1.0 means one point per 0.1 mm.
    var zoomPercent: Int { Int((scale * 100).rounded()) }

    func fit() {
        scale = fitScale
        center = CGPoint(x: design.bounds.midX, y: design.bounds.midY)
    }

    func actualSize() {
        scale = 1
    }

    /// Keyboard zoom steps, anchored on the middle of the view since there is no cursor
    /// position to anchor on. Matches the feel of a couple of pinch clicks.
    static let zoomStep: CGFloat = 1.25

    func zoomIn() {
        zoom(by: Self.zoomStep, around: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2))
    }

    func zoomOut() {
        zoom(by: 1 / Self.zoomStep, around: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2))
    }

    /// Fits once, the first time the canvas reports a real size.
    func fitIfNeeded(viewSize: CGSize) {
        self.viewSize = viewSize
        guard !hasFitted, viewSize.width > 0, viewSize.height > 0 else { return }
        hasFitted = true
        fit()
    }

    // MARK: - Transform

    /// Design space (0.1 mm, y-down) to view space (points, y-up).
    ///
    /// The negative `d` is the y flip. Core Graphics is y-up and the model is y-down; without
    /// this, every design renders upside down.
    var transform: CGAffineTransform {
        CGAffineTransform(
            a: scale, b: 0,
            c: 0, d: -scale,
            tx: viewSize.width / 2 - center.x * scale,
            ty: viewSize.height / 2 + center.y * scale
        )
    }

    func designPoint(at viewPoint: CGPoint) -> CGPoint {
        guard scale != 0 else { return center }
        return CGPoint(
            x: center.x + (viewPoint.x - viewSize.width / 2) / scale,
            y: center.y - (viewPoint.y - viewSize.height / 2) / scale
        )
    }

    // MARK: - Gestures

    func pan(by delta: CGSize) {
        guard scale != 0 else { return }
        center.x -= delta.width / scale
        center.y += delta.height / scale       // view y-up, design y-down
    }

    /// Multiplies the zoom while keeping `anchor` (in view coordinates) over the same stitch.
    func zoom(by factor: CGFloat, around anchor: CGPoint) {
        let anchored = designPoint(at: anchor)
        let newScale = (scale * factor).clamped(to: 0.02...80)
        guard newScale != scale else { return }
        scale = newScale
        center = CGPoint(
            x: anchored.x - (anchor.x - viewSize.width / 2) / newScale,
            y: anchored.y + (anchor.y - viewSize.height / 2) / newScale
        )
    }

    // MARK: - Inspector

    func toggleIsolation(of index: Int) {
        isolatedBlockIndex = (isolatedBlockIndex == index) ? nil : index
    }

    // MARK: - Markup

    /// Marks for the embroidery agent, in design units. Saved beside the .dst by `OpenDesign`.
    private(set) var annotations: [Annotation] = []
    /// While on, clicking the canvas drops a pin and dragging boxes an area, instead of panning.
    var isMarkingUp = false
    var selectedAnnotationID: UUID?
    /// The .dst changed after these marks were made, so they may not line up.
    var markupIsStale = false
    var markupSaveError: String?

    /// Set by the owner so edits get saved.
    @ObservationIgnored var onMarkupChange: (() -> Void)?

    func loadAnnotations(_ loaded: [Annotation], stale: Bool) {
        annotations = loaded
        markupIsStale = stale
    }

    @discardableResult
    func addAnnotation(_ annotation: Annotation) -> Annotation {
        annotations.append(annotation)
        selectedAnnotationID = annotation.id
        onMarkupChange?()
        return annotation
    }

    func updateNote(_ id: UUID, to note: String) {
        guard let index = annotations.firstIndex(where: { $0.id == id }), annotations[index].note != note else { return }
        annotations[index].note = note
        onMarkupChange?()
    }

    func removeAnnotation(_ id: UUID) {
        annotations.removeAll { $0.id == id }
        if selectedAnnotationID == id { selectedAnnotationID = nil }
        onMarkupChange?()
    }

    /// The person checked the marks against the changed file and they still line up.
    func confirmMarkupStillLinesUp() {
        markupIsStale = false
        onMarkupChange?()
    }

    func removeAllAnnotations() {
        annotations.removeAll()
        selectedAnnotationID = nil
        markupIsStale = false
        onMarkupChange?()
    }

    /// The mark under a point in view coordinates: the nearest pin within reach, else the
    /// smallest box containing the point.
    func annotation(atView point: CGPoint, tolerance: CGFloat = 12) -> Annotation? {
        let t = transform
        var best: (Annotation, CGFloat)?
        for annotation in annotations where annotation.kind == .pin {
            let p = annotation.point.applying(t)
            let distance = hypot(p.x - point.x, p.y - point.y)
            if distance <= tolerance, distance < (best?.1 ?? .infinity) { best = (annotation, distance) }
        }
        if let best { return best.0 }
        return annotations
            .filter { $0.kind == .region && $0.rect.applying(t).standardized.insetBy(dx: -4, dy: -4).contains(point) }
            .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
    }

    // MARK: - Recoloring

    /// Blocks the user has re-colored, so the reset affordance can be offered.
    private(set) var recoloredBlocks: Set<Int> = []
    /// Bumped on every colour change, so cached thumbnails know to re-render.
    private(set) var colorVersion = 0

    func color(ofBlock index: Int) -> StitchColor? {
        design.blocks.indices.contains(index) ? design.blocks[index].color : nil
    }

    func setColor(_ color: StitchColor, forBlock index: Int) {
        guard design.blocks.indices.contains(index) else { return }
        guard design.blocks[index].color != color else { return }
        design.blocks[index].color = color
        if interactiveDesign.blocks.indices.contains(index) {
            interactiveDesign.blocks[index].color = color
        }
        colorVersion += 1
        if color == Palette.color(at: index) {
            recoloredBlocks.remove(index)
        } else {
            recoloredBlocks.insert(index)
        }
    }

    func resetColor(ofBlock index: Int) {
        setColor(Palette.color(at: index), forBlock: index)
    }

    func resetAllColors() {
        for index in design.blocks.indices {
            setColor(Palette.color(at: index), forBlock: index)
        }
    }

    // MARK: - Scrubber

    var stitchesShown: Int {
        get { stitchLimit ?? design.stitchCount }
        set { stitchLimit = newValue >= design.stitchCount ? nil : max(0, newValue) }
    }

    /// ~2000 stitches per second, called from a 60 Hz timer.
    func advancePlayback(stitchesPerSecond: Double = 2000, tick: Double = 1.0 / 60.0) {
        guard isPlaying else { return }
        let next = stitchesShown + Int((stitchesPerSecond * tick).rounded())
        if next >= design.stitchCount {
            stitchLimit = nil
            isPlaying = false
        } else {
            stitchLimit = next
        }
    }

    func togglePlayback() {
        if isPlaying {
            isPlaying = false
        } else {
            // Restarting from the end replays from the beginning.
            if stitchLimit == nil { stitchLimit = 0 }
            isPlaying = true
        }
    }

    // MARK: - Render options

    func renderOptions(showBackground: Bool = true) -> DesignRenderer.Options {
        var options = DesignRenderer.Options()
        options.transform = transform
        options.showsJumps = showsJumps
        options.isolatedBlockIndex = isolatedBlockIndex
        options.maxStitch = stitchLimit
        options.drawsBackground = showBackground
        options.drawsBorder = false
        options.look = ThreadLookSetting.shared.look
        options.mesh = threadMesh
        return options
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
