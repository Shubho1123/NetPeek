import Darwin

/// Samples NetPeek's own resource use (for the dropdown's stats footer) via
/// one `proc_pid_rusage` call, which reports both the physical memory
/// footprint and cumulative CPU time — the same footprint Activity Monitor
/// shows. CPU percentage is derived by the caller from the time delta.
enum SelfStats {

    struct Sample {
        /// Physical memory footprint in bytes (Activity Monitor "Memory").
        let footprintBytes: UInt64
        /// Cumulative CPU time (user + system) in nanoseconds.
        let cpuNanoseconds: UInt64
    }

    static func sample() -> Sample? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        guard result == 0 else { return nil }
        return Sample(
            footprintBytes: info.ri_phys_footprint,
            cpuNanoseconds: info.ri_user_time &+ info.ri_system_time)
    }
}
