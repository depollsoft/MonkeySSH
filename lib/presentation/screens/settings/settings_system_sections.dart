import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/app_metadata.dart';
import '../../../app/routes.dart';
import '../../../app/theme.dart';
import '../../../domain/models/monetization.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/desktop_update_service.dart';
import '../../../domain/services/diagnostics_log_service.dart';
import '../../../domain/services/monetization_service.dart';
import '../../../domain/services/nearby_sync_controller.dart';
import '../../../domain/services/secure_transfer_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../../domain/services/ssh_service.dart';
import '../../providers/entity_list_providers.dart';
import '../../widgets/cursor_block.dart';
import '../../widgets/message_of_the_day.dart';
import '../../widgets/premium_access.dart';
import '../../widgets/premium_badge.dart';
import '../settings_labels.dart';
import '../transfer_screen.dart';
import 'nearby_sync_settings.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

const _githubUrl = 'https://github.com/depollsoft/MonkeySSH';

/// Import & Export category body: encrypted `.monkeysshx` device migration.
class TransferSettingsBody extends ConsumerWidget {
  /// Creates a [TransferSettingsBody].
  const TransferSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final secondary = settingsSecondaryColor(context);
    final monetizationState =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final hasTransferAccess = monetizationState.allowsFeature(
      MonetizationFeature.migrationImportExport,
    );

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        if (supportsNearbySync) ...[
          const SettingsSectionHeader(title: 'paired devices', topPadding: 0),
          NearbySyncSettings(hasAccess: hasTransferAccess),
        ],
        const SettingsSectionHeader(title: 'backup & restore'),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
          child: Text(
            'Save a passphrase-encrypted .monkeysshx backup in Files or '
            'another location. Restoring a backup doesn’t pair devices.',
            style: theme.textTheme.bodyMedium?.copyWith(color: secondary),
          ),
        ),
        SettingsGroupCard(
          children: [
            ListTile(
              leading: Icon(
                useShareSheet ? Icons.share : Icons.save_alt,
                size: 22,
                color: secondary,
              ),
              title: const Text('Export app data'),
              subtitle: Text(
                hasTransferAccess ? 'Create encrypted .monkeysshx archive' : 'Create encrypted .monkeysshx export file (MonkeySSH Pro)',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: hasTransferAccess
                  ? Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: secondary.withAlpha(180),
                    )
                  : const PremiumBadge(),
              onTap: () => unawaited(_exportMigration(context, ref)),
            ).forSetting(SettingsControl.exportData),
            ListTile(
              leading: Icon(
                Icons.download_for_offline_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Import app data'),
              subtitle: Text(
                hasTransferAccess
                    ? 'Restore from an encrypted .monkeysshx archive'
                    : 'Open encrypted .monkeysshx export file (MonkeySSH Pro)',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: hasTransferAccess
                  ? Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: secondary.withAlpha(180),
                    )
                  : const PremiumBadge(),
              onTap: () => unawaited(_importMigration(context, ref)),
            ).forSetting(SettingsControl.importData),
          ],
        ),
      ],
    );
  }

  Future<void> _exportMigration(BuildContext context, WidgetRef ref) async {
    final hasAccess = await requireMonetizationFeatureAccess(
      context: context,
      ref: ref,
      feature: MonetizationFeature.migrationImportExport,
      blockedAction: 'Export encrypted app data',
      blockedOutcome:
          'Unlock Pro to package hosts, keys, snippets, and settings for '
          'another device.',
    );
    if (!hasAccess || !context.mounted) {
      return;
    }
    final container = ProviderScope.containerOf(context, listen: false);
    final isAuthorized = await authorizeSensitiveTransferExport(
      context: context,
      authService: ref.read(authServiceProvider),
      readAuthState: () => context.mounted
          ? container.read(authStateProvider)
          : AuthState.locked,
      reason: 'Authenticate to export app data',
    );
    if (!context.mounted) {
      return;
    }
    if (!isAuthorized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Authentication required for export')),
      );
      return;
    }

    final transferPassphrase = await showTransferPassphraseDialog(
      context: context,
      title: 'Export passphrase',
    );
    if (!context.mounted || transferPassphrase == null) {
      return;
    }

    try {
      final payload = await ref
          .read(secureTransferServiceProvider)
          .createFullMigrationPayload(transferPassphrase: transferPassphrase);
      if (!context.mounted) {
        return;
      }
      await saveTransferPayloadToFile(
        context: context,
        payload: payload,
        defaultFileName: 'monkeyssh-migration',
        sharePositionOrigin: shareOriginFromContext(context),
      );
    } on FormatException catch (error) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
    } on Exception catch (error) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          library: 'settings',
          context: ErrorDescription('while exporting app data'),
        ),
      );
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Export failed. Try again.')),
      );
    }
  }

  Future<void> _importMigration(BuildContext context, WidgetRef ref) async {
    final hasAccess = await requireMonetizationFeatureAccess(
      context: context,
      ref: ref,
      feature: MonetizationFeature.migrationImportExport,
      blockedAction: 'Import encrypted app data',
      blockedOutcome:
          'Unlock Pro to restore a MonkeySSH migration package on this device.',
    );
    if (!hasAccess || !context.mounted) {
      return;
    }
    final container = ProviderScope.containerOf(context, listen: false);
    final isAuthorized = await authorizeSensitiveTransferExport(
      context: context,
      authService: ref.read(authServiceProvider),
      readAuthState: () => context.mounted
          ? container.read(authStateProvider)
          : AuthState.locked,
      reason: 'Authenticate to import app data',
    );
    if (!context.mounted) {
      return;
    }
    if (!isAuthorized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Authentication required for import')),
      );
      return;
    }

    final encodedPayload = await pickTransferPayloadFromFile(context);
    if (!context.mounted || encodedPayload == null) {
      return;
    }

    final transferPassphrase = await showTransferPassphraseDialog(
      context: context,
      title: 'Import passphrase',
    );
    if (!context.mounted || transferPassphrase == null) {
      return;
    }

    try {
      final transferService = ref.read(secureTransferServiceProvider);
      final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
      final payload = await transferService.decryptPayload(
        encodedPayload: encodedPayload,
        transferPassphrase: transferPassphrase,
      );
      if (payload.type != TransferPayloadType.fullMigration) {
        throw const FormatException(
          'This transfer payload does not contain app data',
        );
      }

      final preview = transferService.previewMigrationPayload(payload);
      if (!context.mounted) {
        return;
      }
      final mode = await showMigrationImportModeDialog(
        context: context,
        preview: preview,
        title: 'Import app data',
      );
      if (mode == null || !context.mounted) {
        return;
      }

      await transferService.importFullMigrationPayload(
        payload: payload,
        mode: mode,
      );
      if (mode == MigrationImportMode.replace) {
        await sessionsNotifier.disconnectAll();
      }
      invalidateSyncedDataProviders(container.invalidate);

      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Import completed')));
    } on FormatException catch (error) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import failed: ${error.message}')),
      );
    } on Exception catch (error) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          library: 'settings',
          context: ErrorDescription('while importing app data'),
        ),
      );
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Import failed. Check the file and try again.'),
        ),
      );
    }
  }
}

