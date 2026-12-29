//! Pure decision rules for keeping originals on other devices (优化存储). A device in role
//! `Offloading` may delete the original of a media and keep only its previews; a `Full` device
//! keeps every original. Nothing here does I/O: the store, the sync session and the policy runner
//! call these functions, the Kani proofs below check them on every input, and
//! `core/verification/tests/offload_explore.rs` drives them through every interleaving of a small account.
//!
//! The one property everything serves (S1 in the plan): no live media ever loses its last
//! original. Its pieces:
//!  * a device removes an original only with enough *valid* confirmations (`may_remove_original`,
//!    `enough_copies`, `confirmation_valid`);
//!  * a confirmation is valid only if the asking device was already `Offloading` when it asked
//!    (its role epoch is unchanged) and the answering device was `Full` with a verified file when
//!    it answered (`answer_have`). Without the epoch clause, two `Full` devices that confirm to
//!    each other and then both switch would each delete on the strength of the other's old answer;
//!  * a confirmation counts only in the recycle-bin incarnation it was given in: a full device's
//!    copy can legitimately go (a permanent deletion) and come back to life elsewhere (a concurrent
//!    restore wins), so a "yes" from before a restore says nothing about the restored media
//!    (`core/verification/tests/offload_explore.rs` found this case);
//!  * a media can be restored from the recycle bin only where its original is (`restore_allowed`):
//!    a restore wins over a concurrent permanent deletion, so the restoring device must hold a copy.
//!
//! A device in role `Offloading` also receives no more than it may keep: an original is asked for
//! only while there is room for it (`receive_room`, `may_request_original`). One it never stored
//! counts as kept elsewhere only under the conditions of a removal (`may_leave_elsewhere`); until
//! then it stays wanted.
//!
//! Residency is local to a device and never synced (S9).

/// Two distinct `Full` app devices must confirm before an original is removed …
pub const FULL_COPIES_REQUIRED: usize = 2;
/// … or one server (an always-on device the account trusts to keep everything).
pub const SERVER_COPIES_REQUIRED: usize = 1;
/// A confirming device not seen for this long no longer counts (the person is warned).
pub const UNSEEN_LIMIT_MS: u64 = 10 * 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Role {
    /// Keeps every original; the only role that can confirm.
    Full,
    /// May remove originals that enough `Full` devices confirmed.
    Offloading,
}

/// What a device is, as its authenticated `Hello` says (never the Bonjour TXT, which anyone on the
/// network can write).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum DeviceKind { App, Server }

/// Where the original of one media is, on this device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Residency {
    /// Known, original not here; background sync fetches it.
    Wanted,
    /// The original is here.
    Present,
    /// Removal decided and committed; the file may or may not be gone yet (a crash in between).
    Marked,
    /// Only previews are here; the original is fetched on demand.
    Offloaded,
    /// Permanently deleted: no file, never fetched.
    Purged,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResEvent {
    /// A verified original was stored.
    Arrived,
    /// Verification found the original of a present media missing.
    Lost,
    /// Removal decided (only after `may_remove_original`).
    Mark,
    /// The file of a marked media is gone.
    Removed,
    /// A marked removal is cancelled (no longer allowed, or the feature was switched off).
    Unmark,
    /// The media was permanently deleted.
    Purge,
    /// A restore or re-import won over a permanent deletion.
    Revive,
    /// Ask for an offloaded original again (the feature was switched off).
    Requeue,
    /// An original never stored here stays on the devices that confirmed it (only after
    /// `may_leave_elsewhere`).
    LeaveElsewhere,
}

/// The residency after `ev`, or None when the event does not apply (the caller leaves it).
pub fn residency_next(cur: Residency, ev: ResEvent) -> Option<Residency> {
    use ResEvent as E;
    use Residency as R;
    match (cur, ev) {
        (R::Wanted | R::Offloaded, E::Arrived) => Some(R::Present),
        (R::Present, E::Lost) => Some(R::Wanted),
        (R::Present, E::Mark) => Some(R::Marked),
        (R::Marked, E::Removed) => Some(R::Offloaded),
        (R::Marked, E::Unmark) => Some(R::Present),
        (R::Wanted | R::Present | R::Marked | R::Offloaded, E::Purge) => Some(R::Purged),
        (R::Purged, E::Revive) => Some(R::Wanted),
        (R::Offloaded, E::Requeue) => Some(R::Wanted),
        (R::Wanted, E::LeaveElsewhere) => Some(R::Offloaded),
        _ => None,
    }
}

