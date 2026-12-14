//! Shared helpers for probing local model/runtime endpoints.

use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

/// Parse `host`/`port` out of endpoint strings such as `127.0.0.1:11434`,
/// `http://127.0.0.1:11434`, or `http://localhost:8001/v1/models`.
pub fn host_port(endpoint: &str, default_port: u16) -> Option<(String, u16)> {
    let endpoint = endpoint.trim();
    let rest = endpoint
        .split_once("://")
        .map_or(endpoint, |(_, rest)| rest);
    // A non-special scheme keeps an explicit `:80`/`:443` as written, where
    // `http`/`https` would report it as absent.
    let url = url::Url::parse(&format!("endpoint://{rest}")).ok()?;
    let host = match url.host()? {
        url::Host::Ipv6(ip) => ip.to_string(),
        host => host.to_string(),
    };
    (!host.is_empty()).then(|| (host, url.port().unwrap_or(default_port)))
}

/// True if a TCP connection to the endpoint host:port succeeds within
/// `timeout`.
pub fn is_reachable(endpoint: &str, default_port: u16, timeout: Duration) -> bool {
    let Some((host, port)) = host_port(endpoint, default_port) else {
        return false;
    };
    let Ok(addrs) = (host.as_str(), port).to_socket_addrs() else {
        return false;
    };
    addrs
        .into_iter()
        .any(|addr| TcpStream::connect_timeout(&addr, timeout).is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_port_parses_plain_and_url_endpoints() {
        assert_eq!(
            host_port("127.0.0.1:11434", 11434),
            Some(("127.0.0.1".to_string(), 11434))
        );
        assert_eq!(
            host_port("http://localhost:8123/v1/models", 8001),
            Some(("localhost".to_string(), 8123))
        );
        assert_eq!(
            host_port("http://example.test", 8001),
            Some(("example.test".to_string(), 8001))
        );
        assert_eq!(host_port("", 11434), None);
    }

    #[test]
    fn host_port_handles_bracketed_ipv6() {
        assert_eq!(
            host_port("http://[::1]:11434", 11434),
            Some(("::1".to_string(), 11434))
        );
        assert_eq!(host_port("[::1]", 11434), Some(("::1".to_string(), 11434)));
        assert_eq!(host_port("[::1]:abc", 11434), None);
    }

    #[test]
    fn host_port_ignores_userinfo_and_keeps_explicit_default_ports() {
        assert_eq!(
            host_port("http://u:p@localhost:11434", 1),
            Some(("localhost".to_string(), 11434))
        );
        assert_eq!(
            host_port("http://localhost:80", 11434),
            Some(("localhost".to_string(), 80))
        );
        assert_eq!(host_port("localhost:abc", 11434), None);
    }
}
