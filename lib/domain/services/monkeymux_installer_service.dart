import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:archive/archive.dart' show XzChunkedDecoder;
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'command_output_marker_reader.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_windows_cleanup.dart';
import 'remote_file_service.dart';
import 'serial_task_queue.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';
import 'yielding_upload.dart';

/// Asset path for the bundled MonkeyMux binary manifest.
const monkeyMuxManifestAssetPath = 'assets/monkeymux/manifest.json';

const _monkeyMuxInstallTimeout = Duration(seconds: 20);
const _macLauncherCurrent = 'launcher-current';
const _monkeyMuxExecStartMarker = '__monkeymux_exec_start__';
const _monkeyMuxExecMarker = '__monkeymux_exec_done__';
const _helperCheckMarker = '__monkeymux_helper_check__';

// Match the release packager. A remote executable with a different checksum
// may report its version only after its Developer ID identity checks out.
const _macRequirement =
    'identifier "xyz.depollsoft.monkeyssh.monkeymux" and anchor apple generic '
    'and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
    'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
    'and certificate leaf[subject.OU] = "43AWMS3YJX"';
const _verifyMacHelper =
    "/usr/bin/codesign --verify --strict -R='$_macRequirement'";

/// Discovery also runs before the install dialog. Skip the mutable alias and
/// use only verified archives for signed builds, including deferred sessions.
const monkeyMuxCheckDiscoveredMacHelper =
    r'case "$helper" in */monkeymux/current/darwin-*/monkeymux) continue ;; '
    '*/monkeymux/signed-*/darwin-*/monkeymux) '
    r'[ ! -L "$helper" ] && '
    '$_verifyMacHelper '
    r'"$helper" 2>/dev/null || continue ;; esac; ';

/// Provides the app-bundled MonkeyMux binary manifest.
final monkeyMuxManifestProvider = FutureProvider<MonkeyMuxManifest>(
  (ref) => MonkeyMuxManifest.load(),
);

/// Installs and verifies MonkeyMux helpers on remote SSH hosts.
final monkeyMuxInstallerServiceProvider = Provider<MonkeyMuxInstallerService>(
  (ref) => MonkeyMuxInstallerService(
    manifestFuture: ref.watch(monkeyMuxManifestProvider.future),
    remoteFileService: ref.watch(remoteFileServiceProvider),
  ),
);

/// Parsed MonkeyMux asset manifest.
class MonkeyMuxManifest {
  /// Creates a parsed MonkeyMux asset manifest.
  const MonkeyMuxManifest({required this.version, required this.entries});

  /// Parses a manifest JSON object.
  factory MonkeyMuxManifest.fromJson(Map<String, Object?> json) {
    final entriesJson = json['entries'];
    return MonkeyMuxManifest(
      version: json['version'] as String? ?? '',
      entries: entriesJson is List
          ? entriesJson
                .whereType<Map<String, Object?>>()
                .map(MonkeyMuxManifestEntry.fromJson)
                .toList(growable: false)
          : const <MonkeyMuxManifestEntry>[],
    );
  }

  /// Loads the default bundled manifest.
  static Future<MonkeyMuxManifest> load({AssetBundle? assetBundle}) async {
    final bundle = assetBundle ?? rootBundle;
    final jsonText = await bundle.loadString(monkeyMuxManifestAssetPath);
    return MonkeyMuxManifest.fromJson(
      jsonDecode(jsonText) as Map<String, Object?>,
    );
  }

  /// Version shared by all manifest entries.
  final String version;

  /// Bundled platform binaries.
  final List<MonkeyMuxManifestEntry> entries;

  /// Finds the entry for [platformKey].
  MonkeyMuxManifestEntry? entryForPlatform(String platformKey) {
    for (final entry in entries) {
      if (entry.platform == platformKey) {
        return entry;
      }
    }
    return null;
  }
}

/// One bundled MonkeyMux binary entry.
class MonkeyMuxManifestEntry {
  /// Creates a MonkeyMux manifest entry.
  const MonkeyMuxManifestEntry({
    required this.platform,
    required this.asset,
    required this.sha256,
    required this.size,
    this.encoding,
    this.offset = 0,
    this.archiveSha256,
    this.macosSigningIdentifier,
  });

  /// Parses a manifest entry JSON object.
  factory MonkeyMuxManifestEntry.fromJson(Map<String, Object?> json) =>
      MonkeyMuxManifestEntry(
        platform: json['platform'] as String? ?? '',
        asset: json['asset'] as String? ?? '',
        encoding: json['encoding'] as String?,
        offset: json['offset'] as int? ?? 0,
        archiveSha256: json['archiveSha256'] as String?,
        macosSigningIdentifier: json['macosSigningIdentifier'] as String?,
        sha256: json['sha256'] as String? ?? '',
        size: json['size'] as int? ?? 0,
      );

  /// Platform key, for example `linux-amd64`.
  final String platform;

  /// Flutter asset path for the binary data.
  final String asset;

  /// How [asset] holds the binary: `xz` for an archive of several binaries, or
  /// null for the plain bytes.
  final String? encoding;

  /// Where the binary starts in the unpacked archive.
  final int offset;

  /// Digest of the entire compressed archive, including the index and footer.
  final String? archiveSha256;

  /// Set by the release packager after Developer ID verification. The normal
  /// bundled and remote SHA-256 checks cover the complete signed executable.
  final String? macosSigningIdentifier;

  /// Expected SHA-256 of the binary bytes.
  final String sha256;

  /// Expected binary size in bytes.
  final int size;

  // Only Developer ID builds share the path macOS associates with the user's
  // grant. A local build or PR preview must never replace it.
  bool get _isSignedMac =>
      platform.startsWith('darwin-') &&
      macosSigningIdentifier == 'xyz.depollsoft.monkeyssh.monkeymux';

  String _installDirectory(String version) =>
      '.monkeyssh/bin/monkeymux/${_isSignedMac ? 'current' : version}/$platform';
}

/// What the first command on a host found. [helperCheck] is the result of
/// [_helperCheckCommand] for [platform], or null when the check has to run
/// separately, in the directory SFTP reports.
typedef _HostProbe = ({
  String platform,
  String? home,
  bool checkInterrupted,
  ({int status, String output})? helperCheck,
});

/// Result of installing or reusing a remote MonkeyMux helper.
class MonkeyMuxInstallation {
  /// Creates a MonkeyMux installation result.
  const MonkeyMuxInstallation({
    required this.executablePath,
    required this.platform,
    required this.version,
    this.installedDuringCall = false,
  });

  /// Absolute remote executable path.
  final String executablePath;

  /// Resolved remote platform key.
  final String platform;

  /// Installed MonkeyMux version.
  final String version;

  /// Whether this call uploaded the helper instead of reusing an existing copy.
  final bool installedDuringCall;

  /// Whether the resolved platform is Windows, which affects how the helper is
  /// invoked (native `.exe` path and double-quoted shell arguments).
  bool get isWindows => platform.startsWith('windows-');
}

/// Details for a pending MonkeyMux helper install.
class MonkeyMuxInstallRequest {
  /// Creates pending MonkeyMux install details.
  const MonkeyMuxInstallRequest({
    required this.platform,
    required this.version,
    required this.size,
    this.bindApproval,
  });

  /// Remote platform key for the helper, for example `linux-amd64`.
  final String platform;

  /// MonkeyMux helper version that would be installed.
  final String version;

  /// Helper binary size in bytes.
  final int size;

  /// Only the caller actually prompted can make its approval revocable.
  /// Other callers may be waiting for the same in-flight installation.
  final void Function(bool Function() isCurrent)? bindApproval;
}

/// Progress of an approved MonkeyMux helper upload on one SSH connection.
@immutable
class MonkeyMuxInstallProgress {
  /// Creates a snapshot of an in-flight helper upload.
  const MonkeyMuxInstallProgress({
    required this.uploadedBytes,
    required this.totalBytes,
  });

