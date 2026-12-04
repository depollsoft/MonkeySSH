import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_updates.dart';
import 'acp_chat_typography.dart';

/// A floating autocomplete list of ACP slash commands.
///
/// The picker is a pure function of [commands] and [highlightedIndex]; the
/// hosting composer owns keyboard navigation and updates the highlight, while
/// rows remain independently tappable for touch. It renders above the composer
/// field as its own floating surface (never a nested card) and bounds its own
/// height so a large, dynamically-reloaded command set stays scrollable.
class AcpSlashCommandPicker extends StatefulWidget {
  /// Creates a slash-command picker.
  const AcpSlashCommandPicker({
    required this.commands,
    required this.highlightedIndex,
    required this.onSelected,
    super.key,
    this.onHighlightChanged,
  });

  /// The ranked commands to display.
  final List<AcpAvailableCommand> commands;

  /// The index of the keyboard-highlighted command, or `-1` for none.
  final int highlightedIndex;

  /// Called when a command is chosen by touch or pointer.
  final ValueChanged<AcpAvailableCommand> onSelected;

  /// Called when a row is hovered, to sync the keyboard highlight.
  final ValueChanged<int>? onHighlightChanged;

  @override
  State<AcpSlashCommandPicker> createState() => _AcpSlashCommandPickerState();
}

class _AcpSlashCommandPickerState extends State<AcpSlashCommandPicker> {
  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _rowKeys = <int, GlobalKey>{};
  int _scrollGeneration = 0;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant AcpSlashCommandPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.highlightedIndex != oldWidget.highlightedIndex ||
        widget.commands.length != oldWidget.commands.length) {
      final movingUp =
          oldWidget.highlightedIndex >= 0 &&
          widget.highlightedIndex >= 0 &&
          widget.highlightedIndex < oldWidget.highlightedIndex;
      _scrollHighlightedIntoView(movingUp: movingUp);
    }
  }

  void _scrollHighlightedIntoView({
    required bool movingUp,
    int attempt = 0,
    int? generation,
  }) {
    final index = widget.highlightedIndex;
    final count = widget.commands.length;
    if (index < 0 || index >= count) return;
    final currentGen = generation ?? ++_scrollGeneration;
    final policy = movingUp
        ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
        : ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || currentGen != _scrollGeneration) return;
      final rowContext = _rowKeys[index]?.currentContext;
      if (rowContext != null) {
        unawaited(
          Scrollable.ensureVisible(rowContext, alignmentPolicy: policy),
        );
        return;
      }
      if (!_scrollController.hasClients || attempt >= 8) return;
      final position = _scrollController.position;
      final maxExtent = position.maxScrollExtent;
      if (maxExtent <= 0) return;
      double target;
      if (index == 0) {
        target = 0;
      } else if (index == count - 1) {
        target = maxExtent;
      } else if (attempt == 0) {
        final fraction = index / (count - 1);
        target = (fraction * maxExtent).clamp(0.0, maxExtent);
      } else {
        int? minMounted;
        int? maxMounted;
        for (final entry in _rowKeys.entries) {
          if (entry.value.currentContext != null) {
            minMounted = minMounted == null || entry.key < minMounted
                ? entry.key
                : minMounted;
            maxMounted = maxMounted == null || entry.key > maxMounted
                ? entry.key
                : maxMounted;
          }
        }
        final step = (position.viewportDimension * 0.85).clamp(48.0, 240.0);
        if (maxMounted != null && index > maxMounted) {
          target = (position.pixels + step).clamp(0.0, maxExtent);
        } else if (minMounted != null && index < minMounted) {
          target = (position.pixels - step).clamp(0.0, maxExtent);
        } else {
          final fraction = index / (count - 1);
          target = (fraction * maxExtent).clamp(0.0, maxExtent);
        }
      }
      final moved = (target - position.pixels).abs() > 0.5;
      if (moved) {
        _scrollController.jumpTo(target);
      } else if (attempt > 0) {
        return;
      }
      _scrollHighlightedIntoView(
        movingUp: movingUp,
        attempt: attempt + 1,
        generation: currentGen,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.commands.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    return Semantics(
      container: true,
      label: 'Slash command suggestions',
      child: Material(
        color: isDark ? scheme.surfaceContainerHighest : scheme.surface,
        elevation: isDark ? 0 : 4,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        clipBehavior: Clip.antiAlias,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                border: Border.all(color: scheme.outline),
              ),
              child: ListView.builder(
                controller: _scrollController,
                shrinkWrap: true,
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.manual,
                padding: const EdgeInsets.symmetric(
                  vertical: FluttyTheme.spacingXs,
                ),
                itemCount: widget.commands.length,
                itemBuilder: (context, index) {
                  final command = widget.commands[index];
                  final highlighted = index == widget.highlightedIndex;
                  final rowKey = _rowKeys.putIfAbsent(index, GlobalKey.new);
                  return _SlashCommandRow(
                    key: rowKey,
                    command: command,
                    highlighted: highlighted,
                    onTap: () => widget.onSelected(command),
                    onHover: () => widget.onHighlightChanged?.call(index),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SlashCommandRow extends StatelessWidget {
  const _SlashCommandRow({
    required this.command,
    required this.highlighted,
    required this.onTap,
    required this.onHover,
    super.key,
  });

  final AcpAvailableCommand command;
  final bool highlighted;
  final VoidCallback onTap;
  final VoidCallback onHover;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final hint = command.input?.hint;
    return Semantics(
      button: true,
      selected: highlighted,
      label: '/${command.name}',
      hint: command.description.isEmpty ? null : command.description,
      child: InkWell(
        onTap: onTap,
        onHover: (hovering) {
          if (hovering) {
            onHover();
          }
        },
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          color: highlighted ? scheme.primary.withValues(alpha: 0.14) : null,
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingMd,
            vertical: FluttyTheme.spacingSm,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '/${command.name}',
                            style: mono.copyWith(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                          if (hint != null && hint.isNotEmpty)
                            TextSpan(
                              text: ' $hint',
                              style: mono.copyWith(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (command.description.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(
                          top: FluttyTheme.spacingXs / 2,
                        ),
                        child: Text(
                          command.description,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
