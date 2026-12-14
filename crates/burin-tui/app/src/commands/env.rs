//! `/env` — profiles, lifecycle, sync, and the shared doctor report.
//!
//! Split out of the former 2975-line `commands/mod.rs`; dispatch still
//! enters through [`super::AppCommandContext`].

use burin_tui_commands::CommandResult;
use burin_tui_util::{
    env_profile_commands, harn_driver, worktree_lifecycle, worktree_sync_manifest,
};
use serde_json::{Map, Value};

use crate::core::edit_file_in_place;

use super::*;

impl AppCommandContext<'_> {
    pub(super) fn env_action(&mut self, args: &[String]) -> CommandResult {
        match args.first().map(String::as_str) {
            Some("lifecycle") => self.env_lifecycle_action(&args[1..]).map(Some),
            Some("profile") => self.env_profile_notice(&args[1..]).map(Some),
            Some("commands") | Some("command") => self.env_commands_notice(&args[1..]).map(Some),
            Some("sync") => self.env_sync_action(&args[1..]).map(Some),
            _ => {
                let forwarded = harn_driver::env_pipeline_args(args);
                self.run_harn_pipeline_command("env", &forwarded, false, &Map::new())
            }
        }
    }

    pub(super) fn env_lifecycle_action(&mut self, args: &[String]) -> Result<String, String> {
        match args.first().map(String::as_str) {
            Some("edit") => self.env_lifecycle_edit_notice(&args[1..]),
            _ => worktree_lifecycle::run_worktree_lifecycle_command(
                std::path::Path::new(&self.app.project_root),
                args,
            ),
        }
    }

    pub(super) fn env_lifecycle_edit_notice(&mut self, args: &[String]) -> Result<String, String> {
        parse_env_editor_args(
            args,
            "/env lifecycle edit",
            burin_tui_util::localization::translate("Usage: /env lifecycle edit"),
        )?;
        let root = std::path::Path::new(&self.app.project_root);
        worktree_lifecycle::load_or_create_default(root)?;
        let path = worktree_lifecycle::plan_path(root);
        if let Some(error) =
            edit_file_in_place(&path, self.app.input_pause.as_deref()).map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to launch editor for {}: {error}",
                    path.display(),
                    error = error
                )
            })?
        {
            return Err(burin_tui_util::localized_format!(
                "Editor failed for {}: {error}",
                path.display(),
                error = error
            ));
        }
        let report = worktree_lifecycle::lifecycle_doctor_report(root)?;
        Ok(burin_tui_util::localized_format!(
            "Edited worktree lifecycle plan: {}\n{}",
            path.display(),
            worktree_lifecycle::render_doctor_report(&report)
        ))
    }

    pub(super) fn env_sync_action(&mut self, args: &[String]) -> Result<String, String> {
        match args.first().map(String::as_str) {
            Some("edit") => self.env_sync_edit_notice(&args[1..]),
            _ => {
                let root = std::path::Path::new(&self.app.project_root);
                let profile = sync_manifest_profile_json(root);
                let value = worktree_sync_manifest::command_value(root, args, &profile)?;
                value
                    .get("text")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                    .ok_or_else(|| {
                        burin_tui_util::localization::translate(
                            "worktree sync command did not render text",
                        )
                        .to_string()
                    })
            }
        }
    }

    pub(super) fn env_sync_edit_notice(&mut self, args: &[String]) -> Result<String, String> {
        parse_env_editor_args(
            args,
            "/env sync edit",
            burin_tui_util::localization::translate("Usage: /env sync edit"),
        )?;
        let root = std::path::Path::new(&self.app.project_root);
        let profile = sync_manifest_profile_json(root);
        worktree_sync_manifest::load_or_create_default(root, &profile)?;
        let path = worktree_sync_manifest::manifest_path(root);
        if let Some(error) =
            edit_file_in_place(&path, self.app.input_pause.as_deref()).map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to launch editor for {}: {error}",
                    path.display(),
                    error = error
                )
            })?
        {
            return Err(burin_tui_util::localized_format!(
                "Editor failed for {}: {error}",
                path.display(),
                error = error
            ));
        }
        let report = worktree_sync_manifest::doctor_report(root, &profile);
        Ok(burin_tui_util::localized_format!(
            "Edited worktree sync manifest: {}\n{}",
            path.display(),
            worktree_sync_manifest::render_doctor_report(&report)
        ))
    }

    pub(super) fn env_profile_notice(&mut self, args: &[String]) -> Result<String, String> {
        match parse_env_profile_notice_args(args)? {
            EnvProfileNoticeAction::Show { write } => self.env_profile_show_notice(write),
            EnvProfileNoticeAction::Path => Ok(self.env_profile_path_notice()),
            EnvProfileNoticeAction::Edit => self.env_profile_edit_notice(),
            EnvProfileNoticeAction::Doctor => Ok(self.env_profile_doctor_notice()),
        }
    }

    pub(super) fn env_profile_show_notice(&self, write: bool) -> Result<String, String> {
        let root = std::path::Path::new(&self.app.project_root);
        let (profile, source) = if write {
            let profile = env_profile_commands::derived_env_profile(root)?;
            let path = env_profile_commands::write_saved_profile(root, &profile)?;
            (
                profile,
                burin_tui_util::localized_format!("written {}", path.display()),
            )
        } else {
            self.active_env_profile()?
        };
        let json = serde_json::to_string_pretty(&profile).map_err(|error| {
            burin_tui_util::localized_format!(
                "failed to render environment profile: {error}",
                error = error
            )
        })?;
        Ok(burin_tui_util::localized_format!(
            "Environment profile ({source})\n{json}",
            json = json,
            source = source
        ))
    }

    pub(super) fn env_profile_path_notice(&self) -> String {
        let root = std::path::Path::new(&self.app.project_root);
        let path = env_profile_commands::saved_profile_path(root);
        let status = if path.exists() {
            "exists"
        } else {
            burin_tui_util::localization::translate(
                "not written; run /env profile --write or /env profile edit",
            )
        };
        burin_tui_util::localized_format!(
            "Environment profile path: {}\nstatus: {status}",
            path.display(),
            status = status
        )
    }

    pub(super) fn env_profile_edit_notice(&mut self) -> Result<String, String> {
        let root = std::path::Path::new(&self.app.project_root);
        let (path, created) = self.ensure_saved_env_profile()?;
        if let Some(error) =
            edit_file_in_place(&path, self.app.input_pause.as_deref()).map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to launch editor for {}: {error}",
                    path.display(),
                    error = error
                )
            })?
        {
            return Err(burin_tui_util::localized_format!(
                "Editor failed for {}: {error}",
                path.display(),
                error = error
            ));
        }
        if !path.exists() {
            return Err(burin_tui_util::localized_format!(
                "Environment profile was deleted while editing: {}",
                path.display()
            ));
        }
        let doctor = self.env_profile_doctor_report()?;
        let doctor_text = env_profile_commands::render_profile_doctor_report(&doctor);
        let action = if created {
            burin_tui_util::localization::translate("Created and edited")
        } else {
            "Edited"
        };
        if !doctor.valid {
            return Ok(burin_tui_util::localized_format!(
                "{action} environment profile: {}\n{}",
                path.display(),
                doctor_text,
                action = action
            ));
        }
        let Some(profile) = env_profile_commands::load_saved_profile(root)? else {
            return Err(burin_tui_util::localized_format!(
                "Environment profile was deleted while editing: {}",
                path.display()
            ));
        };
        let value = env_profile_commands::commands_value(&profile, None)?;
        let text = value.get("text").and_then(Value::as_str).ok_or_else(|| {
            burin_tui_util::localization::translate(
                "environment command inventory did not render text",
            )
            .to_string()
        })?;
        Ok(burin_tui_util::localized_format!(
            "{action} environment profile: {}\n{}\n\n{text}",
            path.display(),
            doctor_text,
            action = action,
            text = text
        ))
    }

    pub(super) fn ensure_saved_env_profile(&self) -> Result<(std::path::PathBuf, bool), String> {
        let root = std::path::Path::new(&self.app.project_root);
        let path = env_profile_commands::saved_profile_path(root);
        if path.exists() {
            return Ok((path, false));
        }
        let profile = env_profile_commands::derived_env_profile(root)?;
        let written = env_profile_commands::write_saved_profile(root, &profile)?;
        Ok((written, true))
    }

    pub(super) fn env_commands_notice(&self, args: &[String]) -> Result<String, String> {
        let section = env_profile_commands::parse_command_section_args(args)?;
        let (profile, source) = self.active_env_profile()?;
        let value = env_profile_commands::commands_value(&profile, section.as_deref())?;
        let text = value.get("text").and_then(Value::as_str).ok_or_else(|| {
            burin_tui_util::localization::translate(
                "environment command inventory did not render text",
            )
            .to_string()
        })?;
        Ok(burin_tui_util::localized_format!(
            "{text}\nsource: {source}",
            source = source,
            text = text
        ))
    }

    pub(super) fn active_env_profile(&self) -> Result<(Value, String), String> {
        let root = std::path::Path::new(&self.app.project_root);
        active_env_profile_json_with_source(root)
    }

    pub(super) fn env_profile_doctor_notice(&self) -> String {
        match self.env_profile_doctor_report() {
            Ok(report) => env_profile_commands::render_profile_doctor_report(&report),
            Err(error) => burin_tui_util::localized_format!(
                "Environment profile doctor unavailable: {error}",
                error = error
            ),
        }
    }

    pub(super) fn env_profile_doctor_report(
        &self,
    ) -> Result<env_profile_commands::EnvProfileDoctorReport, String> {
        let root = std::path::Path::new(&self.app.project_root);
        env_profile_commands::profile_doctor_report(root)
    }
}

