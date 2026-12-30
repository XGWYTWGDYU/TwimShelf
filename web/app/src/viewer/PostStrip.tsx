// Where the media on screen is among its post's (PostMediaStrip.swift): a few photos are small
// squares, many or any video are dots. A click goes to that media; pressed, the mouse slides
// through them.
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { FeedItem } from '@twimshelf/core';
import { cachedThumb, thumb } from '../lib/thumbs';
import { markAt, stripKind } from './rules';

export function PostStrip({ media, current, onSelect }: { media: FeedItem[]; current: number; onSelect: (i: number) => void }) {
  const kind = stripKind(media.map((m) => m.kind === 'video'));
  const row = useRef<HTMLDivElement>(null);
  // more dots than the width takes: "12 / 80" instead
  const [tight, setTight] = useState(false);
  useLayoutEffect(() => {
    const room = row.current?.parentElement;
    if (!room || kind !== 'dots') { setTight(false); return; }
    const check = () => setTight(room.clientWidth > 0 && media.length * 14 > room.clientWidth);
    check();
    const ro = new ResizeObserver(check);
    ro.observe(room);
    return () => ro.disconnect();
  }, [kind, media.length]);
  if (kind === 'none') return null;
  const slide = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0 || tight) return;
    const el = e.currentTarget;
    el.setPointerCapture(e.pointerId);
    let last = current;
    const at = (ev: { clientX: number }) => {
      const r = el.getBoundingClientRect();
      const i = markAt(ev.clientX - r.left, r.width, media.length);
      if (i !== last) { last = i; onSelect(i); }
    };
    at(e);
    const up = () => { el.removeEventListener('pointermove', at); el.removeEventListener('pointerup', up); el.removeEventListener('pointercancel', up); };
    el.addEventListener('pointermove', at);
    el.addEventListener('pointerup', up);
    el.addEventListener('pointercancel', up);
  };
  return (
    <div className="viewer-strip-room" onClick={(e) => e.stopPropagation()}>
      <div ref={row} className={`viewer-marks ${kind}`} role="tablist" aria-label={`${current + 1} / ${media.length}`} onPointerDown={slide}>
        {tight ? <span className="viewer-marks-count">{current + 1} / {media.length}</span>
          : media.map((m, i) => (
            <button key={m.media_id} className={`viewer-mark${i === current ? ' on' : ''}`} role="tab" aria-selected={i === current} aria-label={`${i + 1} / ${media.length}`}
              // (the pointer is taken by the row; this is a press from the keyboard)
              onClick={(e) => { if (e.detail === 0 && i !== current) onSelect(i); }}>
              {kind === 'squares' && <Square item={m} />}
            </button>
          ))}
      </div>
    </div>
  );
}

function Square({ item }: { item: FeedItem }) {
  const [url, setUrl] = useState(() => cachedThumb(item, 256) ?? cachedThumb(item, 256, 'whole'));
  useEffect(() => {
    let live = true;
    if (!url) thumb(item, 256, 0).then((u) => live && setUrl(u), () => {});
    return () => { live = false; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [item.media_id]);
  return url ? <img src={url} alt="" draggable={false} /> : null;
}
