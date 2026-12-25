// ignore_for_file: public_member_api_docs

/// Synthetic `session/update` payloads shaped like the ones claude-agent-acp
/// 0.113 sends for background work (recorded with MonkeySSH's client
/// capabilities), and the display terminal form 0.115 sends instead. Ids and
/// paths are made up.
library;

import 'dart:convert';

const probeOutputPath = '/tmp/acp-probe/tasks/bk1.output';

/// The `content` of a tool call that holds only [text].
List<Map<String, Object?>> probeTextContent(String text) => [
  {
    'type': 'content',
    'content': {'type': 'text', 'text': text},
  },
];

/// One update of the tool call [id], with only the fields that are set.
Map<String, Object?> probeTool(
  String id, {
  String? name,
  bool update = false,
  String status = 'completed',
  Map<String, Object?>? input,
  Object? output,
}) => {
  'sessionUpdate': update ? 'tool_call_update' : 'tool_call',
  'toolCallId': id,
  'name': ?name,
  'status': status,
  'rawInput': ?input,
  'rawOutput': ?output,
};

/// A Bash call with `run_in_background`, through its detached result. The
/// command's end comes later, as [probeBackgroundBashExit].
List<Map<String, Object?>> probeBackgroundBash({
  String id = 'toolu_bg',
  String taskId = 'bk1',
  String outputPath = probeOutputPath,
  String command = 'sleep 20; echo done',
  String? description = 'Sleep 20s then print a marker',
}) => [
  {
    'sessionUpdate': 'tool_call',
    '_meta': {
      'claudeCode': {'toolName': 'Bash'},
      'terminal_info': {'terminal_id': id},
    },
    'toolCallId': id,
    'name': 'Bash',
    'rawInput': <String, Object?>{},
    'status': 'pending',
    'title': 'Terminal',
    'kind': 'execute',
    'content': [
      {'type': 'terminal', 'terminalId': id},
    ],
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {'toolName': 'Bash'},
    },
    'toolCallId': id,
    'rawInput': {'command': command},
    'title': command,
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {'toolName': 'Bash'},
    },
    'toolCallId': id,
    'rawInput': {
      'command': command,
      'description': ?description,
      'run_in_background': true,
    },
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {
        'toolResponse': {
          'stdout': '',
          'stderr': '',
          'interrupted': false,
          'backgroundTaskId': taskId,
        },
        'toolName': 'Bash',
      },
    },
    'toolCallId': id,
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'terminal_output': {
        'terminal_id': id,
        'data':
            'Command running in background with ID: $taskId. Output is '
            'being written to: $outputPath. You will be notified when it '
            'completes. To check interim output, use Read on that file path.',
      },
    },
    'toolCallId': id,
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {'toolName': 'Bash'},
    },
    'toolCallId': id,
    'status': 'completed',
  },
];

/// The bare update that ends a background command: no status, and no exit
/// code or signal.
Map<String, Object?> probeBackgroundBashExit({String id = 'toolu_bg'}) => {
  'sessionUpdate': 'tool_call_update',
  'toolCallId': id,
  '_meta': {
    'terminal_exit': {'terminal_id': id, 'exit_code': null, 'signal': null},
  },
};

/// A Bash call with `run_in_background` as claude-agent-acp 0.115.1 sends it
/// to MonkeySSH: the command streams through an ACP v2 display terminal named
/// after the call (`terminal_update`), and the call's updates carry no
/// `_meta`. The command's end comes later, as [probeDisplayTerminalExit].
List<Map<String, Object?>> probeDisplayTerminalBackgroundBash({
  String id = 'toolu_bg',
  String command = 'sleep 8; echo done',
}) => [
  {
    'sessionUpdate': 'tool_call_update',
    'toolCallId': id,
    'name': 'Bash',
    'rawInput': <String, Object?>{},
    'status': 'pending',
    'kind': 'execute',
    'content': [
      {'type': 'terminal', 'terminalId': id},
    ],
  },
  {
    'sessionUpdate': 'tool_call_update',
    'toolCallId': id,
    'rawInput': {
      'command': command,
      'description': 'Wait, then print a marker',
      'run_in_background': true,
    },
  },
  {'sessionUpdate': 'terminal_update', 'terminalId': id, 'command': command},
  {
    'sessionUpdate': 'terminal_update',
    'terminalId': id,
    'output': {
      'data': base64Encode(
        utf8.encode(
          'Command running in background with ID: bk1. Output is being '
          'written to: $probeOutputPath.',
        ),
      ),
    },
  },
  {
    'sessionUpdate': 'tool_call_update',
    'toolCallId': id,
    'status': 'completed',
  },
  {
    'sessionUpdate': 'terminal_update',
    'terminalId': id,
    'command': command,
    'capabilities': {'cancel': <String, Object?>{}},
  },
];

