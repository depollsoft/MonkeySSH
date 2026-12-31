import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/tmux_state.dart';
import '../../domain/models/window_linked_artifact.dart';
import '../../domain/services/monkeymux_window_layout.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import 'linked_artifact_icon.dart';
import 'terminal_overlay_focus.dart';

/// Context-menu actions available on a MonkeyMux window row.
enum MuxWindowContextAction {
  /// Open the linked artifacts sheet for this window without switching to it.
  linkedArtifacts,

  /// Pin an unpinned window to the top, or unpin a pinned window.
  togglePin,

  /// Enter inline Arrange mode (or open the navigator in Arrange mode).
  arrange,

  /// Promote a live terminal agent window in place to Native Chat.
  openInNativeChat,

  /// Demote a native ACP chat window in place to a resumed terminal CLI.
  dropToTerminal,

  /// Close the window (with standard close confirmation).
  close,
}

/// Returns the optional layout service implemented by [service], if any.
RemoteMultiplexerWindowLayoutService? resolveMuxWindowLayoutService(
  RemoteMultiplexerService service,
) {
  if (service is RemoteMultiplexerWindowLayoutService) {
    return service as RemoteMultiplexerWindowLayoutService;
  }
  return null;
}

/// Shows the per-window context menu anchored at [globalPosition] or the
/// center of [context]'s render box.
Future<MuxWindowContextAction?> showMuxWindowContextMenu({
  required BuildContext context,
  required bool isPinned,
  Offset? globalPosition,
  int linkedArtifactCount = 0,
  WindowLinkedArtifact? primaryLinkedArtifact,
  bool showPin = true,
  bool showArrange = true,
  bool showOpenInNativeChat = false,
  bool canOpenInNativeChat = false,
  String? openInNativeChatDisabledReason,
  bool showDropToTerminal = false,
  bool canDropToTerminal = false,
  String? dropToTerminalDisabledReason,
  bool showClose = true,
}) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  final box = context.findRenderObject() as RenderBox?;
  if (overlay == null || box == null) {
    return Future<MuxWindowContextAction?>.value();
  }
  final anchor =
      globalPosition ?? box.localToGlobal(box.size.center(Offset.zero));
  final position = RelativeRect.fromRect(
    Rect.fromLTWH(anchor.dx, anchor.dy, 1, 1),
    Offset.zero & overlay.size,
  );
  final theme = Theme.of(context);
  final colorScheme = theme.colorScheme;
  final mutedColor = colorScheme.onSurfaceVariant;
  final disabledColor = colorScheme.onSurface.withAlpha(110);
  final itemHeight = switch (theme.platform) {
    TargetPlatform.iOS || TargetPlatform.macOS => 44.0,
    _ => kMinInteractiveDimension,
  };
  final pinLabel = isPinned ? 'Unpin' : 'Pin to top';
  final hasArtifactAction = linkedArtifactCount > 0;
  final hasBridgeAction = showOpenInNativeChat || showDropToTerminal;
  final hasLayoutAction = showPin || showArrange;

  Widget buildBridgeItemContent({
    required IconData icon,
    required String label,
    required bool enabled,
    String? disabledReason,
  }) => Row(
    crossAxisAlignment: disabledReason != null && !enabled
        ? CrossAxisAlignment.start
        : CrossAxisAlignment.center,
    children: [
      Padding(
        padding: EdgeInsets.only(
          top: disabledReason != null && !enabled ? 2 : 0,
        ),
        child: Icon(
          icon,
          size: 16,
          color: enabled ? colorScheme.primary : disabledColor,
        ),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: enabled ? null : TextStyle(color: disabledColor),
            ),
            if (!enabled &&
                disabledReason != null &&
                disabledReason.trim().isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  disabledReason,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: mutedColor,
                    fontSize: 11,
                  ),
                ),
              ),
          ],
        ),
      ),
    ],
  );

  return showMenu<MuxWindowContextAction>(
    context: context,
    position: position,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    items: [
      if (hasArtifactAction)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-linked-artifacts'),
          value: MuxWindowContextAction.linkedArtifacts,
          height: itemHeight,
          child: Row(
            children: [
              LinkedArtifactIcon(
                artifact: primaryLinkedArtifact,
                genericLink: primaryLinkedArtifact == null,
                size: 16,
                color: mutedColor,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  'Linked artifacts ($linkedArtifactCount)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      if (hasArtifactAction && (hasBridgeAction || hasLayoutAction))
        const PopupMenuDivider(height: 8),
      if (showOpenInNativeChat)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-open-native-chat'),
          value: MuxWindowContextAction.openInNativeChat,
          enabled: canOpenInNativeChat,
          height: canOpenInNativeChat ? itemHeight : itemHeight + 28,
          child: buildBridgeItemContent(
            icon: Icons.chat_bubble_outline_rounded,
            label: 'Open in Native Chat',
            enabled: canOpenInNativeChat,
            disabledReason: openInNativeChatDisabledReason,
          ),
        ),
      if (showDropToTerminal)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-drop-to-terminal'),
          value: MuxWindowContextAction.dropToTerminal,
          enabled: canDropToTerminal,
          height: canDropToTerminal ? itemHeight : itemHeight + 28,
          child: buildBridgeItemContent(
            icon: Icons.terminal_rounded,
            label: 'Drop to Terminal',
            enabled: canDropToTerminal,
            disabledReason: dropToTerminalDisabledReason,
          ),
        ),
      if (hasBridgeAction && hasLayoutAction) const PopupMenuDivider(height: 8),
      if (showPin)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-pin'),
          value: MuxWindowContextAction.togglePin,
          height: itemHeight,
          child: Row(
            children: [
              Icon(
                isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                size: 16,
                color: mutedColor,
              ),
              const SizedBox(width: 10),
              Text(pinLabel),
            ],
          ),
        ),
      if (showArrange)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-arrange'),
          value: MuxWindowContextAction.arrange,
          height: itemHeight,
          child: Row(
            children: [
              Icon(Icons.swap_vert, size: 16, color: mutedColor),
              const SizedBox(width: 10),
              const Text('Arrange windows'),
            ],
          ),
        ),
      if (showClose &&
          (hasArtifactAction || hasBridgeAction || hasLayoutAction))
        const PopupMenuDivider(height: 8),
      if (showClose)
        PopupMenuItem<MuxWindowContextAction>(
          key: const ValueKey('mux-window-menu-close'),
          value: MuxWindowContextAction.close,
          height: itemHeight,
          child: Row(
            children: [
              Icon(Icons.close, size: 16, color: colorScheme.error),
              const SizedBox(width: 10),
              Text('Close window', style: TextStyle(color: colorScheme.error)),
            ],
          ),
        ),
    ],
  );
}

