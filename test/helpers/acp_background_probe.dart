// ignore_for_file: public_member_api_docs

/// Synthetic `session/update` payloads shaped like the ones claude-agent-acp
/// 0.113 sends for background work (recorded with MonkeySSH's client
/// capabilities). Ids and paths are made up.
library;

const probeOutputPath = '/tmp/acp-probe/tasks/bk1.output';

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
    'content': [
      {
        'type': 'content',
        'content': {
          'type': 'text',
          'text': 'Monitor started (task $taskId, expires in 1m).',
        },
      },
    ],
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
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': result},
        },
      ],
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
