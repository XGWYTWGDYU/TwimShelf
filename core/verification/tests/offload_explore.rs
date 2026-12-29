//! Exhaustive exploration of offloading in a small account (plan task A3). Every reachable state
//! of 2–3 devices and one media is visited breadth-first: role switches, `Have` answers in flight
//! (delivered late, or lost), removals split at the crash point, crashes with startup
//! reconciliation, fetches, previews from other devices and originals never stored left where they
//! are confirmed, the recycle bin (trash, permanent deletion, restore) and its sync,
//! confirmations expiring, and optionally one app device losing its disk. The decisions are the
//! production functions of `offload.rs` and `rules.rs` (the recycle-bin register), compiled from
//! the source tree by this crate; only the plumbing around them is modelled here.
//!
//! Run optimized (the larger configurations visit millions of states):
//!   cargo test --release --manifest-path core/verification/Cargo.toml --test offload_explore -- --nocapture
//!
//! The model allows *more* than the apps will: any device may ask `Have` in any role, and a role
//! switch ignores the "two other full apps or a server" gate (that gate is a usability check made
//! with possibly stale knowledge of the peers, not a safety measure). Safety shown for the larger
//! set of behaviours holds for the apps' smaller one.
//!
//! A request and its answer are one step, the answer then in flight until delivered or lost. This
//! loses nothing for the production rules: a request sent before the asker switched would carry
//! the old epoch, and an answer to an old epoch never counts (epochs only grow).
//!
//! One media is enough: every rule is per media except the role switch, which is per device and
//! modelled. Parameters bound the run (role switches per device, recycle-bin actions, answers in
//! flight), so the state space is finite and explored completely, not to a depth.
//!
//! Checked in every state:
//!  * S1: if the recycle-bin registers of all devices merged say the media is live, some device
//!    has its original;
//!  * S3: a `Full` device is never `Marked` or `Offloaded`;
//!  * the residency matches the disk: `Present` ⇒ file, `Offloaded`/`Wanted`/`Purged` ⇒ no file;
//!  * L1 (bounded, as enabledness): a live media wanted or offloaded somewhere can be fetched.
//!
//! Lost disks are outside the model (plan §0.1): sync and merging are checked with every device
//! keeping its files. `k = 2` is a margin against a lost disk, not a proven guarantee; the one test
//! that loses a disk only shows that the copies rule is what the margin rests on.
//!
//! And the explorer can fail: each `*_is_caught` test weakens one rule and expects a violation.
use std::collections::{HashMap, HashSet};
use tl_core_verification::offload::*;
use tl_core_verification::rules::{merge_trash, trash_step, TrashAction, TrashReg, LIVE, PURGED};

#[derive(Clone, Copy)]
struct Rules {
    confirmation_valid: fn(&Confirmation, u32, Role, u32, u64) -> bool,
    enough: fn(&[(u8, DeviceKind)]) -> bool,
    restore_allowed: fn(Residency, bool) -> bool,
    answer_have: fn(Role, Residency, bool) -> bool,
    may_remove: fn(Role, Residency, bool, bool, bool) -> bool,
    may_leave: fn(Role, Residency, bool, bool, bool) -> bool,
}

const PRODUCTION: Rules = Rules {
    confirmation_valid,
    enough: enough_copies::<u8>,
    restore_allowed,
    answer_have,
    may_remove: may_remove_original,
    may_leave: may_leave_elsewhere,
};

#[derive(Clone, Copy)]
struct Bounds {
    switches: u8, bin_actions: u8, in_flight: usize, disk_losses: u8, max_states: usize,
    /// A device without the original has no preview either until one arrives (or the original).
    /// Off: every device always has one, which allows more, with fewer states.
    previews: bool,
}

