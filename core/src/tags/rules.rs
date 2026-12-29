//! Pure rules for tags: whose a tag is, tagging again, renames, and how two devices' edits merge.
//! Free of I/O and generic over the label type, so the code the store runs is model-checked by Kani
//! (see `proofs` below). Origin bits: USER = 1, AI = 2; 0 is a removal tombstone.
use crate::crdt::Hlc;

pub const USER: u8 = 1;

pub const AI: u8 = 2;

/// Does a tag with `origin` match a search scope mask (1 = mine, 2 = AI, 3 = both)?
pub fn scope_matches(origin: u8, mask: u8) -> bool { origin & mask & 3 != 0 }

/// New origin of one label after a re-tag. This per-label rule is all `retag_plan` decides;
/// it is heap-free so the model checker covers every input exhaustively.
///  * proposed again → gains the AI bit;
///  * not proposed, `replace_old`, and AI-only (unendorsed) → removed (0);
///  * otherwise unchanged (your own tags and endorsed AI tags are never touched).
pub fn retag_origin(cur: u8, proposed: bool, replace_old: bool) -> u8 {
    if proposed { (cur | AI) & 3 } else if replace_old && cur == AI { 0 } else { cur }
}

/// The change re-tagging makes to one label of one media.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetagChange<L> {
    pub label: L,
    /// New origin for the label, if it changes.
    pub origin: Option<u8>,
    /// Whether `model` should now be recorded as a source of the label.
    pub model_source: Option<bool>,
    /// Remove every model source of this label (it was dropped).
    pub clear_sources: bool,
}

/// Plans a re-tag of one media by `model` that proposed `new_labels`.
///
/// * Every proposed label gets the AI bit and `model` as a source.
/// * With `replace_old`, AI-only labels (origin == AI) that were not proposed again are removed.
/// * Labels carrying the USER bit — the user's own and endorsed AI tags — are never removed
///   and never lose a bit. Without `replace_old`, nothing is removed at all.
pub fn retag_plan<L: Clone + PartialEq>(existing: &[(L, u8)], new_labels: &[L], replace_old: bool) -> Vec<RetagChange<L>> {
    let mut out: Vec<RetagChange<L>> = Vec::new();
    for l in new_labels {
        if out.iter().any(|c| &c.label == l) { continue; }
        let cur = existing.iter().find(|(e, _)| e == l).map_or(0, |(_, o)| *o);
        let next = retag_origin(cur, true, replace_old);
        out.push(RetagChange { label: l.clone(), origin: (next != cur).then_some(next), model_source: Some(true), clear_sources: false });
    }
    for (l, o) in existing {
        if new_labels.contains(l) { continue; }
        let next = retag_origin(*o, false, replace_old);
        if next != *o {
            out.push(RetagChange { label: l.clone(), origin: Some(next), model_source: None, clear_sources: next == 0 });
        }
    }
    out
}

/// Applies a plan to an origin table (used by tests and proofs to state invariants).
pub fn apply_plan<L: Clone + PartialEq>(existing: &[(L, u8)], plan: &[RetagChange<L>]) -> Vec<(L, u8)> {
    let mut v: Vec<(L, u8)> = existing.to_vec();
    for c in plan {
        if let Some(o) = c.origin {
            match v.iter_mut().find(|(l, _)| *l == c.label) { Some(e) => e.1 = o, None => v.push((c.label.clone(), o)) }
        }
    }
    v
}

/// A media counts as "reviewed" once any live tag on it carries the USER bit: a tag you added
/// yourself or an AI tag you endorsed.
pub fn reviewed<L>(tags: &[(L, u8)]) -> bool { tags.iter().any(|(_, o)| o & USER != 0) }

/// Review filter of the feed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Review { #[default] Any, Unreviewed, Reviewed }

pub fn review_matches<L>(tags: &[(L, u8)], r: Review) -> bool {
    match r { Review::Any => true, Review::Unreviewed => !reviewed(tags), Review::Reviewed => reviewed(tags) }
}

