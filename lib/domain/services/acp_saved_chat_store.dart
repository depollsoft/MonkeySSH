/// Device-local, encrypted copies of native chats.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../data/security/secret_encryption_service.dart';
import '../models/acp_json.dart';
import '../models/acp_saved_chat.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_timeline.dart';
import 'acp_audio_clip_cache.dart';
import 'diagnostics_log_service.dart';
import 'serial_task_queue.dart';

const _directoryName = 'monkeyssh-chats';
const _extension = '.chat';
const _keyBytes = 32;
const _nonceBytes = 12;
const _macBytes = 16;

/// Keeps the chats this device had open, so that they show at once after a
/// restart and the host sends only what is new.
///
/// Each chat is one file in the app's cache directory, which backups leave
/// out and the system may empty. The file holds the chat under a key of its
/// own, and that key under the app's secret key. Nothing is written when
/// encryption fails.
///
/// A chat can be opened without its file, so no failure here is reported to
/// the caller.
class AcpSavedChatStore {
  /// Creates a store.
  AcpSavedChatStore(
    this._secrets, {
    Future<Directory> Function() baseDirectory = getApplicationCacheDirectory,
    Future<void> Function(Directory directory)? restrictToOwner,
    DateTime Function() clock = DateTime.now,
    DiagnosticsLogger? diagnostics,
    this.maxChatBytes = 12 * 1024 * 1024,
    this.maxTotalBytes = 64 * 1024 * 1024,
    this.maxAge = const Duration(days: 7),
  }) : _baseDirectory = baseDirectory,
       _restrictToOwner =
           restrictToOwner ??
           (Platform.isLinux ? acpRestrictDirectoryToOwner : null),
       _clock = clock,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  /// Largest chat saved, before compression. A larger one is loaded from the
  /// host as before.
  final int maxChatBytes;

  /// Most space all files take. The chats saved longest ago go first.
  final int maxTotalBytes;

  /// How long a chat is kept after it was last saved.
  final Duration maxAge;

  final SecretEncryptionService _secrets;
  final Future<Directory> Function() _baseDirectory;
  final Future<void> Function(Directory directory)? _restrictToOwner;
  final DateTime Function() _clock;
  final DiagnosticsLogger _diagnostics;
  // A deletion waits for the save before it, so that it deletes that too.
  final _queue = SerialTaskQueue();
  final _forgottenHosts = <int>{};
  Directory? _directory;

  /// Saves [chat] with its conversation, in place of an earlier copy, and
  /// returns whether it did.
  Future<bool> save(AcpSavedChat chat, AcpTimelineRecord timeline) =>
      _guarded('save', false, () async {
        final hostId = chat.key.hostId;
        if (_forgottenHosts.contains(hostId)) return false;
        final directory = await _open();
        final file = File(path.join(directory.path, _nameOf(chat.key)));
        final key = Uint8List.fromList(
          SecretKeyData.random(length: _keyBytes).bytes,
        );
        final wrappedKey = await _secrets.encryptRequired(base64Encode(key));
        final sealed = await compute(_seal, (
          chat: chat,
          timeline: timeline,
          key: key,
          header: wrappedKey,
          maxBytes: maxChatBytes,
        ), debugLabel: 'acp-save-chat');
        if (sealed == null) {
          // The earlier copy would only grow older.
          await _delete(file);
          return false;
        }
        final partial = File('${file.path}.tmp');
        await partial.writeAsBytes(sealed, flush: true);
        await partial.rename(file.path);
        await _prune(directory);
        return true;
      });

  /// Reads the chats saved for [hostId], the one saved last first, after those
  /// of [firstBridgeId].
  Stream<AcpReopenedChat> readHost(int hostId, {String? firstBridgeId}) async* {
    final files = await _guarded('list', const <File>[], () async {
      final directory = await _open();
      await _prune(directory);
      final saved = [
        for (final (:file, modified: _, size: _) in await _files(directory))
          if (path.basename(file.path) case final name
              when name.startsWith('$hostId-') && name.endsWith(_extension))
            file,
      ];
      if (firstBridgeId == null) return saved;
      final ending = '-${_digest(firstBridgeId)}$_extension';
      final (first, others) = (<File>[], <File>[]);
      for (final file in saved) {
        (file.path.endsWith(ending) ? first : others).add(file);
      }
      return first + others;
    });
    for (final file in files) {
      final chat = await _guarded('read', null, () => _read(file));
      if (chat != null) yield chat;
    }
  }

  /// Reads the saved copy of [key], if there is one.
  Future<AcpReopenedChat?> read(AcpSessionKey key) => _guarded(
    'read',
    null,
    () async => _read(File(path.join((await _open()).path, _nameOf(key)))),
  );

  /// Deletes the saved copies of the conversation in [key], whichever bridge
  /// ran it.
  Future<void> forget(AcpSessionKey key) => _forget(_conversationOf(key));

  /// Deletes every chat of a host that is being deleted, and saves no more.
  Future<void> forgetHost(int hostId) {
    _forgottenHosts.add(hostId);
    return _forget('$hostId-');
  }

  Future<void> _forget(String prefix, [String suffix = '']) => _guarded(
    'forget',
    null,
    () async {
      for (final (:file, modified: _, size: _) in await _files(await _open())) {
        final name = path.basename(file.path);
        if (name.startsWith(prefix) && name.endsWith(suffix)) {
          await _delete(file);
        }
      }
    },
  );

  /// Deletes the chats of a window that is being closed.
  Future<void> forgetBridge(int hostId, String bridgeId) =>
      _forget('$hostId-', '-${_digest(bridgeId)}$_extension');

