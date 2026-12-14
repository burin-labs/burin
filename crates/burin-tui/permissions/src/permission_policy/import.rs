// ---- stable rule id (FNV-1a) ------------------------------------------------

pub fn stable_rule_id(action: Action, r#match: &RuleMatch) -> String {
    // Sorted `key=canonical(value)` entries, dropping `repeat_count_gte`-style
    // numeric fields under the same `String(value)` rule as the TS source.
    let mut entries: Vec<String> = r#match
        .fields
        .iter()
        .map(|(key, field)| {
            let value = match field {
                MatchField::Patterns(value) => value.canonical(),
                MatchField::RepeatCountGte(number) => number.to_string(),
            };
            format!("{key}={value}")
        })
        .collect();
    entries.sort();
    let basis = format!("{}|{}", action.as_str(), entries.join("|"));
    let mut hash: u32 = 2_166_136_261;
    for byte in basis.bytes() {
        hash ^= u32::from(byte);
        hash = hash.wrapping_mul(16_777_619);
    }
    format!("{}-{:x}", action.as_str(), hash)
}

// ---- OpenCode import --------------------------------------------------------

pub fn import_opencode(raw: &Value) -> PolicyDocument {
    let root = raw.as_object();
    let permissions = root
        .and_then(|r| r.get("permissions"))
        .and_then(Value::as_object)
        .or_else(|| {
            root.and_then(|r| r.get("permission"))
                .and_then(Value::as_object)
        })
        .or(root);
    let mut rules: Vec<Rule> = Vec::new();
    for action in [Action::Allow, Action::Ask, Action::Deny] {
        let key = action.as_str();
        let value = permissions
            .and_then(|p| p.get(key))
            .or_else(|| permissions.and_then(|p| p.get(&format!("{key}_rules"))));
        rules.extend(rules_from_opencode_value(action, value));
    }
    rules.extend(rules_from_opencode_object(permissions));
    PolicyDocument {
        rules,
        ..Default::default()
    }
}

