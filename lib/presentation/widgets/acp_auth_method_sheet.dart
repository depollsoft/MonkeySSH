/// Sign-in method chooser for ACP agents that require authentication.
///
/// Lists the agent's advertised methods (name, description, and the method
/// type set quietly in mono), runs `agent` methods in place with a cancelable
/// progress state, and hands `terminal` methods back to the caller so they
/// run in the in-app sign-in terminal. Agent-provided text is shown to the
/// user only; it is never logged.
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/router.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/snippet_repository.dart';
import '../../domain/models/acp_authentication.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/terminal_theme.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/acp_auth_browser_service.dart';
import '../../domain/services/acp_json_rpc_connection.dart';
import '../../domain/services/acp_provider_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/terminal_theme_service.dart';
import '../providers/entity_list_providers.dart';
import 'acp_connection_support.dart';
import 'acp_launch_routes.dart';
import 'acp_sign_in_terminal.dart';
import 'cursor_block.dart';
import 'keyboard_toolbar.dart';

/// What the user picked in the sign-in method sheet.
@immutable
sealed class AcpAuthMethodSelection {
  const AcpAuthMethodSelection();
}

/// A protocol choice the session manager acts on.
@immutable
final class AcpAuthMethodChosen extends AcpAuthMethodSelection {
  /// Creates a protocol choice.
  const AcpAuthMethodChosen(this.choice);

  /// The resolved choice.
  final AcpAuthenticationChoice choice;
}

/// The user preferred the provider's own command-line sign-in.
@immutable
final class AcpAuthProviderCommandChosen extends AcpAuthMethodSelection {
  /// Creates a provider-command choice.
  const AcpAuthProviderCommandChosen();
}

/// The user asked to refresh sign-in status by restarting the live session
/// outside this sheet (for agents that do not advertise `auth.status`).
@immutable
final class AcpAuthRefreshRequested extends AcpAuthMethodSelection {
  /// Creates a refresh-by-restart choice.
  const AcpAuthRefreshRequested();
}

/// Shows the sign-in method sheet for [request].
///
/// Picking an `agent` method calls [AcpAuthenticationRequest.authenticate]
/// while the sheet shows progress; success resolves to
/// [AcpAuthenticationCompleted]. Picking a `terminal` method resolves to
/// [AcpAuthenticationInTerminal] without calling `authenticate`. When
/// [offerProviderCommand] is true, the provider's own sign-in command is
/// offered as a fallback. When [offerRefreshAction] is true without
/// [AcpAuthenticationRequest.refreshAuthentication], tapping refresh closes
/// the sheet with [AcpAuthRefreshRequested]. Dismissing or canceling resolves
/// to `null`.
Future<AcpAuthMethodSelection?> showAcpAuthMethodSheet(
  BuildContext context, {
  required AcpAuthenticationRequest request,
  ShareRouteRegistration? registerShareRoute,
  bool offerProviderCommand = false,
  bool offerRefreshAction = false,
}) {
  final key = GlobalKey<_AcpAuthMethodSheetState>();
  return showAcpLaunchSheet<AcpAuthMethodSelection>(
    context,
    register: registerShareRoute,
    onRevoke: () => key.currentState?._revoke(),
    builder: (context) => AcpAuthMethodSheet(
      key: key,
      request: request,
      offerProviderCommand: offerProviderCommand,
      offerRefreshAction: offerRefreshAction,
    ),
  );
}