/// Preview-only Diagnostics category body.
class DiagnosticsSettingsBody extends ConsumerStatefulWidget {
  /// Creates a [DiagnosticsSettingsBody].
  const DiagnosticsSettingsBody({super.key});

  @override
  ConsumerState<DiagnosticsSettingsBody> createState() =>
      _DiagnosticsSettingsBodyState();
}

class _DiagnosticsSettingsBodyState
    extends ConsumerState<DiagnosticsSettingsBody> {
  late final DiagnosticsLogService _diagnosticsLog;

  @override
  void initState() {
    super.initState();
    _diagnosticsLog = ref.read(diagnosticsLogServiceProvider)
      ..addListener(_handleDiagnosticsChanged);
  }

  @override
  void dispose() {
    _diagnosticsLog.removeListener(_handleDiagnosticsChanged);
    super.dispose();
  }

  void _handleDiagnosticsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = settingsSecondaryColor(context);
    final appMetadata = ref.watch(appMetadataProvider).asData?.value;
    final entryCount = _diagnosticsLog.entryCount;

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const SettingsSectionHeader(title: 'troubleshooting', topPadding: 12),
        SettingsGroupCard(
          children: [
            ListTile(
              leading: Icon(
                Icons.bug_report_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Copy diagnostics log'),
              subtitle: Text(
                entryCount == 0
                    ? 'No diagnostic events recorded yet'
                    : '$entryCount sanitized event${entryCount == 1 ? '' : 's'} ready to copy',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              enabled: entryCount > 0,
              onTap: entryCount == 0
                  ? null
                  : () => unawaited(_copyDiagnostics(context, appMetadata)),
            ).forSetting(SettingsControl.diagnostics),
            ListTile(
              leading: Icon(Icons.delete_outline, size: 22, color: secondary),
              title: const Text('Clear diagnostics log'),
              subtitle: Text(
                'Remove the in-memory troubleshooting log',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              enabled: entryCount > 0,
              onTap: entryCount == 0 ? null : () => _clearDiagnostics(context),
            ),
          ],
        ),
        if (ref.watch(terminalGlyphTextureSupportedProvider)) ...[
          const SettingsSectionHeader(title: 'experiments'),
          SettingsGroupCard(
            children: [
              SettingsSwitchRow(
                key: const ValueKey('settings-terminal-glyph-texture'),
                provider: terminalGlyphTextureNotifierProvider,
                icon: Icons.speed_outlined,
                title: 'Faster terminal drawing',
                subtitle:
                    'Copies characters from one image instead of drawing each '
                    'line. The log above records frame times for both',
                setEnabled: (notifier, {required enabled}) =>
                    notifier.setEnabled(enabled: enabled),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Future<void> _copyDiagnostics(
    BuildContext context,
    AppMetadata? appMetadata,
  ) async {
    final text = _diagnosticsLog.exportText(appMetadata: appMetadata);
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Diagnostics log copied')));
  }

  void _clearDiagnostics(BuildContext context) {
    _diagnosticsLog.clear();
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Diagnostics log cleared')));
  }
}

/// About category body: brand wordmark, version metadata, GitHub link, App
/// Review demo, licenses, and message of the day.
class AboutSettingsBody extends ConsumerWidget {
  /// Creates an [AboutSettingsBody].
  const AboutSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final secondary = settingsSecondaryColor(context);
    final appMetadata = ref.watch(appMetadataProvider);
    final appName = ref.watch(appDisplayNameProvider);
    final previewBuildLabel = appMetadata.asData?.value.pullRequestLabel;

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: colorScheme.outline),
          ),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: appName.toLowerCase(),
                        style: FluttyTheme.displayMono(
                          fontSize: 20,
                          color: colorScheme.onSurface,
                        ),
                      ),
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: CursorBlock(
                            size: 18,
                            color: colorScheme.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  settingsVersionLabel(appMetadata),
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12.5,
                    color: secondary,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (supportsDesktopUpdates)
          DesktopUpdateSettings(
            service: ref.watch(desktopUpdateServiceProvider),
          ).forSetting(SettingsControl.desktopUpdates),
        const SettingsSectionHeader(title: 'build & links'),
        SettingsGroupCard(
          children: [
            ListTile(
              leading: Icon(Icons.info_outline, size: 22, color: secondary),
              title: const Text('App version'),
              subtitle: Text(
                settingsVersionLabel(appMetadata),
                style: FluttyTheme.monoStyle.copyWith(color: secondary),
              ),
            ).forSetting(SettingsControl.about),
            if (previewBuildLabel != null)
              ListTile(
                leading: Icon(
                  Icons.merge_type_outlined,
                  size: 22,
                  color: secondary,
                ),
                title: const Text('Preview build'),
                subtitle: Text(
                  previewBuildLabel,
                  style: FluttyTheme.monoStyle.copyWith(color: secondary),
                ),
              ),
            ListTile(
              leading: Icon(Icons.code, size: 22, color: secondary),
              title: const Text('GitHub'),
              subtitle: Text(
                'Copy source repository URL',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: Icon(
                Icons.copy_outlined,
                size: 18,
                color: secondary.withAlpha(180),
              ),
              onTap: () => unawaited(_copyGitHubUrl(context)),
            ),
            ListTile(
              leading: Icon(
                Icons.fact_check_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('App Review Demo'),
              subtitle: Text(
                'Load a pre-populated local workspace for review',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: secondary.withAlpha(180),
              ),
              onTap: () => context.pushNamed(Routes.appReviewDemo),
            ),
            ListTile(
              leading: Icon(
                Icons.description_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Licenses'),
              subtitle: Text(
                'Open source licenses',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: secondary.withAlpha(180),
              ),
              onTap: () => showLicensePage(
                context: context,
                applicationName: appName,
                applicationVersion: settingsVersionLabel(appMetadata),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const MessageOfTheDay(),
      ],
    );
  }

  Future<void> _copyGitHubUrl(BuildContext context) async {
    await Clipboard.setData(const ClipboardData(text: _githubUrl));
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('GitHub URL copied')));
  }
}

/// Update controls for the signed Windows and Linux distributions.
class DesktopUpdateSettings extends StatelessWidget {
  /// Uses the same check and pending download as the startup check.
  const DesktopUpdateSettings({required this.service, super.key});

  /// Per-installation update controller.
  final DesktopUpdateService service;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: service,
    builder: (context, _) {
      final status = service.status;
      final pending = status == DesktopUpdateStatus.debian;
      final actionable =
          pending ||
          status == DesktopUpdateStatus.idle ||
          status == DesktopUpdateStatus.current ||
          status == DesktopUpdateStatus.failed;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SettingsSectionHeader(title: 'updates'),
          SettingsGroupCard(
            children: [
              SwitchListTile(
                title: const Text('Automatic updates'),
                subtitle: const Text(
                  'Check GitHub daily and download verified releases. Active sessions stay open.',
                ),
                value: service.automatic ?? true,
                onChanged: service.automatic == null
                    ? null
                    : service.setAutomatic,
              ),
              ListTile(
                leading: Icon(
                  pending
                      ? Icons.install_desktop_rounded
                      : Icons.system_update_alt_rounded,
                  size: 22,
                ),
                title: Text(
                  pending
                      ? 'Install update'
                      : actionable
                      ? 'Check for updates'
                      : 'Update status',
                ),
                subtitle: Text(service.message),
                onTap: !actionable
                    ? null
                    : pending
                    ? service.installDebian
                    : () => service.check(manual: true),
              ),
            ],
          ),
        ],
      );
    },
  );
}