  Future<AcpReopenedChat?> _read(File file) async {
    if (!file.existsSync()) return null;
    if (_expired(file.lastModifiedSync())) {
      await _delete(file);
      return null;
    }
    try {
      final bytes = await file.readAsBytes();
      final headerEnd = bytes.indexOf(0x0a);
      if (headerEnd < 0) throw const FormatException('No header');
      final key = base64Decode(
        await _secrets.decryptNullable(
              ascii.decode(Uint8List.sublistView(bytes, 0, headerEnd)),
            ) ??
            '',
      );
      if (key.length != _keyBytes) throw const FormatException('No key');
      final reopened = await compute(_unseal, (
        sealed: Uint8List.sublistView(bytes, headerEnd + 1),
        key: key,
      ), debugLabel: 'acp-open-chat');
      if (_nameOf(reopened.chat.key) != path.basename(file.path)) {
        throw const FormatException('Saved under another name');
      }
      return reopened;
    } on FormatException catch (error) {
      // It will not read any better later.
      _warn('read', error);
      await _delete(file);
      return null;
    }
  }

  Future<Directory> _open() async {
    if (_directory case final directory? when directory.existsSync()) {
      return directory;
    }
    final directory = Directory(
      path.join((await _baseDirectory()).path, _directoryName),
    );
    await directory.create(recursive: true);
    await _restrictToOwner?.call(directory);
    return _directory = directory;
  }

  /// The files, the one written last first.
  Future<List<({File file, DateTime modified, int size})>> _files(
    Directory directory,
  ) async {
    final files = <({File file, DateTime modified, int size})>[];
    await for (final file in directory.list()) {
      if (file is! File) continue;
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file) continue;
      files.add((file: file, modified: stat.modified, size: stat.size));
    }
    return files..sort((a, b) => b.modified.compareTo(a.modified));
  }

  bool _expired(DateTime modified) =>
      modified.isBefore(_clock().subtract(maxAge));

  Future<void> _prune(Directory directory) async {
    var total = 0;
    for (final (:file, :modified, :size) in await _files(directory)) {
      // A file without the extension was left by a save that was cut short.
      if (_expired(modified) || !file.path.endsWith(_extension)) {
        await _delete(file);
        continue;
      }
      total += size;
      if (total > maxTotalBytes) await _delete(file);
    }
  }

  static Future<void> _delete(File file) async {
    if (file.existsSync()) await file.delete();
  }

  // The host id finds a host's chats and the first digest a conversation's.
  // Neither says anything outside this app.
  static String _nameOf(AcpSessionKey key) =>
      '${_conversationOf(key)}${_digest(key.bridgeId)}$_extension';

  static String _conversationOf(AcpSessionKey key) =>
      '${key.hostId}-${_digest(jsonEncode([key.providerId, key.acpSessionId]))}-';

  static String _digest(String value) =>
      crypto.sha256.convert(utf8.encode(value)).toString().substring(0, 32);

  Future<T> _guarded<T>(String action, T fallback, Future<T> Function() run) =>
      _queue.run(() async {
        try {
          return await run();
        } on Object catch (error) {
          _warn(action, error);
          return fallback;
        }
      });

  void _warn(String action, Object error) => _diagnostics.warning(
    'acp.saved_chat',
    'storage_failed',
    fields: {'action': action, 'errorType': error.runtimeType},
  );
}

typedef _SealJob = ({
  AcpSavedChat chat,
  AcpTimelineRecord timeline,
  Uint8List key,
  String header,
  int maxBytes,
});

Future<Uint8List?> _seal(_SealJob job) async {
  final plain = JsonUtf8Encoder().convert(job.chat.encode(job.timeline));
  if (plain.length > job.maxBytes) return null;
  final box = await AesGcm.with256bits().encrypt(
    // Fastest compression. `ZLibOption.minLevel` is -1, zlib's default, and the
    // level after it, 0, stores without compressing.
    GZipCodec(level: 1).encode(plain),
    secretKey: SecretKeyData(job.key),
  );
  return (BytesBuilder(copy: false)
        ..add(ascii.encode('${job.header}\n'))
        ..add(box.nonce)
        ..add(box.mac.bytes)
        ..add(box.cipherText))
      .takeBytes();
}

Future<AcpReopenedChat> _unseal(({Uint8List sealed, Uint8List key}) job) async {
  final sealed = job.sealed;
  if (sealed.length < _nonceBytes + _macBytes) {
    throw const FormatException('Too short');
  }
  final List<int> packed;
  try {
    packed = await AesGcm.with256bits().decrypt(
      SecretBox(
        Uint8List.sublistView(sealed, _nonceBytes + _macBytes),
        nonce: Uint8List.sublistView(sealed, 0, _nonceBytes),
        mac: Mac(
          Uint8List.sublistView(sealed, _nonceBytes, _nonceBytes + _macBytes),
        ),
      ),
      secretKey: SecretKeyData(job.key),
    );
  } on SecretBoxAuthenticationError {
    throw const FormatException('Not what was saved');
  }
  final json = utf8.decoder
      .fuse(const JsonDecoder())
      .convert(gzip.decode(packed));
  if (json is! AcpJsonMap) throw const FormatException('Not a chat');
  return AcpSavedChat.decode(json);
}

/// The chats saved on this device.
final acpSavedChatStoreProvider = Provider<AcpSavedChatStore>(
  (ref) => AcpSavedChatStore(ref.watch(secretEncryptionServiceProvider)),
);
