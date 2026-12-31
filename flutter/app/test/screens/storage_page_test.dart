import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/settings/storage_page.dart';

class _Library extends Fake implements LibraryModel {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
  });

  for (final width in [390.0, 1000.0]) {
    testWidgets('clearing everything is as wide as the parts above it, on a page of $width', (tester) async {
      tester.view.physicalSize = Size(width, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: StoragePage(
          library: _Library(),
          onDeleteEverything: () async {},
          measure: () async => StorageUsage(total: 300, groups: [StorageGroup(key: 'database', bytes: 200, files: 3), StorageGroup(key: 'cache', bytes: 100, files: 1)]),
        ),
      ));
      await tester.pumpAndSettle();
      final part = tester.getRect(find.byKey(const ValueKey('storage-cache')));
      final clear = tester.getRect(find.byKey(const ValueKey('storage-clear')));
      final wipe = tester.getRect(find.byKey(const ValueKey('storage-wipe')));
      expect((clear.left, clear.right), (part.left, part.right));
      expect((wipe.left, wipe.right), (part.left, part.right));
    });
  }
}
