import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/utils/chunk_buffer.dart';

import 'distant_sftp.dart';

/// A real [SftpClient] whose server is at the other end of a slow link.
///
/// Every byte takes its turn on the link, and the server carries out one
/// request after the other, as OpenSSH does. A request can so wait long after
/// it was sent for the files in front of it. The files are on [disk].
class SlowSftpServer {
  /// Connects a client over a link with [bytesPerSecond] each way.
  SlowSftpServer(
    this.disk, {
    required int bytesPerSecond,
    this.delay = const Duration(milliseconds: 25),
    bool Function()? transfersLeaveRoom,
    int initialRequestId = 0,
  }) {
    _up = _SlowLink(bytesPerSecond);
    _down = _SlowLink(bytesPerSecond);
    _channel = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: _packetSize,
      localInitialWindowSize: 1 << 30,
      remoteId: 2,
      remoteInitialWindowSize: 1 << 30,
      remoteMaximumPacketSize: _packetSize,
      sendMessage: (message) {
        if (message is! SSH_Message_Channel_Data) return;
        _up.send(message.data, delay, _receive);
      },
    );
    client = SftpClient(
      _channel.channel,
      transfersLeaveRoom: transfersLeaveRoom,
      initialRequestId: initialRequestId,
    );
  }

  static const _packetSize = 32768;

  /// What the server works on.
  final DistantSftpClient disk;

  /// The client that sends its requests over the link.
  late final SftpClient client;

  /// How long bytes travel each way. It can only grow.
  Duration delay;

  /// Whether the server has stopped and does nothing any more.
  bool silent = false;

  /// Ends an outage: the server only gets on with its work after this.
  Future<void>? outage;

  /// Answers a read in place of [disk].
  SftpPacket Function(SftpReadPacket request)? answersRead;

  /// Answers a write in place of [disk], or returns null to leave it to that.
  SftpPacket? Function(SftpWritePacket request)? answersWrite;

  /// How long the server works on each read and write, one after the other.
  Duration? worksFor;

  /// How long an answer is held back, for a server that mixes up their order.
  Duration Function()? holdsBack;

  /// Whether the reply to a request that was carried out gets lost.
  bool Function(int packetType)? forgets;

  /// The link carries only [bytesPerSecond] each way from now on.
  void slowDown(int bytesPerSecond) {
    _up.bytesPerSecond = bytesPerSecond;
    _down.bytesPerSecond = bytesPerSecond;
  }

  /// What is sent from now on, either way, waits for [time] longer.
  void standStill(Duration time) {
    _up.standStill(time);
    _down.standStill(time);
  }

  /// Sends a success for request [id], whether it has arrived or not.
  void confirm(int id) => _reply(_status(id, SftpStatusCode.ok));

  /// When the client last heard from the server.
  DateTime? lastReply;

  late final _SlowLink _up;
  late final _SlowLink _down;
  late final SSHChannelController _channel;
  final _received = ChunkBuffer();
  final _files = <String, SftpFile>{};
  final _names = <String, List<SftpName>>{};
  var _opened = 0;
  Future<void> _turn = Future.value();

  void _receive(Uint8List bytes) {
    _received.add(bytes);
    while (_received.length >= 4) {
      final length = ByteData.sublistView(_received.view(0, 4)).getUint32(0);
      if (_received.length < 4 + length) return;
      _received.consume(4);
      final packet = Uint8List.fromList(_received.consume(length));
      _turn = _turn.then((_) => _carryOut(packet));
    }
  }

  Future<void> _carryOut(Uint8List packet) async {
    await outage;
    if (silent) return;
    if (packet[0] == SftpInitPacket.packetType) {
      return _reply(
        SftpVersionPacket(3, {
          'hardlink@openssh.com': '1',
          'posix-rename@openssh.com': '1',
        }),
      );
    }
    final reader = SSHMessageReader(packet)..readUint8();
    final id = reader.readUint32();
    if (packet[0]
        case SftpReadPacket.packetType || SftpWritePacket.packetType) {
      if (worksFor case final time?) await Future<void>.delayed(time);
    }
    SftpPacket reply;
    try {
      reply =
          await _answer(id, packet, reader) ?? _status(id, SftpStatusCode.ok);
    } on SftpStatusError catch (error) {
      reply = _status(id, error.code);
    }
    if (forgets?.call(packet[0]) ?? false) return;
    if (holdsBack case final time?) {
      Timer(time(), () => _reply(reply));
    } else {
      _reply(reply);
    }
  }

  /// Carries out a request. Null stands for success without a result.
  Future<SftpPacket?> _answer(
    int id,
    Uint8List packet,
    SSHMessageReader reader,
  ) async {
    switch (packet[0]) {
      case SftpOpenPacket.packetType:
        final request = SftpOpenPacket.decode(packet);
        final file = await disk.open(
          request.path,
          mode:
              [
                    SftpFileOpenMode.write,
                    SftpFileOpenMode.create,
                    SftpFileOpenMode.truncate,
                    SftpFileOpenMode.exclusive,
                  ]
                  .where((mode) => request.flags & mode.flag != 0)
                  .fold(SftpFileOpenMode.read, (all, mode) => all | mode),
        );
        if (request.attrs.mode case final mode?) {
          disk.host.modes[request.path] = mode.value;
        }
        final handle = '${++_opened}';
        _files[handle] = file;
        return SftpHandlePacket(id, utf8.encode(handle));
      case SftpReadPacket.packetType:
        final request = SftpReadPacket.decode(packet);
        if (answersRead case final answer?) return answer(request);
        final bytes = await _file(request.handle)
            .readBytes(length: request.length, offset: request.offset);
        return bytes.isEmpty
            ? _status(id, SftpStatusCode.eof)
            : SftpDataPacket(id, bytes);
      case SftpWritePacket.packetType:
        final request = SftpWritePacket.decode(packet);
        if (answersWrite?.call(request) case final answer?) return answer;
        await _file(request.handle)
            .writeBytes(request.data, offset: request.offset);
      case SftpClosePacket.packetType:
        final handle = reader.readString();
        if (_names.remove(utf8.decode(handle)) != null) return null;
        await _file(handle).close();
      case SftpFStatPacket.packetType:
        return _attrs(id, await _file(reader.readString()).stat());
      case SftpFSetStatPacket.packetType:
        final request = SftpFSetStatPacket.decode(packet);
        await _file(request.handle).setStat(request.attributes);
      case SftpStatPacket.packetType:
        return _attrs(id, await disk.stat(reader.readUtf8()));
      case SftpLStatPacket.packetType:
        return _attrs(
          id,
          await disk.stat(reader.readUtf8(), followLink: false),
        );
      case SftpSetStatPacket.packetType:
        final request = SftpSetStatPacket.decode(packet);
        await disk.setStat(request.path, request.attributes);
      case SftpRemovePacket.packetType:
        await disk.remove(reader.readUtf8());
      case SftpMkdirPacket.packetType:
        await disk.mkdir(reader.readUtf8());
      case SftpRmdirPacket.packetType:
        await disk.rmdir(reader.readUtf8());
      case SftpRenamePacket.packetType:
        await disk.renameNoReplace(reader.readUtf8(), reader.readUtf8());
      case SftpOpenDirPacket.packetType:
        final names = await disk.host.listdir(reader.readUtf8());
        final handle = '${++_opened}';
        _names[handle] = names;
        return SftpHandlePacket(id, utf8.encode(handle));
      case SftpReadDirPacket.packetType:
        final names = _names[utf8.decode(reader.readString())]!;
        if (names.isEmpty) return _status(id, SftpStatusCode.eof);
        final page = names.take(100).toList();
        names.removeRange(0, page.length);
        return SftpNamePacket(id, page);
      case SftpRealpathPacket.packetType:
        final path = await disk.absolute(reader.readUtf8());
        return SftpNamePacket(id, [
          SftpName(filename: path, longname: path, attr: SftpFileAttrs()),
        ]);
      case SftpExtendedPacket.packetType:
        final carryOut = switch (reader.readUtf8()) {
          'hardlink@openssh.com' => disk.hardLink,
          'posix-rename@openssh.com' => disk.rename,
          final name => throw StateError('unexpected extension $name'),
        };
        await carryOut(reader.readUtf8(), reader.readUtf8());
      default:
        throw StateError('unexpected request ${packet[0]}');
    }
    return null;
  }

  SftpFile _file(Uint8List handle) => _files[utf8.decode(handle)]!;

  // Owner and group only travel together.
  SftpAttrsPacket _attrs(int id, SftpFileAttrs attrs) => SftpAttrsPacket(
    id,
    SftpFileAttrs(
      size: attrs.size,
      mode: attrs.mode,
      userID: attrs.userID,
      groupID: attrs.groupID ?? attrs.userID,
      accessTime: attrs.accessTime,
      modifyTime: attrs.modifyTime,
    ),
  );

  SftpStatusPacket _status(int id, int code) =>
      SftpStatusPacket(requestId: id, code: code, message: 'status');

  void _reply(SftpPacket reply) {
    final payload = reply.encode();
    final writer = SSHMessageWriter()
      ..writeUint32(payload.length)
      ..writeBytes(payload);
    final bytes = writer.takeBytes();
    for (var at = 0; at < bytes.length; at += _packetSize) {
      final end = min(at + _packetSize, bytes.length);
      _down.send(Uint8List.sublistView(bytes, at, end), delay, (part) {
        lastReply = clock.now();
        _channel.handleMessage(
          SSH_Message_Channel_Data(recipientChannel: 1, data: part),
        );
      });
    }
  }
}

/// One way of a link: bytes leave one after the other, then travel.
class _SlowLink {
  _SlowLink(this.bytesPerSecond);

  int bytesPerSecond;
  DateTime _free = DateTime(0);

  void standStill(Duration time) {
    final now = clock.now();
    _free = (_free.isBefore(now) ? now : _free).add(time);
  }

  void send(
    Uint8List bytes,
    Duration delay,
    void Function(Uint8List bytes) arrive,
  ) {
    final now = clock.now();
    if (_free.isBefore(now)) _free = now;
    final seconds = bytes.length / bytesPerSecond;
    _free = _free.add(Duration(microseconds: (seconds * 1000000).round()));
    Timer(_free.add(delay).difference(now), () => arrive(bytes));
  }
}
