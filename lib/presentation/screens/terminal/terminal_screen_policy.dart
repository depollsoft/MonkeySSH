import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../../../data/database/database.dart';
import '../../../domain/models/agent_launch_preset.dart';
import '../../../domain/models/command_names.dart';
import '../../../domain/models/remote_multiplexer.dart';
import '../../../domain/models/terminal_program_status.dart';
import '../../../domain/models/tmux_state.dart';
import '../../../domain/services/local_notification_service.dart';
import '../../../domain/services/remote_file_service.dart';
import '../../../domain/services/shell_completion_service.dart';
import '../../../domain/services/ssh_service.dart';
import '../../models/app_platform_file.dart';
import '../../widgets/display_fold.dart';
import '../../widgets/monkey_terminal_view.dart';
import '../../widgets/system_bottom_inset.dart';
import '../../widgets/system_vertical_bar.dart';
import '../../widgets/terminal_selection_text.dart' as terminal_selection_text;

/// Minimum tmux handle touch target used by the collapsed window bar.
const double tmuxHandleMinTouchExtent = 44;

/// Returns a short, user-facing label for the terminal connection state.
String describeTerminalConnectionState(
  SshConnectionState state, {
  required bool isConnecting,
}) {
  if (isConnecting &&
      (state == SshConnectionState.disconnected ||
          state == SshConnectionState.connecting)) {
    return 'Connecting';
  }

  switch (state) {
    case SshConnectionState.connected:
      return 'Connected';
    case SshConnectionState.connecting:
      return 'Connecting';
    case SshConnectionState.authenticating:
      return 'Authenticating';
    case SshConnectionState.reconnecting:
      return 'Reconnecting';
    case SshConnectionState.error:
      return 'Connection error';
    case SshConnectionState.disconnected:
      return 'Disconnected';
  }
}

/// Formats the remote host and session identity shown in the terminal title.
String? formatTerminalConnectionIdentity({
  required String? username,
  required String? hostname,
  required int? port,
  required int? connectionId,
}) {
  final trimmedUsername = username?.trim();
  final trimmedHostname = hostname?.trim();
  final hasUsername = trimmedUsername != null && trimmedUsername.isNotEmpty;
  final hasHostname = trimmedHostname != null && trimmedHostname.isNotEmpty;
  final hostIdentity = hasHostname
      ? '${hasUsername ? '$trimmedUsername@' : ''}$trimmedHostname'
      : null;
  final hostWithPort = hostIdentity == null
      ? null
      : port == null || port == 22
      ? hostIdentity
      : '$hostIdentity:$port';
  final sessionLabel = connectionId == null ? null : 'session #$connectionId';

  if (hostWithPort == null) {
    return sessionLabel;
  }
  if (sessionLabel == null) {
    return hostWithPort;
  }
  return '$hostWithPort · $sessionLabel';
}

/// Formats the terminal title's subtitle: the [connectionIdentity], then the
/// remote program's [iconName] and [windowTitle].
///
/// OSC 0 sets the icon name and the window title to the same text, which
/// appears once.
String formatTerminalTitleSubtitle({
  required String? connectionIdentity,
  String? iconName,
  String? windowTitle,
}) {
  final segments = <String>[];
  for (final segment in [connectionIdentity, iconName, windowTitle]) {
    final text = segment?.trim();
    if (text == null || text.isEmpty || segments.contains(text)) continue;
    segments.add(text);
  }
  return segments.join(' · ');
}

/// Resolves the user-visible text for a mux window notification.
///
/// The title is the window the tap lands on (its navigator title, or the
/// server-forwarded [title] when the remote program supplied one), the
/// subtitle is the route to it (host, mux session, then window context
/// that the title does not already state), and the body says what
/// happened: the forwarded [body], or the window number that needs
/// attention for a bell or activity alert. The window number always lives
/// in the body so windows sharing a title stay distinguishable without
/// decorating the title.
({String title, String? subtitle, String body})
resolveTmuxAlertNotificationContent({
  required String tmuxSessionName,
  required TmuxWindow window,
  String? hostLabel,
  String? title,
  String? body,
}) {
  final windowTitle = _tmuxAlertNotificationLabel(window.displayTitle);
  final forwardedTitle = _tmuxAlertNotificationLabel(title ?? '');
  // Forwarded bodies keep their line breaks; only blank ones fall back.
  final forwardedBody = (body?.trim().isEmpty ?? true) ? '' : body!;
  final resolvedTitle = forwardedTitle.isNotEmpty
      ? forwardedTitle
      : windowTitle.isNotEmpty
      ? windowTitle
      : 'Window #${window.index}';
  final subtitle = buildNotificationSubtitle(<String?>[
    hostLabel,
    tmuxSessionName,
    windowTitle,
    window.secondaryTitle,
  ], title: resolvedTitle);
  // A bell while the program waits on the user says what for, as the push
  // for that request (whose notification slot it shares) does.
  final status = window.programStatus;
  final need = status?.state == TerminalProgramState.blocked
      ? status!.semanticsLabel
      : 'needs attention';
  final resolvedBody = forwardedBody.isNotEmpty
      ? forwardedBody
      : windowTitle.isNotEmpty
      ? 'Window #${window.index} $need'
      : '${need[0].toUpperCase()}${need.substring(1)}';
  return (title: resolvedTitle, subtitle: subtitle, body: resolvedBody);
}

final _whitespaceRunPattern = RegExp(r'\s+');
final _singleWhitespacePattern = RegExp(r'\s');
final _lineBreakPattern = RegExp(r'[\r\n]');
final _pathSeparatorPattern = RegExp(r'[/\\]');
final _windowsDrivePrefixPattern = RegExp(r'^[A-Za-z]:[\\/]');
final _optionalSlashWindowsDrivePrefixPattern = RegExp(r'^/?[A-Za-z]:[\\/]');

String _tmuxAlertNotificationLabel(String value) =>
    value.replaceAll(_whitespaceRunPattern, ' ').trim();

/// Resolves how much vertical space the tmux bar can safely expand into.
double resolveTmuxBarMaxContentHeight(
  double availableHeight, {
  double handleHeight = tmuxHandleMinTouchExtent,
  double reservedPadding = 8,
  double fallbackAvailableHeight = 0,
}) {
  const maxHeightFactor = 0.68;
  const maxHeightCap = 400.0;
  final minimumExpandableHeight = handleHeight + reservedPadding;
  final effectiveAvailableHeight = availableHeight > minimumExpandableHeight
      ? availableHeight
      : fallbackAvailableHeight;
  final rawHeight = max(
    0,
    effectiveAvailableHeight - handleHeight - reservedPadding,
  ).toDouble();
  return min(
    rawHeight,
    min(effectiveAvailableHeight * maxHeightFactor, maxHeightCap),
  );
}

const _tmuxDetectionRetrySchedule = <Duration>[
  Duration.zero,
  Duration(milliseconds: 150),
  Duration(milliseconds: 350),
  Duration(milliseconds: 700),
  Duration(milliseconds: 1400),
  Duration(milliseconds: 2800),
  Duration(milliseconds: 5600),
];

/// Resolves the retry schedule used for tmux detection after connect.
List<Duration> resolveTmuxDetectionRetrySchedule({bool skipDelay = false}) =>
    skipDelay ? const <Duration>[Duration.zero] : _tmuxDetectionRetrySchedule;

/// Returns whether tmux detection should keep the terminal's current tmux UI.
///
/// A clean inactive result can clear the bar, but transient detection failures
/// should not hide a bar whose attached client was already confirmed to belong
/// to this SSH connection. State that was only primed from host settings has no
/// confirmed client yet, so it must never survive a failed probe.
bool shouldPreserveMonkeyMuxChromeAfterAttachProbe({
  required RemoteMuxBackend backend,
  required bool serverReplacementPending,
  required bool nativeAgentActive,
  required bool attachEstablished,
  required int consecutiveFalseProbes,
}) =>
    backend == RemoteMuxBackend.monkeyMux &&
    (serverReplacementPending ||
        (nativeAgentActive &&
            attachEstablished &&
            consecutiveFalseProbes <= 3));

/// Returns whether a missing terminal view should be checked on another frame.
bool shouldRetryTerminalThemeWhenViewMounts({
  required bool nativeAgentActive,
  required bool routeIsCurrent,
  required int attempt,
}) => !nativeAgentActive && routeIsCurrent && attempt < 3;

/// Returns whether tmux detection should keep the terminal's current tmux UI.
bool shouldPreserveTerminalTmuxStateAfterDetectionFailure({
  required bool preserveExistingTmuxState,
  required bool hadConfirmedTmuxState,
  required bool confirmedTmuxActive,
  required bool hadDetectionFailure,
}) {
  if (preserveExistingTmuxState || confirmedTmuxActive) {
    return true;
  }
  return hadConfirmedTmuxState && hadDetectionFailure;
}

/// Returns whether detection should show the expected tmux UI before exec
/// probes complete.
///
/// Primed state is provisional: it must be confirmed by an ownership-scoped
/// probe on the very next attempt or it is cleared again.
bool shouldPrimeTerminalTmuxStateWhileDetecting({
  required String? candidateSessionName,
  required bool hasExistingVisibleTmuxState,
  required bool mayPreserveExistingTmuxState,
  required bool isReopeningExistingTerminal,
}) =>
    candidateSessionName != null &&
    !hasExistingVisibleTmuxState &&
    !mayPreserveExistingTmuxState &&
    isReopeningExistingTerminal;

/// Chooses the tmux session name to verify during detection.
///
/// Prefer explicit route/host configuration, but keep verifying the existing
/// visible tmux session when no configured session name is available.
String? resolveTmuxDetectionCandidateSessionName({
  String? preferredSessionName,
  String? existingSessionName,
}) {
  final preferred = preferredSessionName?.trim();
  if (preferred != null && preferred.isNotEmpty) {
    return preferred;
  }
  final existing = existingSessionName?.trim();
  if (existing != null && existing.isNotEmpty) {
    return existing;
  }
  return null;
}

/// Keeps an existing tmux session candidate scoped to the SSH connection that
/// created it.
String? resolveOwnedTmuxDetectionExistingSessionName({
  required int sessionConnectionId,
  required int? tmuxStateConnectionId,
  String? existingSessionName,
}) {
  if (tmuxStateConnectionId != sessionConnectionId) {
    return null;
  }
  return resolveTmuxDetectionCandidateSessionName(
    existingSessionName: existingSessionName,
  );
}

/// Returns whether a tmux bar widget update should keep its last window list.
///
/// Recovery updates re-run subscriptions and queries after transient failures,
/// but should not throw away the last good snapshot for the same tmux session.
bool shouldPreserveTmuxBarSnapshotOnUpdate({
  required bool sessionChanged,
  required bool backendChanged,
  required bool recoveryChanged,
}) => recoveryChanged && !sessionChanged && !backendChanged;

/// Resolves a stored remote multiplexer backend for startup.
///
/// Missing values intentionally use automatic MonkeyMux-first behavior unless a
/// legacy tmux host has custom tmux flags that MonkeyMux cannot honor.
RemoteMuxBackend resolveRemoteMuxStartupBackend(
  String? storedBackend, {
  String? tmuxExtraFlags,
}) => resolveRemoteMuxBackendForStartup(
  storedBackend: storedBackend,
  tmuxExtraFlags: tmuxExtraFlags,
);

/// A live connection as [resolveMuxSessionConnection] sees it.
typedef MuxSessionConnection = ({
  int connectionId,
  int hostId,
  RemoteMuxBackend? muxBackend,
  String? muxSessionName,
  bool hasTerminal,
});

/// Chooses the connection for a terminal route that names a MonkeyMux
/// session but no connection, such as a push notification tap.
///
/// A connection already attached to that session is reused. Reusing another
/// connection to the same host showed a different session's terminal, and
/// the named window was then ignored. A connection that has no terminal yet
/// is reused too: an earlier tap may have left it behind when this one
/// replaced its terminal, and opening its first terminal attaches it to the
/// named session. Otherwise the terminal opens a new connection, which
/// attaches to the named session. A route without a session keeps the usual
/// host-wide reuse.
({int? connectionId, bool forceNew}) resolveMuxSessionConnection({
  required int hostId,
  required String? sessionName,
  required Iterable<MuxSessionConnection> connections,
}) {
  final name = sessionName?.trim();
  if (name == null || name.isEmpty) {
    return (connectionId: null, forceNew: false);
  }
  int? unopened;
  for (final connection in connections) {
    if (connection.hostId != hostId) continue;
    if (connection.muxBackend == RemoteMuxBackend.monkeyMux &&
        connection.muxSessionName?.trim() == name) {
      return (connectionId: connection.connectionId, forceNew: false);
    }
    if (!connection.hasTerminal && connection.muxBackend == null) {
      unopened ??= connection.connectionId;
    }
  }
  if (unopened != null) return (connectionId: unopened, forceNew: false);
  return (connectionId: null, forceNew: true);
}

/// Resolves the working directory to use when creating a new tmux window.
String? resolveTmuxWindowWorkingDirectory({
  String? explicitWorkingDirectory,
  String? configuredWorkingDirectory,
  String? launchWorkingDirectory,
  String? currentPaneWorkingDirectory,
  String? observedWorkingDirectory,
}) => _firstNonEmptyWorkingDirectory([
  explicitWorkingDirectory,
  configuredWorkingDirectory,
  launchWorkingDirectory,
  currentPaneWorkingDirectory,
  observedWorkingDirectory,
]);

/// Resolves the stable host connection directory for a new native window.
///
/// Active-window context is intentionally absent: opening a native window is a
/// host-level action and must not inherit whichever MonkeyMux pane is selected.
String resolveNativeAcpNewWindowWorkingDirectory({
  String? connectionWorkingDirectory,
  String? launchWorkingDirectory,
  String? hostWorkingDirectory,
}) =>
    _firstNonEmptyWorkingDirectory([
      connectionWorkingDirectory,
      launchWorkingDirectory,
      hostWorkingDirectory,
    ]) ??
    '~';

/// Resolves the host-configured directory for the active multiplexer session.
String? resolveConfiguredMuxWorkingDirectory({
  required AgentLaunchPreset? agentPreset,
  required RemoteMuxBackend backend,
  required String sessionName,
  String? hostWorkingDirectory,
}) {
  final presetSessionName = agentPreset?.tmuxSessionName?.trim();
  final presetMatchesSession =
      agentPreset != null &&
      agentPreset.usesMuxSession &&
      agentPreset.effectiveRemoteMuxBackend == backend &&
      presetSessionName == sessionName;
  return _firstNonEmptyWorkingDirectory([
    if (presetMatchesSession) agentPreset.workingDirectory,
    hostWorkingDirectory,
  ]);
}

String? _firstNonEmptyWorkingDirectory(Iterable<String?> candidates) {
  for (final candidate in candidates) {
    final trimmed = candidate?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
  }
  return null;
}

/// Returns whether a tmux window action should reattach the visible terminal.
bool shouldReattachTmuxAfterWindowAction({
  required bool hasForegroundClient,
  required TerminalShellStatus? shellStatus,
}) {
  if (hasForegroundClient) {
    return false;
  }
  return shellStatus == TerminalShellStatus.prompt;
}

/// Whether a previously established MonkeyMux attach should be replaced
/// directly after its foreground client disappears.
bool shouldReopenLostMonkeyMuxAttach({
  required RemoteMuxBackend backend,
  required bool attachEstablished,
  required bool hasForegroundClient,
}) =>
    backend == RemoteMuxBackend.monkeyMux &&
    attachEstablished &&
    !hasForegroundClient;

/// Returns whether shell-command review warnings should be shown for text
/// inserted into the active terminal context.
///
/// These warnings are most useful when input is likely targeting a shell
/// prompt. When a full-screen app owns the alternate buffer, or shell
/// integration reports that a command is still running, the input is more
/// likely to be consumed by that program than by the shell itself.
bool shouldReviewTerminalCommandInsertion({
  required TerminalShellStatus? shellStatus,
  required bool isUsingAltBuffer,
}) {
  if (isUsingAltBuffer) {
    return false;
  }
  return shellStatus != TerminalShellStatus.runningCommand;
}

/// The text of a bracketed paste of printable text, or null for any other
/// input. The keyboard can commit the end of a word, such as an autocorrected
/// or quickly typed one, as a paste, which completion follows like typing.
String? unwrapBracketedPasteCompletionInput(String output) {
  const start = '\x1B[200~';
  const end = '\x1B[201~';
  if (!output.startsWith(start) ||
      !output.endsWith(end) ||
      output.length <= start.length + end.length) {
    return null;
  }
  final text = output.substring(start.length, output.length - end.length);
  for (var index = 0; index < text.length; index++) {
    final codeUnit = text.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      return null;
    }
  }
  return text;
}

/// Returns whether terminal input should start a shell completion refresh.
bool canTerminalOutputTriggerShellCompletion({
  required String output,
  required bool isUsingAltBuffer,
  required bool isTmuxActive,
  required bool showsNativeSelectionOverlay,
}) {
  if (output.isEmpty || showsNativeSelectionOverlay) {
    return false;
  }
  if (isUsingAltBuffer && !isTmuxActive) {
    return false;
  }
  if (output == '\x7F' || output == '\b') {
    return true;
  }
  if (output.length > 32) {
    return false;
  }
  for (var index = 0; index < output.length; index++) {
    final codeUnit = output.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      return false;
    }
  }
  return true;
}

/// Returns whether completions should use the current terminal as a shell prompt.
bool isShellCompletionPromptContext({
  required TerminalShellStatus? shellStatus,
  required bool isTmuxActive,
  required String? tmuxCurrentCommand,
}) {
  if (isTmuxActive) {
    final command = tmuxCurrentCommand?.trim();
    return command != null &&
        command.isNotEmpty &&
        isShellCommandBasename(command);
  }
  return shellStatus != TerminalShellStatus.runningCommand;
}

