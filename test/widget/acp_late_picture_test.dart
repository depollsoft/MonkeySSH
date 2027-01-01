import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart' as domain;
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_late_picture.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as domain;
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/scroll_anchoring_sliver_list.dart';

import '../support/fake_acp_session_manager.dart';

List<int> _chunk(String type, List<int> data) {
  final body = [...ascii.encode(type), ...data];
  var crc = 0xffffffff;
  for (final byte in body) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  final frame = ByteData(8)
    ..setUint32(0, data.length)
    ..setUint32(4, crc ^ 0xffffffff);
  final bytes = frame.buffer.asUint8List();
  return [...bytes.take(4), ...body, ...bytes.skip(4)];
}

/// A grey PNG of [width] by [height] pixels, in base64.
String _png(int width, int height) => base64Encode([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, //
  ..._chunk('IHDR', [
    ...(ByteData(8)
          ..setUint32(0, width)
          ..setUint32(4, height))
        .buffer
        .asUint8List(),
    8, 0, 0, 0, 0, //
  ]),
  ..._chunk('IDAT', zlib.encode(Uint8List((width + 1) * height))),
  ..._chunk('IEND', const []),
]);

final _data = _png(640, 480);
final _hash = sha256.convert(utf8.encode(_data)).toString();

AcpLatePicture _picture({bool sized = true}) => AcpLatePicture(
  hash: _hash,
  size: _data.length,
  width: sized ? 640 : null,
  height: sized ? 480 : null,
);

domain.AcpImageContent _late() => domain.AcpImageContent(
  data: '',
  mimeType: 'image/png',
  latePicture: _picture(),
);

