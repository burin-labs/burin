use std::collections::{BTreeMap, BTreeSet};

use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::connectors;

pub(super) fn connector_api_key_target(plan: &connectors::ConnectorSetupPlan) -> Option<&str> {
    let auth_type = plan
        .auth_type
        .as_deref()?
        .trim()
        .to_ascii_lowercase()
        .replace('_', "-");
    (auth_type == "api-key" && plan.required_secrets.len() == 1)
        .then(|| plan.required_secrets[0].as_str())
}

pub(super) fn apply_burin_connector_credentials(report: &mut connectors::ConnectStatusReport) {
    let environment_ready = ready_declared_environment_accounts(report, |name| {
        std::env::var(name)
            .ok()
            .is_some_and(|value| !value.trim().is_empty())
    });
    // Only the credentials Harn reported as missing need a second opinion. A
    // secret Harn already resolved is one the runtime injects as
    // `args.secrets` at dispatch, so looking it up here would at best agree
    // and at worst prompt the keychain for nothing.
    let accounts = report
        .connectors
        .iter()
        .flat_map(|connector| connector.missing_secrets.iter().cloned())
        .collect::<BTreeSet<_>>();
    let store = (!accounts.is_subset(&environment_ready)).then(ProviderCredentialStore::new);
    let readiness = accounts
        .into_iter()
        .map(|account| {
            let state = if environment_ready.contains(&account) {
                CredentialReadiness::Ready
            } else {
                match &store {
                    Some(Ok(store)) => stored_credential_readiness(store, &account),
                    Some(Err(_)) | None => CredentialReadiness::Unavailable,
                }
            };
            (account, state)
        })
        .collect::<BTreeMap<_, _>>();
    apply_connector_account_status(report, &readiness);
}

