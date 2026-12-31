import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/grid/thumb_store.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/viewer_page.dart';
import 'package:twimshelf/services/offload_support.dart';

class _Thumbs extends Fake implements ThumbStore {
  _Thumbs(this.square);
  final ui.Image square;
  @override
  ui.Image? peek(String mediaId) => square;
}

class _Library extends Fake implements LibraryModel {
  _Library(this.thumbsIfReady);
  @override
  final ThumbStore thumbsIfReady;
  @override
  Future<void> refresh({bool local = true, bool startTagging = true}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
    dir = Directory.systemTemp.createTempSync('viewer-original');
  });
  tearDownAll(() => dir.deleteSync(recursive: true));
  tearDown(() => OffloadSupport.viewPathForTest = null);

  Future<ui.Image> picture(int w, int h) {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.teal, BlendMode.src);
    return recorder.endRecording().toImage(w, h);
  }

  Future<String> file(String name, int w, int h) async {
    final bytes = await (await picture(w, h)).toByteData(format: ui.ImageByteFormat.png);
    final path = '${dir.path}/$name';
    File(path).writeAsBytesSync(bytes!.buffer.asUint8List());
    return path;
  }

  /// The original arrives in a viewer opened from a square tile; [preview]: there is one until then.
  Future<void> arrives(WidgetTester t, {required bool preview}) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    late String small, original;
    late ui.Image square;
    await t.runAsync(() async {
      small = await file('small-$preview.png', 300, 200);
      original = await file('original-$preview.png', 600, 400);
      square = await picture(64, 64);
    });
    OffloadSupport.viewPathForTest = (_) => preview ? MediaViewPath(path: small, original: false) : null;
    final item = FeedItem(media_id: 'a', post_id: 'loose:a', ordinal: 0, kind: MediaKind.photo, path: original, width: 600, height: 400, offloaded: true);
    if (!preview) File(original).renameSync('$original.away');
    await t.pumpWidget(MaterialApp(home: ViewerPage(library: _Library(_Thumbs(square)), items: [item], index: 0, cropSource: true)));

    Set<double> shapes() => {
          for (final i in t.widgetList<RawImage>(find.descendant(of: find.byKey(const ValueKey('viewerPages')), matching: find.byType(RawImage))))
            if (i.image != null) i.image!.width / i.image!.height,
        };
    Future<void> decode() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    await decode();
    if (preview) expect(shapes(), {1.5}, reason: 'the whole preview');

    if (!preview) File('$original.away').renameSync(original);
    OffloadSupport.viewPathForTest = (_) => MediaViewPath(path: original, original: true);
    await t.tap(find.text(L('offload.retry')));
    await t.pump();
    if (preview) expect(shapes(), {1.5}, reason: 'the preview stays until the original is decoded, not the square of the tile');
    await decode();
    expect(shapes(), {1.5});
    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
  }

  testWidgets('the whole picture stays while its original arrives', (t) => arrives(t, preview: true));
  testWidgets('without a preview, the original shows once it is here', (t) => arrives(t, preview: false));
}
