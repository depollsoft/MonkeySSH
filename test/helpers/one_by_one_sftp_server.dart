import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/utils/chunk_buffer.dart';

/// A real [SftpClient] whose server answers one request after the other, as
/// OpenSSH does, and takes [pace] for each write.
class OneByOneSftpServer {
  /// Connects [client] to a server that is as slow as [pace].
  OneByOneSftpServer({this.pace = Duration.zero}) {
    _channel = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 32768,
      localInitialWindowSize: 1 << 30,
      remoteId: 2,
      remoteInitialWindowSize: 1 << 30,
      remoteMaximumPacketSize: 1 << 20,
      sendMessage: (message) {
        if (message is SSH_Message_Channel_Data) _receive(message.data);
        if (message is SSH_Message_Channel_Close) receivedClose = true;
      },
    );
    client = SftpClient(_channel.channel);
  }

  /// How long a write takes.
  final Duration pace;

  /// The client that this server answers.
  late final SftpClient client;

  /// Ends the server's output during negotiation without closing its input.
  bool eofOnInit = false;

  /// Whether the client closed the underlying SSH channel.
  bool receivedClose = false;

  /// Bytes written so far.
  int written = 0;

  /// Everything asked so far.
  int requests = 0;

  /// Paths looked up so far.
  int lookups = 0;

  /// Whether the server never answers when a path is looked up.
  bool forgetsLookups = false;

  /// Whether the server never answers when the home folder is looked up.
  bool forgetsHome = false;

  /// Whether the server never answers when a folder is opened.
  bool forgetsFolders = false;

  /// Whether the server gets stuck when a folder is opened.
  bool hangsOnFolders = false;

  /// The time that each byte of a reply takes. Null sends replies whole.
  Duration? timePerByte;

  late final SSHChannelController _channel;
  final _received = ChunkBuffer();
  final _held = <Uint8List>[];
  DateTime _free = DateTime(0);
  bool _hangs = false;

  /// Answers nothing until [resume].
  void hang() => _hangs = true;

  /// Catches up with everything that was asked meanwhile.
  void resume() {
    _hangs = false;
    _held
      ..forEach(_send)
      ..clear();
  }

  void _receive(Uint8List bytes) {
    _received.add(bytes);
    while (_received.length >= 4) {
      final length = ByteData.sublistView(_received.view(0, 4)).getUint32(0);
      if (_received.length < 4 + length) return;
      _received.consume(4);
      final request = Uint8List.fromList(_received.consume(length));
      requests++;
      if (forgetsHome && request[0] == SftpRealpathPacket.packetType) continue;
      if (request[0] == SftpOpenDirPacket.packetType) {
        if (forgetsFolders) continue;
        if (hangsOnFolders) hang();
      }
      final now = clock.now();
      if (_free.isBefore(now)) _free = now;
      if (request[0] == SftpWritePacket.packetType) _free = _free.add(pace);
      if (request[0] == SftpStatPacket.packetType) {
        lookups++;
        if (forgetsLookups) continue;
      }
      Timer(_free.difference(now), () {
        if (eofOnInit && request[0] == SftpInitPacket.packetType) {
          _channel.handleMessage(SSH_Message_Channel_EOF(recipientChannel: 1));
          return;
        }
        final reply = _answer(request).encode();
        _hangs ? _held.add(reply) : _send(reply);
      });
    }
  }

  SftpPacket _answer(Uint8List request) {
    if (request[0] == SftpInitPacket.packetType) return SftpVersionPacket(3);
    final reader = SSHMessageReader(request)..readUint8();
    final id = reader.readUint32();
    switch (request[0]) {
      case SftpRealpathPacket.packetType:
        return SftpNamePacket(id, [
          SftpName(filename: '/home', longname: '', attr: SftpFileAttrs()),
        ]);
      case SftpStatPacket.packetType:
        return SftpAttrsPacket(id, SftpFileAttrs(size: 1));
      case SftpFStatPacket.packetType:
        // A file that only its owner may use.
        return SftpAttrsPacket(
          id,
          SftpFileAttrs(mode: const SftpFileMode.value(0x8180)),
        );
      case SftpLStatPacket.packetType:
        return SftpStatusPacket(
          requestId: id,
          code: SftpStatusCode.noSuchFile,
          message: '',
        );
      case SftpOpenPacket.packetType || SftpOpenDirPacket.packetType:
        return SftpHandlePacket(id, Uint8List(1));
      case SftpReadDirPacket.packetType:
        return SftpStatusPacket(
          requestId: id,
          code: SftpStatusCode.eof,
          message: '',
        );
      case SftpWritePacket.packetType:
        written += SftpWritePacket.decode(request).data.length;
    }
    return SftpStatusPacket(
      requestId: id,
      code: SftpStatusCode.ok,
      message: '',
    );
  }

  void _send(Uint8List reply) {
    final writer = SSHMessageWriter()
      ..writeUint32(reply.length)
      ..writeBytes(reply);
    final bytes = writer.takeBytes();
    final timePerByte = this.timePerByte;
    if (timePerByte == null) return _deliver(bytes);
    for (final (i, byte) in bytes.indexed) {
      Timer(timePerByte * i, () => _deliver(Uint8List.fromList([byte])));
    }
  }

  void _deliver(Uint8List bytes) => _channel.handleMessage(
    SSH_Message_Channel_Data(recipientChannel: 1, data: bytes),
  );
}
