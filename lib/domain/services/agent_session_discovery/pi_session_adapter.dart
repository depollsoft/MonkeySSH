part of '../agent_session_discovery_service.dart';

const _piLabelCacheMaxEntries = 512;

const _piSessionLabelExtractorScript = r'''
const fs = require("fs");
const readline = require("readline");

function normalizedText(value) {
  return typeof value === "string"
    ? value.replace(/\s+/g, " ").trim()
    : "";
}

function messageText(message) {
  if (!message || message.role !== "user") return "";
  if (typeof message.content === "string") {
    return normalizedText(message.content);
  }
  if (!Array.isArray(message.content)) return "";
  return normalizedText(
    message.content
      .filter((part) => part && part.type === "text")
      .map((part) => typeof part.text === "string" ? part.text : "")
      .join(" "),
  );
}

async function emitLabel(path) {
  let firstUserMessage = "";
  let sessionName;
  try {
    // Bounded work per transcript: a name or prompt past this stays unread
    // and the row keeps its fallback label.
    const lines = readline.createInterface({
      input: fs.createReadStream(path, { encoding: "utf8", end: 262143 }),
      crlfDelay: Infinity,
    });
    for await (const line of lines) {
      let entry;
      try {
        entry = JSON.parse(line);
      } catch (_) {
        continue;
      }
      if (entry && entry.type === "session_info") {
        sessionName = normalizedText(entry.name);
      } else if (
        !firstUserMessage &&
        entry &&
        entry.type === "message"
      ) {
        firstUserMessage = messageText(entry.message);
      }
    }
    const label = normalizedText(sessionName) || firstUserMessage;
    if (!label) return;
    const boundedLabel = label.slice(0, 512);
    process.stdout.write(
      path + "\x1f" + Buffer.from(boundedLabel).toString("base64") + "\n",
    );
  } catch (_) {
    // One unreadable session must not hide metadata from the others.
  }
}

(async () => {
  for (const path of process.argv.slice(2)) {
    await emitLabel(path);
  }
})();
''';

/// Parses the authoritative first record from a Pi session.
///
/// A valid Pi session file starts with a `type=session` JSON object containing
/// its id, cwd, and creation timestamp. Identifiable labels are extracted by a
/// separate bounded remote pass that never transfers full transcripts.
@visibleForTesting
({String? sessionId, String? workingDirectory, DateTime? createdAt, bool valid})
parsePiSessionHeader(String raw) {
  final firstLine = const LineSplitter().convert(raw.trimLeft()).firstOrNull;
  final decoded = firstLine == null ? null : _tryDecodeJsonObject(firstLine);
  if (decoded == null || _readStringField(decoded, 'type') != 'session') {
    return (
      sessionId: null,
      workingDirectory: null,
      createdAt: null,
      valid: false,
    );
  }
  final sessionId = _readStringField(decoded, 'id')?.trim();
  final workingDirectory = _readStringField(decoded, 'cwd')?.trim();
  return (
    sessionId: sessionId,
    workingDirectory: workingDirectory,
    createdAt: _parseDateTimeValue(decoded['timestamp']),
    valid:
        sessionId != null &&
        sessionId.isNotEmpty &&
        workingDirectory != null &&
        workingDirectory.isNotEmpty,
  );
}

/// Parses compact Pi label records emitted by the remote metadata extractor.
///
/// Each line is `<session-path><US><base64-label>`. Only an explicit Pi
/// `session_info` name or the first user text message is ever emitted; images,
/// tool results, assistant messages, and full transcripts stay remote.
@visibleForTesting
Map<String, String> parsePiSessionLabelOutput(String output) {
  final labels = <String, String>{};
  for (final line in const LineSplitter().convert(output)) {
    final separator = line.indexOf('\x1f');
    if (separator <= 0 || separator == line.length - 1) continue;
    final path = line.substring(0, separator).trim();
    if (path.isEmpty) continue;
    try {
      final label = utf8
          .decode(base64Decode(line.substring(separator + 1).trim()))
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (label.isNotEmpty) labels[path] = _summarizeSessionText(label);
    } on Object {
      // Ignore one malformed record without hiding labels from other sessions.
    }
  }
  return labels;
}

