//! Product wording and visibility remain Burin-owned; Harn projects the
//! selected catalog over the canonical parser's human-readable help.

use clap::Command;

pub(crate) fn project(command: Command) -> Command {
    match burin_tui_util::localization::locale().catalog() {
        Some(catalog) => harn_hostlib::localization::localize_command(command, catalog),
        None => command,
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use burin_feature_flags::LaunchSurface;
    use burin_tui_util::localization::Locale;
    use clap::CommandFactory;

    use crate::cli::Cli;

    fn source_messages() -> BTreeMap<String, String> {
        let mut source = harn_hostlib::localization::collect_help_messages(Cli::command());
        let surfaces = LaunchSurface::ALL;
        assert!(
            surfaces.len() <= 10,
            "bound metadata-profile census before expanding the launch registry"
        );
        // Visibility changes the attach explanation and session action list.
        // Census every supported profile from the typed registry so a mixed
        // feature profile cannot silently fall back to English.
        for mask in 0..(1usize << surfaces.len()) {
            let command = Cli::command_with_visibility(|surface| {
                surfaces
                    .iter()
                    .position(|candidate| *candidate == surface)
                    .is_some_and(|index| mask & (1 << index) != 0)
            });
            source.extend(harn_hostlib::localization::collect_help_messages(command));
        }
        source
    }

    #[test]
    fn every_headless_help_profile_has_complete_product_translations() {
        let source = source_messages();
        assert!(source.len() > 100, "must measure a populated parser");
        for locale in [
            Locale::Es,
            Locale::Fr,
            Locale::De,
            Locale::PtBr,
            Locale::It,
            Locale::Ja,
            Locale::Ko,
            Locale::ZhHans,
            Locale::Ru,
        ] {
            let catalog = locale.catalog().expect("translated product catalog");
            let missing: BTreeMap<_, _> = source
                .iter()
                .filter(|(key, _)| !catalog.contains_key(*key))
                .collect();
            assert!(
                missing.is_empty(),
                "{locale:?} missing live CLI help: {}",
                serde_json::to_string_pretty(&missing).unwrap()
            );
        }
    }

    #[test]
    fn translated_help_uses_harns_projection_without_changing_command_syntax() {
        for (locale, usage) in [
            (Locale::Fr, "Utilisation"),
            (Locale::Ja, "使い方"),
            (Locale::De, "Verwendung"),
            (Locale::Ru, "Использование"),
        ] {
            let mut command = harn_hostlib::localization::localize_command(
                Cli::release_command(),
                locale.catalog().unwrap(),
            );
            let text = command.render_long_help().to_string();
            assert!(text.contains(usage), "{locale:?}: {text}");
            assert!(text.contains("--print-json"));
            assert!(text.contains("--project"));
            assert!(text.contains("agent"));
            assert!(command
                .try_get_matches_from(["burin headless", "agent", "--help"])
                .is_err_and(|error| error.kind() == clap::error::ErrorKind::DisplayHelp));
        }
    }
}
