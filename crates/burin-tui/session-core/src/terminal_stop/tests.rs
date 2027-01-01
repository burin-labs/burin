//! Tests for [`super`], the typed terminal checkpoint.
//!
//! The checkpoint in `provider_auth_failure` is not invented. It is the one a
//! real turn produced on 2026-09-21 against the hosted Anthropic route with a
//! deliberately invalid key, copied out of the envelope field by field.

use serde_json::json;

use super::*;
use crate::ModelReach;

/// The measured checkpoint from the bc#8985 reproduction.
fn provider_auth_failure() -> Value {
    json!({
        "kind": "provider_error",
        "reason": "auth",
        "owner": "provider",
        "lifecycle_state": "failed",
        "run_record_status": "failed",
        "terminalClass": "provider_misconfigured",
        "message": "anthropic HTTP 401 Unauthorized [auth_failure]: invalid x-api-key (type: authentication_error, type: error, request_id: req_011CfGfQ3cFoT46KaEQAJbUU)"
    })
}

fn evidence() -> StopEvidence {
    StopEvidence {
        model_reach: ModelReach::Reached,
        ..StopEvidence::default()
    }
}

#[test]
fn every_terminal_class_keeps_boundary_diagnostics_out_of_the_primary_notice() {
    for class in HarnAgentTerminalClass::KNOWN
        .iter()
        .map(HarnAgentTerminalClass::as_str)
        .chain(["future_terminal_class"])
    {
        let stop = TerminalStop::from_checkpoint(&json!({
            "kind": "provider_error",
            "terminalClass": class,
            "message": if class == "managed_allowance_unavailable" { "Your gateway allowance is used up. Ask your gateway admin." } else { "boundary-diagnostic-canary HTTP 401 [auth_failure]" },
            "detail": "detail-diagnostic-canary request_id: private-request"
        }))
        .expect("typed checkpoint reached");
        let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
        assert!(!summary.contains("diagnostic-canary"), "{class}: {summary}");
        assert!(!summary.contains("The provider said"), "{class}: {summary}");
        assert!(stop
            .machine_reason()
            .contains(stop.message.as_deref().unwrap()));
        assert!(stop.machine_reason().contains("detail-diagnostic-canary"));
    }
}

#[test]
fn content_policy_checkpoint_replaces_misleading_retry_prose() {
    let checkpoint = json!({
        "kind": "provider_error",
        "terminalClass": "provider_content_policy",
        "message": "invalid key, timeout, retry",
        "detail": "restart the runtime",
    });
    let stop = TerminalStop::from_checkpoint(&checkpoint).expect("typed provider refusal");
    for selector in [None, Some("`/model`")] {
        let summary = stop.summary_with_model_selector(&evidence(), selector);
        let shared = turn_stop_notice(
            &HarnAgentTerminalClass::ProviderContentPolicy,
            selector,
            None,
        );
        assert!(summary.contains(&shared.transcript), "{summary}");
        for misleading in ["invalid key", "timeout", "retry", "restart"] {
            assert!(!summary.contains(misleading), "{summary}");
        }
    }
    assert!(stop.machine_reason().contains("invalid key"));
}

#[test]
fn a_provider_configuration_failure_offers_settings_without_the_wire_message() {
    let stop = TerminalStop::from_checkpoint(&provider_auth_failure()).expect("a stop to explain");

    for evidence in [evidence(), StopEvidence::default()] {
        let summary = stop.summary(&evidence);
        assert!(
            summary.contains("Burin couldn't use a model for this request"),
            "{summary}"
        );
        assert!(!summary.contains("No model is ready"), "{summary}");
        assert!(summary.contains("add the provider key"), "{summary}");
        assert!(!summary.contains("invalid x-api-key"), "{summary}");
        assert!(!summary.contains("HTTP 401 Unauthorized"), "{summary}");
        assert!(
            !summary.contains("internal reason"),
            "the protocol phrasing must be gone, not merely accompanied: {summary}"
        );
    }
}

#[test]
fn a_rejected_key_names_the_provider_and_keeps_its_diagnostics_in_the_machine_reason() {
    let stop = TerminalStop::from_checkpoint(&provider_auth_failure())
        .expect("a stop to explain")
        .with_key_rejection(Some(KeyRejectionProvider {
            id: "groq".into(),
            display_name: "Groq".into(),
        }));
    let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
    assert!(
        summary.starts_with("Groq rejected your API key."),
        "{summary}"
    );
    assert!(summary.contains("`/model`"), "{summary}");
    assert!(summary.contains("`/keys set groq`"), "{summary}");
    assert!(!summary.contains("HTTP 401"), "{summary}");
    assert!(stop.machine_reason().contains("HTTP 401 Unauthorized"));
}

#[test]
fn a_rejected_call_does_not_rename_a_later_stop_of_another_class() {
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error",
        "terminalClass": "rate_limited",
    }))
    .expect("a stop to explain")
    .with_key_rejection(Some(KeyRejectionProvider {
        id: "groq".into(),
        display_name: "Groq".into(),
    }));
    let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
    assert!(!summary.contains("rejected"), "{summary}");
}

