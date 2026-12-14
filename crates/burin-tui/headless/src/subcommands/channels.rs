//! `channels` headless subcommand (#1379).
//!
//! A Rust port of `tui/src/headless/channels.ts` + `tui/src/util/channels.ts`.
//! Channels is a **local** subsystem for the `list` / `inspect` actions: it
//! reads typed events from Harn's canonical project session store and folds
//! `channel_emit` / `channel_match` receipts into a per-channel summary. The
//! `emit` action is the one harn-delegated path: it runs
//! `harn run --json -e "..." -- <name> <payload>` and decodes the emit receipt
//! (mirroring `emitChannelEvent` in the TS surface).
//!
//! Output parity with the TS surface:
//! - `list` (default): `--json` -> `{ project, session_id, channels, events }`;
//!   text -> a `{ stdout }` channel table.
//! - `inspect <event-id|channel>`: `--json` -> `{ project, session_id, match }`;
//!   text -> `{ stdout }` detail block.
//! - `emit <name> --payload <json>`: `--json` -> `{ receipt }`; text ->
//!   `{ stdout }` one-line receipt summary.
//! - usage / parse errors return a `[usage]`-tagged error (exit 2 in the runner)
//!   carrying the same `CHANNELS_USAGE` help text the TS surface emitted.

use anyhow::{anyhow, Context, Result};
use burin_tui_util::channel_catalog::{
    bounded_limit, find_channel_record, format_channel_inspect, format_channels_table,
    load_channel_catalog, DEFAULT_LIMIT,
};
use burin_tui_util::paths::prepare_harn_state_dir;
use serde_json::{json, Value};

use super::selfcontained::{find_harn_binary, unwrap_harn_envelope, usage_err};
use crate::cli::PassthroughArgs;

const CHANNELS_USAGE: &str = "Usage:\n  \
burin channels list [--session <id>] [--limit <n>] [--json]\n  \
burin channels inspect <event-id|channel> [--session <id>] [--json]\n  \
burin channels emit <name> --payload <json> [--json]\n\nAliases:\n  \
burin channels\n  burin channels ls";

/// `channels` entry point — dispatch on the parsed action.
pub fn run_channels(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let parsed = parse_channels_args(&args.args)?;
    if parsed.help {
        return Ok(json!({ "stdout": CHANNELS_USAGE }));
    }

    if parsed.action == ChannelAction::Emit {
        return emit_channel_event(
            project_root,
            parsed.handle.as_deref().unwrap_or(""),
            parsed.payload_raw.as_deref().unwrap_or(""),
            parsed.json,
        );
    }

    let catalog =
        match load_channel_catalog(project_root, parsed.session_id.as_deref(), parsed.limit)? {
            Some(catalog) => catalog,
            None => {
                return Err(match &parsed.session_id {
                    Some(id) => anyhow!("No saved conversation matches \"{id}\"."),
                    None => anyhow!("No saved conversation sessions found."),
                });
            }
        };

    if parsed.action == ChannelAction::Inspect {
        let record = find_channel_record(&catalog, parsed.handle.as_deref()).ok_or_else(|| {
            anyhow!(
                "No channel event or channel matches \"{}\".",
                parsed.handle.as_deref().unwrap_or("")
            )
        })?;
        return Ok(if parsed.json {
            json!({
                "project": project_root,
                "session_id": catalog.session_id,
                "match": record.payload(),
            })
        } else {
            json!({ "stdout": format_channel_inspect(&record) })
        });
    }

    Ok(if parsed.json {
        let channels = catalog
            .channels
            .iter()
            .map(|channel| channel.payload())
            .collect::<Vec<_>>();
        let events = catalog
            .events
            .iter()
            .map(|event| event.payload())
            .collect::<Vec<_>>();
        json!({
            "project": project_root,
            "session_id": catalog.session_id,
            "channels": channels,
            "events": events,
        })
    } else {
        json!({ "stdout": format_channels_table(&catalog.channels) })
    })
}

// ---- arg parsing -----------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ChannelAction {
    List,
    Inspect,
    Emit,
}

#[derive(Debug)]
struct ParsedChannelsArgs {
    action: ChannelAction,
    handle: Option<String>,
    payload_raw: Option<String>,
    session_id: Option<String>,
    limit: i64,
    json: bool,
    help: bool,
}

