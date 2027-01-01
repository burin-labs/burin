//! The repository facts a review needs and a diff cannot carry.
//!
//! A unified diff answers "what changed". It cannot answer where the change
//! sits in a line of work, whether the code was put in the right place, or how
//! it collides with what is already open. Those three questions are knowable
//! before the first model call, from `gh` and from `git`, so they are gathered
//! here rather than left to the model to go looking for.
//!
//! Ownership: this module GATHERS, it does not assemble. Shelling `gh` and
//! reading the object database are native effects and belong on the Burin side;
//! budgeting the sections and rendering them into prompt lines is Harn's, in
//! `lib/runtime/review-input-context.harn`. The typed JSON this module returns
//! is the whole contract between the two.
//!
//! Every section reports its own availability. A section that could not be
//! gathered says so and says why, because an empty list and an ungathered list
//! read identically to a model and mean opposite things: "no other pull request
//! is open" versus "nobody asked".

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Component, Path};

use serde::Serialize;
use serde_json::{json, Map, Value};

use crate::github_context::truncate_bytes;
use crate::protected_paths::ProtectedPaths;
use crate::review_artifact_path::{classify_changed_path, verification, ChangedFileKind};

#[path = "review_change_intent.rs"]
mod change_intent;
pub use change_intent::entries as change_intent_entries;
use change_intent::gather as gather_change_intent;

// The document's SCHEMA VERSION is deliberately not stamped here.
//
// `lib/runtime/review-input-context.harn` owns that contract: it decides
// which sections it understands and reports each one's availability. A copy
// of the version baked into this binary made two owners of one string, and a
// review can run the merge base's binary against the head's pipelines, so a
// head that bumped the pipeline side alone was refused wholesale with an
// error naming the schema rather than the section that changed.
// The consumer now decides by SHAPE, which degrades one
// section at a time instead of discarding the document.

/// The typed producer side of the Rust-to-Harn context seam. Adding or
/// removing a section cannot silently produce a differently shaped object;
/// serialization and the census both enumerate this closed document.
#[derive(Debug, Serialize)]
struct ReviewRepoContextDocument {
    change_intent: ReviewContextSection,
    author_trajectory: ReviewContextSection,
    sibling_pull_requests: ReviewContextSection,
    repo_map: ReviewContextSection,
    changed_file_contents: ReviewContextSection,
    referenced_definitions: ReviewContextSection,
}

#[derive(Debug, Serialize)]
struct ReviewContextSection {
    available: bool,
    reason: String,
    entries: Vec<Value>,
}

const GH_BINARY_ENV: &str = "BURIN_GH_BINARY";
const GIT_BINARY_ENV: &str = "BURIN_GIT_BINARY";

/// How many of the author's recent pull requests to carry.
pub const MAX_AUTHOR_PULL_REQUESTS: usize = 10;
/// How many other open pull requests to carry.
pub const MAX_SIBLING_PULL_REQUESTS: usize = 30;
/// How many directories of the tree to describe.
pub const MAX_REPO_MAP_DIRECTORIES: usize = 25;
/// How many entries to describe inside one directory.
pub const MAX_REPO_MAP_ENTRIES_PER_DIRECTORY: usize = 40;
/// How many characters of a pull request body's first paragraph to keep.
pub const MAX_SUMMARY_CHARS: usize = 220;
/// Issue bodies fetched for one review; every omitted reference stays visible.
pub const MAX_INTENT_ISSUES: usize = 2;
/// How far below a changed file's directory the map reaches.
const REPO_MAP_DEPTH: usize = 2;

/// Total bytes of changed-file content carried into the review.
///
/// Sized against what it replaces rather than against the context window. A
/// measured 75-file review spent 35 of its 80 tool calls reading changed files
/// one at a time, 74% of the tool traffic, at roughly 35 seconds per model
/// turn. Carrying the same bytes once costs a single cached prefix; discovering
/// them costs a round trip each.
pub const MAX_CHANGED_FILE_BYTES: usize = 600_000;
/// Bytes of an ordinary changed file. Workflow YAML may use the remaining
/// aggregate budget so the Harn context owner can parse the complete document;
/// a truncated prefix cannot establish its job and matrix structure.
pub const MAX_ONE_CHANGED_FILE_BYTES: usize = 60_000;
/// Identifiers the change mentions that are looked up outside its own files.
pub const MAX_REFERENCED_SYMBOLS: usize = 60;
/// Definition sites carried for any one identifier. A name defined in many
/// places is usually a common word, and the first few sites say enough.
pub const MAX_DEFINITION_SITES: usize = 3;
/// Total bytes of definition text carried.
pub const MAX_DEFINITION_BYTES: usize = 120_000;
/// An identifier shorter than this is a loop variable, not a lookup worth a
/// repository-wide grep.
const MIN_SYMBOL_LEN: usize = 6;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReviewRepoContextOptions {
    /// `owner/name`. Empty means the GitHub sections are skipped, not failed.
    pub repository: String,
    /// The pull request under review, excluded from its own sibling list.
    pub pr_number: i64,
    /// The pull request author's login. Empty skips the trajectory section.
    pub author: String,
    /// Revision the tree is read at before the change.
    pub base_rev: String,
    /// Revision the tree is read at after the change.
    pub head_rev: String,
    /// Read changed-file bodies from the checked-out working tree.
    ///
    /// `--from-diff` reviews a change before it is committed, so `HEAD:path`
    /// is the old body. Hosted reviews also use `--from-diff`, but check out
    /// the merge tree first; the working tree is therefore the post-change
    /// source on both canonical paths.
    pub changed_files_from_worktree: bool,
    pub project_root: String,
    /// Files whose contents stay out; the review still names them.
    pub protected: ProtectedPaths,
}

