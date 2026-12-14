use std::error::Error;
use std::fmt;

use harn_vm::prepared_run::NetworkRequirement;
use serde::Serialize;
use url::Url;

/// A provider endpoint rejected before an agent or network request starts.
#[derive(Debug, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ProviderConfigurationError {
    InvalidEndpoint {
        provider: String,
        #[serde(skip)]
        source: url::ParseError,
    },
    MissingHost {
        provider: String,
    },
    MissingPort {
        provider: String,
    },
}

impl fmt::Display for ProviderConfigurationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidEndpoint { provider, source } => {
                write!(
                    formatter,
                    "provider '{provider}' has an invalid base URL: {source}"
                )
            }
            Self::MissingHost { provider } => {
                write!(formatter, "provider '{provider}' base URL has no host")
            }
            Self::MissingPort { provider } => {
                write!(
                    formatter,
                    "provider '{provider}' base URL has no known port"
                )
            }
        }
    }
}

impl Error for ProviderConfigurationError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::InvalidEndpoint { source, .. } => Some(source),
            _ => None,
        }
    }
}

pub(crate) fn network_requirement(
    provider: &str,
    base_url: &str,
) -> Result<NetworkRequirement, ProviderConfigurationError> {
    let url =
        Url::parse(base_url).map_err(|source| ProviderConfigurationError::InvalidEndpoint {
            provider: provider.to_string(),
            source,
        })?;
    let destination = url
        .host_str()
        .ok_or_else(|| ProviderConfigurationError::MissingHost {
            provider: provider.to_string(),
        })?
        .to_string();
    let port =
        url.port_or_known_default()
            .ok_or_else(|| ProviderConfigurationError::MissingPort {
                provider: provider.to_string(),
            })?;
    Ok(NetworkRequirement {
        destination,
        protocol: url.scheme().to_string(),
        port,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn endpoint_facts_are_typed_and_do_not_expose_url_credentials() {
        let valid = network_requirement("fixture", "https://example.test:8443/v1").unwrap();
        assert_eq!(
            (
                valid.destination.as_str(),
                valid.protocol.as_str(),
                valid.port
            ),
            ("example.test", "https", 8443)
        );
        let invalid = network_requirement(
            "fixture",
            "https://synthetic-user:synthetic-secret@[invalid",
        )
        .unwrap_err();
        assert!(matches!(
            invalid,
            ProviderConfigurationError::InvalidEndpoint { .. }
        ));
        assert_eq!(
            serde_json::to_value(&invalid).unwrap(),
            json!({"kind": "invalid_endpoint", "provider": "fixture"})
        );
        assert!(!invalid.to_string().contains("synthetic-secret"));
        assert!(matches!(
            network_requirement("fixture", "file:///tmp/endpoint"),
            Err(ProviderConfigurationError::MissingHost { .. })
        ));
        assert!(matches!(
            network_requirement("fixture", "custom://example.test"),
            Err(ProviderConfigurationError::MissingPort { .. })
        ));
    }
}
