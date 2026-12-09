//! The BSD and macOS watcher: kqueue on directories, plus the periodic sweep
//! (docs/design/change-detection.md).
//!
//! This is not the same thing as inotify. kqueue, the only facility FreeBSD offers,
//! reports content changes only through a descriptor held open on each watched *file*, so
//! a recursive watch on a TrueNAS Core share of a hundred thousand files is a hundred
//! thousand open descriptors and does not fit. Here the helper watches directories with
//! kqueue for creates, deletes and renames, finds content changes with its own `sweep`
//! every 60 s over the roots it was given, and the agent shows the change-detection line
//! as `helper (kqueue + 60s sweep)` rather than claiming push latency.
//!
//! A kqueue vnode event says only "this directory changed", never what changed in it, so
//! this keeps a name -> (inode, size, mtime) snapshot per watched directory and diffs. An
//! inode that leaves one directory's snapshot and appears in another's inside the same
//! batch is a rename, which is how this build reports renames as renames.
//!
//! A diff is only as good as the two readings it compares, and a deletion it reports is
//! applied by the agent at once, past the mass-deletion guard. So a reading counts only
//! when it is complete: every entry `readdir` returned, each with the `lstat` it answered,
//! from the directory the watch is on. A directory that cannot be read in full - no read
//! permission, no search permission, an error part-way through, no descriptor to spare -
//! is reported as `rescan` and its last complete reading is kept (`SQ-091`): read as
//! empty, it would report every entry in it deleted.

#![cfg(any(
    target_os = "freebsd",
    target_os = "macos",
    target_os = "netbsd",
    target_os = "openbsd",
    target_os = "dragonfly"
))]

use crate::fsmeta;
use crate::paths::{self, RootSet};
use crate::proto::{Coalescer, Meta, Op};
use crate::walk;
use std::collections::HashMap;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::io::RawFd;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub const MECHANISM: &str = "kqueue + 60s sweep";

/// How often the content sweep runs.
pub const SWEEP_INTERVAL: Duration = Duration::from_secs(60);

#[cfg(target_os = "macos")]
const OPEN_FLAGS: libc::c_int = 0x8000 /* O_EVTONLY */ | libc::O_CLOEXEC;
#[cfg(not(target_os = "macos"))]
const OPEN_FLAGS: libc::c_int = libc::O_RDONLY | libc::O_CLOEXEC | libc::O_DIRECTORY;

const FFLAGS: u32 = libc::NOTE_WRITE
    | libc::NOTE_DELETE
    | libc::NOTE_RENAME
    | libc::NOTE_ATTRIB
    | libc::NOTE_EXTEND
    | libc::NOTE_LINK;

#[derive(Clone, PartialEq, Eq)]
struct Entry {
    inode: u64,
    size: u64,
    mtime_ns: i128,
    is_dir: bool,
}

struct Watch {
    relative: Vec<u8>,
    recursive: bool,
    /// The device and inode of the directory the descriptor is open on. A reading made
    /// through the path is of this directory only while the path still names it.
    identity: (u64, u64),
    /// The last complete reading, or `None` while there has been none since the watch
    /// began.
    snapshot: Option<HashMap<Vec<u8>, Entry>>,
}

/// One attempt to read a watched directory.
enum Reading {
    /// Every entry `readdir` returned, each with the `lstat` it answered.
    Complete(HashMap<Vec<u8>, Entry>),
    /// The directory is there and could not be read in full. What is in it is unknown,
    /// never gone.
    Unreadable,
    /// The path no longer names the watched directory: it was deleted or renamed, or a
    /// directory above it was. The watch's own `NOTE_DELETE` or `NOTE_RENAME`, or the
    /// watch on the directory it sat in, says what happened.
    Moved,
}

pub struct Watcher {
    kq: RawFd,
    root: PathBuf,
    roots: RootSet,
    watches: HashMap<RawFd, Watch>,
    last_sweep: Instant,
    swept_at: i64,
    pub complaint: Option<String>,
}

