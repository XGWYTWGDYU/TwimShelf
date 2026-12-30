library;

import 'dart:convert';
import 'src/native.dart';
import 'src/models.dart';
export 'src/models.dart';
export 'src/pet.dart';

/// Runs [work] — calls into the core — off the UI, in another isolate.
Future<R> coreRunAsync<R>(R Function() work) => runAsync(work);

class CoreError implements Exception {
  const CoreError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Why the core could not tag a picture (core/src/ai/error.rs): [kind] is `badUrl`, `http`,
/// `noModel`, `empty`, `invalidResponse`, `transport`, `timeout`, `cancelled`, `unreadable`,
/// `badTags`, `noTags`, `noGpu` or `engine`.
class AiError extends CoreError {
  const AiError(this.kind, {this.status, this.detail = ''}) : super(kind);
  final String kind;
  final int? status;
  /// Sanitized text from the service or engine, never a request, header or credential.
  final String detail;
}

/// Decode failures can be handled without parsing a localized message.
class ThumbnailNotDecodable extends CoreError {
  const ThumbnailNotDecodable() : super('not_decodable');
}

/// The process-wide native library is shared by calls made from any Dart isolate.
class Core {
  Core._();
  static final _bindings = createBindings();
  static T _call<T>(T Function(NArena) action) => withArena(action);
  /// [_read], with an [AiError] for what the tagging functions report.
  static Object? _readAi(NStr pointer) {
    if (isNullNStr(pointer)) throw const CoreError('core.noResult');
    try {
      final envelope = jsonDecode(readNStr(pointer)) as Map<String, dynamic>;
      final ai = envelope['ai'];
      if (ai is Map) throw AiError(ai['kind'] as String? ?? 'engine', status: ai['status'] as int?, detail: ai['detail'] as String? ?? '');
      if (envelope.containsKey('error')) throw CoreError(envelope['error'] as String);
      return envelope['ok'];
    } finally {
      _bindings.tl_string_free(pointer);
    }
  }

  // ---- tagging with a vision model (core/src/ai): the core prepares the picture, asks the model
  // (this device's GPU, or a service) and reads the tags out of its reply

  /// Where the on-device engine (llama.cpp) is (Android: the app's native libraries).
  static void setAiEngineDirectory(String dir) => _call((arena) => _bindings.tl_ai_set_engine_dir(_string(dir, arena)));

  /// The tags for one picture: a request as core/src/ai/mod.rs takes it (`job`, `model`, `image`,
  /// `existing`, `vocabulary`, `post_text`, `prompt`). `{tags, device?, ms}`; [AiError] otherwise.
  /// Blocks until the model answers: run it with [coreRunAsync].
  static Map<String, dynamic> aiTag(Map<String, Object?> request) => _call((arena) =>
      _readAi(_bindings.tl_ai_tag(_string(jsonEncode(request), arena))) as Map<String, dynamic>);

  /// Calls off the tagging job named [job].
  static void aiCancel(String job) => _call((arena) => _bindings.tl_ai_cancel(_string(job, arena)));

  // ---- the tagging queue (core/src/tagging/mod.rs)

  /// A `Start`: `{model, title, scope: new | media | all, media, replace_old, auto}`.
  static TaggingStatus taggingStart(Map<String, Object?> start) => _call((arena) =>
      TaggingStatus.fromJson(_read(_bindings.tl_tagging_start(_string(jsonEncode(start), arena))) as Map<String, dynamic>));

  /// `stop` (automatic runs too, until asked for), `cancel`, `end` (blocks until the run is over),
  /// `pause` or `resume`.
  static void taggingControl(String step) =>
      _call((arena) => _read(_bindings.tl_tagging_control(_string(step, arena))));

  /// Once it is past [seen], or after [waitMs] (blocks meanwhile). Whoever asks answers `wants`.
  static TaggingStatus taggingStatus(int seen, int waitMs) => _call((arena) =>
      TaggingStatus.fromJson(_read(_bindings.tl_tagging_status(seen, waitMs, true)) as Map<String, dynamic>));

  /// The picture the status wants (copied; none: it cannot be read).
  static void taggingFrame(String media, String? picture) => _call((arena) =>
      _read(_bindings.tl_tagging_frame(_string(media, arena), _string(picture ?? '', arena))));

  /// The models a service (`{url, model?, key?}`) offers.
  static List<String> aiServiceModels(Map<String, Object?> service) => _call((arena) =>
      (_readAi(_bindings.tl_ai_service_models(_string(jsonEncode(service), arena))) as List).cast<String>());

  /// The services the person added (外部模型), the same on every device of the account:
  /// `{id, name, url, model, title, host, origin}`.
  static List<Map<String, dynamic>> aiServices() => (_read(_bindings.tl_ai_services()) as List).cast<Map<String, dynamic>>();
  /// Adds or changes one, as [aiServices] gives it. An address that cannot be asked: an [AiError]
  /// `badUrl`.
  static Map<String, dynamic> aiServiceSave(Map<String, Object?> service) =>
      _call((arena) => _readAi(_bindings.tl_ai_service_save(_string(jsonEncode(service), arena))) as Map<String, dynamic>);
  /// One being typed, as [aiServiceSave] would give it back; nothing is kept.
  static Map<String, dynamic> aiServiceCheck(Map<String, Object?> service) =>
      _call((arena) => _readAi(_bindings.tl_ai_service_check(_string(jsonEncode(service), arena))) as Map<String, dynamic>);
  /// Removes one and its prompt (the app removes its key first).
  static void aiServiceRemove(String id) => _call((arena) {
        _read(_bindings.tl_ai_service_remove(_string(id, arena)));
      });
  /// The prompt [model] tags with, as [aiDefaultPrompt].
  static Map<String, dynamic> aiPrompt(String model, String language) =>
      _call((arena) => _read(_bindings.tl_ai_prompt(_string(model, arena), _string(language, arena))) as Map<String, dynamic>);
  static void aiPromptSave(String model, Map<String, String> prompt) => _call((arena) {
        _read(_bindings.tl_ai_prompt_save(_string(model, arena), _string(jsonEncode(prompt), arena)));
      });
  /// The tagger to use here: [current] while it is there, else one of the installed (null: none).
  static String? aiTagger(String? current) =>
      _call((arena) => _read(_bindings.tl_ai_tagger(_string(current ?? '', arena), 0)) as String?);

