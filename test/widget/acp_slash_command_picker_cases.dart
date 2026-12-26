// ignore_for_file: public_member_api_docs

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/presentation/widgets/acp_floating_surface.dart';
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

    testWidgets("keeps the highlighted row's text at WCAG AA in every theme", (
      tester,
    ) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      final themes = [
        ('default dark', FluttyTheme.dark),
        ('default light', FluttyTheme.light),
        for (final terminalTheme in TerminalThemes.all)
          (
            terminalTheme.name,
            FluttyTheme.fromTerminalTheme(
              terminalTheme,
              brightness: terminalTheme.isDark
                  ? Brightness.dark
                  : Brightness.light,
            ),
          ),
      ];
      for (final (name, theme) in themes) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            themeAnimationStyle: AnimationStyle.noAnimation,
            home: Scaffold(
              body: AcpSlashCommandPicker(
                commands: _commands,
                highlightedIndex: 1,
                onSelected: (_) {},
              ),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 1));

        // The highlight is painted over the picker's fill.
        final surface = tester.widget<DecoratedBox>(
          find
              .descendant(
                of: find.byType(AcpFloatingSurface),
                matching: find.byType(DecoratedBox),
              )
              .first,
        );
        final row = find.ancestor(
          of: find.text('Run tests'),
          matching: find.byType(Container),
        );
        final fill = Color.alphaBlend(
          tester.widget<Container>(row.first).color!,
          (surface.decoration as BoxDecoration).color!,
        );

        final inks = <String, Color>{
          'description': tester
              .renderObject<RenderParagraph>(find.text('Run tests'))
              .text
              .style!
              .color!,
        };
        tester
            .renderObject<RenderParagraph>(find.textContaining('<pattern>'))
            .text
            .visitChildren((span) {
              if (span is TextSpan && span.text != null) {
                inks[span.text!.trim()] = span.style!.color!;
              }
              return true;
            });
        expect(inks.keys, containsAll(['/test', '<pattern>']));
        for (final MapEntry(key: what, value: ink) in inks.entries) {
          expect(
            contrastRatio(Color.alphaBlend(ink, fill), fill),
            greaterThanOrEqualTo(4.5),
            reason: '$what in $name',
          );
        }
      }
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
