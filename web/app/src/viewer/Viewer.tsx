// The media viewer over the whole window (MacPhotoView.swift): ← → (or the round arrow buttons,
// or a sideways two-finger swipe) go through every photo and video of the list it was opened
// from; double-click or pinch zooms a photo; Esc or ✕ closes; Share and ⌘C hand the file on.
//
// The pages lie side by side in a strip (the current one and both neighbours, made ahead): a swipe
// moves the strip with the fingers, so the next photo comes in beside this one, and on release the
// strip settles on the nearest page, carried on by the swipe. Over the bottom, the post's author
// and text; a click on a photo hides or shows them with the buttons. A video page is the player,
// which has its own share and close.
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, Share, Star } from 'lucide-react';
import { L, store, type FeedItem } from '@twimshelf/core';
import { action } from '../lib/actions';
import { useStore } from '../lib/hooks';
import { libraryChanged } from '../lib/library';
import { saveFile } from '../lib/saveFile';
import { openMenuBelow, type MenuEntry } from '../components/Menu';
import { toast } from '../components/toast';
import { core } from '../lib/core';
import { ensureOriginal, mediaViewPath } from '../lib/offload';
import { PhotoPage, previewOf, type PhotoHandle } from './PhotoPage';
import { Player, type PlayerHandle } from './Player';
import { Caption, captionShows } from './Caption';
import { TagChip } from '../pages/browse/PostCard';
import { WheelStream } from '../lib/wheelGesture';
import { animateViewer, fitMedia, intersect, type ViewerSource } from './transition';
import './Viewer.css';

interface ViewerOptions {
  source?: ViewerSource;
  /** Opened from 浏览: the post beside the media, and no zoom in or out (as the Mac). */
  fromBrowse?: boolean;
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

const PANEL = 340;

function Viewer({ items, index: start, source, squarePreview, fromBrowse = false, onClose }: {
  items: FeedItem[];
  index: number;
  source?: ViewerSource;
  fromBrowse?: boolean;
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
  const [chromeHidden, setChromeHidden] = useState(false);
  const [idle, setIdle] = useState(false);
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
  // the post's panel beside the media (opened from 浏览, in a wide enough window)
  const panelW = fromBrowse && size.w >= 760 ? PANEL : 0;
  const mediaW = size.w - panelW;
  const stride = mediaW + GAP;
  const st = useRef({ index, offset, stride });
  st.current = { index, offset, stride };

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
    if (fromBrowse) return;     // in at once
    const first = items[start];
    const [animation] = animations.current = animateViewer(surface.current!, mediaFrame(first), source?.(first.media_id), true);
    animation.onfinish = cancelTransition;
    return cancelTransition;
  }, [items, start, source, mediaFrame, cancelTransition, fromBrowse]);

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
    if (closing.current || animations.current.length) return;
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
    e.preventDefault();
    if (closing.current || animations.current.length) return;
    const page = photos.current.get(st.current.index);
    // a pinch zooms the photo; a zoomed photo pans with two fingers
    if (e.ctrlKey) { page?.wheel(e); return; }
    if (page?.zoomed()) { page.wheel(e); return; }
    // a mouse wheel (whole lines) is no swipe
    if (e.deltaMode !== 0 || items.length < 2) return;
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

