// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_session_cursors.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

AcpCursorUpdate _update(
  String id, {
  String? anchorType,
  String? anchorId,
  String? position,
  Object? capabilities = const _Omitted(),
}) => AcpSessionUpdate.fromJson({
  'sessionUpdate': 'cursor_update',
  'cursorId': id,
  if (anchorType != null)
    'anchor': {
      'type': anchorType,
      if (anchorType == 'tool_call')
        'toolCallId': anchorId
      else
        'messageId': anchorId,
      'position': ?position,
    },
  if (capabilities is! _Omitted) 'capabilities': capabilities,
}) as AcpCursorUpdate;

final class _Omitted {
  const _Omitted();
}

const _fork = <String, Object?>{'fork': <String, Object?>{}};

/// Registers session cursor and suggestion model tests.
void registerDomainModelsAcpSessionCursorsTests() {
  group('AcpSessionCursorTracker', () {
    test('starts a cursor with no capabilities, then patches them', () {
      final tracker = AcpSessionCursorTracker();
      expect(
        tracker.apply(
          _update(
            'c1',
            anchorType: 'user_message',
            anchorId: 'm1',
            position: 'before',
          ),
        ),
        isTrue,
      );
      expect(tracker.snapshot().canFork('c1'), isFalse);

      tracker.apply(_update('c1', capabilities: _fork));
      expect(tracker.snapshot().canFork('c1'), isTrue);

      // Omitted keeps the stored value.
      expect(tracker.apply(_update('c1')), isFalse);
      expect(tracker.snapshot().canFork('c1'), isTrue);

      // `null` clears, and an object without `fork` replaces it.
      tracker.apply(_update('c1', capabilities: null));
      expect(tracker.snapshot().canFork('c1'), isFalse);
      tracker
        ..apply(_update('c1', capabilities: _fork))
        ..apply(_update('c1', capabilities: const {'rewind': {}}));
      expect(tracker.snapshot().canFork('c1'), isFalse);
    });

    test('keeps the first anchor it receives', () {
      final tracker = AcpSessionCursorTracker()
        // An update without an anchor does not place the cursor.
        ..apply(_update('c1', capabilities: _fork))
        ..apply(
          _update(
            'c1',
            anchorType: 'agent_message',
            anchorId: 'a1',
            position: 'after',
          ),
        )
        ..apply(
          _update(
            'c1',
            anchorType: 'user_message',
            anchorId: 'm2',
            position: 'before',
          ),
        );
      final anchor = tracker.snapshot()['c1']!.anchor!;
      expect(
        (anchor.type, anchor.entityId, anchor.position),
        ('agent_message', 'a1', 'after'),
      );
      expect(tracker.snapshot().canFork('c1'), isTrue);
    });

    test('drops the cursor announced first past its bound', () {
      final tracker = AcpSessionCursorTracker(maxCursors: 2)
        ..apply(_update('c1', capabilities: _fork))
        ..apply(_update('c2', capabilities: _fork))
        // Updating a known cursor neither grows nor reorders the set.
        ..apply(_update('c1', capabilities: null))
        ..apply(_update('c3', capabilities: _fork));
      final cursors = tracker.snapshot();
      expect(cursors.length, 2);
      expect(
        [for (final cursor in cursors.values) cursor.cursorId],
        ['c2', 'c3'],
      );
      expect(cursors['c1'], isNull);
    });

    test('ignores an update without a cursor id', () {
      final tracker = AcpSessionCursorTracker();
      expect(tracker.apply(_update('', capabilities: _fork)), isFalse);
      expect(tracker.snapshot().isEmpty, isTrue);
    });

    test('reuses its snapshot until a cursor changes', () {
      final tracker = AcpSessionCursorTracker()
        ..apply(_update('c1', capabilities: _fork));
      final first = tracker.snapshot();
      tracker.apply(_update('c1'));
      expect(identical(tracker.snapshot(), first), isTrue);
      tracker.apply(_update('c1', capabilities: null));
      expect(identical(tracker.snapshot(), first), isFalse);
    });
  });

  group('AcpTimelineBuilder cursors', () {
    test('tracks root cursors and ignores a child session', () {
      final builder = AcpTimelineBuilder();
      final before = builder.snapshot();
      final changed = builder.apply(
        _update(
          'c1',
          anchorType: 'user_message',
          anchorId: 'm1',
          position: 'before',
          capabilities: _fork,
        ),
      );
      expect(changed, isNotNull);
      expect(changed!.cursors.canFork('c1'), isTrue);
      expect(changed, isNot(before));

      expect(
        builder.apply(
          _update('c2', capabilities: _fork),
          childSessionId: 'child',
        ),
        isNull,
      );
      expect(builder.snapshot().cursors['c2'], isNull);
    });

    test('a rebuilt timeline starts without the old cursors', () {
      final live = AcpTimelineBuilder()
        ..apply(_update('c1', capabilities: _fork));
      expect(live.snapshot().cursors.canFork('c1'), isTrue);
      expect(AcpTimelineBuilder().snapshot().cursors.isEmpty, isTrue);
    });
  });

  group('cursor and suggestion parsing', () {
    test('an anchor without a side keeps it empty', () {
      final update = _update('c1', anchorType: 'user_message', anchorId: 'm1');
      expect(update.anchor?.position, '');
      expect(update.anchor?.isAfter, isFalse);
    });

    test('skips a suggestion with a block the client cannot offer', () {
      final update = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'prompt_suggestions_update',
        'suggestions': [
          {
            'prompt': [
              {'type': 'text', 'text': 'Describe '},
              {'type': 'image', 'data': 'AA==', 'mimeType': 'image/png'},
            ],
          },
          {
            'prompt': [
              {'type': 'text', 'text': '   '},
            ],
          },
          {
            'prompt': [
              {'type': 'text', 'text': 'Add tests for '},
              {
                'type': 'resource_link',
                'uri': 'file:///repo/parser.rs',
                'name': 'parser.rs',
              },
            ],
          },
        ],
      }) as AcpPromptSuggestionsUpdate;
      expect(update.suggestions, hasLength(1));
      expect(update.suggestions.single.text, 'Add tests for ');
      expect(update.suggestions.single.prompt, hasLength(2));
    });
  });
}
