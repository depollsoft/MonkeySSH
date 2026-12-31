// Adapted from package:xterm 4.0.0 TerminalView internals to keep local
// terminal layout and trackpad/mobile gesture fixes. Keep this aligned with the
// pinned xterm dependency when upgrading.
// ignore_for_file: implementation_imports, public_member_api_docs, directives_ordering, always_put_required_named_parameters_first, cast_nullable_to_non_nullable, prefer_expression_function_bodies, sort_child_properties_last, use_if_null_to_convert_nulls_to_bools, avoid_bool_literals_in_conditional_expressions, avoid_setters_without_getters, prefer_int_literals, cascade_invocations, unnecessary_null_checks, invalid_use_of_internal_member

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        ValueListenable,
        defaultTargetPlatform,
        kIsWeb,
        listEquals,
        mapEquals,
        visibleForTesting;
import 'package:flutter/gestures.dart';

import 'package:material_ui/material_ui.dart';

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/kitty_placeholder_runs.dart';
import 'package:monkeyssh/domain/services/performance_diagnostics_service.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/cell_flags.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/buffer/range.dart';
import 'package:xterm/src/core/buffer/range_block.dart';
import 'package:xterm/src/core/buffer/range_line.dart';
import 'package:xterm/src/core/buffer/segment.dart';
import 'package:xterm/src/core/cell.dart';
import 'package:xterm/src/core/graphics_manager.dart';
import 'package:xterm/src/core/input/handler.dart';
import 'package:xterm/src/core/input/keys.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/core/prompt_click.dart';
import 'package:xterm/src/terminal.dart';
import 'package:xterm/src/ui/controller.dart';
import 'package:xterm/src/ui/cursor_type.dart';
import 'package:xterm/src/ui/custom_text_edit.dart';
import 'package:xterm/src/ui/input_map.dart';
import 'package:xterm/src/ui/keyboard_listener.dart';
import 'package:xterm/src/ui/keyboard_visibility.dart';
import 'package:xterm/src/ui/paragraph_cache.dart';
import 'package:xterm/src/ui/painter.dart';
import 'package:xterm/src/ui/pointer_input.dart';
import 'package:xterm/src/ui/render.dart';
import 'package:xterm/src/ui/selection_mode.dart';
import 'package:xterm/src/ui/shortcut/shortcuts.dart';
import 'package:xterm/src/ui/terminal_size.dart';
import 'package:xterm/src/ui/terminal_text_style.dart';
import 'package:xterm/src/ui/terminal_theme.dart';
import 'package:xterm/src/ui/themes.dart';

import 'monkey_terminal_gesture_handler.dart';
import 'monkey_terminal_scroll_gesture_handler.dart';
import 'terminal_glyph_texture.dart';
import 'terminal_key_input.dart';
import 'terminal_scroll_mouse_input.dart';
import 'terminal_selection_text.dart';
import 'terminal_wheel_scroll_calibrator.dart';

const _minimumFaintTextContrast = 4.5;
const _minimumCursorTextContrast = 4.5;
const _minimumCellTextContrast = 4.5;
const _minimumCellBackgroundContrast = 1.04;
const _maximumNeutralCellBackgroundContrast = 1.75;
const _backgroundAlphaCandidates = <int>[
  0x26,
  0x33,
  0x40,
  0x52,
  0x66,
  0x72,
  0x80,
  0x8F,
  0xA3,
  0xB8,
  0xCC,
];

bool _terminalThemesEqual(TerminalTheme a, TerminalTheme b) =>
    a.cursor == b.cursor &&
    a.selection == b.selection &&
    a.foreground == b.foreground &&
    a.background == b.background &&
    a.black == b.black &&
    a.red == b.red &&
    a.green == b.green &&
    a.yellow == b.yellow &&
    a.blue == b.blue &&
    a.magenta == b.magenta &&
    a.cyan == b.cyan &&
    a.white == b.white &&
    a.brightBlack == b.brightBlack &&
    a.brightRed == b.brightRed &&
    a.brightGreen == b.brightGreen &&
    a.brightYellow == b.brightYellow &&
    a.brightBlue == b.brightBlue &&
    a.brightMagenta == b.brightMagenta &&
    a.brightCyan == b.brightCyan &&
    a.brightWhite == b.brightWhite &&
    a.searchHitBackground == b.searchHitBackground &&
    a.searchHitBackgroundCurrent == b.searchHitBackgroundCurrent &&
    a.searchHitForeground == b.searchHitForeground &&
    mapEquals(a.paletteOverrides, b.paletteOverrides);

/// Resolves SGR 2 faint text while preserving readable contrast.
///
/// xterm paints faint text at 50% opacity, which drops many dark-theme
/// secondary labels below WCAG AA contrast. Keep 50% when it is readable, then
/// raise only as much as needed for the active foreground/background pair.
@visibleForTesting
Color resolveMonkeyTerminalFaintForegroundColor({
  required Color foreground,
  required Color background,
  double minimumContrast = _minimumFaintTextContrast,
}) {
  Color blendWithAlpha(double alpha) =>
      Color.alphaBlend(foreground.withAlpha((alpha * 255).round()), background);

  final defaultFaint = blendWithAlpha(0.5);
  if (contrastRatio(defaultFaint, background) >= minimumContrast) {
    return defaultFaint;
  }

  if (contrastRatio(foreground, background) < minimumContrast) {
    return foreground;
  }

  var low = 0.5;
  var high = 1.0;
  for (var iteration = 0; iteration < 12; iteration += 1) {
    final mid = (low + high) / 2;
    final candidate = blendWithAlpha(mid);
    if (contrastRatio(candidate, background) >= minimumContrast) {
      high = mid;
    } else {
      low = mid;
    }
  }

  final readableFaint = blendWithAlpha(high);
  return contrastRatio(readableFaint, background) >= minimumContrast
      ? readableFaint
      : foreground;
}

/// Resolves a readable glyph color for text covered by a focused block cursor.
@visibleForTesting
Color resolveMonkeyTerminalCursorForegroundColor({
  required Color cursor,
  required Color background,
  required Color foreground,
  Color? cellBackground,
  double minimumContrast = _minimumCursorTextContrast,
}) {
  final effectiveCellBackground = Color.alphaBlend(
    cellBackground ?? background,
    background,
  );
  final cursorBackground = Color.alphaBlend(cursor, effectiveCellBackground);
  Color resolveOpaque(Color color) =>
      Color.alphaBlend(color, effectiveCellBackground);

  final preferredCandidates = <Color>[
    if (cellBackground != null) resolveOpaque(cellBackground),
    resolveOpaque(background),
    resolveOpaque(foreground),
  ];

  for (final candidate in preferredCandidates) {
    if (contrastRatio(candidate, cursorBackground) >= minimumContrast) {
      return candidate;
    }
  }

  const black = Color(0xFF000000);
  const white = Color(0xFFFFFFFF);
  final fallbackCandidates = <Color>[...preferredCandidates, black, white];

  return fallbackCandidates.reduce((best, candidate) {
    final bestContrast = contrastRatio(best, cursorBackground);
    final candidateContrast = contrastRatio(candidate, cursorBackground);
    return candidateContrast > bestContrast ? candidate : best;
  });
}

/// Resolves a readable paint color for explicit cell backgrounds.
@visibleForTesting
Color resolveMonkeyTerminalReadableBackgroundColor({
  required Color foreground,
  required Color background,
  required Color terminalBackground,
  double minimumTextContrast = _minimumCellTextContrast,
  double minimumBackgroundContrast = _minimumCellBackgroundContrast,
  double maximumNeutralBackgroundContrast =
      _maximumNeutralCellBackgroundContrast,
  bool toneNeutralBackgrounds = true,
}) {
  final effectiveForeground = Color.alphaBlend(foreground, terminalBackground);
  final effectiveBackground = Color.alphaBlend(background, terminalBackground);
  final textContrast = contrastRatio(effectiveForeground, effectiveBackground);
  final backgroundContrast = contrastRatio(
    effectiveBackground,
    terminalBackground,
  );
  // Neutral panels (for example a TUI composer surface that paints the same
  // gray behind muted hints, accent labels, and typed text) must resolve to a
  // single color across the whole panel. Their painted color must not depend on
  // the per-cell foreground: if it did, individual glyphs would blend the panel
  // toward the terminal background by different amounts and tear holes of
  // near-background colour into the surface (on a light theme this looks like
  // white patches behind the muted text). Resolve neutral backgrounds purely
  // from the panel/terminal relationship and leave glyph readability to the
  // foreground pass, which darkens or lightens the text against this same panel.
  if (toneNeutralBackgrounds && _isNeutralTerminalColor(background)) {
    if (backgroundContrast > maximumNeutralBackgroundContrast) {
      final neutralBackground = _resolveNeutralTerminalBackgroundColor(
        background: background,
        terminalBackground: terminalBackground,
        minimumBackgroundContrast: minimumBackgroundContrast,
        maximumBackgroundContrast: maximumNeutralBackgroundContrast,
      );
      if (neutralBackground != null) {
        return neutralBackground;
      }
    }
    return background;
  }

  if (textContrast >= minimumTextContrast) {
    return background;
  }

  if (contrastRatio(effectiveForeground, terminalBackground) <
      minimumTextContrast) {
    return background;
  }

  for (final alpha in _backgroundAlphaCandidates) {
    final candidate = Color.alphaBlend(
      background.withAlpha(alpha),
      terminalBackground,
    );
    if (contrastRatio(effectiveForeground, candidate) >= minimumTextContrast &&
        contrastRatio(candidate, terminalBackground) >=
            minimumBackgroundContrast) {
      return candidate;
    }
  }

  return background;
}

Color? _resolveNeutralTerminalBackgroundColor({
  required Color background,
  required Color terminalBackground,
  required double minimumBackgroundContrast,
  required double maximumBackgroundContrast,
}) {
  for (final alpha in _backgroundAlphaCandidates.reversed) {
    final candidate = Color.alphaBlend(
      background.withAlpha(alpha),
      terminalBackground,
    );
    final contrast = contrastRatio(candidate, terminalBackground);
    if (contrast >= minimumBackgroundContrast &&
        contrast <= maximumBackgroundContrast) {
      return candidate;
    }
  }
  return null;
}

bool _isNeutralTerminalColor(Color color) {
  final value = color.toARGB32();
  final red = (value >> 16) & 0xFF;
  final green = (value >> 8) & 0xFF;
  final blue = value & 0xFF;
  final maxChannel = math.max(red, math.max(green, blue));
  final minChannel = math.min(red, math.min(green, blue));
  return maxChannel - minChannel <= 24;
}

/// Resolves a readable paint color for text cells.
@visibleForTesting
Color resolveMonkeyTerminalReadableForegroundColor({
  required Color foreground,
  required Color background,
  required Color terminalForeground,
  required Color terminalBackground,
  double minimumContrast = _minimumCellTextContrast,
}) {
  if (contrastRatio(foreground, background) >= minimumContrast) {
    return foreground;
  }

  if (contrastRatio(terminalForeground, background) >= minimumContrast) {
    var low = 0.0;
    var high = 1.0;
    for (var iteration = 0; iteration < 12; iteration += 1) {
      final mid = (low + high) / 2;
      final candidate = Color.lerp(foreground, terminalForeground, mid)!;
      if (contrastRatio(candidate, background) >= minimumContrast) {
        high = mid;
      } else {
        low = mid;
      }
    }

    final readableForeground = Color.lerp(
      foreground,
      terminalForeground,
      high,
    )!;
    return contrastRatio(readableForeground, background) >= minimumContrast
        ? readableForeground
        : terminalForeground;
  }

  final candidates = <Color>[
    terminalForeground,
    terminalBackground,
    const Color(0xFF000000),
    const Color(0xFFFFFFFF),
  ];

  return candidates.reduce((best, candidate) {
    final bestContrast = contrastRatio(best, background);
    final candidateContrast = contrastRatio(candidate, background);
    return candidateContrast > bestContrast ? candidate : best;
  });
}

int _encodeRgbCellColor(Color color) =>
    (color.toARGB32() & CellColor.valueMask) | CellColor.rgb;

/// Terminal render padding.
///
/// Keep effective horizontal safe-area insets in landscape, but avoid adding
/// extra blank rows at the bottom or side gutters in portrait.
///
/// iOS reports a portrait side inset only for hardware along that edge, such
/// as the status bar and camera strip beside iPhone Duo's outer display, so
/// iOS keeps side insets in portrait too.
///
/// Some devices report larger lateral insets through [MediaQueryData.padding]
/// than [MediaQueryData.viewPadding] while the keyboard is visible. Use the
/// larger inset so the terminal stays aligned with the rest of the UI.
EdgeInsets resolveTerminalRenderPadding(
  MediaQueryData mediaQuery, {
  TargetPlatform? platform,
}) {
  final viewportHeight = mediaQuery.size.height + mediaQuery.viewInsets.bottom;
  final isLandscape = mediaQuery.size.width > viewportHeight;
  final isIOS =
      !kIsWeb && (platform ?? defaultTargetPlatform) == TargetPlatform.iOS;
  if (!isLandscape && !isIOS) {
    return EdgeInsets.zero;
  }
  final leftInset = math.max(
    mediaQuery.padding.left,
    mediaQuery.viewPadding.left,
  );
  final rightInset = math.max(
    mediaQuery.padding.right,
    mediaQuery.viewPadding.right,
  );
  return EdgeInsets.only(left: leftInset, right: rightInset);
}

/// Whether terminal cell slack should be shifted off the trailing edges.
bool shouldAlignTerminalToTrailingEdges(MediaQueryData mediaQuery) {
  final viewportHeight = mediaQuery.size.height + mediaQuery.viewInsets.bottom;
  return mediaQuery.size.width > viewportHeight;
}

Widget _defaultSystemSelectionContextMenu(
  BuildContext _,
  SelectableRegionState selectableRegionState,
) => AdaptiveTextSelectionToolbar.selectableRegion(
  selectableRegionState: selectableRegionState,
);

/// Resolves the terminal grid origin inside the viewport.
@visibleForTesting
Offset resolveTerminalContentOrigin({
  required Size viewportSize,
  required Size cellSize,
  required int columns,
  required int rows,
  EdgeInsets padding = EdgeInsets.zero,
  bool alignToTrailingEdges = false,
}) {
  final availableWidth = math.max(0.0, viewportSize.width - padding.horizontal);
  final availableHeight = math.max(0.0, viewportSize.height - padding.vertical);
  final slackWidth = math.max(0.0, availableWidth - (columns * cellSize.width));
  final slackHeight = math.max(0.0, availableHeight - (rows * cellSize.height));
  return Offset(
    padding.left + (alignToTrailingEdges ? slackWidth : 0),
    padding.top + (alignToTrailingEdges ? slackHeight : 0),
  );
}

/// Terminal viewport padding applied outside the render object.
///
/// Horizontal safe-area insets are applied by the outer viewport container so
/// the terminal stays clear of cutouts while still filling the safe width.
EdgeInsets resolveTerminalViewportPadding(
  MediaQueryData mediaQuery, {
  EdgeInsets basePadding = EdgeInsets.zero,
}) {
  final renderPadding = resolveTerminalRenderPadding(mediaQuery);
  return EdgeInsets.fromLTRB(
    basePadding.left + renderPadding.left,
    basePadding.top + renderPadding.top,
    basePadding.right + renderPadding.right,
    basePadding.bottom + renderPadding.bottom,
  );
}

/// Slightly stretches the terminal horizontally to absorb the final remainder
/// when the viewport width does not divide evenly into whole cells.
@visibleForTesting
double resolveTerminalHorizontalFillScale({
  required double viewportWidth,
  required double cellWidth,
  required int columns,
}) {
  if (viewportWidth <= 0 || cellWidth <= 0 || columns <= 0) {
    return 1;
  }
  final contentWidth = cellWidth * columns;
  if (contentWidth <= 0) {
    return 1;
  }
  return (viewportWidth / contentWidth).clamp(1.0, 1.03);
}

/// Resolves the pixel dimensions to report with terminal resize events.
@visibleForTesting
({int width, int height}) resolveTerminalResizePixelDimensions({
  required Size viewportSize,
  EdgeInsets padding = EdgeInsets.zero,
}) {
  final width = math.max(0.0, viewportSize.width - padding.horizontal);
  final height = math.max(0.0, viewportSize.height - padding.vertical);
  return (width: width.round(), height: height.round());
}

/// How long to wait for keyboard inset animations to settle before resizing.
@visibleForTesting
const terminalKeyboardResizeDebounceDuration = Duration(milliseconds: 180);

/// Minimum interval between consecutive non-keyboard viewport resizes before
/// coalescing continuous drag/resize updates onto a trailing timer.
@visibleForTesting
const terminalViewportResizeThrottleDuration = Duration(milliseconds: 100);

const _terminalFocusInReport = '\x1b[I';
const _terminalFocusOutReport = '\x1b[O';
const _terminalFocusTransitionDelay = Duration(milliseconds: 50);

/// A terminal cell range rendered with text underline decoration.
typedef TerminalTextUnderline = ({int row, int startColumn, int endColumn});

/// Cells `[startColumn, endColumn)` of one buffer row painted as a search hit.
/// [isCurrent] marks the hit the search is stepped to.
typedef TerminalSearchHitSpan = ({
  int startColumn,
  int endColumn,
  bool isCurrent,
});

/// Supplies the search hits to paint on each buffer row, and notifies its
/// listeners when they change.
abstract interface class TerminalSearchHitSource implements Listenable {
  /// Hits on [row], or an empty list. Called for every visible row on every
  /// frame, so it must be cheap.
  List<TerminalSearchHitSpan> hitsForRow(BufferLine row);
}

/// Adapted xterm terminal view with a trackpad scroll fix for alt-buffer apps.
class MonkeyTerminalView extends StatefulWidget {
  const MonkeyTerminalView(
    this.terminal, {
    super.key,
    this.controller,
    this.theme = TerminalThemes.defaultTheme,
    this.textStyle = const TerminalStyle(),
    this.textScaler,
    this.padding,
    this.scrollController,
    this.autoResize = true,
    this.resizeTerminalToViewport = true,
    this.notifyPixelSizeChanges = true,
    this.focusNode,
    this.cursorFocusNode,
    this.autofocus = false,
    this.onTapDown,
    this.onDoubleTapDown,
    this.suppressLongPressDragSelection = false,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.resolveLinkTap,
    this.onLinkTapDown,
    this.onLinkTap,
    this.keyboardAppearance = Brightness.dark,
    this.deleteDetection = false,
    this.shortcuts,
    this.readOnly = false,
    this.hardwareKeyboardOnly = false,
    this.simulateScroll = true,
    this.touchScrollToTerminal = false,
    this.forceSgrTouchScroll = false,
    this.scrollResetGeneration = 0,
    bool liveOutputAutoScroll = true,
    this.liveOutputAutoScrollListenable,
    this.useSystemSelection = false,
    this.systemSelectionContextMenuBuilder,
    this.onInsertText,
    this.onPasteText,
    this.onUserInput,
    this.onPromptCursorMove,
    List<TerminalTextUnderline> inlineUnderlines =
        const <TerminalTextUnderline>[],
    this.inlineUnderlinesListenable,
    this.searchHits,
    this.bottomScrollClearance = 0,
    this.useGlyphTexture,
  }) : _liveOutputAutoScroll = liveOutputAutoScroll,
       _inlineUnderlines = inlineUnderlines;

  /// The underlying terminal that this widget renders.
  final Terminal terminal;

  final TerminalController? controller;

  /// The theme to use for this terminal.
  final TerminalTheme theme;

  /// The style to use for painting characters.
  final TerminalStyle textStyle;

  final TextScaler? textScaler;

  /// Padding around the inner [Scrollable] widget.
  final EdgeInsets? padding;

  /// Scroll controller for the inner [Scrollable] widget.
  final ScrollController? scrollController;

  /// Should this widget automatically notify the underlying terminal when its
  /// size changes. [true] by default.
  final bool autoResize;

  /// Whether viewport changes should resize the terminal buffer itself.
  ///
  /// Disable this when a shared remote PTY owns the grid size. Viewport changes
  /// are still reported through [Terminal.onResize], while this widget clips the
  /// remote grid to its local bounds.
  final bool resizeTerminalToViewport;

  /// Whether a viewport pixel-size change that leaves the cell grid unchanged
  /// should emit [Terminal.onResize]. Shared-grid multiplexers can disable this
  /// to avoid making a remote TUI redraw for a sub-cell keyboard/layout change.
  final bool notifyPixelSizeChanges;

  /// An optional focus node to use as the focus node for this widget.
  final FocusNode? focusNode;

  /// Optional focus node used only for cursor focus painting.
  ///
  /// This is useful when a parent widget owns text input focus while this
  /// widget still owns pointer and hardware-keyboard focus handling.
  final FocusNode? cursorFocusNode;

  /// True if this widget will be selected as the initial focus when no other
  /// node in its scope is currently focused.
  final bool autofocus;

  /// Callback for when the user taps down on the terminal.
  final void Function(TapDownDetails, CellOffset)? onTapDown;

  /// Callback for when the user double taps on the terminal.
  final void Function(TapDownDetails, CellOffset)? onDoubleTapDown;

  /// When true, the terminal's built-in drag-to-extend selection on touch
  /// long-press is suppressed. The initial word selection on long-press start
  /// still occurs, but subsequent move updates do not extend the selection.
  final bool suppressLongPressDragSelection;

  /// Function called when the user taps on the terminal with a secondary
  /// button.
  final void Function(TapDownDetails, CellOffset)? onSecondaryTapDown;

  /// Function called when the user stops holding down a secondary button.
  final void Function(TapUpDetails, CellOffset)? onSecondaryTapUp;

  /// Resolves a tappable link for the tapped terminal cell, if any.
  final String? Function(CellOffset offset)? resolveLinkTap;

  /// Called when a primary tap is recognized as a pending link tap.
  final void Function(TapDownDetails, CellOffset)? onLinkTapDown;

  /// Called when a primary tap should open a resolved terminal link.
  final ValueChanged<String>? onLinkTap;

  /// The appearance of the keyboard. [Brightness.dark] by default.
  ///
  /// This setting is only honored on iOS devices.
  final Brightness keyboardAppearance;

  /// Workaround to detect delete key for platforms and IMEs that does not
  /// emit hardware delete event. Preferred on mobile platforms. [false] by
  /// default.
  final bool deleteDetection;

  /// Shortcuts for this terminal. This has higher priority than input handler
  /// of the terminal If not provided, [defaultTerminalShortcuts] will be used.
  final Map<ShortcutActivator, Intent>? shortcuts;

  /// True if no input should send to the terminal.
  final bool readOnly;

  /// True if only hardware keyboard events should be used as input. This will
  /// also prevent any on-screen keyboard to be shown.
  final bool hardwareKeyboardOnly;

  /// If true, when the terminal is in alternate buffer (for example running
  /// vim, man, etc), if the application does not declare that it can handle
  /// scrolling, the terminal will simulate scrolling by sending up/down arrow
  /// keys to the application. This is standard behavior for most terminal
  /// emulators. True by default.
  final bool simulateScroll;

  /// If true, vertical touch drags are converted into terminal scroll input
  /// instead of scrolling the Flutter viewport.
  final bool touchScrollToTerminal;

  /// If true, sends SGR wheel reports even when local mouse mode state is stale.
  final bool forceSgrTouchScroll;

  /// Bump this value to reset transient scroll gesture state.
  final int scrollResetGeneration;

  /// If true, the terminal keeps the viewport pinned to the newest output while
  /// it is already scrolled to the bottom.
  ///
  /// When [liveOutputAutoScrollListenable] is provided, returns its current
  /// value so callers inspecting this property always see the active state.
  bool get liveOutputAutoScroll =>
      liveOutputAutoScrollListenable?.value ?? _liveOutputAutoScroll;
  final bool _liveOutputAutoScroll;

  /// Optional listenable source for [liveOutputAutoScroll]. When provided,
  /// touch pause/resume updates the render object directly without rebuilding
  /// the terminal screen.
  final ValueListenable<bool>? liveOutputAutoScrollListenable;

  /// True when Flutter's [SelectableRegion] should own terminal selection
  /// gestures and handles.
  final bool useSystemSelection;

  /// Builds the context menu for system terminal selection.
  final SelectableRegionContextMenuBuilder? systemSelectionContextMenuBuilder;

  /// Called before inserted text is sent to the terminal.
  ///
  /// Returning a synchronous [bool] avoids an async microtask hop on the hot
  /// single-character typing path.
  final FutureOr<bool> Function(String text)? onInsertText;

  /// Called to handle paste shortcuts before xterm pastes clipboard text.
  final Future<void> Function()? onPasteText;

  /// Called immediately before accepted user input is sent to the terminal.
  final VoidCallback? onUserInput;

  /// Called after a click on a shell prompt moved the shell's cursor (see
  /// [MonkeyTerminalViewState.moveTerminalPromptCursor]), so an input method
  /// can drop the text it remembers before the old cursor.
  final VoidCallback? onPromptCursorMove;

  /// Cell ranges that should be painted with inline text underlines.
  ///
  /// When [inlineUnderlinesListenable] is provided, returns its current value
  /// so callers inspecting this property always see the active underlines.
  List<TerminalTextUnderline> get inlineUnderlines =>
      inlineUnderlinesListenable?.value ?? _inlineUnderlines;
  final List<TerminalTextUnderline> _inlineUnderlines;

  /// Optional listenable source of inline underlines. When provided, updates
  /// trigger a render-object repaint directly without rebuilding the widget
  /// subtree.
  final ValueListenable<List<TerminalTextUnderline>>?
  inlineUnderlinesListenable;

  /// Search hits to highlight, if a search is open.
  final TerminalSearchHitSource? searchHits;

  /// Extra scroll room below the last row, in pixels, so the bottom rows can
  /// be scrolled above something that overlays the terminal, such as the
  /// find bar. It changes neither rows nor columns, so the PTY is not
  /// resized.
  ///
  /// The alternate screen gets none: a full-screen program would be lifted
  /// by the clearance with no way to scroll its top rows back, since its
  /// scrolling belongs to the program. What overlays it covers its bottom
  /// rows instead.
  final double bottomScrollClearance;

