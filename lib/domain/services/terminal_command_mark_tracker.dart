import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import 'terminal_scrollback_text.dart';

const _maxExplicitCommandChars = 8192;

/// Immutable snapshot of one semantic command block tracked from OSC 133/633
/// shell integration marks or iTerm2 `SetMark`.
@immutable
final class TerminalCommandBlock {
  /// Creates a resolved command block.
  const TerminalCommandBlock({
    required this.id,
    required this.outputRow,
    required this.command,
    required this.output,
    this.promptRow,
    this.commandRow,
    this.endRow,
    this.exitCode,
    this.workingDirectory,
    this.isRunning = false,
    this.isExplicitSetMark = false,
    this.isCommandTruncated = false,
  });

  /// Monotonic tracker-local identifier for this block.
  final int id;

  /// Absolute buffer row where the prompt started (`133;A` / `633;A`), if
  /// still attached.
  final int? promptRow;

  /// Absolute buffer row where command input started (`133;B` / `633;B`), if
  /// still attached.
  final int? commandRow;

  /// Absolute buffer row where command output started (`133;C` / `633;C` or
  /// `1337;SetMark`).
  final int outputRow;

  /// Exclusive-or-final absolute buffer row where the command ended (`133;D` /
  /// `633;D`), if known and attached.
  final int? endRow;

  /// Extracted command line text (from `633;E`, semantic input cells, or
  /// command-to-output range).
  final String command;

  /// Extracted command output text.
  final String output;

  /// Exit status reported by `133;D;<code>` or `633;D;<code>`, if known.
  final int? exitCode;

  /// Working directory recorded when the command ran, if known.
  final String? workingDirectory;

  /// Whether the command has not yet reported completion (`D`).
  final bool isRunning;

  /// Whether this mark originated from iTerm2 `1337;SetMark` rather than
  /// OSC 133/633 shell integration.
  final bool isExplicitSetMark;

  /// Whether the captured command text was truncated (for example an OSC 633;E
  /// payload longer than the retained limit) and cannot be rerun verbatim.
  final bool isCommandTruncated;

  /// Earliest absolute row belonging to this block (for gutter alignment and
  /// jump scrolling).
  int get startRow => commandRow ?? promptRow ?? outputRow;

  /// Last inclusive absolute row belonging to this block.
  int get lastRow {
    final end = endRow;
    if (end == null) return outputRow;
    return math.max(outputRow, end);
  }

  /// Whether this block finished with a non-zero exit code.
  bool get hasFailed => exitCode != null && exitCode != 0;

  /// Whether a non-empty command line was captured.
  bool get hasCommand => command.trim().isNotEmpty;

  /// Whether non-empty command output was captured.
  bool get hasOutput => output.trim().isNotEmpty;

  /// Number of non-empty/logical lines in [output].
  int get outputLineCount {
    if (output.isEmpty) return 0;
    return '\n'.allMatches(output).length + 1;
  }

  /// First single-line summary of [command], or a fallback label when absent.
  String get displayCommand {
    final trimmed = command.trim();
    if (trimmed.isEmpty) {
      return isExplicitSetMark ? 'Marked line' : 'Command';
    }
    final firstLine = trimmed.split(RegExp(r'[\r\n]+')).first.trim();
    return firstLine.isEmpty ? 'Command' : firstLine;
  }
}

final class _TrackedCommandBlock {
  _TrackedCommandBlock({
    required this.id,
    required this.buffer,
    required this.outputAnchor,
    required this.isRunning,
    required this.isExplicitSetMark,
    this.promptAnchor,
    this.commandAnchor,
    this.explicitCommand,
    this.isExplicitCommandTruncated = false,
    this.hadStartAnchor = false,
    this.workingDirectory,
  });

  final int id;
  final Buffer buffer;
  CellAnchor? promptAnchor;
  CellAnchor? commandAnchor;
  final CellAnchor outputAnchor;
  CellAnchor? endAnchor;
  String? explicitCommand;
  bool isExplicitCommandTruncated;
  final bool hadStartAnchor;
  int? exitCode;
  String? workingDirectory;
  bool isRunning;
  final bool isExplicitSetMark;

  void disposeAnchors() {
    promptAnchor?.dispose();
    commandAnchor?.dispose();
    outputAnchor.dispose();
    endAnchor?.dispose();
  }
}

