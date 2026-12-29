import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';
import 'package:monkeyssh/presentation/widgets/acp_trailing_corner.dart';

import '../support/generated_chat.dart';

/// A thread whose owner follows and stops following as the chat screen does.
/// Next to it stands one that is tall enough for all of [_ChatState.full], so
/// its list lays out every row.
class _Chat extends StatefulWidget {
  const _Chat({required this.entries, required this.reduceMotion, super.key});

  final List<AcpTimelineEntry> entries;
  final bool reduceMotion;

  @override
  State<_Chat> createState() => _ChatState();
}

class _ChatState extends State<_Chat> {
  final scroll = ScrollController();
  final _tracker = AcpTranscriptScrollTracker();
  late List<AcpTimelineEntry> entries = widget.entries;
  Size size = const Size(390, 600);
  bool follow = true;

  /// The part of the chat to lay out in full next to it.
  List<AcpTimelineEntry>? full;
  AcpThreadSearchFocus? focus;

  void change(VoidCallback change) => setState(change);

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: FluttyTheme.dark,
    scrollBehavior: const MaterialScrollBehavior().copyWith(overscroll: false),
    home: MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: widget.reduceMotion),
      child: Material(
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: 0,
              top: 0,
              width: size.width,
              height: size.height,
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (_tracker.followTailAfter(notification)
                      case final following?) {
                    setState(() => follow = following);
                  }
                  return false;
                },
                child: AcpMessageThread(
                  key: const ValueKey('chat'),
                  controller: scroll,
                  entries: entries,
                  followTail: follow,
                  awayFromLatest: !follow,
                  onStickyPromptTap: () {
                    if (follow) setState(() => follow = false);
                  },
                  onJumpToLatest: () => setState(() => follow = true),
                  searchFocus: focus,
                  imageResolver: loadGeneratedPicture,
                ),
              ),
            ),
            if (full case final entries?)
              Positioned(
                left: size.width,
                top: 0,
                width: size.width,
                height: 100000,
                child: AcpMessageThread(
                  key: const ValueKey('full'),
                  entries: entries,
                  imageResolver: loadGeneratedPicture,
                  initialScrollAnchor: AcpThreadScrollAnchor(
                    entryId: entries.first.id,
                    childKey: entries.first.id,
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

typedef _Row = ({String key, double top, double height});

/// Where a jump has to end: at the first row of an entry, at the latest
/// message, or anywhere if its target is gone.
typedef _Target = ({String? entry, double inset, bool latest});

void main() {
  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  final chat = GlobalKey<_ChatState>();
  _ChatState state() => chat.currentState!;

  List<_Row> rowsOf(WidgetTester tester, String thread) {
    final list = find.byKey(ValueKey(thread));
    final top = tester.getTopLeft(list).dy;
    return [
      for (final row
          in find
              .descendant(
                of: list,
                matching: find.byType(AcpTrailingCornerOverflow),
              )
              .evaluate())
        if (row.renderObject! as RenderBox case final box)
          (
            key: (row.widget.key! as ValueKey<String>).value,
            top: box.localToGlobal(Offset.zero).dy - top,
            height: box.size.height,
          ),
    ]..sort((a, b) => a.top.compareTo(b.top));
  }

  /// Checks that the chat shows what is at [target] in a full layout.
  Future<void> expectAsInFullLayout(
    WidgetTester tester,
    _Target target,
    String reason,
  ) async {
    final height = state().size.height;
    final shown = [
      for (final row in rowsOf(tester, 'chat'))
        if (row.top + row.height > 0.5 && row.top < height - 0.5) row,
    ];
    expect(shown, isNotEmpty, reason: reason);
    // The turns around it are enough, and take much less memory.
    final entries = state().entries;
    int entryOf(_Row row) => entries.indexWhere(
      (entry) =>
          row.key == entry.id ||
          row.key == 'tool-group-${entry.id}' ||
          row.key.startsWith('${entry.id}-'),
    );
    final start = entries
        .sublist(0, entryOf(shown.first) + 1)
        .indexed
        .where((it) => it.$2 is AcpUserPromptEntry)
        .toList()
        .reversed
        .elementAtOrNull(1);
    final from = start?.$1 ?? 0;
    final end = entries.indexWhere(
      (entry) => entry is AcpUserPromptEntry,
      entryOf(shown.last) + 1,
    );
    final to = end == -1 ? entries.length : end + 1;
    state().change(() => state().full = entries.sublist(from, to));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    final all = rowsOf(tester, 'full');
    state().change(() => state().full = null);
    await tester.pump();

    // The same rows one below the other, each as high as it is there.
    final first = all.indexWhere((row) => row.key == shown.first.key);
    expect(first, isNot(-1), reason: '$reason: ${shown.first.key}');
    var top = shown.first.top;
    for (final (index, row) in shown.indexed) {
      final there = all[first + index];
      expect(row.key, there.key, reason: reason);
      expect(row.top, closeTo(top, 0.5), reason: '$reason: ${row.key}');
      final opened =
          row.key.startsWith('tool-group-') && row.height > there.height;
      if (!opened) {
        expect(
          row.height,
          closeTo(there.height, 0.5),
          reason: '$reason: ${row.key}',
        );
      }
      top += row.height;
    }
    // From the top of the viewport to its end.
    final position = state().scroll.position;
    expect(position.outOfRange, isFalse, reason: reason);
    if (from == 0 && first == 0) {
      expect(shown.first.top, lessThan(8.5), reason: reason);
      expect(
        position.extentBefore,
        closeTo(8 - shown.first.top, 0.5),
        reason: reason,
      );
    } else {
      expect(shown.first.top, lessThan(0.5), reason: reason);
    }
    if (to == entries.length && first + shown.length == all.length) {
      expect(top, greaterThan(height - 8.5), reason: reason);
      expect(
        position.extentAfter,
        closeTo(top + 8 - height, 0.5),
        reason: reason,
      );
    } else {
      expect(top, greaterThan(height - 0.5), reason: reason);
    }

    if (target.latest) {
      expect(to, entries.length, reason: reason);
      expect(shown.last.key, all.last.key, reason: reason);
      expect(position.extentAfter, closeTo(0, 0.5), reason: reason);
    } else if (target.entry case final entry?) {
      final row = shown
          .where((row) => row.key == entry || row.key.startsWith('$entry-'))
          .firstOrNull;
      expect(row, isNotNull, reason: '$reason: $entry is not on screen');
      // A picture that loads on screen moves what is below it.
      bool below(_Row row) => shown
          .takeWhile((other) => other.key != row.key)
          .any(
            (other) => switch (entries[entryOf(other)]) {
              AcpAssistantMessageEntry(:final markdown) => markdown.startsWith(
                '![',
              ),
              _ => false,
            },
          );
      if (position.extentBefore <= 0.5) {
        expect(row!.top, lessThan(target.inset + 8.5), reason: reason);
      } else if (position.extentAfter > 0.5 && !below(row!)) {
        expect(row.top, closeTo(target.inset, 0.5), reason: '$reason: $entry');
      } else {
        expect(
          row!.top,
          greaterThan(target.inset - 0.5),
          reason: '$reason: $entry',
        );
      }
    }
  }

  // Each of these chats once had a jump end wrong in the last of its rounds. To
  // look for more, run this with others: JUMP_FROM=100 flutter test <this file>.
  // More than a few in one run take a lot of memory.
  final from = int.tryParse(Platform.environment['JUMP_FROM'] ?? '');
  final roundsBySeed = from == null
      ? const {2: 2, 10: 12, 16: 1, 36: 7, 348: 8, 450: 7}
      : {for (var seed = from; seed < from + 4; seed++) seed: 12};
  for (final MapEntry(key: seed, value: rounds) in roundsBySeed.entries) {
    testWidgets('jumps end where a full layout has the target while the chat '
        'changes, seed $seed', (tester) async {
      tester.view.physicalSize = const Size(2000, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final random = math.Random(seed);
      final everything = generatedChat(
        random,
        turns: 25 + random.nextInt(30),
        tall: seed.isEven,
      );
      var from = random.nextInt(everything.length ~/ 3);
      await tester.pumpWidget(
        _Chat(
          key: chat,
          entries: everything.sublist(from),
          reduceMotion: seed % 5 == 4,
        ),
      );
      await tester.pumpAndSettle();
      var serial = 0;
      final log = <String>[];

      _Target jump() {
        final entries = state().entries;
        final prompts = entries.whereType<AcpUserPromptEntry>().toList();
        final replies = entries.whereType<AcpAssistantMessageEntry>().toList();
        final rail = tester.widget<AcpPromptRail>(
          find.byType(AcpPromptRail).first,
        );
        // It also stops at a first message that is not a prompt.
        final others = rail.count - prompts.length;
        switch (random.nextInt(6)) {
          case 0:
            log.add('latest');
            rail.onSelected(rail.count);
            return (entry: null, inset: 0, latest: true);
          case 1 || 2 || 3:
            final stop = random.nextInt(prompts.length);
            log.add('to ${prompts[stop].id}');
            rail.onSelected(stop + others);
            final first = entries.first.id == prompts[stop].id;
            return (
              entry: prompts[stop].id,
              inset: first ? 8 : 0,
              latest: false,
            );
          case _:
            final match = replies[random.nextInt(replies.length)];
            log.add('search ${match.id}');
            state().change(
              () => state().focus = AcpThreadSearchFocus(
                entryIndex: entries.indexOf(match),
                childKey: match.id,
                entryId: match.id,
                serial: ++serial,
              ),
            );
            return (entry: match.id, inset: 44, latest: false);
        }
      }

      AcpAssistantMessageEntry reply(String id) => AcpAssistantMessageEntry(
        id: id,
        markdown: 'changed words ' * (1 + random.nextInt(150)),
      );

      /// Changes the chat, and returns [target] as it is then.
      _Target disturb(_Target target) {
        final entries = [...state().entries];
        final at = target.entry == null
            ? entries.length
            : entries.indexWhere((entry) => entry.id == target.entry);
        var next = target;
        switch (random.nextInt(8)) {
          case 0:
            log.add('a message grows');
            final index = random.nextInt(entries.length);
            if (index == at || entries[index] is! AcpAssistantMessageEntry) {
              break;
            }
            entries[index] = reply(entries[index].id);
          case 1:
            log.add('messages arrive');
            entries.addAll([
              for (var i = random.nextInt(4); i >= 0; i--)
                reply('new-${++serial}'),
            ]);
          case 2:
            final before = from;
            from = math.max(0, from - 1 - random.nextInt(60));
            log.add('${before - from} older ones load');
            entries.insertAll(0, everything.sublist(from, before));
            if (before > from && at == 0) {
              // The jump went to the first message, which is another now.
              next = (entry: null, inset: 0, latest: false);
            }
          case 3:
            final gone = random.nextInt(math.min(at, entries.length) ~/ 2 + 1);
            log.add('$gone old ones go');
            entries.removeRange(0, gone);
            from += gone;
          case 4:
            final keep =
                at +
                (target.latest ? 0 : 1) -
                (random.nextInt(4) == 0 ? random.nextInt(at ~/ 2 + 1) : 0);
            final cut = target.latest
                ? entries.length - random.nextInt(entries.length ~/ 3)
                : math.min(entries.length, keep + random.nextInt(30));
            if (cut < 20) break;
            log.add('rewound by ${entries.length - cut}');
            entries.removeRange(cut, entries.length);
            if (!target.latest && at >= cut) {
              next = (entry: null, inset: 0, latest: false);
            }
          case 5:
            log.add('keyboard');
            state().change(
              () => state().size = Size(
                state().size.width,
                state().size.height == 600 ? 330 : 600,
              ),
            );
          case 6:
            log.add('turned');
            state().change(
              () => state().size = state().size.width == 390
                  ? const Size(760, 330)
                  : const Size(390, 600),
            );
          case _:
            log.add('then');
            next = jump();
            return next;
        }
        state().change(() => state().entries = entries);
        return next;
      }

      void toggleGroup() {
        final headers = find
            .byKey(const ValueKey('acp-tool-group-header'))
            .hitTestable()
            .evaluate()
            .toList();
        if (headers.isEmpty) return;
        log.add('a group opens or closes');
        (headers[random.nextInt(headers.length)].widget as InkWell).onTap!();
      }

      for (var round = 0; round < rounds; round++) {
        log.clear();
        if (random.nextInt(3) == 0) {
          toggleGroup();
          await tester.pumpAndSettle();
        }
        var target = jump();
        final changes = random.nextInt(6);
        for (var change = 0; change < changes; change++) {
          await tester.pump();
          await tester.pump(Duration(milliseconds: random.nextInt(120)));
          // Later changes are not the jump's to make up for.
          if (!state().scroll.position.isScrollingNotifier.value) break;
          target = disturb(target);
        }
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle(
          const Duration(milliseconds: 50),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 10),
        );
        await expectAsInFullLayout(
          tester,
          target,
          'round $round, ${log.join(', ')}',
        );
      }
    });
  }
}
