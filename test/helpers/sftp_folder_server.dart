// ignore_for_file: public_member_api_docs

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
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

/// How a server treats READDIR requests. All but [good] get something wrong.
enum SftpServerHabit {
  good,

  /// Fails the requests behind the one that got the end of the folder.
  closesAtEnd,

  /// Never answers the requests behind the one that got the end.
  dropsAtEnd,

  /// Marks the end with a reply that has no names.
  emptyAtEnd,

  /// Gives a request that arrives while another one is open the end of the
  /// folder, but only every second time.
  endsWhenBusy,

  /// Fails a request that arrives while another one is open.
  refuses,

  /// Never answers a request that arrives while another one is open.
  drops,

  /// As [drops], but fails the first of them.
  failsOneAndDrops,

  /// Gives requests that are open together the same part of the folder.
  repeats,

  /// Leaves out the files it can't read, so that one batch is empty.
  emptyBatch,

  /// As [emptyBatch], but fails after it.
  failsBehindEmptyBatch,

  /// As [drops], and answers nothing else after that either.
  hangs,

  /// As [dropsAtEnd], and answers nothing else after that either.
  hangsAtEnd,

  /// Starts over at the end of the folder.
  startsOver,

  failsHalfway,
  diesHalfway,
}

String sftpFileName(int i) => 'file-$i.txt';

/// A folder of [count] files as OpenSSH lists it.
List<List<int>> sftpFolder(int count) => [
  utf8.encode('.'),
  utf8.encode('..'),
  for (var i = 0; i < count; i++) utf8.encode(sftpFileName(i)),
];

