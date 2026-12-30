// The video player of the viewer (MacPlayer.swift, MacVideoBar.swift): the video, and a bar floating
// at the bottom centre with play, the position, the speed, picture in picture and the sound. While
// the position is dragged the bar grows and shows the exact time and what is left. Double-click
// plays or pauses; press and hold plays at 2.5×; Space, ↑ ↓ (volume) and F come from the viewer,
// which also puts the bar away with its other buttons. Loops at the end.
import { forwardRef, useCallback, useEffect, useImperativeHandle, useRef, useState } from 'react';
import { Pause, PictureInPicture2, Play, Volume2, VolumeX } from 'lucide-react';
import { L, type FeedItem } from '@twimshelf/core';
import { core } from '../lib/core';
import { openMenuBelow } from '../components/Menu';
import { handBack, position } from '../lib/videoPositions';
import { exactTime, timeLeft } from './rules';

export interface PlayerHandle {
  togglePlay(): void;
  volume(by: number): void;
  /** The viewer closes: the video stops, and its card goes on from here. */
  leave(): void;
}

const SPEEDS = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3];
const speedText = (r: number) => `${r}×`;
let savedVolume = 1;
try { const v = Number(localStorage.getItem('player.volume')); if (v >= 0 && v <= 1 && localStorage.getItem('player.volume') != null) savedVolume = v; } catch { /* none */ }

