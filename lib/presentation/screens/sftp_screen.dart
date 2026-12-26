import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../app/theme.dart';
import '../../data/repositories/host_repository.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/android_saf_export_service.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/remote_archive_service.dart';
import '../../domain/services/remote_file_edit_session.dart';
import '../../domain/services/remote_file_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/sftp_video_stream.dart';
import '../../domain/services/ssh_error_policy.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../../domain/services/terminal_theme_service.dart';
import '../../domain/services/web_image_fetcher.dart';
import '../models/incoming_share.dart';
import '../widgets/bounded_image_decode.dart';
import '../widgets/brand_empty_state.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/brand_list_skeleton.dart';
import '../widgets/connection_preview_snippet.dart';
import '../widgets/delete_confirmation_dialog.dart';
import '../widgets/display_fold.dart';
import '../widgets/full_screen_video.dart';
import '../widgets/image_viewer_screen.dart';
import '../widgets/incoming_share.dart';
import '../widgets/markdown_document_view.dart';
import '../widgets/syntax_highlight_controller.dart';
import '../widgets/syntax_highlight_language.dart';
import '../widgets/syntax_highlight_theme.dart';
import '../widgets/system_vertical_bar.dart';
import 'remote_html_preview.dart';
import 'remote_markdown_targets.dart';
import 'remote_markdown_viewer_screen.dart';
import 'remote_text_editor_conflict.dart';
import 'remote_text_editor_screen.dart';
import 'sftp_batch_operations.dart';
import 'sftp_browser_logic.dart';
import 'sftp_browser_view.dart';
import 'sftp_create_sheets.dart';

export 'sftp_browser_logic.dart';

part 'sftp_document_workspace.dart';
part 'sftp_screen_batch_actions.dart';
part 'sftp_screen_markdown.dart';

const _requestedPathLookupTimeout = Duration(seconds: 5);
const _sftpFileRowExtentEstimate = 64.0;
const _sftpScrollAnimationDuration = Duration(milliseconds: 220);
const _videoPreviewCacheDirectoryName = 'monkeyssh-sftp-video-preview';
// Update the download dialog at most this often, so that a large video does not
// rebuild it on every block and starve the UI.
const _videoPreviewProgressInterval = Duration(milliseconds: 50);
// A seek also buffers for a moment, and that is no sign of a slow connection.
const _bufferingPatience = Duration(milliseconds: 1500);

enum _LocalFileExport { cancelled, saved, shared }

// Buffer small dart:io read chunks (typically 64 KiB) before crossing the
// platform channel so streamed Android saves make fewer method-channel calls
// while staying well below FilePickerAndroid.saveChunkSize (4 MiB).
const _saveStreamChunkBytes = 1024 * 1024;

Stream<Uint8List> _readLocalFileChunks(
  File file, {
  VoidCallback? onStarted,
}) async* {
  onStarted?.call();
  final buffer = BytesBuilder(copy: false);
  await for (final chunk in file.openRead()) {
    if (chunk.isEmpty) {
      continue;
    }
    buffer.add(chunk);
    if (buffer.length >= _saveStreamChunkBytes) {
      yield buffer.takeBytes();
    }
  }
  if (buffer.isNotEmpty) {
    yield buffer.takeBytes();
  }
}

Future<_LocalFileExport> _shareLocalFile(
  BuildContext context, {
  required File file,
  required String fileName,
  String? mimeType,
}) async {
  final box = context.findRenderObject() as RenderBox?;
  final result = await SharePlus.instance.share(
    ShareParams(
      files: [XFile(file.path, mimeType: mimeType, name: fileName)],
      sharePositionOrigin: box != null && box.hasSize
          ? box.localToGlobal(Offset.zero) & box.size
          : null,
    ),
  );
  return result.status == ShareResultStatus.dismissed
      ? _LocalFileExport.cancelled
      : _LocalFileExport.shared;
}

Future<_LocalFileExport> _exportLocalFile(
  BuildContext context, {
  required File file,
  required String fileName,
  String? mimeType,
  bool share = false,
  VoidCallback? onWriteStarted,
  bool Function()? isWanted,
}) async {
  final inferredMimeType = mimeType ?? inferRemoteFileMimeType(fileName);
  if (share) {
    return _shareLocalFile(
      context,
      file: file,
      fileName: fileName,
      mimeType: inferredMimeType,
    );
  }
  // Android supports streamed SAF saves (`ACTION_CREATE_DOCUMENT`), which work
  // for files of any size and save straight into the Files app instead of the
  // Android share sheet (which has no Save to Files target).
  if (FilePicker.supportsSaveFileFromStream) {
    final destination = await FilePicker.saveFileFromStream(
      dialogTitle: 'Save $fileName',
      fileName: fileName,
      mimeType: inferredMimeType ?? 'application/octet-stream',
      data: _readLocalFileChunks(file, onStarted: onWriteStarted),
    );
    return destination == null
        ? _LocalFileExport.cancelled
        : _LocalFileExport.saved;
  }
  final largeFile = await file.length() > maxSftpPreviewBytes;
  if (!context.mounted) {
    return _LocalFileExport.cancelled;
  }
  final mobile = switch (Theme.of(context).platform) {
    TargetPlatform.android || TargetPlatform.iOS => true,
    _ => false,
  };
  if (largeFile && mobile) {
    return _shareLocalFile(
      context,
      file: file,
      fileName: fileName,
      mimeType: inferredMimeType,
    );
  }
  final bytes = largeFile ? Uint8List(0) : await file.readAsBytes();
  // The page that asked may have closed while the file was read.
  if (isWanted != null && !isWanted()) return _LocalFileExport.cancelled;
  final destination = await FilePicker.saveFile(
    dialogTitle: 'Save $fileName',
    fileName: fileName,
    mimeType: inferredMimeType ?? 'application/octet-stream',
    bytes: bytes,
  );
  if (destination == null) {
    return _LocalFileExport.cancelled;
  }
  if (largeFile) {
    await file.copy(destination.toFilePath());
  }
  return _LocalFileExport.saved;
}

/// Identifies a remembered SFTP browser location.
typedef SftpBrowserLocationKey = ({int hostId, int? connectionId});

/// Last successfully opened SFTP directory, keyed by host and connection.
final StateProvider<Map<SftpBrowserLocationKey, String>>
sftpBrowserLastPathsProvider =
    StateProvider<Map<SftpBrowserLocationKey, String>>((ref) => const {});

String _sftpTelemetryFailureCategory(Object error) {
  if (error is TimeoutException) {
    return 'timeout';
  }
  if (error is SftpStatusError) {
    return 'remote_status';
  }
  if (error is FileSystemException) {
    return 'local_file';
  }
  if (error is SSHChannelOpenError || error is SSHSocketError) {
    return 'connection';
  }
  return 'unknown';
}

/// Builds an error-state video preview screen for widget tests.
@visibleForTesting
Widget buildRemoteVideoPreviewErrorForTesting({
  required String fileName,
  required String remotePath,
  required String localPath,
  required String errorMessage,
  int sizeBytes = 0,
  DateTime? modifiedAt,
  String? mimeType,
}) => _RemoteVideoViewerScreen(
  fileName: fileName,
  initialSource: _LocalVideoSource(File(localPath)),
  remotePath: remotePath,
  sizeBytes: sizeBytes,
  modifiedAt: modifiedAt,
  mimeType: mimeType,
  initialError: errorMessage,
);

/// Builds a video preview screen that plays through [controllerFactory], from
/// the file at [localPath] or from what [openSource] opens.
@visibleForTesting
Widget buildRemoteVideoPreviewForTesting({
  required String fileName,
  required String remotePath,
  required VideoPlayerController Function(Uri uri) controllerFactory,
  String? localPath,
  Future<RemoteVideoSource> Function(Object? failure)? openSource,
  Future<SftpClient> Function(Object? failure)? openSftp,
  VoidCallback? onDownload,
}) => _RemoteVideoViewerScreen(
  fileName: fileName,
  initialSource: localPath == null ? null : _LocalVideoSource(File(localPath)),
  openSource: openSource,
  openSftp: openSftp,
  onDownload: onDownload,
  remotePath: remotePath,
  sizeBytes: 0,
  controllerFactory: controllerFactory,
);

