import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../../l10n/l10n.dart';

/// Asks for a new backup's password, typed twice: '' for a backup without one, null when cancelled.
Future<String?> askNewBackupPassword(BuildContext context) =>
    showDialog<String>(context: context, builder: (_) => const _NewPassword());

/// The password that opens this backup ('' when it has none), asked for until it is right; null when
/// cancelled. Throws when the file cannot be read.
Future<String?> unlockBackup(BuildContext context, String path) async {
  var password = '';
  while (true) {
    if ((await Core.packLockAsync(path, password)).opens) return password;
    if (!context.mounted) return null;
    final wrong = password.isNotEmpty;
    final typed = await showDialog<String>(context: context, builder: (_) => _Unlock(wrong: wrong));
    if (typed == null || !context.mounted) return null;
    password = typed;
  }
}

Widget _field(String key, String label, TextEditingController text, {bool first = false, String? error, required VoidCallback done}) => TextField(
      key: ValueKey(key),
      controller: text,
      autofocus: first,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(labelText: label, errorText: error, errorMaxLines: 3),
      onSubmitted: (_) => done(),
    );

class _NewPassword extends StatefulWidget {
  const _NewPassword();
  @override
  State<_NewPassword> createState() => _NewPasswordState();
}

class _NewPasswordState extends State<_NewPassword> {
  final _one = TextEditingController(), _two = TextEditingController();
  String? _problem;

  @override
  void dispose() {
    _one.dispose();
    _two.dispose();
    super.dispose();
  }

  void _done() {
    if (_one.text.isEmpty) return setState(() => _problem = L('backup.password.empty'));
    if (_one.text != _two.text) return setState(() => _problem = L('backup.password.mismatch'));
    Navigator.pop(context, _one.text);
  }

  @override
  Widget build(BuildContext context) {
    final cancel = TextButton(onPressed: () => Navigator.pop(context), child: Text(L('common.cancel')));
    final none = TextButton(key: const ValueKey('backupNoPassword'), onPressed: () => Navigator.pop(context, ''), child: Text(L('backup.password.none')));
    final encrypt = FilledButton(key: const ValueKey('backupEncrypt'), onPressed: _done, child: Text(L('backup.password.encrypt')));
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 16),
      title: Text(L('backup.password.title')),
      // the fields come first: with the keyboard up, what may scroll out of view is the explanation
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _field('backupPassword', L('backup.password.field'), _one, first: true, done: () => FocusScope.of(context).nextFocus()),
          const SizedBox(height: 8),
          _field('backupPasswordRepeat', L('backup.password.repeat'), _two, error: _problem, done: _done),
          const SizedBox(height: 16),
          Text(L('backup.password.message')),
        ]),
      ),
      // a narrow window would put the three under one another, over the fields' room: two rows then
      actions: MediaQuery.sizeOf(context).width >= 560
          ? [cancel, none, encrypt]
          : [
              SizedBox(
                width: double.maxFinite,
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  encrypt,
                  Wrap(alignment: WrapAlignment.spaceBetween, children: [cancel, none]),
                ]),
              ),
            ],
    );
  }
}

class _Unlock extends StatefulWidget {
  const _Unlock({required this.wrong});
  final bool wrong;
  @override
  State<_Unlock> createState() => _UnlockState();
}

class _UnlockState extends State<_Unlock> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _done() {
    if (_text.text.isNotEmpty) Navigator.pop(context, _text.text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(L('backup.unlock.title')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(L('backup.unlock.message')),
            const SizedBox(height: 12),
            _field('unlockPassword', L('backup.password.field'), _text, first: true, error: widget.wrong ? L('backup.unlock.wrong') : null, done: _done),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(L('common.cancel'))),
          FilledButton(onPressed: _done, child: Text(L('common.ok'))),
        ],
      );
}