/// Gather every section. Never fails: a section that cannot be read
/// becomes an unavailable section carrying its reason.
///
/// `whole_diff` must be the diff before any prompt-sized truncation, and
/// `prompt_diff` is the text the model will actually be shown. They were one
/// argument, which is how the changed-file set came to be parsed out of a text
/// already cut to 60 KB: on a large change every file past the cut was absent
/// from the set, not merely unread, and the receipt then reported the
/// survivors as the whole change. The two are named apart now so a caller has
/// to decide which one it means.
pub fn gather(options: &ReviewRepoContextOptions, whole_diff: &str, prompt_diff: &str) -> Value {
    // Revision materialization belongs inside the gatherer: callers name the
    // advertised PR head, while this module owns how repository facts become
    // readable without moving their checkout. A failed binding makes the
    // revision-backed sections honestly unavailable; it never falls back to
    // an unrelated local HEAD.
    let mut resolved = options.clone();
    if !resolved.changed_files_from_worktree
        && !resolved.repository.is_empty()
        && resolved.pr_number > 0
    {
        resolved.head_rev = materialize_pull_request_head(
            &resolved.repository,
            resolved.pr_number,
            &resolved.head_rev,
            &resolved.project_root,
        )
        .unwrap_or_default();
    }
    let options = &resolved;
    let files = changed_files_from_diff(whole_diff);
    let changed: BTreeSet<String> = files.iter().map(|file| file.path.clone()).collect();
    serde_json::to_value(ReviewRepoContextDocument {
        change_intent: gather_change_intent(options),
        author_trajectory: gather_author_trajectory(options),
        sibling_pull_requests: gather_siblings(options, &changed),
        repo_map: gather_repo_map(options, &changed),
        changed_file_contents: gather_changed_file_contents(options, &files),
        // Symbols are read from the text the model is shown, deliberately. A
        // definition is carried so the model can follow a name it is looking
        // at; a name only in the part of the diff nobody will see is not one.
        referenced_definitions: gather_referenced_definitions(options, &changed, prompt_diff),
    })
    .expect("review repository context is JSON-shaped")
}

/// Make the exact pull-request head readable without changing the checkout.
///
/// `gh pr view` identifies the head but does not put its objects in the local
/// repository. Reading `HEAD:path` after that silently carries an unrelated
/// checkout when the command was launched from main. Reuse an existing exact
/// object when present; otherwise fetch GitHub's immutable pull-request ref
/// without a local branch, then prove the advertised commit object exists
/// before use. The proof names the SHA rather than reading `FETCH_HEAD`, which
/// is shared by sibling worktrees and can be replaced by another fetch.
fn materialize_pull_request_head(
    repository: &str,
    pr_number: i64,
    expected_head: &str,
    project_root: &str,
) -> Result<String, String> {
    let expected_head = expected_head.trim();
    if repository.matches('/').count() != 1
        || repository.split('/').any(str::is_empty)
        || pr_number <= 0
        || expected_head.len() != 40
        || !expected_head.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        return Err(
            "the pull request did not provide a valid repository, number, and head SHA".to_string(),
        );
    }
    let commit = format!("{expected_head}^{{commit}}");
    if run(
        GIT_BINARY_ENV,
        "git",
        &["cat-file", "-e", commit.as_str()],
        project_root,
    )
    .is_ok()
    {
        return Ok(expected_head.to_ascii_lowercase());
    }

    // A fetch writes to the repository.
    crate::project_git::require_trust(project_root.as_ref())?;
    let remote = format!("https://github.com/{repository}.git");
    let pull_ref = format!("refs/pull/{pr_number}/head");
    run(
        GIT_BINARY_ENV,
        "git",
        &[
            "fetch",
            "--no-tags",
            "--quiet",
            remote.as_str(),
            pull_ref.as_str(),
        ],
        project_root,
    )?;
    run(
        GIT_BINARY_ENV,
        "git",
        &["cat-file", "-e", commit.as_str()],
        project_root,
    )
    .map_err(|_| {
        format!("the fetch did not materialize advertised pull-request head {expected_head}")
    })?;
    Ok(expected_head.to_ascii_lowercase())
}

// ------------------------------------------------------- changed file bodies

/// The post-change content of every changed file, up to a budget.
///
/// THIS SECTION EXISTS TO REMOVE ROUND TRIPS, not to add material. The reviewer
/// could always read these files; it just had to ask for them one at a time,
/// and each ask is a model turn. Everything here is deterministic: one
/// `git show` per path, no model call, no ranking.
///
/// What it drops, it names. A file omitted for budget, deleted by the change,
/// unreadable, or binary appears as an entry carrying that reason and no
/// content, so the model can tell "not here, go look" from "not in this
/// change". Silently omitting a file would teach it that the bundle is
/// complete when it is not, which is worse than not carrying the bundle.
fn gather_changed_file_contents(
    options: &ReviewRepoContextOptions,
    files: &[ChangedFileFacts],
) -> ReviewContextSection {
    if files.is_empty() {
        return unavailable("the diff named no changed paths");
    }
    if options.head_rev.is_empty() && !options.changed_files_from_worktree {
        return unavailable("no revision was resolved to read the files at");
    }
    // SOURCE FIRST, AND ARTIFACTS NEVER. The budget used to be spent in path
    // order, so a two-megabyte data file sorting before the code consumed it
    // and the code was reported as "budget already spent". Reading a data file
    // was never the point: a finding about it belongs on the command that
    // wrote it, which is the code in the same change.
    let mut ordered: Vec<&ChangedFileFacts> = files.iter().collect();
    ordered.sort_by_key(|file| (file.kind == ChangedFileKind::Artifact, file.path.clone()));
    let mut entries = Vec::new();
    let mut spent = 0usize;
    for file in ordered {
        let path = &file.path;
        if file.kind == ChangedFileKind::Artifact {
            let reason = verification(path).map_or_else(
                || {
                    "a generated or data artifact, reviewed at the thing that produces it"
                        .to_string()
                },
                |why| format!("mechanically verified: {why}"),
            );
            entries.push(with_facts(
                file,
                json!({
                    "carried": false,
                    "reason": reason,
                    "content": "",
                }),
            ));
            continue;
        }
        let entry = match changed_file_content(options, path) {
            // `git show` fails for a path the head does not have, which is the
            // normal shape of a deletion rather than an error worth alarming
            // about.
            Err(reason) => with_facts(
                file,
                json!({
                    "carried": false,
                    "reason": reason,
                    "content": "",
                }),
            ),
            Ok(content) if content.contains('\0') => with_facts(
                file,
                json!({
                    "carried": false,
                    "reason": "binary content, which a review reads from the diff rather than whole",
                    "content": "",
                }),
            ),
            Ok(content) => {
                let remaining = MAX_CHANGED_FILE_BYTES.saturating_sub(spent);
                if remaining == 0 {
                    with_facts(
                        file,
                        json!({
                            "carried": false,
                            "reason": "the changed-file budget was already spent; read this one directly",
                            "content": "",
                        }),
                    )
                } else {
                    let workflow = path.starts_with(".github/workflows/")
                        && (path.ends_with(".yml") || path.ends_with(".yaml"));
                    let cap = if workflow {
                        remaining
                    } else {
                        MAX_ONE_CHANGED_FILE_BYTES.min(remaining)
                    };
                    let truncated = content.len() > cap;
                    let body = truncate_bytes(&content, cap).0;
                    spent += body.len();
                    with_facts(
                        file,
                        json!({
                            "carried": true,
                            "reason": if truncated {
                                "carried to the content budget; the tail is not here"
                            } else {
                                ""
                            },
                            "truncated": truncated,
                            "content": body,
                        }),
                    )
                }
            }
        };
        entries.push(entry);
    }
    available(entries)
}

