import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_json.dart';
import '../models/acp_permission_policy.dart';
import '../models/acp_protocol.dart';
import '../models/acp_terminal_display.dart';
import '../models/acp_updates.dart';
import '../models/mcp_ui.dart';
import 'acp_client.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_mcp_over_acp_bridge.dart';
import 'diagnostics_log_service.dart';
import 'remote_file_service.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

/// Limits applied to agent-initiated remote filesystem and terminal work.
final class AcpClientCapabilityLimits {
  /// Creates capability limits.
  const AcpClientCapabilityLimits({
    this.maxFileBytes = 1024 * 1024,
    this.maxWriteBytes = 1024 * 1024,
    this.fileTimeout = const Duration(seconds: 20),
    this.maxTerminals = 4,
    this.maxCommandCharacters = 8192,
    this.maxEnvironmentVariables = 64,
    this.maxTerminalOutputBytes = 1024 * 1024,
    this.terminalOpenTimeout = const Duration(seconds: 10),
    this.maxTerminalLifetime = const Duration(minutes: 10),
  });

  /// Maximum file bytes read from SFTP.
  final int maxFileBytes;

  /// Maximum UTF-8 bytes accepted for a write.
  final int maxWriteBytes;

  /// Timeout for one SFTP operation.
  final Duration fileTimeout;

  /// Maximum concurrently retained ACP terminals.
  final int maxTerminals;

  /// Maximum command plus argument character count.
  final int maxCommandCharacters;

  /// Maximum environment variables accepted for one terminal.
  final int maxEnvironmentVariables;

  /// Largest output ring buffer retained for one terminal.
  final int maxTerminalOutputBytes;

  /// Timeout for opening an SSH terminal command channel.
  final Duration terminalOpenTimeout;

  /// Maximum lifetime for an unreleased terminal.
  final Duration maxTerminalLifetime;
}

/// A remote filesystem used to satisfy ACP filesystem requests.
abstract interface class AcpRemoteFileSystem {
  /// Resolves an existing path to its canonical remote target.
  ///
  /// Implementations must resolve symbolic links and reject paths that cannot
  /// be safely canonicalized.
  Future<String> canonicalizeExistingPath(String path);

  /// Resolves a path intended for writing to its canonical remote target.
  ///
  /// Existing targets are resolved in full. New targets are resolved through
  /// their existing canonical parent before the final filename is appended.
  Future<String> canonicalizeWritePath(String path);

  /// Reads a complete UTF-8 file at [path], up to [maxBytes].
  Future<Uint8List> read(String path, {required int maxBytes});

  /// Writes [bytes] to [path], creating it when absent.
  Future<void> write(String path, Uint8List bytes);
}

final _acpWindowsDrivePathPattern = RegExp(r'^/?[A-Za-z]:(?:[/\\]|$)');

bool _isAcpWindowsDrivePath(String path) =>
    _acpWindowsDrivePathPattern.hasMatch(path);