pub(super) enum EnvProfileNoticeAction {
    Show { write: bool },
    Path,
    Edit,
    Doctor,
}

pub(super) fn parse_env_profile_notice_args(
    args: &[String],
) -> Result<EnvProfileNoticeAction, String> {
    if let Some(action) = args.first().map(String::as_str) {
        match action {
            "path" => {
                parse_env_editor_args(
                    &args[1..],
                    "/env profile path",
                    burin_tui_util::localization::translate("Usage: /env profile path"),
                )?;
                return Ok(EnvProfileNoticeAction::Path);
            }
            "edit" => {
                parse_env_editor_args(
                    &args[1..],
                    "/env profile edit",
                    burin_tui_util::localization::translate("Usage: /env profile edit"),
                )?;
                return Ok(EnvProfileNoticeAction::Edit);
            }
            "doctor" | "diagnose" => {
                parse_env_editor_args(
                    &args[1..],
                    "/env profile doctor",
                    burin_tui_util::localization::translate("Usage: /env profile doctor"),
                )?;
                return Ok(EnvProfileNoticeAction::Doctor);
            }
            _ => {}
        }
    }

    let mut write = false;
    for arg in args {
        match arg.as_str() {
            "--json" | "--jsonl" => {}
            "--write" => write = true,
            "--help" | "-h" | "help" => return Err(env_profile_usage()),
            other if other.starts_with("--") => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown /env profile option '{other}'. {}",
                    env_profile_usage(),
                    other = other
                ));
            }
            other => {
                return Err(burin_tui_util::localized_format!(
                    "Unexpected /env profile argument '{other}'. {}",
                    env_profile_usage(),
                    other = other
                ));
            }
        }
    }
    Ok(EnvProfileNoticeAction::Show { write })
}

