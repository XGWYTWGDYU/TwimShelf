import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/services/downloads.dart';
import 'package:twimshelf/platform/share_inbox.dart';

// The links, their file and what goes to the download are the core's, tested there
// (core/src/download/outbox.rs): here, what the app adds.

DownloadStatus snapshot({
  bool running = false,
  int paused = 0,
  int generation = 1,
  String outcome = 'running',
  int total = 1,
  int done = 0,
}) => DownloadStatus(
  outcome: outcome,
  paused: paused,
  running: running,
  total: total,
  done: done,
  skipped: 0,
  failed: 0,
  active: const [],
  errors: const [],
  generation: generation,
  recent: const [],
);

/// The core's outbox, as far as the service sees it.
class FakeCore implements DownloadCore {
  final asked = <Map<String, Object?>>[];
  final queue = <String>[];
  Map<String, Object?> options = {'route': 'auto', 'concurrency': 3, 'intervalMs': 500, 'folder': null};
  DownloadStatus? current;
  String phase = 'idle';
  String? damaged;
  bool fail = false, failStart = false;
  void Function()? afterStart;
  int cookies = 0;
  List<Object?> get steps => [for (final a in asked) a['do']];
  @override
  Future<Map<String, dynamic>> view() async => jsonDecode(jsonEncode({
    ...options,
    'queue': [for (final u in queue) {'url': u}],
    'phase': phase,
    'damaged': damaged,
    'status': (current ?? snapshot(generation: 0, total: 0, outcome: '')).toJson(),
  })) as Map<String, dynamic>;
  @override
  Future<Map<String, dynamic>> ask(Map<String, Object?> what) async {
    asked.add(what);
    if (fail) throw const CoreError('synthetic storage failure');
    switch (what['do']) {
      case 'options':
        options = what['options']! as Map<String, Object?>;
      case 'add':
        final links = what['links']! as List<String>;
        if (links.any((l) => !l.contains('/status/'))) throw const CoreError('downloads.unrecognized');
        queue.addAll(links);
        phase = 'queued';
      case 'start' || 'resume':
        if (failStart) throw StateError('synthetic start failure');
        current = snapshot(running: true, total: queue.length);
        queue.clear();
        phase = 'running';
        afterStart?.call();
      case 'pause' || 'hold':
        current = snapshot(outcome: 'paused', paused: 1);
        phase = 'paused';
      case 'cancel' || 'discard':
        queue.clear();
        current = snapshot(outcome: 'cancelled');
        phase = 'cancelled';
    }
    return view();
  }

