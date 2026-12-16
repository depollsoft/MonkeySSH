// ignore_for_file: public_member_api_docs

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_trailing_corner.dart';
import 'package:monkeyssh/presentation/widgets/acp_user_prompt.dart';

import '../helpers/test_png.dart';
import '../helpers/tooltip_finder.dart';

final _now = DateTime(2026, 11, 29, 22, 5);
final _sent = DateTime(2026, 11, 29, 21, 42);

final _copies = <(String, String)>[];
final _forks = <String>[];

Future<void> _pumpThread(
  WidgetTester tester,
  List<AcpTimelineEntry> entries, {
  Map<String, List<AcpForkPoint>> forkPoints = const {},
  Size size = const Size(400, 800),
  double textScale = 1,
  Widget? below,
}) async {
  FluttyTheme.debugUseSystemFonts = true;
  addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  _copies.clear();
  _forks.clear();
  await tester.pumpWidget(
    MaterialApp(
      theme: FluttyTheme.light,
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: AcpMessageThread(
                  entries: entries,
                  entryActions: AcpEntryActions(
                    forkPoints: forkPoints,
                    onFork: (point) => _forks.add(point.cursorId),
                    onCopy: (text, label) => _copies.add((text, label)),
                    now: () => _now,
                  ),
                ),
              ),
              ?below,
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder get _time => find.byKey(const ValueKey('acp-entry-time'));
Finder get _marker => find.byKey(const ValueKey('acp-entry-marker'));
Finder get _corner => find.byKey(const ValueKey('acp-entry-corner'));
Finder get _actions => find.byKey(const ValueKey('acp-entry-actions'));

Future<void> _open(WidgetTester tester, [Finder? corner]) async {
  await tester.tap(corner ?? _corner);
  await tester.pumpAndSettle();
}

AcpForkPoint _point(
  String cursor,
  AcpForkSide side, {
  String noun = 'message',
}) => AcpForkPoint(cursorId: cursor, side: side, noun: noun);

AcpToolCallEntry _tool({DateTime? startedAt}) => AcpToolCallEntry(
  id: 'tool-t1',
  toolCall: AcpToolCall(
    id: 't1',
    title: 'Run flutter test',
    status: AcpToolStatus.completed,
    rawOutput: 'All tests passed',
    startedAt: startedAt,
  ),
);

AcpAssistantMessageEntry _reply(String id, String markdown) =>
    AcpAssistantMessageEntry(id: id, markdown: markdown, startedAt: _sent);

String _label(WidgetTester tester, DateTime time) =>
    acpEntryTimeLabel(tester.element(find.byType(Scaffold)), time, now: _now);

/// The corner layout that holds the corner.
RenderAcpTrailingCorner _layout(WidgetTester tester) =>
    tester.renderObject<RenderAcpTrailingCorner>(
      find.ancestor(of: _corner, matching: find.byType(AcpTrailingCorner)),
    );

/// Global glyph boxes of every line of the prompt's text.
List<Rect> _glyphBoxes(WidgetTester tester) {
  final editable = tester.allRenderObjects.whereType<RenderEditable>().single;
  return [
    for (final box in editable.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: editable.plainText.length),
    ))
      MatrixUtils.transformRect(editable.getTransformTo(null), box.toRect()),
  ];
}

