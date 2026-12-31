import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show SemanticsRole;

import 'package:flutter/foundation.dart'
    show ValueListenable, listEquals, mapEquals, visibleForTesting;
import 'package:flutter/rendering.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/terminal_chat_bridge.dart';
import '../../domain/models/terminal_progress.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/tmux_state.dart';
import '../../domain/models/window_linked_artifact.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_launch_preset_service.dart';
import '../../domain/services/agent_session_discovery_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/hidden_agent_tools.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/monkeymux_window_layout.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_error_policy.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../../domain/services/tmux_service.dart';
import '../models/acp_resumable_sessions.dart';
import '../shortcuts/app_shortcuts.dart';
import 'acp_mux_window_status_badge.dart';
import 'acp_native_badge.dart';
import 'acp_session_presentation.dart';
import 'agent_tool_icon.dart';
import 'ai_session_picker.dart';
import 'connection_window_status.dart';
import 'keyboard_list_navigation.dart';
import 'linked_artifacts_sheet.dart';
import 'mux_inbox.dart';
import 'mux_window_label.dart';
import 'mux_window_layout_controls.dart';
import 'panel_header.dart';
import 'premium_badge.dart';
import 'terminal_overlay_focus.dart';
import 'tmux_window_policy.dart';
import 'tmux_window_status_badge.dart';
import 'widget_memo.dart';
import 'window_title_viewer.dart';

export 'mux_window_layout_controls.dart' show muxWindowRowKey;
export 'tmux_window_policy.dart';

const _tmuxNavigatorDenseVisualDensity = VisualDensity(vertical: -2);
const _tmuxNavigatorTilePadding = EdgeInsets.symmetric(horizontal: 16);
// For a row that ends in the mode options button. Its 48 wide tap target already
// holds the dots 18 from the edge, about the margin of the icons opposite.
const _tmuxToolPickerOptionsTilePadding = EdgeInsets.only(left: 16);
const _tmuxNavigatorGroupTilePadding = EdgeInsets.only(left: 16, right: 16);
// Give four two-line windows and New window room on a short display.
const _tmuxNavigatorMaxHeightFactor = 0.67;
const _tmuxNavigatorMaxHeightCap = 560.0;
const _tmuxToolPickerMaxHeightFactor = 0.36;
const _tmuxToolPickerMaxHeightCap = 320.0;

/// Serializes window queries and owns snapshot invalidation and retry lifetime.
class TmuxWindowLoader {
  /// Creates a loader whose callbacks read the view's current session and state.
  TmuxWindowLoader({
    required Future<List<TmuxWindow>> Function() fetch,
    required List<TmuxWindow>? Function() currentWindows,
    required void Function(
      List<TmuxWindow>? windows,
      AsyncError? error, {
      required bool shouldRecover,
    })
    onChanged,
    required int Function() connectionId,
    bool Function()? acceptEmpty,
  }) : _fetch = fetch,
       _currentWindows = currentWindows,
       _onChanged = onChanged,
       _connectionId = connectionId,
       _acceptEmpty = acceptEmpty;

  final Future<List<TmuxWindow>> Function() _fetch;
  final List<TmuxWindow>? Function() _currentWindows;
  final void Function(
    List<TmuxWindow>?,
    AsyncError?, {
    required bool shouldRecover,
  })
  _onChanged;
  final int Function() _connectionId;
  final bool Function()? _acceptEmpty;
  bool _disposed = false;
  bool _loading = false;
  bool _pending = false;
  int _generation = 0;
  int _retryAttempts = 0;
  int _emptyReloads = 0;
  Timer? _retryTimer;
  List<TmuxWindowSnapshotEvent>? _snapshotsDuringFetch;

  /// Whether the result most recently passed to `onChanged` is a list the
  /// server returned, rather than earlier rows kept over an empty reply.
  bool get lastResultAuthoritative => _lastResultAuthoritative;
  bool _lastResultAuthoritative = false;

  void _resetRecovery() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempts = 0;
    _emptyReloads = 0;
  }

  /// Invalidates in-flight results when a full list arrives or the session
  /// changes.
  void invalidate() {
    _generation++;
    _resetRecovery();
  }

  /// Records a per-window snapshot the view has applied. Its fields are newer
  /// than an in-flight query's, but it cannot remove a closed window, so the
  /// query still decides membership and the snapshot is replayed onto it.
  void recordSnapshot(TmuxWindowSnapshotEvent event) {
    // Recovery is left alone: a snapshot cannot repair a failed or empty
    // structural list, so the scheduled reload that can remove closed
    // windows must still run.
    _snapshotsDuringFetch?.add(event);
  }

  /// Cancels retries and prevents queued or future queries from starting.
  void dispose() {
    _disposed = true;
    _pending = false;
    invalidate();
  }

  /// Reloads windows, coalescing concurrent requests into one follow-up query.
  Future<void> load() async {
    if (_disposed) return;
    if (_loading) {
      _pending = true;
      return;
    }
    _loading = true;
    final generation = ++_generation;
    final snapshots = _snapshotsDuringFetch = <TmuxWindowSnapshotEvent>[];
    try {
      List<TmuxWindow>? windows;
      AsyncError? error;
      try {
        windows = await _fetch();
      } on Object catch (caught, stackTrace) {
        error = AsyncError(caught, stackTrace);
      }
      _snapshotsDuringFetch = null;
      if (_disposed || generation != _generation) return;
      // Decided on the reply itself: a snapshot replayed onto an empty reply
      // would make a partial list look like a complete one.
      final isEmpty = windows?.isEmpty ?? false;
      if (snapshots.isNotEmpty && windows != null && !isEmpty) {
        // The query decides membership; the snapshots carry newer fields for
        // the windows it kept. A failed query still goes through recovery
        // below, because only a structural reload can drop closed windows.
        windows = snapshots.fold<List<TmuxWindow>>(
          windows,
          applyTmuxWindowChangeEvent,
        );
      }
      if (error == null) {
        if (isEmpty) {
          _emptyReloads++;
        } else {
          _resetRecovery();
        }
      }
      DiagnosticsLogService.instance.info(
        'tmux.windows',
        error == null ? 'reload_result' : 'reload_failed',
        fields: {
          'connectionId': _connectionId(),
          'generation': generation,
          'windowCount': windows?.length ?? 0,
          'consecutiveEmptyReloads': _emptyReloads,
          if (error != null) 'errorType': error.error.runtimeType,
        },
      );
      final acceptEmpty = isEmpty && (_acceptEmpty?.call() ?? false);
      if (isEmpty && !acceptEmpty) {
        final currentWindows = _currentWindows();
        windows = resolveTmuxReloadedWindows(
          shouldPreserveTmuxWindowSnapshotOnEmptyReload(
                currentWindows,
                consecutiveEmptyReloads: _emptyReloads,
              )
              ? currentWindows
              : null,
          windows!,
        );
      }
      final shouldRecover =
          !(_currentWindows()?.isNotEmpty ?? false) && _retryAttempts >= 1;
      _lastResultAuthoritative = error == null && (!isEmpty || acceptEmpty);
      _onChanged(windows, error, shouldRecover: shouldRecover);
      if (_disposed || generation != _generation || acceptEmpty) return;
      if ((isEmpty || error != null) && !(_retryTimer?.isActive ?? false)) {
        final delay = resolveTmuxWindowReloadRetryDelay(_retryAttempts++);
        DiagnosticsLogService.instance.warning(
          'tmux.windows',
          'retry_scheduled',
          fields: {
            'connectionId': _connectionId(),
            'attempt': _retryAttempts,
            'delayMs': delay.inMilliseconds,
          },
        );
        _retryTimer = Timer(delay, () {
          _retryTimer = null;
          unawaited(load());
        });
      }
    } finally {
      _loading = false;
      if (_pending && !_disposed) {
        _pending = false;
        unawaited(load());
      }
    }
  }
}

/// Confirms closing a tmux/MonkeyMux terminal window when enabled.
///
/// A confirmed "Don't ask me again" choice disables future prompts; cancelling
/// never changes the preference. The setting remains available in Settings.
Future<bool> confirmMuxWindowClose({
  required BuildContext context,
  required WidgetRef ref,
  required String title,
  bool isPinned = false,
}) async {
  final shouldConfirm = await ref
      .read(confirmMuxWindowCloseNotifierProvider.notifier)
      .initializedValue();
  if (!context.mounted) return false;
  if (!shouldConfirm) return true;
  // From a keyboard shortcut, Return confirms like a desktop default button.
  final focusConfirm = hardwareKeyboardOverlaysTakeFocus;
  var dontAskAgain = false;
  final result = await showDialog<({bool confirmed, bool dontAskAgain})>(
    context: context,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        scrollable: true,
        title: Text(isPinned ? 'Close pinned window?' : 'Close window?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isPinned
                  ? 'Close pinned window “$title”? Any running process will stop.'
                  : 'Close “$title”? Any running process will stop.',
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Don’t ask me again'),
              value: dontAskAgain,
              onChanged: (value) =>
                  setDialogState(() => dontAskAgain = value ?? false),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, (
              confirmed: false,
              dontAskAgain: false,
            )),
            child: const Text('Cancel'),
          ),
          FilledButton(
            autofocus: focusConfirm,
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(dialogContext, (
              confirmed: true,
              dontAskAgain: dontAskAgain,
            )),
            child: const Text('Close window'),
          ),
        ],
      ),
    ),
  );
  if (result?.confirmed != true) {
    return false;
  }
  if (result!.dontAskAgain) {
    await ref
        .read(confirmMuxWindowCloseNotifierProvider.notifier)
        .setEnabled(enabled: false);
  }
  return context.mounted;
}

String _telemetryMuxBackendName(RemoteMuxBackend backend) => switch (backend) {
  RemoteMuxBackend.auto => 'auto',
  RemoteMuxBackend.tmux => 'tmux',
  RemoteMuxBackend.monkeyMux => 'monkeymux',
};

/// Resolves a telemetry-safe agent tool identifier from a discovery/picker
/// display label or command string.
@visibleForTesting
String telemetryAgentToolName(String toolName) {
  final tool =
      agentDescriptorForLabel(toolName)?.tool ??
      agentLaunchToolForCommandText(toolName);
  return tool?.name ?? toolName.toLowerCase().replaceAll(' ', '_');
}

/// Maps known terminal agent tools to their matching ACP providers.
Map<AgentLaunchTool, String> nativeAcpProvidersByTool(
  List<AcpProvider> providers,
) => <AgentLaunchTool, String>{
  for (final tool in AgentLaunchTool.uiDisplayOrder)
    tool: ?acpProviderIdForAgentLaunchTool(tool, providers),
};

/// Maps known terminal agent tools to built-in ACP providers without I/O.
Map<AgentLaunchTool, String> builtinNativeAcpProvidersByTool() =>
    nativeAcpProvidersByTool(<AcpProvider>[
      for (final provider in acpBuiltinProviders) provider,
    ]);

/// Shows the tmux window navigator bottom sheet.
///
/// Returns the action the user selected, or `null` if dismissed. Opened from
/// a keyboard shortcut, the sheet takes focus on the row of what is on
/// screen, so arrows, Return and Esc drive it: the native session
/// [activeNativeAcpSessionKey] when one fills the viewport, otherwise the
/// active window.
Future<TmuxNavigatorAction?> showTmuxNavigator({
  required BuildContext context,
  required SshSession session,
  required String tmuxSessionName,
  required RemoteMuxBackend remoteMuxBackend,
  required RemoteMultiplexerService remoteMultiplexerService,
  required bool isProUser,
  required bool startClisInYoloMode,
  AgentWindowModePreference agentWindowModePreference =
      AgentWindowModePreference.askEveryTime,
  String? tmuxExtraFlags,
  String? scopeWorkingDirectory,
  AcpSessionKey? activeNativeAcpSessionKey,
  OpeningNativeChat? openingNativeChat,
  List<TmuxWindow>? initialWindows,
  bool initialArranging = false,
}) {
  final focusActiveWindow = hardwareKeyboardOverlaysTakeFocus;
  return showModalBottomSheet<TmuxNavigatorAction>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (context) => _TmuxNavigatorSheet(
      session: session,
      tmuxSessionName: tmuxSessionName,
      remoteMuxBackend: remoteMuxBackend,
      remoteMultiplexerService: remoteMultiplexerService,
      tmuxExtraFlags: tmuxExtraFlags,
      isProUser: isProUser,
      startClisInYoloMode: startClisInYoloMode,
      agentWindowModePreference: agentWindowModePreference,
      scopeWorkingDirectory: scopeWorkingDirectory,
      focusActiveWindow: focusActiveWindow,
      activeNativeAcpSessionKey: activeNativeAcpSessionKey,
      openingNativeChat: openingNativeChat,
      initialWindows: initialWindows,
      initialArranging: initialArranging,
    ),
  );
}

/// Shows the tmux new-window picker bottom sheet.
Future<TmuxNavigatorAction?> showTmuxNewWindowPicker({
  required BuildContext context,
  required bool isProUser,
  required bool startClisInYoloMode,
  AgentWindowModePreference agentWindowModePreference =
      AgentWindowModePreference.askEveryTime,
  Future<Set<AgentLaunchTool>>? installedToolsFuture,
  AgentLaunchTool? preferredTool,
  Map<AgentLaunchTool, String> nativeAcpProviderIds = const {},
  Set<AgentLaunchTool> hiddenTools = const {},
  bool windows = false,
}) {
  // From a keyboard shortcut the list takes focus, so the first arrow
  // lands on a tool.
  final focusList = hardwareKeyboardOverlaysTakeFocus;
  return showModalBottomSheet<TmuxNavigatorAction>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (context) => KeyboardListNavigation(
      autofocus: focusList,
      child: TmuxToolPickerSheet(
        installedToolsFuture: installedToolsFuture,
        preferredTool: preferredTool,
        nativeAcpTools: nativeAcpProviderIds.keys.toSet(),
        hiddenTools: hiddenTools,
        onToolSelected: (tool) => _selectAgentLaunchMode(
          context: context,
          tool: tool,
          isProUser: isProUser,
          startClisInYoloMode: startClisInYoloMode,
          nativeAcpProviderIds: nativeAcpProviderIds,
          preference: agentWindowModePreference,
          windows: windows,
        ),
        onToolLongPressed: (tool) => _selectAgentLaunchMode(
          context: context,
          tool: tool,
          isProUser: isProUser,
          startClisInYoloMode: startClisInYoloMode,
          nativeAcpProviderIds: nativeAcpProviderIds,
          preference: agentWindowModePreference,
          forcePicker: true,
          windows: windows,
        ),
        onEmptyWindow: () {
          Navigator.pop(context, const TmuxNewWindowAction());
        },
      ),
    ),
  );
}

Future<void> _selectAgentLaunchMode({
  required BuildContext context,
  required AgentLaunchTool tool,
  required bool isProUser,
  required bool startClisInYoloMode,
  required Map<AgentLaunchTool, String> nativeAcpProviderIds,
  required AgentWindowModePreference preference,
  bool forcePicker = false,
  bool windows = false,
}) async {
  final providerId = nativeAcpProviderIds[tool];
  final preferredMode = preferredAgentWindowMode(
    preference: preference,
    forcePicker: forcePicker,
    hasNativeProvider: providerId != null,
  );
  if (providerId == null) {
    Navigator.pop(
      context,
      agentWindowActionForMode(
        mode: preferredMode!,
        tool: tool,
        startClisInYoloMode: startClisInYoloMode,
        providerId: null,
        windows: windows,
      ),
    );
    return;
  }
  final mode = await resolveAgentWindowMode(
    context: context,
    tool: tool,
    isProUser: isProUser,
    preference: preference,
    forcePicker: forcePicker,
  );
  if (!context.mounted || mode == null) {
    return;
  }
  Navigator.pop(
    context,
    agentWindowActionForMode(
      mode: mode,
      tool: tool,
      startClisInYoloMode: startClisInYoloMode,
      providerId: providerId,
      windows: windows,
    ),
  );
}

