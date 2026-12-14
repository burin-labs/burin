use std::collections::{BTreeMap, BTreeSet};

use burin_tui_util::localization::Locale;
use regex::Regex;
use serde::Deserialize;

mod catalog_projection {
    include!(concat!(env!("OUT_DIR"), "/localization_catalogs.rs"));
}

#[derive(Deserialize)]
struct CommandCatalog {
    commands: Vec<CommandDefinition>,
}

#[derive(Deserialize)]
struct CommandDefinition {
    name: String,
    #[serde(default)]
    aliases: Vec<String>,
    usage: Option<String>,
}

struct CommandLiterals {
    grammar: BTreeMap<String, BTreeSet<String>>,
    command: Regex,
    next_word: Regex,
    code: Regex,
}

impl CommandLiterals {
    fn from_registry() -> Self {
        let registry: CommandCatalog =
            serde_json::from_str(include_str!("../../../../spec/slash-command-catalog.json"))
                .unwrap();
        let placeholder = Regex::new(r"<[^>|]+>").unwrap();
        let word = Regex::new(r"(?:--)?[a-z][a-z0-9-]*").unwrap();
        let mut grammar = BTreeMap::new();
        for row in registry.commands {
            let usage = placeholder.replace_all(row.usage.as_deref().unwrap_or(&row.name), "");
            let tokens: BTreeSet<String> = word
                .find_iter(&usage)
                .map(|word| word.as_str().to_owned())
                .collect();
            for name in std::iter::once(row.name).chain(row.aliases) {
                let mut tokens = tokens.clone();
                tokens.remove(name.trim_start_matches('/'));
                grammar.insert(name, tokens);
            }
        }
        let mut names: Vec<_> = grammar.keys().collect();
        names.sort_by_key(|name| std::cmp::Reverse(name.len()));
        let command = Regex::new(
            &names
                .into_iter()
                .map(|name| regex::escape(name))
                .collect::<Vec<_>>()
                .join("|"),
        )
        .unwrap();
        Self {
            grammar,
            command,
            next_word: Regex::new(r"^\s+(\{[^{}]*\}|(?:--)?[a-z][a-z0-9-]*)").unwrap(),
            code: Regex::new(r"`([^`]+)`").unwrap(),
        }
    }

    fn command_prefixes(&self, source: &str) -> BTreeSet<String> {
        let mut result = BTreeSet::new();
        for command in self.command.find_iter(source) {
            let before = source[..command.start()].chars().next_back();
            let after = source[command.end()..].chars().next();
            if before.is_some_and(|c| c.is_ascii_alphanumeric() || "_./-".contains(c))
                || after.is_some_and(|c| c.is_ascii_alphanumeric() || "_-".contains(c))
            {
                continue;
            }
            let mut prefix = command.as_str().to_owned();
            let mut offset = command.end();
            while let Some(next) = self.next_word.captures(&source[offset..]) {
                if !next[1].starts_with('{') && !self.grammar[command.as_str()].contains(&next[1]) {
                    break;
                }
                prefix.push(' ');
                prefix.push_str(&next[1]);
                offset += next.get(0).unwrap().end();
            }
            result.insert(prefix);
        }
        result
    }

    fn missing(&self, source: &str, translated: &str) -> Vec<String> {
        let target_code: BTreeSet<_> = self
            .code
            .captures_iter(translated)
            .map(|code| code[1].to_owned())
            .collect();
        let mut missing = Vec::new();
        for code in self.code.captures_iter(source) {
            if !target_code.contains(&code[1]) {
                missing.push(format!("`{}`", &code[1]));
            }
        }
        for prefix in self.command_prefixes(source) {
            let exact =
                Regex::new(&format!(r"{}($|[^A-Za-z0-9_-])", regex::escape(&prefix))).unwrap();
            if !exact.is_match(translated) {
                missing.push(prefix);
            }
        }
        missing
    }
}

#[test]
fn translated_code_and_command_paths_preserve_registry_identity() {
    let literals = CommandLiterals::from_registry();
    assert!(literals.grammar.len() > 100);
    assert!(literals.grammar["/checkpoint"].contains("revert"));
    assert_eq!(
        literals.missing("/checkpoint revert {0}", "/checkpoint revertir {0}"),
        ["/checkpoint revert {0}"]
    );
    assert!(!literals
        .missing("Run `git reset --hard`", "Ejecuta `git reiniciar --hard`")
        .is_empty());
    assert!(!literals
        .missing("Use `--session`", "Usa `--sessions`")
        .is_empty());
    assert!(literals
        .missing("Nothing to revert.", "No hay nada que revertir.")
        .is_empty());
    let english: BTreeMap<String, String> = serde_json::from_str(
        catalog_projection::CATALOGS
            .iter()
            .find(|(name, _)| *name == "en")
            .unwrap()
            .1,
    )
    .unwrap();
    let mut checked = 0;
    for locale in [
        Locale::Es,
        Locale::Fr,
        Locale::De,
        Locale::PtBr,
        Locale::It,
        Locale::Ja,
        Locale::Ko,
        Locale::ZhHans,
        Locale::Ru,
    ] {
        for (key, source) in &english {
            checked += literals.command_prefixes(source).len()
                + literals.code.captures_iter(source).count();
            let missing = literals.missing(source, locale.translate(key));
            assert!(
                missing.is_empty(),
                "{locale:?}: {key:?}: missing canonical literals {missing:?}"
            );
        }
    }
    assert!(
        checked > 2_000,
        "the real catalog command/code census must run"
    );
}
