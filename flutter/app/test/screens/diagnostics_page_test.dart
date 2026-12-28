import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twimshelf/screens/settings/diagnostics_page.dart';

void main() {
  testWidgets('every file can be read before the export', (tester) async {
    var exported = 0;
    await tester.pumpWidget(MaterialApp(
      home: DiagnosticsPage(
        actions: ReportActions(
          load: () async => const [
            (name: 'app.log', bytes: 12, text: 'first\nsecond', cut: true),
            (name: 'README.txt', bytes: 2048, text: 'about', cut: false),
          ],
          openLog: (_) {},
          export: () => exported++,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('12 B'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);
    expect(exported, 0);

    await tester.tap(find.text('app.log'));
    await tester.pumpAndSettle();
    // only the end of the file: said first
    expect(find.text('…'), findsOneWidget);
    expect(find.text('second'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('exportDiagnostics')));
    expect(exported, 1);
  });
}
