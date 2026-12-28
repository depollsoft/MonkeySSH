part of 'sftp_client.dart';

// How many READDIR requests are in flight. The first ones cover a folder of
// 700 names, because OpenSSH sends 100 a reply. sshfs goes up to 32 and lftp
// to 16; the server queues them like the reads of a download.
const _kReaddirWindowStart = 8;
const _kReaddirWindowMax = 64;

// The window stops growing while replies wait this long for each other. That
// keeps a slow link busy, and other requests of this client, such as the ones
// for the next folder, don't end up behind megabytes of names.
const _kReaddirMaxQueueing = Duration(milliseconds: 250);

const _kReaddirProbeAfter = Duration(seconds: 1);
const _kReaddirDefaultTimeout = Duration(seconds: 10);
const _kReaddirMaxStalePages = 100;

/// What a connection has found out about its SFTP server, shared by all
/// [SftpClient]s opened on it.
class SftpServerTraits {
  SftpServerTraits({this.ping});

  /// Completes when the SSH server has answered, which it does without its SFTP
  /// part.
  final Future<void> Function()? ping;

  /// Whether the server answers several READDIR requests for one handle at a
  /// time. Null until a listing has shown it.
  bool? parallelReaddir;
}

extension on SftpClient {
  /// Lists [path], with several requests in flight where the server allows it.
  ///
  /// [timeout] limits the silence of the server, not the whole listing. The
  /// listing ends with a [SftpAbortError] once [stillWanted] returns false.
  Future<List<SftpName>> _list(
    String path, {
    Duration? timeout,
    bool Function()? stillWanted,
  }) async {
    if (_server.parallelReaddir == false) {
      return _listOneByOne(path, timeout: timeout, stillWanted: stillWanted);
    }
    final opening = clock.stopwatch()..start();
    final dir = await _opendir(path, timeout: timeout);
    final ahead = _ReadAhead(
      this,
      dir,
      timeout: timeout,
      stillWanted: stillWanted,
      roundTrip: opening.elapsed,
    );
    List<SftpName>? names;
    try {
      _checkWanted(stillWanted);
      names = await ahead.read();
    } finally {
      _closeListed(dir, timeout);
    }
    if (names == null) {
      _checkWanted(stillWanted);
      names =
          await _listOneByOne(path, timeout: timeout, stillWanted: stillWanted);
    }
    if (ahead.serverAtFault) _server.parallelReaddir = false;
    return names;
  }

  Future<List<SftpName>> _listOneByOne(
    String path, {
    Duration? timeout,
    bool Function()? stillWanted,
  }) async {
    final dir = await _opendir(path, timeout: timeout);
    final result = <SftpName>[];
    final seen = <String>{};
    var stalePages = 0;
    try {
      _checkWanted(stillWanted);
      while (true) {
        final names = await _readdir(dir, timeout: timeout);
        _checkWanted(stillWanted);
        if (names == null) return result;
        result.addAll(names);
        // A server that starts over instead of ending would fill the memory.
        if (_countRepeated(names, seen) < names.length) {
          stalePages = 0;
        } else if (++stalePages > _kReaddirMaxStalePages) {
          throw SftpError('The server keeps repeating the names in the folder');
        }
      }
    } finally {
      _closeListed(dir, timeout);
    }
  }

  void _closeListed(Uint8List dir, Duration? timeout) =>
      _close(dir, timeout: timeout ?? _kReaddirDefaultTimeout).ignore();
}

void _checkWanted(bool Function()? stillWanted) {
  if (stillWanted?.call() == false) {
    throw SftpAbortError('The listing is no longer wanted');
  }
}

/// Adds [names] to [seen] and returns how many were already there.
int _countRepeated(List<SftpName> names, Set<String> seen) {
  var repeated = 0;
  for (final name in names) {
    if (!seen.add(name.identity)) repeated++;
  }
  return repeated;
}

/// Reads one open folder with several READDIR requests in flight.
class _ReadAhead {
  _ReadAhead(
    this._client,
    this._dir, {
    required Duration? timeout,
    required bool Function()? stillWanted,
    required Duration roundTrip,
  })  : _timeout = timeout,
        _stillWanted = stillWanted,
        _fastest = roundTrip;

  final SftpClient _client;
  final Uint8List _dir;
  final Duration? _timeout;
  final bool Function()? _stillWanted;

  /// Whether the server can't take several requests at once, as opposed to a
  /// folder that changed while it was read.
  bool serverAtFault = false;

  /// The replies in the order of their requests, which is the order in which
  /// the server went through the folder.
  final _pages = <List<SftpName>>[];

  /// The ids of the requests without a reply, by the number of their page.
  final _waiting = <int, int>{};
  final _seen = <String>{};
  final _clock = clock.stopwatch()..start();
  final _done = Completer<bool>();
  Duration _fastest;
  var _window = _kReaddirWindowStart;
  var _answers = 0;

  /// The first request that was answered with the end of the folder, and the
  /// first that failed.
  int? _end;
  int? _failure;

  Timer? _silence;
  bool _linkWorks = false;
  final _probes = <int>{};

