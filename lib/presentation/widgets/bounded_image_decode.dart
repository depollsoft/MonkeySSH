import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'acp_inline_image.dart'
    show
        kAcpMaxDecodableSourcePixels,
        kAcpMaxImageDecodeDimension,
        kAcpMaxImageDecodePixels;

/// Pixel size of an encoded image.
typedef ImagePixelSize = ({int width, int height});

/// Reads an encoded image's size from its header without decoding it.
///
/// Returns null when the bytes are not an image the engine can read.
Future<ImagePixelSize?> readEncodedImageSize(Uint8List bytes) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    return width <= 0 || height <= 0 ? null : (width: width, height: height);
  } on Object {
    return null;
  } finally {
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// The size to decode an image of [source] pixels at, or null when it
/// declares so many pixels it should not be decoded at all.
///
/// A small compressed file can declare an enormous bitmap. The result keeps
/// the aspect ratio and stays within [maxEdge], at most
/// [kAcpMaxImageDecodeDimension], on the longer edge,
/// [kAcpMaxImageDecodePixels] in total, and [maxWidth] when one is given.
ImagePixelSize? boundedImageDecodeSize(
  ImagePixelSize source, {
  double? maxWidth,
  int maxEdge = kAcpMaxImageDecodeDimension,
}) {
  final width = source.width;
  final height = source.height;
  if (width <= 0 || height <= 0) {
    return null;
  }
  final pixels = width * height;
  if (pixels > kAcpMaxDecodableSourcePixels) {
    return null;
  }
  var scale = 1.0;
  scale = math.min(
    scale,
    math.min(maxEdge, kAcpMaxImageDecodeDimension) / math.max(width, height),
  );
  scale = math.min(scale, math.sqrt(kAcpMaxImageDecodePixels / pixels));
  if (maxWidth != null && maxWidth > 0) {
    scale = math.min(scale, maxWidth / width);
  }
  return (
    width: math.max(1, (width * scale).round()),
    height: math.max(1, (height * scale).round()),
  );
}
