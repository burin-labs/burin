//! Interactive and headless command projection for worktree lifecycle state.

use std::path::Path;

use serde_json::{json, Value};

use super::{
    default_plan, load_or_create_default, load_plan, load_receipts, plan_path, receipt_path,
    run_phase, validate_plan, write_plan, LifecycleCommandOutput, LifecycleCommandReceipt,
    LifecycleCommandSummary, LifecycleDoctorReport, LifecycleRunReport, PlanMutation,
    WorktreeLifecycleCommand, WorktreeLifecyclePhase, WorktreeLifecyclePlan,
    DEFAULT_SETUP_TIMEOUT_SECONDS, DEFAULT_TEARDOWN_TIMEOUT_SECONDS,
};

pub fn run_worktree_lifecycle_command(
    project_root: &Path,
    args: &[String],
) -> Result<String, String> {
    Ok(run_worktree_lifecycle_command_output_with_display(project_root, args, true)?.text)
}

pub fn run_worktree_lifecycle_command_value(
    project_root: &Path,
    args: &[String],
) -> Result<Value, String> {
    let output = run_worktree_lifecycle_command_output(project_root, args)?;
    let mut value = json!({
        "kind": "env.lifecycle",
        "action": output.action,
        "text": output.text,
    });
    if let (Some(target), Value::Object(data)) = (value.as_object_mut(), output.data) {
        target.extend(data);
    }
    Ok(value)
}

pub fn run_worktree_lifecycle_command_output(
    project_root: &Path,
    args: &[String],
) -> Result<LifecycleCommandOutput, String> {
    run_worktree_lifecycle_command_output_with_display(project_root, args, false)
}

fn run_worktree_lifecycle_command_output_with_display(
    project_root: &Path,
    args: &[String],
    localized: bool,
) -> Result<LifecycleCommandOutput, String> {
    let action = args.first().map(String::as_str).unwrap_or("show");
    match action {
        "show" | "status" => {
            let plan = load_or_create_default(project_root)?;
            let text = render_plan_with_display(project_root, &plan, localized);
            Ok(command_output(
                "show",
                text,
                json!({
                    "planPath": plan_path(project_root).display().to_string(),
                    "receiptPath": receipt_path(project_root).display().to_string(),
                    "plan": plan,
                }),
            ))
        }
        "init" => {
            let path = plan_path(project_root);
            let existed = path.exists();
            let plan = load_or_create_default(project_root)?;
            let status = if existed { "already exists" } else { "created" };
            let text = if localized {
                let plan = render_plan_with_display(project_root, &plan, true);
                if existed {
                    localized_format!(
                        "Worktree lifecycle plan already exists: {path}\n\n{plan}",
                        path = path.display(),
                        plan = plan
                    )
                } else {
                    localized_format!(
                        "Worktree lifecycle plan created: {path}\n\n{plan}",
                        path = path.display(),
                        plan = plan
                    )
                }
            } else {
                format!(
                    "Worktree lifecycle plan {status}: {}\n\n{}",
                    path.display(),
                    render_plan(project_root, &plan)
                )
            };
            Ok(command_output(
                "init",
                text,
                json!({
                    "planPath": path.display().to_string(),
                    "receiptPath": receipt_path(project_root).display().to_string(),
                    "planExists": true,
                    "created": !existed,
                    "plan": plan,
                }),
            ))
        }
        "refresh" => {
            let force = parse_refresh_force(&args[1..])?;
            let plan = default_plan(project_root);
            let path = plan_path(project_root);
            if path.exists() && !force {
                let existing = load_plan(project_root)?;
                if existing != plan {
                    return Err(format!(
                        "Refusing to replace the existing worktree lifecycle plan because it differs from the detected defaults. Review {} or rerun `/env lifecycle refresh --force` to replace it explicitly.",
                        path.display(),
                    ));
                }
            }
            write_plan(project_root, &plan, PlanMutation::Refresh)?;
            let outcome = if force {
                "Replaced worktree lifecycle plan (--force)"
            } else {
                "Refreshed worktree lifecycle plan"
            };
            let text = if localized {
                let plan = render_plan_with_display(project_root, &plan, true);
                if force {
                    localized_format!(
                        "Replaced worktree lifecycle plan (--force): {path}\n\n{plan}",
                        path = path.display(),
                        plan = plan
                    )
                } else {
                    localized_format!(
                        "Refreshed worktree lifecycle plan: {path}\n\n{plan}",
                        path = path.display(),
                        plan = plan
                    )
                }
            } else {
                format!(
                    "{outcome}: {}\n\n{}",
                    path.display(),
                    render_plan(project_root, &plan)
                )
            };
            Ok(command_output(
                "refresh",
                text,
                json!({
                    "planPath": plan_path(project_root).display().to_string(),
                    "receiptPath": receipt_path(project_root).display().to_string(),
                    "forced": force,
                    "plan": plan,
                }),
            ))
        }
        "path" => Ok(command_output(
            "path",
            plan_path(project_root).display().to_string(),
            json!({ "planPath": plan_path(project_root).display().to_string() }),
        )),
        "receipt-path" | "receipts-path" => Ok(command_output(
            "receipt-path",
            receipt_path(project_root).display().to_string(),
            json!({ "receiptPath": receipt_path(project_root).display().to_string() }),
        )),
        "doctor" | "diagnose" => {
            let report = lifecycle_doctor_report(project_root)?;
            Ok(command_output(
                "doctor",
                render_doctor_report(&report),
                json!({ "doctor": report }),
            ))
        }
        "receipts" | "runs" => {
            let limit = receipt_limit(&args[1..])?;
            let receipts = load_receipts(project_root)?;
            let shown = limited_receipts(&receipts, limit);
            Ok(command_output(
                "receipts",
                render_receipts(project_root, &receipts, limit),
                json!({
                    "receiptPath": receipt_path(project_root).display().to_string(),
                    "limit": limit,
                    "totalReceipts": receipts.len(),
                    "receipts": shown,
                }),
            ))
        }
        "run-setup" | "setup" => {
            let report = run_phase(project_root, None, WorktreeLifecyclePhase::Setup)?;
            Ok(command_output(
                "run-setup",
                render_run_report(&report),
                run_report_value(&report),
            ))
        }
        "run-teardown" | "teardown" => {
            let report = run_phase(project_root, None, WorktreeLifecyclePhase::Teardown)?;
            Ok(command_output(
                "run-teardown",
                render_run_report(&report),
                run_report_value(&report),
            ))
        }
        _ => Err(lifecycle_usage()),
    }
}

