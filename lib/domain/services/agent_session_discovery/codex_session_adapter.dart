part of '../agent_session_discovery_service.dart';

/// The text that marks a Codex rollout record discovery reads besides the
/// session header: a turn's context, which repeats the working directory,
/// and a prompt in either of the forms Codex has logged.
const _codexRolloutMetadataMarkers = <String>[
  '"type":"turn_context"',
  '"role":"user"',
  '"type":"user_message"',
];

/// What [parseCodexRolloutMetadata] reads from a rollout head.
typedef _CodexRolloutMetadata = ({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool isSubagent,
  bool parsedAny,
});

/// What discovery knows of a rollout, and whether its prompts were searched
/// or only its header read.
typedef _CodexRolloutRead = ({_CodexRolloutMetadata metadata, bool searched});

/// How much of a rollout's start holds the ids of its session header.
const _codexRolloutHeaderBytes = 4096;

/// How much of a rollout's start is searched for the first prompt. It
/// follows the header, the tool list and the instructions Codex injects,
/// which already come to some 200 KB and grow with the tools configured.
const _codexRolloutSearchLines = 80;
const _codexRolloutSearchBytes = 1024 * 1024;

/// Parses Codex rollout metadata from the head of a rollout JSONL file.
@visibleForTesting
({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool isSubagent,
  bool parsedAny,
})
parseCodexRolloutMetadata(String raw) {
  String? sessionId;
  String? summary;
  String? workingDirectory;
  DateTime? updatedAt;
  var isSubagent = false;
  var parsedAny = false;

  for (final line in const LineSplitter().convert(raw)) {
    // A record the snapshot read cut short still names its leading fields.
    final decoded =
        _tryDecodeJsonObject(line) ?? decodeTruncatedJsonObject(line);
    if (decoded == null) continue;
    parsedAny = true;

    final payload = _readMapField(decoded, 'payload');
    sessionId ??=
        _readStringField(payload, 'id') ?? _readStringField(decoded, 'id');
    workingDirectory ??=
        _readStringField(payload, 'cwd') ?? _readStringField(decoded, 'cwd');
    updatedAt ??= _parseDateTimeValue(decoded['timestamp']);

    if (!isSubagent && _isCodexSubagentPayload(payload)) {
      isSubagent = true;
    }

    if (summary != null) continue;
    final prompt = _codexRolloutPrompt(decoded, payload);
    if (prompt != null) summary = _summarizeSessionText(prompt);
  }

  return (
    sessionId: sessionId,
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
    isSubagent: isSubagent,
    parsedAny: parsedAny,
  );
}

bool _isCodexSubagentPayload(Map<String, dynamic>? payload) {
  if (payload == null) return false;
  final parentThreadId = _readStringField(payload, 'parent_thread_id')?.trim();
  if (parentThreadId != null && parentThreadId.isNotEmpty) return true;
  final source = payload['source'];
  if (source is Map && source.containsKey('subagent')) return true;
  if (source is String && source.trimLeft().startsWith('subagent')) {
    return true;
  }
  return false;
}

/// Returns the prompt a Codex rollout record carries, if any.
///
/// Codex before 0.160 logged prompts as `user_message` events. Later versions
/// log only user messages, where AGENTS.md, environment, and skill context
/// precede the prompt.
String? _codexRolloutPrompt(
  Map<String, dynamic> record,
  Map<String, dynamic>? payload,
) {
  final recordType = _readStringField(record, 'type');
  final payloadType = _readStringField(payload, 'type');
  if (recordType == 'event_msg' && payloadType == 'user_message') {
    final message = _readStringField(payload, 'message')?.trim();
    return message == null || message.isEmpty ? null : message;
  }
  if (recordType != 'response_item' ||
      payloadType != 'message' ||
      _readStringField(payload, 'role') != 'user') {
    return null;
  }
  final content = payload?['content'];
  if (content is! List) return null;
  for (final part in content) {
    if (part is! Map || part['type'] != 'input_text') continue;
    final text = part['text'];
    if (text is! String) continue;
    final prompt = text.trim();
    if (prompt.isEmpty || codexInjectedContextPrefixes.any(prompt.startsWith)) {
      continue;
    }
    return prompt;
  }
  return null;
}

