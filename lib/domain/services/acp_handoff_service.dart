import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/acp_content.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_protocol.dart';
import '../models/acp_provider.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_session_state.dart';
import '../models/acp_session_workspace.dart';
import '../models/acp_timeline.dart';
import 'acp_session_manager.dart';
import 'diagnostics_log_service.dart';

/// One agent a task can be handed to.
@immutable
final class AcpHandoffAgent {
  /// Creates an agent.
  const AcpHandoffAgent({
    required this.id,
    required this.providerId,
    required this.label,
    this.aliases = const <String>[],
  });

  /// Short id an agent names it by, for example `codex`.
  final String id;

  /// ACP provider that runs it.
  final String providerId;

  /// Name shown to the user and to agents.
  final String label;

  /// Other names an agent may use for it, such as its command name.
  final List<String> aliases;
}

/// How to start an agent for a handed-off task, or why it cannot be started.
@immutable
final class AcpHandoffLaunch {
  /// A launch that can start now.
  const AcpHandoffLaunch.ready({
    this.command,
    this.providerLabel,
    this.autoApprovePermissions = false,
  }) : problem = null;

  /// A launch that needs the user first; [problem] says what, for the agent
  /// that asked.
  const AcpHandoffLaunch.unavailable(String this.problem)
    : command = null,
      providerLabel = null,
      autoApprovePermissions = false;

  /// Launch command replacing the provider's default, if any.
  final AcpLaunchCommand? command;

  /// Label replacing the provider's own, if any.
  final String? providerLabel;

  /// Whether the host starts agents with permission requests auto-approved.
  final bool autoApprovePermissions;

  /// Why the agent cannot be started, or `null` when it can.
  final String? problem;
}

/// Finds the agents a host can run and how to start each one without asking
/// the user anything.
abstract interface class AcpHandoffAgents {
  /// The agents installed on [hostId].
  Future<List<AcpHandoffAgent>> list(int hostId);

  /// How to start [agent] on [hostId].
  Future<AcpHandoffLaunch> resolve(int hostId, AcpHandoffAgent agent);
}

/// What happened to a handed-off task, for the screen showing its chats.
enum AcpHandoffEventKind {
  /// The other agent's chat opened and has the task.
  started,

  /// The other agent finished and its answer went back.
  finished,

  /// The other agent stopped without finishing.
  failed,
}

/// A handed-off task starting or ending.
@immutable
final class AcpHandoffEvent {
  /// Creates an event.
  const AcpHandoffEvent({
    required this.kind,
    required this.parent,
    required this.child,
    required this.fromLabel,
    required this.toLabel,
    required this.title,
  });

  /// What happened.
  final AcpHandoffEventKind kind;

  /// Session whose agent handed the task off.
  final AcpSessionKey parent;

  /// Session doing the task.
  final AcpSessionKey child;

  /// Agent that handed the task off.
  final String fromLabel;

  /// Agent doing the task.
  final String toLabel;

  /// Short name of the task.
  final String title;
}

enum _TaskStatus { running, finished, failed, cancelled }

final class _Task {
  _Task({
    required this.id,
    required this.parent,
    required this.child,
    required this.agent,
    required this.title,
    required this.fromLabel,
  });

  final String id;
  AcpSessionKey parent;
  AcpSessionKey child;
  final AcpHandoffAgent agent;
  final String title;
  final String fromLabel;

  _TaskStatus status = _TaskStatus.running;
  String? result;
  String? launchProblem;

  /// Counts the messages sent to the agent; a result belongs to one of them.
  int turn = 0;

  /// Whether the parent agent has read the current result.
  bool delivered = false;

  /// Calls waiting for the current turn to end; they deliver its result.
  int waiters = 0;
  Completer<void> settled = Completer<void>();
}

