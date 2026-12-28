import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/settings/about_page.dart';
import 'package:twimshelf/screens/settings/diagnostics_page.dart';
import 'package:twimshelf/screens/settings_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
    PackageInfo.setMockInitialValues(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1', buildSignature: '');
  });

  testWidgets('the diagnostic report is a page of 关于, with its export inside', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var exported = 0;
    final actions = ReportActions(
      load: () async => [(name: 'summary.json', bytes: 2048, text: '{"media": 3}', cut: false)],
      openLog: (_) {},
      export: () => exported++,
    );
    await tester.pumpWidget(MaterialApp(home: AboutPage(report: actions)));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.0.0'), findsOneWidget);
    expect(find.byKey(const ValueKey('exportDiagnostics')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('about-report')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('exportDiagnostics')));
    expect(exported, 1);
    await tester.tap(find.text('summary.json'));
    await tester.pumpAndSettle();
    expect(find.text('{"media": 3}'), findsOneWidget);
  });

  testWidgets('a section is a list of pieces: large corners only outside', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SettingsSection(children: const [ListTile(title: Text('a')), ListTile(title: Text('b')), ListTile(title: Text('c'))])),
    ));
    BorderRadius corners(String t) {
      final m = tester.widget<Material>(find.ancestor(of: find.text(t), matching: find.byType(Material)).first);
      return (m.shape as RoundedRectangleBorder).borderRadius as BorderRadius;
    }
    expect(corners('a').topLeft.x, 18);
    expect(corners('a').bottomLeft.x, 4);
    expect(corners('b').topLeft.x, 4);
    expect(corners('b').bottomLeft.x, 4);
    expect(corners('c').bottomLeft.x, 18);
    final gap = tester.getTopLeft(find.text('b')).dy - tester.getTopLeft(find.text('a')).dy;
    expect(gap, greaterThan(tester.getSize(find.byType(ListTile).first).height));
  });

  test('every colour offered has its name in the catalog, and sets differ', () {
    for (final name in seedColors.keys) {
      expect(L('appearance.color.$name'), isNot('appearance.color.$name'));
    }
    expect(seedColors.values.map((c) => schemeOf(c, Brightness.light).primary).toSet(), hasLength(greaterThan(12)));
  });
}
