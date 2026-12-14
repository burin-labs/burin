//! Encrypted, product-owned personal facts for governed external actions.
//!
//! The profile is not assistant memory. Public projections expose only field
//! classes. Values leave this module only through explicit export or one
//! validated, purpose-bound disclosure after authorization.

mod model;
mod store;

pub use model::*;
pub use store::*;

#[cfg(test)]
mod tests;
