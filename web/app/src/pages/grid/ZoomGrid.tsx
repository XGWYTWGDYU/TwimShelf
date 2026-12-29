// The zoomable media grid (MacMediaGridView.swift) on the same engine as the Mac's and the
// iPhone's: a canvas draws every tile; a transparent scroller on top gives the scrolling (momentum,
// the scroll bar) and takes the pointer. Pinch the trackpad to zoom between the three levels as on
// the phone (the pointer is the fingers); ⌘+ / ⌘− or the toolbar go one level. Scrolling during the
// settle ends it at once. As in Photos a click picks a media and a double click opens it (while
// selecting a click toggles it; drag across tiles to select several); right-click gives its menu.
import { forwardRef, useCallback, useEffect, useImperativeHandle, useLayoutEffect, useRef } from 'react';
import type { FeedItem } from '@twimshelf/core';
import { cachedThumb, directThumbUrl, nextAskRound, rememberThumb, thumb, touchThumb, warmThumbs } from '../../lib/thumbs';
import { GridScene, type ZoomGridTile } from './scene';
import { GridConfig, type Tile } from './zoom';

export interface ZoomGridHandle {
  step(delta: number): void;
  level(): number;
  levelCount(): number;
  focus(): void;
  sourceFrame(mediaId: string): DOMRectReadOnly | undefined;
}

export interface ZoomGridProps {
  active?: boolean;
  tiles: ZoomGridTile[];
  footer: string;
  selecting: boolean;
  selected: Set<string>;
  initialLevel: number;
  /** A tile is dragged out of the window (none: nothing here may be taken out). */
  onDragOut?: (index: number, e: React.DragEvent, picture: HTMLCanvasElement) => void;
  /** Room at the top (the toolbar the grid runs under) and at the bottom. */
  insetTop: number;
  bottomInset?: number;
  onOpen(index: number): void;
  onUnfavorite?(index: number): void;
  onMenu(index: number, e: { clientX: number; clientY: number }): void;
  onSelected(next: Set<string>): void;
  onSettle(level: number): void;
}

const FOOTER = 52;
const SIDES = [256, 512, 1024];

/** Pictures by media id, at the sizes loaded: decoded off the main thread straight into GPU-ready
 *  bitmaps, so a zoom that brings many new tiles draws them without stalling on decoding or on
 *  uploading pictures in the middle of a frame. */
const pictures = new Map<string, { side: number; img: ImageBitmap }>();
const loading = new Set<string>();
let started = 0;
/** What the decoded pictures may take together; those not drawn for the longest go first. */
const MAX_PICTURE_BYTES = 512 * 1024 * 1024;
let pictureBytes = 0;
const bytesOf = (img: ImageBitmap) => img.width * img.height * 4;

function keep(id: string, side: number, img: ImageBitmap) {
  const old = pictures.get(id);
  if (old) { pictureBytes -= bytesOf(old.img); old.img.close(); pictures.delete(id); }
  pictures.set(id, { side, img });
  pictureBytes += bytesOf(img);
  for (const [other, p] of pictures) {
    if (pictureBytes <= MAX_PICTURE_BYTES || other === id) break;
    pictureBytes -= bytesOf(p.img);
    p.img.close();
    pictures.delete(other);
  }
}

/** The tiles' badges, drawn once with their shadow at the screen's scale and then only copied:
 *  a canvas shadow is a blur on every draw, and the 视频 page drew one on every tile each frame
 *  (its scrolling stuttered with every thumbnail ready). `PAD` leaves room for the shadow. */
