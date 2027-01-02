//! Writable Harn package boundary for a read-only Burin install, staged once
//! per build under `~/.burin/runtime-packages/<content hash>/`.
//!
//! Harn may refresh its package lock and generations while loading imports, so
//! a read-only bundle needs a private projection of that boundary.
//! Pipeline files are copied too: Harn canonicalizes imports, so a symlink
//! would resolve back into the immutable package and split generation lookup.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::RwLock;

use anyhow::{Context, Result};
use sha2::{Digest, Sha256};

static PACKAGE_SELECTED: RwLock<Option<RuntimePackageSelection>> = RwLock::new(None);

mod retention;
pub use retention::{PruneReport as RuntimePackagePruneReport, RecordingReferences};

#[derive(Clone, Debug, serde::Serialize)]
pub struct RuntimePackageSelection {
    pub source_root: PathBuf,
    pub executed_root: PathBuf,
}

struct PackageLayout {
    manifest: PathBuf,
    lockfile: PathBuf,
    state: PathBuf,
    bundled_projection: bool,
}

impl PackageLayout {
    fn resolve(root: &Path) -> Option<Self> {
        if root.join("harn.toml").is_file() {
            Some(Self {
                manifest: root.join("harn.toml"),
                lockfile: root.join("harn.lock"),
                state: root.join(".harn"),
                bundled_projection: false,
            })
        } else if crate::paths::is_bundled_resource_root(root)
            && (root.join("harn-runtime.toml").is_file()
                || root.join("harn-package-state").exists())
        {
            Some(Self {
                manifest: root.join("harn-runtime.toml"),
                lockfile: root.join("harn-package-state/project/harn.lock"),
                state: root.join("harn-package-state/state"),
                bundled_projection: true,
            })
        } else {
            None
        }
    }
}

pub struct RuntimePackage {
    original_root: PathBuf,
    relative_pipeline: PathBuf,
    staged_root: PathBuf,
    _lease: File,
}

impl RuntimePackage {
    pub fn is_package_root(pipeline_root: &Path) -> bool {
        pipeline_root
            .parent()
            .and_then(PackageLayout::resolve)
            .is_some()
    }

    /// Stage signed app snapshots and read-only materialized packages through
    /// one private boundary. Writable installs and source checkouts keep their
    /// existing direct path; app resources are never probed for writability.
    pub fn prepare(pipeline: &Path, pipeline_root: &Path) -> Result<Option<Self>> {
        Self::prepare_in(&runtime_package_store(), pipeline, pipeline_root)
    }

    /// Collect only packages whose installation and recording ownership was measured.
    /// The read-only recording census runs after candidate leases are claimed.
    pub fn prune_unused(
        recordings: impl FnOnce() -> RecordingReferences,
    ) -> RuntimePackagePruneReport {
        match retention::Store::open(&runtime_package_store()) {
            Ok(store) => store.prune(recordings),
            Err(error) => RuntimePackagePruneReport {
                unmeasured: vec![(runtime_package_store(), error.to_string())],
                ..RuntimePackagePruneReport::default()
            },
        }
    }