/// Two devices: three role switches each (Full → Offloading → Full → Offloading), four
/// recycle-bin actions, two answers in flight.
const BOUNDS: Bounds = Bounds { switches: 3, bin_actions: 4, in_flight: 2, disk_losses: 0, max_states: 60_000_000, previews: false };
/// Three devices: two switches each, three recycle-bin actions, two answers in flight.
const THREE: Bounds = Bounds { switches: 2, bin_actions: 3, ..BOUNDS };
/// Three devices where one more thing varies (previews, a lost disk).
const SMALL: Bounds = Bounds { bin_actions: 2, ..THREE };
const MAX_DEVICES: usize = 3;
/// Epochs a confirmation can carry: 0..=switches (at most 3), and incarnations: 0..=bin actions
/// (at most 4); see `conf_bit` (3 devices × 4 × 5 bits).
const EPOCHS: u32 = 4;
const INCS: u32 = 5;

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Debug)]
struct Dev {
    role: Role,
    /// Bumped by every role switch, so it also counts the switches made.
    epoch: u8,
    res: Residency,
    file: bool,
    preview: bool,
    /// The recycle-bin register (incarnation, state, clock), small enough for the bounds.
    trash: (u8, u8, u8),
    /// Confirmations received, one bit per (from, epoch it was asked in, incarnation it was given for).
    confs: u64,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Debug)]
struct Answer { asker: u8, from: u8, epoch: u8, inc: u8, yes: bool }

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Debug)]
struct State {
    devs: [Dev; MAX_DEVICES],
    /// Answers in flight, sorted, `None` last.
    msgs: [Option<Answer>; 2],
    clock: u8,
    losses: u8,
    /// Some device relies on the others' originals: it removed its own, or left one there.
    removed: bool,
}

fn conf_bit(from: usize, epoch: u8, inc: u8) -> u64 { 1 << ((from as u32 * EPOCHS + epoch as u32) * INCS + inc as u32) }
fn reg(t: (u8, u8, u8)) -> TrashReg { TrashReg { inc: t.0 as u32, state: t.1, hlc: t.2 as u64 } }
fn tup(r: TrashReg) -> (u8, u8, u8) { (r.inc as u8, r.state, r.hlc as u8) }

impl State {
    fn add_msg(&mut self, a: Answer) {
        let mut v: Vec<Answer> = self.msgs.iter().flatten().copied().collect();
        if v.contains(&a) { return; }
        v.push(a);
        v.sort();
        self.msgs = [v.first().copied(), v.get(1).copied()];
    }
    fn remove_msg(&mut self, a: Answer) {
        let v: Vec<Answer> = self.msgs.iter().flatten().copied().filter(|m| *m != a).collect();
        self.msgs = [v.first().copied(), v.get(1).copied()];
    }
}

struct Model {
    kinds: Vec<DeviceKind>,
    rules: Rules,
    bounds: Bounds,
    /// Forget confirmations whose epoch or incarnation is behind this device's: under the
    /// production rules they can never count again (both only grow). Off for weakened rules.
    forget_dead: bool,
}

impl Model {
    fn n(&self) -> usize { self.kinds.len() }

    fn valid_confs(&self, d: &Dev) -> Vec<(u8, DeviceKind)> {
        let mut v = Vec::new();
        for f in 0..self.n() {
            for e in 0..EPOCHS as u8 {
                for inc in 0..INCS as u8 {
                    let c = Confirmation { asked_in_epoch: e as u32, incarnation: inc as u32, confirmer_last_seen_ms: 0 };
                    if d.confs & conf_bit(f, e, inc) != 0 && (self.rules.confirmation_valid)(&c, d.epoch as u32, d.role, d.trash.0 as u32, 0) {
                        v.push((f as u8, self.kinds[f]));
                    }
                }
            }
        }
        v
    }
    fn removal_allowed(&self, d: &Dev) -> bool {
        (self.rules.may_remove)(d.role, d.res, (self.rules.enough)(&self.valid_confs(d)), d.preview, false)
    }
    fn leaving_allowed(&self, d: &Dev) -> bool {
        d.trash.1 == LIVE && (self.rules.may_leave)(d.role, d.res, (self.rules.enough)(&self.valid_confs(d)), d.preview, false)
    }

    /// Applies the recycle-bin register a device now holds to its residency.
    fn apply_trash(&self, d: &mut Dev) {
        if d.trash.1 == PURGED {
            if let Some(r) = residency_next(d.res, ResEvent::Purge) { d.res = r; d.file = false; d.preview = !self.bounds.previews; }
        } else if let Some(r) = residency_next(d.res, ResEvent::Revive) {
            d.res = r;
        }
    }

