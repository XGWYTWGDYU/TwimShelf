// The core's JSON (Rust serde, snake_case keys), as this front end reads it. Kept by hand: when the
// core's types change (core/src), change them here too.

export type SearchScope = 'mine' | 'ai' | 'both' | 'common';

export type MediaKind = 'photo' | 'video';

export type ReviewFilter = 'any' | 'unreviewed' | 'reviewed';

export type FeedSort = 'none' | 'added_newest' | 'added_oldest' | 'posted_newest' | 'posted_oldest';

export type DownloadRoute = 'auto' | 'fx' | 'cookie';

export type ActionKind = 'trash' | 'restore' | 'purge' | 'folder_add' | 'folder_remove' | 'tag' | 'favorite' | 'unfavorite';

export type RepairResult = 'replaced' | 'replaced_new' | 'from_peers';

export type AiAttemptStep = 'begin' | 'failed' | 'undo';

export interface TagView {
  label: string;
  origin: number;
  models: string[];
}

export interface FeedItem {
  media_id: string;
  post_id: string;
  ordinal: number;
  kind: MediaKind;
  path: string;
  text?: string | null;
  author_name?: string | null;
  screen_name?: string | null;
  url?: string | null;
  tags: TagView[];
  created_at?: string | null;
  bad?: string | null;
  recent: boolean;
  album: boolean;
  favorite: boolean;
  offloaded?: boolean;
  /** [width, height] as displayed; absent until read from the file. */
  size?: [number, number] | null;
}

export interface Folder {
  name: string;
  count: number;
  videos: number;
  cover_id?: string | null;
  cover_path?: string | null;
  cover_video: boolean;
}

export interface FolderOverview {
  folders: Folder[];
  photos: number;
  videos: number;
}

export interface SearchFields {
  tags: boolean;
  text: boolean;
  author: boolean;
}

export interface FeedFilter {
  author?: string | null;
  labels: string[];
  review: ReviewFilter;
  bad_only: boolean;
  folder?: string | null;
  loose_only: boolean;
  album_only: boolean;
  favorite_only: boolean;
  recent_only: boolean;
  kind?: MediaKind | null;
  exclude_terms: string[];
  origins?: number[] | null;
  exclude_folders: string[];
  exclude_recent: boolean;
  exclude_loose: boolean;
  exclude_favorite: boolean;
  require?: SearchFields | null;
}

export interface FeedRequest {
  terms: string[];
  scope: SearchScope;
  seed?: number | null;
  newest_first: boolean;
  /** The photo grids' order (instead of `seed` and `newest_first`). */
  sort: FeedSort;
  fields: SearchFields;
  filter: FeedFilter;
  /** Post cards: a post found through any of its media comes with all of them. */
  whole_posts: boolean;
}

export interface ImportIssue {
  category: string;
  path: string;
  reason: string;
  same_as?: string | null;
  /** For a duplicate: the library's media with the same content. */
  media_id?: string | null;
}

/** A file an import found already in the library, and the library's media of that content
 *  (`item` null: no longer live, in the recycle bin or deleted since). */
export interface ImportDuplicate {
  path: string;
  same_as?: string | null;
  media_id: string;
  item: FeedItem | null;
}

export interface ImportReport {
  posts: number;
  media: number;
  skipped: string[];
  deleted: number;
  duplicate_media: number;
  merged_posts: number;
  posts_without_media: number;
  entries: number;
  system_files: number;
  sidecars: number;
  new_media: number;
  folders: number;
  issues: ImportIssue[];
  report_file?: string | null;
  source?: string | null;
  folder?: string | null;
  folder_added: number;
  to_bin: number;
  renames_restored: number;
  folders_restored: number;
  /** Why it stopped short with something it can still do later: keep the source, try again. */
  incomplete?: string | null;
}

export interface ImportProgress {
  outcome: string;
  running: boolean;
  kind: string;
  folders_done: number;
  folders_total: number;
  files_done: number;
  issues: number;
  current?: string | null;
  waiting: boolean;
}

export interface ExportOptions {
  tags: boolean;
  folders: boolean;
  media_only: boolean;
}

export interface ExportSkip {
  media_id: string;
  post_id: string;
  reason: string;
}

