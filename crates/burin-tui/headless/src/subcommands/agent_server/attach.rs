// ============================================================================
// attach
// ============================================================================

use burin_tui_util::local_agent_attach;

/// `attach` entry point — reuses the shared local Agents API client, prints the
/// summary (or JSON), and returns the exit code.
pub fn run_attach(project_root: &str, args: &PassthroughArgs, print_json: bool) -> i32 {
    if args.args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{}", headless_attach_help());
        return exit::OK;
    }
    let _ = print_json;
    let options = match local_agent_attach::parse_attach_options(&args.args) {
        Ok(o) => o,
        Err(error) => {
            eprintln!("{}", strip_usage(&error.to_string()));
            return exit::USAGE;
        }
    };
    match local_agent_attach::run_attach(&options, project_root) {
        Ok(outcome) => {
            if options.json {
                println!("{}", local_agent_attach::attach_json_output(&outcome));
            } else {
                print!("{}", local_agent_attach::format_attach_summary(&outcome));
            }
            attach_exit_code(outcome.submission.as_ref())
        }
        Err(error) => {
            eprintln!("{}", strip_usage(&error.to_string()));
            if error.to_string().contains("[usage]") {
                exit::USAGE
            } else {
                // The TS CLI catch arm returns 2 for any thrown error.
                exit::USAGE
            }
        }
    }
}

fn attach_exit_code(submission: Option<&Value>) -> i32 {
    if local_agent_attach::wait_timed_out(submission) {
        exit::ERROR
    } else {
        exit::OK
    }
}

#[cfg(test)]
mod attach_tests {
    use super::*;

    #[test]
    fn headless_and_slash_attach_help_share_option_wording() {
        let help = headless_attach_help();
        assert!(help.starts_with("Usage: burin headless [--project <path>] attach"));
        assert_eq!(
            help.lines().skip(1).collect::<Vec<_>>(),
            local_agent_attach::attach_help().lines().skip(1).collect::<Vec<_>>(),
        );
    }
}
