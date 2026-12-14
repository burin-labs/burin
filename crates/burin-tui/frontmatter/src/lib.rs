//! Shared YAML frontmatter for skills and custom commands.

use serde_json::{Map, Value};

/// Only root keys use Burin's case and dash aliases. Nested metadata keeps
/// the names and types its author supplied.
#[derive(Default)]
pub struct Frontmatter(Map<String, Value>);

impl Frontmatter {
    pub fn parse(text: &str) -> Result<Self, String> {
        if text.trim().is_empty() {
            return Ok(Self::default());
        }
        let fields: Option<Map<String, Value>> =
            serde_saphyr::from_str(text).map_err(|error| error.to_string())?;
        let mut normalized = Map::new();
        for (key, value) in fields.unwrap_or_default() {
            let key = key.trim().to_ascii_lowercase().replace('_', "-");
            if normalized.insert(key.clone(), value).is_some() {
                return Err(format!("duplicate frontmatter key: {key}"));
            }
        }
        Ok(Self(normalized))
    }

    pub fn value(&self, key: &str) -> Option<&Value> {
        self.0.get(key)
    }

    pub fn into_fields(self) -> Map<String, Value> {
        self.0
    }

    pub fn text(&self, key: &str) -> Option<String> {
        self.value(key)?
            .as_str()
            .map(|text| text.trim().to_string())
    }

    pub fn boolean(&self, key: &str) -> Option<bool> {
        match self.value(key)? {
            Value::Bool(value) => Some(*value),
            Value::String(value) => match value.trim().to_ascii_lowercase().as_str() {
                "true" | "yes" | "on" => Some(true),
                "false" | "no" | "off" => Some(false),
                _ => None,
            },
            _ => None,
        }
    }

    /// A scalar's separator policy belongs to its field. YAML sequences
    /// already delimit their items and must never be split again.
    pub fn list(&self, key: &str, split_scalar: impl FnOnce(String) -> Vec<String>) -> Vec<String> {
        match self.value(key) {
            Some(Value::Array(items)) => items
                .iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|item| !item.is_empty())
                .map(str::to_string)
                .collect(),
            Some(Value::String(value)) if !value.trim().is_empty() => {
                split_scalar(value.trim().to_string())
            }
            _ => Vec::new(),
        }
    }

    pub fn map(&self, key: &str) -> Map<String, Value> {
        self.value(key)
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default()
    }
}

/// An indented `---` is YAML content, not a fence. Unterminated blocks
/// remain ordinary body text.
pub fn split(text: &str) -> Option<(&str, &str)> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let (opening, rest) = text.split_once('\n')?;
    if opening.trim_end_matches(['\r', ' ', '\t']) != "---" {
        return None;
    }
    let mut offset = 0;
    for line in rest.split_inclusive('\n') {
        if line.trim_end_matches(['\r', '\n', ' ', '\t']) == "---" {
            return Some((&rest[..offset], &rest[offset + line.len()..]));
        }
        offset += line.len();
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn root_aliases_share_one_lookup_without_rewriting_metadata() {
        let doc = Frontmatter::parse("Argument_Hint: <path>\nmetadata: {Some_Key: 3}").unwrap();
        assert_eq!(doc.text("argument-hint").as_deref(), Some("<path>"));
        assert_eq!(doc.map("metadata")["Some_Key"], 3);
        assert!(Frontmatter::parse("A_B: 1\na-b: 2").is_err());
    }

    #[test]
    fn yaml_boolean_spellings_remain_supported() {
        for value in ["true", "yes", "On"] {
            assert_eq!(
                Frontmatter::parse(&format!("flag: {value}"))
                    .unwrap()
                    .boolean("flag"),
                Some(true)
            );
        }
        for value in ["false", "no", "OFF"] {
            assert_eq!(
                Frontmatter::parse(&format!("flag: {value}"))
                    .unwrap()
                    .boolean("flag"),
                Some(false)
            );
        }
        assert_eq!(Frontmatter::default().boolean("flag"), None);
    }

    #[test]
    fn folded_and_literal_scalars_follow_yaml_indentation() {
        let doc = Frontmatter::parse("description: >-\n  First line\n  second line\n\n  Next paragraph\nbody: |-\n  one\n  two\n").unwrap();
        assert_eq!(
            doc.text("description").as_deref(),
            Some("First line second line\nNext paragraph")
        );
        assert_eq!(doc.text("body").as_deref(), Some("one\ntwo"));
    }

    #[test]
    fn sequences_and_scalar_lists_keep_distinct_separator_rules() {
        let doc = Frontmatter::parse("list: [read, 'write, safely']\nscalar: read, write").unwrap();
        assert_eq!(
            doc.list("list", |_| panic!("a sequence is already split")),
            ["read", "write, safely"]
        );
        assert_eq!(doc.list("scalar", |value| vec![value]), ["read, write"]);
        assert!(doc.list("missing", |value| vec![value]).is_empty());
    }

    #[test]
    fn malformed_documents_are_rejected_instead_of_partly_loaded() {
        assert!(Frontmatter::parse("# A comment-only header").is_ok());
        for text in ["flag: [", "flag: true\nflag: false", "- not a mapping"] {
            assert!(Frontmatter::parse(text).is_err(), "{text}");
        }
    }

    #[test]
    fn fences_preserve_the_body_and_require_a_complete_block() {
        let text = "\u{feff}---\r\ndescription: |-\r\n  ---\r\n---\r\nBody\r\n";
        let (header, body) = split(text).unwrap();
        assert_eq!(
            Frontmatter::parse(header)
                .unwrap()
                .text("description")
                .as_deref(),
            Some("---")
        );
        assert_eq!(body, "Body\r\n");
        assert!(split("---\nno closing fence").is_none());
        assert!(split("ordinary text\n---\nbody").is_none());
    }
}