/// Registers tests for the time and actions in transcript entry corners.
void registerWidgetAcpEntryActionsTests() {
  group('entry corner actions', () {
    testWidgets(
      'short outgoing prompts fit their contents and keep the time tappable',
      (tester) async {
        await _pumpThread(
          tester,
          [
            AcpUserPromptEntry(
              id: 'msg-0',
              startedAt: _sent,
              parts: const [AcpTextPart('Okay')],
            ),
          ],
          forkPoints: {
            'msg-0': [_point('before', AcpForkSide.before)],
          },
        );
        final prompt = find.byType(AcpUserPromptView);
        final bubble = tester.getRect(prompt);
        expect(bubble.right, closeTo(400 - kAcpMessageThreadPadding.right, .1));
        expect(bubble.width, lessThan(255));
        expect(_layout(tester).debugSharesLastLine, isTrue);
        await _open(tester);
        expect(findTooltip('Copy message'), findsOneWidget);
        expect(findTooltip('Fork before this message'), findsOneWidget);
        expect(tester.getRect(prompt), bubble);
      },
    );

    testWidgets(
      'a portrait attachment shares its caption inset without stretching the prompt',
      (tester) async {
        await _pumpThread(tester, [
          AcpUserPromptEntry(
            id: 'msg-0',
            startedAt: _sent,
            parts: [
              const AcpTextPart('A note'),
              AcpImagePart(
                AcpImageContent(bytes: buildTestPng(112, 244), label: 'Screen'),
              ),
            ],
          ),
        ]);
        final prompt = tester.getRect(find.byType(AcpUserPromptView));
        final image = tester.getRect(find.byType(AcpInlineImage));
        expect(prompt.right, closeTo(400 - kAcpMessageThreadPadding.right, .1));
        expect(prompt.width, lessThan(235));
        expect(
          image.left,
          closeTo(tester.getTopLeft(find.text('A note')).dx, .1),
        );
        expect(
          image.top,
          greaterThan(tester.getBottomLeft(find.text('A note')).dy),
        );
        expect(tester.getTopLeft(_time).dy, greaterThanOrEqualTo(image.bottom));
        expect(tester.getTopRight(_time).dx, lessThanOrEqualTo(prompt.right));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('shows only the time until tapped, then its actions', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await _pumpThread(tester, [
        AcpUserPromptEntry(
          id: 'msg-0',
          startedAt: _sent,
          parts: const [
            AcpTextPart('Run **the tests**'),
            AcpResourcePart(
              AcpResourceRef(uri: 'file:///repo/notes.md', name: 'notes.md'),
            ),
            AcpTextPart('Pasted log'),
          ],
        ),
      ]);
      expect(find.text('9:42 PM'), findsOneWidget);
      expect(_actions, findsNothing);
      expect(findTooltip('Copy message'), findsNothing);
      expect(
        find.bySemanticsLabel('Sent 9:42 PM, show actions'),
        findsOneWidget,
      );
      // The corner sits inside the prompt's bubble, not on a row below it.
      expect(
        find.descendant(of: find.byType(AcpUserPromptView), matching: _corner),
        findsOneWidget,
      );

      await _open(tester);
      expect(
        find.bySemanticsLabel('Sent 9:42 PM, hide actions'),
        findsOneWidget,
      );
      semantics.dispose();
      await tester.tap(findTooltip('Copy message'));
      await tester.pumpAndSettle();
      expect(_copies, [('Run **the tests**\n\nPasted log', 'Message')]);
      // Using an action closes the corner.
      expect(_actions, findsNothing);
    });

    testWidgets('keeps a wrapped prompt timestamp close to the bubble edge', (
      tester,
    ) async {
      await _pumpThread(
        tester,
        [
          AcpUserPromptEntry(
            id: 'msg-0',
            startedAt: _sent,
            parts: const [
              AcpResourcePart(
                AcpResourceRef(uri: 'file:///repo/notes.md', name: 'notes.md'),
              ),
            ],
          ),
        ],
        forkPoints: {
          'msg-0': [_point('before', AcpForkSide.before)],
        },
      );
      expect(_layout(tester).debugSharesLastLine, isFalse);
      final bubble = tester.getRect(find.byType(AcpUserPromptView));
      final time = tester.getRect(_time);
      final target = tester.getRect(_corner);
      expect(bubble.bottom - time.bottom, lessThanOrEqualTo(14));
      expect(target.height, greaterThanOrEqualTo(32));

      await tester.tapAt(target.bottomCenter - const Offset(0, 1));
      await tester.pumpAndSettle();
      expect(findTooltip('Fork before this message'), findsOneWidget);
      expect(tester.getRect(find.byType(AcpUserPromptView)), bubble);
    });

    testWidgets('history shows a quiet marker that opens its actions', (
      tester,
    ) async {
      await _pumpThread(
        tester,
        [
          AcpUserPromptEntry(id: 'msg-0', parts: const [AcpTextPart('Hi')]),
          const AcpAssistantMessageEntry(id: 'msg-1', markdown: 'Hello.'),
        ],
        forkPoints: {
          'msg-0': [
            _point('c-after', AcpForkSide.after),
            _point('c-before', AcpForkSide.before),
          ],
          'msg-1': [
            _point('r-before', AcpForkSide.before),
            _point('r-after', AcpForkSide.after),
          ],
        },
      );
      expect(_time, findsNothing);
      expect(_marker, findsNWidgets(2));
      expect(findTooltip('Message actions'), findsNWidgets(2));

      // The prompt forks before itself, the reply after itself.
      await _open(tester, _corner.first);
      expect(findTooltip('Fork after this message'), findsNothing);
      await tester.tap(findTooltip('Fork before this message'));
      await tester.pumpAndSettle();
      await _open(tester, _corner.last);
      await tester.tap(findTooltip('Fork after this message'));
      await tester.pumpAndSettle();
      expect(_forks, ['c-before', 'r-after']);
      expect(_actions, findsNothing);
    });

    testWidgets('one corner is open at a time and closes on outside taps', (
      tester,
    ) async {
      await _pumpThread(tester, [
        _reply('msg-1', 'One.'),
        _reply('msg-2', 'Two.'),
      ]);
      await _open(tester, _corner.first);
      expect(_actions, findsOneWidget);

      // Opening another closes the first.
      await _open(tester, _corner.last);
      expect(_actions, findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(
            of: _corner.last,
            matching: find.byType(AcpTrailingCorner),
          ),
          matching: _actions,
        ),
        findsOneWidget,
      );

      // A tap elsewhere closes it.
      await tester.tapAt(const Offset(200, 600));
      await tester.pumpAndSettle();
      expect(_actions, findsNothing);
    });

    testWidgets('closes on a scroll and on Escape', (tester) async {
      await _pumpThread(tester, [
        for (var i = 0; i < 30; i++) _reply('msg-$i', 'Reply number $i.'),
      ]);
      // The last row on screen; rows kept alive below it are out of reach.
      final onScreen = _corner.hitTestable();
      await _open(tester, onScreen.last);
      expect(_actions, findsOneWidget);
      // Dragged from the corner itself, so no tap lands outside it.
      await tester.drag(onScreen.last, const Offset(0, 120));
      await tester.pumpAndSettle();
      expect(_actions, findsNothing);

      await _open(tester, onScreen.last);
      expect(_actions, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_actions, findsNothing);
    });

    testWidgets('a thought opens its actions in its header', (tester) async {
      await _pumpThread(tester, [
        AcpThoughtEntry(
          id: 'msg-2',
          markdown: 'Build the table once.',
          startedAt: _sent,
        ),
      ]);
      expect(_time, findsOneWidget);
      await _open(tester);
      await tester.tap(findTooltip('Copy thought'));
      await tester.pumpAndSettle();
      expect(_copies, [('Build the table once.', 'Thought')]);
    });

    testWidgets('tool rows and entries with nothing to offer show nothing', (
      tester,
    ) async {
      await _pumpThread(
        tester,
        [
          AcpUserPromptEntry(
            id: 'msg-0',
            parts: const [
              AcpResourcePart(
                AcpResourceRef(uri: 'file:///repo/notes.md', name: 'notes.md'),
              ),
            ],
          ),
          _tool(startedAt: _sent),
        ],
        forkPoints: {
          'tool-t1': [_point('c-tool', AcpForkSide.after, noun: 'tool call')],
        },
      );
      expect(_corner, findsNothing);
      expect(_marker, findsNothing);
      expect(find.byIcon(Icons.history_rounded), findsNothing);
      expect(findTooltip('More actions'), findsNothing);
    });

    testWidgets('opening never moves the transcript', (tester) async {
      await _pumpThread(tester, [
        _reply('msg-1', 'Sure.'),
        _reply('msg-2', List.filled(14, 'word').join(' ')),
      ]);
      final layouts = find.byType(AcpTrailingCorner);
      final short = tester.getRect(layouts.first);
      final long = tester.getRect(layouts.last);

      await _open(tester, _corner.first);
      expect(tester.getRect(layouts.first), short);
      await _open(tester, _corner.last);
      expect(tester.getRect(layouts.last), long);
    });

    testWidgets('open actions without room cover the text, not move it', (
      tester,
    ) async {
      Widget layout({Widget? actions}) => Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 300,
            child: AcpTrailingCorner(
              corner: const SizedBox(width: 40, height: 32),
              actions: actions,
              child: Text(
                'x' * 20,
                style: const TextStyle(fontSize: 10, height: 1),
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(MaterialApp(home: layout()));
      final closed = tester.getSize(find.byType(AcpTrailingCorner));
      final render = tester.renderObject<RenderAcpTrailingCorner>(
        find.byType(AcpTrailingCorner),
      );
      expect(render.debugSharesLastLine, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: layout(actions: const SizedBox(width: 64, height: 32)),
        ),
      );
      expect(tester.getSize(find.byType(AcpTrailingCorner)), closed);
      expect(render.debugSharesLastLine, isTrue);
      expect(render.debugActionsCoverText, isTrue);
    });

    testWidgets('shares a short last line and moves under a full one', (
      tester,
    ) async {
      await _pumpThread(tester, [_reply('msg-1', 'Sure.')]);
      expect(_layout(tester).debugSharesLastLine, isTrue);

      await _pumpThread(tester, [
        _reply('msg-1', List.filled(40, 'word').join(' ')),
      ]);
      expect(_layout(tester).debugSharesLastLine, isFalse);
      final text = tester.getRect(find.byType(SelectableText).last);
      expect(tester.getRect(_corner).top, greaterThanOrEqualTo(text.bottom));

      await _pumpThread(tester, [
        _reply('msg-1', 'Code:\n\n```dart\nfinal x = 1;\n```\n'),
      ]);
      expect(_layout(tester).debugSharesLastLine, isFalse);
    });

    testWidgets('shares the short last line of a wrapped reply', (
      tester,
    ) async {
      // From the smallest chat text size up: the time adds no row.
      for (final scale in [8 / 15, 0.8, 1.0, 1.3]) {
        await _pumpThread(tester, [
          _reply('msg-1', '${List.filled(30, 'w').join(' ')} end'),
        ], textScale: scale);
        expect(_layout(tester).debugSharesLastLine, isTrue, reason: '$scale');
        final text = tester.getRect(find.byType(SelectableText).last);
        final time = tester.getRect(_time);
        final row = tester.getRect(find.byType(AcpTrailingCorner));
        expect(row.bottom, text.bottom, reason: '$scale');
        expect(time.bottom, lessThanOrEqualTo(text.bottom), reason: '$scale');
        final paragraph = tester.allRenderObjects
            .whereType<RenderEditable>()
            .single;
        final lines = [
          for (final box in paragraph.getBoxesForSelection(
            TextSelection(
              baseOffset: 0,
              extentOffset: paragraph.plainText.length,
            ),
          ))
            MatrixUtils.transformRect(
              paragraph.getTransformTo(null),
              box.toRect(),
            ),
        ];
        for (final line in lines) {
          expect(line.overlaps(time), isFalse, reason: '$scale: $line');
        }
      }
    });

    testWidgets('the corner takes taps where it hangs below its row', (
      tester,
    ) async {
      final long = '${List.filled(30, 'w').join(' ')} end';
      await _pumpThread(tester, [
        _reply('msg-1', long),
        _reply('msg-2', 'Next.'),
      ], textScale: 8 / 15);
      final row = tester.getRect(find.byType(AcpTrailingCorner).first);
      final next = tester.getRect(find.byType(AcpTrailingCorner).last);
      final corner = tester.getRect(_corner.first);
      // Both corners reach into the gap between the rows.
      expect(corner.bottom, greaterThan(row.bottom + 4));
      expect(tester.getRect(_corner.last).top, lessThan(row.bottom + 3));

      Future<String> copyAt(double y) async {
        _copies.clear();
        await tester.tapAt(Offset(corner.center.dx, y));
        await tester.pumpAndSettle();
        expect(_actions, findsOneWidget);
        // The open icons hang at the same height.
        final copy = tester.getRect(findTooltip('Copy message'));
        await tester.tapAt(Offset(copy.center.dx, y));
        await tester.pumpAndSettle();
        return _copies.single.$1;
      }

      // The gap belongs to the nearer corner: the row above just below it,
      // the row below just above it.
      expect(await copyAt(row.bottom + 3), long);
      expect(await copyAt(next.top - 1), 'Next.');
    });

    testWidgets('a corner reaching into the row above leaves its taps', (
      tester,
    ) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.light,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(400, 800),
              textScaler: TextScaler.linear(8 / 15),
            ),
            child: Scaffold(
              body: AcpMessageThread(
                entries: [
                  _reply('msg-1', '${List.filled(60, 'w').join(' ')} end'),
                  _reply('msg-2', 'Next.'),
                ],
                entryActions: AcpEntryActions(
                  onCopy: (text, label) {},
                  now: () => _now,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = tester.getRect(find.byType(AcpTrailingCorner).first);
      final below = tester.getRect(_corner.last);
      // The second reply's tap area reaches up into the first reply.
      expect(below.top, lessThan(row.bottom));
      // A tap there is the first reply's: its own corner opens, not the
      // second's.
      await tester.tapAt(Offset(below.center.dx, row.bottom - 1));
      await tester.pumpAndSettle();
      final rows = find.byType(AcpTrailingCorner);
      expect(
        find.descendant(of: rows.first, matching: _actions),
        findsOneWidget,
      );
      expect(find.descendant(of: rows.last, matching: _actions), findsNothing);
    });

    testWidgets('a corner hanging across the earlier history seam', (
      tester,
    ) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      tester.view.physicalSize = const Size(400, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.light,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(400, 600),
              textScaler: TextScaler.linear(8 / 15),
            ),
            child: Scaffold(
              body: AcpMessageThread(
                controller: controller,
                followTail: true,
                entries: [
                  for (var i = 0; i < 200; i++)
                    _reply('msg-$i', '${List.filled(30, 'w').join(' ')} $i'),
                ],
                entryActions: AcpEntryActions(
                  onCopy: (text, label) {},
                  now: () => _now,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      controller.jumpTo(-120);
      await tester.pumpAndSettle();

      // The first row of each list meets at the seam; the earlier one is
      // above it.
      final seam =
          [
            for (final list
                in tester.allRenderObjects
                    .whereType<RenderSliverMultiBoxAdaptor>())
              list.firstChild!,
          ]..sort(
            (a, b) => a
                .localToGlobal(Offset.zero)
                .dy
                .compareTo(b.localToGlobal(Offset.zero).dy),
          );
      expect(seam, hasLength(2));
      RenderAcpTrailingCorner cornerIn(RenderBox row) {
        RenderAcpTrailingCorner? found;
        void visit(RenderObject node) {
          if (found != null) return;
          if (node is RenderAcpTrailingCorner) {
            found = node;
            return;
          }
          node.visitChildren(visit);
        }

        visit(row);
        return found!;
      }

      final above = seam.first;
      final aboveBottom = above.localToGlobal(Offset(0, above.size.height)).dy;
      final layout = cornerIn(above);
      expect(layout.debugSharesLastLine, isTrue);
      final corner = tester.getRect(
        find.descendant(
          of: find.byWidget(
            tester.allWidgets.whereType<AcpTrailingCorner>().firstWhere(
              (widget) => tester.renderObject(find.byWidget(widget)) == layout,
            ),
          ),
          matching: _corner,
        ),
      );
      expect(corner.bottom, greaterThan(aboveBottom + 3));

      // Just across the seam, the tap is still the earlier row's.
      await tester.tapAt(Offset(corner.center.dx, aboveBottom + 2));
      await tester.pumpAndSettle();
      expect(_actions, findsOneWidget);
      var inAbove = false;
      void visit(RenderObject node) {
        if (node == tester.renderObject(_actions)) inAbove = true;
        node.visitChildren(visit);
      }

      visit(above);
      expect(inAbove, isTrue);
    });

    testWidgets('a prompt bubble keeps the corner inside its border', (
      tester,
    ) async {
      for (final scale in [8 / 15, 1.0]) {
        await _pumpThread(tester, [
          AcpUserPromptEntry(
            id: 'msg-0',
            startedAt: _sent,
            parts: [AcpTextPart('${List.filled(21, 'w').join(' ')} end')],
          ),
        ], textScale: scale);
        expect(_layout(tester).debugSharesLastLine, isTrue, reason: '$scale');
        final bubble = tester.getRect(find.byType(AcpUserPromptView));
        final corner = tester.getRect(_corner);
        expect(corner.bottom, lessThanOrEqualTo(bubble.bottom));
        expect(corner.top, greaterThanOrEqualTo(bubble.top));
      }
    });

    testWidgets('text under the corner tap area keeps its taps', (
      tester,
    ) async {
      final taps = <String>[];
      Widget layout({Widget? actions}) => MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 200,
            child: AcpTrailingCorner(
              corner: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => taps.add('corner'),
                child: const SizedBox(
                  width: 40,
                  height: 32,
                  child: Center(
                    child: Text('9:42', style: TextStyle(fontSize: 8)),
                  ),
                ),
              ),
              actions: actions,
              child: GestureDetector(
                onTap: () => taps.add('text'),
                child: Text(
                  '${'x' * 20} end',
                  style: const TextStyle(fontSize: 10, height: 1),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(layout());
      final render = tester.renderObject<RenderAcpTrailingCorner>(
        find.byType(AcpTrailingCorner),
      );
      expect(render.debugSharesLastLine, isTrue);
      expect(tester.getSize(find.byType(AcpTrailingCorner)).height, 20);
      // The tap area reaches over the full first line; its glyphs win there.
      await tester.tapAt(const Offset(190, 5));
      expect(taps, ['text']);
      await tester.tap(find.text('9:42'));
      expect(taps, ['text', 'corner']);
      // Beside the short last line there is no text to give way to.
      await tester.tapAt(const Offset(162, 15));
      expect(taps, ['text', 'corner', 'corner']);

      // Open actions paint a surface over that text, so it no longer wins.
      taps.clear();
      await tester.pumpWidget(
        layout(actions: const SizedBox(width: 64, height: 32)),
      );
      expect(render.debugActionsCoverText, isTrue);
      await tester.tapAt(const Offset(190, 5));
      expect(taps, ['corner']);
    });

    testWidgets('never reaches over the line above at a small text size', (
      tester,
    ) async {
      // A full first line and a short last line, at the smallest chat size.
      await _pumpThread(tester, [
        AcpUserPromptEntry(
          id: 'msg-0',
          startedAt: _sent,
          parts: [AcpTextPart('${List.filled(21, 'w').join(' ')} end')],
        ),
      ], textScale: 8 / 15);
      final time = tester.getRect(_time);
      for (final line in _glyphBoxes(tester)) {
        expect(line.overlaps(time), isFalse, reason: '$line vs $time');
      }
    });

    for (final kind in ['prompt', 'reply', 'thought']) {
      testWidgets('fits a $kind at 320 px and three times the text size', (
        tester,
      ) async {
        final entry = switch (kind) {
          'prompt' => AcpUserPromptEntry(
            id: 'msg-0',
            startedAt: DateTime(2026, 11, 28, 21, 42),
            parts: const [AcpTextPart('Run the tests')],
          ),
          'reply' => AcpAssistantMessageEntry(
            id: 'msg-0',
            markdown: 'Done.',
            startedAt: DateTime(2026, 11, 28, 21, 42),
          ),
          _ => AcpThoughtEntry(
            id: 'msg-0',
            markdown: 'Build the table once.',
            startedAt: DateTime(2026, 11, 28, 21, 42),
          ),
        };
        await _pumpThread(
          tester,
          [entry],
          forkPoints: {
            'msg-0': [_point('c', AcpForkSide.after)],
          },
          size: const Size(320, 900),
          textScale: 3,
        );
        expect(tester.takeException(), isNull);
        final screen = Offset.zero & const Size(320, 900);
        expect(screen.contains(tester.getRect(_corner).center), isTrue);

        await _open(tester);
        expect(tester.takeException(), isNull);
        for (final icon in [Icons.copy_rounded, Icons.history_rounded]) {
          final rect = tester.getRect(find.byIcon(icon));
          expect(screen.contains(rect.topLeft), isTrue, reason: '$icon');
          expect(screen.contains(rect.bottomRight), isTrue, reason: '$icon');
        }
        await tester.tap(find.byIcon(Icons.history_rounded));
        await tester.pumpAndSettle();
        expect(_forks, ['c']);
      });
    }

    testWidgets('labels times relative to today', (tester) async {
      await _pumpThread(tester, const []);
      expect(_label(tester, _sent), '9:42 PM');
      expect(
        _label(tester, DateTime(2026, 11, 28, 23, 59)),
        'Yesterday 11:59 PM',
      );
      expect(_label(tester, DateTime(2026, 11, 2, 8, 5)), 'Nov 2, 8:05 AM');
      expect(
        _label(tester, DateTime(2025, 12, 31, 9)),
        startsWith('Dec 31, 2025'),
      );
    });
  });
}