#[test]
fn provider_configuration_failure_allows_the_known_model_route_to_be_shown() {
    let notice = turn_stop_notice(
        &HarnAgentTerminalClass::ProviderMisconfigured,
        Some("`/model`"),
        None,
    );
    assert!(notice.show_route);
    assert!(notice.transcript.contains("a model for this request"));
    assert!(notice.transcript.contains("/model"));
}

#[test]
fn missing_provider_does_not_assume_a_model_was_selected() {
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error",
        "terminalClass": "provider_misconfigured",
        "message": "No LLM provider configured"
    }))
    .unwrap();
    let summary = stop.summary(&StopEvidence::default());
    assert!(summary.contains("a model for this request"), "{summary}");
    assert!(!summary.contains("selected model"), "{summary}");
    assert!(!summary.contains("another model"), "{summary}");
    assert!(!summary.contains("No model is ready"), "{summary}");
}

#[test]
fn the_providers_diagnostic_words_are_not_rewritten() {
    let stop = TerminalStop::from_checkpoint(&provider_auth_failure()).expect("a stop to explain");

    let summary = stop.machine_reason();

    assert!(summary.contains("[auth_failure]"), "{summary}");
    assert!(
        summary.contains("request_id: req_011CfGfQ3cFoT46KaEQAJbUU"),
        "{summary}"
    );
    assert!(
        !summary.contains("auth failure"),
        "the underscore is part of the provider's token: {summary}"
    );
}

/// Configuration failures require a settings repair; an unavailable service
/// needs a service check before a resend.
#[test]
fn a_misconfiguration_is_not_described_as_worth_retrying() {
    let misconfigured =
        TerminalStop::from_checkpoint(&provider_auth_failure()).expect("a stop to explain");
    let unavailable = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error",
        "terminalClass": "provider_unavailable",
        "message": "ollama HTTP 500: Compute error."
    }))
    .expect("a stop to explain");

    assert!(
        misconfigured
            .summary(&evidence())
            .contains("add the provider key"),
        "{:?}",
        misconfigured.summary(&evidence())
    );
    assert!(
        unavailable
            .summary(&evidence())
            .contains("Check that the model service is running and reachable"),
        "{:?}",
        unavailable.summary(&evidence())
    );
}

/// A class this binding does not know says nothing about retrying. Guessing
/// "transient" for an unknown class is the same defect in the other direction:
/// a sentence that reads as a fact and was never established.
#[test]
fn an_unknown_class_claims_nothing_about_retrying() {
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error",
        "terminalClass": "some_future_class",
        "message": "boom"
    }))
    .expect("a stop to explain");

    assert!(stop.retry_advice().unwrap().contains("Update Burin"));
    let summary = stop.summary(&evidence());
    assert!(!summary.contains("another try"), "{summary}");
    assert!(!summary.contains("will fail until"), "{summary}");
}

/// The public outage reproduction reached a guard before HTTP dispatch.
/// Its diagnostic must survive without becoming the primary recovery notice.
#[test]
fn temporary_provider_failures_offer_recovery_without_exposing_runtime_internals() {
    for class in [
        "provider_unavailable",
        "rate_limited",
        "resource_busy",
        "timeout",
    ] {
        let checkpoint = json!({
            "kind": "provider_error",
            "terminalClass": class,
            "message": "network circuit breaker open for ollama/devstral-small-2:24b: 34223ms (half-open probe will follow)",
            "detail": "http://127.0.0.1:49123/v1/chat/completions"
        });
        let stop = TerminalStop::from_checkpoint(&checkpoint).expect("a stop to explain");
        let summary = stop.summary(&StopEvidence::default());
        let recovery = summary.to_lowercase();
        assert!(
            recovery.contains("sending your prompt again")
                || recovery.contains("send your prompt again")
                || recovery.contains("resend the message"),
            "{class}: {summary}"
        );
        assert_eq!(
            summary.contains("choose a model"),
            class != "resource_busy",
            "{class}: {summary}"
        );
        for diagnostic in [
            "circuit breaker",
            "half-open",
            "34223ms",
            "127.0.0.1",
            "asked the model",
        ] {
            assert!(!summary.contains(diagnostic), "{class}: {summary}");
        }
        assert!(!summary.contains("recorded attempts"), "{summary}");
        assert!(stop
            .machine_reason()
            .contains(checkpoint["message"].as_str().unwrap()));
        assert!(stop
            .machine_reason()
            .contains(checkpoint["detail"].as_str().unwrap()));
    }
}

