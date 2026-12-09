//! The Linux watcher: inotify, used directly (docs/design/change-detection.md).
//!
//! Directly rather than through `inotifywait`, the alternative
//! docs/design/future-work.md sketches: the tool is not installed on most NAS boxes, and
//! it does not expose the rename cookie, so it cannot report a rename at all. Reading the
//! descriptor ourselves gives us the cookie, the queue-overflow signal, and one process
//! instead of two.
//!
//! Three details are not optional:
//!
//! - **`IN_DONT_FOLLOW`**, so a directory replaced by a symlink to `/etc` is not watched
//!   through (docs/design/security.md; SFTP `opendir` follows a symlink the same way).
//! - **`IN_EXCL_UNLINK`**, so an editor holding a deleted file open stops producing
//!   events for a path that no longer exists.
//! - **`IN_MODIFY` is left out.** `IN_CLOSE_WRITE` reports the finished write; watching
//!   `IN_MODIFY` too would turn one `dd` into thousands of events for one path and buy
//!   nothing, since the agent re-`stat`s whatever it is told about.

use crate::fsmeta;
use crate::paths::{self, RootSet};
use crate::proto::{Coalescer, Meta, Op};
use crate::walk;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const MASK: u32 = libc::IN_CREATE
    | libc::IN_DELETE
    | libc::IN_CLOSE_WRITE
    | libc::IN_MOVED_FROM
    | libc::IN_MOVED_TO
    | libc::IN_ATTRIB
    | libc::IN_MOVE_SELF
    | libc::IN_DELETE_SELF
    | libc::IN_EXCL_UNLINK
    | libc::IN_DONT_FOLLOW
    | libc::IN_ONLYDIR;

pub const MECHANISM: &str = "inotify";

pub struct Watcher {
    fd: i32,
    root: PathBuf,
    roots: RootSet,
    /// watch descriptor -> the relative directory it watches.
    watched: HashMap<i32, Vec<u8>>,
    /// A `MOVED_FROM` waiting for its `MOVED_TO`, by cookie.
    pending_moves: HashMap<u32, Vec<u8>>,
    /// Directories a watch was refused on for want of permission or of watches, tried
    /// again every `RETRY_INTERVAL` until the root set changes (`SQ-091`, `SQ-092`).
    refused: BTreeSet<Vec<u8>>,
    /// A watch was refused for want of watches or of kernel memory since the retry pass
    /// began, and the rest of the pass would be refused the same way.
    exhausted: bool,
    /// Watched directories owed a `rescan`, by watch descriptor, each reported once the
    /// account can read and search it (`SQ-091`): one an event arrived in while the
    /// account could not, one that gained its watch before the account could, and one the
    /// walk of a directory that appeared inside a recursive root could not read. The
    /// agent learns what such a directory holds only by listing it, and until then a
    /// listing fails, or leaves out every entry it cannot `lstat`.
    owed: BTreeMap<i32, Vec<u8>>,
    /// Whether the account can read and search each directory asked about in this poll.
    accessible: HashMap<Vec<u8>, bool>,
    retry_at: Instant,
    /// Set when a watch could not be established; the agent's answer is a sweep.
    pub complaint: Option<String>,
    /// How many watches the kernel grants before refusing with `ENOSPC`, as
    /// `max_user_watches` would, so a test can run out of them.
    #[cfg(test)]
    watch_limit: Option<usize>,
}

impl Watcher {
    pub fn new(root: &Path) -> std::io::Result<Watcher> {
        let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(Watcher {
            fd,
            root: root.to_path_buf(),
            roots: RootSet::default(),
            watched: HashMap::new(),
            pending_moves: HashMap::new(),
            refused: BTreeSet::new(),
            exhausted: false,
            owed: BTreeMap::new(),
            accessible: HashMap::new(),
            retry_at: Instant::now() + walk::RETRY_INTERVAL,
            complaint: None,
            #[cfg(test)]
            watch_limit: None,
        })
    }

    #[allow(dead_code)] // the shallow-root test is the only caller, and is the point of it
    pub fn watch_count(&self) -> usize {
        self.watched.len()
    }

    /// Replaces the scope. When the root set changes, the agent sends the new one on
    /// stdin and it is applied live.
    ///
    /// Rebuilt rather than diffed. A root set arrives at most once a cycle, an
    /// `inotify_add_watch` on a path already watched returns the same descriptor rather
    /// than a second watch, and the diff would have to reason about a subtree that is in
    /// one root and out of another - which is where a watch leak would live.
    ///
    /// `tick` is called throughout the walk, which can take minutes on a large tree; the
    /// caller writes its heartbeat from it.
    pub fn set_roots(&mut self, roots: RootSet, tick: &mut dyn FnMut()) {
        for wd in self.watched.keys() {
            unsafe { libc::inotify_rm_watch(self.fd, *wd) };
        }
        self.watched.clear();
        self.pending_moves.clear();
        self.refused.clear();
        self.owed.clear();
        self.roots = roots;
        let shallow = self.roots.shallow.clone();
        let recursive = self.roots.recursive.clone();
        for root in shallow {
            self.add_tree(&root, false, tick);
        }
        for root in recursive {
            self.add_tree(&root, true, tick);
        }
    }

