use std::process::Command;

use burin_tui_render::{approval, spend, ApprovalRequest, ApprovalState, RenderConfig};
use burin_tui_session_core::BudgetCeilingFacts;
use burin_tui_state::SpendLimits;
use burin_tui_util::localization::{locale, Locale};
use burin_tui_util::test_backend::terminal;
use unicode_width::UnicodeWidthStr;

#[test]
fn localized_counted_display_preserves_payloads() {
    if std::env::var_os("BURIN_TEST_COUNTED_DISPLAY").is_some() {
        counted_display_child();
        return;
    }
    for identifier in [
        "en", "es", "fr", "de", "pt-BR", "it", "ja", "ko", "zh-Hans", "ru",
    ] {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "localized_counted_display_preserves_payloads",
                "--nocapture",
            ])
            .env("BURIN_LOCALE", identifier)
            .env("BURIN_TEST_COUNTED_DISPLAY", "1")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{identifier}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout)
            .contains("COUNTED_DISPLAY_REACHED counts=1,2,5,21 owners=10 newline=2 raw=true"));
    }
}

fn plain(text: &ratatui::text::Text<'_>) -> String {
    text.lines
        .iter()
        .map(|line| {
            line.spans
                .iter()
                .map(|span| span.content.as_ref())
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn compact(value: &str) -> String {
    value
        .chars()
        .filter(|character| !character.is_whitespace())
        .collect()
}

fn expected_message(source: &str, slot: &str, count: usize) -> String {
    let translated = burin_tui_util::localization::translate(source);
    if locale() != Locale::En {
        assert_ne!(
            translated, source,
            "untranslated complete message: {source}"
        );
    }
    translated.replace(slot, &count.to_string())
}

fn modal(request: &ApprovalRequest, state: &ApprovalState) -> String {
    let mut term = terminal(160, 100);
    term.draw(|frame| {
        approval::render(
            frame,
            frame.area(),
            request,
            state,
            true,
            &RenderConfig::default(),
        )
    })
    .unwrap();
    let buffer = term.backend().buffer();
    let mut text = String::new();
    for y in 0..100 {
        let mut x = 0;
        while x < 160 {
            let symbol = buffer[(x, y)].symbol();
            if symbol != "│" {
                text.push_str(symbol);
            }
            x += UnicodeWidthStr::width(symbol).max(1) as u16;
        }
        text.push('\n');
    }
    text
}

fn counted_display_child() {
    use burin_tui_render::{
        composer::Composer, diff_preview_for_tool_input, tool_call, transcript,
    };
    use burin_tui_state::{MessageRole, TimelineStore};
    let config = RenderConfig::default();
    let rows = |count| {
        (0..count)
            .map(|index| format!("RAW_{index} {{x}} 100%"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    for count in [1, 2, 5, 21] {
        let line_key = if count == 1 {
            "… {hidden} more line"
        } else {
            "… {hidden} more lines"
        };
        let expected = expected_message(line_key, "{hidden}", count);
        let preview = tool_call::result_preview(&rows(3 + count), 3, &config);
        assert!(plain(&preview).ends_with(&expected));
        assert!(plain(&preview).contains("RAW_0 {x} 100%"));

        let mut view = tool_call::ToolCallView::new("read", tool_call::ToolStatus::Ok);
        view.detail_preview = Some(rows(20 + count));
        let verbose = plain(&tool_call::verbose_block(&view, &config, 120));
        let verbose_key = if count == 1 {
            "… {hidden} more line{hint}"
        } else {
            "… {hidden} more lines{hint}"
        };
        assert!(verbose
            .contains(&expected_message(verbose_key, "{hidden}", count).replace("{hint}", "")));
        assert!(verbose.contains("RAW_0 {x} 100%"));
        view.output_spool = Some(tool_call::ToolResultSpoolView {
            path: "RAW_PATH/{x}%".into(),
            byte_len: 6,
            line_count: count,
        });
        let spool = plain(&tool_call::verbose_block(&view, &config, 120));
        let line_count_key = if count == 1 {
            "{line_count} line"
        } else {
            "{line_count} lines"
        };
        assert!(spool.contains(&expected_message(line_count_key, "{line_count}", count)));
        assert!(spool.contains("RAW_PATH/{x}%"));

        let raw_diff = format!(
            "@@ -1 +1 @@\n{}",
            (0..239 + count)
                .map(|index| format!("+RAW_{index} {{x}} 100%"))
                .collect::<Vec<_>>()
                .join("\n")
        );
        let diff = diff_preview_for_tool_input(
            "edit",
            &serde_json::json!({"path":"RAW_PATH/{x}%", "diff":raw_diff}),
            |_| None,
        )
        .unwrap();
        let diff_key = if count == 1 {
            "\n... {hidden} more line"
        } else {
            "\n... {hidden} more lines"
        };
        assert!(diff
            .unified_diff
            .ends_with(&expected_message(diff_key, "{hidden}", count)));
        assert_eq!(diff.path, "RAW_PATH/{x}%");

        let mut request =
            ApprovalRequest::with_local_decision_options("RAW_ID/{x}%", "run", rows(6 + count));
        let summary_key = if count == 1 {
            "  … {hidden} more line not shown"
        } else {
            "  … {hidden} more lines not shown"
        };
        let summary = modal(&request, &ApprovalState::new());
        assert!(compact(&summary).contains(&compact(&expected_message(
            summary_key,
            "{hidden}",
            count
        ))));
        assert!(summary.contains("RAW_0 {x} 100%"));
        request.action_summary = "RAW_SUMMARY".into();
        request.detail = Some(rows(18 + count));
        let detail_key = if count == 1 {
            "↓ {below} more line below"
        } else {
            "↓ {below} more lines below"
        };
        assert!(compact(&modal(&request, &ApprovalState::new()))
            .contains(&compact(&expected_message(detail_key, "{below}", count))));
        request.detail = None;
        // Description prose collapses whitespace before wrapping at 70 cells.
        // An unbroken ASCII word makes the clipped row count exact.
        request.tool_description = Some("x".repeat(70 * (18 + count)));
        let mut state = ApprovalState::new();
        state.toggle_description();
        assert!(compact(&modal(&request, &state)).contains(&compact(&expected)));
        assert_eq!(request.request_id, "RAW_ID/{x}%");

        let mut timeline = TimelineStore::new();
        for _ in 0..count + 1 {
            timeline.append_message(MessageRole::User, "RAW_TURN {x} 100%");
        }
        let (text, elided, _) = transcript::transcript_text(
            &timeline,
            1,
            &transcript::TranscriptCache::new(),
            &config,
            120,
        );
        assert_eq!(elided, count);
        let turn_key = if count == 1 {
            "… {elided} earlier turn"
        } else {
            "… {elided} earlier turns"
        };
        assert!(plain(&text).starts_with(&expected_message(turn_key, "{elided}", count)));
        assert!(plain(&text).contains("RAW_TURN {x} 100%"));

        let mut composer = Composer::new();
        for _ in 0..count {
            composer.attach_image("image/png", "QUJD", 3, "RAW_SOURCE/{x}%");
        }
        let image_key = if count == 1 {
            "📎 {count} image attached ({})"
        } else {
            "📎 {count} images attached ({})"
        };
        assert_eq!(
            composer.image_strip_label(),
            expected_message(image_key, "{count}", count)
                .replace("{0}", &format!("{} B", count * 3))
                .replace("{}", &format!("{} B", count * 3))
        );
        assert!(composer
            .images()
            .iter()
            .all(|image| image.data_base64 == "QUJD" && image.source == "RAW_SOURCE/{x}%"));
        if locale() == Locale::Ru {
            assert_eq!(
                composer.image_strip_label(),
                format!("📎 прикреплено изображений: {count} ({} B)", count * 3)
            );
        }

        let mut store = burin_tui_state::review::ReviewStore::new();
        for index in 0..count {
            store.stage_file(format!("RAW_SOURCE/{index}.rs"), 1);
        }
        let mut term = terminal(160, 30);
        term.draw(|frame| {
            burin_tui_render::review::render_review(
                frame,
                frame.area(),
                &store,
                &[],
                &burin_tui_render::review::ReviewViewState::default(),
                &config,
            )
        })
        .unwrap();
        let buffer = term.backend().buffer();
        let mut row = String::new();
        let mut x = 1;
        while x < 63 {
            let symbol = buffer[(x, 1)].symbol();
            row.push_str(symbol);
            x += UnicodeWidthStr::width(symbol).max(1) as u16;
        }
        let expected = if locale() == Locale::Ru {
            format!("Файлы: {count}")
        } else {
            expected_message("Files: {count}", "{count}", count)
        };
        assert_eq!(compact(&row), compact(&expected));
        assert_eq!(store.len(), count);
    }
    for (old, new, source) in [
        (
            "RAW {x} 100%",
            "RAW {x} 100%\n",
            "added missing trailing newline",
        ),
        ("RAW {x} 100%\n", "RAW {x} 100%", "removed trailing newline"),
    ] {
        let diff = diff_preview_for_tool_input(
            "edit",
            &serde_json::json!({"path":"RAW_PATH", "old_string":old, "new_string":new}),
            |_| None,
        )
        .unwrap();
        assert_eq!(
            diff.unified_diff,
            burin_tui_util::localization::translate(source)
        );
    }
    println!("COUNTED_DISPLAY_REACHED counts=1,2,5,21 owners=10 newline=2 raw=true");
}

#[test]
fn localized_approval_controls_render_and_preserve_decisions() {
    if std::env::var_os("BURIN_TEST_LOCALIZED_CONTROLS").is_some() {
        localized_controls_child();
        return;
    }
    for (identifier, expected) in [
        ("en", "En"),
        ("es-ES", "Es"),
        ("fr-CA", "Fr"),
        ("de_DE.UTF-8", "De"),
        ("pt_BR", "PtBr"),
        ("it", "It"),
        ("ja", "Ja"),
        ("ko", "Ko"),
        ("zh-CN", "ZhHans"),
        ("zh-Hans", "ZhHans"),
        ("ru-RU", "Ru"),
        ("zh-SG", "ZhHans"),
        ("zh-TW", "En"),
        ("zh-Hant", "En"),
        ("zh_HK.UTF-8", "En"),
        ("zh-MO", "En"),
        ("zh-Hans-TW", "ZhHans"),
        ("zh-Hans-HK", "ZhHans"),
        ("zh-Hans-MO", "ZhHans"),
        ("ZH_hans_TW.UTF-8@euro", "ZhHans"),
        ("zh-Hant-CN", "En"),
        ("zh-Hant-SG", "En"),
        ("zh-CN-u-hant", "ZhHans"),
        ("zh-x-hant-tw", "ZhHans"),
        ("zh-Hans-TW-u-hant", "ZhHans"),
        ("zh-TW-u-hans", "En"),
        ("zh-HK-x-hans", "En"),
        ("zh-Latn-CN", "En"),
        ("zh-Latn", "En"),
        ("zh-Latn-TW", "En"),
        ("unsupported", "En"),
    ] {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "localized_approval_controls_render_and_preserve_decisions",
                "--nocapture",
            ])
            .env("BURIN_LOCALE", identifier)
            .env("BURIN_TEST_EXPECTED_LOCALE", expected)
            .env("BURIN_TEST_LOCALIZED_CONTROLS", "1")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{identifier}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("LOCALIZED_CONTROLS_REACHED"));
    }
}

fn localized_controls_child() {
    assert_eq!(
        std::env::var("BURIN_TEST_LOCALIZED_CONTROLS").as_deref(),
        Ok("1")
    );
    assert_eq!(
        format!("{:?}", locale()),
        std::env::var("BURIN_TEST_EXPECTED_LOCALE").unwrap()
    );
    let request = ApprovalRequest::with_local_decision_options(
        "request-unchanged",
        "run",
        "UNTRANSLATED_USER_DATA",
    );
    let mut state = ApprovalState::new();
    state.move_up();
    let approved = state.selected_option(&request).unwrap();
    assert_eq!(approved.id, "approve");
    assert_eq!(
        approval::decision_response(&request, &approved.id).unwrap()["approved"],
        true
    );
    state.move_down(request.options.len());
    state.move_down(request.options.len());
    let denied = state.selected_option(&request).unwrap();
    assert_eq!(denied.id, "deny");
    let response = approval::decision_response(&request, &denied.id).unwrap();
    assert_eq!(response["request_id"], "request-unchanged");
    assert_eq!(response["approved"], false);
    if locale() != Locale::En {
        assert_ne!(request.options[0].label, "Approve");
        assert_ne!(request.options[2].label, "Deny");
    }
    for (width, height) in [(120, 50), (80, 30), (40, 18), (20, 8)] {
        let mut term = terminal(width, height);
        term.draw(|frame| {
            approval::render(
                frame,
                frame.area(),
                &request,
                &state,
                true,
                &RenderConfig::default(),
            )
        })
        .unwrap();
        let buffer = term.backend().buffer();
        let mut rendered = String::new();
        for y in 0..height {
            let mut x = 0;
            while x < width {
                let symbol = buffer[(x, y)].symbol();
                rendered.push_str(symbol);
                x += UnicodeWidthStr::width(symbol).max(1) as u16;
            }
            rendered.push('\n');
        }
        if width >= 80 {
            assert!(rendered.contains(&request.options[0].label));
            assert!(rendered.contains(&request.options[2].label));
            assert!(rendered.contains("UNTRANSLATED_USER_DATA"));
        }
    }
    let stopped = spend::stop_card_request(
        BudgetCeilingFacts {
            kind: Some("llm_cost_usd".to_string()),
            spent_usd: Some(1.05),
            ..Default::default()
        },
        SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        },
    );
    assert!(stopped.action_summary.contains("$1.05"));
    assert!(stopped.action_summary.contains("$1.00"));
    assert!(stopped.options[2].label.contains("$2.00"));
    if locale() != Locale::En {
        assert_ne!(stopped.options[2].label, "Raise cap to $2.00 & continue");
    }
    assert_eq!(stopped.options[2].id, spend::STOP_CARD_RAISE);
    println!("LOCALIZED_CONTROLS_REACHED");
}