pub(super) fn parse_env_editor_args(
    args: &[String],
    command: &str,
    usage: &str,
) -> Result<(), String> {
    if args.is_empty() {
        return Ok(());
    }
    if args.len() == 1 && matches!(args[0].as_str(), "--help" | "-h" | "help") {
        return Err(usage.to_string());
    }
    Err(burin_tui_util::localized_format!(
        "{command} does not accept extra arguments.",
        command = command
    ))
}

pub(super) fn env_profile_usage() -> String {
    burin_tui_util::localization::translate("Usage: /env profile [--write|path|edit|doctor]")
        .to_string()
}

pub(super) fn sync_manifest_profile_json(root: &std::path::Path) -> Value {
    env_profile_commands::load_saved_profile(root)
        .ok()
        .flatten()
        .or_else(|| env_profile_commands::derived_env_profile(root).ok())
        .unwrap_or(Value::Null)
}

pub(super) fn active_env_profile_json_with_source(
    root: &std::path::Path,
) -> Result<(Value, String), String> {
    match env_profile_commands::load_saved_profile(root)? {
        Some(profile) => Ok((profile, ".burin/environment-profile.json".to_string())),
        None => Ok((
            env_profile_commands::derived_env_profile(root)?,
            burin_tui_util::localization::translate("detected project markers").to_string(),
        )),
    }
}
