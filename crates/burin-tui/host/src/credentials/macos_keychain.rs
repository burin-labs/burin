//! The macOS login Keychain backend: `com.burin` generic passwords.
//!
//! Split out of the parent module as its own file; it is the same module it has
//! always been, reached only on macOS.

use std::io;

use core_foundation::base::TCFType;
use core_foundation::string::{CFString, CFStringRef};
use security_framework::item::{ItemClass, ItemSearchOptions, Limit, SearchResult};
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password_options, PasswordOptions,
};
use security_framework_sys::access_control::kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;

const ERR_SEC_ITEM_NOT_FOUND: i32 = -25300;
const SERVICE: &str = "com.burin";

#[link(name = "Security", kind = "framework")]
extern "C" {
    /// `kSecAttrAccessible`: security-framework wraps the protection-class
    /// values but not the attribute key that carries them.
    static kSecAttrAccessible: CFStringRef;
}

pub(super) fn list() -> io::Result<Vec<String>> {
    let mut search = ItemSearchOptions::new();
    search
        .class(ItemClass::generic_password())
        .service(SERVICE)
        .limit(Limit::All)
        .load_attributes(true);

    let results = match search.search() {
        Ok(results) => results,
        Err(err) if err.code() == ERR_SEC_ITEM_NOT_FOUND => return Ok(Vec::new()),
        Err(err) => return Err(io::Error::other(format!("keychain list: {err}"))),
    };

    let mut accounts = Vec::with_capacity(results.len());
    for entry in results {
        if let SearchResult::Dict(_) = &entry {
            if let Some(attributes) = entry.simplify_dict() {
                if let Some(account) = attributes.get("acct") {
                    accounts.push(account.clone());
                }
            }
        }
    }
    accounts.sort();
    Ok(accounts)
}

pub(super) fn get(account: &str) -> io::Result<Option<String>> {
    match get_generic_password(SERVICE, account) {
        Ok(bytes) => String::from_utf8(bytes)
            .map(Some)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err)),
        Err(err) if err.code() == ERR_SEC_ITEM_NOT_FOUND => Ok(None),
        Err(err) => Err(io::Error::other(format!("keychain get: {err}"))),
    }
}

/// Delete-then-add, as Swift's `KeychainCredentialStore.saveValue` does, so an
/// item written before the protection class was pinned picks it up on its
/// next write instead of being updated in place without it.
pub(super) fn set(account: &str, value: &str) -> io::Result<()> {
    delete(account)?;
    set_generic_password_options(value.as_bytes(), add_options(account))
        .map_err(|err| io::Error::other(format!("keychain set: {err}")))
}

/// The attributes every `com.burin` item is written with. Swift's writer sends
/// the same set (`KeychainCredentialStore.saveValue`); `WRITE_ATTRIBUTES` is
/// the cross-surface contract both sides' tests assert against.
fn add_options(account: &str) -> PasswordOptions {
    let mut options = PasswordOptions::new_generic_password(SERVICE, account);
    // The only setter for an arbitrary attribute is the deprecated public
    // `query` field; `push_query` is crate-private.
    #[allow(deprecated)]
    options.query.push((
        unsafe { CFString::wrap_under_get_rule(kSecAttrAccessible) },
        unsafe { CFString::wrap_under_get_rule(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) }
            .into_CFType(),
    ));
    options
}

/// Attribute keys and values as Security.framework spells them on the wire
/// (`pdmn` = `kSecAttrAccessible`, `cku` = AfterFirstUnlockThisDeviceOnly).
/// Swift asserts the same pairs in `KeychainCredentialStoreTests`.
///
/// On the macOS file-based login keychain `pdmn` is accepted and ignored: the
/// item is stored without a protection class and stays backup-eligible, and
/// the readback carries no `pdmn`. The pin still matters because it is the
/// class both surfaces would inherit if the store ever moved to the
/// data-protection keychain, and because sending different attributes from two
/// writers is the drift #7612 exists to prevent.
#[cfg(test)]
pub(super) const WRITE_ATTRIBUTES: &[(&str, &str)] =
    &[("class", "genp"), ("svce", SERVICE), ("pdmn", "cku")];

#[cfg(test)]
pub(super) fn add_attribute_pairs(account: &str) -> Vec<(String, String)> {
    #[allow(deprecated)]
    add_options(account)
        .query
        .iter()
        .filter_map(|(key, value)| {
            value
                .downcast::<CFString>()
                .map(|string| (key.to_string(), string.to_string()))
        })
        .collect()
}

pub(super) fn delete(account: &str) -> io::Result<()> {
    match delete_generic_password(SERVICE, account) {
        Ok(()) => Ok(()),
        Err(err) if err.code() == ERR_SEC_ITEM_NOT_FOUND => Ok(()),
        Err(err) => Err(io::Error::other(format!("keychain delete: {err}"))),
    }
}
