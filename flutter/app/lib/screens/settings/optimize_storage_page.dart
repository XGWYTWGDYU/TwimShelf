import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../../app/library.dart';
import '../../l10n/l10n.dart';
import '../../services/offload_support.dart';
import '../../widgets/choice_menu.dart';
import '../settings_page.dart';
import '../../services/format.dart';

class OptimizeStoragePage extends StatefulWidget {
  const OptimizeStoragePage({super.key, required this.library});
  final LibraryModel library;

  @override
  State<OptimizeStoragePage> createState() => _OptimizeStoragePageState();
}

class _OptimizeStoragePageState extends State<OptimizeStoragePage> {
  OffloadStatus? _status;
  SyncStatus? _sync;
  bool _running = false;
  // the counts change without a notification (a pass after a sync): read them every few seconds
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    widget.library.addListener(_refresh);
    _refresh();
    _poll = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  }

  @override
  void dispose() {
    widget.library.removeListener(_refresh);
    _poll?.cancel();
    super.dispose();
  }

  void _refresh() {
    OffloadStatus? st;
    SyncStatus? sy;
    try {
      st = Core.offloadStatus();
    } catch (_) {}
    try {
      sy = Core.syncStatus();
    } catch (_) {}
    if (mounted) setState(() { _status = st; _sync = sy; });
  }

  Future<void> _switchRole(bool on) async {
    try {
      final res = Core.offloadSwitch(on);
      final refusal = OffloadSupport.refusalMessage(res);
      if (refusal != null && mounted) {
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(refusal.title),
            content: Text(refusal.message),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(L('common.ok')))],
          ),
        );
        _refresh();
        return;
      }
      if (res.didSwitch) {
        widget.library.refresh();
        _refresh();
        if (on) await _runPolicy();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _setPolicy(OffloadPolicy policy) async {
    try {
      Core.offloadSetPolicy(policy);
      _refresh();
      await _runPolicy();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  /// After switching on or changing the policy: a pass in the background (there is no button for
  /// one; passes also run on their own after syncing).
  Future<void> _runPolicy() async {
    if (_running) return;
    _running = true;
    try {
      // videos first get their posters (without one a video is never removed)
      final thumbs = widget.library.thumbsIfReady;
      if (thumbs != null) await OffloadSupport.ensureVideoPosters(widget.library.directory, thumbs.cacheDir);
      await Core.offloadRunAsync();
      widget.library.refresh();
      if (mounted) _refresh();
    } catch (_) {
      // (the next pass after a sync tries again)
    } finally {
      _running = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = _status;
    final isOn = st?.offloading == true;
    final peers = _sync?.peers ?? const <PeerInfo>[];
    final scheme = Theme.of(context).colorScheme;

    // the same sections, icon tiles and menus as Settings and its other pages
    return Scaffold(
      appBar: AppBar(title: Text(L('offload.title'))),
      body: ListView(
        padding: EdgeInsets.only(top: 8, bottom: 8 + MediaQuery.paddingOf(context).bottom),
        children: [
          SettingsSection(footer: L('offload.footer'), children: [
            SwitchListTile(
              secondary: const SettingsIcon(Icons.cloud_download_outlined),
              title: Text(L('offload.toggle')),
              value: isOn,
              onChanged: _switchRole,
            ),
            if (OffloadSupport.fewFullWarning(st) case final warning?)
              ListTile(
                key: const ValueKey('offload-few-full'),
                leading: const SettingsIcon(Icons.warning_amber_rounded, iconColor: Colors.orange),
                title: Text(warning),
              ),
          ]),
          if (st != null && isOn)
            SettingsSection(title: L('offload.section.policy'), children: [
              ListTile(
                leading: const SettingsIcon(Icons.tune),
                title: Text(L('offload.policy.mode')),
                trailing: ChoiceMenu<bool>(
                  value: st.policy.isTarget,
                  items: [
                    (false, L('offload.policy.lowDisk')),
                    (true, L('offload.policy.target')),
                  ],
                  onChanged: (target) => _setPolicy(target
                      ? OffloadPolicy.target(OffloadSupport.targetPresets[2])
                      : OffloadPolicy.lowDisk(OffloadSupport.lowDiskPresets[1])),
                ),
              ),
              // the limit belongs to 原图总量上限 only: free space on the device needs no number
              if (st.policy.isTarget)
                ListTile(
                  leading: const SettingsIcon(Icons.sd_storage_outlined),
                  title: Text(L('offload.policy.maxBytes')),
                  trailing: ChoiceMenu<int>(
                    value: OffloadSupport.targetPresets.contains(st.policy.value) ? st.policy.value : OffloadSupport.targetPresets[2],
                    items: [for (final b in OffloadSupport.targetPresets) (b, formatBytes(b))],
                    onChanged: (b) => _setPolicy(OffloadPolicy.target(b)),
                  ),
                ),
            ]),
          SettingsSection(title: L('offload.section.devices'), footer: L('offload.devices.footer'), children: [
            ListTile(
              leading: SettingsIcon(Icons.smartphone, iconColor: isOn ? scheme.primary : Colors.green),
              title: Text((_sync?.device_name ?? '').isEmpty ? L('offload.thisDevice') : L('offload.thisDeviceNamed', [_sync!.device_name])),
              subtitle: Text(isOn ? L('offload.role.offloading') : L('offload.role.full')),
            ),
            for (final p in peers)
              ListTile(
                leading: SettingsIcon(
                  p.server ? Icons.dns_outlined : Icons.devices,
                  iconColor: (p.server || p.keeps_originals == true) ? Colors.green : Colors.grey,
                ),
                title: Text(p.name),
                subtitle: Text(OffloadSupport.roleText(p)),
              ),
          ]),
        ],
      ),
    );
  }
}