/// Hairline separator rendered between pinned and unpinned windows when both
/// groups are present.
Widget buildMuxPartitionDivider(ThemeData theme) => Padding(
  key: const ValueKey('mux-pinned-partition-divider'),
  padding: const EdgeInsets.symmetric(vertical: 4),
  child: Divider(
    height: 1,
    thickness: 0.5,
    indent: 12,
    endIndent: 12,
    color: theme.colorScheme.outlineVariant.withAlpha(160),
  ),
);

/// Keep the footer in layout when swapping actions for Arrange guidance.
/// The scroll extent (and the top of a shrink-wrapped sheet) stays fixed.
Widget buildMuxWindowFooter({
  required ThemeData theme,
  required List<TmuxWindow> windows,
  required bool arranging,
  required Widget child,
  double horizontalPadding = 16,
}) {
  final canDrag =
      windows.length > 2 ||
      (windows.length == 2 && windows.first.isPinned == windows.last.isPinned);
  return Stack(
    fit: StackFit.passthrough,
    children: [
      Visibility(
        visible: !arranging,
        maintainSize: true,
        maintainState: true,
        maintainAnimation: true,
        child: child,
      ),
      if (arranging)
        Positioned.fill(
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: horizontalPadding,
              vertical: 4,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                canDrag
                    ? 'Drag to reorder. Tap a pin to move between groups.'
                    : 'Tap a pin to move windows between pinned and other.',
                key: const ValueKey('mux-arrange-hint'),
                overflow: TextOverflow.ellipsis,
                maxLines: 2,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

/// Inline transient error notice for failed window pin or move operations.
Widget buildMuxLayoutErrorBanner(
  ThemeData theme,
  String message, {
  double horizontalPadding = 16,
}) => Padding(
  key: const ValueKey('mux-layout-error-banner'),
  padding: EdgeInsets.fromLTRB(horizontalPadding, 4, horizontalPadding, 4),
  child: Row(
    children: [
      Icon(Icons.error_outline, size: 14, color: theme.colorScheme.error),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          message,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      ),
    ],
  ),
);

/// Quiet header action toggling Arrange mode (`Arrange` at rest, `Done` active).
Widget buildMuxArrangeHeaderButton(
  ThemeData theme, {
  required bool arranging,
  required VoidCallback onPressed,
  Key? buttonKey,
  bool compact = false,
}) => TextButton(
  key: buttonKey,
  onPressed: onPressed,
  style: TextButton.styleFrom(
    foregroundColor: arranging
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurfaceVariant,
    visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
    padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
    minimumSize: Size(44, compact ? 36 : 40),
    tapTargetSize: MaterialTapTargetSize.padded,
  ),
  child: Text(
    arranging ? 'Done' : 'Arrange',
    style: theme.textTheme.labelMedium?.copyWith(
      color: arranging
          ? theme.colorScheme.onPrimaryContainer
          : theme.colorScheme.onSurfaceVariant,
      fontWeight: arranging ? FontWeight.w600 : FontWeight.w500,
    ),
  ),
);

/// Quiet, hairline-bordered drag proxy matching The Quiet Terminal aesthetic.
Widget buildMuxReorderProxyDecorator(
  Widget child,
  int index,
  Animation<double> animation,
  ThemeData theme,
) => AnimatedBuilder(
  animation: animation,
  builder: (context, proxyChild) {
    final t = Curves.easeOutCubic.transform(animation.value);
    return Material(
      elevation: 4 * t,
      borderRadius: BorderRadius.circular(8),
      color: theme.colorScheme.surfaceContainerHigh,
      shadowColor: theme.colorScheme.shadow.withAlpha(90),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: theme.colorScheme.outlineVariant.withAlpha(
              (180 * t).round(),
            ),
          ),
          borderRadius: BorderRadius.circular(8),
        ),
        child: proxyChild,
      ),
    );
  },
  child: child,
);

