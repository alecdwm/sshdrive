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
//! empty, it would report every entry in it deleted. Nothing tells a watch that a
//! directory above it can be searched again, so a watch whose last reading was not
//! complete is read again every `RETRY_INTERVAL`, as a directory whose watch was refused
//! is tried again.
//!
//! The content sweep has the same blind spot as the agent's `find` sweep: a directory it
//! cannot read or search hides whatever is below it, and the sweep's window moves on past
//! an in-place edit made there, which no directory watch reports. So the sweep keeps each
//! such directory, and once the account can read it again it is reported as `rescan` with
//! every watched directory under it (`SQ-093`).
//!
//! Every watch holds a descriptor, so the watch set is as large as the descriptor limit
//! allows, less `RESERVE` (`SQ-092`). A directory past that is refused like one without
//! read permission, and tried again as descriptors come free: a watched directory that
//! is deleted closes its own.

#![cfg(any(
    target_os = "freebsd",
    target_os = "macos",
    target_os = "netbsd",
    target_os = "openbsd",
    target_os = "dragonfly"
))]

use crate::fsmeta;
use crate::limits;
use crate::paths::{self, RootSet};
use crate::proto::{Coalescer, Meta, Op};
use crate::walk;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::io::RawFd;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub const MECHANISM: &str = "kqueue + 60s sweep";

/// How often the content sweep runs.
pub const SWEEP_INTERVAL: Duration = Duration::from_secs(60);