export interface ExportReport {
  posts: number;
  media: number;
  bytes: number;
  trashed: number;
  skipped: ExportSkip[];
}

export interface ExportProgress {
  running: boolean;
  done: number;
  total: number;
  bytes: number;
}

export interface TagCount {
  label: string;
  count: number;
  user: number;
  ai: number;
}

export interface CatalogEntry {
  repo: string;
  format: string;
  role: string;
  name_key: string;
  note_key: string;
  folder: string;
  /** How it fits this device: `recommended`, `usable`, `tooLarge` or `unknown`. */
  tier: string;
  bytes: number;
  recommend_gb: number;
  uncensored: boolean;
  weights?: string | null;
  projector?: string | null;
}

export interface HubDevice {
  /** The GPU's memory (Android), or all of it on Apple devices, whose GPU shares it. */
  memory_bytes?: number | null;
  free_bytes?: number | null;
  mobile: boolean;
  /** The GPU models run on; [no_gpu]: none, on-device models are off here. */
  gpu?: string | null;
  no_gpu: boolean;
}

export interface HubRepo {
  repo: string;
  format: string;
  tier: string;
  architecture?: string | null;
  license?: string | null;
  sha?: string | null;
  params?: number | null;
  estimated_bytes?: number | null;
  downloads: number;
  likes: number;
  claims_uncensored: boolean;
}

export interface HubHidden {
  repo: string;
  reason: string;
}

export interface HubPage {
  device: HubDevice;
  items: HubRepo[];
  hidden: HubHidden[];
  next?: string | null;
}

export interface HubVariant {
  label: string;
  tier: string;
  folder: string;
  weights?: string | null;
  projector?: string | null;
  bytes: number;
  suggested: boolean;
  enough_space: boolean;
}

export interface HubSkipped {
  name: string;
  reason: string;
}

export interface HubDetail {
  repo: HubRepo;
  /** The repo's page on the site it comes from. */
  page_url: string;
  revision: string;
  variants: HubVariant[];
  skipped: HubSkipped[];
  problem?: string | null;
}

export interface CookieAccount {
  id: string;
  label: string;
  auth_token: string;
  ct0: string;
  screen_name?: string | null;
  created_at: number;
}

export interface UpdateInfo {
  version: string;
  page_url: string;
  notes: string;
  asset_name?: string | null;
  asset_url?: string | null;
  asset_size: number;
  asset_digest?: string | null;
}

export interface StorageGroup {
  /** `storage.group.<key>` names it, `storage.group.<key>.detail` says what it holds. */
  key: string;
  bytes: number;
  files: number;
}

export interface StorageUsage {
  groups: StorageGroup[];
  total: number;
}

export interface LibraryStats {
  posts: number;
  photos: number;
  videos: number;
  tags: number;
  pending_jobs: number;
  failed_jobs: number;
  trashed: number;
  bad: number;
  newer_ops: number;
}

export interface TrashItem {
  media_id: string;
  post_id: string;
  ordinal: number;
  kind: MediaKind;
  path: string;
  text?: string | null;
  author_name?: string | null;
  screen_name?: string | null;
  url?: string | null;
  tags: TagView[];
  trashed_at_ms: number;
}

export interface VerifyStatus {
  outcome: string;
  completed_at: number;
  running: boolean;
  checked: number;
  total: number;
  bytes: number;
  bad: number;
  fixed: number;
  finished: boolean;
  current?: string | null;
}

export interface IntegritySummary {
  total: number;
  unchecked: number;
  bad: number;
  last?: VerifyStatus | null;
}

export interface DownloadRequest {
  urls: string[];
  concurrency: number;
  interval_ms: number;
  route: DownloadRoute;
  revive: boolean;
  folder?: string | null;
  mark_recent: boolean;
}

export interface DownloadStatus {
  outcome: string;
  paused: number;
  running: boolean;
  total: number;
  done: number;
  skipped: number;
  failed: number;
  active: string[];
  errors: string[][];
  generation: number;
  recent: string[];
}

export interface DeletedReports {
  reports: number;
  sources: number;
  bytes: number;
}

export interface ActionStamp {
  id: string;
  hlc: number;
  inc: number;
  state: number;
}

