//! Exercise the shipped parser and product locale precedence without a model call.

mod common;

use std::process::Output;

fn run(locale: &str, args: &[&str]) -> Output {
    let project = tempfile::tempdir().unwrap();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .args(args)
        .current_dir(project.path())
        .env("BURIN_LOCALE", locale)
        .env("LC_ALL", "en_US.UTF-8")
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir());
    common::with_hermetic_burin_home(&mut command, project.path());
    common::with_hermetic_harn_roots(&mut command, project.path());
    common::with_hermetic_git_config_block(&mut command);
    command.output().expect("run Burin CLI")
}

#[test]
fn selected_product_language_reaches_interactive_and_headless_help() {
    for (locale, usage) in [
        ("en", "Usage"),
        ("es", "Uso"),
        ("fr", "Utilisation"),
        ("de", "Verwendung"),
        ("pt-BR", "Uso"),
        ("it", "Uso"),
        ("ja", "使い方"),
        ("ko", "사용법"),
        ("zh-Hans", "用法"),
        ("ru", "Использование"),
        ("zh-Hans-TW", "用法"),
        ("zh-Hant-CN", "Usage"),
        ("zh-Latn-CN", "Usage"),
        ("zh-CN-x-hant", "用法"),
    ] {
        for args in [
            vec!["--help"],
            vec!["headless", "--help"],
            vec!["headless", "agent", "--help"],
        ] {
            let output = run(locale, &args);
            assert!(output.status.success(), "{locale} {args:?}: {output:?}");
            let text = String::from_utf8(output.stdout).unwrap();
            assert!(text.contains(usage), "{locale} {args:?}: {text}");
            assert!(
                text.contains("burin"),
                "must measure populated help: {text}"
            );
            if args.len() == 1 {
                assert!(text.contains("--continue [SESSION_ID]"));
                assert!(text.contains("burin headless <SUBCOMMAND> [ARGS]"));
            } else {
                assert!(text.contains("--help"));
            }
        }
    }
}

#[test]
fn language_selection_preserves_structured_help_and_error_contracts() {
    for args in [
        vec!["headless", "--print-json", "help"],
        vec!["headless", "--print-json", "--not-a-burin-option"],
    ] {
        let english = run("en", &args);
        let japanese = run("ja", &args);
        assert_eq!(english.status.code(), japanese.status.code());
        let value: serde_json::Value = serde_json::from_slice(&english.stdout)
            .expect("canonical structured command returned JSON");
        assert!(
            !value.is_null(),
            "must measure a populated structured response"
        );
        assert_eq!(english.stdout, japanese.stdout, "{args:?}");
    }
}

#[test]
fn interactive_argument_errors_localize_without_interpreting_values_or_the_sentinel() {
    use burin_tui_util::localization::Locale;
    for (locale, language, usage) in [
        ("en", Locale::En, "Usage"),
        ("es", Locale::Es, "Uso"),
        ("fr", Locale::Fr, "Utilisation"),
        ("de", Locale::De, "Verwendung"),
        ("pt-BR", Locale::PtBr, "Uso"),
        ("it", Locale::It, "Uso"),
        ("ja", Locale::Ja, "使い方"),
        ("ko", Locale::Ko, "사용법"),
        ("zh-Hans", Locale::ZhHans, "用法"),
        ("ru-RU", Locale::Ru, "Использование"),
    ] {
        let raw = "--unknown{0}{arg}{usage}%@100%";
        let output = run(locale, &[raw]);
        assert!(!output.status.success(), "{locale}: {output:?}");
        let error = String::from_utf8(output.stderr).unwrap();
        assert!(
            error.contains(raw) && error.contains(usage),
            "{locale}: {error}"
        );
        if locale != "en" {
            assert!(!error.contains("unknown argument '"), "{locale}: {error}");
        }
        for (arguments, template, flag) in [
            (
                vec!["--acp-url"],
                "{flag} requires a WebSocket URL",
                "--acp-url",
            ),
            (
                vec!["--acp-api-key"],
                "{flag} requires an API key",
                "--acp-api-key",
            ),
            (
                vec!["--continue="],
                "{flag} requires a session ID",
                "--continue",
            ),
        ] {
            let output = run(locale, &arguments);
            assert!(!output.status.success(), "{locale}: {output:?}");
            let expected = language.translate(template).replacen("{flag}", flag, 1);
            assert!(
                String::from_utf8_lossy(&output.stderr).contains(&expected),
                "{locale}: {output:?}"
            );
        }
        let output = run(locale, &["headless", "--", "--print-json"]);
        assert!(!output.status.success(), "{locale}: {output:?}");
        assert!(
            output.stdout.is_empty(),
            "the sentinel keeps --print-json as argument data: {output:?}"
        );
        assert!(
            !output.stderr.is_empty(),
            "{locale}: human parser error must run"
        );
    }
}