  // ── share, copy ──
  /** The original's path here: fetched first when it is on other devices (null, said why, if not). */
  const originalHere = async (id: string): Promise<string | null> => {
    const vp = await mediaViewPath(id);
    if (vp?.original) return vp.path;
    toast(L('offload.share.fetching'));
    const res = await ensureOriginal(id);
    if (res.kind === 'done') { libraryChanged(); return res.path; }
    if (res.kind !== 'cancelled') toast(L('offload.share.unavailable'));
    return null;
  };
  const copy = useCallback(async () => {
    const it = items[st.current.index];
    try {
      const im = photos.current.get(st.current.index)?.image();
      if (it.kind === 'photo' && im && im.complete && 'ClipboardItem' in window) {
        const c = document.createElement('canvas');
        c.width = im.naturalWidth; c.height = im.naturalHeight;
        c.getContext('2d')!.drawImage(im, 0, 0);
        const blob = await new Promise<Blob | null>((r) => c.toBlob(r, 'image/png'));
        if (blob) { await navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]); toast(L('viewer.copied')); return; }
      }
      // the original's path (fetched first when it is on other devices)
      const path = await originalHere(it.media_id);
      if (!path) return;
      await navigator.clipboard.writeText(path);
      toast(L('viewer.copied'));
    } catch {
      toast(L('viewer.copyFailed'));
    }
  }, [items]);
  const saveAs = useCallback(async () => {
    const it = items[st.current.index];
    const path = await originalHere(it.media_id);
    if (path) void saveFile(path, path.split(/[\\/]/).pop() ?? 'media').catch(() => toast(L('common.notDone')));
  }, [items]);
  const share = useCallback((el: Element) => {
    const it = items[st.current.index];
    const entries: MenuEntry[] = [
      { label: L('viewer.copy'), run: () => void copy() },
      { label: L('windows.viewer.saveAs'), run: saveAs },
    ];
    if (window.twimshelf?.showItemInFolder) entries.push('separator', { label: L('mac.showInFinder'), run: async () => { const path = await originalHere(it.media_id); if (path) window.twimshelf!.showItemInFolder!(path); } });
    openMenuBelow(el, entries);
  }, [items, copy, saveAs]);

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
    const last = items[st.current.index];
    if (fromBrowse) { onClose(last); return; }     // out at once
    const target = source?.(last.media_id) ?? source?.(items[start].media_id);
    const [animation] = animations.current = animateViewer(el, mediaFrame(last), target, false, interrupted);
    animation.onfinish = () => onClose(last);
  }, [items, start, source, onClose, mediaFrame, cancelTransition, fromBrowse]);

  // ── keys ──
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if ((e.target as Element | null)?.closest?.('input, textarea')) return;
      if (document.querySelector('.menu-scrim, .dialog-scrim')) return;
      if (closing.current) return;
      const it = items[st.current.index];
      const p = it.kind === 'video' ? player.current : null;
      // on a video, ← → seek (as the Mac player's keys); the round buttons turn the page
      const seeks = true;
      if (p && seeks && e.key === 'ArrowLeft') p.seek(-5);
      else if (p && seeks && e.key === 'ArrowRight') p.seek(5);
      else if (p && e.key === ' ') p.togglePlay();
      else if (p && e.key === 'ArrowUp') p.volume(0.1);
      else if (p && e.key === 'ArrowDown') p.volume(-0.1);
      else if (e.key === 'Escape') close();
      else if (e.key === 'ArrowLeft') step(-1);
      else if (e.key === 'ArrowRight') step(1);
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
  }, [items, close, step, copy]);

  // ── a click on a photo: the caption and buttons go or come back; a double click zooms ──
  const pendingClick = useRef(0);
  useEffect(() => () => {
    window.clearTimeout(pendingClick.current);
    window.clearTimeout(swipe.current?.timer);
  }, []);
  const click = (e: React.MouseEvent) => {
    if (closing.current || animations.current.length) return;
    if (items[st.current.index].kind !== 'photo' || e.button !== 0) return;
    const r = box.current!.getBoundingClientRect();
    if (e.detail === 2) {
      window.clearTimeout(pendingClick.current);
      photos.current.get(st.current.index)?.toggleZoom(e.clientX - r.left, e.clientY - r.top);
      return;
    }
    if (e.detail !== 1) return;
    pendingClick.current = window.setTimeout(() => setChromeHidden((h) => !h), 300);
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
  // the position within the current post
  let lo = index, hi = index;
  while (lo > 0 && items[lo - 1].post_id === item.post_id) lo--;
  while (hi < items.length - 1 && items[hi + 1].post_id === item.post_id) hi++;
  // where the media is among its post's: dots (a click goes to that media)
  const jump = (i: number) => {
    if (i === st.current.index || closing.current) return;
    finishMotion();
    photos.current.get(st.current.index)?.reset();
    st.current = { ...st.current, index: i, offset: 0 };
    setIndex(i);
    setOffset(0);
  };
  const dots = multi && hi > lo ? <Dots count={hi - lo + 1} current={index - lo} onSelect={(j) => jump(lo + j)} /> : null;
  // the caption belongs to the post: while the strip moves towards another post's media it fades
  const towards = items[index + (offset < 0 ? 1 : -1)];
  const leaving = offset !== 0 && towards && towards.post_id !== item.post_id;
  const captionOpacity = leaving ? Math.max(0, 1 - Math.abs(offset) / Math.max(1, stride * 0.4)) : 1;
  // a video with its player: an offloaded one waiting for its file shows its poster with the
  // photo's buttons (close, share, favorite) until it plays
  // a video is the player, its original here or not (only its preview: under the same controls)
  const video = item.kind === 'video';
  const portrait = mediaW > 0 && size.h >= mediaW;
  const initialVideoPreview = video && index === start && squarePreview
    ? fitMedia(new DOMRectReadOnly(0, 0, mediaW, size.h), item.size?.[0] ?? 0, item.size?.[1] ?? 0)
    : null;
  const pages = [index - 1, index, index + 1].filter((i) => i >= 0 && i < items.length);

  return (
    <div ref={box} className={`viewer${idle && video ? ' idle' : ''}`} data-index={index} role="dialog" aria-modal="true" tabIndex={-1} onMouseDown={click}>
      <div ref={surface} className="viewer-surface">
        <div className="viewer-media" style={{ right: panelW }}>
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
                          favorited={isFav(pItem)} resume={i === start && !leftStart.current} onToggleFavorite={() => void toggleFavorite()}
                          onShare={share} onIdle={setIdle} onScrubbing={setScrubbing} />)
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
          <div onMouseDown={(e) => e.stopPropagation()} style={{ position: 'absolute', top: 14, left: '50%', transform: 'translateX(-50%)', zIndex: 10, display: 'flex', alignItems: 'center', gap: 10, padding: '8px 14px', borderRadius: 16, background: 'rgba(20,20,22,0.82)', color: '#fff', fontSize: 13 }}>
            <span>{ensureState.error}</span>
            <button onClick={() => setRetryTick((n) => n + 1)} style={{ border: 0, borderRadius: 7, padding: '4px 10px', background: 'rgba(96,165,250,0.22)', color: '#60a5fa', fontWeight: 600, cursor: 'pointer' }}>{L('offload.retry')}</button>
          </div>
        )}
        {/* back, at the top left (photo and video alike) */}
        {!chromeHidden && !(video && idle) && (
          <button className="viewer-round viewer-back" aria-label={L('viewer.close.mac')} title={L('viewer.close.mac')} onMouseDown={(e) => e.stopPropagation()} onClick={close}><ChevronLeft size={20} strokeWidth={2.4} /></button>
        )}
        {/* beside the panel, the dots sit below the media (over it, above the caption's text) */}
        {dots && panelW > 0 && !chromeHidden && !(video && idle) && (
          <div className="viewer-dots" style={{ bottom: video || portrait ? 70 : 32 }} onMouseDown={(e) => e.stopPropagation()}>{dots}</div>
        )}
        {multi && index > 0 && !chromeHidden && !(video && idle) && (
          <button className="viewer-round viewer-prev" aria-label={L('viewer.previous.mac')} title={L('viewer.previous.mac')} onMouseDown={(e) => e.stopPropagation()} onClick={() => step(-1)}><ChevronLeft size={20} strokeWidth={2.4} /></button>
        )}
        {multi && index < items.length - 1 && !chromeHidden && !(video && idle) && (
          <button className="viewer-round viewer-next" aria-label={L('viewer.next.mac')} title={L('viewer.next.mac')} onMouseDown={(e) => e.stopPropagation()} onClick={() => step(1)}><ChevronRight size={20} strokeWidth={2.4} /></button>
        )}
        {!chromeHidden && panelW === 0 && (captionShows(item) || dots) && (
          <Caption item={item} maxHeight={size.h * 0.5} trailing={video || portrait ? 16 : 160} bottom={video || portrait ? 52 : 0} lift={video || portrait ? 0 : 8} opacity={video && (idle || scrubbing) ? 0 : captionOpacity}
            header={dots && <div onMouseDown={(e) => e.stopPropagation()} onClick={(e) => e.stopPropagation()}>{dots}</div>} />
        )}
        {!video && !chromeHidden && !portrait && (
          <div className="viewer-photo-pill" onMouseDown={(e) => e.stopPropagation()}>
            <button className="viewer-pill-btn" aria-label={isFav(item) ? L('common.unfavorite') : L('common.favorite')} title={isFav(item) ? L('common.unfavorite') : L('common.favorite')} onClick={() => void toggleFavorite()}>
              <Star size={15} strokeWidth={2.2} fill={isFav(item) ? '#F5B800' : 'none'} color={isFav(item) ? '#F5B800' : 'currentColor'} />
            </button>
            <button className="viewer-pill-btn" aria-label={L('viewer.share.mac')} title={L('viewer.share.mac')} onClick={(e) => share(e.currentTarget)}><Share size={15} strokeWidth={2.2} /></button>
          </div>
        )}
        {!video && !chromeHidden && portrait && (
          <div className="viewer-photo-dock" onMouseDown={(e) => e.stopPropagation()}>
            <div className="viewer-dock-spacer" />
            <button className="player-btn" aria-label={isFav(item) ? L('common.unfavorite') : L('common.favorite')} title={isFav(item) ? L('common.unfavorite') : L('common.favorite')} onClick={() => void toggleFavorite()}>
              <Star size={15} strokeWidth={2.2} fill={isFav(item) ? '#F5B800' : 'none'} color={isFav(item) ? '#F5B800' : 'currentColor'} />
            </button>
            <button className="player-btn" aria-label={L('viewer.share.mac')} title={L('viewer.share.mac')} onClick={(e) => share(e.currentTarget)}><Share size={15} strokeWidth={2.2} /></button>
          </div>
        )}
        </div>
        {panelW > 0 && <PostPanel item={item} />}
      </div>
    </div>
  );
}

