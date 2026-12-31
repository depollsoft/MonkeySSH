import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// Capability a client lists in its hello when it restores tool cards that the
/// bridge sends as what changed since the last one of the same call.
const monkeyMuxAcpCardDeltasCapability = 'card_deltas';

/// The tool cards of one bridge channel that the bridge may send changes to.
///
/// Some agents send a tool's whole card again with every piece of its output.
/// The bridge (`remote/monkeymux/acp_card_deltas.go`) marks a frame that it may
/// build on with the slot to keep it in, and then sends the next card of that
/// call as parts: text to add, and ranges to take from the frame in the slot.
/// The bridge alone decides what is kept. [restore] undoes both on the frame's
/// bytes, so everything after it reads what a client without this is sent.
final class AcpCardLines {
  static const _slots = 8;
  static const _maxBytes = 128 * 1024;
  static final _mark = ascii.encode('"card":');

  /// How far into a frame the mark can be: MonkeyMux may have put fields of its
  /// own before it.
  static const _markWithin = 64;

  final _kept = List<({int sequence, Uint8List frame})?>.filled(_slots, null);

  /// How many frames were restored from parts.
  int restoredCount = 0;

  /// Returns [frame] as the bridge had it before it marked it or took it apart,
  /// or `null` if it builds on something that is not here. A frame without a
  /// mark is returned as it is.
  Uint8List? restore(Uint8List frame) {
    final at = _markIn(frame);
    if (at < 0) return frame;
    // A mark without parts ends at the first brace.
    final end = frame.indexWhere(
      (byte) => byte == 0x7d /* } */ || byte == 0x5b /* [ */,
      at + _mark.length,
    );
    if (end < 0 || end + 2 > frame.length) return null;
    final isWhole = frame[end] == 0x7d;
    final Object? mark;
    try {
      mark = isWhole
          ? jsonDecode(ascii.decode(_range(frame, at + _mark.length, end + 1)))
          : switch (jsonDecode(utf8.decode(frame))) {
              {'card': final Object? card} => card,
              _ => null,
            };
    } on FormatException {
      return null;
    }
    if (mark case {'slot': final int slot, 'sequence': final int sequence}
        when slot >= 0 && slot < _slots) {
      final Uint8List restored;
      if (isWhole) {
        final length = frame.length - end - 1;
        restored = Uint8List(length)
          ..[0] =
              0x7b // {
          ..setRange(1, length, frame, end + 2);
      } else if (_join(_kept[slot], mark) case final joined?) {
        restored = joined;
        restoredCount += 1;
      } else {
        return null;
      }
      if (restored.length > _maxBytes) return null;
      _kept[slot] = (sequence: sequence, frame: restored);
      if (at == 1) return restored;
      return Uint8List(at + restored.length - 1)
        ..setRange(0, at, frame)
        ..setRange(at, at + restored.length - 1, restored, 1);
    }
    return null;
  }

  /// [restore] for a frame that is text already.
  String? restoreText(String frame) {
    final head = frame.substring(0, math.min(frame.length, _markWithin));
    if (!head.contains('"card":')) return frame;
    final restored = restore(utf8.encode(frame));
    return restored == null ? null : utf8.decode(restored);
  }

  /// The frame that the parts in [mark] make out of [base], or `null` if they
  /// were not made for it.
  static Uint8List? _join(
    ({int sequence, Uint8List frame})? base,
    Map<Object?, Object?> mark,
  ) {
    final parts = mark['parts'];
    if (base == null || base.sequence != mark['base'] || parts is! List) {
      return null;
    }
    final joined = BytesBuilder(copy: false);
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      if (part is String) {
        joined.add(utf8.encode(part));
      } else {
        i += 1;
        final length = i < parts.length ? parts[i] : null;
        if (part is! int ||
            length is! int ||
            part < 0 ||
            length < 0 ||
            part > base.frame.length - length) {
          return null;
        }
        joined.add(_range(base.frame, part, part + length));
      }
      if (joined.length > _maxBytes) return null;
    }
    final frame = joined.takeBytes();
    final sum = getCrc32(frame).toRadixString(16).padLeft(8, '0');
    return sum == mark['sum'] ? frame : null;
  }

  static int _markIn(Uint8List frame) {
    final last = math.min(_markWithin, frame.length) - _mark.length;
    for (var at = 1; at <= last; at++) {
      var length = 0;
      while (length < _mark.length && frame[at + length] == _mark[length]) {
        length += 1;
      }
      if (length == _mark.length) return at;
    }
    return -1;
  }

  static Uint8List _range(Uint8List bytes, int from, int to) =>
      Uint8List.sublistView(bytes, from, to);
}