/// Whether background sync asks peers for this media's original (S12: never for an offloaded one).
pub fn background_wants(res: Residency) -> bool { res == Residency::Wanted }

/// Whether a media counts as missing (to be repaired from a peer): only a present one whose file
/// is gone. An offloaded or marked media without its file is what was meant (S12).
pub fn reported_missing(res: Residency, file_on_disk: bool) -> bool { res == Residency::Present && !file_on_disk }

/// The answer to a peer's `Have`: yes only from a `Full` device holding the verified original (S4).
pub fn answer_have(role: Role, res: Residency, file_verified: bool) -> bool {
    role == Role::Full && res == Residency::Present && file_verified
}

/// A "yes" received for one media, as this device keeps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Confirmation {
    /// This device's role epoch when it sent the `Have`.
    pub asked_in_epoch: u32,
    /// The media's recycle-bin incarnation (`TrashReg::inc`) on the confirming device when it answered.
    pub incarnation: u32,
    /// When the confirming device was last seen in a session.
    pub confirmer_last_seen_ms: u64,
}

/// Whether a confirmation still counts: asked in the current epoch, in role `Offloading` (one
/// asked for before a switch, or in an earlier `Offloading` period, never counts); given for the
/// incarnation the media has here now (a restore makes a new one); from a device seen within
/// `UNSEEN_LIMIT_MS`.
pub fn confirmation_valid(c: &Confirmation, my_epoch: u32, my_role: Role, my_incarnation: u32, now_ms: u64) -> bool {
    my_role == Role::Offloading && c.asked_in_epoch == my_epoch && c.incarnation == my_incarnation
        && now_ms.saturating_sub(c.confirmer_last_seen_ms) <= UNSEEN_LIMIT_MS
}

/// Whether the valid confirmations of one media are enough: `FULL_COPIES_REQUIRED` distinct app
/// devices, or `SERVER_COPIES_REQUIRED` distinct servers. Repeats of one device count once.
pub fn enough_copies<D: PartialEq>(valid: &[(D, DeviceKind)]) -> bool {
    let (mut apps, mut servers) = (0usize, 0usize);
    for (i, (d, k)) in valid.iter().enumerate() {
        if valid[..i].iter().any(|(e, _)| e == d) { continue; }
        match k { DeviceKind::App => apps += 1, DeviceKind::Server => servers += 1 }
    }
    apps >= FULL_COPIES_REQUIRED || servers >= SERVER_COPIES_REQUIRED
}

/// Whether this device may now remove the original of a media (S2, S3, S6, S7).
pub fn may_remove_original(role: Role, res: Residency, enough: bool, previews_complete: bool, leased: bool) -> bool {
    role == Role::Offloading && res == Residency::Present && enough && previews_complete && !leased
}

/// Whether an original that is not here may count as kept elsewhere, so that it is not fetched in
/// the background any more: exactly when it could be removed if it were here.
pub fn may_leave_elsewhere(role: Role, res: Residency, enough: bool, previews_complete: bool, leased: bool) -> bool {
    res == Residency::Wanted && may_remove_original(role, Residency::Present, enough, previews_complete, leased)
}

/// How much a device that removes originals may keep.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Limit {
    /// The originals stored here take at most this many bytes.
    Stored { max: u64 },
    /// This much of the disk stays free.
    Free { min: u64 },
}

/// Receiving never leaves less of the disk free than this, whatever the limit says: a full disk
/// stops the library itself.
pub const KEEP_FREE: u64 = 500_000_000;

/// How many bytes of originals this device may still ask for. `stored`: the originals here;
/// `coming`: those asked for by any session and not stored yet; `free`: the disk's free space
/// (`None`: unknown). A device that keeps every original has no limit.
pub fn receive_room(role: Role, limit: Limit, stored: u64, coming: u64, free: Option<u64>) -> u64 {
    if role == Role::Full { return u64::MAX; }
    let (max, min_free) = match limit { Limit::Stored { max } => (max, KEEP_FREE), Limit::Free { min } => (u64::MAX, if min > KEEP_FREE { min } else { KEEP_FREE }) };
    let by_limit = if max == u64::MAX { u64::MAX } else { max.saturating_sub(stored).saturating_sub(coming) };
    let by_disk = match free { Some(f) => f.saturating_sub(min_free).saturating_sub(coming), None => u64::MAX };
    if by_limit < by_disk { by_limit } else { by_disk }
}

