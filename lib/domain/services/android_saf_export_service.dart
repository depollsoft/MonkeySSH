import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

/// Copies staged local files into an Android Storage Access Framework tree URI.
///
/// The native side handles `xyz.depollsoft.monkeyssh/saf_export` on a
/// background task queue and streams each file into a newly created document in
/// the chosen folder without overwriting existing files.
class AndroidSafExportService {
  /// Creates an [AndroidSafExportService] backed by [channel].
  const AndroidSafExportService({
    MethodChannel channel = const MethodChannel(
      'xyz.depollsoft.monkeyssh/saf_export',
    ),
  }) : _channel = channel;

  final MethodChannel _channel;

  /// Copies [files] into the Android SAF directory identified by [treeUri].
  ///
  /// Throws a [PlatformException] if the folder cannot be written to.
  Future<void> copyFilesToTree({
    required Uri treeUri,
    required List<File> files,
  }) async {
    if (files.isEmpty) {
      return;
    }
    await _channel.invokeMethod<void>('copyFilesToTree', {
      'treeUri': treeUri.toString(),
      'files': [
        for (final file in files)
          {'sourcePath': file.path, 'fileName': path.basename(file.path)},
      ],
    });
  }
}

/// Provider for [AndroidSafExportService].
final androidSafExportServiceProvider = Provider<AndroidSafExportService>(
  (ref) => const AndroidSafExportService(),
);
