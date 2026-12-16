import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../domain/models/terminal_theme.dart';
import '../../../domain/models/terminal_themes.dart';
import '../../../domain/services/settings_service.dart';
import '../../../domain/services/terminal_theme_service.dart';
import '../../widgets/font_family_picker.dart';
import '../../widgets/terminal_text_style.dart';
import '../../widgets/terminal_theme_picker.dart';
import '../../widgets/theme_preview_card.dart';
import '../settings_labels.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// Appearance category body: live terminal preview, app color mode, terminal
/// themes, typography, and cursor style.
class AppearanceSettingsBody extends ConsumerWidget {
  /// Creates an [AppearanceSettingsBody].
  const AppearanceSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeNotifierProvider);
    final fontSize = ref.watch(fontSizeNotifierProvider);
    final fontFamily = ref.watch(fontFamilyNotifierProvider);
    final cursorStyle = ref.watch(cursorStyleNotifierProvider);
    final themeSettings = ref.watch(terminalThemeSettingsProvider);
    final availableThemes =
        ref.watch(allTerminalThemesProvider).asData?.value ??
        TerminalThemes.all;

    final lightTheme = TerminalThemes.resolveById(
      brightness: Brightness.light,
      themeId: themeSettings.lightThemeId,
      additionalThemes: availableThemes,
    );
    final darkTheme = TerminalThemes.resolveById(
      brightness: Brightness.dark,
      themeId: themeSettings.darkThemeId,
      additionalThemes: availableThemes,
    );

    final effectiveBrightness = switch (themeMode) {
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
      ThemeMode.system => Theme.of(context).brightness,
    };
    final activeTerminalTheme = effectiveBrightness == Brightness.light
        ? lightTheme
        : darkTheme;

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        _LiveTerminalPreviewCard(
          terminalTheme: activeTerminalTheme,
          fontFamily: fontFamily,
          fontSize: fontSize,
          cursorStyle: cursorStyle,
        ),
        const SettingsSectionHeader(title: 'app color'),
        SettingsGroupCard(
          children: [
            _ThemeModeRow(
              themeMode: themeMode,
              onChanged: (mode) => unawaited(
                ref.read(themeModeNotifierProvider.notifier).setThemeMode(mode),
              ),
            ).forSetting(SettingsControl.theme),
            SettingsSwitchRow(
              provider: terminalThemesApplyToAppNotifierProvider,
              icon: Icons.color_lens_outlined,
              title: 'Use terminal themes for app',
              subtitle:
                  'Apply your terminal light and dark palettes to app chrome',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.terminalPalette),
            ListTile(
              leading: Icon(
                Icons.light_mode_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Light mode theme'),
              subtitle: Text(
                lightTheme.name,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _ThemeSwatchStrip(terminalTheme: lightTheme),
                  const SizedBox(width: 6),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: settingsSecondaryColor(context).withAlpha(180),
                  ),
                ],
              ),
              onTap: () => unawaited(
                showSettingsTerminalThemePicker(context, ref, isLight: true),
              ),
            ).forSetting(SettingsControl.lightTheme),
            ListTile(
              leading: Icon(
                Icons.dark_mode_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Dark mode theme'),
              subtitle: Text(
                darkTheme.name,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _ThemeSwatchStrip(terminalTheme: darkTheme),
                  const SizedBox(width: 6),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: settingsSecondaryColor(context).withAlpha(180),
                  ),
                ],
              ),
              onTap: () => unawaited(
                showSettingsTerminalThemePicker(context, ref, isLight: false),
              ),
            ).forSetting(SettingsControl.darkTheme),
          ],
        ),
        const SettingsSectionHeader(title: 'typography & cursor'),
        SettingsGroupCard(
          children: [
            ListTile(
              leading: Icon(
                Icons.font_download_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Font family'),
              subtitle: Text(
                fontFamilyLabel(fontFamily),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: settingsSecondaryColor(context).withAlpha(180),
              ),
              onTap: () => unawaited(
                showSettingsFontFamilyDialog(context, ref, fontFamily),
              ),
            ).forSetting(SettingsControl.fontFamily),
            ListTile(
              leading: Icon(
                Icons.format_size,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Font size'),
              subtitle: Text(
                'Applies to terminals and native chat',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              trailing: SettingsValuePill(label: '${fontSize.round()} pt'),
              onTap: () => showSettingsFontSizeDialog(context, ref, fontSize),
            ).forSetting(SettingsControl.fontSize),
            _CursorStyleRow(
              cursorStyle: cursorStyle,
              onChanged: (style) => unawaited(
                ref
                    .read(cursorStyleNotifierProvider.notifier)
                    .setCursorStyle(style),
              ),
            ).forSetting(SettingsControl.cursor),
          ],
        ),
      ],
    );
  }
}

