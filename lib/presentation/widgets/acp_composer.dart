import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind, lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mime/mime.dart';
import 'package:xterm/xterm.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_updates.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/user_engagement.dart';
import '../controllers/acp_composer_controller.dart';
import '../controllers/system_keyboard_visibility_controller.dart';
import 'acp_attachment_strip.dart';
import 'acp_chat_typography.dart';
import 'acp_composer_text_controller.dart';
import 'acp_floating_surface.dart';
import 'acp_message_thread.dart' show kAcpMessageThreadPadding;
import 'acp_restored_draft_banner.dart';
import 'acp_slash_command_picker.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;
import 'acp_turn_recovery_banner.dart';
import 'drag_menu_gesture.dart';
import 'keyboard_toolbar.dart' show KeyboardToolbarController;
import 'terminal_menu_style.dart';

/// Opens an attachment picker and returns the selected candidates.
typedef AcpAttachmentPick = Future<List<AcpAttachmentCandidate>> Function(
  BuildContext context,
);

/// The injectable attachment-picker entry points offered by the add menu.
///
/// Each entry is optional; only the provided sources appear in the menu. All
/// picker invocation goes through these callbacks so the composer can be
/// exercised in tests without any platform picker. [pickAudio] is shown only
/// while the session's agent advertises `promptCapabilities.audio`.
@immutable
class AcpComposerAttachmentActions {
  /// Creates attachment actions.
  const AcpComposerAttachmentActions({
    this.pickPhotos,
    this.pickFiles,
    this.pickAudio,
    this.pickRemoteFiles,
  });

  /// Picks photos or media from the device gallery/camera.
  final AcpAttachmentPick? pickPhotos;

  /// Picks arbitrary local files.
  final AcpAttachmentPick? pickFiles;

  /// Picks local audio files, offered only to audio-capable agents.
  final AcpAttachmentPick? pickAudio;

  /// Picks files from the remote host over SFTP.
  final AcpAttachmentPick? pickRemoteFiles;

  /// Whether at least one source is offered given the agent's audio support.
  bool hasAnyFor({required bool audioSupported}) =>
      pickPhotos != null ||
      pickFiles != null ||
      (audioSupported && pickAudio != null) ||
      pickRemoteFiles != null;
}

/// An interactive inline terminal inside a native chat that can receive input
/// from the terminal shell's persistent extra-keys toolbar while focused.
abstract interface class AcpInlineTerminalInputTarget {
  /// Whether this inline terminal currently owns focus.
  bool get hasFocus;

  /// Backing xterm terminal so embedded extra-keys menus (Ctrl chords,
  /// function keys, Shift+Tab) write directly to the focused inline terminal.
  Terminal? get terminal;

  /// Focus node owned by this inline terminal.
  FocusNode get focusNode;

  /// Shows the soft keyboard for this terminal.
  void showKeyboard();

  /// Unfocuses this terminal and hides the soft keyboard.
  void dismissKeyboard();

  /// Sends typed or snippet text to this terminal.
  void insertText(String text);

  /// Pastes clipboard text into this terminal.
  void pasteText(String text);

  /// Sends one special toolbar key (arrows, Tab, Esc, Enter, etc.).
  void sendSpecialKey(TerminalKey key);

  /// Clears transient mobile IME state after an external toolbar key writes
  /// directly to [terminal].
  void onExternalToolbarKeyPressed();
}

/// Controls the native composer (and any focused inline miniature terminal)
/// from the persistent terminal shell.
class AcpComposerFocusController {
  _AcpComposerState? _state;
  AcpInlineTerminalInputTarget? _inlineTerminal;

  /// Optional extra-keys toolbar controller owned by the embedding terminal
  /// shell, so inline miniature terminals can read Ctrl/Alt/Shift modifiers.
  KeyboardToolbarController? keyboardToolbarController;

  /// Reports whether the shell's on-screen Ctrl modifier is armed.
  ///
  /// The extra-keys toolbar's Ctrl is not a hardware modifier, so the
  /// composer asks the shell: with it armed, Enter from the toolbar or the
  /// system keyboard sends the message, like Ctrl+Enter on a hardware keyboard.
  bool Function()? isSendModifierArmed;

  /// Consumes a one-shot on-screen Ctrl after a system-keyboard Enter used it.
  /// The toolbar consumes it itself after its own Enter key.
  VoidCallback? consumeSendModifier;

  /// Called after the composer or an inline terminal gains or loses focus, so
  /// an owner that shows keyboard state (the terminal shell's keyboard button)
  /// can rebuild.
  VoidCallback? onFocusChanged;

  AcpInlineTerminalInputTarget? get _focusedInlineTerminal {
    final target = _inlineTerminal;
    return target != null && target.hasFocus ? target : null;
  }

  /// Whether an inline miniature terminal currently owns focus.
  bool get hasInlineTerminalFocus => _focusedInlineTerminal != null;

  /// The currently focused inline miniature terminal target, or `null` when
  /// none owns focus.
  AcpInlineTerminalInputTarget? get activeInlineTerminalTarget =>
      _focusedInlineTerminal;

  /// Backing [Terminal] of the currently focused inline terminal, or `null`
  /// when no inline terminal has focus.
  Terminal? get activeInlineTerminal => _focusedInlineTerminal?.terminal;

  /// [FocusNode] of the currently focused inline terminal, or `null` when no
  /// inline terminal has focus.
  FocusNode? get activeInlineTerminalFocusNode =>
      _focusedInlineTerminal?.focusNode;

  /// Registers [target] as the active inline terminal when it gains focus.
  void attachInlineTerminal(AcpInlineTerminalInputTarget target) {
    if (identical(_inlineTerminal, target)) return;
    _inlineTerminal = target;
    onFocusChanged?.call();
  }

  /// Unregisters [target] when it loses focus or disposes.
  void detachInlineTerminal(AcpInlineTerminalInputTarget target) {
    if (!identical(_inlineTerminal, target)) return;
    _inlineTerminal = null;
    onFocusChanged?.call();
  }

  /// Whether the composer or an inline miniature terminal currently owns focus.
  bool get hasFocus =>
      hasInlineTerminalFocus || (_state?._focusNode.hasFocus ?? false);

  /// Whether a composer is built and attached to this controller.
  bool get isAttached => _state != null;

  /// Requests focus without reopening a keyboard dismissed while focused.
  void requestFocus() => _state?._focusNode.requestFocus();

  /// Opens the composer's keyboard even if it retained focus after Android
  /// Back, or an inline terminal currently owns focus.
  void showComposerKeyboard() => _state?._showKeyboard();

  /// Focuses the active input surface (a focused inline terminal or the
  /// composer) and opens the platform keyboard, also when focus stayed after
  /// the keyboard closed (Android's Back, for one).
  void showKeyboard() {
    if (_focusedInlineTerminal case final terminal?) {
      terminal.showKeyboard();
      return;
    }
    showComposerKeyboard();
  }

  /// Hides the toolbar and handles without changing the selection or focus.
  void hideSelectionOverlay() => _state?._editableText?.hideToolbar();

  /// Dismisses the platform keyboard and takes focus from the active input
  /// surface without discarding the draft.
  void dismissKeyboard() {
    if (_focusedInlineTerminal case final terminal?) {
      terminal.dismissKeyboard();
      return;
    }
    _state?._focusNode.unfocus();
  }

  /// Inserts typed/snippet text into the focused inline terminal or composer.
  void insertText(String text) {
    if (_focusedInlineTerminal case final terminal?) {
      terminal.insertText(text);
      return;
    }
    _state?._insertExternalText(text);
  }

  /// Pastes clipboard text into the focused inline terminal or composer.
  void pasteText(String text) {
    if (_focusedInlineTerminal case final terminal?) {
      terminal.pasteText(text);
      return;
    }
    _state?._insertExternalText(text, collapseLargePaste: true);
  }

  /// Adds clipboard image bytes without opening a picker.
  void pasteImage(Uint8List bytes, {String mimeType = 'image/png'}) =>
      _state?._addPastedImage(bytes, mimeType: mimeType);

  /// Applies one special toolbar key to the focused inline terminal or
  /// composer.
  void sendSpecialKey(TerminalKey key) {
    if (_focusedInlineTerminal case final terminal?) {
      terminal.sendSpecialKey(key);
      return;
    }
    _state?._handleExternalKey(key);
  }

  /// Notifies the focused inline terminal that an external extra-keys toolbar
  /// button wrote directly to its terminal, so its mobile IME buffer resets.
  void notifyInlineTerminalKeyPressed() =>
      _focusedInlineTerminal?.onExternalToolbarKeyPressed();

  /// Opens the composer's photo/media picker.
  Future<void> pickPhotos() async =>
      _state?._handleAddAction(_AcpAddAction.photos);

  /// Opens the composer's local-file picker.
  Future<void> pickFiles() async =>
      _state?._handleAddAction(_AcpAddAction.files);

  // ignore: use_setters_to_change_properties
  void _attach(_AcpComposerState state) => _state = state;

  void _detach(_AcpComposerState state) {
    if (identical(_state, state)) {
      _state = null;
    }
  }
}

/// Reports when a selector menu inside [AcpComposer] opens or closes, so
/// dismissing the soft keyboard while a selector is open does not fold the
/// composer out from under it.
class AcpComposerSelectorScope extends InheritedWidget {
  /// Creates a selector scope for [child].
  const AcpComposerSelectorScope({
    required this.onSelectorOpened,
    required this.onSelectorClosed,
    required super.child,
    super.key,
  });

  /// Called when a selector menu inside the composer opens.
  final VoidCallback onSelectorOpened;

  /// Called when a selector menu inside the composer closes.
  final VoidCallback onSelectorClosed;

  /// Returns the enclosing selector scope without registering a rebuild
  /// dependency, or `null` when not inside an [AcpComposer].
  static AcpComposerSelectorScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AcpComposerSelectorScope>();

  @override
  bool updateShouldNotify(AcpComposerSelectorScope oldWidget) =>
      onSelectorOpened != oldWidget.onSelectorOpened ||
      onSelectorClosed != oldWidget.onSelectorClosed;
}

/// A mobile-first, keyboard- and safe-area-aware ACP prompt composer.
///
/// The composer groups multiline input, attachments, session controls, and
/// send/stop actions into one familiar chat surface. Slash commands and errors
/// remain immediately above it. The layout expands upward, keeps every action
/// at least 44 logical pixels, and derives all colors from the active theme.
///
/// On a phone or tablet the composer folds to one row while it does not have
/// focus: the add button, the first line of the draft, and send. Focusing it
/// opens the full editor upward from that row, and the add and send buttons
/// stay where they were.
///
/// With bounded height, slash suggestions shrink before the editor does.
/// Hosts should pass the space remaining above their keyboard and controls.
class AcpComposer extends StatefulWidget {
  /// Creates a composer bound to [controller].
  const AcpComposer({
    required this.controller,
    super.key,
    this.attachmentActions = const AcpComposerAttachmentActions(),
    this.focusController,
    this.controls,
    this.useBottomSafeArea = true,
    this.collapsesWhenUnfocused,
    this.enterSends = false,
    this.onSteerQueuedPrompt,
    this.onSteerFallbackToQueue,
  });

  /// Inset from the capsule edge to the add and send tap targets.
  static const actionInset = _focusedBorderWidth + _composerToolbarInset;

  /// Width and height reserved for each action, also used by the window bar.
  static const actionSize = 44.0;

  /// The folded field starts this far past the add button's tap target.
  static const fieldGap = FluttyTheme.spacingXs;

  /// The controller holding composer state and behaviour.
  final AcpComposerController controller;

  /// The attachment picker entry points to expose in the add menu.
  final AcpComposerAttachmentActions attachmentActions;

  /// Optional owner used by the terminal shell's persistent keyboard button.
  final AcpComposerFocusController? focusController;

  /// Compact model, effort, mode, and permission controls shown in the toolbar.
  final Widget? controls;

  /// Whether the composer should reserve the device bottom safe area.
  final bool useBottomSafeArea;

  /// Whether the composer folds to one row while it does not have focus.
  ///
  /// Defaults to folding on Android and iOS, where the system keyboard and
  /// the full composer compete for a short screen. A desktop keeps the full
  /// composer, so a click into the transcript does not move it.
  final bool? collapsesWhenUnfocused;

