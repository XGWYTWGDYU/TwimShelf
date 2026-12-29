import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tl_core/tl_core.dart';
import 'package:tl_native/tl_native.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/prefs.dart';
import '../l10n/l10n.dart';
import '../platform/arch.dart';
import '../platform/os.dart';
import 'format.dart';

/// 检查更新, in GitHub builds only: they are built with `--dart-define=TL_UPDATE_REPO=owner/name`;
/// every other build has none and never looks. At most once a day when the app opens, or when
/// asked in Settings. iOS and iPadOS download the release's (Flutter) .ipa in the browser — an
/// app from outside the App Store cannot install itself; Android downloads the release's APK
/// (checked against the release: size, SHA-256) and opens it.
class Updates {
  Updates._();
  static const repo = String.fromEnvironment('TL_UPDATE_REPO');
  /// The project's page (关于 › GitHub): this build's repository, or the public one.
  static String get projectUrl => 'https://github.com/${enabled ? repo : 'XGWYTWGDYU/TwimShelf'}';
  static bool get enabled => repo.contains('/');

  static Future<String> current() async => (await PackageInfo.fromPlatform()).version;

  /// Installer endings for this platform, preferred first; empty: the release page.
  static List<String> get _suffixes {
    if (OS.isAndroid) return const ['.apk'];
    if (OS.isIOS) return const ['-iOS-unsigned.ipa'];
    return const [];
  }

  static String? get _arch => currentArch();

  /// Checks off the UI isolate; null when current (or a skipped version, unless [manual]).
  static Future<UpdateInfo?> check({bool manual = false}) async {
    final p = Prefs.instance;
    final version = await current();
    final suffixes = _suffixes, arch = _arch, last = p.updateLastCheck, skipped = p.updateSkipped;
    final r = await coreRunAsync(() => Core.checkUpdate(repo: repo, current: version, suffixes: suffixes, arch: arch, manual: manual, lastCheck: last, skipped: skipped));
    if (r.checked) p.updateLastCheck = DateTime.now().millisecondsSinceEpoch;
    return r.info;
  }

  /// When the app opens: quiet unless there is a newer release (a failure is not shown).
  static Future<void> checkOnLaunch(BuildContext context) async {
    if (!enabled) return;
    try {
      if (OS.isAndroid) {
        final dir = await _dir();
        await coreRunAsync(() => Core.tidyUpdates(dir));
      }
      final info = await check();
      if (info != null && context.mounted) await offer(context, info);
    } catch (_) {}
  }

  /// From Settings: says when there is nothing newer, and why a check failed.
  static Future<void> checkNow(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(SnackBar(content: Text(L('update.checking'))));
    try {
      final info = await check(manual: true);
      messenger.hideCurrentSnackBar();
      if (!context.mounted) return;
      if (info == null) {
        messenger.showSnackBar(SnackBar(content: Text(L('update.current', [await current()]))));
      } else {
        await offer(context, info);
      }
    } catch (e) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(L('update.failed', ['$e']))));
    }
  }

  static Future<void> offer(BuildContext context, UpdateInfo info) async {
    // Android installs here; iOS downloads the .ipa in the browser (or opens the page without one)
    final installs = info.asset_url != null && OS.isAndroid;
    final choice = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('update.available.title', [info.version])),
        scrollable: true,
        content: FutureBuilder(
          future: current(),
          builder: (c, v) => Text([L('update.available.message', [v.data ?? '']), info.notes].where((t) => t.isNotEmpty).join('\n\n')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, 'skip'), child: Text(L('update.skip'))),
          TextButton(onPressed: () => Navigator.pop(c), child: Text(L('update.later'))),
          FilledButton(
            key: const ValueKey('updateGo'),
            onPressed: () => Navigator.pop(c, 'go'),
            child: Text(installs ? L('update.install') : L('update.openPage')),
          ),
        ],
      ),
    );
    if (choice == 'skip') Prefs.instance.updateSkipped = info.version;
    if (choice != 'go' || !context.mounted) return;
    if (!installs) {
      final u = Uri.tryParse(info.asset_url ?? info.page_url);
      if (u != null && u.scheme == 'https' && u.host == 'github.com') await launchUrl(u, mode: LaunchMode.externalApplication);
      return;
    }
    // (fetched only now: nothing large is downloaded before the person says so)
    await _install(context, info);
  }

  static Future<String> _dir() async => await TlNative.updatesDir() ?? '${(await getTemporaryDirectory()).path}${OS.pathSeparator}updates';

  static Future<String> _download(UpdateInfo info) async {
    final dir = await _dir();
    return coreRunAsync(() => Core.downloadUpdate(info, dir));
  }

  /// Hands the APK to the system's installer. When this app may not install packages yet, the
  /// system's page for allowing it opens instead, and the installer follows once back here (when
  /// it was allowed: the page does not open a second time).
  static Future<void> _openApk(String file) async {
    if (await TlNative.installApk(file)) return;
    late final AppLifecycleListener back;
    back = AppLifecycleListener(onResume: () {
      back.dispose();
      unawaited(TlNative.installApk(file, ask: false));
    });
  }

  static Future<void> _install(BuildContext context, UpdateInfo info) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: UpdateDownloadProgress(), duration: Duration(hours: 2)));
    try {
      final file = await _download(info);
      messenger.hideCurrentSnackBar();
      if (OS.isAndroid) await _openApk(file);
    } catch (e) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(L('update.failed', ['$e']))));
    }
  }
}

/// 正在下载更新, with how much of it is there: asked from the core twice a second while shown.
class UpdateDownloadProgress extends StatefulWidget {
  const UpdateDownloadProgress({super.key, this.read = Core.updateProgress});
  final ({int done, int total}) Function() read;

  @override
  State<UpdateDownloadProgress> createState() => _UpdateDownloadProgressState();
}

class _UpdateDownloadProgressState extends State<UpdateDownloadProgress> {
  late final Timer _timer;
  ({int done, int total}) _at = (done: 0, total: 0);

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final now = widget.read();
      if (mounted && now != _at) setState(() => _at = now);
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final part = _at.total > 0 ? (_at.done / _at.total).clamp(0.0, 1.0) : null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${L('update.downloading')}${part == null ? '' : ' ${(part * 100).floor()}%'}'),
        const SizedBox(height: 10),
        LinearProgressIndicator(value: part),
        if (_at.done > 0) ...[
          const SizedBox(height: 6),
          Text(_at.total > 0 ? '${formatBytes(_at.done)} / ${formatBytes(_at.total)}' : formatBytes(_at.done), style: const TextStyle(fontSize: 12)),
        ],
      ],
    );
  }
}
