//! Burin-owned policy and durable receipts for consequential external effects.
//!
//! Harn owns intent fingerprints, exact grants, at-most-once dispatch, and
//! reconciliation. This crate owns the product facts Harn must not invent:
//! user/admin policy, exact approval decisions, and the local audit ledger.
//! Provider payloads and credentials never enter this database.

mod ledger;
mod policy;
mod policy_types;
mod receipt;

use serde::{Deserialize, Serialize};

pub use ledger::*;
pub use policy::*;
pub use policy_types::*;
pub use receipt::*;

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Money {
    pub currency: String,
    pub amount_minor: i64,
}

#[cfg(test)]
mod tests;
