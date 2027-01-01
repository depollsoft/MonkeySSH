import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../app/theme.dart';

import '../../domain/models/terminal_theme.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/remote_file_edit_session.dart';
import '../../domain/services/remote_file_service.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/terminal_pinch_zoom_gesture_handler.dart';
import '../widgets/terminal_text_style.dart';
import '../widgets/unsaved_changes_guard.dart';
import 'remote_text_editor_conflict.dart';
import 'sftp_browser_logic.dart' show isHtmlFileName, maxSftpWholeTextBytes;

part 'remote_text_editor_pages.dart';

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
  bool isNewFile = false,
  RemoteEditorConflictHandler? conflictHandler,
  ScrollController? horizontalScrollController,
  TerminalThemeData? terminalTheme,
  String fontFamily = 'monospace',
  double initialFontSize = 14,
  RemoteEditorPreviewBuilder? previewBuilder,
}) => RemoteTextEditorScreen(
  fileName: fileName,
  filePath: filePath,
  isNewFile: isNewFile,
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
    this.isNewFile = false,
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

  /// Whether this file is being created and has not been saved to the host yet.
  final bool isNewFile;

  /// Holds the text being edited, limited to the visible page for large files.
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
  // Keep the same draft across rebuilds. The HTML WebView is keyed by the
  // text object, so joining pages in build would reset its navigation.
  String? _previewText;
  bool _saving = false;
  late bool _isNewFile;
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
  int _cachedLongestLineStart = 0;
  int _cachedLongestLineEnd = 0;
  int _cachedLongestNonAsciiStart = -1;
  int _cachedLongestNonAsciiEnd = -1;
  String _cachedLongestLine = '';
  String _cachedLongestNonAsciiLine = '';
  TextSelection? _cachedSelection;
  ({int line, int column}) _cachedCaretPosition = (line: 1, column: 1);
  bool _lastHasUnsavedChanges = false;
  int _lastLineCount = 1;
  String _lastLongestLine = '';
  String _lastLongestNonAsciiLine = '';
  String? _cachedMeasuredWidthText;
  double? _cachedMeasuredWidth;
  TextDirection? _cachedMeasuredWidthTextDirection;
  double? _cachedMeasuredWidthTextScale;
  String? _cachedMeasuredWidthFontFamily;
  double? _cachedMeasuredWidthFontSize;
  ({
    String? fontFamily,
    double? fontSize,
    double? height,
    TextDirection textDirection,
    TextScaler textScaler,
    double lineHeight,
  })?
  _cachedLineHeight;
  ({
    int digits,
    String? fontFamily,
    double? fontSize,
    TextDirection textDirection,
    TextScaler textScaler,
    double width,
  })?
  _cachedGutterWidth;
  String? _cachedCaretXText;
  String? _cachedCaretXFontFamily;
  double? _cachedCaretXFontSize;
  TextDirection? _cachedCaretXTextDirection;
  double? _cachedCaretXTextScale;
  int? _cachedCaretXExtentOffset;
  double? _cachedCaretX;
  late List<String> _pages;
  late List<String> _savedPages;
  int _pageIndex = 0;

  /// Keeps the field, with its undo history and scroll position, when it moves
  /// between the wrapped and unwrapped layouts. A reload or page change starts
  /// afresh.
  GlobalKey _editorFieldKey = GlobalKey();
  int _lineOffset = 0;
  int _columnOffset = 0;

  @override
  void initState() {
    super.initState();
    _isNewFile = widget.isNewFile;
    _editorFocusNode = FocusNode();
    _fontSize = clampRemoteEditorFontSize(widget.initialFontSize);
    _horizontalScrollController =
        widget.horizontalScrollController ?? ScrollController();
    _ownsHorizontalScrollController = widget.horizontalScrollController == null;
    _loadDocument(widget.controller.text);
    widget.controller.addListener(_handleControllerChanged);
    _editorScrollController.addListener(_syncLineNumberScrollOffset);
    _refreshCachedMetrics();
    _lastHasUnsavedChanges = _hasUnsavedChanges;
    _lastLineCount = _lineCount;
    _lastLongestLine = _cachedLongestLine;
    _lastLongestNonAsciiLine = _cachedLongestNonAsciiLine;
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
      _loadDocument(widget.controller.text);
      _isNewFile = widget.isNewFile;
      widget.controller.addListener(_handleControllerChanged);
      _cachedText = null;
      _cachedSelection = null;
      _cachedMeasuredWidthText = null;
      _cachedMeasuredWidth = null;
      _cachedCaretX = null;
      _refreshCachedMetrics();
      _lastHasUnsavedChanges = _hasUnsavedChanges;
      _lastLineCount = _lineCount;
      _lastLongestLine = _cachedLongestLine;
      _lastLongestNonAsciiLine = _cachedLongestNonAsciiLine;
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

  void _loadDocument(String text, {bool reload = false}) {
    _pages = _splitEditorText(text);
    _savedPages = List.of(_pages);
    _editorFieldKey = GlobalKey();
    if (_previewText != null) {
      _previewText = _previewBuilder == null ? null : text;
    }
    final controller = widget.controller;
    if (_paged || _pageIndex != 0) {
      _showPage(0);
    } else if (reload || !controller.selection.isValid) {
      final offset = controller.selection.isValid
          ? math.min(controller.selection.extentOffset, text.length)
          : 0;
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: offset),
      );
    }
  }

  void _showPage(int index) {
    _pageIndex = index;
    _editorFieldKey = GlobalKey();
    final start = _editorPageStart(_pages, index);
    _lineOffset = start.line;
    _columnOffset = start.column;
    if (_editorScrollController.hasClients) {
      _editorScrollController.jumpTo(0);
    }
    if (_horizontalScrollController.hasClients) {
      _horizontalScrollController.jumpTo(0);
    }
    widget.controller.value = TextEditingValue(
      text: _pages[index],
      selection: const TextSelection.collapsed(offset: 0),
    );
  }

  @override
  void dispose() {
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

  bool get _paged => _pages.length > 1;

  // The embedded browser accepts the whole HTML draft up to the file limit.
  // Markdown still needs the smaller, single-page rendering limit.
  RemoteEditorPreviewBuilder? get _previewBuilder =>
      _paged && !isHtmlFileName(widget.fileName) ? null : widget.previewBuilder;

  String get _documentText => _paged ? _pages.join() : _pages.single;

  int get _lineCount => _cachedLineStartOffsets.length;

  ({int line, int column}) get _caretPosition => (
    line: _lineOffset + _cachedCaretPosition.line,
    column:
        _cachedCaretPosition.column +
        (_cachedCaretPosition.line == 1 ? _columnOffset : 0),
  );

  bool get _hasUnsavedChanges => !listEquals(_pages, _savedPages);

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
      _updateLongestLineBounds(text, _cachedLineStartOffsets);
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

  void _updateLongestLineBounds(String text, List<int> lineStarts) {
    var longestStart = 0;
    var longestEnd = 0;
    var longestLen = -1;
    var longestNonAsciiStart = -1;
    var longestNonAsciiEnd = -1;
    var longestNonAsciiWeightedLen = -1;
    final lineCount = lineStarts.length;
    for (var i = 0; i < lineCount; i++) {
      final start = lineStarts[i];
      var end = i + 1 < lineCount ? lineStarts[i + 1] - 1 : text.length;
      if (end > start && text.codeUnitAt(end - 1) == 13) {
        end--;
      }
      final len = end - start;
      if (len > longestLen) {
        longestLen = len;
        longestStart = start;
        longestEnd = end;
      }
      // Weight non-ASCII code units as double-width so same-length wide-glyph
      // edits (e.g. 'aあ' -> 'いあ') still win as the widest non-ASCII line.
      if (len * 2 > longestNonAsciiWeightedLen) {
        var nonAsciiCount = 0;
        for (var j = start; j < end; j++) {
          if (text.codeUnitAt(j) > 0x7F) {
            nonAsciiCount++;
          }
        }
        if (nonAsciiCount > 0) {
          final weightedLen = len + nonAsciiCount;
          if (weightedLen > longestNonAsciiWeightedLen) {
            longestNonAsciiWeightedLen = weightedLen;
            longestNonAsciiStart = start;
            longestNonAsciiEnd = end;
          }
        }
      }
    }
    _cachedLongestLineStart = longestStart;
    _cachedLongestLineEnd = longestEnd;
    _cachedLongestNonAsciiStart = longestNonAsciiStart;
    _cachedLongestNonAsciiEnd = longestNonAsciiEnd;
    _cachedLongestLine = longestEnd > longestStart
        ? text.substring(longestStart, longestEnd)
        : '';
    _cachedLongestNonAsciiLine =
        longestNonAsciiStart >= 0 && longestNonAsciiEnd > longestNonAsciiStart
        ? text.substring(longestNonAsciiStart, longestNonAsciiEnd)
        : '';
  }

  void _handleControllerChanged() {
    if (!mounted) {
      return;
    }
    final text = widget.controller.text;
    if (_pages[_pageIndex] != text) {
      _pages[_pageIndex] = text;
      if (_previewText != null) _previewText = _documentText;
    }
    _refreshCachedMetrics();
    final unsaved = _hasUnsavedChanges;
    final lineCount = _lineCount;
    final longestLine = _cachedLongestLine;
    final longestNonAsciiLine = _cachedLongestNonAsciiLine;
    final needsScreenRebuild =
        _previewText != null ||
        unsaved != _lastHasUnsavedChanges ||
        lineCount != _lastLineCount ||
        (!_wrapLines &&
            (longestLine != _lastLongestLine ||
                longestNonAsciiLine != _lastLongestNonAsciiLine));
    _lastHasUnsavedChanges = unsaved;
    _lastLineCount = lineCount;
    _lastLongestLine = longestLine;
    _lastLongestNonAsciiLine = longestNonAsciiLine;
    if (needsScreenRebuild) {
      setState(() {});
    }
    _scheduleSelectionVisibilityUpdate();
  }

  Future<void> _save() async {
    if (_saving) {
      return;
    }
    // Freeze the page references before the asynchronous conflict check.
    final savedPages = List.of(_pages);
    setState(() => _saving = true);
    try {
      final conflictHandler = widget.conflictHandler;
      if (conflictHandler == null) {
        await widget.onSave(savedPages.join());
      } else if (!await _saveChecked(conflictHandler, savedPages)) {
        return;
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _savedPages = savedPages;
        _lastHasUnsavedChanges = _hasUnsavedChanges;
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
    List<String> pages,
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
          await widget.onSave(pages.join());
          return true;
        }
        if (!await _resolveRemoteChange(handler, change, pages)) {
          return false;
        }
        if (change == RemoteFileChange.deleted) {
          await handler.recreate(pages.join());
        } else {
          await handler.overwrite(pages.join());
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
    List<String> pages,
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
        await _saveCopy(handler, pages);
      case RemoteEditorConflictChoice.reload:
        await _reload(handler);
      case null:
        setState(() => _saving = false);
    }
    return false;
  }

  Future<void> _saveCopy(
    RemoteEditorConflictHandler handler,
    List<String> pages,
  ) async {
    try {
      final copyName = await handler.saveCopy(pages.join());
      if (!mounted) {
        return;
      }
      // The edits are safe in the copy, so leaving needs no confirmation.
      setState(() {
        _savedPages = pages;
        _lastHasUnsavedChanges = _hasUnsavedChanges;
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
      _loadDocument(text, reload: true);
      setState(() {
        _isNewFile = false;
        _lastHasUnsavedChanges = _hasUnsavedChanges;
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
    final caretX = _resolveCaretX(
      selection: selection,
      style: editorStyle,
      textDirection: textDirection,
      textScaler: textScaler,
    );
    // The pane is padded inside the LayoutBuilder. Its actual viewport
    // is narrower than the width available before that padding.
    final position = _horizontalScrollController.position;
    final viewportWidth = position.hasViewportDimension
        ? position.viewportDimension
        : _editorViewportWidth;
    final currentOffset = position.pixels;
    final viewportEnd = currentOffset + viewportWidth;
    const trailingSlack = _unwrappedEditorTrailingSlack;
    final caretLeadingEdge = caretX > trailingSlack
        ? caretX - trailingSlack
        : 0.0;
    final caretTrailingEdge = caretX + trailingSlack;
    final double targetOffset;
    if (caretLeadingEdge < currentOffset) {
      targetOffset = caretLeadingEdge;
    } else if (caretTrailingEdge > viewportEnd) {
      targetOffset = caretTrailingEdge - viewportWidth;
    } else {
      return;
    }
    final clampedOffset = targetOffset.clamp(0.0, position.maxScrollExtent);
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
    final previewing = _previewText == null;
    if (previewing) {
      _editorFocusNode.unfocus();
    }
    setState(() => _previewText = previewing ? _documentText : null);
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

  double _measureLineHeight(BuildContext context, TextStyle style) {
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final cached = _cachedLineHeight;
    if (cached != null &&
        cached.fontFamily == style.fontFamily &&
        cached.fontSize == style.fontSize &&
        cached.height == style.height &&
        cached.textDirection == textDirection &&
        cached.textScaler == textScaler) {
      return cached.lineHeight;
    }
    final painter = TextPainter(
      text: TextSpan(text: '0', style: style),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final height = painter.height;
    painter.dispose();
    _cachedLineHeight = (
      fontFamily: style.fontFamily,
      fontSize: style.fontSize,
      height: style.height,
      textDirection: textDirection,
      textScaler: textScaler,
      lineHeight: height,
    );
    return height;
  }

  double _resolveGutterWidth(BuildContext context, TextStyle style) {
    final digits = resolveRemoteEditorGutterDigitSlots(
      _lineOffset + _lineCount,
    );
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final cached = _cachedGutterWidth;
    if (cached != null &&
        cached.digits == digits &&
        cached.fontFamily == style.fontFamily &&
        cached.fontSize == style.fontSize &&
        cached.textDirection == textDirection &&
        cached.textScaler == textScaler) {
      return cached.width;
    }
    final painter = TextPainter(
      text: TextSpan(text: ''.padRight(digits, '8'), style: style),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final width =
        painter.width +
        _remoteEditorGutterLeftPadding +
        _remoteEditorGutterRightPadding;
    painter.dispose();
    _cachedGutterWidth = (
      digits: digits,
      fontFamily: style.fontFamily,
      fontSize: style.fontSize,
      textDirection: textDirection,
      textScaler: textScaler,
      width: width,
    );
    return width;
  }

  double _measureLineSpanWidth(
    InlineSpan lineSpan, {
    required TextDirection textDirection,
    required TextScaler textScaler,
  }) {
    final painter = TextPainter(
      text: lineSpan,
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  InlineSpan _lineSpanForRange(
    BuildContext context,
    TextStyle style,
    String text,
    int start,
    int end, {
    TextSpan? cachedFullSpan,
  }) {
    if (start >= end || start < 0 || end > text.length) {
      return TextSpan(text: '', style: style);
    }
    if (widget.controller.runtimeType == TextEditingController) {
      return TextSpan(text: text.substring(start, end), style: style);
    }
    final fullSpan =
        cachedFullSpan ??
        widget.controller.buildTextSpan(
          context: context,
          style: style,
          withComposing: false,
        );
    return _sliceTextSpan(fullSpan, start, end, fallbackStyle: style);
  }

  double _measureUnwrappedContentWidth(BuildContext context, TextStyle style) {
    final text = widget.controller.text;
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final textScale = textScaler.scale(1);

    if (_cachedMeasuredWidth != null &&
        identical(_cachedMeasuredWidthText, text) &&
        _cachedMeasuredWidthTextDirection == textDirection &&
        _cachedMeasuredWidthTextScale == textScale &&
        _cachedMeasuredWidthFontFamily == style.fontFamily &&
        _cachedMeasuredWidthFontSize == style.fontSize) {
      return _cachedMeasuredWidth!;
    }

    if (!identical(_cachedText, text)) {
      _refreshCachedMetrics();
    }
    final fullSpan = widget.controller.runtimeType == TextEditingController
        ? null
        : widget.controller.buildTextSpan(
            context: context,
            style: style,
            withComposing: false,
          );
    var maxLineWidth = 0.0;
    if (_cachedLongestLineEnd > _cachedLongestLineStart &&
        _cachedLongestLineEnd <= text.length) {
      maxLineWidth = _measureLineSpanWidth(
        _lineSpanForRange(
          context,
          style,
          text,
          _cachedLongestLineStart,
          _cachedLongestLineEnd,
          cachedFullSpan: fullSpan,
        ),
        textDirection: textDirection,
        textScaler: textScaler,
      );
    }
    if (_cachedLongestNonAsciiStart >= 0 &&
        (_cachedLongestNonAsciiStart != _cachedLongestLineStart ||
            _cachedLongestNonAsciiEnd != _cachedLongestLineEnd) &&
        _cachedLongestNonAsciiEnd <= text.length) {
      final nonAsciiWidth = _measureLineSpanWidth(
        _lineSpanForRange(
          context,
          style,
          text,
          _cachedLongestNonAsciiStart,
          _cachedLongestNonAsciiEnd,
          cachedFullSpan: fullSpan,
        ),
        textDirection: textDirection,
        textScaler: textScaler,
      );
      if (nonAsciiWidth > maxLineWidth) {
        maxLineWidth = nonAsciiWidth;
      }
    }
    final measuredWidth = maxLineWidth > 0
        ? maxLineWidth + _unwrappedEditorTrailingSlack
        : 0.0;
    _cachedMeasuredWidthText = text;
    _cachedMeasuredWidth = measuredWidth;
    _cachedMeasuredWidthTextDirection = textDirection;
    _cachedMeasuredWidthTextScale = textScale;
    _cachedMeasuredWidthFontFamily = style.fontFamily;
    _cachedMeasuredWidthFontSize = style.fontSize;
    return measuredWidth;
  }

  /// Uses the current caret, caching only the fallback width measurement.
  double _resolveCaretX({
    required TextSelection selection,
    required TextStyle style,
    required TextDirection textDirection,
    required TextScaler textScaler,
  }) {
    final text = widget.controller.text;
    final textScale = textScaler.scale(1);
    final extentOffset = selection.extentOffset.clamp(0, text.length);
    // At a bidirectional boundary, the caret can move when only its
    // affinity changes. Ask the field even if the offset is unchanged.
    final laidOut = _laidOutCaretX(selection);
    if (laidOut == null &&
        _cachedCaretX != null &&
        identical(_cachedCaretXText, text) &&
        _cachedCaretXFontFamily == style.fontFamily &&
        _cachedCaretXFontSize == style.fontSize &&
        _cachedCaretXTextDirection == textDirection &&
        _cachedCaretXTextScale == textScale &&
        _cachedCaretXExtentOffset == extentOffset) {
      return _cachedCaretX!;
    }
    final caretX =
        laidOut ??
        _measureCaretX(text, extentOffset, style, textDirection, textScaler);
    _cachedCaretXText = laidOut == null ? text : null;
    _cachedCaretXFontFamily = style.fontFamily;
    _cachedCaretXFontSize = style.fontSize;
    _cachedCaretXTextDirection = textDirection;
    _cachedCaretXTextScale = textScale;
    _cachedCaretXExtentOffset = extentOffset;
    _cachedCaretX = caretX;
    return caretX;
  }

  // The field already laid out the line this frame. Reuse its caret
  // position when scrolling measures from the left edge.
  double? _laidOutCaretX(TextSelection selection) {
    if (_horizontalScrollController.position.axisDirection !=
        AxisDirection.right) {
      return null;
    }
    final field = _editorFocusNode.context
        ?.findAncestorStateOfType<EditableTextState>();
    if (field == null || field.widget.controller != widget.controller) {
      return null;
    }
    final render = field.renderEditable;
    if (!render.attached || !render.hasSize || render.selection != selection) {
      return null;
    }
    return render.getLocalRectForCaret(selection.extent).left;
  }

  double _measureCaretX(
    String text,
    int extentOffset,
    TextStyle style,
    TextDirection textDirection,
    TextScaler textScaler,
  ) {
    if (!identical(_cachedText, text)) {
      _refreshCachedMetrics();
    }
    final lineIndex = _resolveRemoteEditorLineIndex(
      _cachedLineStartOffsets,
      extentOffset,
    );
    final lineStartOffset = _cachedLineStartOffsets[lineIndex];
    return lineStartOffset >= extentOffset
        ? 0.0
        : _measureLineSpanWidth(
            _lineSpanForRange(
              context,
              style,
              text,
              lineStartOffset,
              extentOffset,
            ),
            textDirection: textDirection,
            textScaler: textScaler,
          );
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
    final previewBuilder = _previewBuilder;
    final previewText = _previewText;
    final previewing = previewText != null && previewBuilder != null;
    // One title for both modes; the toggle says which one is showing.
    final title =
        '${_isNewFile ? 'New' : 'Edit'} ${widget.filePath ?? widget.fileName}';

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
                titleSpacing: 0,
                toolbarHeight: math.max(
                  kToolbarHeight,
                  MediaQuery.textScalerOf(context).scale(32) + 12,
                ),
                title: Tooltip(
                  message: title,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Text(
                          widget.filePath == null ? title : widget.fileName,
                          style: FluttyTheme.displayMono(
                            fontSize: 16,
                            color: colors.foreground,
                          ),
                        ),
                      ),
                      if (widget.filePath != null || _hasUnsavedChanges)
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Text(
                            [
                              if (_isNewFile)
                                'New file'
                              else if (_hasUnsavedChanges)
                                'Unsaved',
                              if (widget.filePath case final location?)
                                path.posix.dirname(location),
                            ].join(' · '),
                            style: FluttyTheme.monoStyle.copyWith(
                              fontSize: 12,
                              color: legibleColor(
                                Color.lerp(
                                  colors.background,
                                  colors.foreground,
                                  .7,
                                )!,
                                background: colors.background,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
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
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: TextButton(
                      onPressed: _saving ? null : _save,
                      style: TextButton.styleFrom(
                        backgroundColor: _hasUnsavedChanges || _isNewFile
                            ? theme.colorScheme.primary
                            : null,
                        foregroundColor: _hasUnsavedChanges || _isNewFile
                            ? theme.colorScheme.onPrimary
                            : legibleColor(
                                previewing
                                    ? theme.colorScheme.onSurfaceVariant
                                    : theme.colorScheme.primary,
                                background: colors.background,
                              ),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                      ),
                      child: const Text('Save'),
                    ),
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
                      displayedFontSize: displayedFontSize,
                    ),
                  ),
                ),
                if (previewing)
                  Positioned.fill(
                    child: ColoredBox(
                      color: theme.colorScheme.surface,
                      child: previewBuilder(context, previewText),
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
    required double displayedFontSize,
  }) => SafeArea(
    top: false,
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
                        key: _editorFieldKey,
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
                                    decoration: BoxDecoration(
                                      color: colors.gutterBackground,
                                      border: Border(
                                        right: BorderSide(
                                          color: colors.gutterForeground
                                              .withValues(alpha: .22),
                                        ),
                                      ),
                                    ),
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
                                            '${_lineOffset + index + 1}',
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
                  padding: EdgeInsets.symmetric(
                    horizontal: _paged ? 4 : 16,
                    vertical: _paged ? 0 : 12,
                  ),
                  color: colors.statusBackground,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    runSpacing: 8,
                    spacing: 16,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (_paged)
                        _EditorPageControls(
                          index: _pageIndex,
                          count: _pages.length,
                          foreground: colors.statusForeground,
                          onChanged: _saving
                              ? null
                              : (index) => setState(() => _showPage(index)),
                        ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: widget.controller,
                        builder: (context, _, _) {
                          final pos = _caretPosition;
                          return Text(
                            'Line ${pos.line}, Column ${pos.column}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.statusForeground,
                              fontWeight: FontWeight.w600,
                            ),
                          );
                        },
                      ),
                      if (!_paged)
                        Text(
                          _wrapLines ? 'Wrap on' : 'Wrap off',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.statusForeground,
                          ),
                        ),
                      if (!_paged)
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
          thumbVisibility: false,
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

/// Extracts the styled sub-span covering `[start, end)` from [root] so a single
/// line can be measured without laying out the entire document.
TextSpan _sliceTextSpan(
  TextSpan root,
  int start,
  int end, {
  required TextStyle fallbackStyle,
}) {
  final out = <TextSpan>[];
  var offset = 0;

  void visit(TextSpan span, TextStyle inheritedStyle) {
    if (offset >= end) {
      return;
    }
    final effectiveStyle = span.style == null
        ? inheritedStyle
        : inheritedStyle.merge(span.style);
    final text = span.text;
    if (text != null && text.isNotEmpty) {
      final spanStart = offset;
      final spanEnd = offset + text.length;
      offset = spanEnd;
      if (spanEnd > start && spanStart < end) {
        final sliceStart = math.max(0, start - spanStart);
        final sliceEnd = math.min(text.length, end - spanStart);
        out.add(
          TextSpan(
            text: text.substring(sliceStart, sliceEnd),
            style: effectiveStyle,
          ),
        );
      }
    }
    final children = span.children;
    if (children != null) {
      for (final child in children) {
        if (offset >= end) {
          break;
        }
        if (child is TextSpan) {
          visit(child, effectiveStyle);
        }
      }
    }
  }

  visit(root, fallbackStyle);
  if (out.isEmpty) {
    return TextSpan(text: '', style: fallbackStyle);
  }
  if (out.length == 1) {
    return out.first;
  }
  return TextSpan(style: fallbackStyle, children: out);
}