/// Lets the agent of one native chat hand a task to another agent.
///
/// A MonkeyMux bridge gives the first agent a few MCP tools and relays each
/// call here. A handed-off task is an ordinary native chat: it gets its own
/// MonkeyMux window, opened in the background, where the user can watch it,
/// answer its permission requests and write to it. When its agent finishes,
/// the final message goes back to the first agent, as the tool's result if a
/// call is waiting for it and otherwise as a new message in its chat.
///
/// Tasks are tracked in memory, so they are forgotten when the app restarts;
/// their chats stay open as ordinary chats.
class AcpHandoffService implements AcpHandoffHost {
  /// Creates the service and registers it as [manager]'s handoff host.
  AcpHandoffService({
    required AcpSessionManager manager,
    required AcpHandoffAgents agents,
    required bool Function() isEnabled,
    DiagnosticsLogger? diagnostics,
    this.maxWait = const Duration(seconds: 40),
  }) : _manager = manager,
       _agents = agents,
       _isEnabled = isEnabled,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance {
    _rekeySub = manager.sessionRekeys.listen(_onRekey);
    manager.handoffHost = this;
  }

  /// The longest a tool call waits for an agent to finish. The bridge gives
  /// up on a call after 55 seconds.
  final Duration maxWait;

  /// Tasks one chat can have running at once.
  static const maxRunningTasksPerSession = 4;

  /// Most characters of an agent's final message handed back.
  static const maxResultLength = 30000;
  static const _maxTaskLength = 100000;
  static const _maxTitleLength = 80;
  static const _maxTrackedTasks = 64;

  final AcpSessionManager _manager;
  final AcpHandoffAgents _agents;
  final bool Function() _isEnabled;
  final DiagnosticsLogger _diagnostics;
  final _tasks = <String, _Task>{};
  final _events = StreamController<AcpHandoffEvent>.broadcast();
  late final StreamSubscription<AcpSessionRekey> _rekeySub;
  var _nextTask = 1;
  var _disposed = false;

  /// Handed-off tasks starting and ending.
  Stream<AcpHandoffEvent> get events => _events.stream;

  @override
  bool get offersHandoff => !_disposed && _isEnabled();

  /// Stops taking calls. Running tasks keep their chats.
  Future<void> dispose() async {
    _disposed = true;
    if (identical(_manager.handoffHost, this)) _manager.handoffHost = null;
    await _rekeySub.cancel();
    await _events.close();
  }

  void _onRekey(AcpSessionRekey rekey) {
    for (final task in _tasks.values) {
      if (task.parent == rekey.from) task.parent = rekey.to;
      if (task.child == rekey.from) task.child = rekey.to;
    }
  }

