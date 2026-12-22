import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import 'app/agent_signature_prompt.dart';
import 'app/app.dart';
import 'app/app_metadata.dart';
import 'app/host_key_prompt.dart';
import 'app/interactive_auth_prompt.dart';
import 'app/paced_widgets_binding.dart';
import 'data/database/database.dart';
import 'data/repositories/snippet_repository.dart';
import 'domain/services/diagnostics_log_service.dart';
import 'domain/services/host_agent_forwarding_service.dart';
import 'domain/services/host_key_prompt_handler_provider.dart';
import 'domain/services/interactive_auth_prompt.dart';
import 'domain/services/performance_diagnostics_service.dart';
import 'domain/services/push/push_background_message.dart';
import 'domain/services/settings_service.dart';
import 'domain/services/ssh_error_policy.dart';
import 'domain/services/telemetry_service.dart';
import 'domain/services/user_engagement.dart';
import 'presentation/widgets/terminal_scrollback_export.dart';

/// Entry point for the MonkeySSH client.
Future<void> main() async {
  PacedWidgetsBinding.ensureInitialized();
  _installBundledLicenses();
  _installPerformanceDiagnostics();
  // Before the first widget, so that everything else that follows the app's
  // lifecycle already sees the new level.
  UserEngagementMonitor.instance.start();
  final database = AppDatabase();
  final settingsService = SettingsService(database);
  // Preload non-draft settings in a single SQLite query in parallel with
  // Firebase initialization so theme/font/settings notifiers resolve
  // synchronously on the first frame without theme flash.
  final preloadFuture = settingsService.preload().catchError((Object _) {});
  final telemetryService = await createTelemetryService(
    settingsService: settingsService,
    waitForSdkCollectionSync: false,
  );
  await preloadFuture;
  installTelemetryErrorHandlers(telemetryService);
  // Android shows pushes itself (they arrive as data only). Registering the
  // handler only names the entry point; it contacts nothing.
  if (telemetryService.status == TelemetryServiceStatus.ready &&
      defaultTargetPlatform == TargetPlatform.android) {
    registerPushBackgroundMessageHandler();
  }
  runApp(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        settingsServiceProvider.overrideWithValue(settingsService),
        telemetryServiceProvider.overrideWithValue(telemetryService),
        hostKeyPromptHandlerProvider.overrideWith(
          (ref) => createHostKeyPromptHandler(),
        ),
        interactiveAuthPromptHandlerProvider.overrideWith(
          (ref) => createInteractiveAuthPromptHandler(),
        ),
        sshAgentSignaturePromptHandlerProvider.overrideWith(
          (ref) => createAgentSignaturePromptHandler(),
        ),
      ],
      child: const FluttyApp(),
    ),
  );
  if (!settingsService.isPreloaded ||
      settingsService.peekString(snippetKeyTokensEscapedSetting) == null) {
    unawaited(_escapeLegacySnippetKeyTokens(database));
  }
  // Scrollback exports left from an earlier run stay in temporary storage
  // only until the next start.
  unawaited(cleanUpTerminalScrollbackExports().catchError((Object _) => 0));
}

// Snippets saved before `{key:...}` tokens existed must keep sending the same
// text. A failure only leaves them unescaped; it must not stop the app.
Future<void> _escapeLegacySnippetKeyTokens(AppDatabase database) async {
  try {
    await SnippetRepository(database).escapeLegacyKeyTokens();
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'snippets',
      'key_token_escape_failed',
      fields: {'errorType': error.runtimeType},
    );
  }
}

/// Registers bundled licenses without starting the app in tests.
@visibleForTesting
void installBundledLicensesForTesting() => _installBundledLicenses();

void _installBundledLicenses() {
  LicenseRegistry.addLicense(() async* {
    final license = await rootBundle.loadString(
      'remote/monkeymux/conpty/LICENSE.microsoft-terminal',
    );
    yield LicenseEntryWithLineBreaks(const [
      'Microsoft Windows Terminal ConPTY',
    ], license);
    final interLicense = await rootBundle.loadString(
      'assets/fonts/OFL-Inter.txt',
    );
    yield LicenseEntryWithLineBreaks(const ['Inter'], interLicense);
    final jetBrainsMonoLicense = await rootBundle.loadString(
      'assets/fonts/OFL-JetBrainsMono.txt',
    );
    yield LicenseEntryWithLineBreaks(const [
      'JetBrains Mono',
    ], jetBrainsMonoLicense);
  });
}

void _installPerformanceDiagnostics() {
  if (!isDiagnosticsLoggingEnabled) {
    return;
  }
  // Frame jank monitor: discriminates UI-thread vs raster-thread stalls.
  PerformanceDiagnosticsService.instance.start();
  // Surface terminal image inflate/decode timing from the vendored xterm.
  terminalGraphicsDecodeObserver =
      ({
        required int payloadBytes,
        required int inflateMicros,
        required int decodeMicros,
        required bool compressed,
        required bool success,
        String? imageId,
        String? action,
        bool? reused,
      }) => logTerminalGraphicsDecode(
        TerminalGraphicsDecodeStats(
          payloadBytes: payloadBytes,
          inflateMicros: inflateMicros,
          decodeMicros: decodeMicros,
          compressed: compressed,
          success: success,
          imageId: imageId,
          action: action,
          reused: reused ?? false,
        ),
      );
}

/// Installs the last-resort reporters while preserving existing error handlers.
@visibleForTesting
void installTelemetryErrorHandlers(TelemetryService telemetryService) {
  final previousFlutterErrorHandler = FlutterError.onError;
  FlutterError.onError = (details) {
    if (previousFlutterErrorHandler != null) {
      previousFlutterErrorHandler(details);
    } else {
      FlutterError.presentError(details);
    }
    unawaited(
      telemetryService.recordFlutterError(details).catchError((Object _) {}),
    );
  };

  final previousPlatformErrorHandler = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    var absorbed = false;
    if (isExpectedSshChannelTeardownError(error, stackTrace)) {
      absorbed = true;
      DiagnosticsLogService.instance.info(
        'ssh.channel',
        'late_write_ignored',
        fields: {'errorType': error.runtimeType},
      );
    } else if (isExpectedSshOperationError(error, stackTrace)) {
      absorbed = true;
      DiagnosticsLogService.instance.warning(
        'ssh.operation',
        'unhandled_failure_absorbed',
        fields: {'errorType': error.runtimeType},
      );
    } else if (_isGoogleFontsLoadFailure(error, stackTrace)) {
      absorbed = true;
      DiagnosticsLogService.instance.warning(
        'fonts',
        'runtime_load_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    unawaited(
      telemetryService
          .recordError(error, stackTrace, fatal: !absorbed, absorbed: absorbed)
          .catchError((Object _) {}),
    );
    final previouslyHandled =
        previousPlatformErrorHandler?.call(error, stackTrace) ?? false;
    return absorbed || previouslyHandled;
  };
}

// Google Fonts falls back to the platform font after an HTTP fetch failure.
bool _isGoogleFontsLoadFailure(Object error, StackTrace stackTrace) =>
    error is Exception &&
    stackTrace.toString().contains('_httpFetchFontAndSaveToDevice');