    fn successors(&self, s: &State, out: &mut Vec<(String, State)>) {
        out.clear();
        let n = self.n();
        for i in 0..n {
            let d = s.devs[i];
            // role switch (the gate is not modelled: see the header)
            if d.epoch < self.bounds.switches {
                let wanted = if d.role == Role::Full { Role::Offloading } else { Role::Full };
                if let Some((r, e)) = role_switch(d.role, wanted, d.epoch as u32, usize::MAX, true) {
                    let mut t = *s;
                    let x = &mut t.devs[i];
                    x.role = r;
                    x.epoch = e as u8;
                    if r == Role::Full {
                        // switching off: a pending removal is cancelled, offloaded media come back
                        if x.res == Residency::Marked { x.res = if x.file { Residency::Present } else { Residency::Offloaded }; }
                        if let Some(r) = residency_next(x.res, ResEvent::Requeue) { x.res = r; }
                    }
                    out.push((format!("dev{i} switches to {r:?}"), t));
                }
            }
            // ask another device whether it holds the original; its answer is then in flight
            if s.msgs.iter().flatten().count() < self.bounds.in_flight {
                for j in (0..n).filter(|&j| j != i) {
                    let r = s.devs[j];
                    let yes = (self.rules.answer_have)(r.role, r.res, r.file);
                    // a "no" changes nothing when delivered or lost: it is not put in flight
                    if !yes { continue; }
                    let mut t = *s;
                    t.add_msg(Answer { asker: i as u8, from: j as u8, epoch: d.epoch, inc: r.trash.0, yes });
                    if t != *s { out.push((format!("dev{i} asks dev{j}, answer {yes}"), t)); }
                }
            }
            // removal: decide (commit the mark), remove the file, commit the result
            if self.removal_allowed(&d) {
                let mut t = *s;
                t.devs[i].res = residency_next(d.res, ResEvent::Mark).unwrap();
                out.push((format!("dev{i} marks"), t));
            }
            if d.res == Residency::Marked && d.file {
                let mut t = *s;
                t.devs[i].file = false;
                t.removed = true;
                out.push((format!("dev{i} removes the file"), t));
            }
            if d.res == Residency::Marked && !d.file {
                let mut t = *s;
                t.devs[i].res = residency_next(d.res, ResEvent::Removed).unwrap();
                out.push((format!("dev{i} commits offloaded"), t));
            }
            // a preview from a device that has the original or a preview
            if d.res == Residency::Wanted && !d.preview && (0..n).any(|j| j != i && s.devs[j].res != Residency::Purged && (s.devs[j].file || s.devs[j].preview)) {
                let mut t = *s;
                t.devs[i].preview = true;
                out.push((format!("dev{i} receives a preview"), t));
            }
            // an original never stored here (or lost) stays where it is confirmed
            if self.leaving_allowed(&d) {
                let mut t = *s;
                t.devs[i].res = residency_next(d.res, ResEvent::LeaveElsewhere).unwrap();
                t.removed = true;
                out.push((format!("dev{i} leaves the original elsewhere"), t));
            }
            // crash and restart: answers to this device are lost, the disk is reconciled
            {
                let file = if d.file { FileState::Good } else { FileState::Absent };
                let (r, a) = reconcile(d.res, file, self.removal_allowed(&d));
                let mut t = *s;
                t.devs[i].res = r;
                if a == FileAction::Remove { if t.devs[i].file { t.removed = true; } t.devs[i].file = false; }
                for m in s.msgs.iter().flatten() { if m.asker as usize == i { t.remove_msg(*m); } }
                if t != *s { out.push((format!("dev{i} crashes and restarts"), t)); }
            }
            // fetch the original from a device that has the file
            if matches!(d.res, Residency::Wanted | Residency::Offloaded) && d.trash.1 != PURGED {
                for j in (0..n).filter(|&j| j != i) {
                    if s.devs[j].file && s.devs[j].res != Residency::Purged {
                        let mut t = *s;
                        t.devs[i].file = true;
                        t.devs[i].preview = true;
                        t.devs[i].res = residency_next(d.res, ResEvent::Arrived).unwrap();
                        out.push((format!("dev{i} fetches from dev{j}"), t));
                    }
                }
            }
            // recycle bin
            if s.clock < self.bounds.bin_actions {
                for (a, ok) in [(TrashAction::Trash, true), (TrashAction::Purge, true), (TrashAction::Restore, (self.rules.restore_allowed)(d.res, d.file))] {
                    if !ok { continue; }
                    if let Some(r) = trash_step(reg(d.trash), a, s.clock as u64 + 1) {
                        let mut t = *s;
                        t.clock += 1;
                        // the clock only breaks ties between registers of the same incarnation and
                        // state, which mean the same to residency: it is not kept
                        t.devs[i].trash = (r.inc as u8, r.state, 0);
                        self.apply_trash(&mut t.devs[i]);
                        out.push((format!("dev{i} {a:?}"), t));
                    }
                }
            }
            for j in (0..n).filter(|&j| j != i) {
                // recycle-bin sync i → j
                let merged = tup(merge_trash(reg(s.devs[j].trash), reg(d.trash)));
                if merged != s.devs[j].trash {
                    let mut t = *s;
                    t.devs[j].trash = merged;
                    self.apply_trash(&mut t.devs[j]);
                    out.push((format!("bin dev{i} → dev{j}"), t));
                }
                // dev j not seen for too long: its confirmations stop counting on dev i
                let mask: u64 = (0..EPOCHS as u8).flat_map(|e| (0..INCS as u8).map(move |inc| conf_bit(j, e, inc))).sum();
                if d.confs & mask != 0 {
                    let mut t = *s;
                    t.devs[i].confs &= !mask;
                    out.push((format!("dev{i} stops counting dev{j}"), t));
                }
            }
            // one app device loses its disk
            if s.losses < self.bounds.disk_losses && self.kinds[i] == DeviceKind::App && d.file {
                let mut t = *s;
                let x = &mut t.devs[i];
                x.file = false;
                x.confs = 0;
                if matches!(x.res, Residency::Present | Residency::Marked) { x.res = Residency::Wanted; }
                t.losses += 1;
                out.push((format!("dev{i} loses its disk"), t));
            }
        }
        for m in s.msgs.iter().flatten() {
            let mut t = *s;
            t.remove_msg(*m);
            out.push((format!("dev{}'s answer to dev{} is lost", m.from, m.asker), t));
            if m.yes { t.devs[m.asker as usize].confs |= conf_bit(m.from as usize, m.epoch, m.inc); }
            out.push((format!("dev{} receives dev{}'s answer {}", m.asker, m.from, m.yes), t));
        }
    }

