//! Every file this host may keep a credential in.
//!
//! The confinement a model's commands run under must refuse these reads even
//! when a person grants a read root that contains them (bc#9826). That answer
//! belongs here, beside the resolvers that choose each path, so a new
//! credential file or a moved default reaches the denial without a second list.
//!
//! The list is deliberately wider than what this process uses. A store another
//! session wrote, or the default this process skipped because an override or
//! `BURIN_SKIP_KEYCHAIN` chose something else, is still a file of keys on disk.

use std::path::PathBuf;

use super::encrypted_file::{EncryptedFileStore, FILE_KEY_FILE_ENV};
use super::{non_empty_env, CREDENTIAL_STORE_PATH_ENV};

/// The credential files a confined child must not read, deduplicated.
///
/// Paths that do not exist are included: the store can be created mid-session
/// by `/keys`, and a denial for an absent file costs nothing.
pub fn credential_file_paths() -> Vec<PathBuf> {
    let mut paths: Vec<PathBuf> = Vec::new();
    let mut push = |path: Option<PathBuf>| {
        if let Some(path) = path {
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
    };
    for path in super::harn_secret_path::harn_secret_store_paths() {
        push(Some(path));
    }
    // The provider fallback store, plaintext or sealed beside it.
    let provider_stores = [
        non_empty_env(CREDENTIAL_STORE_PATH_ENV).map(PathBuf::from),
        #[cfg(not(target_os = "macos"))]
        super::default_credentials_file(),
    ];
    for plaintext in provider_stores.into_iter().flatten() {
        push(Some(EncryptedFileStore::sibling_of(&plaintext)));
        push(Some(plaintext));
    }
    push(non_empty_env(FILE_KEY_FILE_ENV).map(PathBuf::from));
    paths
}
