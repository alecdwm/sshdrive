//! The sweep, and the directory walk the watchers use to establish watches.
//!
//! A sweep does the job of the agent's `find` sweep with size, mtime and inode included,
//! so no follow-up `stat`s are needed (docs/design/change-detection.md), and collects
//! every directory under which it looked at nothing. It is what the `sweep` subcommand
//! writes, the kqueue build's 60 s content sweep, which is the only thing on that
//! platform that sees an in-place edit, and how the inotify build reports what a
//! directory that appears inside a recursive root already holds. The agent runs `find`,
//! never the subcommand.
//!
//! Two rules it shares with the `find` sweep and with everything else here: the window is a
//! **ctime** comparison, because ctime moves on `chmod`, `chown` and on writes that
//! preserve mtime and mtime does not; and a symlink is never followed, so a directory
//! swapped for a link to `/etc` yields the link and nothing under it
//! (docs/design/security.md).

use crate::fsmeta::{self, Stat};
use crate::paths::{self, RootSet};
use crate::proto::{Coalescer, Event, Meta, Op};
use std::path::Path;
use std::time::Duration;

/// How often a watcher tries again each directory it could not watch, or could not read
/// in full, for want of permission (`SQ-091`). The mode coming back raises nothing it can
/// rely on: nothing watches a directory whose watch was refused, and a directory above a
/// watched one regaining search permission raises no event on the watch below it.
pub const RETRY_INTERVAL: Duration = Duration::from_secs(15);

/// Whether the directory at `absolute` can be read and searched now, which the agent's
/// listing of it needs: it opens, and looking a name up in it, its first entry or `.`
/// when it has none, does not fail for want of permission. Both watchers ask this
/// before reporting a directory they could not read as `rescan`, and ask the open and
/// the lookup themselves rather than `access(2)`, which need not agree with what a
/// sandbox policy, an LSM or a network filesystem refuses at the open (`SQ-094`).
pub fn can_list(absolute: &Path) -> bool {
    let Ok(mut entries) = std::fs::read_dir(absolute) else {
        return false;
    };
    let probe = match entries.next() {
        Some(Ok(entry)) => entry.path(),
        Some(Err(_)) => return false,
        None => absolute.join("."),
    };
    !matches!(
        std::fs::symlink_metadata(probe),
        Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied
    )
}

pub struct SweepOptions<'a> {
    pub root: &'a Path,
    pub roots: &'a RootSet,
    /// Report only entries whose ctime is at or after this. `None` sweeps everything,
    /// which is the agent's full sweep.
    pub since: Option<i64>,
    /// A ceiling on how many entries one sweep reports, so a pathological tree cannot
    /// make the helper hold the channel for minutes. Reaching it is an overflow, and the
    /// agent's answer to an overflow is a sweep of its own.
    pub limit: usize,
}

impl<'a> SweepOptions<'a> {
    pub fn new(root: &'a Path, roots: &'a RootSet) -> Self {
        SweepOptions { root, roots, since: None, limit: 200_000 }
    }
}

/// One sweep, as a list of events ready to write, adding to `unreadable` every directory
/// it could not read or search, under which it looked at nothing (`SQ-093`): a root
/// behind a directory the account cannot search, a directory `readdir` refuses, and one
/// whose entries all refuse `lstat`. The `sweep` subcommand wraps the events in
/// `sweep_start` / `sweep_end`.
///
/// `tick` is called at every directory and every entry the sweep reads. A walk of a
/// large tree can outlast the agent's 60 s silence limit, and the watcher runs its walks
/// on the thread that writes the heartbeat, so the walk hands that thread a chance to
/// write one. `tick` is called far more often than a heartbeat is due and has to be
/// cheap: deciding whether one is due is the caller's job.
pub fn sweep_collecting(
    options: &SweepOptions,
    tick: &mut dyn FnMut(),
    unreadable: &mut Vec<Vec<u8>>,
) -> Vec<Event> {
    let mut out = Coalescer::new();
    let mut budget = options.limit;
    for root in &options.roots.shallow {
        walk(options, root, false, &mut out, &mut budget, tick, unreadable);
    }
    for root in &options.roots.recursive {
        walk(options, root, true, &mut out, &mut budget, tick, unreadable);
    }
    if budget == 0 {
        out.push_overflow("the sweep hit its entry limit");
    }
    out.drain()
}

