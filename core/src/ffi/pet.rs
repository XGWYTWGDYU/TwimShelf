//! The mascot (see `pet`).
use super::*;

fn pet<'a>(p: *mut crate::pet::Pet) -> Option<&'a mut crate::pet::Pet> { unsafe { p.as_mut() } }

#[no_mangle]
pub extern "C" fn tl_pet_new(seed: u64) -> *mut crate::pet::Pet { Box::into_raw(Box::new(crate::pet::Pet::new(seed))) }

#[no_mangle]
pub extern "C" fn tl_pet_free(p: *mut crate::pet::Pet) { if !p.is_null() { guard((), || drop(unsafe { Box::from_raw(p) })) } }

#[no_mangle]
pub extern "C" fn tl_pet_set_bounds(p: *mut crate::pet::Pet, width: f64, height: f64, margin_right: f64, margin_bottom: f64) {
    guard((), || if let Some(e) = pet(p) { e.set_bounds(width, height, margin_right, margin_bottom) })
}

#[no_mangle]
pub extern "C" fn tl_pet_pointer(p: *mut crate::pet::Pet, x: f64, y: f64) { guard((), || if let Some(e) = pet(p) { e.pointer_moved(x, y) }) }

#[no_mangle]
pub extern "C" fn tl_pet_pointer_gone(p: *mut crate::pet::Pet) { guard((), || if let Some(e) = pet(p) { e.pointer_gone() }) }

/// Whether a point is on it (a front end takes the tap there, and lets others through).
#[no_mangle]
pub extern "C" fn tl_pet_hit(p: *mut crate::pet::Pet, x: f64, y: f64) -> bool { guard(false, || pet(p).map_or(false, |e| e.hit(x, y))) }

#[no_mangle]
pub extern "C" fn tl_pet_tap(p: *mut crate::pet::Pet, x: f64, y: f64) -> bool { guard(false, || pet(p).map_or(false, |e| e.tap(x, y))) }

/// Advances `dt` seconds and writes the picture: x, y, w, h, ARGB (five doubles per rectangle,
/// back to front), at most `capacity` rectangles. Returns how many there are.
#[no_mangle]
pub extern "C" fn tl_pet_tick(p: *mut crate::pet::Pet, dt: f64, buffer: *mut f64, capacity: u64) -> u64 {
    guard(0, || {
        let Some(e) = pet(p) else { return 0 };
        e.tick(dt);
        let mut rects = Vec::with_capacity(64);
        e.draw(&mut rects);
        if !buffer.is_null() {
            let n = rects.len().min(usize::try_from(capacity).unwrap_or(usize::MAX));
            let out = unsafe { std::slice::from_raw_parts_mut(buffer, n * 5) };
            for (i, r) in rects.iter().take(n).enumerate() {
                out[i * 5..i * 5 + 5].copy_from_slice(&[r.x, r.y, r.w, r.h, r.color as f64]);
            }
        }
        rects.len() as u64
    })
}