fn changed_file_content(
    options: &ReviewRepoContextOptions,
    relative_path: &str,
) -> Result<String, String> {
    if options.protected.protects(relative_path) {
        return Err("a path rule protects this file".to_string());
    }
    if !options.changed_files_from_worktree {
        let spec = format!("{}:{relative_path}", options.head_rev);
        return run(
            GIT_BINARY_ENV,
            "git",
            &["show", spec.as_str()],
            &options.project_root,
        )
        .map_err(|_| {
            "not present at the reviewed head; the change deletes or renames it".to_string()
        });
    }

    let relative = Path::new(relative_path);
    if relative
        .components()
        .any(|component| !matches!(component, Component::Normal(_) | Component::CurDir))
    {
        return Err("the changed path is not repository-relative, so it was not read".to_string());
    }
    let repository_root = std::fs::canonicalize(&options.project_root)
        .map_err(|error| format!("the repository root could not be resolved: {error}"))?;
    let full_path = repository_root.join(relative);
    let metadata = std::fs::symlink_metadata(&full_path).map_err(|_| {
        "not present in the reviewed working tree; the change deletes or renames it".to_string()
    })?;
    if metadata.file_type().is_symlink() {
        return Err("the changed path is a symlink, which the review does not follow".to_string());
    }
    if !metadata.is_file() {
        return Err("the changed path is not a regular file".to_string());
    }
    let resolved_path = std::fs::canonicalize(&full_path)
        .map_err(|error| format!("the changed file could not be resolved: {error}"))?;
    if !resolved_path.starts_with(&repository_root) {
        return Err(
            "the changed path resolves outside the repository, so it was not read".to_string(),
        );
    }
    std::fs::read(&resolved_path)
        .map(|bytes| String::from_utf8_lossy(&bytes).to_string())
        .map_err(|error| format!("the changed file could not be read: {error}"))
}

// ---------------------------------------------------- referenced definitions

/// Where the identifiers a change references are defined, when that is
/// somewhere the change does not already carry.
///
/// One deterministic pass, no model call and no ranking: take the identifiers
/// that appear on the diff's added lines, drop the ones defined inside the
/// changed files themselves (already carried whole), and ask the repository's
/// own index where the rest are declared. The point is that "what does this
/// function I am calling actually do" stops being a round trip.
///
/// Deliberately shallow. It carries the declaration line and a little around
/// it, not the whole body, because the reviewer still has `look` for anything
/// it decides it needs in full. Over-carrying trades one round trip for a
/// context window.
fn gather_referenced_definitions(
    options: &ReviewRepoContextOptions,
    changed: &BTreeSet<String>,
    diff: &str,
) -> ReviewContextSection {
    if diff.trim().is_empty() {
        return unavailable("no diff was supplied to read identifiers from");
    }
    if options.head_rev.is_empty() {
        return unavailable("no revision was resolved to search for definitions at");
    }
    let symbols = referenced_symbols(diff, changed);
    if symbols.is_empty() {
        return unavailable("the added lines named no identifier worth a lookup");
    }
    let patterns: Vec<String> = symbols
        .iter()
        .map(|symbol| definition_pattern(symbol))
        .collect();
    let matchers = match regex::RegexSet::new(&patterns) {
        Ok(matchers) => matchers,
        Err(error) => {
            return unavailable(format!(
                "declaration patterns could not be prepared: {error}"
            ))
        }
    };
    let pattern = definition_pattern(&symbols.join("|"));
    let raw = match run_with_no_matches(
        GIT_BINARY_ENV,
        "git",
        &[
            "grep",
            "-n",
            "-I",
            "-E",
            pattern.as_str(),
            options.head_rev.as_str(),
        ],
        &options.project_root,
        true,
    ) {
        Ok(raw) => raw,
        Err(reason) => return unavailable(reason),
    };
    let mut declarations = vec![String::new(); symbols.len()];
    for row in raw.lines() {
        let Some(text) = row.splitn(4, ':').nth(3) else {
            continue;
        };
        for index in matchers.matches(text) {
            declarations[index].push_str(row);
            declarations[index].push('\n');
        }
    }
    let mut entries = Vec::new();
    let mut spent = 0usize;
    for (symbol, declarations) in symbols.into_iter().zip(declarations) {
        if spent >= MAX_DEFINITION_BYTES {
            entries.push(json!({
                "symbol": symbol,
                "carried": false,
                "reason": "the definition budget was already spent; search for this one directly",
                "sites": [],
            }));
            continue;
        }
        let sites = definition_sites(
            &declarations,
            |path| changed.contains(path) || options.protected.protects(path),
            MAX_DEFINITION_SITES,
        );
        if sites.is_empty() {
            entries.push(json!({
                "symbol": symbol,
                "carried": false,
                "reason": "no declaration of this name is checked in; it comes from a dependency",
                "sites": [],
            }));
            continue;
        }
        for site in &sites {
            spent += site.get("line").and_then(Value::as_str).map_or(0, str::len);
        }
        entries.push(json!({
            "symbol": symbol,
            "carried": true,
            "reason": "",
            "sites": sites,
        }));
    }
    available(entries)
}