impl Watcher {
    pub fn new(root: &Path) -> std::io::Result<Watcher> {
        let kq = unsafe { libc::kqueue() };
        if kq < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(Watcher {
            kq,
            root: root.to_path_buf(),
            roots: RootSet::default(),
            watches: HashMap::new(),
            // The first sweep runs at once: it is what establishes the baseline the
            // agent's own index is diffed against after a restart.
            last_sweep: Instant::now() - SWEEP_INTERVAL,
            swept_at: 0,
            complaint: None,
        })
    }

    #[allow(dead_code)] // the same reporting hook the inotify build has
    pub fn watch_count(&self) -> usize {
        self.watches.len()
    }

    /// Replaces the scope. `tick` is called throughout the walk, which can take minutes on
    /// a large tree; the caller writes its heartbeat from it.
    pub fn set_roots(&mut self, roots: RootSet, tick: &mut dyn FnMut()) {
        for (fd, _) in self.watches.drain() {
            unsafe { libc::close(fd) };
        }
        self.roots = roots;
        let shallow = self.roots.shallow.clone();
        let recursive = self.roots.recursive.clone();
        for root in shallow {
            for directory in walk::directories_under(&self.root, &root, &self.roots, false, tick) {
                tick();
                self.add_one(&directory, false);
            }
        }
        for root in recursive {
            for directory in walk::directories_under(&self.root, &root, &self.roots, true, tick) {
                tick();
                self.add_one(&directory, true);
            }
        }
        // A root-set change resets the sweep clock too: the new roots have never been
        // looked at, and the agent is entitled to their current state now rather than in
        // up to a minute.
        self.last_sweep = Instant::now() - SWEEP_INTERVAL;
    }