/// Port of `parseChannelsArgs` in `tui/src/util/channels.ts`. Returns a
/// `[usage]`-tagged error (carrying `CHANNELS_USAGE`) on any parse error so the
/// runner maps it to exit 2 — matching the TS surface's `errors` -> exit-2 path.
fn parse_channels_args(args: &[String]) -> Result<ParsedChannelsArgs> {
    let tokens: Vec<&String> = args.iter().filter(|a| !a.trim().is_empty()).collect();
    let (action, consumed) = channel_action(tokens.first().map(|s| s.as_str()));
    let mut index = if consumed { 1 } else { 0 };
    let mut handle: Option<String> = None;
    let mut payload_raw: Option<String> = None;
    let mut session_id: Option<String> = None;
    let mut limit = DEFAULT_LIMIT;
    let mut json = false;
    let mut help = false;
    let mut errors: Vec<String> = Vec::new();

    while index < tokens.len() {
        let token = tokens[index].as_str();
        if token == "--help" || token == "-h" {
            help = true;
            index += 1;
        } else if token == "--json" {
            json = true;
            index += 1;
        } else if token == "--session" {
            session_id = require_value(&tokens, index, "--session", &mut errors);
            index += 2;
        } else if let Some(rest) = token.strip_prefix("--session=") {
            session_id = Some(rest.to_string());
            index += 1;
        } else if token == "--limit" {
            limit = parse_limit(
                require_value(&tokens, index, "--limit", &mut errors),
                &mut errors,
            );
            index += 2;
        } else if let Some(rest) = token.strip_prefix("--limit=") {
            limit = parse_limit(Some(rest.to_string()), &mut errors);
            index += 1;
        } else if token == "--payload" {
            payload_raw = require_value(&tokens, index, "--payload", &mut errors);
            index += 2;
        } else if let Some(rest) = token.strip_prefix("--payload=") {
            payload_raw = Some(rest.to_string());
            index += 1;
        } else if handle.is_none() {
            handle = Some(token.to_string());
            index += 1;
        } else {
            errors.push(format!(
                "channels {}: unexpected argument '{token}'",
                action_label(action)
            ));
            index += 1;
        }
    }

    if let Some(raw) = &payload_raw {
        if serde_json::from_str::<Value>(raw).is_err() {
            errors.push("channels emit: --payload is not valid JSON".to_string());
        }
    }
    if action == ChannelAction::Emit {
        if handle.is_none() {
            errors.push("channels emit: missing <name> positional argument".to_string());
        }
        if payload_raw.is_none() {
            errors.push("channels emit: missing --payload <json>".to_string());
        }
    }
    if action == ChannelAction::Inspect && handle.is_none() {
        errors.push("channels inspect: missing <event-id|channel> positional argument".to_string());
    }

    if !errors.is_empty() {
        return Err(usage_err(&format!(
            "{}\n{CHANNELS_USAGE}",
            errors.join("\n")
        )));
    }

    Ok(ParsedChannelsArgs {
        action,
        handle,
        payload_raw,
        session_id,
        limit,
        json,
        help,
    })
}

fn channel_action(token: Option<&str>) -> (ChannelAction, bool) {
    match token {
        None | Some("") => (ChannelAction::List, false),
        Some("list") | Some("ls") => (ChannelAction::List, true),
        Some("inspect") | Some("show") => (ChannelAction::Inspect, true),
        Some("emit") => (ChannelAction::Emit, true),
        Some(_) => (ChannelAction::List, false),
    }
}

fn action_label(action: ChannelAction) -> &'static str {
    match action {
        ChannelAction::List => "list",
        ChannelAction::Inspect => "inspect",
        ChannelAction::Emit => "emit",
    }
}

fn require_value(
    tokens: &[&String],
    index: usize,
    flag: &str,
    errors: &mut Vec<String>,
) -> Option<String> {
    match tokens.get(index + 1) {
        Some(value) if !value.starts_with("--") => Some((*value).clone()),
        _ => {
            errors.push(format!("channels: {flag} requires a value"));
            None
        }
    }
}

fn parse_limit(raw: Option<String>, errors: &mut Vec<String>) -> i64 {
    let Some(raw) = raw else {
        return DEFAULT_LIMIT;
    };
    match raw.parse::<i64>() {
        Ok(parsed) if parsed > 0 => bounded_limit(parsed),
        _ => {
            errors.push(format!("channels: invalid --limit '{raw}'"));
            DEFAULT_LIMIT
        }
    }
}

// ---- emit (harn-delegated) -------------------------------------------------

