import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_json.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart' as domain;
import '../../domain/services/acp_history_pages.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../models/acp_timeline.dart';
import '../models/acp_timeline_mapper.dart';

/// A place in the conversation that the user asked for, once it is loaded.
typedef AcpHistoryTarget = ({String entryId, int serial});

/// What a chat shows of its conversation, and what else there is.
@immutable
final class AcpChatHistoryView {
  /// Creates a view.
  const AcpChatHistoryView({
    required this.session,
    required this.entries,
    this.earlierPrompts = const [],
    this.laterPrompts = const [],
    this.hasEarlier = false,
    this.hasLater = false,
    this.needsAgent = false,
    this.canLoad = false,
    this.opened,
  });

  /// The session with the timeline that [entries] shows.
  final AcpSessionState session;

  /// The rows, oldest first.
  final List<AcpTimelineEntry> entries;

  /// The prompts before [entries], oldest first.
  final List<AcpHistoryPrompt> earlierPrompts;

  /// The prompts after [entries], oldest first.
  final List<AcpHistoryPrompt> laterPrompts;

  /// Whether the host has more before [entries].
  final bool hasEarlier;

  /// Whether more follows [entries], which then end before the newest message.
  final bool hasLater;

  /// Whether only the agent can have more before [entries].
  final bool needsAgent;

  /// Whether the host can be asked for more now.
  final bool canLoad;

  /// The prompt last opened with [AcpChatHistory.open], where it now is.
  final AcpHistoryTarget? opened;
}

/// Shows the whole of a conversation in one chat, whatever of it is here.
///
/// The live timeline holds the newest part, up to a limit. The host has all of
/// it and sends any part in pages. This keeps a run of pages around what the
/// reader looks at, followed by the live timeline when the run reaches it, and
/// asks for the next page before the reader gets there. A run that grows too
/// long loses its far end, which is loaded again on the way back.
///
/// A page and the live timeline meet at an entry both have. Positions are the
/// host's, and hold for one epoch: when it replaces or rewinds the
/// conversation, the pages go and the live timeline shows alone.
class AcpChatHistory extends ChangeNotifier {
  /// Creates a history that asks the host with [request] while [available]
  /// says that it answers.
  AcpChatHistory({
    required Future<String> Function(AcpJsonMap request) request,
    required bool Function() available,
    this.maxEntries = 3000,
    this.maxPagesBytes = 24 * 1024 * 1024,
    this.retryDelay = const Duration(seconds: 2),
  }) : _request = request,
       _available = available;

  final Future<String> Function(AcpJsonMap request) _request;
  final bool Function() _available;

  /// Most timeline entries kept in one run, unless they are all near the
  /// reader.
  final int maxEntries;

  /// About how much memory the pages may take, with what the live timeline
  /// dropped after them.
  final int maxPagesBytes;

  /// How long after a failed request the next one may go out. Each failure in
  /// a row doubles it, up to 32 times.
  final Duration retryDelay;

  /// Rows that stay around those on screen when the far end of a run goes.
  static const _rowsKept = 40;

  AcpSessionState? _session;
  AcpChatHistoryView? _view;

  AcpHistoryIndex? _index;
  Future<AcpHistoryIndex?>? _indexing;

  /// Whether [_index] lacks a prompt that the chat has to list. It serves
  /// until the next one is here.
  var _indexIsOld = false;

  /// Order of the live entry that [_index] found, if any.
  int? _anchorOrder;

  /// How many prompts were not in the live timeline when [_index] came, and
  /// the orders of those that were or have come since.
  var _promptsBeforeLive = 0;
  final _livePrompts = <int>[];
  var _promptsSeenThrough = -1;

  final _pages = <AcpHistoryPage>[];

  /// The entries of [_pages], and where in them each one is that the live
  /// timeline may have as well.
  var _paged = const <domain.AcpTimelineEntry>[];
  var _pagedPlaces = const <Object, int>{};

  /// Whether what follows the pages is the live timeline.
  var _joined = true;

  /// Order of the first live entry after the pages. While it is set, what the
  /// live timeline drops from there on moves to [_dropped].
  int? _liveFrom;
  final _dropped = <domain.AcpTimelineEntry>[];

  var _loadingEarlier = false;
  var _loadingLater = false;
  var _atStart = false;

  /// Whether a request failed a moment ago.
  var _resting = false;
  Timer? _rest;
  var _failures = 0;

  /// The last live entry when the host found none of them in the conversation.
  /// It is asked again once there are others.
  int? _unplacedThrough;

