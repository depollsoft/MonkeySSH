/// Offers to remove the git worktree a closed agent window ran in.
///
/// Removal is never automatic. A worktree with uncommitted changes is
/// refused with an explanation; a clean one is removed only after the user
/// confirms. Only worktrees MonkeySSH created for a preset launch are offered.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/agent_worktree.dart';
import '../../domain/services/agent_worktree_registry.dart';
import '../../domain/services/agent_worktree_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/ssh_service.dart';
import 'terminal_overlay_focus.dart';

/// Key of the confirm action in the removal dialog.
const agentWorktreeRemoveButtonKey = Key('agent-worktree-remove-button');

/// Key of the keep action in the removal dialog.
const agentWorktreeKeepButtonKey = Key('agent-worktree-keep-button');

/// Offers to remove the recorded worktree that [closedWindowDirectory] was
/// in, after its window closed on [session].
///
/// Nothing happens when the directory is not in a worktree MonkeySSH created,
/// or when another window in [remainingWindowDirectories] still uses it. A
/// folder that is no longer the recorded worktree has its record forgotten.
/// [liveWindowDirectories], when given, is asked again right before removal,
/// so a window that entered the worktree while the dialog was open keeps it;
/// if it cannot answer, the worktree is kept too. Leave it null when the
/// closed window was the session's last.
/// Never throws: closing the window has already succeeded.
Future<void> offerAgentWorktreeRemoval({
  required BuildContext context,
  required WidgetRef ref,
  required SshSession session,
  required String? closedWindowDirectory,
  Iterable<String?> remainingWindowDirectories = const [],
  Future<Iterable<String?>> Function()? liveWindowDirectories,
}) async {
  if (session.remoteIsWindows) {
    return;
  }
  final registry = ref.read(agentWorktreeRegistryProvider);
  final service = ref.read(agentWorktreeServiceProvider);
  try {
    await _offerRemoval(
      context: context,
      registry: registry,
      service: service,
      session: session,
      closedWindowDirectory: closedWindowDirectory,
      remainingWindowDirectories: remainingWindowDirectories,
      liveWindowDirectories: liveWindowDirectories,
    );
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'agent.worktree',
      'removal_offer_failed',
      fields: {'hostId': session.hostId, 'errorType': error.runtimeType},
    );
  }
}

Future<void> _offerRemoval({
  required BuildContext context,
  required AgentWorktreeRegistry registry,
  required AgentWorktreeService service,
  required SshSession session,
  required String? closedWindowDirectory,
  required Iterable<String?> remainingWindowDirectories,
  required Future<Iterable<String?>> Function()? liveWindowDirectories,
}) async {
  final shell = SshAgentWorktreeShell(session);
  final record = await registry.findContaining(
    session.hostId,
    closedWindowDirectory,
  );
  if (record == null || remainingWindowDirectories.any(record.contains)) {
    return;
  }
  final AgentWorktreeStatus status;
  try {
    status = await service.status(shell, record);
  } on AgentWorktreeException catch (error) {
    DiagnosticsLogService.instance.warning(
      'agent.worktree',
      'status_failed',
      fields: {'hostId': session.hostId, 'errorKind': error.kind.name},
    );
    return;
  }
  if (!status.exists || status.stale) {
    // Gone, or no longer the worktree MonkeySSH made: never offer to remove
    // someone else's checkout.
    await registry.remove(record);
    return;
  }
  if (!context.mounted) {
    return;
  }
  final remove = await showAgentWorktreeRemovalDialog(
    context: context,
    record: record,
    status: status,
  );
  DiagnosticsLogService.instance.info(
    'agent.worktree',
    'removal_offered',
    fields: {
      'hostId': session.hostId,
      'blocked': status.blocksRemoval,
      'accepted': remove,
    },
  );
  if (!remove) {
    return;
  }
  String message;
  final inUse = await _stillInUse(record, liveWindowDirectories);
  if (inUse != false) {
    message = inUse == null
        ? 'Worktree not removed. MonkeySSH couldn’t check whether another '
              'window is using it.'
        : 'Worktree not removed. Another window is using it.';
  } else {
    try {
      final removal = await service.remove(shell, record);
      await registry.remove(record);
      message = removal.branchDeleted
          ? 'Worktree and its unused branch removed.'
          : 'Worktree removed. Its branch keeps the commits.';
    } on AgentWorktreeException catch (error) {
      DiagnosticsLogService.instance.warning(
        'agent.worktree',
        'remove_failed',
        fields: {'hostId': session.hostId, 'errorKind': error.kind.name},
      );
      if (error.kind == AgentWorktreeErrorKind.stale) {
        await registry.remove(record);
      }
      message = 'Worktree not removed. ${error.message}';
    }
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }
}

