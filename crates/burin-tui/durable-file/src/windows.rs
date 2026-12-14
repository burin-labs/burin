//! Handle-owned Windows staging, metadata preservation, and atomic publication.

use std::ffi::{OsStr, OsString};
use std::fs::{File, OpenOptions};
use std::io;
use std::mem::size_of;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use std::path::Path;
use std::ptr;

use windows_sys::Wdk::Foundation::OBJECT_ATTRIBUTES;
use windows_sys::Wdk::Storage::FileSystem::{
    FileRenameInformationEx, FileStreamInformation, NtCreateFile, NtQueryInformationFile,
    NtSetInformationFile, FILE_CREATE, FILE_NON_DIRECTORY_FILE, FILE_OPEN, FILE_RENAME_INFORMATION,
    FILE_RENAME_POSIX_SEMANTICS, FILE_RENAME_REPLACE_IF_EXISTS, FILE_STREAM_INFORMATION,
    FILE_SYNCHRONOUS_IO_NONALERT, FILE_WRITE_THROUGH,
};

use windows_sys::Win32::Foundation::{
    LocalFree, RtlNtStatusToDosError, ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_SUCCESS,
    FILETIME, GENERIC_READ, GENERIC_WRITE, OBJ_CASE_INSENSITIVE, STATUS_BUFFER_OVERFLOW,
    STATUS_BUFFER_TOO_SMALL, STATUS_DELETE_PENDING, STATUS_FILE_DELETED, UNICODE_STRING,
};
use windows_sys::Win32::Security::Authorization::{
    GetSecurityInfo, SetSecurityInfo, SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::{
    GetSecurityDescriptorControl, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION,
    SE_DACL_PROTECTED, UNPROTECTED_DACL_SECURITY_INFORMATION,
};
use windows_sys::Win32::Storage::FileSystem::{
    FileDispositionInfo, GetFileTime, GetVolumeInformationByHandleW, SetFileInformationByHandle,
    SetFileTime, DELETE, FILE_ATTRIBUTE_COMPRESSED, FILE_ATTRIBUTE_ENCRYPTED,
    FILE_ATTRIBUTE_NORMAL, FILE_DISPOSITION_INFO, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_FLAG_WRITE_THROUGH, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, SYNCHRONIZE,
    WRITE_DAC,
};
use windows_sys::Win32::System::SystemServices::{FILE_NAMED_STREAMS, FILE_PERSISTENT_ACLS};
use windows_sys::Win32::System::IO::IO_STATUS_BLOCK;

pub(super) fn staging_options(options: &mut OpenOptions) {
    // This handle renames, prepares and discards itself, so nothing after
    // creation resolves the staging name. It shares deletion because it is
    // still open, now at the destination name, while its post-publication
    // flush runs: denying deletion there made every concurrent save of the
    // same path fail its replacement with a sharing violation.
    options
        .access_mode(GENERIC_WRITE | DELETE | WRITE_DAC)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_WRITE_THROUGH);
}

#[link(name = "ntdll", kind = "raw-dylib")]
extern "system" {
    fn RtlGetLastNtStatus() -> i32;
}

/// Whether an open that just failed on this thread lost a race with a
/// concurrent replacement of the same name, so an immediate reopen will find
/// the new generation. Measured on NTFS (bc#10927): the open resolves the name
/// to the generation a POSIX rename is replacing and fails with
/// `STATUS_FILE_DELETED`, which Win32 reports as `ERROR_ACCESS_DENIED`. The
/// native status separates that from a real permission denial.
pub(super) fn transient_open_failure(error: &io::Error) -> bool {
    match error.raw_os_error() {
        Some(code) if code == ERROR_SHARING_VIOLATION as i32 => true,
        Some(code) if code == ERROR_ACCESS_DENIED as i32 => matches!(
            unsafe { RtlGetLastNtStatus() },
            STATUS_FILE_DELETED | STATUS_DELETE_PENDING
        ),
        _ => false,
    }
}

/// Delete an unpublished staging file through its own handle, so cleanup
/// never resolves a name another process may have reused.
pub(super) fn discard(file: &File) -> io::Result<()> {
    let disposition = FILE_DISPOSITION_INFO { DeleteFile: true };
    checked(unsafe {
        SetFileInformationByHandle(
            file.as_raw_handle(),
            FileDispositionInfo,
            std::ptr::from_ref(&disposition).cast(),
            size_of::<FILE_DISPOSITION_INFO>() as u32,
        )
    })
}

