//! `sshdrive-helper` - the tier 2 remote change-detection helper
//! (docs/design/change-detection.md).
//!
//! One static binary, uploaded to the server over the connection that is already open,
//! started from the same `sh -s` heartbeat wrapper as every other remote command
//! (docs/design/security.md), fed the root set on its stdin and writing NDJSON events
//! back on its stdout. It never listens on a socket, never runs detached, and exits when
//! its stdin closes or its pings stop, so a dropped connection leaves nothing behind.
//!
//! ```text
//! sshdrive-helper --version
//! sshdrive-helper watch --json --root <root> [--roots-from-stdin]
//!                       [--shallow P]… [--recursive P]… [--exclude P]…
//! sshdrive-helper sweep --root <root> [--since <epoch seconds>]
//!                       [--shallow P]… [--recursive P]… [--exclude P]…
//! ```

mod control;
mod fsmeta;
mod json;
mod limits;
mod paths;
mod proto;
mod sha256;
mod walk;

#[cfg(target_os = "linux")]
mod watch_inotify;
#[cfg(any(
    target_os = "freebsd",
    target_os = "macos",
    target_os = "netbsd",
    target_os = "openbsd",
    target_os = "dragonfly"
))]
mod watch_kqueue;

#[cfg(target_os = "linux")]
use watch_inotify as watcher_impl;
#[cfg(any(
    target_os = "freebsd",
    target_os = "macos",
    target_os = "netbsd",
    target_os = "openbsd",
    target_os = "dragonfly"
))]
use watch_kqueue as watcher_impl;

use crate::paths::RootSet;
use crate::proto::{Coalescer, Event};
use std::io::Write;
use std::path::PathBuf;
use std::time::{Duration, Instant};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

const OS: &str = std::env::consts::OS;
const ARCH: &str = std::env::consts::ARCH;

/// A heartbeat every 15 s; the helper exits after 60 s without one.
const HEARTBEAT: Duration = Duration::from_secs(15);
const PING_TIMEOUT: Duration = Duration::from_secs(60);

/// A batch bigger than this is not worth writing one line at a time: the agent's answer
/// to an overflow is a sweep, which is cheaper than a hundred thousand lines through an
/// exec channel that is also carrying the user's files.
const BATCH_CEILING: usize = 5_000;

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let code = run(&arguments);
    std::process::exit(code);
}

fn run(arguments: &[String]) -> i32 {
    match arguments.first().map(String::as_str) {
        Some("--version") | Some("-V") | Some("version") => {
            print!("{}", version_line());
            let _ = std::io::stdout().flush();
            0
        }
        Some("--help") | Some("-h") | Some("help") | None => {
            print!("{}", USAGE);
            0
        }
        Some("watch") => match Options::parse(&arguments[1..]) {
            Ok(options) => watch(options),
            Err(message) => fail(&message),
        },
        Some("sweep") => match Options::parse(&arguments[1..]) {
            Ok(options) => sweep(options),
            Err(message) => fail(&message),
        },
        Some(other) => fail(&format!("unknown subcommand {other}")),
    }
}

const USAGE: &str = "sshdrive-helper - SSH Drive remote change detection\n\
    \n\
    sshdrive-helper --version\n\
    sshdrive-helper watch --json --root <dir> [--roots-from-stdin]\n\
    \x20                      [--shallow P]... [--recursive P]... [--exclude P]...\n\
    sshdrive-helper sweep --root <dir> [--since <epoch>] [--shallow P]...\n";

/// The agent's verification fallback is size plus this line, so it has to identify the
/// exact bytes that are answering. The digest is of the running executable, computed at
/// call time: a constant compiled in could not be the hash of the file that contains
/// it.
fn version_line() -> String {
    let digest = sha256::own_executable()
        .and_then(|path| sha256::file(&path))
        .unwrap_or_else(|| "unknown".into());
    format!("sshdrive-helper {VERSION} {OS}/{ARCH} sha256={digest}\n")
}

fn fail(message: &str) -> i32 {
    let _ = writeln!(std::io::stderr(), "sshdrive-helper: {message}");
    2
}

