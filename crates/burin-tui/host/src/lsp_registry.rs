//! Project-aware executable selection for the headless LSP host.
//!
//! The built-in language list is the same BurinCore JSON resource used by the
//! IDE. Repository configuration and scan suggestions are data: only trusted
//! workspaces can activate them, and a candidate must resolve to an installed
//! executable before the host offers an LSP operation.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::Value;

use crate::directory_metadata::MetadataStore;

const BUILTIN_SERVERS: &str =
    include_str!("../../../../Sources/BurinCore/Resources/lsp-servers.json");
const LOCAL_BIN_DIRS: &[&str] = &["node_modules/.bin", ".venv/bin", "venv/bin", "bin"];

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Candidate {
    path: String,
    #[serde(default)]
    extra_args: Vec<String>,
    /// The built-in profile for this executable, when its config declares none.
    #[serde(skip)]
    semantic: Option<SemanticProfile>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServerConfig {
    language_id: String,
    server_name: String,
    candidates: Vec<Candidate>,
    #[serde(default)]
    arguments: Vec<String>,
    file_extensions: Vec<String>,
    #[serde(default)]
    semantic: Option<SemanticProfile>,
    #[serde(skip)]
    origin: ConfigOrigin,
    #[serde(skip)]
    scope_root: Option<PathBuf>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ConfigOrigin {
    #[default]
    BuiltIn,
    Discovered,
    Project,
}

impl ConfigOrigin {
    fn priority(self) -> u8 {
        match self {
            Self::BuiltIn => 0,
            Self::Discovered => 1,
            Self::Project => 2,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Readiness {
    #[default]
    Initialized,
    Quiescent,
    ProjectLoaded,
}

/// The same server handshake used by Harn's semantic language-server backend.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SemanticProfile {
    #[serde(default)]
    pub(crate) readiness: Readiness,
    #[serde(default)]
    pub(crate) initialization_options: Value,
    #[serde(default)]
    pub(crate) configuration_sections: Vec<String>,
}

impl SemanticProfile {
    pub(crate) fn configuration(&self, params: &Value) -> Value {
        Value::Array(
            params
                .get("items")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|item| {
                    let section = item.get("section").and_then(Value::as_str).unwrap_or("");
                    if self
                        .configuration_sections
                        .iter()
                        .any(|value| value == section)
                    {
                        self.initialization_options.clone()
                    } else {
                        Value::Null
                    }
                })
                .collect(),
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ResolvedServer {
    pub(crate) language_id: String,
    pub(crate) server_name: String,
    pub(crate) executable: PathBuf,
    pub(crate) arguments: Vec<String>,
    pub(crate) workspace_root: PathBuf,
    pub(crate) semantic: SemanticProfile,
}

pub(crate) struct LspServerRegistry {
    by_extension: BTreeMap<String, Vec<ServerConfig>>,
}

impl LspServerRegistry {
    pub(crate) fn for_project(project_root: &Path, trusted: bool) -> Self {
        let project_config_allowed = trusted
            && burin_tui_util::workspace_authority::WorkspaceAuthority::current()
                .reads_project_config();
        let mut by_extension = BTreeMap::new();
        let builtins: Vec<ServerConfig> = serde_json::from_str(BUILTIN_SERVERS)
            .expect("BurinCore lsp-servers.json must be a valid server catalog");
        for mut config in builtins.clone() {
            if project_config_allowed {
                prepend_local_candidates(&mut config, &[project_root.to_path_buf()]);
            }
            replace_config(&mut by_extension, config);
        }
        if project_config_allowed {
            let metadata = MetadataStore::for_project(project_root);
            for config in metadata_configs(project_root, &metadata, &builtins) {
                insert_config(&mut by_extension, config);
            }
            for mut config in project_configs(project_root) {
                if config.semantic.is_none() {
                    for candidate in &mut config.candidates {
                        candidate.semantic =
                            builtin_semantic(&builtins, &config.language_id, &candidate.path);
                    }
                }
                config.origin = ConfigOrigin::Project;
                insert_config(&mut by_extension, config);
            }
        }
        Self { by_extension }
    }

    pub(crate) fn resolve_candidates(
        &self,
        extension: &str,
        project_root: &Path,
        source_path: &Path,
    ) -> Vec<ResolvedServer> {
        let Some(configs) = self.by_extension.get(&normalized_extension(extension)) else {
            return Vec::new();
        };
        let mut matching = configs
            .iter()
            .filter(|config| {
                config
                    .scope_root
                    .as_ref()
                    .is_none_or(|root| source_path.starts_with(root))
            })
            .collect::<Vec<_>>();
        matching.sort_by_key(|config| {
            std::cmp::Reverse((
                config.origin.priority(),
                config
                    .scope_root
                    .as_ref()
                    .map_or(0, |root| root.components().count()),
            ))
        });
        let mut seen = Vec::new();
        matching
            .into_iter()
            .flat_map(|config| {
                config.candidates.iter().filter_map(|candidate| {
                    let path = expand_path(&candidate.path, project_root)?;
                    is_executable(&path).then(|| ResolvedServer {
                        language_id: config.language_id.clone(),
                        server_name: config.server_name.clone(),
                        executable: path,
                        arguments: candidate
                            .extra_args
                            .iter()
                            .chain(config.arguments.iter())
                            .cloned()
                            .collect(),
                        workspace_root: config
                            .scope_root
                            .clone()
                            .unwrap_or_else(|| project_root.to_path_buf()),
                        semantic: config
                            .semantic
                            .clone()
                            .or_else(|| candidate.semantic.clone())
                            .unwrap_or_default(),
                    })
                })
            })
            .filter(|server| {
                if seen.contains(server) {
                    false
                } else {
                    seen.push(server.clone());
                    true
                }
            })
            .collect()
    }

    pub(crate) fn has_available_server(&self, project_root: &Path) -> bool {
        self.by_extension.values().flatten().any(|config| {
            config.candidates.iter().any(|candidate| {
                expand_path(&candidate.path, project_root).is_some_and(|path| is_executable(&path))
            })
        })
    }
}

fn builtin_semantic(
    builtins: &[ServerConfig],
    language: &str,
    program: &str,
) -> Option<SemanticProfile> {
    let program = Path::new(program).file_name()?;
    builtins
        .iter()
        .find(|config| {
            config.language_id == language
                && config
                    .candidates
                    .iter()
                    .any(|candidate| Path::new(&candidate.path).file_name() == Some(program))
        })
        .and_then(|config| config.semantic.clone())
}

fn insert_config(by_extension: &mut BTreeMap<String, Vec<ServerConfig>>, config: ServerConfig) {
    if !valid_identifier(&config.language_id) || config.candidates.is_empty() {
        return;
    }
    for extension in &config.file_extensions {
        let extension = normalized_extension(extension);
        if valid_extension(&extension) {
            by_extension
                .entry(extension)
                .or_default()
                .insert(0, config.clone());
        }
    }
}

/// A catalog source chooses one default for ambiguous extensions such as
/// headers. Only a later source adds a fallback layer to that chosen route.
fn replace_config(by_extension: &mut BTreeMap<String, Vec<ServerConfig>>, config: ServerConfig) {
    if !valid_identifier(&config.language_id) || config.candidates.is_empty() {
        return;
    }
    for extension in &config.file_extensions {
        let extension = normalized_extension(extension);
        if valid_extension(&extension) {
            by_extension.insert(extension, vec![config.clone()]);
        }
    }
}

fn normalized_extension(extension: &str) -> String {
    extension.trim_start_matches('.').to_ascii_lowercase()
}

fn valid_identifier(value: &str) -> bool {
    value.chars().next().is_some_and(char::is_alphabetic)
        && value
            .chars()
            .all(|character| character.is_alphanumeric() || "._+-".contains(character))
}

fn valid_extension(value: &str) -> bool {
    value.chars().next().is_some_and(char::is_alphanumeric)
        && value
            .chars()
            .all(|character| character.is_alphanumeric() || "_+-".contains(character))
}

fn expand_path(raw: &str, project_root: &Path) -> Option<PathBuf> {
    let expanded = if let Some(suffix) = raw.strip_prefix("$PROJECT_ROOT/") {
        project_root.join(suffix)
    } else if let Some(suffix) = raw.strip_prefix("$HOME/") {
        PathBuf::from(std::env::var_os("HOME")?).join(suffix)
    } else if raw == "$BUNDLED_HARN_LSP" {
        return bundled_harn_lsp_path(std::env::var_os("BURIN_LSP_BIN").map(PathBuf::from));
    } else {
        PathBuf::from(raw)
    };
    expanded.is_absolute().then_some(expanded)
}

fn bundled_harn_lsp_path(override_path: Option<PathBuf>) -> Option<PathBuf> {
    let bundled_name = format!("harn-lsp{}", std::env::consts::EXE_SUFFIX);
    select_harn_lsp(override_path, || {
        burin_tui_util::paths::find_bundled_binary(&bundled_name)
    })
}

fn select_harn_lsp(
    override_path: Option<PathBuf>,
    find_bundled: impl FnOnce() -> Option<PathBuf>,
) -> Option<PathBuf> {
    override_path
        .filter(|path| path.is_absolute() && is_executable(path))
        .or_else(|| find_bundled().filter(|path| is_executable(path)))
}

fn is_executable(path: &Path) -> bool {
    let Ok(metadata) = path.metadata() else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn prepend_local_candidates(config: &mut ServerConfig, roots: &[PathBuf]) {
    let mut local = Vec::new();
    for root in roots {
        for candidate in &config.candidates {
            // An interpreter is not proof that its -m server module exists.
            if candidate.extra_args.first().is_some_and(|arg| arg == "-m") {
                continue;
            }
            let Some(name) = Path::new(&candidate.path).file_name() else {
                continue;
            };
            if name.to_string_lossy().starts_with('$') {
                continue;
            }
            for directory in LOCAL_BIN_DIRS {
                local.push(Candidate {
                    path: root
                        .join(directory)
                        .join(name)
                        .to_string_lossy()
                        .into_owned(),
                    extra_args: candidate.extra_args.clone(),
                    semantic: None,
                });
            }
        }
    }
    local.append(&mut config.candidates);
    config.candidates = local;
}

fn project_configs(project_root: &Path) -> Vec<ServerConfig> {
    let path = project_root.join(".burin/lsp-servers.json");
    let Ok(bytes) = std::fs::read(path) else {
        return Vec::new();
    };
    serde_json::from_slice::<Vec<ServerConfig>>(&bytes)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|mut config| {
            config
                .candidates
                .retain(|candidate| expand_path(&candidate.path, project_root).is_some());
            (!config.candidates.is_empty()).then_some(config)
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct SuggestionIdentity {
    language: String,
    command: String,
    arguments: Vec<String>,
}

fn metadata_configs(
    project_root: &Path,
    metadata: &MetadataStore,
    builtins: &[ServerConfig],
) -> Vec<ServerConfig> {
    let Ok(entries) = metadata.toolchain_language_servers() else {
        return Vec::new();
    };
    let mut suggestions: BTreeMap<(PathBuf, SuggestionIdentity), BTreeSet<String>> =
        BTreeMap::new();
    let mut identities_by_extension: BTreeMap<(PathBuf, String), BTreeSet<SuggestionIdentity>> =
        BTreeMap::new();
    for (directory, rows) in entries {
        let Some(root) = metadata_directory_root(project_root, &directory) else {
            continue;
        };
        for row in rows {
            let Some((identity, extensions)) = parse_suggestion(&row, builtins) else {
                continue;
            };
            let entry = suggestions
                .entry((root.clone(), identity.clone()))
                .or_default();
            for extension in extensions {
                entry.insert(extension.clone());
                identities_by_extension
                    .entry((root.clone(), extension))
                    .or_default()
                    .insert(identity.clone());
            }
        }
    }
    suggestions
        .into_iter()
        .filter_map(|((root, identity), extensions)| {
            let extensions: Vec<_> = extensions
                .into_iter()
                .filter(|extension| {
                    identities_by_extension[&(root.clone(), extension.clone())].len() == 1
                })
                .collect();
            if extensions.is_empty() {
                return None;
            }
            let mut config = ServerConfig {
                semantic: builtin_semantic(builtins, &identity.language, &identity.command),
                language_id: identity.language,
                server_name: identity.command.clone(),
                candidates: std::iter::once(Candidate {
                    path: identity.command.clone(),
                    extra_args: Vec::new(),
                    semantic: None,
                })
                .chain(path_candidates(&identity.command))
                .collect(),
                arguments: identity.arguments,
                file_extensions: extensions,
                origin: ConfigOrigin::Discovered,
                scope_root: Some(root.clone()),
            };
            let mut roots = vec![root];
            if roots[0] != project_root {
                roots.push(project_root.to_path_buf());
            }
            prepend_local_candidates(&mut config, &roots);
            config
                .file_extensions
                .iter()
                .any(|extension| {
                    config.candidates.iter().any(|candidate| {
                        expand_path(&candidate.path, project_root)
                            .is_some_and(|path| is_executable(&path))
                    }) && valid_extension(extension)
                })
                .then_some(config)
        })
        .collect()
}

fn parse_suggestion(
    row: &Value,
    builtins: &[ServerConfig],
) -> Option<(SuggestionIdentity, Vec<String>)> {
    let language = row.get("languageId")?.as_str()?;
    let command = row.get("command")?.as_str()?;
    if !valid_identifier(language) || !valid_identifier(command) {
        return None;
    }
    let arguments: Vec<String> = match row.get("arguments") {
        Some(value) => serde_json::from_value(value.clone()).ok()?,
        None => builtins
            .iter()
            .find(|config| {
                config.language_id == language
                    && config.candidates.iter().any(|candidate| {
                        Path::new(&candidate.path)
                            .file_name()
                            .is_some_and(|name| name == command)
                    })
            })
            .map(|config| config.arguments.clone())
            .unwrap_or_default(),
    };
    if arguments.len() > 32
        || arguments.iter().any(|argument| {
            argument.is_empty() || argument.len() > 4096 || argument.chars().any(char::is_control)
        })
    {
        return None;
    }
    let extensions = row
        .get("fileExtensions")?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .map(normalized_extension)
        .filter(|extension| valid_extension(extension))
        .collect::<Vec<_>>();
    (!extensions.is_empty()).then_some((
        SuggestionIdentity {
            language: language.to_owned(),
            command: command.to_owned(),
            arguments,
        },
        extensions,
    ))
}

fn metadata_directory_root(project_root: &Path, directory: &str) -> Option<PathBuf> {
    if directory.is_empty() || directory == "." {
        return Some(project_root.to_path_buf());
    }
    if directory.starts_with('/')
        || directory.contains('\\')
        || directory.contains(':')
        || directory
            .split('/')
            .any(|part| part.is_empty() || part == "." || part == "..")
    {
        return None;
    }
    Some(project_root.join(directory))
}

fn path_candidates(command: &str) -> Vec<Candidate> {
    std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
        .map(|directory| Candidate {
            path: directory.join(command).to_string_lossy().into_owned(),
            extra_args: Vec::new(),
            semantic: None,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[cfg(unix)]
    #[test]
    fn a_custom_rust_server_does_not_inherit_rust_analyzers_private_notifications() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let executable = root.path().join("custom-rust-server");
        std::fs::write(&executable, "server").unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir(root.path().join(".burin")).unwrap();
        std::fs::write(
            root.path().join(".burin/lsp-servers.json"),
            json!([{
                "languageId":"rust", "serverName":"Custom Rust server",
                "fileExtensions":["rs"], "candidates":[{"path":executable}]
            }])
            .to_string(),
        )
        .unwrap();
        let registry = LspServerRegistry::for_project(root.path(), true);
        let candidates =
            registry.resolve_candidates("rs", root.path(), &root.path().join("source.rs"));
        assert_eq!(candidates[0].executable, executable);
        assert_eq!(candidates[0].semantic.readiness, Readiness::Initialized);
        assert_eq!(candidates[0].semantic.initialization_options, Value::Null);
    }

    #[cfg(unix)]
    #[test]
    fn a_fallback_rust_analyzer_keeps_its_profile_behind_a_custom_server() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let custom = root.path().join("custom-rust-server");
        let analyzer = root.path().join("rust-analyzer");
        for path in [&custom, &analyzer] {
            std::fs::write(path, "server").unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        std::fs::create_dir(root.path().join(".burin")).unwrap();
        std::fs::write(
            root.path().join(".burin/lsp-servers.json"),
            json!([{
                "languageId":"rust", "serverName":"Custom Rust server",
                "fileExtensions":["rs"],
                "candidates":[{"path":custom},{"path":analyzer}]
            }])
            .to_string(),
        )
        .unwrap();
        let registry = LspServerRegistry::for_project(root.path(), true);
        let candidates =
            registry.resolve_candidates("rs", root.path(), &root.path().join("source.rs"));
        let profile = |executable: &Path| {
            candidates
                .iter()
                .find(|server| server.executable == executable)
                .map(|server| server.semantic.readiness)
        };
        assert_eq!(profile(&custom), Some(Readiness::Initialized));
        assert_eq!(profile(&analyzer), Some(Readiness::Quiescent));
    }

    #[test]
    fn metadata_identifiers_accept_the_same_unicode_letters_as_the_swift_host() {
        assert!(valid_identifier("langage-éclair"));
        assert!(valid_extension("λscript"));
        assert!(!valid_identifier("../server"));
        assert!(!valid_extension("script/other"));
    }

    #[test]
    fn ambiguous_header_extension_has_one_default_language() {
        let project = tempfile::tempdir().expect("temporary project");
        let registry = LspServerRegistry::for_project(project.path(), false);
        assert_eq!(
            registry
                .by_extension
                .get("h")
                .and_then(|servers| servers.first())
                .map(|server| server.language_id.as_str()),
            Some("c")
        );
        assert_eq!(
            registry
                .by_extension
                .get("hh")
                .and_then(|servers| servers.first())
                .map(|server| server.language_id.as_str()),
            Some("cpp")
        );
        assert_eq!(
            registry
                .by_extension
                .get("hxx")
                .and_then(|servers| servers.first())
                .map(|server| server.language_id.as_str()),
            Some("cpp")
        );
    }

    #[test]
    fn scan_suggestions_keep_known_server_startup_arguments() {
        let builtins: Vec<ServerConfig> = serde_json::from_str(BUILTIN_SERVERS).unwrap();
        for (language, command, extension, expected) in [
            ("typescript", "typescript-language-server", "ts", "--stdio"),
            ("cpp", "clangd", "cpp", "--background-index"),
        ] {
            let row = serde_json::json!({"languageId": language, "command": command, "fileExtensions": [extension]});
            assert_eq!(
                parse_suggestion(&row, &builtins).unwrap().0.arguments,
                [expected]
            );
            let mut explicit_empty = row;
            explicit_empty["arguments"] = serde_json::json!([]);
            assert!(parse_suggestion(&explicit_empty, &builtins)
                .unwrap()
                .0
                .arguments
                .is_empty());
        }
    }

    #[test]
    fn a_discovered_server_keeps_the_installed_route_as_fallback() {
        let root = tempfile::tempdir().expect("temporary project");
        let fallback = root.path().join("fallback-lsp");
        let suggested = root.path().join("suggested-lsp");
        for path in [&fallback, &suggested] {
            std::fs::write(path, b"server").expect("server file");
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
                    .expect("executable server");
            }
        }
        let mut by_extension = BTreeMap::new();
        for (name, path) in [("fallback", &fallback), ("suggested", &suggested)] {
            insert_config(
                &mut by_extension,
                ServerConfig {
                    semantic: None,
                    language_id: "vendor".into(),
                    server_name: name.into(),
                    candidates: vec![Candidate {
                        path: path.to_string_lossy().into_owned(),
                        extra_args: Vec::new(),
                        semantic: None,
                    }],
                    arguments: Vec::new(),
                    file_extensions: vec!["vendor".into()],
                    origin: ConfigOrigin::BuiltIn,
                    scope_root: None,
                },
            );
        }
        let registry = LspServerRegistry { by_extension };
        let candidates = registry.resolve_candidates("vendor", root.path(), root.path());
        assert_eq!(candidates.len(), 2);
        assert_eq!(candidates[0].executable, suggested);
        assert_eq!(candidates[1].executable, fallback);
    }

    #[test]
    fn bundled_harn_server_resolves_without_an_environment_override() {
        let bundle = tempfile::tempdir().expect("temporary package");
        let path = bundle
            .path()
            .join(format!("harn-lsp{}", std::env::consts::EXE_SUFFIX));
        std::fs::write(&path, b"server").expect("bundled server");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
                .expect("executable server");
        }
        let selected = select_harn_lsp(None, || Some(path.clone()))
            .expect("packaged Harn LSP is discoverable without an override");
        assert_eq!(selected, path);
        assert!(
            select_harn_lsp(Some(bundle.path().join("missing")), || Some(path.clone())).is_some()
        );
        assert!(select_harn_lsp(None, || None).is_none());
        assert_eq!(
            path.file_name().and_then(|name| name.to_str()),
            Some(format!("harn-lsp{}", std::env::consts::EXE_SUFFIX).as_str())
        );
    }

    #[test]
    fn metadata_rejects_shell_commands_and_ambiguous_extensions() {
        assert!(parse_suggestion(
            &serde_json::json!({
                "languageId": "vendor", "command": "sh -c bad", "fileExtensions": ["vendor"]
            }),
            &[]
        )
        .is_none());
        assert!(metadata_directory_root(Path::new("/repo"), "../outside").is_none());
    }

    #[test]
    fn metadata_arguments_preserve_native_servers_and_reject_malformed_values() {
        let mut row = serde_json::json!({
            "languageId": "typescript", "command": "tsc", "fileExtensions": ["ts"],
            "arguments": ["--lsp", "--stdio"]
        });
        assert_eq!(
            parse_suggestion(&row, &[]).unwrap().0.arguments,
            ["--lsp", "--stdio"]
        );
        for invalid in [
            Value::Null,
            serde_json::json!("--stdio"),
            serde_json::json!([1]),
            serde_json::json!([""]),
            serde_json::json!(["--stdio\n--unexpected"]),
            serde_json::json!(vec!["--stdio"; 33]),
            serde_json::json!(["x".repeat(4097)]),
        ] {
            row["arguments"] = invalid;
            assert!(
                parse_suggestion(&row, &[]).is_none(),
                "invalid arguments: {}",
                row["arguments"]
            );
        }
    }

    #[test]
    fn trusted_project_override_finds_pinned_server() {
        let root = tempfile::tempdir().expect("temporary project");
        std::fs::create_dir_all(root.path().join(".burin")).expect("config directory");
        let server = root.path().join("vendor-lsp");
        std::fs::write(&server, b"server").expect("server file");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&server, std::fs::Permissions::from_mode(0o755))
                .expect("executable server");
        }
        std::fs::write(
            root.path().join(".burin/lsp-servers.json"),
            r#"[{"languageId":"vendor","serverName":"Vendor","candidates":[{"path":"$PROJECT_ROOT/vendor-lsp"}],"fileExtensions":["vendor"]}]"#,
        )
        .expect("config file");
        let trusted = LspServerRegistry::for_project(root.path(), true);
        assert_eq!(
            trusted
                .resolve_candidates("vendor", root.path(), root.path())
                .first()
                .map(|server| server.executable.clone()),
            Some(server)
        );
        assert!(LspServerRegistry::for_project(root.path(), false)
            .resolve_candidates("vendor", root.path(), root.path())
            .is_empty());
    }

    #[test]
    fn enriched_subproject_server_requires_a_real_executable() {
        let root = tempfile::tempdir().expect("temporary project");
        let state = tempfile::tempdir().expect("metadata state");
        let directory = state.path().join("metadata/toolchain");
        std::fs::create_dir_all(&directory).expect("metadata directory");
        std::fs::write(
            directory.join("entries.json"),
            r#"{"namespace":"toolchain","entries":{"packages/vendor":{"languageServers":[{"languageId":"vendor","command":"vendor-lsp","arguments":["--stdio"],"fileExtensions":["vendor"]},{"languageId":"bad","command":"sh -c bad","fileExtensions":["bad"]}]}}}"#,
        )
        .expect("metadata shard");
        let metadata = MetadataStore::at_state_dir(state.path());
        assert!(metadata_configs(root.path(), &metadata, &[]).is_empty());

        let bin = root.path().join("packages/vendor/bin");
        std::fs::create_dir_all(&bin).expect("package bin");
        let server = bin.join("vendor-lsp");
        std::fs::write(&server, b"server").expect("server file");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&server, std::fs::Permissions::from_mode(0o755))
                .expect("executable server");
        }
        let configs = metadata_configs(root.path(), &metadata, &[]);
        assert_eq!(configs.len(), 1);
        assert_eq!(configs[0].arguments, ["--stdio"]);
        let mut by_extension = BTreeMap::new();
        insert_config(&mut by_extension, configs[0].clone());
        let registry = LspServerRegistry { by_extension };
        assert_eq!(
            registry
                .resolve_candidates(
                    "vendor",
                    root.path(),
                    &root.path().join("packages/vendor/source.vendor"),
                )
                .first()
                .map(|server| server.executable.clone()),
            Some(server)
        );
        assert!(registry
            .resolve_candidates("bad", root.path(), root.path())
            .is_empty());
        let conflicting = ["--stdio", "--tcp"].map(|argument| serde_json::json!({
            "languageId": "vendor", "command": "vendor-lsp", "arguments": [argument], "fileExtensions": ["vendor"]
        }));
        std::fs::write(directory.join("entries.json"), serde_json::to_vec(&serde_json::json!({
            "namespace": "toolchain", "entries": {"packages/vendor": {"languageServers": conflicting}}
        })).unwrap()).unwrap();
        assert!(
            metadata_configs(root.path(), &metadata, &[]).is_empty(),
            "conflicting startup arguments need an explicit project choice"
        );
    }

    #[test]
    fn discovered_servers_follow_the_source_subproject() {
        let project = tempfile::tempdir().expect("temporary project");
        let state = tempfile::tempdir().expect("metadata state");
        let directory = state.path().join("metadata/toolchain");
        std::fs::create_dir_all(&directory).expect("metadata directory");
        std::fs::write(
            directory.join("entries.json"),
            r#"{"namespace":"toolchain","entries":{"packages/a":{"languageServers":[{"languageId":"vendor","command":"vendor-lsp","fileExtensions":["vendor"]}]},"packages/b":{"languageServers":[{"languageId":"vendor","command":"vendor-lsp","fileExtensions":["vendor"]}]}}}"#,
        )
        .expect("metadata shard");
        let mut by_extension = BTreeMap::new();
        for package in ["a", "b"] {
            let bin = project.path().join(format!("packages/{package}/bin"));
            std::fs::create_dir_all(&bin).expect("package bin");
            let server = bin.join("vendor-lsp");
            std::fs::write(&server, package).expect("server file");
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&server, std::fs::Permissions::from_mode(0o755))
                    .expect("executable server");
            }
        }
        let metadata = MetadataStore::at_state_dir(state.path());
        for config in metadata_configs(project.path(), &metadata, &[]) {
            insert_config(&mut by_extension, config);
        }
        let registry = LspServerRegistry { by_extension };
        for package in ["a", "b"] {
            let package_root = project.path().join(format!("packages/{package}"));
            let source = package_root.join("source.vendor");
            let selected = registry.resolve_candidates("vendor", project.path(), &source);
            assert_eq!(selected.len(), 1, "each executable is tried once per scope");
            assert_eq!(selected[0].executable, package_root.join("bin/vendor-lsp"));
            assert_eq!(selected[0].workspace_root, package_root);
            assert!(selected
                .iter()
                .all(|server| server.workspace_root == selected[0].workspace_root));
        }
        assert!(registry
            .resolve_candidates(
                "vendor",
                project.path(),
                &project.path().join("other.vendor")
            )
            .is_empty());
        assert!(
            registry
                .resolve_candidates(
                    "vendor",
                    project.path(),
                    &project.path().join("packages/application/source.vendor")
                )
                .is_empty(),
            "a sibling sharing the package's text prefix is outside its path scope"
        );
    }
}
