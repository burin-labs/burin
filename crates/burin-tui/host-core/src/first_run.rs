//! The first-run setup contract the terminal app and the IDE both ask.
//!
//! One rule decides when Burin asks anything on first run, and one card says
//! it: whether to trust the folder, and, only when a hosted model is actually
//! reachable and no choice is saved, where model requests may run. Each host
//! supplies the facts it owns (its trust ledger read, its account session, its
//! credential store); the decision, the copy, the order and the default live
//! here so the two surfaces cannot drift.

use serde::{Deserialize, Serialize};

use harn_provider_catalog::{CatalogProvider, ProviderClassification};

/// Where a suggested hosted model sends this conversation's prompts. The full
/// provider list belongs in privacy settings, not beside the suggestion.
pub fn suggested_model_disclosure(provider: &str) -> String {
    format!("Prompts go to {}.", provider)
}

/// Appended to the suggestion's disclosure when automatic routing can reach
/// other configured hosted providers.
pub const AUTOMATIC_ROUTING_DISCLOSURE: &str = "Automatic may use other providers you set up.";

/// The suggestion's whole disclosure as the terminal app shows it.
pub fn suggested_model_disclosure_line(provider: &str, has_other_providers: bool) -> String {
    let destination = suggested_model_disclosure(provider);
    if has_other_providers {
        format!("{destination} {AUTOMATIC_ROUTING_DISCLOSURE}")
    } else {
        destination
    }
}

/// A newly configured provider may receive requests under the saved ceiling.
pub fn added_hosted_provider_notice(names: &[String]) -> String {
    format!("Your prompts may now go to {}.", names.join(", "))
}

/// Providers configured after the most recent hosted-inference disclosure.
/// No recorded notice means the currently configured providers are new.
pub fn undisclosed_hosted_providers(
    disclosed: Option<&[String]>,
    configured: &[String],
) -> Vec<String> {
    let disclosed = disclosed.unwrap_or(&[]);
    let mut missing: Vec<_> = configured
        .iter()
        .map(|provider| provider.trim().to_ascii_lowercase())
        .filter(|provider| !provider.is_empty())
        .filter(|provider| {
            !disclosed
                .iter()
                .any(|known| known.trim().eq_ignore_ascii_case(provider))
        })
        .collect();
    missing.sort();
    missing.dedup();
    missing
}

/// Where model requests may run. Persisted as the `privacy.inferenceReach`
/// leaf of `~/.burin/config.json`, which both hosts read and write.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum InferenceReach {
    #[default]
    LocalOnly,
    HostedOpenWeight,
    AnyHosted,
}

impl InferenceReach {
    pub const ALL: [Self; 3] = [Self::LocalOnly, Self::HostedOpenWeight, Self::AnyHosted];

    pub fn label(self) -> &'static str {
        match self {
            Self::LocalOnly => "This device only",
            Self::HostedOpenWeight => "Some online AI (advanced)",
            Self::AnyHosted => "Allow online AI",
        }
    }

    fn option_id(self) -> &'static str {
        match self {
            Self::LocalOnly => "local_only",
            Self::HostedOpenWeight => "hosted_open_weight",
            Self::AnyHosted => "any_hosted",
        }
    }
}

pub const INFERENCE_DISCLOSURE: &str =
    "Online AI receives your question and any files included with it.";

/// What a host knows at the moment a folder opens.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FirstRunFacts {
    /// The folder has no recorded trust decision and is read-only.
    pub trust_pending: bool,
    /// Some hosted provider has a credential under the host's precedence order.
    pub hosted_credential: bool,
    /// A destination is already saved, so it is never asked again.
    pub destination_saved: bool,
}

impl FirstRunFacts {
    /// Ask where requests run only when a hosted route exists and nothing is
    /// saved. With no hosted route there is nothing to consent to: requests
    /// stay on the device.
    pub fn destination_pending(self) -> bool {
        self.hosted_credential && !self.destination_saved
    }
}

/// The credential names that make one hosted provider usable: its key names
/// and any platform credential-chain names (Bedrock's AWS variables), each
/// once. Each host checks presence under its own precedence order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostedCredentialSet {
    pub provider: String,
    pub names: Vec<String>,
}

