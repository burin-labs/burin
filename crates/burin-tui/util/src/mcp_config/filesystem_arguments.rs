use std::collections::BTreeSet;
use std::path::Path;

pub(super) fn normalized_filesystem_arguments(
    args: Vec<String>,
    project_root: &str,
) -> Vec<String> {
    if !args.iter().any(|arg| is_filesystem_package_ref(arg)) {
        return args;
    }

    let root_indexes = args
        .iter()
        .enumerate()
        .filter_map(|(index, arg)| {
            if !arg.starts_with('-') && !is_filesystem_package_ref(arg) {
                Some(index)
            } else {
                None
            }
        })
        .collect::<BTreeSet<_>>();
    if root_indexes.is_empty() {
        if Path::new(project_root).is_dir() {
            let mut next = args;
            next.push(project_root.to_string());
            return next;
        }
        return args;
    }

    let mut valid_roots = root_indexes
        .iter()
        .filter_map(|index| {
            let root = &args[*index];
            Path::new(root).is_dir().then(|| root.clone())
        })
        .collect::<Vec<_>>();
    if valid_roots.len() == root_indexes.len() {
        return args;
    }
    if valid_roots.is_empty() && Path::new(project_root).is_dir() {
        valid_roots.push(project_root.to_string());
    }
    if valid_roots.is_empty() {
        return args;
    }

    let prefix = args
        .into_iter()
        .enumerate()
        .filter_map(|(index, arg)| (!root_indexes.contains(&index)).then_some(arg));
    prefix.chain(valid_roots).collect()
}

fn is_filesystem_package_ref(arg: &str) -> bool {
    const PACKAGE: &str = "@modelcontextprotocol/server-filesystem";
    arg == PACKAGE
        || arg
            .strip_prefix(PACKAGE)
            .is_some_and(|suffix| suffix.starts_with('@'))
        || arg.ends_with("/server-filesystem")
}
