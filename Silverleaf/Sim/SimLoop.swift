import Foundation

/// Runs the simulation on its own thread at a fixed rate, independent of the frame rate.
/// Each tick is scheduled against the wall clock; the renderer interpolates between ticks.
nonisolated final class SimLoop: @unchecked Sendable {
    static let rate = 500.0
    let dt = 1.0 / SimLoop.rate
    /// Most ticks run back-to-back to catch up before the backlog is dropped (50 ms).
    private let maxCatchUp = 25

    let snapshots = SnapshotExchange()
    let input = Shared(SimInput())
    let stats = Shared(SimStats())

    private var scene = TestScene()

    init() {
        let t = Thread { [self] in self.run() }
        t.name = "Silverleaf.sim"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func run() {
        var simStart = Clock.now()
        var tick: UInt64 = 0
        var curr = scene.snapshot(tick: 0, wallTime: simStart)
        var prev = curr
        snapshots.publish(prev: prev, curr: curr)

        var windowStart = simStart, windowTicks = 0
        var stepSum = 0.0, stepMax = 0.0, lateMax = 0.0
        var dropped: UInt64 = 0

        while true {
            let now = Clock.now()
            var steps = 0
            while simStart + Double(tick + 1) * dt <= now {
                if steps == maxCatchUp {
                    // Too far behind: skip the backlog instead of spiralling.
                    let behind = UInt64((now - simStart) / dt) - tick
                    dropped += behind
                    simStart += Double(behind) * dt
                    break
                }
                if steps == 0 { lateMax = max(lateMax, now - (simStart + Double(tick + 1) * dt)) }
                let input = self.input.get()
                let t0 = Clock.now()
                scene.step(Float(dt), input)
                let us = (Clock.now() - t0) * 1e6
                stepSum += us; stepMax = max(stepMax, us)
                tick += 1; steps += 1; windowTicks += 1
                prev = curr
                curr = scene.snapshot(tick: tick, wallTime: simStart + Double(tick) * dt)
            }
            if steps > 0 { snapshots.publish(prev: prev, curr: curr) }

            if now - windowStart >= 0.5 {
                let span = now - windowStart
                let s = SimStats(hz: Double(windowTicks) / span,
                                 stepAvgUS: windowTicks > 0 ? stepSum / Double(windowTicks) : 0,
                                 stepMaxUS: stepMax, lateMaxMS: lateMax * 1000, droppedTicks: dropped)
                stats.set(s)
                windowStart = now; windowTicks = 0; stepSum = 0; stepMax = 0; lateMax = 0
            }

            Clock.sleep(until: simStart + Double(tick + 1) * dt)
        }
    }
}
