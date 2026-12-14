//! The encrypted credential file: the fallback store where no keyring exists,
//! sealed with a key the user holds.
//!
//! Where the operating system has no credential store to offer (a headless
//! Linux server with no Secret Service on the bus, a container), the only
//! alternative to a plaintext file is a key the deployment supplies itself.
//! [`FileKey::from_environment`] reads that key from `BURIN_CREDENTIAL_FILE_KEY`
//! or, for mounted secrets, from the file `BURIN_CREDENTIAL_FILE_KEY_FILE`
//! names. Argon2id stretches it; AES-256-GCM seals the same account -> value
//! dictionary the plaintext store holds.
//!
//! The sealed document lives in its **own** file, `credentials.enc.json`,
//! never in `credentials.json`. Swift's `FileCredentialStore` writes the
//! plaintext file on Linux and Windows and decodes it as a flat dictionary; a
//! Rust writer that re-encoded that document into an envelope would be the one
//! -sided schema change the ownership contract forbids. Plaintext secrets are
//! migrated into the sealed file once and the plaintext file is removed, the
//! same move the keyring migration makes.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use argon2::{Algorithm, Argon2, Params, Version};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::private_file_transaction::FileTransaction;

/// The passphrase, verbatim. Read from the environment once per store.
pub const FILE_KEY_ENV: &str = "BURIN_CREDENTIAL_FILE_KEY";
/// A file whose contents are the passphrase, for deployments that mount
/// secrets rather than export them. A trailing newline is not part of the key.
pub const FILE_KEY_FILE_ENV: &str = "BURIN_CREDENTIAL_FILE_KEY_FILE";

const ENVELOPE_FORMAT: &str = "burin.credentials.encrypted";
const ENVELOPE_VERSION: u32 = 1;
const KDF_ALGORITHM: &str = "argon2id";
const CIPHER: &str = "aes-256-gcm";
/// Argon2id parameters: 64 MiB, three passes, one lane. The RFC 9106 second
/// recommended setting; roughly a tenth of a second per derivation on a
/// current server, and the derivation is memoized per salt below.
const KDF_MEMORY_KIB: u32 = 64 * 1024;
const KDF_ITERATIONS: u32 = 3;
const KDF_PARALLELISM: u32 = 1;
const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 12;
const KEY_LEN: usize = 32;

/// The user's passphrase. Zeroed on drop and never printed.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct FileKey(Vec<u8>);

impl std::fmt::Debug for FileKey {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("FileKey([REDACTED])")
    }
}

impl FileKey {
    /// A key from explicit bytes. Blank is refused: an empty passphrase would
    /// seal the file with something anyone can supply.
    pub fn new(passphrase: impl AsRef<[u8]>) -> io::Result<Self> {
        let bytes = passphrase.as_ref();
        if bytes.iter().all(u8::is_ascii_whitespace) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("{FILE_KEY_ENV} is blank; a credential file key must have content"),
            ));
        }
        Ok(Self(bytes.to_vec()))
    }

    /// The key the process environment configures, if any.
    ///
    /// `BURIN_CREDENTIAL_FILE_KEY` wins over `BURIN_CREDENTIAL_FILE_KEY_FILE`
    /// when both are set. An unreadable key file is an error, not "no key":
    /// falling through to plaintext there would silently undo the deployment's
    /// choice.
    pub fn from_environment() -> io::Result<Option<Self>> {
        Self::from_sources(
            std::env::var_os(FILE_KEY_ENV),
            std::env::var_os(FILE_KEY_FILE_ENV).map(PathBuf::from),
        )
    }

    fn from_sources(
        direct: Option<std::ffi::OsString>,
        key_file: Option<PathBuf>,
    ) -> io::Result<Option<Self>> {
        if let Some(value) = direct.filter(|value| !value.is_empty()) {
            return Self::new(value.as_encoded_bytes()).map(Some);
        }
        let Some(path) = key_file.filter(|path| !path.as_os_str().is_empty()) else {
            return Ok(None);
        };
        let contents = Zeroizing::new(burin_tui_durable_file::read(&path).map_err(|error| {
            io::Error::new(
                error.kind(),
                format!(
                    "{FILE_KEY_FILE_ENV} names {} but it could not be read: {error}",
                    path.display()
                ),
            )
        })?);
        let trimmed = trim_trailing_newlines(&contents);
        Self::new(trimmed).map(Some).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                format!(
                    "{FILE_KEY_FILE_ENV} names {} but it is blank",
                    path.display()
                ),
            )
        })
    }
}

