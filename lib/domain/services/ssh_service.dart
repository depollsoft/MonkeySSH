import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
// SSHSession.channel returns this type, but the dartssh2 barrel omits it.
// ignore: implementation_imports
import 'package:dartssh2/src/ssh_channel.dart' show SSHChannel;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// ignore: implementation_imports
import 'package:xterm/xterm.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/key_repository.dart';
import '../../data/repositories/known_hosts_repository.dart';
import '../../data/repositories/port_forward_repository.dart';
import '../models/acp_native_preview.dart';
import '../models/acp_session_keys.dart';
import '../models/host_notifications.dart';
import '../models/host_project.dart';
import '../models/port_forward_type.dart';
import '../models/port_proxy_name.dart';
import '../models/remote_multiplexer.dart';
import '../models/terminal_preview.dart';
import '../models/terminal_program_status.dart';
import '../models/terminal_progress.dart';
import '../models/terminal_theme.dart';
import '../models/tmux_state.dart' show isValidTmuxWindowId;
import 'agent_session_discovery/agent_discovery_constants.dart';
import 'app_review_demo_service.dart';
import 'app_review_prompt_service.dart';
import 'background_ssh_service.dart';
import 'clipboard_sharing_service.dart';
import 'diagnostics_log_service.dart';
import 'host_agent_forwarding_service.dart';
import 'host_key_prompt_handler_provider.dart';
import 'host_key_verification.dart';
import 'host_notification_prefs_reader.dart';
import 'interactive_auth_prompt.dart';
import 'kitty_clipboard_protocol.dart';
import 'kitty_clipboard_service.dart';
import 'local_notification_service.dart';
import 'monkeymux_service.dart';
import 'port_forward_browser_service.dart';
import 'serial_task_queue.dart';
import 'settings_service.dart';
import 'shell_quoting.dart';
import 'socks5_protocol.dart';
import 'ssh_agent_forwarding.dart';
import 'ssh_error_policy.dart';
import 'ssh_exec_queue.dart';
import 'ssh_identity_cache.dart';
import 'ssh_security.dart';
import 'ssh_wire.dart';
import 'telemetry_service.dart';
import 'terminal_command_mark_tracker.dart';
import 'terminal_hyperlink_tracker.dart';
import 'terminal_iterm2_control.dart';
import 'terminal_iterm2_image.dart';
import 'terminal_notification.dart';
import 'terminal_osc_color_overrides.dart';
import 'terminal_preview_graphics.dart';
import 'user_engagement.dart';
import 'wifi_network_service.dart';
import 'windows_port_watcher_command.dart';
import 'windows_remote_powershell.dart';

part 'ssh_dynamic_forward.dart';
part 'ssh_service_demo.dart';
part 'ssh_session_runtime.dart';

/// Current terminal dimensions used to answer terminal size queries.
typedef TerminalWindowMetrics = ({
  int columns,
  int rows,
  int pixelWidth,
  int pixelHeight,
});

/// Upper bound on withheld synchronized-output bytes. A program that opens a
/// transaction and streams inside it without ever closing it (or a redraw far
/// larger than any real frame) is applied incrementally past this point rather
/// than buffered without limit.
const maxSynchronizedOutputHoldChars = 512 * 1024;

const _synchronizedOutputMode = 2026;
const _monkeyMuxSynchronizedOutputMode = 9002;

/// Splits terminal [input] into the prefix that may be parsed now and the
/// suffix that belongs to an unfinished synchronized-output transaction
/// (DEC mode 2026, or MonkeyMux's private mode 9002) and must wait for its end
/// marker.
///
/// DEC private-mode sets and resets are scanned in wire order, including
/// multi-parameter forms such as `CSI ? 25 ; 2026 h`, and both modes are
/// tracked together: the hold starts at the first sequence that opens either
/// mode and ends at the sequence that leaves both reset, so nested or
/// overlapping transactions never expose a partial frame. A trailing sequence
/// that is still incomplete and could open a transaction (for example
/// `ESC [ ? 20`) is withheld too, so a marker split across two chunks is not
/// parsed as an already-open transaction's body.
///
/// Pass the previous call's [resume] when [input] starts with the hold that
/// call returned: scanning restarts where it stopped instead of rescanning the
/// whole transaction on every slice.
({String apply, String hold, SynchronizedOutputScanState? resume})
splitSynchronizedOutputHold(
  String input, {
  SynchronizedOutputScanState? resume,
}) {
  if (resume == null && !input.contains('\x1b')) {
    return (apply: input, hold: '', resume: null);
  }
  if (resume == null &&
      !input.contains('\x1b[?') &&
      !input.endsWith('\x1b') &&
      !input.endsWith('\x1b[')) {
    return (apply: input, hold: '', resume: null);
  }
  var synchronizedOpen = resume?.synchronizedOpen ?? false;
  var monkeyMuxOpen = resume?.monkeyMuxOpen ?? false;
  var holdFrom = resume == null ? -1 : 0;
  var index = resume?.index ?? 0;
  var resumeIndex = input.length;
  while (index < input.length) {
    final escape = input.indexOf('\x1b', index);
    if (escape < 0) {
      break;
    }
    final sequence = _parsePrivateModeSequence(input, escape);
    if (sequence == null) {
      index = escape + 1;
      continue;
    }
    if (sequence.end < 0) {
      // Incomplete at the end of the input. Withhold it if it could still
      // become a begin marker for a transaction that is not already held.
      resumeIndex = escape;
      if (holdFrom < 0 && sequence.couldOpenTransaction) {
        holdFrom = escape;
      }
      break;
    }
    if (sequence.enabled != null) {
      for (final mode in sequence.modes) {
        if (mode == _synchronizedOutputMode) {
          synchronizedOpen = sequence.enabled!;
        } else if (mode == _monkeyMuxSynchronizedOutputMode) {
          monkeyMuxOpen = sequence.enabled!;
        }
      }
      final open = synchronizedOpen || monkeyMuxOpen;
      if (open && holdFrom < 0) {
        holdFrom = escape;
      } else if (!open) {
        holdFrom = -1;
      }
    }
    index = sequence.end;
  }
  if (holdFrom < 0 ||
      input.length - holdFrom > maxSynchronizedOutputHoldChars) {
    return (apply: input, hold: '', resume: null);
  }
  return (
    apply: input.substring(0, holdFrom),
    hold: input.substring(holdFrom),
    resume: (
      index: resumeIndex - holdFrom,
      synchronizedOpen: synchronizedOpen,
      monkeyMuxOpen: monkeyMuxOpen,
    ),
  );
}

/// Incremental O(N) buffer for withholding unfinished synchronized-output
/// transactions (DEC 2026 / MonkeyMux 9002) across arbitrary stream slices.
///
/// Unlike concatenating `hold + slice` on every chunk (which is O(N²) when a
/// large frame streams in many small slices), this keeps the held body in a
/// [StringBuffer] and only scans `(trailingIncompletePrefix + slice)`.
class SynchronizedOutputHoldBuffer {
  final _held = StringBuffer();
  String _trailingPrefix = '';
  bool _synchronizedOpen = false;
  bool _monkeyMuxOpen = false;

  /// Whether any bytes are currently withheld.
  bool get isNotEmpty => _held.isNotEmpty || _trailingPrefix.isNotEmpty;

  /// Whether no bytes are currently withheld.
  bool get isEmpty => !isNotEmpty;

  /// Total withheld characters (body + trailing incomplete escape prefix).
  int get length => _held.length + _trailingPrefix.length;

  /// Clears all withheld bytes and resets open mode state.
  void clear() {
    _held.clear();
    _trailingPrefix = '';
    _synchronizedOpen = false;
    _monkeyMuxOpen = false;
  }

  /// Drains and returns all withheld bytes, resetting the buffer to empty.
  String takeAll() {
    if (isEmpty) return '';
    if (_trailingPrefix.isNotEmpty) {
      _held.write(_trailingPrefix);
      _trailingPrefix = '';
    }
    final text = _held.toString();
    _held.clear();
    _synchronizedOpen = false;
    _monkeyMuxOpen = false;
    return text;
  }

  /// Feeds [slice] and returns any complete prefix that is safe to parse now.
  /// Any unfinished transaction (or trailing incomplete begin-marker prefix)
  /// remains buffered until closed, capped at [maxSynchronizedOutputHoldChars],
  /// or drained via [takeAll].
  String add(String slice) {
    if (slice.isEmpty) return '';
    final wasHolding = isNotEmpty;
    if (!wasHolding) {
      final split = splitSynchronizedOutputHold(slice);
      if (split.hold.isEmpty) {
        return split.apply;
      }
      _storeHold(split.hold, split.resume);
      return split.apply;
    }

    final scanInput = _trailingPrefix.isEmpty ? slice : _trailingPrefix + slice;
    _trailingPrefix = '';

    var synchronizedOpen = _synchronizedOpen;
    var monkeyMuxOpen = _monkeyMuxOpen;
    // When holding, every byte before the current scan belongs to the hold
    // (either an open transaction or a trailing incomplete begin marker that
    // started in `_trailingPrefix`). Track where a new hold begins inside
    // `scanInput`: `-1` means the transaction closed and nothing in `scanInput`
    // is currently held.
    var holdFrom = 0;
    var index = 0;
    var incompleteStart = -1;

    while (index < scanInput.length) {
      final escape = scanInput.indexOf('\x1b', index);
      if (escape < 0) {
        break;
      }
      final sequence = _parsePrivateModeSequence(scanInput, escape);
      if (sequence == null) {
        // If we were only holding a partial begin-marker prefix (neither mode
        // open) and it turned out NOT to open a transaction, release it now.
        if (!synchronizedOpen && !monkeyMuxOpen && holdFrom == 0) {
          holdFrom = -1;
        }
        index = escape + 1;
        continue;
      }
      if (sequence.end < 0) {
        incompleteStart = escape;
        if (holdFrom < 0 && sequence.couldOpenTransaction) {
          holdFrom = escape;
        } else if (!synchronizedOpen &&
            !monkeyMuxOpen &&
            holdFrom == 0 &&
            !sequence.couldOpenTransaction) {
          holdFrom = -1;
        }
        break;
      }
      if (sequence.enabled != null) {
        for (final mode in sequence.modes) {
          if (mode == _synchronizedOutputMode) {
            synchronizedOpen = sequence.enabled!;
          } else if (mode == _monkeyMuxSynchronizedOutputMode) {
            monkeyMuxOpen = sequence.enabled!;
          }
        }
        final open = synchronizedOpen || monkeyMuxOpen;
        if (open && holdFrom < 0) {
          holdFrom = escape;
        } else if (!open) {
          holdFrom = -1;
        }
      } else if (!synchronizedOpen && !monkeyMuxOpen && holdFrom == 0) {
        holdFrom = -1;
      }
      index = sequence.end;
    }

    // If neither mode was open and there was no ESC in `scanInput` at all,
    // a previously held partial prefix cannot have been a begin marker.
    if (!synchronizedOpen &&
        !monkeyMuxOpen &&
        holdFrom == 0 &&
        incompleteStart < 0) {
      holdFrom = -1;
    }

    if (holdFrom < 0) {
      // Hold closed completely: emit `_held` + entire `scanInput`.
      final apply = _held.isEmpty ? scanInput : '$_held$scanInput';
      _held.clear();
      _synchronizedOpen = false;
      _monkeyMuxOpen = false;
      return apply;
    }

    if (holdFrom == 0) {
      // Still holding from the previous buffer; check size cap.
      final totalHeld = _held.length + scanInput.length;
      if (totalHeld > maxSynchronizedOutputHoldChars) {
        final apply = '$_held$scanInput';
        clear();
        return apply;
      }
      if (incompleteStart >= 0) {
        if (incompleteStart > 0) {
          _held.write(scanInput.substring(0, incompleteStart));
        }
        _trailingPrefix = scanInput.substring(incompleteStart);
      } else {
        _held.write(scanInput);
      }
      _synchronizedOpen = synchronizedOpen;
      _monkeyMuxOpen = monkeyMuxOpen;
      return '';
    }

    // The previous hold closed earlier in `scanInput`, and a NEW hold opened
    // at `holdFrom`.
    final newHoldLength = scanInput.length - holdFrom;
    if (newHoldLength > maxSynchronizedOutputHoldChars) {
      final apply = _held.isEmpty ? scanInput : '$_held$scanInput';
      clear();
      return apply;
    }
    final prefix = scanInput.substring(0, holdFrom);
    final apply = _held.isEmpty ? prefix : '$_held$prefix';
    _held.clear();
    if (incompleteStart >= holdFrom) {
      if (incompleteStart > holdFrom) {
        _held.write(scanInput.substring(holdFrom, incompleteStart));
      }
      _trailingPrefix = scanInput.substring(incompleteStart);
    } else {
      _held.write(scanInput.substring(holdFrom));
    }
    _synchronizedOpen = synchronizedOpen;
    _monkeyMuxOpen = monkeyMuxOpen;
    return apply;
  }

  void _storeHold(String hold, SynchronizedOutputScanState? resume) {
    _held.clear();
    _trailingPrefix = '';
    final resumeIndex = resume?.index ?? hold.length;
    if (resumeIndex < hold.length) {
      if (resumeIndex > 0) {
        _held.write(hold.substring(0, resumeIndex));
      }
      _trailingPrefix = hold.substring(resumeIndex);
    } else {
      _held.write(hold);
    }
    _synchronizedOpen = resume?.synchronizedOpen ?? false;
    _monkeyMuxOpen = resume?.monkeyMuxOpen ?? false;
  }
}

/// Where [splitSynchronizedOutputHold] stopped scanning its returned hold:
/// the offset into the hold to resume at and the modes open at that point.
typedef SynchronizedOutputScanState = ({
  int index,
  bool synchronizedOpen,
  bool monkeyMuxOpen,
});

/// A `CSI ? Pm h/l` sequence starting at an ESC, or an incomplete prefix of
/// one at the end of the input ([end] < 0).
typedef _PrivateModeSequence = ({
  int end,
  List<int> modes,
  bool? enabled,
  bool couldOpenTransaction,
});

_PrivateModeSequence? _parsePrivateModeSequence(String input, int escape) {
  const escapeCode = 0x1b;
  const bracketCode = 0x5b; // [
  const questionCode = 0x3f; // ?
  const semicolonCode = 0x3b; // ;
  const zeroCode = 0x30;
  const nineCode = 0x39;
  const setCode = 0x68; // h
  const resetCode = 0x6c; // l
  assert(input.codeUnitAt(escape) == escapeCode);
  var index = escape + 1;
  const introducer = [bracketCode, questionCode];
  for (final expected in introducer) {
    if (index >= input.length) {
      return (
        end: -1,
        modes: const [],
        enabled: null,
        couldOpenTransaction: true,
      );
    }
    if (input.codeUnitAt(index) != expected) {
      return null;
    }
    index++;
  }
  final modes = <int>[];
  var current = -1;
  while (index < input.length) {
    final code = input.codeUnitAt(index);
    if (code >= zeroCode && code <= nineCode) {
      current = (current < 0 ? 0 : current * 10) + (code - zeroCode);
      if (current > 99999) {
        return null;
      }
      index++;
      continue;
    }
    if (code == semicolonCode) {
      modes.add(current);
      current = -1;
      index++;
      continue;
    }
    if (code == setCode || code == resetCode) {
      modes.add(current);
      return (
        end: index + 1,
        modes: modes,
        enabled: code == setCode,
        couldOpenTransaction: false,
      );
    }
    // Any other final byte (or intermediate) is not a private-mode set/reset.
    return null;
  }
  // Ran out of input inside the parameters.
  final complete = modes.any(_isSynchronizedOutputMode);
  final partial =
      current < 0 ||
      _isPrefixOfSynchronizedOutputMode(current) ||
      _isSynchronizedOutputMode(current);
  return (
    end: -1,
    modes: const [],
    enabled: null,
    couldOpenTransaction: complete || partial,
  );
}

bool _isSynchronizedOutputMode(int mode) =>
    mode == _synchronizedOutputMode || mode == _monkeyMuxSynchronizedOutputMode;

bool _isPrefixOfSynchronizedOutputMode(int value) {
  final digits = value.toString();
  return '$_synchronizedOutputMode'.startsWith(digits) ||
      '$_monkeyMuxSynchronizedOutputMode'.startsWith(digits);
}

/// Incrementally unwraps tmux DCS passthroughs, including doubled ESC bytes.
class TerminalTmuxPassthroughDecoder {
  int _prefixLength = 0;
  StringBuffer? _payload;
  bool _escaped = false;

  /// Discards an incomplete sequence when the shell is reset.
  void reset() {
    _prefixLength = 0;
    _payload = null;
    _escaped = false;
  }

  /// Decodes a chunk, retaining incomplete passthroughs until their terminator.
  String add(String input) {
    if (input.isEmpty) {
      return input;
    }
    // Fast path: no active passthrough state and no ESC byte (single-code-unit
    // intrinsic scan), or no DCS introducer (`ESC P`) / trailing lone ESC byte.
    if (_payload == null &&
        _prefixLength == 0 &&
        (!input.contains('\x1b') ||
            (!input.contains('\x1bP') &&
                input.codeUnitAt(input.length - 1) !=
                    _terminalEscapeCodeUnit))) {
      return input;
    }
    final output = StringBuffer();
    var cursor = 0;
    while (cursor < input.length) {
      final payload = _payload;
      if (payload != null) {
        if (_escaped) {
          final code = input.codeUnitAt(cursor++);
          _escaped = false;
          if (code == _terminalStringTerminatorCodeUnit) {
            output.write(payload);
            _payload = null;
          } else {
            payload.write(_terminalEscape);
            if (code != _terminalEscapeCodeUnit) payload.writeCharCode(code);
          }
        } else {
          final escape = input.indexOf(_terminalEscape, cursor);
          final end = escape < 0 ? input.length : escape;
          payload.write(input.substring(cursor, end));
          _escaped = escape >= 0;
          cursor = end + (_escaped ? 1 : 0);
        }
      } else if (_prefixLength > 0) {
        if (input.codeUnitAt(cursor) ==
            _terminalTmuxPassthroughStart.codeUnitAt(_prefixLength)) {
          cursor++;
          if (++_prefixLength == _terminalTmuxPassthroughStart.length) {
            _prefixLength = 0;
            _payload = StringBuffer();
          }
        } else {
          output.write(
            _terminalTmuxPassthroughStart.substring(0, _prefixLength),
          );
          _prefixLength = 0;
        }
      } else {
        final escape = input.indexOf(_terminalEscape, cursor);
        final end = escape < 0 ? input.length : escape;
        output.write(input.substring(cursor, end));
        _prefixLength = escape < 0 ? 0 : 1;
        cursor = end + _prefixLength;
      }
    }
    return output.toString();
  }
}

/// Builds responses for terminal window/cell size and theme reports in shell
/// output.
///
/// [pendingInput] should be the pending suffix returned by the previous call,
/// so split CSI sequences can be recognized across UTF-8 stream chunks.
({String? response, String pendingInput})
buildTerminalWindowControlQueryResponses({
  required String input,
  required String pendingInput,
  required TerminalWindowMetrics? metrics,
  TerminalThemeData? theme,
}) {
  if (pendingInput.isEmpty && !input.contains('\x1b')) {
    return (response: null, pendingInput: '');
  }
  final combinedInput = pendingInput.isEmpty ? input : pendingInput + input;
  if (!combinedInput.contains('\x1b[')) {
    return (
      response: null,
      pendingInput: _terminalControlQueryPendingSuffix(combinedInput),
    );
  }
  final responses = StringBuffer();

  for (final match in _terminalWindowQueryPattern.allMatches(combinedInput)) {
    final params = match.group(1) ?? '';
    final primaryParam = params.split(';').first;
    final response = _buildTerminalWindowQueryResponse(primaryParam, metrics);
    if (response != null) {
      responses.write(response);
    }
  }

  if (theme != null && _terminalThemeModeQueryPattern.hasMatch(combinedInput)) {
    responses.write(buildTerminalThemeModeReport(isDark: theme.isDark));
  }

  final response = responses.isEmpty ? null : responses.toString();
  return (
    response: response,
    pendingInput: _terminalControlQueryPendingSuffix(combinedInput),
  );
}

/// Extracts terminal control mode changes from shell output.
///
/// Some TUIs enable DEC private mode 2031 to request a report when the
/// terminal switches between light and dark color schemes. Windows ConPTY
/// requests DEC private mode 9001 (win32-input-mode) when a session starts.
/// xterm.dart does not currently model either mode, so MonkeySSH tracks them
/// while scanning the same shell output used for other terminal control
/// queries.
({bool? colorSchemeUpdatesMode, bool? win32InputMode, String pendingInput})
extractTerminalControlModeUpdates({
  required String input,
  required String pendingInput,
}) {
  if (pendingInput.isEmpty && !input.contains('\x1b')) {
    return (
      colorSchemeUpdatesMode: null,
      win32InputMode: null,
      pendingInput: '',
    );
  }
  final combinedInput = pendingInput.isEmpty ? input : pendingInput + input;
  if (!combinedInput.contains('\x1b[?')) {
    return (
      colorSchemeUpdatesMode: null,
      win32InputMode: null,
      pendingInput: _terminalControlQueryPendingSuffix(combinedInput),
    );
  }
  bool? colorSchemeUpdatesMode;
  bool? win32InputMode;

  for (final match in _terminalPrivateModeSetResetPattern.allMatches(
    combinedInput,
  )) {
    final params = match.group(1)?.split(';') ?? const <String>[];
    final isSet = match.group(2) == 'h';
    if (params.contains('2031')) {
      colorSchemeUpdatesMode = isSet;
    }
    if (params.contains('9001')) {
      win32InputMode = isSet;
    }
  }

  return (
    colorSchemeUpdatesMode: colorSchemeUpdatesMode,
    win32InputMode: win32InputMode,
    pendingInput: _terminalControlQueryPendingSuffix(combinedInput),
  );
}

/// Re-encodes OSC and DCS responses so they survive a Windows ConPTY.
///
/// Windows ConPTY (conhost, used by Win32-OpenSSH) requests win32-input-mode
/// (`CSI ? 9001 h`) when a session starts. Its input-side parser strips raw
/// OSC and DCS sequences arriving on the input stream, so replies to terminal
/// color queries never reach the remote app. Wrapping each code unit of those
/// sequences as a win32-input-mode key event (`CSI Vk;Sc;Uc;Kd;Cs;Rc _`) makes
/// ConPTY decode them back to the original bytes for the foreground app. CSI
/// responses and regular keyboard input already pass through unmodified, so
/// only OSC/DCS sequences are re-encoded.
String encodeTerminalResponsesForWin32InputMode(String data) {
  if (!data.contains('\x1b]') && !data.contains('\x1bP')) {
    return data;
  }
  final output = StringBuffer();
  var cursor = 0;
  for (final match in _terminalOscOrDcsSequencePattern.allMatches(data)) {
    output.write(data.substring(cursor, match.start));
    _writeWin32InputModeKeyEvents(output, match.group(0)!);
    cursor = match.end;
  }
  output.write(data.substring(cursor));
  return output.toString();
}

void _writeWin32InputModeKeyEvents(StringBuffer output, String sequence) {
  for (final codeUnit in sequence.codeUnits) {
    // CSI Vk;Sc;Uc;Kd;Cs;Rc _ with only the Unicode char, key-down, and
    // repeat-count fields set, mirroring how Windows Terminal forwards
    // characters that have no associated virtual key.
    output
      ..write('\x1b[0;0;')
      ..write(codeUnit)
      ..write(';1;0;1_');
  }
}

/// Win32-input-mode key-down and key-up events for the Escape key.
///
/// `CSI Vk;Sc;Uc;Kd;Cs;Rc _` with `VK_ESCAPE` (27), the Escape scan code (1)
/// and U+001B, matching what Windows Terminal sends for a physical Escape.
const terminalWin32InputModeEscapeKeyEvents =
    '\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_';

/// Re-encodes a standalone Escape keystroke so a Windows ConPTY delivers it.
///
/// ConPTY's input-side parser cannot tell a bare `ESC` from the first byte of
/// an escape sequence, so it holds the byte back until enough input arrives to
/// disambiguate it. A lone Escape keypress therefore reaches the foreground app
/// only once the *next* key is pressed, which reads as "Escape stopped
/// working": TUIs never leave their mode, and Ctrl+C (an unambiguous control
/// byte) is the only way out.
///
/// Sending Escape as an explicit win32-input-mode key event instead of the raw
/// byte removes the ambiguity, so conhost dispatches it immediately. Only a
/// payload that is exactly `ESC` is rewritten; escape sequences (arrow keys,
/// `Alt`+key, query replies) are already unambiguous and pass through
/// unmodified.
String encodeTerminalInputForWin32InputMode(String data) =>
    data == '\x1b' ? terminalWin32InputModeEscapeKeyEvents : data;

/// Adapts remote terminal output so xterm.dart renders it correctly, retaining
/// split escape sequences until complete.
///
/// xterm.dart treats private `CSI > ... m` keyboard modifier controls as
/// SGR attributes. Dropping those controls prevents TUIs such as OpenCode from
/// accidentally enabling underline/bold while painting spaces.
class TerminalXtermOutputDecoder {
  final _sequence = StringBuffer();
  _TerminalSequenceState? _state;
  bool _previousEscape = false;
  String _pendingSurrogate = '';

  /// Number of code units retained until a sequence or surrogate completes.
  int get pendingCodeUnits => _sequence.length + _pendingSurrogate.length;

  /// Counts sequence code units materialized for the renderer.
  @visibleForTesting
  int materializedSequenceCodeUnits = 0;

  /// Discards partial output for a new shell.
  void reset() {
    _sequence.clear();
    _state = null;
    _previousEscape = false;
    _pendingSurrogate = '';
    materializedSequenceCodeUnits = 0;
  }

  /// Adapts the next chunk of remote output.
  String add({required String input}) {
    if (input.isEmpty) {
      return input;
    }
    final combinedInput = _pendingSurrogate.isEmpty
        ? input
        : _pendingSurrogate + input;
    _pendingSurrogate = '';

    final length = combinedInput.length;
    // Zero-allocation fast path when no escape sequence is in flight and the
    // chunk contains no ESC byte.
    if (_state == null && !combinedInput.contains('\x1b')) {
      final lastCodeUnit = combinedInput.codeUnitAt(length - 1);
      if (lastCodeUnit >= 0xD800 && lastCodeUnit <= 0xDBFF) {
        _pendingSurrogate = combinedInput.substring(length - 1);
        return combinedInput.substring(0, length - 1);
      }
      return combinedInput;
    }

    // Lazily allocate StringBuffer only if a sequence is split across chunks,
    // dropped (`CSI > ... m`), or a trailing surrogate must be withheld.
    StringBuffer? output;
    var emitStart = 0;
    var cursor = 0;
    while (cursor < length) {
      if (_state != null) {
        final start = cursor;
        while (cursor < length && _state != null) {
          _scanSequenceCodeUnit(combinedInput.codeUnitAt(cursor++));
        }
        _sequence.write(combinedInput.substring(start, cursor));
        if (_state != null) {
          emitStart = length;
          break;
        }
        final sequence = _sequence.toString();
        materializedSequenceCodeUnits += sequence.length;
        _sequence.clear();
        output ??= StringBuffer();
        if (!_shouldDropTerminalOutputSequenceForXterm(sequence)) {
          output.write(sequence);
        }
        emitStart = cursor;
        continue;
      }

      final nextEscape = combinedInput.indexOf('\x1b', cursor);
      if (nextEscape < 0) {
        final lastCodeUnit = combinedInput.codeUnitAt(length - 1);
        if (lastCodeUnit >= 0xD800 && lastCodeUnit <= 0xDBFF) {
          output ??= StringBuffer();
          if (length - 1 > emitStart) {
            output.write(combinedInput.substring(emitStart, length - 1));
          }
          _pendingSurrogate = combinedInput.substring(length - 1);
          emitStart = length;
        }
        break;
      }

      // Scan the escape sequence in-place without copying into `_sequence`
      // unless it remains incomplete at the end of `combinedInput`.
      final seqStart = nextEscape;
      cursor = seqStart + 1;
      _state = _TerminalSequenceState.escape;
      while (cursor < length && _state != null) {
        _scanSequenceCodeUnit(combinedInput.codeUnitAt(cursor++));
      }
      if (_state != null) {
        // Sequence is split across chunks: flush everything before it and
        // buffer only the partial sequence.
        output ??= StringBuffer();
        if (seqStart > emitStart) {
          output.write(combinedInput.substring(emitStart, seqStart));
        }
        _sequence.write(combinedInput.substring(seqStart, cursor));
        emitStart = length;
        break;
      }

      // Sequence completed within `combinedInput`.
      materializedSequenceCodeUnits += cursor - seqStart;
      if (_shouldDropTerminalOutputSequenceSliceForXterm(
        combinedInput,
        seqStart,
        cursor,
      )) {
        output ??= StringBuffer();
        if (seqStart > emitStart) {
          output.write(combinedInput.substring(emitStart, seqStart));
        }
        emitStart = cursor;
      }
    }

    if (output == null) {
      return emitStart == 0 ? combinedInput : '';
    }
    if (emitStart < length) {
      output.write(combinedInput.substring(emitStart));
    }
    return output.toString();
  }

  void _scanSequenceCodeUnit(int codeUnit) {
    // CAN and SUB cancel any sequence, as they do in the terminal's parser;
    // holding on would keep the text after them back until a later BEL or ST.
    if (codeUnit == _terminalCancelCodeUnit ||
        codeUnit == _terminalSubstituteCodeUnit) {
      _state = null;
      return;
    }
    switch (_state!) {
      case _TerminalSequenceState.escape:
        switch (codeUnit) {
          case _terminalCsiIntroducerCodeUnit:
            _state = _TerminalSequenceState.csi;
          case _terminalDcsIntroducerCodeUnit:
          case _terminalOscIntroducerCodeUnit:
          case _terminalSosIntroducerCodeUnit:
          case _terminalPmIntroducerCodeUnit:
          case _terminalApcIntroducerCodeUnit:
            _state = _TerminalSequenceState.string;
            _previousEscape = false;
          default:
            _state = _isTerminalEscapeIntermediate(codeUnit)
                ? _TerminalSequenceState.intermediate
                : null;
        }
      case _TerminalSequenceState.csi:
        if (codeUnit >= 0x40 && codeUnit <= 0x7E) _state = null;
      case _TerminalSequenceState.string:
        if (codeUnit == _terminalBellCodeUnit ||
            (_previousEscape &&
                codeUnit == _terminalStringTerminatorCodeUnit)) {
          _state = null;
        } else if (_previousEscape) {
          // ESC and anything but `\` ends the string unfinished and starts an
          // escape sequence, as in the terminal's parser; holding on would
          // keep the text after it back until a later BEL or ST.
          _previousEscape = false;
          _state = _TerminalSequenceState.escape;
          _scanSequenceCodeUnit(codeUnit);
          return;
        }
        _previousEscape = codeUnit == _terminalEscapeCodeUnit;
      case _TerminalSequenceState.intermediate:
        if (!_isTerminalEscapeIntermediate(codeUnit)) _state = null;
    }
  }
}

enum _TerminalSequenceState { escape, csi, string, intermediate }

final _terminalWindowQueryPattern = RegExp(r'\x1b\[([0-9;?]*)t');
final _terminalThemeModeQueryPattern = RegExp(r'\x1b\[\?996n');
final _terminalControlQueryPrefixPattern = RegExp(r'^\x1b(?:$|\[[0-9;?\$]*)$');
final _terminalPrivateModeSetResetPattern = RegExp(r'\x1b\[\?([0-9;]+)([hl])');
final _terminalOscOrDcsSequencePattern = RegExp(
  r'\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|P[^\x1b]*\x1b\\)',
);

String? _buildTerminalWindowQueryResponse(
  String primaryParam,
  TerminalWindowMetrics? metrics,
) {
  if (!_hasValidTerminalWindowMetrics(metrics)) {
    return null;
  }

  final validMetrics = metrics!;
  switch (primaryParam) {
    case '14':
      return '\x1b[4;${validMetrics.pixelHeight};${validMetrics.pixelWidth}t';
    case '16':
      final cellWidth = (validMetrics.pixelWidth / validMetrics.columns)
          .round();
      final cellHeight = (validMetrics.pixelHeight / validMetrics.rows).round();
      if (cellWidth < 1 || cellHeight < 1) {
        return null;
      }
      return '\x1b[6;$cellHeight;${cellWidth}t';
    default:
      return null;
  }
}

const _terminalEscape = '\x1b';
const _terminalEscapeCodeUnit = 0x1B;
const _terminalBellCodeUnit = 0x07;
const _terminalCancelCodeUnit = 0x18;
const _terminalSubstituteCodeUnit = 0x1A;
const _terminalCsiIntroducerCodeUnit = 0x5B;
const _terminalDcsIntroducerCodeUnit = 0x50;
const _terminalOscIntroducerCodeUnit = 0x5D;
const _terminalSosIntroducerCodeUnit = 0x58;
const _terminalPmIntroducerCodeUnit = 0x5E;
const _terminalApcIntroducerCodeUnit = 0x5F;
const _terminalStringTerminatorCodeUnit = 0x5C;
const _terminalPrivateMarkerCodeUnit = 0x3E;
const _terminalSelectGraphicRenditionFinalCodeUnit = 0x6D;
const _terminalTmuxPassthroughStart = '${_terminalEscape}Ptmux;';

bool _isTerminalEscapeIntermediate(int codeUnit) =>
    codeUnit >= 0x20 && codeUnit <= 0x2F;

bool _shouldDropTerminalOutputSequenceForXterm(String sequence) =>
    _shouldDropTerminalOutputSequenceSliceForXterm(
      sequence,
      0,
      sequence.length,
    );

bool _shouldDropTerminalOutputSequenceSliceForXterm(
  String input,
  int start,
  int end,
) {
  if (end - start < 4 ||
      input.codeUnitAt(start) != _terminalEscapeCodeUnit ||
      input.codeUnitAt(start + 1) != _terminalCsiIntroducerCodeUnit ||
      input.codeUnitAt(start + 2) != _terminalPrivateMarkerCodeUnit ||
      input.codeUnitAt(end - 1) !=
          _terminalSelectGraphicRenditionFinalCodeUnit) {
    return false;
  }

  for (var i = start + 3; i < end - 1; i++) {
    final c = input.codeUnitAt(i);
    if (!((c >= 0x30 && c <= 0x39) || c == 0x3B)) {
      return false;
    }
  }
  return true;
}

bool _hasValidTerminalWindowMetrics(TerminalWindowMetrics? metrics) =>
    metrics != null &&
    metrics.columns > 0 &&
    metrics.rows > 0 &&
    metrics.pixelWidth > 0 &&
    metrics.pixelHeight > 0;

String _terminalControlQueryPendingSuffix(String input) {
  // Retain a trailing partial control query so it can be completed by the next
  // slice. Scan back far enough to cover the longest supported query (a
  // multi-parameter mode report can exceed a short window); slicing terminal
  // output more finely makes such a split more reachable.
  const maxPendingQueryLength = 64;
  final windowStart = input.length > maxPendingQueryLength
      ? input.length - maxPendingQueryLength
      : 0;
  for (var index = input.length - 1; index >= windowStart; index -= 1) {
    if (input.codeUnitAt(index) != _terminalEscapeCodeUnit) {
      continue;
    }
    final suffix = input.substring(index);
    return _terminalControlQueryPrefixPattern.hasMatch(suffix) ? suffix : '';
  }
  return '';
}

/// Connection state for an SSH session.
enum SshConnectionState {
  /// Not connected.
  disconnected,

  /// Connecting to host.
  connecting,

  /// Authenticating with host.
  authenticating,

  /// Connected and authenticated.
  connected,

  /// Connection error occurred.
  error,

  /// Reconnecting after disconnect.
  reconnecting,
}

/// Shell integration state reported through terminal metadata sequences.
enum TerminalShellStatus {
  /// The shell is displaying a prompt and ready for the next command.
  prompt,

  /// The user is composing or editing the current command line.
  editingCommand,

  /// A submitted command is currently running.
  runningCommand,
}

/// Parses an OSC 7 working-directory URI from private terminal metadata.
Uri? parseTerminalWorkingDirectoryUri(List<String> args) {
  if (args.isEmpty) {
    return null;
  }

  final candidate = args.join(';').trim();
  if (candidate.isEmpty) {
    return null;
  }

  final uri = Uri.tryParse(candidate);
  if (uri == null || !uri.hasScheme) {
    return null;
  }

  return uri;
}

/// Parses working-directory metadata used by OSC 9;9, OSC 633, and OSC 1337.
///
/// These protocols commonly send a native path instead of OSC 7's file URI.
/// Absolute POSIX and Windows paths are normalized to file URIs so downstream
/// session discovery can use one representation on every platform.
Uri? parseTerminalWorkingDirectoryValue(String value, {String? remoteHost}) {
  final candidate = value.trim();
  if (candidate.isEmpty || candidate.length > 4096) {
    return null;
  }

  final uri = Uri.tryParse(candidate);
  if (uri != null && uri.hasScheme && uri.scheme.toLowerCase() == 'file') {
    return uri;
  }

  final isWindowsPath = RegExp(r'^[A-Za-z]:[\\/]').hasMatch(candidate);
  if (!candidate.startsWith('/') && !isWindowsPath) {
    return null;
  }
  final pathUri = Uri.file(candidate, windows: isWindowsPath);
  final host = remoteHost?.trim() ?? '';
  if (host.isEmpty) {
    return pathUri;
  }
  return pathUri.replace(host: host);
}

/// Extracts working-directory metadata from supported shell OSC extensions.
Uri? parseTerminalShellWorkingDirectoryOsc(
  String code,
  List<String> args, {
  String? remoteHost,
}) {
  String? value;
  if (code == '9' && args.firstOrNull?.trim() == '9' && args.length > 1) {
    value = args.skip(1).join(';');
  } else if (code == '633' && args.firstOrNull == 'P') {
    final propertyIndex = args.indexWhere((arg) => arg.startsWith('Cwd='));
    if (propertyIndex >= 0) {
      value = args[propertyIndex].substring('Cwd='.length);
    }
  } else if (code == '1337' &&
      (args.firstOrNull?.startsWith('CurrentDir=') ?? false)) {
    value = [
      args.first.substring('CurrentDir='.length),
      ...args.skip(1),
    ].join(';');
  }
  return value == null
      ? null
      : parseTerminalWorkingDirectoryValue(value, remoteHost: remoteHost);
}

/// Extracts the hostname from iTerm2's `OSC 1337;RemoteHost=user@host`.
String? parseTerminalReportedRemoteHost(List<String> args) {
  if (args.isEmpty || !args.first.startsWith('RemoteHost=')) {
    return null;
  }
  final candidate = [
    args.first.substring('RemoteHost='.length),
    ...args.skip(1),
  ].join(';').trim();
  if (candidate.isEmpty || candidate.length > 1024) {
    return null;
  }
  final uri = Uri.tryParse('ssh://$candidate');
  final host = uri?.host.trim() ?? '';
  return host.isEmpty ? null : host;
}

/// Resolves the decoded directory path from a terminal working-directory URI.
String? resolveTerminalWorkingDirectoryPath(Uri? workingDirectory) {
  if (workingDirectory == null) {
    return null;
  }

  final decodedPath = () {
    try {
      return Uri.decodeComponent(workingDirectory.path).trim();
    } on FormatException {
      return workingDirectory.path.trim();
    }
  }();
  if (decodedPath.isNotEmpty) {
    return decodedPath;
  }

  final fallback = workingDirectory.toString().trim();
  return fallback.isEmpty ? null : fallback;
}

/// Formats a terminal working-directory URI for compact UI display.
String? formatTerminalWorkingDirectoryLabel(Uri? workingDirectory) {
  final path = resolveTerminalWorkingDirectoryPath(workingDirectory);
  if (path == null) {
    return null;
  }

  final host = workingDirectory?.host.trim() ?? '';
  return host.isEmpty ? path : '$host:$path';
}

/// Applies an OSC 133 shell integration update to the current shell state.
({TerminalShellStatus? status, int? lastExitCode})
applyTerminalShellIntegrationOsc(
  List<String> args, {
  required TerminalShellStatus? previousStatus,
  required int? previousExitCode,
}) {
  if (args.isEmpty) {
    return (status: previousStatus, lastExitCode: previousExitCode);
  }

  switch (args.first) {
    case 'A':
      return (
        status: TerminalShellStatus.prompt,
        lastExitCode: previousExitCode,
      );
    // `I` is input too: OSC 133's input to the end of the line, and the end
    // of a right prompt in OSC 633. MonkeyMux replays end on it.
    case 'B':
    case 'I':
      return (status: TerminalShellStatus.editingCommand, lastExitCode: null);
    case 'C':
      return (status: TerminalShellStatus.runningCommand, lastExitCode: null);
    case 'D':
      return (
        status: TerminalShellStatus.prompt,
        lastExitCode: args.length > 1
            ? int.tryParse(args[1]) ?? previousExitCode
            : previousExitCode,
      );
    default:
      return (status: previousStatus, lastExitCode: previousExitCode);
  }
}

/// Formats a shell integration state for compact UI display.
String? describeTerminalShellStatus(
  TerminalShellStatus? status, {
  int? lastExitCode,
}) {
  final exitLabel = lastExitCode != null && lastExitCode != 0
      ? 'Exit $lastExitCode'
      : null;

  switch (status) {
    case TerminalShellStatus.prompt:
      return exitLabel ?? 'Prompt';
    case TerminalShellStatus.editingCommand:
      return 'Editing command';
    case TerminalShellStatus.runningCommand:
      return 'Running command';
    case null:
      return exitLabel;
  }
}

/// Configuration for an SSH connection.
class SshConnectionConfig {
  /// Creates a new [SshConnectionConfig].
  const SshConnectionConfig({
    required this.hostname,
    required this.port,
    required this.username,
    this.hostLabel,
    this.requirePostQuantum = false,
    this.password,
    this.privateKey,
    this.passphrase,
    this.identityKeys,
    this.jumpHost,
    this.agentForwarding,
    this.keepAliveInterval = const Duration(seconds: 30),
    this.connectionTimeout = const Duration(seconds: 30),
  });

  /// Creates config from a Host entity.
  factory SshConnectionConfig.fromHost(
    Host host, {
    SshKey? key,
    List<SshKey>? identityKeys,
    SshConnectionConfig? jumpHostConfig,
    SshAgentForwarding? agentForwarding,
  }) => SshConnectionConfig(
    hostname: host.hostname,
    hostLabel: host.label,
    requirePostQuantum: host.requirePostQuantum,
    port: host.port,
    username: host.username,
    password: host.requirePostQuantum ? null : host.password,
    privateKey: key?.privateKey,
    passphrase: key?.passphrase,
    identityKeys: identityKeys,
    jumpHost: jumpHostConfig,
    agentForwarding: agentForwarding,
  );

  // Also compare resolved credentials and each actual jump. A saved host can
  // change route (for example on Wi-Fi) while an earlier project stays open.
  bool _sameTransport(SshConnectionConfig other) =>
      hostname == other.hostname &&
      port == other.port &&
      username == other.username &&
      requirePostQuantum == other.requirePostQuantum &&
      password == other.password &&
      privateKey == other.privateKey &&
      passphrase == other.passphrase &&
      _sameIdentities(other) &&
      (agentForwarding == null) == (other.agentForwarding == null) &&
      (jumpHost == null
          ? other.jumpHost == null
          : other.jumpHost != null &&
                jumpHost!._sameTransport(other.jumpHost!));

  // Match the ordered authentication inputs used by _parseIdentities.
  // Key labels and other database metadata do not affect authentication.
  bool _sameIdentities(SshConnectionConfig other) {
    final keys = identityKeys ?? const <SshKey>[];
    final candidates = other.identityKeys ?? const <SshKey>[];
    if (keys.length != candidates.length) return false;
    for (var i = 0; i < keys.length; i++) {
      if (keys[i].privateKey != candidates[i].privateKey ||
          keys[i].passphrase != candidates[i].passphrase) {
        return false;
      }
    }
    return true;
  }

  /// Hostname or IP address.
  final String hostname;

  /// Display name at connection time for views such as the file browser.
  /// Never used to identify the server or in diagnostics.
  final String? hostLabel;

  /// SSH port.
  final int port;

  /// Username for authentication.
  final String username;

  /// Require hybrid key exchange, server verification and user signatures.
  final bool requirePostQuantum;

  /// Password for authentication (if using password auth).
  final String? password;

  /// Private key content (if using key auth).
  final String? privateKey;

  /// Passphrase for private key (if encrypted).
  final String? passphrase;

  /// Candidate keys to try automatically, hybrid first and then by ID.
  final List<SshKey>? identityKeys;

  /// Jump host configuration for proxy connections.
  final SshConnectionConfig? jumpHost;

  /// Serves the app's keys to this endpoint over SSH agent forwarding; null
  /// when forwarding is off. Never set on a jump host.
  final SshAgentForwarding? agentForwarding;

  /// How long a silent connection waits before it is probed, twice as long
  /// while the app is off screen. Each probe wakes the radio for several
  /// seconds.
  final Duration keepAliveInterval;

  /// Connection timeout.
  final Duration connectionTimeout;
}

/// Result of an SSH connection attempt.
class SshConnectionResult {
  /// Creates a new [SshConnectionResult].
  const SshConnectionResult({
    required this.success,
    this.error,
    this.client,
    this.connectionId,
    this.restoredSiblings = const [],
    this.promotedProjectIds = const [],
    this.reusedConnection = false,
    Future<void> Function()? releaseSession,
    this.cancelled = false,
    this.unreachable = false,
    this.dependentClients = const <SSHClient>[],
    this.hostKeyFingerprint,
  }) : _releaseSession = releaseSession;

  /// A result describing a connection attempt the user cancelled.
  const SshConnectionResult.userCancelled({this.error = 'Connection cancelled'})
    : success = false,
      client = null,
      connectionId = null,
      restoredSiblings = const [],
      promotedProjectIds = const [],
      reusedConnection = false,
      _releaseSession = null,
      cancelled = true,
      unreachable = false,
      hostKeyFingerprint = null,
      dependentClients = const <SSHClient>[];

  final Future<void> Function()? _releaseSession;

  /// Whether connection was successful.
  final bool success;

  /// Whether the attempt stopped because the user cancelled it.
  final bool cancelled;

  /// Whether the attempt failed because the server, or a jump host on the way,
  /// could not be reached or stopped answering. A later attempt may succeed
  /// without any change to the host's settings.
  final bool unreachable;

  /// Error message if connection failed.
  final String? error;

  /// The SSH client if connected.
  final SSHClient? client;

  /// The active connection ID when a session is available.
  final int? connectionId;

  /// Other logical project sessions created by the same silent startup login.
  final List<int> restoredSiblings;

  /// Existing sessions that adopted a matching project on the shared transport.
  final List<int> promotedProjectIds;

  /// Whether an existing connection was reused.
  final bool reusedConnection;

  /// Additional SSH clients that must be closed with [client].
  final List<SSHClient> dependentClients;

  /// Fingerprint of the host key that [client] was verified with.
  final String? hostKeyFingerprint;

  /// Releases this session, closing its transport when the last user leaves.
  Future<void> closeAll() =>
      _releaseSession?.call() ?? _closeSshClients(client, dependentClients);
}

/// Owns one authenticated SSH connection, including all jump clients.
/// Shells, SFTP channels and MonkeyMux client IDs stay on each SshSession.
class _ProjectTransport {
  _ProjectTransport(this.result, this.config, this.execQueueId);

  // Reserve the first logical ID for the lifetime of this transport. IDs are
  // allocated monotonically, so the queue survives closing the first project.
  final int execQueueId;
  final SshConnectionConfig config;
  final SshConnectionResult result;
  int owners = 0;

  Future<void> release() async {
    if (--owners == 0) await result.closeAll();
  }
}

/// Maximum time to wait for graceful `SSHClient.close()` before forcing socket
/// destruction so a half-open or dead peer cannot hang session teardown.
const _sshClientCloseTimeout = Duration(seconds: 1);

Future<void> _closeSshClients(
  SSHClient? client,
  List<SSHClient> dependentClients,
) async {
  Future<void> closeClient(SSHClient client) async {
    try {
      final closing = client.close();
      await closing.timeout(
        _sshClientCloseTimeout,
        onTimeout: () {
          // Consume any late error on the abandoned close future, then tear
          // down the socket immediately so teardown never hangs on a dead peer.
          closing.then<void>((_) {}, onError: (Object _, StackTrace _) {});
          SSHClient.destroySocket(client);
        },
      );
    } on SSHStateError catch (error, stackTrace) {
      if (!isExpectedSshChannelTeardownError(error, stackTrace)) rethrow;
      DiagnosticsLogService.instance.debug(
        'ssh.session',
        'client_already_disconnected',
        fields: {'errorType': error.runtimeType},
      );
    } on SocketException catch (error) {
      DiagnosticsLogService.instance.debug(
        'ssh.session',
        'client_close_socket_error',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  try {
    if (client != null) await closeClient(client);
  } finally {
    await Future.wait(dependentClients.map(closeClient));
  }
}

/// Thrown when a saved jump host chain is longer than a connection follows.
class JumpHostChainTooLongException implements Exception {
  /// Creates the exception for a chain over [maxHops] hops.
  const JumpHostChainTooLongException(this.maxHops);

  /// Most jump hosts a connection follows.
  final int maxHops;

  /// User-facing explanation.
  String get message =>
      'This host’s jump hosts chain through more than $maxHops hops. '
      'Shorten the chain in host settings.';

  @override
  String toString() => message;
}

class _JumpHostLoop implements Exception {
  const _JumpHostLoop();
}

/// Per-connection state shared while resolving a jump host chain.
class _JumpChainContext {
  _JumpChainContext({
    required this.originHostId,
    required this.loadAutoKeys,
    required this.setPhase,
    this.onProgress,
  });

  final int originHostId;
  final Future<List<SshKey>?> Function() loadAutoKeys;
  final void Function(String phase) setPhase;
  final ConnectionProgressCallback? onProgress;
  ({
    WifiPermissionStatus permission,
    String? ssid,
    bool timedOut,
    bool channelMissing,
  })?
  wifiState;
}

/// Thrown when an in-flight SSH connection attempt is cancelled by the user.
class SshConnectionCancelledException implements Exception {
  /// Creates an [SshConnectionCancelledException].
  const SshConnectionCancelledException([
    this.message = 'Connection cancelled',
  ]);

  /// Human-readable description of the cancellation.
  final String message;

  @override
  String toString() => message;
}

enum _ForwardingHold { link, share }

/// Cooperative cancellation signal for a single SSH connection attempt.
///
/// Computes an opaque identity digest for [host] so unexpected-close recovery
/// never reconnects to a different server after a host edit, deletion, or
/// replacement.
String computeOpenHostRestoreIdentity(Host host) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          host.id,
          host.createdAt.millisecondsSinceEpoch,
          host.hostname,
          host.port,
          host.username,
          host.keyId,
          host.jumpHostId,
          if (host.requirePostQuantum) true,
        ]),
      ),
    )
    .toString();

/// Match only a currently configured project. Recovery settings never contain
/// a project name or directory, and theme edits leave this identity intact.
String projectRestoreIdentity(HostProject project, RemoteMuxBackend? backend) =>
    sha256
        .convert(
          utf8.encode(
            jsonEncode([
              backend?.storageValue,
              project.name,
              project.directory,
            ]),
          ),
        )
        .toString();

/// A token is single-use: once [cancel] is called it stays cancelled. Long
/// waits inside [SshService.connect] race against [cancelled] so a stalled
/// attempt can be abandoned immediately instead of waiting for its timeout.
class SshConnectionCancellationToken {
  /// Creates a single-use token for one connection attempt.
  SshConnectionCancellationToken({
    bool deferAutomaticForwarding = false,
    this.allowInteractivePrompts = true,
    this.projectName,
    this.expectedHostIdentity,
    this.isAutoRestore = false,
  }) : pacer = null,
       restoreProjects = const {},
       _hold = deferAutomaticForwarding ? _ForwardingHold.share : null;

  /// A link grants permission to connect without starting saved forwards.
  SshConnectionCancellationToken.forLink()
    : _hold = _ForwardingHold.link,
      allowInteractivePrompts = true,
      projectName = null,
      restoreProjects = const {},
      expectedHostIdentity = null,
      pacer = null,
      isAutoRestore = false;

  /// Creates a token for silently bringing back a host after an unexpected
  /// close or a connection that was lost while the app was away.
  SshConnectionCancellationToken.forAutoRestore({
    required String this.expectedHostIdentity,
    this.restoreProjects = const {},
    this.pacer,
  }) : _hold = null,
       allowInteractivePrompts = false,
       projectName = null,
       isAutoRestore = true;

  final _ForwardingHold? _hold;

  /// Opaque project identities from an unexpected-close snapshot.
  final Set<String> restoreProjects;

  /// Selection of a saved host project. Only project opens
  /// participate in pooling, leaving other connection attempts independent.
  final String? projectName;

  /// Whether this attempt may open interactive UI prompts (host key trust or
  /// interactive authentication). Bringing back open hosts disables this so it
  /// never interrupts the user with modal dialogs.
  final bool allowInteractivePrompts;

  /// Optional expected identity digest from [computeOpenHostRestoreIdentity].
  /// When set, [SshService.connectToHost] aborts before opening any socket if
  /// the loaded host row no longer matches.
  final String? expectedHostIdentity;

  /// Makes this attempt wait for others that run beside it.
  final SshConnectionPacer? pacer;

  /// Whether this attempt brings back a connection that was open before,
  /// without attaching a terminal to it.
  final bool isAutoRestore;

  /// A new connection needs a separate decision to start forwarding.
  /// Reusing a connection never changes its configuration.
  bool get deferAutomaticForwarding => _hold != null;

  // The notifier can retain progress ownership without retaining the token
  // and its cancellation listeners.
  final Object _progressKey = Object();
  final Completer<void> _cancelled = Completer<void>();

  /// Whether cancellation has been requested.
  bool get isCancelled => _cancelled.isCompleted;

  /// Completes as soon as cancellation is requested.
  Future<void> get cancelled => _cancelled.future;

  /// Requests cancellation of the associated connection attempt.
  void cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  /// Throws [SshConnectionCancelledException] when already cancelled.
  void throwIfCancelled() {
    if (isCancelled) {
      throw const SshConnectionCancelledException();
    }
  }

  /// Completes with [operation] unless cancellation happens first.
  ///
  /// When cancellation wins the race the returned future fails with
  /// [SshConnectionCancelledException] and [onAbandonedValue] is invoked with
  /// the late result (if any) so orphaned sockets and clients can be closed.
  Future<T> guard<T>(
    Future<T> operation, {
    void Function(T value)? onAbandonedValue,
  }) {
    void abandon(T value) {
      if (onAbandonedValue == null) {
        return;
      }
      try {
        onAbandonedValue(value);
      } on Object catch (error) {
        if (error is! Exception && error is! SSHError) rethrow;
        DiagnosticsLogService.instance.debug(
          'ssh.connect',
          'cancel_cleanup_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    }

    if (isCancelled) {
      unawaited(operation.then(abandon, onError: (Object _, StackTrace _) {}));
      return Future<T>.error(
        const SshConnectionCancelledException(),
        StackTrace.current,
      );
    }

    final completer = Completer<T>();
    operation.then(
      (value) {
        if (completer.isCompleted) {
          abandon(value);
          return;
        }
        completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    unawaited(
      cancelled.then((_) {
        if (!completer.isCompleted) {
          completer.completeError(
            const SshConnectionCancelledException(),
            StackTrace.current,
          );
        }
      }),
    );
    return completer.future;
  }
}

/// Progress callback for long-running SSH connection attempts.
typedef ConnectionProgressCallback = void Function(
  ConnectionProgressUpdate update,
);

/// Connects a raw SSH socket for the requested host.
typedef SshSocketConnector = Future<SSHSocket> Function(
  String host,
  int port, {
  Duration? timeout,
});

/// Paces one of several connection attempts that run side by side.
///
/// The futures it returns must not fail.
abstract interface class SshConnectionPacer {
  /// Completes when the attempt may open its next socket, or a tunnel through
  /// a jump host it has signed in to. [server] is the address at the other end.
  Future<void> beforeSocket(String server);

  /// Completes when the handshake may start on the socket that [opening]
  /// opens. When [opening] fails there is no handshake.
  Future<void> beforeHandshake(Future<void> opening);
}

/// Creates an [SSHClient] for a prepared socket.
typedef SshClientFactory = SSHClient Function(
  SSHSocket socket, {
  required String username,
  SSHHostkeyVerifyHandler? onVerifyHostKey,
  SSHPasswordRequestHandler? onPasswordRequest,
  SSHUserInfoRequestHandler? onUserInfoRequest,
  List<SSHKeyPair>? identities,
  Duration? keepAliveInterval,
  bool requirePostQuantum,
});

/// Exposes the raw SSH host key bytes observed during the handshake.
abstract interface class HostKeySource {
  /// Completes with the raw SSH wire-format host key.
  Future<Uint8List> get hostKeyBytes;
}

/// A single progress update emitted while an SSH connection is being created.
class ConnectionProgressUpdate {
  /// Creates a [ConnectionProgressUpdate].
  const ConnectionProgressUpdate({required this.state, required this.message});

  /// The current connection phase.
  final SshConnectionState state;

  /// Human-readable status text for the current phase.
  final String message;
}

/// Host-level connection attempt state for live progress UI.
class ConnectionAttemptStatus {
  /// Creates a [ConnectionAttemptStatus].
  const ConnectionAttemptStatus({
    required this.hostId,
    required this.state,
    required this.latestMessage,
    required this.logLines,
    this.cancelRequested = false,
    this.cancelled = false,
    this.unreachable = false,
  });

  /// The host currently being connected.
  final int hostId;

  /// The latest known connection state.
  final SshConnectionState state;

  /// The newest status message shown to the user.
  final String latestMessage;

  /// Rolling log of recent connection progress messages.
  final List<String> logLines;

  /// Whether the user asked to abandon this attempt.
  final bool cancelRequested;

  /// Whether the attempt finished because the user cancelled it.
  final bool cancelled;

  /// Whether the attempt failed as [SshConnectionResult.unreachable] says.
  final bool unreachable;

  /// Whether a cancellation request is still being wound down.
  bool get isCancelling => cancelRequested && !cancelled && isInProgress;

  /// Whether the connection attempt is still actively progressing.
  bool get isInProgress =>
      state == SshConnectionState.connecting ||
      state == SshConnectionState.authenticating ||
      state == SshConnectionState.reconnecting;
}

/// Resolved password / keyboard-interactive handlers for a connection.
class _InteractiveAuthHandlers {
  const _InteractiveAuthHandlers({
    this.onPasswordRequest,
    this.onUserInfoRequest,
  });

  final SSHPasswordRequestHandler? onPasswordRequest;
  final SSHUserInfoRequestHandler? onUserInfoRequest;
}

/// Tracks the interactive authentication prompts of one connection attempt:
/// whether one is open, so the authentication timeout can pause while the
/// user types, and whether the last one was answered, so a connection the
/// server drops or stops answering while checking the answer can be retried
/// without asking the user to type the password again.
class _InteractiveAuthGate {
  int _activePrompts = 0;
  Completer<void>? _idle;
  bool _answeredLastPrompt = false;
  String? _typedPassword;
  String? _replayPassword;

  /// Invoked whenever a prompt opens or closes.
  void Function()? onActivityChanged;

  /// Whether at least one interactive prompt is currently awaiting input.
  bool get isPrompting => _activePrompts > 0;

  /// Whether the last password or keyboard-interactive request was answered
  /// rather than declined.
  bool get answeredLastPrompt => _answeredLastPrompt;

  /// Completes once no prompt is open.
  Future<void> get idle =>
      isPrompting ? (_idle ??= Completer<void>()).future : Future.value();

  /// Runs [action] while marking a prompt as active for its duration.
  Future<T> guard<T>(Future<T> Function() action) async {
    _activePrompts++;
    onActivityChanged?.call();
    try {
      return await action();
    } finally {
      _activePrompts--;
      if (_activePrompts == 0) {
        _idle?.complete();
        _idle = null;
      }
      onActivityChanged?.call();
    }
  }

  /// Records that a request was answered. [typedPassword] is a password the
  /// user typed, which [startRetry] offers to the next attempt.
  void recordAnswer({String? typedPassword}) {
    _answeredLastPrompt = true;
    if (typedPassword != null) {
      _typedPassword = typedPassword;
    }
  }

  /// Records that the user declined a request.
  void recordDeclined() => _answeredLastPrompt = false;

  /// Prepares to authenticate again on a new connection. The first password
  /// request of that attempt is answered with the password the user typed.
  void startRetry() {
    _answeredLastPrompt = false;
    _replayPassword = _typedPassword;
  }

  /// Returns the password saved by [startRetry], once.
  String? takeReplayPassword() {
    final password = _replayPassword;
    _replayPassword = null;
    return password;
  }

  /// Drops the typed password once it can no longer be needed. The client's
  /// auth callbacks keep this gate alive for as long as the connection.
  void forgetTypedPassword() {
    _typedPassword = null;
    _replayPassword = null;
  }
}

/// Service for managing SSH connections.
class SshService {
  /// Creates a new [SshService].
  SshService({
    this.hostRepository,
    this.keyRepository,
    this.knownHostsRepository,
    this.hostKeyPromptHandler,
    this.interactiveAuthPromptHandler,
    WifiNetworkService? wifiNetworkService,
    this.wifiPermissionTimeout = const Duration(seconds: 15),
    this.reconnectAfterDropWindow = const Duration(seconds: 45),
    this.reconnectAfterDropRetryDelay = const Duration(seconds: 2),
    this.onNonFatalError,
    SshSocketConnector? socketConnector,
    SshClientFactory? clientFactory,
    SshAgentForwardingResolver? agentForwardingResolver,
    SshAgentForwardingClientFactory? agentForwardingClientFactory,
    SshIdentityCache? identityCache,
  }) : _identityCache =
           identityCache ?? (SshIdentityCache()..setLocked(locked: true)),
       wifiNetworkService = wifiNetworkService ?? WifiNetworkService(),
       _socketConnector = socketConnector ?? _connectWithKeepAlive,
       _clientFactory = clientFactory ?? createSshClient,
       _agentForwardingResolver = agentForwardingResolver,
       _agentForwardingClientFactory =
           agentForwardingClientFactory ?? createSshClient;

  /// Number of key identities to try per SSH authentication attempt.
  ///
  /// Keeping this below common server `MaxAuthTries` defaults avoids
  /// "too many authentication failures" disconnects in Auto mode.
  static const _maxAutoKeysPerAttempt = 5;

  /// Most jump hosts followed for one connection, so a saved loop or a
  /// runaway chain cannot recurse forever.
  static const _maxJumpHostChainLength = 8;
  static const _hostKeyProbeSettleTimeout = Duration(seconds: 1);

  /// Host repository for looking up hosts.
  final HostRepository? hostRepository;

  /// Key repository for looking up keys.
  final KeyRepository? keyRepository;

  /// Repository for trusted SSH host keys.
  final KnownHostsRepository? knownHostsRepository;

  /// UI callback used for TOFU and changed-key prompts.
  final HostKeyPromptHandler? hostKeyPromptHandler;

  /// UI callback used to collect passwords / keyboard-interactive responses
  /// when the server issues a challenge and no stored credential answers it.
  final InteractiveAuthPromptHandler? interactiveAuthPromptHandler;

  /// Service used to read the current Wi-Fi SSID for jump host bypass.
  final WifiNetworkService wifiNetworkService;

  /// How long the jump host bypass waits for the location permission before
  /// connecting through the jump host. A prompt the user leaves open, or one
  /// the OS never answers, must not hold the connection.
  final Duration wifiPermissionTimeout;

  /// How long reconnecting after the server dropped the connection or stopped
  /// answering during sign-in keeps trying to reach it. A Mac unlocked over
  /// SSH after a restart (FileVault) restarts every process, sshd and its
  /// network included, and takes several seconds to accept connections again.
  final Duration reconnectAfterDropWindow;

  /// Pause between attempts to reach the server within
  /// [reconnectAfterDropWindow].
  final Duration reconnectAfterDropRetryDelay;

  /// Reports an error the connection recovered from but that points at a bug,
  /// such as the permissions channel never having been registered.
  final void Function(Object error, StackTrace stackTrace)? onNonFatalError;

  final SshIdentityCache _identityCache;
  final SshSocketConnector _socketConnector;
  final SshClientFactory _clientFactory;
  final SshAgentForwardingResolver? _agentForwardingResolver;
  final SshAgentForwardingClientFactory _agentForwardingClientFactory;

  final Map<int, SshSession> _sessions = {};
  int _nextConnectionId = 1;
  final _projectOpens = KeyedTaskGate<int>();

  // A project opened by name must pass the same checks as a new channel.
  // Prefer its live terminal over borrowing the first sibling's transport.
  ({SshSession session, bool resume})? _findProjectSession(
    Host host,
    HostProject project,
    String identity,
    SshConnectionConfig config,
  ) {
    SshSession? sibling;
    for (final session in _sessions.values) {
      if (session._projectTransport == null ||
          session.hostId != host.id ||
          session.connectedHostIdentity != identity ||
          session.isClosing ||
          session._transportLost ||
          session._isClientClosed ||
          session.clipboardAccessSuspended ||
          !session.config._sameTransport(config)) {
        continue;
      }
      final assigned = session.project;
      if (assigned == null) {
        if (session.isUnclaimedRestore) {
          sibling = session;
        } else if (session._canShareWithProjects) {
          if (host.projectBackend != null &&
              session.remoteMuxBackend == host.projectBackend &&
              session.remoteMuxSessionName == project.name) {
            return (session: session, resume: true);
          }
          sibling ??= session;
        }
        continue;
      }
      final name = assigned.resumeName(
        hostBackend: host.projectBackend,
        projectBackend: session.projectBackend,
        attachedBackend: session.remoteMuxBackend,
        workspace: session.remoteMuxSessionName,
      );
      if (name == project.name &&
          (host.projectBackend != null ||
              assigned.directory == project.directory)) {
        return (session: session, resume: true);
      }
      sibling ??= session;
    }
    return sibling == null ? null : (session: sibling, resume: false);
  }

  /// Get all active sessions.
  Map<int, SshSession> get sessions => Map.unmodifiable(_sessions);

  /// All active session instances.
  Iterable<SshSession> get allSessions => _sessions.values;

  /// Connect to a host by ID.
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    Future<SshConnectionResult> open() => _openHost(
      hostId,
      onProgress: onProgress,
      useHostThemeOverrides: useHostThemeOverrides,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken == null ||
        (cancellationToken.projectName == null &&
            !cancellationToken.isAutoRestore) ||
        cancellationToken.deferAutomaticForwarding) {
      return open();
    }
    // Concurrent opens must see the first registered session. A cancelled
    // waiter returns immediately and never starts a handshake when dequeued.
    try {
      return await cancellationToken.guard(
        _projectOpens.run(hostId, open),
        onAbandonedValue: (result) {
          if (result.connectionId case final id?
              when !result.reusedConnection) {
            for (final owned in [id, ...result.restoredSiblings]) {
              unawaited(disconnect(owned));
            }
          }
        },
      );
    } on SshConnectionCancelledException {
      return const SshConnectionResult.userCancelled();
    }
  }

  Future<SshConnectionResult> _openHost(
    int hostId, {
    required ConnectionProgressCallback? onProgress,
    required bool useHostThemeOverrides,
    required SshConnectionCancellationToken? cancellationToken,
  }) async {
    var preflightPhase = 'start';
    DiagnosticsLogService.instance.info(
      'ssh.connect',
      'connect_to_host_start',
      fields: {'hostId': hostId},
    );
    try {
      cancellationToken?.throwIfCancelled();
      if (hostRepository == null) {
        DiagnosticsLogService.instance.warning(
          'ssh.connect',
          'connect_to_host_unavailable',
          fields: {'hostId': hostId, 'reason': 'missing_host_repository'},
        );
        return const SshConnectionResult(
          success: false,
          error: 'Host repository not available',
        );
      }

      preflightPhase = 'load_host';
      final host = await hostRepository!.getById(hostId);
      if (host == null) {
        DiagnosticsLogService.instance.warning(
          'ssh.connect',
          'connect_to_host_missing_host',
          fields: {'hostId': hostId},
        );
        return const SshConnectionResult(
          success: false,
          error: 'Host not found',
        );
      }
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'connect_to_host_loaded_host',
        fields: {
          'hostId': hostId,
          'hasPassword': host.password != null,
          'hasKeyId': host.keyId != null,
          'hasJumpHost': host.jumpHostId != null,
        },
      );

      final name = cancellationToken?.projectName;
      final requested = cancellationToken?.restoreProjects ?? const <String>{};
      final restored = [
        if (requested.isNotEmpty)
          for (final entry in host.projects)
            if (requested.contains(
              projectRestoreIdentity(entry, host.projectBackend),
            ))
              entry,
      ];
      var project = name != null && !cancellationToken!.deferAutomaticForwarding
          ? host.projects.where((entry) => entry.name == name).firstOrNull
          : restored.firstOrNull;
      if ((name != null || requested.isNotEmpty) && project == null) {
        return const SshConnectionResult(
          success: false,
          error: missingProjectMessage,
        );
      }

      if (isAppReviewDemoHost(host)) {
        if (cancellationToken?.expectedHostIdentity != null) {
          return const SshConnectionResult(
            success: false,
            error: 'Host configuration changed',
          );
        }
        return await _connectToAppReviewDemoHost(
          host,
          useHostThemeOverrides: useHostThemeOverrides,
          onProgress: onProgress,
          cancellationToken: cancellationToken,
        );
      }

      final connectedHostIdentity = computeOpenHostRestoreIdentity(host);
      final expectedHostIdentity = cancellationToken?.expectedHostIdentity;
      if (expectedHostIdentity != null &&
          connectedHostIdentity != expectedHostIdentity) {
        DiagnosticsLogService.instance.warning(
          'ssh.connect',
          'connect_to_host_identity_mismatch',
          fields: {'hostId': hostId},
        );
        return const SshConnectionResult(
          success: false,
          error: 'Host configuration changed',
        );
      }

      List<SshKey>? cachedAutoKeys;
      var didLoadAutoKeys = false;
      Future<List<SshKey>?> loadAutoKeys() async {
        if (didLoadAutoKeys) {
          return cachedAutoKeys;
        }
        didLoadAutoKeys = true;
        preflightPhase = 'load_auto_keys';
        return cachedAutoKeys = await _loadAutoKeyIdentities(hostId);
      }

      // Get SSH key if explicitly selected, otherwise use auto keys.
      final (:key, :identityKeys) = await _resolveKeyCredentials(
        keyId: host.keyId,
        password: host.requirePostQuantum ? null : host.password,
        loadAutoKeys: loadAutoKeys,
        setPhase: (phase) => preflightPhase = phase,
        keyLoadPhase: 'load_host_key',
      );

      // Get jump host config if specified, unless the device is currently
      // connected to a Wi-Fi network on the host's skip list (in which case
      // the host is reachable directly). A jump host's own jump host is
      // followed too, so a ProxyJump chain connects hop by hop.
      final jumpHostConfig = await _resolveJumpHostChain(
        fromHostId: host.id,
        jumpHostId: host.jumpHostId,
        skipJumpHostOnSsids: host.skipJumpHostOnSsids,
        context: _JumpChainContext(
          originHostId: hostId,
          loadAutoKeys: loadAutoKeys,
          onProgress: onProgress,
          setPhase: (phase) => preflightPhase = phase,
        ),
      );

      preflightPhase = 'agent_forwarding';
      final resolvingForwarding = _agentForwardingResolver?.call(host);
      final agentForwarding = resolvingForwarding == null
          ? null
          : await (cancellationToken?.guard(resolvingForwarding) ??
                resolvingForwarding);

      preflightPhase = 'build_config';
      final config = SshConnectionConfig.fromHost(
        host,
        key: key,
        identityKeys: identityKeys,
        jumpHostConfig: jumpHostConfig,
        agentForwarding: agentForwarding,
      );

      preflightPhase = 'connect';
      cancellationToken?.throwIfCancelled();
      if (requested.isNotEmpty) {
        // A terminal may have brought back some of the projects already.
        int? open;
        restored.removeWhere((entry) {
          final live = _findProjectSession(
            host,
            entry,
            connectedHostIdentity,
            config,
          );
          if (live == null || !live.resume) return false;
          open ??= live.session.connectionId;
          return true;
        });
        if (restored.isEmpty) {
          return SshConnectionResult(
            success: true,
            connectionId: open,
            reusedConnection: true,
          );
        }
        project = restored.first;
      }
      // A legacy host-only recovery can leave a login unassigned.
      // Only project opens may claim it, under the per-host gate and
      // after checking the same identity and credentials as a shared login.
      final match = project == null
          ? null
          : _findProjectSession(host, project, connectedHostIdentity, config);
      final existing = match?.session;
      if (match != null && match.resume) {
        final promoted = <int>[];
        if (match.session.project == null &&
            match.session._canShareWithProjects &&
            project != null) {
          match.session._adoptProject(
            host,
            project,
            useHostThemeOverrides: useHostThemeOverrides,
          );
          promoted.add(match.session.connectionId);
        }
        // The caller borrows the existing session and owns no client to close.
        return SshConnectionResult(
          success: true,
          connectionId: match.session.connectionId,
          reusedConnection: true,
          promotedProjectIds: promoted,
        );
      }
      String? lightTheme(HostProject? entry) => useHostThemeOverrides
          ? entry?.themes.light ?? host.terminalThemeLightId
          : null;
      String? darkTheme(HostProject? entry) => useHostThemeOverrides
          ? entry?.themes.dark ?? host.terminalThemeDarkId
          : null;
      if (existing != null &&
          existing.isUnclaimedRestore &&
          project != null &&
          requested.isEmpty) {
        existing._assignRestoredProject(
          host,
          project,
          useHostThemeOverrides: useHostThemeOverrides,
        );
        return SshConnectionResult(
          success: true,
          connectionId: existing.connectionId,
          client: existing.client,
          dependentClients: existing.dependentClients,
          reusedConnection: true,
          releaseSession: () => disconnect(existing.connectionId),
        );
      }
      final canShareWithProjects =
          project == null &&
          !(cancellationToken?.deferAutomaticForwarding ?? false) &&
          host.supportsProjects &&
          host.projects.isEmpty;
      // A project can be added after an unassigned recovery or host login opens.
      final pool =
          project != null ||
          cancellationToken?.isAutoRestore == true ||
          canShareWithProjects;
      final shared = existing?._projectTransport;
      final result =
          shared?.result ??
          await connect(
            config,
            onProgress: onProgress,
            cancellationToken: cancellationToken,
          );

      if (result.success && result.client != null) {
        if (cancellationToken?.isCancelled ?? false) {
          // The user cancelled while the handshake was completing; drop the
          // freshly established clients instead of registering a session.
          if (shared == null) await result.closeAll();
          DiagnosticsLogService.instance.info(
            'ssh.connect',
            'connect_to_host_cancelled',
            fields: {'hostId': hostId, 'phase': 'post_connect'},
          );
          return const SshConnectionResult.userCancelled();
        }
        final transport =
            shared ??
            (pool
                ? _ProjectTransport(result, config, _nextConnectionId)
                : null);
        final promoted = <int>[];
        if (shared != null && host.projectBackend != null) {
          final takenNames = <String>{
            if (project != null) project.name,
            for (final session in _sessions.values)
              if (identical(session._projectTransport, shared) &&
                  session.project != null)
                session.project!.name,
          };
          for (final session in _sessions.values) {
            if (!identical(session._projectTransport, shared) ||
                session.isClosing ||
                session.project != null ||
                !session._canShareWithProjects ||
                session.remoteMuxBackend != host.projectBackend ||
                session.remoteMuxSessionName == null ||
                takenNames.contains(session.remoteMuxSessionName)) {
              continue;
            }
            final matched = host.projects
                .where((entry) => entry.name == session.remoteMuxSessionName)
                .firstOrNull;
            if (matched == null) continue;
            session._adoptProject(
              host,
              matched,
              useHostThemeOverrides: useHostThemeOverrides,
            );
            takenNames.add(matched.name);
            promoted.add(session.connectionId);
          }
        }
        int register(HostProject? entry) {
          final id = _nextConnectionId++;
          if (transport != null) transport.owners++;
          _sessions[id] = SshSession(
            connectionId: id,
            hostId: hostId,
            client: result.client!,
            config: transport?.config ?? config,
            dependentClients: result.dependentClients,
            hostKeyFingerprint: result.hostKeyFingerprint,
            terminalThemeLightId: lightTheme(entry),
            terminalThemeDarkId: darkTheme(entry),
            connectedHostIdentity: connectedHostIdentity,
            project: entry,
            projectBackend: entry == null ? null : host.projectBackend,
            isAutoRestored: cancellationToken?.isAutoRestore ?? false,
            canShareWithProjects: canShareWithProjects && entry == null,
          ).._projectTransport = transport;
          return id;
        }

        // Recovery provisions the logical sessions together on one login.
        // No remote shell or workspace starts until the user opens a project.
        final connectionId = register(project);
        final siblings = restored.skip(1).map(register).toList(growable: false);

        unawaited(_updateLastConnected(hostId));
        DiagnosticsLogService.instance.info(
          'ssh.connect',
          'connect_to_host_success',
          fields: {
            'hostId': hostId,
            'connectionId': connectionId,
            'usesJumpHost': config.jumpHost != null,
            'usesPassword': config.password != null,
            'identityCount': config.identityKeys?.length ?? 0,
            'agentForwarding': agentForwarding != null,
          },
        );
        return SshConnectionResult(
          success: true,
          client: result.client,
          connectionId: connectionId,
          restoredSiblings: siblings,
          promotedProjectIds: promoted,
          releaseSession: pool
              ? () async {
                  for (final id in [connectionId, ...siblings]) {
                    await disconnect(id);
                  }
                }
              : null,
          dependentClients: result.dependentClients,
        );
      }

      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'connect_to_host_failed',
        fields: {
          'hostId': hostId,
          'errorType': _diagnosticSshResultErrorKind(result.error),
        },
      );
      return result;
    } on SshConnectionCancelledException {
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'connect_to_host_cancelled',
        fields: {'hostId': hostId, 'phase': preflightPhase},
      );
      return const SshConnectionResult.userCancelled();
    } on JumpHostChainTooLongException catch (e) {
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'jump_host_chain_too_long',
        fields: {'hostId': hostId},
      );
      return SshConnectionResult(success: false, error: e.message);
    } on Exception catch (e) {
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'connect_to_host_preflight_failed',
        fields: {
          'hostId': hostId,
          'phase': preflightPhase,
          'errorType': e.runtimeType,
        },
      );
      return const SshConnectionResult(
        success: false,
        error:
            'Connection setup failed. Check saved credentials and try again.',
      );
    }
  }

  /// Resolves an explicit SSH key or falls back to auto keys when no password
  /// is configured, matching [connectToHost] for both target and jump hops.
  Future<({SshKey? key, List<SshKey>? identityKeys})> _resolveKeyCredentials({
    required int? keyId,
    required String? password,
    required Future<List<SshKey>?> Function() loadAutoKeys,
    required void Function(String phase) setPhase,
    required String keyLoadPhase,
  }) async {
    SshKey? key;
    List<SshKey>? identityKeys;
    if (keyId != null && keyRepository != null) {
      setPhase(keyLoadPhase);
      key = await keyRepository!.getById(keyId);
      if (keyRepository!.hasUnreadablePrivateKey(keyId) ||
          keyRepository!.hasUnreadablePassphrase(keyId)) {
        throw const FormatException('Unreadable SSH key secret');
      }
      if (key == null && password == null) {
        identityKeys = await loadAutoKeys();
      }
    } else if (password == null) {
      identityKeys = await loadAutoKeys();
    }
    return (key: key, identityKeys: identityKeys);
  }

  /// Loads the saved keys tried automatically for a host with no key or
  /// password, capped so servers don't drop the attempt for too many
  /// authentication failures.
  Future<List<SshKey>?> _loadAutoKeyIdentities(int? hostId) async {
    if (keyRepository == null) {
      return null;
    }
    final keyLoadResult = await keyRepository!.getAllDecryptable();
    if (keyLoadResult.unreadableCount > 0) {
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'auto_key_load_skipped_unreadable',
        fields: {
          'hostId': ?hostId,
          'unreadableCount': keyLoadResult.unreadableCount,
          'loadedCount': keyLoadResult.keys.length,
          'errorType': keyLoadResult.firstUnreadableErrorType,
        },
      );
    }
    final keys = keyLoadResult.keys
        .where(
          (key) =>
              !keyRepository!.hasUnreadablePrivateKey(key.id) &&
              !keyRepository!.hasUnreadablePassphrase(key.id),
        )
        .toList();
    if (keys.isEmpty) {
      return null;
    }
    // Prefer hybrid identities before applying the server lockout cap.
    // The actual parsed key type is checked separately for strict hosts.
    final hybrid = SSHHostkeyType.mlDsa44Ed25519.name;
    final sortedKeys = [...keys]
      ..sort((a, b) {
        if ((a.keyType == hybrid) != (b.keyType == hybrid)) {
          return a.keyType == hybrid ? -1 : 1;
        }
        return a.id.compareTo(b.id);
      });
    return sortedKeys.length > _maxAutoKeysPerAttempt
        ? sortedKeys.take(_maxAutoKeysPerAttempt).toList(growable: false)
        : sortedKeys;
  }

  /// Builds the [SshConnectionConfig] for Test Connection on a host that may
  /// not be saved yet, using the same key, auto-key, and jump-host chain
  /// resolution as [connectToHost].
  ///
  /// Throws [JumpHostChainTooLongException] for a jump-host chain longer than
  /// a connection follows, and [FormatException] when an explicitly selected
  /// SSH key cannot be decrypted.
  Future<SshConnectionConfig> buildTestConnectionConfig({
    required String hostname,
    required int port,
    required String username,
    String? password,
    int? keyId,
    int? jumpHostId,
    String? skipJumpHostOnSsids,
    int? fromHostId,
    bool requirePostQuantum = false,
  }) async {
    final effectivePassword = (password == null || password.isEmpty)
        ? null
        : password;
    List<SshKey>? cachedAutoKeys;
    var didLoadAutoKeys = false;
    Future<List<SshKey>?> loadAutoKeys() async {
      if (didLoadAutoKeys) {
        return cachedAutoKeys;
      }
      didLoadAutoKeys = true;
      return cachedAutoKeys = await _loadAutoKeyIdentities(fromHostId);
    }

    final (:key, :identityKeys) = await _resolveKeyCredentials(
      keyId: keyId,
      password: requirePostQuantum ? null : effectivePassword,
      loadAutoKeys: loadAutoKeys,
      setPhase: (_) {},
      keyLoadPhase: 'load_host_key',
    );

    final jumpHostConfig = jumpHostId == null
        ? null
        : await _resolveJumpHostChain(
            fromHostId: fromHostId,
            jumpHostId: jumpHostId,
            skipJumpHostOnSsids: skipJumpHostOnSsids,
            context: _JumpChainContext(
              originHostId: fromHostId ?? jumpHostId,
              loadAutoKeys: loadAutoKeys,
              setPhase: (_) {},
            ),
          );

    return SshConnectionConfig(
      hostname: hostname,
      port: port,
      username: username,
      password: requirePostQuantum ? null : effectivePassword,
      requirePostQuantum: requirePostQuantum,
      privateKey: key?.privateKey,
      passphrase: key?.passphrase,
      identityKeys: identityKeys,
      jumpHost: jumpHostConfig,
    );
  }

  /// Builds the jump host config a connection through [jumpHostId] uses,
  /// following that host's own jump hosts, for Test Connection on a host
  /// that isn't saved yet.
  ///
  /// Throws [JumpHostChainTooLongException] for a chain longer than a
  /// connection follows.
  ///
  /// Pass the edited host's [fromHostId] when it is already saved, so a loop
  /// back to it resolves the way a real connection would.
  Future<SshConnectionConfig?> buildJumpHostChainConfig(
    int jumpHostId, {
    int? fromHostId,
  }) {
    List<SshKey>? cachedAutoKeys;
    var didLoadAutoKeys = false;
    return _resolveJumpHostChain(
      fromHostId: fromHostId,
      jumpHostId: jumpHostId,
      skipJumpHostOnSsids: null,
      context: _JumpChainContext(
        originHostId: jumpHostId,
        loadAutoKeys: () async {
          if (!didLoadAutoKeys) {
            didLoadAutoKeys = true;
            cachedAutoKeys = await _loadAutoKeyIdentities(jumpHostId);
          }
          return cachedAutoKeys;
        },
        setPhase: (_) {},
      ),
    );
  }

  /// Resolves the jump host chain starting at [jumpHostId], the jump host of
  /// [fromHostId] (null for a host that isn't saved).
  ///
  /// A saved loop falls back to the single jump host the app used before it
  /// followed chains. A chain longer than [_maxJumpHostChainLength] throws
  /// [JumpHostChainTooLongException] rather than dialling a hop directly.
  Future<SshConnectionConfig?> _resolveJumpHostChain({
    required int? fromHostId,
    required int? jumpHostId,
    required String? skipJumpHostOnSsids,
    required _JumpChainContext context,
  }) async {
    // An unsaved host still counts as the first endpoint of the chain.
    final visited = {fromHostId ?? -1};
    try {
      return await _resolveJumpHop(
        jumpHostId: jumpHostId,
        skipJumpHostOnSsids: skipJumpHostOnSsids,
        visited: visited,
        context: context,
        followChain: true,
      );
    } on _JumpHostLoop {
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'jump_host_chain_loop',
        fields: {'hostId': context.originHostId},
      );
      return _resolveJumpHop(
        jumpHostId: jumpHostId,
        skipJumpHostOnSsids: skipJumpHostOnSsids,
        visited: visited,
        context: context,
        followChain: false,
      );
    }
  }

  Future<SshConnectionConfig?> _resolveJumpHop({
    required int? jumpHostId,
    required String? skipJumpHostOnSsids,
    required Set<int> visited,
    required _JumpChainContext context,
    required bool followChain,
  }) async {
    if (jumpHostId == null) {
      return null;
    }
    // The hop's own Wi-Fi bypass comes first: a jump it skips on this network
    // is never dialled, so it can't close a loop or lengthen the chain.
    if (skipJumpHostOnSsids != null && skipJumpHostOnSsids.isNotEmpty) {
      context.onProgress?.call(
        const ConnectionProgressUpdate(
          state: SshConnectionState.connecting,
          message: 'Checking Wi-Fi network for jump host bypass…',
        ),
      );
      context.setPhase('check_wifi_bypass');
      var state = context.wifiState;
      if (state == null) {
        var timedOut = false;
        var channelMissing = false;
        WifiPermissionStatus permission;
        try {
          permission = await wifiNetworkService.requestPermission().timeout(
            wifiPermissionTimeout,
            onTimeout: () {
              timedOut = true;
              return WifiPermissionStatus.denied;
            },
          );
        } on MissingPluginException catch (error, stackTrace) {
          // The permissions channel was never registered, a build bug.
          // Report it, but the jump host still works, so connect through it
          // instead of failing the connection.
          channelMissing = true;
          onNonFatalError?.call(error, stackTrace);
          permission = WifiPermissionStatus.denied;
        }
        state = context.wifiState = (
          permission: permission,
          ssid: permission == WifiPermissionStatus.granted
              ? await wifiNetworkService.getCurrentSsid()
              : null,
          timedOut: timedOut,
          channelMissing: channelMissing,
        );
      }
      var skipJumpHost = false;
      if (state.permission == WifiPermissionStatus.granted) {
        skipJumpHost = shouldSkipJumpHostForSsid(
          currentSsid: state.ssid,
          skipJumpHostOnSsids: skipJumpHostOnSsids,
        );
      } else {
        context.onProgress?.call(
          ConnectionProgressUpdate(
            state: SshConnectionState.connecting,
            message: state.timedOut
                ? 'Location permission check timed out. Using jump host…'
                : state.permission == WifiPermissionStatus.approximate
                ? 'Precise location is off. Using jump host…'
                : 'Wi-Fi permission denied. Using jump host…',
          ),
        );
      }
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'jump_host_ssid_check',
        fields: {
          'hostId': context.originHostId,
          'permissionStatus': state.permission.name,
          'permissionTimedOut': state.timedOut,
          'permissionChannelMissing': state.channelMissing,
          'hasCurrentSsid': state.ssid != null,
          'skipJumpHost': skipJumpHost,
        },
      );
      if (skipJumpHost) {
        return null;
      }
    }
    if (visited.contains(jumpHostId)) {
      if (followChain) throw const _JumpHostLoop();
      return null;
    }
    if (visited.length > _maxJumpHostChainLength) {
      throw const JumpHostChainTooLongException(_maxJumpHostChainLength);
    }
    context.setPhase('load_jump_host');
    final jumpHost = await hostRepository!.getById(jumpHostId);
    if (jumpHost == null) {
      return null;
    }
    final (
      key: jumpKey,
      identityKeys: jumpIdentityKeys,
    ) = await _resolveKeyCredentials(
      keyId: jumpHost.keyId,
      password: jumpHost.requirePostQuantum ? null : jumpHost.password,
      loadAutoKeys: context.loadAutoKeys,
      setPhase: context.setPhase,
      keyLoadPhase: 'load_jump_host_key',
    );
    final nextJumpHostConfig = followChain
        ? await _resolveJumpHop(
            jumpHostId: jumpHost.jumpHostId,
            skipJumpHostOnSsids: jumpHost.skipJumpHostOnSsids,
            visited: {...visited, jumpHostId},
            context: context,
            followChain: true,
          )
        : null;
    return SshConnectionConfig.fromHost(
      jumpHost,
      key: jumpKey,
      identityKeys: jumpIdentityKeys,
      jumpHostConfig: nextJumpHostConfig,
    );
  }

  Future<void> _updateLastConnected(int hostId) async {
    try {
      await hostRepository?.updateLastConnected(hostId);
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'last_connected_update_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
    }
  }

  Future<SshConnectionResult> _connectToAppReviewDemoHost(
    Host host, {
    required bool useHostThemeOverrides,
    ConnectionProgressCallback? onProgress,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    onProgress?.call(
      const ConnectionProgressUpdate(
        state: SshConnectionState.connecting,
        message: 'Starting local App Review demo session…',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (cancellationToken?.isCancelled ?? false) {
      return const SshConnectionResult.userCancelled();
    }
    onProgress?.call(
      const ConnectionProgressUpdate(
        state: SshConnectionState.authenticating,
        message: 'Preparing in-app demo shell…',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (cancellationToken?.isCancelled ?? false) {
      return const SshConnectionResult.userCancelled();
    }

    final config = SshConnectionConfig.fromHost(host);
    final client = _AppReviewDemoSshClient(host);
    final connectionId = _nextConnectionId++;
    _sessions[connectionId] = SshSession(
      connectionId: connectionId,
      hostId: host.id,
      client: client,
      config: config,
      terminalThemeLightId: useHostThemeOverrides
          ? host.terminalThemeLightId
          : null,
      terminalThemeDarkId: useHostThemeOverrides
          ? host.terminalThemeDarkId
          : null,
    );
    unawaited(_updateLastConnected(host.id));
    DiagnosticsLogService.instance.info(
      'ssh.connect',
      'app_review_demo_connected',
      fields: {'hostId': host.id, 'connectionId': connectionId},
    );
    return SshConnectionResult(
      success: true,
      client: client,
      connectionId: connectionId,
    );
  }

  /// Connect with a configuration.
  ///
  /// Pass a [cancellationToken] to allow the caller to abandon a stalled
  /// attempt; every long wait races the token so cancellation takes effect
  /// immediately instead of after [SshConnectionConfig.connectionTimeout].
  Future<SshConnectionResult> connect(
    SshConnectionConfig config, {
    ConnectionProgressCallback? onProgress,
    bool isJumpHost = false,
    SshConnectionCancellationToken? cancellationToken,
  }) => _connect(
    config,
    onProgress: onProgress,
    isJumpHost: isJumpHost,
    cancellationToken: cancellationToken,
  );

  /// [parsedIdentities] are [config]'s already-parsed identities, handed down
  /// by the jump-host recursion so each key is decrypted once per attempt.
  Future<SshConnectionResult> _connect(
    SshConnectionConfig config, {
    ConnectionProgressCallback? onProgress,
    bool isJumpHost = false,
    SshConnectionCancellationToken? cancellationToken,
    List<SSHKeyPair>? parsedIdentities,
  }) async {
    SSHClient? client;
    SSHSocket? unownedSocket;
    _InteractiveAuthGate? authGate;
    var connected = false;
    final dependentClients = <SSHClient>[];
    SSHClient? jumpClient;
    void report(SshConnectionState state, String message) {
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'progress',
        fields: {'state': state, 'isJumpHost': isJumpHost},
      );
      onProgress?.call(
        ConnectionProgressUpdate(state: state, message: message),
      );
    }

    Future<T> guard<T>(
      Future<T> operation, {
      void Function(T value)? onAbandonedValue,
    }) =>
        cancellationToken?.guard(
          operation,
          onAbandonedValue: onAbandonedValue,
        ) ??
        operation;

    try {
      cancellationToken?.throwIfCancelled();
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'connect_start',
        fields: {
          'isJumpHost': isJumpHost,
          'hasJumpHost': config.jumpHost != null,
          'usesPassword': config.password != null,
          'identityCount': config.identityKeys?.length ?? 0,
          'hasExplicitKey': config.privateKey != null,
          'keepAliveSeconds': config.keepAliveInterval.inSeconds,
          'timeoutSeconds': config.connectionTimeout.inSeconds,
        },
      );
      final allowInteractivePrompts =
          cancellationToken?.allowInteractivePrompts ?? true;
      final verificationService = _createHostKeyVerificationService(
        config,
        cancellationToken,
        allowInteractivePrompts: allowInteractivePrompts,
      );
      final gate = _InteractiveAuthGate();
      authGate = gate;
      final authHandlers = _buildInteractiveAuthHandlers(
        config,
        gate,
        cancellationToken,
        allowInteractivePrompts: allowInteractivePrompts,
      );

      final identitiesFuture = parsedIdentities != null
          ? Future<List<SSHKeyPair>?>.value(parsedIdentities)
          : _parseIdentities(config);
      // Observe errors on the in-flight identity parse so a cancellation or
      // socket failure before authentication does not leak an unhandled error.
      unawaited(
        identitiesFuture.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {},
        ),
      );
      final knownHosts = knownHostsRepository!;
      final trustedHostFuture = knownHosts.getByHost(
        config.hostname,
        config.port,
      );
      unawaited(
        trustedHostFuture.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {},
        ),
      );
      // An explicitly selected single key must be verified before opening any
      // network socket so a missing/incorrect passphrase fails locally. It
      // still overlaps with the known-hosts database lookup above.
      List<SSHKeyPair>? hybridIdentities;
      if (config.requirePostQuantum) {
        hybridIdentities = (await guard(identitiesFuture))
            ?.where((key) => key.type == SSHHostkeyType.mlDsa44Ed25519.name)
            .toList(growable: false);
        if (hybridIdentities == null || hybridIdentities.isEmpty) {
          throw const FormatException(
            'Post-quantum SSH requires an ML-DSA-44 + Ed25519 login key. '
            'Install and select one for this host.',
          );
        }
      } else if (parsedIdentities == null &&
          config.privateKey != null &&
          (config.identityKeys?.isEmpty ?? true)) {
        await guard(identitiesFuture);
      }
      cancellationToken?.throwIfCancelled();

      /// A [timeout] also bounds opening the tunnel through a jump host, which
      /// otherwise has no limit.
      Future<SSHSocket> openSocket({Duration? timeout}) {
        final tunnelClient = jumpClient;
        if (tunnelClient != null) {
          // Create forwarded connection through jump host.
          // SSHForwardChannel implements SSHSocket.
          report(
            SshConnectionState.connecting,
            'Opening tunnel to destination…',
          );
          final forwarding = tunnelClient.forwardLocal(
            config.hostname,
            config.port,
          );
          return guard(
            timeout == null
                ? forwarding
                : forwarding.timeout(
                    timeout,
                    onTimeout: () {
                      forwarding.then(_closeAbandonedSocket).ignore();
                      throw TimeoutException(
                        'Opening the tunnel timed out',
                        timeout,
                      );
                    },
                  ),
            onAbandonedValue: _closeAbandonedSocket,
          );
        }

        report(
          SshConnectionState.connecting,
          isJumpHost
              ? 'Opening jump host connection…'
              : 'Opening network connection…',
        );
        return guard(
          _socketConnector(
            config.hostname,
            config.port,
            timeout: timeout ?? config.connectionTimeout,
          ),
          onAbandonedValue: _closeAbandonedSocket,
        );
      }

      Future<SSHSocket> openEndpointSocket({Duration? timeout}) {
        final pacer = cancellationToken?.pacer;
        if (pacer == null) return openSocket(timeout: timeout);
        return () async {
          await guard(pacer.beforeSocket('${config.hostname}:${config.port}'));
          // Nobody watches these attempts, so none may wait without a limit.
          final opening = openSocket(
            timeout: timeout ?? config.connectionTimeout,
          );
          final ready = pacer.beforeHandshake(opening);
          final socket = await opening;
          try {
            await guard(ready);
          } on Object {
            _closeAbandonedSocket(socket);
            rethrow;
          }
          return socket;
        }();
      }

      // Keeps every attempt and pause inside [reconnectAfterDropWindow].
      Future<SSHSocket> reopenEndpointSocket() async {
        final elapsed = Stopwatch()..start();
        for (var attempt = 1; ; attempt++) {
          final remaining = reconnectAfterDropWindow - elapsed.elapsed;
          final lastAttempt = remaining < config.connectionTimeout;
          try {
            return await openEndpointSocket(
              timeout: lastAttempt ? remaining : config.connectionTimeout,
            );
          } on Object catch (error) {
            if (error is! Exception && error is! SSHError) rethrow;
            // An attempt cut short by the window used the rest of it. Its
            // timer can fire a moment before the stopwatch agrees, which
            // would otherwise start further attempts with no time left.
            if (error is SshConnectionCancelledException ||
                (lastAttempt && error is TimeoutException) ||
                (jumpClient?.isClosed ?? false) ||
                reconnectAfterDropWindow - elapsed.elapsed <=
                    reconnectAfterDropRetryDelay) {
              rethrow;
            }
            DiagnosticsLogService.instance.info(
              'ssh.connect',
              'auth_reconnect_retry',
              fields: {
                'isJumpHost': isJumpHost,
                'attempt': attempt,
                'errorType': error.runtimeType,
              },
            );
            report(
              SshConnectionState.connecting,
              'Waiting for the server to come back…',
            );
            await guard(Future<void>.delayed(reconnectAfterDropRetryDelay));
            // The timer can fire after the window has run out.
            if (elapsed.elapsed >= reconnectAfterDropWindow) rethrow;
          }
        }
      }

      var reconnectedAfterDrop = false;
      var reconnectedAfterTimeout = false;
      String? hostKeyFingerprint;

      Future<void> authenticate(
        SSHSocket socket,
        SSHHostkeyVerifyHandler verify,
      ) async {
        FutureOr<bool> verifyAndNote(String type, Uint8List fingerprint) {
          hostKeyFingerprint = _formatCallbackHostKeyFingerprint(fingerprint);
          return verify(type, fingerprint);
        }

        unownedSocket = socket;
        final identities = hybridIdentities ?? await guard(identitiesFuture);
        report(
          SshConnectionState.authenticating,
          isJumpHost ? 'Authenticating with jump host…' : 'Authenticating…',
        );
        final agentForwarding = config.agentForwarding;
        final createdClient = agentForwarding == null
            ? _clientFactory(
                socket,
                username: config.username,
                requirePostQuantum: config.requirePostQuantum,
                onVerifyHostKey: verifyAndNote,
                onPasswordRequest: authHandlers.onPasswordRequest,
                onUserInfoRequest: authHandlers.onUserInfoRequest,
                identities: identities,
                keepAliveInterval: config.keepAliveInterval,
              )
            : _agentForwardingClientFactory(
                socket,
                username: config.username,
                agentHandler: agentForwarding,
                requirePostQuantum: config.requirePostQuantum,
                onVerifyHostKey: verifyAndNote,
                onPasswordRequest: authHandlers.onPasswordRequest,
                onUserInfoRequest: authHandlers.onUserInfoRequest,
                identities: identities,
                keepAliveInterval: config.keepAliveInterval,
              );
        agentForwarding?.attachClient(createdClient);
        client = createdClient;
        unownedSocket = null;
        try {
          await _awaitAuthentication(
            createdClient,
            gate,
            timeout: config.connectionTimeout,
            isJumpHost: isJumpHost,
            cancellationToken: cancellationToken,
          );
          if (config.requirePostQuantum &&
              sshSecurityOf(createdClient)?.isPostQuantum != true) {
            throw const FormatException(
              'Post-quantum SSH authentication was not confirmed.',
            );
          }
          gate.forgetTypedPassword();
        } on SSHAuthAbortError catch (error) {
          // A Mac unlocked over SSH after a restart (FileVault) drops the
          // connection once the password is in, restarts every process and
          // then accepts the key; sshd also drops it when LoginGraceTime runs
          // out while the user types. Reconnect once rather than make the
          // user do it. A prompt still open is waited for, so its answer is
          // not lost.
          if (reconnectedAfterDrop || !_isDroppedConnection(error)) rethrow;
          await guard(gate.idle);
          // A dropped jump connection can't carry the reconnect.
          if (!gate.answeredLastPrompt || (jumpClient?.isClosed ?? false)) {
            rethrow;
          }
          reconnectedAfterDrop = true;
          DiagnosticsLogService.instance.info(
            'ssh.connect',
            'auth_reconnect_after_drop',
            fields: {
              'isJumpHost': isJumpHost,
              'reasonType': error.reason?.runtimeType ?? 'none',
            },
          );
          client = null;
          await _closeSshClients(createdClient, const []);
          gate.startRetry();
          await authenticate(await reopenEndpointSocket(), verify);
        } on SshConnectionCancelledException {
          // Closing waits for the peer, and one that has stopped answering
          // would hold the cancellation.
          socket.destroy();
          rethrow;
        } on TimeoutException {
          // A Mac waiting for a FileVault unlock sleeps within seconds of a
          // connection opening, so a typed password is often sent while it is
          // asleep and never arrives; the unlock can also restart the Mac
          // without closing the connection. Either leaves authentication
          // waiting until this timeout. Destroy the socket so closing cannot
          // wait on a peer that has stopped answering, then reconnect once.
          socket.destroy();
          if (reconnectedAfterTimeout ||
              !gate.answeredLastPrompt ||
              (jumpClient?.isClosed ?? false)) {
            rethrow;
          }
          reconnectedAfterTimeout = true;
          DiagnosticsLogService.instance.info(
            'ssh.connect',
            'auth_reconnect_after_timeout',
            fields: {'isJumpHost': isJumpHost},
          );
          client = null;
          await _closeSshClients(createdClient, const []);
          report(
            SshConnectionState.connecting,
            isJumpHost
                ? 'Jump host authentication timed out. Reconnecting…'
                : 'Authentication timed out. Reconnecting…',
          );
          gate.startRetry();
          await authenticate(await reopenEndpointSocket(), verify);
        }
      }

      SSHHostkeyVerifyHandler verifyProbedKey(VerifiedHostKey key) =>
          (_, fingerprint) {
            if (!_probedHostKeyMatchesCallback(key, fingerprint)) {
              throw HostKeyVerificationException(
                'The host key for ${config.hostname}:${config.port} changed '
                'between verification and authentication.',
              );
            }
            return true;
          };

      // Handle jump host
      final jumpHost = config.jumpHost;
      if (jumpHost != null) {
        report(SshConnectionState.connecting, 'Connecting to jump host…');
        final sharesJumpIdentities =
            identical(jumpHost.identityKeys, config.identityKeys) &&
            jumpHost.privateKey == config.privateKey &&
            jumpHost.passphrase == config.passphrase;
        final jumpResult = await _connect(
          jumpHost,
          onProgress: onProgress,
          isJumpHost: true,
          cancellationToken: cancellationToken,
          parsedIdentities: sharesJumpIdentities
              ? await guard(identitiesFuture)
              : null,
        );
        if (!jumpResult.success || jumpResult.client == null) {
          if (jumpResult.cancelled) {
            throw const SshConnectionCancelledException();
          }
          return SshConnectionResult(
            success: false,
            error: 'Failed to connect to jump host: ${jumpResult.error}',
            unreachable: jumpResult.unreachable,
          );
        }
        dependentClients
          ..add(jumpResult.client!)
          ..addAll(jumpResult.dependentClients);
        jumpClient = jumpResult.client;
      }

      final trustedHost = await guard(trustedHostFuture);

      PendingHostTrustUpdate? pendingHostTrustUpdate;
      if (trustedHost == null) {
        report(
          SshConnectionState.connecting,
          isJumpHost ? 'Verifying jump host key…' : 'Verifying host key…',
        );
        final presentedHostKey = await _probeHostKey(
          await openEndpointSocket(),
          config: config,
          cancellationToken: cancellationToken,
        );
        pendingHostTrustUpdate = await guard(
          verificationService.verify(presentedHostKey),
        );
        cancellationToken?.throwIfCancelled();
        await pendingHostTrustUpdate!.persistTrustDecision(knownHosts);
        await authenticate(
          await openEndpointSocket(),
          verifyProbedKey(presentedHostKey),
        );
      } else {
        unownedSocket = await openEndpointSocket();
        final preparedSocket = _prepareHostKeyCapture(unownedSocket!);
        String? callbackKeyType;
        String? rejectedCallbackFingerprint;
        var rejectedTrustedHostKey = false;
        try {
          await authenticate(preparedSocket.socket, (type, fingerprint) {
            callbackKeyType = type;
            final trusted = _trustedHostMatchesCallback(
              trustedHost,
              fingerprint,
            );
            rejectedTrustedHostKey = !trusted;
            if (!trusted) {
              rejectedCallbackFingerprint = _formatCallbackHostKeyFingerprint(
                fingerprint,
              );
            }
            return trusted;
          });
        } on Object catch (error) {
          if (!rejectedTrustedHostKey || !_isHostKeyError(error)) rethrow;
          await client?.close();
          client = null;
          report(
            SshConnectionState.connecting,
            isJumpHost ? 'Verifying jump host key…' : 'Verifying host key…',
          );
          final changedHostKey = await _readPresentedHostKey(
            preparedSocket.hostKeySource,
            config: config,
            keyType: callbackKeyType,
            cancellationToken: cancellationToken,
          );
          _confirmCapturedHostKeyMatchesCallback(
            changedHostKey,
            rejectedCallbackFingerprint,
            config: config,
          );
          pendingHostTrustUpdate = await guard(
            verificationService.verify(changedHostKey),
          );
          cancellationToken?.throwIfCancelled();
          await authenticate(
            await openEndpointSocket(),
            verifyProbedKey(changedHostKey),
          );
        }
      }

      report(
        SshConnectionState.connected,
        isJumpHost ? 'Jump host connected.' : 'SSH connection established.',
      );
      cancellationToken?.throwIfCancelled();
      if (pendingHostTrustUpdate != null) {
        await pendingHostTrustUpdate.commitAfterAuthentication(knownHosts);
      } else {
        await knownHosts.markTrustedHostSeen(
          hostname: trustedHost!.hostname,
          port: trustedHost.port,
          keyType: trustedHost.keyType,
          fingerprint: trustedHost.fingerprint,
          encodedHostKey: trustedHost.hostKey,
        );
      }
      connected = true;

      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'connect_success',
        fields: {
          'isJumpHost': isJumpHost,
          'trustedHostKnown': trustedHost != null,
        },
      );
      return SshConnectionResult(
        success: true,
        client: client,
        dependentClients: dependentClients,
        hostKeyFingerprint: hostKeyFingerprint,
      );
    } on SshConnectionCancelledException {
      DiagnosticsLogService.instance.info(
        'ssh.connect',
        'connect_cancelled',
        fields: {'isJumpHost': isJumpHost},
      );
      return const SshConnectionResult.userCancelled();
    } on Object catch (e) {
      final error = switch (e) {
        HostKeyVerificationException(:final message) ||
        SSHInternalError(error: HostKeyVerificationException(:final message)) ||
        SSHAuthAbortError(
          reason: SSHInternalError(
            error: HostKeyVerificationException(:final message),
          ),
        ) => message,
        FormatException(:final message) => message,
        SSHHostkeyError(:final message) ||
        SSHAuthAbortError(
          reason: SSHHostkeyError(:final message),
        ) => 'Host key verification failed: $message',
        SSHAuthAbortError(
          reason: SSHInternalError(error: StateError(:final message)),
        )
            when config.requirePostQuantum &&
                (message == 'No matching key exchange algorithm' ||
                    message == 'No matching host key algorithm') =>
          _postQuantumServerError,
        SSHAuthFailError() when config.requirePostQuantum => 'Post-quantum login failed. Check the installed hybrid key and whether the server requires another sign-in method.',
        SSHAuthFailError(:final message) => 'Authentication failed: $message',
        SSHChannelOpenError() => 'The SSH server refused the tunnel to the destination. Check forwarding permissions and the destination address.',
        SSHError() => 'The SSH connection failed. Reconnect to try again.',
        SocketException(:final message) => 'Connection failed: $message',
        TimeoutException(:final message) => message ?? 'Connection timed out',
        Exception() =>
          'Connection failed. Check the host settings and try again.',
        _ => null,
      };
      if (error == null) rethrow;
      DiagnosticsLogService.instance.warning(
        'ssh.connect',
        'connect_failed',
        fields: {
          'isJumpHost': isJumpHost,
          'errorType': e.runtimeType,
          if (e is SSHAuthAbortError)
            'reasonType': e.reason?.runtimeType ?? 'none',
          if (e case SSHAuthAbortError(
            reason: SSHDisconnectError(:final reasonCode),
          ))
            'disconnectReasonCode': reasonCode,
        },
      );
      return SshConnectionResult(
        success: false,
        error: error,
        unreachable:
            e is SocketException ||
            e is TimeoutException ||
            e is SSHSocketError ||
            // The jump host could not connect to the server (RFC 4254, 5.1).
            (e is SSHChannelOpenError && e.code == 2) ||
            (e is SSHAuthAbortError && _isDroppedConnection(e)),
      );
    } finally {
      authGate?.forgetTypedPassword();
      if (!connected) {
        try {
          unownedSocket?.destroy();
        } finally {
          await _closeSshClients(client, dependentClients);
        }
      }
    }
  }

  /// Builds the password / keyboard-interactive handlers for a connection.
  ///
  /// When the host has a stored password it is used directly (and also
  /// answers a simple keyboard-interactive password prompt). Otherwise, if an
  /// [interactiveAuthPromptHandler] is available, the user is prompted so a
  /// server-issued password challenge can be answered from the UI.
  _InteractiveAuthHandlers _buildInteractiveAuthHandlers(
    SshConnectionConfig config,
    _InteractiveAuthGate gate,
    SshConnectionCancellationToken? cancellationToken, {
    bool allowInteractivePrompts = true,
  }) {
    if (config.requirePostQuantum) return const _InteractiveAuthHandlers();
    final staticPassword = config.password;
    final promptHandler = allowInteractivePrompts
        ? interactiveAuthPromptHandler
        : null;
    final hostLabel = '${config.username}@${config.hostname}:${config.port}';

    SSHPasswordRequestHandler? onPasswordRequest;
    if (staticPassword != null) {
      onPasswordRequest = () {
        if (cancellationToken?.isCancelled ?? false) return null;
        gate.recordAnswer();
        return staticPassword;
      };
    } else if (promptHandler != null) {
      onPasswordRequest = () {
        if (cancellationToken?.isCancelled ?? false) return null;
        final replayed = gate.takeReplayPassword();
        if (replayed != null) {
          gate.recordAnswer(typedPassword: replayed);
          return replayed;
        }
        return gate.guard(() async {
          final responses = await promptHandler(
            SshAuthChallenge(
              cancellation: cancellationToken?.cancelled,
              hostLabel: hostLabel,
              username: config.username,
              name: '',
              instruction: '',
              prompts: const [SshAuthPrompt(prompt: 'Password:', echo: false)],
            ),
          );
          if (cancellationToken?.isCancelled ?? false) return null;
          if (responses == null || responses.isEmpty) {
            gate.recordDeclined();
            return null;
          }
          gate.recordAnswer(typedPassword: responses.first);
          return responses.first;
        });
      };
    }

    SSHUserInfoRequestHandler? onUserInfoRequest;
    if (staticPassword != null || promptHandler != null) {
      onUserInfoRequest = (request) async {
        if (cancellationToken?.isCancelled ?? false) return null;
        final prompts = request.prompts;
        // A keyboard-interactive info request may legitimately carry zero
        // prompts (e.g. an informational banner, RFC 4256). It must be
        // answered with an empty response list rather than prompting the user.
        if (prompts.isEmpty) {
          return const <String>[];
        }
        // Reuse a stored or already typed password only for a single hidden
        // prompt that clearly asks for a password, so OTP/2FA/password-change
        // challenges still reach the user instead of silently receiving the
        // password (which the server would reject, breaking the login).
        final isPasswordPrompt =
            prompts.length == 1 &&
            !prompts.first.echo &&
            _isPlainPasswordPrompt(
              request.name,
              request.instruction,
              prompts.first.promptText,
            );
        if (staticPassword != null && isPasswordPrompt) {
          gate.recordAnswer();
          return <String>[staticPassword];
        }
        if (promptHandler == null) {
          gate.recordDeclined();
          return null;
        }
        // Only a prompt that asks for the password and nothing else trades a
        // typed answer with a reconnect. One that asks for a passphrase may
        // be for a key, and one such as "Password reset code:" wants
        // something other than the account password.
        final isReplayable =
            isPasswordPrompt &&
            _replayablePasswordPrompt.hasMatch(prompts.first.promptText);
        if (isReplayable) {
          final replayed = gate.takeReplayPassword();
          if (replayed != null) {
            gate.recordAnswer(typedPassword: replayed);
            return <String>[replayed];
          }
        }
        return gate.guard(() async {
          final responses = await promptHandler(
            SshAuthChallenge(
              cancellation: cancellationToken?.cancelled,
              hostLabel: hostLabel,
              username: config.username,
              name: request.name,
              instruction: request.instruction,
              prompts: prompts
                  .map(
                    (prompt) => SshAuthPrompt(
                      prompt: prompt.promptText,
                      echo: prompt.echo,
                    ),
                  )
                  .toList(growable: false),
            ),
          );
          if (cancellationToken?.isCancelled ?? false) return null;
          if (responses == null) {
            gate.recordDeclined();
          } else {
            gate.recordAnswer(
              typedPassword: isReplayable && responses.length == 1
                  ? responses.single
                  : null,
            );
          }
          return responses;
        });
      };
    }

    return _InteractiveAuthHandlers(
      onPasswordRequest: onPasswordRequest,
      onUserInfoRequest: onUserInfoRequest,
    );
  }

  /// A prompt that ends by asking for the password, such as "Password:",
  /// "user@host's password:" or "Password for user:".
  static final _replayablePasswordPrompt = RegExp(
    r'^(?:.*\s)?password(?:\s+for\s+\S+)?\s*:?\s*$',
    caseSensitive: false,
    dotAll: true,
  );

  /// Whether a single keyboard-interactive prompt is unambiguously asking for
  /// an account password (rather than an OTP/2FA code or a new password during
  /// a password change), so a stored password can be safely reused to answer
  /// it. Errs toward `false`: unknown prompts fall through to the user.
  static bool _isPlainPasswordPrompt(
    String name,
    String instruction,
    String promptText,
  ) {
    final prompt = promptText.toLowerCase();
    if (!prompt.contains('password') && !prompt.contains('passphrase')) {
      return false;
    }
    final haystack = '$name\n$instruction\n$promptText'.toLowerCase();
    const nonPasswordMarkers = <String>[
      'one-time',
      'one time',
      'otp',
      'passcode',
      'verification',
      'authenticator',
      'token',
      '2fa',
      'mfa',
      'second factor',
      'two-factor',
      'two factor',
      'duo',
      'yubikey',
      'totp',
      'hotp',
      'security key',
      'new password',
      'new passphrase',
      'retype',
      're-enter',
      'reenter',
      'confirm',
      'change',
    ];
    return !nonPasswordMarkers.any(haystack.contains);
  }

  /// Awaits SSH authentication with a timeout that pauses while the user is
  /// answering an interactive prompt, so slow password entry does not abort
  /// the connection. Each time a prompt closes the timeout is refreshed to
  /// allow the following network round-trip to complete.
  Future<void> _awaitAuthentication(
    SSHClient client,
    _InteractiveAuthGate gate, {
    required Duration timeout,
    required bool isJumpHost,
    SshConnectionCancellationToken? cancellationToken,
  }) {
    final completer = Completer<void>();
    Timer? timer;

    void arm() {
      timer?.cancel();
      timer = Timer(timeout, () {
        if (gate.isPrompting) {
          arm();
          return;
        }
        if (!completer.isCompleted) {
          completer.completeError(
            TimeoutException(
              isJumpHost
                  ? 'Jump host authentication timed out'
                  : 'Authentication timed out',
            ),
          );
        }
      });
    }

    client.authenticated.then<void>(
      (_) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );

    if (cancellationToken != null) {
      unawaited(
        cancellationToken.cancelled.then((_) {
          if (!completer.isCompleted) {
            completer.completeError(
              const SshConnectionCancelledException(),
              StackTrace.current,
            );
          }
        }),
      );
    }

    gate.onActivityChanged = arm;
    arm();

    return completer.future.whenComplete(() {
      timer?.cancel();
      if (identical(gate.onActivityChanged, arm)) {
        gate.onActivityChanged = null;
      }
    });
  }

  static void _closeAbandonedSocket(SSHSocket socket) {
    socket.destroy();
  }

  /// Whether the connection behind [error] ended without the server saying
  /// why: the stream ended or the socket failed. A disconnect message (such
  /// as sshd's "Too many authentication failures") or a rejected host key is
  /// not a drop.
  static bool _isDroppedConnection(SSHAuthAbortError error) {
    final reason = error.reason;
    return reason == null || reason is SSHSocketError;
  }

  /// Whether [error] reports a host-key failure from `dartssh2`, either
  /// directly or wrapped in an [SSHAuthAbortError] when the transport closes
  /// before authentication completes.
  static bool _isHostKeyError(Object error) =>
      error is SSHHostkeyError ||
      (error is SSHAuthAbortError && error.reason is SSHHostkeyError);

  HostKeyVerificationService _createHostKeyVerificationService(
    SshConnectionConfig config,
    SshConnectionCancellationToken? token, {
    bool allowInteractivePrompts = true,
  }) {
    final repository = knownHostsRepository;
    if (repository == null) {
      throw HostKeyVerificationException(
        'SSH host key verification is unavailable for '
        '${config.hostname}:${config.port}.',
      );
    }

    return HostKeyVerificationService(
      knownHostsRepository: repository,
      promptHandler: allowInteractivePrompts ? hostKeyPromptHandler : null,
      cancellation: token?.cancelled,
    );
  }

  static const _postQuantumServerError =
      'Post-quantum SSH requires ML-KEM key exchange and an ML-DSA-44 + Ed25519 server key.';

  Future<VerifiedHostKey> _probeHostKey(
    SSHSocket socket, {
    required SshConnectionConfig config,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    final verificationSocket = _prepareHostKeyCapture(socket);
    SSHClient? probeClient;
    Future<void>? probeAuthentication;
    String? callbackKeyType;
    String? callbackFingerprint;

    try {
      if (socket is! HostKeySource) {
        probeClient = _clientFactory(
          verificationSocket.socket,
          username: config.username,
          requirePostQuantum: config.requirePostQuantum,
          onVerifyHostKey: (type, fingerprint) {
            callbackKeyType = type;
            callbackFingerprint = _formatCallbackHostKeyFingerprint(
              fingerprint,
            );
            return true;
          },
        );
        if (config.requirePostQuantum) {
          // Without a matching KEX or host key no key blob arrives. Observe
          // the negotiation failure instead of timing out on capture.
          final probe = probeClient.authenticated.timeout(
            config.connectionTimeout,
          );
          try {
            await (cancellationToken?.guard(probe) ?? probe);
          } on SSHAuthFailError {
            // Only a rejected credential-free login is expected. Let the
            // connection handler distinguish negotiation, signature and I/O errors.
            if (callbackKeyType == null) rethrow;
          }
        } else {
          probeAuthentication = _drainHostKeyProbeAuthentication(probeClient);
        }
      }

      final presentedHostKey = await _readPresentedHostKey(
        verificationSocket.hostKeySource,
        config: config,
        keyType: callbackKeyType,
        cancellationToken: cancellationToken,
      );
      if (config.requirePostQuantum &&
          presentedHostKey.trustedKeyType !=
              SSHHostkeyType.mlDsa44Ed25519.name) {
        throw const HostKeyVerificationException(_postQuantumServerError);
      }
      _confirmCapturedHostKeyMatchesCallback(
        presentedHostKey,
        callbackFingerprint,
        config: config,
      );
      return presentedHostKey;
    } finally {
      if (probeAuthentication != null) {
        await probeAuthentication;
      }
      await probeClient?.close();
      await verificationSocket.socket.close();
    }
  }

  Future<void> _drainHostKeyProbeAuthentication(SSHClient probeClient) async {
    final authentication = probeClient.authenticated.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        DiagnosticsLogService.instance.info(
          'ssh.host_key',
          'probe_authentication_ended',
          fields: {'errorType': error.runtimeType},
        );
      },
    );
    await authentication.timeout(_hostKeyProbeSettleTimeout, onTimeout: () {});
  }

  _PreparedHostKeySocket _prepareHostKeyCapture(SSHSocket socket) {
    final verificationSocket = socket is HostKeySource
        ? socket
        : HostKeyCapturingSshSocket(socket);
    return _PreparedHostKeySocket(
      socket: verificationSocket,
      hostKeySource: verificationSocket as HostKeySource,
    );
  }

  Future<VerifiedHostKey> _readPresentedHostKey(
    HostKeySource hostKeySource, {
    required SshConnectionConfig config,
    required String? keyType,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    final readHostKeyBytes = hostKeySource.hostKeyBytes.timeout(
      config.connectionTimeout,
      onTimeout: () => throw HostKeyVerificationException(
        'Timed out while reading the host key for '
        '${config.hostname}:${config.port}.',
      ),
    );
    final hostKeyBytes =
        await (cancellationToken?.guard(readHostKeyBytes) ?? readHostKeyBytes);
    return VerifiedHostKey(
      hostname: config.hostname,
      port: config.port,
      keyType:
          keyType ?? canonicalizeSshHostKeyType('', hostKeyBytes: hostKeyBytes),
      hostKeyBytes: hostKeyBytes,
    );
  }

  void _confirmCapturedHostKeyMatchesCallback(
    VerifiedHostKey presentedHostKey,
    String? callbackFingerprint, {
    required SshConnectionConfig config,
  }) {
    if (callbackFingerprint != null &&
        !_hostKeyFingerprintMatchesPresentedKey(
          presentedHostKey,
          callbackFingerprint,
        )) {
      throw HostKeyVerificationException(
        'Failed to confirm the presented host key for '
        '${config.hostname}:${config.port}.',
      );
    }
  }

  bool _trustedHostMatchesCallback(
    KnownHost trustedHost,
    Uint8List fingerprint,
  ) => sshHostTrustMatches(
    firstFingerprint: trustedHost.fingerprint,
    firstEncodedHostKey: trustedHost.hostKey,
    secondFingerprint: _formatCallbackHostKeyFingerprint(fingerprint),
    secondEncodedHostKey: '',
  );

  bool _probedHostKeyMatchesCallback(
    VerifiedHostKey presentedHostKey,
    Uint8List fingerprint,
  ) => _hostKeyFingerprintMatchesPresentedKey(
    presentedHostKey,
    _formatCallbackHostKeyFingerprint(fingerprint),
  );

  bool _hostKeyFingerprintMatchesPresentedKey(
    VerifiedHostKey presentedHostKey,
    String callbackFingerprint,
  ) => sshHostTrustMatches(
    firstFingerprint: presentedHostKey.fingerprint,
    firstEncodedHostKey: presentedHostKey.encodedHostKey,
    secondFingerprint: callbackFingerprint,
    secondEncodedHostKey: '',
  );

  String _formatCallbackHostKeyFingerprint(Uint8List fingerprint) {
    final openSshFingerprint = _tryDecodeOpenSshHostKeyFingerprint(fingerprint);
    if (openSshFingerprint != null) {
      return openSshFingerprint;
    }
    return _formatLegacyFingerprintBytes(fingerprint);
  }

  String? _tryDecodeOpenSshHostKeyFingerprint(Uint8List fingerprint) {
    try {
      final text = utf8.decode(fingerprint);
      if (text.startsWith('SHA256:')) {
        return text;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  String _formatLegacyFingerprintBytes(Uint8List fingerprint) => fingerprint
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join(':');

  /// Disconnect a session by connection ID.
  Future<void> disconnect(int connectionId) async {
    DiagnosticsLogService.instance.info(
      'ssh.session',
      'disconnect',
      fields: {'connectionId': connectionId},
    );
    final session = _sessions.remove(connectionId);
    await session?.close();
  }

  /// Disconnect all sessions.
  Future<void> disconnectAll() async {
    DiagnosticsLogService.instance.info(
      'ssh.session',
      'disconnect_all',
      fields: {'connectionCount': _sessions.length},
    );
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    await Future.wait(sessions.map((session) async => session.close()));
  }

  /// Get a session by connection ID.
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  /// Get all sessions for a host.
  List<SshSession> getSessionsForHost(int hostId) => _sessions.values
      .where((session) => session.hostId == hostId)
      .toList(growable: false);

  Future<List<SSHKeyPair>?> _parseIdentities(SshConnectionConfig config) async {
    final identities = [
      for (final parsed in await _identityCache.load([
        for (final key in config.identityKeys ?? const <SshKey>[])
          (key.privateKey, key.passphrase),
      ]))
        ...parsed,
    ];
    if (identities.isNotEmpty) return identities;
    if (config.privateKey == null) return null;
    final [parsed] = await _identityCache.load([
      (config.privateKey!, config.passphrase),
    ]);
    if (parsed.isNotEmpty) return parsed;
    throw const FormatException(
      'The selected SSH key is invalid or its passphrase is incorrect.',
    );
  }

  /// Connects a TCP socket with OS-level keepalive enabled so the connection
  /// survives brief periods in the background without the OS tearing it down.
  static Future<SSHSocket> _connectWithKeepAlive(
    String host,
    int port, {
    Duration? timeout,
  }) async {
    // ignore: close_sinks — socket is closed via _KeepAliveSSHSocket.close()
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    try {
      _enableTcpKeepAlive(socket);
    } on Exception {
      // Fallback: not all platforms support raw socket options.
    }
    return _KeepAliveSSHSocket(socket);
  }

  /// Enables TCP keepalive so the OS probes a silent socket after two minutes
  /// instead of the default ~2 hours, keeping it alive while the app cannot
  /// run. While it can, SSH keepalives run more often and these stay quiet:
  /// two sets of probes would only wake the radio twice.
  static void _enableTcpKeepAlive(Socket socket) {
    const ipprotoTcp = 6;
    const keepAliveIdleSeconds = 120;
    const keepAliveRetrySeconds = 15;

    if (Platform.isIOS || Platform.isMacOS) {
      socket
        // SO_KEEPALIVE
        ..setRawOption(RawSocketOption.fromBool(0xFFFF, 0x0008, true))
        // TCP_KEEPALIVE (idle time before first probe)
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 0x10, keepAliveIdleSeconds),
        )
        // TCP_KEEPINTVL (interval between probes)
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 0x101, keepAliveRetrySeconds),
        )
        // TCP_KEEPCNT (number of failed probes before giving up)
        ..setRawOption(RawSocketOption.fromInt(ipprotoTcp, 0x102, 3));
    } else if (Platform.isAndroid || Platform.isLinux) {
      socket
        // SO_KEEPALIVE
        ..setRawOption(RawSocketOption.fromBool(1, 9, true))
        // TCP_KEEPIDLE
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 4, keepAliveIdleSeconds),
        )
        // TCP_KEEPINTVL
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 5, keepAliveRetrySeconds),
        )
        // TCP_KEEPCNT
        ..setRawOption(RawSocketOption.fromInt(ipprotoTcp, 6, 3));
    } else if (Platform.isWindows) {
      socket
        // SOL_SOCKET / SO_KEEPALIVE
        ..setRawOption(RawSocketOption.fromBool(0xFFFF, 0x0008, true))
        // TCP_KEEPIDLE (Windows 10 1709+)
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 3, keepAliveIdleSeconds),
        )
        // TCP_KEEPINTVL
        ..setRawOption(
          RawSocketOption.fromInt(ipprotoTcp, 17, keepAliveRetrySeconds),
        )
        // TCP_KEEPCNT
        ..setRawOption(RawSocketOption.fromInt(ipprotoTcp, 16, 3));
    }
  }
}

void _enableTcpNoDelayBestEffort(Socket socket) {
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } on SocketException {
    // Ignore on platforms/sockets that do not support TCP_NODELAY.
  }
}

/// SSHSocket wrapper that enables TCP keepalive on the underlying socket.
class _KeepAliveSSHSocket implements SSHSocket {
  _KeepAliveSSHSocket(this._socket);

  final Socket _socket;

  @override
  Stream<Uint8List> get stream => _socket;

  @override
  StreamSink<List<int>> get sink => _socket;

  @override
  Future<void> close() async => _socket.close();

  @override
  Future<void> flush() => _socket.flush();

  @override
  Future<void> get done => _socket.done;

  @override
  void destroy() => _socket.destroy();
}

class _PreparedHostKeySocket {
  const _PreparedHostKeySocket({
    required this.socket,
    required this.hostKeySource,
  });

  final SSHSocket socket;
  final HostKeySource hostKeySource;
}

/// How long a relay that ended without cancellation may keep flushing data it
/// already accepted before it destroys the local socket.
const _forwardRelayCloseGrace = Duration(seconds: 5);

/// Relays one forwarded connection between [socket] and an SSH channel.
///
/// Uploads go through `addStream`, so a full SSH window pauses reads from
/// [socket] instead of buffering the whole upload in memory. Normal EOF closes
/// one direction and keeps the other open. Cancellation through [stopped] or a
/// failure destroys both endpoints at once, so a client that stopped reading
/// cannot hold the relay open; any other ending flushes what was accepted for
/// at most [closeGrace].
///
/// [clientData] replaces [socket] as the source of client bytes when a caller
/// has already read a protocol preamble, such as a SOCKS5 handshake, from it.
@visibleForTesting
Future<void> relayPortForward(
  Socket socket,
  FutureOr<SSHForwardChannel?> Function() openChannel, {
  Stream<Uint8List>? clientData,
  Future<void>? stopped,
  Duration? openTimeout,
  void Function(SSHForwardChannel)? destroyChannel,
  Duration closeGrace = _forwardRelayCloseGrace,
}) async {
  _enableTcpNoDelayBestEffort(socket);
  SSHForwardChannel? forward;
  StreamIterator<Uint8List>? outgoing;
  // ignore: cancel_subscriptions, cancelled in stopDownstream() / onCancel.
  StreamSubscription<Uint8List>? incomingSubscription;
  StreamController<Uint8List>? downstreamController;
  Future<void>? socketAddStream;
  void stopDownstream() {
    final subscription = incomingSubscription;
    incomingSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    final controller = downstreamController;
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close().catchError((Object _) {}));
    }
  }

  var finished = false;
  var graceful = false;
  var stopRequested = false;
  var forwardSinkClosed = false;
  var closingForwardSink = false;
  var socketClosed = false;
  var closingSocket = false;
  final unexpectedClose = Completer<void>();
  void closed() {
    if (!unexpectedClose.isCompleted) unexpectedClose.complete();
  }

  void failed(Object error, StackTrace stackTrace) {
    if (!unexpectedClose.isCompleted) {
      unexpectedClose.completeError(error, stackTrace);
    }
  }

  void destroy(SSHForwardChannel channel) {
    if (destroyChannel != null) {
      destroyChannel(channel);
    } else {
      channel.destroy();
    }
  }

  // Registered before any race on [stopped], so it is set by the time a race
  // resumes.
  unawaited(stopped?.then((_) => stopRequested = true));
  // Observe write-side errors before awaiting channel creation.
  unawaited(
    socket.done.then<void>((_) {
      socketClosed = true;
      if (!closingSocket) closed();
    }, onError: failed),
  );
  try {
    final opening = Future<SSHForwardChannel?>.sync(openChannel)
        .then((channel) {
          if (channel == null) return null;
          if (finished) {
            destroy(channel);
            return null;
          }
          unawaited(
            channel.sink.done.then<void>(
              (_) {
                forwardSinkClosed = true;
                if (!closingForwardSink) closed();
              },
              onError: (Object error, StackTrace stackTrace) {
                forwardSinkClosed = true;
                failed(error, stackTrace);
              },
            ),
          );
          return forward = channel;
        });
    outgoing = StreamIterator(clientData ?? socket);
    final source = outgoing;
    Object? readError;
    StackTrace? readStackTrace;
    // Continues [source] from its current chunk. A read error ends this stream
    // rather than flowing into the channel sink, and is rethrown afterwards.
    Stream<Uint8List> remainingUpload() async* {
      try {
        do {
          yield source.current;
        } while (await source.moveNext());
      } on Object catch (error, stackTrace) {
        readError = error;
        readStackTrace = stackTrace;
      }
    }

    final socketToForward = () async {
      final hasUpload = await source.moveNext();
      // Wait for the channel even when the client half-closed its write side
      // before it opened: its EOF closes only this direction, and the
      // response must still reach the socket.
      final channel = await opening;
      // A delivered channel may already have a completed sink.done future.
      // Let its observer run before writing queued socket bytes.
      await Future<void>.value();
      if (channel == null || finished || forwardSinkClosed) return;
      if (hasUpload) {
        // addStream owns the sink until the socket ends: nothing else adds to
        // or closes it meanwhile. SSHForwardChannel pauses it while the SSH
        // window is full, which stops the reads above. Never flush instead:
        // SSHForwardChannel.flush() flushes the shared SSH transport.
        await channel.sink.addStream(remainingUpload());
        if (readError case final error?) {
          Error.throwWithStackTrace(error, readStackTrace!);
        }
        if (finished || forwardSinkClosed) return;
      }
      // EOF closes only this direction. The peer can still send a response.
      closingForwardSink = true;
      await channel.sink.close();
    }();
    final pending = Future.any<SSHForwardChannel?>([
      opening,
      socketToForward.then((_) => null),
      unexpectedClose.future.then((_) => null),
      if (stopped != null) stopped.then((_) => null),
    ]);
    final channel = await (openTimeout == null
        ? pending
        : pending.timeout(openTimeout));
    if (channel == null) {
      graceful = !stopRequested;
      return;
    }
    final forwardToSocket = () async {
      final controller = StreamController<Uint8List>();
      downstreamController = controller;
      controller
        ..onListen = () {
          incomingSubscription = channel.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: () {
              incomingSubscription = null;
              if (!controller.isClosed) {
                unawaited(controller.close().catchError((Object _) {}));
              }
            },
          );
        }
        ..onPause = () {
          incomingSubscription?.pause();
        }
        ..onResume = () {
          incomingSubscription?.resume();
        }
        ..onCancel = () {
          final subscription = incomingSubscription;
          incomingSubscription = null;
          return subscription?.cancel();
        };
      final adding = socket.addStream(controller.stream);
      socketAddStream = adding;
      try {
        await adding;
      } finally {
        if (identical(socketAddStream, adding)) {
          socketAddStream = null;
        }
      }
      if (finished || socketClosed) return;
      closingSocket = true;
      await socket.close();
    }();
    // Normal EOF preserves the opposite direction; errors, external sink
    // closure, and tunnel cancellation terminate both pumps.
    await Future.any<void>([
      Future.wait([forwardToSocket, socketToForward], eagerError: true),
      unexpectedClose.future,
      ?stopped,
    ]);
    graceful = !stopRequested;
  } finally {
    finished = true;
    stopDownstream();
    if (!graceful) {
      // Destroy first: a pending addStream or close waits on a client that may
      // never read again. The pumps' pending futures are already observed.
      socket.destroy();
      if (forward != null) destroy(forward!);
    }
    // Waits for [future] unless the grace expires or the tunnel stops.
    Future<bool> settled(Future<void> future) => Future.any<bool>([
      future.then((_) => true, onError: (Object _, StackTrace _) => false),
      if (stopped != null) stopped.then((_) => false),
    ]).timeout(closeGrace, onTimeout: () => false);
    try {
      try {
        if (graceful) {
          // A remote close can win while addStream is still draining to the
          // socket. Wait for addStream to settle before closing the write side;
          // if the client stopped reading, destroy it instead of hanging.
          final adding = socketAddStream;
          if (adding != null && !await settled(adding)) {
            socket.destroy();
          } else if (!closingSocket) {
            closingSocket = true;
            if (!await settled(socket.close())) socket.destroy();
          }
        }
      } finally {
        if (outgoing != null) {
          await outgoing.cancel();
        }
      }
    } on SocketException {
      socket.destroy();
      rethrow;
    } finally {
      if (graceful && forward != null) destroy(forward!);
    }
  }
}

bool _isClosedForwardSinkError(Object error) =>
    error is StateError &&
    (error.message == 'Cannot add event after closing' ||
        error.message == 'StreamSink is closed');

Map<String, Object?> _diagnosticSshExecErrorFields(Object error) => {
  'errorType': error.runtimeType,
  if (error is SSHChannelOpenError) ...{
    'channelOpenCode': error.code,
    'reason': _diagnosticSshChannelOpenReason(error.description),
  },
};

String? _diagnosticClosedSshConnectionErrorReason(Object error) {
  if (error is! SSHStateError) {
    return null;
  }
  final normalized = error.message.toLowerCase();
  if (normalized.contains('transport is closed')) {
    return 'transport_closed';
  }
  if (normalized.contains('connection closed')) {
    return 'connection_closed';
  }
  return null;
}

String _diagnosticSshChannelOpenReason(String description) {
  final normalized = description.toLowerCase();
  if (normalized.contains('administratively prohibited')) {
    return 'administratively_prohibited';
  }
  if (normalized.contains('resource shortage')) {
    return 'resource_shortage';
  }
  if (normalized.contains('connect failed')) {
    return 'connect_failed';
  }
  if (normalized.contains('unknown channel type')) {
    return 'unknown_channel_type';
  }
  if (normalized.contains('open failed')) {
    return 'open_failed';
  }
  return 'channel_open_failed';
}

String _diagnosticSshResultErrorKind(String? error) {
  if (error == null || error.isEmpty) {
    return 'unknown';
  }
  if (error.startsWith('Authentication failed')) {
    return 'authentication_failed';
  }
  if (error.startsWith('Host key verification failed')) {
    return 'host_key_verification_failed';
  }
  if (error.startsWith('Connection failed')) {
    return 'connection_failed';
  }
  if (error.contains('timed out')) {
    return 'timeout';
  }
  return 'connection_error';
}

String _diagnosticSshCommandKind(String command) {
  final trimmed = command.trimLeft();
  if (trimmed.contains('FLUTTY_MODE=') ||
      trimmed.contains('__FLUTTY_COMPLETION__') ||
      trimmed.contains('__FLUTTY_ZSH_NATIVE_DONE__') ||
      trimmed.contains('__FLUTTY_HISTORY_DONE__')) {
    return 'shell_completion';
  }
  if (trimmed.startsWith('tmux ') ||
      trimmed.startsWith('tmux -u ') ||
      trimmed.contains(' tmux ') ||
      trimmed.contains('/tmux ')) {
    return 'tmux';
  }
  if (trimmed.contains(agentSessionDiscoveryExecDoneMarker)) {
    return 'agent_session_discovery';
  }
  if (trimmed.contains(agentActiveSessionMetadataCommandMarker)) {
    return 'active_session_metadata';
  }
  if (trimmed.contains(_automaticPortWatcherSnapshotBeginMarker)) {
    return 'automatic_port_watcher';
  }
  if (trimmed.contains(_automaticPortDiscoveryDoneMarker)) {
    return 'automatic_port_discovery';
  }
  if (trimmed.contains('command -v')) {
    return 'command_detection';
  }
  if (trimmed.contains('__flutty_tmux_exec_done__')) {
    return 'tmux_marked_exec';
  }
  return 'ssh_exec';
}

/// Whether [remoteVersion] — the SSH server identification string, e.g.
/// `SSH-2.0-OpenSSH_for_Windows_9.5` — indicates a Windows remote host.
///
/// Windows OpenSSH launches `cmd.exe` or PowerShell (not a POSIX shell) for
/// interactive sessions and exec channels, so POSIX-only behaviour (the
/// truecolor login-shell bootstrap, tmux/MonkeyMux, `~/.profile` sourcing,
/// shell completion, agent-session discovery) must be skipped when this is
/// true. Returns `false` when the identification string is unknown so hosts
/// default to the POSIX path.
bool remoteVersionIndicatesWindows(String? remoteVersion) {
  if (remoteVersion == null || remoteVersion.isEmpty) {
    return false;
  }
  return remoteVersion.toLowerCase().contains('windows');
}

/// Wraps a transport and captures the server host key from the handshake.
@visibleForTesting
class HostKeyCapturingSshSocket implements SSHSocket, HostKeySource {
  /// Captures the host key from the handshake that flows through [_delegate].
  HostKeyCapturingSshSocket(this._delegate)
    : _hostKeyParser = _SshHostKeyParser() {
    _stream = _delegate.stream.map((chunk) {
      _hostKeyParser.addChunk(chunk);
      return chunk;
    });
  }

  final SSHSocket _delegate;
  final _SshHostKeyParser _hostKeyParser;
  late final Stream<Uint8List> _stream;

  @override
  Future<Uint8List> get hostKeyBytes => _hostKeyParser.hostKeyBytes;

  @override
  Stream<Uint8List> get stream => _stream;

  @override
  StreamSink<List<int>> get sink => _delegate.sink;

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<void> flush() => _delegate.flush();

  @override
  Future<void> get done => _delegate.done;

  @override
  void destroy() => _delegate.destroy();
}

class _SshHostKeyParser {
  static const _maxBufferedBytes = 256 * 1024;

  final BytesBuilder _buffer = BytesBuilder(copy: false);
  final Completer<Uint8List> _hostKeyBytes = Completer<Uint8List>();
  final BytesBuilder _versionBuffer = BytesBuilder(copy: false);
  bool _versionSeen = false;

  Future<Uint8List> get hostKeyBytes => _hostKeyBytes.future;

  void addChunk(Uint8List chunk) {
    if (_hostKeyBytes.isCompleted) {
      return;
    }

    if (!_versionSeen) {
      _consumeVersionBytes(chunk);
      return;
    }

    _buffer.add(chunk);
    _failIfBufferLimitExceeded(
      _buffer.length,
      context:
          'SSH handshake packet buffer exceeded '
          '$_maxBufferedBytes bytes before the host key was parsed.',
    );
    _parsePackets();
  }

  void _consumeVersionBytes(Uint8List chunk) {
    _versionBuffer.add(chunk);
    _failIfBufferLimitExceeded(
      _versionBuffer.length,
      context:
          'SSH identification exchange exceeded $_maxBufferedBytes bytes '
          'before a protocol version line was received.',
    );
    final bytes = _versionBuffer.takeBytes();
    var searchStart = 0;
    while (true) {
      final newlineIndex = bytes.indexOf(0x0A, searchStart);
      if (newlineIndex == -1) {
        _versionBuffer.add(bytes.sublist(searchStart));
        return;
      }

      final lineBytes = bytes.sublist(searchStart, newlineIndex + 1);
      final line = utf8.decode(lineBytes, allowMalformed: true).trim();
      searchStart = newlineIndex + 1;
      if (!line.startsWith('SSH-')) {
        continue;
      }

      _versionSeen = true;
      if (searchStart < bytes.length) {
        _buffer.add(bytes.sublist(searchStart));
        _parsePackets();
      }
      return;
    }
  }

  void _parsePackets() {
    final data = _buffer.takeBytes();
    var offset = 0;
    while (!_hostKeyBytes.isCompleted && data.length - offset >= 5) {
      final packetLength = readSshUint32(data, offset);
      if (packetLength + 4 > _maxBufferedBytes) {
        _fail(
          'SSH handshake packet length $packetLength exceeds the '
          '$_maxBufferedBytes-byte host-key capture limit.',
        );
        return;
      }
      if (packetLength < 1 || data.length - offset < packetLength + 4) {
        break;
      }

      final paddingLength = data[offset + 4];
      final payloadLength = packetLength - paddingLength - 1;
      if (payloadLength > 0) {
        final payloadStart = offset + 5;
        final payloadEnd = payloadStart + payloadLength;
        final payload = Uint8List.sublistView(data, payloadStart, payloadEnd);
        _tryCaptureHostKey(payload);
      }

      offset += packetLength + 4;
    }

    if (offset < data.length) {
      _buffer.add(data.sublist(offset));
    }
  }

  void _failIfBufferLimitExceeded(int length, {required String context}) {
    if (length > _maxBufferedBytes) {
      _fail(context);
    }
  }

  void _fail(String message) {
    if (_hostKeyBytes.isCompleted) {
      return;
    }
    _hostKeyBytes.completeError(HostKeyVerificationException(message));
  }

  void _tryCaptureHostKey(Uint8List payload) {
    if (payload.isEmpty) {
      return;
    }

    final messageId = payload[0];
    if (messageId != 31 && messageId != 33) {
      return;
    }

    final hostKey = readSshString(payload, 1);
    if (hostKey == null || !looksLikeSshHostKeyBlob(hostKey)) {
      return;
    }

    _hostKeyBytes.complete(Uint8List.fromList(hostKey));
  }
}

const _automaticPortDiscoveryDoneMarker = '__monkeyssh_port_discovery_done__';
const _automaticPortDiscoveryUnavailableMarker =
    '__monkeyssh_port_discovery_unavailable__';
const _automaticPortDiscoveryShellPidsMarker =
    '__monkeyssh_shell_descendant_pids__:';
const _automaticPortWatcherSnapshotBeginMarker =
    '__monkeyssh_port_snapshot_begin__';
const _automaticPortWatcherSnapshotEndMarker =
    '__monkeyssh_port_snapshot_end__';

/// A reachable remote TCP listener discovered during automatic forwarding.
typedef RemoteTcpListener = ({String host, int port, bool isShellRelated});

/// Stable identity for one remote listener.
typedef RemoteTcpListenerKey = ({String host, int port});

final _lsofPidLinePattern = RegExp(r'^p(\d+)$');
final _listenerEndpointPattern = RegExp(r'(\S+)(?::|\.)(\d+)(?=\s|$)');
final _ssPidPattern = RegExp(r'pid=(\d+)');

/// Extracts listening TCP ports and reachable loopback targets from remote
/// `ss`, `netstat`, `lsof`, or PowerShell output.
Map<RemoteTcpListenerKey, RemoteTcpListener> parseRemoteListeningTcpListeners(
  String output,
) {
  final listeners = <RemoteTcpListenerKey, RemoteTcpListener>{};
  final priorities = <RemoteTcpListenerKey, int>{};
  final shellDescendantPids = <int>{};
  int? lsofPid;
  bool? lsofIsIpv6;
  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    if (line.startsWith(_automaticPortDiscoveryShellPidsMarker)) {
      shellDescendantPids.addAll(
        line
            .substring(_automaticPortDiscoveryShellPidsMarker.length)
            .split(',')
            .map(int.tryParse)
            .whereType<int>(),
      );
      continue;
    }
    final lsofPidMatch = _lsofPidLinePattern.firstMatch(line);
    if (lsofPidMatch != null) {
      lsofPid = int.parse(lsofPidMatch.group(1)!);
      lsofIsIpv6 = null;
      continue;
    }
    if (line == 'tIPv4' || line == 'tIPv6') {
      lsofIsIpv6 = line == 'tIPv6';
      continue;
    }
    final directPort = int.tryParse(line);
    if (directPort != null) {
      if (directPort >= 1 && directPort <= 65535) {
        final key = remoteTcpListenerKey('localhost', directPort);
        listeners[key] = (
          host: 'localhost',
          port: directPort,
          isShellRelated: false,
        );
        priorities[key] = 0;
      }
      continue;
    }
    if (!line.toUpperCase().contains('LISTEN') && !line.startsWith('n')) {
      continue;
    }
    final endpointMatch = _listenerEndpointPattern.firstMatch(
      line.startsWith('n') ? line.substring(1) : line,
    );
    if (endpointMatch == null) {
      continue;
    }
    final port = int.tryParse(endpointMatch.group(2)!);
    final target = _automaticPortForwardTarget(
      endpointMatch.group(1)!,
      listenerLine: line,
      lsofIsIpv6: lsofIsIpv6,
    );
    if (port == null || port < 1 || port > 65535 || target == null) {
      continue;
    }
    final listenerPids = {
      if (line.startsWith('n')) ?lsofPid,
      ..._ssPidPattern
          .allMatches(line)
          .map((match) => int.tryParse(match.group(1)!))
          .whereType<int>(),
    };
    final isShellRelated = listenerPids.any(shellDescendantPids.contains);
    final key = remoteTcpListenerKey(target.host, port);
    final currentPriority = priorities[key];
    final currentListener = listeners[key];
    if (currentPriority == null ||
        target.priority < currentPriority ||
        (target.priority == currentPriority &&
            isShellRelated &&
            !(currentListener?.isShellRelated ?? false))) {
      listeners[key] = (
        host: key.host,
        port: port,
        isShellRelated: isShellRelated,
      );
      priorities[key] = target.priority;
    }
  }
  return listeners;
}

/// Canonical listener identity used by discovery and manual-forward exclusions.
RemoteTcpListenerKey remoteTcpListenerKey(String host, int port) =>
    (host: _canonicalRemoteTcpListenerHost(host), port: port);

/// Listener identities excluded by a saved loopback target.
///
/// `localhost` is ambiguous across platforms, so saved rules using it reserve
/// both loopback families while concrete discovered addresses remain distinct.
Set<RemoteTcpListenerKey> remoteTcpListenerExclusionKeys(
  String host,
  int port,
) {
  if (normalizeHostLiteral(host) == 'localhost') {
    return {
      remoteTcpListenerKey(InternetAddress.loopbackIPv4.address, port),
      remoteTcpListenerKey(InternetAddress.loopbackIPv6.address, port),
    };
  }
  return {remoteTcpListenerKey(host, port)};
}

Set<RemoteTcpListenerKey> _manualListenerExclusions(
  Iterable<ActiveTunnelInfo> tunnels,
) => tunnels
    .where(
      (tunnel) =>
          !tunnel.isAutomatic && isPortForwardLoopbackHost(tunnel.remoteHost),
    )
    .expand(
      (tunnel) =>
          remoteTcpListenerExclusionKeys(tunnel.remoteHost, tunnel.remotePort),
    )
    .toSet();

/// Maps wildcard binds and the default loopback names onto `127.0.0.1` or
/// `::1`; other addresses (including other `127.x` hosts) stay distinct.
String _canonicalRemoteTcpListenerHost(String host) {
  final normalized = normalizeHostLiteral(host);
  final kind = classifyLoopbackHost(normalized);
  if (kind.isWildcard ||
      normalized == 'localhost' ||
      normalized == '127.0.0.1' ||
      normalized == '::1') {
    return kind.isIpv6
        ? InternetAddress.loopbackIPv6.address
        : InternetAddress.loopbackIPv4.address;
  }
  return normalized;
}

final _tcp6ListenerLinePattern = RegExp(
  r'(^|\s)tcp6(?:\s|$)',
  caseSensitive: false,
);

/// Returns the loopback target that reaches a discovered listener address.
///
/// A loopback address keeps priority 0. A wildcard bind maps to the loopback
/// address of its family at priority 1, unless it is scoped to a device
/// (`0.0.0.0%eth0`), which loopback traffic cannot reach.
({String host, int priority})? _automaticPortForwardTarget(
  String value, {
  required String listenerLine,
  bool? lsofIsIpv6,
}) {
  final address = normalizeHostLiteral(value);
  final kind = classifyLoopbackHost(address);
  if (kind.isLoopback) {
    return (host: address, priority: 0);
  }
  final isWildcard = address == '*' || (kind.isWildcard && address.isNotEmpty);
  if (!isWildcard || value.contains('%')) {
    return null;
  }
  final isIpv6 = address == '*'
      ? (lsofIsIpv6 ?? false) || _tcp6ListenerLinePattern.hasMatch(listenerLine)
      : kind.isIpv6;
  return (
    host: isIpv6
        ? InternetAddress.loopbackIPv6.address
        : InternetAddress.loopbackIPv4.address,
    priority: 1,
  );
}

/// Builds a stable remote shell-lineage marker for one SSH endpoint.
String buildSshShellLineageToken(SshConnectionConfig config, {int? hostId}) =>
    sha256
        .convert(
          utf8.encode(
            '${hostId ?? 0}:${config.username}@'
            '${config.hostname.toLowerCase()}:${config.port}',
          ),
        )
        .toString()
        .substring(0, 24);

String _sshEndpointKey(SshConnectionConfig config) {
  final endpoint =
      '${config.username}@${config.hostname.toLowerCase()}:${config.port}';
  final jumpHost = config.jumpHost;
  return jumpHost == null
      ? endpoint
      : '${_sshEndpointKey(jumpHost)}->$endpoint';
}

/// The private OSC with which a MonkeyMux server tags each window replay with
/// the window it paints (`remote/monkeymux` `monkeyMuxReplayWindowOSC`).
const monkeyMuxReplayWindowOsc = '7502';

final _givenUpSftpClients = Expando<bool>();

/// Tells holders of a shared client when to ask [SshSession.sftp] again.
extension SharedSftpClient on SftpClient {
  /// Whether it is closed, or only there for transfers that already use it.
  bool get isGivenUp => isClosed || (_givenUpSftpClients[this] ?? false);
}

/// An active SSH session.
class SshSession {
  /// Creates a new [SshSession].
  SshSession({
    required this.connectionId,
    required this.hostId,
    required this.client,
    required this.config,
    this.dependentClients = const <SSHClient>[],
    this.terminalThemeLightId,
    this.terminalThemeDarkId,
    this.terminalFontSize,
    this.connectedHostIdentity,
    this.hostKeyFingerprint,
    HostProject? project,
    RemoteMuxBackend? projectBackend,
    this.isAutoRestored = false,
    bool canShareWithProjects = false,
    bool clipboardSharingEnabled = false,
    bool localClipboardReadEnabled = false,
    String? monkeyMuxClientId,
  }) : _project = project,
       _projectBackend = projectBackend,
       _canShareWithProjects = canShareWithProjects,
       _clipboardSharingEnabled = clipboardSharingEnabled,
       _localClipboardReadEnabled = localClipboardReadEnabled,
       monkeyMuxClientId =
           monkeyMuxClientId ?? _createMonkeyMuxClientId(connectionId),
       createdAt = DateTime.now();

  static const _shellIoDiagnosticsInterval = Duration(seconds: 1);
  static const _defaultPortForwardStartTimeout = Duration(seconds: 10);
  static const _defaultRemoteForwardCancelTimeout = Duration(seconds: 5);
  static const _automaticPortDiscoveryTimeout = Duration(seconds: 8);
  static const _automaticPortWatcherStartTimeout = Duration(seconds: 10);
  static const _sftpOpenRetryDelays = [
    Duration(milliseconds: 250),
    Duration(milliseconds: 750),
  ];

  /// A server that answered this recently is at work and not stuck.
  static const _sftpRecentAnswer = Duration(seconds: 2);

  /// How long a server may be silent before its transfers are given up.
  static const _sftpSilenceLimit = Duration(seconds: 30);

  static const _previewLineCount = 17;
  static const _previewMaxChars = 1700;
  static final _monkeyMuxClientIdRandom = math.Random.secure();
  static final _previewSanitizerPattern = RegExp(r'[\x00-\x08\x0B-\x1F\x7F]');
  static final _windowTitleSanitizerPattern = RegExp(r'[\x00-\x1F\x7F]');

  static String _createMonkeyMuxClientId(int connectionId) {
    final random = List<String>.generate(
      4,
      (_) => _monkeyMuxClientIdRandom
          .nextInt(1 << 32)
          .toRadixString(16)
          .padLeft(8, '0'),
      growable: false,
    ).join();
    return 'monkeyssh-$connectionId-$random';
  }

  /// The connection ID for this active session.
  final int connectionId;

  /// Opaque identity digest of the saved host row used to establish this
  /// connection, or `null` for synthetic/test sessions.
  final String? connectedHostIdentity;

  /// Fingerprint of the host key this connection was verified with, or `null`
  /// for synthetic/test sessions.
  final String? hostKeyFingerprint;

  /// Whether the app brought this connection back by itself (without an
  /// attached terminal or shell yet).
  final bool isAutoRestored;

  /// Unique foreground-client identity shared by MonkeyMux attach and control
  /// channels for this SSH session.
  final String monkeyMuxClientId;

  /// The host ID this session is connected to.
  final int hostId;

  /// The project this logical session was opened for, independent of later host edits.
  HostProject? get project => _project;
  HostProject? _project;

  /// Null for a plain login shell.
  RemoteMuxBackend? get projectBackend => _projectBackend;
  RemoteMuxBackend? _projectBackend;

  /// Opened as a normal host login before projects existed on this host.
  final bool _canShareWithProjects;

  void _assignRestoredProject(
    Host host,
    HostProject entry, {
    required bool useHostThemeOverrides,
  }) {
    assert(isUnclaimedRestore);
    _project = entry;
    _projectBackend = host.projectBackend;
    terminalThemeLightId = useHostThemeOverrides
        ? entry.themes.light ?? host.terminalThemeLightId
        : null;
    terminalThemeDarkId = useHostThemeOverrides
        ? entry.themes.dark ?? host.terminalThemeDarkId
        : null;
    _notifyMetadataChanged();
  }

  void _adoptProject(
    Host host,
    HostProject entry, {
    required bool useHostThemeOverrides,
  }) {
    assert(_project == null && _canShareWithProjects);
    _project = entry;
    _projectBackend = host.projectBackend;
    if (useHostThemeOverrides) {
      if (entry.themes.light != null) {
        terminalThemeLightId = entry.themes.light;
      }
      if (entry.themes.dark != null) {
        terminalThemeDarkId = entry.themes.dark;
      }
    }
    _notifyMetadataChanged();
  }

  /// A recovery login can be claimed only before anything has attached.
  bool get isUnclaimedRestore => project == null && isUnopenedRestore;

  /// Recovery has not yet attached any shell, workspace or native chat.
  bool get isUnopenedRestore =>
      isAutoRestored &&
      terminal == null &&
      resumableShell == null &&
      remoteMuxSessionName == null &&
      activeNativeAcpSessionKey == null;

  /// Only plain shells set their directory at login. Muxes set it on creation.
  String? get loginDirectory =>
      projectBackend == null ? project?.directory : null;

  _ProjectTransport? _projectTransport;

  /// The SSH client.
  final SSHClient client;

  /// OpenSSH public key that completed login, independent of saved host edits
  /// and the other identities tried during automatic authentication.
  String? get authenticatedPublicKey {
    final blob = client.authenticatedPublicKey;
    return blob == null
        ? null
        : '${SSHHostKey.getType(blob)} ${base64Encode(blob)}';
  }

  /// The SSH server identification string reported during the handshake, e.g.
  /// `SSH-2.0-OpenSSH_for_Windows_9.5`. Null until the handshake completes.
  String? get remoteSoftwareVersion => client.remoteVersion;

  /// Whether the remote host is Windows (its default shell is `cmd.exe` or
  /// PowerShell rather than a POSIX shell), detected from
  /// [remoteSoftwareVersion].
  ///
  /// When true, POSIX-only session behaviour — the truecolor login-shell
  /// bootstrap, tmux detection and `~/.profile` sourcing — is skipped because
  /// those commands fail on `cmd.exe`/PowerShell (e.g.
  /// `'exec' is not recognized...`). MonkeyMux, agent-session discovery and
  /// shell completion instead take Windows-aware paths (a ConPTY helper and
  /// PowerShell `-EncodedCommand` probes respectively).
  bool get remoteIsWindows =>
      remoteVersionIndicatesWindows(remoteSoftwareVersion);

  /// The connection configuration.
  final SshConnectionConfig config;

  /// Stable marker inherited by remote descendants from this host endpoint.
  late final String shellLineageToken = buildSshShellLineageToken(
    config,
    hostId: hostId,
  );

  /// Additional clients that should be closed with the session client.
  final List<SSHClient> dependentClients;

  /// Session-specific light theme override.
  String? terminalThemeLightId;

  /// Session-specific dark theme override.
  String? terminalThemeDarkId;

  /// Session-specific terminal font size override.
  double? terminalFontSize;

  /// The user chose the terminal or left a chat on this live connection.
  /// A null chat key alone also describes an initial, undecided viewport.
  bool hasExplicitTerminalSelection = false;

  /// Native ACP session currently focused instead of the terminal viewport.
  AcpSessionKey? activeNativeAcpSessionKey;

  /// In-memory display title for the focused native ACP session.
  String? activeNativeAcpDisplayTitle;

  /// Bounded in-memory conversation preview for the focused native session.
  String? get activeNativeAcpPreview {
    _buildPendingNativeAcpPreview();
    return _activeNativeAcpPreview;
  }

  String? _activeNativeAcpPreview;
  set activeNativeAcpPreview(String? preview) {
    _buildPendingNativeAcpPreview();
    _activeNativeAcpPreview = preview;
  }

  /// Role-aware live preview for the focused native session.
  AcpNativePreviewSnapshot? get activeNativeAcpPreviewSnapshot {
    _buildPendingNativeAcpPreview();
    return _activeNativeAcpPreviewSnapshot;
  }

  AcpNativePreviewSnapshot? _activeNativeAcpPreviewSnapshot;
  set activeNativeAcpPreviewSnapshot(AcpNativePreviewSnapshot? snapshot) {
    _buildPendingNativeAcpPreview();
    _activeNativeAcpPreviewSnapshot = snapshot;
  }

  AcpPreviewBuilder? _pendingNativeAcpPreview;

  // Building one walks the transcript, which streams many times a second, so
  // it waits until somebody reads it.
  void _buildPendingNativeAcpPreview() {
    final build = _pendingNativeAcpPreview;
    if (build == null) return;
    _pendingNativeAcpPreview = null;
    final (:text, :snapshot) = build();
    _activeNativeAcpPreview = text;
    _activeNativeAcpPreviewSnapshot = snapshot;
  }

  /// Whether a preview of this session is on screen, such as its card on Home
  /// ([previewedConnectionsProvider]). Previews are kept up to date only then.
  final previewed = ValueNotifier(false);

  /// The terminal multiplexer backend currently attached in this session.
  ///
  /// Changing it drops the OSC 7501 program status of whatever drew the
  /// terminal before.
  RemoteMuxBackend? get remoteMuxBackend => _remoteMuxBackend;
  set remoteMuxBackend(RemoteMuxBackend? value) {
    if (_remoteMuxBackend == value) return;
    _remoteMuxBackend = value;
    _programStatusRecords.clear();
    _plainProgramStatus = null;
    _muxProgramStatus = null;
    _muxProgramStatusReporter = false;
    _runtime._syncKittyGraphicsAvailability();
    _notifyMetadataChanged();
    _notifyMuxAttachmentChanged();
  }

  RemoteMuxBackend? _remoteMuxBackend;

  /// Kitty graphics acknowledgements stay off behind a multiplexer, which
  /// routes only the replies it expects; see
  /// [Terminal.kittyGraphicsTransmissionReplies].
  bool get _kittyGraphicsTransmissionReplies =>
      remoteMuxBackend != RemoteMuxBackend.monkeyMux &&
      remoteMuxBackend != RemoteMuxBackend.tmux;

  bool _canTerminalResizeFromHost() =>
      remoteMuxBackend == RemoteMuxBackend.monkeyMux;

  /// The terminal multiplexer session name currently attached in this session.
  String? get remoteMuxSessionName => _remoteMuxSessionName;
  set remoteMuxSessionName(String? value) {
    if (value == _remoteMuxSessionName) return;
    _remoteMuxSessionName = value;
    if (value != null) _hasOpenedMux = true;
    _notifyMetadataChanged();
    _notifyMuxAttachmentChanged();
  }

  String? _remoteMuxSessionName;
  bool _hasOpenedMux = false;

  /// Whether the terminal has left its multiplexer for a plain shell, rather
  /// than having yet to attach to one.
  bool get hasLeftMux => _hasOpenedMux && _remoteMuxSessionName == null;

  /// Multiplexer session that owned the foreground window the last time the
  /// terminal UI published its window list.
  ///
  /// Terminal (OSC) notifications arrive on the attached foreground stream,
  /// so the active window at publish time is the window a newly shown
  /// notification belongs to. Stamped onto notification payloads so a tap
  /// can return to the emitting window. Opaque routing identifiers only —
  /// never window names, titles, commands, or paths. Null when no window
  /// list has been published (plain shell or undiscovered mux).
  String? activeMuxWindowSessionName;

  /// Index of the foreground window inside [activeMuxWindowSessionName].
  int? activeMuxWindowIndex;

  /// Stable ID (for example `@7`) of the foreground window, when reported.
  String? activeMuxWindowId;

  /// Navigator title of the foreground window, for notification text only.
  ///
  /// Held in memory so a terminal notification can say which window the tap
  /// opens; it is never written into a notification payload.
  String? activeMuxWindowTitle;

  /// Navigator secondary title of the foreground window, for notification
  /// text only. See [activeMuxWindowTitle].
  String? activeMuxWindowSubtitle;

  /// Whether the attached MonkeyMux server publishes its shared PTY grid size.
  bool monkeyMuxViewportClippingEnabled = false;

  /// Whether no app screen shows this session's terminal: the app is in the
  /// background, or each screen that shows the session is covered or shows
  /// something in the terminal's place. Kept with the session, so a
  /// multiplexer it attaches to later, or over a new control connection,
  /// learns it.
  bool get terminalViewHidden => _terminalViewHidden;
  bool _terminalViewHidden = false;
  set terminalViewHidden(bool hidden) {
    _terminalViewHidden = hidden;
    if (!hidden) _runtime.showPacedOutput();
  }

  /// Blocks OSC 52, kitty clipboard and polling while a terminal target is
  /// unverified, even if a settings update reaches this session meanwhile.
  bool get clipboardAccessSuspended => _clipboardAccessSuspended;
  bool _clipboardAccessSuspended = false;
  int _clipboardGeneration = 0;

  set clipboardAccessSuspended(bool suspended) {
    _clipboardAccessSuspended = suspended;
    if (suspended) {
      // A read or paste grant from the previous window cannot follow a switch.
      _clipboardGeneration++;
      kittyClipboard.abandonChannel();
    }
  }

  bool _clipboardSharingEnabled;
  bool _localClipboardReadEnabled;

  /// Whether OSC 52 clipboard sharing is enabled for this session.
  bool get clipboardSharingEnabled =>
      !clipboardAccessSuspended && _clipboardSharingEnabled;
  set clipboardSharingEnabled(bool enabled) =>
      _clipboardSharingEnabled = enabled;

  /// Whether the remote side may read the local clipboard.
  bool get localClipboardReadEnabled =>
      !clipboardAccessSuspended && _localClipboardReadEnabled;
  set localClipboardReadEnabled(bool enabled) =>
      _localClipboardReadEnabled = enabled;

  /// When the session was created.
  final DateTime createdAt;

  final ClipboardSharingService _clipboardSharingService =
      const ClipboardSharingService();

  /// Answers the kitty clipboard protocol (OSC 5522) under the same settings
  /// as OSC 52, and sends paste events to programs that set mode 5522.
  late final KittyClipboardHandler kittyClipboard = KittyClipboardHandler(
    canWrite: () => clipboardSharingEnabled,
    canRead: () => clipboardSharingEnabled && localClipboardReadEnabled,
    sendReply: (data) {
      if (!_runtime.hasShell) return false;
      _runtime.writeToShell(data);
      return true;
    },
    connectionId: () => connectionId,
  );

  late final _SshSessionRuntime _runtime = _SshSessionRuntime(this);

  TerminalThemeData? _configuredTerminalTheme;
  TerminalThemeData? _terminalTheme;
  final _terminalColorOverrides = TerminalOscColorOverrides();

  /// The active terminal theme used to answer remote OSC color queries.
  TerminalThemeData? get terminalTheme => _terminalTheme;

  /// The user-configured base terminal theme without remote OSC color overrides.
  TerminalThemeData? get configuredTerminalTheme => _configuredTerminalTheme;

  /// Immutable snapshot of active remote OSC color overrides, if any.
  TerminalOscColorOverridesSnapshot? get terminalColorOverridesSnapshot =>
      _terminalColorOverrides.snapshot();

  /// Updates the active terminal theme and notifies preview listeners.
  set terminalTheme(TerminalThemeData? theme) {
    setTerminalTheme(theme);
  }

  /// Whether the foreground app requested xterm color-scheme update reports.
  bool get terminalColorSchemeUpdatesMode =>
      _runtime.terminalColorSchemeUpdatesMode;

  /// Whether the remote requested win32-input-mode (DEC private mode 9001).
  ///
  /// Only Windows ConPTY (conhost) requests this mode, so it doubles as a
  /// protocol-level signal that a ConPTY sits between MonkeySSH and the
  /// foreground app.
  bool get terminalWin32InputMode => _runtime.terminalWin32InputMode;

  /// Whether the current shell queried its ANSI palette at or after [instant].
  ///
  /// ConPTY forwards OSC 4 palette queries from foreground TUIs even when it
  /// consumes their OSC 10/11 default-color queries. A bare Windows shell does
  /// not interrogate the palette, so this is safe evidence that a delayed
  /// default-color report belongs to a TUI rather than the command prompt.
  bool hasTerminalPaletteQuerySince(DateTime instant) {
    final lastQueryAt = _lastTerminalPaletteQueryAt;
    return lastQueryAt != null && !lastQueryAt.isBefore(instant);
  }

  /// Tracks OSC 8 hyperlinks rendered in the persistent terminal.
  final terminalHyperlinkTracker = TerminalHyperlinkTracker();

  /// Tracks semantic command locations for previous-command navigation.
  final terminalCommandMarkTracker = TerminalCommandMarkTracker();

  /// Number of semantic command marks retained in terminal scrollback.
  int get terminalCommandMarkCount => terminalCommandMarkTracker.markCount;

  final _previewListeners = <VoidCallback>{};
  final _metadataListeners = <VoidCallback>{};
  final _muxAttachmentListeners = <VoidCallback>{};
  final _connectionHealthFailures =
      StreamController<_SshConnectionHealthFailure>.broadcast();
  final _terminalNotificationParser = TerminalNotificationParser();
  final _terminalNotifications =
      StreamController<TerminalNotificationRequest>.broadcast();
  bool _connectionHealthFailureReported = false;
  String? _terminalPreview;
  TerminalPreviewSnapshot? _terminalPreviewSnapshot;
  String? _windowTitle;
  String? _iconName;
  Uri? _workingDirectory;
  String? _terminalReportedRemoteHost;
  TerminalShellStatus? _shellStatus;
  int? _lastExitCode;
  TerminalProgress? _terminalProgress;
  final _programStatusRecords = TerminalProgramStatusRecords();
  TerminalProgramStatus? _plainProgramStatus;
  TerminalProgramStatus? _muxProgramStatus;
  bool _muxProgramStatusReporter = false;
  SftpClient? _sftpClient;
  Future<SftpClient>? _sftpClientFuture;

  /// Discarded clients that a transfer may still use, until they close.
  final _retiredSftpClients = <SftpClient, Timer>{};

  /// The persistent terminal for this session. Created on first shell open.
  Terminal? get terminal => _runtime.terminal;

  /// Monotonic count of shell output chunks received from the remote.
  ///
  /// Callers use it as evidence that the remote actually sent something, so a
  /// repaint can be demanded only when one demonstrably never arrived.
  int get shellOutputChunkSequence => _runtime.shellOutputChunkSequence;

  /// A plain-text preview of the latest terminal content.
  String? get terminalPreview => _terminalPreview;

  /// A styled preview of the latest terminal content.
  TerminalPreviewSnapshot? get terminalPreviewSnapshot =>
      _terminalPreviewSnapshot;

  Stream<_SshConnectionHealthFailure> get _connectionHealthFailureStream =>
      _connectionHealthFailures.stream;

  /// Desktop-notification requests emitted by the remote shell via OSC 9 / 777
  /// / 99 escape sequences.
  Stream<TerminalNotificationRequest> get terminalNotifications =>
      _terminalNotifications.stream;

  /// Routes a private OSC sequence exactly as the live terminal does. Exposed so
  /// tests can exercise the OSC dispatch without a real shell channel.
  @visibleForTesting
  void debugHandlePrivateOsc(String code, List<String> args) =>
      _handlePrivateOsc(code, args);

  /// The terminal-output coalescing interval. Exposed so tests can hold
  /// buffered output deterministically instead of racing the real timer.
  @visibleForTesting
  Duration get debugTerminalOutputFlushInterval =>
      _runtime.debugTerminalOutputFlushInterval;

  @visibleForTesting
  set debugTerminalOutputFlushInterval(Duration value) =>
      _runtime.debugTerminalOutputFlushInterval = value;

  /// Quiet period that debounces a coalesced MonkeyMux replay; tests lengthen
  /// it, with [debugMonkeyMuxReplayCoalesceMaxHold], so hold assertions cannot
  /// race wall-clock time on a loaded machine.
  @visibleForTesting
  Duration get debugMonkeyMuxReplayCoalesceQuietPeriod =>
      _runtime.debugMonkeyMuxReplayCoalesceQuietPeriod;

  @visibleForTesting
  set debugMonkeyMuxReplayCoalesceQuietPeriod(Duration value) =>
      _runtime.debugMonkeyMuxReplayCoalesceQuietPeriod = value;

  /// Longest a coalesced MonkeyMux replay is held however often chunks keep
  /// arriving. It bounds the hold even when the quiet period is longer.
  @visibleForTesting
  Duration get debugMonkeyMuxReplayCoalesceMaxHold =>
      _runtime.debugMonkeyMuxReplayCoalesceMaxHold;

  @visibleForTesting
  set debugMonkeyMuxReplayCoalesceMaxHold(Duration value) =>
      _runtime.debugMonkeyMuxReplayCoalesceMaxHold = value;

  /// Synchronously flushes buffered terminal/stdout output. Exposed so tests can
  /// trigger a coalesced flush without waiting on the real coalescing timer.
  @visibleForTesting
  void debugFlushPendingTerminalOutput() =>
      _runtime.debugFlushPendingTerminalOutput();

  /// Whether a native view has paused the parser that answers terminal queries.
  bool get terminalParsingPaused => _runtime._terminalParsingPaused;

  /// Pauses hidden terminal parsing while a native ACP viewport is active, or
  /// resumes it. Output that arrives while paused is dropped; resuming returns
  /// whether any was, so the terminal still shows the screen from before the
  /// pause.
  bool setTerminalParsingPaused({required bool paused}) =>
      _runtime.setTerminalParsingPaused(paused: paused);

  /// The latest terminal window title emitted by the remote session.
  String? get windowTitle => _windowTitle;

  /// The latest terminal icon name emitted by the remote session.
  String? get iconName => _iconName;

  /// The latest working-directory URI emitted through OSC 7, OSC 9;9,
  /// OSC 633, or OSC 1337.
  Uri? get workingDirectory => _workingDirectory;

  /// The latest shell integration status emitted through OSC 133 or OSC 633.
  TerminalShellStatus? get shellStatus => _shellStatus;

  /// The latest command exit code emitted through shell integration.
  int? get lastExitCode => _lastExitCode;

  /// The latest progress update emitted through OSC 9;4.
  TerminalProgress? get terminalProgress => _terminalProgress;

  /// Synchronizes OSC 9;4 progress metadata from an authoritative source.
  ///
  /// Returns whether progress changed. Metadata listeners are notified only
  /// when this call changes the session state.
  bool synchronizeTerminalProgress(TerminalProgress? progress) {
    if (_terminalProgress == progress) {
      return false;
    }
    _terminalProgress = progress;
    _notifyMetadataChanged();
    return true;
  }

  /// Clears active OSC 9;4 progress metadata.
  bool clearTerminalProgress() => synchronizeTerminalProgress(null);

  /// The most urgent OSC 7501 program status: this session's own records in a
  /// plain shell, or the active multiplexer window's once synchronized.
  TerminalProgramStatus? get programStatus =>
      remoteMuxBackend == null ? _plainProgramStatus : _muxProgramStatus;

  /// Whether the active multiplexer window's program speaks OSC 7501, so
  /// its OSC 9;4 progress is ignored even while it reports no status.
  bool get programStatusReporter =>
      remoteMuxBackend != null && _muxProgramStatusReporter;

  /// Synchronizes the active multiplexer window's OSC 7501 status and whether
  /// its program is a [programStatusReporter].
  ///
  /// Returns whether it changed. Metadata listeners are notified only when
  /// this call changes the session state.
  bool synchronizeProgramStatus(
    TerminalProgramStatus? status, {
    bool reporter = false,
  }) {
    if (_muxProgramStatus == status && _muxProgramStatusReporter == reporter) {
      return false;
    }
    _muxProgramStatus = status;
    _muxProgramStatusReporter = reporter;
    _notifyMetadataChanged();
    return true;
  }

  /// Latest known visible terminal dimensions in cells and pixels.
  TerminalWindowMetrics? get terminalWindowMetrics =>
      _runtime.terminalWindowMetrics;

  /// Records visible terminal dimensions used to answer size report queries.
  void updateTerminalWindowMetrics({
    required int columns,
    required int rows,
    required int pixelWidth,
    required int pixelHeight,
  }) => _runtime.updateTerminalWindowMetrics(
    columns: columns,
    rows: rows,
    pixelWidth: pixelWidth,
    pixelHeight: pixelHeight,
  );

  /// Adds a listener for terminal preview and preview-adjacent metadata changes.
  void addPreviewListener(VoidCallback listener) {
    _previewListeners.add(listener);
  }

  /// Removes a preview listener previously added with [addPreviewListener].
  void removePreviewListener(VoidCallback listener) {
    _previewListeners.remove(listener);
  }

  /// Adds a listener for metadata changes used by the live terminal screen.
  void addMetadataListener(VoidCallback listener) {
    _metadataListeners.add(listener);
  }

  /// Removes a metadata listener previously added with [addMetadataListener].
  void removeMetadataListener(VoidCallback listener) {
    _metadataListeners.remove(listener);
  }

  /// Adds a listener notified when [remoteMuxBackend] or
  /// [remoteMuxSessionName] changes.
  void addMuxAttachmentListener(VoidCallback listener) {
    _muxAttachmentListeners.add(listener);
  }

  /// Removes a listener previously added with [addMuxAttachmentListener].
  void removeMuxAttachmentListener(VoidCallback listener) {
    _muxAttachmentListeners.remove(listener);
  }

  void _notifyMuxAttachmentChanged() {
    for (final listener in _muxAttachmentListeners.toList(growable: false)) {
      listener();
    }
  }

  /// Persist a per-session terminal theme override.
  ///
  /// Returns `true` when the stored theme ID changed.
  bool setTerminalThemeId(String themeId, {required bool isDark}) {
    if (isDark) {
      if (terminalThemeDarkId == themeId) {
        return false;
      }
      terminalThemeDarkId = themeId;
      return true;
    }
    if (terminalThemeLightId == themeId) {
      return false;
    }
    terminalThemeLightId = themeId;
    return true;
  }

  /// Updates the active terminal theme.
  ///
  /// Returns `true` when the theme changed enough to repaint previews.
  bool setTerminalTheme(TerminalThemeData? theme) {
    _configuredTerminalTheme = theme;
    final effectiveTheme = theme == null
        ? null
        : _terminalColorOverrides.applyTo(theme);
    if (_terminalTheme == effectiveTheme) {
      _terminalTheme = effectiveTheme;
      return false;
    }
    _terminalTheme = effectiveTheme;
    _notifyPreviewChanged();
    return true;
  }

  void _recomputeTerminalThemeAfterRemoteColorChange() {
    final configuredTheme = _configuredTerminalTheme;
    _terminalTheme = configuredTheme == null
        ? null
        : _terminalColorOverrides.applyTo(configuredTheme);
  }

  bool _awaitingFirstShell = false;

  /// Allocates the terminal for layout before the first shell is requested.
  /// If the screen goes away during helper installation, the next screen
  /// still needs to prepare the startup command for this terminal.
  ({Terminal terminal, bool reuseShell}) prepareTerminal() {
    final existing = terminal;
    if (existing != null) {
      return (terminal: existing, reuseShell: !_awaitingFirstShell);
    }
    _awaitingFirstShell = true;
    return (terminal: getOrCreateTerminal(), reuseShell: false);
  }

  /// Ensure a [Terminal] exists and is wired to the shell streams.
  Terminal getOrCreateTerminal({int maxLines = 10000}) =>
      _runtime.getOrCreateTerminal(maxLines: maxLines);

  /// Active port forward tunnels.
  final Map<int, _ActiveTunnel> _activeTunnels = {};

  final _portForwardOperations = KeyedTaskGate<int>();
  final Set<int> _stoppingPortForwardIds = {};
  // A failed close must remain reachable after the tunnel disappears from
  // the live list. Retry only the failed operations, never the stop signals.
  final _tunnelCleanup = <int, Set<FutureOr<void> Function()>>{};
  final _portForwardChanges = StreamController<void>.broadcast(sync: true);
  final _closeStarted = Completer<void>();
  bool _isClosing = false;

  /// Whether this session has started closing and should not be reused.
  bool get isClosing => _isClosing;
  EngagementTimer? _automaticPortForwardTimer;
  SSHSession? _automaticPortForwardWatcherSession;
  // Cancelled in _stopAutomaticPortForwardWatcher().
  // ignore: cancel_subscriptions
  StreamSubscription<String>? _automaticPortForwardWatcherStdoutSubscription;
  StringBuffer? _automaticPortForwardWatcherSnapshot;
  Map<RemoteTcpListenerKey, RemoteTcpListener>?
  _automaticPortForwardLastWatcherSnapshot;
  Completer<bool>? _automaticPortForwardWatcherReady;
  bool _automaticPortForwardWatcherSnapshotUnavailable = false;
  bool _automaticPortDiscoveryUnavailable = false;
  MonkeyMuxService? _portDiscoveryMux;
  String? _automaticPortProxyHost;
  int _automaticPortForwardGeneration = 0;
  Future<void>? _automaticPortForwardRefresh;
  final _automaticPortForwardSnapshotQueue = SerialTaskQueue();
  final _automaticPortForwardConfiguration = SerialTaskQueue();
  final Map<RemoteTcpListenerKey, int>
  _automaticPortForwardIdsByRemoteListener = {};
  final Map<RemoteTcpListenerKey, int> _automaticPortForwardMisses = {};
  Set<RemoteTcpListenerKey> _automaticPortForwardExcludedListeners = const {};
  Set<String> _automaticPortForwardShellTokens = const {};
  Set<int> _automaticPortForwardProcessRoots = const {};
  bool _automaticPortForwardIncludeHostLevelListeners = true;
  int _nextAutomaticPortForwardId = -1;

  /// Completes when this SSH session begins closing.
  Future<void> get closed => _closeStarted.future;

  /// Get active tunnel info for display.
  List<ActiveTunnelInfo> get activeTunnels => _activeTunnels.entries
      .map(
        (e) => ActiveTunnelInfo(
          portForwardId: e.key,
          localHost: e.value.localHost,
          localPort: e.value.localPort,
          browserHost: e.value.browserHost,
          browserPort: e.value.browserPort,
          browserFallbackHost: e.value.browserFallbackHost,
          remoteHost: e.value.remoteHost,
          remotePort: e.value.remotePort,
          isLocal: e.value.isLocal,
          isDynamic: e.value.isDynamic,
          isAutomatic: e.value.isAutomatic,
          isShellRelated: e.value.isShellRelated,
        ),
      )
      .toList();

  /// Emits whenever this session starts or stops a port forward.
  Stream<void> get portForwardChanges => _portForwardChanges.stream;

  /// Timeout used while opening local and remote forwarding listeners.
  @visibleForTesting
  Duration get portForwardStartTimeout => _defaultPortForwardStartTimeout;

  /// Timeout used while waiting for the SSH server to confirm remote forward
  /// cancellation.
  @visibleForTesting
  Duration get remoteForwardCancelTimeout => _defaultRemoteForwardCancelTimeout;

  /// Interval between automatic remote-listener scans.
  @visibleForTesting
  Duration get automaticPortForwardDiscoveryInterval =>
      const Duration(seconds: 5);

  /// Remote ports currently owned by automatic forwarding.
  @visibleForTesting
  Set<int> get automaticForwardedRemotePorts => Set.unmodifiable(
    _automaticPortForwardIdsByRemoteListener.keys.map((key) => key.port),
  );

  /// Remote listener identities currently owned by automatic forwarding.
  @visibleForTesting
  Set<RemoteTcpListenerKey> get automaticForwardedRemoteListeners =>
      Set.unmodifiable(_automaticPortForwardIdsByRemoteListener.keys);

  /// Whether periodic automatic listener discovery is still scheduled.
  @visibleForTesting
  bool get automaticPortForwardDiscoveryActive =>
      _automaticPortForwardTimer != null;

  /// Whether a persistent automatic listener watcher is active.
  @visibleForTesting
  bool get automaticPortForwardWatcherActive =>
      _automaticPortForwardWatcherSession != null;

  /// Persistent mux pane roots used for shell-owned listener classification.
  Set<int> get automaticPortForwardProcessRoots =>
      Set.unmodifiable(_automaticPortForwardProcessRoots);

  /// Opens a local forwarding listener.
  @visibleForTesting
  Future<ServerSocket> bindPortForwardServerSocket(
    Object host,
    int port, {
    bool v6Only = false,
  }) => ServerSocket.bind(host, port, v6Only: v6Only);

  /// Live connection bookkeeping of a dynamic forward, or null when it is not
  /// running.
  @visibleForTesting
  ({int connections, int stopSignals, bool accepting})?
  dynamicForwardBookkeeping(int portForwardId) {
    final tunnel = _activeTunnels[portForwardId];
    if (tunnel == null || !tunnel.isDynamic) {
      return null;
    }
    return (
      connections: tunnel.connections.length,
      stopSignals: tunnel.connectionStops.length,
      accepting: !(tunnel.subscription?.isPaused ?? true),
    );
  }

  /// Whether this session owns an active tunnel for [portForwardId].
  bool isPortForwardActive(int portForwardId) =>
      activeTunnels.any((tunnel) => tunnel.portForwardId == portForwardId);

  /// Whether this session is currently starting or replacing [portForwardId].
  bool isPortForwardStarting(int portForwardId) =>
      _portForwardOperations.isRunning(portForwardId) &&
      !_stoppingPortForwardIds.contains(portForwardId) &&
      !isPortForwardActive(portForwardId);

  /// Starts a saved [portForward] on this SSH session.
  ///
  /// Dispatches through the public per-type methods so subclasses (including
  /// test fakes) can intercept each forward kind.
  Future<bool> startPortForward(PortForward portForward) {
    switch (portForward.forwardType) {
      case 'local':
        return startLocalForward(
          portForwardId: portForward.id,
          localHost: portForward.localHost,
          localPort: portForward.localPort,
          remoteHost: portForward.remoteHost,
          remotePort: portForward.remotePort,
        );
      case 'remote':
        return startRemoteForward(
          portForwardId: portForward.id,
          remoteHost: portForward.remoteHost,
          remotePort: portForward.remotePort,
          localHost: portForward.localHost,
          localPort: portForward.localPort,
        );
      case dynamicPortForwardType:
        return startDynamicForward(
          portForwardId: portForward.id,
          localPort: portForward.localPort,
        );
      default:
        return Future<bool>.value(false);
    }
  }

  /// Atomically replaces any active or starting tunnel with [portForward].
  Future<bool> replacePortForward(PortForward portForward) {
    if (_isClosing) {
      return Future<bool>.value(false);
    }
    return _runPortForwardOperation(portForward.id, () async {
      await _stopForward(portForward.id);
      if (_isClosing) {
        return false;
      }
      return _startPortForwardUnlocked(portForward);
    });
  }

  Future<bool> _startPortForwardUnlocked(PortForward portForward) {
    switch (portForward.forwardType) {
      case 'local':
        return _startLocalForward(
          portForwardId: portForward.id,
          localHost: portForward.localHost,
          localPort: portForward.localPort,
          remoteHost: portForward.remoteHost,
          remotePort: portForward.remotePort,
        );
      case 'remote':
        return _startRemoteForward(
          portForwardId: portForward.id,
          remoteHost: portForward.remoteHost,
          remotePort: portForward.remotePort,
          localHost: portForward.localHost,
          localPort: portForward.localPort,
        );
      case dynamicPortForwardType:
        return _startDynamicForward(
          portForwardId: portForward.id,
          localPort: portForward.localPort,
        );
      default:
        return Future<bool>.value(false);
    }
  }

  /// Get or create a shell session.
  ///
  /// When [command] is provided for a new shell, the foreground PTY runs that
  /// command directly instead of opening an interactive login shell first. If
  /// [returnToLoginShell] is true, completing that command replaces its channel
  /// with an interactive login shell without closing the SSH connection.
  ///
  /// Set [requestPty] to false for commands that already implement their own
  /// terminal protocol and PTY, such as MonkeyMux attach on native Windows.
  /// Avoiding the redundant OpenSSH ConPTY also preserves Kitty APC/DCS bytes.
  Future<SSHSession> getShell({
    SSHPtyConfig? pty,
    bool requestPty = true,
    bool forceNew = false,
    String? command,
    bool returnToLoginShell = false,
  }) {
    // From dispatch onwards, reopening must never repeat a startup command.
    _awaitingFirstShell = false;
    return _runtime.getShell(
      pty: pty,
      requestPty: requestPty,
      forceNew: forceNew,
      command: command,
      returnToLoginShell: returnToLoginShell,
    );
  }

  /// The current live channel and an opaque identity unique to that channel.
  /// Reading it never waits for or creates a replacement shell.
  ({Object id, SSHSession channel})? get resumableShell =>
      isClosing ? null : _runtime.resumableShell;

  /// True when a transport failure, rather than a user action, removed this
  /// connection. Persistent remote work may still be running.
  bool get transportLost => _transportLost;
  bool _transportLost = false;

  /// Shell stdout as a broadcast stream for screen re-attachment.
  Stream<String> get shellStdoutStream => _runtime.shellStdoutStream;

  /// Shell done event stream for screen re-attachment.
  Stream<void> get shellDoneStream => _runtime.shellDoneStream;

  /// Completion events for startup commands that return to a login shell.
  Stream<void> get shellCommandCompletedStream =>
      _runtime.shellCommandCompletedStream;

  /// Writes text to the currently active shell channel.
  void writeToShell(String data) => _runtime.writeToShell(data);

  /// Types a startup command into [shell], or into the shell that took its
  /// place if it did not start.
  void typeStartupCommand(SSHSession shell, String text) =>
      _runtime.typeStartupCommand(shell, text);

  /// Records a successfully displayed Kitty notification.
  void markTerminalNotificationPresented(TerminalNotificationRequest request) {
    _terminalNotificationParser.markPresented(request.identifier);
    if (request.reportsClose && _runtime.hasShell) {
      _runtime.writeToShell(
        buildKittyNotificationCloseReport(request.identifier, untracked: true),
      );
    }
  }

  /// Records an identified notification as closed without a protocol report.
  void markTerminalNotificationClosed(String? identifier) =>
      _terminalNotificationParser.markClosed(identifier);

  /// Records a local notification tap and emits the requested activation report.
  ///
  /// A requested close report is already emitted as `untracked` when native
  /// presentation succeeds because platform dismissal callbacks are not
  /// portable. A tap must not later claim that same close was tracked.
  void handleTerminalNotificationActivated(
    String? identifier, {
    required bool reportsActivation,
  }) {
    _terminalNotificationParser.markClosed(identifier);
    if (!reportsActivation || !_runtime.hasShell) return;
    _runtime.writeToShell(buildKittyNotificationActivationReport(identifier));
  }

  /// Resizes the currently active shell channel.
  void resizeShell(int width, int height, int pixelWidth, int pixelHeight) =>
      _runtime.resizeShell(width, height, pixelWidth, pixelHeight);

  /// Close only the interactive shell channel while keeping the SSH client.
  Future<void> closeShell({bool waitForStreams = true}) =>
      _runtime.closeShell(waitForStreams: waitForStreams);

  void _resetShellRuntimeMetadata() {
    final hadMetadata =
        _iconName != null ||
        _workingDirectory != null ||
        _shellStatus != null ||
        _lastExitCode != null ||
        _terminalProgress != null ||
        programStatus != null ||
        programStatusReporter ||
        terminalCommandMarkTracker.markCount > 0 ||
        _windowTitle != null ||
        _terminalColorOverrides.isNotEmpty;
    final hadPreview =
        _terminalPreview != null || _terminalPreviewSnapshot != null;
    terminalHyperlinkTracker.reset(keepTerminalReference: false);
    terminalCommandMarkTracker.reset(keepTerminalReference: false);
    _terminalNotificationParser.reset();
    final hadRemoteColors = _terminalColorOverrides.clear();
    _recomputeTerminalThemeAfterRemoteColorChange();
    _iconName = null;
    _workingDirectory = null;
    _terminalReportedRemoteHost = null;
    _shellStatus = null;
    _lastExitCode = null;
    _terminalProgress = null;
    _programStatusRecords.clear();
    _plainProgramStatus = null;
    _muxProgramStatus = null;
    _muxProgramStatusReporter = false;
    _terminalPreview = null;
    _terminalPreviewSnapshot = null;
    _windowTitle = null;
    _lastTerminalPaletteQueryAt = null;
    _lastVolunteeredThemeDefaultsAt = null;
    if (hadMetadata || hadRemoteColors) {
      _notifyMetadataChanged();
    } else if (hadPreview) {
      _notifyPreviewChanged();
    }
  }

  DateTime? _lastTerminalPaletteQueryAt;
  DateTime? _lastVolunteeredThemeDefaultsAt;

  /// A color interrogation arrives as a burst of palette queries; volunteer
  /// the default foreground/background reports once per burst rather than
  /// once per query.
  static const _volunteeredThemeDefaultsWindow = Duration(seconds: 1);

  bool _shouldVolunteerThemeDefaults() {
    final now = DateTime.now();
    final last = _lastVolunteeredThemeDefaultsAt;
    if (last != null &&
        now.difference(last) < _volunteeredThemeDefaultsWindow) {
      return false;
    }
    _lastVolunteeredThemeDefaultsAt = now;
    return true;
  }

  void _handleWindowTitleChange(String title) {
    final sanitizedTitle = _sanitizeWindowTitle(title);
    if (sanitizedTitle == _windowTitle) {
      return;
    }
    final hadTitle = _windowTitle != null;
    _windowTitle = sanitizedTitle;
    _runtime._recordWindowTitleChange();
    if (hadTitle != (sanitizedTitle != null)) {
      DiagnosticsLogService.instance.debug(
        'ssh.metadata',
        'window_title_changed',
        fields: {'connectionId': connectionId, 'hasTitle': !hadTitle},
      );
    }
    _notifyMetadataChanged(titleOnly: true);
  }

  void _handleIconNameChange(String iconName) {
    final sanitizedIconName = _sanitizeWindowTitle(iconName);
    if (sanitizedIconName == _iconName) {
      return;
    }
    final hadIcon = _iconName != null;
    _iconName = sanitizedIconName;
    if (hadIcon != (sanitizedIconName != null)) {
      DiagnosticsLogService.instance.debug(
        'ssh.metadata',
        'icon_name_changed',
        fields: {'connectionId': connectionId, 'hasIcon': !hadIcon},
      );
    }
    _notifyMetadataChanged(titleOnly: true);
  }

  /// The MonkeyMux window whose replay each terminal last received
  /// (`OSC 7502 ; window=<server instance>:<window id>`).
  static final _monkeyMuxReplayWindows = Expando<String>();

  /// Deletes the terminal's physical image placements when a MonkeyMux replay
  /// paints another window than the one it shows, wherever the change was
  /// started (this app, another client, a window that exited). A reopen of
  /// the same window keeps them, so a program that owns the screen keeps the
  /// images it placed; a shell window's replay deletes them itself and places
  /// its images again. The tag precedes the replay, so the delete is ordered
  /// before the images it places.
  void _handleMonkeyMuxReplayWindow(List<String> args) {
    final terminal = this.terminal;
    if (terminal == null) {
      return;
    }
    String? window;
    for (final arg in args) {
      if (arg.startsWith('window=')) {
        window = arg.substring('window='.length);
      }
    }
    if (window == null || window.isEmpty) {
      return;
    }
    final shown = _monkeyMuxReplayWindows[terminal];
    if (shown != null && shown != window) {
      terminal.deletePhysicalPlacements();
      terminalCommandMarkTracker.reset();
      // The shell status and exit code were the other window's. This one's
      // replay sets its own, unless it has no shell integration or exit
      // status to send.
      if (_shellStatus != null || _lastExitCode != null) {
        _shellStatus = null;
        _lastExitCode = null;
        _notifyMetadataChanged();
      }
    }
    _monkeyMuxReplayWindows[terminal] = window;
  }

  void _handlePrivateOsc(String code, List<String> args) {
    if (code == monkeyMuxReplayWindowOsc) {
      _handleMonkeyMuxReplayWindow(args);
      return;
    }
    final hasThemeQuery = args.any((arg) => arg.trim() == '?');
    if (hasThemeQuery && code == '4') {
      _lastTerminalPaletteQueryAt = DateTime.now();
    }
    if (hasThemeQuery &&
        (code == '4' ||
            code == '10' ||
            code == '11' ||
            code == '12' ||
            code == '17' ||
            code == '19')) {
      DiagnosticsLogService.instance.debug(
        'terminal.osc',
        'theme_query',
        fields: {
          'connectionId': connectionId,
          'code': code,
          'themeId': terminalTheme?.id,
          'hasShell': _runtime.hasShell,
        },
      );
    }

    final colorMutation = _terminalColorOverrides.handle(code, args);
    if (colorMutation.changed) {
      _recomputeTerminalThemeAfterRemoteColorChange();
      DiagnosticsLogService.instance.debug(
        'terminal.osc',
        'palette_changed',
        fields: {'connectionId': connectionId, 'code': code},
      );
      _notifyMetadataChanged();
    }

    final effectiveTheme = terminalTheme;
    final themeOscResponse = effectiveTheme == null
        ? null
        : buildTerminalThemeOscResponse(
            theme: effectiveTheme,
            code: code,
            args: args,
          );
    if (themeOscResponse != null) {
      final shell = _runtime.shell;
      if (shell == null) {
        DiagnosticsLogService.instance.warning(
          'terminal.osc',
          'theme_query_dropped_no_shell',
          fields: {
            'connectionId': connectionId,
            'code': code,
            'themeId': effectiveTheme?.id,
          },
        );
      } else {
        final win32InputMode = _runtime.terminalWin32InputMode;
        var payload = themeOscResponse;
        final volunteersThemeDefaults =
            win32InputMode && code == '4' && _shouldVolunteerThemeDefaults();
        if (volunteersThemeDefaults) {
          payload += buildTerminalThemeDefaultColorReports(effectiveTheme!);
        }
        if (win32InputMode) {
          payload = encodeTerminalResponsesForWin32InputMode(payload);
        }
        shell.write(utf8.encode(payload));
        DiagnosticsLogService.instance.debug(
          'terminal.osc',
          'theme_query_answered',
          fields: {
            'connectionId': connectionId,
            'code': code,
            'themeId': effectiveTheme!.id,
            'responseBytes': payload.length,
            'win32InputMode': win32InputMode,
            'volunteeredThemeDefaults': volunteersThemeDefaults,
          },
        );
      }
    }
    if (themeOscResponse != null || colorMutation.handled) return;

    terminalHyperlinkTracker.handlePrivateOsc(code, args);
    final commandMarkAdded = terminalCommandMarkTracker.handlePrivateOsc(
      code,
      args,
      workingDirectory: resolveTerminalWorkingDirectoryPath(_workingDirectory),
    );
    if (code == '8') {
      return;
    }

    if (code == '7') {
      _setWorkingDirectory(
        parseTerminalWorkingDirectoryUri(args),
        allowClear: true,
      );
      return;
    }

    if (code == '1337') {
      final metrics = _runtime.terminalWindowMetrics;
      final cellPixelWidth = metrics == null || metrics.columns <= 0
          ? null
          : metrics.pixelWidth / metrics.columns;
      final cellPixelHeight = metrics == null || metrics.rows <= 0
          ? null
          : metrics.pixelHeight / metrics.rows;
      final cellSizeResponse = buildIterm2ReportCellSizeResponse(
        args,
        cellWidth: cellPixelWidth,
        cellHeight: cellPixelHeight,
      );
      if (cellSizeResponse != null) {
        if (_runtime.hasShell) _runtime.writeToShell(cellSizeResponse);
        return;
      }
      final attentionRequest = parseIterm2AttentionRequest(args);
      if (attentionRequest != null) {
        if (!_terminalNotifications.isClosed) {
          _terminalNotifications.add(attentionRequest);
        }
        return;
      }
      if (args.firstOrNull == 'SetMark') {
        if (commandMarkAdded) _notifyMetadataChanged();
        return;
      }
      final terminal = _runtime.terminal;
      if (terminal != null &&
          handleIterm2InlineImageOsc(
            terminal,
            args,
            cellPixelWidth: cellPixelWidth,
            cellPixelHeight: cellPixelHeight,
          )) {
        return;
      }
      final nextRemoteHost = parseTerminalReportedRemoteHost(args);
      if (nextRemoteHost != null) {
        _terminalReportedRemoteHost = nextRemoteHost;
        return;
      }
      final nextWorkingDirectory = parseTerminalShellWorkingDirectoryOsc(
        code,
        args,
        remoteHost: _terminalReportedRemoteHost,
      );
      if (nextWorkingDirectory != null) {
        _setWorkingDirectory(nextWorkingDirectory);
        return;
      }
    }

    if (code == ClipboardSharingService.oscCode) {
      _handleOsc52(args);
      return;
    }

    if (code == kittyClipboardOscCode) {
      if (!clipboardAccessSuspended) kittyClipboard.handleOsc(args);
      return;
    }

    if (code == '133' || code == '633') {
      _handleShellIntegrationOsc(
        code,
        args,
        commandMarkAdded: commandMarkAdded,
      );
      return;
    }

    if (code == terminalProgramStatusOscCode) {
      _handleProgramStatusOsc(args.join(';'));
      return;
    }

    if (code == '9') {
      if (args.firstOrNull?.trim() == '4') {
        final previousProgress = _terminalProgress;
        final nextProgress = applyTerminalProgressOsc(
          args,
          previousProgress: previousProgress,
        );
        if (nextProgress != previousProgress) {
          _terminalProgress = nextProgress;
          DiagnosticsLogService.instance.debug(
            'terminal.osc',
            'progress_changed',
            fields: {
              'connectionId': connectionId,
              'active': nextProgress != null,
              'state': nextProgress?.state.name,
              'hasPercentage': nextProgress?.percentage != null,
            },
          );
          _notifyMetadataChanged();
        }
        return;
      }
      if (args.firstOrNull?.trim() == '9') {
        _setWorkingDirectory(
          parseTerminalShellWorkingDirectoryOsc(
            code,
            args,
            remoteHost: _terminalReportedRemoteHost,
          ),
        );
        return;
      }
      _handleTerminalNotificationOsc(code, args);
      return;
    }

    if (code == '99') {
      final capabilityResponse = buildKittyNotificationCapabilityResponse(args);
      if (capabilityResponse != null) {
        if (_runtime.hasShell) _runtime.writeToShell(capabilityResponse);
        return;
      }
      final aliveResponse = buildKittyNotificationAliveResponse(
        args,
        _terminalNotificationParser.activeIdentifiers,
      );
      if (aliveResponse != null) {
        if (_runtime.hasShell) _runtime.writeToShell(aliveResponse);
        return;
      }
      _handleTerminalNotificationOsc(code, args);
      return;
    }

    if (code == '777') {
      _handleTerminalNotificationOsc(code, args);
      return;
    }

    _logUnhandledPrivateOsc(code, args);
  }

  /// Handles OSC 7501 in a plain shell, where the app is the program's
  /// terminal. Inside a multiplexer it is not: MonkeyMux answers and tracks
  /// OSC 7501 per window, and tmux does not pass the sequence on.
  void _handleProgramStatusOsc(String body) {
    if (remoteMuxBackend != null) return;
    if (TerminalProgramStatusRecords.isQuery(body)) {
      if (_runtime.hasShell) {
        _runtime.writeToShell(terminalProgramStatusQueryReply);
      }
      return;
    }
    if (_programStatusRecords.apply(body) && _updatePlainProgramStatus()) {
      _notifyMetadataChanged();
    }
  }

  /// A full reset (RIS) removes every OSC 7501 record.
  void _handleTerminalFullReset() {
    if (_programStatusRecords.clear() && _updatePlainProgramStatus()) {
      _notifyMetadataChanged();
    }
  }

  /// Recomputes the plain-shell status after its records changed and reports
  /// whether it differs; the caller notifies metadata listeners.
  bool _updatePlainProgramStatus() {
    final next = _programStatusRecords.summary;
    if (next == _plainProgramStatus) return false;
    _plainProgramStatus = next;
    DiagnosticsLogService.instance.debug(
      'terminal.osc',
      'program_status_changed',
      fields: {
        'connectionId': connectionId,
        'state': next?.state.name,
        'kind': next?.kind?.name,
        'hasProgress': next?.progress != null,
        'records': _programStatusRecords.length,
      },
    );
    return true;
  }

  void _handleShellIntegrationOsc(
    String code,
    List<String> args, {
    required bool commandMarkAdded,
  }) {
    // A prompt (OSC 133 or VS Code's OSC 633 `A`) ends whatever ran before
    // it.
    final programStatusChanged =
        args.firstOrNull == 'A' &&
        remoteMuxBackend == null &&
        _programStatusRecords.dropRunning() &&
        _updatePlainProgramStatus();
    final nextShellState = applyTerminalShellIntegrationOsc(
      args,
      previousStatus: _shellStatus,
      previousExitCode: _lastExitCode,
    );
    final nextWorkingDirectory = parseTerminalShellWorkingDirectoryOsc(
      code,
      args,
      remoteHost: _terminalReportedRemoteHost,
    );
    final shellStateChanged =
        nextShellState.status != _shellStatus ||
        nextShellState.lastExitCode != _lastExitCode;
    final workingDirectoryChanged =
        nextWorkingDirectory != null &&
        nextWorkingDirectory.toString() != _workingDirectory?.toString();
    if (!shellStateChanged &&
        !workingDirectoryChanged &&
        !commandMarkAdded &&
        !programStatusChanged) {
      return;
    }
    _shellStatus = nextShellState.status;
    _lastExitCode = nextShellState.lastExitCode;
    if (workingDirectoryChanged) {
      _workingDirectory = nextWorkingDirectory;
    }
    DiagnosticsLogService.instance.debug(
      'ssh.metadata',
      'shell_integration_changed',
      fields: {
        'connectionId': connectionId,
        'protocol': code == '633' ? 'vscode' : 'finalterm',
        'shellStatus': nextShellState.status,
        'lastExitCode': nextShellState.lastExitCode,
        'workingDirectoryChanged': workingDirectoryChanged,
      },
    );
    _notifyMetadataChanged();
  }

  bool _setWorkingDirectory(
    Uri? nextWorkingDirectory, {
    bool allowClear = false,
  }) {
    if ((nextWorkingDirectory == null && !allowClear) ||
        nextWorkingDirectory?.toString() == _workingDirectory?.toString()) {
      return false;
    }
    _workingDirectory = nextWorkingDirectory;
    DiagnosticsLogService.instance.debug(
      'ssh.metadata',
      'working_directory_changed',
      fields: {
        'connectionId': connectionId,
        'hasWorkingDirectory': nextWorkingDirectory != null,
      },
    );
    _notifyMetadataChanged();
    return true;
  }

  void _handleTerminalNotificationOsc(String code, List<String> args) {
    final request = _terminalNotificationParser.handleOsc(code, args);
    if (request == null || _terminalNotifications.isClosed) {
      return;
    }
    _terminalNotifications.add(request);
  }

  void _logUnhandledPrivateOsc(String code, List<String> args) {
    DiagnosticsLogService.instance.debug(
      'terminal.osc',
      'unhandled',
      fields: {
        'connectionId': connectionId,
        'oscCode': int.tryParse(code) ?? -1,
        'argCount': args.length,
      },
    );
  }

  void _handleOsc52(List<String> args) {
    if (!clipboardSharingEnabled) return;
    final generation = _clipboardGeneration;

    unawaited(
      _clipboardSharingService
          .handleOsc52(args, allowLocalClipboardRead: localClipboardReadEnabled)
          .then((response) {
            if (response != null &&
                generation == _clipboardGeneration &&
                clipboardSharingEnabled &&
                localClipboardReadEnabled) {
              _runtime.writeToShell(response);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            DiagnosticsLogService.instance.warning(
              'ssh.clipboard',
              'osc52_failed',
              fields: {'errorType': error.runtimeType},
            );
            if (kDebugMode) {
              debugPrint('Error handling OSC 52 sequence: $error');
              debugPrint('$stackTrace');
            }
          }),
    );
  }

  /// Maximum trailing terminal rows scanned when searching for non-empty
  /// preview lines, preventing O(scrollback) stalls on sparse histories.
  static const int _previewMaxScanLines = 256;

  /// Builds a plain-text preview from the latest terminal display rows.
  static String? buildTerminalPreview(
    Terminal terminal, {
    int maxLines = _previewLineCount,
    int maxChars = _previewMaxChars,
    int maxScanLines = _previewMaxScanLines,
  }) {
    final effectiveMaxLines = maxLines < 1 ? 1 : maxLines;
    final effectiveMaxChars = maxChars < 1 ? 1 : maxChars;
    final effectiveMaxScan = math.max(effectiveMaxLines, maxScanLines);
    final previewLines = <String>[];
    final minIndex = math.max(0, terminal.lines.length - effectiveMaxScan);

    for (
      var index = terminal.lines.length - 1;
      index >= minIndex && previewLines.length < effectiveMaxLines;
      index--
    ) {
      final rawLine = terminal.lines[index].getText();
      final cleanedLine = _sanitizePreviewFragment(rawLine);

      if (cleanedLine.isEmpty) {
        continue;
      }

      previewLines.insert(0, cleanedLine);
    }

    if (previewLines.isEmpty) {
      return null;
    }

    var preview = previewLines.join('\n');
    if (preview.length > effectiveMaxChars) {
      preview = '…${preview.substring(preview.length - effectiveMaxChars + 1)}';
    }
    return preview;
  }

  /// Builds a styled preview from the latest terminal display rows.
  static TerminalPreviewSnapshot? buildTerminalPreviewSnapshot(
    Terminal terminal, {
    int maxLines = _previewLineCount,
  }) {
    final effectiveMaxLines = maxLines < 1 ? 1 : maxLines;
    final previewLines = <TerminalPreviewLine>[];
    final visibleRange = _terminalVisiblePreviewRange(
      terminal,
      effectiveMaxLines,
    );
    if (visibleRange == null) {
      return null;
    }

    for (var index = visibleRange.start; index <= visibleRange.end; index++) {
      final sourceLine = terminal.lines[index];
      final rawLine = sourceLine.getText();
      final cleanedLine = _sanitizePreviewFragment(rawLine);

      final cells = BufferLine(
        sourceLine.length,
        isWrapped: sourceLine.isWrapped,
      )..copyFrom(sourceLine, 0, 0, sourceLine.length);
      previewLines.add(TerminalPreviewLine(text: cleanedLine, cells: cells));
    }

    if (previewLines.isEmpty) {
      return null;
    }

    return TerminalPreviewSnapshot(
      lines: List.unmodifiable(previewLines),
      plainText: previewLines.map((line) => line.text).join('\n'),
      images: buildTerminalPreviewImages(
        terminal,
        startRow: visibleRange.start,
        endRow: visibleRange.end,
      ),
    );
  }

  static ({int start, int end})? _terminalVisiblePreviewRange(
    Terminal terminal,
    int maxLines,
  ) {
    final lineCount = terminal.lines.length;
    if (lineCount == 0) {
      return null;
    }
    final visibleStart = math.max(
      0,
      terminal.buffer.height - terminal.viewHeight,
    );
    final visibleEnd = terminal.buffer.height - 1;
    var lastNonEmpty = -1;
    for (var index = visibleEnd; index >= visibleStart; index--) {
      final cleanedLine = _sanitizePreviewFragment(
        terminal.lines[index].getText(),
      );
      if (cleanedLine.isNotEmpty) {
        lastNonEmpty = index;
        break;
      }
    }

    if (lastNonEmpty < 0) {
      return null;
    }
    return (
      start: math.max(visibleStart, lastNonEmpty - maxLines + 1),
      end: lastNonEmpty,
    );
  }

  static String _sanitizePreviewFragment(String text) =>
      text.replaceAll(_previewSanitizerPattern, '').trimRight();

  static String? _sanitizeWindowTitle(String text) {
    final sanitized = text.replaceAll(_windowTitleSanitizerPattern, '').trim();
    return sanitized.isEmpty ? null : sanitized;
  }

  void _notifyPreviewChanged() {
    for (final listener in _previewListeners.toList(growable: false)) {
      listener();
    }
  }

  /// Counts the metadata changes other than those of the program's title and
  /// icon name, which an agent may animate many times a second.
  int get metadataRevision => _metadataRevision;
  int _metadataRevision = 0;

  void _notifyMetadataChanged({bool titleOnly = false}) {
    if (!titleOnly) _metadataRevision++;
    for (final listener in _metadataListeners.toList(growable: false)) {
      listener();
    }
    _notifyPreviewChanged();
  }

  /// Checks a revocable handoff before opening a channel and again at exec.
  Future<SSHSession> executeWhileAuthorized(
    String command,
    bool Function()? cancelled, {
    SSHPtyConfig? pty,
  }) async {
    if (cancelled == null) return execute(command, pty: pty);
    if (cancelled()) throw const SshConnectionCancelledException();
    return _execute(command, pty: pty, cancelled: cancelled);
  }

  /// Execute a command.
  Future<SSHSession> execute(String command, {SSHPtyConfig? pty}) =>
      _execute(command, pty: pty);

  Future<SSHSession> _execute(
    String command, {
    SSHPtyConfig? pty,
    bool Function()? cancelled,
  }) async {
    DiagnosticsLogService.instance.debug(
      'ssh.exec',
      'open_start',
      fields: {
        'connectionId': connectionId,
        'commandKind': _diagnosticSshCommandKind(command),
        'pty': pty != null,
      },
    );
    try {
      final execSession = cancelled == null
          ? await client.execute(command, pty: pty)
          : await client.execute(command, pty: pty, cancelled: cancelled);
      DiagnosticsLogService.instance.debug(
        'ssh.exec',
        'open_success',
        fields: {
          'connectionId': connectionId,
          'commandKind': _diagnosticSshCommandKind(command),
          'pty': pty != null,
        },
      );
      return execSession;
    } on Object catch (error) {
      DiagnosticsLogService.instance.error(
        'ssh.exec',
        'open_failed',
        fields: {
          'connectionId': connectionId,
          'commandKind': _diagnosticSshCommandKind(command),
          'pty': pty != null,
          ..._diagnosticSshExecErrorFields(error),
        },
      );
      _reportConnectionHealthFailureIfClosed(error, operation: 'exec');
      rethrow;
    }
  }

  int get _execQueueId => _projectTransport?.execQueueId ?? connectionId;

  // A job may have waited behind a sibling while its own terminal closed.
  // Its SSH client can still be live, so check the logical owner at dispatch.
  Future<T> _whileOpen<T>(Future<T> Function() operation) => _isClosing
      ? Future<T>.error(SSHStateError('SSH session is closing'))
      : operation();

  /// Reserves a native chat slot on the underlying SSH connection.
  Future<SSHSession> openNativeChatChannel(
    Future<SSHSession> Function() open,
  ) => openNativeChatSshChannel(_execQueueId, () => _whileOpen(open));

  /// Reserves the separate side chat slot on the same SSH connection.
  Future<SSHSession> openSideChatChannel(Future<SSHSession> Function() open) =>
      openSideChatSshChannel(_execQueueId, () => _whileOpen(open));

  /// Runs short-lived exec work through this connection's bounded exec queue.
  ///
  /// The callback should open, consume, and close any SSH exec channel it uses.
  /// Long-lived channels such as the interactive shell and tmux control-mode
  /// watcher should not use this queue because they would permanently occupy a
  /// short-command slot.
  Future<T> runQueuedExec<T>(
    Future<T> Function() operation, {
    SshExecPriority priority = SshExecPriority.normal,
  }) => runQueuedSshExec(
    _execQueueId,
    () => _whileOpen(operation),
    priority: priority,
  );

  /// Enables or disables automatic forwarding for this SSH session.
  Future<void> configureAutomaticPortForwarding({
    required bool enabled,
    String? proxyHost,
    MonkeyMuxService? monkeyMux,
    Set<RemoteTcpListenerKey> excludedRemoteListeners = const {},
    Set<String> shellLineageTokens = const {},
    bool includeHostLevelListeners = true,
  }) => _automaticPortForwardConfiguration.run(() {
    _portDiscoveryMux = enabled ? monkeyMux : null;
    return enabled
        ? _startAutomaticPortForwarding(
            proxyHost,
            excludedRemoteListeners,
            shellLineageTokens,
            includeHostLevelListeners,
          )
        : _stopAutomaticPortForwarding();
  });

  /// Updates persistent mux pane/process roots used for shell-owned detection.
  Future<void> updateAutomaticPortForwardProcessRoots(Set<int> processRoots) {
    final normalizedRoots = Set<int>.unmodifiable(
      processRoots.where((pid) => pid > 0),
    );
    if (setEquals(_automaticPortForwardProcessRoots, normalizedRoots)) {
      return Future<void>.value();
    }
    _automaticPortForwardProcessRoots = normalizedRoots;
    if (remoteIsWindows ||
        _automaticPortProxyHost == null ||
        (_automaticPortForwardWatcherSession == null &&
            _automaticPortForwardTimer == null)) {
      return Future<void>.value();
    }

    return _automaticPortForwardConfiguration.run(() async {
      if (_isClosing || _automaticPortProxyHost == null) {
        return;
      }
      final generation = ++_automaticPortForwardGeneration;
      _automaticPortForwardTimer?.cancel();
      _automaticPortForwardTimer = null;
      await _stopAutomaticPortForwardWatcher(waitForClose: true);
      await _startAutomaticPortDiscovery(generation);
    });
  }

  Future<void> _startAutomaticPortForwarding(
    String? proxyHost,
    Set<RemoteTcpListenerKey> excludedRemoteListeners,
    Set<String> shellLineageTokens,
    bool includeHostLevelListeners,
  ) async {
    if (_isClosing) {
      return;
    }
    final normalizedProxyHost = proxyHost?.trim().toLowerCase();
    if (normalizedProxyHost == null ||
        !normalizedProxyHost.endsWith('.localhost') ||
        validatePortProxyName(normalizedProxyHost) != null) {
      throw ArgumentError.value(
        proxyHost,
        'proxyHost',
        'Must be a valid .localhost domain',
      );
    }
    final normalizedShellTokens = Set<String>.unmodifiable(
      shellLineageTokens.isEmpty ? {shellLineageToken} : shellLineageTokens,
    );
    final sameProxyHost = _automaticPortProxyHost == normalizedProxyHost;
    final shellTokensChanged = !setEquals(
      _automaticPortForwardShellTokens,
      normalizedShellTokens,
    );
    final hostLevelScopeChanged =
        _automaticPortForwardIncludeHostLevelListeners !=
        includeHostLevelListeners;
    final hasActiveDiscovery =
        _automaticPortForwardWatcherSession != null ||
        _automaticPortForwardTimer != null;
    final watcherInputsChanged =
        hostLevelScopeChanged || (!remoteIsWindows && shellTokensChanged);
    if (_automaticPortProxyHost == normalizedProxyHost &&
        hasActiveDiscovery &&
        !watcherInputsChanged) {
      _automaticPortForwardExcludedListeners =
          Set<RemoteTcpListenerKey>.unmodifiable(excludedRemoteListeners);
      _automaticPortForwardShellTokens = normalizedShellTokens;
      // Only the exclusions (or Windows-ignored shell tokens) changed:
      // re-reconcile the listeners the watcher already streamed instead of
      // running the discovery exec again.
      final lastSnapshot = _automaticPortForwardLastWatcherSnapshot;
      if (_automaticPortForwardWatcherSession != null && lastSnapshot != null) {
        await _queueAutomaticPortForwardSnapshot(
          lastSnapshot,
          generation: _automaticPortForwardGeneration,
          removeMissingImmediately: true,
        );
      } else {
        await refreshAutomaticPortForwards();
      }
      return;
    }

    if (sameProxyHost && hasActiveDiscovery && watcherInputsChanged) {
      _automaticPortForwardExcludedListeners = Set.unmodifiable(
        excludedRemoteListeners,
      );
      _automaticPortForwardShellTokens = normalizedShellTokens;
      _automaticPortForwardIncludeHostLevelListeners =
          includeHostLevelListeners;
      final generation = ++_automaticPortForwardGeneration;
      _automaticPortForwardTimer?.cancel();
      _automaticPortForwardTimer = null;
      await _stopAutomaticPortForwardWatcher(waitForClose: true);
      await _startAutomaticPortDiscovery(generation);
      return;
    }

    await _stopAutomaticPortForwarding(waitForWatcherClose: true);
    if (_isClosing) {
      return;
    }
    final generation = ++_automaticPortForwardGeneration;
    _automaticPortProxyHost = normalizedProxyHost;
    _automaticPortForwardExcludedListeners = Set.unmodifiable(
      excludedRemoteListeners,
    );
    _automaticPortForwardShellTokens = normalizedShellTokens;
    _automaticPortForwardIncludeHostLevelListeners = includeHostLevelListeners;
    await _startAutomaticPortDiscovery(generation);
  }

  Future<void> _stopAutomaticPortForwarding({
    bool waitForWatcherClose = false,
  }) async {
    _automaticPortForwardGeneration++;
    _automaticPortForwardTimer?.cancel();
    _automaticPortForwardTimer = null;
    await _stopAutomaticPortForwardWatcher(waitForClose: waitForWatcherClose);
    _automaticPortProxyHost = null;
    _automaticPortForwardExcludedListeners = const {};
    _automaticPortForwardShellTokens = const {};
    _automaticPortForwardIncludeHostLevelListeners = true;
    final runningRefresh = _automaticPortForwardRefresh;
    if (runningRefresh != null) {
      await runningRefresh;
    }
    final pendingSnapshot = _automaticPortForwardSnapshotQueue.pending;
    if (pendingSnapshot != null) {
      await pendingSnapshot;
    }
    await _stopAutomaticPortForwards();
  }

  Future<void> _stopAutomaticPortForwards() async {
    final automaticIds = _automaticPortForwardIdsByRemoteListener.values.toList(
      growable: false,
    );
    for (final id in automaticIds) {
      await stopForward(id);
    }
    _automaticPortForwardIdsByRemoteListener.clear();
    _automaticPortForwardMisses.clear();
  }

  Future<void> _startAutomaticPortDiscovery(int generation) async {
    _automaticPortDiscoveryUnavailable = false;
    if (await startAutomaticPortForwardWatcher(generation: generation)) {
      return;
    }
    if (_automaticPortDiscoveryUnavailable ||
        _isClosing ||
        generation != _automaticPortForwardGeneration) {
      return;
    }
    await refreshAutomaticPortForwards();
    if (!_automaticPortDiscoveryUnavailable &&
        !_isClosing &&
        generation == _automaticPortForwardGeneration) {
      _startAutomaticPortForwardPolling(generation);
    }
  }

  void _startAutomaticPortForwardPolling(int generation) {
    if (_automaticPortForwardTimer != null ||
        _automaticPortForwardWatcherSession != null ||
        _isClosing ||
        generation != _automaticPortForwardGeneration) {
      return;
    }
    // Goes on off screen: the app that uses a forwarded port may be another.
    _automaticPortForwardTimer = EngagementTimer(
      interval: automaticPortForwardDiscoveryInterval,
      away: automaticPortForwardDiscoveryInterval * 6,
      onTick: () => unawaited(refreshAutomaticPortForwards()),
    );
  }

  /// Immediately reconciles detected remote listeners with active forwards.
  @visibleForTesting
  Future<void> refreshAutomaticPortForwards() {
    if (_isClosing || _automaticPortProxyHost == null) {
      return Future<void>.value();
    }
    final runningRefresh = _automaticPortForwardRefresh;
    if (runningRefresh != null) {
      return runningRefresh;
    }

    final generation = _automaticPortForwardGeneration;
    late final Future<void> refresh;
    refresh = _guardAutomaticPortForwardRefresh(generation).whenComplete(() {
      if (identical(_automaticPortForwardRefresh, refresh)) {
        _automaticPortForwardRefresh = null;
      }
    });
    _automaticPortForwardRefresh = refresh;
    return refresh;
  }

  Future<void> _guardAutomaticPortForwardRefresh(int generation) async {
    try {
      await _refreshAutomaticPortForwards(generation);
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_reconcile_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  Future<void> _refreshAutomaticPortForwards(int generation) async {
    Map<RemoteTcpListenerKey, RemoteTcpListener>? detectedListeners;
    try {
      detectedListeners = await discoverRemoteListeningTcpListeners();
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_discovery_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
      return;
    }
    if (_isClosing || generation != _automaticPortForwardGeneration) {
      return;
    }
    if (detectedListeners == null) {
      _automaticPortDiscoveryUnavailable = true;
      _automaticPortForwardTimer?.cancel();
      _automaticPortForwardTimer = null;
      await _stopAutomaticPortForwards();
      DiagnosticsLogService.instance.info(
        'ssh.forward',
        'automatic_discovery_unsupported',
        fields: {'connectionId': connectionId, 'hostId': hostId},
      );
      return;
    }
    _automaticPortDiscoveryUnavailable = false;
    await _queueAutomaticPortForwardSnapshot(
      detectedListeners,
      generation: generation,
      removeMissingImmediately: false,
    );
  }

  Future<void> _reconcileAutomaticPortForwards(
    Map<RemoteTcpListenerKey, RemoteTcpListener> detectedListeners, {
    required int generation,
    required bool removeMissingImmediately,
  }) async {
    if (_isClosing || generation != _automaticPortForwardGeneration) {
      return;
    }

    final manualRemoteListeners = _manualListenerExclusions(activeTunnels);
    final blockedListeners = {
      ...manualRemoteListeners,
      ..._automaticPortForwardExcludedListeners,
    };
    final targetListeners =
        Map<RemoteTcpListenerKey, RemoteTcpListener>.fromEntries(
          detectedListeners.entries.where(
            (entry) =>
                entry.value.port != 22 &&
                entry.value.port != config.port &&
                (entry.value.isShellRelated ||
                    _automaticPortForwardIncludeHostLevelListeners) &&
                !blockedListeners.contains(entry.key),
          ),
        );

    for (final entry in _automaticPortForwardIdsByRemoteListener.entries.toList(
      growable: false,
    )) {
      if (blockedListeners.contains(entry.key)) {
        _automaticPortForwardMisses.remove(entry.key);
        await stopForward(entry.value);
        continue;
      }
      final targetListener = targetListeners[entry.key];
      if (targetListener != null) {
        _automaticPortForwardMisses.remove(entry.key);
        final tunnel = _activeTunnels[entry.value];
        if (tunnel != null &&
            tunnel.isShellRelated != targetListener.isShellRelated) {
          tunnel.isShellRelated = targetListener.isShellRelated;
          _notifyPortForwardsChanged();
        }
        continue;
      }
      if (removeMissingImmediately) {
        _automaticPortForwardMisses.remove(entry.key);
        await stopForward(entry.value);
        continue;
      }
      final misses = (_automaticPortForwardMisses[entry.key] ?? 0) + 1;
      if (misses < 2) {
        _automaticPortForwardMisses[entry.key] = misses;
        continue;
      }
      _automaticPortForwardMisses.remove(entry.key);
      await stopForward(entry.value);
    }

    final proxyHost = _automaticPortProxyHost;
    if (proxyHost == null ||
        _isClosing ||
        generation != _automaticPortForwardGeneration) {
      return;
    }
    final sortedTargetEntries = targetListeners.entries.toList()
      ..sort((left, right) {
        final portComparison = left.value.port.compareTo(right.value.port);
        return portComparison != 0
            ? portComparison
            : left.value.host.compareTo(right.value.host);
      });
    for (final targetEntry in sortedTargetEntries) {
      final listenerKey = targetEntry.key;
      if (_automaticPortForwardIdsByRemoteListener.containsKey(listenerKey)) {
        continue;
      }
      final portForwardId = _nextAutomaticPortForwardId--;
      final listener = targetEntry.value;
      final started = await startAutomaticLocalForward(
        portForwardId: portForwardId,
        remoteHost: listener.host,
        remotePort: listener.port,
        proxyHost: proxyHost,
        isShellRelated: listener.isShellRelated,
      );
      if (_isClosing || generation != _automaticPortForwardGeneration) {
        if (started) {
          await stopForward(portForwardId);
        }
        return;
      }
      if (started) {
        _automaticPortForwardIdsByRemoteListener[listenerKey] = portForwardId;
      }
    }
  }

  /// Opens one long-lived remote watcher that emits changed listener snapshots.
  @visibleForTesting
  Future<bool> startAutomaticPortForwardWatcher({required int generation}) =>
      _startAutomaticPortForwardWatcher(generation, clock.stopwatch()..start());

  /// One deadline, measured by [startup], covers every channel open and the
  /// first snapshot, so a server that never answers the open and process roots
  /// that keep changing still let the fallback start.
  Future<bool> _startAutomaticPortForwardWatcher(
    int generation,
    Stopwatch startup,
  ) async {
    final command = buildAutomaticPortForwardWatcherCommand();
    final SSHSession watcher;
    try {
      final opening = openSshExec(
        execute(command),
        _automaticPortWatcherStartTimeout - startup.elapsed,
      );
      final opened = await Future.any<SSHSession?>([
        opening,
        _closeStarted.future.then((_) => null),
      ]);
      if (opened == null) {
        opening
            .then((late) => closeAbandonedSshExec(late, grace: Duration.zero))
            .ignore();
        return false;
      }
      watcher = opened;
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_watcher_open_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
      return false;
    }
    if (_isClosing || generation != _automaticPortForwardGeneration) {
      await _closeAutomaticPortForwardWatcherSession(watcher);
      return false;
    }
    if (command != buildAutomaticPortForwardWatcherCommand()) {
      // The process roots changed while the channel opened. This watcher would
      // classify every listener by the old ones, so replace it before it
      // reports. The setter cannot: it sees no watcher to restart yet.
      await _closeAutomaticPortForwardWatcherSession(watcher);
      return _startAutomaticPortForwardWatcher(generation, startup);
    }

    final ready = Completer<bool>();
    _automaticPortForwardWatcherSession = watcher;
    _automaticPortForwardWatcherReady = ready;
    _automaticPortForwardWatcherSnapshot = null;
    _automaticPortForwardWatcherSnapshotUnavailable = false;
    watcher.stderr.drain<void>().ignore();
    _automaticPortForwardWatcherStdoutSubscription = watcher.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) => _handleAutomaticPortWatcherLine(
            watcher,
            line,
            generation: generation,
          ),
          onError: (Object error, StackTrace _) =>
              _handleAutomaticPortWatcherEnded(
                watcher,
                generation: generation,
                error: error,
              ),
          onDone: () =>
              _handleAutomaticPortWatcherEnded(watcher, generation: generation),
          cancelOnError: true,
        );
    try {
      final started = await ready.future.timeout(
        _automaticPortWatcherStartTimeout - startup.elapsed,
      );
      if (started) {
        DiagnosticsLogService.instance.info(
          'ssh.forward',
          'automatic_watcher_started',
          fields: {'connectionId': connectionId, 'hostId': hostId},
        );
        return true;
      }
    } on TimeoutException {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_watcher_timed_out',
        fields: {'connectionId': connectionId, 'hostId': hostId},
      );
    }
    if (identical(_automaticPortForwardWatcherSession, watcher)) {
      await _stopAutomaticPortForwardWatcher();
    }
    return false;
  }

  /// Builds the persistent remote listener-watcher command for this platform.
  @visibleForTesting
  String buildAutomaticPortForwardWatcherCommand() => remoteIsWindows
      ? buildWindowsPortWatcherCommand()
      : _posixAutomaticPortWatcherCommand();

  void _handleAutomaticPortWatcherLine(
    SSHSession watcher,
    String line, {
    required int generation,
  }) {
    if (!identical(_automaticPortForwardWatcherSession, watcher) ||
        generation != _automaticPortForwardGeneration) {
      return;
    }
    if (line == _automaticPortWatcherSnapshotBeginMarker) {
      _automaticPortForwardWatcherSnapshot = StringBuffer();
      _automaticPortForwardWatcherSnapshotUnavailable = false;
      return;
    }
    if (line == _automaticPortWatcherSnapshotEndMarker) {
      final snapshot = _automaticPortForwardWatcherSnapshot?.toString() ?? '';
      _automaticPortForwardWatcherSnapshot = null;
      if (_automaticPortForwardWatcherSnapshotUnavailable) {
        _automaticPortDiscoveryUnavailable = true;
        _automaticPortForwardLastWatcherSnapshot = const {};
        _queueAutomaticPortForwardSnapshot(
          const {},
          generation: generation,
          removeMissingImmediately: true,
        );
        final ready = _automaticPortForwardWatcherReady;
        if (ready != null && !ready.isCompleted) {
          ready.complete(false);
        }
        return;
      }
      _automaticPortDiscoveryUnavailable = false;
      final ready = _automaticPortForwardWatcherReady;
      final listeners = parseRemoteListeningTcpListeners(snapshot);
      _automaticPortForwardLastWatcherSnapshot = listeners;
      final applied = _queueAutomaticPortForwardSnapshot(
        listeners,
        generation: generation,
        removeMissingImmediately: true,
      );
      if (ready != null && !ready.isCompleted) {
        unawaited(
          applied.then<void>(
            (_) {
              if (!ready.isCompleted) {
                ready.complete(true);
              }
            },
            onError: (Object _, StackTrace _) {
              if (!ready.isCompleted) {
                ready.complete(false);
              }
            },
          ),
        );
      }
      return;
    }

    final snapshot = _automaticPortForwardWatcherSnapshot;
    if (snapshot == null) {
      return;
    }
    if (line == _automaticPortDiscoveryUnavailableMarker) {
      _automaticPortForwardWatcherSnapshotUnavailable = true;
    }
    snapshot.writeln(line);
  }

  Future<void> _queueAutomaticPortForwardSnapshot(
    Map<RemoteTcpListenerKey, RemoteTcpListener> listeners, {
    required int generation,
    required bool removeMissingImmediately,
  }) => _automaticPortForwardSnapshotQueue.run(
    () => _reconcileAutomaticPortForwards(
      listeners,
      generation: generation,
      removeMissingImmediately: removeMissingImmediately,
    ),
    onError: (Object error, StackTrace _) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_snapshot_reconcile_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
    },
  );

  void _handleAutomaticPortWatcherEnded(
    SSHSession watcher, {
    required int generation,
    Object? error,
  }) {
    if (!identical(_automaticPortForwardWatcherSession, watcher)) {
      return;
    }
    _automaticPortForwardWatcherSession = null;
    _automaticPortForwardWatcherStdoutSubscription = null;
    _automaticPortForwardWatcherSnapshot = null;
    unawaited(_closeAutomaticPortForwardWatcherSession(watcher));
    final ready = _automaticPortForwardWatcherReady;
    _automaticPortForwardWatcherReady = null;
    if (ready != null && !ready.isCompleted) {
      ready.complete(false);
    }
    if (_isClosing ||
        _automaticPortDiscoveryUnavailable ||
        _automaticPortProxyHost == null ||
        generation != _automaticPortForwardGeneration) {
      return;
    }
    DiagnosticsLogService.instance.warning(
      'ssh.forward',
      'automatic_watcher_closed',
      fields: {
        'connectionId': connectionId,
        'hostId': hostId,
        if (error != null) 'errorType': error.runtimeType,
      },
    );
    _startAutomaticPortForwardPolling(generation);
    unawaited(refreshAutomaticPortForwards());
  }

  Future<void> _stopAutomaticPortForwardWatcher({
    bool waitForClose = false,
  }) async {
    final watcher = _automaticPortForwardWatcherSession;
    _automaticPortForwardWatcherSession = null;
    _automaticPortForwardLastWatcherSnapshot = null;
    final ready = _automaticPortForwardWatcherReady;
    _automaticPortForwardWatcherReady = null;
    if (ready != null && !ready.isCompleted) {
      ready.complete(false);
    }
    final subscription = _automaticPortForwardWatcherStdoutSubscription;
    _automaticPortForwardWatcherStdoutSubscription = null;
    _automaticPortForwardWatcherSnapshot = null;
    _automaticPortForwardWatcherSnapshotUnavailable = false;
    await subscription?.cancel();
    if (watcher != null) {
      final closing = _closeAutomaticPortForwardWatcherSession(watcher);
      if (waitForClose) {
        await closing;
      } else {
        unawaited(closing);
      }
    }
  }

  /// The Windows watcher polls forever without reading stdin, so EOF alone
  /// never ends it; the shared cleanup destroys the channel after the grace.
  Future<void> _closeAutomaticPortForwardWatcherSession(
    SSHSession watcher,
  ) async {
    try {
      await closeAbandonedSshExec(watcher);
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'automatic_watcher_close_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  /// Discovers listening TCP ports and their loopback targets on the remote host.
  ///
  /// Returns null when the remote platform has no supported discovery command.
  @visibleForTesting
  Future<Map<RemoteTcpListenerKey, RemoteTcpListener>?>
  discoverRemoteListeningTcpListeners() async {
    final command = remoteIsWindows
        ? buildWindowsPortDiscoveryCommand()
        : _posixAutomaticPortDiscoveryCommand();
    final workspace = MonkeyMuxService.workspaceName(this);
    final mux = _portDiscoveryMux;
    final String output;
    if (workspace != null && mux != null) {
      // run_command bounds the remote process. Keep the refresh in flight
      // until it replies so the next poll cannot start a duplicate scan.
      final result = await mux.runClientCommand(
        this,
        workspace,
        command,
        priority: SshExecPriority.low,
      );
      if ((result.exitCode ?? 0) != 0) {
        throw StateError('Remote listener scan failed');
      }
      output = await _readAutomaticPortDiscoveryOutput(
        Stream.value(result.output),
      );
    } else {
      output = await runQueuedExec(() async {
        final execSession = await openSshExec(
          execute(command),
          _automaticPortDiscoveryTimeout,
        );
        var finished = false;
        try {
          execSession.stderr.drain<void>().ignore();
          final result = await _readAutomaticPortDiscoveryOutput(
            execSession.stdout
                .cast<List<int>>()
                .transform(const Utf8Decoder(allowMalformed: true))
                .timeout(_automaticPortDiscoveryTimeout),
          );
          finished = true;
          return result;
        } finally {
          if (finished) {
            execSession.close();
          } else {
            unawaited(
              closeAbandonedSshExec(
                execSession,
                grace: Duration.zero,
              ).then<void>(
                (_) {},
                onError: (Object _, StackTrace _) {
                  try {
                    execSession.close();
                  } on Object {
                    // Best-effort teardown on synthetic mocks or closed peers.
                  }
                },
              ),
            );
          }
        }
      }, priority: SshExecPriority.low);
    }
    if (output.contains(_automaticPortDiscoveryUnavailableMarker)) {
      return null;
    }
    return parseRemoteListeningTcpListeners(output);
  }

  /// Opens an ephemeral loopback tunnel for an automatically detected port.
  @visibleForTesting
  Future<bool> startAutomaticLocalForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String proxyHost,
    required bool isShellRelated,
  }) {
    if (_isClosing) {
      return Future<bool>.value(false);
    }
    return _runPortForwardOperation(
      portForwardId,
      () => _startLocalForward(
        portForwardId: portForwardId,
        localHost: InternetAddress.loopbackIPv4.address,
        localPort: 0,
        remoteHost: remoteHost,
        remotePort: remotePort,
        browserHost: proxyHost,
        isAutomatic: true,
        isShellRelated: isShellRelated,
      ),
    );
  }

  String _posixAutomaticPortDiscoveryCommand() {
    final script =
        '${_posixAutomaticPortShellPidsCommand()} '
        '${_posixAutomaticPortListenerCommand()} '
        'printf "$_automaticPortDiscoveryDoneMarker\\n"';
    return _wrapPosixShellScript(script);
  }

  String _posixAutomaticPortWatcherCommand() {
    final shellPidsCommand = _posixAutomaticPortShellPidsCommand();
    final listenerCommand = _posixAutomaticPortListenerCommand();
    final script =
        r'''(cat >/dev/null 2>&1; kill -TERM "$$" 2>/dev/null || true) & watcher_guard=$!; trap 'kill "$watcher_guard" 2>/dev/null || true' EXIT; trap 'exit 0' HUP INT TERM; '''
        "previous_set=0; previous=''; "
        'while :; do '
        'snapshot=\$({ $listenerCommand }); '
        r'if [ "$previous_set" -eq 0 ] || [ "$snapshot" != "$previous" ]; then '
        "printf '%s\\n' '$_automaticPortWatcherSnapshotBeginMarker'; "
        '$shellPidsCommand '
        r'if [ -n "$snapshot" ]; then printf "%s\n" "$snapshot"; fi; '
        "printf '%s\\n' '$_automaticPortWatcherSnapshotEndMarker'; "
        r'previous=$snapshot; previous_set=1; '
        'fi; '
        r'case "$snapshot" in '
        '*$_automaticPortDiscoveryUnavailableMarker*) exit 0 ;; '
        'esac; '
        'sleep 0.5 || exit 0; '
        'done';
    return _wrapPosixShellScript(script);
  }

  String _wrapPosixShellScript(String script) =>
      '/bin/sh -c ${shellEscapePosixArg(script)}';

  String _posixAutomaticPortShellPidsCommand() {
    final shellTokens =
        (_automaticPortForwardShellTokens.isEmpty
                ? {shellLineageToken}
                : _automaticPortForwardShellTokens)
            .toList()
          ..sort();
    final markerPattern = 'MONKEYSSH_SHELL_TOKEN=(${shellTokens.join('|')})';
    final processRoots = _automaticPortForwardProcessRoots.toList()..sort();
    return "marker_pattern='$markerPattern'; "
        "root_pids='${processRoots.join(',')}'; "
        'if [ -d /proc ]; then '
        'for env_path in /proc/[0-9]*/environ; do '
        r'[ -r "$env_path" ] || continue; '
        r'if tr "\000" "\n" < "$env_path" 2>/dev/null | '
        r'grep -Eq "^${marker_pattern}\$"; then '
        r'pid=${env_path#/proc/}; pid=${pid%/environ}; '
        r'root_pids="${root_pids}${root_pids:+,}${pid}"; '
        'fi; done; '
        'else '
        r'for pid in $(ps eww -axo pid=,command= 2>/dev/null | '
        r'''awk -v pattern="$marker_pattern" '$0 ~ ("(^|[[:space:]])" pattern "([[:space:]]|$)") { print $1 }'); do '''
        r'root_pids="${root_pids}${root_pids:+,}${pid}"; '
        'done; fi; '
        r'shell_pids=$root_pids; '
        r'ps_output=$(ps -eo pid=,ppid= 2>/dev/null || true); '
        'changed=1; '
        r'while [ "$changed" -eq 1 ]; do '
        r'changed=0; set -- $ps_output; '
        r'while [ "$#" -ge 2 ]; do '
        r'pid=$1; ppid=$2; shift 2; '
        r'case ",$shell_pids," in '
        r'*",$pid,"*) ;; '
        r'*",$ppid,"*) '
        r'shell_pids="${shell_pids}${shell_pids:+,}${pid}"; changed=1 ;; '
        'esac; '
        'done; '
        'done; '
        'printf "$_automaticPortDiscoveryShellPidsMarker%s\\n" '
        r'"$shell_pids";';
  }

  String _posixAutomaticPortListenerCommand() =>
      '$remoteSystemPathPrefix'
      'LC_ALL=C; export LC_ALL; '
      'if command -v ss >/dev/null 2>&1 && '
      'ss -H -ltnp 2>/dev/null; then :; '
      'elif command -v lsof >/dev/null 2>&1; then '
      'lsof -nP -iTCP -sTCP:LISTEN -Fpfnt 2>/dev/null; '
      r'lsof_status=$?; '
      r'if [ "$lsof_status" -gt 1 ]; then '
      'printf "$_automaticPortDiscoveryUnavailableMarker\\n"; fi; '
      'elif command -v netstat >/dev/null 2>&1 && '
      '{ netstat -an -p tcp 2>/dev/null || netstat -an 2>/dev/null; }; '
      'then :; '
      'else printf "$_automaticPortDiscoveryUnavailableMarker\\n"; fi;';

  Future<String> _readAutomaticPortDiscoveryOutput(
    Stream<String> chunks,
  ) async {
    const marker = _automaticPortDiscoveryDoneMarker;
    final output = StringBuffer();
    // Only the previous chunk's tail can hold a marker that straddles chunks,
    // so search that window rather than the whole accumulated output.
    var tail = '';
    await for (final chunk in chunks) {
      output.write(chunk);
      final window = tail + chunk;
      final markerIndex = window.indexOf(marker);
      if (markerIndex >= 0) {
        return output.toString().substring(
          0,
          output.length - window.length + markerIndex,
        );
      }
      tail = window.length < marker.length
          ? window
          : window.substring(window.length - marker.length + 1);
    }
    throw StateError('Remote listener scan ended before its completion marker');
  }

  /// Start an SFTP session, sharing the same future while an open is pending.
  /// Probes whether the underlying SSH transport responds within [timeout].
  ///
  /// App Review demo sessions are always considered alive. On a real session,
  /// timing out with no inbound traffic tears down the transport so disconnect
  /// handling engages promptly.
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_isClosing || client.isClosed) return false;
    if (isAppReviewDemoSession(this)) return true;
    return client.checkLiveness(timeout: timeout);
  }

  /// Returns a shared SFTP client for this session, reopening it if needed.
  Future<SftpClient> sftp() {
    if (_isClosing) {
      return Future<SftpClient>.error(SSHStateError('SSH session is closing'));
    }
    final cachedSftp = _sftpClient;
    if (cachedSftp != null) {
      if (cachedSftp.isClosed) {
        _sftpClient = null;
      } else {
        DiagnosticsLogService.instance.debug(
          'ssh.sftp',
          'reuse_client',
          fields: {'connectionId': connectionId, 'hostId': hostId},
        );
        return Future.value(cachedSftp);
      }
    }

    final inFlight = _sftpClientFuture;
    if (inFlight != null) {
      return inFlight;
    }

    // Share the ownership check with every waiter, not just the caller that
    // initiated the open. A timed-out open may finish after its replacement.
    late final Future<SftpClient> future;
    future = _openSftpClient()
        .then((sftpClient) {
          if (_isClosing || !identical(_sftpClientFuture, future)) {
            _closeSftpClientBestEffort(sftpClient);
            // dartssh2 errors do not implement Exception or Error.
            // ignore: only_throw_errors
            throw SSHStateError('SFTP open was superseded');
          }
          _sftpClient = sftpClient;
          return sftpClient;
        })
        .whenComplete(() {
          if (identical(_sftpClientFuture, future)) {
            _sftpClientFuture = null;
          }
        });
    _sftpClientFuture = future;
    return future;
  }

  /// Open a one-off SFTP client without using the session cache.
  ///
  /// Prefer [sftp] for normal app SFTP work. This exists for flows that must
  /// bypass an in-flight shared SFTP open, such as a prompt-capable MonkeyMux
  /// install superseding a probe-only install.
  Future<SftpClient> openStandaloneSftp() => _openSftpClient();

  /// Abandon a timed-out [sftp] open without invalidating a replacement.
  ///
  /// Pass the original future returned by [sftp], not a timeout wrapper.
  void discardSftpOpen(Future<SftpClient> open) {
    if (identical(_sftpClientFuture, open)) {
      _sftpClientFuture = null;
    }
    // Also release a client that finished opening just before timeout cleanup.
    // Superseded opens close their own late client and reject this callback.
    open.then((client) => discardSftpClient(client, timedOut: true)).ignore();
  }

  /// Discard only the supplied SFTP client. A null client is a no-op.
  ///
  /// Use this only when an SFTP operation timed out or failed in a way that may
  /// have left pending requests behind. For an open that timed out before
  /// returning a client, use [discardSftpOpen]. Normal consumers should leave
  /// the session-owned client open so future SFTP work can reuse the channel.
  ///
  /// The next [sftp] opens a new client. Someone else's transfer may be under
  /// way on this one, so it closes only once the server has been silent for
  /// [_sftpSilenceLimit]. After an operation that [timedOut], the client even
  /// stays if the server has just answered something else: it was only slow.
  void discardSftpClient(SftpClient? sftpClient, {bool timedOut = false}) {
    if (sftpClient == null || _retiredSftpClients.containsKey(sftpClient)) {
      return;
    }
    if (!identical(sftpClient, _sftpClient)) {
      // A late timeout callback must release its client without invalidating
      // a newer cached client or an in-flight replacement.
      _closeSftpClientBestEffort(sftpClient);
      return;
    }
    final silence = _isClosing || sftpClient.isClosed
        ? null
        : SftpClient.silenceOf(sftpClient);
    if (timedOut && silence != null && silence < _sftpRecentAnswer) return;
    _sftpClient = null;
    _sftpClientFuture = null;
    if (silence == null) {
      _closeSftpClientBestEffort(sftpClient);
    } else {
      _givenUpSftpClients[sftpClient] = true;
      _closeOnceSilent(sftpClient, silence);
    }
  }

  void _closeOnceSilent(SftpClient sftpClient, Duration silence) {
    if (silence >= _sftpSilenceLimit) {
      _retiredSftpClients.remove(sftpClient);
      _closeSftpClientBestEffort(sftpClient);
      return;
    }
    _retiredSftpClients[sftpClient] = Timer(
      _sftpSilenceLimit - silence,
      () => _closeOnceSilent(
        sftpClient,
        SftpClient.silenceOf(sftpClient) ?? _sftpSilenceLimit,
      ),
    );
  }

  void _closeSftpClientBestEffort(SftpClient sftpClient) {
    unawaited(
      sftpClient.close().then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          DiagnosticsLogService.instance.warning(
            'ssh.sftp',
            'close_failed',
            fields: {
              'connectionId': connectionId,
              'hostId': hostId,
              'errorType': error.runtimeType,
            },
          );
          if (error is SSHError) {
            _reportConnectionHealthFailureIfClosed(
              error,
              operation: 'sftp_close',
            );
          }
        },
      ),
    );
  }

  Future<SftpClient> _openSftpClient() async {
    DiagnosticsLogService.instance.info(
      'ssh.sftp',
      'open_start',
      fields: {'connectionId': connectionId, 'hostId': hostId},
    );

    for (var attempt = 0; ; attempt += 1) {
      if (_isClosing) {
        // dartssh2 errors do not implement Exception or Error.
        // ignore: only_throw_errors
        throw SSHStateError('SSH session is closing');
      }
      try {
        final sftpClient = await client.sftp();
        if (_isClosing) {
          _closeSftpClientBestEffort(sftpClient);
          // dartssh2 errors do not implement Exception or Error.
          // ignore: only_throw_errors
          throw SSHStateError('SSH session is closing');
        }
        DiagnosticsLogService.instance.info(
          'ssh.sftp',
          'open_success',
          fields: {
            'connectionId': connectionId,
            'hostId': hostId,
            'attempt': attempt + 1,
          },
        );
        return sftpClient;
      } on Object catch (error) {
        final retryDelay = _sftpOpenRetryDelay(error, attempt);
        if (retryDelay != null) {
          DiagnosticsLogService.instance.warning(
            'ssh.sftp',
            'open_retry',
            fields: {
              'connectionId': connectionId,
              'hostId': hostId,
              'attempt': attempt + 1,
              'delayMs': retryDelay.inMilliseconds,
              ..._diagnosticSshExecErrorFields(error),
            },
          );
          await Future<void>.delayed(retryDelay);
          continue;
        }

        DiagnosticsLogService.instance.error(
          'ssh.sftp',
          'open_failed',
          fields: {
            'connectionId': connectionId,
            'hostId': hostId,
            'attempt': attempt + 1,
            ..._diagnosticSshExecErrorFields(error),
          },
        );
        _reportConnectionHealthFailureIfClosed(error, operation: 'sftp');
        rethrow;
      }
    }
  }

  Duration? _sftpOpenRetryDelay(Object error, int attempt) {
    if (attempt >= _sftpOpenRetryDelays.length ||
        !_isTransientSftpOpenError(error)) {
      return null;
    }
    return _sftpOpenRetryDelays[attempt];
  }

  bool _isTransientSftpOpenError(Object error) {
    if (error is! SSHChannelOpenError) {
      return false;
    }
    return error.code == 2 || error.code == 4;
  }

  /// Start a local port forward tunnel.
  ///
  /// Binds to [localHost]:[localPort] and forwards connections to
  /// [remoteHost]:[remotePort] via the SSH connection.
  Future<bool> startLocalForward({
    required int portForwardId,
    required String localHost,
    required int localPort,
    required String remoteHost,
    required int remotePort,
  }) {
    if (_isClosing) {
      return Future<bool>.value(false);
    }
    return _runPortForwardOperation(
      portForwardId,
      () => _startLocalForward(
        portForwardId: portForwardId,
        localHost: localHost,
        localPort: localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
      ),
    );
  }

  Future<bool> _startLocalForward({
    required int portForwardId,
    required String localHost,
    required int localPort,
    required String remoteHost,
    required int remotePort,
    String? browserHost,
    bool isAutomatic = false,
    bool isShellRelated = false,
  }) async {
    if (_activeTunnels.containsKey(portForwardId)) {
      return true; // Already running
    }
    final automaticPortForwardId =
        !isAutomatic && isPortForwardLoopbackHost(remoteHost)
        ? _automaticPortForwardIdsByRemoteListener[remoteTcpListenerKey(
            remoteHost,
            remotePort,
          )]
        : null;

    ServerSocket? serverSocket;
    final browserServerSockets = <ServerSocket>[];
    try {
      final primaryServerSocket =
          await _bindPortForwardServerSocketWithCancellation(
            host: localHost,
            port: localPort,
          );
      if (primaryServerSocket == null) {
        return false;
      }
      serverSocket = primaryServerSocket;
      final resolvedBrowserHost =
          browserHost ?? portForwardBrowserHostForPortForwardId(portForwardId);
      final friendlyBrowserAddresses = [
        InternetAddress.loopbackIPv4,
        InternetAddress.loopbackIPv6,
      ];
      final fallbackBrowserAddress = InternetAddress(
        portForwardBrowserFallbackHostForHostId(hostId),
      );
      final browserAddresses = [
        ...friendlyBrowserAddresses,
        fallbackBrowserAddress,
      ];
      for (final address in browserAddresses) {
        if (_listenerSupportsPortForwardBrowserAddress(
          primaryServerSocket,
          address,
        )) {
          continue;
        }
        final browserServerSocket = await _bindPortForwardBrowserListener(
          address: address,
          port: primaryServerSocket.port,
          portForwardId: portForwardId,
        );
        if (browserServerSocket != null) {
          browserServerSockets.add(browserServerSocket);
        }
      }
      final hasBrowserEndpoint =
          friendlyBrowserAddresses.any(
            (address) => _listenerSupportsPortForwardBrowserAddress(
              primaryServerSocket,
              address,
            ),
          ) ||
          browserServerSockets.any(
            (serverSocket) => friendlyBrowserAddresses.any(
              (address) => _listenerSupportsPortForwardBrowserAddress(
                serverSocket,
                address,
              ),
            ),
          );
      final hasBrowserFallbackEndpoint =
          _listenerSupportsPortForwardBrowserAddress(
            primaryServerSocket,
            fallbackBrowserAddress,
          ) ||
          browserServerSockets.any(
            (serverSocket) => _listenerSupportsPortForwardBrowserAddress(
              serverSocket,
              fallbackBrowserAddress,
            ),
          );
      if (_isClosing) {
        for (final browserServerSocket in browserServerSockets) {
          await browserServerSocket.close();
        }
        await primaryServerSocket.close();
        return false;
      }
      final tunnel = _ActiveTunnel.local(
        serverSocket: primaryServerSocket,
        browserServerSockets: browserServerSockets,
        browserHost: hasBrowserEndpoint ? resolvedBrowserHost : null,
        browserPort: hasBrowserEndpoint ? primaryServerSocket.port : null,
        browserFallbackHost: hasBrowserFallbackEndpoint
            ? fallbackBrowserAddress.address
            : null,
        localHost: localHost,
        localPort: primaryServerSocket.port,
        remoteHost: remoteHost,
        remotePort: remotePort,
        isAutomatic: isAutomatic,
        isShellRelated: isShellRelated,
      );

      _activeTunnels[portForwardId] = tunnel;

      tunnel.subscription = _listenToLocalForwardConnections(
        primaryServerSocket,
        tunnel: tunnel,
        remoteHost: remoteHost,
        remotePort: remotePort,
      );
      for (final browserServerSocket in browserServerSockets) {
        tunnel.browserSubscriptions.add(
          _listenToLocalForwardConnections(
            browserServerSocket,
            tunnel: tunnel,
            remoteHost: remoteHost,
            remotePort: remotePort,
          ),
        );
      }

      if (automaticPortForwardId != null) {
        try {
          await _stopForward(automaticPortForwardId);
        } on Exception catch (error) {
          DiagnosticsLogService.instance.warning(
            'ssh.forward',
            'automatic_replacement_cleanup_failed',
            fields: {
              'connectionId': connectionId,
              'hostId': hostId,
              'errorType': error.runtimeType,
            },
          );
        }
      }
      _notifyPortForwardsChanged();
      return true;
    } on Exception catch (e) {
      final removedActiveTunnel = _activeTunnels.remove(portForwardId) != null;
      for (final browserServerSocket in browserServerSockets) {
        await browserServerSocket.close();
      }
      await serverSocket?.close();
      if (removedActiveTunnel) {
        _notifyPortForwardsChanged();
      }
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'local_start_failed',
        fields: {'errorType': e.runtimeType},
      );
      if (kDebugMode) {
        debugPrint('Failed to start local forward: $e');
      }
      return false;
    }
  }

  bool _listenerSupportsPortForwardBrowserAddress(
    ServerSocket serverSocket,
    InternetAddress browserAddress,
  ) {
    final address = serverSocket.address;
    final wildcardAddress = switch (browserAddress.type) {
      InternetAddressType.IPv4 => InternetAddress.anyIPv4,
      InternetAddressType.IPv6 => InternetAddress.anyIPv6,
      _ => null,
    };
    return address.type == browserAddress.type &&
        (address.address == browserAddress.address ||
            address.address == wildcardAddress?.address);
  }

  Future<ServerSocket?> _bindPortForwardBrowserListener({
    required InternetAddress address,
    required int port,
    required int portForwardId,
  }) async {
    try {
      return await _bindPortForwardServerSocketWithCancellation(
        host: address,
        port: port,
        v6Only: address.type == InternetAddressType.IPv6,
      );
    } on Object catch (error) {
      if (error is! SocketException && error is! TimeoutException) rethrow;
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'browser_listener_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'portForwardId': portForwardId,
          'addressFamily': address.type.name,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  Future<ServerSocket?> _bindPortForwardServerSocketWithCancellation({
    required Object host,
    required int port,
    bool v6Only = false,
  }) async {
    final request = bindPortForwardServerSocket(host, port, v6Only: v6Only);
    late final ({bool cancelled, ServerSocket? serverSocket}) outcome;
    try {
      outcome =
          await Future.any<({bool cancelled, ServerSocket? serverSocket})>([
            request.then(
              (serverSocket) => (cancelled: false, serverSocket: serverSocket),
            ),
            _closeStarted.future.then(
              (_) => (cancelled: true, serverSocket: null),
            ),
          ]).timeout(portForwardStartTimeout);
    } on TimeoutException {
      _closeLateServerSocket(request);
      rethrow;
    }
    if (outcome.cancelled) {
      _closeLateServerSocket(request);
      return null;
    }
    return outcome.serverSocket;
  }

  void _closeLateServerSocket(Future<ServerSocket> request) {
    unawaited(
      request.then<void>(
        (serverSocket) => serverSocket.close(),
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  StreamSubscription<Socket> _listenToLocalForwardConnections(
    ServerSocket serverSocket, {
    required _ActiveTunnel tunnel,
    required String remoteHost,
    required int remotePort,
  }) => serverSocket.listen(
    (socket) {
      final connection = _handleLocalForwardConnection(
        socket,
        tunnel: tunnel,
        remoteHost: remoteHost,
        remotePort: remotePort,
      );
      tunnel.connections.add(connection);
      unawaited(
        connection.whenComplete(() {
          tunnel.connections.remove(connection);
        }),
      );
    },
    onError: (Object error, StackTrace stackTrace) {
      _logLocalForwardFailure(error);
    },
  );

  void _logLocalForwardFailure(Object error) {
    DiagnosticsLogService.instance.warning(
      'ssh.forward',
      'local_connection_failed',
      fields: {
        'connectionId': connectionId,
        'hostId': hostId,
        ..._diagnosticSshExecErrorFields(error),
      },
    );
    _reportConnectionHealthFailureIfClosed(error, operation: 'forward_local');
  }

  void _destroyLocalForwardChannel(SSHForwardChannel channel) {
    try {
      channel.destroy();
    } on SSHError catch (error) {
      _logLocalForwardFailure(error);
    }
  }

  Future<void> _handleLocalForwardConnection(
    Socket socket, {
    required _ActiveTunnel tunnel,
    required String remoteHost,
    required int remotePort,
  }) async {
    try {
      await relayPortForward(
        socket,
        () => _isClosing || tunnel.stopped.isCompleted
            ? null
            : client.forwardLocal(remoteHost, remotePort),
        stopped: tunnel.stopped.future,
        openTimeout: portForwardStartTimeout,
        destroyChannel: _destroyLocalForwardChannel,
      );
    } on Object catch (error) {
      if (error is! SSHError &&
          error is! Exception &&
          !_isClosedForwardSinkError(error)) {
        rethrow;
      }
      _logLocalForwardFailure(error);
    }
  }

  /// Start a SOCKS5 dynamic forward (`ssh -D`).
  ///
  /// Listens on IPv4 loopback at [localPort], or a free port when it is zero,
  /// and opens an SSH channel to whichever destination each SOCKS client
  /// names. The SSH server resolves destination host names.
  Future<bool> startDynamicForward({
    required int portForwardId,
    required int localPort,
  }) {
    if (_isClosing) {
      return Future<bool>.value(false);
    }
    return _runPortForwardOperation(
      portForwardId,
      () => _startDynamicForward(
        portForwardId: portForwardId,
        localPort: localPort,
      ),
    );
  }

  /// Start a remote port forward tunnel.
  ///
  /// Binds to [remoteHost]:[remotePort] on the SSH server and forwards
  /// incoming connections to [localHost]:[localPort] on this device.
  Future<bool> startRemoteForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String localHost,
    required int localPort,
  }) {
    if (_isClosing) {
      return Future<bool>.value(false);
    }
    return _runPortForwardOperation(
      portForwardId,
      () => _startRemoteForward(
        portForwardId: portForwardId,
        remoteHost: remoteHost,
        remotePort: remotePort,
        localHost: localHost,
        localPort: localPort,
      ),
    );
  }

  Future<bool> _startRemoteForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String localHost,
    required int localPort,
  }) async {
    if (_activeTunnels.containsKey(portForwardId)) {
      return true;
    }

    SSHRemoteForward? remoteForward;
    try {
      final request = client.forwardRemote(host: remoteHost, port: remotePort);
      late final ({bool cancelled, SSHRemoteForward? remoteForward}) outcome;
      try {
        outcome =
            await Future.any<
                  ({bool cancelled, SSHRemoteForward? remoteForward})
                >([
                  request.then(
                    (forward) => (cancelled: false, remoteForward: forward),
                  ),
                  _closeStarted.future.then(
                    (_) => (cancelled: true, remoteForward: null),
                  ),
                ])
                .timeout(portForwardStartTimeout);
      } on TimeoutException {
        _closeLateRemoteForward(request);
        rethrow;
      }
      if (outcome.cancelled) {
        _closeLateRemoteForward(request);
        return false;
      }
      remoteForward = outcome.remoteForward;
      if (remoteForward == null) {
        return false;
      }
      if (_isClosing) {
        await _cancelRemoteForwardBestEffort(remoteForward);
        return false;
      }

      final tunnel = _ActiveTunnel.remote(
        remoteForward: remoteForward,
        localHost: localHost,
        localPort: localPort,
        remoteHost: remoteForward.host,
        remotePort: remoteForward.port,
      );

      _activeTunnels[portForwardId] = tunnel;
      tunnel.subscription = remoteForward.connections.listen((channel) {
        final connection = _handleRemoteForwardConnection(
          channel,
          tunnel: tunnel,
          localHost: localHost,
          localPort: localPort,
        );
        tunnel.connections.add(connection);
        unawaited(
          connection.whenComplete(() => tunnel.connections.remove(connection)),
        );
      });

      _notifyPortForwardsChanged();
      return true;
    } on SSHError catch (e) {
      final removedActiveTunnel = _activeTunnels.remove(portForwardId) != null;
      if (remoteForward != null) {
        unawaited(_cancelRemoteForwardBestEffort(remoteForward));
      }
      if (removedActiveTunnel) {
        _notifyPortForwardsChanged();
      }
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'remote_start_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          ..._diagnosticSshExecErrorFields(e),
        },
      );
      _reportConnectionHealthFailureIfClosed(e, operation: 'forward_remote');
      if (kDebugMode) {
        debugPrint('Failed to start remote forward: $e');
      }
      return false;
    } on Exception catch (e) {
      final removedActiveTunnel = _activeTunnels.remove(portForwardId) != null;
      if (remoteForward != null) {
        unawaited(_cancelRemoteForwardBestEffort(remoteForward));
      }
      if (removedActiveTunnel) {
        _notifyPortForwardsChanged();
      }
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'remote_start_failed',
        fields: {'errorType': e.runtimeType},
      );
      if (kDebugMode) {
        debugPrint('Failed to start remote forward: $e');
      }
      return false;
    }
  }

  Future<void> _handleRemoteForwardConnection(
    SSHForwardChannel channel, {
    required _ActiveTunnel tunnel,
    required String localHost,
    required int localPort,
  }) async {
    Socket? socket;
    try {
      final connecting = Socket.connect(
        localHost,
        localPort,
        timeout: portForwardStartTimeout,
      );
      socket = await Future.any<Socket?>([
        connecting,
        tunnel.stopped.future.then((_) => null),
      ]);
      if (socket == null) {
        // Stopped while connecting: a socket that arrives later has no relay.
        unawaited(
          connecting.then<void>(
            (late) => late.destroy(),
            onError: (Object _, StackTrace _) {},
          ),
        );
        return;
      }
      await relayPortForward(
        socket,
        () => channel,
        stopped: tunnel.stopped.future,
      );
    } on Object catch (e) {
      if (e is! Exception && e is! SSHError && !_isClosedForwardSinkError(e)) {
        rethrow;
      }
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'remote_connection_failed',
        fields: {'errorType': e.runtimeType},
      );
      if (kDebugMode) {
        debugPrint('Remote forward connection error: $e');
      }
    } finally {
      if (socket == null) {
        try {
          channel.destroy();
        } on SSHError catch (_) {
          // The transport may already be closed during channel teardown.
        }
      }
      try {
        socket?.destroy();
      } on Exception catch (_) {
        // Ignore cleanup errors.
      }
    }
  }

  Future<void> _cancelRemoteForwardBestEffort(
    SSHRemoteForward remoteForward,
  ) async {
    try {
      await remoteForward.cancelBounded(timeout: remoteForwardCancelTimeout);
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'remote_cancel_cleanup_failed',
        fields: {
          'connectionId': connectionId,
          'hostId': hostId,
          'errorType': error.runtimeType,
        },
      );
    } finally {
      remoteForward.closeLocal();
    }
  }

  void _reconcileLateCancelledRemoteForward(
    int portForwardId,
    SSHRemoteForward remoteForward,
  ) {
    final current = _activeTunnels[portForwardId];
    if (current == null || !identical(current.remoteForward, remoteForward)) {
      return;
    }
    unawaited(
      stopForward(portForwardId)
          .then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
  }

  void _closeLateRemoteForward(Future<SSHRemoteForward?> request) {
    unawaited(
      request.then<void>((remoteForward) {
        if (remoteForward != null) {
          unawaited(_cancelRemoteForwardBestEffort(remoteForward));
        }
      }, onError: (Object _, StackTrace _) {}),
    );
  }

  /// Stop a specific port forward tunnel.
  Future<void> stopForward(int portForwardId) => _runPortForwardOperation(
    portForwardId,
    () => _stopForward(portForwardId),
    isStop: true,
  );

  /// Whether the SSH connection itself has ended, not only its shell.
  bool get isTransportClosed => _isClientClosed;

  bool get _isClientClosed {
    try {
      return client.isClosed;
    } on Object {
      // Unstubbed mock SSHClients in unit tests return null for isClosed.
      return false;
    }
  }

  Future<void> _stopForward(int portForwardId) async {
    for (final entry in _automaticPortForwardIdsByRemoteListener.entries.toList(
      growable: false,
    )) {
      if (entry.value == portForwardId) {
        _automaticPortForwardIdsByRemoteListener.remove(entry.key);
        _automaticPortForwardMisses.remove(entry.key);
      }
    }
    final activeTunnel = _activeTunnels[portForwardId];
    var remoteForwardCancelled = false;
    if (activeTunnel?.remoteForward case final remote?) {
      if (!_isClosing && !_isClientClosed) {
        var cancelled = false;
        try {
          cancelled = await remote.cancelBounded(
            timeout: remoteForwardCancelTimeout,
            onLateCancel: () =>
                _reconcileLateCancelledRemoteForward(portForwardId, remote),
          );
        } on TimeoutException {
          if (_isClosing || _isClientClosed) {
            cancelled = true;
          } else {
            DiagnosticsLogService.instance.warning(
              'ssh.forward',
              'remote_cancel_timed_out',
              fields: {
                'connectionId': connectionId,
                'hostId': hostId,
                'portForwardId': portForwardId,
              },
            );
            rethrow;
          }
        } on SSHError catch (error) {
          _reportConnectionHealthFailureIfClosed(
            error,
            operation: 'cancel_forward_remote',
          );
          if (_isClosing || _isClientClosed) {
            cancelled = true;
          } else {
            DiagnosticsLogService.instance.warning(
              'ssh.forward',
              'remote_cancel_failed',
              fields: {
                'connectionId': connectionId,
                'hostId': hostId,
                'portForwardId': portForwardId,
                ..._diagnosticSshExecErrorFields(error),
              },
            );
            throw SshRemoteForwardCancelException(
              'Could not cancel remote port forward.',
            );
          }
        }
        if (!cancelled && !_isClosing && !_isClientClosed) {
          DiagnosticsLogService.instance.warning(
            'ssh.forward',
            'remote_cancel_rejected',
            fields: {
              'connectionId': connectionId,
              'hostId': hostId,
              'portForwardId': portForwardId,
            },
          );
          throw SshRemoteForwardCancelException(
            'The SSH server rejected cancelling the remote port forward.',
          );
        }
        remoteForwardCancelled = true;
      }
    }
    final tunnel = _activeTunnels.remove(portForwardId);
    if (tunnel != null) {
      tunnel.stopped.complete();
      for (final stop in tunnel.connectionStops.toList(growable: false)) {
        if (!stop.isCompleted) stop.complete();
      }
      _tunnelCleanup[portForwardId] = {
        if (tunnel.subscription case final subscription?) subscription.cancel,
        for (final subscription in tunnel.browserSubscriptions)
          subscription.cancel,
        if (tunnel.serverSocket case final server?)
          () async {
            await server.close();
          },
        for (final server in tunnel.browserServerSockets)
          () async {
            await server.close();
          },
        if (!remoteForwardCancelled && tunnel.remoteForward != null)
          () => _cancelRemoteForwardBestEffort(tunnel.remoteForward!),
        () async {
          await Future.wait(tunnel.connections);
        },
      };
    }
    final pending = _tunnelCleanup[portForwardId];
    if (pending == null) return;
    try {
      await Future.wait(
        pending.toList().map((close) async {
          await close();
          pending.remove(close);
        }),
      );
      _tunnelCleanup.remove(portForwardId);
    } finally {
      if (tunnel != null) _notifyPortForwardsChanged();
    }
  }

  /// Stop all port forward tunnels.
  Future<void> stopAllForwards() async {
    final portForwardIds = {
      ..._activeTunnels.keys,
      ..._tunnelCleanup.keys,
      ..._portForwardOperations.keys,
    };
    for (final id in portForwardIds) {
      await stopForward(id);
    }
  }

  Future<T> _runPortForwardOperation<T>(
    int portForwardId,
    Future<T> Function() operation, {
    bool isStop = false,
  }) => _portForwardOperations.run(portForwardId, () async {
    if (!isStop) {
      if (_tunnelCleanup.containsKey(portForwardId)) {
        await _stopForward(portForwardId);
      }
      return operation();
    }
    _stoppingPortForwardIds.add(portForwardId);
    try {
      return await operation();
    } finally {
      _stoppingPortForwardIds.remove(portForwardId);
    }
  });

  void _notifyPortForwardsChanged() {
    if (!_portForwardChanges.isClosed) {
      _portForwardChanges.add(null);
    }
  }

  /// Close the session.
  Future<void> close() => _closing ??= _close();

  Future<void>? _closing;

  Future<void> _close() async {
    _isClosing = true;
    if (!_closeStarted.isCompleted) {
      _closeStarted.complete();
    }
    _automaticPortForwardGeneration++;
    _automaticPortForwardTimer?.cancel();
    _automaticPortForwardTimer = null;
    _automaticPortProxyHost = null;
    _automaticPortForwardExcludedListeners = const {};
    _automaticPortForwardShellTokens = const {};
    _automaticPortForwardProcessRoots = const {};
    _automaticPortForwardIncludeHostLevelListeners = true;
    try {
      await _stopAutomaticPortForwardWatcher();
      final pendingSnapshot = _automaticPortForwardSnapshotQueue.pending;
      if (pendingSnapshot != null) {
        await pendingSnapshot;
      }
      await stopAllForwards();
      await closeShell();
      kittyClipboard.dispose();
      _sftpClientFuture = null;
      discardSftpClient(_sftpClient);
      _retiredSftpClients
        ..forEach((sftpClient, timer) {
          timer.cancel();
          _closeSftpClientBestEffort(sftpClient);
        })
        ..clear();
      await _portForwardChanges.close();
      await _connectionHealthFailures.close();
      await _terminalNotifications.close();
    } finally {
      await (_projectTransport?.release() ??
          _closeSshClients(client, dependentClients));
    }
  }

  void _reportConnectionHealthFailureIfClosed(
    Object error, {
    required String operation,
  }) {
    final reason = _diagnosticClosedSshConnectionErrorReason(error);
    if (reason == null ||
        _connectionHealthFailureReported ||
        _connectionHealthFailures.isClosed) {
      return;
    }
    _connectionHealthFailureReported = true;
    DiagnosticsLogService.instance.warning(
      'ssh.session',
      'stale_connection_detected',
      fields: {
        'connectionId': connectionId,
        'hostId': hostId,
        'operation': operation,
        'reason': reason,
        'errorType': error.runtimeType,
      },
    );
    _connectionHealthFailures.add(
      _SshConnectionHealthFailure(
        connectionId: connectionId,
        message: 'Connection became unresponsive. Reconnect to continue.',
      ),
    );
  }
}

/// Whether [session] is backed by MonkeySSH's in-app App Review demo transport.
bool isAppReviewDemoSession(SshSession session) =>
    session.client is _AppReviewDemoSshClient;

/// Writes synthetic remote output into the App Review demo terminal, if active.
void writeAppReviewDemoTerminalOutput(
  SshSession session,
  String text, {
  bool replaceScreen = false,
  bool showPrompt = true,
}) {
  if (!isAppReviewDemoSession(session)) {
    return;
  }
  final shell = session._runtime.shell;
  if (shell is _AppReviewDemoSshSession) {
    shell.writeDemoOutput(
      text,
      replaceScreen: replaceScreen,
      showPrompt: showPrompt,
    );
  }
}

String? _activeNativeAcpConnectionTitle(SshSession session) {
  if (session.activeNativeAcpSessionKey == null) {
    return null;
  }
  final title = session.activeNativeAcpDisplayTitle?.trim();
  return [
    if (title != null && title.isNotEmpty) title else 'Native agent',
    'native',
  ].join(' · ');
}

class _SshConnectionHealthFailure {
  const _SshConnectionHealthFailure({
    required this.connectionId,
    required this.message,
  });

  final int connectionId;
  final String message;
}

/// Exception thrown when an SSH server rejects or fails to cancel an active
/// reverse port forward while the session is still open.
class SshRemoteForwardCancelException implements Exception {
  /// Creates a new [SshRemoteForwardCancelException].
  SshRemoteForwardCancelException(this.message);

  /// User-safe failure description.
  final String message;

  @override
  String toString() => 'SshRemoteForwardCancelException: $message';
}

/// Lightweight active connection metadata for UI.
@immutable
class ActiveConnection {
  /// Creates a new [ActiveConnection].
  const ActiveConnection({
    required this.connectionId,
    required this.hostId,
    required this.state,
    required this.createdAt,
    required this.config,
    this.preview,
    this.previewSnapshot,
    this.nativeAcpPreviewSnapshot,
    this.terminalTheme,
    this.terminalColorOverrides,
    this.sessionTitle,
    this.windowTitle,
    this.iconName,
    this.workingDirectory,
    this.shellStatus,
    this.lastExitCode,
    this.remoteMuxBackend,
    this.remoteMuxSessionName,
    this.terminalThemeLightId,
    this.terminalThemeDarkId,
  });

  /// Connection identifier.
  final int connectionId;

  /// Host identifier.
  final int hostId;

  /// Current connection state.
  final SshConnectionState state;

  /// When this connection was opened.
  final DateTime createdAt;

  /// SSH endpoint details.
  final SshConnectionConfig config;

  /// Identity of the live account, endpoint and jump chain. For in-memory
  /// comparisons only. Contains connection details and must never be logged.
  String get endpointKey => _sshEndpointKey(config);

  /// The latest terminal preview snippet, when available.
  final String? preview;

  /// The latest styled terminal preview snippet, when available.
  final TerminalPreviewSnapshot? previewSnapshot;

  /// Role-aware native-agent preview, when a native window is focused.
  final AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot;

  /// The active terminal theme resolved for this connection.
  final TerminalThemeData? terminalTheme;

  /// Active remote OSC color overrides applied on top of the session theme.
  final TerminalOscColorOverridesSnapshot? terminalColorOverrides;

  /// The active coding-agent session title, when available.
  final String? sessionTitle;

  /// The latest remote window title, when available.
  final String? windowTitle;

  /// The latest remote icon name, when available.
  final String? iconName;

  /// The latest terminal working-directory URI, when available.
  final Uri? workingDirectory;

  /// The latest shell integration status, when available.
  final TerminalShellStatus? shellStatus;

  /// The latest command exit code emitted through shell integration.
  final int? lastExitCode;

  /// The terminal multiplexer backend attached in this connection, if known.
  final RemoteMuxBackend? remoteMuxBackend;

  /// The terminal multiplexer session attached in this connection, if known.
  final String? remoteMuxSessionName;

  /// Session-specific light theme override.
  final String? terminalThemeLightId;

  /// Session-specific dark theme override.
  final String? terminalThemeDarkId;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ActiveConnection &&
        other.connectionId == connectionId &&
        other.hostId == hostId &&
        other.state == state &&
        other.createdAt == createdAt &&
        (identical(other.config, config) ||
            (other.endpointKey == endpointKey &&
                other.config.hostLabel == config.hostLabel)) &&
        other.preview == preview &&
        other.previewSnapshot == previewSnapshot &&
        other.nativeAcpPreviewSnapshot == nativeAcpPreviewSnapshot &&
        other.terminalTheme == terminalTheme &&
        other.terminalColorOverrides == terminalColorOverrides &&
        other.sessionTitle == sessionTitle &&
        other.windowTitle == windowTitle &&
        other.iconName == iconName &&
        other.workingDirectory == workingDirectory &&
        other.shellStatus == shellStatus &&
        other.lastExitCode == lastExitCode &&
        other.remoteMuxBackend == remoteMuxBackend &&
        other.remoteMuxSessionName == remoteMuxSessionName &&
        other.terminalThemeLightId == terminalThemeLightId &&
        other.terminalThemeDarkId == terminalThemeDarkId;
  }

  @override
  int get hashCode => Object.hashAll(<Object?>[
    connectionId,
    hostId,
    state,
    createdAt,
    endpointKey,
    config.hostLabel,
    preview,
    previewSnapshot,
    nativeAcpPreviewSnapshot,
    terminalTheme,
    terminalColorOverrides,
    sessionTitle,
    windowTitle,
    iconName,
    workingDirectory,
    shellStatus,
    lastExitCode,
    remoteMuxBackend,
    remoteMuxSessionName,
    terminalThemeLightId,
    terminalThemeDarkId,
  ]);
}

/// Info about an active tunnel for UI display.
class ActiveTunnelInfo {
  /// Creates tunnel info.
  const ActiveTunnelInfo({
    required this.portForwardId,
    required this.localHost,
    required this.localPort,
    required this.remoteHost,
    required this.remotePort,
    required this.isLocal,
    this.isDynamic = false,
    this.isAutomatic = false,
    this.isShellRelated = false,
    this.browserHost,
    this.browserPort,
    this.browserFallbackHost,
  });

  /// The saved or internal runtime identifier for this port forward.
  final int portForwardId;

  /// The local host configured for the tunnel.
  final String localHost;

  /// The local port being listened on.
  final int localPort;

  /// Browser-only loopback host that isolates this tunnel's cookies.
  final String? browserHost;

  /// Port exposed through the browser-only loopback host.
  final int? browserPort;

  /// DNS-independent, saved-host-scoped loopback fallback.
  final String? browserFallbackHost;

  /// The remote host being forwarded to.
  final String remoteHost;

  /// The remote port being forwarded to.
  final int remotePort;

  /// Whether this is a local (true) or remote (false) forward.
  ///
  /// A dynamic forward also listens locally, so it is local too.
  final bool isLocal;

  /// Whether this is a SOCKS5 dynamic forward listening on [localPort].
  ///
  /// Its [remoteHost] is empty and [remotePort] is zero because each SOCKS
  /// client names its own destination.
  final bool isDynamic;

  /// Whether this tunnel was created by remote-listener discovery.
  final bool isAutomatic;

  /// Whether the listener process inherited this connection's shell marker.
  final bool isShellRelated;
}

class _ActiveTunnel {
  _ActiveTunnel.local({
    required this.serverSocket,
    required this.browserServerSockets,
    required this.browserHost,
    required this.browserPort,
    required this.browserFallbackHost,
    required this.localHost,
    required this.localPort,
    required this.remoteHost,
    required this.remotePort,
    required this.isAutomatic,
    required this.isShellRelated,
  }) : remoteForward = null,
       isLocal = true,
       isDynamic = false;

  /// A SOCKS5 listener whose clients name each destination.
  _ActiveTunnel.dynamic({
    required ServerSocket this.serverSocket,
    required this.localHost,
    required this.localPort,
  }) : browserServerSockets = const [],
       remoteForward = null,
       browserHost = null,
       browserPort = null,
       browserFallbackHost = null,
       remoteHost = '',
       remotePort = 0,
       isAutomatic = false,
       isShellRelated = false,
       isLocal = true,
       isDynamic = true;

  _ActiveTunnel.remote({
    required this.remoteForward,
    required this.localHost,
    required this.localPort,
    required this.remoteHost,
    required this.remotePort,
  }) : serverSocket = null,
       browserServerSockets = const [],
       browserHost = null,
       browserPort = null,
       browserFallbackHost = null,
       isAutomatic = false,
       isShellRelated = false,
       isLocal = false,
       isDynamic = false;

  final stopped = Completer<void>();

  /// Relays for accepted local or reverse connections, awaited on stop.
  final connections = <Future<void>>{};
  final ServerSocket? serverSocket;
  final List<ServerSocket> browserServerSockets;
  final SSHRemoteForward? remoteForward;
  final String localHost;
  final int localPort;
  final String? browserHost;
  final int? browserPort;
  final String? browserFallbackHost;
  final String remoteHost;
  final int remotePort;
  final bool isLocal;
  final bool isDynamic;
  final bool isAutomatic;
  bool isShellRelated;

  /// Whether a dynamic forward already logged reaching its connection cap.
  bool connectionLimitLogged = false;

  /// Per-connection stop signals of a dynamic forward, completed on stop.
  ///
  /// Each connection waits on its own completer rather than on [stopped], so
  /// a finished connection leaves nothing attached to a future that lives as
  /// long as the forward.
  final connectionStops = <Completer<void>>{};

  /// When a dynamic forward last logged a failed connection, and how many it
  /// skipped since, so a page probing ports cannot flood diagnostics.
  DateTime? lastFailureLoggedAt;
  int suppressedFailureLogs = 0;
  // Cancelled in SshSession.stopForward().
  // ignore: cancel_subscriptions
  StreamSubscription<dynamic>? subscription;
  final List<StreamSubscription<dynamic>> browserSubscriptions = [];
}

String _telemetryAuthMethodFromHost(Host? host) {
  if (host == null) {
    return 'unknown';
  }
  final hasPassword = host.password?.isNotEmpty ?? false;
  final hasKey = host.keyId != null;
  if (hasPassword && hasKey) {
    return 'password_and_key';
  }
  if (hasKey) {
    return 'key';
  }
  if (hasPassword) {
    return 'password';
  }
  return 'none';
}

String _telemetryConnectionFailureCategory(String? error) {
  final normalized = error?.toLowerCase() ?? '';
  if (normalized.contains('host key')) {
    return 'host_key';
  }
  if (normalized.contains('auth') ||
      normalized.contains('password') ||
      normalized.contains('key') ||
      normalized.contains('credential')) {
    return 'authentication';
  }
  if (normalized.contains('timeout') || normalized.contains('timed out')) {
    return 'timeout';
  }
  if (normalized.contains('network') ||
      normalized.contains('socket') ||
      normalized.contains('connection refused') ||
      normalized.contains('unreachable')) {
    return 'network';
  }
  if (normalized.contains('setup')) {
    return 'setup';
  }
  return 'unknown';
}

/// Provider for [SshService].
final sshServiceProvider = Provider<SshService>(
  (ref) => SshService(
    hostRepository: ref.watch(hostRepositoryProvider),
    keyRepository: ref.watch(keyRepositoryProvider),
    knownHostsRepository: ref.watch(knownHostsRepositoryProvider),
    hostKeyPromptHandler: ref.watch(hostKeyPromptHandlerProvider),
    interactiveAuthPromptHandler: ref.watch(
      interactiveAuthPromptHandlerProvider,
    ),
    wifiNetworkService: ref.watch(wifiNetworkServiceProvider),
    onNonFatalError: _nonFatalReporter(ref.read(telemetryServiceProvider)),
    agentForwardingResolver: ref.watch(sshAgentForwardingResolverProvider),
    identityCache: ref.watch(sshIdentityCacheProvider),
  ),
);

void Function(Object, StackTrace) _nonFatalReporter(
  TelemetryService telemetry,
) =>
    (error, stackTrace) =>
        unawaited(telemetry.recordError(error, stackTrace, fatal: false));

/// Tells the session that raised a terminal notification that the app
/// removed it once its window was on screen (see
/// [ActiveSessionsNotifier.handleTerminalNotificationViewed]).
final terminalNotificationViewedHandlerProvider =
    Provider<void Function(TerminalNotificationPayload)>(
      (ref) =>
          (payload) => ref
              .read(activeSessionsProvider.notifier)
              .handleTerminalNotificationViewed(payload),
    );

/// Counts the widgets on screen that show something about a connection, so that
/// it is only kept up to date while somebody can see it.
class ConnectionViewers extends ChangeNotifier {
  final _viewers = <int, int>{};

  /// Whether a widget that shows [connectionId] is on screen.
  bool contains(int connectionId) => _viewers.containsKey(connectionId);

  /// Counts one more widget until the returned callback runs.
  VoidCallback add(int connectionId) {
    _viewers.update(connectionId, (n) => n + 1, ifAbsent: () => 1);
    notifyListeners();
    var counted = true;
    return () {
      if (!counted) return;
      counted = false;
      final remaining = _viewers.remove(connectionId)! - 1;
      if (remaining > 0) _viewers[connectionId] = remaining;
      notifyListeners();
    };
  }
}

/// The previews on screen, such as the cards on Home.
final previewedConnectionsProvider = Provider((_) => ConnectionViewers());

/// The lists on screen that show the titles of a workspace's windows, such as
/// the open window bar. Agents animate their titles, so MonkeyMux sends those
/// of windows other than the active one only while a list shows them.
final windowTitleViewersProvider = Provider((_) => ConnectionViewers());

/// The connections of open terminal screens, on screen or covered. Such a
/// screen brings a lost connection back itself, together with its shell, so it
/// counts until the screen has another connection or closes.
final openTerminalsProvider = Provider((_) => ConnectionViewers());

/// The pauses before new attempts to bring back a host that cannot be reached.
/// A phone often needs a moment to join a network again.
const lostConnectionRetryDelays = [
  Duration(seconds: 3),
  Duration(seconds: 10),
  Duration(seconds: 30),
  Duration(minutes: 1),
];

/// Provider for tracking active SSH sessions.
final activeSessionsProvider =
    NotifierProvider<ActiveSessionsNotifier, Map<int, SshConnectionState>>(
      ActiveSessionsNotifier.new,
    );

/// Per-connection preview revision counters, updated on preview ticks without
/// replacing [activeSessionsProvider.state].
class ConnectionPreviewRevisionNotifier extends Notifier<Map<int, int>> {
  @override
  Map<int, int> build() => const <int, int>{};

  /// Increments the preview revision for [connectionId].
  void bump(int connectionId) {
    if (!ref.mounted) return;
    state = <int, int>{...state, connectionId: (state[connectionId] ?? 0) + 1};
  }

  /// Increments preview revisions for every connection in [connectionIds].
  void bumpAll(Iterable<int> connectionIds) {
    if (!ref.mounted) return;
    final next = Map<int, int>.of(state);
    var changed = false;
    for (final connectionId in connectionIds) {
      next[connectionId] = (next[connectionId] ?? 0) + 1;
      changed = true;
    }
    if (changed) {
      state = next;
    }
  }

  /// Drops preview revision state for a closed connection.
  void remove(int connectionId) {
    if (!ref.mounted || !state.containsKey(connectionId)) return;
    final next = Map<int, int>.of(state)..remove(connectionId);
    state = next;
  }

  /// Clears all per-connection preview revisions.
  void clear() {
    if (!ref.mounted || state.isEmpty) return;
    state = const <int, int>{};
  }
}

/// Map of per-connection preview revision counters.
final connectionPreviewRevisionProvider =
    NotifierProvider<ConnectionPreviewRevisionNotifier, Map<int, int>>(
      ConnectionPreviewRevisionNotifier.new,
    );

/// Per-connection preview revision watched only by preview widgets.
final connectionPreviewRevisionForProvider = Provider.autoDispose
    .family<int, int>(
      (ref, connectionId) => ref.watch(
        connectionPreviewRevisionProvider.select(
          (revisions) => revisions[connectionId] ?? 0,
        ),
      ),
    );

/// Provider for host-level connection attempt progress.
final connectionAttemptProvider =
    Provider.family<ConnectionAttemptStatus?, int>((ref, hostId) {
      ref.watch(activeSessionsProvider);
      return ref
          .read(activeSessionsProvider.notifier)
          .getConnectionAttempt(hostId);
    });

/// Lifecycle transition emitted by [ActiveSessionsNotifier].
sealed class ActiveSessionLifecycleEvent {
  const ActiveSessionLifecycleEvent();
}

/// A connection attempt started for [hostId] with progress [owner].
final class ActiveSessionAttemptStartedEvent
    extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionAttemptStartedEvent].
  const ActiveSessionAttemptStartedEvent({
    required this.hostId,
    required this.owner,
  });

  /// Target host ID.
  final int hostId;

  /// Progress owner token identity for the new attempt.
  final Object owner;
}

/// A connection attempt settled (succeeded, failed, cancelled, or cleared).
final class ActiveSessionAttemptSettledEvent
    extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionAttemptSettledEvent].
  const ActiveSessionAttemptSettledEvent({required this.hostId});

  /// Target host ID.
  final int hostId;
}

/// A session reached [SshConnectionState.connected].
final class ActiveSessionConnectedEvent extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionConnectedEvent].
  const ActiveSessionConnectedEvent({
    required this.hostId,
    required this.connectionId,
    required this.isDemo,
    this.hostIdentity,
    this.projectIdentity,
    this.forwardingHeld = false,
  });

  /// Connected host ID.
  final int hostId;

  /// Connection ID within the current process.
  final int connectionId;

  /// Whether this connection targets the synthetic App Review demo host.
  final bool isDemo;

  /// Identity digest of the host row used to establish this connection.
  final String? hostIdentity;

  /// Opaque identity of the project assigned to this connection, if any.
  final String? projectIdentity;

  /// Whether automatic port forwarding is currently held awaiting approval on
  /// this connection (link or share handoff).
  final bool forwardingHeld;
}

/// An automatic port-forwarding approval hold was released for [hostId].
final class ActiveSessionForwardingHoldReleasedEvent
    extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionForwardingHoldReleasedEvent].
  const ActiveSessionForwardingHoldReleasedEvent({required this.hostId});

  /// Target host ID.
  final int hostId;
}

/// A session was removed from [ActiveSessionsNotifier].
final class ActiveSessionDisconnectedEvent extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionDisconnectedEvent].
  const ActiveSessionDisconnectedEvent({
    required this.hostId,
    required this.connectionId,
    required this.explicit,
  });

  /// Disconnected host ID.
  final int hostId;

  /// Removed connection ID.
  final int connectionId;

  /// Whether the disconnect was initiated explicitly rather than by a drop.
  final bool explicit;
}

/// The user no longer wants a connection that was lost.
final class ActiveSessionLossDismissedEvent
    extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionLossDismissedEvent].
  const ActiveSessionLossDismissedEvent({required this.connectionId});

  /// The lost connection.
  final int connectionId;
}

/// The user closed a host, with the connections it lost.
final class ActiveSessionHostDismissedEvent
    extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionHostDismissedEvent].
  const ActiveSessionHostDismissedEvent({required this.hostId});

  /// The closed host.
  final int hostId;
}

/// All sessions were explicitly disconnected via `disconnectAll`.
final class ActiveSessionsClearedEvent extends ActiveSessionLifecycleEvent {
  /// Creates an [ActiveSessionsClearedEvent].
  const ActiveSessionsClearedEvent();
}

/// Notifier for active SSH sessions state.
class ActiveSessionsNotifier extends Notifier<Map<int, SshConnectionState>> {
  static const _previewStateRefreshInterval = Duration(milliseconds: 150);
  static const _maxTerminalNotificationExpiries = 256;

  late final SshService _sshService;
  final Set<void Function(ActiveSessionLifecycleEvent)> _lifecycleListeners =
      {};
  final Set<VoidCallback> _muxAttachmentListeners = {};

  /// Whether the app left the foreground and its connections have not been
  /// checked since. One that drops meanwhile was lost while the app was away,
  /// even when that only shows after the app is back.
  bool isAway = false;
  final _lostWhileAway = <int>{};

  /// Whether [connectionId] dropped while [isAway].
  bool wasLostWhileAway(int connectionId) =>
      _lostWhileAway.contains(connectionId);

  /// Tells listeners that the user gave up on the lost [connectionId], so
  /// nothing brings it back.
  void dismissLostConnection(int connectionId) => _emitLifecycleEvent(
    ActiveSessionLossDismissedEvent(connectionId: connectionId),
  );

  /// Tells listeners that the user closes [hostId] as a whole, so nothing
  /// brings back the connections that it lost before.
  void dismissLostConnectionsOfHost(int hostId) =>
      _emitLifecycleEvent(ActiveSessionHostDismissedEvent(hostId: hostId));

  /// Registers [listener] for connect, disconnect, and attempt-start events.
  /// Returns a callback that removes the listener.
  VoidCallback addLifecycleListener(
    void Function(ActiveSessionLifecycleEvent) listener,
  ) {
    _lifecycleListeners.add(listener);
    return () => _lifecycleListeners.remove(listener);
  }

  /// Registers [listener] for changes to any active session's multiplexer
  /// attachment ([SshSession.remoteMuxBackend] or
  /// [SshSession.remoteMuxSessionName]).
  ///
  /// Returns a callback that removes the listener.
  VoidCallback addMuxAttachmentListener(VoidCallback listener) {
    _muxAttachmentListeners.add(listener);
    return () => _muxAttachmentListeners.remove(listener);
  }

  void _emitLifecycleEvent(ActiveSessionLifecycleEvent event) {
    if (_lifecycleListeners.isEmpty) return;
    for (final listener in _lifecycleListeners.toList(growable: false)) {
      listener(event);
    }
  }

  final Map<int, int> _connectionHostIds = {};
  final Map<int, String> _connectionSessionTitles = {};
  final Map<int, ConnectionAttemptStatus> _connectionAttempts = {};
  final _progressOwners = <int, Object>{};
  final Map<int, Set<SshConnectionCancellationToken>>
  _connectionCancellationTokens = {};
  final Map<int, StreamSubscription<void>> _disconnectSubscriptions = {};
  final Map<int, StreamSubscription<_SshConnectionHealthFailure>>
  _connectionHealthFailureSubscriptions = {};
  final Map<int, StreamSubscription<TerminalNotificationRequest>>
  _terminalNotificationSubscriptions = {};
  final Map<
    ({int connectionId, int notificationId}),
    _TerminalNotificationExpiry
  >
  _terminalNotificationExpiries = {};
  final Map<({int connectionId, int notificationId}), int>
  _terminalNotificationGenerations = {};
  final Map<int, _TerminalNotificationQueue> _terminalNotificationQueues = {};
  int _nextTerminalNotificationGeneration = 0;
  final Map<int, StreamSubscription<void>> _portForwardChangeSubscriptions = {};
  final Map<int, Set<RemoteTcpListenerKey>>
  _automaticForwardDesiredExclusionsByHost = {};
  final Map<String, Set<RemoteTcpListenerKey>>
  _automaticForwardShellOwnedByEndpoint = {};
  final Map<int, SerialTaskQueue> _automaticForwardHostReconfigurationQueues =
      {};
  final Map<String, SerialTaskQueue> _automaticForwardReconfigurationQueues =
      {};
  final Set<int> _automaticForwardHeldHostIds = {};
  final Map<int, _ForwardingHold> _forwardingHolds = {};
  Timer? _previewStateRefreshTimer;
  final Set<int> _dirtyPreviewConnectionIds = {};
  final Map<int, VoidCallback> _previewListenersByConnection = {};
  final Map<int, VoidCallback> _muxAttachmentListenersByConnection = {};
  late ConnectionViewers _previewedConnections;
  Future<void>? _resumeLivenessProbeFuture;
  final Map<int, ({int hostId, Future<void> future})>
  _resumeLivenessProbesByConnection = {};
  final _backgroundStatusSyncQueue = SerialTaskQueue();

  @override
  Map<int, SshConnectionState> build() {
    _sshService = ref.watch(sshServiceProvider);
    final previewed = ref.watch(previewedConnectionsProvider)
      ..addListener(_onPreviewedConnectionsChanged);
    _previewedConnections = previewed;
    ref.onDispose(
      () => previewed.removeListener(_onPreviewedConnectionsChanged),
    );
    ref.onDispose(BackgroundSshService.setConnectionCheck(_checkConnections));
    ref.onDispose(() {
      _previewStateRefreshTimer?.cancel();
      _previewStateRefreshTimer = null;
      _dirtyPreviewConnectionIds.clear();
      _previewListenersByConnection.clear();
      for (final entry in _muxAttachmentListenersByConnection.entries) {
        _sshService
            .getSession(entry.key)
            ?.removeMuxAttachmentListener(entry.value);
      }
      _muxAttachmentListenersByConnection.clear();
      for (final subscription in _disconnectSubscriptions.values) {
        unawaited(subscription.cancel());
      }
      _disconnectSubscriptions.clear();
      for (final subscription in _connectionHealthFailureSubscriptions.values) {
        unawaited(subscription.cancel());
      }
      _connectionHealthFailureSubscriptions.clear();
      for (final subscription in _terminalNotificationSubscriptions.values) {
        unawaited(subscription.cancel());
      }
      _terminalNotificationSubscriptions.clear();
      for (final entry in _terminalNotificationExpiries.entries.toList()) {
        _expireTerminalNotification(entry.key, entry.value);
      }
      _terminalNotificationGenerations.clear();
      for (final queue in _terminalNotificationQueues.values) {
        queue.pending.clear();
      }
      _terminalNotificationQueues.clear();
      for (final subscription in _portForwardChangeSubscriptions.values) {
        unawaited(subscription.cancel());
      }
      _portForwardChangeSubscriptions.clear();
      _automaticForwardDesiredExclusionsByHost.clear();
      _automaticForwardShellOwnedByEndpoint.clear();
      _automaticForwardHostReconfigurationQueues.clear();
      _automaticForwardReconfigurationQueues.clear();
      _automaticForwardHeldHostIds.clear();
      _lifecycleListeners.clear();
      _muxAttachmentListeners.clear();
    });
    _connectionHostIds.clear();
    _forwardingHolds.clear();
    _connectionSessionTitles.clear();
    _connectionAttempts.clear();
    _progressOwners.clear();
    _connectionCancellationTokens.clear();
    return {};
  }

  Future<void> _checkConnections() => Future.wait([
    for (final session in _sshService.sessions.values)
      if (!session._isClosing && !isAppReviewDemoSession(session))
        session.client.checkConnectionNow(thorough: true),
  ]);

  /// Connect to a host.
  ///
  /// The cancellation token is registered before any `await` so a cancel
  /// request that arrives while the attempt is still warming up is honored,
  /// and it is torn down again once the attempt settles.
  /// Pass a fresh [cancellationToken] when a single screen or dialog owns
  /// this attempt. Cancelling it leaves other same-host attempts alone.
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    try {
      return await _connectHost(
        hostId,
        cancellationToken:
            cancellationToken ?? SshConnectionCancellationToken(),
        forceNew: forceNew,
        useHostThemeOverrides: useHostThemeOverrides,
      );
    } finally {
      // A link's forwarding hold belongs to the connection it opens. When
      // the attempt fails or is cancelled, no session takes it, so nothing
      // else would end it and a later normal connect would inherit it.
      _dropUnclaimedAutomaticForwardingHold(hostId);
      _emitLifecycleEvent(ActiveSessionAttemptSettledEvent(hostId: hostId));
    }
  }

  /// Reserves the host before the first async lookup and scopes cancellation
  /// to the resume attempt. Do not start automatic forwarding until the
  /// caller has verified and selected the destination.
  Future<SshConnectionResult> connectForContinuation(
    int hostId, {
    required SshConnectionCancellationToken cancellationToken,
    required bool useHostThemeOverrides,
  }) async {
    if (_connectionCancellationTokens.containsKey(hostId) ||
        getConnectionsForHost(hostId).isNotEmpty) {
      return const SshConnectionResult(success: false);
    }
    holdAutomaticForwardingUntilStarted(hostId);
    try {
      return await _connectHost(
        hostId,
        forceNew: false,
        useHostThemeOverrides: useHostThemeOverrides,
        cancellationToken: cancellationToken,
      );
    } finally {
      _dropUnclaimedAutomaticForwardingHold(hostId);
      _emitLifecycleEvent(ActiveSessionAttemptSettledEvent(hostId: hostId));
    }
  }

  Future<SshConnectionResult> _connectHost(
    int hostId, {
    required SshConnectionCancellationToken cancellationToken,
    required bool forceNew,
    required bool useHostThemeOverrides,
  }) async {
    // Only the newest attempt may publish progress for a host. An older
    // cancellation or late callback can outlive a new connection dialog.
    _progressOwners[hostId] = cancellationToken._progressKey;
    _emitLifecycleEvent(
      ActiveSessionAttemptStartedEvent(
        hostId: hostId,
        owner: cancellationToken._progressKey,
      ),
    );
    _connectionAttempts.remove(hostId);
    _connectionCancellationTokens
        .putIfAbsent(hostId, () => <SshConnectionCancellationToken>{})
        .add(cancellationToken);
    unawaited(
      cancellationToken.cancelled.then((_) {
        final pending = _connectionCancellationTokens[hostId];
        if (!ref.mounted || !(pending?.contains(cancellationToken) ?? false)) {
          return;
        }
        final attempt = _connectionAttempts[hostId];
        if (attempt == null || attempt.cancelRequested) return;
        _updateConnectionAttempt(
          hostId,
          ConnectionProgressUpdate(
            state: attempt.state,
            message: 'Cancelling connection…',
          ),
          owner: cancellationToken,
          cancelRequested: true,
        );
      }),
    );

    final SshConnectionResult result;
    try {
      result = await _runConnectAttempt(
        hostId,
        forceNew: forceNew,
        useHostThemeOverrides: useHostThemeOverrides,
        cancellationToken: cancellationToken,
      );
    } finally {
      final tokens = _connectionCancellationTokens[hostId];
      if (tokens != null) {
        tokens.remove(cancellationToken);
        if (tokens.isEmpty) {
          _connectionCancellationTokens.remove(hostId);
        }
      }
    }

    if (!cancellationToken.isCancelled || result.cancelled) {
      return result;
    }

    // The attempt raced past cancellation (for example it was reusing an
    // existing session, or it finished while the request was in flight).
    // Honor the user's intent instead of handing back a live connection.
    final connectionId = result.connectionId;
    if (result.success && connectionId != null && !result.reusedConnection) {
      for (final id in [connectionId, ...result.restoredSiblings]) {
        await disconnect(id);
      }
    }
    _updateConnectionAttempt(
      hostId,
      const ConnectionProgressUpdate(
        state: SshConnectionState.error,
        message: 'Connection cancelled',
      ),
      owner: cancellationToken,
      cancelled: true,
    );
    DiagnosticsLogService.instance.info(
      'ssh.active',
      'connect_cancelled',
      fields: {'hostId': hostId, 'phase': 'post_attempt'},
    );
    return const SshConnectionResult.userCancelled();
  }

  /// Assigns matching projects to live mux sessions opened before projects
  /// existed on [host] so Hosts and Connections reflect them right away.
  void syncHostProjects(
    Host host, {
    required bool useHostThemeOverrides,
    int? preferredConnectionId,
  }) {
    final backend = host.projectBackend;
    if (backend == null) return;
    final projects = host.projects;
    if (projects.isEmpty) return;
    final identity = computeOpenHostRestoreIdentity(host);
    final sessions = [
      for (final id in state.keys)
        if (getSession(id) case final session? when session.hostId == host.id)
          session,
    ];
    if (sessions.isEmpty) return;
    final takenNames = <String>{
      for (final session in sessions)
        if (!session.isClosing &&
            session.connectedHostIdentity == identity &&
            session.project != null)
          session.project!.name,
    };
    final ordered = [
      if (preferredConnectionId != null)
        for (final session in sessions)
          if (session.connectionId == preferredConnectionId) session,
      for (final session in sessions)
        if (session.connectionId != preferredConnectionId) session,
    ];
    final promoted = <int>[];
    for (final session in ordered) {
      final id = session.connectionId;
      if (session.isClosing ||
          state[id] != SshConnectionState.connected ||
          session.project != null ||
          !session._canShareWithProjects ||
          session.connectedHostIdentity != identity ||
          session.remoteMuxBackend != backend ||
          session.remoteMuxSessionName == null ||
          takenNames.contains(session.remoteMuxSessionName)) {
        continue;
      }
      final matched = projects
          .where((entry) => entry.name == session.remoteMuxSessionName)
          .firstOrNull;
      if (matched == null) continue;
      session._adoptProject(
        host,
        matched,
        useHostThemeOverrides: useHostThemeOverrides,
      );
      takenNames.add(matched.name);
      promoted.add(id);
    }
    if (promoted.isEmpty) return;
    state = {...state};
    for (final id in promoted) {
      _publishConnected(host.id, id);
    }
  }

  /// Assign a host-only restore after Continue verifies the bookmarked
  /// workspace. Publish the assignment to Connections and the next snapshot.
  bool claimRestoredProject(
    SshSession session,
    Host host,
    HostProject project, {
    required bool useHostThemeOverrides,
  }) {
    final id = session.connectionId;
    if (!identical(getSession(id), session) ||
        state[id] != SshConnectionState.connected ||
        session.hostId != host.id ||
        session.isClosing ||
        !session.isUnclaimedRestore ||
        !host.projects.contains(project) ||
        (session.connectedHostIdentity != null &&
            session.connectedHostIdentity !=
                computeOpenHostRestoreIdentity(host))) {
      return false;
    }
    session._assignRestoredProject(
      host,
      project,
      useHostThemeOverrides: useHostThemeOverrides,
    );
    state = {...state};
    _publishConnected(host.id, id);
    return true;
  }

  void _publishConnected(int hostId, int id) {
    final session = getSession(id);
    final project = session?.project;
    _emitLifecycleEvent(
      ActiveSessionConnectedEvent(
        hostId: hostId,
        connectionId: id,
        isDemo: session != null && isAppReviewDemoSession(session),
        hostIdentity: session?.connectedHostIdentity,
        projectIdentity: project == null
            ? null
            : projectRestoreIdentity(project, session!.projectBackend),
        forwardingHeld: isForwardingHeldForConnection(hostId, id),
      ),
    );
  }

  Future<SshConnectionResult> _runConnectAttempt(
    int hostId, {
    required bool forceNew,
    required bool useHostThemeOverrides,
    required SshConnectionCancellationToken cancellationToken,
  }) async {
    final telemetry = ref.read(telemetryServiceProvider);
    // This lookup can outlive the dialog that started the connection.
    // Give the cancellation listener an attempt to update before awaiting it.
    final cancelling = cancellationToken.isCancelled;
    _updateConnectionAttempt(
      hostId,
      ConnectionProgressUpdate(
        state: SshConnectionState.connecting,
        message: cancelling
            ? 'Cancelling connection…'
            : 'Preparing connection…',
      ),
      owner: cancellationToken,
      resetLog: true,
      cancelRequested: cancelling,
    );
    final host = await _telemetryHostForConnection(hostId);
    if (cancellationToken.isCancelled) {
      _updateConnectionAttempt(
        hostId,
        const ConnectionProgressUpdate(
          state: SshConnectionState.error,
          message: 'Connection cancelled',
        ),
        owner: cancellationToken,
        cancelled: true,
      );
      return const SshConnectionResult.userCancelled();
    }
    void markReused(int existingConnectionId) {
      // A reused session has no new handshake to settle the preparing state.
      if (identical(_progressOwners[hostId], cancellationToken._progressKey)) {
        _connectionAttempts.remove(hostId);
      }
      // Publish an adopted project even when a sibling owns progress now.
      state = {...state};
      DiagnosticsLogService.instance.info(
        'ssh.active',
        'reuse_connection',
        fields: {'hostId': hostId, 'connectionId': existingConnectionId},
      );
      unawaited(_queueBackgroundStatusSync());
      unawaited(
        telemetry.logTerminalSessionStarted(
          reusedConnection: true,
          usedBackgroundService: false,
        ),
      );
      unawaited(reconfigureAutomaticPortForwardingForHost(hostId));
    }

    // An open login may lead to an address that the host had before.
    if (!forceNew &&
        cancellationToken.projectName == null &&
        !cancellationToken.isAutoRestore) {
      final existingConnectionId = getPreferredConnectionForHost(hostId);
      if (existingConnectionId != null) {
        markReused(existingConnectionId);
        return SshConnectionResult(
          success: true,
          connectionId: existingConnectionId,
          reusedConnection: true,
        );
      }
    }

    final startedAt = DateTime.now();
    unawaited(
      telemetry.logConnectionAttempted(
        authMethod: _telemetryAuthMethodFromHost(host),
        usesJumpHost: host?.jumpHostId != null,
      ),
    );

    final result = await _sshService.connectToHost(
      hostId,
      onProgress: (update) =>
          _updateConnectionAttempt(hostId, update, owner: cancellationToken),
      useHostThemeOverrides: useHostThemeOverrides,
      cancellationToken: cancellationToken,
    );

    if (result.cancelled) {
      _updateConnectionAttempt(
        hostId,
        ConnectionProgressUpdate(
          state: SshConnectionState.error,
          message: result.error ?? 'Connection cancelled',
        ),
        owner: cancellationToken,
        cancelled: true,
      );
      unawaited(
        telemetry.logConnectionFailed(
          authMethod: _telemetryAuthMethodFromHost(host),
          usesJumpHost: host?.jumpHostId != null,
          duration: DateTime.now().difference(startedAt),
          failureCategory: 'cancelled',
        ),
      );
      DiagnosticsLogService.instance.info(
        'ssh.active',
        'connect_cancelled',
        fields: {'hostId': hostId},
      );
      return result;
    }

    if (result.success && result.connectionId != null) {
      final connectionId = result.connectionId!;
      if (result.reusedConnection) {
        // A previously unassigned recovery or pre-project login now belongs
        // to a project.
        final published = <int>{
          if (result.client != null && cancellationToken.projectName != null)
            connectionId,
          ...result.promotedProjectIds,
        };
        for (final id in published) {
          _publishConnected(hostId, id);
        }
        markReused(connectionId);
        return result;
      }
      final ids = [connectionId, ...result.restoredSiblings];
      for (final id in ids) {
        _connectionHostIds[id] = hostId;
        // Publish a link/share hold only once its connection exists.
        if (cancellationToken._hold case final hold?) {
          _forwardingHolds[id] = hold;
        }
        final session = _sshService.getSession(id);
        if (session != null) _attachSessionListeners(session);
      }
      state = {
        ...state,
        for (final id in ids) id: SshConnectionState.connected,
      };
      for (final id in {...ids, ...result.promotedProjectIds}) {
        _publishConnected(hostId, id);
      }
      final session = _sshService.getSession(connectionId);
      if (session != null) {
        unawaited(reconfigureAutomaticPortForwardingForHost(hostId));
      }
      _updateConnectionAttempt(
        hostId,
        const ConnectionProgressUpdate(
          state: SshConnectionState.connected,
          message: 'Connection established. Opening terminal…',
        ),
        owner: cancellationToken,
      );
      unawaited(_queueBackgroundStatusSync());
      unawaited(
        telemetry.logConnectionSucceeded(
          authMethod: _telemetryAuthMethodFromHost(host),
          usesJumpHost: host?.jumpHostId != null,
          duration: DateTime.now().difference(startedAt),
        ),
      );
      unawaited(
        telemetry.logTerminalSessionStarted(
          reusedConnection: false,
          usedBackgroundService: false,
        ),
      );
      // The session's client identifies demo connections even when the
      // best-effort host lookup above failed.
      if (session != null && !isAppReviewDemoSession(session)) {
        unawaited(
          ref.read(appReviewPromptServiceProvider).recordSuccessfulConnection(),
        );
      }
    } else {
      _updateConnectionAttempt(
        hostId,
        ConnectionProgressUpdate(
          state: SshConnectionState.error,
          message: result.error ?? 'Connection failed',
        ),
        owner: cancellationToken,
        unreachable: result.unreachable,
      );
      unawaited(
        telemetry.logConnectionFailed(
          authMethod: _telemetryAuthMethodFromHost(host),
          usesJumpHost: host?.jumpHostId != null,
          duration: DateTime.now().difference(startedAt),
          failureCategory: _telemetryConnectionFailureCategory(result.error),
        ),
      );
    }

    DiagnosticsLogService.instance.info(
      'ssh.active',
      'connect_result',
      fields: {
        'hostId': hostId,
        'success': result.success,
        'connectionId': result.connectionId,
        'errorType': _diagnosticSshResultErrorKind(result.error),
      },
    );
    return result;
  }

  /// Disconnect from a connection.
  Future<void> disconnect(int connectionId) => _disconnect(connectionId);

  Future<void> _disconnect(int connectionId, {String? message}) async {
    final session = _sshService.getSession(connectionId);
    final hostId = _connectionHostIds[connectionId] ?? session?.hostId;
    final endpointKey = session == null
        ? null
        : _sshEndpointKey(session.config);
    if (message != null &&
        hostId == null &&
        session == null &&
        !state.containsKey(connectionId)) {
      DiagnosticsLogService.instance.debug(
        'ssh.active',
        'unexpected_disconnect_ignored',
        fields: {'connectionId': connectionId},
      );
      return;
    }
    if (message == null) {
      DiagnosticsLogService.instance.info(
        'ssh.active',
        'disconnect',
        fields: {'connectionId': connectionId},
      );
    } else {
      DiagnosticsLogService.instance.warning(
        'ssh.active',
        'unexpected_disconnect',
        fields: {'connectionId': connectionId, 'hostId': hostId},
      );
    }
    if (message != null) {
      session?._transportLost = true;
      if (isAway) _lostWhileAway.add(connectionId);
    }
    _detachConnection(
      connectionId,
      session,
      message == null ? 'user' : 'unexpected',
    );
    try {
      final closing = _sshService.disconnect(connectionId);
      state = {...state}..remove(connectionId);
      if (hostId != null) {
        _emitLifecycleEvent(
          ActiveSessionDisconnectedEvent(
            hostId: hostId,
            connectionId: connectionId,
            explicit: message == null,
          ),
        );
      }
      if (hostId != null && message != null) {
        reportConnectionAttemptError(hostId, message);
      }
      await closing;
    } finally {
      try {
        if (hostId != null) {
          await _reconfigureAutomaticPortForwardingAfterSessionRemoval(
            hostId,
            endpointKey,
          );
        }
      } finally {
        await _queueBackgroundStatusSync();
      }
    }
  }

  void _detachConnection(int connectionId, SshSession? session, String reason) {
    _detachSessionListeners(connectionId, session: session);
    if (session != null) {
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logTerminalSessionEnded(
              duration: DateTime.now().difference(session.createdAt),
              disconnectCategory: reason,
              usedBackgroundService: false,
            ),
      );
    }
    _connectionHostIds.remove(connectionId);
    _forwardingHolds.remove(connectionId);
    _connectionSessionTitles.remove(connectionId);
  }

  /// Disconnect all active sessions.
  Future<void> disconnectAll() async {
    final sessions = _sshService.sessions;
    DiagnosticsLogService.instance.info(
      'ssh.active',
      'disconnect_all',
      fields: {'connectionCount': sessions.length},
    );
    for (final session in sessions.values) {
      _detachConnection(session.connectionId, session, 'disconnect_all');
    }
    _connectionAttempts.clear();
    _progressOwners.clear();
    _automaticForwardDesiredExclusionsByHost.clear();
    _automaticForwardShellOwnedByEndpoint.clear();
    try {
      final closing = _sshService.disconnectAll();
      state = {...state}..removeWhere((id, _) => sessions.containsKey(id));
      _emitLifecycleEvent(const ActiveSessionsClearedEvent());
      await closing;
    } finally {
      try {
        await Future.wait(
          {
            for (final session in sessions.values)
              (session.hostId, _sshEndpointKey(session.config)),
          }.map(
            (endpoint) =>
                _reconfigureAutomaticPortForwardingAfterSessionRemoval(
                  endpoint.$1,
                  endpoint.$2,
                ),
          ),
        );
      } finally {
        await _queueBackgroundStatusSync();
      }
    }
  }

  /// Get the state of a connection.
  SshConnectionState getState(int connectionId) =>
      state[connectionId] ?? SshConnectionState.disconnected;

  /// Get a session.
  SshSession? getSession(int connectionId) =>
      _sshService.getSession(connectionId);

  /// Number of pending terminal notification expiration timers.
  @visibleForTesting
  int get debugTerminalNotificationExpiryTimerCount =>
      _terminalNotificationExpiries.length;

  /// Number of native notification operations with current generations.
  @visibleForTesting
  int get debugTerminalNotificationGenerationCount =>
      _terminalNotificationGenerations.length;

  /// Maximum retained terminal notification expiration records.
  @visibleForTesting
  int get debugTerminalNotificationExpiryLimit =>
      _maxTerminalNotificationExpiries;

  /// Maximum retained native notification operations per connection.
  @visibleForTesting
  int get debugTerminalNotificationQueueLimit =>
      _TerminalNotificationQueue.maxPending;

  /// Number of retained native notification operations for a connection.
  @visibleForTesting
  int debugTerminalNotificationQueueLength(int connectionId) =>
      _terminalNotificationQueues[connectionId]?.pending.length ?? 0;

  /// Cancels expiration and reports a native terminal-notification tap.
  void handleTerminalNotificationTap(TerminalNotificationPayload payload) =>
      _closeTerminalNotification(payload, activated: true);

  /// Records a native terminal notification the app removed because the user
  /// opened its window: cancels its expiration and closes its identifier,
  /// without the activation report a tap sends.
  void handleTerminalNotificationViewed(TerminalNotificationPayload payload) =>
      _closeTerminalNotification(payload, activated: false);

  void _closeTerminalNotification(
    TerminalNotificationPayload payload, {
    required bool activated,
  }) {
    if (!isCurrentNotificationProcessGeneration(payload.processGeneration)) {
      return;
    }
    final session = getSession(payload.connectionId);
    final trackedHostId =
        session?.hostId ?? _connectionHostIds[payload.connectionId];
    if (trackedHostId != null && trackedHostId != payload.hostId) {
      return;
    }
    final notificationId =
        payload.platformNotificationId ??
        buildTerminalNotificationId(
          payload.connectionId,
          identifier: payload.notificationIdentifier,
        );
    final expiryKey = (
      connectionId: payload.connectionId,
      notificationId: notificationId,
    );
    _terminalNotificationExpiries.remove(expiryKey)?.timer.cancel();
    _terminalNotificationGenerations.remove(expiryKey);
    if (session == null || session.hostId != payload.hostId) {
      return;
    }
    if (activated) {
      session.handleTerminalNotificationActivated(
        payload.notificationIdentifier,
        reportsActivation: payload.reportsActivation,
      );
    } else {
      session.markTerminalNotificationClosed(payload.notificationIdentifier);
    }
  }

  /// Resolves an active session only when [connectionId] still belongs to
  /// [hostId] and [processGeneration] (when present) matches this process run.
  SshSession? getSessionForHost(
    int connectionId, {
    required int hostId,
    String? processGeneration,
  }) {
    if (!isCurrentNotificationProcessGeneration(processGeneration)) {
      return null;
    }
    final session = getSession(connectionId);
    if (session == null || session.hostId != hostId) {
      return null;
    }
    return session;
  }

  /// Active tunnels owned by any connected session for [hostId].
  List<ActiveTunnelInfo> getActiveTunnelsForHost(int hostId) =>
      getConnectionsForHost(hostId)
          .map(getSession)
          .whereType<SshSession>()
          .expand((session) => session.activeTunnels)
          .toList(growable: false);

  /// Applies [host]'s automatic-forwarding settings to its connected sessions.
  ///
  /// Only the newest connection owns detected forwards so one host never creates
  /// duplicate local proxies when multiple terminals are open.
  Future<void> _applyAutomaticPortForwardingForHost(
    Host host, {
    required bool includeHostLevelListeners,
    Set<RemoteTcpListenerKey> additionalExcludedListeners = const {},
  }) async {
    final sessions = getConnectionsForHost(host.id)
        .where((connectionId) {
          final connectionState = getState(connectionId);
          return connectionState == SshConnectionState.connected ||
              connectionState == SshConnectionState.reconnecting;
        })
        .map(getSession)
        .whereType<SshSession>()
        .toList(growable: false);
    final eligible = sessions.where(
      (session) => !_forwardingHolds.containsKey(session.connectionId),
    );
    final connectedSessions = eligible
        .where(
          (session) =>
              getState(session.connectionId) == SshConnectionState.connected,
        )
        .toList(growable: false);
    final owner = connectedSessions.isEmpty ? null : connectedSessions.last;
    final processRoots = eligible
        .expand((session) => session.automaticPortForwardProcessRoots)
        .toSet();
    final activeManualRemoteListeners = _manualListenerExclusions(
      sessions.expand((session) => session.activeTunnels),
    );
    if (sessions.isEmpty) {
      _automaticForwardDesiredExclusionsByHost.remove(host.id);
      return;
    }
    late final Set<RemoteTcpListenerKey> savedRemoteListeners;
    try {
      final savedForwards = await ref
          .read(portForwardRepositoryProvider)
          .getByHostId(host.id);
      savedRemoteListeners = savedForwards
          .where(
            (forward) =>
                forward.forwardType == 'local' &&
                isPortForwardLoopbackHost(forward.remoteHost),
          )
          .expand(
            (forward) => remoteTcpListenerExclusionKeys(
              forward.remoteHost,
              forward.remotePort,
            ),
          )
          .toSet();
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'saved_forward_exclusions_load_failed',
        fields: {'hostId': host.id, 'errorType': error.runtimeType},
      );
      for (final session in sessions) {
        try {
          await session.configureAutomaticPortForwarding(enabled: false);
        } on Object catch (configureError) {
          DiagnosticsLogService.instance.warning(
            'ssh.forward',
            'automatic_configuration_failed',
            fields: {
              'connectionId': session.connectionId,
              'hostId': host.id,
              'errorType': configureError.runtimeType,
            },
          );
        }
      }
      _automaticForwardDesiredExclusionsByHost.remove(host.id);
      return;
    }
    final excludedRemoteListeners = {
      ...activeManualRemoteListeners,
      ...savedRemoteListeners,
      ...additionalExcludedListeners,
    };
    var configurationFailed = false;
    final customProxyName = normalizeOptionalPortProxyName(host.portProxyName);
    var resolvedProxyName = customProxyName;
    if (customProxyName == null) {
      resolvedProxyName = generatedPortProxyName(
        host.label,
        hostId: host.id,
        includeHostId: true,
      );
    }
    try {
      resolvedProxyName = await ref
          .read(hostRepositoryProvider)
          .resolveProxyName(
            hostId: host.id,
            label: host.label,
            customName: host.portProxyName,
          );
    } on PortProxyNameConflictException catch (error) {
      resolvedProxyName = null;
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'proxy_label_conflict',
        fields: {'hostId': host.id, 'nameLength': error.proxyName.length},
      );
    } on Object catch (error) {
      if (customProxyName != null) {
        resolvedProxyName = null;
      }
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'proxy_label_check_failed',
        fields: {'hostId': host.id, 'errorType': error.runtimeType},
      );
    }
    final proxyHost =
        _allowsAutomaticForwarding(host) && resolvedProxyName != null
        ? '$resolvedProxyName.localhost'
        : null;
    final shellLineageTokens = eligible
        .map((session) => session.shellLineageToken)
        .toSet();
    Future<void> configureSession(
      SshSession session, {
      required bool enabled,
    }) async {
      try {
        if (enabled) {
          await session.updateAutomaticPortForwardProcessRoots(processRoots);
        }
        await session.configureAutomaticPortForwarding(
          enabled: enabled,
          monkeyMux: enabled ? ref.read(monkeyMuxServiceProvider) : null,
          proxyHost: proxyHost,
          excludedRemoteListeners: excludedRemoteListeners,
          shellLineageTokens: shellLineageTokens,
          includeHostLevelListeners: includeHostLevelListeners,
        );
      } on Object catch (error) {
        configurationFailed = true;
        DiagnosticsLogService.instance.warning(
          'ssh.forward',
          'automatic_configuration_failed',
          fields: {
            'connectionId': session.connectionId,
            'hostId': host.id,
            'errorType': error.runtimeType,
          },
        );
      }
    }

    for (final session in sessions) {
      if (!identical(session, owner)) {
        await configureSession(session, enabled: false);
      }
    }
    if (owner != null) {
      await configureSession(
        owner,
        enabled: _allowsAutomaticForwarding(host) && proxyHost != null,
      );
    }
    if (configurationFailed) {
      _automaticForwardDesiredExclusionsByHost.remove(host.id);
    } else {
      _automaticForwardDesiredExclusionsByHost[host.id] = Set.unmodifiable(
        activeManualRemoteListeners,
      );
    }
  }

  /// Reloads and serially reapplies automatic forwarding for [hostId].
  Future<void> reconfigureAutomaticPortForwardingForHost(int hostId) {
    final queue = _automaticForwardHostReconfigurationQueues.putIfAbsent(
      hostId,
      SerialTaskQueue.new,
    );
    return queue.run(() async {
      if (!ref.mounted) {
        return;
      }
      final triggerHost = await _telemetryHostForConnection(hostId);
      if (triggerHost != null && ref.mounted) {
        final endpointKeys = getConnectionsForHost(hostId)
            .map(getSession)
            .whereType<SshSession>()
            .map((session) => _sshEndpointKey(session.config))
            .toSet();
        for (final endpointKey in endpointKeys) {
          await _reconfigureAutomaticPortForwardingEndpoint(
            triggerHost,
            endpointKey: endpointKey,
          );
        }
      }
    });
  }

  /// Keeps automatic port forwarding off for [hostId] until the user starts
  /// it, because a link is about to open the host's first connection.
  ///
  /// A host that already has a connection keeps whatever forwarding it runs.
  /// The hold ends with [releaseAutomaticForwardingHold], or once the host
  /// has neither a connection nor a connection attempt left.
  void holdAutomaticForwardingUntilStarted(int hostId) {
    if (getConnectionsForHost(hostId).isEmpty) {
      _automaticForwardHeldHostIds.add(hostId);
    }
  }

  /// Whether an app link is holding the host's forwarding off.
  bool isAutomaticForwardingHeld(int hostId) =>
      _automaticForwardHeldHostIds.contains(hostId);

  /// A Files or chat handoff can create a socket before Terminal opens.
  bool isShareForwardingHeld(int connectionId) =>
      _forwardingHolds[connectionId] == _ForwardingHold.share;

  /// Includes the hold belonging to this particular share connection.
  bool isForwardingHeldForConnection(int hostId, int connectionId) =>
      isAutomaticForwardingHeld(hostId) ||
      (_connectionHostIds[connectionId] == hostId &&
          _forwardingHolds.containsKey(connectionId));

  /// Ends a host-wide link hold. Share holds require the exact connection.
  Future<void> releaseAutomaticForwardingHold(int hostId) {
    final removed = _automaticForwardHeldHostIds.remove(hostId);
    if (removed) {
      _emitLifecycleEvent(
        ActiveSessionForwardingHoldReleasedEvent(hostId: hostId),
      );
    }
    return reconfigureAutomaticPortForwardingForHost(hostId);
  }

  /// A Start action can authorize only the displayed connection. A stale
  /// action cannot release a later connection's hold.
  Future<void> startForwardingForConnection(int hostId, int connectionId) {
    if (!getConnectionsForHost(hostId).contains(connectionId)) {
      return Future<void>.value();
    }
    if (_forwardingHolds.remove(connectionId) != null) {
      _emitLifecycleEvent(
        ActiveSessionForwardingHoldReleasedEvent(hostId: hostId),
      );
      return reconfigureAutomaticPortForwardingForHost(hostId);
    }
    return releaseAutomaticForwardingHold(hostId);
  }

  bool _allowsAutomaticForwarding(Host host) =>
      host.autoForwardPorts && !_automaticForwardHeldHostIds.contains(host.id);

  /// Ends [hostId]'s forwarding hold once nothing is left to take it: the
  /// host has no connection and no connection attempt still running. Two
  /// link taps share one hold, so the first attempt to fail must leave it
  /// for the other.
  void _dropUnclaimedAutomaticForwardingHold(int hostId) {
    if (getConnectionsForHost(hostId).isEmpty &&
        (_connectionCancellationTokens[hostId]?.isEmpty ?? true)) {
      _automaticForwardHeldHostIds.remove(hostId);
    }
  }

  /// Reapplies automatic forwarding for every currently connected saved host.
  Future<void> reconfigureAutomaticPortForwardingForConnectedHosts() async {
    final hostIds =
        state.keys
            .map(getSession)
            .whereType<SshSession>()
            .map((session) => session.hostId)
            .toSet()
            .toList()
          ..sort();
    for (final hostId in hostIds) {
      await reconfigureAutomaticPortForwardingForHost(hostId);
    }
  }

  Future<void> _reconfigureAutomaticPortForwardingEndpoint(
    Host triggerHost, {
    required String endpointKey,
  }) {
    final queue = _automaticForwardReconfigurationQueues.putIfAbsent(
      endpointKey,
      SerialTaskQueue.new,
    );
    return queue.run(() async {
      if (!ref.mounted) {
        return;
      }
      final siblingHostIds = <int>{triggerHost.id};
      final activeSessions = state.keys
          .map(getSession)
          .whereType<SshSession>()
          .toList(growable: false);
      for (final session in activeSessions) {
        if (_sshEndpointKey(session.config) == endpointKey) {
          siblingHostIds.add(session.hostId);
        }
      }
      final siblingHosts = <Host>[];
      for (final siblingHostId in siblingHostIds) {
        final host = await _telemetryHostForConnection(siblingHostId);
        if (host != null) {
          siblingHosts.add(host);
        }
      }
      siblingHosts.sort((left, right) => left.id.compareTo(right.id));
      final connectedHostIds = activeSessions
          .where(
            (session) =>
                _sshEndpointKey(session.config) == endpointKey &&
                !_forwardingHolds.containsKey(session.connectionId) &&
                getState(session.connectionId) == SshConnectionState.connected,
          )
          .map((session) => session.hostId)
          .toSet();
      final hostLevelOwnerCandidates = siblingHosts
          .where(
            (host) =>
                _allowsAutomaticForwarding(host) &&
                connectedHostIds.contains(host.id),
          )
          .map((host) => host.id)
          .toList(growable: false);
      final hostLevelOwnerId = hostLevelOwnerCandidates.isEmpty
          ? null
          : hostLevelOwnerCandidates.first;
      siblingHosts.sort((left, right) {
        if (left.id == hostLevelOwnerId) {
          return 1;
        }
        if (right.id == hostLevelOwnerId) {
          return -1;
        }
        return left.id.compareTo(right.id);
      });
      for (final host in siblingHosts) {
        if (!ref.mounted) {
          return;
        }
        final siblingShellOwnedListeners = activeSessions
            .where(
              (session) =>
                  session.hostId != host.id &&
                  _sshEndpointKey(session.config) == endpointKey,
            )
            .expand((session) => session.activeTunnels)
            .where(
              (tunnel) =>
                  tunnel.isAutomatic && tunnel.isShellRelated && tunnel.isLocal,
            )
            .expand(
              (tunnel) => remoteTcpListenerExclusionKeys(
                tunnel.remoteHost,
                tunnel.remotePort,
              ),
            )
            .toSet();
        await _applyAutomaticPortForwardingForHost(
          host,
          includeHostLevelListeners: host.id == hostLevelOwnerId,
          additionalExcludedListeners: siblingShellOwnedListeners,
        );
      }
    });
  }

  Future<void> _reconfigureAutomaticPortForwardingAfterSessionRemoval(
    int hostId,
    String? endpointKey,
  ) async {
    _dropUnclaimedAutomaticForwardingHold(hostId);
    final triggerHost = await _telemetryHostForConnection(hostId);
    if (triggerHost != null && endpointKey != null) {
      await _reconfigureAutomaticPortForwardingEndpoint(
        triggerHost,
        endpointKey: endpointKey,
      );
      return;
    }
    await reconfigureAutomaticPortForwardingForHost(hostId);
  }

  /// Get active connection metadata for a single connection.
  ActiveConnection? getActiveConnection(int connectionId) {
    final session = _sshService.getSession(connectionId);
    final hostId = _connectionHostIds[connectionId];
    final connectionState = state[connectionId];
    if (session == null || hostId == null || connectionState == null) {
      return null;
    }
    final nativeFocusTitle = _activeNativeAcpConnectionTitle(session);
    return ActiveConnection(
      connectionId: connectionId,
      hostId: hostId,
      state: connectionState,
      createdAt: session.createdAt,
      config: session.config,
      preview: nativeFocusTitle == null
          ? session.terminalPreview
          : session.activeNativeAcpPreview,
      previewSnapshot: nativeFocusTitle == null
          ? session.terminalPreviewSnapshot
          : null,
      nativeAcpPreviewSnapshot: nativeFocusTitle == null
          ? null
          : session.activeNativeAcpPreviewSnapshot,
      terminalTheme: nativeFocusTitle == null
          ? session.terminalTheme
          : session.configuredTerminalTheme,
      terminalColorOverrides: nativeFocusTitle == null
          ? session.terminalColorOverridesSnapshot
          : null,
      sessionTitle: nativeFocusTitle ?? _connectionSessionTitles[connectionId],
      windowTitle: nativeFocusTitle == null ? session.windowTitle : null,
      iconName: nativeFocusTitle == null ? session.iconName : null,
      workingDirectory: nativeFocusTitle == null
          ? session.workingDirectory
          : null,
      shellStatus: nativeFocusTitle == null ? session.shellStatus : null,
      lastExitCode: nativeFocusTitle == null ? session.lastExitCode : null,
      remoteMuxBackend: session.remoteMuxBackend,
      remoteMuxSessionName: session.remoteMuxSessionName,
      terminalThemeLightId: session.terminalThemeLightId,
      terminalThemeDarkId: session.terminalThemeDarkId,
    );
  }

  /// Identifies the attempt whose progress is displayed for [hostId].
  /// Compare by identity before clearing a dialog's status after an await.
  Object? connectionProgressOwner(int hostId) => _progressOwners[hostId];

  /// Get the current connection attempt state for a host.
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) =>
      _connectionAttempts[hostId];

  /// Whether an attempt to connect to [hostId] is running.
  bool isConnecting(int hostId) =>
      _connectionCancellationTokens.containsKey(hostId);

  /// Whether changing this route could leave an active or pending session
  /// connected to a destination different from the saved host.
  bool isHostRouteInUse(int hostId) =>
      isConnecting(hostId) || getConnectionsForHost(hostId).isNotEmpty;

  /// Get all active connection IDs for a host.
  List<int> getConnectionsForHost(int hostId) {
    final matches = <SshSession>[];
    for (final session in _sshService.allSessions) {
      if (session.hostId == hostId) {
        matches.add(session);
      }
    }
    matches.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return matches
        .map((session) => session.connectionId)
        .toList(growable: false);
  }

  /// Get a preferred existing connection ID for a host.
  int? getPreferredConnectionForHost(int hostId) {
    final activeConnections = <SshSession>[];
    for (final session in _sshService.allSessions) {
      final connectionId = session.connectionId;
      final sessionHostId = _connectionHostIds[connectionId];
      final connectionState = state[connectionId];
      if (sessionHostId == hostId &&
          connectionState != null &&
          connectionState != SshConnectionState.error &&
          connectionState != SshConnectionState.disconnected) {
        activeConnections.add(session);
      }
    }
    if (activeConnections.isEmpty) {
      return null;
    }
    activeConnections.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return activeConnections.first.connectionId;
  }

  /// Get the newest active connection that already owns a local forward.
  int? getConnectionForActiveLocalForward(int portForwardId) {
    final activeConnections = <SshSession>[];
    for (final session in _sshService.allSessions) {
      final connectionState = state[session.connectionId];
      if (connectionState == null ||
          connectionState == SshConnectionState.error ||
          connectionState == SshConnectionState.disconnected) {
        continue;
      }

      final hasLocalForward = session.activeTunnels.any(
        (tunnel) => tunnel.portForwardId == portForwardId && tunnel.isLocal,
      );
      if (hasLocalForward) {
        activeConnections.add(session);
      }
    }
    if (activeConnections.isEmpty) {
      return null;
    }
    activeConnections.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return activeConnections.first.connectionId;
  }

  /// Get all active connection metadata for UI rendering.
  List<ActiveConnection> getActiveConnections() {
    final connections =
        state.keys
            .map(getActiveConnection)
            .whereType<ActiveConnection>()
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return connections;
  }

  /// Clear the current connection attempt state for a host.
  void clearConnectionAttempt(int hostId) {
    _progressOwners.remove(hostId);
    if (_connectionAttempts.remove(hostId) != null) {
      state = {...state};
    }
    _emitLifecycleEvent(ActiveSessionAttemptSettledEvent(hostId: hostId));
  }

  void _attachSessionListeners(SshSession session) {
    final previousPreviewListener = _previewListenersByConnection.remove(
      session.connectionId,
    );
    if (previousPreviewListener != null) {
      session.removePreviewListener(previousPreviewListener);
    }
    void previewListener() =>
        _schedulePreviewStateRefresh(session.connectionId);
    _previewListenersByConnection[session.connectionId] = previewListener;
    session.addPreviewListener(previewListener);
    final previousMuxListener = _muxAttachmentListenersByConnection.remove(
      session.connectionId,
    );
    if (previousMuxListener != null) {
      session.removeMuxAttachmentListener(previousMuxListener);
    }
    void muxAttachmentListener() {
      if (!ref.mounted) return;
      state = {...state};
      for (final listener in _muxAttachmentListeners.toList(growable: false)) {
        listener();
      }
    }

    _muxAttachmentListenersByConnection[session.connectionId] =
        muxAttachmentListener;
    session.addMuxAttachmentListener(muxAttachmentListener);
    _syncPreviewed(session);
    unawaited(_disconnectSubscriptions.remove(session.connectionId)?.cancel());
    unawaited(
      _connectionHealthFailureSubscriptions
          .remove(session.connectionId)
          ?.cancel(),
    );
    _disconnectSubscriptions[session.connectionId] = session.client.done
        .asStream()
        .listen(
          (_) => unawaited(
            handleUnexpectedDisconnect(
              session.connectionId,
              message: 'Connection closed',
            ),
          ),
          onError: (Object error, StackTrace _) => unawaited(
            handleUnexpectedDisconnect(
              session.connectionId,
              message: 'Connection lost: $error',
            ),
          ),
        );
    _connectionHealthFailureSubscriptions[session.connectionId] = session
        ._connectionHealthFailureStream
        .listen(
          (failure) => unawaited(
            handleUnexpectedDisconnect(
              failure.connectionId,
              message: failure.message,
            ),
          ),
        );
    unawaited(
      _terminalNotificationSubscriptions.remove(session.connectionId)?.cancel(),
    );
    _terminalNotificationSubscriptions[session.connectionId] = session
        .terminalNotifications
        .listen((request) => _queueTerminalNotification(session, request));
    unawaited(
      _portForwardChangeSubscriptions.remove(session.connectionId)?.cancel(),
    );
    _portForwardChangeSubscriptions[session.connectionId] = session
        .portForwardChanges
        .listen((_) => _handleSessionPortForwardsChanged(session.hostId));
  }

  void _queueTerminalNotification(
    SshSession session,
    TerminalNotificationRequest request,
  ) {
    final connectionId = session.connectionId;
    final queue = _terminalNotificationQueues.putIfAbsent(
      connectionId,
      _TerminalNotificationQueue.new,
    );
    final shouldStart = !queue.isProcessing;
    // Capture the emitting window now: the request can wait behind an
    // in-flight notification, and showing awaits session-label resolution,
    // so sampling later could record a window the user switched to after
    // the OSC event arrived.
    queue
      ..add(
        request,
        tmuxSessionName: session.activeMuxWindowSessionName,
        tmuxWindowIndex: session.activeMuxWindowIndex,
        tmuxWindowId: session.activeMuxWindowId,
        tmuxWindowTitle: session.activeMuxWindowTitle,
        tmuxWindowSubtitle: session.activeMuxWindowSubtitle,
      )
      ..isProcessing = true;
    if (!shouldStart) return;
    unawaited(_drainTerminalNotificationQueue(session, queue));
  }

  Future<void> _drainTerminalNotificationQueue(
    SshSession session,
    _TerminalNotificationQueue queue,
  ) async {
    final connectionId = session.connectionId;
    while (ref.mounted &&
        identical(_terminalNotificationQueues[connectionId], queue) &&
        queue.pending.isNotEmpty) {
      final entry = queue.pending.removeAt(0);
      try {
        await _showTerminalNotification(
          session,
          queue,
          entry.request,
          tmuxSessionName: entry.tmuxSessionName,
          tmuxWindowIndex: entry.tmuxWindowIndex,
          tmuxWindowId: entry.tmuxWindowId,
          tmuxWindowTitle: entry.tmuxWindowTitle,
          tmuxWindowSubtitle: entry.tmuxWindowSubtitle,
        );
      } on Object catch (error, stackTrace) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            library: 'ssh_service',
            context: ErrorDescription(
              'while presenting a serialized terminal notification',
            ),
          ),
        );
      }
    }
    queue.isProcessing = false;
    if (identical(_terminalNotificationQueues[connectionId], queue) &&
        queue.pending.isEmpty) {
      _terminalNotificationQueues.remove(connectionId);
    }
  }

  Future<void> _showTerminalNotification(
    SshSession session,
    _TerminalNotificationQueue queue,
    TerminalNotificationRequest request, {
    required String? tmuxSessionName,
    required int? tmuxWindowIndex,
    required String? tmuxWindowId,
    String? tmuxWindowTitle,
    String? tmuxWindowSubtitle,
  }) async {
    if (!ref.mounted) return;
    String? hostLabel;
    if (request.action == TerminalNotificationAction.show) {
      if (!ref.read(terminalNotificationsNotifierProvider)) return;
      // Skip the label lookup entirely for muted events. The lookup can
      // outlast a preference change or disconnect, so recheck before
      // replacing the current notification or its expiry timer.
      Future<bool> allowed() async {
        final prefs = await ref.read(hostNotificationPrefsReaderProvider)(
          session.hostId,
        );
        return ref.mounted &&
            identical(
              _terminalNotificationQueues[session.connectionId],
              queue,
            ) &&
            ref.read(terminalNotificationsNotifierProvider) &&
            prefs.allows(HostNotificationKind.shellNotifications);
      }

      if (!await allowed()) return;
      hostLabel = await _resolveHostLabel(session);
      if (!ref.mounted || !await allowed()) return;
    }
    final notificationService = ref.read(localNotificationServiceProvider);
    final notificationId = buildTerminalNotificationId(
      session.connectionId,
      identifier: request.platformIdentifier,
    );
    final expiryKey = (
      connectionId: session.connectionId,
      notificationId: notificationId,
    );
    final generation = ++_nextTerminalNotificationGeneration;
    _terminalNotificationGenerations[expiryKey] = generation;
    _terminalNotificationExpiries.remove(expiryKey)?.timer.cancel();
    if (request.action == TerminalNotificationAction.close) {
      try {
        await notificationService.clearTerminalNotification(notificationId);
      } finally {
        _removeTerminalNotificationGeneration(expiryKey, generation);
      }
      return;
    }
    // Title names where the tap lands: the remote program's own title, else
    // the mux window, else the terminal title, else the host. The subtitle
    // fills in whichever of host, session, and window the title leaves out.
    final title =
        request.title ??
        _nonBlank(tmuxWindowTitle) ??
        _nonBlank(session.windowTitle) ??
        hostLabel ??
        'Terminal';
    final subtitle = buildNotificationSubtitle(<String?>[
      hostLabel,
      tmuxSessionName,
      tmuxWindowTitle,
      tmuxWindowSubtitle,
    ], title: title);
    final bool didShow;
    try {
      didShow = await notificationService.showTerminalNotification(
        notificationId: notificationId,
        title: title,
        subtitle: subtitle,
        body: request.body,
        urgency: request.urgency,
        sound: request.sound,
        timeout: request.timeout,
        payload: TerminalNotificationPayload(
          hostId: session.hostId,
          connectionId: session.connectionId,
          platformNotificationId: notificationId,
          notificationIdentifier: request.identifier,
          reportsActivation: request.reportsActivation,
          focusOnActivation: request.focusOnActivation,
          tmuxSessionName: tmuxSessionName,
          tmuxWindowIndex: tmuxWindowIndex,
          tmuxWindowId: tmuxWindowId,
          processGeneration: currentNotificationProcessGeneration,
        ),
      );
    } on Object {
      _removeTerminalNotificationGeneration(expiryKey, generation);
      rethrow;
    }
    if (_terminalNotificationGenerations[expiryKey] != generation) {
      if (didShow) {
        await notificationService.clearTerminalNotification(notificationId);
      }
      return;
    }
    if (!didShow) {
      _removeTerminalNotificationGeneration(expiryKey, generation);
      return;
    }
    session.markTerminalNotificationPresented(request);
    final timeout = request.timeout;
    if (timeout == null) {
      _removeTerminalNotificationGeneration(expiryKey, generation);
      return;
    }
    if (_terminalNotificationExpiries.length >=
        _maxTerminalNotificationExpiries) {
      final oldestKey = _terminalNotificationExpiries.keys.first;
      final oldest = _terminalNotificationExpiries[oldestKey]!;
      _expireTerminalNotification(oldestKey, oldest);
    }
    late final _TerminalNotificationExpiry expiry;
    expiry = _TerminalNotificationExpiry(
      timer: Timer(
        timeout,
        () => _expireTerminalNotification(expiryKey, expiry),
      ),
      session: session,
      notificationService: notificationService,
      identifier: request.identifier,
    );
    _terminalNotificationExpiries[expiryKey] = expiry;
  }

  void _expireTerminalNotification(
    ({int connectionId, int notificationId}) key,
    _TerminalNotificationExpiry expiry,
  ) {
    if (!identical(_terminalNotificationExpiries[key], expiry)) return;
    _terminalNotificationExpiries.remove(key);
    expiry.timer.cancel();
    _terminalNotificationGenerations.remove(key);
    expiry.session.markTerminalNotificationClosed(expiry.identifier);
    unawaited(
      expiry.notificationService.clearTerminalNotification(key.notificationId),
    );
  }

  void _removeTerminalNotificationGeneration(
    ({int connectionId, int notificationId}) key,
    int generation,
  ) {
    if (_terminalNotificationGenerations[key] == generation) {
      _terminalNotificationGenerations.remove(key);
    }
  }

  /// Resolves the host's user-facing label for notification text, or `null`
  /// when the host is gone or has no label.
  Future<String?> _resolveHostLabel(SshSession session) async {
    try {
      final host = await ref
          .read(hostRepositoryProvider)
          .getById(session.hostId);
      return _nonBlank(host?.label);
    } on Object {
      return null;
    }
  }

  static String? _nonBlank(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  void _detachSessionListeners(int connectionId, {SshSession? session}) {
    final previewListener = _previewListenersByConnection.remove(connectionId);
    if (previewListener != null) {
      (session ?? _sshService.getSession(connectionId))?.removePreviewListener(
        previewListener,
      );
    }
    final muxListener = _muxAttachmentListenersByConnection.remove(
      connectionId,
    );
    if (muxListener != null) {
      (session ?? _sshService.getSession(connectionId))
          ?.removeMuxAttachmentListener(muxListener);
    }
    _dirtyPreviewConnectionIds.remove(connectionId);
    if (ref.mounted) {
      ref.read(connectionPreviewRevisionProvider.notifier).remove(connectionId);
    }
    unawaited(_disconnectSubscriptions.remove(connectionId)?.cancel());
    unawaited(
      _connectionHealthFailureSubscriptions.remove(connectionId)?.cancel(),
    );
    unawaited(
      _terminalNotificationSubscriptions.remove(connectionId)?.cancel(),
    );
    final expiries = _terminalNotificationExpiries.entries
        .where((entry) => entry.key.connectionId == connectionId)
        .toList(growable: false);
    for (final entry in expiries) {
      _expireTerminalNotification(entry.key, entry.value);
    }
    _terminalNotificationGenerations.removeWhere(
      (key, _) => key.connectionId == connectionId,
    );
    _terminalNotificationQueues.remove(connectionId)?.pending.clear();
    unawaited(_portForwardChangeSubscriptions.remove(connectionId)?.cancel());
  }

  void _onPreviewedConnectionsChanged() =>
      _sshService.allSessions.toList().forEach(_syncPreviewed);

  void _syncPreviewed(SshSession session) {
    final previewed = _previewedConnections.contains(session.connectionId);
    if (session.previewed.value == previewed) return;
    session.previewed.value = previewed;
    if (!previewed) return;
    session._runtime._refreshTerminalPreview();
    // The card is being built, so what changed out of sight shows in the next
    // frame without replacing [activeSessionsProvider.state].
    scheduleMicrotask(() {
      if (ref.mounted) {
        _bumpPreviewRevision(session.connectionId);
      }
    });
  }

  void _bumpPreviewRevision(int connectionId) {
    if (!ref.mounted) return;
    ref.read(connectionPreviewRevisionProvider.notifier).bump(connectionId);
  }

  void _schedulePreviewStateRefresh(int connectionId) {
    if (!ref.mounted) {
      return;
    }
    _dirtyPreviewConnectionIds.add(connectionId);
    if (_previewStateRefreshTimer?.isActive ?? false) {
      return;
    }
    _previewStateRefreshTimer = Timer(_previewStateRefreshInterval, () {
      _previewStateRefreshTimer = null;
      if (!ref.mounted || _dirtyPreviewConnectionIds.isEmpty) {
        _dirtyPreviewConnectionIds.clear();
        return;
      }
      final dirty = _dirtyPreviewConnectionIds.toList(growable: false);
      _dirtyPreviewConnectionIds.clear();
      ref.read(connectionPreviewRevisionProvider.notifier).bumpAll(dirty);
    });
  }

  /// Update the active coding-agent session title attached to a connection.
  void updateConnectionSessionTitle(int connectionId, String? sessionTitle) {
    final normalizedTitle = _normalizeConnectionSessionTitle(sessionTitle);
    final currentTitle = _connectionSessionTitles[connectionId];
    if (normalizedTitle == currentTitle ||
        (normalizedTitle == null && currentTitle == null)) {
      return;
    }
    if (normalizedTitle == null) {
      _connectionSessionTitles.remove(connectionId);
    } else {
      _connectionSessionTitles[connectionId] = normalizedTitle;
    }
    state = {...state};
  }

  String? _normalizeConnectionSessionTitle(String? sessionTitle) {
    final trimmed = sessionTitle?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  Future<Host?> _telemetryHostForConnection(int hostId) async {
    try {
      return await ref.read(hostRepositoryProvider).getById(hostId);
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.active',
        'host_metadata_load_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return null;
    }
  }

  void _handleSessionPortForwardsChanged(int hostId) {
    if (!ref.mounted) {
      return;
    }
    state = {...state};
    final hostSessions = getConnectionsForHost(hostId)
        .map(getSession)
        .whereType<SshSession>()
        .toList(growable: false);
    final manualRemoteListeners = _manualListenerExclusions(
      hostSessions.expand((session) => session.activeTunnels),
    );
    final endpointSession = hostSessions.isEmpty ? null : hostSessions.first;
    final endpointKey = endpointSession == null
        ? null
        : _sshEndpointKey(endpointSession.config);
    final endpointSessions = endpointKey == null
        ? const <SshSession>[]
        : state.keys
              .map(getSession)
              .whereType<SshSession>()
              .where(
                (session) => _sshEndpointKey(session.config) == endpointKey,
              )
              .toList(growable: false);
    // Shell-owned listeners only matter as exclusions for a sibling saved
    // host on the same endpoint; with one host they would just re-run the
    // remote discovery for every automatic forward this host starts.
    final shellOwnedListeners =
        endpointSessions.map((session) => session.hostId).toSet().length < 2
        ? null
        : endpointSessions
              .expand((session) => session.activeTunnels)
              .where(
                (tunnel) =>
                    tunnel.isAutomatic &&
                    tunnel.isShellRelated &&
                    tunnel.isLocal,
              )
              .map(
                (tunnel) =>
                    remoteTcpListenerKey(tunnel.remoteHost, tunnel.remotePort),
              )
              .toSet();
    final manualUnchanged = setEquals(
      _automaticForwardDesiredExclusionsByHost[hostId],
      manualRemoteListeners,
    );
    final shellOwnershipUnchanged =
        shellOwnedListeners == null ||
        setEquals(
          _automaticForwardShellOwnedByEndpoint[endpointKey],
          shellOwnedListeners,
        );
    if (manualUnchanged && shellOwnershipUnchanged) {
      return;
    }
    _automaticForwardDesiredExclusionsByHost[hostId] = Set.unmodifiable(
      manualRemoteListeners,
    );
    if (shellOwnedListeners != null) {
      _automaticForwardShellOwnedByEndpoint[endpointKey!] = Set.unmodifiable(
        shellOwnedListeners,
      );
    }
    unawaited(reconfigureAutomaticPortForwardingForHost(hostId));
  }

  void _updateConnectionAttempt(
    int hostId,
    ConnectionProgressUpdate update, {
    bool resetLog = false,
    bool? cancelRequested,
    bool cancelled = false,
    bool unreachable = false,
    SshConnectionCancellationToken? owner,
  }) {
    if (owner != null &&
        !identical(_progressOwners[hostId], owner._progressKey)) {
      return;
    }
    final existing = resetLog ? null : _connectionAttempts[hostId];
    final nextLogLines = <String>[if (existing != null) ...existing.logLines];
    if (nextLogLines.isEmpty || nextLogLines.last != update.message) {
      nextLogLines.add(update.message);
    }
    if (nextLogLines.length > 8) {
      nextLogLines.removeRange(0, nextLogLines.length - 8);
    }

    _connectionAttempts[hostId] = ConnectionAttemptStatus(
      hostId: hostId,
      state: update.state,
      latestMessage: update.message,
      logLines: List.unmodifiable(nextLogLines),
      cancelRequested:
          cancelRequested ?? (existing?.cancelRequested ?? false) || cancelled,
      cancelled: cancelled,
      unreachable: unreachable,
    );
    DiagnosticsLogService.instance.info(
      'ssh.active',
      'attempt_update',
      fields: {'hostId': hostId, 'state': update.state},
    );
    state = {...state};
  }

  /// Abandon the in-flight connection attempt(s) for [hostId].
  ///
  /// Returns `true` when at least one cancellable attempt was found. Every
  /// concurrent attempt for the host is cancelled, and each resolves with a
  /// cancelled [SshConnectionResult] shortly afterwards.
  bool cancelConnectionAttempt(int hostId) {
    final tokens = _connectionCancellationTokens[hostId];
    final cancellable =
        tokens?.where((token) => !token.isCancelled).toList(growable: false) ??
        const <SshConnectionCancellationToken>[];
    if (cancellable.isEmpty) {
      return false;
    }
    DiagnosticsLogService.instance.info(
      'ssh.active',
      'attempt_cancel_requested',
      fields: {'hostId': hostId, 'attemptCount': cancellable.length},
    );
    final existing = _connectionAttempts[hostId];
    _updateConnectionAttempt(
      hostId,
      ConnectionProgressUpdate(
        state: existing?.state ?? SshConnectionState.connecting,
        message: 'Cancelling connection…',
      ),
      cancelRequested: true,
    );
    for (final token in cancellable) {
      token.cancel();
    }
    return true;
  }

  /// Surface an unexpected connection failure in the shared attempt state.
  void reportConnectionAttemptError(int hostId, String message) {
    _updateConnectionAttempt(
      hostId,
      ConnectionProgressUpdate(
        state: SshConnectionState.error,
        message: message,
      ),
    );
  }

  /// Remove a connection that closed outside the normal user disconnect path.
  Future<void> handleUnexpectedDisconnect(
    int connectionId, {
    required String message,
  }) => _disconnect(connectionId, message: message);

  /// Probes every currently connected SSH session after returning to the
  /// foreground and disconnects any session whose transport no longer answers
  /// within [timeout].
  ///
  /// Concurrent resume triggers share the in-flight probe pass so rapid
  /// lifecycle transitions do not flood servers with duplicate keepalives.
  Future<void> probeActiveSessionsOnResume({
    Duration timeout = const Duration(seconds: 5),
  }) {
    final inFlight = _resumeLivenessProbeFuture;
    if (inFlight != null) {
      return inFlight;
    }
    late final Future<void> probe;
    probe = _probeActiveSessionsOnResume(timeout: timeout).whenComplete(() {
      if (identical(_resumeLivenessProbeFuture, probe)) {
        _resumeLivenessProbeFuture = null;
      }
    });
    _resumeLivenessProbeFuture = probe;
    return probe;
  }

  /// Waits for any in-flight resume liveness probe targeting [hostId] (or
  /// [connectionId] when provided) so callers do not attach to a session that
  /// is about to be disconnected as unresponsive.
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    final matching = <Future<void>>[
      for (final entry in _resumeLivenessProbesByConnection.entries)
        if ((connectionId != null &&
                entry.key == connectionId &&
                entry.value.hostId == hostId) ||
            entry.value.hostId == hostId)
          entry.value.future,
    ];
    if (matching.isEmpty) {
      return;
    }
    await Future.wait(
      matching.map((future) => future.catchError((Object _) {})),
    );
  }

  Future<void> _probeActiveSessionsOnResume({required Duration timeout}) async {
    if (!ref.mounted) return;
    final targets = <SshSession>[];
    for (final entry in state.entries) {
      if (entry.value != SshConnectionState.connected) continue;
      final session = _sshService.getSession(entry.key);
      if (session == null ||
          session._isClosing ||
          isAppReviewDemoSession(session)) {
        continue;
      }
      targets.add(session);
    }
    if (targets.isEmpty) return;

    DiagnosticsLogService.instance.debug(
      'ssh.active',
      'resume_liveness_probe_start',
      fields: {
        'sessionCount': targets.length,
        'timeoutMs': timeout.inMilliseconds,
      },
    );

    await Future.wait(
      targets.map((session) {
        late final Future<void> sessionProbe;
        sessionProbe =
            () async {
              final alive = await session.checkLiveness(timeout: timeout);
              if (!alive &&
                  ref.mounted &&
                  state[session.connectionId] == SshConnectionState.connected &&
                  identical(
                    _sshService.getSession(session.connectionId),
                    session,
                  )) {
                DiagnosticsLogService.instance.warning(
                  'ssh.active',
                  'resume_liveness_probe_failed',
                  fields: {
                    'connectionId': session.connectionId,
                    'hostId': session.hostId,
                  },
                );
                await handleUnexpectedDisconnect(
                  session.connectionId,
                  message:
                      'Connection became unresponsive. Reconnect to continue.',
                );
              }
            }().whenComplete(() {
              final current =
                  _resumeLivenessProbesByConnection[session.connectionId];
              if (current != null && identical(current.future, sessionProbe)) {
                _resumeLivenessProbesByConnection.remove(session.connectionId);
              }
            });
        _resumeLivenessProbesByConnection[session.connectionId] = (
          hostId: session.hostId,
          future: sessionProbe,
        );
        return sessionProbe;
      }),
    );
  }

  /// Update the session-specific terminal theme for an active connection.
  void updateSessionTheme(
    int connectionId,
    String themeId, {
    required bool isDark,
  }) {
    final session = _sshService.getSession(connectionId);
    if (session == null) {
      return;
    }
    final changed = session.setTerminalThemeId(themeId, isDark: isDark);
    if (!changed) {
      return;
    }
    state = {...state};
  }

  /// Update the session-specific terminal font size for an active connection.
  void updateSessionFontSize(int connectionId, double fontSize) {
    final session = _sshService.getSession(connectionId);
    if (session == null) {
      return;
    }
    session.terminalFontSize = fontSize;
    state = {...state};
  }

  /// Updates the native ACP session focused inside an active connection.
  void updateSessionNativeAcpFocus(
    int connectionId, {
    required AcpSessionKey? key,
    String? displayTitle,
  }) {
    final session = getSession(connectionId);
    if (session == null ||
        (session.activeNativeAcpSessionKey == key &&
            session.activeNativeAcpDisplayTitle == displayTitle)) {
      return;
    }
    final focusChanged = session.activeNativeAcpSessionKey != key;
    if (key != null) session.hasExplicitTerminalSelection = false;
    session
      ..activeNativeAcpSessionKey = key
      ..activeNativeAcpDisplayTitle = displayTitle;
    if (focusChanged || key == null) {
      session
        ..activeNativeAcpPreview = null
        ..activeNativeAcpPreviewSnapshot = null;
    }
    state = {...state};
  }

  /// Records the foreground multiplexer window published by the terminal UI.
  ///
  /// Deliberately does not notify listeners: the snapshot is read
  /// synchronously when a terminal notification is shown, and notifying on
  /// every window-list refresh would rebuild terminal UI for no visible
  /// change. Only sanitized routing identifiers are stored; anything else
  /// clears the snapshot so taps fall back to session-level navigation.
  void updateSessionMuxWindowFocus(
    int connectionId, {
    required String? sessionName,
    required int? windowIndex,
    required String? windowId,
    String? windowTitle,
    String? windowSubtitle,
  }) {
    final session = getSession(connectionId);
    if (session == null) {
      return;
    }
    final normalizedSessionName = sessionName?.trim();
    final hasTarget =
        normalizedSessionName != null &&
        normalizedSessionName.isNotEmpty &&
        windowIndex != null &&
        windowIndex >= 0;
    final normalizedWindowId =
        windowId != null && isValidTmuxWindowId(windowId.trim())
        ? windowId.trim()
        : null;
    final nextSessionName = hasTarget ? normalizedSessionName : null;
    final nextWindowIndex = hasTarget ? windowIndex : null;
    final nextWindowId = hasTarget ? normalizedWindowId : null;
    final nextWindowTitle = hasTarget ? _nonBlank(windowTitle) : null;
    final nextWindowSubtitle = hasTarget ? _nonBlank(windowSubtitle) : null;
    if (session.activeMuxWindowSessionName == nextSessionName &&
        session.activeMuxWindowIndex == nextWindowIndex &&
        session.activeMuxWindowId == nextWindowId &&
        session.activeMuxWindowTitle == nextWindowTitle &&
        session.activeMuxWindowSubtitle == nextWindowSubtitle) {
      return;
    }
    session
      ..activeMuxWindowSessionName = nextSessionName
      ..activeMuxWindowIndex = nextWindowIndex
      ..activeMuxWindowId = nextWindowId
      ..activeMuxWindowTitle = nextWindowTitle
      ..activeMuxWindowSubtitle = nextWindowSubtitle;
  }

  /// Takes the previews of the focused native ACP session, to be built when
  /// somebody looks. Returns false while a card shows them, which needs them
  /// now ([updateSessionNativeAcpPreview]).
  bool deferSessionNativeAcpPreview(
    int connectionId,
    AcpPreviewBuilder preview,
  ) {
    final session = getSession(connectionId);
    if (session == null ||
        session.activeNativeAcpSessionKey == null ||
        session.previewed.value) {
      return false;
    }
    session._pendingNativeAcpPreview = preview;
    return true;
  }

  /// Updates the bounded preview for the focused native ACP session.
  void updateSessionNativeAcpPreview(int connectionId, String? preview) {
    final session = getSession(connectionId);
    if (session == null ||
        session.activeNativeAcpSessionKey == null ||
        session.activeNativeAcpPreview == preview) {
      return;
    }
    session.activeNativeAcpPreview = preview;
    _bumpPreviewRevision(connectionId);
  }

  /// Updates the role-aware preview for the focused native ACP session.
  void updateSessionNativeAcpPreviewSnapshot(
    int connectionId,
    AcpNativePreviewSnapshot? snapshot,
  ) {
    final session = getSession(connectionId);
    if (session == null ||
        session.activeNativeAcpSessionKey == null ||
        session.activeNativeAcpPreviewSnapshot == snapshot) {
      return;
    }
    session.activeNativeAcpPreviewSnapshot = snapshot;
    _bumpPreviewRevision(connectionId);
  }

  /// Update clipboard sharing on all active sessions.
  void updateClipboardSharing({
    required bool enabled,
    required bool allowLocalClipboardRead,
  }) {
    for (final session in _sshService.allSessions) {
      session
        ..clipboardSharingEnabled = enabled
        ..localClipboardReadEnabled = allowLocalClipboardRead;
    }
  }

  var _backgroundWork = (working: 0, waiting: 0);

  /// Keep ordinary SSH lifecycle updates and changes in agent work on the
  /// same queue so a late update cannot restart a stopped service.
  Future<void> updateBackgroundWork(({int working, int waiting}) counts) async {
    if (_backgroundWork == counts) return;
    _backgroundWork = counts;
    await _queueBackgroundStatusSync();
  }

  Future<void> _syncBackgroundStatus() async {
    final connections = getActiveConnections();
    if (connections.isEmpty) {
      await BackgroundSshService.stop();
      return;
    }

    final connectedCount = connections
        .where((connection) => connection.state == SshConnectionState.connected)
        .length;

    await BackgroundSshService.updateStatus(
      connectionCount: connections.length,
      connectedCount: connectedCount,
      workingCount: _backgroundWork.working,
      waitingCount: _backgroundWork.waiting,
    );
  }

  /// Publish the current active-connection status to native keepalive surfaces.
  Future<void> syncBackgroundStatus() => _queueBackgroundStatusSync();

  Future<void> _queueBackgroundStatusSync() =>
      _backgroundStatusSyncQueue.run(_syncBackgroundStatus);
}

class _TerminalNotificationExpiry {
  const _TerminalNotificationExpiry({
    required this.timer,
    required this.session,
    required this.notificationService,
    required this.identifier,
  });

  final Timer timer;
  final SshSession session;
  final LocalNotificationService notificationService;
  final String? identifier;
}

/// A queued terminal notification bundled with the emitting multiplexer
/// window captured when the OSC event arrived.
typedef _QueuedTerminalNotification = ({
  TerminalNotificationRequest request,
  String? tmuxSessionName,
  int? tmuxWindowIndex,
  String? tmuxWindowId,
  String? tmuxWindowTitle,
  String? tmuxWindowSubtitle,
});

class _TerminalNotificationQueue {
  static const maxPending = 64;

  final List<_QueuedTerminalNotification> pending = [];
  bool isProcessing = false;

  void add(
    TerminalNotificationRequest request, {
    required String? tmuxSessionName,
    required int? tmuxWindowIndex,
    required String? tmuxWindowId,
    String? tmuxWindowTitle,
    String? tmuxWindowSubtitle,
  }) {
    final identity = request.platformIdentifier;
    if (identity != null) {
      pending.removeWhere(
        (queued) => queued.request.platformIdentifier == identity,
      );
    }
    if (pending.length >= maxPending) {
      pending.removeAt(0);
    }
    pending.add((
      request: request,
      tmuxSessionName: tmuxSessionName,
      tmuxWindowIndex: tmuxWindowIndex,
      tmuxWindowId: tmuxWindowId,
      tmuxWindowTitle: tmuxWindowTitle,
      tmuxWindowSubtitle: tmuxWindowSubtitle,
    ));
  }
}