/// Builds a launch-time chooser that asks with [showAcpAuthMethodSheet].
///
/// [onProviderCommand] runs after the sheet closes when the user prefers the
/// provider's own sign-in command; the launch is then declined.
/// [onRefreshRequested] runs after the sheet closes when the user asks to
/// refresh sign-in outside the sheet; the launch is then declined.
AcpAuthenticationChooser acpAuthenticationChooser(
  BuildContext context, {
  ShareReconnect? share,
  bool offerProviderCommand = false,
  VoidCallback? onProviderCommand,
  VoidCallback? onRefreshRequested,
}) => (request) async {
  // A launch outlives the sheet or screen that started it, and its agent can
  // ask while the user is elsewhere. Ask over whatever is on screen then.
  if (share != null && (!context.mounted || !share.isCurrent())) return null;
  final host = context.mounted ? context : appNavigatorKey.currentContext;
  if (host == null || !host.mounted) return null;
  final selection = await showAcpAuthMethodSheet(
    host,
    registerShareRoute: share?.register,
    request: request,
    offerProviderCommand: offerProviderCommand,
    offerRefreshAction: onRefreshRequested != null,
  );
  if (share != null && (!context.mounted || !share.isCurrent())) return null;
  switch (selection) {
    case AcpAuthMethodChosen(:final choice):
      return choice;
    case AcpAuthProviderCommandChosen():
      onProviderCommand?.call();
      return null;
    case AcpAuthRefreshRequested():
      onRefreshRequested?.call();
      return null;
    case null:
      return null;
  }
};

String _generateSignInBrowserNonce() {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 16; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Runs [launch] in the in-app sign-in terminal on [session] (or the host's
/// active SSH connection when [session] is omitted), resolving to `true` only
/// after a zero exit status or when the user confirms completion.
Future<bool> runAcpTerminalSignIn(
  BuildContext context,
  WidgetRef ref,
  AcpTerminalAuthLaunch requested, {
  SshSession? session,
  TerminalThemeData? terminalTheme,
  String? fontFamily,
  double? fontSize,
  bool? tapToShowKeyboard,
  List<KeyboardToolbarSnippet> snippets = const <KeyboardToolbarSnippet>[],
  List<KeyboardToolbarSnippetFolder> snippetFolders =
      const <KeyboardToolbarSnippetFolder>[],
  bool? snippetKeyTokensReady,
  ShareRouteRegistration? registerShareRoute,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  var launch = requested;
  final activeSession =
      session ??
      ref
          .read(sshServiceProvider)
          .getSessionsForHost(launch.hostId)
          .firstOrNull;
  if (isAcpCustomProviderId(launch.providerId)) {
    // A custom agent signs in with the command approved now, never the one
    // captured when its session started.
    final AcpTerminalAuthLaunch? current;
    try {
      current = await currentAcpTerminalSignInLaunch(
        ref.read(acpCustomProviderLookupProvider),
        launch,
        isWindows: activeSession?.remoteIsWindows ?? false,
      );
    } on AcpCustomProviderException catch (error) {
      if (context.mounted) {
        messenger?.showSnackBar(SnackBar(content: Text(error.message)));
      }
      return false;
    }
    if (!context.mounted) return false;
    if (current == null) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text(
            'Approve this agent in Settings › Custom agents before signing '
            'in.',
          ),
        ),
      );
      return false;
    }
    launch = current;
  }
  if (activeSession == null) {
    messenger?.showSnackBar(
      const SnackBar(content: Text('Reconnect to this host to sign in.')),
    );
    return false;
  }
  final browserNonce = _generateSignInBrowserNonce();
  final String command;
  try {
    command = buildAcpTerminalAuthCommand(
      launch,
      isWindows: activeSession.remoteIsWindows,
      browserNonce: browserNonce,
    );
  } on MonkeyMuxAcpBridgeException {
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('This sign-in method can’t run on this host.'),
      ),
    );
    return false;
  }
  if (!context.mounted) return false;
  final brightness = Theme.of(context).brightness;
  final prefs = _resolveSignInTerminalPreferences(
    ref,
    hostId: launch.hostId,
    brightness: brightness,
    terminalTheme: terminalTheme,
    fontFamily: fontFamily,
    fontSize: fontSize,
    tapToShowKeyboard: tapToShowKeyboard,
  );
  final snippetRepo =
      ref.read(databaseProvider.exists) ||
          ref.read(snippetRepositoryProvider.exists)
      ? ref.read(snippetRepositoryProvider)
      : null;
  var resolvedSnippetKeyTokensReady = snippetKeyTokensReady ?? false;
  if (snippetKeyTokensReady == null &&
      snippets.isNotEmpty &&
      snippetRepo != null) {
    try {
      resolvedSnippetKeyTokensReady = await snippetRepo.keyTokensReady();
    } on Object {
      resolvedSnippetKeyTokensReady = false;
    }
    if (!context.mounted) return false;
  }
  return showAcpSignInTerminal(
    context,
    registerShareRoute: registerShareRoute,
    launch: launch,
    browserNonce: browserNonce,
    createBrowserSession: () =>
        AcpAuthBrowserSession(sshSession: activeSession),
    terminalTheme: prefs.terminalTheme,
    fontFamily: prefs.fontFamily,
    fontSize: prefs.fontSize,
    tapToShowKeyboard: prefs.tapToShowKeyboard,
    snippets: snippets,
    snippetFolders: snippetFolders,
    snippetKeyTokensReady: resolvedSnippetKeyTokensReady,
    onLoadSnippets: snippetRepo != null
        ? () => _loadSignInTerminalSnippets(snippetRepo)
        : null,
    start: ({required columns, required rows, required cancelled}) =>
        startAcpSignInOverSsh(
          activeSession,
          command,
          cancelled: cancelled,
          columns: columns,
          rows: rows,
        ),
  );
}