    /// Watches every directory the walk from `start` reaches, and returns those that had
    /// no watch before, with their watches.
    fn add_tree(
        &mut self,
        start: &[u8],
        recursive: bool,
        tick: &mut dyn FnMut(),
    ) -> Vec<(i32, Vec<u8>)> {
        let mut added = Vec::new();
        for directory in walk::directories_under(&self.root, start, &self.roots, recursive, tick) {
            tick();
            if let Some(wd) = self.add_one(&directory) {
                added.push((wd, directory));
            }
        }
        added
    }

    /// Puts a watch on one directory, and returns it when the directory had none before.
    fn add_one(&mut self, relative: &[u8]) -> Option<i32> {
        let absolute = paths::absolute(&self.root, relative);
        let Ok(c) = std::ffi::CString::new(absolute.as_os_str().as_bytes()) else { return None };
        let wd = match self.add_watch(&c, relative) {
            Ok(wd) => wd,
            Err(error) => {
                // A watch refused for want of permission or of watches is tried again
                // until it can be had (`retry`), with one complaint when it is first
                // refused, not one a try. EACCES is a directory the account cannot read,
                // or cannot reach for want of search permission above it (`SQ-091`);
                // ENOSPC is `max_user_watches`, a limit per user that other programs'
                // watches count against too, and ENOMEM the kernel's memory for them
                // (`SQ-092`). Until then the agent is told to sweep, because the watch
                // set is incomplete.
                let reason = match error.raw_os_error() {
                    Some(libc::EACCES) => error.to_string(),
                    Some(libc::ENOSPC) => {
                        self.exhausted = true;
                        "the inotify watch limit (fs.inotify.max_user_watches) is reached"
                            .to_string()
                    }
                    Some(libc::ENOMEM) => {
                        self.exhausted = true;
                        error.to_string()
                    }
                    _ => {
                        self.complain(format!(
                            "could not watch {}: {}",
                            String::from_utf8_lossy(relative),
                            error
                        ));
                        return None;
                    }
                };
                if self.refused.insert(relative.to_vec()) {
                    self.complain(format!(
                        "could not watch {}: {}",
                        String::from_utf8_lossy(relative),
                        reason
                    ));
                }
                return None;
            }
        };
        self.refused.remove(relative);
        self.watched.insert(wd, relative.to_vec()).is_none().then_some(wd)
    }