  /// Whether to draw rows of text from a [TerminalGlyphTexture] where possible.
  ///
  /// Null in a terminal that never does, whose frames are not compared.
  final bool? useGlyphTexture;

  @override
  State<MonkeyTerminalView> createState() => MonkeyTerminalViewState();
}

class MonkeyTerminalViewState extends State<MonkeyTerminalView>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late FocusNode _focusNode;

  late final ShortcutManager _shortcutManager;

  final _customTextEditKey = GlobalKey<CustomTextEditState>();

  final _scrollableKey = GlobalKey<ScrollableState>();

  final _viewportKey = GlobalKey();

  String? _composingText;
  ScrollHoldController? _directTouchScrollHold;
  Drag? _directTouchScrollDrag;
  Offset _lastTouchScrollPosition = Offset.zero;
  // Separate calibrators track touch-marked wheel reports and unmarked
  // trackpad/mouse wheel reports because remote helpers can give them
  // different row steps (for example Copilot CLI's 1-row touch vs 3-row wheel).
  final _touchWheelCalibrator = TerminalWheelScrollCalibrator();
  final _pointerWheelCalibrator = TerminalWheelScrollCalibrator();
  final _pointerScrollResetGeneration = ValueNotifier<int>(0);
  late final _touchScrollAccumulator = TerminalScrollAccumulator(
    terminal: () => widget.terminal,
    getLineHeight: () => renderTerminal.lineHeight,
    sendScrollEvent: _sendTouchScrollEvent,
    calibrator: _touchWheelCalibrator,
    onDrained: _drainTouchScrollInput,
  );
  late bool _touchScrollIsAltBuffer;
  late MouseMode _touchScrollMouseMode;
  late MouseReportMode _touchScrollMouseReportMode;
  final ListQueue<
    ({TerminalMouseButton button, CellOffset position, int count})
  >
  _pendingTouchScrollRuns = ListQueue();
  bool _touchScrollDrainScheduled = false;
  int _touchScrollDispatchGeneration = 0;
  int _touchScrollBacklogFrames = 0;
  late final Ticker _touchScrollInertiaTicker;
  // Fires when the next image frame is due. A ticker would draw at the full
  // refresh rate for a GIF that changes a few times a second.
  Timer? _graphicsAnimationTimer;
  DateTime? _graphicsAnimationDueAt;
  Simulation? _touchScrollInertiaSimulation;
  double _lastTouchScrollInertiaOffset = 0;
  bool _graphicsAnimationsEnabled = true;
  bool _graphicsAnimationsMuted = false;
  bool _graphicsAnimationSyncScheduled = false;
  bool _advancingGraphics = false;
  bool? _lastLoggedGraphicsAnimationActive;
  int _graphicsAnimationFrameLogAtMs = 0;
  int _lastTerminalViewWidth = 0;
  int _lastTerminalBufferRevision = -1;
  Timer? _pendingFocusInReportTimer;

  late TerminalController _controller;

  late ScrollController _scrollController;

  /// Cached action map passed to the [Actions] widget. Allocated once in
  /// [initState] so each [build] reuses the same map and action objects.
  late final Map<Type, Action<Intent>> _terminalActions;

  MonkeyRenderTerminal get renderTerminal =>
      _viewportKey.currentContext!.findRenderObject() as MonkeyRenderTerminal;

  MonkeyRenderTerminal? get _renderTerminalOrNull {
    final renderObject = _viewportKey.currentContext?.findRenderObject();
    return renderObject is MonkeyRenderTerminal ? renderObject : null;
  }

  /// Number of frames the live terminal has painted, or null if the render
  /// object is not currently attached. Exposed for window-switch diagnostics.
  int? get terminalPaintCount => _renderTerminalOrNull?.paintCount;

  /// Number of terminal change notifications the live render object has seen,
  /// or null if it is not attached. Exposed for window-switch diagnostics.
  int? get terminalChangeCount => _renderTerminalOrNull?.terminalChangeCount;

  /// Whether Kitty graphics animations are currently advancing.
  @visibleForTesting
  bool get graphicsAnimationTickerActive => _graphicsAnimationTimer != null;

  /// Current local viewport dimensions in terminal cells.
  ({int columns, int rows})? get viewportCellSize {
    final viewportSize = _renderTerminalOrNull?.viewportSize;
    if (viewportSize == null) {
      return null;
    }
    return (columns: viewportSize.width, rows: viewportSize.height);
  }

  /// Current local viewport dimensions in logical pixels.
  ({int width, int height})? get viewportPixelSize =>
      _renderTerminalOrNull?.viewportPixelSize;

  /// Current cell dimensions in logical pixels.
  ({int width, int height})? get viewportCellPixelSize =>
      _renderTerminalOrNull?.viewportCellPixelSize;

  /// Forces the live terminal to relayout and repaint its current buffer.
  /// Used as a safety net after a multiplexer window switch.
  void forceFullRepaint() => _renderTerminalOrNull?.forceFullRepaint();

  @override
  void initState() {
    _focusNode = widget.focusNode ?? FocusNode();
    _controller = widget.controller ?? TerminalController();
    _scrollController = widget.scrollController ?? ScrollController();
    _scrollController.addListener(_handleViewportScrolled);
    _lastTerminalViewWidth = widget.terminal.viewWidth;
    _lastTerminalBufferRevision = widget.terminal.bufferRevision;
    _touchScrollIsAltBuffer = widget.terminal.isUsingAltBuffer;
    _touchScrollMouseMode = widget.terminal.mouseMode;
    _touchScrollMouseReportMode = widget.terminal.mouseReportMode;
    widget.terminal.addListener(_handleTerminalMetricsChanged);
    _shortcutManager = ShortcutManager(
      shortcuts: widget.shortcuts ?? defaultTerminalShortcuts,
    );
    _terminalActions = {
      PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: _onPasteText),
      CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
        onInvoke: _onCopySelectionText,
      ),
      SelectAllTextIntent: CallbackAction<SelectAllTextIntent>(
        onInvoke: _onSelectAllText,
      ),
    };
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _touchScrollInertiaTicker = createTicker(_onTouchScrollInertiaTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _graphicsAnimationsMuted = !TickerMode.valuesOf(context).enabled;
    // Terminal images are user-requested media, not UI transitions. Android
    // reports disableAnimations when developer/emulator animation scales are
    // zero, which must not freeze GIFs in the terminal. iOS exposes its actual
    // Reduce Motion preference separately, so honor that signal here.
    _updateGraphicsAnimationsEnabled();
  }

  @override
  void didChangeAccessibilityFeatures() {
    _updateGraphicsAnimationsEnabled();
    _scheduleGraphicsAnimationSync();
  }

  void _updateGraphicsAnimationsEnabled() {
    _graphicsAnimationsEnabled = !WidgetsBinding
        .instance
        .platformDispatcher
        .accessibilityFeatures
        .reduceMotion;
    _syncGraphicsAnimationTicker();
  }

  @override
  void activate() {
    super.activate();
    _logAndroidBackLifecycle('activate');
    _scheduleGraphicsAnimationSync();
  }

  @override
  void deactivate() {
    _logAndroidBackLifecycle('deactivate');
    _stopGraphicsAnimationTicker();
    super.deactivate();
  }

  @override
  void didUpdateWidget(covariant MonkeyTerminalView oldWidget) {
    if (oldWidget.terminal != widget.terminal) {
      _cancelDirectTouchScrollDrag();
      oldWidget.terminal.removeListener(_handleTerminalMetricsChanged);
      _stopGraphicsAnimationTicker(oldWidget.terminal);
      _lastTerminalViewWidth = widget.terminal.viewWidth;
      _lastTerminalBufferRevision = widget.terminal.bufferRevision;
      widget.terminal.addListener(_handleTerminalMetricsChanged);
      _touchScrollIsAltBuffer = widget.terminal.isUsingAltBuffer;
      _touchScrollMouseMode = widget.terminal.mouseMode;
      _touchScrollMouseReportMode = widget.terminal.mouseReportMode;
      _touchWheelCalibrator.reset(forgetEstimate: true);
      _pointerWheelCalibrator.reset(forgetEstimate: true);
      _pointerScrollResetGeneration.value += 1;
      _stopTouchScrollInertia();
      _resetTouchScrollDispatch();
      _scheduleGraphicsAnimationSync();
    }
    if (oldWidget.focusNode != widget.focusNode) {
      if (oldWidget.focusNode == null) {
        _focusNode.dispose();
      }
      _focusNode = widget.focusNode ?? FocusNode();
    }
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller == null) {
        _controller.dispose();
      }
      _controller = widget.controller ?? TerminalController();
    }
    if (oldWidget.scrollController != widget.scrollController) {
      _cancelDirectTouchScrollDrag();
      _scrollController.removeListener(_handleViewportScrolled);
      if (oldWidget.scrollController == null) {
        _scrollController.dispose();
      }
      _scrollController = widget.scrollController ?? ScrollController();
      _scrollController.addListener(_handleViewportScrolled);
      _scheduleGraphicsAnimationSync();
    }
    if (oldWidget.simulateScroll != widget.simulateScroll) {
      _touchWheelCalibrator.reset();
      _pointerWheelCalibrator.reset();
      _stopTouchScrollInertia();
      _resetTouchScrollDispatch();
    }
    if (oldWidget.touchScrollToTerminal != widget.touchScrollToTerminal) {
      _touchWheelCalibrator.reset();
      _pointerWheelCalibrator.reset();
      _cancelDirectTouchScrollDrag();
      _stopTouchScrollInertia();
      _resetTouchScrollDispatch();
    }
    if (oldWidget.forceSgrTouchScroll != widget.forceSgrTouchScroll) {
      _touchWheelCalibrator.reset();
      _pointerWheelCalibrator.reset();
      _stopTouchScrollInertia();
      _resetTouchScrollDispatch();
    }
    if (oldWidget.scrollResetGeneration != widget.scrollResetGeneration) {
      resetWheelScrollCalibration();
    }
    _shortcutManager.shortcuts = widget.shortcuts ?? defaultTerminalShortcuts;
    super.didUpdateWidget(oldWidget);
    _syncGraphicsAnimationTicker();
  }

  /// Resets wheel-scroll calibration and transient scroll state.
  ///
  /// Pass [forgetEstimate] as true when the viewport switches to a different
  /// remote program (such as another tmux or MonkeyMux window) without
  /// replacing [MonkeyTerminalView.terminal].
  void resetWheelScrollCalibration({bool forgetEstimate = false}) {
    _touchWheelCalibrator.reset(forgetEstimate: forgetEstimate);
    _pointerWheelCalibrator.reset(forgetEstimate: forgetEstimate);
    _pointerScrollResetGeneration.value += 1;
    _cancelDirectTouchScrollDrag();
    _stopTouchScrollInertia();
    _resetTouchScrollDispatch();
  }

  @override
  void dispose() {
    _logAndroidBackLifecycle('dispose');
    WidgetsBinding.instance.removeObserver(this);
    widget.terminal.removeListener(_handleTerminalMetricsChanged);
    _pendingFocusInReportTimer?.cancel();
    _cancelDirectTouchScrollDrag();
    _touchScrollAccumulator.dispose();
    _touchWheelCalibrator.dispose();
    _pointerWheelCalibrator.dispose();
    _pointerScrollResetGeneration.dispose();
    _stopTouchScrollInertia();
    _resetTouchScrollDispatch();
    _touchScrollInertiaTicker.dispose();
    _stopGraphicsAnimationTicker();
    _scrollController.removeListener(_handleViewportScrolled);
    if (widget.focusNode == null) {
      _focusNode.dispose();
    }
    if (widget.controller == null) {
      _controller.dispose();
    }
    if (widget.scrollController == null) {
      _scrollController.dispose();
    }
    _shortcutManager.dispose();
    super.dispose();
  }

  void _logAndroidBackLifecycle(String event) {
    final diagnostics = DiagnosticsLogService.instance;
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android ||
        !diagnostics.enabled) {
      return;
    }
    diagnostics.debug(
      'android.back',
      'terminal_view_lifecycle',
      fields: <String, Object?>{
        'event': event,
        'mounted': mounted,
        'terminalViewWidth': widget.terminal.viewWidth,
        'terminalViewHeight': widget.terminal.viewHeight,
        'hasFocus': _focusNode.hasFocus,
        'usesExternalFocusNode': widget.focusNode != null,
        'autoResize': widget.autoResize,
        'simulateScroll': widget.simulateScroll,
        'touchScrollToTerminal': widget.touchScrollToTerminal,
      },
    );
  }

  void _handleTerminalMetricsChanged() {
    final bufferRevision = widget.terminal.bufferRevision;
    if (bufferRevision == _lastTerminalBufferRevision) {
      return;
    }
    _lastTerminalBufferRevision = bufferRevision;
    final nextIsAltBuffer = widget.terminal.isUsingAltBuffer;
    final nextMouseMode = widget.terminal.mouseMode;
    final nextMouseReportMode = widget.terminal.mouseReportMode;
    final transportChanged =
        _touchScrollIsAltBuffer != nextIsAltBuffer ||
        _touchScrollMouseMode != nextMouseMode ||
        _touchScrollMouseReportMode != nextMouseReportMode;
    _touchScrollIsAltBuffer = nextIsAltBuffer;
    _touchScrollMouseMode = nextMouseMode;
    _touchScrollMouseReportMode = nextMouseReportMode;
    if (transportChanged) {
      _cancelDirectTouchScrollDrag();
      _touchWheelCalibrator.reset();
      _pointerWheelCalibrator.reset();
      _resetTouchScrollDispatch();
      _stopTouchScrollInertia();
    } else if (_touchWheelCalibrator.observingTerminalOutput ||
        _pointerWheelCalibrator.observingTerminalOutput) {
      final viewportLines = captureTerminalViewportLines(widget.terminal);
      if (_touchWheelCalibrator.observingTerminalOutput) {
        _touchWheelCalibrator.terminalChanged(viewportLines);
      }
      if (_pointerWheelCalibrator.observingTerminalOutput) {
        _pointerWheelCalibrator.terminalChanged(viewportLines);
      }
    }

    if (!_advancingGraphics) _syncGraphicsAnimationTicker();
    if (widget.terminal.graphics.hasActiveAnimations ||
        _graphicsAnimationTimer != null) {
      _scheduleGraphicsAnimationSync();
    }
    final currentViewWidth = widget.terminal.viewWidth;
    if (currentViewWidth == _lastTerminalViewWidth) {
      return;
    }
    _lastTerminalViewWidth = currentViewWidth;
    if (mounted) {
      setState(() {});
    }
  }

  void _handleViewportScrolled() => _scheduleGraphicsAnimationSync();

  void _scheduleGraphicsAnimationSync() {
    if (_graphicsAnimationSyncScheduled) {
      return;
    }
    _graphicsAnimationSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _graphicsAnimationSyncScheduled = false;
      if (mounted) {
        _syncGraphicsAnimationTicker();
      }
    });
  }

  void _syncGraphicsAnimationTicker() {
    final graphics = widget.terminal.graphics;
    final visibleImageIds =
        _renderTerminalOrNull?._paintedVisibleGraphicsImageIds;
    final shouldAnimate =
        _graphicsAnimationsEnabled &&
        (visibleImageIds == null
            ? graphics.hasActiveAnimations
            : graphics.hasActiveAnimationsFor(visibleImageIds));
    // The first paint tells which images are in view.
    if (visibleImageIds == null && shouldAnimate) {
      _scheduleGraphicsAnimationSync();
    }
    _maybeLogGraphicsAnimationState(shouldAnimate, graphics, visibleImageIds);
    final dueAt = shouldAnimate && !_graphicsAnimationsMuted
        ? graphics.nextAnimationFrameAt(clock.now(), imageIds: visibleImageIds)
        : null;
    if (dueAt == null) {
      _stopGraphicsAnimationTicker();
      return;
    }
    if (_graphicsAnimationTimer != null && _graphicsAnimationDueAt == dueAt) {
      return;
    }
    _graphicsAnimationDueAt = dueAt;
    _graphicsAnimationTimer?.cancel();
    final wait = dueAt.difference(clock.now());
    _graphicsAnimationTimer = Timer(
      wait.isNegative ? Duration.zero : wait,
      _onGraphicsAnimationDue,
    );
  }

  void _stopGraphicsAnimationTicker([Terminal? terminal]) {
    if (_graphicsAnimationTimer == null) return;
    _graphicsAnimationTimer?.cancel();
    _graphicsAnimationTimer = null;
    _graphicsAnimationDueAt = null;
    // None counts the time until it plays again.
    (terminal ?? widget.terminal).graphics.nextAnimationFrameAt(
      clock.now(),
      imageIds: const {},
    );
  }

  void _onGraphicsAnimationDue() {
    _graphicsAnimationDueAt = null;
    final visibleImageIds =
        _renderTerminalOrNull?._paintedVisibleGraphicsImageIds;
    // Advancing notifies the terminal's listeners, this view among them.
    _advancingGraphics = true;
    final changed = widget.terminal.graphics.advanceAnimationsTo(
      clock.now(),
      imageIds: visibleImageIds,
    );
    _advancingGraphics = false;
    if (changed) {
      _maybeLogGraphicsAnimationFrame(visibleImageIds?.length);
      // The next frame is timed from when this one is drawn, so nothing
      // advances while the app draws nothing.
      _scheduleGraphicsAnimationSync();
      return;
    }
    _syncGraphicsAnimationTicker();
  }

  void _maybeLogGraphicsAnimationState(
    bool active,
    GraphicsManager graphics,
    Set<int>? visibleImageIds,
  ) {
    final diagnostics = DiagnosticsLogService.instance;
    if (!diagnostics.enabled ||
        _lastLoggedGraphicsAnimationActive == active ||
        (!active &&
            _lastLoggedGraphicsAnimationActive == null &&
            graphics.animationImageCount == 0)) {
      return;
    }
    _lastLoggedGraphicsAnimationActive = active;
    diagnostics.debug(
      'terminal.graphics',
      'animation_ticker',
      fields: {
        'state': active ? 'running' : 'stopped',
        'reducedMotion': !_graphicsAnimationsEnabled,
        'tickerMuted': _graphicsAnimationsMuted,
        'animatedImages': graphics.animationImageCount,
        'visibleImages': visibleImageIds?.length ?? -1,
      },
    );
  }

  void _maybeLogGraphicsAnimationFrame(int? visibleImageCount) {
    final diagnostics = DiagnosticsLogService.instance;
    if (!diagnostics.enabled) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _graphicsAnimationFrameLogAtMs < 1000) {
      return;
    }
    _graphicsAnimationFrameLogAtMs = nowMs;
    diagnostics.debug(
      'terminal.graphics',
      'animation_frame',
      fields: {
        'visibleImages': visibleImageCount ?? -1,
        'tickerMuted': _graphicsAnimationsMuted,
      },
    );
  }

  /// Re-sends focus reports after terminal state changes.
  ///
  /// TUIs such as Codex re-query terminal colors after focus-gained events. The
  /// app can use this after a theme change so those TUIs refresh cached
  /// foreground/background colors without waiting for a real focus transition.
  ///
  /// Set [force] to send the report even when [Terminal.reportFocusMode] is
  /// off. Inside tmux the outer xterm rarely sees the inner app's
  /// `CSI ? 1004 h` request because tmux intercepts and re-emits it for its
  /// own clients, so the outer xterm's tracking flag is unreliable as a gate.
  void refreshFocusReport({bool forceTransition = false, bool force = false}) {
    if (!force && !widget.terminal.reportFocusMode) {
      return;
    }
    _pendingFocusInReportTimer?.cancel();
    _pendingFocusInReportTimer = null;
    if (!forceTransition) {
      widget.terminal.onOutput?.call(_terminalFocusInReport);
      return;
    }
    widget.terminal.onOutput?.call(_terminalFocusOutReport);
    _pendingFocusInReportTimer = Timer(_terminalFocusTransitionDelay, () {
      _pendingFocusInReportTimer = null;
      if (!mounted) {
        return;
      }
      widget.terminal.onOutput?.call(_terminalFocusInReport);
    });
  }

  /// Reports the current terminal theme mode to focus-aware terminal muxers.
  void refreshThemeModeReport({required bool isDark}) {
    widget.terminal.onOutput?.call(
      buildTerminalThemeModeReport(isDark: isDark),
    );
  }

  /// Reports the current default foreground/background colors to a TUI.
  void refreshThemeDefaultColorReports(TerminalThemeData theme) {
    final reports = buildTerminalThemeDefaultColorReports(theme);
    if (reports.isEmpty) {
      return;
    }
    widget.terminal.onOutput?.call(reports);
  }

  /// Re-sends the current viewport dimensions to the attached terminal.
  ///
  /// When [flushKeyboardResize] is true, any debounced keyboard-inset resize is
  /// applied immediately before reporting the dimensions.
  void refreshTerminalSize({bool flushKeyboardResize = false}) {
    final renderObject = _viewportKey.currentContext?.findRenderObject();
    if (renderObject is MonkeyRenderTerminal) {
      renderObject._refreshTerminalSize(
        flushKeyboardResize: flushKeyboardResize,
      );
    }
  }

  /// Forces the visible terminal viewport to repaint after remote replay.
  void refreshTerminalDisplay({bool revealLatestOutput = false}) {
    final renderObject = _viewportKey.currentContext?.findRenderObject();
    if (renderObject is MonkeyRenderTerminal) {
      renderObject._refreshTerminalDisplay(
        revealLatestOutput: revealLatestOutput,
      );
    }
    if (!revealLatestOutput) {
      return;
    }

    _scrollToBottom();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _scrollToBottom();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cursorFocusNode = widget.cursorFocusNode ?? _focusNode;
    final mediaQuery = MediaQuery.of(context);
    final terminalViewportPadding = resolveTerminalViewportPadding(
      mediaQuery,
      basePadding: widget.padding ?? EdgeInsets.zero,
    );
    final shouldFillHorizontalRemainder =
        terminalViewportPadding.left == 0 && terminalViewportPadding.right == 0;

    final inheritedScrollBehavior = ScrollConfiguration.of(context);
    final directScrollDragDevices = <PointerDeviceKind>{
      ...inheritedScrollBehavior.dragDevices,
    }..remove(PointerDeviceKind.touch);

    Widget child = Scrollable(
      key: _scrollableKey,
      controller: _scrollController,
      physics: widget.touchScrollToTerminal
          ? const NeverScrollableScrollPhysics()
          : null,
      viewportBuilder: (context, offset) {
        final mediaQuery = MediaQueryData(
          size: MediaQuery.sizeOf(context),
          viewInsets: MediaQuery.viewInsetsOf(context),
        );
        Widget buildTerminalLeaf(BuildContext context) => _TerminalView(
          key: _viewportKey,
          terminal: widget.terminal,
          controller: _controller,
          offset: offset,
          alignToTrailingEdges: shouldAlignTerminalToTrailingEdges(mediaQuery),
          autoResize: widget.autoResize,
          resizeTerminalToViewport: widget.resizeTerminalToViewport,
          notifyPixelSizeChanges: widget.notifyPixelSizeChanges,
          resizeBottomInset: mediaQuery.viewInsets.bottom,
          liveOutputAutoScroll: widget._liveOutputAutoScroll,
          liveOutputAutoScrollListenable: widget.liveOutputAutoScrollListenable,
          textStyle: widget.textStyle,
          textScaler: widget.textScaler ?? MediaQuery.textScalerOf(context),
          theme: widget.theme,
          inlineUnderlines: widget._inlineUnderlines,
          inlineUnderlinesListenable: widget.inlineUnderlinesListenable,
          searchHits: widget.searchHits,
          bottomScrollClearance: widget.bottomScrollClearance,
          focusNode: cursorFocusNode,
          onEditableRect: _onEditableRect,
          composingText: _composingText,
          selectionRegistrar: SelectionContainer.maybeOf(context),
          glyphTexturePixelRatio: widget.useGlyphTexture ?? false
              ? MediaQuery.devicePixelRatioOf(context)
              : null,
          notesFrames: widget.useGlyphTexture != null,
        );
        return Builder(builder: buildTerminalLeaf);
      },
    );

    if (widget.useSystemSelection) {
      child = SelectionArea(
        focusNode: widget.hardwareKeyboardOnly ? _focusNode : null,
        contextMenuBuilder:
            widget.systemSelectionContextMenuBuilder ??
            _defaultSystemSelectionContextMenu,
        child: child,
      );
    }

    if (!widget.touchScrollToTerminal) {
      child = MonkeyTerminalScrollGestureHandler(
        key: ValueKey<int>(widget.scrollResetGeneration),
        terminal: widget.terminal,
        simulateScroll: widget.simulateScroll,
        forceSgr: widget.forceSgrTouchScroll,
        getCellOffset: (offset) => renderTerminal.getCellOffset(offset),
        getLineHeight: () => renderTerminal.lineHeight,
        calibrator: _pointerWheelCalibrator,
        resetRemainderListenable: _pointerScrollResetGeneration,
        onScrollInputSent: _handlePointerScrollInputSent,
        child: child,
      );
    }

    child = ScrollConfiguration(
      behavior: inheritedScrollBehavior.copyWith(
        dragDevices: directScrollDragDevices,
      ),
      child: child,
    );

    if (!widget.hardwareKeyboardOnly) {
      child = CustomTextEdit(
        key: _customTextEditKey,
        focusNode: _focusNode,
        autofocus: widget.autofocus,
        inputType: TextInputType.emailAddress,
        keyboardAppearance: widget.keyboardAppearance,
        deleteDetection: widget.deleteDetection,
        onInsert: _onInsert,
        onDelete: _onDelete,
        onComposing: _onComposing,
        onAction: _onTextInputAction,
        onKeyEvent: _handleKeyEvent,
        readOnly: widget.readOnly,
        child: child,
      );
    } else if (!widget.readOnly && !widget.useSystemSelection) {
      // Only listen for key input from a hardware keyboard.
      child = CustomKeyboardListener(
        child: child,
        focusNode: _focusNode,
        autofocus: widget.autofocus,
        onInsert: _onInsert,
        onComposing: _onComposing,
        onKeyEvent: _handleKeyEvent,
      );
    }

    child = Actions(actions: _terminalActions, child: child);

    child = KeyboardVisibility(onKeyboardShow: _onKeyboardShow, child: child);

    child = MonkeyTerminalGestureHandler(
      key: ValueKey<int>(widget.scrollResetGeneration),
      terminalView: this,
      terminalController: _controller,
      onSingleTapUp: _onSingleTapUp,
      onTapDown: _onTapDown,
      onDoubleTapDown: widget.onDoubleTapDown != null ? _onDoubleTapDown : null,
      suppressLongPressDragSelection: widget.suppressLongPressDragSelection,
      onSecondaryTapDown: widget.onSecondaryTapDown != null
          ? _onSecondaryTapDown
          : null,
      onSecondaryTapUp: widget.onSecondaryTapUp != null
          ? _onSecondaryTapUp
          : null,
      resolveLinkTap: widget.resolveLinkTap == null ? null : _resolveLinkTap,
      onLinkTapDown: widget.onLinkTapDown == null ? null : _onLinkTapDown,
      onLinkTap: widget.onLinkTap,
      onTouchScrollDown: _onTouchScrollDown,
      onTouchScrollStart: widget.touchScrollToTerminal
          ? _onTouchScrollStart
          : _onDirectTouchScrollStart,
      onTouchScrollUpdate: widget.touchScrollToTerminal
          ? _onTouchScrollUpdate
          : _onDirectTouchScrollUpdate,
      onTouchScrollEnd: widget.touchScrollToTerminal
          ? _onTouchScrollEnd
          : _onDirectTouchScrollEnd,
      onTouchScrollCancel: widget.touchScrollToTerminal
          ? _onTouchScrollCancel
          : _onDirectTouchScrollCancel,
      touchScrollVelocityTrackerBuilder: inheritedScrollBehavior
          .velocityTrackerBuilder(context),
      touchScrollMultitouchDragStrategy: inheritedScrollBehavior
          .getMultitouchDragStrategy(context),
      readOnly: widget.readOnly || widget.useSystemSelection,
      enableTerminalSelectionGestures: !widget.useSystemSelection,
      child: child,
    );

    child = MouseRegion(cursor: SystemMouseCursors.text, child: child);

    if (shouldFillHorizontalRemainder && _viewportKey.currentContext != null) {
      final horizontalFillScale = resolveTerminalHorizontalFillScale(
        viewportWidth: renderTerminal.size.width,
        cellWidth: renderTerminal.cellSize.width,
        columns: widget.terminal.viewWidth,
      );
      if (horizontalFillScale > 1) {
        child = Transform.scale(
          alignment: Alignment.centerLeft,
          scaleX: horizontalFillScale,
          child: child,
        );
      }
    }

    child = ClipRect(child: child);

    child = Container(
      color: widget.theme.background.withValues(alpha: 1),
      padding: terminalViewportPadding,
      child: child,
    );

    return child;
  }

  void requestKeyboard() {
    _customTextEditKey.currentState?.requestKeyboard();
  }

  void closeKeyboard() {
    _customTextEditKey.currentState?.closeKeyboard();
  }

  bool get shouldSendTerminalTapPointerInput =>
      !widget.readOnly && _controller.shouldSendPointerInput(PointerInput.tap);

  bool sendTerminalPrimaryTap(Offset globalPosition) {
    if (!shouldSendTerminalTapPointerInput) {
      return false;
    }

    final localPosition = renderTerminal.globalToLocal(globalPosition);
    final handledDown = renderTerminal.mouseEvent(
      TerminalMouseButton.left,
      TerminalMouseButtonState.down,
      localPosition,
    );
    final handledUp = renderTerminal.mouseEvent(
      TerminalMouseButton.left,
      TerminalMouseButtonState.up,
      localPosition,
    );
    return handledDown || handledUp;
  }

  Rect get globalCursorRect {
    return renderTerminal.localToGlobal(renderTerminal.cursorOffset) &
        renderTerminal.cellSize;
  }

  /// Whether a tap could move the shell's cursor inside its prompt: the
  /// prompt asked for clicks (OSC 133 `click_events` or `cl`) and no mouse
  /// tracking takes the tap instead.
  bool get canMoveTerminalPromptCursor =>
      !widget.readOnly &&
      !widget.terminal.isUsingAltBuffer &&
      widget.terminal.mouseMode == MouseMode.none &&
      widget.terminal.buffer.semanticPrompt.handlesClicks;

  /// Moves the shell's cursor to the tapped cell when the tap is on the input
  /// of the prompt the cursor is at, the prompt asked for it, nothing is
  /// selected and the viewport shows the bottom of the terminal. The move is
  /// user input ([MonkeyTerminalView.onUserInput]) that moves the cursor
  /// under the input method ([MonkeyTerminalView.onPromptCursorMove]).
  /// Returns whether it sent the input that moves the cursor.
  bool moveTerminalPromptCursor(Offset globalPosition) {
    if (!canMoveTerminalPromptCursor ||
        _hasSelection ||
        renderTerminal.isScrolledBack) {
      return false;
    }
    final localPosition = renderTerminal.globalToLocal(globalPosition);
    final cell = renderTerminal.getCellOffset(localPosition);
    final input = widget.terminal.promptClickInput(cell);
    if (input == null || input.isEmpty) {
      return false;
    }
    widget.onUserInput?.call();
    writePromptClick(() => widget.terminal.onOutput?.call(input));
    widget.onPromptCursorMove?.call();
    return true;
  }

  /// Whether a primary tap of [kind] is left to the parent. A system-selection
  /// terminal neither reports a touch tap as a mouse event nor moves the
  /// prompt cursor for it, and its selection takes mouse clicks, so a parent
  /// that tells taps from its own gestures forwards them with
  /// [sendTerminalPrimaryTap] and [moveTerminalPromptCursor]. The terminal
  /// handles every other tap itself, and the parent must not.
  bool leavesTapToParent(PointerDeviceKind kind) =>
      widget.useSystemSelection &&
      (kind == PointerDeviceKind.touch || kind == PointerDeviceKind.mouse);

  // A system-selection terminal keeps a collapsed selection where it was
  // last tapped, which selects nothing.
  bool get _hasSelection {
    final selection = _controller.selection;
    return selection != null && !selection.isCollapsed;
  }

  bool _tapDownHadSelection = false;

  // A primary click the terminal did not report as a mouse event. Taps on a
  // system-selection (mobile) terminal are left to the screen, which tells
  // them from its own gestures; see [leavesTapToParent].
  void _onSingleTapUp(TapUpDetails details) {
    final hadSelection = _tapDownHadSelection;
    _tapDownHadSelection = false;
    if (hadSelection || leavesTapToParent(details.kind)) {
      return;
    }
    moveTerminalPromptCursor(details.globalPosition);
  }

  void _onTapDown(TapDownDetails details) {
    _stopTouchScrollInertia();
    _tapDownHadSelection = _hasSelection;
    if (_controller.selection != null) {
      _controller.clearSelection();
    } else if (!widget.useSystemSelection) {
      _requestInputFocus();
    }

    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onTapDown?.call(details, offset);
  }

  void _requestInputFocus() {
    if (!widget.hardwareKeyboardOnly) {
      _customTextEditKey.currentState?.requestKeyboard();
    } else {
      _focusNode.requestFocus();
    }
  }

  void _onDoubleTapDown(TapDownDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onDoubleTapDown?.call(details, offset);
  }

  void _onLinkTapDown(TapDownDetails details) {
    _stopTouchScrollInertia();
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onLinkTapDown?.call(details, offset);
  }

  void _onSecondaryTapDown(TapDownDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onSecondaryTapDown?.call(details, offset);
  }

  void _onSecondaryTapUp(TapUpDetails details) {
    final offset = renderTerminal.getCellOffset(details.localPosition);
    widget.onSecondaryTapUp?.call(details, offset);
  }

  void _cancelDirectTouchScrollDrag() {
    _directTouchScrollHold?.cancel();
    _directTouchScrollHold = null;
    _directTouchScrollDrag?.cancel();
    _directTouchScrollDrag = null;
  }

  void _disposeDirectTouchScrollHold() {
    _directTouchScrollHold = null;
  }

  void _onTouchScrollDown(DragDownDetails details) {
    if (widget.touchScrollToTerminal || widget.terminal.isUsingAltBuffer) {
      _stopTouchScrollInertia();
      return;
    }
    _directTouchScrollHold?.cancel();
    final position = _scrollableKey.currentState?.position;
    if (position == null) {
      _directTouchScrollHold = null;
      return;
    }
    _directTouchScrollHold = position.hold(_disposeDirectTouchScrollHold);
  }

  void _onDirectTouchScrollStart(DragStartDetails details) {
    if (widget.terminal.isUsingAltBuffer) {
      _onTouchScrollStart(details);
      return;
    }
    _directTouchScrollDrag?.cancel();
    _directTouchScrollDrag = null;
    final position = _scrollableKey.currentState?.position;
    if (position == null) {
      _directTouchScrollHold?.cancel();
      _directTouchScrollHold = null;
      return;
    }
    _directTouchScrollDrag = position.drag(
      details,
      () => _directTouchScrollDrag = null,
    );
    _disposeDirectTouchScrollHold();
  }

  void _onDirectTouchScrollUpdate(DragUpdateDetails details) {
    if (widget.terminal.isUsingAltBuffer) {
      _onTouchScrollUpdate(details);
      return;
    }
    final primaryDelta = details.primaryDelta;
    final drag = _directTouchScrollDrag;
    if (primaryDelta == null || drag == null) {
      return;
    }
    drag.update(details);
  }

  void _onDirectTouchScrollEnd(DragEndDetails details) {
    if (widget.terminal.isUsingAltBuffer) {
      _onTouchScrollEnd(details);
      return;
    }
    final drag = _directTouchScrollDrag;
    if (drag == null) {
      return;
    }
    drag.end(details);
    _directTouchScrollDrag = null;
  }

  void _onDirectTouchScrollCancel() {
    if (widget.terminal.isUsingAltBuffer) {
      _onTouchScrollCancel();
      return;
    }
    _cancelDirectTouchScrollDrag();
  }

  void _onTouchScrollCancel() {
    _stopTouchScrollInertia();
    _resetTouchScrollDispatch();
  }

  void _onTouchScrollStart(DragStartDetails details) {
    _stopTouchScrollInertia();
    _lastTouchScrollPosition = details.localPosition;
    if (!_touchWheelCalibrator.waitingForResponse) {
      _touchWheelCalibrator.beginGesture();
      _resetTouchScrollDispatch(preserveRemainder: true);
    }
  }

  void _onTouchScrollUpdate(DragUpdateDetails details) {
    _lastTouchScrollPosition = details.localPosition;
    _applyTouchScrollDelta(details.delta.dy);
  }

  void _onTouchScrollEnd(DragEndDetails details) {
    final primaryVelocity = details.primaryVelocity;
    if (primaryVelocity == null) {
      return;
    }
    _startTouchScrollInertia(primaryVelocity);
  }

  Tolerance get _touchScrollTolerance {
    final devicePixelRatio = View.of(context).devicePixelRatio;
    return Tolerance(
      velocity: 1.0 / (0.050 * devicePixelRatio),
      distance: 1.0 / devicePixelRatio,
    );
  }

  /// Feeds a touch-drag distance (positive moves the content down, i.e. wheel
  /// up) through the shared accumulator.
  void _applyTouchScrollDelta(double delta) =>
      _touchScrollAccumulator.scrollBy(-delta);

  bool get _canBatchSgrTouchScroll =>
      widget.forceSgrTouchScroll ||
      (widget.terminal.mouseMode.reportScroll &&
          widget.terminal.mouseReportMode == MouseReportMode.sgr);

  /// Accumulator sink. SGR reports are queued and sent in per-frame batches by
  /// [_drainTouchScrollInput]; anything else goes out immediately, falling
  /// back to arrow keys when the application does not take mouse input.
  bool _sendTouchScrollEvent({required bool up}) {
    final button = up
        ? TerminalMouseButton.wheelUp
        : TerminalMouseButton.wheelDown;
    final position = _resolveViewportMousePosition(_lastTouchScrollPosition);
    if (_canBatchSgrTouchScroll) {
      _enqueueTouchScrollRun(button, position);
      return true;
    }
    final handled = _sendTouchScrollMouseInput(button, position);
    if (!handled && widget.simulateScroll) {
      _notifyExternalScrollInputToPointer();
      widget.terminal.keyInput(
        up ? TerminalKey.arrowUp : TerminalKey.arrowDown,
      );
    }
    return handled;
  }

  void _handlePointerScrollInputSent() {
    final wasMeasuringTouch = _touchWheelCalibrator.waitingForResponse;
    _touchWheelCalibrator.noteExternalScrollInput();
    if (wasMeasuringTouch ||
        _pendingTouchScrollRuns.isNotEmpty ||
        _touchScrollInertiaSimulation != null) {
      _stopTouchScrollInertia();
      _resetTouchScrollDispatch();
    }
  }

  void _notifyExternalScrollInputToPointer() {
    if (!widget.touchScrollToTerminal) {
      _pointerWheelCalibrator.noteExternalScrollInput();
    }
  }

  void _enqueueTouchScrollRun(TerminalMouseButton button, CellOffset position) {
    if (_pendingTouchScrollRuns.isNotEmpty) {
      final last = _pendingTouchScrollRuns.last;
      if (last.button == button &&
          last.position.x == position.x &&
          last.position.y == position.y) {
        _pendingTouchScrollRuns
          ..removeLast()
          ..add((button: button, position: position, count: last.count + 1));
        return;
      }
    }
    _pendingTouchScrollRuns.add((button: button, position: position, count: 1));
  }

  void _consumeTouchScrollRun(int count) {
    final run = _pendingTouchScrollRuns.removeFirst();
    if (run.count > count) {
      _pendingTouchScrollRuns.addFirst((
        button: run.button,
        position: run.position,
        count: run.count - count,
      ));
    }
  }

  void _drainTouchScrollInput() {
    if (_touchScrollDrainScheduled || _pendingTouchScrollRuns.isEmpty) {
      return;
    }
    // Start with one report so responsive applications can render each
    // increment. Increase throughput only while requested movement remains
    // queued across frames, then return to one as soon as caught up.
    var budget = math.min(1 + _touchScrollBacklogFrames, 6);
    while (budget > 0 && _pendingTouchScrollRuns.isNotEmpty) {
      final run = _pendingTouchScrollRuns.first;
      final count = math.min(run.count, budget);
      _sendTouchScrollMouseInput(run.button, run.position, repeatCount: count);
      _consumeTouchScrollRun(count);
      budget -= count;
    }
    if (_pendingTouchScrollRuns.isEmpty) {
      _touchScrollBacklogFrames = 0;
    } else {
      _touchScrollBacklogFrames = math.min(_touchScrollBacklogFrames + 1, 5);
    }
    // Lock the frame-wide budget even when the queue is empty; pointer updates
    // received before this callback only append runs for the next frame.
    _scheduleTouchScrollDrain();
  }

  void _scheduleTouchScrollDrain() {
    if (_touchScrollDrainScheduled || !mounted) {
      return;
    }
    _touchScrollDrainScheduled = true;
    final generation = _touchScrollDispatchGeneration;
    WidgetsBinding.instance.scheduleFrame();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (generation != _touchScrollDispatchGeneration) {
        return;
      }
      _touchScrollDrainScheduled = false;
      if (mounted) {
        _drainTouchScrollInput();
      }
    });
  }

  void _resetTouchScrollDispatch({bool preserveRemainder = false}) {
    _touchScrollDispatchGeneration += 1;
    _touchScrollDrainScheduled = false;
    _pendingTouchScrollRuns.clear();
    _touchScrollBacklogFrames = 0;
    if (!preserveRemainder) {
      _touchScrollAccumulator.scrollRemainder = 0;
    }
  }

  void _startTouchScrollInertia(double velocity) {
    final clampedVelocity = velocity.clamp(
      -kMaxFlingVelocity,
      kMaxFlingVelocity,
    );
    if (clampedVelocity.abs() < kMinFlingVelocity) {
      return;
    }

    _stopTouchScrollInertia();
    _touchScrollInertiaSimulation = ClampingScrollSimulation(
      position: 0,
      velocity: clampedVelocity,
      tolerance: _touchScrollTolerance,
    );
    _touchScrollInertiaTicker.start();
  }

  void _stopTouchScrollInertia() {
    _touchScrollInertiaTicker.stop();
    _touchScrollInertiaSimulation = null;
    _lastTouchScrollInertiaOffset = 0;
  }

  void _onTouchScrollInertiaTick(Duration elapsed) {
    final simulation = _touchScrollInertiaSimulation;
    if (simulation == null) {
      _touchScrollInertiaTicker.stop();
      return;
    }

    final elapsedSeconds =
        elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    final scrollOffset = simulation.x(elapsedSeconds);
    _applyTouchScrollDelta(scrollOffset - _lastTouchScrollInertiaOffset);
    _lastTouchScrollInertiaOffset = scrollOffset;

    if (simulation.isDone(elapsedSeconds)) {
      _stopTouchScrollInertia();
    }
  }

  bool _sendTouchScrollMouseInput(
    TerminalMouseButton button,
    CellOffset position, {
    int repeatCount = 1,
  }) {
    if (widget.forceSgrTouchScroll || widget.terminal.mouseMode.reportScroll) {
      _notifyExternalScrollInputToPointer();
    }
    return sendTerminalScrollMouseInput(
      terminal: widget.terminal,
      button: button,
      position: position,
      forceSgr: widget.forceSgrTouchScroll,
      fromTouch: true,
      repeatCount: repeatCount,
    );
  }

  CellOffset _resolveViewportMousePosition(Offset localPosition) {
    final cellSize = renderTerminal.cellSize;
    final cellWidth = cellSize.width <= 0 ? 1.0 : cellSize.width;
    final cellHeight = cellSize.height <= 0 ? 1.0 : cellSize.height;
    final maxColumn = widget.terminal.viewWidth - 1;
    final maxRow = widget.terminal.viewHeight - 1;

    return CellOffset(
      (localPosition.dx / cellWidth).floor().clamp(0, maxColumn),
      (localPosition.dy / cellHeight).floor().clamp(0, maxRow),
    );
  }

  bool get hasInputConnection {
    return _customTextEditKey.currentState?.hasInputConnection == true;
  }

  void _onInsert(String text) {
    final onInsertText = widget.onInsertText;
    if (onInsertText == null) {
      _commitInsertedText(text);
      return;
    }
    final shouldInsert = onInsertText(text);
    if (shouldInsert is bool) {
      if (shouldInsert) {
        _commitInsertedText(text);
      }
      return;
    }
    unawaited(_awaitAndCommitInsert(shouldInsert, text));
  }

  Future<void> _awaitAndCommitInsert(
    Future<bool> shouldInsertFuture,
    String text,
  ) async {
    final shouldInsert = await shouldInsertFuture;
    if (!mounted || !shouldInsert) {
      return;
    }
    _commitInsertedText(text);
  }

  void _commitInsertedText(String text) {
    final key = charToTerminalKey(text.trim());
    widget.onUserInput?.call();

    // On mobile platforms there is no guarantee that virtual keyboard will
    // generate hardware key events. So we need first try to send the key
    // as a hardware key event. If it fails, then we send it as a text input.
    final consumed = key == null ? false : widget.terminal.keyInput(key);

    if (!consumed) {
      widget.terminal.textInput(text);
    }

    _scrollToBottom();
  }

  void _onComposing(String? text) {
    if (_composingText == text) {
      return;
    }
    setState(() => _composingText = text);
  }

  KeyEventResult _handleKeyEvent(FocusNode focusNode, KeyEvent event) {
    // Match Shortcuts' guard when a focus node has been detached.
    final shortcutContext = focusNode.context;
    if (shortcutContext != null) {
      // ignore: invalid_use_of_protected_member
      final shortcutResult = _shortcutManager.handleKeypress(
        shortcutContext,
        event,
      );
      if (shortcutResult != KeyEventResult.ignored) {
        return shortcutResult;
      }
    }

    if (event is KeyUpEvent && !widget.terminal.kittyKeyboardMode) {
      return KeyEventResult.ignored;
    }

    final key = keyToTerminalKey(event.logicalKey);

    if (key == null) {
      return KeyEventResult.ignored;
    }

    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final alt = HardwareKeyboard.instance.isAltPressed;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final meta = HardwareKeyboard.instance.isMetaPressed;
    final type = _terminalKeyEventType(event);
    final handled = key == TerminalKey.enter
        ? sendTerminalEnterInput(
            widget.terminal,
            shiftActive: shift,
            altActive: alt,
            ctrlActive: ctrl,
            metaActive: meta,
            type: type,
          )
        : widget.terminal.keyInput(
            key,
            ctrl: ctrl,
            alt: alt,
            shift: shift,
            meta: meta,
            type: type,
            character: event.character,
          );

    if (handled) {
      widget.onUserInput?.call();
      _scrollToBottom();
    }

    return handled ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  TerminalKeyEventType _terminalKeyEventType(KeyEvent event) {
    if (event is KeyRepeatEvent) {
      return TerminalKeyEventType.repeat;
    }
    if (event is KeyUpEvent) {
      return TerminalKeyEventType.release;
    }
    return TerminalKeyEventType.press;
  }

  void _onKeyboardShow() {
    if (_focusNode.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToBottom();
      });
    }
  }

  void _onEditableRect(Rect rect, Rect caretRect) {
    _customTextEditKey.currentState?.setEditableRect(rect, caretRect);
  }

  void _onDelete() {
    _scrollToBottom();
    widget.onUserInput?.call();
    widget.terminal.keyInput(TerminalKey.backspace);
  }

  void _onTextInputAction(TextInputAction action) {
    _scrollToBottom();
    if (action == TextInputAction.done) {
      widget.onUserInput?.call();
      widget.terminal.keyInput(TerminalKey.enter);
    }
  }

  String? _resolveLinkTap(Offset localPosition) =>
      widget.resolveLinkTap!(renderTerminal.getCellOffset(localPosition));

  Future<Object?> _onPasteText(PasteTextIntent intent) async {
    if (widget.onPasteText != null) {
      await widget.onPasteText!();
      return null;
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null) {
      widget.terminal.paste(text);
      _controller.clearSelection();
    }
    return null;
  }

  Future<Object?> _onCopySelectionText(CopySelectionTextIntent intent) async {
    final selection = _controller.selection;
    if (selection == null) {
      return null;
    }
    final text = widget.terminal.buffer.getText(selection);
    await Clipboard.setData(ClipboardData(text: text));
    return null;
  }

  Object? _onSelectAllText(SelectAllTextIntent intent) {
    _controller.setSelection(
      widget.terminal.buffer.createAnchor(
        0,
        widget.terminal.buffer.height - widget.terminal.viewHeight,
      ),
      widget.terminal.buffer.createAnchor(
        widget.terminal.viewWidth,
        widget.terminal.buffer.height - 1,
      ),
      mode: SelectionMode.line,
    );
    return null;
  }

  void _scrollToBottom() {
    final position = _scrollableKey.currentState?.position;
    if (position != null) {
      position.jumpTo(position.maxScrollExtent);
    }
  }
}