({
  TerminalThemeData? terminalTheme,
  String? fontFamily,
  double? fontSize,
  bool tapToShowKeyboard,
})
_resolveSignInTerminalPreferences(
  WidgetRef ref, {
  required int hostId,
  required Brightness brightness,
  TerminalThemeData? terminalTheme,
  String? fontFamily,
  double? fontSize,
  bool? tapToShowKeyboard,
}) {
  Host? host;
  if (ref.read(allHostsProvider.exists)) {
    final hosts = ref.read(allHostsProvider).asData?.value;
    if (hosts != null) {
      for (final candidate in hosts) {
        if (candidate.id == hostId) {
          host = candidate;
          break;
        }
      }
    }
  }

  final hasSettings = ref.read(settingsServiceProvider.exists);

  var resolvedTheme = terminalTheme;
  if (resolvedTheme == null) {
    final isDark = brightness == Brightness.dark;
    final appOverride = ref.read(terminalAppThemeOverrideProvider.exists)
        ? ref.read(terminalAppThemeOverrideProvider)
        : null;
    if (appOverride?.previewTheme case final preview?) {
      resolvedTheme = preview;
    } else {
      final hostThemeId = isDark
          ? host?.terminalThemeDarkId
          : host?.terminalThemeLightId;
      var allowHostOverride = false;
      if (hostThemeId != null &&
          (ref.read(monetizationStateProvider.exists) ||
              ref.read(monetizationServiceProvider.exists))) {
        final monetizationState = ref.read(monetizationStateProvider.exists)
            ? ref.read(monetizationStateProvider).asData?.value
            : ref.read(monetizationServiceProvider).currentState;
        allowHostOverride =
            monetizationState?.allowsFeature(
              MonetizationFeature.hostSpecificThemes,
            ) ??
            false;
      }
      final overrideThemeId = isDark
          ? appOverride?.darkThemeId
          : appOverride?.lightThemeId;
      String? globalThemeId;
      var additionalThemes = TerminalThemes.all;
      if (ref.read(terminalThemeSettingsProvider.exists) || hasSettings) {
        final themeSettings = ref.read(terminalThemeSettingsProvider);
        globalThemeId = isDark
            ? themeSettings.darkThemeId
            : themeSettings.lightThemeId;
        final loadedThemes = ref.read(allTerminalThemesProvider.exists)
            ? ref.read(allTerminalThemesProvider).asData?.value
            : null;
        if (loadedThemes != null) {
          additionalThemes = loadedThemes;
        } else if (hasSettings) {
          final settings = ref.read(settingsServiceProvider);
          if (settings.isPreloaded) {
            final custom = decodeCustomTerminalThemes(
              settings.peekString(SettingKeys.customTerminalThemes),
            );
            if (custom.isNotEmpty) {
              additionalThemes = [...TerminalThemes.all, ...custom];
            }
          }
        }
      }
      final chosenThemeId =
          overrideThemeId ??
          (allowHostOverride ? hostThemeId : null) ??
          globalThemeId;
      if (chosenThemeId != null) {
        resolvedTheme = TerminalThemes.resolveById(
          brightness: brightness,
          themeId: chosenThemeId,
          additionalThemes: additionalThemes,
        );
      }
    }
  }

  var resolvedFontFamily = fontFamily ?? host?.terminalFontFamily;
  if (resolvedFontFamily == null &&
      (ref.read(fontFamilyNotifierProvider.exists) || hasSettings)) {
    resolvedFontFamily = ref.read(fontFamilyNotifierProvider);
  }

  var resolvedFontSize = fontSize;
  if (resolvedFontSize == null &&
      (ref.read(fontSizeNotifierProvider.exists) || hasSettings)) {
    resolvedFontSize = ref.read(fontSizeNotifierProvider);
  }

  var resolvedTapToShowKeyboard = tapToShowKeyboard ?? true;
  if (tapToShowKeyboard == null &&
      (ref.read(tapToShowKeyboardNotifierProvider.exists) || hasSettings)) {
    resolvedTapToShowKeyboard = ref.read(tapToShowKeyboardNotifierProvider);
  }

  return (
    terminalTheme: resolvedTheme,
    fontFamily: resolvedFontFamily,
    fontSize: resolvedFontSize,
    tapToShowKeyboard: resolvedTapToShowKeyboard,
  );
}

