use std::process::Command;

use burin_tui_app::{core::App, view};
use burin_tui_render::RenderConfig;
use burin_tui_state::StatusLineDetail;
use burin_tui_util::localization::{locale, translate, Locale};

#[test]
fn composer_and_keyboard_hints_use_the_interface_language() {
    if std::env::var_os("BURIN_COMPOSER_HINTS_CHILD").is_none() {
        for (identifier, expected) in [
            ("en", Locale::En),
            ("es", Locale::Es),
            ("fr", Locale::Fr),
            ("de", Locale::De),
            ("pt-BR", Locale::PtBr),
            ("it", Locale::It),
            ("ja", Locale::Ja),
            ("ko", Locale::Ko),
            ("zh-Hans", Locale::ZhHans),
            ("ru", Locale::Ru),
        ] {
            let home = tempfile::tempdir().unwrap();
            let output = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "composer_and_keyboard_hints_use_the_interface_language",
                    "--nocapture",
                ])
                .env("BURIN_COMPOSER_HINTS_CHILD", "1")
                .env("BURIN_LOCALE", identifier)
                .env("BURIN_COMPOSER_EXPECTED_LOCALE", format!("{expected:?}"))
                .env("BURIN_HOME", home.path())
                .env("BURIN_TUI_CONFIG_DIR", home.path())
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{identifier}: {}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(String::from_utf8_lossy(&output.stdout)
                .contains("COMPOSER_HINTS_REACHED widths=3 details=2"));
        }
        return;
    }

    assert_eq!(
        format!("{:?}", locale()),
        std::env::var("BURIN_COMPOSER_EXPECTED_LOCALE").unwrap()
    );
    if locale() != Locale::En {
        assert_ne!(translate("ctrl+t: density"), "ctrl+t: density");
    }
    let app = App::new();
    let model = app.view();
    for detail in [StatusLineDetail::Standard, StatusLineDetail::Simplified] {
        let config = RenderConfig::default().with_status_line_detail(detail);
        for width in [24, 80, 240] {
            let mut terminal = burin_tui_util::test_backend::terminal(width, 12);
            terminal
                .draw(|frame| {
                    view::draw(frame, &model, &config);
                })
                .unwrap();
            if width != 240 {
                continue;
            }
            let screen = terminal.backend().to_string();
            for source in [
                "Type a task, or / for commands…",
                "enter: send",
                "ctrl+c: quit",
                "esc: cancel",
            ] {
                let translated = translate(source);
                if locale() != Locale::En {
                    assert_ne!(translated, source, "missing catalog entry for {source}");
                }
                assert!(
                    screen.contains(translated),
                    "missing {translated}:\n{screen}"
                );
            }
            assert_eq!(
                screen.contains(translate("ctrl+t: density")),
                detail == StatusLineDetail::Standard,
                "{screen}"
            );
        }
    }
    println!("COMPOSER_HINTS_REACHED widths=3 details=2");
}
