# Checking the rules that protect the library

Some rules in TwimShelf must never be wrong. For example, a device may delete its own copy of a
photo to save space only if other devices still have it. Ordinary tests try a few cases. The
checks here go through every case within a set limit.

They cover these files in `core/src`:

| File | Its rules decide |
| --- | --- |
| `crdt.rs` | which change wins when two devices sync |
| `tags/rules.rs` | whose a tag is, renamed tags, and what tagging again may remove |
| `rules.rs` | smaller things, such as which changes another device still needs, which file names are safe, and when the bin is emptied |
| `import/rules.rs` | what an import does with each file: new, already here, left in the bin or brought back, what the report counts, and how much a package may unpack to |
| `offload.rs` | when a device may delete its copy of a photo or video, how it gets it back, how much it may receive, and when it may leave a photo it never had on the devices that keep it |

Run the commands below from the root of the repository.

## Prove single rules

This needs [Kani](https://model-checking.github.io/kani/), a tool that proves things about Rust
code.

```bash
CARGO_TARGET_DIR="$(python3 scripts/apply.py where cache)/kani" cargo kani --manifest-path core/verification/Cargo.toml --lib --default-unwind 12
```

To check only some of them, give their names. This also stops a check that takes more than 4 GB of
memory or 10 minutes:

```bash
core/verification/kani_guard.sh channel_nonces_never_wrap_or_repeat missing_range_exact
```

If Kani reports an "unwinding assertion", it did not look far enough. That counts as a failure.

After moving or renaming a rule, run this. It only checks that the proofs still compile, takes a
moment and does not need Kani:

```bash
python3 scripts/checks/proofs.py
```

## Try everything that can happen between devices

This plays through what two or three devices can do with one photo: delete their copy, fetch it
back, get only its preview, put it in the bin, lose a message or crash halfway. After each step it checks that a
photo that is not in the bin still exists somewhere and can be fetched.

```bash
CARGO_TARGET_DIR="$(python3 scripts/apply.py where cache)/verification-target" cargo test --release --manifest-path core/verification/Cargo.toml --test offload_explore -- --nocapture
```

This can take half an hour.

The tests whose names contain `caught` break a rule on purpose, to show that the check would
notice.

## What this does not tell you

Only the rules are checked here, not the database, the network or the files on disk. Those have
ordinary tests in `core/tests`. It also assumes that no device loses its disk.
