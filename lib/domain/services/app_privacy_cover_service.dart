import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth_service.dart';
import 'settings_service.dart';

/// Whether [platform] supports hiding the app window in the OS app switcher.
bool supportsAppSwitcherPrivacyCover(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.iOS || TargetPlatform.android => true,
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux ||
      TargetPlatform.fuchsia => false,
    };

/// Effective app-switcher privacy cover state.
///
/// Defaults to `true` whenever app lock is configured (`locked` or `unlocked`)
/// and `false` otherwise, unless the user explicitly overrides the setting.
final effectiveAppSwitcherPrivacyCoverProvider = Provider<bool>((ref) {
  final preference = ref.watch(appSwitcherPrivacyCoverNotifierProvider);
  return switch (preference) {
    AppSwitcherPrivacyCoverPreference.enabled => true,
    AppSwitcherPrivacyCoverPreference.disabled => false,
    AppSwitcherPrivacyCoverPreference.automatic => switch (ref.watch(
      authStateProvider,
    )) {
      AuthState.locked || AuthState.unlocked => true,
      AuthState.unknown || AuthState.notConfigured => false,
    },
  };
});

/// Provider for the native app-switcher privacy cover bridge.
final appPrivacyCoverServiceProvider = Provider<AppPrivacyCoverService>(
  (ref) => AppPrivacyCoverService(),
);

/// Bridges the app-switcher privacy cover setting to iOS and Android native
/// window protection.
class AppPrivacyCoverService {
  /// Creates an [AppPrivacyCoverService].
  AppPrivacyCoverService({
    MethodChannel? channel,
    TargetPlatform Function()? platformResolver,
  }) : _channel = channel ?? _defaultChannel,
       _platformResolver = platformResolver ?? _defaultPlatformResolver;

  static const _defaultChannel = MethodChannel(
    'xyz.depollsoft.monkeyssh/app_privacy',
  );

  static TargetPlatform _defaultPlatformResolver() => defaultTargetPlatform;

  final MethodChannel _channel;
  final TargetPlatform Function() _platformResolver;
  bool? _lastSentEnabled;
  Future<void> _pendingUpdate = Future<void>.value();

  /// Updates the native app-switcher privacy cover state if supported on this
  /// platform.
  Future<void> setEnabled({required bool enabled}) {
    final next = _pendingUpdate.then((_) => _applyEnabled(enabled));
    _pendingUpdate = next.catchError((Object _) {});
    return next;
  }

  Future<void> _applyEnabled(bool enabled) async {
    if (!supportsAppSwitcherPrivacyCover(_platformResolver())) {
      return;
    }
    if (_lastSentEnabled == enabled) {
      return;
    }
    try {
      await _channel.invokeMethod<bool>('setAppSwitcherCoverEnabled', enabled);
      _lastSentEnabled = enabled;
    } on MissingPluginException {
      // Desktop hosts and widget tests do not register the native channel.
    } on PlatformException {
      // Leave _lastSentEnabled unchanged so a later change can retry.
    }
  }
}