/// Identifiers on the diff's added lines that the changed files do not define.
///
/// Order is by first appearance so the same diff always yields the same
/// bundle; a set iteration order here would make two runs of one review
/// disagree about what the model was shown.
pub fn referenced_symbols(diff: &str, changed: &BTreeSet<String>) -> Vec<String> {
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let mut out: Vec<String> = Vec::new();
    let changed_stems: BTreeSet<String> = changed
        .iter()
        .filter_map(|path| path.rsplit('/').next())
        .filter_map(|name| name.split('.').next())
        .map(str::to_string)
        .collect();
    for line in diff.lines() {
        if !line.starts_with('+') || line.starts_with("+++") {
            continue;
        }
        for symbol in identifiers(&line[1..]) {
            if symbol.len() < MIN_SYMBOL_LEN || changed_stems.contains(&symbol) {
                continue;
            }
            if !seen.insert(symbol.clone()) {
                continue;
            }
            out.push(symbol);
            if out.len() >= MAX_REFERENCED_SYMBOLS {
                return out;
            }
        }
    }
    out
}

/// Split a source line into identifier-shaped words.
fn identifiers(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    for ch in line.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            current.push(ch);
        } else if !current.is_empty() {
            out.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        out.push(current);
    }
    out.retain(|word| {
        word.chars()
            .next()
            .is_some_and(|ch| ch.is_alphabetic() || ch == '_')
    });
    out
}

/// A declaration of `symbol` in any of the languages this repository holds.
///
/// Matching a declaration keyword rather than the bare name is what keeps this
/// from returning every call site: the question the bundle answers is "what is
/// this thing", and a thousand uses do not answer it.
fn definition_pattern(symbol: &str) -> String {
    format!(
        "(fn|struct|enum|trait|type|const|static|impl|func|class|interface|def|let|var|pub var|function|protocol|extension|actor|export (async )?function|export (const|class|interface|type))[[:space:]]+({})($|[^[:alnum:]_])",
        symbol
    )
}

/// Parse `git grep -n` output into sites outside the already-carried files.
fn definition_sites(raw: &str, leave_out: impl Fn(&str) -> bool, limit: usize) -> Vec<Value> {
    let mut out = Vec::new();
    for row in raw.lines() {
        // `rev:path:line:text`, and a path may itself contain a colon.
        let mut parts = row.splitn(2, ':');
        let (Some(_rev), Some(rest)) = (parts.next(), parts.next()) else {
            continue;
        };
        let Some((path, rest)) = rest.split_once(':') else {
            continue;
        };
        let Some((number, text)) = rest.split_once(':') else {
            continue;
        };
        if leave_out(path) {
            continue;
        }
        let Ok(number) = number.parse::<u64>() else {
            continue;
        };
        out.push(json!({
            "path": path,
            "number": number,
            "line": truncate_chars(text.trim(), MAX_SUMMARY_CHARS),
        }));
        if out.len() >= limit {
            break;
        }
    }
    out
}

fn unavailable(reason: impl Into<String>) -> ReviewContextSection {
    ReviewContextSection {
        available: false,
        reason: reason.into(),
        entries: Vec::new(),
    }
}

fn available(entries: Vec<Value>) -> ReviewContextSection {
    ReviewContextSection {
        available: true,
        reason: String::new(),
        entries,
    }
}

// ---------------------------------------------------------------- trajectory

fn gather_author_trajectory(options: &ReviewRepoContextOptions) -> ReviewContextSection {
    if options.repository.is_empty() || options.author.is_empty() {
        return unavailable("no repository and author were resolved for this run");
    }
    let limit = (MAX_AUTHOR_PULL_REQUESTS + 1).to_string();
    let args = [
        "pr",
        "list",
        "--repo",
        options.repository.as_str(),
        "--author",
        options.author.as_str(),
        "--state",
        "all",
        "--limit",
        limit.as_str(),
        "--json",
        "number,title,state,body,updatedAt",
    ];
    match run(GH_BINARY_ENV, "gh", &args, &options.project_root) {
        Ok(raw) => match author_entries(&raw, options.pr_number, MAX_AUTHOR_PULL_REQUESTS) {
            Some(entries) => available(entries),
            None => unavailable("`gh pr list --json` returned output this run could not parse"),
        },
        Err(reason) => unavailable(reason),
    }
}

/// Shape `gh pr list --json number,title,state,body` into trajectory entries.
///
/// Separated from the process call so the shaping is testable without a
/// GitHub token, which is the half that actually has decisions in it.
pub fn author_entries(raw: &str, exclude: i64, limit: usize) -> Option<Vec<Value>> {
    let parsed: Value = serde_json::from_str(raw).ok()?;
    let rows = parsed.as_array()?;
    Some(
        rows.iter()
            .filter(|row| row.get("number").and_then(Value::as_i64) != Some(exclude))
            .take(limit)
            .map(|row| {
                json!({
                    "number": row.get("number").and_then(Value::as_i64).unwrap_or_default(),
                    "title": text(row, "title"),
                    "state": text(row, "state"),
                    "summary": first_paragraph(&text(row, "body")),
                })
            })
            .collect(),
    )
}

