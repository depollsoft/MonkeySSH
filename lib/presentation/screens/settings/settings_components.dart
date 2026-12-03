import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../widgets/system_vertical_bar.dart';

/// Top-level settings categories presented on the Settings hub and rail.
enum SettingsCategory {
  /// App color mode, terminal palettes, font family/size, and cursor style.
  appearance,

  /// Terminal session behavior, file links, clipboard, keyboard, and Android
  /// background reliability.
  terminal,

  /// Native agent window mode, update indicators, handoff, custom agents, and
  /// MCP servers.
  agents,

  /// In-session bell/desktop notifications and closed-app push alerts.
  notifications,

  /// App lock (PIN, biometrics, auto-lock) and privacy/telemetry preferences.
  security,

  /// Encrypted `.monkeysshx` migration export and import.
  transfer,

  /// Preview-only in-memory diagnostics log controls.
  diagnostics,

  /// Version metadata, repository link, App Review demo, and open-source
  /// licenses.
  about,
}

/// Visual metadata for a [SettingsCategory].
extension SettingsCategoryPresentation on SettingsCategory {
  /// Conventional Title Case route title for AppBars and hub rows.
  String get title => switch (this) {
    SettingsCategory.appearance => 'Appearance',
    SettingsCategory.terminal => 'Terminal & Input',
    SettingsCategory.agents => 'Agents',
    SettingsCategory.notifications => 'Notifications',
    SettingsCategory.security => 'Security & Privacy',
    SettingsCategory.transfer => 'Import & Export',
    SettingsCategory.diagnostics => 'Diagnostics',
    SettingsCategory.about => 'About',
  };

  /// Lowercase mono header for in-screen section headers and wide-pane titles.
  String get monoHeader => switch (this) {
    SettingsCategory.appearance => 'appearance',
    SettingsCategory.terminal => 'terminal & input',
    SettingsCategory.agents => 'agents',
    SettingsCategory.notifications => 'notifications',
    SettingsCategory.security => 'security & privacy',
    SettingsCategory.transfer => 'import & export',
    SettingsCategory.diagnostics => 'diagnostics',
    SettingsCategory.about => 'about',
  };

  /// Leading icon shown in hub rows and the wide-screen navigation rail.
  IconData get icon => switch (this) {
    SettingsCategory.appearance => Icons.palette_outlined,
    SettingsCategory.terminal => Icons.terminal_rounded,
    SettingsCategory.agents => Icons.memory_rounded,
    SettingsCategory.notifications => Icons.notifications_outlined,
    SettingsCategory.security => Icons.shield_outlined,
    SettingsCategory.transfer => Icons.sync_alt_rounded,
    SettingsCategory.diagnostics => Icons.bug_report_outlined,
    SettingsCategory.about => Icons.info_outline,
  };

  /// Stable [ValueKey] for tapping/selecting this category in tests.
  ValueKey<String> get hubKey => ValueKey('settings-category-$name');
}

/// Returns the theme's muted secondary ink color (Muted Steel in default dark,
/// black54 in default light, or the blended secondary tone in terminal themes).
Color settingsSecondaryColor(BuildContext context) {
  final theme = Theme.of(context);
  return theme.textTheme.bodySmall?.color ?? theme.colorScheme.onSurfaceVariant;
}

/// Lowercase display-mono section header used above grouped settings cards.
class SettingsSectionHeader extends StatelessWidget {
  /// Creates a [SettingsSectionHeader].
  const SettingsSectionHeader({
    required this.title,
    this.topPadding = 20,
    super.key,
  });

  /// Lowercase mono section title (e.g. `workspace`, `app lock`).
  final String title;

  /// Top spacing before the header (more space above than below).
  final double topPadding;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(4, topPadding, 4, 8),
    child: Semantics(
      header: true,
      child: Text(
        title,
        style: FluttyTheme.displayMono(
          fontSize: 12,
          color: settingsSecondaryColor(context),
          letterSpacing: 0.2,
        ),
      ),
    ),
  );
}

