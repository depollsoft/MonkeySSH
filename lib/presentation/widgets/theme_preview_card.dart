import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart';
import '../../domain/models/terminal_themes.dart';

/// A visual preview card showing a terminal theme.
///
/// Displays the theme name, category badge, and a mini terminal mockup
/// with the theme's colors.
class ThemePreviewCard extends StatelessWidget {
  /// Creates a new [ThemePreviewCard].
  const ThemePreviewCard({
    required this.theme,
    required this.isSelected,
    required this.onTap,
    this.trailingIcon,
    this.onLongPress,
    super.key,
  });

  /// The theme to display.
  final TerminalThemeData theme;

  /// Whether this theme is currently selected.
  final bool isSelected;

  /// Called when the card is tapped.
  final VoidCallback onTap;

  /// Optional trailing icon shown in the card footer.
  final IconData? trailingIcon;

  /// Called when the card is long-pressed (for custom themes).
  final VoidCallback? onLongPress;

  TextStyle _getPreviewFontStyle({double fontSize = 8, Color? color}) {
    final baseStyle = TextStyle(
      fontFamily: 'JetBrains Mono',
      fontSize: fontSize,
    );
    return color != null ? baseStyle.copyWith(color: color) : baseStyle;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? colorScheme.primary : colorScheme.outline,
            width: isSelected ? 2 : 1,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: colorScheme.primary.withAlpha(40),
                    blurRadius: 8,
                    spreadRadius: 1,
                  ),
                ]
              : null,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Mini terminal preview
              Expanded(
                child: Container(
                  color: theme.background,
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Prompt line
                      _buildPromptLine(),
                      const SizedBox(height: 2),
                      // Sample output
                      _buildSampleLine('ls -la', theme.foreground),
                      const SizedBox(height: 2),
                      _buildColorSwatches(),
                    ],
                  ),
                ),
              ),
              // Theme name footer
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest,
                  border: Border(top: BorderSide(color: colorScheme.outline)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        theme.name,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(fontWeight: FontWeight.w500),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (trailingIcon != null || theme.isCustom)
                      Icon(
                        trailingIcon ?? Icons.download_done_outlined,
                        size: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    if (isSelected)
                      Icon(
                        Icons.check_circle,
                        size: 14,
                        color: colorScheme.primary,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPromptLine() => Row(
    children: [
      Text('user@host', style: _getPreviewFontStyle(color: theme.green)),
      Text(':', style: _getPreviewFontStyle(color: theme.foreground)),
      Text('~', style: _getPreviewFontStyle(color: theme.blue)),
      Text(r'$', style: _getPreviewFontStyle(color: theme.foreground)),
    ],
  );

  Widget _buildSampleLine(String text, Color color) =>
      Text(text, style: _getPreviewFontStyle(color: color));

  Widget _buildColorSwatches() => Row(
    children: [
      ThemeColorDot(
        color: theme.red,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
      ThemeColorDot(
        color: theme.green,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
      ThemeColorDot(
        color: theme.yellow,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
      ThemeColorDot(
        color: theme.blue,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
      ThemeColorDot(
        color: theme.magenta,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
      ThemeColorDot(
        color: theme.cyan,
        size: 8,
        margin: const EdgeInsets.only(right: 3),
      ),
    ],
  );
}

/// Small circular color swatch dot used in terminal theme previews and pickers.
class ThemeColorDot extends StatelessWidget {
  /// Creates a circular swatch dot of [color].
  const ThemeColorDot({
    required this.color,
    this.size = 6,
    this.margin = const EdgeInsets.symmetric(horizontal: 1),
    super.key,
  });

  /// Fill color of the dot.
  final Color color;

  /// Diameter of the dot in logical pixels.
  final double size;

  /// Outer margin around the dot.
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    margin: margin,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );
}

/// Shows a terminal theme swatch, its name and an optional reset action.
class ThemeSelectionTile extends StatelessWidget {
  /// Creates a theme selector for one appearance.
  const ThemeSelectionTile({
    required this.label,
    required this.themeId,
    required this.themes,
    required this.defaultLabel,
    required this.onTap,
    this.onClear,
    super.key,
  });

  /// Appearance being configured.
  final String label;

  /// Saved override, if any.
  final String? themeId;

  /// Themes available on this device.
  final Iterable<TerminalThemeData> themes;

  /// Description of the inherited theme.
  final String defaultLabel;

  /// Opens the picker.
  final VoidCallback onTap;

  /// Restores inheritance.
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final theme = themeId != null ? _findTheme(themes, themeId!) : null;
    final colorScheme = Theme.of(context).colorScheme;

    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: theme?.background ?? colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colorScheme.outline),
        ),
        child: theme != null
            ? Center(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    ThemeColorDot(color: theme.red),
                    ThemeColorDot(color: theme.green),
                    ThemeColorDot(color: theme.blue),
                  ],
                ),
              )
            : Icon(
                Icons.palette_outlined,
                size: 20,
                color: colorScheme.onSurfaceVariant,
              ),
      ),
      title: Text(label),
      subtitle: Text(theme?.name ?? defaultLabel),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (themeId != null)
            IconButton(
              icon: const Icon(Icons.clear, size: 18),
              onPressed: onClear,
              tooltip: 'Reset to default',
            ),
          const Icon(Icons.chevron_right),
        ],
      ),
      onTap: onTap,
    );
  }

  TerminalThemeData? _findTheme(Iterable<TerminalThemeData> themes, String id) {
    for (final theme in themes) {
      if (theme.id == id) {
        return theme;
      }
    }
    return TerminalThemes.getById(id);
  }
}
