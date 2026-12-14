//! Unit tests for the Settings overlay pane.
//!
//! A sibling file rather than an inline `mod tests`: `settings.rs` is the
//! overlay's data model for every user-facing preference and it reached the
//! crate's 1500-line file cap. The module is declared from `settings.rs` with
//! `#[path]`, so `super::*` still resolves exactly as it did inline.

use super::*;
use std::collections::BTreeSet;

fn pane() -> SettingsPane {
    SettingsPane::default()
}

/// Collect the dotted, `camelCase` leaf-key paths of a serialized config
/// (e.g. `events.turnComplete`, `guardModel`).
fn leaf_keys(value: &serde_json::Value, prefix: &str, out: &mut BTreeSet<String>) {
    match value {
        serde_json::Value::Object(map) => {
            for (key, child) in map {
                let path = if prefix.is_empty() {
                    key.clone()
                } else {
                    format!("{prefix}.{key}")
                };
                leaf_keys(child, &path, out);
            }
        }
        _ => {
            out.insert(prefix.to_string());
        }
    }
}

/// The `config_key()`s of every rendered row that persists into `surface`.
fn overlay_keys(surface: SettingsSurface) -> BTreeSet<String> {
    SettingsPane {
        privacy: Some(PrivacyProfile::default()),
        ..SettingsPane::default()
    }
    .sections()
    .into_iter()
    .flat_map(|group| group.rows)
    .filter(|row| row.id.surface() == surface)
    .filter_map(|row| row.id.config_key().map(str::to_string))
    .collect()
}

/// Drift guard: every leaf key of the two persisted config documents
/// (`notifications.*` and `tui.session.*`) must be represented by a Settings
/// overlay row. Fully-populate each config (all `Option`s `Some`, so nothing
/// is `skip_serializing_if`-dropped), serialize it, and compare the serde
/// key set against the rows' `config_key()`s. A new config field with no row
/// — the "not editable from the TUI" complaint — fails here by name.
#[test]
fn overlay_covers_every_persisted_field() {
    // Notifications: no Option fields, but populate for intent.
    let mut notifications = NotificationConfig {
        enabled: true,
        only_when_unfocused: true,
        min_turn_seconds: 30,
        ..NotificationConfig::default()
    };
    notifications.events.turn_complete = true;
    notifications.events.needs_input = true;
    notifications.events.failed = true;
    notifications.channels.desktop = true;
    notifications.channels.sound = true;
    notifications.channels.bell = true;
    notifications.summary.enabled = true;
    notifications.summary.model = "auto".to_string();

    // Session: every Option must be Some so serde emits the key.
    let session = SessionConfig {
        conversation_language: Some("fr".to_string()),
        security_mode: Some("strict".to_string()),
        guard_model: Some("guard".to_string()),
        git_checkpoint: Some(true),
        mid_turn_delivery: Some(MidTurnDeliverySetting::Known(MidTurnDelivery::Queue)),
        sandbox_profile: Some(SandboxProfileSetting::Text("worktree".to_string())),
        approval_rung: Some(serde_json::Value::String("auto-review".to_string())),
    };

    for (label, value, surface) in [
        (
            "privacy",
            serde_json::to_value(PrivacyProfile::default()).unwrap(),
            SettingsSurface::Privacy,
        ),
        (
            "notifications",
            serde_json::to_value(&notifications).unwrap(),
            SettingsSurface::Notifications,
        ),
        (
            "tui.session",
            serde_json::to_value(&session).unwrap(),
            SettingsSurface::Session,
        ),
        (
            "sessionTitles",
            serde_json::to_value(SessionTitleConfig {
                mode: SessionTitleMode::Smart,
                model: "auto".to_string(),
            })
            .unwrap(),
            SettingsSurface::SessionTitles,
        ),
    ] {
        let mut serialized = BTreeSet::new();
        leaf_keys(&value, "", &mut serialized);
        for managed in burin_tui_util::config_schema::registry_managed_paths(label) {
            let prefix = format!("{label}.");
            serialized.remove(
                managed
                    .strip_prefix(&prefix)
                    .expect("managed path belongs to block"),
            );
        }
        let rows = overlay_keys(surface);

        let missing: Vec<_> = serialized.difference(&rows).cloned().collect();
        assert!(
            missing.is_empty(),
            "{label}: persisted config field(s) {missing:?} have no Settings overlay row \
             (add a row + SettingsFieldId::config_key mapping, or expose them another way)"
        );
        let stale: Vec<_> = rows.difference(&serialized).cloned().collect();
        assert!(
            stale.is_empty(),
            "{label}: Settings overlay row(s) point at config key(s) {stale:?} that no \
             longer exist in the serialized config (fix or remove the config_key mapping)"
        );
    }
}

