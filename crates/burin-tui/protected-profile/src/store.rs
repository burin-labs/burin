use std::collections::BTreeMap;
use std::fmt;
use std::io::Write;
use std::path::{Path, PathBuf};

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{
    disclose_from_profile, DisclosureAuthorization, DisclosurePolicy, DisclosureRequest,
    DisclosureSource, ProfileError, ProtectedFieldClass, ProtectedProfile,
    ProtectedProfileDisclosure, ProtectedProfileStatus,
};

const ENVELOPE_SCHEMA: &str = "burin.protected_profile_envelope.v1";
const ENVELOPE_ALGORITHM: &str = "AES-256-GCM";

#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct ProfileCipherKey([u8; 32]);

impl fmt::Debug for ProfileCipherKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("ProfileCipherKey([REDACTED])")
    }
}

impl ProfileCipherKey {
    pub fn generate() -> Result<Self, ProfileError> {
        let mut bytes = [0_u8; 32];
        getrandom::fill(&mut bytes).map_err(|_| ProfileError::Encryption)?;
        Ok(Self(bytes))
    }

    pub fn from_base64(encoded: &str) -> Result<Self, ProfileError> {
        let mut decoded = BASE64
            .decode(encoded)
            .map_err(|_| ProfileError::Encryption)?;
        if decoded.len() != 32 {
            decoded.zeroize();
            return Err(ProfileError::Encryption);
        }
        let mut bytes = [0_u8; 32];
        bytes.copy_from_slice(&decoded);
        decoded.zeroize();
        Ok(Self(bytes))
    }