/// Resolves the compact row height for shell completion popup entries.
double resolveShellCompletionPopupRowHeight(double terminalFontSize) =>
    max(28, terminalFontSize * 1.75).toDouble();

double _nonNegativeDouble(double value) => value < 0 ? 0 : value;

/// Resolves shell completion popup bounds without covering the cursor line.
({double left, double top, double width, double maxHeight})
resolveShellCompletionPopupLayout({
  required Size overlaySize,
  required Rect anchor,
  required int suggestionCount,
  required double rowHeight,
  double horizontalMargin = 12,
  double verticalMargin = 8,
  double anchorGap = 4,
  double popupVerticalPadding = 6,
  double maxWidth = 340,
  int maxVisibleRows = 5,
}) {
  final availableWidth = _nonNegativeDouble(
    overlaySize.width - (horizontalMargin * 2),
  );
  final width = min(availableWidth, maxWidth);
  final maxLeft = max(
    horizontalMargin,
    overlaySize.width - width - horizontalMargin,
  );
  final left = anchor.left.clamp(horizontalMargin, maxLeft);

  final visibleCount = max(1, min(suggestionCount, maxVisibleRows));
  final desiredHeight = (visibleCount * rowHeight) + popupVerticalPadding;
  final availableAbove = _nonNegativeDouble(
    anchor.top - anchorGap - verticalMargin,
  );
  final availableBelow = _nonNegativeDouble(
    overlaySize.height - anchor.bottom - anchorGap - verticalMargin,
  );
  final placeAbove =
      availableAbove >= desiredHeight ||
      (availableBelow < desiredHeight && availableAbove > availableBelow);
  final availableHeight = placeAbove ? availableAbove : availableBelow;
  final maxHeight = min(desiredHeight, availableHeight);
  final top = placeAbove
      ? anchor.top - anchorGap - maxHeight
      : anchor.bottom + anchorGap;

  return (left: left, top: top, width: width, maxHeight: maxHeight);
}

/// Wraps the terminal layer so pointer downs outside the completion popup can
/// dismiss the popup while popup taps remain handled by the overlay above it.
Widget wrapShellCompletionDismissibleTerminal({
  required Widget child,
  required VoidCallback onDismiss,
}) => Listener(
  behavior: HitTestBehavior.translucent,
  onPointerDown: (_) => onDismiss(),
  child: child,
);

/// Returns whether a visible shell completion suggestion still matches the
/// current terminal command line closely enough to apply.
bool shouldAcceptShellCompletionSuggestion({
  required ShellCompletionInvocation originalInvocation,
  required ShellCompletionInvocation? currentInvocation,
  required ShellCompletionSuggestion suggestion,
}) {
  if (currentInvocation == null) {
    return true;
  }
  if (suggestion.kind == ShellCompletionSuggestionKind.history) {
    if (currentInvocation.workingDirectory !=
            originalInvocation.workingDirectory ||
        currentInvocation.shellCommand != originalInvocation.shellCommand) {
      return false;
    }
    if (suggestion.replacementStart != 0) {
      final originalPatternPrefix = normalizeShellHistoryCommandPattern(
        originalInvocation.commandLine.substring(
          0,
          originalInvocation.tokenStart,
        ),
      );
      final currentPatternPrefix = normalizeShellHistoryCommandPattern(
        currentInvocation.commandLine.substring(
          0,
          currentInvocation.tokenStart,
        ),
      );
      return currentInvocation.commandName == originalInvocation.commandName &&
          currentPatternPrefix == originalPatternPrefix &&
          shellCompletionReplacementLiteral(
            suggestion.replacement,
            windows: originalInvocation.windows,
          ).startsWith(currentInvocation.token);
    }
    if (currentInvocation.cursorOffset < suggestion.replacementStart) {
      return false;
    }
    final currentCommand = currentInvocation.commandLine.substring(
      0,
      currentInvocation.cursorOffset,
    );
    return suggestion.replacement.startsWith(currentCommand);
  }
  if (currentInvocation.mode != originalInvocation.mode ||
      currentInvocation.tokenStart != originalInvocation.tokenStart ||
      currentInvocation.workingDirectory !=
          originalInvocation.workingDirectory ||
      currentInvocation.shellCommand != originalInvocation.shellCommand ||
      currentInvocation.cursorOffset < suggestion.replacementStart ||
      originalInvocation.commandLine.length < originalInvocation.tokenStart ||
      currentInvocation.commandLine.length < currentInvocation.tokenStart) {
    return false;
  }

  final originalPrefix = originalInvocation.commandLine.substring(
    0,
    originalInvocation.tokenStart,
  );
  final currentPrefix = currentInvocation.commandLine.substring(
    0,
    currentInvocation.tokenStart,
  );
  if (currentPrefix != originalPrefix) {
    return false;
  }

  return shellCompletionReplacementLiteral(
    suggestion.replacement,
    windows: originalInvocation.windows,
  ).startsWith(currentInvocation.token);
}

/// Number of Backspaces that erase the text an accepted [suggestion]
/// replaces, or null when that range no longer exists.
///
/// Offsets are UTF-16 indexes, but the shell deletes one character per
/// Backspace, so the count is the Unicode scalars in the replaced text.
int? shellCompletionBackspaceCount({
  required ShellCompletionInvocation originalInvocation,
  required ShellCompletionInvocation? currentInvocation,
  required ShellCompletionSuggestion suggestion,
}) {
  var line = originalInvocation.commandLine;
  var start = suggestion.replacementStart;
  var end = originalInvocation.cursorOffset;
  if (currentInvocation != null &&
      suggestion.kind == ShellCompletionSuggestionKind.history) {
    line = currentInvocation.commandLine;
    start = start == 0 ? 0 : currentInvocation.tokenStart;
    end = currentInvocation.cursorOffset;
  } else if (currentInvocation != null &&
      currentInvocation.mode == originalInvocation.mode &&
      currentInvocation.tokenStart == originalInvocation.tokenStart) {
    line = currentInvocation.commandLine;
    end = currentInvocation.cursorOffset;
  }
  if (start < 0 || end < start || end > line.length) {
    return null;
  }
  return line.substring(start, end).runes.length;
}

/// Filters visible shell completion suggestions against the current command.
List<ShellCompletionSuggestion>
filterShellCompletionSuggestionsForCurrentInput({
  required ShellCompletionInvocation originalInvocation,
  required ShellCompletionInvocation? currentInvocation,
  required List<ShellCompletionSuggestion> suggestions,
}) {
  if (currentInvocation == null) {
    return const <ShellCompletionSuggestion>[];
  }

  return suggestions
      .where(
        (suggestion) => shouldAcceptShellCompletionSuggestion(
          originalInvocation: originalInvocation,
          currentInvocation: currentInvocation,
          suggestion: suggestion,
        ),
      )
      .toList(growable: false);
}

/// Resolves the safe-area insets the tmux bar should stay within.
EdgeInsets resolveTmuxBarSafeInsets(MediaQueryData mediaQuery) {
  final horizontalInsets = resolveTerminalRenderPadding(mediaQuery);
  return EdgeInsets.only(
    left: horizontalInsets.left,
    right: horizontalInsets.right,
    bottom: resolveSystemBottomInset(mediaQuery),
  );
}

/// Placement used for the inline tmux window controls.
enum TmuxBarPlacement {
  /// A bottom bar over reserved terminal padding on narrow layouts.
  bottomOverlay,

  /// A left side panel next to the terminal on wide layouts.
  sidebar,
}

/// Width of the collapsed large-screen tmux sidebar.
const double tmuxSidebarCollapsedWidth = 56;

/// Width of the expanded large-screen tmux sidebar.
const double tmuxSidebarExpandedWidth = 320;

/// Minimum terminal width to preserve before switching to a sidebar.
const double tmuxSidebarMinTerminalWidth = 520;

/// Chooses whether tmux controls should sit below or beside the terminal.
TmuxBarPlacement resolveTmuxBarPlacement(double availableWidth) {
  if (!availableWidth.isFinite) {
    return TmuxBarPlacement.bottomOverlay;
  }
  return availableWidth >=
          tmuxSidebarExpandedWidth + tmuxSidebarMinTerminalWidth
      ? TmuxBarPlacement.sidebar
      : TmuxBarPlacement.bottomOverlay;
}

/// A control the connection screen stands as a key outside its title bar,
/// in the system vertical bar or, propped up, in the row below the fold.
/// Listed in the order the keys are kept when they run short of room. The
/// menu takes the controls left out, so it stays while any key fits.
enum TerminalVerticalBarControl {
  /// Shows or hides the system keyboard. It sits just above the keyboard.
  keyboard,

  /// Opens the overflow menu, which also takes the controls the bar leaves
  /// out.
  menu,

  /// Leaves the screen; the edge swipe does too.
  back,

  /// Shows or hides the extra keys toolbar.
  extraKeys,

  /// Opens the file browser.
  files,

  /// Opens the window navigator while its bar is hidden.
  muxWindows,
}

/// Chooses the [available] controls the vertical bar, or the propped row,
/// has room for.
///
/// The bar holds [capacity] controls, fewer while the keyboard covers its
/// lower part or a Live Activity lengthens the status cluster above them.
/// When some are left out the menu stays, even with room for one key, since
/// it takes the rest.
Set<TerminalVerticalBarControl> resolveTerminalVerticalBarControls({
  required Set<TerminalVerticalBarControl> available,
  required int capacity,
}) {
  final ordered = TerminalVerticalBarControl.values.where(available.contains);
  if (capacity < 1) return const {};
  if (ordered.length <= capacity ||
      !available.contains(TerminalVerticalBarControl.menu)) {
    return ordered.take(capacity).toSet();
  }
  return {
    TerminalVerticalBarControl.menu,
    ...ordered
        .where((control) => control != TerminalVerticalBarControl.menu)
        .take(capacity - 1),
  };
}

/// How many of the [available] controls the vertical bar's [column] holds when
/// the page wants [reservedExtent] of it free for controls of its own, such as
/// a chat's scroll controls.
///
/// The controls listed last in [TerminalVerticalBarControl] move to the menu to
/// make that room. The keyboard, menu and Back keys do not: when the room
/// would cost one of those, as while the keyboard covers the bar's lower part,
/// nothing is held back and the page places its controls elsewhere.
int resolveTerminalVerticalBarCapacity({
  required Rect column,
  required Set<TerminalVerticalBarControl> available,
  double reservedExtent = 0,
}) {
  final capacity = verticalBarItemCapacity(column);
  if (reservedExtent <= 0) return capacity;
  final remaining =
      ((column.height - reservedExtent) /
              (verticalBarItemExtent + verticalBarItemGap))
          .floor();
  final kept = available.intersection(const {
    TerminalVerticalBarControl.keyboard,
    TerminalVerticalBarControl.menu,
    TerminalVerticalBarControl.back,
  }).length;
  return remaining < kept ? capacity : min(capacity, remaining);
}

/// How the connection screen splits across a fold, such as iPhone Duo's.
enum TerminalFoldLayout {
  /// No fold splits the screen, or there is nothing for a second page.
  none,

  /// Held like a book: the window navigator stays open on the left page and
  /// the terminal fills the right page, clear of the fold.
  book,

  /// Propped up like a laptop: the terminal fills the top page to read at a
  /// distance; the bottom page, where the hands rest, holds the screen's
  /// controls, then the window navigator or, without one, a keyboard deck,
  /// and the keyboard toolbar.
  propped,
}

/// Resolves the fold layout for the connection screen.
///
/// Propped up, every session splits: the bottom page is where the keyboard
/// goes. Held like a book, only a mux session has something for the second
/// page (its window navigator), so a plain shell keeps one page and spans
/// the fold rather than giving up half its columns.
TerminalFoldLayout resolveTerminalFoldLayout(
  DisplayFold? fold, {
  required bool showsMuxNavigator,
}) {
  if (fold == null) return TerminalFoldLayout.none;
  if (!fold.isVertical) return TerminalFoldLayout.propped;
  return showsMuxNavigator ? TerminalFoldLayout.book : TerminalFoldLayout.none;
}

/// Whether Back should leave the connection screen.
///
/// Native ACP focus replaces the terminal viewport but does not create a new
/// navigation level. An open find bar, Arrange mode, and expanded mux chrome
/// each consume a Back action first, in that order.
bool resolveTerminalScreenCanPop({
  required bool isTmuxBarExpanded,
  bool isTmuxBarArranging = false,
  bool isFindBarOpen = false,
}) => !isTmuxBarExpanded && !isTmuxBarArranging && !isFindBarOpen;

/// Whether the terminal shell should resize for the system keyboard.
///
/// Insets describe occupied geometry but can remain stale after the IME closes.
/// A native platform visibility report therefore wins for both terminal and
/// ACP inputs. Before that report arrives, require a live input owner rather
/// than treating native content itself as proof that a keyboard is open.
bool resolveTerminalSystemKeyboardVisible({
  required double bottomInset,
  required bool? platformKeyboardVisible,
  required bool terminalInputConnectionVisible,
  required bool nativeComposerInputOwner,
}) {
  if (bottomInset <= 0) return false;
  if (platformKeyboardVisible case final visible?) return visible;
  return terminalInputConnectionVisible || nativeComposerInputOwner;
}

/// Whether the keyboard button shows as open, so that a tap closes.
///
/// In a native conversation the button opens and closes the composer, so it
/// follows the composer's focus alone. A keyboard up for transcript search
/// does not belong to the composer, and a focused composer stays open after
/// Android's Back has closed the keyboard, or with a hardware keyboard.
bool resolveTerminalKeyboardButtonOpen({
  required bool nativeAgent,
  required bool systemKeyboardVisible,
  required bool nativeComposerFocused,
}) => nativeAgent ? nativeComposerFocused : systemKeyboardVisible;

/// Whether actions that read or mutate terminal viewport state belong in the
/// overflow menu for the current content mode.
bool resolveShowTerminalViewportMenuActions({
  required bool nativeAgentActive,
}) => !nativeAgentActive;

/// Resolves the connection screen's [Scaffold.backgroundColor].
///
/// When the system keyboard lifts the body, the [Scaffold]'s own [Material]
/// keeps painting all the way to the bottom of the screen behind the keyboard.
/// Matching it to the active canvas keeps a translucent keyboard showing the
/// terminal's background (including OSC 11 overrides and unlinked app themes)
/// or the native chat's canvas rather than the chrome surface color.
Color resolveTerminalScaffoldBackgroundColor({
  required bool showsNativeAgent,
  required Color terminalBackground,
  required Color scaffoldBackground,
}) => showsNativeAgent ? scaffoldBackground : terminalBackground;

/// Resolves the wide-layout sidebar width while the user drags it.
double resolveTmuxSidebarWidth({
  required bool isExpanded,
  required double dragOffset,
}) {
  const widthDelta = tmuxSidebarExpandedWidth - tmuxSidebarCollapsedWidth;
  final baseWidth = isExpanded
      ? tmuxSidebarExpandedWidth
      : tmuxSidebarCollapsedWidth;
  final clampedDragOffset = isExpanded
      ? dragOffset.clamp(-widthDelta, 0.0)
      : dragOffset.clamp(0.0, widthDelta);
  return (baseWidth + clampedDragOffset).clamp(
    tmuxSidebarCollapsedWidth,
    tmuxSidebarExpandedWidth,
  );
}

/// Resolves the tmux bar's vertical offset from the animated bottom padding.
double resolveTmuxBarRevealBottomOffset(
  double terminalBottomPadding, {
  double handleHeight = tmuxHandleMinTouchExtent,
}) => terminalBottomPadding - handleHeight;

/// Resolves the tmux bar's reveal opacity from the animated bottom padding.
double resolveTmuxBarRevealOpacity(
  double terminalBottomPadding, {
  double handleHeight = tmuxHandleMinTouchExtent,
}) {
  if (handleHeight <= 0) {
    return terminalBottomPadding > 0 ? 1 : 0;
  }

  return (terminalBottomPadding / handleHeight).clamp(0.0, 1.0);
}

/// Resolves the active tmux window title to show in the collapsed bar handle.
String? resolveTmuxBarActiveWindowTitle(Iterable<TmuxWindow>? windows) {
  final title = _activeTmuxWindowOrNull(windows)?.handleTitle.trim();
  if (title == null || title.isEmpty) {
    return null;
  }
  return title;
}

/// Resolves the supported foreground agent running in the active tmux window.
AgentLaunchTool? resolveTmuxBarActiveWindowTool(
  Iterable<TmuxWindow>? windows,
) => _activeTmuxWindowOrNull(windows)?.foregroundAgentTool;

TmuxWindow? _activeTmuxWindowOrNull(Iterable<TmuxWindow>? windows) =>
    windows == null ? null : activeTmuxWindow(windows);

/// Resolves bracketed paste mode state tracked for the active mux window.
bool? resolveTmuxBarActiveWindowBracketedPasteMode(
  Iterable<TmuxWindow>? windows,
) => _activeTmuxWindowOrNull(windows)?.terminalBracketedPasteMode;

/// Resolves whether the active mux window's program set kitty paste events
/// (DEC private mode 5522). Null when the server does not report it.
bool? resolveTmuxBarActiveWindowKittyPasteEventsMode(
  Iterable<TmuxWindow>? windows,
) => _activeTmuxWindowOrNull(windows)?.terminalKittyPasteEventsMode;

/// Whether a clipboard paste should become a kitty paste event (mode 5522)
/// rather than typed text.
///
/// A plain shell reads the mode from the terminal, which sees the program's
/// own `CSI ? 5522 h`. A MonkeyMux window trusts only the server's snapshot of
/// that window, so a paste right after a window switch never sends an event
/// to a program that did not ask for one. tmux does not carry the protocol.
bool shouldSendTerminalKittyPasteEvent({
  required bool isMuxActive,
  required RemoteMuxBackend muxBackend,
  required bool terminalKittyPasteEventsMode,
  required bool? activeWindowKittyPasteEventsMode,
}) {
  if (!isMuxActive) {
    return terminalKittyPasteEventsMode;
  }
  return muxBackend == RemoteMuxBackend.monkeyMux &&
      activeWindowKittyPasteEventsMode == true;
}

