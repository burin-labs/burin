//! Replace a file's whole contents atomically and durably.
//!
//! Every writer in this workspace that used to hand-roll "write a sibling temp
//! file, then rename it" goes through here instead. The hand-rolled copies each
//! picked a different subset of the four things that make the pattern actually
//! safe, so each one failed differently:
//!
//! * **A unique staging name.** A fixed `.tmp` suffix, or one keyed only to the
//!   process id, lets two writers stage into the same scratch path, interleave
//!   their bytes, and rename a torn document into place. Three separate modules
//!   in this workspace independently rediscovered that bug and fixed it three
//!   separate times; the modules that had not hit it yet were still broken.
//! * **Flushing the staged bytes before the rename.** `fs::write` followed by
//!   `fs::rename` is atomic in ordering only. Without an `fsync` the rename can
//!   reach the disk while the contents have not, so a crash leaves a
//!   *complete-looking* file full of zeros at the final path.
//! * **Flushing the directory after the rename.** Otherwise the rename itself
//!   can be lost and the old contents come back.
//! * **Replacing correctly on Windows.** Rename the owned staging handle in
//!   one operation, preserving metadata before publication and flushing writes.
//!
//! The staging file is owned by a drop guard, so no call site has to remember to
//! clean it up on any error path.
//!
//! ```no_run
//! use std::path::Path;
//!
//! use burin_tui_durable_file as durable_file;
//!
//! // Burin's own document: a new file lands owner-only.
//! durable_file::replace_json(Path::new("mcp.json"), &serde_json::json!({"servers": {}}))?;
//!
//! // A credential: owner-only whatever mode was there before.
//! durable_file::replace_private(Path::new("credentials.json"), b"token")?;
//!
//! // The user's own source file: a new one lands at the umask default, and an
//! // existing one keeps its mode, executable bit included.
//! durable_file::Replace::new(Path::new("build.sh")).user_file().bytes(b"#!/bin/sh\n")?;
//! # Ok::<(), durable_file::Error>(())
//! ```

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::Serialize;

mod directory;
mod platform;
#[cfg(test)]
mod tests;
#[cfg(windows)]
mod windows;

pub use platform::{
    restrict_directory_to_owner, restrict_file_to_owner, OWNER_ONLY_DIR, OWNER_ONLY_FILE,
};

/// Where a replacement failed. Callers that surface storage errors to people map
/// this onto their own vocabulary; callers that only need a message use
/// [`Error`]'s `Display`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// Creating the parent directory.
    CreateDirectory,
    /// Reading the destination through its retained directory owner.
    ReadExisting,
    /// Encoding the value to bytes.
    Encode,
    /// Allocating the staging file.
    CreateTemp,
    /// Writing bytes into the staging file.
    WriteTemp,
    /// Flushing the staging file to disk.
    FlushTemp,
    /// Renaming the staging file over the destination.
    Replace,
    /// Flushing and confirming the parent directory after publication.
    /// The replacement has already been applied when this stage fails.
    FlushDirectory,
}

impl Stage {
    /// A short phrase naming the step, for messages.
    pub fn describe(self) -> &'static str {
        match self {
            Stage::CreateDirectory => "create the parent directory",
            Stage::ReadExisting => "read the existing destination",
            Stage::Encode => "encode the contents",
            Stage::CreateTemp => "allocate a staging file",
            Stage::WriteTemp => "write the staging file",
            Stage::FlushTemp => "flush the staging file",
            Stage::Replace => "replace the destination",
            Stage::FlushDirectory => "flush the parent directory",
        }
    }
}

/// Whether replacement bytes were published. This says nothing about crash
/// durability: an applied replacement can still fail its directory flush.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Publication {
    Unchanged,
    Applied,
    /// The platform reported a failure that can displace the original file.
    /// Neither the original nor replacement bytes are confirmed at the target.
    Indeterminate,
}

/// A replacement error carrying the writer's known publication effect.
#[derive(Debug)]
pub struct Error {
    /// The step that failed.
    pub stage: Stage,
    /// The path the failing step acted on.
    pub path: PathBuf,
    pub publication: Publication,
    kind: io::ErrorKind,
    detail: String,
}