/// Every directory under `start`, for the watcher to put a watch on. Symlinks are never
/// descended, which is what keeps the watch set inside the root, and a recursive walk
/// prunes the subtree of every exclusion inside `start` (`RootSet::prunes`). `start`
/// itself is never pruned: it is a root, or a directory the caller has found the
/// recursive watch reaches. `tick` is called at every directory and every entry, as in
/// `sweep_collecting`.
///
/// A directory the walk cannot `lstat` for want of search permission on the one above
/// it is still in the list, and nothing under it is: the watch on it is refused like
/// the watch on a directory without read permission, and the watcher tries it again
/// (`RETRY_INTERVAL`).
pub fn directories_under(
    root: &Path,
    start: &[u8],
    roots: &RootSet,
    recursive: bool,
    tick: &mut dyn FnMut(),
) -> Vec<Vec<u8>> {
    let mut found = Vec::new();
    let mut stack = vec![start.to_vec()];
    while let Some(current) = stack.pop() {
        tick();
        let absolute = paths::absolute(root, &current);
        match std::fs::symlink_metadata(&absolute) {
            Ok(metadata) if metadata.is_dir() => found.push(current.clone()),
            Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
                found.push(current.clone());
                continue;
            }
            _ => continue,
        }
        if !recursive && current != start {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&absolute) else { continue };
        for entry in entries.flatten() {
            tick();
            let name = entry.file_name();
            let name = std::os::unix::ffi::OsStrExt::as_bytes(name.as_os_str()).to_vec();
            if paths::is_ignored(&name) {
                continue;
            }
            let child = paths::join(&current, &name);
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() && !kind.is_symlink() && recursive && !roots.prunes(start, &child) {
                stack.push(child);
            }
        }
    }
    found
}

fn walk(
    options: &SweepOptions,
    start: &[u8],
    recursive: bool,
    out: &mut Coalescer,
    budget: &mut usize,
    tick: &mut dyn FnMut(),
    unreadable: &mut Vec<Vec<u8>>,
) {
    let denied = |error: &std::io::Error| error.kind() == std::io::ErrorKind::PermissionDenied;
    let mut stack = vec![start.to_vec()];
    while let Some(current) = stack.pop() {
        tick();
        if *budget == 0 {
            return;
        }
        let absolute = paths::absolute(options.root, &current);
        let metadata = match std::fs::symlink_metadata(&absolute) {
            Ok(metadata) => metadata,
            Err(error) => {
                if denied(&error) {
                    unreadable.push(current);
                }
                continue;
            }
        };
        let stat = fsmeta::from_metadata(&metadata);
        if !stat.is_dir || stat.is_symlink {
            continue;
        }
        // The directory itself: its ctime moves on a create, a delete or a rename inside
        // it, which is the only evidence a poll-free tier has that something was removed.
        report(options, &current, &stat, out, budget);
        let entries = match std::fs::read_dir(&absolute) {
            Ok(entries) => entries,
            Err(error) => {
                if denied(&error) {
                    unreadable.push(current);
                }
                continue;
            }
        };
        let mut searchable = true;
        for entry in entries.flatten() {
            tick();
            if *budget == 0 {
                return;
            }
            let name = entry.file_name();
            let name = std::os::unix::ffi::OsStrExt::as_bytes(name.as_os_str()).to_vec();
            if paths::is_ignored(&name) {
                continue;
            }
            let child = paths::join(&current, &name);
            // `find -path … -prune` in the recursive invocation, which prints neither the
            // excluded directory nor anything under it. The shallow invocation takes no
            // prunes.
            if recursive && options.roots.prunes(start, &child) {
                continue;
            }
            let metadata = entry.metadata().or_else(|_| std::fs::symlink_metadata(entry.path()));
            let metadata = match metadata {
                Ok(metadata) => metadata,
                Err(error) => {
                    // Without search permission every entry refuses its `lstat`.
                    if denied(&error) && searchable {
                        searchable = false;
                        unreadable.push(current.clone());
                    }
                    continue;
                }
            };
            let metadata = match std::fs::symlink_metadata(entry.path()) {
                Ok(m) => m,
                Err(_) => metadata,
            };
            if fsmeta::is_special(&metadata) {
                continue;
            }
            let child_stat = fsmeta::from_metadata(&metadata);
            if child_stat.is_dir && !child_stat.is_symlink {
                if recursive {
                    stack.push(child);
                    continue;
                }
                // A shallow root reports its immediate subdirectories but does not
                // descend, which is exactly `find -maxdepth 1` at tier 1.
                report(options, &child, &child_stat, out, budget);
                continue;
            }
            report(options, &child, &child_stat, out, budget);
        }
    }
}