/// Resolves a stable identity for the active mux window.
String? resolveTmuxBarActiveWindowKey(Iterable<TmuxWindow>? windows) =>
    _activeTmuxWindowOrNull(windows)?.stableKey;

/// Whether attachment input still targets the same settled mux window.
bool terminalAttachmentPasteTargetsCurrentMuxWindow({
  required bool hasPendingWindowSelection,
  required String? pasteWindowKey,
  required String? currentWindowKey,
}) =>
    !hasPendingWindowSelection &&
    (pasteWindowKey == null ||
        currentWindowKey == null ||
        currentWindowKey == pasteWindowKey);

/// Applies active mux-window bracketed-paste state to the local terminal.
bool inheritTerminalBracketedPasteModeFromMuxWindow({
  required Terminal terminal,
  required bool? activeWindowBracketedPasteMode,
}) {
  if (activeWindowBracketedPasteMode == null ||
      terminal.bracketedPasteMode == activeWindowBracketedPasteMode) {
    return false;
  }
  terminal.setBracketedPasteMode(activeWindowBracketedPasteMode);
  return true;
}

/// Refreshes [terminal] from the active window in a fresh mux snapshot.
Future<
  ({
    bool bracketedPasteMode,
    bool bracketedPasteModeKnown,
    String? activeWindowKey,
    bool? kittyPasteEventsMode,
  })
>
refreshTerminalBracketedPasteModeFromMuxWindows({
  required Terminal terminal,
  required Future<Iterable<TmuxWindow>> Function() loadWindows,
}) async {
  final windows = await loadWindows();
  final activeWindowBracketedPasteMode =
      resolveTmuxBarActiveWindowBracketedPasteMode(windows);
  inheritTerminalBracketedPasteModeFromMuxWindow(
    terminal: terminal,
    activeWindowBracketedPasteMode: activeWindowBracketedPasteMode,
  );
  return (
    bracketedPasteMode: terminal.bracketedPasteMode,
    bracketedPasteModeKnown: activeWindowBracketedPasteMode != null,
    activeWindowKey: resolveTmuxBarActiveWindowKey(windows),
    kittyPasteEventsMode: resolveTmuxBarActiveWindowKittyPasteEventsMode(
      windows,
    ),
  );
}

/// Whether an attachment paste can bypass the ambiguous raw attach stream.
bool shouldInjectTerminalAttachmentViaMonkeyMuxControl({
  required bool bracketedPasteMode,
  required bool isMuxActive,
  required RemoteMuxBackend muxBackend,
  required bool hasSession,
  required bool hasSessionName,
  required bool supportsBracketedPasteControlInput,
}) =>
    bracketedPasteMode &&
    isMuxActive &&
    muxBackend == RemoteMuxBackend.monkeyMux &&
    hasSession &&
    hasSessionName &&
    supportsBracketedPasteControlInput;

/// Why attachment segment delivery stopped before all segments were sent.
enum TerminalAttachmentPasteStopReason {
  /// The terminal screen was disposed before delivery completed.
  unavailable,

  /// The active SSH connection or multiplexer context changed.
  contextChanged,

  /// A different multiplexer window became active.
  windowChanged,

  /// User or terminal input arrived between attachment segments.
  interveningInput,
}

/// Delivers pre-built attachment [segments] through control input or fallback.
///
/// This owns the async boundary around control injection so user input arriving
/// while a segment is in flight prevents subsequent attachments from being
/// appended after that input.
Future<
  ({int deliveredSegmentCount, TerminalAttachmentPasteStopReason? stopReason})
>
deliverTerminalAttachmentPasteSegments({
  required List<String> segments,
  required bool injectViaMonkeyMuxControl,
  required Future<bool> Function(String segment) injectInput,
  required void Function(String segment) writeTerminalOutput,
  required int initialInputGeneration,
  required int Function() currentInputGeneration,
  required void Function() recordDeliveredInput,
  required TerminalAttachmentPasteStopReason? Function() blockedReason,
  required Future<void> Function() waitBetweenSegments,
}) async {
  var expectedInputGeneration = initialInputGeneration;
  var deliveredSegmentCount = 0;
  for (var index = 0; index < segments.length; index++) {
    final reason = blockedReason();
    if (reason != null) {
      return (deliveredSegmentCount: deliveredSegmentCount, stopReason: reason);
    }
    if (currentInputGeneration() != expectedInputGeneration) {
      return (
        deliveredSegmentCount: deliveredSegmentCount,
        stopReason: TerminalAttachmentPasteStopReason.interveningInput,
      );
    }

    final injected =
        injectViaMonkeyMuxControl && await injectInput(segments[index]);
    if (!injected) {
      final fallbackReason = blockedReason();
      if (fallbackReason != null) {
        return (
          deliveredSegmentCount: deliveredSegmentCount,
          stopReason: fallbackReason,
        );
      }
      if (currentInputGeneration() != expectedInputGeneration) {
        return (
          deliveredSegmentCount: deliveredSegmentCount,
          stopReason: TerminalAttachmentPasteStopReason.interveningInput,
        );
      }
      writeTerminalOutput(segments[index]);
    }

    final hadInterveningInput =
        currentInputGeneration() != expectedInputGeneration;
    recordDeliveredInput();
    expectedInputGeneration = currentInputGeneration();
    deliveredSegmentCount++;
    if (hadInterveningInput && index < segments.length - 1) {
      return (
        deliveredSegmentCount: deliveredSegmentCount,
        stopReason: TerminalAttachmentPasteStopReason.interveningInput,
      );
    }
    if (index < segments.length - 1) {
      await waitBetweenSegments();
    }
  }
  return (deliveredSegmentCount: deliveredSegmentCount, stopReason: null);
}

/// Pastes [text] using an explicitly resolved bracketed-paste mode.
void pasteTerminalTextWithBracketedPasteMode({
  required Terminal terminal,
  required String text,
  required bool bracketedPasteMode,
}) {
  final previousBracketedPasteMode = terminal.bracketedPasteMode;
  terminal.setBracketedPasteMode(bracketedPasteMode);
  try {
    terminal.paste(text);
  } finally {
    terminal.setBracketedPasteMode(previousBracketedPasteMode);
  }
}

/// Whether paste-mode settling should request another mux snapshot.
bool shouldRetryTerminalPasteModeSettle({
  required bool refreshAttempted,
  required bool refreshSucceeded,
  required bool hasActiveWindow,
  required bool modeReliable,
  required bool targetsCurrentWindow,
}) {
  if (refreshAttempted) {
    return refreshSucceeded && (!hasActiveWindow || !targetsCurrentWindow);
  }
  return !modeReliable || !targetsCurrentWindow;
}

/// Formats a detected remote multiplexer version for terminal metadata.
String? formatRemoteMuxVersionLabel(RemoteMuxBackend backend, String? version) {
  final trimmedVersion = version?.trim();
  if (trimmedVersion == null || trimmedVersion.isEmpty) {
    return null;
  }
  final backendLabel = backend.label;
  if (trimmedVersion.toLowerCase().startsWith(
    '${backendLabel.toLowerCase()} ',
  )) {
    return trimmedVersion;
  }
  return '$backendLabel $trimmedVersion';
}

/// Terminal mode signature for the active tmux window.
///
/// Used to detect when local terminal state must be updated after a window
/// metadata update that doesn't change the active window itself (for example a
/// foreground app toggling mouse or bracketed-paste mode). Returns `null` when
/// there is no active window so an appearing/disappearing active window is also
/// treated as a change.
({bool? reportsMouseWheel, bool? mouseReportSgr, bool? bracketedPasteMode})?
activeTmuxWindowTerminalModeSignature(Iterable<TmuxWindow>? windows) {
  final activeWindow = _activeTmuxWindowOrNull(windows);
  if (activeWindow == null) {
    return null;
  }
  return (
    reportsMouseWheel: activeWindow.terminalReportsMouseWheel,
    mouseReportSgr: activeWindow.terminalMouseReportSgr,
    bracketedPasteMode: activeWindow.terminalBracketedPasteMode,
  );
}

/// Resolves the tmux windows the bar should display, including any local
/// optimistic selection while the tmux snapshot is still catching up.
List<TmuxWindow>? resolveTmuxBarDisplayedWindows(
  Iterable<TmuxWindow>? windows, {
  int? pendingSelectedWindowIndex,
  String? pendingSelectedWindowKey,
}) {
  final windowList = windows?.toList(growable: false);
  if (windowList == null ||
      (pendingSelectedWindowKey == null &&
          pendingSelectedWindowIndex == null)) {
    return windowList;
  }
  bool matchesPending(TmuxWindow window) => pendingSelectedWindowKey != null
      ? window.stableKey == pendingSelectedWindowKey
      : window.index == pendingSelectedWindowIndex;
  if (!windowList.any(matchesPending)) {
    return windowList;
  }

  var didChangeActiveWindow = false;
  final displayedWindows = <TmuxWindow>[];
  for (final window in windowList) {
    final shouldBeActive = matchesPending(window);
    if (window.isActive != shouldBeActive) {
      didChangeActiveWindow = true;
      displayedWindows.add(window.copyWith(isActive: shouldBeActive));
      continue;
    }
    displayedWindows.add(window);
  }
  return didChangeActiveWindow ? displayedWindows : windowList;
}

/// Resolves whether the tmux bar should keep or clear its optimistic selection
/// after tmux reports a new window list.
int? resolveTmuxBarPendingSelectedWindowIndex(
  Iterable<TmuxWindow>? windows, {
  int? pendingSelectedWindowIndex,
}) {
  if (pendingSelectedWindowIndex == null || windows == null) {
    return pendingSelectedWindowIndex;
  }
  final windowList = windows.toList(growable: false);
  if (!windowList.any((window) => window.index == pendingSelectedWindowIndex)) {
    return null;
  }
  if (activeTmuxWindow(windowList)?.index == pendingSelectedWindowIndex) {
    return null;
  }
  return pendingSelectedWindowIndex;
}

/// Resolves whether the tmux bar should keep or clear its key-based optimistic
/// selection after the multiplexer reports a new window list.
String? resolveTmuxBarPendingSelectedWindowKey(
  Iterable<TmuxWindow>? windows, {
  String? pendingSelectedWindowKey,
}) {
  if (pendingSelectedWindowKey == null || windows == null) {
    return pendingSelectedWindowKey;
  }
  final windowList = windows.toList(growable: false);
  if (!windowList.any(
    (window) => window.stableKey == pendingSelectedWindowKey,
  )) {
    return null;
  }
  if (activeTmuxWindow(windowList)?.stableKey == pendingSelectedWindowKey) {
    return null;
  }
  return pendingSelectedWindowKey;
}

/// Resolves the compact label shown in the tmux bar handle.
///
/// The active window's title leads, since it tells windows apart; the
/// session name is the same for every window, so it trails and is what an
/// ellipsis cuts first.
String resolveTmuxBarHandleLabel(
  String tmuxSessionName, {
  String? activeWindowTitle,
}) {
  final sessionName = tmuxSessionName.trim();
  final title = activeWindowTitle?.trim();
  if (title == null || title.isEmpty || title == sessionName) {
    return sessionName;
  }
  if (sessionName.isEmpty) {
    return title;
  }
  return '$title · $sessionName';
}

final _oscEscapeSequencePattern = RegExp(
  '\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)',
  dotAll: true,
);

final _csiEscapeSequencePattern = RegExp('\x1B\\[[0-?]*[ -/]*[@-~]');

final _singleCharEscapeSequencePattern = RegExp('\x1B[@-_]');

/// Removes terminal escape sequences from a prompt snapshot.
String stripTerminalPromptEscapeSequences(String text) => text
    .replaceAll(_oscEscapeSequencePattern, '')
    .replaceAll(_csiEscapeSequencePattern, '')
    .replaceAll(_singleCharEscapeSequencePattern, '');

/// Whether a MonkeyMux terminal mouse/focus control report should be dropped
/// before it reaches the remote shell.
///
/// The app synthesizes mouse-wheel reports for touch scroll and focus reports
/// when overlays open/close. Sending those escape bytes to a bare shell would
/// type garbage, but suppressing them for a foreground app that actually
/// enabled the matching mode (a mouse-reporting TUI, or a coding agent) breaks
/// touch scroll and focus re-arming.
///
/// The foreground command name alone is not reliable: opening the SFTP browser
/// probes the MonkeyMux pane context, which can report the login shell (e.g.
/// `zsh`) that a coding agent runs under and overwrite the tracked command.
/// Gate on the live input-mode state (and the active-window agent tool) so a
/// report is only suppressed for a genuine bare shell.
bool shouldSuppressMonkeyMuxControlReport({
  required bool isMonkeyMux,
  required bool isMouseReport,
  required bool isFocusReport,
  required bool mouseReportingActive,
  required bool focusReportingActive,
  required bool isAgentToolActive,
  String? currentCommand,
}) {
  if (!isMonkeyMux) {
    return false;
  }
  if (!isMouseReport && !isFocusReport) {
    return false;
  }
  if (isMouseReport && mouseReportingActive) {
    return false;
  }
  if (isFocusReport && focusReportingActive) {
    return false;
  }
  if (isAgentToolActive) {
    return false;
  }
  final command = currentCommand?.trim();
  if (command != null && agentLaunchToolForCommandName(command) != null) {
    return false;
  }
  return isShellCommandBasename(command);
}

final _terminalSensitivePromptPattern = RegExp(
  r'\b(?:password|passphrase|pin|otp|one[- ]time(?:\s+password)?|verification(?:\s+code)?|authentication(?:\s+code)?|auth(?:\s+code)?|security(?:\s+code)?)\b[^\r\n]{0,160}[:：]\s*$',
  caseSensitive: false,
);

final _terminalPasswordPolicyPromptPattern = RegExp(
  r'\b(?:password|passphrase)\s+(?:requirements?|policy|rules?|hint|incorrect|invalid|failed|failure|reset|changed|updated)\b',
  caseSensitive: false,
);

/// Returns whether the visible terminal text appears to be requesting a secret.
///
/// Pass `stripEscapeSequences: false` for text read from buffer cells, which
/// cannot contain escape sequences.
bool terminalTextLooksLikeSensitiveInputPrompt(
  String? textBeforeCursor, {
  bool stripEscapeSequences = true,
}) {
  if (textBeforeCursor == null) {
    return false;
  }

  final sanitizedText = stripEscapeSequences
      ? stripTerminalPromptEscapeSequences(textBeforeCursor)
      : textBeforeCursor;
  if (sanitizedText.trimRight().isEmpty) {
    return false;
  }

  final lastLine = sanitizedText.split(_lineBreakPattern).last.trimRight();
  if (lastLine.isEmpty || lastLine.length > 220) {
    return false;
  }

  final normalizedLine = lastLine.replaceAll(_whitespaceRunPattern, ' ').trim();
  if (_terminalPasswordPolicyPromptPattern.hasMatch(normalizedLine)) {
    return false;
  }

  return _terminalSensitivePromptPattern.hasMatch(normalizedLine);
}

/// The characters programs echo in place of a typed secret.
const _maskCodePoints = {0x2A, 0x2022, 0x25CF}; // * • ●

/// Cheap gate before [terminalSensitivePromptTextBeforeCursor]: the prompt
/// pattern needs a trailing `:`/`：`, so the wrapped-prefix walk and the
/// regexes are skipped when the cursor row's last visible character, apart from
/// echoed mask characters, is something else. Returns true when the row is blank before the cursor (the
/// colon may sit on an earlier wrapped row) or the cursor is inside a wide cell.
bool terminalCursorMayFollowSensitivePrompt(Terminal terminal) {
  final buffer = terminal.buffer;
  final row = buffer.absoluteCursorY;
  if (row < 0 || row >= buffer.height) {
    return false;
  }
  final line = buffer.lines[row];
  final cursorX = buffer.cursorX.clamp(0, buffer.viewWidth);
  for (var column = cursorX - 1; column >= 0; column--) {
    final codePoint = line.getCodePoint(column);
    if (codePoint == 0 ||
        _isWhitespaceCodePoint(codePoint) ||
        _maskCodePoints.contains(codePoint)) {
      continue;
    }
    if (line.getWidth(column) == 2 && column + 1 == cursorX) {
      return true;
    }
    return codePoint == 0x3A || codePoint == 0xFF1A;
  }
  return true;
}

/// Mirrors the whitespace set `String.trim` removes, without a String per cell.
bool _isWhitespaceCodePoint(int codePoint) =>
    (codePoint >= 0x09 && codePoint <= 0x0D) ||
    codePoint == 0x20 ||
    codePoint == 0x85 ||
    codePoint == 0xA0 ||
    codePoint == 0x1680 ||
    (codePoint >= 0x2000 && codePoint <= 0x200A) ||
    codePoint == 0x2028 ||
    codePoint == 0x2029 ||
    codePoint == 0x202F ||
    codePoint == 0x205F ||
    codePoint == 0x3000 ||
    codePoint == 0xFEFF;

