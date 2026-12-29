//! TwimShelf core: data model, persistence and ingest parsing.
/// Messages for the apps in their language (`tr!`), declared first so every module can use it.
#[macro_use]
pub mod i18n;
pub mod model;
pub mod crdt;
pub mod rules;
pub mod offload;
pub mod residency;
pub mod previews;
pub mod offloader;
pub mod offload_policy;
pub mod oplog;
pub mod sync;
pub mod legacy;
pub mod storage;
pub mod store;
pub mod library;
/// Tags on media: whose they are, their names, and which model proposed them.
pub mod tags;
pub mod search;
pub mod actions;
pub mod runtime;
pub mod net;
pub mod download;
pub mod extension;
pub mod share;
pub mod pack;
pub mod export;
pub mod pet;
pub mod media_size;
pub mod import;
/// Finding the account's devices on the local network; `sync` is what it finds them for.
pub mod discovery;
/// Specification of tagging and sync, checked by tests and Kani proofs.
pub mod ai;
/// The queue that tags the library with it.
pub mod tagging;
/// What of all this runs now, for the apps' progress panel.
pub mod activity;
/// What the core reports about its own work; the module below listens.
pub mod record;
#[cfg(feature = "diagnostics")]
pub mod diagnostics;
pub mod ffi;
pub mod heif;
pub mod thumbs;
pub mod update;
pub mod sealed;
pub mod sealed_file;

/// Test fixtures: a tiny file with a real JPEG signature (imports check content, not extensions).
#[cfg(test)]
pub mod testutil {
    pub fn jpg(b: &[u8]) -> Vec<u8> { let mut v = vec![0xFF, 0xD8, 0xFF, 0xE0]; v.extend_from_slice(b); v }
}