class _TerminalView extends LeafRenderObjectWidget {
  const _TerminalView({
    super.key,
    required this.terminal,
    required this.controller,
    required this.offset,
    required this.alignToTrailingEdges,
    required this.autoResize,
    required this.resizeTerminalToViewport,
    required this.notifyPixelSizeChanges,
    required this.resizeBottomInset,
    required this.liveOutputAutoScroll,
    this.liveOutputAutoScrollListenable,
    required this.textStyle,
    required this.textScaler,
    required this.theme,
    required this.inlineUnderlines,
    required this.focusNode,
    this.inlineUnderlinesListenable,
    this.searchHits,
    this.bottomScrollClearance = 0,
    this.onEditableRect,
    this.composingText,
    this.selectionRegistrar,
    this.glyphTexturePixelRatio,
    this.notesFrames = false,
  });

  final Terminal terminal;

  final TerminalController controller;

  final ViewportOffset offset;

  final bool alignToTrailingEdges;

  final bool autoResize;

  final bool resizeTerminalToViewport;

  final bool notifyPixelSizeChanges;

  final double resizeBottomInset;

  final bool liveOutputAutoScroll;

  final ValueListenable<bool>? liveOutputAutoScrollListenable;

  final TerminalStyle textStyle;

  final TextScaler textScaler;

  final TerminalTheme theme;

  final List<TerminalTextUnderline> inlineUnderlines;

  final ValueListenable<List<TerminalTextUnderline>>?
  inlineUnderlinesListenable;

  final TerminalSearchHitSource? searchHits;

  final double bottomScrollClearance;

  final FocusNode focusNode;

  final EditableRectCallback? onEditableRect;

  final String? composingText;

  final SelectionRegistrar? selectionRegistrar;

  final double? glyphTexturePixelRatio;

  final bool notesFrames;

  @override
  MonkeyRenderTerminal createRenderObject(BuildContext context) {
    return MonkeyRenderTerminal(
      terminal: terminal,
      controller: controller,
      offset: offset,
      alignToTrailingEdges: alignToTrailingEdges,
      autoResize: autoResize,
      resizeTerminalToViewport: resizeTerminalToViewport,
      notifyPixelSizeChanges: notifyPixelSizeChanges,
      resizeBottomInset: resizeBottomInset,
      liveOutputAutoScroll: liveOutputAutoScroll,
      liveOutputAutoScrollListenable: liveOutputAutoScrollListenable,
      textStyle: textStyle,
      textScaler: textScaler,
      theme: theme,
      inlineUnderlines: inlineUnderlines,
      inlineUnderlinesListenable: inlineUnderlinesListenable,
      searchHits: searchHits,
      bottomScrollClearance: bottomScrollClearance,
      focusNode: focusNode,
      onEditableRect: onEditableRect,
      composingText: composingText,
      selectionRegistrar: selectionRegistrar,
      notesFrames: notesFrames,
    )..glyphTexturePixelRatio = glyphTexturePixelRatio;
  }