fn trim_trailing_newlines(bytes: &[u8]) -> &[u8] {
    let end = bytes
        .iter()
        .rposition(|byte| !matches!(byte, b'\n' | b'\r'))
        .map_or(0, |index| index + 1);
    &bytes[..end]
}

/// The on-disk shape. Every field outside `ciphertext` is bound into the AEAD
/// as associated data, so a tampered KDF parameter fails authentication rather
/// than deriving a different key and failing later with a worse message.
#[derive(Debug, Serialize, Deserialize)]
struct Envelope {
    format: String,
    version: u32,
    kdf: KdfParams,
    cipher: String,
    nonce: String,
    ciphertext: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct KdfParams {
    algorithm: String,
    #[serde(rename = "memoryKib")]
    memory_kib: u32,
    iterations: u32,
    parallelism: u32,
    salt: String,
}

impl KdfParams {
    fn fresh() -> io::Result<Self> {
        let mut salt = [0_u8; SALT_LEN];
        getrandom::fill(&mut salt).map_err(|error| {
            io::Error::other(format!(
                "could not draw a salt for the credential file: {error}"
            ))
        })?;
        Ok(Self {
            algorithm: KDF_ALGORITHM.to_string(),
            memory_kib: KDF_MEMORY_KIB,
            iterations: KDF_ITERATIONS,
            parallelism: KDF_PARALLELISM,
            salt: BASE64.encode(salt),
        })
    }

    fn derive(&self, key: &FileKey) -> io::Result<Zeroizing<[u8; KEY_LEN]>> {
        if self.algorithm != KDF_ALGORITHM {
            return Err(invalid(format!(
                "credential file uses an unsupported key derivation: {}",
                self.algorithm
            )));
        }
        let salt = BASE64
            .decode(&self.salt)
            .map_err(|_| invalid("credential file salt is not base64"))?;
        let params = Params::new(
            self.memory_kib,
            self.iterations,
            self.parallelism,
            Some(KEY_LEN),
        )
        .map_err(|error| invalid(format!("credential file KDF parameters: {error}")))?;
        let mut derived = Zeroizing::new([0_u8; KEY_LEN]);
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
            .hash_password_into(&key.0, &salt, derived.as_mut())
            .map_err(|error| {
                io::Error::other(format!("credential file key derivation: {error}"))
            })?;
        Ok(derived)
    }
}

/// The associated data: the whole header, canonically serialized.
fn aad(kdf: &KdfParams) -> io::Result<Vec<u8>> {
    #[derive(Serialize)]
    struct Header<'a> {
        format: &'a str,
        version: u32,
        kdf: &'a KdfParams,
        cipher: &'a str,
    }
    serde_json::to_vec(&Header {
        format: ENVELOPE_FORMAT,
        version: ENVELOPE_VERSION,
        kdf,
        cipher: CIPHER,
    })
    .map_err(|error| io::Error::other(format!("encode credential file header: {error}")))
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}

/// A file-backed store whose document is sealed with a [`FileKey`].
///
/// Reads and writes take the same private-file lock the plaintext store takes,
/// so peer processes serialize on the document. The derived key is memoized per
/// salt: the salt is kept stable across rewrites (only the nonce changes), so
/// one Argon2id derivation serves a store's lifetime.
#[derive(Clone)]
pub(crate) struct EncryptedFileStore {
    path: PathBuf,
    key: FileKey,
    derived: Arc<Mutex<Option<DerivedKey>>>,
}

/// One Argon2id derivation, remembered with the parameters that produced it.
type DerivedKey = (KdfParams, Zeroizing<[u8; KEY_LEN]>);

impl std::fmt::Debug for EncryptedFileStore {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("EncryptedFileStore")
            .field("path", &self.path)
            .finish_non_exhaustive()
    }
}

