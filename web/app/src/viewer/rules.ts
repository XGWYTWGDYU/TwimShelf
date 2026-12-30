// What the media viewer does, apart from how it is drawn (ViewerRules.swift has the same rules).

/** The media are not turned while the tags are open: the tags belong to the one on screen. */
export const canTurnPages = (tagsOpen: boolean) => !tagsOpen;

/** Esc puts the tags away first, then the viewer. */
export const escapeCloses = (tagsOpen: boolean): 'tags' | 'viewer' => (tagsOpen ? 'tags' : 'viewer');

// ── where the media is among its post's ──

/** More squares than this would not fit a phone's width. */
export const MAX_SQUARES = 7;

/** One media shows nothing; a few photos are small squares; many, or any video, dots. */
export function stripKind(videos: boolean[]): 'none' | 'squares' | 'dots' {
  if (videos.length < 2) return 'none';
  return videos.length <= MAX_SQUARES && !videos.includes(true) ? 'squares' : 'dots';
}

/** The media under a pointer sliding along `count` marks that share `width`. */
export function markAt(x: number, width: number, count: number): number {
  if (width <= 0) return 0;
  return Math.min(count - 1, Math.max(0, Math.floor((x / width) * count)));
}

/** The media of `items` that belong to the post of `items[index]`: the first and the last. */
export function postRange(items: { post_id: string }[], index: number): [number, number] {
  let lo = index, hi = index;
  while (lo > 0 && items[lo - 1].post_id === items[index].post_id) lo--;
  while (hi < items.length - 1 && items[hi + 1].post_id === items[index].post_id) hi++;
  return [lo, hi];
}

// ── the controls going while a video plays ──

export const REST_AFTER_MS = 2000;

/** Only over a video that plays, with its text closed and no tags beside it, do the controls go. */
export function controlsStay(s: { videoPlaying: boolean; scrubbing: boolean; tagsOpen: boolean; textOpen: boolean }): boolean {
  return !s.videoPlaying || s.scrubbing || s.tagsOpen || s.textOpen;
}

// ── where things go in a window ──

/** The width of the tags beside the media. A narrow window gives them less, never the media nothing. */
export const tagsWidth = (available: number) => Math.min(300, Math.max(220, Math.round(available * 0.45)));

/** The video's bar in a media area this wide. */
export const barWidth = (media: number) => Math.min(520, Math.max(0, media - 40));

/** The post's text at the bottom left: beside the bar where there is room for it, else above. */
export function textPlace(media: number, bar: number | null): { width: number; aboveBar: boolean } {
  if (bar == null) return { width: 680, aboveBar: false };
  const beside = (media - bar) / 2 - 20 - 24;
  return beside >= 260 ? { width: Math.min(680, beside), aboveBar: false } : { width: 680, aboveBar: true };
}

// ── the video's time while it is dragged ──

/** "01:05.30", or "1:02:05.30" from an hour on: the exact place. */
export function exactTime(seconds: number): string {
  const s = isFinite(seconds) && seconds > 0 ? seconds : 0;
  const hundredths = Math.floor(s * 100 + 1e-6);
  const two = (n: number) => String(n).padStart(2, '0');
  const whole = Math.floor(hundredths / 100), h = Math.floor(whole / 3600);
  return `${h ? `${h}:` : ''}${two(Math.floor(whole / 60) % 60)}:${two(whole % 60)}.${two(hundredths % 100)}`;
}

/** What is left: "−01:05". */
export function timeLeft(seconds: number, duration: number): string {
  const left = Math.max(0, Math.round((isFinite(duration) ? duration : 0) - seconds));
  const two = (n: number) => String(n).padStart(2, '0');
  const h = Math.floor(left / 3600);
  return `−${h ? `${h}:` : ''}${two(Math.floor(left / 60) % 60)}:${two(left % 60)}`;
}
