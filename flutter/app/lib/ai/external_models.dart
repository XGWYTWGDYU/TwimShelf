import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import '../platform/secrets.dart';
import '../platform/system_random.dart';

enum ExternalFailureKind {
  badUrl,
  http,
  noModel,
  empty,
  invalidResponse,
  transport,
  timeout,
  cancelled,
  secretsUnavailable,
  unreadable,
  /// The model answered, but not with a list of tags (or with pieces of its syntax as tags).
  badTags,
  /// The model's list holds no tags.
  noTags,
  /// No GPU to run an on-device model on (on-device AI is off: never the processor).
  noGpu,
  /// The on-device engine failed (a damaged model, out of memory, a GPU that gave up).
  engine,
}

class ExternalFailure implements Exception {
  const ExternalFailure(this.kind, {this.status, this.detail = ''});
  /// What the core reported.
  factory ExternalFailure.fromCore(AiError e) => ExternalFailure(
        ExternalFailureKind.values.where((k) => k.name == e.kind).firstOrNull ?? ExternalFailureKind.engine,
        status: e.status,
        detail: e.detail,
      );
  final ExternalFailureKind kind;
  final int? status;
  // Sanitized server text, never a request/header/credential. Never log it.
  final String detail;
  String get messageKey => switch (kind) {
    ExternalFailureKind.badUrl => 'models.external.err.url',
    ExternalFailureKind.http => 'models.external.err.status',
    ExternalFailureKind.noModel => 'models.external.err.noModel',
    ExternalFailureKind.empty ||
    ExternalFailureKind.invalidResponse => 'models.external.err.empty',
    ExternalFailureKind.unreadable => 'ai.err.unreadable',
    ExternalFailureKind.badTags => 'ai.err.badReply',
    ExternalFailureKind.noTags => 'ai.err.noTags',
    ExternalFailureKind.noGpu => 'ai.err.noGpu',
    _ => 'common.notDone',
  };
  String get message {
    final label = L(messageKey, status == null ? [] : [status]);
    return detail.isEmpty ? label : L('format.labelValue', [label, detail]);
  }

  @override
  String toString() => messageKey;
}

