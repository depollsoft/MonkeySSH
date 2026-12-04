// ignore_for_file: public_member_api_docs

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/widgets/acp_slash_command_picker.dart';

const _commands = [
  AcpAvailableCommand(name: 'deploy', description: 'Deploy the build'),
  AcpAvailableCommand(
    name: 'test',
    description: 'Run tests',
    input: AcpCommandInput(hint: '<pattern>'),
  ),
];

void registerAcpSlashCommandPickerTests() {
  group('acp_slash_command_picker', () {
    testWidgets('renders commands, hints, and reports touch selection', (
      tester,
    ) async {
      AcpAvailableCommand? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AcpSlashCommandPicker(
              commands: _commands,
              highlightedIndex: 0,
              onSelected: (command) => selected = command,
            ),
          ),
        ),
      );

      expect(find.text('/deploy'), findsOneWidget);
      expect(find.textContaining('<pattern>'), findsOneWidget);

      await tester.tap(find.text('Run tests'));
      await tester.pump();
      expect(selected?.name, 'test');
    });

    testWidgets('hover reports a highlight change', (tester) async {
      var highlighted = -1;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AcpSlashCommandPicker(
              commands: _commands,
              highlightedIndex: 0,
              onSelected: (_) {},
              onHighlightChanged: (index) => highlighted = index,
            ),
          ),
        ),
      );

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.text('Run tests')));
      await tester.pump();
      expect(highlighted, 1);
    });

    testWidgets(
      'scrolls highlighted command into view when wrapping down and moving up',
      (tester) async {
        final commands = [
          for (var i = 0; i < 20; i++)
            AcpAvailableCommand(
              name: 'cmd-$i',
              description:
                  'Long multi-word description for command $i that wraps across multiple lines in the picker.',
            ),
        ];

        Widget buildPicker(int highlightedIndex) => MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: AcpSlashCommandPicker(
                commands: commands,
                highlightedIndex: highlightedIndex,
                onSelected: (_) {},
              ),
            ),
          ),
        );

        await tester.pumpWidget(buildPicker(0));
        await tester.pumpAndSettle();
        expect(find.text('/cmd-0'), findsOneWidget);

        // Wrap directly from the first command to the last command.
        await tester.pumpWidget(buildPicker(commands.length - 1));
        await tester.pumpAndSettle();
        final pickerRect = tester.getRect(find.byType(AcpSlashCommandPicker));
        final lastFinder = find.text('/cmd-${commands.length - 1}');
        expect(lastFinder, findsOneWidget);
        final lastRect = tester.getRect(lastFinder);
        expect(lastRect.bottom, lessThanOrEqualTo(pickerRect.bottom));

        // Move back up to a row above the viewport and ensure it scrolls into view.
        await tester.pumpWidget(buildPicker(2));
        await tester.pumpAndSettle();
        final upperFinder = find.text('/cmd-2');
        expect(upperFinder, findsOneWidget);
        final upperRect = tester.getRect(upperFinder);
        expect(upperRect.top, greaterThanOrEqualTo(pickerRect.top));
        expect(upperRect.bottom, lessThanOrEqualTo(pickerRect.bottom));
      },
    );
  });
}