const PAD = 4;
const sprites = new Map<string, HTMLCanvasElement>();
function sprite(key: string, w: number, h: number, dpr: number, paint: (g: CanvasRenderingContext2D) => void): HTMLCanvasElement {
  const k = `${key}@${dpr}`;
  let c = sprites.get(k);
  if (!c) {
    c = document.createElement('canvas');
    c.width = Math.ceil((w + PAD * 2) * dpr);
    c.height = Math.ceil((h + PAD * 2) * dpr);
    const g = c.getContext('2d')!;
    g.setTransform(dpr, 0, 0, dpr, PAD * dpr, PAD * dpr);
    paint(g);
    sprites.set(k, c);
  }
  return c;
}
function stamp(ctx: CanvasRenderingContext2D, c: HTMLCanvasElement, x: number, y: number, dpr: number) {
  ctx.drawImage(c, x - PAD, y - PAD, c.width / dpr, c.height / dpr);
}
/** A white five-pointed star in a 13×13 box, with its shadow. */
function paintStar(g: CanvasRenderingContext2D) {
  const cx = 6.5, cy = 6.5, r = 6.5, rf = 0.46;
  g.beginPath();
  for (let k = 0; k < 10; k++) {
    const a = -Math.PI / 2 + (k * Math.PI) / 5;
    const rad = k % 2 === 0 ? r : r * rf;
    const sx = cx + Math.cos(a) * rad, sy = cy + Math.sin(a) * rad;
    if (k === 0) g.moveTo(sx, sy); else g.lineTo(sx, sy);
  }
  g.closePath();
  g.shadowColor = 'rgba(0,0,0,0.38)'; g.shadowBlur = 2.5;
  g.fillStyle = '#fff'; g.fill();
}
/** A white play triangle in a 12×12 box, with its shadow. */
function paintPlay(g: CanvasRenderingContext2D) {
  g.beginPath(); g.moveTo(1.5, 0); g.lineTo(1.5, 12); g.lineTo(12, 6); g.closePath();
  g.shadowColor = 'rgba(0,0,0,0.35)'; g.shadowBlur = 2;
  g.fillStyle = '#fff'; g.fill();
}

function picture(item: FeedItem, side: number, priority: number, onLoad: () => void): ImageBitmap | null {
  const have = pictures.get(item.media_id);
  // the map's order is the order of last use
  if (have) { pictures.delete(item.media_id); pictures.set(item.media_id, have); }
  if (!(have && have.side >= side)) {
    const key = `${item.media_id}@${side}`;
    if (loading.has(key)) touchThumb(item, side, priority);
    // at most a few new requests per frame (the rest are asked for in the next frames)
    else if (started < 48) {
      started++;
      if (!have) for (const s of SIDES) { const u = cachedThumb(item, s); if (u) { load(item.media_id, s, u, onLoad); break; } }
      loading.add(key);
      loadTile(item, side, priority, onLoad).finally(() => loading.delete(key));
    }
  }
  return have?.img ?? null;
}

function decodeSquare(blob: Blob): Promise<ImageBitmap> {
  return createImageBitmap(blob).then((bmp) => {
    // a square crop for the tile (video frames come whole)
    const m = Math.min(bmp.width, bmp.height);
    if (bmp.width === bmp.height) return bmp;
    return createImageBitmap(bmp, (bmp.width - m) / 2, (bmp.height - m) / 2, m, m).finally(() => bmp.close());
  });
}

async function loadTile(item: FeedItem, side: number, priority: number, onLoad: () => void): Promise<void> {
  try {
    // Fast path for photos: fetch the deterministic disk-cached thumbnail directly (1 HTTP call, no RPC).
    // A video goes through thumb(): its frame made at the tile's size and kept by URL (the whole
    // still decoded for every tile filled the picture budget after a hundred tiles).
    const hit = cachedThumb(item, side) ?? (item.kind === 'photo' ? directThumbUrl(item.media_id, side) : null);
    if (hit) {
      const r = await fetch(hit, { credentials: 'same-origin' });
      if (r.ok) {
        rememberThumb(item.media_id, side, hit);
        const bmp = await decodeSquare(await r.blob());
        const now = pictures.get(item.media_id);
        if (!now || now.side < side) keep(item.media_id, side, bmp); else bmp.close();
        onLoad();
        return;
      }
    }
    const url = await thumb(item, side, priority);
    await load(item.media_id, side, url, onLoad);
  } catch { /* ignored; retried on next scroll or after cooldown */ }
}

function load(id: string, side: number, url: string, onLoad: () => void): Promise<void> {
  return fetch(url, { credentials: 'same-origin' })
    .then((r) => { if (!r.ok) throw new Error('thumb'); return r.blob(); })
    .then(decodeSquare)
    .then((bmp) => {
      const now = pictures.get(id);
      if (!now || now.side < side) keep(id, side, bmp); else bmp.close();
      onLoad();
    }, () => {});
}

