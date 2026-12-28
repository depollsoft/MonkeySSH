import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import '../models/initial_sync.dart';
import 'nearby_pro.dart';
import 'sync_snapshot.dart';

/// Group secret transferred privately between trusted devices. A fresh
/// advertisement hides the group identity from passive discovery browsers.
class NearbyGroup {
  /// Parses the exact QR payload, rejecting passwords and other QR formats.
  NearbyGroup(String code, {this.pro})
    : _key = _parse(code),
      previewOnly = false;

  /// An unpaired reader can request a snapshot but never offer its library.
  NearbyGroup.preview(String code, {this.pro})
    : _key = _parse(code),
      previewOnly = true;

  /// Purchase sharing is negotiated independently of the library schema.
  final NearbyProExchange? pro;

  /// Preview readers browse existing members without advertising themselves.
  final bool previewOnly;

  /// Version 2 includes the ordered host project list in startup settings.
  static const currentSchemaVersion = 2;

  static const _prefix = 'monkeyssh-nearby-v1:';
  final Uint8List _key;

  /// Creates a new group without using a human-memorable password.
  static String generate() =>
      '$_prefix${base64Url.encode(SecretKeyData.random(length: 32).bytes)}';

  static Uint8List _parse(String code) {
    if (!code.startsWith(_prefix) || code.length != _prefix.length + 44) {
      throw const FormatException('Invalid pairing code');
    }
    final key = base64Url.decode(code.substring(_prefix.length));
    if (key.length != 32 || '$_prefix${base64Url.encode(key)}' != code) {
      throw const FormatException('Invalid pairing code');
    }
    return key;
  }

  // Seven groups of eight RFC 4648 Base32 characters. The three checksum
  // bytes detect typing mistakes. The code carries the entire 32-byte key.
  static const _alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

  /// Number of characters to transcribe, excluding separators.
  static const manualLength = 56;

  /// Human-readable equivalent of the private QR payload.
  String get manualCode {
    final bytes = [..._key, ...crypto.sha256.convert(_key).bytes.take(3)];
    final result = StringBuffer();
    var bits = 0;
    var buffer = 0;
    for (final byte in bytes) {
      buffer = (buffer << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        result.write(_alphabet[(buffer >> bits) & 31]);
      }
      buffer &= (1 << bits) - 1;
    }
    final text = result.toString();
    return [for (var i = 0; i < manualLength; i += 8) text.substring(i, i + 8)]
        .join(' ');
  }

