//! Custom-command fields projected from the shared YAML document.

use burin_tui_frontmatter as frontmatter;

#[derive(Default)]
pub(crate) struct CommandFrontmatter {
    pub(crate) description: Option<String>,
    pub(crate) argument_hint: Option<String>,
    pub(crate) allowed_tools: Vec<String>,
    pub(crate) model: Option<String>,
    pub(crate) agent: Option<String>,
    pub(crate) subtask: Option<bool>,
    pub(crate) disable_model_invocation: bool,
}

pub(crate) fn parse_frontmatter(text: &str) -> Result<CommandFrontmatter, String> {
    let doc = frontmatter::Frontmatter::parse(text)?;
    Ok(CommandFrontmatter {
        description: doc.text("description"),
        argument_hint: doc
            .text("argument-hint")
            .or_else(|| {
                // Imported command files commonly spell optional arguments as
                // `argument-hint: [issue]`, which YAML reads as a sequence.
                doc.value("argument-hint")?.as_array().map(|items| {
                    format!(
                        "[{}]",
                        items
                            .iter()
                            .filter_map(serde_json::Value::as_str)
                            .collect::<Vec<_>>()
                            .join(", ")
                    )
                })
            })
            .filter(|value| !value.is_empty()),
        allowed_tools: doc.list("allowed-tools", parse_tool_list),
        model: doc.text("model").filter(|value| !value.is_empty()),
        agent: doc.text("agent").filter(|value| !value.is_empty()),
        subtask: doc.boolean("subtask"),
        disable_model_invocation: doc.boolean("disable-model-invocation").unwrap_or(false),
    })
}

pub(crate) fn parse_tool_list(value: String) -> Vec<String> {
    if value.contains(',') {
        return value
            .split(',')
            .map(str::trim)
            .filter(|item| !item.is_empty())
            .map(str::to_string)
            .collect();
    }
    value
        .split_whitespace()
        .map(str::trim)
        .filter(|item| !item.is_empty())
        .map(ToString::to_string)
        .collect()
}