/// Tracks live drag identity across a partition so a concurrent remote close
/// during an in-flight drag cannot drop onto whichever row inherited an index.
class MuxPartitionReorderCoordinator {
  String? _draggingWindowId;
  bool? _draggingPinned;
  List<String>? _dragStartPartitionIds;

  /// Records the source ID and partition membership when a drag begins.
  void onReorderStart(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int index,
  }) {
    if (index < 0 || index >= partition.length) {
      reset();
      return;
    }
    _draggingWindowId = partition[index].id?.trim();
    _draggingPinned = isPinned;
    _dragStartPartitionIds = [
      for (final window in partition)
        if (window.id case final id? when id.trim().isNotEmpty) id.trim(),
    ];
    unawaited(HapticFeedback.selectionClick());
  }

  /// Clears live drag state when the drag ends or cancels.
  void reset() {
    _draggingWindowId = null;
    _draggingPinned = null;
    _dragStartPartitionIds = null;
  }

  /// Resolves a `SliverReorderableList` drop into a server-safe ID anchor.
  ///
  /// Cancels cleanly if the partition's ID sequence changed while the drag was
  /// in flight so stale Flutter indices can never move a different window or
  /// drop onto a shifted neighbor.
  ({
    bool shouldApply,
    bool anchorVanished,
    bool partitionChanged,
    String? windowId,
    String? beforeWindowId,
  })
  resolveDrop(
    List<TmuxWindow> currentPartition, {
    required bool isPinned,
    required int oldIndex,
    required int newIndex,
  }) {
    final startedId = _draggingWindowId;
    final startedPinned = _draggingPinned;
    final startIds = _dragStartPartitionIds;
    reset();

    if (startedId != null) {
      if (startedPinned != isPinned) {
        return (
          shouldApply: false,
          anchorVanished: false,
          partitionChanged: true,
          windowId: null,
          beforeWindowId: null,
        );
      }
      final currentIds = _idsOf(currentPartition);
      if (startIds != null && !listEquals(startIds, currentIds)) {
        final startOldIndex = startIds.indexOf(startedId);
        var anchorVanished = false;
        if (startOldIndex >= 0) {
          final remainingStartIds = [
            for (final id in startIds)
              if (id != startedId) id,
          ];
          if (newIndex >= 0 && newIndex < remainingStartIds.length) {
            final intendedAnchor = remainingStartIds[newIndex];
            anchorVanished = !currentIds.contains(intendedAnchor);
          }
        }
        return (
          shouldApply: false,
          anchorVanished: anchorVanished,
          partitionChanged: true,
          windowId: null,
          beforeWindowId: null,
        );
      }
    }

    if (oldIndex < 0 || oldIndex >= currentPartition.length) {
      return (
        shouldApply: false,
        anchorVanished: false,
        partitionChanged: false,
        windowId: null,
        beforeWindowId: null,
      );
    }
    final source = currentPartition[oldIndex];
    final sourceId = source.id?.trim();
    if (sourceId == null || sourceId.isEmpty) {
      return (
        shouldApply: false,
        anchorVanished: false,
        partitionChanged: false,
        windowId: null,
        beforeWindowId: null,
      );
    }
    if (startedId != null && startedId != sourceId) {
      return (
        shouldApply: false,
        anchorVanished: false,
        partitionChanged: true,
        windowId: null,
        beforeWindowId: null,
      );
    }

    final anchor = resolvePartitionMoveAnchor(
      currentPartition,
      oldIndex,
      newIndex,
    );
    if (anchor.isNoOp) {
      return (
        shouldApply: false,
        anchorVanished: false,
        partitionChanged: false,
        windowId: null,
        beforeWindowId: null,
      );
    }
    return (
      shouldApply: true,
      anchorVanished: false,
      partitionChanged: false,
      windowId: sourceId,
      beforeWindowId: anchor.beforeWindowId,
    );
  }

  static List<String> _idsOf(List<TmuxWindow> windows) => [
    for (final window in windows)
      if (window.id case final id? when id.trim().isNotEmpty) id.trim(),
  ];
}