class AiCancellation {
  final _cancelled = Completer<void>();
  final _listeners = <void Function()>{};
  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get future => _cancelled.future;
  void cancel() {
    if (isCancelled) return;
    _cancelled.complete();
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  void Function() listen(void Function() listener) {
    if (isCancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () {
      _listeners.remove(listener);
    };
  }

  void check() {
    if (isCancelled) throw const ExternalFailure(ExternalFailureKind.cancelled);
  }
}

String _uuid() {
  const random = SystemRandom();
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

class ExternalModel {
  const ExternalModel({
    required this.id,
    this.name = '',
    this.url = '',
    this.model = '',
  });
  factory ExternalModel.create() => ExternalModel(id: 'ext:${_uuid()}');
  final String id, name, url, model;
  String get host =>
      Uri.tryParse(url)?.host.isNotEmpty == true ? Uri.parse(url).host : url;
  String get title => name.isNotEmpty
      ? name
      : model.isNotEmpty
      ? model
      : host;
  /// What its key is bound to (`scheme://host:port`), as the core reads the address.
  String get origin => _checked(this)['origin'] as String;

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'model': model,
  };
  factory ExternalModel.fromJson(Map<String, dynamic> data) => ExternalModel(
    id: data['id'] as String,
    name: data['name'] as String,
    url: data['url'] as String,
    model: data['model'] as String,
  );
}

/// The core's reading of a service's address; one that cannot be asked is a [ExternalFailure].
Map<String, dynamic> _checked(ExternalModel m) {
  try {
    return Core.aiServiceCheck(m.toJson());
  } on AiError catch (e) {
    throw ExternalFailure.fromCore(e);
  }
}

class AiPrompt {
  const AiPrompt({
    required this.system,
    required this.prompt,
    required this.context,
    required this.existing,
    required this.vocabulary,
  });
  final String system, prompt, context, existing, vocabulary;
  factory AiPrompt.fromJson(Map<String, dynamic> data) => AiPrompt(
    system: data['system'] as String,
    prompt: data['prompt'] as String,
    context: data['context'] as String,
    existing: data['existing'] as String,
    vocabulary: data['vocabulary'] as String,
  );
  /// The core's default prompt (core/prompts) in the app's language.
  factory AiPrompt.defaults() => AiPrompt.fromJson(Core.aiDefaultPrompt(L10n.languageTag));
  Map<String, String> toJson() => {
    'system': system,
    'prompt': prompt,
    'context': context,
    'existing': existing,
    'vocabulary': vocabulary,
  };
}

/// The services and prompts are the core's (core/src/ai/services.rs), shared by every device of the
/// account; here is what stays on this device: their keys, which model is the default, automatic
/// tagging. Keep one owner and initialize after L10n.load. Credentials never enter prefs.
class ExternalModels extends ChangeNotifier {
  ExternalModels(this.preferences, {SecretStore? secrets}) : secrets = secrets ?? Secrets.store;
  final SharedPreferences preferences;
  final SecretStore secrets;
  static Future<ExternalModels> create({SecretStore? secrets}) async =>
      ExternalModels(await SharedPreferences.getInstance(), secrets: secrets);

  Future<void> _writes = Future.value();
  static bool isExternal(String id) => id.startsWith('ext:');
  Future<T> _serial<T>(Future<T> Function() work) {
    final result = _writes.then((_) => work());
    _writes = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _set(String key, Object? value) async {
    final success = value == null
        ? await preferences.remove(key)
        : value is bool
        ? await preferences.setBool(key, value)
        : value is int
        ? await preferences.setInt(key, value)
        : await preferences.setString(key, value as String);
    if (!success) throw const ExternalFailure(ExternalFailureKind.transport);
  }

  List<ExternalModel> get all {
    try {
      return List.unmodifiable(Core.aiServices().map(ExternalModel.fromJson));
    } catch (_) {
      return const [];
    }
  }

  ExternalModel? find(String id) {
    for (final model in all) {
      if (model.id == id) return model;
    }
    return null;
  }

  Future<void> save(ExternalModel model) => _serial(() async {
    if (!isExternal(model.id)) throw ArgumentError.value(model.id);
    try {
      Core.aiServiceSave(model.toJson());
    } on AiError catch (e) {
      throw ExternalFailure.fromCore(e);
    }
    notifyListeners();
  });
  Future<void> remove(String id) => _serial(() async {
    await _saveKey(id, null, null);
    Core.aiServiceRemove(id);
    notifyListeners();
  });
  Future<void> _saveKey(String id, String? key, String? origin) async {
    Future<void> require(Future<SecretResult<void>> result) async {
      if (await result is! SecretValue<void>) {
        throw const ExternalFailure(ExternalFailureKind.secretsUnavailable);
      }
    }

    // Fail closed across partial writes; a credential never acquires a new
    // origin without the old credential first being removed.
    await require(secrets.delete('ai.key.$id'));
    if (key == null || key.isEmpty) {
      await require(secrets.delete('ai.keyorigin.$id'));
      return;
    }
    await require(secrets.write('ai.keyorigin.$id', origin!));
    await require(secrets.write('ai.key.$id', key));
  }

  Future<void> setApiKey(ExternalModel model, String? key) =>
      _serial(() => _saveKey(model.id, key, key == null || key.isEmpty ? null : model.origin));
  Future<String?> apiKey(ExternalModel model) => _serial(() async {
    final value = await secrets.read('ai.key.${model.id}');
    final bound = await secrets.read('ai.keyorigin.${model.id}');
    if (value is! SecretValue<String?> || bound is! SecretValue<String?>) {
      throw const ExternalFailure(ExternalFailureKind.secretsUnavailable);
    }
    final key = value.value;
    if (key == null || key.isEmpty) return null;
    if (bound.value == null || bound.value!.isEmpty) {
      if (await secrets.write('ai.keyorigin.${model.id}', model.origin)
          is! SecretValue<void>) {
        throw const ExternalFailure(ExternalFailureKind.secretsUnavailable);
      }
      return key;
    }
    return bound.value == model.origin ? key : null;
  });
  /// The prompt [model] tags with: its own, shared by every device of the account, or the default.
  AiPrompt promptFor(String model) => AiPrompt.fromJson(Core.aiPrompt(model, L10n.languageTag));

  /// Also when it is the default: this model then stays on it, whatever an old setting says.
  Future<void> savePromptFor(String model, AiPrompt prompt) => _serial(() async {
    Core.aiPromptSave(model, prompt.toJson());
    notifyListeners();
  });

  /// 清除所有数据: the API keys always go; the models' settings too with [settings].
  Future<void> forget({required bool settings}) => _serial(() async {
    for (final m in all) {
      await secrets.delete('ai.key.${m.id}');
      await secrets.delete('ai.keyorigin.${m.id}');
    }
    if (settings) {
      for (final key in preferences.getKeys().where((k) => k.startsWith('ai.')).toList()) {
        await preferences.remove(key);
      }
    }
    notifyListeners();
  });

  /// A tagger when there is none or the chosen one has gone: the installed one the core gives.
  Future<void> adoptInstalled() async {
    final id = activeTaggerId;
    final best = await coreRunAsync(() => Core.aiTagger(id));
    if (best != id) await setActiveTagger(best);
  }

  bool get autoTag => preferences.getBool('ai.autotag') ?? true;
  String? get activeTaggerId => preferences.getString('ai.tagger.id');
  Future<void> setAutoTag(bool value) => _serial(() async {
    await _set('ai.autotag', value);
    // switched off: a stop pressed before no longer holds (switched on again, it tags what is new)
    if (!value) Core.taggingControl('auto_off');
    notifyListeners();
  });
  Future<void> setActiveTagger(String? value) => _serial(() async {
    await _set('ai.tagger.id', value);
    notifyListeners();
  });
}

/// Services as the core reaches them (core/src/ai/external.rs): the app keeps their list and keys,
/// the core sends the requests.
class ExternalAI {
  ExternalAI(this.models);
  final ExternalModels models;

  /// [model] as the core takes it, with its key from this device's secure storage.
  Future<Map<String, Object?>> service(ExternalModel model) async {
    _checked(model);
    return {'kind': 'external', 'id': model.id, 'url': model.url, 'model': model.model, 'key': await models.apiKey(model)};
  }

  Future<List<String>> availableModels(ExternalModel model, {AiCancellation? cancellation}) async {
    final s = await service(model);
    cancellation?.check();
    try {
      return await coreRunAsync(() => Core.aiServiceModels(s));
    } on AiError catch (e) {
      throw ExternalFailure.fromCore(e);
    }
  }

  /// Tags for a plain grey picture: whether the service answers as a tagger should.
  Future<List<String>> test(ExternalModel model, {AiCancellation? cancellation}) async =>
      coreTags(await service(model), cancellation: cancellation);

  void close() {}
}

/// The tags for the picture at [image] (none: a plain grey one) from [model] (`{'kind': 'local',
/// 'id': …}` or a [ExternalAI.service]): the core prepares the picture, asks the model and reads its
/// reply.
Future<List<String>> coreTags(
  Map<String, Object?> model, {
  String image = '',
  List<String> existing = const [],
  List<String> vocabulary = const [],
  String? postText,
  AiCancellation? cancellation,
}) async {
  cancellation?.check();
  final job = 'tag-${_uuid()}';
  final request = <String, Object?>{
    'job': job,
    'model': model,
    'image': image,
    'existing': existing,
    'vocabulary': vocabulary,
    'post_text': postText,
  };
  final stop = cancellation?.listen(() => Core.aiCancel(job));
  try {
    final r = await coreRunAsync(() => Core.aiTag(request));
    cancellation?.check();
    return (r['tags'] as List).cast<String>();
  } on AiError catch (e) {
    throw ExternalFailure.fromCore(e);
  } finally {
    stop?.call();
  }
}
