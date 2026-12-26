import 'dart:async';

import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';

/// Uploads attachments to `/uploads`, each once [gate] opens.
class GatedAttachmentUploader implements AcpAttachmentUploader {
  /// Creates an uploader that waits for [gate], when there is one.
  GatedAttachmentUploader({this.gate, this.started});

  /// Holds back every upload.
  final Completer<void>? gate;

  /// Completes when the first upload starts.
  final Completer<void>? started;

  @override
  Future<AcpUploadedAttachment> upload({
    required String originalName,
    required String mimeType,
    required Stream<List<int>> stream,
    required int? totalBytes,
    required int maxBytes,
    required int attachmentIndex,
    required int attachmentCount,
    required AcpAttachmentCancellationToken cancellationToken,
    void Function(AcpAttachmentUploadProgress progress)? onProgress,
  }) async {
    onProgress?.call(
      AcpAttachmentUploadProgress(
        attachmentIndex: attachmentIndex,
        attachmentCount: attachmentCount,
        bytesTransferred: 5,
        totalBytes: 10,
      ),
    );
    if (started?.isCompleted == false) started!.complete();
    await gate?.future;
    if (cancellationToken.isCancelled) {
      throw const AcpAttachmentException(
        AcpAttachmentFailure.cancelled,
        'cancelled',
      );
    }
    await stream.drain<void>();
    return AcpUploadedAttachment(
      remotePath: '/uploads/$originalName',
      displayName: originalName,
      sizeBytes: totalBytes ?? 0,
      mimeType: mimeType,
    );
  }
}