/// Builds the navigator action for a chosen agent mode without presenting UI.
TmuxNavigatorAction agentWindowActionForMode({
  required AgentWindowMode mode,
  required AgentLaunchTool tool,
  required bool startClisInYoloMode,
  required String? providerId,
  bool windows = false,
}) => switch (mode) {
  AgentWindowMode.terminal => TmuxNewWindowAction(
    command: buildAgentToolCommand(
      tool,
      startInYoloMode: startClisInYoloMode,
      windows: windows,
    ),
    windowName: tool.commandName,
    agentTool: tool,
  ),
  AgentWindowMode.nativeAcp => TmuxNewAcpSessionAction(
    providerId: ArgumentError.checkNotNull(providerId, 'providerId'),
  ),
};

/// Resolves the app-wide default or presents a one-off mode chooser.
///
/// Terminal and native modes are available on every tier. [isProUser] only
/// tailors the native-chat description to mention parallel-session access.
Future<AgentWindowMode?> resolveAgentWindowMode({
  required BuildContext context,
  required AgentLaunchTool tool,
  required bool isProUser,
  required AgentWindowModePreference preference,
  bool forcePicker = false,
}) {
  final preferred = preferredAgentWindowMode(
    preference: preference,
    forcePicker: forcePicker,
  );
  if (preferred != null) return Future.value(preferred);
  return showAgentWindowModePicker(
    context: context,
    tool: tool,
    isProUser: isProUser,
  );
}

/// Lets the user choose Terminal CLI or Native for [tool].
Future<AgentWindowMode?> showAgentWindowModePicker({
  required BuildContext context,
  required AgentLaunchTool tool,
  required bool isProUser,
}) => showModalBottomSheet<AgentWindowMode>(
  context: context,
  useSafeArea: true,
  showDragHandle: true,
  isScrollControlled: true,
  requestFocus: terminalOverlayRouteRequestFocus(context),
  builder: (context) =>
      _AgentWindowModePickerSheet(tool: tool, isProUser: isProUser),
);

class _AgentWindowModePickerSheet extends StatefulWidget {
  const _AgentWindowModePickerSheet({
    required this.tool,
    required this.isProUser,
  });

  final AgentLaunchTool tool;
  final bool isProUser;

  @override
  State<_AgentWindowModePickerSheet> createState() =>
      _AgentWindowModePickerSheetState();
}

