//! Per-session spend and token caps projected from product config and explicit
//! process overrides.
//!
//! Split out of the former 2563-line `engine/src/lib.rs`.

use super::*;
use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions, SpendOptOutOwner};
use std::ffi::OsStr;

/// Per-session hard spend ceilings handed to harn's ACP budget policy at
/// engine-spawn time (burin#1480). The client configures the cap here; harn
/// enforces it and emits the usage/budget events the UI renders.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct BudgetConfig {
    /// Hard per-session USD ceiling. Maps to `install_llm_cost_budget`.
    pub max_cost_usd: Option<f64>,
    /// Hard per-session token ceiling (input + output). Maps to
    /// `install_llm_token_budget`.
    pub max_tokens: Option<u64>,
    /// Which setting produced the values above. Carried with them because a
    /// receipt that reports a stop without naming the setting leaves the reader
    /// guessing which of three layers to edit.
    pub source: SpendCeilingSource,
}

impl BudgetConfig {
    /// THE resolver. Every surface (TUI, headless, IDE-adjacent Rust) calls this
    /// and nothing else: the machine-global `agent.spendingLimits` block supplies
    /// the armed defaults, then explicit process overrides win over them.
    ///
    /// Hosts resolve settings outside the Harn sandbox and hand the runtime a
    /// typed policy; pipelines never read `~/.burin` themselves.
    pub fn resolve() -> Result<Self> {
        Self::resolve_from(burin_tui_util::agent_config::load().resolved_spending_limits())
    }

    /// `resolve` with the persisted layer supplied, so tests can drive the
    /// precedence without writing a machine-global config file.
    pub fn resolve_from(
        persisted: burin_tui_util::agent_config::ResolvedSpendingLimits,
    ) -> Result<Self> {
        Self::from_process_env_with_fallback(Self {
            max_cost_usd: persisted.max_cost_usd,
            max_tokens: persisted.max_tokens,
            source: persisted.source,
        })
    }

    /// Resolve explicit process overrides over a persisted product default.
    /// Missing and empty values inherit that default, `off` explicitly clears
    /// it, and malformed values fail startup instead of silently removing a
    /// hard spend stop.
    pub fn from_process_env_with_fallback(fallback: Self) -> Result<Self> {
        let cost_env = std::env::var_os("BURIN_SPEND_LIMIT_USD");
        let tokens_env = std::env::var_os("BURIN_SPEND_LIMIT_TOKENS");
        // An environment variable that is present and not blank DECIDED THIS
        // RUN'S REQUEST, including when it says `off`. It did not decide the
        // ceiling: `persisted_ceiling_from` drops the process layer on purpose,
        // which is what keeps the ceiling from being derived from the request.
        //
        // So `off` here is not interchangeable with `enabled: false` in the
        // config. In the config it moves both layers and the run is unbounded.
        // Here it moves only the request, so a machine whose configuration
        // states a ceiling still refuses the run -- correctly, because `off`
        // asks for more than the operator wrote down, and the environment can
        // lower a request but never raise what the machine allows.
        let cost_env_decided = decides(cost_env.as_deref());
        let tokens_env_decided = decides(tokens_env.as_deref());
        let max_cost_usd = resolve_process_override(
            "BURIN_SPEND_LIMIT_USD",
            cost_env.as_deref(),
            fallback.max_cost_usd,
            parse_positive_f64,
            "a finite positive USD amount or `off`",
        )?;
        let max_tokens = resolve_process_override(
            "BURIN_SPEND_LIMIT_TOKENS",
            tokens_env.as_deref(),
            fallback.max_tokens,
            parse_positive_u64,
            "a positive integer token count or `off`",
        )?;
        // WHICH variable decided, not just that one did: a receipt naming the
        // USD variable for a token-only run points the operator at a setting
        // that is not in force.
        let decided = SpendDimensions::from_decided(cost_env_decided, tokens_env_decided);
        let source = match decided {
            Some(variables) => {
                if max_cost_usd.is_none() && max_tokens.is_none() {
                    SpendCeilingSource::OptedOut(SpendOptOutOwner::ProcessEnvironment(variables))
                } else {
                    SpendCeilingSource::ProcessEnvironment(variables)
                }
            }
            None => fallback.source,
        };
        Ok(Self {
            max_cost_usd,
            max_tokens,
            source,
        })
    }