/** Where the media is among its post's: a dot for each, the current one bright. */
function Dots({ count, current, onSelect }: { count: number; current: number; onSelect: (i: number) => void }) {
  return (
    <div className="viewer-dot-row" role="tablist" aria-label={`${current + 1} / ${count}`}>
      {Array.from({ length: count }, (_, i) => (
        <button key={i} className={`viewer-dot${i === current ? ' on' : ''}`} role="tab" aria-selected={i === current} aria-label={`${i + 1} / ${count}`}
          onClick={(e) => { e.stopPropagation(); if (i !== current) onSelect(i); }} />
      ))}
    </div>
  );
}

/** The post beside the media (opened from 浏览), as X on the web and the Mac: the author, all of
 *  the text (selectable), the link, then its tags; a post with no text may show only its tags. */
function PostPanel({ item }: { item: FeedItem }) {
  return (
    <aside className="viewer-panel selectable" onMouseDown={(e) => e.stopPropagation()} onWheel={(e) => e.stopPropagation()}>
      {(item.author_name || item.screen_name) && (
        <div className="viewer-panel-author">
          {item.author_name && <div className="viewer-panel-name">{item.author_name}</div>}
          {item.screen_name && <div className="viewer-panel-handle">@{item.screen_name}</div>}
        </div>
      )}
      {item.text && <div className="viewer-panel-text">{item.text}</div>}
      {item.url && <a className="viewer-panel-link" href={item.url} target="_blank" rel="noreferrer">{item.url}</a>}
      {item.tags.length > 0 && (
        // a line between the post and its tags (none when the tags are all there is)
        <div className={`viewer-panel-tags${item.author_name || item.screen_name || item.text || item.url ? ' ruled' : ''}`}>
          {item.tags.map((t) => <TagChip key={t.label} label={t.label} origin={t.origin} />)}
        </div>
      )}
    </aside>
  );
}

/** A video page that is not the current one: its frame. */
function Poster({ item }: { item: FeedItem }) {
  const src = previewOf(item);
  return <div className="photo-page">{src && <img className="poster-img" src={src} alt="" draggable={false} />}</div>;
}