/// The hosted providers a credential could unlock. Local providers never count:
/// they keep requests on the device, so they are not a hosted route.
pub fn hosted_credential_sets<'a>(
    providers: impl IntoIterator<Item = &'a CatalogProvider>,
) -> Vec<HostedCredentialSet> {
    providers
        .into_iter()
        .filter(|provider| matches!(provider.classification, ProviderClassification::Hosted))
        .filter_map(|provider| {
            let mut names: Vec<String> = Vec::new();
            for name in provider
                .auth
                .env
                .iter()
                .chain(&provider.auth.credential_env)
            {
                if !name.trim().is_empty() && !names.contains(name) {
                    names.push(name.clone());
                }
            }
            (!names.is_empty()).then(|| HostedCredentialSet {
                provider: provider.id.clone(),
                names,
            })
        })
        .collect()
}

/// One answer on the card. `trust` records trust for the exact folder;
/// `destination`, when present, is saved as the privacy destination.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FirstRunOption {
    pub id: String,
    pub label: String,
    pub trust: bool,
    pub destination: Option<InferenceReach>,
}

/// The card to show. `default_index` trusts the folder, because the person
/// just chose to open it, and keeps model requests on this device until they
/// pick a destination: Enter never sends a request anywhere new. Dismissing the
/// card still records nothing, and a folder left read-only is asked again,
/// inline, the first time an agent needs to change it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FirstRunCard {
    pub title: String,
    pub question: String,
    pub detail: String,
    pub options: Vec<FirstRunOption>,
    pub default_index: u32,
}

const TRUST_EXPLANATION: &str = "An untrusted folder stays read-only: writes, commands, network \
access, desktop control and the folder's own hooks, extensions and settings under .burin/ stay off \
until you trust it. Trust is recorded for this exact path.";
const CHANGE_BOTH_LATER: &str = "You can change both later.";
const CHANGE_LATER: &str = "You can change this later.";

/// The first-run card for these facts, or `None` when nothing is pending.
pub fn first_run_card(facts: FirstRunFacts) -> Option<FirstRunCard> {
    let destination_pending = facts.destination_pending();
    if !facts.trust_pending && !destination_pending {
        return None;
    }
    let mut options = Vec::new();
    if destination_pending {
        let reaches = [
            InferenceReach::HostedOpenWeight,
            InferenceReach::AnyHosted,
            InferenceReach::LocalOnly,
        ];
        for reach in reaches {
            let (id, label) = if facts.trust_pending {
                (
                    format!("first_run:trust:{}", reach.option_id()),
                    format!("Trust this folder, {}", reach.label()),
                )
            } else {
                (
                    format!("first_run:keep:{}", reach.option_id()),
                    reach.label().to_string(),
                )
            };
            options.push(FirstRunOption {
                id,
                label,
                trust: facts.trust_pending,
                destination: Some(reach),
            });
        }
        if facts.trust_pending {
            // Read-only offers only the device: the restrictive row, not a grid.
            options.push(FirstRunOption {
                id: format!("first_run:keep:{}", InferenceReach::LocalOnly.option_id()),
                label: format!("Stay read-only, {}", InferenceReach::LocalOnly.label()),
                trust: false,
                destination: Some(InferenceReach::LocalOnly),
            });
        }
    } else {
        options.push(FirstRunOption {
            id: "workspace_trust_grant".to_string(),
            label: "Trust this folder".to_string(),
            trust: true,
            destination: None,
        });
        options.push(FirstRunOption {
            id: "workspace_trust_decline".to_string(),
            label: "Stay read-only".to_string(),
            trust: false,
            destination: None,
        });
    }
    let mut detail = Vec::new();
    if destination_pending {
        detail.push(format!(
            "{INFERENCE_DISCLOSURE} Until you choose, requests stay on this device."
        ));
    }
    if facts.trust_pending {
        detail.push(TRUST_EXPLANATION.to_string());
    }
    let both = destination_pending && facts.trust_pending;
    detail.push(
        if both {
            CHANGE_BOTH_LATER
        } else {
            CHANGE_LATER
        }
        .to_string(),
    );
    let (title, question) = if destination_pending {
        ("Set up Burin", "Where should model requests run?")
    } else {
        ("Workspace trust", "Trust the authors of this folder?")
    };
    let default_index = options
        .iter()
        .position(|o| o.trust && o.destination.is_none_or(|d| d == InferenceReach::LocalOnly))
        .or_else(|| {
            options
                .iter()
                .position(|o| o.destination == Some(InferenceReach::LocalOnly))
        })
        .unwrap_or(options.len() - 1) as u32;
    Some(FirstRunCard {
        title: title.to_string(),
        question: question.to_string(),
        detail: detail.join("\n\n"),
        options,
        default_index,
    })
}

