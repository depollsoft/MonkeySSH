import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/agent_notification_privacy.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/push/push_background_message.dart';
import 'package:monkeyssh/domain/services/push/push_crypto.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/push/push_notification_context.dart';
import 'package:monkeyssh/domain/services/push/push_notification_text.dart';
import 'package:monkeyssh/domain/services/push/push_tap_payload.dart';
import 'package:notification_privacy/notification_privacy.dart';

class _MemoryContextStore implements PushNotificationContextStore {
  _MemoryContextStore([this.stored]);

  String? stored;

  @override
  Future<void> write(String encoded) async => stored = encoded;

  @override
  Future<String?> read() async => stored;

  @override
  Future<void> delete() async => stored = null;
}

/// Registers tests from push_background_message_test.dart.
void registerDomainServicesPushPushBackgroundMessageTests() {
  group('push_background_message', () {
    final seed = List<int>.generate(32, (index) => index + 1);
    late PushDeviceKeyPair device;

    for (final state in [
      'closed and unlocked',
      'device locked',
      'PIN enabled',
      'opt out during read',
      'other alias changed',
      'this alias changed',
      'muted during read',
      'context removed',
    ]) {
      test('closed Android question delivery, $state', () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final vectors = jsonDecode(
          File('docs/push-notification-vectors.json').readAsStringSync(),
        ) as Map;
        final sealed = vectors['attributedQuestionFixture']! as String;
        const host = 'fixture-host';
        const consent = 'v1:11111111-2222-4333-8444-555555555555:0';
        const changed = 'aaaaaaaa-2222-4333-8444-555555555555';
        String context({bool muted = false}) => PushNotificationContext(
          seed: Uint8List.fromList(
            sha256
                .convert(utf8.encode('monkeyssh push vector device key'))
                .bytes,
          ),
          deviceId: 'fixture-device-000001',
          hosts: const {host: 'Box', 'other': 'Alias'},
          hostIds: const {host: 7, 'other': 8},
          allowed: {
            host: {if (!muted) 'attention'},
            'other': const {'attention'},
          },
        ).encode();
        final store = _MemoryContextStore(context());
        var stored = state == 'PIN enabled' ? null : consent;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(notificationPrivacyChannel, (
                call,
              ) async {
                if (call.method != 'read') throw MissingPluginException();
                if (state == 'device locked') {
                  throw PlatformException(code: 'locked');
                }
                final before = stored;
                switch (state) {
                  case 'opt out during read':
                    stored = null;
                  case 'this alias changed':
                    stored = '$consent,7:$changed';
                  case 'other alias changed':
                    stored = '$consent,8:$changed';
                  case 'muted during read':
                    store.stored = context(muted: true);
                  case 'context removed':
                    store.stored = null;
                }
                return before;
              });
        addTearDown(() {
          messenger.setMockMethodCallHandler(notificationPrivacyChannel, null);
          debugDefaultTargetPlatformOverride = null;
        });
        // No running session, app controller or in-memory consent. The
        // background entry point must consult the platform's protected item.
        late PushNotificationPost notification;
        await showPushNotificationFromData(
          {'v': '1', 'p': sealed, 'k': 'input'},
          store: store,
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(1800000000000, isUtc: true),
          post: (item) async {
            notification = item;
          },
        );
        final visible = await notification.preview?.call();
        final eligible =
            state == 'closed and unlocked' || state == 'other alias changed';
        expect(visible != null, eligible);
        if (eligible) expect(visible == 'Which color should I use?', isTrue);
        expect(notification.title == 'Codex has a question', isTrue);
        expect(notification.body == 'Box · main', isTrue);
        expect(decodePushTapPayload(notification.tapPayload) == sealed, isTrue);
      });
    }

    test(
      'encrypted question requires current recipient consent at posting',
      () async {
        final vectors = jsonDecode(
          File('docs/push-notification-vectors.json').readAsStringSync(),
        ) as Map;
        final payload = vectors['questionFixture'] as String;
        const host = 'fixture-host';
        const consent = AgentAlertOptions(
          epoch: '11111111-2222-4333-8444-555555555555',
        );
        const sample = 'Which color should I use?';
        var options = consent;
        var seconds = 1800000000;
        String context({
          bool muted = false,
          String id = 'fixture-device-000001',
        }) => PushNotificationContext(
          seed: Uint8List.fromList(
            sha256
                .convert(utf8.encode('monkeyssh push vector device key'))
                .bytes,
          ),
          hosts: const {host: 'Box'},
          hostIds: const {host: 7},
          deviceId: id,
          allowed: {
            host: {if (!muted) 'attention'},
          },
        ).encode();
        final store = _MemoryContextStore(context());
        for (final sample
            in (vectors['questionCases'] as Map).values.cast<Map>()) {
          final question = sample['question']! as String;
          final sealed = sample['payload']! as String;
          late PushNotificationPost item;
          options = const AgentAlertOptions();
          await showPushNotificationFromData(
            {'v': '1', 'p': sealed, 'k': 'input'},
            store: store,
            post: (value) async {
              item = value;
            },
            readOptions: () async => options,
            now: () => DateTime.fromMillisecondsSinceEpoch(
              seconds * 1000,
              isUtc: true,
            ),
          );
          expect(await item.preview!() == null, isTrue);
          options = consent;
          expect(await item.preview!() == question, isTrue);
          expect(
            item.body.contains(question) ||
                item.title.contains(question) ||
                item.tapPayload.contains(question),
            isFalse,
          );
          options = const AgentAlertOptions();
          expect(await item.preview!() == null, isTrue);
        }
        // Exercise the recipient even if a host encrypts unsafe text with
        // the right key, grant and route. Never dump the text on failure.
        final recipient = await pushDeviceKeyPairFromSeed(
          PushNotificationContext.decode(store.stored)!.seed,
        );
        final original = await openPushPayload(
          device: recipient,
          payload: payload,
        );
        final event = jsonDecode(utf8.decode(original!)) as Map;
        var serial = 0;
        for (final text
            in (vectors['privateQuestions'] as List).cast<String>()) {
          final unsafe = await sealPushPayloadForTesting(
            devicePublicKey: recipient.publicKey,
            plaintext: utf8.encode(jsonEncode({...event, 'question': text})),
            ephemeralSeed: List<int>.filled(32, 12),
            nonce: List<int>.filled(12, ++serial),
          );
          late PushNotificationPost fallback;
          await showPushNotificationFromData(
            {'v': '1', 'p': unsafe, 'k': 'input'},
            store: store,
            post: (item) async {
              fallback = item;
            },
            readOptions: () async => consent,
            now: () => DateTime.fromMillisecondsSinceEpoch(
              seconds * 1000,
              isUtc: true,
            ),
          );
          expect(await fallback.preview?.call() == null, isTrue);
          expect(fallback.body == 'Box · main', isTrue);
        }
        options = consent;
        late PushNotificationPost notification;
        await showPushNotificationFromData(
          {'v': '1', 'p': payload, 'k': 'input'},
          store: store,
          post: (item) async {
            notification = item;
          },
          readOptions: () async => options,
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true),
        );
        expect(
          notification.body.contains(sample) ||
              notification.title.contains(sample) ||
              notification.tapPayload.contains(sample),
          isFalse,
        );
        expect(notification.body, 'Box · main');
        expect(
          isQuestionPreviewGroup(notification.previewGroup, hostRef: host),
          isTrue,
        );
        expect(
          isQuestionPreviewGroup(notification.previewGroup, hostRef: 'alias'),
          isFalse,
        );
        expect(notification.previewGroup!.contains(host), isFalse);
        final read = notification.preview!;
        expect(await read() == sample, isTrue);
        const nonce = 'aaaaaaaa-2222-4333-8444-555555555555';
        options = AgentAlertOptions.decode('${consent.encoded},8:$nonce');
        expect(await read() == sample, isTrue);
        options = AgentAlertOptions.decode('${consent.encoded},7:$nonce');
        expect(await read(), isNull);
        options = AgentAlertOptions.decode(
          '${consent.encoded},8:$nonce,8:$nonce',
        );
        expect(await read(), isNull);
        options = const AgentAlertOptions();
        expect(await read() == null, isTrue);
        options = consent;
        store.stored = context(muted: true);
        expect(await read() == null, isTrue);
        store.stored = context(id: 'other-device');
        expect(await read() == null, isTrue);
        store.stored = context();
        seconds += 301;
        expect(await read() == null, isTrue);
        store.stored = null;
        expect(await read() == null, isTrue);
      },
    );

    test('private request fallback preserves agent and workspace but no provider title', () {
      for (final kind in [PushEventKind.permission, PushEventKind.input]) {
        final fallback = pushNotificationText(
          PushEvent(
            kind: kind,
            hostRef: 'reference',
            timestamp: DateTime(2026),
            agent: 'codex',
            sessionName: 'main',
            windowTitle: 'Private title',
            requestSequence: 1,
          ),
          hostLabel: 'Box',
        );
        expect(fallback.title, startsWith('Codex'));
        expect(fallback.body, 'Box · main');
      }
    });

    setUpAll(() async {
      device = await pushDeviceKeyPairFromSeed(seed);
    });

    Future<String> seal(Map<String, Object?> event) =>
        sealPushPayloadForTesting(
          devicePublicKey: device.publicKey,
          plaintext: utf8.encode(jsonEncode(event)),
          ephemeralSeed: List<int>.filled(32, 9),
          nonce: List<int>.filled(12, 4),
        );

    Future<List<PushNotificationPost>> show(
      Map<String, dynamic> data, {
      String? context,
    }) async {
      final posts = <PushNotificationPost>[];
      await showPushNotificationFromData(
        data,
        store: _MemoryContextStore(context),
        post: (post) async => posts.add(post),
      );
      return posts;
    }

    String context(Map<String, String> hosts) =>
        PushNotificationContext(seed: device.seed, hosts: hosts).encode();

    test(
      'a push the phone can open names the agent, host and session',
      () async {
        final payload = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'kind': 'finished',
          'agent': 'claude',
          'ts': 1760000000,
        });
        final posts = await show({
          'v': '1',
          'p': payload,
          'k': 'finished',
          'c': 'collapse-1',
        }, context: context({'ref-build-box': 'build-box'}));
        final post = posts.single;
        expect(post.title, 'Claude Code finished');
        expect(post.body, 'build-box · MonkeySSH');
        expect(post.kind, PushEventKind.finished);
        expect(post.id, pushNotificationIdFor('collapse-1'));
        expect(decodePushTapPayload(post.tapPayload), payload);
        expect(post.timestamp!.millisecondsSinceEpoch, 1760000000 * 1000);
      },
    );

    test('a push lands in the window slot the app notifies in', () async {
      Future<Map<String, String>> data(
        String kind, {
        bool request = false,
      }) async => {
        'v': '1',
        'p': await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'kind': kind,
          if (request) 'request': true,
          'ts': 1760000000,
        }),
        'k': kind,
        'c': 'c-$kind',
      };
      final withId = PushNotificationContext(
        seed: device.seed,
        hosts: const {'ref-build-box': 'build-box'},
        hostIds: const {'ref-build-box': 7},
      ).encode();
      final requestSlot = buildWindowNotificationId(
        7,
        'MonkeySSH',
        '@3',
        request: true,
      );
      final otherSlot = buildWindowNotificationId(7, 'MonkeySSH', '@3');
      // The app's own notifications for the window use these ids, so a push
      // replaces them rather than sitting beside them. An approval goes to the
      // request slot and clears the other, where the app put the bell it rang
      // before the program reported the request.
      final approval = (await show(
        await data('permission'),
        context: withId,
      )).single;
      expect(approval.id, requestSlot);
      expect(approval.replaces, [otherSlot]);
      final finished = (await show(
        await data('finished'),
        context: withId,
      )).single;
      expect(finished.id, otherSlot);
      expect(finished.replaces, isEmpty);
      // A bell from a window waiting on the user goes where the app put its own
      // bell then, and leaves the other slot alone.
      final bell = (await show(
        await data('alert', request: true),
        context: withId,
      )).single;
      expect(bell.id, requestSlot);
      expect(bell.replaces, isEmpty);
      expect(
        (await show(await data('alert'), context: withId)).single.id,
        otherSlot,
      );
      // A context written before host ids keeps the collapse slot.
      expect(
        (await show(
          await data('permission'),
          context: context({'ref-build-box': 'build-box'}),
        )).single.id,
        pushNotificationIdFor('c-permission'),
      );
    });

    test(
      'without a context or with another key it shows the generic text',
      () async {
        final payload = await seal({
          'v': 1,
          'hostRef': 'ref',
          'kind': 'permission',
          'ts': 1,
        });
        final data = {'v': '1', 'p': payload, 'k': 'permission', 'c': 'c'};
        for (final stored in [
          null,
          'not json',
          PushNotificationContext(
            seed: Uint8List.fromList(List<int>.filled(32, 77)),
            hosts: const {},
          ).encode(),
        ]) {
          final post = (await show(data, context: stored)).single;
          expect(post.title, 'Approval needed');
          expect(post.body, 'An agent is waiting for your approval.');
          expect(decodePushTapPayload(post.tapPayload), payload);
        }
      },
    );

    test('a kind the host no longer allows does not show', () async {
      Future<String> event(String kind, {List<String>? alert}) => seal({
        'v': 1,
        'hostRef': 'ref',
        'kind': kind,
        'alert': ?alert,
        'ts': 1,
      });
      // Agent finished and window alerts were turned off while the host was
      // out of reach, so its registration still asks for them.
      final stored = PushNotificationContext(
        seed: device.seed,
        hosts: const {'ref': 'build-box'},
        allowed: const {
          'ref': {'attention', 'notice'},
        },
      ).encode();
      Future<int> posts(String kind, {List<String>? alert}) async =>
          (await show({
            'v': '1',
            'p': await event(kind, alert: alert),
            'k': kind,
            'c': 'c',
          }, context: stored)).length;
      expect(await posts('permission'), 1);
      expect(await posts('finished'), 0);
      expect(await posts('alert', alert: ['bell']), 0);
      expect(await posts('alert', alert: ['notice']), 1);
      // An older helper's alert does not say which; it needs both.
      expect(await posts('alert'), 0);
      expect(await posts('test'), 1);
      // A host the context does not filter shows everything.
      final unfiltered = context({'ref': 'build-box'});
      expect(
        (await show({
          'v': '1',
          'p': await event('finished'),
          'k': 'finished',
          'c': 'c',
        }, context: unfiltered)).length,
        1,
      );
    });

    test('other data messages are ignored', () async {
      expect(await show({'v': '1', 'k': 'finished'}), isEmpty);
      expect(await show({'v': '2', 'p': 'x', 'k': 'finished'}), isEmpty);
      expect(await show({'v': '1', 'p': 'x', 'k': 'nonsense'}), isEmpty);
      expect(await show({'hello': 'world'}), isEmpty);
    });

    test('notification ids are stable and non-negative', () {
      expect(pushNotificationIdFor('a'), pushNotificationIdFor('a'));
      expect(pushNotificationIdFor('a'), isNot(pushNotificationIdFor('b')));
      for (final key in ['', 'a', 'x' * 200]) {
        expect(pushNotificationIdFor(key), inInclusiveRange(0, 0x7fffffff));
      }
    });

    test('tap payloads round-trip and other payloads are not mistaken', () {
      expect(decodePushTapPayload(pushTapPayload('abc')), 'abc');
      expect(decodePushTapPayload(null), isNull);
      expect(decodePushTapPayload('{"hostId":1}'), isNull);
      expect(decodePushTapPayload('not json'), isNull);
    });

    group('notification text', () {
      PushEvent event(
        PushEventKind kind, {
        String? agent,
        String? session,
        String? window,
      }) => PushEvent(
        hostRef: 'ref',
        kind: kind,
        timestamp: DateTime.utc(2026),
        sessionName: session,
        agent: agent,
        windowTitle: window,
      );

      test('names the agent in the title', () {
        String title(PushEventKind kind) =>
            pushNotificationText(event(kind, agent: 'cursor-agent')).title;
        expect(title(PushEventKind.permission), 'Cursor Agent needs approval');
        expect(title(PushEventKind.input), 'Cursor Agent has a question');
        expect(title(PushEventKind.finished), 'Cursor Agent finished');
        expect(title(PushEventKind.alert), 'Terminal alert');
        expect(title(PushEventKind.test), 'MonkeySSH');
      });

      test('an unknown or missing agent keeps the generic title', () {
        for (final agent in [null, 'something-new']) {
          expect(
            pushNotificationText(event(PushEventKind.finished, agent: agent))
                .title,
            'Agent finished',
          );
        }
      });

      test(
        'the body names the host and session when the phone knows the host',
        () {
          expect(
            pushNotificationText(
              event(PushEventKind.alert, session: 'main'),
              hostLabel: 'build-box',
            ).body,
            'build-box · main',
          );
          expect(
            pushNotificationText(
              event(PushEventKind.alert),
              hostLabel: 'build-box',
            ).body,
            'build-box',
          );
          expect(
            pushNotificationText(event(PushEventKind.alert, session: 'main'))
                .body,
            'A terminal window wants your attention.',
          );
          // The default session is named after the host; it is not repeated.
          expect(
            pushNotificationText(
              event(PushEventKind.alert, session: 'build-box'),
              hostLabel: 'build-box',
            ).body,
            'build-box',
          );
          expect(
            pushNotificationText(
              event(PushEventKind.test, session: 'main'),
              hostLabel: 'build-box',
            ).body,
            'Push notifications are working.',
          );
        },
      );

      test('the body leads with the window title', () {
        String body(String? window, {String? session, String? label}) =>
            pushNotificationText(
              event(PushEventKind.finished, session: session, window: window),
              hostLabel: label,
            ).body;
        expect(
          body('Fix login bug', session: 'main', label: 'build-box'),
          'Fix login bug · build-box · main',
        );
        expect(
          body('Fix login bug', session: 'build-box', label: 'build-box'),
          'Fix login bug · build-box',
        );
        // A host the phone does not know still shows the title.
        expect(body('Fix login bug', session: 'main'), 'Fix login bug');
        expect(body('build-box', label: 'build-box'), 'build-box');
      });
    });

    test('the text matches the vectors the iOS extension checks', () {
      final vectors = jsonDecode(
        File('docs/push-notification-vectors.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final text = vectors['text']! as Map<String, Object?>;
      final generic = text['genericBodies']! as Map<String, Object?>;
      for (final MapEntry(:key, :value) in generic.entries) {
        expect(
          genericPushNotificationText(PushEventKind.tryParse(key)!).body,
          value,
        );
      }
      for (final raw in text['cases']! as List<Object?>) {
        final vector = raw! as Map<String, Object?>;
        final got = pushNotificationText(
          PushEvent(
            hostRef: 'ref',
            kind: PushEventKind.tryParse(vector['kind'])!,
            timestamp: DateTime.utc(2026),
            sessionName: vector['session'] as String?,
            agent: vector['agent'] as String?,
            windowTitle: vector['windowTitle'] as String?,
          ),
          hostLabel: vector['hostLabel'] as String?,
        );
        expect(
          (got.title, got.body),
          (vector['title'], vector['body']),
          reason: jsonEncode(vector),
        );
      }
    });

    test('a payload title is cleaned and bounded', () {
      PushEvent? parse(Object? title) => PushEvent.tryParse(
        utf8.encode(
          jsonEncode({
            'v': 1,
            'hostRef': 'ref',
            'kind': 'finished',
            'ts': 1,
            'title': ?title,
          }),
        ),
      );
      expect(parse('Fix login bug')!.windowTitle, 'Fix login bug');
      expect(parse(' deploy\n\u001b prod ')!.windowTitle, 'deploy prod');
      expect(parse(null)!.windowTitle, isNull);
      expect(parse('  ')!.windowTitle, isNull);
      expect(parse(7)!.windowTitle, isNull);
      expect(parse('a' * 65)!.windowTitle, isNull);
    });

    test('a payload version or time written with a fraction is refused', () {
      PushEvent? parse(Object v, Object ts) => PushEvent.tryParse(
        utf8.encode(
          jsonEncode({'v': v, 'hostRef': 'ref', 'kind': 'finished', 'ts': ts}),
        ),
      );
      expect(parse(1, 1), isNotNull);
      expect(parse(1.0, 1), isNull);
      expect(parse(1, 1.0), isNull);
    });

    test('a payload names its agent only with a short lowercase id', () {
      PushEvent? parse(Object? agent) => PushEvent.tryParse(
        utf8.encode(
          jsonEncode({
            'v': 1,
            'hostRef': 'ref',
            'kind': 'finished',
            'ts': 1,
            'agent': ?agent,
          }),
        ),
      );
      expect(parse('claude')!.agent, 'claude');
      expect(parse(null)!.agent, isNull);
      expect(parse('Claude Code')!.agent, isNull);
      expect(parse(7)!.agent, isNull);
      expect(parse('a' * 33)!.agent, isNull);
    });

    test('the context round-trips and rejects a short key', () {
      final encoded = context({'ref': 'build-box'});
      final decoded = PushNotificationContext.decode(encoded)!;
      expect(decoded.seed, device.seed);
      expect(decoded.hosts, {'ref': 'build-box'});
      expect(decoded.hostIds, isEmpty);
      expect(decoded.allowed, isEmpty);
      expect(
        PushNotificationContext.decode(
          PushNotificationContext(
            seed: device.seed,
            hosts: const {'ref': 'build-box'},
            hostIds: const {'ref': 3},
          ).encode(),
        )!.hostIds,
        {'ref': 3},
      );
      expect(
        PushNotificationContext.decode(
          PushNotificationContext(
            seed: device.seed,
            hosts: const {'ref': 'build-box'},
            allowed: const {
              'ref': {'finished', 'attention'},
              'off': {},
            },
          ).encode(),
        )!.allowed,
        {
          'ref': {'attention', 'finished'},
          'off': <String>{},
        },
      );
      expect(PushNotificationContext.decode(null), isNull);
      expect(
        PushNotificationContext.decode(
          jsonEncode({
            'v': 1,
            'seed': encodePushBase64([1, 2]),
            'hosts': {},
          }),
        ),
        isNull,
      );
    });

    test(
      'a clear push never posts a notification and clears matching active ones',
      () async {
        const bridge = '0123456789abcdef0123456789abcdef';
        final clearPayload = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'bridgeId': bridge,
          'kind': 'clear',
          'ts': 1760000100,
        });
        final encodedContext = PushNotificationContext(
          seed: device.seed,
          hosts: const {'ref-build-box': 'build-box'},
          hostIds: const {'ref-build-box': 4},
        ).encode();

        final posts = <PushNotificationPost>[];
        final clears = <PushNotificationClearRequest>[];
        await showPushNotificationFromData(
          {'v': '1', 'p': clearPayload, 'k': 'clear', 'c': 'collapse-clear'},
          store: _MemoryContextStore(encodedContext),
          post: (post) async => posts.add(post),
          clear: (request) async => clears.add(request),
        );
        expect(posts, isEmpty);
        final request = clears.single;
        expect(request.hostRef, 'ref-build-box');
        expect(request.sessionName, 'MonkeySSH');
        expect(request.windowId, '@3');
        expect(request.bridgeId, bridge);
        expect(request.hostId, 4);
        expect(request.timestamp.millisecondsSinceEpoch, 1760000100 * 1000);

        // An unreadable clear push never posts a generic alert either.
        await showPushNotificationFromData(
          {'v': '1', 'p': clearPayload, 'k': 'clear', 'c': 'collapse-clear'},
          store: _MemoryContextStore(),
          post: (post) async => posts.add(post),
          clear: (request) async => clears.add(request),
        );
        expect(posts, isEmpty);
        expect(clears, hasLength(1));

        // Verify active notification matching: pushes at/before clear ts and
        // local notifications for the window/bridge match; newer pushes, other
        // windows/sessions/hosts, and tests stay.
        final matchingPush = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'kind': 'permission',
          'ts': 1760000090,
        });
        final newerPush = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'kind': 'finished',
          'ts': 1760000101,
        });
        final otherWindowPush = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@2',
          'sessionId': 'MonkeySSH',
          'kind': 'finished',
          'ts': 1760000095,
        });
        final testPush = await seal({
          'v': 1,
          'hostRef': 'ref-build-box',
          'window': '@3',
          'sessionId': 'MonkeySSH',
          'kind': 'test',
          'ts': 1760000095,
        });

        final active = <ActiveNotification>[
          ActiveNotification(id: 1, payload: pushTapPayload(matchingPush)),
          ActiveNotification(id: 2, payload: pushTapPayload(newerPush)),
          ActiveNotification(id: 3, payload: pushTapPayload(otherWindowPush)),
          ActiveNotification(id: 4, payload: pushTapPayload(testPush)),
          ActiveNotification(
            id: 5,
            payload: const TmuxAlertNotificationPayload(
              hostId: 4,
              connectionId: 1,
              tmuxSessionName: 'MonkeySSH',
              windowIndex: 2,
              windowId: '@3',
            ).encode(),
          ),
          ActiveNotification(
            id: 6,
            payload: const TerminalNotificationPayload(
              hostId: 4,
              connectionId: 1,
              tmuxSessionName: 'MonkeySSH',
              tmuxWindowIndex: 2,
              tmuxWindowId: '@3',
            ).encode(),
          ),
          ActiveNotification(
            id: 7,
            payload: const AcpNotificationPayload(
              kind: AcpNotificationKind.completion,
              hostId: 4,
              providerId: 'claude',
              bridgeId: bridge,
              acpSessionId: 'chat-1',
            ).encode(),
          ),
          ActiveNotification(
            id: 8,
            payload: const AcpNotificationPayload(
              kind: AcpNotificationKind.completion,
              hostId: 4,
              providerId: 'claude',
              bridgeId: 'fedcba9876543210fedcba9876543210',
              acpSessionId: 'chat-2',
            ).encode(),
          ),
        ];

        final matched = await matchingActiveNotificationsForClear(
          active,
          request,
        );
        expect([for (final item in matched) item.id], [1, 5, 6, 7]);

        // An ACP local notification carrying session/window identity also
        // matches when the clear payload omits bridgeId.
        final acpWithWindow = ActiveNotification(
          id: 9,
          payload: const AcpNotificationPayload(
            kind: AcpNotificationKind.completion,
            hostId: 4,
            providerId: 'claude',
            bridgeId: 'fedcba9876543210fedcba9876543210',
            acpSessionId: 'chat-3',
            tmuxSessionName: 'MonkeySSH',
            tmuxWindowId: '@3',
          ).encode(),
        );
        final clearWithoutBridge = PushNotificationClearRequest(
          hostRef: request.hostRef,
          sessionName: request.sessionName,
          windowId: request.windowId,
          timestamp: request.timestamp,
          seed: request.seed,
          hostId: request.hostId,
        );
        final matchedByWindow = await matchingActiveNotificationsForClear([
          acpWithWindow,
        ], clearWithoutBridge);
        expect([for (final item in matchedByWindow) item.id], [9]);

        // Revalidation skips an (id, tag) slot replaced by a newer payload.
        final current = <ActiveNotification>[
          ActiveNotification(id: 1, payload: pushTapPayload(newerPush)),
          active[4],
        ];
        final confirmed = confirmedActiveNotificationsForClear(
          matched,
          current,
        );
        expect([for (final item in confirmed) item.id], [5]);
      },
    );
  });
}
