use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Configuration {
    inputs: Vec<Binding>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Binding {
    input: InputSpec,
    source: Source,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Source {
    Environment { name: String },
    Saved { name: String },
}

impl SessionInputManager {
    /// Read only an explicitly selected configuration. Workspace files cannot
    /// silently grant an agent access to host credentials.
    pub async fn configure_from_file<F, Resolution>(
        &self,
        path: &std::path::Path,
        now_ms: u64,
        mut environment: F,
    ) -> Result<Vec<String>, InputManagerError>
    where
        F: FnMut(String) -> Resolution,
        Resolution: std::future::Future<Output = Option<String>>,
    {
        let bytes = burin_tui_durable_file::read(path)
            .map_err(|_| InputManagerError::InvalidConfiguration)?;
        if bytes.len() > 262_144 {
            return Err(InputManagerError::InvalidConfiguration);
        }
        let configuration: Configuration =
            serde_json::from_slice(&bytes).map_err(|_| InputManagerError::InvalidConfiguration)?;
        if configuration.inputs.len() > 256 {
            return Err(InputManagerError::InvalidConfiguration);
        }
        let mut sources = Vec::new();
        for binding in configuration.inputs {
            let input = binding.input.validate(now_ms)?;
            let value = match binding.source {
                Source::Environment { name } => {
                    Self::spec(
                        name.clone(),
                        InputKind::Variable,
                        InputRetention::Session,
                        Vec::new(),
                        now_ms,
                    )?;
                    let value = environment(name.clone())
                        .await
                        .ok_or(InputManagerError::InvalidConfiguration)?;
                    sources.push(name);
                    value
                }
                Source::Saved { name } => {
                    let store = self.secure_store()?;
                    let mut saved = load_saved(&store, &format!("{VAULT_PREFIX}{name}"))?;
                    // The saved policy is the ceiling. A launch mapping can
                    // rename a grant, but cannot broaden its permitted use.
                    if saved.spec.kind != input.kind || saved.spec.usage != input.usage {
                        return Err(InputManagerError::InvalidConfiguration);
                    }
                    std::mem::take(&mut saved.value)
                }
            };
            self.put(input, value, false, now_ms)?;
        }
        sources.sort();
        sources.dedup();
        Ok(sources)
    }
}
