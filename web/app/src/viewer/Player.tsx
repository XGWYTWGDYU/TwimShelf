// The video player of the viewer (MacPlayerView.swift): the video with its own controls right on
// it, no bar behind them and nothing of the browser's player — play · progress · time · speed ·
// share · close, white with a soft shadow, gone after 2.5 s of playing without the mouse moving
// (the pointer too). Double-click plays or pauses; press and hold plays at 2.5×; Space, ↑ ↓
// (volume) and F come from the viewer. Loops at the end.
import { forwardRef, useCallback, useEffect, useImperativeHandle, useRef, useState } from 'react';
import { Pause, PictureInPicture2, Play, Share, Star } from 'lucide-react';
import { L, type FeedItem } from '@twimshelf/core';
import { core } from '../lib/core';
import { openMenuBelow } from '../components/Menu';
import { handBack, position } from '../lib/videoPositions';

export interface PlayerHandle {
  togglePlay(): void;
  seek(by: number): void;
  volume(by: number): void;
}

const SPEEDS = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3];
const speedText = (r: number) => `${r}×`;
let savedVolume = 1;
try { const v = Number(localStorage.getItem('player.volume')); if (v >= 0 && v <= 1 && localStorage.getItem('player.volume') != null) savedVolume = v; } catch { /* none */ }

export function fmt(s: number): string {
  if (!isFinite(s) || s < 0) return '0:00';
  const i = Math.floor(s);
  const mm = String(Math.floor(i / 60) % 60).padStart(2, '0'), ss = String(i % 60).padStart(2, '0');
  return i >= 3600 ? `${Math.floor(i / 3600)}:${mm}:${ss}` : `${Math.floor(i / 60)}:${ss}`;
}