/// Whether to ask a peer for an original of `size` bytes now: only a wanted one that fits.
pub fn may_request_original(res: Residency, size: u64, room: u64) -> bool { background_wants(res) && size <= room }

/// A restore from the recycle bin only where the verified original is: a restore wins over a
/// concurrent permanent deletion, and the devices that deleted fetch the file back from here.
pub fn restore_allowed(res: Residency, file_verified: bool) -> bool { res == Residency::Present && file_verified }

/// What the file of a media looks like on disk.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FileState { Absent, Damaged, Good }

/// What startup does about a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileAction { Keep, Remove }

/// After a crash or a restart: the residency that matches what is on disk, and what to do with
/// the file (S10). `removal_allowed` is `may_remove_original` evaluated now.
///  * marked: the file gone → offloaded; still there → removed if still allowed, else unmarked;
///  * offloaded or wanted with a good file (a fetch that finished before its commit) → present;
///  * a damaged file nobody needs, or any file of a purged media → removed;
///  * present without a file → wanted (repaired from a peer, as today). A present media with a
///    damaged file keeps it: the existing repair replaces it.
pub fn reconcile(res: Residency, file: FileState, removal_allowed: bool) -> (Residency, FileAction) {
    use FileAction::*;
    use FileState::*;
    use Residency as R;
    match (res, file) {
        (R::Marked, Absent) => (R::Offloaded, Keep),
        (R::Marked, _) if removal_allowed => (R::Marked, Remove),
        (R::Marked, _) => (R::Present, Keep),
        (R::Offloaded | R::Wanted, Good) => (R::Present, Keep),
        (R::Offloaded | R::Wanted, Damaged) => (res, Remove),
        (R::Present, Absent) => (R::Wanted, Keep),
        (R::Purged, Good | Damaged) => (R::Purged, Remove),
        _ => (res, Keep),
    }
}

/// A role change, or None when it is not allowed. Switching to `Offloading` needs two other `Full`
/// app devices or a `Full` server in the account (otherwise nothing could ever be removed);
/// switching back to `Full` is always allowed (offloaded originals are then requeued). Either way
/// the epoch moves on, which invalidates every confirmation held; at the end of the epochs the
/// role stays as it is.
pub fn role_switch(cur: Role, wanted: Role, epoch: u32, other_full_apps: usize, full_server: bool) -> Option<(Role, u32)> {
    let ok = match (cur, wanted) {
        (Role::Full, Role::Offloading) => other_full_apps >= FULL_COPIES_REQUIRED || full_server,
        (Role::Offloading, Role::Full) => true,
        _ => false,
    };
    if ok { Some((wanted, epoch.checked_add(1)?)) } else { None }
}

/// One media the space policy could remove.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Candidate {
    /// `may_remove_original` holds for it.
    pub eligible: bool,
    /// When it was last viewed (or added): the least recent go first.
    pub last_used_ms: u64,
    pub bytes: u64,
}

/// Which candidates to remove to free `to_free` bytes: eligible ones only, least recently used
/// first (ties by position), stopping as soon as enough is freed. If all eligible candidates
/// together are not enough, all of them.
pub fn choose_evictions(c: &[Candidate], to_free: u64) -> Vec<usize> {
    // picks in increasing (time, position) order: each pick is the smallest key after the last
    let mut chosen: Vec<usize> = Vec::new();
    let mut freed = 0u64;
    let mut last: Option<(u64, usize)> = None;
    while freed < to_free {
        let mut best: Option<(u64, usize)> = None;
        for (i, x) in c.iter().enumerate() {
            let key = (x.last_used_ms, i);
            if !x.eligible || last.is_some_and(|l| key <= l) { continue; }
            if best.map_or(true, |b| key < b) { best = Some(key); }
        }
        let Some(b) = best else { break };
        chosen.push(b.1);
        freed = freed.saturating_add(c[b.1].bytes);
        last = Some(b);
    }
    chosen
}

#[cfg(kani)]
mod proofs {
    //! Every harness covers all inputs of its function (enums and integers in full); the slice
    //! harnesses cover every slice up to 3 elements with device ids from a 4-value stand-in, which
    //! `core/tests/model_fidelity.rs` checks again at real types and sizes.
    use super::*;
    use Residency as R;

