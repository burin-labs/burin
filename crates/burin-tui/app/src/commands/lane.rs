use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use burin_tui_util::lane_config::{self, LaneConfig};

use crate::core::App;

const USAGE: &str = "Usage: /lane start <charter-path> [--interval <dur>] [--spend-cap-usd <n>] [--max-continuations-per-hour <n>] [--offboard-to <session-id>] | /lane stop | /lane status";

pub(super) fn run_lane_command(app: &mut App, args: &[String]) -> Result<String, String> {
    match args.first().map(String::as_str).unwrap_or("status") {
        "status" if args.len() == 1 || args.is_empty() => {
            Ok(app.lane.status(Instant::now(), app.runtime.spent()))
        }
        "stop" if args.len() == 1 => stop(app),
        "start" => start(app, &args[1..]),
        _ => Err(burin_tui_util::localization::translate(USAGE).to_string()),
    }
}

fn start(app: &mut App, args: &[String]) -> Result<String, String> {
    let charter_arg = args
        .first()
        .ok_or_else(|| burin_tui_util::localization::translate(USAGE).to_string())?;
    if charter_arg.starts_with('-') {
        return Err(burin_tui_util::localization::translate(USAGE).to_string());
    }
    let charter_path = resolve_charter_path(&app.project_root, charter_arg)?;
    let mut config = LaneConfig {
        enabled: true,
        charter_path: charter_path.display().to_string(),
        ..LaneConfig::default()
    };
    let mut index = 1;
    while index < args.len() {
        let flag = args[index].as_str();
        let value = args.get(index + 1).ok_or_else(|| {
            burin_tui_util::localized_format!(
                "Missing value for {flag}.\n{USAGE}",
                USAGE = burin_tui_util::localization::translate(USAGE),
                flag = flag
            )
        })?;
        match flag {
            "--interval" => config.interval_seconds = parse_duration(value)?.as_secs(),
            "--spend-cap-usd" => {
                config.spend_cap_usd = value.parse::<f64>().map_err(|_| {
                    burin_tui_util::localization::translate("Spend cap must be a positive number.")
                        .to_string()
                })?;
            }
            "--max-continuations-per-hour" => {
                config.max_continuations_per_hour = value.parse::<u32>().map_err(|_| {
                    burin_tui_util::localization::translate(
                        "Continuation limit must be a positive integer.",
                    )
                    .to_string()
                })?;
            }
            "--offboard-to" => {
                let recipient = value.trim();
                if recipient.is_empty() {
                    return Err(burin_tui_util::localization::translate(
                        "Offboard recipient cannot be empty.",
                    )
                    .to_string());
                }
                config.offboard_recipient = Some(recipient.to_string());
            }
            _ => {
                return Err(burin_tui_util::localized_format!(
                    "Unknown lane option: {flag}.\n{USAGE}",
                    USAGE = burin_tui_util::localization::translate(USAGE),
                    flag = flag
                ))
            }
        }
        index += 2;
    }
    config.validate()?;
    let settings_path = app.settings_config_path.as_deref().ok_or_else(|| {
        burin_tui_util::localization::translate(
            "Could not resolve ~/.burin/config.json; lane mode was not started.",
        )
        .to_string()
    })?;
    let persisted = lane_config::update_at_path(settings_path, |stored| *stored = config.clone())
        .map_err(|error| {
        burin_tui_util::localized_format!("Could not save lane policy: {error}", error = error)
    })?;
    app.lane.start(
        persisted.config,
        Instant::now(),
        Path::new(&app.project_root),
    );
    crate::core::sync_lane_mode_projection(app);
    let offboard =
        config
            .offboard_recipient
            .as_deref()
            .unwrap_or(burin_tui_util::localization::translate(
                "local receipt only; add --offboard-to to notify a peer",
            ));
    Ok(burin_tui_util::localized_format!("Lane mode started.\nCharter: {}\nCadence: {}s\nContinuation limit: {}/hour\nSpend cap: ${:.2}\nOffboard channel: {}\nSuite baseline: armed (known-red failures are report-only)",
        charter_path.display(),
        config.interval_seconds,
        config.max_continuations_per_hour,
        config.spend_cap_usd,
        offboard,))
}

fn stop(app: &mut App) -> Result<String, String> {
    // The kill switch is process-local first: persistence trouble must never
    // leave an autonomous lane running merely because its config file is sick.
    app.lane.stop();
    crate::core::sync_lane_mode_projection(app);
    let settings_path = app.settings_config_path.as_deref().ok_or_else(|| {
        burin_tui_util::localization::translate(
            "Lane mode stopped for this process, but ~/.burin/config.json could not be resolved.",
        )
        .to_string()
    })?;
    lane_config::update_at_path(settings_path, |config| config.enabled = false).map_err(
        |error| {
            burin_tui_util::localized_format!(
                "Lane mode stopped for this process, but config could not be saved: {error}",
                error = error
            )
        },
    )?;
    Ok(burin_tui_util::localization::translate("Lane mode stopped.").to_string())
}

