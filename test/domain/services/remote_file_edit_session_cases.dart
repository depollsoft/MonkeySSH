import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/remote_file_edit_session.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

import '../../helpers/in_memory_sftp.dart';

class _ShareStagingServer extends InMemorySftpClient {
  int? directoryMode = 0x41C0; // Directory, 0700.
  int opens = 0;
  int? ancestorMode = 0x41ED;
  int? parentOwner = 1000;
  bool ignoresFileMode = false;
  bool followedLinks = false;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (path == '/' || path == '/home' || path == home) {
      followedLinks |= followLink;
      final bits = path == '/home' ? ancestorMode : 0x41ED;
      return SftpFileAttrs(
        mode: bits == null ? null : SftpFileMode.value(bits),
        userID: path == home ? parentOwner : 0,
      );
    }
    if (directories.contains(path) && path.contains('.monkeyssh-save-')) {
      followedLinks |= followLink;
      return SftpFileAttrs(
        userID: 1000,
        mode: directoryMode == null ? null : SftpFileMode.value(directoryMode!),
      );
    }
    if (ignoresFileMode && path.endsWith('/new')) {
      followedLinks |= followLink;
      return SftpFileAttrs(
        mode: const SftpFileMode.value(0x81A4),
        userID: 1000,
      );
    }
    return super.stat(path, followLink: followLink);
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) {
    opens++;
    return super.open(path, mode: mode);
  }
}

class _StalledCleanupServer extends _ShareStagingServer {
  final cleanup = Completer<void>();
  int attempts = 0;

  @override
  Future<void> rmdir(String dirname) async {
    attempts++;
    await cleanup.future;
    await super.rmdir(dirname);
  }
}

/// Serves one file to a real [SftpClient], holding every reply until [run]
/// answers all requests that are waiting. Each such batch is a round trip.
class _RoundTripServer {
  _RoundTripServer(this.content) {
    _controller = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 32768,
      localInitialWindowSize: 8 << 20,
      remoteId: 2,
      remoteInitialWindowSize: 8 << 20,
      remoteMaximumPacketSize: 32768,
      sendMessage: _receive,
    );
    sftp = SftpClient(_controller.channel);
    addTearDown(() {
      _controller.destroy();
      unawaited(sftp.close());
    });
  }

  late final SSHChannelController _controller;
  late final SftpClient sftp;
  Uint8List content;
  int mode = 0x81A4;
  int modifyTime = 1700000000;

  /// Reports a size of 0 whatever the content, like files in /proc.
  bool hidesSize = false;

  /// Most bytes in one READ reply.
  int maxReadReply = 256 * 1024;
  bool reverseReplies = false;

  /// Status that CLOSE gets, or null to never answer it.
  int? closeStatus = SftpStatusCode.ok;

  /// Runs before the replies of the round with that number, from 1.
  final beforeRound = <int, void Function()>{};

  /// What each round trip asked for.
  final rounds = <List<String>>[];
  final closes = <int>[];
  var _pending = <(String, SftpPacket Function())>[];
  var _opened = 0;

  /// Answers one round trip after another until [operation] finishes.
  Future<T> run<T>(Future<T> Function() operation) async {
    rounds.clear();
    var done = false;
    final result = operation().whenComplete(() => done = true)..ignore();
    await pumpEventQueue();
    while (!done) {
      if (_pending.isEmpty) fail('Stuck after $rounds');
      final round = _pending;
      _pending = [];
      rounds.add([for (final (name, _) in round) name]);
      beforeRound[rounds.length]?.call();
      for (final (_, reply) in reverseReplies ? round.reversed : round) {
        _send(reply());
      }
      await pumpEventQueue();
    }
    return result;
  }

  SftpPacket _status(int id, int code) =>
      SftpStatusPacket(requestId: id, code: code, message: '');

  SftpPacket _attrs(int id) => SftpAttrsPacket(
    id,
    SftpFileAttrs(
      size: hidesSize ? 0 : content.length,
      mode: SftpFileMode.value(mode),
      accessTime: modifyTime,
      modifyTime: modifyTime,
    ),
  );

  SftpPacket _read(SftpReadPacket request) {
    final start = request.offset;
    if (start >= content.length) {
      return _status(request.requestId, SftpStatusCode.eof);
    }
    final end = [
      start + request.length,
      start + maxReadReply,
      content.length,
    ].reduce((a, b) => a < b ? a : b);
    return SftpDataPacket(
      request.requestId,
      Uint8List.sublistView(content, start, end),
    );
  }

  void _send(SftpPacket packet) {
    final payload = packet.encode();
    final data =
        (SSHMessageWriter()
              ..writeUint32(payload.length)
              ..writeBytes(payload))
            .takeBytes();
    for (var start = 0; start < data.length; start += 32768) {
      final end = start + 32768 < data.length ? start + 32768 : data.length;
      _controller.handleMessage(
        SSH_Message_Channel_Data(
          recipientChannel: 1,
          data: Uint8List.sublistView(data, start, end),
        ),
      );
    }
  }

  void _receive(SSHMessage message) {
    if (message is! SSH_Message_Channel_Data) return;
    final reader = SSHMessageReader(message.data);
    while (!reader.isDone) {
      final payload = reader.readBytes(reader.readUint32());
      switch (payload[0]) {
        case SftpInitPacket.packetType:
          _send(SftpVersionPacket(3));
        case SftpStatPacket.packetType:
          final id = SftpStatPacket.decode(payload).requestId;
          _pending.add(('stat', () => _attrs(id)));
        case SftpFStatPacket.packetType:
          final id = SftpFStatPacket.decode(payload).requestId;
          _pending.add(('fstat', () => _attrs(id)));
        case SftpOpenPacket.packetType:
          final id = SftpOpenPacket.decode(payload).requestId;
          final handle = Uint8List.fromList([++_opened]);
          _pending.add(('open', () => SftpHandlePacket(id, handle)));
        case SftpReadPacket.packetType:
          final request = SftpReadPacket.decode(payload);
          _pending.add((
            'read ${request.offset}+${request.length}',
            () => _read(request),
          ));
        case SftpClosePacket.packetType:
          final request = SftpClosePacket.decode(payload);
          closes.add(request.handle.single);
          if (closeStatus case final code?) {
            _pending.add(('close', () => _status(request.requestId, code)));
          }
        default:
          fail('Unexpected request type ${payload[0]}');
      }
    }
  }
}