/// Reads a wrapped cursor prefix without the mask characters echoed after it,
/// returning null when its trimmed text is too long.
String? terminalSensitivePromptTextBeforeCursor(Terminal terminal) {
  final buffer = terminal.buffer;
  var row = buffer.absoluteCursorY;
  if (row < 0 || row >= buffer.height) {
    return null;
  }
  var column = buffer.cursorX.clamp(0, buffer.viewWidth);
  final characters = <int>[];
  var length = 0;
  var masks = 0;
  while (true) {
    final line = buffer.lines[row];
    while (column > 0) {
      column--;
      if (column > 0 && line.getWidth(column - 1) == 2) {
        column--;
      } else if (line.getWidth(column) == 2 && column + 1 < buffer.viewWidth) {
        // The cursor is inside this cell, before its text offset advances.
        continue;
      }
      final codePoint = line.getCodePoint(column);
      final character = codePoint == 0 ? 0x20 : codePoint;
      if (characters.isEmpty && _maskCodePoints.contains(character)) {
        // This runs on every update, so output of nothing but masks must not
        // make it read the whole scrollback.
        if (++masks > 1000) {
          return null;
        }
        continue;
      }
      if (characters.isEmpty && _isWhitespaceCodePoint(character)) {
        continue;
      }
      length += character > 0xffff ? 2 : 1;
      if (length > 220) {
        return null;
      }
      characters.add(character);
    }
    if (row == 0 || !line.isWrapped) {
      return String.fromCharCodes(characters.reversed);
    }
    row--;
    column = buffer.viewWidth;
  }
}

/// Builds a text snapshot of [line] along with per-column string offsets.
({String text, List<int> columnOffsets}) buildTerminalLineSnapshot(
  BufferLine line,
  int viewWidth, {
  required bool preserveTrailingPadding,
  int preserveOffset = 0,
}) {
  final builder = StringBuffer();
  final columnOffsets = List<int>.filled(viewWidth + 1, 0);
  var col = 0;

  while (col < viewWidth) {
    final startOffset = builder.length;
    columnOffsets[col] = startOffset;
    final codePoint = line.getCodePoint(col);
    final width = line.getWidth(col);

    if (codePoint == 0) {
      builder.writeCharCode(0x20);
      columnOffsets[col + 1] = builder.length;
      col++;
      continue;
    }

    builder.write(line.getGrapheme(col));
    final step = (width <= 0 ? 1 : width).clamp(1, viewWidth - col);
    for (var i = col + 1; i < col + step; i++) {
      columnOffsets[i] = startOffset;
    }
    columnOffsets[col + step] = builder.length;
    col += step;
  }

  final rawText = builder.toString();
  final resolvedLength = resolveTerminalLineSnapshotTextLength(
    text: rawText,
    preserveOffset: preserveOffset,
    preserveTrailingPadding: preserveTrailingPadding,
  );
  if (resolvedLength == rawText.length) {
    return (text: rawText, columnOffsets: columnOffsets);
  }
  return (
    text: rawText.substring(0, resolvedLength),
    columnOffsets: [
      for (final offset in columnOffsets)
        if (offset > resolvedLength) resolvedLength else offset,
    ],
  );
}

/// Resolves the wrapped line text appearing before [terminal]'s cursor.
///
/// Used by [TerminalTextInputHandler] to distinguish a stray leading swipe
/// space from the separator needed between existing terminal text and the next
/// swiped word.
String? terminalTextBeforeCursor(Terminal terminal) {
  final buffer = terminal.buffer;
  final row = buffer.absoluteCursorY;
  if (row < 0 || row >= buffer.height) {
    return null;
  }

  var startRow = row;
  while (startRow > 0 && buffer.lines[startRow].isWrapped) {
    startRow--;
  }

  var endRow = row;
  while (endRow + 1 < buffer.height && buffer.lines[endRow + 1].isWrapped) {
    endRow++;
  }

  final builder = StringBuffer();
  final cursorColumn = buffer.cursorX.clamp(0, buffer.viewWidth);
  var cursorOffset = 0;
  for (var lineIndex = startRow; lineIndex <= endRow; lineIndex++) {
    final lineSnapshot = buildTerminalLineSnapshot(
      buffer.lines[lineIndex],
      buffer.viewWidth,
      preserveTrailingPadding: lineIndex < endRow,
      preserveOffset: lineIndex == row ? cursorColumn : 0,
    );
    if (lineIndex == row) {
      cursorOffset = builder.length + lineSnapshot.columnOffsets[cursorColumn];
    }
    builder.write(lineSnapshot.text);
  }

  return builder.toString().substring(0, cursorOffset);
}

const _minTerminalFontSize = 8.0;

const _maxTerminalFontSize = 32.0;

const _terminalFollowOutputTolerance = 1.0;

const _terminalPathTouchHorizontalPadding = 10.0;

const _terminalPathTouchVerticalPadding = 8.0;

const _maxTerminalFilePathVerificationCandidates = 12;

const _terminalFilePathVerificationExtensions = <String>[
  'properties',
  'gradle',
  'sqlite',
  'jpeg',
  'plist',
  'swift',
  'tar',
  'yaml',
  'dart',
  'html',
  'json',
  'lock',
  'scss',
  'toml',
  'tsx',
  'webp',
  'bash',
  'conf',
  'cpp',
  'css',
  'csv',
  'gif',
  'ini',
  'jpg',
  'log',
  'png',
  'sql',
  'svg',
  'txt',
  'xml',
  'yml',
  'zsh',
  'cc',
  'db',
  'go',
  'gz',
  'js',
  'kt',
  'md',
  'mm',
  'py',
  'rb',
  'rs',
  'sh',
  'ts',
  'c',
  'h',
  'm',
];

final _terminalFilePathVerificationExtensionSet =
    _terminalFilePathVerificationExtensions.toSet();

final _terminalLinkPattern = RegExp(
  r'''(?:(?:https?:\/\/)|(?:file:\/\/)|(?:mailto:)|(?:tel:)|(?:www\.))[^\s<>"'\u2500-\u259f]+''',
  caseSensitive: false,
);

/// Matches what may be a file path.
///
/// A relative path is only tried at the start of a word. Trying it at every
/// character finds nothing more, since the rest of a word fails where the word
/// does, but takes quadratic time in a long word such as a hex dump or a token.
@visibleForTesting
final terminalFilePathPattern = RegExp(
  r'''(?:[A-Za-z]:[\\/](?:[^\s<>"'$#&|;]+)?|~(?:/[^\s<>"'$#&|;]+)?|/(?:[^\s<>"'$#&|;]+)|\.\.?/(?:[^\s<>"'$#&|;]+)|(?<![A-Za-z0-9_.-])[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+)''',
);

final _terminalFilePathLineSuffixPattern = RegExp(
  r'''(?:[A-Za-z]:[\\/](?:[^\s<>"'$#&|;]+)?|~(?:/[^\s<>"'$#&|;]+)?/?|/(?:[^\s<>"'$#&|;]+)?|\.\.?/(?:[^\s<>"'$#&|;]+)?|(?<![A-Za-z0-9_.-])[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+/?)$''',
);

// A wrapped `L360:430` range only follows an extension (`main.dartL360:430`);
// a bare `L12` belongs to the name (`/data/MODEL12`).
// Check for a complete L suffix before looking back for an extension.
// Otherwise every L in a long token scans back through the same letters.
final _terminalFilePathStackTraceSuffixPattern = RegExp(
  r'(?:(?=L\d+(?::\d+)?$)(?<=\.[A-Za-z0-9]+)L|:)\d+(?::\d+)?$',
);

final _terminalFilePathShellOperatorSuffixPattern = RegExp(
  r'(?:&&|\|\||[&;|])+$',
);

final _terminalWrappedCountSuffixPattern = RegExp(r'\)\d+$');

final _terminalStandalonePathMetadataPattern = RegExp(
  r'^(?:L\d+(?::\d+)?|:\d+(?::\d+)?)(?:\s|\(|$)',
);

/// A normalized path match and its original terminal-text range.
typedef TerminalPathMatch = ({
  String path,
  int start,
  int end,
  int hitTestEnd,
  int normalizedStart,
  int normalizedEnd,
});

/// Normalized detection text with mappings back to original character offsets.
typedef NormalizedTerminalPathSnapshot = ({
  String text,
  List<int> originalToNormalizedOffsets,
  List<int> normalizedToOriginalStarts,
  List<int> normalizedToOriginalEnds,
});

/// Padding around the terminal viewport.
///
/// Keep the terminal flush with the viewport edges so status lines from tools
/// like tmux can use the full available width and height.
const terminalViewportPadding = EdgeInsets.zero;

/// Clamps a terminal font size into the supported zoom range.
double clampTerminalFontSize(num size) {
  // `num.clamp` does not sanitize NaN consistently across Dart versions, so
  // guard non-finite inputs explicitly to avoid a NaN font size propagating
  // into the painter (which crashes layout/paint integer math).
  if (!size.isFinite) {
    return _minTerminalFontSize;
  }
  return size.clamp(_minTerminalFontSize, _maxTerminalFontSize).toDouble();
}

/// Scales a terminal font size while keeping it within the supported range.
double scaleTerminalFontSize(double baseSize, double scale) =>
    clampTerminalFontSize(baseSize * scale);

/// Applies an incremental pinch delta to the currently displayed font size.
double applyTerminalScaleDelta(
  double currentFontSize,
  double previousScale,
  double nextScale,
) {
  // Ignore degenerate gesture frames (e.g. coincident focal points producing a
  // zero or non-finite scale) so a bad frame can't drive the font size to NaN.
  if (!nextScale.isFinite || nextScale <= 0) {
    return clampTerminalFontSize(currentFontSize);
  }
  final safePreviousScale = (previousScale.isFinite && previousScale > 0)
      ? previousScale
      : 1.0;
  return scaleTerminalFontSize(currentFontSize, nextScale / safePreviousScale);
}

/// Resolves the currently displayed terminal font size.
double resolveTerminalFontSize({
  required double globalFontSize,
  double? sessionFontSize,
  double? pinchFontSize,
}) => pinchFontSize ?? sessionFontSize ?? globalFontSize;

/// Trims terminal cell padding from the end of a rendered line.
String trimTerminalLinePadding(String line) =>
    terminal_selection_text.trimTerminalLinePadding(line);

/// Trims per-line terminal padding from copied or overlaid terminal text.
String trimTerminalSelectionText(String text) =>
    terminal_selection_text.trimTerminalSelectionText(text);

/// Keeps the Pro upsell snackbar tucked just above the visible bottom chrome.
///
/// Flutter's floating [SnackBar] already anchors itself above the keyboard
/// inset and the bottom safe area (see `Scaffold`'s snack bar layout, which
/// uses `min(contentBottom, size.height - viewPadding.bottom)`). The only
/// bottom chrome the scaffold does not know about is the in-body keyboard
/// toolbar that sits inside the body `Column`, so the margin only needs to
/// clear that toolbar with a small visual gap.
double upgradeSnackBarBottomMargin({
  bool showKeyboardToolbar = false,
  double keyboardToolbarHeight = 84,
  double baseSpacing = 16,
}) => (showKeyboardToolbar ? keyboardToolbarHeight : 0) + baseSpacing;

/// Resolves a readable display name for a picked upload file.
String resolvePickedTerminalUploadFileName(PlatformFile file, {int index = 0}) {
  final name = file.name.trim();
  if (name.isNotEmpty) {
    return name;
  }
  final filePath = file.path;
  if (filePath != null && filePath.isNotEmpty) {
    return path.basename(filePath);
  }
  return 'selected-file-${index + 1}';
}

/// Resolves a readable stream for a picked upload file when available.
Stream<List<int>> resolvePickedTerminalUploadReadStream(PlatformFile file) =>
    file.readAsByteStream().cast<List<int>>();

/// Resolves the byte length of a picked upload file, or null when unknown.
Future<int?> resolvePickedTerminalUploadLength(PlatformFile file) async {
  try {
    final length = await file.length();
    return length != null && length > 0 ? length : null;
  } on Object {
    return null;
  }
}

/// Resolves the picker request used for terminal uploads.
({
  String dialogTitle,
  FileType pickerType,
  String itemLabelSingular,
  String itemLabelPlural,
  bool allowMultiple,
  String failureContext,
})
resolveTerminalUploadPickerRequest({required bool media}) => (
  dialogTitle: media
      ? 'Select images or videos to upload'
      : 'Select files to upload',
  pickerType: media ? FileType.media : FileType.any,
  itemLabelSingular: media ? 'image or video' : 'file',
  itemLabelPlural: media ? 'images or videos' : 'files',
  allowMultiple: true,
  failureContext: media ? 'Media picker upload' : 'File picker upload',
);

/// Whether terminal media paste should use a native photo-library picker.
bool shouldUsePhotoLibraryPickerForTerminalMedia({
  required TargetPlatform platform,
  required bool isWeb,
}) =>
    !isWeb &&
    (platform == TargetPlatform.android || platform == TargetPlatform.iOS);

/// Returns an Android image picker implementation configured for Photo Picker.
ImagePickerAndroid enableAndroidPhotoPickerForTerminalMedia(
  ImagePickerPlatform imagePickerImplementation,
) {
  final androidImagePicker = imagePickerImplementation is ImagePickerAndroid
      ? imagePickerImplementation
      : ImagePickerAndroid();
  return androidImagePicker..useAndroidPhotoPicker = true;
}

/// Builds a file-picker upload file from native photo-library media.
Future<PlatformFile> platformFileFromPickedTerminalMedia(
  XFile file, {
  int index = 0,
}) async {
  final filePath = file.path;
  if (filePath.isEmpty) {
    throw FileSystemException('Unable to read selected media', file.name);
  }
  var name = file.name.trim().isNotEmpty
      ? file.name.trim()
      : path.basename(filePath);
  // Strip any directory prefix regardless of separator style: some platforms
  // return names with a temp-dir prefix using `/` (or `\` from web/Windows
  // sources), and `path.basename` only splits on the local platform's
  // separator, so split on both explicitly.
  name = name.split(_pathSeparatorPattern).last;
  return AppPlatformFile.fromXFile(
    file,
    name: name.isEmpty ? 'selected-media-${index + 1}' : name,
  );
}

/// Trims punctuation that terminals commonly render immediately after a link.
String trimTerminalLinkCandidate(String text) {
  var result = text;
  // One pass over the text; trailing closers are then dropped one at a time
  // while they outnumber their openers.
  final excess = _excessClosingBracketCounts(result);
  while (result.isNotEmpty) {
    final lastCharacter = result[result.length - 1];
    final closerIndex = _closingBrackets.indexOf(lastCharacter);
    if (closerIndex >= 0 && excess[closerIndex] > 0) {
      excess[closerIndex]--;
    } else if (!'.!,?:;'.contains(lastCharacter)) {
      break;
    }
    result = result.substring(0, result.length - 1);
  }
  return result;
}

const _openingBrackets = '([{';
const _closingBrackets = ')]}';

/// For each bracket pair, how many closers exceed openers in [value].
List<int> _excessClosingBracketCounts(String value) {
  final excess = List<int>.filled(_closingBrackets.length, 0);
  for (var index = 0; index < value.length; index++) {
    final character = value[index];
    final openerIndex = _openingBrackets.indexOf(character);
    if (openerIndex >= 0) {
      excess[openerIndex]--;
      continue;
    }
    final closerIndex = _closingBrackets.indexOf(character);
    if (closerIndex >= 0) {
      excess[closerIndex]++;
    }
  }
  return excess;
}

/// Normalizes terminal-rendered link text before URI parsing.
String normalizeTerminalLinkCandidate(String text) {
  final candidate = trimTerminalLinkCandidate(text.trim());
  if (candidate.toLowerCase().startsWith('www.')) {
    return 'https://$candidate';
  }
  return candidate;
}