/// Decodes VS Code OSC 633;E command-line escaping (`\\`, `\xNN`, `\n`, `\r`,
/// `\t`, `\;`).
@visibleForTesting
String decodeOsc633CommandLine(String raw) {
  if (raw.isEmpty || !raw.contains(r'\')) return raw;
  final out = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final char = raw[i];
    if (char != r'\' || i + 1 >= raw.length) {
      out.write(char);
      continue;
    }
    final next = raw[i + 1];
    switch (next) {
      case r'\':
        out.write(r'\');
        i++;
      case 'n':
        out.write('\n');
        i++;
      case 'r':
        out.write('\r');
        i++;
      case 't':
        out.write('\t');
        i++;
      case ';':
        out.write(';');
        i++;
      case 'x' when i + 3 < raw.length:
        final hex = raw.substring(i + 2, i + 4);
        final code = int.tryParse(hex, radix: 16);
        if (code != null) {
          out.writeCharCode(code);
          i += 3;
        } else {
          out.write(char);
        }
      default:
        out.write(next);
        i++;
    }
  }
  return out.toString();
}

/// Tracks semantic command blocks emitted by OSC 133/633 shell integration and
/// iTerm2 `1337;SetMark`.
class TerminalCommandMarkTracker {
  /// Creates a bounded command-mark tracker.
  TerminalCommandMarkTracker({this.maxRetainedMarks = 200});

  /// Maximum attached anchors retained across both terminal buffers.
  final int maxRetainedMarks;
  Terminal? _terminal;
  int _nextId = 1;
  int _generation = 0;
  final _blocks = <_TrackedCommandBlock>[];

  /// Monotonic generation incremented whenever [reset] clears tracked state
  /// (for example on MonkeyMux window switches or reconnects).
  int get generation => _generation;

  Buffer? _pendingBuffer;
  CellAnchor? _pendingPromptAnchor;
  CellAnchor? _pendingCommandAnchor;
  String? _pendingExplicitCommand;
  bool _pendingExplicitCommandTruncated = false;
  bool _pendingHasContinuationPrompt = false;
  String? _lastWorkingDirectory;

  Iterable<_TrackedCommandBlock> get _activeBlocks =>
      _blocks.where((block) => identical(block.buffer, _terminal?.buffer));

  /// Number of command marks still attached to the active terminal buffer.
  int get markCount {
    _pruneDetached();
    return _activeBlocks.length;
  }

  /// Whether the attached terminal is currently displaying its alternate
  /// screen buffer (for example full-screen TUIs such as vim or Claude Code).
  bool get isOnAlternateBuffer {
    final terminal = _terminal;
    if (terminal == null) return false;
    return terminal.isUsingAltBuffer;
  }

  /// Whether shell integration indicates the terminal is currently idle at a
  /// shell prompt (not on the alternate buffer and no command is running) with
  /// a recoverable input boundary.
  bool get isAtIdlePrompt {
    final terminal = _terminal;
    if (terminal == null || terminal.isUsingAltBuffer) return false;
    _pruneDetached();
    final latest = _activeBlocks.lastOrNull;
    if (latest != null && latest.isRunning) return false;
    if (!identical(_pendingBuffer, terminal.buffer)) return false;
    if (_pendingCommandAnchor?.attached ?? false) return true;
    final promptAnchor = _pendingPromptAnchor;
    if (promptAnchor == null || !promptAnchor.attached) return false;
    // If CSI K erased and detached the command anchor while the prompt anchor
    // survived, only allow idle-prompt detection when semantic prompt/input
    // tags are present so draft detection can recover the input boundary.
    return _hasSemanticPromptMetadataOnActivePrompt(
      terminal.buffer,
      promptAnchor,
    );
  }

  bool _hasSemanticPromptMetadataOnActivePrompt(
    Buffer buffer,
    CellAnchor promptAnchor,
  ) {
    final lineCount = buffer.lines.length;
    if (promptAnchor.y < 0 || promptAnchor.y >= lineCount) return false;
    final endRow = math.min(
      math.max(promptAnchor.y, buffer.absoluteCursorY),
      lineCount - 1,
    );
    for (var row = promptAnchor.y; row <= endRow; row++) {
      final line = buffer.lines[row];
      for (var col = 0; col < line.length; col++) {
        final content = line.getSemanticContent(col);
        if (content == SemanticContent.prompt ||
            content == SemanticContent.input) {
          return true;
        }
      }
    }
    return false;
  }

  /// Whether the user has already typed non-whitespace input at the active
  /// idle shell prompt.
  bool get hasPendingPromptInput => _inspectPendingPromptInput().hasInput;

  /// Whether the active idle shell prompt has a multiline pending draft
  /// (either a continuation prompt such as Bash `PS2` or input spanning
  /// multiple non-wrapped logical lines).
  bool get hasMultilinePendingPromptInput =>
      _inspectPendingPromptInput().isMultiline;

  ({bool hasInput, bool isMultiline}) _inspectPendingPromptInput() {
    if (!isAtIdlePrompt) return (hasInput: false, isMultiline: false);
    final terminal = _terminal;
    if (terminal == null) return (hasInput: false, isMultiline: false);
    final buffer = terminal.buffer;
    final lineCount = buffer.lines.length;
    if (lineCount <= 0) return (hasInput: false, isMultiline: false);
    final cmdAnchor =
        (_pendingCommandAnchor != null && _pendingCommandAnchor!.attached)
        ? _pendingCommandAnchor
        : null;
    final promptRow = _attachedRow(_pendingPromptAnchor, lineCount);
    final anchorRow = cmdAnchor != null
        ? cmdAnchor.y.clamp(0, lineCount - 1)
        : promptRow;
    if (anchorRow == null) return (hasInput: false, isMultiline: false);
    final scanStart = promptRow != null
        ? math.min(promptRow, anchorRow)
        : anchorRow;
    var endRow = math.min(
      math.max(anchorRow, buffer.absoluteCursorY),
      lineCount - 1,
    );
    // Include any active semantic prompt/input continuation rows below the
    // cursor (for example when the user moves the cursor up to an empty first
    // line of a multiline draft).
    for (var row = endRow + 1; row < lineCount; row++) {
      final line = buffer.lines[row];
      var hasPromptOrInput = false;
      var hasOutput = false;
      for (var col = 0; col < line.length; col++) {
        final content = line.getSemanticContent(col);
        if (content == SemanticContent.prompt ||
            content == SemanticContent.input) {
          hasPromptOrInput = true;
          break;
        }
        if (content == SemanticContent.output) {
          hasOutput = true;
          break;
        }
      }
      if (hasOutput) break;
      if (hasPromptOrInput || line.isWrapped) {
        endRow = row;
      }
    }

    // Prefer semantic cell tags (`SemanticContent.input`) whenever the terminal
    // has semantic prompt/input metadata on these rows so right-prompt cells
    // (`OSC 633;H` .. `633;I`, tagged `SemanticContent.prompt`) are excluded
    // and CSI K anchor detachment still recovers typed input.
    var hasSemanticTags = false;
    for (var row = scanStart; row <= endRow && !hasSemanticTags; row++) {
      final line = buffer.lines[row];
      for (var col = 0; col < line.length; col++) {
        final content = line.getSemanticContent(col);
        if (content == SemanticContent.prompt ||
            content == SemanticContent.input) {
          hasSemanticTags = true;
          break;
        }
      }
    }

    var hasInput = false;
    var logicalLinesWithInput = 0;
    var currentLogicalHasInput = false;
    var sawLogicalBreak = false;

    for (var row = anchorRow; row <= endRow; row++) {
      final line = buffer.lines[row];
      if (row > anchorRow && !line.isWrapped) {
        sawLogicalBreak = true;
        if (currentLogicalHasInput) {
          logicalLinesWithInput++;
          currentLogicalHasInput = false;
        }
      }
      if (hasSemanticTags) {
        final startCol = (cmdAnchor != null && row == anchorRow)
            ? math.max(0, cmdAnchor.x)
            : 0;
        for (var col = startCol; col < line.length; col++) {
          if (line.getSemanticContent(col) != SemanticContent.input) continue;
          final width = line.getWidth(col);
          if (width == 0) continue;
          final glyphEnd = math.min(col + width, line.length);
          if (line.getText(col, glyphEnd).trim().isNotEmpty) {
            hasInput = true;
            currentLogicalHasInput = true;
            break;
          }
        }
      } else if (cmdAnchor != null) {
        final startCol = row == anchorRow ? math.max(0, cmdAnchor.x) : 0;
        if (startCol < line.length &&
            line.getText(startCol, line.length).trim().isNotEmpty) {
          hasInput = true;
          currentLogicalHasInput = true;
        }
      }
    }
    if (currentLogicalHasInput) {
      logicalLinesWithInput++;
    }
    final isMultiline =
        hasInput &&
        (_pendingHasContinuationPrompt ||
            logicalLinesWithInput > 1 ||
            sawLogicalBreak);
    return (hasInput: hasInput, isMultiline: isMultiline);
  }

  /// Attaches this tracker to a persistent terminal.
  void attach(Terminal terminal) {
    if (identical(_terminal, terminal)) return;
    reset(keepTerminalReference: false);
    _terminal = terminal;
  }

  /// Handles OSC 133/633 shell integration marks and iTerm2 `1337;SetMark`.
  ///
  /// Returns `true` when a command block was added or finalized so listeners
  /// can refresh command-block UI affordances.
  bool handlePrivateOsc(
    String code,
    List<String> args, {
    String? workingDirectory,
  }) {
    final terminal = _terminal;
    if (terminal == null || maxRetainedMarks <= 0) return false;
    final trimmedCwd = workingDirectory?.trim();
    if (trimmedCwd != null && trimmedCwd.isNotEmpty) {
      _lastWorkingDirectory = trimmedCwd;
    }

    if (code == '1337' && args.firstOrNull == 'SetMark') {
      return _addCommandBlock(
        terminal.buffer,
        isExplicitSetMark: true,
        isRunning: false,
      );
    }

    if (code != '133' && code != '633') return false;
    final action = args.firstOrNull;
    if (action == null || action.isEmpty) return false;

    final buffer = terminal.buffer;
    switch (action) {
      case 'A':
        if (code == '133' && _isContinuationOrSecondaryPrompt(args)) {
          if (identical(_pendingBuffer, buffer)) {
            _pendingHasContinuationPrompt = true;
          }
          return false;
        }
        final finalized = _finalizeRunningBlock(buffer, exitCode: null);
        _clearPending();
        _pendingBuffer = buffer;
        _pendingPromptAnchor = buffer.createAnchorFromOffset(
          CellOffset(buffer.cursorX, buffer.absoluteCursorY),
        );
        return finalized;
      case 'N':
        final finalized = _finalizeRunningBlock(buffer, exitCode: null);
        _clearPending();
        _pendingBuffer = buffer;
        _pendingPromptAnchor = buffer.createAnchorFromOffset(
          CellOffset(buffer.cursorX, buffer.absoluteCursorY),
        );
        return finalized;
      case 'P':
        if (code == '633') {
          for (final prop in args.skip(1)) {
            if (prop.startsWith('Cwd=')) {
              final cwd = prop.substring('Cwd='.length).trim();
              if (cwd.isNotEmpty) {
                _lastWorkingDirectory = cwd;
              }
            }
          }
          return false;
        }
        // OSC 133;P marks a prompt; k=c (continuation) and k=s (secondary)
        // belong to the current prompt, whereas primary prompts (omitted k or
        // k=i, including MonkeyMux replays) end any still-running block.
        if (_isContinuationOrSecondaryPrompt(args)) {
          if (identical(_pendingBuffer, buffer)) {
            _pendingHasContinuationPrompt = true;
          }
          return false;
        }
        final finalized = _finalizeRunningBlock(buffer, exitCode: null);
        _clearPending();
        _pendingBuffer = buffer;
        _pendingPromptAnchor = buffer.createAnchorFromOffset(
          CellOffset(buffer.cursorX, buffer.absoluteCursorY),
        );
        return finalized;
      case 'F':
        // OSC 633;F starts a continuation prompt (for example PS2).
        if (code == '633' && identical(_pendingBuffer, buffer)) {
          _pendingHasContinuationPrompt = true;
        }
        return false;
      case 'G':
        // OSC 633;G ends a continuation prompt and resumes command input.
        if (code == '633') {
          if (!identical(_pendingBuffer, buffer)) {
            _clearPending();
            _pendingBuffer = buffer;
          }
          _pendingHasContinuationPrompt = true;
          _pendingCommandAnchor ??= buffer.createAnchorFromOffset(
            CellOffset(buffer.cursorX, buffer.absoluteCursorY),
          );
        }
        return false;
      case 'B':
        if (!identical(_pendingBuffer, buffer)) {
          _clearPending();
          _pendingBuffer = buffer;
        }
        if (_pendingHasContinuationPrompt &&
            _pendingCommandAnchor != null &&
            _pendingCommandAnchor!.attached) {
          return false;
        }
        _pendingCommandAnchor?.dispose();
        _pendingCommandAnchor = buffer.createAnchorFromOffset(
          CellOffset(buffer.cursorX, buffer.absoluteCursorY),
        );
        return false;
      case 'I':
        // OSC 633;I ends a right prompt (`633;H` .. `633;I`): keep the
        // original primary command anchor intact so draft detection still
        // starts where the user edits input. OSC 133;I starts input (often on
        // continuation prompts), so only seed the anchor when none is set yet.
        if (code == '633') {
          return false;
        }
        if (!identical(_pendingBuffer, buffer)) {
          _clearPending();
          _pendingBuffer = buffer;
        }
        if (_pendingCommandAnchor == null || !_pendingCommandAnchor!.attached) {
          _pendingCommandAnchor?.dispose();
          _pendingCommandAnchor = buffer.createAnchorFromOffset(
            CellOffset(buffer.cursorX, buffer.absoluteCursorY),
          );
        }
        return false;
      case 'E':
        if (code == '633' && args.length >= 2) {
          if (!identical(_pendingBuffer, buffer)) {
            _clearPending();
            _pendingBuffer = buffer;
          }
          final decoded = decodeOsc633CommandLine(args[1]).trimRight();
          if (decoded.trim().isNotEmpty) {
            final truncated = decoded.length > _maxExplicitCommandChars;
            _pendingExplicitCommandTruncated = truncated;
            _pendingExplicitCommand = truncated
                ? decoded.substring(0, _maxExplicitCommandChars)
                : decoded;
          }
        }
        return false;
      case 'C':
        // Deduplicate same-row repeated C markers (such as MonkeyMux
        // deferred-wrap replay) BEFORE finalizing the running block so the
        // block stays open and captures subsequent output.
        _pruneDetached();
        final previous = _activeBlocks.lastOrNull;
        if (previous != null &&
            previous.outputAnchor.y == buffer.absoluteCursorY) {
          if (identical(_pendingBuffer, buffer) &&
              _pendingExplicitCommand != null) {
            previous
              ..explicitCommand = _pendingExplicitCommand
              ..isExplicitCommandTruncated = _pendingExplicitCommandTruncated;
          }
          _clearPending();
          return false;
        }
        _finalizeRunningBlock(buffer, exitCode: null);
        return _addCommandBlock(
          buffer,
          isExplicitSetMark: false,
          isRunning: true,
        );
      case 'D':
        final exitCode = args.length > 1 ? int.tryParse(args[1].trim()) : null;
        return _finalizeRunningBlock(buffer, exitCode: exitCode);
      default:
        return false;
    }
  }

  bool _addCommandBlock(
    Buffer buffer, {
    required bool isExplicitSetMark,
    required bool isRunning,
  }) {
    _pruneDetached();
    final offset = CellOffset(buffer.cursorX, buffer.absoluteCursorY);
    final previous = _activeBlocks.lastOrNull;
    if (previous != null && previous.outputAnchor.y == offset.y) {
      // Preserve existing deduplication behavior when C repeats on the same
      // row (for example after a MonkeyMux semantic replay), while still
      // refreshing any explicit command or running flag.
      if (!isExplicitSetMark && _pendingExplicitCommand != null) {
        previous
          ..explicitCommand = _pendingExplicitCommand
          ..isExplicitCommandTruncated = _pendingExplicitCommandTruncated;
      }
      _clearPending();
      return false;
    }
    final usePending = !isExplicitSetMark && identical(_pendingBuffer, buffer);
    final promptAnchor = usePending ? _pendingPromptAnchor : null;
    final commandAnchor = usePending ? _pendingCommandAnchor : null;
    final explicitCommand = usePending ? _pendingExplicitCommand : null;
    final explicitTruncated = usePending && _pendingExplicitCommandTruncated;
    if (usePending) {
      // Ownership of pending anchors transfers to the new block.
      _pendingPromptAnchor = null;
      _pendingCommandAnchor = null;
      _pendingExplicitCommand = null;
      _pendingExplicitCommandTruncated = false;
      _pendingHasContinuationPrompt = false;
      _pendingBuffer = null;
    } else {
      _clearPending();
    }

    _blocks.add(
      _TrackedCommandBlock(
        id: _nextId++,
        buffer: buffer,
        promptAnchor: promptAnchor,
        commandAnchor: commandAnchor,
        outputAnchor: buffer.createAnchorFromOffset(offset),
        explicitCommand: explicitCommand,
        isExplicitCommandTruncated: explicitTruncated,
        hadStartAnchor: promptAnchor != null || commandAnchor != null,
        workingDirectory: _lastWorkingDirectory,
        isRunning: isRunning,
        isExplicitSetMark: isExplicitSetMark,
      ),
    );
    while (_blocks.length > maxRetainedMarks) {
      _blocks.removeAt(0).disposeAnchors();
    }
    return true;
  }

  bool _finalizeRunningBlock(Buffer buffer, {required int? exitCode}) {
    _pruneDetached();
    _TrackedCommandBlock? latest;
    for (final block in _blocks.reversed) {
      if (!identical(block.buffer, _terminal?.buffer)) continue;
      if (block.isExplicitSetMark) continue;
      latest = block;
      break;
    }
    if (latest == null || !latest.isRunning) return false;
    latest.isRunning = false;
    latest.endAnchor?.dispose();
    latest.endAnchor = buffer.createAnchorFromOffset(
      CellOffset(buffer.cursorX, buffer.absoluteCursorY),
    );
    if (exitCode != null) {
      latest.exitCode = exitCode;
    }
    return true;
  }

  static bool _isContinuationOrSecondaryPrompt(List<String> args) =>
      args.skip(1).any((param) {
        final normalized = param.trim().toLowerCase();
        return normalized == 'k=c' || normalized == 'k=s';
      });

  /// Returns the closest mark before [absoluteRow], wrapping to the newest.
  /// Only marks in the active terminal buffer participate in navigation.
  int? previousMarkRow(int absoluteRow) {
    _pruneDetached();
    int? newestRow;
    for (final block in _blocks.reversed) {
      if (!identical(block.buffer, _terminal?.buffer)) continue;
      final row = block.outputAnchor.y;
      newestRow ??= row;
      if (row < absoluteRow) return row;
    }
    return newestRow;
  }

  /// Resolves all attached command blocks in the active terminal buffer,
  /// ordered oldest to newest.
  ///
  /// Pass [includeCommand] or [includeOutput] as `false` for lightweight UI
  /// overlays (such as the scrollback gutter) to avoid scanning scrollback
  /// cells on every frame.
  List<TerminalCommandBlock> commandBlocks({
    String? fallbackWorkingDirectory,
    bool includeCommand = true,
    bool includeOutput = true,
  }) {
    final terminal = _terminal;
    if (terminal == null) return const <TerminalCommandBlock>[];
    _pruneDetached();
    final buffer = terminal.buffer;
    final active = _activeBlocks.toList(growable: false);
    if (active.isEmpty) return const <TerminalCommandBlock>[];
    final resolved = <TerminalCommandBlock>[];
    for (var i = 0; i < active.length; i++) {
      final block = active[i];
      final nextBlock = i + 1 < active.length ? active[i + 1] : null;
      resolved.add(
        _resolveBlock(
          buffer,
          block,
          nextBlock: nextBlock,
          fallbackWorkingDirectory: fallbackWorkingDirectory,
          includeCommand: includeCommand,
          includeOutput: includeOutput,
        ),
      );
    }
    return List<TerminalCommandBlock>.unmodifiable(resolved);
  }

  /// Returns the newest attached command block in the active terminal buffer,
  /// or `null` when none exist.
  TerminalCommandBlock? latestCommandBlock({
    String? fallbackWorkingDirectory,
    bool includeCommand = true,
    bool includeOutput = true,
  }) {
    final terminal = _terminal;
    if (terminal == null) return null;
    _pruneDetached();
    final active = _activeBlocks.toList(growable: false);
    if (active.isEmpty) return null;
    return _resolveBlock(
      terminal.buffer,
      active.last,
      nextBlock: null,
      fallbackWorkingDirectory: fallbackWorkingDirectory,
      includeCommand: includeCommand,
      includeOutput: includeOutput,
    );
  }

  /// Resolves the live attached command block with [id] in the active terminal
  /// buffer, or `null` when it has scrolled off or been cleared.
  TerminalCommandBlock? blockById(
    int id, {
    String? fallbackWorkingDirectory,
    bool includeCommand = true,
    bool includeOutput = true,
  }) {
    final terminal = _terminal;
    if (terminal == null) return null;
    _pruneDetached();
    final active = _activeBlocks.toList(growable: false);
    for (var i = 0; i < active.length; i++) {
      if (active[i].id != id) continue;
      final nextBlock = i + 1 < active.length ? active[i + 1] : null;
      return _resolveBlock(
        terminal.buffer,
        active[i],
        nextBlock: nextBlock,
        fallbackWorkingDirectory: fallbackWorkingDirectory,
        includeCommand: includeCommand,
        includeOutput: includeOutput,
      );
    }
    return null;
  }

  /// Finds the attached command block covering [absoluteRow], if any.
  TerminalCommandBlock? blockAtRow(
    int absoluteRow, {
    String? fallbackWorkingDirectory,
  }) {
    final blocks = commandBlocks(
      fallbackWorkingDirectory: fallbackWorkingDirectory,
    );
    for (final block in blocks.reversed) {
      if (absoluteRow >= block.startRow && absoluteRow <= block.lastRow) {
        return block;
      }
    }
    return null;
  }

  TerminalCommandBlock _resolveBlock(
    Buffer buffer,
    _TrackedCommandBlock tracked, {
    required _TrackedCommandBlock? nextBlock,
    required String? fallbackWorkingDirectory,
    bool includeCommand = true,
    bool includeOutput = true,
  }) {
    final lineCount = buffer.lines.length;
    final maxRow = math.max(0, lineCount - 1);
    final outputRow = math.max(0, math.min(tracked.outputAnchor.y, maxRow));
    final promptRow = _attachedRow(tracked.promptAnchor, lineCount);
    final commandRow = _attachedRow(tracked.commandAnchor, lineCount);
    final rawEndRow = _attachedRow(tracked.endAnchor, lineCount);

    final explicit = tracked.explicitCommand?.trim();
    final hasExplicit = explicit != null && explicit.isNotEmpty;
    final command = includeCommand
        ? _extractCommandText(
            buffer,
            tracked,
            promptRow: promptRow,
            commandRow: commandRow,
            outputRow: outputRow,
          )
        : (hasExplicit ? explicit : '');
    final outputBounds = _resolveOutputBounds(
      buffer,
      tracked,
      outputRow: outputRow,
      rawEndRow: rawEndRow,
      nextBlock: nextBlock,
      lineCount: lineCount,
    );
    final output = includeOutput
        ? _extractOutputText(
            buffer,
            startRow: outputBounds.startRow,
            startCol: outputBounds.startCol,
            endRowInclusive: outputBounds.endRowInclusive,
            endColExclusive: outputBounds.endColExclusive,
          )
        : '';

    final cwd = _firstNonEmpty(
      tracked.workingDirectory,
      fallbackWorkingDirectory,
    );
    final bufferCaptureIncomplete =
        !hasExplicit &&
        !tracked.isExplicitSetMark &&
        promptRow == null &&
        commandRow == null &&
        (tracked.hadStartAnchor || command.isNotEmpty);

    return TerminalCommandBlock(
      id: tracked.id,
      promptRow: promptRow,
      commandRow: commandRow,
      outputRow: outputRow,
      endRow: outputBounds.endRowInclusive,
      command: command,
      output: output,
      exitCode: tracked.exitCode,
      workingDirectory: cwd,
      isRunning: tracked.isRunning,
      isExplicitSetMark: tracked.isExplicitSetMark,
      isCommandTruncated:
          (tracked.isExplicitCommandTruncated && hasExplicit) ||
          bufferCaptureIncomplete,
    );
  }

  String _extractCommandText(
    Buffer buffer,
    _TrackedCommandBlock tracked, {
    required int? promptRow,
    required int? commandRow,
    required int outputRow,
  }) {
    final explicit = tracked.explicitCommand?.trimRight();
    if (explicit != null && explicit.trim().isNotEmpty) {
      return explicit;
    }
    if (tracked.isExplicitSetMark) return '';
    final lineCount = buffer.lines.length;
    if (lineCount == 0) return '';

    // 1. Prefer semantic input cells (OSC 133;B / 633;B cells marked as
    // SemanticContent.input), which stay exact across prompts, right-prompts,
    // and MonkeyMux screen replays.
    final scanStart = math.max(
      0,
      math.min(
        promptRow ?? commandRow ?? math.max(0, outputRow - 1),
        outputRow,
      ),
    );
    final scanEnd = math.min(outputRow, lineCount - 1);
    final semanticLines = <String>[];
    final outputColLimit = math.max(0, tracked.outputAnchor.x);
    for (var row = scanStart; row <= scanEnd; row++) {
      final line = buffer.lines[row];
      final colLimit = row == outputRow
          ? math.min(line.length, outputColLimit)
          : line.length;
      final buf = StringBuffer();
      var sawInput = false;
      for (var col = 0; col < colLimit; col++) {
        if (line.getSemanticContent(col) != SemanticContent.input) continue;
        final width = line.getWidth(col);
        if (width == 0) continue;
        sawInput = true;
        final glyphEnd = math.min(col + width, line.length);
        final text = line.getText(col, glyphEnd);
        buf.write(text.isEmpty ? ' ' : text);
      }
      if (!sawInput) {
        // Preserve empty logical input lines inside multiline commands (e.g.
        // `printf '%s' 'left\n\nright'`) once command input has started, while
        // ignoring leading multi-line prompt rows and the output row itself.
        if (semanticLines.isNotEmpty && row < outputRow && !line.isWrapped) {
          semanticLines.add('');
        }
        continue;
      }
      final rowText = buf.toString();
      if (line.isWrapped && semanticLines.isNotEmpty) {
        semanticLines[semanticLines.length - 1] += rowText;
      } else {
        semanticLines.add(rowText);
      }
    }
    final semanticCommand = semanticLines.join('\n').trimRight();
    if (semanticCommand.trim().isNotEmpty) {
      return semanticCommand;
    }

    // 2. Fallback: slice between commandAnchor and outputAnchor when anchors
    // are attached even if cells weren't semantically tagged.
    final cmdAnchor = tracked.commandAnchor;
    if (cmdAnchor != null && cmdAnchor.attached && commandRow != null) {
      final startCol = math.max(0, cmdAnchor.x);
      final outCol = math.max(0, tracked.outputAnchor.x);
      if (commandRow == outputRow && outCol > startCol) {
        final line = buffer.lines[commandRow];
        final slice = line
            .getText(startCol, math.min(outCol, line.length))
            .trimRight();
        if (slice.trim().isNotEmpty) return slice;
      } else if (commandRow < outputRow) {
        final parts = <String>[];
        for (var row = commandRow; row < outputRow; row++) {
          final line = buffer.lines[row];
          final text = row == commandRow
              ? line.getText(startCol, line.length)
              : terminalRowText(line);
          if (row > commandRow && line.isWrapped && parts.isNotEmpty) {
            parts[parts.length - 1] += text;
          } else {
            parts.add(text);
          }
        }
        final joined = parts
            .map((line) => line.trimRight())
            .join('\n')
            .trimRight();
        if (joined.trim().isNotEmpty) return joined;
      }
    }
    return '';
  }

  ({int startRow, int startCol, int endRowInclusive, int? endColExclusive})
  _resolveOutputBounds(
    Buffer buffer,
    _TrackedCommandBlock tracked, {
    required int outputRow,
    required int? rawEndRow,
    required _TrackedCommandBlock? nextBlock,
    required int lineCount,
  }) {
    final maxRow = math.max(0, lineCount - 1);
    final startRow = outputRow.clamp(0, maxRow);
    final startCol = math.max(0, tracked.outputAnchor.x);

    if (rawEndRow != null && tracked.endAnchor != null) {
      final endCol = tracked.endAnchor!.x;
      if (rawEndRow > startRow && endCol == 0) {
        return (
          startRow: startRow,
          startCol: startCol,
          endRowInclusive: rawEndRow - 1,
          endColExclusive: null,
        );
      }
      return (
        startRow: startRow,
        startCol: startCol,
        endRowInclusive: math.max(startRow, rawEndRow),
        endColExclusive: endCol >= 0 ? endCol : null,
      );
    }

    if (nextBlock != null) {
      final nextBoundary =
          _attachedRow(nextBlock.promptAnchor, lineCount) ??
          _attachedRow(nextBlock.commandAnchor, lineCount) ??
          nextBlock.outputAnchor.y;
      final endRow = math.max(startRow, math.min(nextBoundary - 1, maxRow));
      return (
        startRow: startRow,
        startCol: startCol,
        endRowInclusive: endRow,
        endColExclusive: null,
      );
    }

    final cursorRow = buffer.absoluteCursorY.clamp(startRow, maxRow);
    return (
      startRow: startRow,
      startCol: startCol,
      endRowInclusive: cursorRow,
      endColExclusive: null,
    );
  }

  String _extractOutputText(
    Buffer buffer, {
    required int startRow,
    required int startCol,
    required int endRowInclusive,
    required int? endColExclusive,
  }) {
    final lineCount = buffer.lines.length;
    if (lineCount == 0 || startRow > endRowInclusive) return '';
    final clampedEnd = math.min(endRowInclusive, lineCount - 1);
    // A single output line can wrap across the whole scrollback. Appending
    // to a string would copy its entire prefix once per row.
    final lines = <StringBuffer>[];
    for (var row = startRow; row <= clampedEnd; row++) {
      final line = buffer.lines[row];
      var text = terminalRowText(line);
      if (row == startRow && startCol > 0) {
        final colEnd = row == clampedEnd && endColExclusive != null
            ? math.min(endColExclusive, line.length)
            : line.length;
        text = startCol < colEnd
            ? line.getText(startCol, colEnd).trimRight()
            : '';
      } else if (row == clampedEnd && endColExclusive != null) {
        text = endColExclusive > 0
            ? line
                  .getText(0, math.min(endColExclusive, line.length))
                  .trimRight()
            : '';
      }
      if (row > startRow && line.isWrapped && lines.isNotEmpty) {
        lines.last.write(text);
      } else {
        lines.add(StringBuffer(text));
      }
    }
    while (lines.isNotEmpty && lines.last.toString().trim().isEmpty) {
      lines.removeLast();
    }
    return lines.join('\n');
  }

  /// Clears retained anchors.
  void reset({bool keepTerminalReference = true}) {
    for (final block in _blocks) {
      block.disposeAnchors();
    }
    _blocks.clear();
    _clearPending();
    _lastWorkingDirectory = null;
    _generation++;
    if (!keepTerminalReference) _terminal = null;
  }

  void _clearPending() {
    _pendingPromptAnchor?.dispose();
    _pendingCommandAnchor?.dispose();
    _pendingPromptAnchor = null;
    _pendingCommandAnchor = null;
    _pendingExplicitCommand = null;
    _pendingExplicitCommandTruncated = false;
    _pendingHasContinuationPrompt = false;
    _pendingBuffer = null;
  }

  void _pruneDetached() {
    _blocks.removeWhere((block) {
      if (block.outputAnchor.attached) {
        if (block.promptAnchor != null && !block.promptAnchor!.attached) {
          block.promptAnchor!.dispose();
          block.promptAnchor = null;
        }
        if (block.commandAnchor != null && !block.commandAnchor!.attached) {
          block.commandAnchor!.dispose();
          block.commandAnchor = null;
        }
        if (block.endAnchor != null && !block.endAnchor!.attached) {
          block.endAnchor!.dispose();
          block.endAnchor = null;
        }
        return false;
      }
      block.disposeAnchors();
      return true;
    });
  }

  int? _attachedRow(CellAnchor? anchor, int lineCount) {
    if (anchor == null || !anchor.attached || lineCount <= 0) return null;
    return anchor.y.clamp(0, lineCount - 1);
  }

  static String? _firstNonEmpty(String? a, String? b) {
    final trimmedA = a?.trim();
    if (trimmedA != null && trimmedA.isNotEmpty) return trimmedA;
    final trimmedB = b?.trim();
    if (trimmedB != null && trimmedB.isNotEmpty) return trimmedB;
    return null;
  }

  /// Attached mark rows in the active buffer exposed for focused tracker tests.
  @visibleForTesting
  List<int> get debugMarkRows {
    _pruneDetached();
    return _activeBlocks
        .map((block) => block.outputAnchor.y)
        .toList(growable: false);
  }
}
