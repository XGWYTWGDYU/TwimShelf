import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/screens/settings/backup_password.dart';

void main() {
  setUpAll(() => L10n.load());

  Future<List<String?>> ask(WidgetTester t, {Size size = const Size(390, 844), double keyboard = 0}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(t.view.reset);
    final answers = <String?>[];
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(onPressed: () async => answers.add(await askNewBackupPassword(c)), child: const Text('open')),
      ),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    return answers;
  }

  final one = find.byKey(const ValueKey('backupPassword'));
  final two = find.byKey(const ValueKey('backupPasswordRepeat'));
  final encrypt = find.byKey(const ValueKey('backupEncrypt'));

  testWidgets('a password counts only when typed the same twice', (t) async {
    final answers = await ask(t);
    await t.tap(encrypt);
    await t.pumpAndSettle();
    expect(find.text(L('backup.password.empty')), findsOneWidget);

    await t.enterText(one, 'abc');
    await t.enterText(two, 'abd');
    await t.tap(encrypt);
    await t.pumpAndSettle();
    expect(find.text(L('backup.password.mismatch')), findsOneWidget);
    expect(answers, isEmpty);

    await t.enterText(two, 'abc');
    await t.tap(encrypt);
    await t.pumpAndSettle();
    expect(answers, ['abc']);
  });

  testWidgets('no password and cancel are different answers', (t) async {
    var answers = await ask(t);
    await t.enterText(one, 'abc');
    await t.tap(find.byKey(const ValueKey('backupNoPassword')));
    await t.pumpAndSettle();
    expect(answers, ['']);

    answers = await ask(t);
    await t.tap(find.text(L('common.cancel')));
    await t.pumpAndSettle();
    expect(answers, [null]);
  });

  testWidgets('both fields show over the keyboard of an upright phone', (t) async {
    await ask(t, size: const Size(402, 874), keyboard: 336);
    expect(one.hitTestable(), findsOneWidget);
    expect(two.hitTestable(), findsOneWidget);
    expect(t.getRect(two).bottom, lessThanOrEqualTo(t.getRect(encrypt).top));
  });

  testWidgets('it fits a phone on its side with the keyboard up', (t) async {
    await ask(t, size: const Size(844, 390), keyboard: 200);
    expect(t.takeException(), isNull);
    expect(encrypt.hitTestable(), findsOneWidget);
  });
}