  /// What this device has for on-device AI: `{engine, gpus: [{name, backend, description, type,
  /// free, total}], memory, chosen}`. No GPU: on-device AI is off (never the processor).
  static Map<String, dynamic> aiHardware() => _read(_bindings.tl_ai_hardware()) as Map<String, dynamic>;

  /// The default tagging prompt in a language (`core/prompts/<language>.txt`): `{system, prompt,
  /// context, existing, vocabulary}`.
  static Map<String, dynamic> aiDefaultPrompt(String language) =>
      _call((arena) => _read(_bindings.tl_ai_default_prompt(_string(language, arena))) as Map<String, dynamic>);

  /// Frees the on-device model now.
  static void aiUnload() => _bindings.tl_ai_unload();
  static NStr _string(String? value, NArena arena) => toNStr(value, arena);
  static Object? _read(NStr pointer) {
    if (isNullNStr(pointer)) throw const CoreError('core.noResult');
    try {
      final envelope =
          jsonDecode(readNStr(pointer)) as Map<String, dynamic>;
      if (envelope.containsKey('error'))
        throw CoreError(envelope['error'] as String);
      if (!envelope.containsKey('ok'))
        throw const CoreError('core.emptyResult');
      return envelope['ok'];
    } finally {
      _bindings.tl_string_free(pointer);
    }
  }

  static void setLanguage(String tag) => _call((arena) {
        _bindings.tl_set_language(_string(tag, arena));
      });
  static void setAppName(String name) => _call((arena) {
        _bindings.tl_set_app_name(_string(name, arena));
      });
  static bool open(String dir) =>
      _call((arena) => _bindings.tl_open(_string(dir, arena)));
  /// The feed, read in the core's compact form (`PackedFeed` in core/src/library.rs: each post
  /// and tag list once, paths relative to the library), a quarter of the data for a large
  /// library; every media of a post shares one copy of its text.
  /// Asks what a search means (`Question` in core/src/search/mod.rs), its condition words in [language].
  static Object? search(Map<String, Object?> question, String language) => _call((arena) =>
      _read(_bindings.tl_search(_string(jsonEncode(question), arena), _string(language, arena))));

  /// The list under the search field (`core/src/search/suggest.rs`), its condition words in [language].
  static List<Map<String, dynamic>> searchSuggest(Map<String, Object?> ask, String language) => _call((arena) =>
      (_read(_bindings.tl_search_suggest(_string(jsonEncode(ask), arena), _string(language, arena))) as List).cast<Map<String, dynamic>>());

  static List<FeedItem> feed(FeedRequest requestJson) => _call((arena) {
        final value = _read(_bindings
            .tl_feed_packed(_string(jsonEncode(requestJson.toJson()), arena)));
        return unpackFeed(value as Map<String, dynamic>);
      });

  /// Items of a `PackedFeed`.
  /// Whether media sizes are still being read in the background.
  static bool mediaSizesFilling() => _bindings.tl_media_sizes_filling();

  static List<FeedItem> unpackFeed(Map<String, dynamic> packed) {
    final root = packed['root'] as String;
    final posts = packed['posts'] as List;
    final lists = (packed['tag_lists'] as List)
        .map((l) => (l as List).map((t) {
              final f = t as List;
              return TagView(label: f[0] as String, origin: (f[1] as num).toInt(),
                  models: (f[2] as List).cast<String>());
            }).toList(growable: false))
        .toList(growable: false);
    final off = (packed['offloaded'] as List?)?.map((e) => (e as num).toInt()).toSet() ?? const <int>{};
    final media = packed['media'] as List;
    return List<FeedItem>.generate(media.length, (idx) {
      final f = media[idx] as List;
      final p = posts[(f[1] as num).toInt()] as Map<String, dynamic>;
      final path = f[4] as String;
      final bad = f[6] as String;
      return FeedItem(
        media_id: f[0] as String,
        post_id: p['id'] as String,
        ordinal: (f[2] as num).toInt(),
        kind: f[3] == 'v' ? MediaKind.video : MediaKind.photo,
        path: path.startsWith('/') || path.contains(':') ? path : root + path,
        text: p['text'] as String?,
        author_name: p['author_name'] as String?,
        screen_name: p['screen_name'] as String?,
        url: p['url'] as String?,
        created_at: p['created_at'] as String?,
        tags: lists[(f[5] as num).toInt()],
        bad: bad.isEmpty ? null : bad,
        recent: p['recent'] as bool? ?? false,
        album: p['album'] as bool? ?? false,
        favorite: f.length > 9 ? (f[9] as bool? ?? false) : false,
        offloaded: off.contains(idx),
        width: (f[7] as num).toInt(),
        height: (f[8] as num).toInt(),
      );
    });
  }
  static ImportReport importLegacyDirectory(String dir) => _call((arena) {
        final value =
            _read(_bindings.tl_import_legacy_dir(_string(dir, arena)));
        return ImportReport.fromJson(value as Map<String, dynamic>);
      });
  static Future<ImportReport> importLegacyDirectoryAsync(String dir) =>
      runAsync(() => importLegacyDirectory(dir));
  static Future<ImportReport> importPackAsync(String path,
          [String folder = '', String password = '']) =>
      runAsync(() => _call((arena) {
            final value = _read(_bindings.tl_import_pack_sealed(
                _string(path, arena),
                _string(folder, arena),
                _string(password, arena)));
            return ImportReport.fromJson(value as Map<String, dynamic>);
          }));

