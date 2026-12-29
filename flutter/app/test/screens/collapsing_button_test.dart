import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twimshelf/screens/browse_page.dart';

void main() {
  testWidgets('the button shrinks and fades out of its row, takes no taps, and comes back', (t) async {
    var taps = 0;
    Widget row(bool shown) => MaterialApp(
          home: Row(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(width: 10),
            CollapsingButton(
              shown: shown,
              child: IconButton(key: const ValueKey('b'), icon: const Icon(Icons.shuffle), onPressed: () => taps++),
            ),
          ]),
        );
    double width() => t.getSize(find.byType(CollapsingButton)).width;
    await t.pumpWidget(row(true));
    final full = width();
    expect(full, greaterThan(0));
    await t.tap(find.byKey(const ValueKey('b')));
    expect(taps, 1);

    await t.pumpWidget(row(false));
    await t.pump(const Duration(milliseconds: 130));
    expect(width(), inExclusiveRange(0, full), reason: 'halfway: an animation, not a jump');
    await t.pumpAndSettle();
    expect(width(), 0);
    await t.tap(find.byKey(const ValueKey('b'), skipOffstage: false), warnIfMissed: false);
    expect(taps, 1);

    await t.pumpWidget(row(true));
    await t.pump(const Duration(milliseconds: 130));
    expect(width(), inExclusiveRange(0, full));
    await t.pumpAndSettle();
    expect(width(), full);
  });
}
