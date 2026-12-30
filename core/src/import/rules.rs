//! What an import decides about each file, apart from reading and writing it: what becomes of a
//! file that was stored, what the report counts, and what is taken out of a package. The import
//! asks these functions, and Kani proves them for every input (see `proofs` below).
use crate::rules::{restore_to_bin, sniff_ok, trash_step, Sniff, TrashAction, TrashReg, LIVE, PURGED};

/// What the library holds of a media when a file of it is about to be recorded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Here {
    pub reg: TrashReg,
    /// It is listed (a permanently deleted media still is until its file has been removed).
    pub row: bool,
    /// Its file is in place.
    pub file: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Taken in: new here, or deleted permanently before.
    New,
    /// Here already.
    Repeat,
    /// In the recycle bin, where it stays.
    InBin,
    /// Deleted permanently, and its file went before it could be recorded: it does not come back.
    Gone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Step {
    pub outcome: Outcome,
    /// A permanent deletion is undone.
    pub revive: bool,
    /// Then it goes into the bin, where the backup had it.
    pub to_bin: bool,
}

impl Step { pub fn recorded(self) -> bool { matches!(self.outcome, Outcome::New | Outcome::Repeat) } }

/// What becomes of a stored file. `trashed`: the backup it comes from had it in the bin.
pub fn record_step(here: Here, trashed: bool) -> Step {
    let purged = here.reg.state == PURGED;
    let outcome = if purged { if here.file { Outcome::New } else { Outcome::Gone } }
        else if here.reg.state != LIVE { Outcome::InBin }
        else if here.row { Outcome::Repeat } else { Outcome::New };
    let mut s = Step { outcome, revive: false, to_bin: false };
    s.revive = purged && s.recorded();
    s.to_bin = s.recorded() && restore_to_bin(trashed, here.row, here.reg);
    s
}

/// What the library holds after a step: what the store has to do (tested against the database in
/// `core/tests/import_recording.rs`). `clock` is newer than every clock seen.
pub fn after(here: Here, s: Step, clock: u64) -> Here {
    let mut reg = here.reg;
    if s.revive { reg = trash_step(reg, TrashAction::Reimport, clock).unwrap_or(reg); }
    if s.to_bin { reg = trash_step(reg, TrashAction::Trash, clock).unwrap_or(reg); }
    Here { reg, row: here.row || s.recorded(), file: here.file }
}

/// The report's counts of stored files.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Tally { pub taken: usize, pub new: usize, pub repeat: usize, pub in_bin: usize, pub to_bin: usize }

/// One more stored file. `Gone` is in no count: the report lists it as a problem.
pub fn count(mut t: Tally, s: Step) -> Tally {
    match s.outcome {
        Outcome::New => t.new += 1,
        Outcome::Repeat => t.repeat += 1,
        Outcome::InBin => t.in_bin += 1,
        Outcome::Gone => {}
    }
    if s.recorded() { t.taken += 1; }
    if s.to_bin { t.to_bin += 1; }
    t
}

/// How much of a package was unpacked: bytes of the file being read, and what the package may
/// still unpack to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unpacked { pub file: u64, pub left: u64 }

/// `n` more bytes of the file, whatever size the package claims for it; None beyond a limit.
pub fn unpack(u: Unpacked, n: u64, max_file: u64) -> Option<Unpacked> {
    let file = u.file.checked_add(n)?;
    if file > max_file { return None; }
    Some(Unpacked { file, left: u.left.checked_sub(n)? })
}

/// What an unpacked file turned out to be.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Check { Good, Unreadable, Damaged, NotMedia }

/// A matching checksum only proves that the file is what the package says, not that it is a
/// picture or a video.
pub fn check_unpacked(read: bool, checksum: bool, content: Sniff, photo: bool) -> Check {
    if !read { Check::Unreadable } else if !checksum { Check::Damaged } else if !sniff_ok(content, photo) { Check::NotMedia } else { Check::Good }
}

/// When a restored post was added: as its package says, if it says so, and never a time that has
/// not come yet (a wrong clock).
pub fn restored_time(says: bool, at: u64, now: u64) -> Option<u64> { says.then_some(at.min(now)) }

#[cfg(kani)]
mod proofs {
    use super::*;
    use crate::rules::{merge_trash, TRASHED};

    fn any_here() -> Here {
        let h = Here { reg: TrashReg { inc: kani::any(), state: kani::any(), hlc: kani::any() }, row: kani::any(), file: kani::any() };
        // (2^32 restores of one media are out of reach)
        kani::assume(h.reg.state <= PURGED && h.reg.inc < u32::MAX - 4);
        h
    }
    fn any_tally() -> Tally {
        let t = Tally { taken: kani::any(), new: kani::any(), repeat: kani::any(), in_bin: kani::any(), to_bin: kani::any() };
        let max = usize::MAX / 8;
        kani::assume(t.taken < max && t.new < max && t.repeat < max && t.in_bin < max && t.to_bin < max);
        t
    }

