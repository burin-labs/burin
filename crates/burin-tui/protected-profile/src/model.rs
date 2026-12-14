use std::collections::HashSet;
use std::fmt;

pub use burin_tui_protocol::HarnExternalActionProtectedFieldClass as ProtectedFieldClass;
use serde::{Deserialize, Serialize};

macro_rules! redacted_debug {
    ($type:ty) => {
        impl fmt::Debug for $type {
            fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str(concat!(stringify!($type), "([REDACTED])"))
            }
        }
    };
}

pub const PROFILE_SCHEMA: &str = "burin.protected_profile.v1";
pub const DISCLOSURE_SCHEMA: &str = "burin.protected_profile_disclosure.v1";

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LegalIdentity {
    pub given_name: String,
    pub family_name: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub middle_names: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gender: Option<PassengerGender>,
}

redacted_debug!(LegalIdentity);

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum PassengerGender {
    M,
    F,
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ContactDetails {
    pub email: String,
    pub phone: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address: Option<PostalAddress>,
}

redacted_debug!(ContactDetails);

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct PostalAddress {
    pub line1: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line2: Option<String>,
    pub city: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    pub postal_code: String,
    pub country_code: String,
}

redacted_debug!(PostalAddress);

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AccessibilityNeed {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<String>,
}

redacted_debug!(AccessibilityNeed);

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LoyaltyAccount {
    pub program: String,
    pub member_number: String,
}

redacted_debug!(LoyaltyAccount);

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct TravelDocument {
    pub document_type: TravelDocumentType,
    pub issuing_country: String,
    pub number: String,
    pub expiry_date: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nationality: Option<String>,
}

redacted_debug!(TravelDocument);

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TravelDocumentType {
    Passport,
    NationalIdentityCard,
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProtectedProfile {
    pub schema: String,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legal_identity: Option<LegalIdentity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub birth_date: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact_details: Option<ContactDetails>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub accessibility_needs: Vec<AccessibilityNeed>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub loyalty_accounts: Vec<LoyaltyAccount>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub travel_documents: Vec<TravelDocument>,
}

redacted_debug!(ProtectedProfile);

impl Default for ProtectedProfile {
    fn default() -> Self {
        Self {
            schema: PROFILE_SCHEMA.to_string(),
            revision: 1,
            legal_identity: None,
            birth_date: None,
            contact_details: None,
            accessibility_needs: Vec::new(),
            loyalty_accounts: Vec::new(),
            travel_documents: Vec::new(),
        }
    }
}

impl ProtectedProfile {
    pub fn validate(&self) -> Result<(), ProfileError> {
        if self.schema != PROFILE_SCHEMA {
            return Err(ProfileError::InvalidProfile("unsupported profile schema"));
        }
        if self.revision == 0 {
            return Err(ProfileError::InvalidProfile("revision must be positive"));
        }
        if let Some(identity) = &self.legal_identity {
            validate_text(&identity.given_name, "given name", 200)?;
            validate_text(&identity.family_name, "family name", 200)?;
            for middle in &identity.middle_names {
                validate_text(middle, "middle name", 200)?;
            }
            if let Some(title) = &identity.title {
                validate_text(title, "title", 40)?;
            }
        }
        if let Some(date) = &self.birth_date {
            validate_date(date, "birth date")?;
        }
        if let Some(contact) = &self.contact_details {
            validate_email(&contact.email)?;
            validate_text(&contact.phone, "phone", 80)?;
            if let Some(address) = &contact.address {
                validate_text(&address.line1, "address line", 300)?;
                if let Some(line2) = &address.line2 {
                    validate_text(line2, "address line", 300)?;
                }
                validate_text(&address.city, "city", 200)?;
                if let Some(region) = &address.region {
                    validate_text(region, "region", 200)?;
                }
                validate_text(&address.postal_code, "postal code", 40)?;
                validate_country(&address.country_code, "address country")?;
            }
        }
        for need in &self.accessibility_needs {
            validate_identifier(&need.kind, "accessibility need")?;
            if let Some(details) = &need.details {
                validate_text(details, "accessibility details", 1_000)?;
            }
        }
        for account in &self.loyalty_accounts {
            validate_text(&account.program, "loyalty program", 200)?;
            validate_text(&account.member_number, "loyalty member number", 200)?;
        }
        for document in &self.travel_documents {
            validate_country(&document.issuing_country, "issuing country")?;
            validate_text(&document.number, "travel document number", 200)?;
            validate_date(&document.expiry_date, "travel document expiry")?;
            if let Some(nationality) = &document.nationality {
                validate_country(nationality, "nationality")?;
            }
        }
        Ok(())
    }

    pub fn available_classes(&self) -> Vec<ProtectedFieldClass> {
        let mut classes = Vec::new();
        if self.legal_identity.is_some() {
            classes.push(ProtectedFieldClass::LegalIdentity);
        }
        if self.birth_date.is_some() {
            classes.push(ProtectedFieldClass::BirthDate);
        }
        if self.contact_details.is_some() {
            classes.push(ProtectedFieldClass::ContactDetails);
        }
        if !self.accessibility_needs.is_empty() {
            classes.push(ProtectedFieldClass::AccessibilityNeeds);
        }
        if !self.loyalty_accounts.is_empty() {
            classes.push(ProtectedFieldClass::LoyaltyAccounts);
        }
        if !self.travel_documents.is_empty() {
            classes.push(ProtectedFieldClass::TravelDocuments);
        }
        classes
    }

    fn subset(&self, classes: &HashSet<ProtectedFieldClass>) -> ProfileDisclosureValues {
        ProfileDisclosureValues {
            legal_identity: classes
                .contains(&ProtectedFieldClass::LegalIdentity)
                .then(|| self.legal_identity.clone())
                .flatten(),
            birth_date: classes
                .contains(&ProtectedFieldClass::BirthDate)
                .then(|| self.birth_date.clone())
                .flatten(),
            contact_details: classes
                .contains(&ProtectedFieldClass::ContactDetails)
                .then(|| self.contact_details.clone())
                .flatten(),
            accessibility_needs: if classes.contains(&ProtectedFieldClass::AccessibilityNeeds) {
                self.accessibility_needs.clone()
            } else {
                Vec::new()
            },
            loyalty_accounts: if classes.contains(&ProtectedFieldClass::LoyaltyAccounts) {
                self.loyalty_accounts.clone()
            } else {
                Vec::new()
            },
            travel_documents: if classes.contains(&ProtectedFieldClass::TravelDocuments) {
                self.travel_documents.clone()
            } else {
                Vec::new()
            },
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ExternalActionEnvironment {
    Mock,
    Test,
    Live,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DisclosureSource {
    UserProfile,
    FictionalTestFixture,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DisclosureAuthorizationMethod {
    Manual,
    Policy,
    AdversarialAuto,
    ManagedPolicy,
    TestFixture,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthenticationAssurance {
    None,
    Session,
    OsReauthenticated,
    Managed,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DisclosureRequest {
    pub intent_fingerprint: String,
    pub provider: String,
    pub operation: String,
    pub environment: ExternalActionEnvironment,
    pub recipient: String,
    pub purpose: String,
    pub field_classes: Vec<ProtectedFieldClass>,
    pub source: DisclosureSource,
    #[serde(default)]
    pub require_reauthentication: bool,
}

impl DisclosureRequest {
    pub fn validate(&self) -> Result<HashSet<ProtectedFieldClass>, ProfileError> {
        validate_fingerprint(&self.intent_fingerprint)?;
        validate_identifier(&self.provider, "provider")?;
        validate_operation(&self.operation)?;
        validate_text(&self.recipient, "recipient", 300)?;
        validate_text(&self.purpose, "purpose", 500)?;
        if self.field_classes.is_empty() {
            return Err(ProfileError::InvalidRequest(
                "at least one protected field class is required",
            ));
        }
        let classes = self.field_classes.iter().copied().collect::<HashSet<_>>();
        if classes.len() != self.field_classes.len() {
            return Err(ProfileError::InvalidRequest(
                "protected field classes must not repeat",
            ));
        }
        if self.environment == ExternalActionEnvironment::Live
            && self.source == DisclosureSource::FictionalTestFixture
        {
            return Err(ProfileError::FixtureForLiveAction);
        }
        Ok(classes)
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct DisclosurePolicy {
    pub require_reauthentication: bool,
    pub forbid_automatic_disclosure: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DisclosureAuthorization {
    pub method: DisclosureAuthorizationMethod,
    pub assurance: AuthenticationAssurance,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DisclosureMetadata {
    pub schema: String,
    pub intent_fingerprint: String,
    pub provider: String,
    pub operation: String,
    pub recipient: String,
    pub purpose: String,
    pub field_classes: Vec<ProtectedFieldClass>,
    pub source: DisclosureSource,
    pub authentication_assurance: AuthenticationAssurance,
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProfileDisclosureValues {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legal_identity: Option<LegalIdentity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub birth_date: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contact_details: Option<ContactDetails>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub accessibility_needs: Vec<AccessibilityNeed>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub loyalty_accounts: Vec<LoyaltyAccount>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub travel_documents: Vec<TravelDocument>,
}

redacted_debug!(ProfileDisclosureValues);

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProtectedProfileDisclosure {
    pub metadata: DisclosureMetadata,
    #[serde(rename = "protected_values")]
    pub values: ProfileDisclosureValues,
}

redacted_debug!(ProtectedProfileDisclosure);

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProtectedProfileStatus {
    pub schema: &'static str,
    pub exists: bool,
    pub revision: Option<u64>,
    pub available_classes: Vec<ProtectedFieldClass>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ProfileError {
    InvalidProfile(&'static str),
    InvalidRequest(&'static str),
    InvalidStoredProfile,
    ProfileMissing,
    MissingFields(Vec<ProtectedFieldClass>),
    FixtureForLiveAction,
    AutomaticDisclosureForbidden,
    ReauthenticationRequired,
    ReauthenticationUnavailable,
    Storage(String),
    Encryption,
}

pub fn canonical_field_classes(
    values: impl IntoIterator<Item = ProtectedFieldClass>,
) -> Vec<ProtectedFieldClass> {
    let present = values.into_iter().collect::<HashSet<_>>();
    ProtectedFieldClass::ALL
        .iter()
        .copied()
        .filter(|class| present.contains(class))
        .collect()
}

impl fmt::Display for ProfileError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidProfile(message) | Self::InvalidRequest(message) => {
                write!(formatter, "{message}")
            }
            Self::InvalidStoredProfile => write!(formatter, "The protected profile is invalid."),
            Self::ProfileMissing => {
                write!(formatter, "Add a protected profile before this action.")
            }
            Self::MissingFields(classes) => write!(
                formatter,
                "Add the missing protected profile fields before this action: {}.",
                classes
                    .iter()
                    .map(|class| class.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
            Self::FixtureForLiveAction => {
                write!(
                    formatter,
                    "A fictional test profile cannot be used for a live action."
                )
            }
            Self::AutomaticDisclosureForbidden => write!(
                formatter,
                "Your managed policy requires you to approve this personal-data disclosure."
            ),
            Self::ReauthenticationRequired => write!(
                formatter,
                "Confirm this personal-data disclosure with your device authentication."
            ),
            Self::ReauthenticationUnavailable => write!(
                formatter,
                "Device authentication is unavailable, so personal data was not disclosed."
            ),
            Self::Storage(_) => write!(formatter, "The protected profile could not be accessed."),
            Self::Encryption => write!(formatter, "The protected profile could not be decrypted."),
        }
    }
}

impl std::error::Error for ProfileError {}

pub(crate) fn disclose_from_profile(
    profile: &ProtectedProfile,
    request: &DisclosureRequest,
    policy: DisclosurePolicy,
    authorization: DisclosureAuthorization,
) -> Result<ProtectedProfileDisclosure, ProfileError> {
    profile.validate()?;
    let classes = request.validate()?;
    if policy.forbid_automatic_disclosure
        && authorization.method != DisclosureAuthorizationMethod::Manual
    {
        return Err(ProfileError::AutomaticDisclosureForbidden);
    }
    if (policy.require_reauthentication || request.require_reauthentication)
        && !matches!(
            authorization.assurance,
            AuthenticationAssurance::OsReauthenticated | AuthenticationAssurance::Managed
        )
    {
        return Err(ProfileError::ReauthenticationRequired);
    }
    let available = profile
        .available_classes()
        .into_iter()
        .collect::<HashSet<_>>();
    let missing = canonical_field_classes(classes.difference(&available).copied());
    if !missing.is_empty() {
        return Err(ProfileError::MissingFields(missing));
    }
    Ok(ProtectedProfileDisclosure {
        metadata: DisclosureMetadata {
            schema: DISCLOSURE_SCHEMA.to_string(),
            intent_fingerprint: request.intent_fingerprint.clone(),
            provider: request.provider.clone(),
            operation: request.operation.clone(),
            recipient: request.recipient.clone(),
            purpose: request.purpose.clone(),
            field_classes: canonical_field_classes(classes.iter().copied()),
            source: request.source,
            authentication_assurance: authorization.assurance,
        },
        values: profile.subset(&classes),
    })
}

fn validate_text(value: &str, field: &'static str, max: usize) -> Result<(), ProfileError> {
    let trimmed = value.trim();
    if trimmed.is_empty() || trimmed.chars().count() > max || trimmed.chars().any(char::is_control)
    {
        return Err(ProfileError::InvalidProfile(field));
    }
    Ok(())
}

fn validate_email(value: &str) -> Result<(), ProfileError> {
    validate_text(value, "email", 320)?;
    let mut pieces = value.split('@');
    let local = pieces.next().unwrap_or_default();
    let domain = pieces.next().unwrap_or_default();
    if pieces.next().is_some() || local.is_empty() || !domain.contains('.') || domain.ends_with('.')
    {
        return Err(ProfileError::InvalidProfile("email"));
    }
    Ok(())
}

fn validate_country(value: &str, field: &'static str) -> Result<(), ProfileError> {
    if value.len() != 2 || !value.bytes().all(|byte| byte.is_ascii_uppercase()) {
        return Err(ProfileError::InvalidProfile(field));
    }
    Ok(())
}

fn validate_identifier(value: &str, field: &'static str) -> Result<(), ProfileError> {
    if value.is_empty()
        || value.len() > 100
        || !value.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'.' | b'_' | b'-')
        })
    {
        return Err(ProfileError::InvalidRequest(field));
    }
    Ok(())
}

fn validate_operation(value: &str) -> Result<(), ProfileError> {
    if value.is_empty()
        || value.len() > 200
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
    {
        return Err(ProfileError::InvalidRequest("operation"));
    }
    Ok(())
}

fn validate_fingerprint(value: &str) -> Result<(), ProfileError> {
    let Some(hex) = value.strip_prefix("sha256:") else {
        return Err(ProfileError::InvalidRequest("intent fingerprint"));
    };
    if hex.len() != 64 || !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(ProfileError::InvalidRequest("intent fingerprint"));
    }
    Ok(())
}

fn validate_date(value: &str, field: &'static str) -> Result<(), ProfileError> {
    let bytes = value.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return Err(ProfileError::InvalidProfile(field));
    }
    let year = value[0..4].parse::<u32>().ok();
    let month = value[5..7].parse::<u32>().ok();
    let day = value[8..10].parse::<u32>().ok();
    let (Some(year), Some(month), Some(day)) = (year, month, day) else {
        return Err(ProfileError::InvalidProfile(field));
    };
    let leap = year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400));
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => 0,
    };
    if year < 1900 || day == 0 || day > max_day {
        return Err(ProfileError::InvalidProfile(field));
    }
    Ok(())
}
