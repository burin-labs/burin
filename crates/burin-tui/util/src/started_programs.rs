//! Ends the programs a session started, and nothing else.
//!
//! Commands and language servers run in a process group of their own. One can
//! leave a program behind that no longer has a parent here, so they and what
//! they start are noted while they run.
//!
//! Tool servers share Burin's own group with what a person runs with `!` or in
//! their editor, and a program left behind there could be either's. So they are
//! looked up only when everything ends. Burin waits for `!` and the editor
//! before it does anything else, so neither is running then.
//!
//! Git gets a moment to finish, because one that is killed leaves its lock file
//! in the repository.
//!
//! What left its parent unnoticed is not known here, see [`may_have_left_one`].
//!
//! On Windows Harn holds its commands in a job, which ends with the engine.

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub use imp::{end_all, follow, follow_closely, leave_alone, may_have_left_one};

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod other {
    pub fn follow() {}
    pub fn follow_closely(_closely: bool) {}
    pub fn leave_alone(_pid: u32) {}
    pub fn end_all() {}
    #[must_use]
    pub fn may_have_left_one(_project_root: &std::path::Path) -> bool {
        false
    }
}
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub use other::{end_all, follow, follow_closely, leave_alone, may_have_left_one};

#[cfg(any(target_os = "macos", target_os = "linux"))]
mod imp {
    use std::collections::{BTreeSet, HashSet};
    use std::path::Path;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Mutex, OnceLock, PoisonError};
    use std::thread::Thread;
    use std::time::{Duration, Instant};

    use super::table::{self, Program};

    const LOOK_AGAIN: Duration = Duration::from_millis(100);
    const LOOK_AGAIN_WHEN_IDLE: Duration = Duration::from_secs(5);
    const GIT_FINISHES: Duration = Duration::from_secs(1);
    /// How long Git takes to remove its lock file when asked to end.
    const GIT_CLEANS_UP: Duration = Duration::from_millis(200);

    #[derive(Default)]
    struct Session {
        programs: HashSet<Program>,
        /// Groups one of them led. A number stays taken while its group has a
        /// member, and an empty group is forgotten at the next look.
        groups: BTreeSet<i32>,
        left_alone: HashSet<Program>,
    }

    static SESSION: Mutex<Option<Session>> = Mutex::new(None);
    static FOLLOWING: AtomicBool = AtomicBool::new(false);
    static CLOSELY: AtomicBool = AtomicBool::new(true);
    static FOLLOWER: OnceLock<Option<Thread>> = OnceLock::new();

    fn with_session<T>(run: impl FnOnce(&mut Session) -> T) -> T {
        let mut session = SESSION.lock().unwrap_or_else(PoisonError::into_inner);
        run(session.get_or_insert_with(Session::default))
    }

    fn own_pid() -> i32 {
        std::process::id() as i32
    }

    /// Note what this process starts from now on.
    pub fn follow() {
        FOLLOWER.get_or_init(|| {
            FOLLOWING.store(true, Ordering::Release);
            std::thread::Builder::new()
                .name("burin-started-programs".to_string())
                .spawn(|| {
                    // Groups take a look at every program on Linux, so only
                    // every tenth time.
                    for groups in (0..10).cycle().map(|look| look == 0) {
                        let closely = CLOSELY.load(Ordering::Acquire);
                        with_session(|session| {
                            session.look(Some(own_pid()), groups || !closely, |_| {});
                        });
                        std::thread::park_timeout(if closely {
                            LOOK_AGAIN
                        } else {
                            LOOK_AGAIN_WHEN_IDLE
                        });
                    }
                })
                .ok()
                .map(|follower| follower.thread().clone())
        });
    }

    /// Whether anything runs that starts programs. Otherwise looking rarely is
    /// enough.
    pub fn follow_closely(closely: bool) {
        if CLOSELY.swap(closely, Ordering::AcqRel) != closely && closely {
            if let Some(Some(follower)) = FOLLOWER.get() {
                follower.unpark();
            }
        }
    }

    /// A program of Burin's own that is not the session's, such as the portal.
    pub fn leave_alone(pid: u32) {
        with_session(|session| session.leave_alone(pid as i32));
    }

    /// End everything noted, and what those programs started. Without
    /// [`follow`] nothing is this session's, and nothing ends.
    pub fn end_all() {
        if !FOLLOWING.load(Ordering::Acquire) {
            return;
        }
        with_session(|session| session.end(Some(own_pid())));
    }

    /// Whether a program without a parent, which is not one of the noted ones,
    /// started in the project since this process did.
    #[must_use]
    pub fn may_have_left_one(project_root: &Path) -> bool {
        let Some(me) = Program::read(own_pid()) else {
            return false;
        };
        let Ok(root) = std::fs::canonicalize(project_root) else {
            return false;
        };
        with_session(|session| {
            table::all().into_iter().filter_map(Program::read).any(|p| {
                p.parent == 1
                    && p.started > me.started
                    && !session.left_alone.contains(&p)
                    && !session.programs.contains(&p)
                    && table::directory(p.pid).is_some_and(|at| at.starts_with(&root))
            })
        })
    }

    impl Session {
        /// The follower may have noted it since it started.
        fn leave_alone(&mut self, pid: i32) {
            self.programs.retain(|p| p.pid != pid && p.group != pid);
            self.groups.remove(&pid);
            self.left_alone.extend(Program::read(pid));
        }

        /// Note the session's programs, handing each running one to `each`
        /// before looking at what it started. `me` is the process whose
        /// children count.
        fn look(&mut self, me: Option<i32>, groups: bool, mut each: impl FnMut(Program)) {
            self.programs.retain(Program::is_running);
            self.left_alone.retain(Program::is_running);
            let mut next: Vec<Program> = self.programs.iter().copied().collect();
            if let Some(me) = me {
                next.extend(started_by(me).filter(|p| p.group == p.pid));
            }
            if groups && !self.groups.is_empty() {
                let members = table::in_groups(&self.groups);
                self.groups = members.iter().map(|p| p.group).collect();
                next.extend(members);
            }
            let mut seen = HashSet::new();
            while let Some(program) = next.pop() {
                // The first program of the system is the parent of every
                // program that lost its own.
                if program.pid <= 1
                    || program.pid == own_pid()
                    || self.left_alone.contains(&program)
                    || !program.is_running()
                    || !seen.insert(program)
                {
                    continue;
                }
                each(program);
                next.extend(started_by(program.pid));
                if program.group == program.pid && self.groups.insert(program.pid) {
                    next.extend(table::in_groups(&BTreeSet::from([program.pid])));
                }
            }
            self.programs = seen;
        }

        fn end(&mut self, me: Option<i32>) {
            self.stop(me, false);
            self.wait_for_git(me, GIT_FINISHES);
            for git in self.git() {
                git.signal(libc::SIGTERM);
            }
            self.wait_for_git(me, GIT_CLEANS_UP);
            self.stop(me, true);
        }

        fn git(&self) -> Vec<Program> {
            let running = self.programs.iter().filter(|p| p.is_running());
            running.filter(|p| table::is_git(p.pid)).copied().collect()
        }

        /// A hook or another program it starts meanwhile still ends at once.
        fn wait_for_git(&mut self, me: Option<i32>, longest: Duration) {
            let end = Instant::now() + longest;
            while !self.git().is_empty() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(20));
                self.stop(me, false);
            }
        }

        fn stop(&mut self, me: Option<i32>, git_too: bool) {
            // Paused first: a paused program can't start another one and keeps
            // its number. A second look finds what was starting meanwhile.
            for _ in 0..3 {
                let mut paused = Vec::new();
                if let Some(me) = me {
                    let servers = started_by(me)
                        // Burin's own Git calls, which no reply started.
                        .filter(|p| !table::is_git(p.pid));
                    self.programs.extend(servers);
                }
                self.look(me, true, |program| {
                    if (git_too || !table::is_git(program.pid)) && program.pause() {
                        paused.push(program);
                    }
                });
                if paused.is_empty() {
                    return;
                }
                for program in paused {
                    program.signal(libc::SIGKILL);
                }
            }
        }
    }

    fn started_by(pid: i32) -> impl Iterator<Item = Program> {
        table::children(pid)
            .into_iter()
            .filter_map(Program::read)
            .filter(move |program| program.parent == pid)
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::unix::process::CommandExt;
        use std::process::{Child, Command, Stdio};

        fn shell(script: &str, directory: &Path, own_group: bool) -> Child {
            let mut command = Command::new("/bin/sh");
            command
                .args(["-c", script])
                .current_dir(directory)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if own_group {
                command.process_group(0);
            }
            command.spawn().unwrap()
        }

        fn written(path: &Path) -> Program {
            let end = Instant::now() + Duration::from_secs(20);
            loop {
                let pid = std::fs::read_to_string(path).unwrap_or_default();
                if let Some(program) = pid.trim().parse().ok().and_then(Program::read) {
                    return program;
                }
                assert!(Instant::now() < end, "{} never started", path.display());
                std::thread::sleep(Duration::from_millis(10));
            }
        }

        fn ends(program: Program) -> bool {
            let end = Instant::now() + Duration::from_secs(5);
            while program.is_running() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(10));
            }
            !program.is_running()
        }

        /// A command that runs, one that has ended and left a program behind,
        /// and what a person started from Burin's own group.
        #[test]
        fn the_sessions_programs_end_and_the_persons_stay() {
            let temp = tempfile::tempdir().unwrap();
            let at = |name: &str| temp.path().join(name);
            let mut session = Session::default();
            let mut running = shell("sleep 60 & echo $! > running; wait", temp.path(), true);
            let mut left = shell("sleep 61 & echo $! > left; sleep 1", temp.path(), true);
            let mut person = shell("exec sleep 62", temp.path(), false);
            let mut portal = shell("sleep 63 & echo $! > server; wait", temp.path(), true);
            let (running_child, left_behind) = (written(&at("running")), written(&at("left")));
            let portal_child = written(&at("server"));
            // Only this test's programs; others run in the same process.
            let keep = |session: &mut Session| {
                let mine = [&running, &left, &portal].map(|child| child.id() as i32);
                session.groups.retain(|group| mine.contains(group));
                session.programs.retain(|p| mine.contains(&p.group));
            };
            session.look(Some(own_pid()), true, |_| {});
            assert!(session.programs.contains(&portal_child), "noted first");
            session.leave_alone(portal.id() as i32);
            session.look(Some(own_pid()), true, |_| {});
            keep(&mut session);
            assert!(left.wait().unwrap().success());
            assert!(left_behind.is_running(), "the control must hold");

            // No child of this process is looked up any more, or the test would
            // end those of other tests.
            session.end(None);

            assert!(ends(running_child));
            assert!(ends(left_behind));
            assert!(!running.wait().unwrap().success());
            assert!(person.try_wait().unwrap().is_none());
            assert!(portal.try_wait().unwrap().is_none());
            assert!(portal_child.is_running());
            portal_child.signal(libc::SIGKILL);
            for child in [&mut person, &mut portal] {
                child.kill().unwrap();
                child.wait().unwrap();
            }
        }

        #[test]
        fn a_number_given_to_another_program_is_left_alone() {
            let temp = tempfile::tempdir().unwrap();
            let mut child = shell("exec sleep 60", temp.path(), true);
            let now = Program::read(child.id() as i32).unwrap();
            let before = Program {
                started: now.started - 1,
                ..now
            };

            assert!(!before.pause());
            before.signal(libc::SIGKILL);

            assert!(child.try_wait().unwrap().is_none());
            child.kill().unwrap();
            child.wait().unwrap();
        }

        #[test]
        fn a_program_without_a_parent_in_the_project_is_noticed() {
            let temp = tempfile::tempdir().unwrap();
            let (project, other) = (temp.path().join("project"), temp.path().join("other"));
            std::fs::create_dir(&project).unwrap();
            std::fs::create_dir(&other).unwrap();
            let mut starter = shell("sleep 64 & echo $! > pid", &project, true);
            let orphan = written(&project.join("pid"));
            starter.wait().unwrap();
            let end = Instant::now() + Duration::from_secs(5);
            while Program::read(orphan.pid).is_some_and(|p| p.parent != 1) && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(10));
            }

            let (here, elsewhere) = (may_have_left_one(&project), may_have_left_one(&other));

            orphan.signal(libc::SIGKILL);
            assert!(here);
            assert!(!elsewhere);
        }
    }
}

