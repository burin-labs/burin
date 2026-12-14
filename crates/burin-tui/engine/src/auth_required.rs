//! The ACP `auth_required` refusal, as a typed error.
//!
//! Harn answers a session request from an unauthenticated client with the
//! JSON-RPC error `-32000 auth_required`, whose data names the accepted
//! `authMethods`. Rendered as a bare JSON-RPC error, the attach dead-ends with
//! nothing a person can act on (bc#6538). Typing it lets the attaching surface
//! say how to supply credentials.

use serde_json::Value;

/// The ACP error code Harn uses for `auth_required`.
const ACP_AUTH_REQUIRED_CODE: i64 = -32000;
const ACP_AUTH_REQUIRED_MESSAGE: &str = "auth_required";
/// Method ids are server-supplied text shown to a person; bound them.
const MAX_METHOD_ID_CHARS: usize = 64;
const MAX_METHODS: usize = 8;

/// An ACP server refused a request until the client authenticates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AcpAuthRequired {
    /// The `authMethods[].id` values the server named, in its order. Empty when
    /// the server named none or sent data this client cannot read.
    pub methods: Vec<String>,
}

impl AcpAuthRequired {
    /// Recognize the refusal from a JSON-RPC error's code, message, and data.
    pub(crate) fn from_error(code: i64, message: &str, data: Option<&Value>) -> Option<Self> {
        if code != ACP_AUTH_REQUIRED_CODE || message != ACP_AUTH_REQUIRED_MESSAGE {
            return None;
        }
        let methods = data
            .and_then(|data| data.get("authMethods"))
            .and_then(Value::as_array)
            .map(|methods| {
                methods
                    .iter()
                    .filter_map(|method| method.get("id").and_then(Value::as_str))
                    .filter(|id| {
                        !id.is_empty()
                            && id.chars().count() <= MAX_METHOD_ID_CHARS
                            && id.chars().all(|c| c.is_ascii_graphic())
                    })
                    .take(MAX_METHODS)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        Some(Self { methods })
    }
}

impl std::fmt::Display for AcpAuthRequired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.methods.is_empty() {
            write!(
                f,
                "the ACP server requires authentication and named no method"
            )
        } else {
            write!(
                f,
                "the ACP server requires authentication; accepted methods: {}",
                self.methods.join(", ")
            )
        }
    }
}

impl std::error::Error for AcpAuthRequired {}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_the_methods_the_server_names() {
        let data = json!({"authMethods": [{"id": "api-key", "name": "API key"}, {"id": "oauth"}]});
        let refusal = AcpAuthRequired::from_error(-32000, "auth_required", Some(&data)).unwrap();
        assert_eq!(refusal.methods, vec!["api-key", "oauth"]);
        assert_eq!(
            refusal.to_string(),
            "the ACP server requires authentication; accepted methods: api-key, oauth"
        );
    }

    #[test]
    fn malformed_or_missing_data_still_names_the_refusal() {
        for data in [
            None,
            Some(json!({})),
            Some(json!({"authMethods": "api-key"})),
            Some(json!({"authMethods": [{"id": 7}, {"name": "no id"}, {"id": ""}]})),
            Some(json!({"authMethods": [{"id": "a\nforged line"}, {"id": "x".repeat(65)}]})),
        ] {
            let refusal = AcpAuthRequired::from_error(-32000, "auth_required", data.as_ref())
                .expect("the code and message alone identify the refusal");
            assert!(refusal.methods.is_empty(), "{data:?}");
            assert_eq!(
                refusal.to_string(),
                "the ACP server requires authentication and named no method"
            );
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn await_response_returns_the_typed_refusal() {
        let (transport, _requests) = crate::ChannelTransport::for_test();
        let (frames_tx, mut frames) = tokio::sync::mpsc::unbounded_channel::<String>();
        frames_tx
            .send(
                json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "error": {
                        "code": -32000,
                        "message": "auth_required",
                        "data": {"authMethods": [{"id": "api-key"}]},
                    },
                })
                .to_string(),
            )
            .unwrap();
        let error = crate::await_response(
            &mut frames,
            &transport,
            &crate::LocalHostResponder::new(),
            2,
            std::time::Duration::from_secs(5),
        )
        .await
        .expect_err("an auth refusal is an error");
        let refusal = error
            .downcast_ref::<AcpAuthRequired>()
            .expect("the refusal is typed, not a bare JSON-RPC string");
        assert_eq!(refusal.methods, vec!["api-key"]);
    }

    /// bc#6538: `--continue` sends `session/load`, which has its own response
    /// loop. A refusal there must be the same typed error, not a plain string.
    #[tokio::test(flavor = "current_thread")]
    async fn a_session_load_refusal_is_the_typed_refusal() {
        let (transport, _requests) = crate::ChannelTransport::for_test();
        let (frames_tx, mut frames) = tokio::sync::mpsc::unbounded_channel::<String>();
        frames_tx
            .send(
                json!({
                    "jsonrpc": "2.0",
                    "id": 3,
                    "error": {
                        "code": -32000,
                        "message": "auth_required",
                        "data": {"authMethods": [{"id": "api-key"}]},
                    },
                })
                .to_string(),
            )
            .unwrap();
        let error = crate::bring_up::await_load_response(
            &mut frames,
            &transport,
            &crate::LocalHostResponder::new(),
            3,
            std::time::Duration::from_secs(5),
        )
        .await
        .expect_err("an auth refusal is an error");
        let refusal = error
            .downcast_ref::<AcpAuthRequired>()
            .expect("the load refusal is typed, not a bare session/load string");
        assert_eq!(refusal.methods, vec!["api-key"]);
    }

    #[test]
    fn other_errors_are_not_an_auth_refusal() {
        assert_eq!(AcpAuthRequired::from_error(-32000, "internal", None), None);
        assert_eq!(
            AcpAuthRequired::from_error(-32603, "auth_required", None),
            None
        );
    }
}
