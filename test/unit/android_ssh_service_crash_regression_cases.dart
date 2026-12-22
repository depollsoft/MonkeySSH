import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Source guards follow the neighbouring platform-configuration tests. They
// protect lifecycle ordering but do not replace Android device lifecycle tests.
const _nativeRoot = 'android/app/src/main/kotlin/xyz/depollsoft/monkeyssh';

String _body(String source, String name) {
  final declaration = RegExp('fun $name\\s*\\([^{}]*\\)[^{}]*\\{')
      .firstMatch(source);
  expect(declaration, isNotNull, reason: 'Missing Kotlin function $name');
  final start = declaration!.end;
  var depth = 1;
  for (var index = start; index < source.length; index++) {
    if (source[index] == '{') depth++;
    if (source[index] == '}') {
      depth--;
      if (depth == 0) return source.substring(start, index);
    }
  }
  throw StateError('Unclosed Kotlin function $name');
}

void registerAndroidSshServiceCrashRegressionTests() {
  group('android_ssh_service_crash_regression', () {
    final service = File('$_nativeRoot/SshConnectionService.kt')
        .readAsStringSync();
    final activity = File('$_nativeRoot/MainActivity.kt').readAsStringSync();
    final channel = File('$_nativeRoot/SshServiceChannelHandler.kt')
        .readAsStringSync();

    test(
      'bf0aa132/0055b556: every delivered intent promotes before branching',
      () {
        final start = _body(service, 'onStartCommand').trimLeft();
        expect(start, startsWith('if (!promoteImmediately())'));
        final promote = _body(service, 'promoteImmediately');
        expect(
          promote,
          contains('startForeground(NOTIFICATION_ID, startupNotification)'),
        );
        expect(promote, isNot(contains('presentableStatus')));
        expect(promote, isNot(contains('hasNotificationPermission')));
        expect(
          start.indexOf('promoteImmediately()'),
          lessThan(start.indexOf('ACTION_STOP')),
        );
        expect(_body(service, 'onCreate'), contains('promoteImmediately()'));
      },
    );

    test('bf0aa132/0055b556: notification rendering follows promotion with fallback', () {
      final create = _body(service, 'onCreate');
      expect(create, isNot(contains('buildNotification(')));
      expect(create, isNot(contains('PendingIntent.')));
      final refresh = _body(service, 'refreshPresentation');
      expect(refresh, contains('catch (error: RuntimeException)'));
      expect(refresh, contains('startupNotification'));
      expect(service, isNot(contains('getLaunchIntentForPackage')));
    });

    test('bf0aa132/0055b556: late Dart updates cannot start a new background service', () {
      final sync = _body(service, 'syncServiceState');
      expect(sync, contains('Build.VERSION_CODES.S && !isActivityVisible'));
      expect(
        sync,
        matches(
          RegExp(
            r'if \(isActivityVisible\)\s*\{\s*context.startService\(intent\)',
          ),
        ),
      );
      expect(
        sync.indexOf('!isActivityVisible'),
        lessThan(sync.indexOf('context.startService(intent)')),
      );
      expect(sync, contains('startRequested = started != null'));
      expect(sync, contains('catch (error: IllegalStateException)'));
      expect(sync, contains('if (startRequested) return'));
      expect(
        _body(service, 'promoteImmediately'),
        contains('error is ForegroundServiceStartNotAllowedException'),
      );
      final pause = _body(activity, 'onPause');
      expect(
        pause.indexOf('setForegroundState(applicationContext, false)'),
        lessThan(pause.indexOf('super.onPause()')),
      );
      expect(_body(activity, 'onStop'), contains('setActivityVisible(false)'));
      expect(
        channel,
        isNot(contains('SshConnectionService.setForegroundState')),
      );
      expect(
        channel,
        contains('SshConnectionService.refresh(applicationContext)'),
      );
      expect(
        _body(channel, 'resumedActivity'),
        contains('Lifecycle.State.RESUMED'),
      );
      expect(
        channel,
        contains('resumedActivity()?.ensureNotificationPermission()'),
      );
    });

    test('b9baeaed: data sync deadline belongs to one service lifetime', () {
      final create = _body(service, 'onCreate');
      expect(create, contains('Build.VERSION_CODES.VANILLA_ICE_CREAM'));
      expect(create, contains('postDelayed(stopBeforeTimeout'));
      expect(_body(service, 'onStartCommand'), isNot(contains('postDelayed')));
      expect(
        _body(service, 'onDestroy'),
        contains('removeCallbacks(stopBeforeTimeout)'),
      );
      expect(
        service,
        contains('if (instance === this) stopAfterForegroundServiceTimeout()'),
      );
    });

    test('the wake lock is held for checks and transfers, not for hours', () {
      expect(service, isNot(contains('24 * 60 * 60')));
      expect(RegExp(r'\.acquire\(').allMatches(service), hasLength(1));
      expect(
        service,
        contains('holdWakeLock() = wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS)'),
      );
      expect(
        _body(service, 'hidePresentation'),
        contains('stopKeepingAlive()'),
      );
      final stop = _body(service, 'stopKeepingAlive');
      expect(stop, contains('cancel(connectionCheckIntent())'));
      expect(stop, contains('unregisterReceiver(connectionCheckReceiver)'));
      expect(stop, contains('releaseWakeLockIfIdle()'));
      final check = _body(service, 'checkConnections');
      expect(
        check.indexOf('scheduleConnectionCheck()'),
        lessThan(check.indexOf('holdWakeLock()')),
      );
      expect(check, contains('postDelayed(connectionCheckTimeout'));
      expect(service, contains('ContextCompat.RECEIVER_NOT_EXPORTED'));
    });

    test('320a5e10: live service stops directly before cleanup', () {
      final stop = _body(service, 'stopServiceUnlessStarting');
      expect(
        stop.indexOf('it.stopImmediately()'),
        lessThan(stop.indexOf('!startRequested')),
      );
      final immediate = _body(service, 'stopImmediately');
      expect(
        immediate.indexOf('stopForeground(STOP_FOREGROUND_REMOVE)'),
        lessThan(immediate.indexOf('stopSelf()')),
      );
      expect(
        immediate.indexOf('stopSelf()'),
        lessThan(immediate.indexOf('hidePresentation()')),
      );
      expect(
        _body(service, 'stopAfterForegroundServiceTimeout'),
        contains('stopImmediately()'),
      );
      final callbacks = RegExp(
        r'override fun onTimeout\([^{}]*\)\s*\{([^{}]*)\}',
      ).allMatches(service);
      expect(callbacks, hasLength(2));
      for (final callback in callbacks) {
        expect(
          callback.group(1),
          contains('stopAfterForegroundServiceTimeout()'),
        );
      }
      expect(
        _body(service, 'onMain'),
        contains('Looper.myLooper() == Looper.getMainLooper()'),
      );
      expect(_body(service, 'onMain'), contains('mainHandler.post'));
    });

    test('d6046c28/7487bf9a: optional notification work cannot delay service callbacks', () {
      expect(service, isNot(contains('ensureSharedFlutterEngine')));
      final refresh = _body(service, 'refreshPresentation');
      expect(
        refresh.indexOf('notificationExecutor.execute'),
        lessThan(refresh.indexOf('buildNotification(status)')),
      );
      expect(
        refresh,
        contains(
          'instance === this && isPresenting && presentationGeneration == generation',
        ),
      );
      expect(
        _body(service, 'hidePresentation'),
        contains('presentationGeneration++'),
      );
    });

    test(
      'd6046c28/7487bf9a: content provider reads run off the platform thread',
      () {
        final configure = _body(activity, 'configureFlutterEngine');
        expect(configure, contains('makeBackgroundTaskQueue()'));
        final transfer = _body(activity, 'handleTransferIntent');
        expect(
          transfer.indexOf('transferExecutor.execute'),
          lessThan(transfer.indexOf('readBoundedContent(')),
        );
        expect(
          transfer,
          contains('generation == transferGeneration && !isDestroyed'),
        );
        expect(_body(activity, 'onDestroy'), contains('transferGeneration++'));
        expect(
          _body(activity, 'isTransferIntent'),
          isNot(contains('resolveContentDisplayName')),
        );
      },
    );

    test('explicit app close notifications never initialize a new engine', () {
      expect(
        _body(service, 'onTaskRemoved'),
        contains('SshServiceChannelHandler.notifyExplicitAppClose()'),
      );
      expect(
        _body(activity, 'onDestroy'),
        contains('if (isFinishing && !isChangingConfigurations)'),
      );
      expect(
        _body(activity, 'onDestroy'),
        contains('SshServiceChannelHandler.notifyExplicitAppClose()'),
      );
      expect(
        _body(channel, 'notifyExplicitAppClose'),
        contains('methodChannel?.invokeMethod("onExplicitAppClose", null)'),
      );
      expect(
        _body(channel, 'notifyExplicitAppClose'),
        isNot(contains('ensureSharedFlutterEngine')),
      );
    });
  });
}