/// Validates a canonical path returned by SFTP `realpath` or an
/// [AcpRemoteFileSystem] implementation.
///
/// On POSIX hosts ([isPosix] is true), rejects literal backslashes, leading or
/// trailing whitespace, NUL bytes, relative `.` / `..` segments, and any path
/// whose meaning would change under [normalizeSftpAbsolutePath].
///
/// On Windows hosts ([isPosix] is false), validates drive paths and normalizes
/// `\` separators to `/` SFTP representation while rejecting whitespace, NUL
/// bytes, and `.` / `..` segments.
String? _validateCanonicalSftpPath(String raw, {required bool isPosix}) {
  if (raw.isEmpty || raw.contains('\u0000') || raw != raw.trim()) {
    return null;
  }
  if (isPosix) {
    if (raw.contains(r'\') || !raw.startsWith('/')) return null;
    if (raw.split('/').any((segment) => segment == '.' || segment == '..')) {
      return null;
    }
    final normalized = normalizeSftpAbsolutePath(raw);
    if (normalized == null) return null;
    final expected = raw.length > 1 && raw.endsWith('/')
        ? raw.substring(0, raw.length - 1)
        : raw;
    if (normalized != expected) return null;
    return normalized;
  }
  if (!_isAcpWindowsDrivePath(raw)) return null;
  final slashForm = raw.replaceAll(r'\', '/');
  if (slashForm
      .split('/')
      .any((segment) => segment == '.' || segment == '..')) {
    return null;
  }
  return normalizeSftpAbsolutePath(slashForm);
}

String? _normalizeAbsoluteInputPathForSftp(
  String raw, {
  required bool isPosix,
  List<String> roots = const <String>[],
}) {
  if (raw.isEmpty || raw.contains('\u0000') || raw != raw.trim()) {
    return null;
  }
  if (isPosix) {
    if (raw.contains(r'\') || !raw.startsWith('/')) return null;
    if (raw.split('/').any((segment) => segment == '..')) return null;
    return normalizeSftpAbsolutePath(raw);
  }
  if (!_isAcpWindowsDrivePath(raw)) return null;
  final slashForm = raw.replaceAll(r'\', '/');
  if (slashForm.split('/').any((segment) => segment == '..')) return null;
  final aligned =
      !slashForm.startsWith('/') && roots.any((root) => root.startsWith('/'))
      ? '/$slashForm'
      : slashForm;
  return normalizeSftpAbsolutePath(aligned);
}

String _windowsContainmentKey(String canonicalPath) {
  final stripped =
      canonicalPath.startsWith('/') &&
          RegExp(r'^/[A-Za-z]:(?:/|$)').hasMatch(canonicalPath)
      ? canonicalPath.substring(1)
      : canonicalPath;
  return stripped.toLowerCase();
}

bool _isCanonicalPathWithinRoot(
  String resolved,
  String root, {
  required bool isPosix,
}) {
  if (isPosix) {
    return resolved == root ||
        resolved.startsWith(root.endsWith('/') ? root : '$root/');
  }
  final resolvedKey = _windowsContainmentKey(resolved);
  final rootKey = _windowsContainmentKey(root);
  return resolvedKey == rootKey ||
      resolvedKey.startsWith(rootKey.endsWith('/') ? rootKey : '$rootKey/');
}

/// SFTP implementation of [AcpRemoteFileSystem].
final class AcpSftpRemoteFileSystem implements AcpRemoteFileSystem {
  /// Creates an SFTP-backed filesystem.
  ///
  /// When [remoteIsWindows] is omitted, Windows path semantics are inferred
  /// only for input paths matching a Windows drive root (`C:/...` or `/C:/...`).
  AcpSftpRemoteFileSystem(this._sftp, {this.remoteIsWindows});

  final Future<SftpClient> Function() _sftp;

  /// Optional explicit remote OS path style override.
  final bool? remoteIsWindows;

  bool _isPosixFor(String inputPath) =>
      !(remoteIsWindows ?? _isAcpWindowsDrivePath(inputPath));

  @override
  Future<String> canonicalizeExistingPath(String path) async {
    final isPosix = _isPosixFor(path);
    final resolved = await (await _sftp()).absolute(path);
    final normalized = _validateCanonicalSftpPath(resolved, isPosix: isPosix);
    if (normalized == null) {
      throw const AcpClientCapabilityException('Path could not be resolved');
    }
    return normalized;
  }

  @override
  Future<String> canonicalizeWritePath(String path) async {
    final isPosix = _isPosixFor(path);
    final sftp = await _sftp();
    Future<void> rejectDanglingSymlink(String candidate) async {
      try {
        await sftp.stat(candidate, followLink: false);
        // `stat(followLink: true)` returned noSuchFile, yet `lstat` found an
        // entry: this is a dangling symlink and must fail closed.
        throw const AcpClientCapabilityException('Path could not be resolved');
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.noSuchFile) rethrow;
      }
    }

    try {
      // `absolute` uses SFTP realpath and follows an existing final symlink.
      await sftp.stat(path);
      final resolved = await sftp.absolute(path);
      final normalized = _validateCanonicalSftpPath(resolved, isPosix: isPosix);
      if (normalized == null) {
        throw const AcpClientCapabilityException('Path could not be resolved');
      }
      return normalized;
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.noSuchFile) rethrow;
    }
    await rejectDanglingSymlink(path);

    // Walk up missing parent directories until an existing ancestor resolves
    // through realpath, rejecting any dangling symlink along the way.
    var current = path;
    final missingSegments = <String>[];
    while (true) {
      final separator = current.lastIndexOf('/');
      if (separator <= 0 || separator == current.length - 1) {
        throw const AcpClientCapabilityException('Path could not be resolved');
      }
      final segment = current.substring(separator + 1);
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          segment.contains('\u0000') ||
          (isPosix && segment.contains(r'\'))) {
        throw const AcpClientCapabilityException('Path could not be resolved');
      }
      missingSegments.add(segment);
      final parent = current.substring(0, separator);
      try {
        final resolvedParent = await sftp.absolute(parent);
        final normalizedParent = _validateCanonicalSftpPath(
          resolvedParent,
          isPosix: isPosix,
        );
        if (normalizedParent == null) {
          throw const AcpClientCapabilityException(
            'Path could not be resolved',
          );
        }
        var result = normalizedParent;
        for (final missing in missingSegments.reversed) {
          result = joinRemotePath(result, missing);
        }
        final validatedResult = _validateCanonicalSftpPath(
          result,
          isPosix: isPosix,
        );
        if (validatedResult == null) {
          throw const AcpClientCapabilityException(
            'Path could not be resolved',
          );
        }
        return validatedResult;
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.noSuchFile) rethrow;
      }
      await rejectDanglingSymlink(parent);
      current = parent;
    }
  }

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async {
    final sftp = await _sftp();
    final stat = await sftp.stat(path, followLink: false);
    if (stat.isDirectory) {
      throw const AcpClientCapabilityException('Path is a directory');
    }
    if (stat.size != null && stat.size! > maxBytes) {
      throw const AcpLimitExceededException(
        'File exceeds the configured limit',
      );
    }
    final file = await sftp.open(path);
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in file.read()) {
        if (bytes.length + chunk.length > maxBytes) {
          throw const AcpLimitExceededException(
            'File exceeds the configured limit',
          );
        }
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {
    final sftp = await _sftp();
    final separator = path.lastIndexOf('/');
    final parent = separator <= 0 ? '/' : path.substring(0, separator);
    final filename = separator == -1 ? path : path.substring(separator + 1);
    final temporaryPath =
        '$parent/.$filename.acp-${Random.secure().nextInt(1 << 32)}';
    var temporaryMayExist = false;
    SftpFileMode? existingMode;
    try {
      try {
        existingMode = (await sftp.stat(path, followLink: false)).mode;
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.noSuchFile) rethrow;
      }
      // uploadBytes may create/truncate the temporary path before throwing.
      // Mark cleanup first; remove already tolerates a path that was never made.
      temporaryMayExist = true;
      await const RemoteFileService().uploadBytes(
        sftp: sftp,
        remotePath: temporaryPath,
        bytes: bytes,
      );
      if (existingMode != null) {
        await sftp.setStat(temporaryPath, SftpFileAttrs(mode: existingMode));
      }
      // SFTP rename keeps the original file untouched if upload fails.
      try {
        await sftp.rename(temporaryPath, path);
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.failure || existingMode == null) {
          rethrow;
        }
        // Without posix-rename the path must be free first. The upload took a
        // while, so look again: only a regular file may step aside.
        final current = await sftp.stat(path, followLink: false);
        if (current.mode?.type != SftpFileType.regularFile) rethrow;
        final asidePath = '$temporaryPath.orig';
        // Never replace a competing writer's file during installation or
        // rollback, even if the server advertises the overwrite extension.
        const recovery = AcpClientCapabilityException(
          'Could not confirm file replacement. Check the destination and '
          'the hidden .orig backup in the same folder before retrying.',
        );
        try {
          await sftp.renameNoReplace(path, asidePath);
        } on SftpStatusError {
          rethrow;
        } on Object {
          // The server may have moved the file before the connection broke.
          throw recovery;
        }
        try {
          await sftp.renameNoReplace(temporaryPath, path);
        } on Object {
          try {
            await sftp.renameNoReplace(asidePath, path);
          } on Object {
            throw recovery;
          }
          rethrow;
        }
        try {
          await sftp.remove(asidePath);
        } on Object {
          // The new file is in place; only the old copy is left over.
        }
      }
      if (existingMode != null) {
        await sftp.setStat(path, SftpFileAttrs(mode: existingMode));
      }
    } finally {
      if (temporaryMayExist) {
        try {
          await sftp.remove(temporaryPath);
        } on Object {
          // A successful rename removes the temporary path. Cleanup is best effort.
        }
      }
    }
  }
}

/// A running remote terminal process.
abstract interface class AcpTerminalProcess {
  /// Standard-output bytes from the process.
  Stream<List<int>> get stdout;

  /// Standard-error bytes from the process.
  Stream<List<int>> get stderr;

  /// Waits for the process exit status.
  Future<AcpTerminalExitStatus> waitForExit();

  /// Terminates the process and abandons its channel.
  ///
  /// Idempotent. Completes once [waitForExit] has settled, or once the
  /// process was abandoned without acknowledging termination.
  Future<void> kill();
}

/// Starts remote non-PTY terminal processes.
abstract interface class AcpTerminalExecutor {
  /// Starts [command] without a PTY.
  Future<AcpTerminalProcess> start(String command);
}

/// SSH implementation of [AcpTerminalExecutor].
final class AcpSshTerminalExecutor implements AcpTerminalExecutor {
  /// Creates a terminal executor that resolves the active same-host session.
  const AcpSshTerminalExecutor(
    this._session, {
    required this.remoteIsWindows,
    required this.openTimeout,
    this.killGrace = const Duration(seconds: 2),
  });

  final Future<SshSession> Function() _session;

  /// Whether the remote host requires Windows command syntax.
  final bool remoteIsWindows;

  /// Deadline for opening a terminal command channel.
  final Duration openTimeout;

  /// How long a killed process gets to exit after each signal before the
  /// next escalation step.
  final Duration killGrace;

  @override
  Future<AcpTerminalProcess> start(String command) async {
    try {
      return _SshAcpTerminalProcess(
        await openSshExec((await _session()).execute(command), openTimeout),
        killGrace,
      );
    } on TimeoutException {
      throw const AcpClientCapabilityException(
        'Terminal channel opening timed out',
      );
    }
  }
}

/// Terminal exit status returned by ACP terminal methods.
final class AcpTerminalExitStatus {
  /// Creates an exit status.
  const AcpTerminalExitStatus({this.exitCode, this.signal});

  /// Numeric exit code, if the command returned normally.
  final int? exitCode;

  /// Remote signal name, if the command was signalled.
  final String? signal;

  /// Encodes this status for ACP.
  AcpJsonMap toJson() => <String, Object?>{
    'exitCode': exitCode,
    'signal': signal,
  };
}

/// A configuration or remote-operation failure safe to return to ACP.
class AcpClientCapabilityException implements Exception {
  /// Creates a capability failure.
  const AcpClientCapabilityException(this.message);

  /// Safe error message.
  final String message;

  @override
  String toString() => message;
}

/// A configured resource limit was exceeded.
final class AcpLimitExceededException extends AcpClientCapabilityException {
  /// Creates a limit-exceeded failure.
  const AcpLimitExceededException(super.message);
}

/// A session's roots were replaced while a path was checked against them.
final class _WorkspaceChangedException extends AcpClientCapabilityException {
  const _WorkspaceChangedException() : super('Workspace changed');
}

/// A state registry for user decisions that survives a transport detach.
///
/// Bounded so a misbehaving or malicious agent that floods requests cannot
/// grow local memory without limit: once [maxPendingRequests] outstanding new
/// requests or [maxPendingContentBytes] of provider content are retained,
/// [register] refuses further brand-new requests (a rebind of an already
/// tracked request is accepted only when its method and parameters match).
final class AcpPendingRequestRegistry {
  /// Creates a pending-request registry.
  AcpPendingRequestRegistry({
    this.maxPendingRequests = 200,
    this.maxPendingContentBytes = 16 * 1024 * 1024,
  });

  /// Maximum distinct outstanding requests retained at once.
  final int maxPendingRequests;

  /// Maximum provider-controlled content retained across pending requests.
  final int maxPendingContentBytes;

  final _requests = <String, AcpPendingClientRequest>{};
  var _pendingContentBytes = 0;
  // Accepted URL elicitations the user is finishing out of band, by id.
  final _awaitingElicitations = <String, AcpAwaitingElicitation>{};
  final _changes = StreamController<List<AcpPendingClientRequest>>.broadcast(
    sync: true,
  );

  /// Most accepted URL elicitations tracked while awaiting completion.
  static const maxAwaitingElicitations = 32;

  /// Current pending requests.
  List<AcpPendingClientRequest> get requests =>
      List<AcpPendingClientRequest>.unmodifiable(_requests.values);

  /// Emits an immutable request snapshot after each change, including changes
  /// to [awaitingElicitations].
  Stream<List<AcpPendingClientRequest>> get changes => _changes.stream;

  /// Whether any UI is currently mirroring [changes].
  bool get hasObservers => _changes.hasListener;

  /// Accepted URL elicitations awaiting `elicitation/complete`, oldest first.
  List<AcpAwaitingElicitation> get awaitingElicitations =>
      List<AcpAwaitingElicitation>.unmodifiable(_awaitingElicitations.values);

  /// Tracks an accepted URL elicitation until the agent completes it.
  void markAwaiting(AcpAwaitingElicitation awaiting) {
    _awaitingElicitations.remove(awaiting.elicitationId);
    while (_awaitingElicitations.length >= maxAwaitingElicitations) {
      _awaitingElicitations.remove(_awaitingElicitations.keys.first);
    }
    _awaitingElicitations[awaiting.elicitationId] = awaiting;
    _emit();
  }

  /// Stops tracking [elicitationId]. Unknown or completed ids are ignored.
  bool completeAwaiting(String elicitationId) {
    if (_awaitingElicitations.remove(elicitationId) == null) return false;
    _emit();
    return true;
  }

  /// Adds a new request or rebinds its response channel after reconnect.
  ///
  /// Returns `null` instead of registering when the registry is already at
  /// [maxPendingRequests] or [maxPendingContentBytes] and [pending] is not a
  /// rebind of a tracked request; the caller must then answer the request with
  /// a safe decline so it never leaks unbounded state or leaves the agent's
  /// request unanswered.
  T? register<T extends AcpPendingClientRequest>(T pending) {
    final existing = _requests[pending.id];
    if (existing != null) {
      if (existing.runtimeType != pending.runtimeType ||
          existing.request.method != pending.request.method ||
          !const DeepCollectionEquality().equals(
            existing.request.params,
            pending.request.params,
          )) {
        throw const AcpClientCapabilityException(
          'Pending request ID was reused with different parameters',
        );
      }
      existing.request = pending.request;
      _emit();
      return existing as T;
    }
    if (_requests.length >= maxPendingRequests) return null;
    final nextContentBytes =
        _pendingContentBytes + pending.retainedContentBytes;
    if (nextContentBytes > maxPendingContentBytes) {
      return null;
    }
    _requests[pending.id] = pending;
    _pendingContentBytes = nextContentBytes;
    _emit();
    return pending;
  }

  /// Ties what waits to [connection], and returns what was not yet.
  List<AcpPendingClientRequest> _rebind(AcpJsonRpcConnection connection) {
    final rebound = <AcpPendingClientRequest>[];
    for (final pending in _requests.values) {
      if (pending.request.isAnswered) continue;
      final request = connection.adoptInboundRequest(pending.request);
      if (request == null) continue;
      pending.request = request;
      rebound.add(pending);
    }
    return rebound;
  }

  /// The pending request whose [AcpPendingClientRequest.decisionKey] is
  /// [decisionKey], or `null` once it was answered, withdrawn, or followed by
  /// a later request under the same ID.
  AcpPendingClientRequest? forDecision(String decisionKey) {
    for (final request in _requests.values) {
      if (request.decisionKey == decisionKey) return request;
    }
    return null;
  }

  /// Removes [id] after it has been answered.
  void remove(String id) {
    final removed = _requests.remove(id);
    if (removed == null) return;
    _pendingContentBytes -= removed.retainedContentBytes;
    _emit();
  }

  /// Cancels unresolved permissions during explicit ACP session destruction.
  Future<void> cancelAll() async {
    final pending = _requests.values.toList(growable: false);
    _requests.clear();
    _pendingContentBytes = 0;
    _awaitingElicitations.clear();
    _emit();
    await _cancelPending(pending);
  }

  /// Cancels and removes only the pending requests belonging to
  /// [sessionId], leaving every other session's pending requests on a
  /// shared bridge attachment (for example a fork) untouched.
  ///
  /// Used when one session sharing a bridge is explicitly stopped/deleted
  /// while another live session keeps the attachment (and this registry)
  /// alive: without this, that session's own pending permission/write
  /// requests would otherwise never be answered or removed.
  Future<void> cancelForSession(String sessionId) async {
    final matching = _requests.values
        .where((request) => request.sessionId == sessionId)
        .toList(growable: false);
    final awaitingCount = _awaitingElicitations.length;
    _awaitingElicitations.removeWhere(
      (_, awaiting) => awaiting.sessionId == sessionId,
    );
    if (matching.isEmpty) {
      if (_awaitingElicitations.length != awaitingCount) _emit();
      return;
    }
    for (final request in matching) {
      _requests.remove(request.id);
      _pendingContentBytes -= request.retainedContentBytes;
    }
    _emit();
    await _cancelPending(matching);
  }

  Future<void> _cancelPending(List<AcpPendingClientRequest> pending) async {
    for (final request in pending) {
      try {
        if (request case AcpPendingPermission()) {
          await request.cancel();
        } else if (request case AcpPendingFileWrite()) {
          await request.reject();
        } else if (request case AcpPendingElicitation()) {
          await request.cancel();
        }
      } on Object {
        // A detached bridge can no longer accept a response; its replayed request
        // remains unresolved remotely until the explicit bridge/session teardown.
      }
    }
  }

  /// Closes the registry after explicit session destruction.
  Future<void> close() async {
    await cancelAll();
    await _changes.close();
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(requests);
  }
}

/// Binds ACP server requests to same-host SSH filesystem and terminal services.
final class AcpClientCapabilityService {
  /// Creates a capability request handler.
  AcpClientCapabilityService({
    required this.fileSystem,
    required this.terminalExecutor,
    required List<String> allowedRoots,
    required this.registry,
    AcpPermissionPolicy? permissionPolicy,
    bool autoApprovePermissions = false,
    this.remoteIsWindows,
    AcpMcpOverAcpBridge? mcpBridge,
    this.limits = const AcpClientCapabilityLimits(),
    DiagnosticsLogger? diagnostics,
    this.unpresentedElicitationTimeout = const Duration(seconds: 10),
  }) : allowedRoots = List<String>.unmodifiable(allowedRoots),
       permissionPolicy =
           permissionPolicy ??
           (autoApprovePermissions
               ? AcpPermissionPolicy.yolo
               : AcpPermissionPolicy.ask),
       _mcpBridge = mcpBridge,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  /// Explicit remote host OS path style override, if known.
  ///
  /// When `null`, inferred from [terminalExecutor] (if an
  /// [AcpSshTerminalExecutor]) or from whether all allowed workspace roots for
  /// the session use Windows drive syntax.
  final bool? remoteIsWindows;

  /// How long a request-scoped elicitation may wait for any session view to
  /// mirror [registry] before it is answered `cancel` instead of hanging.
  final Duration unpresentedElicitationTimeout;

  /// Filesystem implementation for the current remote host.
  final AcpRemoteFileSystem? fileSystem;

  /// Terminal implementation for the current remote host.
  final AcpTerminalExecutor? terminalExecutor;

  /// Roots that file and terminal working-directory requests may access
  /// for a session without its own roots: the working directory plus any
  /// additional workspace directories of the session that started the bridge.
  final List<String> allowedRoots;

  final Map<String, List<String>> _sessionAllowedRoots =
      <String, List<String>>{};
  var _stateRevision = 0;
  final Map<String, int> _sessionPolicyRevisions = <String, int>{};
  final Map<String, int> _sessionRootRevisions = <String, int>{};

  bool _isPosixForSession(String sessionId) {
    final override = remoteIsWindows;
    if (override != null) return !override;
    final executor = terminalExecutor;
    if (executor is AcpSshTerminalExecutor) {
      return !executor.remoteIsWindows;
    }
    final roots = _allowedRootsForSession(sessionId);
    if (roots.isNotEmpty && roots.every(_isAcpWindowsDrivePath)) {
      return false;
    }
    return true;
  }

  /// Sets the roots one ACP session sharing this bridge may access, so a
  /// fork or another session with different directories neither loses its
  /// own access nor gains the other's.
  void setSessionAllowedRoots(
    String sessionId,
    List<String> roots, {
    String? rootSessionId,
  }) {
    if (sessionId.isEmpty) return;
    final rootSessionChanged =
        rootSessionId != null && _rootSessionIds[sessionId] != rootSessionId;
    if (rootSessionId != null) _rootSessionIds[sessionId] = rootSessionId;
    final rootsChanged = !const ListEquality<String>().equals(
      _sessionAllowedRoots[sessionId],
      roots,
    );
    if (!rootsChanged && !rootSessionChanged) {
      return;
    }
    if (rootsChanged) {
      _sessionAllowedRoots[sessionId] = List<String>.unmodifiable(roots);
      _canonicalRoots.remove(sessionId);
    }
    _sessionRootRevisions[sessionId] = ++_stateRevision;
  }

  // A reported child workspace can narrow the host folders the user shared.
  final _rootSessionIds = <String, String>{};

  List<String> _allowedRootsForSession(String sessionId) =>
      _sessionAllowedRoots[sessionId] ?? allowedRoots;

  /// Canonical allowed roots per session, filled once every root resolved so
  /// a root created later is retried instead of staying missing.
  final Map<String, List<String>> _canonicalRoots = <String, List<String>>{};

  Future<List<String>> _canonicalRootsForSession(String sessionId) async {
    final cached = _canonicalRoots[sessionId];
    if (cached != null) return cached;
    // Resolve each root independently: one missing additional directory
    // must not make every other root (including the cwd) unusable.
    final requested = _allowedRootsForSession(sessionId);
    final isPosix = _isPosixForSession(sessionId);
    final resolved = await Future.wait(
      requested.map((root) async {
        final normalizedRoot = _normalizeAbsoluteInputPathForSftp(
          root,
          isPosix: isPosix,
        );
        if (normalizedRoot == null) return null;
        try {
          return _validateCanonicalSftpPath(
            await fileSystem!.canonicalizeExistingPath(normalizedRoot),
            isPosix: isPosix,
          );
        } on Object {
          return null;
        }
      }),
    );
    final roots = List<String>.unmodifiable(resolved.nonNulls);
    if (!identical(requested, _allowedRootsForSession(sessionId))) {
      throw const _WorkspaceChangedException();
    }
    if (roots.length == resolved.length) _canonicalRoots[sessionId] = roots;
    return roots;
  }

  /// User-decision registry. It may be retained over bridge detach/reconnect.
  final AcpPendingRequestRegistry registry;

  /// Default permission policy for sessions sharing this bridge.
  final AcpPermissionPolicy permissionPolicy;

  /// Whether the user explicitly enabled YOLO behavior for this host launch.
  ///
  /// Permission requests choose `allow_once` only (never `allow_always`), never
  /// auto-approve `interaction_*` questions, and file writes still pass all
  /// normal path and size validation before writing.
  bool get autoApprovePermissions =>
      permissionPolicy == AcpPermissionPolicy.yolo;

  final Map<String, AcpPermissionPolicy> _sessionPermissionPolicies =
      <String, AcpPermissionPolicy>{};
  final AcpToolCallPathTracker _toolCallPathTracker = AcpToolCallPathTracker();

  /// Overrides the permission policy for one ACP session sharing this bridge.
  void setSessionPermissionPolicy(
    String sessionId,
    AcpPermissionPolicy policy,
  ) {
    if (sessionId.isEmpty) return;
    if (_sessionPermissionPolicies[sessionId] == policy) return;
    _sessionPermissionPolicies[sessionId] = policy;
    _sessionPolicyRevisions[sessionId] = ++_stateRevision;
    if (policy == AcpPermissionPolicy.readOnly) {
      _enforceReadOnlyOnPendingRequests();
    }
  }

  AcpPermissionPolicy _effectivePermissionPolicyForRequest(
    AcpPermissionRequest permission,
  ) {
    final rawMetaPolicy = AcpJson.object(
      permission.meta['monkeyssh'],
    )?['permissionPolicy'];
    final requestPolicyOverride = switch (rawMetaPolicy) {
      'readOnly' => AcpPermissionPolicy.readOnly,
      'ask' => AcpPermissionPolicy.ask,
      _ => null,
    };
    final sessionPolicy = permissionPolicyForSession(permission.sessionId);
    if (requestPolicyOverride != null &&
        requestPolicyOverride.index < sessionPolicy.index) {
      return requestPolicyOverride;
    }
    return sessionPolicy;
  }

  Future<void> _respondReadOnlyDeniedPermission(
    AcpPendingPermission pending,
    AcpPermissionOption? option,
  ) async {
    try {
      if (option != null) {
        await pending.select(option.id);
      } else {
        await pending.cancel();
      }
    } on Object {
      // A closed or replaced response channel cannot carry the answer.
    }
  }

  void _enforceReadOnlyOnPendingRequests() {
    for (final pending in registry.requests) {
      switch (pending) {
        case AcpPendingFileWrite():
          if (permissionPolicyForSession(pending.sessionId) !=
              AcpPermissionPolicy.readOnly) {
            continue;
          }
          // Writes already inside `approveWrite` recheck the policy after
          // path validation and respond with the same error. It is too late
          // for one that was started.
          if (pending.isStarted || _approvingWrites.contains(pending)) continue;
          registry.remove(pending.id);
          unawaited(
            _respondWriteFailure(
              pending,
              'File writes are disabled in read-only mode',
            ),
          );
        case AcpPendingPermission():
          if (_effectivePermissionPolicyForRequest(pending.permission) !=
              AcpPermissionPolicy.readOnly) {
            continue;
          }
          final decision =
              AcpPermissionPolicyEvaluator.evaluateReadOnlyPermissionRequest(
                request: pending.permission,
                tracked: _toolCallPathTracker.lookup(
                  pending.sessionId,
                  pending.permission.toolCall.toolCallId,
                ),
              );
          if (!decision.autoDeny) continue;
          registry.remove(pending.id);
          _diagnostics.info(
            'acp.capability',
            'permission_auto_denied',
            fields: {
              'policy': AcpPermissionPolicy.readOnly.name,
              'outcome': decision.selectedOption != null
                  ? 'selected'
                  : 'cancelled',
            },
          );
          unawaited(
            _respondReadOnlyDeniedPermission(pending, decision.selectedOption),
          );
        case AcpPendingElicitation():
          break;
      }
    }
  }

  /// Overrides Ask/YOLO behavior for one ACP session sharing this bridge.
  void setSessionAutoApprovePermissions(
    String sessionId, {
    required bool enabled,
  }) => setSessionPermissionPolicy(
    sessionId,
    enabled ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask,
  );

  /// Whether other devices may be attached to this bridge at the same time,
  /// each with chats of its own. Set by whoever attaches this service.
  bool Function() sharesBridge = () => false;

  /// Whether a chat this device has open on the bridge shows requests about
  /// a session: the chat's own, a subagent's, or a stored session loading in
  /// its place. Set by whoever attaches this service.
  bool Function(String sessionId) hasChatFor = (_) => true;

  /// Optional live fallback policy for a session with no explicit per-session
  /// override on a non-shared bridge, so policy toggles on the parent session
  /// apply immediately even to subagents that ask before being admitted.
  AcpPermissionPolicy? Function(String sessionId)? fallbackPermissionPolicy;

  /// Active permission policy for [sessionId].
  ///
  /// A session with no policy of its own gets [fallbackPermissionPolicy] or
  /// [permissionPolicy], except on a bridge other devices share. There this
  /// device asks about every session that no chat it has open shows. Such a
  /// session may be open on another device, where it answers to the choice
  /// made on that device. That covers a session this device never set up, and
  /// one whose chat it detached while another of its chats keeps the
  /// connection, which keeps its policy for when it reattaches. The device
  /// shows no request for such a session, which leaves the answer to a device
  /// that does.
  AcpPermissionPolicy permissionPolicyForSession(String sessionId) {
    final own = _sessionPermissionPolicies[sessionId];
    if (!sharesBridge()) {
      return own ??
          fallbackPermissionPolicy?.call(sessionId) ??
          permissionPolicy;
    }
    return own != null && hasChatFor(sessionId) ? own : AcpPermissionPolicy.ask;
  }

  /// Records a `tool_call` or `tool_call_update` for fail-closed workspace
  /// containment evaluation under [AcpPermissionPolicy.autoAcceptEdits].
  void observeToolCallUpdate(String sessionId, AcpToolCallUpdate update) =>
      _toolCallPathTracker.observe(
        sessionId,
        update,
        isPosix: _isPosixForSession(sessionId),
      );

  /// Records an incremental `tool_call_content_chunk` for fail-closed workspace
  /// containment evaluation under [AcpPermissionPolicy.autoAcceptEdits].
  void observeToolCallContentChunk(
    String sessionId,
    AcpToolCallContentChunkUpdate update,
  ) => _toolCallPathTracker.observeContentChunk(
    sessionId,
    update,
    isPosix: _isPosixForSession(sessionId),
  );

  /// Clears tracked tool-call metadata for [sessionId] (such as an ended
  /// child or synthetic `copilot-task:*` session) without cancelling terminals
  /// or pending requests.
  void clearTrackedToolCalls(String sessionId) {
    if (sessionId.isEmpty) return;
    _toolCallPathTracker.clearSession(sessionId);
  }

  AcpMcpOverAcpBridge? _mcpBridge;

  /// Whether an MCP-over-ACP bridge has been initialized on this service.
  bool get hasMcpBridge => _mcpBridge != null;

  /// Dual-revision MCP-over-ACP bridge handling `mcp/message`, `mcp/connect`,
  /// and `mcp/disconnect` requests and notifications while attached.
  AcpMcpOverAcpBridge get mcpBridge => _mcpBridge ??= AcpMcpOverAcpBridge(
    sendNotification: _sendMcpNotification,
  );

  Future<void> _sendMcpNotification(AcpJsonMap params) async {
    final client = _attachedClient;
    if (client == null || _closed) return;
    await client.sendMcpNotification(params);
  }

  /// Resource limits for this service.
  final AcpClientCapabilityLimits limits;

  final DiagnosticsLogger _diagnostics;
  final _terminalActivity = ValueNotifier<int>(0);

  /// Signals terminal starts, exits and releases, independently of output chunks.
  Listenable get terminalActivity => _terminalActivity;

  /// Live terminal commands on this attachment, scoped to their owning session.
  Iterable<AcpRunningTerminal> get runningTerminals sync* {
    for (final terminal in _terminals.values) {
      final display = terminal.display.value;
      if (display != null && !display.exited && !display.released) {
        yield (
          sessionId: terminal.sessionId,
          terminalId: display.terminalId,
          command: display.command,
        );
      }
    }
  }

  final _terminals = <String, _ManagedAcpTerminal>{};
  // Insertion-ordered so the least recently requested display is evicted
  // first. Displays outlive `terminal/release`: the chat keeps showing output.
  final _terminalDisplays = <String, ValueNotifier<AcpTerminalDisplay?>>{};
  var _terminalReservations = 0;
  // Routing outlives the stream callback. Permanent teardown invalidates these
  // continuations before awaiting cleanup; soft detach deliberately keeps them.
  final _activeRequests = <AcpJsonRpcServerRequest, String?>{};
  // Count overlapping teardowns so admission resumes only after all finish.
  final _closingSessions = <String, int>{};
  var _closed = false;
  AcpClient? _attachedClient;
  StreamSubscription<AcpJsonRpcServerRequest>? _subscription;
  StreamSubscription<AcpRequestId>? _cancellationSubscription;
  StreamSubscription<String>? _elicitationCompletionSubscription;
  StreamSubscription<AcpExtensionNotification>?
  _extensionNotificationSubscription;
  StreamSubscription<AcpSessionNotification>? _updatesSubscription;
  final _unpresentedElicitationTimers = <String, Timer>{};
  var _nextTerminalId = 0;
  // Unique to this service, so a tool card restored from an earlier
  // connection never resolves to a new terminal that restarted the count.
  final _terminalIdPrefix = 'acp-terminal-${_randomToken128()}';

  /// Capabilities that are safe to advertise for this service instance.
  ///
  /// `auth.terminal` is always advertised: MonkeySSH knows the provider's
  /// exact launch argv and host, so it can rerun that agent program in an
  /// interactive SSH terminal. The legacy `_meta['terminal-auth']` flag stays
  /// for adapters that predate the stable capability.
  AcpClientCapabilities get capabilities => AcpClientCapabilities(
    sessionActivity: true,
    // The chat offers suggestions above the composer, and forks at cursors
    // and rewinds to them from the transcript (session state and timeline
    // track them).
    promptSuggestions: true,
    cursors: true,
    rewind: true,
    terminalAuth: true,
    meta: const <String, Object?>{
      'steering': <String, Object?>{'supported': true},
      'subagent-transcript': true,
      'terminal-auth': true,
      'terminal_output': true,
      kGrokIncrementalOutputCapability: true,
      kA2uiExtensionId: <String, Object?>{},
      kMcpUiExtensionId: <String, Object?>{
        'mimeTypes': <String>[kMcpUiHtmlMimeType],
      },
    },
    fileSystem: fileSystem == null
        ? null
        : const AcpFileSystemCapabilities(
            readTextFile: true,
            writeTextFile: true,
          ),
    terminal: terminalExecutor != null,
    elicitationForm: true,
    elicitationUrl: true,
  );

  /// What a bridge announces to an agent it starts while this client is away:
  /// [capabilities] without file access, terminals, or client-hosted
  /// MCP-over-ACP, which only an attached client can serve. Such an agent uses
  /// its own tools for both.
  AcpClientCapabilities get unattendedCapabilities {
    final attended = capabilities;
    final unattendedMeta = Map<String, Object?>.of(attended.meta)
      ..remove('mcp');
    final unattendedExtensions = Map<String, Object?>.of(attended.extensions)
      ..remove('mcp');
    return AcpClientCapabilities(
      sessionActivity: attended.sessionActivity,
      promptSuggestions: attended.promptSuggestions,
      cursors: attended.cursors,
      rewind: attended.rewind,
      booleanConfigOptions: attended.booleanConfigOptions,
      terminalAuth: attended.terminalAuth,
      elicitationForm: attended.elicitationForm,
      elicitationUrl: attended.elicitationUrl,
      meta: unattendedMeta,
      extensions: unattendedExtensions,
    );
  }

  /// Most terminal displays retained, including released terminals.
  static const maxRetainedTerminalDisplays = 64;

  /// Live display of terminal [terminalId] in [sessionId], for tool calls
  /// that embed it.
  ///
  /// Returns a listenable whose value stays `null` until this client runs a
  /// matching terminal, so a tool call may subscribe before `terminal/create`
  /// completes. The value survives `terminal/release`.
  ValueListenable<AcpTerminalDisplay?> terminalDisplay(
    String sessionId,
    String terminalId,
  ) => _terminalDisplayNotifier(sessionId, terminalId);

  ValueNotifier<AcpTerminalDisplay?> _terminalDisplayNotifier(
    String sessionId,
    String terminalId,
  ) {
    final key = '$sessionId\u0000$terminalId';
    final notifier =
        _terminalDisplays.remove(key) ??
        ValueNotifier<AcpTerminalDisplay?>(null);
    _terminalDisplays[key] = notifier;
    if (_terminalDisplays.length > maxRetainedTerminalDisplays) {
      final live = <ValueNotifier<AcpTerminalDisplay?>>{
        for (final terminal in _terminals.values) terminal.display,
      };
      _terminalDisplays.entries
          .where((entry) => !live.contains(entry.value))
          .map((entry) => entry.key)
          .take(_terminalDisplays.length - maxRetainedTerminalDisplays)
          .toList(growable: false)
          .forEach(_terminalDisplays.remove);
    }
    return notifier;
  }

  /// Whether this capability service has been permanently closed.
  bool get isClosed => _closed;

  /// Starts routing server requests from [client].
  ///
  /// Detaching only cancels the stream subscription. It deliberately keeps
  /// [registry] and terminals alive for bridge replay after reconnect. See
  /// [takeOverWaitingRequests] for what the bridge does not replay.
  void attach(AcpClient client) {
    if (_closed) throw StateError('ACP capability service is closed');
    _attachedClient = client;
    _subscription?.cancel();
    _cancellationSubscription?.cancel();
    _elicitationCompletionSubscription?.cancel();
    _extensionNotificationSubscription?.cancel();
    _updatesSubscription?.cancel();
    _cancellationSubscription = client.serverRequestCancellations.listen(
      _onServerRequestCancelled,
    );
    _elicitationCompletionSubscription = client.elicitationCompletions.listen(
      _onElicitationCompleted,
    );
    _extensionNotificationSubscription = client.extensionNotifications.listen(
      _onExtensionNotification,
    );
    _updatesSubscription = client.updates.listen(_onSessionUpdate);
    _subscription = client.serverRequests.listen(_handle);
  }

  /// Answers what still waits in [registry] through the attached client.
  ///
  /// A bridge that goes on where an earlier connection ended does not send a
  /// request again that it had delivered, though it still waits for the
  /// answer. Call this once the bridge has replayed what was missed: requests
  /// that were settled meanwhile are gone from the registry then, and those
  /// it did send again have their new channel already.
  void takeOverWaitingRequests() {
    final client = _attachedClient;
    if (client == null) return;
    registry
        ._rebind(client.connection)
        .whereType<AcpPendingElicitation>()
        .forEach(_cancelIfUnpresented);
  }

  /// Attaches to [client] and initializes it with exactly these capabilities,
  /// optionally merging [extraCapabilitiesMeta] into `_meta`.
  Future<AcpInitializeResult> initialize(
    AcpClient client, {
    Duration? timeout,
    AcpJsonMap extraCapabilitiesMeta = const <String, Object?>{},
  }) {
    attach(client);
    final advertised = extraCapabilitiesMeta.isEmpty
        ? capabilities
        : capabilities.withMetaExtras(extraCapabilitiesMeta);
    return client.initialize(capabilities: advertised, timeout: timeout);
  }

  /// Stops receiving requests without cancelling retained user decisions.
  Future<void> detach() async {
    _attachedClient = null;
    await _subscription?.cancel();
    _subscription = null;
    await _cancellationSubscription?.cancel();
    _cancellationSubscription = null;
    await _elicitationCompletionSubscription?.cancel();
    _elicitationCompletionSubscription = null;
    await _extensionNotificationSubscription?.cancel();
    _extensionNotificationSubscription = null;
    await _updatesSubscription?.cancel();
    _updatesSubscription = null;
    // A retained request-scoped elicitation restarts its no-viewer deadline
    // when the next connection takes it over or the bridge replays it.
    for (final timer in _unpresentedElicitationTimers.values) {
      timer.cancel();
    }
    _unpresentedElicitationTimers.clear();
  }

  /// Explicitly destroys session-owned terminal resources and pending requests.
  Future<void> close() async {
    _closed = true;
    _activeRequests.clear();
    await detach();
    await _mcpBridge?.dispose();
    await Future.wait<void>(
      _terminals.values.map((terminal) => terminal.release()),
    );
    _terminals.clear();
    _terminalActivity.value++;
    _terminalDisplays.clear();
    _sessionPermissionPolicies.clear();
    _sessionPolicyRevisions.clear();
    _sessionRootRevisions.clear();
    _toolCallPathTracker.clear();
    await registry.close();
  }

  /// Invalidates in-flight work and dismisses decisions for a cancelled turn.
  /// Later requests on the same session can use its existing workspace again.
  Future<void> cancelSessionRequests(String sessionId) {
    _activeRequests.removeWhere((_, owner) => owner == sessionId);
    return registry.cancelForSession(sessionId);
  }

  /// Cancels and removes only the pending permission/write requests that
  /// belong to [sessionId], leaving any other session sharing this bridge
  /// attachment (for example a fork) untouched.
  ///
  /// Use this when explicitly stopping/deleting one session on a bridge that
  /// other live sessions still use: closing the whole capability service
  /// with [close] would incorrectly cancel those other sessions' pending
  /// requests too and stop routing their `fs`/`terminal` requests.
  ///
  /// Rejects new requests for this session until all overlapping teardowns
  /// finish. The session may resume on this bridge afterward.
  Future<void> closeSession(String sessionId) async {
    _closingSessions.update(sessionId, (count) => count + 1, ifAbsent: () => 1);
    try {
      _activeRequests.removeWhere((_, owner) => owner == sessionId);
      _sessionPermissionPolicies.remove(sessionId);
      _sessionPolicyRevisions.remove(sessionId);
      _sessionRootRevisions.remove(sessionId);
      _toolCallPathTracker.clearSession(sessionId);
      _sessionAllowedRoots.remove(sessionId);
      _rootSessionIds.remove(sessionId);
      _canonicalRoots.remove(sessionId);
      final owned = _terminals.entries
          .where((entry) => entry.value.sessionId == sessionId)
          .toList(growable: false);
      for (final entry in owned) {
        _terminals.remove(entry.key);
      }
      if (owned.isNotEmpty && !_closed) _terminalActivity.value++;
      await Future.wait<void>(owned.map((entry) => entry.value.release()));
      _terminalDisplays.removeWhere(
        (key, _) => key.startsWith('$sessionId\u0000'),
      );
      await registry.cancelForSession(sessionId);
    } finally {
      final remaining = _closingSessions[sessionId]! - 1;
      if (remaining == 0) {
        _closingSessions.remove(sessionId);
      } else {
        _closingSessions[sessionId] = remaining;
      }
    }
  }

  /// Returns a pending write body for explicit in-memory review only.
  String? pendingWriteContent(String requestId) {
    final pending = registry._requests[requestId];
    return pending is AcpPendingFileWrite ? pending.content : null;
  }

  final _approvingWrites = <AcpPendingFileWrite>{};

  /// Approves a pending write after explicit user confirmation.
  Future<void> approveWrite(String requestId) async {
    final pending = registry._requests[requestId];
    if (pending is! AcpPendingFileWrite || fileSystem == null) {
      throw StateError('No pending file write for request');
    }
    // Nothing could tell the agent that the file was written.
    if (pending.request.isStranded) throw const AcpConnectionClosedException();
    if (!_approvingWrites.add(pending)) {
      throw StateError('Write approval already in progress');
    }
    try {
      // Only the answer is missing, whatever has become of the path since.
      if (pending.isStarted) return await pending.report(limits.fileTimeout);
      if (permissionPolicyForSession(pending.sessionId) ==
          AcpPermissionPolicy.readOnly) {
        throw const AcpClientCapabilityException(
          'File writes are disabled in read-only mode',
        );
      }
      final path = await _validatedPath(
        pending.path,
        sessionId: pending.sessionId,
        forWrite: true,
      );
      if (_closed ||
          _closingSessions.containsKey(pending.sessionId) ||
          pending.request.isAnswered ||
          !identical(registry._requests[requestId], pending)) {
        throw const AcpClientCapabilityException('Request was cancelled');
      }
      if (permissionPolicyForSession(pending.sessionId) ==
          AcpPermissionPolicy.readOnly) {
        throw const AcpClientCapabilityException(
          'File writes are disabled in read-only mode',
        );
      }
      if (path != pending.path) {
        throw const AcpClientCapabilityException('Write target changed');
      }
      await pending.approve(
        () => _writeFile(path, pending.content),
        timeout: limits.fileTimeout,
      );
    } on TimeoutException {
      await _respondWriteFailure(pending, 'Remote operation timed out');
      rethrow;
    } on AcpClientCapabilityException catch (error) {
      await _respondWriteFailure(pending, error.message);
      rethrow;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.capability',
        'write_failed',
        fields: {'errorType': error.runtimeType},
      );
      await _respondWriteFailure(pending, 'Remote operation failed');
      rethrow;
    } finally {
      _approvingWrites.remove(pending);
      if (identical(registry._requests[requestId], pending)) {
        _forgetAnswered(pending);
      }
    }
  }

  /// Rejects a file write that was not started.
  Future<void> rejectWrite(String requestId) async {
    final pending = registry._requests[requestId];
    if (pending is! AcpPendingFileWrite) {
      throw StateError('No pending file write for request');
    }
    // Too late: the agent hears what came of it.
    if (pending.isStarted) return approveWrite(requestId);
    try {
      await pending.reject();
    } finally {
      _forgetAnswered(pending);
    }
  }

  /// Answers a permission request with an exact agent option ID.
  Future<void> selectPermission(String requestId, String optionId) async {
    final pending = registry._requests[requestId];
    if (pending is! AcpPendingPermission) {
      throw StateError('No pending permission for request');
    }
    final chosen = pending.permission.options
        .where((option) => option.id == optionId)
        .firstOrNull;
    if (chosen != null &&
        (chosen.kind == AcpPermissionOptionKind.allowOnce ||
            chosen.kind == AcpPermissionOptionKind.allowAlways) &&
        _effectivePermissionPolicyForRequest(pending.permission) ==
            AcpPermissionPolicy.readOnly) {
      final decision =
          AcpPermissionPolicyEvaluator.evaluateReadOnlyPermissionRequest(
            request: pending.permission,
            tracked: _toolCallPathTracker.lookup(
              pending.sessionId,
              pending.permission.toolCall.toolCallId,
            ),
          );
      if (decision.autoDeny) {
        try {
          await _respondReadOnlyDeniedPermission(
            pending,
            decision.selectedOption,
          );
        } finally {
          registry.remove(requestId);
        }
        throw const AcpClientCapabilityException(
          'Allowing non-read operations is disabled in read-only mode',
        );
      }
    }
    // Validation is synchronous. Keep an unanswered request if it fails.
    final response = pending.select(optionId);
    try {
      await response;
    } finally {
      _forgetAnswered(pending);
    }
  }

  /// Cancels an outstanding permission request.
  Future<void> cancelPermission(String requestId) async {
    final pending = registry._requests[requestId];
    if (pending is! AcpPendingPermission) {
      throw StateError('No pending permission for request');
    }
    try {
      await pending.cancel();
    } finally {
      _forgetAnswered(pending);
    }
  }

  /// Accepts a pending elicitation.
  ///
  /// For a form, [content] must validate against the requested schema;
  /// otherwise this throws [ArgumentError] and the request stays pending. A
  /// URL consent sends no content and is then tracked in
  /// [AcpPendingRequestRegistry.awaitingElicitations] until the agent sends
  /// `elicitation/complete`. The caller opens the URL only after this returns.
  Future<void> acceptElicitation(
    String requestId, {
    Map<String, Object?>? content,
  }) async {
    final pending = _pendingElicitation(requestId);
    final elicitation = pending.elicitation;
    Map<String, Object?>? submitted;
    if (elicitation is AcpFormElicitation) {
      submitted = <String, Object?>{
        for (final entry in (content ?? const <String, Object?>{}).entries)
          if (entry.value != null) entry.key: entry.value,
      };
      if (!elicitation.canSubmit ||
          elicitation.validateContent(submitted).isNotEmpty) {
        throw ArgumentError('Elicitation content does not match the form');
      }
    }
    // An accepted URL is tracked before the answer is sent: the agent may
    // send elicitation/complete as soon as it reads the answer, and a
    // completion for an id not yet tracked would be ignored.
    final awaiting = elicitation is AcpUrlElicitation
        ? AcpAwaitingElicitation(
            elicitationId: elicitation.elicitationId,
            url: elicitation.url,
            sessionId: elicitation.scope.sessionId,
            acceptedAt: DateTime.now(),
          )
        : null;
    if (awaiting != null) registry.markAwaiting(awaiting);
    try {
      await pending.accept(submitted);
    } on Object {
      if (awaiting != null) registry.completeAwaiting(awaiting.elicitationId);
      rethrow;
    } finally {
      _forgetAnswered(pending);
    }
    _logElicitationResolved(elicitation, 'accept');
  }

  /// Declines a pending elicitation.
  Future<void> declineElicitation(String requestId) async {
    final pending = _pendingElicitation(requestId);
    try {
      await pending.decline();
    } finally {
      _forgetAnswered(pending);
    }
    _logElicitationResolved(pending.elicitation, 'decline');
  }

  /// Cancels a pending elicitation the user dismissed without choosing.
  Future<void> cancelElicitation(String requestId) async {
    final pending = _pendingElicitation(requestId);
    try {
      await pending.cancel();
    } finally {
      _forgetAnswered(pending);
    }
    _logElicitationResolved(pending.elicitation, 'cancel');
  }

  /// Stops showing that the user is finishing [elicitationId] in a browser.
  void dismissAwaitingElicitation(String elicitationId) =>
      registry.completeAwaiting(elicitationId);

  AcpPendingElicitation _pendingElicitation(String requestId) {
    final pending = registry._requests[requestId];
    if (pending is! AcpPendingElicitation) {
      throw StateError('No pending elicitation for request');
    }
    if (pending.request.isCancelled) {
      _forgetPending(requestId);
      throw StateError('No pending elicitation for request');
    }
    return pending;
  }

  /// Forgets [pending] once it has been answered.
  ///
  /// It stays when the connection had closed before the answer: the bridge
  /// still waits for one, and the next connection can carry it.
  void _forgetAnswered(AcpPendingClientRequest pending) {
    if (pending.request.isAnswered) _forgetPending(pending.id);
  }

  void _forgetPending(String requestId) {
    _unpresentedElicitationTimers.remove(requestId)?.cancel();
    registry.remove(requestId);
  }

  void _logElicitationResolved(
    AcpElicitationRequest elicitation,
    String action,
  ) {
    _diagnostics.info(
      'acp.capability',
      'elicitation_resolved',
      fields: {'mode': _elicitationMode(elicitation), 'action': action},
    );
  }

  void _onServerRequestCancelled(AcpRequestId requestId) {
    final key = acpPendingRequestKey(requestId);
    final pending = registry._requests[key];
    if (pending == null) return;
    _forgetPending(key);
    _diagnostics.info(
      'acp.capability',
      'request_cancelled_by_agent',
      fields: {
        'kind': switch (pending) {
          AcpPendingPermission() => 'permission',
          AcpPendingFileWrite() => 'write',
          AcpPendingElicitation() => 'elicitation',
        },
      },
    );
    // A request still bound to this connection was already answered with
    // -32800. One retained from an earlier attachment is answered best effort.
    if (!pending.request.isAnswered) {
      unawaited(_respondSafely(pending.request.respondCancelled));
    }
  }

  void _onElicitationCompleted(String elicitationId) {
    if (registry.completeAwaiting(elicitationId)) {
      _diagnostics.info('acp.capability', 'elicitation_completed');
    }
  }

  void _onExtensionNotification(AcpExtensionNotification notification) {
    if (_closed || notification.method != kAcpMcpMessageMethod) return;
    final bridge = _mcpBridge;
    if (bridge == null) return;
    unawaited(
      bridge.handleNotification(notification.method, notification.params),
    );
  }

  void _onSessionUpdate(AcpSessionNotification notification) {
    if (_closed) return;
    final isPosix = _isPosixForSession(notification.sessionId);
    switch (notification.update) {
      case final AcpToolCallUpdate update:
        _toolCallPathTracker.observe(
          notification.sessionId,
          update,
          isPosix: isPosix,
        );
      case final AcpToolCallContentChunkUpdate chunk:
        _toolCallPathTracker.observeContentChunk(
          notification.sessionId,
          chunk,
          isPosix: isPosix,
        );
      default:
        break;
    }
  }

  Future<void> _respondSafely(Future<void> Function() respond) async {
    try {
      await respond();
    } on Object {
      // A closed or replaced response channel cannot carry the answer.
    }
  }

  void _handle(AcpJsonRpcServerRequest request) {
    unawaited(_route(request));
  }

  Future<void> _route(AcpJsonRpcServerRequest request) async {
    final startedAt = DateTime.now();
    try {
      final sessionId = AcpJson.string(
        AcpJson.object(request.params) ?? const <String, Object?>{},
        'sessionId',
      );
      if (!_closed && !_closingSessions.containsKey(sessionId)) {
        _activeRequests[request] = sessionId;
      }
      _ensureRequestActive(request);
      switch (request.method) {
        case 'session/request_permission':
          await _permission(request);
        case 'fs/read_text_file':
          await _readTextFile(request);
        case 'fs/write_text_file':
          await _queueTextFileWrite(request);
        case 'terminal/create':
          await _createTerminal(request);
        case 'terminal/output':
          await _terminalOutput(request);
        case 'terminal/wait_for_exit':
          await _terminalWait(request);
        case 'terminal/kill':
          await _terminalKill(request);
        case 'terminal/release':
          await _terminalRelease(request);
        case 'elicitation/create':
          await _elicitation(request);
        case kAcpMcpMessageMethod:
        case kAcpMcpConnectMethod:
        case kAcpMcpDisconnectMethod:
          await mcpBridge.handleServerRequest(request);
        default:
          await request.respondError(-32601, 'Method not found');
      }
    } on AcpClientCapabilityException catch (error) {
      await _respondRequestError(request, error.message);
    } on TimeoutException {
      await _respondRequestError(request, 'Remote operation timed out');
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.capability',
        'request_failed',
        fields: {
          'methodCategory': _methodCategory(request.method),
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
          'errorType': error.runtimeType,
        },
      );
      await _respondRequestError(request, 'Remote operation failed');
    } finally {
      _activeRequests.remove(request);
    }
  }

  void _ensureRequestActive(AcpJsonRpcServerRequest request) {
    if (!_activeRequests.containsKey(request) || request.isCancelled) {
      throw const AcpClientCapabilityException('Request was cancelled');
    }
  }

  Future<void> _respondRequestError(
    AcpJsonRpcServerRequest request,
    String message,
  ) async {
    try {
      await request.respondError(-32000, message);
    } on Object {
      // Teardown may close the response channel or already answer the request.
    }
  }

  Future<void> _permission(AcpJsonRpcServerRequest request) async {
    final params = _objectParams(request);
    final permission = AcpPermissionRequest.fromJson(params);
    if (permission.sessionId.isEmpty || permission.options.isEmpty) {
      throw const AcpClientCapabilityException('Invalid permission request');
    }
    final sessionId = permission.sessionId;
    final toolCallId = permission.toolCall.toolCallId;
    final isPosix = _isPosixForSession(sessionId);
    final policy = _effectivePermissionPolicyForRequest(permission);
    final policyRevision = _sessionPolicyRevisions[sessionId] ?? 0;
    final rootSessionId = _rootSessionIds[sessionId];
    final sessionRootsRevision = _sessionRootRevisions[sessionId] ?? 0;
    final parentRootsRevision = rootSessionId == null
        ? 0
        : (_sessionRootRevisions[rootSessionId] ?? 0);
    final tracked = _toolCallPathTracker.lookup(sessionId, toolCallId);
    final toolCallRevision = _toolCallPathTracker.revisionFor(
      sessionId,
      toolCallId,
    );
    final decision =
        await AcpPermissionPolicyEvaluator.evaluatePermissionRequest(
          policy: policy,
          request: permission,
          tracked: tracked,
          isPosix: isPosix,
          isPathWithinWorkspace: (candidatePath) =>
              _isCandidatePathWithinWorkspace(
                candidatePath,
                sessionId: sessionId,
              ),
        );
    _ensureRequestActive(request);
    final currentRootSessionId = _rootSessionIds[sessionId];
    final latestEffectivePolicy = _effectivePermissionPolicyForRequest(
      permission,
    );
    final stateChanged =
        // Its chat may have been detached while the paths were checked.
        latestEffectivePolicy != policy ||
        (_sessionPolicyRevisions[sessionId] ?? 0) != policyRevision ||
        (_sessionRootRevisions[sessionId] ?? 0) != sessionRootsRevision ||
        currentRootSessionId != rootSessionId ||
        (currentRootSessionId != null &&
            (_sessionRootRevisions[currentRootSessionId] ?? 0) !=
                parentRootsRevision) ||
        _toolCallPathTracker.revisionFor(sessionId, toolCallId) !=
            toolCallRevision;
    if (latestEffectivePolicy == AcpPermissionPolicy.readOnly) {
      final latestDecision =
          AcpPermissionPolicyEvaluator.evaluateReadOnlyPermissionRequest(
            request: permission,
            tracked: _toolCallPathTracker.lookup(sessionId, toolCallId),
          );
      if (latestDecision.autoDeny) {
        final option = latestDecision.selectedOption;
        await request.respond(<String, Object?>{
          'outcome': option != null
              ? AcpSelectedPermissionOutcome(option.id).toJson()
              : const AcpCancelledPermissionOutcome().toJson(),
        });
        _diagnostics.info(
          'acp.capability',
          'permission_auto_denied',
          fields: {
            'policy': latestEffectivePolicy.name,
            'outcome': option != null ? 'selected' : 'cancelled',
          },
        );
        return;
      }
    } else if (!stateChanged &&
        decision.autoApprove &&
        decision.selectedOption != null) {
      final option = decision.selectedOption!;
      await request.respond(<String, Object?>{
        'outcome': AcpSelectedPermissionOutcome(option.id).toJson(),
      });
      _diagnostics.info(
        'acp.capability',
        'permission_auto_approved',
        fields: {'policy': policy.name, 'optionKind': option.kind.value},
      );
      return;
    }
    final registered = registry.register(
      AcpPendingPermission(request, permission),
    );
    if (registered == null) {
      _diagnostics.warning(
        'acp.capability',
        'pending_request_overflow',
        fields: {'kind': 'permission'},
      );
      await request.respond(<String, Object?>{
        'outcome': const AcpCancelledPermissionOutcome().toJson(),
      });
      return;
    }
    _diagnostics.info(
      'acp.capability',
      'permission_pending',
      fields: {'optionCount': permission.options.length},
    );
  }

  Future<bool> _isCandidatePathWithinWorkspace(
    String candidatePath, {
    required String sessionId,
  }) async {
    if (fileSystem == null) return false;
    final isPosix = _isPosixForSession(sessionId);
    if (AcpPermissionPolicyEvaluator.checkablePath(
          candidatePath,
          isPosix: isPosix,
        ) ==
        null) {
      return false;
    }
    final roots = _allowedRootsForSession(sessionId);
    final String absoluteCandidate;
    if (isPosix) {
      if (candidatePath.startsWith('/')) {
        absoluteCandidate = candidatePath;
      } else {
        // Fail closed on any parent traversal in relative paths before joining.
        if (candidatePath.split('/').any((s) => s == '..')) {
          return false;
        }
        if (roots.isEmpty) return false;
        absoluteCandidate = joinRemotePath(roots.first, candidatePath);
      }
    } else {
      // Windows host: reject UNC paths and drive-relative roots, and fail
      // closed on any parent traversal segment before converting to SFTP form.
      if (candidatePath.startsWith(r'\\')) return false;
      if (candidatePath.split(RegExp(r'[/\\]')).any((s) => s == '..')) {
        return false;
      }
      if (_isAcpWindowsDrivePath(candidatePath)) {
        final normalized = _normalizeAbsoluteInputPathForSftp(
          candidatePath,
          isPosix: false,
          roots: roots,
        );
        if (normalized == null) return false;
        absoluteCandidate = normalized;
      } else {
        if (candidatePath.startsWith('/') || candidatePath.startsWith(r'\')) {
          return false;
        }
        if (roots.isEmpty) return false;
        final relativePosix = candidatePath.replaceAll(r'\', '/');
        final normalizedRoot = _normalizeAbsoluteInputPathForSftp(
          roots.first,
          isPosix: false,
          roots: roots,
        );
        if (normalizedRoot == null) return false;
        absoluteCandidate = joinRemotePath(normalizedRoot, relativePosix);
      }
    }
    try {
      await _validatedPath(
        absoluteCandidate,
        sessionId: sessionId,
        forWrite: true,
      );
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _elicitation(AcpJsonRpcServerRequest request) async {
    final params = AcpJson.object(request.params);
    final AcpElicitationRequest elicitation;
    try {
      if (params == null) {
        throw const AcpElicitationRequestException('Invalid params');
      }
      if (utf8.encode(jsonEncode(params)).length >
          acpElicitationMaxRequestBytes) {
        throw const AcpElicitationRequestException(
          'Elicitation request is too large',
        );
      }
      final advertised = capabilities;
      elicitation = AcpElicitationRequest.parse(
        params,
        formSupported: advertised.elicitationForm,
        urlSupported: advertised.elicitationUrl,
      );
    } on AcpElicitationRequestException catch (error) {
      _diagnostics.warning(
        'acp.capability',
        'elicitation_rejected',
        fields: {'unsupportedMode': error.unsupportedMode},
      );
      await request.respondError(-32602, error.message);
      return;
    }
    _ensureRequestActive(request);
    final registered = registry.register(
      AcpPendingElicitation(request, elicitation),
    );
    if (registered == null) {
      _diagnostics.warning(
        'acp.capability',
        'pending_request_overflow',
        fields: {'kind': 'elicitation'},
      );
      await request.respond(const <String, Object?>{'action': 'cancel'});
      return;
    }
    _diagnostics.info(
      'acp.capability',
      'elicitation_pending',
      fields: {
        'mode': _elicitationMode(elicitation),
        'requestScoped': elicitation.scope.isRequestScoped,
        if (elicitation is AcpFormElicitation)
          'fieldCount': elicitation.schema.fields.length,
      },
    );
    _cancelIfUnpresented(registered);
  }

  /// Answers a request-scoped elicitation `cancel` if no session view starts
  /// mirroring the registry in time, so the agent's originating request never
  /// hangs on input nobody can see. Session-scoped requests wait for their
  /// session like permissions do.
  void _cancelIfUnpresented(AcpPendingElicitation pending) {
    if (!pending.isRequestScoped || registry.hasObservers) return;
    final key = pending.id;
    _unpresentedElicitationTimers.remove(key)?.cancel();
    _unpresentedElicitationTimers[key] = Timer(
      unpresentedElicitationTimeout,
      () {
        _unpresentedElicitationTimers.remove(key);
        if (_closed || registry.hasObservers) return;
        final current = registry._requests[key];
        if (current is! AcpPendingElicitation) return;
        registry.remove(key);
        _diagnostics.info('acp.capability', 'elicitation_unpresented');
        unawaited(_respondSafely(current.cancel));
      },
    );
  }

  Future<void> _readTextFile(AcpJsonRpcServerRequest request) async {
    final remoteFileSystem = fileSystem;
    if (remoteFileSystem == null) {
      throw const AcpClientCapabilityException(
        'Filesystem access is unavailable',
      );
    }
    final params = _objectParams(request);
    final sessionId = _requiredSessionId(params);
    final path = await _validatedPath(
      _requiredString(params, 'path'),
      sessionId: sessionId,
      forWrite: false,
    );
    _ensureRequestActive(request);
    final line = _optionalPositiveInteger(params, 'line');
    final limit = _optionalPositiveInteger(params, 'limit');
    final bytes = await remoteFileSystem
        .read(path, maxBytes: limits.maxFileBytes)
        .timeout(limits.fileTimeout);
    _ensureRequestActive(request);
    final content = _decodeUtf8(bytes);
    await request.respond(<String, Object?>{
      'content': _selectLines(content, line: line, limit: limit),
    });
  }

  Future<void> _queueTextFileWrite(AcpJsonRpcServerRequest request) async {
    if (fileSystem == null) {
      throw const AcpClientCapabilityException('File writes are unavailable');
    }
    final params = _objectParams(request);
    final sessionId = _requiredSessionId(params);
    final path = await _validatedPath(
      _requiredString(params, 'path'),
      sessionId: sessionId,
      forWrite: true,
    );
    _ensureRequestActive(request);
    final content = AcpJson.string(params, 'content');
    if (content == null) {
      throw const AcpClientCapabilityException('Invalid request parameters');
    }
    if (utf8.encode(content).length > limits.maxWriteBytes) {
      throw const AcpLimitExceededException(
        'Write exceeds the configured limit',
      );
    }
    final policy = permissionPolicyForSession(sessionId);
    if (policy == AcpPermissionPolicy.readOnly) {
      throw const AcpClientCapabilityException(
        'File writes are disabled in read-only mode',
      );
    }
    if (AcpPermissionPolicyEvaluator.shouldAutoApproveValidatedWrite(policy)) {
      await _writeFile(path, content).timeout(limits.fileTimeout);
      _ensureRequestActive(request);
      await request.respond();
      _diagnostics.info(
        'acp.capability',
        'write_auto_approved',
        fields: {'policy': policy.name},
      );
      return;
    }
    final registered = registry.register(
      AcpPendingFileWrite(
        request: request,
        sessionId: sessionId,
        path: path,
        content: content,
      ),
    );
    if (registered == null) {
      _diagnostics.warning(
        'acp.capability',
        'pending_request_overflow',
        fields: {'kind': 'write'},
      );
      await request.respondError(-32000, 'Too many pending requests');
      return;
    }
    _diagnostics.info('acp.capability', 'write_pending');
  }

  Future<void> _writeFile(String path, String content) async {
    final bytes = Uint8List.fromList(utf8.encode(content));
    if (bytes.length > limits.maxWriteBytes) {
      throw const AcpLimitExceededException(
        'Write exceeds the configured limit',
      );
    }
    await fileSystem!.write(path, bytes);
  }

  Future<void> _createTerminal(AcpJsonRpcServerRequest request) async {
    final executor = terminalExecutor;
    if (executor == null) {
      throw const AcpClientCapabilityException(
        'Terminal access is unavailable',
      );
    }
    final params = _objectParams(request);
    final sessionId = _requiredSessionId(params);
    if (permissionPolicyForSession(sessionId) == AcpPermissionPolicy.readOnly) {
      throw const AcpClientCapabilityException(
        'Terminal commands are disabled in read-only mode',
      );
    }
    final command = _requiredString(params, 'command');
    final arguments = _stringList(params['args'], 'args');
    final environment = _environment(params['env']);
    if (environment.length > limits.maxEnvironmentVariables) {
      throw const AcpLimitExceededException('Too many environment variables');
    }
    final requestedCwd = params['cwd'] == null
        ? (_rootSessionIds.containsKey(sessionId)
              ? _allowedRootsForSession(sessionId).first
              : null)
        : _requiredString(params, 'cwd');
    final inputCharacters =
        command.length +
        arguments.fold<int>(0, (total, value) => total + value.length) +
        environment.entries.fold<int>(
          0,
          (total, entry) => total + entry.key.length + entry.value.length,
        ) +
        (requestedCwd?.length ?? 0);
    if (inputCharacters > limits.maxCommandCharacters) {
      throw const AcpLimitExceededException(
        'Terminal command exceeds the limit',
      );
    }
    final cwd = requestedCwd == null
        ? null
        : await _validatedPath(
            requestedCwd,
            sessionId: sessionId,
            forWrite: false,
          );
    final requestedOutputLimit = _optionalPositiveInteger(
      params,
      'outputByteLimit',
    );
    final outputLimit = requestedOutputLimit == null
        ? limits.maxTerminalOutputBytes
        : min(requestedOutputLimit, limits.maxTerminalOutputBytes);
    if (outputLimit <= 0) {
      throw const AcpLimitExceededException(
        'Terminal command exceeds the limit',
      );
    }
    final remoteCommand = buildAcpRemoteTerminalCommand(
      command: command,
      arguments: arguments,
      environment: environment,
      cwd: cwd,
      windows: executor is AcpSshTerminalExecutor && executor.remoteIsWindows,
    );
    if (remoteCommand.length > limits.maxCommandCharacters) {
      throw const AcpLimitExceededException(
        'Terminal command exceeds the limit',
      );
    }
    _ensureRequestActive(request);
    if (permissionPolicyForSession(sessionId) == AcpPermissionPolicy.readOnly) {
      throw const AcpClientCapabilityException(
        'Terminal commands are disabled in read-only mode',
      );
    }
    if (_terminals.length + _terminalReservations >= limits.maxTerminals) {
      throw const AcpLimitExceededException('Too many active terminals');
    }
    _terminalReservations++;
    final AcpTerminalProcess process;
    try {
      process = await executor.start(remoteCommand);
    } finally {
      _terminalReservations--;
    }
    if (!_activeRequests.containsKey(request) || request.isCancelled) {
      unawaited(process.kill());
      _ensureRequestActive(request);
    }
    if (permissionPolicyForSession(sessionId) == AcpPermissionPolicy.readOnly) {
      unawaited(process.kill());
      throw const AcpClientCapabilityException(
        'Terminal commands are disabled in read-only mode',
      );
    }
    final id = '$_terminalIdPrefix-${++_nextTerminalId}';
    final display = _terminalDisplayNotifier(sessionId, id)
      ..value = AcpTerminalDisplay(
        terminalId: id,
        command: _displayCommandLine(command, arguments),
        output: '',
      );
    final terminal = _ManagedAcpTerminal(
      sessionId,
      process,
      outputLimit,
      display: display,
    );
    _terminals[id] = terminal;
    _terminalActivity.value++;
    terminal
      ..start(
        onExit: () {
          if (!_closed) _terminalActivity.value++;
          _diagnostics.info(
            'acp.capability',
            'terminal_exited',
            fields: {'terminalCount': _terminals.length},
          );
        },
      )
      ..lifetimeTimer = Timer(
        limits.maxTerminalLifetime,
        () => unawaited(terminal.kill()),
      );
    await request.respond(<String, Object?>{'terminalId': id});
  }

  Future<void> _terminalOutput(AcpJsonRpcServerRequest request) async {
    final terminal = _terminalFor(request);
    await request.respond(terminal.output());
  }

  Future<void> _terminalWait(AcpJsonRpcServerRequest request) async {
    final terminal = _terminalFor(request);
    await request.respond((await terminal.wait()).toJson());
  }

  Future<void> _terminalKill(AcpJsonRpcServerRequest request) async {
    final terminal = _terminalFor(request);
    await terminal.kill();
    await request.respond();
  }

  Future<void> _terminalRelease(AcpJsonRpcServerRequest request) async {
    final params = _objectParams(request);
    final sessionId = _requiredSessionId(params);
    final id = _requiredString(params, 'terminalId');
    final terminal = _terminals[id];
    if (terminal == null || terminal.sessionId != sessionId) {
      throw const AcpClientCapabilityException('Unknown terminal');
    }
    _terminals.remove(id);
    _terminalActivity.value++;
    await terminal.release();
    await request.respond();
  }

  _ManagedAcpTerminal _terminalFor(AcpJsonRpcServerRequest request) {
    final params = _objectParams(request);
    final sessionId = _requiredSessionId(params);
    final terminal = _terminals[_requiredString(params, 'terminalId')];
    if (terminal == null || terminal.sessionId != sessionId) {
      throw const AcpClientCapabilityException('Unknown terminal');
    }
    return terminal;
  }

  Future<void> _respondWriteFailure(
    AcpPendingFileWrite pending,
    String message,
  ) async {
    try {
      await pending.request.respondError(-32000, message);
    } on Object {
      // The bridge/session teardown may have already answered this request.
    }
  }

  /// How many times a path is checked again after its session's roots were
  /// replaced during the check.
  static const _maxWorkspaceRechecks = 2;

  /// Resolves [candidate] and checks it against the roots of [sessionId].
  ///
  /// The roots can be replaced while the path resolves. A chat registers its
  /// workspace just after its bridge replays a request the agent is still
  /// waiting on, for one. The path is then checked again against the roots
  /// now in force, so the request is neither failed nor allowed by roots that
  /// no longer apply.
  Future<String> _validatedPath(
    String candidate, {
    required String sessionId,
    required bool forWrite,
  }) async {
    for (var rechecks = 0; ; rechecks++) {
      try {
        return await _validatedPathOnce(
          candidate,
          sessionId: sessionId,
          forWrite: forWrite,
        );
      } on _WorkspaceChangedException {
        if (rechecks >= _maxWorkspaceRechecks) rethrow;
      }
    }
  }

  Future<String> _validatedPathOnce(
    String candidate, {
    required String sessionId,
    required bool forWrite,
  }) async {
    final isPosix = _isPosixForSession(sessionId);
    final rootSession = _rootSessionIds[sessionId];
    final policies = {
      for (final owner in [sessionId, ?rootSession])
        owner: _allowedRootsForSession(owner),
    };
    final normalized = _normalizeAbsoluteInputPathForSftp(
      candidate,
      isPosix: isPosix,
      roots: policies[sessionId] ?? const <String>[],
    );
    if (normalized == null || fileSystem == null) {
      throw const AcpClientCapabilityException('Path is not allowed');
    }
    try {
      final rawResolved = forWrite
          ? await fileSystem!.canonicalizeWritePath(normalized)
          : await fileSystem!.canonicalizeExistingPath(normalized);
      final resolved = _validateCanonicalSftpPath(
        rawResolved,
        isPosix: isPosix,
      );
      if (resolved == null) {
        throw const AcpClientCapabilityException('Path is not allowed');
      }
      for (final owner in policies.keys) {
        final canonicalRoots = await _canonicalRootsForSession(owner);
        final allowed = canonicalRoots.any(
          (root) =>
              _isCanonicalPathWithinRoot(resolved, root, isPosix: isPosix),
        );
        if (!allowed) {
          throw const AcpClientCapabilityException('Path is not allowed');
        }
      }
      if (rootSession != _rootSessionIds[sessionId] ||
          policies.entries.any(
            (p) => !identical(p.value, _allowedRootsForSession(p.key)),
          )) {
        throw const _WorkspaceChangedException();
      }
      return resolved;
    } on AcpClientCapabilityException {
      rethrow;
    } on Object {
      throw const AcpClientCapabilityException('Path is not allowed');
    }
  }
}

/// Builds a safely quoted command for a remote non-PTY SSH exec channel.
String buildAcpRemoteTerminalCommand({
  required String command,
  required List<String> arguments,
  required Map<String, String> environment,
  required String? cwd,
  required bool windows,
}) {
  if (windows) {
    final script = StringBuffer();
    for (final entry in environment.entries) {
      script
        ..write(r'$env:')
        ..write(entry.key)
        ..write('=')
        ..write(powerShellSingleQuote(entry.value))
        ..write(';');
    }
    if (cwd != null) {
      script
        ..write('Set-Location -LiteralPath ')
        ..write(powerShellSingleQuote(sftpPathToWindowsShellPath(cwd)))
        ..write(';');
    }
    script
      ..write('& ')
      ..write(powerShellSingleQuote(command));
    for (final argument in arguments) {
      script
        ..write(' ')
        ..write(powerShellSingleQuote(argument));
    }
    script.write(r';exit $LASTEXITCODE');
    return buildWindowsPowerShellCommand(script.toString());
  }
  final prefix = StringBuffer();
  if (cwd != null) {
    prefix
      ..write('cd -- ')
      ..write(shellEscapePosix(cwd))
      ..write(' && ');
  }
  for (final entry in environment.entries) {
    prefix
      ..write(entry.key)
      ..write('=')
      ..write(shellEscapePosix(entry.value))
      ..write(' ');
  }
  prefix.write(shellEscapePosix(command));
  for (final argument in arguments) {
    prefix
      ..write(' ')
      ..write(shellEscapePosix(argument));
  }
  return prefix.toString();
}

final class _SshAcpTerminalProcess implements AcpTerminalProcess {
  _SshAcpTerminalProcess(this._session, this._killGrace);

  final SSHSession _session;
  final Duration _killGrace;
  Future<void>? _killing;

  @override
  Stream<List<int>> get stderr => _session.stderr.cast<List<int>>();

  @override
  Stream<List<int>> get stdout => _session.stdout.cast<List<int>>();

  /// `SSHSession.close` only sends EOF, which a command that ignores stdin
  /// survives. Signal it, escalate, then destroy the channel, which also
  /// settles [waitForExit] when the server never acknowledges the signals.
  @override
  Future<void> kill() => _killing ??= () async {
    final exited = _session.waitForExit().then((_) => true);
    for (final signal in const [SSHSignal.TERM, SSHSignal.KILL]) {
      try {
        _session.kill(signal);
      } on Object {
        break;
      }
      if (await exited.timeout(_killGrace, onTimeout: () => false)) return;
    }
    _session.channel.destroy();
  }();

  @override
  Future<AcpTerminalExitStatus> waitForExit() async => AcpTerminalExitStatus(
    exitCode: await _session.waitForExit(),
    signal: _session.exitSignal?.signalName,
  );
}

final class _ManagedAcpTerminal {
  _ManagedAcpTerminal(
    this.sessionId,
    this._process,
    this._limit, {
    required this.display,
  });

  /// How often streamed output refreshes the chat's terminal display after the
  /// immediate leading-edge update.
  static const _displayInterval = Duration(milliseconds: 50);

  final String sessionId;
  final AcpTerminalProcess _process;
  final int _limit;

  /// Display snapshot shown in tool calls that embed this terminal.
  final ValueNotifier<AcpTerminalDisplay?> display;
  Timer? _displayTimer;
  var _displayFlushScheduled = false;
  var _displayDirty = false;
  final Queue<Uint8List> _outputChunks = Queue<Uint8List>();
  late final StreamSubscription<List<int>> _stdoutSubscription;
  late final StreamSubscription<List<int>> _stderrSubscription;
  Completer<AcpTerminalExitStatus>? _exit;
  AcpTerminalExitStatus? _exitStatus;
  Timer? lifetimeTimer;
  var _truncated = false;
  var _outputLength = 0;
  var _headOffset = 0;
  var _started = false;
  var _released = false;

  void start({required void Function() onExit}) {
    if (_started) return;
    _started = true;
    _stdoutSubscription = _process.stdout.listen(_append, onError: (_) {});
    _stderrSubscription = _process.stderr.listen(_append, onError: (_) {});
    _exit = Completer<AcpTerminalExitStatus>();
    unawaited(() async {
      try {
        final status = await _process.waitForExit();
        _exitStatus = status;
        if (!_exit!.isCompleted) _exit!.complete(status);
      } on Object {
        _exitStatus = const AcpTerminalExitStatus();
        if (!_exit!.isCompleted) _exit!.complete(_exitStatus);
      } finally {
        _publishDisplay();
        onExit();
      }
    }());
  }

  void _append(List<int> bytes) {
    if (bytes.isEmpty) return;
    final chunk = Uint8List.fromList(bytes);
    _outputChunks.addLast(chunk);
    _outputLength += chunk.length;
    if (_outputLength > _limit) {
      _truncated = true;
      var bytesToDiscard = _outputLength - _limit;
      while (bytesToDiscard > 0 && _outputChunks.isNotEmpty) {
        final first = _outputChunks.first;
        final available = first.length - _headOffset;
        if (bytesToDiscard < available) {
          _headOffset += bytesToDiscard;
          _outputLength -= bytesToDiscard;
          break;
        }
        _outputChunks.removeFirst();
        _outputLength -= available;
        bytesToDiscard -= available;
        _headOffset = 0;
      }
    }
    _scheduleDisplayPublish();
  }

  /// Leading-edge microtask + trailing-edge throttle: the first chunk (and any
  /// synchronous stdout/stderr pair in the same turn) publishes immediately,
  /// while rapid bursts coalesce into 50 ms frames.
  void _scheduleDisplayPublish() {
    _displayDirty = true;
    if (_displayTimer != null || _displayFlushScheduled) return;
    _displayFlushScheduled = true;
    scheduleMicrotask(() {
      _displayFlushScheduled = false;
      if (!_displayDirty) return;
      _publishDisplay(startCooldown: true);
    });
  }

  AcpJsonMap output() => <String, Object?>{
    'output': _outputText(),
    'truncated': _truncated,
    if (_exit?.isCompleted ?? false) 'exitStatus': _exitStatusJson(),
  };

  AcpJsonMap _exitStatusJson() => _exitStatus!.toJson();

  void _publishDisplay({bool startCooldown = false}) {
    _displayTimer?.cancel();
    _displayTimer = null;
    _displayDirty = false;
    final current = display.value;
    if (current == null) return;
    final exitStatus = _exitStatus;
    final tailBytes = min(_outputLength, kAcpTerminalDisplayMaxCharacters);
    display.value = current.copyWith(
      output: _outputText(maxBytes: tailBytes),
      truncated: _truncated || tailBytes < _outputLength,
      exited: exitStatus != null,
      exitCode: exitStatus?.exitCode,
      signal: exitStatus?.signal,
      released: _released,
    );
    if (startCooldown && exitStatus == null && !_released) {
      _displayTimer = Timer(_displayInterval, () {
        _displayTimer = null;
        if (_displayDirty) {
          _publishDisplay(startCooldown: true);
        }
      });
    }
  }

  /// Decodes the retained output, or only its last [maxBytes] when given.
  String _outputText({int? maxBytes}) {
    if (_outputLength == 0) return '';
    var skip = maxBytes == null ? 0 : max(0, _outputLength - maxBytes);
    final bytes = BytesBuilder(copy: false);
    var isFirst = true;
    for (final chunk in _outputChunks) {
      final start = isFirst ? _headOffset : 0;
      isFirst = false;
      final available = chunk.length - start;
      if (skip >= available) {
        skip -= available;
        continue;
      }
      final from = start + skip;
      skip = 0;
      bytes.add(from > 0 ? Uint8List.sublistView(chunk, from) : chunk);
    }
    final flattened = bytes.takeBytes();
    final start = _utf8SuffixStart(flattened);
    final end = _utf8SuffixEnd(flattened, start);
    return utf8.decode(
      Uint8List.sublistView(flattened, start, end),
      allowMalformed: true,
    );
  }

  int _utf8SuffixStart(Uint8List bytes) {
    var start = 0;
    while (start < bytes.length && (bytes[start] & 0xc0) == 0x80) {
      start += 1;
    }
    return start;
  }

  int _utf8SuffixEnd(Uint8List bytes, int start) {
    var leadingIndex = bytes.length - 1;
    while (leadingIndex >= start && (bytes[leadingIndex] & 0xc0) == 0x80) {
      leadingIndex -= 1;
    }
    if (leadingIndex < start) return start;
    final leadingByte = bytes[leadingIndex];
    final expectedLength = switch (leadingByte) {
      >= 0xf0 && <= 0xf4 => 4,
      >= 0xe0 && <= 0xef => 3,
      >= 0xc2 && <= 0xdf => 2,
      _ => 1,
    };
    return bytes.length - leadingIndex < expectedLength
        ? leadingIndex
        : bytes.length;
  }

  Future<AcpTerminalExitStatus> wait() => _exit!.future;

  Future<void> kill() async {
    if (_exit!.isCompleted) return;
    await _process.kill();
    // An abandoned process may never report; settle local waiters anyway.
    if (!_exit!.isCompleted) {
      _exit!.complete(_exitStatus = const AcpTerminalExitStatus());
      _publishDisplay();
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    lifetimeTimer?.cancel();
    // Released output is gone, so escalation need not delay the response.
    unawaited(kill());
    await Future.wait<void>([
      _stdoutSubscription.cancel(),
      _stderrSubscription.cancel(),
    ]);
    _publishDisplay();
  }
}

/// Formats an agent's terminal command for display, quoting arguments that
/// would otherwise read ambiguously.
String _displayCommandLine(String command, List<String> arguments) {
  String quote(String value) {
    if (value.isNotEmpty && !RegExp(r"""[\s'"\\$`]""").hasMatch(value)) {
      return value;
    }
    return shellEscapePosix(value);
  }

  return [command, ...arguments.map(quote)].join(' ');
}

AcpJsonMap _objectParams(AcpJsonRpcServerRequest request) {
  final params = AcpJson.object(request.params);
  if (params == null) {
    throw const AcpClientCapabilityException('Invalid request parameters');
  }
  return params;
}

String _requiredString(AcpJsonMap params, String name) {
  final value = AcpJson.string(params, name);
  if (value == null || value.isEmpty) {
    throw const AcpClientCapabilityException('Invalid request parameters');
  }
  return value;
}

String _requiredSessionId(AcpJsonMap params) =>
    _requiredString(params, 'sessionId');

int? _optionalPositiveInteger(AcpJsonMap params, String name) {
  if (params[name] == null) return null;
  final value = AcpJson.integer(params, name);
  if (value == null || value < 1) {
    throw const AcpClientCapabilityException('Invalid request parameters');
  }
  return value;
}

List<String> _stringList(Object? raw, String name) {
  if (raw == null) return const <String>[];
  if (raw is! List || raw.any((item) => item is! String)) {
    throw AcpClientCapabilityException('Invalid $name');
  }
  return List<String>.unmodifiable(raw.cast<String>());
}

Map<String, String> _environment(Object? raw) {
  if (raw == null) return const <String, String>{};
  if (raw is! List) {
    throw const AcpClientCapabilityException('Invalid env');
  }
  final environment = <String, String>{};
  for (final item in raw) {
    final value = AcpJson.object(item);
    final name = value == null ? null : AcpJson.string(value, 'name');
    final content = value == null ? null : AcpJson.string(value, 'value');
    if (name == null ||
        content == null ||
        !RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name)) {
      throw const AcpClientCapabilityException('Invalid env');
    }
    environment[name] = content;
  }
  return Map<String, String>.unmodifiable(environment);
}

String _decodeUtf8(Uint8List bytes) {
  try {
    return utf8.decode(bytes, allowMalformed: false);
  } on FormatException {
    throw const AcpClientCapabilityException('File is not valid UTF-8 text');
  }
}

String _selectLines(String content, {int? line, int? limit}) {
  if (line == null && limit == null) return content;
  final lines = const LineSplitter().convert(content);
  final start = (line ?? 1) - 1;
  if (start >= lines.length) return '';
  final end = limit == null ? lines.length : min(lines.length, start + limit);
  final selected = lines.sublist(start, end).join('\n');
  return selected.isEmpty ? selected : '$selected\n';
}

String _methodCategory(String method) => method.split('/').first;

String _elicitationMode(AcpElicitationRequest elicitation) =>
    switch (elicitation) {
      AcpFormElicitation() => 'form',
      AcpUrlElicitation() => 'url',
    };

/// 128 random bits as hex, enough that two services never share a prefix.
String _randomToken128() {
  final random = Random.secure();
  return [
    for (var word = 0; word < 4; word++)
      random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'),
  ].join();
}
