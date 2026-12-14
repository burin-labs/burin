//! One parent owns staging, publication, cleanup, permissions, and flushing.

use std::ffi::OsStr;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::path::{Component, Path, PathBuf};

pub(super) fn create_dir_all_nofollow(path: &Path) -> io::Result<()> {
    if !path.is_absolute()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir | Component::CurDir))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected an absolute directory without traversal",
        ));
    }
    let mut root = PathBuf::new();
    let mut names = Vec::new();
    for component in path.components() {
        match component {
            Component::Prefix(_) | Component::RootDir => root.push(component.as_os_str()),
            Component::Normal(name) => names.push(name),
            _ => unreachable!("traversal was refused"),
        }
    }
    let mut parents = vec![Directory::open(&root)?];
    for name in names {
        let child = parents
            .last()
            .expect("root directory")
            .create_directory(name)?;
        parents.push(child);
    }
    for parent in &parents {
        parent.validate_current()?;
    }
    Ok(())
}

#[derive(Debug)]
pub(super) struct ReplaceFailure {
    pub source: io::Error,
    pub publication: super::Publication,
}

impl From<io::Error> for ReplaceFailure {
    fn from(source: io::Error) -> Self {
        Self {
            source,
            publication: super::Publication::Unchanged,
        }
    }
}

impl ReplaceFailure {
    #[cfg(not(any(unix, windows)))]
    fn from_platform(source: io::Error) -> Self {
        Self::from(source)
    }
}

#[derive(Debug)]
pub(super) struct Directory {
    path: PathBuf,
    #[cfg(windows)]
    requested_path: PathBuf,
    #[cfg(any(unix, windows))]
    handle: File,
}

impl Directory {
    pub(super) fn open(path: &Path) -> io::Result<Self> {
        #[cfg(unix)]
        let handle = {
            use std::os::unix::fs::OpenOptionsExt;
            // Initial aliases are supported. Once opened, effects never resolve
            // this spelling again; validation reads it only to detect a move.
            OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_CLOEXEC)
                .open(path)?
        };
        #[cfg(windows)]
        let (requested_path, path, handle) = {
            let requested_path = path.to_path_buf();
            // Resolve an initial alias once. Subsequent effects use this
            // physical path, with a handle denying parent rename/deletion.
            let path = fs::canonicalize(path)?;
            let handle = open_windows_directory(&path)?;
            (requested_path, path, handle)
        };
        Ok(Self {
            #[cfg(not(windows))]
            path: path.to_path_buf(),
            #[cfg(windows)]
            path,
            #[cfg(windows)]
            requested_path,
            #[cfg(any(unix, windows))]
            handle,
        })
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    fn create_directory(&self, name: &OsStr) -> io::Result<Self> {
        self.validate_current()?;
        let path = self.path.join(name);
        #[cfg(unix)]
        let handle = {
            use std::os::fd::{AsRawFd, FromRawFd};
            let name = name_cstring(name)?;
            let status = unsafe { libc::mkdirat(self.handle.as_raw_fd(), name.as_ptr(), 0o777) };
            if status != 0 {
                let error = io::Error::last_os_error();
                if error.kind() != io::ErrorKind::AlreadyExists {
                    return Err(error);
                }
            }
            let descriptor = unsafe {
                libc::openat(
                    self.handle.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if descriptor < 0 {
                return Err(io::Error::new(
                    io::Error::last_os_error().kind(),
                    format!(
                        "refuse symlink or inaccessible directory {}",
                        path.display()
                    ),
                ));
            }
            unsafe { File::from_raw_fd(descriptor) }
        };
        #[cfg(windows)]
        let handle = {
            use std::os::windows::fs::OpenOptionsExt;
            use windows_sys::Win32::Storage::FileSystem::{
                FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ,
                FILE_SHARE_WRITE,
            };
            // Every ancestor handle denies rename/deletion while this path is used.
            match fs::create_dir(&path) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
            let handle = OpenOptions::new()
                .read(true)
                .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
                .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
                .open(&path)?;
            let metadata = handle.metadata()?;
            if metadata.file_type().is_symlink() || !metadata.is_dir() {
                return Err(io::Error::other("refuse symlink directory component"));
            }
            handle
        };
        #[cfg(not(any(unix, windows)))]
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "no-follow directory creation is unsupported on this platform",
        ));
        #[cfg(any(unix, windows))]
        {
            self.validate_current()?;
            let child = Self {
                #[cfg(windows)]
                requested_path: path.clone(),
                path,
                handle,
            };
            child.validate_current()?;
            Ok(child)
        }
    }