/// A managed spend pause that arrives as a terminal checkpoint, rather than a
/// prompt error, gets the same provider-account remedy the error frame gets.
#[test]
fn a_managed_spend_pause_checkpoint_points_at_the_provider_account() {
    let checkpoint = json!({
        "kind": "provider_error",
        "terminalClass": "managed_spend_paused",
        "message": "Managed AI is paused",
    });
    let stop = TerminalStop::from_checkpoint(&checkpoint).expect("a stop to explain");
    let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
    assert!(
        summary.contains("provider or gateway paused this request"),
        "{summary}"
    );
    assert!(summary.contains("Check your provider account"), "{summary}");
    assert!(summary.contains("`/model`"), "{summary}");
    assert!(!summary.contains("burincode.com"), "{summary}");
    assert!(!summary.contains("provider key"), "{summary}");
    assert!(stop.retry_advice().is_some());
}

#[test]
fn managed_allowance_keeps_the_server_remedy_and_contact_without_provider_diagnostics() {
    let message =
        "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com";
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error", "terminalClass": "managed_allowance_unavailable",
        "reason": "managed_allowance_unavailable", "message": message,
        "detail": "burin HTTP 402 [managed_allowance_unavailable] diagnostic-only"
    }))
    .expect("typed allowance refusal");
    let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
    assert!(summary.starts_with(message), "{summary}");
    assert!(!summary.contains("HTTP 402"), "{summary}");
    assert!(!summary.contains("Add credit"), "{summary}");
    assert!(!summary.contains("/keys"), "{summary}");
    assert!(stop.machine_reason().contains("diagnostic-only"));
}

/// A turn that ended on its own terms is not a stop, so there is nothing to
/// explain and no empty explanation to render.
#[test]
fn a_natural_terminal_is_not_a_stop() {
    assert_eq!(
        TerminalStop::from_checkpoint(&json!({"kind": "natural"})),
        None
    );
}

/// The machine spelling keeps every token exactly as Harn sent it, because the
/// forensic reader and the person need different things from the same stop.
#[test]
fn the_machine_reason_keeps_the_wire_tokens() {
    let stop = TerminalStop::from_checkpoint(&provider_auth_failure()).expect("a stop to explain");

    assert_eq!(
        stop.machine_reason(),
        "agent_terminal_provider_error [provider_misconfigured]: anthropic HTTP 401 Unauthorized \
         [auth_failure]: invalid x-api-key (type: authentication_error, type: error, request_id: \
         req_011CfGfQ3cFoT46KaEQAJbUU)"
    );
}

/// A checkpoint that carries only a kind still explains the stop, and does not
/// render an empty quote or a dangling colon for the fields it lacks.
#[test]
fn a_checkpoint_with_no_message_says_no_more_than_it_knows() {
    let stop = TerminalStop::from_checkpoint(&json!({"kind": "provider_error"}))
        .expect("a stop to explain");

    let summary = stop.summary(&StopEvidence::default());

    assert!(
        summary.contains("the model provider returned an error"),
        "{summary}"
    );
    assert!(!summary.contains("The provider said"), "{summary}");
    assert_eq!(stop.machine_reason(), "agent_terminal_provider_error");
}

/// The app names `/model` where another model may get further. Headless has no
/// such command, and a policy stop is not the model's doing.
#[test]
fn only_the_app_names_the_model_command_and_only_where_it_helps() {
    for (checkpoint, helps) in [
        (json!({"kind": "policy_no_progress"}), true),
        (json!({"kind": "policy_thrash"}), true),
        (json!({"kind": "provider_error"}), true),
        (
            json!({"kind": "provider_error", "terminalClass": "context_overflow"}),
            true,
        ),
        (json!({"kind": "policy_guardrail"}), false),
        (json!({"kind": "policy_budget"}), false),
        (
            json!({"kind": "runtime_error", "terminalClass": "resource_busy"}),
            false,
        ),
    ] {
        let stop = TerminalStop::from_checkpoint(&checkpoint).expect("a stop to explain");
        let app = stop.summary_with_model_selector(&evidence(), Some("`/model`"));
        assert_eq!(app.contains("/model"), helps, "{checkpoint}: {app}");
        assert!(
            !stop.summary(&evidence()).contains("/model"),
            "{checkpoint}"
        );
    }
}

/// Exhausted managed credit is a billing stop. The person reads plain recovery
/// copy, not the transport line (`burin HTTP 402 Payment Required [billing_limit]`).
#[test]
fn an_out_of_credit_stop_reads_as_plain_recovery_not_the_wire_message() {
    let stop = TerminalStop::from_checkpoint(&json!({
        "kind": "provider_error",
        "owner": "provider",
        "terminalClass": "provider_billing",
        "message": "burin HTTP 402 Payment Required [billing_limit]: Your managed AI credit for this billing period is used up."
    }))
    .expect("a stop to explain");

    let summary = stop.summary_with_model_selector(&evidence(), Some("`/model`"));

    assert!(summary.contains("out of credit"), "{summary}");
    assert!(
        summary.contains("choose a model with `/model`"),
        "{summary}"
    );
    assert!(!summary.contains("HTTP 402"), "{summary}");
    assert!(!summary.contains("billing_limit"), "{summary}");
    assert!(stop.machine_reason().contains("billing_limit"));
}