  /// The last live entry when the host had nothing after the pages, although
  /// they could not be joined to the live timeline.
  int? _endedAt;

  /// The prompt last opened. It has a [liveOrder] when it is in the live
  /// timeline, and starts a page otherwise.
  ({int start, int? liveOrder, int serial})? _opened;
  var _openings = 0;

  /// The first and last row on screen.
  (String, String)? _visible;

  /// Grows whenever the pages lose their meaning, so that answers to earlier
  /// requests are ignored.
  var _generation = 0;
  var _disposed = false;

  /// Whether the newest messages are not part of what the chat shows.
  bool get isDetached => !_joined;

  /// Whether any chat listens.
  bool get isShown => hasListeners;

  /// What a chat of [session] shows now.
  AcpChatHistoryView view(AcpSessionState session) {
    if (!identical(session, _session)) _follow(session);
    // Pages can outlast the need for them, and only the index tells whether
    // they are still of this conversation.
    if ((_index == null || _indexIsOld) && (_hasMore || _pages.isNotEmpty)) {
      unawaited(_loadIndex());
    }
    return _view ??= _compose(session);
  }

  /// Whether the live timeline lacks a part of the conversation.
  bool get _hasMore {
    final session = _session;
    return session != null &&
        (session.earlierMessages != AcpEarlierMessages.none ||
            session.timeline.overflowed);
  }

  /// Takes in where the reader is: the first and last row on screen, and
  /// whether the ends of what is loaded are near.
  void show({
    required String firstRow,
    required String lastRow,
    required bool nearStart,
    required bool nearEnd,
  }) {
    _visible = (firstRow, lastRow);
    if (nearStart) unawaited(_loadEarlier());
    if (nearEnd) unawaited(_loadLater());
  }

  /// Loads [prompt] and shows it, with what follows it.
  Future<void> open(AcpHistoryPrompt prompt) async {
    final opening = ++_openings;
    if (_disposed || !_available()) return;
    final generation = _generation;
    bool superseded() => opening != _openings || generation != _generation;
    final after = _pages.isNotEmpty && prompt.start >= _pages.last.to;
    int? until;
    if (after) {
      final index = await _anchoredIndex();
      if (superseded()) return;
      until = index?.anchorStart;
      if (until != null && prompt.start >= until) {
        _openLive(prompt, index!, opening);
        return;
      }
    } else {
      until = await _runStart();
      if (superseded() || (until != null && prompt.start >= until)) return;
    }
    final page = await _loadPage({'from': prompt.start, 'until': ?until});
    if (page == null || superseded()) return;
    if (page.isEmpty || page.from != prompt.start) {
      // The host drops the start of a very long conversation in the end. The
      // page then starts with the first message that is left.
      _indexIsOld = true;
    }
    if (page.isEmpty) return _changed();
    if (after) {
      if (_pages.lastOrNull?.to != page.from) {
        _pages.clear();
        _atStart = page.first;
      }
      _pages.add(page);
      _leaveLive();
      if (page.to == until) _joinLive();
    } else {
      if (until == null || page.to != until || !_startsAt(until)) {
        _pages.clear();
        _leaveLive();
      }
      _pages.insert(0, page);
      _atStart = page.first;
    }
    _opened = (start: page.from, liveOrder: null, serial: opening);
    // The reader leaves the rows on screen for these.
    _visible = null;
    _pagesChanged(earlier: !after);
  }

  /// Gives up the prompt that [open] is loading, if any. The reader went
  /// somewhere else meanwhile.
  void cancelOpen() => _openings++;

  /// Shows [prompt], which the live timeline has.
  void _openLive(AcpHistoryPrompt prompt, AcpHistoryIndex index, int opening) {
    final place = index.prompts.indexOf(prompt);
    final live = place < 0 ? null : _livePromptsBefore(place);
    _showLiveAlone();
    _opened = (
      start: prompt.start,
      liveOrder: live == null ? null : _livePrompts.elementAtOrNull(live),
      serial: opening,
    );
    _visible = null;
    _changed();
  }

  /// How many of [_livePrompts] come before the prompt at [place] in [_index],
  /// counted from the entry that both have. `null` when there is none.
  int? _livePromptsBefore(int place) {
    final index = _index;
    final order = _anchorOrder;
    final start = index?.anchorStart;
    if (index == null || order == null || start == null) return null;
    final before = _livePrompts.takeWhile((prompt) => prompt < order).length;
    final since = index.prompts
        .take(place)
        .where((prompt) => prompt.start >= start)
        .length;
    return before + since;
  }