impl Error {
    fn new(stage: Stage, path: &Path, detail: impl Into<String>) -> Self {
        Self {
            stage,
            path: path.to_path_buf(),
            publication: Publication::Unchanged,
            kind: io::ErrorKind::Other,
            detail: detail.into(),
        }
    }

    fn from_io(stage: Stage, path: &Path, error: io::Error) -> Self {
        Self {
            kind: error.kind(),
            ..Self::new(stage, path, error.to_string())
        }
    }

    fn after_publication(mut self) -> Self {
        self.publication = Publication::Applied;
        self
    }

    /// Whether the step failed because nothing is at the path.
    pub fn is_not_found(&self) -> bool {
        self.kind == io::ErrorKind::NotFound
    }

    /// The underlying reason, without the stage and path prefix.
    pub fn detail(&self) -> &str {
        &self.detail
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "could not {} for {}: {}",
            self.stage.describe(),
            self.path.display(),
            self.detail
        )
    }
}

impl std::error::Error for Error {}

impl From<Error> for io::Error {
    fn from(error: Error) -> Self {
        io::Error::other(error)
    }
}

/// Who the file belongs to, which decides what mode it lands with.
///
/// Every variant preserves the mode an *existing* file already carries. They
/// differ only in what a brand-new file gets, which is the case that has no
/// prior answer to inherit.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Visibility {
    /// Burin's own document. A new file is created owner-only.
    ///
    /// The default, because almost everything this crate writes is Burin's own
    /// state under `~/.burin` or `.burin/`, and none of it needs to be readable
    /// by other accounts on the machine.
    #[default]
    Internal,
    /// A file in the user's project, written on their behalf. A new file is
    /// created the way any ordinary editor would create it — `0666` masked by
    /// the process umask — because it is theirs, not Burin's.
    UserFile,
    /// Owner-only, always: the staging file, the final file, and the parent
    /// directory, whatever mode was there before. For credentials, tokens, and
    /// private session state.
    Private,
}

/// A fault to inject instead of performing a step, so tests can prove that an
/// interrupted replacement reports its effect accurately.
///
/// This exists for tests. Production paths leave it at [`Fault::None`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Fault {
    /// Perform every step for real.
    #[default]
    None,
    /// Fail as though writing the staging file failed.
    WriteTemp,
    /// Fail as though flushing the staging file failed.
    FlushTemp,
    /// Fail as though the rename failed, after the staging file is complete.
    Replace,
    /// Fail after publication, before confirming directory durability.
    FlushDirectory,
}

/// Replace `path` with `bytes`, atomically and durably.
///
/// A reader either sees the previous contents in full or the new contents in
/// full, before and after a crash alike. Creates the parent directory.
pub fn replace(path: &Path, bytes: &[u8]) -> Result<(), Error> {
    Replace::new(path).bytes(bytes)
}

/// [`replace`], keeping the file readable only by its owner.
pub fn replace_private(path: &Path, bytes: &[u8]) -> Result<(), Error> {
    Replace::new(path).private().bytes(bytes)
}

/// [`replace`] with `value` encoded as pretty JSON plus a trailing newline.
///
/// The trailing newline keeps these documents comfortable to hand-edit and
/// diff, which every JSON document in `~/.burin` and `.burin/` wants.
pub fn replace_json<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<(), Error> {
    Replace::new(path).json(value)
}

/// [`replace_json`], keeping the file readable only by its owner.
pub fn replace_private_json<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<(), Error> {
    Replace::new(path).private().json(value)
}

/// A pending whole-file replacement.
///
/// Build one when you need a knob the free functions do not expose; otherwise
/// call [`replace`] or [`replace_private`].
#[derive(Debug)]
pub struct Replace<'a> {
    path: &'a Path,
    visibility: Visibility,
    fault: Fault,
}

impl<'a> Replace<'a> {
    /// Target `path`, inheriting its current mode.
    pub fn new(path: &'a Path) -> Self {
        Self {
            path,
            visibility: Visibility::Internal,
            fault: Fault::None,
        }
    }

    /// Keep the file, its staging file, and its parent directory owner-only.
    pub fn private(mut self) -> Self {
        self.visibility = Visibility::Private;
        self
    }

    /// Treat the file as the user's own: a new one lands at the umask default
    /// rather than owner-only.
    pub fn user_file(mut self) -> Self {
        self.visibility = Visibility::UserFile;
        self
    }