void main() {
  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  Widget wrap(Widget child, {bool onScreen = true}) => MaterialApp(
    theme: FluttyTheme.dark,
    home: Material(
      child: TickerMode(
        enabled: onScreen,
        child: Center(child: child),
      ),
    ),
  );

  AcpImageContent image(AcpLatePicture picture, {String? uri}) =>
      AcpImageContent(latePicture: picture, mimeType: 'image/png', uri: uri);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
  }

  final inline = find.byType(AcpInlineImage);
  final spinner = find.byType(CircularProgressIndicator);
  final missing = find.text('Image not available');

  testWidgets('a picture takes its place before it comes', (tester) async {
    final picture = _picture();
    final content = image(picture);
    Widget row({bool arriving = false}) => wrap(
      Builder(
        builder: (context) {
          if (arriving && picture.isMissing) picture.complete(_data);
          return AcpInlineImage(image: content);
        },
      ),
    );
    await tester.pumpWidget(row());
    await tester.pump();
    // Nobody can ask the host for it: no wait without an end.
    expect(missing, findsOneWidget);
    expect(spinner, findsNothing);
    final size = tester.getSize(inline);
    expect(size.aspectRatio, closeTo(640 / 480, 0.01));

    picture.setComing(coming: true);
    await tester.pump();
    expect(spinner, findsOneWidget);
    expect(missing, findsNothing);
    expect(tester.getSize(inline), size);

    picture.setComing(coming: false);
    await tester.pump();
    expect(missing, findsOneWidget);

    // Deliver during the rebuild so the frame precedes the async decode.
    await tester.pumpWidget(row(arriving: true));
    expect(find.byType(Image), findsNothing);
    expect(tester.getSize(inline), size);
    await settle(tester);
    expect(find.byType(Image), findsOneWidget);
    expect(missing, findsNothing);
    expect(tester.getSize(inline), size);

    // It is there at once when the message comes back on screen.
    await tester.pumpWidget(wrap(const SizedBox()));
    await tester.pumpWidget(wrap(AcpInlineImage(image: image(picture))));
    expect(tester.getSize(inline), size);
    await settle(tester);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('a small place says so without an overflow', (tester) async {
    final picture = AcpLatePicture(hash: _hash, size: 9, width: 24, height: 12);
    await tester.pumpWidget(wrap(AcpInlineImage(image: image(picture))));
    await tester.pump();
    expect(tester.getSize(inline), const Size(24, 12));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a picture that is gone says so', (tester) async {
    final picture = _picture(sized: false);
    await tester.pumpWidget(wrap(AcpInlineImage(image: image(picture))));
    await tester.pump();
    picture
      ..setComing(coming: true)
      ..markGone();
    await tester.pump();
    expect(find.text('Image failed to load'), findsOneWidget);
    expect(spinner, findsNothing);

    // Unless its file is there.
    final asked = <String?>[];
    await tester.pumpWidget(
      wrap(
        AcpInlineImage(
          key: UniqueKey(),
          image: image(picture, uri: 'file:///tmp/shot.png'),
          resolver: (image) async {
            asked.add(image.uri);
            return base64Decode(_data);
          },
        ),
      ),
    );
    await settle(tester);
    expect(asked, ['file:///tmp/shot.png']);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('a picture is wanted only while it can be seen', (tester) async {
    final (picture, other) = (_picture(), _picture());
    Future<void> show(AcpLatePicture picture, {bool onScreen = true}) =>
        tester.pumpWidget(
          wrap(AcpInlineImage(image: image(picture)), onScreen: onScreen),
        );
    // Such as a chat behind another screen.
    await show(picture, onScreen: false);
    expect(picture.isShown, isFalse);
    await show(picture);
    expect(picture.isShown, isTrue);
    await show(picture, onScreen: false);
    expect(picture.isShown, isFalse);
    await show(picture);
    await show(other);
    expect((picture.isShown, other.isShown), (false, true));
    await tester.pumpWidget(wrap(const SizedBox()));
    expect(other.isShown, isFalse);
  });

  testWidgets('one tall tool result only requests pictures near the viewport', (
    tester,
  ) async {
    final pictures = List.generate(12, (_) => _picture());
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final result = SizedBox(
      width: 320,
      height: 240,
      child: SingleChildScrollView(
        controller: scroll,
        child: Column(
          children: [
            for (final picture in pictures)
              AcpInlineImage(image: image(picture)),
          ],
        ),
      ),
    );
    await tester.pumpWidget(wrap(result));
    expect(inline, findsNWidgets(pictures.length));
    expect(pictures.first.isShown, isTrue);
    expect(pictures.last.isShown, isFalse);
    expect(pictures.where((it) => it.isShown).length, lessThanOrEqualTo(3));

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(pictures.first.isShown, isFalse);
    expect(pictures.last.isShown, isTrue);
    expect(pictures.where((it) => it.isShown).length, lessThanOrEqualTo(3));

    await tester.pumpWidget(wrap(result, onScreen: false));
    expect(pictures.any((it) => it.isShown), isFalse);
    scroll.jumpTo(0);
    await tester.pump();
    expect(pictures.any((it) => it.isShown), isFalse);

    await tester.pumpWidget(wrap(result));
    expect(pictures.first.isShown, isTrue);
    expect(pictures.last.isShown, isFalse);
  });

  testWidgets('a picture moves into view as the content above it shrinks', (
    tester,
  ) async {
    final picture = _picture();
    final height = ValueNotifier<double>(1000);
    addTearDown(height.dispose);
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 320,
          height: 240,
          child: SingleChildScrollView(
            child: Column(
              children: [
                ValueListenableBuilder(
                  valueListenable: height,
                  builder: (_, value, _) => SizedBox(height: value),
                ),
                AcpInlineImage(image: image(picture)),
              ],
            ),
          ),
        ),
      ),
    );
    // Let the placeholder settle before changing only its sibling.
    await tester.pump();
    expect(picture.isShown, isFalse);
    height.value = 0;
    await tester.pump();
    expect(picture.isShown, isTrue);
    height.value = 1000;
    await tester.pump();
    expect(picture.isShown, isFalse);
  });

  for (final nested in [false, true]) {
    final sibling = nested ? 'within a row' : 'between rows';
    testWidgets('a cached picture follows a resize $sibling', (tester) async {
      final picture = _picture();
      final scroll = ScrollController();
      final height = ValueNotifier<double>(420);
      addTearDown(scroll.dispose);
      addTearDown(height.dispose);
      final changing = ValueListenableBuilder<double>(
        valueListenable: height,
        builder: (_, value, _) => SizedBox(height: value),
      );
      const spacer = SizedBox(height: 120);
      final photo = AcpInlineImage(image: image(picture));
      final row = Column(
        children: [
          if (nested) changing else spacer,
          if (nested) RepaintBoundary(child: photo) else photo,
        ],
      );
      final list = SizedBox(
        width: 320,
        height: 240,
        child: CustomScrollView(
          controller: scroll,
          slivers: [
            ScrollAnchoringSliverList(
              delegate: SliverChildBuilderDelegate(
                (_, index) => switch (index) {
                  0 => nested ? spacer : changing,
                  1 => row,
                  _ => const SizedBox(height: 1200),
                },
                childCount: 3,
              ),
            ),
          ],
        ),
      );

      // Paint the row once, then leave it cached with the picture beyond
      // the loading margin. The list can now move it without repainting.
      await tester.pumpWidget(wrap(list));
      scroll.jumpTo(420);
      await tester.pumpAndSettle();
      expect(picture.isShown, isTrue);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(picture.isShown, isFalse);
      expect(find.byType(AcpInlineImage, skipOffstage: false), findsOneWidget);

      height.value = 20;
      await tester.pump();
      expect(scroll.offset, 0);
      expect(
        tester.getTopLeft(inline).dy -
            tester.getTopLeft(find.byWidget(list)).dy,
        140,
      );
      expect(picture.isShown, isTrue);
      height.value = 420;
      await tester.pump();
      expect(picture.isShown, isFalse);

      await tester.pumpWidget(wrap(list, onScreen: false));
      height.value = 20;
      await tester.pump();
      expect(picture.isShown, isFalse);
      await tester.pumpWidget(wrap(list));
      expect(picture.isShown, isTrue);

      // Remove the picture while a check from the scroll is pending.
      scroll.jumpTo(1);
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
      expect(picture.isShown, isFalse);
    });
  }

  testWidgets('a chat wants the pictures near its view', (tester) async {
    final pictures = [_picture(), _picture()];
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    AcpUserPromptEntry prompt(int index) => AcpUserPromptEntry(
      id: 'prompt-$index',
      parts: [AcpImagePart(image(pictures[index]))],
    );
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          controller: scroll,
          entries: [
            prompt(0),
            for (var i = 0; i < 40; i++)
              AcpAssistantMessageEntry(id: 'text-$i', markdown: '$i ' * 200),
            prompt(1),
          ],
        ),
      ),
    );
    await tester.pump();
    expect([for (final it in pictures) it.isShown], [true, false]);
    while (scroll.offset < scroll.position.maxScrollExtent) {
      expect(pictures.last.isShown, isFalse);
      scroll.jumpTo(
        math.min(scroll.offset + 400, scroll.position.maxScrollExtent),
      );
      await tester.pump();
      if (pictures.last.isShown) break;
    }
    // Not just when it is in view, but a little before.
    expect([for (final it in pictures) it.isShown], [false, true]);
    expect(scroll.offset, lessThan(scroll.position.maxScrollExtent));
  });

  test('what reads a message never takes the mark for the picture', () {
    final timeline = domain.AcpTimeline(
      entries: [
        domain.AcpMessageEntry(
          role: domain.AcpMessageRole.user,
          order: 1,
          messageId: 'prompt',
          content: [
            const domain.AcpTextContent('What is wrong here?'),
            _late(),
          ],
        ),
        (domain.AcpTimelineBuilder()..apply(
              AcpToolCallUpdate(
                toolCallId: 'shot',
                isInitial: true,
                title: 'Take a screenshot',
                // An agent can send the same one twice.
                content: [
                  AcpToolContentBlock(content: _late()),
                  AcpToolContentBlock(content: _late()),
                ],
              ),
            ))
            .snapshot()
            .entries
            .single,
      ],
    );
    final state = fakeAcpSession(timeline: timeline);
    final entries = mapAcpSessionTimeline(state);
    final prompt = entries.whereType<AcpUserPromptEntry>().single;
    final call = entries.whereType<AcpToolCallEntry>().single.toolCall;
    expect(call.images.single.latePicture?.hash, _hash);

    // An export says that the pictures are not in it.
    final export = buildAcpTranscriptMarkdown(
      AcpTranscriptExportSource(
        title: 'Chat',
        agentLabel: 'Agent',
        entries: entries,
      ),
      exportedAt: DateTime(2026),
    );
    expect(export.markdown, contains('image not included'));
    expect(export.markdown, contains('1 image or audio clip not included'));
    expect(export.omittedAttachments, 2);

    // So does what another agent or a side chat is told of this one.
    final handoff = buildAcpHandoffContext(
      timeline: timeline,
      sourceAgentLabel: 'Agent',
    )!;
    expect(handoff.note, contains('What is wrong here?\n\n[an image]'));

    // Copying and editing a message take its text, and editing says that the
    // picture has to be added again.
    final actions = AcpEntryActions(
      onCopy: (_, _) {},
      onEdit: (_) {},
      rewindCursors: {prompt.id: 'cursor'},
    );
    final corner = actions.cornerFor([prompt]);
    expect(corner.copyText, 'What is wrong here?');
    expect(corner.edit, (
      cursorId: 'cursor',
      text: 'What is wrong here?',
      attachments: 1,
    ));
    for (final text in [export.markdown, handoff.note, corner.copyText!]) {
      expect(text, isNot(contains(_hash)));
      expect(text, isNot(contains(AcpLatePicture.field)));
    }
  });
}