/// Keys a server window's row by the window's identity, not its index.
///
/// MonkeyMux renumbers windows when one closes, and an update sent before the
/// renumber can arrive after it, so two windows can briefly share an index.
/// Sibling rows must never share a key: release builds skip Flutter's
/// duplicate-key check and orphan one of the rows in the list.
Key muxWindowRowKey(TmuxWindow window) =>
    ValueKey(('server-window', window.stableKey));

/// Eager rows for the expandable bar at rest. All rows stay available for
/// keyboard navigation when the viewport shrinks behind the keyboard.
/// Stable keys preserve focus across remote reorders.
List<Widget> buildMuxServerWindowColumnChildren({
  required ThemeData theme,
  required List<TmuxWindow> windows,
  required Widget Function(
    TmuxWindow window, {
    required int partitionPosition,
    required int partitionLength,
    required bool canMoveEarlier,
    required bool canMoveLater,
  })
  rowBuilder,
}) {
  if (windows.isEmpty) {
    return const <Widget>[];
  }
  final partitions = partitionMuxWindows(windows);
  final pinned = partitions.pinned;
  final unpinned = partitions.unpinned;

  Widget buildRow(List<TmuxWindow> partition, int index) => rowBuilder(
    partition[index],
    partitionPosition: index + 1,
    partitionLength: partition.length,
    canMoveEarlier: index > 0,
    canMoveLater: index < partition.length - 1,
  );

  return <Widget>[
    for (var index = 0; index < pinned.length; index += 1)
      buildRow(pinned, index),
    if (pinned.isNotEmpty && unpinned.isNotEmpty)
      buildMuxPartitionDivider(theme),
    for (var index = 0; index < unpinned.length; index += 1)
      buildRow(unpinned, index),
  ];
}

