// ignore_for_file: public_member_api_docs

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_metadata.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/monetization.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/push/push_messaging_gateway.dart';
import '../../domain/services/telemetry_service.dart';

String settingsThemeModeLabel(ThemeMode mode) => switch (mode) {
  ThemeMode.light => 'Light',
  ThemeMode.dark => 'Dark',
  ThemeMode.system => 'System default',
};

String settingsBiometricSubtitle({
  required bool isAuthKnown,
  required bool isAuthConfigured,
  required BiometricAvailability availability,
}) {
  if (!isAuthKnown) {
    return 'Checking security status';
  }
  if (!availability.isBiometricHardwareSupported) {
    return availability.isDeviceAuthSupported
        ? 'Device lock is available, but no biometric hardware was reported'
        : 'Biometric hardware not supported on this device';
  }
  if (!isAuthConfigured) {
    return availability.needsBiometricEnrollment
        ? 'Enroll fingerprint or face in system settings before enabling'
        : 'Set up app lock first';
  }
  if (availability.canAuthenticateWithBiometrics) {
    return 'Use fingerprint or face to unlock';
  }
  return 'Enroll fingerprint or face in system settings, then return and re-check';
}

String settingsTelemetrySubtitle({
  required TelemetryServiceStatus status,
  required bool enabled,
}) {
  if (status != TelemetryServiceStatus.ready) {
    return switch (status) {
      TelemetryServiceStatus.disabledByBuild => 'Not available in this build.',
      TelemetryServiceStatus.unsupportedPlatform =>
        'Not available on this platform.',
      TelemetryServiceStatus.initializationFailed =>
        'Unavailable because Firebase could not initialize.',
      TelemetryServiceStatus.ready => '',
    };
  }
  if (!enabled) {
    return 'Off. When on, MonkeySSH shares anonymous feature usage and sanitized crash reports.';
  }
  return 'On. Never includes hostnames, usernames, commands, terminal output, paths, clipboard, or credentials.';
}

String settingsCursorStyleLabel(String style) => switch (style) {
  'block' => 'Block',
  'underline' => 'Underline',
  'bar' => 'Bar',
  _ => style,
};

String settingsVersionLabel(AsyncValue<AppMetadata> appMetadata) =>
    appMetadata.when(
      data: (value) => value.versionLabel,
      loading: () => 'Loading...',
      error: (_, _) => 'Unavailable',
    );

String settingsSubscriptionLabel(MonetizationState state) => state.isProUnlocked
    ? state.usesNearbyPro
          ? 'Shared through Nearby sync'
          : state.isLifetimeUnlocked
          ? 'Lifetime — unlocked on this device'
          : 'Unlocked on this device'
    : 'Unlock transfers, automation, and agent launch presets';

String settingsAutoLockLabel({
  required bool isAuthKnown,
  required bool isAuthConfigured,
  required int autoLockTimeout,
}) => !isAuthKnown
    ? 'Checking security status'
    : isAuthConfigured
    ? autoLockTimeout == 0
          ? 'Disabled'
          : '$autoLockTimeout minute${autoLockTimeout == 1 ? '' : 's'}'
    : 'Set up app lock first';

/// Concise summary shown on the Appearance row of the Settings hub.
String settingsAppearanceSummary({
  required ThemeMode themeMode,
  required String fontLabel,
  required double fontSize,
}) {
  final mode = switch (themeMode) {
    ThemeMode.system => 'System',
    ThemeMode.light => 'Light',
    ThemeMode.dark => 'Dark',
  };
  final compactFont = fontLabel == 'System Monospace'
      ? 'System Mono'
      : fontLabel;
  return '$mode · ${fontSize.round()} pt · $compactFont';
}

/// Concise summary shown on the Terminal & Input row of the Settings hub.
String settingsTerminalSummary({
  required bool wakeLock,
  required bool pathLinks,
  required bool sharedClipboard,
}) {
  final parts = <String>[
    if (wakeLock) 'Awake',
    if (pathLinks) 'Links',
    if (sharedClipboard) 'Clipboard',
    'Keyboard',
  ];
  return parts.take(3).join(' · ');
}

/// Concise summary shown on the Agents row of the Settings hub.
String settingsAgentsSummary({required AgentWindowModePreference windowMode}) =>
    windowMode.label;

/// Concise summary shown on the Notifications row of the Settings hub.
String settingsNotificationsSummary({
  required bool bellSound,
  required bool desktopNotifications,
  required bool pushAvailable,
  required bool pushEnabled,
  PushSetupFailure? pushFailure,
}) {
  final inSession = switch ((bellSound, desktopNotifications)) {
    (true, true) => 'Bell & desktop',
    (true, false) => 'Bell only',
    (false, true) => 'Desktop only',
    (false, false) => 'In-session off',
  };
  if (!pushAvailable) {
    return inSession;
  }
  if (pushFailure == PushSetupFailure.permissionDenied) {
    return '$inSession · Push blocked';
  }
  if (pushEnabled && pushFailure != null) {
    return '$inSession · Push unconfirmed';
  }
  return '$inSession · Push ${pushEnabled ? 'on' : 'off'}';
}

/// Concise trust summary shown on the Security & Privacy row of the hub.
String settingsSecuritySummary({
  required AuthState authState,
  required bool telemetryAvailable,
  required bool telemetryEnabled,
}) {
  final lockPart = switch (authState) {
    AuthState.unknown => 'Checking lock',
    AuthState.locked || AuthState.unlocked => 'App lock on',
    AuthState.notConfigured => 'App lock off',
  };
  if (!telemetryAvailable) {
    return lockPart;
  }
  return '$lockPart · Analytics ${telemetryEnabled ? 'on' : 'off'}';
}