const _path = '/home/demo/notes.txt';

Uint8List _bytes(String text) => utf8.encode(text);

String _text(InMemorySftpClient server, String path) =>
    utf8.decode(server.files[path]!);

Future<RemoteFileEditSession> _openSession(
  InMemorySftpClient server, {
  String path = _path,
}) async {
  final session = RemoteFileEditSession(remotePath: path);
  session.accept(await session.read(server, maxBytes: 1024 * 1024 + 1));
  return session;
}

/// Registers tests from remote_file_edit_session_test.dart.
void registerDomainServicesRemoteFileEditSessionTests() {
  group('remote_file_edit_session', () {
    group('RemoteFileEditSession', () {
      late InMemorySftpClient server;

      setUp(() {
        server = InMemorySftpClient()..writeFile(_path, _bytes('original\n'));
      });

      test('an untouched file is unchanged', () async {
        final session = await _openSession(server);

        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
      });

      test('a later edit with a new size or time is a change', () async {
        final session = await _openSession(server);
        server.writeFile(_path, _bytes('agent rewrote this\n'));
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.modified,
        );

        final sameSize = await _openSession(server);
        server.writeFile(_path, _bytes('agent rewrote THIS\n'), modifyTime: 1);
        expect(
          await sameSize.checkForChanges(server),
          RemoteFileChange.modified,
        );
      });

      test(
        'a same-second, same-size edit is caught by the content hash',
        () async {
          final session = await _openSession(server);
          // SFTP v3 times have one-second resolution, so only content differs.
          server.writeFile(_path, _bytes('ORIGINAL\n'));

          expect(
            await session.checkForChanges(server),
            RemoteFileChange.modified,
          );
        },
      );

      test('without size or time from the server, the hash decides', () async {
        server
          ..omitMetadata = true
          ..rejectFstat = true;
        final session = await _openSession(server);
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );

        server.writeFile(_path, _bytes('original\nplus a line\n'));
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.modified,
        );
      });

      test('large files trust size and time instead of re-reading', () async {
        final large = List.filled(remoteEditRehashMaxBytes + 1, 0x61);
        server.writeFile(_path, large);
        final session = await _openSession(server);
        final changed = List.of(large)..[0] = 0x62;
        server.writeFile(_path, changed);

        // Same size and same second: indistinguishable without a download.
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
        server.writeFile(_path, changed, modifyTime: server.now + 1);
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.modified,
        );
      });

      test('checking before a version was accepted is a bug', () async {
        final session = RemoteFileEditSession(remotePath: _path);

        expect(() => session.checkForChanges(server), throwsStateError);
      });

      test('a read that is not accepted leaves the baseline alone', () async {
        final session = await _openSession(server);
        server.writeFile(_path, _bytes('agent rewrote this\n'));
        await session.read(server, maxBytes: 1024);

        expect(
          await session.checkForChanges(server),
          RemoteFileChange.modified,
        );
      });

      test('saving makes the saved bytes the new baseline', () async {
        final session = await _openSession(server);
        server.now += 30;
        await session.save(server, _bytes('edited on the phone\n'));

        expect(_text(server, _path), 'edited on the phone\n');
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
        server.writeFile(_path, _bytes('EDITED ON THE PHONE\n'));
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.modified,
        );
      });

      test(
        'saving through a symlink keeps the link and tracks the target',
        () async {
          server
            ..writeFile('/srv/real.txt', _bytes('real\n'))
            ..directories.add('/srv')
            ..links['/home/demo/link.txt'] = '/srv/real.txt';
          final session = await _openSession(
            server,
            path: '/home/demo/link.txt',
          );

          await session.save(server, _bytes('through the link\n'));

          expect(_text(server, '/srv/real.txt'), 'through the link\n');
          expect(server.links, {'/home/demo/link.txt': '/srv/real.txt'});
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.unchanged,
          );
        },
      );

      group('saveCopy', () {
        test('writes beside the original without touching it', () async {
          final session = await _openSession(server);
          server.writeFile(_path, _bytes('agent version\n'));

          final copy = await session.saveCopy(
            server,
            _bytes('phone version\n'),
          );

          expect(copy, '/home/demo/notes (copy).txt');
          expect(_text(server, copy), 'phone version\n');
          expect(_text(server, _path), 'agent version\n');
        });

        test('stages content privately and never writes the shown name', () async {
          server.writeFile(_path, _bytes('secret\n'), mode: 0x180);
          final session = await _openSession(server);

          final copy = await session.saveCopy(server, _bytes('phone\n'));

          // The reserved name only ever holds an empty placeholder, so a reader
          // who opened it early never sees the content.
          expect(server.writes, isNot(contains(copy)));
          expect(server.writes, everyElement(contains('/.monkeyssh-save-')));
          expect(_text(server, copy), 'phone\n');
          expect(server.modes[copy], 0x180);
          expect(
            server.directories.where((d) => d.contains('.monkeyssh-save-')),
            isEmpty,
          );
        });

        test('never replaces an existing file', () async {
          server
            ..writeFile('/home/demo/notes (copy).txt', _bytes('first copy\n'))
            ..writeFile('/home/demo/notes (copy 2).txt', _bytes('second\n'));
          final session = await _openSession(server);

          final copy = await session.saveCopy(server, _bytes('third\n'));

          expect(copy, '/home/demo/notes (copy 3).txt');
          expect(_text(server, '/home/demo/notes (copy).txt'), 'first copy\n');
          expect(_text(server, '/home/demo/notes (copy 2).txt'), 'second\n');
          expect(_text(server, copy), 'third\n');
        });

        test(
          'keeps the original permissions, or owner-only when gone',
          () async {
            server.writeFile(_path, _bytes('secret\n'), mode: 0x180);
            final session = await _openSession(server);

            final private = await session.saveCopy(server, _bytes('a\n'));
            expect(server.modes[private], 0x180);

            server
              ..writeFile(_path, _bytes('script\n'), mode: 0x1ED)
              ..deleteFile('/home/demo/notes (copy).txt');
            final executable = await session.saveCopy(server, _bytes('b\n'));
            expect(server.modes[executable], 0x1ED);

            server.deleteFile(_path);
            final orphan = await session.saveCopy(server, _bytes('c\n'));
            expect(server.modes[orphan], 0x180);
            expect(server.files.containsKey(_path), isFalse);
          },
        );

        test('removes a copy that could not be made private', () async {
          final session = await _openSession(server);
          server.setStatFailure = SftpStatusError(
            SftpStatusCode.permissionDenied,
            'no chmod',
          );

          await expectLater(
            session.saveCopy(server, _bytes('phone version\n')),
            throwsA(isA<SftpStatusError>()),
          );
          expect(server.files.keys, [_path]);
        });

        test('gives up when every copy name is taken', () async {
          for (var attempt = 1; attempt <= 100; attempt++) {
            server.writeFile(remoteFileCopyPath(_path, attempt), _bytes('x'));
          }
          final session = await _openSession(server);

          await expectLater(
            session.saveCopy(server, _bytes('phone version\n')),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(server.files, hasLength(101));
        });
      });
    });

    group('review round 1 regressions', () {
      late InMemorySftpClient server;

      setUp(() {
        server = InMemorySftpClient()
          ..writeFile(_path, _bytes('original\n'), mode: 0x180);
      });

      test('a rewrite with identical bytes is not a change', () async {
        final session = await _openSession(server);
        server.writeFile(
          _path,
          _bytes('original\n'),
          modifyTime: server.now + 10,
        );

        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
        expect(session.baseline!.modifyTime, server.now + 10);
      });

      test('a large identical rewrite is compared by content too', () async {
        final large = List.filled(remoteEditRehashMaxBytes + 10, 0x61);
        server.writeFile(_path, large);
        final session = await _openSession(server);
        server.writeFile(_path, large, modifyTime: server.now + 10);

        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
      });

      test('the content re-read skips the unused fstat', () async {
        final session = await _openSession(server);
        final before = server.fstatCount;

        await session.checkForChanges(server);

        expect(server.fstatCount, before);
      });

      test('a same-size change between fstat and read still saves', () async {
        server.afterFstat = (path) {
          server
            ..afterFstat = null
            ..writeFile(path, _bytes('ORIGINAL\n'), modifyTime: server.now + 1);
        };
        final session = await _openSession(server);

        // The editor shows the newer bytes, so they are the baseline content.
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
      });

      test(
        'a resized change between fstat and read reports a change',
        () async {
          server.afterFstat = (path) {
            server
              ..afterFstat = null
              ..writeFile(
                path,
                _bytes('longer text\n'),
                modifyTime: server.now,
              );
          };
          final session = await _openSession(server);

          expect(
            await session.checkForChanges(server),
            RemoteFileChange.modified,
          );
        },
      );

      test('recreating a deleted file keeps the mode it loaded with', () async {
        for (final mode in [0x180, 0x1ED]) {
          server.writeFile(_path, _bytes('original\n'), mode: mode);
          final session = await _openSession(server);
          server.deleteFile(_path);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.deleted,
          );

          await session.save(server, _bytes('phone\n'), force: true);

          expect(_text(server, _path), 'phone\n');
          expect(server.modes[_path], mode);
        }
      });

      test('recreating with an unknown mode is owner-only', () async {
        final session = RemoteFileEditSession(remotePath: _path)
          ..accept(
            RemoteFileSnapshot(_bytes('x'), RemoteFileVersion.of(const [1])),
          );
        server.deleteFile(_path);

        await session.save(server, _bytes('phone\n'), force: true);

        expect(server.modes[_path], 0x180);
      });

      test('a folder at the path is reported and never moved aside', () async {
        final session = await _openSession(server);
        server
          ..deleteFile(_path)
          ..directories.add(_path)
          ..writeFile('$_path/inner.txt', _bytes('x'));

        expect(
          await session.checkForChanges(server),
          RemoteFileChange.notAFile,
        );
        await expectLater(
          session.save(server, _bytes('phone\n'), force: true),
          throwsA(isA<RemoteFileRefusedException>()),
        );
        expect(server.directories, contains(_path));
        expect(server.files.keys, contains('$_path/inner.txt'));
      });

      test(
        'a change between the check and the rename abandons the save',
        () async {
          final session = await _openSession(server);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.unchanged,
          );
          server.afterWrite = (path) {
            if (path == _path) return;
            server
              ..afterWrite = null
              ..writeFile(_path, _bytes('agent\n'), modifyTime: server.now + 3);
          };

          await expectLater(
            session.save(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileChangedDuringSaveException>()),
          );
          expect(_text(server, _path), 'agent\n');
          expect(
            server.directories.where((d) => d.contains('.monkeyssh-save-')),
            isEmpty,
          );

          // An overwrite the user chose skips the comparison.
          await session.save(server, _bytes('phone\n'), force: true);
          expect(_text(server, _path), 'phone\n');
        },
      );
    });

    group('review round 2 regressions', () {
      const copy = '/home/demo/notes (copy).txt';
      late InMemorySftpClient server;

      setUp(() {
        server = InMemorySftpClient()
          ..writeFile(_path, _bytes('host version\n'), mode: 0x180);
      });

      test(
        'a placeholder swapped for a link is refused, not followed',
        () async {
          final session = await _openSession(server);
          server.afterClose = (path) {
            if (path != copy) return;
            server
              ..afterClose = null
              ..deleteFile(copy)
              ..links[copy] = _path;
          };

          await expectLater(
            session.saveCopy(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(_text(server, _path), 'host version\n');
          expect(server.links[copy], _path);
          expect(
            server.directories.where((d) => d.contains('.monkeyssh-save-')),
            isEmpty,
          );
        },
      );

      test(
        'the copy keeps its mode when stat leaves permissions out',
        () async {
          final session = await _openSession(server);
          server.omitMode = true;

          final saved = await session.saveCopy(server, _bytes('phone\n'));

          expect(server.modes[saved], 0x180);
          expect(server.modeAtFirstWrite.values, everyElement(0x180));
        },
      );

      test('a host that refuses folders refuses the copy too', () async {
        final session = await _openSession(server);
        server.mkdirFailure = SftpStatusError(
          SftpStatusCode.permissionDenied,
          'no mkdir',
        );

        await expectLater(
          session.saveCopy(server, _bytes('phone\n')),
          throwsA(isA<SftpStatusError>()),
        );
        expect(server.writes, isNot(contains(copy)));
        expect(server.files.keys, [_path]);
      });

      test('a recreated file is restricted before content lands', () async {
        final session = await _openSession(server);
        server
          ..deleteFile(_path)
          // A host whose umask keeps new files private.
          ..createMode = 0x180
          ..mkdirFailure = SftpStatusError(
            SftpStatusCode.permissionDenied,
            'no mkdir',
          );

        await session.recreate(server, _bytes('phone\n'));

        expect(server.modeAtFirstWrite[_path], 0x180);
        expect(server.modes[_path], 0x180);
        expect(_text(server, _path), 'phone\n');
      });

      test(
        'a copy made after the path became a folder uses the loaded mode',
        () async {
          final session = await _openSession(server);
          server
            ..deleteFile(_path)
            ..directories.add(_path);

          final saved = await session.saveCopy(server, _bytes('phone\n'));

          expect(server.modes[saved], 0x180);
        },
      );

      test('recreate never replaces a file that came back', () async {
        final session = await _openSession(server);
        server.deleteFile(_path);
        expect(await session.checkForChanges(server), RemoteFileChange.deleted);
        server.writeFile(_path, _bytes('agent recreated\n'));

        await expectLater(
          session.recreate(server, _bytes('phone\n')),
          throwsA(isA<RemoteFileChangedDuringSaveException>()),
        );
        expect(_text(server, _path), 'agent recreated\n');

        // Coming back during the write is caught too.
        server.deleteFile(_path);
        server.afterWrite = (path) {
          if (path == _path) return;
          server
            ..afterWrite = null
            ..writeFile(_path, _bytes('agent again\n'));
        };
        await expectLater(
          session.recreate(server, _bytes('phone\n')),
          throwsA(isA<RemoteFileChangedDuringSaveException>()),
        );
        expect(_text(server, _path), 'agent again\n');
      });
    });

    group('pre-merge review regressions', () {
      const copy = '/home/demo/notes (copy).txt';
      late InMemorySftpClient server;

      setUp(() {
        server = InMemorySftpClient()
          ..writeFile(_path, _bytes('host version\n'), mode: 0x180);
      });

      Iterable<String> scratchFolders() =>
          server.directories.where((d) => d.contains('.monkeyssh-save-'));

      test(
        'recreate through a link whose target is gone restores the target',
        () async {
          const link = '/home/demo/CLAUDE.md';
          const target = '/home/demo/AGENTS.md';
          server
            ..writeFile(target, _bytes('rules\n'), mode: 0x1ED)
            ..links[link] = target;
          final session = await _openSession(server, path: link);
          server.deleteFile(target);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.deleted,
          );

          await session.recreate(server, _bytes('phone rules\n'));

          expect(_text(server, target), 'phone rules\n');
          expect(server.modes[target], 0x1ED);
          expect(server.links[link], target);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.unchanged,
          );
        },
      );

      test(
        'without posix-rename a change during the refused rename is kept',
        () async {
          server.posixRename = false;
          final session = await _openSession(server);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.unchanged,
          );
          server.onRefusedRename = (_, newPath) {
            if (newPath != _path) return;
            server
              ..onRefusedRename = null
              ..writeFile(_path, _bytes('agent\n'), modifyTime: server.now + 3);
          };

          await expectLater(
            session.save(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileChangedDuringSaveException>()),
          );
          expect(_text(server, _path), 'agent\n');
          expect(scratchFolders(), isEmpty);

          // With nothing moving, the save goes through the aside path.
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.modified,
          );
          await session.save(server, _bytes('phone\n'), force: true);
          expect(_text(server, _path), 'phone\n');
          expect(server.modes[_path], 0x180);
          expect(scratchFolders(), isEmpty);
        },
      );

      test(
        'without posix-rename a copy replaces only its own placeholder',
        () async {
          server.posixRename = false;
          final session = await _openSession(server);

          final saved = await session.saveCopy(server, _bytes('phone\n'));

          expect(saved, copy);
          expect(_text(server, copy), 'phone\n');
          expect(server.modes[copy], 0x180);
          expect(_text(server, _path), 'host version\n');
          expect(scratchFolders(), isEmpty);

          server
            ..deleteFile(copy)
            ..onRefusedRename = (_, newPath) {
              if (newPath != copy) return;
              server
                ..onRefusedRename = null
                ..writeFile(copy, _bytes('other program\n'));
            };
          await expectLater(
            session.saveCopy(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(_text(server, copy), 'other program\n');
          expect(scratchFolders(), isEmpty);
        },
      );

      test(
        'a placeholder with no reported size is read before it is replaced',
        () async {
          final session = await _openSession(server);
          server
            ..omitMetadata = true
            ..afterClose = (path) {
              if (path != copy) return;
              server
                ..afterClose = null
                ..writeFile(copy, _bytes('other program\n'));
            };

          await expectLater(
            session.saveCopy(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(_text(server, copy), 'other program\n');

          // An empty placeholder still takes the copy.
          server.deleteFile(copy);
          final saved = await session.saveCopy(server, _bytes('phone\n'));
          expect(_text(server, saved), 'phone\n');
        },
      );

      test('without fstat the mode still comes from the path', () async {
        server
          ..writeFile(_path, _bytes('#!/bin/sh\n'), mode: 0x1ED)
          ..rejectFstat = true;
        final session = await _openSession(server);
        server.deleteFile(_path);

        await session.recreate(server, _bytes('#!/bin/sh\necho hi\n'));

        expect(server.modes[_path], 0x1ED);
      });

      test('a copy is never open to a group the original was not', () async {
        // 0640 in group 2000, while new files land in group 1000.
        server.writeFile(
          _path,
          _bytes('team notes\n'),
          mode: 0x1A0,
          group: 2000,
        );
        final session = await _openSession(server);

        final outsider = await session.saveCopy(server, _bytes('a\n'));
        expect(server.groups[outsider], 1000);
        expect(server.modes[outsider], 0x180);
        expect(server.modeAtFirstWrite.values, everyElement(0x180));

        server
          ..deleteFile(outsider)
          ..memberGroups.add(2000);
        final member = await session.saveCopy(server, _bytes('b\n'));
        expect(server.groups[member], 2000);
        expect(server.modes[member], 0x1A0);
      });

      test('a copy in the same group keeps group access', () async {
        // 0664 in the group new files land in, as with user private groups.
        server.writeFile(_path, _bytes('shared\n'), mode: 0x1B4);
        final session = await _openSession(server);

        final saved = await session.saveCopy(server, _bytes('a\n'));

        expect(server.groups[saved], 1000);
        expect(server.modes[saved], 0x1B4);
      });

      test(
        'a recreated file is never open to a group the original was not',
        () async {
          server.writeFile(
            _path,
            _bytes('team notes\n'),
            mode: 0x1A0,
            group: 2000,
          );
          final session = await _openSession(server);
          server.deleteFile(_path);

          await session.recreate(server, _bytes('phone\n'));
          expect(server.groups[_path], 1000);
          expect(server.modes[_path], 0x180);

          server
            ..deleteFile(_path)
            ..memberGroups.add(2000);
          await session.recreate(server, _bytes('phone\n'));
          expect(server.groups[_path], 2000);
          expect(server.modes[_path], 0x1A0);
        },
      );

      test(
        'a file the host creates wider than the original is refused in place',
        () async {
          final session = await _openSession(server);
          server
            ..deleteFile(_path)
            // umask 022: new files start 0644, wider than the 0600 original.
            ..createMode = 0x1A4
            ..mkdirFailure = SftpStatusError(
              SftpStatusCode.permissionDenied,
              'no mkdir',
            );

          await expectLater(
            session.recreate(server, _bytes('phone\n')),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(server.files.containsKey(_path), isFalse);
          expect(server.writes, isEmpty);

          // A 0644 original may start 0644.
          final public = RemoteFileEditSession(remotePath: _path)
            ..accept(
              RemoteFileSnapshot(
                _bytes('x'),
                RemoteFileVersion.of(
                  _bytes('x'),
                  SftpFileAttrs(
                    mode: const SftpFileMode.value(0x81A4),
                    userID: 1000,
                    groupID: 1000,
                  ),
                ),
              ),
            );
          await public.recreate(server, _bytes('phone\n'));
          expect(_text(server, _path), 'phone\n');
          expect(server.modes[_path], 0x1A4);
        },
      );
    });

    group('round trips', () {
      const limit = 1024 * 1024 + 1;

      /// Opens [server]'s file and accepts it. The CLOSE that is still
      /// unanswered then is dropped, so later rounds hold only new requests.
      Future<RemoteFileEditSession> open(_RoundTripServer server) async {
        final session = RemoteFileEditSession(remotePath: _path);
        session.accept(
          await server.run(() => session.read(server.sftp, maxBytes: limit)),
        );
        server._pending.clear();
        return session;
      }

      Uint8List pattern(int length) =>
          Uint8List.fromList([for (var i = 0; i < length; i++) i * 7 % 251]);

      test('opening and checking take three each', () async {
        final server = _RoundTripServer(_bytes('original\n'));
        final session = RemoteFileEditSession(remotePath: _path);
        final snapshot = await server.run(
          () => session.read(server.sftp, maxBytes: limit),
        );
        session.accept(snapshot);

        expect(utf8.decode(snapshot.bytes), 'original\n');
        // Attributes come before content, never with it.
        expect(server.rounds, [
          ['open'],
          ['fstat'],
          ['read 0+9', 'read 9+1'],
        ]);
        expect(server.closes, [1]);

        server._pending.clear();
        final change = await server.run(
          () => session.checkForChanges(server.sftp),
        );
        expect(change, RemoteFileChange.unchanged);
        expect(server.rounds, [
          ['stat'],
          ['open'],
          ['read 0+9', 'read 9+1'],
        ]);
        expect(server.closes, [1, 2]);
      });

      test('a pipe at the path is never opened', () async {
        final server = _RoundTripServer(_bytes('original\n'));
        final session = await open(server);
        server.mode = 0x11A4;

        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.notAFile,
        );
        expect(server.rounds, [
          ['stat'],
        ]);
      });

      for (final (name, text) in [
        ('one byte longer', 'original\n+'),
        ('one byte shorter', 'original'),
        ('the same size and time but new content', 'ORIGINAL\n'),
        ('empty', ''),
      ]) {
        test('a file that is $name is a change', () async {
          for (final afterStat in [false, true]) {
            final server = _RoundTripServer(_bytes('original\n'));
            final session = await open(server);
            void change() => server.content = _bytes(text);
            // With the change after the stat, only the content shows it.
            afterStat ? server.beforeRound[2] = change : change();

            expect(
              await server.run(() => session.checkForChanges(server.sftp)),
              RemoteFileChange.modified,
              reason: 'afterStat: $afterStat',
            );
          }
        });

        test('a file that becomes $name while it opens', () async {
          final server = _RoundTripServer(_bytes('original\n'));
          final session = RemoteFileEditSession(remotePath: _path);
          server.beforeRound[3] = () => server.content = _bytes(text);
          final snapshot = await server.run(
            () => session.read(server.sftp, maxBytes: limit),
          );

          expect(utf8.decode(snapshot.bytes), text);
          expect(snapshot.version.size, 9);
          session.accept(snapshot);
          server._pending.clear();
          // A size other than the one loaded shows as a change at save time.
          expect(
            await server.run(() => session.checkForChanges(server.sftp)),
            text.length == 9
                ? RemoteFileChange.unchanged
                : RemoteFileChange.modified,
          );
        });
      }

      test('an empty file', () async {
        final server = _RoundTripServer(Uint8List(0));
        final session = await open(server);
        expect(session.baseline!.length, 0);
        expect(server.rounds, hasLength(3));

        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.unchanged,
        );
        expect(server.rounds, [
          ['stat'],
          ['open'],
          ['read 0+1'],
        ]);

        server._pending.clear();
        server.beforeRound[3] = () => server.content = _bytes('x');
        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.modified,
        );
      });

      test('a file that reports a size of 0 is read to its end', () async {
        final server = _RoundTripServer(_bytes('cpu 1 2 3\n'))
          ..hidesSize = true;
        final session = await open(server);
        expect(session.baseline!.length, 10);
        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.unchanged,
        );

        // Growth between short replies shows in no size, only at the end.
        server._pending.clear();
        server
          ..maxReadReply = 4
          ..beforeRound[6] = () {
            server.content = _bytes('cpu 1 2 3\ncpu0 1\n');
          };
        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.modified,
        );
      });

      test('growth between short replies while opening is a change', () async {
        final server = _RoundTripServer(_bytes('original\n'))..maxReadReply = 4;
        server.beforeRound[5] = () => server.content = _bytes('original\n+');
        final session = await open(server);
        expect(session.baseline!.length, 9);

        expect(
          await server.run(() => session.checkForChanges(server.sftp)),
          RemoteFileChange.modified,
        );
      });

      test('files over one chunk, short reads and reordered replies', () async {
        for (final length in [64 * 1024, 64 * 1024 + 1, 200 * 1024]) {
          for (final maxReadReply in [256 * 1024, 32 * 1024, 1000]) {
            for (final reverse in [false, true]) {
              final server = _RoundTripServer(pattern(length))
                ..maxReadReply = maxReadReply
                ..reverseReplies = reverse;
              final session = RemoteFileEditSession(remotePath: _path);
              final snapshot = await server.run(
                () => session.read(server.sftp, maxBytes: limit),
              );
              expect(snapshot.bytes, server.content);
              if (maxReadReply > 64 * 1024) {
                expect(server.rounds, hasLength(3));
              }
              session.accept(snapshot);
              server._pending.clear();

              expect(
                await server.run(() => session.checkForChanges(server.sftp)),
                RemoteFileChange.unchanged,
              );
              if (maxReadReply > 64 * 1024) {
                expect(server.rounds, hasLength(3));
              }
              server._pending.clear();
              server.content = Uint8List.fromList(server.content)
                ..[length - 1] ^= 1;
              expect(
                await server.run(() => session.checkForChanges(server.sftp)),
                RemoteFileChange.modified,
              );
            }
          }
        }
      });

      test('a file over the limit is cut off at the limit', () async {
        for (final length in [99, 100, 101, 5000]) {
          final server = _RoundTripServer(pattern(length));
          final session = RemoteFileEditSession(remotePath: _path);
          final snapshot = await server.run(
            () => session.read(server.sftp, maxBytes: 100),
          );
          expect(snapshot.bytes, server.content.take(100));
        }
      });

      test('a close that fails or never answers changes nothing', () async {
        for (final status in [SftpStatusCode.failure, null]) {
          final server = _RoundTripServer(_bytes('original\n'))
            ..closeStatus = status;
          final session = RemoteFileEditSession(remotePath: _path);
          // The CLOSE stays queued here, so the check answers it.
          session.accept(
            await server.run(() => session.read(server.sftp, maxBytes: limit)),
          );
          expect(
            await server.run(() => session.checkForChanges(server.sftp)),
            RemoteFileChange.unchanged,
          );
          expect(server.rounds, hasLength(3));
          expect(server.closes, [1, 2]);
          // Dropping the channel fails a CLOSE that is still unanswered; the
          // test zone fails on any unhandled error.
          server._controller.destroy();
          await server.sftp.close();
          await pumpEventQueue();
        }
      });

      test('a dropped channel fails the read once and closes', () async {
        final server = _RoundTripServer(_bytes('original\n'));
        final session = RemoteFileEditSession(remotePath: _path);
        server.beforeRound[3] = () {
          server._controller.destroy();
          unawaited(server.sftp.close());
        };
        await expectLater(
          server.run(() => session.read(server.sftp, maxBytes: limit)),
          throwsA(isA<SftpError>()),
        );
        await pumpEventQueue();
      });
    });

    group('remoteFileCopyPath', () {
      test('inserts the copy marker before the extension', () {
        expect(remoteFileCopyPath('/a/notes.txt', 1), '/a/notes (copy).txt');
        expect(remoteFileCopyPath('/a/notes.txt', 2), '/a/notes (copy 2).txt');
        expect(remoteFileCopyPath('/a/b.tar.gz', 1), '/a/b.tar (copy).gz');
        expect(remoteFileCopyPath('/a/Makefile', 1), '/a/Makefile (copy)');
        expect(remoteFileCopyPath('/a/.env', 1), '/a/.env (copy)');
        expect(remoteFileCopyPath('/a/trailing.', 1), '/a/trailing. (copy)');
        expect(
          remoteFileCopyPath('/C:/Users/x.ps1', 1),
          '/C:/Users/x (copy).ps1',
        );
      });

      test('keeps the name within 255 bytes', () {
        final name = '${'é' * 125}.md';
        final copy = remoteFileCopyPath('/a/$name', 12);
        final copyName = copy.substring('/a/'.length);

        expect(utf8.encode(copyName).length, lessThanOrEqualTo(255));
        expect(copyName, endsWith(' (copy 12).md'));
        expect(copyName, startsWith('éé'));
      });

      test('folds an extension too long to keep into the stem', () {
        final name = 'a.${'x' * 250}';
        final copy = remoteFileCopyPath('/a/$name', 1);
        final copyName = copy.substring('/a/'.length);

        expect(utf8.encode(copyName).length, lessThanOrEqualTo(255));
        expect(copyName, startsWith('a.xxx'));
        expect(copyName, endsWith(' (copy)'));
      });
    });

    group('new file sessions', () {
      const newPath = '/home/demo/fresh.yaml';
      late InMemorySftpClient server;

      setUp(() {
        server = InMemorySftpClient();
      });

      test('creates a missing file with owner-only permissions and transitions to normal tracking', () async {
        final session = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();

        expect(session.isNewFile, isTrue);
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );

        await session.save(server, _bytes('env: prod\n'));

        expect(session.isNewFile, isFalse);
        expect(_text(server, newPath), 'env: prod\n');
        expect(server.modes[newPath], 0x180);
        expect(server.modeAtFirstWrite.values, everyElement(0x180));
        expect(
          await session.checkForChanges(server),
          RemoteFileChange.unchanged,
        );
      });

      test(
        'detects a file, folder, or symlink that appeared on the host',
        () async {
          final session = RemoteFileEditSession(remotePath: newPath)
            ..acceptNewFile();

          server.writeFile(newPath, _bytes('from agent\n'));
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.modified,
          );

          server
            ..deleteFile(newPath)
            ..directories.add(newPath);
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.notAFile,
          );

          server.directories.remove(newPath);
          server.links[newPath] = '/home/demo/missing-target';
          expect(
            await session.checkForChanges(server),
            RemoteFileChange.notAFile,
          );
        },
      );

      test('refuses to overwrite a file that appeared unless forced', () async {
        final session = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();

        server.writeFile(newPath, _bytes('agent won\n'), mode: 0x1A4);

        await expectLater(
          session.save(server, _bytes('phone draft\n')),
          throwsA(isA<RemoteFileChangedDuringSaveException>()),
        );
        expect(_text(server, newPath), 'agent won\n');
        expect(session.isNewFile, isTrue);

        await session.save(server, _bytes('phone draft\n'), force: true);
        expect(_text(server, newPath), 'phone draft\n');
        expect(server.modes[newPath], 0x1A4);
        expect(session.isNewFile, isFalse);
      });

      test('saveCopy for a new-file draft uses owner-only permissions even if a 0644 file appeared at the target', () async {
        final session = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();
        server.writeFile(
          newPath,
          _bytes('from another process\n'),
          mode: 0x1A4,
          group: 2000,
        );
        server.memberGroups.add(2000);

        final copyPath = await session.saveCopy(server, _bytes('secret\n'));

        expect(_text(server, copyPath), 'secret\n');
        expect(server.modes[copyPath], 0x180);
        expect(server.groups[copyPath], 1000);
        expect(_text(server, newPath), 'from another process\n');
      });

      test('detects a concurrent writer (including an empty file) during staging on posix and non-posix rename hosts without deleting it', () async {
        for (final posix in [true, false]) {
          for (final concurrentContent in ['concurrent\n', '']) {
            final host = InMemorySftpClient()..posixRename = posix;
            host.afterWrite = (path) {
              if (path.endsWith('/new')) {
                host.writeFile(newPath, _bytes(concurrentContent));
              }
            };
            final session = RemoteFileEditSession(remotePath: newPath)
              ..acceptNewFile();

            await expectLater(
              session.save(host, _bytes('phone draft\n')),
              throwsA(isA<RemoteFileChangedDuringSaveException>()),
            );
            expect(host.files.containsKey(newPath), isTrue);
            expect(_text(host, newPath), concurrentContent);
            expect(session.isNewFile, isTrue);
            expect(
              host.directories.where((d) => d.contains('.monkeyssh-save-')),
              isEmpty,
            );
          }
        }

        // Also verify a non-posix-rename host succeeds cleanly when uncontested.
        final nonPosix = InMemorySftpClient()..posixRename = false;
        final cleanSession = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();
        await cleanSession.save(nonPosix, _bytes('clean\n'));
        expect(_text(nonPosix, newPath), 'clean\n');
        expect(nonPosix.modes[newPath], 0x180);
        expect(
          nonPosix.directories.where((d) => d.contains('.monkeyssh-save-')),
          isEmpty,
        );
      });

      test('closes staged handle and cleans scratch when non-SftpStatusError occurs during setup', () async {
        final closedPaths = <String>[];
        server
          ..afterClose = closedPaths.add
          ..afterFstat = (path) {
            if (path.endsWith('/new')) {
              server.setStatFailure = StateError('unexpected failure');
            }
          };
        final session = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();

        await expectLater(
          session.save(server, _bytes('draft\n')),
          throwsA(isA<StateError>()),
        );
        expect(
          closedPaths.where((path) => path.endsWith('/new')),
          hasLength(1),
        );
        expect(server.files.containsKey(newPath), isFalse);
        expect(
          server.directories.where((d) => d.contains('.monkeyssh-save-')),
          isEmpty,
        );
      });

      test('incoming share verifies private scratch and file permissions before writing', () async {
        final staging = _ShareStagingServer();
        await const RemoteFileService().createFileBytes(
          sftp: staging,
          remotePath: newPath,
          bytes: _bytes('report'),
          requireStaging: true,
        );
        expect(staging.followedLinks, isFalse);
        expect(staging.modes[newPath], 0x180);
        expect(staging.modeAtFirstWrite.values.single, 0x180);
        expect(_text(staging, newPath), 'report');
      });

      testWidgets('incoming share commits before a stalled scratch rmdir', (
        tester,
      ) async {
        final stalled = _StalledCleanupServer();
        var acknowledgments = 0;
        var cleaned = false;
        final upload = const RemoteFileService()
            .createFileBytes(
              sftp: stalled,
              onCleanup: (future) => unawaited(
                future.then((_) {
                  cleaned = true;
                }),
              ),
              remotePath: newPath,
              bytes: _bytes('report'),
              requireStaging: true,
            )
            .then((_) {
              acknowledgments++;
            });
        // The pipelined writer finalizes on the next event-loop turn.
        await tester.pump(Duration.zero);
        expect(stalled.attempts, 1);
        expect(stalled.followedLinks, isFalse);
        expect(stalled.opens, 1);
        expect(stalled.files[newPath], _bytes('report'));
        expect(acknowledgments, 1);
        await upload;
        expect(cleaned, isFalse);
        await tester.pump(const Duration(minutes: 3));
        expect(cleaned, isTrue);
        stalled.cleanup.completeError(StateError('late cleanup failure'));
        await tester.pump();
        expect(acknowledgments, 1);
        expect(_text(stalled, newPath), 'report');
        expect(stalled.writes, hasLength(1));
      });

      test(
        'a failed share does not wait for the removal of its scratch folder',
        () async {
          final stalled = _StalledCleanupServer()
            ..writeFailure = SftpStatusError(
              SftpStatusCode.failure,
              'disk full',
            );
          Future<void>? cleanup;
          await expectLater(
            const RemoteFileService().createFileBytes(
              sftp: stalled,
              remotePath: newPath,
              bytes: _bytes('report'),
              requireStaging: true,
              onCleanup: (pending) => cleanup = pending,
            ),
            throwsA(isA<SftpStatusError>()),
          );
          expect(stalled.directories, contains(contains('.monkeyssh-save-')));
          stalled.cleanup.complete();
          await cleanup;
          expect(stalled.files, isEmpty);
          expect(
            stalled.directories.where((d) => d.contains('.monkeyssh-save-')),
            isEmpty,
          );
        },
      );

      for (final (ancestor, owner) in <(int?, int?)>[
        (0x41FD, 1000), // group-writable ancestor
        (0x41EF, 1000), // world-writable ancestor
        (0xA1ED, 1000), // symlink
        (null, 1000),
        (0x41ED, null),
        (0x41ED, 1001), // a different account can replace the staging directory
      ]) {
        test(
          'incoming share refuses replaceable ancestors, mode $ancestor owner $owner',
          () async {
            final unsafe = _ShareStagingServer()
              ..ancestorMode = ancestor
              ..parentOwner = owner;
            await expectLater(
              const RemoteFileService().createFileBytes(
                sftp: unsafe,
                remotePath: newPath,
                bytes: _bytes('report'),
                requireStaging: true,
              ),
              throwsA(isA<RemoteFileRefusedException>()),
            );
            expect(unsafe.followedLinks, isFalse);
            expect(unsafe.opens, 0);
            expect(unsafe.files, isEmpty);
            expect(
              unsafe.directories.where((d) => d.contains('.monkeyssh-save-')),
              isEmpty,
            );
          },
        );
      }

      for (final mode in [null, 0x41C8, 0x41C1, 0xA1C0]) {
        test(
          'incoming share rejects an unverifiable scratch directory before open, mode $mode',
          () async {
            final unsafe = _ShareStagingServer()..directoryMode = mode;
            await expectLater(
              const RemoteFileService().createFileBytes(
                sftp: unsafe,
                remotePath: newPath,
                bytes: _bytes('report'),
                requireStaging: true,
              ),
              throwsA(isA<RemoteFileRefusedException>()),
            );
            expect(unsafe.followedLinks, isFalse);
            expect(unsafe.opens, 0);
            expect(unsafe.files, isEmpty);
            expect(
              unsafe.directories.where((d) => d.contains('.monkeyssh-save-')),
              isEmpty,
            );
          },
        );
      }
      for (final omit in [false, true]) {
        test(
          'incoming share checks the staged file mode before writing, missing $omit',
          () async {
            final unsafe = _ShareStagingServer()
              ..omitMode = omit
              ..rejectFstat = !omit
              ..ignoresFileMode = !omit;
            await expectLater(
              const RemoteFileService().createFileBytes(
                sftp: unsafe,
                remotePath: newPath,
                bytes: _bytes('report'),
                requireStaging: true,
              ),
              throwsA(isA<RemoteFileRefusedException>()),
            );
            expect(unsafe.followedLinks, isFalse);
            expect(unsafe.opens, 1);
            expect(unsafe.writes, isEmpty);
            expect(unsafe.files, isEmpty);
            expect(
              unsafe.directories.where((d) => d.contains('.monkeyssh-save-')),
              isEmpty,
            );
          },
        );
      }

      for (final denyMkdir in [true, false]) {
        test(
          'incoming share refuses an in-place fallback when ${denyMkdir ? "mkdir" : "chmod"} is denied',
          () async {
            final staging = _ShareStagingServer();
            final denied = SftpStatusError(
              SftpStatusCode.permissionDenied,
              'denied',
            );
            if (denyMkdir) {
              staging.mkdirFailure = denied;
            } else {
              staging.setStatFailure = denied;
            }
            await expectLater(
              const RemoteFileService().createFileBytes(
                sftp: staging,
                remotePath: newPath,
                bytes: _bytes('report'),
                requireStaging: true,
              ),
              throwsA(isA<RemoteFileRefusedException>()),
            );
            expect(staging.files.containsKey(newPath), isFalse);
            expect(
              staging.directories.where((d) => d.contains('.monkeyssh-save-')),
              isEmpty,
            );
          },
        );
      }

      test('in-place fallback enforces owner-only creation and never truncates or deletes a target', () async {
        // Host denies scratch mkdir and creates files as 0644 -> refused before
        // writing any content, without removing the public target path.
        server
          ..createMode = 0x1A4
          ..mkdirFailure = SftpStatusError(
            SftpStatusCode.permissionDenied,
            'no mkdir',
          );
        final wideSession = RemoteFileEditSession(remotePath: newPath)
          ..acceptNewFile();
        await expectLater(
          wideSession.save(server, _bytes('secret\n')),
          throwsA(isA<RemoteFileRefusedException>()),
        );
        expect(server.files[newPath], isEmpty);
        expect(server.writes, isEmpty);

        // Host creates files as 0600 -> in-place exclusive create succeeds on a fresh path.
        const privatePath = '/home/demo/private.yaml';
        server.createMode = 0x180;
        final privateSession = RemoteFileEditSession(remotePath: privatePath)
          ..acceptNewFile();
        await privateSession.save(server, _bytes('secret\n'));
        expect(_text(server, privatePath), 'secret\n');
        expect(server.modes[privatePath], 0x180);

        // Host rejects setStat (opUnsupported) but creates files as 0600 ->
        // in-place fallback skips redundant chmod and succeeds.
        const noChmodPath = '/home/demo/no-chmod.yaml';
        final noChmodHost = InMemorySftpClient()
          ..createMode = 0x180
          ..setStatFailure = SftpStatusError(
            SftpStatusCode.opUnsupported,
            'no chmod',
          );
        final noChmodSession = RemoteFileEditSession(remotePath: noChmodPath)
          ..acceptNewFile();
        await noChmodSession.save(noChmodHost, _bytes('ok\n'));
        expect(_text(noChmodHost, noChmodPath), 'ok\n');
        expect(noChmodHost.modes[noChmodPath], 0x180);
        expect(noChmodHost.setStats, isEmpty);

        // Another session racing against that existing file fails without truncating it.
        final racing = RemoteFileEditSession(remotePath: privatePath)
          ..acceptNewFile();
        await expectLater(
          racing.save(server, _bytes('clobber\n')),
          throwsA(isA<RemoteFileChangedDuringSaveException>()),
        );
        expect(_text(server, privatePath), 'secret\n');
        expect(racing.isNewFile, isTrue);
      });
    });
  });
}