  /// Where what the chat shows starts. From now on what the live timeline
  /// drops is kept, so that a page that ends there meets it.
  Future<int?> _runStart() async {
    if (_pages.isNotEmpty) return _pages.first.from;
    final index = await _anchoredIndex();
    if (_pages.isNotEmpty) return _pages.first.from;
    if (index != null) _liveFrom ??= _anchorOrder;
    return index?.anchorStart;
  }

  /// Whether what the chat shows, or its live part, starts at [position].
  bool _startsAt(int position) => _pages.isNotEmpty
      ? _pages.first.from == position
      : _joined && _liveFrom != null && _index?.anchorStart == position;

  /// Goes back to the newest messages.
  void showLatest() {
    _openings++;
    if (_joined) return;
    _opened = null;
    _showLiveAlone();
    _changed();
  }

  void _showLiveAlone() {
    _pages.clear();
    _paged = const [];
    _pagedPlaces = const {};
    _dropped.clear();
    _liveFrom = null;
    _joined = true;
    _atStart = false;
    _endedAt = null;
  }

  void _leaveLive() {
    _joined = false;
    // The live timeline lists its own prompts only while it is shown.
    if (_livePrompts.length > _promptsWithIndex) _indexIsOld = true;
    _liveFrom = null;
    _dropped.clear();
  }

  /// Forgets what the host said. The live timeline shows alone.
  void _restart() {
    _generation++;
    _index = null;
    _indexIsOld = false;
    _indexing = null;
    _anchorOrder = null;
    _unplacedThrough = null;
    _livePrompts.clear();
    _promptsBeforeLive = 0;
    _promptsSeenThrough = -1;
    _opened = null;
    _loadingEarlier = _loadingLater = false;
    _showLiveAlone();
  }

  void _follow(AcpSessionState session) {
    final previous = _session?.timeline;
    if (session.status == AcpConnectionStatus.ready &&
        _session?.status != AcpConnectionStatus.ready) {
      // What failed without a connection can work now.
      _rest?.cancel();
      _resting = false;
      _failures = 0;
    }
    _session = session;
    _view = null;
    final live = session.timeline;
    if (previous == null || identical(previous, live)) return;
    if (!identical(previous.source, live.source)) {
      // A copy built anew numbers its entries afresh. Pages that do not touch
      // it stay, if the host has not replaced the conversation too.
      if (_joined) {
        _restart();
      } else {
        _indexIsOld = true;
        _indexing = null;
        _anchorOrder = null;
      }
      return;
    }
    if (previous.rewinds != live.rewinds) return _restart();
    if (_liveFrom != null) {
      _keepDropped(previous.entries, live.entries);
    } else if (_pages.isEmpty &&
        previous.entries.firstOrNull?.order !=
            live.entries.firstOrNull?.order) {
      _atStart = false;
    }
    _countPrompts(live);
    // A prompt sent since the index came is after the pages, or the live
    // timeline has dropped it.
    if (_index case final index?
        when (!_joined && _livePrompts.length > _promptsWithIndex) ||
            _earlierPromptCount > index.prompts.length) {
      _indexIsOld = true;
    }
  }

  var _promptsWithIndex = 0;

  /// Keeps what the live timeline dropped since [previous] from between the
  /// pages and what is left of it.
  void _keepDropped(
    List<domain.AcpTimelineEntry> previous,
    List<domain.AcpTimelineEntry> live,
  ) {
    final from = _liveFrom!;
    final first = live.firstOrNull;
    if (first == null) return _restart();
    if (previous.firstOrNull?.order == first.order) {
      // Nothing was dropped, but a rewind can have removed the place where the
      // pages end.
      if (!live.any((entry) => entry.order == from)) _restart();
      return;
    }
    final gone = previous.indexWhere((entry) => entry.order == first.order);
    if (gone < 0) return _restart();
    final start = previous.indexWhere((entry) => entry.order == from);
    if (start >= 0 && start < gone) {
      _dropped.addAll(previous.getRange(start, gone));
      _liveFrom = first.order;
    } else if (start < 0) {
      _restart();
      return;
    }
    _keepBounds(fromEnd: false);
    // A reader at the start of it all keeps their place, and the newest go.
    // They would grow for as long as the reader stays, however near.
    _keepBounds(fromEnd: true, rowsKept: 0);
  }

  /// Notes the prompts that came since the index did.
  void _countPrompts(domain.AcpTimeline live) {
    if (_index == null) return;
    final added = <int>[];
    for (final entry in live.entries.reversed) {
      if (entry.order <= _promptsSeenThrough) break;
      if (acpHistoryPromptText(entry) != null) added.add(entry.order);
    }
    _livePrompts.addAll(added.reversed);
    if (live.entries.lastOrNull case final last?
        when last.order > _promptsSeenThrough) {
      _promptsSeenThrough = last.order;
    }
  }