pub fn lifecycle_doctor_report(project_root: &Path) -> Result<LifecycleDoctorReport, String> {
    let path = plan_path(project_root);
    let plan_exists = path.exists();
    let plan = if plan_exists {
        load_plan(project_root)?
    } else {
        default_plan(project_root)
    };
    let receipts = load_receipts(project_root)?;
    let latest_setup = receipts
        .iter()
        .rev()
        .find(|receipt| receipt.phase == WorktreeLifecyclePhase::Setup.as_str())
        .cloned();
    let latest_teardown = receipts
        .iter()
        .rev()
        .find(|receipt| receipt.phase == WorktreeLifecyclePhase::Teardown.as_str())
        .cloned();

    Ok(LifecycleDoctorReport {
        plan_path: path.display().to_string(),
        receipt_path: receipt_path(project_root).display().to_string(),
        plan_exists,
        receipt_count: receipts.len(),
        enabled: plan.enabled,
        setup_on_create: plan.setup_on_create,
        teardown_on_remove: plan.teardown_on_remove,
        setup_commands: command_summary(&plan.setup_commands),
        teardown_commands: command_summary(&plan.teardown_commands),
        validation_errors: validate_plan(&plan),
        latest_setup,
        latest_teardown,
    })
}

#[must_use]
pub fn render_plan(project_root: &Path, plan: &WorktreeLifecyclePlan) -> String {
    render_plan_with_display(project_root, plan, false)
}

fn render_plan_with_display(
    project_root: &Path,
    plan: &WorktreeLifecyclePlan,
    localized: bool,
) -> String {
    let mut lines = vec![
        if localized {
            localized_format!("Worktree lifecycle: {}", plan_path(project_root).display())
        } else {
            format!("Worktree lifecycle: {}", plan_path(project_root).display())
        },
        format!(
            "enabled={}, setup_on_create={}, teardown_on_remove={}",
            plan.enabled, plan.setup_on_create, plan.teardown_on_remove
        ),
        String::new(),
    ];
    append_command_lines(
        &mut lines,
        "Setup",
        &plan.setup_commands,
        DEFAULT_SETUP_TIMEOUT_SECONDS,
        localized,
    );
    lines.push(String::new());
    append_command_lines(
        &mut lines,
        "Teardown",
        &plan.teardown_commands,
        DEFAULT_TEARDOWN_TIMEOUT_SECONDS,
        localized,
    );
    lines.join("\n")
}

