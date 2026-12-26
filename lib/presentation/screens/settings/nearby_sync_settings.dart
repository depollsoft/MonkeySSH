import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../domain/models/monetization.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/nearby_group.dart';
import '../../../domain/services/nearby_sync_controller.dart';
import '../../widgets/premium_access.dart';
import '../../widgets/public_key_share_sheet.dart';
import '../transfer_screen.dart';
import 'initial_sync_dialog.dart';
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
          (_, true, _, _) => 'Checking nearby devices…',
          (false, _, _, _) => 'Library sync paused. Open MonkeySSH on a paired device with Pro to renew access.',
          (_, _, final String error, _) => error,
          (_, _, _, final DateTime time) =>
            'Last device reply at ${TimeOfDay.fromDateTime(time).format(context)}',
          _ =>
            'Keep MonkeySSH active on both devices on the same local network.',
        };
        return SettingsGroupCard(
          children: [
            if (!sync.enabled)
              ListTile(
                leading: const Icon(Icons.devices_rounded, size: 22),
                title: const Text('Nearby sync'),
                subtitle: Text(
                  hasAccess
                      ? 'Sync over a local network while both apps are active.'
                      : 'Join your group to share Pro and sync your library.',
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => unawaited(_pair(context, ref, sync)),
              )
            else ...[
              ListTile(
                leading: const Icon(Icons.sync_rounded, size: 22),
                title: Text(hasAccess ? 'Sync now' : 'Check for Pro'),
                subtitle: Text(status),
                onTap: sync.checking ? null : sync.syncNow,
              ),
              if (hasAccess && conflict != null)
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
              if (hasAccess)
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
          'Your library stays on this device. You stop sharing Pro with this group. Devices that are offline may keep shared access for up to 30 days. To revoke a lost code, start a new group on all your remaining devices.',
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
    try {
      final existing = sync.enabled;
      final action = existing
          ? _Action.create
          : await showDialog<_Action>(
              context: context,
              builder: (context) => AlertDialog(
                scrollable: true,
                title: const Text('Nearby sync'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'Paired devices share Pro, hosts, passwords, private keys, snippets, and forwarding rules on the same local network. Edits and deletions travel both ways.\n\n'
                      'Use only your own devices. Shared Pro lasts up to 30 days after the last purchase check. Save an encrypted backup before pairing.',
                    ),
                    const SizedBox(height: 12),
                    if (defaultTargetPlatform != TargetPlatform.windows)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.qr_code_scanner_rounded),
                        title: const Text('Scan code'),
                        onTap: () => Navigator.pop(context, _Action.scan),
                      ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.keyboard_outlined),
                      title: const Text('Enter code'),
                      subtitle: const Text('Join without a camera'),
                      onTap: () => Navigator.pop(context, _Action.enter),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                  if (hasAccess ||
                      defaultTargetPlatform != TargetPlatform.windows)
                    FilledButton(
                      onPressed: () => Navigator.pop(context, _Action.create),
                      child: const Text('Start group'),
                    ),
                ],
              ),
            );
      if (action == null || !context.mounted) return;
      if (action == _Action.create) {
        final access = await requireMonetizationFeatureAccess(
          context: context,
          ref: ref,
          feature: MonetizationFeature.migrationImportExport,
          blockedAction: 'Start a sync group',
          blockedOutcome:
              'Unlock Pro to sync your encrypted library over Wi-Fi.',
        );
        if (!access || !context.mounted) return;
      }
      String? joiningCode;
      if (action != _Action.create) {
        final route = DialogRoute<String>(
          context: context,
          builder: (_) => _PrivatePairingDialog(
            sync: sync,
            manual: action == _Action.enter,
          ),
        );
        joiningCode = await Navigator.of(
          context,
          rootNavigator: true,
        ).push(route);
        await route.completed;
        if (joiningCode == null || !context.mounted) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: const Text('Trust this group?'),
            content: const Text(
              'Only join if you got the code directly from MonkeySSH on your own device. Everyone with this code can read and change your saved credentials and private keys after you join. Previewing sends none of your records.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Preview libraries'),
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
      if (joiningCode != null) {
        final code = joiningCode;
        final route = DialogRoute<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => InitialSyncDialog(controller: sync, code: code),
        );
        await Navigator.of(context, rootNavigator: true).push(route);
        await route.completed;
        return;
      }
      final code = existing ? await sync.pairingCode() : NearbyGroup.generate();
      if (!context.mounted) return;
      if (!existing) await sync.enroll(code);
      if (!context.mounted) return;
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

enum _Action { create, scan, enter }

enum _SpokenCode { hidden, warning, allowed }

class _PrivatePairingDialog extends StatefulWidget {
  const _PrivatePairingDialog({
    required this.sync,
    this.code,
    this.manual = false,
  });
  final bool manual;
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
  bool _showText = false;
  _SpokenCode _spoken = _SpokenCode.hidden;
  bool _acknowledged = false;
  final _desktop =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows;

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
          setState(() {
            _foreground = state == AppLifecycleState.resumed;
            if (!_foreground) {
              _acknowledged = false;
              _spoken = _SpokenCode.hidden;
            }
          });
        }
      },
    );
    widget.sync.addListener(_checkAccess);
    // Require an explicit acknowledgement on desktop before displaying
    // a secret or mounting the camera.
    // The two mobile runners continue to require their native protection.
    if (_desktop) return;
    _privacy.setMethodCallHandler((call) async {
      if (mounted && call.method == 'canDisplay') {
        _captureChanged = true;
        setState(() {
          _private = call.arguments == true;
          if (!_private) _spoken = _SpokenCode.hidden;
        });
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
      setState(() {
        if (!_visible) _spoken = _SpokenCode.hidden;
      });
    }
  }

  void _dismiss() {
    if (!mounted) return;
    setState(() {
      _private = false;
      _acknowledged = false;
      _spoken = _SpokenCode.hidden;
    });
    if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
  }

  @override
  void dispose() {
    if (!_desktop) {
      _privacy.setMethodCallHandler(null);
      _privacy.invokeMethod<bool>('protect', false).ignore();
    }
    widget.sync.removeListener(_checkAccess);
    _listener.dispose();
    super.dispose();
  }

  // The camera also contains the reusable secret. Do not mount its
  // platform preview until the same protection as the QR is in effect.
  bool get _visible =>
      _foreground &&
      (_desktop ? _acknowledged : _private) &&
      widget.sync.canPair &&
      widget.sync.enabled == (widget.code != null);

  @override
  Widget build(BuildContext context) {
    final code = widget.code;
    if (_desktop && !_visible) {
      return AlertDialog(
        scrollable: true,
        title: const Text('Keep your pairing code private'),
        content: const Text(
          'Stop screen sharing and recording before continuing. Screenshots can reveal your pairing code. Anyone with the code can access your saved SSH keys.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed:
                _foreground &&
                    widget.sync.canPair &&
                    widget.sync.enabled == (code != null)
                ? () => setState(() => _acknowledged = true)
                : null,
            child: Text(
              code != null
                  ? 'Show code'
                  : widget.manual
                  ? 'Enter code'
                  : 'Use camera',
            ),
          ),
        ],
      );
    }
    if (widget.manual) {
      return _ManualPairingInput(
        visible: _visible,
        canAccept: () => mounted && _visible,
      );
    }
    if (code == null) {
      return _Scanner(visible: _visible, canAccept: () => mounted && _visible);
    }
    return AlertDialog(
      scrollable: true,
      title: const Text('Pair another device'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _showText
                ? 'On your other device, choose Nearby sync → Enter code. Type these seven groups in order.'
                : 'On your other device, open Import & Export → Nearby sync → Scan code.',
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: !_foreground || !widget.sync.canPair || !widget.sync.enabled
                ? const SizedBox.square(dimension: 208)
                : !_visible
                ? const Text(
                    'Pause screen recording or mirroring to show the pairing code.',
                  )
                : _showText
                ? _ManualPairingCode(
                    code: code,
                    spoken: _spoken,
                    onChanged: (state) {
                      if (_visible &&
                          _showText &&
                          ModalRoute.of(context)?.isCurrent == true) {
                        setState(() => _spoken = state);
                      }
                    },
                  )
                : PublicKeyQrCode(
                    data: code,
                    semanticLabel: 'Private pairing code',
                    size: 208,
                  ),
          ),
          TextButton.icon(
            onPressed: _visible
                ? () => setState(() {
                    _showText = !_showText;
                    _spoken = _SpokenCode.hidden;
                  })
                : null,
            icon: Icon(_showText ? Icons.qr_code : Icons.keyboard_outlined),
            label: Text(_showText ? 'Show QR code' : 'Show text code'),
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

/// Reading the secret aloud is a separate opt-in for this reveal only.
/// Keep selection disabled even when the user allows screen reader access.
class _ManualPairingCode extends StatelessWidget {
  const _ManualPairingCode({
    required this.code,
    required this.spoken,
    required this.onChanged,
  });
  final String code;
  final _SpokenCode spoken;
  final ValueChanged<_SpokenCode> onChanged;

  @override
  Widget build(BuildContext context) {
    final groups = NearbyGroup(code).manualCode.split(' ');
    final style = Theme.of(context).textTheme.titleMedium
        ?.copyWith(fontFamily: 'monospace', letterSpacing: 2, height: 1.5);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (spoken == _SpokenCode.warning) ...[
          Semantics(
            liveRegion: true,
            child: const Text(
              'Your screen reader may speak this private code aloud. Use headphones or move somewhere private first.',
            ),
          ),
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              TextButton(
                onPressed: () => onChanged(_SpokenCode.hidden),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => onChanged(_SpokenCode.allowed),
                child: const Text('Allow reading'),
              ),
            ],
          ),
        ] else
          TextButton.icon(
            icon: const Icon(Icons.record_voice_over_outlined),
            label: Text(
              spoken == _SpokenCode.allowed
                  ? 'Hide from screen reader'
                  : 'Screen reader access',
            ),
            onPressed: () => onChanged(
              spoken == _SpokenCode.allowed
                  ? _SpokenCode.hidden
                  : _SpokenCode.warning,
            ),
          ),
        SelectionContainer.disabled(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (index, group) in groups.indexed)
                if (spoken == _SpokenCode.allowed)
                  Semantics(
                    container: true,
                    excludeSemantics: true,
                    label:
                        'Group ${index + 1} of ${groups.length}, ${group.split('').join(' ')}',
                    child: Text(
                      group,
                      textDirection: TextDirection.ltr,
                      style: style,
                    ),
                  )
                else
                  ExcludeSemantics(
                    child: Text(
                      group,
                      textDirection: TextDirection.ltr,
                      style: style,
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ManualPairingInput extends StatefulWidget {
  const _ManualPairingInput({required this.visible, required this.canAccept});
  final bool visible;
  final bool Function() canAccept;
  @override
  State<_ManualPairingInput> createState() => _ManualPairingInputState();
}

class _ManualPairingInputState extends State<_ManualPairingInput> {
  final _controller = TextEditingController();
  bool _invalid = false;

  void _submit() {
    if (!widget.canAccept() || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final code = NearbyGroup.decodeManualCode(_controller.text);
    if (code == null) {
      setState(() => _invalid = true);
      return;
    }
    _controller.clear();
    Navigator.pop(context, code);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Enter pairing code'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'On a paired device, choose Pair another device → Show text code. Enter the seven groups here. Spaces and capitalization don’t matter.',
        ),
        const SizedBox(height: 16),
        if (widget.visible)
          TextField(
            controller: _controller,
            autofocus: true,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autofillHints: null,
            textInputAction: TextInputAction.done,
            keyboardType: TextInputType.visiblePassword,
            textDirection: TextDirection.ltr,
            onSubmitted: (_) => _submit(),
            onChanged: (_) => setState(() => _invalid = false),
            decoration: InputDecoration(
              labelText: 'Private code',
              counterText:
                  '${_controller.text.replaceAll(RegExp(r"[\s-]"), "").length} of ${NearbyGroup.manualLength}',
              errorText: _invalid ? 'Check the code and try again.' : null,
            ),
          )
        else
          const Text('Pause screen recording or mirroring to enter the code.'),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: widget.visible ? _submit : null,
        child: const Text('Continue'),
      ),
    ],
  );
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
                      'Camera unavailable. Check camera access or go back and choose Enter code.',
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
