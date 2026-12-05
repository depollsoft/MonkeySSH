import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';

/// Shared visual styling for terminal menus.
class TerminalMenuStyles {
  const TerminalMenuStyles._();

  /// Screen-edge margin used when positioning terminal menus.
  static const screenMargin = 8.0;

  /// Gap between a menu and an adjacent cascading menu.
  static const cascadeGap = 8.0;

  /// Height of each terminal menu row.
  static const itemHeight = 44.0;

  /// Width of terminal menu leading and trailing icons.
  static const iconSize = 20.0;

  /// Horizontal padding for terminal menu rows.
  static const itemHorizontalPadding = 14.0;

  /// Gap between a terminal menu icon and its label.
  static const iconLabelGap = 12.0;

  /// Elevation shared by floating terminal toolbar menus.
  static const elevation = 8.0;

  /// Vertical padding inside the overflow menu container.
  static const overflowMenuVerticalPadding = 6.0;

  /// Radius shared by terminal menu surfaces.
  static const borderRadius = 12.0;

  /// Pass as `MenuAnchor.childFocusNode` so opening the menu leaves focus
  /// where it is.
  ///
  /// A `MenuAnchor` without a child focus node moves focus into its menu when
  /// it opens. That takes focus from the terminal or a text field, which
  /// hides the mobile keyboard and resizes the screen behind the menu. With a
  /// child focus node the anchor focuses that node instead, and this one
  /// refuses focus, so nothing moves. It is never attached to a widget.
  static final FocusNode anchorFocusNode = FocusNode(
    debugLabel: 'terminal menu anchor',
    canRequestFocus: false,
    skipTraversal: true,
  );

  /// Returns the shared terminal menu surface color.
  static Color surfaceColor(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerHighest;

  /// Returns the shared terminal menu text style.
  static TextStyle itemTextStyle(
    BuildContext context, {
    bool emphasized = false,
  }) {
    final baseStyle =
        Theme.of(context).textTheme.labelLarge ?? const TextStyle(fontSize: 14);
    return baseStyle.copyWith(
      fontWeight: emphasized ? FontWeight.w600 : FontWeight.w500,
    );
  }

  /// Returns the shared terminal menu style for [MenuAnchor] menus.
  static MenuStyle menuStyle(
    BuildContext context, {
    Size? minimumSize,
    Size? maximumSize,
  }) => MenuStyle(
    backgroundColor: WidgetStatePropertyAll<Color>(surfaceColor(context)),
    elevation: const WidgetStatePropertyAll<double>(elevation),
    shadowColor: WidgetStatePropertyAll<Color>(Theme.of(context).shadowColor),
    shape: WidgetStatePropertyAll<OutlinedBorder>(_shape),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(EdgeInsets.zero),
    minimumSize: minimumSize == null
        ? null
        : WidgetStatePropertyAll<Size>(minimumSize),
    maximumSize: maximumSize == null
        ? null
        : WidgetStatePropertyAll<Size>(maximumSize),
  );

  /// Returns the hairline-bordered [MenuStyle] used by the terminal overflow
  /// menu and its cascading submenus.
  ///
  /// On dark themes depth comes from the Raised Slate surface and 1px hairline
  /// border at elevation 0; light themes keep restrained elevation alongside
  /// the same hairline border.
  static MenuStyle overflowMenuStyle(
    BuildContext context, {
    double? maxHeight,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final maxWidth = _overflowMenuMaxWidth(context);
    return MenuStyle(
      backgroundColor: WidgetStatePropertyAll<Color>(surfaceColor(context)),
      elevation: WidgetStatePropertyAll<double>(isDark ? 0 : 1),
      shadowColor: WidgetStatePropertyAll<Color>(
        isDark ? Colors.transparent : theme.shadowColor.withAlpha(32),
      ),
      shape: WidgetStatePropertyAll<OutlinedBorder>(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: BorderSide(color: colorScheme.outline),
        ),
      ),
      padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
        EdgeInsets.symmetric(vertical: overflowMenuVerticalPadding),
      ),
      minimumSize: WidgetStatePropertyAll(Size(maxWidth.clamp(0.0, 224.0), 0)),
      maximumSize: WidgetStatePropertyAll(
        Size(maxWidth, maxHeight ?? double.infinity),
      ),
    );
  }

