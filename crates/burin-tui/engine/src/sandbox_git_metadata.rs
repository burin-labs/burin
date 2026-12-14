//! Git metadata the confined child may read (bc#12352).

use std::path::PathBuf;

/// The git metadata a tool walking up from the workspace needs to read: the
/// enclosing repository's `.git` and the directories it names.
///
/// In a linked worktree `.git` is a file pointing at
/// `<common>/worktrees/<name>`, and git, ruff and `make lint` read that file,
/// the worktree's own gitdir and the common dir (bc#12352). Granting the
/// workspace alone made them fail with `Operation not permitted`.
///
/// The grant is exactly what git resolves: the `.git` entry, its gitdir and its
/// common dir. Nothing above them, and no sibling worktree is named. A `.git`
/// file is repository content, so its pointer is believed only when it is
/// mutual (the gitdir's `gitdir` back-pointer names this `.git` file) and both
/// directories look like git directories; a forged pointer at `~/.ssh` earns
/// nothing. Paths inside the workspace need no grant and are omitted.
///
/// A project opened in a subfolder of its repository also gets the
/// repository's working tree, read only. git changes into the repository top
/// before it does anything, and it reads the index, `.gitignore` and every
/// tracked file it compares, so with only `.git` granted `git diff` failed with
/// "unable to get current working directory" and `git status` reported the
/// unreadable files outside the folder as modified. Nothing outside the opened
/// folder becomes writable: Harn keeps the workspace's own write grant inside a
/// read-only root that contains it. A repository whose top is `/`, the home
/// directory or one of its ancestors (a dotfiles repository) gets only its git
/// metadata, because its working tree is the whole home directory.
pub(super) fn read_roots(project_root: &std::path::Path) -> Vec<String> {
    let home = burin_tui_util::paths::home_dir().and_then(|home| std::fs::canonicalize(home).ok());
    read_roots_with_home(project_root, home.as_deref())
}

fn read_roots_with_home(
    project_root: &std::path::Path,
    home: Option<&std::path::Path>,
) -> Vec<String> {
    let Ok(workspace) = std::fs::canonicalize(project_root) else {
        return Vec::new();
    };
    let Some(dot_git) = workspace
        .ancestors()
        .map(|dir| dir.join(".git"))
        .find(|candidate| candidate.symlink_metadata().is_ok())
    else {
        return Vec::new();
    };
    let looks_like_git_dir =
        |dir: &std::path::Path| dir.join("HEAD").is_file() && dir.join("objects").is_dir();
    let mut roots = Vec::new();
    if dot_git.is_dir() {
        roots.push(dot_git.clone());
    } else if let Some((gitdir, common)) = linked_worktree_git_dirs(&dot_git) {
        if looks_like_git_dir(&common) {
            roots.push(dot_git.clone());
            roots.push(gitdir);
            roots.push(common);
        }
    }
    let top = dot_git.parent().filter(|top| *top != workspace);
    let top_is_too_broad = |top: &std::path::Path| {
        top.parent().is_none() || home.is_some_and(|home| home.starts_with(top))
    };
    if let Some(top) = top.filter(|top| !roots.is_empty() && !top_is_too_broad(top)) {
        // The working tree holds the `.git` entry, so it replaces that grant.
        roots[0] = top.to_path_buf();
    }
    roots.retain(|root| !root.starts_with(&workspace));
    roots.dedup();
    roots
        .into_iter()
        .map(|root| root.to_string_lossy().into_owned())
        .collect()
}

