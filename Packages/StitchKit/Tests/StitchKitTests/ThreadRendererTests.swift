import CoreGraphics
import Foundation
import Testing
@testable import StitchKit

@Suite("Realistic thread", .enabled(if: ThreadRenderer.isAvailable))
struct ThreadRendererTests {
    private static let size = CGSize(width: 240, height: 240)

    /// Pixels clearly darker or more colourful than the fabric.
    private func ink(_ image: CGImage?) -> [Bool] {
        guard let image, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return [] }
        return (0..<image.width * image.height).map { i in
            let o = i / image.width * image.bytesPerRow + i % image.width * 4
            return Int(p[o]) < 225 || Int(p[o + 2]) < 215
        }
    }

    private func draw(_ design: Design, _ change: (inout DesignRenderer.Options) -> Void = { _ in }) -> [Bool] {
        var options = DesignRenderer.Options()
        options.drawsBorder = false
        change(&options)
        return ink(DesignRenderer.image(design, size: Self.size, options: options))
    }

    /// Both looks draw the same design in the same place: a flip or offset would separate them.
    @Test("Thread lands where the lines do")
    func matchesLines() throws {
        let design = try DSTParser.parse(contentsOf: Fixtures.url("asymmetric.dst"))
        let thread = draw(design), lines = draw(design) { $0.look = .lines }
        let shared = zip(thread, lines).filter { $0 && $1 }.count
        #expect(lines.filter { $0 }.count > 100)
        #expect(Double(shared) > 0.9 * Double(lines.filter { $0 }.count))
    }

    @Test("The scrubber draws exactly the stitches sewn so far")
    func scrubber() throws {
        let design = try DSTParser.parse(contentsOf: Fixtures.url("jumps.dst"))
        let mesh = ThreadMesh(design)
        // A segment needs both its stitches, so each run gives one fewer than its points.
        let segments = design.blocks.flatMap(\.runs).reduce(0) { $0 + max(0, $1.count - 1) }
        #expect(mesh.instanceCount(afterStitches: 0) == 0)
        #expect(mesh.instanceCount(afterStitches: 1) == 0)
        #expect(mesh.instanceCount(afterStitches: 2) == 1)
        #expect(mesh.instanceCount(afterStitches: design.stitchCount) == segments)
        #expect(mesh.blockRanges.last?.upperBound == segments)
        #expect(draw(design) { $0.maxStitch = 0 }.contains(true) == false)
    }

    @Test("Isolating a block fades the others")
    func isolation() throws {
        let design = try DSTParser.parse(contentsOf: Fixtures.url("multicolor.dst"))
        let all = draw(design).filter { $0 }.count
        let one = draw(design) { $0.isolatedBlockIndex = 2 }.filter { $0 }.count
        #expect(one > 0 && Double(one) < 0.4 * Double(all))
    }

    /// Dragging and playback redraw the whole design, so a frame has to be quick.
    @Test("A 200k-stitch design redraws fast once its mesh is built")
    func redrawSpeed() throws {
        let design = try DSTParser.parse(contentsOf: Fixtures.url("huge.dst"))
        var options = DesignRenderer.Options()
        options.mesh = ThreadMesh(design)
        let size = CGSize(width: 1100, height: 700)
        _ = DesignRenderer.image(design, size: size, scale: 2, options: options)
        let elapsed = ContinuousClock().measure {
            for _ in 0..<10 { _ = DesignRenderer.image(design, size: size, scale: 2, options: options) }
        }
        print("realistic redraw, 220k stitches at 2200x1400:", elapsed / 10)
        #expect(elapsed / 10 < .milliseconds(100))
    }
}
