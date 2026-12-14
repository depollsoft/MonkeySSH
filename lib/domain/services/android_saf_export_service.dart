import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

/// Per-file outcome returned by [AndroidSafExportService.copyFilesToTree].
class AndroidSafFileExportResult {
  /// Creates a per-file export outcome.
  const AndroidSafFileExportResult({required this.saved, this.errorCode});

  /// Whether the file was written into the chosen SAF folder.
  final bool saved;

  /// Sanitized native error code when [saved] is false.
  final String? errorCode;
}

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

  /// Copies [files] into the Android SAF directory identified by [treeUri] and
  /// returns one [AndroidSafFileExportResult] per input file in the same order.
  ///
  /// Throws a [PlatformException] if the destination URI is invalid or the
  /// platform response is malformed.
  Future<List<AndroidSafFileExportResult>> copyFilesToTree({
    required Uri treeUri,
    required List<File> files,
  }) async {
    if (files.isEmpty) {
      return const [];
    }
    final response = await _channel.invokeMethod<Object>('copyFilesToTree', {
      'treeUri': treeUri.toString(),
      'files': [
        for (final file in files)
          {'sourcePath': file.path, 'fileName': path.basename(file.path)},
      ],
    });
    if (response is! List<Object?> || response.length != files.length) {
      throw PlatformException(
        code: 'invalid_saf_export_result',
        message: 'Unexpected SAF export response',
      );
    }
    return [
      for (final entry in response)
        switch (entry) {
          final Map<Object?, Object?> map when map['saved'] is bool =>
            AndroidSafFileExportResult(
              saved: map['saved']! as bool,
              errorCode: map['errorCode'] as String?,
            ),
          _ => throw PlatformException(
            code: 'invalid_saf_export_result',
            message: 'Malformed SAF export outcome entry',
          ),
        },
    ];
  }
}

/// Provider for [AndroidSafExportService].
final androidSafExportServiceProvider = Provider<AndroidSafExportService>(
  (ref) => const AndroidSafExportService(),
);