struct Options {
    root: PathBuf,
    roots: RootSet,
    from_stdin: bool,
    since: Option<i64>,
    ping_timeout: Duration,
}

impl Options {
    fn parse(arguments: &[String]) -> Result<Options, String> {
        let mut options = Options {
            root: PathBuf::new(),
            roots: RootSet::default(),
            from_stdin: false,
            since: None,
            ping_timeout: PING_TIMEOUT,
        };
        let mut index = 0;
        while index < arguments.len() {
            let argument = arguments[index].as_str();
            let mut value = || -> Result<String, String> {
                index += 1;
                arguments
                    .get(index)
                    .cloned()
                    .ok_or_else(|| format!("{argument} needs a value"))
            };
            match argument {
                // Accepted and ignored: the agent passes it because the command line
                // is fixed, and a future non-JSON mode would be a new flag.
                "--json" => {}
                "--roots-from-stdin" => options.from_stdin = true,
                "--root" => options.root = PathBuf::from(value()?),
                "--shallow" => options.roots.shallow.push(value()?.into_bytes()),
                "--recursive" => options.roots.recursive.push(value()?.into_bytes()),
                "--exclude" => options.roots.excluded.push(value()?.into_bytes()),
                "--since" => {
                    options.since = Some(value()?.parse().map_err(|_| "--since wants seconds".to_string())?)
                }
                "--ping-timeout" => {
                    let seconds: u64 =
                        value()?.parse().map_err(|_| "--ping-timeout wants seconds".to_string())?;
                    options.ping_timeout = Duration::from_secs(seconds);
                }
                other => return Err(format!("unknown option {other}")),
            }
            index += 1;
        }
        if options.root.as_os_str().is_empty() {
            return Err("--root is required".into());
        }
        if !options.root.is_absolute() {
            return Err("--root must be absolute".into());
        }
        Ok(options)
    }
}