  /// Helper bytes written to the remote host so far.
  final int uploadedBytes;

  /// Helper binary size in bytes.
  final int totalBytes;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonkeyMuxInstallProgress &&
          uploadedBytes == other.uploadedBytes &&
          totalBytes == other.totalBytes;

  @override
  int get hashCode => Object.hash(uploadedBytes, totalBytes);
}

/// Confirms whether MonkeyMux may install its helper on the connected host.
typedef MonkeyMuxInstallConfirmation = Future<bool> Function(
  MonkeyMuxInstallRequest request,
);

/// Error thrown when MonkeyMux cannot be installed or used.
class MonkeyMuxInstallException implements Exception {
  /// Creates a MonkeyMux installation error.
  const MonkeyMuxInstallException(this.message);

  /// Human-readable failure message.
  final String message;

  @override
  String toString() => message;
}

/// Error thrown when MonkeyMux needs app-level install confirmation.
class MonkeyMuxInstallConfirmationRequiredException
    extends MonkeyMuxInstallException {
  /// Creates a confirmation-required install error.
  const MonkeyMuxInstallConfirmationRequiredException()
    : super('MonkeyMux install requires confirmation.');
}

/// Error thrown when the user declines a MonkeyMux helper install.
class MonkeyMuxInstallDeclinedException extends MonkeyMuxInstallException {
  /// Creates a declined install error.
  const MonkeyMuxInstallDeclinedException()
    : super('MonkeyMux install was canceled.');
}

/// Error thrown when Windows refuses to read a helper that was just uploaded,
/// or the file has already disappeared.
class MonkeyMuxHelperBlockedException extends MonkeyMuxInstallException {
  /// Creates a blocked-helper install error.
  const MonkeyMuxHelperBlockedException()
    : super(
        'Windows blocked or removed the MonkeyMux helper. Antivirus software '
        'may have flagged it. Check Protection history in Windows Security.',
      );
}

/// Publishes a verified helper without deleting a concurrently installed one.
@visibleForTesting
String windowsHelperPublishScript(
  String temporaryCommandPath,
  String executablePath,
) => [
  r"$ErrorActionPreference = 'Stop'",
  '\$source = ${powerShellSingleQuote(temporaryCommandPath)}',
  '\$target = ${powerShellSingleQuote(executablePath)}',
  r'if ([System.IO.File]::Exists($target)) {',
  r'  [System.IO.File]::Replace($source, $target, [NullString]::Value)',
  '} else {',
  r'  [System.IO.File]::Move($source, $target)',
  '}',
  "Write-Output 'MONKEYMUX_PUBLISHED'",
].join('\n');

/// Installs and verifies the bundled MonkeyMux helper on a remote host.
class MonkeyMuxInstallerService {
  /// Creates a MonkeyMux installer.
  const MonkeyMuxInstallerService({
    required Future<MonkeyMuxManifest> manifestFuture,
    required RemoteFileService remoteFileService,
    AssetBundle? assetBundle,
  }) : _manifestFuture = manifestFuture,
       _remoteFileService = remoteFileService,
       _assetBundle = assetBundle;

  final Future<MonkeyMuxManifest> _manifestFuture;
  final RemoteFileService _remoteFileService;
  final AssetBundle? _assetBundle;
  static final _installCache = <int, MonkeyMuxInstallation>{};
  static final _installRequests = <int, _MonkeyMuxInstallInFlight>{};
  static final _passiveInstallFailures =
      <int, ({int hostId, Object error, StackTrace stackTrace})>{};

  /// How many times a helper was installed or found on each host, so a check
  /// that started earlier cannot record a failure from before it was there.
  static final _hostHelperGenerations = <int, int>{};
  static final _uploadProgress =
      ValueNotifier<Map<int, MonkeyMuxInstallProgress>>(const {});
  static final _updates = <int, Object>{};
  static final _updateGate = KeyedTaskGate<SSHClient>();
  static final _readyUpdates = ValueNotifier<Map<int, String>>(const {});
  static final _failedUpdateHosts = <int>{};

  /// Helper upload progress for installs in flight, keyed by connection ID.
  ///
  /// Callers that join an in-flight install share its single upload, so a
  /// screen watches this instead of passing a progress callback that only the
  /// first caller would receive. An entry appears once the install is
  /// approved and is removed when the upload is verified or fails.
  ValueListenable<Map<int, MonkeyMuxInstallProgress>> get uploadProgress =>
      _uploadProgress;

  /// Versions installed by [updateInBackground] that wait for a restart of
  /// the workspace, keyed by connection ID.
  ValueListenable<Map<int, String>> get readyUpdates => _readyUpdates;

  /// Whether the helper can be updated on [session]'s host while the workspace
  /// stays in use. False once that failed on a working connection: the host
  /// may allow too few channels, so the next update runs before connecting.
  bool canUpdateInBackground(SshSession session) =>
      !_failedUpdateHosts.contains(session.hostId);

  /// Installs the bundled helper while the workspace keeps running with the
  /// one this connection uses, which stays in use until the next connection.
  ///
  /// Call this only after the user agreed to the upload. It gives way to the
  /// terminal, adds the version to [readyUpdates] when verified, and stops
  /// with the connection. Returns false if it failed on a working connection.
  Future<bool> updateInBackground(SshSession session) async {
    final connectionId = session.connectionId;
    if (_updates.containsKey(connectionId)) return true;
    final update = _updates[connectionId] = Object();
    bool isCurrent() => identical(_updates[connectionId], update);
    try {
      // Workspaces of one host can share a login. The second to ask waits and
      // then finds the helper that the first one installed.
      final installation = await _updateGate.run(
        session.client,
        () => _ensureInstalled(
          session,
          priority: SshExecPriority.low,
          confirmInstall: (request) async {
            request.bindApproval?.call(isCurrent);
            return true;
          },
          reuseInstallation: null,
          inBackground: true,
        ),
      );
      if (isCurrent()) {
        _setReadyUpdate(connectionId, installation.version);
      }
      return true;
    } on Object catch (error) {
      final lost = !isCurrent() || session.isClosing || session.client.isClosed;
      DiagnosticsLogService.instance.warning(
        'monkeymux.install',
        'background_update_failed',
        fields: {
          'connectionId': connectionId,
          'connectionLost': lost,
          'errorType': error.runtimeType,
        },
      );
      if (!lost) _failedUpdateHosts.add(session.hostId);
      return lost;
    } finally {
      if (isCurrent()) _updates.remove(connectionId);
    }
  }

  /// Stops offering the restart for the update installed on [connectionId].
  void dismissReadyUpdate(int connectionId) =>
      _setReadyUpdate(connectionId, null);

  static void _setReadyUpdate(int connectionId, String? version) {
    if (_readyUpdates.value[connectionId] == version) return;
    _readyUpdates.value = Map.unmodifiable({
      for (final entry in _readyUpdates.value.entries)
        if (entry.key != connectionId) entry.key: entry.value,
      connectionId: ?version,
    });
  }

