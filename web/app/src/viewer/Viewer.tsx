// The media viewer over the whole window (MacPhotoView.swift): ← → (or the round arrow buttons,
// or a sideways two-finger swipe) go through every photo and video of the list it was opened
// from; double-click or pinch zooms a photo; Esc or ✕ closes; Share and ⌘C hand the file on.
//
// The pages lie side by side in a strip (the current one and both neighbours, made ahead): a swipe
// moves the strip with the fingers, so the next photo comes in beside this one, and on release the
// strip settles on the nearest page, carried on by the swipe. Over the media: back at the top left;
// its tags, favorite and share at the top right; at the bottom left the post's author and text, and
// where the media is among its post's; a video's bar at the bottom centre. Over a playing video all
// of them go when the mouse rests. T opens the tags beside the media, which makes room for them;
// while they are open no page is turned.
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, Share, Star, Tag } from 'lucide-react';
import { L, store, type FeedItem, type TagView } from '@twimshelf/core';
import { action } from '../lib/actions';
import { useStore } from '../lib/hooks';
import { libraryChanged, libraryVersion } from '../lib/library';
import { copyMedia, shareMenu } from '../lib/share';
import { openMenuBelow } from '../components/Menu';
import { ensureOriginal, mediaViewPath } from '../lib/offload';
import { core } from '../lib/core';
import { PhotoPage, previewOf, type PhotoHandle } from './PhotoPage';
import { Player, type PlayerHandle } from './Player';
import { Caption, captionShows } from './Caption';
import { PostStrip } from './PostStrip';
import { readTags, TagsPanel } from './TagsPanel';
import { barWidth, canTurnPages, controlsStay, escapeCloses, postRange, REST_AFTER_MS, stripKind, tagsWidth, textPlace } from './rules';
import { WheelStream } from '../lib/wheelGesture';
import { animateViewer, fitMedia, intersect, type ViewerSource } from './transition';
import './Viewer.css';

interface ViewerOptions {
  source?: ViewerSource;
  /** The media on screen, each time it is another: the page behind brings it on screen too, so
   *  that closing goes back to where it is. */
  onShow?: (item: FeedItem) => void;
  squarePreview?: string;
  onClose?: (last: FeedItem) => void;
}

const viewer = store<({ items: FeedItem[]; index: number } & ViewerOptions) | null>(null);

/** Opens the viewer on `items[index]`; `source` resolves a thumbnail's current position. */
export function openViewer(items: FeedItem[], index: number, options?: ViewerOptions): void {
  if (items.length && !viewer.get()) viewer.set({ items, index: Math.max(0, Math.min(index, items.length - 1)), ...options });
}
export const viewerOpen = () => viewer.get() != null;
/** Closes the viewer immediately without a zoom-out animation (e.g. switching sidebar items). */
export function closeViewerImmediately(): void {
  const v = viewer.get();
  if (!v) return;
  viewer.set(null);
  v.onClose?.(v.items[v.index]);
}
/** Whether the viewer covers the content pane (inline videos stop under it). */
export const viewerState = viewer;

export function ViewerHost() {
  const v = useStore(viewer);
  if (!v) return null;
  return <Viewer {...v} onClose={(last) => {
    if (viewer.get() !== v) return;
    viewer.set(null);
    v.onClose?.(last);
  }} />;
}

const GAP = 40;
/** The controls' distance from the window's edges, and the video bar's height. */
const EDGE = 20, BAR = 48, BAR_DRAGGED = 66;
const reducedMotion = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