    /// An import never deletes, bins or revives anything the library has, live or in its bin.
    #[kani::proof]
    fn an_import_leaves_what_is_here_alone() {
        let (h, trashed, clock) = (any_here(), kani::any(), kani::any());
        let s = record_step(h, trashed);
        let a = after(h, s, clock);
        if h.reg.state == TRASHED { assert!(s.outcome == Outcome::InBin && a == h); }
        if h.reg.state == LIVE && h.row { assert!(s.outcome == Outcome::Repeat && a == h); }
        // whatever is recorded is live, unless the backup had it in the bin
        if s.recorded() && !trashed { assert!(a.reg.state == LIVE); }
        if s.recorded() { assert!(a.row && a.reg.state != PURGED); }
        if s.to_bin { assert!(trashed && a.reg.state == TRASHED && s.outcome == Outcome::New); }
    }

    /// A permanently deleted media comes back exactly when its file is there, and then for every
    /// device: no older record of the deletion can undo it.
    #[kani::proof]
    fn a_purged_media_comes_back_only_with_its_file() {
        let (h, trashed, clock) = (any_here(), kani::any(), kani::any());
        kani::assume(h.reg.state == PURGED);
        let s = record_step(h, trashed);
        let a = after(h, s, clock);
        assert_eq!(s.revive, h.file);
        if h.file {
            assert!(s.outcome == Outcome::New && a.reg.state == if trashed { TRASHED } else { LIVE });
            let old = TrashReg { inc: kani::any(), state: kani::any(), hlc: kani::any() };
            kani::assume(old.inc <= h.reg.inc);
            assert_eq!(merge_trash(a.reg, old), a.reg);
        } else {
            assert!(s.outcome == Outcome::Gone && a == h);
        }
    }

    /// Every stored file is counted once, in the place its outcome names, whatever was counted
    /// before (so also over any number of files).
    #[kani::proof]
    fn every_stored_file_is_counted_once() {
        let (h, t) = (any_here(), any_tally());
        let s = record_step(h, kani::any());
        let u = count(t, s);
        let gone = (s.outcome == Outcome::Gone) as usize;
        assert_eq!(u.new + u.repeat + u.in_bin + gone, t.new + t.repeat + t.in_bin + 1);
        assert_eq!(u.new - t.new, (s.outcome == Outcome::New) as usize);
        assert_eq!(u.repeat - t.repeat, (s.outcome == Outcome::Repeat) as usize);
        assert_eq!(u.in_bin - t.in_bin, (s.outcome == Outcome::InBin) as usize);
        assert_eq!(u.taken - t.taken, (u.new - t.new) + (u.repeat - t.repeat));
        assert_eq!(u.to_bin - t.to_bin, s.to_bin as usize);
    }

    /// The same media several times in an import: new at most once, and what was here before the
    /// import is as it was after it.
    #[kani::proof]
    #[kani::unwind(5)]
    fn the_same_media_again_and_again() {
        let start = any_here();
        kani::assume(start.file);
        let (mut h, mut t) = (start, Tally::default());
        let mut i = 0;
        while i < 4 {
            let s = record_step(h, kani::any());
            h = after(h, s, kani::any());
            t = count(t, s);
            i += 1;
        }
        assert_eq!(t.new + t.repeat + t.in_bin, 4);
        assert!(t.new <= 1 && t.to_bin <= t.new && h.reg.state != PURGED);
        if start.reg.state == TRASHED || start.reg.state == LIVE && start.row { assert!(h == start && t.new == 0); }
        else { assert!(t.new == 1); }
    }

    /// However a package lies about its sizes: no file gets larger than allowed, and all of them
    /// together never take more than the package's budget.
    #[kani::proof]
    fn unpacking_stays_within_both_limits() {
        let (u, n, max): (Unpacked, u64, u64) = (Unpacked { file: kani::any(), left: kani::any() }, kani::any(), kani::any());
        kani::assume(u.file <= max);
        let next = unpack(u, n, max);
        assert_eq!(next.is_some(), n <= u.left && n <= max - u.file);
        if let Some(v) = next { assert!(v.file <= max && v.file - u.file == n && u.left - v.left == n); }
    }

    /// Only a file that was read whole, has the package's checksum and is the kind of media it
    /// claims to be is stored.
    #[kani::proof]
    #[kani::unwind(14)]
    fn only_a_checked_file_is_stored() {
        let (head, n): ([u8; 12], usize) = (kani::any(), kani::any());
        kani::assume(n <= 12);
        let content = crate::rules::sniff(&head[..n]);
        let (read, checksum, photo): (bool, bool, bool) = (kani::any(), kani::any(), kani::any());
        assert_eq!(check_unpacked(read, checksum, content, photo) == Check::Good, read && checksum && sniff_ok(content, photo));
    }

    #[kani::proof]
    fn a_restored_post_is_never_from_the_future() {
        let (says, at, now): (bool, u64, u64) = (kani::any(), kani::any(), kani::any());
        let t = restored_time(says, at, now);
        assert_eq!(t.is_some(), says);
        if let Some(t) = t { assert!(t <= now && (t == at || at > now)); }
    }
}