    fn violation(&self, s: &State) -> Option<String> {
        let devs = &s.devs[..self.n()];
        let joined = devs.iter().fold(TrashReg::default(), |a, d| merge_trash(a, reg(d.trash)));
        let counts = s.losses == 0 || s.removed;
        if joined.state != PURGED && !devs.iter().any(|d| d.file) && counts {
            return Some("S1: a live media has no original anywhere".into());
        }
        for (i, d) in devs.iter().enumerate() {
            if d.role == Role::Full && matches!(d.res, Residency::Marked | Residency::Offloaded) {
                return Some(format!("S3: full dev{i} is {:?}", d.res));
            }
            let ok = match d.res {
                Residency::Present => d.file,
                Residency::Offloaded | Residency::Wanted | Residency::Purged => !d.file,
                Residency::Marked => true,
            };
            if d.res == Residency::Offloaded && !d.preview { return Some(format!("S6: dev{i} is offloaded without a preview")); }
            if !ok { return Some(format!("disk: dev{i} is {:?} with file={}", d.res, d.file)); }
            if matches!(d.res, Residency::Offloaded | Residency::Wanted) && d.trash.1 != PURGED && joined.state != PURGED && counts
                && !devs.iter().enumerate().any(|(j, e)| j != i && e.file && e.res != Residency::Purged) {
                return Some(format!("L1: dev{i} cannot fetch its original"));
            }
        }
        None
    }

