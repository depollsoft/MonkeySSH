import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/domain/services/acp_photo_copies.dart';

/// A picture with a red top left quarter and grain, which keeps the file large.
img.Image _picture(int width, int height, {int channels = 3}) {
  final picture = img.Image(
    width: width,
    height: height,
    numChannels: channels,
  );
  final bytes = picture.toUint8List();
  var grain = 1;
  for (var i = 0, pixel = 0; i < bytes.length; i += channels, pixel++) {
    grain = (grain * 1103515245 + 12345) & 0x7fffffff;
    final red = pixel % width < width ~/ 2 && pixel < width * (height ~/ 2);
    bytes[i] = (red ? 200 : 40) + (grain >> 16) % 24;
    bytes[i + 1] = 40 + (grain >> 18) % 24;
    bytes[i + 2] = 40 + (grain >> 20) % 24;
    if (channels == 4) bytes[i + 3] = 255;
  }
  return picture;
}

/// Shared, because encoding this many pixels takes a test a second.
final _photo = img.encodeJpg(_picture(3200, 2400), quality: 98);

AcpMemoryAttachmentCandidate _pasted(
  Uint8List bytes, {
  String name = 'IMG_1.HEIC',
}) => AcpMemoryAttachmentCandidate(name: name, bytes: bytes);

Future<AcpMemoryAttachmentCandidate?> _copyOf(
  AcpAttachmentCandidate photo,
) async {
  await AcpPhotoCopies.make(photo);
  final copy = AcpPhotoCopies.current(photo);
  return identical(copy, photo) ? null : copy as AcpMemoryAttachmentCandidate;
}

/// A 32-bit bitmap as the Windows clipboard gives it: the bottom row first,
/// with 0 in every fourth byte.
Uint8List _clipboardBitmap(img.Image picture) {
  final data = ByteData(54 + picture.width * picture.height * 4)
    ..setUint16(0, 0x424D)
    ..setUint32(10, 54, Endian.little)
    ..setUint32(14, 40, Endian.little)
    ..setInt32(18, picture.width, Endian.little)
    ..setInt32(22, picture.height, Endian.little)
    ..setUint16(26, 1, Endian.little)
    ..setUint16(28, 32, Endian.little);
  data.setUint32(2, data.lengthInBytes, Endian.little);
  var at = 54;
  for (var y = picture.height - 1; y >= 0; y--) {
    for (var x = 0; x < picture.width; x++, at += 4) {
      final pixel = picture.getPixel(x, y);
      data
        ..setUint8(at, pixel.b.toInt())
        ..setUint8(at + 1, pixel.g.toInt())
        ..setUint8(at + 2, pixel.r.toInt());
    }
  }
  return data.buffer.asUint8List();
}

