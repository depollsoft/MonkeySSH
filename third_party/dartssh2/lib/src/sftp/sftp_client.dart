import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:convert/convert.dart';
import 'package:meta/meta.dart';
import 'package:dartssh2/src/sftp/sftp_errors.dart';
import 'package:dartssh2/src/sftp/sftp_file_attrs.dart';
import 'package:dartssh2/src/sftp/sftp_file_open_mode.dart';
import 'package:dartssh2/src/sftp/sftp_name.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/sftp/sftp_packet_ext.dart';
import 'package:dartssh2/src/sftp/sftp_request_id.dart';
import 'package:dartssh2/src/sftp/sftp_statvfs.dart';
import 'package:dartssh2/src/sftp/sftp_status_code.dart';
import 'package:dartssh2/src/sftp/sftp_stream_io.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_transport.dart';
import 'package:dartssh2/src/utils/chunk_buffer.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/utils/pending_requests.dart';
import 'package:dartssh2/src/utils/terminal_state.dart';

part 'sftp_file.dart';
part 'sftp_listing.dart';
part 'sftp_window.dart';

const _kVersion = 3;
// EOF terminates reads but never confirms a mutation.
void _requireSftpSuccess(SftpResponsePacket reply) {
  if (reply is! SftpStatusPacket || reply.code == SftpStatusCode.eof) {
    throw SftpError('Unconfirmed SFTP operation');
  }
  if (reply.code != SftpStatusCode.ok) {
    throw SftpStatusError.fromStatus(reply);
  }
}

const _kReadChunkSize = 64 * 1024;
const _kReadMaxPendingRequests = 128;
// Short replies below this size are treated as a hiccup rather than as the
// server's real read capacity, so they do not shrink later requests.
// Mirrors `MIN_READ_SIZE` in OpenSSH's `sftp-client.c`.
const _kMinReadSize = 512;
const _kDownloadChunkSize = 64 * 1024;
const _kDownloadMaxPendingRequests = 128;
// Matches SFTP_MAX_MSG_LENGTH in OpenSSH. The four-byte length prefix is not
// included in this limit.
const _kMaxPacketLength = 256 * 1024;

class SftpClient {
  static final _liveStates = Expando<TerminalState>('SftpClient.terminalState');

  /// Returns whether [client] is a real [SftpClient] backed by an [SSHChannel]
  /// (as opposed to a mock/fake test implementation).
  static bool isRealClient(SftpClient client) => _liveStates[client] != null;

  // The same client may serve unrelated requests while a batch runs.
  static final _requestTimeoutKey = Object();

  /// Makes the requests of [operation] fail with a [TimeoutException] once the
  /// server has been silent for [timeout].
  ///
  /// Each answer to a request in front starts the time again, as a slow link
  /// can need minutes for the writes that were sent before. The operation
  /// itself and other callers are unrestricted.
  static Future<T> withRequestTimeout<T>(
    Duration timeout,
    Future<T> Function() operation,
  ) =>
      runZoned(operation, zoneValues: {_requestTimeoutKey: timeout});

  /// Like [withRequestTimeout], but gives [operation] on a mock or fake
  /// [client] no more than [timeout], as those know no limits of their own.
  static Future<T> requestWithTimeout<T>(
    SftpClient client,
    Duration timeout,
    Future<T> Function() operation,
  ) {
    if (isRealClient(client)) return withRequestTimeout(timeout, operation);
    return operation().timeout(
      timeout,
      onTimeout: () =>
          throw TimeoutException('SFTP operation timed out', timeout),
    );
  }

  /// Lists [path] and gives up once the server is silent for [pageTimeout], so
  /// large directories over high-RTT links keep making progress while stalled
  /// requests cancel their reply waiters and close any opened directory handle
  /// promptly.
  ///
  /// [stillWanted] is asked at every reply. Once it returns false, the listing
  /// stops, closes the directory and throws a [SftpAbortError].
  static Future<List<SftpName>> listdirWithPageTimeout(
    SftpClient client,
    String path, {
    required Duration pageTimeout,
    bool Function()? stillWanted,
  }) {
    if (!isRealClient(client)) {
      return client.listdir(path).timeout(
            pageTimeout,
            onTimeout: () =>
                throw TimeoutException('SFTP operation timed out', pageTimeout),
          );
    }
    return client._list(path, timeout: pageTimeout, stillWanted: stillWanted);
  }

