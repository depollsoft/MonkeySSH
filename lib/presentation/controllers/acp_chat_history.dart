import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/acp_content.dart' show AcpTextContent;
import '../../domain/models/acp_json.dart';
import '../../domain/models/acp_session_cursors.dart';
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
    this.stopped = false,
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

  /// Whether the host failed so often that it is not asked for more until the
  /// reader wants it with [AcpChatHistory.askAgain].
  final bool stopped;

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
/// host's, and hold for one epoch. When it rewinds the conversation, it says up
/// to where they still do, and only the pages after that go. When it replaces
/// the conversation, all do, and the live timeline shows alone.
class AcpChatHistory extends ChangeNotifier {
  /// Creates a history that asks the host with [request] while [available]
  /// says that it answers.
  AcpChatHistory({
    required Future<String> Function(AcpJsonMap request) request,
    required bool Function() available,
    void Function(domain.AcpTimeline page)? onPage,
    this.maxEntries = 3000,
    this.maxPagesBytes = 24 * 1024 * 1024,
    this.retryDelay = const Duration(seconds: 2),
  }) : _request = request,
       _available = available,
       _onPage = onPage;

  final Future<String> Function(AcpJsonMap request) _request;
  final bool Function() _available;
  final void Function(domain.AcpTimeline page)? _onPage;

  /// Most timeline entries kept in one run, unless they are all near the
  /// reader.
  final int maxEntries;

  /// About how much memory the pages may take, with what the live timeline
  /// dropped after them.
  final int maxPagesBytes;

  /// How long after a failed request the next one may go out. Each failure in
  /// a row doubles it, up to 32 times.
  final Duration retryDelay;

  /// How often the host is asked in vain while the chat is connected. Whatever
  /// was sent of a page is lost with it, so asking on could keep a slow link
  /// busy for ever.
  static const _maxFailures = 4;

  /// Rows that stay around those on screen when the far end of a run goes.
  static const _rowsKept = 40;

  AcpSessionState? _session;
  AcpChatHistoryView? _view;

  /// What says whether a chat still has the live timeline that [rest] let go of
  /// with [_session], and the order of its first entry.
  ({Object? source, int rewinds, int? first})? _restedLive;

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

  /// The epoch that the positions of [_pages] hold for, which is that of
  /// [_index] too.
  var _epoch = 0;

  /// The entries of [_pages], and where in them each one is that the live
  /// timeline may have as well.
  var _paged = const <domain.AcpTimelineEntry>[];
  var _pagedPlaces = const <Object, int>{};

  /// The terminals of [_pages].
  var _pagedTerminals = const <String, domain.AcpDisplayTerminal>{};

  /// The length of the output in [_pagedTerminals] that no page has as it is.
  var _joinedOutputSize = 0;

  /// The cursors that came with [_pages], and those with the ones of the live
  /// timeline that they were last joined to.
  var _pagedCursors = const AcpSessionCursors.empty();
  ({AcpSessionCursors live, AcpSessionCursors all})? _joinedCursors;

  /// Whether what follows the pages is the live timeline.
  var _joined = true;

  /// Order of the first live entry after the pages. While it is set,
  /// [_dropped] keeps trimmed entries, including the overlap used to
  /// position child updates among the main replies on a page.
  int? _liveFrom;
  final _dropped = <({domain.AcpTimelineEntry entry, bool beforeJoin})>[];

  var _loadingEarlier = false;
  var _loadingLater = false;
  var _atStart = false;

  /// Whether a request failed a moment ago.
  var _resting = false;
  Timer? _rest;
  var _failures = 0;

  /// Failures in a row of each kind of request made while the chat was
  /// connected. That the short list of prompts comes says nothing of a page.
  final _failuresConnected = <String, int>{};

  bool get _stopped =>
      _failuresConnected.values.any((count) => count >= _maxFailures);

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

  /// How often the conversation lost the messages that the reader was at. The
  /// chat then goes to the newest ones.
  int get lostPlaces => _lostPlaces;
  var _lostPlaces = 0;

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

  /// Goes on loading what the reader comes near, after the host failed too
  /// often.
  void askAgain() {
    _resume();
    _changed();
  }

