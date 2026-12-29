import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/grid/thumb_store.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/browse_page.dart';

/// A photo a card cannot show is recorded as damaged, without a grid having met it first; a good
/// one beside it is not.
///   flutter test integration_test/damaged_photo_test.dart -d (a device)
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a card reports the photo it could not show', (t) async {
    late LibraryModel library;
    List<FeedItem> feed() => Core.feed(FeedRequest())..sort((a, b) => a.post_id.compareTo(b.post_id));
    await t.runAsync(() async {
      await L10n.load(locale: const Locale('zh', 'CN'));
      SharedPreferences.setMockInitialValues({});
      await Prefs.load();
      final base = await Directory('${(await getTemporaryDirectory()).path}/tl-damaged-$pid').create(recursive: true);
      for (final (name, shade) in [('一', 40), ('二', 200)]) {
        final post = await Directory('${base.path}/in/$name').create(recursive: true);
        await File('${post.path}/1.png').writeAsBytes(img.encodePng(img.Image(width: 300, height: 300)..clear(img.ColorRgb8(shade, 120, 90))));
      }
      expect(Core.open('${base.path}/lib'), isTrue);
      await Core.importLegacyDirectoryAsync('${base.path}/in');
      library = LibraryModel.forTest('${base.path}/lib')..thumbs = await ThumbStore.create();
    });
    final items = feed();
    expect([for (final i in items) i.bad], [null, null]);
    File(items.first.path).writeAsBytesSync([0, 1, 2, 3], flush: true);

    Widget cards(List<FeedItem> items) => MaterialApp(
          home: Scaffold(body: ListView(children: [for (final i in items) PostCard(library: library, media: [i], onOpen: (_) {})])),
        );
    t.view.physicalSize = const Size(300, 1400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(cards(items));
    for (var i = 0; i < 40 && feed().first.bad == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump();
    }
    final after = feed();
    expect(after.first.bad, isNotNull);
    expect(after.last.bad, isNull);
    await t.pumpWidget(cards(after));
    await t.pump();
    expect(find.textContaining(L('bad.damaged').replaceAll('⚠︎', '').trim()), findsOneWidget);
  });
}