  /// Whether a hardware keyboard's plain Enter sends the message.
  ///
  /// Shift+Enter and Alt/Option+Enter then add a line. When false, Enter adds
  /// a line and only Ctrl/⌘+Enter sends.
  final bool enterSends;

  /// Offers a newly queued draft to the active turn.
  ///
  /// When [expectedTurnToken] is provided, steering is attempted only while
  /// the session is still running that turn.
  final void Function(
    AcpSessionKey key,
    String localMessageId, {
    int? expectedTurnToken,
  })?
  onSteerQueuedPrompt;

  /// Notifies the host screen when a draft submitted with Steer now remained
  /// in the same session after the target turn changed, so the screen can
  /// surface a queue-order notice if the message is still waiting.
  final void Function(AcpSessionKey key, String localMessageId)?
  onSteerFallbackToQueue;

  @override
  State<AcpComposer> createState() => _AcpComposerState();
}

/// Height of the folded composer at the default text size: one 44 px
/// action row and its 4 px margins. Larger text makes it taller.
const _collapsedComposerHeight = 52.0;

/// Smallest margin above and below the folded line once large text has
/// outgrown the row.
const _collapsedFieldMinPadding = 4.0;
const _foldedFieldPadding = 14.0;
const _foldedFieldOverlap = _foldedFieldPadding - AcpComposer.fieldGap;

const _composerFontSize = 15.5;
const _composerLineHeight = 1.45;

/// Height of the toolbar row under the expanded field.
const _composerToolbarHeight = 48.0;

const _focusedBorderWidth = 1.5;

const _expandDuration = Duration(milliseconds: 150);
const _collapseDuration = Duration(milliseconds: 120);

const _expandedFieldPadding = EdgeInsets.fromLTRB(14, 14, 14, 10);

const _unrollInterval = Interval(0.5, 1);

