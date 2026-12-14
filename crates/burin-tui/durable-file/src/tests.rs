//! The falsifiers for "a reader never sees a partial file".
//!
//! Each concurrency test below fails against at least one of the hand-rolled
//! writers this crate replaced, which is the point: they are the regression
//! net that keeps the pattern from being re-invented incorrectly.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

use tempfile::TempDir;

use super::*;

/// The working directory is process-wide, and the test runner runs these
/// threads in parallel. Any test that moves it holds this first, or two of them
/// interleave and each measures the other's directory.
static WORKING_DIRECTORY: Mutex<()> = Mutex::new(());

fn lock_working_directory() -> MutexGuard<'static, ()> {
    WORKING_DIRECTORY
        .lock()
        .unwrap_or_else(|error| error.into_inner())
}

/// A payload big enough that an interleaved write cannot accidentally look
/// whole. One writer's bytes landing inside another's shows up as a parse
/// failure or a mismatched marker rather than as a coincidence.
fn payload(marker: &str) -> Vec<u8> {
    let body: BTreeMap<String, String> = (0..200)
        .map(|index| (format!("key-{index:04}"), marker.repeat(8)))
        .collect();
    serde_json::to_vec_pretty(&body).expect("payload encodes")
}

fn marker_of(bytes: &[u8]) -> Option<String> {
    let body: BTreeMap<String, String> = serde_json::from_slice(bytes).ok()?;
    let first = body.get("key-0000")?;
    // Every value in a whole document is the same marker repeated. A torn read
    // that still parses would show a value that is not.
    if body.values().any(|value| value != first) {
        return None;
    }
    Some(first[..first.len() / 8].to_string())
}

#[test]
fn concurrent_replacements_of_one_path_never_tear() {
    // The falsifier for a staging name that is fixed, or keyed only to the
    // process id: two threads of one process stage into the same scratch path,
    // interleave their bytes, and rename a torn document into place.
    let dir = TempDir::new().unwrap();
    let path = Arc::new(dir.path().join("shared.json"));
    replace(&path, &payload("seed")).expect("seed");

    let writers: Vec<_> = ["alpha", "bravo", "charlie", "delta"]
        .into_iter()
        .map(|marker| {
            let path = Arc::clone(&path);
            std::thread::spawn(move || {
                for _ in 0..40 {
                    replace(&path, &payload(marker)).expect("replace");
                }
            })
        })
        .collect();

    let reader = {
        let path = Arc::clone(&path);
        std::thread::spawn(move || {
            let mut reads = 0_u32;
            let mut torn = 0_u32;
            for _ in 0..400 {
                let bytes = read(&*path).expect("destination always exists");
                reads += 1;
                if marker_of(&bytes).is_none() {
                    torn += 1;
                }
            }
            (reads, torn)
        })
    };

    for writer in writers {
        writer.join().unwrap();
    }
    let (reads, torn) = reader.join().unwrap();
    assert!(reads > 0, "the reader observed nothing");
    assert_eq!(torn, 0, "{torn} of {reads} reads saw a partial document");
}

#[test]
fn paths_sharing_a_stem_stage_separately() {
    // The falsifier for naming the staging file with `Path::with_extension`,
    // which REPLACES the extension: `notes.rs` and `notes.ts` both stage into
    // `notes.<suffix>`, so one file's contents get renamed onto the other's
    // path. That is the shape the compare-and-swap file-edit tool used, which
    // made it reachable for a user's own source files.
    //
    // The reader runs DURING the writes on purpose. Both writers keep
    // rewriting, so the last write to each path repairs the damage: checking
    // only the final state passes against the broken writer and proves nothing.
    let dir = TempDir::new().unwrap();
    let rust = Arc::new(dir.path().join("notes.rs"));
    let typescript = Arc::new(dir.path().join("notes.ts"));
    replace(&rust, &payload("rust")).expect("seed");
    replace(&typescript, &payload("ts")).expect("seed");

    let writers: Vec<_> = [(Arc::clone(&rust), "rust"), (Arc::clone(&typescript), "ts")]
        .into_iter()
        .map(|(path, marker)| {
            std::thread::spawn(move || {
                for _ in 0..120 {
                    replace(&path, &payload(marker)).expect("replace");
                }
            })
        })
        .collect();

    let reader = {
        let rust = Arc::clone(&rust);
        let typescript = Arc::clone(&typescript);
        std::thread::spawn(move || {
            let mut reads = 0_u32;
            let mut wrong = 0_u32;
            for _ in 0..400 {
                for (path, expected) in [(&rust, "rust"), (&typescript, "ts")] {
                    reads += 1;
                    let seen = std::fs::read(&**path)
                        .ok()
                        .and_then(|body| marker_of(&body));
                    if seen.as_deref() != Some(expected) {
                        wrong += 1;
                    }
                }
            }
            (reads, wrong)
        })
    };

    for writer in writers {
        writer.join().unwrap();
    }
    let (reads, wrong) = reader.join().unwrap();
    assert!(reads > 0, "the reader observed nothing");
    assert_eq!(
        wrong, 0,
        "{wrong} of {reads} reads saw the wrong file's contents"
    );
}

