import '../../domain/models/acp_background_work.dart';
import '../../domain/models/acp_session_state.dart';
import 'acp_ongoing_activity.dart';

/// Whether the tool call [scopedToolId] is background work shown as its own
/// activity row rather than as a running tool.
bool acpIsBackgroundActivity(AcpSessionState session, String scopedToolId) =>
    session.backgroundWork.containsToolCall(scopedToolId);

/// Activity rows for the background commands, monitors/watches, workflows, and
/// scheduled wakeups confirmed on the current connection. [targets] holds the
/// transcript rows still retained, keyed by scoped tool call id.
///
/// Rows lead with the agent's human-readable description; the command stays
/// on the muted detail line, and leads only when there is no description.
List<AcpOngoingItem> acpBackgroundActivity(
  AcpSessionState session,
  Map<String, AcpActivityEntryTarget> targets,
) {
  final work = session.backgroundWork;
  final items = <AcpOngoingItem>[];
  for (final MapEntry(:key, :value) in work.commands.entries) {
    final description = value.description;
    final command = value.command ?? value.title;
    final title = description ?? command;
    final detail = description == null
        ? 'Background command · Running'
        : 'Background command · $command';
    items.add(
      AcpOngoingItem(
        AcpActivityKind.background,
        AcpActivityPhase.running,
        title,
        detail,
        targets[key] ?? AcpActivityDetailsTarget(title, detail),
        titleIsCommand: description == null,
      ),
    );
  }
  for (final MapEntry(:key, :value) in work.watches.entries) {
    final description = value.description;
    final until = value.expiresAt;
    final target =
        targets[key] ??
        (value.memberIndex == null
            ? null
            : targets[acpBackgroundWatchToolCallId(key)]);
    switch (value.kind) {
      case AcpBackgroundWatchKind.monitor:
        final title = description == null
            ? 'Watching'
            : 'Watching: $description';
        final detail = until == null ? 'Monitor · Until stopped' : 'Monitor';
        items.add(
          AcpOngoingItem(
            AcpActivityKind.watch,
            AcpActivityPhase.waiting,
            title,
            detail,
            target ?? AcpActivityDetailsTarget(title, detail),
            until: until,
          ),
        );
      case AcpBackgroundWatchKind.workflow:
        final title = description == null
            ? 'Workflow'
            : 'Workflow: $description';
        const detail = 'Workflow · Running';
        items.add(
          AcpOngoingItem(
            AcpActivityKind.watch,
            AcpActivityPhase.running,
            title,
            detail,
            target ?? AcpActivityDetailsTarget(title, detail),
          ),
        );
      case AcpBackgroundWatchKind.schedule:
        final title = description == null
            ? 'Scheduled wakeup'
            : 'Scheduled: $description';
        final detail = until == null ? 'Scheduled · Waiting' : 'Scheduled';
        items.add(
          AcpOngoingItem(
            AcpActivityKind.schedule,
            AcpActivityPhase.waiting,
            title,
            detail,
            target ?? AcpActivityDetailsTarget(title, detail),
            until: until,
          ),
        );
      case AcpBackgroundWatchKind.cron:
        final expr = value.scheduleExpression;
        final title = description != null
            ? 'Scheduled: $description'
            : expr != null
            ? 'Cron: $expr'
            : 'Scheduled cron';
        final detail = [
          'Cron',
          ?expr,
          if (value.recurring && until == null) 'Until stopped',
        ].join(' · ');
        items.add(
          AcpOngoingItem(
            AcpActivityKind.schedule,
            AcpActivityPhase.waiting,
            title,
            detail,
            target ?? AcpActivityDetailsTarget(title, detail),
            until: until,
          ),
        );
      case AcpBackgroundWatchKind.swarm:
        final title = description == null
            ? 'Swarm worker'
            : 'Swarm: $description';
        const detail = 'Swarm · Active';
        items.add(
          AcpOngoingItem(
            AcpActivityKind.swarm,
            AcpActivityPhase.waiting,
            title,
            detail,
            target ?? AcpActivityDetailsTarget(title, detail),
          ),
        );
    }
  }
  return items;
}
