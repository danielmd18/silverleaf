import AppKit
import MetalKit
import Observation
import simd

/// What SwiftUI shows on top of the Metal view. Updated a few times a second, never per frame.
@Observable final class HUD {
    var fps = 0
    var presentedFPS = 0
    var cpuMS = 0.0
    var gpuMS = 0.0
    var boxes = 0
    var sim = SimStats()
    var interpolate = true
    var position = SIMD3<Float>()
    var captured = false
}

final class Game {
    let sim = SimLoop()
    let renderer: Renderer
    let hud = HUD()

    var camera = Camera()
    var keys = Set<UInt16>()
    var shift = false
    var captured = false
    private var hudTimer: Float = 0

    init() {
        renderer = Renderer(device: MTLCreateSystemDefaultDevice()!)
        renderer.sim = sim
        renderer.onUpdate = { [weak self] dt in self?.update(dt) }
        scheduleCaptureIfRequested()
    }

    /// `-capture <seconds>`: after that long, save one frame plus stats to the temp folder and quit.
    /// Lets a frame be checked without screen-recording permission, and is the hook for benchmarks.
    private func scheduleCaptureIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-capture"), i + 1 < args.count, let delay = Double(args[i + 1]) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            renderer.captureRequest = { [self] url in
                let s = sim.stats.get()
                let stats = """
                fps \(renderer.fps) rendered, \(renderer.presentedFPS) presented
                cpu \(String(format: "%.3f", renderer.cpuFrameMS)) ms, gpu \(String(format: "%.3f", renderer.gpuFrameMS)) ms
                sim \(String(format: "%.1f", s.hz)) Hz, step avg \(String(format: "%.2f", s.stepAvgUS)) us, max \(String(format: "%.2f", s.stepMaxUS)) us
                sim late max \(String(format: "%.3f", s.lateMaxMS)) ms, dropped \(s.droppedTicks) ticks
                boxes \(renderer.drawnBoxes), interpolation \(renderer.interpolate)
                """
                let statsURL = FileManager.default.temporaryDirectory.appendingPathComponent("silverleaf-capture.txt")
                try? stats.write(to: statsURL, atomically: true, encoding: .utf8)
                print("CAPTURE \(url?.path ?? "failed")\nSTATS \(statsURL.path)\n\(stats)")
                fflush(stdout)
                exit(url == nil ? 1 : 0)
            }
        }
    }

    // MARK: Update (main thread, once per rendered frame)

    func update(_ dt: Float) {
        // Free-fly debug camera. It lives on the render side; game input goes through the sim.
        let fwd = SIMD3<Float>(sin(camera.yaw), 0, -cos(camera.yaw))
        let right = SIMD3<Float>(cos(camera.yaw), 0, sin(camera.yaw))
        var wish = SIMD3<Float>()
        if keys.contains(Key.w) { wish += fwd }
        if keys.contains(Key.s) { wish -= fwd }
        if keys.contains(Key.d) { wish += right }
        if keys.contains(Key.a) { wish -= right }
        if keys.contains(Key.e) || keys.contains(Key.space) { wish.y += 1 }
        if keys.contains(Key.q) { wish.y -= 1 }
        if simd_length(wish) > 0 { wish = simd_normalize(wish) }
        camera.eye += wish * (shift ? 60 : 12) * dt
        camera.eye.y = max(camera.eye.y, 0.3)
        renderer.camera = camera

        hudTimer += dt
        if hudTimer > 0.25 {
            hudTimer = 0
            hud.fps = renderer.fps
            hud.presentedFPS = renderer.presentedFPS
            hud.cpuMS = renderer.cpuFrameMS
            hud.gpuMS = renderer.gpuFrameMS
            hud.boxes = renderer.drawnBoxes
            hud.sim = sim.stats.get()
            hud.interpolate = renderer.interpolate
            hud.position = camera.eye
        }
    }

    // MARK: Input

    func keyDown(_ code: UInt16) {
        keys.insert(code)
        syncSimInput()
    }

    func keyUp(_ code: UInt16) {
        keys.remove(code)
        syncSimInput()
    }

    private func syncSimInput() {
        let input = SimInput(forward: keys.contains(Key.up), back: keys.contains(Key.down),
                             left: keys.contains(Key.left), right: keys.contains(Key.right))
        sim.input.set(input)
    }

    func toggleInterpolation() {
        renderer.interpolate.toggle()
        hud.interpolate = renderer.interpolate
    }

    func look(dx: CGFloat, dy: CGFloat) {
        camera.yaw += Float(dx) * 0.0025
        camera.pitch = min(1.55, max(-1.55, camera.pitch - Float(dy) * 0.0025))
    }

    func setCaptured(_ on: Bool) {
        guard on != captured else { return }
        captured = on
        hud.captured = on
        CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
        if on { NSCursor.hide() } else { NSCursor.unhide(); keys.removeAll(); syncSimInput() }
    }
}

/// macOS virtual key codes used by the game.
enum Key {
    static let a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2, w: UInt16 = 13
    static let q: UInt16 = 12, e: UInt16 = 14, i: UInt16 = 34
    static let space: UInt16 = 49, escape: UInt16 = 53
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
}

// MARK: - Metal view with keyboard/mouse

final class GameView: MTKView {
    var game: Game?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.game?.setCaptured(false) }
        }
    }

    override func keyDown(with e: NSEvent) {
        guard let game else { return }
        if e.keyCode == Key.escape { game.setCaptured(false); return }
        guard !e.isARepeat else { return }
        if e.keyCode == Key.i { game.toggleInterpolation() }
        game.keyDown(e.keyCode)
    }

    override func keyUp(with e: NSEvent) { game?.keyUp(e.keyCode) }
    override func flagsChanged(with e: NSEvent) { game?.shift = e.modifierFlags.contains(.shift) }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        game?.setCaptured(true)
    }

    override func mouseMoved(with e: NSEvent) { feedLook(e) }
    override func mouseDragged(with e: NSEvent) { feedLook(e) }

    private func feedLook(_ e: NSEvent) {
        if game?.captured == true { game?.look(dx: e.deltaX, dy: e.deltaY) }
    }
}