fn sweep(options: Options) -> i32 {
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    match write_sweep(&options, &mut out) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

/// `sweep_start`, a line for each hit, an `unreadable` line for each directory the walk
/// looked at nothing under, once each and in byte order, and `sweep_end` with the number
/// of hits. What is below such a directory is unknown, not unchanged, and without the
/// line a reader could not tell the two apart (`SQ-093`).
fn write_sweep(options: &Options, out: &mut impl Write) -> std::io::Result<()> {
    let mut walk_options = walk::SweepOptions::new(&options.root, &options.roots);
    walk_options.since = options.since;
    let _ = out.write_all(
        Event::SweepStart { server_time: fsmeta::now_seconds() }.line().as_bytes(),
    );
    let mut unreadable = Vec::new();
    let events = walk::sweep_collecting(&walk_options, &mut || {}, &mut unreadable);
    let mut count = 0;
    for event in &events {
        if matches!(event, Event::Change { .. }) {
            count += 1;
        }
        out.write_all(event.line().as_bytes())?;
    }
    unreadable.sort();
    unreadable.dedup();
    for path in unreadable {
        out.write_all(Event::Unreadable { path }.line().as_bytes())?;
    }
    let _ = out.write_all(Event::SweepEnd { count }.line().as_bytes());
    let _ = out.flush();
    Ok(())
}

fn watch(options: Options) -> i32 {
    // Before the watcher is made: the kqueue build sizes its watch set from the limit.
    limits::raise();
    let mut watcher = match watcher_impl::Watcher::new(&options.root) {
        Ok(watcher) => watcher,
        Err(error) => {
            emit(&Event::Error { message: format!("could not start the watcher: {error}") });
            return 1;
        }
    };

    let control = control::Control::new(options.ping_timeout);
    if options.from_stdin {
        control.spawn_reader(std::io::stdin());
    }

    let mut heartbeat = Heartbeat::new(HEARTBEAT);
    watcher.set_roots(
        RootSet {
            shallow: options.roots.shallow.clone(),
            recursive: options.roots.recursive.clone(),
            excluded: options.roots.excluded.clone(),
        },
        &mut || {
            heartbeat.beat();
        },
    );

    emit(&Event::Ready {
        version: VERSION,
        os: OS,
        arch: ARCH,
        mechanism: watcher_impl::MECHANISM,
        roots: options.roots.len(),
    });

    loop {
        // Two independent reasons to stop, and both mean the agent is gone: silence past
        // the timeout, and EOF on stdin. Neither depends on sshd noticing anything.
        if options.from_stdin && control.expired() {
            return 0;
        }
        if let Some(roots) = control.take_roots() {
            watcher.set_roots(roots, &mut || {
                heartbeat.beat();
            });
        }
        if let Some(complaint) = control.take_complaint() {
            emit(&Event::Error { message: complaint });
        }

        let mut batch = Coalescer::new();
        watcher.poll(Duration::from_millis(250), &mut batch, &mut || {
            heartbeat.beat();
        });
        if !batch.is_empty() {
            if batch.len() > BATCH_CEILING {
                let mut replacement = Coalescer::new();
                replacement.push_overflow(format!("{} events in one batch", batch.len()));
                batch = replacement;
            }
            for event in batch.drain() {
                if !write_line(&event.line()) {
                    return 0;
                }
            }
        }

        if !heartbeat.beat() {
            return 0;
        }
    }
}

/// The helper's proof of life: a heartbeat line every `interval`, written from the main
/// loop and from inside every walk the watcher makes, through one shared clock.
///
/// A walk of a large tree can take longer than the 60 s of silence after which the agent
/// gives up on the helper, and the main loop does not run while one is in progress. The
/// walk calls back into `beat` instead of a second thread writing on a timer: the
/// watcher's events are queued in a `Coalescer` and written by the main loop, on this
/// same thread, so a heartbeat written mid-walk is one whole line between two others.
struct Heartbeat {
    interval: Duration,
    last: Instant,
}

impl Heartbeat {
    fn new(interval: Duration) -> Heartbeat {
        Heartbeat { interval, last: Instant::now() }
    }

    /// True when a heartbeat is due, which also counts it as sent.
    fn due(&mut self) -> bool {
        if self.last.elapsed() < self.interval {
            return false;
        }
        self.last = Instant::now();
        true
    }

    /// Writes a heartbeat if one is due. False when the far end is gone; a walk ignores
    /// that and the main loop stops on it.
    fn beat(&mut self) -> bool {
        !self.due() || write_line(&Event::Heartbeat { t: fsmeta::now_seconds() }.line())
    }
}

fn emit(event: &Event) {
    write_line(&event.line());
}

/// False when the far end is gone. Every caller then returns rather than looping on a
/// broken pipe: the agent has closed the channel, and there is nothing left to report to.
fn write_line(line: &str) -> bool {
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    out.write_all(line.as_bytes()).is_ok() && out.flush().is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    /// A scratch directory that is removed when the test that made it ends, passing or
    /// panicking.
    struct Temp(PathBuf);

    impl Temp {
        fn new(name: &str) -> Temp {
            let mut path = std::env::temp_dir();
            path.push(format!("sshdrive-helper-main-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Temp(path)
        }
    }

    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn the_version_line_is_one_line_naming_the_target_and_a_digest() {
        let line = version_line();
        assert_eq!(line.matches('\n').count(), 1);
        assert!(line.starts_with(&format!("sshdrive-helper {VERSION} {OS}/{ARCH} sha256=")), "{line}");
        let digest = line.trim().rsplit('=').next().unwrap();
        assert_eq!(digest.len(), 64, "{line}");
        assert!(digest.chars().all(|c| c.is_ascii_hexdigit()), "{line}");
    }

    #[test]
    fn the_digest_is_of_the_running_binary() {
        let path = sha256::own_executable().unwrap();
        let expected = sha256::file(&path).unwrap();
        assert!(version_line().contains(&expected));
    }

    #[test]
    fn options_require_an_absolute_root() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(Options::parse(&args(&["--json"])).is_err());
        assert!(Options::parse(&args(&["--root", "relative"])).is_err());
        let parsed = Options::parse(&args(&[
            "--json",
            "--root",
            "/srv/share",
            "--roots-from-stdin",
            "--shallow",
            "a",
            "--recursive",
            "pin",
            "--exclude",
            "pin/big",
        ]))
        .unwrap();
        assert_eq!(parsed.root, PathBuf::from("/srv/share"));
        assert!(parsed.from_stdin);
        assert_eq!(parsed.roots.shallow, vec![b"a".to_vec()]);
        assert_eq!(parsed.roots.recursive, vec![b"pin".to_vec()]);
        assert_eq!(parsed.roots.excluded, vec![b"pin/big".to_vec()]);
    }

    #[test]
    fn a_heartbeat_comes_due_once_per_interval() {
        let mut heartbeat = Heartbeat::new(Duration::from_secs(15));
        assert!(!heartbeat.due());
        heartbeat.last = Instant::now() - Duration::from_secs(16);
        assert!(heartbeat.due());
        assert!(!heartbeat.due());
    }

    /// The watcher's walk of a new root set is where the heartbeat has to come from while
    /// it runs, and one sent from there restarts the main loop's interval rather than
    /// being followed by a second straight after.
    #[test]
    fn the_watcher_offers_a_heartbeat_while_it_walks_a_root_set() {
        let temp = Temp::new("heartbeat");
        let root = &temp.0;
        for i in 0..5 {
            std::fs::create_dir_all(root.join(format!("d{i}/e{i}"))).unwrap();
        }
        let mut watcher = watcher_impl::Watcher::new(root).unwrap();
        let roots = || RootSet { recursive: vec![Vec::new()], ..Default::default() };

        let mut every_time = Heartbeat::new(Duration::ZERO);
        let mut beats = 0;
        watcher.set_roots(roots(), &mut || {
            if every_time.due() {
                beats += 1;
            }
        });
        // Eleven directories, ten of them also entries of their parents.
        assert!(beats >= 21, "{beats}");

        let mut heartbeat = Heartbeat::new(HEARTBEAT);
        heartbeat.last = Instant::now() - HEARTBEAT;
        let mut beats = 0;
        watcher.set_roots(roots(), &mut || {
            if heartbeat.due() {
                beats += 1;
            }
        });
        assert_eq!(beats, 1);
        assert!(!heartbeat.due());
    }

    // J16: the root set exactly as the agent sends it, on both of its routes.

    /// A scratch tree with a pinned directory and an excluded subtree in it.
    fn pinned_tree(name: &str) -> Temp {
        let temp = Temp::new(name);
        std::fs::create_dir_all(temp.0.join("media/raw/2023")).unwrap();
        temp
    }

    /// The (op, path) pairs the watcher reports within about a second.
    fn changes(watcher: &mut watcher_impl::Watcher) -> Vec<(String, String)> {
        let mut out = Coalescer::new();
        for _ in 0..20 {
            watcher.poll(Duration::from_millis(50), &mut out, &mut || {});
            if !out.is_empty() {
                break;
            }
        }
        watcher.poll(Duration::from_millis(50), &mut out, &mut || {});
        out.drain()
            .into_iter()
            .filter_map(|event| match event {
                Event::Change { op, path, .. } => {
                    Some((op.name().to_string(), String::from_utf8_lossy(&path).into_owned()))
                }
                _ => None,
            })
            .collect()
    }

    /// A write two levels inside the exclusion reports nothing, and one beside it in the
    /// pinned directory is reported. The kqueue build's first poll runs its content sweep
    /// over the new roots, which is drained before the writes.
    fn expect_the_exclusion_applied(root: &Path, roots: RootSet) {
        let mut watcher = watcher_impl::Watcher::new(root).unwrap();
        watcher.set_roots(roots, &mut || {});
        watcher.poll(Duration::from_millis(50), &mut Coalescer::new(), &mut || {});
        std::fs::write(root.join("media/raw/2023/clip.mov"), b"take one").unwrap();
        let seen = changes(&mut watcher);
        assert!(seen.is_empty(), "inside the exclusion: {seen:?}");
        std::fs::write(root.join("media/notes.txt"), b"first").unwrap();
        let seen = changes(&mut watcher);
        assert!(seen.iter().any(|(_, path)| path == "media/notes.txt"), "beside it: {seen:?}");
    }

    /// The control line byte for byte as `HelperControl.rootsLine` writes it for a pin on
    /// `media` with `media/raw` excluded: keys sorted, `/` escaped, the location root as
    /// the empty string, and every path relative to the location root and bare.
    #[test]
    fn the_agents_roots_line_prunes_its_exclusion() {
        let tree = pinned_tree("roots-line");
        let control = control::Control::new(PING_TIMEOUT);
        control.accept(
            br#"{"excluded":["media\/raw"],"op":"roots","recursive":["media"],"shallow":[""]}"#,
        );
        let roots = control.take_roots().expect("a root set");
        assert_eq!(roots.excluded, vec![b"media/raw".to_vec()]);
        expect_the_exclusion_applied(&tree.0, roots);
    }

    /// The same set on the argv, as `HelperStream.script` passes it where `mkfifo` fails
    /// and the helper starts with no stdin.
    #[test]
    fn the_agents_argv_prunes_its_exclusion() {
        let tree = pinned_tree("argv");
        let args: Vec<String> = [
            "--json",
            "--root",
            tree.0.to_str().unwrap(),
            "--shallow",
            "",
            "--recursive",
            "media",
            "--exclude",
            "media/raw",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let options = Options::parse(&args).unwrap();
        expect_the_exclusion_applied(&tree.0, options.roots);
    }

    #[test]
    fn an_unknown_option_is_refused_rather_than_ignored() {
        let args = vec!["--root".to_string(), "/x".to_string(), "--wat".to_string()];
        assert!(Options::parse(&args).is_err());
    }

    // J23: the `sweep` subcommand names every directory it could not read (SQ-093).

    /// Under a pinned `docs`, `docs/locked` refuses `readdir` and `docs/nosearch` can be
    /// read and not searched. The sweep writes every hit it could see, then one
    /// `unreadable` line for each of the two, in byte order, then `sweep_end` counting
    /// the hits alone.
    #[test]
    fn the_sweep_subcommand_names_every_directory_it_could_not_read() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = Temp::new("sweep-unreadable");
        for directory in ["docs/ok", "docs/locked", "docs/nosearch"] {
            std::fs::create_dir_all(temp.0.join(directory)).unwrap();
        }
        std::fs::write(temp.0.join("docs/ok/a.txt"), b"a").unwrap();
        std::fs::write(temp.0.join("docs/nosearch/b.txt"), b"b").unwrap();
        let modes = [("docs/locked", 0o000), ("docs/nosearch", 0o600)];
        let set = |directory: &str, mode: u32| {
            let permissions = std::fs::Permissions::from_mode(mode);
            std::fs::set_permissions(temp.0.join(directory), permissions).unwrap()
        };
        for (directory, mode) in modes {
            set(directory, mode);
        }
        let args: Vec<String> = ["--root", temp.0.to_str().unwrap(), "--recursive", "docs"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let mut out = Vec::new();
        let written = write_sweep(&Options::parse(&args).unwrap(), &mut out);
        for (directory, _) in modes {
            set(directory, 0o755);
        }
        written.unwrap();

        let out = String::from_utf8(out).unwrap();
        let lines: Vec<(String, String)> = out
            .lines()
            .map(|line| {
                let value = json::parse(line).expect(line);
                let field = |key: &str| {
                    value.get(key).and_then(json::Value::as_str).unwrap_or("").to_string()
                };
                (field("op"), field("path"))
            })
            .collect();
        let line = |op: &str, path: &str| (op.to_string(), path.to_string());
        let n = lines.len();
        assert!(n > 3, "{out}");
        assert_eq!(lines[0].0, "sweep_start", "{out}");
        assert_eq!(
            lines[n - 3..n - 1],
            [line("unreadable", "docs/locked"), line("unreadable", "docs/nosearch")],
            "{out}"
        );
        assert!(out.ends_with("{\"op\":\"sweep_end\",\"count\":5}\n"), "{out}");
        let mut hits: Vec<(String, String)> = lines[1..n - 3].to_vec();
        hits.sort();
        let expected = ["docs", "docs/locked", "docs/nosearch", "docs/ok", "docs/ok/a.txt"];
        assert_eq!(hits, expected.map(|path| line("modify", path)), "{out}");
    }
}
