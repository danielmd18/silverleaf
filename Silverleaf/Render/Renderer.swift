import MetalKit
import simd

struct Camera {
    var eye = SIMD3<Float>(0, 3, 8)
    var yaw: Float = 0     // 0 looks toward -Z, positive turns right
    var pitch: Float = -0.1

    var forward: SIMD3<Float> {
        SIMD3(sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch))
    }
}

private struct FrameUniforms {
    var viewProj: simd_float4x4
    var camPos: SIMD4<Float>
    var fogColor: SIMD4<Float>
    var sunDir: SIMD4<Float>
}

private struct BoxInstance {
    var position: SIMD4<Float>
    var orientation: SIMD4<Float>
    var halfExtents: SIMD4<Float>
    var color: SIMD4<Float>
}

/// Fetches drawables on a background thread so the render loop never blocks on the compositor.
/// The render loop takes a drawable when one is ready, and renders offscreen otherwise.
private nonisolated final class DrawableFetcher: @unchecked Sendable {
    private let layer: CAMetalLayer
    private let lock = NSLock()
    private var ready: CAMetalDrawable?
    private let want = DispatchSemaphore(value: 1)

    init(layer: CAMetalLayer) {
        self.layer = layer
        let t = Thread { [self] in self.run() }
        t.name = "Silverleaf.drawables"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func run() {
        while true {
            want.wait()
            if let d = layer.nextDrawable() {
                lock.lock(); ready = d; lock.unlock()
            } else {
                Thread.sleep(forTimeInterval: 0.001)
                want.signal()
            }
        }
    }

    func take() -> CAMetalDrawable? {
        lock.lock()
        let d = ready
        ready = nil
        lock.unlock()
        if d != nil { want.signal() }
        return d
    }
}

final class Renderer: NSObject {
    static let colorFormat: MTLPixelFormat = .bgra8Unorm
    static let depthFormat: MTLPixelFormat = .depth32Float
    static let maxFramesInFlight = 3
    static let maxBoxes = 4096

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let boxPipeline: MTLRenderPipelineState
    private let groundPipeline: MTLRenderPipelineState
    private let depthWrite: MTLDepthStencilState
    private var instanceBuffers: [MTLBuffer] = []

    private weak var view: MTKView?
    private var fetcher: DrawableFetcher?
    private var offscreen: MTLTexture?
    private var depthTex: MTLTexture?
    private let inFlight = DispatchSemaphore(value: Renderer.maxFramesInFlight)

    var camera = Camera()
    var sim: SimLoop?
    /// Off: draw the latest sim tick as-is (shows the stutter interpolation removes).
    var interpolate = true
    var onUpdate: ((Float) -> Void)?
    /// Set to save the next frame as a PNG in the app's temp folder. Called on the main thread.
    var captureRequest: ((URL?) -> Void)?
    private var captureTex: MTLTexture?

    let fogColor = SIMD3<Float>(0.80, 0.79, 0.76)   // hazy, like the reference shot
    let sunDir = simd_normalize(SIMD3<Float>(0.4, 0.8, 0.3))

    // Stats
    private(set) var fps = 0
    private(set) var presentedFPS = 0
    private(set) var cpuFrameMS = 0.0
    private(set) var gpuFrameMS = 0.0
    private(set) var drawnBoxes = 0
    private var lastTime = Clock.now()
    private var frameIndex = 0
    private var fpsCounter = 0
    private var presentCounter = 0
    private var fpsWindowStart = Clock.now()

    init(device: MTLDevice) {
        self.device = device
        queue = device.makeCommandQueue()!
        let lib = device.makeDefaultLibrary()!

        let desc = MTLRenderPipelineDescriptor()
        desc.colorAttachments[0].pixelFormat = Renderer.colorFormat
        desc.depthAttachmentPixelFormat = Renderer.depthFormat
        desc.vertexFunction = lib.makeFunction(name: "box_vertex")
        desc.fragmentFunction = lib.makeFunction(name: "box_fragment")
        boxPipeline = try! device.makeRenderPipelineState(descriptor: desc)
        desc.vertexFunction = lib.makeFunction(name: "ground_vertex")
        desc.fragmentFunction = lib.makeFunction(name: "ground_fragment")
        groundPipeline = try! device.makeRenderPipelineState(descriptor: desc)

        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .greater   // reversed-Z
        d.isDepthWriteEnabled = true
        depthWrite = device.makeDepthStencilState(descriptor: d)!

        for _ in 0..<Renderer.maxFramesInFlight {
            instanceBuffers.append(device.makeBuffer(length: Renderer.maxBoxes * MemoryLayout<BoxInstance>.stride,
                                                     options: .storageModeShared)!)
        }
        super.init()
    }

    func configure(_ view: MTKView) {
        self.view = view
        view.device = device
        view.colorPixelFormat = Renderer.colorFormat
        view.depthStencilPixelFormat = .invalid   // we own the depth buffer
        view.isPaused = true                      // we drive frames ourselves
        view.enableSetNeedsDisplay = false
        let layer = view.layer as! CAMetalLayer
        layer.displaySyncEnabled = false
        layer.maximumDrawableCount = 3
        fetcher = DrawableFetcher(layer: layer)
        pump()
    }

    private func pump() {
        renderFrame()
        DispatchQueue.main.async { [weak self] in self?.pump() }
    }

    private func texture(_ existing: MTLTexture?, _ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture {
        if let existing, existing.width == w, existing.height == h { return existing }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        return device.makeTexture(descriptor: d)!
    }

    /// Blends the last two sim ticks, rendering one tick behind so there's always a pair to blend.
    private func interpolatedBoxes() -> [BoxState] {
        guard let sim else { return [] }
        let (prev, curr) = sim.snapshots.read()
        guard interpolate, prev.boxes.count == curr.boxes.count, curr.wallTime > prev.wallTime else { return curr.boxes }
        let target = Clock.now() - sim.dt
        let a = Float(min(1, max(0, (target - prev.wallTime) / (curr.wallTime - prev.wallTime))))
        var out = curr.boxes
        for i in out.indices {
            out[i].position = simd_mix(prev.boxes[i].position, curr.boxes[i].position, SIMD3(repeating: a))
            out[i].orientation = simd_slerp(prev.boxes[i].orientation, curr.boxes[i].orientation, a)
        }
        return out
    }

    // MARK: Frame

    private func renderFrame() {
        guard let view else { return }
        let now = Clock.now()
        let dt = Float(min(now - lastTime, 0.05))
        lastTime = now
        onUpdate?(dt)

        // Keep at most N frames queued on the GPU; this is the only place the loop can wait.
        inFlight.wait()

        // Present when the compositor has a drawable for us; otherwise render offscreen.
        let scale = view.window?.backingScaleFactor ?? 2
        let size = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        if let layer = view.layer as? CAMetalLayer, layer.drawableSize != size, size.width > 0, size.height > 0 {
            layer.drawableSize = size
        }
        let capture = captureRequest
        captureRequest = nil
        let drawable = capture == nil ? fetcher?.take() : nil
        let w = drawable?.texture.width ?? max(1, Int(size.width))
        let h = drawable?.texture.height ?? max(1, Int(size.height))
        let target: MTLTexture
        if capture != nil {
            if captureTex?.width != w || captureTex?.height != h {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.colorFormat, width: w, height: h, mipmapped: false)
                d.usage = .renderTarget
                d.storageMode = .shared
                captureTex = device.makeTexture(descriptor: d)
            }
            target = captureTex!
        } else if let drawable { target = drawable.texture } else {
            offscreen = texture(offscreen, Renderer.colorFormat, w, h)
            target = offscreen!
        }
        depthTex = texture(depthTex, Renderer.depthFormat, w, h)

        frameIndex += 1
        fpsCounter += 1
        if drawable != nil { presentCounter += 1 }
        if now - fpsWindowStart >= 0.5 {
            let span = now - fpsWindowStart
            fps = Int(Double(fpsCounter) / span)
            presentedFPS = Int(Double(presentCounter) / span)
            fpsCounter = 0; presentCounter = 0
            fpsWindowStart = now
        }

        // Instances, camera-relative.
        let boxes = interpolatedBoxes()
        let count = min(boxes.count, Renderer.maxBoxes)
        let buf = instanceBuffers[frameIndex % Renderer.maxFramesInFlight]
        let inst = buf.contents().bindMemory(to: BoxInstance.self, capacity: Renderer.maxBoxes)
        for i in 0..<count {
            let b = boxes[i]
            inst[i] = BoxInstance(position: SIMD4(b.position - camera.eye, 0), orientation: b.orientation.vector,
                                  halfExtents: SIMD4(b.halfExtents, 0), color: b.color)
        }
        drawnBoxes = count

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = drawable != nil || capture != nil ? .store : .dontCare
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: Double(fogColor.x), green: Double(fogColor.y), blue: Double(fogColor.z), alpha: 1)
        rpd.depthAttachment.texture = depthTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 0   // reversed-Z

        let proj = perspectiveReversedInfinite(fovY: 70 * .pi / 180, aspect: Float(w) / Float(max(h, 1)), near: 0.05)
        var u = FrameUniforms(viewProj: proj * viewRotation(camera), camPos: SIMD4(camera.eye, 60),
                              fogColor: SIMD4(fogColor, 1800), sunDir: SIMD4(sunDir, 0))

        let cmd = queue.makeCommandBuffer()!
        let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)!
        enc.setFrontFacing(.counterClockwise)
        enc.setDepthStencilState(depthWrite)
        enc.setVertexBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: 1)

        enc.setRenderPipelineState(boxPipeline)
        enc.setCullMode(.back)
        if count > 0 {
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: count)
        }

        enc.setRenderPipelineState(groundPipeline)
        enc.setCullMode(.none)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        let sem = inFlight
        let sampleGPU = frameIndex % 30 == 0
        if let capture {
            let tex = target
            nonisolated(unsafe) let done = capture
            cmd.addCompletedHandler { @Sendable _ in
                let url = writePNG(tex)
                DispatchQueue.main.async { done(url) }
            }
        }
        cmd.addCompletedHandler { @Sendable [weak self] cb in
            sem.signal()
            if sampleGPU {
                let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
                DispatchQueue.main.async { self?.gpuFrameMS = ms }
            }
        }
        if let drawable { cmd.present(drawable) }
        cmd.commit()
        cpuFrameMS = (Clock.now() - now) * 1000
    }
}