  // Leave room for both panels so Material can flip a submenu to the other
  // side of its trigger instead of clamping it over the parent.
  static double _overflowMenuMaxWidth(BuildContext context) {
    final media = MediaQuery.of(context);
    final available =
        media.size.width -
        media.padding.horizontal -
        media.viewInsets.horizontal -
        2 * screenMargin -
        cascadeGap;
    return (available / 2).clamp(0.0, 280.0);
  }

  /// Returns the shared terminal menu button style.
  static ButtonStyle itemButtonStyle(BuildContext context) => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll<Size>(Size(0, itemHeight)),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: itemHorizontalPadding),
    ),
    foregroundColor: WidgetStateProperty.resolveWith<Color?>((states) {
      final colorScheme = Theme.of(context).colorScheme;
      if (states.contains(WidgetState.disabled)) {
        return colorScheme.onSurfaceVariant.withAlpha(96);
      }
      return colorScheme.onSurfaceVariant;
    }),
    iconSize: const WidgetStatePropertyAll<double>(iconSize),
    textStyle: WidgetStatePropertyAll<TextStyle?>(itemTextStyle(context)),
  );

  /// Returns the button style for terminal overflow menu rows.
  ///
  /// Primary labels use [ColorScheme.onSurface] while resting icons step back
  /// to [ColorScheme.onSurfaceVariant]. Destructive actions pair
  /// [ColorScheme.error] ink with an explicit icon.
  static ButtonStyle overflowItemButtonStyle(
    BuildContext context, {
    bool destructive = false,
  }) => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll<Size>(Size(0, itemHeight)),
    // SubmenuButton lays its contents out at their intrinsic width even
    // when the outer menu is constrained. Wrap labels inside the panel.
    maximumSize: WidgetStatePropertyAll(
      Size(_overflowMenuMaxWidth(context), double.infinity),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: itemHorizontalPadding),
    ),
    foregroundColor: WidgetStateProperty.resolveWith<Color?>((states) {
      final colorScheme = Theme.of(context).colorScheme;
      final base = destructive ? colorScheme.error : colorScheme.onSurface;
      if (states.contains(WidgetState.disabled)) {
        return base.withAlpha(112);
      }
      return base;
    }),
    iconColor: WidgetStateProperty.resolveWith<Color?>((states) {
      final colorScheme = Theme.of(context).colorScheme;
      final base = destructive
          ? colorScheme.error
          : colorScheme.onSurfaceVariant;
      if (states.contains(WidgetState.disabled)) {
        return base.withAlpha(112);
      }
      return base;
    }),
    iconSize: const WidgetStatePropertyAll<double>(iconSize),
    textStyle: WidgetStatePropertyAll<TextStyle?>(itemTextStyle(context)),
  );

  /// Builds a lowercase display-mono section header for overflow menu groups.
  static Widget sectionHeader(
    BuildContext context,
    String title, {
    bool first = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return ExcludeFocus(
      child: Semantics(
        header: true,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            itemHorizontalPadding,
            first ? 4 : 8,
            itemHorizontalPadding,
            2,
          ),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: FluttyTheme.displayMono(
                fontSize: 11,
                color: colorScheme.onSurfaceVariant,
                letterSpacing: 0.4,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Builds a subtle inset hairline divider between overflow menu sections.
  static Widget sectionDivider(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Divider(
      height: 1,
      thickness: 1,
      indent: itemHorizontalPadding,
      endIndent: itemHorizontalPadding,
      color: Theme.of(context).colorScheme.outlineVariant,
    ),
  );

  /// Wraps custom menu content in the shared terminal menu surface.
  static Widget surface(BuildContext context, {required Widget child}) =>
      Material(
        color: surfaceColor(context),
        elevation: elevation,
        shadowColor: Theme.of(context).shadowColor,
        shape: _shape,
        clipBehavior: Clip.antiAlias,
        child: child,
      );

  static final _shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(borderRadius),
  );
}
