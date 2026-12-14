//! Plain-language projections of consequential-action policy and history.

mod activity;
mod safety;

pub(super) fn run(command: &str, args: &[String]) -> Result<String, String> {
    let root = burin_tui_util::paths::burin_home().ok_or_else(|| {
        burin_tui_util::localization::translate("Could not resolve the Burin data directory.")
            .to_string()
    })?;
    match command {
        "/activity" | "/spend" => activity::run(&root, command, args),
        "/safety" => safety::run(
            &root.join("config.json"),
            &root.join("managed-policy.json"),
            args,
        ),
        _ => Err(burin_tui_util::localized_format!(
            "Unknown external-action command: {command}",
            command = command
        )),
    }
}