  /// Whether a pack has a password, and whether this one ('' = none) opens it.
  static Future<({bool sealed, bool opens})> packLockAsync(String path,
          [String password = '']) =>
      runAsync(() => _call((arena) {
            final value = _read(_bindings.tl_pack_lock(
                _string(path, arena), _string(password, arena))) as Map;
            return (
              sealed: value['sealed'] as bool,
              opens: value['opens'] as bool
            );
          }));
  static ExportReport _rawExportMedia(Map<String, dynamic> argsJson) =>
      _call((arena) {
        final value = _read(
            _bindings.tl_export_media(_string(jsonEncode(argsJson), arena)));
        return ExportReport.fromJson(value as Map<String, dynamic>);
      });

  static List<String> bookmarkURLs(String path) => _call((arena) {
        final value = _read(_bindings.tl_parse_bookmarks(_string(path, arena)));
        return (value as List).map((v) => v as String).toList();
      });
  /// The post links in a text, each once, as `https://x.com/<user>/status/<id>`. Needs no library.
  static List<String> postLinks(String text) =>
      _call((arena) => (_read(_bindings.tl_post_links(_string(text, arena))) as List).cast<String>());

  /// What runs in the background, a card per kind of work (`core/src/activity.rs`).
  static List<Map<String, dynamic>> activity() => (_read(_bindings.tl_activity()) as List).cast<Map<String, dynamic>>();