  /// The order of the newest live entry, or -1 when there is none.
  int get _lastLiveOrder => _session?.timeline.entries.lastOrNull?.order ?? -1;

  /// How many prompts come before the live timeline.
  int get _earlierPromptCount {
    final first = _session?.timeline.entries.firstOrNull?.order;
    if (first == null) return _promptsBeforeLive;
    return _promptsBeforeLive +
        _livePrompts.takeWhile((order) => order < first).length;
  }

  Future<AcpHistoryIndex?> _loadIndex() =>
      _indexing ??= _requestIndex().whenComplete(() => _indexing = null);

  Future<AcpHistoryIndex?> _requestIndex() async {
    final session = _session;
    if (_resting || session == null || !_available()) return null;
    final generation = _generation;
    final anchors = acpHistoryAnchors(session.timeline);
    final source = session.timeline.source;
    final askedThrough = _lastLiveOrder;
    final AcpHistoryIndex index;
    try {
      index = await readAcpHistoryIndex(
        await _request({
          'op': 'index',
          'anchors': [for (final anchor in anchors) anchor.wire],
        }),
      );
    } on Object catch (error) {
      if (generation == _generation) _restAfter('index', error);
      return null;
    }
    _failures = 0;
    final live = _session?.timeline;
    if (_disposed ||
        generation != _generation ||
        live == null ||
        !identical(live.source, source)) {
      return null;
    }
    // The host has replaced the conversation the pages are of.
    if (_pages.isNotEmpty && _pages.first.epoch != index.epoch) _restart();
    _index = index;
    final anchor = index.anchor;
    _anchorOrder = anchor == null || anchor >= anchors.length
        ? null
        : anchors[anchor].order;
    _livePrompts.clear();
    _promptsSeenThrough = -1;
    _countPrompts(live);
    // A prompt that came while the host answered can be missing from it.
    final asked = _livePrompts.where((order) => order <= askedThrough).length;
    _promptsWithIndex = (_livePromptsBefore(index.prompts.length) ?? asked)
        .clamp(asked, _livePrompts.length);
    _indexIsOld = !_joined && _livePrompts.length > _promptsWithIndex;
    final start = index.anchorStart;
    if (_anchorOrder case final order? when start != null) {
      final before = index.prompts.where((prompt) => prompt.start < start);
      final shown = _livePrompts.where((prompt) => prompt < order);
      _promptsBeforeLive = (before.length - shown.length).clamp(
        0,
        index.prompts.length,
      );
    } else {
      _promptsBeforeLive = (index.prompts.length - _promptsWithIndex).clamp(
        0,
        index.prompts.length,
      );
    }
    _changed();
    return index;
  }

