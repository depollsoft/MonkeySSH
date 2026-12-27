import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../data/repositories/nearby_sync_repository.dart';
import '../../../domain/models/initial_sync.dart';
import '../../../domain/services/nearby_pro.dart';
import '../../../domain/services/nearby_sync_controller.dart';
import '../../../domain/services/sync_snapshot.dart';

/// The only path from a trusted pairing code to a joined library.
class InitialSyncDialog extends StatefulWidget {
  /// Reviews the group identified by [code] without sharing local records.
  const InitialSyncDialog({
    required this.controller,
    required this.code,
    super.key,
  });

  /// Owns the temporary discovery session and final enrollment.
  final NearbySyncController controller;

  /// Private pairing payload. Never include this in diagnostics.
  final String code;

  @override
  State<InitialSyncDialog> createState() => _InitialSyncDialogState();
}

class _InitialSyncDialogState extends State<InitialSyncDialog> {
  InitialSyncPreview? _preview;
  InitialSyncMode _mode = InitialSyncMode.merge;
  bool _confirming = false;
  bool _applying = false;
  String? _error;
  ModalRoute<void>? _route;

  bool get _active => mounted && _route?.isActive == true;
  bool get _current => _active && _route!.isCurrent;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_checkAccess);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _route = ModalRoute.of<void>(context);
      if (widget.controller.canPair) {
        unawaited(_load());
      } else {
        _checkAccess();
      }
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_checkAccess);
    widget.controller.cancelPreview();
    super.dispose();
  }

  // Losing access invalidates the earlier export authorization. A fresh
  // pairing is required even if the app unlocks again during discovery.
  void _checkAccess() {
    if (widget.controller.canPair) return;
    widget.controller.cancelPreview();
    final route = _route;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _confirming = false;
      _mode = InitialSyncMode.merge;
      _preview = null;
    });
    try {
      final preview = await widget.controller.previewJoin(
        widget.code,
        current: () => _current,
      );
      if (_active) setState(() => _preview = preview);
    } on Object catch (error) {
      _failed(error);
    }
  }

  void _failed(Object error) {
    if (!_active) return;
    setState(() {
      _preview = null;
      _applying = false;
      _confirming = false;
      _error = switch (error) {
        AmbiguousSyncMatches() => 'Too many identical linked items to match safely. Rename duplicate folders or hosts and try again.',
        InitialSyncChanged() => 'The libraries or responding devices changed. Review a fresh preview before joining.',
        MemberLibraryUnavailable() => 'A paired device couldn’t read its library. Open Nearby sync on your existing devices, resolve any issues and try again.',
        NoNearbyPro() => 'No device shared active Pro access. Update both apps and open MonkeySSH on a paired device with a current purchase.',
        NoSyncMember() => 'No paired device replied. Keep MonkeySSH open and unlocked on an existing member of this group on the same local network.',
        SyncConflict(localOnly: true) =>
          'Fix missing links on this device before joining the group.',
        SyncConflict() => 'Resolve conflicting edits on your existing devices first, then try again.',
        SyncRouteInUse() => 'Disconnect sessions that would be removed or rerouted and try again.',
        SyncForwardingEnabled() =>
          'Turn off agent forwarding for the affected hosts and try again.',
        PreviewSizeExceeded() => 'The combined preview exceeds 10 MiB. Sync the existing devices with each other first, then try again.',
        SyncSizeLimitExceeded() => 'This library exceeds the 5 MiB sync limit. Back up your data and reduce the library size before joining.',
        SyncSchemaMismatch() =>
          'Update MonkeySSH on both devices and try again.',
        UnreadableSyncSecrets() =>
          'Check saved passwords and SSH keys. A secret could not be read.',
        FormatException() =>
          'Check the library for missing or circular links, then try again.',
        _ => 'Couldn’t check the libraries. Check local network access and keep both apps open and unlocked.',
      };
    });
  }

  Future<void> _apply() async {
    final preview = _preview;
    if (preview == null || _applying || !_current) return;
    if (_mode != InitialSyncMode.merge && !_confirming) return;
    setState(() => _applying = true);
    try {
      await widget.controller.join(
        widget.code,
        preview,
        _mode,
        current: () => _current,
      );
    } on SyncCleanupPending {
      // The transaction committed. The controller retries live cleanup.
      if (mounted && _active) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Joined the group. Tap Sync now to finish closing old tunnels.',
            ),
          ),
        );
      }
    } on Object catch (error) {
      _failed(error);
      return;
    }
    if (mounted && _current) {
      Navigator.pop(context);
    } else if (_active) {
      _route!.navigator?.removeRoute(_route!);
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final replaceGroup = _mode == InitialSyncMode.thisDevice;
    final target = replaceGroup ? 'group' : 'device';
    return PopScope(
      canPop: !_applying,
      child: AlertDialog(
        scrollable: true,
        title: Text(_confirming ? 'Replace $target library?' : 'Initial sync'),
        content: SizedBox(
          width: 440,
          child: switch ((preview, _error)) {
            (_, final String message) => Text(message),
            (null, _) => const _Busy('Checking nearby libraries…'),
            _ when _applying => const _Busy(
              'Checking for changes and joining…',
            ),
            (final data?, _) when _confirming => Text(
              '${_consequence(data, _mode)}\n\n'
              '${replaceGroup ? 'Deletions will reach other devices as they sync. Offline edits may still arrive. ' : ''}'
              'Deleting a host also removes its local chat history and drafts. '
              'Save an encrypted backup first. You can’t undo this in sync.',
            ),
            (final data?, _) => _Comparison(
              preview: data,
              mode: _mode,
              onChanged: (value) => setState(() => _mode = value),
            ),
          },
        ),
        actions: [
          if (!_applying) ...[
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            if (_error != null)
              FilledButton(onPressed: _load, child: const Text('Retry'))
            else if (preview != null) ...[
              if (_confirming)
                TextButton(
                  onPressed: () => setState(() => _confirming = false),
                  child: const Text('Back'),
                ),
              FilledButton(
                style: _confirming
                    ? FilledButton.styleFrom(
                        backgroundColor: Theme.of(context).colorScheme.error,
                        foregroundColor: Theme.of(context).colorScheme.onError,
                      )
                    : null,
                onPressed: _confirming || _mode == InitialSyncMode.merge
                    ? _apply
                    : () => setState(() => _confirming = true),
                child: Text(
                  _confirming
                      ? 'Replace $target library'
                      : _mode == InitialSyncMode.merge
                      ? 'Join group'
                      : 'Continue',
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      const SizedBox(width: 12),
      Expanded(child: Text(text)),
    ],
  );
}

String _items(int n) => n == 1 ? '1 item' : '$n items';

String _consequence(
  InitialSyncPreview p,
  InitialSyncMode mode,
) => switch (mode) {
  InitialSyncMode.merge =>
    'Keep ${_items(p.common + p.localOnly + p.groupOnly)}. Add ${p.groupOnly} here and ${p.localOnly} to the group.',
  InitialSyncMode.thisDevice =>
    'Keep ${_items(p.common + p.localOnly)} from this device. Remove ${_items(p.groupOnly)} from the group.',
  InitialSyncMode.group =>
    'Keep ${_items(p.common + p.groupOnly)} from the group. Remove ${_items(p.localOnly)} from this device.',
};

class _Comparison extends StatelessWidget {
  const _Comparison({
    required this.preview,
    required this.mode,
    required this.onChanged,
  });
  final InitialSyncPreview preview;
  final InitialSyncMode mode;
  final ValueChanged<InitialSyncMode> onChanged;

  static const _names = {
    'host': 'Hosts',
    'key': 'SSH keys',
    'snippet': 'Snippets',
    'forward': 'Forwarding rules',
    'group': 'Host groups',
    'folder': 'Snippet folders',
  };

  @override
  Widget build(BuildContext context) {
    final count = preview.respondingDevices;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '${count == 1 ? '1 paired device' : '$count paired devices'} replied. Offline devices may bring additional changes later.',
        ),
        const SizedBox(height: 12),
        Table(
          columnWidths: const {0: FlexColumnWidth(2)},
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: [
            const TableRow(
              children: [
                Text('Library'),
                Text('Here', textAlign: TextAlign.end),
                Text('Group', textAlign: TextAlign.end),
              ],
            ),
            for (final row in preview.counts)
              TableRow(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Text(_names[row.kind]!),
                  ),
                  Text(
                    '${row.local}',
                    textAlign: TextAlign.end,
                    semanticsLabel:
                        '${_names[row.kind]} on this device, ${row.local}',
                  ),
                  Text(
                    '${row.group}',
                    textAlign: TextAlign.end,
                    semanticsLabel:
                        '${_names[row.kind]} in the group, ${row.group}',
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '${preview.common == 1 ? '1 exact match' : '${preview.common} exact matches'}. Different versions can appear as separate items.',
        ),
        const Divider(),
        RadioGroup<InitialSyncMode>(
          groupValue: mode,
          onChanged: (value) {
            if (value != null) onChanged(value);
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final option in InitialSyncMode.values)
                RadioListTile<InitialSyncMode>(
                  contentPadding: EdgeInsets.zero,
                  value: option,
                  title: Text(switch (option) {
                    InitialSyncMode.merge => 'Merge both libraries',
                    InitialSyncMode.thisDevice => 'Use this device’s library',
                    InitialSyncMode.group => 'Use the existing group’s library',
                  }),
                  subtitle: Text(_consequence(preview, option)),
                ),
            ],
          ),
        ),
        const Text('Device settings and host trust stay local.'),
      ],
    );
  }
}