class _AcpComposerState extends State<AcpComposer>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final TextEditingController _text;
  late final FocusNode _focusNode;

  /// Has focus while the field or any control in the composer does, so a
  /// hardware keyboard can tab from the field to a pill without folding it.
  final _composerFocus = FocusNode(
    canRequestFocus: false,
    skipTraversal: true,
    debugLabel: 'AcpComposer',
  );
  final _fieldScroll = ScrollController();
  late final AnimationController _expansion;
  late final CurvedAnimation _expansionCurve;

  /// The composer state and the fold animation, either of which rebuilds it.
  late Listenable _rebuildTriggers;
  var _syncing = false;
  var _highlightedSlash = 0;
  var _lastSlashActive = false;
  late String _lastText;
  String? _lastEditingQueuedMessageId;
  var _hadFocus = false;
  var _expanded = true;
  var _reduceMotion = false;
  var _openSelectorCount = 0;
  bool? _wasKeyboardVisible;

  AcpComposerController get _controller => widget.controller;

  bool get _collapsible =>
      widget.collapsesWhenUnfocused ??
      switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.iOS => true,
        _ => false,
      };

  /// Whether the composer has focus, or gets it back when the menu, sheet or
  /// dialog over it closes. A popup route takes focus while it is open, and
  /// folding the composer under it would only open it again on the way back.
  bool get _focusEngaged {
    if (_composerFocus.hasFocus) return true;
    final scope = _composerFocus.enclosingScope;
    final remembered = scope?.focusedChild;
    return scope != null &&
        !scope.hasFocus &&
        remembered != null &&
        remembered.ancestors.contains(_composerFocus);
  }

  bool get _wantsExpanded =>
      !_collapsible ||
      _focusEngaged ||
      _controller.isEditingQueuedPrompt ||
      _controller.isShellCommandMode ||
      (_expanded && _openSelectorCount > 0);

  @override
  void initState() {
    super.initState();
    _text = AcpComposerTextController(
      text: _controller.text,
      isShellCommand: () => _controller.isShellCommandMode,
    );
    _lastText = _controller.text;
    _lastEditingQueuedMessageId = _controller.editingQueuedMessageId;
    _focusNode = FocusNode(onKeyEvent: _handleKey);
    _expanded = _wantsExpanded;
    _expansion = AnimationController(
      vsync: this,
      duration: _expandDuration,
      reverseDuration: _collapseDuration,
      value: _expanded ? 1 : 0,
    )..addStatusListener(_onExpansionStatus);
    _expansionCurve = CurvedAnimation(
      parent: _expansion,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeOutCubic.flipped,
    );
    _rebuildTriggers = Listenable.merge([_controller, _expansionCurve]);
    // The manager, not the node: focus can leave for a popup route and come
    // back without this node's own focus changing in between.
    FocusManager.instance.addListener(_onFocusChanged);
    WidgetsBinding.instance.addObserver(this);
    SystemKeyboardVisibilityController.instance.addListener(
      _onKeyboardVisibilityChanged,
    );
    unawaited(SystemKeyboardVisibilityController.instance.initialize());
    _text.addListener(_onFieldChanged);
    _controller.addListener(_onControllerChanged);
    widget.focusController?._attach(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_wasKeyboardVisible == null) {
      _wasKeyboardVisible = _isKeyboardVisible();
    } else {
      _onKeyboardVisibilityChanged();
    }
  }

  @override
  void didChangeMetrics() => _onKeyboardVisibilityChanged();

  @override
  void didUpdateWidget(AcpComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.focusController, widget.focusController)) {
      oldWidget.focusController?._detach(this);
      widget.focusController?._attach(this);
    }
    if (oldWidget.collapsesWhenUnfocused != widget.collapsesWhenUnfocused) {
      _syncExpansion();
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _rebuildTriggers = Listenable.merge([_controller, _expansionCurve]);
      _highlightedSlash = 0;
      _lastSlashActive = widget.controller.isSlashActive;
      _lastText = widget.controller.text;
      _lastEditingQueuedMessageId = widget.controller.editingQueuedMessageId;
      // Re-sync the field to the newly bound controller's text/caret.
      _syncFieldFromController();
      _clampHighlight();
    }
  }

  @override
  void dispose() {
    widget.focusController?._detach(this);
    _text.removeListener(_onFieldChanged);
    WidgetsBinding.instance.removeObserver(this);
    SystemKeyboardVisibilityController.instance.removeListener(
      _onKeyboardVisibilityChanged,
    );
    FocusManager.instance.removeListener(_onFocusChanged);
    // Detach from whichever controller is currently bound.
    _controller.removeListener(_onControllerChanged);
    _expansionCurve.dispose();
    _expansion.dispose();
    _fieldScroll.dispose();
    _text.dispose();
    _focusNode.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  bool _isKeyboardVisible() {
    final platformVisible = SystemKeyboardVisibilityController.instance.visible;
    if (platformVisible != null) return platformVisible;
    final viewInset = View.maybeOf(context)?.viewInsets.bottom ?? 0;
    if (viewInset > 0) return true;
    return (MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0) > 0;
  }

  void _onKeyboardVisibilityChanged() {
    if (!mounted) return;
    final isVisible = _isKeyboardVisible();
    final wasVisible = _wasKeyboardVisible ?? false;
    _wasKeyboardVisible = isVisible;
    if (wasVisible && !isVisible) {
      _handleKeyboardDismissed();
    }
  }

  void _handleKeyboardDismissed() {
    if (!_collapsible || !_expanded) return;
    if (!_focusNode.hasFocus) return;
    if (_controller.hasContent) return;
    if (_openSelectorCount > 0) return;
    _focusNode.unfocus();
  }

  void _onSelectorOpened() {
    _openSelectorCount++;
  }

  void _onSelectorClosed() {
    if (_openSelectorCount > 0) {
      _openSelectorCount--;
    }
    if (mounted && _syncExpansion()) {
      setState(() {});
    }
  }

  void _onFocusChanged() {
    if (!mounted) return;
    final hasFocus = _focusNode.hasFocus;
    final focusChanged = hasFocus != _hadFocus;
    _hadFocus = hasFocus;
    final expansionChanged = _syncExpansion();
    if (focusChanged || expansionChanged) setState(() {});
    if (focusChanged) widget.focusController?.onFocusChanged?.call();
  }

  /// Starts folding or opening the composer if its focus calls for it, and
  /// reports whether that changed.
  bool _syncExpansion() {
    final expand = _wantsExpanded;
    if (expand == _expanded) return false;
    _expanded = expand;
    if (!expand) {
      // The folded row shows the start of the draft, not wherever the
      // editor had scrolled to follow the caret.
      if (_fieldScroll.hasClients && _fieldScroll.offset != 0) {
        _fieldScroll.jumpTo(0);
      }
    }
    if (_reduceMotion) {
      _expansion.value = expand ? 1 : 0;
    } else if (expand) {
      unawaited(_expansion.forward());
    } else {
      unawaited(_expansion.reverse());
    }
    return true;
  }

  void _onExpansionStatus(AnimationStatus status) {
    // The field turns single-line once it has finished folding, and
    // multiline the moment it starts to open.
    if (status.isDismissed && mounted) setState(() {});
  }

  EditableTextState? get _editableText =>
      _focusNode.context?.findAncestorStateOfType<EditableTextState>();

  void _showKeyboard() {
    // A focused field needs its input connection shown again; requesting
    // focus it already has does nothing.
    final editable = _editableText;
    if (editable != null) {
      editable.requestKeyboard();
    } else {
      _focusNode.requestFocus();
    }
  }

  void _toggleShellSharing() {
    if (!_controller.isShellCommandMode || !_controller.isEditable) return;
    final value = _text.value;
    final share = _controller.sendsShellOutput;
    // Keep a literal shell negation separate from the mode prefix.
    final prefix = share
        ? '!!'
        : value.text.startsWith('!!!')
        ? '! '
        : '!';
    final oldLength = share ? 1 : 2;
    int shift(int offset) => offset <= oldLength
        ? prefix.length
        : offset + prefix.length - oldLength;
    _text.value = TextEditingValue(
      text: value.text.replaceRange(0, oldLength, prefix),
      selection: value.selection.copyWith(
        baseOffset: shift(value.selection.baseOffset),
        extentOffset: shift(value.selection.extentOffset),
      ),
    );
  }

  void _onFieldChanged() {
    if (_syncing) {
      return;
    }
    // Touches on the system keyboard never reach the app.
    UserEngagementMonitor.instance.recordInteraction();
    final previous = _controller.text;
    final next = _text.text;
    final selection = _text.selection;
    final insertion = _controller.keepPasteInline(next)
        ? null
        : _largePastedInsertion(previous, next);
    // A paste that cannot become a chip (count or size limit) stays in the
    // field as ordinary text next to the error banner.
    if (insertion != null && _controller.addPastedText(insertion.text)) {
      _controller.setText(
        next.replaceRange(
          insertion.start,
          insertion.start + insertion.text.length,
          '',
        ),
        caret: insertion.start,
      );
      return;
    }
    final newline = _singleNewlineInsertion(previous, next);
    if (newline != null &&
        (widget.focusController?.isSendModifierArmed?.call() ?? false)) {
      // The system keyboard's Enter with the on-screen Ctrl armed sends
      // instead of adding a line.
      _syncing = true;
      _text.value = TextEditingValue(
        text: previous,
        selection: TextSelection.collapsed(offset: newline),
      );
      _syncing = false;
      widget.focusController?.consumeSendModifier?.call();
      if (_controller.canSend) unawaited(_controller.send());
      return;
    }
    final caret = selection.isValid ? selection.baseOffset : next.length;
    _controller.setText(
      next,
      caret: caret,
      selectionCollapsed: !selection.isValid || selection.isCollapsed,
    );
  }

  /// The offset of a single `\n` the user just typed into [previous], if that
  /// is the only change.
  static int? _singleNewlineInsertion(String previous, String next) {
    if (next.length != previous.length + 1) return null;
    var index = 0;
    while (index < previous.length && previous[index] == next[index]) {
      index++;
    }
    if (next[index] != '\n') return null;
    return next.substring(index + 1) == previous.substring(index)
        ? index
        : null;
  }

  ({int start, String text})? _largePastedInsertion(
    String previous,
    String next,
  ) {
    if (next.length <= previous.length) return null;
    var prefix = 0;
    final prefixLimit = previous.length.clamp(0, next.length);
    while (prefix < prefixLimit && previous[prefix] == next[prefix]) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < previous.length - prefix &&
        suffix < next.length - prefix &&
        previous[previous.length - 1 - suffix] ==
            next[next.length - 1 - suffix]) {
      suffix++;
    }
    final inserted = next.substring(prefix, next.length - suffix);
    return shouldCollapseAcpComposerPaste(inserted)
        ? (start: prefix, text: inserted)
        : null;
  }

  void _onControllerChanged() {
    _syncFieldFromController();
    _clampHighlight();
    // Reopen the keyboard only for a user edit that shows the picker, so a
    // session update while a slash query sits in the field does not undo a
    // deliberate keyboard dismissal.
    final slashActive = _controller.isSlashActive;
    final editingId = _controller.editingQueuedMessageId;
    final startedEditing =
        editingId != null && editingId != _lastEditingQueuedMessageId;
    final userEdit =
        (slashActive && !_lastSlashActive) || _controller.text != _lastText;
    _lastSlashActive = slashActive;
    _lastText = _controller.text;
    _lastEditingQueuedMessageId = editingId;
    if (_syncExpansion() && mounted) {
      setState(() {});
    }
    if (startedEditing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.isEditingQueuedPrompt) {
          _showKeyboard();
        }
      });
    } else if (slashActive && userEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.isSlashActive && !_focusNode.hasFocus) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  void _syncFieldFromController() {
    final needsCollapse =
        _controller.isSelectionCollapsed && !_text.selection.isCollapsed;
    if (_controller.text != _text.text ||
        _controller.caret != _text.selection.baseOffset ||
        needsCollapse) {
      _syncing = true;
      _text.value = TextEditingValue(
        text: _controller.text,
        selection: TextSelection.collapsed(
          offset: _controller.caret.clamp(0, _controller.text.length),
        ),
      );
      _syncing = false;
    }
  }

  void _clampHighlight() {
    final count = _controller.slashCommands.length;
    if (count == 0) {
      _highlightedSlash = 0;
      return;
    }
    if (_highlightedSlash >= count) {
      _highlightedSlash = count - 1;
    }
    if (_highlightedSlash < 0) {
      _highlightedSlash = 0;
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    final sendShortcut =
        isEnter &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed);
    if (sendShortcut && _controller.canSend) {
      unawaited(_controller.send());
      return KeyEventResult.handled;
    }
    final isComposing =
        _text.value.composing.isValid && !_text.value.composing.isCollapsed;
    if (isComposing) {
      return KeyEventResult.ignored;
    }
    if (widget.enterSends &&
        isEnter &&
        (HardwareKeyboard.instance.isShiftPressed ||
            HardwareKeyboard.instance.isAltPressed)) {
      // Before the slash picker, which would take the Enter as its accept key.
      // Shift+Enter adds a line by itself on some platforms, and Alt+Enter on
      // none, so both are inserted here.
      _insertExternalText('\n');
      return KeyEventResult.handled;
    }
    final slashKey = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => _SlashKey.next,
      LogicalKeyboardKey.arrowUp => _SlashKey.previous,
      LogicalKeyboardKey.tab ||
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter => _SlashKey.accept,
      LogicalKeyboardKey.escape => _SlashKey.dismiss,
      _ => null,
    };
    if (slashKey != null &&
        _handleSlashKey(slashKey, submitting: widget.enterSends && isEnter)) {
      return KeyEventResult.handled;
    }
    if (widget.enterSends && isEnter) {
      // A held Enter must not send whatever the next draft holds.
      if (event is KeyDownEvent && _controller.canSend) {
        unawaited(_controller.send());
      }
      // An Enter that cannot send does nothing, like the send button.
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        _controller.isEditingQueuedPrompt) {
      _controller.cancelEditingQueuedPrompt();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Moves through, accepts or closes the open slash picker, and reports
  /// whether the picker took the key. The hardware keyboard and the terminal
  /// toolbar's keys both come through here.
  bool _handleSlashKey(_SlashKey key, {bool submitting = false}) {
    if (!_controller.isSlashActive) {
      return false;
    }
    final commands = _controller.slashCommands;
    switch (key) {
      case _SlashKey.next:
        setState(
          () => _highlightedSlash = (_highlightedSlash + 1) % commands.length,
        );
      case _SlashKey.previous:
        setState(
          () => _highlightedSlash =
              (_highlightedSlash - 1 + commands.length) % commands.length,
        );
      case _SlashKey.accept:
        final command =
            commands[_highlightedSlash.clamp(0, commands.length - 1)];
        // A bare /ask is already complete. Let Enter open the empty sheet.
        if (submitting &&
            _controller.isSideChat &&
            _controller.text.trim().toLowerCase() == '/${command.name}') {
          return false;
        }
        _selectSlash(command);
      case _SlashKey.dismiss:
        _controller.dismissSlash();
    }
    return true;
  }

  void _selectSlash(AcpAvailableCommand command) {
    _controller.selectSlashCommand(command);
    setState(() => _highlightedSlash = 0);
    _focusNode.requestFocus();
  }

  void _insertExternalText(String text, {bool collapseLargePaste = false}) {
    if (!_controller.isEditable || text.isEmpty) {
      return;
    }
    final selection = _text.selection;
    final start = selection.isValid
        ? selection.start.clamp(0, _text.text.length)
        : _controller.caret;
    final end = selection.isValid
        ? selection.end.clamp(start, _text.text.length)
        : start;
    final next = _text.text.replaceRange(start, end, text);
    if (collapseLargePaste &&
        !_controller.keepPasteInline(next) &&
        shouldCollapseAcpComposerPaste(text) &&
        _controller.addPastedText(text)) {
      _focusNode.requestFocus();
      return;
    }
    _controller.setText(next, caret: start + text.length);
    _focusNode.requestFocus();
  }

  void _handleInsertedContent(KeyboardInsertedContent content) {
    final bytes = content.data;
    if (bytes == null ||
        bytes.isEmpty ||
        !content.mimeType.startsWith('image/')) {
      return;
    }
    _addPastedImage(bytes, mimeType: content.mimeType);
  }

  void _addPastedImage(Uint8List bytes, {required String mimeType}) {
    if (!_controller.isEditable || bytes.isEmpty) return;
    // The clipboard calls every picture a PNG.
    final type = lookupMimeType('', headerBytes: bytes) ?? mimeType;
    final extension = switch (type.toLowerCase()) {
      'image/jpeg' || 'image/jpg' => 'jpg',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      _ => 'png',
    };
    _controller.addAttachment(
      AcpAttachmentCandidate.memory(
        name: 'Pasted image.$extension',
        bytes: bytes,
        mimeType: type,
      ),
      photo: true,
    );
    _focusNode.requestFocus();
  }

  void _handleExternalKey(TerminalKey key) {
    final sendArmed =
        widget.focusController?.isSendModifierArmed?.call() ?? false;
    final slashKey = switch (key) {
      TerminalKey.arrowDown => _SlashKey.next,
      TerminalKey.arrowUp => _SlashKey.previous,
      TerminalKey.tab => _SlashKey.accept,
      // The toolbar's Enter with its Ctrl armed still sends.
      TerminalKey.enter when !sendArmed => _SlashKey.accept,
      _ => null,
    };
    if (slashKey != null && _handleSlashKey(slashKey)) {
      _focusNode.requestFocus();
      return;
    }
    final caret = _controller.caret.clamp(0, _controller.text.length);
    switch (key) {
      case TerminalKey.escape:
        if (_controller.isSlashActive) {
          _controller.dismissSlash();
        } else if (_controller.isEditingQueuedPrompt) {
          _controller.cancelEditingQueuedPrompt();
        }
        _focusNode.unfocus();
      case TerminalKey.tab:
        _insertExternalText('\t');
      case TerminalKey.enter:
        // The toolbar's Enter with its Ctrl armed sends; the toolbar
        // consumes the one-shot modifier after this returns.
        if (sendArmed) {
          if (_controller.canSend) unawaited(_controller.send());
          return;
        }
        _insertExternalText('\n');
      case TerminalKey.arrowLeft:
        _controller.setText(
          _controller.text,
          caret: _caretBeside(caret, forward: false),
        );
      case TerminalKey.arrowRight:
        _controller.setText(
          _controller.text,
          caret: _caretBeside(caret, forward: true),
        );
      case TerminalKey.arrowUp || TerminalKey.pageUp || TerminalKey.home:
        _controller.setText(_controller.text, caret: 0);
      case TerminalKey.arrowDown || TerminalKey.pageDown || TerminalKey.end:
        _controller.setText(_controller.text, caret: _controller.text.length);
      default:
        return;
    }
    _focusNode.requestFocus();
  }

  /// The caret one whole character, such as an emoji, away from [caret].
  int _caretBeside(int caret, {required bool forward}) {
    // Covers the character around a caret that is inside one.
    final range = CharacterRange.at(_controller.text, caret);
    if (range.isEmpty) {
      if (forward) {
        range.moveNext();
      } else {
        range.moveBack();
      }
    }
    return forward
        ? _controller.text.length - range.stringAfterLength
        : range.stringBeforeLength;
  }

  Future<void> _handleAddAction(_AcpAddAction action) async {
    final actions = widget.attachmentActions;
    switch (action) {
      case _AcpAddAction.sideChat:
        await _controller.onSideChat?.call('');
      case _AcpAddAction.photos:
        await _addAttachments(actions.pickPhotos, photos: true);
      case _AcpAddAction.files:
        await _addAttachments(actions.pickFiles);
      case _AcpAddAction.audio:
        if (_controller.promptCapabilities.audio) {
          await _addAttachments(actions.pickAudio);
        }
      case _AcpAddAction.remoteFiles:
        await _addAttachments(actions.pickRemoteFiles);
    }
  }

  Future<void> _addAttachments(
    AcpAttachmentPick? source, {
    bool photos = false,
  }) async {
    if (source == null || !_controller.canAddAttachment) {
      return;
    }
    final List<AcpAttachmentCandidate> candidates;
    try {
      candidates = await source(context);
    } on Exception catch (error) {
      // Android pickers report a busy picker or missing document provider as
      // a PlatformException, and reading a picked file can fail too.
      DiagnosticsLogService.instance.warning(
        'acp.composer',
        'attachment_pick_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        _controller.reportAttachmentPickFailed();
      }
      return;
    }
    if (!mounted) {
      return;
    }
    for (final candidate in candidates) {
      if (!_controller.addAttachment(candidate, photo: photos)) {
        break;
      }
    }
    _focusNode.requestFocus();
  }

  Future<void> _handlePrimaryAction({AcpSteeringTarget? steerTarget}) async {
    if (!_controller.canSend) return;
    if (steerTarget != null &&
        !_controller.matchesSteeringSession(steerTarget)) {
      return;
    }
    final expectedSessionKey = steerTarget?.sessionKey;
    void Function(AcpSessionKey key, String localMessageId)? onQueued;
    if (steerTarget != null && widget.onSteerQueuedPrompt != null) {
      final callback = widget.onSteerQueuedPrompt!;
      final fallback = widget.onSteerFallbackToQueue;
      onQueued = (key, id) {
        if (_controller.matchesSteeringTarget(steerTarget)) {
          callback(key, id, expectedTurnToken: steerTarget.turnToken);
        } else if (_controller.matchesSteeringSession(steerTarget)) {
          fallback?.call(key, id);
        }
      };
    }
    await _controller.send(
      expectedSessionKey: expectedSessionKey,
      onQueued: onQueued,
    );
    if (!mounted || _controller.sendingPaused) return;
    if (steerTarget != null &&
        !_controller.matchesSteeringSession(steerTarget)) {
      return;
    }
    final error = _controller.error;
    if (error != null &&
        error.isUploadRecoverable &&
        _controller.attachments.isNotEmpty) {
      await _confirmRemoteUpload(steerTarget: steerTarget, onQueued: onQueued);
    }
  }

  Future<void> _handleSteeringAction() async {
    final target = _controller.captureSteeringTarget();
    if (target == null || widget.onSteerQueuedPrompt == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('Cannot steer this turn. Your message is still here.'),
        ),
      );
      return;
    }
    await _handlePrimaryAction(steerTarget: target);
  }

  Future<void> _stopActiveTurn() => _controller.cancel();

  Widget _buildField(
    ThemeData theme, {
    required bool singleLine,
    required EdgeInsets contentPadding,
    required bool shellMode,
  }) {
    final scheme = theme.colorScheme;
    final baseStyle = theme.textTheme.bodyMedium?.copyWith(
      fontSize: _composerFontSize,
      height: _composerLineHeight,
    );
    final textStyle = shellMode
        ? AcpChatTypography.monoStyleOf(context).copyWith(
            fontSize: _composerFontSize - 1,
            height:
                (_composerFontSize * _composerLineHeight) /
                (_composerFontSize - 1),
          )
        : baseStyle;
    return TextField(
      key: const ValueKey('acp-composer-field'),
      controller: _text,
      focusNode: _focusNode,
      scrollController: _fieldScroll,
      readOnly: !_controller.isEditable,
      minLines: 1,
      // Folded to one line, a long draft runs off the row's end instead of
      // stopping at a word break that reads like the end of the message.
      maxLines: singleLine ? 1 : null,
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      textCapitalization: shellMode
          ? TextCapitalization.none
          : TextCapitalization.sentences,
      textAlignVertical: TextAlignVertical.top,
      cursorColor: shellMode ? scheme.tertiary : null,
      contentInsertionConfiguration: ContentInsertionConfiguration(
        onContentInserted: _handleInsertedContent,
      ),
      style: textStyle?.copyWith(color: scheme.onSurface),
      decoration: InputDecoration(
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        isDense: true,
        filled: false,
        contentPadding: contentPadding,
        hintText: 'Message the agent',
        hintMaxLines: 1,
        hintStyle: baseStyle?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );
  }

  Future<void> _confirmRemoteUpload({
    AcpSteeringTarget? steerTarget,
    void Function(AcpSessionKey key, String localMessageId)? onQueued,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Upload to the server?'),
        content: const Text(
          'These attachments are too large or not supported inline. Upload '
          'them to the host\'s private directory and attach a link instead?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Upload'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _controller.sendingPaused) {
      return;
    }
    if (steerTarget != null &&
        !_controller.matchesSteeringSession(steerTarget)) {
      if (_controller.error?.isUploadRecoverable ?? false) {
        _controller.clearError();
      }
      return;
    }
    _controller.enableRemoteUploadFallback();
    await _controller.send(
      expectedSessionKey: steerTarget?.sessionKey,
      onQueued: onQueued,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return AnimatedBuilder(
      animation: _rebuildTriggers,
      builder: (context, _) {
        _clampHighlight();
        final busy = _controller.activity != AcpComposerActivity.idle;
        final shellMode = _controller.isShellCommandMode;
        final editingQueued = _controller.isEditingQueuedPrompt;
        final sideChat =
            _controller.onSideChat != null &&
            _controller.isSessionReady &&
            !_controller.sendingPaused;
        final queueing =
            busy && (_controller.canSend || shellMode || editingQueued);
        final isDark = theme.brightness == Brightness.dark;
        final composerSurface = resolveAcpFloatingSurfaceColor(
          scheme,
          tint: shellMode ? scheme.tertiary : null,
          tintOpacity: shellMode ? (isDark ? 0.06 : 0.08) : 0,
        );
        final restingBorderColor = resolveAcpFloatingBorderColor(scheme);
        final unfocusedBorderColor = shellMode
            ? Color.lerp(restingBorderColor, scheme.tertiary, 0.45)!
            : restingBorderColor;
        final focusedBorderColor = shellMode ? scheme.tertiary : scheme.primary;
        final expansion = _expansionCurve.value;
        final folded = 1 - expansion;
        // The rest of a long draft unrolls once the first line has mostly
        // risen out of the opening toolbar row, so lower lines never show
        // through it.
        final unroll = _unrollInterval.transform(expansion);
        // A desktop composer never folds, so its border still follows focus.
        final emphasis = _collapsible
            ? expansion
            : (_focusNode.hasFocus ? 1.0 : 0.0);
        final trailingWidth =
            AcpComposer.actionSize +
            (queueing ? AcpComposer.actionSize + 2 : 0);
        final attachmentCount = _controller.attachments.length;
        final borderWidth = lerpDouble(1, _focusedBorderWidth, emphasis)!;
        // The folded row grows past its 52 px once large text needs it, so
        // the line is never cut off.
        final lineHeight =
            MediaQuery.textScalerOf(context).scale(_composerFontSize) *
            _composerLineHeight;
        final foldedPadding = math.max(
          _collapsedFieldMinPadding,
          (_collapsedComposerHeight - lineHeight) / 2,
        );
        final foldedHeight = lineHeight + 2 * foldedPadding;
        // A capsule while folded, so the round buttons sit concentric with
        // its ends.
        final radius = lerpDouble(
          foldedHeight / 2 + _focusedBorderWidth,
          FluttyTheme.radiusLg,
          expansion,
        )!;
        return Focus(
          focusNode: _composerFocus,
          includeSemantics: false,
          child: SafeArea(
            top: false,
            bottom: widget.useBottomSafeArea,
            child: Padding(
              // The transcript's side padding, so the composer's edges, its
              // add button and its send button line up with the cards above.
              padding: EdgeInsets.fromLTRB(
                kAcpMessageThreadPadding.left,
                6,
                kAcpMessageThreadPadding.right,
                FluttyTheme.spacingSm,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_controller.isSlashActive)
                    Flexible(
                      child: KeyedSubtree(
                        key: const ValueKey('acp-slash-picker'),
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: AcpSlashCommandPicker(
                            commands: _controller.slashCommands,
                            highlightedIndex: _highlightedSlash,
                            onHighlightChanged: (index) =>
                                setState(() => _highlightedSlash = index),
                            onSelected: _selectSlash,
                          ),
                        ),
                      ),
                    ),
                  if (editingQueued)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: _EditingQueuedPromptBanner(
                        onCancel: _controller.cancelEditingQueuedPrompt,
                      ),
                    ),
                  if (_controller.turnRecovery case final recovery?
                      when !editingQueued)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: AcpTurnRecoveryBanner(
                        recovery: recovery,
                        onEdit: () {
                          _controller.editLastPrompt();
                          _focusNode.requestFocus();
                        },
                        onDismiss: _controller.dismissTurnRecovery,
                      ),
                    ),
                  if (_controller.error != null)
                    KeyedSubtree(
                      key: const ValueKey('acp-error-banner'),
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: _ErrorBanner(
                          error: _controller.error!,
                          onDismiss: _controller.clearError,
                          onRetry: _controller.canRetryFailedPrompt
                              ? () => unawaited(_controller.retryFailedPrompt())
                              : null,
                          onUpload:
                              _controller.error!.isUploadRecoverable &&
                                  _controller.attachments.isNotEmpty
                              ? _confirmRemoteUpload
                              : null,
                        ),
                      ),
                    ),
                  if (_controller.restoredDraftNotice case final notice?
                      when !editingQueued)
                    KeyedSubtree(
                      key: const ValueKey('acp-restored-draft-banner'),
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: AcpRestoredDraftBanner(
                          notice: notice,
                          onDismiss: _controller.dismissRestoredDraftNotice,
                        ),
                      ),
                    ),
                  AcpComposerSelectorScope(
                    onSelectorOpened: _onSelectorOpened,
                    onSelectorClosed: _onSelectorClosed,
                    child: TextFieldTapRegion(
                      child: AcpFloatingSurface(
                        surfaceKey: const ValueKey('acp-composer-surface'),
                        borderRadius: BorderRadius.circular(radius),
                        color: composerSurface,
                        borderColor: Color.lerp(
                          unfocusedBorderColor,
                          focusedBorderColor,
                          emphasis,
                        ),
                        borderWidth: borderWidth,
                        // The add and send buttons hold one place, bottom-anchored,
                        // in both states: folded, the field shares their row;
                        // opening lifts it above them while the toolbar row opens
                        // beneath it.
                        child: Padding(
                          // The focused border's width in both states, so focus
                          // does not move the content by the half pixel it adds.
                          padding: const EdgeInsets.all(_focusedBorderWidth),
                          child: Stack(
                            children: [
                              Padding(
                                padding: EdgeInsets.only(
                                  bottom: _composerToolbarHeight * expansion,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (_controller.attachments.isNotEmpty)
                                      ExcludeSemantics(
                                        excluding: !_expanded,
                                        child: _ComposerReveal(
                                          fraction: unroll,
                                          collapsedHeight: 0,
                                          child: KeyedSubtree(
                                            key: const ValueKey(
                                              'acp-attachments',
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.fromLTRB(
                                                    8,
                                                    8,
                                                    8,
                                                    0,
                                                  ),
                                              child: AcpAttachmentStrip(
                                                attachments:
                                                    _controller.attachments,
                                                enabled: _controller.isEditable,
                                                onRemove: _controller
                                                    .removeAttachment,
                                                onRetry:
                                                    _controller.retryAttachment,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    KeyedSubtree(
                                      key: const ValueKey('acp-input-row'),
                                      child: Padding(
                                        // Folded, the line sits between the buttons.
                                        padding: EdgeInsetsDirectional.only(
                                          start:
                                              (_composerToolbarInset +
                                                  AcpComposer.actionSize -
                                                  _foldedFieldOverlap) *
                                              folded,
                                          end:
                                              (_composerToolbarInset +
                                                  trailingWidth -
                                                  _foldedFieldOverlap) *
                                              folded,
                                        ),
                                        child: _ComposerReveal(
                                          fraction: unroll,
                                          collapsedHeight: foldedHeight,
                                          // Folded, only the first line: a multiline
                                          // field puts its second line in what is
                                          // the single line's bottom padding.
                                          collapsedClipInset: foldedPadding,
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(
                                              minHeight: lerpDouble(
                                                foldedHeight,
                                                56,
                                                expansion,
                                              )!,
                                              maxHeight: 168,
                                            ),
                                            child: _buildField(
                                              theme,
                                              // Multiline from the moment it starts
                                              // to open until it has finished folding.
                                              singleLine:
                                                  !_expanded &&
                                                  _expansion.isDismissed,
                                              contentPadding: EdgeInsets.lerp(
                                                EdgeInsets.symmetric(
                                                  horizontal:
                                                      _foldedFieldPadding,
                                                  vertical: foldedPadding,
                                                ),
                                                _expandedFieldPadding,
                                                expansion,
                                              )!,
                                              shellMode: shellMode,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              // Folded, a draft longer than the row fades out
                              // before send instead of stopping mid-letter. Always
                              // built, so the toolbar after it keeps its element.
                              PositionedDirectional(
                                end: _composerToolbarInset + trailingWidth + 4,
                                bottom: 0,
                                width: 24,
                                height: foldedHeight,
                                child: IgnorePointer(
                                  child: Opacity(
                                    opacity: _controller.text.isNotEmpty
                                        ? folded
                                        : 0,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin:
                                              AlignmentDirectional.centerStart,
                                          end: AlignmentDirectional.centerEnd,
                                          colors: [
                                            composerSurface.withAlpha(0),
                                            composerSurface,
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              // The row fills in as it opens, so lines of a long
                              // draft still rising out of it fade under it rather
                              // than show through the controls. A layer of its
                              // own: a decoration takes every tap inside its shape.
                              PositionedDirectional(
                                start: 0,
                                end: 0,
                                bottom: 0,
                                height: _composerToolbarHeight,
                                child: IgnorePointer(
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: composerSurface.withValues(
                                        alpha: expansion,
                                      ),
                                      borderRadius: BorderRadius.vertical(
                                        bottom: Radius.circular(
                                          math.max(
                                            0,
                                            radius - _focusedBorderWidth,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              PositionedDirectional(
                                start: 0,
                                end: 0,
                                bottom: 0,
                                child: Padding(
                                  key: const ValueKey('acp-composer-toolbar'),
                                  padding: const EdgeInsets.fromLTRB(
                                    _composerToolbarInset,
                                    0,
                                    _composerToolbarInset,
                                    4,
                                  ),
                                  child: Row(
                                    children: [
                                      _AddButton(
                                        actions: widget.attachmentActions,
                                        sideChat: sideChat,
                                        enabled:
                                            !shellMode &&
                                            _controller.isEditable &&
                                            (sideChat ||
                                                widget.attachmentActions
                                                    .hasAnyFor(
                                                      audioSupported: _controller
                                                          .promptCapabilities
                                                          .audio,
                                                    )),
                                        attachmentsEnabled:
                                            _controller.canAddAttachment,
                                        audioSupported: _controller
                                            .promptCapabilities
                                            .audio,
                                        onSelected: _handleAddAction,
                                        // Folded, the strip is hidden; the count
                                        // keeps what will be sent in view.
                                        attachmentCount: attachmentCount,
                                        // Gone before the rising line reaches it.
                                        countOpacity: attachmentCount > 0
                                            ? (1 - expansion / 0.4).clamp(0, 1)
                                            : 0,
                                      ),
                                      if (widget.controls != null ||
                                          shellMode) ...[
                                        const SizedBox(width: 2),
                                        Expanded(
                                          // Kept mounted while folded, so a menu
                                          // opened from a control still delivers
                                          // its choice.
                                          child: ExcludeFocus(
                                            excluding: !_expanded,
                                            child: ExcludeSemantics(
                                              excluding: !_expanded,
                                              child: IgnorePointer(
                                                ignoring: !_expanded,
                                                child: Opacity(
                                                  opacity: expansion,
                                                  child: Stack(
                                                    alignment:
                                                        AlignmentDirectional
                                                            .centerStart,
                                                    children: [
                                                      if (widget.controls !=
                                                          null)
                                                        Visibility(
                                                          visible: !shellMode,
                                                          maintainState: true,
                                                          child:
                                                              widget.controls!,
                                                        ),
                                                      if (shellMode)
                                                        _ShellModeIndicator(
                                                          surface:
                                                              composerSurface,
                                                          sharing: _controller
                                                              .sendsShellOutput,
                                                          onToggle:
                                                              _toggleShellSharing,
                                                        ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 2),
                                      ] else
                                        const Spacer(),
                                      if (queueing) ...[
                                        _StopTurnButton(
                                          onPressed: _stopActiveTurn,
                                        ),
                                        const SizedBox(width: 2),
                                      ],
                                      _PrimaryActionButton(
                                        activity: _controller.activity,
                                        canSend: _controller.canSend,
                                        canCancel: _controller.canCancel,
                                        queuesUntilReady:
                                            _controller.queuesUntilReady,
                                        shellMode: shellMode,
                                        sideChat: _controller.isSideChat,
                                        editingQueued: editingQueued,
                                        onSend: _handlePrimaryAction,
                                        onStop: _stopActiveTurn,
                                        onSteer:
                                            _controller.canSteerDraft &&
                                                widget.onSteerQueuedPrompt !=
                                                    null
                                            ? _handleSteeringAction
                                            : null,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

const _composerControlVisualDimension = 38.0;
// Matches the 4 px bottom toolbar inset so the 38 px circular buttons sit
// concentric with the 55 px folded capsule ends (8.5 px margin all around).
const _composerToolbarInset = 4.0;

enum _AcpAddAction { photos, files, audio, remoteFiles, sideChat }

class _ComposerToolbarButton extends StatelessWidget {
  const _ComposerToolbarButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.foregroundColor,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final Color? foregroundColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox.square(
      dimension: AcpComposer.actionSize,
      child: Center(
        child: IconButton(
          tooltip: tooltip,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(
            width: _composerControlVisualDimension,
            height: _composerControlVisualDimension,
          ),
          style: IconButton.styleFrom(
            minimumSize: const Size.square(_composerControlVisualDimension),
            maximumSize: const Size.square(_composerControlVisualDimension),
            backgroundColor: scheme.surfaceContainerHighest,
            foregroundColor: foregroundColor ?? scheme.onSurfaceVariant,
            disabledBackgroundColor: scheme.surfaceContainerHighest.withAlpha(
              90,
            ),
            disabledForegroundColor: scheme.onSurfaceVariant.withAlpha(90),
          ),
          onPressed: onPressed,
          icon: Icon(icon, size: 20),
        ),
      ),
    );
  }
}

class _AddButton extends StatefulWidget {
  const _AddButton({
    required this.actions,
    required this.sideChat,
    required this.enabled,
    required this.attachmentsEnabled,
    required this.audioSupported,
    required this.onSelected,
    this.attachmentCount = 0,
    this.countOpacity = 0,
  });

  final AcpComposerAttachmentActions actions;
  final bool sideChat;
  final bool enabled;
  final bool attachmentsEnabled;
  final bool audioSupported;
  final ValueChanged<_AcpAddAction> onSelected;

  /// Attachments waiting to be sent, counted on the button while the
  /// composer is folded and the strip that lists them is hidden.
  final int attachmentCount;
  final double countOpacity;

  @override
  State<_AddButton> createState() => _AddButtonState();
}

class _AddButtonState extends State<_AddButton> {
  var _menuOpen = false;
  AcpComposerSelectorScope? _selectorScope;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _selectorScope = AcpComposerSelectorScope.maybeOf(context);
  }

  @override
  void dispose() {
    if (_menuOpen) {
      _menuOpen = false;
      _selectorScope?.onSelectorClosed();
    }
    super.dispose();
  }

  void _handleMenuOpen() {
    if (_menuOpen) return;
    _menuOpen = true;
    _selectorScope?.onSelectorOpened();
  }

  void _handleMenuClose() {
    if (!_menuOpen) return;
    _menuOpen = false;
    _selectorScope?.onSelectorClosed();
  }

  Widget _countBadge(ColorScheme scheme) => Semantics(
    label: widget.attachmentCount == 1
        ? '1 attachment'
        : '${widget.attachmentCount} attachments',
    child: ExcludeSemantics(
      child: Container(
        key: const ValueKey('acp-attachment-count'),
        // Grows with large text rather than cutting the count off.
        constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          // Inverted neutral: send keeps the one accent in the row.
          color: scheme.onSurface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: scheme.surfaceContainerHigh, width: 1.5),
        ),
        child: Text(
          '${widget.attachmentCount}',
          style: FluttyTheme.displayMono(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0,
            color: scheme.surface,
          ).copyWith(height: 1),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final itemStyle = TerminalMenuStyles.itemButtonStyle(context);
    return MenuAnchor(
      childFocusNode: TerminalMenuStyles.anchorFocusNode,
      animated: true,
      onOpen: _handleMenuOpen,
      onClose: _handleMenuClose,
      alignmentOffset: const Offset(0, TerminalMenuStyles.cascadeGap),
      style: TerminalMenuStyles.menuStyle(
        context,
        minimumSize: const Size(210, 0),
      ).copyWith(alignment: AlignmentDirectional.bottomStart),
      menuChildren: [
        if (widget.sideChat)
          TextFieldTapRegion(
            child: MenuItemButton(
              requestFocusOnHover: false,
              style: itemStyle,
              leadingIcon: const Icon(Icons.forum_outlined),
              onPressed: () => widget.onSelected(_AcpAddAction.sideChat),
              child: const Text('Side chat'),
            ),
          ),
        if (widget.actions.pickPhotos != null)
          TextFieldTapRegion(
            child: MenuItemButton(
              requestFocusOnHover: false,
              style: itemStyle,
              leadingIcon: const Icon(Icons.photo_library_outlined),
              onPressed: widget.attachmentsEnabled
                  ? () => widget.onSelected(_AcpAddAction.photos)
                  : null,
              child: const Text('Photo or video'),
            ),
          ),
        if (widget.actions.pickFiles != null)
          TextFieldTapRegion(
            child: MenuItemButton(
              requestFocusOnHover: false,
              style: itemStyle,
              leadingIcon: const Icon(Icons.attach_file),
              onPressed: widget.attachmentsEnabled
                  ? () => widget.onSelected(_AcpAddAction.files)
                  : null,
              child: const Text('Choose file'),
            ),
          ),
        if (widget.audioSupported && widget.actions.pickAudio != null)
          TextFieldTapRegion(
            child: MenuItemButton(
              requestFocusOnHover: false,
              style: itemStyle,
              leadingIcon: const Icon(Icons.audio_file_outlined),
              onPressed: widget.attachmentsEnabled
                  ? () => widget.onSelected(_AcpAddAction.audio)
                  : null,
              child: const Text('Audio file'),
            ),
          ),
        if (widget.actions.pickRemoteFiles != null)
          TextFieldTapRegion(
            child: MenuItemButton(
              requestFocusOnHover: false,
              style: itemStyle,
              leadingIcon: const Icon(Icons.cloud_outlined),
              onPressed: widget.attachmentsEnabled
                  ? () => widget.onSelected(_AcpAddAction.remoteFiles)
                  : null,
              child: const Text('Remote file (SFTP)'),
            ),
          ),
      ],
      builder: (context, menuController, _) => SizedBox.square(
        dimension: AcpComposer.actionSize,
        child: Center(
          child: IconButton(
            tooltip: 'Add to prompt',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(
              width: _composerControlVisualDimension,
              height: _composerControlVisualDimension,
            ),
            style: IconButton.styleFrom(
              minimumSize: const Size.square(_composerControlVisualDimension),
              maximumSize: const Size.square(_composerControlVisualDimension),
              padding: EdgeInsets.zero,
            ),
            onPressed: widget.enabled
                ? () => menuController.isOpen
                      ? menuController.close()
                      : menuController.open()
                : null,
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                DecoratedBox(
                  key: const ValueKey('acp-add-button-visual'),
                  decoration: BoxDecoration(
                    color: widget.enabled
                        ? scheme.surfaceContainerHighest
                        : scheme.surfaceContainerHighest.withAlpha(90),
                    shape: BoxShape.circle,
                  ),
                  child: SizedBox.square(
                    dimension: _composerControlVisualDimension,
                    child: Icon(
                      Icons.add,
                      size: 22,
                      color: widget.enabled
                          ? scheme.onSurfaceVariant
                          : scheme.onSurfaceVariant.withAlpha(90),
                    ),
                  ),
                ),
                if (widget.countOpacity > 0)
                  PositionedDirectional(
                    top: -5,
                    end: -6,
                    child: Opacity(
                      opacity: widget.countOpacity,
                      child: _countBadge(scheme),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows [child] cut to a height between [collapsedHeight] and its own, at
/// [fraction] of the way to its own, keeping its top.
///
/// The composer opens and folds through this, so a draft of many lines
/// unrolls from the folded row instead of jumping to its full height.
class _ComposerReveal extends SingleChildRenderObjectWidget {
  const _ComposerReveal({
    required this.fraction,
    required this.collapsedHeight,
    required Widget super.child,
    this.collapsedClipInset = 0,
  });

  final double fraction;
  final double collapsedHeight;

  /// How much shorter than its height the visible part is when folded,
  /// easing to nothing as it opens.
  final double collapsedClipInset;

  @override
  _RenderComposerReveal createRenderObject(BuildContext context) =>
      _RenderComposerReveal(
        fraction: fraction,
        collapsedHeight: collapsedHeight,
        collapsedClipInset: collapsedClipInset,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderComposerReveal renderObject,
  ) {
    renderObject
      ..fraction = fraction
      ..collapsedHeight = collapsedHeight
      ..collapsedClipInset = collapsedClipInset;
  }
}

class _RenderComposerReveal extends RenderProxyBox {
  _RenderComposerReveal({
    required double fraction,
    required double collapsedHeight,
    required double collapsedClipInset,
  }) : _fraction = fraction,
       _collapsedHeight = collapsedHeight,
       _collapsedClipInset = collapsedClipInset;

  double get fraction => _fraction;
  double _fraction;
  set fraction(double value) {
    if (value == _fraction) return;
    _fraction = value;
    markNeedsLayout();
  }

  double get collapsedHeight => _collapsedHeight;
  double _collapsedHeight;
  set collapsedHeight(double value) {
    if (value == _collapsedHeight) return;
    _collapsedHeight = value;
    markNeedsLayout();
  }

  double get collapsedClipInset => _collapsedClipInset;
  double _collapsedClipInset;
  set collapsedClipInset(double value) {
    if (value == _collapsedClipInset) return;
    _collapsedClipInset = value;
    markNeedsPaint();
  }

  final _clip = LayerHandle<ClipRectLayer>();

  Rect get _clipRect => Rect.fromLTWH(
    0,
    0,
    size.width,
    math.max(
      0,
      size.height - _collapsedClipInset * (1 - _fraction.clamp(0, 1)),
    ),
  );

  double _shownHeight(double natural) => lerpDouble(
    math.min(_collapsedHeight, natural),
    natural,
    _fraction.clamp(0, 1),
  )!;

  bool get _clipsChild =>
      child != null && _clipRect.height < child!.size.height;

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    final child = this.child;
    if (child == null) return constraints.smallest;
    final natural = child.getDryLayout(constraints.copyWith(minHeight: 0));
    return constraints.constrain(
      Size(natural.width, _shownHeight(natural.height)),
    );
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.copyWith(minHeight: 0), parentUsesSize: true);
    size = constraints.constrain(
      Size(child.size.width, _shownHeight(child.size.height)),
    );
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      _shownHeight(super.computeMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _shownHeight(super.computeMaxIntrinsicHeight(width));

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      size.contains(position) && super.hitTest(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    if (!_clipsChild) {
      _clip.layer = null;
      super.paint(context, offset);
      return;
    }
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      _clipRect,
      super.paint,
      oldLayer: _clip.layer,
    );
  }

  // The whole box, not the tighter folded clip: a tap anywhere in the row
  // reaches the field, so its semantics keep the row's full height.
  @override
  Rect? describeApproximatePaintClip(RenderObject child) =>
      _clipsChild ? Offset.zero & size : null;

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}

class _ShellModeIndicator extends StatelessWidget {
  const _ShellModeIndicator({
    required this.surface,
    required this.sharing,
    required this.onToggle,
  });

  final Color surface;
  final bool sharing;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = legibleColor(
      theme.colorScheme.tertiary,
      background: surface,
    );
    final label = sharing ? 'Send output to agent' : 'Keep in chat only';
    return Semantics(
      liveRegion: true,
      toggled: sharing,
      child: Tooltip(
        message: sharing
            ? 'Switch to !! to run without sending'
            : 'Switch to ! to send output to the agent',
        child: TextFieldTapRegion(
          child: TextButton(
            key: const ValueKey('acp-shell-mode-indicator'),
            style: TextButton.styleFrom(
              foregroundColor: accent,
              minimumSize: const Size(44, 44),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onToggle,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  sharing ? Icons.send_outlined : Icons.lock_outline,
                  size: 16,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(height: 1.1),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EditingQueuedPromptBanner extends StatelessWidget {
  const _EditingQueuedPromptBanner({required this.onCancel});

  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = legibleColor(
      scheme.primary,
      background: resolveAcpFloatingSurfaceColor(scheme),
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: AcpFloatingSurface(
        surfaceKey: const ValueKey('acp-editing-queued-banner'),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(
            start: AcpCardMetrics.inset,
          ),
          child: Row(
            children: [
              ExcludeSemantics(
                child: AcpCardLeading(
                  child: Icon(
                    Icons.edit_outlined,
                    size: AcpCardMetrics.leadingExtent,
                    color: accent,
                  ),
                ),
              ),
              const SizedBox(width: AcpCardMetrics.leadingGap),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: FluttyTheme.spacingSm,
                  ),
                  child: Text(
                    'Editing queued message',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('acp-editing-queued-cancel'),
                tooltip: 'Cancel edit',
                padding: const EdgeInsetsDirectional.only(
                  start:
                      44 - AcpCardMetrics.disclosureSize - AcpCardMetrics.inset,
                  end: AcpCardMetrics.inset,
                ),
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsetsDirectional.only(
                    start:
                        44 -
                        AcpCardMetrics.disclosureSize -
                        AcpCardMetrics.inset,
                    end: AcpCardMetrics.inset,
                  ),
                ),
                icon: Icon(
                  Icons.close,
                  size: AcpCardMetrics.disclosureSize,
                  color: scheme.onSurfaceVariant,
                ),
                onPressed: onCancel,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PrimaryActionButton extends StatefulWidget {
  const _PrimaryActionButton({
    required this.activity,
    required this.canSend,
    required this.canCancel,
    required this.queuesUntilReady,
    required this.shellMode,
    required this.sideChat,
    required this.editingQueued,
    required this.onSend,
    required this.onStop,
    required this.onSteer,
  });

  final AcpComposerActivity activity;
  final bool canSend;
  final bool canCancel;

  /// Whether a message sent now waits for the agent to finish starting.
  final bool queuesUntilReady;

  /// Whether the draft starts with `!` to run directly in an inline terminal.
  final bool shellMode;

  final bool sideChat;

  /// Whether submitting replaces an existing queued prompt in-place.
  final bool editingQueued;
  final VoidCallback onSend;
  final VoidCallback onStop;
  final VoidCallback? onSteer;

  @override
  State<_PrimaryActionButton> createState() => _PrimaryActionButtonState();
}

/// Options offered by holding or swiping up on the queue button.
///
/// Ordered top-to-bottom so [steer] sits nearest the button and a short upward
/// swipe lands straight on it.
enum _SendOption {
  queue,
  steer;

  IconData get icon => switch (this) {
    _SendOption.queue => Icons.schedule_send_rounded,
    _SendOption.steer => Icons.turn_right_rounded,
  };

  String get label => switch (this) {
    _SendOption.queue => 'Queue message',
    _SendOption.steer => 'Steer now',
  };

  Key get itemKey => switch (this) {
    _SendOption.queue => const ValueKey('acp-send-option-queue'),
    _SendOption.steer => const ValueKey('acp-send-option-steer'),
  };
}

enum _SendOptionsMenuMode { drag, sticky }

class _SendOptionsMenuLayout {
  const _SendOptionsMenuLayout({required this.rect, required this.rowHeights});

  final Rect rect;
  final Map<_SendOption, double> rowHeights;

  double rowHeight(_SendOption option) =>
      rowHeights[option] ?? TerminalMenuStyles.itemHeight;
}

class _PrimaryActionButtonState extends State<_PrimaryActionButton> {
  static const _menuMinWidth = 200.0;
  static const _menuGap = TerminalMenuStyles.cascadeGap;
  static const _menuScreenMargin = TerminalMenuStyles.screenMargin;
  static const _menuBorderWidth = 1.0;
  static const _menuItemVerticalPadding = 4.0;
  static const _menuRowChromeWidth =
      2 * _menuBorderWidth +
      2 * TerminalMenuStyles.itemHorizontalPadding +
      TerminalMenuStyles.iconSize +
      TerminalMenuStyles.iconLabelGap;

  final _buttonAnchorKey = GlobalKey();
  final _overlayController = OverlayPortalController();
  late final FocusNode _buttonFocusNode = FocusNode(
    debugLabel: 'acp primary action button',
    onKeyEvent: _handleButtonKeyEvent,
  );
  late final FocusNode _menuFocusNode = FocusNode(
    debugLabel: 'acp send options menu',
    onKeyEvent: _handleMenuKeyEvent,
  );
  AcpComposerSelectorScope? _selectorScope;
  _SendOptionsMenuMode? _menuMode;
  _SendOption? _highlightedOption;
  bool _openedByKeyboard = false;
  bool _escapeHandlerListening = false;
  int? _steerablePressPointer;
  bool _steerablePressEnded = false;
  bool _steerableEligibilityLost = false;

  bool _isOptionEnabled(_SendOption option) {
    if (_menuMode == _SendOptionsMenuMode.drag && _steerableEligibilityLost) {
      return false;
    }
    return switch (option) {
      _SendOption.queue =>
        widget.canSend && !widget.shellMode && !widget.editingQueued,
      _SendOption.steer => widget.onSteer != null,
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _selectorScope = AcpComposerSelectorScope.maybeOf(context);
  }

  @override
  void didUpdateWidget(covariant _PrimaryActionButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_steerablePressPointer != null &&
        oldWidget.onSteer != null &&
        widget.onSteer == null) {
      _steerableEligibilityLost = true;
    }
    if (_highlightedOption case final option? when !_isOptionEnabled(option)) {
      _highlightedOption = null;
    }
  }

  @override
  void dispose() {
    _setEscapeHandlerListening(false);
    if (_menuMode != null) {
      _menuMode = null;
      _selectorScope?.onSelectorClosed();
    }
    _buttonFocusNode.dispose();
    _menuFocusNode.dispose();
    super.dispose();
  }

  void _setEscapeHandlerListening(bool listen) {
    if (listen == _escapeHandlerListening) return;
    _escapeHandlerListening = listen;
    if (listen) {
      HardwareKeyboard.instance.addHandler(_handleGlobalKeyEvent);
    } else {
      HardwareKeyboard.instance.removeHandler(_handleGlobalKeyEvent);
    }
  }

  bool _handleGlobalKeyEvent(KeyEvent event) {
    if (!mounted || _menuMode == null) return false;
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    _closeMenu(restoreFocus: true);
    return true;
  }

  bool _isContextMenuKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey == LogicalKeyboardKey.contextMenu) {
      return true;
    }
    final keyboard = HardwareKeyboard.instance;
    return event.logicalKey == LogicalKeyboardKey.f10 &&
        keyboard.isShiftPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isMetaPressed;
  }

  KeyEventResult _handleButtonKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isContextMenuKey(event)) return KeyEventResult.ignored;
    if (_menuMode != null) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    if (widget.onSteer == null) return KeyEventResult.ignored;
    _openStickyMenu(fromKeyboard: true);
    return KeyEventResult.handled;
  }

  KeyEventResult _handleMenuKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        _isContextMenuKey(event)) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp ||
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      final enabled = [
        for (final option in _SendOption.values)
          if (_isOptionEnabled(option)) option,
      ];
      if (enabled.isEmpty) return KeyEventResult.handled;
      final current = _highlightedOption;
      final next = switch (current) {
        null =>
          event.logicalKey == LogicalKeyboardKey.arrowUp
              ? enabled.last
              : enabled.first,
        final current => () {
          final index = enabled.indexOf(current);
          if (index == -1) return enabled.first;
          final delta = event.logicalKey == LogicalKeyboardKey.arrowDown
              ? 1
              : -1;
          return enabled[(index + delta) % enabled.length];
        }(),
      };
      setState(() => _highlightedOption = next);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter ||
        event.logicalKey == LogicalKeyboardKey.space) {
      final option = _highlightedOption;
      if (option != null && _isOptionEnabled(option)) {
        _selectStickyOption(option);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Rect? _buttonGlobalRect() {
    final renderObject = _buttonAnchorKey.currentContext?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return null;
    }
    return renderObject.localToGlobal(Offset.zero) & renderObject.size;
  }

  Rect? _usableOverlayRect(RenderBox overlayBox) {
    final overlayContext = Overlay.maybeOf(context)?.context;
    final overlayMedia = overlayContext == null
        ? null
        : MediaQuery.maybeOf(overlayContext);
    final localMedia = MediaQuery.maybeOf(context);
    double edgeInset(double Function(EdgeInsets) select) {
      var inset = 0.0;
      if (overlayMedia != null) {
        inset = math.max(
          inset,
          math.max(
            select(overlayMedia.padding),
            select(overlayMedia.viewInsets),
          ),
        );
      }
      if (localMedia != null) {
        inset = math.max(
          inset,
          math.max(select(localMedia.padding), select(localMedia.viewInsets)),
        );
      }
      return inset;
    }

    final overlaySize = overlayBox.size;
    final left = _menuScreenMargin + edgeInset((insets) => insets.left);
    final top = _menuScreenMargin + edgeInset((insets) => insets.top);
    final right =
        overlaySize.width -
        _menuScreenMargin -
        edgeInset((insets) => insets.right);
    final bottom =
        overlaySize.height -
        _menuScreenMargin -
        edgeInset((insets) => insets.bottom);
    if (right <= left || bottom <= top) return null;
    return Rect.fromLTRB(left, top, right, bottom);
  }

  ({double width, double height, Map<_SendOption, double> rowHeights})?
  _measureMenu(double maxWidth) {
    if (maxWidth <= _menuRowChromeWidth) return null;
    final textStyle = DefaultTextStyle.of(context).style
        .merge(TerminalMenuStyles.itemTextStyle(context, emphasized: true));
    final textScaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    final textHeightBehavior = DefaultTextHeightBehavior.maybeOf(context);

    var maxNaturalLabelWidth = 0.0;
    for (final option in _SendOption.values) {
      final painter = TextPainter(
        text: TextSpan(text: option.label, style: textStyle),
        textDirection: textDirection,
        textScaler: textScaler,
        locale: locale,
        textHeightBehavior: textHeightBehavior,
      );
      try {
        painter.layout();
        maxNaturalLabelWidth = math.max(
          maxNaturalLabelWidth,
          painter.width.ceilToDouble(),
        );
      } finally {
        painter.dispose();
      }
    }

    final preferredWidth = math.max(
      _menuMinWidth,
      maxNaturalLabelWidth + _menuRowChromeWidth + 1.0,
    );
    final width = math.min(preferredWidth, maxWidth);
    final labelMaxWidth = width - _menuRowChromeWidth;
    final baseFontSize = textStyle.fontSize ?? 14.0;
    final minReadableLabelWidth = math.max<double>(
      48,
      textScaler.scale(baseFontSize) * 2,
    );
    if (labelMaxWidth < minReadableLabelWidth) return null;

    final rowHeights = <_SendOption, double>{};
    var totalHeight = 2 * _menuBorderWidth;
    for (final option in _SendOption.values) {
      final painter = TextPainter(
        text: TextSpan(text: option.label, style: textStyle),
        textDirection: textDirection,
        textScaler: textScaler,
        locale: locale,
        textHeightBehavior: textHeightBehavior,
      );
      try {
        painter.layout(maxWidth: math.max(0, labelMaxWidth - 1.0));
        final rowHeight = math.max(
          TerminalMenuStyles.itemHeight,
          painter.height.ceilToDouble() + 2 * _menuItemVerticalPadding,
        );
        rowHeights[option] = rowHeight;
        totalHeight += rowHeight;
      } finally {
        painter.dispose();
      }
    }
    return (width: width, height: totalHeight, rowHeights: rowHeights);
  }

  /// Menu bounds and row heights in [overlayBox] coordinates: above the button
  /// and aligned to its end edge when there is room within safe-area and
  /// keyboard insets.
  ///
  /// Like the keyboard toolbar's Paste menu, this never opens over the button:
  /// when usable space above is too short it fits beside the button within the
  /// available side width, or returns `null` when it cannot fit without
  /// overlapping.
  _SendOptionsMenuLayout? _menuLayoutInOverlay(RenderBox overlayBox) {
    final buttonRect = _buttonGlobalRect();
    if (buttonRect == null) return null;
    final usableRect = _usableOverlayRect(overlayBox);
    if (usableRect == null) return null;

    final topLeft = overlayBox.globalToLocal(buttonRect.topLeft);
    final bottomRight = overlayBox.globalToLocal(buttonRect.bottomRight);
    final targetRect = Rect.fromPoints(topLeft, bottomRight);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    final aboveBottom = math.min(targetRect.top - _menuGap, usableRect.bottom);
    final aboveHeight = aboveBottom - usableRect.top;
    final aboveMeasure = _measureMenu(usableRect.width);
    if (aboveMeasure != null && aboveMeasure.height <= aboveHeight) {
      final preferredLeft = isRtl
          ? targetRect.left
          : targetRect.right - aboveMeasure.width;
      final maxLeft = usableRect.right - aboveMeasure.width;
      return _SendOptionsMenuLayout(
        rect: Rect.fromLTWH(
          preferredLeft.clamp(usableRect.left, maxLeft),
          aboveBottom - aboveMeasure.height,
          aboveMeasure.width,
          aboveMeasure.height,
        ),
        rowHeights: aboveMeasure.rowHeights,
      );
    }

    final leftMaxRight = math.min(targetRect.left - _menuGap, usableRect.right);
    final leftSpace = leftMaxRight - usableRect.left;
    final rightMinLeft = math.max(targetRect.right + _menuGap, usableRect.left);
    final rightSpace = usableRect.right - rightMinLeft;

    _SendOptionsMenuLayout? trySide({
      required double space,
      required bool onLeft,
    }) {
      if (space <= 0) return null;
      final measured = _measureMenu(space);
      if (measured == null || measured.height > usableRect.height) {
        return null;
      }
      final left = onLeft ? leftMaxRight - measured.width : rightMinLeft;
      final maxTop = usableRect.bottom - measured.height;
      final top = (targetRect.bottom - measured.height).clamp(
        usableRect.top,
        maxTop,
      );
      return _SendOptionsMenuLayout(
        rect: Rect.fromLTWH(left, top, measured.width, measured.height),
        rowHeights: measured.rowHeights,
      );
    }

    final preferredOnLeft = !isRtl;
    final preferredSpace = preferredOnLeft ? leftSpace : rightSpace;
    final alternateSpace = preferredOnLeft ? rightSpace : leftSpace;
    final preferredNatural = aboveMeasure?.width ?? _menuMinWidth;

    if (preferredSpace >= preferredNatural) {
      final layout = trySide(space: preferredSpace, onLeft: preferredOnLeft);
      if (layout != null) return layout;
    }
    if (alternateSpace >= preferredNatural) {
      final layout = trySide(space: alternateSpace, onLeft: !preferredOnLeft);
      if (layout != null) return layout;
    }
    if (preferredSpace >= alternateSpace) {
      return trySide(space: preferredSpace, onLeft: preferredOnLeft) ??
          trySide(space: alternateSpace, onLeft: !preferredOnLeft);
    }
    return trySide(space: alternateSpace, onLeft: !preferredOnLeft) ??
        trySide(space: preferredSpace, onLeft: preferredOnLeft);
  }

  _SendOption? _optionAtGlobalPosition(
    Offset globalPosition, {
    RenderBox? overlayBox,
    _SendOptionsMenuLayout? layout,
  }) {
    final box =
        overlayBox ?? Overlay.maybeOf(context)?.context.findRenderObject();
    if (box is! RenderBox) return null;
    final resolvedLayout = layout ?? _menuLayoutInOverlay(box);
    if (resolvedLayout == null) return null;
    final menuRect = resolvedLayout.rect;
    final globalMenuRect = box.localToGlobal(menuRect.topLeft) & menuRect.size;
    if (!globalMenuRect.contains(globalPosition)) return null;
    final localDy = globalPosition.dy - globalMenuRect.top - _menuBorderWidth;
    var cursor = 0.0;
    var matched = _SendOption.values.last;
    for (final option in _SendOption.values) {
      final rowHeight = resolvedLayout.rowHeight(option);
      if (localDy < cursor + rowHeight) {
        matched = option;
        break;
      }
      cursor += rowHeight;
    }
    return _isOptionEnabled(matched) ? matched : null;
  }

  void _openDragMenu(Offset globalPosition) {
    if (_steerableEligibilityLost || widget.onSteer == null) {
      return;
    }
    final overlayBox = Overlay.maybeOf(context)?.context.findRenderObject();
    if (overlayBox is! RenderBox) return;
    final layout = _menuLayoutInOverlay(overlayBox);
    if (layout == null) return;
    Tooltip.dismissAllToolTips();
    HapticFeedback.mediumImpact();
    final wasOpen = _menuMode != null;
    _openedByKeyboard = false;
    _menuMode = _SendOptionsMenuMode.drag;
    _highlightedOption = _optionAtGlobalPosition(
      globalPosition,
      overlayBox: overlayBox,
      layout: layout,
    );
    _setEscapeHandlerListening(true);
    if (!wasOpen) {
      _selectorScope?.onSelectorOpened();
    }
    if (!_overlayController.isShowing) {
      _overlayController.show();
    }
    setState(() {});
  }

  void _updateDragHighlight(Offset globalPosition) {
    if (_menuMode != _SendOptionsMenuMode.drag) return;
    final next = _optionAtGlobalPosition(globalPosition);
    if (next == _highlightedOption) return;
    if (next != null) {
      HapticFeedback.selectionClick();
    }
    setState(() => _highlightedOption = next);
  }

  void _releaseDragMenu(Offset globalPosition) {
    if (_menuMode != _SendOptionsMenuMode.drag) return;
    if (_steerableEligibilityLost) {
      _closeMenu();
      return;
    }
    final chosen = _optionAtGlobalPosition(globalPosition);
    _closeMenu();
    if (chosen == null) return;
    HapticFeedback.lightImpact();
    _invokeOption(chosen);
  }

  void _cancelDragMenu() {
    if (_menuMode != _SendOptionsMenuMode.drag) return;
    _closeMenu();
  }

  void _openStickyMenu({required bool fromKeyboard}) {
    if (_menuMode != null) {
      _closeMenu(restoreFocus: fromKeyboard);
      return;
    }
    if (widget.onSteer == null) return;
    final overlayBox = Overlay.maybeOf(context)?.context.findRenderObject();
    if (overlayBox is! RenderBox || _menuLayoutInOverlay(overlayBox) == null) {
      return;
    }
    Tooltip.dismissAllToolTips();
    _openedByKeyboard = fromKeyboard;
    _menuMode = _SendOptionsMenuMode.sticky;
    _highlightedOption = fromKeyboard ? _SendOption.steer : null;
    _setEscapeHandlerListening(true);
    _selectorScope?.onSelectorOpened();
    _overlayController.show();
    setState(() {});
    if (!fromKeyboard) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_openedByKeyboard ||
          _menuMode != _SendOptionsMenuMode.sticky) {
        return;
      }
      if (_menuFocusNode.canRequestFocus) {
        _menuFocusNode.requestFocus();
      }
    });
  }

  void _openStickyMenuFromPointerOrA11y() =>
      _openStickyMenu(fromKeyboard: false);

  void _closeMenu({bool restoreFocus = false}) {
    if (_menuMode == null) return;
    final shouldRestoreFocus = restoreFocus && _openedByKeyboard;
    _menuMode = null;
    _highlightedOption = null;
    _openedByKeyboard = false;
    _setEscapeHandlerListening(false);
    if (_overlayController.isShowing) {
      _overlayController.hide();
    }
    _selectorScope?.onSelectorClosed();
    setState(() {});
    if (!shouldRestoreFocus || !_buttonFocusNode.canRequestFocus) {
      return;
    }
    final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
    if (!isCurrentRoute) {
      return;
    }
    final primary = FocusManager.instance.primaryFocus;
    final focusStillInMenuOrLost =
        primary == null ||
        primary == _menuFocusNode ||
        primary == _buttonFocusNode.enclosingScope;
    if (focusStillInMenuOrLost) {
      _buttonFocusNode.requestFocus();
    }
  }

  void _selectStickyOption(_SendOption option) {
    if (!_isOptionEnabled(option)) return;
    _closeMenu();
    _invokeOption(option);
  }

  void _invokeOption(_SendOption option) {
    switch (option) {
      case _SendOption.queue:
        if (_isOptionEnabled(_SendOption.queue)) {
          widget.onSend();
        }
      case _SendOption.steer:
        widget.onSteer?.call();
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    final isPrimaryPress =
        event.kind == PointerDeviceKind.touch ||
        event.kind == PointerDeviceKind.stylus ||
        (event.buttons & kPrimaryButton) != 0;
    if (!isPrimaryPress ||
        (_steerablePressPointer != null && !_steerablePressEnded)) {
      return;
    }
    if (widget.onSteer != null) {
      _steerablePressPointer = event.pointer;
      _steerablePressEnded = false;
      _steerableEligibilityLost = false;
    } else {
      _steerablePressPointer = null;
      _steerablePressEnded = false;
      _steerableEligibilityLost = false;
    }
  }

  void _handlePointerEnd(PointerEvent event) {
    if (event.pointer != _steerablePressPointer) return;
    _steerablePressEnded = true;
    final pointer = event.pointer;
    scheduleMicrotask(() {
      if (!mounted || _steerablePressPointer != pointer) return;
      setState(() {
        _steerablePressPointer = null;
        _steerablePressEnded = false;
        _steerableEligibilityLost = false;
      });
    });
  }

  void _handleTap(VoidCallback action) {
    if (_steerableEligibilityLost) return;
    _closeMenu();
    action();
  }

  Widget _buildOverlayMenu(BuildContext overlayContext) {
    final mode = _menuMode;
    if (mode == null) return const SizedBox.shrink();
    final overlayBox = Overlay.maybeOf(context)?.context.findRenderObject();
    if (overlayBox is! RenderBox) return const SizedBox.shrink();
    final layout = _menuLayoutInOverlay(overlayBox);
    if (layout == null) return const SizedBox.shrink();
    final isSticky = mode == _SendOptionsMenuMode.sticky;
    final enabled = {
      for (final option in _SendOption.values)
        if (_isOptionEnabled(option)) option,
    };
    Widget menu = _SendOptionsMenu(
      layout: layout,
      highlightedOption: _highlightedOption,
      enabled: enabled,
      interactive: isSticky,
      onOptionHovered: isSticky
          ? (option) {
              if (option == _highlightedOption) return;
              setState(() => _highlightedOption = option);
            }
          : null,
      onOptionSelected: isSticky ? _selectStickyOption : null,
    );
    if (isSticky) {
      menu = TextFieldTapRegion(
        child: Focus(focusNode: _menuFocusNode, child: menu),
      );
    } else {
      menu = IgnorePointer(child: menu);
    }
    return Positioned.fill(
      child: Stack(
        children: [
          if (isSticky)
            Positioned.fill(
              child: GestureDetector(
                key: const ValueKey('acp-send-options-barrier'),
                behavior: HitTestBehavior.opaque,
                onTap: _closeMenu,
                onSecondaryTap: _closeMenu,
              ),
            ),
          Positioned.fromRect(rect: layout.rect, child: menu),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final busy = widget.activity != AcpComposerActivity.idle;
    final queueing =
        busy && (widget.canSend || widget.shellMode || widget.editingQueued);
    final stopping = busy && !queueing;
    final enabled = stopping ? widget.canCancel : widget.canSend;
    final label = widget.sideChat && !stopping
        ? 'Ask in side chat'
        : widget.editingQueued
        ? 'Save edit'
        : widget.shellMode
        ? 'Run command'
        : stopping
        ? 'Stop active turn'
        : (queueing || widget.queuesUntilReady ? 'Queue message' : 'Send');
    final backgroundColor = widget.editingQueued
        ? scheme.primary
        : widget.shellMode
        ? scheme.tertiary
        : (stopping ? scheme.surfaceContainerHighest : scheme.primary);
    final foregroundColor = widget.editingQueued
        ? scheme.onPrimary
        : widget.shellMode
        ? scheme.onTertiary
        : (stopping ? scheme.error : scheme.onPrimary);
    final icon = widget.sideChat && !stopping
        ? Icons.forum_outlined
        : widget.editingQueued
        ? Icons.check_rounded
        : widget.shellMode
        ? Icons.play_arrow_rounded
        : stopping
        ? Icons.stop_rounded
        : (queueing || widget.queuesUntilReady)
        ? Icons.schedule_send_rounded
        : Icons.arrow_upward_rounded;
    final iconSize = widget.editingQueued
        ? 20.0
        : widget.shellMode
        ? 21.0
        : stopping
        ? 18.0
        : (queueing || widget.queuesUntilReady)
        ? 18.0
        : 20.0;
    final action = enabled ? (stopping ? widget.onStop : widget.onSend) : null;
    final onPressed = action == null ? null : () => _handleTap(action);
    final canOpenMenu = widget.onSteer != null;
    final menuOpen = _menuMode != null;
    final keepMenuGestureRecognizers =
        canOpenMenu || _steerablePressPointer != null || menuOpen;
    final composerSurface = resolveAcpFloatingSurfaceColor(scheme);
    final indicatorBackground = menuOpen
        ? scheme.primaryContainer
        : Color.lerp(composerSurface, scheme.onSurface, isDark ? 0.16 : 0.08)!;
    final indicatorForeground = menuOpen
        ? scheme.onPrimaryContainer
        : scheme.onSurface;
    return OverlayPortal(
      controller: _overlayController,
      overlayChildBuilder: _buildOverlayMenu,
      child: MergeSemantics(
        child: Semantics(
          label: label,
          hint: canOpenMenu
              ? 'Press and hold or swipe up for send options'
              : null,
          onLongPress: canOpenMenu ? _openStickyMenuFromPointerOrA11y : null,
          onLongPressHint: canOpenMenu ? 'Show send options' : null,
          customSemanticsActions: canOpenMenu
              ? {
                  const CustomSemanticsAction(label: 'Steer now'): () =>
                      _selectStickyOption(_SendOption.steer),
                  const CustomSemanticsAction(label: 'Queue message'): () =>
                      _selectStickyOption(_SendOption.queue),
                }
              : null,
          child: Listener(
            onPointerDown: _handlePointerDown,
            onPointerUp: _handlePointerEnd,
            onPointerCancel: _handlePointerEnd,
            child: DragMenuGestureDetector(
              excludeFromSemantics: true,
              gesture: keepMenuGestureRecognizers
                  ? DragMenuGesture(
                      onOpen: _openDragMenu,
                      onMove: _updateDragHighlight,
                      onRelease: _releaseDragMenu,
                      onCancel: _cancelDragMenu,
                    )
                  : null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTap: onPressed,
                onSecondaryTap: canOpenMenu
                    ? _openStickyMenuFromPointerOrA11y
                    : null,
                child: TooltipVisibility(
                  visible: !menuOpen,
                  child: Tooltip(
                    message: label,
                    excludeFromSemantics: true,
                    triggerMode: keepMenuGestureRecognizers
                        ? TooltipTriggerMode.manual
                        : TooltipTriggerMode.longPress,
                    child: SizedBox.square(
                      key: _buttonAnchorKey,
                      dimension: AcpComposer.actionSize,
                      child: Center(
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            IconButton.filled(
                              key: const ValueKey('acp-primary-button-visual'),
                              focusNode: _buttonFocusNode,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: _composerControlVisualDimension,
                                height: _composerControlVisualDimension,
                              ),
                              style: IconButton.styleFrom(
                                minimumSize: const Size.square(
                                  _composerControlVisualDimension,
                                ),
                                maximumSize: const Size.square(
                                  _composerControlVisualDimension,
                                ),
                                padding: EdgeInsets.zero,
                                backgroundColor: backgroundColor,
                                foregroundColor: foregroundColor,
                                disabledBackgroundColor:
                                    scheme.surfaceContainerHighest,
                                disabledForegroundColor: scheme.onSurfaceVariant
                                    .withAlpha(110),
                              ),
                              onPressed: onPressed,
                              icon: Icon(icon, size: iconSize),
                            ),
                            if (canOpenMenu)
                              PositionedDirectional(
                                top: -3,
                                end: -3,
                                child: IgnorePointer(
                                  child: ExcludeSemantics(
                                    child: DecoratedBox(
                                      key: const ValueKey(
                                        'acp-primary-menu-indicator',
                                      ),
                                      decoration: BoxDecoration(
                                        color: indicatorBackground,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: composerSurface,
                                          width: 1.5,
                                        ),
                                      ),
                                      child: SizedBox.square(
                                        dimension: 16,
                                        child: Icon(
                                          Icons.keyboard_arrow_up_rounded,
                                          size: 12,
                                          color: indicatorForeground,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SendOptionsMenu extends StatelessWidget {
  const _SendOptionsMenu({
    required this.layout,
    required this.highlightedOption,
    required this.enabled,
    required this.interactive,
    this.onOptionHovered,
    this.onOptionSelected,
  });

  final _SendOptionsMenuLayout layout;
  final _SendOption? highlightedOption;
  final Set<_SendOption> enabled;
  final bool interactive;
  final ValueChanged<_SendOption?>? onOptionHovered;
  final ValueChanged<_SendOption>? onOptionSelected;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    Widget surface = AcpFloatingSurface(
      surfaceKey: const ValueKey('acp-send-options-menu'),
      child: Padding(
        padding: const EdgeInsets.all(
          _PrimaryActionButtonState._menuBorderWidth,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in _SendOption.values)
              _SendOptionsMenuItem(
                option: option,
                height: layout.rowHeight(option),
                enabled: enabled.contains(option),
                highlighted: highlightedOption == option,
                interactive: interactive,
                onHovered: onOptionHovered,
                onSelected: onOptionSelected,
              ),
          ],
        ),
      ),
    );
    if (isDark) {
      // Lift the floating menu off the composer surface behind it on dark
      // themes, where AcpFloatingSurface stays flat.
      surface = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: surface,
      );
    }
    return surface;
  }
}

class _SendOptionsMenuItem extends StatelessWidget {
  const _SendOptionsMenuItem({
    required this.option,
    required this.height,
    required this.enabled,
    required this.highlighted,
    required this.interactive,
    this.onHovered,
    this.onSelected,
  });

  final _SendOption option;
  final double height;
  final bool enabled;
  final bool highlighted;
  final bool interactive;
  final ValueChanged<_SendOption?>? onHovered;
  final ValueChanged<_SendOption>? onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isHighlighted = highlighted && enabled;
    final backgroundColor = isHighlighted
        ? scheme.primaryContainer
        : Colors.transparent;
    final iconColor = isHighlighted
        ? scheme.onPrimaryContainer
        : enabled
        ? scheme.onSurfaceVariant
        : scheme.onSurfaceVariant.withAlpha(96);
    final textColor = isHighlighted
        ? scheme.onPrimaryContainer
        : enabled
        ? scheme.onSurface
        : scheme.onSurface.withAlpha(96);

    Widget row = Container(
      key: option.itemKey,
      height: height,
      color: backgroundColor,
      padding: const EdgeInsets.symmetric(
        horizontal: TerminalMenuStyles.itemHorizontalPadding,
      ),
      child: Row(
        children: [
          Icon(
            option.icon,
            size: TerminalMenuStyles.iconSize,
            color: iconColor,
          ),
          const SizedBox(width: TerminalMenuStyles.iconLabelGap),
          Expanded(
            child: Text(
              option.label,
              style: TerminalMenuStyles.itemTextStyle(
                context,
                emphasized: isHighlighted,
              ).copyWith(color: textColor),
            ),
          ),
        ],
      ),
    );

    if (interactive) {
      row = MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: enabled ? (_) => onHovered?.call(option) : null,
        onExit: (_) {
          if (highlighted) {
            onHovered?.call(null);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: enabled ? () => onSelected?.call(option) : null,
          child: row,
        ),
      );
    }

    return Semantics(
      button: interactive,
      enabled: enabled,
      selected: isHighlighted,
      label: option.label,
      onTap: interactive && enabled ? () => onSelected?.call(option) : null,
      excludeSemantics: true,
      child: row,
    );
  }
}

class _StopTurnButton extends StatelessWidget {
  const _StopTurnButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => _ComposerToolbarButton(
    tooltip: 'Stop active turn',
    icon: Icons.stop_rounded,
    foregroundColor: Theme.of(context).colorScheme.error,
    onPressed: onPressed,
  );
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.error,
    required this.onDismiss,
    this.onRetry,
    this.onUpload,
  });

  final AcpComposerError error;
  final VoidCallback onDismiss;
  final VoidCallback? onRetry;
  final VoidCallback? onUpload;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // Accent-coloured text is not guaranteed to clear AA on the error tint.
    final action = TextButton.styleFrom(
      foregroundColor: scheme.onErrorContainer,
      textStyle: theme.textTheme.labelLarge?.copyWith(
        fontWeight: FontWeight.w700,
      ),
    );
    return Semantics(
      liveRegion: true,
      container: true,
      child: AcpFloatingSurface(
        color: scheme.errorContainer,
        borderColor: scheme.error.withAlpha(90),
        // Same frame and dismiss target as the restored-draft note, so the
        // composer's two notes read as one system.
        child: Padding(
          padding: const EdgeInsetsDirectional.only(
            start: AcpCardMetrics.inset,
            top: FluttyTheme.spacingXs,
            bottom: FluttyTheme.spacingXs,
          ),
          child: AcpNoticeLayout(
            icon: Icon(
              Icons.error_outline,
              size: AcpCardMetrics.leadingExtent,
              color: scheme.onErrorContainer,
            ),
            message: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: FluttyTheme.spacingXs,
              ),
              child: Text(
                error.message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
            actionLabels: [
              if (onRetry != null) 'Retry',
              if (onUpload != null) 'Upload',
            ],
            actions: [
              if (onRetry != null)
                TextButton(
                  key: const ValueKey('acp-error-retry'),
                  style: action,
                  onPressed: onRetry,
                  child: const Text('Retry'),
                ),
              if (onUpload != null)
                TextButton(
                  style: action,
                  onPressed: onUpload,
                  child: const Text('Upload'),
                ),
              IconButton(
                tooltip: 'Dismiss error',
                padding: const EdgeInsetsDirectional.only(
                  start:
                      48 - AcpCardMetrics.disclosureSize - AcpCardMetrics.inset,
                  end: AcpCardMetrics.inset,
                ),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsetsDirectional.only(
                    start:
                        48 -
                        AcpCardMetrics.disclosureSize -
                        AcpCardMetrics.inset,
                    end: AcpCardMetrics.inset,
                  ),
                ),
                icon: Icon(
                  Icons.close,
                  size: AcpCardMetrics.disclosureSize,
                  color: scheme.onErrorContainer,
                ),
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A key the open slash-command picker acts on.
enum _SlashKey { next, previous, accept, dismiss }
