import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'terminal_menu_style.dart';

/// A terminal overflow menu row that opens a submenu beside it.
///
/// The submenu sits over the edge of the menu holding this row. While it is
/// open the row stays filled, and the row's arrow points to the side the
/// submenu opens on. On a screen too narrow for both menus side by side the
/// submenu narrows and covers the parent's icons, which leaves the parent's
/// labels readable. A submenu that would run past the bottom of the screen
/// moves up only as far as it needs, so the row stays beside it.
class TerminalOverflowSubmenuButton extends StatefulWidget {
  /// Creates a submenu row for the terminal overflow menu.
  const TerminalOverflowSubmenuButton({
    required this.icon,
    required this.label,
    required this.menuChildren,
    this.maxHeight,
    this.statusLabel,
    super.key,
  });

  /// Icon shown before [label].
  final IconData icon;

  /// Text of the row.
  final String label;

  /// Rows of the submenu.
  final List<Widget> menuChildren;

  /// Tallest the submenu may grow, or null for no limit.
  final double? maxHeight;

  /// Read out for the dot on [icon] that says a submenu row wants attention.
  /// No dot shows when null.
  final String? statusLabel;

  @override
  State<TerminalOverflowSubmenuButton> createState() =>
      _TerminalOverflowSubmenuButtonState();
}

class _TerminalOverflowSubmenuButtonState
    extends State<TerminalOverflowSubmenuButton> {
  final _firstSubmenuRow = GlobalKey();
  var _open = false;

  /// Null until the row has been laid out and measured.
  _SubmenuPlacement? _placement;

  /// How far above the row the open submenu starts. Null for the one frame
  /// in which the submenu is measured.
  double? _lift = 0;

  @override
  void initState() {
    super.initState();
    // Which way the arrow points depends on where the row ends up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _placement == null) {
        setState(() => _placement = _resolvePlacement());
      }
    });
  }

  void _handleAnimationStatusChanged(AnimationStatus status) {
    final open = status.isForwardOrCompleted;
    if (!mounted || open == _open) {
      return;
    }
    // The menu reports this before it lays out the submenu, so the placement
    // measured here is the one the submenu opens with.
    setState(() {
      _open = open;
      if (open) {
        _placement = _resolvePlacement();
        _lift = null;
      }
    });
    if (open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _keepOnScreen());
    }
  }

  /// MenuAnchor moves a submenu that runs past the bottom of the screen to
  /// above its row, where nothing ties the two together. This moves it up
  /// only as far as it needs instead.
  void _keepOnScreen() {
    if (!mounted || !_open) {
      return;
    }
    final bounds = _measureRow();
    final content = _firstSubmenuRow.currentContext
        ?.findAncestorStateOfType<ScrollableState>()
        ?.position;
    var lift = 0.0;
    if (bounds != null &&
        content != null &&
        content.hasViewportDimension &&
        content.hasContentDimensions) {
      const padding = TerminalMenuStyles.overflowMenuVerticalPadding;
      final height = math.min(
        content.viewportDimension + content.maxScrollExtent + 2 * padding,
        widget.maxHeight ?? double.infinity,
      );
      // SubmenuButton starts the submenu its padding above the row.
      final top = bounds.row.top - padding;
      const margin = TerminalMenuStyles.screenMargin;
      lift = (top + height + margin - bounds.screen.bottom).clamp(
        0,
        math.max(0, top - bounds.screen.top - margin),
      );
    }
    setState(() => _lift = lift);
  }

  _SubmenuPlacement _resolvePlacement() {
    final bounds = _measureRow();
    if (bounds == null) {
      return _roomyPlacement;
    }
    const gutter = TerminalMenuStyles.overflowMenuGutter;
    final leftSpace = bounds.row.left - bounds.screen.left - gutter;
    final rightSpace = bounds.screen.right - bounds.row.right - gutter;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return _resolveSubmenuPlacement(
      startSpace: rtl ? rightSpace : leftSpace,
      endSpace: rtl ? leftSpace : rightSpace,
    );
  }

  /// This row and the bounds MenuAnchor keeps its submenu within, or null
  /// before the row is laid out.
  ({Rect row, Rect screen})? _measureRow() {
    final row = context.findRenderObject();
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    if (row is! RenderBox ||
        overlay is! RenderBox ||
        !row.hasSize ||
        !overlay.hasSize) {
      return null;
    }
    final anchor = row.localToGlobal(Offset.zero, ancestor: overlay) & row.size;
    // The safe area, or the page of a folded screen nearest the row.
    final mediaQuery = MediaQuery.of(context);
    final safeArea = mediaQuery.padding.deflateRect(
      mediaQuery.viewInsets.deflateRect(Offset.zero & overlay.size),
    );
    var screen = safeArea;
    var nearest = double.infinity;
    for (final page in DisplayFeatureSubScreen.subScreensInBounds(
      safeArea,
      DisplayFeatureSubScreen.avoidBounds(mediaQuery),
    )) {
      final distance = (page.center - anchor.center).distance;
      if (distance < nearest) {
        nearest = distance;
        screen = page;
      }
    }
    return (row: anchor, screen: screen);
  }

  @override
  Widget build(BuildContext context) {
    final measured = _placement;
    final placement = measured ?? _roomyPlacement;
    final rowWidth = BoxConstraints(
      minWidth: placement.minWidth,
      maxWidth: placement.maxWidth,
    );
    return SubmenuButton(
      onAnimationStatusChanged: _handleAnimationStatusChanged,
      alignmentOffset: Offset(
        -(placement.overlap + TerminalMenuStyles.overflowMenuGutter),
        -(_lift ?? 0),
      ),
      style: TerminalMenuStyles.overflowItemButtonStyle(context, open: _open),
      leadingIcon: Semantics(
        label: widget.statusLabel,
        child: Badge(
          isLabelVisible: widget.statusLabel != null,
          backgroundColor: Theme.of(context).colorScheme.primary,
          smallSize: 8,
          child: Icon(widget.icon, size: TerminalMenuStyles.iconSize),
        ),
      ),
      submenuIcon: WidgetStatePropertyAll<Widget?>(
        measured == null
            ? const SizedBox.square(dimension: _arrowSize)
            : Icon(
                // Both mirror in right-to-left text.
                measured.towardStart ? Icons.arrow_left : Icons.arrow_right,
                size: _arrowSize,
              ),
      ),
      menuStyle: TerminalMenuStyles.overflowMenuStyle(
        context,
        minWidth: placement.minWidth,
        maxWidth: placement.maxWidth,
        // Nothing shows for the frame in which the submenu is measured.
        maxHeight: _open && _lift == null ? 0 : widget.maxHeight,
      ),
      menuChildren: [
        // SubmenuButton sizes its menu to the widest row whatever the menu
        // style allows, so the rows carry the width.
        for (final (index, child) in widget.menuChildren.indexed)
          ConstrainedBox(
            key: index == 0 ? _firstSubmenuRow : null,
            constraints: rowWidth,
            child: child,
          ),
      ],
      child: Text(widget.label),
    );
  }
}