  @override
  Future<AcpHandoffAnswer> handleCall(
    AcpSessionKey session,
    AcpHandoffCall call,
  ) async {
    if (!offersHandoff) {
      return const AcpHandoffAnswer.error(
        'Agent handoff is turned off in MonkeySSH.',
      );
    }
    _diagnostics.info('acp.handoff', 'call', fields: {'tool': call.tool});
    try {
      return await switch (call.tool) {
        'list_agents' => _listAgents(session),
        'delegate_task' => _delegate(session, call.arguments),
        'task_status' => _status(session, call.arguments),
        'task_send' => _send(session, call.arguments),
        'task_cancel' => _cancel(session, call.arguments),
        _ => Future.value(const AcpHandoffAnswer.error('Unknown tool.')),
      };
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.handoff',
        'call_failed',
        fields: {'tool': call.tool, 'errorType': error.runtimeType},
      );
      return const AcpHandoffAnswer.error(
        'MonkeySSH could not carry out this call.',
      );
    }
  }

  Future<AcpHandoffAnswer> _listAgents(AcpSessionKey session) async {
    final agents = await _agents.list(session.hostId);
    final lines = <String>[
      if (agents.isEmpty)
        'No other agent is installed on this machine.'
      else ...[
        'Agents on this machine (pass the id to delegate_task):',
        for (final agent in agents) '- ${agent.id}: ${agent.label}',
      ],
    ];
    final tasks = _tasksOf(session).toList();
    if (tasks.isNotEmpty) {
      lines
        ..add('')
        ..add('Tasks handed off from this conversation:');
      for (final task in tasks) {
        lines.add(
          '- ${task.id} (${task.agent.label}, "${task.title}"): '
          '${_statusWord(task)}',
        );
      }
    }
    return AcpHandoffAnswer(lines.join('\n'));
  }

  Future<AcpHandoffAnswer> _delegate(
    AcpSessionKey session,
    AcpJsonMap arguments,
  ) async {
    final agentName = arguments['agent'];
    final instructions = arguments['task'];
    if (agentName is! String || agentName.trim().isEmpty) {
      return const AcpHandoffAnswer.error('`agent` is required.');
    }
    if (instructions is! String || instructions.trim().isEmpty) {
      return const AcpHandoffAnswer.error('`task` is required.');
    }
    if (instructions.length > _maxTaskLength) {
      return const AcpHandoffAnswer.error(
        '`task` is too long. Put the detail in a file and name the file.',
      );
    }
    final parent = _manager.sessionState(session);
    if (parent == null) {
      return const AcpHandoffAnswer.error(
        'This conversation is no longer open in MonkeySSH.',
      );
    }
    final running = _tasksOf(session)
        .where((task) => task.status == _TaskStatus.running)
        .length;
    if (running >= maxRunningTasksPerSession) {
      return const AcpHandoffAnswer.error(
        'This conversation already has $maxRunningTasksPerSession tasks '
        'running. Wait for one to finish or cancel one.',
      );
    }
    final agents = await _agents.list(session.hostId);
    final agent = _matchAgent(agents, agentName);
    if (agent == null) {
      return AcpHandoffAnswer.error(
        agents.isEmpty
            ? 'No other agent is installed on this machine.'
            : 'There is no agent "${_clip(agentName.trim(), 40)}" here. '
                  'Available: ${agents.map((a) => a.id).join(', ')}.',
      );
    }
    final launch = await _agents.resolve(session.hostId, agent);
    if (launch.problem case final problem?) {
      return AcpHandoffAnswer.error(problem);
    }

    final published = Completer<AcpSessionKey>();
    final launching = _manager.startNewSession(
      hostId: session.hostId,
      providerId: agent.providerId,
      cwd: parent.cwd,
      launchCommandOverride: launch.command,
      providerLabelOverride: launch.providerLabel,
      autoApprovePermissions:
          launch.autoApprovePermissions || parent.autoApprovePermissions,
      workspace: AcpSessionWorkspaceOptions(openedByAgent: true),
      onSessionPublished: (key) {
        if (!published.isCompleted) published.complete(key);
      },
    );
    // The chat is usable as soon as its window exists; a launch that ends
    // before that never opened one.
    final opened = await Future.any<Object>([published.future, launching]);
    final AcpSessionKey child;
    switch (opened) {
      case final AcpSessionKey key:
        child = key;
      case AcpSessionLaunchStarted(:final key):
        child = key;
      case AcpSessionLaunchBlocked():
        return const AcpHandoffAnswer.error(
          'MonkeySSH has as many native chats open as this user can have. '
          'They need to close one, or upgrade, before another agent can '
          'start.',
        );
      case AcpSessionLaunchFailed(:final error):
        return AcpHandoffAnswer.error(
          '${agent.label} could not start: ${error.message}',
        );
      default:
        return AcpHandoffAnswer.error('${agent.label} could not start.');
    }

    final task = _Task(
      id: 't${_nextTask++}',
      parent: parent.key,
      child: child,
      agent: agent,
      title: _title(arguments['title'], instructions),
      fromLabel: parent.providerLabel,
    );
    _track(task);
    unawaited(
      launching.then((result) {
        switch (result) {
          case AcpSessionLaunchStarted(:final key):
            task.child = key;
          case AcpSessionLaunchFailed(:final error):
            task.launchProblem = error.message;
          case AcpSessionLaunchBlocked():
            task.launchProblem = 'MonkeySSH could not open another chat.';
        }
      }, onError: (Object _) {}),
    );
    _startTurn(task, instructions);
    _emit(task, AcpHandoffEventKind.started);

    final settled = await _wait(task, arguments['wait_seconds']);
    if (settled) return _resultAnswer(task);
    return AcpHandoffAnswer(
      'Started task ${task.id} with ${task.agent.label}. It runs in its own '
      'chat on the user\'s phone. Its final message will arrive in this '
      'conversation as a new message, so do not poll: carry on with other '
      'work, or end your turn if nothing is left.',
    );
  }

  Future<AcpHandoffAnswer> _status(
    AcpSessionKey session,
    AcpJsonMap arguments,
  ) async {
    final task = _find(session, arguments['task_id']);
    if (task == null) return _unknownTask;
    if (task.status != _TaskStatus.running ||
        await _wait(task, arguments['wait_seconds'])) {
      return _resultAnswer(task);
    }
    return AcpHandoffAnswer(
      'Task ${task.id} (${task.agent.label}): ${_statusWord(task)}. Its '
      'final message will arrive in this conversation when it finishes.',
    );
  }

  Future<AcpHandoffAnswer> _send(
    AcpSessionKey session,
    AcpJsonMap arguments,
  ) async {
    final task = _find(session, arguments['task_id']);
    if (task == null) return _unknownTask;
    final message = arguments['message'];
    if (message is! String || message.trim().isEmpty) {
      return const AcpHandoffAnswer.error('`message` is required.');
    }
    if (message.length > _maxTaskLength) {
      return const AcpHandoffAnswer.error('`message` is too long.');
    }
    if (task.status == _TaskStatus.running) {
      return AcpHandoffAnswer.error(
        '${task.agent.label} is still working on task ${task.id}. Wait for '
        'its result, or stop it with task_cancel first.',
      );
    }
    if (_manager.sessionState(task.child)?.isLive != true) {
      return AcpHandoffAnswer.error(
        "Task ${task.id}'s chat is closed. Start a new task instead.",
      );
    }
    _startTurn(task, message);
    if (await _wait(task, arguments['wait_seconds'])) {
      return _resultAnswer(task);
    }
    return AcpHandoffAnswer(
      'Sent to ${task.agent.label} (task ${task.id}). Its reply will arrive '
      'in this conversation as a new message.',
    );
  }

  Future<AcpHandoffAnswer> _cancel(
    AcpSessionKey session,
    AcpJsonMap arguments,
  ) async {
    final task = _find(session, arguments['task_id']);
    if (task == null) return _unknownTask;
    if (task.status != _TaskStatus.running) {
      return AcpHandoffAnswer(
        'Task ${task.id} is not running: ${_statusWord(task)}.',
      );
    }
    // The caller asked for the stop, so it needs no message about it.
    task.delivered = true;
    try {
      await _manager.cancelPrompt(task.child);
    } on Object {
      return AcpHandoffAnswer.error(
        'Task ${task.id} could not be stopped; its chat may be closed.',
      );
    }
    return AcpHandoffAnswer(
      'Asked ${task.agent.label} to stop task ${task.id}. Its chat stays '
      'open for the user.',
    );
  }

  static const _unknownTask = AcpHandoffAnswer.error(
    'No such task in this conversation. Tasks are forgotten when the '
    'MonkeySSH app restarts; list_agents shows the ones it knows.',
  );

  void _startTurn(_Task task, String text) {
    final turn = ++task.turn;
    task
      ..status = _TaskStatus.running
      ..result = null
      ..delivered = false
      ..settled = Completer<void>();
    unawaited(_runTurn(task, turn, text));
  }

  Future<void> _runTurn(_Task task, int turn, String text) async {
    _TaskStatus status;
    String result;
    try {
      final outcome = await _manager.prompt(task.child, [AcpTextContent(text)]);
      final message = _finalMessage(task.child);
      if (outcome.stopReason == AcpStopReason.cancelled) {
        status = _TaskStatus.cancelled;
        result = message == null
            ? 'It was stopped before it answered.'
            : 'It was stopped. What it had said:\n\n$message';
      } else {
        status = _TaskStatus.finished;
        result = message ?? 'It finished without a final message.';
        if (outcome.stopReason != AcpStopReason.endTurn) {
          result =
              '(Its turn ended early: ${outcome.stopReason.value}.)\n\n$result';
        }
      }
    } on Object catch (error) {
      status = _TaskStatus.failed;
      // Let a launch that failed after the chat opened report why first.
      await Future<void>.delayed(Duration.zero);
      result =
          task.launchProblem ??
          _manager.sessionState(task.child)?.error?.message ??
          switch (error) {
            AcpPromptQueueFullException() =>
              'Its chat has too many messages waiting.',
            _ => 'Its chat closed or lost its connection before it answered.',
          };
    }
    if (task.turn != turn || _disposed) return;
    task
      ..status = status
      ..result = result;
    if (!task.settled.isCompleted) task.settled.complete();
    _emit(
      task,
      status == _TaskStatus.finished
          ? AcpHandoffEventKind.finished
          : AcpHandoffEventKind.failed,
    );
    // A call waiting for this turn hands the result back as its answer.
    if (task.waiters > 0 || task.delivered) return;
    await _wake(task);
  }

  /// Sends the result to the agent that handed the task off, as a message in
  /// its chat. It waits its turn there if that agent is busy.
  Future<void> _wake(_Task task) async {
    if (_manager.sessionState(task.parent)?.isLive != true) return;
    task.delivered = true;
    final heading = switch (task.status) {
      _TaskStatus.finished =>
        '${task.agent.label} finished handed-off task ${task.id} '
            '("${task.title}"). Its final message:',
      _TaskStatus.cancelled =>
        'Handed-off task ${task.id} ("${task.title}") with '
            '${task.agent.label} was stopped.',
      _ =>
        'Handed-off task ${task.id} ("${task.title}") with '
            '${task.agent.label} did not finish.',
    };
    try {
      await _manager.prompt(task.parent, [
        AcpTextContent(
          '[MonkeySSH] $heading\n\n${task.result}\n\n'
          '(Reply to it with task_send, or carry on.)',
        ),
      ]);
    } on Object catch (error) {
      // The result stays readable through task_status.
      task.delivered = false;
      _diagnostics.info(
        'acp.handoff',
        'wake_not_sent',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Waits for the task's current turn to end, for at most the seconds the
  /// agent asked for. Returns whether it ended; the caller then delivers the
  /// result.
  Future<bool> _wait(_Task task, Object? seconds) async {
    if (task.status != _TaskStatus.running) {
      task.delivered = true;
      return true;
    }
    final requested = switch (seconds) {
      final num value when value > 0 => Duration(
        milliseconds: (value * 1000).round(),
      ),
      _ => Duration.zero,
    };
    if (requested == Duration.zero) return false;
    final settled = task.settled;
    task.waiters++;
    try {
      await settled.future.timeout(
        requested > maxWait ? maxWait : requested,
        onTimeout: () {},
      );
    } finally {
      task.waiters--;
    }
    if (!settled.isCompleted) return false;
    task.delivered = true;
    return true;
  }

  AcpHandoffAnswer _resultAnswer(_Task task) {
    task.delivered = true;
    final result = task.result ?? '';
    return switch (task.status) {
      _TaskStatus.finished => AcpHandoffAnswer(
        'Task ${task.id}: ${task.agent.label} finished. Its final message:'
        '\n\n$result',
      ),
      _TaskStatus.cancelled => AcpHandoffAnswer(
        'Task ${task.id} with ${task.agent.label} was stopped. $result',
      ),
      _ => AcpHandoffAnswer.error(
        'Task ${task.id} with ${task.agent.label} did not finish. $result',
      ),
    };
  }

  String _statusWord(_Task task) {
    switch (task.status) {
      case _TaskStatus.finished:
        return 'finished';
      case _TaskStatus.failed:
        return 'did not finish';
      case _TaskStatus.cancelled:
        return 'stopped';
      case _TaskStatus.running:
        final child = _manager.sessionState(task.child);
        if (child == null) return 'its chat was closed';
        if (child.status == AcpConnectionStatus.authenticationRequired) {
          return 'waiting for the user to sign in to ${task.agent.label}';
        }
        if (child.pendingPermissions.isNotEmpty ||
            child.pendingWrites.isNotEmpty) {
          return 'waiting for the user to approve a request in its chat';
        }
        if (child.pendingElicitations.isNotEmpty) {
          return 'waiting for the user to answer a question in its chat';
        }
        return 'still working';
    }
  }

  /// The agent's last message of its latest turn: what it said after its
  /// last tool call.
  String? _finalMessage(AcpSessionKey key) {
    final entries =
        _manager.sessionState(key)?.timeline.entries ??
        const <AcpTimelineEntry>[];
    String? last;
    for (final entry in entries.reversed) {
      if (entry is! AcpMessageEntry || entry.parentToolCallId != null) {
        continue;
      }
      if (entry.role == AcpMessageRole.user) break;
      if (entry.role != AcpMessageRole.agent) continue;
      final text = entry.content
          .whereType<AcpTextContent>()
          .map((block) => block.text)
          .join()
          .trim();
      if (text.isNotEmpty) {
        last = text;
        break;
      }
    }
    if (last == null) return null;
    if (last.length <= maxResultLength) return last;
    return '${last.substring(0, maxResultLength)}\n\n(The message was cut '
        'off here; the rest is in the task\'s chat.)';
  }

  Iterable<_Task> _tasksOf(AcpSessionKey session) {
    final current = _manager.sessionState(session)?.key ?? session;
    return _tasks.values.where((task) => task.parent == current);
  }

  _Task? _find(AcpSessionKey session, Object? id) {
    if (id is! String) return null;
    final task = _tasks[id.trim()];
    if (task == null) return null;
    final current = _manager.sessionState(session)?.key ?? session;
    return task.parent == current ? task : null;
  }

  void _track(_Task task) {
    _tasks[task.id] = task;
    while (_tasks.length > _maxTrackedTasks) {
      final oldest = _tasks.values.firstWhere(
        (candidate) => candidate.status != _TaskStatus.running,
        orElse: () => _tasks.values.first,
      );
      _tasks.remove(oldest.id);
    }
  }

  void _emit(_Task task, AcpHandoffEventKind kind) {
    if (_events.isClosed) return;
    _events.add(
      AcpHandoffEvent(
        kind: kind,
        parent: task.parent,
        child: task.child,
        fromLabel: task.fromLabel,
        toLabel: task.agent.label,
        title: task.title,
      ),
    );
  }

  static AcpHandoffAgent? _matchAgent(
    List<AcpHandoffAgent> agents,
    String name,
  ) {
    String normalize(String value) =>
        value.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
    final wanted = normalize(name);
    if (wanted.isEmpty) return null;
    for (final agent in agents) {
      if (normalize(agent.id) == wanted ||
          normalize(agent.label) == wanted ||
          agent.aliases.any((alias) => normalize(alias) == wanted) ||
          agent.providerId == name.trim()) {
        return agent;
      }
    }
    // "claude" for Claude Code, "copilot" for Copilot CLI.
    final partial = agents
        .where((agent) => normalize(agent.label).startsWith(wanted))
        .toList();
    return partial.length == 1 ? partial.single : null;
  }

  static String _title(Object? requested, String instructions) {
    final source = requested is String && requested.trim().isNotEmpty
        ? requested
        : instructions;
    return _clip(
      source.trim().split(RegExp(r'\s*\n\s*')).first,
      _maxTitleLength,
    );
  }

  static String _clip(String value, int length) =>
      value.length <= length ? value : '${value.substring(0, length - 1)}…';
}