    /// Apply `--max-spend-usd`, the run's own USD request. It replaces the
    /// cost dimension resolved from the environment and config and keeps the
    /// token dimension. Like `BURIN_SPEND_LIMIT_USD` it is a request: a stated
    /// ceiling above it still bounds it, so it can lower spend, never raise it.
    pub fn with_command_line_cost(self, max_spend_usd: Option<f64>) -> Self {
        match max_spend_usd {
            Some(cap) => Self {
                max_cost_usd: Some(cap),
                source: SpendCeilingSource::CommandLine,
                ..self
            },
            None => self,
        }
    }

    /// The standing ceiling: what the machine's PERSISTED configuration allows,
    /// with process overrides deliberately not applied.
    ///
    /// The companion to [`BudgetConfig::resolve`], which answers a different
    /// question. `resolve` says what THIS run asked to spend; this says what the
    /// operator standing behind the machine permits it to. bc#8537: while those
    /// were one value, Burin handed Harn the same number as both the plan's
    /// budget and the host's authority ceiling, and `exceeds` compared a value
    /// to itself, so the up-front refusal could not fire for any input.
    ///
    /// `BURIN_SPEND_LIMIT_USD` is therefore a request, not an override of the
    /// ceiling: it can lower what a run asks for and cannot raise what the
    /// machine allows. An operator who wants a higher ceiling edits the setting
    /// that states it.
    ///
    /// This reads the config file a second time, after the read that produced
    /// the run's request, so an edit landing between the two is resolved with
    /// one value from each. That window is accepted rather than closed: both
    /// reads go through the same loader, and the property that matters is not
    /// that the two agree on a timestamp but that the ceiling is never DERIVED
    /// from the request, which `persisted_ceiling_from` guarantees by dropping
    /// the process layer entirely.
    pub fn persisted_ceiling() -> Self {
        Self::persisted_ceiling_from(
            burin_tui_util::agent_config::load().resolved_spending_limits(),
        )
    }

    /// `persisted_ceiling` with the persisted layer supplied, so a test can
    /// drive it without writing a machine-global config file.
    pub fn persisted_ceiling_from(
        persisted: burin_tui_util::agent_config::ResolvedSpendingLimits,
    ) -> Self {
        Self {
            max_cost_usd: persisted.max_cost_usd,
            max_tokens: persisted.max_tokens,
            source: persisted.source,
        }
    }

    /// The ceiling this run must actually fit inside, given what it asked for.
    ///
    /// An operator-stated ceiling bounds the request: that is the whole point of
    /// writing one down, and asking for more is refused up front rather than
    /// discovered by hitting it.
    ///
    /// A ceiling nobody stated does not. The product default exists so an
    /// unattended run is never unbounded, not to overrule an operator who names
    /// a figure for this run; the default is still what gets installed and still
    /// stops the run, but it is not an allowance anyone set. Treating it as one
    /// refused every caller that had always passed `BURIN_SPEND_LIMIT_USD`,
    /// including this repository's own review workflow, which asks for $1.50 on
    /// a runner with no config file at all.
    pub fn ceiling_for(self, requested: Self) -> Self {
        match self.source {
            SpendCeilingSource::ProductDefault => requested,
            _ => self,
        }
    }

    /// True when neither dimension is capped.
    ///
    /// Says nothing about WHY. Read [`BudgetConfig::source`] before treating an
    /// uncapped run as authorized: only an explicit opt-out is.
    pub fn is_unset(&self) -> bool {
        self.max_cost_usd.is_none() && self.max_tokens.is_none()
    }

    /// The operator asked for no ceiling, so an unbounded run is authorized.
    pub fn is_opted_out(&self) -> bool {
        self.source.is_opted_out()
    }

    pub(crate) fn into_budget_spec(self) -> Option<BudgetSpec> {
        if self.is_unset() {
            return None;
        }
        Some(BudgetSpec {
            llm_cost_usd: self.max_cost_usd,
            llm_tokens: self.max_tokens,
            ..BudgetSpec::default()
        })
    }
}

