import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/widgets/retained_text_paint.dart';

String _lines(int count) =>
    [for (var i = 0; i < count; i++) 'line $i ${'x' * (i * 7 % 40)}']
        .join('\n');

/// Shows a text field, takes it through the same random steps for the same
/// [seed], and returns what it looked like after each.
Future<List<(String, Uint8List)>> _walk(
  WidgetTester tester,
  int seed, {
  required bool retained,
}) async {
  final random = Random(seed);
  final controller = TextEditingController(text: _lines(80));
  final focusNode = FocusNode();
  final scrollController = ScrollController();
  final shot = GlobalKey();
  var size = const Size(300, 400);
  var style = const TextStyle(fontSize: 14, height: 1.4);

  Future<void> show() async {
    final field = TextField(
      controller: controller,
      focusNode: focusNode,
      scrollController: scrollController,
      expands: true,
      maxLines: null,
      style: style,
      decoration: null,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: shot,
            child: SizedBox.fromSize(
              size: size,
              child: Material(
                child: retained ? RetainedTextPaint(child: field) : field,
              ),
            ),
          ),
        ),
      ),
    );
  }

  await show();
  focusNode.requestFocus();
  final looks = <(String, Uint8List)>[];
  for (var step = 0; step < 40; step++) {
    final text = controller.text;
    final at = random.nextInt(text.length + 1);
    final String action;
    switch (random.nextInt(8)) {
      case 0:
        action = 'insert at $at';
        controller.value = TextEditingValue(
          text: text.replaceRange(at, at, 'new\n' * random.nextInt(4)),
          selection: TextSelection.collapsed(offset: at),
        );
      case 1:
        action = 'delete from $at';
        controller.value = TextEditingValue(
          text: text.replaceRange(at, min(at + 60, text.length), ''),
          selection: TextSelection.collapsed(offset: at),
        );
      case 2:
        action = 'select from $at';
        controller.selection = TextSelection(
          baseOffset: at,
          extentOffset: random.nextInt(text.length + 1),
        );
      case 3:
        action = 'resize';
        size = Size(
          200 + random.nextInt(200) / 3,
          250 + random.nextInt(150) / 3,
        );
        await show();
      case 4:
        action = 'restyle';
        style = style.copyWith(
          fontSize: 8 + random.nextInt(20).toDouble(),
          color: Colors.primaries[random.nextInt(Colors.primaries.length)],
        );
        await show();
      case 5:
        final key = random.nextBool()
            ? LogicalKeyboardKey.pageDown
            : LogicalKeyboardKey.pageUp;
        action = key.keyLabel;
        await tester.sendKeyEvent(key);
      default:
        final end = scrollController.position.maxScrollExtent;
        final offset = random.nextDouble() * end;
        action = 'scroll to $offset of $end';
        scrollController.jumpTo(offset);
    }
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final view = tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
    final pixels = await tester.runAsync(() async {
      final image = await view.toImage();
      final data = await image.toByteData();
      image.dispose();
      return data!.buffer.asUint8List();
    });
    looks.add((action, pixels!));
  }
  await tester.pumpWidget(const SizedBox());
  controller.dispose();
  focusNode.dispose();
  scrollController.dispose();
  return looks;
}

void main() {
  setUp(() => EditableText.debugDeterministicCursor = true);
  tearDown(() => EditableText.debugDeterministicCursor = false);

  for (final seed in [1, 2, 3, 4]) {
    testWidgets(
      'a text field looks the same after every step of a random walk ($seed)',
      (tester) async {
        final plain = await _walk(tester, seed, retained: false);
        final retained = await _walk(tester, seed, retained: true);

        for (final (step, (action, pixels)) in plain.indexed) {
          expect(retained[step].$1, action);
          expect(
            listEquals(retained[step].$2, pixels),
            isTrue,
            reason: 'step $step, $action',
          );
        }
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.windows,
      }),
    );
  }

  testWidgets('the file editor records its text again only when it changes', (
    tester,
  ) async {
    final controller = TextEditingController(text: _lines(2000));
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: buildRemoteTextEditorScreenForTesting(
          onSave: (_) async {},
          fileName: 'notes.txt',
          controller: controller,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = tester.state<EditableTextState>(find.byType(EditableText));
    final position = field.widget.scrollController!.position;
    debugRetainedTextRecordings = 0;

    for (var step = 1; step <= 10; step++) {
      position.jumpTo(step * 40);
      await tester.pump();
    }
    for (var step = 1; step <= 10; step++) {
      controller.selection = TextSelection(
        baseOffset: 300,
        extentOffset: 300 + step * 10,
      );
      await tester.pump();
    }
    expect(debugRetainedTextRecordings, 0);

    controller.text = '${controller.text}!';
    await tester.pump();
    expect(debugRetainedTextRecordings, 1);
  });
}
