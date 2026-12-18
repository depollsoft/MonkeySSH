import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../domain/services/auth_service.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/ssh_service.dart';
import '../presentation/controllers/acp_open_chats.dart';
import '../presentation/models/incoming_share.dart';
import '../presentation/widgets/incoming_share.dart';
import '../presentation/widgets/incoming_share_picker.dart';
import 'app_link_navigation.dart';
import 'auth_lifecycle_controller.dart';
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
  String? _shareId;
  SshConnectionCancellationToken? _connecting;
  ModalBottomSheetRoute<ShareDestination>? _picker;
  DialogRoute<bool>? _review;
  ModalRoute<Object?>? _owner;
  // Only the operation authorized for this item may acknowledge a write.
  // A lock revokes the UI while the already authorized upload may still finish.
  Object? _upload;
  GoRouter? _setupRouter;
  bool _returnedFromSetup = false;
  final _sessionSheets = <ModalRoute<Object?>, VoidCallback?>{};
  bool _busy = false;
  bool _requested = false;
  Timer? _expiry;
  DateTime? _deadline;

  // The OS can suspend Dart while the share ages. Recheck on resume and
  // immediately before authorization, even if the timer has not run yet.
  bool get _expired {
    final deadline = _deadline;
    return deadline != null &&
        !ref.read(dateTimeNowProvider)().isBefore(deadline);
  }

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
        _releaseDestination();
        _dismissPicker();
      }
      _schedule();
    });
    _schedule();
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _connecting?.cancel();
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
    _dismissLaunchPrompts();
    _removeRoute(picker);
  }

  void _trackPrompt(ModalRoute<Object?> route, VoidCallback? onRevoke) {
    _sessionSheets[route] = onRevoke;
    unawaited(
      route.completed.then((_) {
        _sessionSheets.remove(route);
      }),
    );
  }

  void _dismissLaunchPrompts() {
    for (final sheet in _sessionSheets.entries.toList().reversed) {
      sheet.value?.call();
      _removeRoute(sheet.key);
    }
    _sessionSheets.clear();
  }

  void _releaseDestination() {
    _connecting?.cancel();
    _connecting = null;
    if (_destination != null) _dismissLaunchPrompts();
    _destination = null;
    _shareId = null;
    _owner = null;
    final review = _review;
    _review = null;
    if (review != null) _removeRoute(review);
  }

  void _removeRoute(ModalRoute<Object?> route) {
    // Auth changes can rebuild the navigator in this frame. Remove only
    // our route if it survived, even if another dialog is now above it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = route.navigator;
      if (navigator != null && navigator.mounted && route.isActive) {
        navigator.removeRoute(route);
      }
    });
  }

  void _clear() {
    _expiry?.cancel();
    _deadline = null;
    _upload = null;
    _returnedFromSetup = false;
    _dismissPicker();
    setState(() {
      _item = null;
      _releaseDestination();
    });
    _schedule();
  }

  Future<void> _addHost() async {
    if (!_allowed || _expired || _setupRouter != null) return;
    final router = ref.read(routerProvider);
    _setupRouter = router;
    try {
      await router.pushNamed<void>(Routes.hostAdd);
    } finally {
      if (mounted && _setupRouter == router) {
        _returnedFromSetup = _item != null;
        _setupRouter = null;
        _schedule();
      }
    }
  }

  Future<void> _check() async {
    if (mounted && _expired) {
      _clear();
      return;
    }
    if (!_allowed) return;
    if (_setupRouter != null) {
      // Usually lock replaces the protected router. If a navigator kept
      // the editor, wait for that editor to finish before showing a picker.
      if (_setupRouter == ref.read(routerProvider) &&
          _setupRouter!.routerDelegate.currentConfiguration.matches.any(
            (match) =>
                match.route is GoRoute &&
                (match.route as GoRoute).name == Routes.hostAdd,
          )) {
        return;
      }
      _setupRouter = null;
    }
    if (_busy ||
        _upload != null ||
        _picker != null ||
        _destination != null ||
        !_requested) {
      return;
    }
    _busy = true;
    _requested = false;
    try {
      if (_item == null) {
        final now = ref.read(dateTimeNowProvider);
        final requestedAt = now();
        final payload = await _channel.invokeMapMethod<Object?, Object?>(
          'take',
        );
        if (!mounted || payload == null) return;
        const limit = Duration(hours: 1);
        final remaining = payload['remainingMs'] ?? limit.inMilliseconds;
        if (remaining is! int ||
            remaining <= 0 ||
            remaining > limit.inMilliseconds) {
          throw const FormatException('Invalid share lifetime');
        }
        // Native reports a duration. Anchor it conservatively at the request
        // so suspension before Dart handles the reply cannot extend it.
        final receivedAt = now();
        final start = requestedAt.isBefore(receivedAt)
            ? requestedAt
            : receivedAt;
        final deadline = start.add(Duration(milliseconds: remaining));
        if (!receivedAt.isBefore(deadline)) {
          _requested = true;
          return;
        }
        _item = IncomingShare.decode(payload);
        _deadline = deadline;
        _expiry = Timer(deadline.difference(receivedAt), _clear);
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
    final expiresAt = _deadline!;
    late final ModalBottomSheetRoute<ShareDestination> picker;
    picker = ModalBottomSheetRoute<ShareDestination>(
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
      builder: (_) => IncomingSharePicker(
        item: item,
        expiresAt: expiresAt,
        onAddHost: _addHost,
        isCurrent: () => _allowed && !_expired && _picker == picker,
        onSessionSheet: (route, {onRevoke}) {
          if (!_allowed || _expired || _picker != picker) return false;
          _trackPrompt(route, onRevoke);
          return true;
        },
      ),
    );
    _picker = picker;
    final target = await navigator.push(picker);
    if (!mounted || _picker != picker) return;
    _picker = null;
    _sessionSheets.clear();
    if (!_allowed || _item != item || _expired) return;
    if (target == null) {
      _clear();
      return;
    }
    // The host editor confirms Save on the shared messenger. Don't carry
    // that snackbar over the next page's Send or Upload action.
    if (_returnedFromSetup) {
      _returnedFromSetup = false;
      ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    }
    final id = const Uuid().v4();
    setState(() {
      _destination = target;
      _shareId = id;
    });
    final session = target.session;
    if (session != null && ref.read(acpOpenChatsProvider).contains(session)) {
      return;
    }
    if (target.upload) {
      // A visible Files browser or split directory for the chosen host
      // can own the upload in place. Let it register before opening Files.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _destination != target || _owner != null) return;
      if (!_allowed || _expired) {
        setState(_releaseDestination);
        _schedule();
        return;
      }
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
    // Preserve the current page (including any unsaved editor) underneath.
    // A chat already on screen was handled above without duplicating it.
    unawaited(
      router.push<Object?>(location, extra: {incomingShareLaunch: id}).then((
        _,
      ) {
        if (mounted && _destination == target) _leaveDestination();
      }),
    );
  }

  void _leaveDestination() {
    if (_upload == null) {
      _clear();
    } else {
      setState(_releaseDestination);
    }
  }

  Future<bool> _uploadFile(
    ShareDestination? target,
    Future<void> Function() write,
  ) async {
    if (!_allowed ||
        _expired ||
        _upload != null ||
        target == null ||
        _destination != target ||
        !target.upload) {
      return false;
    }
    final attempt = Object();
    _upload = attempt;
    try {
      await write();
    } on Object {
      if (mounted && _upload == attempt) {
        _upload = null;
        // Keep the item available for retry after an error, even if auth
        // replaced the original folder browser while the request was running.
        if (_destination == null) _schedule();
      }
      rethrow;
    }
    if (!mounted || _upload != attempt) return false;
    // A still-authorized browser can refresh on resume. Clearing the item
    // must not wait for foreground UI, nor acknowledge another attempt.
    final sameBrowser =
        _destination == target &&
        !_expired &&
        appLinkNavigationAllowed(ref.read(authStateProvider));
    _clear();
    return sameBrowser;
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
    bool current() =>
        _allowed && !_expired && target != null && _destination == target;
    return IncomingShareScope(
      item: unlocked ? _item : null,
      destination: unlocked ? target : null,
      shareId: unlocked ? _shareId : null,
      isCurrent: current,
      connect:
          ({
            required cancellationToken,
            required forceNew,
            required useHostThemeOverrides,
          }) async {
            if (!current() || target == null || _connecting != null) {
              return const SshConnectionResult.userCancelled();
            }
            final sessions = ref.read(activeSessionsProvider.notifier);
            final token = _connecting = cancellationToken;
            try {
              final result = await sessions.connect(
                target.hostId,
                cancellationToken: token,
                forceNew: forceNew,
                useHostThemeOverrides: useHostThemeOverrides,
              );
              return token.isCancelled
                  ? const SshConnectionResult.userCancelled()
                  : result;
            } finally {
              if (identical(token, _connecting)) _connecting = null;
            }
          },
      upload: (write) => _uploadFile(target, write),
      onAgentExit: () {
        // An embedded chat may be replaced without the terminal page
        // popping. Give a reparented composer a frame to register first.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              target == null ||
              target != _destination ||
              target.session == null ||
              ref.read(acpOpenChatsProvider).contains(target.session!)) {
            return;
          }
          if (_owner?.isActive == false) {
            _leaveDestination();
          } else {
            setState(_releaseDestination);
            _schedule();
          }
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      },
      onVisible: (route) {
        if (_owner != null || target == null || _destination != target) return;
        _owner = route;
        // TransitionRoute.completed also runs on replacement (router.go),
        // where a push result or an embedded chat's PopScope may never run.
        unawaited(
          route.completed.then((_) {
            if (mounted && _owner == route && _destination == target) {
              _leaveDestination();
            }
          }),
        );
      },
      reconnect: target?.session == null
          ? null
          : (
              isCurrent: current,
              register: (route, {onRevoke}) {
                if (!current()) return false;
                _trackPrompt(route, onRevoke);
                return true;
              },
            ),
      onReconnect: (from, to) {
        final next = target?.reconnected(from, to);
        if (!current() || next == null) return;
        setState(() {
          _owner = null;
          _destination = next;
        });
      },
      onReview: (dialog) async {
        if (!current() || _review != null) return false;
        _review = dialog;
        final result = await appNavigatorKey.currentState!.push(dialog);
        if (!mounted || _review != dialog) return false;
        _review = null;
        return current() && result == true;
      },
      finish: () {
        if (!current() || _upload != null) return false;
        _clear();
        return true;
      },
      chooseAgain: () {
        if (!current() || _upload != null) return;
        setState(_releaseDestination);
        _schedule();
      },
      child: widget.child,
    );
  }
}