  /// Decodes a typed code to the same canonical payload used by the scanner.
  /// Invalid input is never included in a diagnostic or error.
  static String? decodeManualCode(String input) {
    if (input.length > 128) return null;
    final text = input.replaceAll(RegExp(r'[\s-]'), '');
    if (text.length != manualLength ||
        !RegExp(r'^[A-Za-z2-7]+$').hasMatch(text)) {
      return null;
    }
    final bytes = <int>[];
    var buffer = 0;
    var bits = 0;
    for (final unit in text.toUpperCase().split('')) {
      buffer = (buffer << 5) | _alphabet.indexOf(unit);
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        bytes.add(buffer >> bits);
        buffer &= (1 << bits) - 1;
      }
    }
    final key = bytes.sublist(0, 32);
    final check = crypto.sha256.convert(key).bytes;
    for (var i = 0; i < 3; i++) {
      if (check[i] != bytes[32 + i]) return null;
    }
    return '$_prefix${base64Url.encode(key)}';
  }

  String _advert(String nonce) {
    final tag = crypto.Hmac(
      crypto.sha256,
      _key,
    ).convert(utf8.encode('discovery:$nonce'));
    return '$nonce-${tag.toString().substring(0, 32)}';
  }

  /// Generates a fresh name for each foreground session.
  String advertise() => _advert(
    crypto.sha256
        .convert(SecretKeyData.random(length: 32).bytes)
        .toString()
        .substring(0, 24),
  );

  /// Filters discovery results. A matching name never grants access by itself.
  bool matches(String name) =>
      name.length == 57 && _advert(name.substring(0, 24)) == name;

  /// Performs one bounded, bidirectional exchange. Both parties prove group
  /// membership before reading credentials from disk. A receipt is sent only
  /// after a successful local transaction.
  Future<void> exchange(
    Socket socket, {
    required bool initiator,
    required String advertisement,
    required Future<SyncLibrary> Function() snapshot,
    required Future<void> Function(SyncLibrary) accept,
    required bool Function() active,
    void Function()? onAuthenticated,
    void Function()? onPreview,
    void Function()? onPaused,
    void Function(Object)? onPreviewFailure,
    int schemaVersion = currentSchemaVersion,
    Duration proofTimeout = const Duration(seconds: 4),
  }) async {
    final input = ChunkedStreamReader<int>(socket);
    var timer = Timer(proofTimeout, socket.destroy);
    void check() {
      if (!timer.isActive) throw TimeoutException('Sync timed out');
      if (!active()) throw StateError('Sync stopped');
    }

    Future<Uint8List> read(int length) async {
      final bytes = await input.readBytes(length);
      if (bytes.length != length) {
        throw const SocketException('Interrupted sync');
      }
      check();
      return bytes;
    }

    try {
      final algorithm = X25519();
      final pair = await algorithm.newKeyPair();
      final local = (await pair.extractPublicKey()).bytes;
      socket.add(local);
      await socket.flush();
      final remote = await read(32);
      final shared = await (await algorithm.sharedSecretKey(
        keyPair: pair,
        remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
      )).extractBytes();
      if (shared.every((b) => b == 0)) {
        throw const FormatException('Invalid peer');
      }
      final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey([...shared, ..._key]),
        nonce: initiator ? [...local, ...remote] : [...remote, ...local],
        info: utf8.encode('monkeyssh-nearby-v1:$advertisement'),
      );
      final cipher = SyncCipher(key);
      final sendRole = initiator ? 'client' : 'server';
      final receiveRole = initiator ? 'server' : 'client';
      Future<void> send(String step, SyncFields data) async {
        final bytes = await cipher.sealMessage('$sendRole:$step', data);
        check();
        socket
          ..add((ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List())
          ..add(bytes);
        await socket.flush();
      }

      Future<SyncFields> receive(String step, {int limit = 64}) async {
        final length = ByteData.sublistView(await read(4)).getUint32(0);
        if (length > limit) {
          if (step == 'library') throw const SyncSizeLimitExceeded();
          throw const FormatException('Oversized message');
        }
        return cipher.openMessage('$receiveRole:$step', await read(length));
      }

      // Bump the schema before changing portable columns or merge units.
      // Neither side reads credentials until the peer proves membership
      // and confirms it understands the complete library.
      // A peer can send its remaining lifetimes as soon as it sees our
      // proof. Include time spent receiving and processing its proof.
      final proofStarted = clock.now();
      await send('proof', {
        'schema': schemaVersion,
        if (previewOnly) 'preview': true,
        // Stay within the original 64-byte proof, including AEAD overhead.
        if (pro != null) 'p': 1,
      });
      final proof = await receive('proof');
      check();
      final peerPreview = proof['preview'] == true;
      if (previewOnly || peerPreview) onPreview?.call();
      onAuthenticated?.call();
      if (proof['schema'] != schemaVersion) throw const SyncSchemaMismatch();
      timer.cancel();
      timer = Timer(const Duration(seconds: 20), socket.destroy);
      // Alternate the large frames so simultaneous flushes can't deadlock.
      if (initiator ? peerPreview : previewOnly) {
        throw const SyncSchemaMismatch();
      }
      // Exchange small source maps even when both libraries are paused.
      // Neither side reads credentials until both confirm current access.
      final sharing = pro;
      NearbyProSources? previewSources;
      if (sharing != null && proof['p'] == 1) {
        final sources = previewOnly ? NearbyProSources() : await sharing.read();
        await send('sources', sources.toWire(clock.now()));
        final incoming = NearbyProSources.fromWire(
          await receive('sources', limit: 16384),
          proofStarted,
        );
        check();
        if (previewOnly) {
          previewSources = incoming;
        } else if (!peerPreview) {
          await sharing.receive(incoming);
        }
        final allowed =
            sharing.allowed() ||
            (previewOnly && incoming.sharedUntil() != null);
        await send('access', {'ready': allowed});
        final remoteAccess = await receive('access');
        if (!allowed || remoteAccess['ready'] != true) {
          if (previewOnly) await sharing.receive(incoming.withdrawals);
          onPaused?.call();
          return;
        }
      } else if (sharing != null && !sharing.allowed()) {
        // Legacy clients cannot refresh access.
        onPaused?.call();
        return;
      }
      // Keep the empty frame compatible with older group members. Even a
      // peer that ignores the optional flag has no local edits to apply.
      var mine = previewOnly || peerPreview
          ? const <String, SyncRecord>{}
          : await snapshot();
      if (initiator) await send('library', mine);
      final payload = await receive(
        'library',
        limit: peerPreview ? 64 : SyncCipher.maxBytes,
      );
      if (previewOnly && payload.containsKey('previewError')) {
        if (payload['previewError'] == 'tooLarge') {
          throw const SyncSizeLimitExceeded();
        }
        throw const MemberLibraryUnavailable();
      }
      final theirs = SyncCipher.decodeLibrary(payload);
      if (peerPreview) {
        if (theirs.isNotEmpty) {
          throw const FormatException('Invalid preview request');
        }
        try {
          mine = await snapshot();
        } on Object catch (error) {
          // Only the member sees detailed repair instructions. A generic
          // authenticated error prevents a partial join on the reader.
          onPreviewFailure?.call(error);
          await send('library', {
            'previewError': error is SyncSizeLimitExceeded
                ? 'tooLarge'
                : 'unavailable',
          });
          return;
        }
      }
      if (!initiator) {
        try {
          await send('library', mine);
        } on SyncSizeLimitExceeded {
          if (!peerPreview) rethrow;
          // Only a reader that explicitly requested a preview can receive
          // this authenticated error in place of the library.
          await send('library', {'previewError': 'tooLarge'});
          return;
        }
      }
      check();
      if (!previewOnly && !peerPreview) await accept(theirs);
      await send('receipt', const {});
      await receive('receipt');
      // At the sampling deadline only fully acknowledged replies count.
      if (previewOnly) {
        check();
        if (previewSources != null) await sharing!.receive(previewSources);
        await accept(theirs);
      }
    } finally {
      timer.cancel();
      socket.destroy();
      await input.cancel();
    }
  }
}
