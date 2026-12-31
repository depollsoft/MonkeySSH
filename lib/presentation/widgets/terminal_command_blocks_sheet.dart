import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/services/terminal_command_mark_tracker.dart';
import 'acp_session_presentation.dart';

/// User-selected action on an OSC 133/633 terminal command block.
enum TerminalCommandBlockAction {
  /// Copy the block's output (or command when output is empty) to clipboard.
  copyOutput,

  /// Rerun the block's command in the current terminal.
  rerun,

  /// Save the block's command as a reusable snippet.
  saveAsSnippet,

  /// Send the command, exit status, and bounded output to a native ACP chat.
  escalateToAgent,
}

/// Target chosen when escalating a command block to Native Chat while active
/// native chats already exist on the same host.
@immutable
sealed class TerminalEscalationTarget {
  const TerminalEscalationTarget();
}

/// Attach command context to an existing active native ACP chat.
final class TerminalEscalationExistingChat extends TerminalEscalationTarget {
  /// Creates an existing-chat target.
  const TerminalEscalationExistingChat(this.sessionKey);

  /// Target session key.
  final AcpSessionKey sessionKey;
}

/// Start a new native ACP chat via `AcpNewSessionSheet` in the pane's cwd.
final class TerminalEscalationNewChat extends TerminalEscalationTarget {
  /// Creates a new-chat target.
  const TerminalEscalationNewChat();
}

/// Shows the focused action sheet for one selected [TerminalCommandBlock].
Future<TerminalCommandBlockAction?> showTerminalCommandBlockActionSheet(
  BuildContext context, {
  required TerminalCommandBlock block,
  required bool canRerun,
  String? rerunDisabledReason,
  VoidCallback? onJumpToBlock,
}) => showModalBottomSheet<TerminalCommandBlockAction>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetContext) => _TerminalCommandBlockActionSheet(
    block: block,
    canRerun: canRerun,
    rerunDisabledReason: rerunDisabledReason,
    onJumpToBlock: onJumpToBlock,
  ),
);

/// Shows a scrollable list of retained OSC 133/633 command blocks (newest
/// first) and returns the selected block, if any.
Future<TerminalCommandBlock?> showTerminalCommandBlocksListSheet(
  BuildContext context, {
  required List<TerminalCommandBlock> blocks,
}) => showModalBottomSheet<TerminalCommandBlock>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetContext) => _TerminalCommandBlocksListSheet(blocks: blocks),
);

/// Lets the user choose between attaching command context to an active native
/// ACP chat on the same host or spawning a new native chat.
Future<TerminalEscalationTarget?> showTerminalEscalationTargetSheet(
  BuildContext context, {
  required List<AcpSessionState> activeSessions,
  String? preferredCwd,
}) => showModalBottomSheet<TerminalEscalationTarget>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetContext) => _TerminalEscalationTargetSheet(
    activeSessions: activeSessions,
    preferredCwd: preferredCwd,
  ),
);

class _TerminalCommandBlockActionSheet extends StatelessWidget {
  const _TerminalCommandBlockActionSheet({
    required this.block,
    required this.canRerun,
    this.rerunDisabledReason,
    this.onJumpToBlock,
  });

  final TerminalCommandBlock block;
  final bool canRerun;
  final String? rerunDisabledReason;
  final VoidCallback? onJumpToBlock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final escalateLabel = block.hasFailed ? 'Fix with Agent' : 'Ask Agent';
    final copyLabel = block.hasOutput ? 'Copy Output' : 'Copy Command';
    final canCopy = block.hasOutput || block.hasCommand;
    final outputPreviewLines = block.output
        .split('\n')
        .where((line) => line.isNotEmpty)
        .take(6)
        .join('\n');

