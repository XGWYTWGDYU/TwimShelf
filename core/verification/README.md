# Pure-rule verification

This crate imports `crdt.rs`, `rules.rs`, `tagmodel.rs` and `offload.rs` directly from the production
source tree. It avoids compiling SQLite, image codecs, networking and the FFI just
to verify pure rules. It does **not** verify those omitted modules or the SQL implementation.

From the repository root, with Cargo/Kani on PATH:

```sh
export CARGO_TARGET_DIR="$(python3 scripts/apply.py where cache)/kani"
cargo kani --manifest-path core/verification/Cargo.toml --lib --default-unwind 12
```

Harness-specific unwind annotations still apply. Keep unwinding assertions enabled:
an insufficient bound is a failed verification, not a proof.

For selected harnesses with the existing process-tree memory/time guard:

```sh
scripts/kani_guard.sh channel_nonces_never_wrap_or_repeat missing_range_exact
```

The corresponding implementation checks are in `core/tests/model_fidelity.rs`,
`core/tests/model_based.rs`, `core/tests/ai_queue.rs`, `core/tests/sync_safety.rs`,
and the encrypted channel tests in `core/src/sync.rs`. Passing bounded rules and
randomized tests does not establish end-to-end crash safety or distributed liveness.

## Offloading originals (`offload.rs`)

Kani harnesses in `core/src/offload.rs` (`mod proofs`): the residency state machine, honest
`Have` answers, confirmation validity (current role epoch, current recycle-bin incarnation,
seen within 10 days), the copies rule (two distinct full apps or one server), the removal
conditions, restore only where the original is, crash reconciliation, and the space policy's
choice (small stand-in ranges; `core/tests/model_fidelity.rs` checks real types and sizes).

`tests/offload_explore.rs` explores every reachable state of 2–3 devices and one media through
the production rules: role switches, `Have` answers in flight or lost, removals split at the
crash point, crashes, fetches, the recycle bin and its sync, and expiring confirmations. No disk
is lost in it (a lost disk is outside what is proven; `k = 2` is a margin for it). It checks that no live media loses its last original, that full devices never offload,
that residency matches the disk, and that an offloaded live media can always be fetched. Each
`*_is_caught` test weakens one rule and must find a violation, so the explorer is shown able to
fail. Run it optimized:

```sh
export CARGO_TARGET_DIR="$(python3 scripts/apply.py where cache)/verification-target"
cargo test --release --manifest-path core/verification/Cargo.toml --test offload_explore -- --nocapture
```

It is bounded (role switches per device, recycle-bin actions, answers in flight; see `BOUNDS`)
and models the protocol, not the store or the session code: those are covered by the
property-based and simulation tests of plan stages B and C.
