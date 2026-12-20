import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';

import '../../../helpers/mocks.dart';

/// Registers tests from push_kind_filter_test.dart.
void registerDomainServicesPushPushKindFilterTests() {
  group('push_kind_filter', () {
    PushEvent? parse(Map<String, Object?> json) =>
        PushEvent.tryParse(utf8.encode(jsonEncode(json)));
    const base = {'v': 1, 'hostRef': 'ref', 'kind': 'alert', 'ts': 1};

    test('an alert payload names its categories', () {
      expect(
        parse({
          ...base,
          'alert': ['bell'],
        })!.alertCategories,
        {'bell'},
      );
      expect(
        parse({
          ...base,
          'alert': ['bell', 'notice', 'other'],
        })!.alertCategories,
        {'bell', 'notice'},
      );
      // Helpers before 0.1.233 do not say.
      expect(parse(base)!.alertCategories, isNull);
    });

    test('a host shows only the alert categories it allows', () {
      const bellOnly = HostNotificationPrefs(shellNotifications: false);
      bool allowed(Set<String>? categories, HostNotificationPrefs prefs) =>
          pushKindAllowedByHost(
            PushEventKind.alert,
            prefs,
            alertCategories: categories,
          );
      expect(allowed({'bell'}, bellOnly), isTrue);
      expect(allowed({'notice'}, bellOnly), isFalse);
      expect(allowed({'bell', 'notice'}, bellOnly), isTrue);
      // Without categories an alert could be either, so it needs both on.
      expect(allowed(null, bellOnly), isFalse);
      expect(allowed(null, const HostNotificationPrefs()), isTrue);
    });

    test('agent kinds follow their own switches; a test always shows', () {
      const off = HostNotificationPrefs(
        agentAttention: false,
        agentFinished: false,
        windowAlerts: false,
        shellNotifications: false,
      );
      for (final kind in [
        PushEventKind.permission,
        PushEventKind.input,
        PushEventKind.finished,
      ]) {
        expect(pushKindAllowedByHost(kind, off), isFalse, reason: '$kind');
        expect(
          pushKindAllowedByHost(kind, const HostNotificationPrefs()),
          isTrue,
          reason: '$kind',
        );
      }
      expect(pushKindAllowedByHost(PushEventKind.test, off), isTrue);
    });

    test(
      'only exact switch combinations have a preset, independent of push',
      () {
        const expected = {
          0: HostNotificationPreset.off,
          1: HostNotificationPreset.attention,
          3: HostNotificationPreset.completions,
          15: HostNotificationPreset.all,
        };
        for (var mask = 0; mask < 16; mask++) {
          final prefs = HostNotificationPrefs(
            agentAttention: mask & 1 != 0,
            agentFinished: mask & 2 != 0,
            windowAlerts: mask & 4 != 0,
            shellNotifications: mask & 8 != 0,
            pushWhenClosed: false,
          );
          expect(prefs.preset, expected[mask], reason: 'switches $mask');
          if (expected[mask] case final preset?) {
            expect(
              const HostNotificationPrefs(pushWhenClosed: false)
                  .withPreset(preset),
              prefs,
            );
          }
        }
      },
    );

    test(
      'mute wins over approvals and restores the latest choices at expiry',
      () {
        final until = DateTime.utc(2027);
        final before = until.subtract(const Duration(milliseconds: 1));
        final prefs = const HostNotificationPrefs()
            .withMuteUntil(until)
            .withPreset(HostNotificationPreset.completions)
            .withKind(HostNotificationKind.agentFinished, enabled: false);
        expect(prefs.preset, HostNotificationPreset.attention);
        for (final kind in HostNotificationKind.values) {
          expect(prefs.allows(kind, now: before), isFalse);
          expect(
            prefs.allows(kind, now: until),
            kind == HostNotificationKind.agentAttention,
          );
        }
        for (final kind in PushEventKind.values) {
          final bypass =
              kind == PushEventKind.test || kind == PushEventKind.clear;
          expect(pushKindAllowedByHost(kind, prefs, now: before), bypass);
          expect(
            pushKindAllowedByHost(kind, prefs, now: until),
            bypass ||
                kind == PushEventKind.permission ||
                kind == PushEventKind.input,
          );
        }
        final localOnly = prefs.withPushWhenClosed(enabled: false);
        expect(localOnly.isMuted(now: before), isTrue);
        expect(
          localOnly.allows(HostNotificationKind.agentAttention, now: until),
          isTrue,
        );
        expect(
          pushKindAllowedByHost(
            PushEventKind.permission,
            localOnly,
            now: until,
          ),
          isFalse,
        );
      },
    );

    test('a failed read keeps the last good preferences', () async {
      final hosts = MockHostRepository();
      final container = ProviderContainer(
        overrides: [hostRepositoryProvider.overrideWithValue(hosts)],
      );
      addTearDown(container.dispose);
      final read = container.read(hostNotificationPrefsReaderProvider);
      when(() => hosts.getNotificationPrefs(1)).thenAnswer(
        (_) async => const HostNotificationPrefs(agentFinished: false),
      );
      expect((await read(1)).agentFinished, isFalse);

      when(() => hosts.getNotificationPrefs(any()))
          .thenThrow(StateError('database'));
      expect((await read(1)).agentFinished, isFalse);
      // A host never read before still shows, rather than hiding an approval.
      expect((await read(2)).agentFinished, isTrue);
    });
  });
}
