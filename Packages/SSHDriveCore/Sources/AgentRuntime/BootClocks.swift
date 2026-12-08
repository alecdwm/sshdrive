import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The two monotonic clocks `SystemAgentClock` reads, spelled once.
///
/// Each platform's pair is one clock read without and with the time asleep. On Darwin they
/// are `CLOCK_UPTIME_RAW` and `CLOCK_MONOTONIC_RAW`, which are `mach_absolute_time` and
/// `mach_continuous_time`: `CLOCK_UPTIME_RAW` increments "in the same manner as
/// `CLOCK_MONOTONIC_RAW`, but ... does not increment while the system is asleep"
/// (clock_gettime(3)). On Linux they are `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME`. The pair
/// has to come from one family: the difference between the two is the time asleep only
/// because they tick together while the Mac is awake.
enum BootClocks {
    /// Seconds since boot, not counting time asleep.
    static func uptime() -> Double {
        #if canImport(Darwin)
            return seconds(CLOCK_UPTIME_RAW)
        #else
            return seconds(CLOCK_MONOTONIC)
        #endif
    }

    /// Seconds since boot, counting time asleep.
    static func continuous() -> Double {
        #if canImport(Darwin)
            return seconds(CLOCK_MONOTONIC_RAW)
        #else
            return seconds(CLOCK_BOOTTIME)
        #endif
    }

    private static func seconds(_ clock: clockid_t) -> Double {
        #if canImport(Darwin)
            return Double(clock_gettime_nsec_np(clock)) / 1_000_000_000
        #else
            var spec = timespec()
            clock_gettime(clock, &spec)
            return Double(spec.tv_sec) + Double(spec.tv_nsec) / 1_000_000_000
        #endif
    }
}
