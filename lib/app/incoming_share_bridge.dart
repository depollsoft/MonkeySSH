import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/services/auth_service.dart';
import '../domain/services/local_notification_service.dart';
import '../presentation/controllers/acp_open_chats.dart';
import '../presentation/models/incoming_share.dart';
import '../presentation/providers/entity_list_providers.dart';
import '../presentation/widgets/acp_session_switcher.dart';
import '../presentation/widgets/incoming_share.dart';
import 'app_link_navigation.dart';
import 'notification_navigation.dart';
import 'router.dart';
import 'routes.dart';

/// Pulls one share at a time after the normal foreground lock check.
/// Native wakeups are hints only. A cold engine can miss them all.
class IncomingShareBridge extends ConsumerStatefulWidget {
  /// Wraps the root navigator.
  const IncomingShareBridge({required this.child, super.key});

  /// The app navigator.
  final Widget child;

  @override
  ConsumerState<IncomingShareBridge> createState() =>
      _IncomingShareBridgeState();
}

class _IncomingShareBridgeState extends ConsumerState<IncomingShareBridge> {
  late final AppLifecycleListener _lifecycle;
  static const _channel = MethodChannel(
    'xyz.depollsoft.monkeyssh/incoming_share',
  );
  IncomingShare? _item;
  ShareDestination? _destination;
  ModalBottomSheetRoute<ShareDestination>? _picker;
  bool _busy = false;
  bool _requested = false;
  Timer? _expiry;

  bool get _allowed =>
      mounted &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      appLinkNavigationAllowed(ref.read(authStateProvider));

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _schedule);
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'available') _schedule();
    });
    ref.listenManual(authStateProvider, (_, state) {
      if (!appLinkNavigationAllowed(state)) {
        // A root sheet can outlive the protected page. Keep the item for a
        // fresh choice after unlock, but revoke both the picker and its result.
        _destination = null;
        _dismissPicker();
      }
      _schedule();
    });
    _schedule();
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _lifecycle.dispose();
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  void _schedule() {
    if (!mounted) return;
    _requested = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_check()));
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _dismissPicker() {
    final picker = _picker;
    if (picker == null) return;
    _picker = null;
    // Auth changes can rebuild the navigator in this frame. Remove only
    // our route if it survived, even if another dialog is now above it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = picker.navigator;
      if (navigator != null && navigator.mounted && picker.isActive) {
        navigator.removeRoute(picker);
      }
    });
  }

  void _clear() {
    _expiry?.cancel();
    _dismissPicker();
    setState(() {
      _item = null;
      _destination = null;
    });
    _schedule();
  }

  Future<void> _check() async {
    if (!_allowed ||
        _busy ||
        _picker != null ||
        _destination != null ||
        !_requested) {
      return;
    }
    _busy = true;
    _requested = false;
    try {
      if (_item == null) {
        final payload = await _channel.invokeMapMethod<Object?, Object?>(
          'take',
        );
        if (!mounted || payload == null) return;
        _item = IncomingShare.decode(payload);
        _expiry = Timer(const Duration(hours: 1), _clear);
      }
      if (!_allowed) return;
      final navigator = appNavigatorKey.currentState;
      if (navigator == null || !navigator.mounted) {
        _schedule();
        return;
      }
      // The picker owns its own lifetime. A disposed navigator may never
      // complete its push future, so it must not hold the native read lock.
      unawaited(_pickDestination(navigator, _item!));
    } on MissingPluginException {
      // Desktop and web have no native share target.
    } on FormatException {
      // A rejected record has already been removed. Continue with any
      // later shares, including those staged while the app was locked.
      _showReadFailure();
      _schedule();
    } on PlatformException {
      _showReadFailure();
    } finally {
      _busy = false;
      if (_requested) _schedule();
    }
  }

  Future<void> _pickDestination(
    NavigatorState navigator,
    IncomingShare item,
  ) async {
    final localizations = MaterialLocalizations.of(navigator.context);
    // Own the route before its first build so even a lock between frames
    // can dismiss it without popping an unrelated route.
    final picker = ModalBottomSheetRoute<ShareDestination>(
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      barrierLabel: localizations.scrimLabel,
      barrierOnTapHint: localizations.scrimOnTapHint(
        localizations.bottomSheetLabel,
      ),
      modalBarrierColor: Theme.of(navigator.context)
          .bottomSheetTheme
          .modalBarrierColor,
      builder: (_) => _SharePicker(item: item),
    );
    _picker = picker;
    final target = await navigator.push(picker);
    if (!mounted || _picker != picker) return;
    _picker = null;
    if (!_allowed || _item != item) return;
    if (target == null) {
      _clear();
      return;
    }
    setState(() => _destination = target);
    final session = target.session;
    if (session != null && ref.read(acpOpenChatsProvider).contains(session)) {
      return;
    }
    final router = ref.read(routerProvider);
    final location = session == null
        ? router.namedLocation(
            target.upload ? Routes.sftp : Routes.terminal,
            pathParameters: {'hostId': target.hostId.toString()},
          )
        : buildAgentChatLocation(
            hostId: session.hostId,
            providerId: session.providerId,
            bridgeId: session.bridgeId,
            acpSessionId: session.acpSessionId,
          );
    // Match notification navigation. In particular, don't leave another
    // live composer for the same draft underneath a new route.
    if (session != null) router.go(buildTmuxAlertHomeLocation());
    unawaited(
      router.push<Object?>(location).then((_) {
        if (mounted && _destination == target) _clear();
      }),
    );
  }

  void _showReadFailure() {
    if (_allowed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Couldn’t open this share. Try one file up to 10 MB or text up to 64 KB.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final target = _destination;
    final unlocked = appLinkNavigationAllowed(ref.watch(authStateProvider));
    return IncomingShareScope(
      item: unlocked ? _item : null,
      destination: unlocked ? target : null,
      finish: () {
        if (!_allowed || target == null || _destination != target) return false;
        _clear();
        return true;
      },
      chooseAgain: () {
        if (!_allowed || _destination != target) return;
        setState(() => _destination = null);
        _schedule();
      },
      child: widget.child,
    );
  }
}

