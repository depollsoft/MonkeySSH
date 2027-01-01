import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, compute, defaultTargetPlatform, visibleForTesting;
import 'package:image/image.dart' as img;
import 'package:mime/mime.dart';
import 'package:path/path.dart' as path;

import '../models/acp_attachment.dart';
import 'serial_task_queue.dart';

/// Smaller copies of the photos in chat drafts.
///
/// A photo from a phone has 1 to 10 MB, and agents scale it down before the model
/// sees it. The app does that before the upload instead. The copy hangs on the
/// attachment itself, so it stays with it in saved, queued and restored drafts.
abstract final class AcpPhotoCopies {
  static final _work = Expando<Future<void>>('photoWork');
  static final _copies = Expando<AcpMemoryAttachmentCandidate>('photoCopy');
  static final _failed = Expando<bool>('photoFailed');

  /// One at a time: a decoded photo takes tens of megabytes.
  static final _queue = SerialTaskQueue();

  /// How long the next photo waits for one that does not get done, which may
  /// still get done later.
  @visibleForTesting
  static Duration turn = const Duration(seconds: 30);

  /// Starts on a smaller copy of [photo], and ends when it is there or the
  /// photo has to be sent as it is: a screenshot, an animation, a picture with
  /// transparency, a video, a broken file, or one that is small already.
  static Future<void> make(AcpAttachmentCandidate photo) =>
      _work[photo] ??= _start(photo);

  static Future<void> _start(AcpAttachmentCandidate photo) {
    final done = Completer<void>();
    unawaited(
      _queue.run(() {
        unawaited(
          _smallerCopy(photo)
              // After an error the original is sent.
              .then(
                (copy) => _copies[photo] = copy,
                onError: (Object _) {
                  _failed[photo] = true;
                },
              )
              .whenComplete(done.complete),
        );
        return done.future.timeout(turn, onTimeout: () {});
      }),
    );
    return done.future;
  }

  /// Tries [photo] again if the work on it ended with an error, as it does on
  /// an iPhone while the app is in the background.
  static void retryFailed(AcpAttachmentCandidate photo) {
    if (_failed[photo] ?? false) {
      _failed[photo] = null;
      _work[photo] = _start(photo);
    }
  }

  /// The work [make] started on [photo], or null if it was never asked to.
  static Future<void>? workOn(AcpAttachmentCandidate photo) => _work[photo];

  /// The copy of [candidate] once there is one, else [candidate].
  static AcpAttachmentCandidate current(AcpAttachmentCandidate candidate) =>
      _copies[candidate] ?? candidate;
}

/// The size to send a photo of [width] by [height] at, or null for a strip
/// that would become unreadable.
///
/// Agents keep at most 2,576 pixels on the long side. A panorama keeps more, so
/// that its short side stays readable, up to the 4,096 pixels that every phone
/// can decode in one piece.
@visibleForTesting
({int width, int height})? acpPhotoSize(int width, int height) {
  final long = math.max(width, height);
  final short = math.min(width, height);
  var scale = math.max(2576 / long, math.min(1288 / short, 4096 / long));
  if (scale >= 1) return (width: width, height: height);
  // JPEG decodes to eighths of its size without scaling. Take the eighth the
  // engine picks rather than let it enlarge the picture again.
  scale = math.min(scale, math.max(1, (scale * 8).round()) / 8);
  if (short * scale < 900) return null;
  return (width: (width * scale).round(), height: (height * scale).round());
}

/// The most pixels to decode at full size, at 4 bytes each or 8 for strong
/// colours. iPhones take photos of up to 48.8 million.
const _maxFullPixels = 50000000;

/// Whether [jpeg] can be decoded at a part of its size from the start.
///
/// A progressive one needs memory for all of its pixels first.
bool _isSequentialJpeg(Uint8List jpeg) {
  for (var at = 2; at + 3 < jpeg.length && jpeg[at] == 0xFF;) {
    final marker = jpeg[at + 1];
    if (marker == 0xC0 || marker == 0xC1) return true;
    if (marker == 0xC2 || marker == 0xDA) return false;
    at += 2 + (jpeg[at + 2] << 8 | jpeg[at + 3]);
  }
  return false;
}

