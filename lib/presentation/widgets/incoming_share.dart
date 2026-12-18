import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/ssh_service.dart';
import '../models/incoming_share.dart';
import 'acp_floating_surface.dart';
import 'acp_launch_routes.dart';

/// Starts only the connection needed to reach the selected destination.
typedef ShareConnect = Future<SshConnectionResult> Function({
  required SshConnectionCancellationToken cancellationToken,
  required bool forceNew,
  required bool useHostThemeOverrides,
});

/// One pending, in-memory handoff above the app navigator.
class IncomingShareScope extends InheritedWidget {
  /// Creates a handoff. [finish] validates that it is still current.
  const IncomingShareScope({
    required this.item,
    required this.destination,
    required this.finish,
    required this.chooseAgain,
    required super.child,
    this.isCurrent,
    this.onReview,
    this.connect,
    this.shareId,
    this.onVisible,
    this.onReconnect,
    this.reconnect,
    this.onAgentExit,
    this.upload,
    super.key,
  });

  /// The item awaiting confirmation.
  final IncomingShare? item;

  /// The user's target.
  final ShareDestination? destination;

  /// Discards the pending item, returning false if it expired or was revoked.
  final bool Function() finish;

  /// Reopens the picker without applying anything.
  final VoidCallback chooseAgain;

  /// Runs one authorized write and consumes the item only on success.
  /// Returns whether the original browser may refresh when foregrounded.
  final Future<bool> Function(Future<void> Function() write)? upload;

  /// Releases a share when an embedded conversation is replaced in place.
  final VoidCallback? onAgentExit;

  /// Rechecks the foreground, authorization and destination after async work.
  final bool Function()? isCurrent;

  /// Registers a confirmation so the bridge can revoke it on lock or expiry.
  final Future<bool?> Function(DialogRoute<bool> dialog)? onReview;

  /// Binds the handoff to the page even when a window swap removes this bar.
  final ValueChanged<ModalRoute<Object?>>? onVisible;

  /// Revocable prompts for an initial chat reconnect.
  final ShareReconnect? reconnect;

  /// Follows the selected chat when its reconnect creates a new bridge.
  final void Function(AcpSessionKey from, AcpSessionKey to)? onReconnect;

  /// Presents a share review only while the initiating route is current.
  Future<bool?> confirm(
    BuildContext context,
    WidgetBuilder builder, {
    bool? requestFocus,
  }) async {
    if (isCurrent?.call() == false ||
        ModalRoute.isCurrentOf(context) == false) {
      return false;
    }
    final dialog = DialogRoute<bool>(
      context: context,
      requestFocus: requestFocus,
      builder: (context) => isCurrent?.call() == false
          ? const SizedBox.shrink()
          : builder(context),
    );
    return onReview?.call(dialog) ??
        Navigator.of(context, rootNavigator: true).push(dialog);
  }

  /// Opaque route identifier for this choice only.
  final String? shareId;

  /// Connection starter for initial navigation. Capture it before the page
  /// starts asynchronous setup so an expired share cannot start fresh SSH.
  final ShareConnect? connect;

  /// Reads the matching handoff, including during initState.
  static IncomingShareScope? forHost(
    BuildContext context,
    int hostId, {
    required bool upload,
    required String? shareId,
  }) {
    final scope = context.getInheritedWidgetOfExactType<IncomingShareScope>();
    if (shareId == null || scope?.shareId != shareId) return null;
    final target = scope?.destination;
    return target != null && target.hostId == hostId && target.upload == upload
        ? scope
        : null;
  }

  /// Watches the handoff, if present.
  static IncomingShareScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<IncomingShareScope>();

  @override
  bool updateShouldNotify(IncomingShareScope oldWidget) =>
      oldWidget.destination != destination ||
      oldWidget.item != item ||
      oldWidget.shareId != shareId;
}

// Display invisible characters literally, including bidi overrides and
// isolates. Preserve the actual payload and remote path for delivery.
final _hiddenShareCharacters = RegExp(
  r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}\u00a0\u1680\u2000-\u200a\u202f\u205f\u3000]',
  unicode: true,
);

