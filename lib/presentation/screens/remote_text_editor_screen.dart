import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/remote_file_edit_session.dart';
import '../../domain/services/remote_file_service.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/terminal_pinch_zoom_gesture_handler.dart';
import '../widgets/terminal_text_style.dart';
import '../widgets/unsaved_changes_guard.dart';
import 'remote_text_editor_conflict.dart';

const _unwrappedEditorTrailingSlack = 24.0;
const _minRemoteEditorFontSize = 8.0;
const _maxRemoteEditorFontSize = 32.0;
const _remoteEditorFontStep = 1.0;
const _remoteEditorGutterDigitSlots = 4;
const _remoteEditorGutterLeftPadding = 4.0;
const _remoteEditorGutterRightPadding = 4.0;
const _remoteTextEditorNowrapViewportKey = ValueKey<String>(
  'remoteTextEditorNowrapViewport',
);
const _remoteTextEditorStatusKey = ValueKey<String>('remoteTextEditorStatus');
const _remoteTextEditorSurfaceKey = ValueKey<String>('remoteTextEditorSurface');
const _remoteTextEditorContentTransformKey = ValueKey<String>(
  'remoteTextEditorContentTransform',
);

/// Resolves the effective text style for the remote editor.
@visibleForTesting
TextStyle resolveRemoteEditorTextStyle(
  String fontFamily, {
  required TargetPlatform platform,
  double? fontSize,
}) => resolveMonospaceTextStyle(
  fontFamily,
  platform: platform,
  fontSize: fontSize,
);

/// Clamps the remote editor font size into the supported zoom range.
@visibleForTesting
double clampRemoteEditorFontSize(num size) =>
    size.clamp(_minRemoteEditorFontSize, _maxRemoteEditorFontSize).toDouble();

/// Applies an incremental pinch delta to the displayed remote editor font size.
@visibleForTesting
double applyRemoteEditorScaleDelta(
  double currentFontSize,
  double previousScale,
  double nextScale,
) {
  final safePreviousScale = previousScale <= 0 ? 1.0 : previousScale;
  return clampRemoteEditorFontSize(
    currentFontSize * (nextScale / safePreviousScale),
  );
}

/// Resolves the transient visual scale applied while a pinch is active.
@visibleForTesting
double resolveRemoteEditorVisualScale({
  required double fontSize,
  double? pinchFontSize,
}) {
  if (pinchFontSize == null || fontSize <= 0) {
    return 1;
  }
  return pinchFontSize / fontSize;
}

/// Resolves the gutter digit slots shown by default before growing further.
@visibleForTesting
int resolveRemoteEditorGutterDigitSlots(int lineCount) =>
    math.max(_remoteEditorGutterDigitSlots, lineCount.toString().length);

TextPainter _layoutUnwrappedEditorTextSpan({
  required InlineSpan textSpan,
  required TextDirection textDirection,
  required TextScaler textScaler,
}) => TextPainter(
  text: textSpan,
  textDirection: textDirection,
  textScaler: textScaler,
)..layout();

double _measureLaidOutUnwrappedEditorContentWidth(
  TextPainter painter,
  double trailingSlack,
) => painter.width > 0 ? painter.width + trailingSlack : 0;

/// Computes the text offsets where each logical line begins.
@visibleForTesting
List<int> computeRemoteEditorLineStartOffsets(String text) {
  final lineStartOffsets = <int>[0];
  for (var index = 0; index < text.length; index++) {
    if (text.codeUnitAt(index) == 10) {
      lineStartOffsets.add(index + 1);
    }
  }
  return lineStartOffsets;
}

/// Resolves the current editor line and column using cached line starts.
@visibleForTesting
({int line, int column}) resolveRemoteEditorCaretPositionFromLineStarts({
  required String text,
  required TextSelection selection,
  required List<int> lineStartOffsets,
}) {
  final rawOffset = selection.isValid ? selection.extentOffset : 0;
  final clampedOffset = rawOffset < 0
      ? 0
      : rawOffset > text.length
      ? text.length
      : rawOffset;
  final lineIndex = _resolveRemoteEditorLineIndex(
    lineStartOffsets,
    clampedOffset,
  );
  final lineStartOffset = lineStartOffsets[lineIndex];
  return (line: lineIndex + 1, column: clampedOffset - lineStartOffset + 1);
}

/// Snackbar text for a failed save or reload: a lost connection, a missing
/// file and a refusal by the host need different fixes.
@visibleForTesting
String describeRemoteEditorFailure(Object error, {required String action}) {
  if (error is RemoteFileRefusedException) {
    return 'Could not $action. ${error.message}';
  }
  if (error is SftpStatusError && error.code == SftpStatusCode.noSuchFile) {
    return 'Could not $action. The file or its folder is no longer on the '
        'host.';
  }
  final connectionLost =
      error is SSHError ||
      (error is SftpError && error is! SftpStatusError) ||
      error is SocketException ||
      error is TimeoutException;
  return connectionLost
      ? 'Could not $action. Check the connection and try again.'
      : 'Could not $action. Check permissions and try again.';
}

