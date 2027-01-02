//! Literal environment names read directly or through std/config helpers are
//! declared by the host or exempt for a stated reason. Dynamic keys passed
//! through other product helpers are outside this scan.
//!
//! # Why this exists rather than a row-by-row fix
//!
//! A granted session environment is not inert on the currently pinned
//! runtime. It bounds child processes only once the runtime consults the
//! policy at the spawn seam, but `harness.env` inside a pipeline consults it
//! today. So a name a pipeline reads and this table omits does not fail: it
//! reads as nil, and the run continues with a silently wrong default. That is
//! how an armed feature flag came back unset, with a green exit code and no
//! error anywhere.
//!
//! A missing name is therefore invisible at runtime by construction, and the
//! only place it can be caught is here, before the fact.

use std::collections::BTreeSet;
use std::path::PathBuf;

/// Names a pipeline reads that the host must not put on the granted list.
///
/// Each entry says who supplies it instead. A credential is never listed
/// in [`super::super::HOST_RUNTIME_ENVIRONMENT`] on purpose: provider
/// credentials reach a run through the catalog's own `auth_env` names,
/// appended per run, so the table itself stays free of secrets.
const EXEMPT: &[(&str, &str)] = &[
    (
        "HOME",
        "a POSIX essential already on the runtime's own allowlist",
    ),
    (
        "SSH_CLIENT",
        "ambient session state, read to detect a remote session",
    ),
    (
        "SSH_CONNECTION",
        "ambient session state, read to detect a remote session",
    ),
    (
        "SSH_TTY",
        "ambient session state, read to detect a remote session",
    ),
    (
        "XDG_CONFIG_HOME",
        "a base directory already on the runtime's own allowlist",
    ),
];

fn pipelines_dir() -> PathBuf {
    let mut current = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    for _ in 0..10 {
        let candidate = current.join("Sources/BurinCore/Resources/pipelines");
        if candidate.join("mode/auto.harn").exists() {
            return candidate;
        }
        match current.parent() {
            Some(parent) => current = parent.to_path_buf(),
            None => break,
        }
    }
    panic!("could not locate the bundled pipelines directory");
}

fn names_read_by_source(source: &str) -> BTreeSet<String> {
    use harn_parser::{Node, SNode};

    fn environment(node: &SNode) -> bool {
        matches!(&node.node, Node::Identifier(name) if name == "env")
            || matches!(&node.node, Node::PropertyAccess { property, .. } if property == "env")
    }

    let program = harn_parser::parse_source(source).expect("parse pipeline environment reads");
    let config_helpers: BTreeSet<&str> = program
        .iter()
        .filter_map(|node| match &node.node {
            Node::SelectiveImport { names, path, .. } if path == "std/config" => Some(names),
            _ => None,
        })
        .flatten()
        .map(String::as_str)
        .filter(|name| {
            matches!(
                *name,
                "env_bool" | "env_str" | "env_int" | "env_float" | "env_list" | "model_from_env"
            )
        })
        .collect();
    let mut found = BTreeSet::new();
    harn_parser::visit::walk_program_unattributed_interpolated(source, &program, &mut |node| {
        let name = match &node.node {
            Node::MethodCall {
                object,
                method,
                args,
            } if matches!(method.as_str(), "get" | "get_or") && environment(object) => args.first(),
            Node::FunctionCall { name, args, .. }
                if config_helpers.contains(name.as_str())
                    && args.first().is_some_and(environment) =>
            {
                args.get(1)
            }
            _ => None,
        };
        if let Some(Node::StringLiteral(name) | Node::RawStringLiteral(name)) =
            name.map(|node| &node.node)
        {
            found.insert(name.clone());
        }
    });
    found
}