#[must_use]
pub fn render_doctor_report(report: &LifecycleDoctorReport) -> String {
    let plan_status = if report.plan_exists {
        crate::localization::translate("exists")
    } else {
        crate::localization::translate("not created")
    };
    let mut lines = vec![
        crate::localization::translate("Worktree lifecycle doctor").to_string(),
        localized_format!(
            "Plan: {} ({plan_status})",
            report.plan_path,
            plan_status = plan_status
        ),
        localized_format!(
            "Lifecycle: {settings}",
            settings = format!(
                "enabled={}, setup_on_create={}, teardown_on_remove={}",
                report.enabled, report.setup_on_create, report.teardown_on_remove
            )
        ),
        localized_format!(
            "Setup: {} enabled / {} total",
            report.setup_commands.enabled,
            report.setup_commands.total
        ),
        localized_format!(
            "Teardown: {} enabled / {} total",
            report.teardown_commands.enabled,
            report.teardown_commands.total
        ),
        localized_format!(
            "Receipts: {} ({} receipt(s))",
            report.receipt_path,
            report.receipt_count
        ),
        format_latest_receipt("Latest setup", report.latest_setup.as_ref()),
        format_latest_receipt("Latest teardown", report.latest_teardown.as_ref()),
    ];

    if report.validation_errors.is_empty() {
        lines.push(crate::localization::translate("Validation: ok").to_string());
    } else {
        lines.push(crate::localization::translate("Validation: failed").to_string());
        for error in &report.validation_errors {
            lines.push(format!("  - {error}"));
        }
    }
    if !report.plan_exists {
        lines.push(
            crate::localization::translate(
                "Next: run /env lifecycle init to write the editable plan.",
            )
            .to_string(),
        );
    }
    lines.join("\n")
}

#[must_use]
pub fn render_receipts(
    project_root: &Path,
    receipts: &[LifecycleCommandReceipt],
    limit: usize,
) -> String {
    let mut lines = vec![localized_format!(
        "Worktree lifecycle receipts: {}",
        receipt_path(project_root).display()
    )];
    if receipts.is_empty() {
        lines.push(crate::localization::translate("No lifecycle receipts yet.").to_string());
        return lines.join("\n");
    }
    for receipt in limited_receipts(receipts, limit) {
        lines.push(localized_format!(
            "  [{} {}] {} (exit {}, {}ms)",
            receipt.phase,
            if receipt.is_successful() {
                "ok"
            } else {
                crate::localization::translate("failed")
            },
            receipt.label,
            receipt.exit_code,
            receipt.duration_ms
        ));
        let output = receipt.output.trim();
        if !output.is_empty() {
            lines.push(format!("    {}", single_line(output)));
        }
    }
    lines.join("\n")
}

#[must_use]
pub fn render_run_report(report: &LifecycleRunReport) -> String {
    if let Some(reason) = &report.skipped_reason {
        return localized_format!(
            "{} skipped: {reason}",
            title_case(report.phase.as_str()),
            reason = reason
        );
    }
    let mut lines = vec![localized_format!(
        "{} ran {} command(s).",
        title_case(report.phase.as_str()),
        report.receipts.len()
    )];
    for receipt in &report.receipts {
        let status = if receipt.is_successful() {
            "ok"
        } else {
            crate::localization::translate("failed")
        };
        lines.push(localized_format!(
            "  [{status}] {} (exit {}, {}ms)",
            receipt.label,
            receipt.exit_code,
            receipt.duration_ms,
            status = status
        ));
        let output = receipt.output.trim();
        if !output.is_empty() {
            lines.push(format!("    {}", single_line(output)));
        }
    }
    if let Some(summary) = report.failure_summary() {
        lines.push(localized_format!("Failure: {summary}", summary = summary));
    }
    lines.join("\n")
}

