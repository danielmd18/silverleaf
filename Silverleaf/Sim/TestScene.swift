import simd

/// Step 1 test content: simple kinematic motion that makes interpolation problems visible.
/// No real physics yet; that's the engine's job in later steps.
nonisolated struct TestScene {
    // Fast orbiter: 40 m/s (144 km/h) on a 25 m circle. Stutter shows up here first.
    private var orbitAngle: Float = 0
    private let orbitRadius: Float = 25
    private let orbitSpeed: Float = 40

    // Bouncer: gravity + floor, restitution 0.85, re-launched when it settles.
    private var bouncePos = SIMD3<Float>(-8, 6, -14)
    private var bounceVel = SIMD3<Float>(0, 0, 0)

    // Tumbler: constant angular velocity, tests rotation interpolation.
    private var spin = simd_quatf(angle: 0, axis: [0, 1, 0])
    private let spinRate = SIMD3<Float>(1.3, 2.1, 0.7)

    // Cart: driven by the arrow keys through the sim input path.
    private var cartPos = SIMD3<Float>(8, 0.6, -10)
    private var cartYaw: Float = 0
    private var cartSpeed: Float = 0

    mutating func step(_ dt: Float, _ input: SimInput) {
        orbitAngle += orbitSpeed / orbitRadius * dt
        if orbitAngle > 2 * .pi { orbitAngle -= 2 * .pi }

        bounceVel.y -= 9.81 * dt
        bouncePos += bounceVel * dt
        if bouncePos.y < 0.75 {
            bouncePos.y = 0.75
            bounceVel.y = abs(bounceVel.y) < 1 ? 12 : -bounceVel.y * 0.85
        }

        let w = simd_length(spinRate)
        spin = simd_normalize(simd_quatf(angle: w * dt, axis: spinRate / w) * spin)

        let throttle: Float = (input.forward ? 1 : 0) - (input.back ? 1 : 0)
        let steer: Float = (input.left ? 1 : 0) - (input.right ? 1 : 0)
        cartSpeed += throttle * 12 * dt
        cartSpeed -= cartSpeed * 0.6 * dt
        cartYaw += steer * 1.6 * dt * max(-1, min(1, cartSpeed / 4))
        cartPos += SIMD3(-sin(cartYaw), 0, -cos(cartYaw)) * cartSpeed * dt
    }

    func snapshot(tick: UInt64, wallTime: Double) -> Snapshot {
        let orbitPos = SIMD3<Float>(cos(orbitAngle) * orbitRadius, 1, -40 + sin(orbitAngle) * orbitRadius)
        return Snapshot(tick: tick, wallTime: wallTime, boxes: [
            BoxState(position: orbitPos, orientation: simd_quatf(angle: -orbitAngle, axis: [0, 1, 0]),
                     halfExtents: [1.0, 0.8, 2.2], color: [0.80, 0.22, 0.18, 1]),
            BoxState(position: bouncePos, orientation: simd_quatf(angle: 0, axis: [0, 1, 0]),
                     halfExtents: [0.75, 0.75, 0.75], color: [0.95, 0.78, 0.25, 1]),
            BoxState(position: [-14, 4, -24], orientation: spin,
                     halfExtents: [1.5, 0.5, 2.5], color: [0.25, 0.55, 0.85, 1]),
            BoxState(position: cartPos, orientation: simd_quatf(angle: cartYaw, axis: [0, 1, 0]),
                     halfExtents: [0.9, 0.6, 2.0], color: [0.30, 0.75, 0.40, 1]),
        ])
    }
}