Future<
  ({
    List<KeyboardToolbarSnippet> snippets,
    List<KeyboardToolbarSnippetFolder> folders,
    bool keyTokensReady,
  })
>
_loadSignInTerminalSnippets(SnippetRepository snippetRepo) async {
  final keyTokensReady = await snippetRepo.keyTokensReady();
  final loadedSnippets = await snippetRepo.getAll();
  final loadedFolders = await snippetRepo.getAllFolders();
  return (
    snippets: [
      for (final snippet in loadedSnippets)
        KeyboardToolbarSnippet(
          id: snippet.id,
          name: snippet.name,
          command: snippet.command,
          folderId: snippet.folderId,
        ),
    ],
    folders: [
      for (final folder in loadedFolders)
        KeyboardToolbarSnippetFolder(id: folder.id, name: folder.name),
    ],
    keyTokensReady: keyTokensReady,
  );
}

/// Resolves [providerId]'s own terminal recovery command (sign-in or Mac
/// keychain unlock) and runs it directly inside [AcpSignInTerminalScreen].
///
/// Returns `true` when the command ran and exited with status zero, `false`
/// when it was cancelled or failed, or `null` when [providerId] declares no
/// recovery command for [errorKind] (callers can fall back to opening the
/// host's regular terminal).
Future<bool?> runAcpProviderTerminalSignIn(
  BuildContext context,
  WidgetRef ref, {
  required int hostId,
  required String providerId,
  required String providerLabel,
  String workingDirectory = '~',
  AcpSessionErrorKind? errorKind,
  SshSession? session,
  TerminalThemeData? terminalTheme,
  String? fontFamily,
  double? fontSize,
  bool? tapToShowKeyboard,
  List<KeyboardToolbarSnippet> snippets = const <KeyboardToolbarSnippet>[],
  List<KeyboardToolbarSnippetFolder> snippetFolders =
      const <KeyboardToolbarSnippetFolder>[],
  bool? snippetKeyTokensReady,
  ShareRouteRegistration? registerShareRoute,
}) async {
  final activeSession =
      session ??
      ref.read(sshServiceProvider).getSessionsForHost(hostId).firstOrNull;
  final command = await resolveAcpTerminalAuthCommand(
    providerId: providerId,
    session: activeSession,
    monkeyMux: ref.read(monkeyMuxServiceProvider),
    errorKind: errorKind,
  );
  if (command == null) return null;
  if (!context.mounted) return false;
  final isKeychainUnlock = errorKind == AcpSessionErrorKind.keychainLocked;
  final launch = AcpTerminalAuthLaunch(
    hostId: hostId,
    providerId: providerId,
    providerLabel: providerLabel,
    method: AcpAuthMethod(
      id: isKeychainUnlock ? 'keychain-unlock' : 'provider-terminal-sign-in',
      name: isKeychainUnlock ? 'Unlock Mac keychain' : 'Terminal sign-in',
      type: AcpAuthMethod.terminalType,
      description: isKeychainUnlock
          ? 'Enter your Mac login password to unlock credentials for '
                '$providerLabel.'
          : null,
    ),
    argv: command.argv,
    environment: const <String, String>{},
    workingDirectory: workingDirectory.trim().isEmpty
        ? '~'
        : workingDirectory.trim(),
  );
  return runAcpTerminalSignIn(
    context,
    ref,
    launch,
    registerShareRoute: registerShareRoute,
    session: activeSession,
    terminalTheme: terminalTheme,
    fontFamily: fontFamily,
    fontSize: fontSize,
    tapToShowKeyboard: tapToShowKeyboard,
    snippets: snippets,
    snippetFolders: snippetFolders,
    snippetKeyTokensReady: snippetKeyTokensReady,
  );
}

