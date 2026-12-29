import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../domain/services/background_ssh_service.dart';
import '../../../domain/services/port_forward_browser_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../../domain/services/ssh_service.dart';
import '../../shortcuts/app_shortcuts.dart';
import '../../widgets/keyboard_shortcuts_sheet.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// Terminal & Input category body: session behavior, links, clipboard sharing,
/// keyboard controls, and Android background reliability.
class TerminalSettingsBody extends ConsumerWidget {
  /// Creates a [TerminalSettingsBody].
  const TerminalSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final terminalPathLinks = ref.watch(terminalPathLinksNotifierProvider);
    final terminalPathLinkUnderlines = ref.watch(
      terminalPathLinkUnderlinesNotifierProvider,
    );
    final sharedClipboard = ref.watch(sharedClipboardNotifierProvider);
    final sharedClipboardLocalRead = ref.watch(
      sharedClipboardLocalReadNotifierProvider,
    );
    final hasShortcutScheme =
        appShortcutSchemeFor(defaultTargetPlatform) != null;

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const SettingsSectionHeader(title: 'session', topPadding: 12),
        SettingsGroupCard(
          children: [
            SettingsSwitchRow(
              provider: terminalWakeLockNotifierProvider,
              icon: Icons.screen_lock_portrait_outlined,
              title: 'Keep screen awake',
              subtitle: 'Hold a wake lock while a terminal is active',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.keepAwake),
            SettingsSwitchRow(
              provider: autoReconnectOpenHostsNotifierProvider,
              icon: Icons.sync_rounded,
              title: 'Reconnect open hosts',
              subtitle: 'When the app comes back, reconnect the hosts that were still open',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.autoReconnectOpenHosts),
            SettingsSwitchRow(
              provider: confirmMuxWindowCloseNotifierProvider,
              icon: Icons.warning_amber_rounded,
              title: 'Confirm before closing mux windows',
              subtitle: 'Ask before closing a tmux or MonkeyMux window',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.confirmClose),
            SettingsSwitchRow(
              provider: shellCompletionsNotifierProvider,
              icon: Icons.auto_awesome_motion_outlined,
              title: 'Shell completion popups',
              subtitle: 'Suggest commands and paths while typing at a prompt',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.shellCompletions),
            if (BackgroundSshService.supportsBatteryOptimizationControls)
              const _AndroidBatteryOptimizationTile().forSetting(
                SettingsControl.battery,
              ),
          ],
        ),
        const SettingsSectionHeader(title: 'links'),
        SettingsGroupCard(
          children: [
            SwitchListTile(
              secondary: Icon(
                Icons.folder_open_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Clickable file paths'),
              subtitle: Text(
                'Tap terminal file paths to open them in SFTP',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              value: terminalPathLinks,
              onChanged: (value) => unawaited(
                ref
                    .read(terminalPathLinksNotifierProvider.notifier)
                    .setEnabled(enabled: value),
              ),
            ).forSetting(SettingsControl.paths),
            SwitchListTile(
              secondary: Icon(
                Icons.format_underline,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Path link underlines'),
              subtitle: Text(
                'Underline clickable file paths',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              value: terminalPathLinks && terminalPathLinkUnderlines,
              onChanged: terminalPathLinks
                  ? (value) => unawaited(
                      ref
                          .read(
                            terminalPathLinkUnderlinesNotifierProvider.notifier,
                          )
                          .setEnabled(enabled: value),
                    )
                  : null,
            ).forSetting(SettingsControl.underlinePaths),
            if (isPortForwardBrowserSupported())
              SettingsSwitchRow(
                provider: sftpPreviewHtmlByDefaultNotifierProvider,
                icon: Icons.language,
                title: 'Preview HTML by default',
                subtitle: 'Open SFTP HTML files in the browser with local JavaScript enabled',
                setEnabled: (notifier, {required enabled}) =>
                    notifier.setEnabled(enabled: enabled),
              ).forSetting(SettingsControl.htmlPreview),
            SettingsSwitchRow(
              provider: portForwardBrowserLinksNotifierProvider,
              icon: Icons.open_in_browser_outlined,
              title: 'Open forwarded links in app',
              subtitle:
                  'Keep SSH alive in-app; turn off to use the system browser',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.openLinks),
          ],
        ),
        const SettingsSectionHeader(title: 'clipboard (osc 52)'),
        SettingsGroupCard(
          children: [
            SwitchListTile(
              secondary: Icon(
                Icons.content_paste_go_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Remote can update clipboard'),
              subtitle: Text(
                'Allow OSC 52 and remote tools to copy text locally',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              value: sharedClipboard,
              onChanged: (value) {
                unawaited(
                  ref
                      .read(sharedClipboardNotifierProvider.notifier)
                      .setEnabled(enabled: value),
                );
                ref
                    .read(activeSessionsProvider.notifier)
                    .updateClipboardSharing(
                      enabled: value,
                      allowLocalClipboardRead:
                          value && sharedClipboardLocalRead,
                    );
              },
            ).forSetting(SettingsControl.copyClipboard),
            SwitchListTile(
              secondary: Icon(
                Icons.content_paste_search_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Remote can read clipboard'),
              subtitle: Text(
                Theme.of(context).platform == TargetPlatform.iOS
                    ? 'Allow remote OSC 52 queries to read local clipboard text. '
                          'The clipboard is not polled automatically on iOS.'
                    : 'Allow remote OSC 52 queries and clipboard sync to send local clipboard text to the connected host',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              value: sharedClipboard && sharedClipboardLocalRead,
              onChanged: sharedClipboard
                  ? (value) {
                      unawaited(
                        ref
                            .read(
                              sharedClipboardLocalReadNotifierProvider.notifier,
                            )
                            .setEnabled(enabled: value),
                      );
                      ref
                          .read(activeSessionsProvider.notifier)
                          .updateClipboardSharing(
                            enabled: sharedClipboard,
                            allowLocalClipboardRead: value,
                          );
                    }
                  : null,
            ).forSetting(SettingsControl.readClipboard),
          ],
        ),
        const SettingsSectionHeader(title: 'keyboard'),
        SettingsGroupCard(
          children: [
            SettingsSwitchRow(
              provider: tapToShowKeyboardNotifierProvider,
              icon: Icons.keyboard_outlined,
              title: 'Tap to show keyboard',
              subtitle:
                  'Show keyboard on terminal tap; otherwise use the toolbar',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.tapKeyboard),
            if (hasShortcutScheme)
              const KeyboardShortcutsSettingsTile().forSetting(
                SettingsControl.shortcuts,
              ),
          ],
        ),
      ],
    );
  }
}

class _AndroidBatteryOptimizationTile extends ConsumerStatefulWidget {
  const _AndroidBatteryOptimizationTile();

  @override
  ConsumerState<_AndroidBatteryOptimizationTile> createState() =>
      _AndroidBatteryOptimizationTileState();
}

class _AndroidBatteryOptimizationTileState
    extends ConsumerState<_AndroidBatteryOptimizationTile>
    with WidgetsBindingObserver {
  late Future<bool?> _batteryOptimizationStatus;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _batteryOptimizationStatus =
        BackgroundSshService.isBatteryOptimizationIgnored();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) {
      return;
    }
    _refreshStatus();
  }

  void _refreshStatus() {
    setState(() {
      _batteryOptimizationStatus =
          BackgroundSshService.isBatteryOptimizationIgnored();
    });
  }

  Future<void> _requestBatteryOptimizationExemption() async {
    final openedSettings =
        await BackgroundSshService.requestDisableBatteryOptimization();
    if (!mounted) {
      return;
    }
    if (!openedSettings) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not open Android battery optimization settings'),
        ),
      );
      return;
    }
    _refreshStatus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FutureBuilder<bool?>(
      future: _batteryOptimizationStatus,
      builder: (context, snapshot) {
        final isLoading = snapshot.connectionState != ConnectionState.done;
        final isUnavailable = !isLoading && snapshot.data == null;
        final hasResolvedStatus = snapshot.data != null && !isLoading;
        final isDisabled = snapshot.data ?? false;
        final leadingIcon = isLoading
            ? Icons.hourglass_top_outlined
            : isUnavailable
            ? Icons.error_outline
            : isDisabled
            ? Icons.battery_saver_outlined
            : Icons.battery_alert_outlined;
        final subtitle = isLoading
            ? 'Checking Android battery optimization status...'
            : isUnavailable
            ? 'Could not determine battery optimization status right now.'
            : isDisabled
            ? 'Disabled for MonkeySSH. Android is less likely to pause background SSH.'
            : 'Still enabled. Foreground notifications alone are not always enough on Android. Tap to request an exemption.';
        final pill = hasResolvedStatus
            ? SettingsValuePill(
                label: isDisabled ? 'Disabled' : 'Enabled',
                icon: isDisabled
                    ? Icons.check_circle_outline
                    : Icons.warning_amber_rounded,
                tone: isDisabled
                    ? SettingsPillTone.accent
                    : SettingsPillTone.warning,
              )
            : SettingsValuePill(
                label: isUnavailable ? 'Unavailable' : 'Loading...',
              );

        return ListTile(
          leading: Icon(
            leadingIcon,
            size: 22,
            color: hasResolvedStatus && !isDisabled
                ? theme.colorScheme.tertiary
                : settingsSecondaryColor(context),
          ),
          title: const Text('Battery optimization'),
          subtitle: Text(
            subtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: 13,
              color: settingsSecondaryColor(context),
            ),
          ),
          trailing: pill,
          onTap: hasResolvedStatus
              ? _requestBatteryOptimizationExemption
              : null,
        );
      },
    );
  }
}