#[test]
fn an_interrupted_replacement_leaves_the_previous_contents_whole() {
    for fault in [Fault::WriteTemp, Fault::FlushTemp, Fault::Replace] {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        replace(&path, b"{\"before\":true}\n").expect("seed");

        let error = Replace::new(&path)
            .fault(fault)
            .bytes(b"{\"after\":true}\n")
            .expect_err("the injected fault must fail the replacement");

        assert_eq!(error.publication, Publication::Unchanged);

        assert_eq!(
            std::fs::read(&path).unwrap(),
            b"{\"before\":true}\n",
            "{fault:?} damaged the destination"
        );
        assert!(
            !error.to_string().is_empty(),
            "{fault:?} produced an empty message"
        );
    }
}

#[test]
fn a_failed_directory_flush_reports_published_bytes_without_claiming_durability() {
    let directory = TempDir::new().unwrap();
    let path = directory.path().join("document.json");
    replace(&path, b"before").unwrap();
    let error = Replace::new(&path)
        .fault(Fault::FlushDirectory)
        .bytes(b"after")
        .unwrap_err();
    assert_eq!(error.stage, Stage::FlushDirectory);
    assert_eq!(error.publication, Publication::Applied);
    assert_eq!(std::fs::read(&path).unwrap(), b"after");
    assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
}

#[cfg(windows)]
#[test]
fn retained_windows_directory_refuses_a_repointed_junction() {
    fn junction(alias: &Path, target: &Path) {
        let output = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(alias)
            .arg(target)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let root = TempDir::new().unwrap();
    let parent = root.path().join("parent");
    let outside = root.path().join("outside");
    let alias = root.path().join("alias");
    std::fs::create_dir(&parent).unwrap();
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(parent.join("proof.json"), b"before").unwrap();
    std::fs::write(outside.join("proof.json"), b"outside sentinel").unwrap();
    junction(&alias, &parent);
    let writer = Replace::new(&alias.join("proof.json"))
        .user_file()
        .prepare()
        .unwrap();
    assert_eq!(writer.read().unwrap(), b"before");
    assert!(
        std::fs::rename(&parent, root.path().join("displaced")).is_err(),
        "retained handle must pin the physical parent"
    );
    std::fs::remove_dir(&alias).unwrap();
    junction(&alias, &outside);
    assert!(writer.read().is_err());
    let error = writer.bytes(b"replacement").unwrap_err();
    assert_eq!(error.publication, Publication::Unchanged);
    assert_eq!(std::fs::read(parent.join("proof.json")).unwrap(), b"before");
    assert_eq!(
        std::fs::read(outside.join("proof.json")).unwrap(),
        b"outside sentinel"
    );
    drop(writer);
    std::fs::rename(&parent, root.path().join("displaced")).unwrap();
}

#[test]
fn an_interrupted_replacement_leaves_no_staging_file() {
    // The falsifier for the cleanup lines the drop guard replaced: a writer
    // that returns early without removing its scratch file leaves the
    // directory littered, and a later reader that globs the directory picks
    // the litter up as real state.
    for fault in [Fault::WriteTemp, Fault::FlushTemp, Fault::Replace] {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        replace(&path, b"seed").expect("seed");

        Replace::new(&path)
            .fault(fault)
            .bytes(b"next")
            .expect_err("the injected fault must fail the replacement");

        let remaining: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            remaining,
            vec!["config.json".to_string()],
            "{fault:?} left litter"
        );
    }
}