/// Parse code, including std/config helpers and interpolation. Prompt
/// assets are model input, so their example variable names are excluded.
fn names_read_by_pipelines(dir: &std::path::Path, found: &mut BTreeSet<String>) {
    for entry in std::fs::read_dir(dir).expect("read the pipelines directory") {
        let path = entry.expect("read a pipelines entry").path();
        if path.is_dir() {
            names_read_by_pipelines(&path, found);
            continue;
        }
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or_default();
        if !name.ends_with(".harn") {
            continue;
        }
        let text = std::fs::read_to_string(&path).expect("read a pipeline source");
        found.extend(names_read_by_source(&text));
    }
}

#[test]
fn environment_census_reaches_real_readers_and_ignores_prose() {
    let source = std::fs::read_to_string(pipelines_dir().join("lib/runtime/llm-caller.harn"))
        .expect("read the actual cache owner");
    let names = names_read_by_source(&source);
    assert!(names.contains("BURIN_CACHE_DISABLE"));
    assert!(names.contains("BURIN_LLM_MOCK_PATH"));
    let enrichment = std::fs::read_to_string(pipelines_dir().join("infra/enrich.harn"))
        .expect("read the actual enrichment owner");
    assert_eq!(
        names_read_by_source(&enrichment),
        BTreeSet::from(
            ["BURIN_HARN_ENRICH_CONCURRENCY", "HARN_ENRICH_BATCH_SIZE"].map(str::to_string)
        )
    );
    let refresh = std::fs::read_to_string(pipelines_dir().join("infra/librarian-refresh.harn"))
        .expect("read the actual refresh owner");
    assert!(names_read_by_source(&refresh).contains("BURIN_HARN_ENRICH_CONCURRENCY"));
    let fixture = r#"
import { env_bool, env_str, env_int, env_float, env_list, model_from_env } from "std/config"
fn probe(harness: Harness) {
  // env.get("COMMENT_ONLY")
  let text = "env.get(\"QUOTED_ONLY\")"
  let direct = harness.env.get("DIRECT")
  let fallback = harness.env.get_or("FALLBACK", "default")
  let enabled = env_bool(harness.env, "BOOLEAN", false)
  let selected = env_str(harness.env, "STRING")
  let count = env_int(harness.env, "INTEGER", 4)
  let ratio = env_float(harness.env, "FLOAT", 0.5)
  let choices = env_list(harness.env, "LIST")
  let model = model_from_env(harness.env, "MODEL", "mock")
  return "${harness.env.get("INTERPOLATED")}"
}
"#;
    assert_eq!(
        names_read_by_source(fixture),
        BTreeSet::from(
            [
                "DIRECT",
                "FALLBACK",
                "BOOLEAN",
                "STRING",
                "INTEGER",
                "FLOAT",
                "LIST",
                "MODEL",
                "INTERPOLATED"
            ]
            .map(str::to_string)
        )
    );
}

#[test]
fn every_environment_name_the_census_reads_is_declared_or_exempt() {
    let mut read = BTreeSet::new();
    names_read_by_pipelines(&pipelines_dir(), &mut read);
    // Liveness. An empty scan would satisfy the assertion below for the
    // one reason that disqualifies it, and a moved pipelines directory is
    // exactly how that happens.
    assert!(
        read.len() > 20,
        "the scan found only {} names, so it is measuring nothing",
        read.len(),
    );

    let declared: BTreeSet<&str> = super::super::HOST_RUNTIME_ENVIRONMENT
        .iter()
        .map(|row| row.name)
        .collect();
    let exempt: BTreeSet<&str> = EXEMPT.iter().map(|(name, _)| *name).collect();

    let undeclared: Vec<&String> = read
        .iter()
        .filter(|name| !declared.contains(name.as_str()) && !exempt.contains(name.as_str()))
        .collect();

    assert!(
        undeclared.is_empty(),
        "a pipeline reads these environment names and the host neither declares \
         nor exempts them, so under a granted policy each one reads as nil and the \
         run continues with a silently wrong default: {undeclared:?}",
    );
}