  /// Returns the names, or null if this server or this folder has to be read
  /// again with one request at a time.
  Future<List<SftpName>?> read() async {
    _awaitReply();
    _ask();
    try {
      if (!await _done.future) return null;
    } finally {
      _silence?.cancel();
      for (final id in [..._waiting.values, ..._probes]) {
        _client._replyWaiters.cancel(id);
      }
    }
    return [for (final page in _pages) ...page];
  }

  void _ask() {
    // Asking again only once half of the window is answered lets the replies
    // that end a small folder arrive first, which saves a round trip.
    if (_waiting.length > _window ~/ 2) return;
    while (_waiting.length < _window) {
      final page = _pages.length;
      _pages.add(const []);
      final request = SftpReadDirPacket(_client._requestId.next, _dir);
      final asked = _clock.elapsed;
      _waiting[page] = request.requestId;
      _client._sendRequest(request).then<void>((reply) {
        _waiting.remove(page);
        _answered(page, reply, _clock.elapsed - asked);
      }).catchError(_fail);
    }
  }

  void _answered(int page, SftpResponsePacket reply, Duration took) {
    if (_done.isCompleted) return;
    _checkWanted(_stillWanted);
    _answers++;
    _awaitReply();
    if (reply is SftpNamePacket && reply.names.isNotEmpty) {
      final names = _pages[page] = reply.names;
      final repeated = _countRepeated(names, _seen);
      if (repeated > 0) {
        // Either the server gave two requests the same part of the folder and
        // may have skipped another, or a file was replaced during the listing.
        // Reading one by one settles both; only the first is worth remembering.
        final start = names.first.identity;
        serverAtFault = names.length > 1 &&
            repeated == names.length &&
            _pages
                    .where((p) => p.isNotEmpty && p.first.identity == start)
                    .length >
                1;
        return _done.complete(false);
      }
      if (took < _fastest) _fastest = took;
      if (took - _fastest < _kReaddirMaxQueueing) {
        _window = min(_window + 1, _kReaddirWindowMax);
      }
    } else if (_endsFolder(reply)) {
      _end = min(_end ?? page, page);
    } else if (reply is SftpStatusPacket) {
      _failure = min(_failure ?? page, page);
    } else {
      throw SftpError('Unexpected reply');
    }
    if (_end == null && _failure == null) {
      _ask();
    } else if (_waiting.isEmpty) {
      // Everything asked is answered, so pages that were overtaken by the end
      // of the folder are in.
      if (_ended && _end! > 1) _client._server.parallelReaddir ??= true;
      _settle();
    }
  }

  void _settle() {
    serverAtFault = !_ended;
    // Names behind the end mean that it wasn't the end. Reading one by one
    // finds the rest.
    final end = _end;
    final more = end != null && _pages.skip(end).any((p) => p.isNotEmpty);
    _done.complete(_ended && !more);
  }

  /// Whether every page before the end of the folder is in. A failure behind
  /// the end means nothing: some servers close the handle there.
  bool get _ended {
    final end = _end;
    return end != null &&
        end < (_failure ?? _pages.length) &&
        _waiting.keys.every((page) => page > end);
  }

  /// Starts to wait for the next reply. The limit is on silence rather than on
  /// each request: on a slow link the last of many waits for all the others.
  void _awaitReply() {
    _silence?.cancel();
    final timeout = _timeout ?? _kReaddirDefaultTimeout;
    var probeAfter = _kReaddirProbeAfter;
    if (timeout ~/ 2 < probeAfter) probeAfter = timeout ~/ 2;
    _silence = Timer(probeAfter, () {
      if (_client._server.parallelReaddir == null) _askForSignOfLife();
      _silence = Timer(timeout - probeAfter, () {
        // Silence is only the server's fault if the link works, and not if it
        // has listed folders this way before.
        if (_linkWorks) _client._server.parallelReaddir ??= false;
        // Requests behind the end or behind a failure may never be answered.
        if (_end != null || _failure != null) return _settle();
        if (_timeout == null) return;
        _fail(
          TimeoutException('SFTP operation timed out', timeout),
          StackTrace.current,
        );
      });
    });
  }

  /// Asks for something else after a second without a reply. Servers answer in
  /// order, so if that comes back first, the folder requests were dropped. Even
  /// if they are only slow, reading one by one gives the same names.
  void _askForSignOfLife() {
    _client._server.ping
        ?.call()
        .then<void>((_) => _linkWorks = true, onError: (Object _) {});
    final answers = _answers;
    final request = SftpRealpathPacket(_client._requestId.next, '.');
    _probes.add(request.requestId);
    _client._sendRequest(request).then<void>((_) {
      _probes.remove(request.requestId);
      if (_done.isCompleted || answers != _answers) return;
      serverAtFault = true;
      _done.complete(false);
    }).catchError(_fail);
  }

  void _fail(Object error, StackTrace stackTrace) {
    if (!_done.isCompleted) _done.completeError(error, stackTrace);
  }
}

bool _endsFolder(SftpResponsePacket reply) => switch (reply) {
      // OpenSSH's and PuTTY's clients also take a reply without names for the
      // end.
      SftpNamePacket(:final names) => names.isEmpty,
      SftpStatusPacket(:final code) =>
        code == SftpStatusCode.eof || code == SftpStatusCode.ok,
      _ => false,
    };