function Viewer({ items, index: start, source, squarePreview, onShow, onClose }: {
  items: FeedItem[];
  index: number;
  source?: ViewerSource;
  onShow?: (item: FeedItem) => void;
  squarePreview?: string;
  onClose: (last: FeedItem) => void;
}) {
  const box = useRef<HTMLDivElement>(null);
  const surface = useRef<HTMLDivElement>(null);
  const animations = useRef<Animation[]>([]);
  const closing = useRef(false);
  const currentPage = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ w: window.innerWidth, h: window.innerHeight });
  const [index, setIndex] = useState(start);
  const [offset, setOffset] = useState(0);
  const [resting, setResting] = useState(false);
  const [playing, setPlaying] = useState(false);
  const [textOpen, setTextOpen] = useState(false);
  const [scrubbing, setScrubbing] = useState(false);
  // moved away from the media it opened on: no video resumes any more, each starts from its beginning
  const leftStart = useRef(false);
  if (index !== start) leftStart.current = true;
  const [favOverrides, setFavOverrides] = useState<Map<string, boolean>>(() => new Map());
  const photos = useRef(new Map<number, PhotoHandle | null>());
  const player = useRef<PlayerHandle | null>(null);
  const item = items[index];
  const isFav = (it: FeedItem) => favOverrides.get(it.media_id) ?? Boolean(it.favorite);
  const toggleFavorite = useCallback(async () => {
    const it = items[st.current.index];
    if (!it) return;
    const next = !(favOverrides.get(it.media_id) ?? Boolean(it.favorite));
    setFavOverrides((prev) => new Map(prev).set(it.media_id, next));
    try {
      await action(next ? 'favorite' : 'unfavorite', { media: [it.media_id] });
      libraryChanged();
    } catch {
      setFavOverrides((prev) => new Map(prev).set(it.media_id, !next));
    }
  }, [items, favOverrides]);
  // ── the tags beside the media: how far out they are (0…1), the media keeps the rest ──
  const [tagsOpen, setTagsOpen] = useState(false);
  const [tagsOut, setTagsOut] = useState(0);
  const tagsW = tagsWidth(size.w);
  const mediaW = Math.round(size.w - tagsW * tagsOut);
  const stride = mediaW + GAP;
  const st = useRef({ index, offset, stride, tagsOpen });
  st.current = { index, offset, stride, tagsOpen };

  const mediaFrame = useCallback((media: FeedItem) => {
    const bounds = box.current!.getBoundingClientRect();
    const page = currentPage.current;
    const photo = page?.querySelector('.photo-frame');
    if (photo) return intersect(photo.getBoundingClientRect(), bounds);
    const video = page?.querySelector('video');
    return intersect(fitMedia(video?.getBoundingClientRect() ?? bounds,
      video?.videoWidth || media.size?.[0] || 0, video?.videoHeight || media.size?.[1] || 0), bounds);
  }, []);
  const cancelTransition = useCallback(() => {
    for (const animation of animations.current) {
      animation.onfinish = null;
      animation.cancel();
    }
    animations.current = [];
  }, []);

  useEffect(() => {
    box.current?.focus();
  }, []);
  useLayoutEffect(() => {
    const el = box.current!;
    const measure = () => setSize({ w: el.clientWidth, h: el.clientHeight });
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);
  useLayoutEffect(() => {
    const first = items[start];
    const [animation] = animations.current = animateViewer(surface.current!, mediaFrame(first), source?.(first.media_id), true);
    animation.onfinish = cancelTransition;
    return cancelTransition;
  }, [items, start, source, mediaFrame, cancelTransition]);
  // (the one it opened on is where it is already)
  useEffect(() => { if (item && leftStart.current) onShow?.(item); }, [item, onShow]);

  // ── the strip's motion, frame by frame (a new swipe can catch a page mid-way) ──
  const motion = useRef<{ from: number; to: number; start: number; duration: number; done: () => void } | null>(null);
  const raf = useRef(0);
  const animate = useCallback((to: number, duration: number, done: () => void) => {
    motion.current = { from: st.current.offset, to, start: performance.now(), duration: duration * 1000, done };
    cancelAnimationFrame(raf.current);
    const tick = (now: number) => {
      const m = motion.current;
      if (!m) return;
      const t = Math.min(1, (now - m.start) / m.duration);
      const e = 1 - Math.pow(1 - t, 3);
      const o = m.from + (m.to - m.from) * e;
      st.current.offset = o;
      setOffset(o);
      if (t >= 1) { motion.current = null; m.done(); return; }
      raf.current = requestAnimationFrame(tick);
    };
    raf.current = requestAnimationFrame(tick);
  }, []);
  const finishMotion = useCallback(() => {
    const m = motion.current;
    if (!m) return;
    motion.current = null;
    cancelAnimationFrame(raf.current);
    st.current.offset = m.to;
    setOffset(m.to);
    m.done();
  }, []);
  useEffect(() => () => cancelAnimationFrame(raf.current), []);

  /** The strip settled one page further (or back): that page is the current one now. */
  const commit = useCallback((d: number) => {
    const { index: i, stride: s } = st.current;
    if (d === 0 || !items[i + d]) { st.current.offset = 0; setOffset(0); return; }
    photos.current.get(i)?.reset();
    const o = st.current.offset + d * s;
    st.current = { ...st.current, index: i + d, offset: o };
    setIndex(i + d);
    setOffset(o);
    box.current?.focus();
  }, [items]);

  const bounce = useCallback((d: number) => animate(-d * 30, 0.12, () => animate(0, 0.22, () => {})), [animate]);
  const step = useCallback((d: number) => {
    if (closing.current || animations.current.length || !canTurnPages(st.current.tagsOpen)) return;
    finishMotion();
    if (!items[st.current.index + d]) { bounce(d); return; }
    animate(-d * st.current.stride, 0.3, () => commit(d));
  }, [items, animate, commit, bounce, finishMotion]);

  // ── two-finger swipes (wheel events from the trackpad; a mouse wheel's clicks are no swipe) ──
  const swipe = useRef<{ dx: number; dy: number; on: boolean; done: boolean; samples: { t: number; dx: number }[]; timer: number } | null>(null);
  const stream = useRef(new WheelStream());
  const settle = useCallback((v: number) => {
    const { offset: o, stride: s, index: i } = st.current;
    let d: number;
    if (Math.abs(v) > 350 && ((v < 0) === (o <= 0) || Math.abs(o) < s * 0.1)) d = v < 0 ? 1 : -1;
    else d = Math.round(-(o + v * 0.1) / s);
    d = Math.max(-1, Math.min(1, d));
    if (!items[i + d]) d = 0;
    const target = -d * s;
    const distance = Math.abs(target - o);
    const matched = Math.abs(v) > 1 ? (3 * distance) / Math.abs(v) : 0.3;
    animate(target, Math.min(0.38, Math.max(0.16, matched)), () => commit(d));
  }, [items, animate, commit]);

  /** The swipe ended (the events stopped, or new fingers came): the strip settles. */
  const endSwipe = useCallback(() => {
    const g = swipe.current;
    swipe.current = null;
    if (!g) return;
    window.clearTimeout(g.timer);
    if (!g.on || g.done) return;
    const span = g.samples.length > 1 ? Math.max(1000 / 60, g.samples[g.samples.length - 1].t - g.samples[0].t) : 1;
    const v = g.samples.length > 1 ? g.samples.reduce((a, b) => a + b.dx, 0) / (span / 1000) : 0;
    settle(Math.abs(v) < 50 ? 0 : v * 0.3);
  }, [settle]);

  const onWheel = useCallback((e: WheelEvent) => {
    // the tags and the open text scroll themselves
    if (!e.ctrlKey && (e.target as Element | null)?.closest?.('.viewer-tags, .caption-scroll')) return;
    e.preventDefault();
    if (closing.current || animations.current.length) return;
    const page = photos.current.get(st.current.index);
    // a pinch zooms the photo; a zoomed photo pans with two fingers
    if (e.ctrlKey) { page?.wheel(e); return; }
    if (page?.zoomed()) { page.wheel(e); return; }
    // a mouse wheel (whole lines) is no swipe
    if (e.deltaMode !== 0 || items.length < 2 || !canTurnPages(st.current.tagsOpen)) return;
    const now = performance.now();
    // a new gesture (also one that starts while the last one's momentum still runs) ends the last
    if (stream.current.next(e)) {
      endSwipe();
      // the momentum of a swipe that already turned the page moves nothing
      if (stream.current.momentum) return;
    }
    let s = swipe.current;
    if (!s) s = swipe.current = { dx: 0, dy: 0, on: false, done: false, samples: [], timer: 0 };
    window.clearTimeout(s.timer);
    s.timer = window.setTimeout(endSwipe, 90);
    if (s.done) return;
    // the events started shrinking: the fingers lifted and this is the trackpad's momentum. The
    // strip settles now with the fingers' speed (as on the Mac), the momentum moves nothing.
    if (s.on && stream.current.momentum) {
      const g = s;
      const span = g.samples.length > 1 ? Math.max(1000 / 60, g.samples[g.samples.length - 1].t - g.samples[0].t) : 1;
      const v = g.samples.length > 1 ? g.samples.reduce((a, b) => a + b.dx, 0) / (span / 1000) : 0;
      g.done = true;
      settle(v);
      return;
    }
    // with the fingers: the content follows them
    const dx = -e.deltaX, dy = -e.deltaY;
    if (!s.on) {
      s.dx += dx; s.dy += dy;
      if (!(Math.abs(s.dx) > 4 && Math.abs(s.dx) > Math.abs(s.dy) * 1.2)) return;
      // caught mid-way: the strip goes on from where it is
      motion.current = null;
      cancelAnimationFrame(raf.current);
      s.on = true;
      move(s.dx, now);
    } else if (dx !== 0) move(dx, now);
    function move(d: number, t: number) {
      const g = swipe.current!;
      g.samples.push({ t, dx: d });
      while (g.samples.length && t - g.samples[0].t > 100) g.samples.shift();
      const { offset: o, index: i, stride: str } = st.current;
      const atEnd = (o + d > 0 && i === 0) || (o + d < 0 && i === items.length - 1);
      const next = Math.max(-str, Math.min(str, o + (atEnd ? d * 0.3 : d)));
      st.current.offset = next;
      setOffset(next);
      // a whole page moved under the fingers: that page it is, the rest of the gesture is spent
      if (Math.abs(next) >= str - 0.5 && !atEnd) { g.done = true; commit(next < 0 ? 1 : -1); }
    }
  }, [items, endSwipe, commit, settle]);

  useEffect(() => {
    const el = box.current!;
    el.addEventListener('wheel', onWheel, { passive: false });
    return () => el.removeEventListener('wheel', onWheel);
  }, [onWheel]);

  // ── the tags ──
  const openTags = useCallback((open: boolean) => {
    if (closing.current || animations.current.length || open === st.current.tagsOpen) return;
    if (open) {
      // a page on its way arrives first
      window.clearTimeout(swipe.current?.timer);
      swipe.current = null;
      finishMotion();
      st.current.offset = 0;
      setOffset(0);
    } else if (box.current?.querySelector('.viewer-tags')?.contains(document.activeElement)) box.current.focus();
    st.current.tagsOpen = open;
    setTagsOpen(open);
  }, [finishMotion]);
  useEffect(() => {
    const to = tagsOpen ? 1 : 0;
    if (reducedMotion()) { setTagsOut(to); return; }
    let raf = 0, from: number | null = null;
    const began = performance.now();
    const tick = (now: number) => {
      const e = 1 - Math.pow(1 - Math.min(1, Math.max(0, now - began) / 260), 3);
      setTagsOut((v) => { from ??= v; return e >= 1 ? to : from + (to - from) * e; });
      if (e < 1) raf = requestAnimationFrame(tick);
    };
    raf = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(raf);
  }, [tagsOpen]);
  // the media's tags as they are now (the list is from when the viewer opened)
  const version = useStore(libraryVersion);
  const [tagsNow, setTagsNow] = useState<Map<string, TagView[]>>(() => new Map());
  useEffect(() => {
    if (!item) return;
    let live = true;
    readTags(item).then((t) => live && setTagsNow((m) => new Map(m).set(item.media_id, t)), () => {});
    return () => { live = false; };
  }, [item, version]);

  // ── the controls go while a video plays and the mouse rests ──
  const stay = controlsStay({ videoPlaying: item?.kind === 'video' && playing, scrubbing, tagsOpen, textOpen });
  const restTimer = useRef(0);
  const wake = useCallback(() => {
    window.clearTimeout(restTimer.current);
    setResting(false);
    if (!stay) restTimer.current = window.setTimeout(() => { if (!document.querySelector('.menu-scrim, .dialog-scrim')) setResting(true); }, REST_AFTER_MS);
  }, [stay]);
  useEffect(() => { wake(); return () => window.clearTimeout(restTimer.current); }, [wake, index]);

  // the window's own buttons, over the media or over the tags
  useEffect(() => { window.twimshelf?.setViewerMode?.(true, !tagsOpen); }, [tagsOpen]);
  useEffect(() => () => window.twimshelf?.setViewerMode?.(false, false), []);

  // ── share, copy ──
  const shownImage = () => photos.current.get(st.current.index)?.image();
  const copy = useCallback(() => copyMedia(items[st.current.index], shownImage()), [items]);
  const share = useCallback((el: Element) => openMenuBelow(el, shareMenu([items[st.current.index]], shownImage)), [items]);

  const close = useCallback(() => {
    if (closing.current) return;
    closing.current = true;
    motion.current = null;
    cancelAnimationFrame(raf.current);
    window.clearTimeout(swipe.current?.timer);
    const el = surface.current!;
    const css = getComputedStyle(el);
    const interrupted = animations.current.length ? {
      transform: css.transform,
      clipPath: css.clipPath === 'none' ? 'inset(0px 0px 0px 0px)' : css.clipPath,
      opacity: css.opacity,
    } : undefined;
    cancelTransition();
    el.inert = true;
    el.classList.add('leaving');     // the buttons and the text do not shrink into the card
    const last = items[st.current.index];
    // the video's card goes on from here, its frame ready before the media is back in its place
    player.current?.leave();
    const target = source?.(last.media_id) ?? source?.(items[start].media_id);
    const [animation] = animations.current = animateViewer(el, mediaFrame(last), target, false, interrupted);
    animation.onfinish = () => onClose(last);
  }, [items, start, source, onClose, mediaFrame, cancelTransition]);

  // ── keys ──
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      const at = e.target as Element | null;
      if (e.isComposing || at?.closest?.('input, textarea')) return;
      if (document.querySelector('.menu-scrim, .dialog-scrim')) return;
      if (closing.current) return;
      wake();
      // space on a button of the tags presses it
      if (e.key === ' ' && at?.closest?.('.viewer-tags')) return;
      const it = items[st.current.index];
      const p = it.kind === 'video' ? player.current : null;
      // ← → turn the page, on a video too (they never seek); space and ↑ ↓ go to the video
      if (p && e.key === ' ') p.togglePlay();
      else if (p && e.key === 'ArrowUp') p.volume(0.1);
      else if (p && e.key === 'ArrowDown') p.volume(-0.1);
      else if (e.key === 'Escape') { if (escapeCloses(st.current.tagsOpen) === 'tags') openTags(false); else close(); }
      else if (e.key === 'ArrowLeft') step(-1);
      else if (e.key === 'ArrowRight') step(1);
      else if (e.key.toLowerCase() === 't' && !e.metaKey && !e.ctrlKey && !e.altKey) { if (!e.repeat) openTags(!st.current.tagsOpen); }
      else if ((e.key === 'f' || e.key === 'F') && !e.metaKey && !e.ctrlKey) {
        if (window.twimshelf?.toggleFullScreen) window.twimshelf.toggleFullScreen();
        else if (document.fullscreenElement) void document.exitFullscreen(); else void document.documentElement.requestFullscreen().catch(() => {});
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'c') void copy();
      else return;
      e.preventDefault();
      e.stopPropagation();
    };
    window.addEventListener('keydown', key, true);
    return () => window.removeEventListener('keydown', key, true);
  }, [items, close, step, copy, openTags, wake]);

  // ── a double click on a photo zooms (one click does nothing on the desktop: the buttons stay) ──
  useEffect(() => () => window.clearTimeout(swipe.current?.timer), []);
  const click = (e: React.MouseEvent) => {
    if (closing.current || animations.current.length) return;
    if (items[st.current.index].kind !== 'photo' || e.button !== 0 || e.detail !== 2) return;
    const r = box.current!.getBoundingClientRect();
    photos.current.get(st.current.index)?.toggleZoom(e.clientX - r.left, e.clientY - r.top);
  };

  const [ensuredPaths, setEnsuredPaths] = useState<Record<string, string>>({});
  // an offloaded original's preview, shown while it is fetched (or when it cannot be)
  const [previewPaths, setPreviewPaths] = useState<Record<string, string>>({});
  const [ensureState, setEnsureState] = useState<{ running: boolean; progress: number; error: string | null }>({ running: false, progress: 0, error: null });
  const [retryTick, setRetryTick] = useState(0);

  // Lease + LRU mark + on-demand original fetch for the active media item
  useEffect(() => {
    const id = items[index]?.media_id;
    if (!id) return;
    void core.b.tl_media_hold(id, true);
    void core.b.tl_media_used(id);
    const ac = new AbortController();
    let active = true;
    setEnsureState({ running: false, progress: 0, error: null });
    void (async () => {
      const vp = await mediaViewPath(id);
      if (!active || ac.signal.aborted) return;
      if (vp?.original) {
        setEnsuredPaths((m) => (m[id] === vp.path ? m : { ...m, [id]: vp.path }));
        // back already (fetched for something else): its card does not know yet
        if (items[index].offloaded) libraryChanged();
        return;
      }
      if (vp?.path) setPreviewPaths((m) => (m[id] === vp.path ? m : { ...m, [id]: vp.path }));
      setEnsureState({ running: true, progress: 0.05, error: null });
      const res = await ensureOriginal(id, {
        signal: ac.signal,
        onProgress: (st) => {
          if (!active || ac.signal.aborted) return;
          if (st.size > 0) setEnsureState({ running: true, progress: Math.max(0.05, st.done / st.size), error: null });
        },
      });
      if (!active || ac.signal.aborted) return;
      if (res.kind === 'done') {
        setEnsuredPaths((m) => ({ ...m, [id]: res.path }));
        setEnsureState({ running: false, progress: 1, error: null });
        libraryChanged();   // its card loses the cloud mark
      } else if (res.kind === 'unavailable') {
        setEnsureState({ running: false, progress: 0, error: L('offload.unavailable') });
      } else if (res.kind === 'failed') {
        setEnsureState({ running: false, progress: 0, error: L('offload.failed') });
      } else {
        setEnsureState({ running: false, progress: 0, error: null });
      }
    })();
    return () => {
      active = false;
      ac.abort();
      void core.b.tl_media_hold(id, false);
    };
  }, [items, index, retryTick]);

  // the neighbours' previews too, so turning to an offloaded photo never asks for its gone file
  useEffect(() => {
    let active = true;
    for (const i of [index - 1, index + 1]) {
      const it = items[i];
      if (!it || it.kind !== 'photo' || !it.offloaded || previewPaths[it.media_id]) continue;
      void mediaViewPath(it.media_id).then((vp) => {
        if (active && vp && !vp.original) setPreviewPaths((m) => (m[it.media_id] ? m : { ...m, [it.media_id]: vp.path }));
      });
    }
    return () => { active = false; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [items, index]);

  // (after every hook: the item can go while the viewer is open, synced away or deleted)
  if (!item) return null;
  const multi = items.length > 1;
  // the media's place among its post's (a click goes to that media)
  const [lo, hi] = postRange(items, index);
  const siblings = items.slice(lo, hi + 1);
  const jump = (i: number) => {
    if (i === st.current.index || closing.current || !canTurnPages(st.current.tagsOpen)) return;
    finishMotion();
    photos.current.get(st.current.index)?.reset();
    st.current = { ...st.current, index: i, offset: 0 };
    setIndex(i);
    setOffset(0);
  };
  const strip = !tagsOpen && stripKind(siblings.map((m) => m.kind === 'video')) !== 'none'
    ? <PostStrip media={siblings} current={index - lo} onSelect={(j) => jump(lo + j)} /> : null;
  // the caption belongs to the post: while the strip moves towards another post's media it fades
  const towards = items[index + (offset < 0 ? 1 : -1)];
  const leaving = offset !== 0 && towards && towards.post_id !== item.post_id;
  const captionOpacity = leaving ? Math.max(0, 1 - Math.abs(offset) / Math.max(1, stride * 0.4)) : 1;
  // a video is the player, its original here or not (only its preview: under the same controls)
  const video = item.kind === 'video';
  const idle = resting && !stay;
  const bar = video ? barWidth(mediaW) : null;
  const place = textPlace(mediaW, bar);
  const textBottom = place.aboveBar ? EDGE + (scrubbing ? BAR_DRAGGED : BAR) + 12 : EDGE;
  const tags = tagsNow.get(item.media_id) ?? item.tags;
  const fav = isFav(item);
  const still = { onMouseDown: (e: React.MouseEvent) => e.stopPropagation() };
  const initialVideoPreview = video && index === start && squarePreview
    ? fitMedia(new DOMRectReadOnly(0, 0, mediaW, size.h), item.size?.[0] ?? 0, item.size?.[1] ?? 0)
    : null;
  const pages = [index - 1, index, index + 1].filter((i) => i >= 0 && i < items.length);

  return (
    <div ref={box} className={`viewer${idle ? ' idle' : ''}`} data-index={index} role="dialog" aria-modal="true" tabIndex={-1} onMouseDown={click} onMouseMove={wake} onFocus={wake}>
      <div ref={surface} className="viewer-surface">
        <div className="viewer-media" style={{ right: 'auto', width: mediaW }}>
        <div className="viewer-strip">
          {pages.map((i) => {
            const pItem = items[i];
            const readyPath = ensuredPaths[pItem.media_id];
            const previewPath = previewPaths[pItem.media_id];
            const resolvedItem = readyPath ? { ...pItem, path: readyPath, offloaded: false } : previewPath && pItem.kind === 'photo' ? { ...pItem, path: previewPath } : pItem;
            const waitingVideo = pItem.kind === 'video' && pItem.offloaded && !readyPath;
            return (
              <div key={pItem.media_id} ref={i === index ? currentPage : undefined} className="viewer-page" style={{ transform: `translateX(${(i - index) * stride + offset}px)`, width: mediaW }}>
                {pItem.kind === 'photo' && pItem.offloaded && !readyPath && !previewPath
                  ? <Poster item={pItem} />
                  : pItem.kind === 'photo'
                  ? <PhotoPage ref={(h) => { if (h) photos.current.set(i, h); else photos.current.delete(i); }} item={resolvedItem} width={mediaW} height={size.h} squarePreview={i === start ? squarePreview : undefined} />
                  : i === index
                    ? (<Player ref={player} item={resolvedItem} pending={waitingVideo} pin={{ dx: -offset, shown: Math.abs(offset) < mediaW / 2 }}
                          poster={waitingVideo && previewPath ? core.fileUrl(previewPath) : previewOf(resolvedItem)}
                          squarePreview={initialVideoPreview && squarePreview ? { url: squarePreview, side: Math.min(initialVideoPreview.width, initialVideoPreview.height) } : undefined}
                          resume={i === start && !leftStart.current} barWidth={barWidth(mediaW)} onPlaying={setPlaying} onScrubbing={setScrubbing} />)
                    : <Poster item={pItem} />}
              </div>
            );
          })}
        </div>
        {ensureState.running && (
          <div style={{ position: 'absolute', top: 0, left: 0, right: 0, height: 3, background: 'rgba(255,255,255,0.2)', zIndex: 10 }}>
            <div style={{ height: '100%', width: `${Math.round(ensureState.progress * 100)}%`, background: '#fff', transition: 'width 0.15s' }} />
          </div>
        )}
        {ensureState.error && (
          <div onMouseDown={(e) => e.stopPropagation()} style={{ position: 'absolute', top: 14, left: '50%', transform: 'translateX(-50%)', zIndex: 10, display: 'flex', alignItems: 'center', gap: 10, padding: '8px 14px', borderRadius: 14, background: 'rgba(20,20,22,0.82)', color: '#fff', fontSize: 13 }}>
            <span>{ensureState.error}</span>
            <button onClick={() => setRetryTick((n) => n + 1)} style={{ border: 0, borderRadius: 6, padding: '4px 10px', background: 'rgba(96,165,250,0.22)', color: '#60a5fa', fontWeight: 600, cursor: 'pointer' }}>{L('offload.retry')}</button>
          </div>
        )}
        <button className="viewer-round viewer-back viewer-control" aria-label={L('viewer.close.shortcut')} title={L('viewer.close.shortcut')} {...still} onClick={close}><ChevronLeft size={20} strokeWidth={2.4} /></button>
        {multi && index > 0 && !tagsOpen && (
          <button className="viewer-round viewer-prev viewer-control" aria-label={L('viewer.previous.shortcut')} title={L('viewer.previous.shortcut')} {...still} onClick={() => step(-1)}><ChevronLeft size={20} strokeWidth={2.4} /></button>
        )}
        {multi && index < items.length - 1 && !tagsOpen && (
          <button className="viewer-round viewer-next viewer-control" aria-label={L('viewer.next.shortcut')} title={L('viewer.next.shortcut')} {...still} onClick={() => step(1)}><ChevronRight size={20} strokeWidth={2.4} /></button>
        )}
        {(captionShows(item) || strip) && (
          <Caption item={item} maxHeight={size.h * 0.5} width={place.width} bottom={textBottom} opacity={idle ? 0 : captionOpacity} header={strip} onOpen={setTextOpen} />
        )}
        <div className="viewer-pill viewer-control" style={{ right: `calc(var(--viewer-edge) + max(0px, var(--window-buttons) - ${size.w - mediaW}px))` }} {...still}>
          <button className="viewer-pill-btn viewer-pill-tags" aria-label={L('format.labelValue', L('viewer.tags'), String(tags.length))} aria-pressed={tagsOpen} title={L('viewer.tags.tip')} onClick={() => openTags(!tagsOpen)}>
            <Tag size={16} strokeWidth={2.2} fill={tagsOpen ? 'currentColor' : 'none'} />{tags.length > 0 && <span>{tags.length}</span>}
          </button>
          <button className="viewer-pill-btn" aria-label={fav ? L('common.unfavorite') : L('common.favorite')} aria-pressed={fav} title={fav ? L('common.unfavorite') : L('common.favorite')} onClick={() => void toggleFavorite()}>
            <Star size={16} strokeWidth={2.2} fill={fav ? '#F5B800' : 'none'} color={fav ? '#F5B800' : 'currentColor'} />
          </button>
          <button className="viewer-pill-btn" aria-label={L('viewer.share.shortcut')} title={L('viewer.share.shortcut')} onClick={(e) => share(e.currentTarget)}><Share size={16} strokeWidth={2.2} /></button>
        </div>
        </div>
        {(tagsOpen || tagsOut > 0) && (
          <aside className="viewer-tags" aria-label={L('viewer.tags')} inert={!tagsOpen} style={{ left: mediaW, width: tagsW }} {...still}>
            <TagsPanel key={item.media_id} item={item} tags={tags} onClose={() => openTags(false)} />
          </aside>
        )}
      </div>
    </div>
  );
}

/** A video page that is not the current one: its frame. */
function Poster({ item }: { item: FeedItem }) {
  const src = previewOf(item);
  return <div className="photo-page">{src && <img className="poster-img" src={src} alt="" draggable={false} />}</div>;
}