fn rules_from_opencode_value(action: Action, value: Option<&Value>) -> Vec<Rule> {
    let Some(array) = value.and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (index, item) in array.iter().enumerate() {
        if let Some(text) = item.as_str() {
            out.push(Rule {
                id: format!("opencode-{}-{}", action.as_str(), index + 1),
                action,
                r#match: opencode_string_matcher(text),
                reason: Some(format!("Imported OpenCode {} rule.", action.as_str())),
                source: Some("opencode-import".to_string()),
                created_at: None,
                approval_memory_family: None,
            });
        } else if let Some(object) = item.as_object() {
            let r#match = normalize_rule_match_value(&Value::Object(object.clone()));
            out.push(Rule {
                id: object
                    .get("id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("opencode-{}-{}", action.as_str(), index + 1)),
                action,
                reason: Some(
                    object
                        .get("reason")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .unwrap_or_else(|| format!("Imported OpenCode {} rule.", action.as_str())),
                ),
                source: Some("opencode-import".to_string()),
                created_at: None,
                approval_memory_family: None,
                r#match,
            });
        }
    }
    out
}

fn rules_from_opencode_object(permissions: Option<&Map<String, Value>>) -> Vec<Rule> {
    let Some(permissions) = permissions else {
        return Vec::new();
    };
    let reserved = [
        "allow",
        "ask",
        "deny",
        "allow_rules",
        "ask_rules",
        "deny_rules",
    ];
    let mut rules: Vec<Rule> = Vec::new();
    let mut keys: Vec<&String> = permissions.keys().collect();
    keys.sort();
    for tool in keys {
        if reserved.contains(&tool.as_str()) {
            continue;
        }
        let value = &permissions[tool];
        if let Some(direct) = value.as_str().and_then(Action::parse) {
            let mut r#match = RuleMatch::default();
            r#match.set("tool", MatchValue::One(tool.clone()));
            rules.push(opencode_rule(direct, r#match));
            continue;
        }
        let Some(scoped) = value.as_object() else {
            continue;
        };
        for action in [Action::Allow, Action::Ask, Action::Deny] {
            let key = action.as_str();
            let list = scoped
                .get(key)
                .or_else(|| scoped.get(&format!("{key}_rules")));
            if let Some(items) = list.and_then(Value::as_array) {
                for item in items {
                    if let Some(text) = item.as_str() {
                        rules.push(opencode_rule(action, opencode_scoped_matcher(tool, text)));
                    } else if let Some(object) = item.as_object() {
                        let mut r#match =
                            normalize_rule_match_value(&Value::Object(object.clone()));
                        if r#match.get("tool").is_none() {
                            r#match.set("tool", MatchValue::One(tool.clone()));
                        }
                        rules.push(opencode_rule(action, r#match));
                    }
                }
            }
        }
        let mut scoped_keys: Vec<&String> = scoped.keys().collect();
        scoped_keys.sort();
        for pattern in scoped_keys {
            if reserved.contains(&pattern.as_str()) {
                continue;
            }
            if let Some(action) = scoped[pattern].as_str().and_then(Action::parse) {
                rules.push(opencode_rule(
                    action,
                    opencode_scoped_matcher(tool, pattern),
                ));
            }
        }
    }
    rules
}

fn opencode_rule(action: Action, r#match: RuleMatch) -> Rule {
    Rule {
        id: format!("opencode-{}", stable_rule_id(action, &r#match)),
        action,
        reason: Some(format!("Imported OpenCode {} rule.", action.as_str())),
        source: Some("opencode-import".to_string()),
        created_at: None,
        approval_memory_family: None,
        r#match,
    }
}

fn opencode_scoped_matcher(tool: &str, value: &str) -> RuleMatch {
    let mut r#match = RuleMatch::default();
    match tool {
        "bash" | "run" => {
            r#match.set("tool", MatchValue::One(tool.to_string()));
            r#match.set("command", MatchValue::One(value.to_string()));
        }
        "edit" | "write" | "patch" | "delete" => {
            r#match.set("tool", MatchValue::One(tool.to_string()));
            r#match.set("path", MatchValue::One(value.to_string()));
        }
        "webfetch" | "web_fetch" | "fetch" => {
            r#match.set("tool", MatchValue::One(tool.to_string()));
            r#match.set("url", MatchValue::One(value.to_string()));
        }
        _ => {
            r#match = opencode_string_matcher(value);
            r#match.set("tool", MatchValue::One(tool.to_string()));
        }
    }
    r#match
}

fn opencode_string_matcher(value: &str) -> RuleMatch {
    let mut r#match = RuleMatch::default();
    if value.contains("://") {
        r#match.set("url", MatchValue::One(value.to_string()));
    } else if value.contains('/') || value.contains('*') {
        r#match.set("path", MatchValue::One(value.to_string()));
    } else {
        r#match.set("tool", MatchValue::One(value.to_string()));
    }
    r#match
}

#[cfg(test)]
mod import_policy_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn stable_rule_id_is_order_independent_and_keeps_a_hash_golden() {
        let mut first = RuleMatch::default();
        first.set("tool", MatchValue::One("edit".to_string()));
        first.set(
            "path",
            MatchValue::Many(vec!["src/b.rs".to_string(), "src/a.rs".to_string()]),
        );

        let mut second = RuleMatch::default();
        second.set(
            "path",
            MatchValue::Many(vec!["src/a.rs".to_string(), "src/b.rs".to_string()]),
        );
        second.set("tool", MatchValue::One("edit".to_string()));

        assert_eq!(stable_rule_id(Action::Ask, &first), "ask-62dba3e8");
        assert_eq!(stable_rule_id(Action::Ask, &first), stable_rule_id(Action::Ask, &second));
    }

    #[test]
    fn import_opencode_accepts_array_direct_and_scoped_forms() {
        let doc = import_opencode(&json!({
            "permission": {
                "allow": [
                    "read",
                    {
                        "id": "custom-edit",
                        "tool": "edit",
                        "path": "src/**",
                        "reason": "source edits"
                    }
                ],
                "deny_rules": ["**/.env*"],
                "bash": {
                    "deny": ["rm -rf *"],
                    "cargo test": "ask"
                },
                "mcp__github__create_issue": "ask",
                "webfetch": {
                    "allow": ["https://example.com/*"]
                }
            }
        }));

        assert_eq!(doc.rules.len(), 7);

        let allow_read = doc
            .rules
            .iter()
            .find(|rule| rule.id == "opencode-allow-1")
            .expect("allow string rule");
        assert_eq!(allow_read.action, Action::Allow);
        assert_eq!(
            allow_read.r#match.get("tool"),
            Some(&MatchValue::One("read".to_string()))
        );

        let custom = doc.rules.iter().find(|rule| rule.id == "custom-edit").expect("custom");
        assert_eq!(custom.action, Action::Allow);
        assert_eq!(custom.reason.as_deref(), Some("source edits"));
        assert_eq!(
            custom.r#match.get("path"),
            Some(&MatchValue::One("src/**".to_string()))
        );

        let env_deny = doc
            .rules
            .iter()
            .find(|rule| rule.id == "opencode-deny-1")
            .expect("deny string rule");
        assert_eq!(env_deny.action, Action::Deny);
        assert_eq!(
            env_deny.r#match.get("path"),
            Some(&MatchValue::One("**/.env*".to_string()))
        );

        assert!(doc.rules.iter().any(|rule| {
            rule.action == Action::Deny
                && rule.r#match.get("tool") == Some(&MatchValue::One("bash".to_string()))
                && rule.r#match.get("command") == Some(&MatchValue::One("rm -rf *".to_string()))
        }));
        assert!(doc.rules.iter().any(|rule| {
            rule.action == Action::Ask
                && rule.r#match.get("tool") == Some(&MatchValue::One("bash".to_string()))
                && rule.r#match.get("command") == Some(&MatchValue::One("cargo test".to_string()))
        }));
        assert!(doc.rules.iter().any(|rule| {
            rule.action == Action::Allow
                && rule.r#match.get("tool") == Some(&MatchValue::One("webfetch".to_string()))
                && rule.r#match.get("url")
                    == Some(&MatchValue::One("https://example.com/*".to_string()))
        }));
        assert!(doc.rules.iter().any(|rule| {
            rule.action == Action::Ask
                && rule.r#match.get("tool")
                    == Some(&MatchValue::One("mcp__github__create_issue".to_string()))
        }));
    }
}
