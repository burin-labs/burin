use std::process::Command;

use burin_tui_app::core::approval_request_from_params;
use burin_tui_render::{approval, ApprovalRequest, ApprovalState, RenderConfig};
use burin_tui_util::localization::{locale, Locale};
use serde_json::{json, Value};

#[test]
fn reviewer_hold_projects_through_the_actual_approval_modal() {
    if std::env::var_os("BURIN_APPROVAL_HOLD_CHILD").is_some() {
        check_approval_projection();
        return;
    }
    for (identifier, expected) in [
        ("en", "En"),
        ("es", "Es"),
        ("fr", "Fr"),
        ("de", "De"),
        ("pt-BR", "PtBr"),
        ("it", "It"),
        ("ja", "Ja"),
        ("ko", "Ko"),
        ("zh-Hans", "ZhHans"),
        ("ru", "Ru"),
    ] {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "reviewer_hold_projects_through_the_actual_approval_modal",
                "--nocapture",
            ])
            .env("BURIN_LOCALE", identifier)
            .env("BURIN_APPROVAL_HOLD_CHILD", expected)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{identifier}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout)
            .contains("APPROVAL_HOLD_REACHED declined=2 negative=3 policy=2 footers=3 raw=true"));
    }
}

fn params(policy: Value) -> Value {
    json!({
        "sessionId": "raw-session-42", "requestId": "raw-request-42",
        "toolCall": {"toolCallId": "raw-call-42", "title": "run", "rawInput": {"command": "raw-command-42"},
            "_meta": {"harn": {"policyDecision": policy}}},
        "options": [{"optionId": "raw-grant-42", "name": "Raw choice", "kind": "allow_once"}]
    })
}

struct RenderedApproval {
    text: String,
    warning: String,
}

fn without_whitespace(text: &str) -> String {
    text.chars().filter(|ch| !ch.is_whitespace()).collect()
}

fn render(request: &ApprovalRequest) -> RenderedApproval {
    let config = RenderConfig::default();
    let mut terminal = burin_tui_util::test_backend::terminal(160, 60);
    terminal
        .draw(|frame| {
            approval::render(
                frame,
                frame.area(),
                request,
                &ApprovalState::new(),
                true,
                &config,
            )
        })
        .unwrap();
    let buffer = terminal.backend().buffer();
    let mut text = String::new();
    let mut warning = String::new();
    for y in 0..60 {
        let mut row = String::new();
        let mut x = 0;
        while x < 160 {
            let cell = &buffer[(x, y)];
            let symbol = cell.symbol();
            row.push_str(symbol);
            if cell.fg == config.palette.danger {
                warning.push_str(symbol);
            }
            x += ratatui::text::Span::raw(symbol).width().max(1) as u16;
        }
        if let Some(body) = row
            .trim()
            .strip_prefix('│')
            .and_then(|s| s.strip_suffix('│'))
        {
            text.push_str(body);
            text.push('\n');
        }
        warning.push('\n');
    }
    RenderedApproval { text, warning }
}

fn check_approval_projection() {
    assert_eq!(
        format!("{:?}", locale()),
        std::env::var("BURIN_APPROVAL_HOLD_CHILD").unwrap()
    );
    let rationale = "RAW_REASON {placeholder} 100%";
    for raw in [json!(format!("  {rationale}\n")), json!(" \n ")] {
        let input = params(
            json!({"auto_review": {"reviewer_answered": true, "approved": false, "rationale": raw.clone()}}),
        );
        let original = input.clone();
        let request = approval_request_from_params(&input).unwrap();
        assert_eq!(input, original);
        assert_eq!(request.request_id, "raw-request-42");
        assert_eq!(
            approval::permission_grant_response(&request).unwrap()["outcome"]["optionId"],
            "raw-grant-42"
        );
        let reason = request.risk_reason.as_deref().unwrap();
        let rendered = render(&request);
        let warning = rendered.warning.trim().strip_prefix('⚠').unwrap();
        assert_eq!(
            without_whitespace(warning),
            without_whitespace(reason),
            "complete ordered warning was not visible: {reason}\nbuffer:\n{}",
            rendered.text
        );
        if raw.as_str().unwrap().trim().is_empty() {
            if locale() == Locale::En {
                assert_eq!(reason, "The reviewer did not approve this.");
            }
        } else {
            assert!(reason.ends_with(rationale));
            assert!(without_whitespace(warning).contains(&without_whitespace(rationale)));
            if locale() == Locale::En {
                assert_eq!(
                    reason,
                    format!("The reviewer did not approve this: {rationale}")
                );
            }
        }
        if locale() != Locale::En {
            assert!(!reason.starts_with("The reviewer did not approve"));
        }
    }
    for policy in [
        json!({}),
        json!({"auto_review":{"reviewer_answered":false,"approved":false,"rationale":rationale}}),
        json!({"auto_review":{"reviewer_answered":true,"approved":true,"rationale":rationale}}),
    ] {
        let request = approval_request_from_params(&params(policy)).unwrap();
        assert_eq!(request.risk_reason, None);
        let rendered = render(&request);
        assert!(rendered.warning.trim().is_empty());
        assert!(!rendered.text.contains(rationale));
        assert!(
            !without_whitespace(&rendered.text).contains(&without_whitespace(
                burin_tui_util::localization::translate("The reviewer did not approve this.")
            ))
        );
    }
    let mut policy = json!({"risk_labels":["lethal_trifecta"],"reason":rationale,
        "auto_review":{"reviewer_answered":true,"approved":false,"rationale":"other rationale"}});
    let request = approval_request_from_params(&params(policy.clone())).unwrap();
    assert_eq!(request.risk_reason.as_deref(), Some(rationale));
    assert!(without_whitespace(&render(&request).warning).contains(&without_whitespace(rationale)));
    policy.as_object_mut().unwrap().remove("reason");
    assert_eq!(
        approval_request_from_params(&params(policy))
            .unwrap()
            .risk_reason,
        None
    );
    let mut footer_request = approval_request_from_params(&params(json!({}))).unwrap();
    for (description, overflow, key) in [
        (false, false, "↑/↓ select, Enter confirm, Esc deny"),
        (
            true,
            false,
            "↑/↓ select, Tab description, Enter confirm, Esc deny",
        ),
        (
            false,
            true,
            "PgUp/Dn transcript, Ctrl+PgUp/Dn detail, Enter/Esc",
        ),
    ] {
        footer_request.tool_description = description.then(|| "RAW_DESCRIPTION".to_owned());
        footer_request.detail = overflow.then(|| {
            (0..40)
                .map(|i| format!("RAW_DETAIL_{i}"))
                .collect::<Vec<_>>()
                .join("\n")
        });
        let expected = burin_tui_util::localization::translate(key);
        let rendered = render(&footer_request);
        assert!(
            without_whitespace(&rendered.text).contains(&without_whitespace(expected)),
            "footer not visible: {expected}\n{}",
            rendered.text
        );
        if locale() != Locale::En {
            assert_ne!(expected, key);
            assert!(!without_whitespace(&rendered.text).contains(&without_whitespace(key)));
        }
    }
    println!("APPROVAL_HOLD_REACHED declined=2 negative=3 policy=2 footers=3 raw=true");
}