/// Live terminal mockup reflecting the active terminal palette, font family,
/// font size, and cursor style as the user changes them.
class _LiveTerminalPreviewCard extends StatelessWidget {
  const _LiveTerminalPreviewCard({
    required this.terminalTheme,
    required this.fontFamily,
    required this.fontSize,
    required this.cursorStyle,
  });

  final TerminalThemeData terminalTheme;
  final String fontFamily;
  final double fontSize;
  final String cursorStyle;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final previewSize = clampFontSize(fontSize);
    final baseStyle = resolveMonospaceTextStyle(
      fontFamily,
      fontSize: previewSize,
    ).copyWith(color: terminalTheme.foreground);

    return DecoratedBox(
      key: const ValueKey('settings-appearance-preview'),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outline),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              color: terminalTheme.background,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      style: baseStyle,
                      children: [
                        TextSpan(
                          text: 'dev@prod-01',
                          style: baseStyle.copyWith(
                            color: terminalTheme.green,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const TextSpan(text: ':'),
                        TextSpan(
                          text: '~/api',
                          style: baseStyle.copyWith(color: terminalTheme.blue),
                        ),
                        const TextSpan(text: r'$ git status -sb'),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text.rich(
                    TextSpan(
                      style: baseStyle,
                      children: [
                        TextSpan(
                          text: '## ',
                          style: baseStyle.copyWith(color: terminalTheme.cyan),
                        ),
                        TextSpan(
                          text: 'main...origin/main',
                          style: baseStyle.copyWith(
                            color: terminalTheme.foreground,
                          ),
                        ),
                        TextSpan(
                          text: '  [clean]',
                          style: baseStyle.copyWith(
                            color: terminalTheme.yellow,
                          ),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text.rich(
                    TextSpan(
                      style: baseStyle,
                      children: [
                        TextSpan(
                          text: r'$ ',
                          style: baseStyle.copyWith(color: terminalTheme.green),
                        ),
                        const TextSpan(text: 'monkeymux attach '),
                        WidgetSpan(
                          alignment: PlaceholderAlignment.middle,
                          child: _PreviewCursor(
                            style: cursorStyle,
                            color: terminalTheme.cursor,
                            fontSize: previewSize,
                          ),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                border: Border(top: BorderSide(color: colorScheme.outline)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${terminalTheme.name} · ${fontFamilyLabel(fontFamily)} ${fontSize.round()} pt',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 11.5,
                        color: settingsSecondaryColor(context),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _ThemeSwatchStrip(terminalTheme: terminalTheme, count: 6),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewCursor extends StatelessWidget {
  const _PreviewCursor({
    required this.style,
    required this.color,
    required this.fontSize,
  });

  final String style;
  final Color color;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final lineHeight = fontSize * 1.25;
    final charWidth = fontSize * 0.6;
    return switch (style) {
      'underline' => SizedBox(
        width: charWidth,
        height: lineHeight,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            width: charWidth,
            height: 2.5,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ),
      ),
      'bar' => Container(
        width: 2.2,
        height: lineHeight,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(1),
        ),
      ),
      _ => Container(
        width: charWidth,
        height: lineHeight,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(1.5),
        ),
      ),
    };
  }
}

class _ThemeSwatchStrip extends StatelessWidget {
  const _ThemeSwatchStrip({required this.terminalTheme, this.count = 4});

  final TerminalThemeData terminalTheme;
  final int count;

  @override
  Widget build(BuildContext context) {
    final colors = [
      terminalTheme.background,
      terminalTheme.green,
      terminalTheme.blue,
      terminalTheme.cyan,
      terminalTheme.yellow,
      terminalTheme.magenta,
    ].take(count);
    final outline = Theme.of(context).colorScheme.outline;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final color in colors)
          Container(
            width: 10,
            height: 10,
            margin: const EdgeInsets.only(left: 3),
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(color: outline, width: 0.75),
            ),
          ),
      ],
    );
  }
}

class _ThemeModeRow extends StatelessWidget {
  const _ThemeModeRow({required this.themeMode, required this.onChanged});

  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.brightness_6_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  'Theme',
                  style: theme.textTheme.bodyLarge?.copyWith(fontSize: 16),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(
                    settingsThemeModeLabel(themeMode),
                    textAlign: TextAlign.end,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 12,
                      color: settingsSecondaryColor(context),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SegmentedButton<ThemeMode>(
            key: const ValueKey('settings-theme-mode-selector'),
            showSelectedIcon: false,
            segments: const [
              ButtonSegment<ThemeMode>(
                value: ThemeMode.system,
                label: Text('System'),
              ),
              ButtonSegment<ThemeMode>(
                value: ThemeMode.light,
                label: Text('Light'),
              ),
              ButtonSegment<ThemeMode>(
                value: ThemeMode.dark,
                label: Text('Dark'),
              ),
            ],
            selected: {themeMode},
            onSelectionChanged: (selection) => onChanged(selection.first),
          ),
        ],
      ),
    );
  }
}

class _CursorStyleRow extends StatelessWidget {
  const _CursorStyleRow({required this.cursorStyle, required this.onChanged});

  final String cursorStyle;
  final ValueChanged<String> onChanged;

  static const _styles = ['block', 'underline', 'bar'];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = _styles.contains(cursorStyle) ? cursorStyle : 'block';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.text_fields,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  'Cursor style',
                  style: theme.textTheme.bodyLarge?.copyWith(fontSize: 16),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  settingsCursorStyleLabel(cursorStyle),
                  textAlign: TextAlign.end,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    color: settingsSecondaryColor(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SegmentedButton<String>(
            key: const ValueKey('settings-cursor-style-selector'),
            showSelectedIcon: false,
            segments: [
              for (final style in _styles)
                ButtonSegment<String>(
                  value: style,
                  label: Text(settingsCursorStyleLabel(style)),
                ),
            ],
            selected: {selected},
            onSelectionChanged: (selection) => onChanged(selection.first),
          ),
        ],
      ),
    );
  }
}

