// ============================================================================
// shared helpers
// ============================================================================

/// Parse a `--flag value` / `--flag=value` value-flag. Returns
/// `(Some(name), value, consumed_next)` when `arg` is a known value flag, or
/// `(None, arg, false)` when it is not (the caller decides how to handle it).
fn parse_value_flag(
    arg: &str,
    next: Option<&String>,
) -> Result<(Option<&'static str>, String, bool)> {
    const VALUE_FLAGS: &[&str] = &[
        "--bind",
        "--public-url",
        "--web-bind",
        "--web-url",
        "--api-key",
        "--pipeline",
        "--url",
        "--session",
        "--task",
        "--share",
        "--viewer-role",
        "--requested-role",
        "--transport",
        "--session-environment",
        "--timeout-ms",
    ];
    if arg.starts_with('-') {
        if let Some(eq) = arg.find('=') {
            if eq > 0 {
                let name = &arg[..eq];
                if let Some(known) = VALUE_FLAGS.iter().find(|f| **f == name) {
                    return Ok((Some(*known), arg[eq + 1..].to_string(), false));
                }
                return Ok((None, arg.to_string(), false));
            }
        }
    }
    if let Some(known) = VALUE_FLAGS.iter().find(|f| **f == arg) {
        let value = next.ok_or_else(|| usage_err(&format!("{arg} requires a value")))?;
        return Ok((Some(*known), value.clone(), true));
    }
    Ok((None, arg.to_string(), false))
}

fn normalize_base_url(raw: &str) -> String {
    raw.trim_end_matches('/').to_string()
}

fn default_public_url_for_bind(scheme: &str, bind: &str) -> Option<String> {
    let host = host_from_bind(bind);
    let port = port_from_bind(bind)?;
    let public_host = if host == "0.0.0.0" || host == "::" {
        "127.0.0.1".to_string()
    } else {
        host
    };
    let formatted = if public_host.contains(':') {
        format!("[{public_host}]")
    } else {
        public_host
    };
    Some(format!("{scheme}://{formatted}:{port}"))
}

fn host_from_bind(bind: &str) -> String {
    let trimmed = bind.trim();
    if trimmed.starts_with('[') {
        if let Some(end) = trimmed.find(']') {
            if end > 1 {
                return trimmed[1..end].to_string();
            }
        }
    }
    if let Some(last_colon) = trimmed.rfind(':') {
        if last_colon > 0 {
            return trimmed[..last_colon].to_string();
        }
    }
    trimmed.to_string()
}

fn port_from_bind(bind: &str) -> Option<String> {
    let trimmed = bind.trim();
    let last_colon = trimmed.rfind(':')?;
    if last_colon == trimmed.len() - 1 {
        return None;
    }
    Some(trimmed[last_colon + 1..].to_string())
}

fn is_loopback_host(host: &str) -> bool {
    let normalized = host.trim_matches(|c| c == '[' || c == ']').to_lowercase();
    normalized == "localhost"
        || normalized
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
}

fn str_field<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or("")
}

fn usage_err(message: &str) -> anyhow::Error {
    anyhow!("[usage] {message}")
}

fn strip_usage(message: &str) -> String {
    message.replacen("[usage] ", "", 1)
}

/// Map a `Result::Err` from serve setup to the right exit code + emit. Usage
/// errors print to stderr (banner mode) or an `{ "error" }` JSON (headless).
fn fail(error: &anyhow::Error, headless: bool, _subcommand: &str, print_json: bool) -> i32 {
    let message = strip_usage(&error.to_string());
    if headless {
        print_value(&json!({ "error": message }), print_json);
    } else {
        eprintln!("{message}");
    }
    exit::USAGE
}

fn serve_help() -> String {
    [
        "Usage: burin headless [--project <path>] serve [options]",
        "",
        "Starts an attachable Harn runtime for Burin's default agent pipeline.",
        "",
        "Options:",
        "  --transport <kind>       agents-api (default) or acp-websocket",
        "  --bind <addr:port>       Bind address (default: 127.0.0.1:8787; ACP WS: 8789)",
        "  --public-url <url>       URL printed to attachable clients",
        "  --api-key <token>        Require token via Authorization Bearer or X-API-Key",
        "  --no-auth                Disable auth for loopback-only development",
        "  --pipeline <path>        Serve a specific .harn agent pipeline",
        "  --json                   Print startup metadata as JSON",
        "  --dry-run                Print the resolved command without starting the server",
        "  -h, --help               Show this help",
        "",
    ]
    .join("\n")
}