/// A declared row marked as a pipeline reader must still be read by one.
///
/// The other direction of the same ratchet. A row that stops being read is
/// a grant nobody needs, and a granted name nobody needs is exactly the
/// surplus this whole change exists to remove.
#[test]
fn no_pipeline_row_outlives_the_read_it_serves() {
    let mut read = BTreeSet::new();
    names_read_by_pipelines(&pipelines_dir(), &mut read);
    assert!(read.len() > 20, "the scan found only {} names", read.len());
    let stale: Vec<&str> = super::super::HOST_RUNTIME_ENVIRONMENT
        .iter()
        .filter(|row| row.consumer == super::super::EnvironmentConsumer::Pipeline)
        .map(|row| row.name)
        .filter(|name| !read.contains(*name))
        .collect();
    assert!(
        stale.is_empty(),
        "these rows claim a pipeline reads them and none does; drop them or \
         re-label them as runtime-or-child: {stale:?}",
    );
}

/// And a row labelled as no pipeline's business must not be read by one.
///
/// A mislabelled row is worse than a missing one: it is exempt from the
/// staleness check above, so it can rot without anything noticing.
#[test]
fn no_runtime_row_is_secretly_read_by_a_pipeline() {
    let mut read = BTreeSet::new();
    names_read_by_pipelines(&pipelines_dir(), &mut read);
    let mislabelled: Vec<&str> = super::super::HOST_RUNTIME_ENVIRONMENT
        .iter()
        .filter(|row| row.consumer == super::super::EnvironmentConsumer::RuntimeOrChild)
        .map(|row| row.name)
        .filter(|name| read.contains(*name))
        .collect();
    assert!(
        mislabelled.is_empty(),
        "a pipeline reads these, so they are pipeline rows, not runtime rows: {mislabelled:?}",
    );
}

/// An exemption has to stay a claim about a real read. One that no
/// pipeline makes any more is a stale excuse, and the next reader takes it
/// for a live decision.
#[test]
fn no_exemption_outlives_the_read_it_excuses() {
    let mut read = BTreeSet::new();
    names_read_by_pipelines(&pipelines_dir(), &mut read);
    let stale: Vec<&str> = EXEMPT
        .iter()
        .map(|(name, _)| *name)
        .filter(|name| !read.contains(*name))
        .collect();
    assert!(
        stale.is_empty(),
        "no pipeline reads these names any more, so their exemptions should go: {stale:?}",
    );
}

#[test]
fn every_exemption_says_who_supplies_the_name_instead() {
    for (name, reason) in EXEMPT {
        assert!(
            !reason.trim().is_empty(),
            "{name} is exempted with no account of where it comes from instead",
        );
    }
}

/// Condition on the credential exemptions: prove the other way is real.
///
/// "Exempt because the catalog supplies it" fails in the same nil-silent
/// shape as a missing row if the catalog path is not wired for that name.
/// So assert the mechanism exists rather than trusting the sentence: every
/// provider credential exemption must be a name the runtime's own
/// `auth_env` lookup can produce for some configured provider. Names only;
/// nothing here reads or prints a value.
#[test]
fn every_credential_exemption_names_a_variable_the_catalog_can_grant() {
    let catalog_supplied: BTreeSet<String> = super::super::provider_auth_env_names();
    assert!(
        !catalog_supplied.is_empty(),
        "the catalog produced no auth_env names at all, so this proves nothing \
         about the exemptions below",
    );
    let unbacked: Vec<&str> = EXEMPT
        .iter()
        .filter(|(_, reason)| reason.contains("catalog's auth_env"))
        .map(|(name, _)| *name)
        .filter(|name| !catalog_supplied.contains(*name))
        .collect();
    assert!(
        unbacked.is_empty(),
        "these are exempted as catalog-supplied and the catalog cannot name them, \
         so under a granted policy each reads as nil: {unbacked:?}",
    );
}