export const ZoomGrid = forwardRef<ZoomGridHandle, ZoomGridProps>(function ZoomGrid(props, ref) {
  const box = useRef<HTMLDivElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const spacer = useRef<HTMLDivElement>(null);
  const footer = useRef<HTMLDivElement>(null);
  const scene = useRef<GridScene | null>(null);
  const p = useRef(props);
  p.current = props;
  const drawn = useRef<Tile[]>([]);
  const needsDraw = useRef(true);
  const syncing = useRef(false);
  const colors = useRef({ bg: '#fff', placeholder: '#e6e6e6' });

  const readColors = useCallback(() => {
    const cs = getComputedStyle(box.current!);
    colors.current = { bg: cs.getPropertyValue('--bg').trim() || '#fff', placeholder: cs.getPropertyValue('--placeholder-tile').trim() || '#e6e6e6' };
    needsDraw.current = true;
  }, []);

  const config = useCallback((): GridConfig => {
    const el = box.current!;
    const w = el.clientWidth, h = el.clientHeight;
    return new GridConfig({ width: w, height: h, scale: window.devicePixelRatio || 1, insetTop: p.current.insetTop, insetBottom: FOOTER + (p.current.bottomInset ?? 0), count: 0, columns: GridConfig.columnsForWidth(w) });
  }, []);

  // ── scroller ↔ resting layout ──
  const applyRestToScroll = useCallback(() => {
    const s = scene.current, sc = scroller.current;
    if (!s || !sc) return;
    const cfg = s.engine.cfg, r = s.engine.rest;
    const h = cfg.contentHeight(r.level, r.phase);
    syncing.current = true;
    spacer.current!.style.height = `${cfg.insetTop + Math.max(h, 1) + cfg.insetBottom}px`;
    sc.scrollTop = r.offset;
    footer.current!.style.top = `${cfg.insetTop + h + 14}px`;
    requestAnimationFrame(() => { syncing.current = false; });
    needsDraw.current = true;
  }, []);

  const updateContentHeight = useCallback(() => {
    const s = scene.current, sc = scroller.current;
    if (!s || !sc) return;
    const cfg = s.engine.cfg, r = s.engine.rest;
    const h = cfg.contentHeight(r.level, r.phase);
    spacer.current!.style.height = `${cfg.insetTop + Math.max(h, 1) + cfg.insetBottom}px`;
    footer.current!.style.top = `${cfg.insetTop + h + 14}px`;
    const max = cfg.maxOffset(r.level, r.phase);
    if (r.offset > max + 0.5) sc.scrollTo({ top: max, behavior: 'smooth' });
    needsDraw.current = true;
  }, []);

  // ── drawing ──
  const draw = useCallback((t: number) => {
    const s = scene.current, c = canvas.current;
    if (!s || !c) return;
    const wasZooming = s.engine.isZooming;
    const ended = s.frame(t, drawn.current);
    if (wasZooming && ended) zoomDidEnd();
    const cfg = s.engine.cfg;
    const dpr = cfg.scale;
    const W = Math.round(cfg.width * dpr), H = Math.round(cfg.height * dpr);
    if (c.width !== W || c.height !== H) { c.width = W; c.height = H; }
    const ctx = c.getContext('2d', { alpha: false })!;
    started = 0;
    nextAskRound();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.globalAlpha = 1;
    ctx.fillStyle = colors.current.bg;
    ctx.fillRect(0, 0, cfg.width, cfg.height);
    const onLoad = () => { needsDraw.current = true; };
    for (const tile of drawn.current) {
      const info = s.tileOf(tile.photo);
      if (tile.y + tile.side < 0 || tile.y > cfg.height) continue;
      ctx.globalAlpha = tile.alpha;
      ctx.save();
      ctx.beginPath();
      ctx.roundRect(tile.x, tile.y, tile.side, tile.side, tile.radii);
      ctx.clip();
      // selected (while selecting, or as in Photos picked by a click outside selection mode): a
      // blue frame along the tile's edge, a gap of the background, and the whole picture (badges
      // too) stepped back inside it
      if (info && s.selected.has(info.item.media_id) && tile.side >= 24) {
        const frameW = 3, inset = frameW + 2.5, k = (tile.side - 2 * inset) / tile.side;
        ctx.fillStyle = '#007aff';
        ctx.fillRect(tile.x, tile.y, tile.side, tile.side);
        ctx.beginPath();
        ctx.roundRect(tile.x + frameW, tile.y + frameW, tile.side - 2 * frameW, tile.side - 2 * frameW, tile.radii.map((r) => Math.max(0, r - frameW)));
        ctx.fillStyle = colors.current.bg;
        ctx.fill();
        ctx.translate(tile.x + inset, tile.y + inset);
        ctx.scale(k, k);
        ctx.translate(-tile.x, -tile.y);
        // (the inner corners rounder by the inset less, as the frame's)
        ctx.beginPath();
        ctx.roundRect(tile.x, tile.y, tile.side, tile.side, tile.radii.map((r) => Math.max(0, r - inset) / k));
        ctx.clip();
      }
      const img = info ? picture(info.item, SIDES.find((x) => x >= tile.side * dpr) ?? 1024, Math.abs(tile.y), onLoad) : null;
      if (img) {
        ctx.drawImage(img, tile.x, tile.y, tile.side, tile.side);
      } else {
        ctx.fillStyle = colors.current.placeholder;
        ctx.fillRect(tile.x, tile.y, tile.side, tile.side);
      }
      const sd = tile.side;
      // favorited: a white five-pointed star bottom left, on tiles of 40 and up
      const hasStar = Boolean(info?.favorited && sd >= 40);
      if (hasStar) stamp(ctx, sprite('star', 13, 13, dpr, paintStar), tile.x + 6, tile.y + sd - 19, dpr);
      // a video: a small play triangle bottom left (shifted right when favorited), on tiles of 40 and up
      if (info?.item.kind === 'video' && sd >= 40) {
        stamp(ctx, sprite('play', 12, 12, dpr, paintPlay), tile.x + (hasStar ? 22 : 6), tile.y + sd - 18, dpr);
      }
      // a post of several media: their number bottom right, on tiles of 50 and up
      if (info && info.count > 1 && sd >= 50) {
        // (right-aligned on its baseline: a 40×16 box whose right edge and baseline are the point)
        stamp(ctx, sprite(`count${info.count}`, 40, 16, dpr, (g) => {
          g.font = '600 13px -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif';
          g.textAlign = 'right'; g.textBaseline = 'alphabetic';
          g.shadowColor = 'rgba(0,0,0,0.45)'; g.shadowBlur = 2; g.shadowOffsetY = 0.5;
          g.fillStyle = '#fff';
          g.fillText(String(info.count), 40, 13);
        }), tile.x + sd - 6 - 40, tile.y + sd - 6 - 13, dpr);
      }
      ctx.restore();
    }
    ctx.globalAlpha = 1;
    needsDraw.current = false;
    prefetch();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  /** At rest, the thumbnails of two screens above and below are made ready. */
  const lastPrefetch = useRef(NaN);
  const prefetch = useCallback(() => {
    const s = scene.current;
    if (!s || s.isAnimating) return;
    const r = s.engine.rest;
    if (!isNaN(lastPrefetch.current) && Math.abs(r.offset - lastPrefetch.current) <= s.engine.cfg.height / 3) return;
    lastPrefetch.current = r.offset;
    const side = SIDES.find((x) => x >= s.engine.cfg.side(r.level) * s.engine.cfg.scale) ?? 1024;
    s.nearbyKeys(2).forEach((k, i) => { const t = s.tileOf(k); if (t) picture(t.item, side, 2000 + i, () => { needsDraw.current = true; }); });
  }, []);

  // one frame loop for zooms, animations and pictures that arrived (paused while page is hidden)
  const active = props.active ?? true;
  useEffect(() => {
    if (!active) return;
    needsDraw.current = true;
    let raf = 0;
    const loop = (ms: number) => {
      const s = scene.current;
      if (s && (s.isAnimating || needsDraw.current)) draw(ms / 1000);
      advanceStep(ms / 1000);
      raf = requestAnimationFrame(loop);
    };
    raf = requestAnimationFrame(loop);
    return () => cancelAnimationFrame(raf);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [draw, active]);

  // ── size ──
  useLayoutEffect(() => {
    const el = box.current!;
    readColors();
    const mq = matchMedia('(prefers-color-scheme: dark)');
    mq.addEventListener('change', readColors);
    const fit = () => {
      if (el.clientWidth <= 0 || el.clientHeight <= 0) return;
      const cfg = config();
      if (!scene.current) {
        const s = new GridScene(cfg, p.current.initialLevel);
        s.onRestChanged = applyRestToScroll;
        s.onContentHeightChanged = updateContentHeight;
        s.selecting = p.current.selecting;
        s.selected = new Set(p.current.selected);
        scene.current = s;
        s.setTiles(p.current.tiles);
        applyRestToScroll();
      } else if (!scene.current.engine.cfg.equals(cfg)) {
        scene.current.setConfig(cfg);
        lastPrefetch.current = NaN;
      }
      needsDraw.current = true;
    };
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    return () => { ro.disconnect(); mq.removeEventListener('change', readColors); };
  }, [config, applyRestToScroll, updateContentHeight, readColors]);

  // ── content ──
  useEffect(() => {
    const s = scene.current;
    if (!s) return;
    s.setTiles(props.tiles);
    lastPrefetch.current = NaN;
    // warm thumbnails at the current resting zoom level so scrolling/re-entering finds them ready
    const cfg = s.engine.cfg;
    const warmSide = SIDES.find((x) => x >= cfg.side(s.engine.rest.level) * cfg.scale) ?? 1024;
    void warmThumbs(props.tiles.filter((t) => t.item.kind === 'photo').map((t) => t.item.media_id), warmSide);
    needsDraw.current = true;
  }, [props.tiles]);
  useEffect(() => {
    const s = scene.current;
    if (!s) return;
    s.selecting = props.selecting;
    s.selected = new Set(props.selected);
    needsDraw.current = true;
  }, [props.selecting, props.selected]);
  useEffect(() => {
    const s = scene.current;
    if (s && s.engine.cfg.insetBottom !== FOOTER + (props.bottomInset ?? 0)) { s.setConfig(config()); needsDraw.current = true; }
  }, [props.bottomInset, config]);

  // ── scrolling ──
  const onScroll = useCallback(() => {
    const s = scene.current, sc = scroller.current;
    if (!s || !sc || syncing.current || s.engine.isZooming) return;
    s.engine.rest = { ...s.engine.rest, offset: sc.scrollTop };
    s.realignBeforeTopShows();
    if (s.engine.rest.offset <= 0.5) s.realignToTop();
    draw(performance.now() / 1000);
  }, [draw]);

  // ── pinch (a trackpad pinch arrives as wheel events with ctrlKey) ──
  const pinch = useRef<{ scale: number; samples: { t: number; s: number }[]; timer: number; v: number } | null>(null);
  const zoomUI = useCallback((on: boolean) => {
    footer.current!.style.opacity = on ? '0' : '1';
  }, []);
  function zoomDidEnd() {
    zoomUI(false);
    const s = scene.current;
    if (s) p.current.onSettle(s.engine.rest.level);
    applyRestToScroll();
  }

  const onWheel = useCallback((e: WheelEvent) => {
    const s = scene.current;
    if (!s) return;
    if (!e.ctrlKey) {
      // a scroll starting during the release settle hands control straight to scrolling
      if (s.engine.isZooming && !s.engine.zoom?.pinching) { if (s.finishZoomNow()) zoomDidEnd(); }
      else if (s.engine.isZooming || step.current) e.preventDefault();
      return;
    }
    e.preventDefault();
    if (!s.engine.items.length) return;
    const r = box.current!.getBoundingClientRect();
    const f = { x: e.clientX - r.left, y: e.clientY - r.top };
    const t = performance.now() / 1000;
    let g = pinch.current;
    if (!g) {
      step.current = null;
      if (!s.engine.isZooming) s.engine.rest = { ...s.engine.rest, offset: scroller.current!.scrollTop };
      g = pinch.current = { scale: 1, samples: [{ t, s: 1 }], timer: 0, v: 0 };
      s.engine.beginPinch(f, t);
      zoomUI(true);
    }
    if (!s.engine.zoom?.pinching) return;
    g.scale *= Math.exp(-e.deltaY * 0.01);
    g.samples.push({ t, s: g.scale });
    while (g.samples.length > 1 && t - g.samples[0].t > 0.12) g.samples.shift();
    const first = g.samples[0];
    g.v = t - first.t > 0.01 ? (g.scale - first.s) / (t - first.t) : 0;
    s.engine.pinchChanged(g.scale, f);
    window.clearTimeout(g.timer);
    // the fingers lifted: no more events
    g.timer = window.setTimeout(() => {
      const gg = pinch.current;
      pinch.current = null;
      if (gg && scene.current?.engine.zoom?.pinching) scene.current.engine.release(gg.v, gg.scale);
    }, 70);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [zoomUI]);

  useEffect(() => {
    const sc = scroller.current!;
    sc.addEventListener('wheel', onWheel, { passive: false });
    return () => sc.removeEventListener('wheel', onWheel);
  }, [onWheel]);

  // ── one level in or out about the middle, as a short pinch (keys, toolbar) ──
  const step = useRef<{ to: number; start: number; finger: { x: number; y: number } } | null>(null);
  function advanceStep(t: number) {
    const st = step.current, s = scene.current;
    if (!st || !s) return;
    const k = Math.min(1, (t - st.start) / 0.3);
    const e = 1 - Math.pow(1 - k, 3);
    s.engine.pinchChanged(Math.pow(st.to, e), st.finger);
    if (k >= 1) { step.current = null; s.engine.release(0, st.to); }
  }

  useImperativeHandle(ref, () => ({
    step(delta: number) {
      const s = scene.current;
      if (!s || s.isBusy || !s.engine.items.length) return;
      const r = s.engine.rest, cfg = s.engine.cfg;
      const target = Math.min(Math.max(r.level - delta, 0), cfg.levels - 1);
      if (target === r.level) return;
      const mid = { x: cfg.width / 2, y: (cfg.height - cfg.insetBottom) / 2 };
      s.engine.rest = { ...r, offset: scroller.current!.scrollTop };
      const t = performance.now() / 1000;
      s.engine.beginPinch(mid, t);
      zoomUI(true);
      step.current = { to: cfg.side(target) / cfg.side(r.level), start: t, finger: mid };
    },
    level: () => scene.current?.engine.rest.level ?? p.current.initialLevel,
    levelCount: () => scene.current?.engine.cfg.levels ?? 3,
    focus: () => scroller.current?.focus(),
    sourceFrame(mediaId) {
      const bounds = box.current?.getBoundingClientRect();
      const s = scene.current;
      if (!bounds?.width || !bounds.height || !s) return;
      const index = s.tiles.findIndex((t) => t.item.media_id === mediaId);
      if (index < 0) return;
      const { x, y, w, h } = s.engine.restFrame(index, s.engine.rest);
      if (x + w > 0 && x < bounds.width && y + h > 0 && y < bounds.height) {
        return new DOMRectReadOnly(bounds.x + x, bounds.y + y, w, h);
      }
    },
  }), [zoomUI]);

  // ── clicks, selection, menu ──
  const drag = useRef<{ start: number | null; selects: boolean; base: Set<string>; dragged: boolean } | null>(null);
  /** The last media picked by a plain click or ⌘/Ctrl-click (where a ⇧-click's range starts). */
  const anchor = useRef<number | null>(null);
  /** As in Photos, outside selection mode: a click picks a media (⌘/Ctrl-click adds or removes
   *  one, ⇧-click a range), a double click opens it. */
  const pick = (j: number, ev: { detail: number; shiftKey: boolean; metaKey: boolean; ctrlKey: boolean }) => {
    const x = p.current.tiles[j]?.item.media_id;
    if (!x) return;
    if (ev.detail >= 2) { p.current.onOpen(j); return; }
    const a = anchor.current;
    if (ev.shiftKey && a != null && a < p.current.tiles.length) {
      const next = new Set(p.current.selected);
      for (const t of p.current.tiles.slice(Math.min(a, j), Math.max(a, j) + 1)) next.add(t.item.media_id);
      p.current.onSelected(next);
    } else if (ev.metaKey || ev.ctrlKey) {
      const next = new Set(p.current.selected);
      if (next.has(x)) next.delete(x); else next.add(x);
      anchor.current = j;
      p.current.onSelected(next);
    } else {
      anchor.current = j;
      p.current.onSelected(new Set([x]));
    }
  };
  const indexAt = (e: { clientX: number; clientY: number }): number | null => {
    const s = scene.current;
    if (!s || s.isAnimating) return null;
    const r = box.current!.getBoundingClientRect();
    return s.engine.restIndex({ x: e.clientX - r.left, y: e.clientY - r.top });
  };
  const down = (e: React.MouseEvent) => {
    if (e.button !== 0) return;
    const i = indexAt(e);
    const id = i != null ? p.current.tiles[i]?.item.media_id : undefined;
    drag.current = { start: i, selects: !(id && p.current.selected.has(id)), base: new Set(p.current.selected), dragged: false };
    const move = (ev: MouseEvent) => {
      const d = drag.current;
      if (!d || !p.current.selecting || d.start == null) return;
      const j = indexAt(ev);
      if (j == null) return;
      d.dragged = true;
      const ids = p.current.tiles.slice(Math.min(d.start, j), Math.max(d.start, j) + 1).map((t) => t.item.media_id);
      const next = new Set(d.base);
      for (const x of ids) { if (d.selects) next.add(x); else next.delete(x); }
      p.current.onSelected(next);
    };
    const up = (ev: MouseEvent) => {
      window.removeEventListener('mousemove', move);
      window.removeEventListener('mouseup', up);
      const d = drag.current;
      drag.current = null;
      if (!d || d.dragged) return;
      const j = indexAt(ev);
      // a click beside the tiles clears what clicks picked
      if (j == null && d.start == null && !p.current.selecting && p.current.selected.size) { anchor.current = null; p.current.onSelected(new Set()); return; }
      if (j == null || j !== d.start) return;
      if (p.current.selecting) {
        const x = p.current.tiles[j]?.item.media_id;
        if (!x) return;
        const next = new Set(p.current.selected);
        if (next.has(x)) next.delete(x); else next.add(x);
        p.current.onSelected(next);
      } else {
        const s = scene.current;
        if (ev.detail < 2 && !ev.shiftKey && !ev.metaKey && !ev.ctrlKey && s && p.current.tiles[j]?.favorited && p.current.onUnfavorite) {
          const r = box.current!.getBoundingClientRect();
          const f = s.engine.restFrame(j, s.engine.rest);
          const lx = ev.clientX - r.left, ly = ev.clientY - r.top;
          if (f.w >= 40 && lx - f.x <= 30 && f.y + f.h - ly <= 30) {
            p.current.onUnfavorite(j);
            return;
          }
        }
        pick(j, ev);
      }
    };
    window.addEventListener('mousemove', move);
    window.addEventListener('mouseup', up);
    endPress.current = () => { drag.current = null; window.removeEventListener('mousemove', move); window.removeEventListener('mouseup', up); };
  };
  const endPress = useRef<() => void>(() => {});
  /** A tile dragged out of the window, with its picture from the grid beside the pointer. */
  const dragStart = (e: React.DragEvent) => {
    const i = indexAt(e), s = scene.current, from = canvas.current;
    // (the press ends here: no mouse-up comes after a drag)
    endPress.current();
    if (i == null || !s || !from || !p.current.onDragOut) { e.preventDefault(); return; }
    const f = s.engine.restFrame(i, s.engine.rest);
    const scale = from.width / from.getBoundingClientRect().width;
    const side = Math.min(120, f.w);
    const picture = document.createElement('canvas');
    picture.width = side; picture.height = side * f.h / f.w;
    picture.getContext('2d')!.drawImage(from, f.x * scale, f.y * scale, f.w * scale, f.h * scale, 0, 0, picture.width, picture.height);
    p.current.onDragOut(i, e, picture);
  };

  return (
    <div ref={box} className="zoom-grid">
      <canvas ref={canvas} className="zoom-grid-canvas" />
      <div ref={scroller} className="zoom-grid-scroller" tabIndex={-1} onScroll={onScroll} onMouseDown={down}
        draggable={!props.selecting && !!props.onDragOut} onDragStart={dragStart}
        onClick={(e) => {
          // a click without a mouse press (accessibility, a keyboard): open or toggle as a click does
          if (e.detail !== 0) return;
          const j = indexAt(e);
          if (j == null) return;
          if (p.current.selecting) {
            const x = p.current.tiles[j]?.item.media_id;
            if (!x) return;
            const next = new Set(p.current.selected);
            if (next.has(x)) next.delete(x); else next.add(x);
            p.current.onSelected(next);
          } else p.current.onOpen(j);
        }}
        onContextMenu={(e) => { e.preventDefault(); const i = indexAt(e); if (i != null) props.onMenu(i, e); }}>
        <div ref={spacer} className="zoom-grid-spacer">
          <div ref={footer} className="zoom-grid-footer">{props.footer}</div>
        </div>
      </div>
    </div>
  );
});