/// Builds the remote text editor screen for widget and integration tests.
@visibleForTesting
Widget buildRemoteTextEditorScreenForTesting({
  required String fileName,
  required TextEditingController controller,
  required Future<void> Function(String text) onSave,
  String? filePath,
  RemoteEditorConflictHandler? conflictHandler,
  ScrollController? horizontalScrollController,
  TerminalThemeData? terminalTheme,
  String fontFamily = 'monospace',
  double initialFontSize = 14,
  RemoteEditorPreviewBuilder? previewBuilder,
}) => RemoteTextEditorScreen(
  fileName: fileName,
  filePath: filePath,
  controller: controller,
  onSave: onSave,
  conflictHandler: conflictHandler,
  horizontalScrollController: horizontalScrollController,
  terminalTheme: terminalTheme,
  fontFamily: fontFamily,
  initialFontSize: initialFontSize,
  previewBuilder: previewBuilder,
);

/// Returns the cached selection caret X from [state], or null if not yet
/// computed. For use in tests to verify cache hit/miss behaviour.
@visibleForTesting
double? cachedRemoteEditorSelectionCaretX(
  State<RemoteTextEditorScreen> state,
) => state is _RemoteTextEditorScreenState ? state._cachedCaretX : null;

/// Returns the cached selection caret extent offset from [state], or null if
/// not yet computed. For use in tests to verify cache correctness.
@visibleForTesting
int? cachedRemoteEditorSelectionCaretXExtentOffset(
  State<RemoteTextEditorScreen> state,
) => state is _RemoteTextEditorScreenState
    ? state._cachedCaretXExtentOffset
    : null;

/// Renders the editor's current text, such as a Markdown preview.
typedef RemoteEditorPreviewBuilder = Widget Function(
  BuildContext context,
  String text,
);

/// Full-screen editor used for editing remote text files over SFTP.
class RemoteTextEditorScreen extends StatefulWidget {
  /// Creates a [RemoteTextEditorScreen].
  const RemoteTextEditorScreen({
    required this.fileName,
    required this.controller,
    required this.onSave,
    required this.fontFamily,
    required this.initialFontSize,
    this.filePath,
    this.conflictHandler,
    this.horizontalScrollController,
    this.terminalTheme,
    this.previewBuilder,
    super.key,
  });

  /// File name shown in the app bar.
  final String fileName;

  /// Full remote path shown in the app bar when available.
  final String? filePath;

  /// Text controller for the editable content.
  final TextEditingController controller;

  /// Persists the edited text before the editor closes.
  final Future<void> Function(String text) onSave;

  /// Checks the host's file before [onSave] and resolves conflicts when
  /// something else changed it. Without one, saves write unconditionally.
  final RemoteEditorConflictHandler? conflictHandler;

  /// Monospace font family matching the active connection.
  final String fontFamily;

  /// Starting font size for the editor.
  final double initialFontSize;

  /// Optional external horizontal scroll controller for tests.
  final ScrollController? horizontalScrollController;

  /// Optional terminal theme to adapt the editor surface to the connection.
  final TerminalThemeData? terminalTheme;

  /// Renders the unsaved text in place of the source when the Preview
  /// toggle is on. Without one, the editor has no Preview toggle.
  final RemoteEditorPreviewBuilder? previewBuilder;

  @override
  State<RemoteTextEditorScreen> createState() => _RemoteTextEditorScreenState();
}

class _RemoteTextEditorScreenState extends State<RemoteTextEditorScreen> {
  bool _wrapLines = false;
  bool _previewing = false;
  bool _saving = false;
  late FocusNode _editorFocusNode;
  late double _fontSize;
  late ScrollController _horizontalScrollController;
  late bool _ownsHorizontalScrollController;
  final ScrollController _editorScrollController = ScrollController();
  final ScrollController _lineNumberScrollController = ScrollController();
  bool _selectionVisibilityUpdateScheduled = false;
  double _editorViewportWidth = 0;
  double? _lastPinchScale;
  double? _pinchFontSize;
  bool _isPinchZooming = false;
  String? _cachedText;
  List<int> _cachedLineStartOffsets = const [0];
  TextSelection? _cachedSelection;
  ({int line, int column}) _cachedCaretPosition = (line: 1, column: 1);
  String? _cachedMeasuredWidthText;
  double? _cachedMeasuredWidth;
  TextPainter? _cachedMeasuredTextPainter;
  TextDirection? _cachedMeasuredWidthTextDirection;
  double? _cachedMeasuredWidthTextScale;
  String? _cachedMeasuredWidthFontFamily;
  double? _cachedMeasuredWidthFontSize;
  String? _cachedCaretXText;
  String? _cachedCaretXFontFamily;
  double? _cachedCaretXFontSize;
  TextDirection? _cachedCaretXTextDirection;
  double? _cachedCaretXTextScale;
  int? _cachedCaretXExtentOffset;
  double? _cachedCaretX;
  late String _initialText;

