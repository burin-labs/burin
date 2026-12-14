use super::*;

#[test]
fn parser_help_hides_internal_commands() {
    for enabled in [false, true] {
        let mut command = Cli::command_with_visibility(|_| enabled);
        command.build();
        let root = command.render_long_help().to_string();
        assert!(root.contains("agent"));
        assert!(!root.contains("merge-captain"));
    }
    let release = Cli::release_command();
    assert!(release
        .find_subcommand("merge-captain")
        .unwrap()
        .is_hide_set());
}

#[test]
fn agent_read_root_is_repeatable_and_not_global() {
    let cli = Cli::try_parse_from([
        "burin headless",
        "agent",
        "--read-root",
        "../docs",
        "--read-root",
        "/opt/reference",
        "--task",
        "read",
    ])
    .unwrap();
    let Command::Agent(args) = cli.command else {
        panic!("agent");
    };
    assert_eq!(args.read_roots, ["../docs", "/opt/reference"]);
    assert!(Cli::try_parse_from(["burin headless", "scan", "--read-root", "../docs"]).is_err());
}