    /// Set visibility from a value, for callers deciding at runtime.
    pub fn visibility(mut self, visibility: Visibility) -> Self {
        self.visibility = visibility;
        self
    }

    /// Inject a failure instead of performing one step. For tests.
    pub fn fault(mut self, fault: Fault) -> Self {
        self.fault = fault;
        self
    }

    /// Write `bytes` as the file's whole contents.
    pub fn bytes(self, bytes: &[u8]) -> Result<(), Error> {
        self.prepare()?.bytes(bytes)
    }

    /// Write `value` as pretty JSON plus a trailing newline.
    pub fn json<T: Serialize + ?Sized>(self, value: &T) -> Result<(), Error> {
        let mut body = serde_json::to_vec_pretty(value)
            .map_err(|error| Error::new(Stage::Encode, self.path, error.to_string()))?;
        body.push(b'\n');
        self.prepare()?.bytes(&body)
    }

    /// Retain the same directory owner for preflight, replacement and rollback.
    /// A moved or substituted parent is refused rather than reopened as a new
    /// initial alias. Initial legitimate aliases remain supported.
    pub fn prepare(self) -> Result<PreparedReplace, Error> {
        let parent = parent_of(self.path);
        fs::create_dir_all(parent)
            .map_err(|error| Error::from_io(Stage::CreateDirectory, parent, error))?;
        let directory = directory::Directory::open(parent)
            .map_err(|error| Error::from_io(Stage::CreateDirectory, parent, error))?;
        let destination = self.path.file_name().ok_or_else(|| {
            Error::new(
                Stage::Replace,
                self.path,
                "the destination must name a file",
            )
        })?;
        // Only harden a directory the path actually named. A bare filename
        // resolves to the current directory, which belongs to the user's
        // project, not to us — locking that to `0700` because someone wrote one
        // private file into it would be a surprising, hard-to-trace side effect.
        if self.visibility == Visibility::Private && names_a_parent(self.path) {
            directory.restrict_to_owner();
        }

        Ok(PreparedReplace {
            path: self.path.to_path_buf(),
            visibility: self.visibility,
            fault: self.fault,
            directory,
            destination: destination.to_os_string(),
            refuses_links: false,
        })
    }

    /// [`prepare`](Self::prepare) for a path that must be exactly what it says:
    /// absolute, without `..`, and without a link in any of its names, the last
    /// one included. Creates no folder.
    ///
    /// A caller that checked where the path leads can rely on that check here: a
    /// name exchanged for a link afterwards is refused, not followed.
    pub fn prepare_nofollow(self) -> Result<PreparedReplace, Error> {
        let parent = parent_of(self.path);
        let directory = directory::Directory::open_nofollow(parent)
            .map_err(|error| Error::from_io(Stage::ReadExisting, parent, error))?;
        let destination = self.path.file_name().ok_or_else(|| {
            Error::new(
                Stage::Replace,
                self.path,
                "the destination must name a file",
            )
        })?;
        Ok(PreparedReplace {
            path: self.path.to_path_buf(),
            visibility: self.visibility,
            fault: self.fault,
            directory,
            destination: destination.to_os_string(),
            refuses_links: true,
        })
    }
}

/// A retained whole-file writer. Reuse this owner when an operation may roll
/// back; constructing a new writer from its pathname would admit a new parent.
#[derive(Debug)]
pub struct PreparedReplace {
    path: PathBuf,
    visibility: Visibility,
    fault: Fault,
    directory: directory::Directory,
    destination: std::ffi::OsString,
    refuses_links: bool,
}

impl PreparedReplace {
    /// Read the destination through the retained owner for preflight/recheck.
    pub fn read(&self) -> Result<Vec<u8>, Error> {
        self.refuse_link(Stage::ReadExisting)?;
        self.directory
            .read(&self.destination)
            .map_err(|error| Error::from_io(Stage::ReadExisting, &self.path, error))
    }

    fn refuse_link(&self, stage: Stage) -> Result<(), Error> {
        if self.refuses_links && self.directory.is_link(&self.destination).unwrap_or(false) {
            return Err(Error::new(stage, &self.path, "the file is a link"));
        }
        Ok(())
    }

    /// Publish using the same parent admitted by `prepare`.
    pub fn bytes(&self, bytes: &[u8]) -> Result<(), Error> {
        self.stage(bytes)?.publish()?.sync()
    }