  /// Returns whether [client] is a real [SftpClient] whose underlying channel
  /// or session has terminated. Returns `false` for mock/fake implementations.
  static bool isClientClosed(SftpClient client) =>
      _liveStates[client]?.isTerminated ?? false;

  /// How long the server has sent nothing to [client], without the time in
  /// which there was nothing to answer. Null for mock/fake implementations.
  static Duration? silenceOf(SftpClient client) =>
      isRealClient(client) ? client._silence.elapsed : null;

  final SSHChannel _channel;

  final SSHPrintHandler? printDebug;

  final SSHPrintHandler? printTrace;

  final SftpServerTraits _server;

  final bool Function()? _transfersLeaveRoom;

  SftpClient(
    this._channel, {
    this.printDebug,
    this.printTrace,
    SftpServerTraits? server,
    bool Function()? transfersLeaveRoom,
    int initialRequestId = 0,
  })  : _requestId = SftpRequestId(initial: initialRequestId),
        _server = server ?? SftpServerTraits(),
        _transfersLeaveRoom = transfersLeaveRoom {
    _liveStates[this] = _terminalState;
    _handshake.future.ignore();
    _channel.stream.listen(
      _handleData,
      onError: (Object error, StackTrace stackTrace) {
        _closeError(error, stackTrace);
      },
      onDone: () {
        _closeError(SftpAbortError('SFTP channel closed'));
      },
    );
    _startHandshake();
  }

  final _buffer = ChunkBuffer();

  final _handshake = Completer<SftpHandsake>();

  final _terminalState = TerminalState();

  final SftpRequestId _requestId;

  final _clock = clock.stopwatch()..start();

  /// When each request with a limit was sent, or the server last answered one
  /// in front of it. File data that waits for its turn is here as well.
  final _movedUpAt = <int, Duration>{};

  /// The order in which the unanswered requests were sent. It is not the order
  /// of their IDs, as file data gets one before it waits for its turn, and IDs
  /// wrap on long-lived connections.
  final _places = <int, int>{};

  var _sent = 0;

  late final _replyWaiters = PendingRequests<int, SftpResponsePacket>(
    terminalState: _terminalState,
  );

  // Somebody often goes on typing right after sending a picture. The small start
  // costs no time, because TCP itself starts with less after a pause.
  late final _uploads = _TransferWindow(
    _clock,
    2 * 1024 * 1024,
    _transfersLeaveRoom,
    small: 64 * 1024,
  );

  late final _downloads =
      _TransferWindow(_clock, 8 * 1024 * 1024, _transfersLeaveRoom);

  Future<void>? _closeFuture;

  final _silence = clock.stopwatch()..start();

  /// Whether the server had answered everything that anyone still waited for
  /// when it last sent something.
  var _idle = true;

  /// The handshake information received from the server.
  Future<SftpHandsake> get handshake => _handshake.future;

  /// Gets the attributes of the file at [path].
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    final reply = followLink ? await _sendStat(path) : await _sendLStat(path);
    if (reply is SftpAttrsPacket) return reply.attrs;
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  /// Sets the attributes of the file at [path].
  Future<void> setStat(String path, SftpFileAttrs attrs) async {
    final reply = await _sendSetStat(path, attrs);
    _requireSftpSuccess(reply);
  }

  /// Opens a file for reading or/and writing.
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    final reply = await _sendOpen(path, mode, SftpFileAttrs());
    if (reply is SftpHandlePacket) return SftpFile(this, reply.handle);
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  /// Creates a new private file. Never follows or replaces an existing entry.
  Future<SftpFile> createPrivateFile(String path) async {
    final reply = await _sendOpen(
      path,
      SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive,
      SftpFileAttrs(mode: const SftpFileMode.value(0x180)),
    );
    if (reply is SftpHandlePacket) return SftpFile(this, reply.handle);
    if (reply is! SftpStatusPacket ||
        reply.code == SftpStatusCode.ok ||
        reply.code == SftpStatusCode.eof) {
      throw SftpError('Unconfirmed exclusive create');
    }
    throw SftpStatusError.fromStatus(reply);
  }