/// Whether a window entered [record]'s worktree after the offer started, or
/// null when the windows could not be listed.
///
/// [liveWindowDirectories] is only given while the session stays up, so a
/// failed listing is not an ended session: some window may be using the
/// worktree, and it is kept.
Future<bool?> _stillInUse(
  AgentWorktreeRecord record,
  Future<Iterable<String?>> Function()? liveWindowDirectories,
) async {
  if (liveWindowDirectories == null) {
    return false;
  }
  try {
    return (await liveWindowDirectories()).any(record.contains);
  } on Object catch (error) {
    DiagnosticsLogService.instance.debug(
      'agent.worktree',
      'live_windows_failed',
      fields: {'hostId': record.hostId, 'errorType': error.runtimeType},
    );
    return null;
  }
}

/// Why MonkeySSH keeps a worktree whose [status] blocks removal, and what the
/// user can do about it.
String agentWorktreeKeptReason(AgentWorktreeStatus status) {
  final changes = status.changedFiles;
  final reason = status.isDirty
      ? 'It has $changes uncommitted ${changes == 1 ? 'change' : 'changes'}'
      : status.unsavedCommits
      ? 'It has commits that are not on any branch'
      : 'A ${_operationLabel(status.operationInProgress)} is in progress in it';
  final fix = status.isDirty
      ? 'Commit or discard them'
      : status.unsavedCommits
      ? 'Put them on a branch'
      : 'Finish or abort it';
  return '$reason, so MonkeySSH won’t remove it. $fix, then run git '
      'worktree remove in a terminal.';
}

String _operationLabel(String? operation) => switch (operation) {
  'rebase-merge' || 'rebase-apply' => 'rebase',
  'MERGE_HEAD' => 'merge',
  'CHERRY_PICK_HEAD' => 'cherry-pick',
  'REVERT_HEAD' => 'revert',
  'BISECT_LOG' => 'bisect',
  _ => 'git operation',
};

/// Shows the removal dialog for [record] and returns whether to remove it.
///
/// A worktree holding work removal would lose gets an explanation and no
/// remove action.
Future<bool> showAgentWorktreeRemovalDialog({
  required BuildContext context,
  required AgentWorktreeRecord record,
  required AgentWorktreeStatus status,
}) async {
  final result = await showDialog<bool>(
    context: context,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (context) =>
        _AgentWorktreeRemovalDialog(record: record, status: status),
  );
  return result ?? false;
}

class _AgentWorktreeRemovalDialog extends StatelessWidget {
  const _AgentWorktreeRemovalDialog({
    required this.record,
    required this.status,
  });

  final AgentWorktreeRecord record;
  final AgentWorktreeStatus status;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final mono = FluttyTheme.monoStyle.copyWith(color: colorScheme.onSurface);
    // The theme's body text is the muted secondary colour, so the sentence
    // that carries the decision is lifted to the primary text colour.
    final note = theme.textTheme.bodyMedium;
    final statement = note?.copyWith(color: colorScheme.onSurface);
    final dirty = status.blocksRemoval;
    final ignored = status.ignoredEntries;

    return AlertDialog(
      icon: Icon(
        dirty ? Icons.warning_amber_rounded : Icons.account_tree_outlined,
        // Uncommitted work is at risk, not failed: Caution Amber, with the
        // icon and title carrying the state as well as the colour.
        color: dirty ? colorScheme.tertiary : colorScheme.onSurfaceVariant,
      ),
      title: Text(dirty ? 'Worktree kept' : 'Remove worktree?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              // After a switch or rename, name the branch the worktree has.
              status.currentBranch ?? record.branch,
              style: mono.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: FluttyTheme.spacingXs),
            Text(record.path, style: mono.copyWith(color: note?.color)),
            const SizedBox(height: FluttyTheme.spacingMd),
            if (dirty)
              Text(agentWorktreeKeptReason(status), style: statement)
            else ...[
              Text(
                'The agent’s window is closed. Removing deletes this folder.',
                style: statement,
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
              Text(
                status.branchHasNewCommits
                    ? 'The branch keeps its commits.'
                    : 'The branch has no new commits, so it is deleted too.',
                style: note,
              ),
              if (ignored > 0) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(
                  '$ignored ignored ${ignored == 1 ? 'item' : 'items'}, '
                  'such as build output, will be deleted with it.',
                  style: note,
                ),
              ],
            ],
          ],
        ),
      ),
      actions: dirty
          ? [
              TextButton(
                key: agentWorktreeKeepButtonKey,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Close'),
              ),
            ]
          : [
              TextButton(
                key: agentWorktreeKeepButtonKey,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Keep'),
              ),
              FilledButton(
                key: agentWorktreeRemoveButtonKey,
                style: FilledButton.styleFrom(
                  backgroundColor: colorScheme.error,
                  foregroundColor: colorScheme.onError,
                ),
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Remove worktree'),
              ),
            ],
    );
  }
}