  /// The index with a place for an entry that the live timeline still has.
  Future<AcpHistoryIndex?> _anchoredIndex() async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final live = _session?.timeline.entries ?? const [];
      final index = _index;
      if (index?.anchorStart != null &&
          live.any((entry) => entry.order == _anchorOrder)) {
        return index;
      }
      final last = live.lastOrNull?.order;
      if (last == null || last == _unplacedThrough) return null;
      final answer = await _loadIndex();
      if (answer == null) return null;
      _unplacedThrough = answer.anchorStart == null ? last : null;
      if (_unplacedThrough != null) _changed();
    }
    return null;
  }

  Future<AcpHistoryPage?> _loadPage(AcpJsonMap range) async {
    final session = _session;
    final epoch = _index?.epoch ?? _pages.firstOrNull?.epoch;
    if (_resting || session == null || epoch == null || !_available()) {
      return null;
    }
    final generation = _generation;
    final AcpHistoryPage page;
    try {
      page = await readAcpHistoryPage(
        await _request({...range, 'op': 'page', 'epoch': epoch}),
        sessionId: session.key.acpSessionId,
      );
    } on Object catch (error) {
      if (generation == _generation) _restAfter('page', error);
      return null;
    }
    _failures = 0;
    if (_disposed || generation != _generation) return null;
    if (page.stale) {
      _restart();
      _changed();
      return null;
    }
    DiagnosticsLogService.instance.debug(
      'acp.history',
      'page_loaded',
      fields: {
        'entries': page.timeline.length,
        'bytes': page.size,
        'pages': _pages.length + 1,
      },
    );
    return page;
  }

  Future<void> _loadEarlier() async {
    if (_loadingEarlier || _atStart || !(_hasMore || _pages.isNotEmpty)) return;
    _loadingEarlier = true;
    final generation = _generation;
    try {
      final before = await _runStart();
      if (before == null || generation != _generation) return;
      final page = await _loadPage({'before': before});
      if (page == null || generation != _generation || !_startsAt(before)) {
        return;
      }
      _atStart = page.first;
      if (!page.isEmpty) _pages.insert(0, page);
      _pagesChanged();
    } finally {
      if (generation == _generation) {
        _loadingEarlier = false;
        if (_pages.isEmpty) _stopKeepingDropped();
      }
    }
  }

  void _stopKeepingDropped() {
    _liveFrom = null;
    _dropped.clear();
  }

  Future<void> _loadLater() async {
    if (_loadingLater || _joined || _pages.isEmpty) return;
    if (_endedAt == _lastLiveOrder) return;
    _loadingLater = true;
    final generation = _generation;
    try {
      final from = _pages.last.to;
      final index = await _anchoredIndex();
      if (generation != _generation ||
          _joined ||
          _pages.lastOrNull?.to != from) {
        return;
      }
      final liveStart = index?.anchorStart;
      if (liveStart == from) {
        _joinLive();
        _pagesChanged(earlier: false);
        return;
      }
      // A live timeline built anew can start before the pages end. They have
      // to end there, or messages would show twice.
      final overlapping = liveStart != null && liveStart < from
          ? _pages.firstWhere((page) => page.to > liveStart)
          : null;
      final start = overlapping?.from ?? from;
      final AcpHistoryPage? page;
      if (liveStart != null && start >= liveStart) {
        page = null;
      } else {
        page = await _loadPage({'from': start, 'until': ?liveStart});
        if (page == null ||
            generation != _generation ||
            _joined ||
            _pages.lastOrNull?.to != from) {
          return;
        }
        if (page.isEmpty) {
          _endedAt = _lastLiveOrder;
          return;
        }
      }
      if (overlapping != null) {
        final overlap = _pages.indexOf(overlapping);
        if (overlap < 0) return;
        _pages.removeRange(overlap, _pages.length);
      }
      if (page != null) _pages.add(page);
      if (_pages.isEmpty) {
        _showLiveAlone();
      } else if (_pages.last.to == liveStart) {
        _joinLive();
      }
      _pagesChanged(earlier: false);
    } finally {
      if (generation == _generation) _loadingLater = false;
    }
  }

  /// Has the live timeline follow the pages, which end where the entry starts
  /// that the index found in it.
  void _joinLive() {
    final live = _session?.timeline.entries;
    if (live == null || !live.any((entry) => entry.order == _anchorOrder)) {
      return;
    }
    _joined = true;
    _liveFrom = _anchorOrder;
  }

  /// Takes in a page at the start of the run if [earlier], or at its end.
  void _pagesChanged({bool earlier = true}) {
    _listPaged();
    _keepBounds(fromEnd: earlier);
    _changed();
  }

  void _listPaged() {
    _paged = [for (final page in _pages) ...page.timeline.entries];
    _pagedPlaces = {
      for (final (place, entry) in _paged.indexed) ?_identityOf(entry): place,
    };
  }

  /// Drops the far end of a run that has grown too long, as long as the rows
  /// on screen and [rowsKept] beyond them stay.
  void _keepBounds({required bool fromEnd, int rowsKept = _rowsKept}) {
    bool tooLong() {
      final live = _joined ? _session!.timeline.entries.length : 0;
      if (_paged.length + _dropped.length + live > maxEntries) return true;
      final bytes = _pages.fold(0, (size, page) => size + page.size);
      return bytes > maxPagesBytes ||
          _dropped.fold(
                bytes,
                (size, entry) =>
                    size + domain.approximateTimelineEntryBytes(entry),
              ) >
              maxPagesBytes;
    }

    while (_pages.isNotEmpty && tooLong()) {
      final pages = List.of(_pages);
      final dropped = List.of(_dropped);
      final (joined, liveFrom, atStart) = (_joined, _liveFrom, _atStart);
      if (!fromEnd) {
        _pages.removeAt(0);
        _atStart = false;
        if (_pages.isEmpty) {
          // Without the pages the live timeline has to be enough.
          if (!_joined) {
            _pages.addAll(pages);
            _atStart = atStart;
            return;
          }
          _stopKeepingDropped();
        }
      } else if (_joined) {
        _leaveLive();
      } else if (_pages.length > 1) {
        _pages.removeLast();
      } else {
        return;
      }
      _listPaged();
      if (_keepsVisible(fromEnd: fromEnd, rowsKept: rowsKept)) continue;
      _pages
        ..clear()
        ..addAll(pages);
      _dropped
        ..clear()
        ..addAll(dropped);
      _joined = joined;
      _liveFrom = liveFrom;
      _atStart = atStart;
      _listPaged();
      return;
    }
  }

  bool _keepsVisible({required bool fromEnd, required int rowsKept}) {
    final visible = _visible;
    if (visible == null) return true;
    final rows = _compose(_session!).entries;
    if (fromEnd) {
      final last = rows.indexWhere((row) => row.id == visible.$2);
      return last >= 0 && rows.length - last > rowsKept;
    }
    return rows.indexWhere((row) => row.id == visible.$1) >= rowsKept;
  }

  /// What says that an entry of a page and one of the live timeline are the
  /// same message, tool call or subagent. A message the agent gave no id has
  /// none in the main conversation, where the pages end before the live part
  /// starts. A subagent's come with the place where it was started, whenever
  /// they were said, so its text has to do.
  static Object? _identityOf(domain.AcpTimelineEntry entry) => switch (entry) {
    domain.AcpToolCallEntry(:final toolCallId) => ('tool', toolCallId),
    domain.AcpActivityRecord(kind: 'child', :final id) => ('child', id),
    domain.AcpActivityRecord(:final kind, :final scope, :final id) => (
      kind,
      scope,
      id,
    ),
    domain.AcpMessageEntry(
      :final messageId?,
      :final role,
      :final parentToolCallId,
    )
        when !entry.isLocalPrompt && messageId.isNotEmpty =>
      (role, parentToolCallId, messageId),
    domain.AcpMessageEntry(:final parentToolCallId?, :final role) => (
      role,
      parentToolCallId,
      domain.acpContentSize(entry.content),
      _textOf(entry),
    ),
    _ => null,
  };

  static String _textOf(domain.AcpMessageEntry entry) => entry.content
      .whereType<AcpTextContent>()
      .map((block) => block.text)
      .join();

  AcpChatHistoryView _compose(AcpSessionState session) {
    final live = session.timeline;
    final index = _index;
    final canLoad = _available();
    final prompts = index?.prompts ?? const <AcpHistoryPrompt>[];
    final startsMidway = _atStart && !(index?.complete ?? true);
    if (_pages.isEmpty) {
      final placed =
          _unplacedThrough == null ||
          _unplacedThrough != live.entries.lastOrNull?.order;
      final rows = _mapper.map(session);
      return AcpChatHistoryView(
        session: session,
        entries: rows,
        earlierPrompts: canLoad
            ? prompts.sublist(0, _earlierPromptCount.clamp(0, prompts.length))
            : const [],
        hasEarlier: canLoad && placed && _hasMore && !_atStart,
        needsAgent: !canLoad || !placed || startsMidway,
        canLoad: canLoad,
        opened: _openedTarget(rows),
      );
    }
    var entries = _paged;
    if (_joined) {
      final start = math.max(
        0,
        live.entries.indexWhere((entry) => entry.order == _liveFrom),
      );
      entries = _goneOn(
        _paged,
        _pagedPlaces,
        _dropped.followedBy(live.entries.skip(start)),
      );
    }
    final shown = session.copyWith(
      timeline: _timelineOf(
        _pages,
        _atStart ? entries : _withOwnersHere(entries),
        live: live,
        queuedPrompts: _joined ? live.queuedPrompts : const [],
      ),
    );
    final rows = _joined
        ? mapAcpSessionTimeline(shown)
        : mapAcpSessionHistory(shown);
    final from = _pages.first.from;
    final to = _pages.last.to;
    return AcpChatHistoryView(
      session: shown,
      entries: rows,
      earlierPrompts: [
        for (final prompt in prompts)
          if (prompt.start < from) prompt,
      ],
      laterPrompts: [
        if (!_joined)
          for (final prompt in prompts)
            if (prompt.start >= to) prompt,
      ],
      hasEarlier: !_atStart,
      hasLater: !_joined,
      needsAgent: startsMidway,
      canLoad: canLoad,
      opened: _openedTarget(rows),
    );
  }

  /// The entries of pages, [paged], with what came [since].
  static List<domain.AcpTimelineEntry> _goneOn(
    List<domain.AcpTimelineEntry> paged,
    Map<Object, int> places,
    Iterable<domain.AcpTimelineEntry> since,
  ) {
    bool isOwnMessage(domain.AcpTimelineEntry entry) =>
        entry is domain.AcpMessageEntry && _ownerOf(entry) == null;
    bool isPrompt(domain.AcpTimelineEntry entry) =>
        entry is domain.AcpMessageEntry &&
        entry.role == domain.AcpMessageRole.user &&
        isOwnMessage(entry);
    final entries = List.of(paged);
    final placesSince = <Object, int>{};
    var lastPrompt = paged.lastIndexWhere(isPrompt);
    for (final entry in since) {
      final identity = _identityOf(entry);
      final place = placesSince[identity] ?? places[identity];
      // The agent can use the ID of a message of its own again, for another
      // one after the next prompt.
      if (place != null && (place >= lastPrompt || !isOwnMessage(entry))) {
        // What came since the page did belongs where the entry began.
        entries[place] = _continued(entries[place], entry);
        continue;
      }
      if (identity != null) placesSince[identity] = entries.length;
      if (isPrompt(entry)) lastPrompt = entries.length;
      entries.add(entry);
    }
    return entries;
  }

  /// [entry] as it went on in [later]. The live timeline can have dropped the
  /// first part, and then begins the entry anew with what comes next.
  static domain.AcpTimelineEntry _continued(
    domain.AcpTimelineEntry entry,
    domain.AcpTimelineEntry later,
  ) {
    if (_continuedBefore[later] case (final before, final joined)
        when identical(before, entry)) {
      return joined;
    }
    final joined = switch ((entry, later)) {
      (final domain.AcpMessageEntry a, final domain.AcpMessageEntry b) =>
        a.continuedBy(b),
      (final domain.AcpToolCallEntry a, final domain.AcpToolCallEntry b) =>
        a.continuedBy(b),
      (final domain.AcpActivityRecord a, final domain.AcpActivityRecord b) =>
        a.continuedBy(b),
      _ => later,
    };
    _continuedBefore[later] = (entry, joined);
    return joined;
  }

  /// What [_continued] made of an entry and the one before it. The chat goes
  /// through all of them again whenever one changes.
  static final _continuedBefore =
      Expando<(domain.AcpTimelineEntry, domain.AcpTimelineEntry)>();

  /// A timeline of [entries], which are from [pages] and from [live].
  static domain.AcpTimeline _timelineOf(
    List<AcpHistoryPage> pages,
    List<domain.AcpTimelineEntry> entries, {
    required domain.AcpTimeline live,
    Iterable<domain.AcpMessageEntry> queuedPrompts = const [],
  }) {
    final terminals = {for (final page in pages) ...page.timeline.terminals};
    for (final MapEntry(:key, :value) in live.terminals.entries) {
      terminals[key] = terminals[key]?.continuedBy(value) ?? value;
    }
    return domain.AcpTimeline(
      entries: entries,
      queuedPrompts: queuedPrompts,
      overflowed: live.overflowed,
      source: live.source,
      cursors: live.cursors,
      userMessageAliases: live.userMessageAliases,
      childLabels: {
        for (final page in pages) ...page.timeline.childLabels,
        ...live.childLabels,
      },
      childRuntimes: {
        for (final page in pages) ...page.timeline.childRuntimes,
        ...live.childRuntimes,
      },
      terminals: terminals,
      legacyPlanUpdateSequence: live.legacyPlanUpdateSequence,
    );
  }

  /// Follows the subagent [launchId], if the pages have something of it: with
  /// what they have now and what the live timeline has got since, whether or
  /// not the two meet. The live timeline alone can have only the end of its
  /// work, or none.
  AcpSubagentTranscriptEntry? Function(AcpSessionState session)? subagent(
    String launchId,
  ) {
    final isHere = _paged.any(
      (entry) =>
          _ownerOf(entry) == launchId ||
          switch (entry) {
            domain.AcpToolCallEntry(:final toolCallId) =>
              toolCallId == launchId,
            domain.AcpActivityRecord(kind: 'child', :final id) =>
              domain.acpChildGroup(id) == launchId,
            _ => false,
          },
    );
    if (!isHere) return null;
    final pages = List.of(_pages);
    final (paged, places, dropped) = (_paged, _pagedPlaces, List.of(_dropped));
    return (session) {
      final live = session.timeline;
      final rows = mapAcpSessionTimeline(
        session.copyWith(
          timeline: _timelineOf(
            pages,
            _goneOn(paged, places, dropped.followedBy(live.entries)),
            live: live,
          ),
        ),
      );
      for (final agent in acpSubagents(rows)) {
        if (agent.launchToolCallId == launchId) return agent;
      }
      return null;
    };
  }

  /// Leaves out of [entries] what a page has of a subagent that started on one
  /// which is not here yet. It is shown with that start, and would otherwise be
  /// a row of its own below the newest message.
  List<domain.AcpTimelineEntry> _withOwnersHere(
    List<domain.AcpTimelineEntry> entries,
  ) {
    final owners = <String, String?>{
      for (final entry in entries)
        if (entry is domain.AcpToolCallEntry)
          entry.toolCallId: _ownerOf(entry)
        else if (entry case domain.AcpActivityRecord(kind: 'child', :final id))
          domain.acpChildGroup(id): _ownerOf(entry),
    };
    bool isHere(domain.AcpTimelineEntry entry) {
      var owner = _ownerOf(entry);
      for (var depth = 0; owner != null && depth < 32; depth++) {
        if (!owners.containsKey(owner)) return false;
        owner = owners[owner];
      }
      return true;
    }

    return [
      for (final (place, entry) in entries.indexed)
        if (place >= _paged.length ||
            !identical(entry, _paged[place]) ||
            isHere(entry))
          entry,
    ];
  }

  /// The tool call or subagent that [entry] is a part of, if any.
  static String? _ownerOf(domain.AcpTimelineEntry entry) {
    final owner = switch (entry) {
      domain.AcpMessageEntry(:final parentToolCallId) => parentToolCallId,
      domain.AcpToolCallEntry(:final parentToolCallId) => parentToolCallId,
      domain.AcpQuestionResponseEntry(:final parentToolCallId) =>
        parentToolCallId,
      domain.AcpActivityRecord(:final scope?) => domain.acpChildGroup(scope),
      _ => null,
    };
    return owner == null || owner.isEmpty ? null : owner;
  }

  final _mapper = AcpTimelineMapperCache();

  /// The row of the prompt that was opened, or the first after it if the chat
  /// has no row for it.
  AcpHistoryTarget? _openedTarget(List<AcpTimelineEntry> rows) {
    final opened = _opened;
    if (opened == null) return null;
    final Iterable<domain.AcpTimelineEntry> entries;
    if (opened.liveOrder case final order?) {
      entries = _session!.timeline.entries.skipWhile(
        (entry) => entry.order < order,
      );
    } else {
      final page = _pages.where((page) => page.from == opened.start);
      if (page.isEmpty) return null;
      entries = page.first.timeline.entries;
    }
    final shown = {for (final row in rows) row.id};
    for (final entry in entries) {
      final id = acpPresentationEntryId(entry);
      if (shown.contains(id)) return (entryId: id, serial: opened.serial);
    }
    return null;
  }

  void _restAfter(String request, Object error) {
    if (_disposed) return;
    DiagnosticsLogService.instance.info(
      'acp.history',
      'request_failed',
      fields: {'request': request, 'errorType': error.runtimeType},
    );
    _resting = true;
    _rest?.cancel();
    _rest = Timer(retryDelay * (1 << math.min(_failures++, 5)), () {
      _resting = false;
      _changed();
    });
  }

  void _changed() {
    _view = null;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _rest?.cancel();
    super.dispose();
  }
}

