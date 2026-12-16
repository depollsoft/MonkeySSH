import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/monetization.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/ssh_service.dart';
import 'acp_launch_routes.dart';
import 'connection_attempt_logic.dart';

/// Runs a host connection while showing a live progress dialog.
Future<SshConnectionResult> connectToHostWithProgressDialog(
  BuildContext context,
  WidgetRef ref,
  Host host, {
  bool forceNew = true,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
  final monetizationState =
      ref.read(monetizationStateProvider).asData?.value ??
      ref.read(monetizationServiceProvider).currentState;
  final useHostThemeOverrides = monetizationState.allowsFeature(
    MonetizationFeature.hostSpecificThemes,
  );
  final register = AcpLaunchScope.maybeOf(context);
  final token = register == null ? null : SshConnectionCancellationToken();
  Object? owner;
  bool ownsProgress() =>
      identical(owner, sessionsNotifier.connectionProgressOwner(host.id));

  // The host-level status moves to a newer connection. Keep this dialog's
  // own last status so a later failure cannot turn its Cancel into Close.
  ConnectionAttemptStatus? lastStatus;
  ConnectionAttemptStatus? progress() {
    if (ownsProgress()) {
      lastStatus = sessionsNotifier.getConnectionAttempt(host.id);
    }
    return lastStatus;
  }

  final dialog = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierDismissible: false,
    builder: (_) =>
        _ConnectionAttemptDialog(host: host, token: token, progress: progress),
  );

  if (register?.call(dialog, onRevoke: token?.cancel) == false) {
    return const SshConnectionResult.userCancelled();
  }
  final dialogFuture = navigator.push(dialog);
  var pendingConnection = true;
  if (token != null) {
    unawaited(
      dialogFuture.then((_) {
        if (pendingConnection) token.cancel();
      }),
    );
  }

  late final SshConnectionResult result;
  try {
    // Do not create a host-wide hold for a rejected share prompt or a
    // reused connection. The connection attempt owns its normal cleanup.
    final Future<SshConnectionResult> pending;
    if (token != null) {
      sessionsNotifier.holdAutomaticForwardingUntilStarted(host.id);
      pending = sessionsNotifier.connectWithCancellation(
        host.id,
        cancellationToken: token,
        forceNew: forceNew,
        useHostThemeOverrides: useHostThemeOverrides,
      );
    } else {
      pending = sessionsNotifier.connect(
        host.id,
        forceNew: forceNew,
        useHostThemeOverrides: useHostThemeOverrides,
      );
    }
    owner = sessionsNotifier.connectionProgressOwner(host.id);
    result = await pending;
  } catch (error, stackTrace) {
    if (token != null && (token.isCancelled || !dialog.isActive)) {
      return const SshConnectionResult.userCancelled();
    }
    // Everything caught here comes from connect, so raw transport failures
    // are expected even when their stack has no SSH frame.
    final expectedFailure = isExpectedConnectionAttemptFailure(
      error,
      stackTrace,
    );
    if (!expectedFailure) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'connection_attempt_dialog',
          context: ErrorDescription('while connecting to host ${host.id}'),
        ),
      );
    }
    if (error is SshConnectionCancelledException ||
        (expectedFailure && (progress()?.cancelRequested ?? false))) {
      result = const SshConnectionResult.userCancelled();
    } else {
      const message =
          'Connection failed. Check the host settings and try again.';
      if (ownsProgress()) {
        sessionsNotifier.reportConnectionAttemptError(host.id, message);
      }
      result = const SshConnectionResult(success: false, error: message);
    }
  } finally {
    pendingConnection = false;
  }

  final closesDialog =
      !ownsProgress() ||
      result.cancelled ||
      (result.success && result.connectionId != null);
  // The route can be revoked on lock or expiry while SSH is connecting.
  // Never dismiss a later picker or clear its new connection attempt.
  if (token != null && (token.isCancelled || !dialog.isActive)) {
    return const SshConnectionResult.userCancelled();
  }
  if (closesDialog && navigator.mounted && dialog.isActive) {
    if (dialog.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(dialog);
    }
  }

  await dialogFuture;
  if (ownsProgress()) sessionsNotifier.clearConnectionAttempt(host.id);
  return result;
}

class _ConnectionAttemptDialog extends ConsumerWidget {
  const _ConnectionAttemptDialog({
    required this.host,
    required this.progress,
    this.token,
  });

  final Host host;
  final ConnectionAttemptStatus? Function() progress;
  final SshConnectionCancellationToken? token;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(activeSessionsProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
    final attempt = progress();
    final connectionState = attempt?.state ?? SshConnectionState.connecting;
    final logLines = attempt?.logLines ?? const ['Preparing connection…'];
    final statusMessage = attempt?.latestMessage ?? 'Preparing connection…';
    final canClose = connectionState == SshConnectionState.error;
    final wasCancelled = attempt?.cancelled ?? false;
    final isCancelling = attempt?.isCancelling ?? false;
    final canCancel = !canClose && !isCancelling;
    void cancel() {
      if (token != null) {
        token!.cancel();
        if (ModalRoute.isCurrentOf(context) == true) {
          Navigator.of(context).pop();
        }
      } else {
        sessionsNotifier.cancelConnectionAttempt(host.id);
      }
    }

    final title = switch (true) {
      _ when wasCancelled => 'Connection cancelled',
      _ when isCancelling => 'Cancelling connection',
      _ when canClose => 'Connection failed',
      _ => 'Connecting to ${host.label}',
    };

    return PopScope(
      canPop: canClose,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !canCancel) {
          return;
        }
        cancel();
      },
      child: AlertDialog(
        title: Text(title),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${host.username}@${host.hostname}:${host.port}',
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 11,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _ConnectionAttemptIcon(
                    state: connectionState,
                    cancelled: wasCancelled,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      statusMessage,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: colorScheme.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Connection log',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    for (final line in logLines)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          line,
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 10,
                            color: colorScheme.onSurface,
                            height: 1.3,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (canClose)
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            )
          else
            TextButton(
              onPressed: canCancel ? cancel : null,
              child: Text(isCancelling ? 'Cancelling…' : 'Cancel'),
            ),
        ],
      ),
    );
  }
}

class _ConnectionAttemptIcon extends StatelessWidget {
  const _ConnectionAttemptIcon({required this.state, this.cancelled = false});

  final SshConnectionState state;
  final bool cancelled;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    if (cancelled) {
      return Icon(Icons.cancel_outlined, color: colorScheme.onSurfaceVariant);
    }
    return switch (state) {
      SshConnectionState.connected => Icon(
        Icons.check_circle,
        color: colorScheme.primary,
      ),
      SshConnectionState.error => Icon(
        Icons.error_outline,
        color: colorScheme.error,
      ),
      SshConnectionState.authenticating => SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(
          strokeWidth: 2.5,
          color: colorScheme.primary,
        ),
      ),
      _ => SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(
          strokeWidth: 2.5,
          color: colorScheme.primary,
        ),
      ),
    };
  }
}
