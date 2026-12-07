import Metal
import QuartzCore

/// Must match `Quad` in Shaders.metal (48-byte stride).
struct Quad {
    var rect: SIMD4<Float>
    var uv: SIMD4<Float>
    var color: UInt32
    var kind: UInt32

    static func solid(_ x: Float, _ y: Float, _ w: Float, _ h: Float, _ color: UInt32) -> Quad {
        Quad(rect: SIMD4(x, y, w, h), uv: .zero, color: color, kind: 0)
    }
}

/// RGBA8 packed with R in the low byte (`unpack_unorm4x8_to_float`).
func packColor(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> UInt32 {
    func c(_ v: Double) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
    return c(r) | c(g) << 8 | c(b) << 16 | c(a) << 24
}

/// Metal state shared by all editor views: device, pipeline, glyph atlas.
@MainActor
final class Renderer {
    static let shared: Renderer? = Renderer()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let atlas: GlyphAtlas
    nonisolated static let pixelFormat = MTLPixelFormat.bgra8Unorm
    /// Time to load the precompiled default.metallib and build the pipeline (measurement).
    private(set) static var shaderLoadMs: Double = 0

    /// Metal setup that needs no main thread: device, queue, precompiled library, pipeline. Started on a background
    /// thread at launch (`prewarm`, from main.swift) so it overlaps AppKit's own launch work.
    private struct Core: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
        let loadMs: Double
    }
    nonisolated(unsafe) private static var core: Core?
    private static let coreReady = DispatchSemaphore(value: 0)
    nonisolated(unsafe) private static var prewarmed = false

    /// Call once, before NSApplication starts. Renderer.shared waits for it.
    nonisolated static func prewarm() {
        prewarmed = true
        Thread.detachNewThread {
            core = makeCore()
            coreReady.signal()
        }
    }

    nonisolated private static func makeCore() -> Core? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let t0 = Perf.now()
        // default.metallib is compiled by Xcode from Shaders.metal; no runtime shader compilation.
        guard let library = device.makeDefaultLibrary() else {
            Perf.log.error("default.metallib missing")
            return nil
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "quad_vertex")
        d.fragmentFunction = library.makeFunction(name: "quad_fragment")
        let ca = d.colorAttachments[0]!
        ca.pixelFormat = pixelFormat
        ca.isBlendingEnabled = true
        ca.sourceRGBBlendFactor = .one
        ca.sourceAlphaBlendFactor = .one
        ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
        ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        return Core(device: device, queue: queue, pipeline: pipeline, loadMs: Perf.ms(Perf.now() - t0))
    }

    private init?() {
        if !Self.prewarmed { Self.prewarm() }   // hosted tests start without main.swift's call
        Self.coreReady.wait()                   // once: `shared` is created once
        guard let core = Self.core else { return nil }
        Self.shaderLoadMs = core.loadMs
        device = core.device
        queue = core.queue
        pipeline = core.pipeline
        atlas = GlyphAtlas(device: device)
    }
}

/// Per-view frame encoder with a small ring of instance buffers (at most 3 frames in flight).
@MainActor
final class FrameEncoder {
    private let renderer: Renderer
    private var buffers: [MTLBuffer?] = [nil, nil, nil]
    private var index = 0
    private let inFlight = DispatchSemaphore(value: 3)
    private var offscreenTexture: MTLTexture?

    init(renderer: Renderer) { self.renderer = renderer }

    /// Encodes one frame and presents it on `layer`, or, with `offscreen`, renders into a private texture of
    /// the same size (used by measurements when the window cannot be composited, e.g. a locked screen).
    /// `completed` gets GPU time; `shown` gets the present timestamp (offscreen: GPU completion time).
    func draw(_ quads: [Quad], layer: CAMetalLayer, offscreen: Bool = false, clear: MTLClearColor,
              completed: (@Sendable (Double) -> Void)? = nil,
              shown: (@Sendable (CFTimeInterval) -> Void)? = nil) -> Bool {
        let size = layer.drawableSize
        guard size.width > 0, size.height > 0 else { return false }
        inFlight.wait()
        var drawable: CAMetalDrawable?
        let target: MTLTexture?
        if offscreen {
            if offscreenTexture?.width != Int(size.width) || offscreenTexture?.height != Int(size.height) {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.pixelFormat, width: Int(size.width),
                                                                 height: Int(size.height), mipmapped: false)
                d.usage = .renderTarget
                d.storageMode = .private
                offscreenTexture = renderer.device.makeTexture(descriptor: d)
            }
            target = offscreenTexture
        } else {
            drawable = layer.nextDrawable()
            target = drawable?.texture
        }
        guard let target, let cb = renderer.queue.makeCommandBuffer() else {
            inFlight.signal()
            return false
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
            inFlight.signal()
            return false
        }
        if !quads.isEmpty {
            let bytes = quads.count * MemoryLayout<Quad>.stride
            index = (index + 1) % buffers.count
            if (buffers[index]?.length ?? 0) < bytes {
                buffers[index] = renderer.device.makeBuffer(length: max(bytes, 64 << 10) * 2, options: .storageModeShared)
            }
            let buf = buffers[index]!
            quads.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
            var viewport = SIMD2<Float>(Float(size.width), Float(size.height))
            enc.setRenderPipelineState(renderer.pipeline)
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
            enc.setFragmentTexture(renderer.atlas.gray, index: 0)
            enc.setFragmentTexture(renderer.atlas.color ?? renderer.atlas.gray, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: quads.count)
        }
        enc.endEncoding()
        if let drawable {
            if let shown { drawable.addPresentedHandler { shown($0.presentedTime) } }
            cb.present(drawable)
        }
        let sem = inFlight
        let shownOffscreen = drawable == nil ? shown : nil
        cb.addCompletedHandler { cb in
            completed?((cb.gpuEndTime - cb.gpuStartTime) * 1000)
            shownOffscreen?(CACurrentMediaTime())
            sem.signal()
        }
        cb.commit()
        return true
    }
}
