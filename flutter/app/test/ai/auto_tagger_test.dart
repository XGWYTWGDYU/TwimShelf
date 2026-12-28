import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/ai/auto_tagger.dart';
import 'package:twimshelf/ai/external_models.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/platform/secrets.dart';

// The queue's own rules are tested where they are: core/tests/tagging.rs.

class FakeQueue implements TaggingQueue {
  final requests = <Map<String, Object?>>[];
  final steps = <String>[];
  final frames = <(String, String?)>[];

  /// What the status says, one after the other; the last one stays.
  List<TaggingStatus> script = [const TaggingStatus()];
  Object? refuse;
  @override
  Future<TaggingStatus> start(Map<String, Object?> request) async {
    requests.add(request);
    if (refuse != null) throw refuse!;
    return script.first;
  }

  @override
  void control(String step) => steps.add(step);
  @override
  Future<void> end() async => steps.add('end');
  @override
  Future<TaggingStatus> status(int seen, int waitMs) async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    return script.length > 1 ? script.removeAt(0) : script.first;
  }

  @override
  Future<void> frame(String media, String? picture) async => frames.add((media, picture));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ExternalModels models;
  late ExternalAI api;
  late FakeQueue queue;
  late AutoTagger tagger;
  var changed = 0;
  setUp(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    models = ExternalModels(await SharedPreferences.getInstance(), shared: memorySettings(), secrets: SecretStore(MemorySecretBackend()));
    await models.save(const ExternalModel(id: 'ext:test', name: 'synthetic', url: 'http://synthetic.invalid', model: 'm'));
    api = ExternalAI(models);
    queue = FakeQueue();
    changed = 0;
    tagger = AutoTagger(
      models: models,
      ai: api,
      cacheDirectory: '/synthetic/cache',
      queue: queue,
      picture: (w) async => w.kind == 'video' ? '/synthetic/${w.media_id}.jpg' : throw StateError('no decoder'),
      onChanged: () => changed++,
    );
  });
  tearDown(() async {
    await tagger.close();
    tagger.dispose();
    models.dispose();
  });

  test('automatic tagging starts only when it is on and a model is chosen, and not as a request', () async {
    await tagger.startIfEnabled();
    expect(queue.requests, isEmpty);
    await models.setActiveTagger('ext:test');
    await models.setAutoTag(false);
    await tagger.startIfEnabled();
    expect(queue.requests, isEmpty);
    await models.setAutoTag(true);
    await tagger.startIfEnabled();
    await tagger.startIfEnabled(asked: true);
    expect(queue.requests.map((r) => (r['scope'], r['auto'])), [('new', true), ('new', false)]);
    expect(queue.requests.first['model'], {'kind': 'external', 'id': 'ext:test', 'url': 'http://synthetic.invalid', 'model': 'm', 'key': null});
    expect(queue.requests.first['title'], contains('synthetic'));
  });

  test('chosen media and the whole library', () async {
    tagger.retag([MediaRef(media_id: 'b', path: '/b', kind: 'photo'), MediaRef(media_id: 'a', path: '/a', kind: 'photo')], model: 'ext:test', replaceOld: true);
    tagger.retagAll(model: 'ext:test');
    await tagger.settled;
    expect(queue.requests.map((r) => (r['scope'], (r['media']! as List).join(), r['replace_old'], r['auto'])), [('media', 'ba', true, false), ('all', '', false, false)]);
  });

  test('the progress is shown, written tags reach the screens, and a frame is given once', () async {
    const want = TaggingWant(media_id: 'v', path: '/v.mp4', kind: 'video');
    queue.script = [
      const TaggingStatus(version: 1, running: true, outcome: 'running', title: 't', total: 2, wants: want),
      const TaggingStatus(version: 2, running: true, outcome: 'running', title: 't', done: 1, total: 2, written: 1),
      const TaggingStatus(version: 3, running: true, outcome: 'running', title: 't', done: 1, total: 2, written: 1, wants: TaggingWant(media_id: 'h', path: '/h.heic', kind: 'photo')),
      const TaggingStatus(version: 4, outcome: 'partial', title: 't', done: 1, total: 2, written: 1, error: 'why'),
    ];
    final seen = <(bool, int)>[];
    tagger.addListener(() => seen.add((tagger.running, tagger.done)));
    await tagger.tagNew('ext:test');
    await tagger.settled;
    expect((tagger.running, tagger.outcome, tagger.done, tagger.total, tagger.lastError), (false, 'partial', 1, 2, 'why'));
    expect(seen, containsAllInOrder([(true, 0), (true, 1), (false, 1)]));
    expect(changed, 1);
    expect(queue.frames, [('v', '/synthetic/v.jpg'), ('h', null)]);
  });

  test('a model that is gone, or a core that refuses, says so', () async {
    await tagger.tagNew('ext:gone');
    expect(queue.requests, isEmpty);
    expect(tagger.lastError, const ExternalFailure(ExternalFailureKind.noModel).message);
    queue.refuse = const CoreError('no library');
    await tagger.tagNew('ext:test');
    expect(tagger.lastError, 'no library');
    queue.refuse = null;
    await tagger.tagNew('ext:test');
    expect(tagger.lastError, isNull);
  });

  test('pause, resume and stop go to the queue; a wipe waits for it; nothing starts once closed', () async {
    tagger.pause();
    tagger.resume();
    tagger.stop();
    await tagger.stopForWipe();
    expect(queue.steps, ['pause', 'resume', 'stop', 'end']);
    await tagger.close();
    await tagger.tagNew('ext:test');
    expect(queue.requests, isEmpty);
    expect(queue.steps.last, 'cancel');
  });
}

SharedSettings memorySettings() {
  final values = <String, String>{};
  return SharedSettings((k) => values[k], (k, v) => v == null ? values.remove(k) : values[k] = v);
}