fn append_command_lines(
    lines: &mut Vec<String>,
    title: &str,
    commands: &[WorktreeLifecycleCommand],
    default_timeout: u64,
    localized: bool,
) {
    lines.push(if localized {
        let title = crate::localization::translate(title);
        if commands.len() == 1 {
            localized_format!("{title} ({} command)", commands.len(), title = title)
        } else {
            localized_format!("{title} ({} commands)", commands.len(), title = title)
        }
    } else {
        format!("{title} ({} command(s))", commands.len())
    });
    if commands.is_empty() {
        lines.push(
            if localized {
                crate::localization::translate("  none")
            } else {
                "  none"
            }
            .to_string(),
        );
        return;
    }
    for command in commands {
        let status = if command.enabled { "on" } else { "off" };
        let timeout = if command.timeout_seconds == 0 {
            default_timeout
        } else {
            command.timeout_seconds
        };
        lines.push(if localized {
            if command.enabled {
                localized_format!(
                    "  [enabled] {label} - {command} (cwd {directory}, {timeout}s)",
                    label = command.label,
                    command = single_line(&command.command),
                    directory = command.working_directory,
                    timeout = timeout
                )
            } else {
                localized_format!(
                    "  [disabled] {label} - {command} (cwd {directory}, {timeout}s)",
                    label = command.label,
                    command = single_line(&command.command),
                    directory = command.working_directory,
                    timeout = timeout
                )
            }
        } else {
            format!(
                "  [{status}] {} - {} (cwd {}, {}s)",
                command.label,
                single_line(&command.command),
                command.working_directory,
                timeout
            )
        });
    }
}

fn command_output(action: &str, text: String, data: Value) -> LifecycleCommandOutput {
    LifecycleCommandOutput {
        action: action.to_string(),
        text,
        data,
    }
}

fn command_summary(commands: &[WorktreeLifecycleCommand]) -> LifecycleCommandSummary {
    let enabled = commands.iter().filter(|command| command.enabled).count();
    LifecycleCommandSummary {
        total: commands.len(),
        enabled,
        disabled: commands.len().saturating_sub(enabled),
    }
}

fn format_latest_receipt(label: &str, receipt: Option<&LifecycleCommandReceipt>) -> String {
    let Some(receipt) = receipt else {
        return localized_format!("{label}: none", label = label);
    };
    let status = if receipt.is_successful() {
        "ok"
    } else {
        crate::localization::translate("failed")
    };
    localized_format!(
        "{label}: [{status}] {} (exit {}, {}ms)",
        receipt.label,
        receipt.exit_code,
        receipt.duration_ms,
        label = label,
        status = status
    )
}

fn receipt_limit(args: &[String]) -> Result<usize, String> {
    let mut limit = 5;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--limit" | "-n" => {
                let Some(raw) = args.get(index + 1) else {
                    return Err(lifecycle_usage());
                };
                limit = raw
                    .parse::<usize>()
                    .ok()
                    .filter(|value| *value > 0)
                    .ok_or_else(lifecycle_usage)?;
                index += 2;
            }
            _ => return Err(lifecycle_usage()),
        }
    }
    Ok(limit)
}

fn limited_receipts(
    receipts: &[LifecycleCommandReceipt],
    limit: usize,
) -> Vec<LifecycleCommandReceipt> {
    receipts.iter().rev().take(limit).cloned().collect()
}

fn run_report_value(report: &LifecycleRunReport) -> Value {
    json!({
        "phase": report.phase.as_str(),
        "successful": report.is_successful(),
        "skippedReason": &report.skipped_reason,
        "failureSummary": report.failure_summary(),
        "receipts": &report.receipts,
    })
}

fn lifecycle_usage() -> String {
    "Usage: /env lifecycle [show|doctor|init|refresh [--force]|path|receipt-path|receipts [--limit <n>]|run-setup|run-teardown]".to_string()
}

fn parse_refresh_force(args: &[String]) -> Result<bool, String> {
    match args {
        [] => Ok(false),
        [flag] if flag == "--force" => Ok(true),
        _ => Err(lifecycle_usage()),
    }
}

fn single_line(value: &str) -> String {
    let line = value.split_whitespace().collect::<Vec<_>>().join(" ");
    const MAX_LEN: usize = 180;
    if line.chars().count() > MAX_LEN {
        let truncated = line.chars().take(MAX_LEN).collect::<String>();
        format!("{truncated}...")
    } else {
        line
    }
}

fn title_case(value: &str) -> String {
    let mut chars = value.chars();
    match chars.next() {
        Some(first) => format!("{}{}", first.to_ascii_uppercase(), chars.as_str()),
        None => String::new(),
    }
}
