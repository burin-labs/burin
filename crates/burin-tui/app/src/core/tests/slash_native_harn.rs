use super::*;
use burin_tui_engine::ChannelTransport;

#[cfg(unix)]
#[test]
fn slash_native_harn_commands_reuse_headless_argument_mapping() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (fake_harn, args_path, _input_path) = fake_harn_capture_script(
        temp.path(),
        r#"{"schemaVersion":1,"ok":true,"data":{"ok":true,"marker":8},"error":null,"warnings":[]}"#,
    );
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    std::env::set_var("BURIN_HARN_BINARY", &fake_harn);

    let cases: &[(&str, &[&str])] = &[
        ("/persona", &["persona", "list", "--json"]),
        (
            "/persona disable merge_captain",
            &["persona", "disable", "merge_captain", "--json"],
        ),
        (
            "/persona tick merge_captain",
            &["persona", "tick", "merge_captain", "--json"],
        ),
        (
            "/persona trigger merge_captain fixture.json",
            &[
                "persona",
                "trigger",
                "merge_captain",
                "fixture.json",
                "--json",
            ],
        ),
        (
            "/persona spend merge_captain --usd 1.25",
            &[
                "persona",
                "spend",
                "merge_captain",
                "--usd",
                "1.25",
                "--json",
            ],
        ),
        ("/merge-captain sweep", &["merge-captain", "run", "--once"]),
    ];

    for (input, expected_argv) in cases {
        let _ = std::fs::remove_file(&args_path);

        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(repo_root.to_string_lossy().into_owned());
        let notice = run_command(&mut app, &transport, input)
            .unwrap_or_else(|error| panic!("{input} errored: {error}"))
            .expect("notice");
        assert!(notice.contains("marker"), "{input} notice: {notice}");

        let argv = std::fs::read_to_string(&args_path)
            .expect("argv capture")
            .lines()
            .map(str::to_string)
            .collect::<Vec<_>>();
        let expected = expected_argv
            .iter()
            .map(|arg| arg.to_string())
            .collect::<Vec<_>>();
        assert_eq!(argv, expected, "{input}");
    }
}