    #[cfg_attr(not(test), allow(unused_variables))]
    fn add_watch(&self, path: &std::ffi::CStr, relative: &[u8]) -> std::io::Result<i32> {
        #[cfg(test)]
        if let Some(limit) = self.watch_limit {
            // The kernel counts a second watch on a watched inode as the first one.
            if self.watched.len() >= limit && !self.watched.values().any(|w| w == relative) {
                return Err(std::io::Error::from_raw_os_error(libc::ENOSPC));
            }
        }
        let wd = unsafe { libc::inotify_add_watch(self.fd, path.as_ptr(), MASK) };
        if wd < 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(wd)
        }
    }

    /// Keeps the first complaint of a poll; the agent's answer to any of them is a sweep.
    fn complain(&mut self, complaint: String) {
        if self.complaint.is_none() {
            self.complaint = Some(complaint);
        }
    }

    /// Waits up to `timeout` for events and drains everything queued, coalesced. `tick` is
    /// called throughout the walk of a directory that appeared inside a recursive root.
    ///
    /// A complaint goes out on the first poll after it was recorded, whether or not any
    /// event came: one recorded by `set_roots` may have none to travel with.
    pub fn poll(&mut self, timeout: Duration, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        self.accessible.clear();
        let mut fds = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
        let millis = timeout.as_millis().min(i32::MAX as u128) as i32;
        let ready = unsafe { libc::poll(&mut fds, 1, millis) };
        if ready > 0 {
            let mut buffer = vec![0u8; 64 * 1024];
            loop {
                let read = unsafe {
                    libc::read(self.fd, buffer.as_mut_ptr() as *mut libc::c_void, buffer.len())
                };
                if read <= 0 {
                    break;
                }
                self.decode(&buffer[..read as usize], out, tick);
            }
        }
        self.flush_pending_moves(out);
        if Instant::now() >= self.retry_at {
            self.retry(out, tick);
        }
        if let Some(complaint) = self.complaint.take() {
            out.push_overflow(complaint);
        }
    }

    /// Tries again every directory refused a watch and every directory owed a `rescan`
    /// (`SQ-091`, `SQ-092`). A refused directory that can be watched now is, with
    /// everything under it a recursive watch reaches, and each directory that gains a
    /// watch is reported as `rescan`, or owed one while the account cannot read and
    /// search it: nothing saw what changed in it while it had none. An owed directory is
    /// reported once the account can read and search it. One that has gone is dropped,
    /// since the watch on the directory it sat in reports that. The pass ends at the
    /// first watch refused for want of watches, and a directory is walked only once its
    /// own watch is in place, so a retry that cannot succeed costs next to nothing.
    fn retry(&mut self, out: &mut Coalescer, tick: &mut dyn FnMut()) {
        self.retry_at = Instant::now() + walk::RETRY_INTERVAL;
        self.exhausted = false;
        for directory in self.refused.clone() {
            if self.exhausted {
                break;
            }
            // Watched since the pass began, by the walk of a directory above it.
            if !self.refused.contains(&directory) {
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
            let Some(wd) = self.add_one(&directory) else {
                continue;
            };
            self.rescan_or_owe(wd, directory.clone(), out);
            if self.roots.is_walked(&directory) {
                for (wd, below) in self.add_tree(&directory, true, tick) {
                    self.rescan_or_owe(wd, below, out);
                }
            }
        }
        for (wd, directory) in self.owed.clone() {
            if self.watched.get(&wd) != Some(&directory) {
                self.owed.remove(&wd);
            } else if self.is_accessible(&directory) {
                self.owed.remove(&wd);
                out.push_rescan(directory);
            }
        }
    }

    /// Reports `directory`, which has just gained watch `wd`, as `rescan` if the account
    /// can read and search it now, and owes it one otherwise: `inotify_add_watch` asks
    /// only for read permission, and a listing needs search permission too.
    fn rescan_or_owe(&mut self, wd: i32, directory: Vec<u8>, out: &mut Coalescer) {
        if self.is_accessible(&directory) {
            out.push_rescan(directory);
        } else {
            self.owed.insert(wd, directory);
        }
    }

    /// Whether the account can read and search `directory`, which takes search
    /// permission on every directory above it as well. The kqueue build asks the same
    /// question the same way (`walk::can_list`).
    fn is_accessible(&mut self, directory: &[u8]) -> bool {
        if let Some(&known) = self.accessible.get(directory) {
            return known;
        }
        let known = walk::can_list(&paths::absolute(&self.root, directory));
        self.accessible.insert(directory.to_vec(), known);
        known
    }

    /// The inotify record is a fixed header followed by a NUL-padded name. It is read as
    /// bytes: a filename is bytes.
    fn decode(&mut self, mut data: &[u8], out: &mut Coalescer, tick: &mut dyn FnMut()) {
        const HEADER: usize = 16;
        while data.len() >= HEADER {
            let wd = i32::from_ne_bytes([data[0], data[1], data[2], data[3]]);
            let mask = u32::from_ne_bytes([data[4], data[5], data[6], data[7]]);
            let cookie = u32::from_ne_bytes([data[8], data[9], data[10], data[11]]);
            let length = u32::from_ne_bytes([data[12], data[13], data[14], data[15]]) as usize;
            if data.len() < HEADER + length {
                return;
            }
            let name = &data[HEADER..HEADER + length];
            let name = match name.iter().position(|&b| b == 0) {
                Some(end) => &name[..end],
                None => name,
            };
            self.handle(wd, mask, cookie, name, out, tick);
            data = &data[HEADER + length..];
        }
    }

    fn handle(
        &mut self,
        wd: i32,
        mask: u32,
        cookie: u32,
        name: &[u8],
        out: &mut Coalescer,
        tick: &mut dyn FnMut(),
    ) {
        if mask & libc::IN_Q_OVERFLOW != 0 {
            // The `overflow` event: the agent runs a sweep rather than silently missing
            // changes.
            out.push_overflow("the kernel event queue overflowed");
            return;
        }
        if mask & libc::IN_IGNORED != 0 {
            self.watched.remove(&wd);
            return;
        }
        let Some(directory) = self.watched.get(&wd).cloned() else { return };

        if mask & (libc::IN_DELETE_SELF | libc::IN_MOVE_SELF) != 0 {
            // The watched directory itself went. A watch on the directory it sat in reports
            // that as a delete or a rename, and a recursive walk always holds one for every
            // directory below its root. A root's parent need not be watched at all, so a
            // root seen going only here says so itself.
            self.watched.remove(&wd);
            if self.roots.is_root(&directory) && !self.parent_is_watched(&directory) {
                out.push_root_gone(directory);
            }
            return;
        }
        if name.is_empty() || paths::is_ignored(name) {
            return;
        }
        // The kernel names the entry whatever the directory's mode, but the agent learns
        // about a new name by listing the directory, which fails while the account cannot
        // read or search it. It is listed again once the account can (`retry`).
        if !self.is_accessible(&directory) {
            self.owed.insert(wd, directory.clone());
        }
        // Every entry of a watched directory is reported, an excluded directory's own
        // entry included: an exclusion prunes the watch below it, and its creation,
        // deletion or rename is still news of the directory it sits in.
        let relative = paths::join(&directory, name);
        if !paths::is_well_formed(&relative) {
            return;
        }
        let is_dir = mask & libc::IN_ISDIR != 0;

        if mask & libc::IN_MOVED_FROM != 0 {
            self.pending_moves.insert(cookie, relative);
            return;
        }
        if mask & libc::IN_MOVED_TO != 0 {
            let meta = self.meta_of(&relative);
            match self.pending_moves.remove(&cookie) {
                // A real rename, with the identifier preserved on the agent's side.
                Some(from) => out.push_rename(from, relative.clone(), meta),
                // A move in from outside the watched set is a create, not a rename: there
                // is no identifier on our side to preserve.
                None => out.push(Op::Create, relative.clone(), meta),
            }
            if is_dir {
                self.rewatch(&relative, out, tick);
            }
            return;
        }
        if mask & libc::IN_CREATE != 0 {
            out.push(Op::Create, relative.clone(), self.meta_of(&relative));
            if is_dir {
                self.rewatch(&relative, out, tick);
            }
            return;
        }
        if mask & libc::IN_DELETE != 0 {
            out.push(Op::Delete, relative, Meta::default());
            return;
        }
        if mask & (libc::IN_CLOSE_WRITE | libc::IN_ATTRIB) != 0 {
            out.push(Op::Modify, relative.clone(), self.meta_of(&relative));
        }
    }

    /// A directory that appeared inside a recursive root has to be watched, and whatever
    /// was put into it between the `mkdir` and the `inotify_add_watch` has to be
    /// reported: the kernel tells us nothing about a window we were not watching. The
    /// directory, or one under it, that the walk could not read is owed a `rescan` if it
    /// has a watch, as the kqueue build reports its first complete reading of one. One
    /// without a watch was refused it, and the retry that watches it reports or owes it.
    fn rewatch(&mut self, relative: &[u8], out: &mut Coalescer, tick: &mut dyn FnMut()) {
        if !self.roots.is_walked(relative) {
            return;
        }
        self.add_tree(relative, true, tick);
        let mut options = walk::SweepOptions::new(&self.root, &self.roots);
        options.limit = 20_000;
        let scoped = RootSet {
            recursive: vec![relative.to_vec()],
            excluded: self.roots.excluded.clone(),
            ..Default::default()
        };
        let mut scoped_options = walk::SweepOptions::new(&self.root, &scoped);
        scoped_options.limit = options.limit;
        let mut unreadable = Vec::new();
        for event in walk::sweep_collecting(&scoped_options, tick, &mut unreadable) {
            if let crate::proto::Event::Change { path, meta, .. } = event {
                if path != relative {
                    out.push(Op::Create, path, meta);
                }
            }
        }
        let unreadable: BTreeSet<Vec<u8>> = unreadable.into_iter().collect();
        if !unreadable.is_empty() {
            for (wd, directory) in &self.watched {
                if unreadable.contains(directory) {
                    self.owed.insert(*wd, directory.clone());
                }
            }
        }
    }

    /// A `MOVED_FROM` with no partner in the same drain is a move out of the watched set,
    /// which is a delete as far as the agent is concerned.
    fn flush_pending_moves(&mut self, out: &mut Coalescer) {
        for (_, from) in self.pending_moves.drain() {
            out.push(Op::Delete, from, Meta::default());
        }
    }

    fn meta_of(&self, relative: &[u8]) -> Meta {
        fsmeta::lstat(&paths::absolute(&self.root, relative))
            .map(|s| s.meta)
            .unwrap_or_default()
    }

    fn parent_is_watched(&self, relative: &[u8]) -> bool {
        paths::parent(relative)
            .is_some_and(|parent| self.watched.values().any(|watched| watched == parent))
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        unsafe { libc::close(self.fd) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::Event;
    use std::fs;

    struct Temp(PathBuf);
    impl Temp {
        fn new(name: &str) -> Temp {
            let mut p = std::env::temp_dir();
            p.push(format!("sshdrive-helper-inotify-{}-{}", name, std::process::id()));
            let _ = fs::remove_dir_all(&p);
            fs::create_dir_all(&p).unwrap();
            Temp(p)
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            // A test that takes a mode away gives it back, unless it failed first.
            let _ = std::process::Command::new("chmod").arg("-R").arg("u+rwx").arg(&self.0).status();
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// Drains for up to a second, which is far longer than inotify needs and short enough
    /// that a broken watcher fails the test rather than hanging the suite.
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

    fn chmod(path: &Path, mode: u32) {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
    }

    /// A mode takes nothing away from root, and the permission tests are about one that
    /// does.
    fn skipped_as_root() -> bool {
        unsafe { libc::geteuid() == 0 }
    }

    /// Puts the retry of refused and owed directories out of a test's reach, so it runs
    /// only where the test asks for it.
    fn hold_retry(watcher: &mut Watcher) {
        watcher.retry_at = Instant::now() + Duration::from_secs(3600);
    }

    /// Drains with the retry due.
    fn drain_retrying(watcher: &mut Watcher) -> Vec<Event> {
        watcher.retry_at = Instant::now();
        let events = drain(watcher);
        hold_retry(watcher);
        events
    }

    /// A pinned `docs`, the location root watched one level deep, as the agent sends a
    /// pin, and `docs/sub` holding `c.txt`.
    fn pinned_tree(name: &str) -> (Temp, Watcher) {
        let temp = Temp::new(name);
        fs::create_dir_all(temp.0.join("docs/sub")).unwrap();
        fs::write(temp.0.join("docs/sub/c.txt"), b"c").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        hold_retry(&mut watcher);
        watcher.set_roots(
            RootSet { shallow: vec![Vec::new()], recursive: vec![b"docs".to_vec()], ..Default::default() },
            &mut || {},
        );
        (temp, watcher)
    }

    #[test]
    fn create_modify_rename_and_delete_all_arrive() {
        let temp = Temp::new("basic");
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { shallow: vec![Vec::new()], ..Default::default() }, &mut || {});

        fs::write(temp.0.join("a.txt"), b"one").unwrap();
        let events = drain(&mut watcher);
        assert!(ops(&events).contains(&("create".into(), "a.txt".into())), "{:?}", ops(&events));

        fs::write(temp.0.join("a.txt"), b"two!").unwrap();
        let events = drain(&mut watcher);
        let seen = ops(&events);
        assert!(seen.iter().any(|(op, p)| p == "a.txt" && (op == "modify" || op == "create")), "{seen:?}");

        fs::rename(temp.0.join("a.txt"), temp.0.join("b.txt")).unwrap();
        let events = drain(&mut watcher);
        assert!(
            ops(&events).contains(&("rename<-a.txt".into(), "b.txt".into())),
            "{:?}",
            ops(&events)
        );

        fs::remove_file(temp.0.join("b.txt")).unwrap();
        let events = drain(&mut watcher);
        assert!(ops(&events).contains(&("delete".into(), "b.txt".into())), "{:?}", ops(&events));
    }

    #[test]
    fn a_chmod_is_reported_which_is_the_case_the_mmin_sweep_misses() {
        let temp = Temp::new("chmod");
        fs::write(temp.0.join("f.txt"), b"x").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { shallow: vec![Vec::new()], ..Default::default() }, &mut || {});
        fs::set_permissions(temp.0.join("f.txt"), std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let events = drain(&mut watcher);
        assert!(ops(&events).iter().any(|(op, p)| p == "f.txt" && op == "modify"), "{:?}", ops(&events));
    }

    #[test]
    fn a_new_directory_under_a_recursive_root_is_watched_and_its_contents_reported() {
        let temp = Temp::new("recursive");
        let mut watcher = Watcher::new(&temp.0).unwrap();
        let roots = RootSet { recursive: vec![Vec::new()], ..Default::default() };
        watcher.set_roots(roots, &mut || {});

        fs::create_dir(temp.0.join("sub")).unwrap();
        fs::write(temp.0.join("sub/inside.txt"), b"x").unwrap();
        let events = drain(&mut watcher);
        let seen = ops(&events);
        assert!(seen.iter().any(|(_, p)| p == "sub"), "{seen:?}");
        assert!(seen.iter().any(|(_, p)| p == "sub/inside.txt"), "{seen:?}");

        // And the new directory is really watched from now on.
        fs::write(temp.0.join("sub/later.txt"), b"y").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.iter().any(|(_, p)| p == "sub/later.txt"), "{seen:?}");
    }

    #[test]
    fn a_shallow_root_does_not_watch_below_itself() {
        let temp = Temp::new("shallow");
        fs::create_dir(temp.0.join("sub")).unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { shallow: vec![Vec::new()], ..Default::default() }, &mut || {});
        assert_eq!(watcher.watch_count(), 1);
        fs::write(temp.0.join("sub/deep.txt"), b"x").unwrap();
        assert!(ops(&drain(&mut watcher)).is_empty());
    }

    #[test]
    fn the_ignore_list_and_the_exclusions_are_applied_to_events() {
        let temp = Temp::new("ignored");
        fs::create_dir_all(temp.0.join("pin/big")).unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet {
            recursive: vec![b"pin".to_vec()],
            excluded: vec![b"pin/big".to_vec()],
            ..Default::default()
        }, &mut || {});
        fs::write(temp.0.join("pin/.sshdrive-upload-aabbccdd-9"), b"x").unwrap();
        fs::write(temp.0.join("pin/big/huge.bin"), b"x").unwrap();
        assert!(ops(&drain(&mut watcher)).is_empty());
        fs::write(temp.0.join("pin/real.txt"), b"x").unwrap();
        assert!(ops(&drain(&mut watcher)).iter().any(|(_, p)| p == "pin/real.txt"));
    }

    /// A directory inside an excluded subtree that is a root for its own reason is
    /// watched as one: a shallow root opened there sees its children, a directory
    /// re-pinned there sees everything under it, and the rest of the subtree stays
    /// unwatched.
    #[test]
    fn a_root_inside_an_excluded_subtree_is_watched_as_a_root() {
        let temp = Temp::new("rooted-exclusion");
        fs::create_dir_all(temp.0.join("pin/big/2026/q1")).unwrap();
        fs::create_dir_all(temp.0.join("pin/big/2025")).unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet {
            shallow: vec![b"pin/big".to_vec()],
            recursive: vec![b"pin".to_vec(), b"pin/big/2026".to_vec()],
            excluded: vec![b"pin/big".to_vec()],
        }, &mut || {});
        fs::write(temp.0.join("pin/big/2025/old.bin"), b"x").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.is_empty(), "{seen:?}");
        fs::write(temp.0.join("pin/big/opened.txt"), b"x").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.iter().any(|(_, p)| p == "pin/big/opened.txt"), "{seen:?}");
        fs::write(temp.0.join("pin/big/2026/q1/new.bin"), b"x").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.iter().any(|(_, p)| p == "pin/big/2026/q1/new.bin"), "{seen:?}");
    }

    /// The exclusion prunes the watch below the excluded directory, not the directory's
    /// own entry in its parent: a rename or deletion of it on the server arrives.
    #[test]
    fn an_excluded_directorys_own_entry_is_reported_from_its_parent() {
        let temp = Temp::new("excluded-entry");
        fs::create_dir_all(temp.0.join("pin/big")).unwrap();
        fs::create_dir_all(temp.0.join("pin/raw")).unwrap();
        fs::write(temp.0.join("pin/raw/clip.mov"), b"x").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet {
            recursive: vec![b"pin".to_vec()],
            excluded: vec![b"pin/big".to_vec(), b"pin/raw".to_vec()],
            ..Default::default()
        }, &mut || {});
        fs::rename(temp.0.join("pin/big"), temp.0.join("pin/old")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&("rename<-pin/big".into(), "pin/old".into())), "{seen:?}");
        fs::remove_dir_all(temp.0.join("pin/raw")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![("delete".to_string(), "pin/raw".to_string())]);
    }

    // J17: a root whose parent is not watched, deleted or renamed on the server.

    /// Two roots two levels down in a directory nothing watches, as a pinned directory
    /// and an opened one are: the root's own watch is the only one that sees it go.
    fn roots_with_unwatched_parents(name: &str) -> (Temp, Watcher) {
        let temp = Temp::new(name);
        fs::create_dir_all(temp.0.join("work/projects/app/src")).unwrap();
        fs::create_dir_all(temp.0.join("work/notes")).unwrap();
        fs::write(temp.0.join("work/projects/app/src/main.c"), b"x").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet {
            shallow: vec![b"work/notes".to_vec()],
            recursive: vec![b"work/projects/app".to_vec()],
            ..Default::default()
        }, &mut || {});
        (temp, watcher)
    }

    #[test]
    fn a_root_deleted_where_its_parent_is_not_watched_says_so() {
        let (temp, mut watcher) = roots_with_unwatched_parents("root-deleted");
        fs::remove_dir_all(temp.0.join("work/projects/app")).unwrap();
        fs::remove_dir(temp.0.join("work/notes")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&("root_gone".into(), "work/projects/app".into())), "{seen:?}");
        assert!(seen.contains(&("root_gone".into(), "work/notes".into())), "{seen:?}");
        // Never a delete of the root: the agent applies those at once, past the guard.
        assert!(!seen.contains(&("delete".into(), "work/projects/app".into())), "{seen:?}");
        // A directory under the recursive root is reported by the watch on its parent.
        assert!(seen.contains(&("delete".into(), "work/projects/app/src".into())), "{seen:?}");
        assert!(!seen.contains(&("root_gone".into(), "work/projects/app/src".into())), "{seen:?}");
    }

    #[test]
    fn a_root_renamed_where_its_parent_is_not_watched_says_so() {
        let (temp, mut watcher) = roots_with_unwatched_parents("root-renamed");
        fs::rename(temp.0.join("work/projects/app"), temp.0.join("work/projects/tool")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![("root_gone".to_string(), "work/projects/app".to_string())]);
    }

    /// A root in a watched directory goes the ordinary way: the watch on its parent
    /// reports the delete or the rename, with the identifier kept.
    #[test]
    fn a_root_whose_parent_is_watched_is_reported_by_the_parent() {
        let temp = Temp::new("root-parent-watched");
        fs::create_dir_all(temp.0.join("a")).unwrap();
        fs::create_dir_all(temp.0.join("b")).unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet {
            shallow: vec![Vec::new(), b"a".to_vec(), b"b".to_vec()],
            ..Default::default()
        }, &mut || {});
        fs::remove_dir(temp.0.join("a")).unwrap();
        fs::rename(temp.0.join("b"), temp.0.join("c")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&("delete".into(), "a".into())), "{seen:?}");
        assert!(seen.contains(&("rename<-b".into(), "c".into())), "{seen:?}");
        assert!(!seen.iter().any(|(op, _)| op == "root_gone"), "{seen:?}");
    }

    /// SQ-091: inotify reads no directory to say what changed in it. A watched directory
    /// that loses read or search permission keeps its watch, and the watch on its parent
    /// reports the mode change; nothing in it is reported deleted, and a change inside it
    /// is still reported as the kernel saw it.
    #[test]
    fn a_directory_that_loses_read_or_search_permission_reports_nothing_deleted() {
        use std::os::unix::fs::PermissionsExt;
        let temp = Temp::new("unreadable");
        let sub = temp.0.join("docs/sub");
        fs::create_dir_all(&sub).unwrap();
        fs::write(sub.join("c.txt"), b"c").unwrap();
        fs::write(sub.join("d.txt"), b"d").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        let chmod = |mode: u32| fs::set_permissions(&sub, fs::Permissions::from_mode(mode)).unwrap();
        for mode in [0o311, 0o755, 0o644, 0o755] {
            chmod(mode);
            let seen = ops(&drain(&mut watcher));
            assert_eq!(seen, vec![("modify".to_string(), "docs/sub".to_string())], "{mode:o}");
        }
        chmod(0o311);
        drain(&mut watcher);
        fs::remove_file(sub.join("d.txt")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert_eq!(seen, vec![("delete".to_string(), "docs/sub/d.txt".to_string())]);
        chmod(0o755);
    }

    /// A watch `set_roots` could not establish is reported on the next poll, with no event
    /// anywhere in the watched set to carry it: the agent's answer is a sweep, and the
    /// directory may never change again.
    #[test]
    fn a_watch_the_root_set_could_not_establish_is_reported_without_an_event() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = Temp::new("refused-complaint");
        let locked = temp.0.join("docs/locked");
        fs::create_dir_all(&locked).unwrap();
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        let mut out = Coalescer::new();
        watcher.poll(Duration::from_millis(50), &mut out, &mut || {});
        let reasons: Vec<String> = out
            .drain()
            .into_iter()
            .filter_map(|e| match e {
                Event::Overflow { reason } => Some(reason),
                _ => None,
            })
            .collect();
        assert_eq!(reasons, vec!["could not watch docs/locked: Permission denied (os error 13)".to_string()]);
    }

    // SQ-091: what changed in a directory while it could not be watched, or read, is
    // listed once it can be.

    /// A directory without read permission when the root set arrives gets no watch. It
    /// is tried again, quietly, and once its mode is back it is watched with the
    /// directory under it and both are reported as `rescan`.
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
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        drain(&mut watcher);
        let seen = drain_retrying(&mut watcher);
        assert!(seen.is_empty(), "still refused, and complained about once: {seen:?}");

        chmod(&locked, 0o755);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("modify", "docs/locked")]);
        let seen = ops(&drain_retrying(&mut watcher));
        assert_eq!(seen, vec![pair("rescan", "docs/locked"), pair("rescan", "docs/locked/deep")]);
        fs::write(locked.join("deep/new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/locked/deep/new.txt")), "{seen:?}");
    }

    /// A file created in a directory the account cannot read is named by the watch, and
    /// the agent's listing of the directory fails. The directory is reported as
    /// `rescan` once the account can read it again, and not before.
    #[test]
    fn a_directory_changed_while_it_could_not_be_read_is_rescanned_once_it_can() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("owed");
        let sub = temp.0.join("docs/sub");
        chmod(&sub, 0o311);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("modify", "docs/sub")]);
        fs::write(sub.join("e.txt"), b"e").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/sub/e.txt")), "{seen:?}");
        assert!(ops(&drain_retrying(&mut watcher)).is_empty());

        chmod(&sub, 0o755);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("modify", "docs/sub")]);
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", "docs/sub")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty(), "once");
    }

    /// The same where the directory above loses search permission, which raises nothing
    /// on the watch below it: the file is created through a descriptor opened before.
    #[test]
    fn a_directory_changed_while_the_one_above_could_not_be_searched_is_rescanned() {
        use std::os::unix::io::AsRawFd;
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("owed-above");
        let docs = temp.0.join("docs");
        let sub = fs::File::open(docs.join("sub")).unwrap();
        chmod(&docs, 0o644);
        drain(&mut watcher);
        let name = std::ffi::CString::new("e.txt").unwrap();
        let flags = libc::O_CREAT | libc::O_WRONLY | libc::O_CLOEXEC;
        let fd = unsafe { libc::openat(sub.as_raw_fd(), name.as_ptr(), flags, 0o644) };
        assert!(fd >= 0, "{}", std::io::Error::last_os_error());
        unsafe { libc::close(fd) };
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", "docs/sub/e.txt")), "{seen:?}");

        chmod(&docs, 0o755);
        let seen = ops(&drain(&mut watcher));
        assert!(!seen.iter().any(|(op, _)| op == "rescan"), "{seen:?}");
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", "docs/sub")]);
    }

    // J24: a directory whose open is refused where `access(2)` grants it (SQ-094).

    /// Has Landlock refuse every open of a directory on the calling thread from now on,
    /// and nothing else. Any process may do this to itself, it reaches no other thread,
    /// and `access(2)`, which Landlock never consults, goes on granting what the mode
    /// allows. `false` where the kernel has no Landlock or filters the call.
    fn refuse_directory_opens_on_this_thread() -> bool {
        const LANDLOCK_ACCESS_FS_READ_DIR: u64 = 1 << 3;
        let handled: u64 = LANDLOCK_ACCESS_FS_READ_DIR;
        let size = std::mem::size_of::<u64>();
        let zero: libc::c_ulong = 0;
        let ruleset = unsafe {
            libc::syscall(libc::SYS_landlock_create_ruleset, &handled as *const u64, size, zero)
        };
        if ruleset < 0 {
            let error = std::io::Error::last_os_error();
            match error.raw_os_error() {
                Some(libc::ENOSYS | libc::EOPNOTSUPP | libc::EPERM) => return false,
                _ => panic!("landlock_create_ruleset: {error}"),
            }
        }
        let restricted = unsafe {
            libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1 as libc::c_ulong, zero, zero, zero) == 0
                && libc::syscall(libc::SYS_landlock_restrict_self, ruleset, zero) == 0
        };
        let error = std::io::Error::last_os_error();
        unsafe { libc::close(ruleset as libc::c_int) };
        assert!(restricted, "landlock_restrict_self: {error}");
        true
    }

    fn access_grants_read_and_search(path: &Path) -> bool {
        let path = std::ffi::CString::new(path.as_os_str().as_bytes()).unwrap();
        unsafe { libc::access(path.as_ptr(), libc::R_OK | libc::X_OK) == 0 }
    }

    /// A file is created in `docs/sub` on a thread where Landlock refuses every open of
    /// a directory and `access(2)` still grants this one. The directory is owed a
    /// `rescan`, as one whose mode refuses the read is, and is reported once it opens
    /// again, and not before.
    #[test]
    fn a_directory_changed_while_its_open_was_refused_is_rescanned_once_it_opens() {
        let (temp, mut watcher) = pinned_tree("owed-open");
        let sub = temp.0.join("docs/sub");
        let refused = std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    if !refuse_directory_opens_on_this_thread() {
                        return None;
                    }
                    assert!(fs::read_dir(&sub).is_err(), "the open is refused");
                    assert!(access_grants_read_and_search(&sub), "access(2) grants it");
                    fs::write(sub.join("e.txt"), b"e").unwrap();
                    let seen = ops(&drain(&mut watcher));
                    assert!(seen.contains(&pair("create", "docs/sub/e.txt")), "{seen:?}");
                    Some(ops(&drain_retrying(&mut watcher)))
                })
                .join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
        });
        let Some(retried) = refused else {
            return;
        };
        assert!(retried.is_empty(), "{retried:?}");
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", "docs/sub")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty(), "once");
    }

    // J25: a directory that appears inside a recursive root where the account cannot
    // list it (SQ-091).

    /// `x` is moved into the pinned `docs` holding `a.txt` and `inner`, which holds
    /// `b.txt`, and the account can read each of the two directories and search neither.
    /// The walk of `docs/x` reports nothing under it, and `inner` gets no watch. Each is
    /// reported as `rescan` once the account can list it, and not before: `docs/x` once
    /// its mode is back, though `inner` gains its watch then, and `inner` once its own
    /// mode is.
    #[test]
    fn a_directory_that_appears_where_it_cannot_be_listed_is_rescanned_once_it_can() {
        if skipped_as_root() {
            return;
        }
        let (temp, mut watcher) = pinned_tree("appears-unlisted");
        let staged = temp.0.join("staged");
        fs::create_dir_all(staged.join("x/inner")).unwrap();
        fs::write(staged.join("x/a.txt"), b"a").unwrap();
        fs::write(staged.join("x/inner/b.txt"), b"b").unwrap();
        chmod(&staged.join("x/inner"), 0o600);
        chmod(&staged.join("x"), 0o600);
        drain(&mut watcher);

        let x = temp.0.join("docs/x");
        fs::rename(staged.join("x"), &x).unwrap();
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("create", "docs/x")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty());

        chmod(&x, 0o755);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("modify", "docs/x")]);
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", "docs/x")]);

        chmod(&x.join("inner"), 0o755);
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("modify", "docs/x/inner")]);
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", "docs/x/inner")]);
        assert!(ops(&drain_retrying(&mut watcher)).is_empty(), "once each");
    }

    // SQ-092: a watch refused for want of watches is tried again as watches come free.

    /// Past `max_user_watches` a watch is refused with `ENOSPC`, complained about once
    /// and tried again quietly, the retry stopping at the first refusal. A watched
    /// directory that is deleted gives its watch back, and the next retry watches a
    /// refused directory with it and reports it as `rescan`.
    #[test]
    fn a_directory_refused_for_want_of_watches_is_watched_once_one_comes_free() {
        let temp = Temp::new("watch-limit");
        for name in ["a", "b", "c", "d", "e"] {
            fs::create_dir_all(temp.0.join("docs").join(name)).unwrap();
        }
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.watch_limit = Some(4);
        hold_retry(&mut watcher);
        watcher.set_roots(RootSet { recursive: vec![b"docs".to_vec()], ..Default::default() }, &mut || {});
        let reasons: Vec<String> = drain(&mut watcher)
            .into_iter()
            .filter_map(|e| match e {
                Event::Overflow { reason } => Some(reason),
                _ => None,
            })
            .collect();
        assert_eq!(reasons.len(), 1, "{reasons:?}");
        assert!(
            reasons[0].ends_with(": the inotify watch limit (fs.inotify.max_user_watches) is reached"),
            "{reasons:?}"
        );
        assert_eq!((watcher.watch_count(), watcher.refused.len()), (4, 2));
        assert!(drain_retrying(&mut watcher).is_empty(), "still refused, and quietly");

        let watched = watcher.watched.values().find(|p| p.as_slice() != b"docs").unwrap().clone();
        let watched = String::from_utf8(watched).unwrap();
        fs::remove_dir(temp.0.join(&watched)).unwrap();
        assert_eq!(ops(&drain(&mut watcher)), vec![pair("delete", &watched)]);
        let next = String::from_utf8(watcher.refused.iter().next().unwrap().clone()).unwrap();
        assert_eq!(ops(&drain_retrying(&mut watcher)), vec![pair("rescan", &next)]);
        assert_eq!((watcher.watch_count(), watcher.refused.len()), (4, 1));
        fs::write(temp.0.join(&next).join("new.txt"), b"n").unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&pair("create", &format!("{next}/new.txt"))), "{seen:?}");
    }

    #[test]
    fn a_burst_of_writes_to_one_file_is_one_line() {
        let temp = Temp::new("burst");
        let mut watcher = Watcher::new(&temp.0).unwrap();
        watcher.set_roots(RootSet { shallow: vec![Vec::new()], ..Default::default() }, &mut || {});
        for i in 0..50 {
            fs::write(temp.0.join("hot.log"), format!("{i}")).unwrap();
        }
        let events = drain(&mut watcher);
        let for_path: Vec<_> = ops(&events).into_iter().filter(|(_, p)| p == "hot.log").collect();
        assert_eq!(for_path.len(), 1, "{for_path:?}");
    }

    #[test]
    fn a_move_out_of_the_watched_set_is_a_delete() {
        let temp = Temp::new("moveout");
        fs::create_dir(temp.0.join("watched")).unwrap();
        fs::create_dir(temp.0.join("elsewhere")).unwrap();
        fs::write(temp.0.join("watched/f.txt"), b"x").unwrap();
        let mut watcher = Watcher::new(&temp.0).unwrap();
        let roots = RootSet { shallow: vec![b"watched".to_vec()], ..Default::default() };
        watcher.set_roots(roots, &mut || {});
        fs::rename(temp.0.join("watched/f.txt"), temp.0.join("elsewhere/f.txt")).unwrap();
        let seen = ops(&drain(&mut watcher));
        assert!(seen.contains(&("delete".into(), "watched/f.txt".into())), "{seen:?}");
    }
}