/// Trims terminal-rendered file paths before SFTP navigation.
String trimTerminalFilePathCandidate(String text) {
  var candidate = trimTerminalLinkCandidate(text.trim());
  candidate = candidate.replaceFirst(
    _terminalFilePathStackTraceSuffixPattern,
    '',
  );
  candidate = candidate.replaceFirst(
    _terminalFilePathShellOperatorSuffixPattern,
    '',
  );
  candidate = _trimWrappedTerminalFilePathCountSuffix(candidate);
  candidate = trimTerminalLinkCandidate(candidate);
  if (_optionalSlashWindowsDrivePrefixPattern.hasMatch(candidate)) {
    return candidate.replaceAll(r'\', '/');
  }
  return candidate;
}

String _trimWrappedTerminalFilePathCountSuffix(String text) {
  final match = _terminalWrappedCountSuffixPattern.firstMatch(text);
  if (match == null) return text;

  final prefix = text.substring(0, match.start + 1);

  final openParenCount = '('.allMatches(prefix).length;
  final closeParenCount = ')'.allMatches(prefix).length;
  if (closeParenCount <= openParenCount) {
    return text;
  }

  final trimmedPrefix = trimTerminalLinkCandidate(prefix);
  if (trimmedPrefix == prefix) {
    return text;
  }

  if (isSupportedTerminalFilePath(trimmedPrefix)) {
    return trimmedPrefix;
  }

  return text;
}

/// Whether a character can safely appear before a supported terminal path.
bool isTerminalFilePathBoundary(String? character) =>
    character == null ||
    character.trim().isEmpty ||
    '([{"\'`=:,'.contains(character);

/// Whether a terminal path can be opened in the remote SFTP browser.
bool isSupportedTerminalFilePath(String path) {
  if (path.isEmpty || path == '.' || path == '..' || path.startsWith('//')) {
    return false;
  }
  return isExplicitTerminalFilePath(path) ||
      isRelativeTerminalFilePathCandidate(path);
}

/// Whether [path] ends with a filename carrying a recognized file extension.
bool _hasRecognizedTerminalFileExtension(String path) {
  final lastSlashIndex = path.lastIndexOf('/');
  final basename = lastSlashIndex >= 0
      ? path.substring(lastSlashIndex + 1)
      : path;
  final lastDotIndex = basename.lastIndexOf('.');
  if (lastDotIndex <= 0 || lastDotIndex >= basename.length - 1) {
    return false;
  }
  final extension = basename.substring(lastDotIndex + 1).toLowerCase();
  return _terminalFilePathVerificationExtensionSet.contains(extension);
}

/// Whether [rawMatch] is a root-level source location such as `/main.dart:42:7`
/// rather than a bare or dotted slash command such as `/v1.0` or `/skill:12`.
bool _isRootSourceFileLocationMatch({
  required String rawMatch,
  required String candidate,
}) {
  if (!_hasRecognizedTerminalFileExtension(candidate)) {
    return false;
  }
  final trimmedRaw = trimTerminalLinkCandidate(rawMatch.trim());
  return _terminalFilePathStackTraceSuffixPattern.hasMatch(trimmedRaw);
}

/// Whether [path] is a bare `/` or a single-segment leading-slash token such as
/// `/clear`, `/plan`, `/skill:doit`, or `/v1.0`.
///
/// Auto-detecting bare single-segment `/tokens` as file paths falsely linkifies
/// agent slash commands in both terminals and native chat windows. Multi-segment
/// absolute paths (`/tmp/output.log`, `/data/MODEL12`) and root directories
/// with a trailing slash (`/tmp/`) contain a second `/` and stay linkified.
bool _isBareOrSingleSegmentRootSlashPath(String path) {
  if (!path.startsWith('/') ||
      path.startsWith('//') ||
      _optionalSlashWindowsDrivePrefixPattern.hasMatch(path)) {
    return false;
  }
  return !path.substring(1).contains('/');
}

/// Whether a detected terminal path must be verified before becoming tappable.
bool requiresTerminalFilePathVerification(String path) {
  if (isRelativeTerminalFilePathCandidate(path)) {
    return true;
  }

  if (hasAmbiguousTerminalFilePathParsing(path)) {
    return true;
  }

  return _isBareOrSingleSegmentRootSlashPath(path);
}

/// Whether a detected terminal path should currently behave like a link.
bool shouldActivateTerminalFilePath(
  String path, {
  required bool hasVerifiedPath,
}) {
  if (requiresTerminalFilePathVerification(path)) {
    return hasVerifiedPath;
  }

  return isExplicitTerminalFilePath(path);
}

/// Whether a supported terminal path has multiple plausible parse boundaries.
bool hasAmbiguousTerminalFilePathParsing(String path) {
  final lastSlashIndex = path.lastIndexOf('/');
  final basename = lastSlashIndex >= 0
      ? path.substring(lastSlashIndex + 1)
      : path;
  final lowercaseBasename = basename.toLowerCase();
  if (!lowercaseBasename.contains('.')) {
    return false;
  }

  final lastDotIndex = lowercaseBasename.lastIndexOf('.');
  if (lastDotIndex > 0 && lastDotIndex < lowercaseBasename.length - 1) {
    final extension = lowercaseBasename.substring(lastDotIndex + 1);
    if (_terminalFilePathVerificationExtensionSet.contains(extension)) {
      final marker = '.$extension';
      if (lowercaseBasename.indexOf(marker) == lastDotIndex &&
          lowercaseBasename.lastIndexOf(marker) == lastDotIndex) {
        return false;
      }
    }
  }

  return resolveTerminalFilePathVerificationCandidates(path).length > 1;
}

bool _isTerminalFilePathVerificationSuffixCharacter(String character) {
  if (character.isEmpty) {
    return false;
  }

  final codeUnit = character.codeUnitAt(0);
  return (codeUnit >= 48 && codeUnit <= 57) ||
      (codeUnit >= 65 && codeUnit <= 90) ||
      (codeUnit >= 97 && codeUnit <= 122) ||
      codeUnit == 45 ||
      codeUnit == 95;
}

bool _startsWithKnownTerminalFilePathExtensionAndMore(String suffix) {
  if (!suffix.startsWith('.')) {
    return false;
  }

  final lowercaseSuffix = suffix.toLowerCase();
  for (final extension in _terminalFilePathVerificationExtensions) {
    final extensionMarker = '.$extension';
    if (lowercaseSuffix.startsWith(extensionMarker) &&
        suffix.length > extensionMarker.length) {
      return true;
    }
  }
  return false;
}

bool _hasExcessClosingTerminalFilePathBrackets(String value) =>
    _excessClosingBracketCounts(value).any((excess) => excess > 0);

/// Alternative terminal-path parses to check when a candidate looks ambiguous.
List<String> resolveTerminalFilePathVerificationCandidates(String path) {
  final candidates = <String>[];
  final seen = <String>{};
  final seedCandidates = <String>[];

  void addCandidate(String candidate) {
    if (candidates.length >= _maxTerminalFilePathVerificationCandidates) {
      return;
    }
    final normalizedCandidate = trimTerminalFilePathCandidate(candidate);
    if (normalizedCandidate.isEmpty ||
        !isSupportedTerminalFilePath(normalizedCandidate) ||
        !seen.add(normalizedCandidate)) {
      return;
    }
    candidates.add(normalizedCandidate);
  }

  void addSeedCandidate(String candidate) {
    final beforeCount = candidates.length;
    addCandidate(candidate);
    if (candidates.length > beforeCount) {
      seedCandidates.add(candidates.last);
    }
  }

  addSeedCandidate(path);

  var trailingBracketCandidate = trimTerminalFilePathCandidate(path);
  if (_hasExcessClosingTerminalFilePathBrackets(trailingBracketCandidate)) {
    while (trailingBracketCandidate.isNotEmpty &&
        ')]}'.contains(
          trailingBracketCandidate[trailingBracketCandidate.length - 1],
        )) {
      trailingBracketCandidate = trailingBracketCandidate.substring(
        0,
        trailingBracketCandidate.length - 1,
      );
      addSeedCandidate(trailingBracketCandidate);
    }
  }

  for (final seed in seedCandidates) {
    final lastSlashIndex = seed.lastIndexOf('/');
    final basename = lastSlashIndex >= 0
        ? seed.substring(lastSlashIndex + 1)
        : seed;
    final basenamePrefix = lastSlashIndex >= 0
        ? seed.substring(0, lastSlashIndex + 1)
        : '';
    final lowercaseBasename = basename.toLowerCase();
    for (final extension in _terminalFilePathVerificationExtensions) {
      final extensionMarker = '.$extension';
      var markerIndex = lowercaseBasename.indexOf(extensionMarker);
      while (markerIndex >= 0) {
        final candidateEnd = markerIndex + extensionMarker.length;
        if (candidateEnd < basename.length) {
          final remainder = basename.substring(candidateEnd);
          if (_isTerminalFilePathVerificationSuffixCharacter(
                basename[candidateEnd],
              ) ||
              _startsWithKnownTerminalFilePathExtensionAndMore(remainder)) {
            addCandidate(
              '$basenamePrefix${basename.substring(0, candidateEnd)}',
            );
          }
        }
        markerIndex = lowercaseBasename.indexOf(
          extensionMarker,
          markerIndex + 1,
        );
      }
    }
  }

  if (candidates.length > 2) {
    final primaryCandidate = candidates.first;
    final alternativeCandidates = candidates.sublist(1)
      ..sort((left, right) => right.length.compareTo(left.length));
    return [primaryCandidate, ...alternativeCandidates];
  }

  return candidates;
}

/// Whether [candidate] is worth probing for existence on the remote host.
///
/// More permissive than [isSupportedTerminalFilePath] so directory prefixes
/// of a detected path (e.g. `lib/foo` from `lib/foo/bar.dart`) can be probed:
/// because every candidate is confirmed with a remote `stat`, the stricter
/// "looks like a file" heuristics used during detection are unnecessary here.
bool _isProbableTerminalPathExistenceCandidate(String candidate) {
  if (candidate.isEmpty ||
      candidate == '~' ||
      candidate == '.' ||
      candidate == '..' ||
      candidate.startsWith('//')) {
    return false;
  }
  if (isExplicitTerminalFilePath(candidate)) {
    return true;
  }
  final segments = candidate.split('/');
  return segments.length >= 2 &&
      segments.every((segment) => segment.isNotEmpty);
}

/// Substrings of [path] to probe for existence, ordered longest first.
///
/// Combines the alternative parses from
/// [resolveTerminalFilePathVerificationCandidates] with directory-prefix
/// walk-backs of each (`a/b/c/d` -> `a/b/c` -> `a/b`), so the verifier can
/// linkify only the longest substring of the path that actually exists on the
/// remote host. Candidates are de-duplicated, restricted to probable paths,
/// and capped so a single path cannot trigger an unbounded number of remote
/// `stat` probes.
List<String> resolveTerminalFilePathExistenceCandidates(String path) {
  final ordered = <String>[];
  final seen = <String>{};

  void add(String candidate) {
    final normalized = trimTerminalFilePathCandidate(candidate);
    if (!_isProbableTerminalPathExistenceCandidate(normalized) ||
        !seen.add(normalized)) {
      return;
    }
    ordered.add(normalized);
  }

  for (final parse in resolveTerminalFilePathVerificationCandidates(path)) {
    add(parse);
    var prefix = parse;
    final root = sftpPathRoot(prefix);
    var slashIndex = prefix.lastIndexOf('/');
    while (slashIndex > 0) {
      if (root != null && slashIndex < root.length) {
        break;
      }
      prefix = prefix.substring(0, slashIndex);
      add(prefix);
      slashIndex = prefix.lastIndexOf('/');
    }
  }

  ordered.sort((left, right) => right.length.compareTo(left.length));
  if (ordered.length > _maxTerminalFilePathVerificationCandidates) {
    return ordered.sublist(0, _maxTerminalFilePathVerificationCandidates);
  }
  return ordered;
}

/// Candidate terminal cells to probe for a touch-friendly path hit test.
///
/// When [shownRows] is given, rows outside it are skipped, so a tap cannot
/// open a link the user cannot see.
List<CellOffset> resolveForgivingTerminalTapOffsets(
  CellOffset offset, {
  ({int first, int last})? shownRows,
}) {
  final offsets = <CellOffset>[];
  final seen = <String>{};

  void addOffset(int dx, int dy) {
    final candidate = CellOffset(offset.x + dx, offset.y + dy);
    if (shownRows != null &&
        (candidate.y < shownRows.first || candidate.y > shownRows.last)) {
      return;
    }
    final key = '${candidate.x}:${candidate.y}';
    if (seen.add(key)) {
      offsets.add(candidate);
    }
  }

  addOffset(0, 0);
  for (var dx = 1; dx <= 4; dx++) {
    addOffset(-dx, 0);
    addOffset(dx, 0);
  }
  for (final dy in const [-1, 1]) {
    addOffset(0, dy);
    for (var dx = 1; dx <= 2; dx++) {
      addOffset(-dx, dy);
      addOffset(dx, dy);
    }
  }

  return offsets;
}

/// Builds a terminal cell range for inline path underline painting.
TerminalTextUnderline? resolveTerminalPathInlineUnderline({
  required int row,
  required int startColumn,
  required int endColumn,
  required int rowCount,
  required int columnCount,
}) {
  if (row < 0 || row >= rowCount || columnCount <= 0) {
    return null;
  }

  final normalizedStart = startColumn.clamp(0, columnCount - 1);
  final normalizedEnd = endColumn.clamp(0, columnCount - 1);
  if (normalizedStart > normalizedEnd) {
    return null;
  }
  return (row: row, startColumn: normalizedStart, endColumn: normalizedEnd);
}

/// Builds a forgiving touch target around a terminal path segment.
Rect? resolveTerminalPathTouchTargetRect({
  required Offset lineTopLeft,
  required Offset lineEndOffset,
  required double lineHeight,
  required double viewportHeight,
  double horizontalPadding = _terminalPathTouchHorizontalPadding,
  double verticalPadding = _terminalPathTouchVerticalPadding,
}) {
  final width = lineEndOffset.dx - lineTopLeft.dx;
  if (width <= 0 || lineHeight <= 0 || viewportHeight <= 0) {
    return null;
  }

  final left = (lineTopLeft.dx - horizontalPadding).clamp(0.0, double.infinity);
  final top = (lineTopLeft.dy - verticalPadding).clamp(0.0, viewportHeight);
  final right = lineEndOffset.dx + horizontalPadding;
  final bottom = (lineTopLeft.dy + lineHeight + verticalPadding).clamp(
    top,
    viewportHeight,
  );
  return Rect.fromLTRB(left, top, right, bottom);
}

/// Resolves which visible terminal path touch target, if any, a tap landed on.
String? resolveTerminalPathTouchTargetTap(
  Offset localPosition,
  List<({String path, Rect touchRect})> targets,
) {
  for (final target in targets.reversed) {
    if (target.touchRect.contains(localPosition)) {
      return target.path;
    }
  }
  return null;
}

/// Whether a terminal path is anchored to `/`, `~`, or a Windows drive root.
bool isExplicitTerminalFilePath(String path) =>
    isSftpAbsolutePath(path) || path == '~' || path.startsWith('~/');

/// Whether a relative terminal path looks file-like enough to probe safely.
bool isRelativeTerminalFilePathCandidate(String path) {
  if (isExplicitTerminalFilePath(path) ||
      path.isEmpty ||
      path == '.' ||
      path == '..' ||
      path.startsWith('//') ||
      !path.contains('/')) {
    return false;
  }

  if (path.startsWith('./') || path.startsWith('../')) {
    return true;
  }

  final basename = path.split('/').last;
  return basename.contains('.');
}

bool _isTerminalFilePathBodyCharacter(String character) =>
    character.isNotEmpty &&
    !_isTerminalFilePathBodyStopCharacter(character) &&
    !_isTerminalPathContinuationDecorationCharacter(character);

/// Whitespace or one of `<>"'$#`; runs per column so it avoids a RegExp.
bool _isTerminalFilePathBodyStopCharacter(String character) {
  if (character.trim().isEmpty) {
    return true;
  }
  return switch (character.codeUnitAt(0)) {
    0x3C || 0x3E || 0x22 || 0x27 || 0x24 || 0x23 => true, // < > " ' $ #
    _ => false,
  };
}

bool _isTerminalPathContinuationDecorationCharacter(String character) {
  if (character.isEmpty) {
    return false;
  }
  if (character == ' ' || character == '\t' || character == '|') {
    return true;
  }
  // The Unicode "Box Drawing" (U+2500–U+257F) and "Block Elements"
  // (U+2580–U+259F) ranges cover the borders, separators, gutters, and
  // scrollbar glyphs that terminal UIs paint around their content. None of
  // these characters appear inside a file path, so treating them as decoration
  // lets a path span a rendered line break even when a tool draws chrome (such
  // as a right-edge scrollbar) between the fragments.
  final codeUnit = character.codeUnitAt(0);
  return codeUnit >= 0x2500 && codeUnit <= 0x259F;
}

String _trimTerminalPathContinuationPrefix(String text) {
  var index = 0;
  while (index < text.length &&
      _isTerminalPathContinuationDecorationCharacter(text[index])) {
    index++;
  }
  return text.substring(index);
}

String _trimTerminalPathContinuationSuffix(String text) {
  var end = text.length;
  while (end > 0 &&
      _isTerminalPathContinuationDecorationCharacter(text[end - 1])) {
    end--;
  }
  return text.substring(0, end);
}

/// Whether [character] is gutter/border chrome (a box-drawing, block-element,
/// or pipe glyph) rather than plain whitespace padding.
///
/// A real URL wrap across a hard rendered-line break leaves such chrome (a
/// scrollbar thumb or box border) between the fragments; a plain prose newline
/// or trailing space padding does not.
bool _isTerminalGutterDecorationCharacter(String character) =>
    character != ' ' &&
    character != '\t' &&
    _isTerminalPathContinuationDecorationCharacter(character);

bool _terminalTextRangeHasGutterDecoration(String text, int start, int end) {
  for (var index = start; index < end; index++) {
    if (_isTerminalGutterDecorationCharacter(text[index])) {
      return true;
    }
  }
  return false;
}

bool _startsFreshTerminalFilePathLine(String text) =>
    text == '~' ||
    text.startsWith('~/') ||
    _windowsDrivePrefixPattern.hasMatch(text) ||
    text.startsWith('/') ||
    text.startsWith('./') ||
    text.startsWith('../');

String? _leadingTerminalFilePathCandidate(String text) {
  final match = terminalFilePathPattern.matchAsPrefix(text);
  if (match == null) {
    return null;
  }

  final rawMatch = match.group(0)!;
  final candidate = trimTerminalFilePathCandidate(rawMatch);
  return isSupportedTerminalFilePath(candidate) &&
          (!_isBareOrSingleSegmentRootSlashPath(candidate) ||
              _isRootSourceFileLocationMatch(
                rawMatch: rawMatch,
                candidate: candidate,
              ))
      ? candidate
      : null;
}

final _terminalWordCharacterPattern = RegExp(r'[\p{L}\p{N}]', unicode: true);
final _terminalPromptSigilSuffixPattern = RegExp(r'[$%#>❯›»➜λ]$');

bool _hasMeaningfulTextBeforeTrailingTerminalPath(
  String text,
  int trailingPathStart,
) =>
    _trimTerminalPathContinuationPrefix(text.substring(0, trailingPathStart))
        .trim()
        .isNotEmpty;

/// Whether [text] before [trailingPathStart] contains prose/label words rather
/// than a shell/CLI prompt prefix such as `❯`, `user@host:~$`, or `claude ❯`.
bool _hasWordContextBeforeTrailingTerminalPath(
  String text,
  int trailingPathStart,
) {
  final prefix = _trimTerminalPathContinuationPrefix(
    text.substring(0, trailingPathStart),
  ).trim();
  if (prefix.isEmpty || _terminalPromptSigilSuffixPattern.hasMatch(prefix)) {
    return false;
  }
  return _terminalWordCharacterPattern.hasMatch(prefix);
}

bool _hasTerminalGutterDecorationBetweenLines({
  required String previousLineText,
  required String nextLineText,
}) {
  var previousEnd = previousLineText.length;
  while (previousEnd > 0 &&
      _isTerminalPathContinuationDecorationCharacter(
        previousLineText[previousEnd - 1],
      )) {
    if (_isTerminalGutterDecorationCharacter(
      previousLineText[previousEnd - 1],
    )) {
      return true;
    }
    previousEnd--;
  }
  var nextStart = 0;
  while (nextStart < nextLineText.length &&
      _isTerminalPathContinuationDecorationCharacter(nextLineText[nextStart])) {
    if (_isTerminalGutterDecorationCharacter(nextLineText[nextStart])) {
      return true;
    }
    nextStart++;
  }
  return false;
}

bool _endsWithTerminalPathContinuationBoundary(String path) =>
    path == '~' || path.endsWith('/');

bool _hasLeadingTerminalPathFragment(String text) =>
    text.isNotEmpty && _isTerminalFilePathBodyCharacter(text[0]);

bool _looksLikeTerminalPathContinuationAcrossRenderedLines({
  required String previousText,
  required String nextText,
  required bool hadGutterDecoration,
}) {
  final trimmedPreviousText = _trimTerminalPathContinuationSuffix(previousText);
  final trimmedNextText = trimTerminalLinePadding(nextText);
  if (trimmedPreviousText.isEmpty || trimmedNextText.isEmpty) {
    return false;
  }
  if (_terminalStandalonePathMetadataPattern.hasMatch(trimmedNextText)) {
    return false;
  }

  final lastWhitespace = trimmedPreviousText.lastIndexOf(
    _singleWhitespacePattern,
  );
  final trailingTokenStart = lastWhitespace + 1;
  var hasPathDelimiter = false;
  for (var i = trailingTokenStart; i < trimmedPreviousText.length; i++) {
    final codeUnit = trimmedPreviousText.codeUnitAt(i);
    if (codeUnit == 0x2f /* / */ ||
        codeUnit == 0x5c /* \ */ ||
        codeUnit == 0x7e /* ~ */ ) {
      hasPathDelimiter = true;
      break;
    }
  }
  if (!hasPathDelimiter) {
    return false;
  }

  final trailingToken = trailingTokenStart == 0
      ? trimmedPreviousText
      : trimmedPreviousText.substring(trailingTokenStart);
  final previousPathMatch = _terminalFilePathLineSuffixPattern.firstMatch(
    trailingToken,
  );
  if (previousPathMatch == null) {
    return false;
  }

  final previousPathStart = trailingTokenStart + previousPathMatch.start;
  final previousPath = trimTerminalFilePathCandidate(
    previousPathMatch.group(0)!,
  );
  final previousHasLeadingContext =
      _hasMeaningfulTextBeforeTrailingTerminalPath(
        trimmedPreviousText,
        previousPathStart,
      );
  final previousHasWordContext = _hasWordContextBeforeTrailingTerminalPath(
    trimmedPreviousText,
    previousPathStart,
  );
  final previousIsBareOrSingleSegmentRootSlash =
      _isBareOrSingleSegmentRootSlashPath(previousPath);
  if (previousIsBareOrSingleSegmentRootSlash) {
    final isUnlabeledGutterWrap =
        hadGutterDecoration &&
        !previousHasLeadingContext &&
        previousPath != '/' &&
        trimmedNextText.startsWith('/');
    if (!previousHasWordContext && !isUnlabeledGutterWrap) {
      return false;
    }
  }
  final previousEndsWithBoundary = _endsWithTerminalPathContinuationBoundary(
    previousPath,
  );
  final nextLeadingPath = _leadingTerminalFilePathCandidate(trimmedNextText);

  if (_startsFreshTerminalFilePathLine(trimmedNextText)) {
    if (previousPath.endsWith('/') && trimmedNextText.startsWith('/')) {
      return false;
    }
    if ((!hadGutterDecoration ||
            (previousIsBareOrSingleSegmentRootSlash &&
                !previousHasWordContext)) &&
        trimmedNextText.startsWith('/')) {
      final nextTokenMatch = terminalFilePathPattern.matchAsPrefix(
        trimmedNextText,
      );
      if (nextTokenMatch != null) {
        final nextToken = trimTerminalFilePathCandidate(
          _trimTerminalPathContinuationSuffix(nextTokenMatch.group(0)!),
        );
        if (_isBareOrSingleSegmentRootSlashPath(nextToken) &&
            !_hasRecognizedTerminalFileExtension(nextToken)) {
          return false;
        }
      }
    }
    return previousHasLeadingContext ||
        previousEndsWithBoundary ||
        (hadGutterDecoration && trimmedNextText.startsWith('/'));
  }

  if (nextLeadingPath != null && !isExplicitTerminalFilePath(nextLeadingPath)) {
    if (!previousHasLeadingContext &&
        !previousEndsWithBoundary &&
        !isExplicitTerminalFilePath(previousPath)) {
      return false;
    }
    return true;
  }

  return _hasLeadingTerminalPathFragment(trimmedNextText);
}

/// Whether adjacent rendered lines should be treated as one file-path or
/// wrapped-URL span.
bool isTerminalPathContinuationAcrossLines({
  required String previousLineText,
  required String nextLineText,
}) {
  final hadGutterDecoration = _hasTerminalGutterDecorationBetweenLines(
    previousLineText: previousLineText,
    nextLineText: nextLineText,
  );
  if (_endsInsideTerminalLinkToken(previousLineText)) {
    return _looksLikeTerminalLinkContinuationAcrossRenderedLines(
      previousText: previousLineText,
      nextText: nextLineText,
      hadGutterDecoration: hadGutterDecoration,
    );
  }
  return _looksLikeTerminalPathContinuationAcrossRenderedLines(
    previousText: previousLineText,
    nextText: _trimTerminalPathContinuationPrefix(nextLineText),
    hadGutterDecoration: hadGutterDecoration,
  );
}

/// Maximum number of logical lines joined into a single rendered-line path or
/// wrapped-URL continuation group. Applied symmetrically backward and forward
/// so every row in an anchored group resolves the exact same row range with
/// bounded work.
const maxTerminalPathContinuationLines = 128;

/// How much of a soft-wrapped line is read around a tapped link, or around the
/// cursor for the command typed there.
///
/// Such a line can fill the whole scrollback, for example minified JSON. This
/// is several times the longest input line a terminal driver accepts (4,096)
/// and longer than the links that programs print.
const _maxTerminalLineScanCharacters = 16 * 1024;

/// Rows of [viewWidth] columns to read for the command at the cursor.
int resolveTerminalCommandScanRows(int viewWidth) =>
    (_maxTerminalLineScanCharacters / viewWidth).ceil();

/// Rows of [viewWidth] columns to read on either side of a tapped link.
int resolveTerminalLineScanRows(int viewWidth) => max(
  maxTerminalPathContinuationLines,
  resolveTerminalCommandScanRows(viewWidth),
);

/// Resolves which rows to read for the paths or links between [firstRow] and
/// [lastRow]: those rows and at least [margin] more on either side.
///
/// The range moves in steps, so scrolling by a few rows finds what an earlier
/// call read still cached.
({int first, int last}) resolveTerminalScanRange({
  required int firstRow,
  required int lastRow,
  required int lineCount,
  int margin = maxTerminalPathContinuationLines,
}) {
  const step = 64;
  return (
    first: max(0, firstRow - margin) ~/ step * step,
    last: min(lineCount, ((lastRow + margin) ~/ step + 1) * step) - 1,
  );
}

String _joinTerminalPathContinuationLines(String previous, String next) =>
    '${_trimTerminalPathContinuationSuffix(previous)}'
    '${_trimTerminalPathContinuationPrefix(next)}';

bool _canBeTerminalPathContinuationNextLine(String nextLineText) {
  final trimmed = trimTerminalLinePadding(
    _trimTerminalPathContinuationPrefix(nextLineText),
  );
  return trimmed.isNotEmpty && _isTerminalFilePathBodyCharacter(trimmed[0]);
}

bool _isSingleTokenTerminalContinuationFragment(String lineText) {
  final core = _trimTerminalPathContinuationSuffix(
    _trimTerminalPathContinuationPrefix(lineText),
  );
  return core.isNotEmpty && !_singleWhitespacePattern.hasMatch(core);
}

/// Whether [text] shows, without what comes before it, if the next line goes on
/// with its last word.
bool _hasCompleteTerminalContinuationContext(String text) {
  final trimmed = _trimTerminalPathContinuationSuffix(text);
  final lastWhitespace = trimmed.lastIndexOf(_singleWhitespacePattern);
  return lastWhitespace > 0 &&
      _terminalWordCharacterPattern.hasMatch(
        trimmed.substring(0, lastWhitespace),
      );
}

/// A character that no path contains.
final _terminalFilePathEndPattern = RegExp(r'''[\s<>"'$#&|;]''');

/// Whether the first word of [text], after any border, ends within it.
bool _hasCompleteFirstTerminalWord(String text) =>
    _trimTerminalPathContinuationPrefix(text)
        .contains(_terminalFilePathEndPattern);

/// A soft-wrapped logical line of a [TerminalPathRowRangeScan], or the part of
/// it that the scan may read.
class _TerminalPathSoftLine {
  _TerminalPathSoftLine({
    required this.start,
    required this.end,
    required this.text,
    required this.startsBefore,
    required this.goesOnAfter,
  });

  final int start;
  final int end;
  final String text;

  /// Whether the line starts before row [start], where the scan can't read it.
  final bool startsBefore;

  /// Whether the line goes on after row [end], where the scan can't read it.
  final bool goesOnAfter;

  late final bool canBeContinuation = _canBeTerminalPathContinuationNextLine(
    text,
  );
  late final bool isSingleTokenFragment =
      _isSingleTokenTerminalContinuationFragment(text);

  /// Whether [text] shows if this line goes on with the last word of another.
  late final bool hasCompleteFirstWord =
      !goesOnAfter || _hasCompleteFirstTerminalWord(text);
}

/// How far down the lines continue one another from a first line.
///
/// Whether a line continues depends on the text of all lines above it in the
/// group. That text is kept once for each first line, and only while the group
/// may still grow.
class _TerminalPathLineGroup {
  _TerminalPathLineGroup(_TerminalPathSoftLine first)
    : end = first.end,
      text = first.text;

  /// The last row known to belong to the group.
  int end;

  /// The joined text through row [end], or null once the group is complete.
  String? text;
}

/// The rows of one wrapped file-path or URL group, and every row that was read
/// to find it.
///
/// `cutStart` and `cutEnd` say that the first or last word may be only a part
/// of a longer one, because the rest wasn't read.
typedef TerminalPathSnapshotRowRange = ({
  int startRow,
  int endRow,
  bool cutStart,
  bool cutEnd,
  int signatureStartRow,
  int signatureEndRow,
});

/// Resolves the contiguous row range of the wrapped file-path or URL group
/// containing [row], preserving accumulated logical-line context across
/// multi-row hard wraps.
///
/// The limits are those of [TerminalPathRowRangeScan].
TerminalPathSnapshotRowRange resolveTerminalPathSnapshotRowRange({
  required int lineCount,
  required int row,
  required bool Function(int lineIndex) isWrappedAt,
  required String Function(int lineIndex) lineTextAt,
  int firstRow = 0,
  int? firstContextRow,
  int? lastRow,
}) => TerminalPathRowRangeScan(
  lineCount: lineCount,
  isWrappedAt: isWrappedAt,
  lineTextAt: lineTextAt,
  firstRow: firstRow,
  firstContextRow: firstContextRow,
  lastRow: lastRow,
).resolve(row);

/// Resolves [resolveTerminalPathSnapshotRowRange] for many rows of a buffer
/// that does not change in between.
///
/// Rows of a list of paths each look back over the same lines, up to 128 of
/// them. The scan reads each line and compares each pair of lines once.
class TerminalPathRowRangeScan {
  /// Creates a scan over a buffer of [lineCount] rows.
  ///
  /// Of the line that holds a resolved row, only rows from [firstRow] are read,
  /// and of the lines before it only those from [firstContextRow]. Nothing is
  /// read after [lastRow].
  TerminalPathRowRangeScan({
    required this.lineCount,
    required this.isWrappedAt,
    required this.lineTextAt,
    this.firstRow = 0,
    int? firstContextRow,
    int? lastRow,
  }) : firstContextRow = min(firstRow, firstContextRow ?? firstRow),
       lastRow = min(lineCount - 1, lastRow ?? lineCount - 1);

  /// Number of rows in the buffer.
  final int lineCount;

  /// The first row to read of a line that holds a resolved row.
  final int firstRow;

  /// The first row to read of the lines before that one.
  final int firstContextRow;

  /// The last row to read.
  final int lastRow;

  /// Whether a row continues the row above it.
  final bool Function(int lineIndex) isWrappedAt;

  /// The text of one row.
  final String Function(int lineIndex) lineTextAt;

  /// The lines read so far, keyed by the first row that was read of each. One
  /// that starts before [firstRow] is here twice when it is also read as a line
  /// before another one.
  final _softLines = <int, _TerminalPathSoftLine>{};

  /// The groups that start at the lines seen so far, keyed by first row.
  final _groups = <int, _TerminalPathLineGroup>{};

  /// Whether [next] continues the group that starts at [first]. The lines in
  /// between must have been found to continue it.
  bool _continuesGroup(
    _TerminalPathSoftLine first,
    _TerminalPathSoftLine next,
  ) {
    final group = _groups[first.start] ??= _TerminalPathLineGroup(first);
    if (next.start <= group.end) {
      return true;
    }
    final text = group.text;
    if (text == null) {
      return false;
    }
    assert(next.start == group.end + 1, 'Lines must be checked in order');
    if (!isTerminalPathContinuationAcrossLines(
      previousLineText: text,
      nextLineText: next.text,
    )) {
      group.text = null;
      return false;
    }
    group
      ..text = _joinTerminalPathContinuationLines(text, next.text)
      ..end = next.end;
    return true;
  }

  /// The index in [window] of the first line of the last line's group.
  int _groupStartIndexIn(List<_TerminalPathSoftLine> window) {
    var groupStartIndex = 0;
    for (var i = 1; i < window.length; i++) {
      if (!_continuesGroup(window[groupStartIndex], window[i])) {
        groupStartIndex = i;
      }
    }
    return groupStartIndex;
  }

  /// Resolves the group containing [row], which must be a row that is read.
  ///
  /// When the limits hide where the group starts, the result is the line of
  /// [row] alone, with `cutStart`.
  TerminalPathSnapshotRowRange resolve(int row) {
    var signatureStartRow = row;
    var signatureEndRow = row;
    void recordInspectedRow(int lineIndex) {
      if (lineIndex < signatureStartRow) {
        signatureStartRow = lineIndex;
      }
      if (lineIndex > signatureEndRow) {
        signatureEndRow = lineIndex;
      }
    }

    _TerminalPathSoftLine softLineAt(int lineIndex, int limit) {
      var start = lineIndex;
      while (start > limit && isWrappedAt(start)) {
        start--;
      }
      final line = _softLines.putIfAbsent(start, () {
        var end = lineIndex;
        while (end < lastRow && isWrappedAt(end + 1)) {
          end++;
        }
        final String text;
        if (start == end) {
          text = lineTextAt(start);
        } else {
          final buffer = StringBuffer();
          for (var i = start; i <= end; i++) {
            buffer.write(lineTextAt(i));
          }
          text = buffer.toString();
        }
        return _TerminalPathSoftLine(
          start: start,
          end: end,
          text: text,
          startsBefore: start > 0 && isWrappedAt(start),
          goesOnAfter: end + 1 < lineCount && isWrappedAt(end + 1),
        );
      });
      recordInspectedRow(start);
      // The row after the line was read to see where the line ends.
      recordInspectedRow(min(line.end + 1, lineCount - 1));
      return line;
    }

    final currentLine = softLineAt(row, firstRow);
    // Candidate logical lines collected bottom-to-top from [currentLine] upward.
    // Walking back through directly-joining lines and single-token continuation
    // fragments first lets a single top-to-bottom pass locate the anchored group
    // in linear time without quadratic chain re-checks.
    final backwardLines = <_TerminalPathSoftLine>[currentLine];
    var startIsKnown =
        currentLine.start == 0 || currentLine.hasCompleteFirstWord;

    bool extendBackwardTo(int maxLines) {
      while (startIsKnown && backwardLines.last.start > 0) {
        final cursor = backwardLines.last;
        if (cursor.startsBefore) {
          startIsKnown = false;
          return false;
        }
        if (!cursor.canBeContinuation) {
          return false;
        }
        if (backwardLines.length >= maxLines) {
          return true;
        }
        if (cursor.start <= firstContextRow) {
          startIsKnown = false;
          return false;
        }

        final previous = softLineAt(cursor.start - 1, firstContextRow);
        if (_continuesGroup(previous, cursor) ||
            (previous.isSingleTokenFragment && previous.canBeContinuation) ||
            (previous.startsBefore &&
                !_hasCompleteTerminalContinuationContext(previous.text))) {
          backwardLines.add(previous);
          continue;
        }
        return false;
      }
      return false;
    }

    // The lines before [currentLine] may own its first word, and through that
    // word also decide whether the next line goes on with the last one.
    TerminalPathSnapshotRowRange currentLineWithUnreadStart() {
      var cutEnd = currentLine.end + 1 < lineCount;
      if (cutEnd && currentLine.end < lastRow) {
        final nextLine = softLineAt(currentLine.end + 1, firstContextRow);
        // A complete next line that cannot continue a word (for example
        // a blank row) settles the end even when the start was clipped.
        cutEnd =
            !nextLine.hasCompleteFirstWord ||
            (nextLine.canBeContinuation &&
                (!_hasCompleteTerminalContinuationContext(currentLine.text) ||
                    _continuesGroup(currentLine, nextLine)));
      }
      return (
        startRow: currentLine.start,
        endRow: currentLine.end,
        cutStart: true,
        cutEnd: cutEnd,
        signatureStartRow: signatureStartRow,
        signatureEndRow: signatureEndRow,
      );
    }

    final hitBackwardCap = extendBackwardTo(maxTerminalPathContinuationLines);
    if (!startIsKnown) {
      return currentLineWithUnreadStart();
    }

    var window = backwardLines.reversed.toList(growable: false);
    var groupStartIndex = _groupStartIndexIn(window);

    if (hitBackwardCap) {
      // Even if the initial 128-line window reset [groupStartIndex] onto a later
      // path-like fragment (for example `/seg/part` after slashless URL chunks),
      // an earlier anchor up to 128 lines before that reset point may still own
      // the chain. Extend backward to cover that anchor and re-evaluate so rows
      // past the original anchor's cap stay standalone instead of splitting off
      // an unanchored suffix.
      final extraLinesNeeded =
          maxTerminalPathContinuationLines - groupStartIndex;
      extendBackwardTo(backwardLines.length + extraLinesNeeded);
      if (!startIsKnown) {
        return currentLineWithUnreadStart();
      }
      if (backwardLines.length > window.length) {
        window = backwardLines.reversed.toList(growable: false);
        groupStartIndex = _groupStartIndexIn(window);
        if (window.length - groupStartIndex >
            maxTerminalPathContinuationLines) {
          return (
            startRow: currentLine.start,
            endRow: currentLine.end,
            cutStart: false,
            cutEnd: currentLine.goesOnAfter,
            signatureStartRow: signatureStartRow,
            signatureEndRow: signatureEndRow,
          );
        }
      }
    }

    final firstLine = window[groupStartIndex];

    var groupLineCount = window.length - groupStartIndex;
    var endRow = currentLine.end;
    var cutEnd = currentLine.goesOnAfter;
    while (!cutEnd &&
        groupLineCount < maxTerminalPathContinuationLines &&
        endRow + 1 < lineCount) {
      if (endRow == lastRow) {
        cutEnd = true;
        break;
      }
      final nextLine = softLineAt(endRow + 1, firstContextRow);
      if (!nextLine.hasCompleteFirstWord) {
        cutEnd = true;
        break;
      }
      if (!_continuesGroup(firstLine, nextLine)) {
        break;
      }
      endRow = nextLine.end;
      groupLineCount++;
      cutEnd = nextLine.goesOnAfter;
    }

    return (
      startRow: firstLine.start,
      endRow: endRow,
      cutStart: false,
      cutEnd: cutEnd,
      signatureStartRow: signatureStartRow,
      signatureEndRow: signatureEndRow,
    );
  }
}

/// Where each row of some terminal text starts in it, and each cell in its row.
///
/// `cutStart` and `cutEnd` say that the first or last word may be only a part
/// of a longer one.
typedef TerminalPathTapSnapshot = ({
  String text,
  int startRow,
  List<int> rowStarts,
  List<List<int>> columnOffsets,
  bool cutStart,
  bool cutEnd,
});

/// Joins rows [startRow] to [endRow] into the text to find paths or links in.
TerminalPathTapSnapshot buildTerminalPathTapSnapshot({
  required int startRow,
  required int endRow,
  required bool cutStart,
  required bool cutEnd,
  required bool Function(int lineIndex) isWrappedAt,
  required ({String text, List<int> columnOffsets}) Function(int lineIndex)
  lineSnapshotAt,
}) {
  final builder = StringBuffer();
  final rowStarts = <int>[];
  final columnOffsets = <List<int>>[];
  for (var lineIndex = startRow; lineIndex <= endRow; lineIndex++) {
    rowStarts.add(builder.length);
    final lineSnapshot = lineSnapshotAt(lineIndex);
    builder.write(lineSnapshot.text);
    columnOffsets.add(lineSnapshot.columnOffsets);
    if (lineIndex < endRow && !isWrappedAt(lineIndex + 1)) {
      builder.write('\n');
    }
  }
  return (
    text: builder.toString(),
    startRow: startRow,
    rowStarts: rowStarts,
    columnOffsets: columnOffsets,
    cutStart: cutStart,
    cutEnd: cutEnd,
  );
}

/// A first-in, first-out cache bounded by its number of entries and by the
/// total size of what they hold.
class TerminalScanCache<K, V> {
  /// Creates a cache of at most [maxEntries] entries and [maxSize] in total.
  TerminalScanCache({required this.maxEntries, required this.maxSize});

  /// The most entries kept.
  final int maxEntries;

  /// The largest total size kept, except that the newest entry always stays.
  final int maxSize;

  final _entries = <K, ({V value, int size})>{};
  var _totalSize = 0;

  /// How many entries are kept.
  int get length => _entries.length;

  /// The size of all entries kept.
  int get totalSize => _totalSize;

  /// The value kept for [key].
  V? operator [](K key) => _entries[key]?.value;

  /// Keeps [value], dropping the oldest entries that no longer fit.
  void add(K key, V value, {required int size}) {
    _remove(key);
    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries || _totalSize + size > maxSize)) {
      _remove(_entries.keys.first);
    }
    _entries[key] = (value: value, size: size);
    _totalSize += size;
  }

  void _remove(K key) => _totalSize -= _entries.remove(key)?.size ?? 0;

  /// Drops every entry.
  void clear() {
    _entries.clear();
    _totalSize = 0;
  }
}