export const Player = forwardRef<PlayerHandle, { item: FeedItem; poster?: string; pending?: boolean; pin?: { dx: number; shown: boolean }; squarePreview?: { url: string; side: number }; resume?: boolean; barWidth: number; onPlaying: (playing: boolean) => void; onScrubbing: (scrubbing: boolean) => void }>(
  // resume: go on from where its card was (only the media the viewer opened on); a video turned
  // to starts from its beginning (a seek after loading would flash its first frame first)
  // pending: its original is on other devices; the preview (poster) shows under the controls
  // until the viewer has the file (`item.path` then changes to it)
  // pin: while the pages slide, the controls stay where they are on the screen (only the video moves)
  function Player({ item, poster, pending = false, pin, squarePreview, resume = false, barWidth, onPlaying, onScrubbing }, ref) {
    const video = useRef<HTMLVideoElement>(null);
    const [t, setT] = useState(resume ? position(item.media_id) : 0);
    const [d, setD] = useState(0);
    const [paused, setPaused] = useState(false);
    const [hasFrame, setHasFrame] = useState(false);
    const [speed, setSpeed] = useState(1);
    const [silent, setSilent] = useState(false);
    const [pip, setPip] = useState(false);
    const [hud, setHud] = useState<{ text: string; sticky: boolean } | null>(null);
    const canPip = typeof document !== 'undefined' && 'pictureInPictureEnabled' in document && document.pictureInPictureEnabled;
    const scrubbing = useRef(false);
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

    const togglePlay = useCallback(() => {
      const v = video.current;
      if (!v || !v.currentSrc) return;
      if (v.paused) { v.playbackRate = speedRef.current; void v.play().catch(() => {}); flash('▶︎'); } else { v.pause(); flash('❚❚'); }
    }, [flash]);

    useImperativeHandle(ref, () => ({
      togglePlay,
      volume(by: number) {
        const v = video.current;
        if (!v) return;
        if (by > 0) v.muted = false;
        v.volume = Math.round(Math.min(1, Math.max(0, v.volume + by)) * 10) / 10;
        savedVolume = v.volume;
        try { localStorage.setItem('player.volume', String(v.volume)); } catch { /* none */ }
        flash(`🔊 ${Math.round(v.volume * 100)}%`);
      },
      leave() {
        const v = video.current;
        if (!v) return;
        v.pause();
        if (v.readyState >= 1 && v.currentTime > 0) handBack(item.media_id, v.currentTime);
      },
    }), [togglePlay, flash, item.media_id]);
    const toggleSound = () => {
      const v = video.current;
      if (!v) return;
      if (v.muted || v.volume === 0) { v.muted = false; if (v.volume === 0) v.volume = savedVolume || 1; } else v.muted = true;
    };

    useEffect(() => {
      const v = video.current!;
      v.volume = savedVolume;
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
        window.clearTimeout(hudTimer.current);
        window.clearTimeout(holdTimer.current);
        if (v.readyState >= 1 && v.currentTime > 0) handBack(item.media_id, v.currentTime);
        v.pause();
      };
      // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [item.media_id]);

    // the time, 30 times a second while it plays
    useEffect(() => {
      let raf = 0;
      const tick = () => {
        const v = video.current;
        if (v && !scrubbing.current) setT(v.currentTime);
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
    useEffect(() => { onScrubbing(isScrubbing); }, [isScrubbing, onScrubbing]);
    useEffect(() => () => onScrubbing(false), [onScrubbing]);
    useEffect(() => { onPlaying(!paused); }, [paused, onPlaying]);
    const bar = useRef<HTMLDivElement>(null);
    const scrub = (e: React.PointerEvent) => {
      e.stopPropagation();
      if (e.button !== 0 || !video.current?.duration) return;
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
    }, [canPip, flash]);

    const frac = d > 0 ? Math.min(1, t / d) : 0;
    return (
      <div className="player" onMouseDown={down} onMouseUp={up} onMouseLeave={up}>
        <video ref={video} className="player-video" src={pending ? undefined : core.fileUrl(item.path)} poster={poster} autoPlay playsInline loop
          controlsList="nodownload nofullscreen noremoteplayback" disableRemotePlayback
          onLoadedMetadata={(e) => { const v = e.currentTarget; setD(v.duration); const at = resume ? position(item.media_id) : 0; if (at > 0 && at < v.duration) v.currentTime = at; }}
          onLoadedData={() => setHasFrame(true)}
          onPlaying={() => setHasFrame(true)}
          onDurationChange={(e) => setD(e.currentTarget.duration)}
          onPlay={() => setPaused(false)} onPause={() => setPaused(true)}
          onVolumeChange={(e) => setSilent(e.currentTarget.muted || e.currentTarget.volume === 0)}
          onContextMenu={(e) => e.preventDefault()} />
        {squarePreview && !poster && !hasFrame && <img className="player-square-preview" src={squarePreview.url} alt="" draggable={false}
          width={squarePreview.side} height={squarePreview.side} />}
        {hud && <div className="player-hud">{hud.text}</div>}
        <div className={`player-bar viewer-control${pin?.shown ?? true ? '' : ' away'}${isScrubbing ? ' scrubbing' : ''}`} style={{ width: barWidth, transform: `translateX(calc(-50% + ${pin?.dx ?? 0}px))` }}
          onMouseDown={(e) => e.stopPropagation()} onMouseUp={up} onDoubleClick={(e) => e.stopPropagation()}>
          <button className="player-btn" aria-label={paused ? L('viewer.play') : L('viewer.pause')} title={paused ? L('viewer.play') : L('viewer.pause')} onClick={togglePlay}>
            {paused ? <Play size={18} fill="currentColor" strokeWidth={0} /> : <Pause size={18} fill="currentColor" strokeWidth={0} />}
          </button>
          <div className="player-track-area" ref={bar} onPointerDown={scrub} role="slider" aria-label={L('player.position')} aria-valuemin={0} aria-valuemax={d} aria-valuenow={t} aria-valuetext={exactTime(t)}>
            <div className="player-times" aria-hidden><span>{exactTime(t)}</span><span>{timeLeft(t, d)}</span></div>
            <div className="player-track"><div className="player-fill" style={{ width: `${frac * 100}%` }} /></div>
          </div>
          <button className="player-btn player-speed" aria-label={L('player.speed')} title={L('player.speed')}
            onClick={(e) => openMenuBelow(e.currentTarget, SPEEDS.map((r) => ({ label: speedText(r), checked: r === speed, run: () => {
              setSpeed(r);
              const v = video.current;
              if (v && !v.paused) v.playbackRate = r;
            } })))}>{speedText(speed)}</button>
          {canPip && (
            <button className="player-btn" aria-label={L('viewer.pip')} aria-pressed={pip} title={L('viewer.pip')} onClick={() => void togglePip()}>
              <PictureInPicture2 size={16} strokeWidth={2.2} />
            </button>
          )}
          <button className="player-btn" aria-label={silent ? L('player.unmute') : L('player.mute')} title={silent ? L('player.unmute') : L('player.mute')} onClick={toggleSound}>
            {silent ? <VolumeX size={18} strokeWidth={2.1} /> : <Volume2 size={18} strokeWidth={2.1} />}
          </button>
        </div>
      </div>
    );
  },
);
