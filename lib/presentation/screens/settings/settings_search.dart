import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/app_metadata.dart';
import '../../../app/theme.dart';
import '../../../domain/models/agent_catalog.dart';
import '../../../domain/services/app_privacy_cover_service.dart';
import '../../../domain/services/background_ssh_service.dart';
import '../../../domain/services/desktop_update_service.dart';
import '../../../domain/services/nearby_sync_controller.dart';
import '../../../domain/services/port_forward_browser_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../shortcuts/app_shortcuts.dart';
import '../../widgets/cursor_block.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// A searchable setting entry pointing to its parent [SettingsCategory].
@immutable
class SettingsSearchEntry {
  /// Creates a [SettingsSearchEntry].
  const SettingsSearchEntry({
    required this.title,
    required this.target,
    required this.subtitle,
    required this.category,
    required this.icon,
    this.keywords = const [],
  });

  /// The control to reveal when this result opens.
  final SettingsControl target;

  /// Setting title shown in search results.
  final String title;

  /// Short description shown beneath [title].
  final String subtitle;

  /// Category that owns this setting.
  final SettingsCategory category;

  /// Leading icon for the search result.
  final IconData icon;

  /// Extra search terms (abbreviations, protocol names, synonyms).
  final List<String> keywords;

  /// Returns whether this entry matches all whitespace-separated tokens in
  /// [query].
  bool matches(String query) {
    final tokens = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty);
    if (tokens.isEmpty) {
      return true;
    }
    final haystack = [
      title,
      subtitle,
      category.title,
      ...keywords,
    ].join(' ').toLowerCase();
    return tokens.every(haystack.contains);
  }
}

final List<String> _agentWindowModeKeywords = List<String>.unmodifiable({
  'native',
  'chat',
  for (final descriptor in agentCatalog) ...[
    descriptor.identity.label.toLowerCase(),
    for (final legacyLabel in descriptor.identity.legacyLabels)
      legacyLabel.toLowerCase(),
    descriptor.identity.commandName.toLowerCase(),
    for (final candidate in descriptor.identity.candidateCommandNames)
      candidate.toLowerCase(),
  ],
});