/// The first prose paragraph of a pull request body, in one line.
///
/// Deliberately not a model call. The first paragraph of a template-following
/// body is the "what changed" line, which is all a trajectory entry needs, and
/// a summarizing call here would cost one model round trip per listed pull
/// request to say the same thing.
///
/// Markdown furniture is skipped rather than rendered: a heading, an HTML
/// comment, a quote, a list bullet, and a fenced block are all shapes whose
/// first line says nothing about the change.
pub fn first_paragraph(body: &str) -> String {
    let mut collected: Vec<&str> = Vec::new();
    let mut in_fence = false;
    let mut in_comment = false;
    for line in body.lines() {
        let trimmed = line.trim();
        if in_comment {
            if trimmed.contains("-->") {
                in_comment = false;
            }
            continue;
        }
        if trimmed.starts_with("<!--") {
            in_comment = !trimmed.contains("-->");
            continue;
        }
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        if trimmed.is_empty() {
            if collected.is_empty() {
                continue;
            }
            break;
        }
        if trimmed.starts_with('#')
            || trimmed.starts_with('>')
            || trimmed.starts_with("- ")
            || trimmed.starts_with("* ")
            || trimmed.starts_with('|')
            || trimmed.starts_with("<")
        {
            if collected.is_empty() {
                continue;
            }
            break;
        }
        collected.push(trimmed);
    }
    truncate_chars(&collected.join(" "), MAX_SUMMARY_CHARS)
}

// ------------------------------------------------------------------ siblings

fn gather_siblings(
    options: &ReviewRepoContextOptions,
    changed: &BTreeSet<String>,
) -> ReviewContextSection {
    if options.repository.is_empty() {
        return unavailable("no repository was resolved for this run");
    }
    let limit = (MAX_SIBLING_PULL_REQUESTS + 1).to_string();
    let args = [
        "pr",
        "list",
        "--repo",
        options.repository.as_str(),
        "--state",
        "open",
        "--limit",
        limit.as_str(),
        "--json",
        "number,title,files,author",
    ];
    match run(GH_BINARY_ENV, "gh", &args, &options.project_root) {
        Ok(raw) => {
            match sibling_entries(&raw, options.pr_number, changed, MAX_SIBLING_PULL_REQUESTS) {
                Some(entries) => available(entries),
                None => unavailable("`gh pr list --json` returned output this run could not parse"),
            }
        }
        Err(reason) => unavailable(reason),
    }
}

/// Shape the open pull requests into siblings, with the overlap computed here.
///
/// Overlap is the intersection of file paths, not of directories: two changes
/// in one directory are neighbours, two changes in one file are a conflict, and
/// telling a reviewer the second when only the first is true is how a review
/// earns a false positive.
pub fn sibling_entries(
    raw: &str,
    exclude: i64,
    changed: &BTreeSet<String>,
    limit: usize,
) -> Option<Vec<Value>> {
    let parsed: Value = serde_json::from_str(raw).ok()?;
    let rows = parsed.as_array()?;
    Some(
        rows.iter()
            .filter(|row| row.get("number").and_then(Value::as_i64) != Some(exclude))
            .take(limit)
            .map(|row| {
                let paths: Vec<String> = row
                    .get("files")
                    .and_then(Value::as_array)
                    .map(|files| {
                        files
                            .iter()
                            .filter_map(|file| file.get("path").and_then(Value::as_str))
                            .map(str::to_string)
                            .collect()
                    })
                    .unwrap_or_default();
                let top: BTreeSet<&str> = paths
                    .iter()
                    .map(|path| path.split('/').next().unwrap_or(path.as_str()))
                    .collect();
                let overlap: Vec<&String> = paths
                    .iter()
                    .filter(|path| changed.contains(*path))
                    .collect();
                json!({
                    "number": row.get("number").and_then(Value::as_i64).unwrap_or_default(),
                    "title": text(row, "title"),
                    "author": row
                        .get("author")
                        .and_then(|author| author.get("login"))
                        .and_then(Value::as_str)
                        .unwrap_or_default(),
                    "top_paths": top.into_iter().collect::<Vec<_>>(),
                    "overlap": overlap,
                })
            })
            .collect(),
    )
}

// ------------------------------------------------------------------ repo map

fn gather_repo_map(
    options: &ReviewRepoContextOptions,
    changed: &BTreeSet<String>,
) -> ReviewContextSection {
    if changed.is_empty() {
        return unavailable("the diff named no changed paths");
    }
    if options.head_rev.is_empty() {
        return unavailable("no revision was resolved to read the tree at");
    }
    let after = match ls_tree(&options.head_rev, &options.project_root) {
        Ok(text) => text,
        Err(reason) => return unavailable(reason),
    };
    // A missing base is a smaller answer, not a failed one: the "after" tree
    // alone still shows placement, it just cannot mark what is new.
    let before = ls_tree(&options.base_rev, &options.project_root).unwrap_or_default();
    available(repo_map_entries(
        &before,
        &after,
        changed,
        MAX_REPO_MAP_DIRECTORIES,
        MAX_REPO_MAP_ENTRIES_PER_DIRECTORY,
    ))
}

fn ls_tree(rev: &str, project_root: &str) -> Result<String, String> {
    if rev.trim().is_empty() {
        return Err("no revision given".to_string());
    }
    run(
        GIT_BINARY_ENV,
        "git",
        &["ls-tree", "-r", "-l", "--full-tree", rev.trim()],
        project_root,
    )
}

/// One `git ls-tree -r -l` row: `<mode> <type> <oid> <size>\t<path>`.
fn parse_ls_tree(raw: &str) -> BTreeMap<String, u64> {
    let mut out = BTreeMap::new();
    for line in raw.lines() {
        let Some((meta, path)) = line.split_once('\t') else {
            continue;
        };
        let size = meta
            .split_whitespace()
            .nth(3)
            .and_then(|field| field.parse::<u64>().ok())
            .unwrap_or_default();
        out.insert(path.trim().to_string(), size);
    }
    out
}