    fn any_res() -> Residency {
        match kani::any::<u8>() % 5 { 0 => R::Wanted, 1 => R::Present, 2 => R::Marked, 3 => R::Offloaded, _ => R::Purged }
    }
    fn any_event() -> ResEvent {
        use ResEvent::*;
        match kani::any::<u8>() % 9 { 0 => Arrived, 1 => Lost, 2 => Mark, 3 => Removed, 4 => Unmark, 5 => Purge, 6 => Revive, 7 => Requeue, _ => LeaveElsewhere }
    }
    fn any_role() -> Role { if kani::any() { Role::Full } else { Role::Offloading } }
    fn any_kind() -> DeviceKind { if kani::any() { DeviceKind::App } else { DeviceKind::Server } }
    fn any_file() -> FileState { match kani::any::<u8>() % 3 { 0 => FileState::Absent, 1 => FileState::Damaged, _ => FileState::Good } }

    /// The residency machine: every transition changes the state; `Marked` is entered only from
    /// `Present` by `Mark`, `Offloaded` only from `Marked` by `Removed` or from `Wanted` by
    /// `LeaveElsewhere` (which applies nowhere else), `Present` only by a stored file or a cancelled removal; nothing leaves `Purged` except a revival to `Wanted`.
    #[kani::proof]
    fn residency_transitions_are_the_table() {
        let (cur, ev) = (any_res(), any_event());
        if let Some(n) = residency_next(cur, ev) {
            assert!(n != cur);
            if n == R::Marked { assert!(cur == R::Present && ev == ResEvent::Mark); }
            if n == R::Offloaded { assert!((cur == R::Marked && ev == ResEvent::Removed) || (cur == R::Wanted && ev == ResEvent::LeaveElsewhere)); }
            if ev == ResEvent::LeaveElsewhere { assert!(cur == R::Wanted); }
            if n == R::Present { assert!((ev == ResEvent::Arrived && (cur == R::Wanted || cur == R::Offloaded)) || (ev == ResEvent::Unmark && cur == R::Marked)); }
            if cur == R::Purged { assert!(ev == ResEvent::Revive && n == R::Wanted); }
            if ev == ResEvent::Purge { assert!(n == R::Purged); }
        }
        // every state can be purged (a permanent deletion always applies), except a purged one
        assert_eq!(residency_next(cur, ResEvent::Purge).is_some(), cur != R::Purged);
    }

    /// S12: an offloaded or marked media is never fetched in the background nor reported missing.
    #[kani::proof]
    fn offloaded_media_are_not_refetched_or_missing() {
        let (res, on_disk) = (any_res(), kani::any());
        if background_wants(res) { assert!(res == R::Wanted); }
        if reported_missing(res, on_disk) { assert!(res == R::Present && !on_disk); }
    }

    /// S4: yes only from a `Full` device with the verified original, and always from one.
    #[kani::proof]
    fn have_is_answered_honestly() {
        let (role, res, ok) = (any_role(), any_res(), kani::any());
        assert_eq!(answer_have(role, res, ok), role == Role::Full && res == R::Present && ok);
    }

    /// S2: a confirmation counts only in the epoch it was asked in, in role `Offloading`, for the
    /// current incarnation, from a device seen within the limit; any role switch invalidates every
    /// confirmation held, and so does a restore (a new incarnation).
    #[kani::proof]
    fn confirmations_need_the_current_offloading_epoch() {
        let c = Confirmation { asked_in_epoch: kani::any(), incarnation: kani::any(), confirmer_last_seen_ms: kani::any() };
        let (epoch, role, inc, now) = (kani::any::<u32>(), any_role(), kani::any::<u32>(), kani::any::<u64>());
        let seen = c.confirmer_last_seen_ms;
        if confirmation_valid(&c, epoch, role, inc, now) {
            assert!(role == Role::Offloading && c.asked_in_epoch == epoch && c.incarnation == inc && (now <= seen || now - seen <= UNSEEN_LIMIT_MS));
        }
        if let Some((r2, e2)) = role_switch(role, any_role(), epoch, kani::any(), kani::any()) {
            assert!(e2 == epoch + 1 && r2 != role);
            let old = Confirmation { asked_in_epoch: epoch, ..c };
            assert!(!confirmation_valid(&old, e2, r2, inc, now), "an answer from before the switch never counts after it");
        }
        if inc < u32::MAX {
            assert!(!confirmation_valid(&Confirmation { incarnation: inc, ..c }, epoch, role, inc + 1, now), "nor one from before a restore");
        }
    }

