import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../domain/models/monetization.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/nearby_group.dart';
import '../../../domain/services/nearby_sync_controller.dart';
import '../../widgets/premium_access.dart';
import '../../widgets/premium_badge.dart';
import '../../widgets/public_key_share_sheet.dart';
import '../transfer_screen.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// Pairing and live sync controls next to the independent recovery archive.
class NearbySyncSettings extends ConsumerWidget {
  /// Creates the settings group.
  const NearbySyncSettings({required this.hasAccess, super.key});

  /// Current access to encrypted transfers.
  final bool hasAccess;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sync = ref.watch(nearbySyncProvider);
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final receipt = sync.lastReceipt;
        final conflict = sync.conflict;
        final status = switch ((
          hasAccess,
          sync.checking,
          sync.problem,
          receipt,
        )) {
          (false, _, _, _) => 'Paused · MonkeySSH Pro required',
          (_, true, _, _) => 'Checking nearby devices…',
          (_, _, final String error, _) => error,
          (_, _, _, final DateTime time) =>
            'Last device reply at ${TimeOfDay.fromDateTime(time).format(context)}',
          _ => 'Open MonkeySSH on both devices on the same Wi-Fi.',
        };
        return SettingsGroupCard(
          children: [
            if (!sync.enabled)
              ListTile(
                leading: const Icon(Icons.devices_rounded, size: 22),
                title: const Text('Nearby sync'),
                subtitle: const Text(
                  'Pair your devices to sync over Wi-Fi while both apps are open.',
                ),
                trailing: hasAccess
                    ? const Icon(Icons.chevron_right_rounded)
                    : const PremiumBadge(),
                onTap: () => unawaited(_pair(context, ref, sync)),
              )
            else ...[
              ListTile(
                leading: const Icon(Icons.sync_rounded, size: 22),
                title: const Text('Sync now'),
                subtitle: Text(status),
                onTap: !hasAccess || sync.checking ? null : sync.syncNow,
              ),
              if (conflict != null)
                ListTile(
                  leading: const Icon(Icons.difference_outlined, size: 22),
                  title: const Text('Review conflicting edits'),
                  subtitle: const Text(
                    'Choose how to combine the changes on your devices.',
                  ),
                  onTap: sync.checking
                      ? null
                      : () async {
                          final choice = await showDialog<String>(
                            context: context,
                            builder: (context) => AlertDialog(
                              scrollable: true,
                              title: Text(
                                'Review ${conflict.recordId.split(':').first} changes',
                              ),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (conflict.explanation case final message?)
                                    Text(message),
                                  const Text(
                                    'Your choice will apply to both devices.',
                                  ),
                                  for (final entry in conflict.choices.entries)
                                    ListTile(
                                      title: Text(entry.value),
                                      onTap: () =>
                                          Navigator.pop(context, entry.key),
                                    ),
                                ],
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context),
                                  child: const Text('Cancel'),
                                ),
                              ],
                            ),
                          );
                          if (choice != null && context.mounted) {
                            await sync.choose(choice);
                          }
                        },
                ),
              ListTile(
                leading: const Icon(Icons.qr_code_rounded, size: 22),
                title: const Text('Pair another device'),
                onTap: () => unawaited(_pair(context, ref, sync)),
              ),
              ListTile(
                leading: const Icon(Icons.link_off_rounded, size: 22),
                title: const Text('Leave sync group'),
                onTap: () => unawaited(_leave(context, sync)),
              ),
            ],
          ],
        ).forSetting(SettingsControl.nearbySync);
      },
    );
  }

  Future<void> _leave(BuildContext context, NearbySyncController sync) async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Stop syncing this device?'),
        content: const Text(
          'Your data stays on this device. Other devices can still sync with each other. To revoke a lost code, start a new group on all your remaining devices.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Leave group'),
          ),
        ],
      ),
    );
    if (leave == true && context.mounted) {
      try {
        await sync.forget();
      } on Object {
        if (context.mounted) _failed(context);
      }
    }
  }

  void _failed(BuildContext context) => ScaffoldMessenger.of(context)
      .showSnackBar(
        const SnackBar(
          content: Text(
            'Couldn’t change nearby sync. Unlock the app and try again.',
          ),
        ),
      );

  // There is one native capture policy per app window. Reserve it before
  // even the entitlement check can yield, across all Settings instances.
  static bool _pairing = false;

  Future<void> _pair(
    BuildContext context,
    WidgetRef ref,
    NearbySyncController sync,
  ) async {
    if (_pairing) return;
    _pairing = true;
    try {
      await _runPairing(context, ref, sync);
    } finally {
      _pairing = false;
    }
  }

  Future<void> _runPairing(
    BuildContext context,
    WidgetRef ref,
    NearbySyncController sync,
  ) async {
    final access = await requireMonetizationFeatureAccess(
      context: context,
      ref: ref,
      feature: MonetizationFeature.migrationImportExport,
      blockedAction: 'Sync paired devices',
      blockedOutcome: 'Unlock Pro to sync your encrypted library over Wi-Fi.',
    );
    if (!access || !context.mounted) return;
    try {
      final existing = sync.enabled;
      final action = existing
          ? _Action.create
          : await showDialog<_Action>(
              context: context,
              builder: (context) => AlertDialog(
                scrollable: true,
                title: const Text('Nearby sync'),
                content: const Text(
                  'Paired devices automatically share hosts, passwords, private keys, snippets, and forwarding rules while open on the same Wi-Fi. Edits and deletions travel both ways.\n\n'
                  'Use only your own devices. Save an encrypted backup before pairing.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context, _Action.join),
                    child: const Text('Scan code'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, _Action.create),
                    child: const Text('Start group'),
                  ),
                ],
              ),
            );
      if (action == null || !context.mounted) return;
      String? scanned;
      if (action == _Action.join) {
        final route = DialogRoute<String>(
          context: context,
          builder: (_) => _PrivatePairingDialog(sync: sync),
        );
        scanned = await Navigator.of(context, rootNavigator: true).push(route);
        await route.completed;
        if (scanned == null || !context.mounted) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: const Text('Trust this group?'),
            content: const Text(
              'Only join if you scanned the code directly from MonkeySSH on your own device. Everyone with this code can read and change your saved credentials and private keys.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Join group'),
              ),
            ],
          ),
        );
        if (confirmed != true || !context.mounted) return;
      }
      final authorized = await authorizeSensitiveTransferExport(
        context: context,
        authService: ref.read(authServiceProvider),
        readAuthState: () =>
            context.mounted ? ref.read(authStateProvider) : AuthState.locked,
        reason: 'Authenticate to share your encrypted library',
      );
      if (!authorized || !context.mounted || sync.enabled != existing) return;
      if (!await sync.waitForPairing() ||
          !context.mounted ||
          sync.enabled != existing) {
        return;
      }
      final code = existing
          ? await sync.pairingCode()
          : scanned ?? NearbyGroup.generate();
      if (!context.mounted) return;
      if (!existing) await sync.enroll(code);
      if (scanned != null || !context.mounted) return;
      if (!await sync.waitForPairing() || !context.mounted) return;
      final route = DialogRoute<void>(
        context: context,
        builder: (_) => _PrivatePairingDialog(code: code, sync: sync),
      );
      await Navigator.of(context, rootNavigator: true).push(route);
      // pop completes before disposal. Keep the lock until the QR has
      // disappeared and its channel handler has been removed.
      await route.completed;
    } on Object {
      if (context.mounted) _failed(context);
    }
  }
}