/// Build the two-level map around every changed file.
///
/// The unit is the changed file's own directory, and the map reaches
/// [`REPO_MAP_DEPTH`] path segments below it. That is what makes the section
/// answer a question about placement: a reviewer can see the siblings the new
/// file was put next to and the module it was not put in.
pub fn repo_map_entries(
    before_raw: &str,
    after_raw: &str,
    changed: &BTreeSet<String>,
    max_directories: usize,
    max_entries: usize,
) -> Vec<Value> {
    let before = parse_ls_tree(before_raw);
    let after = parse_ls_tree(after_raw);
    let mut directories: Vec<String> = changed
        .iter()
        .map(|path| parent_of(path).to_string())
        .collect::<BTreeSet<String>>()
        .into_iter()
        .collect();
    directories.truncate(max_directories);

    directories
        .into_iter()
        .map(|directory| {
            let mut rows: Vec<Value> = Vec::new();
            let mut paths: BTreeSet<&String> = BTreeSet::new();
            paths.extend(before.keys());
            paths.extend(after.keys());
            for path in paths {
                if !within(path, &directory, REPO_MAP_DEPTH) {
                    continue;
                }
                let before_bytes = before.get(path);
                let after_bytes = after.get(path);
                let status = match (before_bytes, after_bytes) {
                    (None, Some(_)) => "added",
                    (Some(_), None) => "removed",
                    (Some(old), Some(new)) if old != new => "modified",
                    _ => "unchanged",
                };
                // An unchanged neighbour is the point of the map, but only the
                // changed rows deserve their sizes on both sides.
                rows.push(json!({
                    "path": path,
                    "status": status,
                    "before_bytes": before_bytes,
                    "after_bytes": after_bytes,
                    "changed": changed.contains(path.as_str()),
                }));
            }
            let total = rows.len();
            rows.sort_by_key(|row| {
                (
                    !row.get("changed").and_then(Value::as_bool).unwrap_or(false),
                    row.get("path")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                )
            });
            rows.truncate(max_entries);
            json!({
                "directory": if directory.is_empty() { "." } else { directory.as_str() },
                "entry_count": total,
                "entries": rows,
            })
        })
        .collect()
}

fn parent_of(path: &str) -> &str {
    match path.rfind('/') {
        Some(index) => &path[..index],
        None => "",
    }
}

/// Is `path` inside `directory`, no more than `depth` segments below it?
fn within(path: &str, directory: &str, depth: usize) -> bool {
    let rest = if directory.is_empty() {
        path
    } else {
        // The prefix must end on a path-segment boundary: `src` is not a
        // parent of `srcfoo/a.rs`.
        match path
            .strip_prefix(directory)
            .and_then(|rest| rest.strip_prefix('/'))
        {
            Some(rest) => rest,
            None => return false,
        }
    };
    if rest.is_empty() {
        return false;
    }
    rest.split('/').count() <= depth
}

// -------------------------------------------------------------------- shared

fn text(row: &Value, key: &str) -> String {
    row.get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_string()
}

fn truncate_chars(value: &str, max_chars: usize) -> String {
    if value.chars().count() <= max_chars {
        return value.to_string();
    }
    let mut out: String = value.chars().take(max_chars).collect();
    out.push('…');
    out
}

/// Run one gathering command, returning its own failure text as the reason a
/// section is unavailable. The reason reaches the prompt, so it is written for
/// the reader of the review rather than for a log.
fn run(
    binary_env: &str,
    fallback: &str,
    args: &[&str],
    project_root: &str,
) -> Result<String, String> {
    run_with_no_matches(binary_env, fallback, args, project_root, false)
}