/// The histories of the chats last looked at, so that a chat which is opened
/// again shows the place where it was left.
class AcpChatHistories {
  /// Creates a registry of histories that ask through [_manager].
  AcpChatHistories(this._manager);

  final AcpSessionManager _manager;
  final _histories = <String, AcpChatHistory>{};

  /// Most chats whose place is remembered.
  static const maxChats = 4;

  /// The history of the chat under [key].
  AcpChatHistory of(AcpSessionKey key) {
    final history =
        _histories.remove(key.value) ??
        AcpChatHistory(
          request: (request) => _manager.requestHistory(key, request),
          available: () => _manager.pagesHistory(key),
        );
    _histories[key.value] = history;
    for (final other in _histories.keys.toList()) {
      if (_histories.length <= maxChats) break;
      if (other != key.value && !_histories[other]!.isShown) {
        _histories.remove(other)!.dispose();
      }
    }
    return history;
  }

  /// Forgets the chat under [key] unless one shows it.
  void release(AcpSessionKey key) {
    if (_histories[key.value]?.isShown ?? true) return;
    _histories.remove(key.value)!.dispose();
  }

  /// Forgets every chat.
  void dispose() {
    for (final history in _histories.values) {
      history.dispose();
    }
    _histories.clear();
  }
}

/// The histories of the native chats last looked at.
final acpChatHistoriesProvider = Provider<AcpChatHistories>((ref) {
  final histories = AcpChatHistories(ref.watch(acpSessionManagerProvider));
  ref.onDispose(histories.dispose);
  return histories;
});