    /// The boundary lives at `<store>/<content hash>/`, so every launch of one
    /// build executes its pipelines from the same path. A recording names its
    /// prompt templates by that path; a fresh path per process would make every
    /// replay look like it moved its sources.
    fn prepare_in(store: &Path, pipeline: &Path, pipeline_root: &Path) -> Result<Option<Self>> {
        let Some(package_root) = pipeline_root.parent() else {
            return Ok(None);
        };
        let Some(layout) = PackageLayout::resolve(package_root) else {
            return Ok(None);
        };
        let original_root = pipeline_root
            .canonicalize()
            .context("resolve installed pipeline root")?;
        let selected_pipeline = pipeline
            .canonicalize()
            .context("resolve installed pipeline")?;
        let relative_pipeline = match selected_pipeline.strip_prefix(&original_root) {
            Ok(relative) => relative.to_path_buf(),
            Err(_) => {
                let belongs_to_package = pipeline
                    .ancestors()
                    .skip(1)
                    .filter_map(|ancestor| ancestor.canonicalize().ok())
                    .any(|ancestor| ancestor.starts_with(&original_root));
                anyhow::ensure!(
                    !belongs_to_package,
                    "selected pipeline escapes the installed package"
                );
                return Ok(None);
            }
        };
        if !layout.manifest.is_file() || !layout.lockfile.is_file() || !layout.state.is_dir() {
            anyhow::bail!(
                "installed Harn package is incomplete at {}",
                package_root.display()
            );
        }
        let manifest = fs::read_to_string(&layout.manifest)?;
        let parsed: toml::Value = toml::from_str(&manifest).with_context(|| {
            format!(
                "malformed installed Harn manifest at {}",
                package_root.display()
            )
        })?;
        let capabilities = parsed
            .get("check")
            .and_then(|check| check.get("host_capabilities_path"))
            .and_then(toml::Value::as_str)
            .filter(|path| *path == "harn-static-check-capabilities.json")
            .map(|path| package_root.join(path));
        if let Some(path) = &capabilities {
            anyhow::ensure!(
                fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_file()),
                "installed Harn host capability manifest is missing or invalid: {}",
                path.display()
            );
        }
        if parsed
            .get("package")
            .and_then(toml::Value::as_table)
            .is_none()
        {
            anyhow::bail!(
                "malformed installed Harn manifest at {}: missing [package]",
                package_root.display()
            );
        }
        if retention::is_staged_pipeline_root(store, &original_root) {
            let store = retention::Store::open(store)?;
            let lease = store.lease(original_root.parent().context("runtime package root")?)?;
            return Ok(Some(Self {
                staged_root: original_root.clone(),
                original_root,
                relative_pipeline,
                _lease: lease,
            }));
        }
        if !layout.bundled_projection {
            match tempfile::Builder::new()
                .prefix(".burin-package-probe-")
                .tempfile_in(&layout.state)
            {
                Ok(probe) => {
                    drop(probe);
                    return Ok(None);
                }
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::PermissionDenied
                            | std::io::ErrorKind::ReadOnlyFilesystem
                    ) => {}
                Err(error) => {
                    return Err(error).with_context(|| {
                        format!(
                            "inspect installed Harn package at {}",
                            package_root.display()
                        )
                    });
                }
            }
        }
        let mut files = vec![
            ("harn.toml", layout.manifest.clone()),
            ("harn.lock", layout.lockfile.clone()),
        ];
        files.extend(capabilities.map(|path| ("harn-static-check-capabilities.json", path)));
        let trees = [
            (".harn", layout.state.as_path()),
            ("pipelines", pipeline_root),
        ];
        let package_id = retention::package_id(&content_hash(&files, &trees)?);
        let store = retention::Store::open(store)?;
        let published = store.root.join(package_id);
        if published.is_dir() && !published_intact(&published, &files, pipeline_root) {
            let lease = store.repair_lease(&published)?;
            drop(lease);
            set_aside(&store.root, &published)?;
        }
        if !published.is_dir() {
            publish(&store.root, &published, &files, &trees)?;
        }
        let lease = store.lease(&published)?;
        store.record_installation(
            &published,
            &original_root,
            owned_digest(&files, pipeline_root)?,
        )?;
        let staged_root = published
            .join("pipelines")
            .canonicalize()
            .context("resolve staged pipeline root")?;
        if layout.bundled_projection {
            let gaps = crate::paths::pinned_pipeline_gaps(&staged_root);
            anyhow::ensure!(gaps.is_empty(), "incomplete bundled Harn package: {gaps:?}");
        }
        Ok(Some(Self {
            original_root,
            relative_pipeline,
            staged_root,
            _lease: lease,
        }))
    }

    pub fn pipeline(&self) -> PathBuf {
        self.staged_root.join(&self.relative_pipeline)
    }

    pub fn pipeline_root(&self) -> &Path {
        &self.staged_root
    }

    pub fn map_pipeline_path(&self, path: &Path) -> Option<PathBuf> {
        path.canonicalize()
            .ok()?
            .strip_prefix(&self.original_root)
            .ok()
            .map(|relative| self.staged_root.join(relative))
    }

    /// Called only before runtime threads start. Child processes inherit the
    /// same package selection; the caller must retain this guard until exit.
    pub fn select_for_process(&self) {
        // SAFETY: callers prepare the package during single-threaded startup.
        unsafe {
            std::env::set_var("BURIN_PIPELINE", self.pipeline());
            std::env::set_var("BURIN_PIPELINE_DIR", &self.staged_root);
        }
        *PACKAGE_SELECTED
            .write()
            .expect("runtime package selection lock") = Some(RuntimePackageSelection {
            source_root: self.original_root.clone(),
            executed_root: self.staged_root.clone(),
        });
    }

    pub fn is_selected() -> bool {
        PACKAGE_SELECTED
            .read()
            .expect("runtime package selection lock")
            .is_some()
    }

    pub fn selected_projection_for(root: &Path) -> Option<RuntimePackageSelection> {
        PACKAGE_SELECTED
            .read()
            .expect("runtime package selection lock")
            .clone()
            .filter(|selection| selection.executed_root == root)
    }
}

fn runtime_package_store() -> PathBuf {
    crate::paths::burin_home()
        .unwrap_or_else(|| std::env::temp_dir().join("burin"))
        .join("runtime-packages")
}

