import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// [padding] widened where it leaves a rounded corner of the window bare.
///
/// On other iPhones the safe area insets every rounded corner on at least one
/// side: the status bar covers the top corners and the home indicator inset
/// the bottom ones. iOS 27.1 moves the status bar into iPhone Duo's vertical
/// bar, which leaves corners with no inset on either side, such as the top
/// left of the inner display held wide, so content there runs under the
/// display's curve.
///
/// A corner is bare when both of its edges are inset by less than the point
/// where its curve crosses the corner's diagonal, `radius × (1 − 1/√2)` from
/// each edge. Both edges then get that inset, so content starting there stays
/// inside the curve. For the inner display's 55 pt corners that is 16 pt, the
/// inset UIKit's own corner adaptation uses. A corner already inset that far
/// on one side keeps its insets.
EdgeInsets resolveDisplayCornerPadding(
  EdgeInsets padding,
  BorderRadius cornerRadius,
) {
  final topLeft = _bareCornerInset(
    cornerRadius.topLeft,
    padding.left,
    padding.top,
  );
  final topRight = _bareCornerInset(
    cornerRadius.topRight,
    padding.right,
    padding.top,
  );
  final bottomLeft = _bareCornerInset(
    cornerRadius.bottomLeft,
    padding.left,
    padding.bottom,
  );
  final bottomRight = _bareCornerInset(
    cornerRadius.bottomRight,
    padding.right,
    padding.bottom,
  );
  return EdgeInsets.fromLTRB(
    [padding.left, topLeft.dx, bottomLeft.dx].reduce(math.max),
    [padding.top, topLeft.dy, topRight.dy].reduce(math.max),
    [padding.right, topRight.dx, bottomRight.dx].reduce(math.max),
    [padding.bottom, bottomLeft.dy, bottomRight.dy].reduce(math.max),
  );
}

/// [mediaQuery] with its padding widened to clear the window's rounded
/// corners, as [resolveDisplayCornerPadding] describes.
///
/// Whether a corner is bare depends on the display, not on the keyboard, so
/// the rule reads [MediaQueryData.viewPadding], and the content's width stays
/// put as the keyboard comes and goes.
MediaQueryData displayCornerMediaQuery(
  MediaQueryData mediaQuery,
  BorderRadius cornerRadius,
) {
  final viewPadding = resolveDisplayCornerPadding(
    mediaQuery.viewPadding,
    cornerRadius,
  );
  if (viewPadding == mediaQuery.viewPadding) return mediaQuery;
  // Flutter derives padding from viewPadding minus viewInsets, so the
  // keyboard still cancels padding along the edge it covers.
  final padding = mediaQuery.padding;
  final insets = mediaQuery.viewInsets;
  return mediaQuery.copyWith(
    viewPadding: viewPadding,
    padding: EdgeInsets.fromLTRB(
      math.max(padding.left, viewPadding.left - insets.left),
      math.max(padding.top, viewPadding.top - insets.top),
      math.max(padding.right, viewPadding.right - insets.right),
      math.max(padding.bottom, viewPadding.bottom - insets.bottom),
    ),
  );
}

/// The inset each edge of a corner with [radius] needs when neither its
/// [horizontal] nor its [vertical] inset clears the curve, or zero.
Offset _bareCornerInset(Radius radius, double horizontal, double vertical) {
  final insetX = radius.x * (1 - math.sqrt1_2);
  final insetY = radius.y * (1 - math.sqrt1_2);
  return horizontal < insetX && vertical < insetY
      ? Offset(insetX, insetY)
      : Offset.zero;
}