enum _Action { create, join }

class _PrivatePairingDialog extends StatefulWidget {
  const _PrivatePairingDialog({required this.sync, this.code});
  final NearbySyncController sync;
  final String? code;
  @override
  State<_PrivatePairingDialog> createState() => _PrivatePairingDialogState();
}

class _PrivatePairingDialogState extends State<_PrivatePairingDialog> {
  static const _privacy = MethodChannel(
    'xyz.depollsoft.monkeyssh/pairing_privacy',
  );
  late final AppLifecycleListener _listener;
  bool _private = false;
  bool _captureChanged = false;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(
      onStateChange: (state) {
        if (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) {
          _dismiss();
        } else {
          setState(() => _foreground = state == AppLifecycleState.resumed);
        }
      },
    );
    widget.sync.addListener(_checkAccess);
    _privacy.setMethodCallHandler((call) async {
      if (mounted && call.method == 'canDisplay') {
        _captureChanged = true;
        setState(() => _private = call.arguments == true);
      }
    });
    unawaited(_protect());
  }

  Future<void> _protect() async {
    try {
      final available = await _privacy.invokeMethod<bool>('protect', true);
      if (mounted && !_captureChanged) {
        setState(() => _private = available == true);
      }
    } on Exception {
      // Fail closed if the native screen-capture check isn't available.
    }
  }

  void _checkAccess() {
    if (widget.sync.enabled != (widget.code != null) ||
        (!widget.sync.canPair &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed)) {
      _dismiss();
    } else if (mounted) {
      setState(() {});
    }
  }

  void _dismiss() {
    if (!mounted) return;
    setState(() => _private = false);
    if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
  }

  @override
  void dispose() {
    _privacy.setMethodCallHandler(null);
    _privacy.invokeMethod<bool>('protect', false).ignore();
    widget.sync.removeListener(_checkAccess);
    _listener.dispose();
    super.dispose();
  }

  // The camera also contains the reusable secret. Do not mount its
  // platform preview until the same protection as the QR is in effect.
  bool get _visible =>
      _foreground &&
      _private &&
      widget.sync.canPair &&
      widget.sync.enabled == (widget.code != null);

  @override
  Widget build(BuildContext context) {
    final code = widget.code;
    if (code == null) {
      return _Scanner(visible: _visible, canAccept: () => mounted && _visible);
    }
    return AlertDialog(
      scrollable: true,
      title: const Text('Pair another device'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'On your other device, open Import & Export → Nearby sync → Scan code.',
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: !_foreground || !widget.sync.canPair || !widget.sync.enabled
                ? const SizedBox.square(dimension: 208)
                : !_private
                ? const Text(
                    'Pause screen recording or mirroring to show the pairing code.',
                  )
                : PublicKeyQrCode(
                    data: code,
                    semanticLabel: 'Private pairing code',
                    size: 208,
                  ),
          ),
          const Text(
            'Keep this code private. Anyone with a copy can join this group and access your SSH keys.',
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

class _Scanner extends StatefulWidget {
  const _Scanner({required this.visible, required this.canAccept});

  final bool visible;
  final bool Function() canAccept;
  @override
  State<_Scanner> createState() => _ScannerState();
}

class _ScannerState extends State<_Scanner> {
  bool _invalid = false;
  bool _done = false;

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Scan pairing code'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: 240,
          child: !widget.visible
              ? const Center(
                  child: Text(
                    'Pause screen recording or mirroring to scan the pairing code.',
                  ),
                )
              : MobileScanner(
                  errorBuilder: (_, _) => const Center(
                    child: Text(
                      'Camera unavailable. Check camera access in Settings.',
                    ),
                  ),
                  onDetect: (capture) {
                    if (!mounted ||
                        !widget.canAccept() ||
                        _done ||
                        ModalRoute.of(context)?.isCurrent != true) {
                      return;
                    }
                    for (final barcode in capture.barcodes) {
                      if (barcode.format != BarcodeFormat.qrCode) continue;
                      final code = barcode.rawValue;
                      if (code == null) continue;
                      try {
                        NearbyGroup(code);
                        _done = true;
                        Navigator.pop(context, code);
                        return;
                      } on FormatException {
                        if (!_invalid) setState(() => _invalid = true);
                      }
                    }
                  },
                ),
        ),
        if (_invalid)
          const Text('Scan the code shown in MonkeySSH on your other device.'),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
    ],
  );
}