  @override
  void updateRenderObject(
    BuildContext context,
    MonkeyRenderTerminal renderObject,
  ) {
    renderObject
      ..terminal = terminal
      ..controller = controller
      ..offset = offset
      ..alignToTrailingEdges = alignToTrailingEdges
      ..autoResize = autoResize
      ..resizeTerminalToViewport = resizeTerminalToViewport
      ..notifyPixelSizeChanges = notifyPixelSizeChanges
      ..resizeBottomInset = resizeBottomInset
      ..liveOutputAutoScroll = liveOutputAutoScroll
      ..liveOutputAutoScrollListenable = liveOutputAutoScrollListenable
      ..textStyle = textStyle
      ..textScaler = textScaler
      ..theme = theme
      ..inlineUnderlines = inlineUnderlines
      ..inlineUnderlinesListenable = inlineUnderlinesListenable
      ..searchHits = searchHits
      ..bottomScrollClearance = bottomScrollClearance
      ..focusNode = focusNode
      ..onEditableRect = onEditableRect
      ..composingText = composingText
      ..selectionRegistrar = selectionRegistrar
      ..glyphTexturePixelRatio = glyphTexturePixelRatio
      ..notesFrames = notesFrames;
  }
}

class MonkeyTerminalPainter extends TerminalPainter
    implements TerminalGlyphSource {
  MonkeyTerminalPainter({
    required super.theme,
    required super.textStyle,
    required super.textScaler,
  });

  final _rectPaint = Paint();
  final _underlinePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.butt
    ..isAntiAlias = true;
  final _searchHitOutlinePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2;
  final _paragraphCache = ParagraphCache(10240);
  // Paragraphs for multi-cell foreground runs (see `_paintLineForegroundsInto`),
  // keyed by run text + resolved style. Kept separate from the per-cell
  // `_paragraphCache` so the two key spaces can never collide.
  final _runParagraphCache = ParagraphCache(4096);
  static const _maxCachedRunLength = 64;
  final _inlineUnderlineParagraphCache = ParagraphCache(1024);
  final _cursorCellData = CellData.empty();
  // Scratch cell and code-unit buffer for the per-row passes. They never nest,
  // so one of each is enough.
  final _scratchCellData = CellData.empty();
  final _runCharCodes = <int>[];
  final _runTextStyleCache =
      <(Color, bool, bool, bool, bool, Color?), TextStyle>{};
  static const _maxRunTextStyleCacheEntries = 512;

  // Two-frame deferred `Picture.dispose()` queue shared across painter
  // instances so evicted or cleared pictures are deterministically reclaimed
  // once the in-flight frame finishes rasterizing (without risking a
  // use-after-free in Skia/Impeller).
  static final List<Picture> _pendingPictureDisposals = <Picture>[];
  static final List<Picture> _deferredPictureDisposals = <Picture>[];
  static bool _pictureDisposalScheduled = false;

  static SchedulerBinding? _schedulerBindingOrNull() {
    try {
      return SchedulerBinding.instance;
    } on Object {
      return null;
    }
  }

  static void _deferPictureDisposal(Picture picture) {
    final binding = _schedulerBindingOrNull();
    if (binding == null) {
      return;
    }
    _pendingPictureDisposals.add(picture);
    _ensurePictureDisposalScheduled(binding);
  }

  static void _deferPicturesDisposal(Iterable<Picture> pictures) {
    final binding = _schedulerBindingOrNull();
    if (binding == null) {
      return;
    }
    var added = false;
    for (final picture in pictures) {
      _pendingPictureDisposals.add(picture);
      added = true;
    }
    if (added) {
      _ensurePictureDisposalScheduled(binding);
    }
  }

  static void _ensurePictureDisposalScheduled(SchedulerBinding binding) {
    if (_pictureDisposalScheduled) {
      return;
    }
    _pictureDisposalScheduled = true;
    binding.addPostFrameCallback(_drainDeferredPictureDisposals);
  }

  static void _drainDeferredPictureDisposals(Duration _) {
    _pictureDisposalScheduled = false;
    for (final picture in _deferredPictureDisposals) {
      picture.dispose();
    }
    _deferredPictureDisposals.clear();
    if (_pendingPictureDisposals.isNotEmpty) {
      _deferredPictureDisposals.addAll(_pendingPictureDisposals);
      _pendingPictureDisposals.clear();
      final binding = _schedulerBindingOrNull();
      if (binding != null) {
        _ensurePictureDisposalScheduled(binding);
      }
    }
  }

  /// Number of pictures currently awaiting deferred disposal.
  @visibleForTesting
  static int get pendingDeferredPictureDisposalCount =>
      _pendingPictureDisposals.length + _deferredPictureDisposals.length;

  // OpenType features that turn adjacent glyphs into a single ligature or a
  // context-dependent alternate. A batched run concatenates several cells into
  // one paragraph, so these must stay disabled: the per-cell path can never
  // form a ligature (each cell is shaped alone), and letting one appear here
  // would both change the terminal's look and collapse two grid cells into one
  // glyph, drifting the rest of the run off the monospace grid.
  static const _ligatureDisablingFeatures = <FontFeature>[
    FontFeature.disable('liga'),
    FontFeature.disable('clig'),
    FontFeature.disable('calt'),
    FontFeature.disable('dlig'),
    FontFeature.disable('hlig'),
    FontFeature.disable('rlig'),
  ];

  // Cache of recorded per-line glyph pictures, keyed by a hash of the line's
  // cell content. Painting a full screen of text draws one paragraph per
  // non-blank cell; recording that once per distinct line and replaying it as a
  // single `drawPicture` turns the hot foreground pass into one draw call per
  // *unchanged* line — which is every line on a scroll frame, and the static
  // majority of a streaming TUI screen. Invalidated wholesale whenever the font,
  // theme or text scale changes (the same triggers that clear the paragraph
  // cache), since those change how a given cell content renders.
  final _foregroundPictureCache = <int, Picture>{};
  static const _maxForegroundPictureCacheEntries = 2048;

  // Per-line cached background runs keyed weakly by BufferLine identity and
  // validated against `(line.revision, _cacheGeneration)` in O(1), avoiding
  // per-cell scanning and color resolution on static/unchanged colored rows.
  final _backgroundRunsCache =
      Expando<
        ({
          int revision,
          int generation,
          bool skipBase,
          List<({double left, double width, Color color})> runs,
        })
      >();
  int _cacheGeneration = 0;

  /// Number of foreground style-run paragraphs currently cached. A coalesced
  /// line of N same-style cells caches a single N-glyph run paragraph here (not
  /// N per-cell paragraphs), so tests can assert that batching actually occurs.
  @visibleForTesting
  int get runParagraphCacheLength => _runParagraphCache.length;

  /// Number of per-line foreground pictures currently cached, one per distinct
  /// line content painted.
  @visibleForTesting
  int get foregroundPictureCacheLength => _foregroundPictureCache.length;

  @override
  set textStyle(TerminalStyle value) {
    if (value == textStyle) {
      return;
    }
    super.textStyle = value;
    _clearCaches();
  }

  @override
  set textScaler(TextScaler value) {
    if (value == textScaler) {
      return;
    }
    super.textScaler = value;
    _clearCaches();
  }

  @override
  set theme(TerminalTheme value) {
    if (_terminalThemesEqual(value, theme)) {
      return;
    }
    super.theme = value;
    _clearCaches();
  }

  @override
  void clearFontCache() {
    super.clearFontCache();
    _clearCaches();
  }

  void _clearCaches() {
    _cacheGeneration++;
    _paragraphCache.clear();
    _inlineUnderlineParagraphCache.clear();
    _runParagraphCache.clear();
    _runTextStyleCache.clear();
    if (_foregroundPictureCache.isNotEmpty) {
      _deferPicturesDisposal(_foregroundPictureCache.values);
      _foregroundPictureCache.clear();
    }
    _backgroundPaintColorCache.clear();
    _cellForegroundColorCache.clear();
    glyphTexture?.reset();
  }

  /// What rows of text are drawn from where possible, or null to draw every
  /// row on its own.
  TerminalGlyphTexture? glyphTexture;

  @override
  bool isRectPaintedBlockElement(int charCode) =>
      _isRectPaintedBlockElement(charCode);

  @override
  Paragraph? layOutGlyph(
    int charCode, {
    required bool bold,
    required bool italic,
  }) {
    const color = Color(0xFFFFFFFF);
    final inRun = _isBatchableForegroundCodePoint(charCode);
    final style = inRun
        ? _resolveRunTextStyle(
            color: color,
            bold: bold,
            italic: italic,
            overline: false,
            strikethrough: false,
            decorationColor: null,
          )
        : textStyle.toTextStyle(color: color, bold: bold, italic: italic);
    final builder = ParagraphBuilder(style.getParagraphStyle())
      ..pushStyle(style.getTextStyle(textScaler: textScaler))
      ..addText(String.fromCharCode(charCode));
    final paragraph = builder.build()
      ..layout(const ParagraphConstraints(width: double.infinity));
    if (inRun && (paragraph.maxIntrinsicWidth - cellSize.width).abs() > 0.001) {
      paragraph.dispose();
      return null;
    }
    return paragraph;
  }

  // Memoised results of the WCAG contrast resolvers below. Backgrounds are
  // painted outside the picture cache, so without these every coloured cell
  // on every frame would redo the luminance math (several `pow` calls per
  // contrast check, dozens on the low-contrast path). Both are pure functions
  // of the cell colours and flags once the theme is fixed, so they are cleared
  // with the other caches. Bounded so a program cycling through true-colour
  // gradients cannot grow them without limit.
  final _backgroundPaintColorCache = <int, Color>{};
  final _cellForegroundColorCache = <int, Color>{};
  static const _maxColorCacheEntries = 4096;

  /// Number of contrast resolutions that missed the memo caches.
  @visibleForTesting
  int readableColorResolutions = 0;

  Color _memoisedColor(
    Map<int, Color> cache,
    int key,
    Color Function() resolve,
  ) {
    final cached = cache[key];
    if (cached != null) {
      return cached;
    }
    if (cache.length >= _maxColorCacheEntries) {
      cache.remove(cache.keys.first);
    }
    readableColorResolutions++;
    return cache[key] = resolve();
  }

  @override
  void dispose() {
    _clearCaches();
    glyphTexture?.dispose();
    super.dispose();
  }

  void paintReadableCursor(
    Canvas canvas,
    Offset offset,
    CellData cellData, {
    required TerminalCursorType cursorType,
    required bool hasFocus,
  }) {
    paintCursor(canvas, offset, cursorType: cursorType, hasFocus: hasFocus);

    if (!hasFocus || cursorType != TerminalCursorType.block) {
      return;
    }

    final charCode = cellData.content & CellContent.codepointMask;
    if (charCode == 0) {
      return;
    }

    _cursorCellData
      ..foreground = _encodeRgbCellColor(
        _resolveCursorForegroundColor(cellData),
      )
      ..background = _encodeRgbCellColor(theme.cursor)
      ..flags = cellData.flags & ~CellFlags.inverse & ~CellFlags.faint
      ..content = cellData.content
      ..graphemeExtras = cellData.graphemeExtras;

    canvas
      ..save()
      ..clipRect(offset & cellSize);
    paintCellForeground(canvas, offset, _cursorCellData);
    canvas.restore();
  }

  Color _resolveCursorForegroundColor(CellData cellData) {
    final cellFlags = cellData.flags;
    final inverse = cellFlags & CellFlags.inverse != 0;
    final cellBackground = inverse
        ? resolveForegroundColor(cellData.foreground)
        : resolveBackgroundColor(cellData.background);

    return resolveMonkeyTerminalCursorForegroundColor(
      cursor: theme.cursor,
      background: theme.background,
      foreground: theme.foreground,
      cellBackground: cellBackground,
    );
  }

  /// Paints a search hit over cells `[startColumn, endColumn)` of [line]: an
  /// opaque hit background with the glyphs redrawn in the hit foreground, so
  /// the text stays readable whatever its own colours. The current hit also
  /// gets an outline, so it differs from the others by shape as well as
  /// colour.
  void paintSearchHit(
    Canvas canvas,
    Offset offset,
    BufferLine line,
    int startColumn,
    int endColumn, {
    required bool isCurrent,
  }) {
    final cellWidth = cellSize.width;
    final background = isCurrent
        ? theme.searchHitBackgroundCurrent
        : theme.searchHitBackground;
    final rect = Rect.fromLTWH(
      offset.dx + startColumn * cellWidth,
      offset.dy,
      (endColumn - startColumn) * cellWidth,
      cellSize.height,
    );
    canvas.drawRect(rect, _rectPaint..color = background);

    final cellData = _scratchCellData;
    final foreground = _encodeRgbCellColor(theme.searchHitForeground);
    final encodedBackground = _encodeRgbCellColor(background);
    for (var i = startColumn; i < endColumn && i < line.length; i++) {
      line.getCellData(i, cellData);
      cellData
        ..foreground = foreground
        ..background = encodedBackground
        ..flags = cellData.flags & ~CellFlags.inverse & ~CellFlags.faint;
      paintCellForeground(canvas, offset.translate(i * cellWidth, 0), cellData);
      if (cellData.content >> CellContent.widthShift == 2) {
        i++;
      }
    }

    if (isCurrent) {
      canvas.drawRect(
        rect.deflate(1),
        _searchHitOutlinePaint..color = theme.searchHitForeground,
      );
    }
  }

  void paintLineInlineUnderlines(
    Canvas canvas,
    Offset offset,
    BufferLine line,
    List<TerminalTextUnderline> inlineUnderlines,
  ) {
    final lineLength = line.length;
    if (lineLength == 0 || inlineUnderlines.isEmpty) {
      return;
    }
    final cellWidth = cellSize.width;
    final cellHeight = cellSize.height;
    if (!cellWidth.isFinite ||
        !cellHeight.isFinite ||
        !offset.dx.isFinite ||
        !offset.dy.isFinite ||
        cellWidth <= 0 ||
        cellHeight <= 0) {
      return;
    }

    final thickness = (cellHeight * 0.07).clamp(1.0, 2.5);
    final baseY = offset.dy + cellHeight - thickness;
    final paint = _underlinePaint..strokeWidth = thickness;
    final cellData = _scratchCellData;

    for (final underline in inlineUnderlines) {
      if (underline.endColumn < 0 || underline.startColumn >= lineLength) {
        continue;
      }
      final start = underline.startColumn.clamp(0, lineLength - 1);
      final end = underline.endColumn.clamp(0, lineLength - 1);
      if (start > end) {
        continue;
      }

      var runStart = -1;
      var runEnd = 0;
      Color? runColor;

      void flushRun() {
        final color = runColor;
        if (color == null || runStart < 0 || runEnd <= runStart) {
          return;
        }
        paint.color = color;
        canvas.drawLine(
          Offset(offset.dx + runStart * cellWidth, baseY),
          Offset(offset.dx + runEnd * cellWidth, baseY),
          paint,
        );
        runStart = -1;
        runColor = null;
      }

      for (var i = start; i <= end; i++) {
        line.getCellData(i, cellData);
        final charWidth = cellData.content >> CellContent.widthShift;
        final charCode = cellData.content & CellContent.codepointMask;
        final widthScale = charWidth == 2 ? 2 : 1;
        if (charCode == 0) {
          flushRun();
        } else {
          final color = resolveMonkeyTerminalCellForegroundColor(cellData);
          if (runColor == color && runEnd == i) {
            runEnd = i + widthScale;
          } else {
            flushRun();
            runStart = i;
            runEnd = i + widthScale;
            runColor = color;
          }
        }
        if (charWidth == 2) {
          i++;
        }
      }
      flushRun();
    }
  }

  @override
  void paintLine(Canvas canvas, Offset offset, BufferLine line) {
    paintLineBackgrounds(canvas, offset, line);
    paintLineForegrounds(canvas, offset, line);
    paintLineCellUnderlines(canvas, offset, line);
  }

  /// Paints only the backgrounds (line fill, trailing run, and each cell's own
  /// background color) for [line].
  ///
  /// Backgrounds for every visible line are painted before any glyphs so that a
  /// following line's opaque background can never overdraw the previous line's
  /// descenders. Glyph ink for letters such as "g"/"y"/"p" can extend a pixel
  /// or two below the cell box, and the old single per-line pass clipped it
  /// behind the next row's background.
  void paintLineBackgrounds(Canvas canvas, Offset offset, BufferLine line) {
    final length = line.length;
    if (length == 0) {
      return;
    }
    if (!line.hasNonDefaultBackground) {
      paintLineBackground(canvas, offset, line);
      return;
    }

    final revision = line.revision;
    final generation = _cacheGeneration;
    var cached = _backgroundRunsCache[line];
    if (cached == null ||
        cached.revision != revision ||
        cached.generation != generation) {
      final cellData = _scratchCellData;
      final cellWidth = cellSize.width;
      final runs = <({double left, double width, Color color})>[];
      var runStart = -1;
      var runEnd = 0;
      Color? runColor;

      void flushRun() {
        final color = runColor;
        if (color == null || runStart < 0) {
          return;
        }
        runs.add((
          left: runStart * cellWidth,
          width: (runEnd - runStart) * cellWidth + (runEnd < length ? 1 : 0),
          color: color,
        ));
        runStart = -1;
        runColor = null;
      }

      for (var i = 0; i < length; i++) {
        line.getCellData(i, cellData);
        final charWidth = cellData.content >> CellContent.widthShift;
        final widthScale = charWidth == 2 ? 2 : 1;
        final colorType = _cellBackgroundColorType(cellData);
        if (cellData.flags & CellFlags.inverse == 0 &&
            colorType == CellColor.normal) {
          flushRun();
        } else {
          final charCode = cellData.content & CellContent.codepointMask;
          final color = _resolveCellBackgroundPaintColor(
            cellData,
            toneNeutralBackgrounds: !_isRectPaintedBlockElement(charCode),
          );
          if (runColor == color && runEnd == i) {
            runEnd = i + widthScale;
          } else {
            flushRun();
            runStart = i;
            runEnd = i + widthScale;
            runColor = color;
          }
        }
        if (charWidth == 2) {
          i++;
        }
      }
      flushRun();
      final skipBase =
          runs.length == 1 && runs[0].left == 0 && runEnd >= length;
      cached = (
        revision: revision,
        generation: generation,
        skipBase: skipBase,
        runs: runs,
      );
      _backgroundRunsCache[line] = cached;
    }

    if (!cached.skipBase) {
      paintLineBackground(canvas, offset, line);
    }
    final runs = cached.runs;
    if (runs.isEmpty) {
      return;
    }
    final paint = _rectPaint;
    final dy = offset.dy;
    final dx = offset.dx;
    final cellHeight = cellSize.height;
    for (var i = 0; i < runs.length; i++) {
      final run = runs[i];
      paint.color = run.color;
      canvas.drawRect(
        Rect.fromLTWH(dx + run.left, dy, run.width, cellHeight),
        paint,
      );
    }
  }

  /// Paints only the glyphs for [line], in a pass run after every visible
  /// line's background so descenders that extend past the cell box are not
  /// clipped by the next row's background.
  void paintLineForegrounds(Canvas canvas, Offset offset, BufferLine line) {
    final hash = _lineForegroundHash(line);
    Picture? picture;
    if (_foregroundPictureCache.length <
        ((_maxForegroundPictureCacheEntries * 3) >> 2)) {
      picture = _foregroundPictureCache[hash];
      if (picture == null) {
        final recorder = PictureRecorder();
        _paintLineForegroundsInto(Canvas(recorder), line);
        picture = recorder.endRecording();
        _foregroundPictureCache[hash] = picture;
      }
    } else {
      // remove+reinsert keeps the map in least-recently-used order (oldest first).
      picture = _foregroundPictureCache.remove(hash);
      if (picture == null) {
        final recorder = PictureRecorder();
        _paintLineForegroundsInto(Canvas(recorder), line);
        picture = recorder.endRecording();
      }
      _foregroundPictureCache[hash] = picture;
      if (_foregroundPictureCache.length > _maxForegroundPictureCacheEntries) {
        final evicted = _foregroundPictureCache.remove(
          _foregroundPictureCache.keys.first,
        );
        if (evicted != null) {
          _deferPictureDisposal(evicted);
        }
      }
    }
    canvas
      ..save()
      ..translate(offset.dx, offset.dy)
      ..drawPicture(picture)
      ..restore();
  }

  /// Draws [line]'s glyphs at the origin (each cell at `x = column * cellWidth`),
  /// for recording into a cached [Picture]. See [paintLineForegrounds].
  ///
  /// Consecutive width-1 text cells that share a foreground style are coalesced
  /// into a single paragraph and drawn with one `drawParagraph` (a "style run"),
  /// cutting draw-call overhead on dense, freshly rendered lines — the ones that
  /// miss the per-line picture cache during high-throughput output. Runs break
  /// on any style change and at cells that are positioned or painted specially,
  /// which fall back to the per-cell [paintCellForeground] so their exact
  /// placement and special drawing are preserved: Kitty placeholders, block
  /// elements, wide (2-cell) and zero-width (combining-mark) glyphs, concealed
  /// cells, undrawn blank cells, and any code point that is not
  /// [_isBatchableForegroundCodePoint] (complex/joining scripts and glyphs that
  /// may fall back to a non-monospace font, which would shape or advance
  /// differently once concatenated into one paragraph).
  void _paintLineForegroundsInto(Canvas canvas, BufferLine line) {
    final cellData = _scratchCellData;
    final cellWidth = cellSize.width;
    final length = line.length;

    // Accumulated style run: a maximal sequence of consecutive width-1 text
    // cells sharing one foreground style, starting at column [runStartColumn].
    var runStartColumn = -1;
    final runCharCodes = _runCharCodes..clear();
    var runColor = const Color(0x00000000);
    var runBold = false;
    var runItalic = false;
    var runOverline = false;
    var runStrikethrough = false;
    Color? runDecorationColor;

    void flushRun() {
      if (runStartColumn < 0) {
        return;
      }
      _flushForegroundRun(
        canvas,
        Offset(runStartColumn * cellWidth, 0),
        runCharCodes,
        color: runColor,
        bold: runBold,
        italic: runItalic,
        overline: runOverline,
        strikethrough: runStrikethrough,
        decorationColor: runDecorationColor,
      );
      runStartColumn = -1;
      runCharCodes.clear();
    }

    for (var i = 0; i < length; i++) {
      line.getCellData(i, cellData);
      final content = cellData.content;
      final charWidth = content >> CellContent.widthShift;
      final charCode = content & CellContent.codepointMask;
      final flags = cellData.flags;

      final overline = flags & CellFlags.overline != 0;
      final strikethrough = flags & CellFlags.strikethrough != 0;
      // Cells that draw nothing in the foreground pass: an empty cell, a Kitty
      // graphics placeholder, a concealed (SGR 8) cell, or a plain space (no
      // mark joined to it) whose background/underline are handled by the other
      // passes. Each ends the run but is otherwise skipped, matching
      // [paintCellForeground]'s early returns.
      final drawsNothing =
          charCode == 0 ||
          charCode == kittyGraphicsPlaceholderCodePoint ||
          flags & CellFlags.invisible != 0 ||
          (charCode == 0x20 &&
              content & CellContent.graphemeFlag == 0 &&
              !overline &&
              !strikethrough);
      // Cells that must be drawn individually at their exact column: block
      // elements (painted as rectangles), wide (2-cell) glyphs and grapheme
      // clusters (a glyph with marks, joiners or selectors after it) — which
      // shape and advance with their neighbours inside one paragraph — and code
      // points that are not safe to concatenate (complex/joining scripts,
      // non-monospace fallbacks). These break the run and defer to the
      // per-cell path, preserving the pre-batching output.
      final drawIndividually =
          charWidth != 1 ||
          content & CellContent.graphemeFlag != 0 ||
          _isRectPaintedBlockElement(charCode) ||
          !_isBatchableForegroundCodePoint(charCode);

      if (drawsNothing) {
        flushRun();
        if (charWidth == 2) {
          i++;
        }
        continue;
      }

      if (drawIndividually) {
        flushRun();
        paintCellForeground(canvas, Offset(i * cellWidth, 0), cellData);
        if (charWidth == 2) {
          i++;
        }
        continue;
      }

      final color = resolveMonkeyTerminalCellForegroundColor(cellData);
      final bold = flags & CellFlags.bold != 0;
      final italic = flags & CellFlags.italic != 0;
      // The decoration color only affects the paragraph when an overline or
      // strikethrough is drawn; keep it null otherwise so cells that differ only
      // in an unused underline color still coalesce.
      final decorationColor = (overline || strikethrough)
          ? (cellData.underlineColor != 0
                ? resolveForegroundColor(cellData.underlineColor)
                : null)
          : null;
      // Flutter will not draw an overline/strikethrough beneath a lone space, so
      // a decorated space is shaped as U+00A0 (same monospace advance) exactly
      // as the per-cell path does.
      final drawCharCode = (overline || strikethrough) && charCode == 0x20
          ? 0xA0
          : charCode;

      final continuesRun =
          runStartColumn >= 0 &&
          color == runColor &&
          bold == runBold &&
          italic == runItalic &&
          overline == runOverline &&
          strikethrough == runStrikethrough &&
          decorationColor == runDecorationColor;
      if (!continuesRun) {
        flushRun();
        runStartColumn = i;
        runColor = color;
        runBold = bold;
        runItalic = italic;
        runOverline = overline;
        runStrikethrough = strikethrough;
        runDecorationColor = decorationColor;
      }
      runCharCodes.add(drawCharCode);
    }
    flushRun();
  }

  TextStyle _resolveRunTextStyle({
    required Color color,
    required bool bold,
    required bool italic,
    required bool overline,
    required bool strikethrough,
    required Color? decorationColor,
  }) {
    final key = (color, bold, italic, overline, strikethrough, decorationColor);
    final cached = _runTextStyleCache[key];
    if (cached != null) {
      return cached;
    }
    if (_runTextStyleCache.length >= _maxRunTextStyleCacheEntries) {
      _runTextStyleCache.remove(_runTextStyleCache.keys.first);
    }
    final resolved = textStyle
        .toTextStyle(
          color: color,
          bold: bold,
          italic: italic,
          // The underline is drawn manually in the underline pass so wavy/
          // dotted/dashed/double styles render and connect across cells.
          overline: overline,
          strikethrough: strikethrough,
          decorationColor: decorationColor,
        )
        .copyWith(fontFeatures: _ligatureDisablingFeatures);
    return _runTextStyleCache[key] = resolved;
  }

  /// Lays out (with caching) and draws one foreground style run: the glyphs in
  /// [charCodes] sharing the given style, at [offset]. Ligatures and contextual
  /// alternates are disabled so the run stays one glyph per cell, aligned to the
  /// monospace grid exactly as the per-cell path renders it.
  void _flushForegroundRun(
    Canvas canvas,
    Offset offset,
    List<int> charCodes, {
    required Color color,
    required bool bold,
    required bool italic,
    required bool overline,
    required bool strikethrough,
    required Color? decorationColor,
  }) {
    if (charCodes.isEmpty) {
      return;
    }
    final text = String.fromCharCodes(charCodes);
    // Long single-frame runs (e.g. unique 80-200 char log lines) rarely repeat
    // verbatim; recording them into the per-line Picture and immediately
    // disposing the ephemeral Paragraph avoids evicting hot short runs from
    // `_runParagraphCache`.
    if (charCodes.length > _maxCachedRunLength) {
      final style = _resolveRunTextStyle(
        color: color,
        bold: bold,
        italic: italic,
        overline: overline,
        strikethrough: strikethrough,
        decorationColor: decorationColor,
      );
      final builder = ParagraphBuilder(style.getParagraphStyle());
      builder.pushStyle(style.getTextStyle(textScaler: textScaler));
      builder.addText(text);
      final paragraph = builder.build()
        ..layout(const ParagraphConstraints(width: double.infinity));
      canvas.drawParagraph(paragraph, offset);
      paragraph.dispose();
      return;
    }
    final cacheKey = (
      text,
      color,
      bold,
      italic,
      overline,
      strikethrough,
      decorationColor,
      textScaler,
    );
    var paragraph = _runParagraphCache.getLayoutFromCache(cacheKey);
    if (paragraph == null) {
      final style = _resolveRunTextStyle(
        color: color,
        bold: bold,
        italic: italic,
        overline: overline,
        strikethrough: strikethrough,
        decorationColor: decorationColor,
      );
      paragraph = _runParagraphCache.performAndCacheLayout(
        text,
        style,
        textScaler,
        cacheKey,
      );
    }
    canvas.drawParagraph(paragraph, offset);
  }

  /// A content hash of [line]'s cells, used to key the foreground picture cache.
  /// Two lines that render identical glyphs produce the same hash, so a scrolled
  /// or unchanged line reuses its recorded picture. Font/theme/scale changes
  /// clear the cache, so they need not enter the hash.
  ///
  /// Folds the raw cell fields (not `CellData.getHash()`, which narrows to ~29
  /// bits) so a single differing field in any cell changes the key — including
  /// `background`, since the readable-foreground resolution tints the glyph
  /// against the cell's background.
  int _lineForegroundHash(BufferLine line) {
    final revision = line.revision;
    if (line.cachedForegroundHashRevision == revision) {
      return line.cachedForegroundHash;
    }
    const mask = 0x3FFFFFFFFFFFFFFF;
    const prime = 0x100000001b3;
    const semanticMask = 3 << 16;
    final length = line.length;
    final data = line.data;
    var hash = (0xcbf29ce484222325 ^ length) & mask;
    for (var i = 0; i < length; i++) {
      final base = i * 5;
      final content = data[base + 3];
      hash = ((hash ^ content) * prime) & mask;
      hash = ((hash ^ data[base]) * prime) & mask;
      hash = ((hash ^ data[base + 1]) * prime) & mask;
      hash = ((hash ^ (data[base + 2] & ~semanticMask)) * prime) & mask;
      hash = ((hash ^ data[base + 4]) * prime) & mask;
      if ((content & CellContent.graphemeFlag) != 0) {
        for (final codePoint in line.getGraphemeExtras(i)) {
          hash = ((hash ^ codePoint) * prime) & mask;
        }
      }
    }
    line.cachedForegroundHash = hash;
    line.cachedForegroundHashRevision = revision;
    return hash;
  }

  /// Draws the styled (SGR) cell underlines for [line] in a pass separate from
  /// the glyphs. Curly/dotted/etc. underlines extend into the descender space
  /// below the cell, so drawing them after every line's opaque background keeps
  /// the next line's background from clipping the wave's lower edge.
  void paintLineCellUnderlines(Canvas canvas, Offset offset, BufferLine line) {
    if (!line.hasUnderline) {
      return;
    }
    final cellData = _scratchCellData;
    final cellWidth = cellSize.width;
    for (var i = 0; i < line.length; i++) {
      line.getCellData(i, cellData);
      final charWidth = cellData.content >> CellContent.widthShift;
      final charCode = cellData.content & CellContent.codepointMask;
      final flags = cellData.flags;
      if (charCode != 0 &&
          flags & CellFlags.invisible == 0 &&
          flags & CellFlags.underline != 0) {
        final styleIndex =
            (flags & CellFlags.underlineStyleMask) >>
            CellFlags.underlineStyleShift;
        final underlineColor = cellData.underlineColor != 0
            ? resolveForegroundColor(cellData.underlineColor)
            : resolveMonkeyTerminalCellForegroundColor(cellData);
        paintTerminalCellUnderline(
          canvas,
          offset.translate(i * cellWidth, 0),
          cellSize,
          styleIndex,
          underlineColor,
        );
      }
      if (charWidth == 2) {
        i++;
      }
    }
  }

  void paintLineBackground(Canvas canvas, Offset offset, BufferLine line) {
    if (line.length == 0) {
      return;
    }

    canvas.drawRect(
      Rect.fromLTWH(
        offset.dx,
        offset.dy,
        line.length * cellSize.width,
        cellSize.height,
      ),
      _rectPaint..color = theme.background,
    );
  }

  @override
  void paintCellBackground(Canvas canvas, Offset offset, CellData cellData) {
    final colorType = _cellBackgroundColorType(cellData);
    if (cellData.flags & CellFlags.inverse == 0 &&
        colorType == CellColor.normal) {
      return;
    }

    final charCode = cellData.content & CellContent.codepointMask;
    final paint = _rectPaint
      ..color = _resolveCellBackgroundPaintColor(
        cellData,
        toneNeutralBackgrounds: !_isRectPaintedBlockElement(charCode),
      );
    final doubleWidth = cellData.content >> CellContent.widthShift == 2;
    final widthScale = doubleWidth ? 2 : 1;
    final size = Size(cellSize.width * widthScale + 1, cellSize.height);
    canvas.drawRect(offset & size, paint);
  }

  void paintCellInlineUnderline(
    Canvas canvas,
    Offset offset,
    CellData cellData,
  ) {
    final charCode = cellData.content & CellContent.codepointMask;
    if (charCode == 0) {
      return;
    }

    final cacheKey = (cellData.paintKey, textScaler);
    var paragraph = _inlineUnderlineParagraphCache.getLayoutFromCache(cacheKey);

    if (paragraph == null) {
      final cellFlags = cellData.flags;
      final style = textStyle
          .toTextStyle(
            color: Colors.transparent,
            bold: cellFlags & CellFlags.bold != 0,
            italic: cellFlags & CellFlags.italic != 0,
            underline: true,
          )
          .copyWith(
            decorationColor: resolveMonkeyTerminalCellForegroundColor(cellData),
          );

      final char = _cellGlyphText(charCode == 0x20 ? 0xA0 : charCode, cellData);

      paragraph = _inlineUnderlineParagraphCache.performAndCacheLayout(
        char,
        style,
        textScaler,
        cacheKey,
      );
    }

    canvas.drawParagraph(paragraph, offset);
  }

  @override
  void paintCellForeground(Canvas canvas, Offset offset, CellData cellData) {
    final charCode = cellData.content & CellContent.codepointMask;
    if (charCode == 0) {
      return;
    }
    // Kitty Unicode-placeholder cells are not real glyphs: they mark where a
    // graphics image is composited over the grid (see
    // `_paintKittyPlaceholderGraphics`). Drawing the placeholder code point as
    // text would show a box that bleeds through the image's transparent edges,
    // so never render it as a glyph.
    if (charCode == kittyGraphicsPlaceholderCodePoint) {
      return;
    }

    final cellFlags = cellData.flags;
    // Conceal (SGR 8): keep the cell content for selection/copy but do not
    // draw the glyph.
    if (cellFlags & CellFlags.invisible != 0) {
      return;
    }
    // A plain space paints no glyph: its background is filled in the background
    // pass and any underline in the underline pass, so shaping and drawing a
    // space paragraph is a wasted per-cell drawParagraph. Overline and
    // strikethrough do need a drawn run across the cell (below, a space is
    // swapped for U+00A0 so the line renders), so only skip when neither is set.
    // A typical terminal screen is mostly blank cells (indentation, padding,
    // gaps between columns), so skipping them is a large cut to the per-frame
    // paint that dominates build-thread time while a full-screen TUI redraws.
    // A space with a mark joined to it is a glyph.
    if (charCode == 0x20 &&
        cellData.graphemeExtras.isEmpty &&
        cellFlags & CellFlags.overline == 0 &&
        cellFlags & CellFlags.strikethrough == 0) {
      return;
    }
    final color = resolveMonkeyTerminalCellForegroundColor(cellData);
    if (cellData.graphemeExtras.isEmpty &&
        _paintBlockElementForeground(
          canvas,
          offset,
          cellData,
          charCode,
          color,
        )) {
      return;
    }

    final cacheKey = (cellData.paintKey, textScaler);
    var paragraph = _paragraphCache.getLayoutFromCache(cacheKey);

    if (paragraph == null) {
      final overline = cellFlags & CellFlags.overline != 0;
      final strikethrough = cellFlags & CellFlags.strikethrough != 0;

      final style = textStyle.toTextStyle(
        color: color,
        bold: cellFlags & CellFlags.bold != 0,
        italic: cellFlags & CellFlags.italic != 0,
        // The underline is drawn manually below so wavy/dotted/dashed/double
        // styles render and connect across cells; Flutter's per-glyph
        // decoration cannot.
        overline: overline,
        strikethrough: strikethrough,
        decorationColor: cellData.underlineColor != 0
            ? resolveForegroundColor(cellData.underlineColor)
            : null,
      );

      final char = _cellGlyphText(
        (overline || strikethrough) && charCode == 0x20 ? 0xA0 : charCode,
        cellData,
      );

      paragraph = _paragraphCache.performAndCacheLayout(
        char,
        requestsEmojiPresentation(cellData.graphemeExtras)
            ? withEmojiPresentation(style)
            : style,
        textScaler,
        cacheKey,
      );
    }

    canvas.drawParagraph(paragraph, offset);
  }

  /// The text a cell draws: [charCode] (its code point, or a stand-in for
  /// it) followed by the rest of the cell's grapheme cluster.
  String _cellGlyphText(int charCode, CellData cellData) {
    final extras = cellData.graphemeExtras;
    if (extras.isEmpty) {
      return String.fromCharCode(charCode);
    }
    return String.fromCharCodes([charCode, ...extras]);
  }

  bool _paintBlockElementForeground(
    Canvas canvas,
    Offset offset,
    CellData cellData,
    int charCode,
    Color color,
  ) {
    final widthScale = cellData.content >> CellContent.widthShift == 2 ? 2 : 1;
    final width = (cellSize.width * widthScale) + 1;
    final height = cellSize.height;
    final halfWidth = width / 2;
    final halfHeight = height / 2;
    final paint = _rectPaint..color = color;

    void drawRect(
      double left,
      double top,
      double rectWidth,
      double rectHeight,
    ) {
      canvas.drawRect(
        Rect.fromLTWH(offset.dx + left, offset.dy + top, rectWidth, rectHeight),
        paint,
      );
    }

    void drawQuadrants({
      bool upperLeft = false,
      bool upperRight = false,
      bool lowerLeft = false,
      bool lowerRight = false,
    }) {
      if (upperLeft) {
        drawRect(0, 0, halfWidth, halfHeight);
      }
      if (upperRight) {
        drawRect(halfWidth, 0, width - halfWidth, halfHeight);
      }
      if (lowerLeft) {
        drawRect(0, halfHeight, halfWidth, height - halfHeight);
      }
      if (lowerRight) {
        drawRect(halfWidth, halfHeight, width - halfWidth, height - halfHeight);
      }
    }

    if (charCode >= 0x2581 && charCode <= 0x2587) {
      final blockHeight = height * (charCode - 0x2580) / 8;
      drawRect(0, height - blockHeight, width, blockHeight);
      return true;
    }
    if (charCode >= 0x2589 && charCode <= 0x258F) {
      final blockWidth = width * (0x2590 - charCode) / 8;
      drawRect(0, 0, blockWidth, height);
      return true;
    }

    switch (charCode) {
      case 0x2580:
        drawRect(0, 0, width, halfHeight);
        return true;
      case 0x2588:
        drawRect(0, 0, width, height);
        return true;
      case 0x2590:
        drawRect(halfWidth, 0, width - halfWidth, height);
        return true;
      case 0x2594:
        drawRect(0, 0, width, height / 8);
        return true;
      case 0x2595:
        drawRect(width * 7 / 8, 0, width / 8, height);
        return true;
      case 0x2596:
        drawQuadrants(lowerLeft: true);
        return true;
      case 0x2597:
        drawQuadrants(lowerRight: true);
        return true;
      case 0x2598:
        drawQuadrants(upperLeft: true);
        return true;
      case 0x2599:
        drawQuadrants(upperLeft: true, lowerLeft: true, lowerRight: true);
        return true;
      case 0x259A:
        drawQuadrants(upperLeft: true, lowerRight: true);
        return true;
      case 0x259B:
        drawQuadrants(upperLeft: true, upperRight: true, lowerLeft: true);
        return true;
      case 0x259C:
        drawQuadrants(upperLeft: true, upperRight: true, lowerRight: true);
        return true;
      case 0x259D:
        drawQuadrants(upperRight: true);
        return true;
      case 0x259E:
        drawQuadrants(upperRight: true, lowerLeft: true);
        return true;
      case 0x259F:
        drawQuadrants(upperRight: true, lowerLeft: true, lowerRight: true);
        return true;
      default:
        return false;
    }
  }

  bool _isRectPaintedBlockElement(int charCode) =>
      (charCode >= 0x2580 && charCode <= 0x2590) ||
      charCode == 0x2594 ||
      charCode == 0x2595 ||
      (charCode >= 0x2596 && charCode <= 0x259F);

  /// Whether [charCode] may be coalesced into a batched foreground style run.
  ///
  /// A run concatenates several cells into a single paragraph, so only code
  /// points that shape identically whether laid out in isolation or in sequence
  /// — and that advance exactly one measured monospace cell — are eligible.
  /// This deliberately excludes:
  /// - cursive-joining and complex scripts (Arabic, Syriac, Indic, …), whose
  ///   glyphs would connect or reorder once concatenated (mandatory
  ///   `init`/`medi`/`fina`/`isol` shaping that [_ligatureDisablingFeatures]
  ///   cannot turn off);
  /// - code points likely to fall back to a proportional or differently-metric
  ///   font, whose advance would drift the rest of the run off the grid;
  /// - Box Drawing (U+2500–U+257F). Many platform `monospace` stacks (notably
  ///   Android) do not ship these glyphs in the primary mono face, so a long
  ///   run of `─`/`│`/rounded corners falls back to another family whose
  ///   advance ≠ the cell width measured from `m`. Concatenating them into one
  ///   paragraph makes the right border of TUI frames (e.g. Codex's startup
  ///   banner) land several cells left or right of the verticals. Per-cell
  ///   painting keeps each glyph anchored to `column * cellWidth`.
  ///
  /// Block Elements at 0x2580+ are handled separately as rectangles. Everything
  /// outside this set is drawn one cell at a time by [paintCellForeground],
  /// exactly as the pre-batching path did, so their placement and shaping are
  /// unchanged.
  static bool _isBatchableForegroundCodePoint(int charCode) {
    // Basic Latin (printable) — the dominant case for high-throughput output
    // such as `tail -f`/`yes`, logs, and source code.
    if (charCode >= 0x20 && charCode <= 0x7E) {
      return true;
    }
    // Latin-1 Supplement (printable), minus the soft hyphen (a zero-width
    // format character). This block holds no combining or cursive-joining code
    // points, so isolated and in-run shaping match; it includes U+00A0, which
    // decorated spaces are substituted with.
    if (charCode >= 0xA0 && charCode <= 0xFF && charCode != 0xAD) {
      return true;
    }
    return false;
  }

  @override
  @visibleForTesting
  Color resolveMonkeyTerminalCellForegroundColor(CellData cellData) {
    final cellFlags = cellData.flags;
    final inverse = cellFlags & CellFlags.inverse != 0;
    final faint = cellFlags & CellFlags.faint != 0;
    final blockElement = _isRectPaintedBlockElement(
      cellData.content & CellContent.codepointMask,
    );
    // Cell colours use 27 bits (24-bit value + 2-bit type), so the pair plus
    // three flag bits packs into a 57-bit key.
    final key =
        (cellData.background << 30) |
        (cellData.foreground << 3) |
        (inverse ? 4 : 0) |
        (faint ? 2 : 0) |
        (blockElement ? 1 : 0);
    return _memoisedColor(
      _cellForegroundColorCache,
      key,
      () => _resolveCellForegroundColor(
        cellData,
        inverse: inverse,
        faint: faint,
        blockElement: blockElement,
      ),
    );
  }

  Color _resolveCellForegroundColor(
    CellData cellData, {
    required bool inverse,
    required bool faint,
    required bool blockElement,
  }) {
    var color = inverse
        ? resolveBackgroundColor(cellData.background)
        : resolveForegroundColor(cellData.foreground);

    if (faint) {
      final background = inverse
          ? resolveForegroundColor(cellData.foreground)
          : resolveBackgroundColor(cellData.background);
      color = resolveMonkeyTerminalFaintForegroundColor(
        foreground: color,
        background: background,
      );
    }
    if (blockElement) {
      return color;
    }

    final background = _cellPaintsBackground(cellData)
        ? _resolveCellBackgroundPaintColor(cellData)
        : theme.background;
    return resolveMonkeyTerminalReadableForegroundColor(
      foreground: color,
      background: background,
      terminalForeground: theme.foreground,
      terminalBackground: theme.background,
    );
  }

  bool _cellPaintsBackground(CellData cellData) =>
      cellData.flags & CellFlags.inverse != 0 ||
      _cellBackgroundColorType(cellData) != CellColor.normal;

  Color _resolveCellBackgroundPaintColor(
    CellData cellData, {
    bool toneNeutralBackgrounds = true,
  }) {
    final inverse = cellData.flags & CellFlags.inverse != 0;
    final key =
        (cellData.background << 29) |
        (cellData.foreground << 2) |
        (inverse ? 2 : 0) |
        (toneNeutralBackgrounds ? 1 : 0);
    return _memoisedColor(
      _backgroundPaintColorCache,
      key,
      () => _resolveCellBackgroundPaintColorUncached(
        cellData,
        inverse: inverse,
        toneNeutralBackgrounds: toneNeutralBackgrounds,
      ),
    );
  }

  Color _resolveCellBackgroundPaintColorUncached(
    CellData cellData, {
    required bool inverse,
    required bool toneNeutralBackgrounds,
  }) {
    final background = inverse
        ? resolveForegroundColor(cellData.foreground)
        : resolveBackgroundColor(cellData.background);
    final foreground = inverse
        ? resolveBackgroundColor(cellData.background)
        : resolveForegroundColor(cellData.foreground);
    return resolveMonkeyTerminalReadableBackgroundColor(
      foreground: foreground,
      background: background,
      terminalBackground: theme.background,
      toneNeutralBackgrounds: !inverse && toneNeutralBackgrounds,
    );
  }
}