class _SharePicker extends ConsumerStatefulWidget {
  const _SharePicker({required this.item});

  final IncomingShare item;

  @override
  ConsumerState<_SharePicker> createState() => _SharePickerState();
}

class _SharePickerState extends ConsumerState<_SharePicker> {
  bool _chooseHost = false;

  @override
  Widget build(BuildContext context) {
    if (!appLinkNavigationAllowed(ref.watch(authStateProvider))) {
      return const SizedBox.shrink();
    }
    final item = widget.item;
    final upload = item.attachment != null;
    final hosts = _chooseHost ? ref.watch(allHostsProvider) : null;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(upload ? Icons.attach_file : Icons.short_text),
              title: Text(
                item.attachment?.name ?? item.text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: upload && item.text.isNotEmpty
                  ? Text(
                      item.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    )
                  : null,
              trailing: TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
            ),
            if (hosts == null) ...[
              Flexible(
                child: buildShareSessionPicker(
                  (key) => Navigator.pop(context, ShareDestination.agent(key)),
                ),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _chooseHost = true),
                icon: Icon(upload ? Icons.folder_outlined : Icons.terminal),
                label: Text(
                  upload ? 'Upload file with SFTP…' : 'Review in terminal…',
                ),
              ),
            ] else ...[
              Text(
                upload ? 'Choose a host and folder' : 'Choose a terminal host',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              Flexible(
                child: hosts.when(
                  loading: () => const CircularProgressIndicator(),
                  error: (_, _) => const Text('Couldn’t load hosts.'),
                  data: (list) => list.isEmpty
                      ? const Text('Add a host before sharing.')
                      : ListView(
                          shrinkWrap: true,
                          children: [
                            for (final host in list)
                              ListTile(
                                title: Text(host.label),
                                onTap: () => Navigator.pop(
                                  context,
                                  ShareDestination.host(
                                    host.id,
                                    upload: upload,
                                  ),
                                ),
                              ),
                          ],
                        ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _chooseHost = false),
                child: const Text('Back to agents'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
