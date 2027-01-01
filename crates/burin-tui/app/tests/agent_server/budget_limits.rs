use super::*;

#[test]
fn serve_refuses_malformed_spend_limits_before_readiness() {
    for variable in ["BURIN_SPEND_LIMIT_USD", "BURIN_SPEND_LIMIT_TOKENS"] {
        let scratch = tempfile::tempdir().unwrap();
        let project = scratch.path().join("project");
        let home = scratch.path().join("home");
        fs::create_dir_all(&project).unwrap();
        fs::create_dir(&home).unwrap();
        fs::write(
            home.join("config.json"),
            json!({
                "privacy": {"inferenceReach":"anyHosted", "allowTrainingDiscounts":false},
                "hostedProviderDisclosure":["anthropic"],
                "agent":{"spendingLimits":{"maxCostUsd":0.10}}
            })
            .to_string(),
        )
        .unwrap();
        let pipeline = make_pipeline_dir(&project).join("mode/auto.harn");
        let harn = fake_harn(scratch.path(), "exit 0");
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let bind = listener.local_addr().unwrap().to_string();
        drop(listener);
        let mut server = ServerProcess(
            burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
                .args(["headless", "--print-json", "--project"])
                .arg(&project)
                .args(["serve", "--bind", &bind, "--pipeline"])
                .arg(&pipeline)
                .env("BURIN_HARN_BINARY", &harn)
                .env("BURIN_HOME", &home)
                .env_remove("BURIN_SPEND_LIMIT_USD")
                .env_remove("BURIN_SPEND_LIMIT_TOKENS")
                .env(variable, "not-a-number")
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let stdout = server.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        let reader = thread::spawn(move || {
            let mut text = String::new();
            BufReader::new(stdout).read_line(&mut text).unwrap();
            tx.send(text).unwrap();
        });
        let banner = rx
            .recv_timeout(Duration::from_secs(35))
            .expect("startup must either refuse or report readiness");
        assert!(
            banner.is_empty(),
            "invalid {variable} advertised readiness: {banner}"
        );
        let deadline = Instant::now() + Duration::from_secs(5);
        let status = loop {
            if let Some(status) = server.try_wait().unwrap() {
                break status;
            }
            assert!(Instant::now() < deadline, "refused server did not exit");
            thread::sleep(Duration::from_millis(10));
        };
        reader.join().unwrap();
        let mut error = String::new();
        server
            .stderr
            .take()
            .unwrap()
            .read_to_string(&mut error)
            .unwrap();
        assert!(!status.success(), "invalid {variable} was accepted");
        assert!(
            error.contains(variable),
            "wrong refusal for {variable}: {error}"
        );
        assert!(!project.join(".burin/local-agent-server.json").exists());
        assert!(
            TcpListener::bind(&bind).is_ok(),
            "refused server left its port open"
        );
    }
}