    pub fn expose_base64_for_key_store(&self) -> Zeroizing<String> {
        Zeroizing::new(BASE64.encode(self.0))
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct EncryptedEnvelope {
    schema: String,
    algorithm: String,
    revision: u64,
    field_classes: Vec<ProtectedFieldClass>,
    nonce: String,
    ciphertext: String,
}

#[derive(Clone, Debug)]
pub struct ProtectedProfileStore {
    path: PathBuf,
}

impl ProtectedProfileStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn status(
        &self,
        key: Option<&ProfileCipherKey>,
    ) -> Result<ProtectedProfileStatus, ProfileError> {
        if !self.path.exists() {
            return Ok(ProtectedProfileStatus {
                schema: "burin.protected_profile_status.v1",
                exists: false,
                revision: None,
                available_classes: Vec::new(),
            });
        }
        let profile = self.load(key.ok_or(ProfileError::Encryption)?)?;
        Ok(ProtectedProfileStatus {
            schema: "burin.protected_profile_status.v1",
            exists: true,
            revision: Some(profile.revision),
            available_classes: profile.available_classes(),
        })
    }

    pub fn save(
        &self,
        key: &ProfileCipherKey,
        profile: &ProtectedProfile,
    ) -> Result<(), ProfileError> {
        profile.validate()?;
        let plaintext = Zeroizing::new(
            serde_json::to_vec(profile).map_err(|_| ProfileError::InvalidStoredProfile)?,
        );
        let cipher = Aes256Gcm::new_from_slice(&key.0).map_err(|_| ProfileError::Encryption)?;
        let mut nonce_bytes = [0_u8; 12];
        getrandom::fill(&mut nonce_bytes).map_err(|_| ProfileError::Encryption)?;
        let field_classes = profile.available_classes();
        let aad = envelope_aad(profile.revision, &field_classes)?;
        let ciphertext = cipher
            .encrypt(
                &Nonce::try_from(&nonce_bytes[..]).map_err(|_| ProfileError::Encryption)?,
                Payload {
                    msg: &plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| ProfileError::Encryption)?;
        let envelope = EncryptedEnvelope {
            schema: ENVELOPE_SCHEMA.to_string(),
            algorithm: ENVELOPE_ALGORITHM.to_string(),
            revision: profile.revision,
            field_classes,
            nonce: BASE64.encode(nonce_bytes),
            ciphertext: BASE64.encode(ciphertext),
        };
        let encoded = serde_json::to_vec(&envelope).map_err(|_| ProfileError::Encryption)?;
        burin_tui_durable_file::replace_private(&self.path, &encoded)
            .map_err(|error| ProfileError::Storage(error.detail().to_string()))
    }

    pub fn export(&self, key: &ProfileCipherKey) -> Result<ProtectedProfile, ProfileError> {
        self.load(key)
    }

    /// Write an explicit plaintext export without overwriting an existing file.
    pub fn export_to(&self, key: &ProfileCipherKey, target: &Path) -> Result<(), ProfileError> {
        let profile = self.load(key)?;
        let encoded = Zeroizing::new(
            serde_json::to_vec_pretty(&profile).map_err(|_| ProfileError::InvalidStoredProfile)?,
        );
        let Some(mut file) =
            burin_tui_durable_file::create_new_private(target).map_err(storage_error)?
        else {
            return Err(storage_error(std::io::Error::from(
                std::io::ErrorKind::AlreadyExists,
            )));
        };
        if let Err(error) = file.write_all(&encoded).and_then(|()| file.sync_all()) {
            drop(file);
            let _ = std::fs::remove_file(target);
            return Err(storage_error(error));
        }
        burin_tui_durable_file::restrict_file_to_owner(target);
        Ok(())
    }

    pub fn delete(&self) -> Result<bool, ProfileError> {
        if !self.path.exists() {
            return Ok(false);
        }
        std::fs::remove_file(&self.path).map_err(storage_error)?;
        Ok(true)
    }

    pub fn disclose(
        &self,
        key: Option<&ProfileCipherKey>,
        request: &DisclosureRequest,
        policy: DisclosurePolicy,
        authorization: DisclosureAuthorization,
    ) -> Result<ProtectedProfileDisclosure, ProfileError> {
        let profile = match request.source {
            DisclosureSource::UserProfile => {
                let key = key.ok_or(ProfileError::ProfileMissing)?;
                self.load(key)?
            }
            DisclosureSource::FictionalTestFixture => fictional_test_profile(),
        };
        disclose_from_profile(&profile, request, policy, authorization)
    }

    fn load(&self, key: &ProfileCipherKey) -> Result<ProtectedProfile, ProfileError> {
        if !self.path.exists() {
            return Err(ProfileError::ProfileMissing);
        }
        let envelope = self.read_envelope()?;
        validate_envelope_metadata(&envelope)?;
        let nonce = BASE64
            .decode(envelope.nonce)
            .map_err(|_| ProfileError::InvalidStoredProfile)?;
        if nonce.len() != 12 {
            return Err(ProfileError::InvalidStoredProfile);
        }
        let ciphertext = BASE64
            .decode(envelope.ciphertext)
            .map_err(|_| ProfileError::InvalidStoredProfile)?;
        let cipher = Aes256Gcm::new_from_slice(&key.0).map_err(|_| ProfileError::Encryption)?;
        let aad = envelope_aad(envelope.revision, &envelope.field_classes)?;
        let mut plaintext = cipher
            .decrypt(
                &Nonce::try_from(&nonce[..]).map_err(|_| ProfileError::InvalidStoredProfile)?,
                Payload {
                    msg: &ciphertext,
                    aad: &aad,
                },
            )
            .map_err(|_| ProfileError::Encryption)?;
        let profile = serde_json::from_slice::<ProtectedProfile>(&plaintext)
            .map_err(|_| ProfileError::InvalidStoredProfile)?;
        plaintext.zeroize();
        profile.validate()?;
        if profile.revision != envelope.revision
            || profile.available_classes() != envelope.field_classes
        {
            return Err(ProfileError::InvalidStoredProfile);
        }
        Ok(profile)
    }

    fn read_envelope(&self) -> Result<EncryptedEnvelope, ProfileError> {
        let encoded = burin_tui_durable_file::read(&self.path).map_err(storage_error)?;
        serde_json::from_slice(&encoded).map_err(|_| ProfileError::InvalidStoredProfile)
    }
}

fn validate_envelope_metadata(envelope: &EncryptedEnvelope) -> Result<(), ProfileError> {
    if envelope.schema != ENVELOPE_SCHEMA
        || envelope.algorithm != ENVELOPE_ALGORITHM
        || envelope.revision == 0
    {
        return Err(ProfileError::InvalidStoredProfile);
    }
    if crate::canonical_field_classes(envelope.field_classes.iter().copied())
        != envelope.field_classes
    {
        return Err(ProfileError::InvalidStoredProfile);
    }
    Ok(())
}

fn envelope_aad(
    revision: u64,
    field_classes: &[ProtectedFieldClass],
) -> Result<Vec<u8>, ProfileError> {
    // AAD is a cross-language cryptographic contract. Use a sorted map
    // explicitly so serde_json's optional preserve_order feature cannot alter
    // authenticated bytes when the workspace dependency graph changes.
    let aad = BTreeMap::from([
        ("algorithm", serde_json::json!(ENVELOPE_ALGORITHM)),
        ("field_classes", serde_json::json!(field_classes)),
        ("revision", serde_json::json!(revision)),
        ("schema", serde_json::json!(ENVELOPE_SCHEMA)),
    ]);
    serde_json::to_vec(&aad).map_err(|_| ProfileError::Encryption)
}

fn fictional_test_profile() -> ProtectedProfile {
    serde_json::from_value(serde_json::json!({
        "schema": crate::PROFILE_SCHEMA,
        "revision": 1,
        "legal_identity": {
            "given_name": "Test",
            "family_name": "Traveler",
            "title": "ms",
            "gender": "f"
        },
        "birth_date": "1990-01-01",
        "contact_details": {"email": "traveler@example.invalid", "phone": "+12025550100"},
        "accessibility_needs": [],
        "loyalty_accounts": [],
        "travel_documents": [{
            "document_type": "passport",
            "issuing_country": "US",
            "number": "TEST000000",
            "expiry_date": "2099-01-01",
            "nationality": "US"
        }]
    }))
    .expect("the built-in fictional profile is valid")
}

fn storage_error(error: std::io::Error) -> ProfileError {
    ProfileError::Storage(error.kind().to_string())
}
