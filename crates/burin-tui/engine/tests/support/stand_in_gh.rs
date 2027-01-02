//! A made-up `gh` for the tests of the login path, never the real one.

use std::path::{Path, PathBuf};

pub const TOKEN: &str = "fake-gh-login-13174-canary";

/// Compiled, since Harn grants nothing to a script. It prints [`TOKEN`] for
/// `gh auth token` and notes the read in `counter`. Anything else prints
/// whether the login arrived.
pub fn compile_stand_in(bin: &Path, counter: &Path, host_path: &str) -> PathBuf {
    std::fs::create_dir_all(bin).unwrap();
    let gh = bin.join("gh");
    let source = tempfile::tempdir().unwrap();
    let main = source.path().join("main.rs");
    std::fs::write(
        &main,
        format!(
            r##"
use std::io::Write as _;
fn main() {{
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args == ["auth", "token", "--hostname", "github.com"] {{
        let mut counter = std::fs::OpenOptions::new()
            .create(true).append(true).open({counter:?}).unwrap();
        writeln!(counter, "read").unwrap();
        println!("{TOKEN}");
        return;
    }}
    if args == ["config", "get", "user", "--host", "github.com"] {{
        println!("made-up-account");
        return;
    }}
    let stored = std::env::var("GH_CONFIG_DIR").ok()
        .and_then(|dir| std::fs::read_to_string(format!("{{dir}}/hosts.yml")).ok())
        .unwrap_or_default();
    let exported = std::env::var("GH_TOKEN").unwrap_or_default();
    if stored.contains("{TOKEN}") || exported == "{TOKEN}" {{
        println!("gh-grant=match");
    }} else if !exported.is_empty() {{
        println!("gh-grant=other");
    }} else {{
        println!("gh-grant=absent");
    }}
}}
"##,
            counter = counter.display().to_string(),
        ),
    )
    .unwrap();
    // The test runner sets CARGO; `rustc` sits beside it in the toolchain.
    let rustc = std::env::var_os("CARGO").map_or_else(
        || PathBuf::from("rustc"),
        |cargo| PathBuf::from(cargo).with_file_name("rustc"),
    );
    let status = std::process::Command::new(rustc)
        .env("PATH", host_path)
        .arg(&main)
        .arg("-o")
        .arg(&gh)
        .status()
        .expect("run rustc for the stand-in gh");
    assert!(status.success(), "the stand-in gh did not compile");
    gh
}
