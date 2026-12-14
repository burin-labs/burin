//! Terminal interface language selection and catalog lookup.

use std::collections::BTreeMap;
use std::sync::OnceLock;

mod catalog_projection {
    include!(concat!(env!("OUT_DIR"), "/localization_catalogs.rs"));
}

fn compiled_catalog(name: &str) -> &'static str {
    catalog_projection::CATALOGS
        .iter()
        .find_map(|(identifier, json)| (*identifier == name).then_some(*json))
        .expect("compiled interface locale must exist")
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Locale {
    En,
    Es,
    Fr,
    De,
    PtBr,
    It,
    Ja,
    Ko,
    ZhHans,
    Ru,
}

impl Locale {
    pub fn from_identifier(identifier: &str) -> Self {
        let core = identifier
            .trim()
            .split(['.', '@'])
            .next()
            .unwrap_or("en")
            .replace('_', "-")
            .to_ascii_lowercase();
        let mut parts = core.split('-');
        let language = parts.next().unwrap_or("en");
        if language == "zh" {
            let mut script = None;
            let mut region = None;
            for part in parts.take_while(|part| part.len() != 1) {
                if script.is_none()
                    && region.is_none()
                    && part.len() == 4
                    && part.bytes().all(|byte| byte.is_ascii_alphabetic())
                {
                    script = Some(part);
                } else if region.is_none()
                    && ((part.len() == 2 && part.bytes().all(|byte| byte.is_ascii_alphabetic()))
                        || (part.len() == 3 && part.bytes().all(|byte| byte.is_ascii_digit())))
                {
                    region = Some(part);
                }
            }
            return match script {
                Some("hans") => Self::ZhHans,
                Some(_) => Self::En,
                None if matches!(region, Some("tw" | "hk" | "mo")) => Self::En,
                None => Self::ZhHans,
            };
        }
        match language {
            "es" => Self::Es,
            "fr" => Self::Fr,
            "de" => Self::De,
            "pt" => Self::PtBr,
            "it" => Self::It,
            "ja" => Self::Ja,
            "ko" => Self::Ko,
            "ru" => Self::Ru,
            _ => Self::En,
        }
    }

    /// Translated product messages for presentation adapters. English uses the
    /// authored source and requires no catalog projection.
    pub fn catalog(self) -> Option<&'static BTreeMap<String, String>> {
        if self == Self::En {
            return None;
        }
        static CATALOGS: OnceLock<[BTreeMap<String, String>; 9]> = OnceLock::new();
        let catalogs = CATALOGS.get_or_init(|| {
            [
                compiled_catalog("es"),
                compiled_catalog("fr"),
                compiled_catalog("de"),
                compiled_catalog("pt-BR"),
                compiled_catalog("it"),
                compiled_catalog("ja"),
                compiled_catalog("ko"),
                compiled_catalog("zh-Hans"),
                compiled_catalog("ru"),
            ]
            .map(|json| serde_json::from_str(json).expect("embedded UI catalog must be valid"))
        });
        Some(
            &catalogs[match self {
                Self::En => unreachable!("English uses the authored source"),
                Self::Es => 0,
                Self::Fr => 1,
                Self::De => 2,
                Self::PtBr => 3,
                Self::It => 4,
                Self::Ja => 5,
                Self::Ko => 6,
                Self::ZhHans => 7,
                Self::Ru => 8,
            }],
        )
    }

    pub fn translate(self, key: &str) -> &str {
        self.catalog()
            .and_then(|catalog| catalog.get(key))
            .map(String::as_str)
            .unwrap_or(key)
    }
}

/// Choose one language for this terminal process. Empty POSIX variables are skipped.
pub fn locale() -> Locale {
    static LOCALE: OnceLock<Locale> = OnceLock::new();
    *LOCALE.get_or_init(|| {
        ["BURIN_LOCALE", "LC_ALL", "LC_MESSAGES", "LANG"]
            .iter()
            .find_map(|name| {
                std::env::var(name)
                    .ok()
                    .filter(|value| !value.trim().is_empty())
            })
            .map(|value| Locale::from_identifier(value.trim()))
            .unwrap_or(Locale::En)
    })
}

pub fn translate(key: &str) -> &str {
    locale().translate(key)
}

include!(concat!(env!("OUT_DIR"), "/localization_formats.rs"));

#[cfg(test)]
mod tests {
    use super::*;

    fn introduces_unrelated_script(locale: Locale, source: &str, translated: &str) -> bool {
        static SCRIPTS: OnceLock<[regex::Regex; 4]> = OnceLock::new();
        SCRIPTS
            .get_or_init(|| {
                [
                    r"\p{Script=Devanagari}",
                    r"\p{Script=Cyrillic}",
                    r"\p{Script=Arabic}",
                    r"\p{Script=Bengali}",
                ]
                .map(|pattern| regex::Regex::new(pattern).unwrap())
            })
            .iter()
            .enumerate()
            .any(|(index, script)| {
                !(locale == Locale::Ru && index == 1)
                    && script.is_match(translated)
                    && !script.is_match(source)
            })
    }

    #[test]
    fn interface_catalogs_do_not_introduce_an_unrelated_script() {
        assert!(introduces_unrelated_script(
            Locale::En,
            "Permission",
            "अनुमति"
        ));
        assert!(introduces_unrelated_script(Locale::En, "digits", "цифre"));
        assert!(introduces_unrelated_script(
            Locale::En,
            "conversation",
            "الحالية"
        ));
        assert!(introduces_unrelated_script(Locale::En, "Comment", "মন্তব্য"));
        assert!(!introduces_unrelated_script(Locale::En, "हिन्दी", "हिन्दी"));
        assert!(!introduces_unrelated_script(
            Locale::En,
            "العربية",
            "العربية"
        ));
        assert!(!introduces_unrelated_script(
            Locale::Ru,
            "Permission",
            "Разрешение"
        ));
        assert!(introduces_unrelated_script(
            Locale::Ru,
            "Permission",
            "अनुमति"
        ));
        let english: BTreeMap<String, String> =
            serde_json::from_str(compiled_catalog("en")).unwrap();
        assert!(english.len() > 1_000);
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
            let mut translated = 0;
            for key in english.keys() {
                let value = locale.translate(key);
                translated += usize::from(value != key);
                assert!(
                    !introduces_unrelated_script(locale, key, value),
                    "{locale:?}: unrelated script in {key:?}: {value:?}"
                );
            }
            assert!(
                translated > 500,
                "{locale:?}: translation lookup was not reached"
            );
        }
    }

    #[test]
    fn execution_requirements_are_translated_while_flags_stay_canonical() {
        let source =
            "--live-headless requires --model and an acquired eval/headless lane.\n{SKILLS_USAGE}";
        for locale in [Locale::De, Locale::Fr, Locale::Ko, Locale::Es] {
            let translated = locale.translate(source);
            assert_ne!(translated, source, "{locale:?}: English requirement leaked");
            for literal in ["--live-headless", "--model", "{SKILLS_USAGE}"] {
                assert!(
                    translated.contains(literal),
                    "{locale:?}: command syntax changed"
                );
            }
        }
    }
}