#[cfg(windows)]
#[test]
fn windows_replacement_preserves_protected_acl_and_named_streams() {
    let root = TempDir::new().unwrap();
    let path = root.path().join("x");
    replace(&path, b"known original").unwrap();
    let inherited = windows_acl(&path);
    protect_windows_acl(&path);
    let protected = windows_acl(&path);
    assert!(!protected.is_empty());
    assert_ne!(
        inherited, protected,
        "fixture must change the inherited ACL"
    );
    let streams = [
        (":proof", b"known stream".as_slice()),
        (":\u{03c0}\u{9a8c}\u{8bc1}", b"Z".as_slice()),
    ];
    for (name, bytes) in streams {
        let mut stream = path.as_os_str().to_os_string();
        stream.push(name);
        std::fs::write(&stream, bytes).unwrap();
        assert_eq!(std::fs::read(&stream).unwrap(), bytes);
    }
    Replace::new(&path)
        .user_file()
        .bytes(b"known replacement")
        .unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), b"known replacement");
    assert_eq!(windows_acl(&path), protected);
    for (name, bytes) in streams {
        let mut stream = path.as_os_str().to_os_string();
        stream.push(name);
        assert_eq!(std::fs::read(&stream).unwrap(), bytes);
    }
    assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 1);
}

#[cfg(windows)]
#[test]
fn windows_sharing_denial_is_unchanged_and_cleans_staging() {
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::{FILE_SHARE_READ, FILE_SHARE_WRITE};
    let root = TempDir::new().unwrap();
    let path = root.path().join("document.json");
    replace(&path, b"known original").unwrap();
    let held = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .open(&path)
        .unwrap();
    let error = replace(&path, b"unpublished replacement").unwrap_err();
    assert_eq!(error.stage, Stage::Replace);
    assert_eq!(error.publication, Publication::Unchanged);
    assert_eq!(std::fs::read(&path).unwrap(), b"known original");
    assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 1);
    drop(held);
    replace(&path, b"known released replacement").unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), b"known released replacement");
}

#[cfg(windows)]
#[test]
fn windows_replacement_keeps_existing_readers_on_the_old_generation() {
    use std::io::Read;
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
    };
    let root = TempDir::new().unwrap();
    let path = root.path().join("document.json");
    replace(&path, b"known original").unwrap();
    let mut held = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .open(&path)
        .unwrap();
    replace(&path, b"known replacement").unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), b"known replacement");
    let mut previous = Vec::new();
    held.read_to_end(&mut previous).unwrap();
    assert_eq!(previous, b"known original");
    drop(held);
    assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 1);
}

#[cfg(windows)]
#[test]
fn windows_owned_staging_handle_publishes_itself_wherever_its_name_moved() {
    // The staging handle shares deletion so a concurrent save can replace it
    // while it flushes at the destination. Publication therefore cannot depend
    // on the staging name: an outside rename must not redirect what lands.
    let root = TempDir::new().unwrap();
    let directory = crate::directory::Directory::open(root.path()).unwrap();
    let source = std::ffi::OsStr::new("owned.tmp");
    let target = std::ffi::OsStr::new("published.json");
    let mut file = directory.create_new(source, Some(0o600)).unwrap();
    use std::io::Write;
    file.write_all(b"known staged bytes").unwrap();
    file.sync_all().unwrap();
    std::fs::rename(root.path().join(source), root.path().join("displaced")).unwrap();
    std::fs::write(root.path().join(source), b"impostor").unwrap();
    directory.replace(source, target, &file).unwrap();
    assert_eq!(
        std::fs::read(root.path().join(target)).unwrap(),
        b"known staged bytes"
    );
    assert!(!root.path().join("displaced").exists());
    assert_eq!(
        std::fs::read(root.path().join(source)).unwrap(),
        b"impostor"
    );
    drop(file);
    assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 2);
}

#[cfg(windows)]
fn windows_acl(path: &Path) -> String {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::{LocalFree, ERROR_SUCCESS};
    use windows_sys::Win32::Security::Authorization::{
        ConvertSecurityDescriptorToStringSecurityDescriptorW, GetSecurityInfo, SDDL_REVISION_1,
        SE_FILE_OBJECT,
    };
    use windows_sys::Win32::Security::DACL_SECURITY_INFORMATION;
    let file = std::fs::File::open(path).unwrap();
    let mut descriptor = std::ptr::null_mut();
    assert_eq!(
        unsafe {
            GetSecurityInfo(
                file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                &mut descriptor,
            )
        },
        ERROR_SUCCESS
    );
    assert!(!descriptor.is_null());
    let mut text = std::ptr::null_mut();
    let mut length = 0;
    assert_ne!(
        unsafe {
            ConvertSecurityDescriptorToStringSecurityDescriptorW(
                descriptor,
                SDDL_REVISION_1,
                DACL_SECURITY_INFORMATION,
                &mut text,
                &mut length,
            )
        },
        0
    );
    assert!(!text.is_null() && length > 1);
    let units = unsafe { std::slice::from_raw_parts(text, length as usize) };
    let result = String::from_utf16(units.strip_suffix(&[0]).unwrap_or(units)).unwrap();
    unsafe {
        LocalFree(text.cast());
        LocalFree(descriptor);
    }
    result
}