/// Encodes a working directory the way Pi names the bucket it stores that
/// directory's sessions in: the path without its leading separator, with every
/// separator and drive colon replaced by `-`, wrapped in `--`.
@visibleForTesting
String? piEncodedSessionDirectoryName(String? workingDirectory) {
  final trimmed = _trimWorkingDirectory(workingDirectory);
  if (trimmed == null) return null;
  // Pi encodes its resolved cwd, which never carries a trailing separator, so
  // a scope directory that does must shed it or it gains a stray `-`.
  final withoutTrailingSeparator = trimmed.replaceFirst(RegExp(r'[/\\]+$'), '');
  final withoutLeadingSeparator = withoutTrailingSeparator.replaceFirst(
    RegExp(r'^[/\\]'),
    '',
  );
  if (withoutLeadingSeparator.isEmpty) return null;
  final encoded = withoutLeadingSeparator.replaceAll(RegExp(r'[/\\:]'), '-');
  return '--$encoded--';
}

/// Session discovery adapter for Pi (`~/.pi/agent/sessions`).
final class _PiSessionDiscoveryAdapter extends _AgentSessionDiscoveryAdapter {
  /// Pi labels by remote identity and path, valid while the transcript keeps
  /// its mtime and size. A null label records a bounded miss.
  final Map<
    (_AgentSessionDiscoveryScopeKey, String),
    ({DateTime modifiedAt, int size, String? label})
  >
  _labelCache = {};

  @override
  AgentLaunchTool get tool => AgentLaunchTool.pi;