  /// Whether the server advertises OpenSSH's hard-link extension.
  Future<bool> get supportsHardLink async =>
      (await _handshakeWithin(null)).extensions['hardlink@openssh.com'] == '1';

  /// Adds a second name to an existing file, failing if newPath exists.
  Future<void> hardLink(String oldPath, String newPath) async {
    await _checkExtension('hardlink@openssh.com', '1');
    final reply = await _sendExtended(SftpHardLinkRequest(oldPath, newPath));
    _requireSftpSuccess(reply);
  }

  /// Downloads a remote file from [path] into [destination].
  ///
  /// This is a convenience API built on top of [SftpFile.read] and keeps the
  /// existing stream-based APIs fully compatible.
  ///
  /// Returns the total number of bytes written.
  Future<int> download(
    String path,
    StreamSink<List<int>> destination, {
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = _kDownloadChunkSize,
    int maxPendingRequests = _kDownloadMaxPendingRequests,
    bool closeDestination = false,
  }) async {
    final file = await open(path, mode: SftpFileOpenMode.read);
    try {
      return await file.downloadTo(
        destination,
        length: length,
        offset: offset,
        onProgress: onProgress,
        chunkSize: chunkSize,
        maxPendingRequests: maxPendingRequests,
        closeDestination: closeDestination,
      );
    } finally {
      await file.close();
    }
  }

  /// Reads the items of a directory. Returns an [Stream] of [SftpName] chunks.
  /// Use [listdir] instead of this unless the directory contains a large number
  /// of items.
  Stream<List<SftpName>> readdir(String path) async* {
    final dir = await _opendir(path);
    try {
      while (true) {
        final names = await _readdir(dir);
        if (names == null) break;
        yield names;
      }
    } finally {
      await _close(dir);
    }
  }

  /// List the items of a directory. Unlike [readdir] this asks for several
  /// chunks at a time.
  Future<List<SftpName>> listdir(String path) => _list(path);

  /// Remove a file whose name is [filename]. This can only be used to remove
  /// files. Use [rmdir] to remove a directory.
  Future<void> remove(String filename) async {
    final reply = await _sendRemove(filename);
    _requireSftpSuccess(reply);
  }