String? _extractCodexThreadId(String fileName) {
  final match = RegExp(
    r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$',
  ).firstMatch(fileName);
  return match?.group(1);
}

class _CodexSessionIndexResult {
  const _CodexSessionIndexResult({
    required this.entries,
    this.hadError = false,
  });

  final Map<String, _CodexSessionIndexEntry> entries;
  final bool hadError;
}

class _CodexSessionIndexEntry {
  const _CodexSessionIndexEntry({this.threadName, this.updatedAt});

  final String? threadName;
  final DateTime? updatedAt;
}

/// Resolves the active Codex state root in POSIX shells, honoring a non-blank
/// `CODEX_HOME` and otherwise falling back to `$HOME/.codex`.
const _posixCodexRootAssignment =
    r'CODEX_ROOT=$(printf "%s" "${CODEX_HOME:-}" | '
    r'sed "s/^[[:space:]]*//; s/[[:space:]]*$//"); '
    r'while [ "${CODEX_ROOT%/}" != "$CODEX_ROOT" ] && '
    r'[ "$CODEX_ROOT" != "/" ]; do CODEX_ROOT=${CODEX_ROOT%/}; done; '
    r'[ -n "$CODEX_ROOT" ] || CODEX_ROOT="$HOME/.codex"; ';

/// Builds the Windows PowerShell script used by Codex session discovery to list
/// newest rollout files, honoring `CODEX_HOME` over `%USERPROFILE%\.codex`.
@visibleForTesting
String buildWindowsCodexRolloutsListScript(int limit) =>
    windowsListNewestFilesScript(
      relativeRoot: '.codex/sessions',
      includeGlobs: const ['rollout-*.jsonl'],
      limit: limit,
      overrideRootEnvironmentVariable: 'CODEX_HOME',
      overrideRelativeRoot: 'sessions',
    );

/// Builds the Windows PowerShell script used by Codex session discovery to tail
/// `session_index.jsonl`, honoring `CODEX_HOME` over `%USERPROFILE%\.codex`.
@visibleForTesting
String buildWindowsCodexSessionIndexTailScript(int lines) =>
    windowsTailFileScript(
      relativePath: '.codex/session_index.jsonl',
      lines: lines,
      overrideRootEnvironmentVariable: 'CODEX_HOME',
      overrideRelativePath: 'session_index.jsonl',
    );