  /// Installs the helper if needed and returns its executable path.
  ///
  /// When confirmation is declined, [reuseInstallation] may supply a helper
  /// already verified by the caller. It is cached for subsequent control and
  /// watcher calls without loading or uploading the bundled helper.
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async {
    final connectionId = session.connectionId;
    final cachedInstallation = _installCache[connectionId];
    if (cachedInstallation != null) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'reuse_cached',
        fields: {
          'connectionId': connectionId,
          'platform': cachedInstallation.platform,
        },
      );
      return cachedInstallation;
    }

    final existingRequest = _installRequests[connectionId];
    if (existingRequest != null &&
        (existingRequest.canPrompt || confirmInstall == null)) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'join_inflight',
        fields: {
          'connectionId': connectionId,
          'canPrompt': existingRequest.canPrompt,
        },
      );
      return existingRequest.future;
    }
    if (confirmInstall == null) {
      final failure = _passiveInstallFailures[connectionId];
      if (failure != null) {
        Error.throwWithStackTrace(failure.error, failure.stackTrace);
      }
    } else {
      _passiveInstallFailures.remove(connectionId);
    }
    if (existingRequest != null) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'replace_probe_with_confirmable',
        fields: {'connectionId': connectionId},
      );
    }

    final helperGeneration = _hostHelperGenerations[session.hostId];
    final request = _MonkeyMuxInstallInFlight(
      canPrompt: confirmInstall != null,
    );
    _installRequests[connectionId] = request;
    // A prompt-capable install supersedes a probe-only install, but callers
    // already waiting on the probe should receive the prompt-capable result.
    existingRequest?.supersedeWith(request.future);
    request.bind(
      _ensureInstalled(
        session,
        priority: priority,
        confirmInstall: confirmInstall,
        reuseInstallation: reuseInstallation,
      ),
    );
    request.future
        .then(
          (installation) {
            if (identical(_installRequests[connectionId], request)) {
              _installCache[connectionId] = installation;
              // The host has a helper now, so its other connections can find it
              // instead of failing on what they saw before.
              _hostHelperGenerations.update(
                session.hostId,
                (generation) => generation + 1,
                ifAbsent: () => 1,
              );
              _passiveInstallFailures.removeWhere(
                (_, failure) => failure.hostId == session.hostId,
              );
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            // Watchers cannot approve or repair an installation. Avoid repeating
            // remote probes until an explicit install attempt or a reconnect.
            // Keep transient probe/channel failures retryable when no install
            // was attempted, so an existing helper can recover automatically.
            if (identical(_installRequests[connectionId], request) &&
                _hostHelperGenerations[session.hostId] == helperGeneration &&
                (request.canPrompt ||
                    error is MonkeyMuxInstallConfirmationRequiredException ||
                    error is MonkeyMuxInstallDeclinedException)) {
              _passiveInstallFailures[connectionId] = (
                hostId: session.hostId,
                error: error,
                stackTrace: stackTrace,
              );
            }
          },
        )
        .ignore();
    request.future.whenComplete(() {
      if (identical(_installRequests[connectionId], request)) {
        _installRequests.remove(connectionId);
      }
    }).ignore();
    return request.future;
  }

  /// Whether [connectionId] has a verified helper (`true`), fails until the
  /// user approves an install (`false`), or has not settled either way.
  static bool? helperReady(int connectionId) =>
      _installCache.containsKey(connectionId)
      ? true
      : _passiveInstallFailures.containsKey(connectionId)
      ? false
      : null;

  /// Clears cached install state for a disconnected SSH connection.
  void clearCache(int connectionId) {
    _installCache.remove(connectionId);
    _installRequests.remove(connectionId);
    _passiveInstallFailures.remove(connectionId);
    _updates.remove(connectionId);
    _setReadyUpdate(connectionId, null);
    _setUploadProgress(connectionId, null);
  }

  static void _setUploadProgress(
    int connectionId,
    MonkeyMuxInstallProgress? progress,
  ) {
    final current = _uploadProgress.value;
    if (progress == null) {
      if (current.containsKey(connectionId)) {
        _uploadProgress.value = Map.unmodifiable(
          Map.of(current)..remove(connectionId),
        );
      }
    } else if (current[connectionId] != progress) {
      _uploadProgress.value = Map.unmodifiable({
        ...current,
        connectionId: progress,
      });
    }
  }

  Future<MonkeyMuxInstallation> _ensureInstalled(
    SshSession session, {
    required SshExecPriority priority,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required MonkeyMuxInstallation? Function()? reuseInstallation,
    bool inBackground = false,
  }) async {
    final manifest = await _manifestFuture;
    final probe = await _probeHost(session, manifest, priority: priority);
    final platform = probe.platform;
    final entry = manifest.entryForPlatform(platform);
    if (entry == null) {
      throw MonkeyMuxInstallException(
        'MonkeyMux is not bundled for $platform.',
      );
    }
    final isWindows = _isWindowsPlatform(platform);
    SftpClient? sftp;
    Future<SftpClient> ensureSftp() async =>
        sftp ??= await session.openStandaloneSftp();
    var reportsUploadProgress = false;
    try {
      // Reuse the $HOME resolved during the POSIX platform probe so already-
      // installed hosts never pay for a standalone SFTP open+realpath+close.
      final homeDirectory =
          probe.home ??
          await _remoteFileService.resolveInitialDirectory(await ensureSftp());
      // Windows locks running executables. Builds with the same helper version
      // can have different bytes, so version alone is not a safe install key.
      // Leave older builds available to their running server and attach clients.
      final buildSubdirectory = isWindows
          ? '/${entry.sha256.toLowerCase()}'
          : '';
      final signedMac = entry._isSignedMac;
      final installDirectory = joinRemotePath(
        homeDirectory,
        '${entry._installDirectory(manifest.version)}$buildSubdirectory',
      );
      final executableName = isWindows ? 'monkeymux.exe' : 'monkeymux';
      final executableSftpPath = joinRemotePath(
        installDirectory,
        executableName,
      );
      // SFTP presents Windows paths as `/C:/...`; the shell (attach/control
      // commands, certutil) needs the native `C:\...` form.
      final executablePath = isWindows
          ? sftpPathToWindowsShellPath(executableSftpPath)
          : executableSftpPath;
      // Keep connection caches and deferred clients pinned to the selected
      // bytes. The host starts daemons via current under a shared lock.
      MonkeyMuxInstallation? selected;
      var launcherCurrent = false;
      Future<String> checkHelper() async => switch (probe.helperCheck) {
        null => await _runRemoteCommand(
          session,
          _helperCheckCommand(
            entry,
            manifest.version,
            (path) => shellEscapePosixArg(joinRemotePath(homeDirectory, path)),
            checkLauncher: !probe.checkInterrupted,
          ),
          priority: priority,
        ),
        (status: 0, :final output) => output,
        (:final status, output: _) => throw _commandFailed(status),
      };
      final bool reused;
      if (signedMac) {
        final selection = _parseMacSelection(
          await checkHelper(),
          homeDirectory,
          entry,
        );
        selected = selection?.installation;
        launcherCurrent = selection?.launcherCurrent ?? false;
        reused = selected != null;
      } else {
        reused = await _helperShaMatches(
          entry.sha256,
          () async => isWindows
              ? _extractCertutilSha(
                  await _runCertutilSha(
                    session,
                    executablePath,
                    priority: priority,
                  ),
                )
              : (await checkHelper()).trim(),
        );
      }
      bool Function()? approved;
      bool revoked() => approved?.call() == false;
      if (reused) {
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'reuse_existing',
          fields: {'connectionId': session.connectionId, 'platform': platform},
        );
      } else {
        void checkApproval() {
          if (revoked()) {
            throw const MonkeyMuxInstallDeclinedException();
          }
        }

        final installRequest = MonkeyMuxInstallRequest(
          bindApproval: (isCurrent) => approved = isCurrent,
          platform: platform,
          version: manifest.version,
          size: entry.size,
        );
        if (confirmInstall == null) {
          DiagnosticsLogService.instance.warning(
            'monkeymux.install',
            'confirmation_required',
            fields: {
              'connectionId': session.connectionId,
              'platform': platform,
            },
          );
          throw const MonkeyMuxInstallConfirmationRequiredException();
        }
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'confirmation_requested',
          fields: {
            'connectionId': session.connectionId,
            'platform': platform,
            'size': entry.size,
          },
        );
        final confirmed = await confirmInstall(installRequest);
        if (!confirmed) {
          final existingInstallation = reuseInstallation?.call();
          if (existingInstallation != null) {
            DiagnosticsLogService.instance.info(
              'monkeymux.install',
              'reuse_deferred',
              fields: {
                'connectionId': session.connectionId,
                'platform': existingInstallation.platform,
              },
            );
            return existingInstallation;
          }
          DiagnosticsLogService.instance.info(
            'monkeymux.install',
            'confirmation_declined',
            fields: {
              'connectionId': session.connectionId,
              'platform': platform,
            },
          );
          throw const MonkeyMuxInstallDeclinedException();
        }
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'confirmation_accepted',
          fields: {'connectionId': session.connectionId, 'platform': platform},
        );
        reportsUploadProgress = true;
        _setUploadProgress(
          session.connectionId,
          MonkeyMuxInstallProgress(uploadedBytes: 0, totalBytes: entry.size),
        );

        checkApproval();
        final assetBytes = await loadAssetBytes(entry);
        checkApproval();
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'upload_start',
          fields: {
            'connectionId': session.connectionId,
            'platform': platform,
            'size': entry.size,
          },
        );
        final activeSftp = await ensureSftp();
        checkApproval();
        await _remoteFileService.ensureDirectoryExists(
          activeSftp,
          installDirectory,
        );
        final temporaryExecutablePath = joinRemotePath(
          installDirectory,
          '.monkeymux.${session.connectionId}.'
          '${DateTime.now().microsecondsSinceEpoch}.tmp',
        );
        final temporaryCommandPath = isWindows
            ? sftpPathToWindowsShellPath(temporaryExecutablePath)
            : temporaryExecutablePath;
        checkApproval();
        var installStage = 'upload';
        try {
          void reportProgress(int uploadedBytes) => _setUploadProgress(
            session.connectionId,
            MonkeyMuxInstallProgress(
              uploadedBytes: uploadedBytes,
              totalBytes: assetBytes.length,
            ),
          );
          if (inBackground) {
            final upload = YieldingUpload(assetBytes);
            // Its pieces are small. Move the progress line in steps of 2%.
            final step = assetBytes.length ~/ 50;
            var reported = 0;
            await _remoteFileService.uploadStream(
              sftp: activeSftp,
              remotePath: temporaryExecutablePath,
              stream: upload.stream,
              beforeWrite: checkApproval,
              onProgress: (uploadedBytes) {
                upload.received(uploadedBytes);
                if (uploadedBytes - reported >= step ||
                    uploadedBytes == assetBytes.length) {
                  reportProgress(reported = uploadedBytes);
                }
              },
            );
          } else {
            await _remoteFileService.uploadBytes(
              sftp: activeSftp,
              remotePath: temporaryExecutablePath,
              bytes: assetBytes,
              beforeWrite: approved == null ? null : checkApproval,
              onProgress: reportProgress,
            );
          }
          checkApproval();
          if (isWindows) {
            installStage = 'verify_upload';
            await _verifyWindowsUpload(
              session,
              temporaryCommandPath,
              entry.sha256,
              priority: priority,
              mismatchMessage:
                  'Uploaded MonkeyMux checksum verification failed.',
            );
            checkApproval();
            if (approved != null) {
              // The destination may have changed during verification. A
              // revocable launch must not leave a delete/rename gap.
              installStage = 'publish_upload';
              final script = windowsHelperPublishScript(
                temporaryCommandPath,
                executablePath,
              );
              final output = await _runRawRemoteCommand(
                session,
                buildCompactWindowsPowerShellCommand(script),
                priority: priority,
                cancelled: revoked,
              );
              if (output.trim() != 'MONKEYMUX_PUBLISHED') {
                throw const MonkeyMuxInstallException(
                  'Could not publish the Windows helper.',
                );
              }
            } else {
              // Only a corrupt copy of this exact build can occupy the target.
              // Keep real permission errors visible; only absence is harmless.
              installStage = 'remove_target';
              try {
                await activeSftp.remove(executableSftpPath);
              } on SftpStatusError catch (error) {
                if (error.code != SftpStatusCode.noSuchFile) {
                  rethrow;
                }
              }
              installStage = 'rename_upload';
              await activeSftp.rename(
                temporaryExecutablePath,
                executableSftpPath,
              );
            }
          } else {
            installStage = 'finalize_upload';
            if (signedMac) {
              final temp = shellEscapePosixArg(temporaryExecutablePath);
              final digest = shellEscapePosixArg(entry.sha256);
              final output = await _runRemoteCommand(
                session,
                'hash=\$(/usr/bin/shasum -a 256 $temp) && '
                '[ "\${hash%% *}" = $digest ] && chmod 700 $temp && '
                '$_verifyMacHelper $temp && $temp mac-install '
                '${_macSelectionRequest(entry, manifest.version)}',
                priority: priority,
                cancelled: approved == null ? null : revoked,
              );
              selected = _parseMacSelection(
                output,
                homeDirectory,
                entry,
                install: true,
              )?.installation;
            } else {
              final temp = shellEscapePosixArg(temporaryExecutablePath);
              await _runRemoteCommand(
                session,
                r'__monkeymux_sha__=$(sha256sum '
                '$temp 2>/dev/null || shasum -a 256 $temp 2>/dev/null) && '
                '[ "\${__monkeymux_sha__%% *}" = ${shellEscapePosixArg(entry.sha256)} ] && '
                'chmod 700 $temp && mv -f $temp ${shellEscapePosixArg(executableSftpPath)}',
                priority: priority,
                cancelled: approved == null ? null : revoked,
              );
            }
          }
        } on Object catch (error, stackTrace) {
          DiagnosticsLogService.instance.warning(
            'monkeymux.install',
            'upload_failed',
            fields: {
              'connectionId': session.connectionId,
              'platform': platform,
              'stage': installStage,
              'errorType': error.runtimeType,
              if (error is SftpStatusError) 'sftpStatus': error.code,
            },
          );
          await _removeRemoteTemporaryFile(
            session,
            temporaryExecutablePath,
            sftp: activeSftp,
          );
          Error.throwWithStackTrace(error, stackTrace);
        }
        if (isWindows) {
          await _verifyWindowsUpload(
            session,
            executablePath,
            entry.sha256,
            priority: priority,
            mismatchMessage:
                'Installed MonkeyMux checksum verification failed.',
          );
        }
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'upload_complete',
          fields: {'connectionId': session.connectionId, 'platform': platform},
        );
        reportsUploadProgress = false;
        _setUploadProgress(session.connectionId, null);
      }
      final installation =
          selected ??
          MonkeyMuxInstallation(
            executablePath: executablePath,
            platform: platform,
            version: manifest.version,
            installedDuringCall: !reused,
          );
      // The workspace still runs the old helper. The connection that restarts
      // it points the launcher at the new one. On a signed Mac the launcher
      // follows the newest install, whichever device made it.
      if (inBackground) {
        if (!reused) {
          unawaited(_removeAbandonedUploads(session, installDirectory));
        }
        return installation;
      }
      // A blocked launcher path may have stalled the probe. We have
      // independently verified the signed selection again. Do not touch
      // that path a second time under the install lock during this attach.
      if (signedMac && reused && probe.checkInterrupted) return installation;
      // Attach runs the versioned helper, not the launcher, so a reused helper
      // is ready now. A signed Mac helper still waits when its launcher needs
      // work: mac-launcher then holds the install lock that attach asks for,
      // and zsh retries a busy lock only once a second.
      final background = reused && !signedMac;
      final launcher = _ensureDirectCommandLauncherBestEffort(
        session,
        cancelled: approved == null ? null : revoked,
        homeDirectory: homeDirectory,
        executablePath: executablePath,
        installation: installation,
        launcherCurrent: launcherCurrent,
        priority: background ? SshExecPriority.low : priority,
      );
      if (background) {
        unawaited(launcher);
      } else {
        await launcher;
      }
      return installation;
    } finally {
      // A probe-only call on the same connection can finish while an approved
      // install is still uploading; only the uploading call clears the entry.
      if (reportsUploadProgress) {
        _setUploadProgress(session.connectionId, null);
      }
      await sftp?.close();
    }
  }

  // Protocol 1 covers today's CLI, control messages and ACP bridge. The
  // helper can select a newer release only if it supports this protocol.
  String _macSelectionRequest(MonkeyMuxManifestEntry entry, String version) =>
      '${shellEscapePosixArg(version)} ${shellEscapePosixArg(entry.sha256)} 1';

  /// Checks the helper installed for [entry] on a Mac or Linux host.
  ///
  /// [homePath] returns the shell word for a path in the home directory.
  /// A signed Mac helper must pass codesign before it runs.
  String _helperCheckCommand(
    MonkeyMuxManifestEntry entry,
    String version,
    String Function(String path) homePath, {
    bool checkLauncher = true,
  }) {
    final path = homePath('${entry._installDirectory(version)}/monkeymux');
    if (!entry._isSignedMac) {
      return '(sha256sum $path 2>/dev/null || '
          'shasum -a 256 $path 2>/dev/null) | '
          r"awk '{print $1}'";
    }
    final launcher = homePath('.local/bin/monkeymux');
    final check = checkLauncher
        ? ' && { [ "\$(/usr/bin/readlink $launcher 2>/dev/null)" != $path ] '
              '|| echo $_macLauncherCurrent; }'
        : '';
    return 'if [ -f $path ] && [ -x $path ] && [ ! -L $path ] && '
        '$_verifyMacHelper $path 2>/dev/null; then '
        '$path mac-select ${_macSelectionRequest(entry, version)}$check; '
        'else echo missing; fi';
  }

  ({MonkeyMuxInstallation installation, bool launcherCurrent})?
  _parseMacSelection(
    String output,
    String home,
    MonkeyMuxManifestEntry entry, {
    bool install = false,
  }) {
    final lines = const LineSplitter().convert(output.trim());
    final launcherCurrent = !install && lines.lastOrNull == _macLauncherCurrent;
    if (launcherCurrent) lines.removeLast();
    final selection = lines.join('\n').trim();
    if (!install && selection == 'missing') return null;
    final match = RegExp(r'^(\d+\.\d+\.\d+) ([a-f0-9]{64})$')
        .firstMatch(selection);
    if (match == null) {
      throw const MonkeyMuxInstallException(
        'Invalid signed MonkeyMux selection.',
      );
    }
    final selectedVersion = match[1]!;
    return (
      installation: MonkeyMuxInstallation(
        executablePath: joinRemotePath(
          home,
          '.monkeyssh/bin/monkeymux/signed-$selectedVersion-${match[2]}/${entry.platform}/monkeymux',
        ),
        platform: entry.platform,
        version: selectedVersion,
        installedDuringCall: install,
      ),
      launcherCurrent: launcherCurrent,
    );
  }

  Future<void> _ensureDirectCommandLauncherBestEffort(
    SshSession session, {
    required String homeDirectory,
    required String executablePath,
    required MonkeyMuxInstallation installation,
    required bool launcherCurrent,
    required SshExecPriority priority,
    required bool Function()? cancelled,
  }) async {
    try {
      final cleanup = await _ensureDirectCommandLauncher(
        session,
        homeDirectory: homeDirectory,
        executablePath: executablePath,
        installation: installation,
        launcherCurrent: launcherCurrent,
        priority: priority,
        cancelled: cancelled,
      );
      if (cleanup != null) {
        // Run once per verified install/reuse, outside the critical attach path.
        // The queue reserves a slot for user actions even during a slow scan.
        unawaited(_cleanupBuilds(session, cleanup, cancelled));
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'monkeymux.install',
        'launcher_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'platform': installation.platform,
          'errorType': error.runtimeType.toString(),
        },
      );
    }
  }

  Future<void> _cleanupBuilds(
    SshSession session,
    String command,
    bool Function()? cancelled,
  ) async {
    try {
      final output = await _runRawRemoteCommand(
        session,
        command,
        priority: SshExecPriority.low,
        cancelled: cancelled,
      );
      final cleanup = RegExp(r'MONKEYMUX_CLEANUP:(\d+):(\d+)')
          .firstMatch(output);
      if (cleanup != null) {
        DiagnosticsLogService.instance.info(
          'monkeymux.install',
          'old_builds_cleanup',
          fields: {
            'connectionId': session.connectionId,
            'removedCount': int.tryParse(cleanup[1]!),
            'retainedCount': int.tryParse(cleanup[2]!),
          },
        );
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'cleanup_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType.toString(),
        },
      );
    }
  }

  // Return the background command only after a successful launcher update.
  Future<String?> _ensureDirectCommandLauncher(
    SshSession session, {
    required String homeDirectory,
    required String executablePath,
    required MonkeyMuxInstallation installation,
    required bool launcherCurrent,
    required SshExecPriority priority,
    required bool Function()? cancelled,
  }) async {
    final platform = installation.platform;
    final version = installation.version;
    final isWindows = installation.isWindows;
    final launcherDirectory = joinRemotePath(homeDirectory, '.local/bin');
    final launcherSftpPath = joinRemotePath(
      launcherDirectory,
      isWindows ? 'monkeymux.cmd' : 'monkeymux',
    );
    String? windowsCleanup;
    if (isWindows) {
      final launcherPath = sftpPathToWindowsShellPath(launcherSftpPath);
      final pointerSftpPath = joinRemotePath(
        launcherDirectory,
        '.monkeymux-current',
      );
      final pointerPath = sftpPathToWindowsShellPath(pointerSftpPath);
      final buildDirectory = executablePath.split(r'\').reversed.elementAt(1);
      final relativeTarget =
          '$version\\$platform\\$buildDirectory\\monkeymux.exe';
      const managedMarker = '@REM Managed by MonkeySSH launcher v1';
      final script = <String>[
        r"$ErrorActionPreference = 'Stop'",
        '\$path = ${powerShellSingleQuote(launcherPath)}',
        '\$pointer = ${powerShellSingleQuote(pointerPath)}',
        '\$managedMarker = ${powerShellSingleQuote(managedMarker)}',
        '\$target = ${powerShellSingleQuote(relativeTarget)}',
        'function Set-AtomicAsciiFile {',
        r'  param([string]$Destination, [string[]]$Lines)',
        r'  for ($attempt = 0; $attempt -lt 3; $attempt++) {',
        r'    $temp = "$Destination.$PID.$attempt.tmp"',
        '    try {',
        r'      $Lines | Set-Content -LiteralPath $temp -Encoding Ascii',
        r'      if (Test-Path -LiteralPath $Destination) {',
        r'        [System.IO.File]::Replace($temp, $Destination, [NullString]::Value)',
        '      } else {',
        r'        [System.IO.File]::Move($temp, $Destination)',
        '      }',
        '      return',
        '    } catch {',
        r'      Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue',
        r'      if ($attempt -eq 2) { throw }',
        '      Start-Sleep -Milliseconds 50',
        '    }',
        '  }',
        '}',
        r'$exists = Test-Path -LiteralPath $path',
        r'$first = if ($exists -and (Test-Path -LiteralPath $path -PathType Leaf)) {',
        r'  Get-Content -LiteralPath $path -TotalCount 1',
        r'} else { $null }',
        r'if ($exists -and $first -ne $managedMarker) {',
        "  Write-Output 'MONKEYMUX_LAUNCHER_PRESERVED'",
        '  exit 0',
        '}',
        r'New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null',
        r'Set-AtomicAsciiFile -Destination $pointer -Lines @($target)',
        r'Set-AtomicAsciiFile -Destination $path -Lines @(',
        '  ${powerShellSingleQuote(managedMarker)},',
        "  '@echo off',",
        '''  'set /p "MONKEYMUX_TARGET="<"%~dp0.monkeymux-current"',''',
        r'''  '"%~dp0..\..\.monkeyssh\bin\monkeymux\%MONKEYMUX_TARGET%" %*',''',
        "  'exit /b %errorlevel%'",
        ')',
        "Write-Output 'MONKEYMUX_LAUNCHER_MANAGED'",
      ].join('\n');
      final output = await _runRawRemoteCommand(
        session,
        buildCompactWindowsPowerShellCommand(script),
        priority: priority,
        cancelled: cancelled,
      );
      if (!output.contains('MONKEYMUX_LAUNCHER_MANAGED') &&
          !output.contains('MONKEYMUX_LAUNCHER_PRESERVED')) {
        throw const MonkeyMuxInstallException(
          'Could not install the MonkeyMux command launcher.',
        );
      }
      if (output.contains('MONKEYMUX_LAUNCHER_PRESERVED')) return null;
      windowsCleanup = buildCompactWindowsPowerShellCommand(
        buildMonkeyMuxWindowsCleanupScript(
          installRoot: sftpPathToWindowsShellPath(
            joinRemotePath(homeDirectory, '.monkeyssh/bin/monkeymux'),
          ),
          executablePath: executablePath,
          platform: platform,
          pointerPath: pointerPath,
          relativeTarget: relativeTarget,
        ),
      );
    } else if (platform.startsWith('darwin-')) {
      // Run the verified, pinned build. Preview and signed installs must
      // decide which link to publish under the host's promotion lock. A link
      // that already names current leaves mac-launcher nothing to do.
      if (!launcherCurrent) {
        await _runRemoteCommand(
          session,
          '${shellEscapePosixArg(installation.executablePath)} mac-launcher',
          priority: priority,
          cancelled: cancelled,
        );
      }
    } else {
      final managedPrefix = joinRemotePath(
        homeDirectory,
        '.monkeyssh/bin/monkeymux',
      );
      await _runRemoteCommand(
        session,
        'mkdir -p ${shellEscapePosixArg(launcherDirectory)} && '
        'if [ ! -e ${shellEscapePosixArg(launcherSftpPath)} ] && '
        '[ ! -L ${shellEscapePosixArg(launcherSftpPath)} ]; then '
        'ln -s ${shellEscapePosixArg(executablePath)} '
        '${shellEscapePosixArg(launcherSftpPath)}; '
        'elif [ -L ${shellEscapePosixArg(launcherSftpPath)} ]; then '
        r'__monkeymux_link="$(readlink '
        '${shellEscapePosixArg(launcherSftpPath)} 2>/dev/null || true)"; '
        r'case "$__monkeymux_link" in '
        '${shellEscapePosixArg('$managedPrefix/')}*) '
        'ln -sfn ${shellEscapePosixArg(executablePath)} '
        '${shellEscapePosixArg(launcherSftpPath)} ;; '
        'esac; fi',
        priority: priority,
        cancelled: cancelled,
      );
    }
    DiagnosticsLogService.instance.info(
      'monkeymux.install',
      'launcher_checked',
      fields: {
        'connectionId': session.connectionId,
        'platform': isWindows ? 'windows' : 'posix',
      },
    );
    return windowsCleanup ??
        '${shellEscapePosixArg(installation.executablePath)} prune-builds';
  }

  /// Probes the remote host and returns a manifest platform key.
  Future<String> probePlatform(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
  }) async => (await _probeHost(session, null, priority: priority)).platform;

  Future<_HostProbe> _probeHost(
    SshSession session,
    MonkeyMuxManifest? manifest, {
    required SshExecPriority priority,
  }) async {
    final probe = session.remoteIsWindows
        ? (
            platform: await _probeWindowsPlatform(session, priority: priority),
            home: null,
            checkInterrupted: false,
            helperCheck: null,
          )
        : await _probePosixHost(session, manifest, priority: priority);
    DiagnosticsLogService.instance.info(
      'monkeymux.install',
      'platform_probe',
      fields: {
        'connectionId': session.connectionId,
        'platform': probe.platform,
        'helperChecked': probe.helperCheck != null,
      },
    );
    return probe;
  }

  /// Prints the platform and home directory, then checks the helper for that
  /// platform, so a host that has it needs no second command.
  String _posixProbeCommand(MonkeyMuxManifest? manifest) {
    if (manifest == null) {
      return 'uname -s 2>/dev/null; uname -m 2>/dev/null';
    }
    final checks = StringBuffer();
    for (final entry in manifest.entries) {
      final system = switch (entry.platform) {
        'darwin-amd64' => 'Darwin-x86_64',
        'darwin-arm64' => 'Darwin-arm64',
        'linux-amd64' => 'Linux-x86_64|Linux-amd64',
        'linux-arm64' => 'Linux-aarch64|Linux-arm64',
        _ => null,
      };
      if (system == null) continue;
      final check = _helperCheckCommand(
        entry,
        manifest.version,
        (path) => '"\$HOME"/${shellEscapePosixArg(path)}',
      );
      checks.write(
        // The space keeps dash from reading `$((` as arithmetic.
        '$system) __monkeymux_check__=\$( $check); '
        "printf '$_helperCheckMarker:${entry.platform}:%s\\n%s\\n' "
        r'"$?" "$__monkeymux_check__" ;; ',
      );
    }
    return r'__monkeymux_os__=$(uname -s 2>/dev/null); '
        r'__monkeymux_arch__=$(uname -m 2>/dev/null); '
        r'printf "%s\n%s\n" "$__monkeymux_os__" "$__monkeymux_arch__"; '
        // Only a single absolute line can be used in the framed response.
        // Let SFTP resolve everything else before running a helper check.
        r'case "$HOME" in *[[:cntrl:]]*) ;; /*) printf "%s\n" "$HOME"; '
        r'case "$__monkeymux_os__-$__monkeymux_arch__" in '
        '$checks*) ;; esac ;; esac';
  }

  Future<_HostProbe> _probePosixHost(
    SshSession session,
    MonkeyMuxManifest? manifest, {
    required SshExecPriority priority,
  }) async {
    final received = StringBuffer();
    var finished = true;
    String output;
    try {
      output = await _runRemoteCommand(
        session,
        _posixProbeCommand(manifest),
        priority: priority,
        onOutput: received.write,
      );
    } on Exception catch (error) {
      if (error is! MonkeyMuxInstallException && error is! TimeoutException) {
        rethrow;
      }
      // A helper check that hangs or ends the shell must not hide a platform
      // that was already reported. The separate check then decides, whatever
      // this one printed.
      finished = false;
      final partial = _withoutLoginBanner(received.toString());
      output = partial.substring(0, partial.lastIndexOf('\n') + 1);
      final platform = _parsePosixPlatform(output);
      if (platform == null || manifest?.entryForPlatform(platform) == null) {
        if (error is TimeoutException) rethrow;
        output = '';
      }
    }
    // An interrupted command proves neither the end of the home line nor
    // the start of the check. Use only its platform and get the path afresh.
    final marker = RegExp(
      '^$_helperCheckMarker:([a-z0-9-]+):([0-9]+)\$\n?',
      multiLine: true,
    ).allMatches(output).lastOrNull;
    final host = marker == null ? output : output.substring(0, marker.start);
    final platform = _parsePosixPlatform(host);
    if (platform != null) {
      final home = finished ? _parsePosixHomeDirectory(host) : null;
      // Trust the check only if it looked where the app will look: the shell
      // used $HOME as it is, while the app normalizes it.
      final checked =
          manifest != null &&
          finished &&
          marker != null &&
          marker[1] == platform &&
          home != null &&
          host.endsWith('\n$home\n') &&
          joinRemotePath(home, 'x') == '$home/x';
      return (
        platform: platform,
        home: home,
        checkInterrupted: !finished,
        helperCheck: checked
            ? (
                status: int.parse(marker[2]!),
                output: output.substring(marker.end),
              )
            : null,
      );
    }
    // The POSIX probe produced nothing usable. The host may be a Windows SSH
    // server whose banner did not identify itself, so fall back to a Windows
    // probe that self-validates before being trusted.
    final arch = await _probeWindowsArch(session, priority: priority);
    if (arch != null) {
      return (
        platform: 'windows-$arch',
        home: null,
        checkInterrupted: false,
        helperCheck: null,
      );
    }
    throw const MonkeyMuxInstallException(
      'Could not detect remote MonkeyMux platform.',
    );
  }

  String? _parsePosixPlatform(String output) {
    final lines = output
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList(growable: false);
    if (lines.length < 2) {
      return null;
    }
    final osName = switch (lines[0].toLowerCase()) {
      'darwin' => 'darwin',
      'linux' => 'linux',
      final value => value,
    };
    final arch = switch (lines[1].toLowerCase()) {
      'x86_64' || 'amd64' => 'amd64',
      'aarch64' || 'arm64' => 'arm64',
      final value => value,
    };
    if (osName.isEmpty || arch.isEmpty) {
      return null;
    }
    return '$osName-$arch';
  }

  String? _parsePosixHomeDirectory(String output) {
    final rawLines = output.split('\n');
    // Accept only the exact 3 lines from `printf "%s\n%s\n%s\n"` (with or
    // without the final trailing newline) so embedded newlines in $HOME or
    // unexpected extra lines fall back to SFTP realpath instead of guessing.
    if (rawLines.length == 4 && rawLines[3].isEmpty) {
      rawLines.removeLast();
    } else if (rawLines.length != 3) {
      return null;
    }
    if (rawLines[0].trim().isEmpty || rawLines[1].trim().isEmpty) {
      return null;
    }
    // Preserve exact leading/trailing spaces in $HOME; strip only a single
    // transport CRLF carriage return if present.
    var home = rawLines[2];
    if (home.endsWith('\r')) {
      home = home.substring(0, home.length - 1);
    }
    if (!home.startsWith('/') || home.contains('\r') || home.contains('\x00')) {
      return null;
    }
    return home;
  }

  Future<String> _probeWindowsPlatform(
    SshSession session, {
    required SshExecPriority priority,
  }) async {
    final arch = await _probeWindowsArch(session, priority: priority);
    if (arch == null) {
      // The banner confirmed Windows but the architecture probe failed or was
      // unrecognized. Fail with a clear error rather than guessing amd64 and
      // installing a helper the host may not be able to run.
      throw const MonkeyMuxInstallException(
        'Could not detect the remote Windows CPU architecture.',
      );
    }
    return 'windows-$arch';
  }

  /// Detects the Windows CPU architecture. Returns `amd64`/`arm64` for
  /// supported hosts, a raw token such as `x86` for a recognized-but-unbundled
  /// architecture (so the caller surfaces a clear "not bundled" error), or null
  /// when the host does not look like Windows. Uses `cmd /c` so it works
  /// regardless of whether the default remote shell is cmd.exe or PowerShell.
  Future<String?> _probeWindowsArch(
    SshSession session, {
    required SshExecPriority priority,
  }) async {
    String output;
    try {
      output = await _runRawRemoteCommand(
        session,
        'cmd /c echo %OS% %PROCESSOR_ARCHITECTURE% %PROCESSOR_ARCHITEW6432%',
        priority: priority,
      );
    } on Object {
      return null;
    }
    final lower = output.toLowerCase();
    if (!lower.contains('windows_nt')) {
      return null;
    }
    if (lower.contains('arm64')) {
      return 'arm64';
    }
    if (lower.contains('amd64') || lower.contains('x86_64')) {
      return 'amd64';
    }
    if (lower.contains('x86')) {
      // 32-bit Windows: no bundled binary. Return the token so the caller fails
      // with an explicit "not bundled for windows-x86" instead of mis-selecting
      // the amd64 helper.
      return 'x86';
    }
    return null;
  }

  bool _isWindowsPlatform(String platform) => platform.startsWith('windows-');

  /// Extracts the SHA-256 digest from `certutil -hashfile` output, tolerating
  /// the byte-spaced formatting older certutil versions emit.
  String? _extractCertutilSha(String output) {
    for (final line in const LineSplitter().convert(output)) {
      final compact = line.replaceAll(RegExp(r'\s'), '').toLowerCase();
      if (RegExp(r'^[0-9a-f]{64}$').hasMatch(compact)) {
        return compact;
      }
    }
    return null;
  }

  // Multiple restored hosts can need a helper together. Share in-flight
  // work for the same entry and avoid concurrent decompression dictionaries.
  // No decoded helper is retained after its request completes.
  static final _unpackQueue = SerialTaskQueue();
  static final _unpacking =
      <(AssetBundle, MonkeyMuxManifestEntry), Future<Uint8List>>{};

  /// Unpacks the helper for [entry] on a worker and checks it.
  @visibleForTesting
  Future<Uint8List> loadAssetBytes(MonkeyMuxManifestEntry entry) {
    final bundle = _assetBundle ?? rootBundle;
    final key = (bundle, entry);
    return _unpacking.putIfAbsent(
      key,
      () => _unpackQueue
          .run(() async {
            final bytes = await bundle.load(entry.asset);
            final verified = await compute(_verifyAssetBytes, (
              Uint8List.sublistView(bytes),
              entry.encoding,
              entry.offset,
              entry.size,
              entry.sha256,
              entry.archiveSha256,
            ));
            return verified.asUnmodifiableView();
          })
          .whenComplete(() {
            _unpacking.remove(key);
          }),
    );
  }

  /// Whether [readSha] finds [expectedSha]. A failed check is a mismatch.
  Future<bool> _helperShaMatches(
    String expectedSha,
    Future<String?> Function() readSha,
  ) async {
    try {
      return await readSha() == expectedSha.toLowerCase();
    } on Exception {
      return false;
    }
  }

  Future<String> _runCertutilSha(
    SshSession session,
    String path, {
    required SshExecPriority priority,
  }) => _runRawRemoteCommand(
    session,
    'certutil -hashfile "$path" SHA256',
    priority: priority,
  );

  /// Throws unless the file just uploaded to [path] still has [expectedSha].
  Future<void> _verifyWindowsUpload(
    SshSession session,
    String path,
    String expectedSha, {
    required SshExecPriority priority,
    required String mismatchMessage,
  }) async {
    var output = '';
    try {
      output = await _runCertutilSha(session, path, priority: priority);
    } on Exception {
      // Reported as a mismatch below.
    }
    if (_extractCertutilSha(output) == expectedSha.toLowerCase()) {
      return;
    }
    if (_certutilBlockedFile.hasMatch(output)) {
      throw const MonkeyMuxHelperBlockedException();
    }
    throw MonkeyMuxInstallException(mismatchMessage);
  }

  /// ERROR_VIRUS_INFECTED and ERROR_VIRUS_DELETED while antivirus software
  /// holds the file, then ERROR_FILE_NOT_FOUND once it is quarantined. Matches
  /// the codes because certutil translates its messages.
  static final _certutilBlockedFile = RegExp(
    '0x(800700e1|800700e2|80070002)',
    caseSensitive: false,
  );

  /// Deletes what lost connections left of earlier uploads to [directory].
  /// Another device may be uploading the same version, so recent files stay.
  Future<void> _removeAbandonedUploads(
    SshSession session,
    String directory,
  ) async {
    try {
      await _runRawRemoteCommand(
        session,
        'find ${shellEscapePosixArg(directory)} -maxdepth 1 '
        "-name '.monkeymux.*.tmp' -mmin +60 -exec rm -f {} +",
        priority: SshExecPriority.low,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'abandoned_uploads_cleanup_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  Future<void> _removeRemoteTemporaryFile(
    SshSession session,
    String remotePath, {
    required SftpClient sftp,
  }) async {
    try {
      await sftp.remove(remotePath);
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.install',
        'temp_cleanup_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
  }
}

Uint8List _verifyAssetBytes(
  (Uint8List, String?, int, int, String, String?) input,
) {
  final (assetBytes, encoding, offset, size, expectedSha, archiveSha) = input;
  if (encoding == 'xz') {
    // Check the complete stream before early termination, including data
    // after the selected member. Bound allocations before trusting a size.
    const maxMemberBytes = 32 << 20;
    if (size <= 0 ||
        size > maxMemberBytes ||
        offset < 0 ||
        offset > 2 * maxMemberBytes ||
        archiveSha == null ||
        sha256.convert(assetBytes).toString() != archiveSha) {
      throw const MonkeyMuxInstallException(
        'The bundled MonkeyMux archive is damaged.',
      );
    }
  }
  final bytes = switch (encoding) {
    null || '' || 'none' => assetBytes,
    'xz' => _unpackXzMember(assetBytes, offset, size),
    _ => throw MonkeyMuxInstallException(
      'Unsupported MonkeyMux asset encoding: $encoding',
    ),
  };
  if (bytes.length != size || sha256.convert(bytes).toString() != expectedSha) {
    throw const MonkeyMuxInstallException(
      'Bundled MonkeyMux checksum does not match the manifest.',
    );
  }
  return bytes;
}

/// Returns [size] bytes at [offset] of the unpacked [archive].
///
/// Stops as soon as it has them, so the helpers that follow cost nothing and
/// memory stays at the archive, its dictionary and this one helper.
Uint8List _unpackXzMember(Uint8List archive, int offset, int size) {
  try {
    // Neither holds a resource, and closing the decoder early would report the
    // rest of the archive as missing.
    // ignore: close_sinks
    final member = _ArchiveMemberSink(offset, size);
    // The archive and the extracted member have independent SHA-256 checks.
    // ignore: close_sinks
    final decoder = XzChunkedDecoder(
      member,
      verify: false,
      maxDictionarySize: 16 << 20,
    );
    const pieceLength = 64 * 1024;
    for (
      var start = 0;
      start < archive.length && !member.isComplete;
      start += pieceLength
    ) {
      decoder.add(
        Uint8List.sublistView(
          archive,
          start,
          min(start + pieceLength, archive.length),
        ),
      );
    }
    if (member.isComplete) {
      return member.bytes;
    }
  } on Object {
    // Reported below: a damaged archive can fail in many ways.
  }
  throw const MonkeyMuxInstallException(
    'The bundled MonkeyMux archive is damaged.',
  );
}

/// Keeps one range of the bytes written to it and drops the rest.
class _ArchiveMemberSink implements Sink<List<int>> {
  _ArchiveMemberSink(this._offset, int size) : bytes = Uint8List(size);

  final int _offset;
  final Uint8List bytes;
  var _position = 0;

  bool get isComplete => _position >= _offset + bytes.length;

  @override
  void add(List<int> data) {
    final from = max(_position, _offset);
    final to = min(_position + data.length, _offset + bytes.length);
    if (from < to) {
      bytes.setRange(from - _offset, to - _offset, data, from - _position);
    }
    _position += data.length;
  }

  @override
  void close() {}
}

class _MonkeyMuxInstallInFlight {
  _MonkeyMuxInstallInFlight({required this.canPrompt});

  final bool canPrompt;
  final _completer = Completer<MonkeyMuxInstallation>();
  bool _superseded = false;

  Future<MonkeyMuxInstallation> get future => _completer.future;

  void bind(Future<MonkeyMuxInstallation> operation) {
    operation
        .then(
          (installation) {
            if (!_superseded && !_completer.isCompleted) {
              _completer.complete(installation);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!_superseded && !_completer.isCompleted) {
              _completer.completeError(error, stackTrace);
            }
          },
        )
        .ignore();
  }

  void supersedeWith(Future<MonkeyMuxInstallation> replacement) {
    if (_completer.isCompleted) {
      return;
    }
    _superseded = true;
    replacement
        .then(
          (installation) {
            if (!_completer.isCompleted) {
              _completer.complete(installation);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!_completer.isCompleted) {
              _completer.completeError(error, stackTrace);
            }
          },
        )
        .ignore();
  }
}

MonkeyMuxInstallException _commandFailed(int status) =>
    MonkeyMuxInstallException(
      'Remote command failed with exit status $status.',
    );

Future<String> _runRemoteCommand(
  SshSession session,
  String command, {
  SshExecPriority priority = SshExecPriority.normal,
  bool Function()? cancelled,
  void Function(String chunk)? onOutput,
}) => session.runQueuedExec(() async {
  final execSession = await openSshExec(
    session.executeWhileAuthorized(_markRemoteCommandDone(command), cancelled),
    _monkeyMuxInstallTimeout,
  );
  var finished = false;
  try {
    execSession.stderr.drain<void>().ignore();
    final output = await _readStdoutUntilMarker(execSession, onOutput);
    finished = true;
    return output;
  } finally {
    if (finished) {
      execSession.close();
    } else {
      unawaited(
        closeAbandonedSshExec(execSession, grace: Duration.zero).then<void>(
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
}, priority: priority);

/// Runs a command without the POSIX completion-marker wrapper, collecting stdout
/// until the channel closes. Used for probes and Windows shells (cmd.exe /
/// PowerShell) that cannot evaluate the POSIX marker script.
Future<String> _runRawRemoteCommand(
  SshSession session,
  String command, {
  SshExecPriority priority = SshExecPriority.normal,
  bool Function()? cancelled,
}) => session.runQueuedExec(() async {
  final execSession = await openSshExec(
    session.executeWhileAuthorized(command, cancelled),
    _monkeyMuxInstallTimeout,
  );
  final chunks = StreamIterator(
    // Windows tools write localized text and paths in the console code page.
    // Every value read from this output is ASCII.
    execSession.stdout.cast<List<int>>().transform(
      const Utf8Decoder(allowMalformed: true),
    ),
  );
  var finished = false;
  try {
    execSession.stderr.drain<void>().ignore();
    final output = await (() async {
      final output = StringBuffer();
      while (await chunks.moveNext()) {
        output.write(chunks.current);
      }
      return output.toString();
    })().timeout(_monkeyMuxInstallTimeout);
    finished = true;
    return output;
  } finally {
    chunks.cancel().ignore();
    if (finished) {
      execSession.close();
    } else {
      unawaited(
        closeAbandonedSshExec(execSession, grace: Duration.zero).then<void>(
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
}, priority: priority);

String _markRemoteCommandDone(String command) =>
    '{ printf ${shellEscapePosixArg('\n$_monkeyMuxExecStartMarker\n')}; '
    '$command; __monkeymux_status__=\$?; '
    'printf ${shellEscapePosixArg('\n$_monkeyMuxExecMarker:%s\n')} '
    r'"$__monkeymux_status__"; }';

// Use the same framing for completed probes and partial platform output.
String _withoutLoginBanner(String text) {
  final start = text.indexOf('$_monkeyMuxExecStartMarker\n');
  return start < 0
      ? text
      : text.substring(start + _monkeyMuxExecStartMarker.length + 1);
}

Future<String> _readStdoutUntilMarker(
  SSHSession execSession,
  void Function(String chunk)? onOutput,
) async {
  final chunks = StreamIterator(
    execSession.stdout.cast<List<int>>().transform(utf8.decoder),
  );
  Stream<String> output() async* {
    while (await chunks.moveNext()) {
      yield chunks.current;
    }
  }

  try {
    final result = await readCommandOutputUntilMarker(
      output(),
      _monkeyMuxExecMarker,
      onChunk: onOutput,
    ).timeout(_monkeyMuxInstallTimeout);
    if (result.status != 0) {
      throw _commandFailed(result.status!);
    }
    return _withoutLoginBanner(result.output).trimRight();
  } on CommandOutputMarkerMissingException {
    throw const MonkeyMuxInstallException(
      'Remote command closed before completion marker.',
    );
  } finally {
    chunks.cancel().ignore();
  }
}