/// Raised Slate hairline-bordered container grouping related settings rows
/// with automatic inset hairline dividers between visible children.
class SettingsGroupCard extends StatelessWidget {
  /// Creates a [SettingsGroupCard].
  const SettingsGroupCard({
    required this.children,
    this.dividerIndent = 16,
    super.key,
  });

  /// Rows to render inside the card. Null entries are omitted.
  final List<Widget?> children;

  /// Leading inset for dividers between rows.
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final visible = children.whereType<Widget>().toList(growable: false);
    if (visible.isEmpty) {
      return const SizedBox.shrink();
    }

    final colorScheme = Theme.of(context).colorScheme;
    final dividerColor = colorScheme.outlineVariant;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outline),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(13),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < visible.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: dividerIndent,
                    color: dividerColor,
                  ),
                visible[i],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Quiet 36x36 recessed icon container used in hub and category rows.
class SettingsIconBadge extends StatelessWidget {
  /// Creates a [SettingsIconBadge].
  const SettingsIconBadge({
    required this.icon,
    this.accent = false,
    this.warning = false,
    super.key,
  });

  /// Icon glyph to display.
  final IconData icon;

  /// Highlights the icon container subtly with the primary accent (reserved for
  /// active selection or Pro status).
  final bool accent;

  /// Highlights the icon container with caution amber when attention is needed.
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final secondary = settingsSecondaryColor(context);
    final backgroundColor = warning
        ? colorScheme.tertiary.withAlpha(28)
        : accent
        ? colorScheme.primary.withAlpha(28)
        : colorScheme.surfaceContainerLow;
    final foregroundColor = warning
        ? colorScheme.tertiary
        : accent
        ? colorScheme.primary
        : secondary;

    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(10),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 20, color: foregroundColor),
    );
  }
}

/// Compact pill for mono values and status indicators (always paired with text
/// or an icon per the Status-Plus-Shape rule).
class SettingsValuePill extends StatelessWidget {
  /// Creates a [SettingsValuePill].
  const SettingsValuePill({
    required this.label,
    this.icon,
    this.tone = SettingsPillTone.neutral,
    super.key,
  });

  /// Short label text.
  final String label;

  /// Optional leading icon for status pills.
  final IconData? icon;