fn ready_declared_environment_accounts(
    report: &connectors::ConnectStatusReport,
    mut is_present: impl FnMut(&str) -> bool,
) -> BTreeSet<String> {
    report
        .connectors
        .iter()
        .flat_map(|connector| connector.credential_environment.iter())
        .filter(|source| source.environment_names.iter().any(|name| is_present(name)))
        .map(|source| source.secret.clone())
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CredentialReadiness {
    Ready,
    Missing,
    Unavailable,
}

/// Whether Burin's own store holds this connector credential.
///
/// Presence, not value: the caller only needs to know whether to overturn a
/// `missing_auth` verdict, and reading the credential raises a Keychain access
/// dialog per account where the store's listing raises none. An unreadable
/// store stays distinct from an empty one so the caller can say "could not
/// open" rather than sending the user to a setup step that may already be done.
fn stored_credential_readiness(
    store: &ProviderCredentialStore,
    account: &str,
) -> CredentialReadiness {
    match store.has_credential(account) {
        Ok(true) => CredentialReadiness::Ready,
        Ok(false) => CredentialReadiness::Missing,
        Err(_) => CredentialReadiness::Unavailable,
    }
}

/// Add the credentials Harn cannot see to Harn's connector report.
///
/// Harn owns the connector-auth fact. `harn connect status` resolves every
/// declared secret through the same `harn.provider_auth` chain the runtime
/// injects as `args.secrets` when a connector call dispatches, so a secret
/// Harn reports as present is a secret the agent gets. Burin only fills the
/// one gap Harn has no view of: `/services setup <id>` stores a pasted key as
/// a hidden entry in Burin's own `com.burin` store, which Harn does not read.
///
/// So this is strictly additive. It can clear a `missing_auth` Harn reported,
/// and it never adds one Harn did not — a connector Harn calls connected stays
/// connected here, whatever Burin's own store happens to hold.
fn apply_connector_account_status(
    report: &mut connectors::ConnectStatusReport,
    accounts: &BTreeMap<String, CredentialReadiness>,
) {
    for connector in &mut report.connectors {
        if connector.missing_secrets.is_empty() {
            continue;
        }
        let unresolved = connector
            .missing_secrets
            .iter()
            .filter(|secret| accounts.get(*secret) != Some(&CredentialReadiness::Ready))
            .cloned()
            .collect::<Vec<_>>();
        let unavailable = unresolved
            .iter()
            .any(|secret| accounts.get(secret) == Some(&CredentialReadiness::Unavailable));
        connector.missing_secrets = unresolved;
        // Only a missing-auth verdict is Burin's to overturn. A missing
        // install, revoked credential, missing scope, or provider outage is
        // Harn's report to keep even when a local credential exists.
        if !connector.installed || connector.status != connectors::ConnectorHealth::MissingAuth {
            continue;
        }
        if connector.missing_secrets.is_empty() {
            connector.usable = true;
            connector.status = connectors::ConnectorHealth::Healthy;
            connector.reason =
                burin_tui_util::localization::translate("Credentials are available to Burin.")
                    .to_string();
        } else if unavailable {
            // Harn found nothing and Burin's own store would not open, so
            // neither source can answer. Say that instead of sending the user
            // to a setup step that may already be done.
            connector.usable = false;
            connector.status = connectors::ConnectorHealth::Unknown;
            connector.reason =
                burin_tui_util::localization::translate("Burin could not open the saved credential. Retry setup or use the service's environment variable.")
                    .to_string();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DUFFEL_SECRET: &str = "duffel/test-access-token";

    /// A connector Harn reports as connected: the credential is in
    /// `harn.provider_auth`, so Harn resolved every declared secret and the
    /// runtime injects it as `args.secrets` at dispatch.
    fn duffel_status() -> connectors::ConnectorStatus {
        connectors::ConnectorStatus {
            id: "duffel".to_string(),
            service: None,
            installed: true,
            usable: true,
            status: connectors::ConnectorHealth::Healthy,
            reason: "connector is installed and credentials are present".to_string(),
            auth_type: Some("api_key".to_string()),
            flow: Some("manual".to_string()),
            required_scopes: Vec::new(),
            missing_scopes: Vec::new(),
            required_secrets: vec![DUFFEL_SECRET.to_string()],
            missing_secrets: Vec::new(),
            credential_environment: Vec::new(),
            configuration_environment: Vec::new(),
            recovery: connectors::RecoveryCopy::default(),
        }
    }

    /// The same connector with no credential in any store Harn reads.
    fn duffel_missing_auth_status() -> connectors::ConnectorStatus {
        connectors::ConnectorStatus {
            usable: false,
            status: connectors::ConnectorHealth::MissingAuth,
            reason: format!("missing required secrets: {DUFFEL_SECRET}"),
            missing_secrets: vec![DUFFEL_SECRET.to_string()],
            recovery: connectors::RecoveryCopy {
                missing_auth: Some("Finish setup to connect this service.".to_string()),
                ..connectors::RecoveryCopy::default()
            },
            ..duffel_status()
        }
    }

    fn report_of(connector: connectors::ConnectorStatus) -> connectors::ConnectStatusReport {
        connectors::ConnectStatusReport {
            schema_version: 1,
            manifest: None,
            connectors: vec![connector],
        }
    }

    fn readiness(state: CredentialReadiness) -> BTreeMap<String, CredentialReadiness> {
        BTreeMap::from([(DUFFEL_SECRET.to_string(), state)])
    }

    /// A credential stored with `harn connect api-key` reaches the agent, so
    /// Burin must not tell the user to go finish setting it up.
    #[test]
    fn a_credential_harn_resolved_stays_connected() {
        let mut report = report_of(duffel_status());

        apply_connector_account_status(&mut report, &BTreeMap::new());

        assert!(report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::Healthy
        );
        assert_eq!(
            report.connectors[0].reason,
            "connector is installed and credentials are present"
        );
        assert!(report.connectors[0].missing_secrets.is_empty());
        assert!(!connectors::render_status(&report).contains("test-access-token"));
    }

    /// The control for the case above: with no credential in any store, the
    /// setup prompt is the correct answer and must survive.
    #[test]
    fn a_connector_with_no_credential_anywhere_still_reports_missing_auth() {
        let mut report = report_of(duffel_missing_auth_status());

        apply_connector_account_status(&mut report, &BTreeMap::new());

        assert!(!report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::MissingAuth
        );
        assert_eq!(
            report.connectors[0].missing_secrets,
            vec![DUFFEL_SECRET.to_string()]
        );
        assert_eq!(
            report.connectors[0].detail(),
            "Finish setup to connect this service."
        );
        assert!(!connectors::render_status(&report).contains("test-access-token"));
    }

    /// The gap Burin does own: `/services setup <id>` stores a pasted key in
    /// `com.burin`, which Harn never reads.
    #[test]
    fn a_credential_only_burin_can_see_clears_harn_missing_auth() {
        let mut report = report_of(duffel_missing_auth_status());

        apply_connector_account_status(&mut report, &readiness(CredentialReadiness::Ready));

        assert!(report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::Healthy
        );
        assert_eq!(
            report.connectors[0].reason,
            "Credentials are available to Burin."
        );
        assert!(report.connectors[0].missing_secrets.is_empty());
    }

    /// Burin's store failing to open says nothing about a credential Harn
    /// already resolved.
    #[test]
    fn an_unreadable_burin_store_does_not_disconnect_a_connected_service() {
        let mut report = report_of(duffel_status());

        apply_connector_account_status(&mut report, &readiness(CredentialReadiness::Unavailable));

        assert!(report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::Healthy
        );
    }

    #[test]
    fn connector_health_uses_only_harn_declared_environment_names() {
        let mut connector = duffel_status();
        connector.credential_environment = vec![connectors::CredentialEnvironmentSource {
            secret: "duffel/test-access-token".to_string(),
            environment_names: vec!["DUFFEL_TEST_KEY".to_string()],
        }];
        let report = connectors::ConnectStatusReport {
            schema_version: 1,
            manifest: None,
            connectors: vec![connector],
        };

        let ready = ready_declared_environment_accounts(&report, |name| name == "DUFFEL_TEST_KEY");
        assert_eq!(
            ready,
            BTreeSet::from(["duffel/test-access-token".to_string()])
        );
        assert!(
            ready_declared_environment_accounts(&report, |name| name == "UNDECLARED_KEY")
                .is_empty()
        );
    }

    #[test]
    fn one_secret_api_key_plan_uses_hidden_burin_entry() {
        let plan = connectors::ConnectorSetupPlan {
            connector: "duffel".to_string(),
            service: None,
            installed: true,
            auth_type: Some("api_key".to_string()),
            required_scopes: Vec::new(),
            required_secrets: vec!["duffel/test-access-token".to_string()],
            credential_environment: Vec::new(),
            configuration_environment: Vec::new(),
            launch_command: Vec::new(),
            setup_command: Vec::new(),
            validation_command: Vec::new(),
            recovery: connectors::RecoveryCopy::default(),
            steps: Vec::new(),
        };
        assert_eq!(
            connector_api_key_target(&plan),
            Some("duffel/test-access-token")
        );
    }

    /// Neither store can answer, so neither "connected" nor "finish setup" is
    /// honest.
    #[test]
    fn an_unreadable_burin_store_leaves_a_harn_missing_auth_undecided() {
        let mut report = report_of(duffel_missing_auth_status());

        apply_connector_account_status(&mut report, &readiness(CredentialReadiness::Unavailable));

        assert!(!report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::Unknown
        );
        assert!(report.connectors[0].reason.contains("could not open"));
        assert!(!connectors::render_status(&report).contains("test-access-token"));
    }

    #[test]
    fn credential_presence_does_not_hide_provider_health_failures() {
        let mut connector = duffel_missing_auth_status();
        connector.status = connectors::ConnectorHealth::RevokedCredentials;
        connector.reason = "Provider rejected the saved credential.".to_string();
        let mut report = report_of(connector);

        apply_connector_account_status(&mut report, &readiness(CredentialReadiness::Ready));

        assert!(!report.connectors[0].usable);
        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::RevokedCredentials
        );
        assert_eq!(
            report.connectors[0].reason,
            "Provider rejected the saved credential."
        );
    }

    #[test]
    fn missing_credentials_do_not_hide_a_missing_install() {
        let mut connector = duffel_missing_auth_status();
        connector.installed = false;
        connector.status = connectors::ConnectorHealth::MissingInstall;
        connector.reason = "Install this service first.".to_string();
        let mut report = report_of(connector);

        apply_connector_account_status(&mut report, &BTreeMap::new());

        assert_eq!(
            report.connectors[0].status,
            connectors::ConnectorHealth::MissingInstall
        );
        assert_eq!(report.connectors[0].reason, "Install this service first.");
    }
}
