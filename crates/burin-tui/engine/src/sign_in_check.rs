//! Asks a model provider whether it accepts a key, for `/doctor`.
//!
//! Harn owns the request. Its message and metadata can quote the provider's
//! reply, which can quote the key, so only the reason and status leave here.

use burin_tui_util::provider_env::dotenv_value_for_names;
use harn_vm::llm::{run_provider_healthcheck_with_options, ProviderHealthcheckOptions};

/// A key no provider issued. Some providers list models for anyone, so a
/// success means something only when this key is refused.
const MADE_UP_KEY: &str = "burin-doctor-made-up-key";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignInCheck {
    /// The provider accepts this key and refuses a made-up one.
    Accepted,
    /// The provider answers, which says nothing about the key.
    Answers,
    Refused {
        status: u64,
    },
    Unexpected {
        status: u64,
    },
    Unreachable,
    /// Harn has no request that tests this provider from here.
    NotCheckable,
}

/// Whether calls to this provider run on this computer. A local provider can be
/// pointed at another machine, so the address decides too.
pub fn provider_runs_here(provider: &str) -> bool {
    harn_vm::llm_config::provider_config(provider).is_some_and(|definition| {
        definition.local_runtime.is_some()
            && url::Url::parse(&harn_vm::llm_config::resolve_base_url(&definition)).is_ok_and(
                |address| match address.host() {
                    Some(url::Host::Domain(name)) => name == "localhost",
                    Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                    Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                    None => false,
                },
            )
    })
}

/// Blocks for up to two requests of five seconds each.
pub fn check_sign_in(project_root: &str, provider: &str, api_key: Option<&str>) -> SignInCheck {
    let Some(definition) = harn_vm::llm_config::provider_config(provider) else {
        return SignInCheck::NotCheckable;
    };
    // Only the launched engine reads an address from a `.env` file. Without
    // this the key would be tested at the provider's default address instead.
    let address = definition.base_url_env.into_iter().collect::<Vec<_>>();
    if address.iter().all(|name| std::env::var_os(name).is_none())
        && dotenv_value_for_names(project_root, &address).is_some()
    {
        return SignInCheck::NotCheckable;
    }
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return SignInCheck::NotCheckable;
    };
    let ask = |key: Option<&str>| {
        let options = ProviderHealthcheckOptions {
            api_key: key.map(str::to_string),
            client: None,
        };
        let result = runtime.block_on(run_provider_healthcheck_with_options(provider, options));
        let status = result
            .metadata
            .get("status")
            .and_then(|value| value.as_u64());
        match (
            status,
            result
                .metadata
                .get("reason")
                .and_then(|value| value.as_str()),
        ) {
            (Some(_), _) if result.valid => SignInCheck::Answers,
            (Some(status @ (401 | 403)), _) => SignInCheck::Refused { status },
            (Some(status), _) => SignInCheck::Unexpected { status },
            (None, Some("request_failed")) => SignInCheck::Unreachable,
            (None, _) => SignInCheck::NotCheckable,
        }
    };
    match ask(api_key) {
        SignInCheck::Answers if api_key.is_some() => match ask(Some(MADE_UP_KEY)) {
            SignInCheck::Refused { .. } | SignInCheck::Unexpected { status: 400 } => {
                SignInCheck::Accepted
            }
            _ => SignInCheck::Answers,
        },
        result => result,
    }
}
