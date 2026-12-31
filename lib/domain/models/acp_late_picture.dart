import 'dart:async';

import 'package:flutter/foundation.dart';

import 'acp_json.dart';

/// A picture that the host holds back until the words around it are here.
///
/// The bridge puts a mark in place of the data of a larger picture when it sends
/// a conversation, or a page of one. The mark names the picture by its hash.
/// `AcpLatePictureLoader` gets the data, and this then has it, wherever the
/// message is by then. See `acp_late_pictures.go`.
///
/// It holds only what can go to another isolate; who waits for it is kept
/// beside it.
final class AcpLatePicture {
  /// Creates a picture that is not here yet.
  AcpLatePicture({
    required this.hash,
    required this.size,
    this.at,
    this.width,
    this.height,
  });

  /// Reads a mark, or returns `null` when [json] is none.
  static AcpLatePicture? fromJson(Object? json) {
    if (json case {'hash': final String hash, 'size': final int size}
        when hash.length == 64 && size > 0 && size <= maxSize) {
      final width = _positive(json['width']);
      final height = _positive(json['height']);
      final known = width != null && height != null;
      return AcpLatePicture(
        hash: hash,
        size: size,
        at: _positive(json['at']),
        width: known ? width : null,
        height: known ? height : null,
      );
    }
    return null;
  }

  static int? _positive(Object? value) =>
      value is int && value > 0 ? value : null;

  /// No agent's message is larger.
  static const maxSize = 32 * 1024 * 1024;

  /// The name of the mark in a content block.
  static const field = 'latePicture';

  /// The SHA-256 of [data], in hex.
  final String hash;

  /// The length of [data].
  final int size;

  /// Helps the bridge to find it.
  final int? at;

  /// The width of the picture in pixels, if the bridge could tell.
  final int? width;

  /// The height of the picture in pixels, if the bridge could tell.
  final int? height;

  /// The picture in base64, as the agent sent it, or `null` until all of it is
  /// here.
  String? get data => _data;
  String? _data;

  /// Whether the host said that it does not have it any more.
  bool get isGone => _gone;
  var _gone = false;

  /// Whether a loader is at it, so that it comes soon.
  bool get isComing => _coming;
  var _coming = false;

  /// Whether there is still something to ask for.
  bool get isMissing => _data == null && !_gone;

  /// How much of [data] is here.
  int get received => _received;
  var _received = 0;
  final _pieces = <String>[];

  /// The pictures that widgets on screen show, or would, with how many do.
  static final _shown = <AcpLatePicture, int>{};
  static final _missed = _Changes();

  /// Tells when a picture that is missing comes on screen.
  static Listenable get missed => _missed;

  /// Whether it is on screen, or close to it. No other is loaded.
  bool get isShown => _shown.containsKey(this);

  /// Notes that a widget on screen shows this picture, until [hide].
  void show() {
    _shown.update(this, (count) => count + 1, ifAbsent: () => 1);
    // Widgets call this while they build.
    if (isMissing) scheduleMicrotask(_missed.notify);
  }

  /// Ends one [show].
  void hide() {
    final count = _shown[this] ?? 0;
    if (count > 1) {
      _shown[this] = count - 1;
    } else {
      _shown.remove(this);
    }
  }

  static final _changes = Expando<_Changes>('ACP late picture');

  /// Tells when the picture is here or gone, or [isComing] changes.
  Listenable get changes => _changes[this] ??= _Changes();

  void _changed() => _changes[this]?.notify();

  /// Notes whether a loader is at it.
  void setComing({required bool coming}) {
    if (_coming == coming) return;
    _coming = coming;
    _changed();
  }

  /// Adds the next [piece], and returns whether that was the last one.
  bool addPiece(String piece) {
    _pieces.add(piece);
    _received += piece.length;
    return _received >= size;
  }

  /// What is here, once that is all of it.
  String join() => _pieces.join();

  /// Drops what is here of it.
  void startOver() {
    _pieces.clear();
    _received = 0;
  }

  /// Takes [data], which has this [hash].
  void complete(String data) {
    startOver();
    _data = data;
    _gone = _coming = false;
    _changed();
  }

  /// Notes that the host does not have it any more.
  void markGone() {
    startOver();
    _gone = true;
    _coming = false;
    _changed();
  }

  /// The mark, for a copy of the conversation that is kept on the device.
  AcpJsonMap toJson() => <String, Object?>{
    'hash': hash,
    'size': size,
    'at': ?at,
    'width': ?width,
    'height': ?height,
  };

  /// The size of the picture once it is decoded, in bytes.
  int get decodedSize => size ~/ 4 * 3;
}

final class _Changes extends ChangeNotifier {
  void notify() => notifyListeners();
}
