//! Pure merge rules for sync. Kept free of I/O so they can be model-checked (see `kani` proofs).

/// Hybrid logical clock value: milliseconds << 16 | counter.
pub type Hlc = u64;

/// State of one (media, tag-label) register: who tagged it (bitset, 0 = removed) and when.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TagReg { pub origin: u8, pub hlc: Hlc }

/// Last-writer-wins merge. Ties on the clock are broken by the larger origin value so the
/// result never depends on argument order.
pub fn merge_tag(a: TagReg, b: TagReg) -> TagReg {
    if a.hlc != b.hlc { if a.hlc > b.hlc { a } else { b } } else if a.origin >= b.origin { a } else { b }
}

/// Next clock value: strictly greater than `last` unless saturated at u64::MAX;
/// tracks wall time when it is ahead. Callers must not assume strict progress at exhaustion.
pub fn next_hlc(last: Hlc, now_ms: u64) -> Hlc {
    let wall = now_ms.saturating_mul(1 << 16);
    if wall > last { wall } else { last.saturating_add(1) }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn regs() -> Vec<TagReg> {
        let mut v = vec![];
        for o in 0..4u8 { for h in [0u64, 1, 5, u64::MAX] { v.push(TagReg { origin: o, hlc: h }); } }
        v
    }
    #[test]
    fn merge_is_a_semilattice_exhaustively() {
        let r = regs();
        for &a in &r { for &b in &r {
            assert_eq!(merge_tag(a, b), merge_tag(b, a));
            assert_eq!(merge_tag(a, a), a);
            for &c in &r { assert_eq!(merge_tag(merge_tag(a, b), c), merge_tag(a, merge_tag(b, c))); }
        } }
    }
    #[test]
    fn hlc_monotonic() {
        assert!(next_hlc(10, 0) > 10);
        assert!(next_hlc(0, 5) == 5 << 16);
        assert!(next_hlc(u64::MAX, 0) == u64::MAX);
    }
}

#[cfg(kani)]
mod proofs {
    use super::*;
    #[kani::proof]
    fn merge_commutative() {
        let a = TagReg { origin: kani::any(), hlc: kani::any() };
        let b = TagReg { origin: kani::any(), hlc: kani::any() };
        assert_eq!(merge_tag(a, b), merge_tag(b, a));
    }
    #[kani::proof]
    fn merge_associative() {
        let a = TagReg { origin: kani::any(), hlc: kani::any() };
        let b = TagReg { origin: kani::any(), hlc: kani::any() };
        let c = TagReg { origin: kani::any(), hlc: kani::any() };
        assert_eq!(merge_tag(merge_tag(a, b), c), merge_tag(a, merge_tag(b, c)));
    }
    #[kani::proof]
    fn merge_idempotent_and_selects_input() {
        let a = TagReg { origin: kani::any(), hlc: kani::any() };
        let b = TagReg { origin: kani::any(), hlc: kani::any() };
        assert_eq!(merge_tag(a, a), a);
        let m = merge_tag(a, b);
        assert!(m == a || m == b);
        assert!(m.hlc >= a.hlc && m.hlc >= b.hlc);
    }
    #[kani::proof]
    fn hlc_strictly_increases_unless_saturated() {
        let last: u64 = kani::any();
        let now: u64 = kani::any();
        let n = next_hlc(last, now);
        assert!(n > last || last == u64::MAX);
    }
}