Future<AcpMemoryAttachmentCandidate?> _smallerCopy(
  AcpAttachmentCandidate photo,
) async {
  final Uint8List? bytes;
  final List<int> header;
  switch (photo) {
    case AcpMemoryAttachmentCandidate():
      header = bytes = photo.bytes;
    case AcpLocalFileAttachmentCandidate(localPath: _?):
      bytes = null;
      header = await photo.openRead().first;
    default:
      return null;
  }
  final type = lookupMimeType('', headerBytes: header) ?? '';
  final isHeic = type.startsWith('image/hei');
  // What the Windows clipboard holds, whatever it is called.
  final isBitmap = header.length > 1 && header[0] == 0x42 && header[1] == 0x4D;
  final size = photo.sizeBytes!;
  final isTooLarge = size > kAcpAttachmentImageDisplayMaxBytes;
  final isPhoto = switch (type) {
    'image/jpeg' || 'image/webp' => true,
    // Mostly screenshots, but one over the limit could not be sent at all.
    'image/png' => isTooLarge,
    // Phones decode these at full size, which can take too much memory. On
    // Android, Flutter ends the app if the system cannot decode one.
    _ =>
      isBitmap ||
          isHeic &&
              !isTooLarge &&
              defaultTargetPlatform != TargetPlatform.android,
  };
  if (!isPhoto) return null;

  final buffer = bytes == null
      ? await ui.ImmutableBuffer.fromFilePath(
          (photo as AcpLocalFileAttachmentCandidate).localPath!,
        )
      : await ui.ImmutableBuffer.fromUint8List(bytes);
  final ui.ImageDescriptor picture;
  try {
    picture = await ui.ImageDescriptor.encoded(buffer);
  } finally {
    buffer.dispose();
  }
  final int width;
  final int height;
  final ByteData? pixels;
  try {
    // The size comes from the file and may be wrong, so check it before
    // memory is set aside for the pixels.
    if (picture.width * picture.height > _maxFullPixels) {
      if (type != 'image/jpeg') return null;
      final jpeg =
          bytes ??
          await File((photo as AcpLocalFileAttachmentCandidate).localPath!)
              .readAsBytes();
      if (!_isSequentialJpeg(jpeg)) return null;
    }
    final target = isBitmap
        ? (width: picture.width, height: picture.height)
        : acpPhotoSize(picture.width, picture.height);
    if (target == null) return null;
    (:width, :height) = target;
    // A photo of its final size is worth the work only at a high quality, or
    // if agents cannot read it.
    if (!isBitmap &&
        !isHeic &&
        width == picture.width &&
        size * 2 <= width * height) {
      return null;
    }
    final codec = await picture.instantiateCodec(
      targetWidth: width,
      targetHeight: height,
    );
    final ui.Image image;
    try {
      if (codec.frameCount > 1) return null;
      image = (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
    try {
      pixels = await image.toByteData(
        format: isBitmap ? ui.ImageByteFormat.png : ui.ImageByteFormat.rawRgba,
      );
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
  if (pixels == null) return null;
  AcpMemoryAttachmentCandidate copy(Uint8List bytes, String type) =>
      AcpMemoryAttachmentCandidate(
        name: path.setExtension(
          photo.name,
          type == 'image/png' ? '.png' : '.jpg',
        ),
        bytes: bytes,
        mimeType: type,
        inlineOnly: photo.inlineOnly,
      );
  if (isBitmap) {
    final png = copy(pixels.buffer.asUint8List(), 'image/png');
    return await _smallerCopy(png) ?? png;
  }
  final jpeg = await compute(_encodeJpeg, (
    pixels: TransferableTypedData.fromList([pixels]),
    width: width,
    height: height,
  ));
  // Agents cannot read HEIC, so its copy goes out even if it saves little.
  if (jpeg == null || (!isHeic && jpeg.length * 3 > size * 2)) return null;
  return copy(jpeg, 'image/jpeg');
}

/// [photo]'s RGBA pixels as a JPEG, or null if some of them are transparent.
Uint8List? _encodeJpeg(
  ({TransferableTypedData pixels, int width, int height}) photo,
) {
  final pixels = photo.pixels.materialize().asUint8List();
  // Without the alpha bytes the encoder is a good deal faster.
  for (var from = 0, to = 0; from < pixels.length; from += 4) {
    if (pixels[from + 3] != 255) return null;
    pixels[to++] = pixels[from];
    pixels[to++] = pixels[from + 1];
    pixels[to++] = pixels[from + 2];
  }
  return img.encodeJpg(
    img.Image.fromBytes(
      width: photo.width,
      height: photo.height,
      bytes: pixels.buffer,
    ),
    quality: 85,
    chroma: img.JpegChroma.yuv420,
  );
}