fn resolve_charter_path(project_root: &str, raw: &str) -> Result<PathBuf, String> {
    if raw == "~" || raw.starts_with("~/") {
        return Err(
            burin_tui_util::localization::translate("Use an absolute charter path instead of '~' so lane startup cannot resolve the build user's home.")
                .to_string(),
        );
    }
    let raw_path = Path::new(raw);
    let candidate = if raw_path.is_absolute() {
        raw_path.to_path_buf()
    } else {
        Path::new(project_root).join(raw_path)
    };
    let canonical = std::fs::canonicalize(&candidate).map_err(|error| {
        burin_tui_util::localized_format!(
            "Cannot read charter {}: {error}",
            candidate.display(),
            error = error
        )
    })?;
    if !canonical.is_file() {
        return Err(burin_tui_util::localized_format!(
            "Charter is not a file: {}",
            canonical.display()
        ));
    }
    Ok(canonical)
}

fn parse_duration(raw: &str) -> Result<Duration, String> {
    let split = raw
        .find(|character: char| !character.is_ascii_digit())
        .unwrap_or(raw.len());
    let (number, unit) = raw.split_at(split);
    let amount = number.parse::<u64>().map_err(|_| {
        burin_tui_util::localization::translate("Interval must look like 30s, 5m, or 1h.")
            .to_string()
    })?;
    let seconds = match unit {
        "s" => amount,
        "m" => amount.saturating_mul(60),
        "h" => amount.saturating_mul(60 * 60),
        _ => {
            return Err(burin_tui_util::localization::translate(
                "Interval must look like 30s, 5m, or 1h.",
            )
            .to_string())
        }
    };
    if seconds == 0 {
        return Err(
            burin_tui_util::localization::translate("Interval must be greater than zero.")
                .to_string(),
        );
    }
    Ok(Duration::from_secs(seconds))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duration_parser_is_small_and_strict() {
        assert_eq!(parse_duration("30s").expect("seconds").as_secs(), 30);
        assert_eq!(parse_duration("5m").expect("minutes").as_secs(), 300);
        assert_eq!(parse_duration("1h").expect("hours").as_secs(), 3600);
        assert!(parse_duration("5 minutes").is_err());
        assert!(parse_duration("0s").is_err());
    }

    #[test]
    fn start_status_stop_round_trip_through_shared_config() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "own the lane").expect("charter");
        let config_path = dir.path().join("config.json");
        let mut app = App::new_with_project_root(dir.path().display().to_string());
        app.settings_config_path = Some(config_path.clone());

        let started = run_lane_command(
            &mut app,
            &[
                "start".to_string(),
                charter.display().to_string(),
                "--interval".to_string(),
                "30s".to_string(),
                "--spend-cap-usd".to_string(),
                "4.5".to_string(),
            ],
        )
        .expect("start");
        assert!(started.contains("Lane mode started"));
        assert!(started.contains("Suite baseline: armed"));
        assert!(app.lane.is_active());
        assert!(
            app.host_session_controls.lane_mode(),
            "starting /lane must project lane_mode for suite baseline arming"
        );
        let persisted = lane_config::load_from_path(&config_path);
        assert!(persisted.enabled);
        assert_eq!(persisted.interval_seconds, 30);
        assert_eq!(persisted.spend_cap_usd, 4.5);

        assert!(run_lane_command(&mut app, &["status".to_string()])
            .expect("status")
            .contains("Lane mode is active"));
        assert_eq!(
            run_lane_command(&mut app, &["stop".to_string()]).expect("stop"),
            "Lane mode stopped."
        );
        assert!(!app.host_session_controls.lane_mode());
        assert!(!lane_config::load_from_path(&config_path).enabled);
    }

    #[test]
    fn stop_is_process_local_even_when_config_path_is_unavailable() {
        let dir = tempfile::tempdir().expect("tempdir");
        let charter = dir.path().join("charter.md");
        std::fs::write(&charter, "own the lane").expect("charter");
        let mut app = App::new_with_project_root(dir.path().display().to_string());
        app.lane.start(
            LaneConfig {
                enabled: true,
                charter_path: charter.display().to_string(),
                ..LaneConfig::default()
            },
            Instant::now(),
            dir.path(),
        );
        app.settings_config_path = None;

        let error = run_lane_command(&mut app, &["stop".to_string()])
            .expect_err("missing config path must be reported");

        assert!(!app.lane.is_active());
        assert!(error.contains("stopped for this process"));
    }
}