    fn add_one(&mut self, relative: &[u8], recursive: bool) {
        if self.watches.values().any(|w| w.relative == relative) {
            return;
        }
        let absolute = paths::absolute(&self.root, relative);
        let Ok(c) = std::ffi::CString::new(absolute.as_os_str().as_bytes()) else { return };
        // O_NOFOLLOW: a directory replaced by a symlink out of the root is not opened
        // (docs/design/security.md), the same rule the inotify build gets from
        // IN_DONT_FOLLOW.
        let fd = unsafe { libc::open(c.as_ptr(), OPEN_FLAGS | libc::O_NOFOLLOW) };
        if fd < 0 {
            if self.complaint.is_none() {
                self.complaint = Some(format!(
                    "could not watch {}: {}",
                    String::from_utf8_lossy(relative),
                    std::io::Error::last_os_error()
                ));
            }
            return;
        }
        let change = new_kevent(fd, libc::EV_ADD | libc::EV_CLEAR, FFLAGS);
        let registered =
            unsafe { libc::kevent(self.kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
        let identity = if registered < 0 { None } else { descriptor_identity(fd) };
        let Some(identity) = identity else {
            let error = std::io::Error::last_os_error();
            unsafe { libc::close(fd) };
            if self.complaint.is_none() {
                self.complaint = Some(format!(
                    "could not register {}: {}",
                    String::from_utf8_lossy(relative),
                    error
                ));
            }
            return;
        };
        let mut watch = Watch { relative: relative.to_vec(), recursive, identity, snapshot: None };
        if let Reading::Complete(snapshot) = self.read(&watch) {
            watch.snapshot = Some(snapshot);
        }
        self.watches.insert(fd, watch);
    }

    /// Reads a watched directory through its path.
    ///
    /// An entry `readdir` returned and `lstat` then could not find was removed in
    /// between, and the event its removal raised reads the directory again. Until then
    /// it keeps what the last reading had for it, so a reading that races a rename of
    /// the directory itself reports nothing gone. Any other failure, of the `readdir` or
    /// of one `lstat`, makes the whole reading `Unreadable`: without search permission
    /// on the directory, `readdir` works and every `lstat` in it fails `EACCES`.
    fn read(&self, watch: &Watch) -> Reading {
        let absolute = paths::absolute(&self.root, &watch.relative);
        let entries = match std::fs::read_dir(&absolute) {
            Ok(entries) => entries,
            Err(error) if is_gone(&error) => return Reading::Moved,
            Err(_) => return Reading::Unreadable,
        };
        let mut out = HashMap::new();
        for entry in entries {
            let Ok(entry) = entry else { return Reading::Unreadable };
            let name = entry.file_name().as_os_str().as_bytes().to_vec();
            if paths::is_ignored(&name) {
                continue;
            }
            let metadata = match std::fs::symlink_metadata(entry.path()) {
                Ok(metadata) => metadata,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    if let Some(kept) = watch.snapshot.as_ref().and_then(|s| s.get(&name)) {
                        out.insert(name, kept.clone());
                    }
                    continue;
                }
                Err(_) => return Reading::Unreadable,
            };
            if fsmeta::is_special(&metadata) {
                continue;
            }
            let stat = fsmeta::from_metadata(&metadata);
            out.insert(
                name,
                Entry {
                    inode: stat.meta.inode.unwrap_or(0),
                    size: stat.meta.size.unwrap_or(0),
                    mtime_ns: stat.meta.mtime_ns.unwrap_or(0),
                    is_dir: stat.is_dir,
                },
            );
        }
        // Checked after the reading, so a path that stopped naming the watched directory
        // while it was read is caught as well.
        match std::fs::symlink_metadata(&absolute) {
            Ok(now) if now.is_dir() && (now.dev(), now.ino()) == watch.identity => {
                Reading::Complete(out)
            }
            _ => Reading::Moved,
        }
    }

    /// Waits up to `timeout` for events, and runs the content sweep when it is due. `tick`
    /// is called throughout the sweep and the walk of a directory that appeared inside a
    /// recursive root.
    pub fn poll(&mut self, timeout: Duration, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        let limit = timeout.min(SWEEP_INTERVAL);
        let mut events: [libc::kevent; 64] = unsafe { std::mem::zeroed() };
        let spec = libc::timespec {
            tv_sec: limit.as_secs() as libc::time_t,
            tv_nsec: limit.subsec_nanos() as _,
        };
        let count = unsafe {
            libc::kevent(self.kq, std::ptr::null(), 0, events.as_mut_ptr(), events.len() as _, &spec)
        };
        let mut removed: Vec<(Vec<u8>, Entry)> = Vec::new();
        let mut added: Vec<(Vec<u8>, Entry)> = Vec::new();
        for event in events.iter().take(count.max(0) as usize) {
            let fd = event.ident as RawFd;
            let Some(watch) = self.watches.get(&fd) else { continue };
            let relative = watch.relative.clone();
            let recursive = watch.recursive;
            if event.fflags & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0 {
                // The watched directory itself went. The snapshot of the directory it sat
                // in reports that, where that directory is watched; a root's need not be,
                // so a root seen going only here says so itself.
                self.watches.remove(&fd);
                unsafe { libc::close(fd) };
                if self.roots.is_root(&relative) && !self.parent_is_watched(&relative) {
                    out.push_root_gone(relative);
                }
                continue;
            }
            let fresh = match self.read(watch) {
                Reading::Complete(fresh) => fresh,
                Reading::Unreadable => {
                    out.push_rescan(relative);
                    continue;
                }
                Reading::Moved => continue,
            };
            let Some(watch) = self.watches.get_mut(&fd) else { continue };
            let Some(previous) = watch.snapshot.replace(fresh.clone()) else {
                // The first complete reading since the watch began, with nothing to
                // compare it with: the agent lists the directory, and a recursive watch
                // now reaches the directories under it.
                out.push_rescan(relative.clone());
                if recursive {
                    for directory in
                        walk::directories_under(&self.root, &relative, &self.roots, true, tick)
                    {
                        tick();
                        self.add_one(&directory, true);
                    }
                }
                continue;
            };
            for (name, entry) in &previous {
                match fresh.get(name) {
                    None => removed.push((paths::join(&relative, name), entry.clone())),
                    Some(now) if now.inode != entry.inode => {
                        removed.push((paths::join(&relative, name), entry.clone()));
                        added.push((paths::join(&relative, name), now.clone()));
                    }
                    Some(now) if now.size != entry.size || now.mtime_ns != entry.mtime_ns => {
                        let path = paths::join(&relative, name);
                        out.push(Op::Modify, path.clone(), self.meta_of(&path));
                    }
                    Some(_) => {}
                }
            }
            for (name, entry) in &fresh {
                if !previous.contains_key(name) {
                    added.push((paths::join(&relative, name), entry.clone()));
                }
            }
            if recursive {
                for (path, entry) in &added {
                    if entry.is_dir && self.roots.is_walked(path) {
                        let directories =
                            walk::directories_under(&self.root, path, &self.roots, true, tick);
                        for directory in directories {
                            tick();
                            self.add_one(&directory, true);
                        }
                    }
                }
            }
        }

        // An inode that left one name and arrived at another in the same batch is a
        // rename, and is reported as one.
        for (from, gone) in &removed {
            // Inode 0 means the snapshot never learned one, and matching on it would pair
            // two unrelated names.
            let position = if gone.inode == 0 {
                None
            } else {
                added.iter().position(|(path, entry)| entry.inode == gone.inode && path != from)
            };
            match position {
                Some(position) => {
                    let (to, _) = added.remove(position);
                    let meta = self.meta_of(&to);
                    out.push_rename(from.clone(), to, meta);
                }
                None => out.push(Op::Delete, from.clone(), Meta::default()),
            }
        }
        for (path, _) in added {
            let meta = self.meta_of(&path);
            out.push(Op::Create, path, meta);
        }

        if self.last_sweep.elapsed() >= SWEEP_INTERVAL {
            self.run_sweep(out, tick);
        }
        if let Some(complaint) = self.complaint.take() {
            out.push_overflow(complaint);
        }
    }

    /// The 60-second content sweep. It is the only thing on this platform that sees an
    /// in-place edit, because kqueue would need a descriptor per file to report one.
    fn run_sweep(&mut self, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        let now = fsmeta::now_seconds();
        let mut options = walk::SweepOptions::new(&self.root, &self.roots);
        // One second of overlap, for the same reason the agent's own sweep window has a
        // minute of it: a change landing in the same second as the last sweep must not
        // fall between two windows.
        options.since = if self.swept_at == 0 { None } else { Some(self.swept_at - 1) };
        for event in walk::sweep_ticking(&options, tick) {
            match event {
                crate::proto::Event::Change { op, path, meta } => out.push(op, path, meta),
                crate::proto::Event::Overflow { reason } => out.push_overflow(reason),
                _ => {}
            }
        }
        self.swept_at = now;
        self.last_sweep = Instant::now();
    }

    fn meta_of(&self, relative: &[u8]) -> Meta {
        fsmeta::lstat(&paths::absolute(&self.root, relative))
            .map(|s| s.meta)
            .unwrap_or_default()
    }

    fn parent_is_watched(&self, relative: &[u8]) -> bool {
        paths::parent(relative)
            .is_some_and(|parent| self.watches.values().any(|watch| watch.relative == parent))
    }
}

/// The device and inode of the file a descriptor is open on.
fn descriptor_identity(fd: RawFd) -> Option<(u64, u64)> {
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut stat) } != 0 {
        return None;
    }
    Some((stat.st_dev as u64, stat.st_ino as u64))
}