fn headless_attach_help() -> String {
    local_agent_attach::attach_help_with_usage(
        "Usage: burin headless [--project <path>] attach [server-url] [options]",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_strips_trailing_slashes() {
        assert_eq!(normalize_base_url("http://x:1/"), "http://x:1");
        assert_eq!(normalize_base_url("http://x:1///"), "http://x:1");
        assert_eq!(normalize_base_url("http://x:1"), "http://x:1");
    }

    #[test]
    fn bind_host_and_port_parsing() {
        assert_eq!(host_from_bind("127.0.0.1:8787"), "127.0.0.1");
        assert_eq!(port_from_bind("127.0.0.1:8787").as_deref(), Some("8787"));
        assert_eq!(host_from_bind("[::1]:9000"), "::1");
        assert_eq!(port_from_bind("[::1]:9000").as_deref(), Some("9000"));
    }

    #[test]
    fn probe_bind_addr_rewrites_wildcard_and_detects_a_live_listener() {
        assert_eq!(
            probe_bind_addr("0.0.0.0:8787").map(|addr| addr.to_string()),
            Some("127.0.0.1:8787".to_string())
        );
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("ephemeral listener");
        let bind = listener.local_addr().expect("addr").to_string();
        let addr = probe_bind_addr(&bind).expect("parse occupied bind");
        assert!(tcp_connects(addr), "an occupied bind must probe as listening");
        // A released ephemeral port can go straight to a parallel test's
        // listener, so the closed case uses a port outside that range.
        let closed = probe_bind_addr("127.0.0.1:1").expect("parse closed bind");
        assert!(!tcp_connects(closed), "a closed port must not probe as listening");
    }

    #[test]
    fn default_public_url_rewrites_wildcard_hosts() {
        assert_eq!(
            default_public_url_for_bind("http", "0.0.0.0:8787").as_deref(),
            Some("http://127.0.0.1:8787")
        );
        assert_eq!(
            default_public_url_for_bind("http", "127.0.0.1:8787").as_deref(),
            Some("http://127.0.0.1:8787")
        );
        assert_eq!(
            default_public_url_for_bind("ws", "[::]:9000").as_deref(),
            Some("ws://127.0.0.1:9000")
        );
        assert_eq!(
            default_public_url_for_bind("http", "[::]:9000").as_deref(),
            Some("http://127.0.0.1:9000")
        );
    }

    #[test]
    fn loopback_detection() {
        assert!(is_loopback_host("127.0.0.1"));
        assert!(is_loopback_host("localhost"));
        assert!(is_loopback_host("::1"));
        assert!(is_loopback_host("[::1]"));
        assert!(!is_loopback_host("127.example.com"));
        assert!(!is_loopback_host("127.0.0.1.nip.io"));
        assert!(!is_loopback_host("0.0.0.0"));
        assert!(!is_loopback_host("192.168.1.5"));
    }

    #[test]
    fn serve_options_parse_flags() {
        let opts = parse_serve_options(&[
            "--bind".into(),
            "127.0.0.1:9999".into(),
            "--api-key".into(),
            "secret".into(),
            "--json".into(),
            "--dry-run".into(),
        ])
        .expect("parse");
        assert_eq!(opts.bind.as_deref(), Some("127.0.0.1:9999"));
        assert_eq!(opts.api_key.as_deref(), Some("secret"));
        assert!(opts.json && opts.dry_run);
    }

    #[test]
    fn serve_child_argv_never_contains_api_key_material() {
        let options = ServeOptions {
            api_key: Some("serve-api-canary".to_string()),
            ..ServeOptions::default()
        };
        let args = runtime_child_args(
            &options,
            "/project",
            "127.0.0.1:8787",
            Path::new("auto.harn"),
        );
        assert!(!args.iter().any(|arg| arg.contains("serve-api-canary")));
        assert!(!args.iter().any(|arg| arg == "--api-key"));
    }

    #[test]
    fn serve_unknown_option_is_usage_error() {
        let err = parse_serve_options(&["--bogus".into()]).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
        assert!(err.to_string().contains("Unknown serve option"));
    }




    #[test]
    fn attach_exit_code_for_unfinished_wait() {
        let submission = json!({ "waited": true, "completed": false });
        assert_eq!(attach_exit_code(Some(&submission)), exit::ERROR);
        let done = json!({ "waited": true, "completed": true });
        assert_eq!(attach_exit_code(Some(&done)), exit::OK);
        assert_eq!(attach_exit_code(None), exit::OK);
    }




    #[test]
    fn redact_hides_api_key_value() {
        let args = vec![
            "serve".into(),
            "api".into(),
            "--api-key".into(),
            "secret".into(),
            "auto.harn".into(),
        ];
        let redacted = redact_sensitive_args(&args);
        assert_eq!(redacted[3], "<redacted>");
        assert_eq!(redacted[4], "auto.harn");
    }

    #[test]
    fn redact_hides_equals_form_api_key_value() {
        let args = vec![
            "serve".into(),
            "api".into(),
            "--api-key=secret".into(),
            "auto.harn".into(),
        ];
        let redacted = redact_sensitive_args(&args);
        assert_eq!(redacted[2], "--api-key=<redacted>");
        assert_eq!(redacted[3], "auto.harn");
    }

}