/// `channels emit <name> --payload <json>` -> `harn run --json -e "..." -- name payload`.
/// Mirrors `emitChannelEvent` + `decodeEmitReceipt` in `channels.ts`.
fn emit_channel_event(
    project_root: &str,
    name: &str,
    payload_raw: &str,
    json: bool,
) -> Result<Value> {
    let binary = find_harn_binary(project_root).ok_or_else(|| {
        anyhow!("Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
    })?;
    let args = [
        "run",
        "--json",
        "-e",
        "let payload = json_parse(argv[1]); emit_channel(argv[0], payload)",
        "--",
        name,
        payload_raw,
    ];
    let output = burin_tui_util::harn_driver::run_harn_child(
        binary
            .command()
            .args(args)
            .current_dir(project_root)
            .env("HARN_PROJECT_ROOT", project_root)
            .env("HARN_STATE_DIR", prepare_harn_state_dir(project_root))
            .env("TERM", "dumb"),
        None,
    )
    .with_context(|| format!("spawn {} run -e emit_channel", binary.display()))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let receipt = decode_emit_receipt(&stdout)?;
    Ok(if json {
        json!({ "receipt": receipt })
    } else {
        json!({ "stdout": format_emit_result(&receipt) })
    })
}

/// Decode the emit receipt from `harn run --json` stdout: unwrap the harn
/// envelope, then the `result` event's `value`. Mirrors `decodeEmitReceipt`.
fn decode_emit_receipt(stdout: &str) -> Result<Value> {
    let data = unwrap_harn_envelope(stdout)?;
    if data.get("event_type").and_then(Value::as_str) != Some("result") {
        return Err(anyhow!("harn run did not return a result event"));
    }
    data.get("value")
        .cloned()
        .ok_or_else(|| anyhow!("emit_channel returned an unexpected receipt: missing value"))
}

fn format_emit_result(receipt: &Value) -> String {
    let duplicate = receipt.get("duplicate").and_then(Value::as_bool) == Some(true);
    let inserted = receipt.get("inserted").and_then(Value::as_bool);
    let state = if duplicate {
        "duplicate"
    } else if inserted == Some(false) {
        "skipped"
    } else {
        "inserted"
    };
    let name = receipt
        .get("nameResolved")
        .or_else(|| receipt.get("name_resolved"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let event_id = receipt
        .get("eventId")
        .or_else(|| receipt.get("event_id"))
        .or_else(|| receipt.get("id"))
        .and_then(Value::as_str)
        .unwrap_or("");
    format!("Emitted {name}, {event_id}, {state}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_util::channel_catalog::MAX_LIMIT;

    fn parse(args: &[&str]) -> Result<ParsedChannelsArgs> {
        parse_channels_args(&args.iter().map(|s| s.to_string()).collect::<Vec<_>>())
    }

    #[test]
    fn default_action_is_list() {
        let parsed = parse(&[]).expect("parse");
        assert_eq!(parsed.action, ChannelAction::List);
        assert_eq!(parsed.limit, DEFAULT_LIMIT);
    }

    #[test]
    fn ls_alias_consumes_token() {
        let parsed = parse(&["ls", "--json"]).expect("parse");
        assert_eq!(parsed.action, ChannelAction::List);
        assert!(parsed.json);
        assert!(parsed.handle.is_none());
    }

    #[test]
    fn inspect_requires_handle() {
        let err = parse(&["inspect"]).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
        assert!(err.to_string().contains("missing <event-id|channel>"));
    }

    #[test]
    fn emit_requires_name_and_payload() {
        let err = parse(&["emit"]).expect_err("usage");
        let msg = err.to_string();
        assert!(msg.contains("missing <name>"));
        assert!(msg.contains("missing --payload"));
    }

    #[test]
    fn emit_rejects_invalid_payload_json() {
        let err = parse(&["emit", "deploy", "--payload", "not json"]).expect_err("usage");
        assert!(err.to_string().contains("not valid JSON"));
    }

    #[test]
    fn limit_is_bounded_and_validated() {
        assert_eq!(parse(&["list", "--limit", "5"]).expect("parse").limit, 5);
        assert_eq!(
            parse(&["list", "--limit", "9999"]).expect("parse").limit,
            MAX_LIMIT
        );
        assert!(parse(&["list", "--limit", "0"]).is_err());
        assert!(parse(&["list", "--limit", "abc"]).is_err());
    }

    #[test]
    fn session_flag_forms_parse() {
        assert_eq!(
            parse(&["list", "--session", "abc"])
                .expect("parse")
                .session_id
                .as_deref(),
            Some("abc")
        );
        assert_eq!(
            parse(&["list", "--session=def"])
                .expect("parse")
                .session_id
                .as_deref(),
            Some("def")
        );
    }

    #[test]
    fn emit_result_states() {
        let inserted = json!({ "nameResolved": "c", "eventId": "e", "inserted": true });
        assert_eq!(format_emit_result(&inserted), "Emitted c, e, inserted");
        let dup =
            json!({ "nameResolved": "c", "eventId": "e", "duplicate": true, "inserted": false });
        assert_eq!(format_emit_result(&dup), "Emitted c, e, duplicate");
        let skipped = json!({ "nameResolved": "c", "eventId": "e", "inserted": false });
        assert_eq!(format_emit_result(&skipped), "Emitted c, e, skipped");
    }
}
