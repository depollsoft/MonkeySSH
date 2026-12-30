import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show SemanticsRole;

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' as drift;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as path;
import 'package:url_launcher/url_launcher.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../../app/app_metadata.dart';
import '../../app/routes.dart';
import '../../app/store_capture.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/port_forward_repository.dart';
import '../../data/repositories/snippet_repository.dart';
import '../../domain/models/acp_native_preview.dart';
import '../../domain/models/acp_protocol.dart' show AcpAuthState;
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_recent_session.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_session_workspace.dart';
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/agent_outdated_restart.dart';
import '../../domain/models/agent_runtime_info.dart';
import '../../domain/models/agent_usage_rings.dart';
import '../../domain/models/auto_connect_command.dart';
import '../../domain/models/command_names.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/host_notifications.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/snippet_key_tokens.dart';
import '../../domain/models/snippet_variables.dart';
import '../../domain/models/terminal_capability_hint.dart';
import '../../domain/models/terminal_chat_bridge.dart';
import '../../domain/models/terminal_command_block_escalation.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/models/terminal_progress.dart';
import '../../domain/models/terminal_theme.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/models/window_linked_artifact.dart';
import '../../domain/services/acp_bridge_connector.dart' show acpWindowOrigin;
import '../../domain/services/acp_launch_profile_service.dart';
import '../../domain/services/acp_notification_target.dart';
import '../../domain/services/acp_pending_draft_service.dart';
import '../../domain/services/acp_provider_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_launch_preset_service.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/agent_session_discovery_service.dart';
import '../../domain/services/agent_worktree_service.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/app_review_prompt_service.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/clipboard_content_service.dart';
import '../../domain/services/device_debug_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/git_working_tree_service.dart';
import '../../domain/services/hidden_agent_tools.dart';
import '../../domain/services/host_agent_features_service.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/host_notification_prefs_reader.dart';
import '../../domain/services/kitty_clipboard_service.dart';
import '../../domain/services/last_viewed_window_store.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart'
    show OrchestratorMcpHandshakeLease;
import '../../domain/services/monkeymux_installer_service.dart';
import '../../domain/services/monkeymux_offer_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/monkeymux_window_layout.dart';
import '../../domain/services/mux_session_end_holds.dart';
import '../../domain/services/port_forward_browser_service.dart';
import '../../domain/services/port_forward_runtime_service.dart';
import '../../domain/services/push/push_event.dart';
import '../../domain/services/push/push_local_alerts.dart';
import '../../domain/services/remote_clipboard_sync_service.dart';
import '../../domain/services/remote_file_service.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/shell_completion_service.dart';
import '../../domain/services/ssh_error_policy.dart';
import '../../domain/services/ssh_exec_queue.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../../domain/services/terminal_command_mark_tracker.dart';
import '../../domain/services/terminal_connection_backend_service.dart';
import '../../domain/services/terminal_hyperlink_tracker.dart';
import '../../domain/services/terminal_notification.dart';
import '../../domain/services/terminal_theme_service.dart';
import '../../domain/services/terminal_wake_lock_service.dart';
import '../../domain/services/tmux_service.dart';
import '../../domain/services/user_engagement.dart';
import '../controllers/acp_chat_actions_controller.dart';
import '../controllers/acp_open_chats.dart';
import '../controllers/native_acp_window_preloader.dart';
import '../controllers/system_keyboard_visibility_controller.dart';
import '../controllers/terminal_session_controller.dart';
import '../controllers/terminal_visibility_controller.dart';
import '../models/acp_request_focus.dart';
import '../models/acp_resumable_sessions.dart';
import '../models/app_platform_file.dart';
import '../providers/connection_actions.dart';
import '../providers/continue_session.dart';
import '../providers/entity_list_providers.dart';
import '../providers/push_page_focus.dart';
import '../shortcuts/app_shortcut_scope.dart';
import '../shortcuts/app_shortcuts.dart';
import '../widgets/acp_auth_method_sheet.dart';
import '../widgets/acp_composer.dart';
import '../widgets/acp_connection_support.dart';
import '../widgets/acp_diff.dart' show legibleDiffColor;
import '../widgets/acp_launch_routes.dart';
import '../widgets/acp_message_thread.dart' show kAcpMessageThreadPadding;
import '../widgets/acp_native_badge.dart';
import '../widgets/acp_native_starting_view.dart';
import '../widgets/acp_new_session_sheet.dart';
import '../widgets/acp_ongoing_activity_bar.dart'
    show buildAcpActivitySummarySpan;
import '../widgets/acp_prompt_rail.dart' show AcpPromptRail;
import '../widgets/acp_session_presentation.dart';
import '../widgets/acp_tool_chrome.dart' show AcpCardMetrics;
import '../widgets/agent_forwarding_indicator.dart';
import '../widgets/agent_outdated_restart_banner.dart';
import '../widgets/agent_tool_icon.dart';
import '../widgets/agent_usage_rings.dart';
import '../widgets/agent_usage_rings_menu_item.dart';
import '../widgets/agent_worktree_removal.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/connection_attempt_dialog.dart';
import '../widgets/cursor_block.dart';
import '../widgets/device_debug_sheet.dart';
import '../widgets/display_fold.dart';
import '../widgets/incoming_share.dart';
import '../widgets/key_install_sheet.dart';
import '../widgets/keyboard_list_navigation.dart';
import '../widgets/keyboard_toolbar.dart';
import '../widgets/linked_artifact_floating_bar.dart';
import '../widgets/linked_artifacts_sheet.dart';
import '../widgets/monkey_terminal_view.dart';
import '../widgets/monkeymux_offer_sheet.dart';
import '../widgets/monkeymux_recovery_dialog.dart';
import '../widgets/mux_window_layout_controls.dart';
import '../widgets/premium_access.dart';
import '../widgets/premium_badge.dart';
import '../widgets/snippet_key_sender.dart';
import '../widgets/system_bottom_inset.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/terminal_command_blocks_sheet.dart';
import '../widgets/terminal_command_gutter.dart';
import '../widgets/terminal_key_input.dart';
import '../widgets/terminal_menu_style.dart';
import '../widgets/terminal_overflow_submenu_button.dart';
import '../widgets/terminal_overlay_focus.dart';
import '../widgets/terminal_paste_upload_strip.dart';
import '../widgets/terminal_pinch_zoom_gesture_handler.dart';
import '../widgets/terminal_port_forwards_sheet.dart';
import '../widgets/terminal_prompt_tail.dart' show scanPromptTail;
import '../widgets/terminal_scrollback_export.dart';
import '../widgets/terminal_scrollback_search.dart';
import '../widgets/terminal_scrollback_search_bar.dart';
import '../widgets/terminal_text_input_handler.dart';
import '../widgets/terminal_text_style.dart';
import '../widgets/terminal_theme_picker.dart';
import '../widgets/tmux_alert_tracker.dart';
import '../widgets/tmux_window_navigator.dart';
import '../widgets/window_title_viewer.dart';
import '../widgets/working_tree_changes_sheet.dart';
import 'agent_chat_screen.dart';
import 'agent_management_screen.dart';
import 'port_forward_browser_screen.dart';
import 'sftp_screen.dart';
import 'snippet_edit_screen.dart';
import 'terminal/monkeymux_custom_instructions.dart';
import 'terminal/terminal_agent_worktree_launch.dart';
import 'terminal/terminal_path_verifier.dart';
import 'terminal/terminal_screen_policy.dart';

export 'terminal/terminal_screen_policy.dart';

part '../widgets/tmux_expandable_bar.dart';
part 'terminal/terminal_screen_clipboard.dart';
part 'terminal/terminal_screen_continue.dart';
part 'terminal/terminal_screen_path_links.dart';
part 'terminal/terminal_screen_shortcuts.dart';
part 'terminal/terminal_screen_theme.dart';

/// Lets the pop transition back to home finish before the rating sheet.
const _appReviewAfterLeavingDelay = Duration(milliseconds: 700);

/// Whether home is the only route on the root navigator, so no other screen,
/// dialog or sheet sits on top of it.
///
/// `currentConfiguration.uri` ignores imperative pushes, so a screen pushed
/// over home still reports `/` there; [GoRouter.state] reflects the top match.
bool _isHomeTheOnlyRoute(GoRouter router) {
  final delegate = router.routerDelegate;
  final navigator = delegate.navigatorKey.currentState;
  return navigator != null &&
      !navigator.canPop() &&
      delegate.currentConfiguration.isNotEmpty &&
      router.state.uri.path == '/';
}

/// Whether a completed MonkeyMux startup should return to a usable login shell.
@visibleForTesting
bool shouldFallbackFromUnestablishedMonkeyMuxAttach({
  required bool reconnectAttempt,
  required bool attachEstablished,
}) => !reconnectAttempt && !attachEstablished;

const _tmuxBarRevealDuration = Duration(milliseconds: 300);
const _monkeyMuxResizeRedrawFollowUpDelay = Duration(milliseconds: 220);
// Bounds how often a mismatched shared grid is re-asserted, so a peer client
// that legitimately owns a different grid cannot start a resize tug-of-war.
const _monkeyMuxHostGridReconcileLimit = 3;
// Bounds how often an empty pane is escalated to a forced redraw, so a pane the
// user genuinely cleared cannot loop.
const _monkeyMuxBlankPaneRecoveryLimit = 2;
const _appResumeTerminalMetricsSettleDelay = Duration(milliseconds: 350);
const _monkeyMuxSettledRedrawDisplayRefreshDelays = <Duration>[
  Duration(milliseconds: 450),
  Duration(milliseconds: 850),
  Duration(milliseconds: 1300),
  Duration(milliseconds: 1900),
];
// Pinch-zoom emits a resize every frame. Keep the local zoom immediate, but
// limit remote MonkeyMux resize traffic to the rate each transport can tolerate:
// a live control channel can feel smooth at ~30fps, while one-shot SSH exec
// fallback needs a slower cadence to avoid flooding the connection.
const _monkeyMuxLiveResizeSyncMinGap = Duration(milliseconds: 32);
const _monkeyMuxFallbackResizeSyncMinGap = Duration(milliseconds: 70);
const _monkeyMuxPostRedrawDisplayRefreshDelay = Duration(milliseconds: 120);
// After the terminal settles, ask the MonkeyMux server to replay any Kitty
// images referenced by on-screen placeholder cells that the client never
// received. Debounced so an agent redrawing or scrolling many image cells sends
// at most one request per settle rather than one per output frame. An agent
// CLI animating a spinner never settles, though: it repaints every 50-150 ms
// for the whole time it works, so a pure trailing debounce would be re-armed
// forever and the images it shows would stay blank. The max wait bounds how
// long continuous output can postpone the scan.
const _missingImageRecoveryDebounce = Duration(milliseconds: 350);
const _missingImageRecoveryMaxWait = Duration(milliseconds: 1500);
const _missingImageRecoveryRetryDelay = Duration(milliseconds: 750);
const _missingImageRecoveryRetryLimit = 3;
// After a multiplexer window switch, sample the live render object's paint/
// change counters once the redraw has had time to arrive, then force a repaint.
// A second, later force catches a redraw that lands after the first sample.
const _muxWindowRefreshProbeDelay = Duration(milliseconds: 250);
const _muxWindowRefreshSafetyNetDelay = Duration(milliseconds: 500);
const _terminalOverflowMenuScreenPadding = TerminalMenuStyles.screenMargin;

const _shellCompletionDebounce = Duration(milliseconds: 220);
const _shellCompletionMaxAnchorRetries = 2;
const _shellCompletionTmuxContextTtl = Duration(seconds: 5);

class _ClipboardUploadTarget {
  const _ClipboardUploadTarget({
    required this.sftpDirectory,
    required this.windows,
  });

  final String sftpDirectory;
  final bool windows;

  SftpFileMode? get directoryMode => windows ? null : remoteUploadDirectoryMode;

  bool get applyPrivateFileMode => !windows;

  String terminalPathForSftpPath(String sftpPath) =>
      remoteShellPathForSftpPath(sftpPath, windows: windows);
}

typedef _TerminalPasteMode = ({
  String? activeWindowKey,
  bool bracketedPasteMode,
  bool bracketedPasteModeKnown,
  int? connectionId,
  bool isMuxActive,
  RemoteMuxBackend muxBackend,
  String? muxSessionName,
  bool refreshAttempted,
  bool refreshSucceeded,
  bool sendsKittyPasteEvents,
  SshSession? session,
  Terminal terminal,
});

typedef _AttachmentPasteResult = ({int requestedCount, int sentCount});
typedef _PendingMonkeyMuxServerReplacement = ({
  int connectionId,
  String sessionName,
  String previousVersion,
  String targetVersion,
  DateTime expiresAt,
});

/// Resolves the terminal overflow menu height when the mobile keyboard is up.
///
/// The menu opens below its anchor, or above it where there is more room,
/// as for a key in the vertical bar just above the keyboard.
@visibleForTesting
double? resolveTerminalOverflowMenuMaxHeight({
  required MediaQueryData mediaQuery,
  required bool isMobilePlatform,
  double? anchorTop,
}) {
  final keyboardInset = mediaQuery.viewInsets.bottom;
  if (!isMobilePlatform || keyboardInset <= 0) {
    return null;
  }

  final visibleBottom = mediaQuery.size.height - keyboardInset;
  final effectiveAnchorTop =
      anchorTop ?? mediaQuery.padding.top + kToolbarHeight;
  final maxHeight = max(
    visibleBottom - effectiveAnchorTop - _terminalOverflowMenuScreenPadding,
    effectiveAnchorTop -
        mediaQuery.padding.top -
        _terminalOverflowMenuScreenPadding,
  );
  return maxHeight > 0 ? maxHeight : null;
}

/// Visibility and availability of the preview-only helper reload action.
@visibleForTesting
({bool visible, bool enabled}) resolveForceMonkeyMuxReloadMenuState({
  required RemoteMuxBackend backend,
  required bool connected,
  required bool hasLiveControlChannel,
  bool previewBuild = isPreviewBuild,
}) => (
  visible: previewBuild,
  enabled:
      previewBuild &&
      connected &&
      backend == RemoteMuxBackend.monkeyMux &&
      hasLiveControlChannel,
);

/// A single reload scoped to the remote workspace across an SSH reconnect.
///
/// Reconnecting assigns a new connection ID. The owning reconnect attempt must
/// cancel this request when it completes or is cancelled.
@visibleForTesting
class MonkeyMuxForcedReloadRequest {
  /// Creates a request for the currently attached remote workspace.
  MonkeyMuxForcedReloadRequest(this.sessionName);

  /// Workspace to reload when the replacement SSH connection attaches.
  final String sessionName;
  bool _pending = true;

  /// Consumes the request once, only for its intended workspace.
  MonkeyMuxServerUpdatePolicy? consumePolicy(String attachingSessionName) {
    if (!_pending || attachingSessionName != sessionName) return null;
    _pending = false;
    return MonkeyMuxServerUpdatePolicy.force;
  }

  /// Prevents a failed or cancelled attempt from forcing a later attach.
  void cancel() => _pending = false;
}

/// Horizontal drag distance that snaps the sidebar open or closed.
@visibleForTesting
const double tmuxSidebarDragThreshold = 60;

int? _compareMonkeyMuxVersions(String? left, String? right) {
  final leftVersion = _parseMonkeyMuxVersion(left);
  final rightVersion = _parseMonkeyMuxVersion(right);
  if (leftVersion == null || rightVersion == null) {
    return null;
  }
  final leftParts = [leftVersion.$1, leftVersion.$2, leftVersion.$3];
  final rightParts = [rightVersion.$1, rightVersion.$2, rightVersion.$3];
  for (var index = 0; index < leftParts.length; index++) {
    final comparison = leftParts[index].compareTo(rightParts[index]);
    if (comparison != 0) {
      return comparison;
    }
  }
  return 0;
}

(int, int, int)? _parseMonkeyMuxVersion(String? value) {
  final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)$')
      .firstMatch(value?.trim() ?? '');
  if (match == null) {
    return null;
  }
  return (
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

String _telemetryMuxBackendName(RemoteMuxBackend backend) => switch (backend) {
  RemoteMuxBackend.auto => 'auto',
  RemoteMuxBackend.tmux => 'tmux',
  RemoteMuxBackend.monkeyMux => 'monkeymux',
};

/// Resolves whether the active tmux window requested mouse-wheel input.
bool? resolveTmuxBarActiveWindowReportsMouseWheel(
  Iterable<TmuxWindow>? windows,
) => windows == null
    ? null
    : activeTmuxWindow(windows)?.terminalReportsMouseWheel;

/// Resolves whether the active tmux window requested SGR mouse reporting.
bool? resolveTmuxBarActiveWindowMouseReportSgr(Iterable<TmuxWindow>? windows) =>
    windows == null ? null : activeTmuxWindow(windows)?.terminalMouseReportSgr;

final _terminalMouseReportOutputPattern = RegExp(
  '^(?:\x1B\\[<\\d+;\\d+;\\d+[mM])+\$',
);
final _terminalFocusReportOutputPattern = RegExp('^(?:\x1B\\[[IO])+\$');

const _recentLocalClipboardProtection = Duration(seconds: 5);

const _terminalSelectionSnippetNameMaxLength = 60;

class _ExtraKeysToggleKeycap extends StatelessWidget {
  const _ExtraKeysToggleKeycap({required this.isActive, super.key});

  final bool isActive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final iconColor =
        IconTheme.of(context).color ?? theme.colorScheme.onSurface;

    return SizedBox(
      width: 24,
      height: 24,
      child: Center(
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          width: 22,
          height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isActive ? iconColor.withAlpha(56) : Colors.transparent,
            border: Border.all(
              color: isActive ? iconColor : iconColor.withAlpha(190),
            ),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            'Fn',
            style: theme.textTheme.labelSmall?.copyWith(
              color: iconColor,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
            ),
          ),
        ),
      ),
    );
  }
}

const _terminalSftpPathPrefix = 'monkeyssh-sftp-path:';

/// Line snapshots and row ranges shared by the rows of one underline refresh,
/// and the rows around the screen that are read for them.
typedef _TerminalPathScan = ({
  ({int first, int last}) rows,
  ({String text, List<int> columnOffsets}) Function(int lineIndex)
  lineSnapshotAt,
  TerminalPathRowRangeScan rowRanges,
});
typedef _TerminalPathSnapshotAnalysis = ({
  List<TerminalPathMatch> detectedPaths,
  NormalizedTerminalPathSnapshot normalizedSnapshot,
});

typedef _PreparedRemoteMuxCommand = ({
  RemoteMuxBackend backend,
  String command,
  String sessionName,
  AgentLaunchTool? tool,
  OrchestratorMcpHandshakeLease? orchestratorLease,
});

class _MonkeyMuxReconnectException implements Exception {
  const _MonkeyMuxReconnectException();
}

enum _AutoConnectReviewDecision { skip, runOnce, trustAndRun }

/// Chooses the platform keyboard appearance that best matches a terminal theme.
@visibleForTesting
Brightness resolveTerminalKeyboardAppearance(TerminalThemeData theme) =>
    theme.isDark ? Brightness.dark : Brightness.light;

/// Builds terminal selection context menu items with terminal-aware callbacks.
@visibleForTesting
List<ContextMenuButtonItem> buildTerminalSelectionContextMenuButtonItems({
  required List<ContextMenuButtonItem> defaultItems,
  required VoidCallback onCopy,
  required VoidCallback onLookUp,
  required VoidCallback onSearchWeb,
  required VoidCallback onShare,
  required VoidCallback? onCreateSnippet,
  required VoidCallback onPaste,
}) {
  var hasCopy = false;
  var addedCreateSnippet = false;
  final buttonItems = <ContextMenuButtonItem>[];

  void addCreateSnippet() {
    if (onCreateSnippet == null || addedCreateSnippet) {
      return;
    }
    addedCreateSnippet = true;
    buttonItems.add(
      ContextMenuButtonItem(
        label: 'Create Snippet',
        onPressed: onCreateSnippet,
      ),
    );
  }

  for (final item in defaultItems) {
    switch (item.type) {
      case ContextMenuButtonType.copy:
        hasCopy = true;
        buttonItems.add(item.copyWith(onPressed: onCopy));
        addCreateSnippet();
      case ContextMenuButtonType.lookUp:
        buttonItems.add(item.copyWith(onPressed: onLookUp));
      case ContextMenuButtonType.searchWeb:
        buttonItems.add(item.copyWith(onPressed: onSearchWeb));
      case ContextMenuButtonType.share:
        buttonItems.add(item.copyWith(onPressed: onShare));
      case ContextMenuButtonType.selectAll:
      case ContextMenuButtonType.cut:
      case ContextMenuButtonType.delete:
        continue;
      case ContextMenuButtonType.paste:
        continue;
      default:
        buttonItems.add(item);
    }
  }
  if (!hasCopy) {
    buttonItems.insert(
      0,
      ContextMenuButtonItem(
        onPressed: onCopy,
        type: ContextMenuButtonType.copy,
      ),
    );
    if (onCreateSnippet != null) {
      buttonItems.insert(
        1,
        ContextMenuButtonItem(
          label: 'Create Snippet',
          onPressed: onCreateSnippet,
        ),
      );
      addedCreateSnippet = true;
    }
  }
  if (!addedCreateSnippet) {
    addCreateSnippet();
  }
  buttonItems.add(
    ContextMenuButtonItem(
      onPressed: onPaste,
      type: ContextMenuButtonType.paste,
    ),
  );
  return buttonItems;
}

/// Builds a menu callback that lets the action read selection before hiding.
@visibleForTesting
VoidCallback buildTerminalSelectionContextMenuAction({
  required VoidCallback action,
  required VoidCallback hideToolbar,
}) => () {
  try {
    action();
  } finally {
    hideToolbar();
  }
};

/// Builds an editable snippet name from selected terminal text.
@visibleForTesting
String buildSnippetNameFromTerminalSelection(String text) {
  for (final line in text.split('\n')) {
    final candidate = line.trim();
    if (candidate.isEmpty) {
      continue;
    }
    if (candidate.length <= _terminalSelectionSnippetNameMaxLength) {
      return candidate;
    }
    return '${candidate.substring(0, _terminalSelectionSnippetNameMaxLength - 3)}...';
  }
  return 'Terminal selection';
}

/// The snippet editor prefill for selected terminal text. Selected output is
/// text, so any `{key:...}` in it is escaped to stay literal.
@visibleForTesting
SnippetEditPrefill buildSnippetPrefillFromTerminalSelection(String command) =>
    SnippetEditPrefill(
      name: buildSnippetNameFromTerminalSelection(command),
      command: escapeSnippetKeyTokens(command),
    );

/// Resolves the active terminal selection text, preferring the xterm
/// controller's selection but falling back to the SelectionArea's content
/// when system selection (mobile) owns the selection.
@visibleForTesting
String? resolveTerminalSelectionPlainText({
  required String? terminalControllerSelectionText,
  required String? systemSelectionPlainText,
}) {
  if (terminalControllerSelectionText != null &&
      terminalControllerSelectionText.isNotEmpty) {
    return terminalControllerSelectionText;
  }
  if (systemSelectionPlainText != null && systemSelectionPlainText.isNotEmpty) {
    return systemSelectionPlainText;
  }
  return null;
}

/// Whether a polled remote clipboard value should replace the local clipboard.
@visibleForTesting
bool shouldApplyRemoteClipboardTextToLocal({
  required String? remoteText,
  required String? lastObservedRemoteText,
  required String? lastObservedLocalText,
  required DateTime? recentLocalClipboardAt,
  required DateTime now,
  Duration recentLocalClipboardProtection = _recentLocalClipboardProtection,
}) {
  if (remoteText == null || remoteText.isEmpty) {
    return false;
  }
  if (remoteText == lastObservedRemoteText ||
      remoteText == lastObservedLocalText) {
    return false;
  }
  return recentLocalClipboardAt == null ||
      now.difference(recentLocalClipboardAt) >= recentLocalClipboardProtection;
}

/// What to tell the user when [action] failed with [error].
@visibleForTesting
String tmuxActionFailureMessage(Object error, TmuxNavigatorAction action) {
  final isAcpAction = switch (action) {
    TmuxNewAcpSessionAction() ||
    TmuxOpenAcpSessionAction() ||
    TmuxOpenAcpWindowAction() ||
    TmuxCloseAcpSessionAction() ||
    TmuxResumeAcpSessionAction() ||
    TmuxPromoteWindowToAcpAction() ||
    TmuxDemoteAcpWindowToTerminalAction() => true,
    TmuxSwitchWindowAction() ||
    TmuxNewWindowAction() ||
    TmuxResumeSessionAction() ||
    TmuxUpgradeAction() ||
    TmuxCloseWindowAction() => false,
  };
  return switch (error) {
    TimeoutException() when isAcpAction =>
      'Timed out waiting for the native agent. Reconnect and try again.',
    TimeoutException() =>
      'Timed out waiting for tmux. Reconnect if actions keep failing.',
    _ when isAcpAction =>
      'Native agent action failed. Check the session and try again.',
    _ => 'tmux action failed. Check the session and try again.',
  };
}

String? _describeMouseMode(
  MouseMode mouseMode,
  MouseReportMode mouseReportMode,
) => switch (mouseMode) {
  MouseMode.none => null,
  MouseMode.clickOnly => 'Mouse clicks',
  MouseMode.upDownScroll => 'Mouse scroll (${mouseReportMode.name})',
  MouseMode.upDownScrollDrag => 'Mouse drag (${mouseReportMode.name})',
  MouseMode.upDownScrollMove => 'Mouse motion (${mouseReportMode.name})',
};

enum _TerminalExclusiveAction { sftpBrowser, tmuxNavigator, workingTreeChanges }

class _PortForwardBrowserOption {
  const _PortForwardBrowserOption({
    required this.uri,
    required this.sourceUri,
    required this.fallbackUri,
    required this.port,
    required this.title,
    required this.group,
  });

  final Uri uri;
  final Uri sourceUri;
  final Uri? fallbackUri;
  final int port;
  final String title;
  final PortForwardBrowserTabGroup group;
}

enum _NativeAcpLaunchPhase { resolvingAdapter, startingSession }

@immutable
class _NativeAcpLaunchState {
  const _NativeAcpLaunchState({
    required this.generation,
    required this.navigationGeneration,
    required this.providerId,
    required this.providerLabel,
    required this.phase,
    required this.resuming,
    required this.startedAt,
    this.bridgeId,
  });

  final int generation;
  final int navigationGeneration;

  /// The window being opened, or null while a new chat has none yet.
  final String? bridgeId;
  final String providerId;
  final String providerLabel;
  final _NativeAcpLaunchPhase phase;
  final bool resuming;
  final DateTime startedAt;

  _NativeAcpLaunchState copyWith({
    int? navigationGeneration,
    _NativeAcpLaunchPhase? phase,
  }) => _NativeAcpLaunchState(
    generation: generation,
    navigationGeneration: navigationGeneration ?? this.navigationGeneration,
    providerId: providerId,
    providerLabel: providerLabel,
    phase: phase ?? this.phase,
    resuming: resuming,
    startedAt: startedAt,
    bridgeId: bridgeId,
  );
}

/// A saved chat being resumed, kept until that settles so that choosing the
/// chat again goes back to it rather than resuming it twice.
class _NativeAcpResume {
  _NativeAcpResume(this.launch);

  _NativeAcpLaunchState launch;

  /// The chat, once it has a window of its own.
  AcpSessionKey? publishedKey;
}

// One opportunity to pick the initial viewport on an ordinary connection.
// Local navigation supersedes it even if a bridge lookup is still pending.
class _DefaultMuxWindow {
  _DefaultMuxWindow(this.navigationGeneration);

  final int navigationGeneration;

  /// What this device showed last in each of the host's workspaces.
  Map<String, LastViewedWindow> lastViewed = const {};
  bool pending = true;
}

class _NativeAcpCloseRecovery {
  _NativeAcpCloseRecovery(
    this.session,
    this.closedKey, {
    required this.bridgeWide,
    this.preCloseWindowListVersion,
    this.remote = false,
  });

  final SshSession session;
  AcpSessionKey closedKey;
  final bool bridgeWide;
  final int? preCloseWindowListVersion;
  final bool remote;
  bool closeConfirmed = false;
  bool isRestoring = false;
}

final Expando<List<AgentRuntimeInfo>> _agentUpdateRuntimes =
    Expando<List<AgentRuntimeInfo>>('agentUpdateRuntimes');

/// Terminal screen for SSH sessions.
class TerminalScreen extends ConsumerStatefulWidget {
  /// Creates a new [TerminalScreen].
  const TerminalScreen({
    required this.hostId,
    this.connectionId,
    this.connectionProcessGeneration,
    this.continueTarget,
    this.initialProjectName,
    this.initialTmuxSessionName,
    this.initialNativeAcpSessionKey,
    this.initialRequest,
    this.initiallyShowShell = false,
    this.initialNativeAcpBridgeId,
    this.initialNativeAcpSessionRef,
    this.initialTmuxWindowIndex,
    this.initialTmuxWindowId,
    this.initialTmuxWindowRequiresVisibleSession = false,
    this.openedFromNotification = false,
    this.openedFromLink = false,
    this.openedFromShare = false,
    this.shareId,
    this.startPresetAgent = false,
    this.initiallyExpandTmuxWindows = false,
    this.initiallyShowKeyboard = false,
    super.key,
  });

  /// The host ID to connect to.
  final int hostId;

  /// Optional existing connection ID to reuse.
  final int? connectionId;

  /// Optional process generation for [connectionId] carried from a persisted
  /// notification payload.
  final String? connectionProcessGeneration;

  /// Exact local selection from Home. Never falls back to a host-wide open.
  final ContinueTarget? continueTarget;

  /// Native session to select inside the owning MonkeyMux window.
  final AcpSessionKey? initialNativeAcpSessionKey;

  /// Pending decision to reveal only in the requested native session.
  final AcpRequestFocus? initialRequest;

  /// Select the existing plain shell even if a windowless chat had focus.
  final bool initiallyShowShell;

  /// Opaque MonkeyMux ACP bridge ID from a push notification tap.
  final String? initialNativeAcpBridgeId;

  /// SHA-256 reference of the originating ACP session from a push tap.
  final String? initialNativeAcpSessionRef;

  /// Named project selected on the host card.
  final String? initialProjectName;

  /// Optional tmux session to focus after opening the terminal.
  final String? initialTmuxSessionName;

  /// Optional tmux window to focus after opening the terminal.
  final int? initialTmuxWindowIndex;

  /// Optional stable tmux window ID to focus after opening the terminal.
  final String? initialTmuxWindowId;

  /// Whether focusing the initial tmux window must also make tmux visible.
  final bool initialTmuxWindowRequiresVisibleSession;

  /// Whether a local or push notification tap opened this terminal.
  final bool openedFromNotification;

  /// Whether a `monkeyssh://` or `ssh://` link opened this terminal.
  ///
  /// A link never starts anything on its own: a new connection shows the
  /// host's auto-connect command for review before running it, offers its
  /// auto-start port forwards instead of opening them, and attaches to a
  /// running MonkeyMux preset workspace without starting the agent. A target
  /// window that no longer exists is reported, not ignored.
  final bool openedFromLink;

  /// A share authorizes only the requested connection or chat.
  final bool openedFromShare;

  /// Required only for initial navigation to a staged item.
  final String? shareId;

  /// Whether the user just confirmed this host's launch preset in a link's
  /// review, so the screen's first connection runs it without asking again
  /// and starts its agent even when its MonkeyMux workspace is already
  /// running. Later reconnects on the same screen run like any terminal.
  final bool startPresetAgent;

  /// Whether the tmux window selector should start expanded.
  final bool initiallyExpandTmuxWindows;

  /// Whether the terminal should show the system keyboard after opening.
  final bool initiallyShowKeyboard;

  @override
  ConsumerState<TerminalScreen> createState() => _TerminalScreenState();
}

class _InitialTmuxWindowTarget {
  const _InitialTmuxWindowTarget({
    required this.sessionName,
    required this.windowIndex,
    required this.requiresVisibleSession,
    this.windowId,
    this.reportMissing = false,
  });

  /// Session the window belongs to, or `null` for whichever session attaches.
  final String? sessionName;
  final int windowIndex;
  final String? windowId;
  final bool requiresVisibleSession;
  final bool reportMissing;
}

class _TmuxTerminalThemeRefreshRequest {
  const _TmuxTerminalThemeRefreshRequest({
    required this.theme,
    required this.session,
    required this.sessionName,
    required this.refreshGeneration,
    required this.reason,
    required this.extraFlags,
    this.sendOuterFocusReport = false,
  });

  final TerminalThemeData theme;
  final SshSession session;
  final String sessionName;
  final int refreshGeneration;
  final String reason;
  final String? extraFlags;
  final bool sendOuterFocusReport;

  _TmuxTerminalThemeRefreshRequest copyWith({
    String? reason,
    bool? sendOuterFocusReport,
  }) => _TmuxTerminalThemeRefreshRequest(
    theme: theme,
    session: session,
    sessionName: sessionName,
    refreshGeneration: refreshGeneration,
    reason: reason ?? this.reason,
    extraFlags: extraFlags,
    sendOuterFocusReport: sendOuterFocusReport ?? this.sendOuterFocusReport,
  );
}

typedef _MonkeyMuxResizeSyncKey = ({
  int connectionId,
  String sessionName,
  int columns,
  int rows,
  int cellWidth,
  int cellHeight,
});

class _TerminalScreenState extends ConsumerState<TerminalScreen>
    with WidgetsBindingObserver {
  static const _localClipboardSyncInterval = Duration(milliseconds: 750);
  static const _remoteClipboardSyncInterval = Duration(seconds: 1);
  static const _promptOutputImeResetDebounce = Duration(milliseconds: 75);
  static const _tmuxForegroundVerificationInterval = Duration(seconds: 5);
  static const _tmuxWindowThemeRefreshDebounceDelay = Duration(
    milliseconds: 150,
  );
  static const _tmuxPostWindowSwitchExecQuietPeriod = Duration(
    milliseconds: 900,
  );
  final _terminalViewKey = GlobalKey<MonkeyTerminalViewState>();
  // Fold layouts place the terminal and an embedded agent chat in different
  // parents. Global keys carry them across, so folding the device keeps the
  // keyboard's input connection and a chat's in-flight work.
  final _terminalInputKey = GlobalKey();
  final _nativeAgentViewKeys = <String, GlobalKey>{};
  final _tmuxBarKey = GlobalKey<_TmuxExpandableBarState>();

  late Terminal _terminal;
  late final TerminalController _terminalController;
  late final ScrollController _terminalScrollController;
  late FocusNode _terminalFocusNode;
  final _terminalTextInputController = TerminalTextInputHandlerController();
  final _systemKeyboardVisibilityController =
      SystemKeyboardVisibilityController.instance;
  final _nativeComposerFocusController = AcpComposerFocusController();
  final _nativeChatActions = AcpChatActionsController(parentHandlesBack: true);
  final _activeLinkedArtifactsNotifier =
      ValueNotifier<List<WindowLinkedArtifact>>(const <WindowLinkedArtifact>[]);
  final _muxWindowsRevision = ValueNotifier<int>(0);
  StreamSubscription<TmuxWindowChangeEvent>? _hiddenMuxBarArtifactsWatch;
  int? _hiddenMuxBarArtifactsConnectionId;
  String? _hiddenMuxBarArtifactsSessionName;
  List<TmuxWindow> _latestMuxWindows = const <TmuxWindow>[];
  List<WindowLinkedArtifact> _activeWindowLinkedArtifacts =
      const <WindowLinkedArtifact>[];
  String? _activeArtifactsWindowId;
  bool? _terminalArtifactsCollapsedOverride;
  bool _keyboardVisibilityRebuildScheduled = false;
  int _terminalFocusRestoreGeneration = 0;
  final _toolbarController = KeyboardToolbarController();
  SSHSession? _shell;
  bool _isReopeningShell = false;
  late final StreamSubscription<MonkeyMuxSessionWindowState> _muxWindowStates;
  StreamSubscription<void>? _doneSubscription;
  StreamSubscription<void>? _shellCommandCompletedSubscription;
  StreamSubscription<String>? _shellStdoutSubscription;
  Terminal? _terminalWithOwnedCallbacks;
  void Function(String)? _terminalOutputHandler;
  TerminalEnterPacer? _terminalEnterPacer;
  // Snippet key sequences stop when either changes: a newer sequence, or a
  // mux window switch, create or close (see [_terminalInputTarget]).
  int _snippetSequenceRun = 0;
  int _muxWindowChangeGeneration = 0;

  /// Counts MonkeyMux `active_window_changed` events handled, so a local
  /// switch whose event arrived before its acknowledgement does not prepare
  /// and refresh the terminal a second time.
  int _monkeyMuxActiveWindowChangeEvents = 0;
  void Function(int, int, int, int)? _terminalResizeHandler;
  void Function(int, int)? _terminalHostResizeHandler;
  bool _suppressMonkeyMuxResizeSyncFromTerminalRefresh = false;
  bool _suppressTerminalAutoScrollFromTerminalRefresh = false;
  bool _isConnecting = true;
  bool _connectionCancelled = false;
  SshConnectionCancellationToken? _connectionAttempt;
  String? _error;
  bool _showKeyboardToolbar = false;
  bool _detectedSensitiveKeyboardPrompt = false;
  bool _isUsingAltBuffer = false;
  bool _terminalReportsMouseWheel = false;
  List<KeyboardToolbarSnippet> _keyboardToolbarSnippets =
      const <KeyboardToolbarSnippet>[];
  List<KeyboardToolbarSnippetFolder> _keyboardToolbarSnippetFolders =
      const <KeyboardToolbarSnippetFolder>[];
  bool _isNativeSelectionMode = false;
  bool _shellCompletionsEnabled = false;
  int? _currentConnectionId;
  int _connectGeneration = 0;
  double? _pinchBaseFontSize;
  double? _pinchFontSize;
  double? _lastPinchScale;
  double? _sessionFontSizeOverride;
  bool _isPinchZooming = false;
  final _pinchPreviewNotifier =
      ValueNotifier<({double scale, double fontSize})?>(null);
  bool _shouldFollowLiveOutput = true;

  /// Whether a preset launch is creating its git worktree, which can take
  /// from seconds to minutes; the terminal says so while it does.
  final _creatingWorktree = ValueNotifier<bool>(false);

  void _setCreatingWorktree(bool creating) {
    if (mounted) _creatingWorktree.value = creating;
  }

  final _pasteUploadProgress = ValueNotifier<TerminalPasteUploadProgress?>(
    null,
  );
  int _pasteUploadGeneration = 0;
  double _lastTerminalScrollOffset = 0;
  bool _isTerminalScrollToBottomQueued = false;
  bool _isNavigatingCommandMarks = false;
  TerminalScrollbackSearchController? _scrollbackSearch;
  // Height the find bar covers, so the terminal can scroll its last rows
  // above it. Set while building the body, before the terminal view.
  double _scrollbackSearchClearance = 0;
  int? _previousCommandNavigationRow;
  int? _previousCommandNavigationConnectionId;
  int? _previousCommandNavigationMarkCount;
  int _terminalScrollResetGeneration = 0;
  TerminalHyperlinkTracker? _terminalHyperlinkTracker;
  late final TerminalSessionController _sessionController;
  late final _terminalVisibility = TerminalVisibilityController(
    onSessionVisibilityChanged: _handleSessionVisibilityChanged,
  );
  bool _showsTerminalMetadata = false;
  bool _isTmuxActive = false;
  bool _tmuxOwnershipConfirmed = false;
  String? _tmuxSessionName;
  String? _muxVersion;
  String? _monkeyMuxReconnectSessionName;

  /// The worktree a MonkeyMux preset launch created, from when its attach
  /// command is ready until that command reaches the host (kept and then
  /// checked) or the launch is given up (rolled back).
  ({
    TerminalAgentWorktreeLaunch launch,
    SshSession session,
    String sessionName,
  })?
  _unsettledWorktreeLaunch;

  /// Policy-coordinator lease for a MonkeyMux terminal attach whose
  /// `--orchestrator-mcp` flag has been sent (or is being sent) until remote
  /// foreground attachment settles.
  ({int connectionId, String sessionName, OrchestratorMcpHandshakeLease lease})?
  _pendingOrchestratorAttach;
  bool _monkeyMuxReconnectAttachPending = false;

  // Set when the user chose MonkeyMux in the first-connect offer, which
  // described the helper upload; the next fresh install is not asked again.
  bool _monkeyMuxInstallPreApproved = false;
  bool _monkeyMuxAttachEstablished = false;
  // The accepted Restore whose skipped windows are still to be reported.
  ({int connectionId, String sessionName, MonkeyMuxInstallation installation})?
  _pendingRestoreReport;
  Timer? _initialMonkeyMuxWindowWait;
  _DefaultMuxWindow? _defaultMuxWindow;

  /// Navigation generation of a window opened in place of the one shown last,
  /// which could not be. Any choice the user makes moves past it.
  int? _standInNavigationGeneration;
  _PendingMonkeyMuxServerReplacement? _pendingMonkeyMuxServerReplacement;
  MonkeyMuxForcedReloadRequest? _forcedMonkeyMuxReloadRequest;
  Future<void>? _monkeyMuxServerReplacementRecovery;
  Timer? _monkeyMuxServerReplacementRecoveryTimer;
  Completer<bool>? _monkeyMuxServerReplacementRecoveryDelay;
  int _monkeyMuxForegroundFalseProbeCount = 0;
  int _automaticPortForwardRootSyncGeneration = 0;
  int? _tmuxStateConnectionId;
  Size? _terminalViewportLayoutSize;
  double _terminalViewportReservedWidth = 0;
  double _terminalViewportReservedBottomPadding = 0;
  bool _reserveMuxChromeBeforeActivation = false;
  _InitialTmuxWindowTarget? _pendingInitialTmuxWindowTarget;
  late ContinueTarget? _continuationTarget = widget.continueTarget;
  late final _continuationToken = SshConnectionCancellationToken(
    projectName: _host == null
        ? null
        : _continuationTarget?.projectFor(_host!)?.name,
  );
  bool _leaveContinueWhenVisible = false;
  Object? _continuationChatLease;
  AcpResumeDecision? _finishContinueDispatch;
  AcpSessionKey? _pendingInitialNativeAcpSessionKey;
  bool _pendingNativeTargetFromNotification = false;
  Set<AcpSessionKey> _restoredNativeWindows = {};
  ShareReconnect? _pendingShareReconnect;
  late bool _pendingInitialShell = widget.initiallyShowShell;
  String? _pendingInitialNativeAcpBridgeId;
  String? _pendingInitialNativeAcpSessionRef;
  bool _activatingInitialTmuxWindow = false;
  bool _showTmuxBar = true;
  bool _stickySidebarExpanded = false;
  bool _isTmuxSidebarExpanded = false;
  bool _isTmuxOverlayExpanded = false;
  bool _isTmuxBarArranging = false;
  // Whether a fold layout keeps the mux navigator open on its own page.
  bool _tmuxNavigatorPinned = false;
  // Whether the mux navigator currently sits in a docked sidebar (or fold
  // page) beside the viewport rather than a bottom overlay covering it.
  bool _isTmuxBarSidebar = false;

  bool get _isTmuxBarExpanded =>
      _isTmuxBarSidebar ? _isTmuxSidebarExpanded : _isTmuxOverlayExpanded;
  // Whether the keyboard leaves a propped fold's navigator page too short
  // for a window row.
  bool _proppedNavigatorCovered = false;
  final _tmuxSidebarDragOffset = ValueNotifier<double>(0);
  AcpSessionKey? _activeNativeAcpSessionKey;
  NativeAcpWindowPreloader? _nativeAcpWindowPreloader;
  String? _openingNativeAcpBridgeId;
  String? _openingNativeAcpSessionId;
  String? _openingNativeAcpSessionRef;
  int? _openingNativeAcpRequestGeneration;
  int? _openingNativeAcpNavigationGeneration;
  ({
    String bridgeId,
    String providerId,
    String? sessionId,
    String? sessionRef,
    int requestGeneration,
    int navigationGeneration,
  })?
  _pendingNativeAcpOpenTarget;
  int? _unconfirmedNotificationReuseConnectionId;
  bool _notificationTargetConfirmed = false;
  bool _retriedNotificationReconnect = false;
  // One entry per reconnect in progress. A chat left while it loads keeps
  // loading, so several can be in progress, even for the same chat.
  final List<String> _nativeAcpReconnectOwnedKeyValues = [];
  Future<void>? _openingNativeAcpWindow;
  _NativeAcpLaunchState? _nativeAcpLaunchState;
  final _nativeAcpResumes =
      <
        ({int connectionId, String providerId, String sessionId}),
        _NativeAcpResume
      >{};
  _NativeAcpCloseRecovery? _pendingNativeAcpCloseRecovery;
  final Set<int> _nativeAcpPendingNavigationGenerations = {};
  var _nativeAcpLaunchGeneration = 0;
  var _nativeAcpWindowRequestGeneration = 0;
  var _nativeAcpNavigationGeneration = 0;
  Completer<void>? _nativeAcpWindowCancellation;
  final Map<String, AcpChatScrollState> _nativeAcpScrollStates = {};
  String? _connectionOpenedWorkingDirectory;
  String? _tmuxLaunchWorkingDirectory;
  String? _tmuxWorkingDirectory;
  String? _tmuxCurrentCommand;
  int _muxPaneContextRefreshGeneration = 0;
  DateTime? _muxPaneContextRefreshedAt;
  DateTime? _shellCompletionTmuxContextRefreshedAt;
  int? _shellCompletionTmuxContextConnectionId;
  String? _shellCompletionTmuxContextSessionName;
  int _tmuxDetectionGeneration = 0;
  int _tmuxBarRecoveryGeneration = 0;
  int _tmuxForegroundVerificationGeneration = 0;
  EngagementTimer? _tmuxForegroundVerificationTimer;
  // The shell output count when the workspace was last seen in the terminal.
  int? _tmuxForegroundConfirmed;
  bool _tmuxForegroundVerificationInFlight = false;
  late final _pathVerifier = TerminalPathVerifier(
    currentScope: () =>
        '${widget.hostId}:${_connectionId ?? 0}:${_workingDirectoryPath ?? ''}',
    workingDirectory: () => _workingDirectoryPath,
    activeSession: _activeSession,
    isMounted: () => mounted,
    onCacheChanged: () {
      if (!mounted) {
        return;
      }
      if (_isMobilePlatform) {
        _queueVisibleTerminalPathUnderlineRefresh();
      } else {
        _lastHoveredTerminalPathOffset = null;
        _lastHoveredTerminalPath = null;
      }
    },
    showMessage: _showTerminalLinkMessage,
  );
  String? _pendingTerminalTargetTap;
  int? _pendingTerminalTargetTapPointer;
  Offset? _pendingTerminalTargetTapDownPosition;
  Duration? _pendingTerminalTargetTapDownTimestamp;
  bool _terminalTargetTapOpenedByPointer = false;
  final Set<_TerminalExclusiveAction> _exclusiveTerminalActions =
      <_TerminalExclusiveAction>{};
  int? _pendingTerminalDoubleTapPointer;
  Offset? _pendingTerminalDoubleTapDownPosition;
  Duration? _pendingTerminalDoubleTapDownTimestamp;
  int? _terminalDoubleTapConsumedPointer;
  Offset? _lastTerminalTapPosition;
  Duration? _lastTerminalTapTimestamp;
  int? _pendingTerminalMouseTapPointer;
  Offset? _pendingTerminalMouseTapDownPosition;
  Duration? _pendingTerminalMouseTapDownTimestamp;
  // A selection the tap found, which the tap dismisses rather than moving the
  // shell's cursor in its prompt.
  bool _pendingTerminalMouseTapHadSelection = false;
  final Set<int> _terminalOutputPauseTouchPointers = <int>{};
  TerminalTextUnderline? _hoveredTerminalPathUnderline;
  List<({String path, TerminalTextUnderline underline, Rect touchRect})>
  _visibleTerminalPathUnderlines =
      const <
        ({String path, TerminalTextUnderline underline, Rect touchRect})
      >[];
  final _inlineUnderlinesNotifier = ValueNotifier<List<TerminalTextUnderline>>(
    const <TerminalTextUnderline>[],
  );
  final _liveOutputAutoScrollNotifier = ValueNotifier<bool>(true);
  bool _shouldScheduleVisibleTerminalPathUnderlineRefreshFromBuild = true;
  bool? _lastShowsTerminalPathUnderlines;
  CellOffset? _lastHoveredTerminalPathOffset;
  String? _lastHoveredTerminalPath;
  bool _isTerminalPathUnderlineRefreshQueued = false;
  Timer? _terminalPathUnderlineScrollThrottleTimer;
  int _lastTerminalPathUnderlineRefreshMs = 0;
  int _terminalPathUnderlineRefreshLogAtMs = 0;

  void _syncInlineUnderlinesNotifier({bool? showsUnderlinesOverride}) {
    final showsUnderlines =
        showsUnderlinesOverride ??
        (ref.read(terminalPathLinksNotifierProvider) &&
            ref.read(terminalPathLinkUnderlinesNotifierProvider));
    final next = showsUnderlines
        ? _isMobilePlatform
              ? [
                  for (final underline in _visibleTerminalPathUnderlines)
                    underline.underline,
                ]
              : <TerminalTextUnderline>[?_hoveredTerminalPathUnderline]
        : const <TerminalTextUnderline>[];
    if (!listEquals(_inlineUnderlinesNotifier.value, next)) {
      _inlineUnderlinesNotifier.value = next;
    }
  }

  int _lastObservedTerminalBufferRevision = -1;
  int _terminalUserInputGeneration = 0;

  static const _maxTerminalPathCacheEntries = 256;

  /// Characters that each path cache may cover. The analysis of one takes
  /// about 35 bytes, and output that streams into a long line adds a new
  /// version of its whole text several times a second.
  static const _maxTerminalPathCacheCharacters = 256 * 1024;

  /// Cache of [TerminalPathTapSnapshot] objects keyed by the canonical start
  /// row of each wrapped-line group, and validated against per-row revisions.
  /// The key of one that was cut is a record of that row and the rows read
  /// around the screen.
  final TerminalScanCache<
    Object,
    ({
      int startRow,
      int endRow,
      int signatureStartRow,
      int signatureEndRow,
      int rowSignature,
      TerminalPathTapSnapshot? snapshot,
    })
  >
  _terminalPathSnapshotCache = TerminalScanCache(
    maxEntries: _maxTerminalPathCacheEntries,
    maxSize: _maxTerminalPathCacheCharacters,
  );

  (Buffer, int, int, int)? _terminalPathSnapshotCacheGeometry;

  /// Cache of [_TerminalPathSnapshotAnalysis] keyed by snapshot text, or by a
  /// record of that and whether its start and end were cut. The regex-heavy
  /// analysis is deterministic on those, so it can be shared across rows and
  /// across updates that touch other rows.
  final TerminalScanCache<Object, _TerminalPathSnapshotAnalysis>
  _terminalPathAnalysisCache = TerminalScanCache(
    maxEntries: _maxTerminalPathCacheEntries,
    maxSize: _maxTerminalPathCacheCharacters,
  );

  /// Where the text before the cursor was last read from, when its line was
  /// long.
  CellAnchor? _terminalCommandStartAnchor;

  late final ProviderSubscription<bool> _sharedClipboardSubscription;
  late final ProviderSubscription<bool> _sharedClipboardLocalReadSubscription;
  late final ProviderSubscription<bool> _terminalWakeLockSubscription;
  late final ProviderSubscription<TerminalThemeSettings>
  _terminalThemeSettingsSubscription;
  late final ProviderSubscription<ThemeMode> _themeModeSubscription;
  late final ProviderSubscription<bool> _shellCompletionsSubscription;
  late final ProviderSubscription<bool> _muxSidebarExpandedSubscription;
  late final ProviderSubscription<bool> _showKeyboardToolbarSubscription;
  late final ProviderSubscription<Object?> _acpHandoffSubscription;
  EngagementTimer? _localClipboardSyncTimer;
  EngagementTimer? _remoteClipboardSyncTimer;
  Timer? _promptOutputImeResetTimer;
  Timer? _shellCompletionDebounceTimer;
  bool _isPollingRemoteClipboard = false;
  int _clipboardSyncGeneration = 0;

  /// The read of the host's clipboard that a touch started after a while with
  /// hardly any, while it runs.
  Future<void>? _remoteClipboardCatchUp;

  /// The [_clipboardSyncGeneration] of a [_remoteClipboardCatchUp] that
  /// finishes though the app is being left.
  int? _departingClipboardGeneration;
  bool _isPushingLocalClipboard = false;
  bool _remoteClipboardUnsupported = false;
  String? _lastObservedLocalClipboardText;
  String? _lastObservedRemoteClipboardText;
  String? _lastObservedRemoteClipboardSha256;

  void _setLastObservedRemoteClipboardText(String? text) {
    if (_lastObservedRemoteClipboardText == text) {
      return;
    }
    _lastObservedRemoteClipboardText = text;
    _lastObservedRemoteClipboardSha256 = text == null
        ? null
        : RemoteClipboardSyncService.computeTextHash(text);
  }

  DateTime? _recentLocalClipboardAt;
  bool _isTerminalSizeRefreshQueued = false;
  bool _pendingTerminalSizeRefreshForcesDisplayRefresh = false;
  bool _pendingTerminalSizeRefreshRevealsLatestOutput = false;
  bool _pendingTerminalSizeRefreshSuppressesMonkeyMuxResizeSync = false;
  bool _pendingTerminalSizeRefreshSuppressesAutoScroll = false;
  Timer? _monkeyMuxWindowRefreshFollowUpTimer;
  Timer? _monkeyMuxResizeRedrawFollowUpTimer;
  Timer? _appResumeTerminalMetricsSettleTimer;
  bool _isSettlingTerminalMetricsAfterAppResume = false;
  Timer? _monkeyMuxResizeSyncCooldownTimer;
  int _monkeyMuxHostGridReconcileAttempts = 0;
  int _monkeyMuxBlankPaneRecoveryAttempts = 0;
  bool _monkeyMuxResizeSyncInFlight = false;
  bool _monkeyMuxResizeSyncThrottled = false;
  bool _monkeyMuxResizeSyncPending = false;
  String? _lastMonkeyMuxUpgradeDeferredNotice;
  int? _monkeyMuxResizeSyncColumns;
  int? _monkeyMuxResizeSyncRows;
  Timer? _monkeyMuxPostRedrawDisplayRefreshTimer;
  final List<Timer> _monkeyMuxSettledRedrawDisplayRefreshTimers = <Timer>[];
  int _monkeyMuxSettledRedrawDisplayRefreshGeneration = 0;
  int _monkeyMuxRefreshAndResizeGeneration = 0;
  // Latched when a terminal theme *color* change (or a forced re-sync) needs
  // the MonkeyMux foreground TUI to be forced to fully repaint. Kept as instance
  // state rather than on a single refresh request so the obligation survives
  // that request being superseded/coalesced by a later same-theme refresh; it is
  // passed to MonkeyMux as the theme_changed `redraw` flag and cleared once that
  // flag has been delivered.
  bool _monkeyMuxForcedThemeRedrawPending = false;
  // Bumped every time a redraw obligation is (re)latched. The consumer captures
  // it before awaiting the refresh and only clears the latch if it is unchanged,
  // so a newer obligation latched during the await (e.g. a coalesced theme that
  // will be sent next) is not erased and still gets its redraw.
  int _monkeyMuxForcedThemeRedrawGeneration = 0;
  Timer? _muxWindowRefreshProbeTimer;
  Timer? _muxWindowRefreshSafetyNetTimer;
  DateTime? _lastMuxWindowChangeAt;
  // Debounced demand-driven Kitty image recovery. When the terminal redraws
  // placeholder cells for images the client never received (a bounded switch or
  // reconnect replay dropped them, and the app does not re-transmit), the ids
  // are collected here and re-requested from the MonkeyMux server. Ids already
  // asked for this window visit are tracked so a genuinely-gone image is not
  // requested on every output frame; the set resets on each window change.
  Timer? _missingImageRequestTimer;
  // Armed once when the debounce is first armed and not re-armed by later
  // output, so continuous output can only push the scan back until
  // [_missingImageRecoveryMaxWait] has elapsed.
  Timer? _missingImageRequestDeadlineTimer;
  final Set<int> _requestedMissingImageIds = <int>{};
  DateTime? _missingImageRecoveryRetryNotBefore;
  int _missingImageRecoveryRetryCount = 0;
  int _missingImageRecoveryGeneration = 0;
  bool _missingImageRecoveryInFlight = false;
  bool _missingImageRecoveryRescanPending = false;
  _MonkeyMuxResizeSyncKey? _lastMonkeyMuxResizeSync;
  final Set<_MonkeyMuxResizeSyncKey> _pendingMonkeyMuxResizeSyncs =
      <_MonkeyMuxResizeSyncKey>{};
  int _shellCompletionGeneration = 0;
  String? _shellCompletionPromptPrefix;
  ({String text, int cursorOffset})? _shellCompletionOptimisticSnapshot;

  /// The command lines the shell will show while it echoes the input behind
  /// the optimistic snapshot: the line it was seeded from, then one per input
  /// still unechoed. The snapshot is the last.
  var _shellCompletionOptimisticStates = <({String text, int cursorOffset})>[];

  /// Inputs the optimistic snapshot follows ahead of the shell before it gives
  /// up and reads the terminal.
  static const _maxShellCompletionOptimisticStates = 128;
  ShellCompletionInvocation? _shellCompletionSourceInvocation;
  List<ShellCompletionSuggestion> _shellCompletionSourceSuggestions =
      const <ShellCompletionSuggestion>[];
  ShellCompletionInvocation? _shellCompletionInvocation;
  List<ShellCompletionSuggestion> _shellCompletionSuggestions =
      const <ShellCompletionSuggestion>[];
  Rect? _shellCompletionAnchorGlobalRect;
  String? _shellCompletionInFlightRequestKey;
  bool _shellCompletionRefreshAfterInFlight = false;
  int _shellCompletionAnchorRetryCount = 0;

  bool _isExclusiveTerminalActionRunning(_TerminalExclusiveAction action) =>
      _exclusiveTerminalActions.contains(action);

  Future<void> _runExclusiveTerminalAction(
    _TerminalExclusiveAction action,
    Future<void> Function() run,
  ) async {
    if (_isExclusiveTerminalActionRunning(action)) {
      return;
    }

    setState(() => _exclusiveTerminalActions.add(action));
    try {
      await run();
    } finally {
      if (mounted) {
        setState(() => _exclusiveTerminalActions.remove(action));
      } else {
        _exclusiveTerminalActions.remove(action);
      }
    }
  }

  // Theme state
  Host? _host;
  // Sync can replace host startup settings while leaving a device-local
  // preset behind. It must not launch or override a project's directory.
  AgentLaunchPreset? _savedAgentPreset;
  AgentLaunchPreset? get _autoConnectAgentPreset =>
      _selectedProject == null ? _savedAgentPreset : null;
  bool _hasUnsupportedAutoConnectAgentPreset = false;
  bool _startClisInYoloMode = false;
  TerminalThemeData? _currentTheme;
  TerminalThemeData? _sessionThemeOverride;
  final Object _terminalAppThemeOverrideOwner = Object();
  late final TerminalAppThemeOverrideNotifier _terminalAppThemeOverrideNotifier;
  Brightness? _lastThemeDependencyBrightness;
  int _terminalThemeRefreshGeneration = 0;
  final Set<Timer> _terminalThemeRefreshTimers = <Timer>{};
  bool _isTmuxThemeRefreshRunning = false;
  _TmuxTerminalThemeRefreshRequest? _pendingTmuxThemeRefreshRequest;
  Timer? _tmuxWindowThemeRefreshDebounceTimer;
  _TmuxTerminalThemeRefreshRequest? _pendingTmuxWindowThemeRefreshRequest;
  bool _terminalThemeDependencyReloadQueued = false;
  bool _pendingTerminalThemeDependencyReload = false;
  bool _pendingTerminalThemeDependencyForceRemoteRefresh = false;
  String _pendingTerminalThemeDependencyReason = 'unknown';
  bool _terminalThemeRefreshRequiredAfterResume = false;
  // Guards the build-path theme application so the same theme is not pushed
  // to the session on every rebuild.  Cleared at connect-time so the safety-
  // net call in build() still fires once for each new connection.
  TerminalThemeData? _lastBuildAppliedTheme;

  // Cache the notifier for use in dispose
  ActiveSessionsNotifier? _sessionsNotifier;
  late final ConnectionViewers _openTerminals;
  int? _claimedConnectionId;
  VoidCallback? _releaseConnectionClaim;
  late final TmuxService _tmuxService;
  late final MonkeyMuxService _monkeyMuxService;
  late final MuxSessionEndHolds _muxSessionEndHolds;
  late final MonkeyMuxInstallerService _monkeyMuxInstallerService;
  late final Listenable _uploadProgressListenable;
  late final TerminalConnectionBackendService _terminalBackendService;
  late final DeviceDebugSessionRegistry _deviceDebugSessionRegistry;
  DeviceDebugSessionController? _deviceDebugController;
  int? _deviceDebugConnectionId;
  RemoteMuxBackend _activeMuxBackend = RemoteMuxBackend.tmux;
  AgentLaunchTool? _remoteMuxStartupTool;
  Timer? _agentUpdateCheckTimer;
  TmuxWindow? _activeTerminalMuxWindow;
  List<TmuxWindow> _terminalMuxWindows = const <TmuxWindow>[];
  int? _terminalOutdatedConnectionId;
  String? _terminalOutdatedSessionName;
  RemoteMuxBackend? _terminalOutdatedBackend;
  final Map<String, String> _terminalInstalledAgentVersions =
      <String, String>{};
  final _terminalBaselineTracker = TerminalAgentVersionBaselineTracker();
  String? _dismissedTerminalOutdatedOfferKey;
  ({
    int connectionId,
    String sessionName,
    RemoteMuxBackend backend,
    String windowStableKey,
  })?
  _restartingTerminalWindowTarget;
  StreamSubscription<({int connectionId, Map<String, String?> versions})>?
  _terminalInstalledVersionsSub;
  Timer? _terminalIdleOfferTimer;
  Timer? _terminalOutdatedRefreshTimer;

  static const _terminalOutdatedVersionRefreshInterval = Duration(minutes: 3);

  // Track whether the app is in the background so we can auto-reconnect
  // when it resumes if the OS killed the socket.
  bool _wasBackgrounded = false;
  bool _connectionLostWhileBackgrounded = false;

  /// The [_connectGeneration] that waits before it tries to reach the host
  /// again.
  int? _waitingConnectGeneration;

  /// Whether this connect brings back a connection that was lost while the app
  /// was away. What was on screen then stays there meanwhile.
  bool _isAutomaticReconnect = false;

  /// Whether the window bar was there, so that its space stays free until it is
  /// known whether the bar comes back. The text would move otherwise.
  bool _keepsBarSpace = false;

  bool _hasBarSpace(SshConnectionState connectionState) {
    final isConnected = connectionState == SshConnectionState.connected;
    return _showTmuxBar &&
        (_isTmuxActive && isConnected ||
            _keepsBarSpace && _error == null && (_isConnecting || isConnected));
  }

  /// The chat or the terminal that is on screen, if one of them is.
  AcpSessionKey? _shownChat;
  Terminal? _shownTerminal;

  /// The [_pendingInitialTarget] that [_shownChat] is the chat of, if this
  /// connect opens it from a notification.
  Object? _notificationChatTarget;

  /// What the connect opens, once the host has named its windows.
  Object get _pendingInitialTarget => (
    _pendingInitialNativeAcpSessionKey,
    _pendingInitialNativeAcpBridgeId,
    _pendingInitialNativeAcpSessionRef,
    _pendingInitialTmuxWindowTarget,
  );

  /// Whether a connect goes on that returns to what is on screen. The user may
  /// have chosen another window meanwhile.
  bool get _returnsToShownView =>
      (_isAutomaticReconnect || _notificationChatTarget != null) &&
      (_isConnecting || _initialMonkeyMuxWindowWait != null) &&
      (_pendingInitialTarget ==
              (_notificationChatTarget ?? (_shownChat, null, null, null)) ||
          // The chat can be open again before the shell is.
          _isConnecting &&
              _pendingInitialTarget == (null, null, null, null) &&
              _activeNativeAcpSessionKey == _shownChat);

  bool get _returnsToShownChat => _shownChat != null && _returnsToShownView;

  bool get _returnsToShownTerminal =>
      _shownTerminal != null && _returnsToShownView;

  /// Whether the terminal on screen is still the one from before a reconnect,
  /// so that its rows are not those of [_terminal].
  bool get _showsOldTerminal =>
      _shownTerminal != null && _shownTerminal != _terminal;

  bool get _showsChat =>
      _activeNativeAcpSessionKey != null || _returnsToShownChat;

  /// Whether this screen's session ended through [_disconnect] rather than
  /// a dropped connection or an error.
  bool _sessionEndedCleanly = false;
  int? _suppressNextAutomaticReconnectConnectionId;
  int? _suppressRemoteMuxDetectionConnectionId;
  ({
    int connectionId,
    String sessionName,
    String command,
    String name,
    String? workingDirectory,
    AgentLaunchPreset? worktreePreset,
  })?
  _pendingPresetAgentWindow;

  /// Whether the launch confirmed through [TerminalScreen.startPresetAgent]
  /// is still owed. The first auto-connect that runs the preset spends it,
  /// so a reconnect or a retry never starts the agent a second time.
  late bool _confirmedPresetLaunchPending = widget.startPresetAgent;
  int? _forwardingApproval;
  int? _forwardingOffer;
  bool _restoreKeyboardAfterAppResume = false;
  final GlobalKey _terminalOverflowMenuButtonKey = GlobalKey();
  double? _terminalOverflowMenuAnchorTopCache;
  bool _terminalOverflowMenuAnchorTopUpdateScheduled = false;
  final Map<String, String> _lastAndroidPredictiveBackDiagnosticsKeys =
      <String, String>{};
  String? _lastAndroidTerminalContentDiagnosticsKey;
  bool _androidPredictiveBackPostFrameDiagnosticsQueued = false;

  bool get _isMobilePlatform =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  bool get _isAndroidPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  void _queueAndroidPredictiveBackPostFrameDiagnostics(BuildContext context) {
    if (!_isAndroidPlatform ||
        !DiagnosticsLogService.instance.enabled ||
        _androidPredictiveBackPostFrameDiagnosticsQueued) {
      return;
    }
    _androidPredictiveBackPostFrameDiagnosticsQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _androidPredictiveBackPostFrameDiagnosticsQueued = false;
      if (!mounted || !context.mounted) {
        return;
      }
      _logAndroidPredictiveBackDiagnostics(
        context,
        phase: 'post_frame',
        includeGestureEnabled: true,
      );
    });
  }

  void _logAndroidPredictiveBackDiagnostics(
    BuildContext context, {
    required String phase,
    bool? didPop,
    bool includeGestureEnabled = false,
  }) {
    final diagnostics = DiagnosticsLogService.instance;
    if (!_isAndroidPlatform || !diagnostics.enabled) {
      return;
    }
    final route = ModalRoute.of(context);
    final navigator = Navigator.maybeOf(context);
    final animation = route?.animation;
    final animationValue = animation?.value;
    final fields = <String, Object?>{
      'phase': phase,
      'routePopGestureInProgress': route?.popGestureInProgress,
      if (includeGestureEnabled)
        'routePopGestureEnabled': route?.popGestureEnabled,
      'routeIsCurrent': route?.isCurrent,
      'routeCanPop': route?.canPop,
      'routePopDisposition': route?.popDisposition,
      'navigatorUserGestureInProgress': navigator?.userGestureInProgress,
      'navigatorCanPop': navigator?.canPop(),
      'animationStatus': animation?.status,
      if (animationValue case final animationValue?)
        'animationPermille': (animationValue * 1000).round(),
      if (animationValue case final animationValue?)
        'animationBucket': (animationValue * 20).round(),
      'tmuxBarExpanded': _isTmuxBarExpanded,
      'keyboardVisible': MediaQuery.viewInsetsOf(context).bottom > 0,
      'terminalViewMounted': _terminalViewKey.currentState != null,
    };
    if (didPop != null) {
      fields['didPop'] = didPop;
    }
    final key = fields.entries
        .map((entry) => '${entry.key}:${entry.value}')
        .join('|');
    if (key == _lastAndroidPredictiveBackDiagnosticsKeys[phase]) {
      return;
    }
    _lastAndroidPredictiveBackDiagnosticsKeys[phase] = key;
    diagnostics.debug('android.back', 'terminal_route_state', fields: fields);
  }

  void _logAndroidTerminalContentDiagnostics(
    BuildContext context, {
    required String branch,
    required SshConnectionState connectionState,
    required bool showsDisconnectedOverlay,
    required bool hasOverlayMessage,
    required bool isMobile,
  }) {
    final diagnostics = DiagnosticsLogService.instance;
    if (!_isAndroidPlatform || !diagnostics.enabled) {
      return;
    }
    final route = ModalRoute.of(context);
    final navigator = Navigator.maybeOf(context);
    final animation = route?.animation;
    final animationValue = animation?.value;
    final fields = <String, Object?>{
      'branch': branch,
      'isConnecting': _isConnecting,
      'hasConnectionId': _connectionId != null,
      'connectionState': connectionState,
      'hasOverlayMessage': hasOverlayMessage,
      'showsDisconnectedOverlay': showsDisconnectedOverlay,
      'hasShell': _shell != null,
      'isTmuxActive': _isTmuxActive,
      'isMobile': isMobile,
      'routePopGestureInProgress': route?.popGestureInProgress,
      'routeIsCurrent': route?.isCurrent,
      'navigatorUserGestureInProgress': navigator?.userGestureInProgress,
      'animationStatus': animation?.status,
      if (animationValue case final animationValue?)
        'animationBucket': (animationValue * 20).round(),
      'terminalViewMounted': _terminalViewKey.currentState != null,
    };
    final key = fields.entries
        .map((entry) => '${entry.key}:${entry.value}')
        .join('|');
    if (key == _lastAndroidTerminalContentDiagnosticsKey) {
      return;
    }
    _lastAndroidTerminalContentDiagnosticsKey = key;
    diagnostics.debug('android.back', 'terminal_content_state', fields: fields);
  }

  bool get _hasActiveSystemSelection {
    final selection = _terminalController.selection;
    return selection != null && !selection.isCollapsed;
  }

  bool get _isTerminalOutputFollowPaused =>
      _terminalOutputPauseTouchPointers.isNotEmpty || _hasActiveSystemSelection;

  bool get _terminalLiveOutputAutoScrollEnabled =>
      _shouldFollowLiveOutput && !_isTerminalOutputFollowPaused;

  Iterable<TmuxWindow>? get _currentTmuxWindowsSnapshot =>
      _tmuxBarKey.currentState?.currentWindowsSnapshot;

  bool? get _activeWindowReportsMouseWheel =>
      resolveTmuxBarActiveWindowReportsMouseWheel(_currentTmuxWindowsSnapshot);

  bool? get _activeWindowMouseReportSgr =>
      resolveTmuxBarActiveWindowMouseReportSgr(_currentTmuxWindowsSnapshot);

  bool get _terminalReportsMouseWheelForScroll =>
      terminalReportsMouseWheelForScroll(
        localTerminalReportsMouseWheel: _terminalReportsMouseWheel,
        activeWindowReportsMouseWheel: _activeWindowReportsMouseWheel,
      );

  bool get _routesTouchScrollToTerminal => shouldRouteTouchScrollToTerminal(
    isMobile: _isMobilePlatform,
    isUsingAltBuffer: _isUsingAltBuffer,
    terminalReportsMouseWheel: _terminalReportsMouseWheelForScroll,
    isAgentToolActive: _isAgentToolActive,
  );

  bool get _isAgentToolActive {
    final windows = _currentTmuxWindowsSnapshot;
    return isAgentToolActiveForTerminalScroll(
      activeWindowTool: resolveTmuxBarActiveWindowTool(windows),
      startupTool: _remoteMuxStartupTool,
      hasWindowSnapshot: windows != null,
      currentCommand: _tmuxCurrentCommand,
      isUsingAltBuffer: _isUsingAltBuffer,
      terminalReportsMouseWheel: _terminalReportsMouseWheelForScroll,
      bracketedPasteMode:
          resolveTmuxBarActiveWindowBracketedPasteMode(windows) ??
          _terminal.bracketedPasteMode,
    );
  }

  bool get _forceSgrTouchScroll => shouldForceSgrTouchScroll(
    activeWindowReportsMouseWheel: _activeWindowReportsMouseWheel,
    activeWindowMouseReportSgr: _activeWindowMouseReportSgr,
  );

  double? _terminalOverflowMenuMaxHeight({
    required BuildContext context,
    required bool isMobilePlatform,
  }) {
    final mediaQuery = MediaQuery.of(context);
    // Reading paint geometry (localToGlobal) during build throws while an
    // ancestor route transform has not been laid out yet, which happens during
    // the Android predictive-back transition. Use the value cached after the
    // previous frame's layout instead, and refresh it from a post-frame
    // callback when it is actually needed (mobile + keyboard visible).
    if (isMobilePlatform && mediaQuery.viewInsets.bottom > 0) {
      _scheduleTerminalOverflowMenuAnchorTopUpdate(context);
    }
    return resolveTerminalOverflowMenuMaxHeight(
      mediaQuery: mediaQuery,
      isMobilePlatform: isMobilePlatform,
      anchorTop: _terminalOverflowMenuAnchorTopCache,
    );
  }

  EdgeInsetsGeometry _terminalOverflowMenuReservedPadding({
    required BuildContext context,
    required bool isMobilePlatform,
  }) {
    final mediaQuery = MediaQuery.of(context);
    return EdgeInsets.only(
      left: _terminalOverflowMenuScreenPadding,
      top: _terminalOverflowMenuScreenPadding,
      right: _terminalOverflowMenuScreenPadding,
      bottom:
          _terminalOverflowMenuScreenPadding +
          (isMobilePlatform ? mediaQuery.viewInsets.bottom : 0),
    );
  }

  void _scheduleTerminalOverflowMenuAnchorTopUpdate(BuildContext context) {
    if (_terminalOverflowMenuAnchorTopUpdateScheduled) {
      return;
    }
    _terminalOverflowMenuAnchorTopUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _terminalOverflowMenuAnchorTopUpdateScheduled = false;
      if (!mounted) {
        return;
      }
      final next = _terminalOverflowMenuAnchorTop(context);
      if (next != _terminalOverflowMenuAnchorTopCache) {
        setState(() => _terminalOverflowMenuAnchorTopCache = next);
      }
    });
  }

  double? _terminalOverflowMenuAnchorTop(BuildContext context) {
    final anchorContext = _terminalOverflowMenuButtonKey.currentContext;
    if (anchorContext == null) {
      return null;
    }
    final anchorRenderObject = anchorContext.findRenderObject();
    final overlayRenderObject = Navigator.of(context).overlay?.context
        .findRenderObject();
    if (anchorRenderObject is! RenderBox ||
        overlayRenderObject is! RenderBox ||
        !anchorRenderObject.attached ||
        !overlayRenderObject.attached ||
        !anchorRenderObject.hasSize ||
        !overlayRenderObject.hasSize) {
      return null;
    }

    return anchorRenderObject
        .localToGlobal(Offset.zero, ancestor: overlayRenderObject)
        .dy;
  }

  Widget _terminalOverflowMenuItem({
    required BuildContext context,
    required IconData icon,
    required String label,
    required String action,
    bool enabled = true,
    bool destructive = false,
    bool showStatusDot = false,
    bool showProBadge = false,
    String? subtitle,
  }) => MenuItemButton(
    style: TerminalMenuStyles.overflowItemButtonStyle(
      context,
      destructive: destructive,
    ),
    leadingIcon: Semantics(
      label: showStatusDot ? 'Agent updates available' : null,
      child: Badge(
        key: ValueKey('$action-updates-dot'),
        isLabelVisible: showStatusDot,
        backgroundColor: Theme.of(context).colorScheme.primary,
        smallSize: 8,
        child: Icon(icon, size: TerminalMenuStyles.iconSize),
      ),
    ),
    trailingIcon: showProBadge ? const PremiumBadge() : null,
    onPressed: enabled ? () => unawaited(_handleMenuAction(action)) : null,
    child: subtitle == null || subtitle.trim().isEmpty
        ? Text(label)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
            ],
          ),
  );

  /// A menu entry standing in for a bar control the system vertical bar had
  /// no room for; it does what [button] does.
  Widget _terminalRailOverflowMenuItem({
    required BuildContext context,
    required IconButton button,
    required IconData icon,
    required String label,
  }) => MenuItemButton(
    style: TerminalMenuStyles.overflowItemButtonStyle(context),
    leadingIcon: Icon(icon, size: TerminalMenuStyles.iconSize),
    onPressed: button.onPressed,
    child: Text(label),
  );

  Widget _terminalOverflowSwitchMenuItem({
    required BuildContext context,
    required IconData icon,
    required String label,
    required bool value,
    required bool loading,
    required String action,
    bool enabled = true,
  }) => Semantics(
    toggled: value,
    child: MenuItemButton(
      style: TerminalMenuStyles.overflowItemButtonStyle(context),
      leadingIcon: Icon(icon, size: TerminalMenuStyles.iconSize),
      trailingIcon: loading
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          // The switch is a visual affordance only; the menu item owns both the
          // activation and the toggled state exposed to assistive technology.
          : ExcludeSemantics(
              child: IgnorePointer(
                child: SizedBox(
                  width: 40,
                  height: 24,
                  child: FittedBox(
                    child: Switch(
                      value: value,
                      onChanged: enabled ? (_) {} : null,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ),
              ),
            ),
      onPressed: enabled && !loading
          ? () => unawaited(_handleMenuAction(action))
          : null,
      child: Text(label),
    ),
  );

  DeviceDebugSessionController? _deviceDebugControllerFor(SshSession? session) {
    if (session == null) {
      _deviceDebugController?.removeListener(_handleDeviceDebugStateChanged);
      _deviceDebugController = null;
      _deviceDebugConnectionId = null;
      return null;
    }
    if (_deviceDebugConnectionId == session.connectionId &&
        _deviceDebugController != null) {
      return _deviceDebugController;
    }
    _deviceDebugController?.removeListener(_handleDeviceDebugStateChanged);
    final controller = _deviceDebugSessionRegistry.controllerFor(session)
      ..addListener(_handleDeviceDebugStateChanged);
    _deviceDebugController = controller;
    _deviceDebugConnectionId = session.connectionId;
    return controller;
  }

  void _handleDeviceDebugStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _toggleDeviceDebug() async {
    final session = _activeSession();
    final controller = _deviceDebugControllerFor(session);
    if (controller == null) {
      return;
    }
    if (controller.state.isActive) {
      await controller.stop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Device debugging turned off')),
        );
      }
      return;
    }
    await showDeviceDebugSheet(context: context, controller: controller);
  }

  Widget _terminalOverflowCheckboxMenuItem({
    required BuildContext context,
    required String label,
    required bool checked,
    required String action,
  }) => CheckboxMenuButton(
    style: TerminalMenuStyles.overflowItemButtonStyle(context),
    value: checked,
    onChanged: (_) => unawaited(_handleMenuAction(action)),
    child: Text(label),
  );

  Widget _terminalOverflowSubmenuButton({
    required BuildContext context,
    required bool isMobile,
    required IconData icon,
    required String label,
    required List<Widget> menuChildren,
  }) => TerminalOverflowSubmenuButton(
    icon: icon,
    label: label,
    maxHeight: _terminalOverflowMenuMaxHeight(
      context: context,
      isMobilePlatform: isMobile,
    ),
    menuChildren: menuChildren,
  );

  Widget _terminalOverflowMenuDivider(BuildContext context) =>
      TerminalMenuStyles.sectionDivider(context);

  List<Widget> _terminalPastingMenuItems(BuildContext context) => [
    _terminalOverflowMenuItem(
      context: context,
      icon: Icons.paste_rounded,
      label: 'Paste',
      action: 'paste',
    ),
    _terminalOverflowMenuItem(
      context: context,
      icon: Icons.perm_media_outlined,
      label: 'Paste media',
      action: 'paste_media',
    ),
    _terminalOverflowMenuItem(
      context: context,
      icon: Icons.attach_file_rounded,
      label: 'Paste files',
      action: 'paste_file',
    ),
  ];

  /// Rows for past commands and what they printed. They share a submenu unless
  /// exporting is all there is.
  List<Widget> _terminalOutputMenuItems({
    required BuildContext context,
    required bool isMobile,
    required int commandMarkCount,
  }) {
    final hasDirectory = _workingDirectoryPath != null;
    final items = <Widget>[
      if (commandMarkCount > 0) ...[
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.terminal_rounded,
          label: 'Last command',
          action: 'last_command',
        ),
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.view_list_rounded,
          label: commandMarkCount == 1
              ? 'Command blocks'
              : 'Command blocks ($commandMarkCount)',
          action: 'command_blocks',
        ),
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.history_rounded,
          label: commandMarkCount == 1
              ? 'Previous command'
              : 'Previous command ($commandMarkCount)',
          action: 'previous_command',
        ),
        _terminalOverflowMenuDivider(context),
      ],
      if (hasDirectory)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.folder_copy_outlined,
          label: 'Copy current directory',
          action: 'copy_working_directory',
        ),
      _terminalOverflowMenuItem(
        context: context,
        icon: terminalScrollbackExportIcon(defaultTargetPlatform),
        label: 'Export scrollback',
        action: 'export_scrollback',
      ),
    ];
    if (commandMarkCount == 0 && !hasDirectory) return items;
    return [
      _terminalOverflowSubmenuButton(
        context: context,
        isMobile: isMobile,
        icon: Icons.history_rounded,
        label: 'History',
        menuChildren: items,
      ),
    ];
  }

  TmuxWindow? _nativeAcpMuxWindowForBridge(String? bridgeId) {
    final normalized = bridgeId?.trim();
    if (normalized == null || normalized.isEmpty) return null;
    for (final window in _terminalMuxWindows) {
      if (window.nativeAcpBridgeId == normalized) {
        return window;
      }
    }
    return null;
  }

  /// Whether [window] is currently displaying the exact ACP session [key]
  /// (forked conversations share a bridgeId, so matching bridge alone is not
  /// sufficient to borrow a window's reported worktree paths).
  bool _muxWindowMatchesNativeAcpSession(
    TmuxWindow? window,
    AcpSessionKey key,
  ) {
    if (window == null) return false;
    final windowSessionId = window.nativeAcpSessionId?.trim();
    final keySessionId = key.acpSessionId.trim();
    if (windowSessionId == null ||
        windowSessionId.isEmpty ||
        keySessionId.isEmpty) {
      return false;
    }
    return windowSessionId == keySessionId;
  }

  TmuxWindow? get _activeNativeAcpMuxWindow =>
      _nativeAcpMuxWindowForBridge(_activeNativeAcpSessionKey?.bridgeId);

  bool get _serverSupportsWindowPromoteDemote {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) return false;
    final session = _activeSession();
    final sessionName = _tmuxSessionName ?? session?.remoteMuxSessionName;
    if (session == null || sessionName == null || sessionName.trim().isEmpty) {
      return false;
    }
    return _monkeyMuxService.supportsWindowPromoteDemote(
      session,
      sessionName.trim(),
    );
  }

  TerminalPromoteEligibility get _activeTerminalPromoteEligibility {
    final session = _activeSession();
    final window = _activeTerminalMuxWindow;
    if (session == null || window == null) {
      return const TerminalPromoteEligibility.hidden();
    }
    return evaluateTerminalPromoteEligibility(
      window: window,
      isMonkeyMux: _activeMuxBackend == RemoteMuxBackend.monkeyMux,
      serverSupportsPromoteDemote: _serverSupportsWindowPromoteDemote,
    );
  }

  TerminalDemoteEligibility get _activeNativeDemoteEligibility {
    final window = _activeNativeAcpMuxWindow;
    if (window == null) {
      return const TerminalDemoteEligibility.hidden();
    }
    return evaluateTerminalDemoteEligibility(
      window: window,
      session: _activeNativeAcpSessionState,
      isMonkeyMux: _activeMuxBackend == RemoteMuxBackend.monkeyMux,
      serverSupportsPromoteDemote: _serverSupportsWindowPromoteDemote,
    );
  }

  List<Widget> _terminalNativeChatMenuItems({
    required BuildContext context,
    required bool isMobile,
  }) {
    final sessionState = _activeNativeAcpSessionState;
    final demoteEligibility = _activeNativeDemoteEligibility;
    final lifecycleItems = <Widget>[
      if (demoteEligibility.showAction)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.terminal_rounded,
          label: 'Drop to Terminal',
          action: 'drop_to_terminal',
          enabled: demoteEligibility.canDemote,
          subtitle: demoteEligibility.canDemote
              ? null
              : demoteEligibility.disabledReason,
        ),
      if (_activeNativeAcpSessionResumesStoredSessions)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.history,
          label: 'Resume session',
          action: 'resume_chat',
        ),
      if (sessionState != null &&
          sessionState.isLive &&
          sessionState.status == AcpConnectionStatus.ready &&
          sessionState.remoteWriter == null &&
          !sessionState.queuesPromptsDuringSetup &&
          isNativeAcpSessionResumableForRestart(sessionState))
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.restart_alt_rounded,
          label: 'Restart session',
          action: 'restart_chat',
        ),
      if ((sessionState?.isLive ?? false) &&
          (sessionState?.capabilities.session.title ?? false))
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.drive_file_rename_outline,
          label: 'Rename session',
          action: 'rename_chat',
        ),
      if (sessionState?.capabilities.session.fork ?? false)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.call_split,
          label: 'Fork session',
          action: 'fork_chat',
        ),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.adaptive.share,
        label: 'Export chat',
        action: 'export_chat',
      ),
    ];
    final sessionNeedsSignIn =
        sessionState != null &&
        (sessionState.status == AcpConnectionStatus.authenticationRequired ||
            sessionState.authStatus?.state == AcpAuthState.unauthenticated ||
            (sessionState.error?.kind.requiresAuthentication ?? false));
    final canRefreshAuth =
        (sessionState?.isLive ?? false) &&
        ((sessionState?.capabilities.auth.status ?? false) ||
            sessionNeedsSignIn);
    final refreshAuthItem = canRefreshAuth
        ? _terminalOverflowMenuItem(
            context: context,
            icon: Icons.refresh,
            label: 'Refresh sign-in status',
            action: 'refresh_auth_chat',
          )
        : null;
    final canSignOut =
        (sessionState?.isLive ?? false) &&
        (sessionState?.capabilities.auth.logout ?? false);
    final signOutItem = canSignOut
        ? _terminalOverflowMenuItem(
            context: context,
            icon: Icons.logout,
            label: 'Sign out of ${sessionState!.providerLabel}',
            action: 'sign_out_chat',
            destructive: true,
          )
        : null;
    final submenuRefreshAuthItem = sessionNeedsSignIn ? null : refreshAuthItem;
    final totalLifecycleCount =
        lifecycleItems.length +
        (submenuRefreshAuthItem == null ? 0 : 1) +
        (signOutItem == null ? 0 : 1);

    return [
      if (sessionState != null &&
          (!sessionState.isLive ||
              sessionState.status == AcpConnectionStatus.reconnecting))
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.refresh,
          label: 'Reconnect agent',
          action: 'reconnect_chat',
        ),
      if (sessionNeedsSignIn && refreshAuthItem != null) refreshAuthItem,
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.search_rounded,
        label: 'Search chat',
        action: 'search_chat',
      ),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.checklist_rounded,
        label: 'Tasks',
        action: 'tasks_chat',
      ),
      if (_activeWindowLinkedArtifacts.isNotEmpty)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.link_rounded,
          label: 'Linked artifacts (${_activeWindowLinkedArtifacts.length})',
          action: 'linked_artifacts',
        ),
      if (sessionState?.status == AcpConnectionStatus.ready)
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.tune,
          label: 'Session settings',
          action: 'session_settings_chat',
        ),
      if (sessionState?.status == AcpConnectionStatus.ready &&
          (sessionState?.capabilities.providers ?? false))
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.hub_outlined,
          label: 'Model providers',
          action: 'model_providers_chat',
        ),
      if (totalLifecycleCount >= 2)
        _terminalOverflowSubmenuButton(
          context: context,
          isMobile: isMobile,
          icon: Icons.history,
          label: 'Manage session',
          menuChildren: [
            ...lifecycleItems,
            if (lifecycleItems.isNotEmpty &&
                (submenuRefreshAuthItem != null || signOutItem != null))
              _terminalOverflowMenuDivider(context),
            ?submenuRefreshAuthItem,
            ?signOutItem,
          ],
        )
      else ...[
        ...lifecycleItems,
        ?submenuRefreshAuthItem,
        ?signOutItem,
      ],
    ];
  }

  List<Widget> _terminalOptionsMenuItems({
    required BuildContext context,
    required bool hasTerminalInfo,
    required bool isMobile,
    required bool nativeAgentActive,
    required bool isConnected,
  }) {
    final inputItems = <Widget>[
      if (!nativeAgentActive && isMobile)
        _terminalOverflowCheckboxMenuItem(
          context: context,
          label: 'Tap to show keyboard',
          checked: ref.read(tapToShowKeyboardNotifierProvider),
          action: 'toggle_tap_keyboard',
        ),
      if (!nativeAgentActive)
        _terminalOverflowCheckboxMenuItem(
          context: context,
          label: 'Shell completion popups',
          checked: _shellCompletionsEnabled,
          action: 'toggle_shell_completions',
        ),
    ];
    final reloadState = _forceMonkeyMuxReloadMenuState;

    return [
      TerminalMenuStyles.sectionHeader(context, 'display', first: true),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.palette_outlined,
        label: 'Change theme',
        action: 'change_theme',
      ),
      if (!nativeAgentActive && hasTerminalInfo)
        _terminalOverflowMenuItem(
          context: context,
          icon: _showsTerminalMetadata
              ? Icons.info_outlined
              : Icons.info_outline_rounded,
          label: _showsTerminalMetadata
              ? 'Hide terminal info'
              : 'Show terminal info',
          action: 'toggle_terminal_info',
        ),
      if (_isTmuxActive)
        _terminalOverflowMenuItem(
          context: context,
          icon: _showTmuxBar ? Icons.window_outlined : Icons.window_rounded,
          label: _showTmuxBar ? 'Hide tmux bar' : 'Show tmux bar',
          action: 'toggle_tmux_bar',
        ),
      if (_isTmuxActive && _activeMuxBackend == RemoteMuxBackend.monkeyMux) ...[
        _terminalOverflowCheckboxMenuItem(
          context: context,
          label: 'Linked artifact pills',
          checked: ref.read(showLinkedArtifactPillsNotifierProvider),
          action: 'toggle_linked_artifact_pills',
        ),
        const AgentUsageRingsMenuItem(),
      ],
      if (inputItems.isNotEmpty) ...[
        _terminalOverflowMenuDivider(context),
        TerminalMenuStyles.sectionHeader(context, 'input'),
        ...inputItems,
      ],
      _terminalOverflowMenuDivider(context),
      TerminalMenuStyles.sectionHeader(context, 'agents'),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.edit_note_rounded,
        label: 'Custom instructions',
        action: 'custom_instructions',
        enabled: isConnected,
      ),
      if (reloadState.visible) ...[
        _terminalOverflowMenuDivider(context),
        TerminalMenuStyles.sectionHeader(context, 'recovery'),
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.restart_alt_rounded,
          label: 'Force MonkeyMux reload',
          action: 'force_monkeymux_reload',
          enabled: reloadState.enabled,
        ),
      ],
    ];
  }

  String? get _windowTitle => _observedSession?.windowTitle;

  SshSession? get _observedSession => _sessionController.observedSession;

  String? get _iconName => _observedSession?.iconName;

  Uri? get _workingDirectory => _observedSession?.workingDirectory;

  String? get _liveWorkingDirectoryPath =>
      resolveTerminalWorkingDirectoryPath(_workingDirectory);

  String? get _workingDirectoryLabel =>
      formatTerminalWorkingDirectoryLabel(_workingDirectory);

  String? get _workingDirectoryPath =>
      _liveWorkingDirectoryPath ?? _tmuxWorkingDirectory;

  String get _clipboardUploadDirectoryDisplay =>
      remoteClipboardUploadDirectoryDisplayFor(
        windows: _activeSession()?.remoteIsWindows ?? false,
      );

  TerminalShellStatus? get _shellStatus => _observedSession?.shellStatus;

  int? get _lastExitCode => _observedSession?.lastExitCode;

  TerminalProgramStatus? get _programStatus => _observedSession?.programStatus;

  /// Work a program reported through OSC 7501, otherwise OSC 9;4 progress.
  /// Any OSC 7501 status replaces OSC 9;4, including one without a bar, and
  /// so does a program that speaks OSC 7501 but reports nothing right now.
  TerminalProgress? get _terminalProgress {
    final session = _observedSession;
    final status = session?.programStatus;
    if (status != null) return status.terminalProgress;
    return (session?.programStatusReporter ?? false)
        ? null
        : session?.terminalProgress;
  }

  bool get _shouldReviewTerminalCommandInsertion =>
      shouldReviewTerminalCommandInsertion(
        shellStatus: _shellStatus,
        isUsingAltBuffer: _isUsingAltBuffer,
      );

  /// Whether a shell prompt owns the input line. A mux window can run an
  /// agent without a shell reporting it as a running command.
  bool get _isTerminalShellPromptActive =>
      _shouldReviewTerminalCommandInsertion && !_isAgentToolActive;

  String _terminalCommandAfterInsertion(String insertedText) {
    final snapshot = _buildWrappedTerminalCommandSnapshot(wholeLine: true);
    if (snapshot == null) {
      return insertedText;
    }
    return applyTerminalCursorInsertion(
      currentText: snapshot.text,
      cursorOffset: snapshot.cursorOffset,
      insertedText: insertedText,
    );
  }

  String _terminalCommandAfterInputDelta(
    ({int deletedCount, String appendedText}) delta,
    String fallbackText,
  ) {
    final snapshot = _buildWrappedTerminalCommandSnapshot(wholeLine: true);
    if (snapshot == null) {
      return fallbackText;
    }

    return applyTerminalInputDelta(
      currentText: snapshot.text,
      cursorOffset: snapshot.cursorOffset,
      deletedCount: delta.deletedCount,
      appendedText: delta.appendedText,
    );
  }

  bool _sameTerminalCommandReview(
    TerminalCommandReview previous,
    TerminalCommandReview next,
  ) =>
      previous.command == next.command &&
      previous.bracketedPasteModeEnabled == next.bracketedPasteModeEnabled &&
      listEquals(previous.reasons, next.reasons);

  Future<bool> _confirmTerminalInsertionIfNeeded({
    required String insertedText,
    required TerminalCommandReview Function(String commandText) buildReview,
    required String title,
    required String Function(TerminalCommandReview review) messageBuilder,
    required String confirmLabel,
    ValueChanged<TerminalCommandReview>? onReviewShown,
    IncomingShareScope? share,
  }) async {
    while (mounted) {
      final review = buildReview(_terminalCommandAfterInsertion(insertedText));
      if (share == null && !review.requiresReview) {
        return true;
      }

      onReviewShown?.call(review);
      final shouldInsert = await _confirmCommandInsertion(
        title: title,
        message: messageBuilder(review),
        confirmLabel: confirmLabel,
        review: review,
        share: share,
      );
      if (!mounted || !shouldInsert) {
        return false;
      }

      final latestReview = buildReview(
        _terminalCommandAfterInsertion(insertedText),
      );
      if (_sameTerminalCommandReview(review, latestReview)) {
        return true;
      }
    }

    return false;
  }

  void _updateState(VoidCallback fn) => setState(fn);

  @override
  void initState() {
    super.initState();
    DiagnosticsLogService.instance.info(
      'terminal.screen',
      'init',
      fields: {
        'hostId': widget.hostId,
        'hasConnectionId': widget.connectionId != null,
        'hasInitialTmuxSession': widget.initialTmuxSessionName != null,
        'hasInitialTmuxWindow': widget.initialTmuxWindowIndex != null,
        'hasInitialNativeAcpTarget':
            widget.initialNativeAcpSessionKey != null ||
            widget.initialNativeAcpBridgeId != null,
      },
    );
    // The extra-keys Ctrl turns Enter into send in the native composer, the
    // way Ctrl+Enter does on a hardware keyboard.
    _nativeComposerFocusController
      ..keyboardToolbarController = _toolbarController
      ..isSendModifierArmed = (() => _toolbarController.isCtrlActive)
      ..consumeSendModifier = _toolbarController.consumeOneShot
      // The keyboard button follows the composer's focus, which a hardware
      // keyboard or Android's Back can change without moving the inset.
      ..onFocusChanged = _handleTerminalKeyboardVisibilityChanged;
    _tmuxService = ref.read(tmuxServiceProvider);
    _monkeyMuxService = ref.read(monkeyMuxServiceProvider);
    _muxWindowStates = ref
        .read(monkeyMuxSessionWindowStatesProvider)
        .listen(_handleRemoteNativeWindowClose);
    _muxSessionEndHolds = ref.read(muxSessionEndHoldsProvider);
    _monkeyMuxInstallerService = ref.read(monkeyMuxInstallerServiceProvider);
    // Subscribing registers the service and prevents Riverpod 3 from pausing
    // its host-feature listener while the terminal is open, so live chats learn
    // immediately when a host's handoff setting changes.
    _acpHandoffSubscription = ref.listenManual<Object?>(
      acpHandoffServiceProvider,
      (_, _) {},
    );
    _uploadProgressListenable = Listenable.merge([
      _pasteUploadProgress,
      _monkeyMuxInstallerService.uploadProgress,
    ]);
    _terminalBackendService = ref.read(
      terminalConnectionBackendServiceProvider,
    );
    _deviceDebugSessionRegistry = ref.read(deviceDebugSessionServiceProvider);
    _stickySidebarExpanded = ref.read(muxSidebarExpandedNotifierProvider);
    _isTmuxSidebarExpanded =
        widget.initiallyExpandTmuxWindows || _stickySidebarExpanded;
    _isTmuxOverlayExpanded = widget.initiallyExpandTmuxWindows;
    _muxSidebarExpandedSubscription = ref.listenManual<bool>(
      muxSidebarExpandedNotifierProvider,
      (previous, next) {
        _stickySidebarExpanded = next;
        if (!mounted || _isTmuxSidebarExpanded == next) {
          return;
        }
        setState(() {
          _isTmuxSidebarExpanded = next;
        });
        if (_isTmuxBarSidebar) {
          _tmuxBarKey.currentState?.setExpandedForSidebarSync(next);
        }
      },
    );
    _showKeyboardToolbar = ref.read(showKeyboardToolbarNotifierProvider);
    _showKeyboardToolbarSubscription = ref.listenManual<bool>(
      showKeyboardToolbarNotifierProvider,
      (previous, next) {
        if (!mounted || _showKeyboardToolbar == next) {
          return;
        }
        setState(() {
          _showKeyboardToolbar = next;
        });
      },
    );
    _pendingInitialTmuxWindowTarget = _buildInitialTmuxWindowTarget(widget);
    _pendingInitialNativeAcpSessionKey = widget.initialNativeAcpSessionKey;
    _pendingNativeTargetFromNotification = widget.openedFromNotification;
    _pendingInitialNativeAcpBridgeId = widget.initialNativeAcpSessionKey == null
        ? widget.initialNativeAcpBridgeId
        : null;
    _pendingInitialNativeAcpSessionRef =
        _pendingInitialNativeAcpBridgeId == null
        ? null
        : widget.initialNativeAcpSessionRef;
    WidgetsBinding.instance.addObserver(this);
    _sharedClipboardSubscription = ref.listenManual<bool>(
      sharedClipboardNotifierProvider,
      (previous, next) => unawaited(
        _applySharedClipboardSetting(
          enabled: next,
          allowLocalClipboardRead:
              next && ref.read(sharedClipboardLocalReadNotifierProvider),
        ),
      ),
    );
    _sharedClipboardLocalReadSubscription = ref.listenManual<bool>(
      sharedClipboardLocalReadNotifierProvider,
      (previous, next) => unawaited(
        _applySharedClipboardSetting(
          enabled: ref.read(sharedClipboardNotifierProvider),
          allowLocalClipboardRead: next,
        ),
      ),
    );
    _shellCompletionsSubscription = ref.listenManual<bool>(
      shellCompletionsNotifierProvider,
      (previous, next) {
        _shellCompletionsEnabled = next;
        if (!next) {
          _hideShellCompletionPopup();
        }
      },
    );
    _shellCompletionsEnabled = ref.read(shellCompletionsNotifierProvider);
    _terminalAppThemeOverrideNotifier = ref.read(
      terminalAppThemeOverrideProvider.notifier,
    );
    _openTerminals = ref.read(openTerminalsProvider);
    final terminalWakeLockService = ref.read(terminalWakeLockServiceProvider);
    _sessionController = TerminalSessionController(
      wakeLockService: terminalWakeLockService,
      wakeLockOwnerId: terminalWakeLockService.createOwner(),
      readCurrentConnectionState: _readCurrentConnectionState,
      getSession: (connectionId) => _sessionsNotifier?.getSession(connectionId),
      connectionId: () => _connectionId,
      hasActiveShell: () => _shell != null,
      hasError: () => _error != null,
      isBackgrounded: () => _wasBackgrounded || !_terminalVisibility.onstage,
      onSessionMetadataChanged: _handleSessionMetadataChanged,
    );
    _sessionController.wakeLockEnabled = ref.read(
      terminalWakeLockNotifierProvider,
    );
    _terminalWakeLockSubscription = ref.listenManual<bool>(
      terminalWakeLockNotifierProvider,
      (previous, next) {
        _sessionController.wakeLockEnabled = next;
        _syncTerminalWakeLock();
      },
    );
    _terminalThemeSettingsSubscription = ref
        .listenManual<TerminalThemeSettings>(terminalThemeSettingsProvider, (
          previous,
          next,
        ) {
          if (_sameTerminalThemeSettings(previous, next)) {
            return;
          }
          _handleTerminalThemeDependenciesChanged(
            forceRemoteRefresh: true,
            reason: 'settings_changed',
          );
        });
    _themeModeSubscription = ref.listenManual<ThemeMode>(
      themeModeNotifierProvider,
      (previous, next) {
        if (previous == next) {
          return;
        }
        _handleTerminalThemeDependenciesChanged(
          forceRemoteRefresh: true,
          reason: 'theme_mode_changed',
        );
      },
    );
    _terminal = Terminal(maxLines: 10000);
    _terminalVisibility.lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    _terminalController = TerminalController();
    _terminalScrollController = ScrollController()
      ..addListener(_handleTerminalScroll);
    _isUsingAltBuffer = _terminal.isUsingAltBuffer;
    _terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
    _lastObservedTerminalBufferRevision = _terminal.bufferRevision;
    _terminal.addListener(_onTerminalStateChanged);
    _terminalController.addListener(_onSelectionChanged);
    _terminalFocusNode = FocusNode();
    _terminalTextInputController.addListener(
      _handleTerminalKeyboardVisibilityChanged,
    );
    _systemKeyboardVisibilityController.addListener(
      _handleTerminalKeyboardVisibilityChanged,
    );
    unawaited(_systemKeyboardVisibilityController.initialize());
    unawaited(_refreshKeyboardToolbarSnippetMenu());
    // Defer connection to avoid modifying provider state during widget build
    Future.microtask(_loadHostAndConnect);
  }

  _InitialTmuxWindowTarget? _buildInitialTmuxWindowTarget(
    TerminalScreen widget,
  ) {
    final sessionName = widget.initialTmuxSessionName?.trim();
    final windowIndex = widget.initialTmuxWindowIndex;
    final windowId = widget.initialTmuxWindowId?.trim();
    if (windowIndex == null || windowIndex < 0) {
      return null;
    }
    return _InitialTmuxWindowTarget(
      // A link names only the window, which then applies to the session
      // the terminal attaches to.
      sessionName: sessionName == null || sessionName.isEmpty
          ? null
          : sessionName,
      windowIndex: windowIndex,
      windowId: windowId != null && isValidTmuxWindowId(windowId)
          ? windowId
          : null,
      requiresVisibleSession: widget.initialTmuxWindowRequiresVisibleSession,
      reportMissing: widget.openedFromLink,
    );
  }

  void _onTerminalStateChanged() {
    if (!mounted) {
      return;
    }
    final bufferRevision = _terminal.bufferRevision;
    if (bufferRevision == _lastObservedTerminalBufferRevision) {
      return;
    }
    _lastObservedTerminalBufferRevision = bufferRevision;
    _syncShellCompletionOptimisticSnapshotWithTerminal();
    _refilterShellCompletionsForEditedLine();

    _scheduleThrottledTerminalPathUnderlineRefresh();
    if (_terminal.graphics.hasPlaceholders) {
      _scheduleMissingImageRecoveryRequest();
    }
    if (_shellCompletionsEnabled &&
        _shellCompletionPromptPrefix != null &&
        _shellCompletionDebounceTimer == null &&
        _shellCompletionSuggestions.isEmpty) {
      _queueShellCompletionRefresh();
    }

    if (_shouldFollowLiveOutput &&
        !_isTerminalOutputFollowPaused &&
        !_suppressTerminalAutoScrollFromTerminalRefresh) {
      _queueTerminalScrollToBottom();
    }

    final isUsingAltBuffer = _terminal.isUsingAltBuffer;
    final terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
    final scrollPolicyChanged = didTerminalScrollPolicyChange(
      previousIsUsingAltBuffer: _isUsingAltBuffer,
      nextIsUsingAltBuffer: isUsingAltBuffer,
      previousReportsMouseWheel: _terminalReportsMouseWheel,
      nextReportsMouseWheel: terminalReportsMouseWheel,
    );
    final detectedSensitiveKeyboardPrompt =
        _isMobilePlatform &&
        terminalCursorMayFollowSensitivePrompt(_terminal) &&
        terminalTextLooksLikeSensitiveInputPrompt(
          terminalSensitivePromptTextBeforeCursor(_terminal),
          stripEscapeSequences: false,
        );
    final sensitiveKeyboardPromptChanged =
        detectedSensitiveKeyboardPrompt != _detectedSensitiveKeyboardPrompt;
    if (!scrollPolicyChanged &&
        !sensitiveKeyboardPromptChanged &&
        _terminalModeChips == _builtTerminalModeChips) {
      return;
    }

    setState(() {
      if (scrollPolicyChanged) {
        _isUsingAltBuffer = isUsingAltBuffer;
        _terminalReportsMouseWheel = terminalReportsMouseWheel;
      }
      if (sensitiveKeyboardPromptChanged) {
        _detectedSensitiveKeyboardPrompt = detectedSensitiveKeyboardPrompt;
      }
    });
  }

  /// The terminal modes that [_buildTerminalStatusChips] shows.
  (MouseMode, MouseReportMode, bool, bool) get _terminalModeChips => (
    _terminal.mouseMode,
    _terminal.mouseReportMode,
    _terminal.reportFocusMode,
    _terminal.bracketedPasteMode,
  );

  /// The [_terminalModeChips] that the last build showed.
  (MouseMode, MouseReportMode, bool, bool)? _builtTerminalModeChips;

  void _observeSessionMetadata(SshSession session) {
    if (_sessionController.isObservingSession(session)) {
      _captureConnectionOpenedWorkingDirectory();
      return;
    }

    if (!identical(_pathVerifier.verificationSession, session)) {
      _pathVerifier.disposeTerminalPathVerificationSftp();
    }
    _sessionController.observeSessionMetadata(session);
    _captureConnectionOpenedWorkingDirectory();
  }

  void _handleSessionMetadataChanged() {
    if (!mounted) {
      return;
    }
    _captureConnectionOpenedWorkingDirectory();
    _pathVerifier.syncVerifiedTerminalPathCacheScope();
    if (_metadataKey == _builtMetadataKey) {
      _titleChanges.notify();
    } else {
      setState(() {});
    }
  }

  /// Identifies the session metadata shown outside the title.
  (SshSession?, int?) get _metadataKey =>
      (_observedSession, _observedSession?.metadataRevision);

  /// The [_metadataKey] that the last build showed.
  (SshSession?, int?)? _builtMetadataKey;

  /// Redraws the title alone. An agent that animates its title changes it many
  /// times a second, and everything else on this screen stays the same.
  final _titleChanges = _TitleChanges();

  void _captureConnectionOpenedWorkingDirectory() {
    if (_connectionOpenedWorkingDirectory != null) {
      return;
    }

    _connectionOpenedWorkingDirectory = normalizeSftpAbsolutePath(
      _liveWorkingDirectoryPath ?? _tmuxLaunchWorkingDirectory,
    );
  }

  Future<void> _applySharedClipboardSetting({
    required bool enabled,
    required bool allowLocalClipboardRead,
    SshSession? session,
    bool waitForInitialSync = true,
  }) async {
    if (_continuationTarget != null) return;
    await _sessionController.applySharedClipboardSetting(
      enabled: enabled,
      allowLocalClipboardRead: allowLocalClipboardRead,
      startSync: _startSharedClipboardSync,
      stopSync: _stopSharedClipboardSync,
      session: session,
      waitForInitialSync: waitForInitialSync,
    );
  }

  void _handleTmuxWindowStateChanged(
    SshSession session,
    String sessionName, {
    required bool activeWindowChanged,
  }) {
    if (activeWindowChanged) {
      _muxWindowChangeGeneration++;
    }
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      _markMonkeyMuxReconnectEstablished(session, sessionName);
      _syncTerminalModesFromActiveMuxWindow();
      if (activeWindowChanged) {
        _monkeyMuxActiveWindowChangeEvents++;
        _prepareTerminalForMuxWindowChange(clearTerminalProgress: false);
        _refreshTerminalAfterMonkeyMuxWindowChange(session);
        _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
          session: session,
          sessionName: sessionName,
          reason: 'monkeymux_active_window_changed',
        );
      }

      _refreshMuxPaneContextAfterWindowStateChange(
        session,
        sessionName,
        force: activeWindowChanged,
      );
      return;
    }
    if (activeWindowChanged) {
      _lastMuxWindowChangeAt = DateTime.now();
      _tmuxService.deferExecsForRedraw(
        session,
        _tmuxPostWindowSwitchExecQuietPeriod,
      );
      _terminalTextInputController.resetImeCompletions();
      _terminalViewKey.currentState?.resetWheelScrollCalibration(
        forgetEstimate: true,
      );
    }
    _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
      session: session,
      sessionName: sessionName,
      reason: 'tmux_window_state_changed',
    );
  }

  void _markMonkeyMuxReconnectEstablished(
    SshSession session,
    String sessionName,
  ) {
    if (!_monkeyMuxReconnectAttachPending ||
        _connectionId != session.connectionId ||
        _monkeyMuxReconnectSessionName != sessionName) {
      return;
    }
    _monkeyMuxReconnectAttachPending = false;
    _monkeyMuxReconnectSessionName = null;
    DiagnosticsLogService.instance.info(
      'terminal',
      'monkeymux_reconnect_established',
      fields: {'connectionId': session.connectionId},
    );
  }

  void _syncAutomaticPortForwardProcessRoots(
    SshSession session,
    Iterable<TmuxWindow>? windows, {
    String? sessionName,
    String? extraFlags,
    bool queryTmuxPanePids = false,
  }) {
    final rootSyncGeneration = ++_automaticPortForwardRootSyncGeneration;
    final processRoots = windows
        ?.map((window) => window.panePid)
        .whereType<int>()
        .where((pid) => pid > 0)
        .toSet();
    // The roots only tell automatic forwarding which listeners are the
    // user's, and window titles and activity change far more often than panes.
    final queryAllPanes =
        queryTmuxPanePids &&
        sessionName != null &&
        (_host?.autoForwardPorts ?? false);
    unawaited(
      session.updateAutomaticPortForwardProcessRoots({
        // A tmux window names only its active pane, so a root missing here may
        // belong to another pane. Only the query below can tell, and dropping
        // the root now would restart the port watcher on every window update.
        if (queryAllPanes) ...session.automaticPortForwardProcessRoots,
        ...?processRoots,
      }),
    );
    if (queryAllPanes) {
      unawaited(
        _syncAllAutomaticPortForwardProcessRoots(
          session,
          sessionName,
          generation: rootSyncGeneration,
          extraFlags: extraFlags,
        ),
      );
    }
  }

  Future<void> _syncAllAutomaticPortForwardProcessRoots(
    SshSession session,
    String sessionName, {
    required int generation,
    String? extraFlags,
  }) async {
    try {
      final panePids = await _tmuxService.listPanePids(
        session,
        sessionName,
        extraFlags: extraFlags,
      );
      if (generation == _automaticPortForwardRootSyncGeneration &&
          _connectionId == session.connectionId &&
          _tmuxSessionName == sessionName) {
        await session.updateAutomaticPortForwardProcessRoots(panePids);
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'ssh.forward',
        'mux_pane_roots_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  /// Syncs local terminal mode state when the active mux window's terminal-mode
  /// metadata changes without a full active-window switch.
  void _handleActiveWindowTerminalModeChanged() {
    if (!mounted) {
      return;
    }
    _syncTerminalModesFromActiveMuxWindow();
    setState(() {});
  }

  void _syncTerminalModesFromActiveMuxWindow() {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    inheritTerminalBracketedPasteModeFromMuxWindow(
      terminal: _terminal,
      activeWindowBracketedPasteMode:
          resolveTmuxBarActiveWindowBracketedPasteMode(
            _currentTmuxWindowsSnapshot,
          ),
    );
  }

  static const _terminalPasteModeSettleAttempts = 3;
  static const _terminalPasteModeSettleDelay = Duration(milliseconds: 75);

  Future<_TerminalPasteMode?> _resolveTerminalPasteMode() async {
    _syncTerminalModesFromActiveMuxWindow();
    final terminal = _terminal;
    final connectionId = _connectionId;
    final muxBackend = _activeMuxBackend;
    final activeSession = _activeSession();
    final isMuxActive = _isTmuxActive && _tmuxStateConnectionId == connectionId;
    final currentActiveWindowBracketedPasteMode =
        resolveTmuxBarActiveWindowBracketedPasteMode(
          _currentTmuxWindowsSnapshot,
        );
    final currentActiveWindowKey = isMuxActive
        ? resolveTmuxBarActiveWindowKey(_currentTmuxWindowsSnapshot)
        : null;
    final currentMuxSessionName = isMuxActive ? _tmuxSessionName : null;
    bool sendsKittyPasteEvents({required bool? activeWindowMode}) =>
        shouldSendTerminalKittyPasteEvent(
          isMuxActive: isMuxActive,
          muxBackend: muxBackend,
          terminalKittyPasteEventsMode: terminal.kittyPasteEventsMode,
          activeWindowKittyPasteEventsMode: activeWindowMode,
        );
    if (!isMuxActive || muxBackend != RemoteMuxBackend.monkeyMux) {
      return (
        activeWindowKey: currentActiveWindowKey,
        bracketedPasteMode: terminal.bracketedPasteMode,
        bracketedPasteModeKnown: true,
        connectionId: connectionId,
        isMuxActive: isMuxActive,
        muxBackend: muxBackend,
        muxSessionName: currentMuxSessionName,
        refreshAttempted: false,
        refreshSucceeded: false,
        sendsKittyPasteEvents: sendsKittyPasteEvents(activeWindowMode: null),
        session: activeSession,
        terminal: terminal,
      );
    }

    final session = activeSession;
    final sessionName = session == null
        ? null
        : _activeMonkeyMuxSessionName(session);
    if (session == null || sessionName == null) {
      return (
        activeWindowKey: resolveTmuxBarActiveWindowKey(
          _currentTmuxWindowsSnapshot,
        ),
        bracketedPasteMode: terminal.bracketedPasteMode,
        bracketedPasteModeKnown: currentActiveWindowBracketedPasteMode != null,
        connectionId: connectionId,
        isMuxActive: isMuxActive,
        muxBackend: muxBackend,
        muxSessionName: currentMuxSessionName,
        refreshAttempted: false,
        refreshSucceeded: false,
        sendsKittyPasteEvents: sendsKittyPasteEvents(
          activeWindowMode: resolveTmuxBarActiveWindowKittyPasteEventsMode(
            _currentTmuxWindowsSnapshot,
          ),
        ),
        session: session,
        terminal: terminal,
      );
    }

    bool stillOwnsTerminalContext() =>
        mounted &&
        _connectionId == connectionId &&
        identical(_activeSession(), session) &&
        identical(_terminal, terminal) &&
        _isTmuxActive == isMuxActive &&
        _tmuxStateConnectionId == connectionId &&
        _activeMuxBackend == muxBackend &&
        _activeMonkeyMuxSessionName(session) == sessionName;

    try {
      final refreshedMode =
          await refreshTerminalBracketedPasteModeFromMuxWindows(
            terminal: terminal,
            loadWindows: () async {
              final windows = await _monkeyMuxService.refreshWindows(
                session,
                sessionName,
                extraFlags: _activeTmuxExtraFlags,
              );
              return stillOwnsTerminalContext()
                  ? windows
                  : const <TmuxWindow>[];
            },
          );
      if (!stillOwnsTerminalContext()) {
        return null;
      }
      return (
        activeWindowKey: refreshedMode.activeWindowKey,
        bracketedPasteMode: refreshedMode.bracketedPasteMode,
        bracketedPasteModeKnown: refreshedMode.bracketedPasteModeKnown,
        connectionId: connectionId,
        isMuxActive: isMuxActive,
        muxBackend: muxBackend,
        muxSessionName: sessionName,
        refreshAttempted: true,
        refreshSucceeded: true,
        sendsKittyPasteEvents: sendsKittyPasteEvents(
          activeWindowMode: refreshedMode.kittyPasteEventsMode,
        ),
        session: session,
        terminal: terminal,
      );
    } on TimeoutException catch (error) {
      _logTerminalPasteModeRefreshFailure(session, error);
    } on MonkeyMuxInstallException catch (error) {
      _logTerminalPasteModeRefreshFailure(session, error);
    } on SSHError catch (error) {
      _logTerminalPasteModeRefreshFailure(session, error);
    } on IOException catch (error) {
      _logTerminalPasteModeRefreshFailure(session, error);
    }

    if (!stillOwnsTerminalContext()) {
      return null;
    }
    _syncTerminalModesFromActiveMuxWindow();
    final fallbackActiveWindowBracketedPasteMode =
        resolveTmuxBarActiveWindowBracketedPasteMode(
          _currentTmuxWindowsSnapshot,
        );
    return (
      activeWindowKey: resolveTmuxBarActiveWindowKey(
        _currentTmuxWindowsSnapshot,
      ),
      bracketedPasteMode: terminal.bracketedPasteMode,
      bracketedPasteModeKnown: fallbackActiveWindowBracketedPasteMode != null,
      connectionId: connectionId,
      isMuxActive: isMuxActive,
      muxBackend: muxBackend,
      muxSessionName: sessionName,
      refreshAttempted: true,
      refreshSucceeded: false,
      sendsKittyPasteEvents: sendsKittyPasteEvents(
        activeWindowMode: resolveTmuxBarActiveWindowKittyPasteEventsMode(
          _currentTmuxWindowsSnapshot,
        ),
      ),
      session: session,
      terminal: terminal,
    );
  }

  bool _terminalPasteModeIsReliable(_TerminalPasteMode pasteMode) {
    if (!pasteMode.isMuxActive ||
        pasteMode.muxBackend != RemoteMuxBackend.monkeyMux) {
      return true;
    }
    return pasteMode.refreshSucceeded && pasteMode.activeWindowKey != null;
  }

  bool _effectiveTerminalBracketedPasteMode(_TerminalPasteMode pasteMode) =>
      pasteMode.bracketedPasteModeKnown && pasteMode.bracketedPasteMode;

  bool _terminalPasteModeCanUseResolvedState(_TerminalPasteMode pasteMode) =>
      _terminalPasteModeIsReliable(pasteMode) ||
      (pasteMode.isMuxActive &&
          pasteMode.muxBackend == RemoteMuxBackend.monkeyMux &&
          pasteMode.bracketedPasteModeKnown &&
          pasteMode.activeWindowKey != null &&
          _terminalPasteModeTargetsCurrentWindow(pasteMode));

  Future<_TerminalPasteMode?> _resolveSettledTerminalPasteMode() async {
    _TerminalPasteMode? pasteMode;
    for (
      var attempt = 0;
      attempt < _terminalPasteModeSettleAttempts;
      attempt++
    ) {
      pasteMode = await _resolveTerminalPasteMode();
      if (pasteMode == null ||
          !mounted ||
          !_terminalPasteModeOwnsCurrentContext(pasteMode)) {
        return pasteMode;
      }
      final modeReliable = _terminalPasteModeIsReliable(pasteMode);
      final targetsCurrentWindow = _terminalPasteModeTargetsCurrentWindow(
        pasteMode,
      );
      if (!shouldRetryTerminalPasteModeSettle(
        refreshAttempted: pasteMode.refreshAttempted,
        refreshSucceeded: pasteMode.refreshSucceeded,
        hasActiveWindow: pasteMode.activeWindowKey != null,
        modeReliable: modeReliable,
        targetsCurrentWindow: targetsCurrentWindow,
      )) {
        return pasteMode;
      }
      if (attempt < _terminalPasteModeSettleAttempts - 1) {
        await Future<void>.delayed(_terminalPasteModeSettleDelay);
      }
    }
    return pasteMode;
  }

  bool _terminalPasteModeOwnsCurrentContext(_TerminalPasteMode pasteMode) {
    if (!mounted ||
        _connectionId != pasteMode.connectionId ||
        !identical(_activeSession(), pasteMode.session) ||
        !identical(_terminal, pasteMode.terminal) ||
        _isTmuxActive != pasteMode.isMuxActive ||
        _activeMuxBackend != pasteMode.muxBackend) {
      return false;
    }
    if (!pasteMode.isMuxActive) {
      return true;
    }
    if (_tmuxStateConnectionId != pasteMode.connectionId) {
      return false;
    }
    final session = _activeSession();
    if (session == null) {
      return false;
    }
    return pasteMode.muxBackend == RemoteMuxBackend.monkeyMux
        ? _activeMonkeyMuxSessionName(session) == pasteMode.muxSessionName
        : _tmuxSessionName == pasteMode.muxSessionName;
  }

  bool _sameTerminalPasteContext(
    _TerminalPasteMode previous,
    _TerminalPasteMode next,
  ) =>
      previous.connectionId == next.connectionId &&
      identical(previous.session, next.session) &&
      identical(previous.terminal, next.terminal) &&
      previous.isMuxActive == next.isMuxActive &&
      previous.muxBackend == next.muxBackend &&
      previous.muxSessionName == next.muxSessionName;

  bool _terminalPasteModeTargetsCurrentWindow(_TerminalPasteMode pasteMode) {
    final activeWindowKey = pasteMode.activeWindowKey;
    if (!pasteMode.isMuxActive) {
      return true;
    }
    return terminalAttachmentPasteTargetsCurrentMuxWindow(
      hasPendingWindowSelection:
          _tmuxBarKey.currentState?.hasPendingWindowSelection ?? false,
      pasteWindowKey: activeWindowKey,
      currentWindowKey: resolveTmuxBarActiveWindowKey(
        _currentTmuxWindowsSnapshot,
      ),
    );
  }

  void _logTerminalPasteModeRefreshFailure(SshSession session, Object error) {
    DiagnosticsLogService.instance.warning(
      'terminal.clipboard',
      'mode_refresh_failed',
      fields: {
        'connectionId': session.connectionId,
        'errorType': error.runtimeType,
      },
    );
  }

  void _refreshMuxPaneContextAfterWindowStateChange(
    SshSession session,
    String sessionName, {
    bool force = false,
  }) {
    final quietPeriod = _remainingMuxWindowSwitchQuietPeriod();
    if (quietPeriod > Duration.zero) {
      unawaited(
        Future<void>.delayed(quietPeriod).then((_) {
          if (!mounted ||
              _tmuxStateConnectionId != session.connectionId ||
              _tmuxSessionName != sessionName) {
            return;
          }
          _refreshMuxPaneContextAfterWindowStateChange(
            session,
            sessionName,
            force: force,
          );
        }),
      );
      return;
    }
    final refreshedAt = _muxPaneContextRefreshedAt;
    if (!force &&
        refreshedAt != null &&
        DateTime.now().difference(refreshedAt) <
            const Duration(milliseconds: 300)) {
      return;
    }
    _muxPaneContextRefreshedAt = DateTime.now();
    final refreshGeneration = ++_muxPaneContextRefreshGeneration;
    unawaited(
      Future<TmuxPaneContext?>.sync(
            () =>
                _activeTerminalConnectionBackend(session)
                    .currentPaneContext(priority: SshExecPriority.low),
          )
          .then((context) {
            if (!mounted ||
                refreshGeneration != _muxPaneContextRefreshGeneration ||
                _tmuxStateConnectionId != session.connectionId ||
                _tmuxSessionName != sessionName) {
              return;
            }
            final currentPath = context?.currentPath?.trim();
            final currentCommand = context?.currentCommand?.trim();
            if ((currentPath == null || currentPath == _tmuxWorkingDirectory) &&
                (currentCommand == null ||
                    currentCommand == _tmuxCurrentCommand)) {
              return;
            }
            setState(() {
              if (currentPath != null && currentPath.isNotEmpty) {
                _tmuxWorkingDirectory = currentPath;
              }
              if (currentCommand != null && currentCommand.isNotEmpty) {
                _tmuxCurrentCommand = currentCommand;
              }
            });
          })
          .catchError((Object error) {
            DiagnosticsLogService.instance.debug(
              'tmux.ui',
              'context_refresh_failed',
              fields: {
                'connectionId': session.connectionId,
                'errorType': error.runtimeType,
              },
            );
          }),
    );
  }

  SshConnectionState _selectTrackedConnectionState(
    Map<int, SshConnectionState> states,
  ) => _sessionController.selectTrackedConnectionState(states);

  Future<String> _runRemoteCommand(SshSession session, String command) async =>
      (await _activeTerminalConnectionBackend(
        session,
      ).runClientCommand(command, priority: SshExecPriority.low)).output;

  void _handleTerminalScroll() {
    final currentOffset = _terminalScrollController.hasClients
        ? _terminalScrollController.offset
        : 0.0;
    final didScrollOffsetChange = currentOffset != _lastTerminalScrollOffset;
    _lastTerminalScrollOffset = currentOffset;
    if (didScrollOffsetChange && !_isNavigatingCommandMarks) {
      _previousCommandNavigationRow = null;
      _previousCommandNavigationConnectionId = null;
      _previousCommandNavigationMarkCount = null;
    }
    if (!_isTerminalOutputFollowPaused || didScrollOffsetChange) {
      _setShouldFollowLiveOutput(
        shouldFollowTerminalOutput(
          hasScrollClients: _terminalScrollController.hasClients,
          currentOffset: currentOffset,
          maxScrollExtent: _terminalScrollController.hasClients
              ? _terminalScrollController.position.maxScrollExtent
              : 0,
        ),
      );
    }
    _scheduleScrollTerminalPathUnderlineRefresh();
  }

  /// Throttles the visible-path underline refresh while scrolling.
  ///
  /// A scroll notification fires many times per fling, and each refresh scans
  /// the visible rows for file paths and — when the set changes — calls
  /// `setState`, rebuilding the whole terminal screen. Running that on every
  /// scroll frame is the dominant build-thread cost while scrolling an active
  /// window. The visible underlines themselves are row/column anchored, so they
  /// still track the scroll between refreshes; only new-path detection and the
  /// tap target rects lag by up to the throttle window, which is imperceptible
  /// mid-fling. Leading + trailing edges keep the settled position accurate.
  bool _terminalPathUnderlineCooldownPending = false;

  void _scheduleThrottledTerminalPathUnderlineRefresh() {
    if (!_isMobilePlatform || !mounted) {
      return;
    }
    if (_terminalPathUnderlineScrollThrottleTimer?.isActive ?? false) {
      _terminalPathUnderlineCooldownPending = true;
      return;
    }
    _terminalPathUnderlineCooldownPending = false;
    _queueVisibleTerminalPathUnderlineRefresh();
    _terminalPathUnderlineScrollThrottleTimer = Timer(
      const Duration(milliseconds: 120),
      () {
        _terminalPathUnderlineScrollThrottleTimer = null;
        if (!mounted || !_terminalPathUnderlineCooldownPending) {
          return;
        }
        _terminalPathUnderlineCooldownPending = false;
        _queueVisibleTerminalPathUnderlineRefresh();
      },
    );
  }

  void _scheduleScrollTerminalPathUnderlineRefresh() {
    const throttleMs = 120;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final sinceLast = nowMs - _lastTerminalPathUnderlineRefreshMs;
    if (sinceLast >= throttleMs) {
      _terminalPathUnderlineScrollThrottleTimer?.cancel();
      _terminalPathUnderlineScrollThrottleTimer = null;
      _lastTerminalPathUnderlineRefreshMs = nowMs;
      _refreshVisibleTerminalPathUnderlines();
      return;
    }
    if (_terminalPathUnderlineScrollThrottleTimer?.isActive ?? false) {
      return;
    }
    _terminalPathUnderlineScrollThrottleTimer = Timer(
      Duration(milliseconds: throttleMs - sinceLast),
      () {
        _terminalPathUnderlineScrollThrottleTimer = null;
        if (!mounted) {
          return;
        }
        _lastTerminalPathUnderlineRefreshMs =
            DateTime.now().millisecondsSinceEpoch;
        _refreshVisibleTerminalPathUnderlines();
      },
    );
  }

  void _setShouldFollowLiveOutput(bool value) {
    if (_shouldFollowLiveOutput == value) {
      return;
    }
    _shouldFollowLiveOutput = value;
    _syncTerminalLiveOutputAutoScroll();
  }

  void _followLiveOutput() {
    _setShouldFollowLiveOutput(true);
    _queueTerminalScrollToBottom();
  }

  void _handleTerminalUserInput() {
    _terminalUserInputGeneration++;
    _followLiveOutput();
  }

  void _followNextLiveOutputWithoutScrolling() {
    _setShouldFollowLiveOutput(true);
  }

  void _handleTerminalOutputForShellCompletion(String rawOutput) {
    final output = unwrapBracketedPasteCompletionInput(rawOutput) ?? rawOutput;
    if (output.contains('\r') || output.contains('\n')) {
      _hideShellCompletionPopup();
      return;
    }
    if (!_shellCompletionsEnabled) {
      _hideShellCompletionPopup();
      return;
    }
    if (!_terminalOutputCanTriggerShellCompletion(output)) {
      // The optimistic snapshot only follows printable input and Backspace.
      // After anything else (Ctrl+U, an arrow key) it no longer matches what
      // the shell will show and would never match again, so every later
      // request completed a line nobody typed: read the terminal instead.
      _shellCompletionOptimisticSnapshot = null;
      if (_filterVisibleShellCompletionsForCurrentInput()) {
        return;
      }
      _hideShellCompletionPopup();
      return;
    }
    if (_hasKnownNonShellCompletionContext()) {
      _hideShellCompletionPopup();
      return;
    }

    _trackShellCompletionOptimisticInput(output);
    // Keep matching rows visible, but still refresh for the narrower prefix.
    // Returning here leaves the capped source result stale for later input.
    final keptVisibleSuggestions =
        _filterVisibleShellCompletionsForCurrentInput();
    if (!keptVisibleSuggestions) {
      _showCachedShellCompletionsIfAvailable();
    }
    _primeShellCompletionHistory();
    _queueShellCompletionRefresh();
  }

  bool _terminalOutputCanTriggerShellCompletion(String output) =>
      canTerminalOutputTriggerShellCompletion(
        output: output,
        isUsingAltBuffer: _isUsingAltBuffer,
        isTmuxActive: _isTmuxActive,
        showsNativeSelectionOverlay: _isNativeSelectionMode,
      );

  bool _hasKnownNonShellCompletionContext() {
    if (_isTmuxActive) {
      final command = _tmuxCurrentCommand?.trim();
      return command != null &&
          command.isNotEmpty &&
          !isShellCommandBasename(command);
    }
    return _shellStatus == TerminalShellStatus.runningCommand;
  }

  void _trackShellCompletionOptimisticInput(String output) {
    final terminalSnapshot = _buildWrappedTerminalCommandSnapshot();
    if (terminalSnapshot == null) {
      _shellCompletionOptimisticSnapshot = null;
      return;
    }

    _shellCompletionPromptPrefix ??= terminalSnapshot.text.substring(
      0,
      terminalSnapshot.cursorOffset,
    );
    if (_shellCompletionOptimisticSnapshot == null) {
      _shellCompletionOptimisticStates = [terminalSnapshot];
    }
    // One line per character: the shell can echo a paste or a quick run of
    // keys in pieces.
    var snapshot = _shellCompletionOptimisticSnapshot ?? terminalSnapshot;
    final pieces = output == '\x7F' || output == '\b'
        ? [output]
        : [for (final rune in output.runes) String.fromCharCode(rune)];
    for (final piece in pieces) {
      snapshot = applyShellCompletionOutputToSnapshot(
        snapshot: snapshot,
        output: piece,
      );
      _shellCompletionOptimisticStates.add(snapshot);
    }
    _shellCompletionOptimisticSnapshot = snapshot;
    if (_shellCompletionOptimisticStates.length >
        _maxShellCompletionOptimisticStates) {
      _shellCompletionOptimisticSnapshot = null;
    }
  }

  /// Follows a line the shell redrew with completions showing and no typed
  /// input pending, such as one Ctrl+U cleared, so the popup doesn't stay
  /// over text that is gone.
  void _refilterShellCompletionsForEditedLine() {
    final shown = _shellCompletionInvocation;
    if (shown == null ||
        _shellCompletionSuggestions.isEmpty ||
        _shellCompletionOptimisticSnapshot != null) {
      return;
    }
    final current = _buildCurrentShellCompletionInvocation(
      workingDirectory: shown.workingDirectory,
      shellCommand: shown.shellCommand,
    );
    if (current != null &&
        current.commandLine == shown.commandLine &&
        current.cursorOffset == shown.cursorOffset) {
      return;
    }
    _filterVisibleShellCompletionsForCurrentInput();
  }

  void _syncShellCompletionOptimisticSnapshotWithTerminal() {
    final optimisticSnapshot = _shellCompletionOptimisticSnapshot;
    if (optimisticSnapshot == null) {
      return;
    }
    final terminalSnapshot = _buildWrappedTerminalCommandSnapshot();
    if (terminalSnapshot == null) {
      return;
    }
    // While the shell echoes the input behind the snapshot, its line up to
    // the cursor is one of the lines on the way, so the inputs before it are
    // done. Typing notifies before anything is echoed, and an echo can show
    // more than the snapshot when a Backspace for it is still pending. A line
    // that is none of them, such as one the shell redrew after Ctrl+U when
    // the snapshot was seeded before the redraw, means the snapshot will
    // never match: drop it and read the terminal, as once the last line is
    // reached and every input is echoed. The first match counts, since input
    // can return to an earlier line ("e" then Backspace) before any echo.
    // Text after the cursor, such as an autosuggestion, doesn't count.
    String beforeCursor(({String text, int cursorOffset}) line) => line.text
        .substring(0, min(max(line.cursorOffset, 0), line.text.length));
    final echoed = beforeCursor(terminalSnapshot);
    final states = _shellCompletionOptimisticStates;
    final reached = states.indexWhere((line) => beforeCursor(line) == echoed);
    if (reached < 0 || reached == states.length - 1) {
      _shellCompletionOptimisticSnapshot = null;
      return;
    }
    _shellCompletionOptimisticStates = states.sublist(reached);
  }

  void _queueShellCompletionRefresh({bool resetAnchorRetries = true}) {
    if (!_shellCompletionsEnabled) {
      _hideShellCompletionPopup();
      return;
    }
    if (resetAnchorRetries) {
      _shellCompletionAnchorRetryCount = 0;
    }
    _shellCompletionDebounceTimer?.cancel();
    final generation = ++_shellCompletionGeneration;
    _shellCompletionDebounceTimer = Timer(_shellCompletionDebounce, () {
      if (generation == _shellCompletionGeneration) {
        _shellCompletionDebounceTimer = null;
      }
      unawaited(_refreshShellCompletions(generation));
    });
  }

  void _primeShellCompletionHistory() {
    final context = _buildImmediateShellCompletionContext();
    if (context == null) {
      return;
    }
    final staticSuggestions = buildShellCompletionStaticSuggestions(
      context.invocation,
    );
    if (staticSuggestions != null && context.invocation.token.isEmpty) {
      return;
    }

    ref
        .read(shellCompletionServiceProvider)
        .primeHistory(context.session, context.invocation);
  }

  void _showCachedShellCompletionsIfAvailable() {
    final context = _buildImmediateShellCompletionContext();
    if (context == null) {
      return;
    }
    final anchor = _resolveTerminalCursorGlobalRect();
    if (anchor == null) {
      return;
    }
    final suggestions = ref
        .read(shellCompletionServiceProvider)
        .cachedHistorySuggestions(context.session, context.invocation);
    if (suggestions.isEmpty) {
      return;
    }
    _showShellCompletions(
      invocation: context.invocation,
      suggestions: suggestions,
      anchor: anchor,
    );
  }

  ({SshSession session, ShellCompletionInvocation invocation})?
  _buildImmediateShellCompletionContext() {
    final session = _activeSession();
    if (session == null) {
      return null;
    }

    final cachedTmuxCommand = _tmuxCurrentCommand?.trim();
    final shellCommand =
        _isTmuxActive && isShellCommandBasename(cachedTmuxCommand)
        ? cachedTmuxCommand
        : null;
    final invocation = _buildCurrentShellCompletionInvocation(
      workingDirectory: _workingDirectoryPath,
      shellCommand: shellCommand,
    );
    if (invocation == null) {
      return null;
    }
    return (session: session, invocation: invocation);
  }

  Future<void> _refreshShellCompletions(int generation) async {
    if (!mounted ||
        generation != _shellCompletionGeneration ||
        !_shellCompletionsEnabled) {
      return;
    }

    final session = _activeSession();
    if (session == null) {
      _hideShellCompletionPopup();
      return;
    }

    final cachedInvocation = _buildCurrentShellCompletionInvocation(
      workingDirectory: _workingDirectoryPath,
      requirePromptContext: false,
    );
    if (cachedInvocation == null) {
      if (_filterVisibleShellCompletionsForCurrentInput()) {
        return;
      }
      _hideShellCompletionPopup(resetPromptPrefix: false);
      return;
    }

    final shellCompletionContext = await _resolveShellCompletionContext(
      session,
      generation,
    );
    if (!mounted ||
        generation != _shellCompletionGeneration ||
        !_shellCompletionsEnabled) {
      return;
    }
    if (!shellCompletionContext.canComplete) {
      if (_filterVisibleShellCompletionsForCurrentInput()) {
        return;
      }
      _hideShellCompletionPopup(resetPromptPrefix: false);
      return;
    }

    final invocation = _buildCurrentShellCompletionInvocation(
      workingDirectory: shellCompletionContext.workingDirectory,
      shellCommand: shellCompletionContext.shellCommand,
    );
    final anchor = _resolveTerminalCursorGlobalRect();
    if (invocation == null) {
      if (_filterVisibleShellCompletionsForCurrentInput()) {
        return;
      }
      _hideShellCompletionPopup(resetPromptPrefix: false);
      return;
    }
    if (anchor == null) {
      if (_shellCompletionAnchorRetryCount < _shellCompletionMaxAnchorRetries) {
        _shellCompletionAnchorRetryCount += 1;
        _queueShellCompletionRefreshAfterFrame(generation);
      } else if (_filterVisibleShellCompletionsForCurrentInput()) {
        return;
      } else {
        _hideShellCompletionPopup(resetPromptPrefix: false);
      }
      return;
    }

    if (_shellCompletionInFlightRequestKey != null) {
      _shellCompletionRefreshAfterInFlight = true;
      return;
    }
    final requestKey = _shellCompletionRequestKey(session, invocation);
    _shellCompletionInFlightRequestKey = requestKey;
    try {
      final suggestions = await ref
          .read(shellCompletionServiceProvider)
          .complete(session, invocation);
      if (!mounted ||
          generation != _shellCompletionGeneration ||
          !_shellCompletionsEnabled) {
        return;
      }
      final latestInvocation = _buildCurrentShellCompletionInvocation(
        workingDirectory: invocation.workingDirectory,
        shellCommand: invocation.shellCommand,
      );
      if (latestInvocation == null) {
        if (_filterVisibleShellCompletionsForCurrentInput()) {
          return;
        }
        _hideShellCompletionPopup(resetPromptPrefix: false);
        return;
      }
      final latestSuggestions = filterShellCompletionSuggestionsForCurrentInput(
        originalInvocation: invocation,
        currentInvocation: latestInvocation,
        suggestions: suggestions,
      );
      if (latestSuggestions.isEmpty) {
        if (_filterVisibleShellCompletionsForCurrentInput()) {
          return;
        }
        _hideShellCompletionPopup(resetPromptPrefix: false);
        return;
      }
      final latestAnchor = _resolveTerminalCursorGlobalRect() ?? anchor;
      _showShellCompletions(
        invocation: latestInvocation,
        suggestions: latestSuggestions,
        anchor: latestAnchor,
        sourceInvocation: invocation,
        sourceSuggestions: suggestions,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'shell_completion',
        'ui_request_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      if (mounted &&
          generation == _shellCompletionGeneration &&
          !_filterVisibleShellCompletionsForCurrentInput()) {
        _hideShellCompletionPopup(resetPromptPrefix: false);
      }
    } finally {
      final shouldRefreshAfterInFlight =
          _shellCompletionRefreshAfterInFlight &&
          mounted &&
          generation != _shellCompletionGeneration &&
          _shellCompletionsEnabled;
      _shellCompletionRefreshAfterInFlight = false;
      if (_shellCompletionInFlightRequestKey == requestKey) {
        _shellCompletionInFlightRequestKey = null;
      }
      if (shouldRefreshAfterInFlight) {
        _queueShellCompletionRefresh();
      }
    }
  }

  void _queueShellCompletionRefreshAfterFrame(int generation) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _shellCompletionGeneration ||
          !_shellCompletionsEnabled) {
        return;
      }
      _queueShellCompletionRefresh(resetAnchorRetries: false);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  String _shellCompletionRequestKey(
    SshSession session,
    ShellCompletionInvocation invocation,
  ) => [
    session.connectionId,
    invocation.mode.name,
    invocation.workingDirectory ?? '',
    invocation.shellCommand ?? '',
    invocation.commandLine,
    invocation.cursorOffset,
    invocation.tokenStart,
    invocation.token,
  ].join('\u001f');

  Future<({bool canComplete, String? workingDirectory, String? shellCommand})>
  _resolveShellCompletionContext(SshSession session, int generation) async {
    var workingDirectory = _workingDirectoryPath;
    final tmuxSessionName = _isTmuxActive ? _tmuxSessionName : null;
    if (tmuxSessionName == null) {
      return (
        canComplete: isShellCompletionPromptContext(
          shellStatus: _shellStatus,
          isTmuxActive: false,
          tmuxCurrentCommand: null,
        ),
        workingDirectory: workingDirectory,
        shellCommand: null,
      );
    }

    final backend = _activeTerminalConnectionBackend(session);
    final windowKey = resolveTmuxBarActiveWindowKey(
      _currentTmuxWindowsSnapshot,
    );
    final cachedAt = _shellCompletionTmuxContextRefreshedAt;
    final hasCachedContext =
        cachedAt != null &&
        _shellCompletionTmuxContextConnectionId == session.connectionId &&
        _shellCompletionTmuxContextSessionName == tmuxSessionName &&
        DateTime.now().difference(cachedAt) <= _shellCompletionTmuxContextTtl &&
        (_tmuxCurrentCommand?.trim().isNotEmpty ?? false);
    if (!hasCachedContext) {
      TmuxPaneContext? paneContext;
      try {
        paneContext = await backend.currentPaneContext();
      } on Object catch (error) {
        if (error is! Exception && !isExpectedSshOperationError(error)) {
          rethrow;
        }
        DiagnosticsLogService.instance.debug(
          'shell_completion',
          'tmux_context_failed',
          fields: {
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
      }
      if (!_ownsTerminalConnectionBackend(session, backend, windowKey) ||
          generation != _shellCompletionGeneration ||
          paneContext == null) {
        return (
          canComplete: false,
          workingDirectory: workingDirectory,
          shellCommand: null,
        );
      }
      final freshWorkingDirectory = paneContext.currentPath?.trim();
      final freshCommand = paneContext.currentCommand?.trim();
      _shellCompletionTmuxContextRefreshedAt = DateTime.now();
      _shellCompletionTmuxContextConnectionId = session.connectionId;
      _shellCompletionTmuxContextSessionName = tmuxSessionName;
      if (freshWorkingDirectory != null && freshWorkingDirectory.isNotEmpty) {
        _tmuxWorkingDirectory = freshWorkingDirectory;
      }
      if (freshCommand != null && freshCommand.isNotEmpty) {
        _tmuxCurrentCommand = freshCommand;
      }
    }

    final tmuxCommand = _tmuxCurrentCommand?.trim();
    final tmuxShellCommand =
        tmuxCommand != null && isShellCommandBasename(tmuxCommand)
        ? tmuxCommand
        : null;
    final tmuxWorkingDirectory = _tmuxWorkingDirectory?.trim();
    if (tmuxWorkingDirectory != null && tmuxWorkingDirectory.isNotEmpty) {
      workingDirectory = tmuxWorkingDirectory;
    }
    return (
      canComplete: tmuxShellCommand != null,
      workingDirectory: workingDirectory,
      shellCommand: tmuxShellCommand,
    );
  }

  ShellCompletionInvocation? _buildCurrentShellCompletionInvocation({
    required String? workingDirectory,
    String? shellCommand,
    bool requirePromptContext = true,
  }) {
    if (!_shellCompletionsEnabled ||
        (_isUsingAltBuffer && !_isTmuxActive) ||
        _isNativeSelectionMode) {
      return null;
    }
    if (requirePromptContext &&
        !isShellCompletionPromptContext(
          shellStatus: _shellStatus,
          isTmuxActive: _isTmuxActive,
          tmuxCurrentCommand: shellCommand ?? _tmuxCurrentCommand,
        )) {
      return null;
    }
    final snapshot =
        _shellCompletionOptimisticSnapshot ??
        _buildWrappedTerminalCommandSnapshot();
    if (snapshot == null) {
      return null;
    }
    return buildShellCompletionInvocation(
      terminalText: snapshot.text,
      terminalCursorOffset: snapshot.cursorOffset,
      promptPrefix: _shellCompletionPromptPrefix,
      workingDirectory: workingDirectory,
      shellCommand: shellCommand,
      windows: _activeSession()?.remoteIsWindows ?? false,
    );
  }

  Rect? _resolveTerminalCursorGlobalRect() {
    final terminalViewState = _terminalViewKey.currentState;
    if (terminalViewState == null) {
      return null;
    }
    return terminalViewState.globalCursorRect;
  }

  bool _filterVisibleShellCompletionsForCurrentInput() {
    final sourceInvocation =
        _shellCompletionSourceInvocation ?? _shellCompletionInvocation;
    if (sourceInvocation == null || _shellCompletionSuggestions.isEmpty) {
      return false;
    }

    final sourceSuggestions = _shellCompletionSourceSuggestions.isNotEmpty
        ? _shellCompletionSourceSuggestions
        : _shellCompletionSuggestions;
    final currentInvocation = _buildCurrentShellCompletionInvocation(
      workingDirectory: sourceInvocation.workingDirectory,
      shellCommand: sourceInvocation.shellCommand,
    );
    final filteredSuggestions = filterShellCompletionSuggestionsForCurrentInput(
      originalInvocation: sourceInvocation,
      currentInvocation: currentInvocation,
      suggestions: sourceSuggestions,
    );

    if (filteredSuggestions.isEmpty || currentInvocation == null) {
      _hideShellCompletionPopup(resetPromptPrefix: false);
      return false;
    }

    final anchor = _resolveTerminalCursorGlobalRect();
    setState(() {
      _shellCompletionInvocation = currentInvocation;
      _shellCompletionSuggestions = filteredSuggestions;
      if (anchor != null) {
        _shellCompletionAnchorGlobalRect = anchor;
      }
    });
    return true;
  }

  void _showShellCompletions({
    required ShellCompletionInvocation invocation,
    required List<ShellCompletionSuggestion> suggestions,
    required Rect anchor,
    ShellCompletionInvocation? sourceInvocation,
    List<ShellCompletionSuggestion>? sourceSuggestions,
  }) {
    setState(() {
      _shellCompletionSourceInvocation = sourceInvocation ?? invocation;
      _shellCompletionSourceSuggestions = sourceSuggestions ?? suggestions;
      _shellCompletionInvocation = invocation;
      _shellCompletionSuggestions = suggestions;
      _shellCompletionAnchorGlobalRect = anchor;
      _shellCompletionAnchorRetryCount = 0;
    });
  }

  void _hideShellCompletionPopup({bool resetPromptPrefix = true}) {
    _shellCompletionDebounceTimer?.cancel();
    _shellCompletionDebounceTimer = null;
    _shellCompletionGeneration += 1;
    _shellCompletionInFlightRequestKey = null;
    _shellCompletionRefreshAfterInFlight = false;
    _shellCompletionAnchorRetryCount = 0;
    if (resetPromptPrefix) {
      _shellCompletionPromptPrefix = null;
      _shellCompletionOptimisticSnapshot = null;
    }
    if (_shellCompletionInvocation == null &&
        _shellCompletionSuggestions.isEmpty &&
        _shellCompletionAnchorGlobalRect == null) {
      return;
    }
    void clearState() {
      _shellCompletionSourceInvocation = null;
      _shellCompletionSourceSuggestions = const <ShellCompletionSuggestion>[];
      _shellCompletionInvocation = null;
      _shellCompletionSuggestions = const <ShellCompletionSuggestion>[];
      _shellCompletionAnchorGlobalRect = null;
    }

    if (mounted) {
      setState(clearState);
    } else {
      clearState();
    }
  }

  void _acceptShellCompletion(ShellCompletionSuggestion suggestion) {
    final invocation = _shellCompletionInvocation;
    if (invocation == null) {
      return;
    }
    final currentInvocation = _buildCurrentShellCompletionInvocation(
      workingDirectory: invocation.workingDirectory,
      shellCommand: invocation.shellCommand,
    );
    if (!shouldAcceptShellCompletionSuggestion(
      originalInvocation: invocation,
      currentInvocation: currentInvocation,
      suggestion: suggestion,
    )) {
      _hideShellCompletionPopup(resetPromptPrefix: false);
      return;
    }

    final deleteCount = shellCompletionBackspaceCount(
      originalInvocation: invocation,
      currentInvocation: currentInvocation,
      suggestion: suggestion,
    );
    _hideShellCompletionPopup(resetPromptPrefix: false);
    if (deleteCount == null) {
      return;
    }
    for (var index = 0; index < deleteCount; index++) {
      _terminal.keyInput(TerminalKey.backspace);
    }
    final text = '${suggestion.replacement}${suggestion.commitSuffix}';
    if (text.isNotEmpty) {
      _terminal.textInput(text);
    }
    _handleTerminalUserInput();
    _terminalTextInputController.resetAfterShellCompletion();
  }

  void _handleTerminalLinkTapDown(
    TapDownDetails tapDetails,
    CellOffset cellOffset,
  ) {
    _claimActiveMonkeyMuxClientFocus();
    _terminalTextInputController.suppressNextTouchKeyboardRequest();
  }

  void _queueTerminalScrollToBottom() {
    if (_isTerminalScrollToBottomQueued) {
      return;
    }

    _isTerminalScrollToBottomQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _isTerminalScrollToBottomQueued = false;
      if (!mounted ||
          !_shouldFollowLiveOutput ||
          _isTerminalOutputFollowPaused ||
          !_terminalScrollController.hasClients) {
        return;
      }
      if (_showsOldTerminal) {
        // It stays where the reader left it. The new terminal scrolls in the
        // frame that shows it.
        _queueTerminalScrollToBottom();
        return;
      }

      // Output can push a selection out of the scrollback without a word from
      // the controller, which would leave the view paused.
      _syncTerminalLiveOutputAutoScroll();
      final position = _terminalScrollController.position;
      if (shouldFollowTerminalOutput(
        hasScrollClients: true,
        currentOffset: _terminalScrollController.offset,
        maxScrollExtent: position.maxScrollExtent,
      )) {
        return;
      }

      _terminalScrollController.jumpTo(position.maxScrollExtent);
    });
  }

  bool _hadActiveSelection = false;

  void _onSelectionChanged() {
    if (!mounted) {
      return;
    }

    final hasActiveSelection = _hasActiveSystemSelection;
    _syncTerminalLiveOutputAutoScroll();
    // Dragging a selection gets here for every cell it crosses. Outside the
    // terminal view, which follows the controller itself, nothing on this
    // screen shows how far a selection reaches.
    if (!hasActiveSelection || !_hadActiveSelection) {
      setState(() {});
    }
    _hadActiveSelection = hasActiveSelection;
    if (!hasActiveSelection &&
        _shouldFollowLiveOutput &&
        !_isTerminalOutputFollowPaused) {
      _queueTerminalScrollToBottom();
    }
  }

  Future<void> _loadHostAndConnect() async {
    if (!mounted) return;
    final initialGeneration = _connectGeneration;
    final handoff = _shareHandoff;
    final shareConnect = handoff?.connect;
    final current = handoff?.isCurrent;
    if (widget.shareId != null &&
        (shareConnect == null || current?.call() != true)) {
      _cancelConnectionAttempt();
      return;
    }
    _pendingShareReconnect = handoff?.reconnect;
    // Load host data first for theme
    final hostRepo = ref.read(hostRepositoryProvider);
    final presetService = ref.read(agentLaunchPresetServiceProvider);
    final cliPreferencesService = ref.read(
      hostCliLaunchPreferencesServiceProvider,
    );
    final host = await hostRepo.getById(widget.hostId);
    if (!mounted) return;
    _host = host;
    final presetState = await presetService.getPresetStateForHost(
      widget.hostId,
    );
    if (!mounted) return;
    _savedAgentPreset = presetState.preset;
    _hasUnsupportedAutoConnectAgentPreset = presetState.isUnsupported;
    final cliLaunchPreferences = await cliPreferencesService
        .getPreferencesForHost(widget.hostId);
    if (!mounted) return;
    _startClisInYoloMode = cliLaunchPreferences.startInYoloMode;
    DiagnosticsLogService.instance.info(
      'terminal.screen',
      'host_loaded',
      fields: {
        'hostId': widget.hostId,
        'hasHost': _host != null,
        'hasAutoConnectCommand':
            _host?.autoConnectCommand?.trim().isNotEmpty ?? false,
        'hasTmuxAutoAttach': _host?.tmuxSessionName?.trim().isNotEmpty ?? false,
      },
    );
    await _loadTheme(reason: 'initial_load');
    if (!mounted) return;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final validWidgetConnectionId =
        isCurrentNotificationProcessGeneration(
          widget.connectionProcessGeneration,
        )
        ? widget.connectionId
        : null;
    await sessions.waitForResumeLivenessProbe(
      hostId: widget.hostId,
      connectionId: validWidgetConnectionId,
    );
    if (!mounted) return;
    if (widget.continueTarget case final target?) {
      await _continueSession(target, sessions);
      return;
    }
    bool isReusableLiveSession(SshSession session) =>
        !session.isClosing &&
        sessions.getState(session.connectionId) == SshConnectionState.connected;
    List<SshSession> liveActiveSessions() => [
      for (final id in ref.read(activeSessionsProvider).keys)
        if (sessions.getSession(id) case final session?
            when isReusableLiveSession(session))
          session,
    ];

    var connectionId = validWidgetConnectionId;
    if (connectionId != null) {
      final preferredSession = sessions.getSessionForHost(
        connectionId,
        hostId: widget.hostId,
        processGeneration: widget.connectionProcessGeneration,
      );
      if (preferredSession == null ||
          !isReusableLiveSession(preferredSession)) {
        connectionId = null;
      }
    }
    final nativeTarget = _pendingInitialNativeAcpSessionKey;
    if (connectionId == null && nativeTarget != null) {
      connectionId = await resolveAcpNotificationConnection(
        target: nativeTarget,
        sessions: liveActiveSessions(),
        listWindows: (session, workspace) =>
            _monkeyMuxService.listWindows(session, workspace),
      );
      if (!mounted) return;
    }
    var forceNew = false;
    if (connectionId == null &&
        widget.connectionId == null &&
        host != null &&
        !widget.openedFromShare &&
        !widget.openedFromLink &&
        !widget.openedFromNotification &&
        nativeTarget == null &&
        _pendingInitialNativeAcpBridgeId == null) {
      // Host.projects excludes hosts configured with commands or snippets.
      final requested =
          widget.initialProjectName ?? widget.initialTmuxSessionName;
      final projects = host.projects;
      _selectedProject = requested == null
          ? projects.firstOrNull
          : projects.where((p) => p.name == requested).firstOrNull;
    }
    // SshService resolves the current credentials and jump chain before
    // choosing a terminal for a named project. Only explicit connection IDs
    // may resume a session without rechecking that configuration.
    if (_selectedProject == null && connectionId == null) {
      final choice = resolveMuxSessionConnection(
        hostId: widget.hostId,
        sessionName: _initialTmuxSessionName,
        connections: [
          for (final session in liveActiveSessions())
            (
              connectionId: session.connectionId,
              hostId: session.hostId,
              muxBackend: session.remoteMuxBackend,
              muxSessionName: session.remoteMuxSessionName,
              hasTerminal: session.terminal != null,
            ),
        ],
      );
      connectionId = choice.connectionId;
      forceNew = choice.forceNew;
      final pendingBridgeId = _pendingInitialNativeAcpBridgeId;
      if (connectionId == null && pendingBridgeId != null) {
        final bridgeConnectionId = await resolveAcpBridgeConnection(
          hostId: widget.hostId,
          bridgeId: pendingBridgeId,
          acpSessionRef: _pendingInitialNativeAcpSessionRef,
          sessions: liveActiveSessions(),
          listWindows: (session, workspace) =>
              _monkeyMuxService.listWindows(session, workspace),
        );
        if (!mounted) return;
        if (bridgeConnectionId != null) {
          connectionId = bridgeConnectionId;
          forceNew = false;
        }
      }
    }
    // A cancellation or explicit retry may have superseded the initial
    // lookup while the host, theme or existing mux sessions were loading.
    if (_connectionCancelled || initialGeneration != _connectGeneration) return;
    await _connect(
      preferredConnectionId: connectionId,
      forceNew: forceNew,
      shareConnect: shareConnect,
      initialShareCurrent: current,
    );
  }

  Future<void> _loadTheme({
    bool forceRemoteRefresh = false,
    String reason = 'load_theme',
  }) async {
    if (!mounted) return;

    final brightness = _resolveTerminalThemeBrightness();
    _lastThemeDependencyBrightness = brightness;
    final themeService = ref.read(terminalThemeServiceProvider);
    final monetizationState =
        ref.read(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final theme = await themeService.getThemeForHost(
      _host,
      brightness,
      allowHostOverride: monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      ),
    );

    if (!mounted) {
      return;
    }
    final didThemeChange = _currentTheme != theme;
    DiagnosticsLogService.instance.info(
      'terminal.theme',
      'loaded',
      fields: {
        'reason': reason,
        'connectionId': _connectionId,
        'forceRemoteRefresh': forceRemoteRefresh,
        'brightness': brightness.name,
        'didThemeChange': didThemeChange,
        'hasSessionOverride': _sessionThemeOverride != null,
      },
    );
    if (didThemeChange) {
      setState(() => _currentTheme = theme);
    } else {
      _currentTheme = theme;
    }
    _applyTerminalThemeToSession(
      theme,
      forceRemoteRefresh: forceRemoteRefresh,
      reason: reason,
    );
    if (_pendingTerminalThemeDependencyReload) {
      _scheduleTerminalThemeDependencyReload();
    }
  }

  Future<bool> _restoreSessionThemeOverride(
    SshSession session, {
    bool forceRemoteRefresh = false,
    String reason = 'restore_override',
  }) async {
    final brightness = _resolveTerminalThemeBrightness();
    final themeId = brightness == Brightness.dark
        ? session.terminalThemeDarkId
        : session.terminalThemeLightId;

    if (themeId == null) {
      if (mounted) {
        if (_sessionThemeOverride != null) {
          setState(() => _sessionThemeOverride = null);
        }
        _syncAppThemeOverrideFromSession(session);
      }
      if (forceRemoteRefresh) {
        await _loadTheme(
          forceRemoteRefresh: true,
          reason: '${reason}_fallback',
        );
        return true;
      }
      return false;
    }

    final themeService = ref.read(terminalThemeServiceProvider);
    final resolvedTheme = await themeService.getThemeById(themeId);
    if (!mounted) {
      return false;
    }
    if (resolvedTheme == null) {
      if (_sessionThemeOverride != null) {
        setState(() => _sessionThemeOverride = null);
      }
      return false;
    }
    if (_sessionThemeOverride != resolvedTheme) {
      setState(() => _sessionThemeOverride = resolvedTheme);
    } else {
      _sessionThemeOverride = resolvedTheme;
    }
    _applyTerminalThemeToSession(
      resolvedTheme,
      session: session,
      forceRemoteRefresh: forceRemoteRefresh,
      reason: reason,
    );
    _syncAppThemeOverrideFromSession(session);
    return true;
  }

  /// Shows the chat of the notification that opened this screen as this device
  /// has it, until the host is there.
  void _showNotificationChat() {
    final key = _pendingInitialNativeAcpSessionKey;
    final bridgeId = key?.bridgeId ?? _pendingInitialNativeAcpBridgeId;
    final reference = _pendingInitialNativeAcpSessionRef;
    if (!widget.openedFromNotification ||
        !_isConnecting ||
        _shownChat != null ||
        bridgeId == null ||
        (key == null && reference == null)) {
      return;
    }
    bool isWanted(String sessionId) => key != null
        ? sessionId == key.acpSessionId
        : pushNativeChat(bridgeId, sessionId)?.sessionRef == reference;
    final manager = ref.read(acpSessionManagerProvider);
    final chat =
        manager.state.sessions
            .where(
              (chat) =>
                  chat.key.hostId == widget.hostId &&
                  chat.key.bridgeId == bridgeId &&
                  (key == null || chat.key.providerId == key.providerId) &&
                  isWanted(chat.key.acpSessionId),
            )
            .firstOrNull ??
        manager.showSavedChat(
          hostId: widget.hostId,
          providerId: key?.providerId,
          bridgeId: bridgeId,
          matches: isWanted,
        );
    if (chat == null || !_onlyLostConnection(chat)) return;
    setState(() {
      _shownChat = chat.key;
      _notificationChatTarget = _pendingInitialTarget;
      _keepsBarSpace = true;
    });
  }

  /// Whether [chat] still has its conversation and can show that while it
  /// reattaches.
  bool _onlyLostConnection(AcpSessionState chat) =>
      chat.status == AcpConnectionStatus.detached &&
      chat.detachReason == AcpDetachReason.connectionLost &&
      chat.remoteWriter == null &&
      (chat.key == _shownChat || !chat.timeline.isEmpty);

  Future<void> _connect({
    int? preferredConnectionId,
    ShareConnect? shareConnect,
    bool Function()? initialShareCurrent,
    bool forceNew = false,
    bool showProgressDialog = false,
    List<Duration> retryDelays = const [],
  }) async {
    if (!mounted || _connectionCancelled) return;
    if (widget.initialProjectName != null && _selectedProject == null) {
      setState(() {
        _isConnecting = false;
        _error = missingProjectMessage;
      });
      return;
    }
    final connectGeneration = ++_connectGeneration;
    bool isCurrentConnect() =>
        mounted &&
        !_connectionCancelled &&
        !_sessionEndedCleanly &&
        connectGeneration == _connectGeneration;

    // Clean up any previous connection state before reconnecting.
    await _releaseShellStreams(awaitCancel: true);
    if (!isCurrentConnect()) return;
    if (initialShareCurrent?.call() == false) {
      _cancelConnectionAttempt();
      return;
    }
    _hideShellCompletionPopup();
    _clearOwnedTerminalCallbacks(dropHeldInput: true);
    _shell = null;
    // Allow the build-path safety-net call to fire once for the new session.
    _lastBuildAppliedTheme = null;

    setState(() {
      _isConnecting = true;
      _error = null;
      _connectionOpenedWorkingDirectory = null;
    });

    _sessionsNotifier = ref.read(activeSessionsProvider.notifier);
    _unconfirmedNotificationReuseConnectionId = null;
    _notificationTargetConfirmed = false;
    if (!widget.openedFromShare) {
      _showNotificationChat();
      // By the time the host names its windows, their chats are ready to show.
      unawaited(
        ref
            .read(acpSessionManagerProvider)
            .loadSavedChats(
              widget.hostId,
              firstBridgeId:
                  _pendingInitialNativeAcpSessionKey?.bridgeId ??
                  _pendingInitialNativeAcpBridgeId,
              onRead: () {
                if (isCurrentConnect()) _showNotificationChat();
              },
            ),
      );
    }

    Future<bool> openReusedSession(SshSession reusedSession) async {
      _connectionId = reusedSession.connectionId;
      // Routes from Connections carry only an ID. Preserve its workspace on
      // reopen and reconnect even when it differs from the host default.
      if (!widget.openedFromShare &&
          !widget.openedFromLink &&
          !widget.openedFromNotification &&
          _continuationTarget == null) {
        _selectedProject = _resumedProject(reusedSession);
      }
      if (widget.openedFromNotification && !_retriedNotificationReconnect) {
        _unconfirmedNotificationReuseConnectionId = reusedSession.connectionId;
      }
      await _sessionsNotifier!.syncBackgroundStatus();
      if (!isCurrentConnect() ||
          (_connectionId != null &&
              _connectionId != reusedSession.connectionId)) {
        return true;
      }
      final opened = await _openShell(
        reusedSession,
        connectGeneration: connectGeneration,
      );
      if (opened) {
        // Notification targets control the initial attachment. Once confirmed,
        // a later reconnect should keep the project that owns that session.
        if (widget.openedFromNotification) {
          _notificationTargetConfirmed = true;
          _selectedProject = _resumedProject(reusedSession);
        }
        return true;
      }
      if (_connectionCancelled) {
        _shell = null;
        unawaited(_releaseShellStreams());
        _clearOwnedTerminalCallbacks(dropHeldInput: true);
        _stopSharedClipboardSync();
        _sessionController.clearObservedSession(session: reusedSession);
        if (_connectionId == reusedSession.connectionId) {
          _connectionId = null;
        }
        return true;
      }
      if (!isCurrentConnect() ||
          (_connectionId != null &&
              _connectionId != reusedSession.connectionId)) {
        return true;
      }
      // The reused session closed before opening completed (for example from
      // a resume liveness probe); preserve any native target and open a fresh
      // connection instead of leaving the screen disconnected.
      _unconfirmedNotificationReuseConnectionId = null;
      _adoptPromotedProject(reusedSession);
      _rememberMonkeyMuxReconnectTarget(reusedSession);
      _preserveNativeTargetForReconnect(fallbackToActive: true);
      _nativeAcpWindowRequestGeneration++;
      _nativeAcpLaunchGeneration++;
      _cancelNativeAcpWindowOpen(abandon: true);
      _connectionId = null;
      if (_sessionsNotifier!.getSession(reusedSession.connectionId) != null) {
        await _disconnectConnection(reusedSession.connectionId);
        if (!isCurrentConnect()) {
          return true;
        }
      }
      setState(() {
        _clearTmuxState();
        _nativeAcpLaunchState = null;
        _isConnecting = true;
        _error = null;
      });
      return false;
    }

    var shouldForceNew = forceNew || _selectedProject != null;
    if (preferredConnectionId != null) {
      final existingSession = _sessionsNotifier!.getSessionForHost(
        preferredConnectionId,
        hostId: widget.hostId,
        processGeneration: preferredConnectionId == widget.connectionId
            ? widget.connectionProcessGeneration
            : null,
      );
      if (existingSession != null && !existingSession.isClosing) {
        if (await openReusedSession(existingSession)) {
          return;
        }
      }
      shouldForceNew = true;
    }

    final pendingRetries = [...retryDelays];
    while (true) {
      final monetizationState =
          ref.read(monetizationStateProvider).asData?.value ??
          ref.read(monetizationServiceProvider).currentState;

      if (!mounted || !isCurrentConnect()) return;
      final useHostThemeOverrides = monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      );
      final token = _connectionAttempt =
          !widget.openedFromShare && _holdsLinkPortForwards()
          ? SshConnectionCancellationToken.forLink()
          : SshConnectionCancellationToken(
              deferAutomaticForwarding: widget.openedFromShare,
              projectName: _selectedProject?.name,
            );
      final SshConnectionResult result;
      try {
        result = shareConnect != null
            ? await shareConnect(
                forceNew: shouldForceNew,
                cancellationToken: token,
                useHostThemeOverrides: useHostThemeOverrides,
              )
            : showProgressDialog && _host != null
            ? await connectToHostWithProgressDialog(
                context,
                ref,
                _host!,
                forceNew: shouldForceNew,
                cancellationToken: token,
              )
            : await _sessionsNotifier!.connect(
                widget.hostId,
                forceNew: shouldForceNew,
                cancellationToken: token,
                useHostThemeOverrides: useHostThemeOverrides,
              );
      } finally {
        if (identical(_connectionAttempt, token)) _connectionAttempt = null;
      }

      if (!mounted || connectGeneration != _connectGeneration) return;

      if (!result.success || result.connectionId == null) {
        if (result.unreachable && retryDelays.isNotEmpty) {
          if (_wasBackgrounded) {
            _reconnectOnReturn();
            return;
          }
          if (pendingRetries.isNotEmpty) {
            _waitingConnectGeneration = connectGeneration;
            await Future<void>.delayed(pendingRetries.removeAt(0));
            if (!isCurrentConnect()) return;
            _waitingConnectGeneration = null;
            continue;
          }
        }
        setState(() {
          _isConnecting = false;
          _connectionCancelled = result.cancelled;
          _error =
              result.error ??
              (result.cancelled ? 'Connection cancelled' : 'Connection failed');
        });
        return;
      }

      final session = _sessionsNotifier!.getSession(result.connectionId!);
      if (session == null) {
        _connectionId = result.connectionId;
        setState(() {
          _isConnecting = false;
          _error = 'Session not found';
        });
        _syncTerminalWakeLock(SshConnectionState.disconnected);
        return;
      }

      if (_connectionCancelled) {
        // The user cancelled while the attempt was still warming up, before a
        // cancellation token existed. Drop the session instead of opening it.
        final establishedConnectionId = result.connectionId;
        _connectionId = null;
        if (establishedConnectionId != null && !result.reusedConnection) {
          await _disconnectConnection(establishedConnectionId);
        }
        if (!mounted || connectGeneration != _connectGeneration) return;
        setState(() {
          _isConnecting = false;
          _error = 'Connection cancelled';
        });
        _syncTerminalWakeLock(SshConnectionState.disconnected);
        return;
      }

      if (result.reusedConnection &&
          (!shouldForceNew || _selectedProject != null)) {
        if (await openReusedSession(session)) {
          return;
        }
        shouldForceNew = true;
        continue;
      }

      _connectionId = result.connectionId;
      // The project can move between the initial host lookup and a reconnect.
      // Use the assignment actually resolved for this shell.
      if (session.project != null) _selectedProject = session.project;
      final opened = await _openShell(
        session,
        connectGeneration: connectGeneration,
      );
      if (opened) {
        if (widget.openedFromNotification) {
          _notificationTargetConfirmed = true;
        }
      } else {
        await _handleUnsuccessfulFreshShellOpen(
          session: session,
          reusedConnection: result.reusedConnection,
          connectGeneration: connectGeneration,
        );
      }
      return;
    }
  }

  Future<void> _handleUnsuccessfulFreshShellOpen({
    required SshSession session,
    required bool reusedConnection,
    required int connectGeneration,
  }) async {
    if (_connectionCancelled) {
      _shell = null;
      unawaited(_releaseShellStreams());
      _clearOwnedTerminalCallbacks(dropHeldInput: true);
      _stopSharedClipboardSync();
      _sessionController.clearObservedSession(session: session);
      if (_connectionId == session.connectionId) {
        _connectionId = null;
      }
      if (!reusedConnection) {
        await _disconnectConnection(session.connectionId);
      }
      if (mounted && connectGeneration == _connectGeneration) {
        setState(() {
          _isConnecting = false;
          _error = 'Connection cancelled';
        });
        _syncTerminalWakeLock(SshConnectionState.disconnected);
      }
      return;
    }

    if (!mounted || connectGeneration != _connectGeneration) {
      return;
    }

    // Invalidate the interrupted startup generation and clear `_isConnecting`
    // before scheduling resume recovery so a background disconnect during shell
    // startup cannot strand the connecting view.
    _connectGeneration++;
    _shell = null;
    unawaited(_releaseShellStreams());
    _clearOwnedTerminalCallbacks(dropHeldInput: true);
    _stopSharedClipboardSync();
    _sessionController.clearObservedSession(session: session);
    if (_wasBackgrounded) {
      setState(() {
        _isConnecting = false;
      });
      _connectionLostWhileBackgrounded = true;
      _syncTerminalWakeLock(SshConnectionState.disconnected);
      return;
    }
    setState(() {
      _isConnecting = false;
      _error ??= 'Connection closed';
    });
    _syncTerminalWakeLock(SshConnectionState.disconnected);
  }

  Future<bool> _openShell(SshSession session, {int? connectGeneration}) async {
    bool stillOwnsSession() =>
        mounted &&
        !_connectionCancelled &&
        (connectGeneration == null ||
            connectGeneration == _connectGeneration) &&
        identical(session, _activeSession()) &&
        !session.isClosing &&
        (_continuationTarget == null || _continuationCurrent);
    if (!stillOwnsSession()) return false;
    final returnsToChat = _returnsToShownChat;
    // Called once it is known which window there is.
    void finishReturn() {
      if (!stillOwnsSession()) return;
      if (_keepsBarSpace) setState(() => _keepsBarSpace = false);
      if (returnsToChat) _revealInitialMonkeyMuxWindow(session);
    }

    _clearInitialMonkeyMuxWindowWait();
    final hasExplicitInitialTarget =
        _continuationTarget != null ||
        _pendingInitialNativeAcpSessionKey != null ||
        _pendingInitialNativeAcpBridgeId != null ||
        _pendingInitialTmuxWindowTarget != null;
    final showShell =
        _pendingInitialShell &&
        !hasExplicitInitialTarget &&
        isCurrentNotificationProcessGeneration(
          widget.connectionProcessGeneration,
        ) &&
        session.connectionId == widget.connectionId &&
        session.remoteMuxBackend == null;
    _activeNativeAcpSessionKey = hasExplicitInitialTarget || showShell
        ? null
        : session.activeNativeAcpSessionKey;
    final needsDefaultWindow =
        !hasExplicitInitialTarget &&
        !widget.openedFromNotification &&
        !widget.openedFromLink &&
        !showShell &&
        !session.hasExplicitTerminalSelection &&
        _activeNativeAcpSessionKey == null;
    _defaultMuxWindow = needsDefaultWindow
        ? _DefaultMuxWindow(_nativeAcpNavigationGeneration)
        : null;
    final isMonkeyMuxSession =
        session.remoteMuxBackend == RemoteMuxBackend.monkeyMux ||
        _configuredRemoteMuxBackend(_host) == RemoteMuxBackend.monkeyMux;
    session.setTerminalParsingPaused(
      paused: _activeNativeAcpSessionKey != null && isMonkeyMuxSession,
    );

    try {
      final (:terminal, :reuseShell) = session.prepareTerminal();
      if (_defaultMuxWindow case final choice?) {
        // The first window list settles the choice, so load this before one
        // can arrive.
        choice.lastViewed = await ref
            .read(lastViewedWindowStoreProvider)
            .load(session.hostId);
        if (!stillOwnsSession()) return false;
      }
      final sharedClipboardEnabled = await ref.read(
        sharedClipboardProvider.future,
      );
      if (!stillOwnsSession()) return false;
      final sharedClipboardLocalReadEnabled = await ref.read(
        sharedClipboardLocalReadProvider.future,
      );
      if (!stillOwnsSession()) return false;
      final existingMuxBackend = reuseShell ? session.remoteMuxBackend : null;
      if (existingMuxBackend != null) {
        _activeMuxBackend = existingMuxBackend;
      }
      // An explicit normal open also clears a failed Continue attempt's hold.
      // Continue releases it only after the complete handoff succeeds.
      if (_continuationTarget == null) {
        session
          ..clipboardSharingEnabled = sharedClipboardEnabled
          ..localClipboardReadEnabled =
              sharedClipboardEnabled && sharedClipboardLocalReadEnabled
          ..clipboardAccessSuspended = false;
      }
      _terminal.removeListener(_onTerminalStateChanged);
      _terminal = terminal;
      _terminalVisibility.show(_terminal, session);
      _terminalHyperlinkTracker = session.terminalHyperlinkTracker;
      _observeSessionMetadata(session);
      _isUsingAltBuffer = _terminal.isUsingAltBuffer;
      _terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
      _lastObservedTerminalBufferRevision = _terminal.bufferRevision;
      _terminal.addListener(_onTerminalStateChanged);
      if (reuseShell) {
        // getShell can open a replacement after the original channel exits.
        // Continue must only bind the actual channel we checked on Home.
        final target = _continuationTarget;
        if (target != null && !target.matchesConnection(_host!, session)) {
          return false;
        }
        final shell = target == null
            ? await session.getShell()
            : session.resumableShell?.channel;
        if (shell == null || !stillOwnsSession()) return false;
        _shell = shell;
        _wireTerminalCallbacks(session);
        _applyTerminalThemeToSession(
          _resolveEffectiveTerminalTheme(),
          session: session,
          reason: 'open_existing_terminal',
        );
        final stillOwned = await _finishShellOpen(
          session,
          sharedClipboardEnabled: sharedClipboardEnabled,
          sharedClipboardLocalReadEnabled: sharedClipboardLocalReadEnabled,
          reusedTerminal: true,
          connectGeneration: connectGeneration,
        );
        if (!stillOwned) return false;
        if (showShell) {
          _pendingInitialShell = false;
          if (_activeNativeAcpSessionKey == null &&
              session.activeNativeAcpSessionKey != null) {
            ref
                .read(activeSessionsProvider.notifier)
                .updateSessionNativeAcpFocus(session.connectionId, key: null);
          }
        }

        if (_continuationTarget != null) {
          finishReturn();
          return true;
        }

        // Detect tmux on existing sessions too (may not have been detected
        // yet if the terminal was opened before tmux started). Reopening a
        // MonkeyMux workspace or a notification target keeps the retry schedule
        // so a single transient probe error after resume cannot hide the bar.
        if (!_isTmuxActive) {
          final expectMuxOnReopen =
              session.remoteMuxBackend == RemoteMuxBackend.monkeyMux ||
              _preferredTmuxSessionName(_host) != null ||
              (hasExplicitInitialTarget && widget.openedFromNotification);
          unawaited(
            _detectTmux(
              session,
              skipDelay: !expectMuxOnReopen,
              isReopeningExistingTerminal: true,
            ).whenComplete(finishReturn),
          );
        }
        return true;
      }

      _applyTerminalThemeToSession(
        _resolveEffectiveTerminalTheme(),
        session: session,
        reason: 'open_new_terminal',
      );
      final host = _host;
      final reserveMuxChromeBeforeActivation =
          host != null && _expectsPreparedMonkeyMuxOnInitialShell(host);
      final sessionFontSizeOverride = session.terminalFontSize;
      if (_reserveMuxChromeBeforeActivation !=
              reserveMuxChromeBeforeActivation ||
          _sessionFontSizeOverride != sessionFontSizeOverride) {
        setState(() {
          _reserveMuxChromeBeforeActivation = reserveMuxChromeBeforeActivation;
          _sessionFontSizeOverride = sessionFontSizeOverride;
        });
      }
      await _waitForInitialTerminalViewportLayout(
        refreshLayout: _reserveMuxChromeBeforeActivation,
      );
      if (!stillOwnsSession()) {
        return false;
      }
      final initialAutoConnect = await _prepareNewShellInitialAutoConnect(
        session,
      );
      if (!stillOwnsSession()) {
        initialAutoConnect.command?.orchestratorLease?.cancel();
        _settleWorktreeLaunch(launched: false);
        return false;
      }
      final startupCommand =
          initialAutoConnect.command?.backend == RemoteMuxBackend.monkeyMux
          ? initialAutoConnect.command
          : null;
      if (startupCommand == null) {
        initialAutoConnect.command?.orchestratorLease?.cancel();
      }
      if (startupCommand == null && _reserveMuxChromeBeforeActivation) {
        setState(() => _reserveMuxChromeBeforeActivation = false);
      }
      final handledInitialAutoConnect =
          initialAutoConnect.handled ||
          _suppressRemoteMuxDetectionConnectionId == session.connectionId;
      final viewportCellSize = _localTerminalViewportCellSize();
      final viewportPixelSize = _localTerminalViewportPixelSize();

      final startupOrchestratorLease = startupCommand?.orchestratorLease;
      final SSHSession shell;
      try {
        shell = await session.getShell(
          pty: SSHPtyConfig(
            width: viewportCellSize.columns,
            height: viewportCellSize.rows,
            pixelWidth: viewportPixelSize?.width ?? 0,
            pixelHeight: viewportPixelSize?.height ?? 0,
          ),
          requestPty:
              !(session.remoteIsWindows &&
                  startupCommand?.backend == RemoteMuxBackend.monkeyMux),
          command: startupCommand?.command,
          // If an exact attach loses its workspace, a fresh login shell is
          // a different destination. Let Continue reject the failed attach.
          returnToLoginShell:
              startupCommand != null && _continuationTarget == null,
        );
      } on Object {
        startupOrchestratorLease?.complete();
        rethrow;
      }
      // The attach command ran as the shell's startup command.
      _settleWorktreeLaunch(launched: true);
      if (!stillOwnsSession()) {
        startupOrchestratorLease?.complete();
        return false;
      }
      if (startupCommand != null && startupOrchestratorLease != null) {
        _trackPendingOrchestratorAttach(
          session,
          startupCommand.sessionName,
          startupOrchestratorLease,
        );
      }
      _shell = shell;
      DiagnosticsLogService.instance.info(
        'terminal',
        'shell_opened',
        fields: {
          'connectionId': session.connectionId,
          'reusedTerminal': false,
          'hasStartupCommand': startupCommand != null,
          if (startupCommand case final command?)
            'startupBackend': command.backend.storageValue,
        },
      );
      final pendingReplacement = _pendingMonkeyMuxServerReplacement;
      if (startupCommand?.backend == RemoteMuxBackend.monkeyMux &&
          pendingReplacement != null &&
          pendingReplacement.connectionId == session.connectionId &&
          pendingReplacement.sessionName == startupCommand?.sessionName) {
        _startMonkeyMuxServerReplacementRecovery(session, pendingReplacement);
      }

      _wireTerminalCallbacks(session);
      final stillOwned = await _finishShellOpen(
        session,
        sharedClipboardEnabled: sharedClipboardEnabled,
        sharedClipboardLocalReadEnabled: sharedClipboardLocalReadEnabled,
        reusedTerminal: false,
        connectGeneration: connectGeneration,
      );
      if (!stillOwned) {
        _completePendingOrchestratorAttach(connectionId: session.connectionId);
        return false;
      }

      if (_continuationTarget != null) {
        _suppressRemoteMuxDetectionConnectionId = null;
        finishReturn();
        return true;
      }

      // Start port forwards
      await _startPortForwards(session);
      if (!stillOwnsSession()) {
        _completePendingOrchestratorAttach(connectionId: session.connectionId);
        return false;
      }
      if (!handledInitialAutoConnect) {
        await _runAutoConnectCommand(session);
        if (!stillOwnsSession()) {
          _completePendingOrchestratorAttach(
            connectionId: session.connectionId,
          );
          return false;
        }
      }
      unawaited(_offerLinkPortForwards(session));

      // Detect tmux after the auto-connect command has had time to start.
      // A small delay ensures tmux has initialized if the auto-connect
      // command launches a tmux session.
      final suppressRemoteMuxDetection =
          _suppressRemoteMuxDetectionConnectionId == session.connectionId;
      if (suppressRemoteMuxDetection) {
        _suppressRemoteMuxDetectionConnectionId = null;
        _completePendingOrchestratorAttach(connectionId: session.connectionId);
        _activateWindowlessInitialNativeTargetIfNeeded(session);
        finishReturn();
      } else {
        final hasExpectedMuxSession =
            _preferredTmuxSessionName(_host) != null ||
            session.remoteMuxSessionName != null;
        unawaited(
          _detectTmux(
            session,
            skipDelay:
                !hasExpectedMuxSession &&
                _pendingInitialNativeAcpSessionKey != null,
          ).whenComplete(finishReturn),
        );
      }
      return true;
    } on _MonkeyMuxReconnectException {
      _monkeyMuxReconnectSessionName = null;
      _monkeyMuxReconnectAttachPending = false;
      DiagnosticsLogService.instance.warning(
        'terminal',
        'monkeymux_reconnect_prepare_failed',
        fields: {'connectionId': session.connectionId},
      );
      if (!stillOwnsSession()) return false;
      setState(() {
        _isConnecting = false;
        _error = 'Could not reconnect to the MonkeyMux workspace. Try again.';
      });
      return true;
    } on Object catch (e) {
      // The attach command never ran, so its worktree goes.
      _settleWorktreeLaunch(launched: false);
      _completePendingOrchestratorAttach(connectionId: session.connectionId);
      DiagnosticsLogService.instance.error(
        'terminal',
        'shell_open_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': e.runtimeType,
        },
      );
      if (!stillOwnsSession() ||
          _unconfirmedNotificationReuseConnectionId == session.connectionId) {
        return false;
      }
      setState(() {
        _isConnecting = false;
        _error = 'Failed to start shell. Try reconnecting.';
      });
      return true;
    }
  }

  /// Shared tail of [_openShell] once [session]'s shell is attached: clipboard
  /// sync, theme override, connected state, focus and the agent update check.
  /// Returns false when the screen stopped owning [session] midway.
  Future<bool> _finishShellOpen(
    SshSession session, {
    required bool sharedClipboardEnabled,
    required bool sharedClipboardLocalReadEnabled,
    required bool reusedTerminal,
    int? connectGeneration,
  }) async {
    bool stillOwnsSession() =>
        mounted &&
        !_connectionCancelled &&
        (connectGeneration == null ||
            connectGeneration == _connectGeneration) &&
        identical(session, _activeSession()) &&
        !session.isClosing &&
        _shell != null &&
        (_continuationTarget == null ||
            (_continuationCurrent &&
                ref.read(lastSessionProvider) == _continuationTarget &&
                identical(_shell, session.resumableShell?.channel)));
    if (!stillOwnsSession()) return false;
    if (_continuationTarget != null && !await _selectContinuation(session)) {
      return false;
    }
    await _applySharedClipboardSetting(
      enabled: sharedClipboardEnabled,
      allowLocalClipboardRead: sharedClipboardLocalReadEnabled,
      session: session,
      waitForInitialSync: false,
    );
    if (!stillOwnsSession()) return false;
    final restoring = _restoreSessionThemeOverride(
      session,
      forceRemoteRefresh: true,
      reason: reusedTerminal
          ? 'open_existing_restore_override'
          : 'open_new_restore_override',
    );
    if (_continuationTarget?.chat != null) {
      await _continuationToken.guard(restoring);
    } else {
      await restoring;
    }
    if (!stillOwnsSession()) return false;
    final target = _continuationTarget;
    if (target != null && target.window != null && target.chat == null) {
      final selected = await _findContinueWindow(target, session);
      if (!stillOwnsSession() || selected?.isActive != true) return false;
      ref
          .read(activeSessionsProvider.notifier)
          .updateSessionNativeAcpFocus(session.connectionId, key: null);
    }
    // A continued chat still has to prove it owns the same live attachment.
    // Keep the connecting screen up and defer focus and background work.
    if (_continuationTarget?.chat == null) {
      _showOpenedShell(session, reusedTerminal: reusedTerminal);
    }
    return true;
  }

  void _showOpenedShell(SshSession session, {required bool reusedTerminal}) {
    // A fresh MonkeyMux shell and the active-window report arrive on
    // separate channels. Leave the connecting view in place until the bar
    // chooses the initial surface. Do not block forwarding or detection.
    // A chat that is on screen stays until the search for its window is over.
    final returnsToChat =
        _returnsToShownChat && _activeNativeAcpSessionKey == null;
    if (returnsToChat ||
        !reusedTerminal &&
            _isTmuxActive &&
            _showTmuxBar &&
            _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
            _nativeAcpLaunchState == null &&
            _activeNativeAcpSessionKey == null &&
            activeTmuxWindow(_currentTmuxWindowsSnapshot ?? const []) == null) {
      // A slow or unavailable watch must not strand a usable shell.
      _initialMonkeyMuxWindowWait = Timer(
        returnsToChat
            ? const Duration(seconds: 12)
            : const Duration(milliseconds: 350),
        () => _revealInitialMonkeyMuxWindow(session),
      );
    }
    setState(() {
      _sessionFontSizeOverride = session.terminalFontSize;
      _isConnecting = false;
    });
    _syncTerminalWakeLock(SshConnectionState.connected);
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      _refreshTerminalAfterMonkeyMuxWindowChange(session);
      if (!reusedTerminal) {
        unawaited(
          prewarmAcpRemoteExecutables(session, monkeyMux: _monkeyMuxService),
        );
      }
    } else {
      _scheduleTerminalSizeRefresh();
    }
    if (_initialMonkeyMuxWindowWait == null) {
      _focusOpenedTerminal();
    }
    _scheduleAgentUpdateCheck(session, initialCheck: !reusedTerminal);
  }

  void _focusOpenedTerminal() {
    if (_activeNativeAcpSessionKey != null || _nativeAcpLaunchState != null) {
      return;
    }
    _restoreTerminalFocus(
      forceShowSystemKeyboard: widget.initiallyShowKeyboard,
    );
  }

  void _clearInitialMonkeyMuxWindowWait() {
    _initialMonkeyMuxWindowWait?.cancel();
    _initialMonkeyMuxWindowWait = null;
  }

  void _revealInitialMonkeyMuxWindow(SshSession session) {
    if (_initialMonkeyMuxWindowWait == null ||
        !mounted ||
        _connectionId != session.connectionId) {
      return;
    }
    setState(_clearInitialMonkeyMuxWindowWait);
    _focusOpenedTerminal();
  }

  /// Wire terminal onOutput/onResize callbacks for this screen instance.
  void _wireTerminalCallbacks(SshSession session) {
    _clearOwnedTerminalCallbacks();

    // Listen for shell close events.
    _doneSubscription = session.shellDoneStream.listen((_) {
      DiagnosticsLogService.instance.warning(
        'terminal',
        'shell_done_stream',
        fields: {'connectionId': session.connectionId},
      );
      if (mounted) {
        _handleShellClosed();
      }
    });
    _shellCommandCompletedSubscription = session.shellCommandCompletedStream
        .listen((_) => unawaited(_handleShellCommandCompleted(session)));
    _shellStdoutSubscription = session.shellStdoutStream.listen(
      _schedulePromptOutputImeResetCheck,
      onError: (Object error, StackTrace stackTrace) {
        if (kDebugMode) {
          debugPrint('Terminal stdout stream error: $error');
          debugPrint('$stackTrace');
        }
        DiagnosticsLogService.instance.error(
          'terminal',
          'stdout_listener_error',
          fields: {
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
      },
    );

    final enterPacer = TerminalEnterPacer(
      write: (output) {
        if (_shouldBlockInputForRestartingTerminalWindow(session)) {
          return;
        }
        try {
          session.writeToShell(output);
        } on Object catch (error) {
          DiagnosticsLogService.instance.warning(
            'terminal.input',
            'write_failed',
            fields: {
              'connectionId': session.connectionId,
              'errorType': error.runtimeType,
            },
          );
          unawaited(
            _cleanupUnexpectedDisconnect(
              session.connectionId,
              message: 'Connection became unresponsive. Reconnect to continue.',
            ),
          );
        }
      },
    );
    _terminalEnterPacer = enterPacer;

    void handleTerminalOutput(String output) {
      // Enter keystroke CRLF collapse lives in sendTerminalEnterInput so paste
      // and other producers of exact "\r\n" are not rewritten here.

      if (_shouldBlockInputForRestartingTerminalWindow(session)) {
        return;
      }
      if (_shouldSuppressMonkeyMuxTerminalControlInput(output)) {
        DiagnosticsLogService.instance.debug(
          'terminal.input',
          'monkeymux_stale_control_input_suppressed',
          fields: {'connectionId': session.connectionId},
        );
        return;
      }
      _clearDetectedSensitiveKeyboardPromptAfterInput(output);
      _handleTerminalOutputForShellCompletion(output);
      enterPacer.add(
        output,
        enter: isWritingTerminalEnterKey,
        keyboardSpace: isWritingKeyboardSpace,
      );
    }

    _terminalOutputHandler = handleTerminalOutput;
    _terminal.onOutput = handleTerminalOutput;

    void handleTerminalResize(
      int width,
      int height,
      int pixelWidth,
      int pixelHeight,
    ) {
      // The buffer reflows right after this callback without notifying
      // listeners, so an open search refreshes on its own timer. Path
      // underlines are tap targets too, so they follow in this frame.
      _scrollbackSearch?.terminalResized();
      _queueVisibleTerminalPathUnderlineRefresh();
      session.updateTerminalWindowMetrics(
        columns: width,
        rows: height,
        pixelWidth: pixelWidth,
        pixelHeight: pixelHeight,
      );
      // Layout can change while the old shell is closed and its replacement
      // is still opening. Keep the metrics, but wait to resize the new shell.
      if (_isReopeningShell) {
        return;
      }
      try {
        session.resizeShell(width, height, pixelWidth, pixelHeight);
      } on Object catch (error) {
        DiagnosticsLogService.instance.warning(
          'terminal.resize',
          'resize_failed',
          fields: {
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
        unawaited(
          _cleanupUnexpectedDisconnect(
            session.connectionId,
            message: 'Connection became unresponsive. Reconnect to continue.',
          ),
        );
        return;
      }
      if (!_suppressMonkeyMuxResizeSyncFromTerminalRefresh) {
        _monkeyMuxHostGridReconcileAttempts = 0;
        _monkeyMuxBlankPaneRecoveryAttempts = 0;
        if (session.monkeyMuxViewportClippingEnabled &&
            (_terminal.viewWidth != width || _terminal.viewHeight != height)) {
          // The shared grid disagrees with this viewport, so the duplicate-size
          // cache must not silence the correction.
          _lastMonkeyMuxResizeSync = null;
        }
        _scheduleMonkeyMuxResizeSync(session, columns: width, rows: height);
        if (!_isSettlingTerminalMetricsAfterAppResume) {
          _scheduleMonkeyMuxResizeRedrawFollowUp(session);
        }
      }
    }

    _terminalResizeHandler = handleTerminalResize;
    _terminal.onResize = handleTerminalResize;

    void handleTerminalHostResize(int width, int height) {
      if (session.remoteMuxBackend != RemoteMuxBackend.monkeyMux) {
        return;
      }
      if (!session.monkeyMuxViewportClippingEnabled) {
        session.monkeyMuxViewportClippingEnabled = true;
        DiagnosticsLogService.instance.debug(
          'monkeymux.viewport',
          'clipping_enabled',
          fields: {
            'connectionId': session.connectionId,
            'columns': width,
            'rows': height,
          },
        );
        if (mounted) {
          setState(() {});
        }
      }
      _reconcileMonkeyMuxHostGrid(session, columns: width, rows: height);
    }

    _terminalHostResizeHandler = handleTerminalHostResize;
    _terminal.onHostResize = handleTerminalHostResize;
    if (_terminal.hostResizeGeneration > 0) {
      handleTerminalHostResize(_terminal.viewWidth, _terminal.viewHeight);
    }
    _terminalWithOwnedCallbacks = _terminal;
  }

  Future<void> _handleShellCommandCompleted(SshSession session) async {
    if (!mounted ||
        _connectionId != session.connectionId ||
        !_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    final reconnectAttempt = _monkeyMuxReconnectAttachPending;
    final failedBeforeWindowState =
        shouldFallbackFromUnestablishedMonkeyMuxAttach(
          reconnectAttempt: reconnectAttempt,
          attachEstablished: _monkeyMuxAttachEstablished,
        );
    _monkeyMuxReconnectAttachPending = false;
    if (reconnectAttempt) {
      _monkeyMuxReconnectSessionName = null;
    } else if (failedBeforeWindowState) {
      _clearTmuxState();
    } else {
      _rememberMonkeyMuxReconnectTarget(session);
    }
    DiagnosticsLogService.instance.warning(
      'terminal',
      reconnectAttempt
          ? 'monkeymux_reconnect_attach_completed'
          : failedBeforeWindowState
          ? 'monkeymux_attach_failed_before_window_state'
          : 'monkeymux_attach_completed',
      fields: {'connectionId': session.connectionId},
    );
    setState(() {
      if (reconnectAttempt) {
        _clearTmuxState();
      }
      _isConnecting = false;
      _error = failedBeforeWindowState
          ? null
          : reconnectAttempt
          ? 'The MonkeyMux workspace is no longer available. Reconnect to '
                'start it again.'
          : 'MonkeyMux disconnected. Reconnect to continue.';
    });
    if (!failedBeforeWindowState) {
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
      _terminalFocusNode.unfocus();
    }

    try {
      final replacementShell = await session.getShell();
      if (mounted && _connectionId == session.connectionId) {
        _shell = replacementShell;
        if (failedBeforeWindowState) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'MonkeyMux could not start. Connected to a login shell instead.',
              ),
            ),
          );
          _restoreTerminalFocus(
            forceShowSystemKeyboard: widget.initiallyShowKeyboard,
          );
        }
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'terminal',
        'monkeymux_login_fallback_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  /// Releases the terminal callbacks this screen installed. Input the pacer
  /// still holds back goes out on its own once its wait has passed, since the
  /// session can outlive this screen; [dropHeldInput] discards it instead, for
  /// a session that is being replaced or has been lost.
  void _clearOwnedTerminalCallbacks({bool dropHeldInput = false}) {
    if (dropHeldInput) {
      _terminalEnterPacer?.dispose();
    }
    _terminalEnterPacer = null;
    final terminal = _terminalWithOwnedCallbacks;
    final outputHandler = _terminalOutputHandler;
    if (terminal != null &&
        outputHandler != null &&
        identical(terminal.onOutput, outputHandler)) {
      terminal.onOutput = null;
    }
    _terminalOutputHandler = null;

    final resizeHandler = _terminalResizeHandler;
    if (terminal != null &&
        resizeHandler != null &&
        identical(terminal.onResize, resizeHandler)) {
      terminal.onResize = null;
    }
    _terminalResizeHandler = null;

    final hostResizeHandler = _terminalHostResizeHandler;
    if (terminal != null &&
        hostResizeHandler != null &&
        identical(terminal.onHostResize, hostResizeHandler)) {
      terminal.onHostResize = null;
    }
    _terminalHostResizeHandler = null;
    _terminalWithOwnedCallbacks = null;
  }

  void _scheduleTerminalSizeRefresh({
    bool forceDisplayRefresh = false,
    bool revealLatestOutput = false,
    bool suppressMonkeyMuxResizeSync = false,
    bool suppressAutoScroll = false,
  }) {
    _pendingTerminalSizeRefreshForcesDisplayRefresh =
        _pendingTerminalSizeRefreshForcesDisplayRefresh ||
        forceDisplayRefresh ||
        revealLatestOutput;
    _pendingTerminalSizeRefreshRevealsLatestOutput =
        _pendingTerminalSizeRefreshRevealsLatestOutput || revealLatestOutput;
    _pendingTerminalSizeRefreshSuppressesMonkeyMuxResizeSync =
        _pendingTerminalSizeRefreshSuppressesMonkeyMuxResizeSync ||
        suppressMonkeyMuxResizeSync;
    _pendingTerminalSizeRefreshSuppressesAutoScroll =
        _pendingTerminalSizeRefreshSuppressesAutoScroll || suppressAutoScroll;
    if (_isTerminalSizeRefreshQueued) {
      return;
    }
    _isTerminalSizeRefreshQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _isTerminalSizeRefreshQueued = false;
      final forceDisplayRefresh =
          _pendingTerminalSizeRefreshForcesDisplayRefresh;
      final shouldRevealLatestOutput =
          _pendingTerminalSizeRefreshRevealsLatestOutput;
      final shouldSuppressMonkeyMuxResizeSync =
          _pendingTerminalSizeRefreshSuppressesMonkeyMuxResizeSync;
      final shouldSuppressAutoScroll =
          _pendingTerminalSizeRefreshSuppressesAutoScroll;
      _pendingTerminalSizeRefreshForcesDisplayRefresh = false;
      _pendingTerminalSizeRefreshRevealsLatestOutput = false;
      _pendingTerminalSizeRefreshSuppressesMonkeyMuxResizeSync = false;
      _pendingTerminalSizeRefreshSuppressesAutoScroll = false;
      if (!mounted) {
        return;
      }
      final revealLatestOutput =
          shouldRevealLatestOutput && !_isTerminalOutputFollowPaused;
      final terminalView = _terminalViewKey.currentState;
      _suppressMonkeyMuxResizeSyncFromTerminalRefresh =
          shouldSuppressMonkeyMuxResizeSync;
      _suppressTerminalAutoScrollFromTerminalRefresh = shouldSuppressAutoScroll;
      try {
        if (forceDisplayRefresh) {
          terminalView?.refreshTerminalDisplay(
            revealLatestOutput: revealLatestOutput,
          );
        } else {
          terminalView?.refreshTerminalSize();
        }
      } finally {
        _suppressMonkeyMuxResizeSyncFromTerminalRefresh = false;
        _suppressTerminalAutoScrollFromTerminalRefresh = false;
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Re-asserts the local viewport when MonkeyMux publishes a smaller grid.
  ///
  /// Once viewport clipping is on, the terminal buffer is sized entirely by the
  /// server's private host-resize sequence while Flutter keeps painting its own
  /// viewport. If the published grid is smaller than the viewport, output is
  /// laid out into too few cells and the remainder renders blank, and nothing
  /// corrects it because the client never resizes its own buffer again. Rather
  /// than depending on every publish being perfectly ordered, push the real
  /// viewport back whenever the grid is short: the server answers with a
  /// matching grid, so the exchange settles instead of staying corrupted until
  /// the user happens to resize.
  ///
  /// A larger published grid is left alone; that is clipping doing its job for
  /// a bigger peer client.
  void _reconcileMonkeyMuxHostGrid(
    SshSession session, {
    required int columns,
    required int rows,
  }) {
    if (!mounted || _connectionId != session.connectionId) {
      return;
    }
    final viewport = _terminalViewKey.currentState?.viewportCellSize;
    if (viewport == null || viewport.columns <= 0 || viewport.rows <= 0) {
      return;
    }
    if (viewport.columns <= columns && viewport.rows <= rows) {
      _monkeyMuxHostGridReconcileAttempts = 0;
      return;
    }
    if (_monkeyMuxHostGridReconcileAttempts >=
        _monkeyMuxHostGridReconcileLimit) {
      return;
    }
    _monkeyMuxHostGridReconcileAttempts += 1;
    // The duplicate-size cache exists to suppress viewport spam, but here the
    // server has demonstrably diverged from this client, so the very same
    // dimensions must be allowed onto the wire again.
    _lastMonkeyMuxResizeSync = null;
    DiagnosticsLogService.instance.info(
      'monkeymux.viewport',
      'grid_reconcile',
      fields: {
        'connectionId': session.connectionId,
        'publishedColumns': columns,
        'publishedRows': rows,
        'viewportColumns': viewport.columns,
        'viewportRows': viewport.rows,
        'attempt': _monkeyMuxHostGridReconcileAttempts,
      },
    );
    _scheduleMonkeyMuxResizeSync(
      session,
      columns: viewport.columns,
      rows: viewport.rows,
    );
  }

  /// Whether the terminal is showing nothing at all.
  ///
  /// A MonkeyMux replay clears the screen and its scrollback before the pane's
  /// new content arrives, so an entirely empty buffer means that content never
  /// came.
  bool _monkeyMuxTerminalRendersNothing() {
    final lines = _terminal.buffer.lines;
    for (var row = 0; row < lines.length; row++) {
      if (lines[row].getTrimmedLength() != 0) {
        return false;
      }
    }
    return true;
  }

  /// Asks the server to repaint a pane that came up blank.
  ///
  /// For panes whose foreground app owns its own pixels, MonkeyMux clears the
  /// client and relies on that app repainting in response to a resize. When the
  /// app coalesces or ignores that resize the pane stays empty, and because the
  /// grid is already correct nothing else on either side has a reason to speak
  /// up: the blank screen is a stable state that only an unrelated real resize
  /// (opening the keyboard) escapes. Detecting emptiness gives the client the
  /// evidence it needs to ask for the frame it never received.
  void _recoverBlankMonkeyMuxPane(
    SshSession session, {
    required String reason,
  }) {
    if (!mounted || _connectionId != session.connectionId) {
      return;
    }
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux &&
        session.remoteMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    // Native chats deliberately pause the hidden terminal's parser. Its
    // empty buffer says nothing about whether a replay reached the screen.
    if (_activeNativeAcpSessionKey != null || _nativeAcpLaunchState != null) {
      return;
    }
    if (!_monkeyMuxTerminalRendersNothing()) {
      _monkeyMuxBlankPaneRecoveryAttempts = 0;
      return;
    }
    if (_monkeyMuxBlankPaneRecoveryAttempts >=
        _monkeyMuxBlankPaneRecoveryLimit) {
      return;
    }
    _monkeyMuxBlankPaneRecoveryAttempts += 1;
    DiagnosticsLogService.instance.info(
      'monkeymux.redraw',
      'blank_pane_recovery',
      fields: {
        'connectionId': session.connectionId,
        'reason': reason,
        'attempt': _monkeyMuxBlankPaneRecoveryAttempts,
      },
    );
    unawaited(
      _syncActiveMonkeyMuxTerminalSize(session, refreshVisibleTerminal: true),
    );
  }

  bool _isMonkeyMuxSession(SshSession? session) =>
      _activeMuxBackend == RemoteMuxBackend.monkeyMux ||
      session?.remoteMuxBackend == RemoteMuxBackend.monkeyMux;

  bool _isWindowsMonkeyMuxSession(SshSession? session) =>
      session != null &&
      session.remoteIsWindows &&
      _isMonkeyMuxSession(session);

  void _refreshTerminalAfterWindowsMonkeyMuxResume() {
    _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
    _monkeyMuxResizeRedrawFollowUpTimer = null;
    _followNextLiveOutputWithoutScrolling();
    _scheduleTerminalSizeRefresh(
      forceDisplayRefresh: true,
      suppressMonkeyMuxResizeSync: true,
      suppressAutoScroll: true,
    );
  }

  void _beginAppResumeTerminalMetricsSettle() {
    _isSettlingTerminalMetricsAfterAppResume = true;
    _scheduleAppResumeTerminalMetricsSettleEnd();
  }

  void _scheduleAppResumeTerminalMetricsSettleEnd() {
    _appResumeTerminalMetricsSettleTimer?.cancel();
    _appResumeTerminalMetricsSettleTimer = Timer(
      _appResumeTerminalMetricsSettleDelay,
      () {
        _appResumeTerminalMetricsSettleTimer = null;
        _isSettlingTerminalMetricsAfterAppResume = false;
      },
    );
  }

  void _endAppResumeTerminalMetricsSettle() {
    _appResumeTerminalMetricsSettleTimer?.cancel();
    _appResumeTerminalMetricsSettleTimer = null;
    _isSettlingTerminalMetricsAfterAppResume = false;
  }

  void _refreshTerminalAfterMonkeyMuxWindowChange(SshSession session) {
    // A window switch, create, or reattach redraws the screen fresh, so any
    // image the client still lacks should be re-requested for the new view;
    // clear the per-visit request tracking (and cancel a pending debounce).
    _resetMissingImageRecoveryState();
    // The MonkeyMux helper owns the replay/redraw for attach, select, create,
    // and active-window close. A second app-triggered redraw here competes with
    // that replay and can expose old alternate-screen output as visible scroll.
    _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
    _monkeyMuxResizeRedrawFollowUpTimer = null;
    _followNextLiveOutputWithoutScrolling();
    _scheduleTerminalSizeRefresh(
      forceDisplayRefresh: true,
      suppressMonkeyMuxResizeSync: true,
      suppressAutoScroll: true,
    );
    // The helper owns the synthetic redraw for a window switch. Do not request
    // another remote redraw here: long agent transcripts can produce hundreds
    // of kilobytes per repaint. The settled callbacks below only relayout and
    // repaint the already-received local buffer.
    _scheduleMonkeyMuxSettledRedrawDisplayRefreshes(
      session,
      reason: 'window_change_replay',
    );
    final generation = _monkeyMuxRefreshAndResizeGeneration;
    _monkeyMuxWindowRefreshFollowUpTimer?.cancel();
    _monkeyMuxWindowRefreshFollowUpTimer = Timer(
      const Duration(milliseconds: 50),
      () {
        _monkeyMuxWindowRefreshFollowUpTimer = null;
        if (!mounted ||
            generation != _monkeyMuxRefreshAndResizeGeneration ||
            _isTerminalOutputFollowPaused ||
            _connectionId != session.connectionId) {
          return;
        }
        _followNextLiveOutputWithoutScrolling();
        _scheduleTerminalSizeRefresh(
          forceDisplayRefresh: true,
          suppressMonkeyMuxResizeSync: true,
          suppressAutoScroll: true,
        );
      },
    );
  }

  /// Debounces a demand-driven recovery of Kitty images the terminal references
  /// but does not hold.
  ///
  /// Fires from every terminal content change (window switch replay, reconnect
  /// replay, and an agent CLI scrolling its own view), coalescing bursts of
  /// output so the resolve scan and any control request run only once the screen
  /// settles.
  void _scheduleMissingImageRecoveryRequest() {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    if (_missingImageRecoveryInFlight) {
      _missingImageRecoveryRescanPending = true;
      return;
    }
    var delay = _missingImageRecoveryDebounce;
    final retryNotBefore = _missingImageRecoveryRetryNotBefore;
    if (retryNotBefore != null) {
      final remaining = retryNotBefore.difference(DateTime.now());
      if (remaining > delay) {
        delay = remaining;
      } else {
        _missingImageRecoveryRetryNotBefore = null;
      }
    }
    _missingImageRequestTimer?.cancel();
    _missingImageRequestTimer = Timer(delay, _requestMissingImagesNow);
    if (_missingImageRecoveryRetryNotBefore == null) {
      _missingImageRequestDeadlineTimer ??= Timer(
        _missingImageRecoveryMaxWait,
        _requestMissingImagesNow,
      );
    }
  }

  void _requestMissingImagesNow() {
    _missingImageRequestTimer?.cancel();
    _missingImageRequestTimer = null;
    _missingImageRequestDeadlineTimer?.cancel();
    _missingImageRequestDeadlineTimer = null;
    if (!mounted || _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    if (_missingImageRecoveryInFlight) {
      _missingImageRecoveryRescanPending = true;
      return;
    }
    final unresolved = _terminal.unresolvedPlaceholderImageIds();
    if (unresolved.isEmpty) {
      _missingImageRecoveryRetryCount = 0;
      _missingImageRecoveryRetryNotBefore = null;
      return;
    }
    final toRequest = <int>[
      for (final id in unresolved)
        if (!_requestedMissingImageIds.contains(id)) id,
    ];
    if (toRequest.isEmpty) {
      return;
    }
    final session = _activeSession();
    if (session == null) {
      return;
    }
    final sessionName = _activeMonkeyMuxSessionName(session);
    if (sessionName == null) {
      return;
    }
    _requestedMissingImageIds.addAll(toRequest);
    final recoveryGeneration = _missingImageRecoveryGeneration;
    _missingImageRecoveryInFlight = true;
    _missingImageRecoveryRescanPending = false;
    DiagnosticsLogService.instance.debug(
      'terminal.graphics',
      'request_missing_images',
      fields: {
        'connectionId': session.connectionId,
        'requested': toRequest.length,
        'unresolved': unresolved.length,
      },
    );
    unawaited(
      _recoverMissingImages(
        session,
        sessionName,
        toRequest.toSet(),
        recoveryGeneration,
      ),
    );
  }

  Future<void> _recoverMissingImages(
    SshSession session,
    String sessionName,
    Set<int> requestedIds,
    int recoveryGeneration,
  ) async {
    try {
      final result = await _monkeyMuxService.requestImages(
        session,
        sessionName,
        requestedIds,
      );
      if (!mounted ||
          recoveryGeneration != _missingImageRecoveryGeneration ||
          _connectionId != session.connectionId ||
          _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
        return;
      }
      final retryIds = result.retryableUnserved(requestedIds);
      DiagnosticsLogService.instance.debug(
        'terminal.graphics',
        'request_missing_images_complete',
        fields: {
          'connectionId': session.connectionId,
          'requested': requestedIds.length,
          'served': result.served.length,
          'unserved': requestedIds.length - result.served.length,
          'retryable': result.retryableFailure,
        },
      );
      if (!result.retryableFailure || retryIds.isEmpty) {
        _missingImageRecoveryRetryCount = 0;
        _missingImageRecoveryRetryNotBefore = null;
        return;
      }
      if (_missingImageRecoveryRetryCount >= _missingImageRecoveryRetryLimit) {
        DiagnosticsLogService.instance.warning(
          'terminal.graphics',
          'request_missing_images_retry_exhausted',
          fields: {
            'connectionId': session.connectionId,
            'count': retryIds.length,
          },
        );
        return;
      }
      _missingImageRecoveryRetryCount++;
      _requestedMissingImageIds.removeAll(retryIds);
      _missingImageRecoveryRetryNotBefore = DateTime.now().add(
        _missingImageRecoveryRetryDelay * _missingImageRecoveryRetryCount,
      );
      DiagnosticsLogService.instance.debug(
        'terminal.graphics',
        'request_missing_images_retry_scheduled',
        fields: {
          'connectionId': session.connectionId,
          'count': retryIds.length,
          'attempt': _missingImageRecoveryRetryCount,
        },
      );
      _missingImageRecoveryRescanPending = true;
    } finally {
      _missingImageRecoveryInFlight = false;
      if (mounted && _missingImageRecoveryRescanPending) {
        _missingImageRecoveryRescanPending = false;
        _scheduleMissingImageRecoveryRequest();
      }
    }
  }

  void _resetMissingImageRecoveryState() {
    _missingImageRequestTimer?.cancel();
    _missingImageRequestTimer = null;
    _missingImageRequestDeadlineTimer?.cancel();
    _missingImageRequestDeadlineTimer = null;
    _requestedMissingImageIds.clear();
    _missingImageRecoveryRetryNotBefore = null;
    _missingImageRecoveryRetryCount = 0;
    _missingImageRecoveryRescanPending = _missingImageRecoveryInFlight;
    _missingImageRecoveryGeneration++;
  }

  /// Throttles the remote MonkeyMux resize so pinch-zoom follows in real time
  /// without flooding the SSH connection.
  ///
  /// The local view scales every frame regardless; this only governs how often
  /// the remote is told the new size. The first change is sent immediately, then
  /// at most one resize is in flight at a time and no more than the cadence for
  /// the active transport. The latest requested [columns]/[rows] are remembered
  /// and sent as soon as the in-flight send and cooldown clear, so the remote
  /// always ends up matching the settled gesture.
  void _scheduleMonkeyMuxResizeSync(
    SshSession session, {
    required int columns,
    required int rows,
  }) {
    if (!_isMonkeyMuxSession(session)) {
      return;
    }
    final sessionName = _activeMonkeyMuxSessionName(session);
    if (sessionName == null) {
      return;
    }
    _monkeyMuxResizeSyncColumns = columns;
    _monkeyMuxResizeSyncRows = rows;
    if (_monkeyMuxService.hasLiveControlChannel(session, sessionName)) {
      // The persistent MonkeyMux control channel is already up, so this update
      // does not allocate a short-lived SSH exec channel. Keep it smooth (~30fps)
      // but still coalesce to the latest size so remote TUIs don't receive a
      // stale backlog after the gesture has moved on.
      if (_monkeyMuxResizeSyncInFlight) {
        _monkeyMuxResizeSyncPending = true;
        return;
      }
      if (_monkeyMuxResizeSyncThrottled) {
        _monkeyMuxResizeSyncPending = true;
        return;
      }
      _sendMonkeyMuxResizeSyncNow(
        session,
        minGap: _monkeyMuxLiveResizeSyncMinGap,
      );
      return;
    }
    // A send is on the wire or we're inside the throttle window: just record
    // that a newer size is wanted; it goes out when the guards clear.
    if (_monkeyMuxResizeSyncInFlight || _monkeyMuxResizeSyncThrottled) {
      _monkeyMuxResizeSyncPending = true;
      return;
    }
    _sendMonkeyMuxResizeSyncNow(
      session,
      minGap: _monkeyMuxFallbackResizeSyncMinGap,
    );
  }

  String? _activeMonkeyMuxSessionName(SshSession session) {
    final sessionName = _tmuxSessionName ?? session.remoteMuxSessionName;
    return sessionName == null || sessionName.trim().isEmpty
        ? null
        : sessionName;
  }

  void _sendMonkeyMuxResizeSyncNow(
    SshSession session, {
    required Duration minGap,
  }) {
    final columns = _monkeyMuxResizeSyncColumns;
    final rows = _monkeyMuxResizeSyncRows;
    if (columns == null || rows == null) {
      return;
    }
    final connectionId = session.connectionId;
    final generation = _monkeyMuxRefreshAndResizeGeneration;
    _monkeyMuxResizeSyncInFlight = true;
    _monkeyMuxResizeSyncThrottled = true;
    _monkeyMuxResizeSyncCooldownTimer?.cancel();
    _monkeyMuxResizeSyncCooldownTimer = Timer(minGap, () {
      _monkeyMuxResizeSyncCooldownTimer = null;
      if (generation != _monkeyMuxRefreshAndResizeGeneration) {
        return;
      }
      _monkeyMuxResizeSyncThrottled = false;
      _maybeSendPendingMonkeyMuxResizeSync(session, connectionId);
    });
    unawaited(() async {
      try {
        await _syncActiveMonkeyMuxTerminalSize(
          session,
          columns: columns,
          rows: rows,
        );
      } finally {
        if (generation == _monkeyMuxRefreshAndResizeGeneration) {
          _monkeyMuxResizeSyncInFlight = false;
          _maybeSendPendingMonkeyMuxResizeSync(session, connectionId);
        }
      }
    }());
  }

  void _maybeSendPendingMonkeyMuxResizeSync(
    SshSession session,
    int connectionId,
  ) {
    if (!mounted ||
        _connectionId != connectionId ||
        !_monkeyMuxResizeSyncPending ||
        _monkeyMuxResizeSyncInFlight ||
        _monkeyMuxResizeSyncThrottled) {
      return;
    }
    _monkeyMuxResizeSyncPending = false;
    final columns = _monkeyMuxResizeSyncColumns;
    final rows = _monkeyMuxResizeSyncRows;
    if (columns == null || rows == null) {
      return;
    }
    _scheduleMonkeyMuxResizeSync(session, columns: columns, rows: rows);
  }

  void _scheduleMonkeyMuxResizeRedrawFollowUp(SshSession session) {
    if (!_isMonkeyMuxSession(session)) {
      return;
    }
    if (_wasBackgrounded || _isSettlingTerminalMetricsAfterAppResume) {
      _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
      _monkeyMuxResizeRedrawFollowUpTimer = null;
      return;
    }
    final connectionId = session.connectionId;
    final generation = _monkeyMuxRefreshAndResizeGeneration;
    final outputSequence = session.shellOutputChunkSequence;
    _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
    _monkeyMuxResizeRedrawFollowUpTimer = Timer(
      _monkeyMuxResizeRedrawFollowUpDelay,
      () {
        _monkeyMuxResizeRedrawFollowUpTimer = null;
        if (!mounted ||
            generation != _monkeyMuxRefreshAndResizeGeneration ||
            _connectionId != connectionId) {
          return;
        }
        if (session.shellOutputChunkSequence != outputSequence) {
          // The resize reached the foreground app and it repainted. Forcing
          // another redraw would make it lay out and re-emit its whole frame a
          // second time for nothing, which on a long agent transcript is
          // hundreds of kilobytes over the wire.
          return;
        }
        unawaited(
          _syncActiveMonkeyMuxTerminalSize(
            session,
            refreshVisibleTerminal: true,
          ),
        );
      },
    );
  }

  void _scheduleMonkeyMuxPostRedrawDisplayRefresh(int connectionId) {
    final generation = _monkeyMuxRefreshAndResizeGeneration;
    _monkeyMuxPostRedrawDisplayRefreshTimer?.cancel();
    _monkeyMuxPostRedrawDisplayRefreshTimer = Timer(
      _monkeyMuxPostRedrawDisplayRefreshDelay,
      () {
        _monkeyMuxPostRedrawDisplayRefreshTimer = null;
        if (!mounted ||
            generation != _monkeyMuxRefreshAndResizeGeneration ||
            _connectionId != connectionId) {
          return;
        }
        _refreshTerminalDisplayAfterMonkeyMuxRedraw(
          connectionId: connectionId,
          reason: 'post_redraw',
        );
      },
    );
  }

  void _scheduleMonkeyMuxSettledRedrawDisplayRefreshes(
    SshSession session, {
    required String reason,
  }) {
    if (!_isMonkeyMuxSession(session)) {
      return;
    }
    _cancelMonkeyMuxSettledRedrawDisplayRefreshes();
    final connectionId = session.connectionId;
    final generation = ++_monkeyMuxSettledRedrawDisplayRefreshGeneration;
    for (final delay in _monkeyMuxSettledRedrawDisplayRefreshDelays) {
      late final Timer timer;
      timer = Timer(delay, () {
        _monkeyMuxSettledRedrawDisplayRefreshTimers.remove(timer);
        if (!mounted ||
            _connectionId != connectionId ||
            generation != _monkeyMuxSettledRedrawDisplayRefreshGeneration) {
          return;
        }
        _refreshTerminalDisplayAfterMonkeyMuxRedraw(
          connectionId: connectionId,
          reason: reason,
          delay: delay,
        );
        _recoverBlankMonkeyMuxPane(session, reason: reason);
      });
      _monkeyMuxSettledRedrawDisplayRefreshTimers.add(timer);
    }
  }

  void _cancelMonkeyMuxSettledRedrawDisplayRefreshes() {
    _monkeyMuxSettledRedrawDisplayRefreshGeneration += 1;
    for (final timer in _monkeyMuxSettledRedrawDisplayRefreshTimers) {
      timer.cancel();
    }
    _monkeyMuxSettledRedrawDisplayRefreshTimers.clear();
  }

  void _cancelMonkeyMuxRefreshAndResizeState() {
    _clearInitialMonkeyMuxWindowWait();
    _monkeyMuxRefreshAndResizeGeneration += 1;
    _monkeyMuxWindowRefreshFollowUpTimer?.cancel();
    _monkeyMuxWindowRefreshFollowUpTimer = null;
    _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
    _monkeyMuxResizeRedrawFollowUpTimer = null;
    _endAppResumeTerminalMetricsSettle();
    _monkeyMuxResizeSyncCooldownTimer?.cancel();
    _monkeyMuxResizeSyncCooldownTimer = null;
    _monkeyMuxResizeSyncInFlight = false;
    _monkeyMuxResizeSyncThrottled = false;
    _monkeyMuxResizeSyncPending = false;
    _monkeyMuxResizeSyncColumns = null;
    _monkeyMuxResizeSyncRows = null;
    _monkeyMuxHostGridReconcileAttempts = 0;
    _monkeyMuxBlankPaneRecoveryAttempts = 0;
    _monkeyMuxPostRedrawDisplayRefreshTimer?.cancel();
    _monkeyMuxPostRedrawDisplayRefreshTimer = null;
    _cancelMonkeyMuxSettledRedrawDisplayRefreshes();
    _pendingMonkeyMuxResizeSyncs.clear();
    _lastMonkeyMuxResizeSync = null;
    _monkeyMuxForcedThemeRedrawPending = false;
  }

  void _refreshTerminalDisplayAfterMonkeyMuxRedraw({
    required int connectionId,
    required String reason,
    Duration? delay,
  }) {
    if (!mounted || _connectionId != connectionId) {
      return;
    }
    DiagnosticsLogService.instance.debug(
      'monkeymux.redraw',
      'display_refresh',
      fields: {
        'connectionId': connectionId,
        'reason': reason,
        if (delay != null) 'delayMs': delay.inMilliseconds,
        'revealLatestOutput': false,
      },
    );
    _suppressMonkeyMuxResizeSyncFromTerminalRefresh = true;
    _suppressTerminalAutoScrollFromTerminalRefresh = true;
    try {
      _terminalViewKey.currentState?.refreshTerminalDisplay();
    } finally {
      _suppressMonkeyMuxResizeSyncFromTerminalRefresh = false;
      _suppressTerminalAutoScrollFromTerminalRefresh = false;
    }
    _scheduleTerminalSizeRefresh(
      forceDisplayRefresh: true,
      suppressMonkeyMuxResizeSync: true,
      suppressAutoScroll: true,
    );
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _handleSessionVisibilityChanged(
    SshSession session, {
    required bool visible,
  }) {
    // Kept on the session for a MonkeyMux attach that lands later.
    session.terminalViewHidden = !visible;
    _syncMonkeyMuxClientVisibility(session);
  }

  /// Tells MonkeyMux whether [session]'s terminal is hidden
  /// ([SshSession.terminalViewHidden]): on each change, and once the session
  /// is attached to MonkeyMux. Each new control connection is told again by
  /// the service.
  void _syncMonkeyMuxClientVisibility(SshSession session) {
    final sessionName = session.remoteMuxSessionName;
    if (session.remoteMuxBackend != RemoteMuxBackend.monkeyMux ||
        sessionName == null ||
        sessionName.trim().isEmpty) {
      return;
    }
    _monkeyMuxService.setClientHidden(
      session,
      sessionName,
      hidden: session.terminalViewHidden,
    );
  }

  void _claimActiveMonkeyMuxClientFocus() {
    final session = _activeSession();
    if (session == null || _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    final sessionName = _activeMonkeyMuxSessionName(session);
    final viewportCellSize = _localTerminalViewportCellSize();
    final cellPixelSize = _localTerminalCellPixelSize();
    final columns = viewportCellSize.columns;
    final rows = viewportCellSize.rows;
    if (sessionName == null || columns <= 0 || rows <= 0) {
      return;
    }
    final connectionId = session.connectionId;
    unawaited(
      _monkeyMuxService
          .focusClient(
            session,
            sessionName,
            columns: columns,
            rows: rows,
            cellWidth: cellPixelSize?.width,
            cellHeight: cellPixelSize?.height,
          )
          .then((focusChanged) {
            if (!mounted ||
                !focusChanged ||
                _connectionId != connectionId ||
                _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
              return;
            }
            _refreshTerminalAfterMonkeyMuxWindowChange(session);
          }),
    );
  }

  ({int columns, int rows}) _localTerminalViewportCellSize() {
    final viewportCellSize = _terminalViewKey.currentState?.viewportCellSize;
    if (viewportCellSize != null &&
        viewportCellSize.columns > 0 &&
        viewportCellSize.rows > 0) {
      return viewportCellSize;
    }
    final layoutSize = _terminalViewportLayoutSize;
    if (layoutSize != null && mounted) {
      final mediaQuery = MediaQuery.of(context);
      final viewportPadding = resolveTerminalViewportPadding(mediaQuery);
      final globalFontSize = ref.read(fontSizeNotifierProvider);
      final fontSize = resolveTerminalFontSize(
        globalFontSize: globalFontSize,
        sessionFontSize: _sessionFontSizeOverride,
        pinchFontSize: _pinchFontSize,
      );
      final fontFamily =
          _host?.terminalFontFamily ??
          ref.read(fontFamilyNotifierProvider) ??
          'monospace';
      final painter = MonkeyTerminalPainter(
        theme: _resolveEffectiveTerminalTheme().toXtermTheme(),
        textStyle: _terminalStyleFrom(
          _getTerminalFlutterTextStyle(fontFamily, fontSize),
        ),
        textScaler: mediaQuery.textScaler,
      );
      try {
        final availableWidth =
            layoutSize.width -
            viewportPadding.horizontal -
            _terminalViewportReservedWidth;
        final availableHeight =
            layoutSize.height -
            viewportPadding.vertical -
            _terminalViewportReservedBottomPadding;
        final columns = availableWidth ~/ painter.cellSize.width;
        final rows = availableHeight ~/ painter.cellSize.height;
        if (columns > 0 && rows > 0) {
          return (columns: columns, rows: rows);
        }
      } finally {
        painter.dispose();
      }
    }
    return (columns: _terminal.viewWidth, rows: _terminal.viewHeight);
  }

  ({int width, int height})? _localTerminalViewportPixelSize() {
    final viewportPixelSize = _terminalViewKey.currentState?.viewportPixelSize;
    if (viewportPixelSize != null &&
        viewportPixelSize.width > 0 &&
        viewportPixelSize.height > 0) {
      return viewportPixelSize;
    }
    final layoutSize = _terminalViewportLayoutSize;
    if (layoutSize != null && mounted) {
      final mediaQuery = MediaQuery.of(context);
      final viewportPadding = resolveTerminalViewportPadding(mediaQuery);
      final availableWidth =
          (layoutSize.width -
                  viewportPadding.horizontal -
                  _terminalViewportReservedWidth)
              .round();
      final availableHeight =
          (layoutSize.height -
                  viewportPadding.vertical -
                  _terminalViewportReservedBottomPadding)
              .round();
      if (availableWidth > 0 && availableHeight > 0) {
        return (width: availableWidth, height: availableHeight);
      }
    }
    final metrics = _activeSession()?.terminalWindowMetrics;
    if (metrics != null && metrics.pixelWidth > 0 && metrics.pixelHeight > 0) {
      return (width: metrics.pixelWidth, height: metrics.pixelHeight);
    }
    return null;
  }

  ({int width, int height})? _localTerminalCellPixelSize() {
    // Match MonkeyMux's Unix cellPixelSizeOf (integer division of viewport
    // pixels by cell grid) so control-channel resize/focus cell sizes agree
    // with the helper's SIGWINCH tty readings.
    final cellSize = _localTerminalViewportCellSize();
    final pixelSize = _localTerminalViewportPixelSize();
    if (pixelSize != null &&
        cellSize.columns > 0 &&
        cellSize.rows > 0 &&
        pixelSize.width > 0 &&
        pixelSize.height > 0) {
      final width = pixelSize.width ~/ cellSize.columns;
      final height = pixelSize.height ~/ cellSize.rows;
      if (width > 0 && height > 0) {
        return (width: width, height: height);
      }
    }
    final cellPixelSize = _terminalViewKey.currentState?.viewportCellPixelSize;
    if (cellPixelSize != null &&
        cellPixelSize.width > 0 &&
        cellPixelSize.height > 0) {
      return cellPixelSize;
    }
    return null;
  }

  Future<void> _waitForInitialTerminalViewportLayout({
    bool refreshLayout = false,
  }) async {
    if (!refreshLayout &&
        (_terminalViewKey.currentState?.viewportCellSize != null ||
            _terminalViewportLayoutSize != null)) {
      return;
    }
    for (var attempt = 0; attempt < 3 && mounted; attempt += 1) {
      WidgetsBinding.instance.ensureVisualUpdate();
      await WidgetsBinding.instance.endOfFrame;
      if (_terminalViewKey.currentState?.viewportCellSize != null ||
          _terminalViewportLayoutSize != null) {
        return;
      }
    }
  }

  bool _expectsPreparedMonkeyMuxOnInitialShell(Host host) {
    if (_monkeyMuxReconnectSessionName != null) {
      return true;
    }
    final sessionName = _initialTmuxSessionName ?? host.tmuxSessionName;
    if (sessionName != null && sessionName.trim().isNotEmpty) {
      return _configuredRemoteMuxBackend(host) != RemoteMuxBackend.tmux;
    }
    return _autoConnectAgentPreset?.usesMonkeyMuxSession ?? false;
  }

  Future<void> _syncActiveMonkeyMuxTerminalSize(
    SshSession session, {
    int? columns,
    int? rows,
    bool refreshVisibleTerminal = false,
  }) async {
    final generation = _monkeyMuxRefreshAndResizeGeneration;
    if (!_isMonkeyMuxSession(session)) {
      return;
    }
    final sessionName = _tmuxSessionName ?? session.remoteMuxSessionName;
    if (sessionName == null || sessionName.trim().isEmpty) {
      return;
    }

    if (refreshVisibleTerminal) {
      _suppressMonkeyMuxResizeSyncFromTerminalRefresh = true;
      _suppressTerminalAutoScrollFromTerminalRefresh = true;
      try {
        _terminalViewKey.currentState?.refreshTerminalSize(
          flushKeyboardResize: true,
        );
      } finally {
        _suppressMonkeyMuxResizeSyncFromTerminalRefresh = false;
        _suppressTerminalAutoScrollFromTerminalRefresh = false;
      }
    }

    final viewportCellSize = _localTerminalViewportCellSize();
    final cellPixelSize = _localTerminalCellPixelSize();
    final terminalColumns = columns ?? viewportCellSize.columns;
    final terminalRows = rows ?? viewportCellSize.rows;
    final terminalCellWidth = cellPixelSize?.width ?? 0;
    final terminalCellHeight = cellPixelSize?.height ?? 0;
    if (terminalColumns <= 0 || terminalRows <= 0) {
      return;
    }

    final resizeKey = (
      connectionId: session.connectionId,
      sessionName: sessionName,
      columns: terminalColumns,
      rows: terminalRows,
      cellWidth: terminalCellWidth,
      cellHeight: terminalCellHeight,
    );
    final isDuplicateSize =
        _lastMonkeyMuxResizeSync == resizeKey ||
        _pendingMonkeyMuxResizeSyncs.contains(resizeKey);
    if (!refreshVisibleTerminal && isDuplicateSize) {
      return;
    }
    if (!refreshVisibleTerminal) {
      _pendingMonkeyMuxResizeSyncs.add(resizeKey);
    }

    try {
      await _monkeyMuxService.resizeTerminal(
        session,
        sessionName,
        columns: terminalColumns,
        rows: terminalRows,
        cellWidth: terminalCellWidth > 0 ? terminalCellWidth : null,
        cellHeight: terminalCellHeight > 0 ? terminalCellHeight : null,
        redraw: refreshVisibleTerminal,
      );
      DiagnosticsLogService.instance.debug(
        'monkeymux.resize',
        'sync_complete',
        fields: {
          'connectionId': session.connectionId,
          'columns': terminalColumns,
          'rows': terminalRows,
          'redraw': refreshVisibleTerminal,
          'refreshedVisibleTerminal': refreshVisibleTerminal,
        },
      );
      if (generation == _monkeyMuxRefreshAndResizeGeneration) {
        _lastMonkeyMuxResizeSync = resizeKey;
      }
      if (refreshVisibleTerminal) {
        if (generation != _monkeyMuxRefreshAndResizeGeneration) {
          return;
        }
        _scheduleMonkeyMuxPostRedrawDisplayRefresh(session.connectionId);
        _scheduleMonkeyMuxSettledRedrawDisplayRefreshes(
          session,
          reason: 'resize_redraw',
        );
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'monkeymux.resize',
        'sync_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    } finally {
      if (!refreshVisibleTerminal) {
        _pendingMonkeyMuxResizeSyncs.remove(resizeKey);
      }
    }
  }

  SshConnectionState _readCurrentConnectionState() {
    final connectionId = _connectionId;
    if (connectionId == null) {
      return SshConnectionState.disconnected;
    }
    if (ref.read(activeSessionsProvider.notifier).getSession(connectionId) ==
        null) {
      return SshConnectionState.disconnected;
    }
    return ref.read(activeSessionsProvider)[connectionId] ??
        SshConnectionState.disconnected;
  }

  void _syncTerminalWakeLock([SshConnectionState? connectionState]) {
    _sessionController.syncWakeLock(connectionState);
  }

  void _clearDetectedSensitiveKeyboardPromptAfterInput(String output) {
    if (!_detectedSensitiveKeyboardPrompt ||
        (!output.contains('\r') && !output.contains('\n'))) {
      return;
    }

    if (!mounted) {
      _detectedSensitiveKeyboardPrompt = false;
      return;
    }

    setState(() => _detectedSensitiveKeyboardPrompt = false);
  }

  void _schedulePromptOutputImeResetCheck(String data) {
    if (!_isMobilePlatform || !_shellOutputLooksLikePromptReturn(data)) {
      return;
    }
    _promptOutputImeResetTimer?.cancel();
    _promptOutputImeResetTimer = Timer(_promptOutputImeResetDebounce, () {
      _promptOutputImeResetTimer = null;
      if (!mounted) {
        return;
      }
      _terminalTextInputController.handleExternalTerminalOutput();
    });
  }

  bool _shellOutputLooksLikePromptReturn(String data) {
    // Only the text after the last line break can be a prompt, so strip
    // escape sequences from that tail rather than the whole chunk.
    final lineBreak = max(data.lastIndexOf('\n'), data.lastIndexOf('\r'));
    final tail = scanPromptTail(
      stripTerminalPromptEscapeSequences(
        lineBreak < 0 ? data : data.substring(lineBreak + 1),
      ),
    );
    return !tail.endsAtLineStart && (tail.promptMarkerLength ?? 0) > 0;
  }

  /// Starts auto-start port forwards for this host.
  Future<void> _startPortForwards(
    SshSession session, {
    bool confirmed = false,
  }) async {
    final portForwardRepo = ref.read(portForwardRepositoryProvider);
    final forwards = await portForwardRepo.getByHostId(widget.hostId);
    if (!mounted || !identical(session, _activeSession())) return;

    final autoStartForwards = forwards.where((f) => f.autoStart).toList();
    if (autoStartForwards.isEmpty) return;
    // A link never opens tunnels on its own; _offerLinkPortForwards asks.
    if (_holdsLinkPortForwards(session.connectionId) && !confirmed) return;

    var startedCount = 0;
    final failedNames = <String>[];
    for (final forward in autoStartForwards) {
      if (!mounted || !identical(session, _activeSession())) return;
      final result = await activatePortForwardOnConnectedSession(
        readCurrent: portForwardRepo.getById,
        sessions: ref.read(activeSessionsProvider.notifier),
        portForward: forward,
        preferredConnectionId: session.connectionId,
        requiredSession: session,
      );
      switch (result.status) {
        case PortForwardActivationStatus.started:
          startedCount++;
        case PortForwardActivationStatus.failed:
          failedNames.add(forward.name);
        case PortForwardActivationStatus.alreadyActive:
        case PortForwardActivationStatus.noConnectedSession:
        case PortForwardActivationStatus.superseded:
          break;
      }
    }

    if (mounted) {
      if (failedNames.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Started $startedCount forward(s), '
              'failed: ${failedNames.join(', ')}',
            ),
            duration: const Duration(seconds: 5),
          ),
        );
      } else if (startedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Started $startedCount port forward(s)'),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  // Link approvals last for this screen. A share approval belongs only
  // to the reviewed connection, even if a reconnect uses the same host.
  bool _shareHoldsForwarding(int connectionId) =>
      widget.openedFromShare ||
      ref
          .read(activeSessionsProvider.notifier)
          .isShareForwardingHeld(connectionId);

  bool _holdsLinkPortForwards([int? connectionId]) {
    if (connectionId != null) {
      if (_shareHoldsForwarding(connectionId)) {
        return _forwardingApproval != connectionId;
      }
      if (ref
          .read(activeSessionsProvider.notifier)
          .isForwardingHeldForConnection(widget.hostId, connectionId)) {
        return true;
      }
    }
    return (widget.openedFromLink || widget.startPresetAgent) &&
        _forwardingApproval == null;
  }

  /// Spends the launch the user confirmed in a link's preset review and
  /// reports whether it was still owed.
  bool _takeConfirmedPresetLaunch() {
    final pending = _confirmedPresetLaunchPending;
    _confirmedPresetLaunchPending = false;
    return pending;
  }

  /// Offers forwarding after command review, once per link screen or
  /// newly opened share connection.
  Future<void> _offerLinkPortForwards(SshSession session) async {
    bool needsOffer() =>
        _holdsLinkPortForwards(session.connectionId) &&
        (_shareHoldsForwarding(session.connectionId)
            ? _forwardingOffer != session.connectionId
            : _forwardingOffer == null);
    if (!needsOffer()) return;
    final forwards = await ref
        .read(portForwardRepositoryProvider)
        .getByHostId(widget.hostId);
    if (!mounted || !identical(session, _activeSession()) || !needsOffer()) {
      return;
    }
    final sessions = ref.read(activeSessionsProvider.notifier);
    // Offer only what the link actually held back: detection the host has
    // switched on, and auto-start forwards not already running.
    final heldDetection =
        (_host?.autoForwardPorts ?? false) &&
        sessions.isForwardingHeldForConnection(
          widget.hostId,
          session.connectionId,
        );
    final idleAutoStart = forwards.any(
      (forward) =>
          forward.autoStart &&
          !isPortForwardActiveOnConnectedSession(
            sessions: sessions,
            portForward: forward,
          ),
    );
    if (!heldDetection && !idleAutoStart) return;
    _forwardingOffer = session.connectionId;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _shareHoldsForwarding(session.connectionId)
              ? 'A share opened this connection. Port forwarding is off until you start it.'
              : 'A link opened this connection, so port forwarding is off until '
                    'you start it.',
        ),
        action: SnackBarAction(
          label: 'Start',
          onPressed: () {
            if (!mounted || !identical(session, _activeSession())) return;
            _forwardingApproval = session.connectionId;
            unawaited(
              ref
                  .read(activeSessionsProvider.notifier)
                  .startForwardingForConnection(
                    widget.hostId,
                    session.connectionId,
                  ),
            );
            unawaited(_startPortForwards(session, confirmed: true));
          },
        ),
        persist: false,
        showCloseIcon: true,
        duration: const Duration(seconds: 12),
      ),
    );
  }

  // A terminal can outlive a synced endpoint or startup change. Bind every
  // new shell's automation to the current grant and the actual SSH endpoint.
  Future<Host?> _startupHost(SshSession session) async {
    final cached = _host;
    if (cached == null || isAppReviewDemoHost(cached)) return cached;
    final host = await ref.read(hostRepositoryProvider).getById(cached.id);
    if (!mounted ||
        !identical(session, _activeSession()) ||
        host == null ||
        host.hostname != session.config.hostname ||
        host.port != session.config.port ||
        host.username != session.config.username) {
      return null;
    }
    // A paired device may have replaced the host or changed an upstream
    // jump while this screen was disconnected. Re-read the local preset too.
    final preset = await ref
        .read(agentLaunchPresetServiceProvider)
        .getPresetStateForHost(host.id);
    if (!mounted || !identical(session, _activeSession())) return null;
    _savedAgentPreset = session.project == null ? preset.preset : null;
    _hasUnsupportedAutoConnectAgentPreset = preset.isUnsupported;
    if ((!cached.autoConnectRequiresConfirmation &&
            host.autoConnectRequiresConfirmation) ||
        host.hostname != cached.hostname ||
        host.port != cached.port ||
        host.username != cached.username ||
        host.jumpHostId != cached.jumpHostId ||
        host.autoConnectCommand != cached.autoConnectCommand ||
        host.autoConnectSnippetId != cached.autoConnectSnippetId ||
        host.tmuxSessionName != cached.tmuxSessionName ||
        host.remoteMuxBackend != cached.remoteMuxBackend) {
      _confirmedPresetLaunchPending = false;
      _monkeyMuxReconnectSessionName = null;
    }
    _host = host;
    return host;
  }

  Future<({_PreparedRemoteMuxCommand? command, bool handled})>
  _prepareNewShellInitialAutoConnect(SshSession session) async {
    var host = await _startupHost(session);
    if (host == null || session.loginDirectory != null) {
      return (command: null, handled: true);
    }
    if (isAppReviewDemoHost(host)) {
      final sessionName =
          _initialTmuxSessionName ?? host.tmuxSessionName ?? 'review-workspace';
      _applyPreparedRemoteMuxCommand(session, (
        backend: RemoteMuxBackend.monkeyMux,
        command: 'app-review-demo-monkeymux',
        sessionName: sessionName,
        tool: null,
        orchestratorLease: null,
      ));
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      return (command: null, handled: true);
    }

    final reconnectSessionName = _monkeyMuxReconnectSessionName;
    if (reconnectSessionName != null) {
      final attachCommand = await _prepareRemoteMuxAttachCommand(
        session,
        host,
        reconnectSessionName,
        preferredBackend: RemoteMuxBackend.monkeyMux,
        existingOnly: true,
      );
      if (attachCommand == null) {
        throw const _MonkeyMuxReconnectException();
      }
      _monkeyMuxReconnectAttachPending = true;
      DiagnosticsLogService.instance.info(
        'terminal',
        'monkeymux_reconnect_target_used',
        fields: {'connectionId': session.connectionId},
      );
      _applyPreparedRemoteMuxCommand(session, attachCommand);
      return (command: attachCommand, handled: true);
    }

    // Both can attach a selected workspace above. Neither authorizes
    // a saved command, snippet, preset or a new workspace.
    if (widget.openedFromShare || _continuationTarget != null) {
      return (command: null, handled: true);
    }

    var tmuxSession = _initialTmuxSessionName ?? host.tmuxSessionName;
    if ((tmuxSession == null || tmuxSession.isEmpty) &&
        _autoConnectAgentPreset == null &&
        (host.autoConnectCommand?.trim().isEmpty ?? true) &&
        host.autoConnectSnippetId == null) {
      final switched = await _offerMonkeyMuxOnFirstConnect(host);
      if (switched != null) {
        host = switched;
        tmuxSession = switched.tmuxSessionName;
      }
    }
    if (tmuxSession != null && tmuxSession.isNotEmpty) {
      if (_configuredRemoteMuxBackend(host) == RemoteMuxBackend.tmux) {
        return (command: null, handled: false);
      }
      final _PreparedRemoteMuxCommand? attachCommand;
      try {
        attachCommand = await _prepareRemoteMuxAttachCommand(
          session,
          host,
          tmuxSession,
        );
      } finally {
        // The offer's consent covered this attach only, whatever happened.
        _monkeyMuxInstallPreApproved = false;
      }
      if (attachCommand == null) {
        _suppressRemoteMuxDetectionConnectionId = session.connectionId;
        return (command: null, handled: true);
      }
      _applyPreparedRemoteMuxCommand(session, attachCommand);
      return (command: attachCommand, handled: true);
    }

    final agentPreset = _autoConnectAgentPreset;
    if (agentPreset == null || !agentPreset.usesMonkeyMuxSession) {
      return (command: null, handled: false);
    }
    final command = await _prepareMonkeyMuxAgentLaunchCommand(
      session,
      host,
      agentPreset,
    );
    if (command == null) {
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      return (command: null, handled: true);
    }
    _applyPreparedRemoteMuxCommand(session, command);
    return (command: command, handled: true);
  }

  /// On the first connection to a host created as a plain shell, offers to
  /// switch it to MonkeyMux once. Returns the saved host when the user
  /// chose MonkeyMux, with a session name of its own.
  Future<Host?> _offerMonkeyMuxOnFirstConnect(Host host) async {
    if (isAppReviewDemoHost(host)) return null;
    final offers = ref.read(monkeyMuxOfferServiceProvider);
    if (!await offers.takePending(host.id) || !mounted) return null;
    final repository = ref.read(hostRepositoryProvider);
    final hostname = host.hostname.trim().toLowerCase();
    Map<int, AgentLaunchPreset> presets;
    try {
      presets = await ref
          .read(agentLaunchPresetServiceProvider)
          .getAllPresets();
    } on Object {
      presets = const {};
    }
    final sessionName = suggestMuxSessionName(
      label: host.label,
      hostname: host.hostname,
      taken: [
        for (final other in await repository.getAll())
          if (other.id != host.id &&
              other.hostname.trim().toLowerCase() == hostname &&
              other.port == host.port) ...[
            ?other.tmuxSessionName,
            ?presets[other.id]?.tmuxSessionName,
          ],
      ],
    );
    if (!mounted) return null;
    DiagnosticsLogService.instance.info(
      'terminal',
      'monkeymux_offer_shown',
      fields: {'hostId': host.id},
    );
    final accepted = await showMonkeyMuxOfferSheet(
      context,
      hostLabel: host.label,
      sessionName: sessionName,
    );
    DiagnosticsLogService.instance.info(
      'terminal',
      'monkeymux_offer_answered',
      fields: {'hostId': host.id, 'accepted': accepted},
    );
    if (!accepted || !mounted) return null;
    await repository.updateFields(
      host.id,
      HostsCompanion(
        tmuxSessionName: drift.Value(sessionName),
        remoteMuxBackend: drift.Value(RemoteMuxBackend.monkeyMux.storageValue),
      ),
    );
    final saved = await repository.getById(host.id);
    if (!mounted || saved == null) return null;
    // The sheet described the upload, so a fresh install is not asked again.
    _monkeyMuxInstallPreApproved = true;
    setState(() => _host = saved);
    return saved;
  }

  Future<void> _runAutoConnectCommand(SshSession session) async {
    final shell = _shell;
    final host = await _startupHost(session);
    if (!mounted || !identical(shell, _shell)) return;
    if (host == null || shell == null) {
      return;
    }

    // Structured tmux attach is a first-class connection mode, not a generic
    // automation command. Run it even when Pro-only auto-connect automation is
    // unavailable so tmux-native navigation remains accessible.
    final tmuxSession = _initialTmuxSessionName ?? host.tmuxSessionName;
    if (tmuxSession != null && tmuxSession.isNotEmpty) {
      final attachCommand = await _prepareRemoteMuxAttachCommand(
        session,
        host,
        tmuxSession,
      );
      if (attachCommand == null) return;
      _applyPreparedRemoteMuxCommand(session, attachCommand);
      if (!mounted ||
          _connectionId != session.connectionId ||
          !identical(_shell, shell)) {
        attachCommand.orchestratorLease?.cancel();
        return;
      }
      _trackPendingOrchestratorAttach(
        session,
        attachCommand.sessionName,
        attachCommand.orchestratorLease,
      );
      shell.write(
        utf8.encode(formatAutoConnectCommandForShell(attachCommand.command)),
      );
      return;
    }

    final agentPreset = _autoConnectAgentPreset;
    if (agentPreset != null && agentPreset.usesMonkeyMuxSession) {
      await _runMonkeyMuxAgentLaunchCommand(session, host, agentPreset, shell);
      return;
    }

    var resolvedStoredCommand = _resolveStoredAutoConnectCommand(host);
    final mode = resolveAutoConnectCommandMode(
      command: resolvedStoredCommand,
      snippetId: host.autoConnectSnippetId,
    );
    if (mode == AutoConnectCommandMode.none) {
      return;
    }

    final hasAccess = await ref
        .read(monetizationServiceProvider)
        .canUseFeature(MonetizationFeature.autoConnectAutomation);
    if (!hasAccess) {
      if (mounted) {
        final bottomMargin = upgradeSnackBarBottomMargin(
          showKeyboardToolbar: _showKeyboardToolbar,
          keyboardToolbarHeight: resolveKeyboardToolbarHeight(
            MediaQuery.of(context),
          ),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            margin: EdgeInsets.fromLTRB(16, 0, 16, bottomMargin),
            content: const Text(
              'This auto-connect workflow needs MonkeySSH Pro to run.',
            ),
            action: SnackBarAction(
              label: 'Upgrade',
              onPressed: () => context.pushNamed(
                Routes.upgrade,
                queryParameters: <String, String>{
                  'feature': MonetizationFeature.autoConnectAutomation.name,
                  'action': 'Run this auto-connect workflow',
                  'outcome':
                      'Unlock Pro to run saved commands or snippets '
                      'automatically when a terminal opens.',
                },
              ),
            ),
          ),
        );
      }
      return;
    }

    if (agentPreset != null &&
        agentPreset.launchesInNewWorktree &&
        host.autoConnectSnippetId == null) {
      await _runAgentWorktreeLaunch(session, host, agentPreset, shell);
      return;
    }

    if (agentPreset != null &&
        agentPreset.tool.needsExecutableProbe &&
        host.autoConnectSnippetId == null &&
        resolvedStoredCommand != null) {
      final executable = await _resolveAgentExecutableForLaunch(
        session,
        agentPreset.tool,
      );
      resolvedStoredCommand = buildAgentLaunchCommand(
        agentPreset,
        startInYoloMode: _startClisInYoloMode,
        windows: session.remoteIsWindows,
        executable: executable,
      );
      if (!mounted || !identical(_shell, shell)) return;
    }

    var needsReview = host.autoConnectRequiresConfirmation;
    String? snippetCommand;
    int? resolvedSnippetId;
    final snippetId = host.autoConnectSnippetId;
    if (snippetId != null) {
      final snippetRepo = ref.read(snippetRepositoryProvider);
      final snippet = await snippetRepo.getById(snippetId);
      if (!mounted) return;
      // A terminal can retain its host across reconnects. Sync writes an
      // imported snippet and its review flag in one transaction. Read the
      // approval after the snippet so a new command cannot use a cached grant.
      final saved = await _startupHost(session);
      if (!mounted ||
          !identical(_shell, shell) ||
          saved == null ||
          saved.autoConnectSnippetId != snippetId) {
        return;
      }
      needsReview = saved.autoConnectRequiresConfirmation;
      if (snippet == null) {
        if (kDebugMode) {
          debugPrint(
            'Auto-connect snippet $snippetId is unavailable; '
            'using cached command.',
          );
        }
      } else {
        // Auto-connect cannot press keys: send what the snippet reads as.
        snippetCommand = snippetLiteralText(snippet.command);
        resolvedSnippetId = snippet.id;
      }
    }

    final command = resolveAutoConnectCommandText(
      mode: mode,
      storedCommand: resolvedStoredCommand,
      snippetCommand: snippetCommand,
    );
    if (command == null) {
      return;
    }

    // The user reviewed this preset's command in the link's sheet just now.
    final confirmedLaunch =
        _takeConfirmedPresetLaunch() &&
        agentPreset != null &&
        host.autoConnectSnippetId == null;
    final review = assessAutoConnectCommandExecution(
      command,
      importedNeedsReview: needsReview && !confirmedLaunch,
      openedFromLink: widget.openedFromLink || widget.continueTarget != null,
    );
    if (review.requiresReview &&
        !await _reviewImportedAutoConnectCommand(
          review,
          host,
          savedCommand:
              resolvedSnippetId != null ||
              (agentPreset == null &&
                  host.autoConnectSnippetId == null &&
                  command == host.autoConnectCommand),
        )) {
      return;
    }

    shell.write(utf8.encode(formatAutoConnectCommandForShell(command)));
    if (resolvedSnippetId != null) {
      unawaited(
        ref.read(snippetRepositoryProvider).incrementUsage(resolvedSnippetId),
      );
    }
  }

  /// Starts an agent preset that asks for a worktree in a tmux session.
  ///
  /// The worktree is rolled back unless the launch command reaches the
  /// shell, whatever fails on the way, and afterwards is checked against the
  /// session's panes so a launch that joined a running session or whose
  /// agent window closed at once does not leave it behind.
  ///
  /// A link-opened terminal only reattaches to the session, so it never
  /// creates a worktree or starts the agent.
  Future<void> _runAgentWorktreeLaunch(
    SshSession session,
    Host host,
    AgentLaunchPreset preset,
    SSHSession shell,
  ) async {
    final sessionName = preset.tmuxSessionName?.trim() ?? '';
    final worktreeService = ref.read(agentWorktreeServiceProvider);
    final worktreeShell = SshAgentWorktreeShell(session);
    // The shell sits at a live prompt for the seconds the probe and the
    // worktree take, so a line kill first drops anything typed meanwhile
    // instead of running it joined to the command.
    void writeCommand(String command) => shell.write(
      utf8.encode('\x15${formatAutoConnectCommandForShell(command)}'),
    );
    if (widget.openedFromLink || widget.continueTarget != null) {
      // The reattach fails rather than create the session, so a link that
      // finds it stopped starts nothing and leaves a plain shell.
      if (sessionName.isNotEmpty && mounted && identical(_shell, shell)) {
        writeCommand(buildAgentWorktreeTmuxReattachCommand(sessionName));
      }
      return;
    }
    // The user reviewed this preset in the link's sheet just now. Spent here
    // even when the session is running, so a reconnect never counts as
    // confirmed.
    final confirmedLaunch = _takeConfirmedPresetLaunch();
    Future<List<String>?> panes() =>
        worktreeService.tmuxSessionDirectories(worktreeShell, sessionName);
    var probeFailed = false;
    final launch = await prepareTerminalAgentWorktreeLaunch(
      context: context,
      ref: ref,
      session: session,
      preset: preset,
      onCreatingWorktree: _setCreatingWorktree,
      sessionExists: sessionName.isEmpty
          ? null
          : () async {
              try {
                return await panes() != null;
              } on Object {
                probeFailed = true;
                rethrow;
              }
            },
    );
    if (launch == null || launch.attachOnly) {
      // A running session keeps its windows, so the terminal only reattaches:
      // `new-session -A` would start the agent in the shared checkout if the
      // session ended meanwhile. Without an answer no worktree is made, but
      // the terminal still reattaches, as a preset without one would.
      if ((launch != null || probeFailed) &&
          mounted &&
          identical(_shell, shell)) {
        writeCommand(buildAgentWorktreeTmuxReattachCommand(sessionName));
      }
      return;
    }
    var launched = false;
    try {
      if (!mounted || !identical(_shell, shell)) return;
      final tool = launch.preset.tool;
      final executable = await _resolveAgentExecutableForLaunch(session, tool);
      if (!mounted || !identical(_shell, shell)) return;
      final String command;
      try {
        command = buildAgentLaunchCommand(
          launch.preset,
          startInYoloMode: _startClisInYoloMode,
          windows: session.remoteIsWindows,
          executable: executable,
        );
      } on FormatException {
        return;
      }
      final review = assessAutoConnectCommandExecution(
        command,
        importedNeedsReview:
            host.autoConnectRequiresConfirmation && !confirmedLaunch,
      );
      if (review.requiresReview &&
          !await _reviewImportedAutoConnectCommand(review, host)) {
        return;
      }
      if (!mounted || !identical(_shell, shell)) return;
      writeCommand(command);
      launched = true;
      var seenRunning = false;
      launch.launched(
        windowDirectories: () async {
          final directories = await panes();
          if (directories == null) {
            // Until the session has been seen, "absent" may only mean the
            // probe found a different tmux server than the shell used, so
            // it is not an answer and the worktree is kept.
            if (!seenRunning) {
              throw const AgentWorktreeException(
                AgentWorktreeErrorKind.unavailable,
              );
            }
            return const <String>[];
          }
          seenRunning = true;
          return directories;
        },
      );
    } finally {
      if (!launched) launch.abandon();
    }
  }

  HostProject? _selectedProject;

  // Plain shells belong to the directory they were opened in. A running mux
  // workspace keeps its windows when the saved starting directory changes.
  // Use its current settings without sending a directory change to the shell.
  HostProject? _resumedProject(SshSession session) {
    final assigned = session.project;
    final host = _host;
    if (assigned == null || host == null) return assigned;
    final backend = session.remoteMuxBackend ?? session.projectBackend;
    if (backend == null || backend != host.projectBackend) return assigned;
    final workspace = session.remoteMuxSessionName ?? assigned.name;
    return host.projects.where((p) => p.name == workspace).firstOrNull ??
        assigned;
  }

  String? get _initialTmuxSessionName {
    final sessionName = widget.initialTmuxSessionName?.trim();
    if (sessionName != null && sessionName.isNotEmpty) return sessionName;
    return _host?.projectBackend == null ? null : _selectedProject?.name;
  }

  String? get _projectDirectory =>
      _host?.projectBackend == null && _selectedProject != null
      ? _selectedProject!.directory
      : _directoryForWorkspace(_tmuxSessionName ?? _initialTmuxSessionName);

  String? _directoryForWorkspace(String? name) {
    final project = _selectedProject;
    if (project != null && project.name == name) {
      return project.directory.isEmpty ? null : project.directory;
    }
    return _host?.directoryForWorkspace(name);
  }

  Future<_PreparedRemoteMuxCommand?> _prepareRemoteMuxAttachCommand(
    SshSession session,
    Host host,
    String sessionName, {
    RemoteMuxBackend? preferredBackend,
    bool existingOnly = false,
  }) async {
    final attachCommand = await _buildRemoteMuxAttachCommand(
      session,
      host,
      sessionName,
      preferredBackend: preferredBackend,
      existingOnly: existingOnly,
    );
    if (attachCommand == null) {
      return null;
    }
    if (!mounted) {
      attachCommand.orchestratorLease?.cancel();
      return null;
    }
    // A generated MonkeyMux attach does not execute the host's saved
    // auto-connect command. Keep its review flag pending until it is used.
    // Reviewing the attach adds a second prompt after Update and restore;
    // choosing Always run would also trust a saved command we never showed.
    final rawTmuxFlags =
        attachCommand.backend != RemoteMuxBackend.monkeyMux &&
        (host.tmuxExtraFlags?.trim().isNotEmpty ?? false);
    final review = assessAutoConnectCommandExecution(
      attachCommand.command,
      importedNeedsReview:
          attachCommand.backend != RemoteMuxBackend.monkeyMux &&
          host.autoConnectRequiresConfirmation,
      // Extra tmux flags are raw shell text, so a link shows them first.
      openedFromLink:
          (widget.openedFromLink || widget.continueTarget != null) &&
          rawTmuxFlags,
    );
    if (review.requiresReview &&
        (!await _reviewImportedAutoConnectCommand(review, host) || !mounted)) {
      attachCommand.orchestratorLease?.cancel();
      return null;
    }
    return (
      backend: attachCommand.backend,
      command: attachCommand.command,
      sessionName: sessionName,
      tool: null,
      orchestratorLease: attachCommand.orchestratorLease,
    );
  }

  Future<
    ({
      MonkeyMuxInstallation installation,
      MonkeyMuxServerUpdatePolicy updatePolicy,
      MonkeyMuxRecoveryChoice? recovery,
    })?
  >
  _prepareMonkeyMuxInstallation(
    SshSession session,
    String sessionName, {
    required String unavailableEvent,
    required bool allowRecovery,
    String? declinedEvent,
    RemoteMuxBackend? telemetryBackend,
    void Function(MonkeyMuxInstallation installation)? onInstalled,
  }) async {
    final telemetryService = ref.read(telemetryServiceProvider);
    try {
      MonkeyMuxServerUpdatePolicy? requestedUpdatePolicy;
      MonkeyMuxInstallation? deferredInstallation;
      final installation = await _monkeyMuxInstallerService.ensureInstalled(
        session,
        priority: SshExecPriority.normal,
        confirmInstall: (request) async {
          final decision = await _confirmMonkeyMuxInstall(
            request,
            resolveRunningStatus: () => _monkeyMuxService
                .runningServerStatusFromInstalledHelpers(session, sessionName),
          );
          requestedUpdatePolicy = decision.updatePolicy;
          deferredInstallation = decision.reuseInstallation;
          return decision.install;
        },
        reuseInstallation: () => deferredInstallation,
      );
      onInstalled?.call(installation);
      session.monkeyMuxViewportClippingEnabled = false;
      session.terminal?.resetHostResizeState();
      final status = await _monkeyMuxService.runningServerStatus(
        session,
        installation,
        sessionName,
      );
      final updatePolicy = await _resolveMonkeyMuxServerUpdatePolicy(
        session,
        installation,
        sessionName,
        status,
        preferredUpdatePolicy: requestedUpdatePolicy,
      );
      bool isCurrent() =>
          mounted &&
          !_connectionCancelled &&
          _connectionId == session.connectionId;
      MonkeyMuxRecoveryChoice? recovery;
      if (isCurrent() &&
          allowRecovery &&
          status == null &&
          !widget.openedFromLink) {
        final offer = await _monkeyMuxService.recoveryOffer(
          session,
          installation,
          sessionName,
        );
        if (!mounted || !isCurrent()) return null;
        if (offer != null) {
          final restore = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            requestFocus: terminalOverlayRouteRequestFocus(context),
            // Back or Escape must not silently drop into a login shell.
            builder: (context) => PopScope<bool>(
              canPop: false,
              child: MonkeyMuxRecoveryDialog(
                hostLabel:
                    _host?.label ??
                    session.config.hostLabel ??
                    session.config.hostname,
                sessionName: sessionName,
                offer: offer,
              ),
            ),
          );
          if (!isCurrent() || restore == null) return null;
          recovery = (token: offer.token, restore: restore);
        }
      }
      _pendingRestoreReport = (recovery?.restore ?? false)
          ? (
              connectionId: session.connectionId,
              sessionName: sessionName,
              installation: installation,
            )
          : null;
      return (
        installation: installation,
        updatePolicy: updatePolicy,
        recovery: recovery,
      );
    } on MonkeyMuxInstallDeclinedException {
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      if (telemetryBackend != null) {
        unawaited(
          telemetryService.logMuxInstallFailed(
            backend: 'monkeymux',
            failureCategory: 'declined',
          ),
        );
        if (declinedEvent != null) {
          DiagnosticsLogService.instance.info(
            'monkeymux.install',
            declinedEvent,
            fields: {
              'connectionId': session.connectionId,
              'configuredBackend': telemetryBackend.storageValue,
            },
          );
        }
      }
      return null;
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      if (telemetryBackend != null) {
        unawaited(
          telemetryService.logMuxInstallFailed(
            backend: 'monkeymux',
            failureCategory: 'unavailable',
          ),
        );
      }
      DiagnosticsLogService.instance.warning(
        'monkeymux.install',
        unavailableEvent,
        fields: {
          'connectionId': session.connectionId,
          if (telemetryBackend != null)
            'configuredBackend': telemetryBackend.storageValue,
          'errorType': error.runtimeType,
        },
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is MonkeyMuxHelperBlockedException
                  ? error.message
                  : 'MonkeyMux is unavailable.',
            ),
          ),
        );
      }
      return null;
    }
  }

  /// Tells the user when an accepted Restore left windows behind.
  Future<void> _reportUnrestoredWindows(SshSession session) async {
    final report = _pendingRestoreReport;
    if (report == null ||
        report.connectionId != session.connectionId ||
        report.sessionName != _tmuxSessionName) {
      return;
    }
    _pendingRestoreReport = null;
    final status = await _monkeyMuxService.runningServerStatus(
      session,
      report.installation,
      report.sessionName,
    );
    final count = status?.unrestoredWindowCount ?? 0;
    if (count == 0 || !mounted || _connectionId != session.connectionId) {
      return;
    }
    DiagnosticsLogService.instance.warning(
      'monkeymux.recovery',
      'windows_unrestored',
      fields: {'connectionId': session.connectionId, 'count': count},
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Couldn’t restore ${count == 1 ? '1 window' : '$count windows'}. '
          'MonkeyMux will offer to restore again after this workspace stops.',
        ),
      ),
    );
  }

  Future<
    ({
      String command,
      RemoteMuxBackend backend,
      OrchestratorMcpHandshakeLease? orchestratorLease,
    })?
  >
  _buildRemoteMuxAttachCommand(
    SshSession session,
    Host host,
    String sessionName, {
    RemoteMuxBackend? preferredBackend,
    bool existingOnly = false,
  }) async {
    final configuredBackend =
        preferredBackend ??
        _configuredRemoteMuxBackend(host) ??
        RemoteMuxBackend.auto;
    // Windows remotes run cmd.exe/PowerShell, which can't host tmux. MonkeyMux
    // does work there via its ConPTY helper, so only the tmux backend is
    // skipped; the monkeyMux/auto path proceeds and, if the helper can't
    // install or attach, still falls back to a plain shell via the null returns
    // below.
    if (session.remoteIsWindows && configuredBackend == RemoteMuxBackend.tmux) {
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      return null;
    }
    if (configuredBackend == RemoteMuxBackend.monkeyMux ||
        configuredBackend == RemoteMuxBackend.auto) {
      final prepared = await _prepareMonkeyMuxInstallation(
        session,
        sessionName,
        // A lost connection may reconnect to a stopped workspace. A
        // targeted switch to an existing window still requires a live one.
        allowRecovery:
            _continuationTarget == null &&
            (!existingOnly || _monkeyMuxReconnectSessionName == sessionName),
        declinedEvent: 'attach_declined',
        unavailableEvent: 'attach_unavailable',
        telemetryBackend: configuredBackend,
      );
      if (prepared == null || !mounted) {
        return null;
      }
      final terminalThemeReports = buildTerminalThemeHintReports(
        session.terminalTheme ?? _resolveEffectiveTerminalTheme(),
      );
      final viewportCellSize = _localTerminalViewportCellSize();
      OrchestratorMcpHandshakeLease? orchestratorLease;
      if (monkeyMuxVersionSupportsOrchestratorMcp(
        prepared.installation.version,
      )) {
        orchestratorLease = await ref
            .read(hostOrchestratorPolicyCoordinatorProvider)
            .acquirePolicyHandshake(host.id);
        if (!mounted) {
          orchestratorLease.cancel();
          return null;
        }
      }
      return (
        command: buildMonkeyMuxAttachCommand(
          executablePath: prepared.installation.executablePath,
          sessionName: sessionName,
          clientId: session.monkeyMuxClientId,
          clipViewport: true,
          existingOnly: existingOnly && prepared.recovery == null,
          recovery: prepared.recovery,
          terminalColumns: viewportCellSize.columns,
          terminalRows: viewportCellSize.rows,
          workingDirectory: _directoryForWorkspace(sessionName),
          terminalThemeReports: terminalThemeReports,
          terminalCapabilityReports: buildTerminalCapabilityHintReports(),
          serverUpdatePolicy: prepared.updatePolicy,
          startInYoloMode: _startClisInYoloMode,
          orchestratorMcp: orchestratorLease?.enabled,
          orchestratorUnverified: orchestratorLease?.unverified ?? false,
          helperVersion: prepared.installation.version,
          windows: prepared.installation.isWindows,
        ),
        backend: RemoteMuxBackend.monkeyMux,
        orchestratorLease: orchestratorLease,
      );
    }
    return (
      command: buildTmuxCommand(
        sessionName: sessionName,
        workingDirectory: _directoryForWorkspace(sessionName),
        extraFlags: host.tmuxExtraFlags,
      ),
      backend: RemoteMuxBackend.tmux,
      orchestratorLease: null,
    );
  }

  Future<MonkeyMuxServerUpdatePolicy> _resolveMonkeyMuxServerUpdatePolicy(
    SshSession session,
    MonkeyMuxInstallation installation,
    String sessionName,
    MonkeyMuxServerStatus? status, {
    MonkeyMuxServerUpdatePolicy? preferredUpdatePolicy,
  }) async {
    if (!mounted ||
        _connectionCancelled ||
        _connectionId != session.connectionId) {
      return MonkeyMuxServerUpdatePolicy.never;
    }
    // Continuing an existing window cannot replace the daemon we verified.
    if (_continuationTarget != null) return MonkeyMuxServerUpdatePolicy.never;
    final forcedPolicy = _forcedMonkeyMuxReloadRequest?.consumePolicy(
      sessionName,
    );
    if (forcedPolicy != null) {
      _forcedMonkeyMuxReloadRequest = null;
      final runningVersion = status?.version?.trim();
      if (runningVersion != null && runningVersion.isNotEmpty) {
        _pendingMonkeyMuxServerReplacement = (
          connectionId: session.connectionId,
          sessionName: sessionName,
          previousVersion: runningVersion,
          targetVersion: runningVersion,
          expiresAt: DateTime.now().add(const Duration(seconds: 30)),
        );
      }
      DiagnosticsLogService.instance.info(
        'monkeymux.install',
        'forced_reload_requested',
        fields: {
          'connectionId': session.connectionId,
          'supportsShutdown': status?.supportsShutdown ?? false,
          'installedDuringCall': installation.installedDuringCall,
        },
      );
      return forcedPolicy;
    }
    // A deferred update has already been decided in the install dialog. Do not
    // compare the reused helper as if it were the bundled update or prompt again.
    if (preferredUpdatePolicy == MonkeyMuxServerUpdatePolicy.never) {
      return MonkeyMuxServerUpdatePolicy.never;
    }
    if (status == null || !status.needsUpdate(installation.version)) {
      return MonkeyMuxServerUpdatePolicy.never;
    }
    // `installation.version` is only the packaging label from the bundled
    // manifest; `attach` decides whether to restart a running server by
    // comparing it against the version compiled into the helper binary. If the
    // two ever drift, offering the update would show a dialog that the helper
    // then treats as a no-op, so the prompt would reappear on every connect
    // and never apply. Ask the binary what it really is before prompting.
    final helperVersion = await _monkeyMuxService.installedHelperVersion(
      session,
      installation,
    );
    if (!mounted) {
      return MonkeyMuxServerUpdatePolicy.never;
    }
    final bundledVersion = helperVersion ?? installation.version;
    if (!status.needsUpdate(bundledVersion)) {
      DiagnosticsLogService.instance.warning(
        'monkeymux.install',
        'upgrade_restore_skipped_helper_matches_server',
        fields: {
          'connectionId': session.connectionId,
          'installedDuringCall': installation.installedDuringCall,
        },
      );
      return MonkeyMuxServerUpdatePolicy.never;
    }
    final versionComparison = _compareMonkeyMuxVersions(
      bundledVersion,
      status.version,
    );
    final bundledVersionIsNewer =
        versionComparison != null && versionComparison > 0;
    if (bundledVersionIsNewer) {
      final updatePolicy =
          preferredUpdatePolicy ??
          await _confirmMonkeyMuxRunningServerUpdate(
            status: status,
            bundledVersion: bundledVersion,
          );
      if (updatePolicy == MonkeyMuxServerUpdatePolicy.always) {
        final previousVersion = status.version?.trim();
        if (previousVersion != null && previousVersion.isNotEmpty) {
          _pendingMonkeyMuxServerReplacement = (
            connectionId: session.connectionId,
            sessionName: sessionName,
            previousVersion: previousVersion,
            targetVersion: bundledVersion.trim(),
            expiresAt: DateTime.now().add(const Duration(seconds: 30)),
          );
        }
      }
      DiagnosticsLogService.instance.info(
        'monkeymux.install',
        updatePolicy == MonkeyMuxServerUpdatePolicy.always
            ? 'upgrade_restore_accepted'
            : 'upgrade_restore_deferred',
        fields: {
          'connectionId': session.connectionId,
          'supportsShutdown': status.supportsShutdown,
          'installedDuringCall': installation.installedDuringCall,
        },
      );
      return updatePolicy;
    }
    DiagnosticsLogService.instance.info(
      'monkeymux.install',
      'version_mismatch_running_server_kept',
      fields: {
        'connectionId': session.connectionId,
        'supportsShutdown': status.supportsShutdown,
        'installedDuringCall': installation.installedDuringCall,
        'bundledVersionIsNewer': false,
      },
    );
    _showMonkeyMuxVersionMismatchNotice(
      connectionId: session.connectionId,
      sessionName: sessionName,
      runningVersion: status.version,
      bundledVersion: bundledVersion,
      versionComparison: versionComparison,
    );
    return MonkeyMuxServerUpdatePolicy.never;
  }

  bool _hasPendingMonkeyMuxServerReplacement(
    SshSession session,
    String? sessionName,
  ) {
    final pending = _pendingMonkeyMuxServerReplacement;
    return pending != null &&
        pending.connectionId == session.connectionId &&
        pending.sessionName == sessionName &&
        pending.expiresAt.isAfter(DateTime.now());
  }

  void _startMonkeyMuxServerReplacementRecovery(
    SshSession session,
    _PendingMonkeyMuxServerReplacement pending,
  ) {
    if (!pending.expiresAt.isAfter(DateTime.now())) {
      if (_pendingMonkeyMuxServerReplacement == pending) {
        _pendingMonkeyMuxServerReplacement = null;
      }
      return;
    }
    if (_monkeyMuxServerReplacementRecovery != null) return;
    final operation = _recoverMonkeyMuxAfterServerReplacement(session, pending);
    _monkeyMuxServerReplacementRecovery = operation;
    unawaited(
      operation
          .then<void>(
            (_) {},
            onError: (Object error, StackTrace _) {
              DiagnosticsLogService.instance.warning(
                'monkeymux.install',
                'upgrade_runtime_recovery_failed',
                fields: {
                  'connectionId': session.connectionId,
                  'errorType': error.runtimeType,
                },
              );
            },
          )
          .whenComplete(() {
            if (identical(_monkeyMuxServerReplacementRecovery, operation)) {
              _monkeyMuxServerReplacementRecovery = null;
            }
          }),
    );
  }

  Future<bool> _waitForMonkeyMuxRecoveryRetry() {
    _cancelMonkeyMuxServerReplacementRetry();
    final completer = Completer<bool>();
    _monkeyMuxServerReplacementRecoveryDelay = completer;
    _monkeyMuxServerReplacementRecoveryTimer = Timer(
      const Duration(milliseconds: 500),
      () {
        if (!completer.isCompleted) completer.complete(true);
        if (identical(_monkeyMuxServerReplacementRecoveryDelay, completer)) {
          _monkeyMuxServerReplacementRecoveryDelay = null;
          _monkeyMuxServerReplacementRecoveryTimer = null;
        }
      },
    );
    return completer.future;
  }

  void _cancelMonkeyMuxServerReplacementRetry() {
    _monkeyMuxServerReplacementRecoveryTimer?.cancel();
    _monkeyMuxServerReplacementRecoveryTimer = null;
    final completer = _monkeyMuxServerReplacementRecoveryDelay;
    _monkeyMuxServerReplacementRecoveryDelay = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }

  Future<void> _recoverMonkeyMuxAfterServerReplacement(
    SshSession session,
    _PendingMonkeyMuxServerReplacement pending,
  ) async {
    var replacementObserved = false;
    var foregroundAttached = false;
    var attempts = 0;
    for (; attempts < 30; attempts++) {
      if (!mounted ||
          _connectionId != pending.connectionId ||
          _pendingMonkeyMuxServerReplacement != pending) {
        return;
      }
      if (attempts > 0 && !await _waitForMonkeyMuxRecoveryRetry()) {
        return;
      }
      try {
        final probe = await _monkeyMuxService.probeServerReplacement(
          session,
          pending.sessionName,
        );
        final version = probe.version?.trim();
        replacementObserved =
            version != null &&
            version.isNotEmpty &&
            (version == pending.targetVersion ||
                version != pending.previousVersion);
        foregroundAttached = replacementObserved && probe.hasForegroundClient;
        if (foregroundAttached) break;
      } on Object {
        // Socket takeover and attach registration are transiently unavailable.
      }
    }
    if (!mounted ||
        _connectionId != pending.connectionId ||
        _pendingMonkeyMuxServerReplacement != pending) {
      return;
    }

    // A watch started before the replacement attach remains connected to the
    // outgoing native-bridge host even after the public socket moves.
    await _monkeyMuxService.resetServerRuntime(
      session.connectionId,
      pending.sessionName,
    );
    if (!mounted ||
        _connectionId != pending.connectionId ||
        _pendingMonkeyMuxServerReplacement != pending) {
      return;
    }
    setState(() {
      _pendingMonkeyMuxServerReplacement = null;
      _isTmuxActive = true;
      _tmuxOwnershipConfirmed = foregroundAttached;
      _tmuxSessionName = pending.sessionName;
      _activeMuxBackend = RemoteMuxBackend.monkeyMux;
      _tmuxStateConnectionId = session.connectionId;
      _monkeyMuxAttachEstablished =
          _monkeyMuxAttachEstablished || foregroundAttached;
      _monkeyMuxForegroundFalseProbeCount = 0;
      _tmuxBarRecoveryGeneration += 1;
    });
    DiagnosticsLogService.instance.info(
      'monkeymux.install',
      'upgrade_runtime_recovered',
      fields: {
        'connectionId': session.connectionId,
        'replacementObserved': replacementObserved,
        'foregroundAttached': foregroundAttached,
        'attempts': (attempts + 1).clamp(1, 30),
      },
    );

    if (!foregroundAttached) {
      await _reattachTmuxIfNeeded(session, pending.sessionName);
      if (!mounted || _connectionId != session.connectionId) return;
    } else {
      _completePendingOrchestratorAttach(
        connectionId: session.connectionId,
        sessionName: pending.sessionName,
      );
      _startTmuxForegroundVerification(session, pending.sessionName);
    }
    unawaited(
      _detectTmux(session, skipDelay: true, preserveExistingTmuxState: true),
    );
  }

  Future<MonkeyMuxServerUpdatePolicy> _confirmMonkeyMuxRunningServerUpdate({
    required MonkeyMuxServerStatus status,
    required String bundledVersion,
    MonkeyMuxInstallRequest? installRequest,
  }) async {
    if (!mounted) {
      return MonkeyMuxServerUpdatePolicy.never;
    }
    final runningVersion = status.version?.trim();
    final currentVersionLabel = runningVersion == null || runningVersion.isEmpty
        ? 'current version'
        : runningVersion;
    final canKeepWorkspace =
        installRequest == null || status.hasMatchingInstallation;
    final warning = status.hasNativeAcpWindows
        ? 'Native agent windows stay connected to their running sessions while '
              'MonkeySSH recreates the terminal windows in the new helper.'
        : status.supportsShutdown
        ? 'Updating may briefly interrupt running programs. Some restored '
              'sessions may not resume exactly where they left off.'
        : 'The running helper cannot stop itself cleanly. Updating may '
              'interrupt sessions and can leave old processes running while '
              'MonkeySSH restores the windows.';
    final decision = await showDialog<MonkeyMuxServerUpdatePolicy>(
      context: context,
      barrierDismissible: false,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (context) {
        final theme = Theme.of(context);
        final colorScheme = theme.colorScheme;
        return AlertDialog(
          title: Text(
            'Update running MonkeyMux?',
            style: FluttyTheme.displayMono(
              fontSize: 18,
              color: colorScheme.onSurface,
            ),
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    installRequest == null
                        ? 'MonkeySSH can restart this workspace with helper '
                              '$bundledVersion and automatically restore its '
                              'existing windows.'
                        : 'MonkeySSH will upload helper $bundledVersion. It can '
                              'then restart this workspace and automatically '
                              'restore its existing windows.',
                  ),
                  const SizedBox(height: 16),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: colorScheme.tertiary),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.warning_amber_rounded,
                          color: colorScheme.tertiary,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            warning,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    canKeepWorkspace
                        ? 'Use $currentVersionLabel for now to connect without '
                              'changing the running workspace.'
                        : 'No installed helper matches the running version. '
                              'You can open a shell without uploading the update.',
                  ),
                  if (installRequest case final request?) ...[
                    const SizedBox(height: 16),
                    Text('Running version: $currentVersionLabel'),
                    Text('Bundled version: $bundledVersion'),
                    Text('Platform: ${request.platform}'),
                    Text('Size: ${_formatMonkeyMuxInstallSize(request.size)}'),
                    const SizedBox(height: 12),
                    const Text(
                      'The versioned helper is stored under '
                      '~/.monkeyssh/bin/monkeymux. A managed launcher is added '
                      'to ~/.local/bin so it can also be used from the host '
                      'terminal.',
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.pop(context, MonkeyMuxServerUpdatePolicy.never),
              child: Text(
                canKeepWorkspace
                    ? 'Use $currentVersionLabel for now'
                    : 'Open shell for now',
              ),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(context, MonkeyMuxServerUpdatePolicy.always),
              child: const Text('Update and restore'),
            ),
          ],
        );
      },
    );
    return decision ?? MonkeyMuxServerUpdatePolicy.never;
  }

  void _showMonkeyMuxVersionMismatchNotice({
    required int connectionId,
    required String sessionName,
    required String? runningVersion,
    required String bundledVersion,
    required int? versionComparison,
  }) {
    if (!mounted) return;
    final runningLabel = runningVersion?.trim();
    final noticeKey =
        '$connectionId:$sessionName:$runningLabel:$bundledVersion';
    if (_lastMonkeyMuxUpgradeDeferredNotice == noticeKey) return;
    _lastMonkeyMuxUpgradeDeferredNotice = noticeKey;
    late final String message;
    if (versionComparison != null && versionComparison < 0) {
      message =
          'This workspace is running MonkeyMux '
          '${runningLabel ?? 'a newer version'}, newer than bundled '
          '$bundledVersion. Keeping the running server.';
    } else {
      message =
          'This workspace is running a different MonkeyMux version. Keeping '
          'the running server to avoid interrupting its windows.';
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(duration: const Duration(seconds: 8), content: Text(message)),
    );
  }

  Future<
    ({
      bool install,
      MonkeyMuxServerUpdatePolicy? updatePolicy,
      MonkeyMuxInstallation? reuseInstallation,
    })
  >
  _confirmMonkeyMuxInstall(
    MonkeyMuxInstallRequest request, {
    Future<MonkeyMuxServerStatus?> Function()? resolveRunningStatus,
  }) async {
    if (!mounted) {
      return (install: false, updatePolicy: null, reuseInstallation: null);
    }
    MonkeyMuxServerStatus? runningStatus;
    if (resolveRunningStatus != null) {
      runningStatus = await resolveRunningStatus();
      if (!mounted) {
        return (install: false, updatePolicy: null, reuseInstallation: null);
      }
    }
    final updateStatus =
        runningStatus != null && runningStatus.needsUpdate(request.version)
        ? runningStatus
        : null;
    final versionComparison = _compareMonkeyMuxVersions(
      request.version,
      updateStatus?.version,
    );
    final bundledVersionIsNewer =
        versionComparison != null && versionComparison > 0;
    if (updateStatus != null && bundledVersionIsNewer) {
      final updatePolicy = await _confirmMonkeyMuxRunningServerUpdate(
        status: updateStatus,
        bundledVersion: request.version,
        installRequest: request,
      );
      if (!mounted) {
        return (install: false, updatePolicy: null, reuseInstallation: null);
      }
      return (
        install: updatePolicy == MonkeyMuxServerUpdatePolicy.always,
        updatePolicy: updatePolicy,
        reuseInstallation:
            updatePolicy == MonkeyMuxServerUpdatePolicy.never &&
                updateStatus.hasMatchingInstallation
            ? updateStatus.installation
            : null,
      );
    }
    if (updateStatus == null && _monkeyMuxInstallPreApproved) {
      _monkeyMuxInstallPreApproved = false;
      return (install: true, updatePolicy: null, reuseInstallation: null);
    }
    final title = switch ((updateStatus, bundledVersionIsNewer)) {
      (null, _) => 'Install MonkeyMux helper?',
      _ => 'Install bundled MonkeyMux helper?',
    };
    final runningVersionLabel = updateStatus?.version?.trim();
    late final String explanation;
    if (updateStatus == null) {
      explanation =
          'MonkeySSH needs to upload its bundled MonkeyMux helper before using '
          'MonkeyMux on this connected host.';
    } else if (versionComparison != null && versionComparison < 0) {
      explanation =
          'This workspace is running helper ${runningVersionLabel ?? 'unknown'}, '
          'newer than bundled ${request.version}. MonkeySSH can install its '
          'bundled helper without replacing the running server.';
    } else {
      explanation =
          'This workspace is running a different MonkeyMux version. MonkeySSH '
          'can install its bundled helper without replacing the running server.';
    }
    final confirmed = await showDialog<bool>(
      context: context,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(explanation),
              const SizedBox(height: 12),
              if (updateStatus != null)
                Text('Running version: ${updateStatus.version ?? 'unknown'}'),
              Text('Bundled version: ${request.version}'),
              Text('Platform: ${request.platform}'),
              Text('Size: ${_formatMonkeyMuxInstallSize(request.size)}'),
              const SizedBox(height: 12),
              const Text(
                'The versioned helper is stored under '
                '~/.monkeyssh/bin/monkeymux. A managed launcher is added to '
                '~/.local/bin so it can also be used from the host terminal.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Open shell'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Install'),
          ),
        ],
      ),
    );
    return (
      install: confirmed ?? false,
      updatePolicy: null,
      reuseInstallation: null,
    );
  }

  String _formatMonkeyMuxInstallSize(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    final kibibytes = bytes / 1024;
    if (kibibytes < 1024) {
      return '${kibibytes.toStringAsFixed(kibibytes < 10 ? 1 : 0)} KB';
    }
    final mebibytes = kibibytes / 1024;
    return '${mebibytes.toStringAsFixed(mebibytes < 10 ? 1 : 0)} MB';
  }

  Future<void> _runMonkeyMuxAgentLaunchCommand(
    SshSession session,
    Host host,
    AgentLaunchPreset preset,
    SSHSession shell,
  ) async {
    final command = await _prepareMonkeyMuxAgentLaunchCommand(
      session,
      host,
      preset,
    );
    if (command == null) {
      return;
    }
    _applyPreparedRemoteMuxCommand(session, command);
    if (!mounted ||
        _connectionId != session.connectionId ||
        !identical(_shell, shell)) {
      command.orchestratorLease?.cancel();
      _settleWorktreeLaunch(launched: false);
      return;
    }
    if (session.remoteIsWindows) {
      try {
        await _reopenShellForVisibleTmux(
          session,
          command: command.command,
          requestPty: false,
        );
      } on Object {
        command.orchestratorLease?.complete();
        rethrow;
      }
      _settleWorktreeLaunch(launched: true);
      if (!mounted || _connectionId != session.connectionId) {
        command.orchestratorLease?.complete();
        return;
      }
      _trackPendingOrchestratorAttach(
        session,
        command.sessionName,
        command.orchestratorLease,
      );
      DiagnosticsLogService.instance.info(
        'terminal.agent_launch',
        'command_written',
        fields: {
          'connectionId': session.connectionId,
          'backend': command.backend.storageValue,
          'requestedPty': false,
          if (command.tool case final tool?) 'tool': tool.name,
        },
      );
      return;
    }
    _trackPendingOrchestratorAttach(
      session,
      command.sessionName,
      command.orchestratorLease,
    );
    shell.write(utf8.encode(formatAutoConnectCommandForShell(command.command)));
    _settleWorktreeLaunch(launched: true);
    DiagnosticsLogService.instance.info(
      'terminal.agent_launch',
      'command_written',
      fields: {
        'connectionId': session.connectionId,
        'backend': command.backend.storageValue,
        if (command.tool case final tool?) 'tool': tool.name,
      },
    );
  }

  Future<_PreparedRemoteMuxCommand?> _prepareMonkeyMuxAgentLaunchCommand(
    SshSession session,
    Host host,
    AgentLaunchPreset preset,
  ) async {
    final sessionName = preset.tmuxSessionName?.trim();
    if (sessionName == null || sessionName.isEmpty) {
      return null;
    }
    // A link attaches to the preset's workspace but never starts its agent,
    // so it has no worktree to create either.
    if (widget.openedFromLink || widget.continueTarget != null) {
      return _prepareMonkeyMuxAgentLaunchCommandIn(
        session,
        host,
        preset,
        launchesAgent: false,
      );
    }
    final worktreeLaunch = await prepareTerminalAgentWorktreeLaunch(
      context: context,
      ref: ref,
      session: session,
      preset: preset,
      onCreatingWorktree: _setCreatingWorktree,
      sessionExists: () async =>
          await _monkeyMuxService.runningServerStatusFromInstalledHelpers(
            session,
            sessionName,
          ) !=
          null,
    );
    if (worktreeLaunch == null) {
      return null;
    }
    _PreparedRemoteMuxCommand? command;
    try {
      command = await _prepareMonkeyMuxAgentLaunchCommandIn(
        session,
        host,
        worktreeLaunch.preset,
        existingOnly: worktreeLaunch.attachOnly,
      );
    } finally {
      // Another client may have started the workspace after we made the
      // worktree. The deferred window still needs it even though the attach
      // itself has no agent command. A restore leaves the worktree unused.
      final pending = _pendingPresetAgentWindow;
      final deferred =
          pending != null &&
          pending.connectionId == session.connectionId &&
          pending.sessionName == sessionName &&
          pending.workingDirectory == worktreeLaunch.preset.workingDirectory;
      if (command == null || (command.tool == null && !deferred)) {
        worktreeLaunch.abandon();
      } else if (worktreeLaunch.worktree != null) {
        // The caller settles it once it has used the command or given up.
        _settleWorktreeLaunch(launched: false);
        _unsettledWorktreeLaunch = (
          launch: worktreeLaunch,
          session: session,
          sessionName: sessionName,
        );
      }
    }
    return command;
  }

  /// Settles the worktree of the MonkeyMux preset launch in flight, if any.
  ///
  /// [launched] means the attach command reached the host: the worktree is
  /// kept and then checked against the session's windows. Otherwise the
  /// command was never used and the worktree is rolled back.
  void _settleWorktreeLaunch({required bool launched}) {
    final unsettled = _unsettledWorktreeLaunch;
    if (unsettled == null) return;
    _unsettledWorktreeLaunch = null;
    if (!launched) {
      unsettled.launch.abandon();
      return;
    }
    final mux = _monkeyMuxService;
    unsettled.launch.launched(
      windowDirectories: () async => [
        for (final window in await mux.listWindows(
          unsettled.session,
          unsettled.sessionName,
        ))
          window.currentPath,
      ],
    );
  }

  void _trackPendingOrchestratorAttach(
    SshSession session,
    String sessionName,
    OrchestratorMcpHandshakeLease? lease,
  ) {
    final previous = _pendingOrchestratorAttach;
    if (previous != null) {
      _pendingOrchestratorAttach = null;
      previous.lease.complete();
    }
    if (lease != null) {
      _pendingOrchestratorAttach = (
        connectionId: session.connectionId,
        sessionName: sessionName,
        lease: lease,
      );
    }
  }

  void _completePendingOrchestratorAttach({
    int? connectionId,
    String? sessionName,
  }) {
    final pending = _pendingOrchestratorAttach;
    if (pending == null) return;
    if (connectionId != null && pending.connectionId != connectionId) return;
    if (sessionName != null && pending.sessionName != sessionName) return;
    _pendingOrchestratorAttach = null;
    pending.lease.complete();
  }

  /// [existingOnly] makes the attach fail rather than create the session.
  /// Without [launchesAgent] the attach never starts the preset's agent, and
  /// is always [existingOnly].
  Future<_PreparedRemoteMuxCommand?> _prepareMonkeyMuxAgentLaunchCommandIn(
    SshSession session,
    Host host,
    AgentLaunchPreset preset, {
    bool existingOnly = false,
    bool launchesAgent = true,
  }) async {
    final sessionName = preset.tmuxSessionName?.trim();
    if (sessionName == null || sessionName.isEmpty) {
      return null;
    }

    final executable = await _resolveAgentExecutableForLaunch(
      session,
      preset.tool,
    );
    final launchCommand = buildAgentToolCommand(
      preset.tool,
      additionalArguments: preset.additionalArguments,
      startInYoloMode: _startClisInYoloMode,
      windows: session.remoteIsWindows,
      executable: executable,
    );
    DiagnosticsLogService.instance.info(
      'terminal.agent_launch',
      'monkeymux_start',
      fields: {
        'connectionId': session.connectionId,
        'tool': preset.tool.name,
        'hasWorkingDirectory': preset.hasWorkingDirectory,
      },
    );
    final prepared = await _prepareMonkeyMuxInstallation(
      session,
      sessionName,
      allowRecovery: launchesAgent && !existingOnly,
      unavailableEvent: 'agent_launch_unavailable',
      onInstalled: (installation) {
        DiagnosticsLogService.instance.info(
          'terminal.agent_launch',
          'monkeymux_ready',
          fields: {
            'connectionId': session.connectionId,
            'platform': installation.platform,
            'version': installation.version,
          },
        );
      },
    );
    if (prepared == null || !mounted) {
      return null;
    }
    final installation = prepared.installation;
    final updatePolicy = prepared.updatePolicy;
    final restoring = prepared.recovery?.restore ?? false;
    var agentInNewWindow = false;
    var confirmedLaunch = false;
    OrchestratorMcpHandshakeLease? orchestratorLease;
    late String attachCommand;
    try {
      // A restored or already running workspace ignores the attach-time
      // agent. Honor an explicit preset launch once, in a new window.
      confirmedLaunch = launchesAgent && _takeConfirmedPresetLaunch();
      if (confirmedLaunch) {
        agentInNewWindow =
            restoring ||
            await _monkeyMuxService.runningServerStatus(
                  session,
                  installation,
                  sessionName,
                ) !=
                null;
      }
      final attachStartsAgent =
          launchesAgent && !agentInNewWindow && !restoring;
      final terminalThemeReports = buildTerminalThemeHintReports(
        session.terminalTheme ?? _resolveEffectiveTerminalTheme(),
      );
      final viewportCellSize = _localTerminalViewportCellSize();
      if (monkeyMuxVersionSupportsOrchestratorMcp(installation.version)) {
        orchestratorLease = await ref
            .read(hostOrchestratorPolicyCoordinatorProvider)
            .acquirePolicyHandshake(host.id);
        if (!mounted) {
          orchestratorLease.cancel();
          return null;
        }
      }
      // A live workspace found on the second probe wins over Start fresh.
      // A link also requires a live workspace and never starts an agent.
      final attachExistingOnly =
          existingOnly || (!attachStartsAgent && !restoring);
      attachCommand = buildMonkeyMuxAttachCommand(
        executablePath: installation.executablePath,
        sessionName: sessionName,
        clientId: session.monkeyMuxClientId,
        clipViewport: true,
        terminalColumns: viewportCellSize.columns,
        terminalRows: viewportCellSize.rows,
        workingDirectory: preset.workingDirectory,
        windowName: attachStartsAgent ? preset.tool.label : null,
        launchCommand: attachStartsAgent ? launchCommand : null,
        existingOnly: attachExistingOnly,
        recovery: attachExistingOnly ? null : prepared.recovery,
        terminalThemeReports: terminalThemeReports,
        terminalCapabilityReports: buildTerminalCapabilityHintReports(),
        serverUpdatePolicy: updatePolicy,
        startInYoloMode: _startClisInYoloMode,
        orchestratorMcp: orchestratorLease?.enabled,
        orchestratorUnverified: orchestratorLease?.unverified ?? false,
        helperVersion: installation.version,
        windows: installation.isWindows,
      );
    } on Object catch (error) {
      orchestratorLease?.cancel();
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      _suppressRemoteMuxDetectionConnectionId = session.connectionId;
      DiagnosticsLogService.instance.warning(
        'monkeymux.install',
        'agent_launch_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('MonkeyMux is unavailable.')),
        );
      }
      return null;
    }

    if (!mounted) {
      orchestratorLease?.cancel();
      return null;
    }
    // An attach without the agent is not the imported command, so it must
    // neither ask about nor clear the host's imported-command review. A
    // confirmed preset's agent was just reviewed in the link's sheet, which
    // never offers Always run, so it is not asked about again either.
    final attachStartsAgent = launchesAgent && !agentInNewWindow && !restoring;
    final review = assessAutoConnectCommandExecution(
      attachCommand,
      importedNeedsReview:
          attachStartsAgent &&
          !confirmedLaunch &&
          host.autoConnectRequiresConfirmation,
    );
    if (review.requiresReview &&
        (!await _reviewImportedAutoConnectCommand(review, host) || !mounted)) {
      orchestratorLease?.cancel();
      return null;
    }

    // Publish only after the command and its review succeeded. Otherwise
    // a later attach could launch a deferred agent from a failed attempt.
    _pendingPresetAgentWindow = agentInNewWindow
        ? (
            connectionId: session.connectionId,
            sessionName: sessionName,
            command: launchCommand,
            name: preset.tool.label,
            workingDirectory: preset.workingDirectory,
            // A worktree preset that found its workspace running made no
            // worktree yet; the new window still needs one.
            worktreePreset: preset.launchesInNewWorktree ? preset : null,
          )
        : null;
    return (
      backend: RemoteMuxBackend.monkeyMux,
      command: attachCommand,
      sessionName: sessionName,
      tool: attachStartsAgent ? preset.tool : null,
      orchestratorLease: orchestratorLease,
    );
  }

  void _applyPreparedRemoteMuxCommand(
    SshSession session,
    _PreparedRemoteMuxCommand command,
  ) {
    void apply() {
      final muxContextChanged =
          _tmuxStateConnectionId != session.connectionId ||
          _activeMuxBackend != command.backend ||
          _tmuxSessionName != command.sessionName;
      _activeMuxBackend = command.backend;
      _remoteMuxStartupTool = command.tool;
      session
        ..remoteMuxBackend = command.backend
        ..remoteMuxSessionName = command.sessionName;
      _syncMonkeyMuxClientVisibility(session);
      if (muxContextChanged) {
        _muxVersion = null;
      }
      if (command.backend != RemoteMuxBackend.monkeyMux) {
        return;
      }
      _monkeyMuxAttachEstablished = false;
      _isTmuxActive = true;
      // The attach command is only just being issued on this connection's
      // shell, so no client is confirmed yet.
      _tmuxOwnershipConfirmed = false;
      _tmuxSessionName = command.sessionName;
      _tmuxStateConnectionId = session.connectionId;
      _showTmuxBar = true;
      final configuredWorkingDirectory = _configuredRemoteMuxWorkingDirectory(
        backend: command.backend,
        sessionName: command.sessionName,
      );
      _tmuxLaunchWorkingDirectory = configuredWorkingDirectory;
      _tmuxWorkingDirectory = configuredWorkingDirectory;
      _tmuxCurrentCommand = null;
      _shellCompletionTmuxContextRefreshedAt = null;
      _shellCompletionTmuxContextConnectionId = null;
      _shellCompletionTmuxContextSessionName = null;
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logMuxDetected(backend: _telemetryMuxBackendName(command.backend)),
      );
    }

    if (mounted) {
      setState(apply);
    } else {
      apply();
    }
  }

  String? _preferredTmuxSessionName(Host? host) =>
      _initialTmuxSessionName ??
      resolvePreferredTmuxSessionName(
        structuredSessionName: host?.tmuxSessionName,
        autoConnectCommand: _resolveStoredAutoConnectCommand(host),
      );

  RemoteMultiplexerService get _activeRemoteMultiplexerService =>
      _activeMuxBackend == RemoteMuxBackend.monkeyMux
      ? _monkeyMuxService
      : _tmuxService;

  TerminalConnectionBackend _activeTerminalConnectionBackend(
    SshSession session,
  ) => _terminalBackendService.resolve(
    session,
    activeMuxBackend: _isTmuxActive ? _activeMuxBackend : RemoteMuxBackend.auto,
    sessionName: _isTmuxActive ? _tmuxSessionName : null,
    tmuxExtraFlags: _activeTmuxExtraFlags,
  );

  bool _ownsTerminalConnectionBackend(
    SshSession session,
    TerminalConnectionBackend backend,
    String? windowKey,
  ) =>
      mounted &&
      identical(session, _activeSession()) &&
      _isTmuxActive &&
      _activeMuxBackend == backend.remoteMuxBackend &&
      _tmuxSessionName == backend.sessionName &&
      _activeTmuxExtraFlags == backend.extraFlags &&
      windowKey == resolveTmuxBarActiveWindowKey(_currentTmuxWindowsSnapshot) &&
      !(_tmuxBarKey.currentState?.hasPendingWindowSelection ?? false);

  RemoteMultiplexerService _remoteMultiplexerServiceForBackend(
    RemoteMuxBackend backend,
  ) => backend == RemoteMuxBackend.monkeyMux ? _monkeyMuxService : _tmuxService;

  String? get _activeTmuxExtraFlags =>
      _activeMuxBackend == RemoteMuxBackend.tmux ? _host?.tmuxExtraFlags : null;

  RemoteMuxBackend? _configuredRemoteMuxBackend(Host? host) {
    final sessionName = _initialTmuxSessionName ?? host?.tmuxSessionName;
    if (sessionName == null || sessionName.trim().isEmpty) {
      return null;
    }
    return resolveRemoteMuxStartupBackend(
      host?.remoteMuxBackend,
      tmuxExtraFlags: host?.tmuxExtraFlags,
    );
  }

  String? _configuredRemoteMuxWorkingDirectory({
    required RemoteMuxBackend backend,
    required String sessionName,
  }) => resolveConfiguredMuxWorkingDirectory(
    agentPreset: _autoConnectAgentPreset,
    backend: backend,
    sessionName: sessionName,
    hostWorkingDirectory: _directoryForWorkspace(sessionName),
  );

  PushPageFocusNotifier? _pushFocus;

  void _reportPushFocus() {
    final session = _activeSession();
    final monkeyMux = session?.remoteMuxBackend == RemoteMuxBackend.monkeyMux;
    // During lookup or setup the starting view covers both the previous
    // chat and the terminal. Neither should have its notifications cleared.
    // The connected page can still handle a newer tap during lookup.
    if (_nativeAcpLaunchState != null ||
        _pendingInitialNativeAcpSessionKey != null ||
        _pendingInitialNativeAcpBridgeId != null) {
      _pushFocus?.report(
        (
          hostId: widget.hostId,
          connectionId: null,
          sessionName: null,
          windowId: null,
          bridgeId: null,
          acpSessionId: null,
        ),
        onOpen: _pendingNativeAcpOpenTarget == null
            ? null
            : _tryOpenForegroundPush,
      );
      return;
    }
    _rememberVisibleSession(session);
    _pushFocus?.report((
      hostId: widget.hostId,
      connectionId: _connectionId,
      sessionName: monkeyMux ? session?.activeMuxWindowSessionName : null,
      windowId: monkeyMux ? session?.activeMuxWindowId : null,
      bridgeId: _activeNativeAcpSessionKey?.bridgeId,
      acpSessionId: _activeNativeAcpSessionKey?.acpSessionId,
    ), onOpen: _tryOpenForegroundPush);
  }

  SshSession? _foregroundPushSession(PushNavigationTarget target) {
    if (!mounted || ModalRoute.isCurrentOf(context) != true) return null;
    final session = _activeSession();
    if (session == null ||
        session.isClosing ||
        _isConnecting ||
        _sessionsNotifier?.getState(session.connectionId) !=
            SshConnectionState.connected ||
        !_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        _tmuxStateConnectionId != session.connectionId ||
        target.hostId != session.hostId ||
        (target.connectionId != null &&
            target.connectionId != session.connectionId) ||
        !target.hasWindow ||
        target.sessionName != _tmuxSessionName) {
      return null;
    }
    return session;
  }

  bool _tryOpenForegroundPush(PushNavigationTarget target) {
    final session = _foregroundPushSession(target);
    if (session == null) return false;
    _collapseTmuxOverlayIfExpanded();
    unawaited(_openForegroundPushWindow(session, target));
    return true;
  }

  Future<void> _openForegroundPushWindow(
    SshSession session,
    PushNavigationTarget target,
  ) async {
    TmuxWindow? match(Iterable<TmuxWindow> windows) => _matchMuxWindow(
      windows,
      bridgeId: target.bridgeId,
      windowId: target.windowId,
    );

    // A control request may be stalled. Prefer the navigator's existing
    // snapshot so opening a live conversation needs no round trip.
    var window = match(_currentTmuxWindowsSnapshot ?? const []);
    if (window == null) {
      // The push can beat the new window's first snapshot. Keep the current
      // viewport until we know where to go, and let newer navigation win.
      final generation = _beginNativeAcpNavigation(session);
      bool stillCurrent() =>
          generation == _nativeAcpNavigationGeneration &&
          identical(session, _foregroundPushSession(target));
      try {
        final windows = await _monkeyMuxService.refreshWindows(
          session,
          target.sessionName!,
        );
        if (!mounted || !stillCurrent()) return;
        window = match(windows);
      } on Object catch (error) {
        if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
        if (mounted && stillCurrent()) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not load MonkeyMux windows. Try again.'),
            ),
          );
        }
        return;
      } finally {
        _nativeAcpPendingNavigationGenerations.remove(generation);
        if (mounted && window == null) {
          unawaited(_retryPendingNativeAcpCloseRecovery());
        }
      }
      if (window == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              target.bridgeId == null
                  ? 'The window is no longer available.'
                  : 'The native agent window is no longer available.',
            ),
          ),
        );
        return;
      }
    }

    if (window.isNativeAcp) {
      await _openNativeWindowFromSnapshot(
        session,
        window,
        requestedSessionRef: window.nativeAcpBridgeId == target.bridgeId
            ? target.acpSessionRef
            : null,
        showLiveChatImmediately: true,
      );
    } else {
      await _handleTmuxAction(
        TmuxSwitchWindowAction(window.index, windowId: window.id),
      );
    }
  }

  /// Clears the published mux window snapshot so later terminal
  /// notifications cannot navigate back to a stale window.
  ///
  /// Called whenever the mux context is cleared or replaced; the next
  /// window-list refresh republishes the snapshot when mux is live again.
  /// Prefers [session]'s connection because disconnect flows reset
  /// [_connectionId] before clearing mux state.
  void _clearPublishedMuxWindowSnapshot([SshSession? session]) {
    final connectionId = session?.connectionId ?? _connectionId;
    if (connectionId == null) return;
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionMuxWindowFocus(
          connectionId,
          sessionName: null,
          windowIndex: null,
          windowId: null,
        );
    _reportPushFocus();
  }

  void _clearTmuxState() {
    _cancelHiddenMuxBarArtifactsWatch();
    _automaticPortForwardRootSyncGeneration++;
    _latestMuxWindows = const <TmuxWindow>[];
    _activeArtifactsWindowId = null;
    _activeWindowLinkedArtifacts = const <WindowLinkedArtifact>[];
    _activeLinkedArtifactsNotifier.value = const <WindowLinkedArtifact>[];
    _muxWindowsRevision.value++;
    final session = _observedSession ?? _activeSession();
    _clearPublishedMuxWindowSnapshot(session);
    if (session != null) {
      unawaited(session.updateAutomaticPortForwardProcessRoots(const {}));
    }
    if (_isMonkeyMuxSession(session)) {
      _terminal.resetHostResizeState();
      if (session != null) {
        session
          ..monkeyMuxViewportClippingEnabled = false
          ..remoteMuxBackend = null
          ..remoteMuxSessionName = null;
      }
    }
    if (session?.remoteMuxBackend == RemoteMuxBackend.tmux) {
      session!
        ..remoteMuxBackend = null
        ..remoteMuxSessionName = null;
    }
    _stopTmuxForegroundVerification();
    _completePendingOrchestratorAttach();
    _cancelMonkeyMuxRefreshAndResizeState();
    _cancelPendingTmuxWindowThemeRefresh();
    _tmuxDetectionGeneration += 1;
    _isTmuxActive = false;
    _tmuxOwnershipConfirmed = false;
    _tmuxSessionName = null;
    _monkeyMuxAttachEstablished = false;
    _pendingMonkeyMuxServerReplacement = null;
    _monkeyMuxForegroundFalseProbeCount = 0;
    _muxVersion = null;
    _activeMuxBackend = RemoteMuxBackend.tmux;
    _tmuxStateConnectionId = null;
    _isTmuxSidebarExpanded = _stickySidebarExpanded;
    _isTmuxOverlayExpanded = false;
    _isTmuxBarArranging = false;
    _tmuxSidebarDragOffset.value = 0;
    _remoteMuxStartupTool = null;
    _tmuxLaunchWorkingDirectory = null;
    _tmuxWorkingDirectory = null;
    _tmuxCurrentCommand = null;
    _shellCompletionTmuxContextRefreshedAt = null;
    _shellCompletionTmuxContextConnectionId = null;
    _shellCompletionTmuxContextSessionName = null;
    _clearTerminalOutdatedAgentState();
  }

  void _startTmuxForegroundVerification(
    SshSession session,
    String sessionName,
  ) {
    _tmuxForegroundVerificationTimer?.cancel();
    _tmuxForegroundVerificationInFlight = false;
    _monkeyMuxForegroundFalseProbeCount = 0;
    final generation = ++_tmuxForegroundVerificationGeneration;
    _tmuxForegroundConfirmed = null;
    _tmuxForegroundVerificationTimer = EngagementTimer(
      interval: _tmuxForegroundVerificationInterval,
      onTick: () {
        // Leaving the workspace, here or from elsewhere, prints something, so
        // a silent terminal needs no check.
        if (session.shellOutputChunkSequence != _tmuxForegroundConfirmed) {
          unawaited(
            _verifyTmuxForegroundSession(session, sessionName, generation),
          );
        }
      },
    );
  }

  void _stopTmuxForegroundVerification() {
    _tmuxForegroundVerificationTimer?.cancel();
    _tmuxForegroundVerificationTimer = null;
    _tmuxForegroundVerificationGeneration += 1;
    _tmuxForegroundVerificationInFlight = false;
  }

  Future<void> _refreshMuxVersion({
    required SshSession session,
    required String sessionName,
    required RemoteMuxBackend backend,
    required int detectionGeneration,
  }) async {
    try {
      final version = await _remoteMultiplexerServiceForBackend(backend)
          .detectedVersion(
            session,
            sessionName,
            extraFlags: backend == RemoteMuxBackend.tmux
                ? _host?.tmuxExtraFlags
                : null,
          );
      final normalizedVersion = version?.trim();
      if (!mounted ||
          _connectionId != session.connectionId ||
          detectionGeneration != _tmuxDetectionGeneration ||
          !_isTmuxActive ||
          _activeMuxBackend != backend ||
          _tmuxSessionName != sessionName) {
        return;
      }
      final nextVersion = normalizedVersion == null || normalizedVersion.isEmpty
          ? null
          : normalizedVersion;
      if (_muxVersion != nextVersion) {
        setState(() => _muxVersion = nextVersion);
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'version_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'backend': backend.storageValue,
          'errorType': error.runtimeType,
        },
      );
      if (mounted &&
          _connectionId == session.connectionId &&
          detectionGeneration == _tmuxDetectionGeneration &&
          _isTmuxActive &&
          _activeMuxBackend == backend &&
          _tmuxSessionName == sessionName &&
          _muxVersion != null) {
        setState(() => _muxVersion = null);
      }
    }
  }

  bool _hasActiveNativeWindowForHost(int hostId) =>
      _activeNativeAcpSessionKey?.hostId == hostId;

  Future<void> _verifyTmuxForegroundSession(
    SshSession session,
    String sessionName,
    int generation,
  ) async {
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    if (lifecycleState != null && lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    if (_tmuxForegroundVerificationInFlight ||
        !mounted ||
        generation != _tmuxForegroundVerificationGeneration ||
        _connectionId != session.connectionId ||
        !_isTmuxActive ||
        _tmuxSessionName != sessionName) {
      return;
    }

    _tmuxForegroundVerificationInFlight = true;
    // Read before the probe: what arrives while it runs is not covered by it.
    final checked = session.shellOutputChunkSequence;
    _tmuxForegroundConfirmed = null;
    try {
      final mux = _activeRemoteMultiplexerService;
      if (mux.isExecChannelCoolingDown(session)) {
        DiagnosticsLogService.instance.debug(
          'tmux.ui',
          'foreground_verify_deferred',
          fields: {'connectionId': session.connectionId},
        );
        return;
      }
      final String? foregroundSessionName;
      final bool foregroundMatches;
      if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
        foregroundMatches = await mux.hasForegroundClientOrThrow(
          session,
          sessionName,
        );
        foregroundSessionName = foregroundMatches ? sessionName : null;
      } else {
        foregroundSessionName = await mux.foregroundSessionNameOrThrow(
          session,
          extraFlags: _activeTmuxExtraFlags,
        );
        foregroundMatches = foregroundSessionName == sessionName;
      }
      if (!mounted ||
          generation != _tmuxForegroundVerificationGeneration ||
          _connectionId != session.connectionId ||
          !_isTmuxActive ||
          _tmuxSessionName != sessionName) {
        return;
      }
      if (foregroundMatches) {
        _tmuxForegroundConfirmed = checked;
        _monkeyMuxForegroundFalseProbeCount = 0;
        if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
          _completePendingOrchestratorAttach(
            connectionId: session.connectionId,
            sessionName: sessionName,
          );
        }
        if (!_tmuxOwnershipConfirmed ||
            _unconfirmedNotificationReuseConnectionId == session.connectionId) {
          _latchConfirmedTmuxOwnership(session, sessionName);
        }
        DiagnosticsLogService.instance.debug(
          'tmux.ui',
          'foreground_verified',
          fields: {'connectionId': session.connectionId},
        );
        return;
      }

      _monkeyMuxForegroundFalseProbeCount += 1;
      final replacementPending = _hasPendingMonkeyMuxServerReplacement(
        session,
        sessionName,
      );
      final preserveChrome = shouldPreserveMonkeyMuxChromeAfterAttachProbe(
        backend: _activeMuxBackend,
        serverReplacementPending: replacementPending,
        nativeAgentActive:
            _activeNativeAcpSessionKey != null || _nativeAcpLaunchState != null,
        attachEstablished: _monkeyMuxAttachEstablished,
        consecutiveFalseProbes: _monkeyMuxForegroundFalseProbeCount,
      );
      if (preserveChrome) {
        DiagnosticsLogService.instance.info(
          'tmux.ui',
          'foreground_detach_deferred',
          fields: {
            'connectionId': session.connectionId,
            'replacementPending': replacementPending,
            'nativeAgentActive': _activeNativeAcpSessionKey != null,
            'attempt': _monkeyMuxForegroundFalseProbeCount,
          },
        );
        return;
      }

      final wasMonkeyMux = _activeMuxBackend == RemoteMuxBackend.monkeyMux;
      final hadNativeLaunch = _nativeAcpLaunchState != null;
      DiagnosticsLogService.instance.info(
        'tmux.ui',
        'foreground_detached',
        fields: {
          'connectionId': session.connectionId,
          'hasForegroundSession': foregroundSessionName != null,
        },
      );
      setState(() {
        _clearTmuxState();
        if (wasMonkeyMux) {
          _nativeAcpWindowRequestGeneration++;
          _nativeAcpLaunchGeneration++;
          _cancelNativeAcpWindowOpen(abandon: true);
          _nativeAcpLaunchState = null;
        }
      });
      if (wasMonkeyMux) {
        if (_activeNativeAcpSessionKey != null) {
          _showTerminalViewport();
        } else if (hadNativeLaunch) {
          _resumeTerminalParsing(session);
        }
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'tmux.ui',
        'foreground_verify_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    } finally {
      if (generation == _tmuxForegroundVerificationGeneration) {
        _tmuxForegroundVerificationInFlight = false;
      }
    }
  }

  /// Detects whether the connected session is inside tmux.
  ///
  /// Starts with any structured tmux configuration immediately, then retries
  /// discovery until the shell-side attach command has settled.
  Future<bool> _detectTmux(
    SshSession session, {
    bool skipDelay = false,
    bool preserveExistingTmuxState = false,
    bool isReopeningExistingTerminal = false,
  }) async {
    // Capture the connection ID at the start so we can verify it hasn't
    // changed after async gaps (user may have switched connections).
    final capturedConnectionId = _connectionId;
    final detectionGeneration = ++_tmuxDetectionGeneration;
    final host = _host;
    final configuredBackend = _configuredRemoteMuxBackend(host);
    final preferredSessionName =
        _preferredTmuxSessionName(host) ?? session.remoteMuxSessionName;
    final persistedBackend = session.remoteMuxBackend;
    final muxBackend =
        persistedBackend ??
        (configuredBackend == RemoteMuxBackend.auto
            ? _activeMuxBackend
            : (configuredBackend ?? _activeMuxBackend));
    // Windows remotes (cmd.exe/PowerShell) can't run tmux; only MonkeyMux is
    // viable there. Skip detection when the resolved backend is tmux so we don't
    // fire failing POSIX tmux probes on every connect, but let MonkeyMux
    // detection proceed (its control channel works on Windows). A fresh MonkeyMux
    // session is still started/reattached by the attach command flow.
    if (session.remoteIsWindows && muxBackend == RemoteMuxBackend.tmux) {
      if (mounted) {
        setState(_clearTmuxState);
      } else {
        _clearTmuxState();
      }
      _activateWindowlessInitialNativeTargetIfNeeded(session);
      return false;
    }
    final mux = _remoteMultiplexerServiceForBackend(muxBackend);
    final tmuxStateBelongsToSession =
        _tmuxStateConnectionId == session.connectionId;
    // Window-list recovery may only keep a bar whose client ownership was
    // already proven for this connection. Preserving unconfirmed state here
    // would let a primed bar survive a definitive "not attached" answer.
    final mayPreserveExistingTmuxState =
        preserveExistingTmuxState &&
        tmuxStateBelongsToSession &&
        _tmuxOwnershipConfirmed;
    final existingCandidateSessionName =
        resolveOwnedTmuxDetectionExistingSessionName(
          sessionConnectionId: session.connectionId,
          tmuxStateConnectionId: _tmuxStateConnectionId,
          existingSessionName: _tmuxSessionName,
        );
    final candidateSessionName = resolveTmuxDetectionCandidateSessionName(
      preferredSessionName: preferredSessionName,
      existingSessionName: existingCandidateSessionName,
    );
    final hasExistingVisibleTmuxState =
        tmuxStateBelongsToSession && _isTmuxActive && _tmuxSessionName != null;
    final shouldKeepExistingTmuxStateWhileDetecting =
        mayPreserveExistingTmuxState ||
        (hasExistingVisibleTmuxState &&
            candidateSessionName != null &&
            candidateSessionName == existingCandidateSessionName);
    final shouldPrimeTmuxStateWhileDetecting =
        shouldPrimeTerminalTmuxStateWhileDetecting(
          candidateSessionName: candidateSessionName,
          hasExistingVisibleTmuxState: hasExistingVisibleTmuxState,
          mayPreserveExistingTmuxState: mayPreserveExistingTmuxState,
          isReopeningExistingTerminal: isReopeningExistingTerminal,
        );
    final hadConfirmedTmuxState =
        hasExistingVisibleTmuxState &&
        _tmuxOwnershipConfirmed &&
        // Only the session whose ownership was actually confirmed may be
        // preserved; a probe for a different session name proves nothing
        // about the bar currently on screen.
        candidateSessionName == existingCandidateSessionName;
    final preferredWorkingDirectory = candidateSessionName == null
        ? null
        : _configuredRemoteMuxWorkingDirectory(
            backend: muxBackend,
            sessionName: candidateSessionName,
          );
    var confirmedTmuxActive = false;
    String? confirmedOwnedSessionName;
    var hadDetectionFailure = false;
    bool isCurrentDetection() =>
        mounted &&
        _connectionId == capturedConnectionId &&
        detectionGeneration == _tmuxDetectionGeneration;
    bool preserveExistingTmuxStateIfNeeded({required bool hadFailure}) {
      if (!shouldPreserveTerminalTmuxStateAfterDetectionFailure(
        preserveExistingTmuxState: mayPreserveExistingTmuxState,
        hadConfirmedTmuxState: hadConfirmedTmuxState,
        confirmedTmuxActive: confirmedTmuxActive,
        hadDetectionFailure: hadFailure,
      )) {
        return false;
      }
      final logFields = {
        'connectionId': session.connectionId,
        'confirmedTmuxActive': confirmedTmuxActive,
        'hadDetectionFailure': hadFailure,
      };
      if (hadFailure) {
        DiagnosticsLogService.instance.warning(
          'tmux.ui',
          'detection_preserved_existing',
          fields: logFields,
        );
      } else {
        DiagnosticsLogService.instance.info(
          'tmux.ui',
          'detection_preserved_existing',
          fields: logFields,
        );
      }
      _latchConfirmedTmuxOwnership(session, confirmedOwnedSessionName);
      return true;
    }

    if (mounted) {
      setState(() {
        if (shouldKeepExistingTmuxStateWhileDetecting) {
          if (preferredWorkingDirectory != null) {
            _tmuxLaunchWorkingDirectory = preferredWorkingDirectory;
            _tmuxWorkingDirectory = preferredWorkingDirectory;
          }
        } else if (shouldPrimeTmuxStateWhileDetecting) {
          _isTmuxActive = true;
          _tmuxOwnershipConfirmed = false;
          _tmuxSessionName = candidateSessionName;
          _activeMuxBackend = muxBackend;
          _muxVersion = null;
          _tmuxStateConnectionId = session.connectionId;
          _tmuxLaunchWorkingDirectory = preferredWorkingDirectory;
          _tmuxWorkingDirectory = preferredWorkingDirectory;
          _tmuxCurrentCommand = null;
          _shellCompletionTmuxContextRefreshedAt = null;
        } else if (!mayPreserveExistingTmuxState) {
          _stopTmuxForegroundVerification();
          _isTmuxActive = false;
          _tmuxOwnershipConfirmed = false;
          _tmuxSessionName = null;
          _muxVersion = null;
          _tmuxStateConnectionId = null;
          _tmuxLaunchWorkingDirectory = null;
          _tmuxWorkingDirectory = null;
          _tmuxCurrentCommand = null;
          _shellCompletionTmuxContextRefreshedAt = null;
          _clearTerminalOutdatedAgentState();
        }
      });
    }

    try {
      final retrySchedule = resolveTmuxDetectionRetrySchedule(
        skipDelay: skipDelay,
      );

      for (final delay in retrySchedule) {
        if (delay > Duration.zero) {
          await Future<void>.delayed(delay);
          if (!isCurrentDetection()) {
            return false;
          }
        }

        var active = false;
        final String? foregroundSessionName;
        try {
          if (muxBackend == RemoteMuxBackend.monkeyMux &&
              candidateSessionName != null) {
            active = await mux.hasForegroundClientOrThrow(
              session,
              candidateSessionName,
            );
            foregroundSessionName = active ? candidateSessionName : null;
          } else {
            foregroundSessionName = await mux.foregroundSessionNameOrThrow(
              session,
              extraFlags: host?.tmuxExtraFlags,
            );
            active = candidateSessionName != null
                ? foregroundSessionName == candidateSessionName
                : foregroundSessionName != null;
          }
        } on Object catch (error) {
          hadDetectionFailure = true;
          DiagnosticsLogService.instance.warning(
            'tmux.ui',
            'detection_attempt_failed',
            fields: {
              'connectionId': session.connectionId,
              'hasCandidate': candidateSessionName != null,
              'errorType': error.runtimeType,
            },
          );
          if (candidateSessionName == null &&
              !hadConfirmedTmuxState &&
              !mayPreserveExistingTmuxState) {
            rethrow;
          }
          continue;
        }
        DiagnosticsLogService.instance.debug(
          'tmux.ui',
          'detection_attempt',
          fields: {
            'connectionId': session.connectionId,
            'active': active,
            'hasCandidate': candidateSessionName != null,
            'hasForegroundSession': foregroundSessionName != null,
          },
        );
        if (!isCurrentDetection()) {
          return false;
        }
        if (!active) {
          confirmedTmuxActive = false;
          confirmedOwnedSessionName = null;
          hadDetectionFailure = false;
          continue;
        }
        confirmedTmuxActive = true;
        _monkeyMuxForegroundFalseProbeCount = 0;

        final sessionName = candidateSessionName ?? foregroundSessionName;
        if (!isCurrentDetection()) {
          return false;
        }
        if (sessionName == null) {
          DiagnosticsLogService.instance.debug(
            'tmux.ui',
            'detection_no_session_name',
            fields: {'connectionId': session.connectionId},
          );
          continue;
        }
        confirmedOwnedSessionName = sessionName;
        if (muxBackend == RemoteMuxBackend.monkeyMux) {
          _completePendingOrchestratorAttach(
            connectionId: session.connectionId,
            sessionName: sessionName,
          );
        }

        final List<TmuxWindow> windows;
        try {
          windows = await mux.listWindows(
            session,
            sessionName,
            extraFlags: muxBackend == RemoteMuxBackend.tmux
                ? host?.tmuxExtraFlags
                : null,
          );
        } on Object catch (error) {
          hadDetectionFailure = true;
          DiagnosticsLogService.instance.warning(
            'tmux.ui',
            'detection_windows_failed',
            fields: {
              'connectionId': session.connectionId,
              'errorType': error.runtimeType,
            },
          );
          continue;
        }
        if (!isCurrentDetection()) {
          return false;
        }
        if (windows.isEmpty) {
          DiagnosticsLogService.instance.debug(
            'tmux.ui',
            'detection_empty_windows',
            fields: {'connectionId': session.connectionId},
          );
          continue;
        }
        _syncAutomaticPortForwardProcessRoots(
          session,
          windows,
          sessionName: sessionName,
          extraFlags: muxBackend == RemoteMuxBackend.tmux
              ? host?.tmuxExtraFlags
              : null,
          queryTmuxPanePids: muxBackend == RemoteMuxBackend.tmux,
        );

        // Get the active window's working directory for SFTP/path resolution.
        var tmuxLaunchCwd = preferredWorkingDirectory;
        var tmuxCwd = preferredWorkingDirectory;
        String? tmuxCurrentCommand;
        try {
          final activeWindow = activeTmuxWindow(windows);
          tmuxLaunchCwd ??= activeWindow?.currentPath;
          tmuxCwd ??= activeWindow?.currentPath;
          tmuxCurrentCommand = activeWindow?.currentCommand;
        } on Object {
          // Non-critical — path resolution will fall back to OSC 7.
        }

        if (!isCurrentDetection()) {
          return false;
        }

        setState(() {
          _isTmuxActive = true;
          _tmuxOwnershipConfirmed = true;
          _tmuxSessionName = sessionName;
          _activeMuxBackend = muxBackend;
          _tmuxStateConnectionId = session.connectionId;
          _tmuxLaunchWorkingDirectory = tmuxLaunchCwd;
          _tmuxWorkingDirectory = tmuxCwd;
          _tmuxCurrentCommand = tmuxCurrentCommand;
          _connectionOpenedWorkingDirectory ??= normalizeSftpAbsolutePath(
            tmuxLaunchCwd,
          );
        });
        unawaited(
          _refreshMuxVersion(
            session: session,
            sessionName: sessionName,
            backend: muxBackend,
            detectionGeneration: detectionGeneration,
          ),
        );
        _syncHiddenMuxBarArtifactsWatch();
        session
          ..remoteMuxBackend = muxBackend
          ..remoteMuxSessionName = sessionName;
        if (muxBackend == RemoteMuxBackend.monkeyMux &&
            _activeNativeAcpSessionKey != null) {
          session.setTerminalParsingPaused(paused: true);
        }
        _syncMonkeyMuxClientVisibility(session);
        if (muxBackend == RemoteMuxBackend.monkeyMux) {
          _markMonkeyMuxReconnectEstablished(session, sessionName);
        }
        _startTmuxForegroundVerification(session, sessionName);
        if (_unconfirmedNotificationReuseConnectionId == session.connectionId) {
          _unconfirmedNotificationReuseConnectionId = null;
        }
        DiagnosticsLogService.instance.info(
          'tmux.ui',
          'detection_success',
          fields: {
            'connectionId': session.connectionId,
            'windowCount': windows.length,
          },
        );
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logMuxDetected(backend: _telemetryMuxBackendName(muxBackend)),
        );
        // Prime tmux's per-pane color cache with the active theme as soon
        // as we confirm tmux is running. Without this, an inner TUI like
        // Codex CLI that queries OSC 11 for theme detection would receive
        // whatever stale value tmux had cached (e.g., from a previous
        // attach to a different terminal), and bake the wrong composer
        // surface color into its rendered output.
        if (muxBackend == RemoteMuxBackend.tmux) {
          _primeTmuxTerminalTheme(session);
        }
        await _activateInitialTmuxWindowIfNeeded(session, sessionName, windows);
        await _startPendingPresetAgentWindow(session, sessionName);
        return true;
      }

      if (!isCurrentDetection()) {
        return false;
      }

      bool preserveActiveNativeMonkeyMuxChrome() {
        if (muxBackend != RemoteMuxBackend.monkeyMux ||
            candidateSessionName == null ||
            !_hasActiveNativeWindowForHost(session.hostId) ||
            session.remoteMuxBackend != RemoteMuxBackend.monkeyMux) {
          return false;
        }
        setState(() {
          _isTmuxActive = true;
          _tmuxSessionName = candidateSessionName;
          _activeMuxBackend = RemoteMuxBackend.monkeyMux;
          _tmuxStateConnectionId = session.connectionId;
        });
        _startTmuxForegroundVerification(session, candidateSessionName);
        return true;
      }

      _monkeyMuxForegroundFalseProbeCount += 1;
      final replacementPending = _hasPendingMonkeyMuxServerReplacement(
        session,
        candidateSessionName,
      );
      if (shouldPreserveMonkeyMuxChromeAfterAttachProbe(
        backend: muxBackend,
        serverReplacementPending: replacementPending,
        nativeAgentActive:
            _activeNativeAcpSessionKey != null || _nativeAcpLaunchState != null,
        attachEstablished: _monkeyMuxAttachEstablished,
        consecutiveFalseProbes: _monkeyMuxForegroundFalseProbeCount,
      )) {
        if (_isTmuxActive && candidateSessionName != null) {
          _startTmuxForegroundVerification(session, candidateSessionName);
        }
        DiagnosticsLogService.instance.info(
          'tmux.ui',
          'detection_preserved_during_handoff',
          fields: {
            'connectionId': session.connectionId,
            'replacementPending': replacementPending,
            'nativeAgentActive': _activeNativeAcpSessionKey != null,
            'attempt': _monkeyMuxForegroundFalseProbeCount,
          },
        );
        return false;
      }

      if (hadDetectionFailure && preserveActiveNativeMonkeyMuxChrome()) {
        DiagnosticsLogService.instance.warning(
          'tmux.ui',
          'detection_preserved_for_active_native_window',
          fields: {'connectionId': session.connectionId},
        );
        return false;
      }

      if (preserveExistingTmuxStateIfNeeded(hadFailure: hadDetectionFailure)) {
        return false;
      }

      if (!hadDetectionFailure &&
          _unconfirmedNotificationReuseConnectionId == session.connectionId) {
        _unconfirmedNotificationReuseConnectionId = null;
      }

      if (!mayPreserveExistingTmuxState) {
        final wasMonkeyMuxSession =
            session.remoteMuxBackend == RemoteMuxBackend.monkeyMux;
        final hadNativeLaunch = _nativeAcpLaunchState != null;
        var cancelledUnconfirmedNativeLaunch = false;
        // A run that only ever errored proves nothing either way, so hide the
        // unproven bar without tearing down a possibly-live attach.
        setState(() {
          if (hadDetectionFailure) {
            cancelledUnconfirmedNativeLaunch = _hideUnconfirmedTmuxBar();
          } else {
            _clearTmuxState();
            if (muxBackend == RemoteMuxBackend.monkeyMux &&
                wasMonkeyMuxSession) {
              _nativeAcpWindowRequestGeneration++;
              _nativeAcpLaunchGeneration++;
              _cancelNativeAcpWindowOpen(abandon: true);
              _nativeAcpLaunchState = null;
            }
          }
        });
        if (cancelledUnconfirmedNativeLaunch) {
          _resumeTerminalParsing(session);
        } else if (!hadDetectionFailure &&
            muxBackend == RemoteMuxBackend.monkeyMux &&
            wasMonkeyMuxSession) {
          if (_activeNativeAcpSessionKey != null) {
            _showTerminalViewport();
          } else if (hadNativeLaunch) {
            _resumeTerminalParsing(session);
          }
        }
      }
      DiagnosticsLogService.instance.info(
        'tmux.ui',
        'detection_inactive',
        fields: {
          'connectionId': session.connectionId,
          'inconclusive': hadDetectionFailure,
        },
      );
      _completePendingOrchestratorAttach(connectionId: session.connectionId);
      _activateWindowlessInitialNativeTargetIfNeeded(session);
      return false;
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'tmux.ui',
        'detection_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      if (!isCurrentDetection()) {
        return false;
      }
      if (muxBackend == RemoteMuxBackend.monkeyMux &&
          candidateSessionName != null &&
          _hasActiveNativeWindowForHost(session.hostId) &&
          session.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
        setState(() {
          _isTmuxActive = true;
          _tmuxSessionName = candidateSessionName;
          _activeMuxBackend = RemoteMuxBackend.monkeyMux;
          _tmuxStateConnectionId = session.connectionId;
        });
        _startTmuxForegroundVerification(session, candidateSessionName);
        return false;
      }
      if (preserveExistingTmuxStateIfNeeded(hadFailure: true)) {
        return false;
      }
      if (!mayPreserveExistingTmuxState) {
        // This path is always inconclusive: the probe threw rather than
        // reporting that nothing is attached.
        var cancelledUnconfirmedNativeLaunch = false;
        setState(() {
          cancelledUnconfirmedNativeLaunch = _hideUnconfirmedTmuxBar();
        });
        if (cancelledUnconfirmedNativeLaunch) {
          _resumeTerminalParsing(session);
        }
      }
      _completePendingOrchestratorAttach(connectionId: session.connectionId);
      _activateWindowlessInitialNativeTargetIfNeeded(session);
      return false;
    }
  }

  /// Hides bar state whose client ownership was never proven for this SSH
  /// connection, without tearing down session-level mux plumbing.
  ///
  /// A detection run whose probes only ever errored is inconclusive: the bar
  /// must go because ownership is unproven, but a MonkeyMux attach may well be
  /// live, and [_clearTmuxState] would reset its viewport/host-resize state and
  /// forget the session name needed to re-detect it.
  ///
  /// Returns true when an in-flight native launch was cancelled with no active
  /// native chat key, so the caller can resume terminal parsing after
  /// [setState] completes.
  bool _hideUnconfirmedTmuxBar() {
    _clearPublishedMuxWindowSnapshot();
    _clearTerminalOutdatedAgentState();
    _stopTmuxForegroundVerification();
    _isTmuxActive = false;
    _tmuxOwnershipConfirmed = false;
    _isTmuxSidebarExpanded = _stickySidebarExpanded;
    _isTmuxOverlayExpanded = false;
    _isTmuxBarArranging = false;
    _tmuxSidebarDragOffset.value = 0;
    _muxVersion = null;
    if (_activeNativeAcpSessionKey == null && _nativeAcpLaunchState != null) {
      _nativeAcpWindowRequestGeneration++;
      _nativeAcpLaunchGeneration++;
      _cancelNativeAcpWindowOpen(abandon: true);
      _nativeAcpLaunchState = null;
      return true;
    }
    return false;
  }

  /// Records that an ownership-scoped probe proved this SSH connection owns the
  /// mux client backing the visible bar, and resumes periodic verification.
  ///
  /// Detection can confirm ownership and still fail to list windows. Without
  /// this latch such a bar would stay visible with no periodic re-check, which
  /// is exactly the unverified state the bar must never be left in.
  void _latchConfirmedTmuxOwnership(SshSession session, String? sessionName) {
    if (sessionName == null ||
        !mounted ||
        !_isTmuxActive ||
        _tmuxStateConnectionId != session.connectionId ||
        _tmuxSessionName != sessionName) {
      return;
    }
    if (!_tmuxOwnershipConfirmed) {
      setState(() => _tmuxOwnershipConfirmed = true);
    }
    if (_unconfirmedNotificationReuseConnectionId == session.connectionId) {
      _unconfirmedNotificationReuseConnectionId = null;
    }
    _startTmuxForegroundVerification(session, sessionName);
  }

  /// Opens the confirmed preset's agent in a new window of a workspace that
  /// was already running when the terminal attached.
  ///
  /// A worktree preset gets its worktree now, so the agent never starts in
  /// the shared checkout. The worktree is rolled back if the window fails to
  /// open, and otherwise checked against the workspace's windows.
  Future<void> _startPendingPresetAgentWindow(
    SshSession session,
    String sessionName,
  ) async {
    final pending = _pendingPresetAgentWindow;
    if (pending == null ||
        pending.connectionId != session.connectionId ||
        pending.sessionName != sessionName) {
      return;
    }
    _pendingPresetAgentWindow = null;
    var workingDirectory = pending.workingDirectory;
    TerminalAgentWorktreeLaunch? worktreeLaunch;
    if (pending.worktreePreset case final preset?) {
      if (!mounted) return;
      worktreeLaunch = await prepareTerminalAgentWorktreeLaunch(
        context: context,
        ref: ref,
        session: session,
        preset: preset,
        onCreatingWorktree: _setCreatingWorktree,
      );
      // Not created; the user has been told why.
      if (worktreeLaunch == null) return;
      workingDirectory = worktreeLaunch.preset.workingDirectory;
    }
    var opened = false;
    try {
      if (!mounted) return;
      await _createTmuxWindow(
        session,
        command: pending.command,
        name: pending.name,
        workingDirectory: workingDirectory,
      );
      opened = true;
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Couldn't start ${pending.name}.")),
        );
      }
    } finally {
      if (worktreeLaunch != null) {
        if (opened) {
          final mux = _monkeyMuxService;
          worktreeLaunch.launched(
            windowDirectories: () async => [
              for (final window in await mux.listWindows(session, sessionName))
                window.currentPath,
            ],
          );
        } else {
          worktreeLaunch.abandon();
        }
      }
    }
  }

  void _clearPendingInitialMuxWindowTargets() {
    _pendingInitialTmuxWindowTarget = null;
    _pendingInitialNativeAcpBridgeId = null;
    _pendingInitialNativeAcpSessionRef = null;
  }

  TmuxWindow? _matchPendingInitialMuxWindow(
    List<TmuxWindow> windows, {
    String? sessionName,
  }) {
    final target = _pendingInitialTmuxWindowTarget;
    if (target != null &&
        target.sessionName != null &&
        sessionName != null &&
        target.sessionName != sessionName) {
      return null;
    }
    final bridgeId = _pendingInitialNativeAcpBridgeId;
    final window = _matchMuxWindow(
      windows,
      bridgeId: bridgeId,
      windowId: target?.windowId,
      windowIndex: target?.windowIndex,
    );
    // A disconnect during an open can leave only a fork reference. Both
    // initial activation paths must verify it before following a retired
    // bridge, even if the replacement is also the default window.
    final reference = _pendingInitialNativeAcpSessionRef;
    if (!_pendingNativeTargetFromNotification &&
        reference != null &&
        bridgeId != null &&
        window != null &&
        window.nativeAcpBridgeId != bridgeId &&
        pushNativeChat(bridgeId, window.nativeAcpSessionId)?.sessionRef !=
            reference) {
      _defaultMuxWindow = null;
      return null;
    }
    return window;
  }

  // A window id can be recycled. When a push identifies a bridge, never
  // fall back to a different chat that happens to have the same window id.
  // Restarting a chat gives its window a new bridge, and often a new id, so
  // a notification sent before the restart matches by the bridge it replaced.
  TmuxWindow? _matchMuxWindow(
    Iterable<TmuxWindow> windows, {
    String? bridgeId,
    String? windowId,
    int? windowIndex,
  }) {
    if (bridgeId != null) {
      return windows
              .where(
                (window) =>
                    window.nativeAcpBridgeId == bridgeId && window.isNativeAcp,
              )
              .firstOrNull ??
          windows
              .where(
                (window) =>
                    window.nativeAcpPreviousBridgeIds.contains(bridgeId),
              )
              .firstOrNull;
    }
    if (windowId != null) {
      return windows.where((window) => window.id == windowId).firstOrNull;
    }
    if (windowIndex == null) return null;
    return windows.where((window) => window.index == windowIndex).firstOrNull;
  }

  Future<void> _activateInitialTmuxWindowIfNeeded(
    SshSession session,
    String sessionName,
    List<TmuxWindow> windows,
  ) async {
    // A cold push can arrive before the navigator subscribes.
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      _adoptRestoredNativeWindows(session, windows);
    }
    // The continuation awaits its own exact selection after detection.
    if (_continuationTarget != null) return;
    if (_pendingInitialNativeAcpSessionKey != null &&
        _activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      final target = _pendingInitialNativeAcpSessionKey!;
      _openPendingNativeAcpTarget(session, windows);
      if (_pendingInitialNativeAcpSessionKey != null) {
        _pendingInitialNativeAcpSessionKey = null;
        _clearPendingInitialMuxWindowTargets();
        final manager = ref.read(acpSessionManagerProvider);
        final tracked =
            manager.state.byKeyValue(target.value) ??
            (target.acpSessionId.isEmpty
                ? manager.state.sessions
                      .where(
                        (candidate) =>
                            candidate.key.hostId == target.hostId &&
                            candidate.key.providerId == target.providerId &&
                            candidate.key.bridgeId == target.bridgeId &&
                            candidate.isLive,
                      )
                      .firstOrNull
                : null);
        // A recent chosen for sharing may have lost its window. Let the
        // embedded chat reconnect it through the normal permission flow.
        if (_pendingShareReconnect?.isCurrent() == false) return;
        final share = IncomingShareScope.maybeOf(context);
        final shareTarget =
            share?.destination?.matches(target) == true &&
            share?.isCurrent?.call() != false;
        if (shareTarget ||
            manager.setupFailure(target) != null ||
            (tracked != null && tracked.isLive)) {
          _openNativeAcpSession(tracked?.key ?? target);
          return;
        }
        ref
            .read(activeSessionsProvider.notifier)
            .updateSessionNativeAcpFocus(session.connectionId, key: null);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('The native agent window is no longer available.'),
          ),
        );
        // The chat closed while this device was away. A plain connection
        // would now open the active window, so do the same.
        if (!_pendingNativeTargetFromNotification && !widget.openedFromLink) {
          _defaultMuxWindow = _DefaultMuxWindow(_nativeAcpNavigationGeneration);
          _openDefaultNativeWindow(session, windows);
        }
      }
      return;
    }
    if (_pendingInitialNativeAcpSessionKey != null &&
        _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      _activateWindowlessInitialNativeTargetIfNeeded(session);
      return;
    }
    final target = _pendingInitialTmuxWindowTarget;
    final pendingBridgeId = _pendingInitialNativeAcpBridgeId;
    final pendingSessionRef = _pendingInitialNativeAcpSessionRef;
    if (target == null && pendingBridgeId == null) {
      return;
    }
    if (target != null &&
        target.sessionName != null &&
        target.sessionName != sessionName) {
      return;
    }
    final targetWindow = _matchPendingInitialMuxWindow(
      windows,
      sessionName: sessionName,
    );
    if (targetWindow == null) {
      _clearPendingInitialMuxWindowTargets();
      if (pendingBridgeId != null &&
          _activeMuxBackend == RemoteMuxBackend.monkeyMux) {
        ref
            .read(activeSessionsProvider.notifier)
            .updateSessionNativeAcpFocus(session.connectionId, key: null);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('The native agent window is no longer available.'),
          ),
        );
        return;
      }
      if (target != null && target.reportMissing) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Window ${target.windowIndex} isn't open anymore."),
          ),
        );
      }
      return;
    }
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        targetWindow.isNativeAcp) {
      _clearPendingInitialMuxWindowTargets();
      await _openNativeWindowFromSnapshot(
        session,
        targetWindow,
        requestedSessionRef: targetWindow.nativeAcpBridgeId == pendingBridgeId
            ? pendingSessionRef
            : null,
      );
      return;
    }
    if (_activatingInitialTmuxWindow) {
      return;
    }
    _activatingInitialTmuxWindow = true;
    final navigationGeneration = _nativeAcpNavigationGeneration;
    try {
      await _switchTmuxWindow(
        session,
        targetWindow.index,
        // A window matched by its bridge may no longer have the pushed id.
        windowId: pendingBridgeId != null ? targetWindow.id : target?.windowId,
        forceVisibleTmux: target?.requiresVisibleSession ?? false,
        deferPostSwitchExec: false,
      );
      // The user can have opened another window before the server replied.
      if (!mounted || navigationGeneration != _nativeAcpNavigationGeneration) {
        return;
      }
      session.hasExplicitTerminalSelection = true;
      if (_activeNativeAcpSessionKey != null) {
        _showTerminalViewport();
      } else if (session.activeNativeAcpSessionKey != null) {
        ref
            .read(activeSessionsProvider.notifier)
            .updateSessionNativeAcpFocus(session.connectionId, key: null);
      }
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      if (mounted) {
        _showTmuxActionFailure(
          error,
          TmuxSwitchWindowAction(targetWindow.index),
        );
      }
    } finally {
      _activatingInitialTmuxWindow = false;
      if (identical(_pendingInitialTmuxWindowTarget, target) &&
          _pendingInitialNativeAcpBridgeId == pendingBridgeId) {
        _clearPendingInitialMuxWindowTargets();
      }
    }
  }

  String? _resolveStoredAutoConnectCommand(Host? host) =>
      resolveStoredAutoConnectCommand(
        host,
        hasUnsupportedAutoConnectAgentPreset:
            _hasUnsupportedAutoConnectAgentPreset,
        autoConnectAgentPreset: _autoConnectAgentPreset,
        startClisInYoloMode: _startClisInYoloMode,
      );

  /// Wraps the terminal view with the inline tmux window controls.
  ///
  /// Wide layouts use a collapsible left side panel. Narrow layouts keep the
  /// bottom bar: when tmux is active, the terminal gets bottom padding equal
  /// to the handle height so the collapsed handle sits over empty space; when
  /// expanded, the bar slides up over the terminal content. When tmux is not
  /// active, the terminal fills the entire space.
  Widget _buildTerminalWithTmuxBar(
    TerminalThemeData terminalTheme,
    bool isMobile,
    ThemeData theme,
    SshConnectionState connectionState,
  ) {
    final showTmux = _hasBarSpace(connectionState);
    final configuredMuxExpected = _reserveMuxChromeBeforeActivation;

    return LayoutBuilder(
      builder: (context, constraints) {
        _terminalViewportLayoutSize = Size(
          constraints.maxWidth,
          constraints.maxHeight,
        );
        final tmuxBarSafeInsets = resolveTmuxBarSafeInsets(
          MediaQuery.of(context),
        );
        final tmuxBarAvailableWidth = max(
          0,
          constraints.maxWidth - tmuxBarSafeInsets.horizontal,
        ).toDouble();
        final expectedTmuxBarPlacement = showTmux || configuredMuxExpected
            ? resolveTmuxBarPlacement(tmuxBarAvailableWidth)
            : TmuxBarPlacement.bottomOverlay;
        final tmuxBarPlacement = showTmux
            ? expectedTmuxBarPlacement
            : TmuxBarPlacement.bottomOverlay;
        _isTmuxBarSidebar =
            showTmux && tmuxBarPlacement == TmuxBarPlacement.sidebar;
        final availableHeight = max(
          0,
          constraints.maxHeight - tmuxBarSafeInsets.bottom,
        ).toDouble();
        _terminalViewportReservedWidth =
            expectedTmuxBarPlacement == TmuxBarPlacement.sidebar
            ? resolveTmuxSidebarWidth(
                isExpanded: _isTmuxSidebarExpanded,
                dragOffset: _tmuxSidebarDragOffset.value,
              )
            : 0.0;
        _terminalViewportReservedBottomPadding =
            expectedTmuxBarPlacement == TmuxBarPlacement.bottomOverlay &&
                (showTmux || configuredMuxExpected)
            ? _TmuxExpandableBar.handleHeight + tmuxBarSafeInsets.bottom
            : 0.0;

        if (tmuxBarPlacement == TmuxBarPlacement.sidebar) {
          return _buildTerminalWithTmuxSidebar(
            terminalTheme,
            isMobile,
            theme,
            connectionState,
            availableHeight: availableHeight,
            safeInsets: tmuxBarSafeInsets,
          );
        }

        final targetBottomPadding = showTmux
            ? _TmuxExpandableBar.handleHeight + tmuxBarSafeInsets.bottom
            : 0.0;
        final terminalContent = Positioned.fill(
          child: ColoredBox(
            color: terminalTheme.background,
            child: Column(
              children: [
                Expanded(
                  child: _overlayUploadProgressStrip(
                    _buildTerminalView(
                      terminalTheme,
                      isMobile,
                      connectionState,
                      hostsActivityInBottomBar: showTmux,
                    ),
                    applyBottomSafeArea: targetBottomPadding <= 0,
                  ),
                ),
                SizedBox(height: targetBottomPadding),
              ],
            ),
          ),
        );

        return TweenAnimationBuilder<double>(
          tween: Tween<double>(end: targetBottomPadding),
          duration: _tmuxBarRevealDuration,
          curve: Curves.easeOutCubic,
          child: _buildTmuxExpandableBar(
            theme,
            availableHeight,
            placement: TmuxBarPlacement.bottomOverlay,
          ),
          builder: (context, animatedBottomPadding, child) {
            final barOpacity = resolveTmuxBarRevealOpacity(
              animatedBottomPadding,
            );

            return Stack(
              children: [
                // Reserve actual layout space for the collapsed handle so the
                // terminal viewport ends exactly at the handle boundary.
                terminalContent,
                // Both layers are keyed: unkeyed, the dismiss region showing
                // up took over the bar's slot, and the bar's GlobalKey moved
                // its whole subtree under a new MediaQuery on every expand and
                // collapse.
                if (showTmux && _isTmuxOverlayExpanded)
                  Positioned.fill(
                    key: const ValueKey('tmux-terminal-dismiss-layer'),
                    child: Listener(
                      key: const ValueKey('tmux-terminal-dismiss-region'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (_) => _collapseTmuxBarIfExpanded(),
                      child: const SizedBox.expand(),
                    ),
                  ),
                if (showTmux || animatedBottomPadding > 0)
                  Positioned(
                    key: const ValueKey('tmux-bar-layer'),
                    left: tmuxBarSafeInsets.left,
                    right: tmuxBarSafeInsets.right,
                    bottom: resolveTmuxBarRevealBottomOffset(
                      animatedBottomPadding,
                    ),
                    child: IgnorePointer(
                      ignoring: barOpacity == 0,
                      child: Opacity(
                        opacity: barOpacity,
                        // The position already clears the side insets, so
                        // the bar's rows must not pad for them again.
                        child: MediaQuery.removePadding(
                          context: context,
                          removeLeft: true,
                          removeRight: true,
                          child: child ?? const SizedBox.shrink(),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildTerminalWithTmuxSidebar(
    TerminalThemeData terminalTheme,
    bool isMobile,
    ThemeData theme,
    SshConnectionState connectionState, {
    required double availableHeight,
    required EdgeInsets safeInsets,
  }) => ColoredBox(
    color: terminalTheme.background,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: safeInsets.left),
        ValueListenableBuilder<double>(
          valueListenable: _tmuxSidebarDragOffset,
          // The spacer clears the left inset and the right one belongs to
          // the terminal, so the bar's rows must not pad for either.
          child: Builder(
            builder: (context) => MediaQuery.removePadding(
              context: context,
              removeLeft: true,
              removeRight: true,
              child: _buildTmuxExpandableBar(
                theme,
                availableHeight,
                placement: TmuxBarPlacement.sidebar,
              ),
            ),
          ),
          builder: (context, dragOffset, child) {
            final sidebarWidth = resolveTmuxSidebarWidth(
              isExpanded: _isTmuxSidebarExpanded,
              dragOffset: dragOffset,
            );
            _terminalViewportReservedWidth = sidebarWidth;
            return SizedBox(width: sidebarWidth, child: child);
          },
        ),
        Expanded(
          child: _buildTerminalViewWithConsumedLeftSafeInset(
            terminalTheme,
            isMobile,
            connectionState,
            consumedLeftSafeInset: safeInsets.left,
          ),
        ),
      ],
    ),
  );

  /// Overlays the upload progress line along the terminal's bottom edge.
  ///
  /// The line tracks a paste upload, or else a MonkeyMux helper upload on
  /// this connection, which can start from the connect flow, an agent launch,
  /// or a native agent session.
  ///
  /// The line floats over the last row instead of taking layout space so the
  /// viewport, and therefore the remote pty, keeps its size for the duration
  /// of an upload. [applyBottomSafeArea] lifts it above the home indicator
  /// when nothing else (keyboard toolbar, tmux handle) already reserves that
  /// inset. Like the keyboard toolbar's divider, it stops at iPhone Duo's
  /// vertical bar, whose strip holds the screen's controls.
  Widget _overlayUploadProgressStrip(
    Widget terminalView, {
    required bool applyBottomSafeArea,
  }) {
    final showArtifactPills = ref.watch(
      showLinkedArtifactPillsNotifierProvider,
    );
    final showsTerminalFloatingArtifacts =
        showArtifactPills &&
        _activeNativeAcpSessionKey == null &&
        _nativeAcpLaunchState == null &&
        _activeWindowLinkedArtifacts.isNotEmpty &&
        _scrollbackSearch == null &&
        _readCurrentConnectionState() == SshConnectionState.connected;
    final terminalArtifactsCollapsed =
        _terminalArtifactsCollapsedOverride ?? _isUsingAltBuffer;
    return Stack(
      fit: StackFit.expand,
      children: [
        terminalView,
        if (showsTerminalFloatingArtifacts)
          Positioned(
            top: 4,
            left: 0,
            right: 0,
            child: SafeArea(
              top: false,
              bottom: false,
              child: LinkedArtifactFloatingBar(
                barKey: const ValueKey('terminal-floating-artifacts'),
                artifacts: _activeWindowLinkedArtifacts,
                collapsed: terminalArtifactsCollapsed,
                onToggleCollapsed: () => setState(
                  () => _terminalArtifactsCollapsedOverride =
                      !terminalArtifactsCollapsed,
                ),
                onOpenSheet: () => unawaited(_openActiveLinkedArtifactsSheet()),
                onOpenFile: _openLinkedArtifactFile,
              ),
            ),
          ),
        Positioned(
          left: 0,
          right: 0,
          bottom: FluttyTheme.spacingMd,
          child: SafeArea(
            top: false,
            bottom: applyBottomSafeArea,
            child: Center(
              child: ValueListenableBuilder<bool>(
                valueListenable: _creatingWorktree,
                builder: (context, creating, _) {
                  final disableAnimations =
                      MediaQuery.maybeDisableAnimationsOf(context) ?? false;
                  return AnimatedSwitcher(
                    duration: disableAnimations
                        ? Duration.zero
                        : const Duration(milliseconds: 150),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeOutCubic,
                    child: creating
                        ? const AgentWorktreeCreatingIndicator(
                            key: Key('terminal-worktree-creating'),
                          )
                        : const SizedBox.shrink(),
                  );
                },
              ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: ListenableBuilder(
            listenable: _uploadProgressListenable,
            builder: (context, _) {
              final strip = _currentUploadProgressStrip();
              final outdatedOffer = strip == null && !_creatingWorktree.value
                  ? _currentTerminalOutdatedRestartOffer()
                  : null;
              final verticalBarEdge = SystemVerticalBarScope.maybeOf(context)
                  ?.edge;
              final disableAnimations =
                  MediaQuery.maybeDisableAnimationsOf(context) ?? false;
              return AnimatedSwitcher(
                duration: disableAnimations
                    ? Duration.zero
                    : const Duration(milliseconds: 150),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeOutCubic,
                child: strip != null
                    ? SafeArea(
                        key: const ValueKey<String>(
                          'terminal-paste-upload-strip',
                        ),
                        top: false,
                        left: verticalBarEdge == SystemVerticalBarEdge.left,
                        right: verticalBarEdge == SystemVerticalBarEdge.right,
                        bottom: applyBottomSafeArea,
                        child: strip,
                      )
                    : outdatedOffer != null
                    ? SafeArea(
                        key: ValueKey<String>(
                          'terminal-outdated-restart:${outdatedOffer.dismissalKey}',
                        ),
                        top: false,
                        bottom: applyBottomSafeArea,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            FluttyTheme.spacingSm,
                            0,
                            FluttyTheme.spacingSm,
                            FluttyTheme.spacingSm,
                          ),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 640),
                              child: AgentOutdatedRestartBanner(
                                offer: outdatedOffer,
                                restarting: _isRestartingActiveTerminalWindow,
                                onRestart: () => unawaited(
                                  _restartOutdatedTerminalWindow(outdatedOffer),
                                ),
                                onDismiss: () {
                                  setState(
                                    () => _dismissedTerminalOutdatedOfferKey =
                                        outdatedOffer.dismissalKey,
                                  );
                                  _focusKeyboardInput();
                                },
                              ),
                            ),
                          ),
                        ),
                      )
                    : const SizedBox.shrink(
                        key: ValueKey<String>('terminal-paste-upload-hidden'),
                      ),
              );
            },
          ),
        ),
      ],
    );
  }

  TerminalPasteUploadStrip? _currentUploadProgressStrip() {
    final pasteProgress = _pasteUploadProgress.value;
    if (pasteProgress != null) {
      return TerminalPasteUploadStrip(progress: pasteProgress);
    }
    final connectionId = _connectionId;
    final installProgress = connectionId == null
        ? null
        : _monkeyMuxInstallerService.uploadProgress.value[connectionId];
    if (installProgress == null) {
      return null;
    }
    return TerminalPasteUploadStrip(
      progress: TerminalPasteUploadProgress(
        uploadedBytes: installProgress.uploadedBytes,
        totalBytes: installProgress.totalBytes,
      ),
      label: TerminalPasteUploadStrip.monkeyMuxInstallLabel,
    );
  }

  /// Shows the progress line for a new paste upload and returns a generation
  /// that identifies it, so a later upload's completion cannot hide the line
  /// of one that started after it.
  int _beginPasteUpload(TerminalPasteUploadProgress progress) {
    final generation = ++_pasteUploadGeneration;
    if (mounted) {
      _pasteUploadProgress.value = progress;
    }
    return generation;
  }

  void _updatePasteUpload(
    int generation,
    TerminalPasteUploadProgress Function(TerminalPasteUploadProgress current)
    update,
  ) {
    if (!mounted || generation != _pasteUploadGeneration) {
      return;
    }
    final current = _pasteUploadProgress.value;
    if (current != null) {
      _pasteUploadProgress.value = update(current);
    }
  }

  /// Hides the progress line once the upload of [generation] has finished.
  void _endPasteUpload(int generation) {
    if (mounted && generation == _pasteUploadGeneration) {
      _pasteUploadProgress.value = null;
    }
  }

  Widget _buildTerminalViewWithConsumedLeftSafeInset(
    TerminalThemeData terminalTheme,
    bool isMobile,
    SshConnectionState connectionState, {
    required double consumedLeftSafeInset,
  }) {
    final terminalView = _overlayUploadProgressStrip(
      _buildTerminalView(terminalTheme, isMobile, connectionState),
      applyBottomSafeArea: false,
    );
    if (consumedLeftSafeInset <= 0) {
      return terminalView;
    }

    final mediaQuery = MediaQuery.of(context);
    return MediaQuery(
      data: mediaQuery.copyWith(
        padding: EdgeInsets.fromLTRB(
          0,
          mediaQuery.padding.top,
          mediaQuery.padding.right,
          mediaQuery.padding.bottom,
        ),
        viewPadding: EdgeInsets.fromLTRB(
          0,
          mediaQuery.viewPadding.top,
          mediaQuery.viewPadding.right,
          mediaQuery.viewPadding.bottom,
        ),
      ),
      child: terminalView,
    );
  }

  /// Builds the tmux expandable bar for the active terminal layout.
  Widget _buildTmuxExpandableBar(
    ThemeData theme,
    double availableHeight, {
    required TmuxBarPlacement placement,
    bool pinnedOpen = false,
    Widget? pinnedHeader,
  }) {
    final connectionId = _connectionId;
    if (connectionId == null || _tmuxSessionName == null) {
      return const SizedBox.shrink();
    }

    final session = _sessionsNotifier?.getSession(connectionId);
    if (session == null) return const SizedBox.shrink();

    final monetizationState =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final isProUser = monetizationState.allowsFeature(
      MonetizationFeature.agentLaunchPresets,
    );

    return _TmuxExpandableBar(
      key: _tmuxBarKey,
      session: session,
      tmuxSessionName: _tmuxSessionName!,
      hostLabel: _host?.label,
      remoteMultiplexerService: _activeRemoteMultiplexerService,
      activeMuxBackend: _activeMuxBackend,
      tmuxExtraFlags: _activeTmuxExtraFlags,
      availableHeight: availableHeight,
      placement: placement,
      pinnedOpen: pinnedOpen,
      pinnedHeader: pinnedHeader,
      onPinnedEscape: _focusKeyboardInput,
      onSidebarSelectionComplete: _handleTmuxBarCollapsedForKeyboard,
      recoveryGeneration: _tmuxBarRecoveryGeneration,
      isProUser: isProUser,
      startClisInYoloMode: _startClisInYoloMode,
      initiallyExpanded: placement == TmuxBarPlacement.sidebar
          ? _isTmuxSidebarExpanded
          : _isTmuxOverlayExpanded,
      ref: ref,
      onAction: _handleTmuxAction,
      onOverlayOpening: _nativeComposerFocusController.hideSelectionOverlay,
      onExpandedChanged: _handleTmuxBarExpandedChanged,
      onArrangingChanged: _handleTmuxBarArrangingChanged,
      onSidebarDragOffsetChanged: _handleTmuxSidebarDragOffsetChanged,
      onWindowsChanged: (windows) {
        if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
          if (windows.isNotEmpty) {
            _monkeyMuxAttachEstablished = true;
            unawaited(_reportUnrestoredWindows(session));
            if (_tmuxOwnershipConfirmed &&
                _unconfirmedNotificationReuseConnectionId ==
                    session.connectionId) {
              _unconfirmedNotificationReuseConnectionId = null;
            }
          }
          _adoptRestoredNativeWindows(session, windows);
          _syncTerminalProgressFromActiveMonkeyMuxWindow(session, windows);
          _openPendingNativeAcpTarget(session, windows);
          _openDefaultNativeWindow(session, windows);
          _acknowledgeVisibleNativeAlerts(session, windows);
          if (_initialMonkeyMuxWindowWait != null &&
              activeTmuxWindow(windows) != null) {
            _revealInitialMonkeyMuxWindow(session);
          }
          _preloadNativeAcpMuxWindows(session, windows);
        }
        _publishActiveMuxWindowSnapshot(session, windows);
        _syncActiveWindowLinkedArtifacts(windows);
        _syncTerminalOutdatedAgentOffer(session, windows);
        _syncAutomaticPortForwardProcessRoots(
          session,
          windows,
          sessionName: _tmuxSessionName,
          extraFlags: _activeTmuxExtraFlags,
          queryTmuxPanePids: _activeMuxBackend == RemoteMuxBackend.tmux,
        );
      },
      onWindowStateChanged: _handleTmuxWindowStateChanged,
      onActiveWindowTerminalModeChanged: _handleActiveWindowTerminalModeChanged,
      onWindowLoadStalled: _recoverTmuxWindowPanel,
      onSessionEnded: _handleMuxSessionEnded,
      activeNativeAcpSessionKey: _activeNativeAcpSessionKey,
      openingNativeChat: _openingNativeChat,
      nativeChatActions: _nativeChatActions,
      scopeWorkingDirectory: resolveTmuxAiSessionScopeWorkingDirectory(
        activeNativeWorkingDirectory: _activeNativeAcpWorkingDirectoryPath,
        liveTerminalWorkingDirectory: _liveWorkingDirectoryPath,
        tmuxWorkingDirectory: _tmuxWorkingDirectory,
        sessionWorkingDirectory: session.workingDirectory,
      ),
    );
  }

  OpeningNativeChat? get _openingNativeChat {
    final launch = _nativeAcpLaunchState;
    return launch == null ? null : (bridgeId: launch.bridgeId);
  }

  String? get _activeNativeAcpWorkingDirectoryPath {
    if (_activeNativeAcpSessionKey == null) return null;
    final stateCwd = _activeNativeAcpSessionState?.cwd.trim();
    if (stateCwd != null && stateCwd.isNotEmpty) return stateCwd;
    final windowCwd = _activeNativeAcpMuxWindow?.currentPath?.trim();
    if (windowCwd != null && windowCwd.isNotEmpty) return windowCwd;
    return null;
  }

  void _cancelHiddenMuxBarArtifactsWatch() {
    unawaited(_hiddenMuxBarArtifactsWatch?.cancel());
    _hiddenMuxBarArtifactsWatch = null;
    _hiddenMuxBarArtifactsConnectionId = null;
    _hiddenMuxBarArtifactsSessionName = null;
  }

  /// Keeps MonkeyMux window/artifact updates flowing on the shared control
  /// channel when the user hides the mux bar, without enabling periodic
  /// process discovery.
  void _syncHiddenMuxBarArtifactsWatch({bool? shouldWatchOverride}) {
    final session = _activeSession();
    final sessionName = _tmuxSessionName;
    final shouldWatch =
        mounted &&
        (shouldWatchOverride ?? !_showTmuxBar) &&
        _isTmuxActive &&
        _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        session != null &&
        sessionName != null &&
        sessionName.isNotEmpty;
    if (!shouldWatch) {
      _cancelHiddenMuxBarArtifactsWatch();
      return;
    }
    if (_hiddenMuxBarArtifactsWatch != null &&
        _hiddenMuxBarArtifactsConnectionId == session.connectionId &&
        _hiddenMuxBarArtifactsSessionName == sessionName) {
      return;
    }
    _cancelHiddenMuxBarArtifactsWatch();
    _hiddenMuxBarArtifactsConnectionId = session.connectionId;
    _hiddenMuxBarArtifactsSessionName = sessionName;
    _hiddenMuxBarArtifactsWatch = _monkeyMuxService
        .watchWindowStatusChanges(session, sessionName)
        .listen((event) {
          if (!mounted || _showTmuxBar) return;
          if (event is TmuxWindowListEvent) {
            _syncActiveWindowLinkedArtifacts(event.windows);
          }
        });
  }

  void _syncActiveWindowLinkedArtifacts(List<TmuxWindow> windows) {
    _latestMuxWindows = windows;
    _muxWindowsRevision.value++;
    final active = _resolveActiveWindowForArtifacts(windows);
    final nextArtifacts =
        active?.linkedArtifacts ?? const <WindowLinkedArtifact>[];
    final nextWindowId = active?.id?.trim();
    if (listEquals(_activeWindowLinkedArtifacts, nextArtifacts) &&
        _activeArtifactsWindowId == nextWindowId) {
      return;
    }
    if (_activeArtifactsWindowId != nextWindowId) {
      _terminalArtifactsCollapsedOverride = null;
    }
    _activeArtifactsWindowId = nextWindowId;
    _activeWindowLinkedArtifacts = nextArtifacts;
    _activeLinkedArtifactsNotifier.value = nextArtifacts;
    if (mounted) {
      setState(() {});
    }
  }

  TmuxWindow? _resolveActiveWindowForArtifacts(List<TmuxWindow> windows) {
    final activeNativeKey = _activeNativeAcpSessionKey;
    if (activeNativeKey != null) {
      for (final window in windows) {
        if (MonkeyMuxService.windowOwnsAcpSession(
          window,
          bridgeId: activeNativeKey.bridgeId,
          acpSessionId: activeNativeKey.acpSessionId,
          includePrevious: true,
        )) {
          return window;
        }
      }
      return null;
    }
    return activeTmuxWindow(windows);
  }

  Future<void> _openActiveLinkedArtifactsSheet() async {
    if (_activeWindowLinkedArtifacts.isEmpty || !mounted) return;
    final session = _activeSession();
    final sessionName = _tmuxSessionName ?? session?.remoteMuxSessionName;
    final ownerNativeKey = _activeNativeAcpSessionKey;
    final ownerWindow = _resolveActiveWindowForArtifacts(_latestMuxWindows);
    final ownerWindowId = ownerWindow?.id?.trim() ?? _activeArtifactsWindowId;
    final ownerAcpSessionId = ownerWindow?.nativeAcpSessionId?.trim();
    final canMutate =
        _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        session != null &&
        sessionName != null &&
        sessionName.isNotEmpty &&
        ownerWindowId != null &&
        ownerWindowId.isNotEmpty;
    final muxService = canMutate ? ref.read(monkeyMuxServiceProvider) : null;

    TmuxWindow? resolveOwnerWindow() {
      if (ownerNativeKey != null) {
        for (final window in _latestMuxWindows) {
          if (MonkeyMuxService.windowOwnsAcpSession(
            window,
            bridgeId: ownerNativeKey.bridgeId,
            acpSessionId: ownerNativeKey.acpSessionId,
            includePrevious: true,
          )) {
            return window;
          }
        }
        return null;
      }
      if (ownerWindowId == null || ownerWindowId.isEmpty) return null;
      for (final window in _latestMuxWindows) {
        if (window.id?.trim() == ownerWindowId) {
          return window;
        }
      }
      return null;
    }

    final sheetArtifacts = ValueNotifier<List<WindowLinkedArtifact>>(
      _activeWindowLinkedArtifacts,
    );
    void syncSheetArtifacts() {
      final liveOwner = resolveOwnerWindow();
      final next = liveOwner?.linkedArtifacts ?? const <WindowLinkedArtifact>[];
      if (!listEquals(sheetArtifacts.value, next)) {
        sheetArtifacts.value = next;
      }
    }

    _muxWindowsRevision.addListener(syncSheetArtifacts);

    Future<bool> mutateOwner(
      Future<bool> Function(
        SshSession activeSession,
        String muxSessionName,
        String targetWindowId,
        String? agentSessionId,
      )
      action,
      WindowLinkedArtifact artifact,
    ) async {
      if (muxService == null || !mounted) return false;
      final liveSession = _activeSession();
      final liveSessionName =
          _tmuxSessionName ?? liveSession?.remoteMuxSessionName;
      if (liveSession == null ||
          liveSessionName == null ||
          liveSessionName.isEmpty) {
        return false;
      }
      final liveOwner = resolveOwnerWindow();
      final targetWindowId = liveOwner?.id?.trim();
      if (targetWindowId == null || targetWindowId.isEmpty) {
        return false;
      }
      final expectedSessionId = ownerNativeKey?.acpSessionId.trim() ?? '';
      final agentSessionId =
          artifact.sessionId ??
          liveOwner?.nativeAcpSessionId?.trim() ??
          ownerAcpSessionId ??
          (expectedSessionId.isEmpty ? null : expectedSessionId);
      return action(
        liveSession,
        liveSessionName,
        targetWindowId,
        agentSessionId,
      );
    }

    try {
      await showLinkedArtifactsSheet(
        context: context,
        artifacts: sheetArtifacts.value,
        artifactsListenable: sheetArtifacts,
        onOpenFile: _openLinkedArtifactFile,
        onRemove: muxService != null
            ? (artifact) => mutateOwner(
                (
                  activeSession,
                  muxSessionName,
                  targetWindowId,
                  agentSessionId,
                ) => muxService.removeWindowArtifact(
                  activeSession,
                  muxSessionName,
                  windowId: targetWindowId,
                  artifact: artifact,
                  agentSessionId: agentSessionId,
                ),
                artifact,
              )
            : null,
        onRestore: muxService != null
            ? (artifact) => mutateOwner(
                (
                  activeSession,
                  muxSessionName,
                  targetWindowId,
                  agentSessionId,
                ) => muxService.reportWindowArtifact(
                  activeSession,
                  muxSessionName,
                  windowId: targetWindowId,
                  artifact: artifact,
                  agentSessionId: agentSessionId,
                ),
                artifact,
              )
            : null,
      );
    } finally {
      _muxWindowsRevision.removeListener(syncSheetArtifacts);
      sheetArtifacts.dispose();
    }
  }

  Future<void> _openLinkedArtifactFile(WindowLinkedArtifact artifact) async {
    final path = artifact.path?.trim();
    final connectionId = _connectionId;
    if (path == null || path.isEmpty || connectionId == null || !mounted) {
      return;
    }
    await _runExclusiveTerminalAction(
      _TerminalExclusiveAction.sftpBrowser,
      () async {
        final cwd = _currentTerminalPaneWorkingDirectory;
        final shouldRestoreKeyboard = _temporarilyDismissTerminalKeyboard();
        try {
          _pathVerifier.disposeTerminalPathVerificationSftp();
          final error = await context.pushNamed<String>(
            Routes.sftp,
            pathParameters: {'hostId': widget.hostId.toString()},
            queryParameters: _buildSftpBrowserQueryParameters(
              connectionId: connectionId,
              initialPath: path,
              workingDirectory: cwd,
              literalPath: true,
            ),
          );
          if (error != null && mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(error)));
          }
        } finally {
          _restoreTemporarilyDismissedTerminalKeyboard(shouldRestoreKeyboard);
          _resetTerminalScrollAfterSftpBrowserClosed(
            focusAlreadyRestored: shouldRestoreKeyboard,
          );
        }
      },
    );
  }

  /// Publishes this screen's foreground mux window for notification routing.
  ///
  /// Terminal (OSC) notifications arrive on the attached foreground stream,
  /// so the window active when the window list refreshes is the window a
  /// newly shown notification belongs to. Stamping that snapshot onto the
  /// payload lets a tap return to the emitting window instead of whichever
  /// window happens to be active later. A missing active window clears the
  /// snapshot and taps fall back to session-level navigation.
  ///
  /// The window's navigator title and secondary title ride along, in memory
  /// only, so the notification text can name the window the tap opens.
  void _publishActiveMuxWindowSnapshot(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    final active = activeTmuxWindow(windows);
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionMuxWindowFocus(
          session.connectionId,
          sessionName: _tmuxSessionName,
          windowIndex: active?.index,
          windowId: active?.id,
          windowTitle: active?.displayTitle,
          windowSubtitle: active?.secondaryTitle,
        );
    _reportPushFocus();
  }

  // Initial target activation and the bar can each see the restored
  // workspace first. Reconcile it before either starts an attach.
  void _adoptRestoredNativeWindows(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    final current = <AcpSessionKey>{};
    for (final window in windows) {
      final id = window.nativeAcpSessionId;
      if (!window.isNativeAcp ||
          id == null ||
          window.nativeAcpPreviousBridgeIds.isEmpty) {
        continue;
      }
      final key = AcpSessionKey.of(
        hostId: session.hostId,
        providerId: window.nativeAcpProviderId!,
        bridgeId: window.nativeAcpBridgeId!,
        acpSessionId: id,
      );
      current.add(key);
      if (_restoredNativeWindows.contains(key)) continue;
      ref
          .read(acpSessionManagerProvider)
          .adoptRestoredBridge(
            key,
            previousBridgeIds: window.nativeAcpPreviousBridgeIds,
          );
    }
    _restoredNativeWindows = current;
  }

  // The window a plain connection opens: what this device showed last while it
  // is still open, otherwise the server's active window. Devices share the
  // terminal, so a remembered terminal follows its current window and is only
  // looked up when a chat's placeholder is active instead.
  ({TmuxWindow window, String? sessionId, bool lastViewed})? _defaultWindowIn(
    _DefaultMuxWindow choice,
    List<TmuxWindow> windows,
  ) {
    final active = activeTmuxWindow(windows);
    final last = choice.lastViewed[_tmuxSessionName];
    final window = switch (last) {
      null => null,
      LastViewedTerminal() when active?.isNativeAcp != true => null,
      _ => last.findIn(windows),
    };
    if (window != null &&
        !(last is LastViewedChat &&
            _userDetachedFrom(window, last.acpSessionId))) {
      return (
        window: window,
        // Another device can have moved the bridge to a different fork.
        sessionId: last is LastViewedChat ? last.acpSessionId : null,
        lastViewed: true,
      );
    }
    if (active == null) return null;
    return (
      window: active,
      sessionId: active.nativeAcpSessionId,
      lastViewed: false,
    );
  }

  // A restart gives the chat a new bridge, and its state moves there with it.
  bool _userDetachedFrom(TmuxWindow window, String sessionId) {
    final tracked = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(
          AcpSessionKey.of(
            hostId: widget.hostId,
            providerId: window.nativeAcpProviderId!,
            bridgeId: window.nativeAcpBridgeId!,
            acpSessionId: sessionId,
          ).value,
        );
    return tracked?.status == AcpConnectionStatus.detached &&
        tracked?.detachReason == AcpDetachReason.user;
  }

  // A plain connection has no local choice yet. Resolve it once, before
  // revealing the terminal or starting background preloads. Later snapshots
  // must not steal focus or retry a failed open. Closing the last real
  // terminal also leaves this device needing a view.
  void _openDefaultNativeWindow(SshSession session, List<TmuxWindow> windows) {
    final choice = _defaultMuxWindow;
    if (choice == null ||
        choice.navigationGeneration != _nativeAcpNavigationGeneration ||
        session.hasExplicitTerminalSelection ||
        _activeNativeAcpSessionKey != null ||
        _hasPendingNativeAcpNavigation ||
        _pendingNativeAcpCloseRecovery != null ||
        _pendingPresetAgentWindow != null) {
      return;
    }
    final target = _defaultWindowIn(choice, windows);
    if (target == null) return;
    final window = target.window;
    if (!window.isNativeAcp && window.isActive) {
      choice.pending = false;
      return;
    }
    final lastTerminalClosed =
        _terminalMuxWindows.any((window) => !window.isNativeAcp) &&
        windows.every((window) => window.isNativeAcp);
    if (!choice.pending && !lastTerminalClosed) return;
    if (!_canOpenDefaultWindow) {
      choice.pending = true;
      return;
    }
    choice.pending = false;
    if (!window.isNativeAcp) {
      _pendingInitialTmuxWindowTarget = _InitialTmuxWindowTarget(
        sessionName: _tmuxSessionName,
        windowIndex: window.index,
        windowId: window.id,
        requiresVisibleSession: false,
      );
      unawaited(
        _activateInitialTmuxWindowIfNeeded(session, _tmuxSessionName!, windows),
      );
      return;
    }
    final sessionId = target.sessionId;
    if (sessionId != null && window.nativeAcpPreviousBridgeIds.isNotEmpty) {
      final key = AcpSessionKey.of(
        hostId: session.hostId,
        providerId: window.nativeAcpProviderId!,
        bridgeId: window.nativeAcpBridgeId!,
        acpSessionId: sessionId,
      );
      final manager = ref.read(acpSessionManagerProvider);
      if (manager.pendingBridgeAdoption(key) case final adoption?) {
        choice.pending = true;
        unawaited(
          adoption.then((_) {
            if (mounted && identical(choice, _defaultMuxWindow)) {
              _resumeDefaultNativeWindow();
            }
          }),
        );
        return;
      }
      final tracked = manager.state.byKeyValue(key.value);
      if (tracked?.status == AcpConnectionStatus.detached &&
          tracked?.detachReason != AcpDetachReason.connectionLost) {
        if (target.lastViewed &&
            _settleForActiveWindow(session, window, sessionId)) {
          _openDefaultNativeWindow(session, windows);
        }
        return;
      }
    }
    unawaited(
      _openNativeWindowFromSnapshot(
        session,
        window,
        requestedSessionId: sessionId?.isEmpty == true ? null : sessionId,
        defaultWindow: choice,
      ).whenComplete(() {
        if (!mounted || !identical(choice, _defaultMuxWindow)) return;
        if (!choice.pending) {
          _defaultMuxWindow = null;
          if (target.lastViewed &&
              _settleForActiveWindow(session, window, sessionId)) {
            _resumeDefaultNativeWindow();
          }
        } else if (!identical(windows, _terminalMuxWindows)) {
          // A newer snapshot may have supplied the ID during lookup.
          _resumeDefaultNativeWindow();
        }
      }),
    );
  }

  // The chat shown last, [sessionId] in [window], did not open. Unless the
  // user has moved on, settle for the window a first connection would open.
  // Returns false when that is the same chat, or no longer wanted.
  bool _settleForActiveWindow(
    SshSession session,
    TmuxWindow window,
    String? sessionId,
  ) {
    if ((window.isActive && window.nativeAcpSessionId == sessionId) ||
        _activeNativeAcpSessionKey != null ||
        _hasPendingNativeAcpNavigation ||
        session.hasExplicitTerminalSelection) {
      return false;
    }
    _standInNavigationGeneration = _nativeAcpNavigationGeneration;
    _defaultMuxWindow = _DefaultMuxWindow(_nativeAcpNavigationGeneration);
    return true;
  }

  bool get _canOpenDefaultWindow =>
      _terminalVisibility.lifecycleState == AppLifecycleState.resumed &&
      _terminalVisibility.onstage &&
      (ModalRoute.isCurrentOf(context) ?? false) &&
      ref.read(authStateProvider) != AuthState.locked;

  void _resumeDefaultNativeWindow() {
    if (!mounted ||
        _defaultMuxWindow?.pending != true ||
        !_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        _connectionLostWhileBackgrounded) {
      return;
    }
    final session = _activeSession();
    if (session != null) _openDefaultNativeWindow(session, _terminalMuxWindows);
  }

  // A window list can resolve an explicit link or reconnect target.
  void _openPendingNativeAcpTarget(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    // Wait for ownership and the final identity check before auto-opening
    // any window from a newly attached workspace.
    if (_continuationTarget != null) return;
    final target = _pendingInitialNativeAcpSessionKey;
    bool sameProvider(TmuxWindow candidate) =>
        candidate.nativeAcpProviderId == target?.providerId;
    final window = target == null
        ? _matchPendingInitialMuxWindow(windows, sessionName: _tmuxSessionName)
        : windows
                  .where(
                    (candidate) =>
                        candidate.nativeAcpBridgeId == target.bridgeId &&
                        sameProvider(candidate),
                  )
                  .firstOrNull ??
              // The chat was restarted after the notification was sent.
              windows
                  .where(
                    (candidate) =>
                        candidate.nativeAcpPreviousBridgeIds.contains(
                          target.bridgeId,
                        ) &&
                        sameProvider(candidate),
                  )
                  .firstOrNull;
    if (window == null || !window.isNativeAcp) return;
    // A restarted window can contain a different conversation. Opening a
    // share only authorizes the selected chat, so use its recent entry.
    if (_pendingShareReconnect != null &&
        window.nativeAcpBridgeId != target?.bridgeId) {
      return;
    }
    // A notification follows a restarted window. A reconnect must never
    // substitute its primary conversation for the fork this device showed.
    if (target != null &&
        target.bridgeId != window.nativeAcpBridgeId &&
        target.acpSessionId.isNotEmpty &&
        !_pendingNativeTargetFromNotification &&
        target.acpSessionId != window.nativeAcpSessionId) {
      _defaultMuxWindow = null;
      return;
    }
    final requestedSessionId =
        window.nativeAcpBridgeId == target?.bridgeId ||
            (target != null && !_pendingNativeTargetFromNotification)
        ? target?.acpSessionId
        : null;
    final requestedSessionRef =
        window.nativeAcpBridgeId == _pendingInitialNativeAcpBridgeId
        ? _pendingInitialNativeAcpSessionRef
        : null;
    _pendingInitialNativeAcpSessionKey = null;
    _clearPendingInitialMuxWindowTargets();
    final share = _pendingShareReconnect;
    _pendingShareReconnect = null;
    if (share?.isCurrent() == false) return;
    unawaited(
      _openNativeWindowFromSnapshot(
        session,
        window,
        share: share,
        requestedSessionId: requestedSessionId?.isNotEmpty == true
            ? requestedSessionId
            : null,
        requestedSessionRef: requestedSessionRef,
      ),
    );
  }

  Future<void> _openNativeWindowFromSnapshot(
    SshSession session,
    TmuxWindow window, {
    ShareReconnect? share,
    String? requestedSessionId,
    String? requestedSessionRef,
    bool showLiveChatImmediately = false,
    _DefaultMuxWindow? defaultWindow,
  }) async {
    final saved = window.nativeAcpPreviousBridgeIds.isNotEmpty
        ? window.nativeAcpSessionId
        : null;
    final matchesReference =
        requestedSessionRef == null ||
        pushNativeChat(window.nativeAcpBridgeId, saved)?.sessionRef ==
            requestedSessionRef;
    try {
      await _openServerOwnedNativeAcpWindow(
        session,
        windowIndex: window.index,
        windowId: window.id,
        share: share,
        bridgeId: window.nativeAcpBridgeId!,
        providerId: window.nativeAcpProviderId!,
        workingDirectory: window.currentPath,
        requestedSessionId:
            requestedSessionId ?? (matchesReference ? saved : null),
        requestedSessionRef: requestedSessionRef,
        showLiveChatImmediately: showLiveChatImmediately,
        defaultWindow: defaultWindow,
        navigationGeneration: defaultWindow?.navigationGeneration,
      );
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
      if (mounted && identical(session, _activeSession())) {
        _showTmuxActionFailure(error, TmuxSwitchWindowAction(window.index));
      }
    }
  }

  // Also cover restored chats, launches that reuse an existing bridge,
  // and alerts that arrive after a chat has opened.
  void _acknowledgeVisibleNativeAlerts(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    final key = _activeNativeAcpSessionKey;
    final name = _tmuxSessionName;
    if (key == null ||
        name == null ||
        _nativeAcpLaunchState != null ||
        _wasBackgrounded ||
        !(ModalRoute.of(context)?.isCurrent ?? false) ||
        !windows.any(
          (w) =>
              w.nativeAcpBridgeId == key.bridgeId &&
              (w.hasAlert || w.pendingNotifications.isNotEmpty),
        ) ||
        ref.read(authStateProvider) == AuthState.locked) {
      return;
    }
    unawaited(_monkeyMuxService.viewAcpWindow(session, name, key.bridgeId));
  }

  /// Attaches this connection's other native windows in the background, after
  /// the current one, so each shows its conversation as soon as it is
  /// selected.
  ///
  /// Only Pro keeps more than one native chat live, and nothing attaches
  /// while the app is locked or in the background.
  void _preloadNativeAcpMuxWindows(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    (_nativeAcpWindowPreloader ??= NativeAcpWindowPreloader(
      manager: ref.read(acpSessionManagerProvider),
      canPreload: _canPreloadNativeAcpWindows,
      autoApprovePermissions: () => _startClisInYoloMode,
      foregroundOpen: () => _openingNativeAcpWindow,
      foregroundBridgeId: () => _openingNativeAcpBridgeId,
      concurrentAttaches: (connectionId) {
        final session = _activeSession();
        return session != null &&
                session.connectionId == connectionId &&
                _monkeyMuxService.relaysAcpStreams(session)
            ? nativeAcpConcurrentAttaches
            : 1;
      },
    )).update(
      hostId: session.hostId,
      connectionId: session.connectionId,
      windows: windows,
      fallbackWorkingDirectory:
          _workingDirectoryPath ?? _projectDirectory ?? '~',
    );
  }

  bool _canPreloadNativeAcpWindows(int connectionId) {
    if (!mounted ||
        _connectionId != connectionId ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return false;
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return false;
    }
    if (ref.read(authStateProvider) == AuthState.locked) return false;
    final monetization =
        ref.read(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    return monetization.allowsFeature(
      MonetizationFeature.concurrentAcpSessions,
    );
  }

  void _handleTmuxBarExpandedChanged(
    bool expanded, {
    required bool userInitiated,
  }) {
    if (!mounted) {
      return;
    }
    final isSidebar = _tmuxBarKey.currentState?.isSidebar ?? _isTmuxBarSidebar;
    if (!expanded) {
      _handleTmuxBarCollapsedForKeyboard();
    }
    if (userInitiated && isSidebar && !_tmuxNavigatorPinned) {
      _stickySidebarExpanded = expanded;
      unawaited(
        ref
            .read(muxSidebarExpandedNotifierProvider.notifier)
            .setExpanded(expanded: expanded),
      );
    }
    final currentExpanded = isSidebar
        ? _isTmuxSidebarExpanded
        : _isTmuxOverlayExpanded;
    if (currentExpanded == expanded &&
        _tmuxSidebarDragOffset.value == 0 &&
        (expanded || !_isTmuxBarArranging)) {
      return;
    }
    _tmuxSidebarDragOffset.value = 0;
    if (currentExpanded != expanded || (!expanded && _isTmuxBarArranging)) {
      setState(() {
        if (isSidebar) {
          _isTmuxSidebarExpanded = expanded;
        } else {
          _isTmuxOverlayExpanded = expanded;
        }
        if (!expanded) {
          _isTmuxBarArranging = false;
        }
      });
    }
  }

  void _handleTmuxSidebarDragOffsetChanged(double dragOffset) {
    if (!mounted || _tmuxSidebarDragOffset.value == dragOffset) {
      return;
    }
    _tmuxSidebarDragOffset.value = dragOffset;
  }

  void _handleTmuxBarArrangingChanged(bool arranging) {
    if (!mounted || _isTmuxBarArranging == arranging) {
      return;
    }
    setState(() {
      _isTmuxBarArranging = arranging;
    });
  }

  bool _exitTmuxBarArrangeIfArranging() {
    final exited = _tmuxBarKey.currentState?.exitArrangeIfArranging() ?? false;
    if (!exited && !_isTmuxBarArranging) {
      return false;
    }
    if (_isTmuxBarArranging && mounted) {
      setState(() {
        _isTmuxBarArranging = false;
      });
    }
    return true;
  }

  /// Whether the mux navigator is docked beside or below the viewport (a wide
  /// sidebar or a fold-pinned page) instead of an overlay covering it.
  bool get _isTmuxBarDocked =>
      _tmuxNavigatorPinned ||
      (_tmuxBarKey.currentState?.isSidebar ?? _isTmuxBarSidebar);

  /// Collapses the tmux bar only when it overlays the viewport on a narrow
  /// layout. Docked sidebars and fold-pinned navigators stay open across
  /// window actions so the user can keep working side by side.
  bool _collapseTmuxOverlayIfExpanded() {
    if (_isTmuxBarDocked) {
      return false;
    }
    return _collapseTmuxBarIfExpanded();
  }

  bool _collapseTmuxBarIfExpanded() {
    if (!_isTmuxBarExpanded || _tmuxNavigatorPinned) {
      return false;
    }
    final collapsed = _tmuxBarKey.currentState?.collapseIfExpanded() ?? false;
    if (!collapsed && mounted) {
      _tmuxSidebarDragOffset.value = 0;
      setState(() {
        if (_isTmuxBarSidebar) {
          _isTmuxSidebarExpanded = false;
        } else {
          _isTmuxOverlayExpanded = false;
        }
        _isTmuxBarArranging = false;
      });
    }
    return true;
  }

  /// Handles an action from the draggable tmux panel.
  Future<void> _handleTmuxAction(TmuxNavigatorAction action) async {
    final connectionId = _connectionId;
    if (connectionId == null) return;
    final session = _sessionsNotifier?.getSession(connectionId);
    if (session == null) return;

    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'navigator_action',
      fields: {
        'connectionId': connectionId,
        'action': diagnosticTmuxNavigatorActionKind(action),
      },
    );
    final returnsFocusInSidebar = switch (action) {
      TmuxSwitchWindowAction() ||
      TmuxNewWindowAction() ||
      TmuxNewAcpSessionAction() ||
      TmuxOpenAcpSessionAction() ||
      TmuxOpenAcpWindowAction() ||
      TmuxResumeAcpSessionAction() ||
      TmuxResumeSessionAction() ||
      TmuxPromoteWindowToAcpAction() ||
      TmuxDemoteAcpWindowToTerminalAction() => true,
      TmuxCloseWindowAction() ||
      TmuxCloseAcpSessionAction() ||
      TmuxUpgradeAction() => false,
    };
    try {
      await _performTmuxNavigatorAction(session, action);
    } finally {
      if (returnsFocusInSidebar &&
          mounted &&
          _isTmuxBarDocked &&
          _isFocusWithinTmuxBar()) {
        _restoreKeyboardInputFocusIfLost();
      }
    }
  }

  Future<void> _recoverTmuxWindowPanel(
    SshSession session,
    String sessionName,
  ) async {
    if (!mounted ||
        _connectionId != session.connectionId ||
        _tmuxSessionName != sessionName) {
      return;
    }

    final recovered = await _detectTmux(
      session,
      preserveExistingTmuxState: true,
    );
    if (!mounted ||
        _connectionId != session.connectionId ||
        !_isTmuxActive ||
        _tmuxSessionName != sessionName) {
      return;
    }
    if (!recovered) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'bar_recovery_deferred',
        fields: {'connectionId': session.connectionId},
      );
      return;
    }

    setState(() => _tmuxBarRecoveryGeneration += 1);
  }

  /// Opens the tmux window navigator bottom sheet and handles the
  /// selected action.
  Future<void> _openTmuxNavigator() async {
    ({SshSession session, TmuxNavigatorAction action})? chosen;
    await _runExclusiveTerminalAction(
      _TerminalExclusiveAction.tmuxNavigator,
      () async {
        final connectionId = _connectionId;
        if (connectionId == null || _tmuxSessionName == null) return;

        final session = _sessionsNotifier?.getSession(connectionId);
        if (session == null) return;

        final monetizationState =
            ref.read(monetizationStateProvider).asData?.value ??
            ref.read(monetizationServiceProvider).currentState;
        final isProUser = monetizationState.allowsFeature(
          MonetizationFeature.agentLaunchPresets,
        );
        final agentWindowModePreference = await ref
            .read(agentWindowModePreferenceNotifierProvider.notifier)
            .initializedValue();
        if (!mounted) return;
        final currentWindowCount = _currentTmuxWindowsSnapshot?.length ?? 0;
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logMuxNavigatorOpened(
                backend: _telemetryMuxBackendName(_activeMuxBackend),
                windowCount: currentWindowCount,
              ),
        );

        final action = await showTmuxNavigator(
          context: context,
          session: session,
          tmuxSessionName: _tmuxSessionName!,
          remoteMuxBackend: _activeMuxBackend,
          remoteMultiplexerService: _activeRemoteMultiplexerService,
          tmuxExtraFlags: _activeTmuxExtraFlags,
          isProUser: isProUser,
          startClisInYoloMode: _startClisInYoloMode,
          agentWindowModePreference: agentWindowModePreference,
          scopeWorkingDirectory: resolveTmuxAiSessionScopeWorkingDirectory(
            activeNativeWorkingDirectory: _activeNativeAcpWorkingDirectoryPath,
            liveTerminalWorkingDirectory: _liveWorkingDirectoryPath,
            tmuxWorkingDirectory: _tmuxWorkingDirectory,
            sessionWorkingDirectory: session.workingDirectory,
          ),
          activeNativeAcpSessionKey: _activeNativeAcpSessionKey,
          openingNativeChat: _openingNativeChat,
          initialWindows: _currentTmuxWindowsSnapshot?.toList(growable: false),
        );

        if (action != null) chosen = (session: session, action: action);
      },
    );
    // Outside the exclusive action: a chat opened from here can load for a
    // while, and the navigator is the way to another window meanwhile.
    if (chosen case (:final session, :final action) when mounted) {
      await _performTmuxNavigatorAction(session, action);
    }
  }

  Future<void> _performTmuxNavigatorAction(
    SshSession session,
    TmuxNavigatorAction action,
  ) async {
    int? pendingNavigationGeneration;
    try {
      switch (action) {
        case TmuxUpgradeAction(
          :final feature,
          :final blockedAction,
          :final blockedOutcome,
        ):
          await context.push<void>(
            Uri(
              path: Routes.upgrade,
              queryParameters: <String, String>{
                'feature': feature.name,
                'action': blockedAction,
                'outcome': blockedOutcome,
              },
            ).toString(),
          );
        case TmuxSwitchWindowAction(:final windowIndex, :final windowId):
          final navigationGeneration = _beginNativeAcpNavigation(session);
          pendingNavigationGeneration = navigationGeneration;
          await _switchTmuxWindow(session, windowIndex, windowId: windowId);
          if (!mounted ||
              navigationGeneration != _nativeAcpNavigationGeneration) {
            return;
          }
          _selectTerminalViewport();
          unawaited(
            ref
                .read(telemetryServiceProvider)
                .logMuxWindowSwitched(
                  backend: _telemetryMuxBackendName(_activeMuxBackend),
                ),
          );
        case TmuxNewWindowAction(
          :final command,
          :final windowName,
          :final agentTool,
        ):
          final navigationGeneration = _beginNativeAcpNavigation(session);
          pendingNavigationGeneration = navigationGeneration;
          var launchCommand = command;
          var launchWindowName = windowName;
          String? launchProfileArgument;
          if (agentTool?.supportsLaunchProfiles ?? false) {
            final provider = acpBuiltinProviderForTool(agentTool!);
            if (provider != null) {
              final profile = await selectAcpLaunchProfile(
                monkeyMux: _monkeyMuxService,
                context: context,
                session: session,
                provider: provider,
                stillWanted: () =>
                    navigationGeneration == _nativeAcpNavigationGeneration,
              );
              if (!mounted ||
                  profile == null ||
                  navigationGeneration != _nativeAcpNavigationGeneration) {
                return;
              }
              launchProfileArgument = profile.argument;
              if (profile.showInTitle) {
                launchWindowName = '${agentTool.label} · ${profile.label}';
              }
            }
          }
          if (agentTool != null) {
            final executable = await _resolveAgentExecutableForLaunch(
              session,
              agentTool,
            );
            if (!mounted ||
                navigationGeneration != _nativeAcpNavigationGeneration) {
              return;
            }
            if (executable != null || launchProfileArgument != null) {
              launchCommand = buildAgentToolCommand(
                agentTool,
                startInYoloMode: _startClisInYoloMode,
                launchProfile: launchProfileArgument,
                windows: session.remoteIsWindows,
                executable: executable,
              );
            }
          }
          await _createTmuxWindow(
            session,
            command: launchCommand,
            name: launchWindowName,
            agentTool: agentTool,
          );
          if (!mounted ||
              navigationGeneration != _nativeAcpNavigationGeneration) {
            return;
          }
          _selectTerminalViewport();
          unawaited(
            ref
                .read(telemetryServiceProvider)
                .logMuxWindowCreated(
                  backend: _telemetryMuxBackendName(_activeMuxBackend),
                  hasCommand: launchCommand?.trim().isNotEmpty ?? false,
                ),
          );
        case TmuxNewAcpSessionAction(:final providerId):
          await _startNativeAcpSession(
            session,
            providerId: providerId,
            workingDirectory: resolveNativeAcpNewWindowWorkingDirectory(
              connectionWorkingDirectory: _connectionOpenedWorkingDirectory,
              launchWorkingDirectory: _tmuxLaunchWorkingDirectory,
              hostWorkingDirectory: _projectDirectory,
            ),
          );
        case TmuxOpenAcpSessionAction(:final key):
          _openNativeAcpSession(key);
        case TmuxOpenAcpWindowAction(
          :final windowIndex,
          :final windowId,
          :final bridgeId,
          :final providerId,
          :final workingDirectory,
          :final requestedSessionId,
        ):
          await _openServerOwnedNativeAcpWindow(
            session,
            windowIndex: windowIndex,
            windowId: windowId,
            bridgeId: bridgeId,
            providerId: providerId,
            workingDirectory: workingDirectory,
            requestedSessionId: requestedSessionId,
          );
        case TmuxCloseAcpSessionAction(:final key):
          final manager = ref.read(acpSessionManagerProvider);
          final resolvedKey = manager.resolveCurrentKey(key);
          final closeNavigationGeneration = _nativeAcpNavigationGeneration;
          final closeRecovery = _beginNativeAcpCloseRecovery(
            session,
            resolvedKey,
            bridgeWide: false,
          );
          try {
            await manager.stopSession(key);
          } on Object {
            _cancelNativeAcpCloseRecovery(closeRecovery);
            rethrow;
          }
          final closedSessionKey = closeRecovery?.closedKey ?? resolvedKey;
          _nativeAcpScrollStates.remove(closedSessionKey.value);
          if (closeRecovery != null) {
            closeRecovery.closeConfirmed = true;
            await _restoreViewportAfterNativeAcpClose(
              session,
              closeRecovery.closedKey,
              navigationGeneration: closeNavigationGeneration,
            );
          }
        case TmuxResumeAcpSessionAction(
          :final providerId,
          :final acpSessionId,
          :final workingDirectory,
          :final additionalDirectories,
          :final unarchiveFirst,
        ):
          await _startNativeAcpSession(
            session,
            providerId: providerId,
            workingDirectory: workingDirectory,
            resumeSessionId: acpSessionId,
            additionalDirectories: additionalDirectories,
            unarchiveFirst: unarchiveFirst,
          );
        case TmuxResumeSessionAction(
          :final resumeCommand,
          :final workingDirectory,
          :final agentTool,
        ):
          final navigationGeneration = _beginNativeAcpNavigation(session);
          pendingNavigationGeneration = navigationGeneration;
          await _createTmuxWindow(
            session,
            command: resumeCommand,
            workingDirectory: workingDirectory,
            agentTool: agentTool,
          );
          if (!mounted ||
              navigationGeneration != _nativeAcpNavigationGeneration) {
            return;
          }
          _selectTerminalViewport();
          final tool =
              agentTool ?? agentLaunchToolForCommandText(resumeCommand);
          unawaited(
            ref
                .read(telemetryServiceProvider)
                .logSessionHistorySelected(tool: tool?.name ?? 'unknown'),
          );
          unawaited(
            ref
                .read(telemetryServiceProvider)
                .logAgentLaunchUsed(
                  tool: tool?.name ?? 'unknown',
                  usedSessionHistory: true,
                  usesMux: true,
                ),
          );
        case TmuxCloseWindowAction(:final windowIndex, :final windowId):
          final closingWindow = _resolveTmuxWindowByTarget(
            windowIndex,
            windowId: windowId,
          );
          var removalOffered = false;
          Future<void> offerBeforeSessionEnds() {
            removalOffered = true;
            return _offerClosedWindowWorktreeRemoval(
              session,
              closingWindow,
              sessionEnding: true,
            );
          }

          if (!(closingWindow?.isNativeAcp ?? false)) {
            await _closeTmuxWindow(
              session,
              windowIndex,
              windowId: windowId,
              beforeSessionEnds: offerBeforeSessionEnds,
            );
            if (!removalOffered) {
              unawaited(
                _offerClosedWindowWorktreeRemoval(session, closingWindow),
              );
            }
            break;
          }

          final bridgeId = closingWindow!.nativeAcpBridgeId!;
          final manager = ref.read(acpSessionManagerProvider);
          final closingKeys = manager.state.sessions
              .where(
                (nativeSession) =>
                    nativeSession.key.hostId == session.hostId &&
                    nativeSession.key.bridgeId == bridgeId,
              )
              .map((nativeSession) => nativeSession.key)
              .toList(growable: false);
          // A setup or history load the close ends, however it was
          // started, ended on purpose.
          final keepOpen = manager.closingMuxWindow(
            hostId: session.hostId,
            bridgeId: bridgeId,
          );
          final closedActiveKey =
              _activeNativeAcpSessionKey?.bridgeId == bridgeId
              ? _activeNativeAcpSessionKey
              : null;
          final preCloseWindowListVersion =
              _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
                  _tmuxSessionName != null
              ? _monkeyMuxService
                        .confirmedWindowSnapshot(session, _tmuxSessionName!)
                        ?.version ??
                    0
              : null;
          final closeNavigationGeneration = _nativeAcpNavigationGeneration;
          final closeRecovery = closedActiveKey == null
              ? null
              : _beginNativeAcpCloseRecovery(
                  session,
                  closedActiveKey,
                  bridgeWide: true,
                  preCloseWindowListVersion: preCloseWindowListVersion,
                );

          // The mux close owns remote bridge termination. Keep every local
          // controller and concurrency lease until that close is confirmed so
          // a transport/control failure leaves a retryable, still-accounted
          // native window instead of an untracked provider.
          try {
            await _closeTmuxWindow(
              session,
              windowIndex,
              windowId: windowId,
              beforeSessionEnds: offerBeforeSessionEnds,
            );
          } on Object {
            // The window is still open: if its setup fails now, the user
            // didn't end it and should hear why.
            keepOpen();
            _cancelNativeAcpCloseRecovery(closeRecovery);
            rethrow;
          }
          if (closeRecovery != null) closeRecovery.closeConfirmed = true;
          await manager.releaseSessionsForClosingMuxWindow(
            hostId: session.hostId,
            bridgeId: bridgeId,
          );
          for (final key in closingKeys) {
            _nativeAcpScrollStates.remove(key.value);
          }
          if (closeRecovery != null) {
            await _restoreViewportAfterNativeAcpClose(
              session,
              closeRecovery.closedKey,
              navigationGeneration: closeNavigationGeneration,
            );
          }
          if (!removalOffered) {
            unawaited(
              _offerClosedWindowWorktreeRemoval(session, closingWindow),
            );
          }
        case TmuxPromoteWindowToAcpAction(:final window):
          await _promoteTerminalWindowToNativeChat(session, window);
        case TmuxDemoteAcpWindowToTerminalAction(
          :final window,
          session: final nativeSession,
        ):
          await _demoteNativeAcpWindowToTerminal(
            session,
            window,
            nativeSession: nativeSession,
          );
      }
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      DiagnosticsLogService.instance.warning(
        'tmux.ui',
        'navigator_action_failed',
        fields: {
          'connectionId': session.connectionId,
          'action': diagnosticTmuxNavigatorActionKind(action),
          'errorType': error.runtimeType,
        },
      );
      _showTmuxActionFailure(error, action);
      if (action is TmuxCloseWindowAction) {
        rethrow;
      }
    } finally {
      if (pendingNavigationGeneration case final generation?) {
        _nativeAcpPendingNavigationGenerations.remove(generation);
      }
      await _retryPendingNativeAcpCloseRecovery();
    }
  }

  /// Starts a move to another window.
  ///
  /// A native chat that is still opening can no longer take the screen, so
  /// its starting view stops covering it now rather than when its agent
  /// answers. The agent itself keeps loading.
  int _beginNativeAcpNavigation(SshSession session) {
    final generation = ++_nativeAcpNavigationGeneration;
    _nativeAcpPendingNavigationGenerations.add(generation);
    _cancelNativeAcpWindowOpen(abandon: true);
    final launch = _nativeAcpLaunchState;
    if (launch != null) _finishNativeAcpLaunch(session, launch.generation);
    return generation;
  }

  Future<
    ({AcpLaunchCommand? override, bool terminal, AcpLaunchProfile? profile})?
  >
  _resolveNativeAdapterLaunch(
    SshSession session,
    String providerId, {
    required bool Function() userIsHere,
  }) async {
    final provider = acpBuiltinProviders
        .where((candidate) => candidate.id == providerId)
        .firstOrNull;
    if (provider == null) {
      return (override: null, terminal: false, profile: null);
    }
    AcpLaunchProfile? selectedProfile;
    final launch = await resolveAcpRemoteProviderLaunch(
      context: context,
      session: session,
      monkeyMux: _monkeyMuxService,
      provider: provider,
      canUseTerminalCli: agentToolForBuiltinAcpProviderId(providerId) != null,
      requireAgentManagementAccess: () => requireMonetizationFeatureAccess(
        context: context,
        ref: ref,
        feature: MonetizationFeature.agentManagement,
      ),
      startInYoloMode: _startClisInYoloMode,
      onProfileSelected: (profile) => selectedProfile = profile,
      stillWanted: userIsHere,
    );
    if (launch == null) {
      // It needed an answer the user was no longer there to give.
      if (mounted && !userIsHere()) {
        _showNativeAcpLaunchLeft(
          provider.label,
          'Open it again to finish setting it up.',
        );
      }
      return null;
    }
    return (
      override: launch.override,
      terminal: launch.terminal,
      profile: selectedProfile,
    );
  }

  String? _acpProviderLabel(String providerId) {
    final appDefined = acpAppDefinedProviderLabel(providerId);
    if (appDefined != null) return appDefined;
    if (!ref.read(acpProvidersProvider.exists)) return null;
    return ref
        .read(acpProvidersProvider)
        .asData
        ?.value
        .where((candidate) => candidate.id == providerId)
        .firstOrNull
        ?.label;
  }

  String? _nativeProfileDisplayLabel(
    String providerId,
    AcpLaunchProfile? profile,
  ) => formatAcpProfileProviderLabel(_acpProviderLabel(providerId), profile);

  void _beginNativeAcpLaunch(SshSession session, _NativeAcpLaunchState launch) {
    session.setTerminalParsingPaused(paused: true);
    setState(() => _nativeAcpLaunchState = launch);
    _collapseTmuxOverlayIfExpanded();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _nativeAcpLaunchState?.generation != launch.generation) {
        return;
      }
      DiagnosticsLogService.instance.info(
        'acp.launch',
        'visual_ready',
        fields: {
          'connectionId': session.connectionId,
          'durationMs': DateTime.now()
              .difference(launch.startedAt)
              .inMilliseconds,
        },
      );
    });
  }

  void _updateNativeAcpLaunchPhase(
    int generation,
    _NativeAcpLaunchPhase phase,
  ) {
    for (final resume in _nativeAcpResumes.values) {
      if (resume.launch.generation == generation) {
        resume.launch = resume.launch.copyWith(phase: phase);
      }
    }
    if (!mounted || _nativeAcpLaunchState?.generation != generation) return;
    setState(() {
      _nativeAcpLaunchState = _nativeAcpLaunchState!.copyWith(phase: phase);
    });
  }

  /// Whether the user is still with the launch [generation], which began at
  /// [navigationGeneration]. Only then may it open its chat or put a prompt
  /// on screen.
  ///
  /// Until the chat has a window, they are if they went nowhere since, or
  /// came back to its starting view. Once it is [published], they are if they
  /// see it.
  bool _isOnNativeAcpLaunch(
    int? generation,
    int navigationGeneration, {
    AcpSessionKey? published,
  }) {
    if (!mounted) return false;
    final launch = _nativeAcpLaunchState;
    if (published != null) {
      return launch == null && _activeNativeAcpSessionKey == published;
    }
    if (navigationGeneration == _nativeAcpNavigationGeneration) return true;
    return launch != null &&
        launch.generation == generation &&
        launch.navigationGeneration == _nativeAcpNavigationGeneration;
  }

  /// Says why a chat the user has left never got a window.
  void _showNativeAcpLaunchLeft(String providerLabel, String reason) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$providerLabel did not open. $reason')),
    );
  }

  void _showNativeAcpLaunchBlocked(String providerLabel) =>
      _showNativeAcpLaunchLeft(
        providerLabel,
        'Free includes one connected native chat at a time.',
      );

  /// Goes back to [resume], a saved chat that is still being resumed.
  /// Returns whether there is something to go back to.
  bool _returnToNativeAcpResume(SshSession session, _NativeAcpResume resume) {
    final key = resume.publishedKey;
    if (key != null) {
      final tracked = ref
          .read(acpSessionManagerProvider)
          .state
          .byKeyValue(key.value);
      if (tracked == null) return false;
      _openNativeAcpSession(key);
      return true;
    }
    if (_nativeAcpLaunchState?.generation == resume.launch.generation) {
      return true;
    }
    _cancelNativeAcpWindowOpen(abandon: true);
    resume.launch = resume.launch.copyWith(
      navigationGeneration: ++_nativeAcpNavigationGeneration,
    );
    _beginNativeAcpLaunch(session, resume.launch);
    return true;
  }

  void _finishNativeAcpLaunch(SshSession session, int generation) {
    if (!mounted || _nativeAcpLaunchState?.generation != generation) return;
    final launch = _nativeAcpLaunchState!;
    final hasActiveNativeSession = _activeNativeAcpSessionKey != null;
    DiagnosticsLogService.instance.info(
      'acp.launch',
      'visual_finished',
      fields: {
        'connectionId': session.connectionId,
        'durationMs': DateTime.now()
            .difference(launch.startedAt)
            .inMilliseconds,
        'openedSession': false,
      },
    );
    setState(() => _nativeAcpLaunchState = null);
    unawaited(_retryPendingNativeAcpCloseRecovery());
    if (hasActiveNativeSession) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !identical(session, _activeSession()) ||
          _nativeAcpLaunchState != null ||
          _activeNativeAcpSessionKey != null) {
        return;
      }
      _resumeTerminalParsing(session);
      _probeAndForceMuxWindowRefresh();
    });
  }

  Future<void> _startNativeAcpSession(
    SshSession session, {
    String? providerId,
    String? workingDirectory,
    String? resumeSessionId,
    List<String> additionalDirectories = const <String>[],
    bool unarchiveFirst = false,
  }) async {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return _performNativeAcpSessionStart(
        session,
        providerId: providerId,
        workingDirectory: workingDirectory,
        resumeSessionId: resumeSessionId,
        additionalDirectories: additionalDirectories,
        unarchiveFirst: unarchiveFirst,
      );
    }
    if (providerId == null) {
      final navigationGeneration = _beginNativeAcpNavigation(session);
      try {
        await _performNativeAcpSessionStart(
          session,
          providerId: providerId,
          workingDirectory: workingDirectory,
          resumeSessionId: resumeSessionId,
          additionalDirectories: additionalDirectories,
          unarchiveFirst: unarchiveFirst,
        );
      } finally {
        _nativeAcpPendingNavigationGenerations.remove(navigationGeneration);
        await _retryPendingNativeAcpCloseRecovery();
      }
      return;
    }
    // A saved chat that is still being resumed must not be resumed twice.
    // Any other launch takes the screen from the one before it, which
    // finishes in the window bar.
    final resumeKey = resumeSessionId == null
        ? null
        : (
            connectionId: session.connectionId,
            providerId: providerId,
            sessionId: resumeSessionId,
          );
    final resuming = _nativeAcpResumes[resumeKey];
    if (resuming != null && _returnToNativeAcpResume(session, resuming)) {
      return;
    }
    final navigationGeneration = ++_nativeAcpNavigationGeneration;
    _cancelNativeAcpWindowOpen(abandon: true);
    final providerLabel = _acpProviderLabel(providerId);
    final generation = ++_nativeAcpLaunchGeneration;
    final launch = _NativeAcpLaunchState(
      generation: generation,
      navigationGeneration: navigationGeneration,
      providerId: providerId,
      providerLabel: providerLabel ?? 'Native agent',
      phase: _NativeAcpLaunchPhase.resolvingAdapter,
      resuming: resumeSessionId != null,
      startedAt: DateTime.now(),
    );
    _NativeAcpResume? resume;
    if (resumeKey != null) {
      _nativeAcpResumes[resumeKey] = resume = _NativeAcpResume(launch);
    }
    void forgetResume() {
      if (identical(_nativeAcpResumes[resumeKey], resume)) {
        _nativeAcpResumes.remove(resumeKey);
      }
    }

    _beginNativeAcpLaunch(session, launch);
    try {
      await _performNativeAcpSessionStart(
        session,
        providerId: providerId,
        workingDirectory: workingDirectory,
        resumeSessionId: resumeSessionId,
        additionalDirectories: additionalDirectories,
        unarchiveFirst: unarchiveFirst,
        launchGeneration: generation,
        onPublished: (key) => resume?.publishedKey = key,
        onSettled: forgetResume,
      );
    } finally {
      // One with a window is still loading its history.
      if (resume?.publishedKey == null) forgetResume();
      _finishNativeAcpLaunch(session, generation);
    }
  }

  Future<void> _performNativeAcpSessionStart(
    SshSession session, {
    String? providerId,
    String? workingDirectory,
    String? resumeSessionId,
    List<String> additionalDirectories = const <String>[],
    bool unarchiveFirst = false,
    int? launchGeneration,
    ValueChanged<AcpSessionKey>? onPublished,
    VoidCallback? onSettled,
  }) async {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Native agent sessions require MonkeyMux.'),
          ),
        );
      }
      return;
    }

    // The generic native-provider action still needs a picker. A tool chosen
    // from the MonkeyMux new-window menu already supplies its provider and
    // should launch immediately, exactly like a terminal mux window.
    if (providerId == null) {
      if (!mounted) return;
      final launch = await showAcpNewSessionSheet(
        context,
        initialHostId: session.hostId,
        connectionId: session.connectionId,
        initialWorkingDirectory: workingDirectory,
        lockHost: true,
      );
      if (!mounted || launch == null) return;
      _openNativeAcpSession(launch.key);
      final settle = _nativeAcpLaunchSettler();
      unawaited(launch.outcome.then((result) => settle(launch.key, result)));
      return;
    }

    // Leaving the starting view can run the launch in the background.
    // Switching the connection's workspace changes its destination.
    final origin = acpWindowOrigin(session);
    bool sameWorkspace() =>
        !session.isClosing && acpWindowOrigin(session) == origin;
    final navigationGeneration = _nativeAcpNavigationGeneration;
    AcpSessionKey? publishedKey;
    bool userIsHere() =>
        sameWorkspace() &&
        _isOnNativeAcpLaunch(
          launchGeneration,
          navigationGeneration,
          published: publishedKey,
        );
    final adapterLaunch = await _resolveNativeAdapterLaunch(
      session,
      providerId,
      userIsHere: userIsHere,
    );
    if (!mounted || adapterLaunch == null || !sameWorkspace()) return;
    if (launchGeneration != null) {
      _updateNativeAcpLaunchPhase(
        launchGeneration,
        _NativeAcpLaunchPhase.startingSession,
      );
    }
    if (adapterLaunch.terminal) {
      final tool = agentToolForBuiltinAcpProviderId(providerId);
      if (tool != null) {
        final executable = await _resolveAgentExecutableForLaunch(
          session,
          tool,
        );
        if (!mounted || !sameWorkspace()) return;
        final profile = adapterLaunch.profile;
        final windowName = profile != null && profile.showInTitle
            ? '${tool.label} · ${profile.label}'
            : tool.commandName;
        await _createTmuxWindow(
          session,
          command: buildAgentToolCommand(
            tool,
            startInYoloMode: _startClisInYoloMode,
            launchProfile: profile?.argument,
            windows: session.remoteIsWindows,
            executable: executable,
          ),
          workingDirectory: workingDirectory,
          name: windowName,
          agentTool: tool,
        );
      }
      return;
    }

    final manager = ref.read(acpSessionManagerProvider);
    final cwd = workingDirectory?.trim().isNotEmpty ?? false
        ? workingDirectory!.trim()
        : (_workingDirectoryPath ?? _projectDirectory ?? '~');

    // The chat replaces the starting view as soon as the bridge, and with it
    // the MonkeyMux window, exists. The agent then initializes behind a
    // usable composer while this launch finishes in the background, so the
    // navigator and the window bar stay free to switch windows.
    final handedOff = Completer<void>();
    void handOff(AcpSessionKey key) {
      publishedKey = key;
      onPublished?.call(key);
      _handOffNativeAcpLaunch(session, key, launchGeneration: launchGeneration);
      if (!handedOff.isCompleted) handedOff.complete();
    }

    final settle = _nativeAcpLaunchSettler();
    final hasProviderSignIn = acpTerminalAuthCommandFor(providerId) != null;
    final providerLabel =
        _nativeProfileDisplayLabel(providerId, adapterLaunch.profile) ??
        acpBuiltinProviderForId(providerId)?.label ??
        'this agent';
    var providerCommandRequested = false;

    Future<bool> confirmInstall(MonkeyMuxInstallRequest request) async =>
        userIsHere() && await confirmAcpMonkeyMuxInstall(context, request);

    Future<AcpSessionLaunchResult> launch({
      List<AcpSessionKey> replace = const <AcpSessionKey>[],
    }) {
      providerCommandRequested = false;
      final chooseAuth = acpAuthenticationChooser(
        context,
        offerProviderCommand: hasProviderSignIn,
        onProviderCommand: () => providerCommandRequested = true,
      );
      return resumeSessionId == null
          ? manager.startNewSession(
              hostId: session.hostId,
              connectionId: session.connectionId,
              providerId: providerId,
              cwd: cwd,
              confirmInstall: confirmInstall,
              chooseAuthentication: chooseAuth,
              launchCommandOverride: adapterLaunch.override,
              providerLabelOverride: _nativeProfileDisplayLabel(
                providerId,
                adapterLaunch.profile,
              ),
              autoApprovePermissions: _startClisInYoloMode,
              replace: replace,
              onSessionPublished: handOff,
            )
          : manager.resumeProviderSession(
              hostId: session.hostId,
              connectionId: session.connectionId,
              providerId: providerId,
              acpSessionId: resumeSessionId,
              cwd: cwd,
              confirmInstall: confirmInstall,
              chooseAuthentication: chooseAuth,
              launchCommandOverride: adapterLaunch.override,
              providerLabelOverride: _nativeProfileDisplayLabel(
                providerId,
                adapterLaunch.profile,
              ),
              autoApprovePermissions: _startClisInYoloMode,
              replace: replace,
              // Re-send the roots the agent reported via session/list; MCP
              // servers fall back to the configured defaults.
              workspace: additionalDirectories.isEmpty
                  ? null
                  : AcpSessionWorkspaceOptions(
                      additionalDirectories: additionalDirectories,
                    ),
              unarchiveFirst: unarchiveFirst,
              onSessionPublished: handOff,
            );
    }

    Future<void> finishLaunch() async {
      if (!sameWorkspace()) return;
      final result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        launch: (replace) => launch(replace: replace),
        isCurrent: userIsHere,
      );
      if (result == null) return;
      // Once its chat opened, the chat shows a failed setup and can start it
      // again; this only follows the session or points at its chat.
      if (publishedKey case final published?) {
        if (mounted && userIsHere() && result is AcpSessionLaunchFailed) {
          final terminalSignIn = result.terminalAuthentication;
          final signInFontSize = resolveTerminalFontSize(
            globalFontSize: ref.read(fontSizeNotifierProvider),
            sessionFontSize: _sessionFontSizeOverride,
          );
          final signInFontFamily =
              _host?.terminalFontFamily ?? ref.read(fontFamilyNotifierProvider);
          bool? signedIn;
          if (terminalSignIn != null) {
            signedIn = await runAcpTerminalSignIn(
              context,
              ref,
              terminalSignIn,
              session: session,
              terminalTheme: _currentTheme,
              fontFamily: signInFontFamily,
              fontSize: signInFontSize,
              tapToShowKeyboard: ref.read(tapToShowKeyboardNotifierProvider),
              snippets: _keyboardToolbarSnippets,
              snippetFolders: _keyboardToolbarSnippetFolders,
            );
          } else if (providerCommandRequested) {
            signedIn = await runAcpProviderTerminalSignIn(
              context,
              ref,
              hostId: session.hostId,
              providerId: providerId,
              providerLabel: providerLabel,
              workingDirectory: cwd,
              errorKind: result.error.kind,
              session: session,
              terminalTheme: _currentTheme,
              fontFamily: signInFontFamily,
              fontSize: signInFontSize,
              tapToShowKeyboard: ref.read(tapToShowKeyboardNotifierProvider),
              snippets: _keyboardToolbarSnippets,
              snippetFolders: _keyboardToolbarSnippetFolders,
            );
          }
          if (signedIn == true && mounted) {
            await manager.stopUnusedBridge(published);
            if (!mounted) return;
            var retriedKey = published;
            final retried = await manager.retrySetup(
              published,
              chooseAuthentication: acpAuthenticationChooser(context),
              onSessionPublished: (next) {
                _adoptNativeAcpSessionKey(retriedKey, next);
                retriedKey = next;
              },
            );
            settle(retriedKey, retried);
            return;
          }
        }
        settle(published, result);
        return;
      }
      if (!mounted) return;
      final signInFontSize = resolveTerminalFontSize(
        globalFontSize: ref.read(fontSizeNotifierProvider),
        sessionFontSize: _sessionFontSizeOverride,
      );
      final signInFontFamily =
          _host?.terminalFontFamily ?? ref.read(fontFamilyNotifierProvider);
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          // A user who moved on stays there; the window bar has the chat.
          if (userIsHere()) _openNativeAcpSession(key);
        case AcpSessionLaunchFailed(
              terminalAuthentication: final terminalSignIn?,
            )
            when userIsHere():
          final signedIn = await runAcpTerminalSignIn(
            context,
            ref,
            terminalSignIn,
            session: session,
            terminalTheme: _currentTheme,
            fontFamily: signInFontFamily,
            fontSize: signInFontSize,
            tapToShowKeyboard: ref.read(tapToShowKeyboardNotifierProvider),
            snippets: _keyboardToolbarSnippets,
            snippetFolders: _keyboardToolbarSnippetFolders,
          );
          if (signedIn && mounted) {
            await finishLaunch();
          }
        case AcpSessionLaunchFailed(:final error):
          if (providerCommandRequested && userIsHere()) {
            final signedIn = await runAcpProviderTerminalSignIn(
              context,
              ref,
              hostId: session.hostId,
              providerId: providerId,
              providerLabel: providerLabel,
              workingDirectory: cwd,
              errorKind: error.kind,
              session: session,
              terminalTheme: _currentTheme,
              fontFamily: signInFontFamily,
              fontSize: signInFontSize,
              tapToShowKeyboard: ref.read(tapToShowKeyboardNotifierProvider),
              snippets: _keyboardToolbarSnippets,
              snippetFolders: _keyboardToolbarSnippetFolders,
            );
            if (signedIn == true && mounted) {
              await finishLaunch();
            }
            return;
          }
          // Offer the CLI sign-in only for a sign-in failure: a launch that
          // failed for any other reason (a bad flag, a crash) is not fixed by
          // signing in, and the offer hides the real error.
          final unlocksKeychain =
              error.kind == AcpSessionErrorKind.keychainLocked;
          final authCommand = error.kind.requiresAuthentication
              ? await resolveAcpTerminalAuthCommand(
                  monkeyMux: _monkeyMuxService,
                  providerId: providerId,
                  session: session,
                  errorKind: error.kind,
                )
              : null;
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(error.message),
              action: authCommand == null
                  ? null
                  : SnackBarAction(
                      label: unlocksKeychain ? 'Unlock keychain' : 'Sign in',
                      onPressed: () {
                        if (unlocksKeychain) {
                          final formattedAuthCommand =
                              formatAcpTerminalAuthCommand(
                                authCommand,
                                windows: session.remoteIsWindows,
                              );
                          unawaited(
                            _createTmuxWindow(
                              session,
                              command: formattedAuthCommand,
                              name: 'Unlock keychain',
                              workingDirectory: workingDirectory,
                            ),
                          );
                          return;
                        }
                        unawaited(() async {
                          final signedIn = await runAcpProviderTerminalSignIn(
                            context,
                            ref,
                            hostId: session.hostId,
                            providerId: providerId,
                            providerLabel: providerLabel,
                            workingDirectory: cwd,
                            errorKind: error.kind,
                            session: session,
                            terminalTheme: _currentTheme,
                            fontFamily: signInFontFamily,
                            fontSize: signInFontSize,
                            tapToShowKeyboard: ref.read(
                              tapToShowKeyboardNotifierProvider,
                            ),
                            snippets: _keyboardToolbarSnippets,
                            snippetFolders: _keyboardToolbarSnippetFolders,
                          );
                          if (signedIn == true && mounted) {
                            await finishLaunch();
                          }
                        }());
                      },
                    ),
            ),
          );
        case AcpSessionLaunchBlocked():
          _showNativeAcpLaunchBlocked(providerLabel);
      }
    }

    final finishing = finishLaunch().whenComplete(() => onSettled?.call());
    await Future.any<void>([finishing, handedOff.future]);
    if (!handedOff.isCompleted) return;
    // The chat is showing; whatever happens next it shows itself. Only an
    // unexpected failure is left to log here.
    unawaited(
      finishing.catchError((Object error) {
        DiagnosticsLogService.instance.warning(
          'acp.launch',
          'background_finish_failed',
          fields: {
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
      }, test: (error) => error is Exception),
    );
  }

  /// Shows the chat of a launch whose session was just published, while the
  /// agent initializes, when the launch's starting view ([launchGeneration])
  /// is still on screen. A user who moved on stays there, and the new window
  /// waits in the window bar.
  void _handOffNativeAcpLaunch(
    SshSession session,
    AcpSessionKey key, {
    required int? launchGeneration,
  }) {
    if (!mounted ||
        !identical(session, _activeSession()) ||
        !_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    if (launchGeneration == null ||
        _nativeAcpLaunchState?.generation != launchGeneration ||
        _nativeAcpLaunchState?.navigationGeneration !=
            _nativeAcpNavigationGeneration) {
      return;
    }
    DiagnosticsLogService.instance.info(
      'acp.launch',
      'chat_handed_off',
      fields: {'connectionId': session.connectionId},
    );
    _openNativeAcpSession(key);
  }

  /// Moves everything kept for a chat shown under [from], a session that
  /// was still being set up, to the key [to] its setup gave it.
  ///
  /// The open chat keeps its view, and with it the composer and keyboard.
  /// A chat the user left meanwhile stays closed.
  void _adoptNativeAcpSessionKey(AcpSessionKey from, AcpSessionKey to) {
    if (!mounted || from == to) return;
    for (final resume in _nativeAcpResumes.values) {
      if (resume.publishedKey == from) resume.publishedKey = to;
    }
    final viewKey = _nativeAgentViewKeys.remove(from.value);
    if (viewKey != null) {
      _nativeAgentViewKeys.putIfAbsent(to.value, () => viewKey);
    }
    final scroll = _nativeAcpScrollStates.remove(from.value);
    if (scroll != null) {
      _nativeAcpScrollStates.putIfAbsent(to.value, () => scroll);
    }
    if (_activeNativeAcpSessionKey == from) {
      setState(() => _activeNativeAcpSessionKey = to);
      _persistNativeAcpFocus(to);
    }
    final recovery = _pendingNativeAcpCloseRecovery;
    if (recovery != null &&
        !recovery.bridgeWide &&
        recovery.closedKey == from) {
      recovery.closedKey = to;
    }
  }

  /// Settles a launch whose chat already opened under the key it was
  /// published with, wherever the user is by the time it finishes.
  ///
  /// A started session moves this screen's view of it to its final key. A
  /// failed setup is shown by its chat; when that chat is not on screen, the
  /// user is told, with a way to open it. Captured while this screen is
  /// mounted, so it still works after the screen is gone.
  void Function(AcpSessionKey published, AcpSessionLaunchResult? result)
  _nativeAcpLaunchSettler() {
    final openChats = ref.read(acpOpenChatsProvider);
    final manager = ref.read(acpSessionManagerProvider);
    final router = GoRouter.of(context);
    return (published, result) {
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          _adoptNativeAcpSessionKey(published, key);
        case AcpSessionLaunchFailed():
          // A setup ended by closing its window records no failure, so
          // this says nothing for it.
          notifyNativeAcpSetupFailed(
            openChats: openChats,
            manager: manager,
            key: published,
            show: () {
              if (mounted &&
                  _activeSession() != null &&
                  _isTmuxActive &&
                  _activeMuxBackend == RemoteMuxBackend.monkeyMux) {
                _openNativeAcpSession(published);
                return;
              }
              unawaited(
                router.push<void>(
                  buildAgentChatLocation(
                    hostId: published.hostId,
                    providerId: published.providerId,
                    bridgeId: published.bridgeId,
                    acpSessionId: published.acpSessionId,
                  ),
                ),
              );
            },
          );
        case AcpSessionLaunchBlocked() || null:
      }
    };
  }

  Future<void> _openServerOwnedNativeAcpWindow(
    SshSession sshSession, {
    required int windowIndex,
    required String bridgeId,
    required String providerId,
    String? windowId,
    String? workingDirectory,
    String? requestedSessionId,
    String? requestedSessionRef,
    ShareReconnect? share,
    bool showLiveChatImmediately = false,
    bool restoringViewport = false,
    _DefaultMuxWindow? defaultWindow,
    int? navigationGeneration,
  }) {
    // Nothing below may pause parsing or call setState for a session this
    // screen doesn't own.
    if (!mounted ||
        share?.isCurrent() == false ||
        !identical(sshSession, _activeSession()) ||
        !_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        (navigationGeneration != null &&
            navigationGeneration != _nativeAcpNavigationGeneration)) {
      return Future<void>.value();
    }

    bool matchesRequestedSession(String candidateSessionId) {
      if (requestedSessionId != null) {
        return candidateSessionId == requestedSessionId;
      }
      if (requestedSessionRef != null) {
        return pushNativeChat(bridgeId, candidateSessionId)?.sessionRef ==
            requestedSessionRef;
      }
      return true;
    }

    final manager = ref.read(acpSessionManagerProvider);
    final tracked =
        manager.state.sessions
            .where(
              (session) =>
                  session.key.hostId == sshSession.hostId &&
                  session.key.bridgeId == bridgeId &&
                  session.key.providerId == providerId &&
                  matchesRequestedSession(session.key.acpSessionId),
            )
            .firstOrNull ??
        (share == null
            ? manager.showSavedChat(
                hostId: sshSession.hostId,
                providerId: providerId,
                bridgeId: bridgeId,
                matches: matchesRequestedSession,
              )
            : null);
    final showNow =
        showLiveChatImmediately && tracked != null && tracked.isLive;
    // A second notification can show its attached conversation immediately,
    // even while an earlier bridge open is still settling.
    if (showNow) {
      if (_activeNativeAcpSessionKey != tracked.key ||
          _nativeAcpLaunchState != null) {
        _openNativeAcpSession(tracked.key, preserveNavigationGeneration: true);
      }
    }

    final opening = _openingNativeAcpWindow;
    final sameOpening =
        opening != null &&
        _openingNativeAcpBridgeId == bridgeId &&
        _openingNativeAcpSessionId == requestedSessionId &&
        _openingNativeAcpSessionRef == requestedSessionRef &&
        _openingNativeAcpRequestGeneration == _nativeAcpWindowRequestGeneration;
    if (sameOpening &&
        _openingNativeAcpNavigationGeneration ==
            _nativeAcpNavigationGeneration) {
      return opening;
    }
    if (!restoringViewport && navigationGeneration == null) {
      _nativeAcpNavigationGeneration++;
    }
    final requestedNavigationGeneration =
        navigationGeneration ?? _nativeAcpNavigationGeneration;
    // Opening another window leaves this one's agent loading. Waiting for it
    // would keep the chosen window off screen for as long as that takes.
    if (opening != null) _cancelNativeAcpWindowOpen(abandon: true);
    final requestedGeneration = ++_nativeAcpWindowRequestGeneration;
    _pendingNativeAcpOpenTarget = (
      bridgeId: bridgeId,
      providerId: providerId,
      sessionId: requestedSessionId,
      sessionRef: requestedSessionRef,
      requestGeneration: requestedGeneration,
      navigationGeneration: requestedNavigationGeneration,
    );
    final completer = Completer<void>();
    final cancellation = Completer<void>();
    _openingNativeAcpBridgeId = bridgeId;
    _openingNativeAcpSessionId = requestedSessionId;
    _openingNativeAcpSessionRef = requestedSessionRef;
    _openingNativeAcpRequestGeneration = requestedGeneration;
    _openingNativeAcpNavigationGeneration = requestedNavigationGeneration;
    _openingNativeAcpWindow = completer.future;
    _nativeAcpWindowCancellation = cancellation;
    final generation = ++_nativeAcpLaunchGeneration;
    final previousKey = _activeNativeAcpSessionKey;
    // Show the conversation while it reattaches, rather than a launch.
    final retained =
        !showNow &&
            share == null &&
            tracked != null &&
            _onlyLostConnection(tracked)
        ? tracked.key
        : null;
    if (retained != null) {
      _nativeAcpReconnectOwnedKeyValues.add(retained.value);
      _openNativeAcpSession(retained, preserveNavigationGeneration: true);
    } else if (!showNow) {
      final providerLabel = _acpProviderLabel(providerId);
      _beginNativeAcpLaunch(
        sshSession,
        _NativeAcpLaunchState(
          generation: generation,
          navigationGeneration: requestedNavigationGeneration,
          providerId: providerId,
          providerLabel: providerLabel ?? 'Native agent',
          phase: _NativeAcpLaunchPhase.startingSession,
          resuming: true,
          startedAt: DateTime.now(),
          bridgeId: bridgeId,
        ),
      );
    }
    // The host did not say whether the window still runs.
    var lookupFailed = false;
    unawaited(() async {
      try {
        await _performOpenServerOwnedNativeAcpWindow(
          sshSession,
          onLookupFailed: () => lookupFailed = true,
          windowIndex: windowIndex,
          windowId: windowId,
          bridgeId: bridgeId,
          providerId: providerId,
          workingDirectory: workingDirectory,
          requestedSessionId: requestedSessionId,
          requestedSessionRef: requestedSessionRef,
          requestGeneration: requestedGeneration,
          share: share,
          tracked: tracked,
          matchesRequestedSession: matchesRequestedSession,
          alreadyShown: showNow,
          previousKey: previousKey,
          defaultWindow: defaultWindow,
          cancellation: cancellation.future,
          navigationGeneration: requestedNavigationGeneration,
        );
        completer.complete();
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        if (identical(_openingNativeAcpWindow, completer.future)) {
          _openingNativeAcpWindow = null;
          _openingNativeAcpBridgeId = null;
          _openingNativeAcpSessionId = null;
          _openingNativeAcpSessionRef = null;
          _openingNativeAcpRequestGeneration = null;
          _openingNativeAcpNavigationGeneration = null;
        }
        if (_pendingNativeAcpOpenTarget?.requestGeneration ==
            requestedGeneration) {
          _pendingNativeAcpOpenTarget = null;
        }
        if (identical(_nativeAcpWindowCancellation, cancellation)) {
          _nativeAcpWindowCancellation = null;
        }
        if (retained != null) {
          _nativeAcpReconnectOwnedKeyValues.remove(retained.value);
          // The chat says it is reattaching for as long as this open runs.
          if (mounted) setState(() {});
          // A window that was not chosen here, and did not attach either,
          // leaves the choice as open as it was.
          if (defaultWindow != null &&
              !lookupFailed &&
              mounted &&
              _activeNativeAcpSessionKey == retained &&
              requestedNavigationGeneration == _nativeAcpNavigationGeneration &&
              manager.state.byKeyValue(retained.value)?.status ==
                  AcpConnectionStatus.detached &&
              manager.state.byKeyValue(retained.value)?.remoteWriter == null) {
            _showTerminalViewport(navigated: false);
          }
        }
        if (showNow || retained != null) {
          // No launch overlay will finish for an already visible chat.
          // Its close may have deferred recovery until this select settled.
          if (mounted) unawaited(_retryPendingNativeAcpCloseRecovery());
        } else {
          _finishNativeAcpLaunch(sshSession, generation);
        }
      }
    }());
    return completer.future;
  }

  void _preserveNativeTargetForReconnect({bool fallbackToActive = false}) {
    if (_pendingInitialNativeAcpSessionKey != null ||
        _pendingInitialNativeAcpBridgeId != null) {
      return;
    }
    _pendingNativeTargetFromNotification = false;
    final pendingTarget = _pendingNativeAcpOpenTarget;
    if (pendingTarget != null &&
        pendingTarget.requestGeneration == _nativeAcpWindowRequestGeneration &&
        pendingTarget.navigationGeneration == _nativeAcpNavigationGeneration) {
      final sessionId = pendingTarget.sessionId;
      if (sessionId != null && sessionId.isNotEmpty) {
        _pendingInitialNativeAcpSessionKey = AcpSessionKey.of(
          hostId: widget.hostId,
          providerId: pendingTarget.providerId,
          bridgeId: pendingTarget.bridgeId,
          acpSessionId: sessionId,
        );
        return;
      }
      _pendingInitialNativeAcpBridgeId = pendingTarget.bridgeId;
      _pendingInitialNativeAcpSessionRef = pendingTarget.sessionRef;
      return;
    }
    if (!fallbackToActive) {
      return;
    }
    final activeNativeKey = _activeNativeAcpSessionKey;
    if (activeNativeKey != null && activeNativeKey.hostId == widget.hostId) {
      _pendingInitialNativeAcpSessionKey = activeNativeKey;
    }
  }

  void _cancelNativeAcpWindowOpen({bool abandon = false}) {
    final cancellation = _nativeAcpWindowCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    if (abandon) {
      _openingNativeAcpWindow = null;
      _openingNativeAcpBridgeId = null;
      _openingNativeAcpSessionId = null;
      _openingNativeAcpSessionRef = null;
      _openingNativeAcpRequestGeneration = null;
      _openingNativeAcpNavigationGeneration = null;
      _pendingNativeAcpOpenTarget = null;
      _nativeAcpWindowCancellation = null;
    }
  }

  Future<void> _performOpenServerOwnedNativeAcpWindow(
    SshSession sshSession, {
    required int windowIndex,
    required String bridgeId,
    required String providerId,
    required int requestGeneration,
    required AcpSessionState? tracked,
    required ShareReconnect? share,
    required bool Function(String) matchesRequestedSession,
    required bool alreadyShown,
    required AcpSessionKey? previousKey,
    required _DefaultMuxWindow? defaultWindow,
    required Future<void> cancellation,
    required int navigationGeneration,
    required VoidCallback onLookupFailed,
    String? windowId,
    String? workingDirectory,
    String? requestedSessionId,
    String? requestedSessionRef,
  }) async {
    bool requestIsCurrent() =>
        mounted &&
        share?.isCurrent() != false &&
        identical(sshSession, _activeSession()) &&
        _isTmuxActive &&
        _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        requestGeneration == _nativeAcpWindowRequestGeneration &&
        navigationGeneration == _nativeAcpNavigationGeneration;
    // A bridge lookup can span an app pause or a change of active window.
    // Check again before acknowledging alerts or taking the input lease.
    bool canActivate() {
      if (!requestIsCurrent()) return false;
      if (defaultWindow == null) return true;
      final latest = _defaultWindowIn(defaultWindow, _terminalMuxWindows);
      if (!_canOpenDefaultWindow ||
          latest?.window.nativeAcpBridgeId != bridgeId ||
          latest?.window.nativeAcpProviderId != providerId ||
          (latest?.sessionId?.isNotEmpty == true &&
              latest?.sessionId != requestedSessionId)) {
        defaultWindow.pending = true;
        return false;
      }
      return true;
    }

    if (!requestIsCurrent()) return;
    final sessionName = _tmuxSessionName;
    if (sessionName == null) return;
    final manager = ref.read(acpSessionManagerProvider);
    if (tracked != null && tracked.isLive) {
      manager.bindWindowConnection(tracked.key, sshSession.connectionId);
      if (tracked.status == AcpConnectionStatus.reconnecting) {
        manager.retryReconnect(tracked.key);
      }
      await _monkeyMuxService.viewAcpWindow(sshSession, sessionName, bridgeId);
      if (!alreadyShown && canActivate()) {
        _openNativeAcpSession(tracked.key, preserveNavigationGeneration: true);
      }
      return;
    }

    final List<MonkeyMuxAcpBridgeMetadata> bridges;
    try {
      bridges = await manager.listRemoteBridges(sshSession.hostId);
    } on Object catch (error) {
      if (!mounted || !requestIsCurrent()) {
        return;
      }
      DiagnosticsLogService.instance.warning(
        'acp.window',
        'remote_lookup_failed',
        fields: {'hostId': sshSession.hostId, 'errorType': error.runtimeType},
      );
      onLookupFailed();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('The native agent window is unavailable.'),
        ),
      );
      return;
    }
    if (!requestIsCurrent()) {
      return;
    }
    final bridge = bridges
        .where((candidate) => candidate.id == bridgeId)
        .firstOrNull;
    final remoteSessionId = bridge?.sessionId?.trim();
    AcpRecentSessionRef? recent;
    if (tracked == null &&
        (requestedSessionId != null ||
            requestedSessionRef != null ||
            remoteSessionId == null ||
            remoteSessionId.isEmpty)) {
      final recents = await manager.loadRecentSessions();
      if (!requestIsCurrent()) return;
      recent = recents
          .where(
            (candidate) =>
                candidate.hostId == sshSession.hostId &&
                candidate.bridgeId == bridgeId &&
                candidate.providerId == providerId &&
                matchesRequestedSession(candidate.acpSessionId),
          )
          .firstOrNull;
    }
    if (!requestIsCurrent()) {
      return;
    }
    final matchedRemoteSessionId =
        remoteSessionId != null &&
            remoteSessionId.isNotEmpty &&
            matchesRequestedSession(remoteSessionId)
        ? remoteSessionId
        : null;
    // Before the first session/load a restored bridge has no active
    // session yet. The window already names the conversation to load.
    final windowSessionId = _terminalMuxWindows
        .where(
          (window) =>
              window.nativeAcpBridgeId == bridgeId &&
              window.nativeAcpProviderId == providerId &&
              window.nativeAcpPreviousBridgeIds.isNotEmpty,
        )
        .firstOrNull
        ?.nativeAcpSessionId;
    final acpSessionId =
        requestedSessionId ??
        (requestedSessionRef != null
            ? (tracked?.key.acpSessionId ??
                  recent?.acpSessionId ??
                  matchedRemoteSessionId)
            : (matchedRemoteSessionId ??
                  windowSessionId ??
                  tracked?.key.acpSessionId ??
                  recent?.acpSessionId));
    if (!canActivate()) return;
    if (acpSessionId == null || acpSessionId.isEmpty) {
      if (defaultWindow != null) {
        // The window can precede session/new. Only another snapshot may
        // retry this lookup. An actual reconnect failure stays final.
        defaultWindow.pending = true;
        return;
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('The native agent window is no longer running.'),
        ),
      );
      return;
    }

    final bridgeNeedsReplacement =
        bridge == null ||
        bridge.state == MonkeyMuxAcpProviderState.exited ||
        bridge.state == MonkeyMuxAcpProviderState.stopped ||
        bridge.state == MonkeyMuxAcpProviderState.protocolError;
    // Starting a replacement provider (and removing the old window) needs
    // an explicit open. An automatic choice only attaches to a live bridge.
    if (bridgeNeedsReplacement && defaultWindow != null) return;
    if (bridgeNeedsReplacement) {
      DiagnosticsLogService.instance.info(
        'acp.window',
        'stale_bridge_recovery_start',
        fields: {
          'hostId': sshSession.hostId,
          'hadRemoteBridge': bridge != null,
          'hadTrackedSession': tracked != null,
          'hadRecentSession': recent != null,
        },
      );
    }

    await _monkeyMuxService.viewAcpWindow(sshSession, sessionName, bridgeId);
    if (!canActivate()) {
      return;
    }

    final bridgeCwd = bridge?.cwd?.trim();
    final trackedCwd = tracked?.cwd.trim();
    final recentCwd = recent?.cwd?.trim();
    final cwd = bridgeCwd?.isNotEmpty ?? false
        ? bridgeCwd!
        : (trackedCwd?.isNotEmpty ?? false)
        ? trackedCwd!
        : (recentCwd?.isNotEmpty ?? false)
        ? recentCwd!
        : (workingDirectory?.trim().isNotEmpty ?? false)
        ? workingDirectory!.trim()
        : (_workingDirectoryPath ?? _projectDirectory ?? '~');
    final provisionalKey = AcpSessionKey.of(
      hostId: sshSession.hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    );

    Future<AcpSessionLaunchResult> reconnect({
      List<AcpSessionKey> replace = const <AcpSessionKey>[],
      bool afterSignIn = false,
    }) => manager.reconnectSession(
      hostId: sshSession.hostId,
      connectionId: sshSession.connectionId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
      cwd: cwd,
      confirmInstall: (request) => confirmAcpMonkeyMuxInstall(
        context,
        request,
        stillWanted: share == null ? null : requestIsCurrent,
        registerShareRoute: share?.register,
      ),
      chooseAuthentication: share == null
          ? null
          : acpAuthenticationChooser(context, share: share),
      stillWanted: share == null ? null : requestIsCurrent,
      autoApprovePermissions: _startClisInYoloMode,
      permissionPolicy:
          manager.state.byKeyValue(provisionalKey.value) == null &&
              bridge != null &&
              (remoteSessionId == null ||
                  remoteSessionId.isEmpty ||
                  remoteSessionId == acpSessionId)
          ? bridge.permissionPolicy
          : null,
      knownRemoteBridge: afterSignIn ? null : bridge,
      restoredWindow: _restoredNativeWindows.contains(provisionalKey),
      replace: replace,
    );

    Future<AcpSessionLaunchResult> reconnectWithTransportRetry({
      List<AcpSessionKey> replace = const <AcpSessionKey>[],
    }) async {
      const retryDelays = <Duration>[
        Duration(milliseconds: 150),
        Duration(milliseconds: 350),
        Duration(milliseconds: 700),
      ];
      bool isTransportFailure(AcpSessionLaunchResult candidate) =>
          switch (candidate) {
            AcpSessionLaunchFailed(
              error: AcpSessionError(
                kind: AcpSessionErrorKind.transport,
                retryable: true,
              ),
            ) =>
              true,
            _ => false,
          };

      var result = await reconnect(replace: replace);
      for (
        var retryAttempt = 0;
        retryAttempt < retryDelays.length && isTransportFailure(result);
        retryAttempt++
      ) {
        DiagnosticsLogService.instance.info(
          'acp.window',
          'foreground_transport_retry',
          fields: {
            'hostId': sshSession.hostId,
            'bridgeId': bridgeId,
            'attempt': retryAttempt + 1,
          },
        );
        final canceled = await Future.any<bool>([
          Future<void>.delayed(retryDelays[retryAttempt]).then((_) => false),
          cancellation.then((_) => true),
        ]);
        if (canceled ||
            !requestIsCurrent() ||
            (defaultWindow != null && !_canOpenDefaultWindow) ||
            _activeNativeAcpSessionKey != provisionalKey) {
          return result;
        }
        // Replacement is a destructive concurrency resolution. Apply it once;
        // transport retries must not stop a session that reconnected meanwhile.
        result = await reconnect();
      }
      return result;
    }

    _nativeAcpReconnectOwnedKeyValues.add(provisionalKey.value);
    _openNativeAcpSession(provisionalKey, preserveNavigationGeneration: true);
    DiagnosticsLogService.instance.info(
      'acp.window',
      'native_shell_opened',
      fields: {'hostId': sshSession.hostId},
    );

    bool restoreAfterFailedHandoff({bool allowSuperseded = false}) {
      if (!mounted ||
          navigationGeneration != _nativeAcpNavigationGeneration ||
          (!allowSuperseded &&
              requestGeneration != _nativeAcpWindowRequestGeneration) ||
          _activeNativeAcpSessionKey != provisionalKey) {
        return false;
      }
      // A native placeholder has no terminal to fall back to. Keep the
      // previous chat if it survived the switch and is still attached.
      if (_activeTerminalMuxWindow?.isNativeAcp == true &&
          previousKey != null &&
          previousKey != provisionalKey &&
          manager.state.byKeyValue(previousKey.value)?.isLive == true &&
          _terminalMuxWindows.any(
            (window) => window.nativeAcpBridgeId == previousKey.bridgeId,
          )) {
        _openNativeAcpSession(previousKey, preserveNavigationGeneration: true);
        return true;
      }
      // The shared terminal kept running underneath the provisional chat.
      // Resuming parsing will request its current frame if output was lost.
      _showTerminalViewport();
      return true;
    }

    try {
      if (!mounted) return;
      var result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        launch: (replace) => reconnectWithTransportRetry(replace: replace),
        isCurrent: requestIsCurrent,
        registerShareRoute: share?.register,
        cancellation: cancellation,
      );
      // A terminal method runs outside the refusing agent. Retry only
      // after explicit sign-in, without replaying a prior replacement.
      if (mounted &&
          share != null &&
          requestIsCurrent() &&
          result is AcpSessionLaunchFailed &&
          result.terminalAuthentication != null) {
        final signIn = result.terminalAuthentication!;
        final signedIn = await runAcpTerminalSignIn(
          context,
          ref,
          signIn,
          session: sshSession,
          registerShareRoute: share.register,
          terminalTheme: _currentTheme,
        );
        if (signedIn && requestIsCurrent()) {
          await manager.stopUnusedBridge(
            provisionalKey,
            stillWanted: requestIsCurrent,
          );
          if (requestIsCurrent()) result = await reconnect(afterSignIn: true);
        } else {
          result = null;
        }
      }
      if (result == null) {
        // A superseding request dismisses the sheet; restore for it too.
        restoreAfterFailedHandoff(
          allowSuperseded:
              requestGeneration != _nativeAcpWindowRequestGeneration,
        );
        return;
      }
      if (!mounted) return;
      if (!requestIsCurrent()) {
        restoreAfterFailedHandoff(allowSuperseded: true);
        return;
      }
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          if (_activeNativeAcpSessionKey == provisionalKey &&
              key != provisionalKey) {
            IncomingShareScope.maybeOf(context)?.onReconnect
                ?.call(provisionalKey, key);
            _openNativeAcpSession(key, preserveNavigationGeneration: true);
          }
          if (key.bridgeId != bridgeId) {
            try {
              // A recreated bridge owns a new MonkeyMux window. Remove the
              // dead placeholder so selecting it cannot start another copy.
              await _closeTmuxWindow(
                sshSession,
                windowIndex,
                windowId: windowId,
                preserveMuxSession: true,
              );
              DiagnosticsLogService.instance.info(
                'acp.window',
                'stale_window_removed',
                fields: {'hostId': sshSession.hostId},
              );
            } on Object catch (error) {
              DiagnosticsLogService.instance.warning(
                'acp.window',
                'stale_window_remove_failed',
                fields: {
                  'hostId': sshSession.hostId,
                  'errorType': error.runtimeType,
                },
              );
            }
          }
        case AcpSessionLaunchFailed(:final error):
          final restored = restoreAfterFailedHandoff();
          if (!mounted || !restored) return;
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(error.message)));
        case AcpSessionLaunchBlocked():
          restoreAfterFailedHandoff();
      }
    } finally {
      _nativeAcpReconnectOwnedKeyValues.remove(provisionalKey.value);
    }
  }

  void _activateWindowlessInitialNativeTargetIfNeeded(SshSession session) {
    if (_continuationTarget != null) return;
    final target = _pendingInitialNativeAcpSessionKey;
    if (target == null ||
        !mounted ||
        !identical(session, _activeSession()) ||
        target.hostId != widget.hostId) {
      return;
    }
    _pendingInitialNativeAcpSessionKey = null;
    _clearPendingInitialMuxWindowTargets();
    if (_pendingShareReconnect?.isCurrent() == false) return;
    _openNativeAcpSession(target, allowWithoutMux: true);
  }

  void _openNativeAcpSession(
    AcpSessionKey key, {
    bool preserveNavigationGeneration = false,
    bool allowWithoutMux = false,
  }) {
    if (!mounted) {
      return;
    }
    final reselectingClosingSession = _matchesNativeAcpCloseRecovery(
      key,
      _pendingNativeAcpCloseRecovery,
    );
    if (!reselectingClosingSession) {
      _pendingNativeAcpCloseRecovery = null;
    }
    if (!preserveNavigationGeneration && !reselectingClosingSession) {
      _nativeAcpNavigationGeneration++;
    }
    // A window still attaching in the background loads at full speed now
    // that the user is looking at it, and enters recents.
    ref.read(acpSessionManagerProvider).adoptBackgroundReconnect(key);
    if (key.hostId != widget.hostId) {
      unawaited(
        context.push<void>(
          buildAgentChatLocation(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
          ),
        ),
      );
      return;
    }
    final activeSession = _observedSession ?? _activeSession();
    final isMonkeyMuxActive =
        _isTmuxActive && _activeMuxBackend == RemoteMuxBackend.monkeyMux;
    if (activeSession == null || (!allowWithoutMux && !isMonkeyMuxActive)) {
      return;
    }
    // Only MonkeyMux can replay terminal output after pausing; keep parsing
    // non-replayable shells so output arriving while viewing a windowless chat
    // is never discarded.
    if (isMonkeyMuxActive) {
      activeSession.setTerminalParsingPaused(paused: true);
    }
    final launch = _nativeAcpLaunchState;
    if (launch != null) {
      DiagnosticsLogService.instance.info(
        'acp.launch',
        'visual_finished',
        fields: {
          'connectionId': ?_connectionId,
          'durationMs': DateTime.now()
              .difference(launch.startedAt)
              .inMilliseconds,
          'openedSession': true,
        },
      );
    }
    setState(() {
      _nativeAcpLaunchState = null;
      _activeNativeAcpSessionKey = key;
      final active = _resolveActiveWindowForArtifacts(_latestMuxWindows);
      _activeArtifactsWindowId = active?.id?.trim();
      _activeWindowLinkedArtifacts =
          active?.linkedArtifacts ?? const <WindowLinkedArtifact>[];
      _activeLinkedArtifactsNotifier.value = _activeWindowLinkedArtifacts;
    });
    _persistNativeAcpFocus(key);
    if (isMonkeyMuxActive && !preserveNavigationGeneration) {
      _acknowledgeVisibleNativeAlerts(activeSession, _terminalMuxWindows);
    }
    _collapseTmuxOverlayIfExpanded();
  }

  bool _isNativeAcpWindow(AcpSessionKey? a, AcpSessionKey? b) =>
      a != null &&
      b != null &&
      a.hostId == b.hostId &&
      a.bridgeId == b.bridgeId &&
      a.providerId == b.providerId;

  _NativeAcpCloseRecovery? _beginNativeAcpCloseRecovery(
    SshSession session,
    AcpSessionKey closedKey, {
    required bool bridgeWide,
    int? preCloseWindowListVersion,
  }) {
    final activeKey = _activeNativeAcpSessionKey;
    if (bridgeWide
        ? !_isNativeAcpWindow(activeKey, closedKey)
        : activeKey != closedKey) {
      return null;
    }
    final recovery = _NativeAcpCloseRecovery(
      session,
      closedKey,
      bridgeWide: bridgeWide,
      preCloseWindowListVersion: preCloseWindowListVersion,
    );
    _pendingNativeAcpCloseRecovery = recovery;
    return recovery;
  }

  void _cancelNativeAcpCloseRecovery(_NativeAcpCloseRecovery? recovery) {
    if (recovery != null &&
        identical(_pendingNativeAcpCloseRecovery, recovery)) {
      _pendingNativeAcpCloseRecovery = null;
    }
  }

  bool get _hasPendingNativeAcpNavigation =>
      _nativeAcpLaunchState != null ||
      _openingNativeAcpWindow != null ||
      _nativeAcpPendingNavigationGenerations.isNotEmpty;

  Future<void> _retryPendingNativeAcpCloseRecovery() async {
    final recovery = _pendingNativeAcpCloseRecovery;
    if (recovery == null || !recovery.closeConfirmed || recovery.isRestoring) {
      return;
    }
    if (!_matchesNativeAcpCloseRecovery(_activeNativeAcpSessionKey, recovery)) {
      _cancelNativeAcpCloseRecovery(recovery);
      return;
    }
    if (_hasPendingNativeAcpNavigation) {
      return;
    }
    if (recovery.remote) {
      if (mounted && identical(recovery.session, _activeSession())) {
        _showTerminalViewport();
      } else {
        _cancelNativeAcpCloseRecovery(recovery);
      }
      return;
    }
    await _restoreViewportAfterNativeAcpClose(
      recovery.session,
      recovery.closedKey,
      navigationGeneration: _nativeAcpNavigationGeneration,
    );
  }

  bool _matchesNativeAcpCloseRecovery(
    AcpSessionKey? key,
    _NativeAcpCloseRecovery? recovery,
  ) =>
      key != null &&
      recovery != null &&
      (recovery.bridgeWide
          ? _isNativeAcpWindow(key, recovery.closedKey)
          : key == recovery.closedKey);

  // Only a confirmed close of this bridge can dismiss the chat remotely.
  // A local close owns its recovery, and a setup may still publish a new key
  // or leave a retryable error in the chat.
  void _handleRemoteNativeWindowClose(MonkeyMuxSessionWindowState state) {
    if (!mounted ||
        widget.hostId != state.hostId ||
        _tmuxSessionName != state.sessionName ||
        state.closedBridgeIds.isEmpty) {
      return;
    }
    final session = _activeSession();
    if (session == null) return;

    // During lookup the previous viewport still owns the active key.
    // Retire the requested bridge before a stale lookup can recreate it.
    final pending = _pendingNativeAcpOpenTarget;
    if (pending != null &&
        pending.requestGeneration == _nativeAcpWindowRequestGeneration &&
        pending.navigationGeneration == _nativeAcpNavigationGeneration &&
        state.closedBridgeIds.contains(pending.bridgeId)) {
      // Retire its starting view too, without waiting for the lookup or
      // affecting another launch.
      final openingGeneration = _openingNativeAcpNavigationGeneration;
      _nativeAcpWindowRequestGeneration++;
      _nativeAcpPendingNavigationGenerations.remove(
        pending.navigationGeneration,
      );
      _cancelNativeAcpWindowOpen(abandon: true);
      final launch = _nativeAcpLaunchState;
      if (launch != null && launch.navigationGeneration == openingGeneration) {
        _finishNativeAcpLaunch(session, launch.generation);
      }
    }

    final key = _activeNativeAcpSessionKey;
    if (key == null ||
        !state.closedBridgeIds.contains(key.bridgeId) ||
        _pendingNativeAcpCloseRecovery != null ||
        key.acpSessionId.isEmpty) {
      return;
    }
    final manager = ref.read(acpSessionManagerProvider);
    if (manager.setupFailure(key) != null || manager.isReplacingBridge(key)) {
      return;
    }
    // A pending switch may still fail and reveal this closed chat.
    _pendingNativeAcpCloseRecovery = _NativeAcpCloseRecovery(
      session,
      key,
      bridgeWide: true,
      remote: true,
    )..closeConfirmed = true;
    unawaited(_retryPendingNativeAcpCloseRecovery());
  }

  void _handleNativeAcpSetupRemoved(AcpSessionKey key) {
    if (_matchesNativeAcpCloseRecovery(key, _pendingNativeAcpCloseRecovery)) {
      return;
    }
    _showTerminalViewport();
  }

  Future<void> _restoreViewportAfterNativeAcpClose(
    SshSession session,
    AcpSessionKey closedKey, {
    required int navigationGeneration,
  }) async {
    final recovery = _pendingNativeAcpCloseRecovery;
    if (recovery == null ||
        !recovery.closeConfirmed ||
        !_matchesNativeAcpCloseRecovery(closedKey, recovery) ||
        recovery.isRestoring) {
      return;
    }
    if (_hasPendingNativeAcpNavigation) return;
    recovery.isRestoring = true;
    final restorationGeneration = navigationGeneration;
    bool stillShowingClosedSession() =>
        mounted &&
        _connectionId == session.connectionId &&
        _matchesNativeAcpCloseRecovery(_activeNativeAcpSessionKey, recovery) &&
        _nativeAcpNavigationGeneration == restorationGeneration;
    try {
      if (!stillShowingClosedSession()) return;
      final sessionName = _tmuxSessionName;
      if (_activeMuxBackend == RemoteMuxBackend.monkeyMux &&
          sessionName != null) {
        // The server broadcasts the post-close window_list right before
        // answering close_window on the same control stream. Reuse that fresh
        // snapshot when it already removed the closed bridge instead of paying
        // for a redundant list_windows round-trip.
        final preCloseVersion = recovery.preCloseWindowListVersion;
        final postCloseSnapshot = preCloseVersion != null
            ? _monkeyMuxService.confirmedWindowSnapshot(session, sessionName)
            : null;
        final canReusePostCloseSnapshot =
            postCloseSnapshot != null &&
            postCloseSnapshot.version != preCloseVersion &&
            !postCloseSnapshot.windows.any(
              (window) => window.nativeAcpBridgeId == closedKey.bridgeId,
            );
        final windows = canReusePostCloseSnapshot
            ? postCloseSnapshot.windows
            : await _monkeyMuxService.refreshWindows(session, sessionName);
        if (!stillShowingClosedSession()) return;
        final active = activeTmuxWindow(windows);
        if (active != null &&
            active.isNativeAcp &&
            active.nativeAcpBridgeId != closedKey.bridgeId) {
          final opening = _openServerOwnedNativeAcpWindow(
            session,
            windowIndex: active.index,
            windowId: active.id,
            bridgeId: active.nativeAcpBridgeId!,
            providerId: active.nativeAcpProviderId!,
            workingDirectory: active.currentPath,
            restoringViewport: true,
            navigationGeneration: restorationGeneration,
          );
          await opening;
        }
      }
    } on Object catch (error) {
      if (mounted && stillShowingClosedSession()) {
        DiagnosticsLogService.instance.warning(
          'acp.window',
          'viewport_restore_failed',
          fields: {'hostId': session.hostId, 'errorType': error.runtimeType},
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'The remaining window could not be opened. Showing the terminal instead.',
            ),
          ),
        );
      }
    } finally {
      recovery.isRestoring = false;
      if (identical(_pendingNativeAcpCloseRecovery, recovery)) {
        if (!_matchesNativeAcpCloseRecovery(
          _activeNativeAcpSessionKey,
          recovery,
        )) {
          _cancelNativeAcpCloseRecovery(recovery);
        } else if (_nativeAcpNavigationGeneration == restorationGeneration &&
            _nativeAcpPendingNavigationGenerations.isEmpty) {
          _cancelNativeAcpCloseRecovery(recovery);
          _showTerminalViewport();
        } else {
          unawaited(_retryPendingNativeAcpCloseRecovery());
        }
      }
    }
  }

  void _selectTerminalViewport() {
    _activeSession()?.hasExplicitTerminalSelection = true;
    if (_returnsToShownChat) {
      // The connection that would open it again is still being made.
      setState(() {
        _shownChat = null;
        _pendingInitialNativeAcpSessionKey = null;
        _clearPendingInitialMuxWindowTargets();
      });
    }
    _showTerminalViewport();
  }

  /// Shows the terminal in place of a native chat. Unless [navigated], a
  /// window still to be opened by default may take its place.
  void _showTerminalViewport({bool navigated = true}) {
    if (!mounted || _activeNativeAcpSessionKey == null) {
      return;
    }
    _pendingNativeAcpCloseRecovery = null;
    if (navigated) _nativeAcpNavigationGeneration++;
    final session = _observedSession ?? _activeSession();
    // Paint the frozen terminal immediately. Only after that first frame do we
    // resume parsing and request one frame-budgeted MonkeyMux replay, so the
    // viewport switch itself never waits on a large terminal backlog.
    setState(() {
      _activeNativeAcpSessionKey = null;
      final active = _resolveActiveWindowForArtifacts(_latestMuxWindows);
      _activeArtifactsWindowId = active?.id?.trim();
      _activeWindowLinkedArtifacts =
          active?.linkedArtifacts ?? const <WindowLinkedArtifact>[];
      _activeLinkedArtifactsNotifier.value = _activeWindowLinkedArtifacts;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _activeNativeAcpSessionKey != null) {
        return;
      }
      if (session != null) {
        _resumeTerminalParsing(session);
      }
      _handleTerminalThemeDependenciesChanged(
        forceRemoteRefresh: true,
        reason: 'native_terminal_restored',
      );
      _probeAndForceMuxWindowRefresh();
    });
    final connectionId = _connectionId;
    if (connectionId != null) {
      ref
          .read(activeSessionsProvider.notifier)
          .updateSessionNativeAcpFocus(connectionId, key: null);
    }
    if (!_isMobilePlatform) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _terminalFocusNode.requestFocus();
        }
      });
    }
  }

  /// Resumes terminal parsing once the terminal is visible again.
  ///
  /// Output that arrived while a native viewport hid the terminal was dropped,
  /// including the replay of a window created or selected from the native
  /// chat, so the terminal still shows the screen from before. MonkeyMux then
  /// replays its active window. The server picks the window, not this screen:
  /// right after a switch the window list can still name the window that was
  /// left, and selecting that one would switch back to it.
  void _resumeTerminalParsing(SshSession session) {
    final missedOutput = session.setTerminalParsingPaused(paused: false);
    _syncMonkeyMuxClientVisibility(session);
    if (missedOutput) {
      unawaited(_replayActiveMonkeyMuxWindow(session));
    }
  }

  Future<void> _replayActiveMonkeyMuxWindow(SshSession session) async {
    final sessionName = _tmuxSessionName;
    if (!_isTmuxActive ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        sessionName == null) {
      return;
    }
    DiagnosticsLogService.instance.debug(
      'terminal.replay',
      'stale_after_native_view',
      fields: {'connectionId': session.connectionId},
    );
    bool replayed;
    try {
      replayed = await _monkeyMuxService.replayActiveWindow(
        session,
        sessionName,
        clientImageSignatures: _terminal.heldImageSignatures(),
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'terminal.replay',
        'stale_replay_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return;
    }
    if (!replayed || !mounted || _connectionId != session.connectionId) {
      return;
    }
    _refreshTerminalAfterMonkeyMuxWindowChange(session);
  }

  void _persistNativeAcpFocus(AcpSessionKey key) {
    final connectionId = _connectionId;
    if (connectionId == null) {
      return;
    }
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(key.value);
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionNativeAcpFocus(
          connectionId,
          key: key,
          displayTitle: session == null
              ? null
              : acpSessionDisplayTitle(session),
        );
  }

  void _updateNativeAcpPreview(AcpSessionKey sessionKey, String? preview) {
    final connectionId = _connectionId;
    if (connectionId == null ||
        _activeNativeAcpSessionKey?.value != sessionKey.value) {
      return;
    }
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionNativeAcpPreview(connectionId, preview);
  }

  bool _deferNativeAcpPreview(
    AcpSessionKey sessionKey,
    AcpPreviewBuilder preview,
  ) {
    final connectionId = _connectionId;
    return connectionId != null &&
        _activeNativeAcpSessionKey?.value == sessionKey.value &&
        ref
            .read(activeSessionsProvider.notifier)
            .deferSessionNativeAcpPreview(connectionId, preview);
  }

  void _updateNativeAcpPreviewSnapshot(
    AcpSessionKey sessionKey,
    AcpNativePreviewSnapshot? preview,
  ) {
    final connectionId = _connectionId;
    if (connectionId == null ||
        _activeNativeAcpSessionKey?.value != sessionKey.value) {
      return;
    }
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionNativeAcpPreviewSnapshot(connectionId, preview);
  }

  void _updateNativeAcpScroll(
    AcpSessionKey sessionKey,
    AcpChatScrollState state,
  ) {
    // Refresh insertion order so the bounded map retains recently visited
    // native windows without coupling UI scroll state to transcript/domain data.
    // A state is small, and the bound is above how many chats anyone opens.
    _nativeAcpScrollStates
      ..remove(sessionKey.value)
      ..[sessionKey.value] = state;
    while (_nativeAcpScrollStates.length > 512) {
      _nativeAcpScrollStates.remove(_nativeAcpScrollStates.keys.first);
    }
  }

  void _commitNativeAgentFontSize(double fontSize) {
    final connectionId = _connectionId;
    if (!mounted || connectionId == null) {
      return;
    }
    final next = clampTerminalFontSize(fontSize);
    setState(() => _sessionFontSizeOverride = next);
    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionFontSize(connectionId, next);
  }

  Widget _buildNativeAgentStartingView(_NativeAcpLaunchState launch) {
    final detail = switch (launch.phase) {
      _NativeAcpLaunchPhase.resolvingAdapter => 'checking native adapter…',
      _NativeAcpLaunchPhase.startingSession =>
        'opening persistent agent session…',
    };
    return AcpNativeStartingView(
      key: ValueKey<_NativeAcpLaunchPhase>(launch.phase),
      providerLabel: launch.providerLabel,
      detail: detail,
      resuming: launch.resuming,
      tool: agentToolForBuiltinAcpProviderId(launch.providerId),
    );
  }

  Widget _buildEmbeddedNativeAgentView(
    AcpSessionKey key, {
    required bool hostsActivityInBottomBar,
    bool suppressStatusBanner = false,
    bool isReconnecting = false,
  }) {
    final globalFontSize = ref.watch(fontSizeNotifierProvider);
    final fontSize = resolveTerminalFontSize(
      globalFontSize: globalFontSize,
      sessionFontSize: _sessionFontSizeOverride,
    );
    final fontFamily =
        _host?.terminalFontFamily ??
        ref.watch(fontFamilyNotifierProvider) ??
        'monospace';
    // Continue already attached this exact chat. A post-frame reconnect
    // could replace it if the bridge drops between verification and mount.
    // Later visits to the same key use the normal connection path.
    final initialContinue =
        widget.continueTarget?.chat == key &&
        !_nativeAgentViewKeys.containsKey(key.value);
    final initialShare =
        key == widget.initialNativeAcpSessionKey &&
            !_nativeAgentViewKeys.containsKey(key.value)
        ? _pendingShareReconnect
        : null;
    final matchingMuxWindow = _nativeAcpMuxWindowForBridge(key.bridgeId);
    final worktreeWindow =
        _muxWindowMatchesNativeAcpSession(matchingMuxWindow, key)
        ? matchingMuxWindow
        : null;
    return AgentChatScreen(
      connectionId: _connectionId,
      initialShare: initialShare,
      key: _nativeAgentViewKeys.putIfAbsent(key.value, GlobalKey.new),
      hostId: key.hostId,
      providerId: key.providerId,
      bridgeId: key.bridgeId,
      acpSessionId: key.acpSessionId,
      workingTreeDirectory: worktreeWindow?.worktreePath,
      workingTreeDirectories:
          worktreeWindow?.effectiveWorktreePaths ?? const <String>[],
      initialRequest: key == widget.initialNativeAcpSessionKey
          ? widget.initialRequest
          : null,
      embedded: true,
      // A new session still being set up belongs to its launch.
      connectOnMount:
          !initialContinue &&
          !_nativeAcpReconnectOwnedKeyValues.contains(key.value) &&
          key.acpSessionId.isNotEmpty,
      waitsForConnection: isReconnecting,
      composerFocusController: _nativeComposerFocusController,
      chatActions: _nativeChatActions,
      hostsActivityInBottomBar: hostsActivityInBottomBar,
      suppressStatusBanner: suppressStatusBanner,
      reattaching:
          _openingNativeAcpWindow != null &&
          _openingNativeAcpBridgeId == key.bridgeId,
      preferredFontSize: fontSize,
      preferredFontFamily: fontFamily,
      preferredTerminalTheme: _currentTheme,
      onFontSizeCommitted: _commitNativeAgentFontSize,
      onExitEmbedded: _selectTerminalViewport,
      onEmbeddedSetupRemoved: () => _handleNativeAcpSetupRemoved(key),
      onSessionChanged: (nextKey) =>
          _openNativeAcpSession(nextKey, allowWithoutMux: true),
      onSessionRekeyed: _adoptNativeAcpSessionKey,
      onPreviewChanged: _updateNativeAcpPreview,
      onNativePreviewChanged: _updateNativeAcpPreviewSnapshot,
      deferPreview: _deferNativeAcpPreview,
      initialScrollState: _nativeAcpScrollStates[key.value],
      onScrollChanged: _updateNativeAcpScroll,
      linkedArtifacts: _activeWindowLinkedArtifacts,
      onOpenLinkedArtifacts: () => unawaited(_openActiveLinkedArtifactsSheet()),
      onOpenLinkedArtifactFile: _openLinkedArtifactFile,
    );
  }

  Future<void> _promoteTerminalWindowToNativeChat(
    SshSession session,
    TmuxWindow window,
  ) async {
    final sessionName = _tmuxSessionName ?? session.remoteMuxSessionName;
    final windowId = window.id?.trim();
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        sessionName == null ||
        sessionName.trim().isEmpty ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    final eligibility = evaluateTerminalPromoteEligibility(
      window: window,
      isMonkeyMux: true,
      serverSupportsPromoteDemote: _monkeyMuxService
          .supportsWindowPromoteDemote(session, sessionName.trim()),
    );
    if (!eligibility.canPromote || eligibility.builtinProviderId == null) {
      if (mounted && eligibility.disabledReason != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(eligibility.disabledReason!)));
      }
      return;
    }

    final providerId = eligibility.builtinProviderId!;
    final tool = eligibility.tool!;
    final cwd = window.currentPath?.trim().isNotEmpty ?? false
        ? window.currentPath!.trim()
        : (_workingDirectoryPath ?? _projectDirectory ?? '~');

    final origin = acpWindowOrigin(session);
    bool sameWorkspace() =>
        !session.isClosing && acpWindowOrigin(session) == origin;
    final requestedGeneration = _nativeAcpNavigationGeneration;
    bool stillHere() =>
        sameWorkspace() && _isOnNativeAcpLaunch(null, requestedGeneration);
    final adapterLaunch = await _resolveNativeAdapterLaunch(
      session,
      providerId,
      userIsHere: stillHere,
    );
    if (!mounted ||
        adapterLaunch == null ||
        adapterLaunch.terminal ||
        !sameWorkspace()) {
      return;
    }

    final launchGeneration = ++_nativeAcpLaunchGeneration;
    var navigationGeneration = requestedGeneration;
    // A user who moved on while the host was probed stays there, and the
    // window turns into a chat in the background.
    if (stillHere()) {
      navigationGeneration = _beginNativeAcpNavigation(session);
      _beginNativeAcpLaunch(
        session,
        _NativeAcpLaunchState(
          generation: launchGeneration,
          navigationGeneration: navigationGeneration,
          providerId: providerId,
          providerLabel:
              _nativeProfileDisplayLabel(providerId, adapterLaunch.profile) ??
              tool.label,
          phase: _NativeAcpLaunchPhase.startingSession,
          resuming: true,
          startedAt: DateTime.now(),
        ),
      );
    }
    AcpSessionKey? publishedKey;
    bool userIsHere() =>
        sameWorkspace() &&
        _isOnNativeAcpLaunch(
          launchGeneration,
          navigationGeneration,
          published: publishedKey,
        );
    final manager = ref.read(acpSessionManagerProvider);
    final stopwatch = Stopwatch()..start();
    DiagnosticsLogService.instance.info(
      'terminal_chat_bridge',
      'promote_started',
      fields: {'connectionId': session.connectionId, 'tool': tool.name},
    );

    final handedOff = Completer<void>();
    void handOff(AcpSessionKey key) {
      publishedKey = key;
      _handOffNativeAcpLaunch(session, key, launchGeneration: launchGeneration);
      if (!handedOff.isCompleted) handedOff.complete();
    }

    final settle = _nativeAcpLaunchSettler();
    final hasProviderSignIn = acpTerminalAuthCommandFor(providerId) != null;
    final providerLabel =
        _nativeProfileDisplayLabel(providerId, adapterLaunch.profile) ??
        acpBuiltinProviderForId(providerId)?.label ??
        tool.label;
    var providerCommandRequested = false;

    Future<AcpSessionLaunchResult> runPromote({
      List<AcpSessionKey> replace = const <AcpSessionKey>[],
    }) {
      providerCommandRequested = false;
      final chooseAuth = acpAuthenticationChooser(
        context,
        offerProviderCommand: hasProviderSignIn,
        onProviderCommand: () => providerCommandRequested = true,
      );
      return manager.promoteTerminalWindowToSession(
        hostId: session.hostId,
        connectionId: session.connectionId,
        windowId: windowId,
        providerId: providerId,
        cwd: cwd,
        confirmInstall: (request) async =>
            userIsHere() && await confirmAcpMonkeyMuxInstall(context, request),
        chooseAuthentication: chooseAuth,
        launchCommandOverride: adapterLaunch.override,
        providerLabelOverride: _nativeProfileDisplayLabel(
          providerId,
          adapterLaunch.profile,
        ),
        autoApprovePermissions: _startClisInYoloMode,
        replace: replace,
        onSessionPublished: handOff,
      );
    }

    try {
      final result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        launch: (replace) => runPromote(replace: replace),
        isCurrent: userIsHere,
      );
      if (result == null) {
        return;
      }
      if (publishedKey case final published?) {
        settle(published, result);
        DiagnosticsLogService.instance.info(
          'terminal_chat_bridge',
          'promote_completed',
          fields: {
            'connectionId': session.connectionId,
            'tool': tool.name,
            'durationMs': stopwatch.elapsedMilliseconds,
            'started': result is AcpSessionLaunchStarted,
          },
        );
        return;
      }
      if (!mounted) return;
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          if (userIsHere()) _openNativeAcpSession(key);
          DiagnosticsLogService.instance.info(
            'terminal_chat_bridge',
            'promote_completed',
            fields: {
              'connectionId': session.connectionId,
              'tool': tool.name,
              'durationMs': stopwatch.elapsedMilliseconds,
              'started': true,
            },
          );
        case AcpSessionLaunchFailed(:final error):
          DiagnosticsLogService.instance.warning(
            'terminal_chat_bridge',
            'promote_failed',
            fields: {
              'connectionId': session.connectionId,
              'tool': tool.name,
              'durationMs': stopwatch.elapsedMilliseconds,
              'errorKind': error.kind.name,
            },
          );
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                providerCommandRequested
                    ? 'Sign in to $providerLabel and try again.'
                    : error.message,
              ),
            ),
          );
        case AcpSessionLaunchBlocked():
          _showNativeAcpLaunchBlocked(providerLabel);
      }
    } finally {
      // One that never took the screen has no move of its own to end.
      if (navigationGeneration != requestedGeneration) {
        _nativeAcpPendingNavigationGenerations.remove(navigationGeneration);
      }
      _finishNativeAcpLaunch(session, launchGeneration);
      await _retryPendingNativeAcpCloseRecovery();
    }
  }

  Future<void> _demoteNativeAcpWindowToTerminal(
    SshSession session,
    TmuxWindow window, {
    AcpSessionState? nativeSession,
  }) async {
    final sessionName = _tmuxSessionName ?? session.remoteMuxSessionName;
    final windowId = window.id?.trim();
    final bridgeId = window.nativeAcpBridgeId?.trim();
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        sessionName == null ||
        sessionName.trim().isEmpty ||
        windowId == null ||
        windowId.isEmpty ||
        bridgeId == null ||
        bridgeId.isEmpty) {
      return;
    }
    final manager = ref.read(acpSessionManagerProvider);
    final trackedSession =
        nativeSession ??
        manager.state.sessions
            .where(
              (candidate) =>
                  candidate.key.hostId == session.hostId &&
                  candidate.key.bridgeId == bridgeId,
            )
            .firstOrNull;
    final eligibility = evaluateTerminalDemoteEligibility(
      window: window,
      session: trackedSession,
      isMonkeyMux: true,
      serverSupportsPromoteDemote: _monkeyMuxService
          .supportsWindowPromoteDemote(session, sessionName.trim()),
    );
    if (!eligibility.canDemote) {
      if (mounted && eligibility.disabledReason != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(eligibility.disabledReason!)));
      }
      return;
    }

    final stopwatch = Stopwatch()..start();
    DiagnosticsLogService.instance.info(
      'terminal_chat_bridge',
      'demote_started',
      fields: {
        'connectionId': session.connectionId,
        'tool': eligibility.tool?.name,
      },
    );
    final closingKeys = manager.state.sessions
        .where(
          (candidate) =>
              candidate.key.hostId == session.hostId &&
              candidate.key.bridgeId == bridgeId,
        )
        .map((candidate) => candidate.key)
        .toList(growable: false);
    final keepOpen = manager.closingMuxWindow(
      hostId: session.hostId,
      bridgeId: bridgeId,
    );
    final navigationGeneration = _nativeAcpNavigationGeneration;
    final TmuxWindow? demoted;
    try {
      demoted = await _monkeyMuxService.demoteAcpWindowToTerminal(
        session,
        sessionName.trim(),
        windowId: windowId,
        agentTool: eligibility.wireToolId,
        agentSessionId: eligibility.acpSessionId ?? eligibility.sessionId,
        startInYoloMode: _startClisInYoloMode,
      );
    } on Object catch (error) {
      keepOpen();
      DiagnosticsLogService.instance.warning(
        'terminal_chat_bridge',
        'demote_failed',
        fields: {
          'connectionId': session.connectionId,
          'tool': eligibility.tool?.name,
          'durationMs': stopwatch.elapsedMilliseconds,
          'errorType': error.runtimeType,
        },
      );
      if (mounted) {
        final message = error is MonkeyMuxAcpBridgeException
            ? error.message
            : 'Unable to drop this chat to a terminal. Try again.';
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
      return;
    }

    await manager.releaseSessionsForClosingMuxWindow(
      hostId: session.hostId,
      bridgeId: bridgeId,
    );
    for (final key in closingKeys) {
      _nativeAcpScrollStates.remove(key.value);
    }
    bool stillViewing() =>
        mounted &&
        identical(session, _activeSession()) &&
        _activeNativeAcpSessionKey?.bridgeId == bridgeId &&
        navigationGeneration == _nativeAcpNavigationGeneration;
    if (stillViewing()) {
      // Select the demoted terminal before resuming its parser so the first
      // replay comes from the correct window.
      if (demoted != null && !demoted.isNativeAcp && !demoted.isActive) {
        try {
          await _switchTmuxWindow(session, demoted.index, windowId: windowId);
        } on Object catch (error) {
          if (error is! Exception && !isExpectedSshOperationError(error)) {
            rethrow;
          }
          if (stillViewing()) {
            _showTmuxActionFailure(
              error,
              TmuxSwitchWindowAction(demoted.index),
            );
          }
        }
      }
      if (stillViewing()) _selectTerminalViewport();
    }
    DiagnosticsLogService.instance.info(
      'terminal_chat_bridge',
      'demote_completed',
      fields: {
        'connectionId': session.connectionId,
        'tool': eligibility.tool?.name,
        'durationMs': stopwatch.elapsedMilliseconds,
      },
    );
  }

  void _showTmuxActionFailure(Object error, TmuxNavigatorAction action) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tmuxActionFailureMessage(error, action))),
    );
  }

  Future<void> _handleMuxSessionEnded(
    SshSession session,
    String sessionName,
  ) async {
    await _muxSessionEndHolds.released(session.connectionId);
    if (!mounted ||
        _activeMuxBackend != RemoteMuxBackend.monkeyMux ||
        _connectionId != session.connectionId ||
        _tmuxSessionName != sessionName) {
      return;
    }
    _monkeyMuxReconnectSessionName = null;
    _monkeyMuxReconnectAttachPending = false;
    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'monkeymux_session_disconnect',
      fields: {'connectionId': session.connectionId},
    );
    await _disconnect();
  }

  Future<bool> _isClosingLastMonkeyMuxWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
  }) async {
    if (_activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      return false;
    }
    try {
      final knownWindows = _tmuxBarKey.currentState?.currentWindowsSnapshot;
      final windows = knownWindows != null && knownWindows.isNotEmpty
          ? knownWindows
          : await _activeRemoteMultiplexerService.listWindows(
              session,
              sessionName,
              extraFlags: _activeTmuxExtraFlags,
            );
      return windows.length == 1 &&
          (windowId != null
              ? windows.single.id == windowId
              : windows.single.index == windowIndex);
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'monkeymux_last_window_check_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return false;
    }
  }

  /// Switches to a different tmux window via exec channel.
  ///
  /// Uses an exec channel (not the interactive shell) because
  /// `tmux select-window` is a server operation — the tmux server
  /// notifies all attached clients of the change. Writing to the PTY
  /// would inject the command as input to whatever program is running.
  Future<void> _switchTmuxWindow(
    SshSession session,
    int windowIndex, {
    String? windowId,
    bool forceVisibleTmux = false,
    bool deferPostSwitchExec = true,
  }) async {
    final sessionName = _tmuxSessionName;
    if (sessionName == null) return;
    _muxWindowChangeGeneration++;

    // Input still held back belongs to the window it was typed in.
    final heldInput = _terminalEnterPacer?.idle;
    if (heldInput != null) await heldInput;
    if (!mounted) return;
    final backend = _activeTerminalConnectionBackend(session);
    final targetWindowId = windowId != null && isValidTmuxWindowId(windowId)
        ? windowId
        : null;
    final targetWindow = _resolveTmuxWindowByTarget(
      windowIndex,
      windowId: targetWindowId,
    );
    if (backend.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      session
        ..clearTerminalProgress()
        ..synchronizeProgramStatus(null);
    }
    final activeWindowEventsBeforeSelect = _monkeyMuxActiveWindowChangeEvents;
    if (targetWindowId == null) {
      await backend.selectWindow(
        windowIndex,
        clientImageSignatures: _terminal.heldImageSignatures(),
      );
    } else {
      await backend.selectWindow(
        windowIndex,
        windowId: targetWindowId,
        clientImageSignatures: _terminal.heldImageSignatures(),
      );
    }
    if (!mounted) return;
    // Continue verifies the foreground again itself. Skip the background
    // reattach, which can write host flags into a login shell.
    if (_continuationTarget != null) return;
    final activeTool =
        targetWindow?.foregroundAgentTool ?? targetWindow?.agentTool;
    if (activeTool != null) {
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logAgentLaunchUsed(
              tool: activeTool.name,
              usedSessionHistory: false,
              usesMux: true,
            ),
      );
    }
    if (backend.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      // The server broadcasts active_window_changed before it acknowledges the
      // select, and that event already prepared the terminal, refreshed its
      // theme and queried the pane context for this window. Repeating it here
      // restarts the settle timers and sends another context request.
      final activeWindowEventHandled =
          _monkeyMuxActiveWindowChangeEvents !=
              activeWindowEventsBeforeSelect &&
          _activeTmuxWindowMatches(windowIndex, windowId: targetWindowId);
      if (!activeWindowEventHandled) {
        _prepareTerminalForMuxWindowChange(clearTerminalProgress: false);
        _refreshTerminalAfterMonkeyMuxWindowChange(session);
        _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
          session: session,
          sessionName: sessionName,
          reason: 'monkeymux_window_switched',
        );
        _refreshMuxPaneContextAfterWindowStateChange(
          session,
          sessionName,
          force: true,
        );
      }
      unawaited(
        _reattachTmuxAfterWindowChangeInBackground(
          session,
          sessionName,
          forceVisibleTmux: forceVisibleTmux,
          deferUntilAfterRedraw: deferPostSwitchExec,
        ),
      );
      return;
    }
    _prepareTerminalForMuxWindowChange();
    if (deferPostSwitchExec) {
      _lastMuxWindowChangeAt = DateTime.now();
      _tmuxService.deferExecsForRedraw(
        session,
        _tmuxPostWindowSwitchExecQuietPeriod,
      );
      unawaited(
        _tmuxService.refreshForegroundClients(
          session,
          sessionName,
          extraFlags: _activeTmuxExtraFlags,
        ),
      );
      if (_tmuxWindowLooksLikeAltBufferTarget(targetWindow)) {
        _refreshTerminalThemeReportsForTui(
          session.terminalTheme ?? _resolveEffectiveTerminalTheme(),
          includeThemeModeReport: false,
          reason: 'tmux_window_switched_immediate_focus',
        );
      }
    }
    // The foreground-client check is a heavy exec shell script that walks this
    // SSH session's process tree to correlate it with tmux's clients (to detect
    // a detached window); it can't run over the control channel and used to block
    // the switch for a few hundred milliseconds. Run it in the background and
    // only resync the size if it actually reattaches.
    _scheduleTerminalSizeRefresh();
    _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
      session: session,
      sessionName: sessionName,
      reason: 'tmux_window_switched',
    );
    unawaited(
      _reattachTmuxAfterWindowChangeInBackground(
        session,
        sessionName,
        forceVisibleTmux: forceVisibleTmux,
        deferUntilAfterRedraw: deferPostSwitchExec,
      ),
    );
  }

  /// Offers to remove the worktree a preset launch created for [closed],
  /// unless another window still uses it.
  ///
  /// When [sessionEnding] is true the closed window was the session's last,
  /// and this runs before the session's end disconnects.
  Future<void> _offerClosedWindowWorktreeRemoval(
    SshSession session,
    TmuxWindow? closed, {
    bool sessionEnding = false,
  }) async {
    final sessionName = _tmuxSessionName;
    if (closed == null || !mounted) return;
    if (sessionName == null && !sessionEnding) return;
    final mux = _activeRemoteMultiplexerService;
    final extraFlags = _activeTmuxExtraFlags;
    await offerAgentWorktreeRemoval(
      context: context,
      ref: ref,
      session: session,
      closedWindowDirectory: closed.currentPath,
      remainingWindowDirectories: sessionEnding
          ? const <String?>[]
          : [
              for (final window
                  in _currentTmuxWindowsSnapshot ?? <TmuxWindow>[])
                if (closed.id != null
                    ? window.id != closed.id
                    : window.index != closed.index) ...[
                  window.currentPath,
                  ...window.effectiveWorktreePaths,
                ],
            ],
      liveWindowDirectories: sessionEnding || sessionName == null
          ? null
          : () async => [
              for (final window in await mux.listWindows(
                session,
                sessionName,
                extraFlags: extraFlags,
              )) ...[window.currentPath, ...window.effectiveWorktreePaths],
            ],
    );
  }

  bool _activeTmuxWindowMatches(int windowIndex, {String? windowId}) {
    final active = _currentTmuxWindowsSnapshot
        ?.where((window) => window.isActive)
        .firstOrNull;
    if (active == null) return false;
    return windowId != null
        ? active.id == windowId
        : active.index == windowIndex;
  }

  TmuxWindow? _resolveTmuxWindowByTarget(int windowIndex, {String? windowId}) {
    final windows = _currentTmuxWindowsSnapshot;
    if (windows == null) {
      return null;
    }
    if (windowId != null) {
      return windows.where((window) => window.id == windowId).firstOrNull;
    }
    return windows.where((window) => window.index == windowIndex).firstOrNull;
  }

  bool _tmuxWindowLooksLikeAltBufferTarget(TmuxWindow? window) {
    if (window == null) {
      return false;
    }
    return window.foregroundAgentTool != null ||
        window.agentTool != null ||
        (window.terminalReportsMouseWheel ?? false);
  }

  /// Runs the post-window-change tmux reattach recovery without blocking the
  /// switch. tmux already redrew the selected window; this only matters for the
  /// uncommon case where the visible terminal has dropped out of tmux.
  Future<void> _reattachTmuxAfterWindowChangeInBackground(
    SshSession session,
    String sessionName, {
    bool forceVisibleTmux = false,
    bool deferUntilAfterRedraw = true,
  }) async {
    if (deferUntilAfterRedraw && !forceVisibleTmux) {
      final quietPeriod = _remainingMuxWindowSwitchQuietPeriod();
      if (quietPeriod > Duration.zero) {
        await Future<void>.delayed(quietPeriod);
      }
      if (!mounted ||
          _connectionId != session.connectionId ||
          _tmuxSessionName != sessionName) {
        return;
      }
    }
    // Native windows can open before the new shell does. The watcher may
    // still be on the outgoing helper, so leave reattachment to upgrade
    // recovery instead of closing the shell that's taking over.
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        _hasPendingMonkeyMuxServerReplacement(session, sessionName)) {
      return;
    }
    await _reattachTmuxIfNeeded(
      session,
      sessionName,
      forceVisibleTmux: forceVisibleTmux,
    );
    if (!mounted || _connectionId != session.connectionId) {
      return;
    }
    _scheduleTerminalSizeRefresh();
  }

  Future<String?> _resolveAgentExecutableForLaunch(
    SshSession session,
    AgentLaunchTool tool,
  ) async {
    if (!tool.needsExecutableProbe) return null;
    try {
      final executable = await _tmuxService.resolveAgentToolExecutable(
        session,
        tool,
      );
      return executable == tool.commandName ? null : executable;
    } on Object {
      return null;
    }
  }

  /// Creates a new tmux window via exec channel, then reattaches the visible
  /// terminal if tmux is no longer in the foreground there.
  ///
  /// Uses explicit session-resume directories first, then the host's configured
  /// directory. The session launch directory and active pane are fallbacks for
  /// hosts without a configured directory.
  Future<void> _createTmuxWindow(
    SshSession session, {
    String? command,
    String? name,
    String? workingDirectory,
    AgentLaunchTool? agentTool,
  }) async {
    final sessionName = _tmuxSessionName;
    if (sessionName == null) return;
    // The server may select the new window during the request, so a snippet
    // key sequence stops before it, not after (see _switchTmuxWindow).
    _muxWindowChangeGeneration++;

    final heldInput = _terminalEnterPacer?.idle;
    if (heldInput != null) await heldInput;
    final backend = _activeTerminalConnectionBackend(session);
    final configuredWorkingDirectory = _configuredRemoteMuxWorkingDirectory(
      backend: backend.remoteMuxBackend ?? _activeMuxBackend,
      sessionName: sessionName,
    );
    var resolvedWorkingDirectory = resolveTmuxWindowWorkingDirectory(
      explicitWorkingDirectory: workingDirectory,
      configuredWorkingDirectory: configuredWorkingDirectory,
      launchWorkingDirectory: _tmuxLaunchWorkingDirectory,
    );
    String? currentPaneWorkingDirectory;
    if (resolvedWorkingDirectory == null) {
      currentPaneWorkingDirectory = await backend.currentPanePath();
    }
    if (!mounted) return;
    resolvedWorkingDirectory ??= resolveTmuxWindowWorkingDirectory(
      currentPaneWorkingDirectory: currentPaneWorkingDirectory,
      observedWorkingDirectory: _tmuxWorkingDirectory ?? _workingDirectoryPath,
    );
    if (backend.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      await _syncActiveMonkeyMuxTerminalSize(
        session,
        refreshVisibleTerminal: true,
      );
      if (!mounted) return;
    }
    final tool = agentTool ?? agentLaunchToolForCommandText(command);
    await backend.createWindow(
      command: command,
      name: name,
      workingDirectory: resolvedWorkingDirectory,
    );
    if (!mounted) return;
    if (tool != null) {
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logAgentLaunchUsed(
              tool: tool.name,
              usedSessionHistory: false,
              usesMux: true,
            ),
      );
    }
    _prepareTerminalForMuxWindowChange(
      workingDirectory: resolvedWorkingDirectory,
      clearTerminalProgress:
          backend.remoteMuxBackend != RemoteMuxBackend.monkeyMux,
    );
    if (backend.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      _refreshTerminalAfterMonkeyMuxWindowChange(session);
    } else {
      // tmux draws the new window on its own; resync the size and run the
      // foreground-client reattach check in the background instead of blocking
      // the create on its exec round-trip (see _switchTmuxWindow).
      _scheduleTerminalSizeRefresh();
      unawaited(
        _reattachTmuxAfterWindowChangeInBackground(
          session,
          sessionName,
          deferUntilAfterRedraw: false,
        ),
      );
    }
    _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
      session: session,
      sessionName: sessionName,
      reason: 'tmux_window_created',
    );
  }

  /// Closes a tmux window via exec channel.
  Future<void> _closeTmuxWindow(
    SshSession session,
    int windowIndex, {
    String? windowId,
    bool preserveMuxSession = false,
    Future<void> Function()? beforeSessionEnds,
  }) async {
    final sessionName = _tmuxSessionName;
    if (sessionName == null) return;
    // Closing the active window selects another one on the server during the
    // request, so a snippet key sequence stops before it, not after.
    _muxWindowChangeGeneration++;

    final heldInput = _terminalEnterPacer?.idle;
    if (heldInput != null) await heldInput;
    final closesLastMonkeyMuxWindow =
        !preserveMuxSession &&
        await _isClosingLastMonkeyMuxWindow(
          session,
          sessionName,
          windowIndex,
          windowId: windowId,
        );
    // The session ends with this window, and ending it disconnects, so
    // anything that still needs the connection runs first. Every observer of
    // the session (this window bar, and the home badge beneath a terminal
    // opened from it) sees the empty window list before the close returns;
    // the hold keeps their session-end handling waiting until then.
    final releaseSessionEnd =
        closesLastMonkeyMuxWindow && beforeSessionEnds != null
        ? _muxSessionEndHolds.hold(session.connectionId)
        : () {};

    Future<void> endSession() async {
      try {
        await beforeSessionEnds?.call();
      } finally {
        releaseSessionEnd();
      }
      await _handleMuxSessionEnded(session, sessionName);
    }

    try {
      try {
        await _activeTerminalConnectionBackend(session)
            .killWindow(windowIndex, windowId: windowId);
      } on Object catch (error) {
        if (error is! Exception && !isExpectedSshOperationError(error)) {
          rethrow;
        }
        if (closesLastMonkeyMuxWindow &&
            _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
            isExpectedMonkeyMuxFinalCloseError(error)) {
          DiagnosticsLogService.instance.info(
            'tmux.ui',
            'monkeymux_final_close_control_closed',
            fields: {
              'connectionId': session.connectionId,
              'errorType': error.runtimeType,
            },
          );
          await endSession();
          return;
        }
        rethrow;
      }
      if (closesLastMonkeyMuxWindow) {
        await endSession();
        return;
      }
    } finally {
      releaseSessionEnd();
    }
    final isMonkeyMux = _activeMuxBackend == RemoteMuxBackend.monkeyMux;
    _prepareTerminalForMuxWindowChange(clearTerminalProgress: !isMonkeyMux);
    if (isMonkeyMux) {
      _refreshTerminalAfterMonkeyMuxWindowChange(session);
    } else {
      _scheduleTerminalSizeRefresh();
    }
    _scheduleTmuxTerminalThemeRefreshAfterWindowStateChange(
      session: session,
      sessionName: sessionName,
      reason: 'tmux_window_closed',
    );
  }

  void _syncTerminalProgressFromActiveMonkeyMuxWindow(
    SshSession session,
    Iterable<TmuxWindow> windows,
  ) {
    final activeWindow = activeTmuxWindow(windows);
    session
      ..synchronizeTerminalProgress(activeWindow?.terminalProgress)
      ..synchronizeProgramStatus(
        activeWindow?.programStatus,
        reporter: activeWindow?.programStatusReporter ?? false,
      );
  }

  void _prepareTerminalForMuxWindowChange({
    String? workingDirectory,
    bool clearTerminalProgress = true,
  }) {
    _muxWindowChangeGeneration++;
    if (clearTerminalProgress) {
      _observedSession
        ?..clearTerminalProgress()
        ..synchronizeProgramStatus(null);
    }
    _terminalTextInputController.resetImeCompletions();
    _terminalViewKey.currentState?.resetWheelScrollCalibration(
      forgetEstimate: true,
    );
    _clearTerminalFollowPauseForMuxWindowChange();
    _tmuxWorkingDirectory = workingDirectory;
    _tmuxCurrentCommand = null;
    _shellCompletionTmuxContextRefreshedAt = null;
    _probeAndForceMuxWindowRefresh();
  }

  Duration _remainingMuxWindowSwitchQuietPeriod() {
    final changedAt = _lastMuxWindowChangeAt;
    if (changedAt == null) {
      return Duration.zero;
    }
    final elapsed = DateTime.now().difference(changedAt);
    if (elapsed >= _tmuxPostWindowSwitchExecQuietPeriod) {
      return Duration.zero;
    }
    return _tmuxPostWindowSwitchExecQuietPeriod - elapsed;
  }

  /// Diagnoses and papers over a window-switch refresh that fails to repaint.
  ///
  /// A multiplexer window switch delivers the new window's redraw over the
  /// shell/control channel. In rare, timing-dependent cases the redraw lands in
  /// the terminal buffer but no frame is produced, so the view keeps showing the
  /// previous window until the next output or a resize forces a repaint.
  ///
  /// This captures a baseline of the live render object's paint/change counters,
  /// then a beat later logs the deltas (a frozen frame shows changes advancing
  /// while paints do not) and forces a full repaint as a safety net. A second,
  /// later force catches a redraw that arrives after the first check.
  void _probeAndForceMuxWindowRefresh() {
    final connectionId = _connectionId;
    if (connectionId == null) {
      return;
    }
    final viewState = _terminalViewKey.currentState;
    final baselinePaints = viewState?.terminalPaintCount;
    final baselineChanges = viewState?.terminalChangeCount;

    _muxWindowRefreshProbeTimer?.cancel();
    _muxWindowRefreshProbeTimer = Timer(_muxWindowRefreshProbeDelay, () {
      _muxWindowRefreshProbeTimer = null;
      if (!mounted || _connectionId != connectionId) {
        return;
      }
      final state = _terminalViewKey.currentState;
      DiagnosticsLogService.instance.debug(
        'terminal.refresh',
        'mux_window_refresh_probe',
        fields: {
          'connectionId': connectionId,
          'paintsDelta': _counterDelta(
            baselinePaints,
            state?.terminalPaintCount,
          ),
          'changesDelta': _counterDelta(
            baselineChanges,
            state?.terminalChangeCount,
          ),
        },
      );
      // Read the natural counters above before forcing a paint so the probe
      // reflects whether the switch repainted on its own.
      state?.forceFullRepaint();
      WidgetsBinding.instance.ensureVisualUpdate();
    });

    _muxWindowRefreshSafetyNetTimer?.cancel();
    _muxWindowRefreshSafetyNetTimer = Timer(
      _muxWindowRefreshSafetyNetDelay,
      () {
        _muxWindowRefreshSafetyNetTimer = null;
        if (!mounted || _connectionId != connectionId) {
          return;
        }
        _terminalViewKey.currentState?.forceFullRepaint();
        WidgetsBinding.instance.ensureVisualUpdate();
      },
    );
  }

  static int? _counterDelta(int? baseline, int? current) =>
      (baseline == null || current == null) ? null : current - baseline;

  void _clearTerminalFollowPauseForMuxWindowChange() {
    var shouldRefreshFollowState = false;
    if (_terminalOutputPauseTouchPointers.isNotEmpty) {
      _terminalOutputPauseTouchPointers.clear();
      shouldRefreshFollowState = true;
    }
    if (_isNativeSelectionMode) {
      _exitNativeSelectionMode();
      shouldRefreshFollowState = true;
    } else if (_terminalController.selection != null) {
      _terminalController.clearSelection();
      shouldRefreshFollowState = true;
    }
    if (!shouldRefreshFollowState) {
      return;
    }
    _syncTerminalLiveOutputAutoScroll();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _reattachTmuxIfNeeded(
    SshSession session,
    String sessionName, {
    bool forceVisibleTmux = false,
  }) async {
    final mux = _activeRemoteMultiplexerService;
    if (!forceVisibleTmux && mux.isExecChannelCoolingDown(session)) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'reattach_foreground_check_deferred',
        fields: {'connectionId': session.connectionId},
      );
      return;
    }
    var hasForegroundClient = false;
    try {
      hasForegroundClient = await mux.hasForegroundClientOrThrow(
        session,
        sessionName,
        extraFlags: _activeTmuxExtraFlags,
      );
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      if (!forceVisibleTmux) {
        DiagnosticsLogService.instance.warning(
          'tmux.ui',
          'reattach_foreground_check_failed',
          fields: {
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
        return;
      }
      hasForegroundClient = false;
    }
    if (!mounted || hasForegroundClient) {
      DiagnosticsLogService.instance.info(
        'tmux.ui',
        'reattach_not_needed',
        fields: {
          'connectionId': session.connectionId,
          'hasForegroundClient': hasForegroundClient,
        },
      );
      return;
    }

    final canReattachInCurrentShell = shouldReattachTmuxAfterWindowAction(
      hasForegroundClient: hasForegroundClient,
      shellStatus: _shellStatus,
    );
    final shouldReopenLostMonkeyMux = shouldReopenLostMonkeyMuxAttach(
      backend: _activeMuxBackend,
      attachEstablished: _monkeyMuxAttachEstablished,
      hasForegroundClient: hasForegroundClient,
    );
    if (!canReattachInCurrentShell &&
        !forceVisibleTmux &&
        !shouldReopenLostMonkeyMux) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'tmux updated $sessionName, but this terminal is not safely at '
            'a shell prompt.',
          ),
        ),
      );
      DiagnosticsLogService.instance.warning(
        'tmux.ui',
        'reattach_skipped_shell_not_prompt',
        fields: {'connectionId': session.connectionId},
      );
      return;
    }

    if (forceVisibleTmux && !canReattachInCurrentShell) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Opening tmux alert interrupted the running shell command.',
          ),
        ),
      );
    }

    final host = _host;
    late final String reattachCommand;
    var reattachBackend = RemoteMuxBackend.tmux;
    OrchestratorMcpHandshakeLease? orchestratorLease;
    if (host == null) {
      reattachCommand = buildTmuxCommand(sessionName: sessionName);
    } else {
      final attachCommand = await _buildRemoteMuxAttachCommand(
        session,
        host,
        sessionName,
        preferredBackend: _activeMuxBackend,
        existingOnly: true,
      );
      if (attachCommand == null) {
        return;
      }
      _activeMuxBackend = attachCommand.backend;
      reattachBackend = attachCommand.backend;
      reattachCommand = attachCommand.command;
      orchestratorLease = attachCommand.orchestratorLease;
    }
    final shouldRunMonkeyMuxAttachDirectly =
        reattachBackend == RemoteMuxBackend.monkeyMux &&
        (session.remoteIsWindows || shouldReopenLostMonkeyMux);
    final mustReopenShell =
        shouldRunMonkeyMuxAttachDirectly ||
        (forceVisibleTmux && !canReattachInCurrentShell);
    final requestPty =
        !shouldRunMonkeyMuxAttachDirectly || !session.remoteIsWindows;
    final SSHSession? shell;
    try {
      shell = mustReopenShell
          ? await _reopenShellForVisibleTmux(
              session,
              command: shouldRunMonkeyMuxAttachDirectly
                  ? reattachCommand
                  : null,
              requestPty: requestPty,
            )
          : _shell;
    } on Object {
      if (shouldRunMonkeyMuxAttachDirectly) {
        orchestratorLease?.complete();
      } else {
        orchestratorLease?.cancel();
      }
      rethrow;
    }
    if (shell == null) {
      if (shouldRunMonkeyMuxAttachDirectly) {
        orchestratorLease?.complete();
      } else {
        orchestratorLease?.cancel();
      }
      return;
    }
    if (!mounted || _connectionId != session.connectionId) {
      if (shouldRunMonkeyMuxAttachDirectly) {
        orchestratorLease?.complete();
      } else {
        orchestratorLease?.cancel();
      }
      return;
    }

    _trackPendingOrchestratorAttach(session, sessionName, orchestratorLease);
    if (!shouldRunMonkeyMuxAttachDirectly) {
      session.writeToShell(formatAutoConnectCommandForShell(reattachCommand));
    }
    if (reattachBackend == RemoteMuxBackend.monkeyMux &&
        orchestratorLease != null &&
        _tmuxForegroundVerificationTimer == null) {
      _startTmuxForegroundVerification(session, sessionName);
    }
    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'reattach_command_sent',
      fields: {
        'connectionId': session.connectionId,
        'requestedPty': requestPty,
        'directMonkeyMuxAttach': shouldRunMonkeyMuxAttachDirectly,
      },
    );
    final pendingReplacement = _pendingMonkeyMuxServerReplacement;
    if (reattachBackend == RemoteMuxBackend.monkeyMux &&
        pendingReplacement != null &&
        pendingReplacement.connectionId == session.connectionId &&
        pendingReplacement.sessionName == sessionName) {
      _startMonkeyMuxServerReplacementRecovery(session, pendingReplacement);
    }
  }

  Future<SSHSession?> _reopenShellForVisibleTmux(
    SshSession session, {
    String? command,
    bool requestPty = true,
  }) async {
    bool stillOwnsSession() => mounted && identical(session, _activeSession());

    final previousShell = _shell;
    var removedTerminalListener = false;
    var closedExistingShell = false;

    unawaited(_releaseShellStreams());

    final viewportCellSize = _localTerminalViewportCellSize();
    final viewportPixelSize = _localTerminalViewportPixelSize();
    final pty = SSHPtyConfig(
      width: viewportCellSize.columns,
      height: viewportCellSize.rows,
      pixelWidth: viewportPixelSize?.width ?? 0,
      pixelHeight: viewportPixelSize?.height ?? 0,
    );

    final SSHSession shell;
    _isReopeningShell = true;
    try {
      _terminal.removeListener(_onTerminalStateChanged);
      removedTerminalListener = true;
      _shell = null;

      await session.closeShell(waitForStreams: false);
      closedExistingShell = true;
      if (!stillOwnsSession()) {
        return null;
      }

      _applyTerminalThemeToSession(
        _resolveEffectiveTerminalTheme(),
        session: session,
        reason: 'reopen_shell',
      );
      shell = await session.getShell(
        pty: pty,
        requestPty: requestPty,
        command: command,
        returnToLoginShell: command != null,
      );
      if (!stillOwnsSession()) {
        return null;
      }
      final terminal = session.terminal;
      if (terminal == null) {
        return null;
      }

      _terminal = terminal;
      _terminalVisibility.show(_terminal, session);
      _terminalHyperlinkTracker = session.terminalHyperlinkTracker;
      _isUsingAltBuffer = _terminal.isUsingAltBuffer;
      _terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
      _lastObservedTerminalBufferRevision = _terminal.bufferRevision;
      _terminal.addListener(_onTerminalStateChanged);
      removedTerminalListener = false;
      _shell = shell;
      _wireTerminalCallbacks(session);
    } on Object {
      // Reopen failures are stale after this screen releases the session.
      if (!stillOwnsSession()) {
        return null;
      }
      if (removedTerminalListener) {
        _terminal.addListener(_onTerminalStateChanged);
      }
      if (!closedExistingShell) {
        _shell = previousShell;
      }
      rethrow;
    } finally {
      _isReopeningShell = false;
    }

    if (!stillOwnsSession()) {
      return null;
    }
    final sharedClipboardEnabled = await ref.read(
      sharedClipboardProvider.future,
    );
    if (!stillOwnsSession()) {
      return null;
    }
    final sharedClipboardLocalReadEnabled = await ref.read(
      sharedClipboardLocalReadProvider.future,
    );
    if (!stillOwnsSession()) {
      return null;
    }
    await _applySharedClipboardSetting(
      enabled: sharedClipboardEnabled,
      allowLocalClipboardRead: sharedClipboardLocalReadEnabled,
      session: session,
      waitForInitialSync: false,
    );
    if (!stillOwnsSession()) {
      return null;
    }
    if (mounted) {
      setState(() {
        _isUsingAltBuffer = _terminal.isUsingAltBuffer;
        _terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
      });
      if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
        _refreshTerminalAfterMonkeyMuxWindowChange(session);
      } else {
        _scheduleTerminalSizeRefresh();
      }
    }
    return shell;
  }

  void _handleTrackedConnectionStateChange(
    SshConnectionState? previous,
    SshConnectionState next,
  ) {
    final connectionId = _connectionId;
    if (connectionId == null) {
      _syncTerminalWakeLock(SshConnectionState.disconnected);
      return;
    }

    final previousState = previous ?? SshConnectionState.disconnected;
    final nextState = next;
    _syncTerminalWakeLock(nextState);
    if (previousState == nextState ||
        nextState != SshConnectionState.disconnected) {
      return;
    }

    final suppressAutomaticReconnect =
        _suppressNextAutomaticReconnectConnectionId == connectionId;
    _suppressNextAutomaticReconnectConnectionId = null;
    _adoptPromotedProject(_observedSession);
    _rememberMonkeyMuxReconnectTarget(_observedSession);
    _prepareTerminalForLostConnection(_observedSession);
    if (_wasBackgrounded) {
      if (_isConnecting) {
        _connectGeneration++;
        if (mounted) {
          setState(() => _isConnecting = false);
        } else {
          _isConnecting = false;
        }
      }
      _connectionLostWhileBackgrounded = !suppressAutomaticReconnect;
      return;
    }
    if (mounted &&
        !_isConnecting &&
        !suppressAutomaticReconnect &&
        (_sessionsNotifier?.wasLostWhileAway(connectionId) ?? false)) {
      unawaited(_reconnect(showProgressDialog: false));
      return;
    }
    if (_unconfirmedNotificationReuseConnectionId == connectionId &&
        !suppressAutomaticReconnect) {
      _unconfirmedNotificationReuseConnectionId = null;
      if (_isConnecting) {
        _connectionId = null;
        return;
      }
      if (!_retriedNotificationReconnect && mounted) {
        _retriedNotificationReconnect = true;
        DiagnosticsLogService.instance.info(
          'terminal',
          'notification_reused_session_reconnect',
          fields: {'connectionId': connectionId},
        );
        unawaited(_reconnect(showProgressDialog: false));
        return;
      }
    }
    if (!mounted) {
      return;
    }

    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    _terminalFocusNode.unfocus();
    _nativeComposerFocusController.dismissKeyboard();
    if (suppressAutomaticReconnect) {
      setState(() {
        _isConnecting = false;
        _error ??= 'Connection closed';
      });
      return;
    }

    DiagnosticsLogService.instance.info(
      'terminal',
      'disconnected_prompt_show',
      fields: {'connectionId': connectionId},
    );
    setState(() {
      _isConnecting = false;
      _error ??= 'Connection closed';
    });
  }

  /// Drops the shell stream subscriptions and the prompt IME reset timer.
  /// [awaitCancel] waits for the cancellations where a new shell must not
  /// race the old listeners.
  Future<void> _releaseShellStreams({bool awaitCancel = false}) async {
    final cancellations = [
      _doneSubscription?.cancel(),
      _shellCommandCompletedSubscription?.cancel(),
      _shellStdoutSubscription?.cancel(),
    ].nonNulls.toList();
    _doneSubscription = null;
    _shellCommandCompletedSubscription = null;
    _shellStdoutSubscription = null;
    _promptOutputImeResetTimer?.cancel();
    _promptOutputImeResetTimer = null;
    if (awaitCancel) {
      await Future.wait(cancellations);
    } else {
      cancellations.forEach(unawaited);
    }
  }

  /// Ends the attempts to reconnect, as nobody is waiting for them. Coming back
  /// to the app starts over.
  void _reconnectOnReturn() {
    _connectGeneration++;
    _connectionLostWhileBackgrounded = true;
    setState(() => _isConnecting = false);
  }

  int? get _connectionId => _currentConnectionId;

  /// Claims the connection for this screen. A lost one stays claimed while the
  /// screen brings it back, so that it does not also come back without a shell.
  set _connectionId(int? connectionId) {
    _currentConnectionId = connectionId;
    if (connectionId == null || connectionId == _claimedConnectionId) return;
    final release = _releaseConnectionClaim;
    _claimedConnectionId = connectionId;
    _releaseConnectionClaim = _openTerminals.add(connectionId);
    release?.call();
  }

  /// The user gave up on this terminal's connection, so it stays closed.
  void _dismissLostConnection() {
    if (_claimedConnectionId case final connectionId?) {
      _sessionsNotifier?.dismissLostConnection(connectionId);
    }
  }

  void _prepareTerminalForLostConnection(SshSession? session) {
    _preserveNativeTargetForReconnect();
    _nativeAcpWindowRequestGeneration++;
    _nativeAcpNavigationGeneration++;
    _nativeAcpLaunchGeneration++;
    _cancelNativeAcpWindowOpen(abandon: true);
    _nativeAcpLaunchState = null;
    _shell = null;
    unawaited(_releaseShellStreams());
    _stopSharedClipboardSync();
    _hideShellCompletionPopup();
    _clearOwnedTerminalCallbacks(dropHeldInput: true);
    _pathVerifier.disposeTerminalPathVerificationSftp();
    _sessionController.clearObservedSession(session: session);
    _keepsBarSpace = _keepsBarSpace || _isTmuxActive;
    _clearTmuxState();
    _detectedSensitiveKeyboardPrompt = false;
  }

  void _handleShellClosed() {
    final connectionId = _connectionId;
    final previousSession = _observedSession ?? _activeSession();
    _adoptPromotedProject(previousSession);
    _rememberMonkeyMuxReconnectTarget(previousSession);
    _preserveNativeTargetForReconnect();
    _nativeAcpWindowRequestGeneration++;
    _nativeAcpNavigationGeneration++;
    _nativeAcpLaunchGeneration++;
    _cancelNativeAcpWindowOpen(abandon: true);
    _shell = null;
    unawaited(_releaseShellStreams());
    _syncTerminalWakeLock(SshConnectionState.disconnected);
    if (!mounted) {
      if (connectionId != null) {
        unawaited(
          _cleanupUnexpectedDisconnect(
            connectionId,
            message: 'Connection closed',
          ),
        );
      }
      return;
    }
    // If the app is in the background, don't show the error screen
    // immediately — defer it so we can auto-reconnect on resume.
    if (_wasBackgrounded) {
      if (_isConnecting) {
        _connectGeneration++;
        setState(() => _isConnecting = false);
      }
      _connectionLostWhileBackgrounded = true;
    } else if (connectionId != null &&
        !_isConnecting &&
        (_sessionsNotifier?.isAway ?? false) &&
        (previousSession?.isTransportClosed ?? false)) {
      // The app is back, and the system had closed the socket meanwhile. The
      // cleanup below reports the lost connection, which then reconnects.
    } else if (connectionId != null &&
        _unconfirmedNotificationReuseConnectionId == connectionId &&
        !_retriedNotificationReconnect) {
      _unconfirmedNotificationReuseConnectionId = null;
      if (_isConnecting) {
        _connectionId = null;
        _stopSharedClipboardSync();
        _hideShellCompletionPopup();
        _clearOwnedTerminalCallbacks(dropHeldInput: true);
        _pathVerifier.disposeTerminalPathVerificationSftp();
        _sessionController.clearObservedSession();
        setState(() {
          _clearTmuxState();
          _nativeAcpLaunchState = null;
          _detectedSensitiveKeyboardPrompt = false;
        });
        return;
      }
      _retriedNotificationReconnect = true;
      DiagnosticsLogService.instance.info(
        'terminal',
        'notification_reused_shell_reconnect',
        fields: {'connectionId': connectionId},
      );
      unawaited(_reconnect(showProgressDialog: false));
      return;
    } else {
      _suppressNextAutomaticReconnectConnectionId = connectionId;
      setState(() {
        _clearTmuxState();
        _nativeAcpLaunchState = null;
        _detectedSensitiveKeyboardPrompt = false;
        _isConnecting = false;
        _error = 'Connection closed';
      });
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
      _terminalFocusNode.unfocus();
      _nativeComposerFocusController.dismissKeyboard();
    }
    // Clean up the session state regardless of background/foreground.
    if (connectionId != null) {
      unawaited(
        _cleanupUnexpectedDisconnect(
          connectionId,
          message: 'Connection closed',
        ),
      );
    }
  }

  /// Disconnects [connectionId] and drops its mux caches. These call sites
  /// can run after the screen is unmounted, when `ref` asserts, so they use
  /// the cached services. [_sessionsNotifier] is set before any connection id.
  Future<void> _disconnectConnection(int connectionId) =>
      disconnectAndClearMuxCaches(
        connectionId,
        tmuxService: _tmuxService,
        monkeyMuxService: _monkeyMuxService,
        sessions:
            _sessionsNotifier ?? ref.read(activeSessionsProvider.notifier),
      );

  Future<void> _cleanupUnexpectedDisconnect(
    int connectionId, {
    required String message,
  }) async {
    await _tmuxService.clearCache(connectionId);
    await _monkeyMuxService.clearCache(connectionId);
    await _sessionsNotifier?.handleUnexpectedDisconnect(
      connectionId,
      message: message,
    );
  }

  Future<void> _disconnect() async {
    _connectGeneration++;
    _dismissLostConnection();
    final connectionId = _connectionId;
    _connectionId = null;
    _unconfirmedNotificationReuseConnectionId = null;
    _sessionEndedCleanly = true;
    _clearAppThemeOverride();
    _cancelTerminalThemeRefreshTimers();
    _clearTmuxState();
    _sessionController.clearObservedSession();
    _pathVerifier.disposeTerminalPathVerificationSftp();
    _suppressNextAutomaticReconnectConnectionId = null;
    _syncTerminalWakeLock(SshConnectionState.disconnected);
    unawaited(_releaseShellStreams());
    _shell = null;
    if (connectionId != null) {
      await _disconnectConnection(connectionId);
    }
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  /// Offers the system rating sheet once the user is back on the home screen
  /// after real use of a healthy connection: one still live, or one they
  /// disconnected themselves. Never after a dropped connection or an error.
  /// Waiting out the pop transition also confirms they landed on home rather
  /// than another terminal.
  void _offerAppReviewAfterLeaving() {
    final reviewPrompt = ref.read(appReviewPromptServiceProvider);
    final router = GoRouter.maybeOf(context);
    final leftHealthySession =
        _sessionEndedCleanly || _sessionController.isOnLiveConnection;
    if (router == null ||
        !leftHealthySession ||
        !reviewPrompt.isQualifyingConnectedTime(
          _sessionController.connectedForegroundTime,
        )) {
      return;
    }
    unawaited(
      Future<void>.delayed(_appReviewAfterLeavingDelay, () async {
        if (!_isHomeTheOnlyRoute(router)) {
          return;
        }
        await reviewPrompt.maybeRequestReview();
      }),
    );
  }

  IncomingShareScope? get _shareHandoff => IncomingShareScope.forHost(
    context,
    widget.hostId,
    upload: false,
    shareId: widget.shareId,
  );

  /// Abandons the in-flight connection attempt for this terminal's host.
  void _cancelConnectionAttempt() {
    _forcedMonkeyMuxReloadRequest?.cancel();
    _forcedMonkeyMuxReloadRequest = null;
    if (_continuationTarget != null) {
      _connectionCancelled = true;
      _continuationToken.cancel();
      Navigator.of(context).pop();
      return;
    }
    _connectionCancelled = true;
    _dismissLostConnection();
    final token = _connectionAttempt;
    if (token != null) {
      token.cancel();
    } else if (mounted) {
      setState(() {
        _isConnecting = false;
        _error = 'Connection cancelled';
      });
    }
  }

  Future<void> _reconnect({bool showProgressDialog = true}) async {
    if (_isConnecting) {
      return;
    }
    // Capture the owner before releasing the old streams. If the share
    // expires during that await, never fall through to an ordinary connect.
    final handoff = showProgressDialog ? null : _shareHandoff;
    if (!showProgressDialog &&
        widget.shareId != null &&
        (handoff?.connect == null || handoff?.isCurrent?.call() != true)) {
      // The original destination no longer authorizes a fresh connection.
      // Leave the disconnected terminal open for an explicit Reconnect.
      if (mounted) setState(() => _error = 'Connection closed');
      return;
    }
    _pendingShareReconnect = handoff?.reconnect;
    // A share or a link stands for what it was opened for.
    _isAutomaticReconnect =
        !showProgressDialog &&
        widget.shareId == null &&
        !widget.openedFromShare &&
        !widget.openedFromLink;
    // The chat of a notification may still wait for its first window.
    if (!_isAutomaticReconnect ||
        _notificationChatTarget != _pendingInitialTarget) {
      _notificationChatTarget = null;
    }
    final generation = ++_connectGeneration;
    bool current() =>
        mounted && !_connectionCancelled && generation == _connectGeneration;
    _unconfirmedNotificationReuseConnectionId = null;
    _preserveNativeTargetForReconnect(fallbackToActive: true);
    final previousSession = _observedSession ?? _activeSession();
    _adoptPromotedProject(previousSession);
    _rememberMonkeyMuxReconnectTarget(previousSession);
    _nativeAcpWindowRequestGeneration++;
    _nativeAcpLaunchGeneration++;
    _cancelNativeAcpWindowOpen(abandon: true);
    _keepsBarSpace = _isAutomaticReconnect && (_isTmuxActive || _keepsBarSpace);
    if (mounted) {
      setState(() {
        _clearTmuxState();
        _nativeAcpLaunchState = null;
        _isConnecting = true;
        _connectionCancelled = false;
        _error = null;
      });
    } else {
      _clearTmuxState();
      _nativeAcpLaunchState = null;
      _isConnecting = true;
      _connectionCancelled = false;
      _error = null;
    }

    final previousConnectionId = _connectionId;
    _connectionId = null;
    // What stays on screen keeps its colors.
    if (!_isAutomaticReconnect) _clearAppThemeOverride();
    _sessionController.clearObservedSession();
    _pathVerifier.disposeTerminalPathVerificationSftp();
    _suppressNextAutomaticReconnectConnectionId = null;
    _syncTerminalWakeLock(SshConnectionState.disconnected);
    _connectionLostWhileBackgrounded = false;
    try {
      await _releaseShellStreams(awaitCancel: true);
      if (!current()) return;
      _shell = null;
      if (previousConnectionId != null) {
        await _disconnectConnection(previousConnectionId);
      }
      if (!current()) return;
      await _connect(
        forceNew: true,
        showProgressDialog: showProgressDialog,
        shareConnect: handoff?.connect,
        initialShareCurrent: handoff?.isCurrent,
        retryDelays: showProgressDialog || handoff != null
            ? const []
            : lostConnectionRetryDelays,
      );
    } finally {
      if (!mounted) {
        _isConnecting = false;
      }
    }
  }

  void _adoptPromotedProject(SshSession? session) {
    if (_selectedProject != null ||
        session?.project == null ||
        widget.openedFromShare ||
        widget.openedFromLink ||
        (widget.openedFromNotification &&
            (!_notificationTargetConfirmed ||
                _unconfirmedNotificationReuseConnectionId ==
                    session!.connectionId)) ||
        _continuationTarget != null) {
      return;
    }
    _selectedProject = _resumedProject(session!);
  }

  void _rememberMonkeyMuxReconnectTarget(SshSession? session) {
    final backend = _isTmuxActive
        ? _activeMuxBackend
        : session?.remoteMuxBackend;
    if (backend != RemoteMuxBackend.monkeyMux) {
      if (session != null) {
        _monkeyMuxReconnectSessionName = null;
        _monkeyMuxReconnectAttachPending = false;
      }
      return;
    }
    final sessionName = (_tmuxSessionName ?? session?.remoteMuxSessionName)
        ?.trim();
    if (sessionName == null || sessionName.isEmpty) {
      return;
    }
    _monkeyMuxReconnectSessionName = sessionName;
    DiagnosticsLogService.instance.info(
      'terminal',
      'monkeymux_reconnect_target_saved',
      fields: {'connectionId': session?.connectionId ?? _connectionId},
    );
  }

  @override
  void dispose() {
    _connectionAttempt?.cancel();
    if (_continuationTarget != null) _continuationToken.cancel();
    // A launch whose command may already be running is kept and checked,
    // never removed blind.
    _settleWorktreeLaunch(launched: true);
    _completePendingOrchestratorAttach();
    _nativeAcpWindowPreloader?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _terminalVisibility.dispose();
    _pasteUploadProgress.dispose();
    _creatingWorktree.dispose();
    _tmuxSidebarDragOffset.dispose();
    _pinchPreviewNotifier.dispose();
    _inlineUnderlinesNotifier.dispose();
    _terminalCommandStartAnchor?.dispose();
    _liveOutputAutoScrollNotifier.dispose();
    // Provider notifications must wait until the widget tree finishes unmounting.
    // The owner check preserves any replacement terminal's override.
    scheduleMicrotask(_clearAppThemeOverride);
    _sharedClipboardSubscription.close();
    _sharedClipboardLocalReadSubscription.close();
    _terminalWakeLockSubscription.close();
    _terminalThemeSettingsSubscription.close();
    _themeModeSubscription.close();
    _shellCompletionsSubscription.close();
    _muxSidebarExpandedSubscription.close();
    _showKeyboardToolbarSubscription.close();
    _acpHandoffSubscription.close();
    unawaited(_muxWindowStates.cancel());
    _agentUpdateCheckTimer?.cancel();
    _terminalIdleOfferTimer?.cancel();
    _terminalOutdatedRefreshTimer?.cancel();
    unawaited(_terminalInstalledVersionsSub?.cancel());

    _cancelTerminalThemeRefreshTimers();
    // Invalidate any queued native window open so it cannot start later.
    _nativeAcpWindowRequestGeneration++;
    _cancelNativeAcpWindowOpen(abandon: true);
    _releaseConnectionClaim?.call();
    _sessionController.dispose();
    _stopSharedClipboardSync();
    _stopTmuxForegroundVerification();
    _shellCompletionDebounceTimer?.cancel();
    _cancelMonkeyMuxServerReplacementRetry();
    _cancelMonkeyMuxRefreshAndResizeState();
    _muxWindowRefreshProbeTimer?.cancel();
    _muxWindowRefreshSafetyNetTimer?.cancel();
    _missingImageRequestTimer?.cancel();
    _missingImageRequestDeadlineTimer?.cancel();
    _pathVerifier.cancelPendingBatch();
    _terminalPathUnderlineScrollThrottleTimer?.cancel();
    _pathVerifier.disposeTerminalPathVerificationSftp();
    _clearOwnedTerminalCallbacks();
    _terminal.removeListener(_onTerminalStateChanged);
    _terminalController
      ..removeListener(_onSelectionChanged)
      ..dispose();
    _terminalScrollController
      ..removeListener(_handleTerminalScroll)
      ..dispose();
    _scrollbackSearch?.dispose();
    unawaited(_releaseShellStreams());
    _terminalFocusNode.dispose();
    _systemKeyboardVisibilityController.removeListener(
      _handleTerminalKeyboardVisibilityChanged,
    );
    _terminalTextInputController
      ..removeListener(_handleTerminalKeyboardVisibilityChanged)
      ..dispose();
    _cancelHiddenMuxBarArtifactsWatch();
    _deviceDebugController?.removeListener(_handleDeviceDebugStateChanged);
    _muxWindowsRevision.dispose();
    _activeLinkedArtifactsNotifier.dispose();
    _nativeChatActions.dispose();
    _titleChanges.dispose();
    _toolbarController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _terminalVisibility.lifecycleState = state;
    if (state == AppLifecycleState.resumed) _resumeDefaultNativeWindow();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _terminalFocusRestoreGeneration += 1;
      final shouldRestoreKeyboard = state == AppLifecycleState.paused
          ? _dismissTerminalKeyboardForAppBackground()
          : _shouldRestoreTerminalKeyboardAfterTemporaryDismissal;
      _restoreKeyboardAfterAppResume =
          _restoreKeyboardAfterAppResume || shouldRestoreKeyboard;
      _wasBackgrounded = true;
      if (_waitingConnectGeneration == _connectGeneration &&
          !_connectionCancelled) {
        _reconnectOnReturn();
      }
      _monkeyMuxResizeRedrawFollowUpTimer?.cancel();
      _monkeyMuxResizeRedrawFollowUpTimer = null;
      _stopSharedClipboardSync(leavingApp: true);
      _syncTerminalWakeLock();
    } else if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _nativeAcpWindowPreloader?.resume();
      // Android dismisses the IME when the app loses its window. Asking it
      // to show again from the first resumed callback can be ignored while the
      // old bottom inset remains, leaving a keyboard-sized blank region. Keep
      // the keyboard closed there while restoring terminal focus for hardware
      // input. iOS continues restoring both focus and the keyboard.
      final shouldRestoreTerminalFocus = _restoreKeyboardAfterAppResume;
      final shouldRestoreKeyboard =
          shouldRestoreTerminalFocus && !_isAndroidPlatform;
      _restoreKeyboardAfterAppResume = false;
      _wasBackgrounded = false;
      _resumePendingLeave();
      _syncTerminalWakeLock();
      final session = _observedSession;
      final isWindowsMonkeyMux = _isWindowsMonkeyMuxSession(session);
      final forceThemeRefresh =
          !isWindowsMonkeyMux || _terminalThemeRefreshRequiredAfterResume;
      _terminalThemeRefreshRequiredAfterResume = false;
      if (_isTmuxActive &&
          _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
          session != null) {
        _acknowledgeVisibleNativeAlerts(session, _terminalMuxWindows);
        if (isWindowsMonkeyMux) {
          _beginAppResumeTerminalMetricsSettle();
          _refreshTerminalAfterWindowsMonkeyMuxResume();
        } else {
          _refreshTerminalAfterMonkeyMuxWindowChange(session);
        }
      } else {
        _scheduleTerminalSizeRefresh();
      }
      if (session != null &&
          session.clipboardSharingEnabled &&
          _terminalVisibility.onstage) {
        unawaited(_startSharedClipboardSync(session));
      }
      if (_connectionLostWhileBackgrounded && mounted) {
        _connectionLostWhileBackgrounded = false;
        unawaited(_reconnect(showProgressDialog: false));
      } else if (session != null &&
          _activeNativeAcpSessionKey == null &&
          _nativeAcpLaunchState == null) {
        _handleTerminalThemeDependenciesChanged(
          forceRemoteRefresh: forceThemeRefresh,
          reason: 'app_resumed',
        );
      }
      if (shouldRestoreTerminalFocus) {
        _restoreTerminalFocus(forceShowSystemKeyboard: shouldRestoreKeyboard);
      }
    }
  }

  @override
  void didChangePlatformBrightness() {
    super.didChangePlatformBrightness();
    _handleTerminalThemeDependenciesChanged(
      forceRemoteRefresh: true,
      reason: 'platform_brightness_changed',
    );
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (_isSettlingTerminalMetricsAfterAppResume) {
      _scheduleAppResumeTerminalMetricsSettleEnd();
    }
    _scheduleTerminalSizeRefresh();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resumePendingLeave();
    final wasOnstage = _terminalVisibility.onstage;
    final isOnstage = TickerMode.valuesOf(context).enabled;
    // Covered by an opaque route, the terminal is off stage.
    _terminalVisibility.onstage = isOnstage;
    if (wasOnstage != isOnstage) {
      _syncTerminalWakeLock();
      if (!isOnstage) {
        _stopSharedClipboardSync();
      } else if (!_wasBackgrounded) {
        final session = _observedSession;
        if (session != null && session.clipboardSharingEnabled) {
          unawaited(_startSharedClipboardSync(session));
        }
      }
    }
    if (_defaultMuxWindow?.pending == true && _canOpenDefaultWindow) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _resumeDefaultNativeWindow(),
      );
    }
    // Reload theme when system brightness changes
    final brightness = _resolveTerminalThemeBrightness();
    final didBrightnessChange = _lastThemeDependencyBrightness != brightness;
    _lastThemeDependencyBrightness = brightness;
    if (_currentTheme == null) {
      return;
    }
    if (!didBrightnessChange) {
      return;
    }
    _handleTerminalThemeDependenciesChanged(
      forceRemoteRefresh: true,
      reason: 'dependencies_brightness_changed',
    );
  }

  List<Widget> _buildTerminalStatusChips(ThemeData theme) {
    final chipLabels = <({IconData icon, String label, String tooltip})>[
      if (formatRemoteMuxVersionLabel(_activeMuxBackend, _muxVersion)
          case final muxVersionLabel? when _isTmuxActive)
        (
          icon: Icons.window_outlined,
          label: muxVersionLabel,
          tooltip:
              'Detected ${_activeMuxBackend.label} version for the active '
              'remote multiplexer.',
        ),
      if (_workingDirectoryLabel case final workingDirectory?
          when workingDirectory.isNotEmpty)
        (
          icon: Icons.folder_outlined,
          label: workingDirectory,
          tooltip: 'Current working directory reported by the shell session.',
        ),
      if (describeTerminalShellStatus(_shellStatus, lastExitCode: _lastExitCode)
          case final shellStatusLabel? when shellStatusLabel.isNotEmpty)
        (
          icon: Icons.play_circle_outline,
          label: shellStatusLabel,
          tooltip:
              'Shell integration status for the current prompt or command.',
        ),
      if (_programStatus case final status?)
        (
          icon: Icons.monitor_heart_outlined,
          label: status.app == null
              ? status.label
              : '${status.app} · ${status.label}',
          tooltip: 'Status the running program reports to the terminal.',
        ),
      if (_isUsingAltBuffer)
        (
          icon: Icons.aspect_ratio,
          label: 'Alt buffer',
          tooltip: 'A full-screen terminal app is using the alternate screen buffer.',
        ),
      if (_describeMouseMode(_terminal.mouseMode, _terminal.mouseReportMode)
          case final mouseModeLabel? when mouseModeLabel.isNotEmpty)
        (
          icon: Icons.mouse_outlined,
          label: mouseModeLabel,
          tooltip: 'Terminal apps like tmux are actively receiving mouse input events.',
        ),
      if (_terminal.reportFocusMode)
        (
          icon: Icons.center_focus_strong,
          label: 'Focus reports',
          tooltip: 'The terminal is reporting focus gained and lost events to the shell.',
        ),
      if (_terminal.bracketedPasteMode)
        (
          icon: Icons.content_paste,
          label: 'Bracketed paste',
          tooltip: 'Paste operations are wrapped so terminal apps can handle them safely.',
        ),
    ];

    final chips = chipLabels
        .map<Widget>(
          (chip) => _TerminalStatusChip(
            icon: chip.icon,
            label: chip.label,
            tooltip: chip.tooltip,
            colorScheme: theme.colorScheme,
          ),
        )
        .toList();
    final commandSession =
        _sessionController.observedSession ?? _activeSession();
    final latestBlock = !_isUsingAltBuffer && commandSession != null
        ? commandSession.terminalCommandMarkTracker.latestCommandBlock(
            fallbackWorkingDirectory: _currentTerminalPaneWorkingDirectory,
            includeOutput: false,
          )
        : null;
    if (latestBlock != null) {
      final isError = latestBlock.hasFailed;
      final label = isError
          ? 'Fix exit ${latestBlock.exitCode}'
          : 'Last command';
      chips.add(
        Tooltip(
          message: isError
              ? 'Inspect last failed command or fix with Agent'
              : 'Inspect last command block',
          child: ActionChip(
            key: const ValueKey('terminal-last-command-chip'),
            visualDensity: VisualDensity.compact,
            avatar: Icon(
              isError ? Icons.auto_fix_high_rounded : Icons.terminal_rounded,
              size: 14,
              color: isError
                  ? theme.colorScheme.onErrorContainer
                  : theme.colorScheme.primary,
            ),
            backgroundColor: isError
                ? theme.colorScheme.errorContainer
                : theme.colorScheme.surfaceContainerHighest,
            label: Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: isError
                    ? theme.colorScheme.onErrorContainer
                    : theme.colorScheme.onSurface,
              ),
            ),
            onPressed: () => unawaited(_openCommandBlockActions(latestBlock)),
          ),
        ),
      );
    }
    return chips;
  }

  Widget _buildTerminalAppBarTitle({
    required ThemeData theme,
    required String connectionLabel,
    required SshConnectionState connectionState,
    required bool isConnectedThroughJumpHost,
    required SshSession? activeSession,
    required String Function() titleSubtitle,
  }) => Row(
    children: [
      _TerminalConnectionStatusIcon(
        label: connectionLabel,
        state: connectionState,
        isConnecting: _isConnecting,
        connectedThroughJumpHost: isConnectedThroughJumpHost,
      ),
      const SizedBox(width: 8),
      Expanded(
        child: AgentForwardingTitleSlot(
          forwarding: connectionState == SshConnectionState.connected
              ? (_observedSession ?? activeSession)?.config.agentForwarding
              : null,
          title: Semantics(
            button: true,
            hint: 'Show connection details',
            child: InkWell(
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              onTap: () => unawaited(
                _showConnectionDetails(connectionLabel, titleSubtitle()),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            _host?.label ?? 'Terminal',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: FluttyTheme.itemTitle(
                              theme,
                              selected: true,
                              fontSize: 15,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.expand_more_rounded,
                          size: 16,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    ListenableBuilder(
                      listenable: _titleChanges,
                      builder: (context, _) {
                        final subtitle = titleSubtitle();
                        if (subtitle.isEmpty) return const SizedBox.shrink();
                        return Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 12,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );

  /// The compact title elides long account, session and program names.
  /// Reveal the same identity without taking a row away from the terminal.
  Future<void> _showConnectionDetails(String status, String subtitle) =>
      showModalBottomSheet<void>(
        context: context,
        requestFocus: terminalOverlayRouteRequestFocus(context),
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (context) {
          final theme = Theme.of(context);
          return SafeArea(
            top: false,
            minimum: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _host?.label ?? 'Terminal',
                          style: FluttyTheme.displayMono(
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close connection details',
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                  Text(status, style: theme.textTheme.bodyMedium),
                  if (subtitle.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    SelectableText(
                      subtitle,
                      style: FluttyTheme.monoStyle.copyWith(
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      );

  PreferredSizeWidget? _buildTerminalAppBarBottom({
    required bool showsNativeAgent,
    required List<Widget> statusChips,
    required TerminalProgress? terminalProgress,
  }) {
    final showsChips =
        !showsNativeAgent && _showsTerminalMetadata && statusChips.isNotEmpty;
    if (terminalProgress == null && !showsChips) {
      return null;
    }
    return PreferredSize(
      preferredSize: Size.fromHeight(
        (showsChips ? 40 : 0) + (terminalProgress == null ? 0 : 3),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showsChips)
            Container(
              alignment: Alignment.centerLeft,
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: statusChips
                      .map(
                        (chip) => Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: chip,
                        ),
                      )
                      .toList(growable: false),
                ),
              ),
            ),
          if (terminalProgress != null)
            _TerminalProgressBar(progress: terminalProgress),
        ],
      ),
    );
  }

  Widget _buildTerminalOverflowMenu({
    required BuildContext context,
    required ThemeData theme,
    required bool isMobile,
    required SshConnectionState connectionState,
    required bool showsNativeAgent,
    required bool showsTerminalViewportMenuActions,
    required bool hasAgentUpdates,
    required bool canManageAgents,
    required bool showsDeviceDebugAction,
    required DeviceDebugSessionController? deviceDebugController,
    required List<Widget> statusChips,
    required int commandMarkCount,
    required List<Widget> railOverflowMenuItems,
  }) => MenuAnchor(
    key: _terminalOverflowMenuButtonKey,
    childFocusNode: TerminalMenuStyles.anchorFocusNode,
    crossAxisUnconstrained: false,
    style: TerminalMenuStyles.overflowMenuStyle(
      context,
      maxHeight: _terminalOverflowMenuMaxHeight(
        context: context,
        isMobilePlatform: isMobile,
      ),
    ),
    reservedPadding: _terminalOverflowMenuReservedPadding(
      context: context,
      isMobilePlatform: isMobile,
    ),
    menuChildren: [
      ...railOverflowMenuItems,
      if (_showsChat) ...[
        TerminalMenuStyles.sectionHeader(
          context,
          'chat',
          first: railOverflowMenuItems.isEmpty,
        ),
        ..._terminalNativeChatMenuItems(context: context, isMobile: isMobile),
        _terminalOverflowMenuDivider(context),
      ] else if (showsTerminalViewportMenuActions) ...[
        TerminalMenuStyles.sectionHeader(
          context,
          'terminal',
          first: railOverflowMenuItems.isEmpty,
        ),
        if (_activeTerminalPromoteEligibility.showAction)
          _terminalOverflowMenuItem(
            context: context,
            icon: Icons.chat_bubble_outline_rounded,
            label: 'Open in Native Chat',
            action: 'open_in_native_chat',
            enabled: _activeTerminalPromoteEligibility.canPromote,
            subtitle: _activeTerminalPromoteEligibility.canPromote
                ? null
                : _activeTerminalPromoteEligibility.disabledReason,
          ),
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.search_rounded,
          label: 'Find',
          action: 'find_in_scrollback',
        ),
        if (_activeWindowLinkedArtifacts.isNotEmpty)
          _terminalOverflowMenuItem(
            context: context,
            icon: Icons.link_rounded,
            label: 'Linked artifacts (${_activeWindowLinkedArtifacts.length})',
            action: 'linked_artifacts',
          ),
        _terminalOverflowMenuItem(
          context: context,
          icon: Icons.code_rounded,
          label: 'Snippets',
          action: 'snippets',
        ),
        // Built while the menu is open, so that a selection being dragged is
        // not searched for text on every change.
        ListenableBuilder(
          listenable: _terminalController,
          builder: (context, _) => _selectionHasText
              ? _terminalOverflowMenuItem(
                  context: context,
                  icon: Icons.bookmark_add_outlined,
                  label: 'Create snippet',
                  action: 'create_snippet',
                )
              : const SizedBox.shrink(),
        ),
        _terminalOverflowSubmenuButton(
          context: context,
          isMobile: isMobile,
          icon: Icons.paste_rounded,
          label: 'Paste',
          menuChildren: _terminalPastingMenuItems(context),
        ),
        if (!isMobile)
          _terminalOverflowMenuItem(
            context: context,
            icon: _isNativeSelectionMode
                ? Icons.deselect_rounded
                : Icons.select_all_rounded,
            label: _isNativeSelectionMode
                ? 'Exit native selection'
                : 'Native selection',
            action: 'native_select',
          ),
        ..._terminalOutputMenuItems(
          context: context,
          isMobile: isMobile,
          commandMarkCount: commandMarkCount,
        ),
        _terminalOverflowMenuDivider(context),
      ],
      TerminalMenuStyles.sectionHeader(
        context,
        'workspace',
        first:
            railOverflowMenuItems.isEmpty &&
            !_showsChat &&
            !showsTerminalViewportMenuActions,
      ),
      // Always enabled: without a connection the sheet says why.
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.difference_outlined,
        label: 'Working tree changes',
        action: 'working_tree_changes',
      ),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.smart_toy_outlined,
        label: 'Agent management',
        action: 'agent_management',
        showStatusDot: hasAgentUpdates,
        showProBadge: !canManageAgents,
        enabled:
            _connectionId != null &&
            connectionState == SshConnectionState.connected,
      ),
      _terminalOverflowSubmenuButton(
        context: context,
        isMobile: isMobile,
        icon: Icons.lan_outlined,
        label: 'Connection',
        menuChildren: [
          _terminalOverflowMenuItem(
            context: context,
            icon: Icons.alt_route_rounded,
            label: 'Port forwards',
            action: 'port_forwards',
            enabled:
                _connectionId != null &&
                connectionState == SshConnectionState.connected,
          ),
          if (isPortForwardBrowserSupported())
            _terminalOverflowMenuItem(
              context: context,
              icon: Icons.open_in_browser_outlined,
              label: 'Open forwarded browser',
              action: 'open_port_forward_browser',
            ),
          if (_host == null || !isAppReviewDemoHost(_host!))
            _terminalOverflowMenuItem(
              context: context,
              icon: Icons.key_outlined,
              label: 'Install authorized key',
              action: 'install_authorized_key',
              enabled:
                  _connectionId != null &&
                  connectionState == SshConnectionState.connected,
            ),
          if (showsDeviceDebugAction)
            _terminalOverflowSwitchMenuItem(
              context: context,
              icon: Icons.bug_report_outlined,
              label: 'Device debugging',
              value: deviceDebugController?.state.isActive ?? false,
              loading: deviceDebugController?.state.isBusy ?? false,
              action: 'toggle_device_debug',
              enabled:
                  deviceDebugController != null &&
                  connectionState == SshConnectionState.connected,
            ),
        ],
      ),
      _terminalOverflowMenuDivider(context),
      _terminalOverflowSubmenuButton(
        context: context,
        isMobile: isMobile,
        icon: Icons.tune_rounded,
        label: 'Options',
        menuChildren: _terminalOptionsMenuItems(
          context: context,
          hasTerminalInfo: statusChips.isNotEmpty,
          isMobile: isMobile,
          nativeAgentActive: showsNativeAgent,
          isConnected:
              _connectionId != null &&
              connectionState == SshConnectionState.connected,
        ),
      ),
      _terminalOverflowMenuDivider(context),
      _terminalOverflowMenuItem(
        context: context,
        icon: Icons.link_off_rounded,
        label: 'Disconnect',
        action: 'disconnect',
        destructive: true,
      ),
    ],
    builder: (context, controller, _) => IconButton(
      icon: Semantics(
        label: hasAgentUpdates ? 'Agent updates available' : null,
        child: Badge(
          key: const ValueKey('terminal-agent-updates-dot'),
          isLabelVisible: hasAgentUpdates,
          backgroundColor: theme.colorScheme.primary,
          smallSize: 8,
          child: const Icon(Icons.more_vert),
        ),
      ),
      tooltip: MaterialLocalizations.of(context).showMenuTooltip,
      onPressed: () {
        if (controller.isOpen) {
          controller.close();
        } else {
          controller.open();
        }
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    // Keep the mux bar and shortcuts out of reach until selection succeeds.
    if (_continuationTarget != null) {
      return Scaffold(body: SafeArea(child: _connectionProgress(false)));
    }
    return AppShortcutScope(
      handlers: _appShortcutHandlers(
        ref.watch(activeSessionsProvider.select(_selectTrackedConnectionState)),
      ),
      child: _buildScreen(context),
    );
  }

  Widget _buildScreen(BuildContext context) {
    final settings = ModalRoute.settingsOf(context);
    if (settings case Page(key: final LocalKey pageKey)) {
      _pushFocus = ref.watch(pushPageFocusProvider(pageKey).notifier);
      _reportPushFocus();
    }

    ref.listen<SshConnectionState>(
      activeSessionsProvider.select(_selectTrackedConnectionState),
      _handleTrackedConnectionStateChange,
    );
    ref.listen(authStateProvider, (previous, next) {
      if (previous == AuthState.locked && next != AuthState.locked) {
        _resumeDefaultNativeWindow();
      }
    });
    // A native agent conversation takes the terminal's place, hiding it.
    _terminalVisibility.showsTerminal =
        _nativeAcpLaunchState == null && _activeNativeAcpSessionKey == null;
    final theme = Theme.of(context);
    final connectionState = ref.watch(
      activeSessionsProvider.select(_selectTrackedConnectionState),
    );
    final isMobile =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    // Insets are geometry, not authoritative visibility: some Android IMEs
    // leave a stale bottom inset after closing. Prefer native IME visibility
    // for every input owner, falling back to each owner's live connection/focus
    // only until the platform channel responds.
    final systemKeyboardVisible = resolveTerminalSystemKeyboardVisible(
      bottomInset: MediaQuery.viewInsetsOf(context).bottom,
      platformKeyboardVisible: _systemKeyboardVisibilityController.visible,
      terminalInputConnectionVisible:
          _terminalTextInputController.isKeyboardVisible,
      nativeComposerInputOwner:
          _showsChat && _nativeComposerFocusController.hasFocus,
    );
    if (_isAndroidPlatform) {
      _logAndroidPredictiveBackDiagnostics(context, phase: 'build');
      _queueAndroidPredictiveBackPostFrameDiagnostics(context);
    }
    final showsDisconnectedOverlay =
        _connectionId != null &&
        !_isConnecting &&
        connectionState == SshConnectionState.disconnected;

    final activeSession = _connectionId == null
        ? null
        : ref.read(activeSessionsProvider.notifier).getSession(_connectionId!);
    final agentAccess =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final canManageAgents = agentAccess.allowsFeature(
      MonetizationFeature.agentManagement,
    );
    final agentUpdateIndicators = ref.watch(
      agentUpdateNotificationsNotifierProvider,
    );
    final hasAgentUpdates =
        canManageAgents &&
        agentUpdateIndicators &&
        connectionState == SshConnectionState.connected &&
        activeSession != null &&
        visibleAgentUpdates(
          _agentUpdateRuntimes[activeSession] ?? const [],
          ref
              .watch(hiddenAgentToolsProvider(activeSession.hostId))
              .asData
              ?.value,
        ).isNotEmpty;
    final showsNativeAgent = _showsChat || _nativeAcpLaunchState != null;
    final showsTerminalViewportMenuActions =
        resolveShowTerminalViewportMenuActions(
          nativeAgentActive: showsNativeAgent,
        );
    // Keep the user-selected theme as the session base. Remote OSC color
    // setters are applied only to the session's effective terminal theme.
    final configuredTerminalTheme = _resolveEffectiveTerminalTheme();
    if (configuredTerminalTheme != _lastBuildAppliedTheme) {
      _lastBuildAppliedTheme = configuredTerminalTheme;
      _applyTerminalThemeToSession(configuredTerminalTheme, reason: 'build');
    }
    final terminalTheme =
        (_sessionController.observedSession ?? activeSession)?.terminalTheme ??
        configuredTerminalTheme;
    final connectionLabel = describeTerminalConnectionState(
      connectionState,
      isConnecting: _isConnecting,
    );
    final deviceDebugController = _isAndroidPlatform
        ? _deviceDebugControllerFor(activeSession)
        : null;
    final showsDeviceDebugAction =
        _isAndroidPlatform &&
        (ref.watch(deviceDebugSupportedProvider).asData?.value ?? false);
    final isConnectedThroughJumpHost =
        connectionState == SshConnectionState.connected &&
        (_observedSession ?? activeSession)?.config.jumpHost != null;
    final endpoint = switch (_host) {
      final host? => displayHostEndpoint(
        username: host.username,
        hostname: host.hostname,
        port: host.port,
      ),
      null => null,
    };
    final connectionIdentity = formatTerminalConnectionIdentity(
      username: endpoint?.username,
      hostname: endpoint?.hostname,
      port: endpoint?.port,
      connectionId: _connectionId,
    );
    String titleSubtitle() => formatTerminalTitleSubtitle(
      connectionIdentity: connectionIdentity,
      iconName: showsNativeAgent ? null : _iconName,
      windowTitle: showsNativeAgent ? null : _windowTitle,
    );
    _builtMetadataKey = _metadataKey;
    _builtTerminalModeChips = _terminalModeChips;
    final statusChips = _buildTerminalStatusChips(theme);
    final activeNativeKey = _activeNativeAcpSessionKey;
    final nativeActivitySnapshot = activeNativeKey == null
        ? null
        : ref.watch(
            acpSessionManagerStateProvider.select((state) {
              final session = state.asData?.value.byKeyValue(
                activeNativeKey.value,
              );
              return session == null
                  ? null
                  : AcpActivitySnapshot.fromSession(session);
            }),
          );
    final nativeActivity = nativeActivitySnapshot == null
        ? null
        : acpActivitySnapshotDisplay(nativeActivitySnapshot);
    final terminalProgress = activeNativeKey == null
        ? _terminalProgress
        : nativeActivity == null
        ? null
        : acpActivityTerminalProgress(nativeActivity);
    final commandMarkCount =
        (_sessionController.observedSession ?? activeSession)
            ?.terminalCommandMarkCount ??
        0;
    final isOpeningSftpBrowser = _isExclusiveTerminalActionRunning(
      _TerminalExclusiveAction.sftpBrowser,
    );
    final isOpeningTmuxNavigator = _isExclusiveTerminalActionRunning(
      _TerminalExclusiveAction.tmuxNavigator,
    );
    final screenSize = MediaQuery.sizeOf(context);
    final displayFold = resolveDisplayFold(
      MediaQueryData(
        size: screenSize,
        displayFeatures: MediaQuery.displayFeaturesOf(context),
      ),
    );
    final showsMuxNavigatorPage =
        _hasBarSpace(connectionState) && !showsDisconnectedOverlay;
    final terminalFoldLayout = resolveTerminalFoldLayout(
      displayFold,
      showsMuxNavigator: showsMuxNavigatorPage,
    );
    // A navigator pinned to its own page or docked as a wide sidebar is not an
    // expanded overlay, so Back leaves the screen instead of collapsing it.
    _tmuxNavigatorPinned =
        showsMuxNavigatorPage && terminalFoldLayout != TerminalFoldLayout.none;
    final tmuxBarAvailableWidth = max(
      0,
      screenSize.width -
          resolveTmuxBarSafeInsets(
            MediaQueryData(
              size: screenSize,
              padding: MediaQuery.paddingOf(context),
              viewPadding: MediaQuery.viewPaddingOf(context),
            ),
          ).horizontal,
    ).toDouble();
    _isTmuxBarSidebar =
        showsMuxNavigatorPage &&
        (terminalFoldLayout != TerminalFoldLayout.none ||
            resolveTmuxBarPlacement(tmuxBarAvailableWidth) ==
                TmuxBarPlacement.sidebar);
    final isTmuxBarOverlay = showsMuxNavigatorPage && !_isTmuxBarSidebar;
    if (!showsMuxNavigatorPage ||
        terminalFoldLayout != TerminalFoldLayout.propped) {
      _proppedNavigatorCovered = false;
    }

    // A native chat hides the find bar without closing it.
    final showsFindBar = _scrollbackSearch != null && !showsNativeAgent;

    final terminalBarTitle = _buildTerminalAppBarTitle(
      theme: theme,
      connectionLabel: connectionLabel,
      connectionState: connectionState,
      isConnectedThroughJumpHost: isConnectedThroughJumpHost,
      activeSession: activeSession,
      titleSubtitle: titleSubtitle,
    );
    final terminalBarBottom = _buildTerminalAppBarBottom(
      showsNativeAgent: showsNativeAgent,
      statusChips: statusChips,
      terminalProgress: terminalProgress,
    );
    // Offered while the navigator is hidden from the Options menu, or while
    // the keyboard covers its propped page.
    final showsMuxWindowsControl =
        _isTmuxActive &&
        (!_showTmuxBar || _proppedNavigatorCovered) &&
        connectionState == SshConnectionState.connected;
    final muxWindowsButton = IconButton(
      icon: const Icon(Icons.window_outlined),
      onPressed: _connectionId == null || isOpeningTmuxNavigator
          ? null
          : _openTmuxNavigator,
      tooltip: 'tmux windows',
    );
    final browseFilesButton = IconButton(
      icon: const Icon(Icons.folder_outlined),
      onPressed:
          _connectionId == null ||
              isOpeningSftpBrowser ||
              connectionState != SshConnectionState.connected
          ? null
          : () => unawaited(_openConnectionFileBrowser()),
      tooltip: 'Browse files',
    );
    final keyboardOpen = resolveTerminalKeyboardButtonOpen(
      nativeAgent: showsNativeAgent,
      systemKeyboardVisible: systemKeyboardVisible,
      nativeComposerFocused: _nativeComposerFocusController.hasFocus,
    );
    final keyboardButton = IconButton(
      icon: Icon(
        keyboardOpen ? Icons.keyboard_hide : Icons.keyboard_alt_outlined,
      ),
      onPressed: () => showsNativeAgent
          ? _toggleNativeComposerKeyboard(keyboardOpen)
          : _toggleSystemKeyboard(keyboardOpen),
      tooltip: keyboardOpen ? 'Hide system keyboard' : 'Show system keyboard',
    );
    final extraKeysButton = IconButton(
      icon: _ExtraKeysToggleKeycap(
        key: ValueKey<String>(
          _showKeyboardToolbar
              ? 'extra-keys-toggle-active'
              : 'extra-keys-toggle-inactive',
        ),
        isActive: _showKeyboardToolbar,
      ),
      onPressed: _toggleKeyboardToolbar,
      tooltip: _showKeyboardToolbar ? 'Hide extra keys' : 'Show extra keys',
    );
    // On iPhone Duo the bar's controls stand in the system vertical bar,
    // which keeps fewer of them while the keyboard covers its lower part.
    // The vertical bar takes the app bar's controls only while it has room
    // for a key. Under a Live Activity with a very tall keyboard it has none,
    // and the screen keeps its regular app bar.
    final impliesBack = ModalRoute.of(context)?.impliesAppBarDismissal ?? false;
    final systemVerticalBar = SystemVerticalBarScope.maybeOf(context);
    final verticalBarColumn = systemVerticalBar == null
        ? null
        : resolveVerticalBarColumn(
            systemVerticalBar,
            MediaQueryData(
              size: MediaQuery.sizeOf(context),
              viewInsets: MediaQuery.viewInsetsOf(context),
            ),
          );
    final verticalBar =
        systemVerticalBar != null &&
            verticalBarItemCapacity(verticalBarColumn!) >= 1
        ? systemVerticalBar
        : null;
    final keyControlsAvailable = {
      TerminalVerticalBarControl.menu,
      TerminalVerticalBarControl.extraKeys,
      TerminalVerticalBarControl.files,
      if (isMobile) TerminalVerticalBarControl.keyboard,
      if (impliesBack) TerminalVerticalBarControl.back,
      if (showsMuxWindowsControl) TerminalVerticalBarControl.muxWindows,
    };
    // Propped up like a laptop, the top page tilts away, so the title bar
    // keeps only the host line and its controls stand in a row of keys on
    // the bottom page.
    final showsProppedControls =
        verticalBar == null && terminalFoldLayout == TerminalFoldLayout.propped;
    // Held like a book, a bar on the left edge is on the navigator's page.
    final verticalBarBesideContent =
        verticalBar != null &&
        (terminalFoldLayout != TerminalFoldLayout.book ||
            verticalBar.edge == SystemVerticalBarEdge.right);
    // The controls standing as keys outside the title bar, or null when the
    // title bar holds them all.
    final keyControls = verticalBar != null
        ? resolveTerminalVerticalBarControls(
            available: keyControlsAvailable,
            capacity: resolveTerminalVerticalBarCapacity(
              column: verticalBarColumn!,
              available: keyControlsAvailable,
              // A chat's prompt rail stands in the bar between the keys,
              // clear of the conversation. The room is kept while any chat
              // shows, so the keys do not move as the controls come and go.
              reservedExtent: showsNativeAgent && verticalBarBesideContent
                  ? AcpPromptRail.minHeight
                  : 0,
            ),
          )
        : showsProppedControls
        ? resolveTerminalVerticalBarControls(
            available: keyControlsAvailable,
            capacity: _ProppedTerminalControls.capacityFor(
              MediaQuery.sizeOf(context).width -
                  MediaQuery.paddingOf(context).horizontal,
              theme.platform,
            ),
          )
        : null;
    bool leftOutOfKeys(TerminalVerticalBarControl control) =>
        keyControls != null && !keyControls.contains(control);
    // Without a title bar a line names the host. Held like a book, it heads
    // the navigator's page instead, so the terminal keeps its page's height.
    final showsIdentityLine =
        verticalBar != null && terminalFoldLayout != TerminalFoldLayout.book;
    Widget identityLine({
      required Color background,
      double statusWidth = 20,
      double statusGap = 8,
    }) => ListenableBuilder(
      listenable: _titleChanges,
      builder: (context, _) => _TerminalIdentityLine(
        title: _host?.label ?? 'Terminal',
        subtitle: titleSubtitle(),
        statusLabel: isConnectedThroughJumpHost
            ? 'Connected through jump host'
            : connectionLabel,
        statusWidth: statusWidth,
        statusGap: statusGap,
        status: _TerminalConnectionStatusIcon(
          label: connectionLabel,
          state: connectionState,
          isConnecting: _isConnecting,
          connectedThroughJumpHost: isConnectedThroughJumpHost,
          size: 16,
          background: background,
        ),
      ),
    );
    // The controls left out of the keys, in the order the keys stand.
    final railOverflowMenuItems = <Widget>[
      // Back pops through the screen's guards, as the key does.
      if (impliesBack && leftOutOfKeys(TerminalVerticalBarControl.back))
        MenuItemButton(
          style: TerminalMenuStyles.overflowItemButtonStyle(context),
          leadingIcon: Icon(
            Icons.adaptive.arrow_back,
            size: TerminalMenuStyles.iconSize,
          ),
          onPressed: () => unawaited(Navigator.maybePop(context)),
          child: Text(MaterialLocalizations.of(context).backButtonTooltip),
        ),
      if (showsMuxWindowsControl &&
          leftOutOfKeys(TerminalVerticalBarControl.muxWindows))
        _terminalRailOverflowMenuItem(
          context: context,
          button: muxWindowsButton,
          icon: Icons.window_outlined,
          label: 'Windows',
        ),
      if (leftOutOfKeys(TerminalVerticalBarControl.files))
        _terminalRailOverflowMenuItem(
          context: context,
          button: browseFilesButton,
          icon: Icons.folder_outlined,
          label: 'Browse files',
        ),
      if (leftOutOfKeys(TerminalVerticalBarControl.extraKeys))
        _terminalRailOverflowMenuItem(
          context: context,
          button: extraKeysButton,
          icon: Icons.keyboard_command_key_rounded,
          label: _showKeyboardToolbar ? 'Hide extra keys' : 'Show extra keys',
        ),
      if (isMobile && leftOutOfKeys(TerminalVerticalBarControl.keyboard))
        _terminalRailOverflowMenuItem(
          context: context,
          button: keyboardButton,
          icon: keyboardOpen
              ? Icons.keyboard_hide
              : Icons.keyboard_alt_outlined,
          label: keyboardOpen ? 'Hide keyboard' : 'Show keyboard',
        ),
    ];
    if (railOverflowMenuItems.isNotEmpty) {
      railOverflowMenuItems.add(_terminalOverflowMenuDivider(context));
    }
    final overflowMenu = _buildTerminalOverflowMenu(
      context: context,
      theme: theme,
      isMobile: isMobile,
      connectionState: connectionState,
      showsNativeAgent: showsNativeAgent,
      showsTerminalViewportMenuActions: showsTerminalViewportMenuActions,
      hasAgentUpdates: hasAgentUpdates,
      canManageAgents: canManageAgents,
      showsDeviceDebugAction: showsDeviceDebugAction,
      deviceDebugController: deviceDebugController,
      statusChips: statusChips,
      commandMarkCount: commandMarkCount,
      railOverflowMenuItems: railOverflowMenuItems,
    );
    // The keys standing outside the title bar, in the vertical bar from top
    // to bottom or in the propped row from left to right: Back first and the
    // keyboard key last, nearest the thumb.
    final leadingKeys = <Widget>[
      if (keyControls?.contains(TerminalVerticalBarControl.back) ?? false)
        const BackButton(),
    ];
    final trailingKeys = <Widget>[
      if (keyControls != null) ...[
        if (keyControls.contains(TerminalVerticalBarControl.muxWindows))
          muxWindowsButton,
        if (keyControls.contains(TerminalVerticalBarControl.files))
          browseFilesButton,
        if (keyControls.contains(TerminalVerticalBarControl.extraKeys))
          extraKeysButton,
        if (keyControls.contains(TerminalVerticalBarControl.menu)) overflowMenu,
        if (keyControls.contains(TerminalVerticalBarControl.keyboard))
          keyboardButton,
      ],
    ];
    final incoming = IncomingShareScope.maybeOf(context);
    final destination = incoming?.destination;
    final displayedChat = _activeNativeAcpSessionKey;
    final Widget? shareBar;
    if (incoming == null ||
        destination == null ||
        destination.hostId != widget.hostId ||
        destination.upload) {
      shareBar = null;
    } else if (destination.session != null) {
      final atTarget =
          displayedChat != null && destination.matches(displayedChat);
      shareBar = atTarget && _activeNativeAcpSessionState != null
          ? null
          : IncomingShareBar(
              share: incoming,
              message: atTarget ? 'Waiting for agent' : 'Share pending',
              label: 'Choose agent',
              onPressed: incoming.chooseAgain,
            );
    } else {
      shareBar = IncomingShareBar(
        share: incoming,
        label: showsNativeAgent ? 'Show terminal' : 'Review paste',
        onPressed: showsNativeAgent
            ? _showTerminalViewport
            : connectionState == SshConnectionState.connected &&
                  activeSession?.hostId == widget.hostId
            ? () => unawaited(
                _pasteClipboard(
                  promptText: incoming.item!.text,
                  share: incoming,
                ),
              )
            : null,
      );
    }
    final terminalBody = Builder(
      builder: (bodyContext) {
        final showsKeyboardToolbar =
            _showKeyboardToolbar &&
            !showsDisconnectedOverlay &&
            (!_isNativeSelectionMode || _isMobilePlatform);
        // The find bar overlays the terminal area; the terminal gets that
        // much scroll room below its last row. A native chat hides it.
        _scrollbackSearch?.paused = showsNativeAgent;
        final findField = showsNativeAgent
            ? null
            : _scrollbackSearch?.fieldInput;
        _scrollbackSearchClearance =
            _scrollbackSearch == null || showsNativeAgent
            ? 0
            : terminalSearchBarObscuredHeight(
                showsKeyboardToolbar ||
                        terminalFoldLayout == TerminalFoldLayout.propped
                    ? removeSystemBottomInset(MediaQuery.of(bodyContext))
                    : MediaQuery.of(bodyContext),
                reservedBottom: _terminalViewportReservedBottomPadding,
              );
        Widget withFindBar(Widget terminal) => TerminalScrollbackSearchOverlay(
          search: showsNativeAgent ? null : _scrollbackSearch,
          scrollController: _terminalScrollController,
          lineHeight: () => _terminalLineHeight,
          onClose: _closeScrollbackSearch,
          reservedBottom: _terminalViewportReservedBottomPadding,
          child: terminal,
        );
        final keyboardToolbar = showsKeyboardToolbar
            ? ListenableBuilder(
                // Switches the toolbar to the find field while that has
                // focus.
                listenable: Listenable.merge([findField]),
                builder: (context, _) {
                  final field = (findField?.hasFocus ?? false)
                      ? findField
                      : null;
                  return AbsorbPointer(
                    absorbing: field == null && _returnsToShownTerminal,
                    child: _buildKeyboardToolbar(
                      showsNativeAgent: showsNativeAgent,
                      findField: field,
                    ),
                  );
                },
              )
            : null;
        switch (terminalFoldLayout) {
          case TerminalFoldLayout.book:
            return _buildBookTerminalLayout(
              bodyContext,
              displayFold!,
              terminalTheme,
              isMobile,
              theme,
              connectionState,
              keyboardToolbar: keyboardToolbar,
              withFindBar: withFindBar,
              // Lined up with the navigator's handle below it.
              navigatorHeader: verticalBar == null
                  ? null
                  : identityLine(
                      background: theme.colorScheme.surfaceContainerHighest,
                      statusWidth: 28,
                      statusGap: 10,
                    ),
            );
          case TerminalFoldLayout.propped:
            return _buildProppedTerminalLayout(
              bodyContext,
              displayFold!,
              terminalTheme,
              isMobile,
              theme,
              connectionState,
              keyboardToolbar: keyboardToolbar,
              withFindBar: withFindBar,
              showsMuxNavigator: showsMuxNavigatorPage,
              // Where the body starts in the window: below the app bar, or
              // with a vertical bar below the top inset, the identity line
              // and the metadata row.
              bodyTop: verticalBar == null
                  ? Scaffold.of(bodyContext).appBarMaxHeight ?? 0
                  : MediaQuery.paddingOf(context).top +
                        (showsIdentityLine
                            ? _TerminalIdentityLine.heightFor(
                                MediaQuery.textScalerOf(context),
                              )
                            : 0) +
                        (terminalBarBottom?.preferredSize.height ?? 0),
              onShowKeyboard: () => showsNativeAgent
                  ? _toggleNativeComposerKeyboard(false)
                  : _toggleSystemKeyboard(false),
              controls: showsProppedControls
                  ? _ProppedTerminalControls(
                      leading: leadingKeys,
                      trailing: trailingKeys,
                    )
                  : null,
            );
          case TerminalFoldLayout.none:
            break;
        }
        final terminalArea = withFindBar(
          _buildTerminalWithTmuxBar(
            terminalTheme,
            isMobile,
            theme,
            connectionState,
          ),
        );
        return Column(
          children: [
            Expanded(
              // The KeyboardToolbar below already absorbs the bottom
              // system inset, so strip it here to prevent the tmux bar
              // from reserving that space a second time.
              child: showsKeyboardToolbar
                  ? MediaQuery(
                      data: removeSystemBottomInset(MediaQuery.of(bodyContext)),
                      child: terminalArea,
                    )
                  : terminalArea,
            ),
            ?keyboardToolbar,
          ],
        );
      },
    );
    final scaffold = Scaffold(
      resizeToAvoidBottomInset: !isMobile || systemKeyboardVisible,
      backgroundColor: resolveTerminalScaffoldBackgroundColor(
        showsNativeAgent: showsNativeAgent,
        terminalBackground: terminalTheme.background,
        scaffoldBackground: theme.scaffoldBackgroundColor,
      ),
      appBar: verticalBar != null
          ? null
          : AppBar(
              titleSpacing: 4,
              toolbarHeight: max(
                kToolbarHeight,
                MediaQuery.textScalerOf(context).scale(30) * 1.4 + 8,
              ),
              // Propped up, Back stands in the row of keys with the actions.
              automaticallyImplyLeading: !showsProppedControls,
              title: terminalFoldLayout == TerminalFoldLayout.book
                  // The title stays on the navigator's page, off the fold.
                  ? ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: max(
                          0,
                          displayFold!.leadingPageExtent -
                              displayFoldContentGutter -
                              8 -
                              ((ModalRoute.of(context)
                                          ?.impliesAppBarDismissal ??
                                      false)
                                  ? kToolbarHeight
                                  : 0),
                        ).toDouble(),
                      ),
                      child: terminalBarTitle,
                    )
                  : terminalBarTitle,
              bottom: terminalBarBottom,
              actions: showsProppedControls
                  ? null
                  : [
                      if (showsMuxWindowsControl) muxWindowsButton,
                      browseFilesButton,
                      if (isMobile) keyboardButton,
                      extraKeysButton,
                      overflowMenu,
                    ],
            ),
      bottomNavigationBar: shareBar == null
          ? null
          : Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: SafeArea(top: false, child: shareBar),
            ),
      body: verticalBar == null
          ? terminalBody
          : SafeArea(
              left: false,
              right: false,
              bottom: false,
              child: Column(
                children: [
                  if (showsIdentityLine)
                    Material(
                      color: theme.colorScheme.surface,
                      child: SafeArea(
                        top: false,
                        bottom: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: identityLine(
                            background: theme.colorScheme.surface,
                          ),
                        ),
                      ),
                    ),
                  if (terminalBarBottom != null)
                    Material(
                      color: theme.colorScheme.surface,
                      // The terminal clears side insets itself; this row
                      // must clear the vertical bar on its own.
                      child: SafeArea(
                        top: false,
                        bottom: false,
                        child: terminalBarBottom,
                      ),
                    ),
                  Expanded(child: terminalBody),
                ],
              ),
            ),
    );
    final verticalBarFreeBand =
        !verticalBarBesideContent || (_isTmuxBarExpanded && isTmuxBarOverlay)
        ? null
        : resolveVerticalBarFreeBand(
            verticalBarColumn!,
            leadingCount: leadingKeys.length,
            trailingCount: trailingKeys.length,
          );
    return PopScope(
      canPop: resolveTerminalScreenCanPop(
        isTmuxBarExpanded: _isTmuxBarExpanded && isTmuxBarOverlay,
        isTmuxBarArranging: _isTmuxBarArranging,
        isFindBarOpen: showsFindBar,
      ),
      onPopInvokedWithResult: (didPop, _) {
        _logAndroidPredictiveBackDiagnostics(
          context,
          phase: 'pop_invoked',
          didPop: didPop,
        );
        if (didPop) {
          _clearAppThemeOverride();
          _offerAppReviewAfterLeaving();
          return;
        }
        if (showsNativeAgent && _nativeChatActions.dismissOverlay()) return;
        // One layer per Back: the find bar, Arrange mode, then the mux overlay.
        if (showsFindBar) {
          _closeScrollbackSearch();
          return;
        }
        if (_exitTmuxBarArrangeIfArranging()) {
          return;
        }
        _collapseTmuxOverlayIfExpanded();
      },
      child: verticalBar == null
          ? scaffold
          : VerticalBarRailPortal(
              rail: (context) => VerticalBarRail(
                bar: verticalBar,
                leading: leadingKeys,
                trailing: trailingKeys,
              ),
              child: VerticalBarRailSpaceScope(
                freeBand: verticalBarFreeBand,
                child: scaffold,
              ),
            ),
    );
  }

  /// The extra-keys toolbar. It types into the native chat's composer while
  /// one shows, into the find bar's field while that has focus, and into the
  /// terminal otherwise.
  Widget _buildKeyboardToolbar({
    required bool showsNativeAgent,
    TerminalSearchFieldInput? findField,
  }) {
    if (findField != null) {
      // Nothing reaches the shell, and the terminal neither takes focus back
      // nor jumps to the bottom, so the revealed match stays in view.
      return KeyboardToolbar(
        controller: _toolbarController,
        terminal: _terminal,
        onTextInput: findField.insertText,
        onSpecialKey: findField.sendSpecialKey,
        onPasteRequested: () => _pasteClipboardIntoFind(findField),
        onPasteMenuOpened: _refreshKeyboardToolbarSnippetMenu,
        onSnippetPasteRequested: (snippet) =>
            _insertKeyboardToolbarSnippet(snippet, findField.pasteText),
        snippets: _keyboardToolbarSnippets,
        snippetFolders: _keyboardToolbarSnippetFolders,
      );
    }
    final inlineTerminal = showsNativeAgent
        ? _nativeComposerFocusController.activeInlineTerminal
        : null;
    final showsNativeComposer = showsNativeAgent && inlineTerminal == null;
    return KeyboardToolbar(
      controller: _toolbarController,
      terminal: inlineTerminal ?? _terminal,
      onKeyPressed: inlineTerminal != null
          ? _nativeComposerFocusController.notifyInlineTerminalKeyPressed
          : (showsNativeComposer ? null : _handleKeyboardToolbarKeyPressed),
      onTextInput: showsNativeComposer
          ? _nativeComposerFocusController.insertText
          : null,
      onSpecialKey: showsNativeComposer
          ? _nativeComposerFocusController.sendSpecialKey
          : null,
      onPasteRequested: showsNativeAgent
          ? _pasteClipboardIntoNativeComposer
          : _pasteClipboard,
      onPasteMenuOpened: _refreshKeyboardToolbarSnippetMenu,
      onSnippetPasteRequested: showsNativeAgent
          ? (snippet) => _insertKeyboardToolbarSnippet(
              snippet,
              _nativeComposerFocusController.insertText,
            )
          : _pasteKeyboardToolbarSnippet,
      onPasteMediaRequested: showsNativeComposer
          ? _nativeComposerFocusController.pickPhotos
          : (showsNativeAgent ? null : _pastePickedMedia),
      onPasteFilesRequested: showsNativeComposer
          ? _nativeComposerFocusController.pickFiles
          : (showsNativeAgent ? null : _pastePickedFiles),
      snippets: _keyboardToolbarSnippets,
      snippetFolders: _keyboardToolbarSnippetFolders,
      terminalFocusNode: showsNativeAgent
          ? _nativeComposerFocusController.activeInlineTerminalFocusNode
          : _terminalFocusNode,
    );
  }

  /// Lays the connection screen out across a fold running top to bottom.
  ///
  /// The mux navigator fills the left page and stays open while windows
  /// change. The terminal and its keyboard toolbar share the right page, so
  /// no keys or terminal columns sit on the fold.
  Widget _buildBookTerminalLayout(
    BuildContext bodyContext,
    DisplayFold fold,
    TerminalThemeData terminalTheme,
    bool isMobile,
    ThemeData theme,
    SshConnectionState connectionState, {
    required Widget? keyboardToolbar,
    required Widget Function(Widget terminal) withFindBar,
    Widget? navigatorHeader,
  }) {
    // The connection route fills the window, so the fold's window
    // coordinates map onto the body directly.
    final mediaQuery = MediaQuery.of(bodyContext);
    final leadingPage = fold.leadingPage(mediaQuery.size);
    final trailingPage = fold.trailingPage(mediaQuery.size);
    final navigatorMediaQuery = displayFoldPageMediaQuery(
      mediaQuery,
      leadingPage,
    );
    final terminalPageMediaQuery = displayFoldPageMediaQuery(
      mediaQuery,
      trailingPage,
    );
    final safeLeft = resolveTmuxBarSafeInsets(navigatorMediaQuery).left;

    return ColoredBox(
      color: terminalTheme.background,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: safeLeft),
          SizedBox(
            width: max(0, leadingPage.width - safeLeft).toDouble(),
            child: MediaQuery(
              // The spacer above already clears the left inset.
              data: navigatorMediaQuery.removePadding(removeLeft: true),
              child: _buildTmuxExpandableBar(
                theme,
                double.infinity,
                placement: TmuxBarPlacement.sidebar,
                pinnedOpen: true,
                pinnedHeader: navigatorHeader,
              ),
            ),
          ),
          SizedBox(width: fold.thickness + displayFoldContentGutter),
          Expanded(
            child: MediaQuery(
              data: terminalPageMediaQuery,
              child: Column(
                children: [
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        _terminalViewportLayoutSize = constraints.biggest;
                        _terminalViewportReservedWidth = 0;
                        _terminalViewportReservedBottomPadding = 0;
                        final terminalView = withFindBar(
                          _overlayUploadProgressStrip(
                            _buildTerminalView(
                              terminalTheme,
                              isMobile,
                              connectionState,
                            ),
                            applyBottomSafeArea: keyboardToolbar == null,
                          ),
                        );
                        // The toolbar below absorbs the bottom inset.
                        return keyboardToolbar == null
                            ? terminalView
                            : MediaQuery(
                                data: removeSystemBottomInset(
                                  terminalPageMediaQuery,
                                ),
                                child: terminalView,
                              );
                      },
                    ),
                  ),
                  ?keyboardToolbar,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Lays the connection screen out across a fold running left to right.
  ///
  /// The terminal fills the top page and never reaches past the fold, so it
  /// stays readable while the device is propped up. The screen's [controls]
  /// stand just below the fold, and the mux navigator takes the rest of the
  /// bottom page above the keyboard toolbar. A tall system keyboard shrinks
  /// the navigator first; once it covers the bottom page the controls ride
  /// on it, and only then does the terminal shrink.
  Widget _buildProppedTerminalLayout(
    BuildContext bodyContext,
    DisplayFold fold,
    TerminalThemeData terminalTheme,
    bool isMobile,
    ThemeData theme,
    SshConnectionState connectionState, {
    required Widget? keyboardToolbar,
    required Widget Function(Widget terminal) withFindBar,
    required bool showsMuxNavigator,
    required double bodyTop,
    required VoidCallback onShowKeyboard,
    Widget? controls,
  }) {
    // The connection route fills the window, so the fold's window
    // coordinates map onto the body once shifted by where it starts.
    final topPageHeight = max(0, fold.leadingPageExtent - bodyTop).toDouble();
    final mediaQuery = MediaQuery.of(bodyContext);
    final pageMediaQuery = removeSystemBottomInset(mediaQuery);
    final safeInsets = resolveTmuxBarSafeInsets(mediaQuery);

    return ColoredBox(
      color: terminalTheme.background,
      child: CustomMultiChildLayout(
        delegate: _ProppedTerminalLayoutDelegate(
          topPageHeight: topPageHeight,
          foldThickness: fold.thickness,
          onTerminalSize: (size) {
            _terminalViewportLayoutSize = size;
            _terminalViewportReservedWidth = 0;
            _terminalViewportReservedBottomPadding = 0;
          },
        ),
        children: [
          LayoutId(
            id: _ProppedTerminalSlot.terminal,
            child: MediaQuery(
              data: pageMediaQuery,
              child: withFindBar(
                _overlayUploadProgressStrip(
                  _buildTerminalView(terminalTheme, isMobile, connectionState),
                  applyBottomSafeArea: false,
                ),
              ),
            ),
          ),
          // After the terminal and before the navigator, as focus traverses.
          if (controls != null)
            LayoutId(
              id: _ProppedTerminalSlot.controls,
              child: MediaQuery(data: pageMediaQuery, child: controls),
            ),
          LayoutId(
            id: _ProppedTerminalSlot.navigator,
            child: MediaQuery(
              // The padding below already clears the side insets.
              data: (keyboardToolbar == null ? mediaQuery : pageMediaQuery)
                  .removePadding(removeLeft: true, removeRight: true),
              child: Padding(
                padding: EdgeInsets.only(
                  left: safeInsets.left,
                  right: safeInsets.right,
                ),
                // The bar watches the mux windows, so it stays mounted even
                // when a tall keyboard leaves the page too short to show it.
                // Without a mux the page is a keyboard deck.
                child: ClipRect(
                  child: !showsMuxNavigator
                      ? _TerminalKeyboardDeck(onShowKeyboard: onShowKeyboard)
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            // Without room for a row, the navigator leaves
                            // focus and semantics, and the keys offer
                            // Windows in its place.
                            final covered =
                                constraints.maxHeight <
                                _ProppedTerminalLayoutDelegate
                                    .navigatorUsableHeight;
                            _handleProppedNavigatorCovered(covered);
                            return ExcludeFocus(
                              excluding: covered,
                              child: ExcludeSemantics(
                                excluding: covered,
                                child: OverflowBox(
                                  alignment: Alignment.topCenter,
                                  minHeight: _ProppedTerminalLayoutDelegate
                                      .navigatorMinHeight,
                                  maxHeight: max(
                                    _ProppedTerminalLayoutDelegate
                                        .navigatorMinHeight,
                                    constraints.maxHeight,
                                  ),
                                  child: _buildTmuxExpandableBar(
                                    theme,
                                    double.infinity,
                                    placement: TmuxBarPlacement.sidebar,
                                    pinnedOpen: true,
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ),
            ),
          ),
          if (keyboardToolbar != null)
            LayoutId(id: _ProppedTerminalSlot.toolbar, child: keyboardToolbar),
        ],
      ),
    );
  }

  /// Records, from the propped navigator's layout, whether the keyboard
  /// covers it. Keyboard focus on one of its rows goes back to the input.
  void _handleProppedNavigatorCovered(bool covered) {
    if (covered == _proppedNavigatorCovered) return;
    if (covered && _isFocusWithinTmuxBar()) {
      _restoreKeyboardInputFocusIfLost();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && covered != _proppedNavigatorCovered) {
        setState(() => _proppedNavigatorCovered = covered);
      }
    });
  }

  // Rebuilds so the keyboard toggle button reflects the current
  // input-connection state even when the platform bottom inset does not change
  // (e.g. a stale inset equal to the keyboard height). Deferred to a post-frame
  // callback so it is safe to trigger from focus/build-phase changes.
  void _handleTerminalKeyboardVisibilityChanged() {
    if (_keyboardVisibilityRebuildScheduled || !mounted) {
      return;
    }
    _keyboardVisibilityRebuildScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _keyboardVisibilityRebuildScheduled = false;
      if (mounted) {
        setState(() {});
      }
    });
  }

  /// Toggles the system keyboard visibility on mobile platforms.
  void _toggleSystemKeyboard(bool isVisible) {
    unawaited(
      ref
          .read(telemetryServiceProvider)
          .logSystemKeyboardToggled(visible: !isVisible),
    );
    if (isVisible) {
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
      _terminalFocusNode.unfocus();
    } else {
      // Explicit user action — always show the keyboard regardless of the
      // tap-to-show setting.
      _restoreTerminalFocus(forceShowSystemKeyboard: true);
    }
  }

  /// Closes the native composer, keyboard and focus together, or focuses it
  /// with the keyboard up.
  void _toggleNativeComposerKeyboard(bool isOpen) {
    unawaited(
      ref
          .read(telemetryServiceProvider)
          .logSystemKeyboardToggled(visible: !isOpen),
    );
    if (isOpen) {
      _nativeComposerFocusController.dismissKeyboard();
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    } else {
      _nativeComposerFocusController.showKeyboard();
    }
  }

  void _toggleKeyboardToolbar() {
    final nextValue = !_showKeyboardToolbar;
    final shouldRestoreSystemKeyboard =
        _isMobilePlatform &&
        (_terminalTextInputController.isKeyboardVisible ||
            MediaQuery.viewInsetsOf(context).bottom > 0);
    unawaited(
      ref
          .read(telemetryServiceProvider)
          .logKeyboardToolbarToggled(enabled: nextValue),
    );
    setState(() => _showKeyboardToolbar = nextValue);
    unawaited(
      ref
          .read(showKeyboardToolbarNotifierProvider.notifier)
          .setVisible(visible: nextValue),
    );
    if (shouldRestoreSystemKeyboard) {
      if (_showsChat) {
        _nativeComposerFocusController.showKeyboard();
      } else {
        _restoreTerminalFocus(forceShowSystemKeyboard: true);
      }
    }
  }

  /// Restores focus to the terminal after a UI interaction.
  ///
  /// When [showSystemKeyboard] is `true` the soft keyboard is shown only if
  /// the tap-to-show-keyboard setting permits it.  Use
  /// [forceShowSystemKeyboard] to bypass the setting (e.g. the explicit
  /// toolbar keyboard toggle).
  void _restoreTerminalFocus({
    bool showSystemKeyboard = false,
    bool forceShowSystemKeyboard = false,
  }) {
    if (!mounted) {
      return;
    }
    final restoreGeneration = _terminalFocusRestoreGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || restoreGeneration != _terminalFocusRestoreGeneration) {
        return;
      }
      _terminalTextInputController.resetImeCompletions();
      _terminalFocusNode.requestFocus();
      final shouldShowKeyboard =
          forceShowSystemKeyboard ||
          (showSystemKeyboard && ref.read(tapToShowKeyboardNotifierProvider));
      if (shouldShowKeyboard && _isMobilePlatform) {
        _terminalTextInputController.requestKeyboard();
      }
    });
  }

  bool _temporarilyDismissTerminalKeyboard() {
    if (!_isMobilePlatform) {
      return false;
    }
    final shouldRestore = _shouldRestoreTerminalKeyboardAfterTemporaryDismissal;
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    _terminalFocusNode.unfocus();
    return shouldRestore;
  }

  bool get _shouldRestoreTerminalKeyboardAfterTemporaryDismissal =>
      _isMobilePlatform &&
      _terminalFocusNode.hasFocus &&
      _terminalTextInputController.isKeyboardVisible;

  void _restoreTemporarilyDismissedTerminalKeyboard(bool shouldRestore) {
    if (!shouldRestore || !mounted) {
      return;
    }
    _restoreTerminalFocus(forceShowSystemKeyboard: true);
  }

  bool _dismissTerminalKeyboardForAppBackground() {
    if (!_isMobilePlatform) {
      return false;
    }
    final wasKeyboardVisible = _terminalTextInputController.isKeyboardVisible;
    final shouldRestore = wasKeyboardVisible && _terminalFocusNode.hasFocus;
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    if (wasKeyboardVisible) {
      _terminalFocusNode.unfocus();
    }
    return shouldRestore;
  }

  void _handleKeyboardToolbarKeyPressed() {
    unawaited(
      ref
          .read(telemetryServiceProvider)
          .logKeyboardToolbarKeyPressed(
            hasModifier:
                _toolbarController.isCtrlActive ||
                _toolbarController.isAltActive ||
                _toolbarController.isShiftActive,
          ),
    );
    _handleTerminalUserInput();
    _terminalTextInputController.clearImeBuffer();
  }

  void _handleTerminalScaleStart(double currentFontSize) {
    _pinchBaseFontSize = currentFontSize;
    _pinchFontSize = currentFontSize;
    _lastPinchScale = 1;
    _isPinchZooming = false;
  }

  void _handleTerminalScaleUpdate(double scale, double currentFontSize) {
    final baseFontSize = _pinchBaseFontSize ?? currentFontSize;
    final displayedFontSize = _pinchFontSize ?? currentFontSize;
    final previousScale = _lastPinchScale ?? 1;
    final nextFontSize = applyTerminalScaleDelta(
      displayedFontSize,
      previousScale,
      scale,
    );
    if (_isPinchZooming && _pinchFontSize == nextFontSize) {
      return;
    }

    _isPinchZooming = true;
    _pinchFontSize = nextFontSize;
    _lastPinchScale = scale;
    final previewScale = baseFontSize > 0
        ? (nextFontSize / baseFontSize).clamp(0.4, 3.0)
        : 1.0;
    _pinchPreviewNotifier.value = (scale: previewScale, fontSize: nextFontSize);
  }

  void _handleTerminalScaleEnd() {
    final nextFontSize = _pinchFontSize;
    final connectionId = _connectionId;
    final shouldPersist =
        _isPinchZooming && nextFontSize != null && connectionId != null;
    _pinchPreviewNotifier.value = null;
    _isPinchZooming = false;
    _lastPinchScale = null;
    _pinchFontSize = null;
    _pinchBaseFontSize = null;
    if (shouldPersist) {
      setState(() {
        _sessionFontSizeOverride = nextFontSize;
      });
    }

    if (!shouldPersist) {
      return;
    }

    ref
        .read(activeSessionsProvider.notifier)
        .updateSessionFontSize(connectionId, nextFontSize);
  }

  Widget _buildTerminalTransientIndicator({
    required ThemeData theme,
    required String label,
  }) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withAlpha(220),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    ),
  );

  Widget _wrapTerminalShellCompletionOverlay(
    Widget child, {
    required ThemeData theme,
    required TerminalThemeData terminalTheme,
    required TextStyle terminalTextStyle,
  }) {
    final suggestions = _shellCompletionSuggestions;
    final anchorGlobalRect = _shellCompletionAnchorGlobalRect;
    if (suggestions.isEmpty || anchorGlobalRect == null) {
      return child;
    }

    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        wrapShellCompletionDismissibleTerminal(
          onDismiss: () => _hideShellCompletionPopup(resetPromptPrefix: false),
          child: child,
        ),
        Positioned.fill(
          child: LayoutBuilder(
            builder: (overlayContext, constraints) {
              final overlayObject = overlayContext.findRenderObject();
              if (overlayObject is! RenderBox || !overlayObject.hasSize) {
                // A LayoutBuilder has no size during its first layout, and
                // nothing else may rebuild it, which left a popup that
                // opened again after being hidden empty: build once more.
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    setState(() {});
                  }
                });
                return const SizedBox.shrink();
              }

              final anchor = Rect.fromPoints(
                overlayObject.globalToLocal(anchorGlobalRect.topLeft),
                overlayObject.globalToLocal(anchorGlobalRect.bottomRight),
              );
              final rowHeight = resolveShellCompletionPopupRowHeight(
                terminalTextStyle.fontSize ?? 14,
              );
              final layout = resolveShellCompletionPopupLayout(
                overlaySize: Size(constraints.maxWidth, constraints.maxHeight),
                anchor: anchor,
                suggestionCount: suggestions.length,
                rowHeight: rowHeight,
              );

              if (layout.width <= 0 || layout.maxHeight <= 0) {
                return const SizedBox.shrink();
              }

              return Stack(
                children: [
                  Positioned(
                    left: layout.left,
                    top: layout.top,
                    width: layout.width,
                    child: _buildShellCompletionPopup(
                      theme: theme,
                      terminalTheme: terminalTheme,
                      suggestions: suggestions,
                      rowHeight: rowHeight,
                      maxHeight: layout.maxHeight,
                      textStyle: terminalTextStyle,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildShellCompletionPopup({
    required ThemeData theme,
    required TerminalThemeData terminalTheme,
    required List<ShellCompletionSuggestion> suggestions,
    required double rowHeight,
    required double maxHeight,
    required TextStyle textStyle,
  }) {
    final popupColor = Color.alphaBlend(
      theme.colorScheme.surfaceTint.withValues(alpha: 0.08),
      theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.96),
    );
    final completionTextStyle = textStyle.copyWith(
      color: theme.colorScheme.onSurface,
    );

    return Material(
      color: popupColor,
      elevation: 10,
      shadowColor: Colors.black.withValues(alpha: 0.35),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(
          color: terminalTheme.foreground.withValues(alpha: 0.14),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(vertical: 3),
          shrinkWrap: true,
          itemCount: suggestions.length,
          separatorBuilder: (context, index) => Divider(
            height: 1,
            thickness: 1,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
          ),
          itemBuilder: (context, index) {
            final suggestion = suggestions[index];
            return InkWell(
              onTap: () => _acceptShellCompletion(suggestion),
              child: SizedBox(
                height: rowHeight,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    children: [
                      Icon(
                        _shellCompletionIcon(suggestion.kind),
                        size: min(
                          18,
                          max(14, (textStyle.fontSize ?? 14) + 1),
                        ).toDouble(),
                        color: terminalTheme.foreground.withValues(alpha: 0.76),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          suggestion.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: completionTextStyle,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  IconData _shellCompletionIcon(ShellCompletionSuggestionKind kind) =>
      switch (kind) {
        ShellCompletionSuggestionKind.history => Icons.history_rounded,
        ShellCompletionSuggestionKind.command => Icons.terminal_rounded,
        ShellCompletionSuggestionKind.directory => Icons.folder_outlined,
        ShellCompletionSuggestionKind.file => Icons.insert_drive_file_outlined,
      };

  Future<void> _showThemePicker() async {
    final currentId = _sessionThemeOverride?.id ?? _currentTheme?.id;
    final previousSessionThemeOverride = _sessionThemeOverride;
    final previousTheme = _resolveEffectiveTerminalTheme();
    final theme = await showThemePickerDialog(
      context: context,
      currentThemeId: currentId,
      onThemePreviewed: _previewThemeFromPicker,
      requestFocus: terminalOverlayRouteRequestFocus(context),
    );

    if (!mounted) {
      return;
    }

    if (theme == null) {
      _restoreThemePickerPreview(
        previousTheme: previousTheme,
        previousSessionThemeOverride: previousSessionThemeOverride,
      );
      return;
    }

    final isDark = _resolveTerminalThemeBrightness() == Brightness.dark;
    await _ensureSelectedThemeCanBeRestored(theme);
    if (!mounted) {
      return;
    }
    final monetizationState =
        ref.read(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final hasHostThemeAccess = monetizationState.allowsFeature(
      MonetizationFeature.hostSpecificThemes,
    );
    final connectionId = _connectionId;
    var hasSession = false;
    if (connectionId != null) {
      final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
      final session =
          (sessionsNotifier
                ..updateSessionTheme(connectionId, theme.id, isDark: isDark))
              .getSession(connectionId);
      if (session != null) {
        hasSession = true;
      }
    }
    _endAppThemeOverridePreview();
    setState(() => _sessionThemeOverride = theme);
    DiagnosticsLogService.instance.info(
      'terminal.theme',
      'picker_selected',
      fields: {
        'connectionId': connectionId,
        'isDark': isDark,
        'hasHostThemeAccess': hasHostThemeAccess,
        'hasSession': hasSession,
      },
    );
    _applyTerminalThemeToSession(
      theme,
      forceRemoteRefresh: true,
      reason: 'theme_picker',
    );

    // Scope the saved appearance to this project, independent of siblings
    // using the same SSH client.
    if (_host != null) {
      final project = _selectedProject ?? _activeSession()?.project;
      final destination = project == null ? 'Host' : 'Project';
      final scaffoldMessenger = ScaffoldMessenger.of(context);

      // Clear any existing snackbar first to prevent stacking
      scaffoldMessenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(child: Text('Theme: ${theme.name}')),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: () {
                    scaffoldMessenger.hideCurrentSnackBar();
                    _saveThemeToHost(theme, isDark: isDark, project: project);
                  },
                  child: Text(
                    hasHostThemeAccess
                        ? 'Save to $destination'
                        : 'Save to $destination (Pro)',
                  ),
                ),
              ],
            ),
            duration: const Duration(seconds: 6),
          ),
        );
    }
  }

  Future<void> _ensureSelectedThemeCanBeRestored(
    TerminalThemeData theme,
  ) async {
    if (!theme.isCustom || TerminalThemes.getById(theme.id) != null) {
      return;
    }
    final themeService = ref.read(terminalThemeServiceProvider);
    final existingTheme = await themeService.getThemeById(theme.id);
    if (existingTheme != null) {
      return;
    }
    await themeService.saveCustomTheme(theme.copyWith(isCustom: true));
    ref
      ..invalidate(allTerminalThemesProvider)
      ..invalidate(customTerminalThemesProvider);
  }

  void _previewThemeFromPicker(TerminalThemeData theme) {
    if (!mounted) {
      return;
    }
    setState(() => _sessionThemeOverride = theme);
    _lastBuildAppliedTheme = theme;
    _applyTerminalThemeToSession(theme, reason: 'theme_picker_preview');
    _previewAppThemeOverride(theme);
  }

  void _restoreThemePickerPreview({
    required TerminalThemeData previousTheme,
    required TerminalThemeData? previousSessionThemeOverride,
  }) {
    setState(() => _sessionThemeOverride = previousSessionThemeOverride);
    _lastBuildAppliedTheme = previousTheme;
    _applyTerminalThemeToSession(previousTheme, reason: 'theme_picker_cancel');
    _endAppThemeOverridePreview();
  }

  Future<void> _saveThemeToHost(
    TerminalThemeData theme, {
    required bool isDark,
    required HostProject? project,
  }) async {
    // The messenger can keep this snackbar alive after the terminal is closed.
    if (!mounted) return;
    final host = _host;
    if (host == null) return;
    final hasAccess = await requireMonetizationFeatureAccess(
      context: context,
      ref: ref,
      feature: MonetizationFeature.hostSpecificThemes,
      blockedAction: project == null
          ? 'Save this theme to the host'
          : 'Save this theme to the project',
      blockedOutcome: project == null
          ? 'Unlock Pro to keep this host on the selected terminal theme.'
          : 'Unlock Pro to keep this project on the selected terminal theme.',
    );
    if (!hasAccess || !mounted) {
      return;
    }

    final hostRepo = ref.read(hostRepositoryProvider);
    if (project != null) {
      final saved = await hostRepo.saveProjectTheme(
        host,
        project,
        theme.id,
        isDark: isDark,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            saved
                ? 'Theme saved to ${project.name}'
                : 'The project changed. Reopen it to save the theme.',
          ),
        ),
      );
      return;
    }
    final updatedHost = isDark
        ? host.copyWith(terminalThemeDarkId: drift.Value(theme.id))
        : host.copyWith(terminalThemeLightId: drift.Value(theme.id));

    await hostRepo.updateFields(
      updatedHost.id,
      isDark
          ? HostsCompanion(terminalThemeDarkId: drift.Value(theme.id))
          : HostsCompanion(terminalThemeLightId: drift.Value(theme.id)),
    );
    if (!mounted) return;
    _host = updatedHost;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Theme saved to ${updatedHost.label}')),
    );
  }

  Widget _buildConnectionIssueOverlay({
    required ThemeData theme,
    required Widget child,
    required String message,
    required bool showsDisconnectedOverlay,
  }) => Stack(
    fit: StackFit.expand,
    children: [
      ExcludeFocus(
        child: AbsorbPointer(
          child: VerticalBarRailSpaceScope(freeBand: null, child: child),
        ),
      ),
      SafeArea(
        top: false,
        bottom: false,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusLg),
                  border: Border.all(color: theme.colorScheme.outlineVariant),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.wifi_off_rounded,
                        size: 48,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        showsDisconnectedOverlay
                            ? 'Disconnected'
                            : 'Connection Error',
                        style: FluttyTheme.displayMono(
                          fontSize: 18,
                          color: theme.colorScheme.onSurface,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        message,
                        style: theme.textTheme.bodyMedium,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _isConnecting ? null : _reconnect,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Reconnect'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );

  /// [child] from before the connection was lost, with a note that says so.
  /// The note lies over it, so that nothing below it moves.
  Widget _buildReconnectingView(Widget child) {
    final theme = Theme.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        SafeArea(
          top: false,
          bottom: false,
          minimum: const EdgeInsets.all(8),
          child: Align(
            alignment: Alignment.topCenter,
            child: Semantics(
              container: true,
              liveRegion: true,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusLg),
                  border: Border.all(color: theme.colorScheme.outlineVariant),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          _isAutomaticReconnect
                              ? 'reconnecting…'
                              : 'connecting…',
                          style: FluttyTheme.monoStyle.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: _isConnecting
                            ? _cancelConnectionAttempt
                            : null,
                        icon: const Icon(Icons.close),
                        label: const Text('Cancel'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// A terminal without a connection takes no input.
  Widget _buildKeptTerminalView(Widget child) =>
      _buildReconnectingView(ExcludeFocus(child: AbsorbPointer(child: child)));

  Widget _connectionProgress(
    bool isCancellingConnection, {
    bool resolvingWindow = false,
  }) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      bottom: false,
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CursorBlock(size: 32),
            const SizedBox(height: 16),
            ValueListenableBuilder<bool>(
              valueListenable: _creatingWorktree,
              builder: (context, creatingWorktree, _) => Text(
                isCancellingConnection
                    ? 'cancelling…'
                    : creatingWorktree
                    ? AgentWorktreeCreatingIndicator.label
                    : _continuationTarget != null
                    ? 'resuming…'
                    : 'connecting…',
                style: FluttyTheme.monoStyle.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: isCancellingConnection || resolvingWindow
                  ? null
                  : _cancelConnectionAttempt,
              icon: const Icon(Icons.close),
              label: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTerminalView(
    TerminalThemeData terminalTheme,
    bool isMobile,
    SshConnectionState connectionState, {
    bool hostsActivityInBottomBar = false,
  }) {
    final theme = Theme.of(context);
    final connectionAttempt = ref.watch(
      connectionAttemptProvider(widget.hostId),
    );
    final showsDisconnectedOverlay =
        _connectionId != null &&
        !_isConnecting &&
        connectionState == SshConnectionState.disconnected;
    final overlayMessage = showsDisconnectedOverlay
        ? connectionAttempt?.latestMessage ?? _error ?? 'Connection closed'
        : _error;

    final resolvingWindow =
        _initialMonkeyMuxWindowWait != null &&
        _isTmuxActive &&
        _activeNativeAcpSessionKey == null &&
        _nativeAcpLaunchState == null &&
        overlayMessage == null;
    final isConnecting =
        _isConnecting ||
        resolvingWindow ||
        _returnsToShownChat && overlayMessage == null;
    final keepsView =
        isConnecting &&
        _returnsToShownView &&
        overlayMessage == null &&
        !(connectionAttempt?.isCancelling ?? false);
    if (keepsView && _shownChat != null) {
      return _buildReconnectingView(
        _buildEmbeddedNativeAgentView(
          _shownChat!,
          hostsActivityInBottomBar: hostsActivityInBottomBar,
          suppressStatusBanner: true,
          isReconnecting: true,
        ),
      );
    }
    final keptTerminal = keepsView ? _shownTerminal : null;
    _shownChat = null;
    _shownTerminal = null;
    if (isConnecting && keptTerminal == null) {
      _logAndroidTerminalContentDiagnostics(
        context,
        branch: 'connecting',
        connectionState: connectionState,
        showsDisconnectedOverlay: showsDisconnectedOverlay,
        hasOverlayMessage: overlayMessage != null,
        isMobile: isMobile,
      );
      final isCancellingConnection = connectionAttempt?.isCancelling ?? false;
      return _connectionProgress(
        isCancellingConnection,
        resolvingWindow: resolvingWindow,
      );
    }

    if (overlayMessage != null && _connectionId == null) {
      _logAndroidTerminalContentDiagnostics(
        context,
        branch: 'initial_error',
        connectionState: connectionState,
        showsDisconnectedOverlay: showsDisconnectedOverlay,
        hasOverlayMessage: true,
        isMobile: isMobile,
      );
      return SafeArea(
        top: false,
        bottom: false,
        child: BrandErrorState(
          title: _connectionCancelled
              ? 'Connection Cancelled'
              : 'Connection Error',
          message: overlayMessage,
          onRetry: _reconnect,
        ),
      );
    }

    final nativeAcpLaunchState = keptTerminal == null
        ? _nativeAcpLaunchState
        : null;
    if (nativeAcpLaunchState != null) {
      final startingView = _buildNativeAgentStartingView(nativeAcpLaunchState);
      return overlayMessage == null
          ? startingView
          : _buildConnectionIssueOverlay(
              theme: theme,
              child: startingView,
              message: overlayMessage,
              showsDisconnectedOverlay: showsDisconnectedOverlay,
            );
    }

    final activeNativeAcpSessionKey = keptTerminal == null
        ? _activeNativeAcpSessionKey
        : null;
    if (activeNativeAcpSessionKey != null) {
      _shownChat = activeNativeAcpSessionKey;
      final nativeView = _buildEmbeddedNativeAgentView(
        activeNativeAcpSessionKey,
        hostsActivityInBottomBar: hostsActivityInBottomBar,
        suppressStatusBanner: overlayMessage != null,
      );
      return overlayMessage == null
          ? nativeView
          : _buildConnectionIssueOverlay(
              theme: theme,
              child: nativeView,
              message: overlayMessage,
              showsDisconnectedOverlay: showsDisconnectedOverlay,
            );
    }

    // A legacy client can select a native placeholder without replaying it.
    // Keep any stale shell contents out of view until the user chooses a
    // terminal or explicitly opens this chat.
    final placeholder = _activeTerminalMuxWindow;
    if (overlayMessage == null &&
        keptTerminal == null &&
        _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        placeholder != null &&
        placeholder.isNativeAcp) {
      return SafeArea(
        top: false,
        bottom: false,
        child: Center(
          child: FilledButton.tonalIcon(
            icon: const Icon(Icons.chat_outlined),
            label: const Text('Open native chat'),
            onPressed: () => unawaited(
              _handleTmuxAction(
                TmuxOpenAcpWindowAction(
                  windowIndex: placeholder.index,
                  windowId: placeholder.id,
                  bridgeId: placeholder.nativeAcpBridgeId!,
                  providerId: placeholder.nativeAcpProviderId!,
                  workingDirectory: placeholder.currentPath,
                ),
              ),
            ),
          ),
        ),
      );
    }

    final terminal = _shownTerminal = keptTerminal ?? _terminal;

    // Use a session override when pinch-zoom has customized this connection.
    // Active pinch gestures preview via a GPU Transform.scale and commit on
    // scale end so pinch frames never rebuild font caches or reflow the PTY.
    final globalFontSize = ref.watch(fontSizeNotifierProvider);
    final storedFontSize = _sessionFontSizeOverride ?? globalFontSize;
    final fontSize = resolveTerminalFontSize(
      globalFontSize: globalFontSize,
      sessionFontSize: _sessionFontSizeOverride,
    );

    // Get font family from host (if set) or global settings
    final hostFont = _host?.terminalFontFamily;
    final globalFont = ref.watch(fontFamilyNotifierProvider);
    final fontFamily = hostFont ?? globalFont;
    final terminalFlutterTextStyle = _getTerminalFlutterTextStyle(
      fontFamily,
      fontSize,
    );
    final terminalTextStyle = _terminalStyleFrom(terminalFlutterTextStyle);
    final routeTouchScrollToTerminal = _routesTouchScrollToTerminal;
    final terminalPathLinksEnabled = ref.watch(
      terminalPathLinksNotifierProvider,
    );
    final terminalPathLinkUnderlinesEnabled = ref.watch(
      terminalPathLinkUnderlinesNotifierProvider,
    );
    final showsTerminalPathUnderlines =
        terminalPathLinksEnabled && terminalPathLinkUnderlinesEnabled;
    if (!showsTerminalPathUnderlines) {
      _hoveredTerminalPathUnderline = null;
      if (_isMobilePlatform && _visibleTerminalPathUnderlines.isNotEmpty) {
        _visibleTerminalPathUnderlines =
            const <
              ({String path, TerminalTextUnderline underline, Rect touchRect})
            >[];
      }
      if (_inlineUnderlinesNotifier.value.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) {
            return;
          }
          _syncInlineUnderlinesNotifier();
        });
      }
    }
    final keyboardAppearance = resolveTerminalKeyboardAppearance(terminalTheme);
    final clipsMonkeyMuxSharedGrid =
        _activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        ((_observedSession ?? _activeSession())
                ?.monkeyMuxViewportClippingEnabled ??
            false);
    _scrollbackSearch?.terminal = terminal;
    Widget terminalView = MonkeyTerminalView(
      key: _terminalViewKey,
      terminal,
      controller: _terminalController,
      scrollController: _terminalScrollController,
      scrollResetGeneration: _terminalScrollResetGeneration,
      resolveLinkTap: _resolveTerminalLinkTap,
      onLinkTapDown: _handleTerminalLinkTapDown,
      onLinkTap: _handleTerminalGestureLinkTap,
      suppressLongPressDragSelection: isMobile,
      liveOutputAutoScroll: _terminalLiveOutputAutoScrollEnabled,
      liveOutputAutoScrollListenable: _liveOutputAutoScrollNotifier,
      useSystemSelection: isMobile || _isNativeSelectionMode,
      systemSelectionContextMenuBuilder: _buildTerminalSelectionContextMenu,
      focusNode: _terminalFocusNode,
      cursorFocusNode: isMobile ? _terminalFocusNode : null,
      theme: terminalTheme.toXtermTheme(),
      textStyle: terminalTextStyle,
      inlineUnderlinesListenable: showsTerminalPathUnderlines
          ? _inlineUnderlinesNotifier
          : null,
      searchHits: _scrollbackSearch,
      bottomScrollClearance: _scrollbackSearchClearance,
      keyboardAppearance: keyboardAppearance,
      padding: terminalViewportPadding,
      resizeTerminalToViewport:
          !clipsMonkeyMuxSharedGrid && keptTerminal == null,
      notifyPixelSizeChanges: !clipsMonkeyMuxSharedGrid && keptTerminal == null,
      deleteDetection: !isMobile,
      autofocus: !isMobile,
      readOnly: _isRestartingActiveTerminalWindow || keptTerminal != null,
      hardwareKeyboardOnly: isMobile,
      // Let alt-buffer apps keep raw wheel events when they explicitly enable
      // mouse reporting, but fall back to synthetic arrows when they do not.
      simulateScroll: shouldUseSyntheticAltBufferScrollFallback(
        isUsingAltBuffer: _isUsingAltBuffer,
        terminalReportsMouseWheel: _terminalReportsMouseWheelForScroll,
        isAgentToolActive: _isAgentToolActive,
      ),
      touchScrollToTerminal: routeTouchScrollToTerminal,
      forceSgrTouchScroll: _forceSgrTouchScroll,
      onInsertText: isMobile
          ? null
          : (text) =>
                text.length <= 1 ? true : _confirmDesktopInsertedText(text),
      onPasteText: _pasteClipboard,
      onUserInput: _handleTerminalUserInput,
      onPromptCursorMove:
          _terminalTextInputController.resetImeForExternalCursorMove,
      onTapDown: (_, _) => _claimActiveMonkeyMuxClientFocus(),
    );

    if (_lastShowsTerminalPathUnderlines != showsTerminalPathUnderlines) {
      _lastShowsTerminalPathUnderlines = showsTerminalPathUnderlines;
      _shouldScheduleVisibleTerminalPathUnderlineRefreshFromBuild =
          showsTerminalPathUnderlines;
    }
    if (isMobile || terminalPathLinksEnabled) {
      terminalView = Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _handleTerminalPointerDown,
        onPointerMove: _handleTerminalPointerMove,
        onPointerUp: _handleTerminalPointerUp,
        onPointerCancel: _handleTerminalPointerCancel,
        child: terminalView,
      );
    }
    if (showsTerminalPathUnderlines) {
      if (_isMobilePlatform) {
        if (_shouldScheduleVisibleTerminalPathUnderlineRefreshFromBuild) {
          _shouldScheduleVisibleTerminalPathUnderlineRefreshFromBuild = false;
          _queueVisibleTerminalPathUnderlineRefresh();
        }
      } else {
        terminalView = MouseRegion(
          onHover: _handleTerminalPathHover,
          onExit: (_) => _clearHoveredTerminalPathUnderline(),
          child: terminalView,
        );
      }
    }

    if (isMobile) {
      terminalView = TextSelectionTheme(
        data: TextSelectionTheme.of(context).copyWith(
          selectionColor: terminalTheme.readableSelection,
          selectionHandleColor: terminalTheme.cursor,
        ),
        child: terminalView,
      );
    }

    final commandBlockSession =
        _sessionController.observedSession ?? _activeSession();
    final visibleCommandBlocks =
        !_isUsingAltBuffer && commandBlockSession != null
        ? commandBlockSession.terminalCommandMarkTracker.commandBlocks(
            fallbackWorkingDirectory: _currentTerminalPaneWorkingDirectory,
            includeCommand: false,
            includeOutput: false,
          )
        : const <TerminalCommandBlock>[];
    if (visibleCommandBlocks.isNotEmpty) {
      terminalView = Stack(
        fit: StackFit.expand,
        children: [
          terminalView,
          TerminalCommandGutterOverlay(
            blocks: visibleCommandBlocks,
            scrollController: _terminalScrollController,
            lineHeightResolver: () =>
                _terminalViewKey.currentState?.renderTerminal.lineHeight,
            topPadding: terminalViewportPadding.top,
            onSelectBlock: (block) =>
                unawaited(_openCommandBlockActions(block)),
          ),
        ],
      );
    }

    terminalView = _wrapTerminalShellCompletionOverlay(
      terminalView,
      theme: theme,
      terminalTheme: terminalTheme,
      terminalTextStyle: terminalFlutterTextStyle,
    );

    if (!isMobile) {
      _logAndroidTerminalContentDiagnostics(
        context,
        branch: overlayMessage == null ? 'terminal' : 'terminal_with_overlay',
        connectionState: connectionState,
        showsDisconnectedOverlay: showsDisconnectedOverlay,
        hasOverlayMessage: overlayMessage != null,
        isMobile: isMobile,
      );
      if (keptTerminal != null) return _buildKeptTerminalView(terminalView);
      return overlayMessage == null
          ? terminalView
          : _buildConnectionIssueOverlay(
              theme: theme,
              child: terminalView,
              message: overlayMessage,
              showsDisconnectedOverlay: showsDisconnectedOverlay,
            );
    }

    final mobileTerminalView =
        ValueListenableBuilder<({double scale, double fontSize})?>(
          valueListenable: _pinchPreviewNotifier,
          child: terminalView,
          builder: (context, preview, child) => Stack(
            fit: StackFit.expand,
            children: [
              ClipRect(
                child: Transform.scale(
                  scale: preview?.scale ?? 1.0,
                  child: child,
                ),
              ),
              if (preview != null)
                Positioned(
                  top: 12,
                  right: 12,
                  child: _buildTerminalTransientIndicator(
                    theme: theme,
                    label: '${preview.fontSize.toStringAsFixed(0)} pt',
                  ),
                ),
            ],
          ),
        );

    Widget terminalViewWithInput = TerminalTextInputHandler(
      key: _terminalInputKey,
      terminal: terminal,
      focusNode: _terminalFocusNode,
      controller: _terminalTextInputController,
      keyboardAppearance: keyboardAppearance,
      onUserInput: _handleTerminalUserInput,
      onPasteText: _pasteClipboard,
      onReviewInsertedText: _confirmKeyboardInsertion,
      buildReviewTextForInsertedText: _terminalCommandAfterInputDelta,
      resolveTextBeforeCursor: _terminalTextBeforeCursor,
      resolveTerminalKeyModifiers: () => (
        ctrl: _toolbarController.isCtrlActive,
        alt: _toolbarController.isAltActive,
        shift: _toolbarController.isShiftActive,
      ),
      consumeTerminalKeyModifiers: _toolbarController.consumeOneShot,
      applyTerminalTextInputModifiers:
          _toolbarController.applySystemKeyboardModifiers,
      hasActiveToolbarModifier: () =>
          _toolbarController.isCtrlActive || _toolbarController.isAltActive,
      isShellPromptActive: () => _isTerminalShellPromptActive,
      sensitiveInput: _detectedSensitiveKeyboardPrompt,
      readOnly:
          _isNativeSelectionMode ||
          overlayMessage != null ||
          keptTerminal != null ||
          _isRestartingActiveTerminalWindow,
      tapToShowKeyboard:
          ref.watch(tapToShowKeyboardNotifierProvider) &&
          !_isNativeSelectionMode &&
          overlayMessage == null &&
          !_isRestartingActiveTerminalWindow,
      showKeyboardOnFocus: false,
      child: TerminalPinchZoomGestureHandler(
        onPinchStart: () => _handleTerminalScaleStart(storedFontSize),
        onPinchUpdate: (scale) =>
            _handleTerminalScaleUpdate(scale, storedFontSize),
        onPinchEnd: _handleTerminalScaleEnd,
        child: mobileTerminalView,
      ),
    );

    if (keptTerminal != null) {
      terminalViewWithInput = _buildKeptTerminalView(terminalViewWithInput);
    } else if (overlayMessage != null) {
      terminalViewWithInput = _buildConnectionIssueOverlay(
        theme: theme,
        child: terminalViewWithInput,
        message: overlayMessage,
        showsDisconnectedOverlay: showsDisconnectedOverlay,
      );
    }

    _logAndroidTerminalContentDiagnostics(
      context,
      branch: overlayMessage == null
          ? 'mobile_terminal'
          : 'mobile_terminal_with_overlay',
      connectionState: connectionState,
      showsDisconnectedOverlay: showsDisconnectedOverlay,
      hasOverlayMessage: overlayMessage != null,
      isMobile: isMobile,
    );
    return terminalViewWithInput;
  }

  Widget _buildTerminalSelectionContextMenu(
    BuildContext _,
    SelectableRegionState selectableRegionState,
  ) {
    final selectionText = _currentTerminalSelectionText();
    VoidCallback selectionAction(void Function(String text) action) =>
        buildTerminalSelectionContextMenuAction(
          action: () {
            final text = selectionText;
            if (text == null) {
              return;
            }
            action(text);
          },
          hideToolbar: selectableRegionState.hideToolbar,
        );

    final buttonItems = buildTerminalSelectionContextMenuButtonItems(
      defaultItems: selectableRegionState.contextMenuButtonItems,
      onCopy: selectionAction((text) {
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logTerminalSelectionAction(action: 'copy'),
        );
        unawaited(
          _copySelectionText(
            text,
            clearTerminalSelection: true,
            restoreFocus: true,
          ),
        );
      }),
      onLookUp: selectionAction((text) {
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logTerminalSelectionAction(action: 'look_up'),
        );
        unawaited(_lookUpTerminalSelectionText(text));
      }),
      onSearchWeb: selectionAction((text) {
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logTerminalSelectionAction(action: 'search_web'),
        );
        unawaited(_searchWebForTerminalSelectionText(text));
      }),
      onShare: selectionAction((text) {
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logTerminalSelectionAction(action: 'share'),
        );
        unawaited(_shareTerminalSelectionText(text));
      }),
      onCreateSnippet: selectionText == null
          ? null
          : selectionAction((text) {
              unawaited(
                ref
                    .read(telemetryServiceProvider)
                    .logTerminalSelectionAction(action: 'create_snippet'),
              );
              unawaited(_createSnippetFromTerminalSelectionText(text));
            }),
      onPaste: () {
        selectableRegionState.hideToolbar();
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logTerminalSelectionAction(action: 'paste'),
        );
        unawaited(_pasteClipboard());
      },
    );
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: selectableRegionState.contextMenuAnchors,
      buttonItems: buttonItems,
    );
  }

  /// Hands the view one [TerminalStyle] instance until its inputs change; the
  /// render object clears its glyph caches whenever the style is replaced.
  TerminalStyle _terminalStyleFrom(TextStyle textStyle) {
    final cached = _terminalStyle;
    if (cached != null && _terminalStyleSource == textStyle) {
      return cached;
    }
    _terminalStyleSource = textStyle;
    return _terminalStyle = TerminalStyle.fromTextStyle(textStyle);
  }

  TextStyle? _terminalStyleSource;
  TerminalStyle? _terminalStyle;

  /// Resolves the terminal text style for the given font family and size.
  TextStyle _getTerminalFlutterTextStyle(String fontFamily, double fontSize) =>
      resolveMonospaceTextStyle(
        fontFamily,
        platform: Theme.of(context).platform,
        fontSize: fontSize,
      );

  Future<void> _openConnectionFileBrowser() => _runExclusiveTerminalAction(
    _TerminalExclusiveAction.sftpBrowser,
    () async {
      final connectionId = _connectionId;
      if (connectionId == null) {
        return;
      }

      final tmuxPaneDirectory = await _resolveCurrentTmuxPaneDirectory();
      if (!mounted) {
        return;
      }
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logSftpOpenedFromTerminal(
              hasWorkingDirectory: _workingDirectoryPath != null,
              hasTmuxPaneDirectory: tmuxPaneDirectory != null,
            ),
      );

      // Prefer the last browser directory when opening from the toolbar. The
      // terminal cwd remains available for relative path resolution and as a
      // quick-jump inside the browser.
      final cwd = _workingDirectoryPath;
      final rememberedPath = ref.read(
        sftpBrowserLastPathsProvider,
      )[(hostId: widget.hostId, connectionId: connectionId)];
      final initialPath = rememberedPath ?? cwd;
      final shouldRestoreKeyboard = _temporarilyDismissTerminalKeyboard();
      try {
        _pathVerifier.disposeTerminalPathVerificationSftp();
        await context.pushNamed<String>(
          Routes.sftp,
          pathParameters: {'hostId': widget.hostId.toString()},
          queryParameters: _buildSftpBrowserQueryParameters(
            connectionId: connectionId,
            initialPath: initialPath,
            workingDirectory: cwd,
            tmuxPaneDirectory: tmuxPaneDirectory,
          ),
        );
      } finally {
        _restoreTemporarilyDismissedTerminalKeyboard(shouldRestoreKeyboard);
        _resetTerminalScrollAfterSftpBrowserClosed(
          focusAlreadyRestored: shouldRestoreKeyboard,
        );
      }
    },
  );

  Map<String, String> _buildSftpBrowserQueryParameters({
    int? connectionId,
    String? initialPath,
    String? workingDirectory,
    String? tmuxPaneDirectory,
    bool openInEditor = false,
    bool createIfMissing = false,
    bool literalPath = false,
  }) {
    final queryParameters = <String, String>{};

    void addParameter(String key, String? value) {
      if (value == null) {
        return;
      }
      queryParameters[key] = value;
    }

    addParameter('connectionId', connectionId?.toString());
    addParameter('path', initialPath);
    addParameter('cwd', workingDirectory);
    addParameter('connectionCwd', _connectionOpenedWorkingDirectory);
    addParameter('tmuxCwd', tmuxPaneDirectory);
    if (openInEditor) {
      queryParameters['edit'] = '1';
    }
    if (createIfMissing) {
      queryParameters['create'] = '1';
    }
    if (literalPath) {
      queryParameters['literal'] = '1';
    }

    return queryParameters;
  }

  Future<({TmuxPaneContext? context, bool discarded})>
  _queryCurrentTmuxPaneContext() async {
    final connectionId = _connectionId;
    final sessionName = _tmuxSessionName;
    if (!_isTmuxActive || connectionId == null || sessionName == null) {
      return (context: null, discarded: false);
    }

    final session = _sessionsNotifier?.getSession(connectionId);
    if (session == null) {
      return (context: null, discarded: false);
    }

    final backend = _activeTerminalConnectionBackend(session);
    final windowKey = resolveTmuxBarActiveWindowKey(
      _currentTmuxWindowsSnapshot,
    );
    TmuxPaneContext? paneContext;
    try {
      paneContext = await backend.currentPaneContext();
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
      // The directory hint is optional. A control timeout or rejected
      // command shouldn't prevent the file browser or changes sheet from opening.
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'pane_directory_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (!_ownsTerminalConnectionBackend(session, backend, windowKey)) {
        return (context: null, discarded: true);
      }
      return (context: null, discarded: false);
    }
    if (!_ownsTerminalConnectionBackend(session, backend, windowKey)) {
      return (context: null, discarded: true);
    }
    final paneDirectory = normalizeSftpAbsolutePath(paneContext?.currentPath);
    final paneCommand = paneContext?.currentCommand?.trim();
    if (paneDirectory != null &&
        mounted &&
        (paneDirectory != _tmuxWorkingDirectory ||
            paneCommand != _tmuxCurrentCommand)) {
      setState(() {
        _tmuxWorkingDirectory = paneDirectory;
        _tmuxCurrentCommand = paneCommand == null || paneCommand.isEmpty
            ? null
            : paneCommand;
      });
    }
    if (paneContext == null) {
      return (context: null, discarded: false);
    }
    return (
      context: TmuxPaneContext(
        currentPath: paneDirectory ?? paneContext.currentPath,
        currentCommand: paneCommand,
        worktreePath: paneContext.worktreePath,
        worktreePaths: paneContext.worktreePaths,
      ),
      discarded: false,
    );
  }

  Future<String?> _resolveCurrentTmuxPaneDirectory() async {
    final fallbackDirectory = normalizeSftpAbsolutePath(_tmuxWorkingDirectory);
    final result = await _queryCurrentTmuxPaneContext();
    if (result.discarded) {
      return null;
    }
    return normalizeSftpAbsolutePath(result.context?.currentPath) ??
        fallbackDirectory;
  }

  String? get _currentTerminalPaneWorkingDirectory {
    final muxPath = _activeTerminalMuxWindow?.currentPath?.trim();
    if (muxPath != null && muxPath.isNotEmpty) return muxPath;
    final shellPath = _workingDirectoryPath?.trim();
    if (shellPath != null && shellPath.isNotEmpty) return shellPath;
    final hostPath = _projectDirectory?.trim();
    if (hostPath != null && hostPath.isNotEmpty) return hostPath;
    return null;
  }

  Future<void> _scrollToCommandBlock(TerminalCommandBlock block) async {
    final viewState = _terminalViewKey.currentState;
    if (viewState == null || !_terminalScrollController.hasClients) return;
    final lineHeight = viewState.renderTerminal.lineHeight;
    if (!lineHeight.isFinite || lineHeight <= 0) return;
    final position = _terminalScrollController.position;
    final targetOffset = (block.startRow * lineHeight).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _isNavigatingCommandMarks = true;
    try {
      await _terminalScrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _isNavigatingCommandMarks = false;
    }
  }

  Future<void> _openLastCommandBlockActions() async {
    final session = _sessionController.observedSession ?? _activeSession();
    if (session == null) return;
    final block = session.terminalCommandMarkTracker.latestCommandBlock(
      fallbackWorkingDirectory: _currentTerminalPaneWorkingDirectory,
    );
    if (block == null) return;
    await _openCommandBlockActions(block);
  }

  Future<void> _openCommandBlocksList() async {
    final session = _sessionController.observedSession ?? _activeSession();
    if (session == null) return;
    final blocks = session.terminalCommandMarkTracker.commandBlocks(
      fallbackWorkingDirectory: _currentTerminalPaneWorkingDirectory,
    );
    if (blocks.isEmpty) return;
    final selected = await showTerminalCommandBlocksListSheet(
      context,
      blocks: blocks,
    );
    if (!mounted || selected == null) return;
    await _openCommandBlockActions(selected);
  }

  bool _isReadyForShellRerun() {
    if (_readCurrentConnectionState() != SshConnectionState.connected ||
        _isRestartingActiveTerminalWindow ||
        _isUsingAltBuffer) {
      return false;
    }
    final session = _sessionController.observedSession ?? _activeSession();
    if (session == null) return false;
    return session.terminalCommandMarkTracker.isAtIdlePrompt;
  }

  bool _matchesCommandBlockOrigin({
    required int? originConnectionId,
    required int? originGeneration,
    required int originMuxWindowGeneration,
  }) {
    if (originConnectionId == null || originGeneration == null) return false;
    if (_muxWindowChangeGeneration != originMuxWindowGeneration) return false;
    final current = _sessionController.observedSession ?? _activeSession();
    return current != null &&
        current.connectionId == originConnectionId &&
        current.terminalCommandMarkTracker.generation == originGeneration;
  }

  TerminalCommandBlock? _resolveFreshCommandBlock(
    TerminalCommandBlock block, {
    required int? originConnectionId,
    required int? originGeneration,
    required int originMuxWindowGeneration,
  }) {
    if (!_matchesCommandBlockOrigin(
      originConnectionId: originConnectionId,
      originGeneration: originGeneration,
      originMuxWindowGeneration: originMuxWindowGeneration,
    )) {
      return null;
    }
    final session = _sessionController.observedSession ?? _activeSession();
    if (session == null) return null;
    return session.terminalCommandMarkTracker.blockById(
      block.id,
      fallbackWorkingDirectory: _currentTerminalPaneWorkingDirectory,
    );
  }

  Future<void> _openCommandBlockActions(TerminalCommandBlock block) async {
    final originSession =
        _sessionController.observedSession ?? _activeSession();
    final originConnectionId = originSession?.connectionId;
    final originGeneration =
        originSession?.terminalCommandMarkTracker.generation;
    final originMuxWindowGeneration = _muxWindowChangeGeneration;
    final freshBlock =
        _resolveFreshCommandBlock(
          block,
          originConnectionId: originConnectionId,
          originGeneration: originGeneration,
          originMuxWindowGeneration: originMuxWindowGeneration,
        ) ??
        block;
    final hasMultilineDraft =
        originSession
            ?.terminalCommandMarkTracker
            .hasMultilinePendingPromptInput ??
        false;
    final shellReady = _isReadyForShellRerun();
    final canRerun =
        shellReady && !freshBlock.isCommandTruncated && !hasMultilineDraft;
    final rerunDisabledReason = !shellReady
        ? 'Wait for the shell prompt before rerunning'
        : hasMultilineDraft
        ? 'Clear or cancel the multiline input at the prompt first'
        : null;
    final action = await showTerminalCommandBlockActionSheet(
      context,
      block: freshBlock,
      canRerun: canRerun,
      rerunDisabledReason: rerunDisabledReason,
      onJumpToBlock: () {
        final target = _resolveFreshCommandBlock(
          freshBlock,
          originConnectionId: originConnectionId,
          originGeneration: originGeneration,
          originMuxWindowGeneration: originMuxWindowGeneration,
        );
        if (target != null) {
          unawaited(_scrollToCommandBlock(target));
        }
      },
    );
    if (!mounted || action == null) return;
    final resolvedBlock = _resolveFreshCommandBlock(
      freshBlock,
      originConnectionId: originConnectionId,
      originGeneration: originGeneration,
      originMuxWindowGeneration: originMuxWindowGeneration,
    );
    final latestBlock = resolvedBlock ?? freshBlock;
    switch (action) {
      case TerminalCommandBlockAction.copyOutput:
        final payload = latestBlock.hasOutput
            ? latestBlock.output
            : latestBlock.command;
        if (payload.isEmpty) return;
        await Clipboard.setData(ClipboardData(text: payload));
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              latestBlock.hasOutput
                  ? 'Copied command output'
                  : 'Copied command to clipboard',
            ),
          ),
        );
      case TerminalCommandBlockAction.rerun:
        if (resolvedBlock == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'The active terminal pane changed before rerunning.',
                ),
              ),
            );
          }
          return;
        }
        await _rerunCommandBlock(
          resolvedBlock,
          originConnectionId: originConnectionId,
          originGeneration: originGeneration,
          originMuxWindowGeneration: originMuxWindowGeneration,
        );
      case TerminalCommandBlockAction.saveAsSnippet:
        if (!latestBlock.hasCommand) return;
        await context.pushNamed<void>(
          Routes.snippetAdd,
          extra: buildSnippetPrefillFromTerminalSelection(latestBlock.command),
        );
      case TerminalCommandBlockAction.escalateToAgent:
        await _escalateCommandBlockToAgent(latestBlock);
    }
  }

  Future<void> _rerunCommandBlock(
    TerminalCommandBlock block, {
    required int? originConnectionId,
    required int? originGeneration,
    required int originMuxWindowGeneration,
  }) async {
    final command = block.command.trimRight();
    if (command.trim().isEmpty) return;
    if (block.isCommandTruncated) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Command was truncated and cannot be rerun safely.'),
          ),
        );
      }
      return;
    }
    if (!_matchesCommandBlockOrigin(
      originConnectionId: originConnectionId,
      originGeneration: originGeneration,
      originMuxWindowGeneration: originMuxWindowGeneration,
    )) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('The active terminal pane changed before rerunning.'),
          ),
        );
      }
      return;
    }
    final session = _sessionController.observedSession ?? _activeSession();
    if (session == null || !_isReadyForShellRerun()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Wait for the shell prompt before rerunning.'),
          ),
        );
      }
      return;
    }
    if (session.terminalCommandMarkTracker.hasMultilinePendingPromptInput) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Clear or cancel the multiline input at the shell prompt before '
              'rerunning.',
            ),
          ),
        );
      }
      return;
    }
    final hasExistingInput =
        session.terminalCommandMarkTracker.hasPendingPromptInput;
    if (hasExistingInput) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Replace current input?'),
          content: const Text(
            'There is unfinished input at the shell prompt. Replace it and '
            'rerun this command?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Replace & Rerun'),
            ),
          ],
        ),
      );
      if (!mounted ||
          replace != true ||
          !_matchesCommandBlockOrigin(
            originConnectionId: originConnectionId,
            originGeneration: originGeneration,
            originMuxWindowGeneration: originMuxWindowGeneration,
          ) ||
          !_isReadyForShellRerun() ||
          session.terminalCommandMarkTracker.hasMultilinePendingPromptInput) {
        return;
      }
    }
    _handleTerminalUserInput();
    if (hasExistingInput) {
      // Clear any existing prompt input before pasting so the rerun command
      // does not concatenate onto unfinished text.
      if (session.remoteIsWindows) {
        _terminal.keyInput(TerminalKey.escape);
      } else {
        _terminal
          ..keyInput(TerminalKey.keyE, ctrl: true)
          ..keyInput(TerminalKey.keyU, ctrl: true);
      }
    }
    _terminal
      ..paste(command)
      ..keyInput(TerminalKey.enter);
    _terminalController.clearSelection();
    _restoreTerminalFocus(showSystemKeyboard: _isMobilePlatform);
    DiagnosticsLogService.instance.info(
      'terminal.command_block',
      'rerun',
      fields: {
        'connectionId': _connectionId,
        'hasExitCode': block.exitCode != null,
      },
    );
  }

  Future<void> _escalateCommandBlockToAgent(TerminalCommandBlock block) async {
    final session = _activeSession();
    final hostId = session?.hostId ?? _host?.id ?? widget.hostId;
    final paneCwd =
        block.workingDirectory ?? _currentTerminalPaneWorkingDirectory;
    final escalationContext = buildTerminalCommandEscalationContext(
      block: block,
      fallbackWorkingDirectory: paneCwd,
    );
    final manager = ref.read(acpSessionManagerProvider);
    final activeHostSessions = manager.state.sessions
        .where(
          (candidate) =>
              candidate.key.hostId == hostId && candidate.isOpenMuxWindow,
        )
        .toList(growable: false);
    DiagnosticsLogService.instance.info(
      'terminal.command_block',
      'escalate_to_agent',
      fields: {
        'connectionId': session?.connectionId,
        'failed': block.hasFailed,
        'hasExitCode': block.exitCode != null,
        'outputLines': block.outputLineCount,
        'activeChatCount': activeHostSessions.length,
      },
    );

    if (activeHostSessions.isNotEmpty) {
      final target = await showTerminalEscalationTargetSheet(
        context,
        activeSessions: activeHostSessions,
        preferredCwd: paneCwd,
      );
      if (!mounted || target == null) return;
      switch (target) {
        case TerminalEscalationExistingChat(:final sessionKey):
          ref
              .read(acpPendingComposerContextProvider.notifier)
              .enqueue(sessionKey, escalationContext);
          final matchingWindow = _terminalMuxWindows
              .where(
                (window) => window.nativeAcpBridgeId == sessionKey.bridgeId,
              )
              .firstOrNull;
          if (matchingWindow != null && session != null) {
            await _openServerOwnedNativeAcpWindow(
              session,
              windowIndex: matchingWindow.index,
              windowId: matchingWindow.id,
              bridgeId: matchingWindow.nativeAcpBridgeId!,
              providerId: matchingWindow.nativeAcpProviderId!,
              workingDirectory: matchingWindow.currentPath ?? paneCwd,
              requestedSessionId: sessionKey.acpSessionId.isNotEmpty
                  ? sessionKey.acpSessionId
                  : null,
            );
          } else {
            _openNativeAcpSession(sessionKey, allowWithoutMux: true);
          }
          return;
        case TerminalEscalationNewChat():
          break;
      }
    }

    if (!mounted) return;
    final launch = await showAcpNewSessionSheet(
      context,
      initialHostId: hostId,
      connectionId: session?.connectionId,
      initialWorkingDirectory: paneCwd,
      lockHost: true,
    );
    if (!mounted || launch == null) return;
    ref
        .read(acpPendingComposerContextProvider.notifier)
        .enqueue(launch.key, escalationContext);
    _openNativeAcpSession(launch.key, allowWithoutMux: true);
    final settle = _nativeAcpLaunchSettler();
    unawaited(launch.outcome.then((result) => settle(launch.key, result)));
  }

  Future<void> _jumpToPreviousCommandMark() async {
    final session = _sessionController.observedSession ?? _activeSession();
    final viewState = _terminalViewKey.currentState;
    if (session == null ||
        viewState == null ||
        !_terminalScrollController.hasClients) {
      return;
    }
    final lineHeight = viewState.renderTerminal.lineHeight;
    if (!lineHeight.isFinite || lineHeight <= 0) return;
    final position = _terminalScrollController.position;
    final currentTopRow = (position.pixels / lineHeight).floor();
    final commandMarkCount = session.terminalCommandMarkTracker.markCount;
    final continuesNavigation =
        _previousCommandNavigationConnectionId == session.connectionId &&
        _previousCommandNavigationMarkCount == commandMarkCount &&
        _previousCommandNavigationRow != null;
    final beforeRow = continuesNavigation
        ? _previousCommandNavigationRow!
        : position.pixels >= position.maxScrollExtent - 1
        ? _terminal.buffer.height
        : currentTopRow;
    final targetRow = session.terminalCommandMarkTracker.previousMarkRow(
      beforeRow,
    );
    if (targetRow == null) return;
    _previousCommandNavigationConnectionId = session.connectionId;
    _previousCommandNavigationRow = targetRow;
    _previousCommandNavigationMarkCount = commandMarkCount;
    final targetOffset = (targetRow * lineHeight).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _isNavigatingCommandMarks = true;
    try {
      await _terminalScrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _isNavigatingCommandMarks = false;
    }
  }

  void _openScrollbackSearch() {
    if (_scrollbackSearch case final search?) {
      search.requestFocus();
      return;
    }
    setState(() {
      _scrollbackSearch = TerminalScrollbackSearchController(
        terminal: _terminal,
        anchorRow: () => terminalViewportBottomRow(
          _terminalScrollController,
          lineHeight: _terminalLineHeight,
          obscuredBottom: _scrollbackSearchClearance,
        ),
      );
    });
  }

  void _closeScrollbackSearch() {
    final search = _scrollbackSearch;
    if (search == null || !mounted) {
      return;
    }
    setState(() => _scrollbackSearch = null);
    // The terminal view drops its listener in this frame's build.
    WidgetsBinding.instance.addPostFrameCallback((_) => search.dispose());
    _restoreTerminalFocus();
  }

  double get _terminalLineHeight =>
      _terminalViewKey.currentState?.renderTerminal.lineHeight ?? 0;

  Future<void> _exportScrollback() async {
    final anchorContext = _terminalOverflowMenuButtonKey.currentContext;
    await exportTerminalScrollback(
      context: context,
      terminal: _shownTerminal ?? _terminal,
      sharePositionOrigin: anchorContext == null
          ? null
          : terminalShareOriginFromContext(anchorContext),
    );
  }

  Future<void> _openAgentManagement() async {
    if (!await requireMonetizationFeatureAccess(
          context: context,
          ref: ref,
          feature: MonetizationFeature.agentManagement,
        ) ||
        !mounted) {
      return;
    }

    final connectionId = _connectionId;
    if (connectionId == null) return;
    final session = _sessionsNotifier?.getSession(connectionId);
    if (session == null || !mounted) return;

    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => AgentManagementScreen(
          session: session,
          hostLabel:
              _host?.label ??
              session.config.hostLabel ??
              session.config.hostname,
          onRuntimesRefreshed: (runtimes) =>
              _syncAgentUpdateStatus(session, runtimes),
          onProvidersRefreshed: () {
            _tmuxService.invalidateInstalledAgentTools(session.connectionId);
            unawaited(_tmuxService.prefetchInstalledAgentTools(session));
            if (mounted) setState(() {});
          },
        ),
      ),
    );
  }

  void _scheduleAgentUpdateCheck(
    SshSession session, {
    bool initialCheck = true,
  }) {
    _agentUpdateCheckTimer?.cancel();
    _agentUpdateCheckTimer = Timer(
      initialCheck ? const Duration(seconds: 2) : const Duration(minutes: 5),
      () async {
        if (!mounted || _connectionId != session.connectionId) return;
        if (!_wasBackgrounded &&
            (ModalRoute.of(context)?.isCurrent ?? false) &&
            _sessionsNotifier?.getState(session.connectionId) ==
                SshConnectionState.connected) {
          await _checkAgentUpdateStatus(session, forceRefresh: !initialCheck);
        }
        // Schedule after completion so slow SSH/registry calls cannot overlap.
        if (mounted && _connectionId == session.connectionId) {
          _scheduleAgentUpdateCheck(session, initialCheck: false);
        }
      },
    );
  }

  void _clearTerminalOutdatedAgentState() {
    _activeTerminalMuxWindow = null;
    _terminalMuxWindows = const <TmuxWindow>[];
    _terminalOutdatedConnectionId = null;
    _terminalOutdatedSessionName = null;
    _terminalOutdatedBackend = null;
    _terminalInstalledAgentVersions.clear();
    _terminalBaselineTracker.clear();
    _dismissedTerminalOutdatedOfferKey = null;
    _terminalIdleOfferTimer?.cancel();
    _terminalIdleOfferTimer = null;
    _terminalOutdatedRefreshTimer?.cancel();
    _terminalOutdatedRefreshTimer = null;
  }

  bool _hasCurrentTerminalOutdatedSnapshot(SshSession session) =>
      _isTmuxActive &&
      _connectionId == session.connectionId &&
      _tmuxStateConnectionId == session.connectionId &&
      _terminalOutdatedConnectionId == session.connectionId &&
      _tmuxSessionName != null &&
      _terminalOutdatedSessionName == _tmuxSessionName &&
      _terminalOutdatedBackend == _activeMuxBackend;

  bool _shouldBlockInputForRestartingTerminalWindow(SshSession session) {
    final target = _restartingTerminalWindowTarget;
    if (target == null || target.connectionId != session.connectionId) {
      return false;
    }
    if (!_isTmuxActive ||
        _tmuxStateConnectionId != session.connectionId ||
        _activeMuxBackend != target.backend ||
        _tmuxSessionName != target.sessionName) {
      return false;
    }
    final activeWindowKey =
        _activeTerminalMuxWindow?.stableKey ??
        resolveTmuxBarActiveWindowKey(_currentTmuxWindowsSnapshot);
    return activeWindowKey == null || activeWindowKey == target.windowStableKey;
  }

  bool get _isRestartingActiveTerminalWindow {
    final session = _activeSession();
    return session != null &&
        _shouldBlockInputForRestartingTerminalWindow(session);
  }

  void _applyAgentUpdateRuntimesToInstalledVersions(
    List<AgentRuntimeInfo> runtimes,
  ) {
    for (final runtime in runtimes) {
      if (runtime.status == AgentRuntimeStatus.checking ||
          runtime.status == AgentRuntimeStatus.failed) {
        continue;
      }
      final version = parseAgentVersion(runtime.installedVersion ?? '');
      if (version != null) {
        _terminalInstalledAgentVersions[runtime.definition.id] = version;
      } else {
        _terminalInstalledAgentVersions.remove(runtime.definition.id);
      }
    }
  }

  void _syncAgentUpdateStatus(
    SshSession session,
    List<AgentRuntimeInfo> runtimes,
  ) {
    // Session-owned state survives reopening a live terminal without rechecking.
    _agentUpdateRuntimes[session] = List.unmodifiable(runtimes);
    if (mounted && _hasCurrentTerminalOutdatedSnapshot(session)) {
      _applyAgentUpdateRuntimesToInstalledVersions(runtimes);
      _syncTerminalBaselines();
      _evaluateAndProbeActiveTerminalWindow(session, _activeTerminalMuxWindow);
    }
    if (mounted && _connectionId == session.connectionId) setState(() {});
  }

  void _onTerminalInstalledVersionsEvent(
    ({int connectionId, Map<String, String?> versions}) event,
  ) {
    if (!mounted ||
        _connectionId != event.connectionId ||
        _terminalOutdatedConnectionId != event.connectionId) {
      return;
    }
    final session = _activeSession();
    if (session == null || !_hasCurrentTerminalOutdatedSnapshot(session)) {
      return;
    }
    var changed = false;
    for (final entry in event.versions.entries) {
      final next = entry.value;
      if (next == null) {
        if (_terminalInstalledAgentVersions.remove(entry.key) != null) {
          changed = true;
        }
      } else if (_terminalInstalledAgentVersions[entry.key] != next) {
        _terminalInstalledAgentVersions[entry.key] = next;
        changed = true;
      }
    }
    if (changed) {
      _syncTerminalBaselines();
      setState(() {});
    }
  }

  String? _installedVersionForTerminalTool(AgentLaunchTool tool) {
    final definition = agentCliRuntimeDefinitionForTool(tool);
    if (definition == null) return null;
    return _terminalInstalledAgentVersions[definition.id];
  }

  void _syncTerminalBaselines() {
    if (_terminalMuxWindows.isNotEmpty) {
      _terminalBaselineTracker.syncWindows(
        _terminalMuxWindows,
        installedVersionForTool: _installedVersionForTerminalTool,
      );
      return;
    }
    final active = _activeTerminalMuxWindow;
    if (active == null) return;
    final tool = confirmedLiveTerminalAgentTool(active);
    _terminalBaselineTracker.syncWindow(
      active,
      installedVersion: tool == null
          ? null
          : _installedVersionForTerminalTool(tool),
    );
  }

  bool _canRestartTerminalWindow(SshSession session, TmuxWindow window) {
    if (window.isNativeAcp) return false;
    final sessionName = _tmuxSessionName;
    if (sessionName == null || sessionName.trim().isEmpty) return false;
    final tool = confirmedLiveTerminalAgentTool(window);
    if (tool == null) return false;
    if (_activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      return _monkeyMuxService.supportsWindowRestart(session, sessionName);
    }
    return isTerminalWindowResumableForRestart(window);
  }

  void _syncTerminalOutdatedAgentOffer(
    SshSession session,
    List<TmuxWindow> windows,
  ) {
    final sessionName = _tmuxSessionName;
    if (!_isTmuxActive ||
        _connectionId != session.connectionId ||
        _tmuxStateConnectionId != session.connectionId ||
        sessionName == null ||
        sessionName.trim().isEmpty) {
      return;
    }
    if (_terminalOutdatedConnectionId != session.connectionId ||
        _terminalOutdatedSessionName != sessionName ||
        _terminalOutdatedBackend != _activeMuxBackend) {
      _clearTerminalOutdatedAgentState();
      _terminalOutdatedConnectionId = session.connectionId;
      _terminalOutdatedSessionName = sessionName;
      _terminalOutdatedBackend = _activeMuxBackend;
      final knownRuntimes = _agentUpdateRuntimes[session];
      if (knownRuntimes != null) {
        _applyAgentUpdateRuntimesToInstalledVersions(knownRuntimes);
      }
    }
    _terminalMuxWindows = windows;
    final active = activeTmuxWindow(windows);
    final previous = _activeTerminalMuxWindow;
    // This screen shows the title of the attached terminal, not of the window.
    // Agents animate it, so a change of nothing else must not redraw it all.
    final activeChanged =
        previous != active &&
        (previous == null ||
            previous.copyWith(paneTitle: active?.paneTitle) != active ||
            previous.foregroundAgentTool != active?.foregroundAgentTool);
    _activeTerminalMuxWindow = active;
    _terminalBaselineTracker.syncWindows(
      windows,
      installedVersionForTool: _installedVersionForTerminalTool,
    );
    _evaluateAndProbeActiveTerminalWindow(session, active);
    if (activeChanged && mounted && _connectionId == session.connectionId) {
      setState(() {});
    }
  }

  void _evaluateAndProbeActiveTerminalWindow(
    SshSession session,
    TmuxWindow? active, {
    bool forceProbe = false,
  }) {
    _terminalIdleOfferTimer?.cancel();
    _terminalIdleOfferTimer = null;
    if (!_hasCurrentTerminalOutdatedSnapshot(session) ||
        active == null ||
        active.isNativeAcp ||
        !isTerminalWindowResumableForRestart(active) ||
        !_canRestartTerminalWindow(session, active)) {
      _terminalOutdatedRefreshTimer?.cancel();
      _terminalOutdatedRefreshTimer = null;
      return;
    }
    final tool = confirmedLiveTerminalAgentTool(active);
    final definition = tool == null
        ? null
        : agentCliRuntimeDefinitionForTool(tool);
    if (tool == null || definition == null) {
      _terminalOutdatedRefreshTimer?.cancel();
      _terminalOutdatedRefreshTimer = null;
      return;
    }
    final service = ref.read(agentManagementServiceProvider);
    _terminalInstalledVersionsSub ??= service.installedVersionsStream.listen(
      _onTerminalInstalledVersionsEvent,
    );
    final cached = service.cachedInstalledVersion(session, definition);
    if (cached != null) {
      _terminalInstalledAgentVersions[definition.id] = cached;
    }
    _syncTerminalBaselines();

    if (isTerminalWindowIdleForRestart(active)) {
      unawaited(
        service
            .probeInstalledVersion(
              session,
              definition,
              forceRefresh: forceProbe,
            )
            .then((probed) {
              if (!mounted || !_hasCurrentTerminalOutdatedSnapshot(session)) {
                return;
              }
              final bool changed;
              if (probed == null) {
                changed =
                    _terminalInstalledAgentVersions.remove(definition.id) !=
                    null;
              } else {
                changed =
                    _terminalInstalledAgentVersions[definition.id] != probed;
                _terminalInstalledAgentVersions[definition.id] = probed;
              }
              _syncTerminalBaselines();
              if (changed) {
                setState(() {});
              }
            }),
      );
      _scheduleTerminalOutdatedRefresh(session);
      return;
    }

    _terminalOutdatedRefreshTimer?.cancel();
    _terminalOutdatedRefreshTimer = null;
    if (active.needsLocalIdleRefresh) {
      final remainingSeconds = max(1, 16 - (active.idleSeconds ?? 0));
      _terminalIdleOfferTimer = Timer(Duration(seconds: remainingSeconds), () {
        _terminalIdleOfferTimer = null;
        if (!mounted || !_hasCurrentTerminalOutdatedSnapshot(session)) return;
        _evaluateAndProbeActiveTerminalWindow(
          session,
          _activeTerminalMuxWindow,
        );
        setState(() {});
      });
    }
  }

  void _scheduleTerminalOutdatedRefresh(SshSession session) {
    if (_terminalOutdatedRefreshTimer != null) return;
    _terminalOutdatedRefreshTimer = Timer(
      _terminalOutdatedVersionRefreshInterval,
      () {
        _terminalOutdatedRefreshTimer = null;
        if (!mounted || !_hasCurrentTerminalOutdatedSnapshot(session)) return;
        if (_wasBackgrounded || !(ModalRoute.of(context)?.isCurrent ?? false)) {
          _scheduleTerminalOutdatedRefresh(session);
          return;
        }
        _evaluateAndProbeActiveTerminalWindow(
          session,
          _activeTerminalMuxWindow,
          forceProbe: true,
        );
      },
    );
  }

  AgentOutdatedRestartOffer? _currentTerminalOutdatedRestartOffer() {
    if (_activeNativeAcpSessionKey != null ||
        _nativeAcpLaunchState != null ||
        !_isTmuxActive ||
        (_isTmuxBarExpanded && !_isTmuxBarDocked) ||
        _scrollbackSearch != null) {
      return null;
    }
    final session = _activeSession();
    final active = _activeTerminalMuxWindow;
    if (session == null ||
        active == null ||
        !_hasCurrentTerminalOutdatedSnapshot(session) ||
        !_canRestartTerminalWindow(session, active)) {
      return null;
    }
    final tool = confirmedLiveTerminalAgentTool(active);
    if (tool == null) return null;
    final installed = _installedVersionForTerminalTool(tool);
    final baseline = _terminalBaselineTracker.baselineFor(active);
    final offer = evaluateTerminalWindowOutdatedRestart(
      window: active,
      installedVersion: installed,
      fallbackRunningVersion: baseline,
    );
    if (offer == null ||
        offer.dismissalKey == _dismissedTerminalOutdatedOfferKey) {
      return null;
    }
    return offer;
  }

  Future<void> _restartOutdatedTerminalWindow(
    AgentOutdatedRestartOffer offer,
  ) async {
    final session = _activeSession();
    final sessionName = _tmuxSessionName;
    final active = _activeTerminalMuxWindow;
    final currentOffer = _currentTerminalOutdatedRestartOffer();
    if (session == null ||
        sessionName == null ||
        sessionName.trim().isEmpty ||
        active == null ||
        active.isNativeAcp ||
        currentOffer == null ||
        currentOffer.dismissalKey != offer.dismissalKey ||
        _restartingTerminalWindowTarget?.connectionId == session.connectionId) {
      return;
    }
    final backend = _activeMuxBackend;
    final target = (
      connectionId: session.connectionId,
      sessionName: sessionName,
      backend: backend,
      windowStableKey: active.stableKey,
    );
    setState(() => _restartingTerminalWindowTarget = target);
    try {
      TmuxWindow? restartedWindow;
      if (backend == RemoteMuxBackend.monkeyMux) {
        restartedWindow = await _monkeyMuxService.restartWindow(
          session,
          sessionName,
          windowId: active.id,
          windowIndex: active.index,
          startInYoloMode: _startClisInYoloMode,
        );
      } else {
        await _tmuxService.restartAgentWindow(
          session,
          sessionName,
          window: active,
          startInYoloMode: _startClisInYoloMode,
          extraFlags: _activeTmuxExtraFlags,
        );
      }
      if (_hasCurrentTerminalOutdatedSnapshot(session)) {
        _terminalBaselineTracker.invalidateWindow(active.stableKey);
      }
      if (!mounted) return;
      final stillOnOriginalWindow =
          _hasCurrentTerminalOutdatedSnapshot(session) &&
          _activeTerminalMuxWindow?.stableKey == active.stableKey;
      setState(() {
        if (restartedWindow != null &&
            restartedWindow.isActive &&
            stillOnOriginalWindow) {
          _activeTerminalMuxWindow = restartedWindow;
        }
        if (stillOnOriginalWindow ||
            _dismissedTerminalOutdatedOfferKey == offer.dismissalKey) {
          _dismissedTerminalOutdatedOfferKey = null;
        }
        if (_restartingTerminalWindowTarget == target) {
          _restartingTerminalWindowTarget = null;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Restarted ${offer.agentLabel} (${offer.installedVersion}).',
          ),
        ),
      );
      if (_connectionId == session.connectionId &&
          _activeNativeAcpSessionKey == null) {
        _focusKeyboardInput();
      }
    } on Object {
      if (!mounted) return;
      setState(() {
        if (_restartingTerminalWindowTarget == target) {
          _restartingTerminalWindowTarget = null;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not restart ${offer.agentLabel}.')),
      );
    } finally {
      if (_restartingTerminalWindowTarget == target) {
        _restartingTerminalWindowTarget = null;
      }
    }
  }

  Future<void> _checkAgentUpdateStatus(
    SshSession session, {
    bool forceRefresh = false,
  }) async {
    if ((!forceRefresh && _agentUpdateRuntimes[session] != null) ||
        !ref.read(agentUpdateNotificationsNotifierProvider)) {
      return;
    }
    if (!await ref
            .read(monetizationServiceProvider)
            .canUseFeature(MonetizationFeature.agentManagement) ||
        !mounted) {
      return;
    }
    final previous = _agentUpdateRuntimes[session];
    try {
      final service = ref.read(agentManagementServiceProvider);
      final runtimes = forceRefresh
          ? await service.checkForUpdates(session, forceRefresh: true)
          : await service.checkForUpdates(session);
      // Keep the existing dot while checking, or if the remote probe failed.
      // A manager refresh is newer than this background check.
      if (identical(_agentUpdateRuntimes[session], previous) &&
          (runtimes.isEmpty ||
              !runtimes.every(
                (runtime) => runtime.status == AgentRuntimeStatus.failed,
              ))) {
        _syncAgentUpdateStatus(session, runtimes);
      }
    } on Object {
      // Retry on the next interval without discarding the last known status.
    }
  }

  ({bool visible, bool enabled}) get _forceMonkeyMuxReloadMenuState {
    final session = _activeSession();
    final sessionName = _tmuxSessionName ?? session?.remoteMuxSessionName;
    return resolveForceMonkeyMuxReloadMenuState(
      backend: _activeMuxBackend,
      connected:
          !_isConnecting &&
          session != null &&
          _sessionsNotifier?.getState(session.connectionId) ==
              SshConnectionState.connected,
      hasLiveControlChannel:
          session != null &&
          sessionName != null &&
          _monkeyMuxService.hasLiveControlChannel(session, sessionName),
    );
  }

  /// Live state of the native chat currently shown in the terminal, if any.
  AcpSessionState? get _activeNativeAcpSessionState {
    final key = _activeNativeAcpSessionKey;
    if (key == null) return null;
    return ref.read(acpSessionManagerProvider).state.byKeyValue(key.value);
  }

  /// Whether the native chat on screen can load an earlier session in place.
  bool get _activeNativeAcpSessionResumesStoredSessions {
    final capabilities = _activeNativeAcpSessionState?.capabilities;
    return capabilities != null && acpAgentResumesStoredSessions(capabilities);
  }

  Future<void> _handleMenuAction(String action) async {
    switch (action) {
      case 'search_chat':
        _nativeChatActions.openSearch();
        break;
      case 'tasks_chat':
        _nativeChatActions.openTasks();
        break;
      case 'session_settings_chat':
        _nativeChatActions.openSettings();
        break;
      case 'model_providers_chat':
        _nativeChatActions.openModelProviders();
        break;
      case 'reconnect_chat':
        _nativeChatActions.reconnect();
        break;
      case 'export_chat':
        _nativeChatActions.exportTranscript();
        break;
      case 'resume_chat':
        _nativeChatActions.resumeSession();
        break;
      case 'restart_chat':
        _nativeChatActions.restartSession();
        break;
      case 'rename_chat':
        _nativeChatActions.renameSession();
        break;
      case 'fork_chat':
        _nativeChatActions.forkSession();
        break;
      case 'refresh_auth_chat':
        _nativeChatActions.refreshAuth();
        break;
      case 'sign_out_chat':
        _nativeChatActions.signOut();
        break;
      case 'drop_to_terminal':
        final session = _activeSession();
        final window = _activeNativeAcpMuxWindow;
        if (session != null && window != null) {
          await _demoteNativeAcpWindowToTerminal(
            session,
            window,
            nativeSession: _activeNativeAcpSessionState,
          );
        }
        break;
      case 'open_in_native_chat':
        final session = _activeSession();
        final window = _activeTerminalMuxWindow;
        if (session != null && window != null) {
          await _promoteTerminalWindowToNativeChat(session, window);
        }
        break;
      case 'snippets':
        await _showSnippetPicker();
        break;
      case 'change_theme':
        unawaited(_showThemePicker());
        break;
      case 'agent_management':
        await _openAgentManagement();
        break;
      case 'custom_instructions':
        await _openCustomInstructions();
        break;
      case 'open_port_forward_browser':
        await _openPortForwardBrowserFromTerminal();
        break;
      case 'port_forwards':
        await _openPortForwardsFromTerminal();
        break;
      case 'install_authorized_key':
        await _openInstallAuthorizedKey();
        break;
      case 'working_tree_changes':
        await _openWorkingTreeChanges();
        break;
      case 'linked_artifacts':
        await _openActiveLinkedArtifactsSheet();
        break;
      case 'force_monkeymux_reload':
        if (!_forceMonkeyMuxReloadMenuState.enabled) return;
        final sessionName =
            _tmuxSessionName ?? _activeSession()?.remoteMuxSessionName;
        if (sessionName == null || sessionName.trim().isEmpty) return;
        final request = MonkeyMuxForcedReloadRequest(sessionName.trim());
        _forcedMonkeyMuxReloadRequest = request;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Forcing MonkeyMux reload…')),
        );
        try {
          await _reconnect();
        } finally {
          request.cancel();
          if (identical(_forcedMonkeyMuxReloadRequest, request)) {
            _forcedMonkeyMuxReloadRequest = null;
          }
        }
        break;
      case 'toggle_device_debug':
        await _toggleDeviceDebug();
        break;
      case 'toggle_terminal_info':
        setState(() => _showsTerminalMetadata = !_showsTerminalMetadata);
        break;
      case 'toggle_tmux_bar':
        final shouldShowTmuxBar = !_showTmuxBar;
        if (!shouldShowTmuxBar) {
          _collapseTmuxBarIfExpanded();
          _syncHiddenMuxBarArtifactsWatch(shouldWatchOverride: true);
        }
        setState(() {
          _showTmuxBar = shouldShowTmuxBar;
          if (shouldShowTmuxBar) {
            _isTmuxSidebarExpanded = _stickySidebarExpanded;
          }
        });
        if (shouldShowTmuxBar) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _syncHiddenMuxBarArtifactsWatch();
            }
          });
        }
        break;
      case 'toggle_linked_artifact_pills':
        final notifier = ref.read(
          showLinkedArtifactPillsNotifierProvider.notifier,
        );
        await notifier.setEnabled(
          enabled: !ref.read(showLinkedArtifactPillsNotifierProvider),
        );
        break;
      case 'toggle_tap_keyboard':
        final notifier = ref.read(tapToShowKeyboardNotifierProvider.notifier);
        await notifier.setEnabled(
          enabled: !ref.read(tapToShowKeyboardNotifierProvider),
        );
        break;
      case 'toggle_shell_completions':
        final notifier = ref.read(shellCompletionsNotifierProvider.notifier);
        final enabled = !_shellCompletionsEnabled;
        await notifier.setEnabled(enabled: enabled);
        if (!enabled) {
          _hideShellCompletionPopup();
        }
        break;
      case 'native_select':
        _toggleNativeSelectionMode();
        break;
      case 'last_command':
        await _openLastCommandBlockActions();
        break;
      case 'command_blocks':
        await _openCommandBlocksList();
        break;
      case 'previous_command':
        await _jumpToPreviousCommandMark();
        break;
      case 'find_in_scrollback':
        _openScrollbackSearch();
        break;
      case 'export_scrollback':
        await _exportScrollback();
        break;
      case 'copy_working_directory':
        await _copyWorkingDirectory();
        break;
      case 'create_snippet':
        await _createSnippetFromSelection();
        break;
      case 'paste':
        await _pasteClipboard();
        break;
      case 'paste_media':
        await _pastePickedMedia();
        break;
      case 'paste_file':
        await _pastePickedFiles();
        break;
      case 'disconnect':
        await _disconnect();
        break;
    }
  }

  void _toggleNativeSelectionMode() {
    if (_isMobilePlatform) return;
    if (_isNativeSelectionMode) {
      _exitNativeSelectionMode();
    } else {
      _terminalController.clearSelection();
      _terminalFocusNode.unfocus();
      setState(() => _isNativeSelectionMode = true);
    }
  }

  void _exitNativeSelectionMode() {
    if (!mounted || !_isNativeSelectionMode) return;
    setState(() => _isNativeSelectionMode = false);
    _terminalController.clearSelection();
    _terminalFocusNode.requestFocus();
  }

  ({String text, List<int> columnOffsets}) _buildTerminalLineSnapshot(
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

    for (var i = 0; i < columnOffsets.length; i++) {
      if (columnOffsets[i] > resolvedLength) {
        columnOffsets[i] = resolvedLength;
      }
    }
    return (
      text: rawText.substring(0, resolvedLength),
      columnOffsets: columnOffsets,
    );
  }

  ({String text, List<int> columnOffsets}) _buildNativeSelectionLineSnapshot(
    BufferLine line,
    int viewWidth,
  ) => _buildTerminalLineSnapshot(
    line,
    viewWidth,
    preserveTrailingPadding: false,
  );
}

enum _ProppedTerminalSlot { terminal, controls, navigator, toolbar }

/// The connection screen's controls while it is propped up like a laptop: a
/// row of keys in the vertical bar's style, with Back at its start and the
/// keyboard key at its end, nearest the thumb.
///
/// It stands just below the fold, and above the keyboard while that covers
/// the bottom page, so the controls stay one reach from the keys.
class _ProppedTerminalControls extends StatelessWidget {
  const _ProppedTerminalControls({
    required this.leading,
    required this.trailing,
  });

  /// Keys at the start of the row.
  final List<Widget> leading;

  /// Keys at the end of the row, listed from start to end.
  final List<Widget> trailing;

  /// Space kept between the keys and the window's sides.
  static const double sidePadding = 12;

  /// The size of one key: the smallest touch target the platform allows,
  /// so Android's tabletop posture gets 48 dp keys.
  static double keyExtent(TargetPlatform platform) =>
      muxNavigatorMinTouchTarget(platform);

  /// How many keys fit across [width].
  static int capacityFor(double width, TargetPlatform platform) => max(
    0,
    ((width - 2 * sidePadding + verticalBarItemGap) /
            (keyExtent(platform) + verticalBarItemGap))
        .floor(),
  );

  static List<Widget> _spaced(List<Widget> keys) => [
    for (final (index, key) in keys.indexed) ...[
      if (index > 0) const SizedBox(width: verticalBarItemGap),
      key,
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extent = keyExtent(theme.platform);
    return Material(
      color: theme.colorScheme.surface,
      child: SafeArea(
        top: false,
        bottom: false,
        minimum: const EdgeInsets.symmetric(horizontal: sidePadding),
        // The gutter keeps the keys clear of the crease above or below.
        child: Padding(
          padding: const EdgeInsets.symmetric(
            vertical: displayFoldContentGutter,
          ),
          child: VerticalBarButtonTheme(
            child: Builder(
              builder: (context) {
                final size = WidgetStatePropertyAll(Size.square(extent));
                return IconButtonTheme(
                  data: IconButtonThemeData(
                    style: IconButtonTheme.of(context).style?.copyWith(
                      fixedSize: size,
                      minimumSize: size,
                      maximumSize: size,
                    ),
                  ),
                  child: SizedBox(
                    height: extent,
                    child: Row(
                      children: [
                        ..._spaced(leading),
                        const Spacer(),
                        ..._spaced(trailing),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// The bottom page of a fold propped up like a laptop when the session has
/// no window navigator for it: a keyboard deck. A tap raises the system
/// keyboard onto the page, below the terminal.
class _TerminalKeyboardDeck extends StatelessWidget {
  const _TerminalKeyboardDeck({required this.onShowKeyboard});

  final VoidCallback onShowKeyboard;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final mutedColor = colorScheme.onSurface.withAlpha(150);
    // The name says what the deck shows, so voice control matches it.
    return Semantics(
      button: true,
      label: 'Tap to type',
      hint: 'Shows the keyboard',
      onTap: onShowKeyboard,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onShowKeyboard,
          // A tall keyboard can leave the deck a sliver; the prompt shows
          // only when it fits.
          child: LayoutBuilder(
            builder: (context, constraints) => constraints.maxHeight < 96
                ? const SizedBox.expand()
                : Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.keyboard_alt_outlined,
                          size: 28,
                          color: mutedColor,
                        ),
                        const SizedBox(height: 12),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'tap to type',
                              style: FluttyTheme.monoStyle.copyWith(
                                color: mutedColor,
                              ),
                            ),
                            const SizedBox(width: 6),
                            const CursorBlock(size: 14),
                          ],
                        ),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

/// Stacks the terminal above the fold, and the controls, navigator and
/// keyboard toolbar below it.
class _ProppedTerminalLayoutDelegate extends MultiChildLayoutDelegate {
  _ProppedTerminalLayoutDelegate({
    required this.topPageHeight,
    required this.foldThickness,
    required this.onTerminalSize,
  });

  /// Height of the navigator's handle row, the least it is laid out at.
  static const double navigatorMinHeight = 56;

  /// Height that shows the handle and one window row. A shorter navigator
  /// counts as covered.
  static const double navigatorUsableHeight =
      navigatorMinHeight + kMinInteractiveDimension;

  /// Distance from the top of the body to the fold.
  final double topPageHeight;

  /// Height of the fold itself, left empty.
  final double foldThickness;

  /// Reports the terminal's size for the pre-layout viewport estimate.
  final ValueChanged<Size> onTerminalSize;

  @override
  void performLayout(Size size) {
    var toolbarHeight = 0.0;
    if (hasChild(_ProppedTerminalSlot.toolbar)) {
      toolbarHeight = layoutChild(
        _ProppedTerminalSlot.toolbar,
        BoxConstraints(
          minWidth: size.width,
          maxWidth: size.width,
          maxHeight: size.height,
        ),
      ).height;
      positionChild(
        _ProppedTerminalSlot.toolbar,
        Offset(0, size.height - toolbarHeight),
      );
    }
    final aboveToolbar = max(0, size.height - toolbarHeight).toDouble();
    final bottomPageTop = topPageHeight + foldThickness;
    // The controls head the bottom page while they fit there. A keyboard that
    // leaves them no room pushes them up to ride on it and the toolbar, and
    // they never straddle the fold.
    var controlsTop = bottomPageTop;
    var controlsBottom = bottomPageTop;
    if (hasChild(_ProppedTerminalSlot.controls)) {
      final controlsHeight = layoutChild(
        _ProppedTerminalSlot.controls,
        BoxConstraints.tightFor(width: size.width),
      ).height;
      if (bottomPageTop + controlsHeight > aboveToolbar) {
        controlsTop = max(
          0,
          min(aboveToolbar, topPageHeight) - controlsHeight,
        ).toDouble();
      }
      controlsBottom = controlsTop + controlsHeight;
      positionChild(_ProppedTerminalSlot.controls, Offset(0, controlsTop));
    }
    final controlsAboveFold = controlsTop < bottomPageTop;
    // The last terminal row stays a gutter clear of the crease. A keyboard
    // taller than the bottom page pushes the toolbar, or the controls on it,
    // above the fold; the terminal then ends there instead.
    final terminalHeight = max(
      0,
      controlsAboveFold
          ? controlsTop
          : min(topPageHeight - displayFoldContentGutter, aboveToolbar),
    ).toDouble();
    final terminalSize = Size(size.width, terminalHeight);
    layoutChild(
      _ProppedTerminalSlot.terminal,
      BoxConstraints.tight(terminalSize),
    );
    positionChild(_ProppedTerminalSlot.terminal, Offset.zero);
    onTerminalSize(terminalSize);

    final navigatorTop = min(
      controlsAboveFold ? bottomPageTop : controlsBottom,
      aboveToolbar,
    );
    layoutChild(
      _ProppedTerminalSlot.navigator,
      BoxConstraints.tight(Size(size.width, aboveToolbar - navigatorTop)),
    );
    positionChild(_ProppedTerminalSlot.navigator, Offset(0, navigatorTop));
  }

  @override
  bool shouldRelayout(_ProppedTerminalLayoutDelegate oldDelegate) =>
      oldDelegate.topPageHeight != topPageHeight ||
      oldDelegate.foldThickness != foldThickness;
}

class _TerminalConnectionStatusIcon extends StatelessWidget {
  const _TerminalConnectionStatusIcon({
    required this.label,
    required this.state,
    required this.isConnecting,
    required this.connectedThroughJumpHost,
    this.size = 20,
    this.background,
  });

  final String label;
  final SshConnectionState state;
  final bool isConnecting;
  final bool connectedThroughJumpHost;

  /// The glyph's size.
  final double size;

  /// The colour behind the glyph; the theme's surface when null.
  final Color? background;

  IconData get _icon {
    if (isConnecting &&
        (state == SshConnectionState.disconnected ||
            state == SshConnectionState.connecting)) {
      return Icons.sync;
    }

    switch (state) {
      case SshConnectionState.connected:
        return Icons.check_circle_outline;
      case SshConnectionState.connecting:
      case SshConnectionState.authenticating:
        return Icons.sync;
      case SshConnectionState.reconnecting:
        return Icons.sync_problem_outlined;
      case SshConnectionState.error:
        return Icons.error_outline;
      case SshConnectionState.disconnected:
        return Icons.link_off;
    }
  }

  Color _color(ColorScheme colorScheme) {
    if (isConnecting &&
        (state == SshConnectionState.disconnected ||
            state == SshConnectionState.connecting)) {
      return colorScheme.tertiary;
    }

    switch (state) {
      case SshConnectionState.connected:
        return colorScheme.onPrimaryContainer;
      case SshConnectionState.connecting:
      case SshConnectionState.authenticating:
      case SshConnectionState.reconnecting:
        return colorScheme.tertiary;
      case SshConnectionState.error:
      case SshConnectionState.disconnected:
        return colorScheme.error;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final background = this.background ?? colorScheme.surface;
    final hue = _color(colorScheme);
    // The glyph is the only sign of the state, so it keeps 3:1 against what
    // is behind it; a theme hue that falls short moves toward the text.
    final statusColor = contrastRatio(hue, background) >= 3
        ? hue
        : legibleDiffColor(
            hue,
            background: background,
            ink: colorScheme.onSurface,
          );

    final statusIcon = Icon(_icon, size: size, color: statusColor);

    return Semantics(
      label: 'Terminal connection status: $label',
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: connectedThroughJumpHost
            ? SizedBox.square(
                dimension: size + 4,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    statusIcon,
                    const Positioned(
                      right: 0,
                      bottom: 0,
                      child: _TerminalJumpHostIndicator(),
                    ),
                  ],
                ),
              )
            : statusIcon,
      ),
    );
  }
}

/// Tells the widgets that show the program's title that it changed.
class _TitleChanges extends ChangeNotifier {
  void notify() => notifyListeners();
}

/// The host a terminal is connected to, the connection's state and its
/// identity, on one line. It stands in for the title bar when the system
/// vertical bar takes the bar's controls.
class _TerminalIdentityLine extends StatelessWidget {
  const _TerminalIdentityLine({
    required this.title,
    required this.subtitle,
    required this.statusLabel,
    required this.status,
    this.statusWidth = 20,
    this.statusGap = 8,
  });

  /// The line's least height, which holds the host's name at the default
  /// text size.
  static const double minHeight = 28;

  static const double _titleFontSize = 13;

  /// A set line height makes the line's height depend on the text scale
  /// alone, so layouts can place the body below it before it lays out.
  static const double _lineHeight = 1.3;

  /// The line's height at [scaler]: [minHeight], or the host's name with
  /// 4 pt above and below once larger text needs more.
  static double heightFor(TextScaler scaler) =>
      max(minHeight, scaler.scale(_titleFontSize) * _lineHeight + 8);

  final String title;
  final String subtitle;

  /// The connection's state, as the status glyph shows it.
  final String statusLabel;

  /// The connection status glyph.
  final Widget status;

  /// The width the glyph is centred in, which fits its jump host badge.
  final double statusWidth;

  /// The space between the glyph and the text.
  final double statusGap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      header: true,
      label: [title, statusLabel, if (subtitle.isNotEmpty) subtitle].join(', '),
      excludeSemantics: true,
      child: Tooltip(
        message: subtitle.isEmpty ? title : '$title\n$subtitle',
        excludeFromSemantics: true,
        child: SizedBox(
          height: heightFor(MediaQuery.textScalerOf(context)),
          child: Row(
            children: [
              SizedBox(
                width: statusWidth,
                child: Center(child: status),
              ),
              SizedBox(width: statusGap),
              Expanded(
                // The subtitle trails, so the ellipsis cuts it before the
                // host's name.
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: title,
                        style: FluttyTheme.displayMono(
                          fontSize: _titleFontSize,
                          color: colorScheme.onSurface,
                        ).copyWith(height: _lineHeight),
                      ),
                      if (subtitle.isNotEmpty)
                        TextSpan(
                          text: '  $subtitle',
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 11,
                            height: _lineHeight,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TerminalJumpHostIndicator extends StatelessWidget {
  const _TerminalJumpHostIndicator();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Semantics(
      label: 'Connected through jump host',
      child: Tooltip(
        message: 'Connected through jump host',
        excludeFromSemantics: true,
        child: Container(
          width: 14,
          height: 14,
          decoration: BoxDecoration(
            color: colorScheme.onSurface,
            shape: BoxShape.circle,
            border: Border.all(color: colorScheme.surface),
          ),
          alignment: Alignment.center,
          child: Icon(Icons.alt_route, size: 9, color: colorScheme.surface),
        ),
      ),
    );
  }
}

class _TerminalProgressBar extends StatelessWidget {
  const _TerminalProgressBar({required this.progress});

  final TerminalProgress progress;

  String get _label => switch (progress.state) {
    TerminalProgressState.normal => 'Terminal task progress',
    TerminalProgressState.error => 'Terminal task progress, error',
    TerminalProgressState.indeterminate =>
      'Terminal task progress, indeterminate',
    TerminalProgressState.pausedOrWarning =>
      'Terminal task progress, paused or warning',
  };

  Color _color(ColorScheme colorScheme) => switch (progress.state) {
    TerminalProgressState.normal ||
    TerminalProgressState.indeterminate => colorScheme.primary,
    TerminalProgressState.error => colorScheme.error,
    TerminalProgressState.pausedOrWarning => colorScheme.tertiary,
  };

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final percentage = progress.percentage;
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final hasPercentage = percentage != null;
    final indicatorValue = hasPercentage
        ? progress.fraction
        : (disableAnimations ? 0.5 : null);

    return Semantics(
      label: _label,
      value: hasPercentage ? '$percentage' : null,
      minValue: hasPercentage ? '0' : null,
      maxValue: hasPercentage ? '100' : null,
      role: hasPercentage
          ? SemanticsRole.progressBar
          : SemanticsRole.loadingSpinner,
      child: ExcludeSemantics(
        // Moving, it repaints itself alone.
        child: RepaintBoundary(
          child: LinearProgressIndicator(
            key: const ValueKey<String>('terminal-osc-progress'),
            value: indicatorValue,
            minHeight: 3,
            color: _color(colorScheme),
            backgroundColor: colorScheme.surfaceContainerHighest,
          ),
        ),
      ),
    );
  }
}

class _TerminalStatusChip extends StatelessWidget {
  const _TerminalStatusChip({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.colorScheme,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: colorScheme.onSurfaceVariant),
            const SizedBox(width: 6),
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
