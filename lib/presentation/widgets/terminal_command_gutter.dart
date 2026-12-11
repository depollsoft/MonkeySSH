import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../domain/services/terminal_command_mark_tracker.dart';

/// Subtle left-edge gutter overlay aligned with OSC 133/633 command blocks in
/// the terminal viewport.
///
/// Uses [AnimatedBuilder] on [scrollController] so bars track scrollback
/// smoothly without rebuilding the surrounding terminal screen. Empty regions
/// ignore pointer events so terminal gestures and selection pass through
/// untouched.
class TerminalCommandGutterOverlay extends StatelessWidget {
  /// Creates a command-block gutter overlay.
  const TerminalCommandGutterOverlay({
    required this.blocks,
    required this.scrollController,
    required this.lineHeightResolver,
    required this.onSelectBlock,
    this.topPadding = 0,
    super.key,
  });

  /// Attached OSC 133/633 command blocks for the active main buffer.
  final List<TerminalCommandBlock> blocks;

  /// Terminal scroll controller used to map absolute rows into viewport Y.
  final ScrollController scrollController;

  /// Resolves the current terminal line height in logical pixels, or `null`
  /// before the terminal has laid out.
  final double? Function() lineHeightResolver;

  /// Invoked when the user taps a command block's gutter bar.
  final ValueChanged<TerminalCommandBlock> onSelectBlock;

  /// Top padding of the terminal viewport.
  final double topPadding;

  @override
  Widget build(BuildContext context) {
    if (blocks.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportHeight = constraints.maxHeight;
        if (!viewportHeight.isFinite || viewportHeight <= 0) {
          return const SizedBox.shrink();
        }
        return AnimatedBuilder(
          animation: scrollController,
          builder: (context, _) {
            final lineHeight = lineHeightResolver();
            if (lineHeight == null || !lineHeight.isFinite || lineHeight <= 0) {
              return const SizedBox.shrink();
            }
            final scrollOffset = scrollController.hasClients
                ? scrollController.offset
                : 0.0;
            final colorScheme = Theme.of(context).colorScheme;
            final markers = <Widget>[];
            for (final block in blocks) {
              final top =
                  topPadding + (block.startRow * lineHeight) - scrollOffset;
              final rawHeight =
                  math.max(1, block.lastRow - block.startRow + 1) * lineHeight;
              final bottom = top + rawHeight;
              if (bottom < 0 || top > viewportHeight) continue;
              final clampedTop = top.clamp(0.0, viewportHeight);
              final clampedBottom = bottom.clamp(0.0, viewportHeight);
              final minHeight = math.min<double>(lineHeight, 16);
              final visibleHeight = math.max<double>(
                minHeight,
                clampedBottom - clampedTop,
              );
              final barColor = switch (block) {
                _ when block.hasFailed => colorScheme.error.withAlpha(210),
                _ when block.isRunning => colorScheme.primary.withAlpha(190),
                _ when block.exitCode == 0 => colorScheme.tertiary.withAlpha(
                  140,
                ),
                _ => colorScheme.outlineVariant.withAlpha(140),
              };
              final tooltip = block.hasFailed
                  ? '${block.displayCommand} (exit ${block.exitCode})'
                  : block.displayCommand;
              markers.add(
                Positioned(
                  left: 0,
                  top: clampedTop,
                  width: 18,
                  height: visibleHeight,
                  child: Tooltip(
                    message: tooltip,
                    waitDuration: const Duration(milliseconds: 500),
                    child: Semantics(
                      button: true,
                      label: 'Command block: $tooltip',
                      child: GestureDetector(
                        key: ValueKey('command-block-gutter-${block.id}'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onSelectBlock(block),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            width: 3,
                            margin: const EdgeInsets.only(
                              left: 2,
                              top: 2,
                              bottom: 2,
                            ),
                            decoration: BoxDecoration(
                              color: barColor,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }
            if (markers.isEmpty) return const SizedBox.shrink();
            return Stack(children: markers);
          },
        );
      },
    );
  }
}