/// Resolves a tag through rename rules: `next[i]` is the rule "label i is now called next[i]".
/// Chains are followed to their end. Concurrent renames can form a cycle (A→B on one device,
/// B→A on another); then every member resolves to the smallest label of the cycle, so all
/// devices pick the same name whatever order the rules arrived in. Heap-free and bounded
/// (at most `next.len()` steps per walk) so the model checker covers it exhaustively.
pub fn resolve_alias(start: usize, next: &[Option<usize>]) -> usize {
    let n = next.len();
    let mut cur = start;
    let mut steps = 0;
    while steps < n {
        match next[cur] { None => return cur, Some(x) => { cur = x; steps += 1; } }
    }
    // n steps without reaching an end: `cur` lies on a cycle; return its smallest member.
    let mut m = cur;
    let mut x = next[cur].unwrap_or(cur);
    let mut guard = 0;
    while x != cur && guard < n { if x < m { m = x; } x = next[x].unwrap_or(cur); guard += 1; }
    m
}

/// Rename-rule register: LWW over (clock, target); `None` = no rule (renaming undone).
pub fn merge_alias<V: Ord + Clone>(a: (u64, Option<V>), b: (u64, Option<V>)) -> (u64, Option<V>) { if a >= b { a } else { b } }

// ---------- merging ----------

/// A tag on a media: each origin bit (USER = 1, AI = 2) is its own last-writer-wins register,
/// so a tag added by hand on one device and proposed by AI on another keeps both bits (a single
/// register for both lost one of them). A write changes only the bits in its mask; records of
/// older versions change both bits, which is exactly the old single-register behaviour.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TagBits { pub origin: u8, pub h_user: Hlc, pub h_ai: Hlc }

impl TagBits {
    /// The latest clock of either bit (for ordering by recency).
    pub fn hlc(&self) -> Hlc { self.h_user.max(self.h_ai) }
    /// What a write of `origin` to the bits in `mask` stands for; bits outside the mask are
    /// left at the bottom value (unset at clock 0), which every merge ignores.
    pub fn write(origin: u8, mask: u8, hlc: Hlc) -> TagBits {
        TagBits { origin: origin & mask & 3, h_user: if mask & 1 != 0 { hlc } else { 0 }, h_ai: if mask & 2 != 0 { hlc } else { 0 } }
    }
}

/// One bit: the newer clock wins; on equal clocks "set" wins (so the result never depends on order).
fn merge_bit(a: (bool, Hlc), b: (bool, Hlc)) -> (bool, Hlc) {
    if a.1 != b.1 { if a.1 > b.1 { a } else { b } } else { (a.0 || b.0, a.1) }
}

pub fn merge_bits(a: TagBits, b: TagBits) -> TagBits {
    let u = merge_bit((a.origin & 1 != 0, a.h_user), (b.origin & 1 != 0, b.h_user));
    let i = merge_bit((a.origin & 2 != 0, a.h_ai), (b.origin & 2 != 0, b.h_ai));
    TagBits { origin: (u.0 as u8) | ((i.0 as u8) << 1), h_user: u.1, h_ai: i.1 }
}