fn owned_digest(files: &[(&str, PathBuf)], pipeline_root: &Path) -> Result<String> {
    content_hash(files, &[("pipelines", pipeline_root)])
}

fn installed_owned_digest(pipeline_root: &Path) -> Result<Option<String>> {
    match fs::symlink_metadata(pipeline_root) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
        Ok(metadata) => anyhow::ensure!(
            metadata.is_dir(),
            "installed runtime root is not a real directory"
        ),
    }
    let package_root = pipeline_root.parent().context("installed package root")?;
    let layout =
        PackageLayout::resolve(package_root).context("installed package identity is unmeasured")?;
    let parsed: toml::Value = toml::from_str(&fs::read_to_string(&layout.manifest)?)?;
    let mut files = vec![
        ("harn.toml", layout.manifest),
        ("harn.lock", layout.lockfile),
    ];
    if parsed
        .get("check")
        .and_then(|check| check.get("host_capabilities_path"))
        .and_then(toml::Value::as_str)
        == Some("harn-static-check-capabilities.json")
    {
        files.push((
            "harn-static-check-capabilities.json",
            package_root.join("harn-static-check-capabilities.json"),
        ));
    }
    owned_digest(&files, pipeline_root).map(Some)
}

/// Build the boundary in a private directory beside its final name, then
/// rename it into place, so no process ever sees a partial one. A published
/// directory is never rewritten: when another process published the same
/// content first, its copy wins and this one is removed.
fn publish(
    store: &Path,
    published: &Path,
    files: &[(&str, PathBuf)],
    trees: &[(&str, &Path)],
) -> Result<()> {
    fs::create_dir_all(store)
        .with_context(|| format!("create runtime package store {}", store.display()))?;
    let staging = tempfile::Builder::new()
        .prefix(".staging-")
        .tempdir_in(store)
        .context("create private Harn package boundary")?;
    for (name, source) in files {
        let dest = staging.path().join(name);
        fs::copy(source, &dest).with_context(|| format!("stage bundled {name}"))?;
        writable(&dest)?;
    }
    for (name, source) in trees {
        copy_tree(source, &staging.path().join(name))?;
    }
    let staging = staging.keep();
    if let Err(error) = fs::rename(&staging, published) {
        let _ = fs::remove_dir_all(&staging);
        if !published.is_dir() {
            return Err(error)
                .with_context(|| format!("publish runtime package {}", published.display()));
        }
    }
    Ok(())
}

/// A published boundary outlives the process, so an edit made inside it would
/// otherwise run on every later launch. Re-hash what Burin owns there against
/// the installed source. The lockfile and `.harn` are Harn's to refresh while
/// it loads, so they are not compared.
fn published_intact(published: &Path, files: &[(&str, PathBuf)], pipeline_root: &Path) -> bool {
    let owned = |root: Option<&Path>| -> Vec<(&str, PathBuf)> {
        files
            .iter()
            .filter(|(name, _)| *name != "harn.lock")
            .map(|(name, source)| {
                (
                    *name,
                    root.map_or_else(|| source.clone(), |root| root.join(name)),
                )
            })
            .collect()
    };
    let installed = content_hash(&owned(None), &[("pipelines", pipeline_root)]);
    let staged = content_hash(
        &owned(Some(published)),
        &[("pipelines", &published.join("pipelines"))],
    );
    matches!((installed, staged), (Ok(installed), Ok(staged)) if installed == staged)
}

/// Move a damaged boundary out of its name so it can be published again.
fn set_aside(store: &Path, published: &Path) -> Result<()> {
    let aside = tempfile::Builder::new()
        .prefix(".stale-")
        .tempdir_in(store)
        .context("set aside a modified runtime package")?;
    if let Err(error) = fs::rename(published, aside.path().join("package")) {
        if published.is_dir() {
            return Err(error).with_context(|| {
                format!("set aside modified runtime package {}", published.display())
            });
        }
    }
    Ok(())
}

/// SHA-256 over every staged name and byte, in a fixed order.
fn content_hash(files: &[(&str, PathBuf)], trees: &[(&str, &Path)]) -> Result<String> {
    let mut digest = Sha256::new();
    for (name, source) in files {
        hash_file(&mut digest, Path::new(name), source)?;
    }
    for (name, source) in trees {
        let root = source.canonicalize()?;
        hash_tree(&mut digest, Path::new(name), source, &root)?;
    }
    Ok(hex::encode(digest.finalize()))
}

fn hash_tree(digest: &mut Sha256, name: &Path, from: &Path, root: &Path) -> Result<()> {
    digest.update(format!("dir\0{}\0", name.display()));
    let mut entries = fs::read_dir(from)
        .with_context(|| format!("read {}", from.display()))?
        .collect::<std::io::Result<Vec<_>>>()?;
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let source = entry.path();
        let child = name.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            hash_tree(digest, &child, &source, root)?;
        } else if kind.is_file() || kind.is_symlink() {
            hash_file(digest, &child, &linked_file(&source, kind, root)?)?;
        } else {
            anyhow::bail!("unsupported bundled package entry: {}", source.display());
        }
    }
    Ok(())
}