fn run_with_no_matches(
    binary_env: &str,
    fallback: &str,
    args: &[&str],
    project_root: &str,
    allow_no_matches: bool,
) -> Result<String, String> {
    let binary = std::env::var(binary_env).unwrap_or_else(|_| fallback.to_string());
    let mut program = crate::repo_command::repo_command(&binary);
    crate::project_git::limit_project_git(&mut program, project_root.as_ref());
    let output = program
        .args(args)
        .output()
        .map_err(|error| format!("`{fallback}` could not be run here: {error}"))?;
    let no_matches = allow_no_matches
        && output.status.code() == Some(1)
        && output.stdout.is_empty()
        && output.stderr.is_empty();
    if !output.status.success() && !no_matches {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "`{fallback} {}` failed: {}",
            args.first().copied().unwrap_or_default(),
            truncate_chars(stderr.trim(), 200)
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// The gathered input census, before Harn applies prompt-rendering limits.
///
/// Read back off the gathered value rather than tracked alongside it, so the
/// census cannot claim a section absent from the supplied context. Harn's
/// context-assembly receipt separately records the rendered sections.
pub fn census(context: &Value) -> Value {
    let mut out = Map::new();
    let Some(document) = context.as_object() else {
        return Value::Object(out);
    };
    for (section, node) in document
        .iter()
        .filter(|(name, _)| name.as_str() != "schema")
    {
        out.insert(
            section.to_string(),
            json!({
                "available": node
                    .get("available")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
                "count": node
                    .get("entries")
                    .and_then(Value::as_array)
                    .map(Vec::len)
                    .unwrap_or_default(),
                "reason": node
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or_default(),
            }),
        );
    }
    Value::Object(out)
}

/// One file's section of a unified diff: what it is called, how big it is, and
/// whether a reviewer would be asked to read it.
///
/// `diff_bytes` is the size of that file's own section, which is the number the
/// receipt reports. A review that dies on budget against a two-megabyte data
/// file should say which file, rather than leaving it to be reconstructed from
/// the repository afterwards.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ChangedFileFacts {
    pub path: String,
    pub diff_bytes: usize,
    pub kind: ChangedFileKind,
}

impl ChangedFileFacts {
    /// The JSON projection of these facts. It is the only one: the receipt's
    /// changed-file list and every repository-context entry are built from it,
    /// so the two cannot describe the same file differently.
    #[must_use]
    pub fn to_json(&self) -> Map<String, Value> {
        let mut out = Map::new();
        out.insert("path".to_string(), Value::String(self.path.clone()));
        out.insert("diff_bytes".to_string(), json!(self.diff_bytes));
        out.insert(
            "kind".to_string(),
            Value::String(self.kind.as_str().to_string()),
        );
        out
    }
}

/// A repository-context entry: the file's facts plus what this section adds.
fn with_facts(file: &ChangedFileFacts, extra: Value) -> Value {
    let mut out = file.to_json();
    if let Value::Object(extra) = extra {
        out.extend(extra);
    }
    Value::Object(out)
}

/// Every file a unified diff touches, measured and classified, in diff order.
///
/// This is the one walk of the diff. `changed_paths_from_diff` is a projection
/// of it, so the set of paths and the set of measured files cannot disagree.
///
/// It must be given the WHOLE diff. The changed-file set used to be parsed from
/// the text after truncation, so on a large diff every file past the cut was
/// invisible: not unread, absent. The receipt then reported the survivors as
/// its denominator, and a review that had seen none of the code presented as
/// one that had covered a smaller change.
///
/// A section that names several paths, such as a rename, attributes its bytes
/// to each, because there is no honest way to split them and under-reporting
/// is the direction that hides the problem.
#[must_use]
pub fn changed_files_from_diff(diff: &str) -> Vec<ChangedFileFacts> {
    let mut out: Vec<ChangedFileFacts> = Vec::new();
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let mut push = |paths: Vec<String>, bytes: usize, out: &mut Vec<ChangedFileFacts>| {
        for path in paths {
            if path.is_empty() || path == "dev/null" || !seen.insert(path.clone()) {
                continue;
            }
            let kind = classify_changed_path(&path);
            out.push(ChangedFileFacts {
                path,
                diff_bytes: bytes,
                kind,
            });
        }
    };

    let mut header_paths: Vec<String> = Vec::new();
    let mut explicit_paths: Vec<String> = Vec::new();
    let mut section_bytes = 0usize;
    let mut started = false;
    // An explicit `---`/`+++`/rename path REPLACES the header guess rather than
    // joining it. The header cannot tell where one path ends when a name
    // contains a space, so keeping both would invent a file.
    let mut close = |header: Vec<String>, explicit: Vec<String>, bytes, out: &mut _| {
        let paths = if explicit.is_empty() {
            header
        } else {
            explicit
        };
        push(paths, bytes, out);
    };
    for raw_line in diff.split_inclusive('\n') {
        let line = raw_line.trim_end_matches('\n').trim_end_matches('\r');
        if let Some(rest) = line.strip_prefix("diff --git ") {
            if started {
                close(
                    std::mem::take(&mut header_paths),
                    std::mem::take(&mut explicit_paths),
                    section_bytes,
                    &mut out,
                );
            }
            header_paths = diff_header_paths(rest);
            section_bytes = raw_line.len();
            started = true;
            continue;
        }
        if !started {
            continue;
        }
        section_bytes += raw_line.len();
        if let Some(path) = explicit_section_path(line) {
            if !explicit_paths.contains(&path) {
                explicit_paths.push(path);
            }
        }
    }
    if started {
        close(header_paths, explicit_paths, section_bytes, &mut out);
    }
    out
}

/// The path a non-header diff line states outright, if it states one.
fn explicit_section_path(line: &str) -> Option<String> {
    // The `---` / `+++` markers delimit their path with a tab, so unlike
    // `diff --git a/X b/X` they preserve ordinary spaces without guessing
    // where one path ends. They also retain both sides of a rename and the
    // surviving side of a deletion. Git quotes tabs and other unusual
    // bytes; those remain explicit rather than being split into fake files.
    line.strip_prefix("--- ")
        .or_else(|| line.strip_prefix("+++ "))
        .and_then(|field| field.split('\t').next())
        .map(str::trim_end)
        .and_then(git_unquote_path)
        .and_then(|field| {
            field
                .strip_prefix("a/")
                .or_else(|| field.strip_prefix("b/"))
                .map(str::to_string)
        })
        .or_else(|| {
            line.strip_prefix("rename from ")
                .or_else(|| line.strip_prefix("rename to "))
                .and_then(git_unquote_path)
        })
        .filter(|path| !path.is_empty() && path != "dev/null")
}

/// Every path a unified diff names on its new side, plus paths it only deletes.
///
/// Taken from the `diff --git a/X b/Y` header rather than the `+++` line,
/// because `+++ /dev/null` on a deletion would otherwise drop the file from the
/// map exactly when its removal is the thing worth looking at.
///
/// A projection of `changed_files_from_diff`, sorted and deduplicated, so the
/// paths a caller iterates and the files the receipt measures are one answer
/// read two ways.
pub fn changed_paths_from_diff(diff: &str) -> Vec<String> {
    changed_files_from_diff(diff)
        .into_iter()
        .map(|file| file.path)
        .collect::<BTreeSet<String>>()
        .into_iter()
        .collect()
}

/// The parser this replaced, kept for one differential test.
///
/// It is the only proof that the new single walk did not quietly change
/// which paths a diff names. It compiles in tests only, so there is no
/// second parser in the shipped binary.
#[cfg(test)]
fn changed_paths_from_diff_legacy(diff: &str) -> Vec<String> {
    let mut out: BTreeSet<String> = BTreeSet::new();
    let mut header_paths = Vec::new();
    let mut section_has_explicit_paths = false;
    for line in diff.lines() {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            if !section_has_explicit_paths {
                out.extend(std::mem::take(&mut header_paths));
            }
            header_paths = diff_header_paths(rest);
            section_has_explicit_paths = false;
            continue;
        }
        // The `---` / `+++` markers delimit their path with a tab, so unlike
        // `diff --git a/X b/X` they preserve ordinary spaces without guessing
        // where one path ends. They also retain both sides of a rename and the
        // surviving side of a deletion. Git quotes tabs and other unusual
        // bytes; those remain explicit rather than being split into fake files.
        let path = line
            .strip_prefix("--- ")
            .or_else(|| line.strip_prefix("+++ "))
            .and_then(|field| field.split('\t').next())
            .map(str::trim_end)
            .and_then(git_unquote_path)
            .and_then(|field| {
                field
                    .strip_prefix("a/")
                    .or_else(|| field.strip_prefix("b/"))
                    .map(str::to_string)
            })
            .or_else(|| {
                line.strip_prefix("rename from ")
                    .or_else(|| line.strip_prefix("rename to "))
                    .and_then(git_unquote_path)
            });
        if let Some(path) = path.filter(|path| !path.is_empty() && path != "dev/null") {
            out.insert(path);
            section_has_explicit_paths = true;
        }
    }
    if !section_has_explicit_paths {
        out.extend(header_paths);
    }
    out.into_iter().collect()
}