#[test]
fn every_settings_section_is_named_and_populated() {
    let pane = pane();
    let sections = pane.sections();

    // `SettingsPane::sections` is the owning registration seam. Assert the
    // structural product contract here instead of duplicating its section
    // names in a second list that must be manually re-blessed.
    for section in &sections {
        assert!(
            !section.title.trim().is_empty(),
            "section {:?} has no user-facing heading",
            section.section
        );
        assert!(
            !section.rows.is_empty(),
            "section {:?} renders as a heading with no rows",
            section.section
        );
    }
    assert_eq!(
        pane.row_count(),
        sections.iter().map(|s| s.rows.len()).sum::<usize>(),
        "row_count must agree with the rows the sections actually render"
    );
}

#[test]
fn focus_section_moves_cursor_to_first_row_of_section() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Guard);
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::SecurityMode));
    pane.focus_section(SettingsSection::Notifications);
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::NotifEnabled));
}

#[test]
fn adjust_toggles_notification_bool() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Notifications);
    assert!(!pane.notifications.enabled);
    assert_eq!(pane.adjust(1), Some(SettingsSurface::Notifications));
    assert!(pane.notifications.enabled);
    assert_eq!(pane.adjust(-1), Some(SettingsSurface::Notifications));
    assert!(!pane.notifications.enabled);
}

#[test]
fn adjust_steps_min_turn_seconds() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Notifications);
    pane.move_cursor(8); // Min turn seconds
    assert_eq!(
        pane.focused_id(),
        Some(SettingsFieldId::NotifMinTurnSeconds)
    );
    pane.adjust(1);
    pane.adjust(1);
    assert_eq!(pane.notifications.min_turn_seconds, 10);
    // Never underflows below zero.
    for _ in 0..5 {
        pane.adjust(-1);
    }
    assert_eq!(pane.notifications.min_turn_seconds, 0);
}

#[test]
fn cycle_language_wraps_and_clears_to_default() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Session);
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::Language));
    assert_eq!(pane.session.conversation_language, None);
    pane.adjust(1);
    assert_eq!(pane.session.conversation_language.as_deref(), Some("fr"));
    // Cycling back past the start returns to default English (None).
    pane.adjust(-1);
    assert_eq!(pane.session.conversation_language, None);
}

/// Cycling the row walks the unset value and then every product profile in
/// registry order, returning to unset.
///
/// This replaces a test that asserted the cycle held exactly the default and
/// `unrestricted`. That assertion was the defect written down: it passed while
/// `review` had a registry row, a generated resolver and a mode default, and no
/// way to be selected.
#[test]
fn sandbox_profile_cycles_through_the_unset_value_and_every_profile() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Session);
    pane.move_cursor(3);
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::SandboxProfile));
    assert_eq!(pane.session.sandbox_profile, None);

    for choice in SandboxProfileChoice::ALL {
        assert_eq!(pane.adjust(1), Some(SettingsSurface::Session));
        assert_eq!(
            pane.session
                .sandbox_profile
                .as_ref()
                .and_then(SandboxProfileSetting::text),
            Some(choice.as_str()),
            "the cycle must visit the profiles in registry order"
        );
    }
    assert_eq!(pane.adjust(1), Some(SettingsSurface::Session));
    assert_eq!(
        pane.session.sandbox_profile, None,
        "one more step returns to the unset value"
    );
}

/// An explicit default must not render identically to the unset value, or two
/// adjacent cycle positions look like a row that ignored the keypress. The two
/// also differ in effect: a pinned value overrides a mode's own default.
#[test]
fn a_pinned_default_reads_differently_from_an_absent_setting() {
    let pinned = sandbox_profile_label(Some(&SandboxProfileSetting::Text("worktree".to_string())));
    let absent = sandbox_profile_label(None);
    assert_ne!(
        pinned, absent,
        "both say worktree; they must not say only that"
    );
    assert!(pinned.contains("pinned"), "{pinned:?}");
    assert!(absent.contains("default"), "{absent:?}");
}

#[test]
fn invalid_sandbox_profile_is_shown_as_an_error_not_the_default() {
    assert_eq!(
        sandbox_profile_label(Some(&SandboxProfileSetting::Unknown(
            serde_json::Value::Null
        ))),
        "invalid sandbox profile null (choose worktree, review or unrestricted)"
    );
    assert_eq!(
        sandbox_profile_label(Some(&SandboxProfileSetting::Text("  ".to_string()))),
        "invalid sandbox profile string (choose worktree, review or unrestricted)"
    );
}

#[test]
fn cycle_security_mode() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Guard);
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::SecurityMode));
    pane.adjust(1);
    assert_eq!(pane.session.security_mode.as_deref(), Some("spotlight"));
}

#[test]
fn text_edit_commits_guard_model() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Guard);
    pane.move_cursor(1); // Guard model
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::GuardModel));
    pane.begin_edit();
    assert!(pane.is_editing());
    for c in "my-model".chars() {
        pane.edit_char(c);
    }
    pane.edit_backspace();
    assert_eq!(pane.commit_edit(), Some(SettingsSurface::Session));
    assert_eq!(pane.session.guard_model.as_deref(), Some("my-mode"));
    assert!(!pane.is_editing());
}