export interface ActionReceipt {
  kind: ActionKind;
  label?: string | null;
  folder?: string | null;
  folder_hlc?: number | null;
  epoch: number;
  changes: ActionStamp[];
}

export interface BinSnapshot {
  entries: ActionStamp[];
  pending_count: number;
  epoch: number;
}

export interface MediaScope {
  ids: string[];
  pending_count: number;
  user_tags: Record<string, string[]>;
}

export interface ModelInfo {
  id: string;
  repo?: string | null;
  model_type?: string | null;
  vision: boolean;
  bytes: number;
  path: string;
  /** `mlx` (Apple devices) or `gguf` (llama.cpp: Android, Windows, Linux). */
  format: string;
  /** GGUF only: the weights' file and a vision model's projector, in [path]. */
  weights?: string | null;
  projector?: string | null;
}

export interface ModelDownloadStatus {
  repo: string;
  running: boolean;
  verifying: boolean;
  total_bytes: number;
  done_bytes: number;
  file: string;
  error?: string | null;
  finished: boolean;
}

export interface MediaRef {
  media_id: string;
  path: string;
  kind: string;
  text?: string | null;
}

export interface InterruptedModel {
  repo: string;
  bytes: number;
}

export interface AiFailure {
  media_id: string;
  model: string;
  attempts: number;
  reason: string;
  at: number;
}

export interface CookieCheck {
  screen_name?: string | null;
  name?: string | null;
  error?: string | null;
}

export interface PeerInfo {
  device: string;
  name: string;
  last_sync: number;
  last_error?: string | null;
  addr: string;
  clock_skew_ms?: number | null;
  clock_warning: boolean;
  keeps_originals?: boolean | null;
  server?: boolean;
}

export type OffloadPolicy =
  | { mode: 'low_disk'; min_free: number }
  | { mode: 'target'; bytes: number };

export interface OffloadStatus {
  offloading: boolean;
  policy: OffloadPolicy;
  offloaded: number;
  offloaded_bytes: number;
  /** Originals not here (offloaded, or still coming back after switching off): no backup then. */
  away?: number;
  full_apps: number;
  full_server: boolean;
  can_switch_on: boolean;
  /** this device is the server: it keeps every original and has no switch */
  server?: boolean;
}

export interface OffloadSwitchResult {
  switched?: boolean;
  reason?: string;
  full_apps?: number;
  full_server?: boolean;
  needed?: number;
  free?: number;
}

export interface OffloadRunResult {
  previews_made: number;
  removed: number;
  freed_bytes: number;
  still_needed: number;
}

export interface MediaEnsureStatus {
  state: 'running' | 'done' | 'unavailable' | 'cancelled' | 'failed';
  size: number;
  done: number;
  error?: string | null;
}

export interface MediaViewPath {
  path: string;
  original: boolean;
}

export interface JoinState {
  running: boolean;
  account_key?: string | null;
  error?: string | null;
}

export interface Transfer {
  received: number;
  total: number;
  total_bytes: number;
  bytes: number;
  current_size: number;
  current_done: number;
  last_path?: string | null;
}

export interface SyncStatus {
  account_id?: string | null;
  /** the identity this install had, if another device turned out to have the same one */
  renewed_from?: string | null;
  device_id: string;
  device_name: string;
  port?: number | null;
  pairing_code?: string | null;
  pairing_seconds_left?: number | null;
  peers: PeerInfo[];
  syncing: number;
  changes: number;
  join: JoinState;
  receiving?: Transfer | null;
  failed: Record<string, string>;
  /** Devices with a session running now. */
  in_session: string[];
}

export interface ThumbnailItem {
  media_id: string;
  path: string;
  kind: MediaKind;
}

export interface ThumbnailResult {
}

export interface ThumbnailImage {
  path: string;
}

export interface ThumbnailVideo {
}

export interface DiscoveredPeer {
  device: string;
  name: string;
  account?: string | null;
  /** mac, iphone, ipad, android-phone, android-tablet, windows, linux (null: not said). */
  kind?: string | null;
  host?: string | null;
  port?: number | null;
}

export interface DiscoveryStatus {
  network_ok: boolean;
  running: boolean;
  peers: DiscoveredPeer[];
  error?: string | null;
}

export interface ShareStaged {
  items: FeedItem[];
}