export const Player = forwardRef<PlayerHandle, { item: FeedItem; poster?: string; pending?: boolean; pin?: { dx: number; shown: boolean }; squarePreview?: { url: string; side: number }; favorited?: boolean; resume?: boolean; onToggleFavorite?: () => void; onShare: (el: Element) => void; onIdle: (idle: boolean) => void; onScrubbing?: (scrubbing: boolean) => void }>(
  // resume: go on from where its card was (only the media the viewer opened on); a video turned
  // to starts from its beginning (a seek after loading would flash its first frame first)
  // pending: its original is on other devices; the preview (poster) shows under the controls
  // until the viewer has the file (`item.path` then changes to it)
  // pin: while the pages slide, the controls stay where they are on the screen (only the video moves)
  function Player({ item, poster, pending = false, pin, squarePreview, favorited = false, resume = false, onToggleFavorite, onShare, onIdle, onScrubbing }, ref) {
    const video = useRef<HTMLVideoElement>(null);
    const [t, setT] = useState(resume ? position(item.media_id) : 0);
    const [d, setD] = useState(0);
    const [paused, setPaused] = useState(false);
    const [hasFrame, setHasFrame] = useState(false);
    const [speed, setSpeed] = useState(1);
    const [shown, setShown] = useState(true);
    const [pip, setPip] = useState(false);
    const [hud, setHud] = useState<{ text: string; sticky: boolean } | null>(null);
    const canPip = typeof document !== 'undefined' && 'pictureInPictureEnabled' in document && document.pictureInPictureEnabled;
    const scrubbing = useRef(false);
    const hideTimer = useRef<number>(0);
    const hudTimer = useRef<number>(0);
    const holdTimer = useRef<number>(0);
    const boosting = useRef(false);
    const speedRef = useRef(1);
    speedRef.current = speed;

    const flash = useCallback((text: string, sticky = false) => {
      window.clearTimeout(hudTimer.current);
      setHud({ text, sticky });
      if (!sticky) hudTimer.current = window.setTimeout(() => setHud(null), 700);
    }, []);

    /** The bottom black dock stays visible without auto-hiding on inactivity. */
    const wake = useCallback(() => {
      window.clearTimeout(hideTimer.current);
      setShown(true);
      onIdle(false);
    }, [onIdle]);

    const togglePlay = useCallback(() => {
      const v = video.current;
      if (!v || !v.currentSrc) return;
      if (v.paused) { v.playbackRate = speedRef.current; void v.play().catch(() => {}); flash('▶︎'); } else { v.pause(); flash('❚❚'); }
      wake();
    }, [flash, wake]);

    useImperativeHandle(ref, () => ({
      togglePlay,
      seek(by: number) {
        const v = video.current;
        if (!v) return;
        const to = Math.min(Math.max(v.currentTime + by, 0), v.duration || 0);
        v.currentTime = to;
        flash(`${fmt(to)} / ${fmt(v.duration)}`);
      },
      volume(by: number) {
        const v = video.current;
        if (!v) return;
        v.volume = Math.round(Math.min(1, Math.max(0, v.volume + by)) * 10) / 10;
        savedVolume = v.volume;
        try { localStorage.setItem('player.volume', String(v.volume)); } catch { /* none */ }
        flash(`🔊 ${Math.round(v.volume * 100)}%`);
      },
    }), [togglePlay, flash]);

    useEffect(() => {
      const v = video.current!;
      v.volume = savedVolume;
      wake();
      // leaving (closed, or another page): the card goes on from here
      const onEnterPip = () => setPip(true);
      const onLeavePip = () => setPip(false);
      v.addEventListener('enterpictureinpicture', onEnterPip);
      v.addEventListener('leavepictureinpicture', onLeavePip);
      return () => {
        v.removeEventListener('enterpictureinpicture', onEnterPip);
        v.removeEventListener('leavepictureinpicture', onLeavePip);
        if (document.pictureInPictureElement === v) {
          void document.exitPictureInPicture().catch(() => {});
        }
        window.clearTimeout(hideTimer.current);
        window.clearTimeout(hudTimer.current);
        window.clearTimeout(holdTimer.current);
        onIdle(false);
        if (v.readyState >= 1 && v.currentTime > 0) handBack(item.media_id, v.currentTime);
        v.pause();
      };
      // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [item.media_id]);

    // the bars: the same picture, small, blurred under a dark veil (a few frames a second)
    const backdrop = useRef<HTMLCanvasElement>(null);
    const lastGrab = useRef(0);
    // the time, 30 times a second while it plays
    useEffect(() => {
      let raf = 0;
      const tick = (now: number) => {
        const v = video.current;
        if (v && !scrubbing.current) setT(v.currentTime);
        const c = backdrop.current;
        if (v && c && v.videoWidth > 0 && v.readyState >= 2 && now - lastGrab.current > 400) {
          lastGrab.current = now;
          c.width = 64;
          c.height = Math.max(1, Math.round(64 * v.videoHeight / v.videoWidth));
          c.getContext('2d')?.drawImage(v, 0, 0, c.width, c.height);
          c.classList.add('ready');
        }
        raf = requestAnimationFrame(tick);
      };
      raf = requestAnimationFrame(tick);
      return () => cancelAnimationFrame(raf);
    }, []);

    const seekTo = (frac: number) => {
      const v = video.current;
      if (!v || !v.duration) return;
      v.currentTime = frac * v.duration;
      setT(v.currentTime);
    };

    const [isScrubbing, setIsScrubbing] = useState(false);
    // the viewer's caption (and its shade) sits right above the dock, over the bar's upper half
    // once it thickens: it steps aside while scrubbing, as on iOS
    useEffect(() => { onScrubbing?.(isScrubbing); }, [isScrubbing, onScrubbing]);
    // (gone mid-drag, turned away: the caption comes back)
    useEffect(() => () => onScrubbing?.(false), [onScrubbing]);
    const bar = useRef<HTMLDivElement>(null);
    const scrub = (e: React.PointerEvent) => {
      e.stopPropagation();
      const el = bar.current!;
      el.setPointerCapture(e.pointerId);
      scrubbing.current = true;
      setIsScrubbing(true);
      const at = (x: number) => { const r = el.getBoundingClientRect(); seekTo(Math.min(1, Math.max(0, (x - r.left) / r.width))); };
      at(e.clientX);
      const move = (ev: PointerEvent) => at(ev.clientX);
      const up = () => { scrubbing.current = false; setIsScrubbing(false); el.removeEventListener('pointermove', move); el.removeEventListener('pointerup', up); el.removeEventListener('pointercancel', up); };
      el.addEventListener('pointermove', move);
      el.addEventListener('pointerup', up);
      el.addEventListener('pointercancel', up);
      wake();
    };

    // double-click: play/pause; press and hold: 2.5× while held
    const down = (e: React.MouseEvent) => {
      if (e.button !== 0) return;
      if (e.detail === 2) { togglePlay(); return; }
      window.clearTimeout(holdTimer.current);
      holdTimer.current = window.setTimeout(() => {
        const v = video.current;
        if (!v) return;
        boosting.current = true;
        v.playbackRate = 2.5;
        if (v.paused) void v.play().catch(() => {});
        flash('2.5× ▶▶', true);
      }, 250);
    };
    const up = () => {
      window.clearTimeout(holdTimer.current);
      if (boosting.current) {
        boosting.current = false;
        if (video.current) video.current.playbackRate = speedRef.current;
        window.clearTimeout(hudTimer.current);
        hudTimer.current = window.setTimeout(() => setHud(null), 400);
      }
    };

    const togglePip = useCallback(async () => {
      const v = video.current;
      if (!v || !canPip) return;
      try {
        if (document.pictureInPictureElement === v) {
          await document.exitPictureInPicture();
        } else {
          await v.requestPictureInPicture();
        }
      } catch {
        flash(L('viewer.pipFailed'));
      }
      wake();
    }, [canPip, flash, wake]);

    const frac = d > 0 ? Math.min(1, t / d) : 0;
    return (
      <div className="player" onMouseMove={wake} onMouseDown={down} onMouseUp={up} onMouseLeave={up}>
        {poster && <img className="player-backdrop" src={poster} alt="" draggable={false} />}
        <canvas ref={backdrop} className="player-backdrop" />
        <div className="player-veil" />
        <video ref={video} className="player-video" src={pending ? undefined : core.fileUrl(item.path)} poster={poster} autoPlay playsInline loop
          controlsList="nodownload nofullscreen noremoteplayback" disableRemotePlayback
          onLoadedMetadata={(e) => { const v = e.currentTarget; setD(v.duration); const at = resume ? position(item.media_id) : 0; if (at > 0 && at < v.duration) v.currentTime = at; }}
          onLoadedData={() => setHasFrame(true)}
          onPlaying={() => setHasFrame(true)}
          onDurationChange={(e) => setD(e.currentTarget.duration)}
          onPlay={() => { setPaused(false); wake(); }} onPause={() => { setPaused(true); wake(); }}
          onContextMenu={(e) => e.preventDefault()} />
        {squarePreview && !poster && !hasFrame && <img className="player-square-preview" src={squarePreview.url} alt="" draggable={false}
          width={squarePreview.side} height={squarePreview.side} />}
        {hud && <div className="player-hud">{hud.text}</div>}
        {isScrubbing && <div className="player-scrub-time">{fmt(t)} / {fmt(d)}</div>}
        <div className={`player-dock${shown && (pin?.shown ?? true) ? '' : ' hidden'}${isScrubbing ? ' scrubbing' : ''}`}
          style={pin && pin.dx !== 0 ? { transform: `translateX(${pin.dx}px)`, transition: 'none' } : undefined} onMouseDown={(e) => e.stopPropagation()} onDoubleClick={(e) => e.stopPropagation()}>
          <div className={`player-top-bar${isScrubbing ? ' scrubbing' : ''}`} ref={bar} onPointerDown={scrub} role="slider" aria-valuemin={0} aria-valuemax={d} aria-valuenow={t}>
            <div className="player-top-track"><div className="player-top-fill" style={{ width: `${frac * 100}%` }} /></div>
          </div>
          <div className="player-dock-row">
            <button className="player-btn" aria-label={paused ? L('viewer.play') : L('viewer.pause')} onClick={togglePlay}>
              {paused ? <Play size={16} fill="currentColor" strokeWidth={0} /> : <Pause size={16} fill="currentColor" strokeWidth={0} />}
            </button>
            <span className="player-time">{fmt(t)} / {fmt(d)}</span>
            <div className="player-dock-spacer" />
            <button className="player-btn player-speed" aria-label={L('player.speed')} title={L('player.speed')}
              onClick={(e) => openMenuBelow(e.currentTarget, SPEEDS.map((r) => ({ label: speedText(r), checked: r === speed, run: () => {
                setSpeed(r);
                const v = video.current;
                if (v && !v.paused) v.playbackRate = r;
                wake();
              } })))}>{speedText(speed)}</button>
            {canPip && (
              <button className="player-btn" aria-label={L('viewer.pip')} aria-pressed={pip} title={L('viewer.pip')} onClick={() => void togglePip()}>
                <PictureInPicture2 size={15} strokeWidth={2.2} />
              </button>
            )}
            {onToggleFavorite && (
              <button className="player-btn" aria-label={favorited ? L('common.unfavorite') : L('common.favorite')} title={favorited ? L('common.unfavorite') : L('common.favorite')} onClick={onToggleFavorite}>
                <Star size={15} strokeWidth={2.2} fill={favorited ? '#F5B800' : 'none'} color={favorited ? '#F5B800' : 'currentColor'} />
              </button>
            )}
            <button className="player-btn" aria-label={L('viewer.share')} title={L('viewer.share')} onClick={(e) => onShare(e.currentTarget)}><Share size={15} strokeWidth={2.2} /></button>
          </div>
        </div>
      </div>
    );
  },
);