#[test]
fn empty_guard_model_edit_clears_to_default() {
    let mut pane = pane();
    pane.session.guard_model = Some("something".to_string());
    pane.focus_section(SettingsSection::Guard);
    pane.move_cursor(1);
    pane.begin_edit();
    // Erase everything.
    while pane.edit_buffer().is_some_and(|b| !b.is_empty()) {
        pane.edit_backspace();
    }
    assert_eq!(pane.commit_edit(), Some(SettingsSurface::Session));
    assert_eq!(pane.session.guard_model, None);
}

#[test]
fn runtime_and_action_fields_do_not_adjust_config() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Agent);
    // Mode is runtime — pane refuses to mutate config for it.
    assert_eq!(pane.focused_id(), Some(SettingsFieldId::Mode));
    assert_eq!(pane.adjust(1), None);
    pane.move_cursor(1); // Model (action)
    assert_eq!(pane.adjust(1), None);
}

#[test]
fn move_cursor_clamps_and_cancels_edit() {
    let mut pane = pane();
    pane.focus_section(SettingsSection::Guard);
    pane.move_cursor(1);
    pane.begin_edit();
    assert!(pane.is_editing());
    pane.move_cursor(1);
    assert!(!pane.is_editing(), "moving cancels an in-progress edit");
    pane.move_cursor(1000);
    assert_eq!(pane.cursor(), pane.row_count() - 1);
    pane.move_cursor(-1000);
    assert_eq!(pane.cursor(), 0);
}

/// THE FALSIFIER for bc#8381. Every product profile the registry defines
/// must be reachable by cycling the Settings row. Before this, the cycle was
/// a hand-written `["", "unrestricted"]` and `review` could not be selected
/// from the one surface whose job is selecting a profile.
///
/// Asserted against `SandboxProfileChoice::ALL` rather than against a list
/// written here, or the test would be the same hand-maintained list a second
/// time and would pass while the defect stood.
#[test]
fn cycling_the_sandbox_row_reaches_every_profile_the_registry_defines() {
    let mut pane = pane();
    let mut seen: BTreeSet<String> = BTreeSet::new();
    // One full lap plus one, so the starting position cannot hide a value.
    for _ in 0..=SandboxProfileChoice::ALL.len() + 1 {
        pane.session.sandbox_profile = cycle_optional(
            pane.session
                .sandbox_profile
                .as_ref()
                .and_then(SandboxProfileSetting::text),
            &sandbox_profile_cycle(),
            1,
        )
        .map(SandboxProfileSetting::Text);
        if let Some(value) = pane
            .session
            .sandbox_profile
            .as_ref()
            .and_then(SandboxProfileSetting::text)
        {
            seen.insert(value.to_string());
        }
    }
    for choice in SandboxProfileChoice::ALL {
        assert!(
            seen.contains(choice.as_str()),
            "cycling never reached `{}`; reached {seen:?}",
            choice.as_str()
        );
    }
}

/// The unset value stays in the cycle. It is not the same as `worktree`
/// spelled out: absence means the product default applies, which is what a
/// mode default needs in order to win.
#[test]
fn the_sandbox_cycle_keeps_its_unset_value() {
    assert_eq!(
        sandbox_profile_cycle().first().copied(),
        Some(""),
        "the first cycle position must be the unset value"
    );
    assert_eq!(
        sandbox_profile_cycle().len(),
        SandboxProfileChoice::ALL.len() + 1,
        "the cycle is every product profile plus the unset value and nothing else"
    );
}

/// A profile the registry defines must not render as an error. This is the
/// half of bc#8381 that a reachability test alone would miss: `review` could
/// be persisted by hand, and the row called it an invalid string.
#[test]
fn every_registry_profile_renders_as_itself_and_not_as_invalid() {
    for choice in SandboxProfileChoice::ALL {
        let label = sandbox_profile_label(Some(&SandboxProfileSetting::Text(
            choice.as_str().to_string(),
        )));
        assert!(
            !label.contains("invalid"),
            "`{}` rendered as {label:?}",
            choice.as_str()
        );
        assert!(
            label.starts_with(choice.as_str()),
            "the label must name the profile it describes: {label:?}"
        );
    }
}

/// DIRECTION CONTROL. Opening the accepted set must not accept everything: a
/// value no profile parses still has to read as invalid, and the refusal has
/// to name the choices that do work.
#[test]
fn an_unparseable_profile_is_still_refused_and_names_the_choices() {
    let label = sandbox_profile_label(Some(&SandboxProfileSetting::Text("unconfined".to_string())));
    assert!(label.contains("invalid"), "{label:?}");
    for choice in SandboxProfileChoice::ALL {
        assert!(
            label.contains(choice.as_str()),
            "the refusal must offer `{}`: {label:?}",
            choice.as_str()
        );
    }
    assert!(
        sandbox_profile_label(None).starts_with("worktree"),
        "an absent setting is still the confined default"
    );
}
