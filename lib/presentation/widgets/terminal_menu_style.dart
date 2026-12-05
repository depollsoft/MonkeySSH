import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';

/// Shared visual styling for terminal menus.
class TerminalMenuStyles {
  const TerminalMenuStyles._();

  /// Screen-edge margin used when positioning terminal menus.
  static const screenMargin = 8.0;

  /// Gap between a menu and an adjacent cascading menu.
  static const cascadeGap = 8.0;

  /// How far an overflow submenu sits over the edge of the menu it opens from.
  static const cascadeOverlap = 6.0;

  /// Narrowest an overflow menu is when the screen has room for it.
  static const overflowMenuMinWidth = 224.0;

  /// Widest an overflow menu grows before its labels wrap.
  static const overflowMenuMaxWidth = 280.0;

  /// Clear strip on each side of an overflow menu panel.
  ///
  /// `MenuAnchor` places a menu flush against the safe area and uses its
  /// `reservedPadding` only to limit the menu's size, so the panel carries
  /// its own distance from the screen edge.
  static const overflowMenuGutter = screenMargin;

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
  ///
  /// [minWidth] and [maxWidth] size the visible panel. The menu is laid out
  /// [overflowMenuGutter] wider on each side.
  static MenuStyle overflowMenuStyle(
    BuildContext context, {
    double minWidth = overflowMenuMinWidth,
    double maxWidth = overflowMenuMaxWidth,
    double? maxHeight,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    return MenuStyle(
      backgroundColor: WidgetStatePropertyAll<Color>(surfaceColor(context)),
      elevation: WidgetStatePropertyAll<double>(isDark ? 0 : 1),
      shadowColor: WidgetStatePropertyAll<Color>(
        isDark ? Colors.transparent : theme.shadowColor.withAlpha(32),
      ),
      shape: WidgetStatePropertyAll<OutlinedBorder>(
        _GutteredBorder(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(borderRadius),
            side: BorderSide(color: colorScheme.outline),
          ),
        ),
      ),
      padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
        EdgeInsets.symmetric(
          horizontal: overflowMenuGutter,
          vertical: overflowMenuVerticalPadding,
        ),
      ),
      minimumSize: WidgetStatePropertyAll<Size>(
        Size(minWidth + 2 * overflowMenuGutter, 0),
      ),
      maximumSize: WidgetStatePropertyAll<Size>(
        Size(maxWidth + 2 * overflowMenuGutter, maxHeight ?? double.infinity),
      ),
    );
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
  /// [ColorScheme.error] ink with an explicit icon. A row whose submenu is
  /// [open] stays filled, which ties the submenu to the row it came from.
  static ButtonStyle overflowItemButtonStyle(
    BuildContext context, {
    bool destructive = false,
    bool open = false,
  }) => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll<Size>(Size(0, itemHeight)),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    backgroundColor: open
        ? WidgetStatePropertyAll<Color>(
            Theme.of(context).colorScheme.onSurface.withAlpha(26),
          )
        : null,
    // The vertical padding only shows on a label that wraps, where it keeps
    // the row's lines apart from the rows above and below.
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: itemHorizontalPadding, vertical: 6),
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

/// Draws [shape] inside the left and right gutters of an overflow menu.
///
/// The menu's fill, clip, shadow and hit area all follow this border, so the
/// gutters stay clear and a tap in one lands on whatever is behind the menu.
@immutable
class _GutteredBorder extends OutlinedBorder {
  _GutteredBorder(this.shape) : super(side: shape.side);

  final OutlinedBorder shape;

  Rect _panel(Rect rect) => Rect.fromLTRB(
    rect.left + TerminalMenuStyles.overflowMenuGutter,
    rect.top,
    rect.right - TerminalMenuStyles.overflowMenuGutter,
    rect.bottom,
  );

  @override
  EdgeInsetsGeometry get dimensions => shape.dimensions.add(
    const EdgeInsets.symmetric(
      horizontal: TerminalMenuStyles.overflowMenuGutter,
    ),
  );

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      shape.getInnerPath(_panel(rect), textDirection: textDirection);

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      shape.getOuterPath(_panel(rect), textDirection: textDirection);

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) =>
      shape.paint(canvas, _panel(rect), textDirection: textDirection);

  @override
  OutlinedBorder copyWith({BorderSide? side}) =>
      _GutteredBorder(shape.copyWith(side: side));

  @override
  ShapeBorder scale(double t) =>
      _GutteredBorder(shape.scale(t) as OutlinedBorder);

  @override
  bool operator ==(Object other) =>
      other is _GutteredBorder && other.shape == shape;

  @override
  int get hashCode => Object.hash(_GutteredBorder, shape);
}
