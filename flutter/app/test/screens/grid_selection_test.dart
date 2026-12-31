import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/places.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/grid/thumb_store.dart';
import 'package:twimshelf/grid/zoom_grid.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/grid_page.dart';

class _Thumbs extends Fake implements ThumbStore {
  _Thumbs(this.picture);
  final ui.Image picture;
  @override
  void setScale(double s) {}
  @override
  void addLoadedListener(VoidCallback f) {}
  @override
  void removeLoadedListener(VoidCallback f) {}
  @override
  void beginFrame() {}
  @override
  void endFrame() {}
  @override
  ui.Image? image(String id, double pixels, {FeedItem? item}) => picture;
  @override
  ui.Image? peek(String mediaId) => picture;
  @override
  void prefetch(FeedItem item, {double pixels = double.infinity}) {}
}

class _Library extends ChangeNotifier with Fake implements LibraryModel {
  _Library(this.thumbs);
  @override
  final ThumbStore thumbs;
  @override
  ThumbStore get thumbsIfReady => thumbs;
  @override
  int revision = 1;
  @override
  Future<List<FeedItem>> feed(FeedRequest request) async => [
        for (var i = 0; i < 60; i++)
          FeedItem(media_id: 'm$i', post_id: 'post$i', ordinal: 0, kind: MediaKind.photo, path: '/none/m$i.jpg', width: 100, height: 100),
      ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
  });

  final grid = find.byType(ZoomGrid);

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.teal, BlendMode.src);
    final picture = (await t.runAsync(() => recorder.endRecording().toImage(8, 8)))!;
    await t.pumpWidget(MaterialApp(home: GridPage(library: _Library(_Thumbs(picture)), place: Place.photos)));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('gridSelect')));
    await t.pumpAndSettle();
  }

  Offset at(WidgetTester t, int i) => t.state<ZoomGridState>(grid).tileGlobalRect('m$i')!.center;
  Set<int> chosen(WidgetTester t) => t.widget<ZoomGrid>(grid).selected!;

  testWidgets('a sideways slide chooses all it passes, and takes out what it goes back over', (t) async {
    await open(t);
    final g = await t.startGesture(at(t, 0));
    await g.moveBy(const Offset(30, 0));
    await g.moveTo(at(t, 2));
    await t.pump();
    expect(chosen(t), {0, 1, 2});
    await g.moveTo(at(t, 1));
    await t.pump();
    expect(chosen(t), {0, 1}, reason: 'the finger went back');
    await g.up();
    await t.pumpAndSettle();
    // one that begins on a chosen tile takes out
    final h = await t.startGesture(at(t, 1));
    await h.moveBy(const Offset(-30, 0));
    await h.moveTo(at(t, 0));
    await h.up();
    await t.pumpAndSettle();
    expect(chosen(t), isEmpty);
  });

  testWidgets('a slide up or down scrolls', (t) async {
    await open(t);
    final before = at(t, 12);
    await t.dragFrom(before, const Offset(0, -120));
    await t.pumpAndSettle();
    expect(chosen(t), isEmpty);
    expect(at(t, 12).dy, lessThan(before.dy));
  });

  testWidgets('held, one of the chosen gathers them all and its menu is for them all', (t) async {
    await open(t);
    for (final i in [0, 2, 4]) {
      await t.tapAt(at(t, i));
      await t.pumpAndSettle();
    }
    await t.longPressAt(at(t, 2));
    await t.pumpAndSettle();
    expect(t.state<ZoomGridState>(grid).gathered, 1);
    expect(find.text(L('grid.moveToTrash')), findsOneWidget);
    expect(find.text(L('grid.trashMedia')), findsNothing);
    expect(find.text(L('grid.revealPost')), findsNothing, reason: 'for one media only');
    final tile = t.state<ZoomGridState>(grid).tileGlobalRect('m2')!;
    expect(t.getRect(find.byKey(const ValueKey('menu-share'))).overlaps(tile), isFalse, reason: 'the pile stays in sight');
    await t.tapAt(const Offset(5, 790));
    await t.pumpAndSettle();
    expect(t.state<ZoomGridState>(grid).gathered, 0);
    expect(chosen(t), {0, 2, 4});
  });

  testWidgets('held, a tile that is not chosen has the menu for itself', (t) async {
    await open(t);
    for (final i in [0, 2]) {
      await t.tapAt(at(t, i));
      await t.pumpAndSettle();
    }
    await t.longPressAt(at(t, 1));
    await t.pumpAndSettle();
    expect(t.state<ZoomGridState>(grid).gathered, 0);
    expect(find.text(L('grid.trashMedia')), findsOneWidget);
  });
}
