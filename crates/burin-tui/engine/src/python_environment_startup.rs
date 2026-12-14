use std::path::PathBuf;

use serde_json::{json, Value};

use crate::{
    add_read_root_command, probe_agent_sandbox, EngineConfig, SandboxProbeCheck,
    SandboxProbeRequest,
};

#[derive(Clone, Debug)]
pub struct PythonEnvironmentStartup {
    path: PathBuf,
    target: PathBuf,
    probe: Value,
}

impl PythonEnvironmentStartup {
    pub fn not_present_report() -> Value {
        json!({"schema": "burin.python_environment_startup.v1", "state": "not_present", "notice": null})
    }
    pub fn notice(&self) -> Option<String> {
        let paths = &self.probe["checks"][0]["paths"];
        if paths[1]["sandbox"] == "readable" {
            return None;
        }
        let target = self.target.display();
        if paths[0]["sandbox"] == "readable"
            && paths[1]["host"] == "readable"
            && paths[1]["sandbox"] == "denied"
        {
            return Some(format!(
                "The project's Python environment (.venv) is at {target}. Burin cannot read \
                 its pyvenv.cfg file. Commands using this environment may fail. Create the Python environment \
                 inside the project, or allow Burin to read the linked folder: {}",
                add_read_root_command(&self.target.to_string_lossy())
            ));
        }
        Some(format!(
            "Burin could not check access to the project's Python environment at {target}. \
             Commands using .venv may fail."
        ))
    }

    pub fn report(&self) -> Value {
        json!({
            "schema": "burin.python_environment_startup.v1",
            "state": if self.probe["confinement"]["state"] == "installed" { "observed" } else { "unmeasured" },
            "path": self.path,
            "target": self.target,
            "probe": self.probe,
            "notice": self.notice(),
        })
    }
}

pub(crate) fn inspect(engine: &EngineConfig) -> Option<PythonEnvironmentStartup> {
    let project = engine.resolved_project_root();
    let path = project.join(".venv");
    if !path.join("pyvenv.cfg").is_file() {
        return None;
    }
    let target = path.canonicalize().ok()?;
    let probe = probe_agent_sandbox(
        engine,
        &project,
        &SandboxProbeRequest {
            checks: vec![SandboxProbeCheck {
                id: "project-python-environment".to_string(),
                paths: vec![
                    project.to_string_lossy().into_owned(),
                    path.join("pyvenv.cfg").to_string_lossy().into_owned(),
                ],
                ..Default::default()
            }],
        },
    );
    Some(PythonEnvironmentStartup {
        path,
        target,
        probe,
    })
}