fn report(options: &SweepOptions, path: &[u8], stat: &Stat, out: &mut Coalescer, budget: &mut usize) {
    if let Some(since) = options.since {
        if stat.ctime < since {
            return;
        }
    }
    if path.is_empty() {
        // The location root has no row of its own to rewrite; a change in it is reported
        // through its children.
        return;
    }
    if !paths::is_well_formed(path) {
        return;
    }
    out.push(Op::Modify, path.to_vec(), stat.meta.clone());
    *budget = budget.saturating_sub(1);
}

/// A sweep hit carries everything, so nothing needs a follow-up `stat`. Kept as a
/// function so the test and the caller agree on what "complete" means.
#[allow(dead_code)] // asserted by the sweep tests; the agent makes the same check in Swift
pub fn is_complete(meta: &Meta) -> bool {
    meta.size.is_some() && meta.mtime_ns.is_some() && meta.inode.is_some() && meta.mode.is_some()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::Event;
    use std::fs;

    struct Temp(std::path::PathBuf);

    impl Temp {
        fn new(name: &str) -> Temp {
            let mut path = std::env::temp_dir();
            path.push(format!("sshdrive-helper-test-{}-{}", name, std::process::id()));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Temp(path)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// A sweep nothing waits on a heartbeat from, keeping only its events.
    fn sweep(options: &SweepOptions) -> Vec<Event> {
        sweep_collecting(options, &mut || {}, &mut Vec::new())
    }

    fn paths_of(events: &[Event]) -> Vec<String> {
        let mut out: Vec<String> = events
            .iter()
            .filter_map(|e| match e {
                Event::Change { path, .. } => Some(String::from_utf8_lossy(path).into_owned()),
                _ => None,
            })
            .collect();
        out.sort();
        out
    }

    #[test]
    fn a_shallow_root_is_one_level_and_a_recursive_root_is_all_of_it() {
        let temp = Temp::new("depth");
        fs::create_dir_all(temp.path().join("flat/deep")).unwrap();
        fs::write(temp.path().join("flat/a.txt"), b"a").unwrap();
        fs::write(temp.path().join("flat/deep/b.txt"), b"b").unwrap();

        let shallow = RootSet { shallow: vec![b"flat".to_vec()], ..Default::default() };
        let events = sweep(&SweepOptions::new(temp.path(), &shallow));
        assert_eq!(paths_of(&events), vec!["flat", "flat/a.txt", "flat/deep"]);

        let recursive = RootSet { recursive: vec![b"flat".to_vec()], ..Default::default() };
        let events = sweep(&SweepOptions::new(temp.path(), &recursive));
        assert_eq!(
            paths_of(&events),
            vec!["flat", "flat/a.txt", "flat/deep", "flat/deep/b.txt"]
        );
    }

    #[test]
    fn every_hit_carries_size_mtime_and_inode_so_no_stat_follows() {
        let temp = Temp::new("complete");
        fs::write(temp.path().join("f.txt"), b"hello").unwrap();
        let roots = RootSet { shallow: vec![Vec::new()], ..Default::default() };
        let events = sweep(&SweepOptions::new(temp.path(), &roots));
        let hit = events
            .iter()
            .find_map(|e| match e {
                Event::Change { path, meta, .. } if path == b"f.txt" => Some(meta.clone()),
                _ => None,
            })
            .expect("f.txt");
        assert!(is_complete(&hit));
        assert_eq!(hit.size, Some(5));
        assert_eq!(hit.kind, Some("f"));
    }

    #[test]
    fn the_window_is_a_ctime_comparison() {
        let temp = Temp::new("window");
        fs::write(temp.path().join("old.txt"), b"old").unwrap();
        let roots = RootSet { shallow: vec![Vec::new()], ..Default::default() };
        let mut options = SweepOptions::new(temp.path(), &roots);
        options.since = Some(fsmeta::now_seconds() + 60);
        assert!(paths_of(&sweep(&options)).is_empty());
        options.since = Some(0);
        assert!(paths_of(&sweep(&options)).contains(&"old.txt".to_string()));
    }

    #[test]
    fn the_ignore_list_applies_to_the_sweep_too() {
        let temp = Temp::new("ignore");
        fs::write(temp.path().join(".sshdrive-upload-aabbccdd-1"), b"x").unwrap();
        fs::write(temp.path().join("keep.txt"), b"x").unwrap();
        let roots = RootSet { shallow: vec![Vec::new()], ..Default::default() };
        assert_eq!(paths_of(&sweep(&SweepOptions::new(temp.path(), &roots))), vec!["keep.txt"]);
    }

    #[test]
    fn an_excluded_subtree_is_pruned() {
        let temp = Temp::new("excluded");
        fs::create_dir_all(temp.path().join("pin/big")).unwrap();
        fs::write(temp.path().join("pin/big/huge.bin"), b"x").unwrap();
        fs::write(temp.path().join("pin/small.txt"), b"x").unwrap();
        let roots = RootSet {
            recursive: vec![b"pin".to_vec()],
            excluded: vec![b"pin/big".to_vec()],
            ..Default::default()
        };
        assert_eq!(paths_of(&sweep(&SweepOptions::new(temp.path(), &roots))), vec!["pin", "pin/small.txt"]);
    }

    /// A directory inside an excluded subtree can be a root of its own: one opened in
    /// Finder is a shallow root, and one re-pinned there a recursive one. Each is swept
    /// as a root, and the pin's walk still skips the subtree.
    #[test]
    fn a_root_inside_an_excluded_subtree_is_swept_as_a_root() {
        let temp = Temp::new("rooted-exclusion");
        fs::create_dir_all(temp.path().join("pin/big/2026/q1")).unwrap();
        fs::create_dir_all(temp.path().join("pin/big/2025")).unwrap();
        fs::write(temp.path().join("pin/big/opened.txt"), b"x").unwrap();
        fs::write(temp.path().join("pin/big/2025/old.bin"), b"x").unwrap();
        fs::write(temp.path().join("pin/big/2026/q1/new.bin"), b"x").unwrap();
        fs::write(temp.path().join("pin/small.txt"), b"x").unwrap();
        let roots = RootSet {
            shallow: vec![b"pin/big".to_vec()],
            recursive: vec![b"pin".to_vec(), b"pin/big/2026".to_vec()],
            excluded: vec![b"pin/big".to_vec()],
        };
        assert_eq!(
            paths_of(&sweep(&SweepOptions::new(temp.path(), &roots))),
            vec![
                "pin",
                "pin/big",
                "pin/big/2025",
                "pin/big/2026",
                "pin/big/2026/q1",
                "pin/big/2026/q1/new.bin",
                "pin/big/opened.txt",
                "pin/small.txt",
            ]
        );
    }

    #[test]
    fn a_symlinked_directory_is_a_leaf_and_is_never_descended() {
        let temp = Temp::new("symlink");
        fs::create_dir_all(temp.path().join("real")).unwrap();
        fs::write(temp.path().join("real/secret.txt"), b"x").unwrap();
        std::os::unix::fs::symlink(temp.path().join("real"), temp.path().join("link")).unwrap();
        let roots = RootSet { recursive: vec![Vec::new()], ..Default::default() };
        let listed = paths_of(&sweep(&SweepOptions::new(temp.path(), &roots)));
        assert!(listed.contains(&"link".to_string()));
        assert!(!listed.iter().any(|p| p.starts_with("link/")), "{listed:?}");
        assert!(listed.contains(&"real/secret.txt".to_string()));
    }

    #[test]
    fn a_fifo_is_not_reported_at_all() {
        let temp = Temp::new("special");
        let fifo = temp.path().join("pipe");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // Skipped where mkfifo is not permitted; the assertion below still holds.
        unsafe { libc::mkfifo(c.as_ptr(), 0o600) };
        fs::write(temp.path().join("f.txt"), b"x").unwrap();
        let roots = RootSet { shallow: vec![Vec::new()], ..Default::default() };
        let listed = paths_of(&sweep(&SweepOptions::new(temp.path(), &roots)));
        assert!(!listed.contains(&"pipe".to_string()), "{listed:?}");
        assert!(listed.contains(&"f.txt".to_string()));
    }

    #[test]
    fn the_entry_limit_becomes_an_overflow_rather_than_a_long_silence() {
        let temp = Temp::new("limit");
        for i in 0..20 {
            fs::write(temp.path().join(format!("f{i}.txt")), b"x").unwrap();
        }
        let roots = RootSet { shallow: vec![Vec::new()], ..Default::default() };
        let mut options = SweepOptions::new(temp.path(), &roots);
        options.limit = 5;
        let events = sweep(&options);
        assert!(events.iter().any(|e| matches!(e, Event::Overflow { .. })));
    }

    #[test]
    fn both_walks_tick_at_every_directory_and_every_entry() {
        let temp = Temp::new("tick");
        fs::create_dir_all(temp.path().join("a/b/c")).unwrap();
        fs::write(temp.path().join("a/f.txt"), b"x").unwrap();
        fs::write(temp.path().join("a/b/g.txt"), b"x").unwrap();
        // Three directories (a, a/b, a/b/c) and four entries (f.txt and b in a, g.txt and
        // c in a/b).
        let mut ticks = 0;
        directories_under(temp.path(), b"a", &RootSet::default(), true, &mut || ticks += 1);
        assert_eq!(ticks, 7);

        let roots = RootSet { recursive: vec![b"a".to_vec()], ..Default::default() };
        let mut ticks = 0;
        let options = SweepOptions::new(temp.path(), &roots);
        sweep_collecting(&options, &mut || ticks += 1, &mut Vec::new());
        assert_eq!(ticks, 7);
    }

    #[test]
    fn directories_under_finds_what_the_watcher_must_watch() {
        let temp = Temp::new("dirs");
        fs::create_dir_all(temp.path().join("a/b/c")).unwrap();
        fs::create_dir_all(temp.path().join("a/skip")).unwrap();
        fs::write(temp.path().join("a/f.txt"), b"x").unwrap();
        let roots = RootSet { excluded: vec![b"a/skip".to_vec()], ..Default::default() };
        let mut found = directories_under(temp.path(), b"a", &roots, true, &mut || {})
            .into_iter()
            .map(|p| String::from_utf8_lossy(&p).into_owned())
            .collect::<Vec<_>>();
        found.sort();
        assert_eq!(found, vec!["a", "a/b", "a/b/c"]);

        let flat = directories_under(temp.path(), b"a", &roots, false, &mut || {});
        assert_eq!(flat.len(), 1);
    }

    /// `a/b` can be read and not searched: the walk sees `a/b/c` in it and cannot
    /// `lstat` it, and lists it for a watch the watcher will be refused and try again.
    #[test]
    fn a_directory_the_walk_cannot_reach_is_listed_and_not_descended() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = Temp::new("unreachable");
        fs::create_dir_all(temp.path().join("a/b/c/d")).unwrap();
        let b = temp.path().join("a/b");
        fs::set_permissions(&b, fs::Permissions::from_mode(0o644)).unwrap();
        let found = directories_under(temp.path(), b"a", &RootSet::default(), true, &mut || {});
        fs::set_permissions(&b, fs::Permissions::from_mode(0o755)).unwrap();
        let mut found =
            found.into_iter().map(|p| String::from_utf8_lossy(&p).into_owned()).collect::<Vec<_>>();
        found.sort();
        assert_eq!(found, vec!["a", "a/b", "a/b/c"]);
    }

    /// What a watcher asks before reporting a directory it could not read: the open and a
    /// lookup in it, which takes search permission whether or not the directory has an
    /// entry to look up.
    #[test]
    fn a_directory_can_be_listed_only_where_it_can_be_read_and_searched() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = Temp::new("can-list");
        let modes = [("open", 0o755), ("noread", 0o300), ("nosearch", 0o600)];
        for (name, _) in modes {
            fs::create_dir_all(temp.path().join(name).join("full")).unwrap();
            fs::create_dir_all(temp.path().join(name).join("empty")).unwrap();
            fs::write(temp.path().join(name).join("full/a.txt"), b"a").unwrap();
        }
        let set = |directory: &str, mode: u32| {
            fs::set_permissions(temp.path().join(directory), fs::Permissions::from_mode(mode)).unwrap()
        };
        for (name, mode) in modes {
            set(&format!("{name}/full"), mode);
            set(&format!("{name}/empty"), mode);
        }
        let mut answers = Vec::new();
        for (name, _) in modes {
            for kind in ["full", "empty"] {
                let directory = format!("{name}/{kind}");
                answers.push((directory.clone(), can_list(&temp.path().join(&directory))));
            }
        }
        answers.push(("missing".to_string(), can_list(&temp.path().join("missing"))));
        for (name, _) in modes {
            set(&format!("{name}/full"), 0o755);
            set(&format!("{name}/empty"), 0o755);
        }
        let expected = [
            ("open/full", true),
            ("open/empty", true),
            ("noread/full", false),
            ("noread/empty", false),
            ("nosearch/full", false),
            ("nosearch/empty", false),
            ("missing", false),
        ];
        let expected: Vec<(String, bool)> =
            expected.iter().map(|(directory, can)| (directory.to_string(), *can)).collect();
        assert_eq!(answers, expected);
    }

    /// The content sweep names every directory under which it looked at nothing: one
    /// `readdir` refuses (`000`, `300`), one whose entries refuse `lstat` (`600`), and a
    /// root behind a directory it cannot search. What is below each is unknown, never
    /// unchanged (`SQ-093`).
    #[test]
    fn the_sweep_names_every_directory_it_could_not_read() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = Temp::new("unreadable");
        let tree = ["docs/ok", "docs/locked/deep", "docs/noread", "docs/nosearch", "flat", "behind/D"];
        for directory in tree {
            fs::create_dir_all(temp.path().join(directory)).unwrap();
        }
        fs::write(temp.path().join("docs/ok/a.txt"), b"a").unwrap();
        fs::write(temp.path().join("docs/noread/b.txt"), b"b").unwrap();
        fs::write(temp.path().join("docs/nosearch/c.txt"), b"c").unwrap();
        let modes = [
            ("docs/locked", 0o000),
            ("docs/noread", 0o300),
            ("docs/nosearch", 0o600),
            ("flat", 0o000),
            ("behind", 0o000),
        ];
        let set = |directory: &str, mode: u32| {
            fs::set_permissions(temp.path().join(directory), fs::Permissions::from_mode(mode)).unwrap()
        };
        for (directory, mode) in modes {
            set(directory, mode);
        }
        let roots = RootSet {
            shallow: vec![b"flat".to_vec()],
            recursive: vec![b"docs".to_vec(), b"behind/D".to_vec()],
            ..Default::default()
        };
        let options = SweepOptions::new(temp.path(), &roots);
        let mut unreadable = Vec::new();
        let events = sweep_collecting(&options, &mut || {}, &mut unreadable);
        for (directory, _) in modes {
            set(directory, 0o755);
        }
        let mut named =
            unreadable.into_iter().map(|p| String::from_utf8_lossy(&p).into_owned()).collect::<Vec<_>>();
        named.sort();
        assert_eq!(named, vec!["behind/D", "docs/locked", "docs/noread", "docs/nosearch", "flat"]);
        let found = paths_of(&events);
        assert!(found.contains(&"docs/ok/a.txt".to_string()), "{found:?}");

        let mut again = Vec::new();
        sweep_collecting(&options, &mut || {}, &mut again);
        assert!(again.is_empty(), "{again:?}");
    }
}