/// A `read_dir` that failed because the path names no directory any more.
fn is_gone(error: &std::io::Error) -> bool {
    error.kind() == std::io::ErrorKind::NotFound || error.raw_os_error() == Some(libc::ENOTDIR)
}

fn new_kevent(fd: RawFd, flags: u16, fflags: u32) -> libc::kevent {
    let mut event: libc::kevent = unsafe { std::mem::zeroed() };
    event.ident = fd as _;
    event.filter = libc::EVFILT_VNODE;
    event.flags = flags as _;
    event.fflags = fflags;
    event
}

impl Drop for Watcher {
    fn drop(&mut self) {
        for (fd, _) in self.watches.drain() {
            unsafe { libc::close(fd) };
        }
        unsafe { libc::close(self.kq) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::Event;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    /// A scratch tree removed when the test ends, with every mode put back first so the
    /// removal can read what a test locked.
    struct Temp(PathBuf);

    impl Temp {
        fn new(name: &str) -> Temp {
            let mut path = std::env::temp_dir();
            path.push(format!("sshdrive-helper-kqueue-{}-{}", name, std::process::id()));
            if path.exists() {
                Temp::unlock(&path);
                let _ = fs::remove_dir_all(&path);
            }
            fs::create_dir_all(&path).unwrap();
            Temp(path)
        }

        fn unlock(path: &Path) {
            let _ = std::process::Command::new("chmod").arg("-R").arg("u+rwx").arg(path).status();
        }
    }

    impl Drop for Temp {
        fn drop(&mut self) {
            Temp::unlock(&self.0);
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// A mode takes nothing away from root, and every test here is about a mode that does.
    fn skipped_as_root() -> bool {
        unsafe { libc::geteuid() == 0 }
    }

    fn chmod(path: &Path, mode: u32) {
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
    }

    /// Drains for up to a second, which is far longer than kqueue needs.
    fn drain(watcher: &mut Watcher) -> Vec<Event> {
        let mut out = Coalescer::new();
        for _ in 0..20 {
            watcher.poll(Duration::from_millis(50), &mut out, &mut || {});
            if !out.is_empty() {
                break;
            }
        }
        watcher.poll(Duration::from_millis(50), &mut out, &mut || {});
        out.drain()
    }

    fn ops(events: &[Event]) -> Vec<(String, String)> {
        events
            .iter()
            .filter_map(|e| match e {
                Event::Change { op, path, .. } => {
                    Some((op.name().to_string(), String::from_utf8_lossy(path).into_owned()))
                }
                Event::Rename { from, path, .. } => Some((
                    format!("rename<-{}", String::from_utf8_lossy(from)),
                    String::from_utf8_lossy(path).into_owned(),
                )),
                Event::RootGone { path } => {
                    Some(("root_gone".to_string(), String::from_utf8_lossy(path).into_owned()))
                }
                Event::Rescan { path } => {
                    Some(("rescan".to_string(), String::from_utf8_lossy(path).into_owned()))
                }
                _ => None,
            })
            .collect()
    }

    fn pair(op: &str, path: &str) -> (String, String) {
        (op.to_string(), path.to_string())
    }

    /// A pinned directory `docs` holding `a.txt` and `sub/{c,d}.txt`, under a location
    /// root watched one level deep, as the agent sends a pin. The first poll's content
    /// sweep is drained before the test acts.
    fn pinned_tree(name: &str) -> (Temp, Watcher) {
        let temp = Temp::new(name);
        fs::create_dir_all(temp.0.join("docs/sub")).unwrap();
        fs::write(temp.0.join("docs/a.txt"), b"a").unwrap();
        fs::write(temp.0.join("docs/sub/c.txt"), b"c").unwrap();
        fs::write(temp.0.join("docs/sub/d.txt"), b"d").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(
            RootSet { shallow: vec![Vec::new()], recursive: vec![b"docs".to_vec()], ..Default::default() },
            &mut || {},
        );
        drain(&mut watcher);
        (temp, watcher)
    }

    // J20: a directory the helper cannot read is reported as `rescan`, never emptied
    // (SQ-091).

    #[test]
    fn a_directory_that_loses_read_permission_is_rescanned_not_emptied() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("no-read");
        chmod(&temp.0.join("docs/sub"), 0o311);
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub")]);
        chmod(&temp.0.join("docs/sub"), 0o755);
        let seen = ops(&drain(&mut watcher));
        assert!(seen.is_empty(), "nothing changed in it: {seen:?}");
    }

    #[test]
    fn a_directory_that_loses_search_permission_is_rescanned_not_emptied() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("no-search");
        chmod(&temp.0.join("docs/sub"), 0o644);
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub")]);
        chmod(&temp.0.join("docs/sub"), 0o755);
        let seen = ops(&drain(&mut watcher));
        assert!(seen.is_empty(), "nothing changed in it: {seen:?}");
    }

    /// The pinned root itself, whose every entry the agent would have deleted, a
    /// subdirectory and everything in it with them.
    #[test]
    fn a_pinned_root_that_loses_read_permission_is_rescanned_not_emptied() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("root-no-read");
        chmod(&temp.0.join("docs"), 0o311);
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs")]);
        chmod(&temp.0.join("docs"), 0o755);
        assert!(ops(&drain(&mut watcher)).is_empty());
    }

    /// The last complete reading is kept, so what changed while the directory could not
    /// be read is reported once it can be: by the diff of two complete readings.
    #[test]
    fn what_changed_while_a_directory_could_not_be_read_is_reported_once_it_can() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("changed-meanwhile");
        let sub = temp.0.join("docs/sub");
        chmod(&sub, 0o311);
        fs::remove_file(sub.join("d.txt")).unwrap();
        fs::write(sub.join("e.txt"), b"e").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub")]);
        chmod(&sub, 0o755);
        let mut seen = ops(&drain(&mut watcher));
        seen.sort();
        assert_eq!(seen, vec![pair("create", "docs/sub/e.txt"), pair("delete", "docs/sub/d.txt")]);
    }