    /// Write `bytes` beside the destination and wait until the disk has them,
    /// without touching the destination.
    ///
    /// For a caller that holds a lock while it replaces the file: staging and
    /// [`PublishedReplace::sync`] wait for the disk, so they belong outside the
    /// lock; only [`StagedReplace::publish`] belongs inside.
    pub fn stage(&self, bytes: &[u8]) -> Result<StagedReplace<'_>, Error> {
        let directory = &self.directory;
        let destination = &self.destination;

        // From here on the staging file — path and open handle both — is the
        // guard's problem: every early return below closes and removes it, so
        // no error path can leak scratch files.
        let mut staged = self.create_staging_file(directory, destination)?;

        if self.fault == Fault::WriteTemp {
            return Err(Error::new(
                Stage::WriteTemp,
                staged.path(),
                "injected write failure",
            ));
        }
        staged
            .write_all(bytes)
            .map_err(|error| Error::from_io(Stage::WriteTemp, staged.path(), error))?;

        if self.fault == Fault::FlushTemp {
            return Err(Error::new(
                Stage::FlushTemp,
                staged.path(),
                "injected flush failure",
            ));
        }
        // Without this the rename can land before the bytes do, and a crash
        // leaves a full-length file of zeros at the destination.
        directory
            .preserve_metadata(staged.file(), destination)
            .map_err(|error| Error::from_io(Stage::CreateTemp, staged.path(), error))?;
        staged
            .flush()
            .map_err(|error| Error::from_io(Stage::FlushTemp, staged.path(), error))?;
        Ok(StagedReplace {
            owner: self,
            staged,
        })
    }

    /// Allocate a staging file beside the destination.
    ///
    /// The name carries both the process id and a process-global counter, so it
    /// is unique per *call* rather than per process: a pid-only suffix is safe
    /// across processes but collides between two threads of one process, which
    /// then interleave their bytes into one staging file. `create_new` plus the
    /// retry closes the remaining gap, where a crashed predecessor with a reused
    /// pid left a stale file behind.
    fn create_staging_file<'d>(
        &self,
        parent: &'d directory::Directory,
        destination: &std::ffi::OsStr,
    ) -> Result<StagingFile<'d>, Error> {
        static NEXT_STAGING_ID: AtomicU64 = AtomicU64::new(0);

        let name = self
            .path
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("document");
        let inherited = parent.existing_mode(destination);
        for _ in 0..16 {
            let id = NEXT_STAGING_ID.fetch_add(1, Ordering::Relaxed);
            let candidate = parent
                .path()
                .join(format!(".{name}.tmp-{}-{id}", std::process::id()));
            // `None` means "whatever the platform gives a new file", which is
            // the umask default. Only `UserFile` wants that, and only when
            // there is no existing mode to carry forward.
            let mode = match self.visibility {
                Visibility::Private => Some(platform::OWNER_ONLY_FILE),
                Visibility::Internal => Some(inherited.unwrap_or(platform::OWNER_ONLY_FILE)),
                Visibility::UserFile => inherited,
            };
            match parent.create_new(candidate.file_name().expect("staging name"), mode) {
                Ok(file) => return Ok(StagingFile::new(parent, candidate, file)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(Error::from_io(Stage::CreateTemp, &candidate, error)),
            }
        }
        Err(Error::new(
            Stage::CreateTemp,
            &self.path,
            "could not allocate a unique staging file",
        ))
    }
}

/// New contents that are on the disk beside the destination, which is still
/// untouched. Dropping this removes them.
#[must_use = "the destination changes only when this is published"]
pub struct StagedReplace<'p> {
    owner: &'p PreparedReplace,
    staged: StagingFile<'p>,
}

impl<'p> StagedReplace<'p> {
    /// Rename the staged contents over the destination. Other programs see them
    /// from now on; only [`PublishedReplace::sync`] makes them survive a crash.
    pub fn publish(mut self) -> Result<PublishedReplace<'p>, Error> {
        let owner = self.owner;
        if owner.fault == Fault::Replace {
            return Err(Error::new(
                Stage::Replace,
                &owner.path,
                "injected replace failure",
            ));
        }
        owner.refuse_link(Stage::Replace)?;
        owner
            .directory
            .replace(self.staged.name(), &owner.destination, self.staged.file())
            .map_err(|failure| {
                let mut error = Error::from_io(Stage::Replace, &owner.path, failure.source);
                error.publication = failure.publication;
                error
            })?;
        self.staged.mark_replaced();
        Ok(PublishedReplace {
            owner,
            staged: self.staged,
        })
    }
}