    /// The same state with devices of the same kind renamed: the smallest of all renamings, so
    /// states that differ only by which of two identical devices did what are visited once.
    fn canonical(&self, s: &State) -> State {
        let n = self.n();
        let perms: &[[usize; 3]] = if n == 3 { &[[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] } else { &[[0, 1, 2], [1, 0, 2]] };
        let mut s = *s;
        if self.forget_dead {
            for d in s.devs.iter_mut() {
                for f in 0..MAX_DEVICES { for e in 0..EPOCHS as u8 { for inc in 0..INCS as u8 {
                    if e < d.epoch || inc < d.trash.0 { d.confs &= !conf_bit(f, e, inc); }
                } } }
            }
        }
        let s = &s;
        let mut best = *s;
        for p in perms {
            // p[new] = old; a renaming must keep every device's kind
            if (0..n).any(|k| self.kinds[p[k]] != self.kinds[k]) { continue; }
            let mut inv = [0usize; 3];
            for k in 0..n { inv[p[k]] = k; }
            let mut t = *s;
            for k in 0..n {
                let mut d = s.devs[p[k]];
                let mut c = 0u64;
                for f in 0..n { for e in 0..EPOCHS as u8 { for inc in 0..INCS as u8 {
                    if d.confs & conf_bit(f, e, inc) != 0 { c |= conf_bit(inv[f], e, inc); }
                } } }
                d.confs = c;
                t.devs[k] = d;
            }
            t.msgs = [None, None];
            for m in s.msgs.iter().flatten() { t.add_msg(Answer { asker: inv[m.asker as usize] as u8, from: inv[m.from as usize] as u8, ..*m }); }
            if t < best { best = t; }
        }
        best
    }

    /// Breadth-first over every reachable state (up to renaming identical devices); the number
    /// of states, or the shortest trace to a violation. The first pass keeps only the visited
    /// set; a violation is traced by a second pass that also keeps parents.
    fn explore(&self, init: State) -> Result<usize, Vec<String>> {
        let init = self.canonical(&init);
        let mut seen: HashSet<State> = HashSet::new();
        seen.insert(init);
        let (mut layer, mut next) = (vec![init], Vec::new());
        let mut succ = Vec::new();
        let mut found = false;
        'bfs: while !layer.is_empty() {
            for s in layer.drain(..) {
                if self.violation(&s).is_some() { found = true; break 'bfs; }
                self.successors(&s, &mut succ);
                for (_, t) in succ.drain(..) {
                    let t = self.canonical(&t);
                    if seen.insert(t) { next.push(t); }
                }
                assert!(seen.len() <= self.bounds.max_states, "more than {} states: lower the bounds", self.bounds.max_states);
            }
            std::mem::swap(&mut layer, &mut next);
        }
        if !found { return Ok(seen.len()); }
        drop(seen);
        let mut parent: HashMap<State, State> = HashMap::new();
        let mut q = std::collections::VecDeque::from([init]);
        parent.insert(init, init);
        while let Some(s) = q.pop_front() {
            if let Some(v) = self.violation(&s) {
                let mut chain = vec![s];
                while parent[chain.last().unwrap()] != *chain.last().unwrap() { chain.push(parent[chain.last().unwrap()]); }
                chain.reverse();
                let mut trace = Vec::new();
                for w in chain.windows(2) {
                    self.successors(&w[0], &mut succ);
                    trace.push(succ.iter().find(|(_, t)| self.canonical(t) == w[1]).map(|(what, _)| what.clone()).unwrap_or_default());
                }
                trace.push(v);
                return Err(trace);
            }
            self.successors(&s, &mut succ);
            for (_, t) in succ.drain(..) {
                let t = self.canonical(&t);
                if !parent.contains_key(&t) { parent.insert(t, s); q.push_back(t); }
            }
        }
        unreachable!("the second pass finds what the first found")
    }
}

/// Every device starts `Full`; `holders` say which have the original (the rest still want it).
fn run(kinds: &[DeviceKind], holders: &[bool], rules: Rules, bounds: Bounds) -> Result<usize, Vec<String>> {
    assert!(kinds.len() == holders.len() && kinds.len() <= MAX_DEVICES && (bounds.switches as u32) < EPOCHS && (bounds.bin_actions as u32) < INCS);
    let blank = Dev { role: Role::Full, epoch: 0, res: Residency::Purged, file: false, preview: true, trash: (0, 0, 0), confs: 0 };
    let mut devs = [blank; MAX_DEVICES];
    for (d, &h) in devs.iter_mut().zip(holders) {
        *d = Dev { res: if h { Residency::Present } else { Residency::Wanted }, file: h, preview: h || !bounds.previews, ..blank };
    }
    let production = std::ptr::eq(rules.confirmation_valid as *const (), PRODUCTION.confirmation_valid as *const ());
    let m = Model { kinds: kinds.to_vec(), rules, bounds, forget_dead: production };
    m.explore(State { devs, msgs: [None, None], clock: 0, losses: 0, removed: false })
}

fn ok(kinds: &[DeviceKind], holders: &[bool], bounds: Bounds) {
    let t = std::time::Instant::now();
    match run(kinds, holders, PRODUCTION, bounds) {
        Ok(states) => eprintln!("{kinds:?} holders {holders:?} losses {}: {states} states, no violation ({:.1?})", bounds.disk_losses, t.elapsed()),
        Err(trace) => panic!("violation:\n  {}", trace.join("\n  ")),
    }
}

fn caught(kinds: &[DeviceKind], holders: &[bool], rules: Rules, bounds: Bounds, expect: &str) {
    match run(kinds, holders, rules, bounds) {
        Ok(states) => panic!("the weakened rule was not caught ({states} states)"),
        Err(trace) => {
            eprintln!("caught:\n  {}", trace.join("\n  "));
            assert!(trace.last().unwrap().starts_with(expect), "expected {expect}");
        }
    }
}

use DeviceKind::{App, Server};

#[test]
fn two_servers() { ok(&[Server, Server], &[true, true], BOUNDS); }

#[test]
fn app_and_server() { ok(&[App, Server], &[true, true], BOUNDS); }

#[test]
fn app_and_server_new_import_on_the_app() { ok(&[App, Server], &[true, false], BOUNDS); }

#[test]
fn three_apps() { ok(&[App, App, App], &[true, true, true], THREE); }

#[test]
fn three_apps_new_import_on_one() { ok(&[App, App, App], &[true, false, false], THREE); }

#[test]
fn two_apps_and_a_server() { ok(&[App, App, Server], &[true, true, true], THREE); }

#[test]
fn two_apps_and_a_server_new_import_on_an_app() { ok(&[App, App, Server], &[true, false, false], THREE); }

/// Devices that never had the original, and get its preview first.
#[test]
fn a_server_that_never_stored_it() { ok(&[Server, Server], &[true, false], Bounds { previews: true, ..BOUNDS }); }

#[test]
fn an_app_that_never_stored_it() { ok(&[App, Server], &[false, true], Bounds { previews: true, ..BOUNDS }); }

#[test]
fn an_app_that_never_stored_what_two_apps_keep() { ok(&[App, App, App], &[true, true, false], Bounds { previews: true, ..SMALL }); }

/// The same with one of the apps losing its disk: another original is left.
#[test]
fn leaving_it_elsewhere_survives_a_lost_disk() { ok(&[App, App, App], &[true, true, false], Bounds { disk_losses: 1, bin_actions: 1, ..THREE }); }

/// k = 2 is what lets an account lose one app device's disk without losing an offloaded original.
// ---- the explorer can fail: each weakened rule must be caught ----

/// Without the epoch clause, two devices that confirmed to each other before switching both delete.
#[test]
fn confirmations_from_before_the_switch_are_caught() {
    fn stale_ok(c: &Confirmation, _epoch: u32, role: Role, inc: u32, _now: u64) -> bool { role == Role::Offloading && c.incarnation == inc }
    caught(&[Server, Server], &[true, true], Rules { confirmation_valid: stale_ok, ..PRODUCTION }, BOUNDS, "S1");
}

/// Without the incarnation clause, a "yes" from before a restore lets the restored media lose its
/// last original to a concurrent permanent deletion (the case this explorer first found).
#[test]
fn confirmations_from_before_a_restore_are_caught() {
    fn any_inc(c: &Confirmation, epoch: u32, role: Role, _inc: u32, _now: u64) -> bool { role == Role::Offloading && c.asked_in_epoch == epoch }
    caught(&[App, Server], &[true, true], Rules { confirmation_valid: any_inc, ..PRODUCTION }, BOUNDS, "S1");
}

/// Restoring where the original is not: the restore beats the purge and nobody has the file.
#[test]
fn restore_without_the_original_is_caught() {
    fn anywhere(_: Residency, _: bool) -> bool { true }
    caught(&[App, Server], &[true, true], Rules { restore_allowed: anywhere, ..PRODUCTION }, BOUNDS, "S1");
}

/// With k = 1 for apps, one lost disk can take the only remaining original.
#[test]
fn one_app_copy_is_caught_with_a_lost_disk() {
    fn one(v: &[(u8, DeviceKind)]) -> bool { !v.is_empty() }
    caught(&[App, App, App], &[true, true, true], Rules { enough: one, ..PRODUCTION }, Bounds { disk_losses: 1, ..THREE }, "S1");
}

/// An offloading device that answers yes lets two offloading devices rely on each other.
#[test]
fn answers_from_offloading_devices_are_caught() {
    fn any_role(_: Role, res: Residency, file: bool) -> bool { res == Residency::Present && file }
    caught(&[Server, Server], &[true, true], Rules { answer_have: any_role, ..PRODUCTION }, BOUNDS, "S1");
}

/// Removal without enough confirmations.
#[test]
fn removal_without_confirmations_is_caught() {
    fn careless(role: Role, res: Residency, _enough: bool, p: bool, l: bool) -> bool { may_remove_original(role, res, true, p, l) }
    caught(&[App, App], &[true, true], Rules { may_remove: careless, ..PRODUCTION }, BOUNDS, "S1");
}

/// Leaving an original never stored here to other devices without enough confirmations: the one
/// device that has it loses its disk, though this one counted it as safe elsewhere.
#[test]
fn leaving_elsewhere_without_confirmations_is_caught() {
    fn careless(role: Role, res: Residency, _enough: bool, p: bool, l: bool) -> bool { may_leave_elsewhere(role, res, true, p, l) }
    caught(&[App, App, App], &[true, false, false], Rules { may_leave: careless, ..PRODUCTION }, Bounds { disk_losses: 1, previews: true, ..SMALL }, "S1");
}

/// A full device that leaves originals elsewhere no longer keeps everything, as it tells others.
#[test]
fn leaving_elsewhere_by_a_full_device_is_caught() {
    fn any_role(_: Role, res: Residency, _enough: bool, p: bool, l: bool) -> bool { may_leave_elsewhere(Role::Offloading, res, true, p, l) }
    caught(&[App, Server], &[false, true], Rules { may_leave: any_role, ..PRODUCTION }, Bounds { previews: true, ..BOUNDS }, "S3");
}

/// Leaving one elsewhere before its preview arrived: nothing could be shown.
#[test]
fn leaving_elsewhere_without_a_preview_is_caught() {
    fn blind(role: Role, res: Residency, enough: bool, _p: bool, l: bool) -> bool { may_leave_elsewhere(role, res, enough, true, l) }
    caught(&[App, Server], &[false, true], Rules { may_leave: blind, ..PRODUCTION }, Bounds { previews: true, ..BOUNDS }, "S6");
}

/// S3 rests on two clauses: removal needs role `Offloading`, and confirmations count only in it.
/// Dropping one alone changes nothing (a full device then has no valid confirmations, or is not
/// allowed to use them); dropping both lets a full device remove, which S3 catches.
#[test]
fn removal_by_a_full_device_is_caught() {
    fn any_role(_: Role, res: Residency, enough: bool, p: bool, l: bool) -> bool { may_remove_original(Role::Offloading, res, enough, p, l) }
    fn any_role_ok(c: &Confirmation, epoch: u32, _: Role, inc: u32, now: u64) -> bool { confirmation_valid(c, epoch, Role::Offloading, inc, now) }
    caught(&[App, Server], &[true, true], Rules { may_remove: any_role, confirmation_valid: any_role_ok, ..PRODUCTION }, BOUNDS, "S3");
}
