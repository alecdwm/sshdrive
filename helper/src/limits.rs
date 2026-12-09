//! The descriptor limit (`SQ-092`).
//!
//! The kqueue build holds a descriptor open on every directory it watches, and a session
//! starts with a soft `RLIMIT_NOFILE` far below what the system allows: 256 in an ssh
//! session on macOS 27.2, whose hard limit is unlimited. So the helper raises the soft limit
//! once at startup, as far as the system lets it, and the kqueue build sizes its watch set
//! to what it got.

/// Raises the soft descriptor limit as far as the system allows, and returns how many
/// descriptors the process may hold.
pub fn raise() -> u64 {
    let Some((soft, hard)) = read() else { return FALLBACK };
    let ceiling = ceiling();
    let wanted = hard.min(ceiling);
    if wanted > soft && write(wanted, hard) {
        return wanted;
    }
    soft.min(ceiling)
}

/// How many descriptors the process may hold, as the limit stands.
#[cfg_attr(target_os = "linux", allow(dead_code))] // the kqueue build sizes its watch set from it
pub fn current() -> u64 {
    match read() {
        Some((soft, _)) => soft.min(ceiling()),
        None => FALLBACK,
    }
}

/// Assumed when `getrlimit` fails: the soft limit an ssh session starts with on macOS.
const FALLBACK: u64 = 256;

/// The soft and hard limits, `RLIM_INFINITY` read as `u64::MAX`.
// `rlim_t` is signed on FreeBSD and unsigned elsewhere, so each cast here and in `write`
// is needed on some platform and redundant on another.
#[allow(clippy::unnecessary_cast)]
fn read() -> Option<(u64, u64)> {
    let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return None;
    }
    let as_u64 = |value: libc::rlim_t| -> u64 {
        if value == libc::RLIM_INFINITY {
            u64::MAX
        } else {
            value as u64
        }
    };
    Some((as_u64(limit.rlim_cur), as_u64(limit.rlim_max)))
}

#[allow(clippy::unnecessary_cast)]
fn write(soft: u64, hard: u64) -> bool {
    let as_rlim = |value: u64| -> libc::rlim_t {
        if value == u64::MAX || value > libc::RLIM_INFINITY as u64 {
            libc::RLIM_INFINITY
        } else {
            value as libc::rlim_t
        }
    };
    let limit = libc::rlimit { rlim_cur: as_rlim(soft), rlim_max: as_rlim(hard) };
    unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) == 0 }
}

/// The most descriptors one process may hold whatever its limit says. On macOS
/// `setrlimit` accepts any soft limit up to the hard one, `RLIM_INFINITY` included, and
/// `open` still stops at `kern.maxfilesperproc` (`SQ-092`); FreeBSD clamps the limit to
/// it. Elsewhere the hard limit is the whole answer.
#[cfg(any(target_os = "macos", target_os = "freebsd"))]
fn ceiling() -> u64 {
    let mut value: libc::c_int = 0;
    let mut size = std::mem::size_of::<libc::c_int>();
    let name = b"kern.maxfilesperproc\0";
    let found = unsafe {
        libc::sysctlbyname(
            name.as_ptr() as *const libc::c_char,
            &mut value as *mut libc::c_int as *mut libc::c_void,
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if found == 0 && value > 0 {
        value as u64
    } else {
        u64::MAX
    }
}

#[cfg(not(any(target_os = "macos", target_os = "freebsd")))]
fn ceiling() -> u64 {
    u64::MAX
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The soft limit ends at the hard one or at the system's ceiling, whichever is
    /// lower, and raising it twice changes nothing the second time.
    #[test]
    fn the_soft_limit_is_raised_as_far_as_the_system_allows() {
        let (_, hard) = read().unwrap();
        let raised = raise();
        assert_eq!(raised, hard.min(ceiling()));
        assert_eq!(current(), raised);
        assert_eq!(raise(), raised);
    }
}
