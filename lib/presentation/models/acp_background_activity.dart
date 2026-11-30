import '../../domain/models/acp_session_state.dart';
import 'acp_ongoing_activity.dart';

/// Whether the tool call [scopedToolId] is background work shown as its own
/// activity row rather than as a running tool.
bool acpIsBackgroundActivity(AcpSessionState session, String scopedToolId) =>
    session.backgroundWork.commands.containsKey(scopedToolId) ||
    session.backgroundWork.watches.containsKey(scopedToolId);

/// Activity rows for the background commands and watches confirmed on the
/// current connection. [targets] holds the transcript rows still retained,
/// keyed by scoped tool call id.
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
        monospaceTitle: description == null,
      ),
    );
  }
  for (final MapEntry(:key, :value) in work.watches.entries) {
    final description = value.description;
    final title = description == null ? 'Watching' : 'Watching: $description';
    final until = value.expiresAt;
    final detail = until == null ? 'Monitor · Until stopped' : 'Monitor';
    items.add(
      AcpOngoingItem(
        AcpActivityKind.watch,
        AcpActivityPhase.running,
        title,
        detail,
        targets[key] ?? AcpActivityDetailsTarget(title, detail),
        until: until,
      ),
    );
  }
  return items;
}