    /// A directory that could not be searched when its watch began has no reading to
    /// compare its first one with. Its first complete reading sends the agent to list
    /// it, and the recursive watch then reaches the directory under it.
    #[test]
    fn a_directory_first_read_after_its_watch_began_is_rescanned_and_walked() {
        if skipped_as_root() {
            return;
        }
        let temp = Temp::new("first-reading");
        fs::create_dir_all(temp.0.join("docs/sub/inner")).unwrap();
        fs::write(temp.0.join("docs/sub/c.txt"), b"c").unwrap();
        chmod(&temp.0.join("docs/sub"), 0o644);
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        drain(&mut watcher);
        chmod(&temp.0.join("docs/sub"), 0o755);
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub")]);
        fs::write(temp.0.join("docs/sub/inner/new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/sub/inner/new.txt")), "{seen:?}");
    }

    /// A reading through a path that names another directory now - a directory above
    /// the watched one renamed, and a new one made where it was - is not a reading of
    /// the watched directory and reports nothing.
    #[test]
    fn a_path_that_names_another_directory_now_is_not_read_as_the_watched_one() {
        if skipped_as_root() {
            return;
        }
        let temp = Temp::new("moved");
        fs::create_dir_all(temp.0.join("docs/sub/deep")).unwrap();
        fs::write(temp.0.join("docs/sub/deep/x.txt"), b"x").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        drain(&mut watcher);
        fs::rename(temp.0.join("docs/sub"), temp.0.join("docs/moved")).unwrap();
        fs::create_dir_all(temp.0.join("docs/sub/deep")).unwrap();
        drain(&mut watcher);
        fs::write(temp.0.join("docs/moved/deep/y.txt"), b"y").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(!seen.iter().any(|(op, _)| op == "delete"), "{seen:?}");
        assert!(!seen.contains(&pair("create", "docs/sub/deep/y.txt")), "{seen:?}");
    }
}