/// The sign-in method chooser surface.
class AcpAuthMethodSheet extends StatefulWidget {
  /// Creates the chooser.
  const AcpAuthMethodSheet({
    required this.request,
    this.offerProviderCommand = false,
    this.offerRefreshAction = false,
    this.onOpenLink,
    super.key,
  });

  /// The pending sign-in request.
  final AcpAuthenticationRequest request;

  /// Whether to offer the provider's own command-line sign-in.
  final bool offerProviderCommand;

  /// Whether to offer a refresh button that closes the sheet with
  /// [AcpAuthRefreshRequested] when [AcpAuthenticationRequest.refreshAuthentication]
  /// is not set.
  final bool offerRefreshAction;

  /// Optional external link opener override for `env_var` documentation links.
  final Future<bool> Function(Uri uri)? onOpenLink;

  @override
  State<AcpAuthMethodSheet> createState() => _AcpAuthMethodSheetState();
}

class _AcpAuthMethodSheetState extends State<AcpAuthMethodSheet> {
  AcpAuthMethod? _authenticating;
  AcpAuthBrowserLaunch? _browserLaunch;
  AcpSessionError? _error;
  var _refreshing = false;
  var _generation = 0;
  AcpRequestCancellation? _pendingSignIn;
  bool _revoked = false;

  void _revoke() {
    _revoked = true;
    _generation++;
    _pendingSignIn?.cancel();
    _pendingSignIn = null;
  }

  @override
  void dispose() {
    // Dismissing the sheet mid sign-in abandons it, like Cancel does.
    _pendingSignIn?.cancel();
    super.dispose();
  }

  Future<void> _choose(AcpAuthMethod method) async {
    if (_revoked || method.isEnvVar || _refreshing) return;
    if (method.isTerminal) {
      Navigator.of(context)
          .pop(AcpAuthMethodChosen(AcpAuthenticationInTerminal(method)));
      return;
    }
    final generation = ++_generation;
    setState(() {
      _authenticating = method;
      _browserLaunch = null;
      _error = null;
    });
    final cancellation = _pendingSignIn = AcpRequestCancellation();
    final error = await widget.request.authenticate(
      method,
      cancellation: cancellation,
      onBrowserLaunch: (launch) {
        if (!mounted || generation != _generation) return;
        setState(() => _browserLaunch = launch);
      },
    );
    if (identical(_pendingSignIn, cancellation)) _pendingSignIn = null;
    if (!mounted || generation != _generation) return;
    if (error == null) {
      AcpLaunchScope.complete(
        context,
        const AcpAuthMethodChosen(AcpAuthenticationCompleted()),
      );
      return;
    }
    setState(() {
      _authenticating = null;
      _browserLaunch = null;
      _error = error;
    });
  }

