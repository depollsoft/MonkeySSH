// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, defaultTargetPlatform;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/routes.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/git_working_tree.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/snippet_key_tokens.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart' as monkey_themes;
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_concurrency_policy.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/agent_worktree_launcher.dart';
import 'package:monkeyssh/domain/services/agent_worktree_registry.dart';
import 'package:monkeyssh/domain/services/agent_worktree_service.dart';
import 'package:monkeyssh/domain/services/app_review_prompt_service.dart';
import 'package:monkeyssh/domain/services/device_debug_service.dart';
import 'package:monkeyssh/domain/services/git_working_tree_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_protocol.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/mux_session_end_holds.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/remote_clipboard_sync_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/shell_completion_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/controllers/system_keyboard_visibility_controller.dart';
import 'package:monkeyssh/presentation/providers/push_page_focus.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/screens/port_forward_browser_screen.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcut_scope.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_native_badge.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_search_bar.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/agent_usage_rings.dart';
import 'package:monkeyssh/presentation/widgets/agent_worktree_removal.dart';
import 'package:monkeyssh/presentation/widgets/display_fold.dart'
    show displayFoldContentGutter;
import 'package:monkeyssh/presentation/widgets/keyboard_toolbar.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/snippet_key_sender.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';
import 'package:monkeyssh/presentation/widgets/terminal_key_input.dart';
import 'package:monkeyssh/presentation/widgets/terminal_text_input_handler.dart';
import 'package:monkeyssh/presentation/widgets/terminal_theme_picker.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import 'package:xterm/xterm.dart';

import '../../helpers/fake_wakelock_plus_platform.dart';
import '../../helpers/terminal_screen_mux_fixture.dart';
import '../../helpers/tooltip_finder.dart';
import '../../support/fake_acp_session_manager.dart';
import '../../support/fake_agent_worktree.dart';
import '../../support/fake_git_working_tree_service.dart';

const _deleteDetectionMarker = '\u200B\u200B';
const _fastSettleStep = Duration(milliseconds: 200);
final Map<TargetPlatform, ThemeData> _defaultLightThemes = {};
final Map<TargetPlatform, ThemeData> _defaultDarkThemes = {};

ThemeData _defaultLightTheme() =>
    _defaultLightThemes.putIfAbsent(defaultTargetPlatform, ThemeData.light);

ThemeData _defaultDarkTheme() =>
    _defaultDarkThemes.putIfAbsent(defaultTargetPlatform, ThemeData.dark);

Future<int> _settle(WidgetTester tester) =>
    tester.pumpAndSettle(_fastSettleStep);

/// Settles a page transition in steps short enough that the wait ends well
/// inside the 700 ms the rating prompt waits after leaving a terminal.
Future<int> _settleRoute(WidgetTester tester) =>
    tester.pumpAndSettle(const Duration(milliseconds: 50));
String _trueColorLoginShellCommand(
  SshConnectionConfig config, {
  int hostId = 1,
}) =>
    'exec env COLORTERM=truecolor TERM_PROGRAM=kitty KITTY_WINDOW_ID=1 '
    'FORCE_HYPERLINK=1 '
    'MONKEYSSH_SHELL_TOKEN=${buildSshShellLineageToken(config, hostId: hostId)} '
    r"""/bin/sh -lc 'if [ -n "$SHELL" ]; then exec "$SHELL" -l; else exec /bin/sh; fi'""";

// A background SSH probe opens its own non-PTY channel.
SSHPtyConfig? _interactivePty() => any(named: 'pty', that: isNotNull);

void _stubTrueColorLoginShell(
  SSHClient client,
  SSHSession shell, {
  SshConnectionConfig config = const SshConnectionConfig(
    hostname: 'terminal.example.com',
    port: 22,
    username: 'root',
  ),
  VoidCallback? onOpen,
}) {
  when(
    () => client.execute(
      _trueColorLoginShellCommand(config),
      pty: any(named: 'pty'),
    ),
  ).thenAnswer((_) async {
    onOpen?.call();
    return shell;
  });
}

class _MockHostRepository extends Mock implements HostRepository {}

class _MockSshClient extends Mock implements SSHClient {
  @override
  Future<void> close() async {}
}

class _MockShellChannel extends Mock implements SSHSession {}

/// Records the periodic timers a zone creates so a test can see which are
/// still armed.
class _TrackedPeriodicTimer implements Timer {
  _TrackedPeriodicTimer(this._inner, this.period);

  final Timer _inner;
  final Duration period;

  @override
  void cancel() => _inner.cancel();

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;
}

/// Records every parsing pause/resume request the screen makes.
class _ParsingPauseRecordingSshSession extends SshSession {
  _ParsingPauseRecordingSshSession(SshSession source)
    : super(
        connectionId: source.connectionId,
        hostId: source.hostId,
        client: source.client,
        config: source.config,
      );

  final parsingPauseCalls = <bool>[];

  @override
  bool setTerminalParsingPaused({required bool paused}) {
    parsingPauseCalls.add(paused);
    return super.setTerminalParsingPaused(paused: paused);
  }
}

/// Holds every remote bridge lookup until [remoteBridgesGate] completes.
class _GatedRemoteBridgesAcpSessionManager extends FakeAcpSessionManager {
  final remoteBridgesGate = Completer<void>();
  int remoteBridgeLookups = 0;

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listRemoteBridges(int hostId) async {
    remoteBridgeLookups++;
    await remoteBridgesGate.future;
    return remoteBridges;
  }
}

/// Holds native-session startup before the bridge can be published.
class _GatedNativeAcpLaunchSessionManager extends FakeAcpSessionManager {
  _GatedNativeAcpLaunchSessionManager({required super.sessions});

  final startRequested = Completer<void>();
  final startGate = Completer<void>();

  @override
  Future<AcpSessionLaunchResult> startNewSession({
    required int hostId,
    required String providerId,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    if (!startRequested.isCompleted) startRequested.complete();
    await startGate.future;
    return super.startNewSession(
      hostId: hostId,
      providerId: providerId,
      cwd: cwd,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      launchCommandOverride: launchCommandOverride,
      providerLabelOverride: providerLabelOverride,
      autoApprovePermissions: autoApprovePermissions,
      permissionPolicy: permissionPolicy,
      replace: replace,
      workspace: workspace,
      onSessionPublished: onSessionPublished,
    );
  }
}

class _GatedStopAcpSessionManager extends FakeAcpSessionManager {
  _GatedStopAcpSessionManager({required super.sessions});

  final stopRequested = Completer<void>();
  final stopGate = Completer<void>();

  @override
  Future<void> stopSession(AcpSessionKey key) async {
    if (!stopRequested.isCompleted) stopRequested.complete();
    await stopGate.future;
    await super.stopSession(key);
  }
}

class _GatedTerminalThemeService extends TerminalThemeService {
  _GatedTerminalThemeService(super.settings, {required this.onGetThemeById});

  final Future<TerminalThemeData?> Function(String id) onGetThemeById;

  @override
  Future<TerminalThemeData?> getThemeById(String id) => onGetThemeById(id);
}

class _ListenerTrackingTerminal extends Terminal {
  final listeners = <VoidCallback>{};
  int listenerRegistrations = 0;

  @override
  void addListener(VoidCallback listener) {
    listenerRegistrations++;
    listeners.add(listener);
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners.remove(listener);
    super.removeListener(listener);
  }
}

class _LifecycleSshSession extends SshSession {
  _LifecycleSshSession(SshSession source)
    : super(
        connectionId: source.connectionId,
        hostId: source.hostId,
        client: source.client,
        config: source.config,
      );

  Future<void> completeAfterDisposal(
    WidgetTester tester,
    VoidCallback complete,
  ) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final registrations = trackedTerminal.listenerRegistrations;
    final reads = streamReads;
    final output = trackedTerminal.onOutput;
    final resize = trackedTerminal.onResize;
    complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect(trackedTerminal.listeners, isEmpty);
    expect(trackedTerminal.listenerRegistrations, registrations);
    expect(streamReads, reads);
    expect(trackedTerminal.onOutput, same(output));
    expect(trackedTerminal.onResize, same(resize));
  }

  final trackedTerminal = _ListenerTrackingTerminal();
  bool hasTerminal = false;
  Future<void>? pendingClose;
  Future<void>? pendingOpen;
  int delayedOpenNumber = 1;
  int openCalls = 0;
  int closeCalls = 0;
  int streamReads = 0;
  TerminalShellStatus? forcedShellStatus;

  @override
  TerminalShellStatus? get shellStatus =>
      forcedShellStatus ?? super.shellStatus;

  @override
  Terminal? get terminal => hasTerminal ? trackedTerminal : null;

  @override
  Terminal getOrCreateTerminal({int maxLines = 10000}) {
    super.getOrCreateTerminal(maxLines: maxLines);
    hasTerminal = true;
    return trackedTerminal;
  }

  @override
  Stream<void> get shellDoneStream {
    streamReads++;
    return super.shellDoneStream;
  }

  @override
  Stream<void> get shellCommandCompletedStream {
    streamReads++;
    return super.shellCommandCompletedStream;
  }

  @override
  Stream<String> get shellStdoutStream {
    streamReads++;
    return super.shellStdoutStream;
  }

  @override
  Future<void> closeShell({bool waitForStreams = true}) async {
    closeCalls++;
    await pendingClose;
    await super.closeShell(waitForStreams: waitForStreams);
  }

  @override
  Future<SSHSession> getShell({
    SSHPtyConfig? pty,
    bool requestPty = true,
    bool forceNew = false,
    String? command,
    bool returnToLoginShell = false,
  }) async {
    openCalls++;
    if (openCalls == delayedOpenNumber) await pendingOpen;
    return super.getShell(
      pty: pty,
      requestPty: requestPty,
      forceNew: forceNew,
      command: command,
      returnToLoginShell: returnToLoginShell,
    );
  }
}

class _MockMonetizationService extends Mock implements MonetizationService {}

class _MockAgentManagementService extends Mock
    implements AgentManagementService {}

Future<void> _completeSftpClose(Invocation _) async {}

class _MockRemoteFileService extends Mock implements RemoteFileService {}

class _MockSftpClient extends Mock implements SftpClient {
  _MockSftpClient() {
    when(close).thenAnswer(_completeSftpClose);
  }
}

class _FakeAndroidDeviceDebugPlatform implements AndroidDeviceDebugPlatform {
  @override
  bool get supported => true;

  @override
  Stream<String> get submittedPairingCodes => const Stream<String>.empty();

  @override
  Future<bool> showPairingCodePrompt({
    required String status,
    bool busy = false,
  }) async => true;

  @override
  Future<void> hidePairingCodePrompt() async {}

  @override
  Future<bool> returnToApp({required String status}) async => true;

  @override
  Future<void> hideReturnPrompt() async {}

  @override
  Future<bool> isWirelessDebuggingSupported() async => true;

  @override
  Future<AndroidAdbEndpoint?> discoverEndpoint(
    AndroidAdbServiceKind kind, {
    Duration timeout = const Duration(seconds: 6),
  }) async => null;

  @override
  Future<bool> openDeveloperOptions() async => true;
}

class _FakeRemoteAdbCommandRunner implements RemoteAdbCommandRunner {
  @override
  Future<RemoteAdbCommandResult> connect(
    SshSession session, {
    required String address,
  }) async => const RemoteAdbCommandResult(exitCode: 1, output: '');

  @override
  Future<RemoteAdbCommandResult> disconnect(
    SshSession session, {
    required String address,
  }) async => const RemoteAdbCommandResult(exitCode: 0, output: '');

  @override
  Future<bool> isAvailable(SshSession session) async => true;

  @override
  Future<RemoteListenerScope> listenerScope(
    SshSession session,
    int port,
  ) async => RemoteListenerScope.loopback;

  @override
  Future<bool> supportsPairing(SshSession session) async => true;

  @override
  Future<RemoteAdbCommandResult> pair(
    SshSession session, {
    required String address,
    required String pairingCode,
  }) async => const RemoteAdbCommandResult(exitCode: 1, output: '');
}

class _FakeSshSession extends Fake implements SshSession {}

/// A clipboard whose program reads or paste snapshot wait until [release].
class _BlockingKittyClipboardPlatform implements KittyClipboardPlatform {
  Completer<void>? _readGate;
  Completer<void>? _snapshotGate;

  void blockRead() => _readGate = Completer<void>();

  void blockSnapshot() => _snapshotGate = Completer<void>();

  void release() {
    _readGate?.complete();
    _snapshotGate?.complete();
  }

  @override
  Future<List<String>> availableTypes() async => const ['text/plain'];

  @override
  Future<Uint8List?> read(String mime) async {
    await _readGate?.future;
    return utf8.encode('clip');
  }

  @override
  Future<List<String>?> write(List<KittyClipboardEntry> entries) async => [
    for (final entry in entries) entry.mime,
  ];

  @override
  Future<KittyClipboardPasteRead> readPasteSnapshot() async {
    await _snapshotGate?.future;
    return KittyClipboardPasteRead.snapshot(
      KittyClipboardSnapshot({'text/plain': utf8.encode('caption')}),
    );
  }
}

class _MockTmuxService extends Mock implements TmuxService {
  String? detectedVersionValue;

  @override
  bool isExecChannelCoolingDown(SshSession session) => false;

  @override
  Future<String?> detectedVersion(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => detectedVersionValue;
}

class _MockPortForwardRepository extends Mock
    implements PortForwardRepository {}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {
  _MockMonkeyMuxService() {
    when(
      () => selectWindow(
        any(),
        any(),
        any(),
        windowId: any(named: 'windowId'),
        extraFlags: any(named: 'extraFlags'),
        clientImageSignatures: any(named: 'clientImageSignatures'),
        suppressReplay: any(named: 'suppressReplay'),
      ),
    ).thenAnswer((_) async {});
    when(
      () => replayActiveWindow(
        any(),
        any(),
        clientImageSignatures: any(named: 'clientImageSignatures'),
      ),
    ).thenAnswer((_) async => true);
  }

  MonkeyMuxServerStatus? runningStatus;
  Future<MonkeyMuxServerStatus?>? runningStatusFuture;
  MonkeyMuxServerStatus? installedHelpersStatus;
  String? helperVersion;
  String? detectedVersionValue;
  int installedHelperVersionCalls = 0;
  int runningServerStatusCalls = 0;
  int runningServerStatusFromInstalledHelpersCalls = 0;
  bool hasLiveControlChannelValue = false;
  bool supportsBracketedPasteControlInputValue = false;
  bool focusClientChangedValue = true;
  MonkeyMuxImageReplayResult imageReplayResult = MonkeyMuxImageReplayResult(
    served: const <int>{},
    retryableFailure: false,
  );
  final imageReplayFutures = <Future<MonkeyMuxImageReplayResult>>[];
  final controlOperations = <String>[];
  final resizeTerminalCalls =
      <({String sessionName, int columns, int rows, bool redraw})>[];
  final focusClientCalls = <({String sessionName, int columns, int rows})>[];
  final imageReplayCalls = <({String sessionName, Set<int> imageIds})>[];

  @override
  bool isExecChannelCoolingDown(SshSession session) => false;

  @override
  Future<String?> detectedVersion(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => detectedVersionValue;

  @override
  bool hasLiveControlChannel(SshSession session, String sessionName) =>
      hasLiveControlChannelValue;

  @override
  bool supportsBracketedPasteControlInput(
    SshSession session,
    String sessionName,
  ) => supportsBracketedPasteControlInputValue;

  @override
  Future<MonkeyMuxServerStatus?> runningServerStatus(
    SshSession session,
    MonkeyMuxInstallation installation,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    runningServerStatusCalls++;
    final statusFuture = runningStatusFuture;
    if (statusFuture != null) {
      return statusFuture;
    }
    return runningStatus;
  }

  @override
  Future<MonkeyMuxServerStatus?> runningServerStatusFromInstalledHelpers(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    runningServerStatusFromInstalledHelpersCalls++;
    return installedHelpersStatus;
  }

  @override
  Future<String?> installedHelperVersion(
    SshSession session,
    MonkeyMuxInstallation installation, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    installedHelperVersionCalls++;
    return helperVersion ?? installation.version;
  }

  @override
  Future<void> resizeTerminal(
    SshSession session,
    String sessionName, {
    required int columns,
    required int rows,
    int? cellWidth,
    int? cellHeight,
    bool redraw = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    controlOperations.add(redraw ? 'resize:redraw' : 'resize');
    resizeTerminalCalls.add((
      sessionName: sessionName,
      columns: columns,
      rows: rows,
      redraw: redraw,
    ));
  }

  @override
  Future<bool> focusClient(
    SshSession session,
    String sessionName, {
    required int columns,
    required int rows,
    int? cellWidth,
    int? cellHeight,
  }) async {
    controlOperations.add('focus');
    focusClientCalls.add((
      sessionName: sessionName,
      columns: columns,
      rows: rows,
    ));
    return focusClientChangedValue;
  }

  @override
  Future<MonkeyMuxImageReplayResult> requestImages(
    SshSession session,
    String sessionName,
    Iterable<int> imageIds,
  ) async {
    imageReplayCalls.add((
      sessionName: sessionName,
      imageIds: imageIds.toSet(),
    ));
    if (imageReplayFutures.isNotEmpty) {
      return imageReplayFutures.removeAt(0);
    }
    return imageReplayResult;
  }
}

final _noMonkeyMuxUploadProgress =
    ValueNotifier<Map<int, MonkeyMuxInstallProgress>>(const {});

class _MockMonkeyMuxInstallerService extends Mock
    implements MonkeyMuxInstallerService {
  @override
  ValueListenable<Map<int, MonkeyMuxInstallProgress>> get uploadProgress =>
      _noMonkeyMuxUploadProgress;
}

class _PromptingMonkeyMuxInstallerService implements MonkeyMuxInstallerService {
  _PromptingMonkeyMuxInstallerService({required this.request, this.upload});

  final MonkeyMuxInstallRequest request;

  /// When set, an approved install reports half its bytes uploaded and waits
  /// for this to complete before finishing.
  final Completer<void>? upload;
  final acceptedConfirmations = <bool>[];
  final progress = ValueNotifier<Map<int, MonkeyMuxInstallProgress>>(const {});
  int ensureInstalledCalls = 0;

  @override
  ValueListenable<Map<int, MonkeyMuxInstallProgress>> get uploadProgress =>
      progress;

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async {
    ensureInstalledCalls++;
    if (confirmInstall == null) {
      throw const MonkeyMuxInstallConfirmationRequiredException();
    }
    final accepted = await confirmInstall(request);
    acceptedConfirmations.add(accepted);
    if (!accepted) {
      final existingInstallation = reuseInstallation?.call();
      if (existingInstallation != null) {
        return existingInstallation;
      }
      throw const MonkeyMuxInstallDeclinedException();
    }
    final upload = this.upload;
    if (upload != null) {
      progress.value = {
        session.connectionId: MonkeyMuxInstallProgress(
          uploadedBytes: request.size ~/ 2,
          totalBytes: request.size,
        ),
      };
      await upload.future;
      progress.value = const {};
    }
    return MonkeyMuxInstallation(
      executablePath: '/tmp/monkeymux',
      platform: request.platform,
      version: request.version,
      installedDuringCall: true,
    );
  }

  @override
  void clearCache(int connectionId) {}

  @override
  Future<String> probePlatform(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
  }) async => request.platform;
}

class _MockAgentSessionDiscoveryService extends Mock
    implements AgentSessionDiscoveryService {}

class _ActiveTunnelsSshSession extends SshSession {
  _ActiveTunnelsSshSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    required super.config,
    required List<ActiveTunnelInfo> activeTunnels,
  }) : _activeTunnels = activeTunnels;

  final List<ActiveTunnelInfo> _activeTunnels;

  @override
  List<ActiveTunnelInfo> get activeTunnels => _activeTunnels;
}

class _RecordingSftpPage extends StatefulWidget {
  const _RecordingSftpPage({required this.onOpened});

  final VoidCallback onOpened;

  @override
  State<_RecordingSftpPage> createState() => _RecordingSftpPageState();
}

class _RecordingSftpPageState extends State<_RecordingSftpPage> {
  @override
  void initState() {
    super.initState();
    widget.onOpened();
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Text('SFTP opened'));
}

class _RecordingPortForwardBrowserPage extends StatefulWidget {
  const _RecordingPortForwardBrowserPage({
    required this.launch,
    required this.onOpened,
  });

  final PortForwardBrowserLaunch launch;
  final ValueChanged<PortForwardBrowserLaunch> onOpened;

  @override
  State<_RecordingPortForwardBrowserPage> createState() =>
      _RecordingPortForwardBrowserPageState();
}

class _RecordingPortForwardBrowserPageState
    extends State<_RecordingPortForwardBrowserPage> {
  @override
  void initState() {
    super.initState();
    widget.onOpened(widget.launch);
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Text('Forward browser opened'));
}

class _RecordingLocalNotificationService extends LocalNotificationService {
  final shownNotificationIds = <int>[];
  final clearedNotificationIds = <int>[];
  final shownTmuxAlerts =
      <
        ({
          int id,
          String title,
          String? subtitle,
          String body,
          TmuxAlertNotificationPayload payload,
        })
      >[];

  @override
  Future<void> showTmuxAlert({
    required int notificationId,
    required String title,
    required String body,
    required TmuxAlertNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency? urgency,
    TerminalNotificationSound? sound,
    Duration? timeout,
  }) async {
    shownNotificationIds.add(notificationId);
    shownTmuxAlerts.add((
      id: notificationId,
      title: title,
      subtitle: subtitle,
      body: body,
      payload: payload,
    ));
  }

  @override
  Future<void> clearTerminalNotification(int notificationId) async {
    clearedNotificationIds.add(notificationId);
  }

  @override
  Future<void> clearWindowNotification(int notificationId) async {
    clearedNotificationIds.add(notificationId);
  }
}

class _TestShellCompletionService extends ShellCompletionService {
  _TestShellCompletionService({
    required this.cachedSuggestions,
    this.completionSuggestions =
        const <String, List<ShellCompletionSuggestion>>{},
  });

  final List<ShellCompletionSuggestion> cachedSuggestions;
  final Map<String, List<ShellCompletionSuggestion>> completionSuggestions;
  final cachedInvocations = <ShellCompletionInvocation>[];
  final completeInvocations = <ShellCompletionInvocation>[];

  @override
  void primeHistory(SshSession session, ShellCompletionInvocation invocation) {}

  @override
  List<ShellCompletionSuggestion> cachedHistorySuggestions(
    SshSession session,
    ShellCompletionInvocation invocation,
  ) {
    cachedInvocations.add(invocation);
    return invocation.token == 'ch'
        ? cachedSuggestions
        : const <ShellCompletionSuggestion>[];
  }

  @override
  Future<List<ShellCompletionSuggestion>> complete(
    SshSession session,
    ShellCompletionInvocation invocation,
  ) async {
    completeInvocations.add(invocation);
    return completionSuggestions[invocation.token] ??
        const <ShellCompletionSuggestion>[];
  }
}

class _TestActiveSessionsNotifier extends ActiveSessionsNotifier {
  _TestActiveSessionsNotifier(
    this.session, {
    SshSession? reconnectSession,
    this.connectCompleter,
    this.onWaitForResumeLivenessProbe,
    this.reuseExistingOnConnect = false,
  }) : reconnectSession = reconnectSession ?? session;

  SshSession session;

  /// The session the next [connect] returns. A test can swap it so a retry
  /// gets a fresh session, as a real reconnect does.
  SshSession reconnectSession;
  final Completer<void>? connectCompleter;
  final Future<void> Function({required int hostId, int? connectionId})?
  onWaitForResumeLivenessProbe;
  final bool reuseExistingOnConnect;
  final disconnectedConnectionIds = <int>[];
  final connectForceNewValues = <bool>[];
  final automaticForwardHolds = <int>[];
  final automaticForwardReleases = <int>[];
  ConnectionAttemptStatus? _connectionAttempt;

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    final handler = onWaitForResumeLivenessProbe;
    if (handler != null) {
      await handler(hostId: hostId, connectionId: connectionId);
    }
  }

  @override
  void holdAutomaticForwardingUntilStarted(int hostId) =>
      automaticForwardHolds.add(hostId);

  @override
  bool isAutomaticForwardingHeld(int hostId) =>
      automaticForwardHolds.contains(hostId) &&
      !automaticForwardReleases.contains(hostId);

  @override
  Future<void> releaseAutomaticForwardingHold(int hostId) async =>
      automaticForwardReleases.add(hostId);

  Iterable<SshSession> get _sessions sync* {
    yield session;
    if (!identical(reconnectSession, session)) {
      yield reconnectSession;
    }
  }

  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{
    for (final testSession in _sessions)
      if (!disconnectedConnectionIds.contains(testSession.connectionId))
        testSession.connectionId: SshConnectionState.connected,
  };

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) =>
      _connectionAttempt?.hostId == hostId ? _connectionAttempt : null;

  @override
  void clearConnectionAttempt(int hostId) {
    if (_connectionAttempt?.hostId != hostId) {
      return;
    }
    _connectionAttempt = null;
    state = {...state};
  }

  @override
  List<int> getConnectionsForHost(int hostId) => _sessions
      .where(
        (testSession) =>
            testSession.hostId == hostId &&
            !disconnectedConnectionIds.contains(testSession.connectionId),
      )
      .map((testSession) => testSession.connectionId)
      .toList(growable: false);

  @override
  ActiveConnection? getActiveConnection(int connectionId) => null;

  @override
  SshSession? getSession(int connectionId) {
    for (final testSession in _sessions) {
      if (testSession.connectionId == connectionId &&
          !disconnectedConnectionIds.contains(connectionId)) {
        return testSession;
      }
    }
    return null;
  }

  @override
  void updateSessionTheme(
    int connectionId,
    String themeId, {
    required bool isDark,
  }) {
    if (getSession(connectionId)?.setTerminalThemeId(themeId, isDark: isDark) ??
        false) {
      state = {...state};
    }
  }

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    connectForceNewValues.add(forceNew);
    if (reuseExistingOnConnect &&
        !forceNew &&
        !disconnectedConnectionIds.contains(session.connectionId)) {
      return SshConnectionResult(
        success: true,
        connectionId: session.connectionId,
        reusedConnection: true,
      );
    }
    _updateConnectionAttempt(
      hostId,
      const ConnectionProgressUpdate(
        state: SshConnectionState.connecting,
        message: 'Preparing connection…',
      ),
      resetLog: true,
    );
    await connectCompleter?.future;
    disconnectedConnectionIds.remove(reconnectSession.connectionId);
    state = {
      ...state,
      reconnectSession.connectionId: SshConnectionState.connected,
    };
    _updateConnectionAttempt(
      hostId,
      const ConnectionProgressUpdate(
        state: SshConnectionState.connected,
        message: 'Connection established. Opening terminal…',
      ),
    );
    return SshConnectionResult(
      success: true,
      connectionId: reconnectSession.connectionId,
    );
  }

  void _updateConnectionAttempt(
    int hostId,
    ConnectionProgressUpdate update, {
    bool resetLog = false,
  }) {
    final existing = resetLog ? null : _connectionAttempt;
    final existingForHost = existing != null && existing.hostId == hostId
        ? existing
        : null;
    final logLines = <String>[...?existingForHost?.logLines];
    if (logLines.isEmpty || logLines.last != update.message) {
      logLines.add(update.message);
    }
    _connectionAttempt = ConnectionAttemptStatus(
      hostId: hostId,
      state: update.state,
      latestMessage: update.message,
      logLines: List.unmodifiable(logLines),
    );
    state = {...state};
  }

  @override
  Future<void> disconnect(int connectionId) async {
    if (!disconnectedConnectionIds.contains(connectionId)) {
      disconnectedConnectionIds.add(connectionId);
    }
    state = {...state}..remove(connectionId);
  }

  @override
  Future<void> handleUnexpectedDisconnect(
    int connectionId, {
    required String message,
  }) => disconnect(connectionId);

  void dropSessionButKeepConnectedState(int connectionId) {
    if (!disconnectedConnectionIds.contains(connectionId)) {
      disconnectedConnectionIds.add(connectionId);
    }
    state = {...state, connectionId: SshConnectionState.connected};
  }

  @override
  Future<void> syncBackgroundStatus() async {}
}

class _TestThemeModeNotifier extends ThemeModeNotifier {
  _TestThemeModeNotifier(this.mode);

  ThemeMode mode;

  @override
  ThemeMode build() => mode;

  @override
  Future<void> setThemeMode(ThemeMode mode) async {
    this.mode = mode;
    state = mode;
  }
}

// The app's scopes above the navigator: hardware shortcuts, and the system
// vertical bar iPhone Duo reports.
Widget _withAppScopes(
  Widget navigator, {
  required bool appShortcuts,
  SystemVerticalBar? verticalBar,
}) {
  final child = appShortcuts ? AppShortcutsHost(child: navigator) : navigator;
  return verticalBar == null
      ? child
      : SystemVerticalBarScope(bar: verticalBar, child: child);
}

Host _buildHost({
  required int id,
  String? autoConnectCommand,
  int? autoConnectSnippetId,
  String? tmuxSessionName,
  String? tmuxWorkingDirectory,
  String? tmuxExtraFlags,
  RemoteMuxBackend? remoteMuxBackend,
  bool autoConnectRequiresConfirmation = false,
  bool autoForwardPorts = false,
}) => Host(
  id: id,
  label: 'Terminal test host',
  hostname: 'terminal.example.com',
  port: 22,
  username: 'root',
  autoConnectCommand: autoConnectCommand,
  autoConnectSnippetId: autoConnectSnippetId,
  tmuxSessionName: tmuxSessionName,
  tmuxWorkingDirectory: tmuxWorkingDirectory,
  tmuxExtraFlags: tmuxExtraFlags,
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoConnectRequiresConfirmation: autoConnectRequiresConfirmation,
  autoForwardPorts: autoForwardPorts,
  remoteMuxBackend: remoteMuxBackend?.storageValue,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
);

const _proMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.pro(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

const _freeMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.free(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

TextEditingValue _editingValue(String text, {required int selectionOffset}) =>
    TextEditingValue(
      text: '$_deleteDetectionMarker$text',
      selection: TextSelection.collapsed(
        offset: _deleteDetectionMarker.length + selectionOffset,
      ),
    );

void registerTerminalScreenTests({required int partIndex}) {
  setUpAll(() {
    registerFallbackValue(const SSHPtyConfig());
    registerFallbackValue(const HostsCompanion());
    registerFallbackValue(<int>[]);
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(const Stream<List<int>>.empty());
    registerFallbackValue(_FakeSshSession());
    registerFallbackValue(<int, int>{});
    registerFallbackValue(MonetizationFeature.autoConnectAutomation);
    registerFallbackValue(monkey_themes.TerminalThemes.defaultDarkTheme);
    registerFallbackValue(SshExecPriority.normal);
  });

  if (partIndex == 0) {
    group('forced MonkeyMux reload', () {
      test('only preview builds show the menu action', () {
        for (final previewBuild in [false, true]) {
          final state = resolveForceMonkeyMuxReloadMenuState(
            previewBuild: previewBuild,
            backend: RemoteMuxBackend.monkeyMux,
            connected: true,
            hasLiveControlChannel: true,
          );
          expect(state.visible, previewBuild);
          expect(state.enabled, previewBuild);
        }
      });

      test('requires a connected MonkeyMux session with live control', () {
        for (final backend in RemoteMuxBackend.values) {
          for (final connected in [false, true]) {
            for (final liveControl in [false, true]) {
              final state = resolveForceMonkeyMuxReloadMenuState(
                previewBuild: true,
                backend: backend,
                connected: connected,
                hasLiveControlChannel: liveControl,
              );
              expect(state.visible, isTrue);
              expect(
                state.enabled,
                backend == RemoteMuxBackend.monkeyMux &&
                    connected &&
                    liveControl,
              );
            }
          }
        }
      });

      test('consumes force exactly once for the requested workspace', () {
        final request = MonkeyMuxForcedReloadRequest('work');
        expect(request.consumePolicy('other'), isNull);
        expect(
          request.consumePolicy('work'),
          MonkeyMuxServerUpdatePolicy.force,
        );
        expect(request.consumePolicy('work'), isNull);
      });

      test('failed or cancelled reconnect cannot force a later attach', () {
        final request = MonkeyMuxForcedReloadRequest('work')..cancel();
        expect(request.consumePolicy('work'), isNull);
      });
    });

    test(
      'only falls back when an initial MonkeyMux attach never established',
      () {
        expect(
          shouldFallbackFromUnestablishedMonkeyMuxAttach(
            reconnectAttempt: false,
            attachEstablished: false,
          ),
          isTrue,
        );
        expect(
          shouldFallbackFromUnestablishedMonkeyMuxAttach(
            reconnectAttempt: false,
            attachEstablished: true,
          ),
          isFalse,
        );
        expect(
          shouldFallbackFromUnestablishedMonkeyMuxAttach(
            reconnectAttempt: true,
            attachEstablished: false,
          ),
          isFalse,
        );
      },
    );

    group('terminal native selection helpers', () {
      test('runs terminal selection menu action before hiding toolbar', () {
        String? selectedText = 'alpha';
        String? copiedText;

        final onPressed = buildTerminalSelectionContextMenuAction(
          action: () => copiedText = selectedText,
          hideToolbar: () => selectedText = null,
        );

        onPressed();

        expect(copiedText, 'alpha');
        expect(selectedText, isNull);
      });

      test(
        'limits mobile terminal overflow menu to the visible keyboard area',
        () {
          const mediaQuery = MediaQueryData(
            size: Size(390, 844),
            viewInsets: EdgeInsets.only(bottom: 320),
          );

          expect(
            resolveTerminalOverflowMenuMaxHeight(
              mediaQuery: mediaQuery,
              isMobilePlatform: true,
              anchorTop: 120,
            ),
            396,
          );
          // A key in the vertical bar sits just above the keyboard; its menu
          // opens upward.
          expect(
            resolveTerminalOverflowMenuMaxHeight(
              mediaQuery: const MediaQueryData(
                size: Size(466, 678),
                viewInsets: EdgeInsets.only(bottom: 336),
              ),
              isMobilePlatform: true,
              anchorTop: 290,
            ),
            282,
          );
          expect(
            resolveTerminalOverflowMenuMaxHeight(
              mediaQuery: mediaQuery,
              isMobilePlatform: false,
              anchorTop: 120,
            ),
            isNull,
          );
          expect(
            resolveTerminalOverflowMenuMaxHeight(
              mediaQuery: const MediaQueryData(size: Size(390, 844)),
              isMobilePlatform: true,
              anchorTop: 120,
            ),
            isNull,
          );
        },
      );

      test('adds create snippet action after copy in terminal menu', () {
        var didCreateSnippet = false;

        final items = buildTerminalSelectionContextMenuButtonItems(
          defaultItems: const [
            ContextMenuButtonItem(
              type: ContextMenuButtonType.copy,
              onPressed: null,
            ),
            ContextMenuButtonItem(
              type: ContextMenuButtonType.paste,
              onPressed: null,
            ),
          ],
          onCopy: () {},
          onLookUp: () {},
          onSearchWeb: () {},
          onShare: () {},
          onCreateSnippet: () => didCreateSnippet = true,
          onPaste: () {},
        );

        final copyIndex = items.indexWhere(
          (item) => item.type == ContextMenuButtonType.copy,
        );
        final snippetIndex = items.indexWhere(
          (item) => item.label == 'Create Snippet',
        );

        expect(snippetIndex, copyIndex + 1);
        items[snippetIndex].onPressed!();
        expect(didCreateSnippet, isTrue);
      });

      test('omits create snippet action without selected text', () {
        final items = buildTerminalSelectionContextMenuButtonItems(
          defaultItems: const [
            ContextMenuButtonItem(
              type: ContextMenuButtonType.copy,
              onPressed: null,
            ),
          ],
          onCopy: () {},
          onLookUp: () {},
          onSearchWeb: () {},
          onShare: () {},
          onCreateSnippet: null,
          onPaste: () {},
        );

        expect(items.where((item) => item.label == 'Create Snippet'), isEmpty);
      });

      test('keeps key-token text from a selection literal in the snippet', () {
        final prefill = buildSnippetPrefillFromTerminalSelection(
          r'db.c.createIndex({key:1}) \{x',
        );
        expect(prefill.command, r'db.c.createIndex(\{key:1}) \{x');
        expect(
          parseSnippetKeySequence(prefill.command!).plainText,
          r'db.c.createIndex({key:1}) \{x',
        );
      });

      test('builds snippet name from selected terminal text', () {
        final longLine = List.filled(80, 'a').join();
        final truncatedLine = '${List.filled(57, 'a').join()}...';

        expect(
          buildSnippetNameFromTerminalSelection('\n  git status\n'),
          'git status',
        );
        expect(
          buildSnippetNameFromTerminalSelection('   \n'),
          'Terminal selection',
        );
        expect(
          buildSnippetNameFromTerminalSelection('$longLine\nsecond'),
          truncatedLine,
        );
      });

      test('prefers terminal controller selection over system selection', () {
        expect(
          resolveTerminalSelectionPlainText(
            terminalControllerSelectionText: 'controller text',
            systemSelectionPlainText: 'system text',
          ),
          'controller text',
        );
      });

      test('falls back to system selection text when controller is empty', () {
        expect(
          resolveTerminalSelectionPlainText(
            terminalControllerSelectionText: null,
            systemSelectionPlainText: 'system text',
          ),
          'system text',
        );
        expect(
          resolveTerminalSelectionPlainText(
            terminalControllerSelectionText: '',
            systemSelectionPlainText: 'system text',
          ),
          'system text',
        );
      });

      test('returns null when no selection text is available', () {
        expect(
          resolveTerminalSelectionPlainText(
            terminalControllerSelectionText: null,
            systemSelectionPlainText: null,
          ),
          isNull,
        );
        expect(
          resolveTerminalSelectionPlainText(
            terminalControllerSelectionText: '',
            systemSelectionPlainText: '',
          ),
          isNull,
        );
      });

      test('hides terminal selection toolbar when action throws', () {
        var didHideToolbar = false;

        final onPressed = buildTerminalSelectionContextMenuAction(
          action: () => throw StateError('copy failed'),
          hideToolbar: () => didHideToolbar = true,
        );

        expect(onPressed, throwsStateError);
        expect(didHideToolbar, isTrue);
      });

      test('does not apply empty remote clipboard text locally', () {
        expect(
          shouldApplyRemoteClipboardTextToLocal(
            remoteText: '',
            lastObservedRemoteText: null,
            lastObservedLocalText: 'alpha',
            lastAppliedRemoteText: null,
            recentLocalClipboardText: null,
            recentLocalClipboardAt: null,
            now: DateTime(2026),
          ),
          isFalse,
        );
      });

      test('does not overwrite a recent local clipboard write', () {
        final now = DateTime(2026);

        expect(
          shouldApplyRemoteClipboardTextToLocal(
            remoteText: 'stale remote',
            lastObservedRemoteText: 'older remote',
            lastObservedLocalText: 'older local',
            lastAppliedRemoteText: null,
            recentLocalClipboardText: 'fresh local',
            recentLocalClipboardAt: now.subtract(const Duration(seconds: 1)),
            now: now,
          ),
          isFalse,
        );
      });

      test(
        'applies changed non-empty remote clipboard after local protection',
        () {
          final now = DateTime(2026);

          expect(
            shouldApplyRemoteClipboardTextToLocal(
              remoteText: 'fresh remote',
              lastObservedRemoteText: 'older remote',
              lastObservedLocalText: 'older local',
              lastAppliedRemoteText: null,
              recentLocalClipboardText: 'local',
              recentLocalClipboardAt: now.subtract(const Duration(seconds: 10)),
              now: now,
            ),
            isTrue,
          );
        },
      );
    });

    group('MonkeyTerminalView system selection geometry', () {
      Future<MonkeyRenderTerminal> pumpSelectableTerminal(
        WidgetTester tester, {
        required Terminal terminal,
        required TerminalController controller,
        required double height,
      }) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 390,
                  height: height,
                  child: MonkeyTerminalView(
                    terminal,
                    controller: controller,
                    hardwareKeyboardOnly: true,
                    useSystemSelection: true,
                  ),
                ),
              ),
            ),
          ),
        );
        await _settle(tester);
        return tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
      }

      Offset cellCenter(
        MonkeyRenderTerminal renderTerminal,
        CellOffset offset,
      ) => renderTerminal.localToGlobal(
        renderTerminal.getOffset(offset) +
            renderTerminal.cellSize.center(Offset.zero),
      );

      String rowLabel(int row) => 'row ${row.toString().padLeft(2, '0')}';

      testWidgets('anchors selection handles at terminal line bottoms', (
        tester,
      ) async {
        final terminal = Terminal(maxLines: 100)..write('alpha');
        final controller = TerminalController();
        final renderTerminal = await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 240,
        );

        renderTerminal.dispatchSelectionEvent(
          SelectWordSelectionEvent(
            globalPosition: cellCenter(renderTerminal, const CellOffset(2, 0)),
          ),
        );
        await tester.pump();

        final lineBottom =
            renderTerminal.getOffset(const CellOffset(0, 0)).dy +
            renderTerminal.cellSize.height;
        expect(
          renderTerminal.value.startSelectionPoint!.localPosition.dy,
          closeTo(lineBottom, 0.001),
        );
        expect(
          renderTerminal.value.endSelectionPoint!.localPosition.dy,
          closeTo(lineBottom, 0.001),
        );
      });

      testWidgets(
        'keeps updating selection when a handle is dragged above the viewport',
        (tester) async {
          final terminal = Terminal(maxLines: 120);
          for (var row = 0; row < 60; row += 1) {
            terminal.write('${rowLabel(row)}\r\n');
          }
          final controller = TerminalController();

          var renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 320,
          );
          renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 160,
          );
          renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 320,
          );

          final topVisibleRow = renderTerminal.getCellOffset(Offset.zero).y;
          expect(topVisibleRow, greaterThan(3));
          final targetRow = topVisibleRow - 3;
          final endRow = topVisibleRow + 2;

          renderTerminal
            ..dispatchSelectionEvent(
              SelectionEdgeUpdateEvent.forStart(
                globalPosition: cellCenter(
                  renderTerminal,
                  CellOffset(0, endRow),
                ),
              ),
            )
            ..dispatchSelectionEvent(
              SelectionEdgeUpdateEvent.forEnd(
                globalPosition: cellCenter(
                  renderTerminal,
                  CellOffset(6, endRow),
                ),
              ),
            );
          await tester.pump();

          renderTerminal.dispatchSelectionEvent(
            SelectionEdgeUpdateEvent.forStart(
              globalPosition: cellCenter(
                renderTerminal,
                CellOffset(0, targetRow),
              ),
            ),
          );
          await tester.pump();

          final selectedText = renderTerminal.getSelectedContent()!.plainText;
          expect(selectedText, contains(rowLabel(targetRow)));
          expect(selectedText, contains(rowLabel(endRow)));
        },
      );

      testWidgets(
        'repaints controller-driven selection after keyboard-sized resize',
        (tester) async {
          final terminal = Terminal(maxLines: 120);
          for (var row = 0; row < 60; row += 1) {
            terminal.write('${rowLabel(row)}\r\n');
          }
          final controller = TerminalController();

          var renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 320,
          );
          renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 160,
          );
          renderTerminal = await pumpSelectableTerminal(
            tester,
            terminal: terminal,
            controller: controller,
            height: 320,
          );

          expect(renderTerminal.debugNeedsPaint, isFalse);

          renderTerminal.dispatchSelectionEvent(
            SelectWordSelectionEvent(
              globalPosition: cellCenter(
                renderTerminal,
                CellOffset(4, renderTerminal.getCellOffset(Offset.zero).y + 1),
              ),
            ),
          );

          expect(renderTerminal.debugNeedsPaint, isTrue);
          await tester.pump();
          expect(renderTerminal.getSelectedContent()?.plainText, isNotNull);
        },
      );

      testWidgets('refreshTerminalDisplay reveals latest output', (
        tester,
      ) async {
        final terminal = Terminal(maxLines: 120);
        for (var row = 0; row < 60; row += 1) {
          terminal.write('${rowLabel(row)}\r\n');
        }
        final controller = TerminalController();

        await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 160,
        );
        final scrollableState = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(MonkeyTerminalView),
            matching: find.byType(Scrollable),
          ),
        );
        final position = scrollableState.position;
        expect(position.maxScrollExtent, greaterThan(0));

        position.jumpTo(0);
        await tester.pump();
        expect(position.pixels, 0);

        tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .refreshTerminalDisplay(revealLatestOutput: true);
        await tester.pump();
        await tester.pump();

        expect(position.pixels, position.maxScrollExtent);
      });

      testWidgets('refreshTerminalDisplay relayouts without revealing output', (
        tester,
      ) async {
        final terminal = Terminal(maxLines: 120);
        for (var row = 0; row < 60; row += 1) {
          terminal.write('${rowLabel(row)}\r\n');
        }
        final controller = TerminalController();

        final renderTerminal = await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 160,
        );
        final scrollableState = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(MonkeyTerminalView),
            matching: find.byType(Scrollable),
          ),
        );
        final position = scrollableState.position..jumpTo(0);
        await tester.pump();
        expect(renderTerminal.debugNeedsLayout, isFalse);

        tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .refreshTerminalDisplay();

        expect(renderTerminal.debugNeedsLayout, isTrue);
        expect(position.pixels, 0);
      });

      testWidgets('handle drag keeps updating after keyboard-sized resize', (
        tester,
      ) async {
        final terminal = Terminal(maxLines: 120);
        for (var row = 0; row < 60; row += 1) {
          terminal.write('${rowLabel(row)}\r\n');
        }
        final controller = TerminalController();

        var renderTerminal = await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 320,
        );
        renderTerminal = await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 160,
        );
        renderTerminal = await pumpSelectableTerminal(
          tester,
          terminal: terminal,
          controller: controller,
          height: 320,
        );

        final topVisibleRow = renderTerminal.getCellOffset(Offset.zero).y;
        final selectedRow = topVisibleRow + 10;
        final targetRow = topVisibleRow + 1;

        await tester.longPressAt(
          cellCenter(renderTerminal, CellOffset(5, selectedRow)),
        );
        await _settle(tester);
        expect(controller.selection, isNotNull);

        final handleFinder = find.byWidgetPredicate(
          (widget) =>
              widget.runtimeType.toString() == '_SelectionHandleOverlay',
        );
        expect(handleFinder, findsWidgets);

        final startSelectionPoint = renderTerminal.value.startSelectionPoint!;
        final startHandlePosition = renderTerminal.localToGlobal(
          startSelectionPoint.localPosition,
        );
        await tester.dragFrom(
          startHandlePosition,
          cellCenter(renderTerminal, CellOffset(0, targetRow)) -
              startHandlePosition,
        );
        await _settle(tester);

        final selectedText = renderTerminal.getSelectedContent()!.plainText;
        expect(selectedText, contains(rowLabel(targetRow)));
        expect(selectedText, contains(rowLabel(selectedRow)));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    });
  }

  group('TerminalScreen mobile IME wiring', () {
    late AppDatabase db;
    late _MockHostRepository hostRepository;
    late _MockSshClient sshClient;
    late _MockShellChannel shellChannel;
    late _MockMonetizationService monetizationService;
    late SshSession session;
    late Host host;
    late Completer<void> shellDoneCompleter;
    late StreamController<Uint8List> shellStdoutController;
    late List<List<int>> shellWrites;
    late WakelockPlusPlatformInterface originalWakelockPlatform;
    late FakeWakelockPlusPlatform wakelockPlatform;

    if (partIndex == 0) {
      test('uses terminal theme brightness for keyboard appearance', () {
        expect(
          resolveTerminalKeyboardAppearance(
            monkey_themes.TerminalThemes.defaultDarkTheme,
          ),
          Brightness.dark,
        );
        expect(
          resolveTerminalKeyboardAppearance(
            monkey_themes.TerminalThemes.githubLightDefault,
          ),
          Brightness.light,
        );
      });
    }

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      hostRepository = _MockHostRepository();
      sshClient = _MockSshClient();
      shellChannel = _MockShellChannel();
      monetizationService = _MockMonetizationService();
      host = _buildHost(id: 1);
      shellDoneCompleter = Completer<void>();
      shellStdoutController = StreamController<Uint8List>.broadcast();
      shellWrites = <List<int>>[];
      originalWakelockPlatform = wakelockPlusPlatformInstance;
      wakelockPlatform = FakeWakelockPlusPlatform();
      wakelockPlusPlatformInstance = wakelockPlatform;

      when(() => monetizationService.currentState)
          .thenReturn(_proMonetizationState);
      when(() => monetizationService.states)
          .thenAnswer((_) => Stream.value(_proMonetizationState));
      when(() => monetizationService.initialize()).thenAnswer((_) async {});
      when(() => monetizationService.canUseFeature(any()))
          .thenAnswer((_) async => true);

      when(() => hostRepository.getById(host.id)).thenAnswer((_) async => host);
      _stubTrueColorLoginShell(sshClient, shellChannel);
      when(() => shellChannel.stdout)
          .thenAnswer((_) => shellStdoutController.stream);
      when(() => shellChannel.stderr)
          .thenAnswer((_) => const Stream<Uint8List>.empty());
      when(() => shellChannel.done)
          .thenAnswer((_) => shellDoneCompleter.future);
      when(() => shellChannel.write(any())).thenAnswer((invocation) {
        final value = invocation.positionalArguments.single;
        if (value is List<int>) {
          shellWrites.add(List<int>.from(value));
        }
      });

      session = SshSession(
        connectionId: 7,
        hostId: host.id,
        client: sshClient,
        config: const SshConnectionConfig(
          hostname: 'terminal.example.com',
          port: 22,
          username: 'root',
        ),
      )..getOrCreateTerminal();
    });

    tearDown(() async {
      wakelockPlusPlatformInstance = originalWakelockPlatform;
      await shellStdoutController.close();
      await db.close();
    });

    TerminalScreenMuxFixture createMuxFixture(
      TmuxService tmuxService,
      MonkeyMuxService monkeyMuxService,
      String sessionName,
    ) => TerminalScreenMuxFixture(
      database: db,
      hostRepository: hostRepository,
      monetizationService: monetizationService,
      monetizationState: _proMonetizationState,
      activeSessions: () => _TestActiveSessionsNotifier(session),
      host: host,
      session: session,
      sessionName: sessionName,
      tmuxService: tmuxService,
      monkeyMuxService: monkeyMuxService,
    );

    Widget buildScreen({
      Widget? child,
      String? initialTmuxSessionName,
      int? initialTmuxWindowIndex,
      String? initialTmuxWindowId,
      bool initialTmuxWindowRequiresVisibleSession = false,
      ActiveSessionsNotifier? activeSessions,
      Future<bool> Function()? loadSharedClipboard,
      MonetizationState monetizationState = _proMonetizationState,
      List<Override> overrides = const [],
      bool appShortcuts = false,
      SystemVerticalBar? verticalBar,
      ThemeData? theme,
    }) => ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hostRepositoryProvider.overrideWithValue(hostRepository),
        monetizationServiceProvider.overrideWithValue(monetizationService),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(monetizationState),
        ),
        sharedClipboardProvider.overrideWith(
          (ref) => loadSharedClipboard?.call() ?? Future.value(false),
        ),
        activeSessionsProvider.overrideWith(
          () => activeSessions ?? _TestActiveSessionsNotifier(session),
        ),
        ...overrides,
      ],
      child:
          child ??
          MaterialApp(
            theme: theme ?? _defaultLightTheme(),
            builder: (context, child) => _withAppScopes(
              child!,
              appShortcuts: appShortcuts,
              verticalBar: verticalBar,
            ),
            home: TerminalScreen(
              hostId: host.id,
              connectionId: session.connectionId,
              initialTmuxSessionName: initialTmuxSessionName,
              initialTmuxWindowIndex: initialTmuxWindowIndex,
              initialTmuxWindowId: initialTmuxWindowId,
              initialTmuxWindowRequiresVisibleSession:
                  initialTmuxWindowRequiresVisibleSession,
            ),
          ),
    );

    void stubTmuxWindows(
      TmuxService tmuxService,
      String sessionName,
      List<TmuxWindow> windows, {
      String? extraFlags,
      Stream<TmuxWindowChangeEvent>? events,
    }) {
      when(() => tmuxService.prefetchInstalledAgentTools(session))
          .thenAnswer((_) async {});
      when(
        () => tmuxService.listWindows(
          session,
          sessionName,
          extraFlags: extraFlags,
        ),
      ).thenAnswer((_) async => windows);
      when(
        () => tmuxService.watchWindowChanges(
          session,
          sessionName,
          extraFlags: extraFlags,
        ),
      ).thenAnswer(
        (_) => events ?? const Stream<TmuxWindowChangeEvent>.empty(),
      );
      when(
        () => tmuxService.refreshTerminalTheme(
          session,
          sessionName,
          any(),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async {});
    }

    Future<void> pumpScreen(
      WidgetTester tester, {
      AcpSessionKey? initialNativeAcpSessionKey,
      String? initialNativeAcpBridgeId,
      String? initialNativeAcpSessionRef,
      String? initialTmuxSessionName,
      int? initialTmuxWindowIndex,
      String? initialTmuxWindowId,
      bool initialTmuxWindowRequiresVisibleSession = false,
      bool resolveConnection = false,
      ThemeMode themeMode = ThemeMode.light,
      ThemeData? theme,
      ActiveSessionsNotifier? activeSessions,
      TmuxService? tmuxService,
      MonkeyMuxService? monkeyMuxService,
      AcpSessionManager? acpSessionManager,
      ShellCompletionService? shellCompletionService,
      AndroidDeviceDebugPlatform? deviceDebugPlatform,
      RemoteAdbCommandRunner? remoteAdbCommandRunner,
      AgentManagementService? agentManagementService,
      RemoteFileService? remoteFileService,
      MonetizationState monetizationState = _proMonetizationState,
      bool sharedClipboard = false,
      bool sharedClipboardLocalRead = false,
      bool openedFromNotification = false,
      bool openedFromLink = false,
      bool appShortcuts = false,
      SystemVerticalBar? verticalBar,
      List<Override> overrides = const [],
      GoRouter? goRouter,
    }) async {
      await tester.pumpWidget(
        buildScreen(
          activeSessions: activeSessions,
          monetizationState: monetizationState,
          loadSharedClipboard: () async => sharedClipboard,
          overrides: [
            ...overrides,
            if (remoteFileService != null)
              remoteFileServiceProvider.overrideWithValue(remoteFileService),
            themeModeNotifierProvider.overrideWith(
              () => _TestThemeModeNotifier(themeMode),
            ),
            sharedClipboardLocalReadProvider.overrideWith(
              (ref) async => sharedClipboardLocalRead,
            ),
            if (tmuxService != null)
              tmuxServiceProvider.overrideWithValue(tmuxService),
            if (monkeyMuxService != null)
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            if (acpSessionManager != null)
              acpSessionManagerProvider.overrideWithValue(acpSessionManager),
            if (shellCompletionService != null)
              shellCompletionServiceProvider.overrideWithValue(
                shellCompletionService,
              ),
            if (agentManagementService != null)
              agentManagementServiceProvider.overrideWithValue(
                agentManagementService,
              ),
            androidDeviceDebugPlatformProvider.overrideWithValue(
              deviceDebugPlatform ?? _FakeAndroidDeviceDebugPlatform(),
            ),
            if (remoteAdbCommandRunner != null)
              remoteAdbCommandRunnerProvider.overrideWithValue(
                remoteAdbCommandRunner,
              ),
          ],
          child: goRouter == null
              ? MaterialApp(
                  theme: theme ?? _defaultLightTheme(),
                  darkTheme: theme ?? _defaultDarkTheme(),
                  themeMode: themeMode,
                  builder: (context, child) => _withAppScopes(
                    child!,
                    appShortcuts: appShortcuts,
                    verticalBar: verticalBar,
                  ),
                  home: TerminalScreen(
                    hostId: host.id,
                    connectionId: resolveConnection
                        ? null
                        : session.connectionId,
                    initialNativeAcpSessionKey: initialNativeAcpSessionKey,
                    initialNativeAcpBridgeId: initialNativeAcpBridgeId,
                    initialNativeAcpSessionRef: initialNativeAcpSessionRef,
                    initialTmuxSessionName: initialTmuxSessionName,
                    initialTmuxWindowIndex: initialTmuxWindowIndex,
                    initialTmuxWindowId: initialTmuxWindowId,
                    initialTmuxWindowRequiresVisibleSession:
                        initialTmuxWindowRequiresVisibleSession,
                    openedFromNotification: openedFromNotification,
                    openedFromLink: openedFromLink,
                  ),
                )
              : MaterialApp.router(
                  theme: theme ?? _defaultLightTheme(),
                  darkTheme: theme ?? _defaultDarkTheme(),
                  themeMode: themeMode,
                  builder: (context, child) => _withAppScopes(
                    child!,
                    appShortcuts: appShortcuts,
                    verticalBar: verticalBar,
                  ),
                  routerConfig: goRouter,
                ),
        ),
      );

      await tester.pump();
      await tester.pump();
    }

    if (partIndex == 0) {
      for (final existingTerminal in [false, true]) {
        for (final phase in [
          'host lookup',
          'clipboard sharing',
          'clipboard read',
          'shell creation',
        ]) {
          testWidgets(
            'startup $phase after disposal with existing terminal $existingTerminal',
            (tester) async {
              final trackedSession = _LifecycleSshSession(session);
              session = trackedSession;
              if (existingTerminal) session.getOrCreateTerminal();
              final pendingHost = Completer<Host?>();
              final pendingClipboard = Completer<bool>();
              final pendingShell = Completer<void>();
              if (phase == 'host lookup') {
                when(() => hostRepository.getById(host.id))
                    .thenAnswer((_) => pendingHost.future);
              }
              if (phase == 'shell creation') {
                trackedSession.pendingOpen = pendingShell.future;
              }
              await tester.pumpWidget(
                buildScreen(
                  loadSharedClipboard: () => phase == 'clipboard sharing'
                      ? pendingClipboard.future
                      : Future.value(false),
                  overrides: [
                    sharedClipboardLocalReadProvider.overrideWith(
                      (ref) => phase == 'clipboard read'
                          ? pendingClipboard.future
                          : Future.value(false),
                    ),
                  ],
                ),
              );
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 100));
              expect(tester.takeException(), isNull);
              expect(find.byType(TerminalScreen), findsOneWidget);
              if (phase == 'shell creation') {
                expect(trackedSession.openCalls, 1);
              }
              await trackedSession.completeAfterDisposal(tester, () {
                pendingHost.complete(host);
                pendingClipboard.complete(false);
                pendingShell.complete();
              });
            },
            variant: TargetPlatformVariant.only(TargetPlatform.android),
          );
        }
      }

      for (final phase in ['startup', 'poll']) {
        for (final stop in ['background', 'disable', 'replace']) {
          testWidgets(
            'clipboard $phase ignores delayed completion after $stop',
            (tester) async {
              final pendingRead = Completer<SSHSession>();
              var reads = 0;
              final writes = <String>[];
              final activeSessions = _TestActiveSessionsNotifier(session);
              SSHSession readResult(String text) {
                final channel = _MockShellChannel();
                when(() => channel.stdout).thenAnswer(
                  (_) => Stream.value(
                    Uint8List.fromList(
                      utf8.encode(base64Encode(utf8.encode(text))),
                    ),
                  ),
                );
                when(() => channel.stderr)
                    .thenAnswer((_) => const Stream<Uint8List>.empty());
                when(() => channel.done).thenAnswer((_) async {});
                return channel;
              }

              when(() => sshClient.execute(any(that: contains('pbpaste'))))
                  .thenAnswer((_) async {
                    reads++;
                    return reads == (phase == 'startup' ? 1 : 2)
                        ? pendingRead.future
                        : readResult('initial');
                  });
              tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                SystemChannels.platform,
                (call) async {
                  if (call.method == 'Clipboard.setData') {
                    writes.add((call.arguments as Map)['text'] as String);
                  }
                  return null;
                },
              );
              addTearDown(
                () => tester.binding.defaultBinaryMessenger
                    .setMockMethodCallHandler(SystemChannels.platform, null),
              );
              await pumpScreen(
                tester,
                activeSessions: activeSessions,
                sharedClipboard: true,
              );
              await _settle(tester);
              if (phase == 'poll') {
                await tester.pump(const Duration(seconds: 1));
                await tester.pump();
              }
              expect(reads, phase == 'startup' ? 1 : 2);
              switch (stop) {
                case 'background':
                  addTearDown(() {
                    for (final state in [
                      AppLifecycleState.hidden,
                      AppLifecycleState.inactive,
                      AppLifecycleState.resumed,
                    ]) {
                      tester.binding.handleAppLifecycleStateChanged(state);
                    }
                  });
                  for (final state in [
                    AppLifecycleState.inactive,
                    AppLifecycleState.hidden,
                    AppLifecycleState.paused,
                  ]) {
                    tester.binding.handleAppLifecycleStateChanged(state);
                  }
                case 'disable':
                  session.clipboardSharingEnabled = false;
                case 'replace':
                  activeSessions.session = SshSession(
                    connectionId: session.connectionId,
                    hostId: host.id,
                    client: sshClient,
                    config: session.config,
                  )..getOrCreateTerminal();
              }
              await tester.pump();
              pendingRead.complete(readResult('stale clipboard'));
              await tester.pump();
              await tester.pump(const Duration(seconds: 2));
              expect(writes, isEmpty);
              expect(reads, phase == 'startup' ? 1 : 2);
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump();
            },
            variant: TargetPlatformVariant.only(TargetPlatform.iOS),
          );
        }
      }

      for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
        for (final sharingEnabled in [false, true]) {
          testWidgets(
            'clipboard sync respects passive read policy on start and resume, '
            'sharing=$sharingEnabled',
            (tester) async {
              var localReads = 0;
              var remoteReads = 0;
              var remoteText = 'initial remote clipboard';
              final clipboardWrites = <String>[];
              tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                SystemChannels.platform,
                (call) async {
                  if (call.method == 'Clipboard.getData') {
                    localReads++;
                    return {'text': 'local clipboard text'};
                  }
                  if (call.method == 'Clipboard.setData') {
                    clipboardWrites.add(
                      (call.arguments as Map<Object?, Object?>)['text']!
                          as String,
                    );
                  }
                  if (call.method == 'Clipboard.hasStrings') {
                    return {'value': true};
                  }
                  return null;
                },
              );
              addTearDown(
                () => tester.binding.defaultBinaryMessenger
                    .setMockMethodCallHandler(SystemChannels.platform, null),
              );
              when(() => sshClient.execute(any())).thenAnswer((
                invocation,
              ) async {
                final command = invocation.positionalArguments.single as String;
                final isRead = command.contains('pbpaste');
                if (isRead) remoteReads++;
                final channel = _MockShellChannel();
                when(() => channel.stdout).thenAnswer(
                  (_) => Stream.value(
                    Uint8List.fromList(
                      utf8.encode(
                        isRead ? base64Encode(utf8.encode(remoteText)) : '',
                      ),
                    ),
                  ),
                );
                when(() => channel.stderr)
                    .thenAnswer((_) => const Stream<Uint8List>.empty());
                when(() => channel.done).thenAnswer((_) async {});
                return channel;
              });

              await pumpScreen(
                tester,
                sharedClipboard: sharingEnabled,
                sharedClipboardLocalRead: true,
              );
              await _settle(tester);
              expect(session.clipboardSharingEnabled, sharingEnabled);
              expect(session.localClipboardReadEnabled, sharingEnabled);
              final shouldReadLocally =
                  sharingEnabled && platform != TargetPlatform.iOS;
              expect(localReads, shouldReadLocally ? greaterThan(0) : 0);
              final readsBeforeResume = remoteReads;

              for (final lifecycle in [
                AppLifecycleState.inactive,
                AppLifecycleState.paused,
                AppLifecycleState.resumed,
              ]) {
                tester.binding.handleAppLifecycleStateChanged(lifecycle);
                await tester.pump();
              }
              await tester.pump(const Duration(seconds: 2));
              await _settle(tester);
              expect(localReads, shouldReadLocally ? greaterThan(0) : 0);
              expect(
                remoteReads,
                sharingEnabled ? greaterThan(readsBeforeResume) : 0,
              );

              if (sharingEnabled) {
                remoteText = 'updated by remote';
                await tester.pump(const Duration(seconds: 1));
                await _settle(tester);
                expect(clipboardWrites, contains(remoteText));
              }
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump();
            },
            variant: TargetPlatformVariant.only(platform),
          );
        }
      }

      testWidgets(
        'stops both clipboard sync timers once the remote reports unsupported',
        (tester) async {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.getData') {
                return {'text': 'local clipboard text'};
              }
              if (call.method == 'Clipboard.hasStrings') {
                return {'value': true};
              }
              return null;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(SystemChannels.platform, null),
          );
          var remoteSupported = true;
          when(() => sshClient.execute(any())).thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            final isRead = command.contains('pbpaste');
            final output = !remoteSupported
                ? RemoteClipboardSyncService.unsupportedMarker
                : isRead
                ? base64Encode(utf8.encode('remote text'))
                : '';
            final channel = _MockShellChannel();
            when(() => channel.stdout).thenAnswer(
              (_) => Stream.value(Uint8List.fromList(utf8.encode(output))),
            );
            when(() => channel.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.done).thenAnswer((_) async {});
            return channel;
          });

          final timers = <_TrackedPeriodicTimer>[];
          await runZoned(
            () => pumpScreen(
              tester,
              sharedClipboard: true,
              sharedClipboardLocalRead: true,
            ),
            zoneSpecification: ZoneSpecification(
              createPeriodicTimer: (self, parent, zone, period, callback) {
                final timer = _TrackedPeriodicTimer(
                  parent.createPeriodicTimer(zone, period, callback),
                  period,
                );
                timers.add(timer);
                return timer;
              },
            ),
          );
          await _settle(tester);
          Iterable<_TrackedPeriodicTimer> activeSyncTimers() => timers.where(
            (timer) =>
                timer.isActive &&
                (timer.period == const Duration(seconds: 1) ||
                    timer.period == const Duration(milliseconds: 750)),
          );
          expect(
            activeSyncTimers(),
            hasLength(2),
            reason: 'remote and local sync timers are armed while supported',
          );

          remoteSupported = false;
          await tester.pump(const Duration(seconds: 1));
          await _settle(tester);
          expect(
            activeSyncTimers(),
            isEmpty,
            reason:
                'an unsupported poll must stop both timers, not just flag it',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'an unrelated rebuild keeps the terminal text style instance',
        (tester) async {
          await pumpScreen(tester);
          await _settle(tester);
          final terminalView = find.byType(MonkeyTerminalView);
          final before = tester
              .widget<MonkeyTerminalView>(terminalView)
              .textStyle;
          tester
              .widget<MonkeyTerminalView>(terminalView)
              .terminal
              .write('hello');
          await tester.pump();
          final renderTerminal = tester.renderObject<MonkeyRenderTerminal>(
            find.descendant(
              of: terminalView,
              matching: find.byElementPredicate(
                (element) =>
                    element is RenderObjectElement &&
                    element.renderObject is MonkeyRenderTerminal,
              ),
            ),
          );
          final cachedRuns = renderTerminal.runParagraphCacheLength;
          expect(cachedRuns, greaterThan(0));

          final screenState = tester.state<State<TerminalScreen>>(
            find.byType(TerminalScreen),
          );
          // ignore: invalid_use_of_protected_member, cascade_invocations
          screenState.setState(() {});
          // Stop before paint: a replaced style clears the cache in
          // updateRenderObject (the view is built during layout), and the next
          // paint would refill it.
          await tester.pump(null, EnginePhase.layout);
          expect(renderTerminal.runParagraphCacheLength, cachedRuns);
          await tester.pump();

          // The render object drops its glyph and style-run caches whenever it is
          // handed a style that is not equal to the current one, so the screen must
          // reuse one instance and equal styles must compare equal.
          final after = tester
              .widget<MonkeyTerminalView>(terminalView)
              .textStyle;
          expect(identical(before, after), isTrue);
          expect(
            TerminalStyle.fromTextStyle(const TextStyle(fontSize: 14)),
            TerminalStyle.fromTextStyle(const TextStyle(fontSize: 14)),
          );
          expect(
            const TerminalStyle(fontSize: 14),
            isNot(const TerminalStyle(fontSize: 15)),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
      );

      testWidgets('explicit iOS paste still reads clipboard text', (
        tester,
      ) async {
        var localReads = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.getData') {
              localReads++;
              return {'text': 'pasted text'};
            }
            if (call.method == 'Clipboard.hasStrings') return {'value': true};
            return null;
          },
        );
        const pasteboard = MethodChannel('pasteboard');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          pasteboard,
          (call) async => call.method == 'files' ? <String>[] : null,
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            pasteboard,
            null,
          );
        });
        await pumpScreen(tester);
        await _settle(tester);
        expect(localReads, 0);
        shellWrites.clear();
        await tester.ensureVisible(findTooltip('Paste'));
        await tester.tap(findTooltip('Paste'));
        await _settle(tester);
        expect(localReads, 1);
        expect(
          utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
          contains('pasted text'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'pastes as a kitty paste event when the program set mode 5522',
        (tester) async {
          String b64(String value) => base64Encode(utf8.encode(value));
          final png = Uint8List.fromList([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 7, //
          ]);
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.getData') {
                return {'text': 'caption'};
              }
              if (call.method == 'Clipboard.hasStrings') return {'value': true};
              return null;
            },
          );
          const pasteboard = MethodChannel('pasteboard');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            pasteboard,
            (call) async => switch (call.method) {
              'files' => <String>[],
              'image' => png,
              _ => null,
            },
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger
              ..setMockMethodCallHandler(SystemChannels.platform, null)
              ..setMockMethodCallHandler(pasteboard, null);
          });
          await pumpScreen(tester);
          await _settle(tester);
          session.terminal!.write('\x1b[?2004;5522h');
          shellWrites.clear();

          await tester.ensureVisible(findTooltip('Paste'));
          await tester.tap(findTooltip('Paste'));
          await _settle(tester);

          // The program gets the clipboard's types, not the text, and the image
          // is not uploaded.
          final event = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(),
          );
          expect(event, startsWith('\x1b]5522;type=read:status=OK:pw='));
          expect(event, contains(b64('image/png text/plain\n')));
          expect(event, isNot(contains('caption')));
          expect(event, isNot(contains('\x1b[200~')));

          // It then reads the image with the event's one-time password.
          final password = RegExp(':pw=([A-Za-z0-9+/=]+)')
              .firstMatch(event)!
              .group(1)!;
          shellWrites.clear();
          session.debugHandlePrivateOsc('5522', [
            'type=read:pw=$password:name=${b64('Paste event')}',
            b64('image/png'),
          ]);
          await _settle(tester);
          expect(
            utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
            contains(';${base64Encode(png)}\x1b\\'),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final whileQueued in [false, true]) {
        testWidgets(
          'pastes normally when the program turns paste events off first, '
          'whileQueued=$whileQueued',
          (tester) async {
            String b64(String value) => base64Encode(utf8.encode(value));
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              (call) async => switch (call.method) {
                'Clipboard.getData' => {'text': 'caption'},
                'Clipboard.hasStrings' => {'value': true},
                _ => null,
              },
            );
            const pasteboard = MethodChannel('pasteboard');
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              pasteboard,
              (call) async => call.method == 'files' ? <String>[] : null,
            );
            addTearDown(() {
              tester.binding.defaultBinaryMessenger
                ..setMockMethodCallHandler(SystemChannels.platform, null)
                ..setMockMethodCallHandler(pasteboard, null);
            });
            await pumpScreen(
              tester,
              sharedClipboard: true,
              sharedClipboardLocalRead: true,
            );
            await _settle(tester);
            final platform = _BlockingKittyClipboardPlatform();
            session
              ..kittyClipboard.platform = platform
              ..terminal!.write('\x1b[?2004;5522h');
            if (whileQueued) {
              // The paste event waits behind the program's own clipboard read.
              platform.blockRead();
              session.debugHandlePrivateOsc('5522', [
                'type=read:id=r',
                b64('text/plain'),
              ]);
            } else {
              platform.blockSnapshot();
            }
            await tester.pump();
            shellWrites.clear();

            await tester.ensureVisible(findTooltip('Paste'));
            await tester.tap(findTooltip('Paste'));
            await tester.pump();
            await tester.pump();
            session.terminal!.write('\x1b[?5522l');
            platform.release();
            await _settle(tester);

            final written = utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(),
            );
            expect(written, isNot(contains(':pw=')));
            expect(written, contains('\x1b[200~caption\x1b[201~'));
            expect(
              find.text('Paste canceled because terminal input changed.'),
              findsNothing,
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }
    }

    Future<void> openTerminalOverflowMenu(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
    }

    String? terminalMenuLabel(Widget? child) =>
        child is Text ? child.data : null;

    Finder terminalMenuItemButton(String label) => find.byWidgetPredicate(
      (widget) =>
          widget is MenuItemButton && terminalMenuLabel(widget.child) == label,
    );

    Finder terminalSubmenuButton(String label) => find.byWidgetPredicate(
      (widget) =>
          widget is SubmenuButton && terminalMenuLabel(widget.child) == label,
    );

    Finder terminalCheckboxMenuButton(String label) => find.byWidgetPredicate(
      (widget) =>
          widget is CheckboxMenuButton &&
          terminalMenuLabel(widget.child) == label,
    );

    Future<void> openTerminalOverflowSubmenu(
      WidgetTester tester,
      String label,
    ) async {
      await openTerminalOverflowMenu(tester);
      await tester.tap(terminalSubmenuButton(label));
      await tester.pump();
    }

    if (partIndex == 0) {
      for (final cancel in [false, true]) {
        testWidgets(
          'snippet sheet substitutes once and tracks usage, cancel=$cancel',
          (tester) async {
            final repository = SnippetRepository(db);
            final id = await repository.insert(
              SnippetsCompanion.insert(
                name: 'Literal variables',
                command: 'echo {{a}} {{b}} {{a}}',
              ),
            );
            await pumpScreen(tester);
            await _settle(tester);
            shellWrites.clear();
            await openTerminalOverflowMenu(tester);
            await tester.tap(terminalMenuItemButton('Snippets'));
            await _settle(tester);
            await tester.tap(find.text('Literal variables'));
            await _settle(tester);
            expect(find.byType(TextFormField), findsNWidgets(2));
            await tester.enterText(find.byType(TextFormField).at(0), '{{b}}');
            await tester.enterText(find.byType(TextFormField).at(1), 'world');
            await tester.tap(
              find.widgetWithText(
                cancel ? TextButton : FilledButton,
                cancel ? 'Cancel' : 'Insert',
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            expect(tester.takeException(), isNull);
            await _settle(tester);
            expect(find.byType(TextFormField), findsNothing);
            if (!cancel && find.text('Insert command').evaluate().isNotEmpty) {
              await tester.tap(find.text('Insert command'));
              await _settle(tester);
            }
            final output = utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(),
            );
            expect(
              output,
              cancel
                  ? isNot(contains('echo'))
                  : contains('echo {{b}} world {{b}}'),
            );
            expect((await repository.getById(id))!.usageCount, cancel ? 0 : 1);
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }
    }

    Future<void> runSnippetFromSheet(
      WidgetTester tester,
      String name, {
      bool expectReview = false,
      bool keyTokensReady = true,
    }) async {
      // Startup records that stored snippets are written for key tokens.
      if (keyTokensReady) {
        await markSnippetKeyTokensEscaped(db);
      }
      await openTerminalOverflowMenu(tester);
      await tester.tap(terminalMenuItemButton('Snippets'));
      await _settle(tester);
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.text('Insert command'),
        expectReview ? findsOneWidget : findsNothing,
      );
      if (expectReview) {
        await tester.tap(find.text('Insert command'));
        await tester.pump();
      }
    }

    // Records when each shell write happened, on the test's fake clock.
    List<({Duration at, String data})> timeShellWrites(WidgetTester tester) {
      final writes = <({Duration at, String data})>[];
      final start = tester.binding.clock.now();
      when(() => shellChannel.write(any())).thenAnswer((invocation) {
        final value = invocation.positionalArguments.single as List<int>;
        shellWrites.add(List<int>.from(value));
        writes.add((
          at: tester.binding.clock.now().difference(start),
          data: utf8.decode(value),
        ));
      });
      return writes;
    }

    String shellOutput() =>
        utf8.decode(shellWrites.expand((chunk) => chunk).toList());

    if (partIndex == 0) {
      for (final kitty in [false, true]) {
        testWidgets(
          'snippet key tokens press keys through the key encoder, kitty=$kitty',
          (tester) async {
            await SnippetRepository(db).insert(
              SnippetsCompanion.insert(
                name: 'Mode toggle',
                command: 'ls{key:enter}{key:shift+tab}{key:ctrl+c}',
              ),
            );
            await pumpScreen(tester);
            await _settle(tester);
            if (kitty) {
              // The kitty disambiguate flag. Claude Code pushes `CSI > 5 u`,
              // whose Ctrl+letter form is a separate encoder issue.
              session.terminal!.write('\x1b[>1u');
            }
            shellWrites.clear();

            await runSnippetFromSheet(tester, 'Mode toggle');
            // The Enter pacer holds Return apart from the text before it.
            await tester.pump(const Duration(milliseconds: 300));
            await _settle(tester);

            expect(
              shellOutput(),
              kitty ? 'ls\r\x1b[9;2u\x1b[99;5u' : 'ls\r\x1b[Z\x03',
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      for (final atPrompt in [false, true]) {
        testWidgets(
          'key snippets are reviewed only at a shell prompt, prompt=$atPrompt',
          (tester) async {
            await SnippetRepository(db).insert(
              SnippetsCompanion.insert(
                name: 'Status',
                command: 'git status{key:enter}',
              ),
            );
            await pumpScreen(tester);
            await _settle(tester);
            if (atPrompt) {
              // Shell integration reports a prompt.
              session.debugHandlePrivateOsc('133', const ['A']);
              await tester.pump();
            }
            shellWrites.clear();

            await runSnippetFromSheet(tester, 'Status', expectReview: atPrompt);
            await tester.pump(const Duration(milliseconds: 300));
            await _settle(tester);

            expect(shellOutput(), 'git status\r');
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets(
        'a key snippet that only presses Enter on an empty prompt is not reviewed',
        (tester) async {
          await SnippetRepository(db).insert(
            SnippetsCompanion.insert(name: 'Enter', command: '{key:enter}'),
          );
          await pumpScreen(tester);
          await _settle(tester);
          session.debugHandlePrivateOsc('133', const ['A']);
          await tester.pump();
          shellWrites.clear();

          await runSnippetFromSheet(tester, 'Enter');
          await tester.pump(const Duration(milliseconds: 300));
          await _settle(tester);

          expect(shellOutput(), '\r');
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      for (final (command, reviewed) in [
        ('rm -rf a && rm -rf b{key:enter}', true),
        ('/clear{key:enter}', false),
      ]) {
        testWidgets(
          'without prompt reporting only suspicious key snippets are reviewed, '
          'reviewed=$reviewed',
          (tester) async {
            await SnippetRepository(
              db,
            ).insert(SnippetsCompanion.insert(name: 'Keys', command: command));
            await pumpScreen(tester);
            await _settle(tester);
            shellWrites.clear();

            await runSnippetFromSheet(tester, 'Keys', expectReview: reviewed);
            await tester.pump(const Duration(milliseconds: 300));
            await _settle(tester);

            expect(shellOutput(), endsWith('\r'));
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets(
        'snippet pauses separate keys on the wire after a held Enter',
        (tester) async {
          await SnippetRepository(db).insert(
            SnippetsCompanion.insert(
              name: 'Quit vim',
              command: 'ls{key:enter}{key:esc}{key:esc}:wq{key:enter}',
            ),
          );
          await pumpScreen(tester);
          await _settle(tester);
          shellWrites.clear();
          final writes = timeShellWrites(tester);

          // `:wq` is typed after a submitted line, so it asks first.
          await runSnippetFromSheet(tester, 'Quit vim', expectReview: true);
          await tester.pump(const Duration(seconds: 2));
          await _settle(tester);

          expect(writes.map((write) => write.data), [
            'ls',
            '\r',
            '\x1b',
            '\x1b',
            ':wq',
            '\r',
          ]);
          Duration gap(int index) => writes[index].at - writes[index - 1].at;
          // Text after Enter waits for the Enter to go out, then a gap.
          expect(gap(2), greaterThanOrEqualTo(kSnippetSubmitSettle));
          // Each bare Escape settles before the next key leaves.
          expect(gap(3), greaterThanOrEqualTo(kSnippetEscapeSettle));
          expect(gap(4), greaterThanOrEqualTo(kSnippetEscapeSettle));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('typing in the terminal stops a running snippet sequence', (
        tester,
      ) async {
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Slow keys',
            command: '{key:ctrl+c}{delay:5000}{key:shift+tab}',
          ),
        );
        await pumpScreen(tester);
        await _settle(tester);
        shellWrites.clear();

        await runSnippetFromSheet(tester, 'Slow keys');
        await tester.pump(const Duration(milliseconds: 100));
        expect(shellOutput(), '\x03');

        tester
            .widget<KeyboardToolbar>(find.byType(KeyboardToolbar))
            .onKeyPressed!();
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();

        expect(shellOutput(), isNot(contains('\x1b[Z')));
        expect(
          find.text('Snippet stopped: other input went to the terminal.'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'until stored snippets are upgraded, key tokens paste as text',
        (tester) async {
          await SnippetRepository(db).insert(
            SnippetsCompanion.insert(name: 'Old', command: 'ls{key:enter}'),
          );
          await pumpScreen(tester);
          await _settle(tester);
          shellWrites.clear();

          await runSnippetFromSheet(tester, 'Old', keyTokensReady: false);
          await tester.pump(const Duration(milliseconds: 300));
          await _settle(tester);

          expect(shellOutput(), 'ls{key:enter}');
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('a snippet key sequence stops when the connection drops', (
        tester,
      ) async {
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Slow keys',
            command: '{key:ctrl+c}{delay:5000}{key:shift+tab}',
          ),
        );
        final activeSessions = _TestActiveSessionsNotifier(session);
        await pumpScreen(tester, activeSessions: activeSessions);
        await _settle(tester);
        shellWrites.clear();

        await runSnippetFromSheet(tester, 'Slow keys');
        await tester.pump(const Duration(milliseconds: 100));
        expect(shellOutput(), '\x03');

        await activeSessions.disconnect(session.connectionId);
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();

        expect(shellOutput(), '\x03');
        expect(
          find.text('Snippet stopped: the connection or window changed.'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('a snippet with an unknown key token sends nothing', (
        tester,
      ) async {
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(name: 'Typo', command: 'ls{key:entr}'),
        );
        await pumpScreen(tester);
        await _settle(tester);
        shellWrites.clear();

        await runSnippetFromSheet(tester, 'Typo');
        await tester.pump(const Duration(milliseconds: 300));

        expect(shellOutput(), isEmpty);
        expect(find.text('Unknown key: {key:entr}'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      void enablePlainTuiSignals() {
        session.terminal!.write('\x1b[?1004h');
      }

      testWidgets('shows and clears OSC 9;4 progress under the app bar', (
        tester,
      ) async {
        await pumpScreen(tester);

        session.terminal!.write('\x1b]9;4;1;50\x07');
        await tester.pump(const Duration(milliseconds: 100));

        final progressFinder = find.byKey(
          const ValueKey<String>('terminal-osc-progress'),
        );
        expect(progressFinder, findsOneWidget);
        expect(
          tester.widget<LinearProgressIndicator>(progressFinder).value,
          0.5,
        );

        session.terminal!.write('\x1b]9;4;2;75\x07');
        await tester.pump(const Duration(milliseconds: 100));

        final errorProgress = tester.widget<LinearProgressIndicator>(
          progressFinder,
        );
        expect(errorProgress.value, 0.75);
        expect(
          errorProgress.color,
          Theme.of(tester.element(progressFinder)).colorScheme.error,
        );
        final errorSemantics = tester.getSemantics(progressFinder);
        expect(errorSemantics.value, '75');
        expect(errorSemantics.role, SemanticsRole.progressBar);

        session.terminal!.write('\x1b]9;4;0\x07');
        await tester.pump(const Duration(milliseconds: 100));
        expect(progressFinder, findsNothing);

        session.terminal!.write('\x1b]9;4;4\x07');
        await tester.pump(const Duration(milliseconds: 100));

        final pausedProgress = tester.widget<LinearProgressIndicator>(
          progressFinder,
        );
        expect(pausedProgress.value, isNull);
        expect(
          pausedProgress.color,
          Theme.of(tester.element(progressFinder)).colorScheme.tertiary,
        );
        final pausedSemantics = tester.getSemantics(progressFinder);
        expect(
          pausedSemantics.label,
          'Terminal task progress, paused or warning',
        );
        expect(pausedSemantics.value, isEmpty);
        expect(pausedSemantics.role, SemanticsRole.loadingSpinner);

        session.terminal!.write('\x1b]9;4;3\x07');
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          tester.widget<LinearProgressIndicator>(progressFinder).value,
          isNull,
        );
        final indeterminateSemantics = tester.getSemantics(progressFinder);
        expect(
          indeterminateSemantics.label,
          'Terminal task progress, indeterminate',
        );
        expect(indeterminateSemantics.value, isEmpty);
        expect(indeterminateSemantics.role, SemanticsRole.loadingSpinner);

        session.terminal!.write('\x1b]9;4;0\x07');
        await tester.pump(const Duration(milliseconds: 100));
        expect(progressFinder, findsNothing);
      });

      testWidgets(
        'keeps percentage-null progress semantic values empty with reduced motion',
        (tester) async {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
          await pumpScreen(tester);

          session.terminal!.write('\x1b]9;4;3\x07');
          await tester.pump(const Duration(milliseconds: 100));

          final progressFinder = find.byKey(
            const ValueKey<String>('terminal-osc-progress'),
          );
          expect(
            tester.widget<LinearProgressIndicator>(progressFinder).value,
            0.5,
          );
          final semantics = tester.getSemantics(progressFinder);
          expect(semantics.label, 'Terminal task progress, indeterminate');
          expect(semantics.value, isEmpty);
          expect(semantics.role, SemanticsRole.loadingSpinner);
        },
      );

      testWidgets('opens a Copilot-style underlined URL when tapped', (
        tester,
      ) async {
        const url = 'https://github.com/depollsoft/MonkeySSH/pull/590';
        const urlLauncherChannel = MethodChannel(
          'plugins.flutter.io/url_launcher',
        );
        final launchedUrls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          urlLauncherChannel,
          (call) async {
            if (call.method == 'launch') {
              final arguments = call.arguments! as Map<Object?, Object?>;
              launchedUrls.add(arguments['url']! as String);
              return true;
            }
            return false;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            null,
          ),
        );

        await pumpScreen(tester);
        // How Copilot CLI renders links: plain text with an SGR underline and
        // no OSC 8 hyperlink. A tap must still launch the visible URL.
        final term = session.terminal!..write('See \x1b[4m$url\x1b[24m ok\r\n');
        await _settle(tester);

        final buffer = term.buffer;
        var urlRow = -1;
        var urlCol = -1;
        for (var r = 0; r < buffer.height; r++) {
          final idx = buffer.lines[r].getText().indexOf('https://');
          if (idx >= 0) {
            urlRow = r;
            urlCol = idx + (url.length ~/ 2);
            break;
          }
        }
        expect(urlRow, isNonNegative);

        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        await tester.tapAt(
          render.localToGlobal(
            render.getOffset(CellOffset(urlCol, urlRow)) +
                render.cellSize.center(Offset.zero),
          ),
        );
        await _settle(tester);

        expect(launchedUrls, [url]);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final disposeBeforeSave in [false, true]) {
        testWidgets(
          'save theme snackbar with disposed terminal $disposeBeforeSave',
          (tester) async {
            final visible = ValueNotifier(true);
            addTearDown(visible.dispose);
            when(() => hostRepository.updateFields(any(), any()))
                .thenAnswer((_) async => true);
            await tester.pumpWidget(
              buildScreen(
                child: MaterialApp(
                  home: ValueListenableBuilder<bool>(
                    valueListenable: visible,
                    builder: (_, show, _) => show
                        ? TerminalScreen(
                            hostId: host.id,
                            connectionId: session.connectionId,
                          )
                        : const Scaffold(body: Text('Terminal closed')),
                  ),
                ),
              ),
            );
            await _settle(tester);
            await openTerminalOverflowSubmenu(tester, 'Options');
            await tester.tap(terminalMenuItemButton('Change theme'));
            await _settle(tester);
            tester
                .widget<TerminalThemePicker>(find.byType(TerminalThemePicker))
                .onThemeSelected(monkey_themes.TerminalThemes.defaultDarkTheme);
            await _settle(tester);
            expect(find.text('Save to Host'), findsOneWidget);

            if (disposeBeforeSave) {
              visible.value = false;
              await _settle(tester);
              expect(find.byType(TerminalScreen), findsNothing);
            }
            expect(find.text('Save to Host'), findsOneWidget);
            await tester.tap(find.text('Save to Host'));
            await _settle(tester);
            expect(tester.takeException(), isNull);
            if (disposeBeforeSave) {
              verifyNever(() => hostRepository.updateFields(any(), any()));
            } else {
              final update =
                  verify(
                        () =>
                            hostRepository.updateFields(host.id, captureAny()),
                      ).captured.single
                      as HostsCompanion;
              expect(
                update.terminalThemeLightId.value,
                monkey_themes.TerminalThemes.defaultDarkTheme.id,
              );
              expect(find.text('Theme saved to ${host.label}'), findsOneWidget);
            }
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }

      testWidgets('theme picker previews drive the app theme until cancelled', (
        tester,
      ) async {
        session.terminalThemeLightId =
            monkey_themes.TerminalThemes.githubLightDefault.id;
        await pumpScreen(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );
        await openTerminalOverflowSubmenu(tester, 'Options');
        await tester.tap(terminalMenuItemButton('Change theme'));
        await _settle(tester);
        const previewTheme = monkey_themes.TerminalThemes.dracula;
        tester
            .widget<TerminalThemePicker>(find.byType(TerminalThemePicker))
            .onThemePreviewed!(previewTheme);
        await _settle(tester);

        final preview = container.read(terminalAppThemeOverrideProvider);
        expect(preview?.previewTheme, previewTheme);
        expect(
          preview?.lightThemeId,
          monkey_themes.TerminalThemes.githubLightDefault.id,
        );

        await tester.tap(find.text('Cancel'));
        await _settle(tester);

        final restored = container.read(terminalAppThemeOverrideProvider);
        expect(restored?.previewTheme, isNull);
        expect(
          restored?.lightThemeId,
          monkey_themes.TerminalThemes.githubLightDefault.id,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('a chosen theme replaces its preview in the app theme', (
        tester,
      ) async {
        await pumpScreen(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );
        await openTerminalOverflowSubmenu(tester, 'Options');
        await tester.tap(terminalMenuItemButton('Change theme'));
        await _settle(tester);
        const chosenTheme = monkey_themes.TerminalThemes.dracula;
        final picker = tester.widget<TerminalThemePicker>(
          find.byType(TerminalThemePicker),
        );
        picker.onThemePreviewed!(chosenTheme);
        await _settle(tester);
        picker.onThemeSelected(chosenTheme);
        await _settle(tester);

        final chosen = container.read(terminalAppThemeOverrideProvider);
        expect(chosen?.previewTheme, isNull);
        expect(chosen?.lightThemeId, chosenTheme.id);
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets(
        'terminal link snapshots follow resizes without terminal output',
        (tester) async {
          await pumpScreen(tester);
          final terminal = session.terminal!;
          const url = 'https://example.com/docs';
          terminal
            ..resize(20, 24)
            ..write('\x1b[2J\x1b[H$url');
          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(view.resolveLinkTap!(const CellOffset(3, 0)), url);

          // resize() reflows the buffer without notifying content listeners.
          // Column 22 was outside the cached 20-column snapshot.
          terminal.resize(40, 24);
          expect(view.resolveLinkTap!(const CellOffset(22, 0)), url);

          terminal.resize(12, 24);
          expect(view.resolveLinkTap!(const CellOffset(3, 1)), url);
          await tester.pumpWidget(const SizedBox.shrink());
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('resolves a URL char-wrapped flush against TUI box borders', (
        tester,
      ) async {
        await pumpScreen(tester);
        // Copilot CLI on a narrow screen char-wraps a URL flush against its box
        // borders across two absolutely positioned (non-wrapped) rendered
        // lines. Tapping either fragment must resolve the whole URL, and the
        // U+2502 borders must not leak into it.
        session.terminal!
          ..write('\x1b[2J')
          ..write('\x1b[14;1H\u2502https://github.com/depollsoft/Mon\u2502')
          ..write('\x1b[15;1H\u2502keySSH/pull/592 ok\u2502');
        await _settle(tester);

        final view = tester.widget<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        const expected = 'https://github.com/depollsoft/MonkeySSH/pull/592';
        // Tap the first fragment (row 13, after the leading border).
        final firstHalf = view.resolveLinkTap!(const CellOffset(3, 13));
        // Tap the second fragment (row 14, after the leading border).
        final secondHalf = view.resolveLinkTap!(const CellOffset(3, 14));

        expect(firstHalf, expected);
        expect(secondHalf, expected);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('tapping an OSC 8 hyperlink opens locally without forwarding a mouse '
          'click to the host', (tester) async {
        const url = 'https://github.com/depollsoft/MonkeySSH/issues/1';
        const urlLauncherChannel = MethodChannel(
          'plugins.flutter.io/url_launcher',
        );
        final launchedUrls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          urlLauncherChannel,
          (call) async {
            if (call.method == 'launch') {
              launchedUrls.add((call.arguments! as Map)['url']! as String);
              return true;
            }
            return false;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            null,
          ),
        );

        await pumpScreen(tester);
        // Copilot CLI emits an OSC 8 hyperlink, closes it at the end of the
        // label, and immediately erases the rest of that rendered TUI row. It
        // also enables SGR mouse tracking. Tapping the label must still open the
        // URL locally rather than forwarding an inert click to the host.
        session.terminal!
          ..write('\x1b[?1003h\x1b[?1006h')
          ..write(
            [
              '\x1b[4;2H',
              '\x1b[4m',
              '\x1b]8;id=md-link;$url\x07',
              'Issue #1',
              '\x1b[0m',
              '\x1b]8;;\x07',
              '\x1b[K',
            ].join(),
          );
        await _settle(tester);

        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        Offset cellCenter(CellOffset offset) => render.localToGlobal(
          render.getOffset(offset) + render.cellSize.center(Offset.zero),
        );

        // Control: tapping an empty cell forwards an SGR mouse report, proving
        // mouse tracking is genuinely active.
        shellWrites.clear();
        await tester.tapAt(cellCenter(const CellOffset(40, 5)));
        await _settle(tester);
        final emptyForward = shellWrites.map(String.fromCharCodes).join();
        expect(emptyForward, contains('\x1b[<'));

        // Tapping the hyperlink label opens locally and forwards nothing.
        shellWrites.clear();
        await tester.tapAt(cellCenter(const CellOffset(3, 3)));
        await _settle(tester);

        expect(launchedUrls, [url]);
        final linkForward = shellWrites.map(String.fromCharCodes).join();
        expect(linkForward, isNot(contains('\x1b[<')));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('a finger resting on a link past the tap-down delay opens it '
          'once', (tester) async {
        const url = 'https://github.com/depollsoft/MonkeySSH/issues/1';
        const urlLauncherChannel = MethodChannel(
          'plugins.flutter.io/url_launcher',
        );
        final launchedUrls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          urlLauncherChannel,
          (call) async {
            if (call.method == 'launch') {
              launchedUrls.add((call.arguments! as Map)['url']! as String);
              return true;
            }
            return false;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            null,
          ),
        );

        await pumpScreen(tester);
        session.terminal!.write(
          '\x1b[?1049h\x1b[?1003h\x1b[?1006h'
          '\x1b[4;2H\x1b]8;id=md-link;$url\x07Issue #1\x1b]8;;\x07\x1b[K',
        );
        await _settle(tester);

        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        final link = render.localToGlobal(
          render.getOffset(const CellOffset(3, 3)) +
              render.cellSize.center(Offset.zero),
        );

        // The selection recognizer wins the arena on touch platforms, but the
        // terminal's tap recognizer still reports its tap down after
        // kPressTimeout. That must not drop the pending link tap.
        shellWrites.clear();
        for (final hold in const [
          Duration(milliseconds: 150),
          Duration(milliseconds: 300),
        ]) {
          launchedUrls.clear();
          final gesture = await tester.startGesture(link);
          await tester.pump(hold);
          await gesture.up();
          await _settle(tester);
          expect(launchedUrls, [url], reason: 'held for $hold');
          await tester.pump(const Duration(milliseconds: 400));
        }
        expect(
          shellWrites.map(String.fromCharCodes).join(),
          isNot(contains('\x1b[<')),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'offers reconnect when the active session disappears unexpectedly',
        (tester) async {
          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDoneCompleter = Completer<void>();
          final reconnectStdoutController =
              StreamController<Uint8List>.broadcast();
          final reconnectCompleter = Completer<void>();
          addTearDown(reconnectStdoutController.close);

          _stubTrueColorLoginShell(reconnectClient, reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdoutController.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDoneCompleter.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});

          final reconnectSession = SshSession(
            connectionId: 8,
            hostId: host.id,
            client: reconnectClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
            connectCompleter: reconnectCompleter,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          await pumpScreen(tester, activeSessions: activeSessions);
          verify(
            () => sshClient.execute(
              _trueColorLoginShellCommand(session.config),
              pty: any(named: 'pty'),
            ),
          ).called(1);

          await activeSessions.disconnect(session.connectionId);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.text('Disconnected'), findsOneWidget);
          expect(find.text('Reconnect'), findsOneWidget);
          expect(activeSessions.connectForceNewValues, isEmpty);

          await tester.tap(find.text('Reconnect'));
          await tester.pump();

          expect(find.text('Connecting to Terminal test host'), findsOneWidget);
          expect(find.text('Preparing connection…'), findsWidgets);

          reconnectCompleter.complete();
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(activeSessions.connectForceNewValues, <bool>[true]);
          verify(
            () => reconnectClient.execute(
              _trueColorLoginShellCommand(reconnectSession.config),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          expect(activeSessions.disconnectedConnectionIds, <int>[
            session.connectionId,
          ]);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('offers reconnect when the session lookup is stale', (
        tester,
      ) async {
        final reconnectClient = _MockSshClient();
        final reconnectShell = _MockShellChannel();
        final reconnectDoneCompleter = Completer<void>();
        final reconnectStdoutController =
            StreamController<Uint8List>.broadcast();
        final reconnectCompleter = Completer<void>();
        addTearDown(reconnectStdoutController.close);

        _stubTrueColorLoginShell(reconnectClient, reconnectShell);
        when(() => reconnectShell.stdout)
            .thenAnswer((_) => reconnectStdoutController.stream);
        when(() => reconnectShell.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => reconnectShell.done)
            .thenAnswer((_) => reconnectDoneCompleter.future);
        when(() => reconnectShell.write(any())).thenAnswer((_) {});

        final reconnectSession = SshSession(
          connectionId: 8,
          hostId: host.id,
          client: reconnectClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        final activeSessions = _TestActiveSessionsNotifier(
          session,
          reconnectSession: reconnectSession,
          connectCompleter: reconnectCompleter,
        )..disconnectedConnectionIds.add(reconnectSession.connectionId);

        await pumpScreen(tester, activeSessions: activeSessions);
        verify(
          () => sshClient.execute(
            _trueColorLoginShellCommand(session.config),
            pty: any(named: 'pty'),
          ),
        ).called(1);

        activeSessions.dropSessionButKeepConnectedState(session.connectionId);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Disconnected'), findsOneWidget);
        expect(find.text('Reconnect'), findsOneWidget);
        expect(activeSessions.connectForceNewValues, isEmpty);

        await tester.tap(find.text('Reconnect'));
        await tester.pump();

        expect(find.text('Connecting to Terminal test host'), findsOneWidget);
        expect(find.text('Preparing connection…'), findsWidgets);

        reconnectCompleter.complete();
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(activeSessions.connectForceNewValues, <bool>[true]);
        verify(
          () => reconnectClient.execute(
            _trueColorLoginShellCommand(reconnectSession.config),
            pty: any(named: 'pty'),
          ),
        ).called(1);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('holds wake lock while an opted-in terminal is active', (
        tester,
      ) async {
        await SettingsService(db)
            .setBool(SettingKeys.terminalWakeLock, value: true);

        await pumpScreen(tester);
        await tester.pump();

        expect(wakelockPlatform.toggleCalls, contains(true));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        expect(wakelockPlatform.toggleCalls.last, false);
      });

      testWidgets(
        'stale terminal screens do not clear current input callbacks',
        (tester) async {
          final visibleScreens = ValueNotifier(<String>['first']);
          addTearDown(visibleScreens.dispose);

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                themeModeNotifierProvider.overrideWith(
                  () => _TestThemeModeNotifier(ThemeMode.light),
                ),
              ],
              child: MaterialApp(
                home: ValueListenableBuilder<List<String>>(
                  valueListenable: visibleScreens,
                  builder: (context, screenKeys, _) => Stack(
                    children: [
                      for (final screenKey in screenKeys)
                        TerminalScreen(
                          key: ValueKey(screenKey),
                          hostId: host.id,
                          connectionId: session.connectionId,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();

          final firstOutputHandler = session.terminal!.onOutput;
          expect(firstOutputHandler, isNotNull);

          visibleScreens.value = <String>['first', 'second'];
          await tester.pump();
          await tester.pump();

          final currentOutputHandler = session.terminal!.onOutput;
          expect(currentOutputHandler, isNotNull);
          expect(currentOutputHandler, isNot(same(firstOutputHandler)));

          visibleScreens.value = <String>['second'];
          await tester.pump();
          await tester.pump();

          expect(session.terminal!.onOutput, same(currentOutputHandler));

          shellWrites.clear();
          session.terminal!.onOutput?.call('x');

          expect(
            utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
            'x',
          );
        },
      );

      testWidgets('remote OSC palette changes repaint and reset the terminal', (
        tester,
      ) async {
        await pumpScreen(tester);
        final initialTheme = tester
            .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
            .theme;

        session.debugHandlePrivateOsc('11', const ['#102030']);
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .theme
              .background,
          const Color(0xFF102030),
        );

        session.debugHandlePrivateOsc('111', const []);
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .theme
              .background,
          initialTheme.background,
        );
      });

      testWidgets(
        'previous command advances past a mark clamped at the bottom',
        (tester) async {
          final terminal = session.terminal!;
          for (var row = 0; row < 70; row += 1) {
            terminal.write('command output $row\r\n');
            if (row == 10 || row == 35 || row == 65) {
              session.debugHandlePrivateOsc('133', const ['C']);
            }
          }

          await pumpScreen(tester);
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          final scrollController = terminalView.scrollController!;
          scrollController.jumpTo(scrollController.position.maxScrollExtent);
          await tester.pump();

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Previous command (3)'));
          await _settle(tester);
          final firstOffset = scrollController.offset;

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Previous command (3)'));
          await _settle(tester);
          final secondOffset = scrollController.offset;

          expect(firstOffset, scrollController.position.maxScrollExtent);
          expect(secondOffset, lessThan(firstOffset));
        },
      );

      testWidgets(
        'find takes focus from the terminal so the query never reaches the shell',
        (tester) async {
          session.terminal!.write('needle near the top\r\n');
          await pumpScreen(tester);
          await _settle(tester);
          final terminalFocus =
              tester
                    .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                    .focusNode!
                ..requestFocus();
          await tester.pump();
          expect(terminalFocus.hasFocus, isTrue);
          shellWrites.clear();

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Find'));
          await _settle(tester);

          final field = find.byKey(
            const ValueKey<String>('terminal-search-field'),
          );
          expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
          // Typed through the platform text input, as a keyboard would.
          tester.testTextInput.enterText('needle');
          await tester.pump();
          expect(tester.widget<TextField>(field).controller!.text, 'needle');
          expect(
            utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
            isNot(contains('needle')),
          );

          // Choosing Find again while the bar is open focuses the field again.
          terminalFocus.requestFocus();
          await tester.pump();
          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Find'));
          await _settle(tester);
          expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);

          await tester.tap(findTooltip('Close find'));
          await _settle(tester);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'with the find field focused the toolbar keys act on the search, not '
        'the shell',
        (tester) async {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.getData') {
                return {'text': 'nee\ndle'};
              }
              if (call.method == 'Clipboard.hasStrings') return {'value': true};
              return null;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(SystemChannels.platform, null),
          );
          final terminal = session.terminal!;
          for (var row = 0; row < 80; row += 1) {
            terminal.write(row == 5 ? 'cat a/needle\r\n' : 'output $row\r\n');
          }
          await pumpScreen(tester);
          await _settle(tester);
          final scrollController = tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .scrollController!;
          String shellText() =>
              utf8.decode(shellWrites.expand((chunk) => chunk).toList());
          Future<void> tapKey(String tooltip) async {
            await tester.ensureVisible(findTooltip(tooltip));
            await tester.tap(findTooltip(tooltip));
            await tester.pump();
          }

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Find'));
          await _settle(tester);
          final field = find.byKey(
            const ValueKey<String>('terminal-search-field'),
          );
          TextField textField() => tester.widget<TextField>(field);
          shellWrites.clear();

          tester.testTextInput.enterText('a');
          await tester.pump();
          await tapKey('Slash');
          expect(textField().controller!.text, 'a/');
          expect(textField().focusNode!.hasFocus, isTrue);

          // Paste goes into the field, without the line break.
          await tapKey('Paste');
          await _settle(tester);
          expect(textField().controller!.text, 'a/needle');
          await tester.pump(const Duration(milliseconds: 200));
          await tester.pump(const Duration(milliseconds: 1));
          await _settle(tester);
          expect(find.text('1/1'), findsOneWidget);
          final revealed = scrollController.offset;
          expect(revealed, lessThan(scrollController.position.maxScrollExtent));

          // Enter and the arrows step through the matches and move the caret;
          // none of them reaches the shell or scrolls the terminal back down.
          for (final key in ['Enter', 'Up', 'Down', 'Left', 'Right']) {
            await tapKey(key);
          }
          await _settle(tester);
          expect(scrollController.offset, revealed);
          expect(textField().focusNode!.hasFocus, isTrue);
          expect(textField().controller!.text, 'a/needle');
          expect(shellText(), isEmpty);

          // With the terminal focused, the toolbar types into the shell again.
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .focusNode!
              .requestFocus();
          // The focus change lands after one frame, the toolbar switches in
          // the next.
          await tester.pump();
          await tester.pump();
          await tapKey('Pipe');
          await _settle(tester);
          expect(shellText(), '|');
          expect(textField().controller!.text, 'a/needle');

          // From the field, Escape closes Find.
          textField().focusNode!.requestFocus();
          await tester.pump();
          await tester.pump();
          shellWrites.clear();
          await tapKey('Escape');
          await _settle(tester);
          expect(
            find.byKey(const ValueKey<String>('terminal-search-bar')),
            findsNothing,
          );
          expect(shellText(), isEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('find searches the scrollback and closes cleanly', (
        tester,
      ) async {
        final terminal = session.terminal!;
        for (var row = 0; row < 80; row += 1) {
          terminal.write(
            row == 5 ? 'needle near the top\r\n' : 'output $row\r\n',
          );
        }

        await pumpScreen(tester);
        MonkeyTerminalView terminalView() =>
            tester.widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView));
        final scrollController = terminalView().scrollController!;
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
        final bottom = scrollController.offset;

        await openTerminalOverflowMenu(tester);
        expect(terminalMenuItemButton('Export scrollback'), findsOneWidget);
        await tester.tap(terminalMenuItemButton('Find'));
        await _settle(tester);
        expect(terminalView().searchHits, isNotNull);

        await tester.enterText(
          find.byKey(const ValueKey<String>('terminal-search-field')),
          'NEEDLE',
        );
        // Past the typing debounce, then let the slices and result run.
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 1));
        await _settle(tester);

        expect(find.text('1/1'), findsOneWidget);
        expect(scrollController.offset, lessThan(bottom));

        await tester.tap(findTooltip('Close find'));
        await _settle(tester);
        expect(
          find.byKey(const ValueKey<String>('terminal-search-bar')),
          findsNothing,
        );
        expect(terminalView().searchHits, isNull);
      });

      testWidgets('find results follow a local terminal resize', (
        tester,
      ) async {
        tester.view
          ..physicalSize = const Size(2400, 1800)
          ..devicePixelRatio = 3;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        // A long line whose needle sits at its end, so a narrower viewport
        // wraps the needle onto a new row.
        final terminal = session.terminal!..write('${'x' * 50}needle\r\n');

        await pumpScreen(tester);
        MonkeyTerminalView terminalView() =>
            tester.widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView));
        final wideColumns = terminal.viewWidth;
        expect(wideColumns, greaterThan(56));

        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Find'));
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey<String>('terminal-search-field')),
          'needle',
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 1));
        await _settle(tester);
        expect(find.text('1/1'), findsOneWidget);

        List<int> rowsWithHits() {
          final hits = terminalView().searchHits!;
          final rows = terminal.buffer.lines;
          return [
            for (var row = 0; row < rows.length; row++)
              if (hits.hitsForRow(rows[row]).isNotEmpty) row,
          ];
        }

        expect(rowsWithHits(), [0]);

        // Narrow the window: the terminal reflows the line over two rows.
        tester.view.physicalSize = const Size(1200, 1800);
        await tester.pump();
        await _settle(tester);
        expect(terminal.viewWidth, lessThan(wideColumns));
        expect(terminal.viewWidth, lessThan(56));

        // Past the refresh delay, then let the slices and result run.
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(milliseconds: 1));
        await _settle(tester);

        expect(find.text('1/1'), findsOneWidget);
        expect(rowsWithHits(), isNotEmpty);
        expect(rowsWithHits(), isNot([0]));
      });

      for (final (updateAgents, adapters) in [
        (false, false),
        (true, false),
        (true, true),
      ]) {
        testWidgets(
          'agent update dots route to manager and survive resume, updated=$updateAgents, adapters=$adapters',
          (tester) async {
            tester.view.physicalSize = const Size(390, 844);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            session = SshSession(
              connectionId: session.connectionId,
              hostId: session.hostId,
              client: sshClient,
              config: session.config,
            );
            final management = _MockAgentManagementService();
            final tmuxService = _MockTmuxService();
            when(() => tmuxService.invalidateInstalledAgentTools(any()))
                .thenReturn(null);
            when(() => tmuxService.prefetchInstalledAgentTools(any()))
                .thenAnswer((_) async {});
            var runtimes = [
              for (final definition
                  in (adapters
                          ? agentStandaloneAcpRuntimeDefinitions
                          : agentCliRuntimeDefinitions)
                      .take(2))
                AgentRuntimeInfo(
                  definition: definition,
                  status: AgentRuntimeStatus.updateAvailable,
                  installedVersion: '1.0.0',
                  latestVersion: '1.1.0',
                  managedByPackageManager: true,
                ),
            ];
            when(() => management.checkForUpdates(session))
                .thenAnswer((_) async => runtimes);
            when(
              () => management.refreshAll(
                session,
                onDiscovered: any(named: 'onDiscovered'),
              ),
            ).thenAnswer((_) async => runtimes);
            for (final runtime in runtimes) {
              when(
                () => management.installOrUpdate(
                  session,
                  runtime.definition,
                  update: true,
                  current: runtime,
                  onOutput: any(named: 'onOutput'),
                ),
              ).thenAnswer((_) async {
                runtimes = [
                  for (final item in runtimes)
                    if (item.definition.id == runtime.definition.id)
                      AgentRuntimeInfo(
                        definition: item.definition,
                        status: AgentRuntimeStatus.installed,
                        installedVersion: '1.1.0',
                        managedByPackageManager: true,
                      )
                    else
                      item,
                ];
                return const AgentRuntimeActionResult(
                  succeeded: true,
                  output: '',
                );
              });
            }
            const dotKey = ValueKey('terminal-agent-updates-dot');
            bool dotVisible() =>
                tester.widget<Badge>(find.byKey(dotKey)).isLabelVisible;
            await pumpScreen(
              tester,
              agentManagementService: management,
              tmuxService: tmuxService,
            );
            expect(dotVisible(), isFalse);
            await tester.pump(const Duration(seconds: 10));
            await _settle(tester);
            expect(dotVisible(), isTrue);
            final container = ProviderScope.containerOf(
              tester.element(find.byType(TerminalScreen)),
            );
            unawaited(
              container
                  .read(agentUpdateNotificationsNotifierProvider.notifier)
                  .setEnabled(enabled: false),
            );
            await _settle(tester);
            expect(dotVisible(), isFalse);
            unawaited(
              container
                  .read(agentUpdateNotificationsNotifierProvider.notifier)
                  .setEnabled(enabled: true),
            );
            await _settle(tester);
            expect(dotVisible(), isTrue);
            expect(find.byType(MaterialBanner), findsNothing);
            expect(find.text('Update now'), findsNothing);
            await openTerminalOverflowMenu(tester);
            expect(
              tester
                  .widget<Badge>(
                    find.byKey(const ValueKey('agent_management-updates-dot')),
                  )
                  .isLabelVisible,
              isTrue,
            );
            await tester.tap(terminalMenuItemButton('Agent management'));
            await _settle(tester);
            expect(find.text('2 updates available'), findsOneWidget);
            expect(find.byType(MaterialBanner), findsNothing);
            if (updateAgents) {
              await tester.tap(find.byKey(const ValueKey('agent-update-all')));
              await _settle(tester);
              expect(find.text('2 updates available'), findsNothing);
              expect(find.text('Installed v1.1.0'), findsNWidgets(2));
            }
            await tester.pageBack();
            await _settle(tester);
            expect(dotVisible(), !updateAgents);
            await tester.pumpWidget(const SizedBox.shrink());
            await _settle(tester);
            await pumpScreen(
              tester,
              agentManagementService: management,
              tmuxService: tmuxService,
            );
            await tester.pump(const Duration(seconds: 12));
            await _settle(tester);
            expect(dotVisible(), !updateAgents);
            verify(() => management.checkForUpdates(session)).called(1);
            expect(find.byType(MaterialBanner), findsNothing);
            expect(tester.takeException(), isNull);
          },
        );
      }

      testWidgets(
        'resuming a live terminal does not start another update check',
        (tester) async {
          final management = _MockAgentManagementService();
          when(() => management.checkForUpdates(session))
              .thenAnswer((_) async => const <AgentRuntimeInfo>[]);

          await pumpScreen(tester, agentManagementService: management);
          await tester.pump(const Duration(seconds: 12));
          await tester.pump();

          expect(find.text('Update now'), findsNothing);
          verifyNever(() => management.checkForUpdates(session));
        },
      );

      testWidgets(
        'agent update dot polls without overlap and pauses when hidden',
        (tester) async {
          final management = _MockAgentManagementService();
          final definition = agentCliRuntimeDefinitions.first;
          final update = AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.updateAvailable,
            installedVersion: '1.0.0',
            latestVersion: '1.1.0',
          );
          final first = Completer<List<AgentRuntimeInfo>>();
          var calls = 0;
          when(() => management.checkForUpdates(session, forceRefresh: true))
              .thenAnswer((_) {
                calls++;
                if (calls == 1) return first.future;
                if (calls == 2) return Future.error(StateError('offline'));
                return Future.value(<AgentRuntimeInfo>[]);
              });
          bool dotVisible() => tester
              .widget<Badge>(
                find.byKey(const ValueKey('terminal-agent-updates-dot')),
              )
              .isLabelVisible;
          await pumpScreen(tester, agentManagementService: management);
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 1);
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 1);
          first.complete([update]);
          await _settle(tester);
          expect(dotVisible(), isTrue);
          await tester.pump(const Duration(minutes: 5));
          await _settle(tester);
          expect(calls, 2);
          expect(dotVisible(), isTrue);
          final context = tester.element(find.byType(TerminalScreen));
          unawaited(
            Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('Other screen')),
              ),
            ),
          );
          await _settle(tester);
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 2);
          Navigator.of(tester.element(find.text('Other screen'))).pop();
          await _settle(tester);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 2);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await _settle(tester);

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          unawaited(
            container
                .read(agentUpdateNotificationsNotifierProvider.notifier)
                .setEnabled(enabled: false),
          );
          await _settle(tester);
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 2);
          unawaited(
            container
                .read(agentUpdateNotificationsNotifierProvider.notifier)
                .setEnabled(enabled: true),
          );
          await _settle(tester);
          await tester.pump(const Duration(minutes: 5));
          await _settle(tester);
          expect(calls, 3);
          expect(dotVisible(), isFalse);
          expect(find.byType(MaterialBanner), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(minutes: 5));
          expect(calls, 3);
        },
      );

      testWidgets(
        'free users get an Agent Management paywall and no update checks',
        (tester) async {
          final free = _proMonetizationState.copyWith(
            entitlements: const MonetizationEntitlements.free(),
          );
          when(() => monetizationService.currentState).thenReturn(free);
          when(
            () => monetizationService.canUseFeature(
              MonetizationFeature.agentManagement,
            ),
          ).thenAnswer((_) async => false);
          final management = _MockAgentManagementService();
          await pumpScreen(
            tester,
            agentManagementService: management,
            monetizationState: free,
          );
          await tester.pump(const Duration(minutes: 5));
          await _settle(tester);
          expect(
            tester
                .widget<Badge>(
                  find.byKey(const ValueKey('terminal-agent-updates-dot')),
                )
                .isLabelVisible,
            isFalse,
          );
          verifyNever(() => management.checkForUpdates(session));
          verifyNever(
            () => management.checkForUpdates(session, forceRefresh: true),
          );
          await openTerminalOverflowMenu(tester);
          final item = tester.widget<MenuItemButton>(
            terminalMenuItemButton('Agent management'),
          );
          expect(item.trailingIcon, isNotNull);
          await tester.tap(terminalMenuItemButton('Agent management'));
          await _settle(tester);
          expect(find.text('Manage remote coding agents'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('agent-management-refresh')),
            findsNothing,
          );
          verifyNever(
            () => management.refreshAll(
              session,
              onDiscovered: any(named: 'onDiscovered'),
            ),
          );
        },
      );

      testWidgets('terminal overflow lists agent management', (tester) async {
        await pumpScreen(tester);

        await openTerminalOverflowMenu(tester);

        expect(terminalMenuItemButton('Agent management'), findsOneWidget);
      });

      testWidgets(
        'terminal overflow groups actions into terminal, workspace, options, '
        'and destructive disconnect',
        (tester) async {
          await pumpScreen(tester);

          await openTerminalOverflowMenu(tester);

          expect(find.text('terminal'), findsOneWidget);
          expect(find.text('workspace'), findsOneWidget);
          expect(terminalMenuItemButton('Change theme'), findsNothing);

          // Reading order: terminal actions precede workspace tools, which
          // precede Options and destructive Disconnect.
          final findTop = tester.getTopLeft(terminalMenuItemButton('Find')).dy;
          final snippetsTop = tester
              .getTopLeft(terminalMenuItemButton('Snippets'))
              .dy;
          final changesTop = tester
              .getTopLeft(terminalMenuItemButton('Working tree changes'))
              .dy;
          final forwardsTop = tester
              .getTopLeft(terminalMenuItemButton('Port forwards'))
              .dy;
          final browserTop = tester
              .getTopLeft(terminalMenuItemButton('Open forwarded browser'))
              .dy;
          final optionsTop = tester
              .getTopLeft(terminalSubmenuButton('Options'))
              .dy;
          final disconnectTop = tester
              .getTopLeft(terminalMenuItemButton('Disconnect'))
              .dy;

          expect(findTop, lessThan(snippetsTop));
          expect(snippetsTop, lessThan(changesTop));
          expect(changesTop, lessThan(forwardsTop));
          expect(forwardsTop, lessThan(browserTop));
          expect(browserTop, lessThan(optionsTop));
          expect(optionsTop, lessThan(disconnectTop));

          // Disconnect uses the theme's destructive error foreground.
          final disconnectButton = tester.widget<MenuItemButton>(
            terminalMenuItemButton('Disconnect'),
          );
          final theme = Theme.of(
            tester.element(terminalMenuItemButton('Disconnect')),
          );
          expect(
            disconnectButton.style?.foregroundColor?.resolve({}),
            theme.colorScheme.error,
          );
          expect(
            disconnectButton.style?.iconColor?.resolve({}),
            theme.colorScheme.error,
          );

          // Options hosts display preferences including Change theme.
          await tester.tap(terminalSubmenuButton('Options'));
          await _settle(tester);
          expect(find.text('display'), findsOneWidget);
          expect(terminalMenuItemButton('Change theme'), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('terminal overflow menu folds out paste actions', (
        tester,
      ) async {
        await pumpScreen(tester);

        await openTerminalOverflowMenu(tester);

        expect(terminalMenuItemButton('Paste'), findsNothing);
        expect(terminalMenuItemButton('Paste files'), findsNothing);
        expect(terminalSubmenuButton('Paste'), findsOneWidget);

        await tester.tap(terminalSubmenuButton('Paste'));
        await _settle(tester);

        expect(terminalMenuItemButton('Snippets'), findsOneWidget);
        expect(terminalSubmenuButton('Paste'), findsOneWidget);
        expect(terminalMenuItemButton('Paste'), findsOneWidget);
        expect(terminalMenuItemButton('Paste media'), findsOneWidget);
        expect(terminalMenuItemButton('Paste files'), findsOneWidget);
      });

      testWidgets('terminal overflow opens live port forward controls', (
        tester,
      ) async {
        await pumpScreen(tester);

        await openTerminalOverflowMenu(tester);
        expect(terminalMenuItemButton('Port forwards'), findsOneWidget);

        await tester.tap(terminalMenuItemButton('Port forwards'));
        await _settle(tester);

        expect(find.text('no forwards for this host'), findsOneWidget);
        expect(find.text('Add Forward'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.close));
        await _settle(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      });

      testWidgets(
        'terminal overflow shows Android device debugging as a switch',
        (tester) async {
          await pumpScreen(tester);

          await openTerminalOverflowMenu(tester);

          final item = terminalMenuItemButton('Device debugging');
          expect(item, findsOneWidget);
          expect(
            find.descendant(of: item, matching: find.byType(Switch)),
            findsOneWidget,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('terminal overflow hides device debugging on iOS', (
        tester,
      ) async {
        await pumpScreen(tester);

        await openTerminalOverflowMenu(tester);

        expect(terminalMenuItemButton('Device debugging'), findsNothing);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('device debugging switch opens Wireless debugging setup', (
        tester,
      ) async {
        await pumpScreen(
          tester,
          deviceDebugPlatform: _FakeAndroidDeviceDebugPlatform(),
          remoteAdbCommandRunner: _FakeRemoteAdbCommandRunner(),
        );

        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Device debugging'));
        await _settle(tester);

        expect(
          find.text(
            'Turn on Wireless debugging in Android Developer options, '
            'then search again.',
          ),
          findsOneWidget,
        );
        expect(find.text('Open Wireless debugging'), findsOneWidget);
        expect(find.text('Search again'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'terminal overflow opens active local forwards in browser tabs',
        (tester) async {
          session = _ActiveTunnelsSshSession(
            connectionId: session.connectionId,
            hostId: host.id,
            client: sshClient,
            config: session.config,
            activeTunnels: const [
              ActiveTunnelInfo(
                portForwardId: -1,
                localHost: '127.0.0.1',
                localPort: 49154,
                browserHost: 'dev-box.localhost',
                browserPort: 49154,
                remoteHost: '127.0.0.1',
                remotePort: 4000,
                isLocal: true,
                isAutomatic: true,
              ),
              ActiveTunnelInfo(
                portForwardId: -2,
                localHost: '127.0.0.1',
                localPort: 49153,
                browserHost: 'dev-box.localhost',
                browserPort: 49153,
                remoteHost: '127.0.0.1',
                remotePort: 4898,
                isLocal: true,
                isAutomatic: true,
                isShellRelated: true,
              ),
              ActiveTunnelInfo(
                portForwardId: 42,
                localHost: '127.0.0.1',
                localPort: 49152,
                browserHost: 'monkeyssh-16.localhost',
                browserPort: 49152,
                remoteHost: 'example.com',
                remotePort: 80,
                isLocal: true,
              ),
              ActiveTunnelInfo(
                portForwardId: 43,
                localHost: '0.0.0.0',
                localPort: 3000,
                browserHost: 'monkeyssh-17.localhost',
                browserPort: 3000,
                remoteHost: 'localhost',
                remotePort: 3000,
                isLocal: true,
              ),
              ActiveTunnelInfo(
                portForwardId: 44,
                localHost: '127.0.0.1',
                localPort: 15432,
                remoteHost: 'localhost',
                remotePort: 5432,
                isLocal: false,
              ),
            ],
          )..getOrCreateTerminal();
          final openedLaunches = <PortForwardBrowserLaunch>[];
          final router = GoRouter(
            initialLocation:
                '/terminal/${host.id}?connectionId=${session.connectionId}',
            routes: [
              GoRoute(
                path: '/terminal/:hostId',
                name: Routes.terminal,
                builder: (context, state) => TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                ),
              ),
              GoRoute(
                path: '/port-forwards/browser',
                name: Routes.portForwardBrowser,
                builder: (context, state) {
                  final launch = state.extra! as PortForwardBrowserLaunch;
                  return _RecordingPortForwardBrowserPage(
                    launch: launch,
                    onOpened: openedLaunches.add,
                  );
                },
              ),
            ],
          );
          addTearDown(router.dispose);

          await tester.pumpWidget(
            buildScreen(child: MaterialApp.router(routerConfig: router)),
          );
          await tester.pump();
          await tester.pump();

          await tester.tap(find.byIcon(Icons.more_vert));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          final browserItem = terminalMenuItemButton('Open forwarded browser');
          expect(browserItem, findsOneWidget);

          await tester.tap(find.text('Open forwarded browser'));
          await _settle(tester);

          expect(find.text('Forward browser opened'), findsOneWidget);
          final launch = openedLaunches.last;
          expect(launch.selectedIndex, 0);
          expect(launch.tabs.map((tab) => tab.uri.toString()).toList(), [
            'http://dev-box.localhost:49153',
            'http://monkeyssh-17.localhost:3000',
            'http://monkeyssh-16.localhost:49152',
            'http://dev-box.localhost:49154',
          ]);
          expect(launch.tabs.map((tab) => tab.sourceUri.toString()).toList(), [
            'http://127.0.0.1:4898',
            'http://127.0.0.1:3000',
            'http://127.0.0.1:49152',
            'http://127.0.0.1:4000',
          ]);
          expect(launch.tabs.map((tab) => tab.title).toList(), [
            'Port 4898',
            '127.0.0.1:3000',
            '127.0.0.1:49152',
            'Port 4000',
          ]);
          expect(launch.tabs.map((tab) => tab.group).toList(), [
            PortForwardBrowserTabGroup.savedHost,
            PortForwardBrowserTabGroup.savedForward,
            PortForwardBrowserTabGroup.savedForward,
            PortForwardBrowserTabGroup.sharedHost,
          ]);

          router.pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        },
      );

      testWidgets(
        'mobile terminal overflow menu omits sensitive keyboard action',
        (tester) async {
          await pumpScreen(tester);

          await openTerminalOverflowSubmenu(tester, 'Options');

          expect(
            terminalCheckboxMenuButton('Tap to show keyboard'),
            findsOneWidget,
          );
          expect(find.text('Sensitive Keyboard'), findsNothing);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('desktop Native Selection selects and copies rendered text', (
        tester,
      ) async {
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        session.terminal!.write('alpha beta\r\n');
        await pumpScreen(tester);
        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Native selection'));
        await _settle(tester);
        expect(
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .useSystemSelection,
          isTrue,
        );
        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        final start = render.localToGlobal(
          render.getOffset(const CellOffset(0, 0)) +
              Offset(1, render.cellSize.height / 2),
        );
        final end = render.localToGlobal(
          render.getOffset(const CellOffset(5, 0)) +
              Offset(1, render.cellSize.height / 2),
        );
        final mouse = await tester.startGesture(
          start,
          kind: PointerDeviceKind.mouse,
        );
        await mouse.moveTo(end);
        await mouse.up();
        await tester.pump();
        expect(render.getSelectedContent()?.plainText, 'alpha');
        final contextClick = await tester.startGesture(
          start,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await contextClick.up();
        await _settle(tester);
        await tester.tap(find.text('Copy').last);
        await _settle(tester);
        expect(copied, 'alpha');
        expect(
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .useSystemSelection,
          isFalse,
        );
        expect(
          tester
              .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
              .focusNode!
              .hasFocus,
          isTrue,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets(
        'overflow menu shows Create Snippet when system selection has text',
        (tester) async {
          session.terminal!.write('echo hello\n');
          await pumpScreen(tester);
          await tester.pump();

          Finder createSnippetItem() =>
              terminalMenuItemButton('Create snippet');

          await openTerminalOverflowMenu(tester);
          expect(createSnippetItem(), findsNothing);

          await tester.tapAt(const Offset(2, 2));
          await _settle(tester);

          final state = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final renderTerminal = state.renderTerminal;
          renderTerminal.dispatchSelectionEvent(
            SelectWordSelectionEvent(
              globalPosition: renderTerminal.localToGlobal(
                renderTerminal.getOffset(const CellOffset(0, 0)) +
                    renderTerminal.cellSize.center(Offset.zero),
              ),
            ),
          );
          await tester.pump();

          await openTerminalOverflowMenu(tester);
          expect(createSnippetItem(), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('browse files ignores duplicate taps while SFTP is opening', (
        tester,
      ) async {
        var sftpOpenCount = 0;
        final router = GoRouter(
          initialLocation:
              '/terminal/${host.id}?connectionId=${session.connectionId}',
          routes: [
            GoRoute(
              path: '/terminal/:hostId',
              name: Routes.terminal,
              builder: (context, state) => TerminalScreen(
                hostId: host.id,
                connectionId: session.connectionId,
              ),
            ),
            GoRoute(
              path: '/sftp/:hostId',
              name: Routes.sftp,
              builder: (context, state) =>
                  _RecordingSftpPage(onOpened: () => sftpOpenCount += 1),
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          buildScreen(child: MaterialApp.router(routerConfig: router)),
        );
        await tester.pump();
        await tester.pump();

        final browseFilesButton = findTooltip('Browse files');
        expect(browseFilesButton, findsOneWidget);

        await tester.tap(browseFilesButton);
        await tester.tap(browseFilesButton);
        await _settle(tester);

        expect(sftpOpenCount, 1);
        expect(find.text('SFTP opened'), findsOneWidget);

        router.pop();
        await _settle(tester);

        await tester.tap(findTooltip('Browse files'));
        await _settle(tester);

        expect(sftpOpenCount, 2);
      });

      Future<GoRouter> pumpTerminalOverRoute(
        WidgetTester tester, {
        required String baseLocation,
        required _RecordingAppReviewPromptService reviewPrompt,
        ActiveSessionsNotifier? activeSessions,
      }) async {
        final router = GoRouter(
          initialLocation: baseLocation,
          routes: [
            GoRoute(path: '/', builder: (context, state) => const Text('Home')),
            GoRoute(
              path: '/hosts',
              builder: (context, state) => const Text('Hosts'),
            ),
            GoRoute(
              path: '/terminal/:hostId',
              name: Routes.terminal,
              builder: (context, state) => TerminalScreen(
                hostId: host.id,
                connectionId: session.connectionId,
              ),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          buildScreen(
            activeSessions: activeSessions,
            overrides: [
              appReviewPromptServiceProvider.overrideWithValue(reviewPrompt),
            ],
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        unawaited(
          router.push<void>(
            '/terminal/${host.id}?connectionId=${session.connectionId}',
          ),
        );
        await _settle(tester);
        expect(find.byType(TerminalScreen), findsOneWidget);
        return router;
      }

      testWidgets('offers a rating after returning home from a used terminal', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
        );

        router.pop();
        await _settleRoute(tester);
        expect(find.text('Home'), findsOneWidget);
        expect(reviewPrompt.requestCount, 0);

        await tester.pump(const Duration(seconds: 1));
        expect(reviewPrompt.requestCount, 1);
        // The live connection was metered, not just the screen's lifetime.
        expect(
          reviewPrompt.checkedConnectedTimes.single,
          greaterThan(Duration.zero),
        );
      });

      testWidgets('does not offer a rating after a brief terminal visit', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService(qualifies: false);
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
        );

        router.pop();
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(reviewPrompt.checkedConnectedTimes, hasLength(1));
        expect(reviewPrompt.requestCount, 0);
      });

      testWidgets('does not offer a rating after the connection drops', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        final activeSessions = _TestActiveSessionsNotifier(session);
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
          activeSessions: activeSessions,
        );

        await activeSessions.disconnect(session.connectionId);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Reconnect'), findsOneWidget);

        router.pop();
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Home'), findsOneWidget);
        expect(reviewPrompt.checkedConnectedTimes, isEmpty);
        expect(reviewPrompt.requestCount, 0);
      });

      testWidgets('offers a rating after an explicit disconnect', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
        );

        await openTerminalOverflowMenu(tester);
        await tester.tap(find.text('Disconnect'));
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Home'), findsOneWidget);
        expect(reviewPrompt.requestCount, 1);
      });

      testWidgets('does not offer a rating over a screen opened from home', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
        );

        router.pop();
        await _settleRoute(tester);
        unawaited(router.push<void>('/hosts'));
        await _settleRoute(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Hosts'), findsOneWidget);
        expect(reviewPrompt.requestCount, 0);
      });

      testWidgets('does not offer a rating over a dialog on home', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/',
          reviewPrompt: reviewPrompt,
        );

        router.pop();
        await _settleRoute(tester);
        unawaited(
          showDialog<void>(
            context: tester.element(find.text('Home')),
            builder: (context) => const AlertDialog(content: Text('Dialog')),
          ),
        );
        await _settleRoute(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Dialog'), findsOneWidget);
        expect(reviewPrompt.requestCount, 0);
      });

      testWidgets('does not offer a rating when leaving lands outside home', (
        tester,
      ) async {
        final reviewPrompt = _RecordingAppReviewPromptService();
        final router = await pumpTerminalOverRoute(
          tester,
          baseLocation: '/hosts',
          reviewPrompt: reviewPrompt,
        );

        router.pop();
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Hosts'), findsOneWidget);
        expect(reviewPrompt.requestCount, 0);
      });

      testWidgets(
        'clears the host app theme after terminal unmount without interrupting cleanup',
        (tester) async {
          session.terminalThemeLightId =
              monkey_themes.TerminalThemes.githubLightDefault.id;
          final visible = ValueNotifier(true);
          addTearDown(visible.dispose);
          await tester.pumpWidget(
            buildScreen(
              child: Consumer(
                builder: (context, ref, _) {
                  ref.watch(terminalAppThemeOverrideProvider);
                  return MaterialApp(
                    home: ValueListenableBuilder<bool>(
                      valueListenable: visible,
                      builder: (_, show, _) => show
                          ? TerminalScreen(
                              hostId: host.id,
                              connectionId: session.connectionId,
                            )
                          : const SizedBox(),
                    ),
                  );
                },
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          expect(container.read(terminalAppThemeOverrideProvider), isNotNull);
          visible.value = false;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(tester.takeException(), isNull);
          expect(container.read(terminalAppThemeOverrideProvider), isNull);
        },
      );

      testWidgets('shows jump host indicator for tunneled sessions', (
        tester,
      ) async {
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
            jumpHost: SshConnectionConfig(
              hostname: 'bastion.example.com',
              port: 22,
              username: 'bastion',
            ),
          ),
        )..getOrCreateTerminal();

        await pumpScreen(tester);

        final jumpHostIcon = find.byIcon(Icons.alt_route);
        final connectedIcon = find.byIcon(Icons.check_circle_outline);
        expect(findTooltip('Connected through jump host'), findsOneWidget);
        expect(jumpHostIcon, findsOneWidget);
        expect(findTooltip('Connected'), findsOneWidget);
        expect(connectedIcon, findsOneWidget);

        final connectedRect = tester.getRect(connectedIcon);
        final jumpHostRect = tester.getRect(jumpHostIcon);
        expect(connectedRect.overlaps(jumpHostRect), isTrue);

        final jumpHostIconWidget = tester.widget<Icon>(jumpHostIcon);
        expect(
          jumpHostIconWidget.color,
          Theme.of(tester.element(jumpHostIcon)).colorScheme.surface,
        );

        final titleLeft = tester.getTopLeft(find.text('Terminal test host')).dx;
        expect(titleLeft - connectedRect.left, lessThan(40));
      });

      testWidgets(
        'does not send synthetic terminal reports to an idle shell prompt',
        (tester) async {
          await pumpScreen(tester);
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, isEmpty);
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.defaultDarkThemeId,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('refreshes the active TUI when theme mode changes', (
        tester,
      ) async {
        await pumpScreen(tester);
        enablePlainTuiSignals();
        shellWrites.clear();

        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );
        await container
            .read(themeModeNotifierProvider.notifier)
            .setThemeMode(ThemeMode.dark);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(writtenShellText, isNot(contains('\x1b[?997;1n')));
        expect(writtenShellText, isNot(contains('\x1b]10;')));
        expect(writtenShellText, isNot(contains('\x1b]11;')));
        expect(writtenShellText, isNot(contains('\x1b]4;0;')));
        expect(writtenShellText, contains('\x1b[O\x1b[I'));
        expect(
          session.terminalTheme?.id,
          monkey_themes.TerminalThemes.defaultDarkThemeId,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'does not push default colors into an idle Windows ConPTY shell',
        (tester) async {
          await pumpScreen(tester);
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('\x1b[?9001h\x1b[?1004h')),
          );
          await tester.pump(const Duration(milliseconds: 20));
          expect(session.terminalWin32InputMode, isTrue);
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          final decodedWin32Input = writtenShellText.replaceAllMapped(
            RegExp(r'\x1b\[0;0;(\d+);1;0;1_'),
            (match) => String.fromCharCode(int.parse(match.group(1)!)),
          );
          expect(decodedWin32Input, contains('\x1b[O\x1b[I'));
          expect(decodedWin32Input, isNot(contains('\x1b]10;')));
          expect(decodedWin32Input, isNot(contains('\x1b]11;')));
          expect(decodedWin32Input, isNot(contains('\x1b[?997;1n')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'pushes updated default colors through Windows ConPTY for a TUI',
        (tester) async {
          await pumpScreen(tester);
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('\x1b[?9001h\x1b[?1004h')),
          );
          await tester.pump(const Duration(milliseconds: 20));
          expect(session.terminalWin32InputMode, isTrue);
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();

          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('\x1b]4;0;?\x1b\\')),
          );
          await tester.pump(const Duration(milliseconds: 20));
          shellWrites.clear();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          final decodedWin32Input = writtenShellText.replaceAllMapped(
            RegExp(r'\x1b\[0;0;(\d+);1;0;1_'),
            (match) => String.fromCharCode(int.parse(match.group(1)!)),
          );
          expect(
            decodedWin32Input,
            contains(
              buildTerminalThemeDefaultColorReports(
                monkey_themes.TerminalThemes.defaultDarkTheme,
              ),
            ),
          );
          expect(decodedWin32Input, isNot(contains('\x1b[?997;1n')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'drops delayed theme reports once a plain TUI exits during the delay',
        (tester) async {
          await pumpScreen(tester);
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('\x1b[?2031h\x1b[?1004h')),
          );
          await tester.pump(const Duration(milliseconds: 20));
          expect(session.terminalColorSchemeUpdatesMode, isTrue);

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          // Let the immediate focus transition finish (its focus-in is 50 ms
          // later); the delayed reports start at 250 ms.
          await tester.pump(const Duration(milliseconds: 60));

          // The TUI exits before the delayed reports fire, leaving a shell.
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('\x1b[?2031l\x1b[?1004l')),
          );
          await tester.pump(const Duration(milliseconds: 20));
          expect(session.terminalColorSchemeUpdatesMode, isFalse);
          shellWrites.clear();
          await tester.pump(const Duration(seconds: 1));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, isEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'refreshes an active TUI when assigning the first session theme',
        (tester) async {
          await pumpScreen(tester);
          enablePlainTuiSignals();
          session.terminalTheme = null;
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1b[O\x1b[I'));
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.defaultDarkThemeId,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('refreshes the active TUI when platform brightness changes', (
        tester,
      ) async {
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        await pumpScreen(tester, themeMode: ThemeMode.system);
        enablePlainTuiSignals();
        shellWrites.clear();

        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        tester.binding.platformDispatcher.onPlatformBrightnessChanged?.call();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(writtenShellText, isNot(contains('\x1b[?997;1n')));
        expect(writtenShellText, isNot(contains('\x1b]10;')));
        expect(writtenShellText, isNot(contains('\x1b]11;')));
        expect(writtenShellText, isNot(contains('\x1b]4;0;')));
        expect(writtenShellText, contains('\x1b[O\x1b[I'));
        expect(
          session.terminalTheme?.id,
          monkey_themes.TerminalThemes.defaultDarkThemeId,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'refreshes the active TUI when terminal theme settings change',
        (tester) async {
          await pumpScreen(tester);
          enablePlainTuiSignals();
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(terminalThemeSettingsProvider.notifier)
              .setLightTheme(
                monkey_themes.TerminalThemes.githubLightDefault.id,
              );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, isNot(contains('\x1b[?997;2n')));
          expect(writtenShellText, isNot(contains('\x1b]10;')));
          expect(writtenShellText, isNot(contains('\x1b]11;')));
          expect(writtenShellText, isNot(contains('\x1b]4;0;')));
          expect(writtenShellText, contains('\x1b[O\x1b[I'));
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.githubLightDefault.id,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'reasserts the current theme when reopening an existing active TUI',
        (tester) async {
          session.terminalTheme =
              monkey_themes.TerminalThemes.defaultLightTheme;
          enablePlainTuiSignals();
          shellWrites.clear();

          await pumpScreen(tester);
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1b[O\x1b[I'));
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.defaultLightThemeId,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'reasserts the current theme when an active TUI resumes from background',
        (tester) async {
          await pumpScreen(tester);
          enablePlainTuiSignals();
          shellWrites.clear();

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1b[O\x1b[I'));
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.defaultLightThemeId,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('build-path sets session.terminalTheme on initial build', (
        tester,
      ) async {
        await pumpScreen(tester);

        // After the initial build sequence the session must have a theme.
        expect(session.terminalTheme, isNotNull);
        expect(
          session.terminalTheme?.id,
          monkey_themes.TerminalThemes.defaultLightThemeId,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('build-path does not re-trigger TUI refresh on rebuild with unchanged '
          'effective theme (idempotency guard)', (tester) async {
        await pumpScreen(tester);
        // Enable plain-TUI signals so that a "first theme assigned to session"
        // event would cause focus-loss/focus-gain writes to the shell if the
        // theme were re-applied.
        enablePlainTuiSignals();

        // Manually clear the session theme to simulate the state that would
        // cause a spurious TUI refresh if the build-path guard were absent:
        // session.terminalTheme == null means _shouldRefreshFirstTheme == true.
        session.terminalTheme = null;
        shellWrites.clear();

        // Trigger a rebuild without any theme change by switching the terminal
        // into the alternate screen buffer, which causes _onTerminalStateChanged
        // to call setState.
        session.terminal!.write('\x1b[?1049h');
        await tester.pump();

        final writtenText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );

        // The build-path guard (_lastBuildAppliedTheme) must prevent
        // _applyTerminalThemeToSession from being called again — no TUI
        // refresh writes and the session theme should remain null.
        expect(writtenText, isEmpty);
        expect(session.terminalTheme, isNull);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'build-path re-applies theme after effective theme changes between '
        'rebuilds (guard does not suppress new theme)',
        (tester) async {
          await pumpScreen(tester);
          enablePlainTuiSignals();
          // Simulate the session theme being cleared (e.g. after a fresh
          // connection).
          session.terminalTheme = null;
          shellWrites.clear();

          // Change the effective theme — _lastBuildAppliedTheme is now stale.
          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          // The new dark theme must have been applied to the session.
          expect(
            session.terminalTheme?.id,
            monkey_themes.TerminalThemes.defaultDarkThemeId,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }

    Future<void> pumpTmuxScreen(
      WidgetTester tester,
      _MockTmuxService tmuxService, {
      SettingsService? settingsServiceOverride,
      AgentSessionDiscoveryService? agentSessionDiscoveryServiceOverride,
      bool simulateAttachedTuiSignals = false,
      RemoteFileService? remoteFileServiceOverride,
      Stream<TmuxWindowChangeEvent>? windowEvents,
      bool appShortcuts = false,
      SystemVerticalBar? verticalBar,
      ThemeData? theme,
    }) async {
      const tmuxSessionName = 'work';
      const windows = <TmuxWindow>[
        TmuxWindow(index: 0, name: 'shell', isActive: true),
        TmuxWindow(index: 1, name: 'agent', isActive: false),
      ];

      // Attached TUIs enable focus reporting before the screen starts.
      if (simulateAttachedTuiSignals) {
        session.terminal!.write('\x1b[?1004h');
      }

      stubTmuxWindows(
        tmuxService,
        tmuxSessionName,
        windows,
        events: windowEvents,
      );
      when(() => tmuxService.foregroundSessionNameOrThrow(session))
          .thenAnswer((_) async => tmuxSessionName);

      when(
        () => tmuxService.selectWindow(
          session,
          tmuxSessionName,
          1,
          windowId: any(named: 'windowId'),
          extraFlags: any(named: 'extraFlags'),
          clientImageSignatures: any(named: 'clientImageSignatures'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => tmuxService.refreshForegroundClients(
          session,
          tmuxSessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => tmuxService.hasForegroundClientOrThrow(
          session,
          tmuxSessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async => true);
      when(
        () => tmuxService.currentPanePath(
          session,
          tmuxSessionName,
          priority: any(named: 'priority'),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => tmuxService.createWindow(
          session,
          tmuxSessionName,
          command: any(named: 'command'),
          name: any(named: 'name'),
          workingDirectory: any(named: 'workingDirectory'),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async {});

      when(() => tmuxService.detectInstalledAgentTools(session))
          .thenAnswer((_) async => const <AgentLaunchTool>{});

      await tester.pumpWidget(
        buildScreen(
          overrides: [
            if (remoteFileServiceOverride != null)
              remoteFileServiceProvider.overrideWithValue(
                remoteFileServiceOverride,
              ),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            if (settingsServiceOverride != null)
              settingsServiceProvider.overrideWithValue(
                settingsServiceOverride,
              ),
            if (agentSessionDiscoveryServiceOverride != null)
              agentSessionDiscoveryServiceProvider.overrideWithValue(
                agentSessionDiscoveryServiceOverride,
              ),
          ],
          initialTmuxSessionName: tmuxSessionName,
          appShortcuts: appShortcuts,
          verticalBar: verticalBar,
          theme: theme,
        ),
      );

      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    if (partIndex == 1) {
      testWidgets(
        'expanding the bar shows windows that changed while it was collapsed',
        (tester) async {
          final events = StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(events.close);
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(
            tester,
            tmuxService,
            windowEvents: events.stream,
          );
          await _settle(tester);

          // The collapsed bar keeps its unseen list; a rename lands meanwhile.
          const renamed = [
            TmuxWindow(index: 0, name: 'shell', isActive: true),
            TmuxWindow(index: 1, name: 'renamed-agent', isActive: false),
          ];
          when(() => tmuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => renamed);
          events.add(const TmuxWindowListEvent(renamed));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.textContaining('renamed-agent'), findsWidgets);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('a snippet key sequence stops when the mux window changes', (
        tester,
      ) async {
        final events = StreamController<TmuxWindowChangeEvent>.broadcast();
        addTearDown(events.close);
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Slow keys',
            command: '{key:ctrl+c}{delay:5000}{key:shift+tab}',
          ),
        );
        await markSnippetKeyTokensEscaped(db);
        await pumpTmuxScreen(
          tester,
          _MockTmuxService(),
          windowEvents: events.stream,
        );
        await _settle(tester);
        shellWrites.clear();

        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Snippets'));
        await _settle(tester);
        await tester.tap(find.text('Slow keys'));
        await _settle(tester);
        expect(utf8.decode(shellWrites.expand((c) => c).toList()), '\x03');

        events.add(
          const TmuxWindowListEvent([
            TmuxWindow(index: 0, name: 'shell', isActive: false),
            TmuxWindow(index: 1, name: 'agent', isActive: true),
          ]),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();

        expect(
          utf8.decode(shellWrites.expand((c) => c).toList()),
          isNot(contains('\x1b[Z')),
        );
        expect(
          find.text('Snippet stopped: the connection or window changed.'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('a snippet key sequence stops while a window is created', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final createWindowCompleter = Completer<void>();
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Slow keys',
            command: '{key:ctrl+c}{delay:5000}{key:shift+tab}',
          ),
        );
        await markSnippetKeyTokensEscaped(db);
        await pumpTmuxScreen(tester, tmuxService);
        when(
          () => tmuxService.createWindow(
            session,
            'work',
            command: any(named: 'command'),
            name: any(named: 'name'),
            workingDirectory: any(named: 'workingDirectory'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) => createWindowCompleter.future);
        await _settle(tester);
        shellWrites.clear();

        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Snippets'));
        await _settle(tester);
        await tester.tap(find.text('Slow keys'));
        await _settle(tester);
        expect(utf8.decode(shellWrites.expand((c) => c).toList()), '\x03');

        // The server can select the new window while the create request is
        // still in flight, so the sequence must stop before the request ends.
        await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('New window'));
        await _settle(tester);
        await tester.tap(find.text('Empty terminal'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();

        expect(
          utf8.decode(shellWrites.expand((c) => c).toList()),
          isNot(contains('\x1b[Z')),
        );
        expect(
          find.text('Snippet stopped: the connection or window changed.'),
          findsOneWidget,
        );
        createWindowCompleter.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('a snippet key sequence stops while a window is closed', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final closeWindowCompleter = Completer<void>();
        await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Slow keys',
            command: '{key:ctrl+c}{delay:5000}{key:shift+tab}',
          ),
        );
        await markSnippetKeyTokensEscaped(db);
        await pumpTmuxScreen(tester, tmuxService);
        when(
          () => tmuxService.killWindow(
            session,
            'work',
            any(),
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) => closeWindowCompleter.future);
        await _settle(tester);
        shellWrites.clear();

        await openTerminalOverflowMenu(tester);
        await tester.tap(terminalMenuItemButton('Snippets'));
        await _settle(tester);
        await tester.tap(find.text('Slow keys'));
        await _settle(tester);
        expect(utf8.decode(shellWrites.expand((c) => c).toList()), '\x03');

        // Closing the active window selects another on the server while the
        // request is in flight, so the sequence must stop before it ends.
        if (findTooltip('Close window').evaluate().isEmpty) {
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }
        await tester.tap(findTooltip('Close window').first);
        await _settle(tester);
        await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();

        verify(
          () => tmuxService.killWindow(
            session,
            'work',
            any(),
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).called(1);
        expect(
          utf8.decode(shellWrites.expand((c) => c).toList()),
          isNot(contains('\x1b[Z')),
        );
        expect(
          find.text('Snippet stopped: the connection or window changed.'),
          findsOneWidget,
        );
        closeWindowCompleter.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      for (final interruption in [
        'none',
        'typing',
        'window',
        'windowBeforeConfirm',
        'partial',
      ]) {
        testWidgets('clipboard content URI upload handles $interruption', (
          tester,
        ) async {
          final files = _MockRemoteFileService();
          final sftp = _MockSftpClient();
          final uploaded = <List<int>>[];
          final upload = Completer<void>();
          final events = StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(events.close);
          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => files.resolveInitialDirectory(sftp))
              .thenAnswer((_) async => '/home/test');
          when(
            () => files.ensureDirectoryExists(
              sftp,
              any(),
              mode: any(named: 'mode'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => files.uploadStream(
              sftp: sftp,
              remotePath: any(named: 'remotePath'),
              stream: any(named: 'stream'),
              applyPrivateMode: any(named: 'applyPrivateMode'),
              onProgress: any(named: 'onProgress'),
            ),
          ).thenAnswer((invocation) async {
            final stream =
                invocation.namedArguments[#stream] as Stream<List<int>>;
            uploaded.add(await stream.expand((chunk) => chunk).toList());
            await upload.future;
          });
          const pasteboard = MethodChannel('pasteboard');
          const content = MethodChannel(
            'xyz.depollsoft.monkeyssh/clipboard_content',
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            pasteboard,
            (call) async => call.method == 'files'
                ? [
                    'content://clipboard/one',
                    if (interruption == 'partial') 'content://clipboard/two',
                  ]
                : null,
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            content,
            (call) async => {
              'name':
                  (call.arguments as Map)['uri'] == 'content://clipboard/one'
                  ? 'one.txt'
                  : 'two.txt',
              'bytes': Uint8List.fromList([1, 2, 3]),
            },
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              pasteboard,
              null,
            );
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              content,
              null,
            );
          });
          if (interruption.startsWith('window')) {
            await pumpTmuxScreen(
              tester,
              _MockTmuxService(),
              remoteFileServiceOverride: files,
              windowEvents: events.stream,
            );
          } else {
            await pumpScreen(tester, remoteFileService: files);
          }
          await _settle(tester);
          session.terminal!.write('\x1b[?2004h');
          shellWrites.clear();
          await tester.ensureVisible(findTooltip('Paste'));
          await tester.tap(findTooltip('Paste'));
          await _settle(tester);
          expect(find.text('Upload clipboard files?'), findsOneWidget);
          if (interruption == 'windowBeforeConfirm') {
            // The paste stays with the window it was asked for in, even when
            // the upload is confirmed after the switch.
            events.add(
              const TmuxWindowListEvent([
                TmuxWindow(index: 0, name: 'shell', isActive: false),
                TmuxWindow(index: 1, name: 'agent', isActive: true),
              ]),
            );
            await tester.pump();
          }
          await tester.tap(find.text('Upload and paste'));
          await _settle(tester);
          expect(uploaded, [
            [1, 2, 3],
          ]);
          final toolbar = tester.widget<KeyboardToolbar>(
            find.byType(KeyboardToolbar),
          );
          if (interruption == 'typing') {
            toolbar.onKeyPressed!();
            session.terminal!.textInput('typed');
          } else if (interruption == 'window') {
            events.add(
              const TmuxWindowListEvent([
                TmuxWindow(index: 0, name: 'shell', isActive: false),
                TmuxWindow(index: 1, name: 'agent', isActive: true),
              ]),
            );
            await tester.pump();
          } else if (interruption == 'partial') {
            final originalOutput = session.terminal!.onOutput!;
            session.terminal!.onOutput = (text) {
              originalOutput(text);
              if (text.contains('one.txt')) {
                scheduleMicrotask(toolbar.onKeyPressed!);
              }
            };
          }
          upload.complete();
          await _settle(tester);
          await tester.pump(const Duration(milliseconds: 300));
          await _settle(tester);
          final output = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(),
          );
          expect(
            output,
            interruption == 'typing' || interruption.startsWith('window')
                ? isNot(contains('one.txt'))
                : contains('one.txt'),
          );
          if (interruption == 'partial') {
            expect(uploaded, hasLength(2));
            expect(output, isNot(contains('two.txt')));
            expect(find.textContaining('pasted 1 of 2 paths'), findsOneWidget);
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      for (final windowChange in ['none', 'away', 'awayAndBack']) {
        testWidgets(
          'a clipboard paste stops when the window changes while the clipboard '
          'is read, windowChange=$windowChange',
          (tester) async {
            final events = StreamController<TmuxWindowChangeEvent>.broadcast();
            addTearDown(events.close);
            final filesGate = Completer<void>();
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              (call) async => switch (call.method) {
                'Clipboard.getData' => {'text': 'caption'},
                'Clipboard.hasStrings' => {'value': true},
                _ => null,
              },
            );
            const pasteboard = MethodChannel('pasteboard');
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              pasteboard,
              (call) async {
                if (call.method != 'files') {
                  return null;
                }
                await filesGate.future;
                return <String>[];
              },
            );
            addTearDown(() {
              tester.binding.defaultBinaryMessenger
                ..setMockMethodCallHandler(SystemChannels.platform, null)
                ..setMockMethodCallHandler(pasteboard, null);
            });
            await pumpTmuxScreen(
              tester,
              _MockTmuxService(),
              windowEvents: events.stream,
            );
            await _settle(tester);
            shellWrites.clear();

            await tester.ensureVisible(findTooltip('Paste'));
            await tester.tap(findTooltip('Paste'));
            await tester.pump();
            if (windowChange != 'none') {
              events.add(
                const TmuxWindowListEvent([
                  TmuxWindow(index: 0, name: 'shell', isActive: false),
                  TmuxWindow(index: 1, name: 'agent', isActive: true),
                ]),
              );
              await tester.pump();
            }
            if (windowChange == 'awayAndBack') {
              // Coming back does not revive the paste: another window was
              // shown in between.
              events.add(
                const TmuxWindowListEvent([
                  TmuxWindow(index: 0, name: 'shell', isActive: true),
                  TmuxWindow(index: 1, name: 'agent', isActive: false),
                ]),
              );
              await tester.pump();
            }
            filesGate.complete();
            await _settle(tester);

            expect(
              utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
              windowChange == 'none'
                  ? contains('caption')
                  : isNot(contains('caption')),
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets('shows the detected tmux version in terminal info', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService()..detectedVersionValue = '3.4';
        await pumpTmuxScreen(tester, tmuxService);
        await tester.pump();

        await openTerminalOverflowSubmenu(tester, 'Options');
        final showTerminalInfo = terminalMenuItemButton('Show terminal info');
        expect(showTerminalInfo, findsOneWidget);

        await tester.tap(showTerminalInfo);
        await _settle(tester);

        expect(find.text('tmux 3.4'), findsOneWidget);
        expect(
          findTooltip(
            'Detected tmux version for the active remote multiplexer.',
          ),
          findsOneWidget,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('keeps probing for tmux after an initial inactive result', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        const tmuxSessionName = 'work';
        const windows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'agent', isActive: true),
        ];
        var foregroundSessionCalls = 0;
        var themeRefreshCount = 0;
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        when(() => tmuxService.foregroundSessionNameOrThrow(session))
            .thenAnswer((_) async {
              foregroundSessionCalls += 1;
              return foregroundSessionCalls == 1 ? null : tmuxSessionName;
            });
        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);
        when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        when(
          () => tmuxService.refreshTerminalTheme(
            session,
            tmuxSessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async {
          themeRefreshCount += 1;
        });

        await tester.pumpWidget(
          buildScreen(
            overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
          ),
        );

        await tester.pump();
        await tester.pump();
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);

        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();

        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        expect(foregroundSessionCalls, greaterThanOrEqualTo(2));
        expect(themeRefreshCount, greaterThanOrEqualTo(1));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('primes tmux without outer OSC reports after attach', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(
          tester,
          tmuxService,
          simulateAttachedTuiSignals: true,
        );
        await tester.pump(const Duration(milliseconds: 400));

        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(writtenShellText, contains('\x1b[I'));
        expect(writtenShellText, isNot(contains('\x1b[?997;')));
        expect(writtenShellText, isNot(contains('\x1b]10;')));
        expect(writtenShellText, isNot(contains('\x1b]11;')));
        expect(writtenShellText, isNot(contains('\x1b]4;')));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'sends outer tmux focus without OSC reports after theme changes',
        (tester) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(
            tester,
            tmuxService,
            simulateAttachedTuiSignals: true,
          );
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 75));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1b[O'));
          expect(writtenShellText, contains('\x1b[I'));
          expect(writtenShellText, isNot(contains('\x1b[?997;')));
          expect(writtenShellText, isNot(contains('\x1b]10;')));
          expect(writtenShellText, isNot(contains('\x1b]11;')));
          expect(writtenShellText, isNot(contains('\x1b]4;')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('MonkeyMux attach opens as the shell startup command', (
        tester,
      ) async {
        const sessionName = 'work';
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
        final loginShell = _MockShellChannel();
        final loginStdout = StreamController<Uint8List>.broadcast();
        final loginDone = Completer<void>();
        final loginOpen = Completer<SSHSession>();
        final loginWrites = <List<int>>[];
        final executedCommands = <String>[];
        addTearDown(() async {
          await loginStdout.close();
          if (!loginDone.isCompleted) {
            loginDone.complete();
          }
        });

        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        )..terminalFontSize = 10;
        when(() => shellChannel.resizeTerminal(any(), any(), any(), any()))
            .thenAnswer((_) {});
        when(() => sshClient.execute(any(), pty: _interactivePty()))
            .thenAnswer((invocation) {
              final command = invocation.positionalArguments.single as String;
              executedCommands.add(command);
              return command.contains('COLORTERM=truecolor')
                  ? loginOpen.future
                  : Future.value(shellChannel);
            });
        when(() => loginShell.stdout).thenAnswer((_) => loginStdout.stream);
        when(() => loginShell.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => loginShell.done).thenAnswer((_) => loginDone.future);
        when(() => loginShell.write(any())).thenAnswer((invocation) {
          loginWrites.add(
            List<int>.from(invocation.positionalArguments.single as List<int>),
          );
        });
        when(() => loginShell.resizeTerminal(any(), any(), any(), any()))
            .thenAnswer((_) {});
        when(loginShell.close).thenAnswer((_) {});
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        when(() => tmuxService.detectInstalledAgentTools(session))
            .thenAnswer((_) async => const <AgentLaunchTool>{});
        when(
          () => monkeyMuxInstallerService.ensureInstalled(
            session,
            priority: any(named: 'priority'),
            confirmInstall: any(named: 'confirmInstall'),
            reuseInstallation: any(named: 'reuseInstallation'),
          ),
        ).thenAnswer(
          (_) async => const MonkeyMuxInstallation(
            executablePath: '/tmp/monkeymux',
            platform: 'darwin-arm64',
            version: '1.0.0',
          ),
        );
        when(
          () => monkeyMuxService.hasForegroundClientOrThrow(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => true);
        when(
          () => monkeyMuxService.listWindows(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer(
          (_) async => const <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
          ],
        );
        when(
          () => monkeyMuxService.watchWindowChanges(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(
          () => monkeyMuxService.currentPaneContext(
            session,
            sessionName,
            priority: any(named: 'priority'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => null);
        when(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
          ),
        ).thenAnswer((_) async {});

        final activeSessions = _TestActiveSessionsNotifier(session);
        await tester.pumpWidget(
          buildScreen(
            activeSessions: activeSessions,
            overrides: [
              tmuxServiceProvider.overrideWithValue(tmuxService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          ),
        );
        expect(session.terminal, isNotNull);
        session.terminal!.resize(59, 50);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();

        final attachCommands = executedCommands
            .where((command) => command.contains(' attach'))
            .toList(growable: false);
        expect(attachCommands, hasLength(1));
        final attachCommand = attachCommands.single;
        expect(attachCommand, contains('/tmp/monkeymux'));
        expect(attachCommand, contains('--update-policy never'));
        expect(attachCommand, contains(sessionName));
        final viewportSize = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .viewportCellSize!;
        expect(attachCommand, contains('--width ${viewportSize.columns}'));
        expect(attachCommand, contains('--height ${viewportSize.rows}'));
        expect(attachCommand, isNot(contains('--width 59')));
        expect(attachCommand, isNot(contains('--height 50')));
        expect(
          shellWrites.map(utf8.decode).join(),
          isNot(contains('/tmp/monkeymux')),
        );

        final terminalOutputHandler = session.terminal!.onOutput!;
        final terminalResizeHandler = session.terminal!.onResize!;
        await session.closeShell(waitForStreams: false);
        final replacementShellFuture = session.getShell();
        terminalOutputHandler('echo queued\r');
        terminalResizeHandler(100, 32, 800, 512);
        expect(loginWrites, isEmpty);
        loginOpen.complete(loginShell);
        final replacementShell = await replacementShellFuture;

        expect(
          executedCommands.where(
            (command) => command == _trueColorLoginShellCommand(session.config),
          ),
          hasLength(1),
        );
        expect(replacementShell, same(loginShell));
        verify(() => loginShell.resizeTerminal(100, 32, 800, 512)).called(1);
        terminalOutputHandler('echo ready\r');
        terminalResizeHandler(101, 33, 808, 528);
        expect(loginWrites.map(utf8.decode), contains('echo queued\r'));
        expect(loginWrites.map(utf8.decode), contains('echo ready\r'));
        verify(() => loginShell.resizeTerminal(101, 33, 808, 528)).called(1);
        expect(activeSessions.disconnectedConnectionIds, isEmpty);
        expect(find.text('Disconnected'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        // The abandoned login shell gets a bounded graceful close; let its
        // grace timer expire so no timer outlives the test.
        await tester.pump(abandonedSshExecCloseGrace);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'MonkeyMux attaches on Windows remotes via the ConPTY helper',
        (tester) async {
          const sessionName = 'work';
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final executedCommands = <String>[];
          final requestedPtys = <SSHPtyConfig?>[];

          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          // A Windows OpenSSH banner makes session.remoteIsWindows true; MonkeyMux
          // must still attach (via its ConPTY helper) rather than falling back to
          // a plain shell.
          when(() => sshClient.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
          when(() => shellChannel.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(
            () => sshClient.execute(
              any(that: contains('monkeymux.exe attach')),
              pty: any(named: 'pty'),
            ),
          ).thenAnswer((invocation) async {
            executedCommands.add(
              invocation.positionalArguments.single as String,
            );
            requestedPtys.add(invocation.namedArguments[#pty] as SSHPtyConfig?);
            return shellChannel;
          });
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: r'C:\Users\me\mm\monkeymux.exe',
              platform: 'windows-amd64',
              version: '1.0.0',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => true);
          when(
            () => monkeyMuxService.listWindows(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer(
            (_) async => const <TmuxWindow>[
              TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            ],
          );
          when(
            () => monkeyMuxService.watchWindowChanges(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.currentPaneContext(
              session,
              sessionName,
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => null);
          when(
            () => monkeyMuxService.refreshTerminalTheme(
              session,
              sessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
              forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
            ),
          ).thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
              ],
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();

          // The MonkeyMux attach is exec'd (Windows OpenSSH runs it through
          // cmd.exe) with the native path and no POSIX single-quoting.
          expect(executedCommands, hasLength(1));
          expect(
            executedCommands.single,
            contains(r'C:\Users\me\mm\monkeymux.exe attach'),
          );
          expect(executedCommands.single, isNot(contains("'")));
          expect(executedCommands.single, endsWith(' $sessionName'));
          expect(
            requestedPtys,
            [isNull],
            reason:
                'the SSH channel must stay raw; a Windows OpenSSH PTY creates '
                'an outer system ConPTY that strips Kitty APC while preserving '
                'the placeholder cells',
          );
          verifyNever(
            () => shellChannel.resizeTerminal(any(), any(), any(), any()),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('uses MonkeyMux theme hints only for theme changes', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const sessionName = 'work';
        const initialWindows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
          TmuxWindow(index: 1, name: 'agent', isActive: false, id: '@1'),
        ];
        var themeRefreshCount = 0;
        final refreshedThemes = <TerminalThemeData>[];
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        final muxFixture = createMuxFixture(
          tmuxService,
          monkeyMuxService,
          sessionName,
        );
        session.terminal!.write('\x1b[?1004h');
        muxFixture
          ..stubPrefetch()
          ..stubForegroundClient()
          ..stubWindows(() => initialWindows)
          ..stubWindowEvents();
        when(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
          ),
        ).thenAnswer((invocation) async {
          themeRefreshCount += 1;
          refreshedThemes.add(
            invocation.positionalArguments[2] as TerminalThemeData,
          );
        });

        await muxFixture.pump(tester);

        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        shellWrites.clear();
        themeRefreshCount = 0;
        refreshedThemes.clear();

        muxFixture.windowEvents.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(
              index: 0,
              id: '@0',
              name: 'Copilot CLI · flutty',
              isActive: true,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(themeRefreshCount, 0);
        expect(writtenShellText, isNot(contains('\x1b[O')));
        expect(writtenShellText, isNot(contains('\x1b[I')));
        expect(writtenShellText, isNot(contains('\x1b]10;')));
        expect(writtenShellText, isNot(contains('\x1b]11;')));
        expect(writtenShellText, isNot(contains('\x1b]4;')));

        shellWrites.clear();
        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );
        await container
            .read(themeModeNotifierProvider.notifier)
            .setThemeMode(ThemeMode.dark);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 75));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final shellTextAfterThemeChange = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(themeRefreshCount, 1);
        expect(
          refreshedThemes.single.id,
          monkey_themes.TerminalThemes.defaultDarkThemeId,
        );
        expect(shellTextAfterThemeChange, isNot(contains('\x1b[O')));
        expect(shellTextAfterThemeChange, isNot(contains('\x1b[I')));
        expect(shellTextAfterThemeChange, isNot(contains('\x1b]10;')));
        expect(shellTextAfterThemeChange, isNot(contains('\x1b]11;')));
        expect(shellTextAfterThemeChange, isNot(contains('\x1b]4;')));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      for (final switchWindow in [false, true]) {
        testWidgets(
          'a kitty paste that falls back to a normal paste stays with its '
          'MonkeyMux window, switchWindow=$switchWindow',
          (tester) async {
            String b64(String value) => base64Encode(utf8.encode(value));
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            const sessionName = 'work';
            TmuxWindow window(int index, {required bool active}) => TmuxWindow(
              index: index,
              id: '@$index',
              name: index == 0 ? 'editor' : 'shell',
              isActive: active,
              terminalBracketedPasteMode: true,
              terminalKittyPasteEventsMode: index == 0,
            );
            var windows = [window(0, active: true), window(1, active: false)];
            host = _buildHost(
              id: host.id,
              tmuxSessionName: sessionName,
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            );
            final muxFixture =
                createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                  ..stubPrefetch()
                  ..stubForegroundClient()
                  ..stubWindows(() => windows)
                  ..stubWindowEvents()
                  ..stubPaneContext()
                  ..stubThemeRefresh();
            when(
              () => monkeyMuxService.refreshWindows(
                session,
                sessionName,
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async => windows);
            final filesGate = Completer<void>();
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              (call) async => switch (call.method) {
                'Clipboard.getData' => {'text': 'caption'},
                'Clipboard.hasStrings' => {'value': true},
                _ => null,
              },
            );
            const pasteboard = MethodChannel('pasteboard');
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              pasteboard,
              (call) async {
                if (call.method != 'files') {
                  return null;
                }
                await filesGate.future;
                return <String>[];
              },
            );
            addTearDown(() {
              tester.binding.defaultBinaryMessenger
                ..setMockMethodCallHandler(SystemChannels.platform, null)
                ..setMockMethodCallHandler(pasteboard, null);
            });

            await muxFixture.pump(tester);
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 100));
            expect(
              find.byKey(const ValueKey('tmux-handle-bar')),
              findsOneWidget,
            );
            await _settle(tester);
            final platform = _BlockingKittyClipboardPlatform();
            session
              ..clipboardSharingEnabled = true
              ..localClipboardReadEnabled = true
              ..kittyClipboard.platform = platform
              ..terminal!.write('\x1b[?2004;5522h');
            // The paste event waits behind the program's own clipboard read.
            platform.blockRead();
            session.debugHandlePrivateOsc('5522', [
              'type=read:id=r',
              b64('text/plain'),
            ]);
            await tester.pump();
            shellWrites.clear();

            await tester.ensureVisible(findTooltip('Paste'));
            await tester.tap(findTooltip('Paste'));
            await tester.pump();
            await tester.pump();
            // The program turns paste events off, so the paste falls back to
            // text, and the user moves to the other window while the fallback
            // reads the clipboard.
            session.terminal!.write('\x1b[?5522l');
            platform.release();
            await tester.pump();
            await tester.pump();
            if (switchWindow) {
              windows = [window(0, active: false), window(1, active: true)];
              muxFixture.windowEvents.add(TmuxWindowListEvent(windows));
              await tester.pump();
            }
            filesGate.complete();
            await _settle(tester);

            final written = utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(),
            );
            expect(written, isNot(contains(':pw=')));
            expect(
              written,
              switchWindow
                  ? isNot(contains('caption'))
                  : contains('\x1b[200~caption\x1b[201~'),
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets(
        'a MonkeyMux shell prompt gets its click while stale mouse reports stay '
        'suppressed',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@0',
              name: 'shell',
              isActive: true,
              currentCommand: 'zsh',
              panePid: 100,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => initialWindows)
                ..stubWindowEvents()
                ..stubPaneContext()
                ..stubThemeRefresh();

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);

          // fish asks for clicks with click_events=1; mouse tracking stays off.
          session.terminal!.write(
            '\x1b]133;A;click_events=1\x07> \x1b]133;B\x07ls -la',
          );
          await _settle(tester);
          String written() => shellWrites.map(String.fromCharCodes).join();

          // A mouse report nothing asked for is still dropped.
          shellWrites.clear();
          session.terminal!.onOutput!('\x1b[<0;3;1M\x1b[<0;3;1m');
          await tester.pump();
          expect(written(), isNot(contains('\x1b[<')));

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          final row = session.terminal!.buffer.absoluteCursorY;
          final target = render.localToGlobal(
            render.getOffset(CellOffset(3, row)) +
                render.cellSize.center(Offset.zero),
          );
          final isDesktop = defaultTargetPlatform == TargetPlatform.macOS;
          await tester.tapAt(
            target,
            kind: isDesktop ? PointerDeviceKind.mouse : PointerDeviceKind.touch,
          );
          await tester.pump(const Duration(milliseconds: 400));
          final screenRow = row - session.terminal!.buffer.scrollBack + 1;
          expect(written(), contains('\x1b[<0;4;${screenRow}M'));
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.macOS,
        }),
      );

      testWidgets(
        'keeps IME text when a MonkeyMux command exits in the active window',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          // MonkeyMux reports the foreground process group as the pane PID.
          const initialWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@0',
              name: 'shell',
              isActive: true,
              currentCommand: 'pi',
              panePid: 200,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => initialWindows)
                ..stubWindowEvents()
                ..stubPaneContext()
                ..stubThemeRefresh();

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);

          tester.testTextInput.updateEditingValue(
            _editingValue('p', selectionOffset: 1),
          );
          await tester.pump();
          tester.testTextInput.log.clear();

          // The echo of the first typed character refreshes MonkeyMux process
          // metadata, which then reports that the previous command has exited.
          muxFixture.windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 0,
                id: '@0',
                name: 'shell',
                isActive: true,
                currentCommand: 'zsh',
                panePid: 100,
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            _editingValue('p', selectionOffset: 1),
          );
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.setEditingState',
            ),
            isEmpty,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'splits dictation into pastes for an agent a MonkeyMux window runs',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          // No shell reports a running command when the window runs the agent.
          const initialWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@0',
              name: 'claude',
              isActive: true,
              currentCommand: 'claude',
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => initialWindows)
                ..stubWindowEvents()
                ..stubPaneContext()
                ..stubThemeRefresh();

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(
            session.shellStatus,
            isNot(TerminalShellStatus.runningCommand),
          );

          session.terminal!.write('\u001b[?2004h');
          await tester.pump();
          shellWrites.clear();
          final dictated =
              '${List.filled(30, 'dictated words').join(' ')}\n\nmore';
          final end = _deleteDetectionMarker.length + dictated.length;
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '$_deleteDetectionMarker$dictated',
              selection: TextSelection.collapsed(offset: end),
              composing: TextRange(
                start: _deleteDetectionMarker.length,
                end: end,
              ),
            ),
          );
          await tester.pump();
          tester.testTextInput.updateEditingValue(
            _editingValue(dictated, selectionOffset: dictated.length),
          );
          await tester.pump();
          await tester.pump();

          final written = shellWrites.map(utf8.decode).join();
          expect('\u001b[200~'.allMatches(written).length, greaterThan(1));
          expect(
            written.replaceAll('\u001b[200~', '').replaceAll('\u001b[201~', ''),
            dictated.replaceAll('\n', '\r'),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('MonkeyMux theme change forces a foreground redraw resize', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const sessionName = 'work';
        const initialWindows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
        ];
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        final muxFixture = createMuxFixture(
          tmuxService,
          monkeyMuxService,
          sessionName,
        );
        // A foreground agent enables focus reporting; this is the signal that
        // gates theme hints toward a real TUI.
        session.terminal!.write('\x1b[?1004h');
        muxFixture
          ..stubPrefetch()
          ..stubForegroundClient()
          ..stubWindows(() => initialWindows)
          ..stubWindowEvents()
          ..stubPaneContext()
          ..stubThemeRefresh();

        await muxFixture.pump(tester);

        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);

        // Drain any resize/redraw follow-up timers scheduled while the screen
        // settled, then clear recorded interactions, so the verification below
        // only sees the refresh the theme change itself drives (forced re-syncs
        // during connection setup can also request a redraw).
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump();
        clearInteractions(monkeyMuxService);

        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );
        await container
            .read(themeModeNotifierProvider.notifier)
            .setThemeMode(ThemeMode.dark);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 75));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();

        // The theme actually changed (light -> dark), so the foreground TUI
        // must be forced to fully repaint: MonkeyMux is told to redraw via the
        // theme_changed `redraw` flag; otherwise Copilot CLI keeps its
        // explicitly-colored bars in the old theme.
        verify(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: true,
          ),
        ).called(greaterThanOrEqualTo(1));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('Windows MonkeyMux settles the redraw on resume after a backgrounded '
          'theme change', (tester) async {
        // Regression guard for the resume gap: a theme change that lands while
        // the app is backgrounded (or the connection is down) updates the
        // session theme before any repaint reaches the agent. On resume the
        // re-sync applies the same theme (didThemeChange == false) with
        // forceRemoteRefresh, so the redraw must still be forced from the
        // forced-refresh signal, otherwise Copilot CLI stays painted in the
        // previous theme.
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const sessionName = 'work';
        const initialWindows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
        ];
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        final muxFixture = createMuxFixture(
          tmuxService,
          monkeyMuxService,
          sessionName,
        );
        session.terminal!.write('\x1b[?1004h');
        muxFixture
          ..stubPrefetch()
          ..stubForegroundClient()
          ..stubWindows(() => initialWindows)
          ..stubWindowEvents()
          ..stubPaneContext()
          ..stubThemeRefresh();

        await muxFixture.pump(tester);

        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump();

        // Ignore refreshes emitted while connecting; only the resume re-sync
        // below should matter.
        clearInteractions(monkeyMuxService);
        monkeyMuxService.resizeTerminalCalls.clear();
        when(() => sshClient.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');

        // A redraw follow-up armed just before backgrounding must be cancelled
        // instead of replaying the hidden TUI after the app is paused.
        final initialWidth = session.terminal!.viewWidth;
        final initialRows = session.terminal!.viewHeight;
        session.terminal!.onResize?.call(
          initialWidth,
          initialRows > 2 ? initialRows - 2 : initialRows + 2,
          initialWidth * 10,
          initialRows * 20,
        );
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump(const Duration(milliseconds: 300));
        expect(monkeyMuxService.resizeTerminalCalls, isNotEmpty);
        expect(
          monkeyMuxService.resizeTerminalCalls.every((call) => !call.redraw),
          isTrue,
        );
        clearInteractions(monkeyMuxService);
        monkeyMuxService.resizeTerminalCalls.clear();

        final container = ProviderScope.containerOf(
          tester.element(find.byType(TerminalScreen)),
        );

        // Defer a real theme change while backgrounded. It must not redraw the
        // hidden TUI immediately, but resume must deliver one forced refresh.
        await container
            .read(themeModeNotifierProvider.notifier)
            .setThemeMode(ThemeMode.dark);
        await tester.pump();
        verifyNever(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
          ),
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 75));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();

        verify(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: true,
          ),
        ).called(1);
        expect(monkeyMuxService.resizeTerminalCalls, isEmpty);

        // A later same-theme resume performs only a local repaint. It must not
        // request another full ConPTY replay or arm a resize-redraw follow-up.
        clearInteractions(monkeyMuxService);
        monkeyMuxService.resizeTerminalCalls.clear();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        final width = session.terminal!.viewWidth;
        final rows = session.terminal!.viewHeight;
        session.terminal!.onResize?.call(
          width,
          rows > 1 ? rows - 1 : rows + 1,
          width * 10,
          rows * 20,
        );
        await tester.pump(const Duration(milliseconds: 500));

        verifyNever(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
          ),
        );
        expect(monkeyMuxService.resizeTerminalCalls, isNotEmpty);
        expect(
          monkeyMuxService.resizeTerminalCalls.every((call) => !call.redraw),
          isTrue,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'MonkeyMux redraw obligation survives a refresh superseding it in flight',
        (tester) async {
          // Regression guard for the token-guarded latch clear: while a
          // theme-change refresh is awaiting the remote, a newer forced refresh
          // re-latches the redraw obligation and queues behind it. When the first
          // refresh returns it must NOT clear that newer obligation, so the queued
          // refresh still sends redraw:true (otherwise the newer theme repaints
          // stale).
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture = createMuxFixture(
            tmuxService,
            monkeyMuxService,
            sessionName,
          );
          session.terminal!.write('\x1b[?1004h');

          final refreshForceFlags = <bool>[];
          final firstRefresh = Completer<void>();
          var trapIndex = -1;
          muxFixture
            ..stubPrefetch()
            ..stubForegroundClient()
            ..stubWindows(() => initialWindows)
            ..stubWindowEvents()
            ..stubPaneContext();
          when(
            () => monkeyMuxService.refreshTerminalTheme(
              session,
              sessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
              forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
            ),
          ).thenAnswer((invocation) async {
            final index = refreshForceFlags.length;
            refreshForceFlags.add(
              invocation.namedArguments[#forceForegroundRedraw] as bool,
            );
            if (index == trapIndex) {
              await firstRefresh.future;
            }
          });

          await muxFixture.pump(tester);

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          await tester.pump(const Duration(milliseconds: 700));
          await tester.pump();

          // Arm the trap so the next refresh (request A) blocks in flight.
          trapIndex = refreshForceFlags.length;

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );

          // A: a real light -> dark change latches the redraw obligation and
          // blocks awaiting the remote.
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          expect(refreshForceFlags.length, trapIndex + 1);
          expect(refreshForceFlags[trapIndex], isTrue);

          // B: a forced re-sync (brightness) re-latches the obligation while A is
          // still in flight and queues behind it.
          tester.binding.platformDispatcher.onPlatformBrightnessChanged?.call();
          await tester.pump();
          await tester.pump();

          // Release A. When it returns it must not clear B's newer obligation.
          firstRefresh.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();

          // The refresh queued while A was in flight must still carry the redraw.
          expect(
            refreshForceFlags.length,
            greaterThanOrEqualTo(trapIndex + 2),
            reason: 'expected the superseding refresh to run',
          );
          expect(
            refreshForceFlags[trapIndex + 1],
            isTrue,
            reason:
                'a refresh superseding an in-flight one must keep redraw:true',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      group('MonkeyMux switch refreshes once per confirmed window', () {
        // `eventWhileSelecting` is the active window the server announces
        // while select_window is still pending (null: no announcement).
        Future<int> paneContextQueriesForSwitch(
          WidgetTester tester, {
          required int? eventWhileSelecting,
        }) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          List<TmuxWindow> windowsFor(int active) => [
            for (final (index, name) in [
              (0, 'shell'),
              (1, 'agent'),
              (2, 'logs'),
            ])
              TmuxWindow(
                index: index,
                name: name,
                isActive: index == active,
                id: '@$index',
              ),
          ];
          var active = 0;
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubPaneContext()
                ..stubForegroundClient()
                ..stubWindows(() => windowsFor(active))
                ..stubWindowEvents()
                ..stubThemeRefresh();
          final selecting = Completer<void>();
          when(
            () => monkeyMuxService.selectWindow(
              session,
              sessionName,
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) => selecting.future);

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          var paneContextQueries = 0;
          when(
            () => monkeyMuxService.currentPaneContext(
              session,
              sessionName,
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {
            paneContextQueries++;
            return null;
          });

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('agent'));
          await tester.pump();

          final announced = eventWhileSelecting;
          if (announced != null) {
            active = announced;
            muxFixture.windowEvents.add(
              TmuxWindowListEvent(windowsFor(announced)),
            );
            await tester.pump();
            await tester.pump();
          }
          selecting.complete();
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          return paneContextQueries;
        }

        testWidgets('the announcement during the select is the only refresh', (
          tester,
        ) async {
          expect(
            await paneContextQueriesForSwitch(tester, eventWhileSelecting: 1),
            1,
          );
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));

        testWidgets(
          "another window's announcement does not stand in for the switch",
          (tester) async {
            expect(
              await paneContextQueriesForSwitch(tester, eventWhileSelecting: 2),
              2,
            );
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );

        testWidgets(
          'an acknowledgement without an announcement still refreshes',
          (tester) async {
            expect(
              await paneContextQueriesForSwitch(
                tester,
                eventWhileSelecting: null,
              ),
              1,
            );
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      });

      testWidgets(
        'a window switch waits for a held Return to reach its window',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: false, id: '@1'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubPaneContext()
                ..stubForegroundClient()
                ..stubWindows(() => windows)
                ..stubWindowEvents();
          String? writtenAtSelect;
          when(
            () => monkeyMuxService.selectWindow(
              session,
              sessionName,
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            writtenAtSelect = utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(),
            );
          });
          muxFixture.stubThemeRefresh();

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('agent'), findsOneWidget);

          shellWrites.clear();
          final terminal = session.terminal!..textInput('hi?');
          sendTerminalEnterInput(
            terminal,
            shiftActive: false,
            altActive: false,
            ctrlActive: false,
          );
          await tester.tap(find.text('agent'));
          await tester.pump();
          expect(writtenAtSelect, isNull);

          await tester.pump(TerminalEnterPacer.defaultGap);
          await tester.pump();
          expect(writtenAtSelect, 'hi?\r');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'MonkeyMux window switches wait for replay before following output',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: false, id: '@1'),
          ];
          const activeAgentWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: false, id: '@0'),
            TmuxWindow(
              index: 1,
              name: 'agent',
              isActive: true,
              id: '@1',
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.normal,
                percentage: 75,
              ),
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture = createMuxFixture(
            tmuxService,
            monkeyMuxService,
            sessionName,
          );
          session.debugHandlePrivateOsc('9', ['4', '1', '50']);
          expect(session.terminalProgress, isNotNull);
          for (var row = 0; row < 120; row += 1) {
            session.terminal!.write('row $row\r\n');
          }

          muxFixture
            ..stubPrefetch()
            ..stubPaneContext()
            ..stubForegroundClient()
            ..stubWindows(() => initialWindows)
            ..stubWindowEvents();
          when(
            () => monkeyMuxService.selectWindow(
              session,
              sessionName,
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            monkeyMuxService.controlOperations.add('select');
            session.debugHandlePrivateOsc('9', ['4', '1', '65']);
          });
          muxFixture.stubThemeRefresh();

          await muxFixture.pump(tester);

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          final scrollableState = tester.state<ScrollableState>(
            find.descendant(
              of: find.byType(MonkeyTerminalView),
              matching: find.byType(Scrollable),
            ),
          );
          final position = scrollableState.position;
          expect(position.maxScrollExtent, greaterThan(0));

          position.jumpTo(0);
          await tester.pump();
          expect(position.pixels, 0);

          tester.testTextInput.updateEditingValue(
            _editingValue('stale', selectionOffset: 5),
          );
          await tester.pump();
          tester.testTextInput.log.clear();
          position.jumpTo(0);
          await tester.pump();
          expect(position.pixels, 0);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(position.pixels, 0);
          final resizeCallsBeforeSwitch =
              monkeyMuxService.resizeTerminalCalls.length;
          monkeyMuxService.controlOperations.clear();
          await tester.tap(find.text('agent'));
          await tester.pump();
          await tester.pump();
          expect(position.pixels, 0);
          void expectProgress(int percentage) {
            final progress = find.byKey(
              const ValueKey('terminal-osc-progress'),
            );
            expect(
              session.terminalProgress,
              TerminalProgress(
                state: TerminalProgressState.normal,
                percentage: percentage,
              ),
            );
            expect(
              tester.widget<LinearProgressIndicator>(progress).value,
              percentage / 100,
            );
            expect(tester.getSemantics(progress).value, '$percentage');
          }

          expectProgress(65);
          expect(
            monkeyMuxService.resizeTerminalCalls.skip(resizeCallsBeforeSwitch),
            isEmpty,
          );
          final selectOperationIndex = monkeyMuxService.controlOperations
              .indexOf('select');
          expect(selectOperationIndex, isNonNegative);
          expect(
            monkeyMuxService.controlOperations.skip(selectOperationIndex + 1),
            isNot(contains('resize:redraw')),
          );

          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(activeAgentWindows),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pump();

          expectProgress(75);
          verify(
            () => monkeyMuxService.selectWindow(
              session,
              sessionName,
              1,
              windowId: '@1',
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).called(1);
          expect(
            monkeyMuxService.resizeTerminalCalls.skip(resizeCallsBeforeSwitch),
            isEmpty,
          );
          expect(position.pixels, 0);
          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            const TextEditingValue(
              text: _deleteDetectionMarker,
              selection: TextSelection.collapsed(offset: 2),
            ),
          );
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.setEditingState',
            ),
            isNotEmpty,
          );

          for (var row = 0; row < 120; row += 1) {
            session.terminal!.write('agent row $row\r\n');
          }
          await tester.pump();
          await tester.pump();
          expect(position.pixels, position.maxScrollExtent);

          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();
          final switchResizeCalls = monkeyMuxService.resizeTerminalCalls
              .skip(resizeCallsBeforeSwitch)
              .toList(growable: false);
          expect(switchResizeCalls, isEmpty);
          final resizeCallsAfterWindowReplay =
              monkeyMuxService.resizeTerminalCalls.length;
          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final paintCountBeforeSettledRefresh =
              terminalViewState.terminalPaintCount ?? 0;

          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          expect(
            terminalViewState.terminalPaintCount,
            greaterThan(paintCountBeforeSettledRefresh),
          );
          expect(
            monkeyMuxService.resizeTerminalCalls.length,
            resizeCallsAfterWindowReplay,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'MonkeyMux close keeps its ID after reindexing during confirmation',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final createWindowCompleter = Completer<void>();
          final closeWindowCompleter = Completer<void>();
          addTearDown(windowEvents.close);
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              name: 'shell',
              isActive: true,
              id: '@0',
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.normal,
                percentage: 40,
              ),
            ),
            TmuxWindow(index: 1, name: 'logs', isActive: false, id: '@1'),
          ];
          const createdWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: false, id: '@0'),
            TmuxWindow(index: 1, name: 'logs', isActive: false, id: '@1'),
            TmuxWindow(
              index: 2,
              name: 'new',
              isActive: true,
              id: '@2',
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.normal,
                percentage: 65,
              ),
            ),
          ];
          const remainingWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              name: 'new',
              isActive: true,
              id: '@2',
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.normal,
                percentage: 75,
              ),
            ),
          ];
          var currentWindows = initialWindows;
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            tmuxWorkingDirectory: '/home/demo',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );

          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => true);
          when(
            () => monkeyMuxService.listWindows(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => currentWindows);
          when(
            () => monkeyMuxService.watchWindowChanges(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.createWindow(
              session,
              sessionName,
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => createWindowCompleter.future);
          when(
            () => monkeyMuxService.killWindow(
              session,
              sessionName,
              1,
              windowId: '@1',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => closeWindowCompleter.future);
          when(
            () => monkeyMuxService.refreshTerminalTheme(
              session,
              sessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
              forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
            ),
          ).thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
          );
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          final progressFinder = find.byKey(
            const ValueKey<String>('terminal-osc-progress'),
          );
          expect(
            session.terminalProgress,
            const TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 40,
            ),
          );
          expect(
            tester.widget<LinearProgressIndicator>(progressFinder).value,
            0.4,
          );
          expect(tester.getSemantics(progressFinder).value, '40');

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('New window'));
          await _settle(tester);
          await tester.tap(find.text('Empty terminal'));
          await tester.pump();
          await tester.pump();

          verify(
            () => monkeyMuxService.createWindow(
              session,
              sessionName,
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: '/home/demo',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).called(1);
          currentWindows = createdWindows;
          windowEvents.add(const TmuxWindowListEvent(createdWindows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.terminalProgress,
            const TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 65,
            ),
          );

          createWindowCompleter.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.terminalProgress,
            const TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 65,
            ),
          );
          expect(
            tester.widget<LinearProgressIndicator>(progressFinder).value,
            0.65,
          );
          expect(tester.getSemantics(progressFinder).value, '65');

          if (findTooltip('Close window').evaluate().isEmpty) {
            await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
          }
          final closeWindowButtons = findTooltip('Close window');
          expect(closeWindowButtons, findsNWidgets(3));
          await tester.tap(closeWindowButtons.at(1));
          await _settle(tester);
          expect(find.text('Close window?'), findsOneWidget);
          currentWindows = [
            const TmuxWindow(index: 0, name: 'logs', isActive: false, id: '@1'),
            TmuxWindow(
              index: 1,
              name: 'new',
              isActive: true,
              id: '@2',
              terminalProgress: createdWindows[2].terminalProgress,
            ),
          ];
          windowEvents.add(TmuxWindowListEvent(currentWindows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
          await tester.pump();
          await tester.pump();

          expect(
            find.text('logs'),
            findsNothing,
            reason:
                'a confirmed close disappears before remote teardown settles',
          );
          verify(
            () => monkeyMuxService.killWindow(
              session,
              sessionName,
              1,
              windowId: '@1',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).called(1);
          currentWindows = remainingWindows;
          windowEvents.add(const TmuxWindowListEvent(remainingWindows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.terminalProgress,
            const TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 75,
            ),
          );

          closeWindowCompleter.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.terminalProgress,
            const TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 75,
            ),
          );
          expect(
            tester.widget<LinearProgressIndicator>(progressFinder).value,
            0.75,
          );
          expect(tester.getSemantics(progressFinder).value, '75');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'MonkeyMux re-asserts the viewport when the shared grid is too small',
        (tester) async {
          // Regression for the long-standing Windows corruption: once viewport
          // clipping is on, the terminal buffer is sized only by the server. A
          // published grid smaller than the rendered viewport draws output into
          // too few cells and leaves the rest blank, and previously nothing
          // corrected it until the user opened or closed the keyboard.
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => initialWindows)
                ..stubWindowEvents()
                ..stubPaneContext()
                ..stubThemeRefresh();

          await muxFixture.pump(tester);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();

          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = sessionName;
          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final viewport = terminalViewState.viewportCellSize!;
          expect(viewport.columns, greaterThan(4));
          expect(viewport.rows, greaterThan(4));
          monkeyMuxService.resizeTerminalCalls.clear();

          final staleColumns = viewport.columns - 4;
          final staleRows = viewport.rows - 3;
          session.terminal!.write('\x1b[?8;$staleRows;${staleColumns}t');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          await tester.pump();

          expect(session.terminal!.viewWidth, staleColumns);
          expect(
            monkeyMuxService.resizeTerminalCalls.any(
              (call) =>
                  call.columns == viewport.columns &&
                  call.rows == viewport.rows,
            ),
            isTrue,
            reason:
                'a shared grid smaller than the viewport must be re-asserted '
                'instead of waiting for the user to resize',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'MonkeyMux asks for a repaint when a window switch leaves the pane blank',
        (tester) async {
          // A pane whose foreground app owns its own pixels is cleared on a
          // window switch and refilled only when that app repaints. When the app
          // coalesces or ignores the resize that was supposed to provoke it, the
          // pane stays empty with a perfectly correct grid, so nothing on either
          // side has a reason to speak up and only opening the keyboard escapes.
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: false, id: '@1'),
          ];
          const activeAgentWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: false, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: true, id: '@1'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture = createMuxFixture(
            tmuxService,
            monkeyMuxService,
            sessionName,
          );
          for (var row = 0; row < 120; row += 1) {
            session.terminal!.write('row $row\r\n');
          }

          muxFixture.stubPrefetch();
          when(
            () => tmuxService.currentPaneContext(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => null);
          muxFixture
            ..stubForegroundClient()
            ..stubWindows(() => initialWindows)
            ..stubWindowEvents();
          when(
            () => monkeyMuxService.selectWindow(
              session,
              sessionName,
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            monkeyMuxService.controlOperations.add('select');
          });
          muxFixture
            ..stubPaneContext()
            ..stubThemeRefresh();

          await muxFixture.pump(tester);

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = sessionName;

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('agent'));
          await tester.pump();
          await tester.pump();

          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(activeAgentWindows),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump();

          // The switch replay clears the screen and its scrollback; the frame
          // that should have replaced it never arrives.
          session.terminal!.write('\x1b[H\x1b[2J\x1b[3J');
          await tester.pump();
          monkeyMuxService.resizeTerminalCalls.clear();

          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          expect(
            monkeyMuxService.resizeTerminalCalls.any((call) => call.redraw),
            isTrue,
            reason:
                'an empty pane is the evidence the client needs to ask for the '
                'frame it never received, instead of waiting for the user to '
                'open the keyboard',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('MonkeyMux terminal resizes schedule a settled redraw sync', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const sessionName = 'work';
        const initialWindows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
        ];
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        final muxFixture =
            createMuxFixture(tmuxService, monkeyMuxService, sessionName)
              ..stubPrefetch()
              ..stubForegroundClient()
              ..stubWindows(() => initialWindows)
              ..stubWindowEvents()
              ..stubPaneContext()
              ..stubThemeRefresh();

        await muxFixture.pump(tester);

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        for (var row = 0; row < 120; row += 1) {
          session.terminal!.write('row $row\r\n');
        }
        await tester.pump();
        await tester.pump();
        final scrollableState = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(MonkeyTerminalView),
            matching: find.byType(Scrollable),
          ),
        );
        final position = scrollableState.position;
        expect(position.maxScrollExtent, greaterThan(0));
        position.jumpTo(0);
        await tester.pump();
        monkeyMuxService.resizeTerminalCalls.clear();

        final width = session.terminal!.viewWidth;
        final height = session.terminal!.viewHeight;
        final nextHeight = height > 1 ? height - 1 : height + 1;
        session.terminal!.resize(
          width,
          nextHeight,
          width * 10,
          nextHeight * 20,
        );
        // The remote resize is throttled (not sent per frame), so let the
        // throttle window elapse; a single size sync should then go out.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 90));

        expect(monkeyMuxService.resizeTerminalCalls, isNotEmpty);
        expect(monkeyMuxService.resizeTerminalCalls.last.redraw, isFalse);
        final nonRedrawResizeCount = monkeyMuxService.resizeTerminalCalls
            .where((call) => !call.redraw)
            .length;
        session.terminal!.onResize?.call(
          width,
          nextHeight,
          width * 10,
          nextHeight * 20,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 90));
        expect(
          monkeyMuxService.resizeTerminalCalls
              .where((call) => !call.redraw)
              .length,
          nonRedrawResizeCount,
        );

        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        expect(
          monkeyMuxService.resizeTerminalCalls.any((call) => call.redraw),
          isTrue,
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
        expect(position.pixels, 0);

        for (var row = 0; row < 120; row += 1) {
          session.terminal!.write('resized row $row\r\n');
        }
        await tester.pump();
        await tester.pump();
        expect(position.pixels, 0);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'pinch-zoom resize storm is throttled to a few remote syncs',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'agent', isActive: true, id: '@0'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => initialWindows)
                ..stubWindowEvents()
                ..stubPaneContext()
                ..stubThemeRefresh();

          await muxFixture.pump(tester);

          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();
          monkeyMuxService.resizeTerminalCalls.clear();

          final width = session.terminal!.viewWidth;
          final baseHeight = session.terminal!.viewHeight;

          // Simulate a pinch sweep: many distinct sizes within one throttle
          // window (only microtasks pumped between them, no real time elapses).
          const steps = 12;
          for (var i = 0; i < steps; i++) {
            final rows = baseHeight > steps ? baseHeight - i : baseHeight + i;
            session.terminal!.onResize?.call(
              width,
              rows,
              width * 10,
              rows * 20,
            );
            await tester.pump();
          }
          final finalRows = baseHeight > steps
              ? baseHeight - (steps - 1)
              : baseHeight + (steps - 1);

          // Let the throttle window and the settle redraw elapse.
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();

          final nonRedrawSyncs = monkeyMuxService.resizeTerminalCalls
              .where((call) => !call.redraw)
              .toList();
          // The storm of 12 resizes must collapse into only a couple of remote
          // size syncs (leading edge + a trailing coalesced one), not one per
          // event — otherwise the SSH connection floods and wedges.
          expect(nonRedrawSyncs.length, lessThanOrEqualTo(4));
          expect(nonRedrawSyncs.length, greaterThanOrEqualTo(1));
          // The remote must end up at the final size of the gesture.
          expect(nonRedrawSyncs.last.rows, finalRows);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'MonkeyMux active-window events refresh despite paused touch follow',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: false, id: '@1'),
          ];
          const activeAgentWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: false, id: '@0'),
            TmuxWindow(index: 1, name: 'agent', isActive: true, id: '@1'),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture = createMuxFixture(
            tmuxService,
            monkeyMuxService,
            sessionName,
          );
          for (var row = 0; row < 120; row += 1) {
            session.terminal!.write('row $row\r\n');
          }

          muxFixture
            ..stubPrefetch()
            ..stubForegroundClient()
            ..stubWindows(() => initialWindows)
            ..stubWindowEvents()
            ..stubPaneContext()
            ..stubThemeRefresh();

          await muxFixture.pump(tester);

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          final scrollableState = tester.state<ScrollableState>(
            find.descendant(
              of: find.byType(MonkeyTerminalView),
              matching: find.byType(Scrollable),
            ),
          );
          final position = scrollableState.position..jumpTo(0);
          await tester.pump();
          expect(position.pixels, 0);
          final resizeCountBeforeWindowEvent =
              monkeyMuxService.resizeTerminalCalls.length;
          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          monkeyMuxService.focusClientChangedValue = false;
          final paintCountBeforeLinkTap =
              terminalViewState.terminalPaintCount ?? 0;
          terminalView.onLinkTapDown?.call(
            TapDownDetails(),
            const CellOffset(0, 0),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));
          expect(monkeyMuxService.focusClientCalls, hasLength(1));
          expect(monkeyMuxService.focusClientCalls.single, (
            sessionName: sessionName,
            columns: session.terminal!.viewWidth,
            rows: session.terminal!.viewHeight,
          ));
          expect(terminalViewState.terminalPaintCount, paintCountBeforeLinkTap);

          monkeyMuxService.focusClientChangedValue = true;
          final gesture = await tester.startGesture(
            tester.getCenter(find.byType(MonkeyTerminalView)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));
          // The focus-changed refresh marks the viewport for repaint from a
          // post-frame callback, so it paints on the following frame. A touch
          // down by itself no longer repaints the terminal.
          await tester.pump();
          expect(monkeyMuxService.focusClientCalls, hasLength(2));
          expect(
            terminalViewState.terminalPaintCount,
            greaterThan(paintCountBeforeLinkTap),
          );
          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .liveOutputAutoScroll,
            isFalse,
          );
          final paintCountBeforeWindowEvent =
              terminalViewState.terminalPaintCount ?? 0;

          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(activeAgentWindows),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));
          await tester.pump();

          expect(
            monkeyMuxService.resizeTerminalCalls.length,
            resizeCountBeforeWindowEvent,
          );
          expect(
            terminalViewState.terminalPaintCount,
            greaterThan(paintCountBeforeWindowEvent),
          );
          expect(position.pixels, 0);
          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .liveOutputAutoScroll,
            isTrue,
          );
          for (var row = 0; row < 120; row += 1) {
            session.terminal!.write('active row $row\r\n');
          }
          await tester.pump();
          await tester.pump();
          expect(position.pixels, position.maxScrollExtent);
          final resizeCountAfterWindowRefresh =
              monkeyMuxService.resizeTerminalCalls.length;
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          expect(
            monkeyMuxService.resizeTerminalCalls.length,
            resizeCountAfterWindowRefresh,
          );
          await gesture.up();

          final placeholder = String.fromCharCode(
            kittyGraphicsPlaceholderCodePoint,
          );
          monkeyMuxService.imageReplayFutures
            ..add(
              Future.value(
                MonkeyMuxImageReplayResult(
                  served: const {55},
                  retryableFailure: true,
                ),
              ),
            )
            ..add(
              Future.value(
                MonkeyMuxImageReplayResult(
                  served: const <int>{},
                  retryableFailure: false,
                ),
              ),
            );
          session.terminal!.write(
            '\x1b[2J\x1b[H'
            '\x1b[38;5;55m$placeholder'
            '\x1b[38;5;56m$placeholder'
            '\x1b[39m',
          );
          await tester.pump(const Duration(milliseconds: 351));
          await tester.pump();

          expect(monkeyMuxService.imageReplayCalls, hasLength(1));
          expect(
            monkeyMuxService.imageReplayCalls.first.sessionName,
            sessionName,
          );
          expect(
            monkeyMuxService.imageReplayCalls.first.imageIds,
            unorderedEquals(<int>{55, 56}),
          );
          await tester.pump(const Duration(milliseconds: 500));
          expect(monkeyMuxService.imageReplayCalls, hasLength(1));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();
          expect(monkeyMuxService.imageReplayCalls, hasLength(2));
          expect(
            monkeyMuxService.imageReplayCalls.last.imageIds,
            unorderedEquals(<int>{56}),
          );

          session.terminal!.write('ordinary output');
          await tester.pump(const Duration(milliseconds: 500));
          expect(
            monkeyMuxService.imageReplayCalls,
            hasLength(2),
            reason: 'explicitly non-retryable misses stay suppressed',
          );

          monkeyMuxService.imageReplayFutures.addAll(
            List<Future<MonkeyMuxImageReplayResult>>.generate(
              4,
              (_) => Future.value(
                MonkeyMuxImageReplayResult(
                  served: const <int>{},
                  retryableFailure: true,
                ),
              ),
            ),
          );
          session.terminal!.write(
            '\x1b[2J\x1b[H\x1b[38;5;57m$placeholder\x1b[39m',
          );
          await tester.pump(const Duration(milliseconds: 351));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 751));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 1501));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 2251));
          await tester.pump();
          expect(
            monkeyMuxService.imageReplayCalls.where(
              (call) => call.imageIds.contains(57),
            ),
            hasLength(4),
          );
          await tester.pump(const Duration(seconds: 5));
          expect(
            monkeyMuxService.imageReplayCalls.where(
              (call) => call.imageIds.contains(57),
            ),
            hasLength(4),
            reason: 'transient image retries stop after the bounded budget',
          );

          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(initialWindows),
          );
          await tester.pump();
          final staleResult = Completer<MonkeyMuxImageReplayResult>();
          monkeyMuxService.imageReplayFutures
            ..add(staleResult.future)
            ..add(
              Future.value(
                MonkeyMuxImageReplayResult(
                  served: const <int>{},
                  retryableFailure: false,
                ),
              ),
            );
          session.terminal!.write(
            '\x1b[2J\x1b[H\x1b[38;5;58m$placeholder\x1b[39m',
          );
          expect(
            session.terminal!.unresolvedPlaceholderImageIds(),
            contains(58),
          );
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();
          expect(monkeyMuxService.imageReplayCalls.last.imageIds, <int>{58});

          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(activeAgentWindows),
          );
          await tester.pump();
          session.terminal!.write(
            '\x1b[2J\x1b[H\x1b[38;5;59m$placeholder\x1b[39m',
          );
          staleResult.complete(
            MonkeyMuxImageReplayResult(
              served: const <int>{},
              retryableFailure: true,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 351));
          await tester.pump();
          expect(monkeyMuxService.imageReplayCalls.last.imageIds, <int>{
            59,
          }, reason: 'a stale window result cannot mutate the new visit');

          // An agent CLI animating a spinner repaints every ~100 ms and never
          // settles. The trailing debounce must still fire within the max wait
          // instead of being re-armed on every frame while the image stays blank.
          muxFixture.windowEvents.add(
            const TmuxWindowListEvent(initialWindows),
          );
          await tester.pump();
          monkeyMuxService.imageReplayFutures.add(
            Future.value(
              MonkeyMuxImageReplayResult(
                served: const {60},
                retryableFailure: false,
              ),
            ),
          );
          final callsBeforeSpinner = monkeyMuxService.imageReplayCalls.length;
          session.terminal!.write(
            '\x1b[2J\x1b[H\x1b[38;5;60m$placeholder\x1b[39m',
          );
          for (var frame = 0; frame < 14; frame += 1) {
            await tester.pump(const Duration(milliseconds: 100));
            session.terminal!.write('\x1b[s\x1b[10;1Hworking $frame\x1b[u');
          }
          expect(
            monkeyMuxService.imageReplayCalls.length,
            callsBeforeSpinner,
            reason: 'continuous output still debounces within the max wait',
          );
          await tester.pump(const Duration(milliseconds: 100));
          session.terminal!.write('\x1b[s\x1b[10;1Hworking 14\x1b[u');
          await tester.pump(const Duration(milliseconds: 100));
          session.terminal!.write('\x1b[s\x1b[10;1Hworking 15\x1b[u');
          await tester.pump();
          expect(
            monkeyMuxService.imageReplayCalls.length,
            callsBeforeSpinner + 1,
            reason: 'the max wait bounds how long output can postpone the scan',
          );
          expect(monkeyMuxService.imageReplayCalls.last.imageIds, <int>{60});
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('disconnects when MonkeyMux reports no remaining windows', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        final windowEvents = StreamController<TmuxWindowChangeEvent>();
        final activeSessions = _TestActiveSessionsNotifier(session);
        addTearDown(windowEvents.close);
        const sessionName = 'work';
        const initialWindows = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
        ];
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        when(() => tmuxService.clearCache(session.connectionId))
            .thenAnswer((_) async {});
        when(() => monkeyMuxService.clearCache(session.connectionId))
            .thenAnswer((_) async {});
        when(
          () => monkeyMuxService.hasForegroundClientOrThrow(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => true);
        when(
          () => monkeyMuxService.listWindows(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => initialWindows);
        when(
          () => monkeyMuxService.watchWindowChanges(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) => windowEvents.stream);
        when(
          () => monkeyMuxService.currentPaneContext(
            session,
            sessionName,
            priority: any(named: 'priority'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => null);
        when(
          () => monkeyMuxService.refreshTerminalTheme(
            session,
            sessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
            forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
          ),
        ).thenAnswer((_) async {});

        await tester.pumpWidget(
          buildScreen(
            activeSessions: activeSessions,
            overrides: [
              tmuxServiceProvider.overrideWithValue(tmuxService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            ],
            child: MaterialApp(
              initialRoute: '/terminal',
              routes: {
                '/': (_) => const SizedBox.shrink(),
                '/terminal': (_) => TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                ),
              },
            ),
          ),
        );

        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('monkeymux-handle-icon')),
          findsOneWidget,
        );
        verify(
          () => monkeyMuxService.watchWindowChanges(
            session,
            sessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).called(1);

        windowEvents.add(const TmuxWindowListEvent(<TmuxWindow>[]));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(activeSessions.disconnectedConnectionIds, [
          session.connectionId,
        ]);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'disconnects when a reindexed final MonkeyMux close shuts control',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final activeSessions = _TestActiveSessionsNotifier(session);
          addTearDown(windowEvents.close);
          const sessionName = 'work';
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
            TmuxWindow(index: 1, name: 'logs', isActive: false, id: '@1'),
          ];
          var currentWindows = initialWindows;
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => true);
          when(
            () => monkeyMuxService.listWindows(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => currentWindows);
          when(
            () => monkeyMuxService.watchWindowChanges(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.killWindow(
              session,
              sessionName,
              1,
              windowId: '@1',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenThrow(
            const MonkeyMuxInstallException(
              'MonkeyMux control channel closed.',
            ),
          );

          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
              child: MaterialApp(
                initialRoute: '/terminal',
                routes: {
                  '/': (_) => const SizedBox.shrink(),
                  '/terminal': (_) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                  ),
                },
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final closeWindowButton = find.byWidgetPredicate(
            (widget) =>
                widget is IconButton && widget.tooltip == 'Close window',
          );
          expect(closeWindowButton, findsNWidgets(2));
          await tester.tap(closeWindowButton.last);
          await _settle(tester);
          expect(find.text('Close window?'), findsOneWidget);
          currentWindows = const [
            TmuxWindow(index: 0, name: 'logs', isActive: true, id: '@1'),
          ];
          windowEvents.add(TmuxWindowListEvent(currentWindows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(activeSessions.disconnectedConnectionIds, [
            session.connectionId,
          ]);
          expect(
            find.text('tmux action failed. Check the session and try again.'),
            findsNothing,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'closing the last window offers to remove its worktree before the '
        'session ends',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final activeSessions = _TestActiveSessionsNotifier(session);
          addTearDown(windowEvents.close);
          const sessionName = 'work';
          final worktree = AgentWorktreeRecord(
            hostId: host.id,
            repository: '/work/project',
            path: '/work/project.worktrees/agent',
            branch: 'agent/claude-1',
            baseCommit: 'abc',
            createdAt: DateTime.utc(2026),
          );
          final registry = MemoryAgentWorktreeRegistry()..records.add(worktree);
          final worktrees = FakeAgentWorktreeService();
          const windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              name: 'claude',
              isActive: true,
              id: '@0',
              currentPath: '/work/project.worktrees/agent',
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => true);
          when(
            () => monkeyMuxService.listWindows(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.watchWindowChanges(
              session,
              sessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.killWindow(
              session,
              sessionName,
              0,
              windowId: '@0',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {
            // Like the server: the empty window list arrives before the close
            // is answered, and the window bar treats it as the session's end.
            windowEvents.add(const TmuxWindowListEvent(<TmuxWindow>[]));
            await Future<void>.delayed(const Duration(milliseconds: 20));
          });

          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                agentWorktreeRegistryProvider.overrideWithValue(registry),
                agentWorktreeServiceProvider.overrideWithValue(worktrees),
              ],
              child: MaterialApp(
                initialRoute: '/terminal',
                routes: {
                  '/': (_) => const SizedBox.shrink(),
                  '/terminal': (_) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                  ),
                },
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final closeWindowButton = find.byWidgetPredicate(
            (widget) =>
                widget is IconButton && widget.tooltip == 'Close window',
          );
          await tester.tap(closeWindowButton);
          await _settle(tester);
          await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.text('Remove worktree?'), findsOneWidget);
          expect(activeSessions.disconnectedConnectionIds, isEmpty);
          // The hold is shared, so the home badge beneath a terminal opened
          // from Connections waits for it too.
          final holds = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          ).read(muxSessionEndHoldsProvider);
          expect(holds.isHeld(session.connectionId), isTrue);

          await tester.tap(find.byKey(agentWorktreeRemoveButtonKey));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(holds.isHeld(session.connectionId), isFalse);
          expect(worktrees.removed, [worktree]);
          expect(registry.records, isEmpty);
          expect(activeSessions.disconnectedConnectionIds, [
            session.connectionId,
          ]);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'does not leak outer tmux focus to a bare shell after detach',
        (tester) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService);
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 75));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          // A detached shell must not receive synthetic TUI focus or theme reports.
          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, isNot(contains('\x1b[O')));
          expect(writtenShellText, isNot(contains('\x1b[I')));
          expect(writtenShellText, isNot(contains('\x1b[?997;1n')));
          expect(writtenShellText, isNot(contains('\x1b]10;')));
          expect(writtenShellText, isNot(contains('\x1b]11;')));
          expect(writtenShellText, isNot(contains('\x1b]4;')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'preserves outer focus after coalesced tmux window refreshes',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final refreshCompleters = <Completer<void>>[];
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@8', name: 'shell', isActive: true),
            TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: false),
          ];

          addTearDown(windowEvents.close);
          // Real tmux clients enable focus tracking + alt buffer on attach;
          // the outer focus gate skips focus sends to a bare shell, so simulate
          // those signals on the session terminal before the screen pumps.
          session.terminal!.write('\x1b[?1004h');
          host = _buildHost(
            id: host.id,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) {
            final completer = Completer<void>();
            refreshCompleters.add(completer);
            return completer.future;
          });

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  initialTmuxSessionName: tmuxSessionName,
                ),
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          shellWrites.clear();

          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: true),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          await tester.pump();
          expect(refreshCompleters, hasLength(1));

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 75));
          await tester.pump();

          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(index: 0, id: '@8', name: 'shell', isActive: true),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
          await tester.pump();

          refreshCompleters.first.complete();
          await tester.pump();
          await tester.pump();
          expect(refreshCompleters, hasLength(2));

          refreshCompleters[1].complete();
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1b[O'));
          expect(writtenShellText, contains('\x1b[I'));
          expect(writtenShellText, isNot(contains('\x1b[?997;')));
          expect(writtenShellText, isNot(contains('\x1b]10;')));
          expect(writtenShellText, isNot(contains('\x1b]11;')));
          expect(writtenShellText, isNot(contains('\x1b]4;')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'does not send stale outer focus after superseded tmux theme refresh',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final refreshCompleters = <Completer<void>>[];
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@8', name: 'shell', isActive: true),
            TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: false),
          ];

          // Real tmux clients enable focus tracking + alt buffer on attach;
          // the outer focus gate skips focus sends to a bare shell, so simulate
          // those signals on the session terminal before the screen pumps.
          session.terminal!.write('\x1b[?1004h');
          host = _buildHost(
            id: host.id,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) {
            final completer = Completer<void>();
            refreshCompleters.add(completer);
            return completer.future;
          });

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  initialTmuxSessionName: tmuxSessionName,
                ),
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          shellWrites.clear();

          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.dark);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 75));
          await tester.pump();

          expect(refreshCompleters, hasLength(1));

          await container
              .read(themeModeNotifierProvider.notifier)
              .setThemeMode(ThemeMode.light);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 75));
          await tester.pump();

          refreshCompleters.first.complete();
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));

          expect(refreshCompleters, hasLength(2));
          expect(
            utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(growable: false),
            ),
            isEmpty,
          );

          refreshCompleters[1].complete();
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));

          expect(
            utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(growable: false),
            ),
            contains('\x1b[O'),
          );
          expect(
            utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(growable: false),
            ),
            contains('\x1b[I'),
          );
          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, isNot(contains('\x1b[?997;')));
          expect(writtenShellText, isNot(contains('\x1b]10;')));
          expect(writtenShellText, isNot(contains('\x1b]11;')));
          expect(writtenShellText, isNot(contains('\x1b]4;')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'mobile terminal paints cursor from the terminal input focus node',
        (tester) async {
          await pumpScreen(tester);

          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );

          expect(terminalView.cursorFocusNode, isNotNull);
          expect(terminalView.focusNode, same(terminalView.cursorFocusNode));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a Return held when the screen closes still reaches the shell',
        (tester) async {
          await pumpScreen(tester);
          await tester.pump();
          shellWrites.clear();

          final terminal = session.terminal!..textInput('hi?');
          sendTerminalEnterInput(
            terminal,
            shiftActive: false,
            altActive: false,
            ctrlActive: false,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          expect(shellWrites.map(String.fromCharCodes).join(), 'hi?');

          await tester.pump(TerminalEnterPacer.defaultGap);
          expect(shellWrites.map(String.fromCharCodes).join(), 'hi?\r');
        },
      );

      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        testWidgets(
          'shell completion tap discards stale IME text on ${platform.name}',
          (tester) async {
            debugSetModifierChordClock(tester.binding.clock.now);
            addTearDown(() => debugSetModifierChordClock(null));
            final completionService = _TestShellCompletionService(
              cachedSuggestions: const [
                ShellCompletionSuggestion(
                  label: 'checkout',
                  replacement: 'checkout',
                  replacementStart: 4,
                  replacementEnd: 6,
                  kind: ShellCompletionSuggestionKind.history,
                  commitSuffix: ' ',
                ),
              ],
            );
            session.terminal!.write('root@host ~ % git c');
            await pumpScreen(tester, shellCompletionService: completionService);
            tester.testTextInput.updateEditingValue(
              _editingValue('h', selectionOffset: 1),
            );
            await tester.pump();
            await tester.pump();
            expect(find.text('checkout'), findsOneWidget);
            shellWrites.clear();
            await tester.tap(find.text('checkout'));
            await tester.pump();
            tester.testTextInput.updateEditingValue(
              _editingValue('h', selectionOffset: 1),
            );
            await tester.pump();
            await tester.testTextInput.receiveAction(TextInputAction.done);
            // The Return follows the text it came with after the pacer's gap.
            await tester.pump(TerminalEnterPacer.defaultGap);
            expect(
              shellWrites.map(String.fromCharCodes).join(),
              '\x7f\x7fcheckout \r',
            );
          },
          variant: TargetPlatformVariant.only(platform),
        );
        testWidgets(
          'shell completion preserves a matching fresh argument on ${platform.name}',
          (tester) async {
            var fakeNow = DateTime(2026);
            debugSetModifierChordClock(() => fakeNow);
            addTearDown(() => debugSetModifierChordClock(null));
            final completionService = _TestShellCompletionService(
              cachedSuggestions: const [
                ShellCompletionSuggestion(
                  label: 'checkout',
                  replacement: 'checkout',
                  replacementStart: 4,
                  replacementEnd: 6,
                  kind: ShellCompletionSuggestionKind.history,
                  commitSuffix: ' ',
                ),
              ],
            );
            session.terminal!.write('root@host ~ % git c');
            await pumpScreen(tester, shellCompletionService: completionService);
            tester.testTextInput.updateEditingValue(
              _editingValue('h', selectionOffset: 1),
            );
            await tester.pump();
            await tester.pump();
            shellWrites.clear();
            await tester.tap(find.text('checkout'));
            fakeNow = fakeNow.add(const Duration(milliseconds: 500));
            await tester.pump(const Duration(milliseconds: 500));
            final client = tester.state(
              find.byType(TerminalTextInputHandler),
            ) as TextInputClient;
            for (final text in ['h', 'ho', 'hot', 'hotf', 'hotfi', 'hotfix']) {
              tester.testTextInput.updateEditingValue(
                _editingValue(text, selectionOffset: text.length),
              );
              await tester.pump();
              expect(
                client.currentTextEditingValue!.text,
                '$_deleteDetectionMarker$text',
              );
            }
            await tester.testTextInput.receiveAction(TextInputAction.done);
            // The Return follows the text it came with after the pacer's gap.
            await tester.pump(TerminalEnterPacer.defaultGap);
            expect(
              shellWrites.map(String.fromCharCodes).join(),
              '\x7f\x7fcheckout hotfix\r',
            );
          },
          variant: TargetPlatformVariant.only(platform),
        );
      }
    }

    FakeGitWorkingTreeService workingTreeService(String root) =>
        FakeGitWorkingTreeService(
          snapshots: [
            GitWorkingTreeSnapshot(
              state: GitWorkingTreeState.ready,
              refreshedAt: DateTime(2026, 10, 9, 9),
              repositoryRoot: root,
              files: const [
                GitChangedFile(
                  path: 'lib/a.dart',
                  group: GitChangeGroup.unstaged,
                  kind: GitChangeKind.modified,
                ),
              ],
            ),
          ],
          diffs: {
            'lib/a.dart': GitFileDiff(
              headerLines: const [],
              hunks: [
                GitDiffHunk(
                  header: '@@ -1 +1 @@',
                  lines: const ['-old', '+new'],
                ),
              ],
              binary: false,
              truncated: false,
            ),
          },
        );

    final askAgent = findTooltip('Ask the agent about this hunk');

    String pastedText() =>
        utf8.decode(shellWrites.expand((write) => write).toList());

    if (partIndex == 1) {
      testWidgets(
        'the overflow menu opens working tree changes and pastes a hunk',
        (tester) async {
          const workingDirectory = '/Users/tester/project';
          final service = workingTreeService(workingDirectory);
          await pumpScreen(
            tester,
            overrides: [
              gitWorkingTreeServiceFactoryProvider.overrideWithValue(
                (_) => service,
              ),
            ],
          );
          shellStdoutController.add(
            Uint8List.fromList(
              utf8.encode(
                '\u001b]7;file://remote.example.com$workingDirectory\u0007',
              ),
            ),
          );
          await _settle(tester);

          // A feature view, next to Port Forwards rather than in Options.
          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Working tree changes'));
          await _settle(tester);
          expect(find.text('Working tree changes'), findsOneWidget);
          expect(service.statusDirectories, [workingDirectory]);

          await tester.tap(find.text('a.dart'));
          await _settle(tester);
          shellWrites.clear();
          await tester.tap(askAgent);
          await _settle(tester);

          // A multi-line prompt at a shell goes through the paste review.
          expect(find.text('Review prompt paste'), findsOneWidget);
          expect(shellWrites, isEmpty);
          await tester.tap(find.text('Paste anyway'));
          await _settle(tester);

          expect(pastedText(), contains('About this hunk in lib/a.dart'));
          expect(pastedText(), contains('-old'));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'a hunk for a running program that is not an agent is reviewed',
        (tester) async {
          const workingDirectory = '/Users/tester/project';
          final service = workingTreeService(workingDirectory);
          await pumpScreen(
            tester,
            overrides: [
              gitWorkingTreeServiceFactoryProvider.overrideWithValue(
                (_) => service,
              ),
            ],
          );
          shellStdoutController.add(
            Uint8List.fromList(
              utf8.encode(
                '\u001b]7;file://remote.example.com$workingDirectory\u0007',
              ),
            ),
          );
          await _settle(tester);
          // psql, a REPL or a nested shell: no shell prompt and no agent, and
          // a line break without bracketed paste runs a line.
          session.terminal!.write('\u001b]133;C\u0007');
          await tester.pump();
          expect(session.shellStatus, TerminalShellStatus.runningCommand);

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Working tree changes'));
          await _settle(tester);
          await tester.tap(find.text('a.dart'));
          await _settle(tester);
          shellWrites.clear();
          await tester.tap(askAgent);
          await _settle(tester);

          expect(find.text('Review prompt paste'), findsOneWidget);
          expect(shellWrites, isEmpty);
          await tester.tap(find.text('Cancel'));
          await _settle(tester);
          expect(pastedText(), isNot(contains('About this hunk')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      group('working tree changes in a MonkeyMux window', () {
        const sessionName = 'work';
        const shellActive = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: true, id: '@0'),
          TmuxWindow(index: 1, name: 'build', isActive: false, id: '@1'),
        ];
        const buildActive = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: false, id: '@0'),
          TmuxWindow(index: 1, name: 'build', isActive: true, id: '@1'),
        ];

        Future<TerminalScreenMuxFixture> pumpMux(
          WidgetTester tester, {
          required FakeGitWorkingTreeService service,
          required Future<TmuxPaneContext?> Function() paneContext,
        }) async {
          final monkeyMuxService = _MockMonkeyMuxService();
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final muxFixture =
              createMuxFixture(
                  _MockTmuxService(),
                  monkeyMuxService,
                  sessionName,
                )
                ..stubPrefetch()
                ..stubForegroundClient()
                ..stubWindows(() => shellActive)
                ..stubWindowEvents()
                ..stubThemeRefresh();
          when(
            () => monkeyMuxService.currentPaneContext(
              session,
              sessionName,
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => paneContext());
          await muxFixture.pump(
            tester,
            overrides: [
              gitWorkingTreeServiceFactoryProvider.overrideWithValue(
                (_) => service,
              ),
            ],
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          return muxFixture;
        }

        Future<void> settle(WidgetTester tester) async {
          for (var i = 0; i < 3; i++) {
            await tester.pump(const Duration(milliseconds: 200));
          }
        }

        testWidgets('drops the hunk when the active window changed meanwhile', (
          tester,
        ) async {
          final service = workingTreeService('/srv/project');
          final muxFixture = await pumpMux(
            tester,
            service: service,
            paneContext: () async =>
                const TmuxPaneContext(currentPath: '/srv/project'),
          );

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Working tree changes'));
          await settle(tester);
          expect(service.statusDirectories, ['/srv/project']);
          await tester.tap(find.text('a.dart'));
          await settle(tester);

          // Another client switches windows while the sheet is open.
          muxFixture.windowEvents.add(const TmuxWindowListEvent(buildActive));
          await settle(tester);
          shellWrites.clear();
          await tester.tap(askAgent);
          await settle(tester);

          expect(
            find.text(
              'The window changed while the sheet was open, so the prompt '
              'was not sent.',
            ),
            findsOneWidget,
          );
          expect(find.text('Review prompt paste'), findsNothing);
          expect(pastedText(), isNot(contains('About this hunk')));
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));

        testWidgets(
          'opens on the last known directory when the pane lookup fails',
          (tester) async {
            final service = workingTreeService('/srv/fallback');
            await pumpMux(
              tester,
              service: service,
              paneContext: () async =>
                  throw Exception('MonkeyMux control command timed out'),
            );
            session.terminal!.write(
              '\u001b]7;file://remote.example.com/srv/fallback\u0007',
            );
            await tester.pump();

            await openTerminalOverflowMenu(tester);
            await tester.tap(terminalMenuItemButton('Working tree changes'));
            await settle(tester);

            expect(tester.takeException(), isNull);
            expect(find.text('Working tree changes'), findsOneWidget);
            expect(service.statusDirectories, ['/srv/fallback']);
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      });

      testWidgets('overflow menu toggles shell completion popups', (
        tester,
      ) async {
        await pumpScreen(tester);

        await openTerminalOverflowSubmenu(tester, 'Options');

        final menuItem = terminalCheckboxMenuButton('Shell completion popups');
        expect(menuItem, findsOneWidget);
        expect(tester.widget<CheckboxMenuButton>(menuItem).value, isTrue);

        await tester.tap(menuItem);
        await _settle(tester);

        expect(
          await SettingsService(db)
              .getBool(SettingKeys.shellCompletions, defaultValue: true),
          isFalse,
        );
      });

      for (final (backend, refreshFails) in [
        (RemoteMuxBackend.tmux, false),
        (RemoteMuxBackend.monkeyMux, false),
        (RemoteMuxBackend.tmux, true),
      ]) {
        testWidgets(
          'shell completion uses the active $backend pane, refresh fails $refreshFails',
          (tester) async {
            const sessionName = 'work';
            final sftp = _MockSftpClient();
            when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
            when(() => sftp.absolute('.'))
                .thenAnswer((_) async => '/home/test');
            when(() => sftp.stat(any()))
                .thenAnswer((_) async => SftpFileAttrs());
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            final completionService = _TestShellCompletionService(
              cachedSuggestions: [
                if (refreshFails)
                  const ShellCompletionSuggestion(
                    label: 'checkout',
                    replacement: 'checkout',
                    replacementStart: 4,
                    replacementEnd: 6,
                    kind: ShellCompletionSuggestionKind.history,
                    commitSuffix: ' ',
                  ),
              ],
            );
            final windows = [
              TmuxWindow(
                index: 0,
                id: '@8',
                name: 'shell',
                isActive: true,
                currentCommand: 'zsh',
                currentPath: refreshFails ? null : '/old',
              ),
            ];
            host = _buildHost(
              id: host.id,
              tmuxSessionName: sessionName,
              remoteMuxBackend: backend,
            );
            if (refreshFails) {
              session.terminal!
                ..write('\x1b[?1004h')
                ..write('root@host ~ % git c');
            } else {
              session
                ..remoteMuxBackend = backend
                ..remoteMuxSessionName = sessionName;
            }
            final fixture =
                createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                  ..stubPrefetch()
                  ..stubForegroundClient()
                  ..stubWindows(() => windows)
                  ..stubWindowEvents()
                  ..stubThemeRefresh();
            stubTmuxWindows(
              tmuxService,
              sessionName,
              windows,
              events: refreshFails ? fixture.windowEvents.stream : null,
            );
            when(() => tmuxService.foregroundSessionNameOrThrow(session))
                .thenAnswer((_) async => sessionName);
            when(() => tmuxService.detectInstalledAgentTools(session))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            for (final (service, path, shell)
                in <(RemoteMultiplexerService, String, String)>[
                  (tmuxService, '/tmux', 'zsh'),
                  (monkeyMuxService, '/monkeymux', 'bash'),
                ]) {
              final stub = when(
                () => service.currentPaneContext(
                  session,
                  sessionName,
                  priority: any(named: 'priority'),
                  extraFlags: any(named: 'extraFlags'),
                ),
              );
              if (refreshFails) {
                stub.thenThrow(Exception('tmux context unavailable'));
              } else {
                stub.thenAnswer(
                  (_) async =>
                      TmuxPaneContext(currentPath: path, currentCommand: shell),
                );
              }
            }
            await pumpScreen(
              tester,
              tmuxService: tmuxService,
              monkeyMuxService: monkeyMuxService,
              shellCompletionService: completionService,
            );
            await tester.pump(const Duration(milliseconds: 100));
            if (!refreshFails) session.terminal!.write('root@host ~ % git c');
            session.terminal!.textInput('h');
            await tester.pump();
            if (refreshFails) {
              await tester.pump();
              expect(completionService.cachedInvocations, isNotEmpty);
              expect(
                completionService.cachedInvocations.map((call) => call.token),
                contains('ch'),
              );
              expect(find.text('checkout'), findsOneWidget);
            }
            await tester.pump(const Duration(milliseconds: 250));
            await tester.pump();
            if (refreshFails) {
              expect(find.text('checkout'), findsOneWidget);
              expect(completionService.completeInvocations, isEmpty);
            } else {
              expect(completionService.completeInvocations, isNotEmpty);
              expect(
                completionService.completeInvocations.map(
                  (call) => (call.workingDirectory, call.shellCommand),
                ),
                everyElement(
                  backend == RemoteMuxBackend.tmux
                      ? ('/tmux', 'zsh')
                      : ('/monkeymux', 'bash'),
                ),
              );
            }
            final inactive = <RemoteMultiplexerService>[
              tmuxService,
              monkeyMuxService,
            ][backend == RemoteMuxBackend.monkeyMux ? 0 : 1];
            verifyNever(
              () => inactive.currentPaneContext(
                any(),
                any(),
                priority: any(named: 'priority'),
                extraFlags: any(named: 'extraFlags'),
              ),
            );
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets(
        'keeps suggestions visible while refreshing the latest typed prefix',
        (tester) async {
          final completionService = _TestShellCompletionService(
            cachedSuggestions: const <ShellCompletionSuggestion>[
              ShellCompletionSuggestion(
                label: 'checkout',
                replacement: 'checkout',
                replacementStart: 4,
                replacementEnd: 6,
                kind: ShellCompletionSuggestionKind.history,
                commitSuffix: ' ',
              ),
            ],
            completionSuggestions:
                const <String, List<ShellCompletionSuggestion>>{
                  'che': <ShellCompletionSuggestion>[
                    ShellCompletionSuggestion(
                      label: 'cherry-pick',
                      replacement: 'cherry-pick',
                      replacementStart: 4,
                      replacementEnd: 7,
                      kind: ShellCompletionSuggestionKind.history,
                      commitSuffix: ' ',
                    ),
                  ],
                },
          );

          session.terminal!.write('root@host ~ % git c');
          await pumpScreen(tester, shellCompletionService: completionService);

          session.terminal!.textInput('h');
          await tester.pump();
          await tester.pump();

          expect(find.text('checkout'), findsOneWidget);

          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();

          expect(
            completionService.completeInvocations.map(
              (invocation) => invocation.token,
            ),
            ['ch'],
          );
          expect(find.text('checkout'), findsOneWidget);

          session.terminal!.textInput('e');
          await tester.pump();

          // Keep the still-valid cached row visible while the latest prefix is
          // debounced and resolved instead of flashing the popup away.
          expect(find.text('checkout'), findsOneWidget);

          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();

          expect(
            completionService.completeInvocations.map(
              (invocation) => invocation.token,
            ),
            ['ch', 'che'],
          );
          expect(find.text('checkout'), findsNothing);
          expect(find.text('cherry-pick'), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      // Ctrl+U used to leave the popup over the cleared prompt, and, when it
      // came before the shell echoed the last key, the typed prefix behind in
      // the optimistic snapshot, so every later request completed a line nobody
      // typed ("git chls ~/b"), also when the next keys came before the shell
      // redrew the cleared line. A popup opened again after being hidden also
      // stayed empty until something else rebuilt the screen.
      for (final (echoedFirst, typedBeforeRedraw) in [
        (true, false),
        (false, false),
        (true, true),
      ]) {
        testWidgets('completes the new line after Ctrl+U clears the old one, '
            'echoed first: $echoedFirst, '
            'typed before the redraw: $typedBeforeRedraw', (tester) async {
          final completionService = _TestShellCompletionService(
            cachedSuggestions: const <ShellCompletionSuggestion>[
              ShellCompletionSuggestion(
                label: 'checkout',
                replacement: 'checkout',
                replacementStart: 4,
                replacementEnd: 6,
                kind: ShellCompletionSuggestionKind.history,
                commitSuffix: ' ',
              ),
            ],
            completionSuggestions:
                const <String, List<ShellCompletionSuggestion>>{
                  '~/b': <ShellCompletionSuggestion>[
                    ShellCompletionSuggestion(
                      label: '~/bin/',
                      replacement: '~/bin/',
                      replacementStart: 3,
                      replacementEnd: 6,
                      kind: ShellCompletionSuggestionKind.directory,
                    ),
                  ],
                },
          );

          session.terminal!.write('root@host ~ % git c');
          await pumpScreen(tester, shellCompletionService: completionService);
          session.terminal!.textInput('h');
          await tester.pump();
          await tester.pump();
          if (echoedFirst) {
            session.terminal!.write('h');
            await tester.pump();
          }
          expect(find.text('checkout'), findsOneWidget);

          // Ctrl+U, then the shell redraws the empty prompt, before or after
          // the next keys arrive (and echoes those).
          session.terminal!.textInput('\x15');
          await tester.pump();
          if (!typedBeforeRedraw) {
            session.terminal!.write('\rroot@host ~ % \x1b[K');
            await tester.pump();
            expect(find.text('checkout'), findsNothing);
          }

          for (final character in 'ls ~/b'.split('')) {
            session.terminal!.textInput(character);
            await tester.pump();
          }
          if (typedBeforeRedraw) {
            session.terminal!.write('\rroot@host ~ % \x1b[Kls ~/b');
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();

          expect(
            completionService.completeInvocations.last.commandLine,
            'ls ~/b',
          );
          expect(find.text('~/bin/'), findsOneWidget);
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      // The keyboard can commit the end of a quickly typed or autocorrected word
      // as a paste, which completion used to ignore.
      testWidgets('completes after the keyboard commits text as a paste', (
        tester,
      ) async {
        final completionService = _TestShellCompletionService(
          cachedSuggestions: const <ShellCompletionSuggestion>[],
          completionSuggestions:
              const <String, List<ShellCompletionSuggestion>>{
                'sta': <ShellCompletionSuggestion>[
                  ShellCompletionSuggestion(
                    label: 'status',
                    replacement: 'status',
                    replacementStart: 4,
                    replacementEnd: 7,
                    kind: ShellCompletionSuggestionKind.command,
                    commitSuffix: ' ',
                  ),
                ],
              },
        );

        session.terminal!.write('\x1b[?2004hroot@host ~ % git s');
        await pumpScreen(tester, shellCompletionService: completionService);
        session.terminal!.paste('ta');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();

        expect(
          completionService.completeInvocations.map((call) => call.commandLine),
          contains('git sta'),
        );
        expect(find.text('status'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      // Input notifies listeners before the shell echoes it, so a Backspace
      // followed by a key used to look like a line that stopped leading into
      // the snapshot, which was dropped and seeded again from "cat ab".
      testWidgets('completes edits typed before their echo', (tester) async {
        final completionService = _TestShellCompletionService(
          cachedSuggestions: const <ShellCompletionSuggestion>[],
        );

        session.terminal!.write('root@host ~ % cat ab');
        await pumpScreen(tester, shellCompletionService: completionService);
        session.terminal!.keyInput(TerminalKey.backspace);
        await tester.pump();
        session.terminal!.textInput('c');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();

        expect(
          completionService.completeInvocations.map((call) => call.commandLine),
          isNot(contains('cat abc')),
        );
        expect(
          completionService.completeInvocations.last.commandLine,
          'cat ac',
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      // An echo can show more than the snapshot while a Backspace for it is
      // still pending ("git che" on the way to "git ch"), which is no reason to
      // drop the snapshot and complete the echoed line.
      testWidgets('keeps the snapshot through an echo a Backspace will undo', (
        tester,
      ) async {
        final completionService = _TestShellCompletionService(
          cachedSuggestions: const <ShellCompletionSuggestion>[],
        );

        session.terminal!.write('root@host ~ % git c');
        await pumpScreen(tester, shellCompletionService: completionService);
        session.terminal!.textInput('h');
        await tester.pump();
        session.terminal!.write('h');
        await tester.pump();
        session.terminal!.textInput('e');
        await tester.pump();
        session.terminal!.keyInput(TerminalKey.backspace);
        await tester.pump();
        session.terminal!.write('e');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        session.terminal!.write('\b \b');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();

        expect(
          completionService.completeInvocations.map((call) => call.commandLine),
          isNot(contains('git che')),
        );
        expect(
          completionService.completeInvocations.last.commandLine,
          'git ch',
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      // The shell can echo a paste in pieces; a piece is a line on the way,
      // not a sign the snapshot went stale.
      testWidgets('keeps the snapshot through a paste echoed in pieces', (
        tester,
      ) async {
        final completionService = _TestShellCompletionService(
          cachedSuggestions: const <ShellCompletionSuggestion>[],
        );

        session.terminal!.write('root@host ~ % ');
        await pumpScreen(tester, shellCompletionService: completionService);
        session.terminal!.textInput('c');
        await tester.pump();
        session.terminal!.write('c');
        await tester.pump();
        session.terminal!.textInput('at abc');
        await tester.pump();
        session.terminal!.write('at a');
        await tester.pump();
        session.terminal!.textInput('d');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();

        expect(
          completionService.completeInvocations.last.commandLine,
          'cat abcd',
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'accepting a completion sends one Backspace per replaced character',
        (tester) async {
          final completionService = _TestShellCompletionService(
            cachedSuggestions: const <ShellCompletionSuggestion>[],
            completionSuggestions:
                const <String, List<ShellCompletionSuggestion>>{
                  '\u{1F600}r': <ShellCompletionSuggestion>[
                    ShellCompletionSuggestion(
                      label: '\u{1F600}report.txt',
                      replacement: '\u{1F600}report.txt',
                      replacementStart: 4,
                      replacementEnd: 7,
                      kind: ShellCompletionSuggestionKind.file,
                      commitSuffix: ' ',
                    ),
                  ],
                },
          );

          session.terminal!.write('root@host ~ % cat \u{1F600}');
          await pumpScreen(tester, shellCompletionService: completionService);

          session.terminal!.textInput('r');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();
          expect(
            completionService.completeInvocations.map(
              (invocation) => invocation.token,
            ),
            ['\u{1F600}r'],
          );

          // Typing on filters the shown row and lays the popup out.
          session.terminal!.textInput('e');
          await tester.pump();
          shellWrites.clear();
          await tester.tap(find.text('\u{1F600}report.txt'));
          await tester.pump();

          // The emoji is two UTF-16 code units but one character to the shell;
          // a fourth Backspace would erase the space after `cat`.
          expect(
            utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
            '\x7f\x7f\x7f\u{1F600}report.txt ',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'dismisses shell completion popup when Return/Enter is pressed',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@8',
              name: 'shell',
              isActive: true,
              currentCommand: 'zsh',
            ),
          ];
          final completionService = _TestShellCompletionService(
            cachedSuggestions: const <ShellCompletionSuggestion>[
              ShellCompletionSuggestion(
                label: 'checkout',
                replacement: 'checkout',
                replacementStart: 4,
                replacementEnd: 6,
                kind: ShellCompletionSuggestionKind.history,
                commitSuffix: ' ',
              ),
            ],
          );

          addTearDown(windowEvents.close);
          session.terminal!
            ..write('\x1b[?1004h')
            ..write('root@host ~ % git c');
          host = _buildHost(
            id: host.id,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => tmuxService.currentPaneContext(
              session,
              tmuxSessionName,
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenThrow(Exception('tmux context unavailable'));

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            shellCompletionService: completionService,
          );
          await tester.pump(const Duration(milliseconds: 100));

          session.terminal!.textInput('h');
          await tester.pump();
          await tester.pump();

          expect(find.text('checkout'), findsOneWidget);

          // Hitting Return/Enter should dismiss the completion popup immediately
          session.terminal!.keyInput(TerminalKey.enter);
          await tester.pump();

          expect(find.text('checkout'), findsNothing);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('refreshes tmux theme after window state changes', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        final windowEvents = StreamController<TmuxWindowChangeEvent>();
        const tmuxSessionName = 'work';
        const windows = <TmuxWindow>[
          TmuxWindow(index: 0, id: '@8', name: 'shell', isActive: true),
          TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: false),
        ];
        var refreshCount = 0;

        addTearDown(windowEvents.close);
        // Real tmux clients enable focus tracking + alt buffer on attach;
        // the outer focus gate skips focus sends to a bare shell, so simulate
        // those signals on the session terminal before the screen pumps.
        session.terminal!.write('\x1b[?1004h');
        host = _buildHost(
          id: host.id,
          tmuxSessionName: tmuxSessionName,
          remoteMuxBackend: RemoteMuxBackend.tmux,
        );
        when(() => tmuxService.foregroundSessionNameOrThrow(session))
            .thenAnswer((_) async => tmuxSessionName);
        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);
        when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
            .thenAnswer((_) => windowEvents.stream);
        when(() => tmuxService.detectInstalledAgentTools(session))
            .thenAnswer((_) async => const <AgentLaunchTool>{});
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        when(
          () => tmuxService.refreshTerminalTheme(
            session,
            tmuxSessionName,
            any(),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async {
          refreshCount += 1;
        });
        when(
          () => tmuxService.currentPaneContext(
            session,
            tmuxSessionName,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => null);

        await tester.pumpWidget(
          buildScreen(
            overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
            child: MaterialApp(
              home: TerminalScreen(
                hostId: host.id,
                connectionId: session.connectionId,
                initialTmuxSessionName: tmuxSessionName,
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final refreshCountBeforeWindowEvent = refreshCount;
        windowEvents.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(
              index: 0,
              id: '@8',
              name: 'shell',
              isActive: true,
              paneTitle: 'codex-notes',
              lastActivityEpochSeconds: 123,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump();

        expect(refreshCount, refreshCountBeforeWindowEvent);

        shellWrites.clear();
        windowEvents.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(
              index: 0,
              id: '@8',
              name: 'shell',
              isActive: true,
              paneTitle: 'Copilot',
              lastActivityEpochSeconds: 123,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1050));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(refreshCount, greaterThan(refreshCountBeforeWindowEvent));
        final refreshCountAfterTitleAgent = refreshCount;

        shellWrites.clear();
        tester.testTextInput.updateEditingValue(
          _editingValue('background', selectionOffset: 10),
        );
        await tester.pump();
        tester.testTextInput.log.clear();

        windowEvents.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(
              index: 1,
              id: '@9',
              name: 'agent-renamed',
              isActive: false,
              currentCommand: 'vim',
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1050));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(refreshCount, greaterThan(refreshCountAfterTitleAgent));
        final backgroundClient = tester.state(
          find.byType(TerminalTextInputHandler),
        ) as TextInputClient;
        expect(
          backgroundClient.currentTextEditingValue,
          _editingValue('background', selectionOffset: 10),
        );
        expect(
          tester.testTextInput.log.where(
            (call) => call.method == 'TextInput.setEditingState',
          ),
          isEmpty,
        );
        final refreshCountAfterBackgroundWindow = refreshCount;

        shellWrites.clear();
        tester.testTextInput.updateEditingValue(
          _editingValue('stale', selectionOffset: 5),
        );
        await tester.pump();
        shellWrites.clear();
        tester.testTextInput.log.clear();

        windowEvents.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: true),
          ),
        );
        await tester.pump();
        // The tmux theme refresh is debounced by ~150ms plus the remaining
        // post-window-switch quiet period (up to 900ms). That quiet period is
        // measured against the real wall clock (DateTime.now), which does not
        // advance with tester.pump, so the effective fake-async timer lands a
        // few milliseconds short of 1050ms under load. Assert "not fired yet"
        // from well inside the window instead of 1ms before its exact edge, so
        // slow CI can't tip a knife-edge boundary.
        await tester.pump(const Duration(milliseconds: 500));

        expect(refreshCount, refreshCountAfterBackgroundWindow);

        // Pump comfortably past the full debounce window so the refresh fires.
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(refreshCount, greaterThan(refreshCountAfterBackgroundWindow));
        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(writtenShellText, contains('\x1b[O'));
        expect(writtenShellText, contains('\x1b[I'));
        expect(writtenShellText, isNot(contains('\x1b[?997;')));
        expect(writtenShellText, isNot(contains('\x1b]10;')));
        expect(writtenShellText, isNot(contains('\x1b]11;')));
        expect(writtenShellText, isNot(contains('\x1b]4;')));
        final client = tester.state(
          find.byType(TerminalTextInputHandler),
        ) as TextInputClient;
        expect(
          client.currentTextEditingValue,
          const TextEditingValue(
            text: _deleteDetectionMarker,
            selection: TextSelection.collapsed(offset: 2),
          ),
        );
        expect(
          tester.testTextInput.log.where(
            (call) => call.method == 'TextInput.setEditingState',
          ),
          isNotEmpty,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'does not refresh tmux theme for inactive window activity snapshots',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@8', name: 'shell', isActive: true),
            TmuxWindow(index: 1, id: '@9', name: 'agent', isActive: false),
          ];
          var refreshCount = 0;

          addTearDown(windowEvents.close);
          // Real tmux clients enable focus tracking + alt buffer on attach;
          // the outer focus gate skips focus sends to a bare shell, so simulate
          // those signals on the session terminal before the screen pumps.
          session.terminal!.write('\x1b[?1004h');
          host = _buildHost(id: host.id, tmuxSessionName: tmuxSessionName);
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {
            refreshCount += 1;
          });

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  initialTmuxSessionName: tmuxSessionName,
                ),
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          final refreshCountBeforeWindowEvent = refreshCount;
          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 1,
                id: '@9',
                name: 'agent',
                isActive: false,
                lastActivityEpochSeconds: 123,
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          expect(refreshCount, refreshCountBeforeWindowEvent);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'keeps a primed tmux bar visible after transient detection failure',
        (tester) async {
          final tmuxService = _MockTmuxService();
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true),
            TmuxWindow(index: 1, name: 'agent', isActive: false),
          ];
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          var foregroundSessionCalls = 0;
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async {
                foregroundSessionCalls += 1;
                if (foregroundSessionCalls == 1) {
                  throw StateError('exec channel temporarily unavailable');
                }
                return tmuxSessionName;
              });
          stubTmuxWindows(tmuxService, tmuxSessionName, windows);

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.textContaining(tmuxSessionName), findsOneWidget);
          expect(foregroundSessionCalls, greaterThanOrEqualTo(2));
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );

      testWidgets(
        'does not show a configured tmux bar before foreground confirmation',
        (tester) async {
          final tmuxService = _MockTmuxService();
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true),
            TmuxWindow(index: 1, name: 'agent', isActive: false),
          ];
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          var foregroundSessionCalls = 0;
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async {
                foregroundSessionCalls += 1;
                if (foregroundSessionCalls == 1) {
                  throw StateError('exec channel temporarily unavailable');
                }
                return null;
              });
          stubTmuxWindows(tmuxService, tmuxSessionName, windows);

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
            ),
          );

          await tester.pump();
          await tester.pump();
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);

          await tester.pump(const Duration(seconds: 12));

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);
          expect(foregroundSessionCalls, greaterThanOrEqualTo(2));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'clears an active tmux bar after the foreground terminal detaches',
        (tester) async {
          final tmuxService = _MockTmuxService();
          const tmuxSessionName = 'work';
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true),
            TmuxWindow(index: 1, name: 'agent', isActive: false),
          ];
          host = _buildHost(id: host.id, tmuxSessionName: tmuxSessionName);
          var foregroundSessionCalls = 0;
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async {
                foregroundSessionCalls += 1;
                return foregroundSessionCalls == 1 ? tmuxSessionName : null;
              });
          stubTmuxWindows(tmuxService, tmuxSessionName, windows);

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);

          await tester.pump(const Duration(seconds: 5));
          await tester.pump();

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);
          expect(foregroundSessionCalls, 2);
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );

      testWidgets(
        'initial tmux target selects stable window ID and can start expanded',
        (tester) async {
          final tmuxService = _MockTmuxService();
          const tmuxSessionName = 'alerts';
          const staleTargetWindowIndex = 2;
          const targetWindowIndex = 3;
          const targetWindowId = '@9';
          final windows = <TmuxWindow>[
            const TmuxWindow(index: 1, id: '@8', name: 'shell', isActive: true),
            const TmuxWindow(
              index: targetWindowIndex,
              id: targetWindowId,
              name: 'agent',
              isActive: false,
            ),
          ];
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(
            () => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              targetWindowIndex,
              windowId: targetWindowId,
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => tmuxService.hasForegroundClientOrThrow(
              session,
              tmuxSessionName,
            ),
          ).thenAnswer((_) async => true);
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  initialTmuxSessionName: tmuxSessionName,
                  initialTmuxWindowIndex: staleTargetWindowIndex,
                  initialTmuxWindowId: targetWindowId,
                  initiallyExpandTmuxWindows: true,
                ),
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          verify(
            () => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              targetWindowIndex,
              windowId: targetWindowId,
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).called(1);
          expect(find.text('shell'), findsOneWidget);
          expect(find.text('agent'), findsOneWidget);
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );

      for (final stale in [false, true]) {
        testWidgets(
          'a link window target applies to the attached session, stale: $stale',
          (tester) async {
            final tmuxService = _MockTmuxService();
            const tmuxSessionName = 'work';
            final linkWindowIndex = stale ? 9 : 2;
            const windows = <TmuxWindow>[
              TmuxWindow(index: 1, name: 'shell', isActive: true),
              TmuxWindow(index: 2, name: 'agent', isActive: false),
            ];
            when(() => tmuxService.foregroundSessionNameOrThrow(session))
                .thenAnswer((_) async => tmuxSessionName);
            when(() => tmuxService.listWindows(session, tmuxSessionName))
                .thenAnswer((_) async => windows);
            Future<void> selectTarget() => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              any(),
              clientImageSignatures: any(named: 'clientImageSignatures'),
            );
            when(selectTarget).thenAnswer((_) async {});
            when(
              () => tmuxService.hasForegroundClientOrThrow(
                session,
                tmuxSessionName,
              ),
            ).thenAnswer((_) async => true);
            when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            when(
              () => tmuxService.refreshTerminalTheme(
                session,
                tmuxSessionName,
                any(),
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async {});

            await tester.pumpWidget(
              buildScreen(
                overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
                child: MaterialApp(
                  home: TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                    initialTmuxWindowIndex: linkWindowIndex,
                    initialTmuxWindowRequiresVisibleSession: true,
                    openedFromLink: true,
                  ),
                ),
              ),
            );

            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 100));

            if (stale) {
              verifyNever(selectTarget);
              expect(find.text("Window 9 isn't open anymore."), findsOneWidget);
            } else {
              verify(
                () => tmuxService.selectWindow(
                  session,
                  tmuxSessionName,
                  2,
                  clientImageSignatures: any(named: 'clientImageSignatures'),
                ),
              ).called(1);
              expect(find.textContaining("isn't open anymore"), findsNothing);
            }
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      testWidgets(
        'does not type a tmux reattach command when foreground check fails',
        (tester) async {
          final tmuxService = _MockTmuxService();
          const tmuxSessionName = 'work';
          const targetWindowIndex = 1;
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'shell', isActive: true),
            TmuxWindow(index: 1, name: 'agent', isActive: false),
          ];
          when(() => tmuxService.foregroundSessionNameOrThrow(session))
              .thenAnswer((_) async => tmuxSessionName);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(
            () => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              targetWindowIndex,
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => tmuxService.hasForegroundClientOrThrow(
              session,
              tmuxSessionName,
            ),
          ).thenThrow(
            const TmuxCommandException(
              'SSH exec channel closed before tmux command completed',
            ),
          );
          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => tmuxService.refreshTerminalTheme(
              session,
              tmuxSessionName,
              any(),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  initialTmuxSessionName: tmuxSessionName,
                  initialTmuxWindowIndex: targetWindowIndex,
                ),
              ),
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          verify(
            () => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              targetWindowIndex,
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).called(1);
          verify(
            () => tmuxService.hasForegroundClientOrThrow(
              session,
              tmuxSessionName,
            ),
          ).called(1);
          final writtenText = shellWrites.map(utf8.decode).join();
          expect(writtenText, isNot(contains('tmux ')));
          expect(writtenText, isNot(contains('new-session')));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final completion in [
        'mounted',
        'close',
        'open',
        'close error',
        'open error',
      ]) {
        testWidgets(
          'notification tmux target reopens a busy shell: $completion',
          (tester) async {
            final delayedCompletion = Completer<void>();
            _LifecycleSshSession? trackedSession;
            if (completion != 'mounted') {
              trackedSession = _LifecycleSshSession(session)
                ..forcedShellStatus = TerminalShellStatus.runningCommand;
              if (completion.startsWith('close')) {
                trackedSession.pendingClose = delayedCompletion.future;
              } else {
                trackedSession
                  ..delayedOpenNumber = 2
                  ..pendingOpen = delayedCompletion.future;
              }
              session = trackedSession..getOrCreateTerminal();
            }
            final tmuxService = _MockTmuxService();
            const tmuxSessionName = 'alerts';
            const tmuxExtraFlags = '-S /tmp/alerts.sock';
            const targetWindowIndex = 3;
            const targetWindowId = '@9';
            final windows = <TmuxWindow>[
              const TmuxWindow(
                index: 1,
                id: '@8',
                name: 'shell',
                isActive: true,
              ),
              const TmuxWindow(
                index: targetWindowIndex,
                id: targetWindowId,
                name: 'agent',
                isActive: false,
              ),
            ];
            final secondShellOpen = Completer<void>();
            var shellOpenCount = 0;
            _stubTrueColorLoginShell(
              sshClient,
              shellChannel,
              onOpen: () {
                shellOpenCount += 1;
                if (shellOpenCount == 2 && !secondShellOpen.isCompleted) {
                  secondShellOpen.complete();
                }
              },
            );
            host = _buildHost(
              id: host.id,
              tmuxSessionName: tmuxSessionName,
              tmuxExtraFlags: tmuxExtraFlags,
            );
            stubTmuxWindows(
              tmuxService,
              tmuxSessionName,
              windows,
              extraFlags: tmuxExtraFlags,
            );
            Future<String?> foregroundSession() =>
                tmuxService.foregroundSessionNameOrThrow(
                  session,
                  extraFlags: tmuxExtraFlags,
                );
            when(foregroundSession).thenAnswer((_) async => tmuxSessionName);
            Future<void> selectTarget() => tmuxService.selectWindow(
              session,
              tmuxSessionName,
              targetWindowIndex,
              windowId: targetWindowId,
              extraFlags: tmuxExtraFlags,
              clientImageSignatures: any(named: 'clientImageSignatures'),
            );
            when(selectTarget).thenAnswer((_) async {});
            Future<bool> hasForeground() =>
                tmuxService.hasForegroundClientOrThrow(
                  session,
                  tmuxSessionName,
                  extraFlags: tmuxExtraFlags,
                );
            when(hasForeground).thenAnswer((_) async => false);
            session.terminal!.write('\u001b]133;C\u0007');
            expect(session.shellStatus, TerminalShellStatus.runningCommand);
            await tester.pumpWidget(
              buildScreen(
                overrides: [tmuxServiceProvider.overrideWithValue(tmuxService)],
                initialTmuxSessionName: tmuxSessionName,
                initialTmuxWindowIndex: targetWindowIndex,
                initialTmuxWindowId: targetWindowId,
                initialTmuxWindowRequiresVisibleSession: true,
              ),
            );
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(seconds: 1));
            verify(selectTarget).called(1);
            verify(hasForeground).called(1);
            verify(foregroundSession).called(1);
            if (trackedSession != null) {
              // A layout resize during an intentional reopen must not treat the
              // temporary absence of a shell as a lost SSH connection.
              clearInteractions(shellChannel);
              session.terminal!.onResize!(101, 31, 808, 496);
              await tester.pump();
              verifyNever(
                () => shellChannel.resizeTerminal(any(), any(), any(), any()),
              );
              verifyNever(() => tmuxService.clearCache(session.connectionId));
              expect(trackedSession.closeCalls, 1);
              expect(
                trackedSession.openCalls,
                completion.startsWith('close') ? 1 : 2,
              );
              await trackedSession.completeAfterDisposal(tester, () {
                if (completion.endsWith('error')) {
                  delayedCompletion.completeError(StateError('shell failed'));
                } else {
                  delayedCompletion.complete();
                }
              });
              expect(
                trackedSession.openCalls,
                completion.startsWith('close') ? 1 : 2,
              );
              // A completed close hands the old shell to the bounded graceful
              // close; let its grace timer expire so no timer outlives the test.
              await tester.pump(abandonedSshExecCloseGrace);
              return;
            }
            await tester.runAsync(() async {
              await secondShellOpen.future.timeout(const Duration(seconds: 2));
            });
            await tester.pump();
            clearInteractions(shellChannel);
            session.terminal!.onResize!(101, 31, 808, 496);
            verify(() => shellChannel.resizeTerminal(101, 31, 808, 496))
                .called(1);
            verifyNever(() => tmuxService.clearCache(session.connectionId));
            verify(
              () => tmuxService.listWindows(
                session,
                tmuxSessionName,
                extraFlags: tmuxExtraFlags,
              ),
            ).called(greaterThanOrEqualTo(1));
            expect(find.textContaining('tmux action failed'), findsNothing);
            expect(
              find.text(
                'Opening tmux alert interrupted the running shell command.',
              ),
              findsOneWidget,
            );
            expect(
              shellWrites.map(utf8.decode).join(),
              contains(tmuxSessionName),
            );
            // The abandoned login shell gets a bounded graceful close; let its
            // grace timer expire so no timer outlives the test.
            await tester.pump(abandonedSshExecCloseGrace);
          },
          variant: const TargetPlatformVariant({
            TargetPlatform.android,
            TargetPlatform.iOS,
          }),
        );
      }
    }

    if (partIndex == 2) {
      testWidgets(
        'new windows use the configured host directory without reading the active pane',
        (tester) async {
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            tmuxWorkingDirectory: '/home/demo/configured',
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('New window'));
          await _settle(tester);
          await tester.tap(find.text('Empty terminal'));
          await tester.pump();

          verify(
            () => tmuxService.createWindow(
              session,
              'work',
              workingDirectory: '/home/demo/configured',
            ),
          ).called(1);
          verifyNever(
            () => tmuxService.currentPanePath(
              session,
              'work',
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'new window completion after disposal does not read providers',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final createWindowCompleter = Completer<void>();
          await pumpTmuxScreen(tester, tmuxService);
          when(
            () => tmuxService.createWindow(
              session,
              'work',
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => createWindowCompleter.future);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('New window'));
          await _settle(tester);
          await tester.tap(find.text('Empty terminal'));
          await tester.pump();

          verify(
            () => tmuxService.createWindow(
              session,
              'work',
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).called(1);

          await tester.pumpWidget(const SizedBox.shrink());
          createWindowCompleter.complete();
          await tester.pump();
          await tester.pump();

          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'shows per-window MonkeyMux progress in expanded and collapsed bars',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'build',
              isActive: true,
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.error,
                percentage: 45,
              ),
            ),
            TmuxWindow(
              index: 1,
              id: '@2',
              name: 'tests',
              isActive: false,
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.indeterminate,
              ),
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
          );
          session.terminal!.write('\x1b]9;4;2;45\x07');
          await tester.pump(const Duration(milliseconds: 100));

          final activeCollapsed = find.byKey(
            const ValueKey('monkeymux-sidebar-progress-0'),
          );
          final inactiveCollapsed = find.byKey(
            const ValueKey('monkeymux-sidebar-progress-1'),
          );
          expect(activeCollapsed, findsOneWidget);
          expect(inactiveCollapsed, findsOneWidget);
          final collapsedButtons = <Finder>[
            find.byKey(const ValueKey('tmux-sidebar-window-0')),
            find.byKey(const ValueKey('tmux-sidebar-window-1')),
          ];
          final collapsedIndicators = <Finder>[
            activeCollapsed,
            inactiveCollapsed,
          ];
          for (var index = 0; index < collapsedIndicators.length; index++) {
            final buttonRect = tester.getRect(collapsedButtons[index]);
            final indicatorRect = tester.getRect(collapsedIndicators[index]);
            expect(indicatorRect.left, greaterThanOrEqualTo(buttonRect.left));
            expect(indicatorRect.right, lessThanOrEqualTo(buttonRect.right));
            expect(indicatorRect.top, greaterThanOrEqualTo(buttonRect.top));
            expect(indicatorRect.bottom, lessThanOrEqualTo(buttonRect.bottom));
            final indexRect = tester.getRect(
              find.byKey(ValueKey('tmux-sidebar-window-index-$index')),
            );
            expect(indicatorRect.overlaps(indexRect), isFalse);
            for (var other = 0; other < collapsedButtons.length; other++) {
              if (other != index) {
                expect(
                  indicatorRect.overlaps(
                    tester.getRect(collapsedButtons[other]),
                  ),
                  isFalse,
                );
              }
            }
          }
          expect(
            find.bySemanticsLabel('Terminal task progress, error'),
            findsOneWidget,
          );
          expect(
            tester.getSemantics(inactiveCollapsed).label,
            contains('MonkeyMux window 1: tests, progress, indeterminate'),
          );
          expect(
            tester.getSemantics(activeCollapsed).role,
            isNot(SemanticsRole.progressBar),
          );
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: activeCollapsed,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .color,
            Theme.of(tester.element(activeCollapsed)).colorScheme.error,
          );
          expect(
            tester.getSemantics(inactiveCollapsed).role,
            SemanticsRole.loadingSpinner,
          );

          await tester.drag(
            find.byKey(const ValueKey('tmux-sidebar-window-0')),
            const Offset(80, 0),
            kind: PointerDeviceKind.mouse,
            touchSlopX: 0,
          );
          await tester.pump();

          final activeExpanded = find.byKey(
            const ValueKey('monkeymux-window-progress-0'),
          );
          final inactiveExpanded = find.byKey(
            const ValueKey('monkeymux-window-progress-1'),
          );
          expect(activeExpanded, findsOneWidget);
          expect(inactiveExpanded, findsOneWidget);
          expect(
            find.bySemanticsLabel('Terminal task progress, error'),
            findsOneWidget,
          );
          expect(
            tester.getSemantics(inactiveExpanded).label,
            contains('MonkeyMux window 1: tests, progress, indeterminate'),
          );
          expect(
            tester.getSemantics(activeExpanded).role,
            isNot(SemanticsRole.progressBar),
          );
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: activeExpanded,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.45,
          );
          expect(
            tester.getSemantics(inactiveExpanded).label,
            contains('MonkeyMux window 1: tests, progress, indeterminate'),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets('terminal Pi handle follows reported provider changes', (
        tester,
      ) async {
        final usageService = _MockAgentManagementService();
        when(
          () => usageService.readUsageForTool(
            session,
            AgentLaunchTool.pi,
            shouldContinue: any(named: 'shouldContinue'),
          ),
        ).thenAnswer(
          (_) async => AgentUsage(
            status: AgentUsageStatus.available,
            checkedAt: DateTime.now(),
            windows: const [
              AgentUsageWindow(label: 'Anthropic · Weekly', usedPercent: 20),
              AgentUsageWindow(label: 'OpenAI Codex · Weekly', usedPercent: 17),
            ],
          ),
        );
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        final events = StreamController<TmuxWindowChangeEvent>.broadcast();
        addTearDown(events.close);
        TmuxWindow piWindow(String? provider, {bool active = true}) =>
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Pi',
              isActive: active,
              currentCommand: 'pi',
              agentTool: AgentLaunchTool.pi,
              agentModelProvider: provider,
            );
        host = _buildHost(
          id: host.id,
          tmuxSessionName: 'work',
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        when(() => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'))
            .thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(session, 'work'))
            .thenAnswer((_) async => [piWindow('openai-codex')]);
        when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
            .thenAnswer((_) => events.stream);
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        await pumpScreen(
          tester,
          tmuxService: tmuxService,
          monkeyMuxService: monkeyMuxService,
          agentManagementService: usageService,
        );
        await _settle(tester);
        expect(find.byType(SplitUsageRing), findsOneWidget);
        expect(
          tester
              .widget<SplitUsageRing>(find.byType(SplitUsageRing))
              .rings
              .weekly,
          83,
        );
        events.add(TmuxWindowSnapshotEvent(piWindow('anthropic')));
        await _settle(tester);
        expect(
          tester
              .widget<SplitUsageRing>(find.byType(SplitUsageRing))
              .rings
              .weekly,
          80,
        );
        for (final provider in ['custom-provider', null]) {
          events.add(TmuxWindowSnapshotEvent(piWindow(provider)));
          await _settle(tester);
          expect(find.byType(SplitUsageRing), findsNothing);
        }
        // A known provider on a background pane must not supply the active pane.
        events.add(
          TmuxWindowListEvent([
            piWindow('openai-codex', active: false),
            const TmuxWindow(
              index: 1,
              id: '@2',
              name: 'Pi',
              isActive: true,
              currentCommand: 'pi',
              agentTool: AgentLaunchTool.pi,
            ),
          ]),
        );
        await _settle(tester);
        expect(find.byType(SplitUsageRing), findsNothing);
      });

      for (final scenario in ['live', 'detached', 'untracked', 'missing']) {
        testWidgets(
          'native notification selects its exact session and clears missing focus: $scenario',
          (tester) async {
            await tester.binding.setSurfaceSize(const Size(1100, 800));
            addTearDown(() => tester.binding.setSurfaceSize(null));
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            final key = AcpSessionKey.of(
              hostId: host.id,
              providerId: AcpBuiltinProviderIds.pi,
              bridgeId: 'notification-bridge',
              acpSessionId: 'notification-session',
            );
            final siblingKey = AcpSessionKey.of(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: 'sibling-session',
            );
            final acpManager =
                FakeAcpSessionManager(
                    sessions: [
                      fakeAcpSession(key: siblingKey, providerLabel: 'Pi'),
                      if (scenario == 'live' || scenario == 'detached')
                        fakeAcpSession(
                          key: key,
                          providerLabel: 'Pi',
                          status: scenario == 'live'
                              ? AcpConnectionStatus.ready
                              : AcpConnectionStatus.detached,
                        ),
                    ],
                  )
                  ..reconnectSessionResult = AcpSessionLaunchStarted(key)
                  ..reconnectSessionState = fakeAcpSession(
                    key: key,
                    providerLabel: 'Pi',
                  )
                  ..remoteBridges = [
                    MonkeyMuxAcpBridgeMetadata(
                      id: key.bridgeId,
                      providerId: key.providerId,
                      sessionId: siblingKey.acpSessionId,
                      cwd: '/home/dev/project',
                      provider: 'Pi',
                      commandHash: 'hash',
                      state: MonkeyMuxAcpProviderState.running,
                      clientCount: 0,
                      pendingRequestCount: 0,
                      inFlightTurnCount: 0,
                      lastActivity: DateTime(2026),
                      startedAt: DateTime(2026),
                      nextSequence: 1,
                    ),
                  ];
            session
              ..activeNativeAcpSessionKey = siblingKey
              ..activeNativeAcpDisplayTitle = 'Previous chat'
              ..activeNativeAcpPreview = 'Previous preview';
            addTearDown(acpManager.dispose);
            host = _buildHost(
              id: host.id,
              tmuxSessionName: 'work',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            );
            session
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work';
            var windows = <TmuxWindow>[
              const TmuxWindow(
                index: 0,
                id: '@1',
                name: 'shell',
                isActive: true,
              ),
              if (scenario != 'missing')
                TmuxWindow(
                  index: 2,
                  id: '@3',
                  name: 'Pi',
                  isActive: false,
                  nativeAcpBridgeId: key.bridgeId,
                  nativeAcpProviderId: key.providerId,
                ),
            ];
            when(
              () =>
                  monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, 'work'))
                .thenAnswer((_) async => windows);
            when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.selectWindow(
                session,
                'work',
                any(),
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
                suppressReplay: any(named: 'suppressReplay'),
              ),
            ).thenAnswer((invocation) async {
              final index = invocation.positionalArguments[2] as int;
              windows = windows
                  .map(
                    (window) =>
                        window.copyWith(isActive: window.index == index),
                  )
                  .toList();
            });
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            await pumpScreen(
              tester,
              tmuxService: tmuxService,
              monkeyMuxService: monkeyMuxService,
              acpSessionManager: acpManager,
              initialNativeAcpSessionKey: key,
              resolveConnection: true,
            );
            await _settle(tester);
            if (scenario == 'missing') {
              expect(find.byType(AgentChatScreen), findsNothing);
              expect(
                find.text('The native agent window is no longer available.'),
                findsOneWidget,
              );
              expect(session.activeNativeAcpSessionKey, isNull);
              expect(session.activeNativeAcpDisplayTitle, isNull);
              expect(session.activeNativeAcpPreview, isNull);
              expect(acpManager.reconnects, isEmpty);
              await tester.pumpWidget(const SizedBox.shrink());
              await pumpScreen(
                tester,
                tmuxService: tmuxService,
                monkeyMuxService: monkeyMuxService,
                acpSessionManager: acpManager,
              );
              await _settle(tester);
              expect(find.byType(AgentChatScreen), findsNothing);
              expect(session.activeNativeAcpSessionKey, isNull);
              return;
            }
            final chat = tester.widget<AgentChatScreen>(
              find.byType(AgentChatScreen),
            );
            expect(chat.embedded, isTrue);
            expect(chat.acpSessionId, key.acpSessionId);
            expect(session.activeNativeAcpSessionKey, key);
            expect(windows.singleWhere((window) => window.isActive).index, 2);
            if (scenario == 'live') {
              expect(acpManager.reconnects, isEmpty);
              // Folding the display moves the chat onto a page of its own. It
              // keeps its state, and with it a message it is still sending.
              final chatState = tester.state(find.byType(AgentChatScreen));
              final window =
                  tester.view.physicalSize / tester.view.devicePixelRatio;
              final foldX = window.width / 2;
              tester.view.displayFeatures = [
                DisplayFeature(
                  bounds: Rect.fromLTWH(foldX, 0, 0, window.height),
                  type: DisplayFeatureType.fold,
                  state: DisplayFeatureState.postureHalfOpened,
                ),
              ];
              addTearDown(tester.view.resetDisplayFeatures);
              await _settle(tester);
              expect(
                tester.getRect(find.byType(AgentChatScreen)).left,
                greaterThanOrEqualTo(foldX),
              );
              expect(
                tester.state(find.byType(AgentChatScreen)),
                same(chatState),
              );
              tester.view.resetDisplayFeatures();
              await _settle(tester);
              expect(
                tester.state(find.byType(AgentChatScreen)),
                same(chatState),
              );
            } else {
              expect(
                acpManager.reconnects.single.acpSessionId,
                key.acpSessionId,
              );
            }
            await tester.tap(
              find.byKey(const ValueKey('tmux-sidebar-window-0')),
            );
            await _settle(tester);
            expect(find.byType(AgentChatScreen), findsNothing);
            expect(session.activeNativeAcpSessionKey, isNull);
            expect(windows.singleWhere((window) => window.isActive).index, 0);
          },
          variant: TargetPlatformVariant.only(TargetPlatform.macOS),
        );
      }

      for (final scenario in [
        'push_bridge',
        'window_id_only',
        'fork_ref',
        'unmatched_fork_ref',
        'other_native_active',
        'recycled_window_id',
        'missing_push',
      ]) {
        testWidgets(
          'push or window notification opens native agent window directly ($scenario)',
          (tester) async {
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            final windowEvents = StreamController<TmuxWindowChangeEvent>();
            addTearDown(windowEvents.close);
            const bridgeId = '3f9053e1b503a9a6f0ac832fe461346f';
            const otherBridgeId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
            const providerId = AcpBuiltinProviderIds.antigravity;
            final primaryKey = AcpSessionKey.of(
              hostId: host.id,
              providerId: providerId,
              bridgeId: bridgeId,
              acpSessionId: 'antigravity-primary',
            );
            final forkKey = AcpSessionKey.of(
              hostId: host.id,
              providerId: providerId,
              bridgeId: bridgeId,
              acpSessionId: 'antigravity-fork',
            );
            final otherKey = AcpSessionKey.of(
              hostId: host.id,
              providerId: AcpBuiltinProviderIds.pi,
              bridgeId: otherBridgeId,
              acpSessionId: 'pi-session',
            );
            final targetKey = scenario == 'fork_ref' ? forkKey : primaryKey;
            final acpManager =
                FakeAcpSessionManager(
                    sessions: [
                      fakeAcpSession(
                        key: primaryKey,
                        providerLabel: 'Antigravity',
                      ),
                      if (scenario != 'unmatched_fork_ref')
                        fakeAcpSession(
                          key: forkKey,
                          providerLabel: 'Antigravity',
                        ),
                      fakeAcpSession(key: otherKey, providerLabel: 'Pi'),
                    ],
                  )
                  ..reconnectSessionResult = AcpSessionLaunchStarted(targetKey)
                  ..reconnectSessionState = fakeAcpSession(
                    key: targetKey,
                    providerLabel: 'Antigravity',
                  )
                  ..remoteBridges = [
                    MonkeyMuxAcpBridgeMetadata(
                      id: bridgeId,
                      providerId: providerId,
                      sessionId: primaryKey.acpSessionId,
                      cwd: '/home/dev/project',
                      provider: 'Antigravity',
                      commandHash: 'hash',
                      state: MonkeyMuxAcpProviderState.running,
                      clientCount: 0,
                      pendingRequestCount: 0,
                      inFlightTurnCount: 0,
                      lastActivity: DateTime(2026),
                      startedAt: DateTime(2026),
                      nextSequence: 1,
                    ),
                  ];
            addTearDown(acpManager.dispose);
            host = _buildHost(
              id: host.id,
              tmuxSessionName: 'work',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            );
            session
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work'
              ..activeNativeAcpSessionKey = scenario == 'fork_ref'
                  ? primaryKey
                  : otherKey;
            var windows = <TmuxWindow>[
              TmuxWindow(
                index: 0,
                id: '@1',
                name: 'shell',
                isActive:
                    scenario != 'other_native_active' &&
                    scenario != 'missing_push',
              ),
              TmuxWindow(
                index: 1,
                id: '@4',
                name: 'Pi',
                isActive:
                    scenario == 'other_native_active' ||
                    scenario == 'missing_push',
                nativeAcpBridgeId: otherBridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.pi,
              ),
              if (scenario == 'recycled_window_id')
                const TmuxWindow(
                  index: 2,
                  id: '@2',
                  name: 'Pi',
                  isActive: false,
                  nativeAcpBridgeId: otherBridgeId,
                  nativeAcpProviderId: AcpBuiltinProviderIds.pi,
                )
              else if (scenario != 'missing_push')
                const TmuxWindow(
                  index: 2,
                  id: '@2',
                  name: 'Antigravity',
                  isActive: false,
                  nativeAcpBridgeId: bridgeId,
                  nativeAcpProviderId: providerId,
                ),
            ];
            final selectSuppressReplayCalls = <bool>[];
            when(
              () =>
                  monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, 'work'))
                .thenAnswer((_) async => windows);
            // Stream emits nothing during activation: proves the native window
            // opens directly without waiting on a bar active_window_changed
            // broadcast.
            when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
                .thenAnswer((_) => windowEvents.stream);
            when(
              () => monkeyMuxService.selectWindow(
                session,
                'work',
                any(),
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
                suppressReplay: any(named: 'suppressReplay'),
              ),
            ).thenAnswer((invocation) async {
              final index = invocation.positionalArguments[2] as int;
              selectSuppressReplayCalls.add(
                invocation.namedArguments[#suppressReplay] as bool? ?? false,
              );
              windows = windows
                  .map(
                    (window) =>
                        window.copyWith(isActive: window.index == index),
                  )
                  .toList();
            });
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});

            await pumpScreen(
              tester,
              tmuxService: tmuxService,
              monkeyMuxService: monkeyMuxService,
              acpSessionManager: acpManager,
              initialTmuxSessionName: 'work',
              initialTmuxWindowIndex: 0,
              initialTmuxWindowId: '@2',
              initialTmuxWindowRequiresVisibleSession: true,
              initialNativeAcpBridgeId: scenario == 'window_id_only'
                  ? null
                  : bridgeId,
              initialNativeAcpSessionRef:
                  scenario == 'fork_ref' || scenario == 'unmatched_fork_ref'
                  ? pushNativeChat(bridgeId, forkKey.acpSessionId)!.sessionRef
                  : null,
            );
            await _settle(tester);

            if (scenario == 'missing_push' ||
                scenario == 'recycled_window_id') {
              expect(find.byType(AgentChatScreen), findsNothing);
              expect(
                find.text('The native agent window is no longer available.'),
                findsOneWidget,
              );
              expect(session.activeNativeAcpSessionKey, isNull);
              if (scenario == 'missing_push') {
                // A subsequent snapshot for the unrelated active native window
                // must not auto-open it after reporting the target unavailable.
                windowEvents.add(
                  const TmuxWindowSnapshotEvent(
                    TmuxWindow(
                      index: 1,
                      id: '@4',
                      name: 'Pi (updated)',
                      isActive: true,
                      nativeAcpBridgeId: otherBridgeId,
                      nativeAcpProviderId: AcpBuiltinProviderIds.pi,
                    ),
                  ),
                );
                await _settle(tester);
                expect(find.byType(AgentChatScreen), findsNothing);
              }
              return;
            }
            if (scenario == 'unmatched_fork_ref') {
              expect(find.byType(AgentChatScreen), findsNothing);
              expect(
                find.text('The native agent window is no longer running.'),
                findsOneWidget,
              );
              expect(acpManager.reconnects, isEmpty);
              return;
            }

            final chat = tester.widget<AgentChatScreen>(
              find.byType(AgentChatScreen),
            );
            expect(chat.embedded, isTrue);
            expect(chat.bridgeId, bridgeId);
            expect(chat.acpSessionId, targetKey.acpSessionId);
            expect(session.activeNativeAcpSessionKey, targetKey);
            expect(windows.singleWhere((window) => window.isActive).id, '@2');
            expect(selectSuppressReplayCalls, [true]);
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }

      testWidgets(
        'terminal window notification clears saved native chat and shows terminal',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final selectCompleter = Completer<void>();
          addTearDown(windowEvents.close);
          const bridgeId = '3f9053e1b503a9a6f0ac832fe461346f';
          final activeNativeKey = AcpSessionKey.of(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.antigravity,
            bridgeId: bridgeId,
            acpSessionId: 'antigravity-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: activeNativeKey,
                providerLabel: 'Antigravity',
              ),
            ],
          );
          addTearDown(acpManager.dispose);
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work'
            ..activeNativeAcpSessionKey = activeNativeKey;
          var windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: false),
            TmuxWindow(
              index: 1,
              id: '@2',
              name: 'Antigravity',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.antigravity,
            ),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((invocation) async {
            await selectCompleter.future;
            final index = invocation.positionalArguments[2] as int;
            windows = windows
                .map(
                  (window) => window.copyWith(isActive: window.index == index),
                )
                .toList();
          });
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialTmuxWindowRequiresVisibleSession: true,
          );
          await _settle(tester);

          // Deliver an intervening snapshot with the previously active native
          // window still active while selectWindow is still in flight.
          verify(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              0,
              windowId: '@1',
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).called(1);
          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 1,
                id: '@2',
                name: 'Antigravity (updated)',
                isActive: true,
                nativeAcpBridgeId: bridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.antigravity,
              ),
            ),
          );
          await _settle(tester);
          expect(find.byType(AgentChatScreen), findsNothing);

          selectCompleter.complete();
          await _settle(tester);

          expect(find.byType(AgentChatScreen), findsNothing);
          expect(session.activeNativeAcpSessionKey, isNull);
          expect(windows.singleWhere((window) => window.isActive).id, '@1');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'bar shows server-forwarded background notifications with their text',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final notifications = _RecordingLocalNotificationService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          var windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'agent',
              isActive: false,
              pendingNotifications: [
                MuxWindowNotification(
                  seq: 1,
                  payload: '777;notify;Deploy done;All green',
                ),
              ],
            ),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.currentPaneContext(
              session,
              'work',
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => null);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          await tester.pumpWidget(
            buildScreen(
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                localNotificationServiceProvider.overrideWithValue(
                  notifications,
                ),
              ],
            ),
          );
          await _settle(tester);

          expect(notifications.shownTmuxAlerts, hasLength(1));
          final shown = notifications.shownTmuxAlerts.single;
          expect(shown.title, 'Deploy done');
          expect(shown.subtitle, '${host.label} · work · agent');
          expect(shown.body, 'All green');
          expect(shown.payload.hostId, host.id);
          expect(shown.payload.connectionId, session.connectionId);
          expect(shown.payload.tmuxSessionName, 'work');
          expect(shown.payload.windowIndex, 2);
          expect(shown.payload.windowId, '@3');

          // Re-reporting the same sequence never notifies twice.
          windowEvents.add(TmuxWindowListEvent(windows));
          await _settle(tester);
          expect(notifications.shownTmuxAlerts, hasLength(1));

          // Viewing the window clears the shown notification.
          windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: false),
            TmuxWindow(index: 2, id: '@3', name: 'agent', isActive: true),
          ];
          windowEvents.add(TmuxWindowListEvent(windows));
          await _settle(tester);
          expect(notifications.shownTmuxAlerts, hasLength(1));
          expect(notifications.clearedNotificationIds, [shown.id]);

          // Newer multipart sequences assemble into one notification.
          windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'agent',
              isActive: false,
              pendingNotifications: [
                MuxWindowNotification(
                  seq: 2,
                  payload: '99;i=n9:d=0;Wave title',
                ),
                MuxWindowNotification(
                  seq: 3,
                  payload: '99;i=n9:p=body:d=1;Wave body',
                ),
              ],
            ),
          ];
          windowEvents.add(TmuxWindowListEvent(windows));
          await _settle(tester);
          expect(notifications.shownTmuxAlerts, hasLength(2));
          expect(notifications.shownTmuxAlerts[1].title, 'Wave title');
          expect(notifications.shownTmuxAlerts[1].body, 'Wave body');
          expect(notifications.shownTmuxAlerts[1].payload.windowId, '@3');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'terminal screen publishes its active mux window for notification routing',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          final activeSessions = _TestActiveSessionsNotifier(session);
          addTearDown(windowEvents.close);
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          var windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: false),
            TmuxWindow(index: 2, id: '@3', name: 'agent', isActive: true),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.currentPaneContext(
              session,
              'work',
              priority: any(named: 'priority'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => null);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(session.connectionId))
              .thenAnswer((_) async {});
          final router = GoRouter(
            routes: [
              GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
              GoRoute(
                path: '/terminal',
                builder: (_, _) => TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                ),
              ),
            ],
          );
          addTearDown(router.dispose);
          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
              child: MaterialApp.router(routerConfig: router),
            ),
          );
          await _settle(tester);

          unawaited(router.push<void>('/terminal'));
          await _settle(tester);
          final container = ProviderScope.containerOf(
            tester.element(find.byType(TerminalScreen)),
          );
          final focus = pushPageFocusProvider(router.state.pageKey);
          expect(container.read(focus), (
            hostId: host.id,
            connectionId: session.connectionId,
            sessionName: 'work',
            windowId: '@3',
            bridgeId: null,
            acpSessionId: null,
          ));
          expect(session.activeMuxWindowSessionName, 'work');
          expect(session.activeMuxWindowIndex, 2);
          expect(session.activeMuxWindowId, '@3');

          // A list with no active window clears the snapshot so taps fall
          // back to session-level navigation.
          windowEvents.add(
            const TmuxWindowListEvent(<TmuxWindow>[
              TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: false),
              TmuxWindow(index: 2, id: '@3', name: 'agent', isActive: false),
            ]),
          );
          await _settle(tester);

          expect(session.activeMuxWindowSessionName, isNull);
          expect(session.activeMuxWindowIndex, isNull);
          expect(session.activeMuxWindowId, isNull);

          windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(index: 2, id: '@3', name: 'agent', isActive: false),
          ];
          windowEvents.add(TmuxWindowListEvent(windows));
          await _settle(tester);

          expect(session.activeMuxWindowSessionName, 'work');
          expect(session.activeMuxWindowIndex, 0);
          expect(session.activeMuxWindowId, '@1');
          expect(container.read(focus)?.windowId, '@1');

          // Ending the mux session also clears the published snapshot so a
          // later notification cannot navigate back to the stale window.
          windowEvents.add(const TmuxWindowListEvent(<TmuxWindow>[]));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(activeSessions.disconnectedConnectionIds, [
            session.connectionId,
          ]);
          expect(session.activeMuxWindowSessionName, isNull);
          expect(session.activeMuxWindowIndex, isNull);
          expect(session.activeMuxWindowId, isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'a native agent conversation hides the terminal it replaces',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const bridgeId = '0123456789abcdef0123456789abcdef';
          final key = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: bridgeId,
            acpSessionId: 'native-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key, providerLabel: 'Pi')],
          );
          addTearDown(acpManager.dispose);
          session.activeNativeAcpSessionKey = key;
          addTearDown(() => session.activeNativeAcpSessionKey = null);
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
            (_) async => const [
              TmuxWindow(
                index: 0,
                id: '@1',
                name: 'Pi',
                isActive: true,
                nativeAcpBridgeId: bridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.pi,
              ),
            ],
          );
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          final hiddenStates = <bool>[];
          when(
            () => monkeyMuxService.setClientHidden(
              session,
              'work',
              hidden: any(named: 'hidden'),
            ),
          ).thenAnswer(
            (invocation) =>
                hiddenStates.add(invocation.namedArguments[#hidden] as bool),
          );
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);
          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(session.terminal!.visible, isFalse);
          // The chat replaced the terminal before the attach was detected, and
          // MonkeyMux still learns it once it is.
          expect(hiddenStates.last, isTrue);

          tester
              .widget<AgentChatScreen>(find.byType(AgentChatScreen))
              .onExitEmbedded!();
          await _settle(tester);
          expect(find.byType(AgentChatScreen), findsNothing);
          expect(session.terminal!.visible, isTrue);
          expect(hiddenStates.last, isFalse);
        },
      );

      testWidgets(
        'a new native chat keeps its view when setup names its session',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const bridgeId = '0123456789abcdef0123456789abcdef';
          final setupKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: bridgeId,
            acpSessionId: '',
          );
          final namedKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: bridgeId,
            acpSessionId: 'native-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: setupKey,
                providerLabel: 'Pi',
                status: AcpConnectionStatus.initializing,
              ),
            ],
          );
          addTearDown(acpManager.dispose);
          session.activeNativeAcpSessionKey = setupKey;
          addTearDown(() => session.activeNativeAcpSessionKey = null);
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
            (_) async => const [
              TmuxWindow(
                index: 0,
                id: '@1',
                name: 'Pi',
                isActive: true,
                nativeAcpBridgeId: bridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.pi,
              ),
            ],
          );
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          // The setup banner animates until the agent is ready.
          Future<void> pumpFrames() async {
            for (var frame = 0; frame < 10; frame++) {
              await tester.pump(const Duration(milliseconds: 50));
            }
          }

          await pumpFrames();
          final chat = find.byType(AgentChatScreen);
          expect(tester.widget<AgentChatScreen>(chat).acpSessionId, isEmpty);
          final view = tester.state(chat);

          acpManager.emit(
            AcpSessionManagerState(
              sessions: [fakeAcpSession(key: namedKey, providerLabel: 'Pi')],
            ),
          );
          await pumpFrames();

          // The same view, so the composer and keyboard stay as they were.
          expect(tester.state(chat), same(view));
          expect(
            tester.widget<AgentChatScreen>(chat).acpSessionId,
            namedKey.acpSessionId,
          );
          expect(session.activeNativeAcpSessionKey, namedKey);
        },
      );

      testWidgets(
        'a delayed new-window action does not hide a newer native chat',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const terminalWindow = TmuxWindow(
            index: 0,
            id: '@1',
            name: 'shell',
            isActive: true,
          );
          const nativeWindow = TmuxWindow(
            index: 1,
            id: '@2',
            name: 'Pi',
            isActive: false,
            nativeAcpBridgeId: 'native-bridge',
            nativeAcpProviderId: AcpBuiltinProviderIds.pi,
          );
          final nativeKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: 'native-bridge',
            acpSessionId: 'native-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: nativeKey, title: 'Pi')],
          );
          addTearDown(acpManager.dispose);
          final createStarted = Completer<void>();
          final createGate = Completer<void>();
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => <AgentLaunchTool>{});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => const [terminalWindow]);
          when(
            () => monkeyMuxService.currentPanePath(
              session,
              'work',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => null);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.createWindow(
              session,
              'work',
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {
            if (!createStarted.isCompleted) createStarted.complete();
            await createGate.future;
          });
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          await tester.tap(
            find.byKey(const ValueKey('tmux-sidebar-new-window')),
          );
          await _settle(tester);
          await tester.tap(find.text('Empty terminal'));
          await tester.pump();
          await createStarted.future;

          windowEvents.add(
            TmuxWindowListEvent([
              terminalWindow.copyWith(isActive: false),
              nativeWindow.copyWith(isActive: true),
            ]),
          );
          for (var attempt = 0; attempt < 20; attempt++) {
            await tester.pump(const Duration(milliseconds: 50));
            final chat = find.byType(AgentChatScreen);
            if (chat.evaluate().isNotEmpty &&
                tester.widget<AgentChatScreen>(chat).bridgeId ==
                    nativeKey.bridgeId) {
              break;
            }
          }
          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(session.activeNativeAcpSessionKey, nativeKey);

          createGate.complete();
          await _settle(tester);
          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(session.activeNativeAcpSessionKey, nativeKey);
        },
      );

      testWidgets(
        'reconnect automatically restores the active custom Any agent native chat',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = '8e4de425a13e587e2d1e806f510bf54d';
          const customProviderId = 'any-agent';
          const sessionId = 'any-agent-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            providerId: customProviderId,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final remoteBridge = MonkeyMuxAcpBridgeMetadata(
            id: bridgeId,
            providerId: customProviderId,
            sessionId: sessionId,
            sessionTitle: 'Fix UI Alignment And Reconnect State',
            cwd: '/work/MonkeySSH',
            provider: 'Any agent',
            commandHash: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            state: MonkeyMuxAcpProviderState.running,
            clientCount: 0,
            pendingRequestCount: 0,
            inFlightTurnCount: 0,
            lastActivity: DateTime(2026),
            startedAt: DateTime(2026),
            nextSequence: 1,
          );
          final restoredSession = fakeAcpSession(
            key: key,
            providerLabel: 'Any agent',
            title: 'Fix UI Alignment And Reconnect State',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager()
            ..remoteBridges = [remoteBridge]
            ..reconnectSessionState = restoredSession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );

          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Any agent',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: customProviderId,
              agentSessionTitle: 'Fix UI Alignment And Reconnect State',
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.279',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'work',
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(testSession, 'work'))
                .thenAnswer((_) async => windows);
            when(() => monkeyMuxService.watchWindowChanges(testSession, 'work'))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.selectWindow(
                testSession,
                'work',
                any(),
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
              ),
            ).thenAnswer((_) async {});
            when(() => tmuxService.prefetchInstalledAgentTools(testSession))
                .thenAnswer((_) async {});
          }

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await _settle(tester);

          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(acpManager.reconnects, isNotEmpty);
          expect(acpManager.reconnects.single.bridgeId, bridgeId);

          // Disconnect the first SSH connection and mark the tracked ACP
          // session detached (as AcpLifecycleService does on connectionLost).
          acpManager.emit(
            AcpSessionManagerState(
              sessions: [
                restoredSession.copyWith(
                  status: AcpConnectionStatus.detached,
                  attached: false,
                  detachReason: AcpDetachReason.connectionLost,
                ),
              ],
            ),
          );
          await activeSessions.disconnect(session.connectionId);
          await _settle(tester);
          expect(find.text('Disconnected'), findsOneWidget);
          expect(find.text('Reconnect'), findsOneWidget);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);

          // Reconnect must reset _autoOpenedNativeAcpBridgeId and reopen both
          // the MonkeyMux bar and the active custom Any agent chat on the new
          // SSH connection.
          await tester.tap(find.text('Reconnect'));
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
          final restoredChat = tester.widget<AgentChatScreen>(
            find.byType(AgentChatScreen),
          );
          expect(restoredChat.bridgeId, bridgeId);
          expect(restoredChat.providerId, customProviderId);
          expect(restoredChat.acpSessionId, sessionId);
          expect(acpManager.reconnects, hasLength(2));
          expect(acpManager.reconnects.last.bridgeId, bridgeId);
          expect(acpManager.reconnects.last.providerId, customProviderId);
          expect(acpManager.reconnects.last.acpSessionId, sessionId);
        },
      );

      testWidgets(
        'disconnected SSH shows disconnect overlay over a ready native chat '
        'instead of leaving it without the MonkeyMux bar',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = '11112222333344445555666677778888';
          const sessionId = 'ready-native-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Live session',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession])
            ..reconnectSessionState = readySession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.279',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'work',
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(testSession, 'work'))
                .thenAnswer((_) async => windows);
            when(() => monkeyMuxService.watchWindowChanges(testSession, 'work'))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.selectWindow(
                testSession,
                'work',
                any(),
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
              ),
            ).thenAnswer((_) async {});
            when(() => tmuxService.prefetchInstalledAgentTools(testSession))
                .thenAnswer((_) async {});
          }

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await _settle(tester);

          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);

          final composerFinder = find.descendant(
            of: find.byType(AgentChatScreen),
            matching: find.byType(TextField),
          );
          await tester.tap(composerFinder);
          await tester.pump();
          final composerFocusNode = tester
              .widget<TextField>(composerFinder)
              .focusNode!;
          expect(composerFocusNode.hasFocus, isTrue);

          // Leave the ACP session ready while the terminal's SSH connection
          // drops; the screen must cover the chat with the disconnect overlay
          // rather than leaving a native chat open with no MonkeyMux bar.
          await activeSessions.disconnect(session.connectionId);
          await _settle(tester);

          expect(find.text('Disconnected'), findsOneWidget);
          expect(find.text('Reconnect'), findsOneWidget);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);
          expect(composerFocusNode.hasFocus, isFalse);

          composerFocusNode.requestFocus();
          await tester.pump();
          expect(composerFocusNode.hasFocus, isFalse);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          expect(composerFocusNode.hasFocus, isFalse);

          await tester.tap(find.text('Reconnect'));
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'notification tap waits for resume liveness probe and opens a fresh '
        'connection when the probed session disconnects',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = 'aaaa1111bbbb2222cccc3333dddd4444';
          const sessionId = 'probe-race-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Notification target',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession])
            ..reconnectSessionState = readySession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );

          session
            ..getOrCreateTerminal()
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          final probeGate = Completer<void>();
          late final _TestActiveSessionsNotifier activeSessions;
          activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
            onWaitForResumeLivenessProbe:
                ({required hostId, connectionId}) async {
                  await probeGate.future;
                  await activeSessions.disconnect(session.connectionId);
                },
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              reconnectSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              reconnectSession,
              'work',
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            resolveConnection: true,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialTmuxWindowRequiresVisibleSession: true,
            initialNativeAcpBridgeId: bridgeId,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );

          probeGate.complete();
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'notification tap auto-reconnects if a reused session drops before '
        'MonkeyMux confirms',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = 'bbbb1111cccc2222dddd3333eeee4444';
          const sessionId = 'reuse-drop-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Reused session target',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession])
            ..reconnectSessionState = readySession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );

          session
            ..getOrCreateTerminal()
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          final pendingProbe = Completer<bool>();
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) => pendingProbe.future);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) => Completer<void>().future);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              reconnectSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              reconnectSession,
              'work',
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialTmuxWindowRequiresVisibleSession: true,
            initialNativeAcpBridgeId: bridgeId,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await tester.pump();
          await tester.pump();

          // Even after the bar loads a nonempty window list, client ownership
          // is not confirmed until the attach probe resolves.
          verify(() => monkeyMuxService.listWindows(session, 'work'))
              .called(greaterThanOrEqualTo(1));

          // Reused connection drops before MonkeyMux confirms attachment.
          await activeSessions.disconnect(session.connectionId);
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'reopening a MonkeyMux native chat keeps the MonkeyMux bar visible '
        'across a transient attach probe error',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const bridgeId = 'cccc1111dddd2222eeee3333ffff4444';
          const sessionId = 'transient-probe-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Transient probe recovery',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession]);
          addTearDown(acpManager.dispose);

          session
            ..getOrCreateTerminal()
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work'
            ..activeNativeAcpSessionKey = key;
          addTearDown(() => session.activeNativeAcpSessionKey = null);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          var probeAttempts = 0;
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async {
            probeAttempts++;
            if (probeAttempts == 1) {
              throw Exception('transient exec channel error');
            }
            return true;
          });
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await tester.pump(resolveTmuxDetectionRetrySchedule()[1]);
          await _settle(tester);

          expect(probeAttempts, greaterThanOrEqualTo(2));
          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        },
      );

      testWidgets(
        'notification tap with both ACP session key and window ID consumes '
        'both targets together',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const bridgeId = 'dddd1111eeee2222ffff3333aaaa4444';
          final siblingKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'sibling-session',
          );
          final targetKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'target-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(key: siblingKey, title: 'Sibling chat'),
              fakeAcpSession(key: targetKey, title: 'Target chat'),
            ],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialNativeAcpSessionKey: targetKey,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .acpSessionId,
            targetKey.acpSessionId,
          );

          // A follow-up window list update must not consume the companion
          // window ID again without the requested ACP session ID.
          windowEvents.add(const TmuxWindowListEvent(windows));
          await _settle(tester);

          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .acpSessionId,
            targetKey.acpSessionId,
          );
        },
      );

      testWidgets(
        'missing notification ACP session target also clears its companion '
        'window ID',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const otherBridgeId = 'eeee1111ffff2222aaaa3333bbbb4444';
          final missingKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: '00001111222233334444555566667777',
            acpSessionId: 'gone-session',
          );
          final otherKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: otherBridgeId,
            acpSessionId: 'other-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: otherKey, title: 'Other chat')],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          const windows = [
            TmuxWindow(index: 0, id: '@0', name: 'shell', isActive: true),
            TmuxWindow(
              index: 1,
              id: '@1',
              name: 'Other',
              isActive: false,
              nativeAcpBridgeId: otherBridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialNativeAcpSessionKey: missingKey,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          expect(
            find.text('The native agent window is no longer available.'),
            findsOneWidget,
          );
          expect(find.byType(AgentChatScreen), findsNothing);

          windowEvents.add(const TmuxWindowListEvent(windows));
          await _settle(tester);

          expect(find.byType(AgentChatScreen), findsNothing);
        },
      );

      testWidgets(
        'cancelling a native launch on MonkeyMux detach resumes terminal '
        'parsing',
        (tester) async {
          final recordingSession = _ParsingPauseRecordingSshSession(session)
            ..getOrCreateTerminal();
          session = recordingSession;
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const bridgeId = 'ffff1111aaaa2222bbbb3333cccc4444';
          final nativeKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'pending-launch-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: nativeKey, title: 'Pending chat')],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          recordingSession
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          const shellWindow = TmuxWindow(
            index: 0,
            id: '@0',
            name: 'shell',
            isActive: true,
          );
          const nativeWindow = TmuxWindow(
            index: 1,
            id: '@1',
            name: 'Copilot',
            isActive: false,
            nativeAcpBridgeId: bridgeId,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          var attached = true;
          final openStarted = Completer<void>();
          final openGate = Completer<void>();
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              recordingSession,
              'work',
            ),
          ).thenAnswer((_) async => attached);
          when(() => monkeyMuxService.listWindows(recordingSession, 'work'))
              .thenAnswer((_) async => const [shellWindow, nativeWindow]);
          when(
            () => monkeyMuxService.watchWindowChanges(recordingSession, 'work'),
          ).thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              recordingSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            if (!openStarted.isCompleted) openStarted.complete();
            await openGate.future;
          });
          when(() => tmuxService.prefetchInstalledAgentTools(recordingSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          // Start opening a native window without finishing so launch state
          // pauses terminal parsing while no native chat key is active yet.
          windowEvents.add(
            TmuxWindowListEvent([
              shellWindow.copyWith(isActive: false),
              nativeWindow.copyWith(isActive: true),
            ]),
          );
          await openStarted.future;
          await tester.pump();
          expect(recordingSession.parsingPauseCalls.last, isTrue);

          // Detach MonkeyMux across the foreground grace threshold so the
          // in-flight native launch is cancelled and the terminal returns.
          attached = false;
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(seconds: 5));
            await tester.pump();
          }

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);
          expect(recordingSession.parsingPauseCalls.last, isFalse);

          shellStdoutController.add(utf8.encode('AFTER_CANCEL\r\n'));
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            recordingSession.terminal!.buffer.lines[0].getText().trimRight(),
            contains('AFTER_CANCEL'),
          );

          openGate.complete();
          await tester.pump(const Duration(milliseconds: 200));
        },
      );

      testWidgets(
        'notification tap cleans up and opens a fresh connection when reused '
        'shell closes during setup',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = '12341111222233334444555566667777';
          const sessionId = 'setup-close-session-1';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: sessionId,
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Fresh after setup close',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession])
            ..reconnectSessionState = readySession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );

          final localShellDone = Completer<void>();
          when(() => shellChannel.done)
              .thenAnswer((_) => localShellDone.future);
          await session.getShell();
          final initialOnOutput = session.terminal!.onOutput;
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work'
            ..terminalThemeLightId = 'slow-theme';
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          final themeLookupStarted = Completer<void>();
          final themeLookupGate = Completer<TerminalThemeData?>();
          final gatedThemeService = _GatedTerminalThemeService(
            SettingsService(db),
            onGetThemeById: (id) async {
              if (id == 'slow-theme' &&
                  !identical(session.terminal!.onOutput, initialOnOutput)) {
                if (!themeLookupStarted.isCompleted) {
                  themeLookupStarted.complete();
                }
                return themeLookupGate.future;
              }
              return null;
            },
          );

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) => Completer<bool>().future);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) => Completer<List<TmuxWindow>>().future);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              reconnectSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              reconnectSession,
              'work',
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@1',
            initialTmuxWindowRequiresVisibleSession: true,
            initialNativeAcpBridgeId: bridgeId,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
              terminalThemeServiceProvider.overrideWithValue(gatedThemeService),
            ],
          );

          await themeLookupStarted.future;
          // Close the reused shell while _finishShellOpen is still awaiting.
          localShellDone.complete();
          await tester.pump();
          themeLookupGate.complete(null);
          await _settle(tester);

          expect(
            activeSessions.state.containsKey(session.connectionId),
            isFalse,
          );
          expect(
            activeSessions.state[reconnectSession.connectionId],
            SshConnectionState.connected,
          );
          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'disconnect while switching native chats restores the target chat on '
        'reconnect',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const bridgeA = 'aaaa0000bbbb1111cccc2222dddd3333';
          const bridgeB = 'eeee4444ffff5555aaaa6666bbbb7777';
          final keyA = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeA,
            acpSessionId: 'chat-a',
          );
          final keyB = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeB,
            acpSessionId: 'chat-b',
          );
          final sessionA = fakeAcpSession(key: keyA, title: 'Chat A');
          final sessionB = fakeAcpSession(key: keyB, title: 'Chat B');
          final acpManager = FakeAcpSessionManager(
            sessions: [sessionA, sessionB],
          );
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windowAActive = TmuxWindow(
            index: 0,
            id: '@1',
            name: 'Chat A',
            isActive: true,
            nativeAcpBridgeId: bridgeA,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          const windowBInactive = TmuxWindow(
            index: 1,
            id: '@2',
            name: 'Chat B',
            isActive: false,
            nativeAcpBridgeId: bridgeB,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          const initialWindows = [windowAActive, windowBInactive];
          final switchStarted = Completer<void>();
          final switchGate = Completer<void>();
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.279',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'work',
              ),
            ).thenAnswer((_) async => true);
          }
          var reconnectSelectedIndex = 0;
          List<TmuxWindow> reconnectWindows() => <TmuxWindow>[
            windowAActive.copyWith(isActive: reconnectSelectedIndex == 0),
            windowBInactive.copyWith(isActive: reconnectSelectedIndex == 1),
          ];
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => initialWindows);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => reconnectWindows());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              0,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            if (!switchStarted.isCompleted) switchStarted.complete();
            await switchGate.future;
          });
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((invocation) async {
            reconnectSelectedIndex = invocation.positionalArguments[2] as int;
          });

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await _settle(tester);

          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .bridgeId,
            bridgeA,
          );

          // Begin switching to Chat B while Chat A is still active.
          windowEvents.add(
            TmuxWindowListEvent([
              windowAActive.copyWith(isActive: false),
              windowBInactive.copyWith(isActive: true),
            ]),
          );
          await switchStarted.future;
          await tester.pump();

          // Disconnect SSH before Chat B finishes opening.
          await activeSessions.disconnect(session.connectionId);
          switchGate.complete();
          await _settle(tester);

          expect(find.text('Disconnected'), findsOneWidget);

          await tester.tap(find.text('Reconnect'));
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .bridgeId,
            bridgeB,
          );
        },
      );

      testWidgets(
        'disconnect while a queued native chat switch waits behind an opening '
        'chat restores the queued chat on reconnect',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const bridgeA = '1111aaaa2222bbbb3333cccc4444dddd';
          const bridgeB = '5555eeee6666ffff7777aaaa8888bbbb';
          final keyA = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeA,
            acpSessionId: 'queued-chat-a',
          );
          final keyB = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeB,
            acpSessionId: 'queued-chat-b',
          );
          final sessionA = fakeAcpSession(key: keyA, title: 'Chat A');
          final sessionB = fakeAcpSession(key: keyB, title: 'Chat B');
          final acpManager = FakeAcpSessionManager(
            sessions: [sessionA, sessionB],
          );
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const shellWindow = TmuxWindow(
            index: 0,
            id: '@1',
            name: 'zsh',
            isActive: true,
            currentPath: '/work/MonkeySSH',
          );
          const windowA = TmuxWindow(
            index: 1,
            id: '@2',
            name: 'Chat A',
            isActive: false,
            nativeAcpBridgeId: bridgeA,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          const windowB = TmuxWindow(
            index: 2,
            id: '@3',
            name: 'Chat B',
            isActive: false,
            nativeAcpBridgeId: bridgeB,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          const initialWindows = [shellWindow, windowA, windowB];
          final openAStarted = Completer<void>();
          final openAGate = Completer<void>();
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.279',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'work',
              ),
            ).thenAnswer((_) async => true);
          }
          var reconnectSelectedIndex = 0;
          List<TmuxWindow> reconnectWindows() => <TmuxWindow>[
            shellWindow.copyWith(isActive: reconnectSelectedIndex == 0),
            windowA.copyWith(isActive: reconnectSelectedIndex == 1),
            windowB.copyWith(isActive: reconnectSelectedIndex == 2),
          ];
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => initialWindows);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => reconnectWindows());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            if (!openAStarted.isCompleted) openAStarted.complete();
            await openAGate.future;
          });
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((invocation) async {
            reconnectSelectedIndex = invocation.positionalArguments[2] as int;
          });

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await _settle(tester);

          // Open the MonkeyMux window bar and tap Chat A, which stays pending.
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Chat A'));
          await openAStarted.future;
          await tester.pump();

          // While Chat A is still unsettled, re-open the bar and queue Chat B.
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Chat B'));
          await tester.pump();

          // Disconnect before Chat A finishes settling, then release its gate.
          await activeSessions.disconnect(session.connectionId);
          openAGate.complete();
          await _settle(tester);

          expect(find.text('Disconnected'), findsOneWidget);

          await tester.tap(find.text('Reconnect'));
          await _settle(tester);

          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .bridgeId,
            bridgeB,
          );
        },
      );

      testWidgets('notification reuse with no terminal does not start a second '
          'reconnect if shell closes during port forwards', (tester) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
        final portForwards = _MockPortForwardRepository();
        const bridgeId = 'aaaa9999bbbb8888cccc7777dddd6666';
        final key = fakeAcpKey(
          hostId: host.id,
          bridgeId: bridgeId,
          acpSessionId: 'port-forward-race-session',
        );
        final readySession = fakeAcpSession(
          key: key,
          title: 'Single reconnect target',
          cwd: '/work/MonkeySSH',
        );
        final acpManager = FakeAcpSessionManager(sessions: [readySession])
          ..reconnectSessionState = readySession
          ..reconnectSessionResult = AcpSessionLaunchStarted(key);
        addTearDown(acpManager.dispose);

        when(() => sshClient.execute(any(), pty: _interactivePty()))
            .thenAnswer((_) async => shellChannel);
        when(() => shellChannel.resizeTerminal(any(), any(), any(), any()))
            .thenAnswer((_) {});
        when(shellChannel.close).thenAnswer((_) {});

        final reconnectClient = _MockSshClient();
        final reconnectShell = _MockShellChannel();
        final reconnectDone = Completer<void>();
        final reconnectStdout = StreamController<Uint8List>.broadcast();
        addTearDown(reconnectStdout.close);
        when(() => reconnectClient.execute(any(), pty: _interactivePty()))
            .thenAnswer((_) async => reconnectShell);
        when(() => reconnectShell.stdout)
            .thenAnswer((_) => reconnectStdout.stream);
        when(() => reconnectShell.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => reconnectShell.done).thenAnswer((_) => reconnectDone.future);
        when(() => reconnectShell.write(any())).thenAnswer((_) {});
        when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
            .thenAnswer((_) {});
        when(reconnectShell.close).thenAnswer((_) {});

        // Use a reused connection with no terminal yet so _openShell runs
        // _finishShellOpen (clearing _isConnecting) before _startPortForwards.
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: session.config,
        );
        final reconnectSession = SshSession(
          connectionId: session.connectionId + 1,
          hostId: host.id,
          client: reconnectClient,
          config: session.config,
        );
        final activeSessions = _TestActiveSessionsNotifier(
          session,
          reconnectSession: reconnectSession,
        )..disconnectedConnectionIds.add(reconnectSession.connectionId);

        final portForwardLookupStarted = Completer<void>();
        final portForwardLookupGate = Completer<List<PortForward>>();
        var portForwardCalls = 0;
        when(() => portForwards.getByHostId(host.id)).thenAnswer((_) async {
          portForwardCalls++;
          if (portForwardCalls == 1) {
            if (!portForwardLookupStarted.isCompleted) {
              portForwardLookupStarted.complete();
            }
            return portForwardLookupGate.future;
          }
          return const <PortForward>[];
        });

        host = _buildHost(
          id: host.id,
          tmuxSessionName: 'work',
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        const windows = [
          TmuxWindow(
            index: 0,
            id: '@1',
            name: 'Copilot',
            isActive: true,
            nativeAcpBridgeId: bridgeId,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          ),
        ];
        when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
        when(() => monkeyMuxService.clearCache(any())).thenAnswer((_) async {});
        when(() => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'))
            .thenAnswer((_) => Completer<bool>().future);
        when(() => monkeyMuxService.listWindows(session, 'work'))
            .thenAnswer((_) => Completer<List<TmuxWindow>>().future);
        when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        for (final testSession in <SshSession>[session, reconnectSession]) {
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              testSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
        }
        when(
          () => monkeyMuxService.hasForegroundClientOrThrow(
            reconnectSession,
            'work',
          ),
        ).thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
            .thenAnswer((_) async => windows);
        when(
          () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
        ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(
          () => monkeyMuxService.selectWindow(
            reconnectSession,
            'work',
            any(),
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
            suppressReplay: any(named: 'suppressReplay'),
          ),
        ).thenAnswer((_) async {});
        when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
            .thenAnswer((_) async {});

        await pumpScreen(
          tester,
          openedFromNotification: true,
          initialTmuxSessionName: 'work',
          initialTmuxWindowIndex: 0,
          initialTmuxWindowId: '@1',
          initialTmuxWindowRequiresVisibleSession: true,
          initialNativeAcpBridgeId: bridgeId,
          activeSessions: activeSessions,
          tmuxService: tmuxService,
          monkeyMuxService: monkeyMuxService,
          acpSessionManager: acpManager,
          overrides: [
            monkeyMuxInstallerServiceProvider.overrideWithValue(
              monkeyMuxInstallerService,
            ),
            portForwardRepositoryProvider.overrideWithValue(portForwards),
          ],
        );

        await portForwardLookupStarted.future;
        // Connection drops after _finishShellOpen cleared _isConnecting,
        // while _openShell is still awaiting _startPortForwards.
        await activeSessions.disconnect(session.connectionId);
        await tester.pump();
        portForwardLookupGate.complete(const <PortForward>[]);
        await _settle(tester);

        expect(activeSessions.connectForceNewValues, [true]);
        expect(
          activeSessions.state[reconnectSession.connectionId],
          SshConnectionState.connected,
        );
        expect(find.text('Disconnected'), findsNothing);
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        expect(find.byType(AgentChatScreen), findsOneWidget);
      });

      testWidgets(
        'notification tap tracks reusedConnection from connect(forceNew: '
        'false) and auto-reconnects on early drop',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          const bridgeId = 'bbbb8888cccc7777dddd6666eeee5555';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'reused-connect-result-session',
          );
          final readySession = fakeAcpSession(
            key: key,
            title: 'Reused via connect()',
            cwd: '/work/MonkeySSH',
          );
          final acpManager = FakeAcpSessionManager(sessions: [readySession])
            ..reconnectSessionState = readySession
            ..reconnectSessionResult = AcpSessionLaunchStarted(key);
          addTearDown(acpManager.dispose);

          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(reconnectStdout.close);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final reconnectSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );

          session
            ..getOrCreateTerminal()
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
            reuseExistingOnConnect: true,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) => Completer<bool>().future);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) => Completer<void>().future);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              reconnectSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              reconnectSession,
              'work',
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(reconnectSession, 'work'))
              .thenAnswer((_) async => windows);
          when(
            () => monkeyMuxService.watchWindowChanges(reconnectSession, 'work'),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              reconnectSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(reconnectSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            resolveConnection: true,
            openedFromNotification: true,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await tester.pump();
          await tester.pump();

          expect(activeSessions.connectForceNewValues, [false]);

          // Connection returned via connect(forceNew: false) drops before
          // MonkeyMux confirms client ownership.
          await activeSessions.disconnect(session.connectionId);
          await _settle(tester);

          expect(activeSessions.connectForceNewValues, [false, true]);
          expect(find.text('Disconnected'), findsNothing);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'MonkeyMux detach exits active native chat after bounded false attach '
        'probes even while workspace lists it',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const bridgeId = 'cccc7777dddd6666eeee5555ffff4444';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'bounded-detach-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key, title: 'Active native chat')],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          const windows = [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          var attached = true;
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => attached);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);

          // Client detaches from MonkeyMux while the server workspace still
          // lists the native window.
          attached = false;
          for (var i = 0; i < 3; i++) {
            await tester.pump(const Duration(seconds: 5));
            await tester.pump();
          }
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(find.byType(AgentChatScreen), findsOneWidget);

          // The 4th consecutive false probe exceeds the grace window and exits
          // both the bar and the native chat cleanly.
          await tester.pump(const Duration(seconds: 5));
          await tester.pump();

          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsNothing);
          expect(find.byType(AgentChatScreen), findsNothing);
        },
      );

      testWidgets(
        'failed direct native window open clears auto-open guard so the next '
        'window update retries',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents =
              StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(windowEvents.close);
          const bridgeId = 'dddd6666eeee5555ffff4444aaaa3333';
          final key = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'retry-after-failed-open-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key, title: 'Retryable chat')],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          const shellWindow = TmuxWindow(
            index: 0,
            id: '@0',
            name: 'shell',
            isActive: true,
          );
          const nativeWindow = TmuxWindow(
            index: 1,
            id: '@1',
            name: 'Copilot',
            isActive: false,
            nativeAcpBridgeId: bridgeId,
            nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
            currentPath: '/work/MonkeySSH',
          );
          var selectAttempts = 0;
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => const [shellWindow, nativeWindow]);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            selectAttempts++;
            if (selectAttempts == 1) {
              throw Exception('transient select-window failure');
            }
          });
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await _settle(tester);

          final activeNativeWindows = [
            shellWindow.copyWith(isActive: false),
            nativeWindow.copyWith(isActive: true),
          ];
          windowEvents.add(TmuxWindowListEvent(activeNativeWindows));
          await _settle(tester);

          expect(selectAttempts, 1);
          expect(find.byType(AgentChatScreen), findsNothing);

          // A subsequent window update for the same bridge must retry opening
          // instead of skipping it as already auto-opened.
          windowEvents.add(
            TmuxWindowListEvent([
              shellWindow.copyWith(isActive: false),
              const TmuxWindow(
                index: 1,
                id: '@1',
                name: 'Copilot 2',
                isActive: true,
                nativeAcpBridgeId: bridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
                currentPath: '/work/MonkeySSH',
              ),
            ]),
          );
          await _settle(tester);

          expect(selectAttempts, 2);
          expect(find.byType(AgentChatScreen), findsOneWidget);
        },
      );

      testWidgets(
        'unmatched ACP notification with named workspace opens a fresh '
        'connection instead of reusing a connection in another workspace',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final freshClient = _MockSshClient();
          final freshShell = _MockShellChannel();
          final freshStdout = StreamController<Uint8List>.broadcast();
          final freshStderr = StreamController<Uint8List>.broadcast();
          addTearDown(() async {
            await freshStdout.close();
            await freshStderr.close();
          });
          when(() => freshShell.stdout).thenAnswer((_) => freshStdout.stream);
          when(() => freshShell.stderr).thenAnswer((_) => freshStderr.stream);
          when(() => freshShell.done)
              .thenAnswer((_) => Completer<void>().future);
          when(() => freshShell.write(any())).thenAnswer((_) {});
          when(() => freshShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(freshShell.close).thenAnswer((_) {});
          when(() => freshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => freshShell);
          when(() => freshClient.shell(pty: _interactivePty()))
              .thenAnswer((_) async => freshShell);

          const bridgeId = 'aaaa9999bbbb8888cccc7777dddd6666';
          final targetKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: bridgeId,
            acpSessionId: 'work-target-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: targetKey,
                title: 'Work chat',
                cwd: '/work/MonkeySSH',
              ),
            ],
          );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'other',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          // Existing healthy connection is attached to a different workspace.
          session
            ..getOrCreateTerminal()
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'other';

          final freshSession = SshSession(
            connectionId: session.connectionId + 1,
            hostId: host.id,
            client: freshClient,
            config: session.config,
          );
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: freshSession,
            reuseExistingOnConnect: true,
          )..disconnectedConnectionIds.add(freshSession.connectionId);

          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(() => monkeyMuxService.listWindows(session, 'other')).thenAnswer(
            (_) async => const [
              TmuxWindow(
                index: 0,
                id: '@9',
                name: 'other-shell',
                isActive: true,
              ),
            ],
          );
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              freshSession,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.279',
            ),
          );
          const workWindows = [
            TmuxWindow(
              index: 0,
              id: '@2',
              name: 'Copilot',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.copilotCli,
              currentPath: '/work/MonkeySSH',
            ),
          ];
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              freshSession,
              'work',
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(freshSession, 'work'))
              .thenAnswer((_) async => workWindows);
          when(() => monkeyMuxService.watchWindowChanges(freshSession, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              freshSession,
              'work',
              any(),
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(freshSession))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            resolveConnection: true,
            openedFromNotification: true,
            initialTmuxSessionName: 'work',
            initialTmuxWindowIndex: 0,
            initialTmuxWindowId: '@2',
            initialNativeAcpSessionKey: targetKey,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
            ],
          );
          await _settle(tester);

          expect(activeSessions.connectForceNewValues, [true]);
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .acpSessionId,
            targetKey.acpSessionId,
          );
        },
      );

      // A native chat over a shell window hides the terminal, which drops
      // output instead of parsing it, including the replay of a window created
      // from the chat. Returning must not leave the screen from before it.
      String firstTerminalLine() =>
          session.terminal!.buffer.lines[0].getText().trimRight();

      Future<_MockMonkeyMuxService> pumpNativeChatOverShell(
        WidgetTester tester, {
        String? hiddenOutput,
      }) async {
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const bridgeId = '0123456789abcdef0123456789abcdef';
        final key = fakeAcpKey(
          hostId: host.id,
          providerId: AcpBuiltinProviderIds.pi,
          bridgeId: bridgeId,
          acpSessionId: 'native-session',
        );
        final acpManager = FakeAcpSessionManager(
          sessions: [fakeAcpSession(key: key, providerLabel: 'Pi')],
        );
        addTearDown(acpManager.dispose);
        session.activeNativeAcpSessionKey = key;
        addTearDown(() => session.activeNativeAcpSessionKey = null);
        host = _buildHost(
          id: host.id,
          tmuxSessionName: 'work',
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        when(() => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'))
            .thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
          (_) async => const [
            TmuxWindow(index: 0, id: '@1', name: 'zsh', isActive: true),
            TmuxWindow(
              index: 1,
              id: '@2',
              name: 'Pi',
              isActive: false,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.pi,
            ),
            TmuxWindow(index: 2, id: '@3', name: 'build', isActive: false),
          ],
        );
        when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        await pumpScreen(
          tester,
          tmuxService: tmuxService,
          monkeyMuxService: monkeyMuxService,
          acpSessionManager: acpManager,
        );
        await _settle(tester);
        expect(find.byType(AgentChatScreen), findsOneWidget);
        if (hiddenOutput != null) {
          final before = firstTerminalLine();
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode(hiddenOutput)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          expect(firstTerminalLine(), before);
        }
        return monkeyMuxService;
      }

      Future<bool> Function() activeWindowReplay(
        _MockMonkeyMuxService monkeyMuxService,
      ) =>
          () => monkeyMuxService.replayActiveWindow(
            session,
            'work',
            clientImageSignatures: any(named: 'clientImageSignatures'),
          );

      Future<void> Function() selectionOf(
        _MockMonkeyMuxService monkeyMuxService,
        int index,
        String windowId,
      ) =>
          () => monkeyMuxService.selectWindow(
            session,
            'work',
            index,
            windowId: windowId,
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          );

      Future<void> leaveNativeChat(WidgetTester tester) async {
        tester
            .widget<AgentChatScreen>(find.byType(AgentChatScreen))
            .onExitEmbedded!();
        await _settle(tester);
        expect(find.byType(AgentChatScreen), findsNothing);
      }

      testWidgets(
        'returning from a native chat that missed nothing requests no replay',
        (tester) async {
          final monkeyMuxService = await pumpNativeChatOverShell(tester);
          await leaveNativeChat(tester);

          verifyNever(activeWindowReplay(monkeyMuxService));
        },
      );

      testWidgets(
        'returning from a native chat asks MonkeyMux to replay output dropped '
        'while the chat was shown',
        (tester) async {
          final monkeyMuxService = await pumpNativeChatOverShell(
            tester,
            hiddenOutput: 'output nobody saw',
          );
          await leaveNativeChat(tester);

          verify(activeWindowReplay(monkeyMuxService)).called(1);
          verifyNever(selectionOf(monkeyMuxService, 0, '@1'));
        },
      );

      testWidgets(
        'switching windows from a native chat replays the active window, not '
        'the one it left',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final monkeyMuxService = await pumpNativeChatOverShell(
            tester,
            hiddenOutput: 'output nobody saw',
          );

          // The window list still calls @1 active when the terminal returns.
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-2')));
          await _settle(tester);
          expect(find.byType(AgentChatScreen), findsNothing);

          verify(selectionOf(monkeyMuxService, 2, '@3')).called(1);
          verify(activeWindowReplay(monkeyMuxService)).called(1);
          verifyNever(selectionOf(monkeyMuxService, 0, '@1'));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'MonkeyMux learns the app went away before the attach landed',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final windows = Completer<List<TmuxWindow>>();
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) => windows.future);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          final hiddenStates = <bool>[];
          when(
            () => monkeyMuxService.setClientHidden(
              session,
              'work',
              hidden: any(named: 'hidden'),
            ),
          ).thenAnswer(
            (invocation) =>
                hiddenStates.add(invocation.namedArguments[#hidden] as bool),
          );
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
          );
          await tester.pump();
          await tester.pump();
          expect(session.remoteMuxBackend, isNot(RemoteMuxBackend.monkeyMux));

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();
          windows.complete(const [
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
          ]);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(session.remoteMuxBackend, RemoteMuxBackend.monkeyMux);
          expect(hiddenStates, [true]);

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await _settle(tester);
          expect(hiddenStates.last, isFalse);
        },
      );

      testWidgets('Pi handle follows live model-provider changes', (
        tester,
      ) async {
        final usageService = _MockAgentManagementService();
        when(
          () => usageService.readUsageForTool(
            session,
            AgentLaunchTool.pi,
            shouldContinue: any(named: 'shouldContinue'),
          ),
        ).thenAnswer(
          (_) async => AgentUsage(
            status: AgentUsageStatus.available,
            checkedAt: DateTime.now(),
            windows: const [
              AgentUsageWindow(label: 'Anthropic · Weekly', usedPercent: 20),
              AgentUsageWindow(label: 'OpenAI Codex · Weekly', usedPercent: 17),
            ],
          ),
        );
        final tmuxService = _MockTmuxService();
        final monkeyMuxService = _MockMonkeyMuxService();
        const bridgeId = '0123456789abcdef0123456789abcdef';
        final key = fakeAcpKey(
          hostId: host.id,
          providerId: AcpBuiltinProviderIds.pi,
          bridgeId: bridgeId,
          acpSessionId: 'native-session',
        );
        AcpSelectConfigOption modelOption(String value) =>
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: value,
            );
        final initial = fakeAcpSession(
          key: key,
          providerLabel: 'Pi',
          configOptions: [modelOption('anthropic/claude')],
        );
        final acpManager = FakeAcpSessionManager(sessions: [initial]);
        addTearDown(acpManager.dispose);
        session.activeNativeAcpSessionKey = key;
        addTearDown(() => session.activeNativeAcpSessionKey = null);
        host = _buildHost(
          id: host.id,
          tmuxSessionName: 'work',
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        when(() => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'))
            .thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
          (_) async => const [
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'Pi',
              isActive: true,
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.pi,
            ),
          ],
        );
        when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        await pumpScreen(
          tester,
          tmuxService: tmuxService,
          monkeyMuxService: monkeyMuxService,
          acpSessionManager: acpManager,
          agentManagementService: usageService,
        );
        await _settle(tester);
        expect(find.byType(SplitUsageRing), findsOneWidget);
        expect(
          tester
              .widget<SplitUsageRing>(find.byType(SplitUsageRing))
              .rings
              .weekly,
          80,
        );
        final icon = find.byType(AgentUsageRingIcon);
        expect(icon, findsOneWidget);
        expect(
          tester.widget<AgentUsageRingIcon>(icon).modelProvider,
          'anthropic',
        );
        acpManager.emit(
          AcpSessionManagerState(
            sessions: [
              initial.copyWith(
                configOptions: [modelOption('openai-codex/gpt')],
              ),
            ],
          ),
        );
        await _settle(tester);
        expect(
          tester.widget<AgentUsageRingIcon>(icon).modelProvider,
          'openai-codex',
        );
        expect(
          tester
              .widget<SplitUsageRing>(find.byType(SplitUsageRing))
              .rings
              .weekly,
          83,
        );
        acpManager.emit(
          AcpSessionManagerState(
            sessions: [
              initial.copyWith(configOptions: [modelOption('unknown/model')]),
            ],
          ),
        );
        await _settle(tester);
        expect(tester.widget<AgentUsageRingIcon>(icon).modelProvider, isNull);
        expect(find.byType(SplitUsageRing), findsNothing);
      });

      for (final boundWindow in [false, true]) {
        for (final nativeReplacement in [false, true]) {
          for (final navigationDuringRestore in [false, true]) {
            for (final lookupMode in [0, 1, 2]) {
              final failSelectionLookup = lookupMode == 1;
              final staleListDuringClose = lookupMode == 2;
              for (final attachNavigationMode in [
                0,
                1,
                2,
                3,
                4,
                5,
                6,
                7,
                8,
                9,
                10,
                11,
                12,
                14,
                15,
                16,
                17,
                20,
              ]) {
                final navigationDuringClose = attachNavigationMode == 3;
                final navigationDuringTerminalSwitch =
                    attachNavigationMode == 4;
                final terminalSwitchFailure = attachNavigationMode == 12;
                final nativeWindowSwitchFailure = attachNavigationMode == 16;
                final queuedNativeWindowOpen = attachNavigationMode == 17;
                final navigationDuringLaunch = attachNavigationMode == 5;
                final navigationDuringLaunchCancelled =
                    attachNavigationMode == 6;
                final navigationDuringLaunchFailure = attachNavigationMode == 7;
                final launchBeforeClose = attachNavigationMode == 15;
                final rekeyDuringClose = attachNavigationMode == 8;
                final individualRekeyDuringClose = attachNavigationMode == 14;
                final individualRekeyWhileStopping = attachNavigationMode == 20;
                final initializingWindowClose =
                    attachNavigationMode == 9 || attachNavigationMode == 11;
                final individualRekeyRace =
                    individualRekeyDuringClose || individualRekeyWhileStopping;
                final individualSiblingClose = attachNavigationMode == 10;
                final explicitExitDuringRecovery = attachNavigationMode == 11;
                final navigationDuringLaunchResult =
                    navigationDuringLaunch ||
                    navigationDuringLaunchCancelled ||
                    navigationDuringLaunchFailure;
                final navigationDuringAttach =
                    attachNavigationMode == 1 ||
                    attachNavigationMode == 2 ||
                    queuedNativeWindowOpen;
                final reselectOpeningDuringAttach = attachNavigationMode == 2;
                if (navigationDuringRestore && failSelectionLookup) {
                  continue;
                }
                if (staleListDuringClose &&
                    (navigationDuringRestore || navigationDuringAttach)) {
                  continue;
                }
                if (navigationDuringClose &&
                    (!boundWindow ||
                        navigationDuringRestore ||
                        lookupMode != 0)) {
                  continue;
                }
                if (navigationDuringTerminalSwitch &&
                    (!navigationDuringRestore ||
                        !nativeReplacement ||
                        lookupMode != 0)) {
                  continue;
                }
                if (terminalSwitchFailure &&
                    (!boundWindow ||
                        !navigationDuringRestore ||
                        !nativeReplacement ||
                        lookupMode != 0)) {
                  continue;
                }
                if (nativeWindowSwitchFailure &&
                    (!boundWindow ||
                        !navigationDuringRestore ||
                        !nativeReplacement ||
                        lookupMode != 0)) {
                  continue;
                }
                if (queuedNativeWindowOpen &&
                    (boundWindow ||
                        navigationDuringRestore ||
                        !nativeReplacement ||
                        lookupMode != 0)) {
                  continue;
                }
                if (launchBeforeClose &&
                    (boundWindow ||
                        !nativeReplacement ||
                        navigationDuringRestore ||
                        navigationDuringAttach ||
                        lookupMode != 0)) {
                  continue;
                }
                if (navigationDuringLaunchResult &&
                    (!navigationDuringRestore ||
                        !nativeReplacement ||
                        boundWindow ||
                        lookupMode != 0)) {
                  continue;
                }
                if (individualSiblingClose &&
                    (boundWindow ||
                        nativeReplacement ||
                        navigationDuringRestore ||
                        lookupMode != 0)) {
                  continue;
                }
                if (individualRekeyRace &&
                    (boundWindow ||
                        nativeReplacement ||
                        navigationDuringRestore ||
                        lookupMode != 0)) {
                  continue;
                }
                if (explicitExitDuringRecovery &&
                    (!boundWindow ||
                        !nativeReplacement ||
                        !navigationDuringRestore ||
                        lookupMode != 0)) {
                  continue;
                }
                if ((rekeyDuringClose || initializingWindowClose) &&
                    (!boundWindow ||
                        !nativeReplacement ||
                        (navigationDuringRestore &&
                            !explicitExitDuringRecovery) ||
                        lookupMode != 0)) {
                  continue;
                }
                if (navigationDuringAttach &&
                    (boundWindow ||
                        navigationDuringRestore ||
                        !nativeReplacement ||
                        failSelectionLookup)) {
                  continue;
                }
                testWidgets(
                  'closing active native chat opens the server-selected '
                  '${nativeReplacement ? 'native chat' : 'terminal'} '
                  'with bound window $boundWindow, navigation race '
                  '$navigationDuringRestore, attach race '
                  '$navigationDuringAttach, reselect opening '
                  '$reselectOpeningDuringAttach, close race '
                  '$navigationDuringClose, terminal switch race '
                  '$navigationDuringTerminalSwitch, launch race '
                  '$navigationDuringLaunch, cancelled launch race '
                  '$navigationDuringLaunchCancelled, failed launch race '
                  '$navigationDuringLaunchFailure, launch before close '
                  '$launchBeforeClose, close rekey race '
                  '$rekeyDuringClose, individual rekey '
                  '$individualRekeyDuringClose, individual rekey while stopping '
                  '$individualRekeyWhileStopping, initializing close '
                  '$initializingWindowClose, sibling close '
                  '$individualSiblingClose, explicit exit '
                  '$explicitExitDuringRecovery, native window selection '
                  'failure $nativeWindowSwitchFailure, terminal switch failure '
                  '$terminalSwitchFailure, queued native window open '
                  '$queuedNativeWindowOpen, stale list '
                  '$staleListDuringClose, lookup failure $failSelectionLookup',
                  (tester) async {
                    await tester.binding.setSurfaceSize(const Size(1100, 800));
                    addTearDown(() => tester.binding.setSurfaceSize(null));
                    final closingKey = fakeAcpKey(
                      hostId: host.id,
                      bridgeId: 'closing-bridge',
                      acpSessionId:
                          rekeyDuringClose ||
                              individualRekeyRace ||
                              initializingWindowClose
                          ? ''
                          : 'closing-session',
                    );
                    final namedClosingKey = fakeAcpKey(
                      hostId: host.id,
                      bridgeId: closingKey.bridgeId,
                      acpSessionId: 'named-closing-session',
                    );
                    final siblingKey = fakeAcpKey(
                      hostId: host.id,
                      bridgeId: closingKey.bridgeId,
                      acpSessionId: 'displayed-sibling-session',
                    );
                    final replacementKey = fakeAcpKey(
                      hostId: host.id,
                      bridgeId: 'remaining-bridge',
                      acpSessionId: 'remaining-session',
                    );
                    final newerKey = fakeAcpKey(
                      hostId: host.id,
                      bridgeId: 'newer-bridge',
                      acpSessionId: 'newer-session',
                    );
                    final launchedKey = fakeAcpKey(
                      hostId: host.id,
                      providerId: kAcpAnyAgentProviderId,
                      bridgeId: 'launched-bridge',
                      acpSessionId: 'launched-session',
                    );
                    final initialSessions = [
                      fakeAcpSession(
                        key: closingKey,
                        title: 'Closing chat',
                        status:
                            rekeyDuringClose ||
                                individualRekeyRace ||
                                initializingWindowClose
                            ? AcpConnectionStatus.initializing
                            : AcpConnectionStatus.ready,
                      ),
                      if (individualSiblingClose)
                        fakeAcpSession(
                          key: siblingKey,
                          title: 'Displayed sibling chat',
                        ),
                      fakeAcpSession(
                        key: replacementKey,
                        title: 'Remaining chat',
                      ),
                      fakeAcpSession(key: newerKey, title: 'Newer chat'),
                    ];
                    final gatedStopManager = individualRekeyRace
                        ? _GatedStopAcpSessionManager(sessions: initialSessions)
                        : null;
                    final gatedLaunchManager =
                        navigationDuringLaunchResult || launchBeforeClose
                        ? _GatedNativeAcpLaunchSessionManager(
                            sessions: initialSessions,
                          )
                        : null;
                    final acpManager =
                        gatedLaunchManager ??
                        gatedStopManager ??
                        FakeAcpSessionManager(sessions: initialSessions);
                    if (explicitExitDuringRecovery) {
                      acpManager.setupFailures[closingKey.value] =
                          const AcpSetupFailure(
                            error: AcpSessionError(
                              kind: AcpSessionErrorKind.providerExited,
                              message: 'The native agent process exited.',
                            ),
                            providerLabel: 'Pi',
                          );
                    }
                    if (gatedLaunchManager != null) {
                      gatedLaunchManager
                        ..startSetupState =
                            navigationDuringLaunch || launchBeforeClose
                            ? fakeAcpSession(
                                key: launchedKey,
                                title: 'Launched chat',
                              )
                            : null
                        ..startNewSessionResult =
                            navigationDuringLaunchCancelled
                            ? const AcpSessionLaunchFailed(
                                null,
                                AcpSessionError(
                                  kind: AcpSessionErrorKind.cancelled,
                                  message: 'launch cancelled',
                                ),
                              )
                            : navigationDuringLaunchFailure
                            ? const AcpSessionLaunchFailed(
                                null,
                                AcpSessionError(
                                  kind: AcpSessionErrorKind.unknown,
                                  message: 'launch failed',
                                ),
                              )
                            : AcpSessionLaunchStarted(launchedKey);
                    }
                    addTearDown(acpManager.dispose);
                    final tmuxService = _MockTmuxService();
                    final monkeyMuxService = _MockMonkeyMuxService();
                    host = _buildHost(
                      id: host.id,
                      tmuxSessionName: 'work',
                      remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                    );
                    session.activeNativeAcpSessionKey = individualSiblingClose
                        ? siblingKey
                        : closingKey;
                    addTearDown(() => session.activeNativeAcpSessionKey = null);
                    const terminalWindow = TmuxWindow(
                      index: 0,
                      id: '@1',
                      name: 'shell',
                      isActive: true,
                    );
                    final closingWindow = TmuxWindow(
                      index: 1,
                      id: '@2',
                      name: 'Closing chat',
                      isActive: false,
                      nativeAcpBridgeId: closingKey.bridgeId,
                      nativeAcpProviderId: closingKey.providerId,
                    );
                    final replacementWindow = TmuxWindow(
                      index: 2,
                      id: '@3',
                      name: 'Remaining chat',
                      isActive: false,
                      nativeAcpBridgeId: replacementKey.bridgeId,
                      nativeAcpProviderId: replacementKey.providerId,
                    );
                    final newerWindow = TmuxWindow(
                      index: 3,
                      id: '@4',
                      name: 'Newer chat',
                      isActive: false,
                      nativeAcpBridgeId: newerKey.bridgeId,
                      nativeAcpProviderId: newerKey.providerId,
                    );
                    var windows = [
                      terminalWindow,
                      if (boundWindow) closingWindow,
                      replacementWindow,
                      if (navigationDuringTerminalSwitch ||
                          queuedNativeWindowOpen)
                        newerWindow,
                    ];
                    var failNextSelectionLookup = false;
                    var gateNextSelectionLookup = false;
                    var selectionLookupStarted = false;
                    final selectionLookup = Completer<List<TmuxWindow>>();
                    final windowChanges =
                        navigationDuringTerminalSwitch || terminalSwitchFailure
                        ? StreamController<TmuxWindowChangeEvent>.broadcast()
                        : null;
                    if (windowChanges != null) {
                      addTearDown(windowChanges.close);
                    }
                    Completer<List<TmuxWindow>>? pendingListRequest;
                    var refreshLookupStarted = false;
                    var gateNextWindowSelection = false;
                    var windowSelectionStarted = false;
                    final windowSelection = Completer<void>();
                    var queuedWindowSelectionStarted = false;
                    final queuedWindowSelection = Completer<void>();
                    var gateNextWindowClose = false;
                    var windowCloseStarted = false;
                    final windowClose = Completer<void>();
                    var gateTerminalWindowSelection = false;
                    var terminalWindowSelectionStarted = false;
                    final terminalWindowSelection = Completer<void>();
                    var replacementWindowSelectionCount = 0;
                    when(() => tmuxService.prefetchInstalledAgentTools(session))
                        .thenAnswer((_) async {});
                    when(() => tmuxService.detectInstalledAgentTools(session))
                        .thenAnswer((_) async => <AgentLaunchTool>{});
                    when(
                      () => monkeyMuxService.hasForegroundClientOrThrow(
                        session,
                        'work',
                      ),
                    ).thenAnswer((_) async => true);
                    when(() => monkeyMuxService.listWindows(session, 'work'))
                        .thenAnswer((_) async {
                          final pending = pendingListRequest;
                          if (pending != null) {
                            return pending.future;
                          }
                          return windows;
                        });
                    when(() => monkeyMuxService.refreshWindows(session, 'work'))
                        .thenAnswer((_) async {
                          refreshLookupStarted = true;
                          final pending = pendingListRequest;
                          if (pending != null) {
                            await pending.future;
                            pendingListRequest = null;
                          }
                          if (failNextSelectionLookup) {
                            failNextSelectionLookup = false;
                            throw Exception('window list unavailable');
                          }
                          if (gateNextSelectionLookup) {
                            gateNextSelectionLookup = false;
                            selectionLookupStarted = true;
                            return selectionLookup.future;
                          }
                          return windows;
                        });
                    when(
                      () =>
                          monkeyMuxService.watchWindowChanges(session, 'work'),
                    ).thenAnswer(
                      (_) =>
                          windowChanges?.stream ??
                          const Stream<TmuxWindowChangeEvent>.empty(),
                    );
                    when(
                      () => monkeyMuxService.selectWindow(
                        session,
                        'work',
                        2,
                        windowId: any(named: 'windowId'),
                        extraFlags: any(named: 'extraFlags'),
                        clientImageSignatures: any(
                          named: 'clientImageSignatures',
                        ),
                        suppressReplay: any(named: 'suppressReplay'),
                      ),
                    ).thenAnswer((_) async {
                      replacementWindowSelectionCount++;
                      if (gateNextWindowSelection) {
                        gateNextWindowSelection = false;
                        windowSelectionStarted = true;
                        await windowSelection.future;
                      }
                    });
                    when(
                      () => monkeyMuxService.selectWindow(
                        session,
                        'work',
                        3,
                        windowId: '@4',
                        extraFlags: any(named: 'extraFlags'),
                        clientImageSignatures: any(
                          named: 'clientImageSignatures',
                        ),
                        suppressReplay: any(named: 'suppressReplay'),
                      ),
                    ).thenAnswer((_) async {
                      if (queuedNativeWindowOpen) {
                        queuedWindowSelectionStarted = true;
                        await queuedWindowSelection.future;
                      }
                    });
                    when(
                      () => monkeyMuxService.selectWindow(
                        session,
                        'work',
                        0,
                        windowId: '@1',
                        extraFlags: any(named: 'extraFlags'),
                        clientImageSignatures: any(
                          named: 'clientImageSignatures',
                        ),
                        suppressReplay: any(named: 'suppressReplay'),
                      ),
                    ).thenAnswer((_) async {
                      if (gateTerminalWindowSelection) {
                        gateTerminalWindowSelection = false;
                        terminalWindowSelectionStarted = true;
                        await terminalWindowSelection.future;
                      }
                    });
                    when(
                      () => monkeyMuxService.killWindow(
                        session,
                        'work',
                        1,
                        windowId: '@2',
                        extraFlags: any(named: 'extraFlags'),
                      ),
                    ).thenAnswer((_) async {
                      if (gateNextWindowClose) {
                        gateNextWindowClose = false;
                        windowCloseStarted = true;
                        await windowClose.future;
                      }
                    });

                    final goRouter =
                        navigationDuringLaunchResult || launchBeforeClose
                        ? GoRouter(
                            initialLocation: '/terminal',
                            routes: [
                              GoRoute(
                                path: '/terminal',
                                builder: (context, state) => TerminalScreen(
                                  hostId: host.id,
                                  connectionId: session.connectionId,
                                  initialTmuxSessionName: 'work',
                                ),
                              ),
                            ],
                          )
                        : null;
                    if (goRouter != null) {
                      addTearDown(goRouter.dispose);
                    }
                    await pumpScreen(
                      tester,
                      tmuxService: tmuxService,
                      monkeyMuxService: monkeyMuxService,
                      acpSessionManager: acpManager,
                      appShortcuts:
                          navigationDuringLaunch ||
                          launchBeforeClose ||
                          navigationDuringTerminalSwitch ||
                          terminalSwitchFailure,
                      goRouter: goRouter,
                    );
                    await _settle(tester);
                    expect(
                      tester
                          .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                          .bridgeId,
                      closingKey.bridgeId,
                    );
                    if (launchBeforeClose) {
                      final container = ProviderScope.containerOf(
                        tester.element(find.byType(TerminalScreen)),
                      );
                      await container
                          .read(acpAgentHandoffNotifierProvider.notifier)
                          .setEnabled(enabled: true);
                      await tester.drag(
                        find.byKey(
                          boundWindow
                              ? const ValueKey('tmux-sidebar-window-1')
                              : ValueKey(
                                  'monkeymux-sidebar-acp-${closingKey.value}',
                                ),
                        ),
                        const Offset(80, 0),
                        kind: PointerDeviceKind.mouse,
                        touchSlopX: 0,
                      );
                      await tester.pump();
                      await tester.tap(find.text('New window'));
                      await _settle(tester);
                      await tester.tap(find.text('Any agent'));
                      await tester.pump();
                      await gatedLaunchManager!.startRequested.future;
                      await tester.drag(
                        find.byKey(
                          boundWindow
                              ? const ValueKey('tmux-sidebar-window-1')
                              : ValueKey(
                                  'monkeymux-sidebar-acp-${closingKey.value}',
                                ),
                        ),
                        const Offset(80, 0),
                        kind: PointerDeviceKind.mouse,
                        touchSlopX: 0,
                      );
                      await tester.pump();
                    } else {
                      await tester.drag(
                        find.byKey(
                          boundWindow
                              ? const ValueKey('tmux-sidebar-window-1')
                              : ValueKey(
                                  'monkeymux-sidebar-acp-${closingKey.value}',
                                ),
                        ),
                        const Offset(80, 0),
                        kind: PointerDeviceKind.mouse,
                        touchSlopX: 0,
                      );
                      await tester.pump();
                    }
                    final closingRow = find.byKey(
                      boundWindow
                          ? const ValueKey('monkeymux-window-1')
                          : ValueKey(('native-session', closingKey)),
                    );
                    // No watch event: close must read the new server selection,
                    // rather than opening a terminal from its stale window snapshot.
                    windows = [
                      terminalWindow.copyWith(isActive: !nativeReplacement),
                      replacementWindow.copyWith(isActive: nativeReplacement),
                      if (navigationDuringTerminalSwitch ||
                          terminalSwitchFailure ||
                          queuedNativeWindowOpen)
                        newerWindow,
                    ];
                    if (staleListDuringClose) {
                      pendingListRequest = Completer<List<TmuxWindow>>();
                      unawaited(monkeyMuxService.listWindows(session, 'work'));
                    }
                    await tester.tap(
                      find.descendant(
                        of: closingRow,
                        matching: findTooltip('Close window'),
                      ),
                    );
                    await _settle(tester);
                    if (find.text('Close window?').evaluate().isNotEmpty) {
                      failNextSelectionLookup = failSelectionLookup;
                      gateNextSelectionLookup = navigationDuringRestore;
                      gateNextWindowSelection =
                          navigationDuringAttach ||
                          nativeWindowSwitchFailure ||
                          queuedNativeWindowOpen;
                      gateNextWindowClose =
                          navigationDuringClose || rekeyDuringClose;
                      gateTerminalWindowSelection =
                          navigationDuringTerminalSwitch ||
                          terminalSwitchFailure;
                      if (individualRekeyDuringClose) {
                        acpManager
                          ..recordSessionKeySuccessor(
                            closingKey,
                            namedClosingKey,
                          )
                          ..emit(
                            AcpSessionManagerState(
                              sessions: [
                                fakeAcpSession(
                                  key: namedClosingKey,
                                  title: 'Closing chat',
                                ),
                                fakeAcpSession(
                                  key: replacementKey,
                                  title: 'Remaining chat',
                                ),
                                fakeAcpSession(
                                  key: newerKey,
                                  title: 'Newer chat',
                                ),
                              ],
                            ),
                          );
                        await _settle(tester);
                        expect(
                          session.activeNativeAcpSessionKey,
                          namedClosingKey,
                        );
                      }
                      await tester.tap(
                        find.widgetWithText(FilledButton, 'Close window'),
                      );
                    }
                    if (navigationDuringClose ||
                        rekeyDuringClose ||
                        individualRekeyRace) {
                      for (
                        var i = 0;
                        i < 20 &&
                            !(individualRekeyRace
                                ? gatedStopManager!.stopRequested.isCompleted
                                : windowCloseStarted);
                        i++
                      ) {
                        await tester.pump(const Duration(milliseconds: 50));
                      }
                      expect(
                        individualRekeyRace
                            ? gatedStopManager!.stopRequested.isCompleted
                            : windowCloseStarted,
                        isTrue,
                      );
                      if (individualRekeyWhileStopping) {
                        acpManager
                          ..recordSessionKeySuccessor(
                            closingKey,
                            namedClosingKey,
                          )
                          ..emit(
                            AcpSessionManagerState(
                              sessions: [
                                fakeAcpSession(
                                  key: namedClosingKey,
                                  title: 'Closing chat',
                                ),
                                fakeAcpSession(
                                  key: replacementKey,
                                  title: 'Remaining chat',
                                ),
                                fakeAcpSession(
                                  key: newerKey,
                                  title: 'Newer chat',
                                ),
                              ],
                            ),
                          );
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .onSessionRekeyed!(closingKey, namedClosingKey);
                        await _settle(tester);
                        expect(
                          session.activeNativeAcpSessionKey,
                          namedClosingKey,
                        );
                      }
                      if (individualRekeyRace) {
                        tester
                            .widget<MuxWindowRow>(
                              find.byKey(
                                ValueKey(('native-session', namedClosingKey)),
                              ),
                            )
                            .onTap();
                        await tester.pump();
                      }
                      if (navigationDuringClose) {
                        tester
                            .widget<MuxWindowRow>(
                              find.byKey(
                                ValueKey(('native-session', newerKey)),
                              ),
                            )
                            .onTap();
                        await tester.pump();
                      } else {
                        if (!individualRekeyRace) {
                          acpManager.emit(
                            AcpSessionManagerState(
                              sessions: [
                                fakeAcpSession(
                                  key: namedClosingKey,
                                  title: 'Closing chat',
                                ),
                                fakeAcpSession(
                                  key: replacementKey,
                                  title: 'Remaining chat',
                                ),
                                fakeAcpSession(
                                  key: newerKey,
                                  title: 'Newer chat',
                                ),
                              ],
                            ),
                          );
                        }
                        await _settle(tester);
                        expect(
                          session.activeNativeAcpSessionKey,
                          namedClosingKey,
                        );
                      }
                      if (individualRekeyRace) {
                        gatedStopManager!.stopGate.complete();
                      } else {
                        windowClose.complete();
                      }
                    }
                    if (staleListDuringClose) {
                      for (var i = 0; i < 20 && !refreshLookupStarted; i++) {
                        await tester.pump(const Duration(milliseconds: 50));
                      }
                      expect(refreshLookupStarted, isTrue);
                      pendingListRequest!.complete([
                        terminalWindow,
                        closingWindow.copyWith(isActive: true),
                        replacementWindow,
                      ]);
                    }
                    if (navigationDuringRestore) {
                      for (var i = 0; i < 20 && !selectionLookupStarted; i++) {
                        await tester.pump(const Duration(milliseconds: 50));
                      }
                      expect(selectionLookupStarted, isTrue);
                      if (nativeWindowSwitchFailure) {
                        final replacementRow = find.byKey(
                          muxWindowRowKey(replacementWindow),
                        );
                        expect(replacementRow, findsOneWidget);
                        tester.widget<MuxWindowRow>(replacementRow).onTap();
                        await tester.pump();
                        for (
                          var i = 0;
                          i < 20 && !windowSelectionStarted;
                          i++
                        ) {
                          await tester.pump(const Duration(milliseconds: 50));
                        }
                        expect(windowSelectionStarted, isTrue);
                        selectionLookup.complete(windows);
                        await tester.pump();
                        windowSelection.completeError(
                          Exception('native window selection failed'),
                        );
                        await _settle(tester);
                      } else if (explicitExitDuringRecovery) {
                        acpManager.emit(
                          AcpSessionManagerState(
                            sessions: [fakeAcpSession(key: replacementKey)],
                          ),
                        );
                        await tester.pump();
                        expect(find.text('Back to windows'), findsOneWidget);
                        await tester.tap(find.text('Back to windows'));
                        await _settle(tester);
                        selectionLookup.complete(windows);
                      } else if (navigationDuringTerminalSwitch) {
                        for (final key in [
                          LogicalKeyboardKey.controlLeft,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.keyS,
                        ]) {
                          await tester.sendKeyDownEvent(key);
                        }
                        for (final key in [
                          LogicalKeyboardKey.keyS,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.controlLeft,
                        ]) {
                          await tester.sendKeyUpEvent(key);
                        }
                        await _settle(tester);
                        final terminalRow = find.byKey(
                          muxWindowRowKey(terminalWindow),
                        );
                        expect(terminalRow, findsOneWidget);
                        tester.widget<MuxWindowRow>(terminalRow).onTap();
                        await tester.pump();
                        for (
                          var i = 0;
                          i < 20 && !terminalWindowSelectionStarted;
                          i++
                        ) {
                          await tester.pump(const Duration(milliseconds: 50));
                        }
                        expect(terminalWindowSelectionStarted, isTrue);
                        selectionLookup.complete(windows);
                        await tester.pump();
                        expect(replacementWindowSelectionCount, 0);
                        windowChanges!.add(
                          TmuxWindowListEvent([
                            terminalWindow.copyWith(isActive: false),
                            replacementWindow.copyWith(isActive: false),
                            newerWindow.copyWith(isActive: true),
                          ]),
                        );
                        for (var i = 0; i < 20; i++) {
                          await tester.pump(const Duration(milliseconds: 50));
                          final chat = find.byType(AgentChatScreen);
                          if (chat.evaluate().isNotEmpty &&
                              tester.widget<AgentChatScreen>(chat).bridgeId ==
                                  newerKey.bridgeId) {
                            break;
                          }
                        }
                        expect(
                          tester
                              .widget<AgentChatScreen>(
                                find.byType(AgentChatScreen),
                              )
                              .bridgeId,
                          newerKey.bridgeId,
                        );
                        terminalWindowSelection.complete();
                        await tester.pump();
                      } else if (terminalSwitchFailure) {
                        for (final key in [
                          LogicalKeyboardKey.controlLeft,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.keyS,
                        ]) {
                          await tester.sendKeyDownEvent(key);
                        }
                        for (final key in [
                          LogicalKeyboardKey.keyS,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.controlLeft,
                        ]) {
                          await tester.sendKeyUpEvent(key);
                        }
                        await _settle(tester);
                        final terminalRow = find.byKey(
                          muxWindowRowKey(terminalWindow),
                        );
                        expect(terminalRow, findsOneWidget);
                        tester.widget<MuxWindowRow>(terminalRow).onTap();
                        await tester.pump();
                        for (
                          var i = 0;
                          i < 20 && !terminalWindowSelectionStarted;
                          i++
                        ) {
                          await tester.pump(const Duration(milliseconds: 50));
                        }
                        expect(terminalWindowSelectionStarted, isTrue);
                        selectionLookup.complete(windows);
                        await tester.pump();
                        terminalWindowSelection.completeError(
                          Exception('terminal selection failed'),
                        );
                        await _settle(tester);
                      } else if (navigationDuringLaunchResult) {
                        final container = ProviderScope.containerOf(
                          tester.element(find.byType(TerminalScreen)),
                        );
                        await container
                            .read(acpAgentHandoffNotifierProvider.notifier)
                            .setEnabled(enabled: true);
                        for (final key in [
                          LogicalKeyboardKey.controlLeft,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.keyS,
                        ]) {
                          await tester.sendKeyDownEvent(key);
                        }
                        for (final key in [
                          LogicalKeyboardKey.keyS,
                          LogicalKeyboardKey.metaLeft,
                          LogicalKeyboardKey.controlLeft,
                        ]) {
                          await tester.sendKeyUpEvent(key);
                        }
                        await _settle(tester);
                        await tester.tap(find.text('New window'));
                        await _settle(tester);
                        await tester.tap(find.text('Any agent'));
                        await tester.pump();
                        await gatedLaunchManager!.startRequested.future;
                        selectionLookup.complete(windows);
                        await tester.pump();
                        expect(replacementWindowSelectionCount, 0);
                        gatedLaunchManager.startGate.complete();
                        await _settle(tester);
                      } else {
                        tester
                            .widget<MuxWindowRow>(
                              find.byKey(
                                ValueKey(('native-session', newerKey)),
                              ),
                            )
                            .onTap();
                        await tester.pump();
                        selectionLookup.complete(windows);
                      }
                    } else if (navigationDuringAttach) {
                      for (var i = 0; i < 20 && !windowSelectionStarted; i++) {
                        await tester.pump(const Duration(milliseconds: 50));
                      }
                      expect(windowSelectionStarted, isTrue);
                      if (queuedNativeWindowOpen) {
                        tester
                            .widget<ListTile>(
                              find.byKey(const ValueKey('monkeymux-window-3')),
                            )
                            .onTap!();
                        await tester.pump();
                        expect(replacementWindowSelectionCount, 1);
                      } else if (reselectOpeningDuringAttach) {
                        tester
                            .widget<ListTile>(
                              find.byKey(const ValueKey('monkeymux-window-2')),
                            )
                            .onTap!();
                      } else {
                        tester
                            .widget<MuxWindowRow>(
                              find.byKey(
                                ValueKey(('native-session', newerKey)),
                              ),
                            )
                            .onTap();
                      }
                      await tester.pump();
                      windowSelection.complete();
                      if (queuedNativeWindowOpen) {
                        for (
                          var i = 0;
                          i < 20 && !queuedWindowSelectionStarted;
                          i++
                        ) {
                          await tester.pump(const Duration(milliseconds: 50));
                        }
                        expect(queuedWindowSelectionStarted, isTrue);
                        queuedWindowSelection.complete();
                      }
                    }
                    if (launchBeforeClose) {
                      expect(refreshLookupStarted, isFalse);
                      gatedLaunchManager!.startGate.complete();
                      await _settle(tester);
                    }
                    await _settle(tester);

                    if (boundWindow) {
                      expect(acpManager.releasedMuxBridges, [
                        (hostId: host.id, bridgeId: closingKey.bridgeId),
                      ]);
                    } else {
                      expect(acpManager.stopped, [closingKey.value]);
                    }
                    if (individualSiblingClose) {
                      expect(session.activeNativeAcpSessionKey, siblingKey);
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .acpSessionId,
                        siblingKey.acpSessionId,
                      );
                      expect(replacementWindowSelectionCount, 0);
                    } else if (explicitExitDuringRecovery) {
                      expect(find.byType(AgentChatScreen), findsNothing);
                      expect(find.byType(MonkeyTerminalView), findsOneWidget);
                      expect(session.activeNativeAcpSessionKey, isNull);
                    } else if (nativeWindowSwitchFailure) {
                      expect(session.activeNativeAcpSessionKey, replacementKey);
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        replacementKey.bridgeId,
                      );
                      expect(replacementWindowSelectionCount, 2);
                    } else if (queuedNativeWindowOpen) {
                      expect(session.activeNativeAcpSessionKey, newerKey);
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        newerKey.bridgeId,
                      );
                      expect(replacementWindowSelectionCount, 1);
                    } else if (terminalSwitchFailure) {
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        replacementKey.bridgeId,
                      );
                      expect(session.activeNativeAcpSessionKey, replacementKey);
                    } else if (navigationDuringTerminalSwitch) {
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        newerKey.bridgeId,
                      );
                      expect(session.activeNativeAcpSessionKey, newerKey);
                    } else if (navigationDuringLaunch) {
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        launchedKey.bridgeId,
                      );
                      expect(session.activeNativeAcpSessionKey, launchedKey);
                    } else if (navigationDuringLaunchCancelled ||
                        navigationDuringLaunchFailure) {
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        replacementKey.bridgeId,
                      );
                      expect(session.activeNativeAcpSessionKey, replacementKey);
                    } else if (launchBeforeClose) {
                      expect(session.activeNativeAcpSessionKey, launchedKey);
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        launchedKey.bridgeId,
                      );
                      expect(replacementWindowSelectionCount, 0);
                    } else if (navigationDuringRestore ||
                        navigationDuringAttach ||
                        navigationDuringClose) {
                      final expectedKey = reselectOpeningDuringAttach
                          ? replacementKey
                          : newerKey;
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        expectedKey.bridgeId,
                      );
                      expect(session.activeNativeAcpSessionKey, expectedKey);
                    } else if (nativeReplacement && !failSelectionLookup) {
                      expect(
                        tester
                            .widget<AgentChatScreen>(
                              find.byType(AgentChatScreen),
                            )
                            .bridgeId,
                        replacementKey.bridgeId,
                      );
                      expect(find.byType(MonkeyTerminalView), findsNothing);
                      expect(session.activeNativeAcpSessionKey, replacementKey);
                    } else {
                      expect(find.byType(AgentChatScreen), findsNothing);
                      expect(find.byType(MonkeyTerminalView), findsOneWidget);
                      expect(session.activeNativeAcpSessionKey, isNull);
                      if (failSelectionLookup) {
                        expect(
                          find.text(
                            'The remaining window could not be opened. '
                            'Showing the terminal instead.',
                          ),
                          findsOneWidget,
                        );
                      }
                    }
                    await tester.pump(const Duration(seconds: 3));
                  },
                  variant: TargetPlatformVariant.only(TargetPlatform.android),
                );
              }
            }
          }
        }
      }

      testWidgets(
        'shows live native-session progress in its real MonkeyMux pane',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const bridgeId = '0123456789abcdef0123456789abcdef';
          final key = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: bridgeId,
            acpSessionId: 'native-session',
          );
          final workingSession = fakeAcpSession(
            key: key,
            providerLabel: 'Pi',
            title: 'Live native task',
            promptStatus: AcpPromptStatus.streaming,
            plan: const [
              AcpPlanEntry(
                content: 'done',
                priority: AcpPlanPriority.high,
                status: AcpPlanStatus.completed,
              ),
              AcpPlanEntry(
                content: 'next',
                priority: AcpPlanPriority.medium,
                status: AcpPlanStatus.inProgress,
              ),
            ],
          );
          final acpManager = FakeAcpSessionManager(sessions: [workingSession]);
          final closeWindowCompleter = Completer<void>();
          addTearDown(acpManager.dispose);
          const windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@1',
              name: 'shell',
              isActive: true,
              currentCommand: 'zsh',
            ),
            TmuxWindow(
              index: 1,
              id: '@2',
              name: 'Terminal Pi',
              isActive: false,
              currentCommand: 'pi',
              agentTool: AgentLaunchTool.pi,
            ),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'Pi',
              isActive: false,
              currentPath: '/home/dev/project',
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.pi,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.killWindow(
              session,
              'work',
              2,
              windowId: '@3',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => closeWindowCompleter.future);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await tester.pump();

          const collapsedKey = ValueKey('monkeymux-sidebar-progress-2');
          final collapsed = find.byKey(collapsedKey);
          expect(collapsed, findsOneWidget);
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: collapsed,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.5,
          );
          expect(findTooltip('Switch to Live native task'), findsOneWidget);
          const collapsedBadgeKey = ValueKey('monkeymux-sidebar-native-2');
          expect(find.byKey(collapsedBadgeKey), findsOneWidget);
          final collapsedBadgeSize = tester.getSize(
            find.byKey(collapsedBadgeKey),
          );

          await tester.drag(
            find.byKey(const ValueKey('tmux-sidebar-window-2')),
            const Offset(80, 0),
            kind: PointerDeviceKind.mouse,
            touchSlopX: 0,
          );
          await tester.pump();

          const expandedKey = ValueKey('monkeymux-window-progress-2');
          final expanded = find.byKey(expandedKey);
          expect(expanded, findsOneWidget);
          expect(find.text('Live native task'), findsOneWidget);
          const expandedBadgeKey = ValueKey('monkeymux-native-badge-2');
          expect(find.byKey(expandedBadgeKey), findsOneWidget);
          expect(
            collapsedBadgeSize,
            tester.getSize(find.byKey(expandedBadgeKey)),
          );
          final expandedIcon = find.ancestor(
            of: find.byKey(expandedBadgeKey),
            matching: find.byType(AcpNativeBadgeOverlay),
          );
          expect(expandedIcon, findsOneWidget);
          expect(
            tester
                .getRect(expandedIcon)
                .overlaps(tester.getRect(find.byKey(expandedBadgeKey))),
            isTrue,
            reason: 'the native badge overlays the agent icon',
          );
          final nativeRow = find.byKey(const ValueKey('monkeymux-window-2'));
          expect(
            find.descendant(of: nativeRow, matching: find.text('running')),
            findsOneWidget,
          );
          final nativeAgentIcon = tester.widget<AgentToolIcon>(
            find.byKey(const ValueKey('monkeymux-window-agent-icon-2')),
          );
          final terminalAgentIcon = tester.widget<AgentToolIcon>(
            find.byKey(const ValueKey('monkeymux-window-agent-icon-1')),
          );
          final scheme = Theme.of(tester.element(nativeRow)).colorScheme;
          expect(nativeAgentIcon.color, scheme.onSurfaceVariant);
          expect(terminalAgentIcon.color, nativeAgentIcon.color);
          expect(
            tester.widget<AcpNativeBadge>(find.byKey(expandedBadgeKey)).color,
            nativeAgentIcon.color,
          );
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: expanded,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.5,
          );

          acpManager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  key: key,
                  providerLabel: 'Pi',
                  title: 'Renamed native task',
                  promptStatus: AcpPromptStatus.streaming,
                ),
              ],
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('Live native task'), findsNothing);
          expect(find.text('Renamed native task'), findsOneWidget);
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: expanded,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            isNull,
          );

          acpManager.emit(
            AcpSessionManagerState(
              sessions: [fakeAcpSession(key: key, providerLabel: 'Pi')],
            ),
          );
          await tester.pump();
          expect(find.byKey(expandedKey), findsNothing);

          await tester.tap(
            find.descendant(
              of: find.byKey(const ValueKey('monkeymux-window-2')),
              matching: findTooltip('Close window'),
            ),
          );
          await _settle(tester);
          if (find.text('Close window?').evaluate().isNotEmpty) {
            await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
            await tester.pump();
          }
          await tester.pump();
          expect(find.text('Renamed native task'), findsNothing);

          acpManager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  key: key,
                  providerLabel: 'Pi',
                  title: 'Closing native task',
                  status: AcpConnectionStatus.reconnecting,
                ),
              ],
            ),
          );
          await tester.pump();
          expect(find.text('Closing native task'), findsNothing);
          expect(find.textContaining('reconnecting'), findsNothing);
          expect(find.byKey(ValueKey(('native-session', key))), findsNothing);
          expect(
            acpManager.releasedMuxBridges,
            isEmpty,
            reason: 'local ownership stays until remote close succeeds',
          );
          // Told before the close is sent: a setup it ends is no failure.
          expect(acpManager.closingMuxBridges, [
            (hostId: host.id, bridgeId: bridgeId),
          ]);

          closeWindowCompleter.complete();
          await tester.pump();
          await tester.pump();
          expect(acpManager.releasedMuxBridges, [
            (hostId: host.id, bridgeId: bridgeId),
          ]);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      for (final pro in [true, false]) {
        testWidgets(
          pro
              ? 'attaches other native windows in the background and opens '
                    'one without waiting'
              : 'leaves native windows for the user without Pro',
          (tester) async {
            await tester.binding.setSurfaceSize(const Size(1100, 800));
            addTearDown(() => tester.binding.setSurfaceSize(null));
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            final windowEvents = StreamController<TmuxWindowChangeEvent>();
            addTearDown(windowEvents.close);
            const codexBridgeId = '0123456789abcdef0123456789abcdef';
            const piBridgeId = 'abcdef0123456789abcdef0123456789';
            final codexKey = fakeAcpKey(
              hostId: host.id,
              providerId: AcpBuiltinProviderIds.codex,
              bridgeId: codexBridgeId,
              acpSessionId: 'codex-session',
            );
            MonkeyMuxAcpBridgeMetadata bridge(
              String id,
              String providerId,
              String sessionId,
              DateTime lastActivity,
            ) => MonkeyMuxAcpBridgeMetadata(
              id: id,
              providerId: providerId,
              sessionId: sessionId,
              cwd: '/home/dev/project',
              provider: providerId,
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: lastActivity,
              startedAt: DateTime(2026),
              nextSequence: 1,
            );
            final acpManager = FakeAcpSessionManager(isProUnlocked: pro)
              ..remoteBridges = [
                bridge(
                  piBridgeId,
                  AcpBuiltinProviderIds.pi,
                  'pi-session',
                  DateTime(2026),
                ),
                bridge(
                  codexBridgeId,
                  AcpBuiltinProviderIds.codex,
                  codexKey.acpSessionId,
                  DateTime(2026, 2),
                ),
              ]
              ..reconnectSessionResults.add(AcpSessionLaunchStarted(codexKey))
              ..reconnectSessionState = fakeAcpSession(
                key: codexKey,
                providerLabel: 'Codex',
              );
            addTearDown(acpManager.dispose);
            var windows = const <TmuxWindow>[
              TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
              TmuxWindow(
                index: 2,
                id: '@3',
                name: 'Codex',
                isActive: false,
                currentPath: '/home/dev/project',
                nativeAcpBridgeId: codexBridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.codex,
              ),
              TmuxWindow(
                index: 3,
                id: '@4',
                name: 'Pi',
                isActive: false,
                currentPath: '/home/dev/project',
                nativeAcpBridgeId: piBridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.pi,
              ),
            ];
            host = _buildHost(
              id: host.id,
              tmuxSessionName: 'work',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            );
            when(
              () =>
                  monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, 'work'))
                .thenAnswer((_) async => windows);
            when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
                .thenAnswer((_) => windowEvents.stream);
            when(
              () => monkeyMuxService.selectWindow(
                session,
                'work',
                2,
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
                suppressReplay: any(named: 'suppressReplay'),
              ),
            ).thenAnswer((_) async {
              windows = [
                for (final window in windows)
                  window.copyWith(isActive: window.index == 2),
              ];
              for (final window in windows) {
                windowEvents.add(TmuxWindowSnapshotEvent(window));
              }
            });
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});

            await pumpScreen(
              tester,
              tmuxService: tmuxService,
              monkeyMuxService: monkeyMuxService,
              acpSessionManager: acpManager,
              monetizationState: pro
                  ? _proMonetizationState
                  : _freeMonetizationState,
            );
            for (
              var attempt = 0;
              attempt < 20 && acpManager.reconnects.length < 2;
              attempt++
            ) {
              await tester.pump(const Duration(milliseconds: 100));
            }
            if (!pro) {
              expect(acpManager.reconnects, isEmpty);
              return;
            }

            // The most recently active window goes first, and neither takes
            // the screen from the shell.
            expect(
              [for (final call in acpManager.reconnects) call.bridgeId],
              [codexBridgeId, piBridgeId],
            );
            expect(acpManager.reconnectSelectOnSuccess, [false, false]);
            expect(
              acpManager.reconnectKnownBridges.map((bridge) => bridge?.id),
              [codexBridgeId, piBridgeId],
            );
            expect(session.activeNativeAcpSessionKey, isNull);
            verifyNever(
              () => monkeyMuxService.selectWindow(
                session,
                'work',
                2,
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
                suppressReplay: any(named: 'suppressReplay'),
              ),
            );

            // Selecting the attached window opens it without another attach.
            await tester.tap(
              find.byKey(const ValueKey('tmux-sidebar-window-2')),
            );
            for (
              var attempt = 0;
              attempt < 20 && session.activeNativeAcpSessionKey == null;
              attempt++
            ) {
              await tester.pump(const Duration(milliseconds: 50));
            }
            expect(session.activeNativeAcpSessionKey, codexKey);
            expect(acpManager.reconnects, hasLength(2));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.macOS),
        );
      }

      testWidgets(
        'recreates an expired native bridge from recents and removes its stale mux window',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          const staleBridgeId = '0123456789abcdef0123456789abcdef';
          const replacementBridgeId = 'abcdef0123456789abcdef0123456789';
          final staleKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: staleBridgeId,
            acpSessionId: 'claude-session',
          );
          final replacementKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: replacementBridgeId,
            acpSessionId: staleKey.acpSessionId,
          );
          final acpManager =
              FakeAcpSessionManager(
                  recents: [
                    AcpRecentSessionRef(
                      hostId: staleKey.hostId,
                      providerId: staleKey.providerId,
                      bridgeId: staleKey.bridgeId,
                      acpSessionId: staleKey.acpSessionId,
                      cwd: '/home/dev/project',
                      createdAt: DateTime(2025),
                      lastActivityAt: DateTime(2026),
                    ),
                  ],
                )
                ..reconnectSessionResult = AcpSessionLaunchStarted(
                  replacementKey,
                )
                ..reconnectSessionState = fakeAcpSession(
                  key: replacementKey,
                  providerLabel: 'Claude Agent',
                );
          addTearDown(acpManager.dispose);

          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'Claude Agent',
              isActive: false,
              currentPath: '/home/dev/project',
              nativeAcpBridgeId: staleBridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.killWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          final activeSessions = _TestActiveSessionsNotifier(session);
          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await tester.pump(const Duration(milliseconds: 100));
          windowEvents.add(TmuxWindowListEvent([windows.last]));
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-2')));
          for (
            var attempt = 0;
            attempt < 20 && acpManager.reconnects.isEmpty;
            attempt++
          ) {
            await tester.pump(const Duration(milliseconds: 50));
          }

          expect(acpManager.reconnects, hasLength(1));
          expect(acpManager.reconnects.single.bridgeId, staleBridgeId);
          expect(
            acpManager.reconnects.single.acpSessionId,
            staleKey.acpSessionId,
          );
          expect(acpManager.reconnectKnownBridges.single, isNull);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          verify(
            () => monkeyMuxService.killWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).called(1);
          expect(session.activeNativeAcpSessionKey, replacementKey);
          expect(activeSessions.disconnectedConnectionIds, isEmpty);
          expect(
            find.text('The native agent window is no longer running.'),
            findsNothing,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'a newer native selection survives failed-handoff terminal replay',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          final failedKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: '0123456789abcdef0123456789abcdef',
            acpSessionId: 'failed-session',
          );
          final newerKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: 'abcdef0123456789abcdef0123456789',
            acpSessionId: 'newer-session',
          );
          final acpManager =
              FakeAcpSessionManager(
                  sessions: [
                    fakeAcpSession(key: newerKey, providerLabel: 'Pi'),
                  ],
                )
                ..remoteBridges = [
                  MonkeyMuxAcpBridgeMetadata(
                    id: failedKey.bridgeId,
                    providerId: failedKey.providerId,
                    sessionId: failedKey.acpSessionId,
                    cwd: '/home/dev/project',
                    provider: 'Claude Agent',
                    commandHash: 'hash',
                    state: MonkeyMuxAcpProviderState.running,
                    clientCount: 0,
                    pendingRequestCount: 0,
                    inFlightTurnCount: 0,
                    lastActivity: DateTime(2026),
                    startedAt: DateTime(2026),
                    nextSequence: 1,
                  ),
                ]
                ..reconnectSessionResult = const AcpSessionLaunchFailed(
                  null,
                  AcpSessionError(
                    kind: AcpSessionErrorKind.transport,
                    message: 'The agent connection closed.',
                  ),
                );
          addTearDown(acpManager.dispose);
          var replaySelectionStarted = false;
          var failedWindowSelectionCount = 0;
          final replaySelection = Completer<void>();
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'Claude Agent',
              isActive: false,
              nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
              nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
            ),
            TmuxWindow(
              index: 3,
              id: '@4',
              name: 'Pi',
              isActive: false,
              nativeAcpBridgeId: 'abcdef0123456789abcdef0123456789',
              nativeAcpProviderId: AcpBuiltinProviderIds.pi,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            failedWindowSelectionCount++;
            if (failedWindowSelectionCount == 2) {
              replaySelectionStarted = true;
              await replaySelection.future;
            }
          });
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              3,
              windowId: '@4',
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await tester.pump(const Duration(milliseconds: 100));
          windowEvents.add(TmuxWindowListEvent(windows.sublist(1)));
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-2')));
          for (var i = 0; i < 40 && !replaySelectionStarted; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(acpManager.reconnects, isNotEmpty);
          expect(failedWindowSelectionCount, greaterThanOrEqualTo(2));
          expect(replaySelectionStarted, isTrue);
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-3')));
          replaySelection.complete();
          await _settle(tester);

          expect(
            tester
                .widget<AgentChatScreen>(find.byType(AgentChatScreen))
                .bridgeId,
            newerKey.bridgeId,
          );
          expect(session.activeNativeAcpSessionKey, newerKey);
          expect(find.byType(MonkeyTerminalView), findsNothing);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'a queued native window open does not start after the screen is disposed',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final recordingSession = _ParsingPauseRecordingSshSession(session)
            ..getOrCreateTerminal();
          session = recordingSession;
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          final acpManager = _GatedRemoteBridgesAcpSessionManager();
          addTearDown(acpManager.dispose);

          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'Claude Agent',
              isActive: false,
              nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
              nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
            ),
            TmuxWindow(
              index: 3,
              id: '@4',
              name: 'Codex',
              isActive: false,
              nativeAcpBridgeId: 'abcdef0123456789abcdef0123456789',
              nativeAcpProviderId: AcpBuiltinProviderIds.codex,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            activeSessions: _TestActiveSessionsNotifier(session),
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
          );
          await tester.pump(const Duration(milliseconds: 100));
          windowEvents.add(TmuxWindowListEvent(windows.sublist(1)));
          await tester.pump();

          // Opening the first window waits on the remote bridge lookup; the
          // second open queues behind it.
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-2')));
          await tester.pump();
          expect(acpManager.remoteBridgeLookups, 1);
          await tester.tap(
            find.byKey(const ValueKey('tmux-sidebar-window-3')),
            warnIfMissed: false,
          );
          await tester.pump();

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          final pauseCallsAtDisposal = List<bool>.of(
            recordingSession.parsingPauseCalls,
          );

          acpManager.remoteBridgesGate.complete();
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));

          expect(tester.takeException(), isNull);
          expect(acpManager.remoteBridgeLookups, 1);
          expect(recordingSession.parsingPauseCalls, pauseCallsAtDisposal);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'retries repeated immediate native transport closes without background preload',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          const bridgeId = '0123456789abcdef0123456789abcdef';
          const siblingBridgeId = 'abcdef0123456789abcdef0123456789';
          final key = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.codex,
            bridgeId: bridgeId,
            acpSessionId: 'codex-session',
          );
          final blockingKey = fakeAcpKey(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: siblingBridgeId,
            acpSessionId: 'pi-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: blockingKey, providerLabel: 'Pi')],
          );
          // Keep construction separate so this large fixture stays readable.
          // ignore: cascade_invocations
          acpManager
            ..remoteBridges = [
              MonkeyMuxAcpBridgeMetadata(
                id: bridgeId,
                providerId: AcpBuiltinProviderIds.codex,
                sessionId: key.acpSessionId,
                cwd: '/home/dev/project',
                provider: 'Codex',
                commandHash: 'hash',
                state: MonkeyMuxAcpProviderState.running,
                clientCount: 0,
                pendingRequestCount: 0,
                inFlightTurnCount: 0,
                lastActivity: DateTime(2026),
                startedAt: DateTime(2026),
                nextSequence: 1,
              ),
              MonkeyMuxAcpBridgeMetadata(
                id: siblingBridgeId,
                providerId: AcpBuiltinProviderIds.pi,
                sessionId: 'pi-session',
                cwd: '/home/dev/project',
                provider: 'Pi',
                commandHash: 'hash',
                state: MonkeyMuxAcpProviderState.running,
                clientCount: 0,
                pendingRequestCount: 0,
                inFlightTurnCount: 0,
                lastActivity: DateTime(2026),
                startedAt: DateTime(2026),
                nextSequence: 1,
              ),
            ]
            ..reconnectSessionResults.addAll([
              AcpSessionLaunchBlocked(
                AcpConcurrencyRequiresChoice(
                  blockingSessionKeys: [blockingKey.value],
                ),
              ),
              for (var attempt = 0; attempt < 3; attempt++)
                const AcpSessionLaunchFailed(
                  null,
                  AcpSessionError(
                    kind: AcpSessionErrorKind.transport,
                    message: 'The agent connection closed.',
                    retryable: true,
                  ),
                ),
              AcpSessionLaunchStarted(key),
            ])
            ..reconnectSessionState = fakeAcpSession(
              key: key,
              providerLabel: 'Codex',
            );
          addTearDown(acpManager.dispose);
          var windows = const <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 2,
              id: '@3',
              name: 'Codex',
              isActive: false,
              currentPath: '/home/dev/project',
              nativeAcpBridgeId: bridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.codex,
            ),
            TmuxWindow(
              index: 3,
              id: '@4',
              name: 'Pi',
              isActive: false,
              currentPath: '/home/dev/project',
              nativeAcpBridgeId: siblingBridgeId,
              nativeAcpProviderId: AcpBuiltinProviderIds.pi,
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(
            () => monkeyMuxService.selectWindow(
              session,
              'work',
              2,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
              suppressReplay: any(named: 'suppressReplay'),
            ),
          ).thenAnswer((_) async {
            windows = const <TmuxWindow>[
              TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: false),
              TmuxWindow(
                index: 2,
                id: '@3',
                name: 'Codex',
                isActive: true,
                currentPath: '/home/dev/project',
                nativeAcpBridgeId: bridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.codex,
              ),
              TmuxWindow(
                index: 3,
                id: '@4',
                name: 'Pi',
                isActive: false,
                currentPath: '/home/dev/project',
                nativeAcpBridgeId: siblingBridgeId,
                nativeAcpProviderId: AcpBuiltinProviderIds.pi,
              ),
            ];
            for (final window in windows) {
              windowEvents.add(TmuxWindowSnapshotEvent(window));
            }
          });
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          // A free user stops the other chat to continue; without Pro no
          // window attaches in the background.
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            monetizationState: _freeMonetizationState,
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            acpManager.reconnects,
            isEmpty,
            reason: 'free users get no background attaches',
          );
          await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-2')));
          for (
            var attempt = 0;
            attempt < 10 &&
                find.text('Stop and continue free').evaluate().isEmpty;
            attempt++
          ) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Stop and continue free'),
              )
              .onPressed!();
          await tester.pump();
          for (
            var attempt = 0;
            attempt < 40 && acpManager.reconnects.length < 5;
            attempt++
          ) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(acpManager.reconnects, hasLength(5));
          expect(acpManager.reconnectSelectOnSuccess, [
            true,
            true,
            true,
            true,
            true,
          ]);
          expect(acpManager.reconnectReplaceKeys, [
            isEmpty,
            [blockingKey],
            isEmpty,
            isEmpty,
            isEmpty,
          ]);
          expect(
            acpManager.reconnectKnownBridges,
            everyElement(same(acpManager.remoteBridges.first)),
          );
          expect(
            acpManager.state.sessions.single.status,
            AcpConnectionStatus.ready,
          );

          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('opening persistent agent session…'), findsNothing);
          expect(acpManager.reconnects, hasLength(5));
          expect(acpManager.reconnectSelectOnSuccess, [
            true,
            true,
            true,
            true,
            true,
          ]);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'applies and clears active and inactive MonkeyMux progress from window events',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          const initialWindows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(index: 1, id: '@2', name: 'build', isActive: false),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => initialWindows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
          );
          const progressKey = ValueKey('monkeymux-sidebar-progress-1');
          expect(find.byKey(progressKey), findsNothing);

          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 1,
                id: '@2',
                name: 'build',
                isActive: false,
                terminalProgress: TerminalProgress(
                  state: TerminalProgressState.normal,
                  percentage: 20,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.getSemantics(find.byKey(progressKey)).value, '20');

          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 1,
                id: '@2',
                name: 'build',
                isActive: false,
                terminalProgress: TerminalProgress(
                  state: TerminalProgressState.error,
                  percentage: 80,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.getSemantics(find.byKey(progressKey)).value, '80');
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: find.byKey(progressKey),
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .color,
            Theme.of(tester.element(find.byKey(progressKey))).colorScheme.error,
          );

          windowEvents.add(const TmuxWindowListEvent(initialWindows));
          await tester.pump();
          expect(find.byKey(progressKey), findsNothing);

          const taskProgressKey = ValueKey('terminal-osc-progress');
          windowEvents.add(
            const TmuxWindowSnapshotEvent(
              TmuxWindow(
                index: 0,
                id: '@1',
                name: 'Pi',
                isActive: true,
                terminalProgress: TerminalProgress(
                  state: TerminalProgressState.indeterminate,
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(taskProgressKey), findsOneWidget);
          expect(
            session.terminalProgress?.state,
            TerminalProgressState.indeterminate,
          );

          // A helper restore that restarts Pi omits the previous process's
          // progress. The authoritative idle snapshot must clear the top bar.
          windowEvents.add(const TmuxWindowListEvent(initialWindows));
          await tester.pump(const Duration(milliseconds: 100));
          expect(session.terminalProgress, isNull);
          expect(find.byKey(taskProgressKey), findsNothing);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'keeps inactive mux progress semantics percentage-free with reduced motion',
        (tester) async {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          const windows = <TmuxWindow>[
            TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            TmuxWindow(
              index: 1,
              id: '@2',
              name: 'build',
              isActive: false,
              terminalProgress: TerminalProgress(
                state: TerminalProgressState.pausedOrWarning,
              ),
            ),
          ];
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work'))
              .thenAnswer((_) async => windows);
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
          );
          final progress = find.byKey(
            const ValueKey('monkeymux-sidebar-progress-1'),
          );
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: progress,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.5,
          );
          final semantics = tester.getSemantics(progress);
          expect(
            semantics.label,
            contains('MonkeyMux window 1: build, progress, paused or warning'),
          );
          expect(semantics.value, isEmpty);
          expect(semantics.role, SemanticsRole.loadingSpinner);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets('plain tmux does not render MonkeyMux per-window progress', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(1100, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final tmuxService = _MockTmuxService();
        const windows = <TmuxWindow>[
          TmuxWindow(
            index: 0,
            name: 'build',
            isActive: true,
            terminalProgress: TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 45,
            ),
          ),
        ];
        when(() => tmuxService.foregroundSessionNameOrThrow(session))
            .thenAnswer((_) async => 'work');
        when(() => tmuxService.listWindows(session, 'work'))
            .thenAnswer((_) async => windows);
        when(() => tmuxService.watchWindowChanges(session, 'work'))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        host = _buildHost(
          id: host.id,
          tmuxSessionName: 'work',
          remoteMuxBackend: RemoteMuxBackend.tmux,
        );

        await pumpScreen(tester, tmuxService: tmuxService);

        expect(
          find.byKey(const ValueKey('monkeymux-sidebar-progress-0')),
          findsNothing,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      for (final brightness in Brightness.values) {
        for (final size in [const Size(1032, 1376), const Size(1376, 1032)]) {
          for (final selected in [
            'terminal',
            'native window',
            'native session',
          ]) {
            testWidgets(
              'tablet sidebar icons and badges $brightness $size $selected',
              (tester) async {
                await tester.binding.setSurfaceSize(size);
                addTearDown(() => tester.binding.setSurfaceSize(null));
                final nativeKey = fakeAcpKey(
                  hostId: host.id,
                  bridgeId: 'native-window',
                  acpSessionId: 'window-session',
                  providerId: AcpBuiltinProviderIds.codex,
                );
                final orphanKey = fakeAcpKey(
                  hostId: host.id,
                  bridgeId: 'native-session',
                  acpSessionId: 'orphan-session',
                  providerId: AcpBuiltinProviderIds.codex,
                );
                final acpManager = FakeAcpSessionManager(
                  sessions: [
                    fakeAcpSession(key: nativeKey, title: 'Native window'),
                    fakeAcpSession(
                      key: orphanKey,
                      title: 'Native session',
                      promptStatus: AcpPromptStatus.streaming,
                    ),
                  ],
                );
                addTearDown(acpManager.dispose);
                final tmuxService = _MockTmuxService();
                final monkeyMuxService = _MockMonkeyMuxService();
                host = _buildHost(
                  id: host.id,
                  tmuxSessionName: 'work',
                  remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                );
                when(() => tmuxService.prefetchInstalledAgentTools(session))
                    .thenAnswer((_) async {});
                when(
                  () => monkeyMuxService.hasForegroundClientOrThrow(
                    session,
                    'work',
                  ),
                ).thenAnswer((_) async => true);
                when(() => monkeyMuxService.listWindows(session, 'work'))
                    .thenAnswer(
                      (_) async => [
                        const TmuxWindow(
                          index: 0,
                          name: 'Claude Code',
                          isActive: true,
                          agentTool: AgentLaunchTool.claudeCode,
                        ),
                        TmuxWindow(
                          index: 1,
                          name: 'Native window',
                          isActive: false,
                          nativeAcpBridgeId: nativeKey.bridgeId,
                          nativeAcpProviderId: nativeKey.providerId,
                        ),
                      ],
                    );
                when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
                    .thenAnswer(
                      (_) => const Stream<TmuxWindowChangeEvent>.empty(),
                    );
                // Terminal-derived themes can give primary and primaryContainer
                // the same accent. Selected icons must use its foreground role.
                final scheme =
                    ColorScheme.fromSeed(
                      seedColor: const Color(0xff14756c),
                      brightness: brightness,
                    ).copyWith(
                      primary: const Color(0xff14756c),
                      primaryContainer: const Color(0xff14756c),
                      onPrimaryContainer: Colors.white,
                    );
                session.activeNativeAcpSessionKey = switch (selected) {
                  'native window' => nativeKey,
                  'native session' => orphanKey,
                  _ => null,
                };
                addTearDown(() => session.activeNativeAcpSessionKey = null);
                await pumpScreen(
                  tester,
                  theme: ThemeData(colorScheme: scheme),
                  themeMode: brightness == Brightness.dark
                      ? ThemeMode.dark
                      : ThemeMode.light,
                  tmuxService: tmuxService,
                  monkeyMuxService: monkeyMuxService,
                  acpSessionManager: acpManager,
                );
                await tester.pump(const Duration(milliseconds: 100));
                final buttons = [
                  find.byKey(const ValueKey('tmux-sidebar-window-0')),
                  find.byKey(const ValueKey('tmux-sidebar-window-1')),
                  find.byKey(
                    ValueKey('monkeymux-sidebar-acp-${orphanKey.value}'),
                  ),
                ];
                final selectedIndex = [
                  'terminal',
                  'native window',
                  'native session',
                ].indexOf(selected);
                for (var index = 0; index < buttons.length; index++) {
                  final button = buttons[index];
                  final iconFinder = find.descendant(
                    of: button,
                    matching: find.byType(AgentToolIcon),
                  );
                  final icon = tester.widget<AgentToolIcon>(iconFinder);
                  final ink = tester.widget<Ink>(
                    find.descendant(of: button, matching: find.byType(Ink)),
                  );
                  final background = (ink.decoration! as BoxDecoration).color!;
                  final luminances = [
                    icon.color!.computeLuminance(),
                    background.computeLuminance(),
                  ]..sort();
                  expect(
                    (luminances.last + 0.05) / (luminances.first + 0.05),
                    greaterThanOrEqualTo(3),
                  );
                  expect(
                    icon.color,
                    index == selectedIndex
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  );
                  final buttonRect = tester.getRect(button);
                  final number = find.byKey(
                    index == 2
                        ? ValueKey(
                            'monkeymux-sidebar-acp-index-${orphanKey.value}',
                          )
                        : ValueKey('tmux-sidebar-window-index-$index'),
                  );
                  final numberRect = tester.getRect(number);
                  expect(buttonRect.intersect(numberRect), numberRect);
                  if (index > 0) {
                    final badge = find.descendant(
                      of: button,
                      matching: find.byType(AcpNativeBadge),
                    );
                    final badgeRect = tester.getRect(badge);
                    final iconRect = tester.getRect(iconFinder);
                    expect(buttonRect.intersect(badgeRect), badgeRect);
                    expect(badgeRect.center.dx, lessThan(iconRect.left));
                    expect(badgeRect.center.dy, lessThan(iconRect.top));
                    expect(badgeRect.overlaps(numberRect), isFalse);
                  }
                }
                final progressRect = tester.getRect(
                  find.byKey(
                    ValueKey(
                      'monkeymux-sidebar-acp-progress-${orphanKey.value}',
                    ),
                  ),
                );
                final orphanRect = tester.getRect(buttons.last);
                expect(orphanRect.intersect(progressRect), progressRect);
                expect(
                  progressRect.overlaps(
                    tester.getRect(
                      find.byKey(
                        ValueKey(
                          'monkeymux-sidebar-acp-index-${orphanKey.value}',
                        ),
                      ),
                    ),
                  ),
                  isFalse,
                );
                expect(tester.takeException(), isNull);
              },
              variant: TargetPlatformVariant.only(TargetPlatform.iOS),
            );
          }
        }
      }

      testWidgets('uses a collapsible tmux sidebar on wide terminal layouts', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(1100, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(tester, tmuxService);

        final handleFinder = find.byKey(const ValueKey('tmux-handle-bar'));
        expect(handleFinder, findsOneWidget);
        expect(tester.getSize(handleFinder).width, tmuxSidebarCollapsedWidth);
        expect(tester.getRect(handleFinder).left, closeTo(0, 0.1));
        expect(
          find.byKey(const ValueKey('tmux-sidebar-window-0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tmux-sidebar-window-1')),
          findsOneWidget,
        );
        expect(find.text('shell'), findsNothing);
        expect(find.text('agent'), findsNothing);
        expect(
          find.byKey(const ValueKey('tmux-terminal-dismiss-region')),
          findsNothing,
        );

        await tester.tap(find.byKey(const ValueKey('tmux-sidebar-new-window')));
        await _settle(tester);

        final emptyWindowFinder = find.text('Empty terminal');
        expect(emptyWindowFinder, findsOneWidget);
        expect(
          tester.getTopLeft(emptyWindowFinder).dx,
          greaterThanOrEqualTo(tmuxSidebarCollapsedWidth),
        );

        await tester.tap(emptyWindowFinder);
        await tester.pump();

        verify(
          () => tmuxService.createWindow(
            session,
            'work',
            command: any(named: 'command'),
            name: any(named: 'name'),
            workingDirectory: any(named: 'workingDirectory'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).called(1);
        await tester.pump(const Duration(seconds: 1));

        await tester.tap(find.byKey(const ValueKey('tmux-sidebar-window-1')));
        await tester.pump();

        verify(
          () => tmuxService.selectWindow(
            session,
            'work',
            1,
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        ).called(1);
        await tester.pump(const Duration(seconds: 1));

        await tester.drag(
          find.byKey(const ValueKey('tmux-sidebar-window-0')),
          const Offset(80, 0),
          kind: PointerDeviceKind.mouse,
          touchSlopX: 0,
        );
        await tester.pump();

        expect(tester.getSize(handleFinder).width, tmuxSidebarExpandedWidth);
        expect(tester.getRect(handleFinder).left, closeTo(0, 0.1));
        expect(find.text('shell'), findsOneWidget);
        expect(find.text('agent'), findsOneWidget);

        await tester.drag(
          find.text('shell'),
          const Offset(-80, 0),
          kind: PointerDeviceKind.mouse,
          touchSlopX: 0,
        );
        await tester.pump();

        expect(tester.getSize(handleFinder).width, tmuxSidebarCollapsedWidth);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      group('hardware keyboard shortcuts (#931)', () {
        Future<void> pressChord(
          WidgetTester tester,
          List<LogicalKeyboardKey> modifiers,
          LogicalKeyboardKey key,
        ) async {
          for (final modifier in modifiers) {
            await tester.sendKeyDownEvent(modifier);
          }
          await tester.sendKeyDownEvent(key);
          await tester.sendKeyUpEvent(key);
          for (final modifier in modifiers.reversed) {
            await tester.sendKeyUpEvent(modifier);
          }
          await tester.pump();
        }

        bool focusShows(String text) {
          final context = FocusManager.instance.primaryFocus?.context;
          if (context == null) {
            return false;
          }
          return find
              .descendant(
                of: find.byElementPredicate(
                  (element) => identical(element, context),
                ),
                matching: find.text(text),
              )
              .evaluate()
              .isNotEmpty;
        }

        /// Whether keyboard focus is on the list row showing [text], not on a
        /// container that merely holds that row.
        bool focusIsOnRow(String text) {
          final context = FocusManager.instance.primaryFocus?.context;
          if (context == null) {
            return false;
          }
          Element? row;
          context.visitAncestorElements((element) {
            if (element.widget is ListTile) {
              row = element;
              return false;
            }
            return true;
          });
          final tile = row;
          return tile != null &&
              find
                  .descendant(
                    of: find.byElementPredicate(
                      (element) => identical(element, tile),
                    ),
                    matching: find.text(text),
                  )
                  .evaluate()
                  .isNotEmpty;
        }

        FocusNode terminalFocus(WidgetTester tester) => tester
            .widget<TerminalTextInputHandler>(
              find.byType(TerminalTextInputHandler),
            )
            .focusNode;

        void stubSelect(_MockTmuxService tmuxService, int index) => when(
          () => tmuxService.selectWindow(
            session,
            'work',
            index,
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        ).thenAnswer((_) async {});

        void verifySelected(_MockTmuxService tmuxService, int index) => verify(
          () => tmuxService.selectWindow(
            session,
            'work',
            index,
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        ).called(1);

        testWidgets('⌘ chords switch windows without typing into the shell', (
          tester,
        ) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
          stubSelect(tmuxService, 0);
          shellWrites.clear();

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit1);
          verifySelected(tmuxService, 1);

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
            LogicalKeyboardKey.shiftLeft,
          ], LogicalKeyboardKey.bracketLeft);
          verifySelected(tmuxService, 0);

          expect(shellWrites.map(utf8.decode).join(), isEmpty);
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets(
          '⌃⌘S opens the switcher on the active row; arrows and Return switch',
          (tester) async {
            final tmuxService = _MockTmuxService();
            await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
            shellWrites.clear();

            await pressChord(tester, [
              LogicalKeyboardKey.controlLeft,
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyS);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            expect(find.text('agent'), findsOneWidget);
            expect(focusShows('shell'), isTrue);

            await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
            await tester.pump();
            expect(focusShows('agent'), isTrue);

            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            verifySelected(tmuxService, 1);

            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.text('agent'), findsNothing);
            expect(terminalFocus(tester).hasFocus, isTrue);
            expect(shellWrites.map(utf8.decode).join(), isEmpty);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets('⌃⌘S drives the wide-layout sidebar from the keyboard', (
          tester,
        ) async {
          await tester.binding.setSurfaceSize(const Size(1100, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
          expect(
            find.byKey(const ValueKey('tmux-sidebar-window-0')),
            findsOneWidget,
          );
          shellWrites.clear();

          await pressChord(tester, [
            LogicalKeyboardKey.controlLeft,
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.keyS);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(focusIsOnRow('shell'), isTrue);

          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
          expect(focusIsOnRow('agent'), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          verifySelected(tmuxService, 1);

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(terminalFocus(tester).hasFocus, isTrue);
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets(
          'Esc closes the switcher and returns focus to the terminal',
          (tester) async {
            final tmuxService = _MockTmuxService();
            await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
            shellWrites.clear();

            await pressChord(tester, [
              LogicalKeyboardKey.controlLeft,
              LogicalKeyboardKey.shiftLeft,
            ], LogicalKeyboardKey.keyS);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.text('agent'), findsOneWidget);
            expect(focusShows('shell'), isTrue);

            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            expect(find.text('agent'), findsNothing);
            expect(terminalFocus(tester).hasFocus, isTrue);
            expect(shellWrites.map(utf8.decode).join(), isEmpty);
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );

        testWidgets('⌘N selects the window whose badge shows N', (
          tester,
        ) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
          stubSelect(tmuxService, 0);

          // tmux numbers from 0: the second row is badged "1".
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit1);
          verifySelected(tmuxService, 1);

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit0);
          verifySelected(tmuxService, 0);

          // No window is numbered 5, so nothing happens.
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit5);
          verifyNever(
            () => tmuxService.selectWindow(
              session,
              'work',
              5,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          );
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets('held Ctrl+Shift+] sends only the newest window to tmux', (
          tester,
        ) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
          final firstSwitch = Completer<void>();
          when(
            () => tmuxService.selectWindow(
              session,
              'work',
              1,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).thenAnswer((_) => firstSwitch.future);
          stubSelect(tmuxService, 0);
          shellWrites.clear();

          // The press switches to window 1. While that is still on its way,
          // three repeats step 0, 1, 0; only the last needs to be sent.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.bracketRight);
          await tester.pump();
          for (var i = 0; i < 3; i++) {
            await tester.sendKeyRepeatEvent(LogicalKeyboardKey.bracketRight);
            await tester.pump();
          }
          await tester.sendKeyUpEvent(LogicalKeyboardKey.bracketRight);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();

          firstSwitch.complete();
          await tester.pump();
          await tester.pump();

          verifySelected(tmuxService, 1);
          verifySelected(tmuxService, 0);
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));

        testWidgets('chords do nothing behind a touch-opened picker', (
          tester,
        ) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump(const Duration(milliseconds: 400));
          // The row sits under the extra-keys toolbar in this layout, so run
          // its tap handler directly; it is the same touch path.
          tester
              .widget<ListTile>(
                find.ancestor(
                  of: find.text('New window'),
                  matching: find.byType(ListTile),
                ),
              )
              .onTap!();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.text('Empty terminal'), findsOneWidget);
          // Touch-opened sheets leave focus on the terminal underneath.
          expect(terminalFocus(tester).hasFocus, isTrue);

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.keyT);
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.keyW);
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.text('Empty terminal'), findsOneWidget);
          expect(find.text('Close window?'), findsNothing);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        /// MonkeyMux session "work" with windows build (0, active) and logs
        /// (1), plus a native session with no server window, numbered 2.
        Future<
          ({
            FakeAcpSessionManager acpManager,
            _MockMonkeyMuxService monkeyMuxService,
            AcpSessionKey orphanKey,
          })
        >
        pumpMonkeyMuxWithOrphanSession(WidgetTester tester) async {
          final orphanKey = fakeAcpKey(
            hostId: host.id,
            bridgeId: 'native-session',
            acpSessionId: 'orphan-session',
            providerId: AcpBuiltinProviderIds.codex,
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: orphanKey, title: 'Orphan chat')],
          );
          addTearDown(acpManager.dispose);
          final tmuxService = _MockTmuxService();
          final monkeyMuxService = _MockMonkeyMuxService();
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
            (_) async => const [
              TmuxWindow(index: 0, name: 'build', isActive: true),
              TmuxWindow(index: 1, name: 'logs', isActive: false),
            ],
          );
          when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          await pumpScreen(
            tester,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            acpSessionManager: acpManager,
            appShortcuts: true,
          );
          await tester.pump(const Duration(milliseconds: 100));
          return (
            acpManager: acpManager,
            monkeyMuxService: monkeyMuxService,
            orphanKey: orphanKey,
          );
        }

        testWidgets('⌘W closes the native session a number key opened', (
          tester,
        ) async {
          await pumpMonkeyMuxWithOrphanSession(tester);

          // ⌘1 leaves a pending switch to "logs"; ⌘2 opens the native session.
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit1);
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit2);
          await tester.pump(const Duration(milliseconds: 100));
          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.keyW);
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.text('Close window?'), findsOneWidget);
          expect(find.textContaining('Orphan chat'), findsWidgets);
          expect(find.textContaining('“logs”'), findsNothing);
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets('⌘N on a native session focuses its composer', (
          tester,
        ) async {
          await pumpMonkeyMuxWithOrphanSession(tester);

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.digit2);
          for (var i = 0; i < 6; i++) {
            await tester.pump();
          }

          final composerField = find.descendant(
            of: find.byType(AcpComposer),
            matching: find.byType(TextField),
          );
          expect(composerField, findsOneWidget);
          expect(
            tester.widget<TextField>(composerField).focusNode!.hasFocus,
            isTrue,
          );
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets(
          'the keyboard button focuses the native composer or closes it',
          (tester) async {
            await pumpMonkeyMuxWithOrphanSession(tester);
            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.digit2);
            for (var i = 0; i < 6; i++) {
              await tester.pump();
            }
            final composerField = find.descendant(
              of: find.byType(AcpComposer),
              matching: find.byType(TextField),
            );
            bool composerFocused() =>
                tester.widget<TextField>(composerField).focusNode!.hasFocus;
            Future<void> tapKeyboardButton(String tooltip) async {
              await tester.tap(findTooltip(tooltip));
              await tester.pump();
              await tester.pump();
            }

            // A focused composer is open even with no keyboard inset, as
            // with a hardware keyboard: the button closes it.
            expect(composerFocused(), isTrue);
            await tester.pump();
            await tapKeyboardButton('Hide system keyboard');
            expect(composerFocused(), isFalse);

            await tapKeyboardButton('Show system keyboard');
            expect(composerFocused(), isTrue);
            expect(tester.testTextInput.isVisible, isTrue);

            // Android's Back closes the keyboard and leaves the composer
            // focused; the button still closes it rather than doing nothing.
            await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
            await tester.pump();
            await tapKeyboardButton('Hide system keyboard');
            expect(composerFocused(), isFalse);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets(
          '⌘W closes the native session a switcher row opened during a switch',
          (tester) async {
            await pumpMonkeyMuxWithOrphanSession(tester);

            // ⌘1 leaves a pending switch to "logs". Return on the native
            // session's row opens it while that switch is still pending.
            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.digit1);
            await pressChord(tester, [
              LogicalKeyboardKey.controlLeft,
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyS);
            await tester.pump(const Duration(milliseconds: 400));
            for (var i = 0; i < 6 && !focusIsOnRow('Orphan chat'); i++) {
              await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
              await tester.pump();
            }
            expect(focusIsOnRow('Orphan chat'), isTrue);
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyW);
            await tester.pump(const Duration(milliseconds: 400));

            expect(find.text('Close window?'), findsOneWidget);
            expect(find.textContaining('Orphan chat'), findsWidgets);
            expect(find.textContaining('“logs”'), findsNothing);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets(
          '⌘W on a native session hands the keyboard to the terminal',
          (tester) async {
            final setup = await pumpMonkeyMuxWithOrphanSession(tester);

            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.digit2);
            await tester.pump(const Duration(milliseconds: 100));
            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyW);
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.text('Close window?'), findsOneWidget);

            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            expect(setup.acpManager.stopped, [setup.orphanKey.value]);
            expect(terminalFocus(tester).hasFocus, isTrue);
            shellWrites.clear();
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
            await tester.pump();
            expect(shellWrites.map(utf8.decode).join(), isNotEmpty);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets(
          '⌘T from a native session focuses the new terminal window',
          (tester) async {
            final setup = await pumpMonkeyMuxWithOrphanSession(tester);
            when(
              () => setup.monkeyMuxService.createWindow(
                session,
                'work',
                command: any(named: 'command'),
                name: any(named: 'name'),
                workingDirectory: any(named: 'workingDirectory'),
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async {});
            when(
              () => setup.monkeyMuxService.currentPanePath(
                session,
                'work',
                priority: any(named: 'priority'),
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async => null);

            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.digit2);
            await tester.pump(const Duration(milliseconds: 100));
            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyT);
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.text('Empty terminal'), findsOneWidget);
            for (var i = 0; i < 16 && !focusIsOnRow('Empty terminal'); i++) {
              await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
              await tester.pump();
            }
            expect(focusIsOnRow('Empty terminal'), isTrue);

            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));

            verify(
              () => setup.monkeyMuxService.createWindow(
                session,
                'work',
                command: any(named: 'command'),
                name: any(named: 'name'),
                workingDirectory: any(named: 'workingDirectory'),
                extraFlags: any(named: 'extraFlags'),
              ),
            ).called(1);
            expect(find.text('Empty terminal'), findsNothing);
            expect(terminalFocus(tester).hasFocus, isTrue);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets('⌘W asks before closing and Return confirms', (
          tester,
        ) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
          when(
            () => tmuxService.killWindow(
              session,
              'work',
              0,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});
          shellWrites.clear();

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
          ], LogicalKeyboardKey.keyW);
          await tester.pump(const Duration(milliseconds: 400));

          expect(find.text('Close window?'), findsOneWidget);
          expect(focusShows('Close window'), isTrue);

          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          verify(
            () => tmuxService.killWindow(
              session,
              'work',
              0,
              windowId: any(named: 'windowId'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).called(1);
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        final terminalSearchField = find.byKey(
          const ValueKey<String>('terminal-search-field'),
        );
        bool fieldHasFocus(WidgetTester tester, Finder field) =>
            tester.widget<TextField>(field).focusNode!.hasFocus;

        testWidgets(
          '⌘F finds in the terminal, or in the native chat on screen',
          (tester) async {
            await pumpMonkeyMuxWithOrphanSession(tester);
            shellWrites.clear();

            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyF);
            await tester.pump();
            await tester.pump();
            expect(fieldHasFocus(tester, terminalSearchField), isTrue);
            expect(find.byType(AcpTranscriptSearchBar), findsNothing);

            // The find bar's own Esc closes it and hands the keyboard back.
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await tester.pump();
            await tester.pump();
            expect(terminalSearchField, findsNothing);
            expect(terminalFocus(tester).hasFocus, isTrue);

            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.digit2);
            for (var i = 0; i < 6; i++) {
              await tester.pump();
            }
            await pressChord(tester, [
              LogicalKeyboardKey.metaLeft,
            ], LogicalKeyboardKey.keyF);
            await tester.pump();
            await tester.pump();
            expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
            expect(
              fieldHasFocus(
                tester,
                find.byKey(const ValueKey('acp-transcript-search-field')),
              ),
              isTrue,
            );
            expect(terminalSearchField, findsNothing);
            expect(shellWrites.map(utf8.decode).join(), isEmpty);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets(
          'Ctrl+Shift+F opens find while Ctrl+F stays with the shell',
          (tester) async {
            final tmuxService = _MockTmuxService();
            await pumpTmuxScreen(tester, tmuxService, appShortcuts: true);
            terminalFocus(tester).requestFocus();
            await tester.pump();
            shellWrites.clear();

            await pressChord(tester, [
              LogicalKeyboardKey.controlLeft,
            ], LogicalKeyboardKey.keyF);
            await tester.pump();
            expect(terminalSearchField, findsNothing);
            expect(shellWrites.map(utf8.decode).join(), '\x06');
            shellWrites.clear();

            await pressChord(tester, [
              LogicalKeyboardKey.controlLeft,
              LogicalKeyboardKey.shiftLeft,
            ], LogicalKeyboardKey.keyF);
            await tester.pump();
            await tester.pump();
            expect(fieldHasFocus(tester, terminalSearchField), isTrue);
            expect(shellWrites.map(utf8.decode).join(), isEmpty);
            await tester.pump(const Duration(seconds: 3));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );

        testWidgets('⇧⌘D opens working tree changes; Esc hands the keyboard '
            'back to the terminal', (tester) async {
          const workingDirectory = '/Users/tester/project';
          final service = workingTreeService(workingDirectory);
          await pumpScreen(
            tester,
            appShortcuts: true,
            overrides: [
              gitWorkingTreeServiceFactoryProvider.overrideWithValue(
                (_) => service,
              ),
            ],
          );
          shellStdoutController.add(
            Uint8List.fromList(
              utf8.encode(
                '\u001b]7;file://remote.example.com$workingDirectory\u0007',
              ),
            ),
          );
          await _settle(tester);
          terminalFocus(tester).requestFocus();
          await tester.pump();
          shellWrites.clear();

          await pressChord(tester, [
            LogicalKeyboardKey.metaLeft,
            LogicalKeyboardKey.shiftLeft,
          ], LogicalKeyboardKey.keyD);
          await _settle(tester);
          expect(find.text('Working tree changes'), findsOneWidget);
          expect(service.statusDirectories, [workingDirectory]);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await _settle(tester);
          expect(find.text('Working tree changes'), findsNothing);
          expect(terminalFocus(tester).hasFocus, isTrue);
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      });

      // iPhone Duo's inner display, open wide and open tall, in points.
      void useFoldedDisplay(
        WidgetTester tester, {
        required Size size,
        required Rect fold,
        DisplayFeatureState state = DisplayFeatureState.postureHalfOpened,
      }) {
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1
          ..displayFeatures = [
            DisplayFeature(
              bounds: fold,
              type: DisplayFeatureType.fold,
              state: state,
            ),
          ];
        addTearDown(tester.view.reset);
      }

      testWidgets('pins the tmux navigator to the left page of a book fold', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
        );
        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(tester, tmuxService);

        final handleFinder = find.byKey(const ValueKey('tmux-handle-bar'));
        expect(tester.getRect(handleFinder).left, closeTo(0, 0.1));
        expect(tester.getSize(handleFinder).width, closeTo(475, 0.1));
        expect(find.text('shell'), findsOneWidget);
        expect(find.text('agent'), findsOneWidget);
        expect(
          tester.getRect(find.byType(MonkeyTerminalView)).left,
          greaterThanOrEqualTo(475),
        );
        final popScope = find.byWidgetPredicate((widget) => widget is PopScope);
        expect(tester.widget<PopScope<Object?>>(popScope).canPop, isTrue);

        // Switching windows keeps the navigator page open.
        await tester.tap(find.text('agent'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        verify(
          () => tmuxService.selectWindow(
            session,
            'work',
            1,
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        ).called(1);
        expect(tester.getSize(handleFinder).width, closeTo(475, 0.1));
        expect(find.text('shell'), findsOneWidget);

        // Tapping the pinned handle does not collapse the page.
        await tester.tap(handleFinder);
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.getSize(handleFinder).width, closeTo(475, 0.1));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('keeps the terminal above a fold propped up like a laptop', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTWH(0, 475, 669, 0),
        );
        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(tester, tmuxService);

        final terminalRect = tester.getRect(find.byType(MonkeyTerminalView));
        expect(terminalRect.bottom, lessThanOrEqualTo(475));
        final handleFinder = find.byKey(const ValueKey('tmux-handle-bar'));
        expect(tester.getRect(handleFinder).top, greaterThanOrEqualTo(475));
        expect(tester.getSize(handleFinder).width, closeTo(669, 0.1));
        expect(find.text('shell'), findsOneWidget);
        expect(find.text('agent'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      // iPhone Duo's inner display held upright and propped up like a laptop.
      void useProppedDisplay(WidgetTester tester, {bool keyboard = false}) {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTRB(0, 455.5, 669, 495.5),
        );
        tester.view
          // The keyboard covers the home indicator, and its inset reaches the
          // top of the fold.
          ..padding = FakeViewPadding(top: 82, bottom: keyboard ? 0 : 34)
          ..viewPadding = const FakeViewPadding(top: 82, bottom: 34)
          ..viewInsets = FakeViewPadding(bottom: keyboard ? 951 - 455.5 : 0);
        if (keyboard) {
          final controller = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: true);
          addTearDown(() => controller.debugSetVisible(visible: null));
        }
      }

      // The propped row's keys from left to right, keyboard key last.
      List<Rect> proppedKeyRects(WidgetTester tester, List<String> tooltips) {
        final rects = [
          for (final tooltip in tooltips) tester.getRect(findTooltip(tooltip)),
        ];
        for (final (index, rect) in rects.indexed) {
          final reason = tooltips[index];
          expect(
            find.descendant(
              of: find.byType(AppBar),
              matching: findTooltip(reason),
            ),
            findsNothing,
            reason: reason,
          );
          expect(findTooltip(reason).hitTestable(), findsOneWidget);
          expect(rect.center.dy, rects.first.center.dy, reason: reason);
          if (index > 0) {
            expect(
              rect.left,
              greaterThan(rects[index - 1].right),
              reason: reason,
            );
          }
        }
        // The keyboard key is nearest the thumb.
        expect(rects.last.right, 669 - 12);
        return rects;
      }

      FocusNode keyFocus(WidgetTester tester, String tooltip) => Focus.of(
        tester.element(
          find.descendant(
            of: findTooltip(tooltip),
            matching: find.byWidgetPredicate(
              (widget) => widget is Icon || widget is BackButtonIcon,
            ),
          ),
        ),
      );

      testWidgets(
        'stands the propped controls in a row of keys below the '
        'fold, before the window navigator',
        (tester) async {
          useProppedDisplay(tester);
          await pumpTmuxScreen(tester, _MockTmuxService());

          // The title bar keeps only the host line.
          final appBar = find.byType(AppBar);
          expect(
            find.descendant(
              of: appBar,
              matching: find.text('Terminal test host'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(of: appBar, matching: find.byType(IconButton)),
            findsNothing,
          );
          // The navigator shows on its page, so Windows needs no key.
          expect(findTooltip('tmux windows'), findsNothing);

          final platform = Theme.of(tester.element(find.byType(TerminalScreen)))
              .platform;
          final target = platform == TargetPlatform.iOS ? 44.0 : 48.0;
          const tooltips = [
            'Browse files',
            'Hide extra keys',
            'Show menu',
            'Show system keyboard',
          ];
          final keys = proppedKeyRects(tester, tooltips);
          final handle = tester.getRect(
            find.byKey(const ValueKey('tmux-handle-bar')),
          );
          for (final (index, key) in keys.indexed) {
            expect(key.size, Size.square(target), reason: tooltips[index]);
          }
          // The row stays clear of the crease, and the navigator takes the rest
          // of the page.
          expect(keys.first.top, 495.5 + displayFoldContentGutter);
          expect(handle.top, keys.first.bottom + displayFoldContentGutter);
          expect(
            tester.getRect(find.byType(MonkeyTerminalView)).bottom,
            lessThanOrEqualTo(455.5),
          );

          // VoiceOver and Tab reach the keys after the terminal and before the
          // windows.
          expect(
            tester.semantics.simulatedAccessibilityTraversal(),
            containsAllInOrder([
              predicate<SemanticsNode>(
                (node) => node.label.contains('Terminal test host'),
              ),
              for (final tooltip in tooltips)
                isSemantics(tooltip: tooltip, isButton: true),
              predicate<SemanticsNode>((node) => node.label.contains('shell')),
            ]),
          );
          final files = keyFocus(tester, 'Browse files')..requestFocus();
          await tester.pump();
          files.previousFocus();
          await tester.pump();
          expect(
            FocusManager.instance.primaryFocus?.context
                ?.findAncestorWidgetOfExactType<MonkeyTerminalView>(),
            isNotNull,
            reason: 'the terminal comes before the keys',
          );
          final keyboardKey = keyFocus(tester, 'Show system keyboard')
            ..requestFocus();
          await tester.pump();
          keyboardKey.nextFocus();
          await tester.pump();
          expect(
            FocusManager.instance.primaryFocus?.context
                ?.findAncestorWidgetOfExactType<ListTile>(),
            isNotNull,
            reason: 'a window row comes after the keys',
          );
          await tester.pump(const Duration(seconds: 3));
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.iOS,
          TargetPlatform.android,
        }),
      );

      testWidgets('moves Back into the propped row of keys', (tester) async {
        useProppedDisplay(tester);
        await tester.pumpWidget(
          buildScreen(
            child: const MaterialApp(home: Scaffold(body: Text('hosts'))),
          ),
        );
        // A pushed screen, so Back applies.
        unawaited(
          tester
              .state<NavigatorState>(find.byType(Navigator))
              .push(
                MaterialPageRoute<void>(
                  builder: (_) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                  ),
                ),
              ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byType(BackButton),
          ),
          findsNothing,
        );
        final back = tester.getRect(findTooltip('Back'));
        final files = tester.getRect(findTooltip('Browse files'));
        // Back starts the row, as it heads the vertical bar.
        expect(back.left, 12);
        expect(back.center.dy, files.center.dy);
        expect(back.top, greaterThanOrEqualTo(495.5));

        await tester.tap(findTooltip('Back'));
        for (var frame = 0; frame < 4; frame += 1) {
          await tester.pump(const Duration(milliseconds: 300));
        }
        expect(find.byType(TerminalScreen), findsNothing);
        expect(find.text('hosts'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('offers Windows among the propped keys while the keyboard '
          'covers the navigator', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTRB(0, 455.5, 669, 495.5),
        );
        await pumpTmuxScreen(tester, _MockTmuxService(), appShortcuts: true);
        final windowsAction = findTooltip('tmux windows');
        expect(windowsAction, findsNothing);

        // A window row takes keyboard focus.
        for (final key in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.keyS,
        ]) {
          await tester.sendKeyDownEvent(key);
        }
        for (final key in [
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.controlLeft,
        ]) {
          await tester.sendKeyUpEvent(key);
        }
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ListTile>(),
          isNotNull,
          reason: 'a window row has focus',
        );

        // Propped up, the keyboard covers the whole bottom page.
        tester.view.viewInsets = const FakeViewPadding(bottom: 951 - 455.5);
        final keyboard = SystemKeyboardVisibilityController.instance
          ..debugSetVisible(visible: true);
        addTearDown(() => keyboard.debugSetVisible(visible: null));
        await tester.pump();
        await tester.pump();
        await tester.pump();

        // The keys ride on the extra keys, one reach from the keyboard.
        final keys = proppedKeyRects(tester, [
          'tmux windows',
          'Browse files',
          'Hide extra keys',
          'Show menu',
          'Hide system keyboard',
        ]);
        final toolbar = tester.getRect(find.byType(KeyboardToolbar));
        expect(toolbar.bottom, 455.5);
        expect(keys.first.bottom, toolbar.top - displayFoldContentGutter);
        expect(
          tester.getRect(find.byType(MonkeyTerminalView)).bottom,
          lessThanOrEqualTo(keys.first.top),
        );
        expect(
          Focus.of(tester.element(find.text('shell'))).canRequestFocus,
          isFalse,
        );
        expect(find.semantics.byLabel(RegExp('shell')), findsNothing);
        final focused = FocusManager.instance.primaryFocus?.context;
        expect(focused?.findAncestorWidgetOfExactType<ListTile>(), isNull);
        expect(
          focused?.findAncestorWidgetOfExactType<MonkeyTerminalView>(),
          isNotNull,
          reason: 'the terminal has keyboard focus again',
        );

        // ⌃⌘S opens the windows as a sheet while their page is covered.
        for (final key in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.keyS,
        ]) {
          await tester.sendKeyDownEvent(key);
        }
        for (final key in [
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.controlLeft,
        ]) {
          await tester.sendKeyUpEvent(key);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(BottomSheet), findsOneWidget);
        Navigator.of(tester.element(find.byType(BottomSheet))).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(BottomSheet), findsNothing);

        // So does the Windows key.
        await tester.tap(windowsAction);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(BottomSheet), findsOneWidget);
        Navigator.of(tester.element(find.byType(BottomSheet))).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        // With the keyboard gone the page shows the windows again.
        tester.view.viewInsets = FakeViewPadding.zero;
        keyboard.debugSetVisible(visible: false);
        await tester.pump();
        await tester.pump();
        expect(windowsAction, findsNothing);
        expect(
          Focus.of(tester.element(find.text('shell'))).canRequestFocus,
          isTrue,
        );
        expect(find.semantics.byLabel(RegExp('shell')), findsWidgets);
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('⌃⌘S moves focus into the navigator after a covered propped '
          'session turns to a book', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTRB(0, 455.5, 669, 495.5),
        );
        await pumpTmuxScreen(tester, _MockTmuxService(), appShortcuts: true);
        tester.view.viewInsets = const FakeViewPadding(bottom: 951 - 455.5);
        final keyboard = SystemKeyboardVisibilityController.instance
          ..debugSetVisible(visible: true);
        addTearDown(() => keyboard.debugSetVisible(visible: null));
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(findTooltip('tmux windows'), findsOneWidget);

        // Turned on its side, with the keyboard still up.
        tester.view
          ..physicalSize = const Size(951, 669)
          ..viewInsets = const FakeViewPadding(bottom: 300)
          ..displayFeatures = const [
            DisplayFeature(
              bounds: Rect.fromLTWH(475, 0, 0, 669),
              type: DisplayFeatureType.fold,
              state: DisplayFeatureState.postureHalfOpened,
            ),
          ];
        await tester.pump();

        for (final key in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.keyS,
        ]) {
          await tester.sendKeyDownEvent(key);
        }
        for (final key in [
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.controlLeft,
        ]) {
          await tester.sendKeyUpEvent(key);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(BottomSheet), findsNothing);
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ListTile>(),
          isNotNull,
          reason: 'a window row on the book page has focus',
        );
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('a flat fold keeps the single-page terminal layout', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
          state: DisplayFeatureState.postureFlat,
        );
        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(tester, tmuxService);

        final handleFinder = find.byKey(const ValueKey('tmux-handle-bar'));
        expect(tester.getSize(handleFinder).width, tmuxSidebarCollapsedWidth);
        expect(find.text('shell'), findsNothing);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('⌃⌘S moves focus into a navigator pinned to its page', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
        );
        await pumpTmuxScreen(tester, _MockTmuxService(), appShortcuts: true);

        for (final key in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.keyS,
        ]) {
          await tester.sendKeyDownEvent(key);
        }
        for (final key in [
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.controlLeft,
        ]) {
          await tester.sendKeyUpEvent(key);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final focused = FocusManager.instance.primaryFocus?.context;
        expect(
          focused?.findAncestorWidgetOfExactType<ListTile>(),
          isNotNull,
          reason: 'a window row has focus',
        );
        // The navigator stays open on its page.
        expect(
          tester.getSize(find.byKey(const ValueKey('tmux-handle-bar'))).width,
          closeTo(475, 0.1),
        );
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('moves focus into a pinned navigator without waiting for a '
          'frame, and Esc gives it back to the terminal', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
        );
        await pumpTmuxScreen(tester, _MockTmuxService(), appShortcuts: true);
        await tester.pump(const Duration(seconds: 1));

        for (final key in [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.keyS,
        ]) {
          await tester.sendKeyDownEvent(key);
        }
        for (final key in [
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.metaLeft,
          LogicalKeyboardKey.controlLeft,
        ]) {
          await tester.sendKeyUpEvent(key);
        }
        // An idle terminal draws no frame of its own, so focus must move
        // without one.
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ListTile>(),
          isNotNull,
          reason: 'a window row has focus',
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump();
        final focused = FocusManager.instance.primaryFocus?.context;
        expect(focused?.findAncestorWidgetOfExactType<ListTile>(), isNull);
        expect(
          focused?.findAncestorWidgetOfExactType<MonkeyTerminalView>(),
          isNotNull,
          reason: 'the terminal has keyboard focus again',
        );
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'gives a navigator pinned to its page full-size touch '
        'targets',
        (tester) async {
          useFoldedDisplay(
            tester,
            size: const Size(951, 669),
            fold: const Rect.fromLTWH(475, 0, 0, 669),
          );
          tester.view
            ..padding = const FakeViewPadding(bottom: 20)
            ..viewPadding = const FakeViewPadding(bottom: 20);
          await pumpTmuxScreen(tester, _MockTmuxService());

          final platform = Theme.of(tester.element(find.byType(TerminalScreen)))
              .platform;
          final target = platform == TargetPlatform.iOS ? 44.0 : 48.0;
          final close = find.widgetWithIcon(IconButton, Icons.close);
          expect(close, findsNWidgets(2));
          for (final button in [close.first, close.last]) {
            final size = tester.getSize(button);
            expect(size.width, greaterThanOrEqualTo(target));
            expect(size.height, greaterThanOrEqualTo(target));
          }
          for (final row in ['shell', 'agent', 'New window', 'AI Sessions']) {
            expect(
              tester
                  .getSize(
                    find.ancestor(
                      of: find.text(row),
                      matching: find.byType(ListTile),
                    ),
                  )
                  .height,
              greaterThanOrEqualTo(target),
              reason: row,
            );
          }
          // The list scrolls its last rows clear of the home indicator.
          expect(
            tester
                .widget<SingleChildScrollView>(
                  find.byKey(const ValueKey('tmux-window-list')),
                )
                .padding,
            const EdgeInsets.only(bottom: 20),
          );
          await tester.pump(const Duration(seconds: 3));
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.iOS,
          TargetPlatform.android,
        }),
      );

      testWidgets('names the host above a navigator pinned beside a vertical '
          'bar', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTRB(455.5, 0, 495.5, 669),
        );
        tester.view
          ..padding = const FakeViewPadding(right: 84, bottom: 20)
          ..viewPadding = const FakeViewPadding(right: 84, bottom: 20);
        final theme = FluttyTheme.fromTerminalTheme(
          monkey_themes.TerminalThemes.resolveById(
            brightness: Brightness.dark,
            themeId: monkey_themes.TerminalThemes.defaultDarkThemeId,
          ),
          brightness: Brightness.dark,
        );
        await pumpTmuxScreen(
          tester,
          _MockTmuxService(),
          theme: theme,
          verticalBar: const SystemVerticalBar(
            edge: SystemVerticalBarEdge.right,
            itemColumn: Rect.fromLTRB(881, 124, 925, 635),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        final identity = find.bySemanticsLabel(
          RegExp('^Terminal test host, Connected, '),
        );
        expect(tester.getSemantics(identity), isSemantics(isHeader: true));
        final identityRect = tester.getRect(identity);
        expect(identityRect.right, lessThanOrEqualTo(455.5));
        expect(
          identityRect.bottom,
          lessThanOrEqualTo(
            tester.getRect(find.byKey(const ValueKey('tmux-handle-bar'))).top,
          ),
        );
        // The terminal's page keeps its full height.
        final terminalRect = tester.getRect(find.byType(MonkeyTerminalView));
        expect(terminalRect.left, greaterThanOrEqualTo(495.5));
        expect(terminalRect.top, lessThanOrEqualTo(identityRect.top));
        // The status glyph clears 3:1 against the navigator's fill, which
        // the theme's own accent does not.
        final glyph = tester.widget<Icon>(
          find.descendant(
            of: identity,
            matching: find.byIcon(Icons.check_circle_outline),
          ),
        );
        final fill = theme.colorScheme.surfaceContainerHighest;
        expect(contrastRatio(theme.colorScheme.primary, fill), lessThan(3));
        expect(contrastRatio(glyph.color!, fill), greaterThanOrEqualTo(3));
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('keeps the title on the navigator page of a book fold', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
        );
        await pumpTmuxScreen(tester, _MockTmuxService());

        final appBar = find.byType(AppBar);
        final title = find.descendant(
          of: appBar,
          matching: find.text('Terminal test host'),
        );
        expect(tester.getRect(title).right, lessThanOrEqualTo(475));
        expect(
          tester.getRect(findTooltip('Browse files')).left,
          greaterThanOrEqualTo(475),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('keeps the keyboard connected as the display folds', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTRB(0, 455.5, 669, 495.5),
          state: DisplayFeatureState.postureFlat,
        );
        await pumpScreen(tester);
        await tester.pump();
        final input = tester.state(find.byType(TerminalTextInputHandler));
        expect(tester.testTextInput.hasAnyClients, isTrue);
        tester.testTextInput.log.clear();

        // Propped up, the terminal moves onto the top page.
        tester.view.displayFeatures = const [
          DisplayFeature(
            bounds: Rect.fromLTRB(0, 455.5, 669, 495.5),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureHalfOpened,
          ),
        ];
        await tester.pump();
        await tester.pump();
        expect(
          tester.getRect(find.byType(MonkeyTerminalView)).bottom,
          lessThanOrEqualTo(455.5),
        );
        expect(
          tester.state(find.byType(TerminalTextInputHandler)),
          same(input),
        );
        expect(
          tester.testTextInput.log.map((call) => call.method),
          isNot(contains('TextInput.clearClient')),
        );
        expect(tester.testTextInput.hasAnyClients, isTrue);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('keeps a plain shell above a propped fold, over a keyboard '
          'deck', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTWH(0, 475, 669, 0),
        );
        await pumpScreen(tester);

        final terminalRect = tester.getRect(find.byType(MonkeyTerminalView));
        expect(terminalRect.bottom, lessThanOrEqualTo(475));
        // The keys head the bottom page, and the deck takes the rest.
        final keys = proppedKeyRects(tester, [
          'Browse files',
          'Hide extra keys',
          'Show menu',
          'Show system keyboard',
        ]);
        expect(keys.first.top, 475 + displayFoldContentGutter);
        final deck = find.text('tap to type');
        expect(deck, findsOneWidget);
        expect(tester.getRect(deck).top, greaterThan(keys.first.bottom));
        // The accessible name holds the visible text.
        expect(
          tester.getSemantics(find.bySemanticsLabel('Tap to type')),
          isSemantics(
            label: 'Tap to type',
            hint: 'Shows the keyboard',
            isButton: true,
            hasTapAction: true,
          ),
        );
        expect(tester.takeException(), isNull);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('lets a tall keyboard squeeze the propped keyboard deck', (
        tester,
      ) async {
        useFoldedDisplay(
          tester,
          size: const Size(669, 951),
          fold: const Rect.fromLTWH(0, 475, 669, 0),
        );
        tester.view.viewInsets = const FakeViewPadding(bottom: 420);
        final keyboard = SystemKeyboardVisibilityController.instance
          ..debugSetVisible(visible: true);
        addTearDown(() => keyboard.debugSetVisible(visible: null));
        await pumpScreen(tester);

        expect(tester.takeException(), isNull);
        expect(find.text('tap to type'), findsNothing);
        // The keys ride on the extra keys, above the fold.
        final keys = proppedKeyRects(tester, [
          'Browse files',
          'Hide extra keys',
          'Show menu',
          'Hide system keyboard',
        ]);
        expect(
          keys.first.bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(KeyboardToolbar)).top),
        );
        expect(
          tester.getRect(find.byType(MonkeyTerminalView)).bottom,
          lessThanOrEqualTo(keys.first.top),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('keeps Fn and the keyboard key above a keyboard that covers '
          'the propped page', (tester) async {
        useProppedDisplay(tester, keyboard: true);
        await pumpScreen(tester);

        var keys = proppedKeyRects(tester, [
          'Browse files',
          'Hide extra keys',
          'Show menu',
          'Hide system keyboard',
        ]);
        final toolbar = tester.getRect(find.byType(KeyboardToolbar));
        expect(toolbar.bottom, 455.5);
        expect(keys.first.bottom, toolbar.top - displayFoldContentGutter);

        // Without the extra keys, the keys sit on the keyboard, clear of the
        // crease.
        await tester.tap(findTooltip('Hide extra keys'));
        await tester.pump();
        expect(find.byType(KeyboardToolbar), findsNothing);
        keys = proppedKeyRects(tester, [
          'Browse files',
          'Show extra keys',
          'Show menu',
          'Hide system keyboard',
        ]);
        expect(keys.first.bottom, 455.5 - displayFoldContentGutter);
        expect(
          tester.getRect(find.byType(MonkeyTerminalView)).bottom,
          lessThanOrEqualTo(keys.first.top),
        );

        tester.testTextInput.log.clear();
        await tester.tap(findTooltip('Hide system keyboard'));
        await tester.pump();
        expect(
          tester.testTextInput.log.map((call) => call.method),
          contains('TextInput.hide'),
        );
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      group('with a system vertical bar', () {
        // iPhone Duo's outer display, as the iOS 27.1 simulator reports it.
        const outerDisplay = Size(466, 678);
        const verticalBar = SystemVerticalBar(
          edge: SystemVerticalBarEdge.right,
          itemColumn: Rect.fromLTRB(396, 174, 440, 644),
        );

        void useOuterDisplay(WidgetTester tester) {
          tester.view
            ..physicalSize = outerDisplay
            ..devicePixelRatio = 1
            ..padding = const FakeViewPadding(right: 84, bottom: 34)
            ..viewPadding = const FakeViewPadding(right: 84, bottom: 34);
          addTearDown(tester.view.reset);
        }

        testWidgets('stands the bar controls in it and names the host in a '
            'line in place of the title bar', (tester) async {
          useOuterDisplay(tester);
          await pumpScreen(tester, verticalBar: verticalBar);

          expect(find.byType(AppBar), findsNothing);
          final identity = find.bySemanticsLabel(
            'Terminal test host, Connected, '
            'root@terminal.example.com · session #7',
          );
          expect(
            tester.getSemantics(identity),
            isSemantics(
              label:
                  'Terminal test host, Connected, '
                  'root@terminal.example.com · session #7',
              isHeader: true,
            ),
          );
          final identityRect = tester.getRect(identity);
          expect(identityRect.top, 0);
          expect(
            identityRect.right,
            lessThanOrEqualTo(outerDisplay.width - 84),
          );
          expect(
            tester.getRect(find.byType(MonkeyTerminalView)).top,
            lessThan(kToolbarHeight),
          );
          // The rail holds actions only; the line shows the status.
          expect(
            find.descendant(
              of: find.byType(VerticalBarRail),
              matching: find.bySemanticsLabel(
                RegExp('Terminal connection status'),
              ),
            ),
            findsNothing,
          );
          final column = verticalBar.itemColumn;
          for (final tooltip in [
            'Browse files',
            'Hide extra keys',
            'Show system keyboard',
          ]) {
            final rect = tester.getRect(findTooltip(tooltip));
            expect(rect.center.dx, column.center.dx, reason: tooltip);
            expect(rect.top, greaterThanOrEqualTo(column.top), reason: tooltip);
          }
          // The keyboard key is nearest the thumb.
          expect(
            tester.getRect(findTooltip('Show system keyboard')).bottom,
            column.bottom,
          );
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets('grows the host line with large text', (tester) async {
          useOuterDisplay(tester);
          tester.platformDispatcher.textScaleFactorTestValue = 3;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await pumpScreen(tester, verticalBar: verticalBar);

          final identity = find.bySemanticsLabel(
            RegExp('^Terminal test host, Connected'),
          );
          final identityRect = tester.getRect(identity);
          final text = tester.getRect(
            find.descendant(
              of: identity,
              matching: find.textContaining(
                'Terminal test host',
                findRichText: true,
              ),
            ),
          );
          expect(identityRect.height, greaterThan(28));
          expect(text.top, greaterThanOrEqualTo(identityRect.top));
          expect(text.bottom, lessThanOrEqualTo(identityRect.bottom));
          expect(
            tester.getRect(find.byType(MonkeyTerminalView)).top,
            greaterThanOrEqualTo(identityRect.bottom),
          );
          expect(tester.takeException(), isNull);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets('moves controls the keyboard leaves no room for into the '
            'menu', (tester) async {
          useOuterDisplay(tester);
          tester.view.viewInsets = const FakeViewPadding(bottom: 320);
          await pumpScreen(tester, verticalBar: verticalBar);

          // Three controls fit above the keyboard: the keyboard key, the menu
          // and the extra keys.
          expect(findTooltip('Browse files'), findsNothing);
          expect(findTooltip('Hide extra keys'), findsOneWidget);

          await tester.tap(findTooltip('Show menu'));
          await _settle(tester);
          expect(find.text('Browse files'), findsOneWidget);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets(
          'keeps the title bar when no key fits in the vertical bar',
          (tester) async {
            useOuterDisplay(tester);
            // A Live Activity's status cluster and a very tall keyboard leave
            // the item column no room at all.
            tester.view.viewInsets = const FakeViewPadding(bottom: 420);
            await pumpScreen(
              tester,
              verticalBar: const SystemVerticalBar(
                edge: SystemVerticalBarEdge.right,
                itemColumn: Rect.fromLTRB(396, 264, 440, 644),
              ),
            );

            final appBar = find.byType(AppBar);
            expect(appBar, findsOneWidget);
            expect(find.byType(VerticalBarRail), findsNothing);
            for (final tooltip in ['Show menu', 'Browse files']) {
              expect(
                find.descendant(of: appBar, matching: findTooltip(tooltip)),
                findsOneWidget,
                reason: tooltip,
              );
            }
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );

        testWidgets('keeps every control in reach when one key fits in the '
            'vertical bar', (tester) async {
          useOuterDisplay(tester);
          // A Live Activity's status cluster and a tall keyboard leave
          // (678 - 336 - 8) - 264 = 70 pt: room for one key.
          tester.view.viewInsets = const FakeViewPadding(bottom: 336);
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: true);
          addTearDown(() => keyboard.debugSetVisible(visible: null));
          await tester.pumpWidget(
            buildScreen(
              child: MaterialApp(
                builder: (context, child) => _withAppScopes(
                  child!,
                  appShortcuts: false,
                  verticalBar: const SystemVerticalBar(
                    edge: SystemVerticalBarEdge.right,
                    itemColumn: Rect.fromLTRB(396, 264, 440, 644),
                  ),
                ),
                home: const Scaffold(body: Text('hosts')),
              ),
            ),
          );
          // A pushed screen, so Back applies.
          unawaited(
            tester
                .state<NavigatorState>(find.byType(Navigator))
                .push(
                  MaterialPageRoute<void>(
                    builder: (_) => TerminalScreen(
                      hostId: host.id,
                      connectionId: session.connectionId,
                    ),
                  ),
                ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));

          expect(find.byType(AppBar), findsNothing);
          final rail = find.byType(VerticalBarRail);
          expect(
            find.descendant(of: rail, matching: findTooltip('Show menu')),
            findsOneWidget,
          );
          for (final tooltip in [
            'Back',
            'Hide system keyboard',
            'Browse files',
            'Hide extra keys',
          ]) {
            expect(
              find.descendant(of: rail, matching: findTooltip(tooltip)),
              findsNothing,
              reason: tooltip,
            );
          }

          await tester.tap(findTooltip('Show menu'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          // The menu opens upward from its key, clear of the keyboard.
          for (final label in [
            'Back',
            'Browse files',
            'Hide extra keys',
            'Hide keyboard',
          ]) {
            expect(
              find.text(label).hitTestable(),
              findsOneWidget,
              reason: label,
            );
            expect(
              tester.getRect(find.text(label)).bottom,
              lessThanOrEqualTo(outerDisplay.height - 336),
              reason: label,
            );
          }

          await tester.tap(find.text('Back'));
          for (var frame = 0; frame < 4; frame += 1) {
            await tester.pump(const Duration(milliseconds: 300));
          }
          expect(find.byType(TerminalScreen), findsNothing);
          expect(find.text('hosts'), findsOneWidget);
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

        testWidgets('clears the bar once for the window navigator rows', (
          tester,
        ) async {
          useOuterDisplay(tester);
          await pumpTmuxScreen(
            tester,
            _MockTmuxService(),
            verticalBar: verticalBar,
          );
          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          // The navigator ends at the bar; its rows keep only their own
          // 4 pt end padding.
          final navigatorRight = outerDisplay.width - 84;
          expect(
            tester.getRect(find.byKey(const ValueKey('tmux-handle-bar'))).right,
            navigatorRight,
          );
          expect(
            tester
                .getRect(find.widgetWithIcon(IconButton, Icons.close).first)
                .right,
            navigatorRight - 4,
          );
          expect(
            tester.getRect(find.text('New window')).left,
            lessThan(navigatorRight / 2),
          );
          await tester.pump(const Duration(seconds: 3));
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      });

      testWidgets('keeps the window sidebar rows clear of only their own '
          'padding beside a vertical bar', (tester) async {
        useFoldedDisplay(
          tester,
          size: const Size(951, 669),
          fold: const Rect.fromLTWH(475, 0, 0, 669),
          state: DisplayFeatureState.postureFlat,
        );
        tester.view
          ..padding = const FakeViewPadding(right: 84, bottom: 20)
          ..viewPadding = const FakeViewPadding(right: 84, bottom: 20);
        await pumpTmuxScreen(tester, _MockTmuxService());
        await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // The bar's inset lies on the terminal's side, not the sidebar's.
        expect(
          tester
              .getRect(find.widgetWithIcon(IconButton, Icons.close).first)
              .right,
          tmuxSidebarExpandedWidth - 4,
        );
        await tester.pump(const Duration(seconds: 3));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('touching the terminal dismisses the expanded tmux bar', (
        tester,
      ) async {
        final tmuxService = _MockTmuxService();
        await pumpTmuxScreen(tester, tmuxService);

        await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        final dismissRegion = find.byKey(
          const ValueKey('tmux-terminal-dismiss-region'),
        );
        expect(dismissRegion, findsOneWidget);

        await tester.tapAt(const Offset(20, 120));
        await tester.pump();

        expect(dismissRegion, findsNothing);
        expect(find.byType(TerminalScreen), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('expanding and collapsing the tmux bar leaves it in place', (
        tester,
      ) async {
        await pumpTmuxScreen(tester, _MockTmuxService());
        final handle = find.byKey(const ValueKey('tmux-handle-bar'));
        final dismissRegion = find.byKey(
          const ValueKey('tmux-terminal-dismiss-region'),
        );
        // A new MediaQuery above the bar means its GlobalKey moved the whole
        // subtree. An element the move skips keeps the old one, which is
        // unmounted by then, and throws when it next builds.
        Element barMediaQuery() => tester
            .element(handle)
            .getElementForInheritedWidgetOfExactType<MediaQuery>()!;
        final collapsed = barMediaQuery();

        await tester.tap(handle);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(dismissRegion, findsOneWidget);
        expect(barMediaQuery(), same(collapsed));

        await tester.tap(handle);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(dismissRegion, findsNothing);
        expect(barMediaQuery(), same(collapsed));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'Android back dismisses the expanded tmux bar before leaving the terminal',
        (tester) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          final dismissRegion = find.byKey(
            const ValueKey('tmux-terminal-dismiss-region'),
          );
          expect(dismissRegion, findsOneWidget);

          await tester.binding.handlePopRoute();
          await tester.pump();

          expect(dismissRegion, findsNothing);
          expect(find.byType(TerminalScreen), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'Android back closes find, then the expanded tmux bar, one per press',
        (tester) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final dismissRegion = find.byKey(
            const ValueKey('tmux-terminal-dismiss-region'),
          );
          expect(dismissRegion, findsOneWidget);

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Find'));
          await _settle(tester);
          final findBar = find.byKey(
            const ValueKey<String>('terminal-search-bar'),
          );
          expect(findBar, findsOneWidget);
          expect(dismissRegion, findsOneWidget);

          await tester.binding.handlePopRoute();
          await _settle(tester);
          expect(findBar, findsNothing);
          expect(dismissRegion, findsOneWidget);

          await tester.binding.handlePopRoute();
          await _settle(tester);
          expect(dismissRegion, findsNothing);
          expect(find.byType(TerminalScreen), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'hiding the expanded tmux bar restores normal back handling',
        (tester) async {
          final tmuxService = _MockTmuxService();
          await pumpTmuxScreen(tester, tmuxService);

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          final popScope = find.byWidgetPredicate(
            (widget) => widget is PopScope,
          );
          final dismissRegion = find.byKey(
            const ValueKey('tmux-terminal-dismiss-region'),
          );
          expect(dismissRegion, findsOneWidget);
          expect(tester.widget<PopScope<Object?>>(popScope).canPop, isFalse);

          await openTerminalOverflowSubmenu(tester, 'Options');
          await tester.tap(find.text('Hide tmux bar'));
          await _settle(tester);

          expect(dismissRegion, findsNothing);
          expect(tester.widget<PopScope<Object?>>(popScope).canPop, isTrue);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'tmux bar passes host yolo mode when resuming an AI session',
        (tester) async {
          final tmuxService = _MockTmuxService();
          final discoveryService = _MockAgentSessionDiscoveryService();
          final settingsService = SettingsService(db);
          final cliLaunchPreferencesService = HostCliLaunchPreferencesService(
            settingsService,
          );
          const codexSession = ToolSessionInfo(
            toolName: 'Codex',
            sessionId: 'codex-session',
            workingDirectory: '/home/demo/project',
            summary: 'Resume codex work',
          );

          await cliLaunchPreferencesService.setPreferencesForHost(
            host.id,
            const HostCliLaunchPreferences(startInYoloMode: true),
          );
          when(
            () => tmuxService.createWindow(
              session,
              'work',
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => tmuxService.hasForegroundClientOrThrow(
              session,
              'work',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => true);
          when(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
            ),
          ).thenAnswer((invocation) {
            final toolName = invocation.namedArguments[#toolName] as String?;
            return Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(
                sessions: toolName == 'Codex'
                    ? const <ToolSessionInfo>[codexSession]
                    : const <ToolSessionInfo>[],
                attemptedTools: toolName == null
                    ? const <String>[]
                    : [toolName],
              ),
            );
          });
          when(
            () => discoveryService.buildResumeCommand(
              codexSession,
              startInYoloMode: true,
            ),
          ).thenReturn("codex --yolo resume 'codex-session'");

          await pumpTmuxScreen(
            tester,
            tmuxService,
            settingsServiceOverride: settingsService,
            agentSessionDiscoveryServiceOverride: discoveryService,
          );

          await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.ensureVisible(find.text('AI Sessions'));
          await tester.tap(find.text('AI Sessions'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.ensureVisible(find.text('Codex'));
          await tester.tap(find.text('Codex'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.text('Resume codex work'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          verify(
            () => discoveryService.buildResumeCommand(
              codexSession,
              startInYoloMode: true,
            ),
          ).called(1);
          verify(
            () => tmuxService.createWindow(
              session,
              'work',
              command: "codex --yolo resume 'codex-session'",
              workingDirectory: '/home/demo/project',
            ),
          ).called(1);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      for (final (running, attachFails) in [
        (false, false),
        (true, false),
        (false, true),
      ]) {
        testWidgets(
          running
              ? 'a worktree preset attaching to a running session creates nothing'
              : attachFails
              ? 'a worktree preset whose attach shell fails rolls back'
              : 'a worktree preset starts its agent in a new worktree',
          (tester) async {
            final settingsService = SettingsService(db);
            final presetService = AgentLaunchPresetService(settingsService);
            final installer = _MockMonkeyMuxInstallerService();
            final monkeyMuxService = _MockMonkeyMuxService()
              ..installedHelpersStatus = running
                  ? const MonkeyMuxServerStatus(
                      version: '0.1.10',
                      capabilities: {},
                    )
                  : null;
            final tmuxService = _MockTmuxService();
            final worktrees = FakeAgentWorktreeService(
              path: '/work/project.worktrees/agent',
            );
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );
            host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
            await presetService.setPresetForHost(
              host.id,
              const AgentLaunchPreset(
                tool: AgentLaunchTool.copilotCli,
                workingDirectory: '/work/project',
                tmuxSessionName: 'agents',
                remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                worktree: AgentWorktreeLaunchOptions(),
              ),
            );
            when(
              () => installer.ensureInstalled(
                session,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.10',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                session,
                'agents',
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, 'agents'))
                .thenAnswer(
                  (_) async => [
                    TmuxWindow(
                      index: 0,
                      name: 'Copilot CLI',
                      isActive: true,
                      currentPath: running
                          ? '/work/project'
                          : '/work/project.worktrees/agent',
                    ),
                  ],
                );
            when(() => monkeyMuxService.watchWindowChanges(session, 'agents'))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(() => tmuxService.detectInstalledAgentTools(session))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            final executedCommands = <String>[];
            when(
              () => sshClient.execute(any(), pty: _interactivePty()),
            ).thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              executedCommands.add(command);
              if (attachFails && command.contains(' attach')) {
                throw Exception('channel open refused');
              }
              return shellChannel;
            });

            await tester.pumpWidget(
              buildScreen(
                overrides: [
                  settingsServiceProvider.overrideWithValue(settingsService),
                  monkeyMuxInstallerServiceProvider.overrideWithValue(
                    installer,
                  ),
                  tmuxServiceProvider.overrideWithValue(tmuxService),
                  monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                  agentWorktreeLauncherProvider.overrideWithValue(
                    AgentWorktreeLauncher(
                      service: worktrees,
                      registry: AgentWorktreeRegistry(settingsService),
                      wait: (_) async {},
                    ),
                  ),
                ],
              ),
            );
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));

            final attach = executedCommands
                .where((command) => command.contains(' attach'))
                .single;
            if (running) {
              expect(worktrees.created, isEmpty);
              expect(attach, contains('/work/project'));
              expect(attach, isNot(contains('.worktrees')));
              // Attach only: if the session ended after the probe, creating
              // it would start the agent in the shared checkout.
              expect(attach, contains('--existing'));
            } else {
              expect(worktrees.created, hasLength(1));
              expect(attach, contains('/work/project.worktrees/agent'));
              expect(attach, isNot(contains('--existing')));
            }
            // An attach that never ran leaves no worktree, even though the
            // session lists a window there.
            expect(
              worktrees.removed,
              attachFails ? worktrees.created : isEmpty,
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      for (final agentStays in [true, false]) {
        testWidgets(
          agentStays
              ? 'a tmux worktree preset launches in the worktree and checks its panes'
              : 'a tmux worktree preset rolls back when its session is gone',
          (tester) async {
            final settingsService = SettingsService(db);
            final presetService = AgentLaunchPresetService(settingsService);
            final tmuxService = _MockTmuxService();
            final registry = MemoryAgentWorktreeRegistry();
            final worktrees =
                FakeAgentWorktreeService(path: '/work/project.worktrees/agent')
                  ..tmuxAnswers = [
                    null,
                    if (agentStays)
                      ['/work/project.worktrees/agent']
                    else ...[
                      // Seen running without the worktree, then gone.
                      ['/work/project'],
                      null,
                    ],
                  ];
            host = _buildHost(id: host.id, autoConnectCommand: 'codex');
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );
            await presetService.setPresetForHost(
              host.id,
              const AgentLaunchPreset(
                tool: AgentLaunchTool.codex,
                workingDirectory: '/work/project',
                tmuxSessionName: 'agents',
                remoteMuxBackend: RemoteMuxBackend.tmux,
                worktree: AgentWorktreeLaunchOptions(),
              ),
            );
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});

            await tester.pumpWidget(
              buildScreen(
                overrides: [
                  settingsServiceProvider.overrideWithValue(settingsService),
                  tmuxServiceProvider.overrideWithValue(tmuxService),
                  agentWorktreeServiceProvider.overrideWithValue(worktrees),
                  agentWorktreeLauncherProvider.overrideWithValue(
                    AgentWorktreeLauncher(
                      service: worktrees,
                      registry: registry,
                      wait: (_) async {},
                    ),
                  ),
                ],
              ),
            );
            for (var frame = 0; frame < 4; frame++) {
              await tester.pump(const Duration(milliseconds: 500));
            }

            final written = utf8.decode(
              shellWrites.expand((chunk) => chunk).toList(growable: false),
            );
            // One probe before the launch, then the pane check until it settles.
            expect(worktrees.tmuxProbes.toSet(), {'agents'});
            expect(
              worktrees.tmuxProbes,
              hasLength(
                agentStays ? 2 : 1 + agentWorktreeLaunchCheckSchedule.length,
              ),
            );
            expect(worktrees.created, hasLength(1));
            // A line kill first drops anything typed during the setup.
            expect(written, contains("\x15tmux new-session -A -s 'agents'"));
            expect(written, contains("-c '/work/project.worktrees/agent'"));
            if (agentStays) {
              expect(worktrees.removed, isEmpty);
              expect(registry.records, worktrees.created);
            } else {
              expect(worktrees.removed, worktrees.created);
              expect(registry.records, isEmpty);
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      testWidgets(
        'a tmux worktree preset joining a running session creates nothing',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final tmuxService = _MockTmuxService();
          final worktrees = FakeAgentWorktreeService()
            ..tmuxAnswers = [
              ['/work/project'],
            ];
          host = _buildHost(id: host.id, autoConnectCommand: 'codex');
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.codex,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.tmux,
              worktree: AgentWorktreeLaunchOptions(),
            ),
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentWorktreeServiceProvider.overrideWithValue(worktrees),
                agentWorktreeLauncherProvider.overrideWithValue(
                  AgentWorktreeLauncher(
                    service: worktrees,
                    registry: MemoryAgentWorktreeRegistry(),
                    wait: (_) async {},
                  ),
                ),
              ],
            ),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 500));
          }

          final written = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(worktrees.created, isEmpty);
          // Attach only: if the session ended after the probe, creating it
          // would start the agent in the shared checkout.
          expect(written, contains("\x15tmux attach-session -t '=agents'"));
          expect(written, isNot(contains('new-session')));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a tmux worktree preset keeps its worktree when the session is never seen',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final tmuxService = _MockTmuxService();
          final registry = MemoryAgentWorktreeRegistry();
          // The probe may be looking at another tmux server than the shell
          // used, so "absent" after the launch is not a reason to remove.
          final worktrees = FakeAgentWorktreeService(
            path: '/work/project.worktrees/agent',
          );
          host = _buildHost(id: host.id, autoConnectCommand: 'codex');
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.codex,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.tmux,
              worktree: AgentWorktreeLaunchOptions(),
            ),
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentWorktreeServiceProvider.overrideWithValue(worktrees),
                agentWorktreeLauncherProvider.overrideWithValue(
                  AgentWorktreeLauncher(
                    service: worktrees,
                    registry: registry,
                    wait: (_) async {},
                  ),
                ),
              ],
            ),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 500));
          }

          final written = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(worktrees.created, hasLength(1));
          expect(written, contains("-c '/work/project.worktrees/agent'"));
          expect(worktrees.removed, isEmpty);
          expect(registry.records, worktrees.created);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a tmux probe that cannot answer reattaches without a worktree',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final tmuxService = _MockTmuxService();
          final worktrees = FakeAgentWorktreeService()
            ..tmuxError = const AgentWorktreeException(
              AgentWorktreeErrorKind.unavailable,
            );
          host = _buildHost(id: host.id, autoConnectCommand: 'codex');
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.codex,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.tmux,
              worktree: AgentWorktreeLaunchOptions(),
            ),
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentWorktreeServiceProvider.overrideWithValue(worktrees),
                agentWorktreeLauncherProvider.overrideWithValue(
                  AgentWorktreeLauncher(
                    service: worktrees,
                    registry: MemoryAgentWorktreeRegistry(),
                    wait: (_) async {},
                  ),
                ),
              ],
            ),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 500));
          }

          final written = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(worktrees.created, isEmpty);
          expect(written, contains("tmux attach-session -t '=agents'"));
          expect(written, isNot(contains('new-session')));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final imported in [false, true]) {
        testWidgets('a link attaches a preset workspace without its agent, '
            'imported: $imported', (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final cliLaunchPreferencesService = HostCliLaunchPreferencesService(
            settingsService,
          );
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          host = _buildHost(
            id: host.id,
            autoConnectCommand: 'copilot',
            autoConnectRequiresConfirmation: imported,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ),
          );
          await cliLaunchPreferencesService.setPreferencesForHost(
            host.id,
            const HostCliLaunchPreferences(startInYoloMode: true),
          );
          when(() => monetizationService.canUseFeature(any()))
              .thenAnswer((_) async => true);
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.10',
            ),
          );
          when(
            () =>
                monkeyMuxService.hasForegroundClientOrThrow(session, 'agents'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'agents'))
              .thenAnswer(
                (_) async => const <TmuxWindow>[
                  TmuxWindow(index: 0, name: 'Copilot CLI', isActive: true),
                ],
              );
          when(() => monkeyMuxService.watchWindowChanges(session, 'agents'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  openedFromLink: true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          final attachCommands = executedCommands
              .where((command) => command.contains(' attach'))
              .toList(growable: false);
          expect(attachCommands, hasLength(1));
          final attachCommand = attachCommands.single;
          expect(attachCommand, contains('/tmp/monkeymux'));
          expect(attachCommand, contains('agents'));
          expect(attachCommand, isNot(contains('--command')));
          expect(attachCommand, isNot(contains('--name')));
          expect(attachCommand, isNot(contains('copilot --yolo')));
          // Never create a workspace that would then ignore the preset's agent.
          expect(attachCommand, contains('--existing'));
          // An attach alone is not the imported command, so it neither asks
          // about it nor clears its review flag.
          expect(find.text('Review auto-connect command'), findsNothing);
          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
          verifyNever(() => hostRepository.updateFields(any(), any()));
          expect(
            shellWrites.map(utf8.decode).join(),
            isNot(contains('copilot')),
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      for (final (workspaceRunning, attachFindsWorkspace, imported) in [
        (true, true, false),
        // The workspace stopped between the status probe and the attach.
        (true, false, false),
        (false, true, false),
        // The link's sheet was the review, so an imported host is not asked
        // again about the attach that starts the agent.
        (false, true, true),
      ]) {
        testWidgets('a confirmed preset starts its agent once, running: '
            '$workspaceRunning, attached: $attachFindsWorkspace, '
            'imported: $imported', (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService()
            ..runningStatus = workspaceRunning
                ? const MonkeyMuxServerStatus(
                    version: '0.1.10',
                    capabilities: <String>{},
                  )
                : null;
          final tmuxService = _MockTmuxService();
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          host = _buildHost(
            id: host.id,
            autoConnectCommand: 'copilot',
            autoConnectRequiresConfirmation: imported,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ),
          );
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.10',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              'agents',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) async => attachFindsWorkspace);
          when(
            () => monkeyMuxService.listWindows(
              session,
              'agents',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer(
            (_) async => const <TmuxWindow>[
              TmuxWindow(index: 0, name: 'shell', isActive: true),
            ],
          );
          when(
            () => monkeyMuxService.watchWindowChanges(
              session,
              'agents',
              extraFlags: any(named: 'extraFlags'),
            ),
          ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          Future<void> createAgentWindow() => monkeyMuxService.createWindow(
            session,
            'agents',
            command: any(named: 'command'),
            name: any(named: 'name'),
            workingDirectory: any(named: 'workingDirectory'),
            extraFlags: any(named: 'extraFlags'),
          );
          when(createAgentWindow).thenAnswer((_) async {});
          when(
            () => monkeyMuxService.refreshTerminalTheme(
              session,
              'agents',
              any(),
              extraFlags: any(named: 'extraFlags'),
              forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
            ),
          ).thenAnswer((_) async {});
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  startPresetAgent: true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
          // Skipping the review once must not trust the host for later.
          verifyNever(() => hostRepository.updateFields(any(), any()));
          final attachCommand = executedCommands.singleWhere(
            (command) => command.contains(' attach'),
          );
          // A new workspace starts the agent itself. A running one ignores the
          // attach command, so the attach carries none and must find the
          // workspace, and the agent opens in a new window instead.
          if (workspaceRunning) {
            expect(attachCommand, isNot(contains('--command')));
            expect(attachCommand, contains('--existing'));
          } else {
            expect(attachCommand, contains('--command'));
            expect(attachCommand, isNot(contains('--existing')));
          }
          if (workspaceRunning && attachFindsWorkspace) {
            verify(
              () => monkeyMuxService.createWindow(
                session,
                'agents',
                command: 'copilot',
                name: 'Copilot CLI',
                workingDirectory: '/work/project',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).called(1);
          } else {
            verifyNever(createAgentWindow);
          }

          // Let a failed detection's retries run out before teardown.
          for (var step = 0; step < 6; step++) {
            await tester.pump(const Duration(seconds: 10));
          }
          verifyNever(createAgentWindow);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      testWidgets(
        'a link never creates a worktree for a MonkeyMux worktree preset',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final installer = _MockMonkeyMuxInstallerService();
          // A stopped workspace is where a launch would create the worktree.
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          final worktrees = FakeAgentWorktreeService(
            path: '/work/project.worktrees/agent',
          );
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
              worktree: AgentWorktreeLaunchOptions(),
              initialPrompt: 'Fix the flaky test',
            ),
          );
          when(
            () => installer.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.10',
            ),
          );
          when(
            () =>
                monkeyMuxService.hasForegroundClientOrThrow(session, 'agents'),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, 'agents'))
              .thenAnswer(
                (_) async => const <TmuxWindow>[
                  TmuxWindow(index: 0, name: 'shell', isActive: true),
                ],
              );
          when(() => monkeyMuxService.watchWindowChanges(session, 'agents'))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(installer),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                agentWorktreeLauncherProvider.overrideWithValue(
                  AgentWorktreeLauncher(
                    service: worktrees,
                    registry: AgentWorktreeRegistry(settingsService),
                    wait: (_) async {},
                  ),
                ),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  openedFromLink: true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(worktrees.created, isEmpty);
          expect(worktrees.targets, isEmpty);
          expect(
            monkeyMuxService.runningServerStatusFromInstalledHelpersCalls,
            0,
          );
          final attach = executedCommands
              .where((command) => command.contains(' attach'))
              .single;
          expect(attach, contains('--existing'));
          expect(attach, isNot(contains('--command')));
          expect(attach, isNot(contains('.worktrees')));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('a link only reattaches to a tmux worktree preset session', (
        tester,
      ) async {
        final settingsService = SettingsService(db);
        final presetService = AgentLaunchPresetService(settingsService);
        final tmuxService = _MockTmuxService();
        // No session: a launch would create the worktree and start codex.
        final worktrees = FakeAgentWorktreeService(
          path: '/work/project.worktrees/agent',
        )..tmuxAnswers = [null];
        host = _buildHost(id: host.id, autoConnectCommand: 'codex');
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: session.config,
        );
        await presetService.setPresetForHost(
          host.id,
          const AgentLaunchPreset(
            tool: AgentLaunchTool.codex,
            workingDirectory: '/work/project',
            tmuxSessionName: 'agents',
            remoteMuxBackend: RemoteMuxBackend.tmux,
            worktree: AgentWorktreeLaunchOptions(),
          ),
        );
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});

        await tester.pumpWidget(
          buildScreen(
            overrides: [
              settingsServiceProvider.overrideWithValue(settingsService),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              agentWorktreeServiceProvider.overrideWithValue(worktrees),
              agentWorktreeLauncherProvider.overrideWithValue(
                AgentWorktreeLauncher(
                  service: worktrees,
                  registry: MemoryAgentWorktreeRegistry(),
                  wait: (_) async {},
                ),
              ),
            ],
            child: MaterialApp(
              home: TerminalScreen(
                hostId: host.id,
                connectionId: session.connectionId,
                openedFromLink: true,
              ),
            ),
          ),
        );
        for (var frame = 0; frame < 4; frame++) {
          await tester.pump(const Duration(milliseconds: 500));
        }

        final written = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(worktrees.created, isEmpty);
        expect(worktrees.tmuxProbes, isEmpty);
        expect(written, contains("\x15tmux attach-session -t '=agents'"));
        expect(written, isNot(contains('new-session')));
        expect(written, isNot(contains('codex')));
        expect(find.text('Review auto-connect command'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final windowOpens in [true, false]) {
        testWidgets(
          windowOpens
              ? 'a confirmed worktree preset opens its agent window in a new '
                    'worktree of a running workspace'
              : 'a confirmed worktree preset rolls back when its agent window '
                    'fails to open',
          (tester) async {
            const worktreePath = '/work/project.worktrees/agent';
            const running = MonkeyMuxServerStatus(
              version: '0.1.10',
              capabilities: <String>{},
            );
            final settingsService = SettingsService(db);
            final presetService = AgentLaunchPresetService(settingsService);
            final installer = _MockMonkeyMuxInstallerService();
            final monkeyMuxService = _MockMonkeyMuxService()
              ..installedHelpersStatus = running
              ..runningStatus = running;
            final tmuxService = _MockTmuxService();
            final worktrees = FakeAgentWorktreeService(path: worktreePath);
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );
            host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
            await presetService.setPresetForHost(
              host.id,
              const AgentLaunchPreset(
                tool: AgentLaunchTool.copilotCli,
                workingDirectory: '/work/project',
                tmuxSessionName: 'agents',
                remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                worktree: AgentWorktreeLaunchOptions(),
              ),
            );
            when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
            when(() => monkeyMuxService.clearCache(any()))
                .thenAnswer((_) async {});
            when(
              () => installer.ensureInstalled(
                session,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.10',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                session,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async => true);
            when(
              () => monkeyMuxService.listWindows(
                session,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer(
              (_) async => [
                const TmuxWindow(
                  index: 0,
                  name: 'shell',
                  isActive: true,
                  currentPath: '/work/project',
                ),
                if (windowOpens)
                  const TmuxWindow(
                    index: 1,
                    name: 'Copilot CLI',
                    isActive: false,
                    currentPath: worktreePath,
                  ),
              ],
            );
            when(
              () => monkeyMuxService.watchWindowChanges(
                session,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            Future<void> createAgentWindow() => monkeyMuxService.createWindow(
              session,
              'agents',
              command: any(named: 'command'),
              name: any(named: 'name'),
              workingDirectory: any(named: 'workingDirectory'),
              extraFlags: any(named: 'extraFlags'),
            );
            when(createAgentWindow).thenAnswer((_) async {
              if (!windowOpens) throw Exception('window refused');
            });
            when(
              () => monkeyMuxService.refreshTerminalTheme(
                session,
                'agents',
                any(),
                extraFlags: any(named: 'extraFlags'),
                forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
              ),
            ).thenAnswer((_) async {});
            when(() => tmuxService.detectInstalledAgentTools(session))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            final executedCommands = <String>[];
            when(() => sshClient.execute(any(), pty: _interactivePty()))
                .thenAnswer((invocation) async {
                  executedCommands.add(
                    invocation.positionalArguments.single as String,
                  );
                  return shellChannel;
                });

            await tester.pumpWidget(
              buildScreen(
                overrides: [
                  settingsServiceProvider.overrideWithValue(settingsService),
                  monkeyMuxInstallerServiceProvider.overrideWithValue(
                    installer,
                  ),
                  tmuxServiceProvider.overrideWithValue(tmuxService),
                  monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                  agentWorktreeLauncherProvider.overrideWithValue(
                    AgentWorktreeLauncher(
                      service: worktrees,
                      registry: AgentWorktreeRegistry(settingsService),
                      wait: (_) async {},
                    ),
                  ),
                ],
                child: MaterialApp(
                  home: TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                    startPresetAgent: true,
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            await tester.pump();

            final attach = executedCommands
                .where((command) => command.contains(' attach'))
                .single;
            // The running workspace ignores an attach-time agent.
            expect(attach, contains('--existing'));
            expect(attach, isNot(contains('--command')));
            // The agent never starts in the shared checkout.
            expect(worktrees.created, hasLength(1));
            verify(
              () => monkeyMuxService.createWindow(
                session,
                'agents',
                command: 'copilot',
                name: 'Copilot CLI',
                workingDirectory: worktreePath,
                extraFlags: any(named: 'extraFlags'),
              ),
            ).called(1);
            expect(
              worktrees.removed,
              windowOpens ? isEmpty : worktrees.created,
            );

            // Let a failed detection's retries run out before teardown.
            for (var step = 0; step < 6; step++) {
              await tester.pump(const Duration(seconds: 10));
            }
            verifyNever(createAgentWindow);
            expect(worktrees.created, hasLength(1));
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }
    }

    if (partIndex == 3) {
      testWidgets(
        'a confirmed tmux worktree preset runs on an imported host without a '
        'second review',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final tmuxService = _MockTmuxService();
          final worktrees =
              FakeAgentWorktreeService(path: '/work/project.worktrees/agent')
                ..tmuxAnswers = [
                  null,
                  ['/work/project.worktrees/agent'],
                ];
          host = _buildHost(
            id: host.id,
            autoConnectCommand: 'codex',
            autoConnectRequiresConfirmation: true,
          );
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.codex,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.tmux,
              worktree: AgentWorktreeLaunchOptions(),
            ),
          );
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentWorktreeServiceProvider.overrideWithValue(worktrees),
                agentWorktreeLauncherProvider.overrideWithValue(
                  AgentWorktreeLauncher(
                    service: worktrees,
                    registry: MemoryAgentWorktreeRegistry(),
                    wait: (_) async {},
                  ),
                ),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  startPresetAgent: true,
                ),
              ),
            ),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 500));
          }

          final written = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
          expect(worktrees.created, hasLength(1));
          expect(written, contains("\x15tmux new-session -A -s 'agents'"));
          expect(written, contains("-c '/work/project.worktrees/agent'"));
          // Running it once must not trust the host for later.
          verifyNever(() => hostRepository.updateFields(any(), any()));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a confirmed direct preset runs on an imported host without a second '
        'review',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          host = _buildHost(
            id: host.id,
            autoConnectCommand: 'claude',
            autoConnectRequiresConfirmation: true,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(tool: AgentLaunchTool.claudeCode),
          );

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  startPresetAgent: true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
          expect(shellWrites.map(utf8.decode).join(), contains('claude\r'));
          // Skipping the review once must not trust the host for later.
          verifyNever(() => hostRepository.updateFields(any(), any()));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a confirmed preset never starts its agent again when a failed '
        'reconnect is retried',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService()
            ..runningStatus = const MonkeyMuxServerStatus(
              version: '0.1.10',
              capabilities: <String>{},
            );
          final tmuxService = _MockTmuxService();
          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          final reconnectCommands = <String>[];
          addTearDown(() async {
            await reconnectStdout.close();
            if (!reconnectDone.isCompleted) {
              reconnectDone.complete();
            }
          });
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          final reconnectSession = SshSession(
            connectionId: 8,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          final retrySession = SshSession(
            connectionId: 9,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ),
          );
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          // The first reconnect cannot reach MonkeyMux; the retry can.
          for (final testSession in <SshSession>[
            session,
            reconnectSession,
            retrySession,
          ]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer((_) async {
              if (identical(testSession, reconnectSession)) {
                throw Exception('MonkeyMux unreachable');
              }
              return const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.10',
              );
            });
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async => true);
            when(
              () => monkeyMuxService.listWindows(
                testSession,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer(
              (_) async => const <TmuxWindow>[
                TmuxWindow(index: 0, name: 'Copilot CLI', isActive: true),
              ],
            );
            when(
              () => monkeyMuxService.watchWindowChanges(
                testSession,
                'agents',
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.refreshTerminalTheme(
                testSession,
                'agents',
                any(),
                extraFlags: any(named: 'extraFlags'),
                forceForegroundRedraw: any(named: 'forceForegroundRedraw'),
              ),
            ).thenAnswer((_) async {});
            when(() => tmuxService.detectInstalledAgentTools(testSession))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            when(() => tmuxService.prefetchInstalledAgentTools(testSession))
                .thenAnswer((_) async {});
          }
          Future<void> createAgentWindow() => monkeyMuxService.createWindow(
            any(),
            'agents',
            command: any(named: 'command'),
            name: any(named: 'name'),
            workingDirectory: any(named: 'workingDirectory'),
            extraFlags: any(named: 'extraFlags'),
          );
          when(createAgentWindow).thenAnswer((_) async {});
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                reconnectCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return reconnectShell;
              });
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
              child: MaterialApp(
                home: TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                  startPresetAgent: true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          // The workspace was running, so Run opened the agent in a window.
          verify(createAgentWindow).called(1);

          await activeSessions.disconnect(session.connectionId);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.text('Reconnect'));
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            find.text(
              'Could not reconnect to the MonkeyMux session. Try again.',
            ),
            findsOneWidget,
          );

          activeSessions.reconnectSession = retrySession;
          await tester.tap(find.text('Reconnect'));
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();

          // The retry attaches like any terminal: a running workspace ignores
          // the attach-time agent, and no second agent window opens.
          final retryAttach = reconnectCommands.singleWhere(
            (command) => command.contains(' attach'),
          );
          expect(retryAttach, isNot(contains('--existing')));
          for (var step = 0; step < 6; step++) {
            await tester.pump(const Duration(seconds: 10));
          }
          verifyNever(createAgentWindow);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'reconnects a lost MonkeyMux session without launching a new agent',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final cliLaunchPreferencesService = HostCliLaunchPreferencesService(
            settingsService,
          );
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          final reconnectCommands = <String>[];
          addTearDown(() async {
            await reconnectStdout.close();
            if (!reconnectDone.isCompleted) {
              reconnectDone.complete();
            }
          });
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          final reconnectSession = SshSession(
            connectionId: 8,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ),
          );
          await cliLaunchPreferencesService.setPreferencesForHost(
            host.id,
            const HostCliLaunchPreferences(startInYoloMode: true),
          );
          when(() => monetizationService.canUseFeature(any()))
              .thenAnswer((_) async => false);
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.10',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'agents',
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(testSession, 'agents'))
                .thenAnswer(
                  (_) async => const <TmuxWindow>[
                    TmuxWindow(index: 0, name: 'Copilot CLI', isActive: true),
                  ],
                );
            when(
              () => monkeyMuxService.watchWindowChanges(testSession, 'agents'),
            ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(() => tmuxService.detectInstalledAgentTools(testSession))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            when(() => tmuxService.prefetchInstalledAgentTools(testSession))
                .thenAnswer((_) async {});
          }
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                reconnectCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return reconnectShell;
              });
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          final startupCommands = executedCommands
              .where(
                (command) =>
                    command.contains(' attach') &&
                    command.contains('--command'),
              )
              .toList(growable: false);
          expect(startupCommands, hasLength(1));
          final startupCommand = startupCommands.single;
          expect(startupCommand, contains('/tmp/monkeymux'));
          expect(startupCommand, contains('--update-policy never'));
          expect(startupCommand, contains('--cwd'));
          expect(startupCommand, contains('/work/project'));
          expect(startupCommand, contains('--name'));
          expect(startupCommand, contains('Copilot CLI'));
          expect(startupCommand, contains('copilot --yolo'));
          expect(startupCommand, contains('agents'));
          expect(
            shellWrites.map(utf8.decode).join(),
            isNot(contains('/tmp/monkeymux')),
          );
          expect(session.remoteMuxBackend, RemoteMuxBackend.monkeyMux);
          expect(session.remoteMuxSessionName, 'agents');
          expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
          expect(monkeyMuxService.resizeTerminalCalls, isNotEmpty);
          final resizeCall = monkeyMuxService.resizeTerminalCalls.last;
          expect(resizeCall.sessionName, 'agents');
          expect(resizeCall.columns, greaterThan(0));
          expect(resizeCall.rows, greaterThan(0));
          verifyNever(() => sshClient.shell(pty: any(named: 'pty')));
          verify(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: SshExecPriority.normal,
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).called(1);
          verifyNever(
            () => monetizationService.canUseFeature(
              MonetizationFeature.autoConnectAutomation,
            ),
          );

          await activeSessions.disconnect(session.connectionId);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(
            activeSessions.disconnectedConnectionIds,
            contains(session.connectionId),
          );
          expect(find.text('Disconnected'), findsOneWidget);
          expect(find.text('Reconnect'), findsOneWidget);
          expect(
            executedCommands.where((command) => command.contains(' attach')),
            hasLength(1),
          );

          await tester.tap(find.text('Reconnect'));
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final reconnectAttachCommands = reconnectCommands
              .where((command) => command.contains(' attach'))
              .toList(growable: false);
          expect(reconnectAttachCommands, hasLength(1));
          final reconnectCommand = reconnectAttachCommands.single;
          expect(reconnectCommand, contains('/tmp/monkeymux'));
          expect(reconnectCommand, contains('--existing'));
          expect(reconnectCommand, contains('--update-policy never'));
          expect(reconnectCommand, contains('agents'));
          expect(reconnectCommand, isNot(contains('--command')));
          expect(reconnectCommand, isNot(contains('--name')));
          expect(reconnectSession.remoteMuxBackend, RemoteMuxBackend.monkeyMux);
          expect(reconnectSession.remoteMuxSessionName, 'agents');

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'reloads the active native any-agent chat after reconnecting',
        (tester) async {
          final settingsService = SettingsService(db);
          final presetService = AgentLaunchPresetService(settingsService);
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          final reconnectClient = _MockSshClient();
          final reconnectShell = _MockShellChannel();
          final reconnectDone = Completer<void>();
          final reconnectStdout = StreamController<Uint8List>.broadcast();
          addTearDown(() async {
            await reconnectStdout.close();
            if (!reconnectDone.isCompleted) {
              reconnectDone.complete();
            }
          });
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          final reconnectSession = SshSession(
            connectionId: 8,
            hostId: host.id,
            client: reconnectClient,
            config: session.config,
          );
          final anyAgentKey = AcpSessionKey.of(
            hostId: host.id,
            providerId: kAcpAnyAgentProviderId,
            bridgeId: '0123456789abcdef0123456789abcdef',
            acpSessionId: 'adopted-session-1',
          );
          final acpManager =
              FakeAcpSessionManager(
                  sessions: [
                    fakeAcpSession(
                      key: anyAgentKey,
                      providerLabel: kAcpAnyAgentLabel,
                    ),
                  ],
                )
                ..remoteBridges = [
                  MonkeyMuxAcpBridgeMetadata(
                    id: anyAgentKey.bridgeId,
                    providerId: anyAgentKey.providerId,
                    sessionId: anyAgentKey.acpSessionId,
                    cwd: '/work/project',
                    provider: kAcpAnyAgentLabel,
                    commandHash: 'hash',
                    state: MonkeyMuxAcpProviderState.running,
                    clientCount: 0,
                    pendingRequestCount: 0,
                    inFlightTurnCount: 0,
                    lastActivity: DateTime(2026),
                    startedAt: DateTime(2026),
                    nextSequence: 1,
                  ),
                ]
                ..reconnectSessionResult = AcpSessionLaunchStarted(anyAgentKey)
                ..reconnectSessionState = fakeAcpSession(
                  key: anyAgentKey,
                  providerLabel: kAcpAnyAgentLabel,
                );
          addTearDown(acpManager.dispose);

          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'agents',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          await presetService.setPresetForHost(
            host.id,
            const AgentLaunchPreset(
              tool: AgentLaunchTool.copilotCli,
              workingDirectory: '/work/project',
              tmuxSessionName: 'agents',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ),
          );
          when(() => tmuxService.clearCache(any())).thenAnswer((_) async {});
          when(() => monkeyMuxService.clearCache(any()))
              .thenAnswer((_) async {});
          final windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              id: '@1',
              name: kAcpAnyAgentLabel,
              isActive: true,
              nativeAcpBridgeId: anyAgentKey.bridgeId,
              nativeAcpProviderId: anyAgentKey.providerId,
            ),
          ];
          for (final testSession in <SshSession>[session, reconnectSession]) {
            when(
              () => monkeyMuxInstallerService.ensureInstalled(
                testSession,
                priority: any(named: 'priority'),
                confirmInstall: any(named: 'confirmInstall'),
                reuseInstallation: any(named: 'reuseInstallation'),
              ),
            ).thenAnswer(
              (_) async => const MonkeyMuxInstallation(
                executablePath: '/tmp/monkeymux',
                platform: 'darwin-arm64',
                version: '0.1.279',
              ),
            );
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                testSession,
                'agents',
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(testSession, 'agents'))
                .thenAnswer((_) async => windows);
            when(
              () => monkeyMuxService.watchWindowChanges(testSession, 'agents'),
            ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.selectWindow(
                testSession,
                'agents',
                any(),
                windowId: any(named: 'windowId'),
                extraFlags: any(named: 'extraFlags'),
                clientImageSignatures: any(named: 'clientImageSignatures'),
                suppressReplay: any(named: 'suppressReplay'),
              ),
            ).thenAnswer((_) async {});
            when(() => tmuxService.detectInstalledAgentTools(testSession))
                .thenAnswer((_) async => const <AgentLaunchTool>{});
            when(() => tmuxService.prefetchInstalledAgentTools(testSession))
                .thenAnswer((_) async {});
          }
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(() => reconnectClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => reconnectShell);
          when(() => reconnectShell.stdout)
              .thenAnswer((_) => reconnectStdout.stream);
          when(() => reconnectShell.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => reconnectShell.done)
              .thenAnswer((_) => reconnectDone.future);
          when(() => reconnectShell.write(any())).thenAnswer((_) {});
          when(() => reconnectShell.resizeTerminal(any(), any(), any(), any()))
              .thenAnswer((_) {});
          when(reconnectShell.close).thenAnswer((_) {});
          final activeSessions = _TestActiveSessionsNotifier(
            session,
            reconnectSession: reconnectSession,
          )..disconnectedConnectionIds.add(reconnectSession.connectionId);

          await tester.pumpWidget(
            buildScreen(
              activeSessions: activeSessions,
              overrides: [
                settingsServiceProvider.overrideWithValue(settingsService),
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                acpSessionManagerProvider.overrideWithValue(acpManager),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(find.byType(TerminalView), findsNothing);

          // Simulate the SSH connection dropping while backgrounded (which also
          // detaches the live ACP session) and auto-reconnecting on resume.
          acpManager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  key: anyAgentKey,
                  providerLabel: kAcpAnyAgentLabel,
                  status: AcpConnectionStatus.detached,
                ),
              ],
            ),
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();
          await activeSessions.disconnect(session.connectionId);
          await tester.pump();

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          expect(
            acpManager.reconnects.map(
              (call) => (
                hostId: call.hostId,
                providerId: call.providerId,
                bridgeId: call.bridgeId,
                acpSessionId: call.acpSessionId,
              ),
            ),
            contains((
              hostId: anyAgentKey.hostId,
              providerId: anyAgentKey.providerId,
              bridgeId: anyAgentKey.bridgeId,
              acpSessionId: anyAgentKey.acpSessionId,
            )),
          );
          expect(find.byType(AgentChatScreen), findsOneWidget);
          expect(find.byType(TerminalView), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('auto-connect sends an upgraded snippet as it reads', (
        tester,
      ) async {
        final snippetId = await SnippetRepository(db).insert(
          SnippetsCompanion.insert(
            name: 'Index',
            command: r"mongosh --eval 'db.c.find(\{key:1})'",
          ),
        );
        host = _buildHost(id: host.id, autoConnectSnippetId: snippetId);
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: session.config,
        );

        await pumpScreen(tester);
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          shellWrites.map(utf8.decode).join(),
          contains("mongosh --eval 'db.c.find({key:1})'\r"),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'still reviews an imported resume command before executing it',
        (tester) async {
          const resumeCommand = 'copilot --resume saved-session';
          host = _buildHost(
            id: host.id,
            autoConnectCommand: resumeCommand,
            autoConnectRequiresConfirmation: true,
          );
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );

          await pumpScreen(tester);
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            find.text('Review imported auto-connect command'),
            findsOneWidget,
          );
          expect(find.text(resumeCommand), findsOneWidget);
          expect(shellWrites, isEmpty);

          await tester.tap(find.text('Run once'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            shellWrites.map(utf8.decode).join(),
            contains('$resumeCommand\r'),
          );
          expect(host.autoConnectRequiresConfirmation, isTrue);
          verifyNever(() => hostRepository.updateFields(any(), any()));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final (runOnce, imported) in [
        (true, false),
        (false, false),
        (true, true),
      ]) {
        testWidgets(
          'a link-opened terminal shows its auto-connect command first, '
          'run once: $runOnce, imported: $imported',
          (tester) async {
            const command = 'claude --dangerously-skip-permissions';
            host = _buildHost(
              id: host.id,
              autoConnectCommand: command,
              autoConnectRequiresConfirmation: imported,
            );
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );

            await pumpScreen(tester, openedFromLink: true);
            await tester.pump(const Duration(milliseconds: 300));

            expect(find.text('Review auto-connect command'), findsOneWidget);
            expect(
              find.textContaining('Links never run commands'),
              findsOneWidget,
            );
            expect(find.text(command), findsOneWidget);
            // A link review is one-off; it never offers to trust the host.
            expect(find.text('Always run'), findsNothing);
            expect(shellWrites, isEmpty);

            await tester.tap(find.text(runOnce ? 'Run once' : 'Skip'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));

            final written = shellWrites.map(utf8.decode).join();
            expect(
              written,
              runOnce ? contains('$command\r') : isNot(contains(command)),
            );
            verifyNever(() => hostRepository.updateFields(any(), any()));
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      for (final withExtraFlags in [true, false]) {
        testWidgets('a link reviews a tmux attach with raw extra flags, '
            'flags: $withExtraFlags', (tester) async {
          host = _buildHost(
            id: host.id,
            tmuxSessionName: 'work',
            tmuxExtraFlags: withExtraFlags ? '-L lab' : null,
            remoteMuxBackend: RemoteMuxBackend.tmux,
          );
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );

          await pumpScreen(tester, openedFromLink: true);
          await tester.pump(const Duration(milliseconds: 300));

          final written = shellWrites.map(utf8.decode).join();
          if (withExtraFlags) {
            expect(find.text('Review auto-connect command'), findsOneWidget);
            expect(find.textContaining('-L lab'), findsOneWidget);
            expect(written, isNot(contains('new-session')));
            await tester.tap(find.text('Skip'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(
              shellWrites.map(utf8.decode).join(),
              isNot(contains('new-session')),
            );
          } else {
            expect(find.text('Review auto-connect command'), findsNothing);
            expect(written, contains('new-session'));
          }
          await tester.pumpWidget(const SizedBox.shrink());
          // Let the pending detection retry observe that the screen was disposed.
          await tester.pump(resolveTmuxDetectionRetrySchedule().last);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }

      testWidgets('auto-start port forwards wait for a tap after a link', (
        tester,
      ) async {
        final portForwards = _MockPortForwardRepository();
        when(() => portForwards.getByHostId(host.id)).thenAnswer(
          (_) async => [
            PortForward(
              id: 41,
              hostId: host.id,
              name: 'db',
              localHost: '127.0.0.1',
              localPort: 5432,
              remoteHost: 'db.internal',
              remotePort: 5432,
              forwardType: 'local',
              autoStart: true,
              createdAt: DateTime(2026),
            ),
          ],
        );
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: session.config,
        );

        final activeSessions = _TestActiveSessionsNotifier(session);
        await tester.pumpWidget(
          buildScreen(
            activeSessions: activeSessions,
            overrides: [
              portForwardRepositoryProvider.overrideWithValue(portForwards),
            ],
            child: MaterialApp(
              home: TerminalScreen(
                hostId: host.id,
                connectionId: session.connectionId,
                openedFromLink: true,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.textContaining('port forwarding is off'), findsOneWidget);
        expect(session.isPortForwardActive(41), isFalse);
        expect(session.isPortForwardStarting(41), isFalse);

        await tester.tap(find.widgetWithText(SnackBarAction, 'Start'));
        await tester.pump();
        await tester.pump();

        expect(
          session.isPortForwardStarting(41) || session.isPortForwardActive(41),
          isTrue,
        );
        expect(activeSessions.automaticForwardReleases, [host.id]);
        // Let the test's unbound listener time out.
        await tester.pump(const Duration(seconds: 11));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final (openedFromLink, detectionOn) in [
        (true, true),
        // Nothing to hold back: no offer, even though the hold was placed.
        (true, false),
        (false, true),
      ]) {
        testWidgets('a link holds open-port detection on its new connection, '
            'link: $openedFromLink, detection: $detectionOn', (tester) async {
          host = _buildHost(id: host.id, autoForwardPorts: detectionOn);
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          final activeSessions = _TestActiveSessionsNotifier(session);

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            resolveConnection: true,
            openedFromLink: openedFromLink,
          );
          await tester.pump(const Duration(milliseconds: 300));

          final offer = find.textContaining('port forwarding is off');
          expect(
            activeSessions.automaticForwardHolds,
            openedFromLink ? [host.id] : isEmpty,
          );
          if (!openedFromLink || !detectionOn) {
            expect(offer, findsNothing);
          } else {
            expect(offer, findsOneWidget);
            await tester.tap(find.widgetWithText(SnackBarAction, 'Start'));
            await tester.pump();
            expect(activeSessions.automaticForwardReleases, [host.id]);
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }

      testWidgets(
        'detection started from the port forwards sheet stays on after a '
        'reconnect',
        (tester) async {
          host = _buildHost(id: host.id, autoForwardPorts: true);
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: session.config,
          );
          when(() => hostRepository.watchById(host.id))
              .thenAnswer((_) => Stream.value(host));
          final activeSessions = _TestActiveSessionsNotifier(session);

          await pumpScreen(
            tester,
            activeSessions: activeSessions,
            resolveConnection: true,
            openedFromLink: true,
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(activeSessions.automaticForwardHolds, [host.id]);

          await openTerminalOverflowMenu(tester);
          await tester.tap(terminalMenuItemButton('Port forwards'));
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('terminal-auto-forward-ports-resume')),
          );
          await _settle(tester);
          expect(activeSessions.automaticForwardReleases, [host.id]);
          Navigator.of(tester.element(find.text('Detect open ports'))).pop();
          await _settle(tester);

          await activeSessions.disconnect(session.connectionId);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.text('Reconnect'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          // The user started detection on this screen, so the reconnect does
          // not pause it again.
          expect(activeSessions.connectForceNewValues, hasLength(2));
          expect(activeSessions.automaticForwardHolds, [host.id]);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final disposeWhileSaving in [false, true]) {
        testWidgets(
          'trust persistence completes before running, disposed: $disposeWhileSaving',
          (tester) async {
            const command = 'copilot --resume saved-session';
            final saved = Completer<bool>();
            host = _buildHost(
              id: host.id,
              autoConnectCommand: command,
              autoConnectRequiresConfirmation: true,
            );
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );
            when(() => hostRepository.updateFields(any(), any()))
                .thenAnswer((_) => saved.future);

            await pumpScreen(tester);
            await tester.pump(const Duration(milliseconds: 300));
            await tester.tap(find.text('Always run'));
            await tester.pump();

            final changes =
                verify(() => hostRepository.updateFields(host.id, captureAny()))
                        .captured
                        .single
                    as HostsCompanion;
            expect(changes.autoConnectRequiresConfirmation.present, isTrue);
            expect(changes.autoConnectRequiresConfirmation.value, isFalse);
            expect(shellWrites, isEmpty);
            if (disposeWhileSaving) {
              await tester.pumpWidget(const SizedBox.shrink());
            }
            saved.complete(true);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));

            if (disposeWhileSaving) {
              expect(shellWrites, isEmpty);
            } else {
              expect(
                shellWrites.map(utf8.decode).join(),
                contains('$command\r'),
              );
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      testWidgets('prompts before installing MonkeyMux for foreground attach', (
        tester,
      ) async {
        final monkeyMuxInstallerService = _PromptingMonkeyMuxInstallerService(
          request: const MonkeyMuxInstallRequest(
            platform: 'darwin-arm64',
            version: '0.1.14',
            size: 1536,
          ),
        );
        final monkeyMuxService = _MockMonkeyMuxService();
        final tmuxService = _MockTmuxService();
        const sessionName = 'work';
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        final executedCommands = <String>[];
        when(
          () => sshClient.execute(any(), pty: _interactivePty()),
        ).thenAnswer((invocation) async {
          executedCommands.add(invocation.positionalArguments.single as String);
          return shellChannel;
        });
        when(
          () =>
              monkeyMuxService.hasForegroundClientOrThrow(session, sessionName),
        ).thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(session, sessionName))
            .thenAnswer(
              (_) async => const <TmuxWindow>[
                TmuxWindow(index: 0, name: 'shell', isActive: true),
              ],
            );
        when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});

        await tester.pumpWidget(
          buildScreen(
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            ],
          ),
        );

        await tester.pump();
        await tester.pump();

        expect(find.text('Install MonkeyMux helper?'), findsOneWidget);
        expect(find.text('Bundled version: 0.1.14'), findsOneWidget);
        expect(find.text('Platform: darwin-arm64'), findsOneWidget);
        expect(find.text('Size: 1.5 KB'), findsOneWidget);
        expect(executedCommands, isEmpty);

        await tester.tap(find.widgetWithText(FilledButton, 'Install'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final attachCommands = executedCommands
            .where((command) => command.contains(' attach'))
            .toList(growable: false);
        expect(attachCommands, hasLength(1));
        final startupCommand = attachCommands.single;
        expect(startupCommand, contains('/tmp/monkeymux'));
        expect(startupCommand, contains(' attach'));
        expect(startupCommand, contains('--update-policy never'));
        expect(startupCommand, contains(sessionName));
        expect(shellWrites.map(utf8.decode).join(), isEmpty);
        expect(session.remoteMuxBackend, RemoteMuxBackend.monkeyMux);
        expect(session.remoteMuxSessionName, sessionName);
        expect(find.byKey(const ValueKey('tmux-handle-bar')), findsOneWidget);
        verifyNever(() => sshClient.shell(pty: any(named: 'pty')));
        expect(monkeyMuxInstallerService.ensureInstalledCalls, 1);
        expect(monkeyMuxInstallerService.acceptedConfirmations, <bool>[true]);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('shows MonkeyMux helper upload progress at the bottom edge', (
        tester,
      ) async {
        final upload = Completer<void>();
        final monkeyMuxInstallerService = _PromptingMonkeyMuxInstallerService(
          request: const MonkeyMuxInstallRequest(
            platform: 'darwin-arm64',
            version: '0.1.14',
            size: 1536,
          ),
          upload: upload,
        );
        addTearDown(monkeyMuxInstallerService.progress.dispose);
        final monkeyMuxService = _MockMonkeyMuxService();
        final tmuxService = _MockTmuxService();
        const sessionName = 'work';
        session = SshSession(
          connectionId: 7,
          hostId: host.id,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        host = _buildHost(
          id: host.id,
          tmuxSessionName: sessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
        );
        when(() => sshClient.execute(any(), pty: _interactivePty()))
            .thenAnswer((_) async => shellChannel);
        when(
          () =>
              monkeyMuxService.hasForegroundClientOrThrow(session, sessionName),
        ).thenAnswer((_) async => true);
        when(() => monkeyMuxService.listWindows(session, sessionName))
            .thenAnswer(
              (_) async => const <TmuxWindow>[
                TmuxWindow(index: 0, name: 'shell', isActive: true),
              ],
            );
        when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});

        await tester.pumpWidget(
          buildScreen(
            overrides: [
              monkeyMuxInstallerServiceProvider.overrideWithValue(
                monkeyMuxInstallerService,
              ),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();

        const uploadLine = ValueKey<String>('terminal-paste-upload-line');
        // Another connection's upload never reaches this terminal.
        monkeyMuxInstallerService.progress.value = {
          session.connectionId + 1: const MonkeyMuxInstallProgress(
            uploadedBytes: 1,
            totalBytes: 2,
          ),
        };
        await tester.pump();
        expect(find.byKey(uploadLine), findsNothing);

        final handle = tester.ensureSemantics();
        await tester.tap(find.widgetWithText(FilledButton, 'Install'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final line = tester.widget<LinearProgressIndicator>(
          find.byKey(uploadLine),
        );
        expect(line.value, 0.5);
        expect(
          find.bySemanticsLabel('Installing MonkeyMux, 50 percent'),
          findsOneWidget,
        );
        handle.dispose();

        upload.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byKey(uploadLine), findsNothing);
        expect(monkeyMuxInstallerService.acceptedConfirmations, <bool>[true]);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final helper in ['matching', 'mismatched', 'missing']) {
        testWidgets(
          'defers MonkeyMux update during agent launch with $helper helper',
          (tester) async {
            final settingsService = SettingsService(db);
            final presetService = AgentLaunchPresetService(settingsService);
            final installer = _PromptingMonkeyMuxInstallerService(
              request: const MonkeyMuxInstallRequest(
                platform: 'darwin-arm64',
                version: '0.1.14',
                size: 1536,
              ),
              // Any unintended upload stays pending and prevents startup.
              upload: Completer<void>(),
            );
            addTearDown(installer.progress.dispose);
            final monkeyMuxService = _MockMonkeyMuxService()
              ..installedHelpersStatus = MonkeyMuxServerStatus(
                version: '0.1.13',
                capabilities: const {'shutdown'},
                installation: helper == 'missing'
                    ? null
                    : MonkeyMuxInstallation(
                        executablePath: '/tmp/existing-monkeymux',
                        platform: 'darwin-arm64',
                        version: helper == 'matching' ? '0.1.13' : '0.1.12',
                      ),
              )
              ..runningStatus = const MonkeyMuxServerStatus(
                version: '0.1.13',
                capabilities: {'shutdown'},
              );
            final tmuxService = _MockTmuxService();
            const sessionName = 'agents';
            session = SshSession(
              connectionId: 7,
              hostId: host.id,
              client: sshClient,
              config: session.config,
            );
            host = _buildHost(id: host.id, autoConnectCommand: 'copilot');
            await presetService.setPresetForHost(
              host.id,
              const AgentLaunchPreset(
                tool: AgentLaunchTool.copilotCli,
                workingDirectory: '/work/project',
                tmuxSessionName: sessionName,
                remoteMuxBackend: RemoteMuxBackend.monkeyMux,
              ),
            );
            final executedCommands = <String>[];
            when(() => sshClient.execute(any(), pty: _interactivePty()))
                .thenAnswer((invocation) async {
                  executedCommands.add(
                    invocation.positionalArguments.single as String,
                  );
                  return shellChannel;
                });
            when(
              () => monkeyMuxService.hasForegroundClientOrThrow(
                session,
                sessionName,
              ),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, sessionName))
                .thenAnswer(
                  (_) async => const <TmuxWindow>[
                    TmuxWindow(index: 0, name: 'Copilot CLI', isActive: true),
                  ],
                );
            when(
              () => monkeyMuxService.watchWindowChanges(session, sessionName),
            ).thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            when(() => tmuxService.detectInstalledAgentTools(session))
                .thenAnswer((_) async => const <AgentLaunchTool>{});

            await tester.pumpWidget(
              buildScreen(
                overrides: [
                  settingsServiceProvider.overrideWithValue(settingsService),
                  monkeyMuxInstallerServiceProvider.overrideWithValue(
                    installer,
                  ),
                  tmuxServiceProvider.overrideWithValue(tmuxService),
                  monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
                ],
              ),
            );
            await tester.pump();
            await tester.pump();
            expect(find.text('Update running MonkeyMux?'), findsOneWidget);
            expect(executedCommands, isEmpty);
            final canReuse = helper == 'matching';
            if (!canReuse) {
              expect(
                find.textContaining('No installed helper matches'),
                findsOneWidget,
              );
              expect(find.text('Use 0.1.13 for now'), findsNothing);
            }
            await tester.tap(
              find.text(canReuse ? 'Use 0.1.13 for now' : 'Open shell for now'),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));

            expect(installer.acceptedConfirmations, <bool>[false]);
            expect(installer.progress.value, isEmpty);
            expect(
              find.byKey(const ValueKey('terminal-paste-upload-line')),
              findsNothing,
            );
            expect(find.text('Update running MonkeyMux?'), findsNothing);
            expect(find.text('MonkeyMux is unavailable.'), findsNothing);
            expect(find.byType(SnackBar), findsNothing);
            final startupCommands = executedCommands
                .where((command) => command.contains(' attach'))
                .toList();
            if (canReuse) {
              expect(startupCommands, hasLength(1));
              final command = startupCommands.single;
              expect(command, contains('/tmp/existing-monkeymux'));
              expect(command, isNot(contains("'/tmp/monkeymux'")));
              expect(command, contains('--update-policy never'));
              expect(command, contains('--command'));
              expect(command, contains('copilot'));
              expect(command, contains('--cwd'));
              expect(command, contains('/work/project'));
              expect(command, contains('--name'));
              expect(command, contains('Copilot CLI'));
              expect(command, contains(sessionName));
              expect(session.remoteMuxBackend, RemoteMuxBackend.monkeyMux);
            } else {
              expect(startupCommands, isEmpty);
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      for (final testCase in const [
        (
          name: 'updates and restores an older MonkeyMux server',
          importedNeedsReview: false,
          runningVersion: '0.1.13',
          dialogTitle: 'Update running MonkeyMux?',
          confirmLabel: 'Update and restore',
          dialogMessage:
              'MonkeySSH will upload helper 0.1.14. It can then restart this '
              'workspace',
          capabilities: <String>{},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: true,
          warningMessage: 'The running helper cannot stop itself cleanly',
          updatePolicy: MonkeyMuxServerUpdatePolicy.always,
          notice: null,
        ),
        (
          name: 'updates and restores without reviewing the generated attach command',
          importedNeedsReview: true,
          runningVersion: '0.1.13',
          dialogTitle: 'Update running MonkeyMux?',
          confirmLabel: 'Update and restore',
          dialogMessage:
              'MonkeySSH will upload helper 0.1.14. It can then restart this '
              'workspace',
          capabilities: <String>{},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: true,
          warningMessage: 'The running helper cannot stop itself cleanly',
          updatePolicy: MonkeyMuxServerUpdatePolicy.always,
          notice: null,
        ),
        (
          name: 'defers an upgrade without reviewing the generated attach command',
          importedNeedsReview: true,
          runningVersion: '0.1.13',
          dialogTitle: 'Update running MonkeyMux?',
          confirmLabel: 'Use 0.1.13 for now',
          dialogMessage:
              'MonkeySSH will upload helper 0.1.14. It can then restart this '
              'workspace',
          capabilities: <String>{},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: true,
          warningMessage: 'The running helper cannot stop itself cleanly',
          updatePolicy: MonkeyMuxServerUpdatePolicy.never,
          notice: null,
        ),
        (
          name: 'connects to an older MonkeyMux server when update is deferred',
          importedNeedsReview: false,
          runningVersion: '0.1.13',
          dialogTitle: 'Update running MonkeyMux?',
          confirmLabel: 'Use 0.1.13 for now',
          dialogMessage:
              'MonkeySSH will upload helper 0.1.14. It can then restart this '
              'workspace',
          capabilities: {'shutdown'},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: true,
          warningMessage: 'Updating may briefly interrupt running programs',
          updatePolicy: MonkeyMuxServerUpdatePolicy.never,
          notice: null,
        ),
        (
          name: 'updates and restores while native agents are active',
          importedNeedsReview: false,
          runningVersion: '0.1.13',
          dialogTitle: 'Update running MonkeyMux?',
          confirmLabel: 'Update and restore',
          dialogMessage:
              'MonkeySSH will upload helper 0.1.14. It can then restart this '
              'workspace',
          capabilities: {'shutdown', 'acp-window-v1'},
          nativeAcpWindowCount: 2,
          showsUpgradeDecision: true,
          warningMessage:
              'Native agent windows stay connected to their running sessions',
          updatePolicy: MonkeyMuxServerUpdatePolicy.always,
          notice: null,
        ),
        (
          name: 'keeps a newer MonkeyMux server without downgrade guidance',
          importedNeedsReview: false,
          runningVersion: '0.1.15',
          dialogTitle: 'Install bundled MonkeyMux helper?',
          confirmLabel: 'Install',
          dialogMessage: 'newer than bundled 0.1.14',
          capabilities: {'shutdown'},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: false,
          warningMessage: null,
          updatePolicy: MonkeyMuxServerUpdatePolicy.never,
          notice:
              'This workspace is running MonkeyMux 0.1.15, newer than bundled '
              '0.1.14. Keeping the running server.',
        ),
        (
          name: 'keeps an unknown MonkeyMux server without upgrade guidance',
          importedNeedsReview: false,
          runningVersion: null,
          dialogTitle: 'Install bundled MonkeyMux helper?',
          confirmLabel: 'Install',
          dialogMessage: 'running a different MonkeyMux version',
          capabilities: {'shutdown'},
          nativeAcpWindowCount: 0,
          showsUpgradeDecision: false,
          warningMessage: null,
          updatePolicy: MonkeyMuxServerUpdatePolicy.never,
          notice:
              'This workspace is running a different MonkeyMux version. Keeping '
              'the running server to avoid interrupting its windows.',
        ),
      ]) {
        testWidgets(testCase.name, (tester) async {
          final deferred =
              testCase.showsUpgradeDecision &&
              testCase.updatePolicy == MonkeyMuxServerUpdatePolicy.never;
          final monkeyMuxInstallerService = _PromptingMonkeyMuxInstallerService(
            request: const MonkeyMuxInstallRequest(
              platform: 'darwin-arm64',
              version: '0.1.14',
              size: 1536,
            ),
            // A deferred update must attach without ever starting this upload.
            upload: deferred ? Completer<void>() : null,
          );
          addTearDown(monkeyMuxInstallerService.progress.dispose);
          final monkeyMuxService = _MockMonkeyMuxService()
            ..installedHelpersStatus = MonkeyMuxServerStatus(
              version: testCase.runningVersion,
              capabilities: testCase.capabilities,
              nativeAcpWindowCount: testCase.nativeAcpWindowCount,
              installation: MonkeyMuxInstallation(
                executablePath: '/tmp/existing-monkeymux',
                platform: 'darwin-arm64',
                version: testCase.runningVersion ?? '0.1.13',
              ),
            )
            ..runningStatus = MonkeyMuxServerStatus(
              version: testCase.runningVersion,
              capabilities: testCase.capabilities,
              nativeAcpWindowCount: testCase.nativeAcpWindowCount,
            );
          final tmuxService = _MockTmuxService();
          const sessionName = 'work';
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            autoConnectCommand: testCase.importedNeedsReview
                ? 'copilot --resume saved-session'
                : null,
            autoConnectRequiresConfirmation: testCase.importedNeedsReview,
          );
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, sessionName))
              .thenAnswer(
                (_) async => const <TmuxWindow>[
                  TmuxWindow(index: 0, name: 'shell', isActive: true),
                ],
              );
          when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();

          expect(find.text(testCase.dialogTitle), findsOneWidget);
          expect(
            find.text(
              'Running version: ${testCase.runningVersion ?? 'unknown'}',
            ),
            findsOneWidget,
          );
          expect(find.textContaining(testCase.dialogMessage), findsOneWidget);
          if (testCase.showsUpgradeDecision) {
            expect(
              find.textContaining('automatically restore its existing windows'),
              findsOneWidget,
            );
            expect(
              find.textContaining(testCase.warningMessage!),
              findsOneWidget,
            );
            expect(find.text('Use 0.1.13 for now'), findsOneWidget);
            expect(find.text('Update and restore'), findsOneWidget);
            expect(
              find.textContaining('Close all MonkeyMux windows'),
              findsNothing,
            );
          }
          expect(executedCommands, isEmpty);

          await tester.tap(find.text(testCase.confirmLabel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.text(testCase.dialogTitle), findsNothing);
          expect(find.text('Update running MonkeyMux?'), findsNothing);
          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
          expect(
            host.autoConnectRequiresConfirmation,
            testCase.importedNeedsReview,
          );
          verifyNever(() => hostRepository.updateFields(any(), any()));
          final attachCommands = executedCommands
              .where((command) => command.contains(' attach'))
              .toList(growable: false);
          expect(attachCommands, hasLength(1));
          final startupCommand = attachCommands.single;
          expect(
            startupCommand,
            contains(deferred ? '/tmp/existing-monkeymux' : '/tmp/monkeymux'),
          );
          expect(
            startupCommand,
            contains('--update-policy ${testCase.updatePolicy.cliValue}'),
          );
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
          expect(monkeyMuxInstallerService.acceptedConfirmations, <bool>[
            !deferred,
          ]);
          expect(
            find.byKey(const ValueKey('terminal-paste-upload-line')),
            findsNothing,
          );
          expect(
            monkeyMuxService.runningServerStatusFromInstalledHelpersCalls,
            1,
          );
          expect(monkeyMuxService.runningServerStatusCalls, 1);
          if (testCase.notice case final notice?) {
            expect(find.text(notice), findsOneWidget);
          } else {
            expect(find.byType(SnackBar), findsNothing);
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }

      // The bundled manifest version is only a packaging label. `attach` decides
      // whether to restart a running server by comparing it against the version
      // compiled into the helper binary, so when the two drift the update dialog
      // would be offered for an upgrade the helper then skips, and it would come
      // back on every connect without ever applying.
      testWidgets(
        'skips the update prompt when the helper binary matches the server',
        (tester) async {
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService()
            ..helperVersion = '0.1.13'
            ..runningStatus = const MonkeyMuxServerStatus(
              version: '0.1.13',
              capabilities: {'shutdown'},
            );
          final tmuxService = _MockTmuxService();
          const sessionName = 'work';
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
            // The manifest labels this install 0.1.14 while the binary it
            // shipped still reports 0.1.13.
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.14',
            ),
          );
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, sessionName))
              .thenAnswer(
                (_) async => const <TmuxWindow>[
                  TmuxWindow(index: 0, name: 'shell', isActive: true),
                ],
              );
          when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.text('Update running MonkeyMux?'), findsNothing);
          expect(monkeyMuxService.installedHelperVersionCalls, 1);
          // ACP executable discovery can run on a second SSH channel once the
          // terminal opens. Assert the attach count independently of that probe.
          final attachCommands = executedCommands
              .where((command) => command.contains(' attach'))
              .toList(growable: false);
          expect(attachCommands, hasLength(1));
          expect(attachCommands.single, contains('--update-policy never'));
          expect(find.byType(SnackBar), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'does not use the update UI after disposal during the status probe',
        (tester) async {
          final statusCompleter = Completer<MonkeyMuxServerStatus?>();
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService()
            ..runningStatusFuture = statusCompleter.future;
          final tmuxService = _MockTmuxService();
          const sessionName = 'work';
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            autoConnectRequiresConfirmation: true,
          );
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenAnswer(
            (_) async => const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'darwin-arm64',
              version: '0.1.14',
            ),
          );
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((_) async => shellChannel);
          when(
            () => monkeyMuxService.hasForegroundClientOrThrow(
              session,
              sessionName,
            ),
          ).thenAnswer((_) async => true);
          when(() => monkeyMuxService.listWindows(session, sessionName))
              .thenAnswer((_) async => const <TmuxWindow>[]);
          when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
              .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );
          await tester.pump();
          expect(monkeyMuxService.runningServerStatusCalls, 1);

          await tester.pumpWidget(const SizedBox.shrink());
          statusCompleter.complete(
            const MonkeyMuxServerStatus(
              version: '0.1.13',
              capabilities: {'shutdown'},
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));

          expect(tester.takeException(), isNull);
          expect(find.byType(SnackBar), findsNothing);
          expect(
            find.text('Review imported auto-connect command'),
            findsNothing,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'opens a regular terminal when MonkeyMux install prompt is declined',
        (tester) async {
          final monkeyMuxInstallerService = _PromptingMonkeyMuxInstallerService(
            request: const MonkeyMuxInstallRequest(
              platform: 'darwin-arm64',
              version: '0.1.14',
              size: 1536,
            ),
          );
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          const sessionName = 'work';
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();

          expect(find.text('Install MonkeyMux helper?'), findsOneWidget);
          expect(executedCommands, isEmpty);

          await tester.tap(find.widgetWithText(TextButton, 'Open shell'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(executedCommands, <String>[
            _trueColorLoginShellCommand(session.config),
          ]);
          expect(shellWrites, isEmpty);
          expect(find.text('Install MonkeyMux helper?'), findsNothing);
          expect(session.remoteMuxBackend, isNull);
          expect(session.remoteMuxSessionName, isNull);
          expect(monkeyMuxInstallerService.ensureInstalledCalls, 1);
          expect(monkeyMuxInstallerService.acceptedConfirmations, <bool>[
            false,
          ]);
          verify(
            () => sshClient.execute(
              _trueColorLoginShellCommand(session.config),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verifyNever(() => sshClient.shell(pty: any(named: 'pty')));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'does not fall back to tmux when MonkeyMux startup preparation fails',
        (tester) async {
          final monkeyMuxInstallerService = _MockMonkeyMuxInstallerService();
          final monkeyMuxService = _MockMonkeyMuxService();
          final tmuxService = _MockTmuxService();
          const sessionName = 'work';
          session = SshSession(
            connectionId: 7,
            hostId: host.id,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          host = _buildHost(
            id: host.id,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          final executedCommands = <String>[];
          when(() => sshClient.execute(any(), pty: _interactivePty()))
              .thenAnswer((invocation) async {
                executedCommands.add(
                  invocation.positionalArguments.single as String,
                );
                return shellChannel;
              });
          when(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: any(named: 'priority'),
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).thenThrow(Exception('install failed'));
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          await tester.pumpWidget(
            buildScreen(
              overrides: [
                monkeyMuxInstallerServiceProvider.overrideWithValue(
                  monkeyMuxInstallerService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              ],
            ),
          );

          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(executedCommands, <String>[
            _trueColorLoginShellCommand(session.config),
          ]);
          expect(shellWrites.map(utf8.decode).join(), isEmpty);
          expect(find.text('MonkeyMux is unavailable.'), findsOneWidget);
          verify(
            () => monkeyMuxInstallerService.ensureInstalled(
              session,
              priority: SshExecPriority.normal,
              confirmInstall: any(named: 'confirmInstall'),
              reuseInstallation: any(named: 'reuseInstallation'),
            ),
          ).called(1);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'skips Pro auto-connect gate when the host has no auto-connect workflow',
        (tester) async {
          when(() => monetizationService.canUseFeature(any()))
              .thenAnswer((_) async => false);

          await pumpScreen(tester);
          await tester.pump(const Duration(milliseconds: 100));

          expect(
            find.text('This auto-connect workflow needs MonkeySSH Pro to run.'),
            findsNothing,
          );
          verifyNever(
            () => monetizationService.canUseFeature(
              MonetizationFeature.autoConnectAutomation,
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'terminal tap opens the mobile keyboard when tap-to-show is enabled',
        (tester) async {
          await pumpScreen(tester);

          tester.testTextInput.log.clear();
          expect(tester.testTextInput.isVisible, isFalse);

          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isNotEmpty,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'app resume restores the mobile keyboard when it was visible',
        (tester) async {
          await pumpScreen(tester);

          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);
          tester.testTextInput.updateEditingValue(
            _editingValue('resume', selectionOffset: 6),
          );
          await tester.pump();

          tester.testTextInput.log.clear();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();

          expect(tester.testTextInput.isVisible, isFalse);
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.hide',
            ),
            isNotEmpty,
          );

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isNotEmpty,
          );
          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            const TextEditingValue(
              text: _deleteDetectionMarker,
              selection: TextSelection.collapsed(offset: 2),
            ),
          );
          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.setEditingState',
            ),
            isNotEmpty,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'Android app resume leaves a system-dismissed keyboard closed',
        (tester) async {
          // Android can retain the previous IME inset after app switching even
          // though the system keyboard itself has been dismissed.
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 500);
          addTearDown(() {
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });

          await pumpScreen(tester);
          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 344);

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump();

          expect(tester.testTextInput.isVisible, isFalse);

          tester.testTextInput.log.clear();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          await tester.pump();

          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isEmpty,
          );
          expect(tester.testTextInput.isVisible, isFalse);
          expect(findTooltip('Show system keyboard'), findsOneWidget);
          expect(findTooltip('Hide system keyboard'), findsNothing);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 844);
          final inputHandler = tester.widget<TerminalTextInputHandler>(
            find.byType(TerminalTextInputHandler),
          );
          expect(inputHandler.focusNode.hasFocus, isTrue);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'Android app background invalidates a queued keyboard request',
        (tester) async {
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 500);
          addTearDown(() {
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });

          await pumpScreen(tester);
          tester.testTextInput.log.clear();

          // Queue the post-frame keyboard request, then background the app before
          // Flutter can run it. It must not replay in the resumed window.
          await tester.tap(findTooltip('Show system keyboard'));
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          await tester.pump();

          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isEmpty,
          );
          expect(tester.testTextInput.isVisible, isFalse);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 844);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'terminal overflow menu preserves the visible mobile keyboard',
        (tester) async {
          await pumpScreen(tester);

          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);
          expect(find.byType(MenuAnchor), findsOneWidget);

          await openTerminalOverflowMenu(tester);

          expect(find.text('Snippets'), findsOneWidget);
          expect(tester.testTextInput.isVisible, isTrue);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets('extra keys toggle preserves the visible mobile keyboard', (
        tester,
      ) async {
        await pumpScreen(tester);

        await tester.tap(find.byType(MonkeyTerminalView));
        await tester.pump();

        expect(tester.testTextInput.isVisible, isTrue);

        Future<void> expectKeyboardReshownAfterToggle(String tooltip) async {
          tester.testTextInput.log.clear();

          await tester.tap(findTooltip(tooltip));
          await tester.pump();
          await tester.pump();

          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isNotEmpty,
          );
          expect(tester.testTextInput.isVisible, isTrue);
        }

        await expectKeyboardReshownAfterToggle('Hide extra keys');
        await expectKeyboardReshownAfterToggle('Show extra keys');
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'keyboard button shows the keyboard despite a stale bottom inset',
        (tester) async {
          // Simulate the broken state: the platform still reserves keyboard space
          // (a stale bottom inset) while the keyboard itself is not open.
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 500);
          addTearDown(() {
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });

          await pumpScreen(tester);

          // The keyboard is not actually shown, so the toggle must offer to show
          // it rather than treating the stale inset as a visible keyboard.
          expect(tester.testTextInput.isVisible, isFalse);
          expect(findTooltip('Show system keyboard'), findsOneWidget);
          expect(findTooltip('Hide system keyboard'), findsNothing);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 844);

          tester.testTextInput.log.clear();
          await tester.tap(findTooltip('Show system keyboard'));
          await tester.pump();
          await tester.pump();

          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.show',
            ),
            isNotEmpty,
          );
          expect(tester.testTextInput.isVisible, isTrue);

          // The toggle must reactively flip to "hide" once the keyboard is shown,
          // even though the (stale) bottom inset never changed, so a second tap
          // hides the keyboard instead of re-showing it.
          await tester.pump();
          expect(findTooltip('Hide system keyboard'), findsOneWidget);
          expect(findTooltip('Show system keyboard'), findsNothing);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 344);
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );

      testWidgets(
        'terminal overflow menu stays above the visible mobile keyboard',
        (tester) async {
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 500);
          addTearDown(() {
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });
          await pumpScreen(tester);
          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();
          await tester.pump();

          await openTerminalOverflowMenu(tester);

          const keyboardTop = 844 - 500;
          final menuScrollable = find.ancestor(
            of: find.text('Snippets'),
            matching: find.byType(SingleChildScrollView),
          );
          expect(menuScrollable, findsOneWidget);
          expect(
            tester.getBottomLeft(menuScrollable).dy,
            lessThanOrEqualTo(keyboardTop),
          );

          await tester.drag(menuScrollable, const Offset(0, -320));
          await _settle(tester);

          expect(find.text('Disconnect'), findsOneWidget);
          expect(
            tester.getBottomLeft(find.text('Disconnect')).dy,
            lessThanOrEqualTo(keyboardTop),
          );
          expect(tester.testTextInput.isVisible, isTrue);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'terminal overflow menu uses a cascading menu anchor on desktop',
        (tester) async {
          await pumpScreen(tester);

          expect(find.byType(MenuAnchor), findsOneWidget);

          await openTerminalOverflowMenu(tester);

          expect(terminalSubmenuButton('Options'), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      for (final restoreKeyboard in [true, false]) {
        testWidgets(
          'SFTP browser restores ${restoreKeyboard ? 'mobile keyboard' : 'MonkeyMux focus and mouse reporting'}',
          (tester) async {
            final openedPaths = <String>[];
            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            if (!restoreKeyboard) {
              const sessionName = 'agents';
              final windows = <TmuxWindow>[
                const TmuxWindow(
                  index: 0,
                  name: 'copilot',
                  isActive: true,
                  id: '@0',
                  currentCommand: 'copilot',
                  currentPath: '/repo',
                  agentTool: AgentLaunchTool.copilotCli,
                  terminalReportsMouseWheel: true,
                  terminalMouseReportSgr: true,
                ),
              ];

              host = _buildHost(
                id: host.id,
                tmuxSessionName: sessionName,
                remoteMuxBackend: RemoteMuxBackend.monkeyMux,
              );
              session
                ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
                ..remoteMuxSessionName = sessionName;
              createMuxFixture(tmuxService, monkeyMuxService, sessionName)
                ..stubForegroundClient()
                ..stubWindows(() => windows)
                ..stubWindowEvents()
                ..stubThemeRefresh()
                ..stubPrefetch();
              when(
                () => monkeyMuxService.currentPaneContext(
                  session,
                  sessionName,
                  priority: any(named: 'priority'),
                  extraFlags: any(named: 'extraFlags'),
                ),
              ).thenAnswer(
                (_) async => const TmuxPaneContext(
                  currentPath: '/active-monkeymux',
                  currentCommand: 'copilot',
                ),
              );
              when(() => tmuxService.detectInstalledAgentTools(session))
                  .thenAnswer((_) async => const <AgentLaunchTool>{});
            }
            final router = GoRouter(
              initialLocation:
                  '/terminal/${host.id}?connectionId=${session.connectionId}',
              routes: [
                GoRoute(
                  path: '/terminal/:hostId',
                  name: Routes.terminal,
                  builder: (context, state) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                  ),
                ),
                GoRoute(
                  path: '/sftp/:hostId',
                  name: Routes.sftp,
                  builder: (context, state) {
                    openedPaths.add(
                      state.uri.queryParameters[restoreKeyboard
                              ? 'path'
                              : 'tmuxCwd'] ??
                          '',
                    );
                    return const Scaffold(body: Text('SFTP opened'));
                  },
                ),
              ],
            );
            addTearDown(router.dispose);

            await tester.pumpWidget(
              buildScreen(
                overrides: [
                  if (!restoreKeyboard)
                    tmuxServiceProvider.overrideWithValue(tmuxService),
                  if (!restoreKeyboard)
                    monkeyMuxServiceProvider.overrideWithValue(
                      monkeyMuxService,
                    ),
                ],
                child: MaterialApp.router(routerConfig: router),
              ),
            );
            await tester.pump();
            await tester.pump();
            if (!restoreKeyboard) {
              await tester.pump(const Duration(milliseconds: 250));
              await tester.pump();
            }

            if (restoreKeyboard) {
              await tester.tap(find.byType(MonkeyTerminalView));
              await tester.pump();

              expect(tester.testTextInput.isVisible, isTrue);
              tester.testTextInput.log.clear();

              await tester.tap(findTooltip('Browse files'));
              await _settle(tester);

              expect(openedPaths, ['']);
              expect(find.text('SFTP opened'), findsOneWidget);
              expect(tester.testTextInput.isVisible, isFalse);
              expect(
                tester.testTextInput.log.where(
                  (call) => call.method == 'TextInput.hide',
                ),
                isNotEmpty,
              );

              tester.testTextInput.log.clear();
              router.pop();
              await _settle(tester);

              expect(tester.testTextInput.isVisible, isTrue);
              expect(
                tester.testTextInput.log.where(
                  (call) => call.method == 'TextInput.show',
                ),
                isNotEmpty,
              );
            } else {
              final terminalView = tester.widget<MonkeyTerminalView>(
                find.byType(MonkeyTerminalView),
              );
              expect(terminalView.touchScrollToTerminal, isTrue);
              expect(terminalView.forceSgrTouchScroll, isTrue);

              session.terminal!.write('\x1b[?1004h');
              await tester.pump();
              expect(session.terminal!.reportFocusMode, isTrue);

              // Keep the keyboard hidden to isolate focus rearming on browser close.
              tester
                  .state<MonkeyTerminalViewState>(
                    find.byType(MonkeyTerminalView),
                  )
                  .requestKeyboard();
              await tester.pump();
              expect(tester.testTextInput.isVisible, isFalse);

              await tester.tap(findTooltip('Browse files'));
              await _settle(tester);
              expect(openedPaths, ['/active-monkeymux']);
              verifyNever(
                () => tmuxService.currentPaneContext(
                  any(),
                  any(),
                  priority: any(named: 'priority'),
                  extraFlags: any(named: 'extraFlags'),
                ),
              );
              expect(find.text('SFTP opened'), findsOneWidget);
              expect(
                utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
                contains('\x1b[O'),
              );

              shellWrites.clear();
              router.pop();
              await _settle(tester);
              await tester.pump(const Duration(milliseconds: 60));

              expect(
                utf8.decode(shellWrites.expand((chunk) => chunk).toList()),
                contains('\x1b[I'),
              );
            }
          },
          variant: TargetPlatformVariant.only(
            restoreKeyboard ? TargetPlatform.iOS : TargetPlatform.android,
          ),
        );
      }

      testWidgets('terminal double tap selects text without sending Tab', (
        tester,
      ) async {
        await pumpScreen(tester);

        session.terminal!.write('alpha beta');
        await _settle(tester);

        expect(find.byType(SelectionArea), findsOneWidget);
        shellWrites.clear();

        final terminalViewState = tester.state<MonkeyTerminalViewState>(
          find.byType(MonkeyTerminalView),
        );
        final renderTerminal = terminalViewState.renderTerminal;
        final target = renderTerminal.localToGlobal(
          renderTerminal.getOffset(const CellOffset(2, 0)) +
              renderTerminal.cellSize.center(Offset.zero),
        );

        await tester.tapAt(target);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tapAt(target);
        await _settle(tester);

        final writtenShellText = utf8.decode(
          shellWrites.expand((chunk) => chunk).toList(growable: false),
        );
        expect(writtenShellText, isNot(contains('\t')));
        final selection = terminalViewState.renderTerminal.getSelectedContent();
        expect(selection?.plainText, 'alpha');
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'system selection preserves an already visible mobile keyboard',
        (tester) async {
          await pumpScreen(tester);

          session.terminal!.write('alpha');
          await _settle(tester);

          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();

          expect(tester.testTextInput.isVisible, isTrue);

          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final renderTerminal = terminalViewState.renderTerminal;
          final target = renderTerminal.localToGlobal(
            renderTerminal.getOffset(const CellOffset(2, 0)) +
                renderTerminal.cellSize.center(Offset.zero),
          );

          await tester.longPressAt(target);
          await _settle(tester);

          expect(tester.testTextInput.isVisible, isTrue);
          final selection = terminalViewState.renderTerminal
              .getSelectedContent();
          expect(selection?.plainText, 'alpha');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'terminal tap sends mouse input while system selection is enabled',
        (tester) async {
          await pumpScreen(tester);

          session.terminal!
            ..setMouseMode(MouseMode.upDownScroll)
            ..setMouseReportMode(MouseReportMode.sgr)
            ..write('alpha beta');
          await _settle(tester);

          shellWrites.clear();
          await tester.tap(find.byType(MonkeyTerminalView));
          await tester.pump();

          final writtenShellText = utf8.decode(
            shellWrites.expand((chunk) => chunk).toList(growable: false),
          );
          expect(writtenShellText, contains('\x1B[<0;'));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'terminal URL taps open links while system selection is enabled',
        (tester) async {
          const url = 'https://example.com/docs';
          const urlLauncherChannel = MethodChannel(
            'plugins.flutter.io/url_launcher',
          );
          final launchedUrls = <String>[];
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            (call) async {
              if (call.method == 'launch') {
                final arguments = call.arguments! as Map<Object?, Object?>;
                launchedUrls.add(arguments['url']! as String);
                return true;
              }
              return false;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(urlLauncherChannel, null),
          );

          await pumpScreen(tester);

          session.terminal!.write('visit $url');
          await _settle(tester);

          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final renderTerminal = terminalViewState.renderTerminal;
          final lineText = trimTerminalLinePadding(
            session.terminal!.buffer.lines[0].getText(
              0,
              session.terminal!.buffer.viewWidth,
            ),
          );
          final startColumn = lineText.indexOf(url);
          expect(startColumn, isNonNegative);
          final cellOffset = CellOffset(startColumn + (url.length ~/ 2), 0);

          final tapPosition = renderTerminal.localToGlobal(
            renderTerminal.getOffset(cellOffset) +
                renderTerminal.cellSize.center(Offset.zero),
          );
          final cancelledTap = await tester.startGesture(tapPosition);
          await cancelledTap.cancel();
          await _settle(tester);
          expect(launchedUrls, isEmpty);

          await tester.tapAt(tapPosition);
          await _settle(tester);

          expect(launchedUrls, [url]);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('a touch that ends after the terminal closes is ignored', (
        tester,
      ) async {
        await pumpScreen(tester);
        final touch = await tester.startGesture(
          tester.getCenter(find.byType(MonkeyTerminalView)),
        );
        await tester.pump();

        // The gesture binding still routes this pointer to the old listener.
        await tester.pumpWidget(const SizedBox());
        await touch.cancel();
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets('toolbar navigation keys clear the screen IME buffer', (
        tester,
      ) async {
        await pumpScreen(tester);

        expect(find.byType(TerminalTextInputHandler), findsOneWidget);
        tester.testTextInput.updateEditingValue(
          _editingValue('hello', selectionOffset: 5),
        );
        await tester.pump();

        await tester.tap(findTooltip('Left'));
        await tester.pump();

        final client = tester.state(
          find.byType(TerminalTextInputHandler),
        ) as TextInputClient;
        expect(
          client.currentTextEditingValue,
          const TextEditingValue(
            text: _deleteDetectionMarker,
            selection: TextSelection.collapsed(offset: 2),
          ),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'a tap forwarded as a mouse click clears the screen IME buffer',
        (tester) async {
          await pumpScreen(tester);
          // Fullscreen TUIs such as Claude Code enable SGR mouse tracking and
          // move their own cursor to a clicked cell.
          session.terminal!.write('\x1b[?1000h\x1b[?1006h');
          await _settle(tester);

          tester.testTextInput.updateEditingValue(
            _editingValue('hello', selectionOffset: 5),
          );
          await tester.pump();

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          shellWrites.clear();
          await tester.tapAt(
            render.localToGlobal(
              render.getOffset(const CellOffset(2, 0)) +
                  render.cellSize.center(Offset.zero),
            ),
          );
          await _settle(tester);

          expect(
            shellWrites.map(String.fromCharCodes).join(),
            contains('\x1b[<'),
          );
          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            const TextEditingValue(
              text: _deleteDetectionMarker,
              selection: TextSelection.collapsed(offset: 2),
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a tap on a shell prompt input moves its cursor and shows the keyboard',
        (tester) async {
          await pumpScreen(tester);
          // The shell asked for clicks to move its cursor with arrow keys.
          session.terminal!.write(
            'out\r\n\x1b]133;A;cl=line\x07\$ \x1b]133;B\x07echo hi',
          );
          await _settle(tester);
          expect(tester.testTextInput.isVisible, isFalse);

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          Offset cell(int x, int y) => render.localToGlobal(
            render.getOffset(CellOffset(x, y)) +
                render.cellSize.center(Offset.zero),
          );
          String written() => shellWrites.map(String.fromCharCodes).join();
          // Test taps carry no timestamps, so later ones are spaced out to stay
          // single taps.
          Future<void> tapAt(Offset position, Duration at) async {
            final gesture = await tester.createGesture();
            await gesture.down(position, timeStamp: at);
            await gesture.up(timeStamp: at);
            await tester.pump(const Duration(milliseconds: 400));
          }

          shellWrites.clear();
          await tapAt(cell(2, 1), Duration.zero);
          expect(written(), '\x1b[D' * 7);
          expect(tester.testTextInput.isVisible, isTrue);

          // Output above the prompt is not its input.
          shellWrites.clear();
          await tapAt(cell(1, 0), const Duration(seconds: 1));
          expect(written(), isEmpty);

          tester.testTextInput.updateEditingValue(
            _editingValue('hello', selectionOffset: 5),
          );
          await tester.pump();
          shellWrites.clear();
          await tapAt(cell(4, 1), const Duration(seconds: 2));
          expect(written(), '\x1b[D' * 5);
          // The shell moves its cursor, so the IME's text before it is stale.
          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            const TextEditingValue(
              text: _deleteDetectionMarker,
              selection: TextSelection.collapsed(offset: 2),
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a touch tap on a desktop terminal reaches the program once',
        (tester) async {
          await pumpScreen(tester);
          session.terminal!.write(
            'out\r\n\x1b]133;A;cl=line\x07\$ \x1b]133;B\x07echo hi',
          );
          await _settle(tester);

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          Offset cell(int x, int y) => render.localToGlobal(
            render.getOffset(CellOffset(x, y)) +
                render.cellSize.center(Offset.zero),
          );
          String written() => shellWrites.map(String.fromCharCodes).join();

          shellWrites.clear();
          await tester.tapAt(cell(2, 1));
          await tester.pump(const Duration(milliseconds: 400));
          expect(written(), '\x1b[D' * 7);

          // With mouse tracking on, the tap is one click.
          session.terminal!.write('\x1b[?1000h\x1b[?1006h');
          await _settle(tester);
          shellWrites.clear();
          await tester.tapAt(cell(4, 1));
          await tester.pump(const Duration(milliseconds: 400));
          expect(written(), '\x1b[<0;5;2M\x1b[<0;5;2m');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'a mouse click on a shell prompt input keeps the IME in step',
        (tester) async {
          await pumpScreen(tester);
          session.terminal!.write(
            '\x1b]133;A;cl=line\x07\$ \x1b]133;B\x07echo hi',
          );
          await _settle(tester);

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          final target = render.localToGlobal(
            render.getOffset(const CellOffset(4, 0)) +
                render.cellSize.center(Offset.zero),
          );
          await tester.tapAt(target);
          await tester.pump(const Duration(milliseconds: 400));
          tester.testTextInput.updateEditingValue(
            _editingValue('hello', selectionOffset: 5),
          );
          await tester.pump();

          // A trackpad or mouse on a tablet with the soft keyboard up.
          shellWrites.clear();
          await tester.tapAt(target, kind: PointerDeviceKind.mouse);
          await tester.pump(const Duration(milliseconds: 400));
          expect(shellWrites.map(String.fromCharCodes).join(), '\x1b[D' * 5);
          final client = tester.state(
            find.byType(TerminalTextInputHandler),
          ) as TextInputClient;
          expect(
            client.currentTextEditingValue,
            const TextEditingValue(
              text: _deleteDetectionMarker,
              selection: TextSelection.collapsed(offset: 2),
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'a tap that dismisses a selection leaves the prompt cursor alone',
        (tester) async {
          await pumpScreen(tester);
          session.terminal!.write(
            '\x1b]133;A;click_events=1\x07\$ \x1b]133;B\x07alpha beta',
          );
          await _settle(tester);

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          Offset cell(int x) => render.localToGlobal(
            render.getOffset(CellOffset(x, 0)) +
                render.cellSize.center(Offset.zero),
          );
          await tester.longPressAt(cell(3));
          await _settle(tester);
          expect(render.getSelectedContent()?.plainText, isNotEmpty);

          shellWrites.clear();
          await tester.tapAt(cell(8));
          await tester.pump(const Duration(milliseconds: 400));
          expect(shellWrites.map(String.fromCharCodes).join(), isEmpty);

          // The next tap reports the click, as fish asks with click_events=1.
          await tester.tapAt(cell(8));
          await tester.pump(const Duration(milliseconds: 400));
          expect(shellWrites.map(String.fromCharCodes).join(), '\x1b[<0;9;1M');

          // So does a mouse click, unless it dismisses a selection made with
          // the mouse.
          final drag = await tester.startGesture(
            cell(0),
            kind: PointerDeviceKind.mouse,
          );
          await drag.moveTo(cell(6));
          await drag.up();
          await tester.pump(const Duration(milliseconds: 400));
          expect(render.getSelectedContent()?.plainText, isNotEmpty);
          shellWrites.clear();
          await tester.tapAt(cell(3), kind: PointerDeviceKind.mouse);
          await tester.pump(const Duration(milliseconds: 400));
          expect(shellWrites.map(String.fromCharCodes).join(), isEmpty);

          await tester.tapAt(cell(3), kind: PointerDeviceKind.mouse);
          await tester.pump(const Duration(milliseconds: 400));
          expect(shellWrites.map(String.fromCharCodes).join(), '\x1b[<0;4;1M');
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('toolbar Ctrl state flows into the screen IME handler', (
        tester,
      ) async {
        await pumpScreen(tester);

        var handler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(handler.hasActiveToolbarModifier?.call(), isFalse);

        await tester.tap(findTooltip('Ctrl'));
        await tester.pump();

        handler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(handler.hasActiveToolbarModifier?.call(), isTrue);

        tester.testTextInput.updateEditingValue(
          _editingValue('b', selectionOffset: 1),
        );
        await tester.pump();
        final client = tester.state(
          find.byType(TerminalTextInputHandler),
        ) as TextInputClient;
        expect(
          client.currentTextEditingValue,
          const TextEditingValue(
            text: _deleteDetectionMarker,
            selection: TextSelection.collapsed(offset: 2),
          ),
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final (label, promptOutput) in [
        ('plain', '> '),
        ('ANSI-styled', '\u001b[38;5;39m>\u001b[0m '),
      ]) {
        testWidgets(
          '$label prompt-like shell output reconnects the IME input client after keyboard input',
          (tester) async {
            await pumpScreen(tester);

            tester.testTextInput.updateEditingValue(
              _editingValue('ls', selectionOffset: 2),
            );
            await tester.pump();

            await tester.testTextInput.receiveAction(TextInputAction.newline);
            await tester.pump();

            tester.testTextInput.log.clear();
            shellStdoutController.add(
              Uint8List.fromList(utf8.encode(promptOutput)),
            );
            await tester.pump(const Duration(milliseconds: 100));

            expect(
              tester.testTextInput.log.where(
                (call) => call.method == 'TextInput.setEditingState',
              ),
              hasLength(greaterThanOrEqualTo(1)),
            );
            await tester.pump(const Duration(milliseconds: 200));
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }

      testWidgets('running shell commands bypass keyboard paste review', (
        tester,
      ) async {
        await pumpScreen(tester);

        session.terminal!.write('\u001b]133;C\u0007');
        await tester.pump();

        expect(session.shellStatus, TerminalShellStatus.runningCommand);

        shellWrites.clear();
        const suspiciousText = 'echo ready; rm -rf /';
        tester.testTextInput.updateEditingValue(
          _editingValue(suspiciousText, selectionOffset: suspiciousText.length),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('Review keyboard paste'), findsNothing);
        expect(shellWrites.map(utf8.decode).join(), suspiciousText);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets(
        'running commands take long dictation without a keyboard paste review',
        (tester) async {
          await pumpScreen(tester);

          session.terminal!.write('\u001b]133;C\u0007');
          await tester.pump();

          expect(session.shellStatus, TerminalShellStatus.runningCommand);

          shellWrites.clear();
          final insertedText = List.filled(40, 'dictated words').join(' ');
          tester.testTextInput.updateEditingValue(
            _editingValue(insertedText, selectionOffset: insertedText.length),
          );
          await tester.pump();
          await tester.pump();

          expect(find.text('Review keyboard paste'), findsNothing);
          expect(shellWrites.map(utf8.decode).join(), insertedText);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final runningCommand in [false, true]) {
        testWidgets('splits dictation into pastes only while a command runs, '
            'running: $runningCommand', (tester) async {
          await pumpScreen(tester);

          session.terminal!.write(
            '\u001b[?2004h${runningCommand ? '\u001b]133;C\u0007' : ''}',
          );
          await tester.pump();

          shellWrites.clear();
          final dictated =
              '${List.filled(30, 'dictated words').join(' ')}\n\nmore';
          final end = _deleteDetectionMarker.length + dictated.length;
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '$_deleteDetectionMarker$dictated',
              selection: TextSelection.collapsed(offset: end),
              composing: TextRange(
                start: _deleteDetectionMarker.length,
                end: end,
              ),
            ),
          );
          await tester.pump();
          tester.testTextInput.updateEditingValue(
            _editingValue(dictated, selectionOffset: dictated.length),
          );
          await tester.pump();
          await tester.pump();

          final written = shellWrites.map(utf8.decode).join();
          expect(find.text('Review keyboard paste'), findsNothing);
          expect(
            written.replaceAll('\u001b[200~', '').replaceAll('\u001b[201~', ''),
            dictated.replaceAll('\n', '\r'),
          );
          expect(
            '\u001b[200~'.allMatches(written).length,
            runningCommand ? greaterThan(1) : 1,
          );
        }, variant: TargetPlatformVariant.only(TargetPlatform.android));
      }

      testWidgets(
        'non-prompt shell output does not reconnect the IME input client',
        (tester) async {
          await pumpScreen(tester);

          tester.testTextInput.log.clear();
          shellStdoutController.add(
            Uint8List.fromList(utf8.encode('running task...\ncompleted 1/3')),
          );
          await tester.pump(const Duration(milliseconds: 200));

          expect(
            tester.testTextInput.log.where(
              (call) => call.method == 'TextInput.setClient',
            ),
            isEmpty,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'shell stdout errors are handled without breaking the screen',
        (tester) async {
          await pumpScreen(tester);

          shellStdoutController.addError(StateError('stdout failed'));
          await tester.pump(const Duration(milliseconds: 50));

          expect(find.byType(TerminalTextInputHandler), findsOneWidget);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'system selectable selects terminal words and ignores later output',
        (tester) async {
          await pumpScreen(tester);

          session.terminal!.write('alpha');
          await _settle(tester);

          Offset cellCenter(CellOffset offset) {
            final terminalViewState = tester.state<MonkeyTerminalViewState>(
              find.byType(MonkeyTerminalView),
            );
            final renderTerminal = terminalViewState.renderTerminal;
            return renderTerminal.localToGlobal(
              renderTerminal.getOffset(offset) +
                  renderTerminal.cellSize.center(Offset.zero),
            );
          }

          await tester.longPressAt(cellCenter(const CellOffset(2, 0)));
          await _settle(tester);

          expect(find.byType(TextField), findsNothing);
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(terminalView.controller, isNotNull);
          var terminalSelection = terminalView.controller!.selection;
          expect(terminalSelection, isNotNull);
          expect(
            trimTerminalSelectionText(
              session.terminal!.buffer.getText(terminalSelection),
            ),
            'alpha',
          );
          final renderTerminal = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          expect(
            trimTerminalSelectionText(
              renderTerminal.getSelectedContent()!.plainText,
            ),
            'alpha',
          );

          session.terminal!.write('\r\ncharlie');
          await _settle(tester);
          terminalSelection = terminalView.controller!.selection;
          expect(terminalSelection, isNotNull);
          expect(
            session.terminal!.buffer.getText(terminalSelection),
            isNot(contains('charlie')),
          );

          var streamIndex = 0;
          final streamTimer = Timer.periodic(const Duration(milliseconds: 16), (
            _,
          ) {
            session.terminal!.write('\r\nstream $streamIndex');
            streamIndex += 1;
          });
          addTearDown(streamTimer.cancel);

          renderTerminal.dispatchSelectionEvent(
            SelectWordSelectionEvent(
              globalPosition: cellCenter(const CellOffset(2, 1)),
            ),
          );
          await _settle(tester);

          streamTimer.cancel();

          terminalSelection = terminalView.controller!.selection;
          expect(terminalSelection, isNotNull);
          expect(
            trimTerminalSelectionText(
              session.terminal!.buffer.getText(terminalSelection),
            ),
            'charlie',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'system selectable anchors drags that start in terminal whitespace',
        (tester) async {
          await pumpScreen(tester);

          const lineText = 'alpha bravo';
          session.terminal!.write(lineText);
          await _settle(tester);

          Offset cellCenter(CellOffset offset) {
            final terminalViewState = tester.state<MonkeyTerminalViewState>(
              find.byType(MonkeyTerminalView),
            );
            final renderTerminal = terminalViewState.renderTerminal;
            return renderTerminal.localToGlobal(
              renderTerminal.getOffset(offset) +
                  renderTerminal.cellSize.center(Offset.zero),
            );
          }

          final terminalViewState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final renderTerminal = terminalViewState.renderTerminal;
          const whitespaceCell = CellOffset(lineText.length + 4, 0);
          expect(
            session.terminal!.buffer.getWordBoundary(whitespaceCell),
            isNull,
          );

          renderTerminal
            ..dispatchSelectionEvent(
              SelectWordSelectionEvent(
                globalPosition: cellCenter(whitespaceCell),
              ),
            )
            ..dispatchSelectionEvent(
              SelectionEdgeUpdateEvent.forEnd(
                globalPosition: cellCenter(const CellOffset(0, 0)),
                granularity: TextGranularity.word,
              ),
            );
          await _settle(tester);

          expect(renderTerminal.getSelectedContent()?.plainText, lineText);
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(terminalView.controller, isNotNull);
          expect(
            trimTerminalSelectionText(
              session.terminal!.buffer.getText(
                terminalView.controller!.selection,
              ),
            ),
            lineText,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'overlay scroll stays fixed while a native selection is active',
        (tester) async {
          await pumpScreen(tester);

          final initialLines = List<String>.generate(
            40,
            (index) => index == 39 ? 'alpha' : 'line $index',
          ).join('\r\n');
          session.terminal!.write(initialLines);
          await _settle(tester);

          ({CellOffset cellOffset, Offset center})? tokenHit(String token) {
            final terminalViewState = tester.state<MonkeyTerminalViewState>(
              find.byType(MonkeyTerminalView),
            );
            final renderTerminal = terminalViewState.renderTerminal;
            final firstVisibleRow =
                (session.terminal!.buffer.lines.length -
                        session.terminal!.viewHeight)
                    .clamp(0, session.terminal!.buffer.lines.length - 1);

            for (
              var row = firstVisibleRow;
              row < session.terminal!.buffer.lines.length;
              row += 1
            ) {
              final lineText = trimTerminalLinePadding(
                session.terminal!.buffer.lines[row].getText(
                  0,
                  session.terminal!.buffer.viewWidth,
                ),
              );
              final startColumn = lineText.indexOf(token);
              if (startColumn == -1) {
                continue;
              }

              final tapColumn = startColumn + (token.length ~/ 2);
              final cellOffset = CellOffset(tapColumn, row);
              return (
                cellOffset: cellOffset,
                center: renderTerminal.localToGlobal(
                  renderTerminal.getOffset(cellOffset) +
                      renderTerminal.cellSize.center(Offset.zero),
                ),
              );
            }

            return null;
          }

          final alphaHit = tokenHit('alpha');
          expect(alphaHit, isNotNull);

          final renderTerminal = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          renderTerminal.selectWord(
            renderTerminal.getOffset(alphaHit!.cellOffset) +
                renderTerminal.cellSize.center(Offset.zero),
          );
          await _settle(tester);

          expect(find.byType(TextField), findsNothing);
          expect(find.byType(SelectionArea), findsOneWidget);
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(terminalView.controller, isNotNull);
          var terminalSelection = terminalView.controller!.selection;
          expect(terminalSelection, isNotNull);
          final selectedText = trimTerminalSelectionText(
            session.terminal!.buffer.getText(terminalSelection),
          );
          expect(selectedText, 'alpha');

          session.terminal!.write('\r\ncharlie');
          await _settle(tester);

          terminalSelection = terminalView.controller!.selection;
          expect(terminalSelection, isNotNull);
          expect(
            session.terminal!.buffer.getText(terminalSelection),
            isNot(contains('charlie')),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'touch press pauses live output auto-scroll before long press resolves',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(430, 932));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          session.terminal!
            ..setMouseMode(MouseMode.upDownScroll)
            ..setMouseReportMode(MouseReportMode.sgr);
          await pumpScreen(tester);

          session.terminal!.write(
            List<String>.generate(
              60,
              (index) => index == 59 ? 'alpha bravo' : 'line $index',
            ).join('\r\n'),
          );
          await _settle(tester);

          final scrollableFinder = find.descendant(
            of: find.byType(MonkeyTerminalView),
            matching: find.byType(Scrollable),
          );
          expect(scrollableFinder, findsOneWidget);
          final scrollableState = tester.state<ScrollableState>(
            scrollableFinder,
          );
          final initialOffset = scrollableState.position.pixels;
          expect(initialOffset, scrollableState.position.maxScrollExtent);

          final gesture = await tester.startGesture(
            tester.getCenter(find.byType(MonkeyTerminalView)),
          );
          await tester.pump();
          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .liveOutputAutoScroll,
            isFalse,
          );
          session.terminal!.write(
            '\r\n${List<String>.generate(20, (index) => 'stream $index').join('\r\n')}',
          );
          await tester.pump();

          expect(scrollableState.position.pixels, initialOffset);

          await gesture.up();
          await _settle(tester);
          expect(
            scrollableState.position.pixels,
            scrollableState.position.maxScrollExtent,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'link long press keeps the touched word selected while output streams during the hold',
        (tester) async {
          await pumpScreen(tester);

          session.terminal!.write('visit https://alpha.test');
          await _settle(tester);

          ({CellOffset cellOffset, Offset center})? tokenHit(String token) {
            final terminalViewState = tester.state<MonkeyTerminalViewState>(
              find.byType(MonkeyTerminalView),
            );
            final renderTerminal = terminalViewState.renderTerminal;
            final firstVisibleRow =
                (session.terminal!.buffer.lines.length -
                        session.terminal!.viewHeight)
                    .clamp(0, session.terminal!.buffer.lines.length - 1);

            for (
              var row = firstVisibleRow;
              row < session.terminal!.buffer.lines.length;
              row += 1
            ) {
              final lineText = trimTerminalLinePadding(
                session.terminal!.buffer.lines[row].getText(
                  0,
                  session.terminal!.buffer.viewWidth,
                ),
              );
              final startColumn = lineText.indexOf(token);
              if (startColumn == -1) {
                continue;
              }

              final tapColumn = startColumn + (token.length ~/ 2);
              final cellOffset = CellOffset(tapColumn, row);
              return (
                cellOffset: cellOffset,
                center: renderTerminal.localToGlobal(
                  renderTerminal.getOffset(cellOffset) +
                      renderTerminal.cellSize.center(Offset.zero),
                ),
              );
            }

            return null;
          }

          final hit = tokenHit('alpha');
          expect(hit, isNotNull);
          final wordRange = session.terminal!.buffer.getWordBoundary(
            hit!.cellOffset,
          );
          expect(wordRange, isNotNull);
          final expectedWord = session
              .terminal!
              .buffer
              .lines[wordRange!.begin.y]
              .getText(wordRange.begin.x, wordRange.end.x);

          var streamIndex = 0;
          final streamTimer = Timer.periodic(const Duration(milliseconds: 16), (
            _,
          ) {
            session.terminal!.write('\r\nstream $streamIndex');
            streamIndex += 1;
          });
          addTearDown(streamTimer.cancel);

          final renderTerminal = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          renderTerminal.selectWord(
            renderTerminal.getOffset(hit.cellOffset) +
                renderTerminal.cellSize.center(Offset.zero),
          );
          await _settle(tester);

          streamTimer.cancel();

          expect(find.byType(TextField), findsNothing);
          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(terminalView.controller, isNotNull);
          expect(
            trimTerminalSelectionText(
              session.terminal!.buffer.getText(
                terminalView.controller!.selection,
              ),
            ),
            expectedWord,
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('prompt path underline stays inline while scrolling', (
        tester,
      ) async {
        await pumpScreen(tester);

        final output = <String>[
          for (var index = 0; index < 80; index++) 'line $index',
          'metadata rows no longer get folded into the path',
          '~/Code/flutty [⇢main]',
        ].join('\r\n');
        session.terminal!.write(output);
        await _settle(tester);

        final terminalView = tester.widget<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        expect(terminalView.inlineUnderlines, hasLength(1));
        final initialUnderline = terminalView.inlineUnderlines.single;
        final scrollController = terminalView.scrollController;
        final lineHeight = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal
            .lineHeight;
        expect(scrollController, isNotNull);
        expect(scrollController!.position.maxScrollExtent, greaterThan(0));
        scrollController.jumpTo(
          (scrollController.offset - (lineHeight / 2)).clamp(
            0.0,
            scrollController.position.maxScrollExtent,
          ),
        );
        await tester.pump();

        final scrolledTerminalView = tester.widget<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        expect(scrolledTerminalView.inlineUnderlines, [initialUnderline]);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      testWidgets(
        'verified relative paths gain an underline after verification completes',
        (tester) async {
          const relativePath = 'lib/presentation/screens/terminal_screen.dart';
          const workingDirectory = '/Users/tester/project';
          final sftp = _MockSftpClient();
          final statCompleter = Completer<SftpFileAttrs>();

          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat('$workingDirectory/$relativePath'))
              .thenAnswer((_) => statCompleter.future);

          await pumpScreen(tester);
          shellStdoutController.add(
            Uint8List.fromList(
              utf8.encode(
                '\u001b]7;file://remote.example.com$workingDirectory\u0007',
              ),
            ),
          );
          await _settle(tester);

          session.terminal!.write('git add $relativePath');
          await tester.pump();

          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .inlineUnderlines,
            isEmpty,
          );

          statCompleter.complete(
            SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
          );
          await _settle(tester);

          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .inlineUnderlines,
            hasLength(1),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'links the longest existing directory when the file is missing',
        (tester) async {
          const missingPath = 'lib/presentation/screens/missing_screen.dart';
          const existingDir = 'lib/presentation/screens';
          const workingDirectory = '/Users/tester/project';
          final sftp = _MockSftpClient();

          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat('$workingDirectory/$missingPath')).thenAnswer(
            (_) => Future<SftpFileAttrs>.error(
              SftpStatusError(SftpStatusCode.noSuchFile, 'no such file'),
            ),
          );
          when(() => sftp.stat('$workingDirectory/$existingDir')).thenAnswer(
            (_) async => SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
          );

          await pumpScreen(tester);
          shellStdoutController.add(
            Uint8List.fromList(
              utf8.encode(
                '\u001b]7;file://remote.example.com$workingDirectory\u0007',
              ),
            ),
          );
          await _settle(tester);

          session.terminal!.write('cat $missingPath');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          // The missing file is probed first, then its parent directory, which
          // exists and becomes the linkified substring.
          verify(() => sftp.stat('$workingDirectory/$missingPath')).called(1);
          verify(() => sftp.stat('$workingDirectory/$existingDir')).called(1);
          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .inlineUnderlines,
            hasLength(1),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'slash commands do not get underlined even when matching a root entry',
        (tester) async {
          final sftp = _MockSftpClient();
          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer(
            (_) async => SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
          );

          await pumpScreen(tester);
          session.terminal!.write('❯ /init\r\n❯ /doit\r\n❯ /skill:plan');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          expect(
            tester
                .widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView))
                .inlineUnderlines,
            isEmpty,
          );
          verifyNever(() => sftp.stat(any()));
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'resolves bordered file path and URL taps split right before a slash segment',
        (tester) async {
          final sftp = _MockSftpClient();
          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((_) async => SftpFileAttrs());

          await pumpScreen(tester);
          session.terminal!
            ..write('\x1b[2J')
            ..write('\x1b[1;1HRead /var \u2588')
            ..write('\x1b[2;1H\u2502 /log/app.log')
            ..write('\x1b[4;1HSee https://example.com \u2588')
            ..write('\x1b[5;1H\u2502 /login')
            ..write('\x1b[7;1H/Users \u2588')
            ..write('\x1b[8;1H\u2502 /me/app/main.dart')
            ..write('\x1b[10;1HRead /data \u2588')
            ..write('\x1b[11;1H\u2502 /MODEL12');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(
            view.resolveLinkTap!(const CellOffset(6, 0)),
            'monkeyssh-sftp-path:/var/log/app.log',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(4, 1)),
            'monkeyssh-sftp-path:/var/log/app.log',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(8, 3)),
            'https://example.com/login',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(4, 4)),
            'https://example.com/login',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(2, 6)),
            'monkeyssh-sftp-path:/Users/me/app/main.dart',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(4, 7)),
            'monkeyssh-sftp-path:/Users/me/app/main.dart',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(6, 9)),
            'monkeyssh-sftp-path:/data/MODEL12',
          );
          expect(
            view.resolveLinkTap!(const CellOffset(4, 10)),
            'monkeyssh-sftp-path:/data/MODEL12',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'resolves three-row gutter-wrapped paths and URLs when tapping any wrapped row',
        (tester) async {
          final sftp = _MockSftpClient();
          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((_) async => SftpFileAttrs());

          await pumpScreen(tester);
          session.terminal!
            ..write('\x1b[2J')
            ..write('\x1b[1;1HRead /Users/me/lib \u2588')
            ..write('\x1b[2;1H\u2502 /node_mo \u2588')
            ..write('\x1b[3;1H\u2502 dules/pkg/index.js')
            ..write('\x1b[5;1HSee https://example.com \u2588')
            ..write('\x1b[6;1H\u2502 /oauth \u2588')
            ..write('\x1b[7;1H\u2502 /callback \u2502');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          for (final cell in const [
            CellOffset(6, 0),
            CellOffset(4, 1),
            CellOffset(4, 2),
          ]) {
            expect(
              view.resolveLinkTap!(cell),
              'monkeyssh-sftp-path:/Users/me/lib/node_modules/pkg/index.js',
              reason: 'tapped $cell',
            );
          }
          for (final cell in const [
            CellOffset(8, 4),
            CellOffset(4, 5),
            CellOffset(4, 6),
          ]) {
            expect(
              view.resolveLinkTap!(cell),
              'https://example.com/oauth/callback',
              reason: 'tapped $cell',
            );
          }
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'resolves long 16-row gutter-wrapped URL taps on desktop from first and last rows',
        (tester) async {
          await pumpScreen(tester);
          final fragments = List<String>.generate(
            15,
            (index) => 'chunk${index.toString().padLeft(2, '0')}abcdef',
          );
          final expectedUrl =
              'https://example.com/oauth?state=seed00${fragments.join()}';

          session.terminal!
            ..write('\x1b[2J')
            ..write(
              '\x1b[1;1H\u2502 https://example.com/oauth?state=seed00 \u2502',
            );
          for (var i = 0; i < fragments.length; i++) {
            session.terminal!.write(
              '\x1b[${i + 2};1H\u2502 ${fragments[i]} \u2502',
            );
          }
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          for (final row in [0, 7, fragments.length]) {
            expect(
              view.resolveLinkTap!(CellOffset(4, row)),
              expectedUrl,
              reason: 'desktop tap on row $row',
            );
          }
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets(
        'invalidates cached path snapshots when a soft-wrapped continuation row is edited in place',
        (tester) async {
          final sftp = _MockSftpClient();
          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((_) async => SftpFileAttrs());

          await pumpScreen(tester);
          final terminal = session.terminal!;
          final width = terminal.buffer.viewWidth;
          // Row 0 ends with an anchored path; rows 1..2 form a soft-wrapped
          // line (row 2 has isWrapped == true) that starts blank after `│`.
          terminal
            ..write('\x1b[2J')
            ..write('\x1b[1;1HOpen /Users/me/lib')
            ..write('\x1b[2;1H\u2502${' ' * width}');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          expect(terminal.buffer.lines[1].isWrapped, isFalse);
          expect(terminal.buffer.lines[2].isWrapped, isTrue);

          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(
            view.resolveLinkTap!(const CellOffset(6, 0)),
            'monkeyssh-sftp-path:/Users/me/lib',
          );

          // Edit only row 2 (leaving row 1's revision and isWrapped untouched)
          // so rows 1..2 now continue row 0's path.
          final row1RevisionBefore = terminal.buffer.lines[1].revision;
          terminal.write('\x1b[3;1H/main.dart');
          await tester.pump(const Duration(milliseconds: 100));
          await _settle(tester);

          expect(terminal.buffer.lines[1].revision, row1RevisionBefore);
          expect(terminal.buffer.lines[2].isWrapped, isTrue);
          expect(
            view.resolveLinkTap!(const CellOffset(6, 0)),
            'monkeyssh-sftp-path:/Users/me/lib/main.dart',
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      for (final (link, remotePath) in <(String, String?)>[
        (
          '.github/workflows/deploy-pr-preview.yml#L223',
          '/srv/project/.github/workflows/deploy-pr-preview.yml',
        ),
        ('README.md#overview', '/srv/project/README.md'),
        ('README.md:12', '/srv/project/README.md'),
        ('main.dart:12:3', '/srv/project/main.dart'),
        ('.env:12', '/srv/project/.env'),
        ('123.dart:12', '/srv/project/123.dart'),
        ('file:///data/MSG.HL7', '/data/MSG.HL7'),
        ('lib/my%20file.dart:12:3', '/srv/project/lib/my file.dart'),
        ('file://build-host/var/log/app.log#L12', '/var/log/app.log'),
        (r'C:\project\main.dart#L12', 'C:/project/main.dart'),
        ('C:%5Cproject%5Cmain.dart#L12', 'C:/project/main.dart'),
        ('lib/report.txt!', '/srv/project/lib/report.txt!'),
        ('lib/a%3B', '/srv/project/lib/a;'),
        ('lib/main.dart%3A12', '/srv/project/lib/main.dart:12'),
        ('missing.dart', null),
        ('README.md#unknown-cwd', null),
        ('%5C%5Cother-host%5Cshare%5Cmain.dart', null),
      ]) {
        testWidgets(
          'OSC 8 file hyperlink $link ${remotePath == null ? 'reports failure' : 'opens on the connected host'}',
          (tester) async {
            const workingDirectory = '/srv/project';
            final hasWorkingDirectory = link != 'README.md#unknown-cwd';
            final sftp = _MockSftpClient();
            final openedPaths = <String>[];
            when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
            when(() => sftp.stat(any())).thenAnswer((invocation) async {
              if (invocation.positionalArguments.single == remotePath) {
                return SftpFileAttrs();
              }
              // ignore: only_throw_errors
              throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
            });

            final router = GoRouter(
              initialLocation:
                  '/terminal/${host.id}?connectionId=${session.connectionId}',
              routes: [
                GoRoute(
                  path: '/terminal/:hostId',
                  name: Routes.terminal,
                  builder: (context, state) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                  ),
                ),
                GoRoute(
                  path: '/sftp/:hostId',
                  name: Routes.sftp,
                  builder: (context, state) {
                    openedPaths.add(state.uri.queryParameters['path'] ?? '');
                    expect(
                      state.uri.queryParameters['connectionId'],
                      session.connectionId.toString(),
                    );
                    return const Scaffold(body: Text('SFTP opened'));
                  },
                ),
              ],
            );
            addTearDown(router.dispose);
            await tester.pumpWidget(
              buildScreen(child: MaterialApp.router(routerConfig: router)),
            );
            await _settle(tester);
            if (hasWorkingDirectory) {
              shellStdoutController.add(
                Uint8List.fromList(
                  utf8.encode('\x1b]7;file://build-host$workingDirectory\x07'),
                ),
              );
              await _settle(tester);
            }

            session.terminal!
              ..write('\x1b[?1003h\x1b[?1006h')
              ..write('\x1b[4;2H\x1b]8;;$link\x07source\x1b]8;;\x07\x1b[K');
            await _settle(tester);
            final view = tester.widget<MonkeyTerminalView>(
              find.byType(MonkeyTerminalView),
            );
            expect(view.resolveLinkTap!(const CellOffset(3, 3)), link);
            final render = tester
                .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
                .renderTerminal;
            shellWrites.clear();
            await tester.tapAt(
              render.localToGlobal(
                render.getOffset(const CellOffset(3, 3)) +
                    render.cellSize.center(Offset.zero),
              ),
            );
            await _settle(tester);

            if (remotePath == null) {
              expect(openedPaths, isEmpty);
              expect(find.text('SFTP opened'), findsNothing);
              final rejectedNetworkPath = link.startsWith('%5C%5C');
              expect(
                find.textContaining(
                  rejectedNetworkPath
                      ? 'unsupported link scheme'
                      : 'Could not open',
                ),
                findsOneWidget,
              );
              if (rejectedNetworkPath) {
                verifyNever(() => sftp.stat(any()));
              }
            } else {
              expect(openedPaths, [remotePath]);
              expect(find.text('SFTP opened'), findsOneWidget);
              verify(() => sftp.stat(remotePath)).called(1);
            }
            if (!link.startsWith('%5C%5C')) {
              expect(
                find.textContaining('unsupported link scheme'),
                findsNothing,
              );
            }
            expect(
              shellWrites.map(String.fromCharCodes).join(),
              isNot(contains('\x1b[<')),
            );
          },
          variant: const TargetPlatformVariant({
            TargetPlatform.android,
            TargetPlatform.iOS,
          }),
        );
      }

      testWidgets(
        'mobile path underline taps open SFTP while system selection is enabled',
        (tester) async {
          const remotePath = '/var/log/app.log';
          final sftp = _MockSftpClient();
          final openedPaths = <String>[];

          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(remotePath))
              .thenAnswer((_) async => SftpFileAttrs());

          final router = GoRouter(
            initialLocation:
                '/terminal/${host.id}?connectionId=${session.connectionId}',
            routes: [
              GoRoute(
                path: '/terminal/:hostId',
                name: Routes.terminal,
                builder: (context, state) => TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                ),
              ),
              GoRoute(
                path: '/sftp/:hostId',
                name: Routes.sftp,
                builder: (context, state) {
                  openedPaths.add(state.uri.queryParameters['path'] ?? '');
                  return const Scaffold(body: Text('SFTP opened'));
                },
              ),
            ],
          );
          addTearDown(router.dispose);

          await tester.pumpWidget(
            buildScreen(child: MaterialApp.router(routerConfig: router)),
          );
          await tester.pump();
          await tester.pump();

          session.terminal!.write('open $remotePath');
          await _settle(tester);

          final terminalView = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          expect(terminalView.inlineUnderlines, hasLength(1));
          expect(find.byType(SelectionArea), findsOneWidget);

          final terminalState = tester.state<MonkeyTerminalViewState>(
            find.byType(MonkeyTerminalView),
          );
          final underline = terminalView.inlineUnderlines.single;
          final tapPosition = terminalState.renderTerminal.localToGlobal(
            terminalState.renderTerminal.getOffset(
                  CellOffset(underline.startColumn, underline.row),
                ) +
                terminalState.renderTerminal.cellSize.center(Offset.zero),
          );

          final cancelledTap = await tester.startGesture(tapPosition);
          await cancelledTap.cancel();
          await _settle(tester);
          expect(openedPaths, isEmpty);

          await tester.tapAt(tapPosition);
          await _settle(tester);

          expect(openedPaths, [remotePath]);
          verify(() => sftp.stat(remotePath)).called(1);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets(
        'a desktop touch opens one target when a link sits above a path',
        (tester) async {
          const remotePath = '/var/log/app.log';
          const url = 'https://github.com/depollsoft/MonkeySSH/issues/1';
          final sftp = _MockSftpClient();
          final openedPaths = <String>[];
          final launchedUrls = <String>[];
          const urlLauncherChannel = MethodChannel(
            'plugins.flutter.io/url_launcher',
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            (call) async {
              if (call.method == 'launch') {
                launchedUrls.add((call.arguments! as Map)['url']! as String);
                return true;
              }
              return false;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(urlLauncherChannel, null),
          );

          when(() => sshClient.sftp()).thenAnswer((_) async => sftp);
          when(() => sftp.stat(remotePath))
              .thenAnswer((_) async => SftpFileAttrs());

          final router = GoRouter(
            initialLocation:
                '/terminal/${host.id}?connectionId=${session.connectionId}',
            routes: [
              GoRoute(
                path: '/terminal/:hostId',
                name: Routes.terminal,
                builder: (context, state) => TerminalScreen(
                  hostId: host.id,
                  connectionId: session.connectionId,
                ),
              ),
              GoRoute(
                path: '/sftp/:hostId',
                name: Routes.sftp,
                builder: (context, state) {
                  openedPaths.add(state.uri.queryParameters['path'] ?? '');
                  return const Scaffold(body: Text('SFTP opened'));
                },
              ),
            ],
          );
          addTearDown(router.dispose);

          await tester.pumpWidget(
            buildScreen(child: MaterialApp.router(routerConfig: router)),
          );
          await tester.pump();
          await tester.pump();

          // The pointer listener looks for links on the adjacent row; the tap
          // recognizer resolves only the touched cell, so the two disagree.
          session.terminal!
            ..write('\x1b[2J\x1b[4;1H\x1b]8;;$url\x07Issue #1\x1b]8;;\x07')
            ..write('\x1b[5;1H$remotePath');
          await _settle(tester);
          final view = tester.widget<MonkeyTerminalView>(
            find.byType(MonkeyTerminalView),
          );
          view.resolveLinkTap!(const CellOffset(2, 4));
          await _settle(tester);
          expect(
            view.resolveLinkTap!(const CellOffset(2, 4)),
            endsWith(remotePath),
          );

          final render = tester
              .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
              .renderTerminal;
          final gesture = await tester.startGesture(
            render.localToGlobal(
              render.getOffset(const CellOffset(2, 4)) +
                  render.cellSize.center(Offset.zero),
            ),
          );
          await tester.pump(const Duration(milliseconds: 150));
          await gesture.up();
          await _settle(tester);

          expect(launchedUrls, [url]);
          expect(openedPaths, isEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.windows),
      );

      testWidgets(
        'keyboard and extra-key controls remain visible in native mode',
        (tester) async {
          session.activeNativeAcpSessionKey = AcpSessionKey.of(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: 'native-bridge',
            acpSessionId: 'native-session',
          );
          addTearDown(() => session.activeNativeAcpSessionKey = null);

          await pumpScreen(tester);

          expect(findTooltip('Show system keyboard'), findsOneWidget);
          expect(findTooltip('Hide extra keys'), findsOneWidget);
          expect(find.byType(KeyboardToolbar), findsOneWidget);
          expect(
            find.descendant(
              of: findTooltip('Hide extra keys'),
              matching: find.byKey(const ValueKey('extra-keys-toggle-active')),
            ),
            findsOneWidget,
          );

          await tester.tap(findTooltip('Hide extra keys'));
          await tester.pump();
          expect(findTooltip('Show extra keys'), findsOneWidget);
          expect(findTooltip('Show system keyboard'), findsOneWidget);
          expect(find.byType(KeyboardToolbar), findsNothing);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        'native mode ignores a stale inset when the platform IME is closed',
        (tester) async {
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 500);
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: false);
          final key = AcpSessionKey.of(
            hostId: host.id,
            providerId: AcpBuiltinProviderIds.pi,
            bridgeId: 'native-bridge',
            acpSessionId: 'native-session',
          );
          final acpManager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key, providerLabel: 'Pi')],
          );
          addTearDown(acpManager.dispose);
          session.activeNativeAcpSessionKey = key;
          addTearDown(() {
            keyboard.debugSetVisible(visible: null);
            session.activeNativeAcpSessionKey = null;
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });

          await pumpScreen(tester, acpSessionManager: acpManager);

          // Android may keep reporting the old inset after predictive/system Back.
          // Native WindowInsets visibility must still collapse the layout.
          expect(findTooltip('Show system keyboard'), findsOneWidget);
          expect(findTooltip('Hide system keyboard'), findsNothing);
          expect(tester.getBottomLeft(find.byType(KeyboardToolbar)).dy, 844);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );

      testWidgets('extra keys toggle uses distinct copy', (tester) async {
        await pumpScreen(tester);

        expect(findTooltip('Hide extra keys'), findsOneWidget);
        expect(find.byType(KeyboardToolbar), findsOneWidget);
        expect(findTooltip('Show system keyboard'), findsOneWidget);
        expect(
          find.descendant(
            of: findTooltip('Hide extra keys'),
            matching: find.byKey(const ValueKey('extra-keys-toggle-active')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: findTooltip('Hide extra keys'),
            matching: find.text('Fn'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: findTooltip('Hide extra keys'),
            matching: find.byKey(const ValueKey('extra-keys-toggle-inactive')),
          ),
          findsNothing,
        );
        expect(find.byIcon(Icons.keyboard_alt_outlined), findsOneWidget);
        expect(find.byIcon(Icons.keyboard_outlined), findsNothing);

        await tester.tap(findTooltip('Hide extra keys'));
        await tester.pump();

        expect(findTooltip('Show extra keys'), findsOneWidget);
        expect(
          find.descendant(
            of: findTooltip('Show extra keys'),
            matching: find.byKey(const ValueKey('extra-keys-toggle-inactive')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: findTooltip('Show extra keys'),
            matching: find.text('Fn'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: findTooltip('Show extra keys'),
            matching: find.byKey(const ValueKey('extra-keys-toggle-active')),
          ),
          findsNothing,
        );
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      for (final keychainLocked in [false, true]) {
        testWidgets(
          'native Cursor Agent launch failure selects '
          '${keychainLocked ? 'keychain unlock' : 'sign-in'} recovery action',
          (tester) async {
            String? copiedText;
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              SystemChannels.platform,
              (call) async {
                if (call.method == 'Clipboard.setData') {
                  copiedText =
                      (call.arguments as Map<Object?, Object?>)['text']
                          as String?;
                }
                return null;
              },
            );
            addTearDown(
              () => tester.binding.defaultBinaryMessenger
                  .setMockMethodCallHandler(SystemChannels.platform, null),
            );

            final tmuxService = _MockTmuxService();
            final monkeyMuxService = _MockMonkeyMuxService();
            final acpManager = FakeAcpSessionManager()
              ..startNewSessionResult = AcpSessionLaunchFailed(
                null,
                keychainLocked
                    ? const AcpSessionError(
                        kind: AcpSessionErrorKind.keychainLocked,
                        message: 'Unlock the Mac login keychain.',
                      )
                    : const AcpSessionError(
                        kind: AcpSessionErrorKind.authenticationRequired,
                        message: 'Sign in to Cursor Agent.',
                      ),
              );
            addTearDown(acpManager.dispose);

            host = _buildHost(
              id: host.id,
              tmuxSessionName: 'work',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            );
            const windows = [
              TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
            ];
            when(() => tmuxService.prefetchInstalledAgentTools(session))
                .thenAnswer((_) async {});
            when(() => tmuxService.detectInstalledAgentTools(session))
                .thenAnswer((_) async => {AgentLaunchTool.cursorAgent});
            when(
              () =>
                  monkeyMuxService.hasForegroundClientOrThrow(session, 'work'),
            ).thenAnswer((_) async => true);
            when(() => monkeyMuxService.listWindows(session, 'work'))
                .thenAnswer((_) async => windows);
            when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
                .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
            when(
              () => monkeyMuxService.runClientCommand(
                session,
                'work',
                any(),
                priority: any(named: 'priority'),
              ),
            ).thenAnswer(
              (_) async => const TerminalClientCommandResult(
                output: 'cursor-agent\u001f/usr/local/bin/cursor-agent\n',
                exitCode: 0,
              ),
            );
            when(
              () => monkeyMuxService.createWindow(
                session,
                'work',
                command: any(named: 'command'),
                name: any(named: 'name'),
                workingDirectory: any(named: 'workingDirectory'),
                extraFlags: any(named: 'extraFlags'),
              ),
            ).thenAnswer((_) async => 1);

            final goRouter = GoRouter(
              initialLocation: '/terminal',
              routes: [
                GoRoute(
                  path: '/terminal',
                  builder: (context, state) => TerminalScreen(
                    hostId: host.id,
                    connectionId: session.connectionId,
                    initialTmuxSessionName: 'work',
                  ),
                ),
              ],
            );
            addTearDown(goRouter.dispose);

            await pumpScreen(
              tester,
              tmuxService: tmuxService,
              monkeyMuxService: monkeyMuxService,
              acpSessionManager: acpManager,
              goRouter: goRouter,
            );
            await tester.pump(const Duration(milliseconds: 500));
            await tester.pump();

            await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
            await tester.tap(find.text('New window'));
            await _settle(tester);
            await tester.tap(
              find.byKey(
                const ValueKey('agent-window-mode-options-cursorAgent'),
              ),
            );
            await _settle(tester);
            await tester.tap(find.text('Native chat'));
            await _settle(tester);

            if (keychainLocked) {
              expect(find.text('Unlock keychain'), findsOneWidget);
              expect(find.text('Copy sign-in'), findsNothing);
              await tester.tap(find.text('Unlock keychain'));
              await _settle(tester);
              verify(
                () => monkeyMuxService.createWindow(
                  session,
                  'work',
                  command: 'monkeymux cursor-agent-auth',
                  name: 'Unlock keychain',
                  workingDirectory: any(named: 'workingDirectory'),
                  extraFlags: any(named: 'extraFlags'),
                ),
              ).called(1);
              expect(copiedText, isNull);
            } else {
              expect(find.text('Copy sign-in'), findsOneWidget);
              expect(find.text('Unlock keychain'), findsNothing);
              await tester.tap(find.text('Copy sign-in'));
              await _settle(tester);
              expect(copiedText, 'cursor-agent login');
              verifyNever(
                () => monkeyMuxService.createWindow(
                  session,
                  'work',
                  command: any(named: 'command'),
                  name: any(named: 'name'),
                  workingDirectory: any(named: 'workingDirectory'),
                  extraFlags: any(named: 'extraFlags'),
                ),
              );
            }
          },
        );
      }
    }
  });
}

class _RecordingAppReviewPromptService implements AppReviewPromptService {
  _RecordingAppReviewPromptService({this.qualifies = true});

  final bool qualifies;
  final checkedConnectedTimes = <Duration>[];
  int requestCount = 0;

  @override
  bool isQualifyingConnectedTime(Duration connectedTime) {
    checkedConnectedTimes.add(connectedTime);
    return qualifies;
  }

  @override
  Future<void> recordSuccessfulConnection() async {}

  @override
  Future<bool> maybeRequestReview() async {
    requestCount += 1;
    return true;
  }
}
