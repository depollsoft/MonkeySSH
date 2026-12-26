import 'package:flutter/services.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_protocol.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_service.dart';

/// A device clipboard that keeps its entries in [stored].
class FakeKittyClipboardPlatform implements KittyClipboardPlatform {
  final stored = <String, Uint8List>{};
  final written = <List<KittyClipboardEntry>>[];
  bool failWrite = false;
  bool throwOnRead = false;

  /// Answers the next read, and only that one.
  Future<Uint8List?>? pendingRead;
  void Function()? onRead;

  @override
  Future<List<String>> availableTypes() async => stored.keys.toList();

  @override
  Future<Uint8List?> read(String mime) async {
    onRead?.call();
    if (throwOnRead) {
      throw PlatformException(code: 'denied');
    }
    final pending = pendingRead;
    pendingRead = null;
    return pending ?? stored[mime];
  }

  @override
  Future<List<String>?> write(List<KittyClipboardEntry> entries) async {
    written.add(entries);
    if (failWrite) {
      return null;
    }
    stored
      ..clear()
      ..addAll({for (final entry in entries) entry.mime: entry.data});
    return [for (final entry in entries) entry.mime];
  }

  @override
  Future<KittyClipboardPasteRead> readPasteSnapshot() async =>
      KittyClipboardPasteRead.snapshot(KittyClipboardSnapshot(stored));
}