  Future<void> _refreshAuthentication() async {
    final refresh = widget.request.refreshAuthentication;
    if (_revoked || refresh == null || _refreshing || _authenticating != null) {
      return;
    }
    final generation = ++_generation;
    setState(() {
      _refreshing = true;
      _error = null;
    });
    final error = await refresh();
    if (!mounted || generation != _generation) return;
    if (error == null) {
      AcpLaunchScope.complete(
        context,
        const AcpAuthMethodChosen(AcpAuthenticationCompleted()),
      );
      return;
    }
    setState(() {
      _refreshing = false;
      _error = error;
    });
  }

  void _cancel() {
    // Stop waiting and tell the agent to stop its login flow; the launch then
    // gives up and releases the agent connection.
    _revoke();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final authenticating = _authenticating;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingLg,
        0,
        FluttyTheme.spacingLg,
        FluttyTheme.spacingLg,
      ),
      child: SingleChildScrollView(
        child: AnimatedSize(
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'sign in to ${widget.request.providerLabel}',
                style: FluttyTheme.displayMono(
                  fontSize: 18,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
              if (authenticating == null)
                ..._buildChooser(context)
              else
                ..._buildProgress(context, authenticating),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openDocsLink(Uri uri) async {
    final opener = widget.onOpenLink;
    final opened = opener != null
        ? await opener(uri)
        : await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Could not open documentation link.')),
      );
    }
  }

  List<Widget> _buildChooser(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final error = _error;
    final displayable = displayableAcpAuthMethods(widget.request.methods);
    final interactiveMethods = [
      for (final method in displayable)
        if (!method.isEnvVar) method,
    ];
    final envVarMethods = [
      for (final method in displayable)
        if (method.isEnvVar) method,
    ];
    return [
      Text(
        '${widget.request.providerLabel} needs you to sign in before it can '
        'start. MonkeySSH never stores third-party credentials.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      ),
      if (error != null) ...[
        const SizedBox(height: FluttyTheme.spacingMd),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 18, color: scheme.error),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                error.message,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
          ],
        ),
      ],
      if (interactiveMethods.isNotEmpty) ...[
        const SizedBox(height: FluttyTheme.spacingMd),
        for (final method in interactiveMethods) ...[
          _AuthMethodTile(
            key: ValueKey('acp-auth-method-${method.id}'),
            method: method,
            onTap: () => unawaited(_choose(method)),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
      ],
      if (envVarMethods.isNotEmpty) ...[
        SizedBox(
          height: interactiveMethods.isEmpty
              ? FluttyTheme.spacingMd
              : FluttyTheme.spacingSm,
        ),
        Text(
          'Environment variable setup',
          style: theme.textTheme.titleSmall?.copyWith(color: scheme.onSurface),
        ),
        const SizedBox(height: FluttyTheme.spacingXs),
        Text(
          'Configure these environment variables on the remote host or in your '
          'custom provider environment, then reconnect.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        for (final method in envVarMethods) ...[
          _EnvVarAuthMethodCard(
            key: ValueKey('acp-auth-env-var-${method.id}'),
            method: method,
            onOpenLink: _openDocsLink,
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
      ],
      const SizedBox(height: FluttyTheme.spacingSm),
      if (widget.offerProviderCommand) ...[
        OutlinedButton.icon(
          onPressed: _refreshing
              ? null
              : () =>
                    Navigator.of(context)
                        .pop(const AcpAuthProviderCommandChosen()),
          icon: const Icon(Icons.terminal),
          label: const Text('Sign in in terminal'),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
      ],
      if (widget.request.refreshAuthentication != null ||
          widget.offerRefreshAction) ...[
        OutlinedButton.icon(
          onPressed: _refreshing
              ? null
              : widget.request.refreshAuthentication != null
              ? () => unawaited(_refreshAuthentication())
              : () =>
                    Navigator.of(context).pop(const AcpAuthRefreshRequested()),
          icon: _refreshing
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh),
          label: Text(
            _refreshing ? 'Checking sign-in…' : 'Refresh sign-in status',
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
      ],
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(interactiveMethods.isEmpty ? 'Close' : 'Not now'),
      ),
    ];
  }

  Future<void> _reopenBrowserLaunch(AcpAuthBrowserLaunch browser) async {
    final opened = await browser.reopen();
    if (!opened && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Could not open sign-in page.')),
      );
    }
  }

  Future<void> _copyText(String text, String confirmation) async {
    await Clipboard.setData(ClipboardData(text: text));
    await HapticFeedback.selectionClick();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(confirmation)));
  }

  List<Widget> _buildProgress(BuildContext context, AcpAuthMethod method) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final description = method.description?.trim();
    final browser = _browserLaunch;
    return [
      Semantics(
        liveRegion: true,
        label: browser != null
            ? browser.loopbackBindFailed
                  ? 'Could not forward the local sign-in callback port over '
                        'SSH for ${widget.request.providerLabel}'
                  : 'Finish signing in to ${widget.request.providerLabel} in '
                        'the browser on this device'
            : 'Waiting for ${widget.request.providerLabel} to finish signing in',
        child: Row(
          children: [
            Text(
              browser != null
                  ? 'finish sign-in in browser'
                  : 'waiting for the agent',
              style: FluttyTheme.monoStyle.copyWith(
                color: scheme.onSurface,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: FluttyTheme.spacingSm),
            CursorBlock(color: scheme.primary, size: 10),
          ],
        ),
      ),
      const SizedBox(height: FluttyTheme.spacingMd),
      Text(
        _methodTitle(method),
        style: theme.textTheme.titleSmall?.copyWith(color: scheme.onSurface),
      ),
      if (description != null && description.isNotEmpty) ...[
        const SizedBox(height: FluttyTheme.spacingXs),
        Text(
          description,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
      const SizedBox(height: FluttyTheme.spacingMd),
      if (browser != null)
        DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  browser.launched
                      ? 'Finish signing in in the browser on this device.'
                      : 'Open the sign-in page on this device to continue.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
                if (browser.loopbackBindFailed) ...[
                  const SizedBox(height: FluttyTheme.spacingXs),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: scheme.error,
                      ),
                      const SizedBox(width: FluttyTheme.spacingXs),
                      Expanded(
                        child: Text(
                          'Could not forward the local sign-in callback port '
                          'over SSH because it is already in use on this '
                          'device. Unless you are connected to this same '
                          'machine, close the app using that port and select '
                          'Open sign-in page to retry.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ] else if (browser.loopbackForwarded) ...[
                  const SizedBox(height: FluttyTheme.spacingXs),
                  Text(
                    'Local sign-in callback is forwarded over SSH. Keep '
                    'MonkeySSH open until sign-in finishes.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (browser.userCode case final code?) ...[
                  const SizedBox(height: FluttyTheme.spacingSm),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                      border: Border.all(color: scheme.outlineVariant),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: FluttyTheme.spacingSm,
                        vertical: FluttyTheme.spacingXs,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              code,
                              style: FluttyTheme.monoStyle.copyWith(
                                color: scheme.onSurface,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 1.2,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: () =>
                                unawaited(_copyText(code, 'Code copied')),
                            tooltip: 'Copy sign-in code',
                            icon: const Icon(Icons.copy_rounded, size: 18),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: FluttyTheme.spacingSm),
                Wrap(
                  spacing: FluttyTheme.spacingSm,
                  runSpacing: FluttyTheme.spacingXs,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: () => unawaited(_reopenBrowserLaunch(browser)),
                      icon: const Icon(Icons.open_in_new, size: 18),
                      label: const Text('Open sign-in page'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(
                        _copyText(browser.uri.toString(), 'Link copied'),
                      ),
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('Copy link'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        )
      else
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline, size: 16, color: scheme.onSurfaceVariant),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                'Sign-in links the agent opens are redirected to the browser '
                'on this device.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      const SizedBox(height: FluttyTheme.spacingLg),
      OutlinedButton(onPressed: _cancel, child: const Text('Cancel sign-in')),
    ];
  }
}

String _methodTitle(AcpAuthMethod method) {
  final name = method.name.trim();
  return name.isEmpty ? method.id : name;
}

/// One advertised method: name, the agent's description, and its type.
class _AuthMethodTile extends StatelessWidget {
  const _AuthMethodTile({required this.method, required this.onTap, super.key});

  final AcpAuthMethod method;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final description = method.description?.trim();
    final terminal = method.isTerminal;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: 12,
            ),
            child: Row(
              children: [
                Icon(
                  terminal ? Icons.terminal : Icons.login,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: FluttyTheme.spacingMd),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _methodTitle(method),
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: scheme.onSurface,
                        ),
                      ),
                      if (description != null && description.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          description,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 2),
                      Text(
                        terminal
                            ? 'Opens sign-in terminal on this device'
                            : 'Signs in through the agent (opens browser here)',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: FluttyTheme.monoStyle.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Text(
                  terminal ? 'terminal' : 'agent',
                  style: FluttyTheme.monoStyle.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Guidance card for an `env_var` authentication method.
///
/// Displays variable names (with copy buttons) and any validated external
/// documentation link; never invokes `authenticate` or `auth/login`.
class _EnvVarAuthMethodCard extends StatelessWidget {
  const _EnvVarAuthMethodCard({
    required this.method,
    required this.onOpenLink,
    super.key,
  });

  final AcpAuthMethod method;
  final Future<void> Function(Uri uri) onOpenLink;

  Future<void> _copyVarName(BuildContext context, String name) async {
    await Clipboard.setData(ClipboardData(text: name));
    await HapticFeedback.selectionClick();
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text('Copied $name')));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final description = method.description?.trim();
    final validatedLink = method.validatedLink;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(FluttyTheme.spacingMd),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.vpn_key_outlined,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    _methodTitle(method),
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Text(
                  AcpAuthMethod.envVarType,
                  style: FluttyTheme.monoStyle.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
            if (description != null && description.isNotEmpty) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                description,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: FluttyTheme.spacingSm),
            for (final (index, envVar) in method.vars.indexed) ...[
              if (index > 0) const SizedBox(height: FluttyTheme.spacingXs),
              _EnvVarRow(
                envVar: envVar,
                onCopy: () => unawaited(_copyVarName(context, envVar.name)),
              ),
            ],
            if (validatedLink != null) ...[
              const SizedBox(height: FluttyTheme.spacingSm),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: () => unawaited(onOpenLink(validatedLink)),
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: Text('Open docs (${validatedLink.host})'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EnvVarRow extends StatelessWidget {
  const _EnvVarRow({required this.envVar, required this.onCopy});

  final AcpAuthEnvVar envVar;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = envVar.label?.trim();
    final showLabel = label != null && label.isNotEmpty && label != envVar.name;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: FluttyTheme.spacingXs,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        envVar.name,
                        style: FluttyTheme.monoStyle.copyWith(
                          color: scheme.onSurface,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (envVar.optional)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: scheme.outlineVariant),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            child: Text(
                              'Optional',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (showLabel) ...[
                    const SizedBox(height: 2),
                    Text(
                      label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            IconButton(
              tooltip: 'Copy ${envVar.name}',
              onPressed: onCopy,
              icon: const Icon(Icons.copy_rounded, size: 18),
              visualDensity: VisualDensity.compact,
            ),
          ],
        ),
      ),
    );
  }
}
