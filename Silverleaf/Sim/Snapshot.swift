import simd
import Synchronization

/// Everything the renderer needs from one sim tick. Copied out, never shared mutably.
nonisolated struct BoxState: Sendable {
    var position: SIMD3<Float>
    var orientation: simd_quatf
    var halfExtents: SIMD3<Float>
    var color: SIMD4<Float>
}

nonisolated struct Snapshot: Sendable {
    var tick: UInt64 = 0
    /// Wall-clock time (Clock.now) this state belongs to.
    var wallTime: Double = 0
    var boxes: [BoxState] = []
}

/// Driver controls sampled by the sim each tick. Written by the main thread on key events.
nonisolated struct SimInput: Sendable {
    var forward = false
    var back = false
    var left = false
    var right = false
}

nonisolated struct SimStats: Sendable {
    var hz = 0.0
    var stepAvgUS = 0.0
    var stepMaxUS = 0.0
    var lateMaxMS = 0.0
    var droppedTicks: UInt64 = 0
}

/// The last two published snapshots, so the renderer can interpolate between them.
nonisolated final class SnapshotExchange: Sendable {
    private let pair = Mutex<(prev: Snapshot, curr: Snapshot)>((Snapshot(), Snapshot()))
    func publish(prev: Snapshot, curr: Snapshot) { pair.withLock { $0 = (prev, curr) } }
    func read() -> (prev: Snapshot, curr: Snapshot) { pair.withLock { $0 } }
}

nonisolated final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ v: Value) { value = Mutex(v) }
    func get() -> Value { value.withLock { $0 } }
    func set(_ v: Value) { value.withLock { $0 = v } }
    func update(_ f: (inout Value) -> Void) { value.withLock { f(&$0) } }
}