pub(super) fn preserve_metadata(staged: &File, destination: &Path) -> io::Result<()> {
    // The parent is pinned by Directory. Metadata and streams belong to this
    // retained file generation even when another writer replaces its name.
    // OPEN_REPARSE_POINT reads a link's metadata, never its outside target.
    let Some(original) = open_original(destination)? else {
        return Ok(());
    };
    let metadata = original.metadata()?;
    let protected_attributes = FILE_ATTRIBUTE_COMPRESSED | FILE_ATTRIBUTE_ENCRYPTED;
    if metadata.file_attributes() & protected_attributes
        != staged.metadata()?.file_attributes() & protected_attributes
    {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "replacement cannot preserve this file's compression or encryption",
        ));
    }
    let mut capabilities = 0;
    checked(unsafe {
        GetVolumeInformationByHandleW(
            original.as_raw_handle(),
            ptr::null_mut(),
            0,
            ptr::null_mut(),
            ptr::null_mut(),
            &mut capabilities,
            ptr::null_mut(),
            0,
        )
    })?;
    if capabilities & FILE_NAMED_STREAMS != 0 && !metadata.file_type().is_symlink() {
        copy_streams(&original, staged)?;
    }
    let mut creation = FILETIME::default();
    checked(unsafe {
        GetFileTime(
            original.as_raw_handle(),
            &mut creation,
            ptr::null_mut(),
            ptr::null_mut(),
        )
    })?;
    checked(unsafe { SetFileTime(staged.as_raw_handle(), &creation, ptr::null(), ptr::null()) })?;
    if capabilities & FILE_PERSISTENT_ACLS != 0 {
        copy_dacl(&original, staged)?;
    }
    Ok(())
}

fn open_original(path: &Path) -> io::Result<Option<File>> {
    // Sharing deletion lets a concurrent save publish over this generation
    // while its metadata is read; the handle keeps reading the same file.
    let mut options = OpenOptions::new();
    options
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    for attempt in 0..8 {
        match options.open(path) {
            Ok(file) => return Ok(Some(file)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error)
                if error.raw_os_error() == Some(ERROR_SHARING_VIOLATION as i32) && attempt < 7 =>
            {
                // Another program holds the destination without sharing
                // reads. Nothing has been copied or published.
                std::thread::sleep(std::time::Duration::from_millis(1 << attempt));
            }
            Err(error) => return Err(error),
        }
    }
    unreachable!("the final metadata-open attempt returns")
}

fn copy_dacl(original: &File, staged: &File) -> io::Result<()> {
    let mut dacl = ptr::null_mut();
    let mut descriptor = ptr::null_mut();
    let status = unsafe {
        GetSecurityInfo(
            original.as_raw_handle(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            &mut dacl,
            ptr::null_mut(),
            &mut descriptor,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    if descriptor.is_null() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "missing file security descriptor",
        ));
    }
    let descriptor = LocalAllocation(descriptor);
    let mut control = 0;
    let mut revision = 0;
    checked(unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) })?;
    let inheritance = if control & SE_DACL_PROTECTED != 0 {
        PROTECTED_DACL_SECURITY_INFORMATION
    } else {
        UNPROTECTED_DACL_SECURITY_INFORMATION
    };
    let status = unsafe {
        SetSecurityInfo(
            staged.as_raw_handle(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | inheritance,
            ptr::null_mut(),
            ptr::null_mut(),
            dacl,
            ptr::null(),
        )
    };
    if status == ERROR_SUCCESS {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(status as i32))
    }
}

struct LocalAllocation(*mut std::ffi::c_void);
impl Drop for LocalAllocation {
    fn drop(&mut self) {
        unsafe {
            LocalFree(self.0);
        }
    }
}

fn copy_streams(original: &File, staged: &File) -> io::Result<()> {
    let mut buffer = vec![0_u64; 512];
    let used = loop {
        let mut result = IO_STATUS_BLOCK::default();
        let length = buffer.len() * size_of::<u64>();
        let status = unsafe {
            NtQueryInformationFile(
                original.as_raw_handle(),
                &mut result,
                buffer.as_mut_ptr().cast(),
                length as u32,
                FileStreamInformation,
            )
        };
        if matches!(status, STATUS_BUFFER_OVERFLOW | STATUS_BUFFER_TOO_SMALL)
            && length < 16 * 1024 * 1024
        {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        nt_checked(status)?;
        break result.Information;
    };
    let bytes =
        unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), buffer.len() * 8) };
    if used > bytes.len() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid stream inventory size",
        ));
    }
    let mut offset = 0;
    loop {
        let header = std::mem::offset_of!(FILE_STREAM_INFORMATION, StreamName);
        if offset + size_of::<FILE_STREAM_INFORMATION>() > used {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "truncated stream inventory",
            ));
        }
        let data = unsafe {
            ptr::read_unaligned(bytes.as_ptr().add(offset).cast::<FILE_STREAM_INFORMATION>())
        };
        let length = data.StreamNameLength as usize;
        if !length.is_multiple_of(2) || offset + header + length > used {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid stream name length",
            ));
        }
        let raw: Vec<u16> = bytes[offset + header..offset + header + length]
            .chunks_exact(2)
            .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
            .collect();
        if let Some(name) = stream_name(&raw)? {
            let mut source = open_stream(original, &name)?;
            let mut target = create_stream(staged, &name)?;
            io::copy(&mut source, &mut target)?;
            target.sync_all()?;
        }
        if data.NextEntryOffset == 0 {
            return Ok(());
        }
        let next = data.NextEntryOffset as usize;
        if next < header + length || next > used - offset {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid stream inventory offset",
            ));
        }
        offset += next;
    }
}

