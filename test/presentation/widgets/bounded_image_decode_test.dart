import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/bounded_image_decode.dart';

/// A 2x2 PNG.
final _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=',
);

void main() {
  group('boundedImageDecodeSize', () {
    test('keeps a small image at its own size', () {
      expect(boundedImageDecodeSize((width: 100, height: 50)), (
        width: 100,
        height: 50,
      ));
    });

    test('fits the width it is given, keeping the aspect ratio', () {
      expect(
        boundedImageDecodeSize((width: 2000, height: 1000), maxWidth: 1000),
        (width: 1000, height: 500),
      );
    });

    test('never scales an image up to the width it is given', () {
      expect(
        boundedImageDecodeSize((width: 300, height: 200), maxWidth: 1200),
        (width: 300, height: 200),
      );
    });

    test('caps the longer edge of a very tall image', () {
      final size = boundedImageDecodeSize((
        width: 1000,
        height: 50000,
      ), maxWidth: 1080)!;
      expect(size.height, kAcpMaxImageDecodeDimension);
      expect(size.width, 82);
    });

    test('caps the total pixels of a large square image', () {
      final size = boundedImageDecodeSize((width: 9000, height: 9000))!;
      expect(
        size.width * size.height,
        lessThanOrEqualTo(kAcpMaxImageDecodePixels),
      );
      expect(size.width, size.height);
    });

    test('refuses an image that declares too many pixels to decode', () {
      expect(boundedImageDecodeSize((width: 20000, height: 20000)), isNull);
      expect(
        kAcpMaxDecodableSourcePixels,
        lessThan(20000 * 20000),
        reason: 'the case above has to be over the limit',
      );
    });

    test('refuses an empty size', () {
      expect(boundedImageDecodeSize((width: 0, height: 10)), isNull);
      expect(boundedImageDecodeSize((width: 10, height: 0)), isNull);
    });
  });

  group('readEncodedImageSize', () {
    testWidgets('reads the size from a PNG header', (tester) async {
      final size = await tester.runAsync(() => readEncodedImageSize(_pngBytes));
      expect(size, (width: 2, height: 2));
    });

    testWidgets('returns null for bytes that are not an image', (tester) async {
      final size = await tester.runAsync(
        () => readEncodedImageSize(Uint8List.fromList(utf8.encode('hello'))),
      );
      expect(size, isNull);
    });
  });
}
