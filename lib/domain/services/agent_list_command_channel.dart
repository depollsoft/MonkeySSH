import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import 'diagnostics_log_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

const _readyMarker = '__flutty_agent_list_ready__';

/// How many commands run at once on the host.
const _parallelCommands = 4;

/// How long a host may take for its first answer. A connection that gives none
/// runs every command on its own from then on.
const _firstAnswerTimeout = Duration(seconds: 5);

/// How long an unused channel stays open for the next command of an agent
/// whose last answer is being read.
const _idleGrace = Duration(milliseconds: 100);

/// How long the channel, which holds a place in the exec queue, stays open at
/// most.
const _maxOpenTime = Duration(minutes: 1);

/// The longest command line. Dropbear refuses one of more than 9,000 bytes.
const _maxCommandLineLength = 8000;

/// Runs commands on a POSIX host, each a `__flutty_run` line: the [first] ones
/// at once, and then what it reads from stdin up to each `__flutty_end`.
///
/// A command runs in the login shell, as it does in a channel of its own, and
/// writes to a file, because others run beside it. A full disk would cut that
/// file unnoticed, so there have to be 16 MB free, more than four answers take.
/// The first pipe holds a line for each command that may still start, the
/// second one for the right to send an answer. `__flutty_send 3 +` sends what
/// command 3 wrote so far, or nothing when its answer was sent before.
///
/// `__flutty_next` reads stdin in a `$(...)`, a process without children: the
/// `read` of busybox drops half a line when a child ends before the rest comes.
///
/// When stdin ends, the folder goes, and with it every `__flutty_run` that waits
/// for a pipe: a line in each pipe wakes them one after another. Commands that
/// still run go too, with the process group that sshd made for this channel.
String _posixHostCommand(String first) =>
    'exec sh -c ${shellEscapePosix('''
exec 2>/dev/null
umask 077
__flutty_dir=\$(mktemp -d) || exit 1
trap '
set -- "\$__flutty_dir"/[0-9]*
rm -rf "\$__flutty_dir" || rm -rf "\$__flutty_dir"
echo >&4
echo >&5
[ "\$1" = "\$__flutty_dir/[0-9]*" ] || kill -s KILL -- "-\$\$"
' EXIT
trap exit HUP TERM PIPE
set -- \$(df -Pk "\$__flutty_dir" | tail -n 1)
[ "\$4" -gt 16384 ] || exit 1
mkfifo "\$__flutty_dir/turns" "\$__flutty_dir/output" || exit 1
exec 4<>"\$__flutty_dir/turns" 5<>"\$__flutty_dir/output"
__flutty_take() {
  read -r __flutty_line <&"\$1"
  [ -d "\$__flutty_dir" ] || { echo >&"\$1"; exit; }
}
__flutty_send() {
  __flutty_take 5
  if [ -f "\$__flutty_dir/\$1" ]; then
    __flutty_size=\$((\$(wc -c <"\$__flutty_dir/\$1")))
    printf '%s %s%s\\n' "\$1" "\$__flutty_size" "\$2"
    [ "\$__flutty_size" = 0 ] ||
      dd if="\$__flutty_dir/\$1" bs="\$__flutty_size" count=1
    [ "\$2" ] || rm "\$__flutty_dir/\$1"
  elif [ ! "\$2" ]; then
    echo "\$1 -"
  fi
  echo >&5
}
__flutty_run() {
  true >"\$__flutty_dir/\$1"
  __flutty_take 4
  "\${SHELL:-sh}" -c "\$2" >"\$__flutty_dir/\$1" </dev/null 4>&- 5>&-
  __flutty_send "\$1"
  echo >&4
}
printf '${r'\n' * _parallelCommands}' >&4
echo >&5
printf '\\n%s\\n' $_readyMarker
${first}__flutty_next() {
  while IFS= read -r __flutty_line; do
    [ "\$__flutty_line" != __flutty_end ] || return 0
    printf '%s\\n' "\$__flutty_line"
  done
  return 1
}
while __flutty_text=\$(__flutty_next); do
  eval "\$__flutty_text"
