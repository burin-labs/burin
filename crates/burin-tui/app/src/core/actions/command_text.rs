//! The command a `run`-shaped tool call will execute, as one shell-readable line.
//!
//! `run` accepts a shell string (`command`, or its `cmd` alias), an argv list
//! (`argv`, or `command` given as a list), or a batch (`commands`). The IDE's
//! `ToolSummarizer.commandText` implements the same rule; both test every case in
//! `spec/command-argument-vectors.json`, so a row reads the same on each surface.

use serde_json::Value;

/// `None` when the arguments carry no command.
pub(super) fn command_text(input: &Value) -> Option<String> {
    let lines = command_lines(input)?;
    let first = lines.first()?;
    Some(match lines.len() {
        1 => first.clone(),
        n => format!("{first} and {} more", n - 1),
    })
}

/// Every operation for approval presentation, including each command in a batch.
pub(super) fn full_command_text(input: &Value) -> Option<String> {
    Some(command_lines(input)?.join("\n"))
}

fn command_lines(input: &Value) -> Option<Vec<String>> {
    if let Some(line) = single_command_text(input) {
        return Some(vec![line]);
    }
    let lines: Vec<String> = input
        .get("commands")?
        .as_array()?
        .iter()
        .filter_map(|entry| match entry.as_str() {
            Some(text) => (!text.is_empty()).then(|| text.to_string()),
            None => single_command_text(entry),
        })
        .collect();
    (!lines.is_empty()).then_some(lines)
}

fn single_command_text(input: &Value) -> Option<String> {
    for key in ["command", "cmd", "argv"] {
        match input.get(key) {
            Some(Value::String(text)) if !text.is_empty() => return Some(text.clone()),
            Some(Value::Array(argv)) => {
                let words: Vec<String> = argv
                    .iter()
                    .filter_map(Value::as_str)
                    .map(shell_quoted)
                    .collect();
                if !words.is_empty() {
                    return Some(words.join(" "));
                }
            }
            _ => {}
        }
    }
    None
}

fn shell_quoted(word: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "_@%+=:,./-".contains(c);
    if !word.is_empty() && word.chars().all(plain) {
        return word.to_string();
    }
    format!("'{}'", word.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::command_text;

    const VECTORS: &str = include_str!("../../../../../../spec/command-argument-vectors.json");

    #[test]
    fn every_shared_command_vector_holds_on_this_surface() {
        let doc: serde_json::Value = serde_json::from_str(VECTORS).expect("vectors parse");
        let vectors = doc["vectors"].as_array().expect("vectors array");
        assert!(
            vectors.len() >= 13,
            "vector table shrank; that is a spec change"
        );
        for vector in vectors {
            let expected = vector["expected"].as_str().expect("expected string");
            let actual = command_text(&vector["input"]).unwrap_or_default();
            assert_eq!(actual, expected, "input: {}", vector["input"]);
        }
    }
}