/// A literal review label that cannot reorder characters with bidi controls.
/// Escape backslashes as well so literal escape notation stays distinct.
String shareReviewLiteral(String value) {
  if (!value.contains(r'\') && !_hiddenShareCharacters.hasMatch(value)) {
    return value;
  }
  return value.replaceAll(r'\', r'\\').replaceAllMapped(
    _hiddenShareCharacters,
    (match) {
      final character = match[0]!;
      return switch (character) {
        '\t' => r'\t',
        '\r' => r'\r',
        '\n' => r'\n',
        _ => '\\u{${character.runes.single.toRadixString(16).toUpperCase()}}',
      };
    },
  );
}

/// A literal SSH endpoint that can wrap at the username and port boundaries.
class ShareEndpoint extends StatelessWidget {
  /// Omit [portNumber] when the standard port is implicit.
  const ShareEndpoint({
    required this.username,
    required this.hostname,
    this.portNumber,
    this.style,
    super.key,
  });

  /// Match the containing row’s foreground and font size.
  final TextStyle? style;

  /// SSH login name.
  final String username;

  /// Literal address, including any dots.
  final String hostname;

  /// Explicit port in a connection review.
  final int? portNumber;

  @override
  Widget build(BuildContext context) {
    final user = '$username@';
    final address =
        hostname.contains(':') &&
            !(hostname.startsWith('[') && hostname.endsWith(']'))
        ? '[$hostname]'
        : hostname;
    final port = portNumber == null ? '' : ':$portNumber';
    // Keep the address in protocol order even in a right-to-left sheet.
    // Wrap prefers the field boundaries, while Text can still wrap a long field.
    return Semantics(
      label: '$user$address$port',
      textDirection: TextDirection.ltr,
      excludeSemantics: true,
      child: DefaultTextStyle(
        style:
            style ??
            FluttyTheme.monoStyle.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
        child: Wrap(
          textDirection: TextDirection.ltr,
          alignment: Directionality.of(context) == TextDirection.rtl
              ? WrapAlignment.end
              : WrapAlignment.start,
          children: [
            Text(user, textDirection: TextDirection.ltr),
            Text(address, textDirection: TextDirection.ltr),
            if (port.isNotEmpty) Text(port, textDirection: TextDirection.ltr),
          ],
        ),
      ),
    );
  }
}

/// A compact, cancellable review step at the actual destination.
class IncomingShareBar extends StatelessWidget {
  /// Creates a pending share bar.
  const IncomingShareBar({
    required this.share,
    required this.label,
    required this.onPressed,
    this.message,
    this.feedback,
    this.inDock = false,
    this.ownerRoute,
    super.key,
  });

  /// The chat dock supplies its own surface and safe area.
  final bool inDock;

  /// When the directory is beside a document, the browser owns the share.
  final ModalRoute<Object?>? ownerRoute;

  /// Active handoff.
  final IncomingShareScope share;

  /// User action, such as adding to the draft or reviewing a paste.
  final String label;

  /// A reason the user cannot proceed yet.
  final String? message;

  /// Retry feedback that leaves the item and action visible.
  final String? feedback;

  /// Confirms the chosen action.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    if (route != null && route.isCurrent) {
      share.onVisible?.call(ownerRoute ?? route);
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final host = share.destination?.hostLabel;
    final item = share.item!;
    final literal = item.attachment != null || item.linkHost != null;
    final detail = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (host != null)
          Text(
            host,
            style: FluttyTheme.itemTitle(
              theme,
              selected: true,
              background: colors.surfaceContainerHighest,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        Text(
          message ?? item.summary,
          style:
              (message == null && literal
                      ? FluttyTheme.monoStyle
                      : theme.textTheme.bodyMedium)
                  ?.copyWith(
                    color: host == null
                        ? colors.onSurface
                        : colors.onSurfaceVariant,
                  ),
          maxLines: message == null ? 2 : 4,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
    const changeLabel = 'Change destination';
    const changeIcon = Icon(Icons.swap_horiz, size: 20);
    final change = IconButton(
      tooltip: changeLabel,
      icon: changeIcon,
      onPressed: share.chooseAgain,
    );
    final discard = IconButton(
      tooltip: 'Discard share',
      icon: const Icon(Icons.close, size: 20),
      onPressed: share.finish,
    );
    // The composer's Send remains the primary action in chat.
    final offerChange = inDock && message != null && onPressed == null;
    final Widget action;
    if (offerChange) {
      action = TextButton.icon(
        onPressed: share.chooseAgain,
        icon: changeIcon,
        label: const Text(changeLabel),
      );
    } else if (inDock) {
      action = TextButton(onPressed: onPressed, child: Text(label));
    } else {
      action = FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 44),
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingMd,
            vertical: 10,
          ),
        ),
        onPressed: onPressed,
        child: Text(label),
      );
    }
    final controls = Padding(
      padding: const EdgeInsets.all(FluttyTheme.spacingXs),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stacked =
              constraints.maxWidth < 348 ||
              MediaQuery.textScalerOf(context).scale(14) > 18 ||
              message != null;
          if (!stacked) {
            return Row(
              children: [
                change,
                Expanded(child: detail),
                const SizedBox(width: FluttyTheme.spacingSm),
                action,
                discard,
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (offerChange) const SizedBox(width: 12) else change,
                  Expanded(child: detail),
                  discard,
                ],
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: FluttyTheme.spacingSm,
                  vertical: FluttyTheme.spacingXs,
                ),
                child: action,
              ),
            ],
          );
        },
      ),
    );
    if (inDock) {
      return TextFieldTapRegion(
        child: AcpFloatingSurface(
          surfaceKey: const ValueKey('acp-share-surface'),
          child: controls,
        ),
      );
    }
    return Material(
      color: colors.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
        child: SafeArea(
          top: false,
          bottom: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (feedback case final text?)
                    Semantics(
                      liveRegion: true,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          FluttyTheme.spacingMd,
                          FluttyTheme.spacingSm,
                          FluttyTheme.spacingMd,
                          0,
                        ),
                        child: Text(
                          text,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurface,
                          ),
                        ),
                      ),
                    ),
                  controls,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