/// Whether a terminal buffer row may contain path-like content.
///
/// Performs a quick scan of raw codepoints to filter rows that are unlikely
/// to contain file paths, avoiding the more expensive snapshot-building work.
/// Returns `true` if any column contains `/` (0x2F), `\` (0x5C), or `~` (0x7E),
/// which are necessary for detectable POSIX, Windows drive-letter,
/// home-relative, or relative paths.
///
/// Only intended as a fast pre-filter; rows that return `true` are not
/// guaranteed to actually contain a valid path.
bool terminalRowMayContainPath(BufferLine line, int viewWidth) {
  for (var col = 0; col < viewWidth; col++) {
    final cp = line.getCodePoint(col);
    if (cp == 0x2f /* / */ || cp == 0x5c /* \ */ || cp == 0x7e /* ~ */ ) {
      return true;
    }
  }
  return false;
}

/// Normalizes rendered line continuations while retaining original offsets.
NormalizedTerminalPathSnapshot normalizeTerminalFilePathDetectionText(
  String text, {
  bool Function({
    required String previousText,
    required String nextText,
    required bool hadGutterDecoration,
  })?
  continuationPredicate,
}) {
  bool isContinuation({
    required String previousText,
    required String nextText,
    required bool hadGutterDecoration,
  }) {
    if (continuationPredicate != null) {
      return continuationPredicate(
        previousText: previousText,
        nextText: nextText,
        hadGutterDecoration: hadGutterDecoration,
      );
    }
    return _looksLikeTerminalPathContinuationAcrossRenderedLines(
      previousText: previousText,
      nextText: nextText,
      hadGutterDecoration: hadGutterDecoration,
    );
  }

  final normalizedCharacters = <String>[];
  final originalToNormalizedOffsets = List<int>.filled(text.length + 1, 0);
  final normalizedToOriginalStarts = <int>[];
  final normalizedToOriginalEnds = <int>[];
  var index = 0;
  var lineStart = 0;
  var normalizedLineStart = 0;

  while (index < text.length) {
    final character = text[index];
    if (character == '\r' || character == '\n') {
      var lineBreakEnd = index + 1;
      if (character == '\r' &&
          lineBreakEnd < text.length &&
          text[lineBreakEnd] == '\n') {
        lineBreakEnd++;
      }

      var continuationEnd = lineBreakEnd;
      while (continuationEnd < text.length &&
          _isTerminalPathContinuationDecorationCharacter(
            text[continuationEnd],
          )) {
        continuationEnd++;
      }

      var nextLineEnd = continuationEnd;
      while (nextLineEnd < text.length &&
          text[nextLineEnd] != '\r' &&
          text[nextLineEnd] != '\n') {
        nextLineEnd++;
      }

      // Walk back over trailing decoration on the previous line (padding plus
      // any gutter or scrollbar glyph painted in its rightmost columns) so a
      // fragment that ends before the chrome can still join its continuation.
      var trailingGapStart = index;
      while (trailingGapStart > lineStart &&
          _isTerminalPathContinuationDecorationCharacter(
            text[trailingGapStart - 1],
          )) {
        trailingGapStart--;
      }

      final hadGutterDecoration =
          _terminalTextRangeHasGutterDecoration(
            text,
            trailingGapStart,
            index,
          ) ||
          _terminalTextRangeHasGutterDecoration(
            text,
            lineBreakEnd,
            continuationEnd,
          );

      final trailingGapLength = index - trailingGapStart;
      final previousNormalizedEnd =
          (normalizedCharacters.length - trailingGapLength).clamp(
            normalizedLineStart,
            normalizedCharacters.length,
          );
      final previousText = normalizedCharacters
          .sublist(normalizedLineStart, previousNormalizedEnd)
          .join();

      final isPathContinuation =
          continuationEnd < text.length &&
          isContinuation(
            previousText: previousText,
            nextText: text.substring(continuationEnd, nextLineEnd),
            hadGutterDecoration: hadGutterDecoration,
          );
      if (isPathContinuation) {
        // Drop the trailing gap characters already emitted for the previous
        // line so the joined path stays contiguous in the normalized text.
        if (trailingGapLength > 0) {
          normalizedCharacters.removeRange(
            normalizedCharacters.length - trailingGapLength,
            normalizedCharacters.length,
          );
          normalizedToOriginalStarts.removeRange(
            normalizedToOriginalStarts.length - trailingGapLength,
            normalizedToOriginalStarts.length,
          );
          normalizedToOriginalEnds.removeRange(
            normalizedToOriginalEnds.length - trailingGapLength,
            normalizedToOriginalEnds.length,
          );
        }
        for (
          var skippedIndex = trailingGapStart;
          skippedIndex < continuationEnd;
          skippedIndex++
        ) {
          originalToNormalizedOffsets[skippedIndex] =
              normalizedCharacters.length;
        }
        lineStart = lineBreakEnd;
        index = continuationEnd;
        continue;
      }

      final normalizedIndex = normalizedCharacters.length;
      for (var sourceIndex = index; sourceIndex < lineBreakEnd; sourceIndex++) {
        originalToNormalizedOffsets[sourceIndex] = normalizedIndex;
      }
      normalizedCharacters.add('\n');
      normalizedToOriginalStarts.add(index);
      normalizedToOriginalEnds.add(lineBreakEnd);
      lineStart = lineBreakEnd;
      normalizedLineStart = normalizedCharacters.length;
      index = lineBreakEnd;
      continue;
    }

    final normalizedIndex = normalizedCharacters.length;
    originalToNormalizedOffsets[index] = normalizedIndex;
    normalizedCharacters.add(character);
    normalizedToOriginalStarts.add(index);
    normalizedToOriginalEnds.add(index + 1);
    index++;
  }

  originalToNormalizedOffsets[text.length] = normalizedCharacters.length;
  return (
    text: normalizedCharacters.join(),
    originalToNormalizedOffsets: originalToNormalizedOffsets,
    normalizedToOriginalStarts: normalizedToOriginalStarts,
    normalizedToOriginalEnds: normalizedToOriginalEnds,
  );
}