/// Pushes the SFTP browser in remote-file selection mode.
///
/// Returns null when the picker is cancelled. Otherwise the returned list
/// preserves the order in which the user selected files.
Future<List<RemoteFileSelection>?> showRemoteFilePicker({
  required BuildContext context,
  required int hostId,
  int? connectionId,
  String? startDirectory,
  RemoteFilePickerConstraints constraints = const RemoteFilePickerConstraints(),
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
  if (!context.mounted) {
    return null;
  }
  return Navigator.of(
    context,
    rootNavigator: true,
  ).push<List<RemoteFileSelection>>(
    MaterialPageRoute(
      requestFocus: false,
      builder: (context) {
        final mediaQuery = MediaQuery.of(context);
        return MediaQuery(
          data: mediaQuery.copyWith(viewInsets: EdgeInsets.zero),
          child: SftpScreen(
            hostId: hostId,
            connectionId: connectionId,
            initialPath: startDirectory,
            selectionConstraints: constraints,
            showCloseButton: true,
          ),
        );
      },
    ),
  );
}

/// SFTP file browser screen.
class SftpScreen extends ConsumerStatefulWidget {
  /// Creates a new [SftpScreen].
  const SftpScreen({
    required this.hostId,
    this.connectionId,
    this.initialPath,
    this.initialWorkingDirectory,
    this.connectionStartDirectory,
    this.tmuxPaneDirectory,
    this.selectionConstraints,
    this.openInEditor = false,
    this.createIfMissing = false,
    this.showCloseButton = false,
    this.shareId,
    super.key,
  });

  /// Initial upload handoff to validate before opening this browser.
  final String? shareId;

  /// The host ID to connect to.
  final int hostId;

  /// Optional existing connection ID to reuse.
  final int? connectionId;

  /// Optional remote path to open when the browser loads.
  final String? initialPath;

  /// Optional terminal working directory used to resolve relative paths.
  final String? initialWorkingDirectory;

  /// Optional directory where the terminal connection first opened.
  final String? connectionStartDirectory;

  /// Optional working directory reported by the active tmux pane.
  final String? tmuxPaneDirectory;

  /// Optional selection constraints for remote-file picker mode.
  ///
  /// When null, file taps keep their normal preview, video, and editor actions.
  final RemoteFilePickerConstraints? selectionConstraints;

  /// Whether [initialPath] should open straight in the remote text editor and
  /// return to the caller when the editor closes.
  final bool openInEditor;

  /// Whether [openInEditor] should open a brand-new file in the editor (and
  /// create missing parent directories on save) when [initialPath] does not
  /// exist yet.
  final bool createIfMissing;

  /// Whether to show an explicit close affordance in the app bar.
  final bool showCloseButton;

  @override
  ConsumerState<SftpScreen> createState() => _SftpScreenState();
}

class _SftpScreenState extends ConsumerState<SftpScreen> {
  SftpClient? _sftp;
  int? _connectionId;
  final ScrollController _breadcrumbScrollController = ScrollController();
  final ScrollController _fileListScrollController = ScrollController();
  String _currentPath = '/';
  int _directoryRequest = 0;
  final _folderRevision = ValueNotifier<int>(0);
  ({String path, Route<Object?> route})? _folderPreview;
  List<SftpName> _files = [];
  bool _isLoading = true;

  /// A refresh of the directory on screen is in flight; its rows stay up.
  bool _isRefreshingInPlace = false;
  bool _isConnectingSession = false;
  SshConnectionCancellationToken? _connectionAttempt;

  /// The attempt to connect again that a video preview waits for.
  SshConnectionCancellationToken? _videoConnectionAttempt;
  String? _error;
  final List<String> _pathHistory = ['/'];
  String? _hostLabel;
  String? _pendingInitialPath;
  String? _highlightedDirectoryPath;
  String? _highlightedFileName;
  String? _homeDirectoryPath;
  String? _fallbackDirectoryPath;
  String? _connectionStartDirectoryPath;
  String? _tmuxPaneDirectoryPath;
  List<RemoteFileSelection> _selectedFiles = const [];
  List<RemoteFileSelection>? _selectedFilePathsSource;
  Set<String> _selectedFilePathsCache = const {};
  Timer? _filterSaveDebounceTimer;
  SftpBrowserViewStore? _pendingFilterStore;
  SftpBrowserFilter? _pendingFilterToSave;
  bool _hasPendingFilterSave = false;
  SftpBrowserViewSettings _viewSettings = const SftpBrowserViewSettings();
  bool _viewSettingsChangedLocally = false;
  bool _filterChangedLocally = false;
  final TextEditingController _filterController = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: 'sftp-filter-field');
  final _filterToggleFocus = FocusNode(debugLabel: 'sftp-filter-toggle');
  bool _showFilterToolbar = false;
  bool get _filterToolbarVisible =>
      _showFilterToolbar || _filterQuery.trim().isNotEmpty;
  String _filterQuery = '';
  String? _filterDirectory;
  SftpBrowserFilter? _rememberedFilter;
  ({
    List<SftpName> files,
    SftpBrowserViewSettings settings,
    String filter,
    String? alwaysShow,
    List<SftpName> visible,
  })?
  _visibleFilesCache;
  bool _isBatchSelecting = false;
  List<RemoteFileSelection>? _movingFiles;
  SftpBatchProgress? _batchProgress;
  final _markdownImageCache = _MarkdownImageCache();
  int _openEditorCount = 0;
  // Rendered documents and Markdown editor previews open right now; the
  // image cache empties when the last one closes.
  int _markdownSessionCount = 0;

  bool get _isSelectionMode => widget.selectionConstraints != null;

  bool get _canAddToFolder =>
      _sftp != null &&
      !_selectionActive &&
      _movingFiles == null &&
      !_batchRunning;

  // In wide, short windows a floating action can cover the trailing file
  // controls. Give Add a toolbar slot there and during upload review, where
  // the bottom action already belongs to the staged file.
  bool get _useToolbarAdd =>
      _uploadForHost(context) != null ||
      MediaQuery.sizeOf(context).width -
              MediaQuery.paddingOf(context).horizontal >=
          600;

  void _addToFolder() {
    _clearHighlightedFile();
    unawaited(_showAddActionSheet());
  }

  void _update(VoidCallback change) => setState(change);

  @override
  void initState() {
    super.initState();
    _pendingInitialPath = _sanitizeRequestedPath(widget.initialPath);
    _connectionStartDirectoryPath = normalizeSftpAbsolutePath(
      widget.connectionStartDirectory,
    );
    _tmuxPaneDirectoryPath = normalizeSftpAbsolutePath(
      widget.tmuxPaneDirectory,
    );
    unawaited(_loadViewSettings());
    _connect(initial: true);
  }

  @override
  void didUpdateWidget(covariant SftpScreen oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.connectionStartDirectory != widget.connectionStartDirectory) {
      _connectionStartDirectoryPath = normalizeSftpAbsolutePath(
        widget.connectionStartDirectory,
      );
    }
    if (oldWidget.tmuxPaneDirectory != widget.tmuxPaneDirectory) {
      _tmuxPaneDirectoryPath = normalizeSftpAbsolutePath(
        widget.tmuxPaneDirectory,
      );
    }

    if (oldWidget.initialPath == widget.initialPath &&
        oldWidget.initialWorkingDirectory == widget.initialWorkingDirectory &&
        oldWidget.openInEditor == widget.openInEditor &&
        oldWidget.createIfMissing == widget.createIfMissing) {
      return;
    }

    final nextInitialPath = _sanitizeRequestedPath(widget.initialPath);
    _pendingInitialPath = nextInitialPath;
    if (_sftp != null && nextInitialPath != null) {
      final pathToOpen = nextInitialPath;
      _pendingInitialPath = null;
      unawaited(_openRequestedPath(pathToOpen));
    }
  }

  @override
  void dispose() {
    // Work started here stops with the browser rather than running on with
    // no progress, Cancel or results.
    _connectionAttempt?.cancel();
    _videoConnectionAttempt?.cancel();
    _shareReceipt?.dispose();
    _batchProgress?.cancel();
    _flushPendingFilterSave();
    _folderRevision.dispose();
    _breadcrumbScrollController.dispose();
    _fileListScrollController.dispose();
    _filterController.dispose();
    _filterFocus.dispose();
    _filterToggleFocus.dispose();
    _sftp = null;
    super.dispose();
  }

  /// Cancel the operation this browser started even if its share expired.
  void _cancelConnectionAttempt() => _connectionAttempt?.cancel();

  Future<void> _connect({bool initial = false}) async {
    final handoff = IncomingShareScope.forHost(
      context,
      widget.hostId,
      upload: true,
      shareId: initial ? widget.shareId : _claimedUploadId ?? widget.shareId,
    );
    final shareConnect = handoff?.connect;
    if (initial &&
        widget.shareId != null &&
        (shareConnect == null || handoff?.isCurrent?.call() != true)) {
      setState(() {
        _isLoading = false;
        _error = 'Share no longer available. Retry to open Files.';
      });
      return;
    }
    setState(() {
      _isLoading = true;
      _error = null;
    });

    SftpClient? pendingSftp;
    SshSession? session;
    try {
      final remoteFileService = ref.read(remoteFileServiceProvider);
      final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
      var connectionId =
          widget.connectionId ??
          sessionsNotifier.getPreferredConnectionForHost(widget.hostId);
      session = connectionId == null
          ? null
          : sessionsNotifier.getSession(connectionId);
      final monetizationState =
          ref.read(monetizationStateProvider).asData?.value ??
          ref.read(monetizationServiceProvider).currentState;
      final useHostThemeOverrides = monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      );

      // Connect if not already connected
      if (session == null) {
        setState(() => _isConnectingSession = true);
        final token = _connectionAttempt = SshConnectionCancellationToken(
          deferAutomaticForwarding: shareConnect != null,
        );
        final SshConnectionResult result;
        try {
          result = shareConnect != null
              ? await shareConnect(
                  cancellationToken: token,
                  forceNew: false,
                  useHostThemeOverrides: useHostThemeOverrides,
                )
              : await sessionsNotifier.connect(
                  widget.hostId,
                  cancellationToken: token,
                  useHostThemeOverrides: useHostThemeOverrides,
                );
        } finally {
          if (identical(_connectionAttempt, token)) _connectionAttempt = null;
          if (mounted) {
            setState(() => _isConnectingSession = false);
          }
        }
        if (!mounted) {
          return;
        }
        if (!result.success) {
          setState(() {
            _isLoading = false;
            _error =
                result.error ??
                (result.cancelled
                    ? 'Connection cancelled'
                    : 'Connection failed');
          });
          return;
        }
        connectionId = result.connectionId;
        if (connectionId != null) {
          session = sessionsNotifier.getSession(connectionId);
        }
      }

      if (session == null) {
        if (!mounted) {
          return;
        }
        setState(() {
          _isLoading = false;
          _error = 'Session not found';
        });
        return;
      }

      _connectionId = connectionId;
      await sessionsNotifier.syncBackgroundStatus();
      if (!mounted) {
        return;
      }
      final sftp = await _openSftpClient(session);
      if (!mounted) {
        return;
      }
      pendingSftp = sftp;
      final initialPath = await withSftpOperationTimeout(
        remoteFileService.resolveInitialDirectory(sftp),
      );
      if (!mounted) {
        return;
      }
      _sftp = sftp;
      pendingSftp = null;
      _hostLabel = session.config.hostLabel ?? session.config.hostname;
      _fallbackDirectoryPath = normalizeSftpAbsolutePath(initialPath) ?? '/';
      _homeDirectoryPath ??= _fallbackDirectoryPath;
      _connectionStartDirectoryPath ??= _fallbackDirectoryPath;
      final requestedPath = _pendingInitialPath;
      if (requestedPath != null) {
        _pendingInitialPath = null;
        await _openRequestedPath(requestedPath);
        return;
      }
      final request = ++_directoryRequest;
      if (await _loadDirectory(
        _fallbackDirectoryPath!,
        requestGeneration: request,
        nextHistory: [_fallbackDirectoryPath!],
        rethrowTimeout: true,
        showError: false,
      )) {
        return;
      }
      if (!mounted || request != _directoryRequest) {
        return;
      }
      await _openFallbackDirectory(preferredPath: _fallbackDirectoryPath);
    } on SSHError catch (e) {
      _handleConnectFailure(e, pendingSftp, session);
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      _handleConnectFailure(e, pendingSftp, session);
    }
  }

  Future<SftpClient> _openSftpClient(SshSession session) async {
    final sftpOpenFuture = session.sftp();
    try {
      return await withSftpOperationTimeout(sftpOpenFuture);
    } on TimeoutException {
      session.discardSftpOpen(sftpOpenFuture);
      rethrow;
    }
  }

  void _handleConnectFailure(
    Object error,
    SftpClient? pendingSftp,
    SshSession? session,
  ) {
    DiagnosticsLogService.instance.warning(
      'sftp',
      'connect_failed',
      fields: {'errorType': error.runtimeType},
    );
    if (_shouldReconnectSftpAfterDirectoryError(error)) {
      session?.discardSftpClient(pendingSftp);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _isLoading = false;
      _error = error is TimeoutException
          ? sftpTimeoutMessage('opening the SFTP browser')
          : 'SFTP connection failed. Check the connection and try again.';
    });
  }

  Future<String?> _resolveHomeDirectoryPath() async {
    if (_homeDirectoryPath != null) {
      return _homeDirectoryPath;
    }
    if (_sftp == null) {
      return null;
    }

    try {
      final resolvedPath = normalizeSftpAbsolutePath(
        await _sftp!.absolute('.').timeout(_requestedPathLookupTimeout),
      );
      if (resolvedPath != null) {
        _homeDirectoryPath = resolvedPath;
      }
      return resolvedPath;
    } on TimeoutException {
      return null;
    } on SftpStatusError {
      return null;
    }
  }

  Future<void> _openFallbackDirectory({String? preferredPath}) async {
    final request = ++_directoryRequest;
    final candidatePaths = <String>[];

    void addCandidate(String? path) {
      final normalizedPath = normalizeSftpAbsolutePath(path);
      if (normalizedPath == null || candidatePaths.contains(normalizedPath)) {
        return;
      }
      candidatePaths.add(normalizedPath);
    }

    addCandidate(preferredPath);
    addCandidate(_fallbackDirectoryPath);
    addCandidate(widget.initialWorkingDirectory);
    addCandidate(_currentPath);
    addCandidate(await _resolveHomeDirectoryPath());
    addCandidate('/');

    for (final candidatePath in candidatePaths) {
      if (!mounted || request != _directoryRequest) {
        return;
      }
      try {
        if (await _loadDirectory(
          candidatePath,
          requestGeneration: request,
          nextHistory: [candidatePath],
          rethrowTimeout: true,
          showError: false,
        )) {
          _pendingInitialPath = null;
          return;
        }
      } on TimeoutException {
        if (mounted && request == _directoryRequest) {
          setState(() {
            _isLoading = false;
            _error = sftpTimeoutMessage('opening the SFTP browser');
          });
        }
        return;
      }
    }

    if (!mounted || request != _directoryRequest) {
      return;
    }
    setState(() {
      _isLoading = false;
      _error = 'Failed to open SFTP browser';
    });
  }

  Future<bool> _loadDirectory(
    String path, {
    List<String>? nextHistory,
    bool rethrowTimeout = false,
    bool showError = true,
    bool allowReconnect = true,
    int? requestGeneration,
    bool showRefreshProgress = true,
  }) async {
    final request = requestGeneration ?? ++_directoryRequest;
    // Every path, including a reconnect started here, ends by clearing the
    // refresh bar if this is still the latest request.
    try {
      return await _loadDirectoryForRequest(
        path,
        request: request,
        nextHistory: nextHistory,
        rethrowTimeout: rethrowTimeout,
        showError: showError,
        allowReconnect: allowReconnect,
        showRefreshProgress: showRefreshProgress,
      );
    } finally {
      if (mounted && request == _directoryRequest && _isRefreshingInPlace) {
        setState(() => _isRefreshingInPlace = false);
      }
    }
  }

  Future<bool> _loadDirectoryForRequest(
    String path, {
    required int request,
    required List<String>? nextHistory,
    required bool rethrowTimeout,
    required bool showError,
    required bool allowReconnect,
    required bool showRefreshProgress,
  }) async {
    if (_sftp == null) {
      return _reconnectSftpAndLoadDirectory(
        path,
        request: request,
        nextHistory: nextHistory,
        showError: showError,
        showRefreshProgress: showRefreshProgress,
      );
    }

    // Refreshing the directory on screen keeps its rows and scroll position
    // until the new listing replaces them, instead of flashing a skeleton.
    final refreshingInPlace =
        path == _currentPath && !_isLoading && _error == null;
    setState(() {
      if (refreshingInPlace) {
        // Pull-to-refresh draws its own spinner.
        _isRefreshingInPlace = showRefreshProgress;
      } else {
        _isLoading = true;
      }
    });

    try {
      final items = await listSftpDirectoryWithProgressTimeout(_sftp!, path);
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      setState(() {
        _currentPath = path;
        _syncFilterWithDirectory(path);
        // OpenSSH always lists `.` and `..`; they are not navigable rows, and
        // keeping them would hide the empty state and skew scroll offsets.
        // Sorting is performed once in `_visibleFiles` (`applySftpBrowserView`)
        // according to `_viewSettings`, avoiding a redundant O(N log N) pass.
        _files = items
          ..removeWhere((e) => e.filename == '.' || e.filename == '..');
        if (nextHistory != null) {
          _pathHistory
            ..clear()
            ..addAll(nextHistory);
        }
        if (_highlightedDirectoryPath != path) {
          _highlightedDirectoryPath = null;
          _highlightedFileName = null;
        }
        _isLoading = false;
        _error = null;
      });
      _folderRevision.value++;
      _rememberCurrentPath(path);
      _queueScrollBreadcrumbTailIntoView();
      return true;
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      if (rethrowTimeout && e is TimeoutException) {
        rethrow;
      }
      return _handleLoadDirectoryFailure(
        e,
        path,
        request: request,
        nextHistory: nextHistory,
        showError: showError,
        allowReconnect: allowReconnect,
        showRefreshProgress: showRefreshProgress,
      );
    }
  }

  Future<bool> _handleLoadDirectoryFailure(
    Object error,
    String path, {
    required int request,
    List<String>? nextHistory,
    bool showError = true,
    bool allowReconnect = true,
    bool showRefreshProgress = true,
  }) async {
    if (!mounted || request != _directoryRequest) {
      return false;
    }
    if (allowReconnect && _shouldReconnectSftpAfterDirectoryError(error)) {
      final reconnected = await _reconnectSftpAndLoadDirectory(
        path,
        request: request,
        nextHistory: nextHistory,
        showError: showError,
        showRefreshProgress: showRefreshProgress,
      );
      if (reconnected || !mounted || request != _directoryRequest) {
        return reconnected;
      }
    }
    DiagnosticsLogService.instance.warning(
      'sftp',
      'list_failed',
      fields: {'errorType': error.runtimeType},
    );
    if (!mounted || request != _directoryRequest) {
      return false;
    }
    setState(() {
      _isLoading = false;
      if (showError) {
        _error = error is TimeoutException
            ? sftpTimeoutMessage('listing this directory')
            : 'Failed to list this directory. Try another folder.';
      }
    });
    return false;
  }

  bool _shouldReconnectSftpAfterDirectoryError(Object error) =>
      error is TimeoutException ||
      error is SSHError ||
      (error is SftpError && error is! SftpStatusError);

  Future<bool> _reconnectSftpAndLoadDirectory(
    String path, {
    required int request,
    bool Function()? stillWanted,
    List<String>? nextHistory,
    bool showError = true,
    bool showRefreshProgress = true,
  }) async {
    if (!mounted || request != _directoryRequest) {
      return false;
    }
    final connectionId = _connectionId ?? widget.connectionId;
    if (connectionId == null) {
      return false;
    }
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(connectionId);
    if (session == null) {
      return false;
    }

    DiagnosticsLogService.instance.info(
      'sftp',
      'reconnect_start',
      fields: {'connectionId': connectionId},
    );
    if (_sftp != null) {
      session.discardSftpClient(_sftp);
    }
    // Rebuild, so Upload and New folder go while no client is open.
    setState(() => _sftp = null);

    try {
      final sftp = await _openSftpClient(session);
      if (!mounted ||
          request != _directoryRequest ||
          stillWanted?.call() == false) {
        return false;
      }
      _sftp = sftp;
      DiagnosticsLogService.instance.info(
        'sftp',
        'reconnect_success',
        fields: {'connectionId': connectionId},
      );
      return await _loadDirectory(
        path,
        requestGeneration: request,
        nextHistory: nextHistory,
        showError: showError,
        allowReconnect: false,
        showRefreshProgress: showRefreshProgress,
      );
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      return _handleSftpReconnectFailure(
        connectionId,
        error,
        request: request,
        showError: showError,
      );
    }
  }

  bool _handleSftpReconnectFailure(
    int connectionId,
    Object error, {
    required int request,
    required bool showError,
  }) {
    DiagnosticsLogService.instance.warning(
      'sftp',
      'reconnect_failed',
      fields: {'connectionId': connectionId, 'errorType': error.runtimeType},
    );
    if (!mounted || request != _directoryRequest || !showError) {
      return false;
    }
    setState(() {
      _isLoading = false;
      _error = error is TimeoutException
          ? sftpTimeoutMessage('reconnecting the SFTP browser')
          : 'SFTP connection failed. Check the connection and try again.';
    });
    return false;
  }

  Future<void> _navigateTo(String path) async {
    _clearHighlightedFile();
    if (path == _currentPath) {
      return;
    }
    await _loadDirectory(
      path,
      nextHistory: pushSftpPathHistory(_pathHistory, path),
    );
  }

  Future<void> _navigateUp() async {
    _clearHighlightedFile();
    if (_currentPath == '/') {
      return;
    }
    final parentPath = parentRemotePath(_currentPath);
    await _loadDirectory(
      parentPath,
      nextHistory: pushSftpPathHistory(_pathHistory, parentPath),
    );
  }

  Future<void> _goBack() async {
    _clearHighlightedFile();
    if (_pathHistory.length <= 1) {
      return;
    }
    final nextHistory = popSftpPathHistory(_pathHistory);
    await _loadDirectory(nextHistory.last, nextHistory: nextHistory);
  }

  void _rememberCurrentPath(String remotePath) {
    final normalizedPath = normalizeSftpAbsolutePath(remotePath);
    if (normalizedPath == null) {
      return;
    }

    final key = (
      hostId: widget.hostId,
      connectionId: _connectionId ?? widget.connectionId,
    );
    final notifier = ref.read(sftpBrowserLastPathsProvider.notifier);
    notifier.state = <SftpBrowserLocationKey, String>{
      ...notifier.state,
      key: normalizedPath,
    };
  }

  Future<bool> _openRequestedPath(String requestedPath) async {
    final request = ++_directoryRequest;
    final homeDirectory = await _resolveHomeDirectoryPath();
    if (!mounted || request != _directoryRequest) {
      return false;
    }
    final normalizedPath = resolveRequestedSftpPath(
      requestedPath,
      workingDirectory: widget.initialWorkingDirectory,
      homeDirectory: homeDirectory,
    );
    if (normalizedPath == null) {
      _closeRequestedPathWithError(
        'Could not open "$requestedPath" in SFTP: could not resolve path',
      );
      return false;
    }

    if (widget.openInEditor && !_isSelectionMode) {
      return _openRequestedPathInEditor(normalizedPath, request);
    }

    if (normalizedPath == '/') {
      if (await _loadDirectory(
        normalizedPath,
        requestGeneration: request,
        nextHistory: [normalizedPath],
        showError: false,
      )) {
        return true;
      }
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      _closeRequestedPathWithError(
        'Could not open "$normalizedPath" in SFTP: failed to list directory',
      );
      return false;
    }

    final sftp = _sftp;
    if (sftp == null) {
      _closeRequestedPathWithError('Could not open "$requestedPath" in SFTP');
      return false;
    }

    late final SftpFileAttrs requestedPathStat;
    try {
      requestedPathStat = await sftp
          .stat(normalizedPath)
          .timeout(_requestedPathLookupTimeout);
    } on TimeoutException {
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      _closeRequestedPathWithError(
        'Timed out opening "$normalizedPath" in SFTP',
      );
      return false;
    } on SftpStatusError catch (error) {
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      if (error.code == SftpStatusCode.noSuchFile) {
        _closeRequestedPathWithError(
          'Could not open "$normalizedPath" in SFTP: path does not exist',
        );
        return false;
      }
      _closeRequestedPathWithError('Could not open "$normalizedPath" in SFTP');
      return false;
    }

    if (!mounted || request != _directoryRequest) {
      return false;
    }
    final navigationTarget = resolveRequestedSftpNavigationTarget(
      normalizedPath,
      isDirectory: requestedPathStat.isDirectory,
    );
    if (await _loadDirectory(
      navigationTarget.directoryPath,
      requestGeneration: request,
      nextHistory: [navigationTarget.directoryPath],
      showError: false,
    )) {
      final fileName = navigationTarget.highlightedFileName;
      if (fileName == null) {
        return true;
      }

      SftpName? matchingEntry;
      for (final entry in _files) {
        if (entry.filename == fileName) {
          matchingEntry = entry;
          break;
        }
      }
      if (matchingEntry == null) {
        _closeRequestedPathWithError(
          'Could not open "$normalizedPath" in SFTP: path does not exist',
        );
        return false;
      }

      if (!mounted || request != _directoryRequest) {
        return true;
      }
      _highlightFile(navigationTarget.directoryPath, fileName);
      await _openFileFromRequestedPath(matchingEntry);
      return true;
    }

    if (!mounted || request != _directoryRequest) {
      return false;
    }
    _closeRequestedPathWithError('Could not open "$normalizedPath" in SFTP');
    return false;
  }

  static final RegExp _windowsSftpDriveRootPattern = RegExp(r'^/[A-Za-z]:$');

  bool _isRemoteRootDirectory(String directoryPath) =>
      directoryPath == '/' ||
      _windowsSftpDriveRootPattern.hasMatch(directoryPath);

  Future<String?> _validateParentDirectoryForCreation(
    SftpClient sftp,
    String parentDir,
  ) async {
    var candidate = parentDir;
    while (true) {
      if (_isRemoteRootDirectory(candidate)) {
        return null;
      }
      try {
        final attrs = await sftp
            .stat(candidate)
            .timeout(_requestedPathLookupTimeout);
        if (attrs.isDirectory) {
          return null;
        }
        return '"$candidate" is not a directory';
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.noSuchFile) {
          return 'could not inspect "$candidate"';
        }
        final next = path.posix.dirname(candidate);
        if (next == candidate) {
          return null;
        }
        candidate = next;
      }
    }
  }

  Future<void> _ensureRemoteDirectoryExists(
    SftpClient sftp,
    String targetDir,
  ) async {
    final normalized = normalizeSftpAbsolutePath(targetDir);
    if (normalized == null || _isRemoteRootDirectory(normalized)) {
      return;
    }
    try {
      final attrs = await sftp
          .stat(normalized)
          .timeout(_requestedPathLookupTimeout);
      if (attrs.isDirectory) {
        return;
      }
      throw Exception('"$normalized" is not a directory');
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.noSuchFile) {
        rethrow;
      }
    }
    final parent = path.posix.dirname(normalized);
    if (parent != normalized) {
      await _ensureRemoteDirectoryExists(sftp, parent);
    }
    try {
      await withSftpOperationTimeout(sftp.mkdir(normalized));
    } on SftpStatusError {
      try {
        final attrs = await sftp
            .stat(normalized)
            .timeout(_requestedPathLookupTimeout);
        if (attrs.isDirectory) {
          return;
        }
      } on Object {
        // Fall through to rethrow the original mkdir failure.
      }
      rethrow;
    }
  }

  Future<bool> _openRequestedPathInEditor(
    String normalizedPath,
    int request,
  ) async {
    final sftp = _sftp;
    if (sftp == null) {
      _closeRequestedPathWithError('Could not open "$normalizedPath" in SFTP');
      return false;
    }
    if (_isRemoteRootDirectory(normalizedPath)) {
      _closeRequestedPathWithError(
        'Could not open "$normalizedPath" in SFTP editor: path is a directory',
      );
      return false;
    }
    final parentDir = path.posix.dirname(normalizedPath);
    final fileName = path.posix.basename(normalizedPath);
    if (fileName.isEmpty || fileName == '.' || fileName == '..') {
      _closeRequestedPathWithError(
        'Could not open "$normalizedPath" in SFTP editor',
      );
      return false;
    }

    SftpFileAttrs? existingStat;
    try {
      existingStat = await sftp
          .stat(normalizedPath)
          .timeout(_requestedPathLookupTimeout);
    } on TimeoutException {
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      _closeRequestedPathWithError(
        'Timed out opening "$normalizedPath" in SFTP',
      );
      return false;
    } on SftpStatusError catch (error) {
      if (!mounted || request != _directoryRequest) {
        return false;
      }
      if (error.code != SftpStatusCode.noSuchFile) {
        _closeRequestedPathWithError(
          'Could not open "$normalizedPath" in SFTP',
        );
        return false;
      }
      if (!widget.createIfMissing) {
        _closeRequestedPathWithError(
          'Could not open "$normalizedPath" in SFTP: path does not exist',
        );
        return false;
      }
      try {
        final parentError = await _validateParentDirectoryForCreation(
          sftp,
          parentDir,
        );
        if (!mounted || request != _directoryRequest) {
          return false;
        }
        if (parentError != null) {
          _closeRequestedPathWithError(
            'Could not create "$normalizedPath": $parentError',
          );
          return false;
        }
      } on TimeoutException {
        if (!mounted || request != _directoryRequest) {
          return false;
        }
        _closeRequestedPathWithError(
          'Timed out opening "$normalizedPath" in SFTP',
        );
        return false;
      }
    }

    if (!mounted || request != _directoryRequest) {
      return false;
    }

    String? savedMessage;
    var openedEditor = false;
    if (existingStat != null) {
      if (existingStat.isDirectory) {
        _closeRequestedPathWithError(
          'Could not open "$normalizedPath" in SFTP editor: path is a directory',
        );
        return false;
      }
      final preflightMessage = resolveSftpTextEditBlockMessage(
        byteCount: existingStat.size ?? 0,
      );
      if (preflightMessage != null) {
        _closeRequestedPathWithError(preflightMessage);
        return false;
      }
      final editSession = RemoteFileEditSession(
        remotePath: normalizedPath,
        service: ref.read(remoteFileServiceProvider),
      );
      try {
        final snapshot = await editSession.read(
          sftp,
          maxBytes: maxSftpEditableBytes + 1,
        );
        if (!mounted || request != _directoryRequest) {
          return false;
        }
        final bytes = snapshot.bytes;
        final loadedMessage = resolveSftpTextEditBlockMessage(
          byteCount: bytes.length,
          loadedBytes: bytes,
        );
        if (loadedMessage != null) {
          _closeRequestedPathWithError(loadedMessage);
          return false;
        }
        editSession.accept(snapshot);
        openedEditor = true;
        savedMessage = await _openRemoteTextEditorWithMessage(
          fileName: fileName,
          directory: parentDir,
          remotePath: normalizedPath,
          initialText: utf8.decode(bytes),
          initialByteLength: bytes.length,
          editSession: editSession,
          isNewFile: false,
          showSavedMessage: false,
          refreshDirectoryAfterSave: false,
        );
      } on Object catch (e) {
        if (e is! Exception && !isExpectedSshOperationError(e)) {
          rethrow;
        }
        if (!mounted || request != _directoryRequest) {
          return false;
        }
        _closeRequestedPathWithError(
          'Could not open "$fileName" in SFTP editor. Check permissions and try again.',
        );
        return false;
      }
    } else {
      final editSession = RemoteFileEditSession(
        remotePath: normalizedPath,
        service: ref.read(remoteFileServiceProvider),
      )..acceptNewFile();
      openedEditor = true;
      savedMessage = await _openRemoteTextEditorWithMessage(
        fileName: fileName,
        directory: parentDir,
        remotePath: normalizedPath,
        initialText: '',
        initialByteLength: 0,
        editSession: editSession,
        isNewFile: true,
        ensureParentDirectoryBeforeSave: true,
        showSavedMessage: false,
        refreshDirectoryAfterSave: false,
      );
    }

    if (!mounted || request != _directoryRequest) {
      return openedEditor;
    }
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(savedMessage);
      return true;
    }
    if (savedMessage != null) {
      _showMessage(savedMessage);
    }
    if (!await _loadDirectory(
      parentDir,
      requestGeneration: request,
      nextHistory: [parentDir],
      showError: false,
    )) {
      if (mounted && request == _directoryRequest) {
        await _openFallbackDirectory(preferredPath: _fallbackDirectoryPath);
      }
    }
    return true;
  }

  Future<void> _openFileFromRequestedPath(SftpName file) async {
    if (_isSelectionMode) {
      _toggleRemoteFileSelection(file, announceDisabled: false);
      if (!mounted) {
        return;
      }
      _highlightFile(_currentPath, file.filename);
      final disabledReason = _selectionDisabledReasonForFile(file);
      if (disabledReason != null) {
        _showMessage(disabledReason);
      }
      return;
    }

    switch (resolveSftpFileTapIntent(
      isDirectory: file.attr.isDirectory,
      filename: file.filename,
    )) {
      case SftpFileTapIntent.navigate:
        return;
      case SftpFileTapIntent.preview:
        await _previewImageFile(file);
      case SftpFileTapIntent.previewVideo:
        await _previewVideoFile(file);
      case SftpFileTapIntent.readMarkdown:
        await _openMarkdownFile(file);
      case SftpFileTapIntent.edit:
        await _openTextFile(file, directory: _currentPath);
    }
    if (!mounted) {
      return;
    }
    // Keep a highlight the action moved to another entry here, such as a
    // copy the editor saved.
    if (_highlightedDirectoryPath == _currentPath &&
        _highlightedFileName != null &&
        _highlightedFileName != file.filename) {
      return;
    }
    _highlightFile(_currentPath, file.filename);
  }

  void _highlightFile(String directoryPath, String fileName) {
    setState(() {
      _highlightedDirectoryPath = directoryPath;
      _highlightedFileName = fileName;
    });
    _queueScrollHighlightedFileIntoView();
  }

  void _clearHighlightedFile() {
    if (_highlightedFileName == null && _highlightedDirectoryPath == null) {
      return;
    }
    setState(() {
      _highlightedDirectoryPath = null;
      _highlightedFileName = null;
    });
  }

  void _closeRequestedPathWithError(String message) {
    if (!mounted) {
      return;
    }

    final navigator = Navigator.of(context);
    if (!_isSelectionMode && navigator.canPop()) {
      navigator.pop(message);
      return;
    }

    setState(() {
      _isLoading = false;
      _error = message;
    });
    unawaited(_openFallbackDirectory(preferredPath: _currentPath));
  }

  void _queueScrollHighlightedFileIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _highlightedDirectoryPath != _currentPath ||
          _highlightedFileName == null ||
          !_fileListScrollController.hasClients) {
        return;
      }

      final highlightedIndex = _visibleFiles.indexWhere(
        (file) => file.filename == _highlightedFileName,
      );
      if (highlightedIndex < 0) {
        return;
      }

      final position = _fileListScrollController.position;
      final targetOffset = resolveSftpHighlightedFileScrollOffset(
        highlightedIndex: highlightedIndex,
        currentOffset: _fileListScrollController.offset,
        itemExtentEstimate: _sftpFileRowExtentEstimate,
        viewportExtent: position.viewportDimension,
        maxScrollExtent: position.maxScrollExtent,
      );
      if ((targetOffset - _fileListScrollController.offset).abs() < 0.5) {
        return;
      }

      unawaited(
        _fileListScrollController.animateTo(
          targetOffset,
          duration: _sftpScrollAnimationDuration,
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  void _queueScrollBreadcrumbTailIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_breadcrumbScrollController.hasClients) {
        return;
      }

      final position = _breadcrumbScrollController.position;
      final targetOffset = position.maxScrollExtent;
      if ((targetOffset - _breadcrumbScrollController.offset).abs() < 0.5) {
        return;
      }

      unawaited(
        _breadcrumbScrollController.animateTo(
          targetOffset,
          duration: _sftpScrollAnimationDuration,
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  String? _sanitizeRequestedPath(String? path) {
    final trimmedPath = path?.trim();
    if (trimmedPath == null || trimmedPath.isEmpty) {
      return null;
    }
    return trimmedPath;
  }

  RemoteFileSelection _remoteFileSelectionFor(SftpName file) =>
      RemoteFileSelection(
        remotePath: joinRemotePath(_currentPath, file.filename),
        displayName: file.filename,
        sizeBytes: file.attr.size,
        mimeType: inferRemoteFileMimeType(file.filename),
      );

  bool _isRemoteFileSelected(SftpName file) {
    if (_selectedFiles.isEmpty) {
      return false;
    }
    if (!identical(_selectedFilePathsSource, _selectedFiles)) {
      _selectedFilePathsSource = _selectedFiles;
      _selectedFilePathsCache = {
        for (final entry in _selectedFiles) entry.remotePath,
      };
    }
    return _selectedFilePathsCache.contains(
      joinRemotePath(_currentPath, file.filename),
    );
  }

  String? _selectionDisabledReasonForFile(SftpName file) {
    final constraints = _activeSelectionConstraints;
    if (constraints == null || file.attr.isDirectory) {
      return null;
    }
    return resolveRemoteFileSelectionDisabledReason(
      constraints: constraints,
      currentSelection: _selectedFiles,
      candidate: _remoteFileSelectionFor(file),
    );
  }

  String _selectionSummaryText() {
    final constraints = widget.selectionConstraints;
    if (constraints == null) {
      return '';
    }
    final selectedCount = _selectedFiles.length;
    final maxSelectionCount = constraints.allowMultiple
        ? constraints.maxSelectionCount
        : 1;
    if (selectedCount == 0) {
      if (!constraints.allowMultiple) {
        return 'Choose 1 file to continue.';
      }
      if (maxSelectionCount == null) {
        return 'Choose one or more files to continue.';
      }
      return maxSelectionCount == 1
          ? 'Choose up to 1 file to continue.'
          : 'Choose up to $maxSelectionCount files to continue.';
    }

    final noun = selectedCount == 1 ? 'file' : 'files';
    if (maxSelectionCount == null) {
      return '$selectedCount $noun selected';
    }
    final totalNoun = maxSelectionCount == 1 ? 'file' : 'files';
    return '$selectedCount of $maxSelectionCount $totalNoun selected';
  }

  void _showMessage(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  void _toggleRemoteFileSelection(
    SftpName file, {
    bool announceDisabled = true,
  }) {
    final constraints = _activeSelectionConstraints;
    if (constraints == null || file.attr.isDirectory) {
      return;
    }

    final disabledReason = _selectionDisabledReasonForFile(file);
    if (disabledReason != null) {
      if (announceDisabled) {
        _showMessage(disabledReason);
      }
      return;
    }

    final nextSelection = toggleRemoteFileSelection(
      currentSelection: _selectedFiles,
      file: _remoteFileSelectionFor(file),
      allowMultiple: constraints.allowMultiple,
    );
    setState(() {
      _selectedFiles = List<RemoteFileSelection>.unmodifiable(nextSelection);
    });
  }

  void _confirmRemoteFileSelection() {
    final navigator = Navigator.of(context);
    if (!navigator.canPop() || _selectedFiles.isEmpty) {
      return;
    }
    navigator.pop(List<RemoteFileSelection>.unmodifiable(_selectedFiles));
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop:
        _pathHistory.length <= 1 &&
        !_isBatchSelecting &&
        _movingFiles == null &&
        !_batchRunning,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) {
        return;
      }
      // Back walks folder history first, also while selecting or choosing
      // where to move files, so a selection that spans folders survives it.
      // At the first folder it ends selection or the pending move, and it
      // never leaves while a batch runs.
      if (_pathHistory.length > 1) {
        unawaited(_goBack());
      } else if (_isBatchSelecting) {
        _endBatchSelection();
      } else if (_movingFiles != null) {
        _cancelMove();
      } else if (_batchRunning) {
        _explainRunningBatch();
      }
    },
    child: Scaffold(
      appBar: VerticalBarAppBar(
        AppBar(
          leading: widget.showCloseButton
              ? IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: _closeBrowser,
                  tooltip: 'Close file browser',
                )
              : null,
          titleSpacing: widget.showCloseButton ? 0 : null,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _isSelectionMode ? 'Select files' : 'Files',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (_hostLabel case final host?)
                Text(
                  host,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          toolbarHeight: MediaQuery.textScalerOf(context)
              .scale(34)
              .clamp(56.0, 100.0),
          actions: [
            IconButton(
              focusNode: _filterToggleFocus,
              isSelected: _filterToolbarVisible,
              icon: const Icon(Icons.search),
              selectedIcon: const Icon(Icons.search_off),
              tooltip: _filterToolbarVisible
                  ? 'Hide filter bar'
                  : 'Show filter bar',
              onPressed: _toggleFilterToolbar,
            ),
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () {
                _clearHighlightedFile();
                unawaited(_loadDirectory(_currentPath));
              },
              tooltip: 'Refresh',
            ),
            if (_canAddToFolder && _uploadForHost(context) != null)
              IconButton(
                tooltip: 'Add to folder',
                icon: const Icon(Icons.add),
                onPressed: _addToFolder,
              )
            else if (_canAddToFolder && _useToolbarAdd)
              IconButton.filled(
                tooltip: 'Add to folder',
                icon: const Icon(Icons.add),
                onPressed: _addToFolder,
              ),
            if (!_isSelectionMode && _movingFiles != null)
              IconButton(
                icon: const Icon(Icons.create_new_folder),
                // During a move, the bottom Move bar replaces the Add FAB so
                // New folder stays reachable in the app bar.
                onPressed: _sftp == null
                    ? null
                    : () {
                        _clearHighlightedFile();
                        unawaited(_showCreateDirectoryDialog());
                      },
                tooltip: 'New folder',
              ),
          ],
        ),
      ),
      // Clears side insets, such as iPhone Duo's vertical bar, for the
      // toolbar rows as well as the list.
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            _buildBreadcrumbs(),
            if (_filterToolbarVisible)
              Builder(
                builder: (context) {
                  final filterCounts = !_isLoading && _error == null
                      ? countSftpFilterMatches(
                          _files,
                          _viewSettings,
                          _filterQuery,
                        )
                      : null;
                  return SftpBrowserToolbar(
                    key: ValueKey(_currentPath),
                    filterController: _filterController,
                    filterFocus: _filterFocus,
                    onCloseFilter: _hideFilterToolbar,
                    onFilterChanged: _onFilterChanged,
                    settings: _viewSettings,
                    onShowViewOptions: () => unawaited(_showViewOptions()),
                    onToggleSortDirection: () =>
                        unawaited(_toggleSortDirection()),
                    onStartSelection:
                        _isSelectionMode ||
                            _isBatchSelecting ||
                            _movingFiles != null ||
                            _batchRunning
                        ? null
                        : _startBatchSelection,
                    matchCount: filterCounts?.matched,
                    totalCount: filterCounts?.total,
                  );
                },
              ),
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(child: _buildFileList()),
                  if (_isRefreshingInPlace)
                    const Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: LinearProgressIndicator(minHeight: 2),
                    ),
                ],
              ),
            ),
            if (_sharedUpload(context) case final bar?)
              SafeArea(top: false, child: bar),
          ],
        ),
      ),
      bottomNavigationBar: _buildBottomBar(),
      floatingActionButton: _canAddToFolder && !_useToolbarAdd
          ? FloatingActionButton(
              onPressed: _addToFolder,
              tooltip: 'Add to folder',
              child: const Icon(Icons.add),
            )
          : null,
    ),
  );

  Widget? _buildBottomBar() {
    if (_isSelectionMode) {
      return _RemoteFileSelectionBar(
        selectedCount: _selectedFiles.length,
        summaryText: _selectionSummaryText(),
        onCancel: _closeBrowser,
        onConfirm: _selectedFiles.isEmpty ? null : _confirmRemoteFileSelection,
      );
    }
    if (_batchProgress case final progress?) {
      return SftpBatchProgressBar(progress: progress);
    }
    if (_movingFiles case final moving?) {
      return SftpMoveBar(
        fileNames: [for (final file in moving) file.displayName],
        onCancel: _cancelMove,
        onMoveHere: () => unawaited(_moveHere()),
      );
    }
    if (_isBatchSelecting) {
      return SftpBatchSelectionBar(
        selectedCount: _selectedFiles.length,
        onDone: _endBatchSelection,
        onDownload: () => unawaited(_downloadSelection()),
        onMove: _startMove,
        onDelete: () => unawaited(_deleteSelection()),
      );
    }
    return null;
  }

  void _closeBrowser() {
    if (_batchRunning) {
      _explainRunningBatch();
      return;
    }
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop();
      return;
    }
    context.go('/');
  }

  List<String> get _locationShortcuts => resolveSftpLocationShortcuts(
    homeDirectory: _homeDirectoryPath,
    connectionStartDirectory: _connectionStartDirectoryPath,
    tmuxPaneDirectory: _tmuxPaneDirectoryPath,
  );

  Widget _folderTools() => PopupMenuButton<VoidCallback>(
    tooltip: 'Folder options',
    icon: const Icon(Icons.tune_rounded, size: 20),
    onSelected: (run) => run(),
    itemBuilder: (context) => [
      PopupMenuItem(
        value: () => unawaited(_showViewOptions()),
        child: const Text('Sort and view'),
      ),
      if (!_isSelectionMode &&
          !_isBatchSelecting &&
          _movingFiles == null &&
          !_batchRunning)
        PopupMenuItem(
          value: _startBatchSelection,
          child: const Text('Select files'),
        ),
      if (_locationShortcuts.isNotEmpty) ...[
        const PopupMenuDivider(),
        for (final location in _locationShortcuts)
          CheckedPopupMenuItem(
            checked: location == _currentPath,
            value: () => unawaited(_navigateTo(location)),
            child: Text(location, style: FluttyTheme.monoStyle),
          ),
      ],
    ],
  );

  Widget _buildBreadcrumbs() {
    final breadcrumbItems = buildSftpBreadcrumbItems(_currentPath);
    final theme = Theme.of(context);

    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back, size: 20),
            onPressed: _pathHistory.length > 1
                ? () => unawaited(_goBack())
                : null,
            tooltip: 'Back',
          ),
          IconButton(
            icon: const Icon(Icons.arrow_upward, size: 20),
            onPressed: !isSftpPathRoot(_currentPath)
                ? () => unawaited(_navigateUp())
                : null,
            tooltip: 'Up',
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              controller: _breadcrumbScrollController,
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < breadcrumbItems.length; i++) ...[
                    if (i > 0)
                      Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    InkWell(
                      onTap: () =>
                          unawaited(_navigateTo(breadcrumbItems[i].path)),
                      child: Container(
                        alignment: Alignment.center,
                        constraints: const BoxConstraints(
                          minWidth: 44,
                          minHeight: 44,
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          breadcrumbItems[i].label,
                          style: FluttyTheme.monoStyle.copyWith(
                            fontWeight: i == breadcrumbItems.length - 1
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: i == breadcrumbItems.length - 1
                                ? theme.colorScheme.onSurface
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          _folderTools(),
        ],
      ),
    );
  }

  Widget _buildFileList() {
    if (_isLoading) {
      if (!_isConnectingSession) {
        return const BrandListSkeleton();
      }
      final isCancelling =
          ref.watch(connectionAttemptProvider(widget.hostId))?.isCancelling ??
          false;
      return Column(
        children: [
          const Expanded(child: BrandListSkeleton()),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextButton.icon(
              onPressed: isCancelling ? null : _cancelConnectionAttempt,
              icon: const Icon(Icons.close),
              label: Text(isCancelling ? 'Cancelling…' : 'Cancel connection'),
            ),
          ),
        ],
      );
    }

    if (_error != null) {
      return BrandErrorState(
        title: 'couldn’t load files',
        message: _error,
        onRetry: () => unawaited(_connect()),
      );
    }

    if (_files.isEmpty) {
      return _scrollableEmptyState(
        _isSelectionMode
            ? const BrandEmptyState(
                title: 'empty directory',
                message: 'No files in this folder yet.',
              )
            // No actions while a reconnect has no SFTP client to act with.
            : _sftp == null
            ? const BrandEmptyState(
                title: 'empty directory',
                message: 'Nothing here yet.',
              )
            : _movingFiles != null
            ? BrandEmptyState(
                title: 'empty directory',
                message: 'Nothing here yet.',
                primaryLabel: 'New folder',
                primaryIcon: Icons.create_new_folder_outlined,
                onPrimary: () => unawaited(_showCreateDirectoryDialog()),
              )
            : BrandEmptyState(
                title: 'empty directory',
                message: 'Nothing here yet.',
                primaryLabel: 'New file',
                primaryIcon: Icons.note_add_outlined,
                onPrimary: () => unawaited(_showCreateTextFileSheet()),
                secondaryActions: [
                  BrandEmptyAction(
                    icon: Icons.create_new_folder_outlined,
                    label: 'New folder',
                    onTap: () => unawaited(_showCreateDirectoryDialog()),
                  ),
                  BrandEmptyAction(
                    icon: Icons.upload_file_outlined,
                    label: 'Upload',
                    onTap: () => unawaited(_showUploadDialog()),
                  ),
                ],
              ),
      );
    }

    final visibleFiles = _visibleFiles;
    final hiddenCount = _files
        .where((file) => isHiddenSftpName(file.filename))
        .length;
    if (visibleFiles.isEmpty) {
      final query = _filterQuery.trim();
      final filterCounts = countSftpFilterMatches(
        _files,
        _viewSettings,
        _filterQuery,
      );
      final hiddenMatched = filterCounts.hiddenMatched;
      return _scrollableEmptyState(
        query.isNotEmpty
            ? BrandEmptyState(
                title: 'no matches',
                message: hiddenMatched > 0
                    ? 'Nothing visible matches "$query" '
                          '($hiddenMatched hidden '
                          '${hiddenMatched == 1 ? 'item matches' : 'items match'}).'
                    : 'Nothing in this folder matches "$query".',
                primaryLabel: 'Clear filter',
                primaryIcon: Icons.filter_list_off,
                onPrimary: _hideFilterToolbar,
                secondaryActions: [
                  if (hiddenMatched > 0)
                    BrandEmptyAction(
                      icon: Icons.visibility_outlined,
                      label: 'Show hidden files',
                      onTap: () => unawaited(
                        _applyViewSettings(
                          _viewSettings.copyWith(showHidden: true),
                        ),
                      ),
                    ),
                ],
              )
            : BrandEmptyState(
                title: 'only hidden files',
                message:
                    '$hiddenCount hidden ${hiddenCount == 1 ? 'item' : 'items'} '
                    'in this folder.',
                primaryLabel: 'Show hidden files',
                primaryIcon: Icons.visibility_outlined,
                onPrimary: () => unawaited(
                  _applyViewSettings(_viewSettings.copyWith(showHidden: true)),
                ),
              ),
      );
    }

    final showHiddenFooter = !_viewSettings.showHidden && hiddenCount > 0;
    final highlightQuery = _filterQuery.trim();
    return RefreshIndicator(
      onRefresh: () async {
        _clearHighlightedFile();
        await _loadDirectory(_currentPath, showRefreshProgress: false);
      },
      child: ListView.builder(
        controller: _fileListScrollController,
        // The last row's actions must clear the Add button, including in
        // landscape and with edge-to-edge system navigation.
        padding: EdgeInsets.only(
          bottom:
              MediaQuery.paddingOf(context).bottom +
              (_canAddToFolder && !_useToolbarAdd ? 88 : 8),
        ),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: visibleFiles.length + (showHiddenFooter ? 1 : 0),
        itemBuilder: (context, index) {
          if (showHiddenFooter && index == visibleFiles.length) {
            return _HiddenItemsFooter(
              hiddenCount: hiddenCount,
              onShowHidden: () => unawaited(
                _applyViewSettings(_viewSettings.copyWith(showHidden: true)),
              ),
            );
          }
          final file = visibleFiles[index];
          final selectionDisabledReason = _selectionDisabledReasonForFile(file);
          final isSelected = _selectionActive && _isRemoteFileSelected(file);
          return _FileListTile(
            file: file,
            highlightQuery: highlightQuery,
            isHighlighted:
                (_highlightedDirectoryPath == _currentPath &&
                    _highlightedFileName == file.filename) ||
                isSelected,
            onTap: () => _handleFileTap(file),
            onLongPress: _selectionActive ? null : () => _showFileOptions(file),
            onShowOptions: _selectionActive
                ? null
                : () => _showFileOptions(file),
            disabledReason: selectionDisabledReason,
            trailingIcon: !_selectionActive || file.attr.isDirectory
                ? null
                : selectionDisabledReason != null
                ? Icons.block_outlined
                : isSelected
                ? Icons.check_circle
                : Icons.radio_button_unchecked,
            trailingTooltip: _selectionActive
                ? remoteFileSelectionTooltip(
                    isDirectory: file.attr.isDirectory,
                    fileName: file.filename,
                    isSelected: isSelected,
                    disabledReason: selectionDisabledReason,
                  )
                : null,
            semanticsLabel: _selectionActive
                ? remoteFileSelectionSemanticsLabel(
                    isDirectory: file.attr.isDirectory,
                    fileName: file.filename,
                    isSelected: isSelected,
                    disabledReason: selectionDisabledReason,
                  )
                : null,
            semanticsHint: _selectionActive
                ? remoteFileSelectionSemanticsHint(
                    isDirectory: file.attr.isDirectory,
                    isSelected: isSelected,
                    disabledReason: selectionDisabledReason,
                  )
                : null,
          );
        },
      ),
    );
  }

  /// Lets an empty state scroll when the bottom panels leave it less room
  /// than it needs, as in landscape, instead of overflowing.
  Widget _scrollableEmptyState(Widget state) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: constraints.maxHeight),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(child: state),
        ),
      ),
    ),
  );

  void _handleFileTap(SftpName file, {String? directory}) {
    _clearHighlightedFile();
    if (_selectionActive && !file.attr.isDirectory) {
      _toggleRemoteFileSelection(file);
      return;
    }
    if (_movingFiles != null && !file.attr.isDirectory) {
      _showMessage('Open the destination folder, then tap Move here.');
      return;
    }

    final targetDirectory = directory ?? _currentPath;
    switch (resolveSftpFileTapIntent(
      isDirectory: file.attr.isDirectory,
      filename: file.filename,
    )) {
      case SftpFileTapIntent.navigate:
        unawaited(_navigateTo(joinRemotePath(targetDirectory, file.filename)));
      case SftpFileTapIntent.preview:
        unawaited(_previewImageFile(file, directory: targetDirectory));
      case SftpFileTapIntent.previewVideo:
        unawaited(_previewVideoFile(file, directory: targetDirectory));
      case SftpFileTapIntent.readMarkdown:
        unawaited(_openMarkdownFile(file, directory: targetDirectory));
      case SftpFileTapIntent.edit:
        unawaited(_openTextFile(file, directory: targetDirectory));
    }
  }

  void _showFileOptions(
    SftpName file, {
    void Function(VoidCallback action)? onChoose,
  }) {
    // A document can present the same menu and defer the chosen operation
    // until its unsaved-changes guard has allowed the route to close.
    void choose(BuildContext sheet, VoidCallback action) {
      Navigator.pop(sheet);
      if (onChoose == null) {
        action();
      } else {
        onChoose(action);
      }
    }

    _clearHighlightedFile();
    final previewKind = resolveSftpPreviewKind(
      isDirectory: file.attr.isDirectory,
      filename: file.filename,
    );
    showModalBottomSheet<void>(
      context: context,
      // Sized to its options, scrolling only when the screen is too short.
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: const Text('Info'),
                onTap: () => choose(context, () => _showFileInfo(file)),
              ),
              if (!file.attr.isDirectory &&
                  _movingFiles == null &&
                  !_batchRunning)
                ListTile(
                  leading: const Icon(Icons.checklist),
                  title: const Text('Select'),
                  onTap: () =>
                      choose(context, () => _startBatchSelection(file)),
                ),
              if (previewKind != null)
                ListTile(
                  leading: Icon(
                    previewKind == SftpPreviewKind.video
                        ? Icons.video_file_outlined
                        : Icons.image_outlined,
                  ),
                  title: Text(
                    previewKind == SftpPreviewKind.video
                        ? 'Preview video'
                        : 'View',
                  ),
                  onTap: () => choose(context, () {
                    switch (previewKind) {
                      case SftpPreviewKind.image:
                        unawaited(_previewImageFile(file));
                      case SftpPreviewKind.video:
                        unawaited(_previewVideoFile(file));
                    }
                  }),
                ),
              if (!file.attr.isDirectory && canPreviewSftpHtml(file.filename))
                ListTile(
                  leading: const Icon(Icons.language),
                  title: const Text('Preview HTML'),
                  onTap: () => choose(context, () => _openHtmlFile(file)),
                ),
              if (!file.attr.isDirectory && isMarkdownFileName(file.filename))
                ListTile(
                  leading: const Icon(Icons.article_outlined),
                  title: const Text('View'),
                  onTap: () => choose(context, () => _openMarkdownFile(file)),
                ),
              if (!file.attr.isDirectory)
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('Edit'),
                  enabled: !_batchRunning,
                  onTap: () => choose(context, () => _editTextFile(file)),
                ),
              if (!file.attr.isDirectory)
                ListTile(
                  leading: const Icon(Icons.download),
                  title: const Text('Download'),
                  enabled: !_batchRunning,
                  onTap: () => choose(context, () => _downloadFile(file)),
                ),
              if (_canExtract(file))
                ListTile(
                  leading: const Icon(Icons.unarchive_outlined),
                  title: const Text('Extract here'),
                  enabled: !_batchRunning,
                  onTap: () => choose(context, () => _extractArchive(file)),
                ),
              ListTile(
                leading: const Icon(Icons.copy_all_outlined),
                title: const Text('Copy as path'),
                onTap: () => choose(context, () => _copyRemotePath(file)),
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_rename_outline),
                title: const Text('Rename'),
                enabled: !_batchRunning,
                onTap: () => choose(context, () => _showRenameDialog(file)),
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline,
                  color: _batchRunning
                      ? null
                      : Theme.of(context).colorScheme.error,
                ),
                title: Text(
                  'Delete',
                  style: _batchRunning
                      ? null
                      : TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                enabled: !_batchRunning,
                onTap: () => choose(context, () => _deleteFile(file)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showFileInfo(SftpName file) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(file.filename),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _InfoRow('Type', file.attr.isDirectory ? 'Directory' : 'File'),
            _InfoRow('Size', formatRemoteFileSize(file.attr.size ?? 0)),
            if (formatRemoteModifiedTime(file.attr.modifyTime) != null)
              _InfoRow(
                'Modified',
                formatRemoteModifiedTime(file.attr.modifyTime)!,
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _showAddActionSheet() async {
    if (_sftp == null || _batchRunning || _isLoading) {
      return;
    }
    final targetDirectory = _currentPath;
    final action = await showSftpAddActionSheet(
      context,
      directoryPath: targetDirectory,
    );
    if (!mounted ||
        action == null ||
        _sftp == null ||
        _batchRunning ||
        _isLoading ||
        _currentPath != targetDirectory) {
      return;
    }
    switch (action) {
      case SftpAddAction.newFile:
        await _showCreateTextFileSheet();
      case SftpAddAction.newFolder:
        await _showCreateDirectoryDialog();
      case SftpAddAction.uploadFiles:
        await _showUploadDialog();
    }
  }

  Future<void> _showCreateTextFileSheet() async {
    if (_sftp == null || _batchRunning || _isLoading) {
      return;
    }
    final targetDirectory = _currentPath;
    final result = await showSftpCreateFileSheet(
      context,
      directoryPath: targetDirectory,
      existingEntries: _files,
      showHidden: _viewSettings.showHidden,
      onVerify: (fileName) => _verifyNewRemoteFileName(
        directory: targetDirectory,
        fileName: fileName,
      ),
    );
    if (!mounted || result == null) {
      return;
    }
    switch (result) {
      case SftpCreateFileOpenExisting(:final file):
        _handleFileTap(file, directory: targetDirectory);
      case SftpCreateFileConfirmed(:final fileName):
        await _createAndEditTextFile(fileName, directory: targetDirectory);
    }
  }

  Future<String?> _verifyNewRemoteFileName({
    required String directory,
    required String fileName,
  }) async {
    final sftp = _sftp;
    if (sftp == null) {
      return 'The SFTP session is closed. Reconnect and try again.';
    }
    final remotePath = joinRemotePath(directory, fileName);
    try {
      final exists = await withSftpOperationTimeout(
        RemoteFileService.exists(sftp, remotePath),
      );
      if (exists) {
        return 'An item named "$fileName" already exists on the host.';
      }
      return null;
    } on TimeoutException {
      return sftpTimeoutMessage('checking this folder');
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      DiagnosticsLogService.instance.warning(
        'sftp',
        'new_file_check_failed',
        fields: {'errorType': error.runtimeType},
      );
      return 'Could not check this folder. Check the connection and try again.';
    }
  }

  Future<void> _showCreateDirectoryDialog() async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _SftpNameDialog(
        title: 'Create Folder',
        labelText: 'Folder name',
        confirmLabel: 'Create',
        helperText: 'Created inside $_currentPath',
        validator: validateSftpDirectoryName,
      ),
    );

    if (name == null || _sftp == null) {
      return;
    }

    final validationMessage = validateSftpDirectoryName(name);
    if (validationMessage != null) {
      _showMessage(validationMessage);
      return;
    }

    final remotePath = joinRemotePath(_currentPath, name.trim());
    try {
      await _sftp!.mkdir(remotePath);
      await _loadDirectory(_currentPath);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(sftpCreatedDirectorySnackBarMessage(remotePath)),
          ),
        );
      }
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      _showSftpFailureSnackBar(
        message: 'Could not create folder. Check permissions and try again.',
        eventName: 'create_directory_failed',
        error: e,
      );
    }
  }

  Future<void> _showRenameDialog(SftpName file) async {
    final newName = await showDialog<String>(
      context: context,
      builder: (context) => _SftpNameDialog(
        title: 'Rename',
        labelText: 'New name',
        confirmLabel: 'Rename',
        initialValue: file.filename,
      ),
    );

    if (newName != null && newName.isNotEmpty && _sftp != null) {
      try {
        await _sftp!.rename(
          joinRemotePath(_currentPath, file.filename),
          joinRemotePath(_currentPath, newName),
        );
        await _loadDirectory(_currentPath);
        _showMessage('Renamed to "$newName"');
      } on Object catch (e) {
        if (e is! Exception && !isExpectedSshOperationError(e)) {
          rethrow;
        }
        _showSftpFailureSnackBar(
          message: 'Could not rename item. Check permissions and try again.',
          eventName: 'rename_failed',
          error: e,
        );
      }
    }
  }

  Future<void> _deleteFile(SftpName file) async {
    final confirmed = await showDeleteConfirmationDialog(
      context,
      title: 'Delete',
      message: 'Delete "${file.filename}"?',
    );

    if (confirmed && _sftp != null) {
      try {
        final path = joinRemotePath(_currentPath, file.filename);
        if (file.attr.isDirectory) {
          await _sftp!.rmdir(path);
        } else {
          await _sftp!.remove(path);
        }
        await _loadDirectory(_currentPath);
        _showMessage('Deleted "${file.filename}"');
      } on Object catch (e) {
        if (e is! Exception && !isExpectedSshOperationError(e)) {
          rethrow;
        }
        _showSftpFailureSnackBar(
          message: e is SftpStatusError && e.code == SftpStatusCode.noSuchFile
              ? 'Item no longer exists. Refresh the folder and try again.'
              : file.attr.isDirectory
              ? 'Could not delete folder. Make sure it is empty and you have permission.'
              : 'Could not delete item. Check permissions and try again.',
          eventName: 'delete_failed',
          error: e,
        );
      }
    }
  }

  /// Downloads [file] from the current directory, or from an explicit
  /// [target] captured earlier so later navigation cannot redirect it.
  Future<void> _downloadFile(
    SftpName file, {
    ({SftpClient sftp, String remotePath})? target,
  }) async {
    final sftp = target?.sftp ?? _sftp;
    if (!mounted || sftp == null) {
      return;
    }

    final telemetryService = ref.read(telemetryServiceProvider);
    final remoteFileService = ref.read(remoteFileServiceProvider);
    final remotePath =
        target?.remotePath ?? joinRemotePath(_currentPath, file.filename);
    Directory? stagingDirectory;
    var keepStagedFile = false;
    final startedAt = DateTime.now();
    final sizeBytes = file.attr.size;
    unawaited(
      telemetryService.logSftpTransferStarted(
        direction: 'download',
        fileCount: 1,
        sizeBytes: sizeBytes,
      ),
    );
    try {
      stagingDirectory = await (await getTemporaryDirectory()).createTemp(
        'sftp-export-',
      );
      final localFile = File(
        path.join(stagingDirectory.path, path.basename(file.filename)),
      );
      await remoteFileService.downloadFile(
        sftp: sftp,
        remotePath: remotePath,
        localPath: localFile.path,
      );
      if (!mounted) {
        return;
      }
      final result = await _exportLocalFile(
        context,
        file: localFile,
        fileName: file.filename,
      );
      keepStagedFile = result == _LocalFileExport.shared;
      if (result == _LocalFileExport.cancelled) {
        return;
      }

      _showMessage('Downloaded "${file.filename}"');
      unawaited(
        telemetryService.logSftpTransferCompleted(
          direction: 'download',
          fileCount: 1,
          sizeBytes: sizeBytes,
          duration: DateTime.now().difference(startedAt),
        ),
      );
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      unawaited(
        telemetryService.logSftpTransferFailed(
          direction: 'download',
          fileCount: 1,
          sizeBytes: sizeBytes,
          duration: DateTime.now().difference(startedAt),
          failureCategory: _sftpTelemetryFailureCategory(e),
        ),
      );
      _showSftpFailureSnackBar(
        message: 'Download failed. Check the connection and try again.',
        eventName: 'download_failed',
        error: e,
      );
    } finally {
      if (!keepStagedFile && stagingDirectory != null) {
        try {
          await stagingDirectory.delete(recursive: true);
        } on FileSystemException {
          // Temporary storage may already have removed the staging directory.
        }
      }
    }
  }

  bool _uploadingShare = false;
  bool _reconnectingShare = false;
  String? _claimedUploadId;

  bool get _uploadSocketConnected {
    final id = _connectionId;
    if (id == null) return false;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final session = sessions.getSession(id);
    return session != null &&
        session.hostId == widget.hostId &&
        !session.isClosing &&
        sessions.getState(id) == SshConnectionState.connected;
  }

  /// Only the explicit Reconnect action can replace a lost SSH socket.
  /// Re-open the reviewed directory and leave Upload for another tap.
  Future<bool> _reconnectUpload(IncomingShareScope share, int request) async {
    final path = _currentPath;
    bool current() =>
        mounted &&
        request == _directoryRequest &&
        share.isCurrent?.call() != false;
    if (!_uploadSocketConnected) {
      final connect = share.connect;
      if (connect == null || _connectionAttempt != null || !current()) {
        return false;
      }
      final token = _connectionAttempt = SshConnectionCancellationToken(
        deferAutomaticForwarding: true,
      );
      try {
        final plan =
            ref.read(monetizationStateProvider).asData?.value ??
            ref.read(monetizationServiceProvider).currentState;
        final result = await connect(
          cancellationToken: token,
          forceNew: true,
          useHostThemeOverrides: plan.allowsFeature(
            MonetizationFeature.hostSpecificThemes,
          ),
        );
        if (!current() ||
            token.isCancelled ||
            !result.success ||
            result.connectionId == null) {
          return false;
        }
        _connectionId = result.connectionId;
        _sftp = null;
        if (!_uploadSocketConnected) return false;
      } on Object catch (error) {
        if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
        return false;
      } finally {
        if (identical(_connectionAttempt, token)) _connectionAttempt = null;
      }
    }
    final loaded = await _reconnectSftpAndLoadDirectory(
      path,
      request: request,
      showError: false,
      stillWanted: current,
    );
    // Do not offer Upload against a directory the new socket failed to list.
    if (!loaded && mounted && request == _directoryRequest) _sftp = null;
    return loaded;
  }

  // Keep retry feedback beside the action, scoped to one folder and choice.
  ({ShareDestination? target, int request, String message})? _shareError;
  AppLifecycleListener? _shareReceipt;

  Future<void> _uploadedShare(
    SftpClient sftp,
    String directory,
    ModalRoute<Object?>? route,
    int request,
  ) async {
    if (!mounted ||
        _sftp != sftp ||
        _currentPath != directory ||
        request != _directoryRequest) {
      return;
    }
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      _shareReceipt?.dispose();
      _shareReceipt = AppLifecycleListener(
        onResume: () {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _shareReceipt?.dispose();
            _shareReceipt = null;
            final auth = ref.read(authStateProvider);
            if (auth == AuthState.unlocked || auth == AuthState.notConfigured) {
              unawaited(_uploadedShare(sftp, directory, route, request));
            }
          });
          // Cleanup may have finished several frames before resume.
          WidgetsBinding.instance.ensureVisualUpdate();
        },
      );
      return;
    }
    if (route?.isCurrent == true || ModalRoute.isCurrentOf(context) == true) {
      _showMessage('File uploaded');
    }
    await _loadDirectory(directory);
  }

  IncomingShareScope? _uploadForHost(BuildContext context) {
    final share = IncomingShareScope.maybeOf(context);
    if (_isSelectionMode ||
        share?.destination?.upload != true ||
        share?.destination?.hostId != widget.hostId) {
      return null;
    }
    return share;
  }

  Widget? _sharedUpload(
    BuildContext source, {
    ModalRoute<Object?>? owner,
    bool blocked = false,
  }) {
    final share = _uploadForHost(source);
    if (share == null ||
        _selectionActive ||
        _movingFiles != null ||
        _batchRunning) {
      return null;
    }
    // Only an already usable folder can adopt a new warm share. A failed
    // or expired page must leave navigation to the new handoff.
    final id = share.shareId;
    if (id != null && id != widget.shareId && id != _claimedUploadId) {
      if (_sftp == null ||
          !_uploadSocketConnected ||
          _error != null ||
          _isLoading ||
          ModalRoute.isCurrentOf(source) != true) {
        return null;
      }
      _claimedUploadId = id;
    }
    if (_uploadingShare) {
      return const LinearProgressIndicator(
        semanticsLabel: 'Uploading shared file',
      );
    }
    // The directory and the split document pane have separate builders.
    // Keep the action in either pane current while the browser is idle.
    return Consumer(
      builder: (context, ref, _) {
        final id = _connectionId;
        if (id != null) {
          ref.watch(activeSessionsProvider.select((states) => states[id]));
        }
        return _uploadAction(source, share, owner: owner, blocked: blocked);
      },
    );
  }

  Widget _uploadAction(
    BuildContext source,
    IncomingShareScope share, {
    required ModalRoute<Object?>? owner,
    required bool blocked,
  }) {
    final error = _shareError;
    final request = _directoryRequest;
    final feedback =
        error != null &&
            error.target == share.destination &&
            error.request == request
        ? error.message
        : null;
    // An inactive timeout closes the channel. Reconnect only at the user's
    // request, without repeating the write or losing the timeout warning.
    final reconnect =
        !_isLoading &&
        _connectionId != null &&
        (_sftp == null || !_uploadSocketConnected);
    VoidCallback? action;
    if (!blocked && !_isLoading && !_reconnectingShare) {
      if (reconnect) {
        action = () async {
          if (_reconnectingShare ||
              request != _directoryRequest ||
              ModalRoute.isCurrentOf(source) != true ||
              share.isCurrent?.call() == false) {
            return;
          }
          setState(() => _reconnectingShare = true);
          _folderRevision.value++;
          try {
            final connected = await _reconnectUpload(share, request);
            if (!connected && mounted && request == _directoryRequest) {
              _shareError = (
                target: share.destination,
                request: request,
                message:
                    'Couldn’t reconnect. Check the connection and try again.',
              );
            }
          } finally {
            if (mounted) {
              setState(() => _reconnectingShare = false);
              _folderRevision.value++;
            }
          }
        };
      } else if (_sftp != null && _error == null) {
        action = () => unawaited(_confirmSharedUpload(source, share));
      }
    }
    return IncomingShareBar(
      share: share,
      ownerRoute: owner,
      feedback: feedback,
      label: reconnect ? 'Reconnect' : 'Upload here',
      onPressed: action,
    );
  }

  void _setUploadingShare(bool value) {
    setState(() => _uploadingShare = value);
    // A document route paints a separate snapshot of this directory.
    _folderRevision.value++;
  }

  Future<void> _confirmSharedUpload(
    BuildContext source,
    IncomingShareScope share,
  ) async {
    final file = share.item!.attachment!;
    final sftp = _sftp;
    final directory = _currentPath;
    if (sftp == null || _uploadingShare) return;
    final invalid = validateSftpUploadFileName(file.name);
    if (invalid != null) {
      _showMessage(invalid);
      return;
    }
    final path = joinRemotePath(directory, file.name);
    final displayPath = shareReviewLiteral(path);
    final connectionId = _connectionId;
    final session = connectionId == null
        ? null
        : ref.read(activeSessionsProvider.notifier).getSession(connectionId);
    if (session == null ||
        session.isClosing ||
        session.hostId != widget.hostId) {
      _showMessage('Reconnect before uploading this file.');
      return;
    }
    final config = session.config;
    final host = share.destination?.hostLabel ?? _hostLabel;
    final request = _directoryRequest;
    final reviewRoute = ModalRoute.of(source);
    final confirmed = await share.confirm(
      source,
      (context) => AlertDialog(
        scrollable: true,
        title: const Text('Upload shared file?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (host != null)
              Text(host, style: Theme.of(context).textTheme.titleMedium),
            ShareEndpoint(
              username: config.username,
              hostname: config.hostname,
              portNumber: config.port,
            ),
            const Divider(height: FluttyTheme.spacingLg),
            Text(
              displayPath,
              style: FluttyTheme.monoStyle.copyWith(
                color: Theme.of(context).colorScheme.onSurface,
              ),
              textDirection: TextDirection.ltr,
            ),
            const SizedBox(height: FluttyTheme.spacingMd),
            if (displayPath != path) ...[
              const Text(
                'Hidden characters use escapes. Backslashes are doubled.',
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
            ],
            const Text('Existing files won’t be replaced.'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Upload'),
          ),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        !source.mounted ||
        reviewRoute?.isCurrent != true ||
        request != _directoryRequest ||
        connectionId != _connectionId ||
        session.isClosing ||
        !_uploadSocketConnected ||
        !identical(
          session,
          ref.read(activeSessionsProvider.notifier).getSession(connectionId!),
        ) ||
        sftp != _sftp ||
        _selectionActive ||
        _movingFiles != null ||
        _batchRunning ||
        _currentPath != directory ||
        _uploadingShare ||
        share.isCurrent?.call() == false) {
      return;
    }
    _shareError = null;
    _setUploadingShare(true);
    try {
      Future<void> write() async {
        // This transfer owns its channel. A timeout must never retire a
        // browser client shared with an editor or another active upload.
        final opening = session.openStandaloneSftp();
        final SftpClient transfer;
        try {
          transfer = await withSftpOperationTimeout(opening);
        } on TimeoutException {
          session.discardSftpOpen(opening);
          rethrow;
        }
        Future<void>? cleanup;
        try {
          if (!mounted ||
              !source.mounted ||
              reviewRoute?.isCurrent != true ||
              request != _directoryRequest ||
              directory != _currentPath ||
              connectionId != _connectionId ||
              !_uploadSocketConnected ||
              session.isClosing ||
              share.isCurrent?.call() == false) {
            throw StateError('The shared upload was cancelled.');
          }
          await withSftpOperationTimeout(
            ref
                .read(remoteFileServiceProvider)
                .createFileBytes(
                  sftp: transfer,
                  remotePath: path,
                  bytes: file.bytes,
                  requireStaging: true,
                  onPublishedCleanup: (pending) => cleanup = pending,
                ),
            timeout: const Duration(minutes: 2),
          );
        } finally {
          void release() => session.discardSftpClient(transfer);
          if (cleanup case final pending?) {
            pending.whenComplete(release).ignore();
          } else {
            release();
          }
        }
      }

      final upload = share.upload;
      final showReceipt = upload != null
          ? await upload(write)
          : await write().then((_) => share.finish());
      if (showReceipt) {
        await _uploadedShare(sftp, directory, reviewRoute, request);
      }
    } on Object catch (error) {
      if (!mounted ||
          request != _directoryRequest ||
          connectionId != _connectionId ||
          directory != _currentPath) {
        return;
      }
      // A failure can arrive while suspended. Keep only a fixed message.
      // The bar checks the original destination and request when it returns.
      _shareError = (
        target: share.destination,
        request: request,
        message: switch (error) {
          TimeoutException() =>
            'Upload timed out. Check the folder before retrying.',
          RemoteFileRefusedException() =>
            'Can’t stage this file privately. Choose another folder.',
          RemoteFileAlreadyExistsException() =>
            'A file with that name already exists. Choose another folder.',
          _ => 'Upload failed. Check the connection and try again.',
        },
      );
    } finally {
      if (mounted) _setUploadingShare(false);
    }
  }

  Future<void> _showUploadDialog() async {
    if (_sftp == null || _batchRunning) {
      return;
    }

    final destinationDirectory = _currentPath;
    final telemetryService = ref.read(telemetryServiceProvider);
    final remoteFileService = ref.read(remoteFileServiceProvider);
    late final List<PlatformFile> result;
    try {
      result = await FilePicker.pickFiles();
    } on Exception catch (error) {
      DiagnosticsLogService.instance.warning(
        'sftp.upload',
        'picker_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open the file picker. Try again.'),
          ),
        );
      }
      return;
    }
    if (result.isEmpty) {
      return;
    }

    final selectedFiles = result;
    final unsafeUploads = selectedFiles
        .where((file) => validateSftpUploadFileName(file.name) != null)
        .toList();
    if (unsafeUploads.isNotEmpty) {
      unawaited(
        telemetryService.logSftpTransferFailed(
          direction: 'upload',
          fileCount: selectedFiles.length,
          sizeBytes: await selectedUploadSizeBytes(selectedFiles),
          duration: Duration.zero,
          failureCategory: 'invalid_name',
        ),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(resolveUnsafeSftpUploadNameMessage(unsafeUploads)),
          ),
        );
      }
      return;
    }

    final startedAt = DateTime.now();
    final sizeBytes = await selectedUploadSizeBytes(selectedFiles);
    if (!mounted || _sftp == null) {
      return;
    }
    final sftp = _sftp!;
    unawaited(
      telemetryService.logSftpTransferStarted(
        direction: 'upload',
        fileCount: selectedFiles.length,
        sizeBytes: sizeBytes,
      ),
    );
    final progress = SftpBatchProgress(
      verb: 'Uploading',
      total: selectedFiles.length,
    );
    _beginBatch(progress);
    final SftpBatchReport report;
    try {
      // A failure stops the batch: the rest usually fail the same way, and a
      // dropped connection would otherwise report every file separately.
      report = await runSftpBatch<PlatformFile>(
        items: selectedFiles,
        nameOf: (file) => file.name,
        progress: progress,
        stopOnFailure: true,
        stoppedDetail: 'Not uploaded',
        run: (file, index) async {
          int? totalBytes;
          try {
            totalBytes = await file.length();
          } on Exception {
            // Progress falls back to counting files.
          }
          progress.start(index, file.name, totalBytes: totalBytes);
          final remotePath = joinRemotePath(destinationDirectory, file.name);
          final existed = await _remoteEntryExists(sftp, remotePath);
          progress.throwIfCancelled();
          // Once a replacement starts, finish publishing it before stopping
          // the batch. The service owns the staged file and its cleanup.
          if (existed) progress.finishCurrentItem();
          try {
            await remoteFileService.uploadStream(
              sftp: sftp,
              remotePath: remotePath,
              stream: file.readAsByteStream(),
              onProgress: (uploadedBytes) {
                // A file whose last byte is written is kept even when Cancel
                // arrives as it finishes.
                if (!existed &&
                    (totalBytes == null || uploadedBytes < totalBytes)) {
                  progress.throwIfCancelled();
                }
                progress.updateBytes(uploadedBytes);
              },
            );
          } on Object catch (error) {
            if (!existed || !progress.cancelRequested) rethrow;
            // A failed publish still needs to be reported after Cancel.
            throw SftpBatchItemFailure(describeSftpBatchError(error));
          }
        },
      );
    } finally {
      _endBatch(progress);
    }
    final uploadedFileCount = report.doneCount;
    if (report.cancelled || report.firstError != null) {
      final error = report.firstError;
      unawaited(
        telemetryService.logSftpTransferFailed(
          direction: 'upload',
          fileCount: selectedFiles.length,
          sizeBytes: sizeBytes,
          duration: DateTime.now().difference(startedAt),
          failureCategory: error == null
              ? 'cancelled'
              : _sftpTelemetryFailureCategory(error),
        ),
      );
      if (uploadedFileCount > 0 && mounted) {
        await _loadDirectory(_currentPath);
      }
      if (error == null) {
        _reportBatch(
          report,
          title: 'Upload results',
          pastVerb: 'Uploaded',
          message: uploadedFileCount == 0
              ? 'Upload cancelled'
              : 'Upload cancelled. Uploaded $uploadedFileCount of '
                    '${selectedFiles.length} files.',
        );
        return;
      }
      DiagnosticsLogService.instance.warning(
        'sftp',
        'upload_failed',
        fields: {'errorType': error.runtimeType},
      );
      _showUploadFailure(
        report,
        uploadedFileCount == 0
            ? 'Upload failed. Check the connection and try again.'
            : 'Uploaded $uploadedFileCount of ${selectedFiles.length} files. '
                  'Upload failed. Check the connection and try again.',
      );
      return;
    }
    if (mounted) {
      await _loadDirectory(_currentPath);
      if (mounted) {
        final message = selectedFiles.length == 1
            ? 'Uploaded "${selectedFiles.single.name}"'
            : 'Uploaded ${selectedFiles.length} files';
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    }
    unawaited(
      telemetryService.logSftpTransferCompleted(
        direction: 'upload',
        fileCount: selectedFiles.length,
        sizeBytes: sizeBytes,
        duration: DateTime.now().difference(startedAt),
      ),
    );
  }

  /// Shows an upload failure with a way to see which files made it.
  void _showUploadFailure(SftpBatchReport report, String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: report.results.length > 1
            ? _batchDetailsAction('Upload results', report)
            : null,
      ),
    );
  }

  Future<void> _copyRemotePath(SftpName file) async {
    final remotePath = joinRemotePath(_currentPath, file.filename);
    try {
      await Clipboard.setData(
        ClipboardData(
          text: buildSftpCopyPathClipboardText(
            directory: _currentPath,
            filename: file.filename,
          ),
        ),
      );
    } on Exception catch (error) {
      _showSftpFailureSnackBar(
        message: 'Could not copy the path. Try again.',
        eventName: 'copy_path_failed',
        error: error,
      );
      return;
    }
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(sftpCopyPathSnackBarMessage(remotePath))),
    );
  }

  Future<Uint8List> _readFileBytes(String remotePath, int length) async {
    final file = await _sftp!.open(remotePath);
    try {
      return await file.readBytes(length: length);
    } finally {
      await file.close();
    }
  }

  // Ordinary opens respect the default. Explicit Edit and Preview actions
  // bypass it, as do new files and requests that specify openInEditor.
  Future<void> _openTextFile(
    SftpName file, {
    required String directory,
    String? fragment,
  }) async {
    if (!canPreviewSftpHtml(file.filename)) {
      await _editTextFile(file, directory: directory);
      return;
    }
    final request = _directoryRequest;
    var preview = false;
    try {
      preview = await ref
          .read(sftpPreviewHtmlByDefaultNotifierProvider.notifier)
          .initializedValue();
    } on Exception {
      // A failed preference read must not opt the user into running scripts.
    }
    if (!mounted || request != _directoryRequest) return;
    if (preview) {
      await _openHtmlFile(file, directory: directory, fragment: fragment);
      return;
    }
    await _editTextFile(
      file,
      directory: directory,
      onTooLarge: () async {
        if (!mounted || request != _directoryRequest) return;
        await _openHtmlFile(
          file,
          directory: directory,
          fragment: fragment,
          confirm: true,
        );
      },
      previewBuilder: fragment == null
          ? null
          : _htmlPreviewBuilder(
              joinRemotePath(directory, file.filename),
              fragment: fragment,
            ),
    );
  }

  Future<void> _openHtmlFile(
    SftpName file, {
    String? directory,
    String? fragment,
    bool confirm = false,
  }) async {
    final sftp = _sftp;
    if (sftp == null) return;
    if ((file.attr.size ?? 0) > maxSftpHtmlPreviewBytes) {
      _showMessage(
        'HTML file is too large to preview here '
        '(max ${maxSftpHtmlPreviewBytes ~/ (1024 * 1024)} MB). '
        'Download it to open elsewhere.',
      );
      return;
    }
    if (confirm) {
      final request = _directoryRequest;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Preview HTML?'),
          content: SingleChildScrollView(
            child: Text(
              '${file.filename} is too large to edit here. '
              'Previewing it runs local JavaScript from this host.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Preview HTML'),
            ),
          ],
        ),
      );
      if (!mounted || request != _directoryRequest || accepted != true) return;
    }
    final siteRoot = directory ?? _currentPath;
    final remotePath = joinRemotePath(siteRoot, file.filename);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (context) => RemoteHtmlPreview(
          sftp: sftp,
          remotePath: remotePath,
          fragment: fragment,
          edit: (target) => _editTextFile(
            SftpName(
              filename: path.posix.basename(target),
              longname: '',
              attr: SftpFileAttrs(),
            ),
            directory: parentSftpPath(target),
            previewBuilder: _htmlPreviewBuilder(target, siteRoot: siteRoot),
          ),
        ),
      ),
    );
  }

  RemoteEditorPreviewBuilder? _htmlPreviewBuilder(
    String remotePath, {
    String? siteRoot,
    String? fragment,
  }) {
    final sftp = _sftp;
    if (sftp == null || !canPreviewSftpHtml(remotePath)) return null;
    return (context, text) => RemoteHtmlPreview.editor(
      key: ObjectKey(text),
      sftp: sftp,
      remotePath: remotePath,
      draft: text,
      siteRoot: siteRoot,
      fragment: fragment,
    );
  }

  Future<void> _previewImageFile(SftpName file, {String? directory}) async {
    if (_sftp == null) {
      return;
    }

    final preflightMessage = resolveSftpImagePreviewBlockMessage(
      byteCount: file.attr.size ?? 0,
    );
    if (preflightMessage != null) {
      _showMessage(preflightMessage);
      return;
    }

    final remotePath = joinRemotePath(directory ?? _currentPath, file.filename);
    try {
      final bytes = await _readFileBytes(remotePath, maxSftpPreviewBytes + 1);

      final loadedMessage = resolveSftpImagePreviewBlockMessage(
        byteCount: bytes.length,
      );
      if (loadedMessage != null) {
        _showMessage(loadedMessage);
        return;
      }

      final isSvg = isSvgFileName(file.filename);
      // A small file can declare a bitmap too big to decode in one piece.
      final pixelSize = isSvg ? null : await readEncodedImageSize(bytes);
      final decodeSize = pixelSize == null
          ? null
          : boundedImageDecodeSize(pixelSize);
      if (pixelSize != null && decodeSize == null) {
        _showMessage('Image is too large to preview here');
        return;
      }

      if (!mounted) {
        return;
      }

      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (context) => _RemoteImageViewerScreen(
            remotePath: remotePath,
            bytes: bytes,
            isSvg: isSvg,
            decodeSize: decodeSize,
          ),
        ),
      );
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      if (!mounted) {
        return;
      }
      _showSftpFailureSnackBar(
        message: 'Preview failed. Download the file to open it locally.',
        eventName: 'preview_failed',
        error: e,
      );
    }
  }

  Future<void> _previewVideoFile(SftpName file, {String? directory}) async {
    final sftp = _sftp;
    if (sftp == null) {
      return;
    }

    final remotePath = joinRemotePath(directory ?? _currentPath, file.filename);
    final downloadTarget = (sftp: sftp, remotePath: remotePath);
    final knownSize = file.attr.size;
    if (!isRemoteVideoPreviewSizeAllowed(knownSize)) {
      _showVideoPreviewFallbackSnackBar(
        file,
        downloadTarget,
        remoteVideoPreviewTooLargeMessage(sizeBytes: knownSize),
      );
      return;
    }

    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (context) => _RemoteVideoViewerScreen(
          fileName: file.filename,
          remotePath: remotePath,
          sizeBytes: knownSize ?? 0,
          modifiedAt: file.attr.modifyTime == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  file.attr.modifyTime! * 1000,
                ),
          mimeType: remoteVideoMimeTypeForFileName(file.filename),
          openSource: (failure) => _openVideoStream(file, remotePath, failure),
          openSftp: _sftpForVideo,
          // Trying again may have replaced the client that opened the video.
          onDownload: () => unawaited(
            _downloadFile(
              file,
              target: (sftp: _sftp ?? sftp, remotePath: remotePath),
            ),
          ),
        ),
      ),
    );
    // Nobody waits for it any more.
    _videoConnectionAttempt?.cancel();
  }

  void _showVideoPreviewFallbackSnackBar(
    SftpName file,
    ({SftpClient sftp, String remotePath}) target,
    String message,
  ) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: SnackBarAction(
          label: 'Download',
          onPressed: () => unawaited(_downloadFile(file, target: target)),
        ),
      ),
    );
  }

  Future<RemoteVideoSource> _openVideoStream(
    SftpName file,
    String remotePath,
    Object? failure,
  ) async {
    final sftp = await _sftpForVideo(failure);
    final tempDirectory = await getTemporaryDirectory();
    return SftpVideoStream.open(
      sftp: sftp,
      remotePath: remotePath,
      localFile: File(
        path.join(
          tempDirectory.path,
          _videoPreviewCacheDirectoryName,
          '${DateTime.now().toUtc().microsecondsSinceEpoch}-'
          '${_sanitizeVideoCacheFileName(file.filename)}',
        ),
      ),
      maxBytes: maxRemoteVideoPreviewBytes,
      mimeType: remoteVideoMimeTypeForFileName(file.filename),
    );
  }

  /// The client that the last video preview reads through.
  SftpClient? _videoSftp;

  /// The browser's SFTP client, or a new one in its place when it has closed
  /// or [failure] says that it stopped answering. Connects again when SSH
  /// itself is gone.
  Future<SftpClient> _sftpForVideo(Object? failure) async {
    final current = _sftp;
    final connectionId = _connectionId ?? widget.connectionId;
    var session = connectionId == null
        ? null
        : ref.read(activeSessionsProvider.notifier).getSession(connectionId);
    if (current != null &&
        session != null &&
        !SftpClient.isClientClosed(current) &&
        // The browser may have replaced the client that failed.
        (failure == null ||
            !identical(current, _videoSftp) ||
            !_shouldReconnectSftpAfterDirectoryError(failure))) {
      return _videoSftp = current;
    }
    if (session == null) {
      session = await _connectForVideo();
    } else {
      session.discardSftpClient(current);
    }
    final sftp = await _openSftpClient(session);
    if (mounted && identical(_sftp, current)) setState(() => _sftp = sftp);
    return _videoSftp = sftp;
  }

  /// Replaces a lost SSH connection, or takes the one that something else,
  /// such as the terminal, has made since.
  Future<SshSession> _connectForVideo() async {
    const notConnected = SocketException('Not connected');
    final share = IncomingShareScope.forHost(
      context,
      widget.hostId,
      upload: true,
      shareId: _claimedUploadId ?? widget.shareId,
    );
    // Only its own Reconnect may replace the connection of a shared upload.
    if (share != null) throw notConnected;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final plan =
        ref.read(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final token = _videoConnectionAttempt = SshConnectionCancellationToken();
    try {
      final result = await sessions.connect(
        widget.hostId,
        cancellationToken: token,
        useHostThemeOverrides: plan.allowsFeature(
          MonetizationFeature.hostSpecificThemes,
        ),
      );
      final connectionId = result.connectionId;
      final session = result.success && connectionId != null
          ? sessions.getSession(connectionId)
          : null;
      if (!mounted || token.isCancelled || session == null) throw notConnected;
      _connectionId = connectionId;
      await sessions.syncBackgroundStatus();
      return session;
    } finally {
      if (identical(_videoConnectionAttempt, token)) {
        _videoConnectionAttempt = null;
      }
    }
  }

  String _sanitizeVideoCacheFileName(String filename) {
    final sanitized = path.posix
        .basename(filename)
        .replaceAll(RegExp('[^A-Za-z0-9._-]+'), '-')
        .replaceAll(RegExp('-+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return sanitized.isEmpty ? 'video' : sanitized;
  }

  /// Opens a brand-new remote text file named [fileName] in the editor and
  /// returns whether it was saved.
  Future<bool> _createAndEditTextFile(
    String fileName, {
    String? directory,
  }) async {
    if (_sftp == null || _batchRunning) {
      return false;
    }
    directory ??= _currentPath;
    final remotePath = joinRemotePath(directory, fileName);
    final editSession = RemoteFileEditSession(
      remotePath: remotePath,
      service: ref.read(remoteFileServiceProvider),
    )..acceptNewFile();
    return _openRemoteTextEditor(
      fileName: fileName,
      directory: directory,
      remotePath: remotePath,
      initialText: '',
      initialByteLength: 0,
      editSession: editSession,
      isNewFile: true,
    );
  }

  /// Opens [file] in the editor and returns whether it saved, over the
  /// file or as a copy. [directory] defaults to the browser's folder.
  Future<bool> _editTextFile(
    SftpName file, {
    String? directory,
    RemoteEditorPreviewBuilder? previewBuilder,
    Future<void> Function()? onTooLarge,
  }) async {
    if (_sftp == null) {
      return false;
    }

    // Saving could collide with a running batch, whether opened from the
    // browser, a document link, or the preview's Edit source action.
    if (_batchProgress case final progress?) {
      _showMessage(
        'Files open for editing once ${progress.verb.toLowerCase()} '
        'finishes.',
      );
      return false;
    }
    final preflightMessage = resolveSftpTextEditBlockMessage(
      byteCount: file.attr.size ?? 0,
    );
    if (preflightMessage != null) {
      if (onTooLarge != null) {
        await onTooLarge();
      } else {
        _showMessage(preflightMessage);
      }
      return false;
    }

    directory ??= _currentPath;
    final remotePath = joinRemotePath(directory, file.filename);
    final editSession = RemoteFileEditSession(
      remotePath: remotePath,
      service: ref.read(remoteFileServiceProvider),
    );
    try {
      final snapshot = await editSession.read(
        _sftp!,
        maxBytes: maxSftpEditableBytes + 1,
      );
      final bytes = snapshot.bytes;

      final loadedMessage = resolveSftpTextEditBlockMessage(
        byteCount: bytes.length,
        loadedBytes: bytes,
      );
      if (loadedMessage != null) {
        if (onTooLarge != null && bytes.length > maxSftpEditableBytes) {
          await onTooLarge();
        } else {
          _showMessage(loadedMessage);
        }
        return false;
      }
      editSession.accept(snapshot);

      return await _openRemoteTextEditor(
        previewBuilder: previewBuilder,
        fileName: file.filename,
        directory: directory,
        remotePath: remotePath,
        initialText: utf8.decode(bytes),
        initialByteLength: bytes.length,
        editSession: editSession,
        isNewFile: false,
      );
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      _showSftpFailureSnackBar(
        message: 'Could not save changes. Check permissions and try again.',
        eventName: 'edit_failed',
        error: e,
      );
      return false;
    }
  }

  Future<bool> _openRemoteTextEditor({
    required String fileName,
    required String directory,
    required String remotePath,
    required String initialText,
    required int initialByteLength,
    required RemoteFileEditSession editSession,
    required bool isNewFile,
    RemoteEditorPreviewBuilder? previewBuilder,
  }) async =>
      (await _openRemoteTextEditorWithMessage(
        previewBuilder: previewBuilder,
        fileName: fileName,
        directory: directory,
        remotePath: remotePath,
        initialText: initialText,
        initialByteLength: initialByteLength,
        editSession: editSession,
        isNewFile: isNewFile,
      )) !=
      null;

  Future<String?> _openRemoteTextEditorWithMessage({
    required String fileName,
    required String directory,
    required String remotePath,
    required String initialText,
    required int initialByteLength,
    required RemoteFileEditSession editSession,
    required bool isNewFile,
    RemoteEditorPreviewBuilder? previewBuilder,
    bool ensureParentDirectoryBeforeSave = false,
    bool showSavedMessage = true,
    bool refreshDirectoryAfterSave = true,
  }) async {
    try {
      final detectedLanguage = detectLanguageFromFilename(fileName);
      final useHighlighting =
          detectedLanguage != null &&
          initialByteLength <= syntaxHighlightSizeLimit;

      if (!mounted) {
        return null;
      }
      final brightness = Theme.of(context).brightness;

      final host = await ref
          .read(hostRepositoryProvider)
          .getById(widget.hostId);
      final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
      final preferredConnectionId =
          widget.connectionId ??
          sessionsNotifier.getPreferredConnectionForHost(widget.hostId);
      final session = preferredConnectionId == null
          ? null
          : sessionsNotifier.getSession(preferredConnectionId);
      final monetizationState =
          ref.read(monetizationStateProvider).asData?.value ??
          ref.read(monetizationServiceProvider).currentState;
      final useHostThemeOverrides = monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      );
      final terminalThemeSettings = ref.read(terminalThemeSettingsProvider);
      final terminalThemesAsync = ref.read(allTerminalThemesProvider);
      final terminalThemes =
          terminalThemesAsync.asData?.value ?? TerminalThemes.all;
      final editorTheme = resolveConnectionPreviewTheme(
        brightness: brightness,
        themeSettings: terminalThemeSettings,
        availableThemes: terminalThemes,
        availableThemesLoaded: terminalThemesAsync.hasValue,
        connectionLightThemeId: session?.terminalThemeLightId,
        connectionDarkThemeId: session?.terminalThemeDarkId,
        lightThemeId: useHostThemeOverrides ? host?.terminalThemeLightId : null,
        darkThemeId: useHostThemeOverrides ? host?.terminalThemeDarkId : null,
      );
      final defaultFontFamily = ref.read(fontFamilyNotifierProvider);
      final defaultFontSize = ref.read(fontSizeNotifierProvider);
      final fontFamily = host?.terminalFontFamily ?? defaultFontFamily;
      final initialFontSize = session?.terminalFontSize ?? defaultFontSize;

      final TextEditingController controller;
      if (useHighlighting) {
        final syntaxTheme = buildSyntaxThemeFromTerminal(editorTheme);
        controller = SyntaxHighlightController(
          text: initialText,
          language: detectedLanguage,
          theme: syntaxTheme,
        );
      } else {
        controller = TextEditingController(text: initialText);
      }

      if (!mounted) {
        controller.dispose();
        return null;
      }
      Future<void> prepareParentDir(SftpClient sftp) async {
        if (ensureParentDirectoryBeforeSave) {
          await _ensureRemoteDirectoryExists(sftp, directory);
        }
      }

      // Folder links in the editor's preview check this: leaving the editor
      // to open a folder would skip its unsaved-changes guard.
      _openEditorCount++;
      final markdownPreview = _markdownPreviewBuilder(remotePath);
      if (markdownPreview != null) {
        _markdownSessionCount++;
      }
      final result = await _showDocument(
        directory: directory,
        fileName: fileName,
        document: RemoteTextEditorScreen(
          fileName: fileName,
          filePath: remotePath,
          isNewFile: isNewFile,
          controller: controller,
          onSave: (text) async {
            final sftp = _requireSftp();
            await prepareParentDir(sftp);
            await editSession.save(sftp, utf8.encode(text));
          },
          conflictHandler: RemoteEditorConflictHandler(
            checkForChanges: () => editSession.checkForChanges(_requireSftp()),
            overwrite: (text) async {
              final sftp = _requireSftp();
              await prepareParentDir(sftp);
              await editSession.save(sftp, utf8.encode(text), force: true);
            },
            recreate: (text) async {
              final sftp = _requireSftp();
              await prepareParentDir(sftp);
              await editSession.recreate(sftp, utf8.encode(text));
            },
            reload: () => _reloadEditedFile(editSession),
            saveCopy: (text) async {
              final sftp = _requireSftp();
              await prepareParentDir(sftp);
              return path.posix.basename(
                await editSession.saveCopy(sftp, utf8.encode(text)),
              );
            },
          ),
          terminalTheme: editorTheme,
          fontFamily: fontFamily,
          initialFontSize: initialFontSize,
          previewBuilder:
              previewBuilder ??
              markdownPreview ??
              _htmlPreviewBuilder(remotePath),
        ),
      );
      _openEditorCount--;
      if (markdownPreview != null) {
        _endMarkdownSession();
      }
      controller.dispose();
      if (result != true && result is! RemoteEditorSavedCopy) {
        return null;
      }

      if (refreshDirectoryAfterSave) {
        if (directory == _currentPath) {
          await _loadDirectory(_currentPath);
        }
        if (mounted && directory == _currentPath) {
          if (result is RemoteEditorSavedCopy) {
            // Highlighting keeps the copy in view even when the filter or the
            // hidden-file setting would leave it out.
            _highlightFile(directory, result.fileName);
          } else if (isNewFile) {
            // Highlighting keeps a newly created file in view even when a
            // filter or hidden-file setting would otherwise hide it.
            _highlightFile(directory, fileName);
          }
        }
      }
      final savedMessage = result is RemoteEditorSavedCopy
          ? 'Saved your edits as "${result.fileName}"'
          : isNewFile
          ? sftpCreatedFileSnackBarMessage(fileName)
          : 'Saved "$fileName"';
      if (showSavedMessage) {
        _showMessage(savedMessage);
      }
      return savedMessage;
    } on Object catch (e) {
      if (e is! Exception && !isExpectedSshOperationError(e)) {
        rethrow;
      }
      _showSftpFailureSnackBar(
        message: 'Could not save changes. Check permissions and try again.',
        eventName: 'edit_failed',
        error: e,
      );
      return null;
    }
  }

  /// The open SFTP client, or a connection error the editor reports as such
  /// when the browser lost it while the editor was open.
  SftpClient _requireSftp() =>
      // ignore: only_throw_errors, dartssh2 models SSH errors as interfaces.
      _sftp ?? (throw SSHStateError('SFTP session is closed'));

  Future<String> _reloadEditedFile(RemoteFileEditSession editSession) async {
    final snapshot = await editSession.read(
      _requireSftp(),
      maxBytes: maxSftpEditableBytes + 1,
    );
    final blockedMessage = resolveSftpTextEditBlockMessage(
      byteCount: snapshot.bytes.length,
      loadedBytes: snapshot.bytes,
    );
    if (blockedMessage != null) {
      throw RemoteEditorReloadBlockedException(blockedMessage);
    }
    editSession.accept(snapshot);
    return utf8.decode(snapshot.bytes);
  }

  void _showSftpFailureSnackBar({
    required String message,
    required String eventName,
    required Object error,
  }) {
    DiagnosticsLogService.instance.warning(
      'sftp',
      eventName,
      fields: {'errorType': error.runtimeType},
    );
    _showMessage(message);
  }
}

class _SftpNameDialog extends StatefulWidget {
  const _SftpNameDialog({
    required this.title,
    required this.labelText,
    required this.confirmLabel,
    this.initialValue = '',
    this.helperText,
    this.validator,
  });

  final String title;
  final String labelText;
  final String confirmLabel;
  final String initialValue;
  final String? helperText;
  final String? Function(String value)? validator;

  @override
  State<_SftpNameDialog> createState() => _SftpNameDialogState();
}

class _SftpNameDialogState extends State<_SftpNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final validator = widget.validator;
    if (validator == null) {
      return _buildDialog(context, errorText: null, canSubmit: true);
    }
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final validationMessage = validator(value.text);
        return _buildDialog(
          context,
          errorText: value.text.isEmpty ? null : validationMessage,
          canSubmit: validationMessage == null,
        );
      },
    );
  }

  Widget _buildDialog(
    BuildContext context, {
    required String? errorText,
    required bool canSubmit,
  }) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _controller,
      autofocus: true,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        labelText: widget.labelText,
        helperText: widget.helperText,
        errorText: errorText,
      ),
      onSubmitted: canSubmit ? _submit : null,
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: canSubmit ? () => _submit(_controller.text) : null,
        child: Text(widget.confirmLabel),
      ),
    ],
  );

  void _submit(String value) {
    final trimmed = value.trim();
    final validator = widget.validator;
    if (validator != null) {
      if (validator(trimmed) != null) {
        return;
      }
    } else if (trimmed.isEmpty) {
      return;
    }
    Navigator.pop(context, trimmed);
  }
}

