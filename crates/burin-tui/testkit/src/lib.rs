//! Burin's compatibility name for Harn's reusable terminal test engine.
//!
//! The PTY lifecycle, typed input, VT parsing, resize handling, revision-fenced
//! idle waits, and child cleanup are owned by [`harn_terminal`]. Keeping this
//! crate as a re-export lets Burin tests depend on a stable local package name
//! without maintaining a second terminal implementation.

pub use harn_terminal::*;
