//! Shared `http://host[:port]` authority parsing.
//!
//! The portal probe and the backend health probe both need to crack an
//! `http://` URL into a connectable `(host, port)` plus the original `Host`
//! header. They grew identical copies; this module is the single owner. It
//! keeps the IPv6-aware `[host]:port` handling the portal copy carried, so the
//! backend probe gains bracketed-IPv6 support for free.

/// A parsed `http://` authority: the connectable host and port, plus the
/// original authority string to send back as the `Host` header.
pub(crate) struct HttpEndpoint {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) host_header: String,
}

/// Parse an `http://host[:port][/path]` URL into an [`HttpEndpoint`].
///
/// Returns `None` for non-`http://` URLs (including `https://`) and for empty
/// authorities/hosts. Bracketed IPv6 literals (`http://[::1]:4175`) are
/// supported; a missing port defaults to 80.
pub(crate) fn parse_http_endpoint(raw: &str) -> Option<HttpEndpoint> {
    let rest = raw.strip_prefix("http://")?;
    let authority_end = rest.find('/').unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return None;
    }

    let (host, port) = if let Some(bracketed) = authority.strip_prefix('[') {
        let end = bracketed.find(']')?;
        let host = &bracketed[..end];
        let suffix = &bracketed[end + 1..];
        let port = suffix
            .strip_prefix(':')
            .and_then(|value| value.parse::<u16>().ok())
            .unwrap_or(80);
        (host.to_string(), port)
    } else if let Some((host, port)) = authority.rsplit_once(':') {
        let port = port.parse::<u16>().ok()?;
        (host.to_string(), port)
    } else {
        (authority.to_string(), 80)
    };
    if host.is_empty() {
        return None;
    }
    Some(HttpEndpoint {
        host,
        port,
        host_header: authority.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_http_endpoint_accepts_localhost_with_port() {
        let endpoint = parse_http_endpoint("http://127.0.0.1:4175").expect("endpoint");
        assert_eq!(endpoint.host, "127.0.0.1");
        assert_eq!(endpoint.port, 4175);
        assert_eq!(endpoint.host_header, "127.0.0.1:4175");
    }

    #[test]
    fn parse_http_endpoint_defaults_port_when_absent() {
        let endpoint = parse_http_endpoint("http://localhost/health").expect("endpoint");
        assert_eq!(endpoint.host, "localhost");
        assert_eq!(endpoint.port, 80);
        assert_eq!(endpoint.host_header, "localhost");
    }

    #[test]
    fn parse_http_endpoint_handles_bracketed_ipv6() {
        let endpoint = parse_http_endpoint("http://[::1]:4175/status").expect("endpoint");
        assert_eq!(endpoint.host, "::1");
        assert_eq!(endpoint.port, 4175);
        assert_eq!(endpoint.host_header, "[::1]:4175");
    }

    #[test]
    fn parse_http_endpoint_rejects_non_http() {
        assert!(parse_http_endpoint("not a url").is_none());
        assert!(parse_http_endpoint("https://127.0.0.1:4175").is_none());
        assert!(parse_http_endpoint("https://api.example.com").is_none());
    }
}