  @override
  void invalidateSession(
    bool Function(_AgentSessionDiscoveryScopeKey scopeKey) matchesScope,
  ) {
    _labelCache.removeWhere((key, _) => matchesScope(key.$1));
  }

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverPiSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverPiSessions(
    AgentSessionDiscoveryService service,
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final sessionFiles = await _listPiSessionFiles(
        service,
        session,
        workingDirectory,
        relatedWorkingDirectories,
        scanLimit: scanLimit,
      );
      if (sessionFiles.isEmpty) {
        DiagnosticsLogService.instance.debug(
          'agent.discovery',
          'pi_complete',
          fields: {
            'connectionId': session.connectionId,
            'candidateCount': 0,
            'snapshotCount': 0,
            'returnedCount': 0,
            'previewOnly': previewOnly,
            'hadError': false,
          },
        );
        return _ToolDiscoveryResult.success(AgentLaunchTool.pi, []);
      }
      final recentSessionFiles = sessionFiles
          .take(metadataReadLimit)
          .toList(growable: false);
      final recentSessionPaths = recentSessionFiles
          .map((file) => file.path)
          .toList(growable: false);
      // Pi's first JSONL record is the complete session header. Reading exactly
      // that line avoids every image, tool result, and transcript-size concern.
      final snapshots = await service._readRemoteFileSnapshots(
        session,
        recentSessionPaths,
        maxLines: 1,
      );
      final rows =
          <({_ListedFile file, String id, String cwd, DateTime? at})>[];
      var hadError = false;

      for (final file in recentSessionFiles) {
        final snapshot = snapshots[file.path];
        if (snapshot == null) {
          hadError = true;
          continue;
        }
        try {
          final header = parsePiSessionHeader(snapshot.content);
          final sessionId = header.sessionId?.trim();
          final sessionWorkingDirectory = header.workingDirectory?.trim();
          if (sessionId == null ||
              sessionId.isEmpty ||
              sessionWorkingDirectory == null ||
              sessionWorkingDirectory.isEmpty) {
            hadError = true;
            continue;
          }
          rows.add((
            file: file,
            id: sessionId,
            cwd: sessionWorkingDirectory,
            // The header timestamp is creation time. File mtime tracks the
            // latest turn and is therefore the picker ordering authority.
            at: file.modifiedAt ?? header.createdAt,
          ));
        } on Object {
          hadError = true;
        }
      }
      _ToolDiscoveryResult labelled(
        Map<String, String> labels, {
        Future<_ToolDiscoveryResult>? enrichment,
      }) => _ToolDiscoveryResult.success(
        AgentLaunchTool.pi,
        sortAndLimitDiscoveredSessions([
          for (final row in rows)
            ToolSessionInfo(
              toolName: AgentLaunchTool.pi.label,
              sessionId: row.id,
              workingDirectory: row.cwd,
              lastActive: row.at,
              summary:
                  labels[row.file.path] ??
                  'Pi session ${_truncateSessionIdValue(row.id)}',
            ),
        ], max),
        hadError: hadError,
        enrichment: enrichment,
      );
      final identity = _AgentSessionDiscoveryScopeKey.fromSession(
        session,
        workingDirectory: null,
      );
      final cachedLabels = <String, String>{};
      final misses = <_ListedFile>[];
      for (final row in rows) {
        final file = row.file;
        final cached = _labelCache[(identity, file.path)];
        if (cached != null &&
            cached.modifiedAt == file.modifiedAt &&
            cached.size == file.size) {
          if (cached.label case final label?) cachedLabels[file.path] = label;
        } else {
          misses.add(file);
        }
      }
      DiagnosticsLogService.instance.debug(
        'agent.discovery',
        'pi_complete',
        fields: {
          'connectionId': session.connectionId,
          'candidateCount': sessionFiles.length,
          'snapshotCount': snapshots.length,
          'parsedCount': rows.length,
          'cachedLabelCount': cachedLabels.length,
          'labelMissCount': misses.length,
          'previewOnly': previewOnly,
          'hadError': hadError,
        },
      );
      // Header rows are already resumable; a preview never waits for labels.
      if (previewOnly || misses.isEmpty || session.remoteIsWindows) {
        return labelled(cachedLabels);
      }
      return labelled(
        cachedLabels,
        enrichment:
            _readPiSessionLabels(
              service,
              session,
              misses.map((file) => file.path).toList(growable: false),
            ).then((extracted) {
              final labels = extracted ?? const <String, String>{};
              for (final file in misses) {
                final (:modifiedAt, :size, path: _) = file;
                // Retry a failed extraction; cache a completed one, misses too.
                if (extracted == null || modifiedAt == null || size == null) {
                  continue;
                }
                if (_labelCache.length >= _piLabelCacheMaxEntries) {
                  _labelCache.remove(_labelCache.keys.first);
                }
                _labelCache[(identity, file.path)] = (
                  modifiedAt: modifiedAt,
                  size: size,
                  label: labels[file.path],
                );
              }
              return labelled({...cachedLabels, ...labels});
            }),
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'agent.discovery',
        'tool_failed',
        fields: {
          'connectionId': session.connectionId,
          'tool': 'pi',
          'errorType': error.runtimeType,
        },
      );
      return _ToolDiscoveryResult.failure(AgentLaunchTool.pi);
    }
  }

  /// Extracts Pi labels for [sessionPaths], or null when extraction failed.
  Future<Map<String, String>?> _readPiSessionLabels(
    AgentSessionDiscoveryService service,
    SshSession session,
    List<String> sessionPaths,
  ) async {
    try {
      final encodedScript = base64Encode(
        utf8.encode(_piSessionLabelExtractorScript),
      );
      final output = await service._exec(
        session,
        r'NODE_BIN=$(command -v node 2>/dev/null); '
        r'[ -n "$NODE_BIN" ] || exit 0; '
        r'"$NODE_BIN" -e '
        '${shellEscapePosix('eval(Buffer.from(process.argv[1], "base64").toString("utf8"))')} '
        '${shellEscapePosix(encodedScript)} '
        '${sessionPaths.map(shellEscapePosix).join(' ')}',
      );
      return parsePiSessionLabelOutput(output);
    } on Object {
      // Session rows remain resumable with their id when label extraction is
      // unavailable, so metadata polish never breaks discovery itself.
      return null;
    }
  }

  /// Lists Pi sessions from buckets for the pane cwd and its Git worktrees.
  ///
  /// Every bucket comes from an explicit directory returned by the repository's
  /// `git worktree list`; there is no global session-store scan.
  Future<List<_ListedFile>> _listPiSessionFiles(
    AgentSessionDiscoveryService service,
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories, {
    required int scanLimit,
  }) async {
    final buckets = <String>{
      ?piEncodedSessionDirectoryName(workingDirectory),
      ...relatedWorkingDirectories
          .map(piEncodedSessionDirectoryName)
          .whereType<String>(),
    }.toList(growable: false);
    if (buckets.isEmpty) return const <_ListedFile>[];
    final output = session.remoteIsWindows
        ? await service._execWindowsPowerShell(
            session,
            windowsListNewestFilesScript(
              relativeRoot: '.pi/agent/sessions/${buckets.first}',
              additionalRelativeRoots: buckets
                  .skip(1)
                  .map((bucket) => '.pi/agent/sessions/$bucket')
                  .toList(growable: false),
              includeGlobs: const ['*.jsonl'],
              limit: scanLimit,
            ),
          )
        : await service._exec(
            session,
            posixListNewestFilesCommand(
              'find ${buckets.map((bucket) => '"\$HOME"/.pi/agent/sessions/${shellEscapePosix(bucket)}').join(' ')} '
              '-maxdepth 1 -name "*.jsonl" -type f',
              scanLimit,
              withSize: true,
            ),
            sourceProfile: false,
          );
    return _parseListedFiles(output).take(scanLimit).toList(growable: false);
  }
}