/// What an option id answers. Unknown ids, and a dismissed card, are the most
/// restrictive answer: read-only, and no destination saved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FirstRunAnswer {
    pub trust: bool,
    pub destination: Option<InferenceReach>,
}

pub fn first_run_answer(option_id: &str) -> FirstRunAnswer {
    if option_id == "workspace_trust_grant" {
        return FirstRunAnswer {
            trust: true,
            destination: None,
        };
    }
    let mut parts = option_id.split(':');
    let (Some("first_run"), Some(trust), Some(reach), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return FirstRunAnswer::default();
    };
    let Some(destination) = InferenceReach::ALL
        .into_iter()
        .find(|r| r.option_id() == reach)
    else {
        return FirstRunAnswer::default();
    };
    FirstRunAnswer {
        trust: trust == "trust",
        destination: Some(destination),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disclosure_detects_new_hosted_providers_without_reasking_for_known_ones() {
        let known = vec!["OpenAI".to_string()];
        let configured = vec![
            "openai".to_string(),
            "anthropic".to_string(),
            "Anthropic".to_string(),
        ];
        assert_eq!(
            undisclosed_hosted_providers(Some(&known), &configured),
            vec!["anthropic"]
        );
        assert!(undisclosed_hosted_providers(Some(&known), &["openai".into()]).is_empty());
        assert_eq!(
            undisclosed_hosted_providers(None, &configured),
            vec!["anthropic", "openai"]
        );
    }

    /// The rule both hosts share: no hosted route, nothing to consent to; a
    /// saved destination is never asked again; the default trusts the folder
    /// the person opened but never widens where model requests go.
    #[test]
    fn the_card_asks_only_what_is_pending_and_defaults_to_trusting_the_folder() {
        let none = FirstRunFacts::default();
        assert!(first_run_card(none).is_none());

        let trust_only = first_run_card(FirstRunFacts {
            trust_pending: true,
            ..none
        })
        .unwrap();
        assert_eq!(trust_only.title, "Workspace trust");
        assert_eq!(trust_only.options.len(), 2);
        assert!(trust_only.options[trust_only.default_index as usize].trust);

        let card = first_run_card(FirstRunFacts {
            trust_pending: true,
            hosted_credential: true,
            ..none
        })
        .unwrap();
        assert_eq!(card.title, "Set up Burin");
        assert_eq!(card.options.len(), 4);
        let default = &card.options[card.default_index as usize];
        assert!(default.trust);
        assert_eq!(default.destination, Some(InferenceReach::LocalOnly));

        let trusted = first_run_card(FirstRunFacts {
            hosted_credential: true,
            ..none
        })
        .unwrap();
        assert_eq!(trusted.options.len(), 3);
        assert!(trusted.options.iter().all(|o| !o.trust));
        assert_eq!(
            trusted.options[trusted.default_index as usize].destination,
            Some(InferenceReach::LocalOnly)
        );

        for option in first_run_card(FirstRunFacts {
            trust_pending: true,
            hosted_credential: true,
            ..none
        })
        .unwrap()
        .options
        {
            let answer = first_run_answer(&option.id);
            assert_eq!(
                (answer.trust, answer.destination),
                (option.trust, option.destination)
            );
        }
        assert_eq!(
            first_run_answer("first_run:trust:bogus"),
            FirstRunAnswer::default()
        );

        let saved = FirstRunFacts {
            trust_pending: true,
            hosted_credential: true,
            destination_saved: true,
        };
        assert_eq!(first_run_card(saved).unwrap().title, "Workspace trust");
    }
}