  void _resume() {
    _rest?.cancel();
    _resting = false;
    _failures = 0;
    _failuresConnected.clear();
  }

  /// Notes that the host answered a [request].
  void _answered(String request) {
    final stopped = _stopped;
    _failures = 0;
    _failuresConnected.remove(request);
    // No timer ends the rest then.
    if (stopped && !_stopped) _resting = false;
  }

  /// Loads [prompt] and shows it, with what follows it.
  Future<void> open(AcpHistoryPrompt prompt) async {
    if (_stopped) _resume();
    final opening = ++_openings;
    final generation = _generation;
    await _open(prompt, opening);
    // A chat that is no longer on screen asks for nothing more.
    if (_disposed || opening != _openings || _opened?.serial == opening) return;
    if (generation == _generation && !_indexIsOld) return;
    // The conversation was rewound since the prompt was listed. It can still
    // have the prompt.
    final index = (_indexIsOld ? null : _index) ?? await _loadIndex();
    if (index?.prompts.contains(prompt) ?? false) await _open(prompt, opening);
  }

  Future<void> _open(AcpHistoryPrompt prompt, int opening) async {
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
    if (_pages.isEmpty) _epoch = page.epoch;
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
    _listPaged();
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

  /// Forgets what the host said. The live timeline shows alone. When it is a
  /// copy of the one that the reader is in, [isCopy], they keep their place
  /// although its rows have other names.
  void _restart({bool isCopy = false}) {
    _abandonRequests();
    _index = null;
    _indexIsOld = false;
    _livePrompts.clear();
    _promptsBeforeLive = 0;
    _promptsSeenThrough = -1;
    _opened = null;
    _showLiveAlone();
    if (isCopy || _showsReader) return;
    _lostPlaces++;
    _visible = null;
  }

  /// Ignores the answers to requests that are on their way, and what is known
  /// of where the live timeline is in the conversation.
  void _abandonRequests() {
    _generation++;
    _indexing = null;
    _loadingEarlier = _loadingLater = false;
    _anchorOrder = null;
    _unplacedThrough = null;
    _endedAt = null;
  }

  /// Goes on with a live timeline that does not follow the pages as the one
  /// before did. A reader of the pages stays where they are, and the host is
  /// asked which of the pages still are of the conversation.
  void _liveReplaced() {
    if (_pages.isEmpty) return _restart(isCopy: true);
    if (_joined) {
      _leaveLive();
      if (!_showsReader) return _restart();
    }
    _abandonRequests();
    _indexIsOld = true;
  }

  /// Whether a row that was on screen is among those shown, or the reader is on
  /// the way to a prompt that was opened. The chat can have a terminal of its
  /// own as the first or last row.
  bool get _showsReader {
    final visible = _visible;
    return visible == null ||
        _compose(_session!).entries
            .any((row) => row.id == visible.$1 || row.id == visible.$2);
  }

  void _follow(AcpSessionState session) {
    final previous = _session?.timeline;
    if (session.status == AcpConnectionStatus.ready &&
        _session?.status != AcpConnectionStatus.ready) {
      // What failed without a connection can work now.
      if (!_stopped) {
        _rest?.cancel();
        _resting = false;
      }
      _failures = 0;
    }
    _session = session;
    _view = null;
    final live = session.timeline;
    final before = previous == null ? _restedLive : _outlineOf(previous);
    _restedLive = null;
    if (before == null || identical(previous, live)) return;
    // A copy built anew numbers its entries afresh.
    if (!identical(before.source, live.source)) return _liveReplaced();
    if (before.rewinds != live.rewinds) {
      if (_pages.isEmpty) return _restart();
      // The pages still meet the live timeline if a part of it is left from
      // there on. What is left of a subagent does not tell.
      if (!_joined ||
          !live.entries.any(
            (entry) =>
                entry.order == _liveFrom &&
                (entry is domain.AcpMessageEntry ||
                    entry is domain.AcpToolCallEntry) &&
                domain.acpTimelineEntryOwner(entry) == null,
          )) {
        return _liveReplaced();
      }
      if (!_showsReader) return _restart();
      _abandonRequests();
      _indexIsOld = true;
      return;
    }
    if (_liveFrom != null && previous != null) {
      _keepDropped(previous.entries, live.entries);
    } else if (_pages.isEmpty &&
        before.first != live.entries.firstOrNull?.order) {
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

  static ({Object? source, int rewinds, int? first}) _outlineOf(
    domain.AcpTimeline live,
  ) => (
    source: live.source,
    rewinds: live.rewinds,
    first: live.entries.firstOrNull?.order,
  );

  var _promptsWithIndex = 0;

  static bool _isChildUpdate(domain.AcpTimelineEntry entry) =>
      domain.acpTimelineEntryOwner(entry) != null;

  /// Keeps what the live timeline dropped since [previous] from between the
  /// pages and what is left of it.
  void _keepDropped(
    List<domain.AcpTimelineEntry> previous,
    List<domain.AcpTimelineEntry> live,
  ) {
    final from = _liveFrom!;
    final first = live.firstOrNull;
    if (first == null) return _liveReplaced();
    if (previous.firstOrNull?.order == first.order) return;
    final gone = previous.indexWhere((entry) => entry.order == first.order);
    final start = previous.indexWhere((entry) => entry.order == from);
    // What came in between was dropped too.
    if (gone < 0 || start < 0) return _liveReplaced();
    for (var i = 0; i < gone; i++) {
      _dropped.add((entry: previous[i], beforeJoin: i < start));
    }
    // These rows are still part of the conversation the reader can see,
    // but the loader can no longer find their pictures in the live timeline.
    _onPage?.call(domain.AcpTimeline(entries: previous.sublist(0, gone)));
    if (start < gone) _liveFrom = first.order;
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

  Future<AcpHistoryIndex?> _loadIndex() {
    if (_indexing case final loading?) return loading;
    final session = _session;
    // Nothing is on its way then that the next try would have to wait for.
    if (_resting || session == null || !_available()) return Future.value();
    late final Future<AcpHistoryIndex?> loading;
    loading = _requestIndex(session).whenComplete(() {
      if (identical(_indexing, loading)) _indexing = null;
    });
    return _indexing = loading;
  }

  Future<AcpHistoryIndex?> _requestIndex(AcpSessionState session) async {
    final generation = _generation;
    final anchors = acpHistoryAnchors(session.timeline);
    final domain.AcpTimeline(:source, :rewinds) = session.timeline;
    final askedThrough = _lastLiveOrder;
    final connected = _isConnected;
    final AcpHistoryIndex index;
    try {
      index = await readAcpHistoryIndex(
        await _request({
          'op': 'index',
          if (_pages.isNotEmpty) 'since': _epoch,
          'anchors': [for (final anchor in anchors) anchor.wire],
        }),
      );
    } on Object catch (error) {
      if (generation == _generation) {
        _restAfter('index', error, connected: connected);
      }
      return null;
    }
    if (_disposed || generation != _generation) return null;
    _answered('index');
    if (_pages.isNotEmpty && _epoch != index.epoch) {
      _indexIsOld = true;
      await _keepPages(before: index.kept, epoch: index.epoch);
      if (_pages.isNotEmpty && _epoch != index.epoch) return null;
    }
    final live = _session?.timeline;
    if (_disposed || live == null || !identical(live.source, source)) {
      return null;
    }
    _epoch = index.epoch;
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
    _indexIsOld =
        live.rewinds != rewinds ||
        !_joined && _livePrompts.length > _promptsWithIndex;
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

  /// Lets go of what the host has no longer since [epoch] began, which is all
  /// from the position [before] on, or everything when that is `null`. Earlier
  /// positions still hold.
  Future<void> _keepPages({required int? before, required int epoch}) async {
    final last = before == null
        ? -1
        : _pages.lastIndexWhere((page) => page.from < before);
    if (last < 0) return _restart();
    final page = _pages[last];
    final isCut = page.to > before!;
    AcpHistoryPage? rest;
    if (isCut) {
      rest = await _loadPage({
        'from': page.from,
        'until': before,
      }, epoch: epoch);
      if (rest == null || !identical(_pages.elementAtOrNull(last), page)) {
        return;
      }
    }
    _epoch = epoch;
    if (!isCut && last == _pages.length - 1) return;
    _pages.removeRange(isCut ? last : last + 1, _pages.length);
    if (rest != null && !rest.isEmpty) _pages.add(rest);
    if (_joined) _leaveLive();
    _listPaged();
    // A reader of what is gone goes to where the conversation now ends.
    if (_pages.isEmpty || !_showsReader) _restart();
  }

  /// Loads the page at [range], whose positions are of [epoch] if not of the
  /// index.
  Future<AcpHistoryPage?> _loadPage(AcpJsonMap range, {int? epoch}) async {
    final session = _session;
    final indexed = _index?.epoch;
    epoch ??= indexed;
    if (_resting || session == null || epoch == null || !_available()) {
      return null;
    }
    final generation = _generation;
    final connected = _isConnected;
    final AcpHistoryPage page;
    try {
      page = await readAcpHistoryPage(
        await _request({...range, 'op': 'page', 'epoch': epoch}),
        sessionId: session.key.acpSessionId,
      );
    } on Object catch (error) {
      if (generation == _generation) {
        _restAfter('page', error, connected: connected);
      }
      return null;
    }
    if (_disposed || generation != _generation) return null;
    _answered('page');
    if (page.stale || _index?.epoch != indexed) {
      // The conversation was rewound or replaced meanwhile.
      if (page.stale) _indexIsOld = true;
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
    _onPage?.call(page.timeline);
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
      if (_pages.isEmpty) _epoch = page.epoch;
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
      AcpHistoryPage? page;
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
          if (liveStart == null) {
            _endedAt = _lastLiveOrder;
            return;
          }
          // A rewind removed what was in between.
          page = null;
          _joinLive();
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

  /// A main message without an ID can guide placement, never a merge.
  /// Only use complete, unambiguous text from the same role.
  static (domain.AcpMessageRole, String)? _anonymousMessage(
    domain.AcpTimelineEntry entry,
  ) {
    if (entry is! domain.AcpMessageEntry ||
        entry.parentToolCallId != null ||
        (entry.messageId != null && !entry.isLocalPrompt) ||
        !entry.isInFull) {
      return null;
    }
    if (entry.content case [AcpTextContent(:final text)] when text.isNotEmpty) {
      return (entry.role, text);
    }
    return null;
  }

  void _listPaged() {
    _paged = [for (final page in _pages) ...page.timeline.entries];
    _pagedPlaces = {
      for (final (place, entry) in _paged.indexed)
        ?domain.acpTimelineEntryIdentity(entry): place,
    };
    final ambiguous = <Object>{};
    for (final (place, entry) in _paged.indexed) {
      final key = _anonymousMessage(entry);
      if (key == null) continue;
      if (_pagedPlaces.containsKey(key)) ambiguous.add(key);
      _pagedPlaces[key] = place;
    }
    for (final key in ambiguous) {
      _pagedPlaces.remove(key);
    }
    _pagedTerminals = _joinedTerminals([
      for (final page in _pages) page.timeline.terminals,
    ]);
    final ofPages = Set<String>.identity()
      ..addAll([
        for (final page in _pages)
          for (final terminal in page.timeline.terminals.values)
            terminal.output,
      ]);
    _joinedOutputSize = _pagedTerminals.values
        .map((terminal) => terminal.output)
        .where((output) => !ofPages.contains(output))
        .fold(0, (size, output) => size + output.length);
    _pagedCursors = joinAcpSessionCursors(
      _pages.map((page) => page.timeline.cursors),
    );
    _joinedCursors = null;
  }

  /// About how much memory the pages take, with the output that was joined from
  /// several of them and what the live timeline dropped after them.
  int get _pagesSize => _dropped.fold(
    _pages.fold(_joinedOutputSize, (size, page) => size + page.size),
    (size, item) => size + domain.approximateTimelineEntryBytes(item.entry),
  );

  /// About how much memory this takes since [rest].
  int get restedSize => _restedSize;
  var _restedSize = 0;

  /// About how much a listed prompt takes beside its text.
  static const _promptSize = 64;

  /// Lets go of what is far from the reader, and of what is on its way, for a
  /// chat that is no longer on screen. The rows that were stay, and
  /// [anchorRow], which their place is measured from.
  void rest({String? anchorRow}) {
    final session = _session;
    if (session == null) return;
    cancelOpen();
    _abandonRequests();
    // The conversation can go on, and be rewound, until a chat shows this.
    _indexIsOld = true;
    if (_pages.isEmpty) {
      _stopKeepingDropped();
    } else {
      _keepNear(session, anchorRow);
    }
    if (_pages.isEmpty || !_joined) {
      _restedLive = _outlineOf(session.timeline);
      _session = null;
      _joinedCursors = null;
    }
    // It can still have the live timeline from before there were pages.
    _mapper.clear();
    final prompts = _index?.prompts ?? const <AcpHistoryPrompt>[];
    _restedSize = prompts.fold(
      _pagesSize +
          // Only with it can what it drops meanwhile stay after the pages.
          (_session == null
              ? 0
              : domain.approximateTimelineBytes(session.timeline)),
      (size, prompt) => size + prompt.text.length + _promptSize,
    );
    _changed();
  }

  /// Leaves only the pages around the rows on screen and [anchorRow].
  void _keepNear(AcpSessionState session, String? anchorRow) {
    final visible = _visible;
    if (visible == null) return;
    final rows = (_view ?? _compose(session)).entries;
    bool isNeeded(AcpTimelineEntry row) =>
        row.id == visible.$1 || row.id == visible.$2 || row.id == anchorRow;
    final pageOf = {
      for (final (place, page) in _pages.indexed)
        for (final entry in page.timeline.entries)
          acpPresentationEntryId(entry): place,
    };
    var first = rows.indexWhere(isNeeded);
    if (first < 0) return;
    var last = rows.lastIndexWhere(isNeeded) + _rowsKept;
    first = math.max(0, first - _rowsKept);
    while (first > 0 && !pageOf.containsKey(rows[first].id)) {
      first--;
    }
    while (last < rows.length && !pageOf.containsKey(rows[last].id)) {
      last++;
    }
    if (last < rows.length) {
      _pages.removeRange(pageOf[rows[last].id]! + 1, _pages.length);
      if (_joined) _leaveLive();
    }
    final firstPage = pageOf[rows[first].id] ?? 0;
    if (firstPage > 0 && firstPage < _pages.length) {
      _pages.removeRange(0, firstPage);
      _atStart = false;
    }
    _listPaged();
  }

  /// Drops the far end of a run that has grown too long, as long as the rows
  /// on screen and [rowsKept] beyond them stay.
  void _keepBounds({required bool fromEnd, int rowsKept = _rowsKept}) {
    bool tooLong() {
      final live = _joined ? _session!.timeline.entries.length : 0;
      return _paged.length + _dropped.length + live > maxEntries ||
          _pagesSize > maxPagesBytes;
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
        stopped: _stopped,
        opened: _openedTarget(rows),
      );
    }
    var entries = _paged;
    final livePlaces = <int>{};
    final overlap = <int>{};
    if (_joined) {
      final start = math.max(
        0,
        live.entries.indexWhere((entry) => entry.order == _liveFrom),
      );
      // The join point belongs to the main conversation. A child update
      // before it may still be visible even if its launch isn't on a page.
      final prefix = _dropped
          .takeWhile((row) => row.beforeJoin)
          .map((row) => row.entry);
      final since = _dropped
          .skipWhile((row) => row.beforeJoin)
          .map((row) => row.entry);
      entries = _goneOn(
        _paged,
        _pagedPlaces,
        since.followedBy(live.entries.skip(start)),
        prefix: prefix.followedBy(live.entries.take(start)),
        livePlaces: livePlaces,
        overlap: overlap,
      );
    }
    final shown = session.copyWith(
      timeline: _timelineOf(
        _pages,
        _atStart && !startsMidway && overlap.isEmpty
            ? entries
            : _withOwnersHere(entries, livePlaces, overlap),
        live: live,
        terminals: _pagedTerminals,
        cursors: _cursorsWith(live.cursors),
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
      stopped: _stopped,
      opened: _openedTarget(rows),
    );
  }

  /// The cursors of the pages and of the [live] timeline, which has what the
  /// agent said of them since.
  AcpSessionCursors _cursorsWith(AcpSessionCursors live) {
    if (_joinedCursors case final joined? when identical(joined.live, live)) {
      return joined.all;
    }
    final all = joinAcpSessionCursors([_pagedCursors, live]);
    _joinedCursors = (live: live, all: all);
    return all;
  }

  /// The entries of pages, [paged], with what came [since]. [livePlaces]
  /// records their positions in live order, including updates merged into
  /// earlier pages, so [_withOwnersHere] can keep them in that order.
  static List<domain.AcpTimelineEntry> _goneOn(
    List<domain.AcpTimelineEntry> paged,
    Map<Object, int> places,
    Iterable<domain.AcpTimelineEntry> since, {
    Iterable<domain.AcpTimelineEntry> prefix = const [],
    Set<int>? livePlaces,
    Set<int>? overlap,
  }) {
    bool isOwnMessage(domain.AcpTimelineEntry entry) =>
        entry is domain.AcpMessageEntry &&
        domain.acpTimelineEntryOwner(entry) == null;
    bool isPrompt(domain.AcpTimelineEntry entry) =>
        entry is domain.AcpMessageEntry &&
        entry.role == domain.AcpMessageRole.user &&
        isOwnMessage(entry);
    final entries = List.of(paged);
    final placesSince = <Object, int>{};
    var lastPrompt = paged.lastIndexWhere(isPrompt);
    int merge(domain.AcpTimelineEntry entry) {
      final identity = domain.acpTimelineEntryIdentity(entry);
      final place = placesSince[identity] ?? places[identity];
      // The agent can use the ID of a message of its own again, for another
      // one after the next prompt.
      if (place != null && (place >= lastPrompt || !isOwnMessage(entry))) {
        // What came since the page did belongs where the entry began.
        entries[place] = _continued(entries[place], entry);
        return place;
      }
      if (identity != null) placesSince[identity] = entries.length;
      if (isPrompt(entry)) lastPrompt = entries.length;
      entries.add(entry);
      return entries.length - 1;
    }

    // Shared main rows guide placement but are already in the page. Only
    // the child updates need merging before the join.
    final anonymous = <Object>{};
    final repeated = <Object>{};
    for (final entry in prefix) {
      final key = _anonymousMessage(entry);
      if (key != null && !anonymous.add(key)) repeated.add(key);
    }
    var lastShared = -1;
    for (final entry in prefix) {
      if (_isChildUpdate(entry)) {
        final place = merge(entry);
        overlap?.add(place);
        livePlaces?.add(place);
      } else {
        final key =
            domain.acpTimelineEntryIdentity(entry) ?? _anonymousMessage(entry);
        final place = places[key];
        if (place != null && place > lastShared && !repeated.contains(key)) {
          overlap?.add(place);
          lastShared = place;
        }
      }
    }
    for (final entry in since) {
      final place = merge(entry);
      livePlaces?.add(place);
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
    final joined = domain.acpTimelineEntryContinued(entry, later);
    _continuedBefore[later] = (entry, joined);
    return joined;
  }

  /// What [_continued] made of an entry and the one before it. The chat goes
  /// through all of them again whenever one changes.
  static final _continuedBefore =
      Expando<(domain.AcpTimelineEntry, domain.AcpTimelineEntry)>();

  /// The terminals of [parts], oldest first. One can go on over several.
  static Map<String, domain.AcpDisplayTerminal> _joinedTerminals(
    List<Map<String, domain.AcpDisplayTerminal>> parts,
  ) {
    final joined = <String, domain.AcpDisplayTerminal>{};
    for (final MapEntry(:key, :value) in parts.expand((it) => it.entries)) {
      joined[key] = joined[key]?.continuedBy(value) ?? value;
    }
    return joined;
  }

  /// A timeline of [entries], which are from [pages] and from [live], with the
  /// [terminals] of the pages.
  static domain.AcpTimeline _timelineOf(
    List<AcpHistoryPage> pages,
    List<domain.AcpTimelineEntry> entries, {
    required domain.AcpTimeline live,
    required Map<String, domain.AcpDisplayTerminal> terminals,
    AcpSessionCursors cursors = const AcpSessionCursors.empty(),
    Iterable<domain.AcpMessageEntry> queuedPrompts = const [],
  }) => domain.AcpTimeline(
    entries: entries,
    queuedPrompts: queuedPrompts,
    overflowed: live.overflowed,
    source: live.source,
    cursors: cursors,
    userMessageAliases: live.userMessageAliases,
    childLabels: {
      for (final page in pages) ...page.timeline.childLabels,
      ...live.childLabels,
    },
    childRuntimes: {
      for (final page in pages) ...page.timeline.childRuntimes,
      ...live.childRuntimes,
    },
    terminals: _joinedTerminals([terminals, live.terminals]),
    legacyPlanUpdateSequence: live.legacyPlanUpdateSequence,
  );

  /// Follows the subagent [launchId], if the pages have something of it: with
  /// what they have now and what the live timeline has got since, whether or
  /// not the two meet. The live timeline alone can have only the end of its
  /// work, or none.
  AcpSubagentTranscriptEntry? Function(AcpSessionState session)? subagent(
    String launchId,
  ) {
    final isHere = _paged.any(
      (entry) =>
          domain.acpTimelineEntryOwner(entry) == launchId ||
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
    final (paged, places) = (_paged, _pagedPlaces);
    final dropped = [
      for (final row in _dropped)
        if (!row.beforeJoin || _isChildUpdate(row.entry)) row.entry,
    ];
    final terminals = _pagedTerminals;
    return (session) {
      final live = session.timeline;
      final livePlaces = <int>{};
      final entries = _goneOn(
        paged,
        places,
        dropped.followedBy(live.entries),
        livePlaces: livePlaces,
      );
      // A late tool completion patches history in place. Only move local
      // answers, and only to a reply from the same child on the page.
      final answers = <String, List<int>>{};
      final overlap = <int>{};
      for (final place in livePlaces) {
        final entry = entries[place];
        final owner = domain.acpTimelineEntryOwner(entry);
        if (owner == null) continue;
        if (entry is domain.AcpQuestionResponseEntry) {
          (answers[owner] ??= []).add(place);
        } else if (entry is domain.AcpMessageEntry &&
            entry.role == domain.AcpMessageRole.agent) {
          final pending = answers.remove(owner);
          if (pending != null && place < paged.length) {
            overlap
              ..addAll(pending)
              ..add(place);
          }
        }
      }
      final rows = mapAcpSessionTimeline(
        session.copyWith(
          timeline: _timelineOf(
            pages,
            overlap.isEmpty
                ? entries
                : _alignOverlap(
                    entries,
                    paged.length,
                    livePlaces,
                    overlap,
                    (_) => true,
                  ),
            live: live,
            terminals: terminals,
          ),
        ),
      );
      for (final agent in acpSubagents(rows)) {
        if (agent.launchToolCallId == launchId) return agent;
      }
      return null;
    };
  }

  /// Skip paged subagent output until the page with its launch arrives.
  /// If the page contains the start of a live update, show the combined
  /// content in the live position until it can go under its launch.
  List<domain.AcpTimelineEntry> _withOwnersHere(
    List<domain.AcpTimelineEntry> entries,
    Set<int> livePlaces,
    Set<int> overlap,
  ) {
    final owners = <String, String?>{
      for (final entry in entries)
        if (entry is domain.AcpToolCallEntry)
          entry.toolCallId: domain.acpTimelineEntryOwner(entry)
        else if (entry case domain.AcpActivityRecord(kind: 'child', :final id))
          domain.acpChildGroup(id): domain.acpTimelineEntryOwner(entry),
    };
    // The oldest page may itself start midway through a conversation.
    // Keep groups with page-only history there, in their original order.
    // Groups consisting solely of live continuations keep their live slots.
    final pageOnly = <String>{};
    if (_atStart) {
      for (var i = 0; i < _paged.length; i++) {
        if (livePlaces.contains(i)) continue;
        var owner = domain.acpTimelineEntryOwner(entries[i]);
        while (owner != null && pageOnly.add(owner)) {
          owner = owners[owner];
        }
      }
    }
    bool isHere(domain.AcpTimelineEntry entry) {
      var owner = domain.acpTimelineEntryOwner(entry);
      for (var depth = 0; owner != null && depth < 32; depth++) {
        if (pageOnly.contains(owner)) return true;
        if (!owners.containsKey(owner)) return false;
        owner = owners[owner];
      }
      return true;
    }

    return _alignOverlap(entries, _paged.length, livePlaces, overlap, isHere);
  }

  static List<domain.AcpTimelineEntry> _alignOverlap(
    List<domain.AcpTimelineEntry> entries,
    int pageLength,
    Set<int> livePlaces,
    Set<int> overlap,
    bool Function(domain.AcpTimelineEntry) isHere,
  ) {
    // Keep the live order between shared rows. An old message ID can
    // match before the preceding reply, and local answers have no match
    // at all. Put them just before the next shared row in that case.
    final before = <int, List<domain.AcpTimelineEntry>>{};
    final pending = <domain.AcpTimelineEntry>[];
    var earliest = 0;
    void flush(int place) {
      earliest = math.max(earliest, place);
      if (pending.isEmpty) return;
      (before[earliest] ??= []).addAll(pending);
      pending.clear();
    }

    for (final place in overlap) {
      if (place >= pageLength) {
        pending.add(entries[place]);
      } else if (isHere(entries[place])) {
        flush(place);
        earliest = math.max(earliest, place + 1);
      } else {
        pending.add(entries[place]);
        flush(place);
      }
    }
    flush(pageLength);

    return [
      for (var i = 0; i < pageLength; i++) ...[
        ...?before[i],
        if (isHere(entries[i])) entries[i],
      ],
      ...?before[pageLength],
      for (final place in livePlaces)
        if (!overlap.contains(place) &&
            (place >= pageLength || !isHere(entries[place])))
          entries[place],
    ];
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

  bool get _isConnected => _session?.status == AcpConnectionStatus.ready;

  void _restAfter(String request, Object error, {required bool connected}) {
    if (_disposed) return;
    DiagnosticsLogService.instance.info(
      'acp.history',
      'request_failed',
      fields: {'request': request, 'errorType': error.runtimeType},
    );
    _resting = true;
    _rest?.cancel();
    if (connected) {
      _failuresConnected[request] = (_failuresConnected[request] ?? 0) + 1;
    }
    if (_stopped) return _changed();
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

/// The histories of the chats that were looked at, so that a chat which is
/// opened again shows the place where it was left.
class AcpChatHistories {
  /// Creates a registry of histories that ask through [_manager].
  AcpChatHistories(this._manager, {this.maxHiddenBytes = 64 * 1024 * 1024});

  final AcpSessionManager _manager;

  /// The chat last looked at comes last.
  final _histories = <String, AcpChatHistory>{};

  /// About how much memory the chats that are not on screen may take together.
  /// Each has only the page or two that its reader was at, the list of prompts,
  /// and the live timeline if the reader was next to it.
  final int maxHiddenBytes;

  /// The history of the chat under [key].
  AcpChatHistory of(AcpSessionKey key) {
    final history =
        _histories.remove(key.value) ??
        AcpChatHistory(
          request: (request) => _manager.requestHistory(key, request),
          available: () => _manager.pagesHistory(key),
          onPage: (page) => _manager.loadPagePictures(key, page),
        );
    return _histories[key.value] = history;
  }

  /// Keeps the place of the chat under [key], which is measured from
  /// [anchorRow], unless it is still on screen.
  void leave(AcpSessionKey key, {String? anchorRow}) {
    final history = _histories[key.value];
    if (history == null || history.isShown) return;
    history.rest(anchorRow: anchorRow);
    var bytes = 0;
    for (final MapEntry(key: id, value: other)
        in _histories.entries.toList().reversed) {
      if (other.isShown) continue;
      final hasSession = _manager.state.byKeyValue(id) != null;
      if (hasSession) bytes += other.restedSize;
      if (!hasSession || bytes > maxHiddenBytes) {
        _histories.remove(id)!.dispose();
      }
    }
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

/// The histories of the native chats that were looked at.
final acpChatHistoriesProvider = Provider<AcpChatHistories>((ref) {
  final histories = AcpChatHistories(ref.watch(acpSessionManagerProvider));
  ref.onDispose(histories.dispose);
  return histories;
});