  @override
  Future<void> applyCookies(DownloadRoute route) async {
    cookies++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCore core;
  late DownloadService service;
  setUp(() async {
    core = FakeCore();
    service = DownloadService(core: core, pollInterval: const Duration(days: 1));
    await service.initialize();
  });
  tearDown(() async {
    await service.close();
  });
  test('options are saved as they change, and a slow answer undoes none of them', () async {
    service.route = DownloadRoute.fx;
    service.concurrency = 5;
    service.intervalMs = 1200;
    service.folder = 'synthetic';
    expect((service.route, service.concurrency, service.folder), (DownloadRoute.fx, 5, 'synthetic'));
    await service.flush();
    expect(core.options, {'route': 'fx', 'concurrency': 5, 'intervalMs': 1200, 'folder': 'synthetic'});
    expect((service.route, service.concurrency, service.intervalMs, service.folder), (DownloadRoute.fx, 5, 1200, 'synthetic'));
  });
  test('links go with the cookies set first, and are polled while they run', () async {
    await service.startLinks(['https://x.com/s/status/1']);
    expect(core.steps, ['add', 'start']);
    expect(core.cookies, 1);
    expect(service.waiting, 0);
    expect(service.phase, DownloadPhase.running);
    expect(service.isPolling, isTrue);
  });
  test('a text without a post link says so', () async {
    await expectLater(
      service.startLinks(['https://evil.org/a']),
      throwsA(isA<DownloadServiceException>().having((e) => e.messageKey, 'key', 'settings.links.unrecognized')),
    );
    expect(core.steps, ['add']);
    expect(service.errorKey, 'settings.links.unrecognized');
    expect(service.phase, DownloadPhase.failed);
  });
  test('a failed start shows as failed, its links still waiting', () async {
    await service.enqueueLinks(['https://x.com/s/status/1']);
    core.failStart = true;
    await expectLater(service.start(), throwsStateError);
    expect((service.waiting, service.phase, service.errorKey), (1, DownloadPhase.failed, 'common.couldNotStartDownload'));
    core.failStart = false;
    await service.start();
    expect((service.waiting, service.phase), (0, DownloadPhase.running));
  });
  test('a file set aside is said, and the library opens', () async {
    final other = DownloadService(core: core..damaged = '/library/downloads.queue.json.damaged-1');
    await other.initialize();
    expect((other.damagedQueue, other.errorKey), ('/library/downloads.queue.json.damaged-1', 'common.couldNotStartDownload'));
    await other.close();
  });
  test('a share is acknowledged only once the core has it', () async {
    final event = ShareLinksReady('share-1', ['https://x.com/s/status/1']);
    var acknowledgments = 0;
    Future<void> ack(String id) async => acknowledgments++;
    core.fail = true;
    await expectLater(service.acceptSharedLinks(event, acknowledge: ack), throwsA(isA<CoreError>()));
    expect(acknowledgments, 0);
    core.fail = false;
    await service.acceptSharedLinks(event, acknowledge: ack);
    expect(acknowledgments, 1);
    expect(core.asked.last['share'], 'share-1');
  });
  test('pause, resume and cancel; nothing is polled while nothing runs', () async {
    await service.startLinks(['https://x.com/s/status/1']);
    await service.pause();
    expect((service.phase, service.isPolling), (DownloadPhase.paused, false));
    await expectLater(service.start(), throwsA(isA<DownloadServiceException>().having((e) => e.messageKey, 'key', 'settings.resume')));
    await service.resume();
    expect((service.phase, service.isPolling), (DownloadPhase.running, true));
    await service.cancel();
    expect((service.phase, service.isPolling), (DownloadPhase.cancelled, false));
    expect(core.steps, ['add', 'start', 'pause', 'resume', 'cancel']);
  });
  test(
    'finished reports emit once per generation, with no paused report',
    () async {
      final reports = <DownloadStatus>[];
      service.onFinished = reports.add;
      core.current = snapshot(outcome: 'paused', paused: 1);
      await service.poll();
      expect(reports, isEmpty);
      core.current = snapshot(outcome: 'partial', done: 1);
      await service.poll();
      await service.poll();
      expect(reports.length, 1);
      expect(reports.single.outcome, 'partial');
      expect(service.isPolling, isFalse);
      core.current = snapshot(outcome: 'succeeded', done: 1, generation: 2);
      await service.poll();
      expect(reports.length, 2);
    },
  );
  test('attached actual inbox stays unacknowledged on persistence failure then retries', () async {
    final root = await Directory.systemTemp.createTemp('d1-share-');
    final links = File('${root.path}/Inbox/share-test/_links.json');
    await links.parent.create(recursive: true);
    await links.writeAsString(jsonEncode(['https://x.com/s/status/1']));
    final inbox = ShareInbox(root: root);
    await service.attachShareInbox(inbox);
    core.fail = true;
    await inbox.start();
    await Future<void>.delayed(Duration.zero);
    await service.flush();
    expect(await File('${root.path}/Links/share-test.json').exists(), isTrue);
    core.fail = false;
    await inbox.drain();
    for (
      var i = 0;
      i < 20 && await File('${root.path}/Links/share-test.json').exists();
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await File('${root.path}/Links/share-test.json').exists(), isFalse);
    expect(core.queue, ['https://x.com/s/status/1']);
    expect(service.waiting, 1);
    await inbox.dispose();
    await root.delete(recursive: true);
  });
}