// MARK: - Capture

/// Writes a shared BGRA8 texture to <temp>/silverleaf-capture.png. Runs on a Metal completion thread.
private nonisolated func writePNG(_ tex: MTLTexture) -> URL? {
    let w = tex.width, h = tex.height, rowBytes = w * 4
    var bytes = [UInt8](repeating: 0, count: rowBytes * h)
    tex.getBytes(&bytes, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                              decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("silverleaf-capture.png")
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest) ? url : nil
}

// MARK: - Matrices

/// Reversed-Z, infinite far plane: depth = near / -z, so precision stays good at any distance.
private func perspectiveReversedInfinite(fovY: Float, aspect: Float, near: Float) -> simd_float4x4 {
    let ys = 1 / tan(fovY * 0.5), xs = ys / aspect
    return simd_float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0),
                                   SIMD4(0, 0, 0, -1), SIMD4(0, 0, near, 0)))
}

/// View rotation only: the eye sits at the origin because geometry is already camera-relative.
private func viewRotation(_ c: Camera) -> simd_float4x4 {
    let z = -c.forward
    let x = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), z))
    let y = simd_cross(z, x)
    return simd_float4x4(columns: (SIMD4(x.x, y.x, z.x, 0), SIMD4(x.y, y.y, z.y, 0),
                                   SIMD4(x.z, y.z, z.z, 0), SIMD4(0, 0, 0, 1)))
}
