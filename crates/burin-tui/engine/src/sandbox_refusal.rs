//! Why this host refused the sandbox, as a typed cause a person can act on.
//!
//! Harn owns the mechanism fact and states it as typed fields
//! (`harn.process.sandbox_mechanism_unavailable.v1`). Burin reads those fields,
//! not Harn's sentence, and owns the remedy, because only Burin knows which
//! controls its user has.

use serde::Serialize;

/// The prerequisite this host failed when it refused the sandbox.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SandboxRefusalCause {
    /// macOS System Integrity Protection allows unrestricted DTrace (always
    /// so with SIP off), which would let confined commands read Burin's
    /// launch environment.
    SystemIntegrityProtectionOff,
    /// A development kernel skips the same environment protection.
    DevelopmentKernel,
    /// The kernel's integrity configuration could not be read.
    KernelConfigurationUnreadable,
    /// The OS sandbox mechanism itself is missing.
    MechanismMissing,
    /// This platform has no OS sandbox (Windows).
    NoOsSandbox,
    /// The mechanism is present but cannot hold every limit the run asks for.
    PolicyNotHeld,
    /// Harn refused without a typed mechanism cause.
    Unclassified,
}

impl SandboxRefusalCause {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::SystemIntegrityProtectionOff => "system_integrity_protection_off",
            Self::DevelopmentKernel => "development_kernel",
            Self::KernelConfigurationUnreadable => "kernel_configuration_unreadable",
            Self::MechanismMissing => "mechanism_missing",
            Self::NoOsSandbox => "no_os_sandbox",
            Self::PolicyNotHeld => "policy_not_held",
            Self::Unclassified => "unclassified",
        }
    }

    /// Classify Harn's serialized mechanism refusal. Unknown values, including
    /// ones a newer Harn adds, read as `Unclassified` rather than a guess.
    pub fn from_mechanism_refusal(refusal: &serde_json::Value) -> Self {
        let field = |name: &str| refusal.get(name).and_then(serde_json::Value::as_str);
        if field("mechanism") == Some("none") {
            return Self::NoOsSandbox;
        }
        match field("availability") {
            Some("host_protection_unavailable") => match field("host_protection_gap") {
                Some("unrestricted_dtrace") => Self::SystemIntegrityProtectionOff,
                Some("development_kernel") => Self::DevelopmentKernel,
                Some("kernel_configuration_unreadable") => Self::KernelConfigurationUnreadable,
                _ => Self::Unclassified,
            },
            Some("absent_on_host") => Self::MechanismMissing,
            Some("does_not_confine") => Self::PolicyNotHeld,
            _ => Self::Unclassified,
        }
    }

    /// Classify a Harn spawn-preparation error.
    pub fn from_vm_error(error: &harn_vm::VmError) -> Self {
        error
            .sandbox_mechanism_unavailable()
            .and_then(|refusal| serde_json::to_value(refusal).ok())
            .map_or(Self::Unclassified, |value| {
                Self::from_mechanism_refusal(&value)
            })
    }

    /// What failed and how to keep the sandbox, in product words. `None` when
    /// Harn's own reason is all Burin knows.
    pub fn explanation(self) -> Option<&'static str> {
        match self {
            Self::SystemIntegrityProtectionOff => Some(
                "System Integrity Protection is turned off on this Mac. With it off, macOS lets \
                 the agent's commands read the environment Burin started with, which can hold \
                 provider keys, so Burin will not run them in its sandbox. To keep the sandbox, \
                 turn System Integrity Protection back on from macOS Recovery with \
                 `csrutil enable`.",
            ),
            Self::DevelopmentKernel => Some(
                "This Mac runs a development kernel, which lets the agent's commands read the \
                 environment Burin started with, so Burin will not run them in its sandbox. To \
                 keep the sandbox, boot a release kernel.",
            ),
            Self::KernelConfigurationUnreadable => Some(
                "Burin could not read this Mac's System Integrity Protection settings, so it \
                 cannot confirm that the agent's commands are kept away from the environment \
                 Burin started with.",
            ),
            Self::MechanismMissing => Some(
                "This machine does not provide the operating-system sandbox Burin runs the \
                 agent's commands in.",
            ),
            Self::NoOsSandbox => Some("This platform has no operating-system sandbox."),
            Self::PolicyNotHeld => {
                Some("This machine's sandbox cannot enforce every limit this run asks for.")
            }
            Self::Unclassified => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refusal(fields: serde_json::Value) -> SandboxRefusalCause {
        SandboxRefusalCause::from_mechanism_refusal(&fields)
    }

    #[test]
    fn each_typed_refusal_names_its_own_cause() {
        let host = |gap: &str| {
            refusal(serde_json::json!({
                "mechanism": "macos_sandbox_exec",
                "availability": "host_protection_unavailable",
                "host_protection_gap": gap,
            }))
        };
        assert_eq!(
            host("unrestricted_dtrace"),
            SandboxRefusalCause::SystemIntegrityProtectionOff
        );
        assert_eq!(
            host("development_kernel"),
            SandboxRefusalCause::DevelopmentKernel
        );
        assert_eq!(
            host("kernel_configuration_unreadable"),
            SandboxRefusalCause::KernelConfigurationUnreadable
        );
        assert_eq!(host("a_future_gap"), SandboxRefusalCause::Unclassified);
        assert_eq!(
            refusal(
                serde_json::json!({"mechanism": "macos_sandbox_exec", "availability": "absent_on_host"})
            ),
            SandboxRefusalCause::MechanismMissing
        );
        assert_eq!(
            refusal(serde_json::json!({"mechanism": "none", "availability": "does_not_confine"})),
            SandboxRefusalCause::NoOsSandbox
        );
        assert_eq!(
            refusal(
                serde_json::json!({"mechanism": "linux_landlock", "availability": "does_not_confine"})
            ),
            SandboxRefusalCause::PolicyNotHeld
        );
    }

    /// The SIP-off refusal must not read like a missing tool, which is what
    /// sent the hosted-runner diagnosis the wrong way (#12040).
    #[test]
    fn sip_off_is_not_reported_as_a_missing_sandbox() {
        let sip = SandboxRefusalCause::SystemIntegrityProtectionOff
            .explanation()
            .unwrap();
        assert!(
            sip.contains("System Integrity Protection is turned off"),
            "{sip}"
        );
        assert!(sip.contains("csrutil enable"), "{sip}");
        assert_ne!(
            Some(sip),
            SandboxRefusalCause::MechanismMissing.explanation()
        );
    }

    #[test]
    fn an_untyped_spawn_error_is_unclassified() {
        let error = harn_vm::VmError::Runtime("spawn failed".to_string());
        assert_eq!(
            SandboxRefusalCause::from_vm_error(&error),
            SandboxRefusalCause::Unclassified
        );
    }
}
