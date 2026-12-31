import '../../domain/services/terminal_scrollback_text.dart'
    show trimTerminalLinePadding;

export '../../domain/services/terminal_scrollback_text.dart'
    show trimTerminalLinePadding;

/// Trims per-line terminal padding from copied or selected terminal text.
String trimTerminalSelectionText(String text) =>
    text.split('\n').map(trimTerminalLinePadding).join('\n');