  @override
  void initState() {
    super.initState();
    _editorFocusNode = FocusNode();
    _fontSize = clampRemoteEditorFontSize(widget.initialFontSize);
    _horizontalScrollController =
        widget.horizontalScrollController ?? ScrollController();
    _ownsHorizontalScrollController = widget.horizontalScrollController == null;
    _ensureInitialSelectionIsVisibleFromStart(widget.controller);
    _initialText = widget.controller.text;
    widget.controller.addListener(_handleControllerChanged);
    _editorScrollController.addListener(_syncLineNumberScrollOffset);
    _refreshCachedMetrics();
    _scheduleSelectionVisibilityUpdate();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _editorFocusNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(covariant RemoteTextEditorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      _ensureInitialSelectionIsVisibleFromStart(widget.controller);
      _initialText = widget.controller.text;
      widget.controller.addListener(_handleControllerChanged);
      _cachedText = null;
      _cachedSelection = null;
      _cachedMeasuredWidthText = null;
      _cachedMeasuredWidth = null;
      _cachedMeasuredTextPainter?.dispose();
      _cachedMeasuredTextPainter = null;
      _cachedCaretX = null;
      _refreshCachedMetrics();
      _scheduleSelectionVisibilityUpdate();
    }
    if (oldWidget.initialFontSize != widget.initialFontSize &&
        _pinchFontSize == null) {
      _fontSize = clampRemoteEditorFontSize(widget.initialFontSize);
    }
    if (oldWidget.horizontalScrollController !=
        widget.horizontalScrollController) {
      if (_ownsHorizontalScrollController) {
        _horizontalScrollController.dispose();
      }
      _horizontalScrollController =
          widget.horizontalScrollController ?? ScrollController();
      _ownsHorizontalScrollController =
          widget.horizontalScrollController == null;
      _scheduleSelectionVisibilityUpdate();
    }
  }

  void _ensureInitialSelectionIsVisibleFromStart(
    TextEditingController controller,
  ) {
    if (controller.selection.isValid) {
      return;
    }
    controller.selection = const TextSelection.collapsed(offset: 0);
  }

  @override
  void dispose() {
    _cachedMeasuredTextPainter?.dispose();
    widget.controller.removeListener(_handleControllerChanged);
    _editorFocusNode.dispose();
    _editorScrollController
      ..removeListener(_syncLineNumberScrollOffset)
      ..dispose();
    _lineNumberScrollController.dispose();
    if (_ownsHorizontalScrollController) {
      _horizontalScrollController.dispose();
    }
    super.dispose();
  }

  int get _lineCount => _cachedLineStartOffsets.length;

  ({int line, int column}) get _caretPosition => _cachedCaretPosition;

  bool get _hasUnsavedChanges => widget.controller.text != _initialText;

  void _refreshCachedMetrics() {
    final text = widget.controller.text;
    final selection = widget.controller.selection;
    final textChanged = !identical(_cachedText, text);
    final selectionChanged = _cachedSelection != selection;

    if (!textChanged && !selectionChanged) {
      return;
    }

    if (textChanged) {
      _cachedLineStartOffsets = _updateRemoteEditorLineStartOffsets(
        previousText: _cachedText,
        nextText: text,
        previousLineStartOffsets: _cachedLineStartOffsets,
      );
      _cachedText = text;
    }

    if (textChanged || selectionChanged) {
      _cachedSelection = selection;
      _cachedCaretPosition = resolveRemoteEditorCaretPositionFromLineStarts(
        text: text,
        selection: selection,
        lineStartOffsets: _cachedLineStartOffsets,
      );
    }
  }

  void _handleControllerChanged() {
    if (!mounted) {
      return;
    }
    _refreshCachedMetrics();
    setState(() {});
    _scheduleSelectionVisibilityUpdate();
  }

