//! `sandbox probe` — what the agent's own confinement lets a command reach.

use std::io::Read;
use std::path::Path;

use anyhow::{anyhow, Context, Result};
use burin_tui_engine::{
    probe_agent_sandbox, unmeasured_agent_sandbox_probe, BudgetConfig, EngineConfig,
    SandboxProbeCheck, SandboxProbeRequest,
};
use burin_tui_permissions::permission_policy::{workspace_trust_denies_mutations, TrustLevel};
use serde_json::Value;

use crate::cli::{SandboxAction, SandboxArgs, SandboxProbeArgs};

/// `sandbox probe|approve-project|revoke-project`.
///
/// The probe's typed report goes to stdout for programs; its summary goes to
/// stderr as plain lines for the person who asked why the agent cannot see a
/// tool. Approval is the person's own act on their own policy file.
pub fn run_sandbox(
    project_root: &str,
    args: &SandboxArgs,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    match &args.action {
        SandboxAction::Probe(probe) => {
            // The probe accepts arbitrary argv, so it needs the agent's
            // workspace trust decision before it can spawn the confined child.
            if !probe.python_environment
                && workspace_trust_denies_mutations(project_root, explicit_trust)
            {
                return Err(anyhow!(
                    "[permission] sandbox probe runs commands; acknowledge this workspace with --trust-workspace"
                ));
            }
            run_sandbox_probe(project_root, probe)
        }
        SandboxAction::ApproveProject => {
            burin_tui_engine::approve_project_sandbox_policy(Path::new(project_root))
        }
        SandboxAction::RevokeProject(revoke) => burin_tui_engine::revoke_project_sandbox_policy(
            Path::new(project_root),
            revoke.sha256.as_deref(),
        ),
    }
}

fn run_sandbox_probe(project_root: &str, args: &SandboxProbeArgs) -> Result<Value> {
    if args.python_environment {
        let engine = EngineConfig::from_process_with_budget_sandbox_profile_and_mode(
            project_root,
            BudgetConfig::default(),
            args.sandbox_profile.as_deref(),
            &args.mode,
        )?;
        let startup = engine.python_environment_startup();
        if let Some(notice) = startup.as_ref().and_then(|check| check.notice()) {
            eprintln!("{notice}");
        }
        return Ok(startup
            .map(|check| check.report())
            .unwrap_or_else(burin_tui_engine::PythonEnvironmentStartup::not_present_report));
    }
    let request = probe_request(args)?;
    let project_root = Path::new(project_root);
    let report = match EngineConfig::from_process_with_budget_sandbox_profile_and_mode(
        project_root,
        BudgetConfig::default(),
        args.sandbox_profile.as_deref(),
        &args.mode,
    ) {
        Ok(engine) => probe_agent_sandbox(&engine, project_root, &request),
        // The host refused the agent's configuration, most often because it
        // cannot install the confinement. That is an answer about the host,
        // not about any path, so nothing is reported as visible or not.
        Err(error) => unmeasured_agent_sandbox_probe(project_root, &request, &format!("{error:#}")),
    };
    for line in report["summary"].as_array().into_iter().flatten() {
        if let Some(line) = line.as_str() {
            eprintln!("{line}");
        }
    }
    Ok(report)
}

/// The checks, from `--input` JSON or from one command plus `--path` flags.
fn probe_request(args: &SandboxProbeArgs) -> Result<SandboxProbeRequest> {
    if let Some(input) = &args.input {
        let text = if input == "-" {
            let mut text = String::new();
            std::io::stdin()
                .read_to_string(&mut text)
                .context("[usage] reading the probe request from stdin")?;
            text
        } else {
            std::fs::read_to_string(input)
                .with_context(|| format!("[usage] reading the probe request from {input}"))?
        };
        return serde_json::from_str(&text)
            .map_err(|error| anyhow!("[usage] the probe request is not valid: {error}"));
    }
    if args.command.is_empty() && args.paths.is_empty() {
        return Err(anyhow!(
            "[usage] give a command after `--`, one or more `--path`, or `--input`"
        ));
    }
    Ok(SandboxProbeRequest {
        checks: vec![SandboxProbeCheck {
            id: "probe".to_string(),
            argv: args.command.clone(),
            paths: args.paths.clone(),
            env: Default::default(),
            timeout_ms: None,
        }],
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_untrusted_workspace_cannot_execute_a_probe_command() {
        let project = tempfile::tempdir().expect("project");
        let marker = project.path().join("probe-command-ran");
        let args = SandboxArgs {
            action: SandboxAction::Probe(SandboxProbeArgs {
                mode: String::new(),
                python_environment: false,
                sandbox_profile: None,
                input: None,
                paths: vec![],
                command: vec![
                    "sh".into(),
                    "-c".into(),
                    format!("touch {}", marker.display()),
                ],
            }),
        };
        let error = run_sandbox(project.path().to_str().unwrap(), &args, None)
            .expect_err("untrusted command must be refused");
        assert!(error.to_string().contains("--trust-workspace"));
        assert!(!marker.exists(), "the probe command must not run");
    }
}