/// Descriptors kept back from the watch set: the standard streams, the kqueue itself,
/// and the one a reading or a walk holds while it reads a directory.
const RESERVE: u64 = 32;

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
    /// The last reading was not complete, and the directory is read again every
    /// `RETRY_INTERVAL` until one is.
    incomplete: bool,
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
    /// The descriptor of each watched directory, by its path.
    by_path: HashMap<Vec<u8>, RawFd>,
    /// Directories a watch was refused on for want of permission or of descriptors, each
    /// with whether the watch is recursive, tried again every `RETRY_INTERVAL` until the
    /// root set changes (`SQ-091`, `SQ-092`).
    refused: BTreeMap<Vec<u8>, bool>,
    /// Directories the content sweep could not read or search, tried again every
    /// `RETRY_INTERVAL` until the account can read them (`SQ-093`).
    unswept: BTreeSet<Vec<u8>>,
    retry_at: Instant,
    /// How many descriptors the process may hold, and how many of them the watch set may.
    limit: u64,
    budget: usize,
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
        let limit = limits::current();
        Ok(Watcher {
            kq,
            root: root.to_path_buf(),
            roots: RootSet::default(),
            watches: HashMap::new(),
            by_path: HashMap::new(),
            refused: BTreeMap::new(),
            unswept: BTreeSet::new(),
            retry_at: Instant::now() + walk::RETRY_INTERVAL,
            limit,
            budget: limit.saturating_sub(RESERVE) as usize,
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
        self.by_path.clear();
        self.refused.clear();
        self.roots = roots;
        let shallow = self.roots.shallow.clone();
        let recursive = self.roots.recursive.clone();
        for root in shallow {
            self.watch_tree(&root, false, tick);
        }
        for root in recursive {
            self.watch_tree(&root, true, tick);
        }
        // A root-set change resets the sweep clock too: the new roots have never been
        // looked at, and the agent is entitled to their current state now rather than in
        // up to a minute.
        self.last_sweep = Instant::now() - SWEEP_INTERVAL;
    }

    /// Watches every directory the walk from `start` reaches, and returns those that had
    /// no watch before.
    fn watch_tree(
        &mut self,
        start: &[u8],
        recursive: bool,
        tick: &mut dyn FnMut(),
    ) -> Vec<Vec<u8>> {
        let mut added = Vec::new();
        for directory in walk::directories_under(&self.root, start, &self.roots, recursive, tick) {
            tick();
            if self.add_one(&directory, recursive) {
                added.push(directory);
            }
        }
        added
    }

    /// Puts a watch on one directory and reads it. True when it had none before.
    fn add_one(&mut self, relative: &[u8], recursive: bool) -> bool {
        if self.by_path.contains_key(relative) {
            self.refused.remove(relative);
            return false;
        }
        if self.watches.len() >= self.budget {
            let reason = format!("no descriptor to spare under the limit of {}", self.limit);
            self.refuse(relative, recursive, reason);
            return false;
        }
        let absolute = paths::absolute(&self.root, relative);
        let Ok(c) = std::ffi::CString::new(absolute.as_os_str().as_bytes()) else { return false };
        // O_NOFOLLOW: a directory replaced by a symlink out of the root is not opened
        // (docs/design/security.md), the same rule the inotify build gets from
        // IN_DONT_FOLLOW.
        let fd = unsafe { libc::open(c.as_ptr(), OPEN_FLAGS | libc::O_NOFOLLOW) };
        if fd < 0 {
            let error = std::io::Error::last_os_error();
            if is_worth_retrying(&error) {
                self.refuse(relative, recursive, error);
            } else {
                self.complain(format!(
                    "could not watch {}: {}",
                    String::from_utf8_lossy(relative),
                    error
                ));
            }
            return false;
        }
        let change = new_kevent(fd, libc::EV_ADD | libc::EV_CLEAR, FFLAGS);
        let registered =
            unsafe { libc::kevent(self.kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
        let identity = if registered < 0 { None } else { descriptor_identity(fd) };
        let Some(identity) = identity else {
            let error = std::io::Error::last_os_error();
            unsafe { libc::close(fd) };
            if is_worth_retrying(&error) {
                self.refuse(relative, recursive, error);
            } else {
                self.complain(format!(
                    "could not register {}: {}",
                    String::from_utf8_lossy(relative),
                    error
                ));
            }
            return false;
        };
        let mut watch = Watch {
            relative: relative.to_vec(),
            recursive,
            identity,
            snapshot: None,
            incomplete: true,
        };
        if let Reading::Complete(snapshot) = self.read(&watch) {
            watch.snapshot = Some(snapshot);
            watch.incomplete = false;
        }
        self.refused.remove(relative);
        self.by_path.insert(relative.to_vec(), fd);
        self.watches.insert(fd, watch);
        true
    }

    /// Records a directory a watch was refused on, to be tried again every
    /// `RETRY_INTERVAL` (`retry_refused`), with one complaint when it is first refused,
    /// not one a try.
    fn refuse(&mut self, relative: &[u8], recursive: bool, reason: impl std::fmt::Display) {
        if self.refused.insert(relative.to_vec(), recursive).is_none() {
            self.complain(format!(
                "could not watch {}: {}",
                String::from_utf8_lossy(relative),
                reason
            ));
        }
    }

    /// Keeps the first complaint of a poll; the agent's answer to any of them is a sweep.
    fn complain(&mut self, complaint: String) {
        if self.complaint.is_none() {
            self.complaint = Some(complaint);
        }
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
        // Every watch an event arrived on, with the event's flags, and when the retry is
        // due every watch whose last reading was not complete, with none.
        let mut due: Vec<(RawFd, Option<u32>)> = events
            .iter()
            .take(count.max(0) as usize)
            .map(|event| (event.ident as RawFd, Some(event.fflags)))
            .collect();
        let retrying = Instant::now() >= self.retry_at;
        if retrying {
            self.retry_at = Instant::now() + walk::RETRY_INTERVAL;
            for (fd, watch) in &self.watches {
                if watch.incomplete && !due.iter().any(|(event, _)| event == fd) {
                    due.push((*fd, None));
                }
            }
        }
        let mut removed: Vec<(Vec<u8>, Entry)> = Vec::new();
        let mut added: Vec<(Vec<u8>, Entry)> = Vec::new();
        for (fd, fflags) in due {
            let Some(watch) = self.watches.get(&fd) else { continue };
            let relative = watch.relative.clone();
            let recursive = watch.recursive;
            if fflags.unwrap_or(0) & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0 {
                // The watched directory itself went. The snapshot of the directory it sat
                // in reports that, where that directory is watched; a root's need not be,
                // so a root seen going only here says so itself.
                self.watches.remove(&fd);
                self.by_path.remove(&relative);
                unsafe { libc::close(fd) };
                if self.roots.is_root(&relative) && !self.parent_is_watched(&relative) {
                    out.push_root_gone(relative);
                }
                continue;
            }
            let fresh = match self.read(watch) {
                Reading::Complete(fresh) => fresh,
                Reading::Unreadable => {
                    // An event in a directory the helper cannot read: the agent lists it,
                    // and the listing fails and keeps every row. A retry that still cannot
                    // read it has nothing new to say.
                    if fflags.is_some() {
                        out.push_rescan(relative);
                    }
                    if let Some(watch) = self.watches.get_mut(&fd) {
                        watch.incomplete = true;
                    }
                    continue;
                }
                Reading::Moved => continue,
            };
            let Some(watch) = self.watches.get_mut(&fd) else { continue };
            watch.incomplete = false;
            let Some(previous) = watch.snapshot.replace(fresh.clone()) else {
                // The first complete reading since the watch began, with nothing to
                // compare it with: the agent lists the directory, and a recursive watch
                // now reaches the directories under it, each listed as well, since
                // nothing saw what changed in one that had no watch.
                out.push_rescan(relative.clone());
                if recursive {
                    for directory in self.watch_tree(&relative, true, tick) {
                        out.push_rescan(directory);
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
                        self.watch_tree(path, true, tick);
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

        if retrying {
            self.retry_refused(out, tick);
            self.retry_unswept(out);
        }
        if self.last_sweep.elapsed() >= SWEEP_INTERVAL {
            self.run_sweep(out, tick);
        }
        if let Some(complaint) = self.complaint.take() {
            out.push_overflow(complaint);
        }
    }

    /// Tries again every directory a watch was refused on (`SQ-091`, `SQ-092`). One that
    /// can be watched now is, with everything under it a recursive watch reaches, and each
    /// directory that gains a watch is reported as `rescan`: nothing saw what changed in
    /// it while it had none. One that has gone is dropped, since the watch on the
    /// directory it sat in reports that. The pass ends when the watch set has no
    /// descriptor to spare, and a directory is walked only once its own watch is in place,
    /// so a retry that cannot succeed costs next to nothing.
    fn retry_refused(&mut self, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        for (directory, recursive) in self.refused.clone() {
            if self.watches.len() >= self.budget {
                return;
            }
            // Watched since the pass began, by the walk of a directory above it.
            if !self.refused.contains_key(&directory) {
                continue;
            }
            match std::fs::symlink_metadata(paths::absolute(&self.root, &directory)) {
                Ok(metadata) if metadata.is_dir() => {}
                Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => continue,
                _ => {
                    self.refused.remove(&directory);
                    continue;
                }
            }
            if !self.add_one(&directory, recursive) {
                continue;
            }
            out.push_rescan(directory.clone());
            if recursive {
                for below in self.watch_tree(&directory, true, tick) {
                    out.push_rescan(below);
                }
            }
        }
    }

    /// Tries again every directory the content sweep could not read (`SQ-093`). The
    /// sweep's window has moved past whatever was edited in place below one meanwhile,
    /// and no watch reports an in-place edit, so one the account can read and search now
    /// is reported as `rescan` with every watched directory under it, each of which the
    /// agent lists. One that has gone, or that the root set no longer reaches, is
    /// dropped.
    fn retry_unswept(&mut self, out: &mut Coalescer) {
        for directory in std::mem::take(&mut self.unswept) {
            if !self.roots.is_root(&directory) && !self.roots.is_walked(&directory) {
                continue;
            }
            let absolute = paths::absolute(&self.root, &directory);
            match std::fs::symlink_metadata(&absolute) {
                Ok(metadata) if metadata.is_dir() => {}
                Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
                    self.unswept.insert(directory);
                    continue;
                }
                _ => continue,
            }
            if !sweepable(&absolute) {
                self.unswept.insert(directory);
                continue;
            }
            let mut below: Vec<&Vec<u8>> = self
                .by_path
                .keys()
                .filter(|path| paths::is_strictly_under(path, &directory))
                .collect();
            below.sort();
            out.push_rescan(directory.clone());
            for path in below {
                out.push_rescan(path.clone());
            }
        }
    }

    /// The 60-second content sweep. It is the only thing on this platform that sees an
    /// in-place edit, because kqueue would need a descriptor per file to report one.
    /// A directory it could not read is kept for `retry_unswept`.
    fn run_sweep(&mut self, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        let now = fsmeta::now_seconds();
        let mut options = walk::SweepOptions::new(&self.root, &self.roots);
        // One second of overlap, for the same reason the agent's own sweep window has a
        // minute of it: a change landing in the same second as the last sweep must not
        // fall between two windows.
        options.since = if self.swept_at == 0 { None } else { Some(self.swept_at - 1) };
        let mut unreadable = Vec::new();
        for event in walk::sweep_collecting(&options, tick, &mut unreadable) {
            match event {
                crate::proto::Event::Change { op, path, meta } => out.push(op, path, meta),
                crate::proto::Event::Overflow { reason } => out.push_overflow(reason),
                _ => {}
            }
        }
        self.unswept.extend(unreadable);
        self.swept_at = now;
        self.last_sweep = Instant::now();
    }

    fn meta_of(&self, relative: &[u8]) -> Meta {
        fsmeta::lstat(&paths::absolute(&self.root, relative))
            .map(|s| s.meta)
            .unwrap_or_default()
    }

    fn parent_is_watched(&self, relative: &[u8]) -> bool {
        paths::parent(relative).is_some_and(|parent| self.by_path.contains_key(parent))
    }
}

/// An `open` or `kevent` failure that can clear up while the directory stays where it
/// is: `EACCES` is a directory without read permission, or one the account cannot reach
/// for want of search permission above it (`SQ-091`); `EMFILE`, `ENFILE` and `ENOMEM`
/// are descriptors or kernel memory running out (`SQ-092`).
fn is_worth_retrying(error: &std::io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::EACCES | libc::EMFILE | libc::ENFILE | libc::ENOMEM))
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

/// Whether the content sweep could read `absolute` now: it lists, and its first entry
/// can be `lstat`ed, which takes search permission. The attempt itself rather than
/// `access(2)`, which need not agree with what a sandbox policy or a network filesystem
/// refuses at the read.
fn sweepable(absolute: &Path) -> bool {
    let Ok(mut entries) = std::fs::read_dir(absolute) else {
        return false;
    };
    match entries.next() {
        None => true,
        Some(Err(_)) => false,
        Some(Ok(entry)) => !matches!(
            std::fs::symlink_metadata(entry.path()),
            Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied
        ),
    }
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

    /// Puts the retry of refused watches and incomplete readings out of a test's reach,
    /// so it runs only where the test asks for it.
    fn hold_retry(watcher: &mut Watcher) {
        watcher.retry_at = Instant::now() + Duration::from_secs(3600);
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
        hold_retry(&mut watcher);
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
    /// it, and the recursive watch then reaches the directory under it, which is listed
    /// too: nothing watched it until now.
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
        hold_retry(&mut watcher);
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        drain(&mut watcher);
        chmod(&temp.0.join("docs/sub"), 0o755);
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub"), pair("rescan", "docs/sub/inner")]);
        fs::write(temp.0.join("docs/sub/inner/new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/sub/inner/new.txt")), "{seen:?}");
    }

    /// Drains with the retry of refused watches and incomplete readings due.
    fn drain_retrying(watcher: &mut Watcher) -> Vec<Event> {
        watcher.retry_at = Instant::now();
        let events = drain(watcher);
        hold_retry(watcher);
        events
    }

    /// A directory without read permission when the root set arrives cannot be opened,
    /// and nothing tells the helper its mode came back. It is tried again, quietly, and
    /// once it can be watched it is, with the directory under it, and both are reported
    /// as `rescan`.
    #[test]
    fn a_directory_refused_a_watch_is_watched_and_rescanned_once_it_can_be_read() {
        if skipped_as_root() {
            return;
        }
        let temp = Temp::new("refused");
        let locked = temp.0.join("docs/locked");
        fs::create_dir_all(locked.join("deep")).unwrap();
        fs::write(locked.join("l.txt"), b"l").unwrap();
        chmod(&locked, 0o000);
        let mut watcher = Watcher::new(&temp.0).unwrap();
        hold_retry(&mut watcher);
        watcher.set_roots(
            RootSet { shallow: vec![Vec::new()], recursive: vec![b"docs".to_vec()], ..Default::default() },
            &mut || {},
        );
        let complained = drain(&mut watcher).into_iter().any(|e| match e {
            Event::Overflow { reason } => reason.starts_with("could not watch docs/locked"),
            _ => false,
        });
        assert!(complained);
        let seen = drain_retrying(&mut watcher);
        assert!(seen.is_empty(), "still refused, and complained about once: {seen:?}");

        chmod(&locked, 0o755);
        let seen = ops(&drain(&mut watcher));
        assert!(seen.is_empty(), "nothing watches it to see the mode come back: {seen:?}");
        let seen = ops(&drain_retrying(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/locked"), pair("rescan", "docs/locked/deep")]);
        fs::write(locked.join("deep/new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/locked/deep/new.txt")), "{seen:?}");
    }

    // SQ-092: past the descriptor budget a watch is refused, and tried again as
    // descriptors come free.

    /// The watch set holds as many descriptors as the limit allows, less a reserve. A
    /// directory past that is refused, complained about once and tried again quietly. A
    /// watched directory that is deleted closes its descriptor, and the next retry
    /// watches a refused directory with it and reports it as `rescan`.
    #[test]
    fn a_directory_past_the_descriptor_budget_is_watched_once_a_descriptor_comes_free() {
        let temp = Temp::new("budget");
        for name in ["a", "b", "c", "d", "e"] {
            fs::create_dir_all(temp.0.join("docs").join(name)).unwrap();
        }
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.budget = 4;
        hold_retry(&mut watcher);
        watcher.set_roots(
            RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() },
            &mut || {},
        );
        let reasons: Vec<String> = drain(&mut watcher)
            .into_iter()
            .filter_map(|e| match e {
                Event::Overflow { reason } => Some(reason),
                _ => None,
            })
            .collect();
        assert_eq!(reasons.len(), 1, "{reasons:?}");
        assert!(reasons[0].contains(": no descriptor to spare under the limit of "), "{reasons:?}");
        assert_eq!((watcher.watch_count(), watcher.refused.len()), (4, 2));
        assert!(drain_retrying(&mut watcher).is_empty(), "still refused, and quietly");

        let watched = watcher.by_path.keys().find(|p| p.as_slice() != b"docs").unwrap().clone();
        let watched = String::from_utf8(watched).unwrap();
        fs::remove_dir(temp.0.join(&watched)).unwrap();
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("delete", &watched)]);
        let next = String::from_utf8(watcher.refused.keys().next().unwrap().clone()).unwrap();
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", &next)]);
        assert_eq!((watcher.watch_count(), watcher.refused.len()), (4, 1));
        fs::write(temp.0.join(&next).join("new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", &format!("{next}/new.txt"))), "{seen:?}");
    }

    /// A directory that cannot be read because the one above it cannot be searched gets
    /// no event when that one can be again. Its reading is tried again, and what changed
    /// in it meanwhile - here a file created through a descriptor opened before - is
    /// reported by the diff of its two complete readings.
    #[test]
    fn a_directory_whose_reading_failed_is_read_again_until_it_succeeds() {
        use std::os::unix::io::AsRawFd;
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("read-again");
        let docs = temp.0.join("docs");
        let sub = fs::File::open(docs.join("sub")).unwrap();
        chmod(&docs, 0o644);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("rescan", "docs")]);
        let name = std::ffi::CString::new("e.txt").unwrap();
        let flags = libc::O_CREAT | libc::O_WRONLY | libc::O_CLOEXEC;
        let fd = unsafe { libc::openat(sub.as_raw_fd(), name.as_ptr(), flags, 0o644) };
        assert!(fd >= 0, "{}", std::io::Error::last_os_error());
        unsafe { libc::close(fd) };
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("rescan", "docs/sub")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty(), "nothing new to say");

        chmod(&docs, 0o755);
        let seen = ops(&drain(&mut watcher));
        assert!(!seen.iter().any(|(_, path)| path.starts_with("docs/sub/")), "{seen:?}");
        let seen = ops(&drain_retrying(&mut watcher));
        assert_eq!(seen, vec![pair("create", "docs/sub/e.txt")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty(), "once");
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

    // J22: what the content sweep could not read is reported as `rescan` once it can be
    // read (SQ-093).

    /// `docs/sub` loses every permission while `docs/sub/inner/e.txt` is held open, and
    /// the file is edited in place through that descriptor. No watch reports an in-place
    /// edit, the content sweep cannot reach it, and once the mode is back the sweep's
    /// window has moved past it. The sweep kept `docs/sub`, and the retry reports it and
    /// the watched directory under it as `rescan`, each of which the agent lists.
    #[test]
    fn a_directory_the_content_sweep_could_not_read_is_rescanned_once_it_can_be() {
        use std::io::Write;
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("unswept");
        let sub = temp.0.join("docs/sub");
        fs::create_dir(sub.join("inner")).unwrap();
        drain(&mut watcher);
        fs::write(sub.join("inner/e.txt"), b"e").unwrap();
        drain(&mut watcher);
        let mut held = fs::OpenOptions::new().write(true).open(sub.join("inner/e.txt")).unwrap();

        chmod(&sub, 0o000);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("rescan", "docs/sub")]);
        held.write_all(b"edited in place").unwrap();
        drop(held);
        // The sweep that cannot reach the edit runs two seconds after it, so the window
        // of the next one, which overlaps the last by a second, starts after the edit.
        std::thread::sleep(Duration::from_millis(2100));
        watcher.last_sweep = Instant::now() - SWEEP_INTERVAL;
        let seen = ops(&drain(&mut watcher));
        assert!(!seen.contains(&pair("modify", "docs/sub/inner/e.txt")), "{seen:?}");

        chmod(&sub, 0o755);
        watcher.last_sweep = Instant::now() - SWEEP_INTERVAL;
        let seen = ops(&drain(&mut watcher));
        assert!(!seen.contains(&pair("modify", "docs/sub/inner/e.txt")), "past the window: {seen:?}");
        let seen = ops(&drain_retrying(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/sub"), pair("rescan", "docs/sub/inner")]);
        let seen = ops(&drain_retrying(&mut watcher));
        assert!(seen.is_empty(), "reported once: {seen:?}");
    }
}
