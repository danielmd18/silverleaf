import Darwin

/// One monotonic time base shared by the sim and render threads, in seconds since first use.
nonisolated enum Clock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()
    private static let origin = mach_absolute_time()

    static func now() -> Double {
        let o = origin   // initialise before sampling, so the first call can't underflow
        return Double(mach_absolute_time() - o) * secondsPerTick
    }

    /// Precise sleep: mach_wait_until wakes within tens of microseconds, unlike Thread.sleep.
    static func sleep(until t: Double) {
        let o = origin
        mach_wait_until(o + UInt64(max(0, t) / secondsPerTick))
    }
}