    pub(super) fn read(&self, name: &OsStr) -> io::Result<Vec<u8>> {
        use std::io::Read;
        self.validate_current()?;
        #[cfg(unix)]
        let mut file = {
            use std::os::fd::{AsRawFd, FromRawFd};
            let name = name_cstring(name)?;
            let descriptor = unsafe {
                libc::openat(
                    self.handle.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if descriptor < 0 {
                return Err(io::Error::last_os_error());
            }
            unsafe { File::from_raw_fd(descriptor) }
        };
        #[cfg(not(unix))]
        let mut file = super::open(self.path.join(name))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)?;
        self.validate_current()?;
        Ok(bytes)
    }

    pub(super) fn restrict_to_owner(&self) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = self
                .handle
                .set_permissions(fs::Permissions::from_mode(super::OWNER_ONLY_DIR));
        }
    }

    pub(super) fn existing_mode(&self, name: &OsStr) -> Option<u32> {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let name = name_cstring(name).ok()?;
            let mut attributes = std::mem::MaybeUninit::<libc::stat>::uninit();
            // Read the existing mode with the same directory that will publish.
            let status = unsafe {
                libc::fstatat(
                    self.handle.as_raw_fd(),
                    name.as_ptr(),
                    attributes.as_mut_ptr(),
                    0,
                )
            };
            // mode_t is u16 on macOS and u32 on Linux.
            #[allow(clippy::unnecessary_cast)]
            let mode =
                (status == 0).then(|| unsafe { attributes.assume_init().st_mode as u32 & 0o7777 });
            mode
        }
        #[cfg(not(unix))]
        {
            let _ = name;
            None
        }
    }

    pub(super) fn create_new(&self, name: &OsStr, mode: Option<u32>) -> io::Result<File> {
        #[cfg(unix)]
        {
            use std::os::fd::{AsRawFd, FromRawFd};
            use std::os::unix::fs::PermissionsExt;
            let original_name = name;
            let name = name_cstring(name)?;
            let descriptor = unsafe {
                libc::openat(
                    self.handle.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_WRONLY
                        | libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    // openat is variadic: mode_t is 16-bit on macOS and
                    // must undergo C's integer promotion at this boundary.
                    mode.unwrap_or(0o666) as libc::c_int,
                )
            };
            if descriptor < 0 {
                return Err(io::Error::last_os_error());
            }
            let file = unsafe { File::from_raw_fd(descriptor) };
            let permissions = match mode {
                Some(mode) => file.set_permissions(fs::Permissions::from_mode(mode)),
                None => Ok(()),
            };
            if let Err(error) = permissions {
                drop(file);
                let _ = self.remove(original_name);
                return Err(error);
            }
            Ok(file)
        }
        #[cfg(not(unix))]
        {
            let _ = mode;
            let mut options = OpenOptions::new();
            options.create_new(true).write(true);
            #[cfg(windows)]
            super::windows::staging_options(&mut options);
            options.open(self.path.join(name))
        }
    }

    pub(super) fn preserve_metadata(&self, file: &File, destination: &OsStr) -> io::Result<()> {
        #[cfg(windows)]
        {
            self.validate_current()?;
            super::windows::preserve_metadata(file, &self.path.join(destination))?;
            self.validate_current()
        }
        #[cfg(not(windows))]
        {
            let _ = (file, destination);
            Ok(())
        }
    }

    pub(super) fn replace(
        &self,
        source: &OsStr,
        destination: &OsStr,
        file: &File,
    ) -> Result<(), ReplaceFailure> {
        self.validate_current()?;
        #[cfg(unix)]
        {
            let _ = file;
            use std::os::fd::AsRawFd;
            let source = name_cstring(source)?;
            let destination = name_cstring(destination)?;
            let descriptor = self.handle.as_raw_fd();
            let status = unsafe {
                libc::renameat(
                    descriptor,
                    source.as_ptr(),
                    descriptor,
                    destination.as_ptr(),
                )
            };
            if status != 0 {
                return Err(io::Error::last_os_error().into());
            }
            Ok(())
        }
        #[cfg(windows)]
        {
            let _ = source;
            for attempt in 0..8 {
                self.validate_current()?;
                match super::windows::rename(file, &self.handle, destination) {
                    Ok(()) => return Ok(()),
                    Err(error)
                        if error.raw_os_error()
                            == Some(
                                windows_sys::Win32::Foundation::ERROR_SHARING_VIOLATION as i32,
                            )
                            && attempt < 7 =>
                    {
                        // Another program's handle temporarily excludes
                        // deletion; this crate's own handles all share it.
                        // Sharing denial happens before publication; every retry
                        // keeps the same handle and pinned physical parent.
                        std::thread::sleep(std::time::Duration::from_millis(1 << attempt));
                    }
                    Err(source) => {
                        let publication = if source.raw_os_error()
                            == Some(windows_sys::Win32::Foundation::ERROR_SHARING_VIOLATION as i32)
                        {
                            super::Publication::Unchanged
                        } else {
                            super::Publication::Indeterminate
                        };
                        return Err(ReplaceFailure {
                            source,
                            publication,
                        });
                    }
                }
            }
            unreachable!("the final rename attempt returns")
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = file;
            super::platform::replace_file(&self.path.join(source), &self.path.join(destination))
                .map_err(ReplaceFailure::from_platform)
        }
    }

    pub(super) fn remove(&self, name: &OsStr) -> io::Result<()> {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let name = name_cstring(name)?;
            let status = unsafe { libc::unlinkat(self.handle.as_raw_fd(), name.as_ptr(), 0) };
            if status != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }
        #[cfg(not(unix))]
        {
            fs::remove_file(self.path.join(name))
        }
    }

    pub(super) fn sync(&self) -> io::Result<()> {
        #[cfg(unix)]
        self.handle.sync_all()?;
        Ok(())
    }

    pub(super) fn validate_current(&self) -> io::Result<()> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let expected = self.handle.metadata()?;
            let observed = fs::metadata(&self.path)?;
            if (expected.dev(), expected.ino()) != (observed.dev(), observed.ino()) {
                return Err(io::Error::other("the replacement parent directory changed"));
            }
        }
        #[cfg(windows)]
        {
            let observed = open_windows_directory(&self.requested_path)?;
            if windows_identity(&self.handle)? != windows_identity(&observed)? {
                return Err(io::Error::other("the replacement parent directory changed"));
            }
        }
        Ok(())
    }
}