/// Which side a submenu opens on, how wide it is and how far it sits over
/// its parent menu.
typedef _SubmenuPlacement = ({
  bool towardStart,
  double overlap,
  double minWidth,
  double maxWidth,
});

const _arrowSize = 24.0;

/// Fits this menu's labels on one line at the default text size.
const _oneLineWidth = 180.0;

/// A submenu covers the start of the parent's labels before it gets narrower
/// than this.
const _narrowestWidth = 148.0;

/// Covers the parent's row padding and icon and stops short of its label.
const _overIconsOverlap =
    TerminalMenuStyles.itemHorizontalPadding +
    TerminalMenuStyles.iconSize +
    TerminalMenuStyles.iconLabelGap -
    4;

/// Used until the row can be measured, with room for a full-width submenu.
const _SubmenuPlacement _roomyPlacement = (
  towardStart: false,
  overlap: TerminalMenuStyles.cascadeOverlap,
  minWidth: TerminalMenuStyles.overflowMenuMinWidth,
  maxWidth: TerminalMenuStyles.overflowMenuMaxWidth,
);

/// Whether a submenu wide enough for its labels fits in [space] beside the
/// parent menu without covering the parent's icons.
bool _fitsBeside(double space) =>
    space + TerminalMenuStyles.cascadeOverlap > _oneLineWidth;

/// Picks the side a submenu opens on from the room on each side of the
/// parent menu, measured to the screen margin.
_SubmenuPlacement _resolveSubmenuPlacement({
  required double startSpace,
  required double endSpace,
}) {
  final end = _placementBeside(endSpace, towardStart: false);
  if (_fitsBeside(endSpace) || startSpace <= endSpace) {
    return end;
  }
  final start = _placementBeside(startSpace, towardStart: true);
  // MenuAnchor opens toward the end whenever the submenu fits there, so one
  // meant for the start side has to be too wide to.
  final widestAtEnd = endSpace + start.overlap;
  if (start.maxWidth <= widestAtEnd) {
    return end;
  }
  return (
    towardStart: true,
    overlap: start.overlap,
    minWidth: math.max(start.minWidth, widestAtEnd.floorToDouble() + 1),
    maxWidth: start.maxWidth,
  );
}

/// The placement with [space] between the parent menu and the screen margin.
_SubmenuPlacement _placementBeside(double space, {required bool towardStart}) {
  var overlap = TerminalMenuStyles.cascadeOverlap;
  if (!_fitsBeside(space)) {
    // An icon half covered looks broken, so cover the whole column.
    overlap = math.max(_overIconsOverlap, _narrowestWidth - space + 1);
  }
  // A point short of the room. MenuAnchor moves a submenu that measures even
  // a rounding error too wide on top of its parent.
  final maxWidth = math.min(
    TerminalMenuStyles.overflowMenuMaxWidth,
    (space + overlap - 1).floorToDouble(),
  );
  return (
    towardStart: towardStart,
    overlap: overlap,
    minWidth: math.min(TerminalMenuStyles.overflowMenuMinWidth, maxWidth),
    maxWidth: maxWidth,
  );
}