/// An SFTP server that holds one folder and answers after [roundTrip].
class SftpFolderServer {
  SftpFolderServer(
    this.names, {
    this.habit = SftpServerHabit.good,
    int Function()? pageSize,
    this.detour,
    this.pageCost = Duration.zero,
    this.hardLinkStatus,
    this.dropHardLink = false,
    this.dropWrites = false,
    SftpServerTraits? connection,
  }) : pageSize = pageSize ?? (() => 100) {
    _channel = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 32768,
      localInitialWindowSize: 1 << 21,
      remoteId: 2,
      remoteInitialWindowSize: 1 << 21,
      remoteMaximumPacketSize: 32768,
      sendMessage: (message) {
        if (message is! SSH_Message_Channel_Data) return;
        final reader = SSHMessageReader(message.data);
        while (!reader.isDone) {
          _handle(reader.readBytes(reader.readUint32()));
        }
      },
    );
    sftp = SftpClient(
      _channel.channel,
      server: connection ?? SftpServerTraits(ping: ping),
    );
  }

  /// How the SSH server answers while the SFTP server hangs.
  static Future<void> answerPing() => Future.delayed(roundTrip);

  static const roundTrip = Duration(milliseconds: 100);

  final List<List<int>> names;
  final int Function() pageSize;
  SftpServerHabit habit;
  int emptyBatch = 1;

  /// Extra time for a reply, so that others overtake it.
  Duration Function()? detour;

  /// How long one page keeps the link busy.
  final Duration pageCost;
  final int? hardLinkStatus;
  final bool dropHardLink;
  final bool dropWrites;

  late final SSHChannelController _channel;
  late final SftpClient sftp;

  /// Whether replies get lost on their way.
  bool linkLost = false;

  Future<void> ping() =>
      answerPing().then((_) => linkLost ? Completer<void>().future : null);

  int opened = 0;
  final closed = <int>[];
  final requestIds = <int>[];
  int readdirs = 0;
  int removes = 0;

  /// The packet that answers a request to remove a file.
  Uint8List removeReply = nonsense.first;

  /// Packets that make the client end its session.
  static final nonsense = [Uint8List(0), SftpVersionPacket(3).encode()];
  int mostAtOnce = 0;
  DateTime? lastReadReply;

  final _positions = <int, int>{};
  final _open = <int, int>{};
  bool _hung = false;
  DateTime _linkFree = DateTime(0);

  void _handle(Uint8List payload) {
    switch (payload[0]) {
      case SftpInitPacket.packetType:
        _send(
          SftpVersionPacket(3, {
            if (hardLinkStatus != null || dropHardLink)
              'hardlink@openssh.com': '1',
          }).encode(),
        );
      case SftpWritePacket.packetType:
        final reader = SSHMessageReader(payload)..readUint8();
        final id = reader.readUint32();
        requestIds.add(id);
        if (!dropWrites) _send(_status(id, SftpStatusCode.ok));
      case SftpExtendedPacket.packetType:
        final packet = SftpExtendedPacket.decode(payload);
        final reader = SSHMessageReader(packet.payload);
        expect(reader.readUtf8(), 'hardlink@openssh.com');
        expect(reader.readUtf8(), '/tmp/stage');
        expect(reader.readUtf8(), '/tmp/final');
        requestIds.add(packet.requestId);
        if (!dropHardLink) _send(_status(packet.requestId, hardLinkStatus!));
      case SftpOpenDirPacket.packetType:
        opened++;
        _positions[opened] = 0;
        _open[opened] = 0;
        final id = SftpOpenDirPacket.decode(payload).requestId;
        _send(SftpHandlePacket(id, Uint8List.fromList([opened])).encode());
      case SftpClosePacket.packetType:
        final request = SftpClosePacket.decode(payload);
        closed.add(request.handle.single);
        _send(_status(request.requestId, SftpStatusCode.ok));
      case SftpRemovePacket.packetType:
        removes++;
        _send(removeReply);
      case SftpRealpathPacket.packetType:
        final id = SftpRealpathPacket.decode(payload).requestId;
        requestIds.add(id);
        if (_hung) return;
        _send(_page(id, [utf8.encode('/')]));
      case SftpReadDirPacket.packetType:
        final request = SftpReadDirPacket.decode(payload);
        requestIds.add(request.requestId);
        readdirs++;
        _readdir(request.requestId, request.handle.single);
      default:
        fail('unexpected request ${payload[0]}');
    }
  }

  void _readdir(int id, int handle) {
    final others = _open[handle]!;
    mostAtOnce = max(mostAtOnce, others + 1);
    final at = _positions[handle]!;
    final halfway = at >= names.length ~/ 2;
    if (habit == SftpServerHabit.diesHalfway && halfway) {
      _hung = true;
      return;
    }
    if ((habit == SftpServerHabit.drops || habit == SftpServerHabit.hangs) &&
        others > 0) {
      _hung = habit == SftpServerHabit.hangs;
      return;
    }
    if ((habit == SftpServerHabit.dropsAtEnd ||
            habit == SftpServerHabit.hangsAtEnd) &&
        at > names.length) {
      _hung = habit == SftpServerHabit.hangsAtEnd;
      return;
    }
    final failsOne = habit == SftpServerHabit.failsOneAndDrops && others == 1;
    if (habit == SftpServerHabit.failsOneAndDrops && others > 1) return;
    _open[handle] = others + 1;
    final Uint8List reply;
    var cost = Duration.zero;
    if (failsOne ||
        habit == SftpServerHabit.refuses && others > 0 ||
        habit == SftpServerHabit.failsHalfway && halfway ||
        habit == SftpServerHabit.closesAtEnd && at > names.length ||
        habit == SftpServerHabit.failsBehindEmptyBatch &&
            at > emptyBatch * 100) {
      reply = _status(id, SftpStatusCode.failure);
    } else if (habit == SftpServerHabit.endsWhenBusy && others.isOdd) {
      reply = _status(id, SftpStatusCode.eof);
    } else if ((habit == SftpServerHabit.emptyBatch ||
            habit == SftpServerHabit.failsBehindEmptyBatch) &&
        at == emptyBatch * 100) {
      _positions[handle] = at + 100;
      reply = _page(id, const []);
    } else if (at >= names.length && habit != SftpServerHabit.startsOver) {
      _positions[handle] = names.length + 1;
      reply = habit == SftpServerHabit.emptyAtEnd
          ? _page(id, const [])
          : _status(id, SftpStatusCode.eof);
    } else {
      final from = at % names.length;
      final to = min(names.length, from + pageSize());
      if (habit != SftpServerHabit.repeats || others == 0) {
        _positions[handle] = to;
      }
      reply = _page(id, names.sublist(from, to));
      cost = pageCost;
    }
    _send(reply, detour?.call() ?? Duration.zero, cost, () {
      _open[handle] = _open[handle]! - 1;
      lastReadReply = clock.now();
    });
  }

  void _send(
    Uint8List payload, [
    Duration extra = Duration.zero,
    Duration cost = Duration.zero,
    void Function()? arrived,
  ]) {
    final now = clock.now();
    var arrival = now.add(roundTrip + extra);
    if (pageCost > Duration.zero) {
      if (_linkFree.isAfter(arrival)) arrival = _linkFree;
      _linkFree = arrival = arrival.add(cost);
    }
    Timer(arrival.difference(now), () {
      if (linkLost) return;
      arrived?.call();
      final writer = SSHMessageWriter()
        ..writeUint32(payload.length)
        ..writeBytes(payload);
      _channel.handleMessage(
        SSH_Message_Channel_Data(recipientChannel: 1, data: writer.takeBytes()),
      );
    });
  }

  Uint8List _status(int id, int code) =>
      SftpStatusPacket(requestId: id, code: code, message: 'status').encode();

  /// Written by hand because [SftpName] can't hold names that aren't UTF-8.
  Uint8List _page(int id, List<List<int>> names) {
    final writer = SSHMessageWriter()
      ..writeUint8(SftpNamePacket.packetType)
      ..writeUint32(id)
      ..writeUint32(names.length);
    for (final name in names) {
      final bytes = Uint8List.fromList(name);
      writer
        ..writeString(bytes)
        ..writeString(bytes);
      SftpFileAttrs(size: 1).writeTo(writer);
    }
    return writer.takeBytes();
  }

  /// Checks that every handle is closed and that no request still waits.
  void expectNothingLeft(FakeAsync async) {
    async.elapse(const Duration(minutes: 1));
    expect(closed..sort(), [for (var i = 1; i <= opened; i++) i]);
    // The client closes a handle that it didn't ask for. A request that still
    // waited would take it instead.
    closed.clear();
    for (final id in requestIds) {
      _send(SftpHandlePacket(id, Uint8List.fromList([99])).encode());
    }
    async.elapse(roundTrip * 2);
    expect(closed, List.filled(requestIds.length, 99));
    closed.clear();
    opened = 0;
    requestIds.clear();
  }
}
