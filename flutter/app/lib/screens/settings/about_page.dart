import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/identity.dart';
import '../../l10n/l10n.dart';
import '../settings_page.dart';
import 'diagnostics_page.dart';
import '../../widgets/text_menu.dart';
import '../welcome_page.dart';
import '../../services/updates.dart';

/// 关于: the app's icon, name and version, the welcome, the diagnostic report, and the project.
class AboutPage extends StatefulWidget {
  const AboutPage({super.key, required this.report});
  final ReportActions report;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  final _info = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(L('settings.about'))),
      body: SafeArea(
        top: false,
        bottom: false,
        child: ListView(padding: EdgeInsets.only(top: 8, bottom: 8 + MediaQuery.paddingOf(context).bottom), children: [
          const SizedBox(height: 32),
          Center(
            child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(26),
                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.16), blurRadius: 24, offset: const Offset(0, 8))],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(26),
                  child: Image.asset(
                    theme.brightness == Brightness.dark ? 'assets/app_icon_dark.png' : 'assets/app_icon.png',
                    width: 112,
                    height: 112,
                  ),
                ),
            ),
          ),
          const SizedBox(height: 20),
          Center(child: Text(appName, style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700))),
          const SizedBox(height: 14),
          FutureBuilder<PackageInfo>(
            future: _info,
            builder: (context, info) => Center(
              child: DecoratedBox(
                decoration: BoxDecoration(color: theme.colorScheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(14)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  child: Text(
                    info.data == null ? ' ' : '${L('about.version', [info.data!.version])} · ${L('about.build', [info.data!.buildNumber])}',
                    key: const ValueKey('aboutVersion'),
                    style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 28),
          SettingsSection(children: [
            ListTile(
              key: const ValueKey('about-welcome'),
              title: Text(L('menu.welcome')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Welcome.show(context),
            ),
            ListTile(
              key: const ValueKey('about-report'),
              title: Text(L('diag.report')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DiagnosticsPage(actions: widget.report))),
            ),
            // the welcome opens here at once (no "show it next time" switch); the project's page
            ListTile(
              key: const ValueKey('about-github'),
              title: const Text('GitHub'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => launchUrl(Uri.parse(Updates.projectUrl), mode: LaunchMode.externalApplication),
            ),
          ]),
          SettingsSection(title: L('about.acknowledgments'), children: [
            const ListTile(
              title: Text('Claude · ChatGPT · Gemini'),
            ),
          ]),
        ]),
      ),
    );
  }
}

/// The newest lines of the core's log.
class LogPage extends StatefulWidget {
  const LogPage({super.key, required this.file});
  final String file;
  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  late final Future<String> _text = _read();

  /// The newest lines first; the file is capped at 2 MB by the core.
  Future<String> _read() async {
    try {
      final lines = await File(widget.file).readAsLines();
      return lines.reversed.take(500).join('\n');
    } catch (_) {
      return '';
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(L('about.logs')),
          actions: [
            FutureBuilder<String>(
              future: _text,
              builder: (context, t) => IconButton(
                tooltip: L('viewer.copy'),
                icon: const Icon(Icons.copy),
                onPressed: (t.data ?? '').isEmpty ? null : () => Clipboard.setData(ClipboardData(text: t.data!)),
              ),
            ),
          ],
        ),
        body: FutureBuilder<String>(
          future: _text,
          builder: (context, t) => t.connectionState != ConnectionState.done
              ? const Center(child: CircularProgressIndicator())
              : t.data!.isEmpty
                  ? Center(child: Text(L('about.logs.empty')))
                  : SingleChildScrollView(
                      padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
                      child: SelectableText(contextMenuBuilder: appTextMenu, t.data!, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                    ),
        ),
      );
}
