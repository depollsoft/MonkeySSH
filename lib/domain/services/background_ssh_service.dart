import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Platform service that publishes SSH session status to native background UI.
///
/// On Android this controls the foreground-service notification.
/// On iOS this controls the Live Activity shown while the app is backgrounded.
///
/// This surface reports status only; iOS may still suspend the app shortly
/// after it enters the background.
class BackgroundSshService {
  BackgroundSshService._();

  static const _channel = MethodChannel('xyz.depollsoft.monkeyssh/ssh_service');
  static final Set<VoidCallback> _explicitAppCloseListeners = {};
  static Future<void> Function()? _connectionCheck;
  static bool _channelHandlerInstalled = false;
  static ValueChanged<String?>? _activityTokenChanged;

  /// Receives ActivityKit update tokens only while push is enabled on iOS.
  static Future<void> setLiveActivityPush(ValueChanged<String?>? onToken) {
    _activityTokenChanged = onToken;
    _installChannelHandler();
    return _dispatchStatus('setLiveActivityPush', 'configure live activity', {
      'enabled': onToken != null,
    });
  }

  /// Registers [listener] to be notified when the native platform reports an
  /// explicit whole-app close (for example Android finishing the activity or
  /// swiping away from Recents). Returns a callback that unregisters it.
  static VoidCallback addExplicitAppCloseListener(VoidCallback listener) {
    _explicitAppCloseListeners.add(listener);
    _installChannelHandler();
    return () => _explicitAppCloseListeners.remove(listener);
  }

  /// Registers [check], which Android runs every few minutes while the app is
  /// in the background. The phone stays awake until it completes, for at most
  /// 35 seconds. Returns a callback that unregisters it.
  static VoidCallback setConnectionCheck(Future<void> Function() check) {
    _connectionCheck = check;
    _installChannelHandler();
    return () {
      if (identical(_connectionCheck, check)) _connectionCheck = null;
    };
  }

  static void _installChannelHandler() {
    if (_channelHandlerInstalled) return;
    _channelHandlerInstalled = true;
    _channel.setMethodCallHandler(_handleIncomingMethodCall);
  }

  static Future<void> _handleIncomingMethodCall(MethodCall call) async {
    if (call.method == 'onLiveActivityToken') {
      _activityTokenChanged?.call(call.arguments as String?);
      return;
    }
    if (call.method == 'onCheckConnections') {
      await _connectionCheck?.call();
      return;
    }
    if (call.method == 'onExplicitAppClose') {
      for (final listener in _explicitAppCloseListeners.toList(
        growable: false,
      )) {
        listener();
      }
    }
  }

  /// Whether this platform has an ongoing connection notification.
  static bool get isSupported =>
      debugIsSupportedPlatformOverride ??
      (!kIsWeb && (Platform.isAndroid || Platform.isIOS));
  static bool get _supportsBatteryOptimizationControls =>
      debugIsAndroidPlatformOverride ?? (!kIsWeb && Platform.isAndroid);

  /// Overrides platform support checks in tests.
  ///
  /// Set to `null` to use the real runtime platform detection.
  @visibleForTesting
  static bool? debugIsSupportedPlatformOverride;

  /// Overrides Android-only battery optimization support checks in tests.
  ///
  /// Set to `null` to use the real runtime platform detection.
  @visibleForTesting
  static bool? debugIsAndroidPlatformOverride;

  /// Whether Android battery-optimization controls are available.
  static bool get supportsBatteryOptimizationControls =>
      _supportsBatteryOptimizationControls;

  /// Publish the latest active connection status to native background UI.
  static Future<void> updateStatus({
    required int connectionCount,
    required int connectedCount,
    int workingCount = 0,
    int waitingCount = 0,
  }) => _dispatchStatus('updateStatus', 'update background SSH status', {
    'connectionCount': connectionCount,
    'connectedCount': connectedCount,
    if (workingCount > 0) 'workingCount': workingCount,
    if (waitingCount > 0) 'waitingCount': waitingCount,
  });

  /// Tell native background UI whether the app is currently foregrounded.
  static Future<void> setForegroundState({required bool isForeground}) =>
      _dispatchStatus('setForegroundState', 'update background SSH lifecycle', {
        'isForeground': isForeground,
      });

  /// Stop the background service.
  static Future<void> stop() =>
      _dispatchStatus('stopService', 'stop background SSH status');

  static Future<void> _dispatchStatus(
    String method,
    String operation, [
    Map<String, Object>? arguments,
  ]) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on PlatformException catch (error) {
      if (kDebugMode) {
        debugPrint('Failed to $operation: ${error.message ?? error.code}');
      }
    } on MissingPluginException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'Failed to $operation: ${error.message ?? 'missing plugin'}',
        );
      }
    }
  }

  /// Whether Android battery optimization is already disabled for the app.
  static Future<bool?> isBatteryOptimizationIgnored() async {
    if (!_supportsBatteryOptimizationControls) {
      return true;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'isBatteryOptimizationIgnored',
          ) ??
          false;
    } on PlatformException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'Failed to read Android battery optimization status: '
          '${error.message ?? error.code}',
        );
      }
      return null;
    } on MissingPluginException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'Failed to read Android battery optimization status: '
          '${error.message ?? 'missing plugin'}',
        );
      }
      return null;
    }
  }

  /// Open Android settings so the user can disable battery optimization.
  static Future<bool> requestDisableBatteryOptimization() async {
    if (!_supportsBatteryOptimizationControls) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'requestDisableBatteryOptimization',
          ) ??
          false;
    } on PlatformException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'Failed to open Android battery optimization settings: '
          '${error.message ?? error.code}',
        );
      }
      return false;
    } on MissingPluginException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'Failed to open Android battery optimization settings: '
          '${error.message ?? 'missing plugin'}',
        );
      }
      return false;
    }
  }
}