#[cfg(windows)]
fn open_windows_directory(path: &Path) -> io::Result<File> {
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_FLAG_BACKUP_SEMANTICS, FILE_SHARE_READ, FILE_SHARE_WRITE,
    };
    OpenOptions::new()
        .read(true)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .open(path)
}

#[cfg(windows)]
fn windows_identity(handle: &File) -> io::Result<(u32, u32, u32)> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };
    let mut information = std::mem::MaybeUninit::<BY_HANDLE_FILE_INFORMATION>::uninit();
    if unsafe { GetFileInformationByHandle(handle.as_raw_handle(), information.as_mut_ptr()) } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let information = unsafe { information.assume_init() };
    Ok((
        information.dwVolumeSerialNumber,
        information.nFileIndexHigh,
        information.nFileIndexLow,
    ))
}

#[cfg(unix)]
fn name_cstring(name: &OsStr) -> io::Result<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;
    if Path::new(name).components().count() != 1 || Path::new(name).file_name() != Some(name) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a file name",
        ));
    }
    std::ffi::CString::new(name.as_bytes()).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "file name contains a null byte",
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nofollow_creates_missing_directories_and_accepts_existing_ones() {
        let temp = tempfile::TempDir::new().unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let path = root.join("policy/build-slots");
        create_dir_all_nofollow(&path).unwrap();
        assert!(path.is_dir());
        create_dir_all_nofollow(&path).unwrap();
        // PathBuf::join removes traversal from Windows verbatim paths.
        let mut traversal = root.as_os_str().to_os_string();
        traversal.push(std::path::MAIN_SEPARATOR_STR);
        traversal.push("..");
        traversal.push(std::path::MAIN_SEPARATOR_STR);
        traversal.push("outside");
        let traversal = PathBuf::from(traversal);
        assert!(traversal
            .components()
            .any(|component| matches!(component, Component::ParentDir)));
        assert!(create_dir_all_nofollow(&traversal).is_err());
        assert!(create_dir_all_nofollow(Path::new("relative/path")).is_err());
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn nofollow_refuses_linked_parent_and_leaf_before_creating_outside() {
        #[cfg(unix)]
        use std::os::unix::fs::symlink;
        for linked_component in ["policy", "policy/build-slots"] {
            let temp = tempfile::TempDir::new().unwrap();
            let root = fs::canonicalize(temp.path()).unwrap();
            let outside = root.join("outside");
            fs::create_dir(&outside).unwrap();
            let linked_path = root.join(linked_component);
            fs::create_dir_all(linked_path.parent().unwrap()).unwrap();
            #[cfg(unix)]
            symlink(&outside, &linked_path).unwrap();
            #[cfg(windows)]
            {
                let output = std::process::Command::new("cmd")
                    .args(["/C", "mklink", "/J"])
                    .arg(&linked_path)
                    .arg(&outside)
                    .output()
                    .unwrap();
                assert!(
                    output.status.success(),
                    "junction fixture failed: {}",
                    String::from_utf8_lossy(&output.stderr)
                );
            }
            assert!(create_dir_all_nofollow(&root.join("policy/build-slots")).is_err());
            assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        }
    }

    #[cfg(unix)]
    #[test]
    fn directory_creation_refuses_a_replaced_parent() {
        use std::os::unix::fs::symlink;
        let temp = tempfile::TempDir::new().unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let original = root.join("policy");
        let outside = root.join("outside");
        fs::create_dir(&original).unwrap();
        fs::create_dir(&outside).unwrap();
        let parent = Directory::open(&original).unwrap();
        fs::rename(&original, root.join("moved-policy")).unwrap();
        symlink(&outside, &original).unwrap();
        assert!(parent.create_directory(OsStr::new("build-slots")).is_err());
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        assert!(!root.join("moved-policy/build-slots").exists());
    }
}