/// Whether an environment variable is present and non-blank, and therefore
/// decided the ceiling rather than deferring to the persisted layer.
fn decides(raw: Option<&OsStr>) -> bool {
    raw.and_then(OsStr::to_str)
        .is_some_and(|value| !value.trim().is_empty())
}

/// The spend ceiling in force, as `burin.spend_ceiling.v1`.
///
/// The companion to `sandbox_policy_report`, and it exists for the same reason:
/// a run that stopped, or one that could have and did not, is unreadable
/// without the policy it was measured against. bc#8376 asked for the stop to
/// name the setting and the priced value it compared, and the value alone
/// answers neither. `$1.00` does not say whether the machine has a config file,
/// an environment override, or nothing at all, and those need different edits.
///
/// `armed: false` is always accompanied by a `source` that says why. The only
/// value that authorizes it is `opted_out`; anything else reaching this state
/// is a defect, because a run with no ceiling and no opt-out should not have
/// been prepared.
pub fn spend_ceiling_report(budget: &BudgetConfig) -> serde_json::Value {
    serde_json::json!({
        "schema": "burin.spend_ceiling.v1",
        "armed": !budget.is_unset(),
        "max_cost_usd": budget.max_cost_usd,
        "max_tokens": budget.max_tokens,
        // The name a person edits, not the internal variant. A receipt that
        // says `UserConfig` has told the reader nothing they can act on.
        "source": budget.source.setting_name(),
        // Whether the absence of a ceiling was chosen. The two absences are the
        // whole point of this record.
        "opted_out": budget.is_opted_out(),
    })
}

fn resolve_process_override<T>(
    name: &str,
    raw: Option<&OsStr>,
    fallback: Option<T>,
    parse: fn(&str) -> Option<T>,
    expected: &str,
) -> Result<Option<T>> {
    let Some(raw) = raw else {
        return Ok(fallback);
    };
    let value = raw
        .to_str()
        .ok_or_else(|| anyhow!("{name} must be {expected}"))?
        .trim();
    if value.is_empty() {
        return Ok(fallback);
    }
    if value.eq_ignore_ascii_case("off") {
        return Ok(None);
    }
    parse(value)
        .map(Some)
        .ok_or_else(|| anyhow!("{name} must be {expected}"))
}

pub fn parse_positive_f64(raw: &str) -> Option<f64> {
    let parsed = raw.trim().parse::<f64>().ok()?;
    if parsed.is_finite() && parsed > 0.0 {
        Some(parsed)
    } else {
        None
    }
}

