//! Diagnostics switches, read once from the environment (calls are hot: no lookups per call).
//!   VFMG_DEBUG  rejected messages and context loss
//!   VFMG_TRACE  every forwarded call
//!   VFMG_STATS  call statistics and frame rate every 5 s (crate::v1::Stats)
//! SPDX-License-Identifier: MIT

use std::sync::OnceLock;

fn flag(cell: &'static OnceLock<bool>, name: &str) -> bool {
    *cell.get_or_init(|| std::env::var_os(name).is_some_and(|v| !v.is_empty()))
}

pub fn debug() -> bool {
    static F: OnceLock<bool> = OnceLock::new();
    flag(&F, "VFMG_DEBUG")
}
pub fn trace() -> bool {
    static F: OnceLock<bool> = OnceLock::new();
    flag(&F, "VFMG_TRACE")
}
pub fn stats() -> bool {
    static F: OnceLock<bool> = OnceLock::new();
    flag(&F, "VFMG_STATS")
}