  Future<void> _save() async {
    if (_saving) {
      return;
    }
    final savedText = widget.controller.text;
    setState(() => _saving = true);
    try {
      final conflictHandler = widget.conflictHandler;
      if (conflictHandler == null) {
        await widget.onSave(savedText);
      } else if (!await _saveChecked(conflictHandler, savedText)) {
        return;
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _initialText = savedText;
        _saving = false;
      });
      _popAfterSave(true);
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'sftp.editor',
        'save_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        setState(() => _saving = false);
        _showSnackBar(
          describeRemoteEditorFailure(error, action: 'save changes'),
        );
      }
    }
  }

  /// Saves over the host's file when the check finds it unchanged and asks
  /// first otherwise. Returns whether the original file was written.
  Future<bool> _saveChecked(
    RemoteEditorConflictHandler handler,
    String text,
  ) async {
    for (var attempt = 1; ; attempt++) {
      final checked = await handler.checkForChanges();
      if (!mounted) {
        return false;
      }
      // After repeated moves under the save, ask instead of retrying
      // unattended. Any other result still picks the dialog, so a missing
      // file is never offered a reload.
      final change = attempt > 3 && checked == RemoteFileChange.unchanged
          ? RemoteFileChange.modified
          : checked;
      try {
        if (change == RemoteFileChange.unchanged) {
          await widget.onSave(text);
          return true;
        }
        if (!await _resolveRemoteChange(handler, change, text)) {
          return false;
        }
        if (change == RemoteFileChange.deleted) {
          await handler.recreate(text);
        } else {
          await handler.overwrite(text);
        }
        return true;
      } on RemoteFileChangedDuringSaveException {
        // The file moved between the check and the write, or a deleted file
        // came back. Check again so an identical rewrite still saves without
        // a prompt and a real change gets the dialog.
        if (!mounted) {
          return false;
        }
      }
    }
  }

  void _popAfterSave(Object result) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _hasUnsavedChanges) {
        return;
      }
      // A link in the preview can open a page above the editor while it
      // saves; close the editor's own route, not whatever is on top.
      final route = ModalRoute.of(context);
      final navigator = Navigator.of(context);
      if (route == null || route.isCurrent) {
        navigator.pop(result);
      } else {
        navigator.removeRoute(route, result);
      }
    });
  }

  void _showSnackBar(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Asks how to save over a file that changed on the host and carries out a
  /// reload or copy. Returns whether the caller should write over the file.
  Future<bool> _resolveRemoteChange(
    RemoteEditorConflictHandler handler,
    RemoteFileChange change,
    String text,
  ) async {
    final choice = await showRemoteEditorConflictDialog(
      context,
      fileName: widget.fileName,
      change: change,
    );
    DiagnosticsLogService.instance.info(
      'sftp.editor',
      'save_conflict',
      fields: {'change': change.name, 'choice': choice?.name ?? 'cancel'},
    );
    if (!mounted) {
      return false;
    }
    switch (choice) {
      case RemoteEditorConflictChoice.overwrite:
        return true;
      case RemoteEditorConflictChoice.saveCopy:
        await _saveCopy(handler, text);
      case RemoteEditorConflictChoice.reload:
        await _reload(handler);
      case null:
        setState(() => _saving = false);
    }
    return false;
  }

  Future<void> _saveCopy(
    RemoteEditorConflictHandler handler,
    String text,
  ) async {
    try {
      final copyName = await handler.saveCopy(text);
      if (!mounted) {
        return;
      }
      // The edits are safe in the copy, so leaving needs no confirmation.
      setState(() {
        _initialText = text;
        _saving = false;
      });
      _popAfterSave(RemoteEditorSavedCopy(copyName));
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'sftp.editor',
        'save_copy_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        setState(() => _saving = false);
        _showSnackBar(
          describeRemoteEditorFailure(error, action: 'save a copy'),
        );
      }
    }
  }

  Future<void> _reload(RemoteEditorConflictHandler handler) async {
    if (_hasUnsavedChanges && !await confirmRemoteEditorReload(context)) {
      if (mounted) {
        setState(() => _saving = false);
      }
      return;
    }
    try {
      final text = await handler.reload();
      if (!mounted) {
        return;
      }
      final offset = widget.controller.selection.isValid
          ? math.min(widget.controller.selection.extentOffset, text.length)
          : 0;
      widget.controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: offset),
      );
      setState(() {
        _initialText = text;
        _saving = false;
      });
      _showSnackBar('Loaded the host version of "${widget.fileName}"');
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'sftp.editor',
        'reload_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        setState(() => _saving = false);
        _showSnackBar(
          error is RemoteEditorReloadBlockedException
              ? error.message
              : describeRemoteEditorFailure(error, action: 'reload the file'),
        );
      }
    }
  }

  void _syncLineNumberScrollOffset() {
    if (!_lineNumberScrollController.hasClients) {
      return;
    }
    final maxOffset = _lineNumberScrollController.position.maxScrollExtent;
    final targetOffset = _editorScrollController.offset.clamp(0.0, maxOffset);
    if ((_lineNumberScrollController.offset - targetOffset).abs() < 0.5) {
      return;
    }
    _lineNumberScrollController.jumpTo(targetOffset);
  }

  void _scheduleSelectionVisibilityUpdate() {
    if (_wrapLines ||
        !mounted ||
        _selectionVisibilityUpdateScheduled ||
        _editorViewportWidth <= 0) {
      return;
    }
    _selectionVisibilityUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _selectionVisibilityUpdateScheduled = false;
      if (!mounted ||
          _wrapLines ||
          !_horizontalScrollController.hasClients ||
          !_editorScrollController.hasClients) {
        return;
      }
      _ensureSelectionVisible();
    });
  }

  void _ensureSelectionVisible() {
    final selection = widget.controller.selection;
    if (!selection.isValid || _editorViewportWidth <= 0) {
      return;
    }
    final editorStyle = _buildEditorTextStyle(
      Theme.of(context),
      widget.terminalTheme,
    );
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final measuredTextPainter = _layoutUnwrappedContentTextPainter(
      context,
      editorStyle,
    );
    final caretX = _resolveCaretX(
      painter: measuredTextPainter,
      selection: selection,
      style: editorStyle,
      textDirection: textDirection,
      textScale: textScaler.scale(1),
    );
    final currentOffset = _horizontalScrollController.offset;
    final viewportEnd = currentOffset + _editorViewportWidth;
    const trailingSlack = _unwrappedEditorTrailingSlack;
    final caretLeadingEdge = caretX > trailingSlack
        ? caretX - trailingSlack
        : 0.0;
    final caretTrailingEdge = caretX + trailingSlack;
    final double targetOffset;
    if (caretLeadingEdge < currentOffset) {
      targetOffset = caretLeadingEdge;
    } else if (caretTrailingEdge > viewportEnd) {
      targetOffset = caretTrailingEdge - _editorViewportWidth;
    } else {
      return;
    }
    final clampedOffset = targetOffset.clamp(
      0.0,
      _horizontalScrollController.position.maxScrollExtent,
    );
    if ((clampedOffset - currentOffset).abs() < 0.5) {
      return;
    }
    _horizontalScrollController.jumpTo(clampedOffset);
  }

  void _updateEditorViewportWidth(double viewportWidth) {
    if ((_editorViewportWidth - viewportWidth).abs() < 0.5) {
      return;
    }
    _editorViewportWidth = viewportWidth;
    _scheduleSelectionVisibilityUpdate();
  }

  void _changeFontSize(double delta) {
    final nextFontSize = clampRemoteEditorFontSize(_fontSize + delta);
    if ((_fontSize - nextFontSize).abs() < 0.01) {
      return;
    }
    setState(() {
      _fontSize = nextFontSize;
      _pinchFontSize = null;
      _lastPinchScale = null;
      _isPinchZooming = false;
    });
    _scheduleSelectionVisibilityUpdate();
  }

  void _handleEditorScaleStart() {
    _pinchFontSize = _fontSize;
    _lastPinchScale = 1;
    _isPinchZooming = false;
  }

  void _handleEditorScaleUpdate(double scale) {
    final displayedFontSize = _pinchFontSize ?? _fontSize;
    final previousScale = _lastPinchScale ?? 1;
    final nextPinchFontSize = applyRemoteEditorScaleDelta(
      displayedFontSize,
      previousScale,
      scale,
    );
    if (_isPinchZooming &&
        (displayedFontSize - nextPinchFontSize).abs() < 0.01) {
      return;
    }

    setState(() {
      _isPinchZooming = true;
      _pinchFontSize = nextPinchFontSize;
      _lastPinchScale = scale;
    });
  }

  void _handleEditorScaleEnd() {
    final nextFontSize = clampRemoteEditorFontSize(_pinchFontSize ?? _fontSize);
    final didChange = (_fontSize - nextFontSize).abs() >= 0.01;
    setState(() {
      _fontSize = nextFontSize;
      _pinchFontSize = null;
      _isPinchZooming = false;
      _lastPinchScale = null;
    });
    if (didChange) {
      _scheduleSelectionVisibilityUpdate();
    }
  }

  void _togglePreview() {
    final previewing = !_previewing;
    if (previewing) {
      _editorFocusNode.unfocus();
    }
    setState(() => _previewing = previewing);
    if (!previewing) {
      _scheduleSelectionVisibilityUpdate();
    }
  }

  bool _showDesktopZoomButtons(TargetPlatform platform) => switch (platform) {
    TargetPlatform.windows ||
    TargetPlatform.macOS ||
    TargetPlatform.linux => true,
    _ => false,
  };

  TextStyle _buildEditorTextStyle(
    ThemeData theme,
    TerminalThemeData? terminalTheme,
  ) {
    final colors = _resolveEditorColors(theme, terminalTheme);
    return resolveRemoteEditorTextStyle(
      widget.fontFamily,
      platform: theme.platform,
      fontSize: _fontSize,
    ).copyWith(
      inherit: false,
      color: colors.foreground,
      height: 1.35,
      letterSpacing: 0,
      textBaseline: TextBaseline.alphabetic,
      wordSpacing: 0,
    );
  }

  InlineSpan _buildMeasuredTextSpan(BuildContext context, TextStyle style) =>
      widget.controller.buildTextSpan(
        context: context,
        style: style,
        withComposing: false,
      );

  double _measureLineHeight(BuildContext context, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: '0', style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final height = painter.height;
    painter.dispose();
    return height;
  }

  double _resolveGutterWidth(BuildContext context, TextStyle style) {
    final digits = resolveRemoteEditorGutterDigitSlots(_lineCount);
    final painter = TextPainter(
      text: TextSpan(text: ''.padRight(digits, '8'), style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width +
        _remoteEditorGutterLeftPadding +
        _remoteEditorGutterRightPadding;
  }

  TextPainter _layoutUnwrappedContentTextPainter(
    BuildContext context,
    TextStyle style,
  ) {
    final text = widget.controller.text;
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final textScale = textScaler.scale(1);

    if (_cachedMeasuredTextPainter != null &&
        _cachedMeasuredWidth != null &&
        identical(_cachedMeasuredWidthText, text) &&
        _cachedMeasuredWidthTextDirection == textDirection &&
        _cachedMeasuredWidthTextScale == textScale &&
        _cachedMeasuredWidthFontFamily == style.fontFamily &&
        _cachedMeasuredWidthFontSize == style.fontSize) {
      return _cachedMeasuredTextPainter!;
    }

    final painter = _layoutUnwrappedEditorTextSpan(
      textSpan: _buildMeasuredTextSpan(context, style),
      textDirection: textDirection,
      textScaler: textScaler,
    );
    _cachedMeasuredWidthText = text;
    _cachedMeasuredWidth = _measureLaidOutUnwrappedEditorContentWidth(
      painter,
      _unwrappedEditorTrailingSlack,
    );
    _cachedMeasuredTextPainter?.dispose();
    _cachedMeasuredTextPainter = painter;
    _cachedMeasuredWidthTextDirection = textDirection;
    _cachedMeasuredWidthTextScale = textScale;
    _cachedMeasuredWidthFontFamily = style.fontFamily;
    _cachedMeasuredWidthFontSize = style.fontSize;
    return painter;
  }

  double _measureUnwrappedContentWidth(BuildContext context, TextStyle style) {
    _layoutUnwrappedContentTextPainter(context, style);
    return _cachedMeasuredWidth!;
  }

  /// Returns the caret's horizontal pixel position, caching the result when
  /// text identity, style, direction, scale, and extent offset are unchanged.
  double _resolveCaretX({
    required TextPainter painter,
    required TextSelection selection,
    required TextStyle style,
    required TextDirection textDirection,
    required double textScale,
  }) {
    final text = widget.controller.text;
    final extentOffset = selection.extentOffset.clamp(0, text.length);
    if (_cachedCaretX != null &&
        identical(_cachedCaretXText, text) &&
        _cachedCaretXFontFamily == style.fontFamily &&
        _cachedCaretXFontSize == style.fontSize &&
        _cachedCaretXTextDirection == textDirection &&
        _cachedCaretXTextScale == textScale &&
        _cachedCaretXExtentOffset == extentOffset) {
      return _cachedCaretX!;
    }
    final caretX = painter
        .getOffsetForCaret(TextPosition(offset: extentOffset), Rect.zero)
        .dx;
    _cachedCaretXText = text;
    _cachedCaretXFontFamily = style.fontFamily;
    _cachedCaretXFontSize = style.fontSize;
    _cachedCaretXTextDirection = textDirection;
    _cachedCaretXTextScale = textScale;
    _cachedCaretXExtentOffset = extentOffset;
    _cachedCaretX = caretX;
    return caretX;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = _resolveEditorColors(theme, widget.terminalTheme);
    final editorTextStyle = _buildEditorTextStyle(theme, widget.terminalTheme);
    final displayedFontSize = _pinchFontSize ?? _fontSize;
    final editorVisualScale = resolveRemoteEditorVisualScale(
      fontSize: _fontSize,
      pinchFontSize: _pinchFontSize,
    );
    final lineHeight = _measureLineHeight(context, editorTextStyle);
    final caretPosition = _caretPosition;
    final previewBuilder = widget.previewBuilder;
    final previewing = _previewing && previewBuilder != null;
    // One title for both modes; the toggle says which one is showing.
    final title = 'Edit ${widget.filePath ?? widget.fileName}';

    return Theme(
      data: theme.copyWith(
        scaffoldBackgroundColor: colors.background,
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: colors.cursor,
          selectionColor: colors.selection,
          selectionHandleColor: colors.cursor,
        ),
        appBarTheme: theme.appBarTheme.copyWith(
          backgroundColor: colors.background,
          foregroundColor: colors.foreground,
        ),
      ),
      child: PopScope(
        canPop: !_saving,
        child: UnsavedChangesGuard(
          hasUnsavedChanges: !_saving && _hasUnsavedChanges,
          child: Scaffold(
            backgroundColor: colors.background,
            appBar: VerticalBarAppBar(
              AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: 'Close editor',
                  onPressed: _saving
                      ? null
                      : () => unawaited(Navigator.of(context).maybePop()),
                ),
                title: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Text(title),
                ),
                actions: [
                  if (previewBuilder != null)
                    IconButton(
                      onPressed: _togglePreview,
                      isSelected: previewing,
                      icon: const Icon(Icons.visibility_outlined),
                      selectedIcon: const Icon(Icons.code),
                      tooltip: previewing ? 'Show source' : 'Preview',
                    ),
                  if (!previewing && _showDesktopZoomButtons(theme.platform))
                    IconButton(
                      onPressed: _fontSize <= _minRemoteEditorFontSize
                          ? null
                          : () => _changeFontSize(-_remoteEditorFontStep),
                      icon: const Icon(Icons.zoom_out),
                      tooltip: 'Zoom out',
                    ),
                  if (!previewing)
                    IconButton(
                      onPressed: () {
                        setState(() {
                          _wrapLines = !_wrapLines;
                        });
                        if (!_wrapLines) {
                          _scheduleSelectionVisibilityUpdate();
                        }
                      },
                      icon: Icon(_wrapLines ? Icons.wrap_text : Icons.segment),
                      tooltip: _wrapLines
                          ? 'Disable line wrap'
                          : 'Enable line wrap',
                    ),
                  if (!previewing && _showDesktopZoomButtons(theme.platform))
                    IconButton(
                      onPressed: _fontSize >= _maxRemoteEditorFontSize
                          ? null
                          : () => _changeFontSize(_remoteEditorFontStep),
                      icon: const Icon(Icons.zoom_in),
                      tooltip: 'Zoom in',
                    ),
                  TextButton(
                    onPressed: _saving ? null : _save,
                    child: const Text('Save'),
                  ),
                ],
              ),
            ),
            body: Stack(
              // The editor reports no size while it is offstage, so the
              // body takes the whole space rather than sizing to it.
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: previewing,
                  child: TickerMode(
                    enabled: !previewing,
                    child: _buildEditorBody(
                      context,
                      theme: theme,
                      colors: colors,
                      editorTextStyle: editorTextStyle,
                      editorVisualScale: editorVisualScale,
                      lineHeight: lineHeight,
                      caretPosition: caretPosition,
                      displayedFontSize: displayedFontSize,
                    ),
                  ),
                ),
                if (previewing)
                  Positioned.fill(
                    child: ColoredBox(
                      color: theme.colorScheme.surface,
                      child: previewBuilder(context, widget.controller.text),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEditorBody(
    BuildContext context, {
    required ThemeData theme,
    required _RemoteEditorColors colors,
    required TextStyle editorTextStyle,
    required double editorVisualScale,
    required double lineHeight,
    required ({int line, int column}) caretPosition,
    required double displayedFontSize,
  }) => SafeArea(
    top: false,
    bottom: false,
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: SizedBox.expand(
        child: ClipRect(
          key: _remoteTextEditorSurfaceKey,
          child: ColoredBox(
            color: colors.background,
            child: Column(
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final gutterWidth = _wrapLines
                          ? 0.0
                          : _resolveGutterWidth(context, editorTextStyle);
                      final viewportWidth = constraints.maxWidth > gutterWidth
                          ? constraints.maxWidth - gutterWidth
                          : 0.0;
                      _updateEditorViewportWidth(viewportWidth);

                      final editor = TextField(
                        controller: widget.controller,
                        readOnly: _saving,
                        focusNode: _editorFocusNode,
                        expands: true,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        textAlignVertical: TextAlignVertical.top,
                        style: editorTextStyle,
                        scrollController: _editorScrollController,
                        scrollPhysics: const ClampingScrollPhysics(),
                        strutStyle: StrutStyle.fromTextStyle(
                          editorTextStyle,
                          forceStrutHeight: true,
                        ),
                        decoration: null,
                      );

                      final editorPane = _wrapLines
                          ? SizedBox(
                              width: viewportWidth,
                              height: constraints.maxHeight,
                              child: editor,
                            )
                          : _buildNowrapEditorPane(
                              context,
                              constraints.maxHeight,
                              viewportWidth,
                              editorTextStyle,
                              editor,
                            );

                      return Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                        child: TerminalPinchZoomGestureHandler(
                          onPinchStart: _handleEditorScaleStart,
                          onPinchUpdate: _handleEditorScaleUpdate,
                          onPinchEnd: _handleEditorScaleEnd,
                          child: Transform.scale(
                            key: _remoteTextEditorContentTransformKey,
                            alignment: Alignment.topLeft,
                            scale: editorVisualScale,
                            child: Row(
                              children: [
                                if (!_wrapLines)
                                  Container(
                                    width: gutterWidth,
                                    height: constraints.maxHeight,
                                    padding: const EdgeInsets.only(
                                      left: _remoteEditorGutterLeftPadding,
                                      right: _remoteEditorGutterRightPadding,
                                    ),
                                    color: colors.gutterBackground,
                                    child: IgnorePointer(
                                      child: ListView.builder(
                                        controller: _lineNumberScrollController,
                                        physics:
                                            const NeverScrollableScrollPhysics(),
                                        itemCount: _lineCount,
                                        itemExtent: lineHeight,
                                        itemBuilder: (context, index) => Align(
                                          alignment: Alignment.centerRight,
                                          child: Text(
                                            '${index + 1}',
                                            style: editorTextStyle.copyWith(
                                              color: colors.gutterForeground,
                                            ),
                                            strutStyle:
                                                StrutStyle.fromTextStyle(
                                                  editorTextStyle,
                                                  forceStrutHeight: true,
                                                ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                Expanded(child: editorPane),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                Container(
                  key: _remoteTextEditorStatusKey,
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  color: colors.statusBackground,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    runSpacing: 8,
                    spacing: 16,
                    children: [
                      Text(
                        'Line ${caretPosition.line}, Column ${caretPosition.column}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.statusForeground,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        _wrapLines ? 'Wrap on' : 'Wrap off',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.statusForeground,
                        ),
                      ),
                      Text(
                        '${displayedFontSize.toStringAsFixed(0)} pt',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.statusForeground,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildNowrapEditorPane(
    BuildContext context,
    double height,
    double viewportWidth,
    TextStyle editorTextStyle,
    Widget editor,
  ) {
    final measuredContentWidth = _measureUnwrappedContentWidth(
      context,
      editorTextStyle,
    );
    final contentWidth = measuredContentWidth > viewportWidth
        ? measuredContentWidth
        : viewportWidth;

    return SizedBox(
      key: _remoteTextEditorNowrapViewportKey,
      width: viewportWidth,
      height: height,
      child: ClipRect(
        child: Scrollbar(
          controller: _horizontalScrollController,
          thumbVisibility: true,
          notificationPredicate: (notification) =>
              notification.metrics.axis == Axis.horizontal,
          child: SingleChildScrollView(
            controller: _horizontalScrollController,
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            child: SizedBox(width: contentWidth, height: height, child: editor),
          ),
        ),
      ),
    );
  }
}

class _RemoteEditorColors {
  const _RemoteEditorColors({
    required this.background,
    required this.foreground,
    required this.cursor,
    required this.selection,
    required this.gutterBackground,
    required this.gutterForeground,
    required this.statusBackground,
    required this.statusForeground,
  });

  final Color background;
  final Color foreground;
  final Color cursor;
  final Color selection;
  final Color gutterBackground;
  final Color gutterForeground;
  final Color statusBackground;
  final Color statusForeground;
}

_RemoteEditorColors _resolveEditorColors(
  ThemeData theme,
  TerminalThemeData? terminalTheme,
) {
  final colorScheme = theme.colorScheme;
  if (terminalTheme == null) {
    final foreground = colorScheme.onSurface;
    return _RemoteEditorColors(
      background: colorScheme.surface,
      foreground: foreground,
      cursor: colorScheme.primary,
      selection: colorScheme.primary.withAlpha(60),
      gutterBackground: colorScheme.surfaceContainerHighest,
      gutterForeground: colorScheme.onSurfaceVariant,
      statusBackground: colorScheme.surfaceContainerHigh,
      statusForeground: foreground,
    );
  }

  final surfaceBase = Color.alphaBlend(
    terminalTheme.background.withAlpha(244),
    colorScheme.surface,
  );
  final gutterBackground = Color.alphaBlend(
    terminalTheme.background.withAlpha(220),
    colorScheme.surfaceContainerHighest,
  );
  final statusBackground = Color.alphaBlend(
    terminalTheme.cursor.withAlpha(18),
    surfaceBase,
  );

  return _RemoteEditorColors(
    background: surfaceBase,
    foreground: terminalTheme.foreground,
    cursor: terminalTheme.cursor,
    selection: terminalTheme.readableSelection,
    gutterBackground: gutterBackground,
    gutterForeground: terminalTheme.foreground.withAlpha(170),
    statusBackground: statusBackground,
    statusForeground: terminalTheme.foreground.withAlpha(235),
  );
}

int _resolveRemoteEditorLineIndex(List<int> lineStartOffsets, int textOffset) {
  var low = 0;
  var high = lineStartOffsets.length;

  while (low < high) {
    final mid = low + ((high - low) >> 1);
    if (lineStartOffsets[mid] <= textOffset) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }

  return math.max(0, low - 1);
}

List<int> _updateRemoteEditorLineStartOffsets({
  required String? previousText,
  required String nextText,
  required List<int> previousLineStartOffsets,
}) {
  if (previousText == nextText && previousLineStartOffsets.isNotEmpty) {
    return previousLineStartOffsets;
  }
  return computeRemoteEditorLineStartOffsets(nextText);
}