impl EncryptedFileStore {
    pub(crate) fn new(path: PathBuf, key: FileKey) -> Self {
        Self {
            path,
            key,
            derived: Arc::default(),
        }
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    /// The sealed file that stands beside a plaintext `credentials.json`.
    pub(crate) fn sibling_of(plaintext: &Path) -> PathBuf {
        plaintext.with_file_name("credentials.enc.json")
    }

    pub(crate) fn list(&self) -> io::Result<Vec<String>> {
        self.with_lock(|| Ok(self.read_locked()?.keys().cloned().collect()))
    }

    pub(crate) fn present_accounts(&self) -> io::Result<Vec<String>> {
        self.with_lock(|| {
            Ok(self
                .read_locked()?
                .into_iter()
                .filter(|(_, value)| !value.trim().is_empty())
                .map(|(account, _)| account)
                .collect())
        })
    }

    pub(crate) fn get(&self, account: &str) -> io::Result<Option<String>> {
        self.with_lock(|| Ok(self.read_locked()?.get(account).cloned()))
    }

    pub(crate) fn set(&self, account: &str, value: &str) -> io::Result<()> {
        self.with_lock(|| {
            let mut values = self.read_locked()?;
            values.insert(account.to_string(), value.to_string());
            self.write_locked(&values)
        })
    }

    pub(crate) fn delete(&self, account: &str) -> io::Result<()> {
        self.with_lock(|| {
            let mut values = self.read_locked()?;
            values.remove(account);
            self.write_locked(&values)
        })
    }

    /// Move every secret from the plaintext file into this store, then remove
    /// the plaintext file. Returns how many accounts moved; never a value.
    ///
    /// Plaintext values win a conflict: on a machine where another writer still
    /// produces the plaintext document, it is the newer of the two.
    pub(crate) fn absorb_plaintext(&self, plaintext: &Path) -> io::Result<usize> {
        if !plaintext.exists() {
            return Ok(0);
        }
        self.with_lock(|| {
            FileTransaction::private(plaintext).with_lock(
                || {
                    if !plaintext.exists() {
                        return Ok(0);
                    }
                    let legacy = super::read_file_store(plaintext)?;
                    if !legacy.is_empty() {
                        let mut values = self.read_locked()?;
                        values.extend(legacy.iter().map(|(k, v)| (k.clone(), v.clone())));
                        self.write_locked(&values)?;
                    }
                    // The plaintext held nothing else, so the whole file goes;
                    // truncating in place would leave the bytes recoverable.
                    match std::fs::remove_file(plaintext) {
                        Ok(()) => {}
                        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                        Err(error) => return Err(error),
                    }
                    Ok(legacy.len())
                },
                std::convert::identity,
            )
        })
    }

    fn with_lock<T>(&self, operation: impl FnOnce() -> io::Result<T>) -> io::Result<T> {
        FileTransaction::private(&self.path).with_lock(operation, std::convert::identity)
    }

    fn read_locked(&self) -> io::Result<BTreeMap<String, String>> {
        if !self.path.exists() {
            return Ok(BTreeMap::new());
        }
        let text = burin_tui_durable_file::read_to_string(&self.path)?;
        let envelope: Envelope = serde_json::from_str(&text)
            .map_err(|error| invalid(format!("encrypted credential store is invalid: {error}")))?;
        if envelope.format != ENVELOPE_FORMAT || envelope.version != ENVELOPE_VERSION {
            return Err(invalid(format!(
                "encrypted credential store {} has format {} v{}; this build reads {ENVELOPE_FORMAT} v{ENVELOPE_VERSION}",
                self.path.display(),
                envelope.format,
                envelope.version
            )));
        }
        if envelope.cipher != CIPHER {
            return Err(invalid(format!(
                "encrypted credential store uses an unsupported cipher: {}",
                envelope.cipher
            )));
        }
        let nonce = BASE64
            .decode(&envelope.nonce)
            .map_err(|_| invalid("encrypted credential store nonce is not base64"))?;
        let ciphertext = BASE64
            .decode(&envelope.ciphertext)
            .map_err(|_| invalid("encrypted credential store ciphertext is not base64"))?;
        let derived = self.derived_key(&envelope.kdf)?;
        let cipher = Aes256Gcm::new_from_slice(derived.as_ref())
            .map_err(|_| io::Error::other("credential file cipher key has the wrong length"))?;
        let plaintext = Zeroizing::new(
            cipher
                .decrypt(
                    &Nonce::try_from(&nonce[..])
                        .map_err(|_| invalid("encrypted credential store nonce has the wrong length"))?,
                    Payload {
                        msg: &ciphertext,
                        aad: &aad(&envelope.kdf)?,
                    },
                )
                .map_err(|_| {
                    io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        format!(
                            "the configured credential file key does not open {}; if {FILE_KEY_ENV} changed, restore the key the file was sealed with",
                            self.path.display()
                        ),
                    )
                })?,
        );
        serde_json::from_slice::<BTreeMap<String, String>>(&plaintext).map_err(|error| {
            invalid(format!(
                "encrypted credential store content is invalid: {error}"
            ))
        })
    }