/// Opens the terminal theme picker dialog for light or dark mode.
Future<void> showSettingsTerminalThemePicker(
  BuildContext context,
  WidgetRef ref, {
  required bool isLight,
}) async {
  // Capture the notifier before awaiting the dialog so layout resizes that
  // rebuild or dispose the originating body do not read a disposed WidgetRef.
  final settings = ref.read(terminalThemeSettingsProvider);
  final notifier = ref.read(terminalThemeSettingsProvider.notifier);
  final currentId = isLight ? settings.lightThemeId : settings.darkThemeId;

  final theme = await showThemePickerDialog(
    context: context,
    currentThemeId: currentId,
  );

  if (theme != null) {
    if (isLight) {
      await notifier.setLightTheme(theme.id);
    } else {
      await notifier.setDarkTheme(theme.id);
    }
  }
}

/// Opens the live font size slider dialog.
void showSettingsFontSizeDialog(
  BuildContext context,
  WidgetRef ref,
  double current,
) {
  var tempValue = clampFontSize(current);
  final currentFont = ref.read(fontFamilyNotifierProvider);
  final fontSizeNotifier = ref.read(fontSizeNotifierProvider.notifier);
  const previewText = 'AaBbCc 0123 {}[]';

  unawaited(
    showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Font size'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Column(
                  children: [
                    Text(
                      previewText,
                      style: resolveMonospaceTextStyle(
                        currentFont,
                        fontSize: tempValue,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${tempValue.round()} pt',
                      style: FluttyTheme.displayMono(
                        fontSize: 16,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Slider(
                value: tempValue,
                min: minFontSize,
                max: maxFontSize,
                divisions: (maxFontSize - minFontSize).round(),
                label: '${tempValue.round()} pt',
                onChanged: (value) => setState(() => tempValue = value),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                unawaited(fontSizeNotifier.setFontSize(tempValue));
                Navigator.pop(context);
              },
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Opens the monospace font family picker dialog.
Future<void> showSettingsFontFamilyDialog(
  BuildContext context,
  WidgetRef ref,
  String current,
) async {
  final notifier = ref.read(fontFamilyNotifierProvider.notifier);
  final selected = await showFontPickerDialog(
    context: context,
    currentFontFamily: current,
    title: 'Font family',
    previewFontSize: 16,
  );
  if (selected != null) {
    await notifier.setFontFamily(selected);
  }
}

/// Tiny 3-dot palette preview for the Appearance row on the Settings hub.
class AppearanceHubPaletteDots extends ConsumerWidget {
  /// Creates an [AppearanceHubPaletteDots].
  const AppearanceHubPaletteDots({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeNotifierProvider);
    final themeSettings = ref.watch(terminalThemeSettingsProvider);
    final availableThemes =
        ref.watch(allTerminalThemesProvider).asData?.value ??
        TerminalThemes.all;
    final brightness = switch (themeMode) {
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
      ThemeMode.system => Theme.of(context).brightness,
    };
    final active = TerminalThemes.resolveById(
      brightness: brightness,
      themeId: brightness == Brightness.light
          ? themeSettings.lightThemeId
          : themeSettings.darkThemeId,
      additionalThemes: availableThemes,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ThemeColorDot(color: active.green, size: 7),
        const SizedBox(width: 2),
        ThemeColorDot(color: active.blue, size: 7),
        const SizedBox(width: 2),
        ThemeColorDot(color: active.cyan, size: 7),
      ],
    );
  }
}