    // maxLines clips the result, but Flutter still shapes the whole paragraph.
    // Keep a generous prefix for the six visible lines. Assistive technology
    // and command actions can still use the complete text.
    const previewLimit = 4096;
    final visiblePreview = outputPreviewLines.length > previewLimit
        ? outputPreviewLines.characters.take(previewLimit).toString()
        : outputPreviewLines;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _CommandStatusBadge(block: block),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      block.workingDirectory?.trim().isNotEmpty ?? false
                          ? block.workingDirectory!.trim()
                          : 'Command block',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (onJumpToBlock != null)
                    TextButton.icon(
                      key: const ValueKey('command-block-jump'),
                      onPressed: () {
                        Navigator.pop(context);
                        onJumpToBlock!();
                      },
                      icon: const Icon(Icons.my_location_rounded, size: 16),
                      label: const Text('Jump'),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (block.hasCommand) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    block.command.trim(),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 13,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              if (outputPreviewLines.isNotEmpty) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: colorScheme.outlineVariant.withAlpha(140),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        block.outputLineCount == 1
                            ? '1 line of output'
                            : '${block.outputLineCount} lines of output',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        visiblePreview,
                        semanticsLabel: visiblePreview == outputPreviewLines
                            ? null
                            : outputPreviewLines,
                        maxLines: 6,
                        overflow: TextOverflow.ellipsis,
                        style: FluttyTheme.monoStyle.copyWith(
                          fontSize: 11.5,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              FilledButton.icon(
                key: const ValueKey('command-block-action-escalate'),
                onPressed: () => Navigator.pop(
                  context,
                  TerminalCommandBlockAction.escalateToAgent,
                ),
                icon: Icon(
                  block.hasFailed
                      ? Icons.auto_fix_high_rounded
                      : Icons.chat_bubble_outline_rounded,
                  size: 18,
                ),
                label: Text(escalateLabel),
              ),
              const SizedBox(height: 8),
              ListTile(
                key: const ValueKey('command-block-action-copy'),
                enabled: canCopy,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: const Icon(Icons.copy_rounded, size: 20),
                title: Text(copyLabel),
                onTap: canCopy
                    ? () => Navigator.pop(
                        context,
                        TerminalCommandBlockAction.copyOutput,
                      )
                    : null,
              ),
              ListTile(
                key: const ValueKey('command-block-action-rerun'),
                enabled:
                    block.hasCommand && !block.isCommandTruncated && canRerun,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: const Icon(Icons.replay_rounded, size: 20),
                title: const Text('Rerun'),
                subtitle: !block.hasCommand
                    ? const Text('Command text was not captured by the shell')
                    : block.isCommandTruncated
                    ? const Text(
                        'Command was truncated and cannot be rerun safely',
                      )
                    : !canRerun
                    ? Text(
                        rerunDisabledReason ??
                            'Reconnect the terminal to rerun commands',
                      )
                    : null,
                onTap: block.hasCommand && !block.isCommandTruncated && canRerun
                    ? () => Navigator.pop(
                        context,
                        TerminalCommandBlockAction.rerun,
                      )
                    : null,
              ),
              ListTile(
                key: const ValueKey('command-block-action-snippet'),
                enabled: block.hasCommand,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: const Icon(Icons.bookmark_add_outlined, size: 20),
                title: const Text('Save as Snippet'),
                onTap: block.hasCommand
                    ? () => Navigator.pop(
                        context,
                        TerminalCommandBlockAction.saveAsSnippet,
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TerminalCommandBlocksListSheet extends StatelessWidget {
  const _TerminalCommandBlocksListSheet({required this.blocks});

  final List<TerminalCommandBlock> blocks;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final ordered = blocks.reversed.toList(growable: false);

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Command blocks (${ordered.length})',
                style: theme.textTheme.titleMedium,
              ),
            ),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                itemCount: ordered.length,
                separatorBuilder: (_, _) => const SizedBox(height: 4),
                itemBuilder: (context, index) {
                  final block = ordered[index];
                  final subtitle = block.outputLineCount == 0
                      ? (block.isRunning ? 'Running…' : 'No output')
                      : block.outputLineCount == 1
                      ? '1 line of output'
                      : '${block.outputLineCount} lines of output';
                  return ListTile(
                    key: ValueKey('command-block-item-${block.id}'),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    leading: _CommandStatusBadge(block: block, compact: true),
                    title: Text(
                      block.displayCommand,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.monoStyle.copyWith(fontSize: 13),
                    ),
                    subtitle: Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                    onTap: () => Navigator.pop(context, block),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TerminalEscalationTargetSheet extends StatelessWidget {
  const _TerminalEscalationTargetSheet({
    required this.activeSessions,
    this.preferredCwd,
  });

  final List<AcpSessionState> activeSessions;
  final String? preferredCwd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final normalizedPreferred = preferredCwd?.trim();

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.65,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Send to Native Chat', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                'Attach the command and output to an open chat or start a new one.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              for (final session in activeSessions) ...[
                ListTile(
                  key: ValueKey('escalation-target-${session.key.value}'),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  leading: Icon(
                    Icons.chat_bubble_outline_rounded,
                    color:
                        normalizedPreferred != null &&
                            normalizedPreferred.isNotEmpty &&
                            session.cwd.trim() == normalizedPreferred
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                  title: Text(
                    acpSessionDisplayTitle(session),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    session.cwd.trim().isNotEmpty
                        ? '${session.providerLabel} · ${session.cwd.trim()}'
                        : session.providerLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.arrow_forward_rounded, size: 18),
                  onTap: () => Navigator.pop(
                    context,
                    TerminalEscalationExistingChat(session.key),
                  ),
                ),
              ],
              const Divider(height: 16),
              ListTile(
                key: const ValueKey('escalation-target-new-chat'),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: Icon(
                  Icons.add_comment_outlined,
                  color: colorScheme.primary,
                ),
                title: const Text('Start new Native Chat'),
                subtitle:
                    normalizedPreferred != null &&
                        normalizedPreferred.isNotEmpty
                    ? Text(
                        normalizedPreferred,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      )
                    : null,
                onTap: () =>
                    Navigator.pop(context, const TerminalEscalationNewChat()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CommandStatusBadge extends StatelessWidget {
  const _CommandStatusBadge({required this.block, this.compact = false});

  final TerminalCommandBlock block;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final (Color bg, Color fg, String label) = switch (block) {
      _ when block.isRunning => (
        colorScheme.primaryContainer,
        colorScheme.onPrimaryContainer,
        compact ? '…' : 'Running',
      ),
      _ when block.hasFailed => (
        colorScheme.errorContainer,
        colorScheme.onErrorContainer,
        compact ? '${block.exitCode}' : 'exit ${block.exitCode}',
      ),
      _ when block.exitCode == 0 => (
        colorScheme.secondaryContainer,
        colorScheme.onSecondaryContainer,
        compact ? '0' : 'exit 0',
      ),
      _ => (
        colorScheme.surfaceContainerHighest,
        colorScheme.onSurfaceVariant,
        compact ? '·' : 'Marked',
      ),
    };
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7 : 8,
        vertical: compact ? 3 : 4,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: FluttyTheme.monoStyle.copyWith(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}