#[cfg(windows)]
fn protect_windows_acl(path: &Path) {
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::{LocalFree, ERROR_SUCCESS};
    use windows_sys::Win32::Security::Authorization::{
        ConvertStringSecurityDescriptorToSecurityDescriptorW, SetSecurityInfo, SDDL_REVISION_1,
        SE_FILE_OBJECT,
    };
    use windows_sys::Win32::Security::{
        GetSecurityDescriptorDacl, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION,
    };
    use windows_sys::Win32::Storage::FileSystem::{READ_CONTROL, WRITE_DAC};
    let text: Vec<u16> = "D:P(A;;FA;;;OW)".encode_utf16().chain(Some(0)).collect();
    let mut descriptor = std::ptr::null_mut();
    assert_ne!(
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                text.as_ptr(),
                SDDL_REVISION_1,
                &mut descriptor,
                std::ptr::null_mut(),
            )
        },
        0
    );
    let mut present = 0;
    let mut defaulted = 0;
    let mut dacl = std::ptr::null_mut();
    assert_ne!(
        unsafe { GetSecurityDescriptorDacl(descriptor, &mut present, &mut dacl, &mut defaulted) },
        0
    );
    assert!(present != 0 && !dacl.is_null());
    let file = std::fs::OpenOptions::new()
        .write(true)
        .access_mode(READ_CONTROL | WRITE_DAC)
        .open(path)
        .unwrap();
    assert_eq!(
        unsafe {
            SetSecurityInfo(
                file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                dacl,
                std::ptr::null(),
            )
        },
        ERROR_SUCCESS
    );
    unsafe {
        LocalFree(descriptor);
    }
}

#[test]
fn a_successful_replacement_leaves_no_staging_file() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("config.json");
    for _ in 0..8 {
        replace(&path, b"body").expect("replace");
    }
    let remaining: Vec<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(remaining, vec!["config.json".to_string()]);
}

#[test]
fn replacing_creates_the_parent_directory() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("nested/deeper/config.json");
    replace(&path, b"body").expect("replace");
    assert_eq!(std::fs::read(&path).unwrap(), b"body");
}

#[test]
fn a_bare_filename_replaces_in_the_current_directory() {
    // `Path::parent` on a bare filename is `Some("")`, which `create_dir_all`
    // rejects. Callers pass bare names from tests and from CLI arguments.
    let dir = TempDir::new().unwrap();
    let _guard = lock_working_directory();
    let previous = std::env::current_dir().unwrap();
    std::env::set_current_dir(dir.path()).unwrap();
    let outcome = replace(Path::new("bare.json"), b"body");
    std::env::set_current_dir(previous).unwrap();
    outcome.expect("a bare filename replaces in place");
    assert_eq!(
        std::fs::read(dir.path().join("bare.json")).unwrap(),
        b"body"
    );
}

#[test]
fn json_is_pretty_with_a_trailing_newline() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("doc.json");
    let value = serde_json::json!({"b": 1, "a": [1, 2]});
    replace_json(&path, &value).expect("replace");

    let body = std::fs::read_to_string(&path).unwrap();
    assert!(body.ends_with("}\n"), "not newline-terminated: {body:?}");
    assert!(body.contains('\n'), "not pretty-printed: {body:?}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&body).unwrap(),
        value
    );
}

#[test]
fn an_unencodable_value_fails_before_touching_the_destination() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("doc.json");
    replace(&path, b"before").expect("seed");

    // A map with non-string keys cannot be JSON.
    let value: BTreeMap<(u8, u8), u8> = BTreeMap::from([((1, 2), 3)]);
    let error = replace_json(&path, &value).expect_err("encoding must fail");

    assert_eq!(error.stage, Stage::Encode);
    assert_eq!(std::fs::read(&path).unwrap(), b"before");
}

