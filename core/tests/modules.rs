//! Which parts of the core may use which: a module that was taken out of the kernel stays out.
//!
//! `discovery`, `download`, `ai` and `diagnostics` stand on the kernel (the library, its store and
//! rules, the tags, the network clients …) and the kernel knows nothing of them. `ffi`, which hands every
//! part to the apps, may use them all.
use std::path::Path;

/// A module, and the modules outside it that may use it.
const USERS: &[(&str, &[&str])] = &[
    // sync implements what discovery asks for (`discovery::Syncs`)
    ("discovery", &["sync"]),
    // what goes out and what comes in know nothing of each other, only of the format (`pack`)
    ("export", &["share"]),
    ("import", &["activity", "library", "offloader", "share", "download", "extension", "diagnostics"]),
    // the browser extension and the share sheet hand links over; diagnostics names their errors
    ("download", &["activity", "extension", "share", "diagnostics"]),
    // devices pass models on to each other; diagnostics names their errors
    ("ai", &["activity", "sync", "diagnostics", "tagging"]),
    ("tagging", &["activity"]),
    ("activity", &[]),
    // the C interface is on top: whoever needs the open library asks `library` for it
    ("ffi", &[]),
    ("diagnostics", &[]),
];

/// The top-level modules a source file names: `crate::x`, `crate::{x, y::…}`.
fn used(source: &str, top_level: bool) -> Vec<String> {
    // a file's own tests may use anything
    let code = source.split("#[cfg(test)]\nmod ").next().unwrap();
    let code: String = code.lines().map(|l| l.split("//").next().unwrap()).collect::<Vec<_>>().join("\n");
    let ident = |s: &str| s.trim_start().chars().take_while(|c| c.is_alphanumeric() || *c == '_').collect::<String>();
    let mut out = vec![];
    for root in ["crate::", "super::"] {
        if root == "super::" && !top_level { continue; }
        for (i, _) in code.match_indices(root) {
            let rest = &code[i + root.len()..];
            let Some(group) = rest.strip_prefix('{') else { out.push(ident(rest)); continue };
            let (mut depth, mut start) = (0, 0);
            for (j, c) in group.char_indices() {
                match c {
                    '{' => depth += 1,
                    '}' if depth > 0 => depth -= 1,
                    ',' if depth == 0 => { out.push(ident(&group[start..j])); start = j + 1; }
                    '}' => { out.push(ident(&group[start..j])); break; }
                    _ => {}
                }
            }
        }
    }
    out
}

fn sources(dir: &Path, out: &mut Vec<std::path::PathBuf>) {
    for e in std::fs::read_dir(dir).unwrap() {
        let p = e.unwrap().path();
        if p.is_dir() { sources(&p, out) } else if p.extension().is_some_and(|x| x == "rs") { out.push(p) }
    }
}

#[test]
fn modules_are_used_only_by_those_that_may() {
    let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = vec![];
    sources(&src, &mut files);
    let mut wrong = vec![];
    for f in files {
        let rel = f.strip_prefix(&src).unwrap();
        // tests in a file of their own (named `tests` or `…_tests`), like those inside a file
        if rel.file_stem().is_some_and(|n| n == "tests" || n.to_string_lossy().ends_with("_tests")) { continue; }
        let from = rel.iter().next().unwrap().to_string_lossy().trim_end_matches(".rs").to_string();
        if from == "ffi" || from == "lib" { continue; }
        for m in used(&std::fs::read_to_string(&f).unwrap(), rel.components().count() == 1) {
            if let Some((_, users)) = USERS.iter().find(|(n, _)| *n == m) {
                if m != from && !users.contains(&from.as_str()) { wrong.push(format!("{} uses {m}", rel.display())); }
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn every_way_of_naming_a_module_is_seen() {
    assert_eq!(used("use crate::{ai::{self, x}, download};\nfn f() { crate::sync::g(); } // crate::no\n#[cfg(test)]\nmod t { crate::hidden }", true), ["ai", "download", "sync"]);
}