/// Resolves which part of [text] holds only complete paths, or complete
/// [links], when its first or last word may be a part of a longer one.
///
/// Both can continue across a border and its padding, so a word behind a leading
/// border is not complete either, unless it starts like a link: a link never
/// continues in such a word, but it can hold another address further on.
({int start, int end}) _resolveCompleteTerminalTextRange(
  String text, {
  required bool cutStart,
  required bool cutEnd,
  bool links = false,
}) {
  bool isSeparator(int offset) => switch (text.codeUnitAt(offset)) {
    0x22 || 0x27 || 0x3C || 0x3E => true, // " ' < >
    0x23 || 0x24 || 0x26 || 0x3B || 0x7C => !links, // # $ & ; |
    >= 0x2500 && <= 0x259F => links,
    final codeUnit => _isWhitespaceCodePoint(codeUnit),
  };

  final length = text.length;
  var start = 0;
  if (cutStart) {
    while (start < length &&
        _isTerminalPathContinuationDecorationCharacter(text[start])) {
      start++;
    }
    // A link can hold a "|", so one right before the word proves nothing.
    final startsLink =
        links &&
        start > 0 &&
        isSeparator(start - 1) &&
        _terminalLinkPattern.matchAsPrefix(text, start) != null;
    while (!startsLink && start < length && !isSeparator(start)) {
      start++;
    }
  }
  var end = length;
  if (cutEnd) {
    while (end > start &&
        _isTerminalPathContinuationDecorationCharacter(text[end - 1])) {
      end--;
    }
    while (end > start && !isSeparator(end - 1)) {
      end--;
    }
  }
  return (start: start, end: end);
}

/// Detects path candidates with their original terminal-text ranges.
///
/// [cutStart] and [cutEnd] say that the first or last word may be only a part
/// of a longer one; paths in it are left out.
List<TerminalPathMatch> detectTerminalFilePathMatches(
  NormalizedTerminalPathSnapshot normalizedText, {
  bool cutStart = false,
  bool cutEnd = false,
}) {
  final detectedPaths = <TerminalPathMatch>[];
  final complete = _resolveCompleteTerminalTextRange(
    normalizedText.text,
    cutStart: cutStart,
    cutEnd: cutEnd,
  );

  for (final match in terminalFilePathPattern.allMatches(normalizedText.text)) {
    if (match.start < complete.start || match.end > complete.end) {
      continue;
    }
    final previousCharacter = match.start == 0
        ? null
        : normalizedText.text.substring(match.start - 1, match.start);
    if (!isTerminalFilePathBoundary(previousCharacter)) {
      continue;
    }

    final rawMatch = match.group(0)!;
    final candidate = trimTerminalFilePathCandidate(rawMatch);
    if (!isSupportedTerminalFilePath(candidate) ||
        (_isBareOrSingleSegmentRootSlashPath(candidate) &&
            !_isRootSourceFileLocationMatch(
              rawMatch: rawMatch,
              candidate: candidate,
            ))) {
      continue;
    }

    final visualEnd = match.start + candidate.length;
    final originalStart =
        normalizedText.normalizedToOriginalStarts[match.start];
    final originalEnd = normalizedText.normalizedToOriginalEnds[visualEnd - 1];
    final originalHitTestEnd =
        normalizedText.normalizedToOriginalEnds[match.end - 1];
    detectedPaths.add((
      path: candidate,
      start: originalStart,
      end: originalEnd,
      hitTestEnd: originalHitTestEnd,
      normalizedStart: match.start,
      normalizedEnd: visualEnd,
    ));
  }

  return detectedPaths;
}

/// Resolves the visible path-only segment for a specific rendered row.
({String text, int startColumn, int endColumn})?
resolveTerminalFilePathSegmentOnRow({
  required String rowText,
  required int rowStartOffset,
  required List<int> rowColumnOffsets,
  required List<int> originalToNormalizedOffsets,
  required int normalizedPathStart,
  required int normalizedPathEnd,
}) {
  if (rowText.isEmpty || rowColumnOffsets.length < 2) {
    return null;
  }

  int? startColumn;
  int? endColumn;
  for (var column = 0; column < rowColumnOffsets.length - 1; column++) {
    final textStart = rowColumnOffsets[column];
    if (textStart < 0 || textStart >= rowText.length) {
      if (startColumn != null) {
        break;
      }
      continue;
    }
    final textEnd = rowColumnOffsets[column + 1].clamp(
      textStart + 1,
      rowText.length,
    );
    final character = rowText.substring(textStart, textEnd);
    if (!_isTerminalFilePathBodyCharacter(character)) {
      if (startColumn != null) {
        break;
      }
      continue;
    }

    final normalizedOffset =
        originalToNormalizedOffsets[rowStartOffset + textStart];
    if (normalizedOffset < normalizedPathStart ||
        normalizedOffset >= normalizedPathEnd) {
      if (startColumn != null) {
        break;
      }
      continue;
    }
    startColumn ??= column;
    endColumn = column;
  }

  if (startColumn == null || endColumn == null) {
    return null;
  }

  final segmentStart = rowColumnOffsets[startColumn];
  final segmentEnd = rowColumnOffsets[endColumn + 1].clamp(
    segmentStart + 1,
    rowText.length,
  );
  return (
    text: rowText.substring(segmentStart, segmentEnd),
    startColumn: startColumn,
    endColumn: endColumn,
  );
}

/// Resolves all tappable terminal file paths within the given text.
List<({String path, int start, int end})> detectTerminalFilePaths(
  String text,
) => [
  for (final path in detectTerminalFilePathMatches(
    normalizeTerminalFilePathDetectionText(text),
  ))
    (path: path.path, start: path.start, end: path.end),
];

/// Matches a terminal list-item marker (e.g. `- `, `* `, `+ `, `1. `) so a
/// wrapped URL is not joined to the next bullet.
final _terminalListMarkerPattern = RegExp(r'^(?:[-*+]\s|\d+[.)]\s)');

/// Whether [text] ends inside an unterminated terminal link token.
///
/// True when the last whitespace-delimited token carries a link scheme (so the
/// URL runs to the end of the rendered line and likely continues on the next).
bool _endsInsideTerminalLinkToken(String text) {
  final trimmed = _trimTerminalPathContinuationSuffix(text);
  if (trimmed.isEmpty) {
    return false;
  }
  final lastWhitespace = trimmed.lastIndexOf(_singleWhitespacePattern);
  // Strip any leading decoration (e.g. a box border flush against the URL with
  // no separating space, as a TUI char-wraps a URL against its right edge) so
  // the token is recognized as a link rather than starting with the border.
  final lastToken = _trimTerminalPathContinuationPrefix(
    lastWhitespace < 0 ? trimmed : trimmed.substring(lastWhitespace + 1),
  );
  return _terminalLinkPattern.matchAsPrefix(lastToken) != null;
}