/// The system's list of programs.
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod table {
    use std::hash::{Hash, Hasher};

    /// A number is given to another program once its first one is gone, so the
    /// start time belongs to it.
    #[derive(Clone, Copy, Debug)]
    pub struct Program {
        pub pid: i32,
        pub started: u64,
        pub parent: i32,
        pub group: i32,
    }

    impl PartialEq for Program {
        fn eq(&self, other: &Self) -> bool {
            self.pid == other.pid && self.started == other.started
        }
    }
    impl Eq for Program {}
    impl Hash for Program {
        fn hash<H: Hasher>(&self, state: &mut H) {
            (self.pid, self.started).hash(state);
        }
    }

    impl Program {
        pub fn is_running(&self) -> bool {
            Self::read(self.pid).is_some_and(|now| now == *self)
        }

        /// Whether it is paused now. A wrong one that got its number in between
        /// goes on.
        pub fn pause(&self) -> bool {
            if !self.signal(libc::SIGSTOP) {
                return false;
            }
            if self.is_running() {
                return true;
            }
            // SAFETY: signalling a number has no memory effects.
            unsafe { libc::kill(self.pid, libc::SIGCONT) };
            false
        }

        pub fn signal(&self, signal: i32) -> bool {
            self.pid > 1
                && self.pid != std::process::id() as i32
                && self.is_running()
                // SAFETY: signalling a number has no memory effects.
                && unsafe { libc::kill(self.pid, signal) } == 0
        }
    }

    #[cfg(target_os = "macos")]
    mod system {
        use super::Program;
        use std::collections::BTreeSet;
        use std::ffi::{c_int, c_void, OsStr};
        use std::os::unix::ffi::OsStrExt;
        use std::path::PathBuf;

        // From <sys/proc_info.h>; `libc` leaves them out.
        const PROC_ALL_PIDS: u32 = 1;
        const PROC_PGRP_ONLY: u32 = 2;
        const PROC_PPID_ONLY: u32 = 6;

        fn pids(kind: u32, number: i32) -> Vec<i32> {
            let width = std::mem::size_of::<i32>();
            // SAFETY: a null buffer asks for the size.
            let size = unsafe { libc::proc_listpids(kind, number as u32, std::ptr::null_mut(), 0) };
            let mut pids = vec![0i32; usize::try_from(size).unwrap_or(0) / width + 64];
            // SAFETY: the buffer is as long as stated.
            let filled = unsafe {
                libc::proc_listpids(
                    kind,
                    number as u32,
                    pids.as_mut_ptr().cast::<c_void>(),
                    (pids.len() * width) as c_int,
                )
            };
            pids.truncate(usize::try_from(filled).unwrap_or(0) / width);
            pids
        }

        pub fn all() -> Vec<i32> {
            pids(PROC_ALL_PIDS, 0)
        }
        pub fn children(pid: i32) -> Vec<i32> {
            pids(PROC_PPID_ONLY, pid)
        }
        pub fn in_groups(groups: &BTreeSet<i32>) -> Vec<Program> {
            let pids = groups.iter().flat_map(|group| pids(PROC_PGRP_ONLY, *group));
            let members = pids.filter_map(Program::read);
            members.filter(|p| groups.contains(&p.group)).collect()
        }

        fn info<T>(pid: i32, flavor: c_int) -> Option<T> {
            let size = std::mem::size_of::<T>() as c_int;
            let mut info = std::mem::MaybeUninit::<T>::zeroed();
            // SAFETY: the buffer is as long as stated, and read only when filled.
            unsafe {
                let filled = libc::proc_pidinfo(pid, flavor, 0, info.as_mut_ptr().cast(), size);
                (filled == size).then(|| info.assume_init())
            }
        }

        impl Program {
            pub fn read(pid: i32) -> Option<Self> {
                let info: libc::proc_bsdinfo = info(pid, libc::PROC_PIDTBSDINFO)?;
                (info.pbi_status != libc::SZOMB).then_some(Self {
                    pid,
                    started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                    parent: info.pbi_ppid as i32,
                    group: info.pbi_pgid as i32,
                })
            }
        }

        pub fn is_git(pid: i32) -> bool {
            info::<libc::proc_bsdinfo>(pid, libc::PROC_PIDTBSDINFO).is_some_and(|info| {
                info.pbi_comm[..4]
                    .iter()
                    .map(|byte| *byte as u8)
                    .eq(*b"git\0")
            })
        }

        pub fn directory(pid: i32) -> Option<PathBuf> {
            let info: libc::proc_vnodepathinfo = info(pid, libc::PROC_PIDVNODEPATHINFO)?;
            let path: Vec<u8> = info
                .pvi_cdir
                .vip_path
                .iter()
                .flatten()
                .map(|byte| *byte as u8)
                .take_while(|byte| *byte != 0)
                .collect();
            Some(PathBuf::from(OsStr::from_bytes(&path)))
        }
    }

    #[cfg(target_os = "linux")]
    mod system {
        use super::Program;
        use std::collections::BTreeSet;
        use std::path::PathBuf;

        pub fn all() -> Vec<i32> {
            std::fs::read_dir("/proc")
                .into_iter()
                .flatten()
                .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse().ok())
                .collect()
        }

        fn matching(keep: impl Fn(&Program) -> bool) -> Vec<Program> {
            all()
                .into_iter()
                .filter_map(Program::read)
                .filter(keep)
                .collect()
        }

        /// Each thread has its own list. A kernel without them is asked for
        /// every program.
        pub fn children(pid: i32) -> Vec<i32> {
            let mut children = Vec::new();
            for task in std::fs::read_dir(format!("/proc/{pid}/task"))
                .into_iter()
                .flatten()
                .flatten()
            {
                match std::fs::read_to_string(task.path().join("children")) {
                    Ok(list) => {
                        children.extend(list.split(' ').filter_map(|p| p.parse::<i32>().ok()))
                    }
                    Err(_) if task.path().exists() => {
                        return matching(|p| p.parent == pid)
                            .iter()
                            .map(|p| p.pid)
                            .collect()
                    }
                    Err(_) => {}
                }
            }
            children
        }
        pub fn in_groups(groups: &BTreeSet<i32>) -> Vec<Program> {
            matching(|program| groups.contains(&program.group))
        }

        impl Program {
            pub fn read(pid: i32) -> Option<Self> {
                let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
                // The name comes second and may hold spaces and brackets.
                let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
                (!matches!(*fields.first()?, "Z" | "X")).then_some(Self {
                    pid,
                    parent: fields.get(1)?.parse().ok()?,
                    group: fields.get(2)?.parse().ok()?,
                    started: fields.get(19)?.parse().ok()?,
                })
            }
        }

        pub fn is_git(pid: i32) -> bool {
            std::fs::read_to_string(format!("/proc/{pid}/comm")).is_ok_and(|name| name == "git\n")
        }

        pub fn directory(pid: i32) -> Option<PathBuf> {
            std::fs::read_link(format!("/proc/{pid}/cwd")).ok()
        }
    }

    pub use system::{all, children, directory, in_groups, is_git};
}