#[cfg(unix)]
#[test]
fn a_private_replacement_is_owner_only() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    replace_private(&path, b"token").expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "private file is {mode:o}");
    let directory = std::fs::metadata(dir.path()).unwrap().permissions().mode() & 0o777;
    assert_eq!(directory, 0o700, "private parent is {directory:o}");
}

#[cfg(unix)]
#[test]
fn a_private_bare_filename_does_not_harden_the_current_directory() {
    // The current directory belongs to the user's project. Writing one private
    // file into it must not silently lock the whole directory to `0700`.
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o755)).unwrap();

    let _guard = lock_working_directory();
    let previous = std::env::current_dir().unwrap();
    std::env::set_current_dir(dir.path()).unwrap();
    let outcome = replace_private(Path::new("secret.json"), b"token");
    std::env::set_current_dir(previous).unwrap();
    outcome.expect("replace");

    let directory = std::fs::metadata(dir.path()).unwrap().permissions().mode() & 0o777;
    assert_eq!(
        directory, 0o755,
        "the working directory became {directory:o}"
    );
    let file = std::fs::metadata(dir.path().join("secret.json"))
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(file, 0o600, "the file itself must still be owner-only");
}

#[cfg(unix)]
#[test]
fn a_private_replacement_over_an_exposed_file_re_hardens_it() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("credentials.json");
    std::fs::write(&path, b"old").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();

    replace_private(&path, b"new").expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "an exposed file stayed {mode:o}");
}

#[cfg(unix)]
#[test]
fn a_new_user_file_lands_at_the_umask_default() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    // What an ordinary editor creating this file would produce, measured
    // against the same umask this process is running under rather than
    // hard-coded, so the assertion holds under any umask.
    let reference = dir.path().join("reference.rs");
    std::fs::write(&reference, b"x").unwrap();
    let expected = std::fs::metadata(&reference).unwrap().permissions().mode() & 0o777;

    let path = dir.path().join("fresh.rs");
    Replace::new(&path)
        .user_file()
        .bytes(b"body")
        .expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(
        mode, expected,
        "a user's new file landed at {mode:o}, not {expected:o}"
    );
}

#[cfg(unix)]
#[test]
fn a_user_file_still_keeps_an_existing_mode() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("build.sh");
    std::fs::write(&path, b"old").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();

    Replace::new(&path)
        .user_file()
        .bytes(b"new")
        .expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o755, "the executable bit was lost: {mode:o}");
}

#[cfg(unix)]
#[test]
fn an_existing_mode_survives_replacement() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("script.sh");
    std::fs::write(&path, b"old").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o750)).unwrap();

    replace(&path, b"new").expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o750, "mode became {mode:o}");
}

#[cfg(unix)]
#[test]
fn a_newly_created_file_defaults_to_owner_only() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("fresh.json");
    replace(&path, b"body").expect("replace");

    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "a new file landed at {mode:o}");
}

#[cfg(unix)]
#[test]
fn create_new_private_reports_and_re_hardens_an_existing_file() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("state.ndjson");

    assert!(create_new_private(&path).unwrap().is_some(), "first create");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();

    assert!(
        create_new_private(&path).unwrap().is_none(),
        "second create"
    );
    let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "existing file stayed {mode:o}");
}

#[test]
fn open_private_append_supports_locked_appends() {
    use std::io::Write as _;

    let dir = TempDir::new().unwrap();
    let path = dir.path().join("history.ndjson");
    for line in ["one\n", "two\n"] {
        let mut file = open_private_append(&path).unwrap();
        file.lock().unwrap();
        file.write_all(line.as_bytes()).unwrap();
        file.unlock().unwrap();
    }

    assert_eq!(std::fs::read_to_string(&path).unwrap(), "one\ntwo\n");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
}

#[cfg(unix)]
#[test]
fn create_private_dir_all_is_owner_only() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    let nested = dir.path().join("a/b");
    create_private_dir_all(&nested).unwrap();

    let mode = std::fs::metadata(&nested).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o700);
}

#[test]
fn an_error_converts_into_io_error_with_its_message() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("doc.json");
    let error = Replace::new(&path)
        .fault(Fault::Replace)
        .bytes(b"body")
        .expect_err("injected");
    let message = error.to_string();
    let converted: std::io::Error = error.into();
    assert_eq!(converted.to_string(), message);
}