/// Returns all settings entries visible on the current platform/build.
List<SettingsSearchEntry> buildSettingsSearchIndex({
  required bool pushAvailable,
}) {
  final hasShortcuts = appShortcutSchemeFor(defaultTargetPlatform) != null;
  return [
    // Appearance
    const SettingsSearchEntry(
      target: SettingsControl.theme,
      title: 'Theme',
      subtitle: 'System default, Light, or Dark color mode',
      category: SettingsCategory.appearance,
      icon: Icons.brightness_6_outlined,
      keywords: ['color', 'mode', 'dark', 'light', 'system', 'appearance'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.terminalPalette,
      title: 'Use terminal themes for app',
      subtitle: 'Apply your terminal palettes to app chrome',
      category: SettingsCategory.appearance,
      icon: Icons.color_lens_outlined,
      keywords: ['palette', 'chrome', 'color', 'theme'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.lightTheme,
      title: 'Light mode theme',
      subtitle: 'Choose terminal colors for light mode',
      category: SettingsCategory.appearance,
      icon: Icons.light_mode_outlined,
      keywords: ['palette', 'solarized', 'terminal', 'theme'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.darkTheme,
      title: 'Dark mode theme',
      subtitle: 'Choose terminal colors for dark mode',
      category: SettingsCategory.appearance,
      icon: Icons.dark_mode_outlined,
      keywords: ['palette', 'dracula', 'monokai', 'terminal', 'theme'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.fontFamily,
      title: 'Font family',
      subtitle: 'Monospace typeface for terminal and chat',
      category: SettingsCategory.appearance,
      icon: Icons.font_download_outlined,
      keywords: ['typeface', 'jetbrains', 'mono', 'typography'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.fontSize,
      title: 'Font size',
      subtitle: 'Text size in points for terminals and chat',
      category: SettingsCategory.appearance,
      icon: Icons.format_size,
      keywords: ['pt', 'zoom', 'scale', 'text', 'typography'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.cursor,
      title: 'Cursor style',
      subtitle: 'Block, underline, or bar terminal cursor',
      category: SettingsCategory.appearance,
      icon: Icons.text_fields,
      keywords: ['block', 'underline', 'bar', 'caret'],
    ),

    // Terminal & Input
    const SettingsSearchEntry(
      target: SettingsControl.keepAwake,
      title: 'Keep screen awake',
      subtitle: 'Hold a wake lock while a terminal is active',
      category: SettingsCategory.terminal,
      icon: Icons.screen_lock_portrait_outlined,
      keywords: ['wakelock', 'sleep', 'dim', 'display'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.autoReconnectOpenHosts,
      title: 'Reconnect open hosts',
      subtitle:
          'When the app comes back, reconnect the hosts that were still open',
      category: SettingsCategory.terminal,
      icon: Icons.sync_rounded,
      keywords: [
        'reconnect',
        'restore',
        'resume',
        'launch',
        'startup',
        'crash',
        'background',
        'sessions',
        'hosts',
      ],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.confirmClose,
      title: 'Confirm before closing mux windows',
      subtitle: 'Ask before closing tmux or MonkeyMux windows',
      category: SettingsCategory.terminal,
      icon: Icons.warning_amber_rounded,
      keywords: ['tmux', 'monkeymux', 'close', 'prompt'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.shellCompletions,
      title: 'Shell completion popups',
      subtitle: 'Suggest commands and paths at a shell prompt',
      category: SettingsCategory.terminal,
      icon: Icons.auto_awesome_motion_outlined,
      keywords: ['autocomplete', 'suggestions', 'tab', 'prompt'],
    ),
    if (BackgroundSshService.supportsBatteryOptimizationControls)
      const SettingsSearchEntry(
        target: SettingsControl.battery,
        title: 'Battery optimization',
        subtitle: 'Keep background SSH sessions alive on Android',
        category: SettingsCategory.terminal,
        icon: Icons.battery_saver_outlined,
        keywords: ['background', 'ssh', 'android', 'doze', 'keepalive'],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.paths,
      title: 'Clickable file paths',
      subtitle: 'Tap terminal file paths to open in SFTP',
      category: SettingsCategory.terminal,
      icon: Icons.folder_open_outlined,
      keywords: ['sftp', 'links', 'files', 'tap'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.underlinePaths,
      title: 'Path link underlines',
      subtitle: 'Underline clickable terminal file paths',
      category: SettingsCategory.terminal,
      icon: Icons.format_underline,
      keywords: ['links', 'files', 'sftp'],
    ),
    if (isPortForwardBrowserSupported())
      const SettingsSearchEntry(
        target: SettingsControl.htmlPreview,
        title: 'Preview HTML by default',
        subtitle: 'Open HTML files in the SFTP browser preview',
        category: SettingsCategory.terminal,
        icon: Icons.language,
        keywords: ['htm', 'javascript', 'source', 'editor'],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.openLinks,
      title: 'Open forwarded links in app',
      subtitle: 'Browse port-forwarded URLs without leaving SSH',
      category: SettingsCategory.terminal,
      icon: Icons.open_in_browser_outlined,
      keywords: ['port', 'forward', 'browser', 'url', 'localhost'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.copyClipboard,
      title: 'Remote can update clipboard',
      subtitle: 'Allow OSC 52 copy into the local clipboard',
      category: SettingsCategory.terminal,
      icon: Icons.content_paste_go_outlined,
      keywords: ['osc', '52', 'osc52', 'copy', 'paste', 'sync'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.readClipboard,
      title: 'Remote can read clipboard',
      subtitle: 'Allow OSC 52 queries to read local clipboard text',
      category: SettingsCategory.terminal,
      icon: Icons.content_paste_search_outlined,
      keywords: ['osc', '52', 'osc52', 'copy', 'paste', 'sync'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.tapKeyboard,
      title: 'Tap to show keyboard',
      subtitle: 'Show keyboard when tapping the terminal',
      category: SettingsCategory.terminal,
      icon: Icons.keyboard_outlined,
      keywords: ['ime', 'input', 'toolbar', 'soft'],
    ),
    if (hasShortcuts)
      const SettingsSearchEntry(
        target: SettingsControl.shortcuts,
        title: 'Keyboard shortcuts',
        subtitle: 'Hardware keyboard navigation chords',
        category: SettingsCategory.terminal,
        icon: Icons.keyboard_command_key,
        keywords: ['hotkeys', 'cmd', 'ctrl', 'hardware'],
      ),

    // Agents
    SettingsSearchEntry(
      target: SettingsControl.agentMode,
      title: 'Agent window mode',
      subtitle: 'Default to native chat, terminal CLI, or ask every time',
      category: SettingsCategory.agents,
      icon: Icons.view_agenda_outlined,
      keywords: _agentWindowModeKeywords,
    ),
    const SettingsSearchEntry(
      target: SettingsControl.agentUpdates,
      title: 'Agent update indicators',
      subtitle: 'Show a dot when agent CLI updates are available',
      category: SettingsCategory.agents,
      icon: Icons.system_update_alt_rounded,
      keywords: ['pro', 'updates', 'cli', 'version'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.linkedArtifactPills,
      title: 'Linked artifact pills',
      subtitle:
          'Float PR, issue, and file pills at the top of chats and terminals',
      category: SettingsCategory.agents,
      icon: Icons.link_rounded,
      keywords: [
        'pr',
        'pull request',
        'issue',
        'file',
        'sftp',
        'pills',
        'floating',
        'display',
        'monkeymux',
      ],
    ),
    if (supportsChatEnterSends(defaultTargetPlatform))
      const SettingsSearchEntry(
        target: SettingsControl.chatEnterSends,
        title: 'Enter sends message',
        subtitle: 'Shift or Alt + Enter adds a line in native chats',
        category: SettingsCategory.agents,
        icon: Icons.keyboard_return_rounded,
        keywords: ['return', 'submit', 'newline', 'composer', 'chat', 'shift'],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.customAgents,
      title: 'Custom agents',
      subtitle: 'Add ACP agents launched by an approved command',
      category: SettingsCategory.agents,
      icon: Icons.terminal,
      keywords: ['acp', 'providers', 'custom', 'command'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.mcpServers,
      title: 'MCP servers',
      subtitle: 'Tools native agent sessions can attach to',
      category: SettingsCategory.agents,
      icon: Icons.extension_outlined,
      keywords: ['acp', 'tools', 'stdio', 'model context protocol'],
    ),

    // Notifications
    const SettingsSearchEntry(
      target: SettingsControl.hostAlerts,
      title: 'Notification presets and temporary mute',
      subtitle: 'Choose agent, window and shell alerts for each host',
      category: SettingsCategory.notifications,
      icon: Icons.notifications_paused_outlined,
      keywords: [
        'approvals',
        'questions',
        'finished',
        'completions',
        'unmute',
        'snooze',
        'only when you need me',
      ],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.bell,
      title: 'Bell sound',
      subtitle: 'Play sound on terminal bell',
      category: SettingsCategory.notifications,
      icon: Icons.notifications_outlined,
      keywords: ['audio', 'beep', 'alert', 'terminal'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.desktopNotifications,
      title: 'Desktop notifications',
      subtitle: 'Allow remote shell notifications (OSC 9/777/99)',
      category: SettingsCategory.notifications,
      icon: Icons.notifications_active_outlined,
      keywords: ['osc', '9', '777', '99', 'alert', 'shell'],
    ),
    if (pushAvailable) ...[
      const SettingsSearchEntry(
        target: SettingsControl.push,
        title: 'Notify me when the app is closed',
        subtitle: 'Encrypted push alerts from MonkeyMux hosts',
        category: SettingsCategory.notifications,
        icon: Icons.notifications_active_outlined,
        keywords: ['push', 'background', 'firebase', 'agent', 'alert'],
      ),
      const SettingsSearchEntry(
        target: SettingsControl.sendTest,
        title: 'Send test notification',
        subtitle: 'Verify closed-app push delivery through a host',
        category: SettingsCategory.notifications,
        icon: Icons.send_outlined,
        keywords: ['push', 'test', 'alert'],
      ),
    ],

    // Security & Privacy
    const SettingsSearchEntry(
      target: SettingsControl.appLock,
      title: 'App lock & PIN',
      subtitle: 'Set up app lock or change your PIN code',
      category: SettingsCategory.security,
      icon: Icons.pin_outlined,
      keywords: ['pin', 'passcode', 'lock', 'security', 'auth'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.biometric,
      title: 'Biometric authentication',
      subtitle: 'Unlock with Face ID, Touch ID, or fingerprint',
      category: SettingsCategory.security,
      icon: Icons.fingerprint,
      keywords: ['face', 'touch', 'fingerprint', 'biometrics', 'unlock'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.autoLock,
      title: 'Auto-lock timeout',
      subtitle: 'Lock MonkeySSH after a period of inactivity',
      category: SettingsCategory.security,
      icon: Icons.timer_outlined,
      keywords: ['timeout', 'idle', 'lock', 'minutes'],
    ),
    if (supportsAppSwitcherPrivacyCover(defaultTargetPlatform))
      const SettingsSearchEntry(
        target: SettingsControl.privacyCover,
        title: 'Hide screen in app switcher',
        subtitle: 'Cover MonkeySSH in the app switcher',
        category: SettingsCategory.security,
        icon: Icons.visibility_off_outlined,
        keywords: [
          'privacy',
          'cover',
          'switcher',
          'recents',
          'snapshot',
          'blur',
          'hide',
          'screen',
          'screenshot',
        ],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.analytics,
      title: 'Share analytics and crash reports',
      subtitle: 'Opt-in anonymous telemetry and crash reporting',
      category: SettingsCategory.security,
      icon: Icons.insights_outlined,
      keywords: ['privacy', 'telemetry', 'firebase', 'crashlytics'],
    ),

    // Import & Export
    if (supportsNearbySync)
      const SettingsSearchEntry(
        target: SettingsControl.nearbySync,
        title: 'Nearby sync',
        subtitle: 'Pair devices and sync over a local network',
        category: SettingsCategory.transfer,
        icon: Icons.devices_rounded,
        keywords: [
          'sync now',
          'qr',
          'pair',
          'nearby',
          'enter code',
          'show text code',
          'scan code',
          'mac',
          'wi-fi',
          'ethernet',
          'pro',
        ],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.exportData,
      title: 'Export app data',
      subtitle: 'Create an encrypted .monkeysshx migration file',
      category: SettingsCategory.transfer,
      icon: Icons.save_alt,
      keywords: ['backup', 'migration', 'monkeysshx', 'transfer', 'pro'],
    ),
    const SettingsSearchEntry(
      target: SettingsControl.importData,
      title: 'Import app data',
      subtitle: 'Restore hosts, keys, snippets, and settings',
      category: SettingsCategory.transfer,
      icon: Icons.download_for_offline_outlined,
      keywords: ['restore', 'migration', 'monkeysshx', 'transfer', 'pro'],
    ),

    // Diagnostics
    if (isDiagnosticsLoggingEnabled)
      const SettingsSearchEntry(
        target: SettingsControl.diagnostics,
        title: 'Diagnostics log',
        subtitle: 'Copy or clear sanitized troubleshooting events',
        category: SettingsCategory.diagnostics,
        icon: Icons.bug_report_outlined,
        keywords: ['logs', 'debug', 'troubleshoot', 'copy', 'clear'],
      ),

    // About
    if (supportsDesktopUpdates)
      const SettingsSearchEntry(
        target: SettingsControl.desktopUpdates,
        title: 'Automatic updates',
        subtitle: 'Check for desktop updates from GitHub Releases',
        category: SettingsCategory.about,
        icon: Icons.system_update_alt_rounded,
        keywords: ['install', 'download', 'update'],
      ),
    const SettingsSearchEntry(
      target: SettingsControl.about,
      title: 'App version & licenses',
      subtitle: 'Build number, GitHub repository, demo, and licenses',
      category: SettingsCategory.about,
      icon: Icons.info_outline,
      keywords: ['version', 'github', 'source', 'demo', 'review', 'about'],
    ),
  ];
}

/// Renders filtered settings search results or a quiet mono empty state.
class SettingsSearchResultsView extends StatelessWidget {
  /// Creates a [SettingsSearchResultsView].
  const SettingsSearchResultsView({
    required this.query,
    required this.entries,
    required this.onSelect,
    super.key,
  });

  /// Active search text.
  final String query;

  /// All searchable entries.
  final List<SettingsSearchEntry> entries;

  /// Called when the user selects a search match to open its category.
  final ValueChanged<SettingsSearchEntry> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final secondary = settingsSecondaryColor(context);
    final matches = entries
        .where((entry) => entry.matches(query))
        .toList(growable: false);

    if (matches.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: 'no matching settings',
                    style: FluttyTheme.displayMono(
                      fontSize: 15,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: CursorBlock(
                        size: 14,
                        color: secondary,
                        blink: false,
                      ),
                    ),
                  ),
                ],
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Try "theme", "clipboard", "PIN", "agent", or "push".',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(color: secondary),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSectionHeader(
          title:
              '${matches.length} ${matches.length == 1 ? 'result' : 'results'}',
          topPadding: 14,
        ),
        SettingsGroupCard(
          dividerIndent: 56,
          children: [
            for (final entry in matches)
              ListTile(
                key: ValueKey(
                  'settings-search-${entry.category.name}-${entry.title}',
                ),
                leading: Icon(entry.icon, size: 20, color: secondary),
                title: Text(entry.title),
                subtitle: Text(
                  '${entry.category.title} · ${entry.subtitle}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 12.5,
                    color: secondary,
                  ),
                ),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: secondary.withAlpha(180),
                ),
                onTap: () => onSelect(entry),
              ),
          ],
        ),
      ],
    );
  }
}
