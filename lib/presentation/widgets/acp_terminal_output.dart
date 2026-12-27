import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/acp_terminal_display.dart';
import 'acp_chat_typography.dart';
import 'acp_live_terminal_pane.dart';
import 'acp_tool_chrome.dart'
    show AcpCardLeading, AcpCardMetrics, AcpToolSurfaces;

/// Resolves the live display of a client-run terminal by its ACP id.
typedef AcpTerminalDisplayResolver =
    ValueListenable<AcpTerminalDisplay?> Function(String terminalId);

/// Supplies terminal output to tool calls that embed a terminal.
class AcpTerminalOutputScope extends InheritedWidget {
  /// Creates a terminal output scope.
  const AcpTerminalOutputScope({
    required this.resolver,
    required super.child,
    this.forSession,
    super.key,
  });

  /// Looks up a terminal's live display.
  final AcpTerminalDisplayResolver resolver;

  /// Looks up a resolver restricted to a particular child session.
  final AcpTerminalDisplayResolver Function(String)? forSession;

  /// Returns the nearest scope, if any.
  static AcpTerminalOutputScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AcpTerminalOutputScope>();

  @override
  bool updateShouldNotify(AcpTerminalOutputScope oldWidget) =>
      resolver != oldWidget.resolver || forSession != oldWidget.forSession;
}

final _terminalToken = RegExp(
  // CSI with its parameters and final byte, other escapes (OSC ... BEL/ST,
  // then charset and two-byte ones), line breaks, carriage return, backspace,
  // then plain text.
  '\x1B\\[([0-?]*)[ -/]*([@-~])'
  '|\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)|\x1B[ -/]*[0-Z\\\\-~]|\x1B'
  '|(\r\n|\n)|(\r)|(\x08)'
  '|([^\x1B\r\n\x08]+)',
);

/// Converts raw terminal output to plain text for display.
///
/// Replays what a terminal does with each line so the final state shows:
/// a carriage return moves to the start of the line and later text
/// overwrites it (progress bars redraw this way), backspace and horizontal
/// cursor moves shift where text lands, and erase-in-line clears. Other
/// escape sequences are dropped.
String acpPlainTerminalText(String raw) {
  final lines = <String>[];
  var line = <int>[];
  var cursor = 0;
  void write(int rune) {
    while (line.length < cursor) {
      line.add(0x20);
    }
    if (cursor < line.length) {
      line[cursor] = rune;
    } else {
      line.add(rune);
    }
    cursor++;
  }

  for (final token in _terminalToken.allMatches(raw)) {
    final finalByte = token.group(2);
    if (finalByte != null) {
      final count = int.tryParse(token.group(1)!.split(';').first) ?? 0;
      switch (finalByte) {
        case 'K':
          // Erase in line: 0 (default) to the end, 1 to the cursor, 2 all.
          switch (count) {
            case 0:
              if (cursor < line.length) line = line.sublist(0, cursor);
            case 1:
              for (var i = 0; i <= cursor && i < line.length; i++) {
                line[i] = 0x20;
              }
            case 2:
              line = <int>[];
          }
        case 'G':
          cursor = (count < 1 ? 1 : count) - 1;
        case 'C':
          cursor += count < 1 ? 1 : count;
        case 'D':
          cursor -= count < 1 ? 1 : count;
          if (cursor < 0) cursor = 0;
      }
    } else if (token.group(3) != null) {
      lines.add(String.fromCharCodes(line).trimRight());
      line = <int>[];
      cursor = 0;
    } else if (token.group(4) != null) {
      cursor = 0;
    } else if (token.group(5) != null) {
      if (cursor > 0) cursor--;
    } else if (token.group(6) case final text?) {
      text.runes.forEach(write);
    }
  }
  lines.add(String.fromCharCodes(line).trimRight());
  return lines.join('\n');
}

/// Shows a client-run terminal's command, live ANSI-colored output, and exit
/// status.
///
/// Renders an informational notice when the terminal is unknown to this client
/// (for example after reconnecting from an earlier app run).
class AcpTerminalOutputView extends StatefulWidget {
  /// Creates a terminal output view.
  const AcpTerminalOutputView({
    required this.display,
    this.embedded = false,
    this.onTapPath,
    super.key,
  });

  /// The live display to render.
  final ValueListenable<AcpTerminalDisplay?> display;

  /// Whether this view is embedded inside a tool card surface without an outer
  /// card border.
  final bool embedded;

  /// Optional callback when a detected remote file path in the output is
  /// tapped.
  final ValueChanged<String>? onTapPath;

  @override
  State<AcpTerminalOutputView> createState() => _AcpTerminalOutputViewState();
}

class _AcpTerminalOutputViewState extends State<AcpTerminalOutputView> {
  @override
  void initState() {
    super.initState();
    widget.display.addListener(_onDisplayChanged);
  }

  @override
  void didUpdateWidget(covariant AcpTerminalOutputView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.display != widget.display) {
      oldWidget.display.removeListener(_onDisplayChanged);
      widget.display.addListener(_onDisplayChanged);
    }
  }

  @override
  void dispose() {
    widget.display.removeListener(_onDisplayChanged);
    super.dispose();
  }

  void _onDisplayChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final display = widget.display.value;
    if (display == null) {
      // A terminal from before the app reconnected: say so instead of
      // expanding onto nothing.
      final notice = Padding(
        padding: widget.embedded
            ? const EdgeInsets.symmetric(
                horizontal: AcpCardMetrics.inset,
                vertical: 10,
              )
            : EdgeInsets.zero,
        child: Row(
          children: [
            AcpCardLeading(
              child: Icon(
                Icons.terminal_rounded,
                size: 14,
                color: surfaces.mutedText,
              ),
            ),
            const SizedBox(width: AcpCardMetrics.leadingGap),
            Expanded(
              child: Text(
                'Terminal output is no longer available',
                style: mono.copyWith(fontSize: 11.5, color: surfaces.mutedText),
              ),
            ),
          ],
        ),
      );
      return widget.embedded
          ? ColoredBox(color: surfaces.body, child: notice)
          : notice;
    }
    final running = !display.exited && !display.released;
    final exit = AcpTerminalExitBadge.resolve(
      running: running,
      exited: display.exited,
      exitCode: display.exited ? display.exitCode : null,
      signal: display.exited ? display.signal : null,
      released: display.released,
    );
    return Semantics(
      container: true,
      label:
          'Terminal output, ${exit?.label ?? (running ? 'running' : 'exited')}',
      child: AcpLiveTerminalPane(
        command: display.command,
        stdout: display.output,
        running: running,
        truncated: display.truncated,
        exitBadge: exit,
        embedded: widget.embedded,
        onTapPath: widget.onTapPath,
      ),
    );
  }
}