  /// Makes a directory at the given [path].
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    final reply = await _sendMakeDir(path, attrs ?? SftpFileAttrs());
    _requireSftpSuccess(reply);
  }

  /// Removes a directory whose name is [dirname]. This can only be used to
  /// remove directories. Use [remove] to remove a file.
  /// This will fail if the directory is not empty.
  Future<void> rmdir(String dirname) async {
    final reply = await _sendRemoveDir(dirname);
    _requireSftpSuccess(reply);
  }

  /// Returns the absolute path of [path].
  Future<String> absolute(String path) async {
    final reply = await _sendRealPath(path);
    if (reply is SftpNamePacket) return reply.names.first.filename;
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  /// Renames a file or directory from [oldPath] to [newPath].
  ///
  /// If the server supports the `posix-rename@openssh.com` SFTP extension
  /// (version "1"), this method uses it to perform an atomic rename with
  /// POSIX semantics (replace destination if it exists). Otherwise, it falls
  /// back to the standard SFTP `SSH_FXP_RENAME` request.
  Future<void> rename(String oldPath, String newPath) async {
    // Prefer OpenSSH's posix-rename extension when available.
    final hs = await handshake;
    final extVersion = hs.extensions['posix-rename@openssh.com'];
    if (extVersion != null) {
      try {
        await _checkExtension('posix-rename@openssh.com', '1');
        final payload =
            SftpPosixRenameRequest(oldPath: oldPath, newPath: newPath);
        final reply = await _sendExtended(payload);
        _requireSftpSuccess(reply);
        return;
      } on SftpExtensionError {
        // Fall through to standard rename if extension unsupported/mismatched.
      }
    }

    final reply = await _sendRename(oldPath, newPath);
    _requireSftpSuccess(reply);
  }

  /// Renames a file or directory from [oldPath] to [newPath] using standard
  /// SFTP v3 `SSH_FXP_RENAME` without `posix-rename@openssh.com`.
  ///
  /// Compliant servers refuse to overwrite an existing destination, making
  /// this suitable for atomic create-if-absent publishing from a staged file.
  Future<void> renameNoReplace(String oldPath, String newPath) async {
    final reply = await _sendRename(oldPath, newPath);
    _requireSftpSuccess(reply);
  }

  /// Reads the target of a symbolic link.
  Future<String> readlink(String path) async {
    final reply = await _sendReadLink(path);
    if (reply is SftpNamePacket) return reply.names.first.filename;
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  /// Creates a symbolic link at [targetPath] that points to [linkPath].
  Future<void> link(String linkPath, String targetPath) async {
    final reply = await _sendSymlink(linkPath, targetPath);
    _requireSftpSuccess(reply);
  }

  /// Gets the information about a mounted filesystem. [path] is the pathname of
  /// any file within the mounted filesystem.
  ///
  /// **Note**: This is an extension to the SFTP protocol, supported by most
  /// openssh servers. A [SftpExtensionError] is thrown if the server does not
  /// support this extension.
  ///
  /// See also:
  ///
  /// - [SftpFile.statvfs] which requires an open [SftpFile] instance instead of
  ///   a path.
  Future<SftpStatVfs> statvfs(String path) async {
    await _checkExtension('statvfs@openssh.com', '2');
    final payload = SftpStatVfsRequest(path: path);
    final reply = await _sendExtended(payload);
    if (reply is SftpStatusPacket) throw SftpStatusError.fromStatus(reply);
    if (reply is! SftpExtendedReplyPacket) throw SftpError('Unexpected reply');
    final stat = SftpStatVfsReply.decode(reply.payload);
    return SftpStatVfs.fromReply(stat);
  }

  /// Close the sftp session.
  ///
  /// This also closes the underlying SSH channel that the sftp subsystem runs
  /// on. Without this the channel is leaked: every [SSHClient.sftp] call opens
  /// a fresh session channel, so an application that opens an sftp session per
  /// operation would accumulate open channels on the connection until the
  /// server refuses further `CHANNEL_OPEN`s.
  Future<void> close() => _closeFuture ??= _closeClient();

  Future<void> _closeClient() async {
    _closeError(SftpAbortError('SFTP client closed'));
    await _channel.close();
  }

  /// Terminates this client with [error] (e.g. when the `sftp` subsystem
  /// request is rejected or the channel dies before the subsystem reply).
  @internal
  void failWithError(Object error, [StackTrace? stackTrace]) {
    _closeError(error, stackTrace);
  }

  void _closeError(Object error, [StackTrace? stackTrace]) {
    stackTrace ??= StackTrace.current;
    final didTerminate = _replyWaiters.closeWithError(error, stackTrace);
    if (!didTerminate) return;

    _buffer.clear();
    _places.clear();
    if (!_handshake.isCompleted) {
      _handshake.completeError(_terminalState.error, _terminalState.stackTrace);
    }
  }

  void _startHandshake() {
    _sendPacket(SftpInitPacket(_kVersion));
  }

  /// Open a directory and return the handle.
  Future<Uint8List> _opendir(String path, {Duration? timeout}) async {
    final reply = await _sendOpenDir(path, timeout: timeout);
    if (reply is SftpHandlePacket) return reply.handle;
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  /// Reads the next bunch of entries from the directory. Returns `null` when
  /// there are no more entries.
  Future<List<SftpName>?> _readdir(
    Uint8List handle, {
    Duration? timeout,
    bool Function()? stillWanted,
  }) async {
    var reply = await _sendReadDir(handle, timeout: timeout);
    if (reply is SftpNamePacket && reply.names.isEmpty) {
      // Either the end, or a batch of files that the server left out because it
      // couldn't read them.
      _checkWanted(stillWanted);
      reply = await _sendReadDir(handle, timeout: timeout);
    }
    if (_endsFolder(reply)) return null;
    if (reply is SftpNamePacket) return reply.names;
    if (reply is! SftpStatusPacket) throw SftpError('Unexpected reply');
    throw SftpStatusError.fromStatus(reply);
  }

  Future<void> _close(Uint8List handle, {Duration? timeout}) async {
    final reply = await _sendClose(handle, timeout: timeout);
    _requireSftpSuccess(reply);
  }

  void _sendPacket(SftpPacket packet) {
    _terminalState.throwIfTerminated();
    final data = packet.encode();
    if (data.length > _kMaxPacketLength) {
      final error = SftpError(
        'Outgoing SFTP packet is too large: ${data.length} bytes '
        '(maximum $_kMaxPacketLength bytes)',
      );
      _closeError(error);
      _channel.destroy();
      throw error;
    }
    if (_idle) _silence.reset();
    _idle = false;
    printTrace?.call('-> $_channel: $packet');
    final writer = SSHMessageWriter();
    writer.writeUint32(data.length);
    writer.writeBytes(data);
    if (packet is SftpRequestPacket) _places[packet.requestId] = _sent++;
    _channel.addData(writer.takeBytes());
  }

  Future<SftpResponsePacket> _sendRequest(
    SftpRequestPacket request, {
    Duration? timeout,
  }) async {
    timeout ??= Zone.current[_requestTimeoutKey] as Duration?;
    await _handshakeWithin(timeout);
    final reply = _waitReply(request.requestId);
    _sendOrFail(request);
    if (timeout == null) {
      return await reply;
    }
    return await _replyWithin(timeout, request.requestId, reply);
  }

  void _sendOrFail(SftpRequestPacket request) {
    try {
      _sendPacket(request);
    } catch (error, stackTrace) {
      _replyWaiters.fail(request.requestId, error, stackTrace);
      _closeError(error, stackTrace);
    }
  }

  /// Sends the [request] for [transfer] when it is its turn.
  ///
  /// The limit on its reply already runs while it waits, and goes on for the
  /// rest of a request that is cut. It is in the queue once this returns, so that
  /// the rest follows its first piece.
  Future<SftpResponsePacket> _sendInTurn(
    _Transfer transfer,
    _TransferWindow window,
    Duration? timeout,
    SftpRequestPacket Function() request,
  ) async {
    transfer.file._mustNotBeClosed();
    final id = transfer.id;
    final reply = _waitReply(id);
    if (timeout != null) {
      // Adding a request can immediately cut it into several pieces.
      // Start its clock first so even those pieces inherit its progress.
      transfer._timeout = timeout;
      _movedUpAt[id] = _movedUpAt[transfer.restOf] ?? _clock.elapsed;
    }
    window.add(transfer, () => _sendOrFail(request()));
    try {
      final answer =
          await (timeout == null ? reply : _replyWithin(timeout, id, reply));
      // A read can bring less than it asked for, or only the end of the file.
      final moved = identical(window, _uploads)
          ? transfer.bytes
          : answer is SftpDataPacket
              ? answer.data.length
              : 0;
      // A piece larger than requested could skip the next piece and its
      // error while still fitting in the original read.
      if (moved > transfer.bytes) {
        Error.throwWithStackTrace(
          SftpError(
            'Received $moved bytes for a ${transfer.bytes}-byte read',
          ),
          StackTrace.current,
        );
      }
      window.answered(transfer, moved);
      return answer;
    } finally {
      window.remove(transfer);
      _forget(id);
    }
  }

  /// Ends the reads and writes of a closed [file] that still wait for their
  /// turn, as the server may give its handle to another file.
  ///
  /// Once the server [confirmed] that the file is closed, those without an
  /// answer end as well. They would take up room for good.
  void _endTransfers(SftpFile file, {required bool confirmed}) {
    for (final window in [_uploads, _downloads]) {
      for (final transfer in [
        ...window.dropWaiting(file),
        if (confirmed) ...window.underWay(file),
      ]) {
        _replyWaiters.fail(transfer.id, SftpError('File is closed'));
      }
    }
  }

  /// Waits for the handshake, for as long as a request may take.
  Future<SftpHandsake> _handshakeWithin(Duration? timeout) {
    timeout ??= Zone.current[_requestTimeoutKey] as Duration?;
    if (timeout == null) return handshake;
    return handshake.timeout(
      timeout,
      onTimeout: () =>
          throw TimeoutException('SFTP operation timed out', timeout),
    );
  }

  /// Waits for the [reply] to request [id], for up to [limit] after it was
  /// sent or the server last answered a request in front of it.
  ///
  /// Answers to later requests don't count, so a server that forgets this one
  /// can't make it wait forever.
  Future<SftpResponsePacket> _replyWithin(
    Duration limit,
    int id,
    Future<SftpResponsePacket> reply,
  ) async {
    _movedUpAt[id] ??= _clock.elapsed;
    try {
      while (true) {
        // A listing that is done forgets the requests it still waited for.
        final movedUpAt = _movedUpAt[id];
        final left = movedUpAt == null
            ? Duration.zero
            : limit - (_clock.elapsed - movedUpAt);
        if (left <= Duration.zero) {
          throw TimeoutException('SFTP operation timed out', limit);
        }
        final answer = await reply
            .then<SftpResponsePacket?>((answer) => answer)
            .timeout(left, onTimeout: () => null);
        if (answer != null) return answer;
      }
    } finally {
      _forget(id);
    }
  }

  /// Stops waiting for the reply to request [id].
  void _forget(int id) {
    _movedUpAt.remove(id);
    _places.remove(id);
    _replyWaiters.cancel(id);
  }

  Future<SftpResponsePacket> _sendOpen(
    String path,
    SftpFileOpenMode mode,
    SftpFileAttrs attrs,
  ) async {
    final request = SftpOpenPacket(_requestId.next, path, mode.flag, attrs);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendClose(
    Uint8List handle, {
    Duration? timeout,
  }) async {
    final request = SftpClosePacket(_requestId.next, handle);
    return await _sendRequest(request, timeout: timeout);
  }

  /// Sends a read or write of [length] bytes, in pieces if [window] asks for
  /// less.
  ///
  /// The result has the answer to each piece by its offset. It grows until the
  /// last of them is there.
  Map<int, Future<SftpResponsePacket>> _sendPieces(
    _TransferWindow window,
    SftpFile file,
    int offset,
    int length,
    Duration? timeout,
    SftpRequestPacket Function(int id, int offset, int length) request,
  ) {
    final zone = Zone.current;
    // A synchronous cut can add the rest before the first piece. Keep
    // replies in file order even then, so the earliest refusal wins.
    final pieces = SplayTreeMap<int, Future<SftpResponsePacket>>();
    void send(int offset, int length, {int? restOf}) {
      final id = _requestId.next;
      final transfer = _Transfer(
        id,
        file,
        length,
        (bytes) => zone.run(
          () => send(offset + bytes, length - bytes, restOf: id),
        ),
        restOf: restOf,
      );
      pieces[offset] = _sendInTurn(
        transfer,
        window,
        timeout,
        () => request(id, offset, transfer.bytes),
      )..ignore();
    }

    send(offset, length);
    return pieces;
  }

  Future<SftpResponsePacket> _sendRead(
    SftpFile file,
    int offset,
    int length,
  ) async {
    final timeout = Zone.current[_requestTimeoutKey] as Duration?;
    await _handshakeWithin(timeout);
    final pieces = _sendPieces(
      _downloads,
      file,
      offset,
      length,
      timeout,
      (id, offset, length) => SftpReadPacket(
        requestId: id,
        handle: file._handle,
        offset: offset,
        length: length,
      ),
    );
    final data = BytesBuilder(copy: false);
    SftpResponsePacket reply;
    do {
      reply = await pieces[offset + data.length]!;
      if (reply is! SftpDataPacket || reply.data.isEmpty) {
        final isEnd =
            reply is SftpStatusPacket && reply.code == SftpStatusCode.eof;
        if (data.isEmpty || !isEnd) return reply;
        break;
      }
      data.add(reply.data);
      file._moved += reply.data.length;
      // The caller asks again for what a short answer leaves out.
    } while (pieces.containsKey(offset + data.length));
    return SftpDataPacket(reply.requestId, data.takeBytes());
  }

  Future<SftpResponsePacket> _sendWrite(
    SftpFile file,
    int offset,
    Uint8List data,
  ) async {
    final timeout = Zone.current[_requestTimeoutKey] as Duration?;
    await _handshakeWithin(timeout);
    final pieces = _sendPieces(
      _uploads,
      file,
      offset,
      data.length,
      timeout,
      (id, at, length) => SftpWritePacket(
        requestId: id,
        handle: file._handle,
        offset: at,
        data: Uint8List.sublistView(data, at - offset, at - offset + length),
      ),
    );
    final replies = <SftpResponsePacket>[];
    // None may be under way any more when an error is reported.
    for (var i = 0; i < pieces.length; i++) {
      await pieces.values.elementAt(i).then<void>(replies.add, onError: (_) {});
    }
    for (final reply in replies) {
      if (reply is! SftpStatusPacket || reply.code != SftpStatusCode.ok) {
        return reply;
      }
    }
    // A refusal says more than that another piece got no answer.
    await Future.wait(pieces.values);
    file._moved += data.length;
    return replies.last;
  }

  Future<SftpResponsePacket> _sendLStat(String path) async {
    final request = SftpLStatPacket(_requestId.next, path);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendFStat(Uint8List handle) async {
    final request = SftpFStatPacket(_requestId.next, handle);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendSetStat(
    String path,
    SftpFileAttrs attrs,
  ) async {
    final request = SftpSetStatPacket(_requestId.next, path, attrs);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendFSetStat(
    Uint8List handle,
    SftpFileAttrs attrs,
  ) async {
    final request = SftpFSetStatPacket(_requestId.next, handle, attrs);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendOpenDir(
    String path, {
    Duration? timeout,
  }) async {
    final request = SftpOpenDirPacket(_requestId.next, path);
    return await _sendRequest(request, timeout: timeout);
  }

  Future<SftpResponsePacket> _sendReadDir(
    Uint8List handle, {
    Duration? timeout,
  }) async {
    final request = SftpReadDirPacket(_requestId.next, handle);
    return await _sendRequest(request, timeout: timeout);
  }

  Future<SftpResponsePacket> _sendRemove(String filename) async {
    final request = SftpRemovePacket(_requestId.next, filename);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendMakeDir(
    String path,
    SftpFileAttrs attrs,
  ) async {
    final request = SftpMkdirPacket(_requestId.next, path, attrs);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendRemoveDir(String path) async {
    final request = SftpRmdirPacket(_requestId.next, path);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendRealPath(String path) async {
    final request = SftpRealpathPacket(_requestId.next, path);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendStat(String path) async {
    final request = SftpStatPacket(_requestId.next, path);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendRename(
    String oldPath,
    String newPath,
  ) async {
    final request = SftpRenamePacket(_requestId.next, oldPath, newPath);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendReadLink(String path) async {
    final request = SftpReadlinkPacket(_requestId.next, path);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendSymlink(
    String linkPath,
    String targetPath,
  ) async {
    final request = SftpSymlinkPacket(_requestId.next, linkPath, targetPath);
    return await _sendRequest(request);
  }

  Future<SftpResponsePacket> _sendExtended(SftpExtendedRequest payload) async {
    final request = SftpExtendedPacket(_requestId.next, payload.encode());
    return await _sendRequest(request);
  }

  bool _dispatchReply(SftpResponsePacket packet) {
    final place = _places[packet.requestId];
    // Nobody waits for it any more, or it was not even sent.
    if (place == null) return false;
    final now = _clock.elapsed;
    _movedUpAt.updateAll((id, at) => (_places[id] ?? 0) > place ? now : at);
    for (final window in [_uploads, _downloads]) {
      // What waits for room moves up with the data under way.
      if ((_places[window.newestId] ?? -1) < place) continue;
      for (final id in window.waitingIds) {
        if (_movedUpAt.containsKey(id)) _movedUpAt[id] = now;
      }
    }
    _places.remove(packet.requestId);
    return _replyWaiters.complete(packet.requestId, packet);
  }

  Future<SftpResponsePacket> _waitReply(int requestId) {
    return _replyWaiters.wait(requestId);
  }

  Future<void> _checkExtension(String name, String version) async {
    final handshake = await _handshakeWithin(null);
    final extensionVersion = handshake.extensions[name];
    if (extensionVersion == null) {
      throw SftpExtensionUnsupportedError(name);
    }
    if (extensionVersion != version) {
      throw SftpExtensionVersionMismatchError(name, extensionVersion);
    }
  }

  void _handleData(SSHChannelData data) {
    if (_terminalState.isTerminated) return;
    _silence.reset();
    try {
      _buffer.add(data.bytes);
      _handlePackets();
    } catch (error, stackTrace) {
      _closeError(error, stackTrace);
    }
  }

  void _handlePackets() {
    const lengthHeader = 4; // 4 bytes packet length header
    while (_buffer.length >= lengthHeader) {
      final length = _buffer.byteData.getUint32(0);
      if (length > _kMaxPacketLength) {
        _closeError(
          SftpError(
            'Incoming SFTP packet is too large: $length bytes '
            '(maximum $_kMaxPacketLength bytes)',
          ),
        );
        _channel.destroy();
        return;
      }
      if (_buffer.length < lengthHeader + length) break;
      final packet = _buffer.consume(lengthHeader + length);
      final payload = Uint8List.sublistView(packet, lengthHeader);
      _handlePacket(payload);
      _idle = _replyWaiters.isEmpty;
    }
  }

  void _handlePacket(Uint8List payload) {
    final type = payload[0];
    switch (type) {
      case SftpVersionPacket.packetType:
        return _handleVersionPacket(payload);
      case SftpStatusPacket.packetType:
        return _handleStatusPacket(payload);
      case SftpHandlePacket.packetType:
        return _handleHandlePacket(payload);
      case SftpDataPacket.packetType:
        return _handleDataPacket(payload);
      case SftpNamePacket.packetType:
        return _handleNamePacket(payload);
      case SftpAttrsPacket.packetType:
        return _handleAttrsPacket(payload);
      case SftpExtendedReplyPacket.packetType:
        return _handleExtendedReplyPacket(payload);
      default:
        printDebug?.call('SftpClient._handlePacket: unknown packet: $type');
    }
  }

  void _handleVersionPacket(Uint8List payload) {
    if (_handshake.isCompleted) {
      _closeError(SftpError('Unexpected version packet'));
      return;
    }

    final packet = SftpVersionPacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');

    if (packet.version == _kVersion) {
      final handshake = SftpHandsake(packet.version, packet.extensions);
      return _handshake.complete(handshake);
    }

    _closeError(SftpError('Version mismatch: ${packet.version}'));
  }

  void _handleStatusPacket(Uint8List payload) {
    final packet = SftpStatusPacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');
    _dispatchReply(packet);
  }

  void _handleHandlePacket(Uint8List payload) {
    final packet = SftpHandlePacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');
    if (!_dispatchReply(packet) && !_terminalState.isTerminated) {
      _close(packet.handle, timeout: const Duration(seconds: 5)).ignore();
    }
  }

  void _handleNamePacket(Uint8List payload) {
    final packet = SftpNamePacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');
    _dispatchReply(packet);
  }

  void _handleDataPacket(Uint8List payload) {
    final packet = SftpDataPacket.decode(payload);
    printTrace?.call('<- $_channel: len=${packet.data.length}');
    _dispatchReply(packet);
  }

  void _handleAttrsPacket(Uint8List payload) {
    final packet = SftpAttrsPacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');
    _dispatchReply(packet);
  }

  void _handleExtendedReplyPacket(Uint8List payload) {
    final packet = SftpExtendedReplyPacket.decode(payload);
    printTrace?.call('<- $_channel: $packet');
    _dispatchReply(packet);
  }
}

/// Lifecycle state helpers on [SftpClient] that do not break external
/// `implements SftpClient` mocks/fakes.
extension SftpClientLifecycle on SftpClient {
  /// Whether this SFTP client's channel or session has terminated.
  bool get isClosed => SftpClient.isClientClosed(this);
}