/// Continuation rule for terminal links: only rejoin a wrapped URL fragment,
/// never two separate links or a link and a following list item.
bool _looksLikeTerminalLinkContinuationAcrossRenderedLines({
  required String previousText,
  required String nextText,
  required bool hadGutterDecoration,
}) {
  // Only rejoin a URL across a hard rendered-line break when gutter/border
  // chrome (a scrollbar thumb or box border, e.g. the Copilot CLI box this
  // feature targets) was actually stripped at the boundary. A plain prose
  // newline such as `https://example.com` then `Done.` leaves no chrome, so the
  // next line must not be welded onto the URL. Soft-wrapped lines never reach
  // this path: the snapshot concatenates them without a newline.
  if (!hadGutterDecoration) {
    return false;
  }
  if (!_endsInsideTerminalLinkToken(previousText)) {
    return false;
  }
  final trimmedNext = _trimTerminalPathContinuationPrefix(nextText);
  if (trimmedNext.isEmpty ||
      _terminalListMarkerPattern.hasMatch(trimmedNext) ||
      _terminalLinkPattern.matchAsPrefix(trimmedNext) != null) {
    return false;
  }
  return _isTerminalFilePathBodyCharacter(trimmedNext[0]);
}

/// The links in a terminal text, and the offsets to look one up by.
typedef TerminalLinkMatches = ({
  List<({Uri uri, int start, int end, int normalizedStart, int normalizedEnd})>
  links,
  List<int> originalToNormalizedOffsets,
});

/// Resolves a tappable terminal link at the given text offset, if present.
({Uri uri, int start, int end})? detectTerminalLinkAtTextOffset(
  String text,
  int offset,
) => resolveTerminalLinkAtTextOffset(detectTerminalLinkMatches(text), offset);

/// Resolves the one of [matches] at [offset] in the text they were found in.
({Uri uri, int start, int end})? resolveTerminalLinkAtTextOffset(
  TerminalLinkMatches matches,
  int offset,
) {
  final offsets = matches.originalToNormalizedOffsets;
  final normalizedOffset = offsets[offset.clamp(0, offsets.length - 1)];
  for (final link in matches.links) {
    if (normalizedOffset >= link.normalizedStart &&
        normalizedOffset < link.normalizedEnd) {
      return (uri: link.uri, start: link.start, end: link.end);
    }
  }
  return null;
}

/// Detects the tappable links in [text].
///
/// The text is first normalized so a URL split across rendered lines (e.g. a
/// long URL wrapped inside a program's bordered TUI, with gutter/scrollbar
/// decoration between fragments) is rejoined before matching — mirroring the
/// cross-line reconstruction used for file paths.
///
/// [cutStart] and [cutEnd] say that the first or last word may be only a part
/// of a longer one; links in it are left out.
TerminalLinkMatches detectTerminalLinkMatches(
  String text, {
  bool cutStart = false,
  bool cutEnd = false,
}) {
  final normalized = normalizeTerminalFilePathDetectionText(
    text,
    continuationPredicate:
        _looksLikeTerminalLinkContinuationAcrossRenderedLines,
  );
  final complete = _resolveCompleteTerminalTextRange(
    normalized.text,
    cutStart: cutStart,
    cutEnd: cutEnd,
    links: true,
  );
  final links =
      <
        ({Uri uri, int start, int end, int normalizedStart, int normalizedEnd})
      >[];

  for (final match in _terminalLinkPattern.allMatches(normalized.text)) {
    if (match.start < complete.start || match.end > complete.end) {
      continue;
    }
    final candidate = trimTerminalLinkCandidate(match.group(0)!);
    if (candidate.isEmpty) {
      continue;
    }

    final normalizedCandidate = normalizeTerminalLinkCandidate(candidate);
    final uri = Uri.tryParse(normalizedCandidate);
    if (uri == null || !isResolvableTerminalLinkUri(uri)) {
      continue;
    }

    final normalizedEnd = match.start + candidate.length;
    links.add((
      uri: uri,
      start: normalized.normalizedToOriginalStarts[match.start],
      end: normalized.normalizedToOriginalEnds[normalizedEnd - 1],
      normalizedStart: match.start,
      normalizedEnd: normalizedEnd,
    ));
  }

  return (
    links: links,
    originalToNormalizedOffsets: normalized.originalToNormalizedOffsets,
  );
}

/// Whether a parsed terminal URI is safe to open externally.
bool isLaunchableTerminalUri(Uri uri) =>
    uri.hasScheme &&
    <String>{
      'http',
      'https',
      'mailto',
      'tel',
    }.contains(uri.scheme.toLowerCase());

/// Whether a parsed terminal URI is a `file:` link with a usable path.
///
/// A `file:` link names a file on the connected host, so it opens in the SFTP
/// browser instead of being launched externally. A bare `file://host` (which
/// Dart normalizes to a `/` path) names no file and is rejected.
bool isTerminalFileUri(Uri uri) =>
    uri.scheme.toLowerCase() == 'file' &&
    uri.path.isNotEmpty &&
    uri.path != '/';

/// Whether a parsed terminal URI resolves to a tappable target: either an
/// externally launchable link or a `file:` link routed to the SFTP browser.
bool isResolvableTerminalLinkUri(Uri uri) =>
    isLaunchableTerminalUri(uri) || isTerminalFileUri(uri);

final _terminalBareFileLocationPattern = RegExp(
  r'^(?:\./)?([^/\\:?#]*\.[^/\\:?#]+):\d+(?::\d+)?([?#].*)?$',
);

final _terminalHyperlinkLocationSuffixPattern = RegExp(r':\d+(?::\d+)?$');

final _terminalHyperlinkWindowsDrivePattern = RegExp(
  r'^[A-Za-z]:(?:[\\/]|%5[cC]|%2[fF])',
);

/// Resolves an explicit terminal hyperlink to a path on the connected host.
///
/// OSC 8 destinations may be relative paths with source-line anchors rather
/// than URLs. Decode the path once and omit URI queries, fragments and trailing
/// `:line[:column]` locations before SFTP verification. Bare names are prefixed
/// with `./` so they can use the same verification as other relative paths.
/// External schemes and network-path references are not remote file links.
String? resolveTerminalFileLinkPath(String link) {
  var candidate = link.trim();
  if (candidate.toLowerCase().startsWith('www.') ||
      candidate == '.' ||
      candidate == '..') {
    return null;
  }
  // A bare filename with a location otherwise looks like a URI scheme. Limit
  // this exception to filenames with extensions so tel:1234 and custom:12
  // still take the external/unsupported-scheme path.
  final bareLocation = _terminalBareFileLocationPattern.firstMatch(candidate);
  if (bareLocation != null) {
    candidate = './${bareLocation[1]}${bareLocation[2] ?? ''}';
  }
  final uri = Uri.tryParse(candidate);
  if (uri == null || uri.hasAuthority && !isTerminalFileUri(uri)) {
    return null;
  }

  final String encodedPath;
  if (isTerminalFileUri(uri)) {
    // The URI authority is ignored: files open on the connected host.
    encodedPath = uri.path;
  } else if (_terminalHyperlinkWindowsDrivePattern.hasMatch(candidate) &&
      uri.hasScheme) {
    // Dart parses the drive letter as a URI scheme.
    encodedPath = '${candidate.substring(0, 2)}${uri.path}';
  } else if (!uri.hasScheme) {
    encodedPath = uri.path;
  } else {
    return null;
  }

  var path = '';
  try {
    // Strip source locations before decoding so an encoded colon remains part
    // of the filename. Explicit destinations also keep trailing punctuation.
    path = Uri.decodeComponent(
      encodedPath.replaceFirst(_terminalHyperlinkLocationSuffixPattern, ''),
    );
  } on FormatException {
    return null;
  }
  if (_optionalSlashWindowsDrivePrefixPattern.hasMatch(path)) {
    path = path.replaceAll(r'\', '/');
  }
  if (path.isEmpty ||
      path == '.' ||
      path == '..' ||
      path == './' ||
      path == '../' ||
      path.replaceAll(r'\', '/').startsWith('//')) {
    return null;
  }
  return isSupportedTerminalFilePath(path) ? path : './$path';
}

/// Applies pasted or rendered text at the terminal cursor within a wrapped line.
String applyTerminalCursorInsertion({
  required String currentText,
  required int cursorOffset,
  required String insertedText,
}) => currentText.replaceRange(cursorOffset, cursorOffset, insertedText);

/// Applies terminal-style backspaces before inserting newly committed text.
String applyTerminalInputDelta({
  required String currentText,
  required int cursorOffset,
  required int deletedCount,
  required String appendedText,
}) {
  final deleteStart = cursorOffset > deletedCount
      ? cursorOffset - deletedCount
      : 0;
  return currentText.replaceRange(deleteStart, cursorOffset, appendedText);
}

/// Applies shell-completion-triggering terminal output to a command snapshot.
({String text, int cursorOffset}) applyShellCompletionOutputToSnapshot({
  required ({String text, int cursorOffset}) snapshot,
  required String output,
}) {
  final cursorOffset = min(max(snapshot.cursorOffset, 0), snapshot.text.length);
  if (output == '\x7F' || output == '\b') {
    final deleteStart = cursorOffset > 0 ? cursorOffset - 1 : 0;
    return (
      text: snapshot.text.replaceRange(deleteStart, cursorOffset, ''),
      cursorOffset: deleteStart,
    );
  }

  return (
    text: snapshot.text.replaceRange(cursorOffset, cursorOffset, output),
    cursorOffset: cursorOffset + output.length,
  );
}

/// Resolves how much of a terminal row snapshot should remain after trimming.
int resolveTerminalLineSnapshotTextLength({
  required String text,
  required int preserveOffset,
  required bool preserveTrailingPadding,
}) {
  if (preserveTrailingPadding) {
    return text.length;
  }

  final trimmedLength = trimTerminalLinePadding(text).length;
  var clampedPreserveOffset = preserveOffset;
  if (clampedPreserveOffset < 0) {
    clampedPreserveOffset = 0;
  } else if (clampedPreserveOffset > text.length) {
    clampedPreserveOffset = text.length;
  }
  return trimmedLength >= clampedPreserveOffset
      ? trimmedLength
      : clampedPreserveOffset;
}

/// Whether to let xterm synthesize Up/Down keys for alt-buffer scroll.
///
/// We prefer explicit mouse-wheel reporting from terminal applications like
/// tmux, but still need the synthetic fallback whenever the active alt-buffer
/// app has not enabled wheel reporting yet.
bool shouldUseSyntheticAltBufferScrollFallback({
  required bool isUsingAltBuffer,
  required bool terminalReportsMouseWheel,
  bool isAgentToolActive = false,
}) => isUsingAltBuffer && !isAgentToolActive && !terminalReportsMouseWheel;

/// Whether mobile touch drags should be routed into terminal scroll input.
///
/// Full-screen apps like tmux need direct wheel or synthetic arrow events
/// instead of letting the Flutter viewport absorb the gesture. Agent tools are
/// excluded because arrow events navigate prompt history.
bool shouldRouteTouchScrollToTerminal({
  required bool isMobile,
  required bool isUsingAltBuffer,
  required bool terminalReportsMouseWheel,
  bool isAgentToolActive = false,
}) =>
    isMobile &&
    (terminalReportsMouseWheel || (isUsingAltBuffer && !isAgentToolActive));

/// Resolves the effective mouse-wheel state for scroll routing.
bool terminalReportsMouseWheelForScroll({
  required bool localTerminalReportsMouseWheel,
  bool? activeWindowReportsMouseWheel,
}) =>
    localTerminalReportsMouseWheel || (activeWindowReportsMouseWheel ?? false);

/// Whether the foreground program edits a prompt line (a coding agent or any
/// other REPL), so touch scroll must not synthesize arrow keys and control
/// reports must reach it.
///
/// The behavioural signal is checked first: a program in the alternate screen
/// that enabled bracketed paste but not mouse reporting is editing a line
/// (pagers and `htop` never request bracketed paste; mouse-aware TUIs enable
/// mouse reporting). The agent names stay as a fallback for agents that run
/// in the main buffer (Claude Code, Copilot CLI), where terminal modes cannot
/// tell them apart from the shell they run under.
bool isAgentToolActiveForTerminalScroll({
  required AgentLaunchTool? activeWindowTool,
  required AgentLaunchTool? startupTool,
  required bool hasWindowSnapshot,
  String? currentCommand,
  bool isUsingAltBuffer = false,
  bool terminalReportsMouseWheel = false,
  bool bracketedPasteMode = false,
}) {
  if (isUsingAltBuffer && !terminalReportsMouseWheel && bracketedPasteMode) {
    return true;
  }
  if (activeWindowTool != null) {
    return true;
  }
  final command = currentCommand?.trim();
  if (command != null && agentLaunchToolForCommandName(command) != null) {
    return true;
  }
  return !hasWindowSnapshot && startupTool != null;
}

/// Whether touch scroll should send SGR wheel reports from mux metadata even
/// when local xterm mouse-mode state is stale.
bool shouldForceSgrTouchScroll({
  bool? activeWindowReportsMouseWheel,
  bool? activeWindowMouseReportSgr,
}) =>
    (activeWindowReportsMouseWheel ?? false) &&
    (activeWindowMouseReportSgr ?? false);

/// Whether terminal tap links should be resolved for the current overlay state.
bool shouldResolveTerminalTapLinks({
  required bool showsNativeSelectionOverlay,
}) => !showsNativeSelectionOverlay;

/// Whether live terminal output should keep following the current viewport.
bool shouldFollowTerminalOutput({
  required bool hasScrollClients,
  required double currentOffset,
  required double maxScrollExtent,
  double tolerance = _terminalFollowOutputTolerance,
}) {
  if (!hasScrollClients) {
    return true;
  }

  return currentOffset >= maxScrollExtent - tolerance;
}

/// Whether terminal scroll policy state changed enough to require a rebuild.
bool didTerminalScrollPolicyChange({
  required bool previousIsUsingAltBuffer,
  required bool nextIsUsingAltBuffer,
  required bool previousReportsMouseWheel,
  required bool nextReportsMouseWheel,
}) =>
    previousIsUsingAltBuffer != nextIsUsingAltBuffer ||
    previousReportsMouseWheel != nextReportsMouseWheel;

/// Resolves a saved auto-connect command and its agent preset overrides.
String? resolveStoredAutoConnectCommand(
  Host? host, {
  required bool hasUnsupportedAutoConnectAgentPreset,
  required AgentLaunchPreset? autoConnectAgentPreset,
  required bool startClisInYoloMode,
}) {
  if (host == null) {
    return null;
  }
  if (host.autoConnectSnippetId != null) {
    return host.autoConnectCommand;
  }
  if (hasUnsupportedAutoConnectAgentPreset) {
    return null;
  }
  final preset = autoConnectAgentPreset;
  if (preset == null) {
    return host.autoConnectCommand;
  }
  try {
    return buildAgentLaunchCommand(
      preset,
      startInYoloMode: startClisInYoloMode,
    );
  } on FormatException {
    return host.autoConnectCommand;
  }
}

/// Sanitized diagnostic category and user message for a picked-file failure.
({String category, String message}) pickedFileFailure(
  Object error,
  String context,
) => (
  category: switch (error) {
    PlatformException() => 'picker_failed',
    FileSystemException() => 'picked_file_failed',
    SftpError() => 'picked_remote_upload_failed',
    _ => 'picked_upload_failed',
  },
  message: error is SftpError
      ? 'Remote upload failed. Check permissions and try again.'
      : '$context failed. Try again.',
);

/// Whether a window snapshot changed terminal identity or theme context.
bool shouldRefreshTmuxThemeAfterWindowChange(
  List<TmuxWindow> previousWindows,
  List<TmuxWindow> nextWindows,
) {
  if (previousWindows.length != nextWindows.length) {
    return true;
  }
  final byId = <String, TmuxWindow>{};
  final byIndex = <int, TmuxWindow>{};
  for (final window in previousWindows) {
    if (window.id case final id?) byId.putIfAbsent(id, () => window);
    byIndex.putIfAbsent(window.index, () => window);
  }
  for (final nextWindow in nextWindows) {
    final previousWindow = nextWindow.id == null
        ? byIndex[nextWindow.index]
        : byId[nextWindow.id];
    if (previousWindow == null ||
        _tmuxWindowRefreshIdentity(previousWindow) !=
            _tmuxWindowRefreshIdentity(nextWindow)) {
      return true;
    }
  }
  return false;
}

/// Whether a window snapshot switched the window the terminal displays.
///
/// A switch resets IME completions and refreshes the terminal, so it must not
/// fire for activity inside the same window. tmux's pane PID identifies the
/// pane and only changes when the pane is respawned. MonkeyMux reports the
/// foreground process group instead, which changes whenever a command starts
/// or exits; it can arrive with the echo of the next typed character.
bool didDisplayedMuxWindowChange(
  List<TmuxWindow> previousWindows,
  List<TmuxWindow> nextWindows, {
  required RemoteMuxBackend backend,
}) =>
    _displayedMuxWindowIdentity(previousWindows, backend: backend) !=
    _displayedMuxWindowIdentity(nextWindows, backend: backend);

({String key, int? panePid})? _displayedMuxWindowIdentity(
  List<TmuxWindow> windows, {
  required RemoteMuxBackend backend,
}) {
  final activeWindow = activeTmuxWindow(windows);
  if (activeWindow == null) {
    return null;
  }
  return (
    key: activeWindow.stableKey,
    panePid: backend == RemoteMuxBackend.monkeyMux
        ? null
        : activeWindow.panePid,
  );
}

({
  String? currentCommand,
  AgentLaunchTool? foregroundAgentTool,
  String stableKey,
  bool isActive,
  int? panePid,
  String? paneStartCommand,
})
_tmuxWindowRefreshIdentity(TmuxWindow window) => (
  currentCommand: window.currentCommand,
  foregroundAgentTool: window.foregroundAgentTool,
  stableKey: window.stableKey,
  isActive: window.isActive,
  panePid: window.panePid,
  paneStartCommand: window.paneStartCommand,
);
