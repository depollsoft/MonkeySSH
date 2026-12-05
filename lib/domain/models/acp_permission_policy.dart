/// Granular ACP permission policies and fail-closed workspace edit evaluation.
///
/// Paths inspected here come from provider tool calls and are never logged or
/// sent to telemetry.
library;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_updates.dart';

/// Maximum distinct candidate file paths extracted for one tool call before
/// failing closed (`null` = unknown).
const int kAcpMaxChangedPaths = 256;

/// Maximum distinct tool calls tracked per session in [AcpToolCallPathTracker].
const int kAcpMaxTrackedToolCalls = 512;

/// Prefix identifying Antigravity `interaction_*` user-input permission
/// requests, which must never be auto-approved.
const String kAcpInteractionToolCallPrefix = 'interaction_';

/// Client-side permission policy for an ACP session.
enum AcpPermissionPolicy {
  /// Prompt the user for every permission request and file write.
  ask,

  /// Auto-approve workspace-contained file mutations (`edit`, `delete`, `move`
  /// with checkable paths canonicalizing inside allowed roots, and validated
  /// `fs/write_text_file` writes). Prompt for everything else.
  autoAcceptEdits,

  /// Auto-approve supported permission requests (except `interaction_*`
  /// user-input questions) and validated `fs/write_text_file` writes inside
  /// allowed roots.
  yolo,
}

/// Accumulated tool-call metadata tracked across `tool_call` and
/// `tool_call_update` notifications for fail-closed permission evaluation.
@immutable
final class AcpTrackedToolCallState {
  /// Creates tracked tool-call state.
  AcpTrackedToolCallState({
    this.toolKind,
    List<String> changedPaths = const <String>[],
    this.pathsUnknown = false,
  }) : changedPaths = List<String>.unmodifiable(changedPaths);

  /// Most recently observed tool kind, if any.
  final AcpToolKind? toolKind;

  /// Accumulated checkable candidate paths (deduplicated, bounded by
  /// [kAcpMaxChangedPaths]).
  final List<String> changedPaths;

  /// Whether any observed update for this tool call carried unknown or
  /// uncheckable path metadata (sticky fail-closed flag).
  final bool pathsUnknown;
}

/// Decision produced by [AcpPermissionPolicyEvaluator].
@immutable
final class AcpPermissionPolicyDecision {
  /// Prompt the user instead of auto-approving.
  const AcpPermissionPolicyDecision.ask()
    : autoApprove = false,
      selectedOption = null;

  /// Auto-approve by selecting [option].
  const AcpPermissionPolicyDecision.allow(AcpPermissionOption option)
    : autoApprove = true,
      selectedOption = option;

  /// Whether the request should be auto-approved without prompting the user.
  final bool autoApprove;

  /// The agent-provided permission option to select when [autoApprove] is true.
  final AcpPermissionOption? selectedOption;
}

/// Callback that verifies a single candidate path canonicalizes strictly
/// inside the session's allowed workspace roots (including symlink and
/// dangling-symlink checks).
typedef AcpWorkspacePathContainmentChecker = Future<bool> Function(
  String candidatePath,
);

/// Whether [toolCallId] names an `interaction_*` user-input question rather
/// than a tool approval.
bool isAcpInteractionToolCallId(String toolCallId) =>
    toolCallId.startsWith(kAcpInteractionToolCallPrefix);

/// Whether [request] is an `interaction_*` user-input permission request.
///
/// Interaction requests ask the user to choose among agent-presented answers
/// and must never be auto-approved, even under [AcpPermissionPolicy.yolo].
bool isAcpInteractionPermissionRequest(AcpPermissionRequest request) {
  final id = request.toolCall.toolCallId;
  if (!isAcpInteractionToolCallId(id)) return false;
  if (request.options.isEmpty) return false;
  final seen = <String>{};
  for (final option in request.options) {
    if (option.id.isEmpty || !seen.add(option.id)) return false;
  }
  return true;
}