/// A replacement that other programs already see.
#[must_use = "a crash can still bring the old contents back until this is synced"]
pub struct PublishedReplace<'p> {
    owner: &'p PreparedReplace,
    #[cfg_attr(not(windows), allow(dead_code))]
    staged: StagingFile<'p>,
}

impl PublishedReplace<'_> {
    /// Wait until the disk has the rename too.
    pub fn sync(self) -> Result<(), Error> {
        let directory = &self.owner.directory;
        let parent = directory.path();
        if self.owner.fault == Fault::FlushDirectory {
            return Err(Error::new(
                Stage::FlushDirectory,
                parent,
                "injected directory flush failure",
            )
            .after_publication());
        }

        #[cfg(windows)]
        self.staged.flush().map_err(|error| {
            Error::from_io(Stage::FlushDirectory, parent, error).after_publication()
        })?;

        // Without this the rename itself can be lost and the old contents
        // reappear after a crash.
        directory.sync().map_err(|error| {
            Error::from_io(Stage::FlushDirectory, parent, error).after_publication()
        })?;
        directory.validate_current().map_err(|error| {
            Error::from_io(Stage::FlushDirectory, parent, error).after_publication()
        })
    }
}

/// Owns a staging file — its path and its open handle — until it is renamed
/// into place.
///
/// Dropping before publication closes and removes it, which
/// is what makes every error path in `run` leak-free without a cleanup line.
struct StagingFile<'d> {
    directory: &'d directory::Directory,
    path: PathBuf,
    /// `None` once dropped.
    file: Option<File>,
    replaced: bool,
}

impl<'d> StagingFile<'d> {
    fn new(directory: &'d directory::Directory, path: PathBuf, file: File) -> Self {
        Self {
            directory,
            path,
            file: Some(file),
            replaced: false,
        }
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn name(&self) -> &std::ffi::OsStr {
        self.path.file_name().expect("the staging file has a name")
    }

    fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.handle().write_all(bytes)
    }

    fn flush(&self) -> io::Result<()> {
        self.file().sync_all()
    }

    /// The rename succeeded, so the staging name no longer exists.
    fn mark_replaced(&mut self) {
        self.replaced = true;
    }

    fn file(&self) -> &File {
        self.file
            .as_ref()
            .expect("the staging handle remains owned")
    }

    fn handle(&mut self) -> &mut File {
        self.file
            .as_mut()
            .expect("the staging handle remains owned")
    }
}

impl Drop for StagingFile<'_> {
    fn drop(&mut self) {
        // Windows deletes through the owned handle, so cleanup never resolves
        // a name; a refused disposition falls back to removal by name.
        #[cfg(windows)]
        let discarded = !self.replaced
            && self
                .file
                .as_ref()
                .is_some_and(|file| windows::discard(file).is_ok());
        #[cfg(not(windows))]
        let discarded = false;
        self.file.take();
        if !self.replaced && !discarded {
            let _ = self.directory.remove(self.name());
        }
    }
}

/// The directory a path lives in, treating a bare filename as the current one.
fn parent_of(path: &Path) -> &Path {
    match path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent,
        _ => Path::new("."),
    }
}

/// Whether the path spells out a directory of its own, rather than resolving to
/// the current one because it is a bare filename.
fn names_a_parent(path: &Path) -> bool {
    path.parent()
        .is_some_and(|parent| !parent.as_os_str().is_empty())
}

/// Read the whole of a file that a concurrent [`replace`] may be publishing.
///
/// Every reader of a file this crate replaces should read through here. On
/// Windows an open that races a replacement of the same name can fail for an
/// instant: NTFS reports the replaced generation as deleted, which surfaces as
/// `Access is denied`, or another program's handle briefly refuses sharing.
/// Those opens are retried within a bound of about 60ms. Every other error,
/// including a genuine permission denial, returns at once. A successful open
/// reads exactly one whole generation on every platform.
pub fn read(path: impl AsRef<Path>) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = Vec::new();
    open(path)?.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// [`read`] as UTF-8 text.