fn hash_file(digest: &mut Sha256, name: &Path, source: &Path) -> Result<()> {
    let bytes = fs::read(source).with_context(|| format!("read {}", source.display()))?;
    digest.update(format!("file\0{}\0{}\0", name.display(), bytes.len()));
    digest.update(&bytes);
    Ok(())
}

/// The file a package entry stages: itself, or the in-package file it links to.
fn linked_file(source: &Path, kind: fs::FileType, root: &Path) -> Result<PathBuf> {
    if !kind.is_symlink() {
        return Ok(source.to_path_buf());
    }
    let resolved = source.canonicalize()?;
    if !resolved.starts_with(root) || !resolved.is_file() {
        anyhow::bail!("unsafe bundled package link: {}", source.display());
    }
    Ok(resolved)
}

fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    let root = from.canonicalize()?;
    copy_tree_with_root(from, to, &root)
}

fn copy_tree_with_root(from: &Path, to: &Path, root: &Path) -> Result<()> {
    fs::create_dir(to).with_context(|| format!("stage {}", from.display()))?;
    for entry in fs::read_dir(from).with_context(|| format!("read {}", from.display()))? {
        let entry = entry?;
        let source = entry.path();
        let destination = to.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_tree_with_root(&source, &destination, root)?;
        } else if kind.is_file() || kind.is_symlink() {
            fs::copy(linked_file(&source, kind, root)?, &destination)
                .with_context(|| format!("stage {}", source.display()))?;
            writable(&destination)?;
        } else {
            anyhow::bail!("unsupported bundled package entry: {}", source.display());
        }
    }
    Ok(())
}

