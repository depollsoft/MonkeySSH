// ignore_for_file: public_member_api_docs

import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/lost_connection_retry.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

import '../../helpers/fake_networks.dart';

void registerDomainServicesLostConnectionRetryTests() {
  group('lost_connection_retry', () {
    const wifi = {'en0': '192.168.1.20'};
    const vpn = {'utun4': '100.64.0.7'};

    /// Fails every attempt at once. Collects the seconds of the attempts, and
    /// ends the list with -1 when there are no more.
    ({List<int> attempts, LostConnectionRetry retry}) failing(
      FakeAsync async,
      FakeNetworks networks,
    ) {
      final attempts = <int>[];
      final retry = LostConnectionRetry(networks.list);
      addTearDown(retry.cancel);
      void attempt() {
        attempts.add(async.elapsed.inSeconds);
        retry.schedule(attempt, onGiveUp: () => attempts.add(-1));
      }

      attempt();
      return (attempts: attempts, retry: retry);
    }

    test('gives up on a host that stays away while there is a network', () {
      fakeAsync((async) {
        final networks = FakeNetworks(wifi);
        final run = failing(async, networks);
        async.elapse(const Duration(hours: 1));
        expect(run.attempts, [0, 3, 13, 43, 103, -1]);
        expect(run.retry.isWaiting, isFalse);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('tries as soon as there is a network again and starts over', () {
      fakeAsync((async) {
        final networks = FakeNetworks();
        final run = failing(async, networks);
        async.elapse(const Duration(seconds: 60));
        networks.addresses = wifi;
        async.elapse(const Duration(minutes: 10));
        expect(run.attempts, [0, 3, 13, 43, 61, 64, 74, 104, 164, -1]);
      });
    });

    test('tries as soon as the device moves to another network', () {
      fakeAsync((async) {
        final networks = FakeNetworks(wifi);
        final run = failing(async, networks);
        async.elapse(const Duration(seconds: 20));
        networks.addresses = {'pdp_ip0': '10.20.30.40'};
        async.elapse(const Duration(seconds: 2));
        expect(run.attempts, [0, 3, 13, 21]);
      });
    });

    test('tries at once when Wi-Fi goes and mobile data stays', () {
      fakeAsync((async) {
        const mobile = {'pdp_ip0': '10.0.0.2'};
        final networks = FakeNetworks({'en0': '10.0.0.2', ...mobile});
        final run = failing(async, networks);
        async.elapse(const Duration(seconds: 20));
        networks.addresses = mobile;
        async.elapse(const Duration(seconds: 2));
        expect(run.attempts, [0, 3, 13, 21]);
      });
    });

    test('takes a new address in the same IPv6 network for the same', () {
      fakeAsync((async) {
        final networks = FakeNetworks({
          'en0': '192.168.1.20 2001:db8:1:2:a1:b2:c3:d4',
        });
        final run = failing(async, networks);
        async.elapse(const Duration(seconds: 20));
        networks.addresses = {
          'en0':
              '192.168.1.20 2001:db8:1:2:a1:b2:c3:d4 2001:db8:1:2:55:66:77:88',
        };
        async.elapse(const Duration(minutes: 1));
        networks.addresses = {'en0': '192.168.1.20 2001:db8:1:2:55:66:77:88'};
        async.elapse(const Duration(hours: 1));
        expect(run.attempts, [0, 3, 13, 43, 103, -1]);

        final other = failing(async, networks);
        final start = other.attempts.single;
        async.elapse(const Duration(seconds: 20));
        networks.addresses = {'en0': '192.168.1.20 2001:db8:1:3:55:66:77:88'};
        async.elapse(const Duration(seconds: 2));
        expect(other.attempts.map((attempt) => attempt - start), hasLength(4));
      });
    });

    test('notices a network that came back during an attempt', () {
      fakeAsync((async) {
        final networks = FakeNetworks();
        final attempts = <int>[];
        final retry = LostConnectionRetry(networks.list);
        void attempt() => attempts.add(async.elapsed.inSeconds);
        void giveUp() => fail('gave up');
        retry.schedule(attempt, onGiveUp: giveUp);
        async.elapse(const Duration(seconds: 3));
        networks.addresses = wifi;
        async.elapse(const Duration(seconds: 15));
        retry.schedule(attempt, onGiveUp: giveUp);
        async.elapse(const Duration(seconds: 2));
        expect(attempts, [3, 20]);
      });
    });

    test('goes on when the network went during the last attempt', () {
      fakeAsync((async) {
        final networks = FakeNetworks(wifi);
        final attempts = <int>[];
        final retry = LostConnectionRetry(networks.list);
        addTearDown(retry.cancel);
        void attempt() {
          attempts.add(async.elapsed.inSeconds);
          if (attempts.length == 5) networks.addresses = const {};
          retry.schedule(attempt, onGiveUp: () => attempts.add(-1));
        }

        attempt();
        async.elapse(const Duration(minutes: 4));
        expect(attempts, [0, 3, 13, 43, 103]);
        networks.addresses = wifi;
        async.elapse(const Duration(seconds: 2));
        expect(attempts, hasLength(6));
        expect(attempts, isNot(contains(-1)));
      });
    });

    test('ends a pause that nobody waits for', () {
      fakeAsync((async) {
        final networks = FakeNetworks();
        var isWanted = true;
        var gaveUp = 0;
        LostConnectionRetry(networks.list).schedule(
          () => fail('tried again'),
          onGiveUp: () => gaveUp++,
          isWanted: () => isWanted,
        );
        async.elapse(const Duration(seconds: 2));
        isWanted = false;
        final reads = networks.reads;
        async.elapse(const Duration(hours: 1));
        expect(gaveUp, 1);
        expect(networks.reads, reads);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('an hour without a network costs few attempts', () {
      fakeAsync((async) {
        // A VPN keeps its address, and is no network by itself.
        final networks = FakeNetworks(vpn);
        final run = failing(async, networks);
        async.elapse(const Duration(hours: 1));
        expect(run.attempts, isNot(contains(-1)));
        expect(run.attempts.take(7), [0, 3, 13, 43, 103, 403, 703]);
        expect(run.attempts, hasLength(16));
        expect(networks.reads, inInclusiveRange(1700, 1801));

        networks.addresses = {...vpn, ...wifi};
        async.elapse(const Duration(seconds: 2));
        expect(run.attempts.last, inInclusiveRange(3600, 3602));
      });
    });

    test('a pause that was ended does not go on', () {
      fakeAsync((async) {
        final networks = FakeNetworks();
        final run = failing(async, networks);
        async.elapse(const Duration(seconds: 20));
        run.retry.reset();
        expect(async.pendingTimers, isEmpty);
        final reads = networks.reads;
        networks.addresses = wifi;
        async.elapse(const Duration(minutes: 5));
        expect(run.attempts, [0, 3, 13]);
        expect(networks.reads, reads);
      });
    });

    test('keeps the pauses when the networks cannot be read', () {
      for (final list in <Future<List<NetworkInterface>> Function()>[
        () async => throw const SocketException('Failed listing interfaces'),
        () async => const [],
      ]) {
        fakeAsync((async) {
          final attempts = <int>[];
          final retry = LostConnectionRetry(list);
          void attempt() {
            attempts.add(async.elapsed.inSeconds);
            retry.schedule(attempt, onGiveUp: () => attempts.add(-1));
          }

          attempt();
          async.elapse(const Duration(hours: 1));
          expect(attempts, [0, 3, 13, 43, 103, -1]);
        });
      }
    });

    test('gives up when the networks can no longer be read', () {
      fakeAsync((async) {
        final networks = FakeNetworks();
        final run = failing(async, networks);
        async.elapse(const Duration(minutes: 5));
        expect(run.attempts, isNot(contains(-1)));
        networks.isReadable = false;
        async.elapse(const Duration(minutes: 5));
        expect(run.attempts.last, -1);
      });
    });

    test('does not look for a network off screen', () {
      final monitor = UserEngagementMonitor.instance;
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      addTearDown(() {
        monitor.stop();
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      fakeAsync((async) {
        monitor.start();
        final networks = FakeNetworks();
        failing(async, networks);
        async.elapse(const Duration(seconds: 13));
        final reads = networks.reads;
        expect(reads, greaterThan(4));
        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        async.elapse(const Duration(seconds: 25));
        expect(networks.reads, reads);
      });
    });
  });
}