pub fn read_to_string(path: impl AsRef<Path>) -> io::Result<String> {
    String::from_utf8(read(path)?)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

/// Open a file for reading with [`read`]'s bounded retry of racing opens.
pub fn open(path: impl AsRef<Path>) -> io::Result<File> {
    let path = path.as_ref();
    open_racing_replacement(|| File::open(path))
}

fn open_racing_replacement(open: impl Fn() -> io::Result<File>) -> io::Result<File> {
    #[cfg(not(windows))]
    {
        open()
    }
    #[cfg(windows)]
    {
        for attempt in 0..8_u32 {
            match open() {
                Ok(file) => return Ok(file),
                // The transient check reads the thread's last native status,
                // so it runs directly after the failed open.
                Err(error) if attempt < 7 && windows::transient_open_failure(&error) => {
                    // The measured race clears on the first immediate retry.
                    if attempt > 0 {
                        std::thread::sleep(std::time::Duration::from_millis(1 << (attempt - 1)));
                    }
                }
                Err(error) => return Err(error),
            }
        }
        unreachable!("the final open attempt returns")
    }
}

/// Open `path` for appending, creating it owner-only. A link there is refused:
/// what is added belongs in this folder, not where somebody pointed the name.
///
/// Here rather than beside the replace path because it shares the owner-only
/// creation rules, and because append-mode logs live next to the documents this
/// crate replaces.
pub fn open_private_append(path: &Path) -> io::Result<File> {
    // Windows cannot lock an append-only handle; receipt writers lock the log.
    let mut options = OpenOptions::new();
    options.create(true).read(true).append(true);
    let file = platform::open_own_file(platform::with_private_mode(&mut options), path)?;
    platform::restrict_open_file_to_owner(&file);
    Ok(file)
}

/// [`open_private_append`] for the person's own Burin folder. Only they can
/// write there, so a link is theirs, to a synced folder for example, and is
/// followed.
pub fn open_private_append_in_home(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.create(true).read(true).append(true);
    let file = platform::with_private_mode(&mut options).open(path)?;
    platform::restrict_open_file_to_owner(&file);
    Ok(file)
}

/// Write a project file that a command names and a team may share, so with the
/// usual permissions. A link there is refused, as in [`open_private_append`].
pub fn write_project_file(path: &Path, contents: &[u8]) -> io::Result<()> {
    let mut options = OpenOptions::new();
    options.create(true).write(true).truncate(false);
    let mut file = platform::open_own_file(&mut options, path)?;
    // Emptied only now that it is known to be the file itself.
    file.set_len(0)?;
    file.write_all(contents)
}

/// Open the lock file `path`, creating it owner-only. A link there is refused,
/// as in [`open_private_append`]. The caller takes the lock.
pub fn open_private_lock(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.create(true).read(true).write(true).truncate(false);
    platform::open_own_file(platform::with_private_mode(&mut options), path)
}

/// Create `path` owner-only, reporting `Ok(None)` when it already exists.
///
/// An existing file is still re-hardened, so "already there" never means "left
/// readable by everyone".
pub fn create_new_private(path: &Path) -> io::Result<Option<File>> {
    match platform::with_private_mode(OpenOptions::new().write(true).create_new(true)).open(path) {
        Ok(file) => Ok(Some(file)),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
            platform::restrict_file_to_owner(path);
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

/// Create `path` as an owner-only directory, including its parents.
pub fn create_private_dir_all(path: &Path) -> io::Result<()> {
    fs::create_dir_all(path)?;
    platform::restrict_directory_to_owner(path);
    Ok(())
}

/// Create an absolute directory without following links in any component.
///
/// Existing ancestors stay pinned while children are created. The handles are
/// released on return; callers still own subsequent use of the directory.
pub fn create_dir_all_nofollow(path: &Path) -> io::Result<()> {
    directory::create_dir_all_nofollow(path)
}

/// Create the folders of `relative` below the real path `root`, each one
/// owner-only, without following a link anywhere. `root` itself must exist and
/// keeps its mode.
pub fn create_private_dirs_nofollow(root: &Path, relative: &Path) -> io::Result<()> {
    directory::create_private_dirs_nofollow(root, relative)
}
