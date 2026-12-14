use burin_tui_external_actions::{evaluate, ActionRequest, Ledger, RecordRequest};
use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{unsupported_host_call, BurinHostResponder};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LedgerListRequest {
    #[serde(default = "default_ledger_list_limit")]
    limit: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SpendSummaryRequest {
    #[serde(default)]
    since_ms: i64,
}

fn default_ledger_list_limit() -> usize {
    50
}

impl BurinHostResponder {
    pub(super) fn dispatch_external_action(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "authorize" => self.authorize_external_action(args),
            "record" => match serde_json::from_value::<RecordRequest>(args.clone()) {
                Ok(request) => {
                    self.with_external_action_ledger(|ledger| ledger.record(&request.activity))
                }
                Err(error) => invalid_input("record", error),
            },
            "list" => self.with_external_action_ledger(|ledger| {
                let request = serde_json::from_value::<LedgerListRequest>(args.clone())
                    .map_err(|error| format!("list rejected its input: {error}"))?;
                ledger.list(request.limit)
            }),
            "spend_summary" => self.with_external_action_ledger(|ledger| {
                let request = serde_json::from_value::<SpendSummaryRequest>(args.clone())
                    .map_err(|error| format!("spend_summary rejected its input: {error}"))?;
                ledger.spend_summary(request.since_ms)
            }),
            _ => unsupported_host_call(&format!("external_action.{op}")),
        }
    }

    fn authorize_external_action(&self, args: &Value) -> HostResponse {
        let request = match serde_json::from_value::<ActionRequest>(args.clone()) {
            Ok(request) => request,
            Err(error) => return invalid_input("authorize", error),
        };
        match serde_json::to_value(evaluate(
            &self.config.external_action_policy,
            self.config.managed_external_action_policy.as_ref(),
            &request,
        )) {
            Ok(value) => HostResponse::Ok(value),
            Err(error) => HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                message: format!("could not encode external-action decision: {error}"),
            },
        }
    }

    fn with_external_action_ledger<T: Serialize>(
        &self,
        operation: impl FnOnce(&Ledger) -> Result<T, String>,
    ) -> HostResponse {
        let Some(path) = self.config.external_action_ledger_path.as_ref() else {
            return HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                message: "external-action ledger path is unavailable".to_string(),
            };
        };
        match Ledger::open(path)
            .and_then(|ledger| operation(&ledger))
            .and_then(|value| serde_json::to_value(value).map_err(|error| error.to_string()))
        {
            Ok(value) => HostResponse::Ok(value),
            Err(error) => HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                message: format!("external-action ledger failed: {error}"),
            },
        }
    }
}

fn invalid_input(operation: &str, error: serde_json::Error) -> HostResponse {
    HostResponse::Err {
        code: JSONRPC_INVALID_PARAMS,
        message: format!("external_action.{operation} rejected its input: {error}"),
    }
}