class _AgentWindowModePickerSheetState
    extends State<_AgentWindowModePickerSheet> {
  var _rememberChoice = false;
  var _saving = false;

  Future<void> _choose(AgentWindowMode mode) async {
    if (_saving) return;
    if (_rememberChoice) {
      setState(() => _saving = true);
      final preference = switch (mode) {
        AgentWindowMode.terminal => AgentWindowModePreference.preferTerminal,
        AgentWindowMode.nativeAcp => AgentWindowModePreference.preferNative,
      };
      await ProviderScope.containerOf(context)
          .read(agentWindowModePreferenceNotifierProvider.notifier)
          .setPreference(preference);
    }
    if (mounted) Navigator.pop(context, mode);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final keyboardInset = mediaQuery.viewInsets.bottom;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: math.max(0, mediaQuery.size.height - keyboardInset - 24),
        ),
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Row(
                    children: [
                      // The rows' icon column and title gap.
                      SizedBox(
                        width: 24,
                        child: Center(
                          child: TmuxToolPickerSheet._iconForTool(
                            widget.tool,
                            theme,
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Text(
                          widget.tool.label,
                          style: FluttyTheme.displayMono(
                            fontSize: 18,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                ListTile(
                  minTileHeight: 52,
                  leading: const Icon(Icons.terminal_outlined),
                  title: const Text('Terminal'),
                  subtitle: const Text('Run the full CLI in MonkeyMux'),
                  enabled: !_saving,
                  onTap: _saving
                      ? null
                      : () => unawaited(_choose(AgentWindowMode.terminal)),
                ),
                ListTile(
                  minTileHeight: 52,
                  leading: Icon(
                    Icons.chat_bubble_outline,
                    color: theme.colorScheme.primary,
                  ),
                  title: const Text('Native chat'),
                  subtitle: Text(
                    widget.isProUser
                        ? 'Chat, tools, permissions, and parallel sessions'
                        : 'Chat, tools, and permissions · one connected chat on Free',
                  ),
                  enabled: !_saving,
                  onTap: _saving
                      ? null
                      : () => unawaited(_choose(AgentWindowMode.nativeAcp)),
                ),
                const Divider(height: 1),
                // Narrows the checkbox to the width of the rows' icons, so
                // both share one column.
                CheckboxTheme(
                  data: CheckboxTheme.of(context).copyWith(
                    visualDensity: const VisualDensity(horizontal: -4),
                  ),
                  child: CheckboxListTile(
                    key: const ValueKey('remember-agent-window-mode'),
                    minTileHeight: 52,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text('Remember this choice'),
                    subtitle: const Text('Use it for future agent windows'),
                    value: _rememberChoice,
                    onChanged: _saving
                        ? null
                        : (value) =>
                              setState(() => _rememberChoice = value ?? false),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows the tmux new-window picker as a menu next to [anchorContext].
Future<TmuxNewWindowAction?> showTmuxNewWindowContextMenu({
  required BuildContext context,
  required BuildContext anchorContext,
  required bool startClisInYoloMode,
  Future<Set<AgentLaunchTool>>? installedToolsFuture,
  AgentLaunchTool? preferredTool,
  bool windows = false,
}) async {
  final overlay = Overlay.maybeOf(context);
  final overlayBox = overlay?.context.findRenderObject() as RenderBox?;
  final anchorBox = anchorContext.findRenderObject() as RenderBox?;
  if (overlayBox == null || anchorBox == null) {
    return null;
  }

  final anchorTopLeft = anchorBox.localToGlobal(
    Offset.zero,
    ancestor: overlayBox,
  );
  final menuPosition = RelativeRect.fromRect(
    anchorTopLeft & anchorBox.size,
    Offset.zero & overlayBox.size,
  );

  final tools = await resolveTmuxNewWindowTools(
    installedToolsFuture,
    preferredTool: preferredTool,
  );
  if (!context.mounted || !anchorContext.mounted) {
    return null;
  }

  final selection = await showMenu<TmuxNewWindowAction>(
    context: context,
    position: menuPosition,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    items: [
      const PopupMenuItem<TmuxNewWindowAction>(
        enabled: false,
        child: Text('New window'),
      ),
      if (tools.isEmpty)
        PopupMenuItem<TmuxNewWindowAction>(
          enabled: false,
          child: Text(
            'No supported CLIs found on PATH.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        )
      else
        for (final tool in tools)
          PopupMenuItem<TmuxNewWindowAction>(
            value: TmuxNewWindowAction(
              command: buildAgentToolCommand(
                tool,
                startInYoloMode: startClisInYoloMode,
                windows: windows,
              ),
              windowName: tool.commandName,
              agentTool: tool,
            ),
            child: _TmuxNewWindowMenuItem(
              icon: TmuxToolPickerSheet._iconForTool(tool, Theme.of(context)),
              label: tool.label,
            ),
          ),
      const PopupMenuDivider(),
      PopupMenuItem<TmuxNewWindowAction>(
        value: const TmuxNewWindowAction(),
        child: _TmuxNewWindowMenuItem(
          icon: Icon(
            Icons.terminal,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            size: 18,
          ),
          label: 'Empty terminal',
        ),
      ),
    ],
  );

  return selection;
}

/// Loads the host's configured preferred agent launch tool, if any.
Future<AgentLaunchTool?> loadPreferredAgentLaunchTool(
  WidgetRef ref,
  int hostId,
) async {
  final preset = await ref
      .read(agentLaunchPresetServiceProvider)
      .getPresetForHost(hostId);
  return preset?.tool;
}

/// Shows the appropriate new-window picker (context menu or bottom sheet) for
/// [session] and [remoteMuxBackend], detecting installed agent tools in the
/// background.
Future<TmuxNavigatorAction?> pickTmuxNewWindowAction({
  required BuildContext context,
  required WidgetRef ref,
  required SshSession session,
  required RemoteMuxBackend remoteMuxBackend,
  required bool isProUser,
  required bool startClisInYoloMode,
  required AgentWindowModePreference agentWindowModePreference,
  AgentLaunchTool? preferredTool,
  BuildContext? anchorContext,
  bool useTerminalOnlyContextMenu = false,
  bool logTelemetry = false,
}) async {
  final tmuxService = ref.read(tmuxServiceProvider);
  final hiddenTools = await ref.read(
    hiddenAgentToolsProvider(session.hostId).future,
  );
  if (!context.mounted || !ref.context.mounted) return null;
  final installedToolsFuture = tmuxService.detectInstalledAgentTools(session);
  if (logTelemetry) {
    unawaited(
      installedToolsFuture
          .then((tools) {
            for (final tool in tools) {
              unawaited(
                ref
                    .read(telemetryServiceProvider)
                    .logAgentToolDetected(tool: tool.name),
              );
            }
          })
          .catchError((Object _) {}),
    );
    unawaited(
      ref
          .read(telemetryServiceProvider)
          .logMuxNewWindowDialogOpened(
            backend: _telemetryMuxBackendName(remoteMuxBackend),
          ),
    );
  }
  final nativeAcpProviderIds = remoteMuxBackend == RemoteMuxBackend.monkeyMux
      ? builtinNativeAcpProvidersByTool()
      : const <AgentLaunchTool, String>{};
  if (!context.mounted) return null;
  final action = await (useTerminalOnlyContextMenu && anchorContext != null
      ? showTmuxNewWindowContextMenu(
          context: context,
          anchorContext: anchorContext,
          startClisInYoloMode: startClisInYoloMode,
          installedToolsFuture: installedToolsFuture.then(
            (tools) => tools.difference(hiddenTools),
          ),
          preferredTool: preferredTool,
          windows: session.remoteIsWindows,
        )
      : showTmuxNewWindowPicker(
          context: context,
          isProUser: isProUser,
          startClisInYoloMode: startClisInYoloMode,
          agentWindowModePreference: agentWindowModePreference,
          installedToolsFuture: installedToolsFuture,
          preferredTool: preferredTool,
          nativeAcpProviderIds: nativeAcpProviderIds,
          hiddenTools: hiddenTools,
          windows: session.remoteIsWindows,
        ));
  if (action is TmuxNewWindowAction && action.agentTool != null) {
    final tool = action.agentTool!;
    if (tool.needsExecutableProbe) {
      String? resolved;
      try {
        final candidate = await tmuxService.resolveAgentToolExecutable(
          session,
          tool,
        );
        if (candidate != tool.commandName) {
          resolved = candidate;
        }
      } on Object {
        // Fall back to the canonical command name if resolution fails.
      }
      if (resolved != null) {
        return TmuxNewWindowAction(
          command: buildAgentToolCommand(
            tool,
            startInYoloMode: startClisInYoloMode,
            windows: session.remoteIsWindows,
            executable: resolved,
          ),
          windowName: action.windowName,
          agentTool: tool,
        );
      }
    }
  }
  return action;
}

/// An action selected from the tmux navigator.
sealed class TmuxNavigatorAction {
  /// Creates a new [TmuxNavigatorAction].
  const TmuxNavigatorAction();
}

/// Switch the current terminal to a different tmux window.
class TmuxSwitchWindowAction extends TmuxNavigatorAction {
  /// Creates a new [TmuxSwitchWindowAction].
  const TmuxSwitchWindowAction(this.windowIndex, {this.windowId});

  /// The window index to switch to.
  final int windowIndex;

  /// The stable window ID, when available.
  final String? windowId;
}

/// Create a new tmux window, optionally running a command.
class TmuxNewWindowAction extends TmuxNavigatorAction {
  /// Creates a new [TmuxNewWindowAction].
  const TmuxNewWindowAction({this.command, this.windowName, this.agentTool});

  /// Optional command to run in the new window.
  final String? command;

  /// Optional name for the new window.
  final String? windowName;

  /// Agent identity when this is a generated terminal-agent launch.
  final AgentLaunchTool? agentTool;
}

/// Start a native ACP session in a new MonkeyMux window.
class TmuxNewAcpSessionAction extends TmuxNavigatorAction {
  /// Creates a native ACP session for a provider supported by MonkeyMux.
  const TmuxNewAcpSessionAction({this.providerId});

  /// Stable ACP provider identifier selected for launch, or null to choose one.
  final String? providerId;
}

/// Open an existing native ACP session from the MonkeyMux window navigator.
class TmuxOpenAcpSessionAction extends TmuxNavigatorAction {
  /// Creates an open-native-session action.
  const TmuxOpenAcpSessionAction(this.key);

  /// Stable session identity.
  final AcpSessionKey key;
}

/// Open a server-owned native ACP MonkeyMux window.
class TmuxOpenAcpWindowAction extends TmuxNavigatorAction {
  /// Creates an action that opens a durable native chat on this device.
  const TmuxOpenAcpWindowAction({
    required this.windowIndex,
    required this.bridgeId,
    required this.providerId,
    this.workingDirectory,
    this.windowId,
    this.requestedSessionId,
  });

  /// The conversation shown by the row, when it is already live.
  final String? requestedSessionId;

  /// Current index, used when no stable window id is available.
  final int windowIndex;

  /// Stable MonkeyMux window id. Selected in preference to [windowIndex],
  /// which shifts when another client closes an earlier window.
  final String? windowId;

  /// Persistent remote bridge owned by the window.
  final String bridgeId;

  /// Stable ACP provider identifier.
  final String providerId;

  /// Remote working directory retained by the window.
  final String? workingDirectory;
}

/// Stop a tracked native ACP session from the MonkeyMux window navigator.
class TmuxCloseAcpSessionAction extends TmuxNavigatorAction {
  /// Creates a close-native-session action.
  const TmuxCloseAcpSessionAction(this.key);

  /// Stable session identity.
  final AcpSessionKey key;
}

/// Resume an agent-owned session through a fresh native ACP bridge.
class TmuxResumeAcpSessionAction extends TmuxNavigatorAction {
  /// Creates a native resume action.
  const TmuxResumeAcpSessionAction({
    required this.providerId,
    required this.acpSessionId,
    this.workingDirectory,
    this.additionalDirectories = const <String>[],
    this.unarchiveFirst = false,
  });

  /// Stable built-in ACP provider identifier.
  final String providerId;

  /// Opaque session identifier discovered from the agent's own history.
  final String acpSessionId;

  /// Working directory in which the provider session was created.
  final String? workingDirectory;

  /// Additional workspace roots the agent reported for the session.
  final List<String> additionalDirectories;

  /// Whether to unarchive the session on the agent before loading it.
  final bool unarchiveFirst;
}

/// Resume an AI tool session in a new tmux window.
class TmuxResumeSessionAction extends TmuxNavigatorAction {
  /// Creates a new [TmuxResumeSessionAction].
  const TmuxResumeSessionAction(
    this.resumeCommand, {
    this.workingDirectory,
    this.agentTool,
  });

  /// The full resume command to run.
  final String resumeCommand;

  /// The working directory to start in.
  final String? workingDirectory;

  /// The coding agent being resumed, when known.
  final AgentLaunchTool? agentTool;
}

/// Open a contextual MonkeySSH Pro paywall from the mux navigator.
class TmuxUpgradeAction extends TmuxNavigatorAction {
  /// Creates an upgrade action for [feature].
  const TmuxUpgradeAction({
    required this.feature,
    required this.blockedAction,
    required this.blockedOutcome,
  });

  /// Premium feature that owns the blocked workflow.
  final MonetizationFeature feature;

  /// Specific action the user attempted.
  final String blockedAction;

  /// Concrete benefit unlocked by Pro.
  final String blockedOutcome;
}

/// Close a tmux window.
class TmuxCloseWindowAction extends TmuxNavigatorAction {
  /// Creates a new [TmuxCloseWindowAction].
  const TmuxCloseWindowAction(this.windowIndex, {this.windowId});

  /// The window index to close.
  final int windowIndex;

  /// The stable window ID, when available.
  final String? windowId;
}

/// Promote a live MonkeyMux terminal agent window into a native ACP chat in
/// place.
class TmuxPromoteWindowToAcpAction extends TmuxNavigatorAction {
  /// Creates a promote action for [window].
  const TmuxPromoteWindowToAcpAction(this.window);

  /// The terminal window to promote.
  final TmuxWindow window;
}

/// Demote a MonkeyMux native ACP chat window back into a resumed terminal CLI
/// window in place.
class TmuxDemoteAcpWindowToTerminalAction extends TmuxNavigatorAction {
  /// Creates a demote action for [window].
  const TmuxDemoteAcpWindowToTerminalAction(this.window, {this.session});

  /// The native ACP window to demote.
  final TmuxWindow window;

  /// Optional tracked local session state for [window].
  final AcpSessionState? session;
}

/// Returns a safe diagnostics category for a tmux navigator action.
String diagnosticTmuxNavigatorActionKind(TmuxNavigatorAction action) =>
    switch (action) {
      TmuxSwitchWindowAction() => 'switch_window',
      TmuxNewWindowAction() => 'new_window',
      TmuxNewAcpSessionAction() => 'new_acp_session',
      TmuxOpenAcpSessionAction() => 'open_acp_session',
      TmuxOpenAcpWindowAction() => 'open_acp_window',
      TmuxCloseAcpSessionAction() => 'close_acp_session',
      TmuxResumeAcpSessionAction() => 'resume_acp_session',
      TmuxResumeSessionAction() => 'resume_session',
      TmuxUpgradeAction() => 'upgrade',
      TmuxCloseWindowAction() => 'close_window',
      TmuxPromoteWindowToAcpAction() => 'promote_window_to_acp',
      TmuxDemoteAcpWindowToTerminalAction() => 'demote_acp_window_to_terminal',
    };

class _TmuxNavigatorSheet extends ConsumerStatefulWidget {
  const _TmuxNavigatorSheet({
    required this.session,
    required this.tmuxSessionName,
    required this.remoteMuxBackend,
    required this.remoteMultiplexerService,
    required this.isProUser,
    required this.startClisInYoloMode,
    required this.agentWindowModePreference,
    this.tmuxExtraFlags,
    this.scopeWorkingDirectory,
    this.focusActiveWindow = false,
    this.activeNativeAcpSessionKey,
    this.openingNativeChat,
    this.initialWindows,
    this.initialArranging = false,
  });

  final SshSession session;
  final String tmuxSessionName;
  final RemoteMuxBackend remoteMuxBackend;
  final RemoteMultiplexerService remoteMultiplexerService;
  final String? tmuxExtraFlags;
  final bool isProUser;
  final bool startClisInYoloMode;
  final AgentWindowModePreference agentWindowModePreference;
  final String? scopeWorkingDirectory;

  /// Opened from a keyboard shortcut: focus the row of what is on screen.
  final bool focusActiveWindow;

  /// The native session that fills the viewport, if any.
  final AcpSessionKey? activeNativeAcpSessionKey;

  /// The native chat still opening over the viewport, if any.
  final OpeningNativeChat? openingNativeChat;

  /// The window list the terminal already shows. The sheet renders it on its
  /// first frame and refreshes behind it instead of opening on a spinner.
  final List<TmuxWindow>? initialWindows;

  /// Whether to open directly in Arrange mode (for example when launched from
  /// a cramped bottom overlay bar).
  final bool initialArranging;

  @override
  ConsumerState<_TmuxNavigatorSheet> createState() =>
      _TmuxNavigatorSheetState();
}

class _TmuxNavigatorSheetState extends ConsumerState<_TmuxNavigatorSheet> {
  List<TmuxWindow>? _windows;
  AgentLaunchTool? _preferredLaunchTool;
  Map<(String, String), String> _recentNativeWindowTitles =
      const <(String, String), String>{};
  StreamSubscription<TmuxWindowChangeEvent>? _windowChangeSubscription;
  bool _isLoadingWindows = true;
  String? _error;

  /// The rows came from the terminal's snapshot and no live list has
  /// confirmed them yet.
  bool _showingUnconfirmedSeed = false;

  /// A refresh failed while the rows were still the unconfirmed snapshot.
  bool _seedRefreshFailed = false;
  int _windowEventGeneration = 0;

  final _keyboardListKey = GlobalKey<KeyboardListNavigationState>();
  final _reorderCoordinator = MuxPartitionReorderCoordinator();
  ValueListenable<bool>? _layoutSupportListenable;
  bool _supportsWindowLayout = false;
  bool _arranging = false;
  bool _showShortcuts = false;
  String? _layoutError;
  Timer? _layoutErrorTimer;

  late final _windowLoader = TmuxWindowLoader(
    fetch: () => _mux.listWindows(
      widget.session,
      widget.tmuxSessionName,
      extraFlags: widget.tmuxExtraFlags,
    ),
    currentWindows: () => _windows,
    connectionId: () => widget.session.connectionId,
    onChanged: _applyWindowReload,
  );

  RemoteMultiplexerService get _mux => widget.remoteMultiplexerService;

  RemoteMultiplexerWindowLayoutService? get _layoutService =>
      widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
      ? resolveMuxWindowLayoutService(_mux)
      : null;

  bool get _canEditLayout => _supportsWindowLayout && _layoutService != null;

  bool get _canArrangeWindows => _canEditLayout && (_windows?.length ?? 0) >= 2;

  String get _muxLabel => switch (widget.remoteMuxBackend) {
    RemoteMuxBackend.monkeyMux => 'MonkeyMux',
    RemoteMuxBackend.tmux => 'tmux',
    RemoteMuxBackend.auto => 'remote multiplexer',
  };

  late MuxWindowProjection _projection;

  /// This host's open native mux windows. Only a change to one of them
  /// rebuilds the sheet: the manager republishes untouched sessions as the
  /// same objects, so another host's chat streaming leaves the list equal.
  List<AcpSessionState> _watchHostMuxSessions() {
    final hostId = widget.session.hostId;
    final manager = ref.watch(acpSessionManagerProvider);
    return ref
        .watch(
          acpSessionManagerStateProvider.select(
            (state) => _IdenticalItems(
              (state.asData?.value ?? manager.state).sessions
                  .where(
                    (session) =>
                        session.key.hostId == hostId &&
                        session.isMuxWindowCandidate,
                  )
                  .toList(growable: false),
            ),
          ),
        )
        .items;
  }

  @override
  void initState() {
    super.initState();
    final initialWindows = widget.initialWindows;
    if (initialWindows != null && initialWindows.isNotEmpty) {
      _windows = initialWindows;
      _isLoadingWindows = false;
      _showingUnconfirmedSeed = true;
    }
    _bindLayoutSupportListenable();
    _arranging =
        widget.initialArranging &&
        _canEditLayout &&
        (_windows == null || _windows!.length >= 2);
    unawaited(_loadPreferredLaunchTool());
    unawaited(_loadRecentNativeWindowTitles());
    _subscribeToWindowChanges();
    _windowLoader.load();
  }

  @override
  void didUpdateWidget(covariant _TmuxNavigatorSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session.connectionId != widget.session.connectionId ||
        oldWidget.tmuxSessionName != widget.tmuxSessionName ||
        oldWidget.remoteMuxBackend != widget.remoteMuxBackend ||
        oldWidget.remoteMultiplexerService != widget.remoteMultiplexerService) {
      _bindLayoutSupportListenable();
    }
    if (oldWidget.session.hostId != widget.session.hostId) {
      _windowLoader.invalidate();
      unawaited(_loadPreferredLaunchTool());
      unawaited(_loadRecentNativeWindowTitles());
    }
  }

  void _bindLayoutSupportListenable() {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    final next = _layoutService?.windowLayoutSupportListenable(
      widget.session,
      widget.tmuxSessionName,
    );
    _layoutSupportListenable = next;
    _supportsWindowLayout = next?.value ?? false;
    next?.addListener(_handleLayoutSupportChanged);
    if (!_supportsWindowLayout && _arranging) {
      _arranging = false;
      _reorderCoordinator.reset();
    }
  }

  void _handleLayoutSupportChanged() {
    if (!mounted) return;
    final nextSupported = _layoutSupportListenable?.value ?? false;
    if (nextSupported == _supportsWindowLayout) return;
    setState(() {
      _supportsWindowLayout = nextSupported;
      if (!nextSupported) {
        _arranging = false;
        _reorderCoordinator.reset();
      }
    });
  }

  void _exitArrangeMode() {
    if (!_arranging) return;
    setState(() {
      _arranging = false;
      _reorderCoordinator.reset();
    });
  }

  void _toggleArrangeMode() {
    if (!_arranging && !_canArrangeWindows) return;
    setState(() {
      _arranging = !_arranging;
      if (!_arranging) {
        _reorderCoordinator.reset();
      }
    });
  }

  void _showLayoutError(String message) {
    _layoutErrorTimer?.cancel();
    if (!mounted) return;
    setState(() => _layoutError = message);
    _layoutErrorTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      setState(() => _layoutError = null);
    });
  }

  void _restoreRowFocusAfterLayout(String stableKey) {
    if (!(_keyboardListKey.currentState?.hasFocusedRow ?? false)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _keyboardListKey.currentState?.focusRowWhere(
        (node) => isMuxWindowRowFocusNode(node, stableKey),
      );
    });
  }

  Future<void> _togglePinWindow(TmuxWindow window) async {
    final layoutService = _layoutService;
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.pinWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: windowId,
        pinned: !window.isPinned,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  Future<void> _moveWindowAdjacent(
    TmuxWindow window, {
    required int delta,
  }) async {
    final layoutService = _layoutService;
    final windows = _windows;
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windows == null ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    final target = resolveAdjacentMoveTarget(windows, windowId, delta: delta);
    if (target == null) return;
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.moveWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: windowId,
        expectedPinned: target.expectedPinned,
        beforeWindowId: target.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  Future<void> _handlePartitionReorder(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int oldIndex,
    required int newIndex,
  }) async {
    final layoutService = _layoutService;
    if (layoutService == null || !_supportsWindowLayout) {
      _reorderCoordinator.reset();
      return;
    }
    final drop = _reorderCoordinator.resolveDrop(
      partition,
      isPinned: isPinned,
      oldIndex: oldIndex,
      newIndex: newIndex,
    );
    if (drop.anchorVanished) {
      _showLayoutError('Destination window closed.');
      return;
    }
    if (drop.partitionChanged) {
      _showLayoutError('Window order changed on another device.');
      return;
    }
    if (!drop.shouldApply || drop.windowId == null) return;
    try {
      await layoutService.moveWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: drop.windowId!,
        expectedPinned: isPinned,
        beforeWindowId: drop.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  Future<void> _loadRecentNativeWindowTitles() async {
    if (widget.remoteMuxBackend != RemoteMuxBackend.monkeyMux) return;
    final hostId = widget.session.hostId;
    final titles = await loadRecentNativeWindowTitles(
      ref.read(acpSessionManagerProvider),
      hostId,
    );
    if (!mounted || widget.session.hostId != hostId) return;
    if (mapEquals(_recentNativeWindowTitles, titles)) return;
    setState(() => _recentNativeWindowTitles = titles);
  }

  @override
  void dispose() {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    _layoutErrorTimer?.cancel();
    _windowLoader.dispose();
    unawaited(_windowChangeSubscription?.cancel());
    super.dispose();
  }

  void _subscribeToWindowChanges() {
    final generation = ++_windowEventGeneration;
    DiagnosticsLogService.instance.info(
      'tmux.navigator',
      'subscribe',
      fields: {
        'connectionId': widget.session.connectionId,
        'generation': generation,
      },
    );
    _windowChangeSubscription = _mux
        .watchWindowChanges(
          widget.session,
          widget.tmuxSessionName,
          extraFlags: widget.tmuxExtraFlags,
        )
        .listen((event) => _handleWindowChangeEvent(event, generation));
  }

  Future<void> _loadPreferredLaunchTool() async {
    final hostId = widget.session.hostId;
    final preferredLaunchTool = await loadPreferredAgentLaunchTool(ref, hostId);
    if (!mounted || widget.session.hostId != hostId) return;
    if (_preferredLaunchTool == preferredLaunchTool) return;
    setState(() => _preferredLaunchTool = preferredLaunchTool);
  }

  void _applyWindowReload(
    List<TmuxWindow>? windows,
    AsyncError? error, {
    required bool shouldRecover,
  }) {
    if (error != null &&
        error.error is! Exception &&
        !isExpectedSshOperationError(error.error)) {
      Error.throwWithStackTrace(error.error, error.stackTrace);
    }
    setState(() {
      if (error != null) {
        _seedRefreshFailed = _showingUnconfirmedSeed;
        _error = _windows?.isEmpty ?? true
            ? shouldRecover
                  ? 'Could not refresh $_muxLabel windows yet. Retrying...'
                  : error.error.toString()
            : null;
        _isLoadingWindows = false;
      } else {
        if (_windowLoader.lastResultAuthoritative) _markSeedConfirmed();
        _windows = windows;
        if (_arranging && (windows == null || windows.length < 2)) {
          _arranging = false;
          _reorderCoordinator.reset();
        }
        _error = windows == null && shouldRecover
            ? '$_muxLabel did not return any windows yet. Retrying...'
            : null;
        _isLoadingWindows = windows == null && !shouldRecover;
      }
    });
  }

  void _markSeedConfirmed() {
    _showingUnconfirmedSeed = false;
    _seedRefreshFailed = false;
  }

  void _handleWindowChangeEvent(TmuxWindowChangeEvent event, int generation) {
    if (!mounted) return;
    if (generation != _windowEventGeneration) return;
    if (event is TmuxWindowReloadEvent) {
      DiagnosticsLogService.instance.debug(
        'tmux.navigator',
        'reload_event',
        fields: {
          'connectionId': widget.session.connectionId,
          'generation': generation,
        },
      );
      _windowLoader.load();
      return;
    }
    if (event is TmuxWindowListEvent) {
      _windowLoader.invalidate();
      final currentWindows = _windows;
      final windows = currentWindows == null
          ? event.windows
          : applyTmuxWindowChangeEvent(currentWindows, event);
      if (identical(windows, currentWindows) &&
          !_isLoadingWindows &&
          !_showingUnconfirmedSeed) {
        return;
      }
      setState(() {
        _windows = windows;
        if (_arranging && windows.length < 2) {
          _arranging = false;
          _reorderCoordinator.reset();
        }
        _error = null;
        _isLoadingWindows = false;
        _markSeedConfirmed();
      });
      return;
    }
    final currentWindows = _windows;
    if (currentWindows == null) {
      DiagnosticsLogService.instance.debug(
        'tmux.navigator',
        'snapshot_without_state',
        fields: {'connectionId': widget.session.connectionId},
      );
      _windowLoader.load();
      return;
    }
    _windowLoader.recordSnapshot(event as TmuxWindowSnapshotEvent);
    final windows = applyTmuxWindowChangeEvent(currentWindows, event);
    if (identical(windows, currentWindows) && !_isLoadingWindows) return;
    setState(() {
      _windows = windows;
      _error = null;
      _isLoadingWindows = false;
    });
    DiagnosticsLogService.instance.debug(
      'tmux.navigator',
      'snapshot_applied',
      fields: {
        'connectionId': widget.session.connectionId,
        'windowCount': _windows?.length ?? 0,
      },
    );
  }

  Widget _buildStaleWindowsNotice(ThemeData theme) => Padding(
    padding: const EdgeInsets.fromLTRB(
      FluttyTheme.spacingMd,
      FluttyTheme.spacingSm,
      FluttyTheme.spacingSm,
      0,
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            'Could not refresh $_muxLabel windows. Showing the last list.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ),
        TextButton(
          onPressed: () => unawaited(_windowLoader.load()),
          child: const Text('Retry'),
        ),
      ],
    ),
  );

  void _switchToWindow(TmuxWindow window) {
    unawaited(HapticFeedback.selectionClick());
    Navigator.pop(
      context,
      TmuxSwitchWindowAction(window.index, windowId: window.id),
    );
  }

  Future<void> _confirmCloseWindow(
    TmuxWindow window, {
    String? displayTitle,
  }) async {
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: ref,
      title: displayTitle ?? window.listTitle,
      isPinned: window.isPinned,
    );
    if (!mounted || !confirmed) {
      return;
    }
    Navigator.pop(
      context,
      TmuxCloseWindowAction(window.index, windowId: window.id),
    );
  }

  void _createNewWindow({
    String? command,
    String? name,
    AgentLaunchTool? agentTool,
  }) {
    Navigator.pop(
      context,
      TmuxNewWindowAction(
        command: command,
        windowName: name,
        agentTool: agentTool,
      ),
    );
  }

  Future<void> _showNewWindowPicker() async {
    final action = await pickTmuxNewWindowAction(
      context: context,
      ref: ref,
      session: widget.session,
      remoteMuxBackend: widget.remoteMuxBackend,
      isProUser: widget.isProUser,
      startClisInYoloMode: widget.startClisInYoloMode,
      agentWindowModePreference: widget.agentWindowModePreference,
      preferredTool: _preferredLaunchTool,
      logTelemetry: true,
    );
    if (!mounted || action == null) {
      return;
    }
    switch (action) {
      case TmuxNewWindowAction(
        :final command,
        :final windowName,
        :final agentTool,
      ):
        _createNewWindow(
          command: command,
          name: windowName,
          agentTool: agentTool,
        );
      case TmuxNewAcpSessionAction(:final providerId):
        Navigator.pop(context, TmuxNewAcpSessionAction(providerId: providerId));
      default:
        throw StateError('Unexpected new-window picker action');
    }
  }

  @override
  Widget build(BuildContext context) {
    final windows = _windows ?? const <TmuxWindow>[];
    final sessions = widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
        ? _watchHostMuxSessions()
        : const <AcpSessionState>[];
    _projection = MuxWindowProjection(
      windows,
      widget.session.project == null
          ? sessions
          : acpSessionsInWorkspace(sessions, windows),
      selectedChat: widget.activeNativeAcpSessionKey,
      liveOrphansOnly: true,
      bridges: watchInboxBridges(
        context,
        ref,
        widget.session.hostId,
        windows,
        sessions,
      ),
    );

    final theme = Theme.of(context);
    final screenHeight = MediaQuery.sizeOf(context).height;
    final maxSheetHeight = math.min(
      screenHeight *
          (screenHeight < 500 ? 0.82 : _tmuxNavigatorMaxHeightFactor),
      _tmuxNavigatorMaxHeightCap,
    );

    final groups = _projection.groupWindows(
      windows,
      inboxView:
          widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux &&
          ref.watch(muxInboxViewProvider),
      arranging: _arranging,
      selectedChat: widget.activeNativeAcpSessionKey,
      opening: widget.openingNativeChat,
      windowRow: _buildWindowTile,
      sessionRow: _buildNativeAcpSessionTile,
    );
    final showArrangeAction =
        !_isLoadingWindows && (_arranging || _canArrangeWindows);
    final showShortcutButton =
        !_arranging &&
        widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux &&
        windows.isNotEmpty;

    return PopScope(
      canPop: !_arranging,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _arranging) {
          _exitArrangeMode();
        }
      },
      child: KeyboardListNavigation(
        key: _keyboardListKey,
        onEscape: _arranging ? _exitArrangeMode : null,
        child: SafeArea(
          child: WindowTitleViewer(
            connectionId: widget.session.connectionId,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Fixed header: sheet resize/dismiss starts here, not in the
                  // reorderable list.
                  PanelHeader(
                    title: 'windows',
                    actions: [
                      if (showShortcutButton) const MuxInboxButton(),
                      if (showShortcutButton)
                        MergeSemantics(
                          child: Semantics(
                            expanded: _showShortcuts,
                            child: IconButton(
                              key: const ValueKey('mux-shortcuts-toggle'),
                              tooltip: 'Keyboard shortcuts',
                              icon: const Icon(Icons.keyboard_alt_outlined),
                              onPressed: () => setState(
                                () => _showShortcuts = !_showShortcuts,
                              ),
                            ),
                          ),
                        ),
                      if (showArrangeAction)
                        buildMuxArrangeHeaderButton(
                          theme,
                          arranging: _arranging,
                          onPressed: _toggleArrangeMode,
                          buttonKey: const ValueKey(
                            'mux-navigator-arrange-button',
                          ),
                        ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        tooltip: 'Close window navigator',
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),

                  if (_layoutError != null)
                    buildMuxLayoutErrorBanner(theme, _layoutError!),

                  const SizedBox(height: 4),

                  // Single bounded vertical scrollable hosting partitioned
                  // SliverReorderableLists in Arrange mode.
                  Flexible(
                    child: Material(
                      type: MaterialType.transparency,
                      clipBehavior: Clip.hardEdge,
                      child: CustomScrollView(
                        shrinkWrap: true,
                        slivers: [
                          if (showShortcutButton && _showShortcuts)
                            SliverToBoxAdapter(
                              child: _buildMonkeyMuxShortcutHint(theme),
                            ),
                          if (_isLoadingWindows)
                            const SliverToBoxAdapter(
                              child: Padding(
                                padding: EdgeInsets.all(24),
                                child: Center(
                                  child: CircularProgressIndicator.adaptive(),
                                ),
                              ),
                            )
                          else if (_error != null)
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.all(
                                  FluttyTheme.spacingMd,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Could not load $_muxLabel windows.',
                                      style: TextStyle(
                                        color: theme.colorScheme.error,
                                      ),
                                    ),
                                    const SizedBox(
                                      height: FluttyTheme.spacingSm,
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: () =>
                                          unawaited(_windowLoader.load()),
                                      icon: const Icon(Icons.refresh, size: 18),
                                      label: const Text('Retry'),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          else if (windows.isNotEmpty) ...[
                            if (_seedRefreshFailed)
                              SliverToBoxAdapter(
                                child: _buildStaleWindowsNotice(theme),
                              ),
                            ...buildMuxServerWindowSlivers(
                              theme: theme,
                              windows: groups.windows,
                              arranging: _arranging,
                              rowBuilder: _buildWindowTile,
                              onReorderStart:
                                  _reorderCoordinator.onReorderStart,
                              onReorder:
                                  (
                                    partition, {
                                    required isPinned,
                                    required oldIndex,
                                    required newIndex,
                                  }) => unawaited(
                                    _handlePartitionReorder(
                                      partition,
                                      isPinned: isPinned,
                                      oldIndex: oldIndex,
                                      newIndex: newIndex,
                                    ),
                                  ),
                            ),
                          ],
                          if (widget.remoteMuxBackend ==
                              RemoteMuxBackend.monkeyMux)
                            SliverToBoxAdapter(
                              key: const ValueKey('mux-navigator-native-rows'),
                              child: _buildNativeAcpSessionSection(
                                theme,
                                groups.sessions,
                              ),
                            ),
                          if (!_isLoadingWindows && _error == null)
                            ...groups.sections,
                          SliverToBoxAdapter(
                            key: const ValueKey('mux-navigator-footer'),
                            child: buildMuxWindowFooter(
                              theme: theme,
                              windows: windows,
                              arranging: _arranging,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Divider(height: 1),
                                  ListTile(
                                    visualDensity:
                                        _tmuxNavigatorDenseVisualDensity,
                                    minTileHeight: muxNavigatorMinTouchTarget(
                                      theme.platform,
                                    ),
                                    contentPadding: _tmuxNavigatorTilePadding,
                                    horizontalTitleGap: 12,
                                    minLeadingWidth: 20,
                                    leading: Icon(
                                      Icons.add_circle_outline,
                                      color: theme.colorScheme.primary,
                                      size: 18,
                                    ),
                                    title: const Text('New window'),
                                    dense: true,
                                    onTap: () =>
                                        unawaited(_showNewWindowPicker()),
                                  ),
                                  const Divider(height: 1),
                                  if (widget.isProUser)
                                    _buildRecentSessionsSection(theme)
                                  else
                                    _buildRecentSessionsUpgrade(theme),
                                ],
                              ),
                            ),
                          ),
                          const SliverToBoxAdapter(child: SizedBox(height: 8)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNativeAcpSessionSection(
    ThemeData theme,
    List<AcpSessionState> entries,
  ) {
    if (entries.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Text(
            'agent windows',
            style: FluttyTheme.monoStyle.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        for (var index = 0; index < entries.length; index++)
          _buildNativeAcpSessionTile(entries[index]),
      ],
    );
  }

  Widget _buildNativeAcpSessionTile(AcpSessionState session) => MuxWindowRow(
    key: ValueKey(('native-session', session.key)),
    arranging: _arranging,
    autofocus:
        widget.focusActiveWindow &&
        widget.openingNativeChat == null &&
        session.key == widget.activeNativeAcpSessionKey,
    presentation: MuxWindowPresentation.session(
      session,
      index: _projection.nativeIndices[session.key]!,
      isActive:
          widget.openingNativeChat == null &&
          widget.activeNativeAcpSessionKey == session.key,
      folder: _projection.folderLabels[session.key],
    ),
    onClose: () => unawaited(
      _confirmStopNativeAcpSession(
        session.key,
        _projection.sessionTitle(session),
      ),
    ),
    onTap: () => Navigator.pop(context, TmuxOpenAcpSessionAction(session.key)),
  );

  Future<void> _confirmStopNativeAcpSession(
    AcpSessionKey key,
    String title,
  ) async {
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: ref,
      title: title,
    );
    if (!mounted || !confirmed) {
      return;
    }
    Navigator.pop(context, TmuxCloseAcpSessionAction(key));
  }

  Widget _buildMonkeyMuxShortcutHint(ThemeData theme) => Padding(
    key: const ValueKey('monkeymux-shortcut-hint'),
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Press Ctrl-B before each terminal shortcut.',
          style: theme.textTheme.labelLarge,
        ),
        for (final (keys, action) in const [
          ('c', 'New window'),
          ('n / p', 'Next / previous window'),
          ('0–9', 'Select by number'),
          ('& then y', 'Close current window'),
          ('d', 'Detach this terminal'),
        ])
          Padding(
            padding: const EdgeInsets.only(top: FluttyTheme.spacingXs),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 2,
                  child: Text(
                    keys,
                    style: FluttyTheme.monoStyle.copyWith(
                      color: theme.colorScheme.onSurface,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  flex: 5,
                  child: Text(action, style: theme.textTheme.bodySmall),
                ),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _buildWindowTile(
    TmuxWindow window, {
    int? reorderIndex,
    int? partitionPosition,
    int? partitionLength,
    bool canMoveEarlier = false,
    bool canMoveLater = false,
  }) {
    final isActive = isMuxWindowSelectedHere(
      window,
      widget.activeNativeAcpSessionKey,
      opening: widget.openingNativeChat,
    );
    final nativeSession = _projection.sessionForWindow(window);
    final presentation = MuxWindowPresentation.window(
      window,
      session: nativeSession,
      bridge: _projection.bridges[window.nativeAcpBridgeId],
      folder: _projection.folderLabels[nativeSession?.key],
      isActive: isActive,
      showProgress: widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux,
      fallbackTitle: window.isNativeAcp
          ? _recentNativeWindowTitles[(
              window.nativeAcpBridgeId!,
              window.nativeAcpProviderId!,
            )]
          : null,
    );
    final hasWindowId = window.id != null && window.id!.trim().isNotEmpty;
    final canEdit = _canEditLayout && hasWindowId;
    final isMonkeyMux = widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux;
    final muxService = widget.remoteMultiplexerService is MonkeyMuxService
        ? widget.remoteMultiplexerService as MonkeyMuxService
        : null;
    final serverSupportsPromoteDemote =
        isMonkeyMux &&
        muxService != null &&
        muxService.supportsWindowPromoteDemote(
          widget.session,
          widget.tmuxSessionName,
        );
    final promoteEligibility = evaluateTerminalPromoteEligibility(
      window: window,
      isMonkeyMux: isMonkeyMux,
      serverSupportsPromoteDemote: serverSupportsPromoteDemote,
    );
    final demoteEligibility = evaluateTerminalDemoteEligibility(
      window: window,
      session: nativeSession,
      isMonkeyMux: isMonkeyMux,
      serverSupportsPromoteDemote: serverSupportsPromoteDemote,
    );
    return MuxWindowRow(
      key: muxWindowRowKey(window),
      presentation: presentation,
      arranging: _arranging,
      canEditLayout: canEdit,
      reorderIndex: reorderIndex,
      partitionPosition: partitionPosition,
      partitionLength: partitionLength,
      canMoveEarlier: canEdit && canMoveEarlier,
      canMoveLater: canEdit && canMoveLater,
      onTogglePin: canEdit ? () => unawaited(_togglePinWindow(window)) : null,
      onMoveEarlier: canEdit && canMoveEarlier
          ? () => unawaited(_moveWindowAdjacent(window, delta: -1))
          : null,
      onMoveLater: canEdit && canMoveLater
          ? () => unawaited(_moveWindowAdjacent(window, delta: 1))
          : null,
      onEnterArrange: _canArrangeWindows ? _toggleArrangeMode : null,
      promoteEligibility: promoteEligibility,
      onPromoteToNativeChat: promoteEligibility.canPromote
          ? () => Navigator.pop(context, TmuxPromoteWindowToAcpAction(window))
          : null,
      demoteEligibility: demoteEligibility,
      onDropToTerminal: demoteEligibility.canDemote
          ? () => Navigator.pop(
              context,
              TmuxDemoteAcpWindowToTerminalAction(
                window,
                session: nativeSession,
              ),
            )
          : null,
      onOpenLinkedArtifacts: window.linkedArtifacts.isNotEmpty
          ? () => unawaited(
              showLinkedArtifactsSheet(
                context: context,
                artifacts: window.linkedArtifacts,
                onOpenFile: (artifact) async {
                  final path = artifact.path?.trim();
                  final router = GoRouter.maybeOf(context);
                  final messenger = ScaffoldMessenger.maybeOf(context);
                  if (path == null || path.isEmpty || router == null) return;
                  final cwd = nativeSession?.cwd ?? window.currentPath;
                  final location = Uri(
                    path: '/sftp/${widget.session.hostId}',
                    queryParameters: {
                      'path': path,
                      'cwd': ?cwd,
                      'connectionId': '${widget.session.connectionId}',
                      'literal': '1',
                    },
                  ).toString();
                  final error = await router.push<String>(location);
                  if (error != null && mounted) {
                    messenger?.showSnackBar(SnackBar(content: Text(error)));
                  }
                },
                onRemove: muxService != null && window.id != null
                    ? (artifact) => muxService.removeWindowArtifact(
                        widget.session,
                        widget.tmuxSessionName,
                        windowId: window.id!,
                        artifact: artifact,
                        agentSessionId:
                            artifact.sessionId ??
                            window.nativeAcpSessionId?.trim(),
                      )
                    : null,
                onRestore: muxService != null && window.id != null
                    ? (artifact) => muxService.reportWindowArtifact(
                        widget.session,
                        widget.tmuxSessionName,
                        windowId: window.id!,
                        artifact: artifact,
                        agentSessionId:
                            artifact.sessionId ??
                            window.nativeAcpSessionId?.trim(),
                      )
                    : null,
              ),
            )
          : null,
      autofocus: widget.focusActiveWindow && isActive,
      onClose: () => unawaited(
        _confirmCloseWindow(window, displayTitle: presentation.actionTitle),
      ),
      onTap: isActive
          ? () => Navigator.pop(context)
          : window.isNativeAcp
          ? () => Navigator.pop(
              context,
              TmuxOpenAcpWindowAction(
                windowIndex: window.index,
                windowId: window.id,
                bridgeId: window.nativeAcpBridgeId!,
                providerId: window.nativeAcpProviderId!,
                workingDirectory: nativeSession?.cwd ?? window.currentPath,
                requestedSessionId: _projection.liveSessionIdForWindow(window),
              ),
            )
          : () => _switchToWindow(window),
    );
  }

  Widget _buildRecentSessionsUpgrade(ThemeData theme) => ListTile(
    key: const ValueKey('recent-terminal-sessions-upgrade'),
    dense: true,
    visualDensity: _tmuxNavigatorDenseVisualDensity,
    minTileHeight: 52,
    contentPadding: _tmuxNavigatorTilePadding,
    horizontalTitleGap: 12,
    minLeadingWidth: 18,
    leading: Icon(
      Icons.smart_toy_outlined,
      size: 18,
      color: theme.colorScheme.onSurfaceVariant,
    ),
    title: const Row(
      children: [
        Expanded(
          child: Text(
            'Recent terminal sessions',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        SizedBox(width: 8),
        PremiumBadge(),
      ],
    ),
    subtitle: const Text('Discover and resume agent work across windows'),
    trailing: const Icon(Icons.chevron_right, size: 18),
    onTap: () => Navigator.pop(
      context,
      const TmuxUpgradeAction(
        feature: MonetizationFeature.agentLaunchPresets,
        blockedAction: 'Discover and resume terminal agent sessions',
        blockedOutcome:
            'Unlock Pro to find recent agent sessions and jump back into them.',
      ),
    ),
  );

  Widget _buildRecentSessionsSection(ThemeData theme) {
    final acpManager = widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
        ? ref.read(acpSessionManagerProvider)
        : null;
    final activeNativeKey = widget.activeNativeAcpSessionKey;
    final activeNativeCwd = activeNativeKey == null || acpManager == null
        ? null
        : acpManager.state.byKeyValue(activeNativeKey.value)?.cwd;
    return MuxRecentSessionsSection(
      session: widget.session,
      tmuxSessionName: widget.tmuxSessionName,
      remoteMuxBackend: widget.remoteMuxBackend,
      scopeWorkingDirectory:
          widget.scopeWorkingDirectory ??
          resolveTmuxAiSessionScopeWorkingDirectory(
            activeNativeWorkingDirectory: activeNativeCwd,
            liveTerminalWorkingDirectory: activeTmuxWindow(_windows ?? const [])
                ?.currentPath,
            sessionWorkingDirectory: widget.session.workingDirectory,
          ),
      liveWindows: _windows ?? const [],
      isProUser: widget.isProUser,
      startClisInYoloMode: widget.startClisInYoloMode,
      preferredTool: _preferredLaunchTool,
      activeNativeAcpSessionKey: activeNativeKey,
      acpSessionManager: acpManager,
      loadModePreference: () async => widget.agentWindowModePreference,
      logTelemetry: true,
      onAction: (action) => Navigator.pop(context, action),
      headerBuilder: (context, toggle, {required expanded}) => ListTile(
        dense: true,
        visualDensity: _tmuxNavigatorDenseVisualDensity,
        minTileHeight: muxNavigatorMinTouchTarget(theme.platform),
        contentPadding: _tmuxNavigatorTilePadding,
        horizontalTitleGap: 12,
        minLeadingWidth: 18,
        leading: Icon(
          Icons.smart_toy_outlined,
          size: 18,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        title: const Row(
          children: [
            Expanded(
              child: Text(
                'Recent terminal sessions',
                overflow: TextOverflow.ellipsis,
              ),
            ),
            SizedBox(width: 8),
            PremiumBadge(),
          ],
        ),
        trailing: Icon(
          expanded ? Icons.expand_less : Icons.expand_more,
          size: 18,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        onTap: toggle,
      ),
    );
  }
}

/// Bottom sheet for picking an AI coding tool to launch in a new tmux window.
class TmuxToolPickerSheet extends StatelessWidget {
  /// Creates a new [TmuxToolPickerSheet].
  const TmuxToolPickerSheet({
    required this.onToolSelected,
    required this.onEmptyWindow,
    this.onToolLongPressed,
    this.installedToolsFuture,
    this.preferredTool,
    this.nativeAcpTools = const <AgentLaunchTool>{},
    this.hiddenTools = const <AgentLaunchTool>{},
    super.key,
  });

  /// Future that resolves to the set of agent CLIs detected on the remote
  /// host, or `null` if the caller could not initiate detection. While the
  /// future is pending the picker shows a loading indicator. Once it
  /// completes, only the detected tools are listed; if it resolves to an
  /// empty set (or fails), no CLI tools are shown but "Empty window"
  /// remains available.
  final Future<Set<AgentLaunchTool>>? installedToolsFuture;

  /// Host-configured preferred tool, if one exists.
  final AgentLaunchTool? preferredTool;

  /// Tools the user hid on this host, even if detection found them.
  final Set<AgentLaunchTool> hiddenTools;

  /// Tools that can launch either a terminal window or a native ACP session.
  final Set<AgentLaunchTool> nativeAcpTools;

  /// Called when the user selects a tool.
  final void Function(AgentLaunchTool tool) onToolSelected;

  /// Called when the user holds an ACP-capable tool for a one-off choice.
  final void Function(AgentLaunchTool tool)? onToolLongPressed;

  /// Called when the user selects an empty window.
  final VoidCallback onEmptyWindow;

  /// All tools that can be shown in the picker, in display order.
  static const _allTools = AgentLaunchTool.uiDisplayOrder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final screenHeight = mediaQuery.size.height;
    final viewInsets = mediaQuery.viewInsets;
    final visibleHeight = screenHeight > viewInsets.bottom
        ? screenHeight - viewInsets.bottom
        : screenHeight;
    final preferredSheetHeight = math.min(
      screenHeight * _tmuxToolPickerMaxHeightFactor,
      _tmuxToolPickerMaxHeightCap,
    );
    final maxSheetHeight = math.min(visibleHeight, preferredSheetHeight);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Text('New window', style: theme.textTheme.titleMedium),
                ),
                FutureBuilder<Set<AgentLaunchTool>>(
                  future: installedToolsFuture,
                  builder: (context, snapshot) {
                    if (installedToolsFuture != null &&
                        snapshot.connectionState != ConnectionState.done) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator.adaptive(
                                strokeWidth: 2,
                              ),
                            ),
                            SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Detecting installed CLIs…',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    final Iterable<AgentLaunchTool> availableTools;
                    if (installedToolsFuture == null) {
                      availableTools = [
                        ...AgentLaunchTool.activeDisplayOrder,
                        if (preferredTool != null &&
                            preferredTool!.isDeprecated)
                          preferredTool!,
                      ];
                    } else if (snapshot.hasError) {
                      availableTools = const <AgentLaunchTool>[];
                    } else {
                      final installed =
                          snapshot.data ?? const <AgentLaunchTool>{};
                      availableTools = _allTools.where(installed.contains);
                    }
                    final tools = orderedAgentLaunchTools(
                      availableTools.where(
                        (tool) => !hiddenTools.contains(tool),
                      ),
                      preferredTool: preferredTool,
                    );
                    if (tools.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Text(
                          availableTools.isEmpty
                              ? 'No supported CLIs found on PATH.'
                              : 'All installed agents are hidden. Unhide them in Agent Management.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      );
                    }
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final tool in tools)
                          ListTile(
                            visualDensity: _tmuxNavigatorDenseVisualDensity,
                            minTileHeight: 42,
                            contentPadding: nativeAcpTools.contains(tool)
                                ? _tmuxToolPickerOptionsTilePadding
                                : _tmuxNavigatorTilePadding,
                            horizontalTitleGap: 12,
                            minLeadingWidth: 20,
                            leading: TmuxToolPickerSheet._iconForTool(
                              tool,
                              theme,
                            ),
                            title: Text(tool.label),
                            subtitle: tool.isDeprecated
                                ? Text(
                                    'Deprecated · use '
                                    '${tool.deprecatedReplacement!.label}',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  )
                                : null,
                            trailing: nativeAcpTools.contains(tool)
                                ? IconButton(
                                    key: ValueKey(
                                      'agent-window-mode-options-${tool.name}',
                                    ),
                                    tooltip: 'Choose window mode',
                                    onPressed: onToolLongPressed == null
                                        ? null
                                        : () => onToolLongPressed!(tool),
                                    constraints: const BoxConstraints.tightFor(
                                      width: 36,
                                      height: 36,
                                    ),
                                    style: IconButton.styleFrom(
                                      tapTargetSize:
                                          MaterialTapTargetSize.padded,
                                    ),
                                    padding: EdgeInsets.zero,
                                    iconSize: 18,
                                    color: theme.colorScheme.primary,
                                    icon: const Icon(Icons.more_horiz_rounded),
                                  )
                                : null,
                            onTap: () => onToolSelected(tool),
                            onLongPress:
                                nativeAcpTools.contains(tool) &&
                                    onToolLongPressed != null
                                ? () => onToolLongPressed!(tool)
                                : null,
                          ),
                      ],
                    );
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  visualDensity: _tmuxNavigatorDenseVisualDensity,
                  minTileHeight: 42,
                  contentPadding: _tmuxNavigatorTilePadding,
                  horizontalTitleGap: 12,
                  minLeadingWidth: 20,
                  leading: Icon(
                    Icons.terminal,
                    color: theme.colorScheme.onSurfaceVariant,
                    size: 18,
                  ),
                  title: const Text('Empty terminal'),
                  onTap: onEmptyWindow,
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static Widget _iconForTool(AgentLaunchTool tool, ThemeData theme) =>
      AgentToolIcon(tool: tool, color: theme.colorScheme.primary);
}

class _TmuxNewWindowMenuItem extends StatelessWidget {
  const _TmuxNewWindowMenuItem({required this.icon, required this.label});

  final Widget icon;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(width: 24, child: Center(child: icon)),
      const SizedBox(width: 12),
      Flexible(child: Text(label)),
    ],
  );
}

/// A list that equals another holding the same objects in the same order.
@immutable
class _IdenticalItems<T> {
  const _IdenticalItems(this.items);

  final List<T> items;

  @override
  bool operator ==(Object other) {
    if (other is! _IdenticalItems<T> || other.items.length != items.length) {
      return false;
    }
    for (var i = 0; i < items.length; i++) {
      if (!identical(items[i], other.items[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(items.map(identityHashCode));
}

/// Projects tracked sessions once, keeping synthetic window numbers stable.
class MuxWindowProjection {
  /// Creates the lookups and orders sessions by creation time and identity.
  MuxWindowProjection(
    List<TmuxWindow> windows,
    List<AcpSessionState> sessions, {
    AcpSessionKey? selectedChat,
    bool liveOrphansOnly = false,
    this.bridges = const {},
  }) : sessionsByBridge = acpWindowSessionsByBridge(
         sessions,
         windows: windows,
         selectedChat: selectedChat,
       ) {
    final serverBridges = <String>{};
    var nextIndex = 0;
    for (final window in windows) {
      nextIndex = math.max(nextIndex, window.index + 1);
      final bridge = window.nativeAcpBridgeId;
      if (bridge != null) {
        serverBridges.add(bridge);
        final session = sessionForWindow(window);
        if (session != null) {
          nativeIndices[session.key] = window.index;
          final title = window.agentSessionDisplayTitle;
          if (title != null) windowTitles[session.key] = title;
        }
      }
    }
    orphanSessions =
        sessions
            .where(
              (session) =>
                  session.isOpenMuxWindow &&
                  !serverBridges.contains(session.key.bridgeId) &&
                  (!liveOrphansOnly || session.isLive),
            )
            .toList()
          ..sort((a, b) {
            final created = a.createdAt.compareTo(b.createdAt);
            return created != 0 ? created : a.key.value.compareTo(b.key.value);
          });
    for (final session in orphanSessions) {
      nativeIndices[session.key] = nextIndex++;
    }
    folderLabels = acpWindowFolderLabels([
      for (final session in sessions)
        if (nativeIndices.containsKey(session.key))
          (session, windowTitles[session.key]),
    ]);
  }

  /// Host turn and request counts for windows without a live local chat.
  final Map<String, MonkeyMuxAcpBridgeMetadata> bridges;

  /// Only filter after binding native sessions to their server windows.
  /// Otherwise a folded chat can reappear as an unbound session.
  ({
    List<TmuxWindow> windows,
    List<AcpSessionState> sessions,
    List<Widget> sections,
  })
  groupWindows(
    List<TmuxWindow> windows, {
    required bool inboxView,
    required bool arranging,
    required AcpSessionKey? selectedChat,
    required OpeningNativeChat? opening,
    required Widget Function(TmuxWindow) windowRow,
    required Widget Function(AcpSessionState) sessionRow,
  }) {
    if (arranging || !inboxView) {
      return (
        windows: windows,
        sessions: orphanSessions,
        sections: const <Widget>[],
      );
    }
    final inbox = MuxInbox<Widget Function()>(enabled: inboxView);
    final visible = [
      for (final w in windows)
        if (inbox.keep(
          () => windowRow(w),
          window: w,
          session: sessionForWindow(w),
          bridge: bridges[w.nativeAcpBridgeId],
          selected: isMuxWindowSelectedHere(w, selectedChat, opening: opening),
        ))
          w,
    ];
    final sessions = [
      for (final session in orphanSessions)
        if (inbox.keep(
          () => sessionRow(session),
          session: session,
          bridge: bridges[session.key.bridgeId],
          selected: session.key == selectedChat,
        ))
          session,
    ];
    return (
      windows: visible,
      sessions: sessions,
      sections: inbox.sections((build) => build(), slivers: true),
    );
  }

  /// Carry the conversation the user saw even if sibling sessions reorder
  /// before the tap is dispatched. Unattached windows use remote discovery.
  String? liveSessionIdForWindow(TmuxWindow window) {
    final session = sessionForWindow(window);
    if (session == null ||
        !session.isLive ||
        session.key.acpSessionId.isEmpty) {
      return null;
    }
    return session.key.acpSessionId;
  }

  /// Disambiguating folders for the native windows shown by this list.
  late final Map<AcpSessionKey, String> folderLabels;

  /// Sessions keyed by the identity supplied by server windows.
  final Map<(String, String), AcpSessionState> sessionsByBridge;

  /// Native sessions without a server window, in stable display order.
  late final List<AcpSessionState> orphanSessions;

  /// Server or synthetic window index for each tracked session.
  final nativeIndices = <AcpSessionKey, int>{};

  /// Session labels reported by the server windows hosting tracked sessions.
  final windowTitles = <AcpSessionKey, String>{};

  /// Title for [session], falling back to its server window's session label.
  String sessionTitle(AcpSessionState session) => _windowActionTitle(
    acpSessionDisplayTitle(session, windowTitle: windowTitles[session.key]),
    folderLabels[session.key],
  );

  /// Resolves native activity without scanning the session list per row.
  AcpSessionState? sessionForWindow(TmuxWindow window) =>
      sessionsByBridge[(window.nativeAcpBridgeId, window.nativeAcpProviderId)];
}

/// Loads persisted native session titles for [hostId], keyed by
/// `(bridgeId, providerId)`, so unattached native windows keep their title
/// even before preloading or when talking to an older helper.
///
/// Bridge/provider pairs with multiple distinct recent sessions (including
/// untitled entries) are conservatively omitted so a shared bridge never
/// mislabels an untitled fork or another conversation.
Future<Map<(String, String), String>> loadRecentNativeWindowTitles(
  AcpSessionManager manager,
  int hostId,
) async {
  try {
    final recents = await manager.loadRecentSessions();
    final sessionIdByBridge = <(String, String), String>{};
    final ambiguousBridges = <(String, String)>{};
    final titles = <(String, String), String>{};
    for (final recent in recents) {
      if (recent.hostId != hostId) continue;
      final key = (recent.bridgeId, recent.providerId);
      final existingSessionId = sessionIdByBridge[key];
      if (existingSessionId == null) {
        sessionIdByBridge[key] = recent.acpSessionId;
      } else if (existingSessionId != recent.acpSessionId) {
        ambiguousBridges.add(key);
        titles.remove(key);
        continue;
      }
      if (ambiguousBridges.contains(key)) continue;
      final title = recent.title?.trim();
      if (title == null || title.isEmpty) continue;
      titles.putIfAbsent(key, () => title);
    }
    return titles;
  } on Object {
    return const <(String, String), String>{};
  }
}

/// A native chat whose starting view covers the window shown before it.
/// [bridgeId] is null until a new chat has a window of its own.
typedef OpeningNativeChat = ({String? bridgeId});

/// A native chat is selected by this device. Only terminal selection follows
/// the server, and only while the terminal is on screen.
///
/// While a chat is [opening], only its own window counts: the one it covers
/// is no longer on screen, so choosing it has to go back to it.
bool isMuxWindowSelectedHere(
  TmuxWindow window,
  AcpSessionKey? chat, {
  OpeningNativeChat? opening,
}) {
  if (opening != null) {
    return window.isNativeAcp && window.nativeAcpBridgeId == opening.bridgeId;
  }
  return window.isNativeAcp
      ? window.nativeAcpBridgeId == chat?.bridgeId
      : chat == null && window.isActive;
}

// The badge already names routine ready, running and waiting states. Keep
// distinctive details such as read-only, scheduled work and cancellation.
String? _nativeWindowDetail(AcpSessionState session, String? folder) {
  final snapshot = AcpActivitySnapshot.fromSession(session);
  final hasExtraDetail =
      snapshot.status == AcpConnectionStatus.ready &&
      !snapshot.needsInput &&
      switch (snapshot.promptStatus) {
        AcpPromptStatus.sending || AcpPromptStatus.cancelling => true,
        AcpPromptStatus.idle =>
          !snapshot.activeWork && session.backgroundWork.watches.isNotEmpty,
        AcpPromptStatus.streaming => false,
      };
  final details = [
    ?folder,
    if (session.remoteWriter != null)
      acpSessionActivityDisplay(session).label
    else if (hasExtraDetail)
      acpActivitySnapshotDisplay(snapshot).label,
  ];
  return details.isEmpty ? null : details.join(' · ');
}

TerminalProgress? _nativeWindowProgress(AcpSessionState session) =>
    acpActivityTerminalProgress(acpSessionActivityDisplay(session));

// Actions outside the row still need the same disambiguating path.
String _windowActionTitle(String title, String? folder) =>
    folder == null ? title : '$title · $folder';

/// The identity, activity and text rendered by either expanded window list.
///
/// Lists make one for each window whenever any window changes, only to find
/// that most rows stay as they are. So it compares what it was made from, and
/// works out the text, which takes a number of pattern searches, when a row is
/// built.
@immutable
class MuxWindowPresentation {
  /// Projects a server window, optionally substituting store screenshot text.
  MuxWindowPresentation.window(
    TmuxWindow this.window, {
    required this.isActive,
    this.session,
    this.bridge,
    this.folder,
    bool showProgress = true,
    String? displayTitle,
    String? fallbackTitle,
  }) : index = window.index,
       _showProgress = showProgress,
       _displayTitle = displayTitle,
       _fallbackTitle = fallbackTitle,
       linkedArtifacts = window.linkedArtifacts;

  /// Projects a tracked native session that has no server window.
  MuxWindowPresentation.session(
    AcpSessionState this.session, {
    required this.index,
    required this.isActive,
    this.bridge,
    this.folder,
    this.linkedArtifacts = const <WindowLinkedArtifact>[],
  }) : window = null,
       _showProgress = true,
       _displayTitle = null,
       _fallbackTitle = null;

  /// Server window, when one exists.
  final TmuxWindow? window;

  /// Tracked native session, when available.
  final AcpSessionState? session;

  /// Host state for a native window without a live local session.
  final MonkeyMuxAcpBridgeMetadata? bridge;

  /// Displayed window number.
  final int index;

  /// Whether the parent currently selects this row.
  final bool isActive;

  final bool _showProgress;
  final String? _displayTitle;
  final String? _fallbackTitle;

  /// Primary label.
  late final String title =
      _displayTitle ??
      switch (session) {
        final session? => acpSessionDisplayTitle(
          session,
          windowTitle: window?.agentSessionDisplayTitle,
        ),
        null =>
          window!.agentSessionDisplayTitle ??
              _nonEmptyTrimmed(_fallbackTitle) ??
              window!.listTitle,
      };

  /// The title to announce for a specific row action or confirmation.
  String get actionTitle => _windowActionTitle(title, folder);

  /// Shortest unique folder suffix for a duplicate native title.
  final String? folder;

  /// Optional secondary label.
  late final String? subtitle = _displayTitle != null
      ? null
      : session == null
      ? window!.listSubtitle
      : _nativeWindowDetail(session!, folder);

  /// Progress reported by native activity or the terminal.
  late final TerminalProgress? progress = !_showProgress
      ? null
      : session == null
      ? window!.activityProgress
      : _nativeWindowProgress(session!);

  /// Durable external artifacts (such as PRs) linked to this window.
  final List<WindowLinkedArtifact> linkedArtifacts;

  /// Representative artifact shown as a passive indicator on the window row.
  WindowLinkedArtifact? get primaryLinkedArtifact =>
      LinkedArtifactsSummary.from(linkedArtifacts)?.primary;

  /// Whether this window is pinned to the top of the window list.
  bool get isPinned => window?.isPinned ?? false;

  /// Whether this is a native agent window.
  bool get isNative => session != null || (window?.isNativeAcp ?? false);

  /// Agent identity used for the icon.
  AgentLaunchTool? get tool => session != null
      ? agentToolForBuiltinAcpProviderId(session!.key.providerId)
      : window?.displayAgentTool;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MuxWindowPresentation &&
          window == other.window &&
          session == other.session &&
          bridge == other.bridge &&
          index == other.index &&
          isActive == other.isActive &&
          folder == other.folder &&
          _showProgress == other._showProgress &&
          _displayTitle == other._displayTitle &&
          _fallbackTitle == other._fallbackTitle &&
          listEquals(linkedArtifacts, other.linkedArtifacts);

  @override
  int get hashCode => Object.hash(
    window,
    session,
    bridge,
    index,
    isActive,
    folder,
    _showProgress,
    _displayTitle,
    _fallbackTitle,
    Object.hashAll(linkedArtifacts),
  );

  static String? _nonEmptyTrimmed(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }
}

/// Matches the focus node owned by the [MuxWindowRow] for [stableKey],
/// working in both debug and release builds without relying on `debugLabel`.
bool isMuxWindowRowFocusNode(FocusNode node, String stableKey) =>
    node.context
        ?.findAncestorWidgetOfExactType<MuxWindowRow>()
        ?.presentation
        .window
        ?.stableKey ==
    stableKey;

/// The smallest touch target the platform's guidelines allow: 44 pt on
/// Apple platforms and 48 dp elsewhere.
double muxNavigatorMinTouchTarget(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => 44,
      _ => kMinInteractiveDimension,
    };

/// Shared window row for the bar, sheet and sidebar.
class MuxWindowRow extends StatefulWidget {
  /// Creates a window row; parents retain navigation and close ownership.
  const MuxWindowRow({
    required this.presentation,
    required this.onTap,
    required this.onClose,
    this.connectionEntry,
    this.inBar = false,
    this.comfortable = false,
    this.autofocus = false,
    this.arranging = false,
    this.canEditLayout = false,
    this.reorderIndex,
    this.partitionPosition,
    this.partitionLength,
    this.canMoveEarlier = false,
    this.canMoveLater = false,
    this.onTogglePin,
    this.onMoveEarlier,
    this.onMoveLater,
    this.onEnterArrange,
    this.promoteEligibility = const TerminalPromoteEligibility.hidden(),
    this.onPromoteToNativeChat,
    this.demoteEligibility = const TerminalDemoteEligibility.hidden(),
    this.onDropToTerminal,
    this.onOpenLinkedArtifacts,
    super.key,
  });

  /// Projected window content.
  final MuxWindowPresentation presentation;

  /// Selects or dismisses the row in its parent.
  final VoidCallback onTap;

  /// Runs the parent's confirmation and close action.
  final VoidCallback onClose;

  /// Connections use host-reported alerts and quota warnings in the same
  /// slot as the switcher's local status, with stable per-session keys.
  final ConnectionWindowEntry? connectionEntry;

  /// Uses the persistent bar's leading inset and window number size.
  final bool inBar;

  /// Adds space when the navigator fills a page of its own.
  final bool comfortable;

  /// Whether the row takes keyboard focus when its scope has none.
  final bool autofocus;

  /// Whether the enclosing navigator is in Arrange mode.
  final bool arranging;

  /// Whether this server window supports pinning and reordering.
  final bool canEditLayout;

  /// Index inside the enclosing [SliverReorderableList], or null when this row
  /// cannot be dragged (single-item partition, orphan session, or at rest).
  final int? reorderIndex;

  /// 1-based position inside the window's partition, for accessibility.
  final int? partitionPosition;

  /// Total rows inside the window's partition, for accessibility.
  final int? partitionLength;

  /// Whether this window can move earlier within its partition.
  final bool canMoveEarlier;

  /// Whether this window can move later within its partition.
  final bool canMoveLater;

  /// Pins or unpins this window.
  final VoidCallback? onTogglePin;

  /// Moves this window one slot earlier within its partition.
  final VoidCallback? onMoveEarlier;

  /// Moves this window one slot later within its partition.
  final VoidCallback? onMoveLater;

  /// Enters Arrange mode from this row's context menu.
  final VoidCallback? onEnterArrange;

  /// Eligibility for promoting this terminal window to Native Chat.
  final TerminalPromoteEligibility promoteEligibility;

  /// Promotes this terminal window in place to Native Chat.
  final VoidCallback? onPromoteToNativeChat;

  /// Eligibility for demoting this native chat window to a terminal.
  final TerminalDemoteEligibility demoteEligibility;

  /// Demotes this native chat window in place to a resumed terminal CLI.
  final VoidCallback? onDropToTerminal;

  /// Opens the linked artifacts sheet for this row without switching windows.
  final VoidCallback? onOpenLinkedArtifacts;

  @override
  State<MuxWindowRow> createState() => _MuxWindowRowState();
}

/// All that a [MuxWindowRow] shows. A row is built from this alone, so it
/// stays as it is until one of these changes.
typedef _MuxWindowRowView = ({
  MuxWindowPresentation presentation,
  ConnectionWindowEntry? connectionEntry,
  bool inBar,
  bool comfortable,
  bool autofocus,
  bool arranging,
  bool canEditLayout,
  bool hasMenuActions,
  int? reorderIndex,
  int? partitionPosition,
  int? partitionLength,
  bool canTogglePin,
  bool canMoveEarlier,
  bool canMoveLater,
  bool canOpenLinkedArtifacts,
});

/// What a [MuxWindowRow] can do. Each looks up its callback when it is used.
abstract interface class _MuxWindowRowActions {
  FocusNode get tileFocusNode;
  void tap();
  void close();
  void togglePin();
  void moveEarlier();
  void moveLater();
  void openLinkedArtifacts();
  KeyEventResult handleKeyEvent(FocusNode node, KeyEvent event);
  Future<void> openContextMenu(BuildContext menuContext, {Offset? position});
}

class _MuxWindowRowState extends State<MuxWindowRow>
    with MemoizedRow<MuxWindowRow>
    implements _MuxWindowRowActions {
  @override
  final FocusNode tileFocusNode = FocusNode();

  @override
  void dispose() {
    tileFocusNode.dispose();
    super.dispose();
  }

  @override
  void tap() => widget.onTap();

  @override
  void close() => widget.onClose();

  @override
  void togglePin() => widget.onTogglePin?.call();

  @override
  void moveEarlier() => widget.onMoveEarlier?.call();

  @override
  void moveLater() => widget.onMoveLater?.call();

  @override
  void openLinkedArtifacts() => widget.onOpenLinkedArtifacts?.call();

  @override
  KeyEventResult handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !widget.canEditLayout) {
      return KeyEventResult.ignored;
    }
    final hardware = HardwareKeyboard.instance;
    if (!hardware.isAltPressed ||
        hardware.isControlPressed ||
        hardware.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
        widget.canMoveEarlier &&
        widget.onMoveEarlier != null) {
      widget.onMoveEarlier!();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
        widget.canMoveLater &&
        widget.onMoveLater != null) {
      widget.onMoveLater!();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Future<void> openContextMenu(
    BuildContext menuContext, {
    Offset? position,
  }) async {
    final p = widget.presentation;
    final hasArtifacts =
        p.linkedArtifacts.isNotEmpty && widget.onOpenLinkedArtifacts != null;
    final hasWindowActions = p.window != null && _hasMenuActions;
    if ((!hasArtifacts && !hasWindowActions) || widget.arranging) return;
    if (position == null) {
      unawaited(HapticFeedback.mediumImpact());
    }
    // While the menu is open, the host can give this row's ID to another
    // window. These act on the window that the menu was opened for.
    final MuxWindowRow(:onOpenLinkedArtifacts, :onTogglePin, :onClose) = widget;
    final action = await showMuxWindowContextMenu(
      context: menuContext,
      globalPosition: position,
      isPinned: p.isPinned,
      linkedArtifactCount: hasArtifacts ? p.linkedArtifacts.length : 0,
      primaryLinkedArtifact: hasArtifacts ? p.primaryLinkedArtifact : null,
      showPin: p.window != null && widget.canEditLayout,
      showArrange:
          p.window != null &&
          widget.canEditLayout &&
          widget.onEnterArrange != null,
      showOpenInNativeChat:
          p.window != null && widget.promoteEligibility.showAction,
      canOpenInNativeChat:
          p.window != null &&
          widget.promoteEligibility.canPromote &&
          widget.onPromoteToNativeChat != null,
      openInNativeChatDisabledReason: widget.promoteEligibility.disabledReason,
      showDropToTerminal:
          p.window != null && widget.demoteEligibility.showAction,
      canDropToTerminal:
          p.window != null &&
          widget.demoteEligibility.canDemote &&
          widget.onDropToTerminal != null,
      dropToTerminalDisabledReason: widget.demoteEligibility.disabledReason,
      showClose: p.window != null,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case MuxWindowContextAction.linkedArtifacts:
        onOpenLinkedArtifacts?.call();
      case MuxWindowContextAction.togglePin:
        onTogglePin?.call();
      case MuxWindowContextAction.arrange:
        widget.onEnterArrange?.call();
      case MuxWindowContextAction.openInNativeChat:
        widget.onPromoteToNativeChat?.call();
      case MuxWindowContextAction.dropToTerminal:
        widget.onDropToTerminal?.call();
      case MuxWindowContextAction.close:
        onClose();
    }
  }

  bool get _hasMenuActions =>
      widget.canEditLayout ||
      widget.promoteEligibility.showAction ||
      widget.demoteEligibility.showAction;

  static Widget _windowStatus(MuxWindowPresentation p) {
    final window = p.window;
    if (p.isNative) {
      // A preloaded session hasn't necessarily been viewed on this device.
      final session = p.session;
      if (!p.isActive &&
          window != null &&
          window.hasAlert &&
          (session == null ||
              !acpSessionMuxStatusDisplay(session).needsInput)) {
        return TmuxWindowStatusBadge(window: window);
      }
      return AcpMuxWindowStatusBadge(
        session: session,
        fallback: window == null
            ? AcpMuxWindowFallback.recent
            : AcpMuxWindowFallback.native,
      );
    }
    return TmuxWindowStatusBadge(window: window!, inferUnsampledShell: true);
  }

  @override
  Widget build(BuildContext context) {
    final view = (
      presentation: widget.presentation,
      connectionEntry: widget.connectionEntry,
      inBar: widget.inBar,
      comfortable: widget.comfortable,
      autofocus: widget.autofocus,
      arranging: widget.arranging,
      canEditLayout: widget.canEditLayout,
      hasMenuActions: _hasMenuActions,
      reorderIndex: widget.reorderIndex,
      partitionPosition: widget.partitionPosition,
      partitionLength: widget.partitionLength,
      canTogglePin: widget.onTogglePin != null,
      canMoveEarlier: widget.canMoveEarlier && widget.onMoveEarlier != null,
      canMoveLater: widget.canMoveLater && widget.onMoveLater != null,
      canOpenLinkedArtifacts: widget.onOpenLinkedArtifacts != null,
    );
    return memoizedRow(view, () => _buildRow(context, view, this));
  }

  static Widget _buildRow(
    BuildContext context,
    _MuxWindowRowView view,
    _MuxWindowRowActions actions,
  ) {
    final theme = Theme.of(context);
    final p = view.presentation;
    final orphan = p.window == null;
    final connection = view.connectionEntry != null;
    final connectionSession = connection && p.session != null;
    final (prefix, identity) = switch ((connection, orphan)) {
      (true, _) when p.session != null => (
        'connection-native-acp',
        p.session!.key.value,
      ),
      (true, _) => ('connection-window', p.window!.stableKey),
      (false, true) => (
        view.inBar ? 'monkeymux-acp' : 'native-acp',
        p.session!.key.value,
      ),
      (false, false) => (
        view.inBar ? 'monkeymux-window' : 'tmux-window',
        '${p.index}',
      ),
    };
    final scheme = theme.colorScheme;
    final fill = p.isActive
        ? scheme.primaryContainer
        : connection
        ? theme.scaffoldBackgroundColor
        : view.inBar
        ? scheme.surfaceContainerHighest
        : scheme.surface;
    final secondaryColor = legibleColor(
      scheme.onSurfaceVariant,
      background: fill,
    );
    final iconColor = p.isActive
        ? legibleColor(scheme.onPrimaryContainer, background: fill)
        : secondaryColor;
    final numberFill = view.inBar && !connection
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerHighest;
    final numberSize = view.inBar ? 22.0 : 24.0;
    final iconSize = view.inBar && orphan ? 17.0 : 16.0;
    final icon = AgentToolIcon(
      key: ValueKey('$prefix-agent-icon-$identity'),
      tool: p.tool,
      size: iconSize,
      color: iconColor,
      fallbackIcon: p.isNative ? Icons.smart_toy_outlined : Icons.terminal,
    );
    final badgeKey = switch ((connection, orphan)) {
      (true, _) when connectionSession => '$prefix-indicator-$identity',
      (true, _) => 'connection-native-acp-window-indicator-$identity',
      (false, true) =>
        '$prefix-${view.inBar ? 'native' : 'indicator'}-$identity',
      (false, false) =>
        '${view.inBar ? 'monkeymux-native-badge' : 'native-acp-window-indicator'}-$identity',
    };
    final progressKey = orphan || connection
        ? '$prefix-progress-$identity'
        : '${view.inBar ? 'monkeymux-window' : 'native-acp-window'}-progress-$identity';
    final minTouchTarget = muxNavigatorMinTouchTarget(theme.platform);
    final hasLinkedArtifacts =
        p.linkedArtifacts.isNotEmpty && view.canOpenLinkedArtifacts;
    final showContextMenu =
        !view.arranging &&
        (hasLinkedArtifacts || (!orphan && view.hasMenuActions));

    final entry = view.connectionEntry;
    final task = entry == null
        ? muxTaskBadge(context, p.window, p.session, bridge: p.bridge)
        : muxTaskBadge(
            context,
            entry.window,
            entry.session,
            reason: entry.reason,
            bridge: entry.bridge,
          );
    final status =
        task ??
        (entry == null
            ? _windowStatus(p)
            : ConnectionWindowStatusChip(entry: entry));
    // Only the controls change in Arrange. The number, title, status and
    // progress keep their original columns, including at large text sizes.
    final showPin = view.arranging && !orphan;
    final identitySlot = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        MuxWindowNumber(
          key: orphan ? ValueKey('$prefix-number-slot-$identity') : null,
          index: p.index,
          minimumSize: numberSize,
          background: numberFill,
          foreground: legibleColor(
            p.isActive ? scheme.onSurface : secondaryColor,
            background: numberFill,
          ),
        ),
        SizedBox(width: view.inBar ? 10 : 12),
        SizedBox.square(
          dimension: iconSize,
          child: showPin
              ? Icon(
                  p.isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                  size: iconSize,
                  color: p.isPinned
                      ? scheme.onPrimaryContainer
                      : secondaryColor,
                )
              : p.isNative
              ? AcpNativeBadgeOverlay(
                  size: iconSize,
                  color: legibleColor(
                    iconColor,
                    background: scheme.surfaceContainerHigh,
                  ),
                  badgeKey: ValueKey(badgeKey),
                  child: icon,
                )
              : icon,
        ),
      ],
    );
    final leading = showPin
        ? Tooltip(
            message: p.isPinned ? 'Unpin' : 'Pin to top',
            child: Semantics(
              button: true,
              toggled: p.isPinned,
              child: InkWell(
                key: ValueKey('mux-arrange-pin-${p.window!.stableKey}'),
                onTap: view.canTogglePin ? actions.togglePin : null,
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(height: minTouchTarget, child: identitySlot),
              ),
            ),
          )
        : switch (p.session) {
            // The small native badge overlaps the center of the agent icon.
            // Give the whole leading slot one tooltip, keeping the native
            // badge's semantics and the rest of the row's long-press menu.
            final session? => Tooltip(
              message: '${session.providerLabel} · ${session.cwd}',
              child: TooltipVisibility(
                visible: false,
                child: SizedBox(height: minTouchTarget, child: identitySlot),
              ),
            ),
            null => identitySlot,
          };
    final Widget trailing;
    if (view.arranging) {
      if (orphan) {
        trailing = SizedBox.square(dimension: minTouchTarget);
      } else {
        final stableKey = p.window!.stableKey;
        final dragGlyph = Icon(
          Icons.drag_handle,
          size: 18,
          color: view.reorderIndex != null
              ? secondaryColor
              : secondaryColor.withAlpha(64),
        );
        final dragHandle = SizedBox.square(
          key: ValueKey('mux-arrange-drag-$stableKey'),
          dimension: minTouchTarget,
          child: Center(child: dragGlyph),
        );
        trailing = view.reorderIndex == null
            ? ExcludeSemantics(child: dragHandle)
            : ReorderableDragStartListener(
                index: view.reorderIndex!,
                child: MouseRegion(
                  cursor: SystemMouseCursors.grab,
                  child: Tooltip(
                    message: 'Drag to reorder',
                    child: Semantics(
                      label: 'Reorder ${p.title}',
                      child: dragHandle,
                    ),
                  ),
                ),
              );
      }
    } else {
      trailing = IconButton(
        key: connection ? ValueKey('$prefix-close-$identity') : null,
        icon: Icon(Icons.close, size: 17, color: secondaryColor),
        visualDensity: VisualDensity.standard,
        constraints: BoxConstraints.tightFor(
          width: minTouchTarget,
          height: minTouchTarget,
        ),
        padding: EdgeInsets.zero,
        tooltip: 'Close window “${p.actionTitle}”',
        onPressed: actions.close,
      );
    }

    final rowOwnsFocusNode = view.arranging && !orphan;
    Widget tile = Builder(
      builder: (tileContext) => ListTile(
        key: ValueKey(
          connection
              ? '$prefix-${connectionSession ? 'window' : 'row'}-$identity'
              : orphan && !view.inBar
              ? 'native-acp-session-$identity'
              : '$prefix-$identity',
        ),
        focusNode: rowOwnsFocusNode ? null : actions.tileFocusNode,
        autofocus: !rowOwnsFocusNode && view.autofocus,
        visualDensity: VisualDensity.standard,
        minVerticalPadding: view.comfortable ? 2 : 0,
        minTileHeight: muxWindowRowMinHeight + (view.comfortable ? 4 : 0),
        titleAlignment: ListTileTitleAlignment.center,
        selected: p.isActive,
        selectedTileColor: scheme.primaryContainer,
        contentPadding: EdgeInsetsDirectional.only(
          start: view.inBar ? 12 : 16,
          end: 4,
        ),
        horizontalTitleGap: 8,
        minLeadingWidth: 48,
        shape: orphan
            ? null
            : RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        leading: leading,
        title: MuxWindowLabel(
          title: p.title,
          subtitle: p.subtitle,
          folder: p.folder,
          subtitleKey: !view.inBar
              ? ValueKey('$prefix-subtitle-$identity')
              : null,
          pinned: p.isPinned,
          showPinIndicator: !view.arranging,
          pinKey: p.window == null
              ? null
              : ValueKey('$prefix-pin-indicator-${p.window!.stableKey}'),
          linkedArtifact: p.primaryLinkedArtifact,
          showLinkedArtifactIndicator: !view.arranging,
          linkedArtifactKey: p.primaryLinkedArtifact == null
              ? null
              : ValueKey('$prefix-artifact-indicator-$identity'),
          active: p.isActive,
          background: fill,
          status: status,
          progress: p.progress == null
              ? null
              : MuxWindowProgressIndicator(
                  key: ValueKey(progressKey),
                  progress: p.progress!,
                  background: fill,
                  semanticsWindowLabel: orphan
                      ? 'Native agent window: ${p.title}'
                      : p.isActive
                      ? null
                      : '${view.inBar ? 'MonkeyMux' : 'Terminal'} window ${p.index}: ${p.title}',
                ),
        ),
        trailing: trailing,
        onTap: view.arranging ? null : actions.tap,
        onLongPress: showContextMenu
            ? () => unawaited(actions.openContextMenu(tileContext))
            : null,
      ),
    );

    if (showContextMenu) {
      final innerTile = tile;
      tile = Builder(
        builder: (menuContext) => GestureDetector(
          behavior: HitTestBehavior.translucent,
          onSecondaryTapDown: (details) => unawaited(
            actions.openContextMenu(
              menuContext,
              position: details.globalPosition,
            ),
          ),
          child: innerTile,
        ),
      );
    }

    final canEditLayout = !orphan && view.canEditLayout;
    final customActions = <CustomSemanticsAction, VoidCallback>{
      if (hasLinkedArtifacts)
        CustomSemanticsAction(
          label: 'Linked artifacts (${p.linkedArtifacts.length})',
        ): actions.openLinkedArtifacts,
      if (canEditLayout && view.canTogglePin)
        CustomSemanticsAction(label: p.isPinned ? 'Unpin' : 'Pin to top'):
            actions.togglePin,
      if (canEditLayout && view.canMoveEarlier)
        const CustomSemanticsAction(label: 'Move up'): actions.moveEarlier,
      if (canEditLayout && view.canMoveLater)
        const CustomSemanticsAction(label: 'Move down'): actions.moveLater,
    };
    if (canEditLayout) {
      final positionSummary =
          view.arranging &&
              view.partitionPosition != null &&
              view.partitionLength != null
          ? '${p.title}, ${p.isPinned ? 'pinned' : 'unpinned'}, '
                'position ${view.partitionPosition} of ${view.partitionLength}'
          : null;
      tile = Focus(
        focusNode: rowOwnsFocusNode ? actions.tileFocusNode : null,
        autofocus: rowOwnsFocusNode && view.autofocus,
        skipTraversal: !rowOwnsFocusNode,
        canRequestFocus: rowOwnsFocusNode,
        onKeyEvent: actions.handleKeyEvent,
        child: Semantics(
          label: positionSummary,
          customSemanticsActions: customActions.isEmpty ? null : customActions,
          child: tile,
        ),
      );
    } else if (customActions.isNotEmpty) {
      tile = Semantics(customSemanticsActions: customActions, child: tile);
    }

    if (view.arranging && orphan) {
      return Opacity(opacity: 0.65, child: tile);
    }
    return tile;
  }
}

/// Accessible progress shared by expanded rows and the compact rail.
class MuxWindowProgressIndicator extends StatelessWidget {
  /// Creates a progress indicator with optional window semantics.
  const MuxWindowProgressIndicator({
    required this.progress,
    required this.semanticsWindowLabel,
    this.background,
    this.compact = false,
    super.key,
  });

  /// Reported progress state and percentage.
  final TerminalProgress progress;

  /// Window label, omitted for the active window.
  final String? semanticsWindowLabel;

  /// Surface behind the progress track, including the selection fill.
  final Color? background;

  /// Uses the thinner rail indicator.
  final bool compact;

  String get _progressLabel => switch (progress.state) {
    TerminalProgressState.normal => 'progress',
    TerminalProgressState.error => 'progress, error',
    TerminalProgressState.indeterminate => 'progress, indeterminate',
    TerminalProgressState.pausedOrWarning => 'progress, paused or warning',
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
    final hasPercentage = percentage != null;
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final indicatorValue = hasPercentage
        ? progress.fraction
        : (disableAnimations ? 0.5 : null);

    // The expanded bar sits on surfaceContainerHighest itself. A translucent
    // track stays distinct there as well as over the selected window.
    final fill = background ?? colorScheme.surfaceContainerHighest;
    final track = Color.alphaBlend(
      colorScheme.onSurface.withValues(alpha: .14),
      fill,
    );
    final color = legibleColor(_color(colorScheme), background: fill);
    final indicator = ExcludeSemantics(
      // Moving, it repaints itself alone.
      child: RepaintBoundary(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: indicatorValue,
            minHeight: compact ? 2 : 3,
            color: color,
            backgroundColor: legibleColor(
              track,
              background: color,
              minimumContrast: 3,
            ),
          ),
        ),
      ),
    );
    final windowLabel = semanticsWindowLabel;
    if (windowLabel == null) {
      return indicator;
    }
    return Semantics(
      label: '$windowLabel, $_progressLabel',
      value: hasPercentage ? '$percentage' : null,
      minValue: hasPercentage ? '0' : null,
      maxValue: hasPercentage ? '100' : null,
      role: hasPercentage
          ? SemanticsRole.progressBar
          : SemanticsRole.loadingSpinner,
      child: indicator,
    );
  }
}

/// Opens the same project-scoped picker from the home preview and both
/// window lists. Keep each agent's bridge and launch profile with its rows
/// even if the user changes the filter before selecting a session.
Future<
  ({
    ToolSessionInfo session,
    AcpResumableSessionPickerConfig config,
    bool held,
  })?
>
showMuxSessionPicker({
  required BuildContext context,
  required AiSessionProviderEntry entry,
  required List<AgentLaunchTool> tools,
  required SshSession session,
  required AgentSessionDiscoveryService discovery,
  required RemoteMuxBackend backend,
  required List<TmuxWindow> Function() windows,
  required String? workingDirectory,
  required AcpSessionManager? manager,
  required AcpSessionKey? activeKey,
  required int initialMaxSessions,
  String? liveWorkingDirectory,
  int sessionFetchStep = 12,
  bool allowModePicker = false,
}) async {
  final providers = builtinNativeAcpProvidersByTool();
  final agents = <String, AcpResumableSessionPickerConfig>{};
  // Keep the shortcut the user tapped visible next to All agents.
  for (final tool in orderedAgentLaunchTools(
    tools,
    preferredTool: entry.resolvedTool,
  )) {
    final name = tool.discoveredSessionToolName!;
    final providerId = providers[tool];
    final backing = manager != null && providerId != null
        ? findLiveAcpSessionForProvider(
            manager.state,
            hostId: session.hostId,
            providerId: providerId,
            preferredKey: activeKey,
            workingDirectory: workingDirectory,
          )
        : null;
    agents[name] = AcpResumableSessionPickerConfig.resolve(
      toolName: name,
      manager: manager,
      acpSession: backing,
      workingDirectory: workingDirectory,
      discoverFallback: (maxSessions) => discovery.discoverSessionsStream(
        session,
        workingDirectory: workingDirectory,
        maxPerTool: maxSessions,
        toolName: name,
      ),
      enrichResult:
          (
            result, {
            required archivedOnly,
            required authoritativeArchiveFilter,
            required archivedSessionIds,
            required acpBridgeId,
          }) => archivedOnly
          ? result
          : mergeLiveMonkeyMuxAgentSessions(
              result,
              backend: backend,
              windows: windows(),
              toolName: name,
              acpBridgeId: acpBridgeId,
              workingDirectory: liveWorkingDirectory,
              includeTerminalWindows: !authoritativeArchiveFilter,
              excludedSessionIds: archivedSessionIds,
              extraLiveSessions: manager == null
                  ? const <ToolSessionInfo>[]
                  : liveAcpToolSessionsForHost(
                      manager.state,
                      hostId: session.hostId,
                      toolName: name,
                      acpBridgeId: acpBridgeId,
                      excludedSessionIds: archivedSessionIds,
                    ),
            ),
    );
  }

  final current =
      activeKey != null &&
          activeKey.hostId == session.hostId &&
          activeKey.acpSessionId.isNotEmpty
      ? activeKey
      : null;
  final canChooseMode =
      allowModePicker &&
      backend == RemoteMuxBackend.monkeyMux &&
      tools.any(providers.containsKey);
  ToolSessionInfo? held;
  final selected = await AiSessionPickerSheet.forAgents(
    agents: agents,
    initialToolName: entry.allAgents ? null : entry.toolName,
    currentToolName: agentToolForBuiltinAcpProviderId(current?.providerId)
        ?.discoveredSessionToolName,
    currentSessionId: current?.acpSessionId,
    initialMaxSessions: initialMaxSessions,
    sessionFetchStep: sessionFetchStep,
    longPressHint: canChooseMode
        ? 'Hold a session to choose terminal or native chat.'
        : null,
    onSessionLongPress: canChooseMode ? (session) => held = session : null,
  ).show(context);
  final picked = held ?? selected;
  if (picked == null) return null;
  return (
    session: picked,
    config: agents[picked.toolName]!,
    held: held != null,
  );
}

/// Retains lazy history discovery and resolves resume modes for both window lists.
class MuxRecentSessionsSection extends ConsumerStatefulWidget {
  /// Creates a history section whose header and dismissal belong to its parent.
  const MuxRecentSessionsSection({
    required this.session,
    required this.tmuxSessionName,
    required this.remoteMuxBackend,
    required this.scopeWorkingDirectory,
    required this.liveWindows,
    required this.isProUser,
    required this.startClisInYoloMode,
    required this.loadModePreference,
    required this.onAction,
    required this.headerBuilder,
    this.preferredTool,
    this.activeNativeAcpSessionKey,
    this.acpSessionManager,
    this.inBar = false,
    this.logTelemetry = false,
    super.key,
  });

  /// SSH connection used for discovery.
  final SshSession session;

  /// Multiplexer session identity.
  final String tmuxSessionName;

  /// Backend that supplies the live windows.
  final RemoteMuxBackend remoteMuxBackend;

  /// Effective directory after applying the parent's explicit scope.
  final String? scopeWorkingDirectory;

  /// Current server windows, including high-confidence agent identities.
  final List<TmuxWindow> liveWindows;

  /// Whether native resume is available to this user.
  final bool isProUser;

  /// Preserves the user's CLI launch preference.
  final bool startClisInYoloMode;

  /// Reads the current preferred mode when a session is selected.
  final Future<AgentWindowModePreference> Function() loadModePreference;

  /// Delivers a resolved resume action for parent-specific dismissal.
  final ValueChanged<TmuxNavigatorAction> onAction;

  /// Builds the parent's header around shared expansion state.
  final Widget Function(
    BuildContext,
    VoidCallback toggle, {
    required bool expanded,
  })
  headerBuilder;

  /// Preferred tool appears first in the provider list.
  final AgentLaunchTool? preferredTool;

  /// Currently focused native ACP session, if one fills the viewport.
  final AcpSessionKey? activeNativeAcpSessionKey;

  /// Session manager used to query live ACP session lists, archive controls,
  /// and open-session status indicators on MonkeyMux connections.
  final AcpSessionManager? acpSessionManager;

  /// Uses the persistent bar's provider spacing.
  final bool inBar;

  /// Retains the navigator's existing history telemetry.
  final bool logTelemetry;

  @override
  ConsumerState<MuxRecentSessionsSection> createState() =>
      _MuxRecentSessionsSectionState();
}

class _MuxRecentSessionsSectionState
    extends ConsumerState<MuxRecentSessionsSection> {
  bool _expanded = false;
  bool _initialized = false;
  Set<AgentLaunchTool>? _installedTools;
  bool _detectingInstalledTools = false;
  bool _installedToolsFailed = false;
  int _installedToolsGeneration = 0;
  ValueListenable<Set<AgentLaunchTool>?>? _installedToolsListenable;

  AgentSessionDiscoveryService get _discovery =>
      ref.read(agentSessionDiscoveryServiceProvider);

  @override
  void dispose() {
    _installedToolsListenable?.removeListener(_handleInstalledToolsUpdated);
    _installedToolsListenable = null;
    _installedToolsGeneration++;
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant MuxRecentSessionsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session.connectionId != widget.session.connectionId ||
        oldWidget.tmuxSessionName != widget.tmuxSessionName) {
      _installedToolsListenable?.removeListener(_handleInstalledToolsUpdated);
      _installedToolsListenable = null;
      _expanded = false;
      _initialized = false;
      _installedTools = null;
      _detectingInstalledTools = false;
      _installedToolsFailed = false;
      _installedToolsGeneration++;
    }
  }

  void _bindInstalledToolsListenable() {
    final next = ref
        .read(tmuxServiceProvider)
        .installedAgentToolsListenable(widget.session.connectionId);
    if (identical(_installedToolsListenable, next)) return;
    _installedToolsListenable?.removeListener(_handleInstalledToolsUpdated);
    _installedToolsListenable = next;
    next?.addListener(_handleInstalledToolsUpdated);
  }

  void _handleInstalledToolsUpdated() {
    if (!mounted || !_initialized) return;
    final updated = _installedToolsListenable?.value;
    if (updated == null) return;
    _applyDetectedInstalledTools(updated);
  }

  void _applyDetectedInstalledTools(Set<AgentLaunchTool> detected) {
    final next = Set<AgentLaunchTool>.unmodifiable(detected);
    final changed =
        _installedTools == null ||
        _installedTools!.length != next.length ||
        !_installedTools!.containsAll(next);
    if (!changed && !_detectingInstalledTools && !_installedToolsFailed) {
      return;
    }
    setState(() {
      _installedTools = next;
      _detectingInstalledTools = false;
      _installedToolsFailed = false;
    });
  }

  void _loadInstalledTools({bool forceRefresh = false}) {
    _bindInstalledToolsListenable();
    final generation = ++_installedToolsGeneration;
    final shouldShowLoading = _installedTools == null;
    if (shouldShowLoading != _detectingInstalledTools ||
        _installedToolsFailed) {
      setState(() {
        _detectingInstalledTools = shouldShowLoading;
        _installedToolsFailed = false;
      });
    }
    final tmuxService = ref.read(tmuxServiceProvider);
    unawaited(() async {
      try {
        final detected = forceRefresh
            ? await tmuxService.refreshInstalledAgentTools(widget.session)
            : await tmuxService.detectInstalledAgentTools(widget.session);
        if (!mounted || generation != _installedToolsGeneration) return;
        _applyDetectedInstalledTools(detected);
      } on Object {
        if (!mounted || generation != _installedToolsGeneration) return;
        final shouldSurfaceFailure =
            _installedTools == null || _resolvedSessionTools().isEmpty;
        if (!_detectingInstalledTools &&
            (!shouldSurfaceFailure || _installedToolsFailed)) {
          return;
        }
        setState(() {
          _detectingInstalledTools = false;
          if (shouldSurfaceFailure) {
            _installedToolsFailed = true;
          }
        });
      }
    }());
  }

  List<AgentLaunchTool> _liveMonkeyMuxAgentTools() {
    final acpManager = widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
        ? widget.acpSessionManager
        : null;
    return [
      ...liveMonkeyMuxResumableAgentTools(
        widget.remoteMuxBackend,
        widget.liveWindows,
      ),
      if (acpManager != null)
        for (final session in liveAcpToolSessionsForHost(
          acpManager.state,
          hostId: widget.session.hostId,
        ))
          ?session.tool,
    ];
  }

  List<AgentLaunchTool> _resolvedSessionTools() =>
      resolveResumableInstalledAgentTools(
        _installedTools ?? const <AgentLaunchTool>{},
        liveTools: _liveMonkeyMuxAgentTools(),
        preferredTool: widget.preferredTool,
      );

  Future<void> _resumeSession(
    ToolSessionInfo info, {
    bool forceModePicker = false,
    String? launchProfile,
    Future<AcpSessionError?> Function(ToolSessionInfo session)?
    unarchiveSession,
  }) async {
    final tool = info.tool ?? agentDescriptorForLabel(info.toolName)?.tool;
    final providerId = tool == null
        ? null
        : builtinNativeAcpProvidersByTool()[tool];
    if (tool != null &&
        providerId != null &&
        widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      final preference = await widget.loadModePreference();
      if (!mounted) return;
      final mode = await resolveAgentWindowMode(
        context: context,
        tool: tool,
        isProUser: widget.isProUser,
        preference: preference,
        forcePicker: forceModePicker,
      );
      if (!mounted || mode == null) {
        return;
      }
      if (mode == AgentWindowMode.nativeAcp) {
        widget.onAction(
          TmuxResumeAcpSessionAction(
            providerId: providerId,
            acpSessionId: info.sessionId,
            workingDirectory: info.workingDirectory,
            additionalDirectories: info.additionalDirectories,
            unarchiveFirst: info.archived,
          ),
        );
        return;
      }
    }
    if (info.archived && unarchiveSession != null) {
      final error = await unarchiveSession(info);
      if (!mounted) return;
      if (error != null) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(error.message)));
        return;
      }
    }
    String? executable;
    if (tool != null && tool.needsExecutableProbe) {
      try {
        final resolved = await ref
            .read(tmuxServiceProvider)
            .resolveAgentToolExecutable(widget.session, tool);
        if (resolved != tool.commandName) {
          executable = resolved;
        }
      } on Object {
        // Fall back to the canonical command name if resolution fails.
      }
      if (!mounted) return;
    }
    final command = _discovery.buildResumeCommand(
      info,
      startInYoloMode: widget.startClisInYoloMode,
      launchProfile: launchProfile,
      windows: widget.session.remoteIsWindows,
      executable: executable,
    );
    widget.onAction(
      TmuxResumeSessionAction(
        command,
        workingDirectory: info.workingDirectory,
        agentTool: tool,
      ),
    );
  }

  Future<void> _showSessionPicker(
    AiSessionProviderEntry provider,
    List<AgentLaunchTool> tools,
  ) async {
    if (widget.logTelemetry && !provider.allAgents) {
      unawaited(
        ref
            .read(telemetryServiceProvider)
            .logSessionHistoryOpened(
              tool: telemetryAgentToolName(provider.toolName),
              sessionCount: 0,
            ),
      );
    }
    final picked = await showMuxSessionPicker(
      context: context,
      entry: provider,
      tools: tools,
      session: widget.session,
      discovery: _discovery,
      backend: widget.remoteMuxBackend,
      windows: () => widget.liveWindows,
      workingDirectory: widget.scopeWorkingDirectory,
      manager: widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
          ? widget.acpSessionManager
          : null,
      activeKey: widget.activeNativeAcpSessionKey,
      initialMaxSessions: widget.inBar ? 12 : 16,
      sessionFetchStep: widget.inBar ? 12 : 16,
      allowModePicker: true,
    );
    if (!mounted || picked == null) return;
    await _resumeSession(
      picked.session,
      forceModePicker: picked.held,
      launchProfile: picked.config.launchProfileForSession?.call(
        picked.session,
      ),
      unarchiveSession: picked.config.onUnarchiveSession,
    );
  }

  Stream<DiscoveredSessionsResult> _loadSessions(
    int maxSessions,
    List<AgentLaunchTool> tools,
  ) {
    final loggedTools = <String>{};
    final allowedToolNames = <String>{
      for (final tool in tools) ?tool.discoveredSessionToolName,
    };
    return _discovery
        .discoverSessionsStream(
          widget.session,
          workingDirectory: widget.scopeWorkingDirectory,
          maxPerTool: maxSessions,
          tools: tools,
        )
        .map((result) {
          final manager = widget.remoteMuxBackend == RemoteMuxBackend.monkeyMux
              ? widget.acpSessionManager
              : null;
          final merged = mergeLiveMonkeyMuxAgentSessions(
            result,
            backend: widget.remoteMuxBackend,
            windows: widget.liveWindows,
            allowedToolNames: allowedToolNames,
            extraLiveSessions: manager == null
                ? const <ToolSessionInfo>[]
                : liveAcpToolSessionsForHost(
                    manager.state,
                    hostId: widget.session.hostId,
                  ),
          );
          if (widget.logTelemetry) {
            for (final toolName in merged.attemptedTools) {
              if (!loggedTools.add(toolName)) continue;
              unawaited(
                ref
                    .read(telemetryServiceProvider)
                    .logAgentSessionsDetected(
                      tool: telemetryAgentToolName(toolName),
                      sessionCount: merged.sessions
                          .where((session) => session.toolName == toolName)
                          .length,
                      failed: merged.failedTools.contains(toolName),
                    ),
              );
            }
          }
          return merged;
        });
  }

  EdgeInsets get _contentPadding => widget.inBar
      ? const EdgeInsets.only(left: 52, right: 12)
      : _tmuxNavigatorGroupTilePadding;

  Widget _buildExpandedContent(ThemeData theme) {
    final hiddenTools = ref
        .watch(hiddenAgentToolsProvider(widget.session.hostId))
        .asData
        ?.value;
    if (hiddenTools == null ||
        (_detectingInstalledTools && _installedTools == null)) {
      return Padding(
        padding: _contentPadding.add(const EdgeInsets.symmetric(vertical: 8)),
        child: Row(
          children: [
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator.adaptive(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Detecting installed CLIs…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );
    }

    final available = _resolvedSessionTools();
    final orderedTools = available
        .where((tool) => !hiddenTools.contains(tool))
        .toList();
    if (available.isNotEmpty && orderedTools.isEmpty) {
      return ListTile(
        dense: true,
        contentPadding: _contentPadding,
        title: const Text(
          'All resumable agents are hidden. Unhide them in Agent Management.',
        ),
      );
    }
    if (orderedTools.isEmpty) {
      if (_installedToolsFailed) {
        return _buildDetectionRetryTile(
          theme,
          title: 'Could not detect installed CLIs',
        );
      }
      return ListTile(
        dense: true,
        visualDensity: _tmuxNavigatorDenseVisualDensity,
        contentPadding: _contentPadding,
        title: Text(
          'No installed agents with resumable sessions.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        subtitle: Text(
          'Tap to refresh',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        onTap: () => _loadInstalledTools(forceRefresh: true),
      );
    }

    final providerList = AiSessionProviderList(
      key: ValueKey((
        widget.session.connectionId,
        widget.tmuxSessionName,
        widget.scopeWorkingDirectory,
      )),
      tools: orderedTools,
      includeAllAgents: true,
      loadSessions: (maxSessions) => _loadSessions(maxSessions, orderedTools),
      itemBuilder: (context, provider) => AiSessionProviderTile(
        provider: provider,
        onTap: () => unawaited(_showSessionPicker(provider, orderedTools)),
        visualDensity: _tmuxNavigatorDenseVisualDensity,
        contentPadding: _contentPadding,
        minLeadingWidth: widget.inBar ? 18 : 20,
        iconSize: widget.inBar ? 16 : 20,
        iconColor: widget.inBar && provider.hasFailure
            ? theme.colorScheme.error
            : theme.colorScheme.primary,
      ),
    );
    if (_installedToolsFailed) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          providerList,
          _buildDetectionRetryTile(
            theme,
            title: 'Could not detect other installed CLIs',
          ),
        ],
      );
    }
    return providerList;
  }

  Widget _buildDetectionRetryTile(ThemeData theme, {required String title}) =>
      ListTile(
        dense: true,
        visualDensity: _tmuxNavigatorDenseVisualDensity,
        contentPadding: _contentPadding,
        title: Text(
          title,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
        subtitle: Text(
          'Tap to retry',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        onTap: () => _loadInstalledTools(forceRefresh: true),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        widget.headerBuilder(context, () {
          final nextExpanded = !_expanded;
          if (nextExpanded && widget.logTelemetry) {
            unawaited(
              ref
                  .read(telemetryServiceProvider)
                  .logSessionHistoryOpened(tool: 'all', sessionCount: 0),
            );
          }
          final shouldForceRefresh =
              _installedTools != null || _installedToolsFailed;
          setState(() {
            _expanded = nextExpanded;
            _initialized = _initialized || nextExpanded;
          });
          if (nextExpanded) {
            _loadInstalledTools(forceRefresh: shouldForceRefresh);
          }
        }, expanded: _expanded),
        if (_initialized)
          Offstage(
            offstage: !_expanded,
            // A folded list's loading spinner must not draw frames unseen.
            child: TickerMode(
              enabled: _expanded,
              child: _buildExpandedContent(theme),
            ),
          ),
      ],
    );
  }
}