    /// Switching to `Offloading` needs two other full apps or a full server; the epoch never wraps.
    #[kani::proof]
    fn role_switches_are_guarded() {
        let (cur, wanted, epoch) = (any_role(), any_role(), kani::any::<u32>());
        let (apps, server) = (kani::any::<usize>(), kani::any::<bool>());
        match role_switch(cur, wanted, epoch, apps, server) {
            Some((r, e)) => {
                assert!(r == wanted && cur != wanted && e > epoch);
                if wanted == Role::Offloading { assert!(apps >= FULL_COPIES_REQUIRED || server); }
            }
            None => assert!(cur == wanted || epoch == u32::MAX || (wanted == Role::Offloading && apps < FULL_COPIES_REQUIRED && !server)),
        }
    }

    fn any_confirmations() -> ([(u8, DeviceKind); 3], usize) {
        let n: usize = kani::any();
        kani::assume(n <= 3);
        let mut v = [(0u8, DeviceKind::App); 3];
        for x in v.iter_mut() { let d: u8 = kani::any(); kani::assume(d < 4); *x = (d, any_kind()); }
        (v, n)
    }

    /// The copies rule equals its definition by sets (distinct app ids ≥ 2, or any server), is
    /// monotone (another confirmation never makes it false) and ignores order.
    #[kani::proof]
    #[kani::unwind(5)]
    fn copies_rule_is_the_set_definition() {
        let (v, n) = any_confirmations();
        let s = &v[..n];
        let (mut apps, mut servers) = (0u8, 0u8);
        for (d, k) in s { match k { DeviceKind::App => apps |= 1 << d, DeviceKind::Server => servers |= 1 << d } }
        // a device id stands for one device, so the same id never appears as both kinds in reality;
        // the rule counts a repeated id once, under the kind it first appeared with
        let enough = enough_copies(s);
        if enough { assert!(apps.count_ones() >= 2 || servers != 0); }
        if servers == 0 { assert_eq!(enough, apps.count_ones() as usize >= FULL_COPIES_REQUIRED); }
        if apps == 0 { assert_eq!(enough, servers != 0); }
        if n == 3 {
            assert!(!enough_copies(&v[..2]) || enough, "monotone");
            let swapped = [v[1], v[0], v[2]];
            if (v[0].0 != v[1].0) || v[0].1 == v[1].1 { assert_eq!(enough_copies(&swapped), enough, "order does not matter"); }
        }
    }

    /// S2, S3, S6, S7: removal only by an offloading device, of a present media, with enough
    /// confirmations, its previews made, and not in use. A `Full` device never removes.
    #[kani::proof]
    fn removal_needs_every_condition() {
        let (role, res, enough, previews, leased) = (any_role(), any_res(), kani::any(), kani::any(), kani::any());
        assert_eq!(may_remove_original(role, res, enough, previews, leased),
            role == Role::Offloading && res == R::Present && enough && previews && !leased);
    }

    /// An original never stored here is left elsewhere only by an offloading device, with enough
    /// confirmations and its previews, and exactly when it could be removed if it were here. The
    /// event it allows then applies.
    #[kani::proof]
    fn leaving_elsewhere_needs_what_a_removal_needs() {
        let (role, res, enough, previews, leased) = (any_role(), any_res(), kani::any(), kani::any(), kani::any());
        let may = may_leave_elsewhere(role, res, enough, previews, leased);
        assert_eq!(may, role == Role::Offloading && res == R::Wanted && enough && previews && !leased);
        if may {
            assert!(may_remove_original(role, R::Present, enough, previews, leased));
            assert_eq!(residency_next(res, ResEvent::LeaveElsewhere), Some(R::Offloaded));
        }
        assert!(!(may && may_remove_original(role, res, enough, previews, leased)), "never both for one media");
    }

    fn any_limit() -> Limit { if kani::any() { Limit::Stored { max: kani::any() } } else { Limit::Free { min: kani::any() } } }