class _HiddenItemsFooter extends StatelessWidget {
  const _HiddenItemsFooter({
    required this.hiddenCount,
    required this.onShowHidden,
  });

  final int hiddenCount;
  final VoidCallback onShowHidden;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.color ?? scheme.onSurfaceVariant;
    final noun = hiddenCount == 1 ? 'hidden item' : 'hidden items';
    return InkWell(
      onTap: onShowHidden,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            children: [
              Icon(Icons.visibility_off_outlined, size: 15, color: muted),
              Text.rich(
                TextSpan(
                  text: '$hiddenCount $noun · ',
                  children: const [
                    TextSpan(
                      text: 'Show hidden files',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ],
                ),
                textAlign: TextAlign.center,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  color: muted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FileListTile extends StatelessWidget {
  const _FileListTile({
    required this.file,
    required this.onTap,
    this.highlightQuery = '',
    this.onLongPress,
    this.onShowOptions,
    this.isHighlighted = false,
    this.disabledReason,
    this.trailingIcon,
    this.trailingTooltip,
    this.semanticsLabel,
    this.semanticsHint,
  });

  final SftpName file;
  final String highlightQuery;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onShowOptions;
  final bool isHighlighted;
  final String? disabledReason;
  final IconData? trailingIcon;
  final String? trailingTooltip;
  final String? semanticsLabel;
  final String? semanticsHint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDirectory = file.attr.isDirectory;
    final isDisabled = disabledReason != null;
    final iconColor = isHighlighted
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurfaceVariant;
    final trailingIconColor = isHighlighted
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurfaceVariant;
    final sizeLabel = Text(
      formatRemoteFileSize(file.attr.size ?? 0),
      style: FluttyTheme.monoStyle.copyWith(
        fontSize: 12,
        color: trailingIconColor,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final subtitle = isDirectory
        ? null
        : !isDisabled
        ? sizeLabel
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (file.attr.size != null) sizeLabel,
              Text(
                disabledReason!,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  color: isHighlighted
                      ? theme.colorScheme.onPrimaryContainer
                      : theme.colorScheme.error,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          );

    Widget? trailingIconWidget;
    if (trailingIcon != null) {
      trailingIconWidget = Icon(
        trailingIcon,
        size: 20,
        color: trailingIconColor,
      );
      if (trailingTooltip != null) {
        trailingIconWidget = Tooltip(
          message: trailingTooltip,
          child: trailingIconWidget,
        );
      }
    }
    final filenameStyle = isHighlighted
        ? FluttyTheme.monoStyle.copyWith(
            fontSize: 14,
            color: theme.colorScheme.onPrimaryContainer,
            fontWeight: FontWeight.w600,
          )
        : FluttyTheme.monoStyle.copyWith(
            fontSize: 14,
            color: isDisabled
                ? theme.colorScheme.onSurface.withAlpha(170)
                : theme.colorScheme.onSurface,
          );
    final matchColors = resolveSftpTintedAccentColors(
      theme,
      baseSurface: theme.scaffoldBackgroundColor,
      darkAlpha: 0.42,
      lightAlpha: 0.18,
    );
    final matchStyle = filenameStyle.copyWith(
      fontWeight: FontWeight.w700,
      color: isHighlighted
          ? theme.colorScheme.onPrimaryContainer
          : matchColors.foreground,
      backgroundColor: isHighlighted
          ? theme.colorScheme.onPrimaryContainer.withValues(alpha: 0.22)
          : matchColors.background,
    );
    final Widget titleWidget = highlightQuery.isEmpty
        ? Text(
            file.filename,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: filenameStyle,
          )
        : Text.rich(
            TextSpan(
              children: buildHighlightedSftpFilenameSpans(
                filename: file.filename,
                query: highlightQuery,
                baseStyle: filenameStyle,
                matchStyle: matchStyle,
              ),
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            semanticsLabel: file.filename,
          );
    final showInlineSize =
        !isDirectory &&
        !isDisabled &&
        trailingIcon == null &&
        MediaQuery.sizeOf(context).width >= 360 &&
        MediaQuery.textScalerOf(context).scale(14) <= 18;
    final tile = ListTile(
      contentPadding: EdgeInsetsDirectional.only(
        start: onShowOptions != null ? 16 : 10,
        end: onShowOptions != null ? 6 : 10,
      ),
      minVerticalPadding: 4,
      minLeadingWidth: 24,
      horizontalTitleGap: 12,
      minTileHeight: 52,
      tileColor: isHighlighted ? theme.colorScheme.primaryContainer : null,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      leading: Icon(
        resolveSftpFileIcon(isDirectory: isDirectory, filename: file.filename),
        color: iconColor,
      ),
      title: titleWidget,
      subtitle: showInlineSize ? null : subtitle,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showInlineSize)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 6),
              child: sizeLabel,
            ),
          if (isDirectory && onShowOptions == null)
            Icon(Icons.chevron_right, size: 20, color: trailingIconColor),
          ?trailingIconWidget,
          if (onShowOptions != null)
            IconButton(
              onPressed: onShowOptions,
              icon: const Icon(Icons.more_horiz),
              color: trailingIconColor,
              tooltip: 'More actions for ${file.filename}',
            ),
        ],
      ),
      onTap: onTap,
      onLongPress: onLongPress,
    );

    if (semanticsLabel == null && semanticsHint == null) {
      return tile;
    }

    return Semantics(
      button: true,
      selected: isHighlighted,
      label: semanticsLabel,
      hint: semanticsHint,
      child: ExcludeSemantics(child: tile),
    );
  }
}

class _RemoteFileSelectionBar extends StatelessWidget {
  const _RemoteFileSelectionBar({
    required this.selectedCount,
    required this.summaryText,
    required this.onCancel,
    required this.onConfirm,
  });

  final int selectedCount;
  final String summaryText;
  final VoidCallback onCancel;
  final VoidCallback? onConfirm;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final isWide = mediaQuery.size.width >= 720;
    final confirmLabel = selectedCount == 0
        ? 'Select'
        : selectedCount == 1
        ? 'Select 1 file'
        : 'Select $selectedCount files';

    final cancelButton = OutlinedButton.icon(
      onPressed: onCancel,
      icon: const Icon(Icons.close),
      label: const Text('Cancel'),
    );
    final confirmButton = FilledButton.icon(
      onPressed: onConfirm,
      icon: const Icon(Icons.check),
      label: Text(confirmLabel),
    );
    final buttons = Row(
      mainAxisSize: isWide ? MainAxisSize.min : MainAxisSize.max,
      children: [
        if (isWide) cancelButton else Expanded(child: cancelButton),
        const SizedBox(width: 12),
        if (isWide) confirmButton else Expanded(child: confirmButton),
      ],
    );
    final summary = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'remote file selection',
          style: FluttyTheme.displayMono(
            fontSize: 16,
            color: theme.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          summaryText,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
    final content = isWide
        ? Row(
            children: [
              Expanded(child: summary),
              const SizedBox(width: 16),
              buttons,
            ],
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [summary, const SizedBox(height: 12), buttons],
          );

    return Material(
      color: theme.colorScheme.surfaceContainerHighest,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
        padding: EdgeInsets.only(bottom: mediaQuery.viewInsets.bottom),
        child: SafeArea(
          top: false,
          child: Align(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: content,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        SizedBox(
          width: 80,
          child: Text(label, style: Theme.of(context).textTheme.bodySmall),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value,
            style: FluttyTheme.monoStyle.copyWith(
              color: Theme.of(context).colorScheme.onSurface,
            ),
          ),
        ),
      ],
    ),
  );
}

class _RemoteVideoDownloadProgress {
  const _RemoteVideoDownloadProgress({
    required this.remotePath,
    required this.downloadedBytes,
    required this.totalBytes,
  });

  final String remotePath;
  final int downloadedBytes;
  final int totalBytes;

  double? get fraction =>
      totalBytes <= 0 ? null : (downloadedBytes / totalBytes).clamp(0.0, 1.0);

  _RemoteVideoDownloadProgress copyWith({int? downloadedBytes}) =>
      _RemoteVideoDownloadProgress(
        remotePath: remotePath,
        downloadedBytes: downloadedBytes ?? this.downloadedBytes,
        totalBytes: totalBytes,
      );
}

/// A video that is already on this device, for tests of the preview.
class _LocalVideoSource implements RemoteVideoSource {
  _LocalVideoSource(this.localFile);

  @override
  final File localFile;

  @override
  Uri get uri => localFile.uri;

  @override
  int get sizeBytes => 0;

  @override
  ValueListenable<Object?> get failure => const AlwaysStoppedAnimation(null);

  @override
  bool get isComplete => true;

  @override
  Future<File> complete({
    void Function(int bytes)? onProgress,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async => localFile;

  @override
  bool keepsUp({required double from, required Duration remaining}) => true;

  @override
  Future<void> loadAhead({
    required double from,
    required Duration remaining,
  }) async {}

  @override
  void stopLoadingAhead() {}

  @override
  Future<bool> isServing() async => true;

  @override
  Future<void> restart() async {}

  @override
  Future<void> reconnect(SftpClient sftp) async {}

  @override
  Future<void> close() async {}
}

Future<void> _deleteCachedRemoteVideoFile(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Best-effort cleanup; temp storage may already have removed the file.
  }
}

/// Shows how much of the video has arrived until [download] settles, and
/// closes then. The dialog's result is whether the user cancelled.
class _RemoteVideoDownloadDialog extends StatefulWidget {
  const _RemoteVideoDownloadDialog({
    required this.fileName,
    required this.progressListenable,
    required this.download,
  });

  final String fileName;
  final ValueListenable<_RemoteVideoDownloadProgress> progressListenable;
  final Future<void> download;

  @override
  State<_RemoteVideoDownloadDialog> createState() =>
      _RemoteVideoDownloadDialogState();
}

class _RemoteVideoDownloadDialogState
    extends State<_RemoteVideoDownloadDialog> {
  void _complete({bool cancelled = false}) {
    final route = mounted ? ModalRoute.of<bool>(context) : null;
    // Back has already closed a dialog that is still fading out.
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      Navigator.of(context).pop(cancelled);
    } else {
      // Another prompt stands in front of it.
      Navigator.of(context).removeRoute(route, cancelled);
    }
  }

  @override
  void initState() {
    super.initState();
    widget.download.then<void>(
      (_) => _complete(),
      onError: (Object _, StackTrace _) => _complete(),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Downloading video'),
    content: ValueListenableBuilder<_RemoteVideoDownloadProgress>(
      valueListenable: widget.progressListenable,
      builder: (context, progress, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 8),
          Text(
            progress.remotePath,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          LinearProgressIndicator(value: progress.fraction),
          const SizedBox(height: 8),
          Text(
            progress.totalBytes > 0
                ? '${formatRemoteFileSize(progress.downloadedBytes)} of '
                      '${formatRemoteFileSize(progress.totalBytes)}'
                : '${formatRemoteFileSize(progress.downloadedBytes)} loaded',
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => _complete(cancelled: true),
        child: const Text('Cancel'),
      ),
    ],
  );
}

class _RemoteVideoViewerScreen extends StatefulWidget {
  const _RemoteVideoViewerScreen({
    required this.fileName,
    required this.remotePath,
    required this.sizeBytes,
    this.openSource,
    this.openSftp,
    this.onDownload,
    this.initialSource,
    this.modifiedAt,
    this.mimeType,
    this.initialError,
    this.controllerFactory = _createController,
  });

  final String fileName;
  final String remotePath;
  final int sizeBytes;

  /// Opens the video when there is no [initialSource], after the given failure
  /// of an earlier try.
  final Future<RemoteVideoSource> Function(Object? failure)? openSource;

  /// Finds a working SFTP client after the given failure.
  final Future<SftpClient> Function(Object? failure)? openSftp;

  /// Downloads the file instead, after the preview has closed.
  final VoidCallback? onDownload;
  final RemoteVideoSource? initialSource;
  final DateTime? modifiedAt;
  final String? mimeType;
  final String? initialError;
  final VideoPlayerController Function(Uri uri) controllerFactory;

  /// The page pauses for the background itself: the plugin knows only what the
  /// player did, not whether the user still wants the video to play.
  static VideoPlayerController _createController(Uri uri) =>
      VideoPlayerController.networkUrl(
        uri,
        videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
      );

  @override
  State<_RemoteVideoViewerScreen> createState() =>
      _RemoteVideoViewerScreenState();
}

/// What the video page is doing. Exactly one at a time, and each stage is a
/// new object: work that waited for something checks that its stage is still
/// the current one, and otherwise has nothing more to say.
sealed class _VideoStage {}

/// Opens the source or repairs it. Only closing the page interrupts this, so
/// that two repairs never run at once.
class _Opening extends _VideoStage {}

/// The source is ready and [controller] opens the video.
class _Starting extends _VideoStage {
  _Starting(this.controller);

  final VideoPlayerController controller;
}

/// The video shows.
sealed class _Showing extends _VideoStage {
  _Showing(this.controller);

  final VideoPlayerController controller;
}

/// Plays when the user wants it to.
class _Ready extends _Showing {
  _Ready(super.controller, {this.mayHold = true});

  /// Whether a slow connection may hold playback. Cleared when the user turns
  /// that down, until the next seek.
  final bool mayHold;
}

/// Playback waits until a slow connection has brought enough to play the rest
/// without a stop.
class _Holding extends _Showing {
  _Holding(super.controller);
}

/// Nothing to show but [message].
class _Failed extends _VideoStage {
  _Failed(this.message, {this.cause, this.player = false});

  final String message;

  /// Why the source could not be opened, for the next try.
  final Object? cause;

  /// The player cannot show the video, but saving it may still help.
  final bool player;
}

/// The page was left. It keeps drawing [last] on its way out.
class _Closed extends _VideoStage {
  _Closed(this.last);

  final _VideoStage last;
}

class _RemoteVideoViewerScreenState extends State<_RemoteVideoViewerScreen>
    with WidgetsBindingObserver {
  static const _minVideoHeight = 120.0;

  /// The space above the video and around its controls.
  static const _videoMargins = 16.0 + 12 + 16;

  _VideoStage _stage = _Opening();
  RemoteVideoSource? _source;

  /// Where a video that has to load again carries on.
  var _position = Duration.zero;

  /// Whether the user wants the video to play. The player's own state says
  /// less: Android's reports that it is not playing while it waits for data.
  var _wantsPlay = false;

  /// The app is in the background, where a video must not start to play.
  var _hidden = false;

  /// What the controls and the full-screen page show of all this.
  final _wait = ValueNotifier(VideoWait.none);
  Timer? _bufferingTimer;
  Route<void>? _fullScreen;

  /// The Save or Share under way, which needs the cache file until it ends.
  Future<void>? _export;
  var _keepCachedFile = false;

  /// Why the rest of the video cannot load, or null while it can.
  Object? get _lost => _source?.failure.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.initialSource case final source?) _adopt(source);
    if (widget.initialError case final error?) {
      _stage = _Failed(error, player: true);
    } else {
      unawaited(_open());
    }
  }

  static VideoPlayerController? _controllerOf(_VideoStage stage) =>
      stage is _Showing ? stage.controller : null;

  /// Moves on to [stage]. A player that [stage] does not keep goes away, also
  /// one that is still starting.
  void _enter(_VideoStage stage) {
    final last = _stage;
    final old = last is _Starting ? last.controller : _controllerOf(last);
    final controller = stage is _Starting
        ? stage.controller
        : _controllerOf(stage);
    _stage = stage;
    if (stage is _Failed) _source?.stopLoadingAhead();
    if (old != null && !identical(old, controller)) {
      _leaveFullScreen();
      old.removeListener(_handleVideoValueChanged);
      old.dispose().ignore();
    }
    if (stage is _Showing && last is! _Showing) {
      stage.controller.addListener(_handleVideoValueChanged);
    }
    _watchBuffering();
    setState(() {});
    if (last.runtimeType != stage.runtimeType) unawaited(_syncPlayer());
  }

  /// Runs once, when the page starts to close or goes away.
  void _close() {
    final last = _stage;
    if (last is _Closed) return;
    _stage = _Closed(last);
    _bufferingTimer?.cancel();
    if (_source case final source?) {
      source.failure.removeListener(_handleSourceFailure);
      unawaited(_discardSource(source));
    }
  }

  /// The one place that ends a source, also one that opened too late.
  Future<void> _discardSource(RemoteVideoSource source) async {
    await source.close();
    await _export;
    if (!_keepCachedFile) await _deleteCachedRemoteVideoFile(source.localFile);
  }

  @override
  void dispose() {
    _close();
    WidgetsBinding.instance.removeObserver(this);
    if (_stage case _Closed(
      last: _Showing(:final controller) || _Starting(:final controller),
    )) {
      controller.removeListener(_handleVideoValueChanged);
      // Where the platform cannot play video, this never completes.
      controller.dispose().ignore();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _hidden = true;
      _source?.stopLoadingAhead();
      if (_stage case _Holding(:final controller)) {
        // Held again on return if the connection is still too slow.
        _enter(_Ready(controller));
      } else if (_stage case _Ready(:final controller)
          when controller.value.isInitialized &&
              !controller.value.isPlaying &&
              !controller.value.isBuffering) {
        // Something else, such as a phone call, has stopped it.
        _wantsPlay = false;
      }
      _watchBuffering();
      unawaited(_syncPlayer());
    } else if (state == AppLifecycleState.resumed) {
      if (_hidden) {
        _hidden = false;
        unawaited(_syncPlayer());
      }
      unawaited(_checkServer());
    }
  }

  /// Tells the player to do what the user wants, as far as the stage allows
  /// it. The only place that plays or pauses.
  Future<void> _syncPlayer() async {
    final stage = _stage;
    final showing = stage is _Closed ? stage.last : stage;
    if (showing is! _Showing) return;
    final controller = showing.controller;
    try {
      await (stage is _Ready && _wantsPlay && !_hidden
          ? controller.play()
          : controller.pause());
    } on PlatformException {
      await _handlePlayerError(controller);
    }
  }

  void _adopt(RemoteVideoSource source) {
    _source = source;
    source.failure.addListener(_handleSourceFailure);
  }

  /// Carries on after the system took the server's socket away while the app
  /// was suspended.
  Future<void> _checkServer() async {
    final source = _source;
    if (source == null || _lost != null || !_needsServer) return;
    final uri = source.uri;
    // Another way to notice may have led to a new server meanwhile.
    if (await source.isServing() || uri != source.uri) return;
    if (_needsServer) await _open();
  }

  bool get _needsServer => _stage is _Starting || _stage is _Showing;

  /// Opens the video, or continues with it where it was after a lost
  /// connection or a lost server. [cause] is why the last try failed.
  Future<void> _open([Object? cause]) async {
    final opening = _Opening();
    _enter(opening);
    try {
      var source = _source;
      if (source == null) {
        source = await widget.openSource!(cause);
        if (!identical(_stage, opening)) return await _discardSource(source);
        _adopt(source);
      } else {
        if (_lost case final failure?) {
          final sftp = await widget.openSftp!(failure);
          if (!identical(_stage, opening)) return;
          await source.reconnect(sftp);
        }
        if (!await source.isServing()) await source.restart();
      }
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
      if (identical(_stage, opening)) {
        _enter(_Failed(_openMessage(error), cause: error));
      }
      return;
    }
    if (identical(_stage, opening)) await _start(_source!);
  }

  /// A second tap can come before the button is gone, while the repair runs or
  /// after it has worked.
  void _tryAgain([Object? cause]) {
    final broken = _stage is _Failed || (_stage is _Showing && _lost != null);
    if (broken) unawaited(_open(cause));
  }

  Future<void> _start(RemoteVideoSource source) async {
    // It may have failed before anyone listened.
    if (_lost case final failure?) {
      return _enter(_Failed(_openMessage(failure)));
    }
    final controller = widget.controllerFactory(source.uri);
    final starting = _Starting(controller);
    _enter(starting);
    try {
      await controller.initialize();
      if (!identical(_stage, starting)) return;
      if (_position > Duration.zero) await controller.seekTo(_position);
      if (!identical(_stage, starting)) return;
      _enter(_Ready(controller));
      _handleVideoValueChanged();
    } on Object catch (error, stackTrace) {
      final serving = await source.isServing();
      if (!identical(_stage, starting)) return;
      // The system took the server away, which says nothing about the video.
      if (!serving) return await _open();
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'sftp',
          context: ErrorDescription('while initializing remote video preview'),
        ),
      );
      _enter(_Failed(_playbackErrorMessage, player: true));
    }
  }

