//! Human-controlled protected-profile management.
//!
//! The model-callable host can inspect availability and perform an already
//! authorized, purpose-bound disclosure. Import, plaintext export, and deletion
//! remain explicit user commands here.

use std::path::{Path, PathBuf};

use burin_tui_host::ProtectedProfileManager;
use burin_tui_protected_profile::{ProtectedFieldClass, ProtectedProfile};

const USAGE: &str =
    "Usage: /personal-details [status | import <path> [--confirm] | export <path> | delete --confirm]";

pub(super) fn run(args: &[String]) -> Result<String, String> {
    let root = burin_tui_util::paths::burin_home().ok_or_else(|| {
        burin_tui_util::localization::translate("Could not resolve the Burin data directory.")
            .to_string()
    })?;
    let manager = ProtectedProfileManager::new(root.join("protected-profile.json.enc"), None)
        .map_err(user_error)?;
    match args.first().map(String::as_str).unwrap_or("status") {
        "status" if args.len() == 1 => render_status(&manager),
        "import" => import_profile(&manager, &args[1..]),
        "export" if args.len() == 2 => export_profile(&manager, Path::new(&args[1])),
        "delete" if args == ["delete", "--confirm"] => delete_profile(&manager),
        _ => Err(burin_tui_util::localization::translate(USAGE).to_string()),
    }
}

fn render_status(manager: &ProtectedProfileManager) -> Result<String, String> {
    let status = manager.status().map_err(user_error)?;
    if !status.exists {
        return Ok(burin_tui_util::localization::translate("No protected personal details are stored. Use /personal-details import <path> to review a validated profile before saving it.").to_string());
    }
    Ok(burin_tui_util::localized_format!(
        "Protected profile revision {} is encrypted locally. Available details: {}.",
        status.revision.unwrap_or_default(),
        class_labels(&status.available_classes)
    ))
}

fn import_profile(manager: &ProtectedProfileManager, args: &[String]) -> Result<String, String> {
    let (path, confirmed) = match args {
        [path] => (PathBuf::from(path), false),
        [path, confirm] if confirm == "--confirm" => (PathBuf::from(path), true),
        _ => return Err(burin_tui_util::localization::translate(USAGE).to_string()),
    };
    let encoded = std::fs::read(&path).map_err(|error| {
        burin_tui_util::localized_format!("Could not read the profile import: {}.", error.kind())
    })?;
    let profile = serde_json::from_slice::<ProtectedProfile>(&encoded).map_err(|_| {
        burin_tui_util::localization::translate(
            "The profile import is invalid. No details were saved.",
        )
        .to_string()
    })?;
    profile.validate().map_err(user_error)?;
    let classes = profile.available_classes();
    if !confirmed {
        return Ok(burin_tui_util::localized_format!("Ready to import these detail classes: {}. No values were saved. Review the source file, then run /personal-details import {} --confirm.",
            class_labels(&classes),
            path.display()));
    }
    manager.save(&profile).map_err(user_error)?;
    Ok(burin_tui_util::localized_format!("Protected profile saved with these detail classes: {}. The encrypted profile is available immediately.",
        class_labels(&classes)))
}

fn export_profile(manager: &ProtectedProfileManager, target: &Path) -> Result<String, String> {
    manager.export_to(target).map_err(user_error)?;
    Ok(burin_tui_util::localized_format!("Plaintext profile exported to {} with private file permissions. Keep it secure and delete it when finished.",
        target.display()))
}

fn delete_profile(manager: &ProtectedProfileManager) -> Result<String, String> {
    if manager.delete().map_err(user_error)? {
        Ok(burin_tui_util::localization::translate(
            "Protected profile and its local encryption key were deleted.",
        )
        .to_string())
    } else {
        Ok(burin_tui_util::localization::translate("No protected profile was stored.").to_string())
    }
}

fn class_labels(classes: &[ProtectedFieldClass]) -> String {
    classes
        .iter()
        .map(|class| match class {
            ProtectedFieldClass::LegalIdentity => {
                burin_tui_util::localization::translate("legal identity")
            }
            ProtectedFieldClass::BirthDate => burin_tui_util::localization::translate("birth date"),
            ProtectedFieldClass::ContactDetails => {
                burin_tui_util::localization::translate("contact details")
            }
            ProtectedFieldClass::AccessibilityNeeds => {
                burin_tui_util::localization::translate("accessibility needs")
            }
            ProtectedFieldClass::LoyaltyAccounts => {
                burin_tui_util::localization::translate("loyalty accounts")
            }
            ProtectedFieldClass::TravelDocuments => {
                burin_tui_util::localization::translate("travel documents")
            }
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn user_error(error: impl std::fmt::Display) -> String {
    burin_tui_util::localized_format!("Protected profile operation failed: {error}", error = error)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn class_projection_never_contains_values() {
        assert_eq!(
            class_labels(&[
                ProtectedFieldClass::LegalIdentity,
                ProtectedFieldClass::TravelDocuments,
            ]),
            "legal identity, travel documents"
        );
    }
}