/// Origin bit operations (USER = 1, AI = 2).
pub fn add_origin(current: u8, added: u8) -> u8 { (current | added) & 3 }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retag_keeps_user_and_endorsed() {
        let existing = [("墙", AI), ("猫", USER | AI), ("我的", USER), ("天空", AI)];
        let plan = retag_plan(&existing, &["天空", "海"], true);
        let after = apply_plan(&existing, &plan);
        let get = |l: &str| after.iter().find(|(x, _)| *x == l).map(|(_, o)| *o);
        assert_eq!(get("墙"), Some(0), "unendorsed old AI tag removed");
        assert_eq!(get("猫"), Some(3), "endorsed kept");
        assert_eq!(get("我的"), Some(1), "user tag kept");
        assert_eq!(get("天空"), Some(AI));
        assert_eq!(get("海"), Some(AI));
        let keep = apply_plan(&existing, &retag_plan(&existing, &["海"], false));
        assert_eq!(keep.iter().find(|(x, _)| *x == "墙").unwrap().1, AI, "nothing removed without replace");
    }

    #[test]
    fn alias_resolution() {
        // 0→1→2, 3 alone
        assert_eq!(resolve_alias(0, &[Some(1), Some(2), None, None]), 2);
        assert_eq!(resolve_alias(3, &[Some(1), Some(2), None, None]), 3);
        // concurrent opposite renames: 1↔2 → both resolve to 1
        assert_eq!(resolve_alias(2, &[None, Some(2), Some(1), None]), 1);
        assert_eq!(resolve_alias(1, &[None, Some(2), Some(1), None]), 1);
        // a tail into a cycle
        assert_eq!(resolve_alias(0, &[Some(3), None, Some(3), Some(2)]), 2);
    }

}

#[cfg(kani)]
pub(crate) mod proofs {
    use super::*;
    use crate::crdt::{merge_tag, TagReg};

    /// Up to three tag registers with distinct labels from {0..3} and any origin 0…3 (no heap).
    pub(crate) fn any_table() -> [(u8, u8); 3] {
        let t: [(u8, u8); 3] = [(kani::any(), kani::any()), (kani::any(), kani::any()), (kani::any(), kani::any())];
        for (l, o) in t.iter() { kani::assume(*l < 4 && *o <= 3); }
        kani::assume(t[0].0 != t[1].0 && t[0].0 != t[2].0 && t[1].0 != t[2].0);
        t
    }

    #[kani::proof]
    fn retag_rule_never_removes_user_bits() {
        let cur: u8 = kani::any();
        kani::assume(cur <= 3);
        let proposed: bool = kani::any();
        let replace: bool = kani::any();
        let next = retag_origin(cur, proposed, replace);
        assert!(next <= 3);
        // Your own tags and endorsed AI tags keep the USER bit.
        if cur & USER != 0 { assert!(next & USER != 0); }
        // Without replace, origins only grow.
        if !replace { assert!(next & cur == cur); }
        // Proposed labels carry the AI bit.
        if proposed { assert!(next & AI != 0); }
        // Only unendorsed AI-only tags are ever removed, and only with replace.
        if next == 0 && cur != 0 { assert!(cur == AI && replace && !proposed); }
    }

    #[kani::proof]
    fn retag_rule_is_idempotent() {
        let cur: u8 = kani::any();
        kani::assume(cur <= 3);
        let proposed: bool = kani::any();
        let replace: bool = kani::any();
        let once = retag_origin(cur, proposed, replace);
        assert_eq!(retag_origin(once, proposed, replace), once);
    }

    fn any_aliases() -> [Option<usize>; 4] {
        let mut a: [Option<usize>; 4] = [None; 4];
        for i in 0..4 { if kani::any() { let t: usize = kani::any(); kani::assume(t < 4); a[i] = Some(t); } }
        a
    }

    #[kani::proof]
    #[kani::unwind(10)]
    fn renames_resolve_consistently() {
        let next = any_aliases();
        let s: usize = kani::any();
        kani::assume(s < 4);
        let r = resolve_alias(s, &next);
        assert!(r < 4);
        // the result is final: resolving it again gives itself
        assert_eq!(resolve_alias(r, &next), r);
        // a rule never splits a tag: a label and its rename target resolve to the same name
        if let Some(t) = next[s] { assert_eq!(resolve_alias(t, &next), r); }
        // the result is the end of the chain, or the smallest member of a cycle
        match next[r] {
            None => {}
            Some(_) => { let mut x = next[r].unwrap(); let mut k = 0; while x != r && k < 4 { assert!(x > r); x = next[x].unwrap_or(r); k += 1; } }
        }
    }

