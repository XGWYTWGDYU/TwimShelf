import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../../app/library.dart';
import '../../l10n/l10n.dart';
import '../../services/offload_support.dart';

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
  String? _lastNote;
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

  Future<void> _runPolicy() async {
    if (_running) return;
    setState(() { _running = true; _lastNote = null; });
    try {
      // videos first get their posters (without one a video is never removed)
      final thumbs = widget.library.thumbsIfReady;
      if (thumbs != null) await OffloadSupport.ensureVideoPosters(widget.library.directory, thumbs.cacheDir);
      final r = await Core.offloadRunAsync();
      widget.library.refresh();
      if (!mounted) return;
      setState(() {
        _running = false;
        _lastNote = r.removed > 0
            ? L('offload.policy.done', [r.removed, OffloadSupport.formatBytes(r.freedBytes)])
            : L('offload.policy.doneNone');
      });
      _refresh();
    } catch (e) {
      if (mounted) setState(() { _running = false; _lastNote = '$e'; });
    }
  }

  Widget _sectionHeader(BuildContext context, String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Text(title, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );

  @override
  Widget build(BuildContext context) {
    final st = _status;
    final isOn = st?.offloading == true;
    final peers = _sync?.peers ?? const <PeerInfo>[];

    return Scaffold(
      appBar: AppBar(title: Text(L('offload.title'))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Card(
            child: Column(children: [
              SwitchListTile(
                secondary: const Icon(Icons.cloud_download_outlined),
                title: Text(L('offload.toggle')),
                value: isOn,
                onChanged: _switchRole,
              ),
              if (st != null && (isOn || st.offloaded > 0))
                ListTile(
                  leading: const Icon(Icons.storage_outlined),
                  title: Text(st.offloaded > 0
                      ? L('offload.summary.saved', [st.offloaded, OffloadSupport.formatBytes(st.offloadedBytes)])
                      : L('offload.summary.none')),
                ),
              if (OffloadSupport.fewFullWarning(st) case final warning?)
                ListTile(
                  key: const ValueKey('offload-few-full'),
                  leading: const Icon(Icons.warning_amber_rounded, color: Colors.orange),
                  title: Text(warning),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
            child: Text(L('offload.footer'), style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
          if (st != null && isOn) ...[
            _sectionHeader(context, L('offload.section.policy')),
            Card(
              child: Column(children: [
                ListTile(
                  leading: const Icon(Icons.tune),
                  title: Text(L('offload.policy.mode')),
                  trailing: DropdownButton<bool>(
                    underline: const SizedBox.shrink(),
                    value: st.policy.isTarget,
                    items: [
                      DropdownMenuItem(value: false, child: Text(L('offload.policy.lowDisk'))),
                      DropdownMenuItem(value: true, child: Text(L('offload.policy.target'))),
                    ],
                    onChanged: (target) {
                      if (target == null) return;
                      _setPolicy(target
                          ? OffloadPolicy.target(OffloadSupport.targetPresets[2])
                          : OffloadPolicy.lowDisk(OffloadSupport.lowDiskPresets[1]));
                    },
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.sd_storage_outlined),
                  title: Text(st.policy.isTarget ? L('offload.policy.maxBytes') : L('offload.policy.minFree')),
                  trailing: DropdownButton<int>(
                    underline: const SizedBox.shrink(),
                    value: (st.policy.isTarget ? OffloadSupport.targetPresets : OffloadSupport.lowDiskPresets)
                            .contains(st.policy.value)
                        ? st.policy.value
                        : (st.policy.isTarget ? OffloadSupport.targetPresets[2] : OffloadSupport.lowDiskPresets[1]),
                    items: [
                      for (final b in (st.policy.isTarget ? OffloadSupport.targetPresets : OffloadSupport.lowDiskPresets))
                        DropdownMenuItem(value: b, child: Text(OffloadSupport.formatBytes(b))),
                    ],
                    onChanged: (b) {
                      if (b == null) return;
                      _setPolicy(st.policy.isTarget ? OffloadPolicy.target(b) : OffloadPolicy.lowDisk(b));
                    },
                  ),
                ),
                ListTile(
                  leading: _running ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.play_circle_outline),
                  title: Text(_running ? L('offload.policy.running') : L('offload.policy.runNow')),
                  subtitle: _lastNote != null ? Text(_lastNote!) : null,
                  onTap: _running ? null : _runPolicy,
                ),
              ]),
            ),
            const SizedBox(height: 16),
          ],
          _sectionHeader(context, L('offload.section.devices')),
          Card(
            child: Column(children: [
              ListTile(
                leading: Icon(Icons.smartphone, color: isOn ? Theme.of(context).colorScheme.primary : Colors.green),
                title: Text((_sync?.device_name ?? '').isEmpty ? L('offload.thisDevice') : L('offload.thisDeviceNamed', [_sync!.device_name])),
                subtitle: Text(isOn ? L('offload.role.offloading') : L('offload.role.full')),
              ),
              for (final p in peers)
                ListTile(
                  leading: Icon(
                    p.server ? Icons.dns_outlined : Icons.devices,
                    color: (p.server || p.keeps_originals == true) ? Colors.green : Colors.grey,
                  ),
                  title: Text(p.name),
                  subtitle: Text(OffloadSupport.roleText(p)),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
            child: Text(L('offload.devices.footer'), style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}
