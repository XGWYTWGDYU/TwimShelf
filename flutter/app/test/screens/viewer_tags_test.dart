import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/app/status_bar.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/viewer_page.dart';
import 'package:twimshelf/screens/viewer_tags.dart';

FeedItem _photo(String id) => FeedItem(
      media_id: id,
      post_id: 'post',
      ordinal: 0,
      kind: MediaKind.photo,
      path: '/synthetic/$id.jpg',
      width: 1000,
      height: 1500,
      tags: [TagView(label: 'cat', origin: 1), TagView(label: 'night', origin: 2)],
    );

/// A library that has nothing to reload.
class _Library extends Fake implements LibraryModel {
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
  @override
  Future<void> refresh({bool local = true, bool startTagging = true}) async {}
}

final _panel = find.byKey(const ValueKey('viewerTagsPanel'));
final _strip = find.byKey(const ValueKey('photoCounter'));
String? _position(WidgetTester t) => t.widget<Semantics>(_strip).properties.label;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
  });

  Future<void> open(WidgetTester t, {Size size = const Size(400, 800)}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(value: statusBarOver(Theme.of(context).brightness), child: child!),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => ViewerPage.push(context,
                library: LibraryModel.forTest('/synthetic/unused'),
                items: [_photo('p0'), _photo('p1'), _photo('p2')],
                index: 0,
                sourceRect: (_) => const Rect.fromLTWH(20, 100, 180, 270)),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  Future<void> openTags(WidgetTester t) async {
    await t.tap(find.byKey(const ValueKey('viewerTags')));
    await t.pumpAndSettle();
    expect(_panel, findsOneWidget);
  }

  testWidgets('the tags are closed at first, and nothing turns while they are open', (t) async {
    await open(t);
    expect(_panel, findsNothing);
    expect(_position(t), '1 / 3');
    await openTags(t);
    expect(_strip, findsNothing);
    // the media is above the tags, not under them
    expect(t.getRect(find.byKey(const ValueKey('viewerPages'))).bottom, lessThanOrEqualTo(t.getRect(_panel).top));

    await t.dragFrom(const Offset(200, 200), const Offset(-260, 0));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    // nor does a sweep over the media close the viewer
    await t.flingFrom(const Offset(200, 100), const Offset(0, 200), 900);
    await t.pumpAndSettle();
    expect(find.byType(ViewerPage), findsOneWidget);
    expect(_panel, findsOneWidget);

    await t.tap(find.byKey(const ValueKey('viewerTagsClose')));
    await t.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(_position(t), '1 / 3');
    await t.dragFrom(const Offset(200, 400), const Offset(-260, 0));
    await t.pumpAndSettle();
    expect(_position(t), '2 / 3');
  });

  testWidgets('in a light app too, the tags read light on dark, on black', (t) async {
    await open(t);
    await openTags(t);
    final ground = t.widget<Material>(_panel).color!.computeLuminance();
    Color colorOf(Finder f) => t.renderObject<RenderParagraph>(find.descendant(of: f, matching: find.byType(RichText)).first).text.style!.color!;
    for (final f in [find.text('cat'), find.text('night'), find.text(L('viewer.tags')), find.byKey(const ValueKey('viewerTagsClose'))]) {
      expect((colorOf(f).computeLuminance() + 0.05) / (ground + 0.05), greaterThan(4.5), reason: '$f');
    }
    // the page under the viewer does not show at the panel's round corners
    final behind = find.byKey(const ValueKey('viewerTagsGround'));
    expect(t.getRect(behind), Offset.zero & const Size(400, 800));
    await t.tap(find.byKey(const ValueKey('viewerTagsClose')));
    await t.pump(const Duration(milliseconds: 100));
    expect(behind, findsOneWidget, reason: 'until they have slid away');
    await t.pumpAndSettle();
    expect(behind, findsNothing);
  });

  testWidgets('in a light app the status bar is light over the viewer, and dark again after it', (t) async {
    Brightness? ground() => SystemChrome.latestStyle?.statusBarBrightness;
    await open(t);
    expect(ground(), Brightness.dark);
    await openTags(t);
    expect(ground(), Brightness.dark);
    await t.tap(find.byKey(const ValueKey('viewerTagsClose')));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(ViewerPage), findsNothing);
    expect(ground(), Brightness.light);
  });

  testWidgets('swept down, the tags close and the viewer stays', (t) async {
    await open(t);
    await openTags(t);
    await t.dragFrom(t.getRect(_panel).topCenter + const Offset(0, 24), const Offset(0, 40));
    await t.pumpAndSettle();
    expect(_panel, findsOneWidget, reason: 'a short pull springs back');
    await t.dragFrom(t.getRect(_panel).topCenter + const Offset(0, 24), const Offset(0, 260));
    await t.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(find.byType(ViewerPage), findsOneWidget);
  });

  testWidgets('the system back and Esc close the tags first, the back button both', (t) async {
    await open(t);
    await openTags(t);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(find.byType(ViewerPage), findsOneWidget);
    await openTags(t);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(find.byType(ViewerPage), findsOneWidget);
    await openTags(t);
    await t.tap(find.byKey(const ValueKey('photoClose')));
    await t.pumpAndSettle();
    expect(find.byType(ViewerPage), findsNothing);
  });

  testWidgets('keys typed into the field are not the viewer\'s', (t) async {
    await open(t);
    await openTags(t);
    await t.tap(find.byKey(const ValueKey('viewerTagField')));
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pumpAndSettle();
    expect(_panel, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(_position(t), '1 / 3');
  });

  testWidgets('beside the media on a tablet held sideways, under it when upright; turning closes them', (t) async {
    await open(t, size: const Size(1200, 800));
    await openTags(t);
    final media = t.getRect(find.byKey(const ValueKey('viewerPages')));
    expect(media.right, lessThanOrEqualTo(t.getRect(_panel).left));
    expect(media.height, 800);
    t.view.physicalSize = const Size(800, 1200);
    await t.pump();
    expect(_panel, findsNothing, reason: 'at once');
    expect(t.getSize(find.byKey(const ValueKey('viewerPages'))), const Size(800, 1200));
    await t.pumpAndSettle();
    expect(find.byType(ViewerPage), findsOneWidget);
    await openTags(t);
    expect(t.getRect(find.byKey(const ValueKey('viewerPages'))).bottom, lessThanOrEqualTo(t.getRect(_panel).top));
  });

  // with the core itself (scripts/flutter/test.sh builds it)
  testWidgets('adding, approving and removing are written, and taken back', (t) async {
    late Directory root;
    late FeedItem item;
    await t.runAsync(() async {
      root = await Directory.systemTemp.createTemp('twim-viewer-tags-test-');
      final loose = await Directory('${root.path}/in').create();
      await File('${loose.path}/a.png').writeAsBytes(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='));
      expect(Core.open('${root.path}/library'), isTrue);
      Core.importLooseDir(loose.path, consume: false);
      item = Core.feed(FeedRequest()).single;
      Core.addTag('night', item.media_id, ai: true);
      Core.addTag('city', item.media_id, ai: true);
    });
    addTearDown(() => root.delete(recursive: true));
    final id = item.media_id;
    int origin(String label) => Core.mediaTagViews(id).where((v) => v.label == label).firstOrNull?.origin ?? 0;
    var tags = Core.mediaTagViews(id);
    await t.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) => Scaffold(
          body: ViewerTags(
            library: _Library(),
            item: item,
            tags: tags,
            onChanged: (now) => setState(() => tags = now[id]!),
            onClose: () {},
          ),
        ),
      ),
    ));
    for (var i = 0; i < 50 && find.byKey(const ValueKey('viewerTagCreate')).evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.enterText(find.byKey(const ValueKey('viewerTagField')), 'Cat ');
      await t.pump();
    }
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(origin('cat'), 1);
    await t.tap(find.byKey(const ValueKey('viewerTagsUndo')));
    await t.pump();
    expect(origin('cat'), 0);

    await t.tap(find.byKey(const ValueKey('viewerTagApprove-night')));
    await t.pump();
    expect(origin('night'), 3);
    expect(find.byKey(const ValueKey('viewerTagApprove-night')), findsNothing);
    await t.tap(find.byKey(const ValueKey('viewerTagDelete-night')));
    await t.pump();
    expect(origin('night'), 0);
    await t.tap(find.byKey(const ValueKey('viewerTagsUndo')));
    await t.pump();
    expect(origin('night'), 3, reason: 'back as it was: the AI\'s and approved');

    await t.tap(find.byKey(const ValueKey('viewerTagsApproveAll')));
    await t.pump();
    expect(origin('city'), 3);
    expect(find.byKey(const ValueKey('viewerTagsApproveAll')), findsNothing);
  }, skip: Platform.environment['TL_CORE_LIBRARY'] == null);

  test('the tags always leave the media room', () {
    expect(tagsBeside(const Size(1200, 800)), isTrue);
    expect(tagsBeside(const Size(900, 400)), isFalse, reason: 'a phone held sideways');
    expect(tagsBeside(const Size(800, 1200)), isFalse);
    for (var w = 600.0; w < 2000; w += 10) {
      expect(tagsWidthFor(w), lessThanOrEqualTo(w / 2));
    }
    expect(canTurnPages(tagsOpen: true), isFalse);
  });
}
