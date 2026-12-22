import CoreGraphics
import Foundation
import Metal

/// How stitches are drawn.
public enum ThreadLook: String, Sendable, CaseIterable {
    /// Every stitch as a lit, twisted rope (`ThreadRenderer`). Falls back to `lines` on a machine
    /// with no usable GPU.
    case realistic
    /// A thin stroke per stitch, which shows direction and what's underneath.
    case lines
}

/// Draws stitches as thread, on the GPU.
///
/// A port of the "realistic" view of cli-anything-inkstitch's artifact editor (editor.html,
/// `GL_THREAD_VS` / `GL_THREAD_FS`, PR #66), which was matched side by side against Wilcom
/// EmbroideryStudio's TrueView. Keep the constants and the shading in step with it: a design
/// should look the same in both. Each stitch is a twisted rope with square ends — a solid core
/// with a row of tilted, pointed ply lenses over it, lit from one side — that darkens where it
/// dives into the fabric at both needle holes and is brightest mid-stitch, so a satin column
/// shows one bright band down its middle. Sizes are physical, so the twist keeps its scale at
/// any zoom; below a few pixels per ply it fades to a plain rope instead of aliasing.
///
/// One instanced draw paints everything in stitch order, so later stitches lie on earlier ones.
public enum ThreadRenderer {

    /// Whether this machine can draw the realistic look at all.
    public static var isAvailable: Bool { GPU.shared != nil }

    /// Rope half-height in mm: the reach of a tilted lens above the stitch's centre line.
    static let ropeHalfMM = 0.806 / 2 * 0.27564 + 0.16 * 0.96126
    private static let unitsPerMM = 10.0
    private static let maximumTextureSide = 16384.0

    /// The stitches in `ranges` of `mesh` on a clear background, `size` points at `scale`.
    /// `transform` maps design space (y-down) onto a y-up canvas of `size`.
    static func image(
        _ mesh: ThreadMesh, ranges: [Range<Int>], transform: CGAffineTransform, size: CGSize, scale: CGFloat
    ) -> CGImage? {
        guard let gpu = GPU.shared, let instances = mesh.buffer(on: gpu.device) else { return nil }
        let scale = min(scale, maximumTextureSide / max(size.width, size.height, 1))
        let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }

        // Image rows run top to bottom, so undo the y-up canvas: the design is y-down already.
        let pixelsPerUnit = transform.a * scale
        var uniforms = Uniforms(
            offset: SIMD2(Float(transform.tx * scale), Float((size.height - transform.ty) * scale)),
            resolution: SIMD2(Float(width), Float(height)),
            pixelsPerUnit: Float(pixelsPerUnit),
            pixelsPerMM: Float(pixelsPerUnit * unitsPerMM),
            radius: Float(max(0.7 * scale, ropeHalfMM * pixelsPerUnit * unitsPerMM))
        )

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        let bytesPerRow = (width * 4 + 255) & ~255
        guard let texture = gpu.device.makeTexture(descriptor: descriptor),
              let pixels = gpu.device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared),
              let commands = gpu.queue.makeCommandBuffer()
        else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(gpu.pipeline)
        encoder.setVertexBuffer(instances, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        for range in ranges where !range.isEmpty {
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                   instanceCount: range.count, baseInstance: range.lowerBound)
        }
        encoder.endEncoding()

        // Through a buffer rather than reading the texture: works the same on Intel Macs, whose
        // GPUs can't share textures with the CPU.
        guard let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: pixels, destinationOffset: 0, destinationBytesPerRow: bytesPerRow,
                  destinationBytesPerImage: bytesPerRow * height)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        // No copy: the image keeps the buffer alive.
        let provider = CGDataProvider(
            dataInfo: Unmanaged.passRetained(pixels as AnyObject).toOpaque(),
            data: pixels.contents(), size: bytesPerRow * height,
            releaseData: { info, _, _ in
                if let info { Unmanaged<AnyObject>.fromOpaque(info).release() }
            })
        return provider.flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                    space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    private struct Uniforms {
        var offset: SIMD2<Float>
        var resolution: SIMD2<Float>
        var pixelsPerUnit: Float
        var pixelsPerMM: Float
        var radius: Float
    }

    /// Device, queue and pipeline, made once per process. All three are thread-safe.
    private final class GPU: @unchecked Sendable {
        static let shared = GPU()
        let device: any MTLDevice
        let queue: any MTLCommandQueue
        let pipeline: any MTLRenderPipelineState

        private init?() {
            // The shader is compiled from source: a .metal file in a Swift package needs a resource
            // bundle, which each app extension would then have to carry and find.
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: ThreadRenderer.shader, options: nil)
            else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "threadVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "threadFragment")
            guard let color = descriptor.colorAttachments[0] else { return nil }
            color.pixelFormat = .rgba8Unorm
            color.isBlendingEnabled = true              // premultiplied
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
            self.device = device
            self.queue = queue
            self.pipeline = pipeline
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Stitch { packed_float4 seg; packed_float3 color; float fan; };   // design units; fan in rope widths
    struct Uniforms { float2 offset, resolution; float pixelsPerUnit, pixelsPerMM, radius; };
    struct Varying {
        float4 position [[position]];
        float2 local;            // px along from the first needle point, px across
        float len [[flat]];      // stitch length, px
        float3 color [[flat]];
    };

    vertex Varying threadVertex(uint v [[vertex_id]], uint i [[instance_id]],
                                const device Stitch *stitches [[buffer(0)]],
                                constant Uniforms &u [[buffer(1)]]) {
        const float2 corners[6] = { {0,-1}, {1,-1}, {1,1}, {0,-1}, {1,1}, {0,1} };
        float2 corner = corners[v];
        Stitch s = stitches[i];
        float4 seg = float4(s.seg);
        float2 a = seg.xy * u.pixelsPerUnit + u.offset, b = seg.zw * u.pixelsPerUnit + u.offset;
        float2 d = b - a;
        float L = length(d);
        float2 t = L > 1e-4 ? d / L : float2(1, 0);
        float2 n = float2(-t.y, t.x);
        a += n * (s.fan * 2.0 * u.radius);              // retraced stitches fan out
        float m = u.radius + 1.5;
        float along = corner.x < 0.5 ? -m : L + m;
        float across = corner.y * m;
        float2 p = a + t * along + n * across;
        Varying out;
        out.position = float4(p.x / u.resolution.x * 2.0 - 1.0, 1.0 - p.y / u.resolution.y * 2.0, 0.0, 1.0);
        out.local = float2(along, across);
        out.len = L;
        out.color = float3(s.color);
        return out;
    }

    constant float P = 0.62;       // ply lens pitch along the stitch, mm
    constant float LP = 0.806;     // lens length (1.3 P)
    constant float HW = 0.16;      // lens half-thickness
    constant float CORE = 0.152;   // half-height of the solid core under the plies
    constant float TS = -0.27564, TC = 0.96126;   // sin/cos of the -16 degree twist tilt

    static float4 over(float4 top, float4 under) { return top + under * (1.0 - top.a); }

    fragment float4 threadFragment(Varying in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
        float k = u.pixelsPerMM, px = 1.0 / k;
        float a = in.local.x / k, c = in.local.y / k, L = max(in.len / k, 1e-4);
        float covEnd = clamp(in.local.x + 0.5, 0.0, 1.0) * clamp(in.len - in.local.x + 0.5, 0.0, 1.0);
        if (covEnd <= 0.0) discard_fragment();
        float3 base = in.color, dark = in.color * 0.28, wht = float3(1.0);
        // core: cylinder shading across its height
        float covCore = clamp((CORE - abs(c)) / px + 0.5, 0.0, 1.0);
        float tc = clamp((c + CORE) / (2.0 * CORE), 0.0, 1.0);
        float dc = tc < 0.5 ? mix(0.45, 0.10, tc * 2.0) : mix(0.10, 0.50, tc * 2.0 - 1.0);
        float4 acc = float4(mix(base, dark, dc), 1.0) * covCore;
        // plies: lenses centred at (i + 0.5) P from the stitch start, later ones on top
        float4 lens = float4(0.0);
        float i0 = floor(a / P - 0.5) - 1.0;
        for (int i = 0; i < 4; i++) {
            float2 d = float2(a - (i0 + float(i) + 0.5) * P, c);
            float x = d.x * TC + d.y * TS, y = -d.x * TS + d.y * TC;     // undo the tilt
            float w = 2.0 * x / LP;
            if (abs(w) >= 1.0) continue;
            float yb = HW * (1.0 - w * w);
            float cov = clamp((yb - abs(y)) / px + 0.5, 0.0, 1.0);
            if (cov <= 0.0) continue;
            float t = (y + HW) / (2.0 * HW);
            float3 oc; float oa;
            if (t < 0.28)     { float f = t / 0.28;          oc = mix(dark, wht, f); oa = mix(0.35, 0.85, f); }
            else if (t < 0.5) { float f = (t - 0.28) / 0.22; oc = wht;               oa = mix(0.85, 0.18, f); }
            else if (t < 0.8) { float f = (t - 0.5) / 0.3;   oc = mix(wht, dark, f); oa = mix(0.18, 0.15, f); }
            else              { float f = (t - 0.8) / 0.2;   oc = dark;              oa = mix(0.15, 0.55, f); }
            float3 col = mix(base, oc, clamp(oa, 0.0, 1.0));
            float rim = 1.0 - clamp((yb - abs(y)) / max(0.012, px), 0.0, 1.0);
            col = mix(col, dark, 0.18 * rim);
            lens = over(float4(col, 1.0) * cov, lens);
        }
        // plain rope for when a ply is only a few px long (no moire)
        float covRope = clamp((0.23 - abs(c)) / px + 0.5, 0.0, 1.0);
        float tr = clamp((c + 0.23) / 0.46, 0.0, 1.0);
        float4 rope = float4(mix(base, mix(dark, wht, smoothstep(0.0, 0.35, tr)),
                                 0.35 * abs(tr - 0.4) + 0.12), 1.0) * covRope;
        acc = over(mix(rope, lens, smoothstep(2.5, 7.0, P * k)), acc);
        // along the stitch: dives into the fabric at both ends, bright crown mid-stitch
        float g = min(a, L - a) / L;
        float3 bc; float ba;
        if (g < 0.14)      { float q = g / 0.14;          bc = dark;              ba = mix(0.62, 0.16, q); }
        else if (g < 0.32) { float q = (g - 0.14) / 0.18; bc = mix(dark, wht, q); ba = mix(0.16, 0.50, q); }
        else               {                              bc = wht;               ba = 0.50; }
        ba *= covCore;
        acc = over(float4(bc * ba, ba), acc);
        return min(acc, float4(1.0)) * covEnd;
    }
    """
}

/// A design's stitches laid out for the GPU. Building one walks every stitch, so the viewer keeps
/// its mesh between frames; panning, zooming and scrubbing need nothing rebuilt.
public final class ThreadMesh: @unchecked Sendable {
    /// Matches `Stitch` in the shader.
    private struct Instance {
        var x1, y1, x2, y2: Float
        var red, green, blue: Float
        var fan: Float
    }

    private struct Segment: Hashable {
        let ax, ay, bx, by: Int32
        init(_ p: CGPoint, _ q: CGPoint) {
            let a = (Int32(clamping: Int(p.x)), Int32(clamping: Int(p.y)))
            let b = (Int32(clamping: Int(q.x)), Int32(clamping: Int(q.y)))
            (ax, ay, bx, by) = a <= b ? (a.0, a.1, b.0, b.1) : (b.0, b.1, a.0, a.1)
        }
    }

    private let instances: [Instance]
    /// For each instance, the 1-based number of the stitch that completes it. Ascending.
    private let completedBy: [Int]
    let blockRanges: [Range<Int>]
    private let lock = NSLock()
    private var cachedBuffer: (any MTLBuffer)?

    public init(_ design: Design) {
        var instances: [Instance] = []
        var completedBy: [Int] = []
        var blockRanges: [Range<Int>] = []
        instances.reserveCapacity(design.stitchCount)
        completedBy.reserveCapacity(design.stitchCount)
        // Bean, triple and lock stitches sew the same segment again; each repeat fans sideways so
        // the passes can be told apart. DST positions are whole units, so equal means equal.
        var sewn: [Segment: Int] = [:]
        sewn.reserveCapacity(design.stitchCount)
        var stitch = 0
        for block in design.blocks {
            let start = instances.count
            let red = Float(block.color.red), green = Float(block.color.green), blue = Float(block.color.blue)
            for run in block.runs {
                for (index, point) in run.enumerated() {
                    stitch += 1
                    guard index > 0 else { continue }
                    let previous = run[index - 1]
                    let repeats = sewn[Segment(previous, point), default: 0]
                    sewn[Segment(previous, point)] = repeats + 1
                    let fan = repeats == 0 ? 0 : 0.38 * Float((repeats + 1) / 2) * (repeats % 2 == 1 ? 1 : -1)
                    instances.append(Instance(
                        x1: Float(previous.x), y1: Float(previous.y), x2: Float(point.x), y2: Float(point.y),
                        red: red, green: green, blue: blue, fan: fan))
                    completedBy.append(stitch)
                }
            }
            blockRanges.append(start..<instances.count)
        }
        self.instances = instances
        self.completedBy = completedBy
        self.blockRanges = blockRanges
    }

    /// Instances complete once the first `stitches` stitches are sewn.
    func instanceCount(afterStitches stitches: Int) -> Int {
        var low = 0, high = completedBy.count
        while low < high {
            let middle = (low + high) / 2
            if completedBy[middle] <= stitches { low = middle + 1 } else { high = middle }
        }
        return low
    }

    fileprivate func buffer(on device: any MTLDevice) -> (any MTLBuffer)? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedBuffer { return cachedBuffer }
        guard !instances.isEmpty else { return nil }
        cachedBuffer = instances.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        return cachedBuffer
    }
}