/// The end of a [probeDisplayTerminalBackgroundBash] command: its last
/// output, then an `exitStatus` with no exit code or signal. No tool call
/// update follows.
List<Map<String, Object?>> probeDisplayTerminalExit({String id = 'toolu_bg'}) =>
    [
      {
        'sessionUpdate': 'terminal_update',
        'terminalId': id,
        'output': {'data': base64Encode(utf8.encode('done\r\n'))},
      },
      {
        'sessionUpdate': 'terminal_update',
        'terminalId': id,
        'exitStatus': <String, Object?>{},
        'capabilities': null,
      },
    ];

/// A Monitor call, completed as soon as its watch starts.
List<Map<String, Object?>> probeMonitor({
  String id = 'toolu_mon',
  String taskId = 'mt1',
  String description = 'probe ticks',
  int timeoutMs = 60000,
  bool structured = true,
}) => [
  {
    'sessionUpdate': 'tool_call',
    '_meta': {
      'claudeCode': {'toolName': 'Monitor'},
    },
    'toolCallId': id,
    'name': 'Monitor',
    'rawInput': <String, Object?>{},
    'status': 'pending',
    'title': 'Monitor',
    'kind': 'other',
    'content': <Object?>[],
  },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {'toolName': 'Monitor'},
    },
    'toolCallId': id,
    'rawInput': {
      'description': description,
      'timeout_ms': timeoutMs,
      'command': r'for i in 1 2 3; do echo tick-$i; sleep 6; done',
    },
  },
  if (structured)
    {
      'sessionUpdate': 'tool_call_update',
      '_meta': {
        'claudeCode': {
          'toolResponse': {
            'taskId': taskId,
            'timeoutMs': timeoutMs,
            'persistent': false,
          },
          'toolName': 'Monitor',
        },
      },
      'toolCallId': id,
    },
  {
    'sessionUpdate': 'tool_call_update',
    '_meta': {
      'claudeCode': {'toolName': 'Monitor'},
    },
    'toolCallId': id,
    'status': 'completed',
    'rawOutput':
        'Monitor started (task $taskId, expires in 1m unless the source ends '
        'first). You will be notified on each event.',
    'content': probeTextContent(
      'Monitor started (task $taskId, expires in 1m).',
    ),
  },
];

/// A TaskStop call naming [taskId], through its JSON result.
List<Map<String, Object?>> probeTaskStop({
  String id = 'toolu_stop',
  String taskId = 'bk1',
  bool structured = true,
}) {
  final result =
      '{"message":"Successfully stopped task: $taskId (sleep 300)", '
      '"task_id":"$taskId", "task_type":"local_bash", "command":"sleep 300"}';
  return [
    {
      'sessionUpdate': 'tool_call',
      '_meta': {
        'claudeCode': {'toolName': 'TaskStop'},
      },
      'toolCallId': id,
      'name': 'TaskStop',
      'rawInput': <String, Object?>{},
      'status': 'pending',
      'title': 'TaskStop',
      'kind': 'other',
      'content': <Object?>[],
    },
    {
      'sessionUpdate': 'tool_call_update',
      '_meta': {
        'claudeCode': {'toolName': 'TaskStop'},
      },
      'toolCallId': id,
      'rawInput': {'task_id': taskId},
    },
    if (structured)
      {
        'sessionUpdate': 'tool_call_update',
        '_meta': {
          'claudeCode': {
            'toolResponse': {
              'message': 'Successfully stopped task: $taskId (sleep 300)',
              'task_id': taskId,
              'task_type': 'local_bash',
              'command': 'sleep 300',
            },
            'toolName': 'TaskStop',
          },
        },
        'toolCallId': id,
      },
    {
      'sessionUpdate': 'tool_call_update',
      '_meta': {
        'claudeCode': {'toolName': 'TaskStop'},
      },
      'toolCallId': id,
      'status': 'completed',
      'rawOutput': result,
      'content': probeTextContent(result),
    },
  ];
}

Map<String, Object?> probeAgentChunk(String text, {String? messageId}) => {
  'sessionUpdate': 'agent_message_chunk',
  'content': {'type': 'text', 'text': text},
  'messageId': ?messageId,
};

/// A usage report; [endsCycle] adds the cost and origin Claude Code sends when
/// a model cycle ends.
Map<String, Object?> probeUsage({bool endsCycle = false}) => {
  'sessionUpdate': 'usage_update',
  'used': 38005,
  'size': 1000000,
  if (endsCycle) 'cost': {'amount': 0.3, 'currency': 'USD'},
  '_meta': {
    if (endsCycle)
      '_claude/origin': {
        'kind': 'task-notification',
        'producer': 'session-task',
      },
    '_claude/model': 'claude-opus-5-5',
  },
};
