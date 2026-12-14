//! Product destinations for confined agent commands. Harn owns the proxy,
//! DNS pinning and OS enforcement; this list never changes Harn's own web policy.

use anyhow::{anyhow, Result};

const MAX_EXTRA_HOSTS: usize = 128;

pub(crate) fn validate_host_count(count: usize) -> Result<()> {
    if count > MAX_EXTRA_HOSTS {
        return Err(anyhow!(
            "process.network_allow is limited to {MAX_EXTRA_HOSTS} destinations"
        ));
    }
    Ok(())
}

/// Package indexes and their download hosts. Exact hosts avoid granting every
/// tenant of a hosting provider. Defaults select port 443; extras need operator policy.
const PACKAGE_HOSTS: &[&str] = &[
    "registry.npmjs.org:443",
    "registry.yarnpkg.com:443",
    "pypi.org:443",
    "files.pythonhosted.org:443",
    "proxy.golang.org:443",
    "sum.golang.org:443",
    "storage.googleapis.com:443",
    "index.crates.io:443",
    "static.crates.io:443",
    "crates.io:443",
    "rubygems.org:443",
    "index.rubygems.org:443",
    "github.com:443",
    "api.github.com:443",
    "raw.githubusercontent.com:443",
    "codeload.github.com:443",
    "objects.githubusercontent.com:443",
    "release-assets.githubusercontent.com:443",
];

/// Policy files request individual destinations, not Harn's wildcard/CIDR rule
/// language. Normalize at this boundary so the reviewed text is the granted host.
pub(crate) fn validate_hosts(hosts: Vec<String>) -> Result<Vec<String>> {
    validate_host_count(hosts.len())?;
    let mut normalized = Vec::new();
    for host in hosts {
        if host.is_empty()
            || host
                .chars()
                .any(|c| c.is_whitespace() || "/\\,@;*?#".contains(c))
        {
            return Err(anyhow!(
                "process.network_allow requires an exact host with an optional port: {host:?}"
            ));
        }
        let url = url::Url::parse(&format!("https://{host}"))
            .map_err(|_| anyhow!("invalid process.network_allow destination {host:?}"))?;
        let name = url
            .host_str()
            .ok_or_else(|| anyhow!("missing network host"))?;
        if matches!(url.host(), Some(url::Host::Domain(name)) if !name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b".-_".contains(&c)))
        {
            return Err(anyhow!("invalid process.network_allow host {host:?}"));
        }
        let destination = format!("{name}:{}", url.port_or_known_default().unwrap_or(443));
        if !normalized.contains(&destination) {
            normalized.push(destination);
        }
    }
    Ok(normalized)
}

pub(crate) fn allowlist(confines_children: bool, extra: &[String]) -> Option<Vec<String>> {
    // Linux needs a usable network namespace relay, which stock AppArmor can
    // prohibit. Do not describe its current child networking as confined.
    if !cfg!(target_os = "macos") || !confines_children {
        return None;
    }
    let mut hosts: Vec<String> = PACKAGE_HOSTS.iter().map(|host| (*host).into()).collect();
    for host in extra {
        if !hosts.contains(host) {
            hosts.push(host.clone());
        }
    }
    Some(hosts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reviewed_destinations_cannot_hide_more_rules_or_url_components() {
        for host in [
            "",
            "*",
            "*.example.org",
            "a,b",
            "a;b",
            "a\nb",
            "a/b",
            "user@host",
            "host?x",
            "host#x",
            "a%2cb",
            "a%3bb",
        ] {
            assert!(validate_hosts(vec![host.into()]).is_err(), "{host:?}");
        }
        assert_eq!(
            validate_hosts(vec![
                "EXAMPLE.org".into(),
                "example.org:443".into(),
                "127.0.0.1:8080".into()
            ])
            .unwrap(),
            ["example.org:443", "127.0.0.1:8080"]
        );
    }

    #[test]
    fn explicit_unrestricted_profile_never_arms_a_proxy() {
        assert!(allowlist(false, &["example.org:443".into()]).is_none());
        let hosts = allowlist(true, &["example.org:443".into()]);
        if cfg!(target_os = "macos") {
            let hosts = hosts.unwrap();
            assert!(hosts.contains(&"registry.npmjs.org:443".into()));
            assert!(hosts.contains(&"example.org:443".into()));
            assert!(!hosts.iter().any(|host| host.contains("127.0.0.1")));
        } else {
            assert!(hosts.is_none());
        }
    }
}
