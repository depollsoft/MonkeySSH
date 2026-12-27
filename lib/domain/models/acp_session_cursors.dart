import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_updates.dart';

/// One session cursor the agent announced (unstable `cursor_update`).
///
/// A cursor names a position in the root session's timeline. Its [anchor] is
/// fixed after the first update that carries one; [canFork] and [canRewind]
/// follow the latest `capabilities` patch.
@immutable
final class AcpSessionCursor {
  /// Creates a cursor.
  const AcpSessionCursor({
    required this.cursorId,
    this.anchor,
    this.canFork = false,
    this.canRewind = false,
    this.hasCapabilities = true,
  });

  /// Agent-owned opaque id. Never parsed or built by this client.
  final String cursorId;

  /// Where the cursor sits, or `null` when no update has placed it yet.
  final AcpCursorAnchor? anchor;

  /// Whether `session/fork` currently accepts this cursor.
  final bool canFork;

  /// Whether `session/rewind` currently accepts this cursor.
  final bool canRewind;

  /// Whether any update said what [canFork] and [canRewind] are. Without one an
  /// earlier copy of the cursor can know.
  final bool hasCapabilities;

  /// This cursor as [later] has it, a copy of it with what came since. The
  /// anchor never moves.
  AcpSessionCursor continuedBy(AcpSessionCursor later) {
    final granting = later.hasCapabilities ? later : this;
    return AcpSessionCursor(
      cursorId: cursorId,
      anchor: anchor ?? later.anchor,
      canFork: granting.canFork,
      canRewind: granting.canRewind,
      hasCapabilities: granting.hasCapabilities,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionCursor &&
          cursorId == other.cursorId &&
          canFork == other.canFork &&
          canRewind == other.canRewind &&
          hasCapabilities == other.hasCapabilities &&
          anchor?.type == other.anchor?.type &&
          anchor?.entityId == other.anchor?.entityId &&
          anchor?.position == other.anchor?.position;

  @override
  int get hashCode => Object.hash(
    cursorId,
    canFork,
    canRewind,
    hasCapabilities,
    anchor?.type,
    anchor?.entityId,
    anchor?.position,
  );
}

/// Immutable snapshot of a root session's cursors, in first-seen order.
@immutable
final class AcpSessionCursors {
  const AcpSessionCursors._(this._byId);

  /// A session with no cursors.
  const AcpSessionCursors.empty() : _byId = const {};

  final Map<String, AcpSessionCursor> _byId;

  /// The cursor with [cursorId], if this session announced it.
  AcpSessionCursor? operator [](String cursorId) => _byId[cursorId];

  /// Every tracked cursor, oldest announcement first.
  Iterable<AcpSessionCursor> get values => _byId.values;

  /// Number of tracked cursors.
  int get length => _byId.length;

  /// Whether no cursor is tracked.
  bool get isEmpty => _byId.isEmpty;

  /// Whether [cursorId] was announced and currently grants `session/fork`.
  bool canFork(String cursorId) => _byId[cursorId]?.canFork ?? false;

  /// Whether [cursorId] was announced and currently grants `session/rewind`.
  bool canRewind(String cursorId) => _byId[cursorId]?.canRewind ?? false;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionCursors &&
          const MapEquality<String, AcpSessionCursor>().equals(
            _byId,
            other._byId,
          );

  @override
  int get hashCode => const MapEquality<String, AcpSessionCursor>().hash(_byId);
}

/// Joins the cursors of [parts], which come in the order of the conversation.
///
/// Where several have the same one, the last that knows says what it grants. Its
/// anchor is the first that is known, as it never moves.
AcpSessionCursors joinAcpSessionCursors(Iterable<AcpSessionCursors> parts) {
  final known = parts.where((part) => !part.isEmpty).toList();
  if (known.isEmpty) return const AcpSessionCursors.empty();
  if (known.length == 1) return known.single;
  final joined = <String, AcpSessionCursor>{};
  for (final cursor in known.expand((part) => part.values)) {
    joined[cursor.cursorId] =
        joined[cursor.cursorId]?.continuedBy(cursor) ?? cursor;
  }
  return AcpSessionCursors._(Map.unmodifiable(joined));
}

/// Applies `cursor_update` upserts for one root session, bounded in size.
///
/// The first update for a cursor id creates it with no capabilities, then
/// applies the update. The anchor is kept from the first update that carries
/// one and never moves. `capabilities` is a patch: omitted keeps the stored
/// value, `null` clears it, and an object replaces it. Past [maxCursors], the
/// cursor announced first is dropped, like the timeline drops its oldest
/// entries.
final class AcpSessionCursorTracker {
  /// Creates an empty tracker.
  AcpSessionCursorTracker({this.maxCursors = defaultMaxCursors})
    : assert(maxCursors > 0);

  /// Default bound: one cursor per retained timeline entry.
  static const defaultMaxCursors = 2048;

  /// Most cursors held at once.
  final int maxCursors;

  // Insertion-ordered, so the cursor announced first is evicted first.
  final _cursors = <String, AcpSessionCursor>{};
  AcpSessionCursors? _snapshot;

  /// Applies [update] and reports whether the tracked cursors changed.
  bool apply(AcpCursorUpdate update) {
    final id = update.cursorId;
    if (id.isEmpty) return false;
    final previous = _cursors[id];
    final next = AcpSessionCursor(
      cursorId: id,
      anchor: previous?.anchor ?? update.anchor,
      canFork: update.hasCapabilities
          ? update.canFork
          : previous?.canFork ?? false,
      canRewind: update.hasCapabilities
          ? update.canRewind
          : previous?.canRewind ?? false,
      hasCapabilities:
          update.hasCapabilities || (previous?.hasCapabilities ?? false),
    );
    if (previous == next) return false;
    if (previous == null && _cursors.length >= maxCursors) {
      _cursors.remove(_cursors.keys.first);
    }
    _cursors[id] = next;
    _snapshot = null;
    return true;
  }

  /// Forgets every cursor that [test] accepts.
  void removeWhere(bool Function(AcpSessionCursor cursor) test) {
    final before = _cursors.length;
    _cursors.removeWhere((_, cursor) => test(cursor));
    if (_cursors.length != before) _snapshot = null;
  }

  /// Has [cursors] in place of those it had, or the last [maxCursors] of them.
  void replaceWith(AcpSessionCursors cursors) {
    _cursors
      ..clear()
      ..addEntries(
        cursors._byId.entries.skip(math.max(0, cursors.length - maxCursors)),
      );
    _snapshot = null;
  }

  /// The current cursors, rebuilt only after a change.
  AcpSessionCursors snapshot() => _snapshot ??= _cursors.isEmpty
      ? const AcpSessionCursors.empty()
      : AcpSessionCursors._(Map.unmodifiable(_cursors));
}