/// The gitdir and common dir a linked worktree's `.git` file names, or `None`
/// when the pointer is not mutual.
fn linked_worktree_git_dirs(dot_git: &std::path::Path) -> Option<(PathBuf, PathBuf)> {
    let pointer = std::fs::read_to_string(dot_git).ok()?;
    let target = pointer.trim().strip_prefix("gitdir:")?.trim();
    let base = dot_git.parent()?;
    let gitdir = std::fs::canonicalize(base.join(target)).ok()?;
    let back = std::fs::read_to_string(gitdir.join("gitdir")).ok()?;
    let back = std::fs::canonicalize(gitdir.parent()?.join(back.trim())).ok()?;
    if back != dot_git {
        return None;
    }
    let common = std::fs::read_to_string(gitdir.join("commondir")).ok()?;
    let common = std::fs::canonicalize(gitdir.join(common.trim())).ok()?;
    Some((gitdir, common))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// bc#12352: a `.git` pointer is repository content, so it earns a read grant
    /// only when it is mutual and both directories are git directories. A forged
    /// pointer at a credential directory earns nothing.
    #[test]
    fn a_forged_git_pointer_earns_no_read_grant() {
        let base = tempfile::TempDir::new().expect("base");
        let base = base.path().canonicalize().expect("canonical base");
        let make_git_dir = |dir: &std::path::Path| {
            std::fs::create_dir_all(dir.join("objects")).expect("objects");
            std::fs::write(dir.join("HEAD"), "ref: refs/heads/main\n").expect("HEAD");
        };
        let common = base.join("main/.git");
        make_git_dir(&common);
        let gitdir = common.join("worktrees/wt");
        std::fs::create_dir_all(&gitdir).expect("gitdir");
        let worktree = base.join("wt");
        let workspace = worktree.join("cell");
        std::fs::create_dir_all(&workspace).expect("workspace");
        std::fs::write(gitdir.join("commondir"), "../..\n").expect("commondir");
        std::fs::write(
            gitdir.join("gitdir"),
            format!("{}\n", worktree.join(".git").display()),
        )
        .expect("back-pointer");
        std::fs::write(
            worktree.join(".git"),
            format!("gitdir: {}\n", gitdir.display()),
        )
        .expect("pointer");

        let granted = read_roots(&workspace);
        assert_eq!(
            granted,
            vec![worktree.clone(), gitdir.clone(), common.clone()]
        );

        // A sibling worktree's gitdir and the parent checkout are not named.
        assert!(!granted.contains(
            &common
                .join("worktrees/other")
                .to_string_lossy()
                .into_owned()
        ));
        assert!(!granted.contains(&base.join("main").to_string_lossy().into_owned()));

        // Forged: points at a credential-like directory with no git shape.
        let secrets = base.join("home/.ssh");
        std::fs::create_dir_all(&secrets).expect("secrets");
        std::fs::write(
            worktree.join(".git"),
            format!("gitdir: {}\n", secrets.display()),
        )
        .expect("forged pointer");
        assert!(read_roots(&workspace).is_empty());

        // Non-mutual: a real gitdir whose back-pointer names another worktree.
        std::fs::write(
            worktree.join(".git"),
            format!("gitdir: {}\n", gitdir.display()),
        )
        .expect("pointer");
        std::fs::write(
            gitdir.join("gitdir"),
            format!("{}\n", base.join("elsewhere/.git").display()),
        )
        .expect("other back-pointer");
        assert!(read_roots(&workspace).is_empty());
    }

    /// A subfolder project gets its repository's working tree read only, so git
    /// can run there, unless that working tree is the home directory or above.
    #[test]
    fn a_subfolder_project_reads_its_repository_unless_the_repository_is_home() {
        let base = tempfile::TempDir::new().expect("base");
        let base = base.path().canonicalize().expect("canonical base");
        let repo = base.join("home/me/repo");
        let workspace = repo.join("app");
        std::fs::create_dir_all(repo.join(".git")).expect(".git");
        std::fs::create_dir_all(&workspace).expect("workspace");

        let home = base.join("home/me");
        assert_eq!(
            read_roots_with_home(&workspace, Some(&home)),
            vec![repo.clone()]
        );
        // The repository's own top needs no grant: it is the workspace.
        assert!(read_roots_with_home(&repo, Some(&home)).is_empty());

        // A dotfiles repository at home keeps today's metadata-only grant.
        std::fs::create_dir_all(home.join(".git")).expect("home .git");
        let dotfiles_project = home.join("notes");
        std::fs::create_dir_all(&dotfiles_project).expect("notes");
        assert_eq!(
            read_roots_with_home(&dotfiles_project, Some(&home)),
            vec![home.join(".git")]
        );
    }
}