  /// Visual tone for the pill.
  final SettingsPillTone tone;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final secondary = settingsSecondaryColor(context);
    final (bg, fg, border) = switch (tone) {
      SettingsPillTone.neutral => (
        colorScheme.surfaceContainerLow,
        secondary,
        colorScheme.outlineVariant,
      ),
      SettingsPillTone.accent => (
        colorScheme.primary.withAlpha(26),
        colorScheme.primary,
        colorScheme.primary.withAlpha(70),
      ),
      SettingsPillTone.warning => (
        colorScheme.tertiary.withAlpha(26),
        colorScheme.tertiary,
        colorScheme.tertiary.withAlpha(80),
      ),
      SettingsPillTone.error => (
        colorScheme.error.withAlpha(26),
        colorScheme.error,
        colorScheme.error.withAlpha(80),
      ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: FluttyTheme.monoStyle.copyWith(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: fg,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// Tone options for [SettingsValuePill].
enum SettingsPillTone {
  /// Neutral recessed badge.
  neutral,

  /// Primary accent highlight.
  accent,

  /// Caution amber status.
  warning,

  /// Error red status.
  error,
}

/// Interactive category row on the Settings hub.
class SettingsHubTile extends StatelessWidget {
  /// Creates a [SettingsHubTile].
  const SettingsHubTile({
    required this.icon,
    required this.title,
    required this.summary,
    required this.onTap,
    this.summaryMono = false,
    this.summaryMaxLines = 1,
    this.trailing,
    this.showChevron = true,
    this.selected = false,
    this.accentIcon = false,
    this.warningIcon = false,
    super.key,
  });

  /// Leading icon.
  final IconData icon;

  /// Category title.
  final String title;

  /// Concise live configuration summary.
  final String summary;

  /// Whether [summary] should render in JetBrains Mono (e.g. version strings).
  final bool summaryMono;

  /// Maximum lines for [summary].
  final int summaryMaxLines;

  /// Optional widget rendered just before the chevron.
  final Widget? trailing;

  /// Whether to show a right chevron (hidden on wide-screen rail).
  final bool showChevron;

  /// Whether this category is currently active in a master-detail rail.
  final bool selected;

  /// Uses accent styling for the leading icon badge.
  final bool accentIcon;

  /// Uses caution amber styling for the leading icon badge.
  final bool warningIcon;

  /// Tap callback.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final secondary = settingsSecondaryColor(context);

    return InkWell(
      onTap: onTap,
      child: Container(
        color: selected ? colorScheme.primary.withAlpha(22) : null,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        constraints: const BoxConstraints(minHeight: 60),
        child: Row(
          children: [
            SettingsIconBadge(
              icon: icon,
              accent: accentIcon || selected,
              warning: warningIcon,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontSize: 15,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    summary,
                    maxLines: summaryMaxLines,
                    overflow: TextOverflow.ellipsis,
                    style: summaryMono
                        ? FluttyTheme.monoStyle.copyWith(
                            fontSize: 12,
                            color: secondary,
                          )
                        : theme.textTheme.bodySmall?.copyWith(
                            fontSize: 13,
                            color: secondary,
                          ),
                  ),
                ],
              ),
            ),
            if (trailing case final trailing?) ...[
              const SizedBox(width: 8),
              trailing,
            ],
            if (showChevron) ...[
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: secondary.withAlpha(180),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Reusable switch row wired to a boolean Riverpod [NotifierProvider].
class SettingsSwitchRow<N extends Notifier<bool>> extends ConsumerWidget {
  /// Creates a [SettingsSwitchRow].
  const SettingsSwitchRow({
    required this.provider,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.setEnabled,
    this.badge,
    super.key,
  });

  /// Boolean settings provider.
  final NotifierProvider<N, bool> provider;

  /// Leading icon.
  final IconData icon;

  /// Primary label.
  final String title;

  /// Concise description.
  final String subtitle;

  /// Optional inline badge placed beside [title].
  final Widget? badge;

  /// Callback invoked when toggled.
  final Future<void> Function(N, {required bool enabled}) setEnabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final secondary = settingsSecondaryColor(context);
    return SwitchListTile(
      secondary: Icon(icon, size: 22, color: secondary),
      title: badge == null
          ? Text(title)
          : Row(
              children: [
                Flexible(child: Text(title)),
                const SizedBox(width: 8),
                badge!,
              ],
            ),
      subtitle: Text(
        subtitle,
        style: theme.textTheme.bodySmall?.copyWith(
          fontSize: 13,
          color: secondary,
        ),
      ),
      value: ref.watch(provider),
      onChanged: (value) =>
          unawaited(setEnabled(ref.read(provider.notifier), enabled: value)),
    );
  }
}

/// Full-screen scaffold for a pushed [SettingsCategory] on mobile viewports.
class SettingsCategoryScaffold extends StatelessWidget {
  /// Creates a [SettingsCategoryScaffold].
  const SettingsCategoryScaffold({
    required this.category,
    required this.body,
    super.key,
  });

  /// Category shown in the AppBar.
  final SettingsCategory category;

  /// Scrollable category content.
  final Widget body;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: VerticalBarAppBar(AppBar(title: Text(category.title))),
    body: SafeArea(
      top: false,
      bottom: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: body,
        ),
      ),
    ),
  );
}

/// Shows a single-choice radio dialog for a setting.
void showSettingsChoiceDialog<T>({
  required BuildContext context,
  required String title,
  required T current,
  required List<T> options,
  required String Function(T) label,
  required ValueChanged<T> onSelected,
  String Function(T)? subtitle,
  Widget? explanation,
}) {
  unawaited(
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: RadioGroup<T>(
            groupValue: current,
            onChanged: (value) {
              if (value == null) return;
              onSelected(value);
              Navigator.pop(context);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (explanation != null) ...[
                  explanation,
                  const SizedBox(height: FluttyTheme.spacingMd),
                ],
                for (final option in options)
                  RadioListTile<T>(
                    value: option,
                    title: Text(label(option)),
                    subtitle: subtitle == null ? null : Text(subtitle(option)),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