    /// An offloading device asks for an original only if everything stored, everything already
    /// coming and this one stay within the limit, and the disk keeps its free space. A second
    /// request (of another session) that counts the first as coming stays within the same limit.
    #[kani::proof]
    fn requests_stay_within_the_limit() {
        let (limit, stored, coming, free) = (any_limit(), kani::any::<u64>(), kani::any::<u64>(), kani::any::<Option<u64>>());
        let (a, b) = (kani::any::<u64>(), kani::any::<u64>());
        kani::assume(a > 0 && b > 0);
        let within = |more: u128| {
            let coming = coming as u128 + more;
            if let Limit::Stored { max } = limit { assert!(stored as u128 + coming <= max as u128 || max == u64::MAX); }
            if let Some(f) = free {
                assert!(f as u128 >= coming + KEEP_FREE as u128);
                if let Limit::Free { min } = limit { assert!(f as u128 >= coming + min as u128); }
            }
        };
        if may_request_original(any_res(), a, receive_room(Role::Offloading, limit, stored, coming, free)) {
            within(a as u128);
            if let Some(coming) = coming.checked_add(a) {
                if may_request_original(any_res(), b, receive_room(Role::Offloading, limit, stored, coming, free)) { within(a as u128 + b as u128); }
            }
        }
    }

    /// A device that keeps every original asks for every wanted one, whatever limit is stored, and
    /// no device asks for one that is not wanted.
    #[kani::proof]
    fn a_full_device_asks_for_everything_wanted() {
        let (res, size) = (any_res(), kani::any());
        let room = receive_room(Role::Full, any_limit(), kani::any(), kani::any(), kani::any());
        assert_eq!(may_request_original(res, size, room), res == R::Wanted);
        if may_request_original(res, size, kani::any()) { assert!(res == R::Wanted); }
    }

    #[kani::proof]
    fn restore_needs_the_original_here() {
        let (res, ok) = (any_res(), kani::any());
        if restore_allowed(res, ok) { assert!(res == R::Present && ok); }
    }

    /// S10: after reconciling, the residency matches the disk; a good original is removed only
    /// when its removal is allowed or the media is purged; reconciling again reaches a fixed point
    /// within two more rounds.
    #[kani::proof]
    fn reconcile_matches_the_disk() {
        let (res, file, allowed) = (any_res(), any_file(), kani::any());
        let (r, a) = reconcile(res, file, allowed);
        let after = if a == FileAction::Remove { FileState::Absent } else { file };
        match r {
            R::Present => assert!(after != FileState::Absent),
            R::Offloaded | R::Wanted | R::Purged => assert!(after == FileState::Absent),
            R::Marked => assert!(a == FileAction::Remove && allowed && res == R::Marked),
        }
        if file == FileState::Good && a == FileAction::Remove { assert!((res == R::Marked && allowed) || res == R::Purged); }
        // a crash cannot move a media between offloaded and purged or make a purged one live
        if res == R::Purged { assert!(r == R::Purged); }
        if r == R::Offloaded { assert!(res == R::Offloaded || res == R::Marked); }
        let (r2, a2) = reconcile(r, after, allowed);
        let after2 = if a2 == FileAction::Remove { FileState::Absent } else { after };
        assert_eq!(reconcile(r2, after2, allowed), (r2, FileAction::Keep));
    }

