//! Which files the run's path rules keep out of text that Burin gathers by itself.

use std::fmt;
use std::sync::Arc;

type Check = Arc<dyn Fn(&str) -> bool + Send + Sync>;

/// Answers for one project path at a time. Harn judges the rules, and this crate
/// doesn't link it, so the host hands the answer in. The default protects nothing.
#[derive(Clone, Default)]
pub struct ProtectedPaths(Option<Check>);

impl ProtectedPaths {
    pub fn new(protects: impl Fn(&str) -> bool + Send + Sync + 'static) -> Self {
        Self(Some(Arc::new(protects)))
    }

    #[must_use]
    pub fn protects(&self, path: &str) -> bool {
        self.0.as_ref().is_some_and(|check| check(path))
    }
}

impl fmt::Debug for ProtectedPaths {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("ProtectedPaths")
    }
}

impl PartialEq for ProtectedPaths {
    fn eq(&self, other: &Self) -> bool {
        match (&self.0, &other.0) {
            (None, None) => true,
            (Some(own), Some(other)) => Arc::ptr_eq(own, other),
            _ => false,
        }
    }
}

impl Eq for ProtectedPaths {}