    fn write_locked(&self, values: &BTreeMap<String, String>) -> io::Result<()> {
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent)?;
            super::set_owner_only_dir(parent)?;
        }
        let kdf = match self.current_kdf()? {
            Some(kdf) => kdf,
            None => KdfParams::fresh()?,
        };
        let derived = self.derived_key(&kdf)?;
        let plaintext = Zeroizing::new(
            serde_json::to_vec(values)
                .map_err(|error| io::Error::other(format!("encode credentials: {error}")))?,
        );
        let mut nonce = [0_u8; NONCE_LEN];
        getrandom::fill(&mut nonce).map_err(|error| {
            io::Error::other(format!(
                "could not draw a nonce for the credential file: {error}"
            ))
        })?;
        let cipher = Aes256Gcm::new_from_slice(derived.as_ref())
            .map_err(|_| io::Error::other("credential file cipher key has the wrong length"))?;
        let ciphertext = cipher
            .encrypt(
                &Nonce::try_from(&nonce[..])
                    .map_err(|_| io::Error::other("credential file nonce has the wrong length"))?,
                Payload {
                    msg: &plaintext,
                    aad: &aad(&kdf)?,
                },
            )
            .map_err(|_| io::Error::other("sealing the credential file failed"))?;
        let envelope = Envelope {
            format: ENVELOPE_FORMAT.to_string(),
            version: ENVELOPE_VERSION,
            kdf,
            cipher: CIPHER.to_string(),
            nonce: BASE64.encode(nonce),
            ciphertext: BASE64.encode(ciphertext),
        };
        let data = serde_json::to_vec_pretty(&envelope)
            .map_err(|error| io::Error::other(format!("encode credential envelope: {error}")))?;
        burin_tui_util::private_state::write_private_atomic(&self.path, &data)
    }

    /// The KDF parameters the file on disk was sealed with, so a rewrite keeps
    /// its salt (and the memoized derivation) instead of drawing a new one.
    fn current_kdf(&self) -> io::Result<Option<KdfParams>> {
        if let Some((kdf, _)) = self
            .derived
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
        {
            return Ok(Some(kdf.clone()));
        }
        if !self.path.exists() {
            return Ok(None);
        }
        let text = burin_tui_durable_file::read_to_string(&self.path)?;
        let envelope: Envelope = serde_json::from_str(&text)
            .map_err(|error| invalid(format!("encrypted credential store is invalid: {error}")))?;
        Ok(Some(envelope.kdf))
    }

    fn derived_key(&self, kdf: &KdfParams) -> io::Result<Zeroizing<[u8; KEY_LEN]>> {
        let mut cached = self.derived.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((cached_kdf, key)) = cached.as_ref() {
            if cached_kdf == kdf {
                return Ok(key.clone());
            }
        }
        let derived = kdf.derive(&self.key)?;
        *cached = Some((kdf.clone(), derived.clone()));
        Ok(derived)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn key(passphrase: &str) -> FileKey {
        FileKey::new(passphrase).unwrap()
    }

    #[test]
    fn a_sealed_store_round_trips_and_writes_no_plaintext_to_disk() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("credentials.enc.json");
        let store = EncryptedFileStore::new(path.clone(), key("correct horse"));
        store.set("openai", "sk-live-value-1234").unwrap();
        store.set("anthropic", "another-secret").unwrap();

        let on_disk = std::fs::read_to_string(&path).unwrap();
        assert!(!on_disk.contains("sk-live-value-1234"), "{on_disk}");
        assert!(!on_disk.contains("another-secret"), "{on_disk}");
        assert!(
            !on_disk.contains("openai"),
            "account names are inside the seal too: {on_disk}"
        );
        assert!(on_disk.contains(ENVELOPE_FORMAT));
        assert!(on_disk.contains(KDF_ALGORITHM));

        let reopened = EncryptedFileStore::new(path, key("correct horse"));
        assert_eq!(
            reopened.get("openai").unwrap().as_deref(),
            Some("sk-live-value-1234")
        );
        assert_eq!(
            reopened.list().unwrap(),
            vec!["anthropic".to_string(), "openai".to_string()]
        );
        reopened.delete("openai").unwrap();
        assert_eq!(reopened.get("openai").unwrap(), None);
    }

    #[test]
    fn the_wrong_key_is_refused_with_a_message_naming_the_env_var() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("credentials.enc.json");
        EncryptedFileStore::new(path.clone(), key("right"))
            .set("openai", "value")
            .unwrap();

        let error = EncryptedFileStore::new(path, key("wrong"))
            .get("openai")
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
        assert!(error.to_string().contains(FILE_KEY_ENV), "{error}");
        assert!(!error.to_string().contains("value"), "{error}");
    }

    #[test]
    fn a_tampered_header_fails_authentication_instead_of_deriving_a_different_key() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("credentials.enc.json");
        EncryptedFileStore::new(path.clone(), key("k"))
            .set("openai", "value")
            .unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        let weakened = text.replace(
            &format!("\"memoryKib\": {KDF_MEMORY_KIB}"),
            "\"memoryKib\": 8",
        );
        assert_ne!(
            weakened, text,
            "the fixture must actually change the header"
        );
        std::fs::write(&path, weakened).unwrap();

        let error = EncryptedFileStore::new(path, key("k"))
            .get("openai")
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{error}");
    }

    #[test]
    fn rewrites_keep_the_salt_and_change_the_nonce() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("credentials.enc.json");
        let store = EncryptedFileStore::new(path.clone(), key("k"));
        store.set("a", "1").unwrap();
        let first: Envelope =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        store.set("b", "2").unwrap();
        let second: Envelope =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(first.kdf.salt, second.kdf.salt);
        assert_ne!(first.nonce, second.nonce);
    }

    #[test]
    fn plaintext_secrets_are_absorbed_and_the_plaintext_file_removed() {
        let dir = TempDir::new().unwrap();
        let plaintext = dir.path().join("credentials.json");
        std::fs::write(&plaintext, r#"{"openai":"from-plaintext","legacy":"x"}"#).unwrap();
        let store = EncryptedFileStore::new(EncryptedFileStore::sibling_of(&plaintext), key("k"));
        store.set("openai", "from-sealed").unwrap();

        assert_eq!(store.absorb_plaintext(&plaintext).unwrap(), 2);
        assert!(!plaintext.exists(), "the plaintext file must be gone");
        assert_eq!(store.get("legacy").unwrap().as_deref(), Some("x"));
        assert_eq!(
            store.get("openai").unwrap().as_deref(),
            Some("from-plaintext"),
            "the plaintext value is the newer writer's and wins"
        );
        assert_eq!(store.absorb_plaintext(&plaintext).unwrap(), 0);
    }

    #[test]
    fn the_key_comes_from_the_value_or_a_mounted_file_and_never_from_blank() {
        assert!(FileKey::from_sources(None, None).unwrap().is_none());
        assert!(FileKey::from_sources(Some("".into()), None)
            .unwrap()
            .is_none());
        assert!(FileKey::from_sources(Some("   ".into()), None).is_err());

        let dir = TempDir::new().unwrap();
        let key_file = dir.path().join("key");
        std::fs::write(&key_file, "mounted-secret\n").unwrap();
        let from_file = FileKey::from_sources(None, Some(key_file.clone()))
            .unwrap()
            .unwrap();
        assert_eq!(from_file.0, b"mounted-secret");

        let direct = FileKey::from_sources(Some("direct".into()), Some(key_file))
            .unwrap()
            .unwrap();
        assert_eq!(direct.0, b"direct", "the value outranks the file");

        let missing = FileKey::from_sources(None, Some(dir.path().join("absent"))).unwrap_err();
        assert!(missing.to_string().contains(FILE_KEY_FILE_ENV), "{missing}");
        std::fs::write(dir.path().join("blank"), "\n").unwrap();
        assert!(FileKey::from_sources(None, Some(dir.path().join("blank"))).is_err());
    }

    #[test]
    fn the_key_never_prints() {
        assert_eq!(format!("{:?}", key("secret")), "FileKey([REDACTED])");
    }
}