done
''')}';

/// Runs the scripts it reads from stdin on a Windows host, each a line with a
/// number and the script in base64, and sends a frame for each. A number alone
/// asks for what that script wrote so far.
///
/// A runspace pool keeps a script that hangs or fails from holding back the
/// others. Scripts write to `$__flSink` instead of the process's stdout.
/// PowerShell ends when stdin does, whatever still runs. An error of this
/// script itself, as in constrained language mode, comes before the ready
/// marker.
///
/// Only `$input` reads stdin reliably: PowerShell itself reads it for that
/// variable, and behind sshd a second reader then waits forever.
@visibleForTesting
const windowsAgentListHostScript =
    '''
\$ErrorActionPreference='Stop'
\$ProgressPreference='SilentlyContinue'
\$out=[Console]::OpenStandardOutput()
\$pool=[RunspaceFactory]::CreateRunspacePool(1,$_parallelCommands)
\$pool.Open()
\$send={
  param(\$out,\$line,\$sink,\$count)
  \$head=[Text.Encoding]::ASCII.GetBytes("\$line`n")
  [Threading.Monitor]::Enter(\$out)
  try{
    \$out.Write(\$head,0,\$head.Length)
    \$out.Write(\$sink.GetBuffer(),0,\$count)
    \$out.Flush()
  }finally{[Threading.Monitor]::Exit(\$out)}
}
\$work={
  param(\$id,\$script,\$out,\$send,\$__flSink)
  \$ProgressPreference='SilentlyContinue'
  \$line="\$id -"
  \$count=0
  try{
    \$run=[ScriptBlock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\$script)))
    [void](& \$run)
    \$count=\$__flSink.Position
    \$line="\$id \$count"
  }catch{}
  & ([ScriptBlock]::Create(\$send)) \$out \$line \$__flSink \$count
}
\$sinks=@{}
\$ready=New-Object IO.MemoryStream
& \$send \$out "`n$_readyMarker" \$ready 0
\$input|ForEach-Object{
  \$id,\$script=\$_.Split(' ')
  if(\$script){
    \$sinks[\$id]=New-Object IO.MemoryStream
    \$job=[PowerShell]::Create()
    \$job.RunspacePool=\$pool
    [void]\$job.AddScript(\$work.ToString())
    foreach(\$value in \$id,\$script,\$out,\$send.ToString(),\$sinks[\$id]){[void]\$job.AddArgument(\$value)}
    [void]\$job.BeginInvoke()
  }else{
    \$count=\$sinks[\$id].Position
    & \$send \$out "\$id \$count+" \$sinks[\$id] \$count
  }
}
''';

/// What the host sent for a command: its [output], or null when the host could
/// not run it. While the command still runs, it is not [complete].
typedef AgentListFrame = ({int id, String? output, bool complete});

/// Splits the host's stdout into frames. What a login script prints before the
/// ready marker is skipped.
@visibleForTesting
StreamTransformer<Uint8List, AgentListFrame> agentListFrames() {
  final line = BytesBuilder();
  final body = BytesBuilder();
  var ready = false;
  var bodyId = -1;
  var bodyLeft = 0;
  var complete = true;
  return StreamTransformer.fromHandlers(
    handleData: (chunk, sink) {
      var start = 0;
      while (start < chunk.length) {
        if (bodyLeft > 0) {
          final end = math.min(start + bodyLeft, chunk.length);
          body.add(chunk.sublist(start, end));
          bodyLeft -= end - start;
          start = end;
        } else {
          final newline = chunk.indexOf(10, start);
          if (newline < 0) {
            line.add(chunk.sublist(start));
            return;
          }
          line.add(chunk.sublist(start, newline));
          start = newline + 1;
          final text = latin1.decode(line.takeBytes()).trim();
          if (!ready) {
            ready = text == _readyMarker;
            continue;
          }
          final header = _frameHeader.firstMatch(text);
          if (header == null) {
            sink
              ..addError(const FormatException('Not an answer to a command'))
              ..close();
            return;
          }
          bodyId = int.parse(header[1]!);
          if (header[2] == '-') {
            sink.add((id: bodyId, output: null, complete: true));
            continue;
          }
          bodyLeft = int.parse(header[2]!);
          complete = header[3]!.isEmpty;
        }
        if (bodyLeft == 0) {
          sink.add((
            id: bodyId,
            output: utf8.decode(body.takeBytes(), allowMalformed: true),
            complete: complete,
          ));
        }
      }
    },
  );
}

final _frameHeader = RegExp(r'^(\d+) (\d+|-)(\+?)$');

/// What a command wrote, and whether it hung before it was done.
typedef AgentListAnswer = ({String output, bool timedOut});

/// Runs the commands that list agents' sessions through one SSH channel, side
/// by side.
///
/// On their own they wait for each other: only one low-priority command runs
/// on a connection, and each costs two round trips, and on Windows the start
/// of a PowerShell. This is one such low-priority job. It opens for the first
/// command, takes more while it is open, and closes when no agent has another.
///
/// Whatever goes wrong, such as a host without `mktemp` or an answer that does
/// not parse, [run] returns null, the caller runs that command on its own, and
/// the connection does not try this again.
class AgentListCommandChannel {
  /// Creates a channel for one list on [_session]. Nothing opens before [run].
  ///
  /// A command that writes nothing for [answerTimeout] ends with what it wrote,
  /// as a command on its own does.
  AgentListCommandChannel(this._session, {required Duration answerTimeout})
    : _answerTimeout = answerTimeout;

  static final _refused = Expando<bool>();

  final SshSession _session;
  final Duration _answerTimeout;
  final _waiting = <int, ({String line, Completer<AgentListAnswer?> answer})>{};
  var _nextId = 0;
  var _requested = false;

  // The open channel.
  SSHSession? _exec;
  Completer<void>? _ended;
  Timer? _timer;
  var _answered = 0;
  var _hung = 0;

  /// Whether the host was asked, since its last sign of life, for what the
  /// waiting commands wrote so far.
  var _asked = false;

  /// The answers to that, and how many times in a row a command had written
  /// nothing new.
  final _parts = <int, ({String output, int unchanged})>{};

  /// Runs every later command on this connection on its own.
  void refuse() => _refused[_session] = true;

  /// Runs [command], a POSIX command or on a Windows host a script made by
  /// [powerShellUtf8OutputScript], and returns its output, or null when the
  /// caller has to run it on its own.
  Future<AgentListAnswer?> run(String command) {
    if (_refused[_session] ?? false) return Future.value();
    final id = _nextId++;
    final line = _session.remoteIsWindows
        ? _windowsLine(id, command)
        : '__flutty_run $id ${shellEscapePosix(command)} &\n';
    final answer = Completer<AgentListAnswer?>();
    _waiting[id] = (line: line, answer: answer);
    if (_exec case final exec?) {
      _send(exec, line);
      _restartTimer();
    } else if (!_requested) {
      _requested = true;
      _session
          .runQueuedExec(_serve, priority: SshExecPriority.low)
          .catchError((Object _) => _end(null))
          .ignore();
    }
    return answer.future;
  }

  static String _windowsLine(int id, String script) {
    final redirected = script.replaceAll(
      powerShellStandardOutput,
      r'$__flSink',
    );
    return '$id ${base64.encode(utf8.encode(redirected))}\n';
  }

  Future<void> _serve() async {
    final String host;
    final started = <int>{};
    if (_session.remoteIsWindows) {
      host = buildWindowsPowerShellCommand(windowsAgentListHostScript);
    } else {
      // The commands that the other agents ask for at this moment go along with
      // the command line, which saves them a round trip.
      await Future<void>.delayed(Duration.zero);
      var first = '';
      for (final MapEntry(key: id, value: command) in _waiting.entries) {
        final more = '$first${command.line}';
        if (utf8.encode(_posixHostCommand(more)).length <=
            _maxCommandLineLength) {
          first = more;
          started.add(id);
        }
      }
      host = _posixHostCommand(first);
    }
    final exec = await openSshExec(_session.execute(host), _firstAnswerTimeout);
    exec.stderr.drain<void>().ignore();
    final ended = _ended = Completer<void>();
    final limit = Timer(_maxOpenTime, () => _end(exec));
    _exec = exec;
    final frames = exec.stdout
        .map((chunk) {
          _restartTimer();
          return chunk;
        })
        .transform(agentListFrames())
        .listen(
          (frame) => _onFrame(exec, frame),
          onError: (Object _) => _end(exec),
          onDone: () => _end(exec),
          cancelOnError: true,
        );
    for (final id in [..._waiting.keys]) {
      if (started.contains(id)) continue;
      if (_waiting[id]?.line case final line?) _send(exec, line);
    }
    _restartTimer();
    await ended.future;
    limit.cancel();
    frames.cancel().ignore();
  }

  void _send(SSHSession exec, String lines) {
    try {
      exec.write(
        utf8.encode(
          _session.remoteIsWindows ? lines : '${lines}__flutty_end\n',
        ),
      );
    } on Object {
      // The host closed the channel a moment ago.
      _end(exec);
    }
  }

  void _onFrame(SSHSession exec, AgentListFrame frame) {
    if (!identical(exec, _exec)) return;
    final (:id, :output, :complete) = frame;
    if (!complete) {
      final before = _parts[id] ?? (output: '', unchanged: 0);
      final unchanged = output == before.output ? before.unchanged + 1 : 0;
      _parts[id] = (output: output!, unchanged: unchanged);
      if (unchanged < 2 || !_waiting.containsKey(id)) return;
      _hung++;
    }
    _answered++;
    if (output == null) refuse();
    _waiting
        .remove(id)
        ?.answer
        .complete(
          output == null ? null : (output: output, timedOut: !complete),
        );
    _restartTimer();
  }

  void _restartTimer() {
    final exec = _exec;
    if (exec == null) return;
    _asked = false;
    _timer?.cancel();
    _timer = _waiting.isEmpty
        ? Timer(_idleGrace, () => _end(exec))
        : Timer(
            _answered == 0 ? _firstAnswerTimeout : _answerTimeout ~/ 2,
            () => _onSilence(exec),
          );
  }

  /// Asks what the commands wrote so far, to tell slow ones from hanging ones.
  /// The host is asked twice in [_answerTimeout].
  void _onSilence(SSHSession exec) {
    // With more than these, some wait for others and never ran.
    final allRun = _waiting.length + _hung <= _parallelCommands;
    if (_answered == 0 || _asked) {
      return _end(exec, hung: _answered > 0 && allRun);
    }
    _restartTimer();
    _asked = true;
    if (!allRun) return;
    final windows = _session.remoteIsWindows;
    _send(
      exec,
      [
        for (final id in _waiting.keys)
          if (windows) '$id\n' else '__flutty_send $id +\n',
      ].join(),
    );
  }

  /// Closes the channel [exec], or gives up on opening one when it is null.
  /// Commands without an answer are [hung], or run on their own. A later
  /// command opens a new channel.
  void _end(SSHSession? exec, {bool hung = false}) {
    if (!identical(exec, _exec)) return;
    _timer?.cancel();
    _exec = null;
    _requested = false;
    final left = {..._waiting};
    final parts = {..._parts};
    if (left.isNotEmpty && !hung) refuse();
    if (exec != null) {
      closeAbandonedSshExec(
        exec,
        grace: left.isEmpty && _hung == 0
            ? abandonedSshExecCloseGrace
            : Duration.zero,
      ).ignore();
    }
    DiagnosticsLogService.instance.debug(
      'agent_discovery',
      'list_channel_closed',
      fields: {
        'connectionId': _session.connectionId,
        'answered': _answered,
        'hung': _hung,
        'unanswered': left.length,
      },
    );
    _waiting.clear();
    _parts.clear();
    _answered = 0;
    _hung = 0;
    for (final MapEntry(key: id, value: command) in left.entries) {
      command.answer.complete(
        hung ? (output: parts[id]?.output ?? '', timedOut: true) : null,
      );
    }
    _ended?.complete();
    _ended = null;
  }
}