  /// The links waiting to be downloaded, the options they go with and the download itself:
  /// `{route, concurrency, intervalMs, folder, queue, phase, damaged, status}`.
  static Future<Map<String, dynamic>> outboxAsync() =>
      runAsync(() => _read(_bindings.tl_outbox()) as Map<String, dynamic>);
  /// Changes them (`core/src/download/outbox.rs`, `Ask`); answers as [outboxAsync].
  static Future<Map<String, dynamic>> outboxAskAsync(Map<String, Object?> ask) =>
      runAsync(() => _call((arena) => _read(_bindings.tl_outbox_ask(_string(jsonEncode(ask), arena))) as Map<String, dynamic>));
  static DownloadStatus? downloadStatus() => _call((arena) {
        final value = _read(_bindings.tl_download_status());
        return value == null
            ? null
            : DownloadStatus.fromJson(value as Map<String, dynamic>);
      });
  static Future<DownloadStatus?> downloadStatusAsync() =>
      runAsync(() => downloadStatus());
  static void cancelDownload() => _call((arena) {
        _bindings.tl_download_cancel();
      });
  static void setCookies(String authToken, String ct0) => _call((arena) {
        _bindings.tl_set_cookies(
            _string(authToken, arena), _string(ct0, arena));
      });
  static List<CookieAccount> cookiesList() => _call((arena) {
        final value = _read(_bindings.tl_cookies_list());
        return (value as List)
            .map((v) => CookieAccount.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static CookieAccount saveCookie({
    String? id,
    String label = '',
    required String authToken,
    required String ct0,
    String? screenName,
  }) =>
      _call((arena) {
        final body = jsonEncode({
          'id': id,
          'label': label,
          'auth_token': authToken,
          'ct0': ct0,
          'screen_name': screenName,
        });
        final value = _read(_bindings.tl_cookie_save(_string(body, arena)));
        return CookieAccount.fromJson(value as Map<String, dynamic>);
      });
  static bool deleteCookie(String id) => _call((arena) {
        final value = _read(_bindings.tl_cookie_delete(_string(id, arena)));
        return value as bool;
      });
  static void addTag(String label, String mediaId, {bool ai = false}) =>
      _call((arena) {
        _read(_bindings.tl_tag(
            _string(mediaId, arena), _string(label, arena), ai ? 2 : 1));
      });
  static void removeTag(String label, String mediaId) => _call((arena) {
        _read(
            _bindings.tl_untag(_string(mediaId, arena), _string(label, arena)));
      });
  static List<TagCount> allTags() => _call((arena) {
        final value = _read(_bindings.tl_all_tags());
        return (value as List)
            .map((v) => TagCount.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static LibraryStats stats() => _call((arena) {
        final value = _read(_bindings.tl_stats());
        return LibraryStats.fromJson(value as Map<String, dynamic>);
      });
  /// 检查更新 (GitHub builds): the newer release to offer, null when this build is current. The
  /// core decides whether it is time to look (once a day unless [manual]; `checked`) and whether
  /// the version is shown (not one that was [skipped]). Blocks on the network: run it off the UI
  /// isolate.
  static ({bool checked, UpdateInfo? info}) checkUpdate({required String repo, required String current, List<String> suffixes = const [], String? arch,
          bool manual = false, int lastCheck = 0, String? skipped}) => _call((arena) {
        // the Flutter app's own releases (flutter-v<version>), as the version in pubspec.yaml
        final q = {'repo': repo, 'current': current, 'suffixes': suffixes, 'flutter': true, 'arch': arch, 'product': 'flutter', 'manual': manual, 'last_check': lastCheck, 'skipped': skipped};
        final value = _read(_bindings.tl_update_check(_string(jsonEncode(q), arena))) as Map<String, dynamic>;
        final info = value['info'];
        return (checked: value['checked'] as bool, info: info == null ? null : UpdateInfo.fromJson(info as Map<String, dynamic>));
      });
  /// The installer being downloaded, in bytes (total 0: not told). Cheap: may be polled.
  static ({int done, int total}) updateProgress() => _call((arena) {
        final value = _read(_bindings.tl_update_progress()) as Map<String, dynamic>;
        return (done: (value['done'] as num).toInt(), total: (value['total'] as num).toInt());
      });
  /// At launch: removes what earlier updates left in [dir] (cut-off downloads, used installers).
  static void tidyUpdates(String dir) => _call((arena) {
        _read(_bindings.tl_update_tidy(_string(dir, arena)));
      });
  /// Downloads and checks the release's installer into [dir]; its path. Blocks.
  static String downloadUpdate(UpdateInfo info, String dir) => _call((arena) {
        final value = _read(_bindings.tl_update_download(_string(jsonEncode(info.toJson()), arena), _string(dir, arena)));
        return value as String;
      });
  /// 存储空间 by group; [extra] are the app's own places (key → path). Walks folders: run it
  /// off the UI isolate.
  static StorageUsage storageUsage(Map<String, List<String>> extra) => _call((arena) {
        final value = _read(_bindings.tl_storage_usage(_string(_places(extra), arena)));
        return StorageUsage.fromJson(value as Map<String, dynamic>);
      });

  /// Clears groups of 存储空间 (thumbnails, cache, bin) among the app's own places; what stayed and
  /// why (a null reason: used within the last hour; the bin has no path). Off the UI isolate too.
  static List<({String path, String? reason})> storageClear(Set<String> keys, Map<String, List<String>> extra) => _call((arena) => [
        for (final k in _read(_bindings.tl_storage_clear(_string(jsonEncode([...keys]), arena), _string(_places(extra), arena))) as List)
          (path: (k as Map<String, dynamic>)['path'] as String, reason: k['reason'] as String?),
      ]);
  static String _places(Map<String, List<String>> extra) => jsonEncode([
        for (final e in extra.entries)
          for (final p in e.value) {'key': e.key, 'path': p}
      ]);
  /// A shared link: downloads into the staging folder [dir], not the library. Blocks: off the main
  /// isolate.
  static ShareStaged shareStage(String dir, List<String> urls, {String route = 'auto'}) => _call((arena) {
        final value = _read(_bindings.tl_share_stage(_string(dir, arena), _string(jsonEncode(urls), arena), _string(route, arena))) as Map<String, dynamic>;
        return ShareStaged(
          items: [for (final i in value['items'] as List) FeedItem.fromJson(i as Map<String, dynamic>)],
          failed: [for (final f in value['failed'] as List) (link: (f as List)[0] as String, reason: f[1] as String)],
        );
      });

  /// The staging folder [dir] as a `.tlpack` at [out], to import when the person says so.
  static void sharePack(String dir, String out) => _call((arena) {
        _read(_bindings.tl_share_pack(_string(dir, arena), _string(out, arena)));
      });

  /// Imports one share of the inbox and removes its folder; [failed] says why the rest stayed.
  static ({List<ImportReport> reports, String? failed}) shareTakeIn(String dir) => _call((arena) {
        final value = _read(_bindings.tl_share_take_in(_string(dir, arena))) as Map<String, dynamic>;
        return (
          reports: [for (final r in value['reports'] as List) ImportReport.fromJson(r as Map<String, dynamic>)],
          failed: value['failed'] as String?,
        );
      });

  /// Why the media is marked damaged, or null when nothing is wrong with its file.
  static String? reportThumbnailFailed(String mediaId) => _call((arena) =>
      _read(_bindings.tl_report_thumbnail_failed(_string(mediaId, arena))) as String?);
  static void wipe({bool includeModels = false}) => _call((arena) {
        _read(_bindings.tl_wipe(includeModels));
      });
  static Future<void> wipeAsync({bool includeModels = false}) =>
      runAsync(() => wipe(includeModels: includeModels));
  static String syncNewAccount() => _call((arena) {
        final value = _read(_bindings.tl_sync_new_account());
        return value as String;
      });
  /// Starts finding the account's devices and syncing with them (after [syncStart]).
  static void discoveryStart(String serviceType, String deviceName, [String deviceKind = '']) => _call((arena) {
        _read(_bindings.tl_discovery_start(_string(serviceType, arena), _string(deviceName, arena), _string(deviceKind, arena)));
      });
  static DiscoveryStatus discoveryStatus() => _call((arena) =>
      DiscoveryStatus.fromJson(_read(_bindings.tl_discovery_status()) as Map<String, dynamic>));
  /// The library changed on this device: sync shortly.
  static void discoveryChanged() => _bindings.tl_discovery_changed();
  static void discoveryRediscover() => _bindings.tl_discovery_rediscover();
  static void discoveryStop() => _bindings.tl_discovery_stop();

  static int syncStart(String accountKeyHex, String deviceName) =>
      _call((arena) {
        final value = _read(_bindings.tl_sync_start(
            _string(accountKeyHex, arena), _string(deviceName, arena)));
        return (value as num).toInt();
      });
  static SyncStatus syncStatus() => _call((arena) {
        final value = _read(_bindings.tl_sync_status());
        return SyncStatus.fromJson(value as Map<String, dynamic>);
      });
  static int syncRestartListener() => _call((arena) {
        final value = _read(_bindings.tl_sync_restart_listener());
        return (value as num).toInt();
      });
  static Future<int> syncRestartListenerAsync() =>
      runAsync(() => syncRestartListener());
  static String syncPairBegin() => _call((arena) {
        final value = _read(_bindings.tl_sync_pair_begin());
        return value as String;
      });
  static void syncPairCancel() => _call((arena) {
        _bindings.tl_sync_pair_cancel();
      });
  static void syncJoin(String host, int port, String code) => _call((arena) {
        _read(_bindings.tl_sync_join(
            _string(host, arena), port, _string(code, arena)));
      });
  static void syncReset() => _call((arena) {
        _bindings.tl_sync_reset();
      });
  static void setModelsDirectory(String dir) => _call((arena) {
        _read(_bindings.tl_set_models_dir(_string(dir, arena)));
      });
  /// The models offered for download in [format] (`mlx` or `gguf`).
  static List<CatalogEntry> modelCatalog(String format) => _call((arena) {
        final value = _read(_bindings.tl_model_catalog(_string(format, arena)));
        return (value as List).map((v) => CatalogEntry.fromJson(v as Map<String, dynamic>)).toList();
      });
  /// This device as the model store sees it.
  /// Where models come from: `huggingface` or `modelscope`.
  static String modelSource() => _call((arena) => _read(_bindings.tl_model_source()) as String);
  static void setModelSource(String name) => _call((arena) {
        _read(_bindings.tl_set_model_source(_string(name, arena)));
      });
  /// What interrupted downloads left, bytes by repo: downloading one again goes on from there.
  static Map<String, int> interruptedModels() => _call((arena) => {
        for (final m in _read(_bindings.tl_models_interrupted()) as List) (m as Map)['repo'] as String: (m['bytes'] as num).toInt(),
      });
  static HubDevice? hubDevice() => _call((arena) {
        final value = _read(_bindings.tl_hub_device());
        return value == null ? null : HubDevice.fromJson(value as Map<String, dynamic>);
      });
  /// The model store's results. Waits on the network: off the drawing thread.
  static HubPage hubSearch(String format, String query, bool uncensored, String? next) => _call((arena) {
        final request = jsonEncode({'format': format, 'query': query, 'uncensored': uncensored, 'next': next});
        return HubPage.fromJson(_read(_bindings.tl_hub_search(_string(request, arena))) as Map<String, dynamic>);
      });
  /// One repo's real files and sizes. Waits on the network: off the drawing thread.
  static HubDetail hubRepo(String format, String repo) => _call((arena) =>
      HubDetail.fromJson(_read(_bindings.tl_hub_repo(_string(format, arena), _string(repo, arena))) as Map<String, dynamic>));
  /// Starts a model's download from the store; progress through [modelStatus].
  static void hubInstall({required String format, required String repo, String? revision, String? weights, String? projector, required int bytes, required String folder}) => _call((arena) {
        final request = jsonEncode({'format': format, 'repo': repo, 'revision': revision, 'weights': weights, 'projector': projector, 'bytes': bytes, 'folder': folder});
        _read(_bindings.tl_hub_install(_string(request, arena)));
      });
  static ModelDownloadStatus? modelStatus() => _call((arena) {
        final value = _read(_bindings.tl_model_status());
        return value == null
            ? null
            : ModelDownloadStatus.fromJson(value as Map<String, dynamic>);
      });
  static void cancelModelDownload() => _call((arena) {
        _bindings.tl_model_cancel();
      });
  static List<ModelInfo> installedModels() => _call((arena) {
        final value = _read(_bindings.tl_models_installed());
        return (value as List)
            .map((v) => ModelInfo.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static void deleteModel(String id) => _call((arena) {
        _read(_bindings.tl_model_delete(_string(id, arena)));
      });
  static List<AiFailure> aiFailures() => _call((arena) {
        final value = _read(_bindings.tl_ai_failures());
        return (value as List)
            .map((v) => AiFailure.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static int aiFailuresClear() => _call((arena) {
        final value = _read(_bindings.tl_ai_failures_clear());
        return (value as num).toInt();
      });
  static String? setting(String key) => _call((arena) {
        final value = _read(_bindings.tl_setting(_string(key, arena)));
        return value == null ? null : value as String;
      });
  static void setSetting(String key, String? value) => _call((arena) {
        _read(_bindings.tl_set_setting(
            _string(key, arena), _string(value, arena)));
      });
  static List<int> _rawAiCounts() => _call((arena) {
        final value = _read(_bindings.tl_ai_counts());
        return (value as List).map((v) => (v as num).toInt()).toList();
      });
  static int epoch() => _call((arena) {
        final value = _read(_bindings.tl_epoch());
        return (value as num).toInt();
      });
  static void _aiApply(Map<String, dynamic> json) => _call((arena) {
        _read(_bindings.tl_ai_apply(_string(jsonEncode(json), arena)));
      });
  static List<ModelInfo> syncPeerModels(String host, int port) =>
      _call((arena) {
        final value =
            _read(_bindings.tl_sync_peer_models(_string(host, arena), port));
        return (value as List)
            .map((v) => ModelInfo.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static Future<List<ModelInfo>> syncPeerModelsAsync(String host, int port) =>
      runAsync(() => syncPeerModels(host, port));
  static void syncPullModel(
          String host, int port, String id, String label, int total) =>
      _call((arena) {
        _read(_bindings.tl_sync_pull_model(_string(host, arena), port,
            _string(id, arena), _string(label, arena), total));
      });
  static Future<void> syncPullModelAsync(
          String host, int port, String id, String label, int total) =>
      runAsync(() => syncPullModel(host, port, id, label, total));
  static int _rawTrash(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_trash(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static int _rawRestore(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_trash_restore(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static int _rawPurge(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_trash_purge(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static int emptyTrash() => _call((arena) {
        final value = _read(_bindings.tl_trash_empty());
        return (value as num).toInt();
      });
  static List<TrashItem> trashList() => _call((arena) {
        final value = _read(_bindings.tl_trash_list());
        return (value as List)
            .map((v) => TrashItem.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static int trashKeepDays() => _call((arena) {
        final value = _read(_bindings.tl_trash_keep_days());
        return (value as num).toInt();
      });
  static void setTrashKeepDays(int days) => _call((arena) {
        _read(_bindings.tl_set_trash_keep_days(days));
      });
  static int expireTrash() => _call((arena) {
        final value = _read(_bindings.tl_trash_expire());
        return (value as num).toInt();
      });
  static String? reportBad(String mediaId) => _call((arena) {
        final value = _read(_bindings.tl_report_bad(_string(mediaId, arena)));
        return value == null ? null : value as String;
      });
  static RepairResult repair(String mediaId) => _call((arena) {
        final value = _read(_bindings.tl_repair(_string(mediaId, arena)));
        return RepairResult.values.firstWhere((e) => e.wireValue == value);
      });
  static Future<RepairResult> repairAsync(String mediaId) =>
      runAsync(() => repair(mediaId));
  static ImportProgress? importStatus() => _call((arena) {
        final value = _read(_bindings.tl_import_status());
        return value == null
            ? null
            : ImportProgress.fromJson(value as Map<String, dynamic>);
      });
  static Future<ImportProgress?> importStatusAsync() =>
      runAsync(() => importStatus());
  static List<List<Object?>> _rawImportReports() => _call((arena) {
        final value = _read(_bindings.tl_import_reports());
        return (value as List)
            .map((v) => (v as List).toList())
            .toList();
      });

  static ImportReport importReport(String path) => _call((arena) {
        final value = _read(_bindings.tl_import_report(_string(path, arena)));
        return ImportReport.fromJson(value as Map<String, dynamic>);
      });
  static Future<ImportReport> importReportAsync(String path) =>
      runAsync(() => importReport(path));
  /// A record's duplicates with the library's media of the same content.
  static List<ImportDuplicate> importDuplicates(String report) => _call((arena) {
        final value = _read(_bindings.tl_import_duplicates(_string(report, arena)));
        return (value as List)
            .map((v) => ImportDuplicate.fromJson(v as Map<String, dynamic>))
            .toList();
      });
  static Future<List<ImportDuplicate>> importDuplicatesAsync(String report) =>
      runAsync(() => importDuplicates(report));
  static int exportImportIssues(String report, String outZip) => _call((arena) {
        final value = _read(_bindings.tl_import_export_issues(
            _string(report, arena), _string(outZip, arena)));
        return (value as num).toInt();
      });
  static Future<int> exportImportIssuesAsync(String report, String outZip) =>
      runAsync(() => exportImportIssues(report, outZip));
  static String renameTag(String from, String to) => _call((arena) {
        final value = _read(
            _bindings.tl_rename_tag(_string(from, arena), _string(to, arena)));
        return value as String;
      });
  static List<List<Object?>> _rawMediaTags(String mediaId) => _call((arena) {
        final value = _read(_bindings.tl_media_tags(_string(mediaId, arena)));
        return (value as List)
            .map((v) => (v as List).toList())
            .toList();
      });
  /// The tags a media has now, with whose each one is (not which models proposed it: only the feed
  /// says that).
  static List<TagView> mediaTagViews(String mediaId) => [
        for (final r in _rawMediaTags(mediaId)) TagView(label: r.first as String, origin: (r.last as num).toInt()),
      ];
  static List<List<Object?>> _rawFolders() => _call((arena) {
        final value = _read(_bindings.tl_folders());
        return (value as List)
            .map((v) => (v as List).toList())
            .toList();
      });
  static int deleteTag(String label) => _call((arena) {
        final value = _read(_bindings.tl_delete_tag(_string(label, arena)));
        return (value as num).toInt();
      });
  static int removeAITags() => _call((arena) {
        final value = _read(_bindings.tl_remove_ai_tags());
        return (value as num).toInt();
      });
  static FolderOverview folderOverview() => _call((arena) {
        final value = _read(_bindings.tl_folder_overview());
        return FolderOverview.fromJson(value as Map<String, dynamic>);
      });
  static List<String> mediaFolders(String mediaId) => _call((arena) {
        final value =
            _read(_bindings.tl_media_folders(_string(mediaId, arena)));
        return (value as List).map((v) => v as String).toList();
      });
  static String createFolder(String name) => _call((arena) {
        final value = _read(_bindings.tl_create_folder(_string(name, arena)));
        return value as String;
      });
  static void deleteFolder(String name) => _call((arena) {
        _read(_bindings.tl_delete_folder(_string(name, arena)));
      });
  static int _rawRenameFolder(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_rename_folder(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static int _rawAddToFolder(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_folder_add(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static int _rawRemoveFromFolder(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_folder_remove(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static ImportReport importLooseZip(String path, [String folder = '']) =>
      _call((arena) {
        final value = _read(_bindings.tl_import_loose_zip(
            _string(path, arena), _string(folder, arena)));
        return ImportReport.fromJson(value as Map<String, dynamic>);
      });
  static Future<ImportReport> importLooseZipAsync(String path,
          [String folder = '']) =>
      runAsync(() => importLooseZip(path, folder));
  static ExportReport exportBackup(String outPath) => _call((arena) {
        final value =
            _read(_bindings.tl_export_backup(_string(outPath, arena)));
        return ExportReport.fromJson(value as Map<String, dynamic>);
      });
  /// Encrypted when there is a password.
  static Future<ExportReport> exportBackupAsync(String outPath,
          {String? password}) =>
      runAsync(() => password == null
          ? exportBackup(outPath)
          : _call((arena) {
              final value = _read(_bindings.tl_export_backup_sealed(
                  _string(outPath, arena), _string(password, arena)));
              return ExportReport.fromJson(value as Map<String, dynamic>);
            }));
  /// A line for the diagnostics ([level] "info", "warn" or "error"); works before [open].
  static void record(String level, String area, String message) => _call((arena) {
        _bindings.tl_record(_string(level, arena), _string(area, arena), _string(message, arena));
      });

  /// The files an export would hold: name, size, and text (only its end when `cut`).
  static Future<List<({String name, int bytes, String text, bool cut})>> diagnosticsPreview(Map<String, dynamic> appInfoJson) => runAsync(() => _call((arena) {
        final value = _read(_bindings.tl_diagnostics_preview(_string(jsonEncode(appInfoJson), arena)));
        return [
          for (final f in (value as List).cast<Map<String, dynamic>>())
            (name: f['name'] as String, bytes: f['bytes'] as int, text: f['text'] as String, cut: f['cut'] as bool),
        ];
      }));
  static int exportDiagnostics(
          String outPath, Map<String, dynamic> appInfoJson) =>
      _call((arena) {
        final value = _read(_bindings.tl_export_diagnostics(
            _string(outPath, arena), _string(jsonEncode(appInfoJson), arena)));
        return (value as num).toInt();
      });
  static Future<int> exportDiagnosticsAsync(
          String outPath, Map<String, dynamic> appInfoJson) =>
      runAsync(() => exportDiagnostics(outPath, appInfoJson));
  static int _rawTagToFolder(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_tag_to_folder(_string(jsonEncode(json), arena)));
        return (value as num).toInt();
      });
  static CookieCheck checkCookies(String authToken, String ct0) =>
      _call((arena) {
        final value = _read(_bindings.tl_check_cookies(
            _string(authToken, arena), _string(ct0, arena)));
        return CookieCheck.fromJson(value as Map<String, dynamic>);
      });
  static ExportProgress? exportStatus() => _call((arena) {
        final value = _read(_bindings.tl_export_status());
        return value == null
            ? null
            : ExportProgress.fromJson(value as Map<String, dynamic>);
      });
  static Future<ExportProgress?> exportStatusAsync() =>
      runAsync(() => exportStatus());
  static bool cancelExport() => _call((arena) {
        final value = _read(_bindings.tl_export_cancel());
        return value as bool;
      });
  static Future<bool> cancelExportAsync() => runAsync(() => cancelExport());
  static ImportReport _rawImportLooseDir(Map<String, dynamic> json) =>
      _call((arena) {
        final value = _read(
            _bindings.tl_import_loose_dir(_string(jsonEncode(json), arena)));
        return ImportReport.fromJson(value as Map<String, dynamic>);
      });

  static DeletedReports _rawDeleteImportReports(Map<String, dynamic> json) =>
      _call((arena) {
        final value = _read(_bindings
            .tl_delete_import_reports(_string(jsonEncode(json), arena)));
        return DeletedReports.fromJson(value as Map<String, dynamic>);
      });

  static MediaScope postScope(String post) => _call((arena) {
        final value = _read(_bindings.tl_post_scope(_string(post, arena)));
        return MediaScope.fromJson(value as Map<String, dynamic>);
      });
  static BinSnapshot _rawBinSnapshot() => _call((arena) {
        final value = _read(_bindings.tl_bin_snapshot());
        return BinSnapshot.fromJson(value as Map<String, dynamic>);
      });
  static ActionReceipt _rawAction(Map<String, dynamic> json) => _call((arena) {
        final value =
            _read(_bindings.tl_action(_string(jsonEncode(json), arena)));
        return ActionReceipt.fromJson(value as Map<String, dynamic>);
      });
  static int undo(ActionReceipt json) => _call((arena) {
        final value = _read(_bindings
            .tl_action_undo(_string(jsonEncode(json.toJson()), arena)));
        return (value as num).toInt();
      });

  /// The links that failed, newest first (kept until retried or removed).
  static List<FailedLink> downloadFailures() => _call((arena) {
        final value = _read(_bindings.tl_download_failures());
        return [for (final e in value as List) FailedLink.fromJson(e as Map<String, dynamic>)];
      });
  static Future<List<FailedLink>> downloadFailuresAsync() => runAsync(downloadFailures);

  /// Downloads failed links again (all when [urls] is null), each with its own options.
  static int retryDownloads(List<String>? urls, {int concurrency = 1, int intervalMs = 0}) => _call((arena) {
        final value = _read(_bindings.tl_download_retry(_string(
            jsonEncode({'urls': urls, 'concurrency': concurrency, 'interval_ms': intervalMs}), arena)));
        return (value as num).toInt();
      });
  static Future<int> retryDownloadsAsync(List<String>? urls, {int concurrency = 1, int intervalMs = 0}) =>
      runAsync(() => retryDownloads(urls, concurrency: concurrency, intervalMs: intervalMs));

  /// Removes failed links from the queue (all when [urls] is null).
  static int forgetDownloads(List<String>? urls) => _call((arena) {
        final value = _read(_bindings.tl_download_forget(_string(jsonEncode({'urls': urls}), arena)));
        return (value as num).toInt();
      });
  static Future<int> forgetDownloadsAsync(List<String>? urls) => runAsync(() => forgetDownloads(urls));

  static List<String> mediaIds(String folder) =>
      feed(FeedRequest(filter: FeedFilter(folder: folder)))
          .map((item) => item.media_id)
          .toList();
  static void aiApply(
          {required String mediaId,
          required String model,
          required List<String> labels,
          bool replaceOld = false,
          int? atEpoch}) =>
      _aiApply({
        'media_id': mediaId,
        'model': model,
        'labels': labels,
        'replace_old': replaceOld,
        'epoch': atEpoch ?? epoch()
      });
  static ExportReport exportMedia(List<String> ids, String outPath,
          {ExportOptions? options}) =>
      _rawExportMedia({
        'media_ids': ids,
        'out': outPath,
        'options': (options ?? ExportOptions()).toJson()
      });
  static Future<ExportReport> exportMediaAsync(List<String> ids, String outPath,
          {ExportOptions? options}) =>
      runAsync(() => exportMedia(ids, outPath, options: options));
  static List<String> mediaIdsInFolder(String folder) => mediaIds(folder);
  static int trash({List<String> media = const [], String? post}) =>
      _rawTrash({'media': media, 'post': post});
  static int restore(List<String> media) => _rawRestore({'media': media});
  static int purge(List<String> media) => _rawPurge({'media': media});
  static int renameFolder(String old, String to) =>
      _rawRenameFolder({'old': old, 'new': to});
  static int addToFolder(String name,
          {List<String> media = const [], List<String> posts = const []}) =>
      _rawAddToFolder({'name': name, 'media': media, 'posts': posts});
  static int removeFromFolder(String name,
          {List<String> media = const [], List<String> posts = const []}) =>
      _rawRemoveFromFolder({'name': name, 'media': media, 'posts': posts});
  static int tagToFolder(String label, String folder) =>
      _rawTagToFolder({'label': label, 'folder': folder});
  /// `keep`: problem files stay with the import record in the library (deleted with it);
  /// `keepTo`: they move to that folder instead.
  static ImportReport importLooseDir(String dir,
          {String? folder, required bool consume, String? keepTo, bool keep = false, bool album = true}) =>
      _rawImportLooseDir({
        'dir': dir,
        'folder': folder,
        'consume': consume,
        'keep_to': keepTo,
        'keep': keep,
        'album': album
      });
  static Future<ImportReport> importLooseDirAsync(String dir,
          {String? folder, required bool consume, String? keepTo, bool keep = false, bool album = true}) =>
      runAsync(() => importLooseDir(dir,
          folder: folder, consume: consume, keepTo: keepTo, keep: keep, album: album));
  static DeletedReports deleteImportReports(List<String> files,
          {required List<String> owned}) =>
      _rawDeleteImportReports({'reports': files, 'owned': owned});
  static Future<DeletedReports> deleteImportReportsAsync(List<String> files,
          {required List<String> owned}) =>
      runAsync(() => deleteImportReports(files, owned: owned));
  static ActionReceipt action(ActionKind kind,
          {List<String> media = const [],
          List<String> posts = const [],
          String? folder,
          String? label,
          BinSnapshot? snapshot}) =>
      _rawAction({
        'kind': kind.wireValue,
        'media': media,
        'posts': posts,
        'folder': folder,
        'label': label,
        'expected': snapshot?.entries.map((e) => e.toJson()).toList(),
        'epoch': snapshot?.epoch
      });
  /// Keep worker closures away from UI scopes (contexts, undo callbacks and controllers).
  static Future<ActionReceipt> actionAsync(ActionKind kind,
          {List<String> media = const [], List<String> posts = const [],
          String? folder, BinSnapshot? snapshot}) =>
      runAsync(() => action(kind, media: media, posts: posts,
          folder: folder, snapshot: snapshot));

  static Future<BinSnapshot> binSnapshotAsync({List<String>? media}) =>
      runAsync(() => binSnapshot(media: media));

  static BinSnapshot binSnapshot({List<String>? media}) {
    final snapshot = _rawBinSnapshot();
    if (media == null) return snapshot;
    final ids = media.toSet();
    return BinSnapshot(
        entries: snapshot.entries.where((e) => ids.contains(e.id)).toList(),
        pending_count: 0,
        epoch: snapshot.epoch);
  }

  static List<({String name, int count})> folders() => _rawFolders()
      .map((row) => (name: row[0] as String, count: (row[1] as num).toInt()))
      .toList();
  static List<String> mediaTags(String mediaId) =>
      _rawMediaTags(mediaId).map((row) => row[0] as String).toList();
  static ({int done, int total}) aiCounts() {
    final counts = _rawAiCounts();
    return (done: counts[0], total: counts[1]);
  }

  static List<({String file, DateTime date, String source, int issues})>
      importReports() => _rawImportReports()
          .map((row) => (
                file: row[0] as String,
                date: DateTime.fromMillisecondsSinceEpoch(
                    (row[1] as num).toInt()),
                source: row[2] as String,
                issues: (row[3] as num).toInt()
              ))
          .toList();

  static ThumbnailResult thumbnail(String mediaId, int side, String cacheDir) =>
      _call((arena) {
        try {
          return ThumbnailResult.fromJson(_read(_bindings.tl_thumbnail(
                  _string(mediaId, arena), side, _string(cacheDir, arena)))
              as Map<String, dynamic>);
        } on CoreError catch (error) {
          if (error.message == 'not_decodable') {
            throw const ThumbnailNotDecodable();
          }
          if (error.message == 'no_preview') {
            throw const ThumbnailNoPreview();
          }
          rethrow;
        }
      });

  // Optimize storage (offloading)

  /// Of [ids], those whose original is on the account's other devices (offloaded, or not back
  /// yet after switching off): fetched before an export.
  static List<String> originalsAway(List<String> ids) => _call((arena) =>
      (_read(_bindings.tl_originals_away(_string(jsonEncode(ids), arena))) as List).cast<String>());

  static OffloadStatus offloadStatus() =>
      OffloadStatus.fromJson(_read(_bindings.tl_offload_status()) as Map<String, dynamic>);

  static OffloadSwitchResult offloadSwitch(bool on) =>
      OffloadSwitchResult.fromJson(_read(_bindings.tl_offload_switch(on)) as Map<String, dynamic>);

  static void offloadSetPolicy(OffloadPolicy policy) => _call((arena) {
        _read(_bindings.tl_offload_set_policy(_string(jsonEncode(policy.toJson()), arena)));
      });

  static OffloadRunResult offloadRun() =>
      OffloadRunResult.fromJson(_read(_bindings.tl_offload_run()) as Map<String, dynamic>);

  static Future<OffloadRunResult> offloadRunAsync() => runAsync(offloadRun);

  static void mediaEnsure(String mediaId) => _call((arena) {
        _read(_bindings.tl_media_ensure(_string(mediaId, arena)));
      });

  static MediaEnsureStatus? mediaEnsureStatus(String mediaId) => _call((arena) {
        final v = _read(_bindings.tl_media_ensure_status(_string(mediaId, arena)));
        return v == null ? null : MediaEnsureStatus.fromJson(v as Map<String, dynamic>);
      });

  static void mediaEnsureCancel(String mediaId) => _call((arena) {
        _bindings.tl_media_ensure_cancel(_string(mediaId, arena));
      });

  static void mediaHold(String mediaId, bool held) => _call((arena) {
        _bindings.tl_media_hold(_string(mediaId, arena), held);
      });

  static void mediaUsed(String mediaId) => _call((arena) {
        _read(_bindings.tl_media_used(_string(mediaId, arena)));
      });

  static MediaViewPath? mediaViewPath(String mediaId) => _call((arena) {
        final v = _read(_bindings.tl_media_view_path(_string(mediaId, arena)));
        return v == null ? null : MediaViewPath.fromJson(v as Map<String, dynamic>);
      });

  static void storePoster(String mediaId, String picturePath) => _call((arena) {
        _read(_bindings.tl_store_poster(_string(mediaId, arena), _string(picturePath, arena)));
      });

  /// A HEIC or AVIF file as a JPEG Flutter can show, at most [maxSide] on its long edge: the
  /// cached JPEG's path.
  static String displayImage(String path, int maxSide, String cacheDir) =>
      _call((arena) => _read(_bindings.tl_display_image(
          _string(path, arena), maxSide, _string(cacheDir, arena))) as String);

  static Future<String> displayImageAsync(
          String path, int maxSide, String cacheDir) =>
      runAsync(() => displayImage(path, maxSide, cacheDir));

}
