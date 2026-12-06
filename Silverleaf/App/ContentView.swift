import SwiftUI
import MetalKit

struct GameContainer: NSViewRepresentable {
    let game: Game

    func makeNSView(context: Context) -> GameView {
        let view = GameView(frame: .zero, device: game.renderer.device)
        game.renderer.configure(view)
        view.game = game
        return view
    }

    func updateNSView(_ nsView: GameView, context: Context) {}
}

struct ContentView: View {
    @State private var game = Game()

    var body: some View {
        let hud = game.hud
        ZStack {
            GameContainer(game: game)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(hud.fps) fps rendered · \(hud.presentedFPS) fps on screen")
                Text("CPU \(hud.cpuMS, specifier: "%.2f") ms · GPU \(hud.gpuMS, specifier: "%.2f") ms · \(hud.boxes) boxes")
                Text("Sim \(hud.sim.hz, specifier: "%.0f") Hz · step \(hud.sim.stepAvgUS, specifier: "%.1f") µs avg, \(hud.sim.stepMaxUS, specifier: "%.1f") max")
                Text("Sim late ≤ \(hud.sim.lateMaxMS, specifier: "%.2f") ms · dropped \(hud.sim.droppedTicks) ticks · interpolation \(hud.interpolate ? "on" : "OFF")")
                Text("XYZ \(hud.position.x, specifier: "%.1f") \(hud.position.y, specifier: "%.1f") \(hud.position.z, specifier: "%.1f")")
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white)
            .padding(8)
            .background(.black.opacity(0.45), in: .rect(cornerRadius: 6))
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)

            if !hud.captured {
                Text("Click to capture mouse · WASD fly · Q/E down/up · Shift fast\nArrow keys drive the green box · I toggles interpolation · Esc release mouse")
                    .multilineTextAlignment(.center)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(14)
                    .background(.black.opacity(0.55), in: .rect(cornerRadius: 10))
                    .allowsHitTesting(false)
                    .offset(y: 80)
            }
        }
        .frame(minWidth: 960, minHeight: 600)
    }
}