    /// The space policy picks eligible candidates only, in strictly increasing (time, position)
    /// order (so each once, least recently used first), every eligible candidate before the last
    /// pick is picked, and it stops as soon as enough is freed; when the eligible total is short
    /// it takes all of them.
    #[kani::proof]
    #[kani::unwind(5)]
    fn evictions_are_lru_and_minimal() {
        let n: usize = kani::any();
        kani::assume(n <= 3);
        let mut c = [Candidate { eligible: false, last_used_ms: 0, bytes: 0 }; 3];
        for x in c.iter_mut() {
            // times and sizes from small ranges: ties, zero sizes and short totals all occur;
            // model_fidelity.rs checks real ranges and longer lists
            let (t, b): (u8, u8) = (kani::any(), kani::any());
            kani::assume(t < 4 && b < 8);
            *x = Candidate { eligible: kani::any(), last_used_ms: t as u64, bytes: b as u64 };
        }
        let c = &c[..n];
        let f: u8 = kani::any();
        kani::assume(f < 32);
        let to_free = f as u64;
        let chosen = choose_evictions(c, to_free);
        let mut freed = 0u64;
        let mut prev: Option<(u64, usize)> = None;
        for &i in chosen.iter() {
            assert!(i < n && c[i].eligible);
            let key = (c[i].last_used_ms, i);
            assert!(prev.map_or(true, |p| p < key), "strictly increasing: distinct and least recent first");
            prev = Some(key);
            freed += c[i].bytes;
        }
        let eligible = c.iter().filter(|x| x.eligible).count();
        if let Some(last) = prev {
            let before = c.iter().enumerate().filter(|(j, x)| x.eligible && (x.last_used_ms, *j) <= last).count();
            assert!(before == chosen.len(), "nothing less recent is skipped");
            assert!(freed - c[last.1].bytes < to_free, "stops as soon as enough is freed");
        }
        let total: u64 = c.iter().filter(|x| x.eligible).map(|x| x.bytes).sum();
        if total >= to_free { assert!(freed >= to_free); } else { assert!(chosen.len() == eligible); }
        if to_free == 0 { assert!(chosen.is_empty()); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use DeviceKind::*;
    use Residency as R;

    #[test]
    fn decided_values() {
        // the person's decisions (plan §7): two app copies or one server, 10 days unseen
        assert_eq!((FULL_COPIES_REQUIRED, SERVER_COPIES_REQUIRED), (2, 1));
        assert_eq!(UNSEEN_LIMIT_MS, 864_000_000);
    }

    #[test]
    fn copies_rule() {
        assert!(!enough_copies::<u8>(&[]));
        assert!(!enough_copies(&[(1, App)]));
        assert!(!enough_copies(&[(1, App), (1, App)]), "one device twice is one copy");
        assert!(enough_copies(&[(1, App), (2, App)]));
        assert!(enough_copies(&[(9, Server)]));
        assert!(enough_copies(&[(1, App), (9, Server)]));
    }

    #[test]
    fn confirmations_expire_and_need_the_current_epoch_and_incarnation() {
        let now = 100 * UNSEEN_LIMIT_MS;
        let c = |asked_in_epoch, incarnation, confirmer_last_seen_ms| Confirmation { asked_in_epoch, incarnation, confirmer_last_seen_ms };
        assert!(confirmation_valid(&c(3, 1, now - UNSEEN_LIMIT_MS), 3, Role::Offloading, 1, now));
        assert!(!confirmation_valid(&c(3, 1, now - UNSEEN_LIMIT_MS - 1), 3, Role::Offloading, 1, now));
        assert!(!confirmation_valid(&c(2, 1, now), 3, Role::Offloading, 1, now));
        assert!(!confirmation_valid(&c(3, 1, now), 3, Role::Full, 1, now));
        assert!(!confirmation_valid(&c(3, 1, now), 3, Role::Offloading, 2, now), "restored since");
        assert!(confirmation_valid(&c(3, 1, now + 5), 3, Role::Offloading, 1, now), "a clock behind the last sighting");
    }

    #[test]
    fn residency_table() {
        assert_eq!(residency_next(R::Present, ResEvent::Mark), Some(R::Marked));
        assert_eq!(residency_next(R::Marked, ResEvent::Removed), Some(R::Offloaded));
        assert_eq!(residency_next(R::Offloaded, ResEvent::Arrived), Some(R::Present));
        assert_eq!(residency_next(R::Offloaded, ResEvent::Requeue), Some(R::Wanted));
        assert_eq!(residency_next(R::Purged, ResEvent::Arrived), None);
        assert_eq!(residency_next(R::Purged, ResEvent::Revive), Some(R::Wanted));
        assert_eq!(residency_next(R::Marked, ResEvent::Unmark), Some(R::Present));
        assert_eq!(residency_next(R::Present, ResEvent::Lost), Some(R::Wanted));
        assert_eq!(residency_next(R::Offloaded, ResEvent::Purge), Some(R::Purged));
        assert_eq!(residency_next(R::Purged, ResEvent::Purge), None);
        assert_eq!(residency_next(R::Wanted, ResEvent::LeaveElsewhere), Some(R::Offloaded));
        assert_eq!(residency_next(R::Present, ResEvent::LeaveElsewhere), None);
    }

    #[test]
    fn room_for_originals() {
        let gb = 1_000_000_000;
        let room = |limit, stored, coming, free| receive_room(Role::Offloading, limit, stored, coming, free);
        assert_eq!(room(Limit::Stored { max: 10 * gb }, 4 * gb, gb, Some(100 * gb)), 5 * gb);
        assert_eq!(room(Limit::Stored { max: 10 * gb }, 12 * gb, 0, Some(100 * gb)), 0);
        // the disk has less room than the limit would allow
        assert_eq!(room(Limit::Stored { max: 10 * gb }, 0, 0, Some(2 * gb)), 2 * gb - KEEP_FREE);
        assert_eq!(room(Limit::Free { min: 5 * gb }, 90 * gb, gb, Some(8 * gb)), 2 * gb);
        assert_eq!(room(Limit::Free { min: 0 }, 0, 0, Some(gb)), gb - KEEP_FREE);
        assert_eq!(room(Limit::Free { min: 5 * gb }, 0, 0, None), u64::MAX, "free space unknown: as before");
        assert_eq!(receive_room(Role::Full, Limit::Stored { max: 0 }, gb, gb, Some(0)), u64::MAX);
        assert!(may_request_original(R::Wanted, 5, 5) && !may_request_original(R::Wanted, 6, 5) && !may_request_original(R::Offloaded, 1, 5));
        assert!(may_leave_elsewhere(Role::Offloading, R::Wanted, true, true, false));
        assert!(!may_leave_elsewhere(Role::Offloading, R::Wanted, false, true, false));
        assert!(!may_leave_elsewhere(Role::Full, R::Wanted, true, true, false));
        assert!(!may_leave_elsewhere(Role::Offloading, R::Present, true, true, false));
    }

    #[test]
    fn reconcile_table() {
        use FileAction::*;
        use FileState::*;
        assert_eq!(reconcile(R::Marked, Absent, false), (R::Offloaded, Keep));
        assert_eq!(reconcile(R::Marked, Good, true), (R::Marked, Remove));
        assert_eq!(reconcile(R::Marked, Good, false), (R::Present, Keep));
        assert_eq!(reconcile(R::Offloaded, Good, false), (R::Present, Keep));
        assert_eq!(reconcile(R::Offloaded, Damaged, false), (R::Offloaded, Remove));
        assert_eq!(reconcile(R::Wanted, Good, false), (R::Present, Keep));
        assert_eq!(reconcile(R::Present, Absent, false), (R::Wanted, Keep));
        assert_eq!(reconcile(R::Present, Damaged, true), (R::Present, Keep));
        assert_eq!(reconcile(R::Purged, Damaged, false), (R::Purged, Remove));
        assert_eq!(reconcile(R::Purged, Absent, false), (R::Purged, Keep));
    }

    #[test]
    fn switching_roles() {
        assert_eq!(role_switch(Role::Full, Role::Offloading, 0, 1, false), None);
        assert_eq!(role_switch(Role::Full, Role::Offloading, 0, 2, false), Some((Role::Offloading, 1)));
        assert_eq!(role_switch(Role::Full, Role::Offloading, 4, 0, true), Some((Role::Offloading, 5)));
        assert_eq!(role_switch(Role::Offloading, Role::Full, 5, 0, false), Some((Role::Full, 6)));
        assert_eq!(role_switch(Role::Full, Role::Full, 0, 9, true), None);
        assert_eq!(role_switch(Role::Offloading, Role::Full, u32::MAX, 0, false), None);
    }

    #[test]
    fn evictions_least_recent_first() {
        let c = |eligible, last_used_ms, bytes| Candidate { eligible, last_used_ms, bytes };
        let v = [c(true, 30, 5), c(false, 1, 100), c(true, 10, 5), c(true, 20, 5)];
        assert_eq!(choose_evictions(&v, 0), Vec::<usize>::new());
        assert_eq!(choose_evictions(&v, 6), vec![2, 3]);
        assert_eq!(choose_evictions(&v, 1000), vec![2, 3, 0]);
    }

    #[test]
    fn answers_and_restores() {
        assert!(answer_have(Role::Full, R::Present, true));
        assert!(!answer_have(Role::Offloading, R::Present, true));
        assert!(!answer_have(Role::Full, R::Present, false));
        assert!(!answer_have(Role::Full, R::Wanted, true));
        assert!(restore_allowed(R::Present, true));
        assert!(!restore_allowed(R::Offloaded, false));
        assert!(!restore_allowed(R::Present, false));
        assert!(background_wants(R::Wanted) && !background_wants(R::Offloaded));
        assert!(reported_missing(R::Present, false) && !reported_missing(R::Offloaded, false) && !reported_missing(R::Marked, false));
        assert!(may_remove_original(Role::Offloading, R::Present, true, true, false));
        assert!(!may_remove_original(Role::Full, R::Present, true, true, false));
        assert!(!may_remove_original(Role::Offloading, R::Present, true, true, true));
        assert!(!may_remove_original(Role::Offloading, R::Present, true, false, false));
        assert!(!may_remove_original(Role::Offloading, R::Present, false, true, false));
        assert!(!may_remove_original(Role::Offloading, R::Offloaded, true, true, false));
    }
}