int _cellColorType(int cellColor) => cellColor & CellColor.typeMask;

int _cellBackgroundColorType(CellData cellData) =>
    _cellColorType(cellData.background);

/// Where the terminal is on the screen, and how much it is stretched sideways
/// to fill the width that whole cells leave over.
typedef _GlyphOrigin = (Offset, double);

class MonkeyRenderTerminal extends RenderBox
    with RelayoutWhenSystemFontsChangeMixin, Selectable, SelectionRegistrant {
  MonkeyRenderTerminal({
    required Terminal terminal,
    required TerminalController controller,
    required ViewportOffset offset,
    required bool alignToTrailingEdges,
    required bool autoResize,
    required bool resizeTerminalToViewport,
    required bool notifyPixelSizeChanges,
    required double resizeBottomInset,
    required bool liveOutputAutoScroll,
    ValueListenable<bool>? liveOutputAutoScrollListenable,
    required TerminalStyle textStyle,
    required TextScaler textScaler,
    required TerminalTheme theme,
    required List<TerminalTextUnderline> inlineUnderlines,
    required FocusNode focusNode,
    ValueListenable<List<TerminalTextUnderline>>? inlineUnderlinesListenable,
    TerminalSearchHitSource? searchHits,
    double bottomScrollClearance = 0,
    EditableRectCallback? onEditableRect,
    String? composingText,
    SelectionRegistrar? selectionRegistrar,
    this.notesFrames = false,
  }) : _terminal = terminal,
       _lastTerminalBufferRevision = terminal.bufferRevision,
       _controller = controller,
       _offset = offset,
       _alignToTrailingEdges = alignToTrailingEdges,
       _autoResize = autoResize,
       _resizeTerminalToViewport = resizeTerminalToViewport,
       _notifyPixelSizeChanges = notifyPixelSizeChanges,
       _resizeBottomInset = resizeBottomInset,
       _liveOutputAutoScroll = liveOutputAutoScroll,
       _liveOutputAutoScrollListenable = liveOutputAutoScrollListenable,
       _inlineUnderlines = inlineUnderlines,
       _inlineUnderlinesListenable = inlineUnderlinesListenable,
       _searchHits = searchHits,
       _bottomScrollClearance = bottomScrollClearance,
       _focusNode = focusNode,
       _onEditableRect = onEditableRect,
       _composingText = composingText,
       _selectionGeometry = SelectionGeometry(
         status: SelectionStatus.none,
         hasContent: terminal.buffer.lines.length > 0,
       ),
       _painter = MonkeyTerminalPainter(
         theme: theme,
         textStyle: textStyle,
         textScaler: textScaler,
       ) {
    registrar = selectionRegistrar;
    _rebuildInlineUnderlinesByRow();
  }

  Terminal _terminal;
  int _lastTerminalBufferRevision;
  set terminal(Terminal terminal) {
    if (_terminal == terminal) return;
    if (attached) _terminal.removeListener(_onTerminalChange);
    _terminal = terminal;
    _lastTerminalBufferRevision = terminal.bufferRevision;
    _invalidateKittyPlaceholderCache();
    if (attached) _terminal.addListener(_onTerminalChange);
    _syncSelectableSelectionFromController();
    // Layout decides whether to resize it: only then is it known whether the
    // new terminal's grid follows this viewport or belongs to its host.
    _terminalReplaced = true;
    // A size still waiting to be sent was meant for the previous terminal.
    _pendingTerminalResize = null;
    markNeedsLayout();
  }

  bool _terminalReplaced = false;

  TerminalController _controller;
  set controller(TerminalController controller) {
    if (_controller == controller) return;
    if (attached) _controller.removeListener(_onControllerUpdate);
    _controller = controller;
    if (attached) _controller.addListener(_onControllerUpdate);
    _syncSelectableSelectionFromController();
    markNeedsLayout();
  }

  ViewportOffset _offset;
  set offset(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(_onScroll);
    _offset = value;
    if (attached) _offset.addListener(_onScroll);
    markNeedsLayout();
  }

  bool _alignToTrailingEdges;
  set alignToTrailingEdges(bool value) {
    if (value == _alignToTrailingEdges) return;
    _alignToTrailingEdges = value;
    markNeedsLayout();
  }

  bool _autoResize;
  set autoResize(bool value) {
    if (value == _autoResize) return;
    _autoResize = value;
    if (!_autoResize) {
      _cancelPendingTerminalResize();
    }
    markNeedsLayout();
  }

  bool _resizeTerminalToViewport;
  set resizeTerminalToViewport(bool value) {
    if (value == _resizeTerminalToViewport) return;
    _resizeTerminalToViewport = value;
    if (!_resizeTerminalToViewport) {
      _cancelPendingTerminalResize();
    }
    markNeedsLayout();
  }

  bool _notifyPixelSizeChanges;
  set notifyPixelSizeChanges(bool value) {
    if (value == _notifyPixelSizeChanges) return;
    _notifyPixelSizeChanges = value;
    markNeedsLayout();
  }

  double _resizeBottomInset;
  set resizeBottomInset(double value) {
    final nextInset = math.max(0.0, value);
    if (nextInset == _resizeBottomInset) return;
    final previousInset = _resizeBottomInset;
    _resizeBottomInset = nextInset;
    if (previousInset > 0 || _resizeBottomInset > 0) {
      _debounceKeyboardResize();
    }
  }

  /// Whether layout should keep the viewport pinned to the newest output while
  /// the user is already at the bottom.
  bool get liveOutputAutoScroll =>
      _liveOutputAutoScrollListenable?.value ?? _liveOutputAutoScroll;

  bool _liveOutputAutoScroll;
  set liveOutputAutoScroll(bool value) {
    if (value == _liveOutputAutoScroll) {
      return;
    }

    _liveOutputAutoScroll = value;
    if (_liveOutputAutoScrollListenable == null) {
      markNeedsLayout();
    }
  }

  ValueListenable<bool>? _liveOutputAutoScrollListenable;
  set liveOutputAutoScrollListenable(ValueListenable<bool>? value) {
    if (identical(value, _liveOutputAutoScrollListenable)) {
      return;
    }
    final previous = liveOutputAutoScroll;
    if (attached) {
      _liveOutputAutoScrollListenable?.removeListener(
        _onLiveOutputAutoScrollChanged,
      );
    }
    _liveOutputAutoScrollListenable = value;
    if (attached) {
      _liveOutputAutoScrollListenable?.addListener(
        _onLiveOutputAutoScrollChanged,
      );
    }
    if (liveOutputAutoScroll != previous) {
      markNeedsLayout();
    }
  }

  void _onLiveOutputAutoScrollChanged() => markNeedsLayout();

  bool _immediateResizeRequested = false;

  set textStyle(TerminalStyle value) {
    if (value == _painter.textStyle) return;
    _painter.textStyle = value;
    _immediateResizeRequested = true;
    _cancelViewportResizeThrottle();
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (value == _painter.textScaler) return;
    _painter.textScaler = value;
    _immediateResizeRequested = true;
    _cancelViewportResizeThrottle();
    markNeedsLayout();
  }

  set theme(TerminalTheme value) {
    if (_terminalThemesEqual(value, _painter.theme)) return;
    _painter.theme = value;
    markNeedsPaint();
  }

  /// The texture that text is drawn from, if any.
  @visibleForTesting
  TerminalGlyphTexture? get glyphTexture => _painter.glyphTexture;

  /// The physical pixels per logical one to draw text from a texture of glyphs
  /// for, or null to draw every row of text on its own.
  set glyphTexturePixelRatio(double? value) {
    final texture = _painter.glyphTexture;
    if (value == texture?.pixelRatio) return;
    texture?.dispose();
    _painter.glyphTexture = value == null
        ? null
        : TerminalGlyphTexture(_painter, value, markNeedsPaint);
    markNeedsPaint();
  }

  /// Whether the diagnostics log gets the times of this terminal's frames.
  bool notesFrames;

  // The place on the screen that the texture's glyphs were last drawn for, and
  // the one seen in the last frame.
  _GlyphOrigin? _glyphOrigin;
  _GlyphOrigin? _seenOrigin;
  bool _isWatchingGlyphOrigin = false;

  /// Null under any other scale, or a rotation.
  _GlyphOrigin? _originOnScreen() {
    final storage = getTransformTo(null).storage;
    final stretch = storage[0];
    storage[0] = 1;
    final at = MatrixUtils.getAsTranslation(Matrix4.fromFloat64List(storage));
    return at == null || stretch < 1 || stretch > 1.05 ? null : (at, stretch);
  }

  /// Repaints once the terminal has come to rest elsewhere on the screen, such
  /// as after a page transition. Its layer moves without a repaint, which
  /// leaves the glyphs between the physical pixels.
  void _watchGlyphOrigin() {
    if (_isWatchingGlyphOrigin) return;
    _isWatchingGlyphOrigin = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _isWatchingGlyphOrigin = false;
      if (!attached || _painter.glyphTexture == null) return;
      final origin = _originOnScreen();
      if (origin != _glyphOrigin) {
        if (origin == _seenOrigin) {
          markNeedsPaint();
        } else {
          SchedulerBinding.instance.scheduleFrame();
        }
      }
      _seenOrigin = origin;
      _watchGlyphOrigin();
    });
  }

  /// The texture to draw this frame's text from, if there is one and nothing
  /// scales it.
  TerminalGlyphTexture? _beginGlyphs(Canvas canvas, Offset offset) {
    final texture = _painter.glyphTexture;
    if (texture == null) return null;
    _watchGlyphOrigin();
    final origin = _glyphOrigin = _originOnScreen();
    final (at, stretch) = origin ?? (Offset.zero, 1.0);
    texture.beginFrame(canvas, offset, at, stretch);
    return origin == null ? null : texture;
  }

  List<TerminalTextUnderline> _inlineUnderlines;
  set inlineUnderlines(List<TerminalTextUnderline> value) {
    if (listEquals(value, _inlineUnderlines)) return;
    _inlineUnderlines = value;
    if (_inlineUnderlinesListenable == null) {
      _rebuildInlineUnderlinesByRow();
      markNeedsPaint();
    }
  }

  ValueListenable<List<TerminalTextUnderline>>? _inlineUnderlinesListenable;
  set inlineUnderlinesListenable(
    ValueListenable<List<TerminalTextUnderline>>? value,
  ) {
    if (identical(value, _inlineUnderlinesListenable)) return;
    if (attached) {
      _inlineUnderlinesListenable?.removeListener(_onInlineUnderlinesChanged);
    }
    _inlineUnderlinesListenable = value;
    if (attached) {
      _inlineUnderlinesListenable?.addListener(_onInlineUnderlinesChanged);
    }
    _rebuildInlineUnderlinesByRow();
    markNeedsPaint();
  }

  Map<int, List<TerminalTextUnderline>> _inlineUnderlinesByRow =
      const <int, List<TerminalTextUnderline>>{};

  void _onInlineUnderlinesChanged() {
    _rebuildInlineUnderlinesByRow();
    markNeedsPaint();
  }

  void _rebuildInlineUnderlinesByRow() {
    final underlines = _inlineUnderlinesListenable?.value ?? _inlineUnderlines;
    if (underlines.isEmpty) {
      _inlineUnderlinesByRow = const <int, List<TerminalTextUnderline>>{};
      return;
    }
    final grouped = <int, List<TerminalTextUnderline>>{};
    for (final underline in underlines) {
      (grouped[underline.row] ??= <TerminalTextUnderline>[]).add(underline);
    }
    _inlineUnderlinesByRow = grouped;
  }

  TerminalSearchHitSource? _searchHits;
  set searchHits(TerminalSearchHitSource? value) {
    if (identical(value, _searchHits)) return;
    if (attached) _searchHits?.removeListener(_onSearchHitsChanged);
    _searchHits = value;
    if (attached) _searchHits?.addListener(_onSearchHitsChanged);
    markNeedsPaint();
  }

  void _onSearchHitsChanged() => markNeedsPaint();

  double _bottomScrollClearance;
  set bottomScrollClearance(double value) {
    if (value == _bottomScrollClearance) return;
    _bottomScrollClearance = value;
    markNeedsLayout();
  }

  FocusNode _focusNode;
  set focusNode(FocusNode value) {
    if (value == _focusNode) return;
    if (attached) _focusNode.removeListener(_onFocusChange);
    _focusNode = value;
    if (attached) _focusNode.addListener(_onFocusChange);
    markNeedsPaint();
  }

  EditableRectCallback? _onEditableRect;
  set onEditableRect(EditableRectCallback? value) {
    if (value == _onEditableRect) return;
    _onEditableRect = value;
    _forgetEditableRect();
    markNeedsLayout();
  }

  String? _composingText;
  set composingText(String? value) {
    if (value == _composingText) return;
    _composingText = value;
    markNeedsPaint();
  }

  set selectionRegistrar(SelectionRegistrar? value) {
    registrar = value;
  }

  TerminalSize? _viewportSize;

  TerminalSize? get viewportSize => _viewportSize;

  ({int width, int height})? _viewportPixelSize;

  ({int width, int height})? get viewportPixelSize => _viewportPixelSize;

  ({int width, int height})? get viewportCellPixelSize {
    final cellSize = _painter.cellSize;
    final width = cellSize.width.floor();
    final height = cellSize.height.floor();
    if (width <= 0 || height <= 0) {
      return null;
    }
    return (width: width, height: height);
  }

  Timer? _keyboardResizeDebounceTimer;

  bool _isDebouncingKeyboardResize = false;

  Timer? _viewportResizeThrottleTimer;
  Duration? _lastViewportResizeFrameStamp;

  ({
    TerminalSize viewportSize,
    ({int width, int height}) pixelSize,
    bool resizeTerminal,
  })?
  _pendingTerminalResize;

  final MonkeyTerminalPainter _painter;
  final _imagePaint = Paint()..filterQuality = FilterQuality.medium;

  final Set<int> _visibleGraphicsImageIds = <int>{};
  bool _hasPaintedGraphicsVisibility = false;

  Set<int>? get _paintedVisibleGraphicsImageIds =>
      _hasPaintedGraphicsVisibility ? _visibleGraphicsImageIds : null;

  var _stickToBottom = true;

  int? _selectionStartOffset;
  int? _selectionEndOffset;
  bool _isApplyingSelectableSelection = false;
  LayerLink? _startHandleLayerLink;
  LayerLink? _endHandleLayerLink;
  SelectionGeometry _selectionGeometry;
  bool _selectionGeometryNotificationScheduled = false;
  final Set<VoidCallback> _selectionListeners = <VoidCallback>{};

  int _lastKnownLineCount = -1;
  // Whether the last layout measured the alternate screen. The clearance
  // applies on the main screen only, so a switch changes the scroll extent
  // even when the row count stays the same.
  bool? _laidOutOnAltBuffer;
  int _forceLayoutOnTerminalChangeCount = 0;
  final _cursorCellData = CellData.empty();

  void _onScroll() {
    _stickToBottom = _scrollOffset >= _maxScrollExtent;
    markNeedsPaint();
    if (_hasSelectableTextSelection) {
      _updateSelectionGeometry(deferNotification: true);
    }
    _notifyEditableRect();
  }

  void _onFocusChange() {
    if (_terminal.reportFocusMode) {
      _terminal.onOutput?.call(
        _focusNode.hasFocus ? _terminalFocusInReport : _terminalFocusOutReport,
      );
    }
    markNeedsPaint();
  }

  void _onTerminalChange() {
    final bufferRevision = _terminal.bufferRevision;
    if (bufferRevision == _lastTerminalBufferRevision) {
      return;
    }
    _lastTerminalBufferRevision = bufferRevision;
    _terminalChangeCount++;
    _syncSelectableSelectionFromController(deferNotification: true);
    final lineCount = _terminal.buffer.lines.length;
    if (_forceLayoutOnTerminalChangeCount > 0) {
      _forceLayoutOnTerminalChangeCount -= 1;
      _lastKnownLineCount = lineCount;
      markNeedsLayout();
    } else if (lineCount != _lastKnownLineCount ||
        (_bottomScrollClearance > 0 &&
            _terminal.isUsingAltBuffer != _laidOutOnAltBuffer)) {
      _lastKnownLineCount = lineCount;
      markNeedsLayout();
    } else {
      markNeedsPaint();
    }
    final cursorX = _terminal.buffer.cursorX;
    final cursorY = _terminal.buffer.absoluteCursorY;
    if (cursorX != _lastEditableCursorX || cursorY != _lastEditableCursorY) {
      _lastEditableCursorX = cursorX;
      _lastEditableCursorY = cursorY;
      _notifyEditableRect();
    }
  }

  void _onControllerUpdate() {
    if (!_isApplyingSelectableSelection) {
      _syncSelectableSelectionFromController();
    }
    markNeedsPaint();
  }

  @override
  final isRepaintBoundary = true;

  int _paintCount = 0;

  /// Number of times this render object has painted a frame. Diagnostics use
  /// this together with [terminalChangeCount] to tell a frozen frame (the
  /// terminal changed but no paint followed) apart from a stalled write path.
  int get paintCount => _paintCount;

  /// See [MonkeyTerminalPainter.runParagraphCacheLength].
  @visibleForTesting
  int get runParagraphCacheLength => _painter.runParagraphCacheLength;

  int _terminalChangeCount = 0;

  /// Number of terminal change notifications observed (≈ one per write batch).
  /// See [paintCount].
  int get terminalChangeCount => _terminalChangeCount;

  /// Forces a full relayout and repaint of the current buffer.
  ///
  /// Safety net for multiplexer window switches: if a window-switch redraw is
  /// applied to the buffer but, for any reason, no frame is produced, the view
  /// can be left showing the previous window. Re-running layout and paint from
  /// the current buffer guarantees the visible content matches the buffer.
  void forceFullRepaint() {
    _lastTerminalBufferRevision = _terminal.bufferRevision;
    _invalidateKittyPlaceholderCache();
    markNeedsLayout();
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _offset.addListener(_onScroll);
    _terminal.addListener(_onTerminalChange);
    _controller.addListener(_onControllerUpdate);
    _focusNode.addListener(_onFocusChange);
    _liveOutputAutoScrollListenable?.addListener(
      _onLiveOutputAutoScrollChanged,
    );
    _inlineUnderlinesListenable?.addListener(_onInlineUnderlinesChanged);
    _searchHits?.addListener(_onSearchHitsChanged);
  }

  @override
  void detach() {
    super.detach();
    _forgetEditableRect();
    _offset.removeListener(_onScroll);
    _terminal.removeListener(_onTerminalChange);
    _controller.removeListener(_onControllerUpdate);
    _focusNode.removeListener(_onFocusChange);
    _liveOutputAutoScrollListenable?.removeListener(
      _onLiveOutputAutoScrollChanged,
    );
    _inlineUnderlinesListenable?.removeListener(_onInlineUnderlinesChanged);
    _searchHits?.removeListener(_onSearchHitsChanged);
  }

  @override
  void dispose() {
    _cancelPendingTerminalResize();
    _selectionListeners.clear();
    _painter.dispose();
    super.dispose();
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  SelectionGeometry get value => _selectionGeometry;

  @override
  int get contentLength => _terminalSelectionContentLength;

  @override
  List<Rect> get boundingBoxes => <Rect>[Offset.zero & size];

  @override
  void addListener(VoidCallback listener) {
    _selectionListeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _selectionListeners.remove(listener);
  }

  @override
  void systemFontsDidChange() {
    _painter.clearFontCache();
    super.systemFontsDidChange();
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    _forgetEditableRect();

    _updateViewportSize();
    _terminal.graphics.setCellPixelSize(
      _painter.cellSize.width,
      _painter.cellSize.height,
    );
    _offset.applyViewportDimension(_viewportHeight);
    // Follow the output before applying the new extent, so the position is
    // never out of range: on iOS and macOS an out-of-range position starts a
    // spring back, which a later correction does not stop. Entering the
    // alternate screen shrinks the extent to nothing, and the screen would
    // otherwise spring down from the old scrollback offset.
    if (liveOutputAutoScroll && _stickToBottom && _offset.hasPixels) {
      _offset.correctBy(_maxScrollExtent - _scrollOffset);
    }
    _offset.applyContentDimensions(0, _maxScrollExtent);
    _laidOutOnAltBuffer = _terminal.isUsingAltBuffer;
    _updateSelectionGeometry(deferNotification: true);
  }

  double get _terminalHeight =>
      _terminal.buffer.lines.length * _painter.cellSize.height;

  double get _scrollOffset => _offset.pixels;

  double get lineHeight => _painter.cellSize.height;

  Offset get _contentOrigin => resolveTerminalContentOrigin(
    viewportSize: size,
    cellSize: _painter.cellSize,
    columns: _terminal.viewWidth,
    rows: _terminal.viewHeight,
    alignToTrailingEdges: _alignToTrailingEdges,
  );

  Offset getOffset(CellOffset cellOffset) {
    final origin = _contentOrigin;
    return Offset(
      origin.dx + (cellOffset.x * _painter.cellSize.width),
      origin.dy + (cellOffset.y * _painter.cellSize.height) - _scrollOffset,
    );
  }

  CellOffset getCellOffset(Offset offset) {
    final origin = _contentOrigin;
    final x = offset.dx - origin.dx;
    final y = offset.dy - origin.dy + _scrollOffset;
    final row = y ~/ _painter.cellSize.height;
    final col = x ~/ _painter.cellSize.width;
    return CellOffset(
      col.clamp(0, _terminal.viewWidth - 1),
      row.clamp(_firstPointerRow(), _terminal.buffer.lines.length - 1),
    );
  }

  // The strip of a hidden top row belongs to the first row shown, so a tap or
  // selection there cannot reach text, links or controls nobody can see.
  int _firstPointerRow() {
    final hiddenTopRow = _hiddenTopRow();
    return hiddenTopRow == null ? 0 : hiddenTopRow + 1;
  }

  // A full-screen app's grid has no history above it. When a shared grid is
  // taller than the viewport it stays bottom-aligned so the app's prompt
  // remains visible, which cuts off the top of the first visible row. The
  // rest of that row reads as a stray line above the app (such as above
  // Claude Code's pinned header), so [_paint] draws only its cell colours:
  // no glyphs, descenders, images, cursor or highlights. Returns that row, or
  // null when the first visible row is whole or no other row shows.
  int? _hiddenTopRow() {
    if (!_terminal.isUsingAltBuffer || !hasSize) {
      return null;
    }
    final lineCount = _terminal.buffer.lines.length;
    final charHeight = _painter.cellSize.height;
    final firstLineOffset = _scrollOffset - _contentOrigin.dy;
    final firstLine = (firstLineOffset ~/ charHeight).clamp(0, lineCount - 1);
    // Rounded as in [_linePaintOffset], so hit-testing matches the paint.
    final isCut =
        (firstLine * charHeight - firstLineOffset).truncateToDouble() < 0;
    final nextRowShows =
        firstLine + 1 < lineCount &&
        (firstLine + 1) * charHeight - firstLineOffset < size.height;
    return isCut && nextRowShows ? firstLine : null;
  }

  /// The rows on screen: every row with some part in view, except a
  /// full-screen app's cut-off top row, which is never painted. Taps and link
  /// targets stay within these rows. Null before layout.
  ({int first, int last})? get shownRows {
    final lineCount = _terminal.buffer.lines.length;
    final charHeight = _painter.cellSize.height;
    if (!hasSize || lineCount == 0 || charHeight <= 0) {
      return null;
    }
    final firstLineOffset = _scrollOffset - _contentOrigin.dy;
    final hiddenTopRow = _hiddenTopRow();
    final first = hiddenTopRow != null
        ? hiddenTopRow + 1
        : (firstLineOffset ~/ charHeight).clamp(0, lineCount - 1);
    // The viewport can end part way through a row; that row still shows.
    final last = (((firstLineOffset + size.height) / charHeight).ceil() - 1)
        .clamp(first, lineCount - 1);
    return (first: first, last: last);
  }

  void selectWord(Offset from, [Offset? to]) {
    final fromOffset = getCellOffset(from);
    final fromBoundary = _terminal.buffer.getWordBoundary(fromOffset);
    if (fromBoundary == null) return;

    if (to == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromBoundary.begin),
        _terminal.buffer.createAnchorFromOffset(fromBoundary.end),
        mode: SelectionMode.line,
      );
    } else {
      final toOffset = getCellOffset(to);
      final toBoundary = _terminal.buffer.getWordBoundary(toOffset);
      if (toBoundary == null) return;
      final range = fromBoundary.merge(toBoundary);
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(range.begin),
        _terminal.buffer.createAnchorFromOffset(range.end),
        mode: SelectionMode.line,
      );
    }
  }

  void selectCharacters(Offset from, [Offset? to]) {
    final fromPosition = getCellOffset(from);
    if (to == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromPosition),
        _terminal.buffer.createAnchorFromOffset(fromPosition),
      );
    } else {
      var toPosition = getCellOffset(to);
      if (toPosition.x >= fromPosition.x) {
        toPosition = CellOffset(toPosition.x + 1, toPosition.y);
      }
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromPosition),
        _terminal.buffer.createAnchorFromOffset(toPosition),
      );
    }
  }

  int get _lineSelectionStride => _terminal.viewWidth + 1;

  int get _terminalSelectionContentLength {
    final lineCount = _terminal.buffer.lines.length;
    if (lineCount == 0 || _terminal.viewWidth <= 0) {
      return 0;
    }
    return (lineCount * _lineSelectionStride) - 1;
  }

  int _clampSelectionOffset(int offset) =>
      offset.clamp(0, _terminalSelectionContentLength);

  bool get _hasSelectableTextSelection =>
      _selectionStartOffset != null && _selectionEndOffset != null;

  int _textOffsetForCell(CellOffset cellOffset) {
    final lineCount = _terminal.buffer.lines.length;
    if (lineCount == 0 || _terminal.viewWidth <= 0) {
      return 0;
    }
    final row = cellOffset.y.clamp(0, lineCount - 1);
    final column = cellOffset.x.clamp(0, _terminal.viewWidth);
    return _clampSelectionOffset((row * _lineSelectionStride) + column);
  }

  CellOffset _cellForTextOffset(int textOffset) {
    final lineCount = _terminal.buffer.lines.length;
    if (lineCount == 0 || _terminal.viewWidth <= 0) {
      return const CellOffset(0, 0);
    }
    final offset = _clampSelectionOffset(textOffset);
    final row = (offset ~/ _lineSelectionStride).clamp(0, lineCount - 1);
    final column = (offset % _lineSelectionStride).clamp(
      0,
      _terminal.viewWidth,
    );
    return CellOffset(column, row);
  }

  CellOffset _getSelectableCellOffset(Offset offset) {
    if (_terminal.buffer.lines.length == 0 || _terminal.viewWidth <= 0) {
      return const CellOffset(0, 0);
    }
    final origin = _contentOrigin;
    final x = offset.dx - origin.dx;
    final y = offset.dy - origin.dy + _scrollOffset;
    final row = y ~/ _painter.cellSize.height;
    final col = x ~/ _painter.cellSize.width;
    return CellOffset(
      col.clamp(0, _terminal.viewWidth),
      row.clamp(_firstPointerRow(), _terminal.buffer.lines.length - 1),
    );
  }

  int _textOffsetForLocalPosition(Offset localPosition) {
    if (_terminalSelectionContentLength <= 0) {
      return 0;
    }
    return _textOffsetForCell(_getSelectableCellOffset(localPosition));
  }

  BufferRange _bufferRangeForTextOffsets(int start, int end) {
    final normalizedStart = math.min(start, end);
    final normalizedEnd = math.max(start, end);
    return BufferRangeLine(
      _cellForTextOffset(normalizedStart),
      _cellForTextOffset(normalizedEnd),
    );
  }

  ({int start, int end})? _wordTextOffsetsAt(Offset localPosition) {
    final cellOffset = getCellOffset(localPosition);
    final boundary = _terminal.buffer.getWordBoundary(cellOffset);
    if (boundary == null) {
      return null;
    }
    return (
      start: _textOffsetForCell(boundary.begin),
      end: _textOffsetForCell(boundary.end),
    );
  }

  ({int start, int end}) _lineTextOffsetsAt(Offset localPosition) {
    final cellOffset = _getSelectableCellOffset(localPosition);
    final row = cellOffset.y.clamp(0, _terminal.buffer.lines.length - 1);
    return (
      start: _textOffsetForCell(CellOffset(0, row)),
      end: _textOffsetForCell(CellOffset(_terminal.viewWidth, row)),
    );
  }

  void _applySelectableTextSelection(int start, int end) {
    if (_terminalSelectionContentLength <= 0) {
      _clearSelectableTextSelection();
      return;
    }
    final nextStart = _clampSelectionOffset(start);
    final nextEnd = _clampSelectionOffset(end);
    _selectionStartOffset = nextStart;
    _selectionEndOffset = nextEnd;
    _syncControllerSelectionFromSelectableOffsets();
    markNeedsPaint();
    _updateSelectionGeometry(forceNotify: true);
  }

  void _clearSelectableTextSelection() {
    if (_selectionStartOffset == null && _selectionEndOffset == null) {
      return;
    }
    _selectionStartOffset = null;
    _selectionEndOffset = null;
    _isApplyingSelectableSelection = true;
    try {
      _controller.clearSelection();
    } finally {
      _isApplyingSelectableSelection = false;
    }
    markNeedsPaint();
    _updateSelectionGeometry(forceNotify: true);
  }

  void _syncControllerSelectionFromSelectableOffsets() {
    final start = _selectionStartOffset;
    final end = _selectionEndOffset;
    if (start == null || end == null || _terminalSelectionContentLength <= 0) {
      return;
    }

    final selection = _controller.selection;
    final isControllerSelectionCurrent =
        selection != null &&
        _textOffsetForCell(selection.begin) == start &&
        _textOffsetForCell(selection.end) == end;
    if (isControllerSelectionCurrent) {
      return;
    }

    _isApplyingSelectableSelection = true;
    try {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(_cellForTextOffset(start)),
        _terminal.buffer.createAnchorFromOffset(_cellForTextOffset(end)),
        mode: SelectionMode.line,
      );
    } finally {
      _isApplyingSelectableSelection = false;
    }
  }

  void _syncSelectableSelectionFromController({
    bool deferNotification = false,
  }) {
    final selection = _controller.selection;
    if (selection == null) {
      if (_selectionStartOffset != null || _selectionEndOffset != null) {
        _selectionStartOffset = null;
        _selectionEndOffset = null;
        markNeedsPaint();
        _updateSelectionGeometry(
          deferNotification: deferNotification,
          forceNotify: true,
        );
      }
      return;
    }
    final nextStart = _textOffsetForCell(selection.begin);
    final nextEnd = _textOffsetForCell(selection.end);
    if (_selectionStartOffset == nextStart && _selectionEndOffset == nextEnd) {
      if (deferNotification) {
        _updateSelectionGeometry(deferNotification: true);
      }
      return;
    }
    _selectionStartOffset = nextStart;
    _selectionEndOffset = nextEnd;
    markNeedsPaint();
    _updateSelectionGeometry(
      deferNotification: deferNotification,
      forceNotify: true,
    );
  }

  Offset _localPositionForTextOffset(int textOffset) {
    final cellOffset = _cellForTextOffset(textOffset);
    return getOffset(cellOffset);
  }

  Offset _selectionPointForTextOffset(int textOffset) =>
      _localPositionForTextOffset(textOffset) +
      Offset(0, _painter.cellSize.height);

  List<Rect> _selectionRectsForOffsets(int start, int end) {
    final lineCount = _terminal.buffer.lines.length;
    if (start == end || lineCount == 0) {
      return const <Rect>[];
    }
    final begin = _cellForTextOffset(math.min(start, end));
    final finish = _cellForTextOffset(math.max(start, end));
    var startRow = begin.y;
    var endRow = finish.y;
    final charHeight = _painter.cellSize.height;
    if (hasSize && charHeight > 0) {
      final firstLineOffset = _scrollOffset - _contentOrigin.dy;
      final visibleFirst = ((firstLineOffset ~/ charHeight) - 1).clamp(
        0,
        lineCount - 1,
      );
      final visibleLast =
          (((firstLineOffset + size.height) / charHeight).ceil() + 1).clamp(
            visibleFirst,
            lineCount - 1,
          );
      startRow = math.max(startRow, visibleFirst);
      endRow = math.min(endRow, visibleLast);
      if (startRow > endRow) {
        return const <Rect>[];
      }
    }
    final rects = <Rect>[];
    for (var row = startRow; row <= endRow; row++) {
      final startColumn = row == begin.y ? begin.x : 0;
      final endColumn = row == finish.y ? finish.x : _terminal.viewWidth;
      if (endColumn <= startColumn) {
        continue;
      }
      final topLeft = getOffset(CellOffset(startColumn, row));
      rects.add(
        Rect.fromLTWH(
          topLeft.dx,
          topLeft.dy,
          (endColumn - startColumn) * _painter.cellSize.width,
          charHeight,
        ),
      );
    }
    return rects;
  }

  SelectionGeometry _computeSelectionGeometry() {
    final hasContent = _terminalSelectionContentLength > 0;
    final start = _selectionStartOffset;
    final end = _selectionEndOffset;
    if (!hasContent || start == null || end == null) {
      return SelectionGeometry(
        status: SelectionStatus.none,
        hasContent: hasContent,
      );
    }

    final isCollapsed = start == end;
    final isReversed = start > end;
    final startHandleType = isCollapsed
        ? TextSelectionHandleType.collapsed
        : isReversed
        ? TextSelectionHandleType.right
        : TextSelectionHandleType.left;
    final endHandleType = isCollapsed
        ? TextSelectionHandleType.collapsed
        : isReversed
        ? TextSelectionHandleType.left
        : TextSelectionHandleType.right;

    return SelectionGeometry(
      startSelectionPoint: SelectionPoint(
        localPosition: _selectionPointForTextOffset(start),
        lineHeight: _painter.cellSize.height,
        handleType: startHandleType,
      ),
      endSelectionPoint: SelectionPoint(
        localPosition: _selectionPointForTextOffset(end),
        lineHeight: _painter.cellSize.height,
        handleType: endHandleType,
      ),
      selectionRects: _selectionRectsForOffsets(start, end),
      status: isCollapsed
          ? SelectionStatus.collapsed
          : SelectionStatus.uncollapsed,
      hasContent: hasContent,
    );
  }

  void _updateSelectionGeometry({
    bool deferNotification = false,
    bool forceNotify = false,
  }) {
    final nextGeometry = _computeSelectionGeometry();
    final didChange = nextGeometry != _selectionGeometry;
    if (!didChange && !forceNotify) {
      return;
    }
    if (didChange) {
      _selectionGeometry = nextGeometry;
    }
    if (deferNotification) {
      _scheduleSelectionGeometryNotification();
      return;
    }
    _notifySelectionGeometryListeners();
  }

  void _scheduleSelectionGeometryNotification() {
    if (_selectionGeometryNotificationScheduled) {
      return;
    }
    _selectionGeometryNotificationScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _selectionGeometryNotificationScheduled = false;
      if (!attached) {
        return;
      }
      _notifySelectionGeometryListeners();
    });
  }

  void _notifySelectionGeometryListeners() {
    for (final listener in List<VoidCallback>.of(_selectionListeners)) {
      listener();
    }
  }

  @override
  SelectedContent? getSelectedContent() {
    final start = _selectionStartOffset;
    final end = _selectionEndOffset;
    if (start == null || end == null || start == end) {
      return null;
    }
    final text = _terminal.buffer.getText(
      _bufferRangeForTextOffsets(start, end),
    );
    final trimmedText = trimTerminalSelectionText(text);
    return trimmedText.isEmpty ? null : SelectedContent(plainText: trimmedText);
  }

  @override
  SelectedContentRange? getSelection() {
    final start = _selectionStartOffset;
    final end = _selectionEndOffset;
    if (start == null || end == null) {
      return null;
    }
    return SelectedContentRange(startOffset: start, endOffset: end);
  }

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    final previousStart = _selectionStartOffset;
    final previousEnd = _selectionEndOffset;
    final result = switch (event.type) {
      SelectionEventType.clear => _handleSelectableClearSelection(),
      SelectionEventType.selectAll => _handleSelectableSelectAll(),
      SelectionEventType.selectWord => _handleSelectableSelectWord(
        event as SelectWordSelectionEvent,
      ),
      SelectionEventType.selectParagraph => _handleSelectableSelectParagraph(
        event as SelectParagraphSelectionEvent,
      ),
      SelectionEventType.startEdgeUpdate || SelectionEventType.endEdgeUpdate =>
        _handleSelectableEdgeUpdate(event as SelectionEdgeUpdateEvent),
      SelectionEventType.granularlyExtendSelection =>
        _handleSelectableGranularExtension(
          event as GranularlyExtendSelectionEvent,
        ),
      SelectionEventType.directionallyExtendSelection =>
        _handleSelectableDirectionalExtension(
          event as DirectionallyExtendSelectionEvent,
        ),
    };
    if (previousStart != _selectionStartOffset ||
        previousEnd != _selectionEndOffset) {
      _updateSelectionGeometry(forceNotify: true);
    }
    return result;
  }

  SelectionResult _handleSelectableClearSelection() {
    _clearSelectableTextSelection();
    return SelectionResult.none;
  }

  SelectionResult _handleSelectableSelectAll() {
    _applySelectableTextSelection(0, _terminalSelectionContentLength);
    return SelectionResult.none;
  }

  SelectionResult _handleSelectableSelectWord(SelectWordSelectionEvent event) {
    if (_terminalSelectionContentLength <= 0) {
      _clearSelectableTextSelection();
      return SelectionResult.none;
    }

    final localPosition = globalToLocal(event.globalPosition);
    final offsets = _wordTextOffsetsAt(localPosition);
    if (offsets == null) {
      final collapsedOffset = _textOffsetForLocalPosition(localPosition);
      _applySelectableTextSelection(collapsedOffset, collapsedOffset);
      return SelectionResult.end;
    }

    _applySelectableTextSelection(offsets.start, offsets.end);
    return SelectionResult.end;
  }

  SelectionResult _handleSelectableSelectParagraph(
    SelectParagraphSelectionEvent event,
  ) {
    final offsets = _lineTextOffsetsAt(globalToLocal(event.globalPosition));
    _applySelectableTextSelection(offsets.start, offsets.end);
    return SelectionResult.end;
  }

  SelectionResult _handleSelectableEdgeUpdate(SelectionEdgeUpdateEvent event) {
    if (_terminalSelectionContentLength <= 0) {
      _clearSelectableTextSelection();
      return SelectionResult.none;
    }
    final localPosition = globalToLocal(event.globalPosition);
    final adjustedPosition = _adjustSelectableDragPosition(localPosition);
    final hitOffset = event.granularity == TextGranularity.word
        ? _wordEdgeOffsetForPosition(
            adjustedPosition,
            updateEnd: event.type == SelectionEventType.endEdgeUpdate,
          )
        : _textOffsetForLocalPosition(adjustedPosition);
    if (event.type == SelectionEventType.startEdgeUpdate) {
      _applySelectableTextSelection(
        hitOffset,
        _selectionEndOffset ?? hitOffset,
      );
    } else {
      _applySelectableTextSelection(
        _selectionStartOffset ?? hitOffset,
        hitOffset,
      );
    }
    return _selectionResultForDragPosition(localPosition, hitOffset);
  }

  Rect get _selectableContentRect {
    final origin = _contentOrigin;
    return Rect.fromLTWH(
      origin.dx,
      origin.dy - _scrollOffset,
      _terminal.viewWidth * _painter.cellSize.width,
      _terminalHeight,
    );
  }

  Offset _adjustSelectableDragPosition(Offset localPosition) {
    final contentRect = _selectableContentRect;
    if (contentRect.isEmpty) {
      return localPosition;
    }
    return Offset(
      localPosition.dx.clamp(contentRect.left, contentRect.right),
      localPosition.dy.clamp(contentRect.top, contentRect.bottom),
    );
  }

  SelectionResult _selectionResultForDragPosition(
    Offset localPosition,
    int hitOffset,
  ) {
    final contentRect = _selectableContentRect;
    if (contentRect.isEmpty) {
      return SelectionResult.none;
    }
    if (localPosition.dy < contentRect.top ||
        (hitOffset == 0 && localPosition.dx < contentRect.left)) {
      return SelectionResult.previous;
    }
    if (localPosition.dy > contentRect.bottom ||
        (hitOffset == _terminalSelectionContentLength &&
            localPosition.dx > contentRect.right)) {
      return SelectionResult.next;
    }
    return SelectionResult.end;
  }

  int _wordEdgeOffsetForPosition(
    Offset localPosition, {
    required bool updateEnd,
  }) {
    final offsets = _wordTextOffsetsAt(localPosition);
    if (offsets == null) {
      return _textOffsetForLocalPosition(localPosition);
    }
    final staticEdge = updateEnd ? _selectionStartOffset : _selectionEndOffset;
    if (staticEdge == null) {
      return updateEnd ? offsets.end : offsets.start;
    }
    final hit = _textOffsetForLocalPosition(localPosition);
    if (hit < staticEdge) {
      return offsets.start;
    }
    if (hit > staticEdge) {
      return offsets.end;
    }
    return updateEnd ? offsets.end : offsets.start;
  }

  SelectionResult _applySelectableExtensionResult({
    required bool isEnd,
    required int currentStart,
    required int currentEnd,
    required int nextOffset,
  }) {
    if (isEnd) {
      _applySelectableTextSelection(currentStart, nextOffset);
    } else {
      _applySelectableTextSelection(nextOffset, currentEnd);
    }
    return nextOffset == 0
        ? SelectionResult.previous
        : nextOffset == _terminalSelectionContentLength
        ? SelectionResult.next
        : SelectionResult.end;
  }

  SelectionResult _handleSelectableGranularExtension(
    GranularlyExtendSelectionEvent event,
  ) {
    final currentStart =
        _selectionStartOffset ??
        (event.forward ? 0 : _terminalSelectionContentLength);
    final currentEnd = _selectionEndOffset ?? currentStart;
    final movingOffset = event.isEnd ? currentEnd : currentStart;
    final nextOffset = event.forward
        ? (movingOffset + 1).clamp(0, _terminalSelectionContentLength)
        : (movingOffset - 1).clamp(0, _terminalSelectionContentLength);
    return _applySelectableExtensionResult(
      isEnd: event.isEnd,
      currentStart: currentStart,
      currentEnd: currentEnd,
      nextOffset: nextOffset,
    );
  }

  SelectionResult _handleSelectableDirectionalExtension(
    DirectionallyExtendSelectionEvent event,
  ) {
    final currentStart =
        _selectionStartOffset ??
        (event.direction == SelectionExtendDirection.backward
            ? contentLength
            : 0);
    final currentEnd = _selectionEndOffset ?? currentStart;
    final movingOffset = event.isEnd ? currentEnd : currentStart;
    final movingCell = _cellForTextOffset(movingOffset);
    final nextCell = switch (event.direction) {
      SelectionExtendDirection.previousLine => CellOffset(
        (event.dx / _painter.cellSize.width).round().clamp(
          0,
          _terminal.viewWidth,
        ),
        (movingCell.y - 1).clamp(0, _terminal.buffer.lines.length - 1),
      ),
      SelectionExtendDirection.nextLine => CellOffset(
        (event.dx / _painter.cellSize.width).round().clamp(
          0,
          _terminal.viewWidth,
        ),
        (movingCell.y + 1).clamp(0, _terminal.buffer.lines.length - 1),
      ),
      SelectionExtendDirection.forward => CellOffset(
        (movingCell.x + 1).clamp(0, _terminal.viewWidth),
        movingCell.y,
      ),
      SelectionExtendDirection.backward => CellOffset(
        (movingCell.x - 1).clamp(0, _terminal.viewWidth),
        movingCell.y,
      ),
    };
    final nextOffset = _textOffsetForCell(nextCell);
    return _applySelectableExtensionResult(
      isEnd: event.isEnd,
      currentStart: currentStart,
      currentEnd: currentEnd,
      nextOffset: nextOffset,
    );
  }

  @override
  void pushHandleLayers(LayerLink? startHandle, LayerLink? endHandle) {
    var needsPaint = false;
    if (_startHandleLayerLink != startHandle) {
      _startHandleLayerLink = startHandle;
      needsPaint = true;
    }
    if (_endHandleLayerLink != endHandle) {
      _endHandleLayerLink = endHandle;
      needsPaint = true;
    }
    if (needsPaint && attached) {
      markNeedsPaint();
    }
  }

  bool mouseEvent(
    TerminalMouseButton button,
    TerminalMouseButtonState buttonState,
    Offset offset,
  ) {
    final position = getCellOffset(offset);
    return _terminal.mouseInput(button, buttonState, position);
  }

  // The last editable/caret rects handed to the IME, and the cursor cell they
  // were computed for. Every write and scroll tick lands here, and on desktop
  // each notification costs an ancestor transform walk plus two platform
  // channel messages, so unchanged rects are not re-sent.
  Rect? _lastEditableRect;
  Rect? _lastCaretRect;
  int _lastEditableCursorX = -1;
  int _lastEditableCursorY = -1;

  void _forgetEditableRect() {
    _lastEditableRect = null;
    _lastCaretRect = null;
    _lastEditableCursorX = -1;
    _lastEditableCursorY = -1;
  }

  void _notifyEditableRect() {
    final onEditableRect = _onEditableRect;
    if (onEditableRect == null) {
      return;
    }
    final cursor = localToGlobal(cursorOffset);

    final rect = Rect.fromLTRB(
      cursor.dx,
      cursor.dy,
      size.width,
      cursor.dy + _painter.cellSize.height,
    );

    final caretRect = cursor & _painter.cellSize;
    if (rect == _lastEditableRect && caretRect == _lastCaretRect) {
      return;
    }
    _lastEditableRect = rect;
    _lastCaretRect = caretRect;
    onEditableRect(rect, caretRect);
  }

  void _updateViewportSize({bool notifyIfUnchanged = false}) {
    final availableWidth = size.width;
    final availableHeight = _viewportHeight;
    final cellWidth = _painter.cellSize.width;
    final cellHeight = _painter.cellSize.height;
    // Bail on a degenerate or unusably small cell (e.g. a transient sub-pixel
    // or non-finite font size mid-pinch). Resizing the grid for such a cell
    // both divides by ~0 and can blow the grid up to thousands of cells, which
    // then crashes the buffer reflow on the way back down.
    const minUsableCell = 2.0;
    if (!cellWidth.isFinite ||
        !cellHeight.isFinite ||
        cellWidth < minUsableCell ||
        cellHeight < minUsableCell ||
        availableWidth <= cellWidth ||
        availableHeight <= cellHeight) {
      return;
    }

    final viewportSize = TerminalSize(
      availableWidth ~/ cellWidth,
      availableHeight ~/ cellHeight,
    );
    final pixelSize = resolveTerminalResizePixelDimensions(viewportSize: size);

    final terminalNeedsResize =
        _terminal.viewWidth != viewportSize.width ||
        _terminal.viewHeight != viewportSize.height;
    final hasCachedViewportSize = _viewportSize != null;
    final viewportSizeChanged = _viewportSize != viewportSize;
    final pixelSizeChanged = _viewportPixelSize != pixelSize;

    final immediateResize = _immediateResizeRequested;
    _immediateResizeRequested = false;
    // A new terminal has not been told about this viewport yet.
    final reportViewport =
        notifyIfUnchanged || (_terminalReplaced && hasCachedViewportSize);
    _terminalReplaced = false;

    if (!_resizeTerminalToViewport) {
      final hadViewportSize = hasCachedViewportSize;
      _viewportSize = viewportSize;
      _viewportPixelSize = pixelSize;
      // The host owns the shared grid. Passive layout reports the initial or a
      // genuinely changed local viewport, but does not repeatedly reassert a
      // persistent host mismatch or a suppressed pixel-only change. Explicit
      // refresh/reconciliation and a new terminal use reportViewport.
      if (!hadViewportSize ||
          viewportSizeChanged ||
          (_notifyPixelSizeChanges && pixelSizeChanged) ||
          reportViewport) {
        _notifyTerminalResizeIfNeeded(
          viewportSize: viewportSize,
          pixelSize: pixelSize,
          immediate: !hadViewportSize || reportViewport || immediateResize,
        );
      }
      return;
    }

    if (terminalNeedsResize) {
      _resizeTerminalIfNeeded(
        viewportSize: viewportSize,
        pixelSize: pixelSize,
        immediate: !hasCachedViewportSize || reportViewport || immediateResize,
      );
      return;
    }

    _viewportSize = viewportSize;
    _viewportPixelSize = pixelSize;

    if ((hasCachedViewportSize &&
            _notifyPixelSizeChanges &&
            pixelSizeChanged) ||
        reportViewport) {
      _notifyTerminalResizeIfNeeded(
        viewportSize: viewportSize,
        pixelSize: pixelSize,
        immediate: reportViewport || immediateResize,
      );
    }
  }

  void _refreshTerminalSize({bool flushKeyboardResize = false}) {
    if (!hasSize) {
      markNeedsLayout();
      return;
    }
    if (flushKeyboardResize) {
      _cancelPendingTerminalResize();
    } else {
      _cancelViewportResizeThrottle();
    }
    _updateViewportSize(notifyIfUnchanged: true);
    // A resize outside performLayout changes the buffer height, so the scroll
    // extent and bottom-following offset need a fresh layout.
    markNeedsLayout();
  }

  void _refreshTerminalDisplay({bool revealLatestOutput = false}) {
    _lastTerminalBufferRevision = _terminal.bufferRevision;
    _invalidateKittyPlaceholderCache();
    if (revealLatestOutput) {
      _stickToBottom = true;
      _lastKnownLineCount = -1;
      _forceLayoutOnTerminalChangeCount = 4;
    }
    if (!hasSize) {
      markNeedsLayout();
      return;
    }
    _cancelViewportResizeThrottle();
    _updateViewportSize(notifyIfUnchanged: true);
    markNeedsLayout();
    markNeedsPaint();
  }

  bool _shouldThrottleViewportResize() {
    final now = SchedulerBinding.instance.currentSystemFrameTimeStamp;
    final last = _lastViewportResizeFrameStamp;
    if (_viewportResizeThrottleTimer != null) {
      return true;
    }
    if (last != null) {
      final elapsed = now - last;
      if (elapsed >= Duration.zero &&
          elapsed < terminalViewportResizeThrottleDuration) {
        return true;
      }
    }
    return false;
  }

  void _scheduleViewportResizeThrottleFlush() {
    if (_viewportResizeThrottleTimer != null) {
      return;
    }
    _viewportResizeThrottleTimer = Timer(
      terminalViewportResizeThrottleDuration,
      () {
        _viewportResizeThrottleTimer = null;
        if (_isDebouncingKeyboardResize || !_autoResize) {
          return;
        }
        final pendingResize = _pendingTerminalResize;
        _pendingTerminalResize = null;
        if (pendingResize == null) {
          return;
        }
        _lastViewportResizeFrameStamp =
            SchedulerBinding.instance.currentSystemFrameTimeStamp;
        if (pendingResize.resizeTerminal) {
          _applyTerminalResize(
            pendingResize.viewportSize,
            pendingResize.pixelSize,
          );
          markNeedsLayout();
        } else {
          _notifyTerminalResize(
            pendingResize.viewportSize,
            pendingResize.pixelSize,
          );
        }
      },
    );
  }

  void _cancelViewportResizeThrottle() {
    _viewportResizeThrottleTimer?.cancel();
    _viewportResizeThrottleTimer = null;
    if (!_isDebouncingKeyboardResize) {
      _pendingTerminalResize = null;
    }
  }

  void _resizeTerminalIfNeeded({
    TerminalSize? viewportSize,
    ({int width, int height})? pixelSize,
    bool immediate = false,
  }) {
    if (!_autoResize) {
      return;
    }
    final nextViewportSize = viewportSize ?? _viewportSize;
    if (nextViewportSize == null) {
      return;
    }
    final nextPixelSize =
        pixelSize ?? resolveTerminalResizePixelDimensions(viewportSize: size);

    if (_isDebouncingKeyboardResize) {
      _pendingTerminalResize = (
        viewportSize: nextViewportSize,
        pixelSize: nextPixelSize,
        resizeTerminal: true,
      );
      return;
    }

    if (!immediate && _shouldThrottleViewportResize()) {
      _pendingTerminalResize = (
        viewportSize: nextViewportSize,
        pixelSize: nextPixelSize,
        resizeTerminal: true,
      );
      _scheduleViewportResizeThrottleFlush();
      return;
    }

    if (!immediate) {
      _lastViewportResizeFrameStamp =
          SchedulerBinding.instance.currentSystemFrameTimeStamp;
    }
    _applyTerminalResize(nextViewportSize, nextPixelSize);
  }

  void _notifyTerminalResizeIfNeeded({
    required TerminalSize viewportSize,
    required ({int width, int height}) pixelSize,
    bool immediate = false,
  }) {
    if (!_autoResize) {
      return;
    }

    if (_isDebouncingKeyboardResize) {
      final pendingResize = _pendingTerminalResize;
      if (pendingResize != null && pendingResize.resizeTerminal) {
        return;
      }
      _pendingTerminalResize = (
        viewportSize: viewportSize,
        pixelSize: pixelSize,
        resizeTerminal: false,
      );
      return;
    }

    if (!immediate && _shouldThrottleViewportResize()) {
      final pendingResize = _pendingTerminalResize;
      if (pendingResize == null || !pendingResize.resizeTerminal) {
        _pendingTerminalResize = (
          viewportSize: viewportSize,
          pixelSize: pixelSize,
          resizeTerminal: false,
        );
      }
      _scheduleViewportResizeThrottleFlush();
      return;
    }

    if (!immediate) {
      _lastViewportResizeFrameStamp =
          SchedulerBinding.instance.currentSystemFrameTimeStamp;
    }
    _notifyTerminalResize(viewportSize, pixelSize);
  }

  void _applyTerminalResize(
    TerminalSize viewportSize,
    ({int width, int height}) pixelSize,
  ) {
    _viewportSize = viewportSize;
    _viewportPixelSize = pixelSize;
    _terminal.resize(
      viewportSize.width,
      viewportSize.height,
      pixelSize.width,
      pixelSize.height,
    );
    // Terminal.resize does not notify listeners. Recompute text offsets from
    // the reflowed anchors before layout updates the selection geometry.
    _syncSelectableSelectionFromController(deferNotification: true);
  }

  void _notifyTerminalResize(
    TerminalSize viewportSize,
    ({int width, int height}) pixelSize,
  ) {
    _viewportSize = viewportSize;
    _viewportPixelSize = pixelSize;
    _terminal.onResize?.call(
      viewportSize.width,
      viewportSize.height,
      pixelSize.width,
      pixelSize.height,
    );
  }

  void _debounceKeyboardResize() {
    _viewportResizeThrottleTimer?.cancel();
    _viewportResizeThrottleTimer = null;
    _isDebouncingKeyboardResize = true;
    _keyboardResizeDebounceTimer?.cancel();
    _keyboardResizeDebounceTimer = Timer(
      terminalKeyboardResizeDebounceDuration,
      () {
        _keyboardResizeDebounceTimer = null;
        _isDebouncingKeyboardResize = false;
        final pendingResize = _pendingTerminalResize;
        _pendingTerminalResize = null;
        if (pendingResize == null || !_autoResize) {
          return;
        }
        _lastViewportResizeFrameStamp =
            SchedulerBinding.instance.currentSystemFrameTimeStamp;
        if (pendingResize.resizeTerminal) {
          _applyTerminalResize(
            pendingResize.viewportSize,
            pendingResize.pixelSize,
          );
          markNeedsLayout();
        } else {
          _notifyTerminalResize(
            pendingResize.viewportSize,
            pendingResize.pixelSize,
          );
        }
      },
    );
  }

  void _cancelPendingTerminalResize() {
    _keyboardResizeDebounceTimer?.cancel();
    _keyboardResizeDebounceTimer = null;
    _viewportResizeThrottleTimer?.cancel();
    _viewportResizeThrottleTimer = null;
    _isDebouncingKeyboardResize = false;
    _pendingTerminalResize = null;
  }

  bool get _isComposingText =>
      _composingText != null && _composingText!.isNotEmpty;

  bool get _shouldShowCursor => _terminal.cursorVisibleMode || _isComposingText;

  double get _viewportHeight => size.height;

  // The grid starts at the content origin, which sits below the top edge when
  // landscape alignment moves the partial-cell slack there. Scrolling to the
  // bottom has to cover that offset too, or the last row (usually the prompt)
  // is pushed below the viewport by the slack.
  double get _maxScrollExtent => math.max(
    _contentOrigin.dy +
        _terminalHeight -
        _viewportHeight +
        (_terminal.isUsingAltBuffer ? 0 : _bottomScrollClearance),
    0.0,
  );

  double get _lineOffset => -_scrollOffset + _contentOrigin.dy;

  /// Whether the viewport is scrolled back from the bottom by half a row or
  /// more.
  bool get isScrolledBack =>
      _maxScrollExtent - _scrollOffset >= _painter.cellSize.height / 2;

  Offset get cursorOffset => Offset(
    _contentOrigin.dx + (_terminal.buffer.cursorX * _painter.cellSize.width),
    (_terminal.buffer.absoluteCursorY * _painter.cellSize.height) + _lineOffset,
  );

  Size get cellSize => _painter.cellSize;

  @override
  void paint(PaintingContext context, Offset offset) {
    _paintCount++;
    final diagnostics = DiagnosticsLogService.instance;
    if (!diagnostics.enabled) {
      _measureTerminalPaintPhases = false;
      _paint(context, offset);
      context.setWillChangeHint();
      return;
    }
    // Measure the whole terminal paint so a capture can attribute build-thread
    // jank to the terminal render (text shaping, image compositing) versus the
    // surrounding widget rebuild. Timing only.
    _measureTerminalPaintPhases = true;
    _lastForegroundPaintMicros = 0;
    final stopwatch = Stopwatch()..start();
    _paint(context, offset);
    _maybeLogTerminalPaint(stopwatch.elapsedMicroseconds);
    if (notesFrames) {
      final texture = _painter.glyphTexture;
      PerformanceDiagnosticsService.instance.noteTerminalFrame(
        textureRows: texture == null
            ? null
            : (drawn: texture.rowsDrawn, left: texture.rowsLeft),
      );
    }
    context.setWillChangeHint();
  }

  int _terminalPaintLogAtMs = 0;
  bool _measureTerminalPaintPhases = false;
  int _lastForegroundPaintMicros = 0;

  void _maybeLogTerminalPaint(int micros) {
    if (micros < 8000) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _terminalPaintLogAtMs < 1000) {
      return;
    }
    _terminalPaintLogAtMs = nowMs;
    final lines = _terminal.buffer.lines;
    final charHeight = _painter.cellSize.height;
    final visibleRows = charHeight > 0 ? (size.height / charHeight).ceil() : 0;
    DiagnosticsLogService.instance.debug(
      'terminal.paint',
      'frame',
      fields: {
        'durationMs': (micros / 1000).round(),
        'foregroundMs': (_lastForegroundPaintMicros / 1000).round(),
        'visibleRows': visibleRows,
        'bufferLines': lines.length,
        'hasImages':
            _terminal.graphics.imageCount > 0 ||
            _terminal.graphics.hasPlaceholders,
      },
    );
  }

  void _paint(PaintingContext context, Offset offset) {
    _visibleGraphicsImageIds.clear();
    _hasPaintedGraphicsVisibility = true;
    final canvas = context.canvas;
    final lines = _terminal.buffer.lines;
    final charHeight = _painter.cellSize.height;
    final origin = _contentOrigin;
    _paintOrigin = origin;
    _paintLineOffset = -_scrollOffset + origin.dy;
    final firstLineOffset = _scrollOffset - origin.dy;
    final lastLineOffset = _scrollOffset - origin.dy + size.height;
    final firstLine = firstLineOffset ~/ charHeight;
    final lastLine = lastLineOffset ~/ charHeight;
    var effectFirstLine = firstLine.clamp(0, lines.length - 1);
    final effectLastLine = lastLine.clamp(0, lines.length - 1);
    final hiddenTopRow = _hiddenTopRow();
    final hidesPartialTopRow = hiddenTopRow != null;
    if (hidesPartialTopRow) {
      effectFirstLine = hiddenTopRow + 1;
      final stripBottom = _linePaintOffset(offset, effectFirstLine).dy;
      // The strip keeps the hidden row's cell colours, so an app that paints
      // its own background (vim, btop) carries on above its first whole row.
      canvas
        ..save()
        ..clipRect(
          Rect.fromLTRB(
            offset.dx,
            offset.dy,
            offset.dx + size.width,
            stripBottom,
          ),
        );
      _painter.paintLineBackgrounds(
        canvas,
        _linePaintOffset(offset, hiddenTopRow),
        lines[hiddenTopRow],
      );
      canvas
        ..restore()
        ..save()
        ..clipRect(
          Rect.fromLTRB(
            offset.dx,
            stripBottom,
            offset.dx + size.width,
            offset.dy + size.height,
          ),
        );
    }
    final visiblePhysicalPlacements = _terminal.graphics.placementsInRows(
      lines,
      effectFirstLine,
      effectLastLine,
    );

    for (var i = effectFirstLine; i <= effectLastLine; i++) {
      _painter.paintLineBackgrounds(
        canvas,
        _linePaintOffset(offset, i),
        lines[i],
      );
    }

    // Images with a negative z-index render behind the terminal text.
    _paintGraphics(
      canvas,
      offset,
      effectFirstLine,
      effectLastLine,
      physicalPlacements: visiblePhysicalPlacements,
      belowText: true,
    );

    // Glyphs are drawn in a pass after every line's opaque background so a
    // descender (the bottom of "g"/"y"/"p") that extends past its cell box is
    // not clipped by the next line's background.
    final foregroundStopwatch = _measureTerminalPaintPhases
        ? (Stopwatch()..start())
        : null;
    final glyphs = _beginGlyphs(canvas, offset);
    for (var i = effectFirstLine; i <= effectLastLine; i++) {
      final lineOffset = _linePaintOffset(offset, i);
      if (glyphs != null) {
        if (glyphs.addLine(lines[i], lineOffset)) continue;
        glyphs.flush();
      }
      _painter.paintLineForegrounds(canvas, lineOffset, lines[i]);
    }
    glyphs?.flush();
    if (foregroundStopwatch != null) {
      _lastForegroundPaintMicros = foregroundStopwatch.elapsedMicroseconds;
    }

    // Styled underlines are drawn as a separate pass, after every line's opaque
    // background, so a curly/dotted underline that dips into the descender space
    // below its cell is not clipped by the next line's background.
    for (var i = effectFirstLine; i <= effectLastLine; i++) {
      _painter.paintLineCellUnderlines(
        canvas,
        _linePaintOffset(offset, i),
        lines[i],
      );
    }

    _paintGraphics(
      canvas,
      offset,
      effectFirstLine,
      effectLastLine,
      physicalPlacements: visiblePhysicalPlacements,
    );

    _paintSearchHits(canvas, offset, effectFirstLine, effectLastLine);

    if (_terminal.buffer.absoluteCursorY >= effectFirstLine &&
        _terminal.buffer.absoluteCursorY <= effectLastLine) {
      if (_isComposingText) {
        _paintComposingText(canvas, offset + cursorOffset);
      }

      if (_shouldShowCursor) {
        _paintCursor(canvas, offset + cursorOffset);
      }
    }

    final selection = _selectionRangeForPaint;
    if (selection != null) {
      _paintSelection(canvas, selection, effectFirstLine, effectLastLine);
    }

    // Keep link affordances visible over opaque selection fills while
    // preserving each cell's own underline styling.
    _paintInlineUnderlines(canvas, offset, effectFirstLine, effectLastLine);

    if (hidesPartialTopRow) {
      canvas.restore();
    }

    _paintSelectionHandleLayers(context, offset);
  }

  // Grid origin and line offset of the frame being painted, resolved once at
  // the top of [_paint] so the per-row and per-segment helpers below do not
  // recompute them for every visible row.
  Offset _paintOrigin = Offset.zero;
  double _paintLineOffset = 0;

  Offset _linePaintOffset(Offset offset, int row) => offset.translate(
    _paintOrigin.dx,
    (row * _painter.cellSize.height + _paintLineOffset).truncateToDouble(),
  );

  /// Composites Kitty-graphics-protocol images over the cell grid for the
  /// visible rows ([firstLine]..[lastLine], inclusive).
  ///
  /// When [belowText] is true only placements with a negative z-index are drawn
  /// (these sit behind the terminal text); otherwise placements with a
  /// non-negative z-index and the Unicode placeholders are drawn on top.
  void _paintGraphics(
    Canvas canvas,
    Offset offset,
    int firstLine,
    int lastLine, {
    required List<TerminalImagePlacement> physicalPlacements,
    bool belowText = false,
  }) {
    final graphics = _terminal.graphics;
    // A pending virtual image has neither a physical placement nor a decoded
    // image yet. Its foreground placeholder pass must run so visible cells can
    // trigger the deferred decode; the below-text pass has nothing to do.
    final hasPlaceholderGraphics = !belowText && graphics.hasPlaceholders;
    if (physicalPlacements.isEmpty &&
        graphics.imageCount == 0 &&
        !hasPlaceholderGraphics) {
      return;
    }

    final cellWidth = _painter.cellSize.width;
    final cellHeight = _painter.cellSize.height;
    // Guard against transient degenerate metrics (zero/non-finite cell size, or
    // a zero view width) that can occur during a relayout/pinch-zoom. Besides
    // the unsafe cell-size arithmetic, an auto-sized placement below computes
    // `(viewWidth - col).clamp(1, viewWidth)`, which throws when viewWidth <= 0
    // (lower limit above upper limit) — and that runs outside the draw try/catch.
    if (!cellWidth.isFinite ||
        !cellHeight.isFinite ||
        cellWidth <= 0 ||
        cellHeight <= 0 ||
        _terminal.viewWidth <= 0) {
      return;
    }

    // Draw lower z-indices first so higher ones stack on top; ties keep
    // insertion order (placement id increases monotonically).
    final placements =
        physicalPlacements.where((p) => belowText ? p.z < 0 : p.z >= 0).toList()
          ..sort((a, b) {
            final byZ = a.z.compareTo(b.z);
            return byZ != 0 ? byZ : a.placementId.compareTo(b.placementId);
          });

    for (final placement in placements) {
      if (!placement.attached) {
        continue;
      }
      final stored = graphics.imageForPlacement(placement.imageId);
      if (stored == null) {
        continue;
      }
      final image = stored.image;
      final src = resolveKittyPlacementSourceRect(stored, placement);
      if (src == null) {
        continue;
      }
      // An explicit span keeps its far edges on the cell grid, so the in-cell
      // offset shrinks the image; without one the (cropped) source is fitted
      // within the row. Offsets never leave the top-left cell, as in Kitty.
      final dstSize = terminalImagePlacementSize(
        placement,
        sourceWidth: src.width,
        sourceHeight: src.height,
        cellWidth: cellWidth,
        cellHeight: cellHeight,
        availableColumns: (_terminal.viewWidth - placement.col).clamp(
          1,
          _terminal.viewWidth,
        ),
      );
      final dstWidth = dstSize.width;
      final dstHeight = dstSize.height;
      if (!dstWidth.isFinite ||
          !dstHeight.isFinite ||
          dstWidth <= 0 ||
          dstHeight <= 0) {
        continue;
      }

      // Apply the in-cell pixel offset (X=,Y=) to the destination top-left.
      final topLeft = _linePaintOffset(offset, placement.row).translate(
        placement.col * cellWidth + placement.cellXOffset(cellWidth),
        placement.cellYOffset(cellHeight),
      );
      if (!topLeft.dx.isFinite || !topLeft.dy.isFinite) {
        continue;
      }
      final destination = Rect.fromLTWH(
        topLeft.dx,
        topLeft.dy,
        dstWidth,
        dstHeight,
      );
      if (!destination.overlaps(offset & size)) {
        continue;
      }
      _visibleGraphicsImageIds.add(stored.id);

      // Defense in depth: image compositing is non-essential overlay drawing,
      // but an exception here (e.g. a disposed image surfaced by an unexpected
      // race) would crash the whole terminal paint and tear down the user's
      // session. Skip the offending image for this frame instead.
      try {
        canvas.drawImageRect(image, src, destination, _imagePaint);
      } on Object catch (_) {
        // Intentionally swallowed: a failed image draw must never crash the
        // terminal. The next frame re-attempts with fresh metrics.
      }
    }

    if (belowText) {
      return;
    }
    _paintKittyPlaceholderGraphics(
      canvas,
      offset,
      firstLine,
      lastLine,
      cellWidth,
      cellHeight,
    );
  }

  void _paintKittyPlaceholderGraphics(
    Canvas canvas,
    Offset offset,
    int firstLine,
    int lastLine,
    double cellWidth,
    double cellHeight,
  ) {
    final diagnostics = DiagnosticsLogService.instance;
    if (!diagnostics.enabled) {
      _paintKittyPlaceholderGraphicsImpl(
        canvas,
        offset,
        firstLine,
        lastLine,
        cellWidth,
        cellHeight,
      );
      return;
    }
    // Measure the placeholder compositing cost so a diagnostics capture can
    // confirm whether an image-heavy window's build-thread jank comes from this
    // path and whether the viewport-bounded analysis keeps it cheap. Count and
    // timing only — never any cell content.
    final placeholderCount = _terminal.graphics.placeholderCount;
    _kittyResolvedInstances = 0;
    _kittyUnresolvedInstances = 0;
    _kittyFirstUnresolvedImageId = 0;
    _kittyFirstUnresolvedBitWidth = 0;
    final stopwatch = Stopwatch()..start();
    _paintKittyPlaceholderGraphicsImpl(
      canvas,
      offset,
      firstLine,
      lastLine,
      cellWidth,
      cellHeight,
    );
    _maybeLogKittyPlaceholderPaint(
      placeholderCount,
      _terminal.graphics.imageCount,
      firstLine,
      lastLine,
      stopwatch.elapsedMicroseconds,
    );
  }

  int _kittyPlaceholderPaintLogAtMs = 0;

  // Per-paint tallies (diagnostics only): how many on-screen placeholder runs
  // resolved to a ready image versus not (pending decode or missing). A window
  // that shows placeholder cells but resolves nothing — e.g. after a reattach
  // that restored the image bytes but never re-decoded/placed them — is the
  // "images blank until the CLI redraws" signature.
  int _kittyResolvedInstances = 0;
  int _kittyUnresolvedInstances = 0;
  // The protocol image id (and its placeholder bit width) of the first on-screen
  // placeholder run that could not resolve to a stored image this paint. With
  // the retained image ids present, a capture can tell whether the id is simply
  // missing (server skipped it / it was dropped) or present but not matched.
  int _kittyFirstUnresolvedImageId = 0;
  int _kittyFirstUnresolvedBitWidth = 0;

  void _maybeLogKittyPlaceholderPaint(
    int placeholderCount,
    int imageCount,
    int firstLine,
    int lastLine,
    int micros,
  ) {
    // Report the graphics state whenever the window holds any image bytes or
    // placeholder cells, throttled to at most one entry per second so a busy
    // scroll does not flood the ring buffer. Logging even when the paint is
    // cheap lets a capture confirm the window is image-heavy, that the
    // viewport-bounded analysis stays cheap, and — for the "images blank after
    // reconnect" report — whether placeholder cells are present at all and
    // whether they resolve to a ready image.
    if (placeholderCount == 0 && imageCount == 0) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _kittyPlaceholderPaintLogAtMs < 1000) {
      return;
    }
    _kittyPlaceholderPaintLogAtMs = nowMs;
    DiagnosticsLogService.instance.debug(
      'terminal.graphics',
      'placeholder_paint',
      fields: {
        'placeholders': placeholderCount,
        'images': imageCount,
        'visibleRows': lastLine - firstLine + 1,
        'durationMs': (micros / 1000).round(),
        'resolved': _kittyResolvedInstances,
        'unresolved': _kittyUnresolvedInstances,
        if (_kittyUnresolvedInstances > 0) ...{
          'missId': _kittyFirstUnresolvedImageId,
          'missBits': _kittyFirstUnresolvedBitWidth,
          'heldIds': _terminal.graphics
              .heldImageSignatures()
              .keys
              .take(8)
              .join(','),
        },
      },
    );
  }

  // Cached Kitty Unicode-placeholder run resolution for steady-state frames so
  // typing/cursor/text-only repaints skip rebuilding placeholder hash maps and
  // sorting every placeholder cell on screen.
  KittyPlaceholderRunResolution? _cachedKittyPlaceholderResolution;
  Object? _cachedKittyPlaceholderBuffer;
  int _cachedKittyPlaceholderFirstLine = -1;
  int _cachedKittyPlaceholderLastLine = -1;
  int _cachedKittyPlaceholderCount = -1;
  int _cachedKittyPlaceholderImageCount = -1;
  int _cachedKittyPlaceholderRowsHash = 0;
  List<({int imageId, TerminalImage stored, int? vCols, int? vRows})>
  _cachedKittyPlaceholderImageRefs = const [];

  void _invalidateKittyPlaceholderCache() {
    _cachedKittyPlaceholderResolution = null;
    _cachedKittyPlaceholderBuffer = null;
    _cachedKittyPlaceholderImageRefs = const [];
  }

  int _hashVisibleRowsForPlaceholders(int firstLine, int lastLine) {
    const mask = 0x3FFFFFFFFFFFFFFF;
    const prime = 0x100000001b3;
    final lines = _terminal.buffer.lines;
    var hash = (0xcbf29ce484222325 ^ (lastLine - firstLine + 1)) & mask;
    for (var row = firstLine; row <= lastLine; row++) {
      final line = lines[row];
      hash = ((hash ^ identityHashCode(line)) * prime) & mask;
      hash = ((hash ^ line.revision) * prime) & mask;
    }
    return hash;
  }

  KittyPlaceholderRunResolution _resolveCachedKittyPlaceholderRuns(
    int firstLine,
    int lastLine,
  ) {
    final graphics = _terminal.graphics;
    if (!graphics.hasPlaceholders) {
      _invalidateKittyPlaceholderCache();
      return const KittyPlaceholderRunResolution();
    }
    final buffer = _terminal.buffer;
    final placeholderCount = graphics.placeholderCount;
    final imageCount = graphics.imageCount;
    final rowsHash = _hashVisibleRowsForPlaceholders(firstLine, lastLine);
    final cached = _cachedKittyPlaceholderResolution;
    if (cached != null &&
        identical(_cachedKittyPlaceholderBuffer, buffer) &&
        _cachedKittyPlaceholderFirstLine == firstLine &&
        _cachedKittyPlaceholderLastLine == lastLine &&
        _cachedKittyPlaceholderCount == placeholderCount &&
        _cachedKittyPlaceholderImageCount == imageCount &&
        _cachedKittyPlaceholderRowsHash == rowsHash) {
      var refsValid = true;
      for (final ref in _cachedKittyPlaceholderImageRefs) {
        if (!identical(graphics.imageForPlacement(ref.imageId), ref.stored)) {
          refsValid = false;
          break;
        }
        final vp = graphics.virtualPlacementById(ref.imageId);
        if (vp?.cols != ref.vCols || vp?.rows != ref.vRows) {
          refsValid = false;
          break;
        }
      }
      if (refsValid) {
        return cached;
      }
    }

    final resolution = resolveKittyPlaceholderRuns(
      _terminal,
      firstRow: firstLine,
      lastRow: lastLine,
    );
    if (resolution.unresolved.isEmpty) {
      final seenIds = <int>{};
      final refs =
          <({int imageId, TerminalImage stored, int? vCols, int? vRows})>[];
      for (final run in resolution.runs) {
        final imageId = run.stored.id;
        if (seenIds.add(imageId)) {
          final vp = graphics.virtualPlacementById(imageId);
          refs.add((
            imageId: imageId,
            stored: run.stored,
            vCols: vp?.cols,
            vRows: vp?.rows,
          ));
        }
      }
      _cachedKittyPlaceholderResolution = resolution;
      _cachedKittyPlaceholderBuffer = buffer;
      _cachedKittyPlaceholderFirstLine = firstLine;
      _cachedKittyPlaceholderLastLine = lastLine;
      _cachedKittyPlaceholderCount = placeholderCount;
      _cachedKittyPlaceholderImageCount = imageCount;
      _cachedKittyPlaceholderRowsHash = rowsHash;
      _cachedKittyPlaceholderImageRefs = refs;
    } else {
      _invalidateKittyPlaceholderCache();
    }
    return resolution;
  }

  void _paintKittyPlaceholderGraphicsImpl(
    Canvas canvas,
    Offset offset,
    int firstLine,
    int lastLine,
    double cellWidth,
    double cellHeight,
  ) {
    // Instance grouping, density/recency filtering and run merging are shared
    // with the connection preview (see `resolveKittyPlaceholderRuns`), so both
    // elect the same "current" copy of an image.
    final resolution = _resolveCachedKittyPlaceholderRuns(firstLine, lastLine);
    for (final miss in resolution.unresolved) {
      _kittyUnresolvedInstances++;
      if (_kittyFirstUnresolvedImageId == 0) {
        _kittyFirstUnresolvedImageId = miss.imageId;
        _kittyFirstUnresolvedBitWidth = miss.bitWidth;
      }
    }

    for (final run in resolution.runs) {
      _kittyResolvedInstances++;
      _visibleGraphicsImageIds.add(run.stored.id);
      final srcRect = run.src;
      final topLeft = _linePaintOffset(
        offset,
        run.cellRow,
      ).translate(run.cellCol * cellWidth, 0);
      final dstWidth = run.colSpan * cellWidth;
      if (!topLeft.dx.isFinite ||
          !topLeft.dy.isFinite ||
          !dstWidth.isFinite ||
          dstWidth <= 0 ||
          srcRect.width <= 0 ||
          srcRect.height <= 0) {
        continue;
      }
      try {
        canvas.drawImageRect(
          run.stored.image,
          srcRect,
          Rect.fromLTWH(topLeft.dx, topLeft.dy, dstWidth, cellHeight),
          _imagePaint,
        );
      } on Object catch (_) {
        // Placeholder graphics are optional terminal adornment; never let a
        // failed image draw tear down the interactive session.
      }
    }
  }

  void _paintCursor(Canvas canvas, Offset offset) {
    final cellData = _cursorCellDataAtCursor();
    if (cellData == null) {
      _painter.paintCursor(
        canvas,
        offset,
        cursorType: TerminalCursorType.block,
        hasFocus: _focusNode.hasFocus,
      );
      return;
    }

    _painter.paintReadableCursor(
      canvas,
      offset,
      cellData,
      cursorType: TerminalCursorType.block,
      hasFocus: _focusNode.hasFocus,
    );
  }

  CellData? _cursorCellDataAtCursor() {
    final cursorY = _terminal.buffer.absoluteCursorY;
    if (cursorY < 0 || cursorY >= _terminal.buffer.lines.length) {
      return null;
    }

    final line = _terminal.buffer.lines[cursorY];
    final cursorX = _terminal.buffer.cursorX;
    if (cursorX < 0 || cursorX >= line.length) {
      return null;
    }

    line.getCellData(cursorX, _cursorCellData);
    return _cursorCellData;
  }

  void _paintInlineUnderlines(
    Canvas canvas,
    Offset offset,
    int firstLine,
    int lastLine,
  ) {
    if (_inlineUnderlinesByRow.isEmpty) {
      return;
    }

    final lines = _terminal.buffer.lines;
    for (var i = firstLine; i <= lastLine; i++) {
      final lineUnderlines = _inlineUnderlinesByRow[i];
      if (lineUnderlines == null || lineUnderlines.isEmpty) {
        continue;
      }

      _painter.paintLineInlineUnderlines(
        canvas,
        _linePaintOffset(offset, i),
        lines[i],
        lineUnderlines,
      );
    }
  }

  void _paintSearchHits(
    Canvas canvas,
    Offset offset,
    int firstLine,
    int lastLine,
  ) {
    final source = _searchHits;
    final lines = _terminal.buffer.lines;
    if (source == null || lines.length == 0) {
      return;
    }
    final columnCount = _terminal.viewWidth;
    for (var i = firstLine; i <= lastLine; i++) {
      final line = lines[i];
      for (final hit in source.hitsForRow(line)) {
        final start = hit.startColumn.clamp(0, columnCount);
        final end = hit.endColumn.clamp(start, columnCount);
        if (end <= start) {
          continue;
        }
        _painter.paintSearchHit(
          canvas,
          _linePaintOffset(offset, i),
          line,
          start,
          end,
          isCurrent: hit.isCurrent,
        );
      }
    }
  }

  BufferRange? get _selectionRangeForPaint {
    final start = _selectionStartOffset;
    final end = _selectionEndOffset;
    if (registrar != null && start != null && end != null && start != end) {
      return _bufferRangeForTextOffsets(start, end);
    }
    return _controller.selection;
  }

  void _paintSelectionHandleLayers(PaintingContext context, Offset offset) {
    if (_startHandleLayerLink != null && value.startSelectionPoint != null) {
      context.pushLayer(
        LeaderLayer(
          link: _startHandleLayerLink!,
          offset: offset + value.startSelectionPoint!.localPosition,
        ),
        (context, offset) {},
        Offset.zero,
      );
    }
    if (_endHandleLayerLink != null && value.endSelectionPoint != null) {
      context.pushLayer(
        LeaderLayer(
          link: _endHandleLayerLink!,
          offset: offset + value.endSelectionPoint!.localPosition,
        ),
        (context, offset) {},
        Offset.zero,
      );
    }
  }

  void _paintComposingText(Canvas canvas, Offset offset) {
    final composingText = _composingText;
    if (composingText == null) {
      return;
    }

    final style = _painter.textStyle.toTextStyle(
      color: _painter.resolveForegroundColor(_terminal.cursor.foreground),
      backgroundColor: _painter.theme.background,
      underline: true,
    );

    final builder = ParagraphBuilder(style.getParagraphStyle());
    builder.addPlaceholder(
      offset.dx,
      _painter.cellSize.height,
      PlaceholderAlignment.middle,
    );
    builder.pushStyle(style.getTextStyle(textScaler: _painter.textScaler));
    builder.addText(composingText);

    final paragraph = builder.build();
    paragraph.layout(ParagraphConstraints(width: size.width));

    canvas.drawParagraph(paragraph, Offset(0, offset.dy));
    paragraph.dispose();
  }

  void _paintSelection(
    Canvas canvas,
    BufferRange selection,
    int firstLine,
    int lastLine,
  ) {
    final lineCount = _terminal.buffer.lines.length;
    if (lineCount == 0) {
      return;
    }
    final clampedLastLine = math.min(lastLine, lineCount - 1);
    final normalized = selection.normalized;
    final startRow = math.max(normalized.begin.y, firstLine);
    final endRow = math.min(normalized.end.y, clampedLastLine);
    if (startRow > endRow) {
      return;
    }

    final color = _painter.theme.selection;
    if (normalized is BufferRangeLine) {
      final viewWidth = _terminal.viewWidth;
      for (var row = startRow; row <= endRow; row++) {
        final start = row == normalized.begin.y ? normalized.begin.x : 0;
        final end = row == normalized.end.y ? normalized.end.x : viewWidth;
        _paintSelectionRowSpan(canvas, row, start, end, color);
      }
      return;
    }
    if (normalized is BufferRangeBlock) {
      final start = math.min(normalized.begin.x, normalized.end.x);
      final end = math.max(normalized.begin.x, normalized.end.x);
      for (var row = startRow; row <= endRow; row++) {
        _paintSelectionRowSpan(canvas, row, start, end, color);
      }
      return;
    }

    for (final segment in selection.toSegments()) {
      if (segment.line >= lineCount) {
        break;
      }

      if (segment.line < firstLine) {
        continue;
      }

      if (segment.line > clampedLastLine) {
        break;
      }

      _paintSegment(canvas, segment, color);
    }
  }

  void _paintSelectionRowSpan(
    Canvas canvas,
    int row,
    int start,
    int end,
    Color color,
  ) {
    if (end <= start) {
      return;
    }
    final startOffset = Offset(
      _paintOrigin.dx + (start * _painter.cellSize.width),
      (row * _painter.cellSize.height) + _paintLineOffset,
    );

    _painter.paintHighlight(canvas, startOffset, end - start, color);
  }

  void _paintSegment(Canvas canvas, BufferSegment segment, Color color) {
    final start = segment.start ?? 0;
    final end = segment.end ?? _terminal.viewWidth;
    _paintSelectionRowSpan(canvas, segment.line, start, end, color);
  }
}