pub(crate) fn parse_positive_u64(raw: &str) -> Option<u64> {
    let parsed = raw.trim().parse::<u64>().ok()?;
    if parsed > 0 {
        Some(parsed)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn positive_budget_parsers_reject_missing_or_invalid_caps() {
        assert_eq!(parse_positive_f64("1.25"), Some(1.25));
        assert_eq!(parse_positive_f64(" 0.50 "), Some(0.5));
        assert_eq!(parse_positive_f64("0"), None);
        assert_eq!(parse_positive_f64("-1"), None);
        assert_eq!(parse_positive_f64("nan"), None);
        assert_eq!(parse_positive_f64("not-money"), None);
        assert_eq!(parse_positive_u64("50000"), Some(50000));
        assert_eq!(parse_positive_u64("0"), None);
        assert_eq!(parse_positive_u64("-1"), None);
        assert_eq!(parse_positive_u64("50k"), None);
    }

    #[test]
    fn process_budget_override_inherits_clears_or_rejects_explicitly() {
        let fallback = Some(100.0);
        for (raw, expected) in [
            (None, fallback),
            (Some(OsStr::new("  ")), fallback),
            (Some(OsStr::new("off")), None),
            (Some(OsStr::new("25.50")), Some(25.5)),
        ] {
            assert_eq!(
                resolve_process_override(
                    "BURIN_SPEND_LIMIT_USD",
                    raw,
                    fallback,
                    parse_positive_f64,
                    "a finite positive USD amount or `off`",
                )
                .unwrap(),
                expected
            );
        }
        assert_eq!(
            resolve_process_override(
                "BURIN_SPEND_LIMIT_TOKENS",
                Some(OsStr::new("50000")),
                Some(10_000),
                parse_positive_u64,
                "a positive integer token count or `off`",
            )
            .unwrap(),
            Some(50_000)
        );
        let error = resolve_process_override(
            "BURIN_SPEND_LIMIT_USD",
            Some(OsStr::new("not-money")),
            fallback,
            parse_positive_f64,
            "a finite positive USD amount or `off`",
        )
        .unwrap_err();
        assert!(error.to_string().contains("BURIN_SPEND_LIMIT_USD"));
    }

    /// bc#8376: every surface resolves through `resolve_from`, so the persisted
    /// ceiling must reach the installed spec. Before the fix, headless called
    /// a process-environment-only entry point and dropped the persisted layer
    /// on the floor. That entry point no longer exists.
    #[test]
    fn the_resolver_carries_the_persisted_ceiling_into_the_installed_spec() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::remove_var("BURIN_SPEND_LIMIT_USD");
        std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

        let persisted = burin_tui_util::agent_config::ResolvedSpendingLimits {
            max_cost_usd: Some(2.5),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        let budget = BudgetConfig::resolve_from(persisted).unwrap();
        assert_eq!(budget.max_cost_usd, Some(2.5));
        let spec = budget
            .into_budget_spec()
            .expect("a resolved ceiling must produce a budget spec to install");
        assert_eq!(spec.llm_cost_usd, Some(2.5));
    }

    /// The two spellings of "no ceiling" are not the same statement, and this
    /// pins which is which so the doc above cannot drift back.
    ///
    /// In the config, `enabled: false` moves BOTH layers: the request and the
    /// ceiling are opted out together and the run is unbounded. In the
    /// environment, `off` moves only the request, because the ceiling is
    /// resolved from the persisted layer with the process layer dropped -- which
    /// is the property that keeps the ceiling from being derived from the
    /// request at all (bc#8537). So on a machine whose configuration states a
    /// ceiling, `BURIN_SPEND_LIMIT_USD=off` asks for more than the operator
    /// wrote down and is refused, while on a machine with no stated ceiling it
    /// runs unbounded.
    #[test]
    fn an_environment_opt_out_moves_the_request_and_not_the_stated_ceiling() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::set_var("BURIN_SPEND_LIMIT_USD", "off");
        std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

        let stated = burin_tui_util::agent_config::ResolvedSpendingLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        let request = BudgetConfig::resolve_from(stated).unwrap();
        assert!(
            request.is_opted_out(),
            "`off` in the environment opts THIS RUN out"
        );

        let ceiling = BudgetConfig::persisted_ceiling_from(stated);
        assert_eq!(
            ceiling.max_cost_usd,
            Some(1.0),
            "the stated ceiling is unmoved by the environment"
        );
        assert_eq!(
            ceiling.ceiling_for(request).max_cost_usd,
            Some(1.0),
            "an operator-stated ceiling still bounds a run that asked for none"
        );

        // The other half, and why the paragraph above is a distinction rather
        // than a contradiction: with nothing stated, the same `off` is the only
        // statement there is, so the run really is unbounded.
        let unstated = burin_tui_util::agent_config::ResolvedSpendingLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
            source: SpendCeilingSource::ProductDefault,
        };
        let request = BudgetConfig::resolve_from(unstated).unwrap();
        assert!(BudgetConfig::persisted_ceiling_from(unstated)
            .ceiling_for(request)
            .is_opted_out());
    }

    /// The explicit opt-out must reach the spec as an absence, so nothing is
    /// installed and no surface can report a number that was never in force.
    #[test]
    fn an_opted_out_resolution_installs_no_spec() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::remove_var("BURIN_SPEND_LIMIT_USD");
        std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

        let budget =
            BudgetConfig::resolve_from(burin_tui_util::agent_config::ResolvedSpendingLimits {
                max_cost_usd: None,
                max_tokens: None,
                source: SpendCeilingSource::ProductDefault,
            })
            .unwrap();
        assert!(budget.is_unset());
        assert!(budget.into_budget_spec().is_none());
    }

    /// The receipt must name the variable that actually decided.
    ///
    /// The falsifier: set ONLY `BURIN_SPEND_LIMIT_TOKENS` and read the
    /// `burin.spend_ceiling.v1` source. While the source labelled the layer
    /// rather than the variable, this said `BURIN_SPEND_LIMIT_USD` and sent the
    /// operator to edit a variable that was not set, so the one actionable field
    /// in the receipt was wrong. Asserting the USD name is absent is what makes
    /// this fail on a regression instead of passing on a substring.
    #[test]
    fn a_token_only_process_override_names_the_token_variable() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::remove_var("BURIN_SPEND_LIMIT_USD");
        std::env::set_var("BURIN_SPEND_LIMIT_TOKENS", "5000");

        let budget =
            BudgetConfig::resolve_from(burin_tui_util::agent_config::ResolvedSpendingLimits {
                max_cost_usd: Some(burin_tui_util::agent_config::DEFAULT_MAX_COST_USD),
                max_tokens: None,
                source: SpendCeilingSource::ProductDefault,
            })
            .unwrap();
        assert_eq!(
            budget.source,
            SpendCeilingSource::ProcessEnvironment(SpendDimensions::Tokens)
        );
        let report = spend_ceiling_report(&budget);
        assert_eq!(report["source"], "BURIN_SPEND_LIMIT_TOKENS");
        assert!(
            !report["source"]
                .as_str()
                .expect("the source is a string")
                .contains("BURIN_SPEND_LIMIT_USD"),
            "a token-only override must not point the operator at the USD variable"
        );
    }

    /// Both variables set is a real state, and both names are actionable, so
    /// the receipt lists both rather than picking one.
    #[test]
    fn a_two_dimension_process_override_names_both_variables() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::set_var("BURIN_SPEND_LIMIT_USD", "3.5");
        std::env::set_var("BURIN_SPEND_LIMIT_TOKENS", "5000");

        let budget = BudgetConfig::resolve_from(
            burin_tui_util::agent_config::ResolvedSpendingLimits::default(),
        )
        .unwrap();
        assert_eq!(
            budget.source,
            SpendCeilingSource::ProcessEnvironment(SpendDimensions::Both)
        );
        assert_eq!(
            spend_ceiling_report(&budget)["source"],
            "BURIN_SPEND_LIMIT_USD and BURIN_SPEND_LIMIT_TOKENS"
        );
    }

    /// An opt-out spelled in the environment is edited in the environment. The
    /// receipt must not send that operator to a config file they never touched.
    #[test]
    fn an_environment_opt_out_names_the_variable_not_the_config_file() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::set_var("BURIN_SPEND_LIMIT_USD", "off");
        std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

        let budget = BudgetConfig::resolve_from(
            burin_tui_util::agent_config::ResolvedSpendingLimits::default(),
        )
        .unwrap();
        assert_eq!(
            budget.source,
            SpendCeilingSource::OptedOut(SpendOptOutOwner::ProcessEnvironment(
                SpendDimensions::Cost
            ))
        );
        assert!(budget.is_opted_out());
        let report = spend_ceiling_report(&budget);
        assert_eq!(report["source"], "BURIN_SPEND_LIMIT_USD");
        assert_eq!(report["opted_out"], serde_json::json!(true));
    }

    /// The config spelling of the opt-out still names the config setting, so
    /// the two spellings stay distinguishable in the receipt.
    #[test]
    fn a_config_opt_out_still_names_the_config_setting() {
        let _guard = burin_tui_util::test_env::EnvGuard::new(&[
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        std::env::remove_var("BURIN_SPEND_LIMIT_USD");
        std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

        let budget = BudgetConfig::resolve_from(
            burin_tui_util::agent_config::SpendingLimitsConfig {
                enabled: false,
                max_cost_usd: None,
                max_tokens: None,
            }
            .resolved(),
        )
        .unwrap();
        assert_eq!(
            budget.source,
            SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig)
        );
        assert_eq!(
            spend_ceiling_report(&budget)["source"],
            "agent.spendingLimits.enabled in ~/.burin/config.json"
        );
    }
}