  String _openMessage(Object error) => switch (error) {
    RemoteFileDownloadLimitException(:final byteCount) =>
      remoteVideoPreviewTooLargeMessage(sizeBytes: byteCount),
    RemoteVideoChangedException() =>
      'The file changed on the host. Go back and open it again.',
    SftpStatusError(code: SftpStatusCode.noSuchFile) =>
      'The file is no longer on the host.',
    SftpStatusError(code: SftpStatusCode.permissionDenied) =>
      'The host does not allow reading this file.',
    FileSystemException() =>
      'This device could not store the video. Free some space, then try again.',
    _ => 'Check the connection, then try again.',
  };

  void _handleSourceFailure() {
    final failure = _lost;
    if (failure == null) return;
    switch (_stage) {
      case _Opening() || _Closed():
        // _open looks at the failure once its own work has ended.
        break;
      case _Starting():
        _enter(_Failed(_openMessage(failure)));
      case _Holding(:final controller):
        // Play what there is.
        _enter(_Ready(controller));
      case _Ready() || _Failed():
        _watchBuffering();
        setState(() {});
        _leaveFullScreenWhenStalled();
    }
  }

  /// Takes away the full-screen page and nothing else: a prompt in front of
  /// it, such as one for an SSH signature, is not this page's to answer. It
  /// goes without an animation, which would still draw a player that is gone.
  void _leaveFullScreen() {
    final route = _fullScreen;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  /// Full screen shows no message, so leave it once the part of the video that
  /// arrived before the connection broke has played.
  void _leaveFullScreenWhenStalled() {
    final value = _controllerOf(_stage)?.value;
    if (_lost == null || value == null) return;
    if (value.isBuffering || !value.isPlaying) _leaveFullScreen();
  }

  void _handleVideoValueChanged() {
    final stage = _stage;
    if (stage is! _Showing) return;
    final value = stage.controller.value;
    if (value.hasError) {
      unawaited(_handlePlayerError(stage.controller));
      return;
    }
    _position = value.position;
    if (value.isCompleted) _wantsPlay = false;
    _watchBuffering();
    if (_fullScreen != null) {
      // It covers this page, so the position can wait.
      _leaveFullScreenWhenStalled();
    } else {
      setState(() {});
    }
  }

  Future<void> _handlePlayerError(VideoPlayerController controller) async {
    final serving = await (_source?.isServing() ?? Future.value(true));
    if (!identical(controller, _controllerOf(_stage))) return;
    if (_lost case final failure?) {
      // The message about the connection says more.
      _enter(_Failed(_openMessage(failure)));
    } else if (!serving) {
      // Playing on after a suspension can fail before the app resumes.
      await _open();
    } else {
      _enter(_Failed(_playbackErrorMessage, player: true));
    }
  }

  Future<void> _togglePlayback(VideoPlayerController controller) async {
    final stage = _stage;
    if (!identical(controller, _controllerOf(stage))) return;
    if (stage is _Holding) {
      // Go on with what there is.
      _wantsPlay = true;
      _enter(_Ready(controller, mayHold: false));
      return;
    }
    final value = controller.value;
    final playing = value.isPlaying || _wait.value.playsOn;
    if (!playing && value.position >= value.duration) {
      // The player would rewind first, and then play whatever happened since.
      try {
        await controller.seekTo(Duration.zero);
      } on PlatformException {
        return _handlePlayerError(controller);
      }
      if (!identical(_stage, stage)) return;
    }
    _wantsPlay = !playing;
    _watchBuffering();
    // Where the player waits for data, pausing changes nothing about it.
    setState(() {});
    await _syncPlayer();
  }

  /// Playing on from another place starts the measurement over.
  Future<void> _seekTo(VideoPlayerController controller, Duration position) {
    _source?.stopLoadingAhead();
    _bufferingTimer?.cancel();
    _bufferingTimer = null;
    final seek = controller.seekTo(position);
    switch (_stage) {
      case _Holding() || _Ready(mayHold: false)
          when identical(controller, _controllerOf(_stage)):
        _enter(_Ready(controller));
      case _:
        _watchBuffering();
    }
    return seek;
  }

  /// A connection slower than the video would stop playback every few seconds.
  /// Hold it once instead, for no longer than the whole download would take.
  void _watchBuffering() {
    final stage = _stage;
    final buffering =
        stage is _Ready && _wantsPlay && stage.controller.value.isBuffering;
    _wait.value = stage is _Holding
        ? VideoWait.loadingAhead
        : buffering
        ? _lost == null
              ? VideoWait.buffering
              : VideoWait.stalled
        : VideoWait.none;
    if (buffering && _lost == null && stage.mayHold && !_hidden) {
      _bufferingTimer ??= Timer(_bufferingPatience, () {
        _bufferingTimer = null;
        unawaited(_hold());
      });
    } else {
      _bufferingTimer?.cancel();
      _bufferingTimer = null;
    }
  }

  Future<void> _hold() async {
    final stage = _stage;
    final source = _source;
    if (stage is! _Ready || source == null) return;
    final controller = stage.controller;
    final VideoPlayerValue(:position, :duration) = controller.value;
    if (duration <= Duration.zero) return;
    final from = position.inMicroseconds / duration.inMicroseconds;
    final remaining = duration - position;
    if (source.keepsUp(from: from, remaining: remaining)) return;
    final holding = _Holding(controller);
    _enter(holding);
    try {
      await source.loadAhead(from: from, remaining: remaining);
    } on Object catch (error) {
      // A lost connection has its own message.
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
    }
    if (identical(_stage, holding)) _enter(_Ready(controller));
  }

  Future<void> _openFullScreen(VideoPlayerController controller) async {
    if (_fullScreen != null) {
      return;
    }
    final route = _fullScreen = FullScreenVideoScreen.route(
      controller: controller,
      wait: _wait,
      onPlayPause: () => unawaited(_togglePlayback(controller)),
      onSeek: (position) => _seekTo(controller, position),
    );
    await Navigator.of(context).push(route);
    _fullScreen = null;
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) return;
      _close();
      unawaited(_syncPlayer());
    },
    child: Scaffold(
      appBar: VerticalBarAppBar(
        AppBar(
          title: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Text(widget.remotePath),
          ),
        ),
      ),
      // The bodies set their own list padding, which replaces a list's side
      // insets, so clear them here for iPhone Duo's vertical bar.
      body: SafeArea(
        top: false,
        bottom: false,
        child: _buildStage(context, _stage),
      ),
    ),
  );

  Widget _buildStage(BuildContext context, _VideoStage stage) =>
      switch (stage) {
        _Opening() || _Starting() => _buildLoadingBody(context),
        _Showing(:final controller) => _buildPlayerBody(context, controller),
        _Failed(player: true) => _buildErrorBody(context, stage),
        _Failed() => _buildConnectionErrorBody(context, stage),
        _Closed(:final last) => _buildStage(context, last),
      };

  Widget _buildConnectionErrorBody(BuildContext context, _Failed failed) =>
      ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Icon(
            Icons.cloud_off_outlined,
            size: 64,
            color: Theme.of(context).colorScheme.error,
          ),
          const SizedBox(height: 16),
          Text(
            'Could not load the video',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          Text(failed.message, textAlign: TextAlign.center),
          const SizedBox(height: 24),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              if (widget.onDownload case final download?)
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(context).pop();
                    download();
                  },
                  icon: const Icon(Icons.download),
                  label: const Text('Download'),
                ),
              if (failed.cause is! RemoteFileDownloadLimitException)
                FilledButton.icon(
                  onPressed: () => _tryAgain(failed.cause),
                  icon: const Icon(Icons.refresh),
                  label: const Text('Try again'),
                ),
            ],
          ),
          const SizedBox(height: 24),
          _buildMetadataCard(context),
        ],
      );

  /// Sits under a video whose buffered part may still be playing.
  Widget _buildConnectionBanner(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.errorContainer,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  'The rest of the video cannot load. $message',
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ),
            TextButton(
              onPressed: _tryAgain,
              style: TextButton.styleFrom(
                foregroundColor: scheme.onErrorContainer,
              ),
              child: const Text('Try again'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadingBody(BuildContext context) => Center(
    // Large text does not fit a small screen.
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          const Text('Preparing video playback…'),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildMetadataCard(context),
          ),
        ],
      ),
    ),
  );

  Widget _buildPlayerBody(
    BuildContext context,
    VideoPlayerController controller,
  ) {
    final theme = Theme.of(context);
    final videoValue = controller.value;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return LayoutBuilder(
      builder: (context, constraints) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // A tall video, or any video on a phone held sideways, shrinks to
          // leave the controls in view.
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.max(
                _minVideoHeight,
                constraints.maxHeight -
                    bottomInset -
                    _videoMargins -
                    VideoPlaybackControls.heightFor(
                      context,
                      width: constraints.maxWidth - 32,
                      duration: videoValue.duration,
                    ),
              ),
            ),
            child: ColoredBox(
              color: Colors.black,
              child: Center(
                heightFactor: 1,
                child: AspectRatio(
                  aspectRatio: videoValue.aspectRatio,
                  child: VideoWithBuffering(
                    controller: controller,
                    wait: _wait,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_lost case final failure?) ...[
            _buildConnectionBanner(context, _openMessage(failure)),
            const SizedBox(height: 12),
          ],
          VideoPlaybackControls(
            value: videoValue,
            wait: _wait.value,
            onPlayPause: () => unawaited(_togglePlayback(controller)),
            onSeek: (position) => _seekTo(controller, position),
            onToggleFullScreen: () => unawaited(_openFullScreen(controller)),
          ),
          const SizedBox(height: 16),
          Text('Remote video', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          _buildMetadataCard(context),
        ],
      ),
    );
  }

  Widget _buildErrorBody(BuildContext context, _Failed failed) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Icon(
        Icons.video_file_outlined,
        size: 64,
        color: Theme.of(context).colorScheme.error,
      ),
      const SizedBox(height: 16),
      Text(
        'Could not play video preview',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 8),
      Text(failed.message, textAlign: TextAlign.center),
      const SizedBox(height: 16),
      Text(
        'You can still save the video, or open/share it with another app that '
        'supports this codec.',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyMedium,
      ),
      const SizedBox(height: 24),
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: _saveCopy,
            icon: const Icon(Icons.download),
            label: const Text('Save copy'),
          ),
          FilledButton.icon(
            onPressed: () => _saveCopy(share: true),
            icon: const Icon(Icons.ios_share),
            label: const Text('Open/Share'),
          ),
          // A player also gives up on a connection that is too slow for it.
          if (_source case final source?
              when !source.isComplete || _lost != null)
            TextButton.icon(
              onPressed: _tryAgain,
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
            ),
        ],
      ),
      const SizedBox(height: 24),
      _buildMetadataCard(context),
    ],
  );

  Widget _buildMetadataCard(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _InfoRow('Path', widget.remotePath),
          _InfoRow(
            'Size',
            formatRemoteFileSize(
              widget.sizeBytes > 0
                  ? widget.sizeBytes
                  : _source?.sizeBytes ?? widget.sizeBytes,
            ),
          ),
          if (widget.modifiedAt != null)
            _InfoRow(
              'Modified',
              widget.modifiedAt!.toString().split('.').first,
            ),
          _InfoRow('MIME', widget.mimeType ?? 'Unknown'),
          if (_source case final source? when source.isComplete)
            _InfoRow('Cached copy', source.localFile.path),
        ],
      ),
    ),
  );

  /// Fetches what the player has not asked for. Null when cancelled.
  Future<File?> _completeCopy(RemoteVideoSource source) async {
    if (source.isComplete) return source.complete();
    final total = source.sizeBytes;
    final progress = ValueNotifier(
      _RemoteVideoDownloadProgress(
        remotePath: widget.remotePath,
        downloadedBytes: 0,
        totalBytes: total,
      ),
    );
    final cancelToken = RemoteFileDownloadCancelToken();
    final sinceUpdate = Stopwatch()..start();
    var closed = false;
    final download = source.complete(
      cancelToken: cancelToken,
      onProgress: (bytes) {
        if (closed ||
            (bytes < total &&
                sinceUpdate.elapsed < _videoPreviewProgressInterval)) {
          return;
        }
        sinceUpdate.reset();
        progress.value = progress.value.copyWith(downloadedBytes: bytes);
      },
    )..ignore();
    final cancelled = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _RemoteVideoDownloadDialog(
        fileName: widget.fileName,
        progressListenable: progress,
        download: download,
      ),
    );
    // The page may have closed under the dialog, which ends it without a
    // result.
    closed = true;
    progress.dispose();
    if (cancelled ?? true) {
      cancelToken.cancel();
      return null;
    }
    return download;
  }

  /// One at a time; pressing again waits for the one under way.
  Future<void> _saveCopy({bool share = false}) async {
    final source = _source;
    if (source == null) return;
    await (_export ??= _exportCachedCopy(
      source,
      share: share,
    ).whenComplete(() => _export = null));
  }

  /// Saves the video, whole and checked against the host. This never repairs
  /// the connection itself; Try again does, beside it.
  Future<void> _exportCachedCopy(
    RemoteVideoSource source, {
    required bool share,
  }) async {
    try {
      final file = await _completeCopy(source);
      if (file == null || !mounted || _stage is _Closed) return;
      final result = await _exportLocalFile(
        context,
        file: file,
        fileName: widget.fileName,
        mimeType: widget.mimeType,
        share: share,
        isWanted: () => _stage is! _Closed,
      );
      _keepCachedFile |= result == _LocalFileExport.shared;
      if (mounted && result == _LocalFileExport.saved) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Saved "${widget.fileName}"')));
      } else if (mounted && share && result == _LocalFileExport.cancelled) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Open/share cancelled')));
      }
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) rethrow;
      DiagnosticsLogService.instance.warning(
        'sftp.preview',
        'export_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(switch (error) {
              RemoteVideoChangedException() => _openMessage(error),
              _ when _lost != null =>
                'The connection was lost. Tap Try again, then save the video.',
              _ => 'Could not export the file. Try again.',
            }),
          ),
        );
      }
    }
  }

  static const _playbackErrorMessage =
      'This platform could not decode or play the video. Try saving it or '
      'opening it in another app.';
}

class _RemoteImageViewerScreen extends StatelessWidget {
  const _RemoteImageViewerScreen({
    required this.remotePath,
    required this.bytes,
    required this.isSvg,
    this.decodeSize,
  });

  final String remotePath;
  final Uint8List bytes;
  final bool isSvg;

  /// Bounded decode size for a raster image.
  final ImagePixelSize? decodeSize;

  @override
  Widget build(BuildContext context) => ImageViewerScreen(
    title: remotePath,
    child: isSvg
        ? ColoredBox(
            // SVGs are often transparent and drawn for a light page.
            color: Colors.white,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: SvgPicture.memory(bytes),
            ),
          )
        : Image.memory(
            bytes,
            fit: BoxFit.contain,
            cacheWidth: decodeSize?.width,
            cacheHeight: decodeSize?.height,
            gaplessPlayback: true,
            errorBuilder: (context, error, stackTrace) => Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not render image preview',
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: Colors.white),
              ),
            ),
          ),
  );
}
