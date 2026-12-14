use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write;
use std::path::{Path, PathBuf};

struct CatalogArea {
    directory: PathBuf,
    formats: PathBuf,
    english: BTreeMap<String, String>,
}

impl CatalogArea {
    fn new(directory: PathBuf, formats: PathBuf) -> Self {
        let english = read_messages(&directory.join("en.json"));
        Self {
            directory,
            formats,
            english,
        }
    }
}

fn read_messages(path: &Path) -> BTreeMap<String, String> {
    let text = std::fs::read_to_string(path)
        .unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display()));
    let messages: BTreeMap<String, String> = serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("invalid {}: {error}", path.display()));
    assert!(
        !messages.is_empty(),
        "empty interface area {}",
        path.display()
    );
    assert!(
        messages.values().all(|value| !value.trim().is_empty()),
        "empty interface translation in {}",
        path.display()
    );
    messages
}

fn catalog_areas(manifest_dir: &Path) -> Vec<CatalogArea> {
    let source = manifest_dir.join("src/locales");
    println!("cargo:rerun-if-changed={}", source.display());
    let mut directories: Vec<_> = std::fs::read_dir(&source)
        .expect("read interface catalog areas")
        .map(|entry| entry.expect("read interface catalog entry"))
        .filter(|entry| entry.file_type().expect("read catalog entry type").is_dir())
        .map(|entry| entry.path())
        .collect();
    directories.sort();
    let mut areas = vec![CatalogArea::new(
        source,
        manifest_dir.join("src/localization_formats.json"),
    )];
    areas.extend(directories.into_iter().map(|directory| {
        let formats = directory.join("formats.json");
        CatalogArea::new(directory, formats)
    }));
    areas
}

fn read_catalog(areas: &[CatalogArea], name: &str) -> BTreeMap<String, String> {
    let mut catalog = BTreeMap::new();
    for area in areas {
        let path = area.directory.join(format!("{name}.json"));
        let messages = if name == "en" {
            area.english.clone()
        } else {
            read_messages(&path)
        };
        assert!(
            area.english.keys().eq(messages.keys()),
            "incomplete {name} interface area {}",
            path.display()
        );
        for (key, value) in messages {
            assert!(
                !catalog.contains_key(&key),
                "duplicate interface key {key:?} in {}",
                path.display(),
            );
            catalog.insert(key, value);
        }
    }
    catalog
}

fn append_catalog(output: &mut String, name: &str, catalog: &BTreeMap<String, String>) {
    let json = serde_json::to_string(catalog).expect("serialize interface catalog");
    writeln!(output, "    ({name:?}, {json:?}),").unwrap();
}

pub fn generate(manifest_dir: &Path) {
    let areas = catalog_areas(manifest_dir);
    let out = PathBuf::from(std::env::var_os("OUT_DIR").expect("Cargo output directory"));
    let english = read_catalog(&areas, "en");
    let mut projection = String::from("pub const CATALOGS: &[(&str, &str)] = &[\n");
    append_catalog(&mut projection, "en", &english);
    let names = [
        ("es", "Es"),
        ("fr", "Fr"),
        ("de", "De"),
        ("pt-BR", "PtBr"),
        ("it", "It"),
        ("ja", "Ja"),
        ("ko", "Ko"),
        ("zh-Hans", "ZhHans"),
        ("ru", "Ru"),
    ];
    let catalogs: Vec<_> = names
        .iter()
        .map(|(name, variant)| {
            let catalog = read_catalog(&areas, name);
            append_catalog(&mut projection, name, &catalog);
            (*variant, catalog)
        })
        .collect();
    projection.push_str("];\n");
    std::fs::write(out.join("localization_catalogs.rs"), projection)
        .expect("write interface catalog projection");
    let mut formats = BTreeSet::new();
    for area in &areas {
        println!("cargo:rerun-if-changed={}", area.formats.display());
        let text = std::fs::read_to_string(&area.formats)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", area.formats.display()));
        let keys: Vec<String> =
            serde_json::from_str(&text).expect("formatted interface keys must be strings");
        for key in keys {
            assert!(
                formats.insert(key.clone()),
                "duplicate formatted interface key: {key}"
            );
        }
    }
    let mut generated = String::from("#[macro_export]\nmacro_rules! localized_format {\n");
    for key in formats {
        assert!(
            english.contains_key(&key),
            "unregistered formatted interface key: {key}"
        );
        writeln!(
            generated,
            "({key:?} $(, $($args:tt)*)?) => {{{{ let __burin_render = || match $crate::localization::locale() {{"
        )
        .unwrap();
        writeln!(
            generated,
            "$crate::localization::Locale::En => ::std::format!({key:?} $(, $($args)*)?),"
        )
        .unwrap();
        for (variant, catalog) in &catalogs {
            let value = &catalog[&key];
            writeln!(generated, "$crate::localization::Locale::{variant} => ::std::format!({value:?} $(, $($args)*)?),").unwrap();
        }
        generated.push_str("}; __burin_render() }};\n");
    }
    generated.push_str("}\n");
    std::fs::write(out.join("localization_formats.rs"), generated)
        .expect("write checked interface formatting projection");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn area(root: &Path, name: &str, english: &str, spanish: &str) -> CatalogArea {
        let directory = root.join(name);
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join("en.json"), english).unwrap();
        std::fs::write(directory.join("es.json"), spanish).unwrap();
        let formats = directory.join("formats.json");
        std::fs::write(&formats, "[]").unwrap();
        CatalogArea::new(directory, formats)
    }

    #[test]
    fn an_area_extends_the_same_catalog_without_shadowing_an_owner() {
        let root = tempfile::tempdir().unwrap();
        let base = area(
            root.path(),
            "base",
            r#"{"Base":"Base"}"#,
            r#"{"Base":"Base ES"}"#,
        );
        let stops = area(
            root.path(),
            "stops",
            r#"{"Stop":"Stop"}"#,
            r#"{"Stop":"Detener"}"#,
        );
        let merged = read_catalog(&[base, stops], "es");
        assert_eq!(merged.len(), 2);
        assert_eq!(merged["Base"], "Base ES");
        assert_eq!(merged["Stop"], "Detener");

        let base = area(
            root.path(),
            "base",
            r#"{"Base":"Base"}"#,
            r#"{"Base":"Base ES"}"#,
        );
        let shadow = area(
            root.path(),
            "stops",
            r#"{"Base":"Base"}"#,
            r#"{"Base":"Wrong owner"}"#,
        );
        assert!(std::panic::catch_unwind(|| read_catalog(&[base, shadow], "es")).is_err());
    }

    #[test]
    fn an_area_cannot_hide_a_missing_translation_in_another_area() {
        let root = tempfile::tempdir().unwrap();
        let base = area(
            root.path(),
            "base",
            r#"{"Base":"Base"}"#,
            r#"{"Base":"Base ES"}"#,
        );
        let incomplete = area(
            root.path(),
            "stops",
            r#"{"Stop":"Stop"}"#,
            r#"{"Other":"Otro"}"#,
        );
        assert!(std::panic::catch_unwind(|| read_catalog(&[base, incomplete], "es")).is_err());
    }
}