fn writable(path: &Path) -> Result<()> {
    let mut permissions = fs::metadata(path)?.permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        permissions.set_mode(permissions.mode() | 0o200);
    }
    #[cfg(windows)]
    permissions.set_readonly(false);
    fs::set_permissions(path, permissions)
        .with_context(|| format!("make staged package file writable: {}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROJECTED_MANIFEST: &str = "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\n[asset_roots]\nprompts = \"pipelines\"\n[check]\nhost_capabilities_path = \"harn-static-check-capabilities.json\"\n";

    fn fixture(root: &Path) -> (PathBuf, PathBuf) {
        let package = root.join("bundle");
        let pipelines = package.join("pipelines");
        fs::create_dir_all(pipelines.join("mode")).unwrap();
        fs::create_dir(package.join(".harn")).unwrap();
        fs::write(
            package.join("harn.toml"),
            "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\n",
        )
        .unwrap();
        fs::write(package.join("harn.lock"), "version = 4\n").unwrap();
        fs::write(package.join("harn-static-check-capabilities.json"), "{}").unwrap();
        fs::write(pipelines.join("mode/auto.harn"), "fn main() {}\n").unwrap();
        let pipeline = pipelines.join("mode/auto.harn");
        (pipelines, pipeline)
    }

    fn projection_fixture(root: &Path) -> (PathBuf, PathBuf) {
        projection_fixture_at(&root.join("burin_BurinCore.bundle/Contents/Resources"))
    }

    fn projection_fixture_at(resources: &Path) -> (PathBuf, PathBuf) {
        let pipelines = resources.join("pipelines");
        let pipeline = pipelines.join("mode/auto.harn");
        fs::create_dir_all(pipeline.parent().unwrap()).unwrap();
        fs::write(&pipeline, "fn main() {}\n").unwrap();
        let projection = resources.join("harn-package-state");
        fs::create_dir_all(projection.join("project")).unwrap();
        fs::create_dir(projection.join("state")).unwrap();
        fs::write(projection.join("project/harn.lock"), "version = 4\n").unwrap();
        fs::write(resources.join("harn-runtime.toml"), PROJECTED_MANIFEST).unwrap();
        fs::write(resources.join("harn-static-check-capabilities.json"), "{}").unwrap();
        generation_fixture(&projection.join("state"));
        (pipelines, pipeline)
    }

    fn generation_fixture(state: &Path) {
        fs::write(
            state.join("package-current.toml"),
            "schema_version = 1\ngeneration = \"fixture\"\n",
        )
        .unwrap();
        let generation = state.join("package-generations/fixture");
        fs::create_dir_all(generation.join("packages/fixture-lib")).unwrap();
        for name in ["generation.toml", "harn.lock", "lease.lock"] {
            fs::write(generation.join(name), "fixture generation\n").unwrap();
        }
        fs::write(
            generation.join("packages/fixture-lib/default.harn"),
            "pub fn answer() -> int { return 42 }\n",
        )
        .unwrap();
    }

    #[test]
    fn bundled_snapshot_stages_the_existing_locked_generation_without_touching_resources() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let resources = root.parent().unwrap();
        let source_state = resources.join("harn-package-state/state");
        let pointer = fs::read(source_state.join("package-current.toml")).unwrap();
        assert!(RuntimePackage::is_package_root(&root));
        let staged = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .unwrap()
            .expect("app snapshots must stage even on writable development volumes");
        assert_ne!(staged.pipeline_root(), root);
        assert_eq!(
            staged.pipeline_root(),
            staged.pipeline_root().canonicalize().unwrap()
        );
        assert_eq!(staged.original_root, root.canonicalize().unwrap());
        assert_eq!(
            fs::read(staged.pipeline()).unwrap(),
            fs::read(&pipeline).unwrap()
        );
        let boundary = staged.pipeline_root().parent().unwrap();
        assert_eq!(
            fs::read(boundary.join("harn-static-check-capabilities.json")).unwrap(),
            fs::read(resources.join("harn-static-check-capabilities.json")).unwrap()
        );
        assert_eq!(
            fs::read(boundary.join("harn.toml")).unwrap(),
            fs::read(resources.join("harn-runtime.toml")).unwrap()
        );
        assert_eq!(
            fs::read(boundary.join(".harn/package-current.toml")).unwrap(),
            pointer
        );
        assert_eq!(
            fs::read(
                boundary
                    .join(".harn/package-generations/fixture/packages/fixture-lib/default.harn")
            )
            .unwrap(),
            fs::read(
                source_state.join("package-generations/fixture/packages/fixture-lib/default.harn")
            )
            .unwrap()
        );
        assert!(crate::paths::pinned_pipeline_gaps(staged.pipeline_root()).is_empty());
        assert!(!resources.join("harn.toml").exists());
        assert!(!resources.join(".harn").exists());
        assert_eq!(
            fs::read(source_state.join("package-current.toml")).unwrap(),
            pointer
        );
        let staged_root = staged.pipeline_root().to_owned();
        drop(staged);
        assert!(
            staged_root.is_dir(),
            "a published boundary outlives the process"
        );
        assert!(pipeline.is_file(), "staging must preserve signed resources");
    }

    // A sibling's pre-exec child can retain a lease descriptor after drop.
    // Repair and collection assertions create their leases in fresh processes.
    rusty_fork::rusty_fork_test! {
    #![rusty_fork(timeout_ms = 30_000)]

    /// An edit inside a published boundary must not run on the next launch of
    /// the signed app: the next prepare republishes the installed bytes.
    #[test]
    fn a_modified_published_pipeline_is_replaced_on_the_next_launch() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let staged = first.pipeline();
        drop(first);
        fs::write(&staged, "fn main() { tampered() }\n").unwrap();
        let next = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        assert_eq!(next.pipeline(), staged, "the same build keeps its path");
        assert_eq!(
            fs::read(next.pipeline()).unwrap(),
            fs::read(&pipeline).unwrap()
        );
        let entries: Vec<_> = fs::read_dir(&store)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(entries.len(), 1, "the damaged copy is removed: {entries:?}");
    }
    }

    /// A replay names prompt templates by the recording's pipeline root, so a
    /// second launch of the same build must execute from that same root.
    #[test]
    fn the_same_build_launched_twice_executes_the_same_pipeline_root() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let first_root = first.pipeline_root().to_owned();
        drop(first);
        let second = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        assert_eq!(second.pipeline_root(), first_root);
        let published: Vec<_> = fs::read_dir(&store)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(published.len(), 1, "no staging leftovers: {published:?}");

        fs::write(&pipeline, "fn main() { log(1) }\n").unwrap();
        let changed = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        assert_ne!(
            changed.pipeline_root(),
            first_root,
            "another build stages apart"
        );
        assert_eq!(
            fs::read(first_root.join("mode/auto.harn")).unwrap(),
            b"fn main() {}\n"
        );
    }

    #[test]
    fn bundled_snapshot_refuses_a_missing_active_generation() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        fs::remove_file(
            root.parent()
                .unwrap()
                .join("harn-package-state/state/package-generations/fixture/generation.toml"),
        )
        .unwrap();
        let error = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .err()
            .expect("a partial snapshot must refuse");
        assert!(
            error.to_string().contains("installed package generation"),
            "{error}"
        );
    }

    #[test]
    fn bundled_snapshot_refuses_missing_projection_inputs() {
        for missing in [
            "harn-runtime.toml",
            "harn-static-check-capabilities.json",
            "harn-package-state/project/harn.lock",
            "harn-package-state/state/package-current.toml",
        ] {
            let temp = tempfile::tempdir().unwrap();
            let (root, pipeline) = projection_fixture(temp.path());
            fs::remove_file(root.parent().unwrap().join(missing)).unwrap();
            assert!(RuntimePackage::is_package_root(&root));
            assert!(
                RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root).is_err(),
                "missing {missing} must not fall back"
            );
        }
    }

    #[test]
    fn source_resources_with_a_projection_keep_their_existing_boundary() {
        let temp = tempfile::tempdir().unwrap();
        let resources = temp.path().join("Sources/BurinCore/Resources");
        let (root, _) = projection_fixture_at(&resources);
        assert!(!RuntimePackage::is_package_root(&root));
        assert!(RuntimePackage::prepare_in(
            &temp.path().join("store"),
            &root.join("mode/auto.harn"),
            &root
        )
        .unwrap()
        .is_none());
        assert!(!resources.join("harn.toml").exists());
    }

    #[cfg(unix)]
    #[test]
    fn explicit_pipeline_alias_stages_the_canonical_selected_package() {
        let temp = tempfile::tempdir().unwrap();
        let (root, _) = fixture(temp.path());
        let resources = root.parent().unwrap();
        fs::write(resources.join("harn.toml"), PROJECTED_MANIFEST).unwrap();
        generation_fixture(&resources.join(".harn"));
        let alias = temp.path().join("selected-alias");
        std::os::unix::fs::symlink(resources, &alias).unwrap();
        let pipeline = alias.join("pipelines/mode/auto.harn");
        let selected = crate::paths::resolve_pipelines_root_with_environment(None, &|name| {
            (name == "BURIN_PIPELINE").then(|| pipeline.clone().into_os_string())
        })
        .expect("the valid explicit selector must resolve");
        assert_eq!(
            selected.source,
            crate::paths::PipelineRootSource::SelectorEnv
        );
        assert_eq!(selected.root, root.canonicalize().unwrap());
        assert!(
            !pipeline.starts_with(&selected.root),
            "the entry really uses another path spelling"
        );
        let state = resources.join(".harn");
        let mut permissions = fs::metadata(&state).unwrap().permissions();
        permissions.set_readonly(true);
        fs::set_permissions(&state, permissions).unwrap();
        let result =
            RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &selected.root);
        writable(&state).unwrap();
        let staged = result
            .unwrap()
            .expect("the selected read-only package must stage through its alias");
        assert_eq!(staged.map_pipeline_path(&pipeline), Some(staged.pipeline()));
        assert!(staged.pipeline().is_file());
    }

    #[cfg(unix)]
    #[test]
    fn an_aliased_in_tree_pipeline_symlink_cannot_escape_the_package() {
        let temp = tempfile::tempdir().unwrap();
        let (root, _) = projection_fixture(temp.path());
        let outside = temp.path().join("outside.harn");
        fs::write(&outside, "fn main() {}\n").unwrap();
        std::os::unix::fs::symlink(&outside, root.join("mode/escape.harn")).unwrap();
        let alias = temp.path().join("selected-alias");
        std::os::unix::fs::symlink(root.parent().unwrap(), &alias).unwrap();
        let error = RuntimePackage::prepare_in(
            &temp.path().join("store"),
            &alias.join("pipelines/mode/escape.harn"),
            &root.canonicalize().unwrap(),
        )
        .err()
        .expect("an aliased entry must not escape its selected package");
        assert!(error.to_string().contains("escapes"), "{error}");
        assert!(
            RuntimePackage::prepare_in(&temp.path().join("store"), &outside, &root)
                .unwrap()
                .is_none(),
            "an unrelated explicit entry still owns its own boundary"
        );
    }

    #[test]
    fn writable_package_uses_the_installed_boundary_directly() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = fixture(temp.path());
        assert!(
            RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
                .unwrap()
                .is_none()
        );
        assert_eq!(
            fs::read_dir(root.parent().unwrap().join(".harn"))
                .unwrap()
                .count(),
            0
        );
    }

    #[test]
    fn readonly_package_stages_a_private_boundary() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = fixture(temp.path());
        let state = root.parent().unwrap().join(".harn");
        let mut mode = fs::metadata(&state).unwrap().permissions();
        mode.set_readonly(true);
        fs::set_permissions(&state, mode).unwrap();
        let result = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .unwrap()
            .unwrap();
        assert!(result.pipeline().is_file());
        assert_ne!(result.pipeline_root(), root);
        assert_eq!(result.map_pipeline_path(&pipeline), Some(result.pipeline()));
        assert!(result
            .map_pipeline_path(&temp.path().join("outside.harn"))
            .is_none());
        assert!(!state.join("package-install.lock").exists());
        writable(&state).unwrap();
    }

    #[test]
    fn incomplete_package_refuses_instead_of_falling_back_to_an_untrusted_boundary() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = fixture(temp.path());
        fs::remove_file(root.parent().unwrap().join("harn.lock")).unwrap();
        let error = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .err()
            .unwrap();
        assert!(error.to_string().contains("incomplete"), "{error}");
    }

    #[test]
    fn malformed_manifest_refuses_before_harn_starts() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = fixture(temp.path());
        fs::write(root.parent().unwrap().join("harn.toml"), "[package\n").unwrap();
        let error = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .err()
            .unwrap();
        assert!(error.to_string().contains("malformed"), "{error}");
    }

    #[cfg(unix)]
    #[test]
    fn staged_package_refuses_a_link_outside_the_bundle() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = fixture(temp.path());
        let outside = temp.path().join("outside-secret");
        fs::write(&outside, "not part of the package").unwrap();
        let state = root.parent().unwrap().join(".harn");
        std::os::unix::fs::symlink(&outside, state.join("escape")).unwrap();
        let mut mode = fs::metadata(&state).unwrap().permissions();
        mode.set_readonly(true);
        fs::set_permissions(&state, mode).unwrap();
        let error = RuntimePackage::prepare_in(&temp.path().join("store"), &pipeline, &root)
            .err()
            .unwrap();
        assert!(
            error.to_string().contains("unsafe bundled package link"),
            "{error}"
        );
        writable(&state).unwrap();
    }

    fn prune(store: &Path, references: RecordingReferences) -> RuntimePackagePruneReport {
        retention::Store::open(store).unwrap().prune(|| references)
    }

    rusty_fork::rusty_fork_test! {
    #![rusty_fork(timeout_ms = 30_000)]

    #[test]
    fn retention_reclaims_a_replaced_build_but_keeps_the_installed_build() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let first_root = first.pipeline_root().parent().unwrap().to_path_buf();
        drop(first);
        let before = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert_eq!(before.kept, std::slice::from_ref(&first_root));
        assert!(before.removed.is_empty());
        fs::write(&pipeline, "fn main() { log(2) }\n").unwrap();
        let next = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let next_root = next.pipeline_root().parent().unwrap().to_path_buf();
        let after = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert_eq!(after.removed, std::slice::from_ref(&first_root));
        assert_eq!(after.kept, [next_root]);
        assert!(!first_root.exists());
        assert!(next.pipeline().is_file());
    }

    #[test]
    fn retention_preserves_recorded_unknown_and_legacy_packages() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let recorded = first.pipeline_root().to_path_buf();
        let old = recorded.parent().unwrap().to_path_buf();
        drop(first);
        fs::write(&pipeline, "fn main() { log(2) }\n").unwrap();
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let retained = prune(&store, RecordingReferences::Complete(vec![recorded]));
        assert!(retained.kept.contains(&old));
        assert!(retained.removed.is_empty());
        let unknown = prune(
            &store,
            RecordingReferences::Unmeasured("unreadable recording index".into()),
        );
        assert_eq!(unknown.unmeasured.len(), 1);
        assert_eq!(unknown.kept.len(), 1);
        assert!(unknown.removed.is_empty());
        fs::remove_file(old.join(retention::METADATA)).unwrap();
        let legacy = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert_eq!(legacy.unmeasured.len(), 1);
        assert_eq!(legacy.unmeasured[0].0, old);
        assert!(old.is_dir());
        assert!(current.pipeline().is_file());
    }

    #[test]
    fn retention_reclaims_a_replaced_lockfile_without_pipeline_changes() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let old = first.pipeline_root().parent().unwrap().to_path_buf();
        drop(first);
        fs::write(
            root.parent()
                .unwrap()
                .join("harn-package-state/project/harn.lock"),
            "version = 4\n# installed dependencies changed\n",
        )
        .unwrap();
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let result = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert_eq!(result.removed, [old]);
        assert!(current.pipeline().is_file());
    }

    #[test]
    fn lease_managed_packages_do_not_adopt_paths_used_by_legacy_binaries() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().canonicalize().unwrap().join("store");
        let resources = root.parent().unwrap();
        let files = vec![
            ("harn.toml", resources.join("harn-runtime.toml")),
            (
                "harn.lock",
                resources.join("harn-package-state/project/harn.lock"),
            ),
            (
                "harn-static-check-capabilities.json",
                resources.join("harn-static-check-capabilities.json"),
            ),
        ];
        let state = resources.join("harn-package-state/state");
        let trees = [(".harn", state.as_path()), ("pipelines", root.as_path())];
        let legacy = store.join(content_hash(&files, &trees).unwrap());
        publish(&store, &legacy, &files, &trees).unwrap();
        assert!(legacy.join("pipelines/mode/auto.harn").is_file());
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        assert_ne!(current.pipeline_root().parent().unwrap(), legacy);
        let result = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert!(result.removed.is_empty());
        assert_eq!(result.unmeasured.len(), 1);
        assert_eq!(result.unmeasured[0].0, legacy);
        assert!(legacy.join("pipelines/mode/auto.harn").is_file());
        assert!(!legacy.join(retention::METADATA).exists());
    }

    #[test]
    fn a_staged_child_acquires_its_own_runtime_package_lease() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let parent = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let child = RuntimePackage::prepare_in(&store, &parent.pipeline(), parent.pipeline_root())
            .unwrap()
            .expect("a staged path needs its own process lease");
        assert_eq!(child.pipeline(), parent.pipeline());
        drop(parent);
        fs::write(&pipeline, "fn main() { log(2) }\n").unwrap();
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let held = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert!(held
            .kept
            .contains(&child.pipeline_root().parent().unwrap().to_path_buf()));
        assert!(held.removed.is_empty());
        drop(child);
        assert_eq!(
            prune(&store, RecordingReferences::Complete(Vec::new()))
                .removed
                .len(),
            1
        );
        assert!(current.pipeline().is_file());
    }

    #[test]
    fn retention_claims_leases_before_measuring_recordings() {
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let first = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let recorded = first.pipeline_root().to_path_buf();
        let old = recorded.parent().unwrap().to_path_buf();
        drop(first);
        fs::write(&pipeline, "fn main() { log(2) }\n").unwrap();
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let live = current.pipeline_root().parent().unwrap().to_path_buf();
        let result = retention::Store::open(&store).unwrap().prune(|| {
            let competing = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(old.join(".burin-runtime-package.lease"))
                .unwrap();
            assert!(matches!(
                competing.try_lock(),
                Err(std::fs::TryLockError::WouldBlock)
            ));
            drop(current);
            RecordingReferences::Complete(vec![recorded])
        });
        assert!(result.kept.contains(&old));
        assert!(result.kept.contains(&live));
        assert!(result.removed.is_empty());
        assert!(result.unmeasured.is_empty());
    }

    }

    #[test]
    fn runtime_package_retention_lease_child() {
        use std::io::{Read as _, Write as _};
        let Some(base) = std::env::var_os("BURIN_RUNTIME_PACKAGE_LEASE_TEST_ROOT") else {
            return;
        };
        let base = PathBuf::from(base);
        let root = base.join("burin_BurinCore.bundle/Contents/Resources/pipelines");
        let package =
            RuntimePackage::prepare_in(&base.join("store"), &root.join("mode/auto.harn"), &root)
                .unwrap()
                .unwrap();
        println!("runtime-package-leased");
        std::io::stdout().flush().unwrap();
        let mut release = [0];
        let _ = std::io::stdin().read(&mut release).unwrap();
        drop(package);
    }

    #[test]
    fn retention_never_removes_a_package_held_by_another_process() {
        use std::io::{BufRead as _, Read as _, Write as _};
        use std::process::{Child, Command, Stdio};
        struct HeldChild(Child);
        impl Drop for HeldChild {
            fn drop(&mut self) {
                if let Some(mut input) = self.0.stdin.take() {
                    let _ = input.write_all(&[1]);
                }
                let _ = self.0.wait();
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let (root, pipeline) = projection_fixture(temp.path());
        let store = temp.path().join("store");
        let initial = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let old = initial.pipeline_root().parent().unwrap().to_path_buf();
        drop(initial);
        let mut child = HeldChild(
            Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "runtime_package::tests::runtime_package_retention_lease_child",
                    "--nocapture",
                ])
                .env("BURIN_RUNTIME_PACKAGE_LEASE_TEST_ROOT", temp.path())
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let mut output = std::io::BufReader::new(child.0.stdout.take().unwrap());
        let mut leased = false;
        loop {
            let mut line = String::new();
            if output.read_line(&mut line).unwrap() == 0 {
                break;
            }
            if line.contains("runtime-package-leased") {
                leased = true;
                break;
            }
        }
        assert!(leased, "the child never acquired the package lease");
        fs::write(&pipeline, "fn main() { log(2) }\n").unwrap();
        let current = RuntimePackage::prepare_in(&store, &pipeline, &root)
            .unwrap()
            .unwrap();
        let active = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert!(active.kept.contains(&old));
        assert!(active.removed.is_empty());
        child.0.stdin.take().unwrap().write_all(&[1]).unwrap();
        output.read_to_string(&mut String::new()).unwrap();
        assert!(child.0.wait().unwrap().success());
        drop(child);
        let closed = prune(&store, RecordingReferences::Complete(Vec::new()));
        assert_eq!(closed.removed, [old]);
        assert!(current.pipeline().is_file());
    }
}