/// Session discovery adapter for Codex CLI (`$CODEX_HOME` or `~/.codex`).
final class _CodexSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.codex;

  @override
  List<String> get requiredLoginEnvVars => const <String>['CODEX_HOME'];

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverCodexSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverCodexSessions(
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
      final output = session.remoteIsWindows
          ? await service._execWindowsPowerShell(
              session,
              buildWindowsCodexRolloutsListScript(scanLimit),
            )
          : await service._exec(
              session,
              '$_posixCodexRootAssignment'
              '${posixListNewestFilesCommand(r'find "$CODEX_ROOT/sessions" -name "rollout-*.jsonl" -type f', scanLimit, withSize: true)}',
            );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.codex, []);
      }

      final rollouts = _parseListedFiles(output)
          .take(metadataReadLimit)
          .toList(growable: false);
      // The thread names and the rollout headers are independent reads.
      final sessionIndexRead = _readCodexSessionIndex(
        service,
        session,
        metadataReadLimit,
      );
      final identity = _AgentSessionDiscoveryScopeKey.fromSession(
        session,
        workingDirectory: null,
      );
      final rolloutMetadata = <String, _CodexRolloutRead>{
        for (final file in rollouts)
          if (service._cachedTranscriptMetadata<_CodexRolloutRead>(
                identity,
                file,
              )
              case (:final metadata)?)
            file.path: metadata,
      };
      var hadError = false;

      // Parses what a read returned for [files] and remembers it. [searched]
      // says the read covered the prompts, not only the header.
      void record(
        Iterable<_ListedFile> files,
        Map<String, _RemoteFileSnapshot> snapshots, {
        required bool searched,
      }) {
        for (final file in files) {
          final snapshot = snapshots[file.path];
          if (snapshot == null) {
            hadError = true;
            continue;
          }
          try {
            final read = parseCodexRolloutMetadata(snapshot.content);
            if (snapshot.content.trim().isNotEmpty && !read.parsedAny) {
              hadError = true;
              continue;
            }
            final header = rolloutMetadata[file.path]?.metadata;
            final metadata = (
              sessionId: header?.sessionId ?? read.sessionId,
              summary: header?.summary ?? read.summary,
              workingDirectory:
                  header?.workingDirectory ?? read.workingDirectory,
              updatedAt: header?.updatedAt ?? read.updatedAt,
              isSubagent: (header?.isSubagent ?? false) || read.isSubagent,
              parsedAny: true,
            );
            final value = (
              metadata: metadata,
              searched:
                  searched || metadata.summary != null || metadata.isSubagent,
            );
            rolloutMetadata[file.path] = value;
            service._cacheTranscriptMetadata(identity, file, value);
          } on Object {
            hadError = true;
          }
        }
      }

      // A rollout opens with its session header, whose ids come before the
      // base prompt it also carries, so the first few KB identify a session.
      final unread = rollouts
          .where((file) => !rolloutMetadata.containsKey(file.path))
          .toList(growable: false);
      record(
        unread,
        await service._readRemoteFileSnapshots(
          session,
          unread.map((file) => file.path),
          maxBytes: _codexRolloutHeaderBytes,
        ),
        searched: false,
      );
      final sessionIndex = await sessionIndexRead;
      hadError = hadError || sessionIndex.hadError;

      // The prompts, and the working directory each turn repeats, lie past
      // the header among instructions, tool output and reasoning that stay
      // on the remote.
      Future<void> search(Iterable<_ListedFile> files) async {
        final unsearched = files
            .where((file) => !(rolloutMetadata[file.path]?.searched ?? false))
            .toList(growable: false);
        if (unsearched.isEmpty) return;
        record(
          unsearched,
          await service._readRemoteFileSnapshots(
            session,
            unsearched.map((file) => file.path),
            maxLines: _codexRolloutSearchLines,
            scanBytes: _codexRolloutSearchBytes,
            lineFilter: _codexRolloutMetadataMarkers,
            maxLineBytes: _transcriptSnapshotMaxLineBytes,
          ),
          searched: true,
        );
      }

      // A header without a working directory cannot be scoped, so those
      // rollouts are searched before anything is listed.
      await search(
        rollouts.where((file) {
          final read = rolloutMetadata[file.path];
          return read != null &&
              !read.metadata.isSubagent &&
              read.metadata.workingDirectory == null;
        }),
      );

      final filesBySessionId = <String, _ListedFile>{};
      final unnamed = <String>{};
      _ToolDiscoveryResult listed({
        required bool normalize,
        Future<_ToolDiscoveryResult>? enrichment,
        int? limit,
      }) {
        final sessions = <ToolSessionInfo>[];
        filesBySessionId.clear();
        unnamed.clear();
        for (final file in rollouts) {
          final metadata = rolloutMetadata[file.path]?.metadata;
          // Internal subagent rollouts (Guardian review, code review, spawned
          // worker threads) belong to their parent session.
          if (metadata?.isSubagent ?? false) continue;
          final fileName = file.path.split('/').last.replaceAll('.jsonl', '');
          final threadId = _extractCodexThreadId(fileName);
          final threadInfo = threadId != null
              ? sessionIndex.entries[threadId]
              : null;
          final sessionId = threadId ?? metadata?.sessionId ?? fileName;
          final summary = threadInfo?.threadName ?? metadata?.summary;
          filesBySessionId[sessionId] = file;
          if (summary == null) unnamed.add(sessionId);
          sessions.add(
            ToolSessionInfo(
              toolName: AgentLaunchTool.codex.label,
              sessionId: sessionId,
              workingDirectory: metadata?.workingDirectory,
              // The rollout head records creation, so a resumed session's
              // mtime is the better recency signal when the index has no
              // update time.
              lastActive:
                  threadInfo?.updatedAt ??
                  file.modifiedAt ??
                  metadata?.updatedAt,
              summary: summary,
            ),
          );
        }
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.codex,
          service._scopeSessions(
            sessions,
            workingDirectory,
            relatedWorkingDirectories,
            limit ?? max,
            normalize: normalize,
          ),
          hadError: hadError,
          enrichment: enrichment,
        );
      }

      // The rows are complete once each has a name. Search unnamed candidates
      // from the full bounded rollout set until [max] usable named rows are
      // already guaranteed, so an empty newest rollout never prevents the next
      // rollout's prompt from being read before the display cap is applied.
      final allCandidates = listed(normalize: false, limit: rollouts.length);
      final unnamedToSearch = <_ListedFile>[];
      var usableNamedCount = 0;
      for (final info in allCandidates.sessions) {
        final isUnnamed = unnamed.contains(info.sessionId);
        if (isUnnamed) {
          final file = filesBySessionId[info.sessionId];
          if (file != null && !(rolloutMetadata[file.path]?.searched ?? true)) {
            unnamedToSearch.add(file);
          }
          continue;
        }
        if (normalizeDiscoveredSessionInfo(
              info,
              activeWorkingDirectory: workingDirectory,
            ) !=
            null) {
          usableNamedCount++;
          if (usableNamedCount >= max) break;
        }
      }
      if (unnamedToSearch.isEmpty) return listed(normalize: true);
      return listed(
        normalize: false,
        enrichment: search(unnamedToSearch).then(
          (_) => listed(normalize: true),
          // The rows keep the names they have.
          onError: (Object _) {
            hadError = true;
            return listed(normalize: true);
          },
        ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.codex);
    }
  }

  Future<_CodexSessionIndexResult> _readCodexSessionIndex(
    AgentSessionDiscoveryService service,
    SshSession session,
    int scanLimit,
  ) async {
    try {
      final output = session.remoteIsWindows
          ? await service._execWindowsPowerShell(
              session,
              buildWindowsCodexSessionIndexTailScript(scanLimit * 5),
            )
          : await service._exec(
              session,
              '$_posixCodexRootAssignment'
              'tail -n ${scanLimit * 5} '
              r'"$CODEX_ROOT/session_index.jsonl" 2>/dev/null',
            );
      if (output.trim().isEmpty) {
        return const _CodexSessionIndexResult(entries: {});
      }

      final entries = <String, _CodexSessionIndexEntry>{};
      var hadError = false;
      for (final line in output.trim().split('\n').reversed) {
        if (line.trim().isEmpty) continue;
        final decoded = _tryDecodeJsonObject(line);
        if (decoded == null) {
          hadError = true;
          continue;
        }
        final id = _readStringField(decoded, 'id');
        if (id == null || id.isEmpty || entries.containsKey(id)) continue;
        entries[id] = _CodexSessionIndexEntry(
          threadName: _readStringField(decoded, 'thread_name'),
          updatedAt: _parseDateTimeValue(decoded['updated_at']),
        );
      }
      return _CodexSessionIndexResult(entries: entries, hadError: hadError);
    } on Object {
      return const _CodexSessionIndexResult(entries: {}, hadError: true);
    }
  }
}