/// Builds the server-window slivers for a single bounded `CustomScrollView`,
/// handling both calm resting display and per-partition Arrange mode.
///
/// Rows returned by [rowBuilder] must be keyed with [muxWindowRowKey] so
/// remote reorders preserve existing row elements and keyboard focus.
List<Widget> buildMuxServerWindowSlivers({
  required ThemeData theme,
  required List<TmuxWindow> windows,
  required bool arranging,
  required Widget Function(
    TmuxWindow window, {
    required int? reorderIndex,
    required int partitionPosition,
    required int partitionLength,
    required bool canMoveEarlier,
    required bool canMoveLater,
  })
  rowBuilder,
  required void Function(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int index,
  })
  onReorderStart,
  required void Function(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int oldIndex,
    required int newIndex,
  })
  onReorder,
}) {
  if (windows.isEmpty) {
    return const <Widget>[];
  }
  final partitions = partitionMuxWindows(windows);
  final pinned = partitions.pinned;
  final unpinned = partitions.unpinned;

  Widget buildRow(
    List<TmuxWindow> partition,
    int index, {
    required bool draggable,
  }) {
    final window = partition[index];
    return rowBuilder(
      window,
      reorderIndex: draggable ? index : null,
      partitionPosition: index + 1,
      partitionLength: partition.length,
      canMoveEarlier: index > 0,
      canMoveLater: index < partition.length - 1,
    );
  }

  ChildIndexGetter findPartitionChildIndex(List<TmuxWindow> partition) {
    final indexByKey = <Key, int>{
      for (var i = 0; i < partition.length; i += 1)
        muxWindowRowKey(partition[i]): i,
    };
    return (Key key) => indexByKey[key];
  }

  if (!arranging) {
    return <Widget>[
      if (pinned.isNotEmpty)
        SliverList.builder(
          key: const ValueKey('mux-pinned-window-list'),
          itemCount: pinned.length,
          findChildIndexCallback: findPartitionChildIndex(pinned),
          itemBuilder: (context, index) =>
              buildRow(pinned, index, draggable: false),
        ),
      if (pinned.isNotEmpty && unpinned.isNotEmpty)
        SliverToBoxAdapter(child: buildMuxPartitionDivider(theme)),
      if (unpinned.isNotEmpty)
        SliverList.builder(
          key: const ValueKey('mux-unpinned-window-list'),
          itemCount: unpinned.length,
          findChildIndexCallback: findPartitionChildIndex(unpinned),
          itemBuilder: (context, index) =>
              buildRow(unpinned, index, draggable: false),
        ),
    ];
  }

  Widget buildPartitionSliver(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required Key listKey,
  }) {
    if (partition.length < 2) {
      return SliverToBoxAdapter(
        child: buildRow(partition, 0, draggable: false),
      );
    }
    return SliverReorderableList(
      key: listKey,
      itemCount: partition.length,
      onReorderStart: (index) =>
          onReorderStart(partition, isPinned: isPinned, index: index),
      // Do not reset drag state in onReorderEnd: Flutter invokes onReorderEnd
      // on pointer release before onReorderItem runs after the drop animation.
      onReorderItem: (oldIndex, newIndex) => onReorder(
        partition,
        isPinned: isPinned,
        oldIndex: oldIndex,
        newIndex: newIndex,
      ),
      proxyDecorator: (child, index, animation) =>
          buildMuxReorderProxyDecorator(child, index, animation, theme),
      itemBuilder: (context, index) =>
          buildRow(partition, index, draggable: true),
    );
  }

  return <Widget>[
    if (pinned.isNotEmpty)
      buildPartitionSliver(
        pinned,
        isPinned: true,
        listKey: const ValueKey('mux-pinned-reorder-list'),
      ),
    if (pinned.isNotEmpty && unpinned.isNotEmpty)
      SliverToBoxAdapter(child: buildMuxPartitionDivider(theme)),
    if (unpinned.isNotEmpty)
      buildPartitionSliver(
        unpinned,
        isPinned: false,
        listKey: const ValueKey('mux-unpinned-reorder-list'),
      ),
  ];
}