/// Open a named stream relative to its file's handle, never by path.
fn open_stream(original: &File, name: &OsStr) -> io::Result<File> {
    relative_stream(
        original,
        name,
        GENERIC_READ | SYNCHRONIZE,
        FILE_OPEN,
        FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
    )
}

/// Create a named stream on the staged generation through its handle.
fn create_stream(staged: &File, name: &OsStr) -> io::Result<File> {
    relative_stream(
        staged,
        name,
        GENERIC_WRITE | SYNCHRONIZE,
        FILE_CREATE,
        FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT | FILE_WRITE_THROUGH,
    )
}

fn relative_stream(
    file: &File,
    name: &OsStr,
    access: u32,
    disposition: u32,
    options: u32,
) -> io::Result<File> {
    let mut units: Vec<u16> = name.encode_wide().collect();
    let length = (units.len() * 2)
        .try_into()
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "stream name too long"))?;
    let name = UNICODE_STRING {
        Length: length,
        MaximumLength: length,
        Buffer: units.as_mut_ptr(),
    };
    let attributes = OBJECT_ATTRIBUTES {
        Length: size_of::<OBJECT_ATTRIBUTES>() as u32,
        RootDirectory: file.as_raw_handle(),
        ObjectName: &name,
        Attributes: OBJ_CASE_INSENSITIVE,
        ..Default::default()
    };
    let mut handle = ptr::null_mut();
    let mut result = IO_STATUS_BLOCK::default();
    nt_checked(unsafe {
        NtCreateFile(
            &mut handle,
            access,
            &attributes,
            &mut result,
            ptr::null(),
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            disposition,
            options,
            ptr::null(),
            0,
        )
    })?;
    Ok(unsafe { File::from_raw_handle(handle) })
}

/// Normalize the OS stream shape once before it becomes an appended path.
fn stream_name(raw: &[u16]) -> io::Result<Option<OsString>> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidData, "invalid named stream");
    let name = raw;
    const SUFFIX: &[u16] = &[58, 36, 68, 65, 84, 65]; // :$DATA
    if name.first() != Some(&58) || !name.ends_with(SUFFIX) || name.len() < 7 {
        return Err(invalid());
    }
    let label = &name[1..name.len() - SUFFIX.len()];
    if label.iter().any(|unit| matches!(*unit, 47 | 58 | 92)) {
        return Err(invalid());
    }
    Ok((!label.is_empty()).then(|| OsString::from_wide(name)))
}

pub(super) fn rename(file: &File, parent: &File, destination: &OsStr) -> io::Result<()> {
    let name: Vec<u16> = destination.encode_wide().collect();
    let offset = std::mem::offset_of!(FILE_RENAME_INFORMATION, FileName);
    let length =
        (offset + (name.len() + 1) * size_of::<u16>()).max(size_of::<FILE_RENAME_INFORMATION>());
    // u64 storage supplies the C structure's alignment as well as its variable
    // UTF-16 tail on both 32- and 64-bit Windows.
    let mut buffer = vec![0_u64; length.div_ceil(size_of::<u64>())];
    let info = buffer.as_mut_ptr().cast::<FILE_RENAME_INFORMATION>();
    unsafe {
        ptr::write(info, FILE_RENAME_INFORMATION::default());
        (*info).Anonymous.Flags = FILE_RENAME_REPLACE_IF_EXISTS | FILE_RENAME_POSIX_SEMANTICS;
        (*info).RootDirectory = parent.as_raw_handle();
        (*info).FileNameLength = (name.len() * size_of::<u16>()).try_into().map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidInput, "replacement path too long")
        })?;
        ptr::copy_nonoverlapping(
            name.as_ptr(),
            buffer.as_mut_ptr().cast::<u8>().add(offset).cast::<u16>(),
            name.len(),
        );
        let mut result = IO_STATUS_BLOCK::default();
        // The Win32 wrapper rejects this directory-relative form. Use the
        // native operation's documented RootDirectory contract directly.
        let status = NtSetInformationFile(
            file.as_raw_handle(),
            &mut result,
            buffer.as_ptr().cast(),
            length.try_into().map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidInput, "replacement path too long")
            })?,
            FileRenameInformationEx,
        );
        if status >= 0 {
            Ok(())
        } else {
            Err(io::Error::from_raw_os_error(
                RtlNtStatusToDosError(status) as i32
            ))
        }
    }
}

fn nt_checked(status: i32) -> io::Result<()> {
    if status >= 0 {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(
            unsafe { RtlNtStatusToDosError(status) } as i32,
        ))
    }
}

fn checked(result: i32) -> io::Result<()> {
    if result == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