/// Fail-closed evaluator for [AcpPermissionPolicy] decisions.
abstract final class AcpPermissionPolicyEvaluator {
  static final _uriSchemePattern = RegExp('^[A-Za-z][A-Za-z0-9+.-]*:');
  static final _windowsDrivePathPattern = RegExp(r'^[A-Za-z]:[\\/]');

  static const _rawInputPathKeys = <String>['path', 'filePath', 'file_path'];
  static const _v2SinglePathOperations = <String>{
    'add',
    'delete',
    'modify',
    'copy',
  };

  /// Whether [kind] is a read-only tool kind (`read`, `search`, `think`).
  static bool isReadKind(AcpToolKind? kind) =>
      kind == AcpToolKind.read ||
      kind == AcpToolKind.search ||
      kind == AcpToolKind.think;

  /// Whether [kind] is a workspace file-mutation tool kind (`edit`, `delete`,
  /// `move`).
  ///
  /// Everything else (`execute`, `fetch`, `other`, `switch_mode`, `read`,
  /// `search`, `think`, or `null`) never qualifies as a workspace edit.
  static bool isMutationKind(AcpToolKind? kind) =>
      kind == AcpToolKind.edit ||
      kind == AcpToolKind.delete ||
      kind == AcpToolKind.move;

  /// Validates [raw] as a literal checkable path string, or returns `null` if
  /// uncheckable (fail-closed).
  ///
  /// Preserves literal path semantics without trimming: rejects non-strings,
  /// empty/blank strings, leading or trailing whitespace, NUL bytes, POSIX
  /// paths containing backslashes (both absolute and relative), and relative
  /// paths starting with `~` or carrying a URI scheme.
  static String? checkablePath(Object? raw, {bool isPosix = true}) {
    if (raw is! String) return null;
    if (raw.isEmpty || raw.contains('\u0000')) return null;
    if (raw != raw.trim()) return null;
    if (isPosix && raw.contains(r'\')) return null;

    // Absolute POSIX path or Windows drive/UNC path.
    if (raw.startsWith('/')) return raw;
    if (!isPosix &&
        (_windowsDrivePathPattern.hasMatch(raw) || raw.startsWith(r'\\'))) {
      return raw;
    }

    // Relative path checks: reject tilde expansion and URI schemes.
    if (raw.startsWith('~')) return null;
    if (_uriSchemePattern.hasMatch(raw)) return null;
    return raw;
  }

  /// Extracts candidate mutated paths from [toolCall], merged with any prior
  /// [trackedPaths] accumulated across earlier updates for the same tool call.
  ///
  /// Returns `null` when paths are unknown or uncheckable (fail-closed):
  /// - [trackedUnknown] is true
  /// - any location carries an uncheckable path
  /// - any content entry is an unknown content type (only `content`,
  ///   `terminal`, and valid `diff` entries are accepted)
  /// - a v1 diff omits a checkable `path`, or a v2 diff carries an unknown
  ///   `operation`, missing `oldPath`/`path` on `move`, missing `path` on
  ///   `add`/`delete`/`modify`/`copy`, or a patch-only diff without a checkable
  ///   path
  /// - `rawInput` carries a non-nullish `path`/`filePath`/`file_path` that is
  ///   not a checkable string
  /// - total distinct paths exceed [kAcpMaxChangedPaths] (256)
  static List<String>? extractChangedPaths(
    AcpToolCallUpdate toolCall, {
    List<String>? trackedPaths,
    bool trackedUnknown = false,
    AcpToolKind? trackedKind,
    bool isPosix = true,
  }) {
    // Keep trackedKind accepted in signature for symmetry with callers;
    // path extraction itself is kind-agnostic and always fail-closed.
    final _ = trackedKind;
    if (trackedUnknown) return null;

    final result = <String>[];
    final seen = <String>{};

    bool addPath(Object? raw) {
      final checked = checkablePath(raw, isPosix: isPosix);
      if (checked == null) return false;
      if (seen.add(checked)) {
        if (result.length >= kAcpMaxChangedPaths) return false;
        result.add(checked);
      }
      return true;
    }

    if (trackedPaths != null) {
      for (final existing in trackedPaths) {
        if (!addPath(existing)) return null;
      }
    }

    // 1. locations[]
    final locations = toolCall.locations;
    if (locations != null) {
      for (final location in locations) {
        if (!addPath(location.path)) return null;
      }
    }

    // 2. content[]
    final content = toolCall.content;
    if (content != null) {
      for (final item in content) {
        switch (item) {
          case AcpToolContentBlock() || AcpToolTerminal():
            break;
          case AcpToolDiff():
            if (item.changes.isEmpty) {
              // v1 diff (or v2 patch-only diff without structured changes):
              // require a checkable path.
              if (!addPath(item.path)) return null;
            } else {
              // v2 diff with structured changes[].
              if (item.path.isNotEmpty && !addPath(item.path)) return null;
              for (final change in item.changes) {
                if (change.operation == 'move') {
                  if (!addPath(change.oldPath) || !addPath(change.path)) {
                    return null;
                  }
                } else if (_v2SinglePathOperations.contains(change.operation)) {
                  if (!addPath(change.path)) return null;
                } else {
                  return null;
                }
              }
            }
          case AcpToolSessionReference() || AcpUnknownToolContent():
            return null;
        }
      }
    }

    // 3. rawInput path keys
    final rawInput = toolCall.rawInput;
    if (rawInput is Map) {
      for (final key in _rawInputPathKeys) {
        if (!rawInput.containsKey(key)) continue;
        final value = rawInput[key];
        if (value == null) continue;
        if (!addPath(value)) return null;
      }
    }

    return List<String>.unmodifiable(result);
  }

  /// Selects the safest auto-approve option: `allow_once` first, falling back
  /// to `allow_always` only when `allow_once` is absent.
  static AcpPermissionOption? selectAutoApproveOption(
    List<AcpPermissionOption> options,
  ) =>
      options
          .where((option) => option.kind == AcpPermissionOptionKind.allowOnce)
          .firstOrNull ??
      options
          .where((option) => option.kind == AcpPermissionOptionKind.allowAlways)
          .firstOrNull;

  /// Evaluates whether `fs/write_text_file` should auto-approve once its path
  /// has ALREADY been verified inside canonical allowed roots.
  static bool shouldAutoApproveValidatedWrite(AcpPermissionPolicy policy) =>
      policy == AcpPermissionPolicy.autoAcceptEdits ||
      policy == AcpPermissionPolicy.yolo;

  /// Evaluates a `session/request_permission` request under [policy].
  ///
  /// [isPathWithinWorkspace] MUST canonicalize each path (resolving symlinks
  /// and failing closed on traversal or dangling symlinks) and check
  /// containment against every allowed root set for the session.
  static Future<AcpPermissionPolicyDecision> evaluatePermissionRequest({
    required AcpPermissionPolicy policy,
    required AcpPermissionRequest request,
    required AcpWorkspacePathContainmentChecker isPathWithinWorkspace,
    AcpTrackedToolCallState? tracked,
    bool isPosix = true,
  }) async {
    if (policy == AcpPermissionPolicy.ask) {
      return const AcpPermissionPolicyDecision.ask();
    }

    // Never auto-approve `interaction_*` user-input questions under any policy.
    if (isAcpInteractionToolCallId(request.toolCall.toolCallId)) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final option = selectAutoApproveOption(request.options);
    if (option == null) {
      return const AcpPermissionPolicyDecision.ask();
    }

    if (policy == AcpPermissionPolicy.yolo) {
      return AcpPermissionPolicyDecision.allow(option);
    }

    // AcpPermissionPolicy.autoAcceptEdits:
    // Command subjects never qualify as workspace edits.
    if (request.subject is AcpCommandPermissionSubject ||
        request.subject is AcpOtherPermissionSubject) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final resolvedKind = request.toolCall.toolKind ?? tracked?.toolKind;
    if (!isMutationKind(resolvedKind)) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final changedPaths = extractChangedPaths(
      request.toolCall,
      trackedPaths: tracked?.changedPaths,
      trackedUnknown: tracked?.pathsUnknown ?? false,
      trackedKind: tracked?.toolKind,
      isPosix: isPosix,
    );
    if (changedPaths == null || changedPaths.isEmpty) {
      return const AcpPermissionPolicyDecision.ask();
    }

    for (final candidate in changedPaths) {
      try {
        final withinWorkspace = await isPathWithinWorkspace(candidate);
        if (!withinWorkspace) {
          return const AcpPermissionPolicyDecision.ask();
        }
      } on Object {
        return const AcpPermissionPolicyDecision.ask();
      }
    }

    return AcpPermissionPolicyDecision.allow(option);
  }
}

/// Bounded per-session accumulator of tool-call kinds and candidate paths
/// observed on `tool_call` / `tool_call_update` notifications.
///
/// If a session overflows [maxTrackedCalls], evicted calls are marked unknown
/// (fail-closed) when later referenced by a permission request.
final class AcpToolCallPathTracker {
  /// Creates a bounded tool-call path tracker.
  AcpToolCallPathTracker({this.maxTrackedCalls = kAcpMaxTrackedToolCalls});

  /// Maximum tool calls retained per session before oldest entries evict.
  final int maxTrackedCalls;

  final _sessions = <String, Map<String, AcpTrackedToolCallState>>{};
  final _evictedSessions = <String>{};

  /// Records a `tool_call` or `tool_call_update` for [sessionId].
  void observe(
    String sessionId,
    AcpToolCallUpdate update, {
    bool isPosix = true,
  }) {
    if (sessionId.isEmpty || update.toolCallId.isEmpty) return;
    final calls = _sessions.putIfAbsent(
      sessionId,
      () => <String, AcpTrackedToolCallState>{},
    );
    final previous = calls.remove(update.toolCallId);
    // Once this session has evicted calls, any untracked call ID could be a
    // reappearing evicted call whose prior paths/unknown state were dropped.
    // Keep it conservatively fail-closed instead of letting a clean update
    // restore trust.
    final untrackedAfterOverflow =
        previous == null && _evictedSessions.contains(sessionId);
    final mergedPaths = AcpPermissionPolicyEvaluator.extractChangedPaths(
      update,
      trackedPaths: previous?.changedPaths,
      trackedUnknown:
          (previous?.pathsUnknown ?? false) || untrackedAfterOverflow,
      trackedKind: previous?.toolKind,
      isPosix: isPosix,
    );
    calls[update.toolCallId] = AcpTrackedToolCallState(
      toolKind: update.toolKind ?? previous?.toolKind,
      changedPaths: mergedPaths ?? const <String>[],
      pathsUnknown: mergedPaths == null,
    );
    while (calls.length > maxTrackedCalls) {
      calls.remove(calls.keys.first);
      _evictedSessions.add(sessionId);
    }
  }

  /// Looks up tracked state for [toolCallId] in [sessionId].
  ///
  /// If this session previously evicted tool calls and [toolCallId] is absent,
  /// returns a fail-closed unknown state so dropped updates never weaken
  /// containment checks.
  AcpTrackedToolCallState? lookup(String sessionId, String toolCallId) {
    if (sessionId.isEmpty || toolCallId.isEmpty) return null;
    final found = _sessions[sessionId]?[toolCallId];
    if (found != null) return found;
    if (_evictedSessions.contains(sessionId)) {
      return AcpTrackedToolCallState(pathsUnknown: true);
    }
    return null;
  }

  /// Clears tracked state for [sessionId].
  void clearSession(String sessionId) {
    _sessions.remove(sessionId);
    _evictedSessions.remove(sessionId);
  }

  /// Clears all tracked state.
  void clear() {
    _sessions.clear();
    _evictedSessions.clear();
  }
}
