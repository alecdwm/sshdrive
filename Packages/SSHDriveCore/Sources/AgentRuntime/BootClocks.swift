import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The two monotonic clocks `SystemAgentClock` reads, spelled once, and the boot they
/// count from.
///
/// Each platform's pair is one clock read without and with the time asleep. On Darwin they
/// are `CLOCK_UPTIME_RAW` and `CLOCK_MONOTONIC_RAW`, which are `mach_absolute_time` and
/// `mach_continuous_time`: `CLOCK_UPTIME_RAW` increments "in the same manner as
/// `CLOCK_MONOTONIC_RAW`, but ... does not increment while the system is asleep"
/// (clock_gettime(3)). On Linux they are `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME`. The pair
/// has to come from one family: the difference between the two is the time asleep only
/// because they tick together while the Mac is awake.
///
/// Both are system-wide and run from a point fixed at boot, not from the start of the
/// process, so a reading one run of the agent stores can be compared with the next run's
/// for as long as the Mac has not rebooted. `bootIdentifier` is what says whether it has.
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

    /// The boot both clocks count from: `kern.bootsessionuuid` on Darwin and
    /// `/proc/sys/kernel/random/boot_id` on Linux, each a UUID the kernel draws at boot.
    ///
    /// Not the boot time (`kern.boottime`, `btime` in `/proc/stat`). The kernel derives that
    /// from the wall clock, so it moves with every step of the wall clock, and a step across
    /// an agent restart would read as a reboot. A system that names no boot gets a UUID
    /// drawn once per process: its readings are compared within one run of the agent and
    /// never across a restart.
    static let bootIdentifier: String = readBootIdentifier() ?? UUID().uuidString

    private static func readBootIdentifier() -> String? {
        #if canImport(Darwin)
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
                return nil
            }
            var buffer = [UInt8](repeating: 0, count: size)
            let read = buffer.withUnsafeMutableBytes { raw -> Bool in
                sysctlbyname("kern.bootsessionuuid", raw.baseAddress, &size, nil, 0) == 0
            }
            guard read else { return nil }
            let text = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        #else
            guard
                let text = try? String(
                    contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)
            else { return nil }
        #endif
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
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