    #[kani::proof]
    fn rename_rule_merge_is_a_semilattice() {
        let pick = || -> (u64, Option<u8>) { (kani::any(), if kani::any() { Some(kani::any()) } else { None }) };
        let (a, b, c) = (pick(), pick(), pick());
        assert_eq!(merge_alias(a, b), merge_alias(b, a));
        assert_eq!(merge_alias(merge_alias(a, b), c), merge_alias(a, merge_alias(b, c)));
        assert_eq!(merge_alias(a, a), a);
    }

    #[kani::proof]
    #[kani::unwind(6)]
    fn review_filter_partitions() {
        let tags = any_table();
        let u = review_matches(&tags, Review::Unreviewed);
        let r = review_matches(&tags, Review::Reviewed);
        assert!(u != r, "every media is exactly one of reviewed / unreviewed");
        assert!(review_matches(&tags, Review::Any));
        assert_eq!(r, tags.iter().any(|(_, o)| o & USER != 0));
    }

    #[kani::proof]
    fn scope_matching() {
        let o: u8 = kani::any();
        kani::assume(o <= 3);
        assert_eq!(scope_matches(o, 3), o != 0);
        if o == USER | AI { assert!(scope_matches(o, USER) && scope_matches(o, AI)); }
        assert!(!scope_matches(0, kani::any()));
    }

    fn any_bits() -> TagBits { let o: u8 = kani::any(); kani::assume(o <= 3); TagBits { origin: o, h_user: kani::any(), h_ai: kani::any() } }

    #[kani::proof]
    fn tag_bits_merge_is_a_semilattice() {
        let (a, b, c) = (any_bits(), any_bits(), any_bits());
        assert_eq!(merge_bits(a, b), merge_bits(b, a));
        assert_eq!(merge_bits(merge_bits(a, b), c), merge_bits(a, merge_bits(b, c)));
        assert_eq!(merge_bits(a, a), a);
        // the empty state is neutral: a write that leaves a bit out never touches it
        assert_eq!(merge_bits(a, TagBits::default()), a);
    }

    #[kani::proof]
    fn concurrent_user_and_ai_tags_both_survive() {
        let (h1, h2): (u64, u64) = (kani::any(), kani::any());
        kani::assume(h1 > 0 && h2 > 0);
        // a hand-added tag on one device, the same tag from AI on another, in either order
        let m = merge_bits(TagBits::write(1, 1, h1), TagBits::write(2, 2, h2));
        assert!(m.origin == 3);
        // removing it everywhere (both bits) after both clears it
        let h3: u64 = kani::any();
        kani::assume(h3 > h1 && h3 > h2);
        assert!(merge_bits(m, TagBits::write(0, 3, h3)).origin == 0);
        // and a removal older than one of the adds keeps that add
        kani::assume(h1 > h2);
        let h4: u64 = kani::any();
        kani::assume(h4 > h2 && h4 < h1);
        assert!(merge_bits(m, TagBits::write(0, 3, h4)).origin == 1);
    }

    #[kani::proof]
    fn full_writes_behave_like_the_old_register() {
        // records from older versions write both bits; with distinct clocks the result is what
        // the single register gave (so devices that synced before the change agree after it)
        let (o1, o2): (u8, u8) = (kani::any(), kani::any());
        kani::assume(o1 <= 3 && o2 <= 3);
        let (h1, h2): (u64, u64) = (kani::any(), kani::any());
        kani::assume(h1 != h2);
        let new = merge_bits(TagBits::write(o1, 3, h1), TagBits::write(o2, 3, h2));
        let old = merge_tag(TagReg { origin: o1, hlc: h1 }, TagReg { origin: o2, hlc: h2 });
        assert!(new.origin == old.origin && new.hlc() == old.hlc);
    }

    #[kani::proof]
    fn endorsement_matches_every_scope() {
        let o: u8 = kani::any();
        kani::assume(o & 2 != 0);
        let e = add_origin(o, 1);
        assert!(e & 1 != 0 && e & 2 != 0);
        assert!(add_origin(o, 0) & !3 == 0);
    }
}
