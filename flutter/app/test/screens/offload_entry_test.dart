import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/settings/sync_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(L10n.load);

  OffloadStatus status({required bool fewFull}) => OffloadStatus(
        offloading: true,
        policy: OffloadPolicy.fromJson(const {}),
        offloaded: 3,
        offloadedBytes: 12000000000,
        fullApps: 1,
        fullServer: false,
        canSwitchOn: true,
        fewFull: fewFull,
      );

  testWidgets('too few devices with every original: an icon says so, not a character of the text', (t) async {
    for (final few in [true, false]) {
      await t.pumpWidget(MaterialApp(home: Scaffold(body: ListTile(title: const Text('x'), trailing: OffloadEntryDetail(status(fewFull: few))))));
      expect(find.byIcon(Icons.warning_rounded), few ? findsOneWidget : findsNothing);
      expect(find.text('12 GB'), findsOneWidget);
    }
  });
}