/// Registers tests of the smaller copies of photos in chat drafts.
void registerDomainServicesAcpPhotoCopiesTests() {
  group('acp_photo_copies', () {
    test('a photo is sent upright, at the size agents keep, without its '
        'location', () async {
      final exif = img.ExifData();
      // Taken upright, so its left edge is the top of the scene.
      exif.imageIfd.orientation = 6;
      exif.gpsIfd.data[1] = img.IfdValueAscii('N');
      final photo = _pasted(img.injectJpgExif(_photo, exif)!);
      final copy = (await _copyOf(photo))!;

      expect(copy.name, 'IMG_1.jpg');
      expect(copy.mimeType, 'image/jpeg');
      expect(copy.sizeBytes, lessThan(photo.sizeBytes! ~/ 3));
      final sent = img.decodeJpg(copy.bytes)!;
      expect((sent.width, sent.height), (1800, 2400));
      expect(sent.exif.isEmpty, isTrue);
      expect(sent.getPixel(1700, 100).r, greaterThan(180));
      expect(sent.getPixel(100, 100).r, lessThan(80));
    });

    test('sizes keep the short side readable and never grow', () {
      expect(acpPhotoSize(4032, 3024), (width: 2520, height: 1890));
      expect(acpPhotoSize(3000, 4000), (width: 1875, height: 2500));
      expect(acpPhotoSize(8064, 6048), (width: 2576, height: 1932));
      expect(acpPhotoSize(640, 480), (width: 640, height: 480));
      expect(acpPhotoSize(2576, 100), (width: 2576, height: 100));
      // Panoramas.
      expect(acpPhotoSize(9000, 3000), (width: 3375, height: 1125));
      expect(acpPhotoSize(16382, 3784), (width: 4096, height: 946));
      // Rounded to an eighth, this one would be too low.
      expect(acpPhotoSize(10240, 2250), isNull);
      // A page scrolled into one picture.
      expect(acpPhotoSize(1080, 12000), isNull);
    });

    test('leaves alone what is no photo or small already', () async {
      final screenshot = img.encodePng(_picture(3000, 100));
      final small = img.encodeJpg(_picture(800, 600), quality: 60);
      final clear = _picture(600, 600, channels: 4)
        ..setPixelRgba(9, 9, 0, 0, 0, 0);
      final moving = _picture(300, 300)..addFrame(_picture(300, 300));
      for (final bytes in [
        screenshot,
        small,
        img.encodeWebP(clear),
        img.encodeWebP(moving),
        img.encodeGif(moving),
        Uint8List.sublistView(_photo, 0, 300),
        Uint8List.fromList('no picture'.codeUnits),
      ]) {
        expect(await _copyOf(_pasted(bytes)), isNull);
      }
      expect(
        await _copyOf(_pasted(img.encodeWebP(_picture(600, 600)))),
        isNotNull,
      );
    });

    test('a PNG over the limit is sent as a photo', () async {
      final png = img.encodePng(_picture(3200, 2400));
      expect(png.length, greaterThan(kAcpAttachmentImageDisplayMaxBytes));
      final copy = (await _copyOf(_pasted(png).asInlineOnly()))!;
      expect((copy.mimeType, copy.inlineOnly), ('image/jpeg', true));
    });

    test('a bitmap from the Windows clipboard becomes the same picture as '
        'PNG', () async {
      final picture = _picture(40, 30);
      final copy = (await _copyOf(_pasted(_clipboardBitmap(picture))))!;
      expect((copy.name, copy.mimeType), ('IMG_1.png', 'image/png'));
      final sent = img.decodePng(copy.bytes)!;
      expect(
        [for (final pixel in sent) (pixel.r, pixel.g, pixel.b, pixel.a)],
        [for (final pixel in picture) (pixel.r, pixel.g, pixel.b, 255)],
      );
    });

    test('does not decode more pixels at full size than fit in '
        'memory', () async {
      // 64 million pixels in 8 MB, at one bit each.
      const side = 8000;
      final bitmap = Uint8List(62 + side * side ~/ 8);
      ByteData.sublistView(bitmap)
        ..setUint16(0, 0x424D)
        ..setUint32(2, bitmap.length, Endian.little)
        ..setUint32(10, 62, Endian.little)
        ..setUint32(14, 40, Endian.little)
        ..setInt32(18, side, Endian.little)
        ..setInt32(22, side, Endian.little)
        ..setUint16(26, 1, Endian.little)
        ..setUint16(28, 1, Endian.little);
      expect(await _copyOf(_pasted(bitmap)), isNull);

      final folder = await Directory.systemTemp.createTemp('photo');
      addTearDown(() => folder.delete(recursive: true));
      // A JPEG that claims to be larger than it is. A second try shows that
      // it was decoded as a progressive one, which fails.
      Future<(bool, int)> decode(int frame) async {
        final jpeg = img.encodeJpg(_picture(700, 700), quality: 98);
        var at = 2;
        while (jpeg[at + 1] != 0xC0) {
          at += 2 + (jpeg[at + 2] << 8 | jpeg[at + 3]);
        }
        jpeg[at + 1] = frame;
        ByteData.sublistView(jpeg)
          ..setUint16(at + 5, side)
          ..setUint16(at + 7, side);
        final file = File('${folder.path}/$frame.jpg')..writeAsBytesSync(jpeg);
        var reads = 0;
        final photo = AcpAttachmentCandidate.localFile(
          name: 'a.jpg',
          openRead: () {
            reads++;
            return file.openRead();
          },
          sizeBytes: jpeg.length,
          localPath: file.path,
        );
        await AcpPhotoCopies.make(photo);
        AcpPhotoCopies.retryFailed(photo);
        await AcpPhotoCopies.workOn(photo);
        return (!identical(AcpPhotoCopies.current(photo), photo), reads);
      }

      expect(await decode(0xC2), (false, 1));
      // A phone's photo of that size is decoded at a part of it.
      expect(await decode(0xC0), (true, 1));
    });

    group('a prompt', () {
      Future<List<AcpContentBlock>> prepare(
        AcpAttachmentCandidate photo, {
        bool image = true,
        AcpAttachmentCancellationToken? token,
        Duration wait = const Duration(minutes: 1),
      }) => AcpAttachmentPreparationService(photoCopyWait: wait).prepare(
        draft: AcpPromptDraft([AcpAttachmentDraft(candidate: photo)]),
        capabilities: AcpPromptCapabilities(
          image: image,
          embeddedContext: true,
        ),
        cancellationToken: token,
      );

      test('waits for the smaller copy, which a file keeps too', () async {
        final folder = await Directory.systemTemp.createTemp('photo');
        addTearDown(() => folder.delete(recursive: true));
        final file = File('${folder.path}/a.jpg')..writeAsBytesSync(_photo);
        final photo = AcpAttachmentCandidate.localFile(
          name: 'a.jpg',
          openRead: file.openRead,
          sizeBytes: _photo.length,
          localPath: file.path,
        );
        unawaited(AcpPhotoCopies.make(photo));
        final block = (await prepare(photo)).single as AcpImageContent;
        expect(block.mimeType, 'image/jpeg');
        expect(block.data.length, lessThan(_photo.length ~/ 2));
      });

      // The copy that does not come stands for an iPhone app in the background.
      ({AcpAttachmentCandidate photo, void Function() end}) stuck() {
        final never = StreamController<List<int>>();
        var reads = 0;
        final photo = AcpAttachmentCandidate.localFile(
          name: 'a.jpg',
          openRead: () =>
              reads++ == 0 ? never.stream : Stream.value(const [0xFF, 0xD8]),
          sizeBytes: 2,
          localPath: 'a.jpg',
        );
        unawaited(AcpPhotoCopies.make(photo));
        return (photo: photo, end: () => unawaited(never.close()));
      }

      test('takes the original if the copy does not come', () async {
        final (:photo, :end) = stuck();
        await Future<void>.delayed(Duration.zero);
        final block = (await prepare(photo, wait: Duration.zero)).single;
        expect((block as AcpImageContent).data, '/9g=');
        end();
      });

      test('tries a photo again whose copy failed before', () async {
        final folder = await Directory.systemTemp.createTemp('photo');
        addTearDown(() => folder.delete(recursive: true));
        final file = File('${folder.path}/a.jpg')..writeAsBytesSync(_photo);
        var reads = 0;
        final photo = AcpAttachmentCandidate.localFile(
          name: 'a.jpg',
          openRead: () => reads++ == 0
              ? Stream.error(StateError('in the background'))
              : file.openRead(),
          sizeBytes: _photo.length,
          localPath: file.path,
        );
        await AcpPhotoCopies.make(photo);
        expect(AcpPhotoCopies.current(photo), same(photo));
        final block = (await prepare(photo)).single as AcpImageContent;
        expect(block.data.length, lessThan(_photo.length ~/ 2));
      });

      test('does not decode HEIC on Android, where that can end the '
          'app', () async {
        // This one is broken. A second try shows that it was decoded.
        Future<int> triesOn(TargetPlatform platform) async {
          debugDefaultTargetPlatformOverride = platform;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          final heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0];
          var reads = 0;
          final photo = AcpAttachmentCandidate.localFile(
            name: 'a.heic',
            openRead: () {
              reads++;
              return Stream.value(heic);
            },
            sizeBytes: heic.length,
            localPath: 'missing.heic',
            mimeType: 'image/heic',
          );
          await AcpPhotoCopies.make(photo);
          AcpPhotoCopies.retryFailed(photo);
          await AcpPhotoCopies.workOn(photo);
          expect(AcpPhotoCopies.current(photo), same(photo));
          return reads;
        }

        expect(await triesOn(TargetPlatform.android), 1);
        expect(await triesOn(TargetPlatform.iOS), 2);
      });

      test('gets smaller photos after one that is never done', () async {
        AcpPhotoCopies.turn = const Duration(milliseconds: 50);
        addTearDown(() => AcpPhotoCopies.turn = const Duration(seconds: 30));
        final (photo: _, :end) = stuck();
        final photo = _pasted(_photo);
        unawaited(AcpPhotoCopies.make(photo));
        final block = (await prepare(photo)).single as AcpImageContent;
        expect(block.data.length, lessThan(_photo.length ~/ 2));
        end();
      });

      test('can be cancelled while a copy is made', () async {
        final (:photo, :end) = stuck();
        final token = AcpAttachmentCancellationToken();
        final prompt = prepare(photo, token: token);
        token.cancel();
        await expectLater(
          prompt,
          throwsA(
            isA<AcpAttachmentException>().having(
              (error) => error.failure,
              'failure',
              AcpAttachmentFailure.cancelled,
            ),
          ),
        );
        end();
      });

      test('gives an agent that takes no pictures the original', () async {
        final bytes = img.encodeJpg(_picture(700, 700), quality: 98);
        final photo = _pasted(bytes, name: 'a.jpg');
        expect(await _copyOf(photo), isNotNull);
        final block = (await prepare(photo, image: false)).single;
        expect(
          (block as AcpResourceContent).resource.toJson()['uri'],
          endsWith('a.jpg'),
        );
        expect(
          (block.resource as AcpBlobResource).blob.length,
          greaterThan(bytes.length),
        );
      });
    });

    test('photos are made smaller one after the other', () async {
      final order = <int>[];
      final photos = [
        for (var i = 0; i < 3; i++)
          _pasted(
            i == 0 ? _photo : img.encodeJpg(_picture(700, 700), quality: 98),
          ),
      ];
      await Future.wait([
        for (final (i, photo) in photos.indexed)
          AcpPhotoCopies.make(photo).then((_) => order.add(i)),
      ]);
      expect(order, [0, 1, 2]);
    });
  });
}
