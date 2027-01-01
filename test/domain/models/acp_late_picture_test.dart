import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_late_picture.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

final _data = base64Encode(List.generate(30 * 1024, (index) => index % 251));
final _mark = {
  'hash': sha256.convert(utf8.encode(_data)).toString(),
  'size': _data.length,
  'at': 12,
  'width': 640,
  'height': 480,
};

Map<String, Object?> _block({Map<String, Object?>? mark, String data = ''}) => {
  'type': 'image',
  'mimeType': 'image/png',
  'data': data,
  AcpLatePicture.field: ?mark,
};

AcpImageContent _image({Map<String, Object?>? mark, String data = ''}) =>
    AcpContentBlock.fromJson(_block(mark: mark, data: data)) as AcpImageContent;

AcpImageContent _late() => _image(mark: _mark);

void main() {
  test('reads what stands for the picture', () {
    final image = _late();
    final picture = image.latePicture!;
    expect(picture.hash, _mark['hash']);
    expect((picture.size, picture.at), (_data.length, 12));
    expect((picture.width, picture.height), (640, 480));
    expect(picture.isMissing, isTrue);
    expect(image.data, isEmpty);
    expect(image.dataLength, _data.length);
    expect(image.extensions, isEmpty);
  });

  test('takes nothing else for a mark', () {
    for (final mark in <Map<String, Object?>>[
      {},
      {..._mark, 'hash': 'short'},
      {..._mark, 'size': 0},
      {..._mark, 'size': '100'},
      {..._mark, 'size': AcpLatePicture.maxSize + 1},
    ]) {
      expect(_image(mark: mark).latePicture, isNull, reason: '$mark');
    }
    // An image that has its data needs none.
    expect(_image(mark: _mark, data: _data).latePicture, isNull);
    final half = _image(mark: {..._mark, 'height': -1}).latePicture!;
    expect((half.width, half.height), (null, null));
  });

  test('a saved copy has the picture, or what stands for it', () async {
    final image = _late();
    // Without the picture, it says so, and what is here of it is left out.
    image.latePicture!.addPiece(_data.substring(0, 100));
    expect(image.toJson(), _block(mark: _mark));
    final again = AcpContentBlock.fromJson(
      (jsonDecode(jsonEncode(image.toJson())) as Map).cast(),
    ) as AcpImageContent;
    expect(again.data, isEmpty);
    expect(again.latePicture!.isMissing, isTrue);
    expect(again.latePicture!.received, 0);

    image.latePicture!.complete(_data);
    expect(image.toJson(), _block(data: _data));
    // It is written on another isolate, while a widget listens.
    void listener() {}
    image.latePicture!
      ..changes.addListener(listener)
      ..show();
    expect(jsonDecode(await compute(_encode, image)), _block(data: _data));
    image.latePicture!
      ..hide()
      ..changes.removeListener(listener);
  });

  test('one that is gone is asked for again after a restart', () {
    final image = _late()..latePicture!.markGone();
    expect(image.toJson(), _block(mark: _mark));
  });

  test('counts for the limits before it is here', () {
    final late = _late();
    final before = approximateContentBlockBytes(late);
    expect(before, approximateContentBlockBytes(_image(data: _data)));
    late.latePicture!.complete(_data);
    expect(approximateContentBlockBytes(late), before);
  });

  test('is the same image as the one with its data', () {
    final whole = _image(data: _data);
    expect(_late().matches(whole), isTrue);
    expect(whole.matches(_late()), isTrue);
    expect(_late().matches(_late()), isTrue);
    expect((_late()..latePicture!.complete(_data)).matches(whole), isTrue);
    expect(whole.matches(_image(data: _data)), isTrue);

    final other = _data.replaceRange(0, 1, 'x');
    expect(whole.matches(_image(data: other)), isFalse);
    expect(_late().matches(_image(data: '${_data}AAAA')), isFalse);
    expect(
      _late().matches(AcpImageContent(data: _data, mimeType: 'image/jpeg')),
      isFalse,
    );
    final sameSize = {..._mark, 'hash': 'f' * 64};
    expect(_late().matches(_image(mark: sameSize)), isFalse);
  });

  test('is shown for as long as one widget shows it', () async {
    final picture = _late().latePicture!;
    var missed = 0;
    void listener() => missed++;
    AcpLatePicture.missed.addListener(listener);
    addTearDown(() => AcpLatePicture.missed.removeListener(listener));
    picture
      ..show()
      ..show()
      ..hide();
    expect(picture.isShown, isTrue);
    // Not while the widget builds.
    expect(missed, 0);
    await Future<void>.delayed(Duration.zero);
    expect(missed, greaterThan(0));
    picture.hide();
    expect(picture.isShown, isFalse);

    missed = 0;
    picture
      ..complete(_data)
      ..show()
      ..hide();
    await Future<void>.delayed(Duration.zero);
    expect(missed, 0);
  });

  group('in a chat', () {
    AcpContentChunkUpdate chunk(AcpContentBlock block, {String? id}) =>
        AcpContentChunkUpdate(
          kind: 'user_message_chunk',
          content: block,
          messageId: id,
        );

    test('a distinct image of the same length is not a prompt echo', () {
      final other = _image(data: _data.replaceRange(0, 1, 'x'));
      final timeline = AcpTimelineBuilder()
        ..apply(
          chunk(_late(), id: 'monkeymux-input-1'),
          recordTimestamps: false,
        )
        ..apply(chunk(other, id: 'agent-1'));
      final images = timeline
          .snapshot()
          .entries
          .whereType<AcpMessageEntry>()
          .expand((entry) => entry.content)
          .whereType<AcpImageContent>();
      expect(images, hasLength(2));
      expect(_late().matches(other), isFalse);
      expect(other.matches(_late()), isFalse);
    });

    test('a prompt shows once when its echo has the picture', () {
      // What the bridge kept of a prompt, and then what the agent sends back.
      final timeline = AcpTimelineBuilder()
        ..apply(
          chunk(_late(), id: 'monkeymux-input-1'),
          recordTimestamps: false,
        )
        ..apply(
          chunk(const AcpTextContent('Look'), id: 'monkeymux-input-1'),
          recordTimestamps: false,
        )
        ..apply(chunk(_image(data: _data), id: 'agent-1'))
        ..apply(chunk(const AcpTextContent('Look'), id: 'agent-1'))
        ..apply(
          const AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('I see'),
          ),
        );
      final prompts = timeline
          .snapshot()
          .entries
          .whereType<AcpMessageEntry>()
          .where((entry) => entry.role == AcpMessageRole.user);
      expect(prompts, hasLength(1));
      expect(
        prompts.single.content.whereType<AcpImageContent>().single.data,
        _data,
      );
    });

    test('partial tool results keep distinct images of the same length', () {
      AcpToolCallEntry part(AcpImageContent image, {int index = 0}) =>
          AcpToolCallEntry(
            toolCallId: 'shot',
            order: 0,
            content: [
              AcpToolContentBlock(content: image, meta: {'index': index}),
            ],
          );

      final earlier = part(_late());
      final different = _image(data: _data.replaceRange(0, 1, 'x'));
      for (final later in [
        part(_image(mark: {..._mark, 'hash': 'f' * 64})),
        part(different),
        part(_late(), index: 1),
      ]) {
        expect(later.hasWholeContent, isFalse);
        expect(earlier.continuedBy(later).content, hasLength(2));
        expect(later.continuedBy(earlier).content, hasLength(2));
      }
      for (final same in [part(_late()), part(_image(data: _data))]) {
        expect(earlier.continuedBy(same).content, hasLength(1));
        expect(same.continuedBy(earlier).content, hasLength(1));
      }
    });

    test('a tool call that goes on has each picture once', () {
      AcpToolCallEntry call(List<AcpImageContent> images) {
        final timeline = AcpTimelineBuilder()
          ..apply(
            AcpToolCallUpdate(
              toolCallId: 'shot',
              isInitial: true,
              title: 'Screenshot',
              content: [
                for (final image in images) AcpToolContentBlock(content: image),
              ],
            ),
          );
        return timeline.snapshot().entries.single as AcpToolCallEntry;
      }

      final next = _image(data: 'AAAA');
      for (final (earlier, later) in [
        (_late(), _image(data: _data)),
        (_image(data: _data), _late()),
        (_late(), _late()),
      ]) {
        final joined = call([earlier]).continuedBy(call([later, next]));
        expect(joined.content, hasLength(2));
      }
    });
  });
}

String _encode(AcpImageContent image) => jsonEncode(image.toJson());