/// Best-effort fallback for binary diffs, which have no `---` / `+++` lines.
/// Text and rename sections replace this answer with their unambiguous marker
/// paths. For the ordinary same-path case, select the ` b/` boundary whose two
/// sides agree; this remains correct when the filename itself contains ` b/`.
fn diff_header_paths(rest: &str) -> Vec<String> {
    if rest.starts_with('"') {
        return git_quoted_tokens(rest)
            .into_iter()
            .filter_map(|path| {
                path.strip_prefix("a/")
                    .or_else(|| path.strip_prefix("b/"))
                    .map(str::to_string)
            })
            .take(2)
            .collect();
    }
    let Some(without_a) = rest.strip_prefix("a/") else {
        return Vec::new();
    };
    let boundaries: Vec<usize> = without_a.match_indices(" b/").map(|(at, _)| at).collect();
    let boundary = boundaries
        .iter()
        .copied()
        .find(|at| without_a[..*at] == without_a[*at + 3..])
        .or_else(|| boundaries.last().copied());
    let Some(boundary) = boundary else {
        return Vec::new();
    };
    vec![
        without_a[..boundary].to_string(),
        without_a[boundary + 3..].to_string(),
    ]
}

/// Decode Git's C-quoted path form, including the octal byte escapes JSON does
/// not understand. Unquoted names are returned unchanged.
fn git_unquote_path(raw: &str) -> Option<String> {
    if !raw.starts_with('"') {
        return Some(raw.to_string());
    }
    let inner = raw.strip_prefix('"')?.strip_suffix('"')?;
    let bytes = inner.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] != b'\\' {
            out.push(bytes[index]);
            index += 1;
            continue;
        }
        index += 1;
        let escaped = *bytes.get(index)?;
        match escaped {
            b'a' => out.push(7),
            b'b' => out.push(8),
            b't' => out.push(b'\t'),
            b'n' => out.push(b'\n'),
            b'v' => out.push(11),
            b'f' => out.push(12),
            b'r' => out.push(b'\r'),
            b'\\' | b'"' => out.push(escaped),
            b'0'..=b'7' => {
                let mut value = escaped - b'0';
                let mut digits = 1;
                while digits < 3 {
                    let Some(next @ b'0'..=b'7') = bytes.get(index + 1).copied() else {
                        break;
                    };
                    value = value.saturating_mul(8).saturating_add(next - b'0');
                    index += 1;
                    digits += 1;
                }
                out.push(value);
            }
            _ => return None,
        }
        index += 1;
    }
    Some(String::from_utf8_lossy(&out).to_string())
}

fn git_quoted_tokens(mut raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    while out.len() < 2 {
        raw = raw.trim_start();
        if !raw.starts_with('"') {
            break;
        }
        let mut escaped = false;
        let mut end = None;
        for (index, byte) in raw.as_bytes().iter().copied().enumerate().skip(1) {
            if byte == b'"' && !escaped {
                end = Some(index);
                break;
            }
            escaped = byte == b'\\' && !escaped;
            if byte != b'\\' {
                escaped = false;
            }
        }
        let Some(end) = end else { break };
        let Some(path) = git_unquote_path(&raw[..=end]) else {
            break;
        };
        out.push(path);
        raw = &raw[end + 1..];
    }
    out
}

/// Resolve `owner/repo#number` from the `--review-pr` spelling.
///
/// A diff on disk carries no identity, so a review of one can only be placed in
/// its repository if the caller says which pull request it is. Returns `None`
/// rather than guessing: half an identity gathers the wrong author's history.
pub fn parse_review_pr(reference: &str) -> Option<(String, i64)> {
    let trimmed = reference.trim();
    let (repository, number) = trimmed.rsplit_once('#')?;
    let repository = repository.trim().trim_matches('/');
    if repository.matches('/').count() != 1 || repository.split('/').any(str::is_empty) {
        return None;
    }
    let number: i64 = number.trim().parse().ok()?;
    if number <= 0 {
        return None;
    }
    Some((repository.to_string(), number))
}

/// The login that opened the pull request, when the caller did not already know
/// it. One extra `gh` call, made only for the section that needs it.
pub fn resolve_author(repository: &str, pr_number: i64, project_root: &str) -> String {
    if repository.is_empty() || pr_number <= 0 {
        return String::new();
    }
    let number = pr_number.to_string();
    let args = [
        "pr",
        "view",
        number.as_str(),
        "--repo",
        repository,
        "--json",
        "author",
    ];
    let Ok(raw) = run(GH_BINARY_ENV, "gh", &args, project_root) else {
        return String::new();
    };
    serde_json::from_str::<Value>(&raw)
        .ok()
        .and_then(|value| {
            value
                .get("author")
                .and_then(|author| author.get("login"))
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .unwrap_or_default()
}

#[cfg(test)]
#[path = "review_repo_context_tests.rs"]
mod tests;
