import 'dart:async';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, listEquals;
import 'package:xterm/src/base/observable.dart';
import 'package:xterm/src/core/buffer/buffer.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/cell.dart';
import 'package:xterm/src/core/cursor.dart';
import 'package:xterm/src/core/escape/emitter.dart';
import 'package:xterm/src/core/escape/handler.dart';
import 'package:xterm/src/core/escape/parser.dart';
import 'package:xterm/src/core/graphics_manager.dart';
import 'package:xterm/src/core/input/handler.dart';
import 'package:xterm/src/core/input/keys.dart';
import 'package:xterm/src/core/input/kitty_keyboard.dart';
import 'package:xterm/src/core/kitty_graphics_validation.dart';
import 'package:xterm/src/core/mode_report.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/core/mouse/handler.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/core/platform.dart';
import 'package:xterm/src/core/rect_checksum.dart';
import 'package:xterm/src/core/semantic_prompt.dart';
import 'package:xterm/src/core/state.dart';
import 'package:xterm/src/core/tabs.dart';
import 'package:xterm/src/utils/circular_buffer.dart';

typedef _GraphicsPreinflation = ({Uint8List? payload, int micros});
typedef _GraphicsImageNumberReservation = ({
  int number,
  int imageId,
  int? previousImageId,
});
typedef _GraphicsDeletePosition = ({
  Buffer buffer,
  int cursorCol,
  int cursorRow,
  int scrollBack,
});

/// Threshold above which Kitty `o=z` zlib inflation is offloaded to a worker
/// isolate so large compressed images do not stall the UI thread.
const _syncGraphicsInflateThresholdBytes = 64 * 1024;

Uint8List? _inflateZlibInIsolate(({Uint8List data, int maxBytes}) args) =>
    inflateZlibData(args.data, maxBytes: args.maxBytes);

// MonkeySSH-private DEC mode used to make MonkeyMux redraws paint atomically.
const _monkeyMuxSynchronizedOutputMode = 9002;

// Standard synchronized output (DECSET 2026): applications such as ratatui /
// Codex wrap every frame in `CSI ? 2026 h` ... `CSI ? 2026 l` so the terminal
// paints the frame atomically instead of showing the erase-then-redraw halves.
// The atomic apply itself is owned by the session runtime, which withholds a
// frame's bytes until its end marker has arrived; the core only tracks the
// mode so DECRQM can advertise support.
const _synchronizedOutputMode = 2026;

// DECBKM: Backspace sends BS instead of DEL.
const _backarrowKeyDecMode = 67;

// Save cursor as in DECSC; tracked only so DECRQM can report it.
const _saveCursorDecMode = 1048;

// Visibility reports: https://rockorager.dev/misc/visibility-reports/
const _visibilityReportsDecMode = 2033;

// Grapheme clustering (DECSET 2027), set by default as in Ghostty. Reset, a
// zero-width code point joins the glyph before it without changing its width
// and every other code point takes cells of its own, as in xterm.
// https://github.com/contour-terminal/terminal-unicode-core
const _graphemeClusterDecMode = 2027;

// Kitty clipboard paste events (DECSET 5522): a program that sets it asks for
// a list of the clipboard's MIME types on paste instead of the pasted text.
// The core only tracks the mode; the app sends the event and serves the reads.
// https://sw.kovidgoyal.net/kitty/clipboard/
const _kittyPasteEventsMode = 5522;

/// [Terminal] is an interface to interact with command line applications. It
/// translates escape sequences from the application into updates to the
/// [buffer] and events such as [onTitleChange] or [onBell], as well as
/// translating user input into escape sequences that the application can
/// understand.
class Terminal
    with Observable
    implements TerminalState, EscapeHandler, BulkAsciiEscapeHandler {
  /// The number of lines that the scrollback buffer can hold. If the buffer
  /// exceeds this size, the lines at the top of the buffer will be removed.
  final int maxLines;

  /// Function that is called when the program requests the terminal to ring
  /// the bell. If not set, the terminal will do nothing.
  void Function()? onBell;

  /// Function that is called after a full reset (RIS, `ESC c`) so state kept
  /// outside the terminal, such as program status records, can reset too.
  void Function()? onFullReset;

  /// Function that is called when the program requests the terminal to change
  /// the title of the window to [title].
  void Function(String title)? onTitleChange;

  /// Function that is called when the program requests the terminal to change
  /// the icon of the window. [icon] is the name of the icon.
  void Function(String icon)? onIconChange;

  /// Function that is called when the terminal emits data to the underlying
  /// program. This is typically caused by user inputs from [textInput],
  /// [keyInput], [mouseInput], or [paste].
  void Function(String data)? onOutput;

  /// Function that is called when the dimensions of the terminal change.
  void Function(int width, int height, int pixelWidth, int pixelHeight)?
      onResize;

  /// Function called after a MonkeySSH-private host resize updates the grid.
  void Function(int width, int height)? onHostResize;

  /// Whether MonkeySSH-private host resize sequences may update this terminal.
  bool Function()? canResizeFromHost;

  int _hostResizeGeneration = 0;
  int _bufferRevision = 0;
  bool _notifyingInputOnly = false;
  bool _monkeyMuxSynchronizedOutput = false;
  bool _synchronizedOutput = false;
  bool _kittyPasteEvents = false;

  /// Monotonically incremented whenever terminal buffer content, modes,
  /// geometry, or graphics state change (including explicit external
  /// [notifyListeners] calls), but NOT for pure user-input notifications from
  /// [keyInput], [textInput], or [paste]. Listeners that only care about
  /// rendered terminal state can compare this value to skip redundant repaints
  /// and cache invalidations on keystrokes before the host echoes back.
  int get bufferRevision => _bufferRevision;

  /// Whether the application has DEC mode 5522 (kitty clipboard paste events)
  /// set, so a paste should be announced with its MIME types.
  bool get kittyPasteEventsMode => _kittyPasteEvents;

  /// Whether the application has DEC mode 2026 (synchronized output) set.
  ///
  /// This only reports the mode for DECRQM; it never holds repaints, so a
  /// program that dies mid-frame cannot freeze resize or scroll repaints.
  bool get synchronizedOutputMode => _synchronizedOutput;

  /// Whether a MonkeyMux synchronized redraw (DEC private mode 9002) is open
  /// and holding repaints.
  bool get isMonkeyMuxSynchronizedOutputOpen => _monkeyMuxSynchronizedOutput;

  /// Force-closes an open MonkeyMux synchronized redraw and emits the repaint
  /// it was holding, so a lost 9002 end marker can never leave the view
  /// frozen. The owner calls this from a watchdog; a well-behaved server
  /// always writes the end marker in the same buffer as the begin marker.
  /// Returns whether a held repaint was emitted.
  bool endSynchronizedOutput() {
    if (!_monkeyMuxSynchronizedOutput) {
      return false;
    }
    _monkeyMuxSynchronizedOutput = false;
    notifyListeners();
    return true;
  }

  /// Number of MonkeySSH-private host resizes parsed by this terminal.
  int get hostResizeGeneration => _hostResizeGeneration;

  /// Resets private host-resize negotiation before opening a new transport.
  void resetHostResizeState() {
    _hostResizeGeneration = 0;
    _synchronizedOutput = false;
    // A synchronized redraw (DEC mode 9002) interrupted mid-transaction by a
    // transport reset / reattach must not strand the repaint it was holding.
    endSynchronizedOutput();
  }

  /// The [TerminalInputHandler] used by this terminal. [defaultInputHandler] is
  /// used when not specified. User of this class can provide their own
  /// implementation of [TerminalInputHandler] or extend [defaultInputHandler]
  /// with [CascadeInputHandler].
  TerminalInputHandler? inputHandler;

  TerminalMouseHandler? mouseHandler;

  /// The callback that is called when the terminal receives a unrecognized
  /// escape sequence.
  void Function(String code, List<String> args)? onPrivateOSC;

  /// Flag to toggle os specific behaviors.
  final TerminalTargetPlatform platform;

  /// Characters that break selection when double clicking. If not set, the
  /// [Buffer.defaultWordSeparators] will be used.
  final Set<int>? wordSeparators;

  Terminal({
    this.maxLines = 1000,
    this.onBell,
    this.onTitleChange,
    this.onIconChange,
    this.onOutput,
    this.onResize,
    this.platform = TerminalTargetPlatform.unknown,
    this.inputHandler = defaultInputHandler,
    this.mouseHandler = defaultMouseHandler,
    this.onPrivateOSC,
    this.reflowEnabled = true,
    this.wordSeparators,
  });

  late final _parser = EscapeParser(this);

  final _emitter = const EscapeEmitter();

  /// Decoded Kitty-graphics-protocol images and their placements for the active
  /// buffer. Read by the painter to composite images over the cell grid. Each
  /// buffer keeps its own set, so images do not leak between the main and
  /// alternate screens.
  GraphicsManager get graphics => _buffer.graphics;

  /// Whether this terminal advertises and accepts Kitty graphics.
  ///
  /// Disable this when an intermediate terminal layer cannot carry Kitty APC
  /// sequences end-to-end. Native Windows OpenSSH PTY channels use the system
  /// ConPTY, which removes the image transmission while preserving Unicode
  /// placeholder cells; reporting support there would produce permanent holes.
  bool kittyGraphicsEnabled = true;

  /// Whether DECRQCRA (`CSI Pi ; Pg ; Pt ; Pl ; Pb ; Pr * y`) reports the
  /// checksum of a screen area, and XTCHECKSUM (`CSI Ps # y`) may change how
  /// it is computed.
  ///
  /// Off by default, and the app never turns it on: a program can checksum
  /// one cell at a time and so read back everything on the screen, including
  /// other programs' output. The esctest conformance harness turns it on,
  /// because esctest reads the screen this way.
  bool rectangularAreaChecksumEnabled = false;

  int _defaultChecksumExtension = 0;

  int _checksumExtension = 0;

  /// The [ChecksumExtension] bits DECRQCRA uses until XTCHECKSUM changes them,
  /// and again after RIS or DECSTR. Setting this also selects it, like
  /// xterm's `checksumExtension` resource.
  int get defaultChecksumExtension => _defaultChecksumExtension;

  set defaultChecksumExtension(int bits) {
    _defaultChecksumExtension = bits & ChecksumExtension.mask;
    _checksumExtension = _defaultChecksumExtension;
  }

  /// Whether graphics transmissions and placements (`a=t`, `a=T`, `a=p`) get
  /// Kitty's full set of replies: OK acknowledgements and their errors.
  ///
  /// Turn this off behind a multiplexer (MonkeyMux, tmux). It routes the
  /// replies it expects back to the window that asked, and it cannot know
  /// whether a transmission will be answered: `q=1` silences only OK. With
  /// this off the terminal answers graphics commands only where it always
  /// has, so no reply can arrive that the multiplexer would type into the
  /// wrong window: queries, animation commands, a transmission by image
  /// number (whose reply carries the id it was given) and storage failures.
  bool kittyGraphicsTransmissionReplies = true;

  /// The `{imageId: sourceSignature}` of every Kitty image currently held across
  /// both the main and alternate screens (decoded or still pending).
  ///
  /// Reported to the MonkeyMux server on a window switch so it can omit
  /// re-transmitting images the client already holds, avoiding a multi-megabyte
  /// re-parse of image data the client would immediately discard as a duplicate.
  Map<int, int> heldImageSignatures() {
    final result = <int, int>{}
      ..addAll(_mainBuffer.graphics.heldImageSignatures())
      ..addAll(_altBuffer.graphics.heldImageSignatures());
    return result;
  }

  /// The image data that programs sent last, newest last, for a terminal that
  /// takes over from this one ([heldImages]).
  Iterable<Uint8List> get receivedImages =>
      _receivedImages.map((image) => image.data);

  final _receivedImages = <({int signature, Uint8List data})>[];
  int _receivedImageBytes = 0;

  /// How much image data [receivedImages] keeps. MonkeyMux sends no more than
  /// this for a window that is shown again.
  static const receivedImagesLimitBytes = 8 * 1024 * 1024;

  void _keepReceivedImage(Uint8List data) {
    // A small one is sent again as fast as its name.
    if (data.length < 4096 || data.length > receivedImagesLimitBytes) return;
    // The signature samples the data, so different images can share it.
    final signature = terminalGraphicsSourceSignature(data);
    final same = _receivedImages.indexWhere(
      (image) => image.signature == signature && listEquals(image.data, data),
    );
    if (same >= 0) _forgetReceivedImage(same);
    _receivedImages.add((signature: signature, data: data));
    _receivedImageBytes += data.length;
    while (_receivedImageBytes > receivedImagesLimitBytes) {
      _forgetReceivedImage(0);
    }
  }

  void _forgetReceivedImage(int index) {
    _receivedImageBytes -= _receivedImages.removeAt(index).data.length;
  }

  /// Image data from before a reconnect, by the name that MonkeyMux has been
  /// given for it and may send in its place (`t=h`) as long as the connection
  /// lasts.
  final heldImages = <String, Uint8List>{};

  /// Deletes every physical Kitty placement on both screens, scrollback
  /// included, keeping the image data, as `a=d,d=a` does on one screen. For a
  /// client about to show another program's output in place of this one's,
  /// such as another multiplexer window, whose replay would otherwise land
  /// under the images this one placed.
  void deletePhysicalPlacements() {
    for (final buffer in [_mainBuffer, _altBuffer]) {
      // A barrier, as for `a=d`: a placement still waiting on its image's
      // decode lands first and goes with the rest.
      _scheduleGraphicsBarrier(buffer.graphics, () {
        if (buffer.graphics.deletePlacements(firstVisibleRow: 0)) {
          notifyListeners();
        }
      });
    }
  }

  /// Protocol image ids referenced by on-screen Kitty Unicode-placeholder cells
  /// on the active screen that resolve to no stored or pending image.
  ///
  /// Scoped to the active buffer on purpose: it is the visible screen, and it is
  /// the only buffer a replay repopulates — the bytes a server sends in response
  /// arrive as normal output and are parsed into whichever buffer is active when
  /// they land. Reporting an id that is only unresolved on the inactive buffer
  /// would request bytes that get parsed into the wrong buffer, leaving the
  /// inactive one blank while the caller records the id as already handled.
  /// Reported to the MonkeyMux server via `request_images` so it can replay
  /// exactly these ids from its retained cache, repopulating images a bounded
  /// switch/reconnect replay dropped.
  Set<int> unresolvedPlaceholderImageIds() =>
      _buffer.graphics.unresolvedPlaceholderImageIds();

  /// Cap on the size of a single buffered graphics transmission (16 MiB).
  static const _maxGraphicsBytes = maxTerminalGraphicsPayloadBytes;
  static const _graphicsBarrierOperationKey = 'barrier';
  static const _graphicsUnkeyedOperationKey = 'unkeyed';

  bool _graphicsActive = false;
  Map<String, String> _graphicsArgs = const {};
  final List<int> _graphicsData = [];

  /// Counts [resetForNextProgram] calls. A graphics command keeps the count
  /// from when it ended, so one still decoding when its program ended does not
  /// answer the program that follows.
  int _programGeneration = 0;
  final _graphicsCommandGeneration = Expando<int>();
  final Map<GraphicsManager, Map<String, Future<void>>> _graphicsOperations =
      {};
  _PendingKittyPlaceholder? _pendingKittyPlaceholder;
  _PendingKittyPlaceholder? _lastKittyPlaceholder;

  late var _buffer = _mainBuffer;

  late final _mainBuffer = Buffer(
    this,
    maxLines: maxLines,
    isAltBuffer: false,
    wordSeparators: wordSeparators,
  );

  late final _altBuffer = Buffer(
    this,
    maxLines: maxLines,
    isAltBuffer: true,
    wordSeparators: wordSeparators,
  );

  final _tabStops = TabStops();

  /// The last character written to the buffer. Used to implement some escape
  /// sequences that repeat the last character.
  var _precedingCodepoint = 0;

  /* TerminalState */

  int _viewWidth = 80;

  int _viewHeight = 24;

  final _cursorStyle = CursorStyle();

  bool _insertMode = false;

  bool _lineFeedMode = false;

  bool _cursorKeysMode = false;

  bool _ansiMode = true;

  bool _reverseDisplayMode = false;

  bool _originMode = false;

  bool _autoWrapMode = true;

  MouseMode _mouseMode = MouseMode.none;

  MouseReportMode _mouseReportMode = MouseReportMode.normal;

  bool _cursorBlinkMode = false;

  bool _cursorVisibleMode = true;

  bool _appKeypadMode = false;

  bool _reportFocusMode = false;

  bool _altBufferMouseScrollMode = false;

  bool _bracketedPasteMode = false;

  bool _backarrowKeyMode = false;

  bool _saveCursorMode = false;

  bool _reportVisibilityMode = false;

  bool _graphemeClusterMode = true;

  bool _visible = true;

  final _mainKittyKeyboardState = KittyKeyboardState();

  final _altKittyKeyboardState = KittyKeyboardState();

  /* State getters */

  /// Number of cells in a terminal row.
  @override
  int get viewWidth => _viewWidth;

  /// Number of rows in this terminal.
  @override
  int get viewHeight => _viewHeight;

  @override
  CursorStyle get cursor => _cursorStyle;

  @override
  bool get insertMode => _insertMode;

  @override
  bool get lineFeedMode => _lineFeedMode;

  @override
  bool get cursorKeysMode => _cursorKeysMode;

  @override
  bool get ansiMode => _ansiMode;

  @override
  bool get reverseDisplayMode => _reverseDisplayMode;

  @override
  bool get originMode => _originMode;

  @override
  bool get autoWrapMode => _autoWrapMode;

  @override
  MouseMode get mouseMode => _mouseMode;

  @override
  MouseReportMode get mouseReportMode => _mouseReportMode;

  @override
  bool get cursorBlinkMode => _cursorBlinkMode;

  @override
  bool get cursorVisibleMode => _cursorVisibleMode;

  @override
  bool get appKeypadMode => _appKeypadMode;

  @override
  bool get reportFocusMode => _reportFocusMode;

  @override
  bool get altBufferMouseScrollMode => _altBufferMouseScrollMode;

  @override
  bool get bracketedPasteMode => _bracketedPasteMode;

  /// Whether DECBKM (DEC private mode 67) is set: Backspace sends BS (0x08)
  /// instead of DEL (0x7f) in legacy key encoding.
  bool get backarrowKeyMode => _backarrowKeyMode;

  /// What an unmodified Backspace sends outside the Kitty keyboard protocol:
  /// BS under DECBKM, DEL otherwise. Kitty key encoding ignores DECBKM, as in
  /// kitty and Ghostty, so DEL is kept while Kitty flags are active.
  String get backspaceInput =>
      _backarrowKeyMode && kittyKeyboardFlags == 0 ? '\b' : '\x7f';

  /// Whether DEC private mode 1048 (save cursor) was last set.
  bool get saveCursorMode => _saveCursorMode;

  /// Whether the program enabled visibility reports (DEC private mode 2033).
  bool get reportVisibilityMode => _reportVisibilityMode;

  @override
  bool get graphemeClusterMode => _graphemeClusterMode;

  /// Whether the view showing this terminal may be visible to the user.
  ///
  /// The host owns this: it sets false only when it knows the view is hidden
  /// (the app is in the background, or another screen or session covers the
  /// terminal), since visibility reports must say "not visible" only with
  /// positive knowledge. While a program has visibility reports enabled, each
  /// change sends it a report; setting the current value again sends nothing.
  ///
  /// https://rockorager.dev/misc/visibility-reports/
  bool get visible => _visible;

  set visible(bool value) {
    if (_visible == value) {
      return;
    }
    _visible = value;
    if (_reportVisibilityMode) {
      sendVisibilityReport();
    }
  }

  /// Reports the DECRQM state ([ModeReportState]) of a DEC private mode the
  /// terminal does not track itself, such as colour-scheme updates (2031) that
  /// the host keeps, or null when the host does not know the mode either.
  int? Function(int mode)? externalDecModeState;

  /// Whether Kitty keyboard progressive-enhancement flags are active.
  bool get kittyKeyboardMode => kittyKeyboardFlags != 0;

  /// Active Kitty keyboard progressive-enhancement flags for the current buffer.
  int get kittyKeyboardFlags => _kittyKeyboardState.flags;

  KittyKeyboardState get _kittyKeyboardState =>
      _buffer.isAltBuffer ? _altKittyKeyboardState : _mainKittyKeyboardState;

  /// Current active buffer of the terminal. This is initially [mainBuffer] and
  /// can be switched back and forth from [altBuffer] to [mainBuffer] when
  /// the underlying program requests it.
  Buffer get buffer => _buffer;

  Buffer get mainBuffer => _mainBuffer;

  Buffer get altBuffer => _altBuffer;

  bool get isUsingAltBuffer => _buffer == _altBuffer;

  /// Lines of the active buffer.
  IndexAwareCircularBuffer<BufferLine> get lines => _buffer.lines;

  /// Whether the terminal performs reflow when the viewport size changes or
  /// simply truncates lines. true by default.
  @override
  bool reflowEnabled;

  /// Writes the data from the underlying program to the terminal. Calling this
  /// updates the states of the terminal and emits events such as [onBell] or
  /// [onTitleChange] when the escape sequences in [data] request it.
  void write(String data) {
    _bufferRevision++;
    _parser.write(data);
    notifyListeners();
  }

  /// Writes [data] to the terminal without notifying listeners of the resulting
  /// state change.
  ///
  /// Escape sequences that reply to the program (device attributes, cursor
  /// position, etc.) still fire their own notifications, but the routine buffer
  /// update does not, so the view is not repainted for this write.
  ///
  /// This lets the host app drain a large burst of output — e.g. the multi-MB
  /// redraw a multiplexer replays when switching to an image-heavy window —
  /// across several frames while coalescing repaints: advance the parser with
  /// this, then call [notifyListeners] at a throttled cadence and once more when
  /// the burst is fully drained. Scheduling one repaint per parsed slice instead
  /// floods the raster thread with image-heavy frames it cannot keep up with,
  /// so frames queue and the switch appears to hang. Interactive writes should
  /// use [write], which repaints immediately.
  ///
  /// While a MonkeyMux synchronized redraw (DEC private mode 9002) is open this
  /// method still advances the parser but the caller's [notifyListeners] is
  /// suppressed, so the intermediate synthetic-resize frame captured mid-redraw
  /// never paints. The single settled repaint is emitted by the caller's own
  /// progress notification once the closing marker has been parsed.
  void writeSilently(String data) {
    _bufferRevision++;
    _parser.write(data);
  }

  @override
  void notifyListeners() {
    // Hold repaints while a synchronized redraw transaction is open so the
    // whole redraw (including the hidden synthetic-resize frame) is applied as
    // one atomic paint. The server always emits the 9002 begin and end markers
    // in the same write, so the transaction cannot be left open across writes.
    if (_monkeyMuxSynchronizedOutput) {
      return;
    }
    if (!_notifyingInputOnly) {
      _bufferRevision++;
    }
    super.notifyListeners();
  }

  void _notifyInputListeners() {
    final previous = _notifyingInputOnly;
    _notifyingInputOnly = true;
    try {
      notifyListeners();
    } finally {
      _notifyingInputOnly = previous;
    }
  }

  /// Sends a key event to the underlying program. [character] is the text the
  /// key typed, when known.
  ///
  /// See also:
  /// - [textInput]
  /// - [paste]
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool meta = false,
    TerminalKeyEventType type = TerminalKeyEventType.press,
    String? character,
  }) {
    final event = TerminalKeyboardEvent(
      key: key,
      shift: shift,
      alt: alt,
      ctrl: ctrl,
      meta: meta,
      type: type,
      character: character,
      state: this,
      altBuffer: isUsingAltBuffer,
      platform: platform,
    );

    final kittyOutput = encodeKittyKeyboardEvent(
      event,
      _kittyKeyboardState.flags,
    );
    if (kittyOutput != null) {
      onOutput?.call(kittyOutput);
      _notifyInputListeners();
      return true;
    }

    if (type == TerminalKeyEventType.release) {
      return false;
    }

    if (isTypedWithAltGr(event)) {
      // The character arrives as text input. AltGr+Space is not Ctrl+Space.
      return false;
    }

    var output = inputHandler?.call(event);
    if (key == TerminalKey.backspace &&
        _backarrowKeyMode &&
        kittyKeyboardFlags == 0) {
      output = _applyBackarrowKeyMode(output);
    }

    if (output != null) {
      onOutput?.call(output);
      _notifyInputListeners();
      return true;
    }

    return false;
  }

  /// DECBKM swaps what Backspace and Ctrl+Backspace send in legacy encoding,
  /// as in xterm and Ghostty: BS and DEL trade places, while other modified
  /// forms (an Alt prefix, word deletion) are left alone. Kitty keyboard mode
  /// ignores DECBKM, as kitty and Ghostty do.
  static String? _applyBackarrowKeyMode(String? output) => switch (output) {
        '\x7f' => '\b',
        '\b' => '\x7f',
        _ => output,
      };

  /// Sends regular text input to the underlying program.
  ///
  /// See also:
  /// - [keyInput]
  /// - [paste]
  void textInput(String text) {
    final kittyOutput = encodeKittyTextInput(text, _kittyKeyboardState.flags);
    if (kittyOutput != null) {
      onOutput?.call(kittyOutput);
      _notifyInputListeners();
      return;
    }
    onOutput?.call(text);
    _notifyInputListeners();
  }

  /// Terminal control sequences and unsafe controls stripped from pastes, in
  /// the order they are applied.
  static final _pasteControlPatterns = [
    RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), // CSI
    RegExp(r'\x1b\][\s\S]*?(?:\x07|\x1b\\)'), // OSC
    RegExp(r'\x1b[P\^_X][\s\S]*?\x1b\\'), // DCS, PM, APC, SOS
    RegExp(r'\x1b[ -/]*[@-~]'), // other escape sequences
    RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), // C0 but tab, LF and CR
  ];

  /// The exact paste payload before optional bracketed-paste framing.
  /// Reviewing a paste must not send input or notify listeners.
  String normalizePasteText(String text) {
    for (final pattern in _pasteControlPatterns) {
      text = text.replaceAll(pattern, '');
    }

    text = text.replaceAll('\r\n', '\n');
    text = text.replaceAll('\r', '\n');
    return text.replaceAll('\n', _lineFeedMode ? '\r\n' : '\r');
  }

  /// Similar to [textInput], except that when the program tells the terminal
  /// that it supports [bracketedPasteMode], the text is wrapped in escape
  /// sequences to indicate that it is a paste operation. Prefer this method
  /// over [textInput] when pasting text.
  ///
  /// See also:
  /// - [textInput]
  void paste(String text) {
    text = normalizePasteText(text);
    if (_bracketedPasteMode) {
      onOutput?.call(_emitter.bracketedPaste(text));
      _notifyInputListeners();
    } else {
      textInput(text);
    }
  }

  // Handle a mouse event and return true if it was handled.
  bool mouseInput(
    TerminalMouseButton button,
    TerminalMouseButtonState buttonState,
    CellOffset position,
  ) {
    final output = mouseHandler?.call(
      TerminalMouseEvent(
        button: button,
        buttonState: buttonState,
        position: position,
        state: this,
        platform: platform,
      ),
    );
    if (output != null) {
      onOutput?.call(output);
      return true;
    }
    return false;
  }

  /// Resize the terminal screen. [newWidth] and [newHeight] should be greater
  /// than 0. Text reflow is currently not implemented and will be avaliable in
  /// the future.
  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {
    _resize(
      newWidth,
      newHeight,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      notify: true,
    );
  }

  @override
  void resizeFromHost(int newWidth, int newHeight) {
    if (!(canResizeFromHost?.call() ?? false)) {
      return;
    }
    _resize(newWidth, newHeight, notify: false);
    _hostResizeGeneration++;
    onHostResize?.call(viewWidth, viewHeight);
    // Applying the host grid re-lays-out both buffers. Without a repaint the
    // reflowed content is never drawn, so a grid publish that arrives as the
    // last bytes of a burst would leave the view showing the pre-resize frame.
    notifyListeners();
  }

  void _resize(
    int newWidth,
    int newHeight, {
    int? pixelWidth,
    int? pixelHeight,
    required bool notify,
  }) {
    newWidth = max(newWidth, 1);
    newHeight = max(newHeight, 1);

    if (notify) {
      onResize?.call(newWidth, newHeight, pixelWidth ?? 0, pixelHeight ?? 0);
    }

    // A resize to the current size is reported but changes nothing, as in
    // xterm, which never sees one, and the MonkeyMux screen model, which
    // ignores one. MonkeyMux publishes its grid on every resize, changed or
    // not; resetting the scroll region and ending a deferred wrap here left
    // this terminal scrolling whole where the model scrolled the program's
    // region.
    if (newWidth == _viewWidth && newHeight == _viewHeight) {
      return;
    }

    //we need to resize both buffers so that they are ready when we switch between them
    _altBuffer.resize(_viewWidth, _viewHeight, newWidth, newHeight);
    _mainBuffer.resize(_viewWidth, _viewHeight, newWidth, newHeight);

    _viewWidth = newWidth;
    _viewHeight = newHeight;
    _bufferRevision++;
    _altBuffer.graphics.setViewportColumns(newWidth);
    _mainBuffer.graphics.setViewportColumns(newWidth);

    if (buffer == _altBuffer) {
      buffer.clearScrollback();
    }

    _altBuffer.resetVerticalMargins();
    _mainBuffer.resetVerticalMargins();
  }

  @override
  String toString() {
    return 'Terminal(#$hashCode, $_viewWidth x $_viewHeight, ${_buffer.height} lines)';
  }

  /* Handlers */

  @override
  void writeAsciiRun(List<int> units, int start, int end) {
    if (start >= end) return;
    _pendingKittyPlaceholder = null;
    _buffer.writeAsciiRun(units, start, end);
    _precedingCodepoint = _buffer.charset.translate(units[end - 1]);
  }

  @override
  void writeChar(int char) {
    if (_pendingKittyPlaceholder != null) {
      final diacriticValue = _kittyPlaceholderDiacriticValue(char);
      if (diacriticValue != null) {
        _pendingKittyPlaceholder!.addDiacritic(diacriticValue);
        _lastKittyPlaceholder = _pendingKittyPlaceholder;
        return;
      }
      _pendingKittyPlaceholder = null;
    }
    if (!_buffer.writeChar(char)) {
      return;
    }
    // REP repeats the glyph that was shown, as Ghostty and the MonkeyMux
    // model do, even after the character set changes.
    _precedingCodepoint = _buffer.charset.translate(char);
    if (char == kittyGraphicsPlaceholderCodePoint) {
      // Anchor to the cell the placeholder landed in, after any wrap or
      // insert-mode shift the write made.
      final pending = _PendingKittyPlaceholder(
        foreground: _buffer.terminal.cursor.foreground,
        underlineColor: _buffer.terminal.cursor.underlineColor,
        anchor: _buffer.currentLine.createAnchor(
          _buffer.isWrapPending ? _viewWidth - 1 : _buffer.cursorX - 1,
        ),
        previous: _lastKittyPlaceholder,
      );
      _pendingKittyPlaceholder = pending;
      _lastKittyPlaceholder = pending;
      pending.bind(
        _buffer.graphics.addPlaceholder(
          imageId: pending.imageId,
          imageIdBitWidth: pending.imageIdBitWidth,
          anchor: pending.anchor,
          row: pending.row,
          col: pending.col,
        ),
      );
    }
  }

  /* SBC */

  @override
  void bell() {
    onBell?.call();
  }

  @override
  void backspaceReturn() {
    _buffer.moveCursorX(-1);
  }

  @override
  void tab() => _advanceTab();

  /// Moves to the next tab stop, or into the pending-wrap state past the last
  /// column when none is left. Returns whether a stop was found.
  bool _advanceTab() {
    final nextStop = _tabStops.find(_buffer.cursorX + 1, _viewWidth);

    if (nextStop != null) {
      _buffer.setCursorX(nextStop);
      return true;
    }
    _buffer.setCursorX(_viewWidth);
    _buffer.cursorGoForward(); // Enter pending-wrap state
    return false;
  }

  @override
  void cursorForwardTab(int amount) {
    // CHT is defined as [amount] repetitions of a horizontal tab, so it reuses
    // [tab] verbatim -- including this terminal's pending-wrap handling at the
    // right margin. Past the last stop a repetition changes nothing, and the
    // count can be 2^31, so stop there.
    for (var i = 0; i < amount; i++) {
      if (!_advanceTab()) break;
    }
  }

  @override
  void cursorBackwardTab(int amount) {
    // CBT walks back one tab stop at a time and stops at column 0 when fewer
    // stops remain. nano emits it while repainting a syntax-highlighted line;
    // when it is dropped nano's own cursor model diverges from the buffer by
    // the skipped distance and the line renders garbled.
    var x = _buffer.cursorX;
    for (var i = 0; i < amount && x > 0; i++) {
      final previous = _tabStops.findBackward(x - 1);
      if (previous == null) {
        x = 0;
        break;
      }
      x = previous;
    }
    _buffer.setCursorX(x);
  }

  @override
  void lineFeed() {
    _buffer.lineFeed();
  }

  @override
  void carriageReturn() {
    _buffer.setCursorX(0);
  }

  @override
  void shiftOut() {
    _buffer.charset.use(1);
  }

  @override
  void shiftIn() {
    _buffer.charset.use(0);
  }

  /* ANSI sequence */

  @override
  void saveCursor() {
    _buffer.saveCursor();
  }

  @override
  void restoreCursor() {
    _buffer.restoreCursor();
    _originMode = _buffer.savedOriginMode;
  }

  @override
  void index() {
    _buffer.index();
  }

  @override
  void nextLine() {
    _buffer.index();
    _buffer.setCursorX(0);
  }

  @override
  void setTapStop() {
    _tabStops.setAt(_buffer.cursorX);
  }

  @override
  void reverseIndex() {
    _buffer.reverseIndex();
  }

  @override
  void designateCharset(int charset, int name) {
    _buffer.charset.designate(charset, name);
  }

  /// `CSI ! p` Soft Terminal Reset (DECSTR).
  ///
  /// Follows xterm / xterm.js: rendition, character sets, the DECSC saved
  /// cursor, the scrolling margins and the modes DECSTR owns go back to their
  /// power-up values, while the screen contents, the cursor position and the
  /// tab stops are left exactly as they are.
  ///
  /// Deliberately narrower than [fullReset]. Mouse reporting, the Kitty
  /// keyboard flags, DECSCNM, DECANM and cursor blink are *not* touched here:
  /// neither xterm nor xterm.js resets them on DECSTR, and an application that
  /// emits DECSTR mid-session with mouse tracking on would lose its input.
  @override
  void softReset() {
    _cursorStyle.reset();

    // Character sets, the saved cursor and the margins are per screen, and
    // DECSTR resets the terminal rather than the visible screen, so both are
    // reset even though only one is active.
    for (final buffer in [_mainBuffer, _altBuffer]) {
      buffer.charset.reset();
      buffer.resetSavedCursor();
      buffer.resetVerticalMargins();
    }

    _insertMode = false; // IRM
    _originMode = false; // DECOM
    _autoWrapMode = true; // DECAWM
    _cursorKeysMode = false; // DECCKM
    _appKeypadMode = false; // DECNKM / DECKPAM
    _cursorVisibleMode = true; // DECTCEM
    _lineFeedMode = false; // LNM
    _bracketedPasteMode = false;
    _reportFocusMode = false;
    _checksumExtension = _defaultChecksumExtension; // XTCHECKSUM

    notifyListeners();
  }

  /// `ESC c` Reset to Initial State (RIS).
  ///
  /// Everything [softReset] does, plus the state DECSTR leaves alone: the
  /// remaining modes, the tab stops, the alternate screen, both screens'
  /// contents and the cursor position. The main-screen scrollback is kept, as
  /// xterm keeps its saved lines on RIS and as the MonkeyMux screen model does,
  /// so a fallback frame rendered after a `reset` matches what the client
  /// shows; `CSI 3 J` remains the way to drop it. Kitty images follow the
  /// same replay-safe rule as a screen clear: placements go, image bytes that
  /// a surviving placeholder cell could still refer to stay.
  ///
  /// The MonkeyMux synchronized-redraw transaction (DEC private mode 9002) is
  /// intentionally *not* cleared. It is transport framing written by the
  /// MonkeyMux server around a redraw, not application state, and its begin and
  /// end markers always arrive in the same write; clearing it because the
  /// application happened to reset between them would paint a half-drawn frame.
  @override
  void fullReset() {
    softReset();
    _resetModesSoftResetKeeps();

    _tabStops.reset();

    // Back to the main screen before wiping, so the visible screen afterwards
    // is the main one, as xterm's RIS leaves it.
    _buffer = _mainBuffer;
    _precedingCodepoint = 0;
    _pendingKittyPlaceholder = null;
    _lastKittyPlaceholder = null;

    // The main screen is erased in place so its scrollback survives; the
    // alternate screen has none and is rebuilt.
    _mainBuffer.eraseDisplay();
    _mainBuffer.graphics.clear();
    _altBuffer.clear();
    _mainBuffer.semanticPrompt.reset();
    _altBuffer.semanticPrompt.reset();
    for (final buffer in [_mainBuffer, _altBuffer]) {
      buffer.setCursor(0, 0);
      buffer.resetVerticalMargins();
    }

    notifyListeners();
    onFullReset?.call();
  }

  /// Hands the terminal to a new program after the one that owned it ended
  /// without restoring it, keeping what is on screen.
  ///
  /// A command run in place of a login shell can end with its modes still
  /// set, for instance a MonkeyMux attach dropped before it could write its
  /// exit sequences. The shell started after it would then receive focus,
  /// mouse and Kitty keyboard reports it never asked for. This leaves the
  /// alternate screen, with the cursor where the main screen left it, and
  /// resets every mode [fullReset] resets, plus an open MonkeyMux
  /// synchronized redraw, whose server is gone.
  /// Unlike [fullReset] it erases nothing and keeps the cursor position and
  /// the tab stops, so the program's last output on the main screen stays.
  ///
  /// The program's output may also have stopped partway through an escape
  /// sequence or a chunked Kitty image. Both are dropped, so the next
  /// program's output is not read as their remainder (an unterminated title
  /// would swallow the shell's prompt) and its images are not refused. Images
  /// it sent that are still decoding finish, but send it no reply.
  void resetForNextProgram() {
    _programGeneration += 1;
    _parser.reset();
    graphicsCommandAbort();
    _precedingCodepoint = 0;
    _pendingKittyPlaceholder = null;
    _lastKittyPlaceholder = null;
    // The main screen kept its own cursor while the alternate one was shown,
    // which is where `CSI ? 1049 l` would put it back too. Restoring the saved
    // cursor instead would home it after `CSI ? 47 h`, which saves none, and
    // [useMainBuffer] would carry the alternate screen's cursor over, as
    // `CSI ? 47 l` does.
    _buffer = _mainBuffer;
    _resetModesSoftResetKeeps();
    _monkeyMuxSynchronizedOutput = false; // DEC mode 9002
    // The program's prompt is not the next shell's: without this, its input
    // and click options would take the next shell's line as their own. The
    // rows keep their marks.
    _mainBuffer.semanticPrompt.reset();
    _altBuffer.semanticPrompt.reset();
    // Last: it notifies listeners.
    softReset();
  }

  /// Returns the modes DECSTR leaves alone to their defaults, for [fullReset]
  /// and [resetForNextProgram].
  void _resetModesSoftResetKeeps() {
    _mouseMode = MouseMode.none;
    _mouseReportMode = MouseReportMode.normal;
    _altBufferMouseScrollMode = false;
    _reverseDisplayMode = false; // DECSCNM
    _cursorBlinkMode = false;
    _ansiMode = true; // DECANM
    _synchronizedOutput = false; // DEC mode 2026
    _backarrowKeyMode = false; // DECBKM
    _saveCursorMode = false;
    // The view's visibility belongs to the host and survives the reset.
    _reportVisibilityMode = false;
    _kittyPasteEvents = false; // DEC mode 5522
    _graphemeClusterMode = true; // DEC mode 2027
    _mainKittyKeyboardState.reset();
    _altKittyKeyboardState.reset();
  }

  @override
  void unkownEscape(int char) {
    // no-op
  }

  /* CSI */

  @override
  void repeatPreviousCharacter(int count) {
    if (_precedingCodepoint == 0) {
      return;
    }

    // Capped at one row, like the MonkeyMux screen model: the count can be
    // 2^31. Each repeat is printed like the original, so a repeated Kitty
    // Unicode placeholder is a placeholder too, one column on from the last.
    for (var i = 0; i < count && i < _viewWidth; i++) {
      writeChar(_precedingCodepoint);
    }
  }

  @override
  void setCursor(int x, int y) {
    _buffer.setCursor(x, y);
  }

  @override
  void setCursorX(int x) {
    _buffer.setCursorX(x);
  }

  @override
  void setCursorY(int y) {
    _buffer.setCursor(_buffer.cursorX, y);
  }

  @override
  void moveCursorX(int offset) {
    _buffer.moveCursorX(offset);
  }

  @override
  void moveCursorY(int n) {
    _buffer.moveCursorY(n);
  }

  @override
  void clearTabStopUnderCursor() {
    _tabStops.clearAt(_buffer.cursorX);
  }

  @override
  void clearAllTabStops() {
    _tabStops.clearAll();
  }

  @override
  void sendPrimaryDeviceAttributes() {
    onOutput?.call(_emitter.primaryDeviceAttributes());
  }

  @override
  void sendSecondaryDeviceAttributes() {
    onOutput?.call(_emitter.secondaryDeviceAttributes());
  }

  @override
  void sendTertiaryDeviceAttributes() {
    onOutput?.call(_emitter.tertiaryDeviceAttributes());
  }

  @override
  void sendTerminalVersion() {
    onOutput?.call(_emitter.terminalVersion());
  }

  @override
  void sendModeReport(int mode) {
    onOutput?.call(
      _emitter.modeReport(mode, ansiModeReportState(this, mode)),
    );
  }

  @override
  void sendDecModeReport(int mode) {
    final state = decModeReportState(this, mode) ??
        externalDecModeState?.call(mode) ??
        ModeReportState.notRecognized;
    onOutput?.call(_emitter.decModeReport(mode, state));
  }

  @override
  void sendTermcapReport(List<String> capabilities) {
    final output = onOutput;
    if (output == null) return;
    for (final hexName in capabilities) {
      if (hexName.isEmpty) continue;
      final name = _decodeHex(hexName);
      final value = name == null ? null : _termcapValue(name);
      output(
        _emitter.termcapReport(
          hexName,
          value == null ? null : _encodeHex(value),
        ),
      );
    }
  }

  /// Resolves a terminfo/termcap capability value for XTGETTCAP, or null when
  /// the capability is unknown/unsupported.
  ///
  /// Only unambiguous, theme-independent capabilities are answered. The
  /// terminal name (`TN`) is intentionally not reported: TERM is host-defined
  /// (MonkeySSH leaves it unchanged, often `xterm-256color`), so answering a
  /// fixed name here would risk a mismatch with the negotiated TERM.
  String? _termcapValue(String name) {
    switch (name) {
      case 'Co': // termcap: maximum colors
      case 'colors': // terminfo: maximum colors
        return '256';
      case 'RGB': // direct-color support, bits per channel
        return '8/8/8';
      default:
        return null;
    }
  }

  String? _decodeHex(String hex) {
    if (hex.isEmpty || hex.length.isOdd) return null;
    final units = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      units.add(byte);
    }
    return String.fromCharCodes(units);
  }

  String _encodeHex(String value) {
    final buffer = StringBuffer();
    for (final unit in value.codeUnits) {
      buffer.write(unit.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  @override
  void sendStatusStringReport(String request) {
    onOutput?.call(_emitter.statusStringReport(_statusStringValue(request)));
  }

  /// Resolves the DECRQSS status string for [request] (the control function's
  /// intermediate/final), or null when the request is not recognized.
  ///
  /// Only control functions whose state the terminal actually tracks are
  /// answered; the cursor style (` q`), conformance level (`"p`) and similar
  /// are reported as not recognized rather than guessed.
  String? _statusStringValue(String request) {
    switch (request) {
      case 'r': // DECSTBM - scrolling region (top/bottom margins, 1-based)
        return '${_buffer.marginTop + 1};${_buffer.marginBottom + 1}r';
      case 'm': // SGR - current graphic rendition
        return '${_currentSgrParameters()}m';
      default:
        return null;
    }
  }

  /// Serializes the active pen as SGR parameters, beginning with `0` (reset) so
  /// the string reproduces the rendition on its own.
  String _currentSgrParameters() {
    final params = <int>[0];
    final style = _cursorStyle;
    final attrs = style.attrs;
    if (attrs & CellAttr.bold != 0) params.add(1);
    if (attrs & CellAttr.faint != 0) params.add(2);
    if (attrs & CellAttr.italic != 0) params.add(3);
    if (attrs & CellAttr.underline != 0) params.add(4);
    if (attrs & CellAttr.blink != 0) params.add(5);
    if (attrs & CellAttr.inverse != 0) params.add(7);
    if (attrs & CellAttr.invisible != 0) params.add(8);
    if (attrs & CellAttr.strikethrough != 0) params.add(9);
    if (attrs & CellAttr.overline != 0) params.add(53);
    _appendSgrColor(params, style.foreground, named: 30, bright: 90, ext: 38);
    _appendSgrColor(params, style.background, named: 40, bright: 100, ext: 48);
    _appendSgrUnderlineColor(params, style.underlineColor);
    return params.join(';');
  }

  void _appendSgrColor(
    List<int> params,
    int color, {
    required int named,
    required int bright,
    required int ext,
  }) {
    final type = (color & CellColor.typeMask);
    final value = color & CellColor.valueMask;
    switch (type) {
      case CellColor.named:
        params.add(value < 8 ? named + value : bright + (value - 8));
        break;
      case CellColor.palette:
        params.addAll([ext, 5, value]);
        break;
      case CellColor.rgb:
        params.addAll([
          ext,
          2,
          (value >> 16) & 0xFF,
          (value >> 8) & 0xFF,
          value & 0xFF,
        ]);
        break;
    }
  }

  void _appendSgrUnderlineColor(List<int> params, int color) {
    final value = color & CellColor.valueMask;
    switch (color & CellColor.typeMask) {
      case CellColor.palette:
        params.addAll([58, 5, value]);
        break;
      case CellColor.rgb:
        params.addAll([
          58,
          2,
          (value >> 16) & 0xFF,
          (value >> 8) & 0xFF,
          value & 0xFF,
        ]);
        break;
    }
  }

  @override
  void sendOperatingStatus() {
    onOutput?.call(_emitter.operatingStatus());
  }

  @override
  void sendCursorPosition() {
    final (row, column) = _cursorReportPosition();
    onOutput?.call(_emitter.cursorPosition(column, row));
  }

  @override
  void sendExtendedCursorPosition() {
    final (row, column) = _cursorReportPosition();
    onOutput?.call(_emitter.extendedCursorPosition(column, row));
  }

  /// The 1-based cursor row and column a cursor position report carries. In
  /// origin mode the row counts from the top margin.
  (int, int) _cursorReportPosition() {
    var row = _buffer.cursorY;
    if (_originMode) {
      row = max(0, row - _buffer.marginTop);
    }
    return (row + 1, _buffer.cursorX + 1);
  }

  @override
  void sendVisibilityReport() {
    onOutput?.call(_emitter.visibilityReport(_visible));
  }

  @override
  void setMargins(int top, [int? bottom]) {
    final lastRow = viewHeight - 1;
    top = top.clamp(0, lastRow);
    bottom = (bottom ?? lastRow).clamp(0, lastRow);
    // Like xterm and the MonkeyMux screen model, a region of fewer than two
    // rows is ignored and a valid one homes the cursor. The region is the
    // terminal's, not the screen's: switching screens keeps it, so a program
    // that leaves the alternate screen without `CSI r` leaves it set for the
    // shell, as in xterm and the model.
    if (top >= bottom) return;
    _mainBuffer.setVerticalMargins(top, bottom);
    _altBuffer.setVerticalMargins(top, bottom);
    _buffer.setCursor(0, 0);
  }

  @override
  void cursorNextLine(int amount) {
    _buffer.moveCursorY(amount);
    _buffer.setCursorX(0);
  }

  @override
  void cursorPrecedingLine(int amount) {
    _buffer.moveCursorY(-amount);
    _buffer.setCursorX(0);
  }

  @override
  void eraseDisplayBelow() {
    _buffer.eraseDisplayFromCursor();
  }

  @override
  void eraseDisplayAbove() {
    _buffer.eraseDisplayToCursor();
  }

  @override
  void eraseDisplay() {
    _buffer.scrollClearAtPrompt();
    _buffer.eraseDisplay();
  }

  @override
  void eraseScrollbackOnly() {
    _buffer.clearScrollback();
    // MonkeyMux clears both screens and their scrollback before replaying a
    // window, so a prompt or input left open by the window shown before must
    // not mark what the replay writes. The screen model does the same.
    _buffer.semanticPrompt.resetCursor();
  }

  @override
  void eraseLineRight() {
    _buffer.eraseLineFromCursor();
  }

  @override
  void eraseLineLeft() {
    _buffer.eraseLineToCursor();
  }

  @override
  void eraseLine() {
    _buffer.eraseLine();
  }

  @override
  void insertLines(int amount) {
    _buffer.insertLines(amount);
  }

  @override
  void deleteLines(int amount) {
    _buffer.deleteLines(amount);
  }

  @override
  void deleteChars(int amount) {
    _buffer.deleteChars(amount);
  }

  @override
  void scrollUp(int amount) {
    _buffer.scrollUp(amount);
  }

  @override
  void scrollDown(int amount) {
    _buffer.scrollDown(amount);
  }

  @override
  void eraseChars(int amount) {
    _buffer.eraseChars(amount);
  }

  @override
  void insertBlankChars(int amount) {
    _buffer.insertBlankChars(amount);
  }

  @override
  void sendSize() {
    onOutput?.call(_emitter.size(viewHeight, viewWidth));
  }

  @override
  void sendRectangularAreaChecksum(List<int> params) {
    if (!rectangularAreaChecksumEnabled) return;
    onOutput?.call(
      rectangularAreaChecksumReport(
        _buffer,
        params,
        extension: _checksumExtension,
        originMode: _originMode,
      ),
    );
  }

  @override
  void setChecksumExtension(int bits) {
    if (!rectangularAreaChecksumEnabled) return;
    _checksumExtension = bits & ChecksumExtension.mask;
  }

  @override
  void unknownCSI(int finalByte) {
    // no-op
  }

  /* Modes */

  @override
  void setInsertMode(bool enabled) {
    _insertMode = enabled;
  }

  @override
  void setLineFeedMode(bool enabled) {
    _lineFeedMode = enabled;
  }

  @override
  void setUnknownMode(int mode, bool enabled) {
    // no-op
  }

  /* DEC Private modes */

  @override
  void setCursorKeysMode(bool enabled) {
    _cursorKeysMode = enabled;
  }

  @override
  void setAnsiMode(bool enabled) {
    _ansiMode = enabled;
  }

  @override
  void setReverseDisplayMode(bool enabled) {
    _reverseDisplayMode = enabled;
  }

  /// DECOM. Setting or resetting it homes the cursor, to the top margin when
  /// it is on, as in xterm and the MonkeyMux screen model. DECRC restores the
  /// mode without moving the cursor again.
  @override
  void setOriginMode(bool enabled) {
    _originMode = enabled;
    _buffer.setCursor(0, 0);
  }

  @override
  void setColumnMode(bool enabled) {
    // no-op
  }

  @override
  void setAutoWrapMode(bool enabled) {
    _autoWrapMode = enabled;
  }

  @override
  void setMouseMode(MouseMode mode) {
    _mouseMode = mode;
  }

  @override
  void setCursorBlinkMode(bool enabled) {
    _cursorBlinkMode = enabled;
  }

  @override
  void setCursorVisibleMode(bool enabled) {
    _cursorVisibleMode = enabled;
  }

  @override
  void useAltBuffer() {
    if (_buffer == _altBuffer) return;
    _altBuffer.takeCursorFrom(_mainBuffer);
    _buffer = _altBuffer;
  }

  @override
  void useMainBuffer() {
    if (_buffer == _mainBuffer) return;
    _mainBuffer.takeCursorFrom(_altBuffer);
    _buffer = _mainBuffer;
  }

  @override
  void clearAltBuffer() {
    _altBuffer.clear();
  }

  @override
  void setAppKeypadMode(bool enabled) {
    _appKeypadMode = enabled;
  }

  @override
  void setReportFocusMode(bool enabled) {
    _reportFocusMode = enabled;
  }

  @override
  void setMouseReportMode(MouseReportMode mode) {
    _mouseReportMode = mode;
  }

  @override
  void setAltBufferMouseScrollMode(bool enabled) {
    _altBufferMouseScrollMode = enabled;
  }

  @override
  void setBracketedPasteMode(bool enabled) {
    _bracketedPasteMode = enabled;
  }

  @override
  void setUnknownDecMode(int mode, bool enabled) {
    switch (mode) {
      case _monkeyMuxSynchronizedOutputMode:
        _monkeyMuxSynchronizedOutput = enabled;
      case _synchronizedOutputMode:
        _synchronizedOutput = enabled;
      case _backarrowKeyDecMode:
        _backarrowKeyMode = enabled;
      case _saveCursorDecMode:
        _saveCursorMode = enabled;
      case _visibilityReportsDecMode:
        _reportVisibilityMode = enabled;
        // Enabling always reports at once, even when already enabled.
        if (enabled) {
          sendVisibilityReport();
        }
      case _kittyPasteEventsMode:
        _kittyPasteEvents = enabled;
      case _graphemeClusterDecMode:
        _graphemeClusterMode = enabled;
    }
  }

  @override
  void setKittyKeyboardFlags(int flags, int mode) {
    _kittyKeyboardState.setFlags(flags, mode);
  }

  @override
  void pushKittyKeyboardFlags(int flags) {
    _kittyKeyboardState.pushFlags(flags);
  }

  @override
  void popKittyKeyboardFlags(int count) {
    _kittyKeyboardState.popFlags(count);
  }

  @override
  void sendKittyKeyboardFlags() {
    onOutput?.call('\x1b[?${_kittyKeyboardState.flags}u');
  }

  /* Select Graphic Rendition (SGR) */

  @override
  void resetCursorStyle() {
    _cursorStyle.reset();
  }

  @override
  void setCursorBold() {
    _cursorStyle.setBold();
  }

  @override
  void setCursorFaint() {
    _cursorStyle.setFaint();
  }

  @override
  void setCursorItalic() {
    _cursorStyle.setItalic();
  }

  @override
  void setCursorUnderline() {
    _cursorStyle.setUnderline();
  }

  @override
  void setCursorUnderlineStyle(UnderlineStyle style) {
    _cursorStyle.setUnderlineStyle(style);
  }

  @override
  void setCursorOverline() {
    _cursorStyle.setOverline();
  }

  @override
  void setCursorBlink() {
    _cursorStyle.setBlink();
  }

  @override
  void setCursorInverse() {
    _cursorStyle.setInverse();
  }

  @override
  void setCursorInvisible() {
    _cursorStyle.setInvisible();
  }

  @override
  void setCursorStrikethrough() {
    _cursorStyle.setStrikethrough();
  }

  @override
  void unsetCursorBold() {
    _cursorStyle.unsetBold();
  }

  @override
  void unsetCursorFaint() {
    _cursorStyle.unsetFaint();
  }

  @override
  void unsetCursorItalic() {
    _cursorStyle.unsetItalic();
  }

  @override
  void unsetCursorUnderline() {
    _cursorStyle.unsetUnderline();
  }

  @override
  void unsetCursorOverline() {
    _cursorStyle.unsetOverline();
  }

  @override
  void unsetCursorBlink() {
    _cursorStyle.unsetBlink();
  }

  @override
  void unsetCursorInverse() {
    _cursorStyle.unsetInverse();
  }

  @override
  void unsetCursorInvisible() {
    _cursorStyle.unsetInvisible();
  }

  @override
  void unsetCursorStrikethrough() {
    _cursorStyle.unsetStrikethrough();
  }

  @override
  void setForegroundColor16(int color) {
    _cursorStyle.setForegroundColor16(color);
  }

  @override
  void setForegroundColor256(int index) {
    _cursorStyle.setForegroundColor256(index);
  }

  @override
  void setForegroundColorRgb(int r, int g, int b) {
    _cursorStyle.setForegroundColorRgb(r, g, b);
  }

  @override
  void resetForeground() {
    _cursorStyle.resetForegroundColor();
  }

  @override
  void setBackgroundColor16(int color) {
    _cursorStyle.setBackgroundColor16(color);
  }

  @override
  void setBackgroundColor256(int index) {
    _cursorStyle.setBackgroundColor256(index);
  }

  @override
  void setBackgroundColorRgb(int r, int g, int b) {
    _cursorStyle.setBackgroundColorRgb(r, g, b);
  }

  @override
  void resetBackground() {
    _cursorStyle.resetBackgroundColor();
  }

  @override
  void setUnderlineColor256(int index) {
    _cursorStyle.setUnderlineColor256(index);
  }

  @override
  void setUnderlineColorRgb(int r, int g, int b) {
    _cursorStyle.setUnderlineColorRgb(r, g, b);
  }

  @override
  void resetUnderlineColor() {
    _cursorStyle.resetUnderlineColor();
  }

  @override
  void unsupportedStyle(int param) {
    // no-op
  }

  /* OSC */

  @override
  void setTitle(String name) {
    onTitleChange?.call(name);
  }

  @override
  void setIconName(String name) {
    onIconChange?.call(name);
  }

  @override
  void unknownOSC(String ps, List<String> pt) {
    if (ps == '133' || ps == '633') {
      applySemanticPromptOsc(_buffer, ps, pt);
    }
    onPrivateOSC?.call(ps, pt);
  }

  @override
  void graphicsCommandStart(Map<String, String> args) {
    if (_graphicsActive) {
      if (_isBareContinuationArgs(args)) {
        // A continuation chunk keeps the first chunk's keys, but a `q` on it
        // replaces the quiet setting, as Kitty does.
        final quiet = args['q'];
        if (quiet != null && quiet.isNotEmpty && quiet != '0') {
          _graphicsArgs = {..._graphicsArgs, 'q': quiet};
        }
        return;
      }
      // A first chunk (it carries the action/format/id keys) arrived while an
      // `m=1` transmission was still open, so that transmission's final chunk
      // was lost — e.g. the parse backlog was discarded by a reconnect or a
      // native viewport pause mid-image. Treating this start as a no-op would
      // append this image's payload to the truncated one and finalize it under
      // the stale args, losing both. Drop the truncated transmission instead.
      _abandonGraphicsTransmission();
    }
    if (_isBareContinuationArgs(args)) {
      // An orphaned continuation chunk: it carries only the `m` more-data flag,
      // so its first chunk (with the action/format/id) was never seen — e.g. a
      // transmission truncated by a racing window-switch replay. Starting a
      // command from it would decode a headless image (no id/format, which then
      // fails to decode) and, worse, leave the transmission "active" so the next
      // real image's first chunk is swallowed as a no-op start and finalized
      // under these empty args, dropping that image. Ignore it instead.
      return;
    }
    _graphicsActive = true;
    _graphicsArgs = args;
    _graphicsData.clear();
  }

  /// Whether [args] is a bare Kitty continuation chunk — one that carries only
  /// the `m` more-data flag (optionally `q` quiet) and none of the keys a first
  /// chunk sets (action, format, id, dimensions, ...). Such a chunk is only
  /// valid while a transmission is already active.
  static bool _isBareContinuationArgs(Map<String, String> args) {
    if (!args.containsKey('m')) return false;
    for (final key in args.keys) {
      if (key != 'm' && key != 'q') return false;
    }
    return true;
  }

  /// Atomically submits a complete graphics command when no multipart Kitty
  /// transmission is active.
  ///
  /// Returns false instead of corrupting the pending command when another
  /// protocol attempts to interleave a complete image.
  bool submitGraphicsCommand(Map<String, String> args, List<int> data) {
    if (_graphicsActive) return false;
    _graphicsAllowsEncodedFormat = true;
    try {
      graphicsCommandStart(args);
      graphicsDataChunk(data);
      graphicsCommandEnd();
    } finally {
      _graphicsAllowsEncodedFormat = false;
    }
    return true;
  }

  // Set while [submitGraphicsCommand] runs: only the app's own bridges may use
  // the private any-container format (f=98).
  bool _graphicsAllowsEncodedFormat = false;

  /// Fits an encoded image inside a terminal-cell bounding box while
  /// preserving its decoded pixel aspect ratio as closely as cell rounding
  /// permits.
  ({int columns, int rows})? fitGraphicsInCellBounds(
    Uint8List data, {
    required int maxColumns,
    required int maxRows,
  }) {
    if (maxColumns <= 0 || maxRows <= 0) return null;
    final dimensions = _graphicsPayloadDimensions(const {'f': '98'}, data);
    if (dimensions == null || dimensions.width <= 0 || dimensions.height <= 0) {
      return null;
    }
    final rowsPerColumn = dimensions.height /
        dimensions.width *
        _buffer.graphics.cellPixelAspectRatio;
    if (!rowsPerColumn.isFinite || rowsPerColumn <= 0) return null;

    var columns = maxColumns;
    var rows = (columns * rowsPerColumn).ceil();
    if (rows > maxRows) {
      rows = maxRows;
      columns = (rows / rowsPerColumn).floor().clamp(1, maxColumns);
      rows = (columns * rowsPerColumn).ceil().clamp(1, maxRows);
    }
    return (columns: columns.clamp(1, maxColumns), rows: rows);
  }

  @override
  void graphicsDataChunk(List<int> data) {
    if (!_graphicsActive) return;
    if (_graphicsData.length + data.length > _maxGraphicsBytes) {
      // Discard oversized transmissions instead of growing without bound.
      final args = _graphicsArgs;
      _abandonGraphicsTransmission();
      final manager = _buffer.graphics;
      _scheduleGraphicsOperation(
        manager,
        args,
        () => _respondToGraphics(args, 'EFBIG: too much image data'),
      );
      return;
    }
    _graphicsData.addAll(data);
  }

  @override
  void graphicsCommandAbort() {
    // An ESC, CAN or SUB ended the command before its terminator, so whatever
    // an earlier `m=1` chunk opened can never be completed. Dropping it keeps
    // the next real image from being swallowed as a continuation of this one.
    if (!_graphicsActive) return;
    _abandonGraphicsTransmission();
  }

  /// Drops a chunked transmission that will never complete. A retransmission
  /// of an explicit image id replaced the old image the moment it began, as
  /// in Kitty, so that image goes too rather than staying on as stale data.
  void _abandonGraphicsTransmission() {
    final args = _graphicsArgs;
    _graphicsActive = false;
    _graphicsData.clear();
    final action = args['a'] ?? 't';
    final imageId = int.tryParse(args['i'] ?? '') ?? 0;
    if ((action == 't' || action == 'T') &&
        imageId > 0 &&
        !_hasConflictingImageIdentifiers(args)) {
      final manager = _buffer.graphics;
      _scheduleGraphicsOperation(
        manager,
        args,
        () => manager.replaceImageForRetransmission(imageId, keepData: false),
      );
    }
  }

  /// Whether a command names both an image id and an image number, which the
  /// Kitty protocol forbids for every action.
  static bool _hasConflictingImageIdentifiers(Map<String, String> args) =>
      (int.tryParse(args['i'] ?? '') ?? 0) > 0 &&
      (int.tryParse(args['I'] ?? '') ?? 0) > 0;

  @override
  void graphicsCommandEnd() {
    if (!_graphicsActive) return;
    _graphicsActive = false;

    // A map of its own, so the generation stays this command's even if the
    // caller passes the same map again.
    final args = Map.of(_graphicsArgs);
    _graphicsCommandGeneration[args] = _programGeneration;
    var data = Uint8List.fromList(_graphicsData);
    _graphicsData.clear();
    if (args['t'] == 'h') {
      final held = heldImages[String.fromCharCodes(data)];
      if (held != null) {
        args.remove('t');
        data = held;
      }
    }

    if (!kittyGraphicsEnabled) {
      _respondToGraphics(args, 'ENOTSUP: graphics disabled');
      return;
    }

    // Kitty rejects an unknown action, delete selector, medium or compression
    // while parsing, with no reply at all.
    if (!kittyGraphicsFlagKeysValid(args)) {
      return;
    }

    final manager = _buffer.graphics;
    if (_hasConflictingImageIdentifiers(args)) {
      _scheduleGraphicsOperation(
        manager,
        args,
        () => _respondToGraphics(
          args,
          'EINVAL: image ID and number are mutually exclusive',
        ),
      );
      return;
    }

    final action = args['a'] ?? 't';
    if (action == 'q') {
      _respondToGraphicsQuery(args, data);
      return;
    }
    if (action == 'p') {
      _placeStoredGraphics(args);
      return;
    }

    final explicitImageId = int.tryParse(args['i'] ?? '') ?? 0;
    if (action == 't' || action == 'T') {
      // Reject what Kitty rejects before looking at the data. The old image
      // is gone all the same: a retransmission replaces it as it starts.
      final error = kittyGraphicsTransmissionError(
            args,
            allowEncoded: _graphicsAllowsEncodedFormat,
          ) ??
          _graphicsRawPayloadError(args, data);
      if (error != null) {
        _scheduleGraphicsOperation(manager, args, () {
          manager.replaceImageForRetransmission(
            explicitImageId,
            keepData: false,
          );
          _respondToGraphics(args, error);
        });
        return;
      }
      if (!_graphicsAllowsEncodedFormat) _keepReceivedImage(data);
    }

    final imageNumber = int.tryParse(args['I'] ?? '');
    _GraphicsImageNumberReservation? imageNumberReservation;
    if ((action == 't' || action == 'T') &&
        data.isNotEmpty &&
        explicitImageId <= 0 &&
        imageNumber != null &&
        imageNumber > 0) {
      final reserved = manager.reserveImageIdForNumber(imageNumber);
      if (reserved.imageId <= 0) {
        _respondToGraphics(args, 'ENOSPC: image-number limit exceeded');
        return;
      }
      imageNumberReservation = (
        number: imageNumber,
        imageId: reserved.imageId,
        previousImageId: reserved.previousImageId,
      );
    }
    final commandImageId = imageNumberReservation?.imageId ??
        _resolveGraphicsImageId(manager, args);
    final mutatesAnimation = action == 'f' ||
        action == 'c' ||
        (action == 'a' &&
            (args.containsKey('c') ||
                args.containsKey('s') ||
                args.containsKey('v') ||
                args.containsKey('r') ||
                args.containsKey('z')));
    final animationMutationImageId = mutatesAnimation ? commandImageId : null;
    if (animationMutationImageId != null) {
      manager.markImageAnimationDirty(animationMutationImageId);
    }
    if (action == 'd') {
      final selector = args['d'] ?? 'a';
      final buffer = _buffer;
      final position = (
        buffer: buffer,
        cursorCol: buffer.cursorX,
        cursorRow: buffer.absoluteCursorY,
        scrollBack: buffer.absoluteCursorY - buffer.cursorY,
      );
      if ((selector == 'i' ||
              selector == 'I' ||
              selector == 'n' ||
              selector == 'N') &&
          _graphicsOperationKey(manager, args) != null) {
        _scheduleGraphicsOperation(
          manager,
          args,
          () => _deleteGraphics(
            args,
            position,
            commandImageId: commandImageId,
          ),
        );
      } else {
        _scheduleGraphicsBarrier(
          manager,
          () => _deleteGraphics(
            args,
            position,
            commandImageId: commandImageId,
          ),
        );
      }
      return;
    }

    if (action == 'f') {
      _scheduleGraphicsOperation(
        manager,
        args,
        () async {
          try {
            await _finalizeAnimationFrame(
              args,
              data,
              manager,
              commandImageId: commandImageId,
            );
          } finally {
            if (animationMutationImageId != null) {
              manager.settleImageAnimationMutation(
                animationMutationImageId,
              );
            }
          }
        },
      );
      return;
    }
    if (action == 'a') {
      _scheduleGraphicsOperation(
        manager,
        args,
        () async {
          try {
            await _controlGraphicsAnimation(
              args,
              manager,
              commandImageId: commandImageId,
            );
          } finally {
            if (animationMutationImageId != null) {
              manager.settleImageAnimationMutation(
                animationMutationImageId,
              );
            }
          }
        },
      );
      return;
    }
    if (action == 'c') {
      _scheduleGraphicsOperation(
        manager,
        args,
        () async {
          try {
            await _composeGraphicsAnimationFrames(
              args,
              manager,
              commandImageId: commandImageId,
            );
          } finally {
            if (animationMutationImageId != null) {
              manager.settleImageAnimationMutation(
                animationMutationImageId,
              );
            }
          }
        },
      );
      return;
    }

    // Only transmit (a=t) and transmit-and-display (a=T) remain.
    if (action != 't' && action != 'T') {
      return;
    }
    // a=T transmits and displays at the cursor. When U=1 is also set the client
    // is using the Unicode placeholder protocol: the image is displayed by
    // U+10EEEE placeholder cells (see `_paintKittyPlaceholderGraphics`), not a
    // physical placement, so creating one here would draw a second, misplaced
    // copy. Only place — and advance the cursor — for a non-virtual a=T. A
    // relative placement (P=) is placed from its parent once the image is
    // stored, and never moves the cursor.
    final virtualPlacement = _graphicsFlag(args['U']);
    final relativePlacement =
        !virtualPlacement && (int.tryParse(args['P'] ?? '') ?? 0) > 0;
    final shouldPlace = action == 'T' && !virtualPlacement;
    if (virtualPlacement && (int.tryParse(args['P'] ?? '') ?? 0) <= 0) {
      _setVirtualGraphicsPlacement(args);
    }

    // Anchor the placement to the cursor cell now, before the async decode or
    // any further output can move the cursor. Bind it to the buffer that is
    // active at command time so a later buffer switch can't misplace it.
    final buffer = _buffer;
    final anchored = shouldPlace && !relativePlacement;
    final anchor =
        anchored ? buffer.currentLine.createAnchor(buffer.cursorX) : null;
    final generation = anchored ? buffer.graphics.generation : null;
    final clears = buffer.graphics.clears;
    if (anchor != null) {
      buffer.graphics.retainPendingPlacementAnchor(anchor);
    }

    // Move the cursor past the image so following output does not overlap it,
    // unless the client set the no-cursor-movement policy (C=1) — e.g. a client
    // redrawing a full-screen image in place keeps the cursor where it is, and
    // advancing it past the bottom margin would scroll the screen.
    final moveCursor = anchored && !_graphicsFlag(args['C'], one: true);
    _GraphicsPreinflation? preinflation;
    if (moveCursor &&
        args['o'] == 'z' &&
        _graphicsDisplayNeedsPayloadDimensions(args)) {
      final observer = terminalGraphicsDecodeObserver;
      final stopwatch = observer == null ? null : (Stopwatch()..start());
      preinflation = (
        payload: inflateZlibData(data, maxBytes: _graphicsInflateLimit(args)),
        micros: stopwatch?.elapsedMicroseconds ?? 0,
      );
    }
    if (moveCursor) {
      _advanceGraphicsCursor(
        buffer,
        _graphicsDisplaySpan(
          args,
          buffer.graphics,
          _graphicsTransmissionGeometry(
            args,
            _graphicsPayloadDimensionsForDisplay(args, data, preinflation),
          ),
          column: buffer.cursorX,
        ),
      );
    }

    buffer.graphics.beginImageTransmission(explicitImageId);
    FutureOr<void> transmit() {
      void finish() {
        buffer.graphics.endImageTransmission(explicitImageId);
        if (anchor != null) {
          buffer.graphics.releasePendingPlacementAnchor(anchor);
        }
      }

      final FutureOr<void> result;
      try {
        result = _finalizeGraphics(
          args,
          data,
          anchor,
          buffer.graphics,
          generation,
          clears: clears,
          preinflation: preinflation,
          commandImageId: commandImageId,
          imageNumberReservation: imageNumberReservation,
        );
      } catch (_) {
        finish();
        rethrow;
      }
      if (result is Future<void>) return result.whenComplete(finish);
      finish();
    }

    if (relativePlacement) {
      // The parent can belong to any image, so wait for every queued image
      // operation.
      _scheduleGraphicsBarrier(buffer.graphics, transmit);
    } else {
      _scheduleGraphicsOperation(buffer.graphics, args, transmit);
    }
  }

  /// The error an uncompressed transmission's data gets before it is queued:
  /// none at all, or raw pixels whose size does not match `s` x `v`. Cheap
  /// checks only; PNG data is checked when the command runs.
  String? _graphicsRawPayloadError(Map<String, String> args, Uint8List data) {
    if (data.isEmpty) return 'EINVAL: missing image data';
    if (args['o'] == 'z') return null;
    final format = _graphicsFormat(args);
    if (format != kittyGraphicsFormatRgb && format != kittyGraphicsFormatRgba) {
      return null;
    }
    return kittyGraphicsPayloadError(
      format,
      data,
      width: int.tryParse(args['s'] ?? '') ?? 0,
      height: int.tryParse(args['v'] ?? '') ?? 0,
    );
  }

  /// Reads a Kitty boolean key the way Kitty does: any non-zero value is true,
  /// or, with [one], only exactly 1 (the cursor movement key `C`).
  static bool _graphicsFlag(String? value, {bool one = false}) {
    final parsed = int.tryParse(value ?? '') ?? 0;
    return one ? parsed == 1 : parsed != 0;
  }

  /// Runs a graphics operation after every earlier operation on the same image
  /// (and any barrier). An operation with nothing to wait for runs at once,
  /// and one that completes synchronously holds nothing up after it, so
  /// commands on an idle image still take effect before the next output.
  void _scheduleGraphicsOperation(
    GraphicsManager manager,
    Map<String, String> args,
    FutureOr<void> Function() operation,
  ) {
    final key =
        _graphicsOperationKey(manager, args) ?? _graphicsUnkeyedOperationKey;
    final operations = _graphicsOperations.putIfAbsent(manager, () => {});
    final previous = operations[key];
    final barrier = operations[_graphicsBarrierOperationKey];
    final blockers = <Future<void>>{
      if (previous != null) previous,
      if (barrier != null) barrier,
    };
    final result = blockers.isEmpty
        ? operation()
        : Future.wait(blockers).then((_) => operation());
    if (result is! Future<void>) {
      if (operations.isEmpty) _graphicsOperations.remove(manager);
      return;
    }
    final future = result;
    operations[key] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(operations[key], future)) {
          operations.remove(key);
          if (operations.isEmpty) {
            _graphicsOperations.remove(manager);
          }
        }
      }),
    );
  }

  /// Runs a graphics operation after every earlier image operation and makes
  /// every later operation wait for it. Position/all-image deletes need this
  /// barrier because they have no image id to share a per-image queue with.
  void _scheduleGraphicsBarrier(
    GraphicsManager manager,
    FutureOr<void> Function() operation,
  ) {
    final operations = _graphicsOperations.putIfAbsent(manager, () => {});
    final blockers = operations.values.toSet();
    final result = blockers.isEmpty
        ? operation()
        : Future.wait(blockers).then((_) => operation());
    if (result is! Future<void>) {
      if (operations.isEmpty) _graphicsOperations.remove(manager);
      return;
    }
    final future = result;
    operations[_graphicsBarrierOperationKey] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(operations[_graphicsBarrierOperationKey], future)) {
          operations.remove(_graphicsBarrierOperationKey);
          if (operations.isEmpty) {
            _graphicsOperations.remove(manager);
          }
        }
      }),
    );
  }

  String? _graphicsOperationKey(
    GraphicsManager manager,
    Map<String, String> args,
  ) {
    final imageId = int.tryParse(args['i'] ?? '');
    if (imageId != null && imageId > 0) {
      return 'i:$imageId';
    }
    final imageNumber = int.tryParse(args['I'] ?? '');
    if (imageNumber != null && imageNumber > 0) {
      final mappedId = manager.imageIdForNumber(imageNumber);
      return mappedId == null ? 'I:$imageNumber' : 'i:$mappedId';
    }
    return null;
  }

  int? _resolveGraphicsImageId(
    GraphicsManager manager,
    Map<String, String> args,
  ) {
    final imageId = int.tryParse(args['i'] ?? '');
    if (imageId != null && imageId > 0) {
      return imageId;
    }
    final imageNumber = int.tryParse(args['I'] ?? '');
    if (imageNumber == null || imageNumber <= 0) {
      return null;
    }
    return manager.imageIdForNumber(imageNumber);
  }

  Future<void> _finalizeAnimationFrame(
    Map<String, String> args,
    Uint8List data,
    GraphicsManager manager, {
    int? commandImageId,
  }) async {
    if (data.isEmpty) {
      _respondToGraphics(args, 'EINVAL: missing frame data');
      return;
    }
    manager.onChanged ??= notifyListeners;
    final imageId = commandImageId ?? _resolveGraphicsImageId(manager, args);
    if (imageId == null) {
      _respondToGraphics(args, 'ENOENT: image not found');
      return;
    }
    final image = await manager.resolveImage(imageId);
    if (image == null) {
      _respondToGraphics(args, 'ENOENT: image not found');
      return;
    }

    final observer = terminalGraphicsDecodeObserver;
    final compressed = args['o'] == 'z';
    var payload = data;
    var inflateMicros = 0;
    if (compressed) {
      final inflateStopwatch = observer == null ? null : (Stopwatch()..start());
      final inflated =
          inflateZlibData(data, maxBytes: _graphicsInflateLimit(args));
      inflateMicros = inflateStopwatch?.elapsedMicroseconds ?? 0;
      if (inflated == null) {
        observer?.call(
          payloadBytes: data.length,
          inflateMicros: inflateMicros,
          decodeMicros: 0,
          compressed: true,
          success: false,
          imageId: imageId.toString(),
          action: 'f',
        );
        _respondToGraphics(args, 'EINVAL: invalid compressed frame');
        return;
      }
      payload = inflated;
    }

    final format = _graphicsFormat(args);
    final blockWidth = int.tryParse(args['s'] ?? '') ?? image.sourceWidth;
    final blockHeight = int.tryParse(args['v'] ?? '') ?? image.sourceHeight;
    final decodeStopwatch = observer == null ? null : (Stopwatch()..start());
    await terminalGraphicsDecodeGate.acquire();
    final decoded = await () async {
      try {
        return await decodeTerminalImageFirstFrameSequence(
          payload,
          format: format,
          width: blockWidth,
          height: blockHeight,
        );
      } finally {
        terminalGraphicsDecodeGate.release();
      }
    }();
    observer?.call(
      payloadBytes: payload.length,
      inflateMicros: inflateMicros,
      decodeMicros: decodeStopwatch?.elapsedMicroseconds ?? 0,
      compressed: compressed,
      success: decoded != null,
      imageId: imageId.toString(),
      action: 'f',
      reused: false,
    );
    if (decoded == null) {
      _respondToGraphics(args, 'EINVAL: invalid frame data');
      return;
    }

    final result = await manager.addAnimationFrame(
      imageId,
      decoded,
      x: int.tryParse(args['x'] ?? '') ?? 0,
      y: int.tryParse(args['y'] ?? '') ?? 0,
      width: int.tryParse(args['s'] ?? '') ?? 0,
      height: int.tryParse(args['v'] ?? '') ?? 0,
      backgroundFrame: int.tryParse(args['c'] ?? '') ?? 0,
      backgroundColor: int.tryParse(args['Y'] ?? ''),
      replace: args['X'] == '1',
      editFrame: int.tryParse(args['r'] ?? '') ?? 0,
      gap: _graphicsAnimationGap(args),
    );
    final error = switch (result) {
      TerminalAnimationFrameResult.success => null,
      TerminalAnimationFrameResult.imageNotFound => 'ENOENT: image not found',
      TerminalAnimationFrameResult.frameNotFound =>
        'ENOENT: base or edit frame not found',
      TerminalAnimationFrameResult.invalidRectangle =>
        'EINVAL: invalid frame rectangle',
      TerminalAnimationFrameResult.noSpace =>
        'ENOSPC: image memory limit exceeded',
      TerminalAnimationFrameResult.rasterizationFailed =>
        'EINVAL: frame composition failed',
    };
    if (error == null) {
      _respondToGraphics(args, null);
    } else {
      _respondToGraphics(args, error);
    }
  }

  Future<void> _controlGraphicsAnimation(
    Map<String, String> args,
    GraphicsManager manager, {
    int? commandImageId,
  }) async {
    manager.onChanged ??= notifyListeners;
    final imageId = commandImageId ?? _resolveGraphicsImageId(manager, args);
    final hasControl = args.containsKey('c') ||
        args.containsKey('s') ||
        args.containsKey('v') ||
        args.containsKey('r') ||
        args.containsKey('z');
    if (!hasControl) {
      if (imageId == null ||
          (manager.imageById(imageId) == null &&
              !manager.hasPendingImage(imageId))) {
        _respondToGraphics(args, 'ENOENT: image not found');
      }
      return;
    }
    if (imageId == null || await manager.resolveImage(imageId) == null) {
      _respondToGraphics(args, 'ENOENT: image not found');
      return;
    }

    final state = switch (int.tryParse(args['s'] ?? '')) {
      1 => TerminalAnimationState.stopped,
      2 => TerminalAnimationState.loading,
      3 => TerminalAnimationState.running,
      _ => null,
    };
    manager.controlAnimation(
      imageId,
      currentFrame: int.tryParse(args['c'] ?? ''),
      state: state,
      protocolLoopCount: int.tryParse(args['v'] ?? ''),
      gapFrame: int.tryParse(args['r'] ?? ''),
      gap: _graphicsAnimationGap(args),
    );
  }

  Future<void> _composeGraphicsAnimationFrames(
    Map<String, String> args,
    GraphicsManager manager, {
    int? commandImageId,
  }) async {
    manager.onChanged ??= notifyListeners;
    final imageId = commandImageId ?? _resolveGraphicsImageId(manager, args);
    if (imageId == null) {
      _respondToGraphics(args, 'ENOENT: image not found');
      return;
    }
    await manager.resolveImage(imageId);
    final sourceFrame = int.tryParse(args['r'] ?? '') ?? 0;
    final destinationFrame = int.tryParse(args['c'] ?? '') ?? 0;
    final result = await manager.composeAnimationFrames(
      imageId,
      sourceFrame: sourceFrame,
      destinationFrame: destinationFrame,
      // Kitty's reference implementation uses X/Y for the source and x/y for
      // the destination (matching the protocol's composition example).
      sourceX: int.tryParse(args['X'] ?? '') ?? 0,
      sourceY: int.tryParse(args['Y'] ?? '') ?? 0,
      destinationX: int.tryParse(args['x'] ?? '') ?? 0,
      destinationY: int.tryParse(args['y'] ?? '') ?? 0,
      width: int.tryParse(args['w'] ?? '') ?? 0,
      height: int.tryParse(args['h'] ?? '') ?? 0,
      // Kitty overwrites for any non-zero C here.
      replace: _graphicsFlag(args['C']),
    );
    final error = switch (result) {
      TerminalAnimationCompositionResult.success => null,
      TerminalAnimationCompositionResult.imageNotFound ||
      TerminalAnimationCompositionResult.frameNotFound =>
        'ENOENT: image or frame not found',
      TerminalAnimationCompositionResult.invalidRectangle =>
        'EINVAL: invalid composition rectangle',
      TerminalAnimationCompositionResult.noSpace =>
        'ENOSPC: image memory limit exceeded',
      TerminalAnimationCompositionResult.rasterizationFailed =>
        'EINVAL: frame composition failed',
    };
    if (error == null) {
      _respondToGraphics(args, null);
    } else {
      _respondToGraphics(args, error);
    }
  }

  Duration? _graphicsAnimationGap(Map<String, String> args) {
    final milliseconds = int.tryParse(args['z'] ?? '');
    if (milliseconds == null || milliseconds == 0) {
      return null;
    }
    return Duration(milliseconds: max(0, milliseconds));
  }

  /// Answers a graphics command with OK, or [error], as Kitty does: only when
  /// it names an image id or number, echoing `i`, `I` and `p`, and not when
  /// `q` silences it (`q=1` silences OK, `q=2` or above everything).
  /// [imageId] is the id the image was stored under, when the terminal picked
  /// it for an `I=` number.
  void _respondToGraphics(
    Map<String, String> args,
    String? error, {
    int? imageId,
  }) {
    if (_graphicsResponseSuppressed(args, success: error == null)) {
      return;
    }
    if (!kittyGraphicsTransmissionReplies) {
      final reply = _multiplexedGraphicsReply(args, error, imageId: imageId);
      if (reply != null) onOutput?.call(reply);
      return;
    }
    final id = imageId ?? int.tryParse(args['i'] ?? '') ?? 0;
    final number = int.tryParse(args['I'] ?? '') ?? 0;
    if (id <= 0 && number <= 0) {
      return;
    }
    final placementId = int.tryParse(args['p'] ?? '') ?? 0;
    final control = <String>[
      if (id > 0) 'i=$id',
      if (number > 0) 'I=$number',
      if (placementId > 0) 'p=$placementId',
    ];
    onOutput?.call('\x1b_G${control.join(',')};${error ?? 'OK'}\x1b\\');
  }

  /// Stores (and places) a completed transmission. Everything up to the
  /// decode runs synchronously, so a store-only or reused image is in place
  /// before the next command; only an eager decode returns a future.
  FutureOr<void> _finalizeGraphics(
    Map<String, String> args,
    Uint8List data,
    CellAnchor? anchor,
    GraphicsManager manager,
    int? generation, {
    required int clears,
    _GraphicsPreinflation? preinflation,
    int? commandImageId,
    _GraphicsImageNumberReservation? imageNumberReservation,
  }) {
    final format = _graphicsFormat(args);
    final width = int.tryParse(args['s'] ?? '') ?? 0;
    final height = int.tryParse(args['v'] ?? '') ?? 0;

    // Wire the deferred-decode repaint signal (idempotent). A lazily decoded
    // image calls this once it is ready so the painter recomposites it.
    manager.onChanged ??= notifyListeners;

    final observer = terminalGraphicsDecodeObserver;
    final compressed = args['o'] == 'z';

    final parsedImageId = int.tryParse(args['i'] ?? '');
    final explicitImageId =
        parsedImageId != null && parsedImageId > 0 ? parsedImageId : null;
    final imageId = explicitImageId ?? commandImageId;
    // Signature over the base64-decoded payload *before* inflation. The
    // MonkeyMux server computes the same hash over the base64-decoded
    // transmission bytes (which it stores compressed for o=z), so hashing
    // pre-inflate lets the server match without having to decompress, and keeps
    // the client/server skip protocol in agreement.
    final signature = terminalGraphicsSourceSignature(data);

    // Retransmitting an image id replaces the image: Kitty deletes the old one
    // with every placement as the new data starts loading, so a load that
    // fails leaves no stale image behind. Commands on the same image wait for
    // this one, so the old image is only dropped once the outcome is known,
    // just before the new one is stored: it keeps painting while the new one
    // decodes, where a synchronous Kitty would show no gap either.
    void replaceOldImage({required bool keepData}) {
      if (explicitImageId != null) {
        manager.replaceImageForRetransmission(
          explicitImageId,
          keepData: keepData,
        );
      }
    }

    void fail(String error) {
      replaceOldImage(keepData: false);
      _rollbackGraphicsImageNumberReservation(manager, imageNumberReservation);
      anchor?.dispose();
      _respondToGraphics(args, error, imageId: imageId);
    }

    // Dedup BEFORE inflation: signature hashes the pre-inflate payload bytes,
    // so if this id is already decoded from identical bytes, reuse it directly
    // without wasting CPU inflating or decoding. A window switch replays the
    // active window's cached images, so flipping back to a window re-sends
    // images the client still holds; skipping both inflate and decode keeps
    // window switching fast.
    if (imageId != null && manager.hasImageWithSignature(imageId, signature)) {
      replaceOldImage(keepData: true);
      manager.imageById(imageId); // keep retained and bump LRU access
      observer?.call(
        payloadBytes: data.length,
        inflateMicros: preinflation?.micros ?? 0,
        decodeMicros: 0,
        compressed: compressed,
        success: true,
        imageId: args['i'],
        action: args['a'],
        reused: true,
      );
      _commitGraphicsImageNumberReservation(
        manager,
        imageNumberReservation,
      );
      _respondToGraphics(
        args,
        _placeStoredImageId(
          manager,
          imageId,
          anchor,
          args,
          generation,
          clears: clears,
        ),
        imageId: imageId,
      );
      return null;
    }

    // Store-only / virtual dedup BEFORE inflation as well: if the identical
    // pre-inflate signature is already pending, skip re-inflating it.
    if (anchor == null &&
        imageId != null &&
        imageNumberReservation == null &&
        manager.hasPendingWithSignature(imageId, signature)) {
      replaceOldImage(keepData: true);
      if (!manager.hasPendingImage(imageId)) {
        _respondToGraphics(
          args,
          'ENOSPC: pending image memory limit exceeded',
          imageId: imageId,
        );
        return null;
      }
      final error = _placeStoredImageId(
        manager,
        imageId,
        null,
        args,
        null,
        clears: clears,
      );
      notifyListeners();
      _respondToGraphics(args, error, imageId: imageId);
      return null;
    }

    FutureOr<void> continueWithPayload(Uint8List payload, int inflateMicros) {
      if (compressed) {
        final rawError = format == kittyGraphicsFormatRgb ||
                format == kittyGraphicsFormatRgba
            ? kittyGraphicsPayloadError(
                format,
                payload,
                width: width,
                height: height,
              )
            : null;
        if (rawError != null) {
          fail(rawError);
          return null;
        }
      }

      // Defer decoding of images that are not being placed right now
      // (store-only `a=t`, a virtual `a=T,U=1` placeholder backing, or an `a=T`
      // placed relative to a parent). Keep the (inflated) encoded payload and
      // decode on first paint reference instead of burning CPU/GPU memory on
      // off-screen images replayed during a window switch.
      if (anchor == null && imageId != null) {
        if (imageNumberReservation != null ||
            !manager.hasPendingWithSignature(imageId, signature)) {
          // The decode comes later, so only a structural check can tell the
          // client its data is bad; skip it when no answer could be sent.
          final payloadError = _graphicsResponseSuppressed(args, success: false)
              ? null
              : kittyGraphicsPayloadError(
                  format,
                  payload,
                  width: width,
                  height: height,
                );
          if (payloadError != null) {
            fail(payloadError);
            return null;
          }
          replaceOldImage(keepData: false);
          final sourceDimensions = _graphicsPayloadDimensions(args, payload);
          manager.storePendingImage(
            imageId,
            payload: payload,
            format: format,
            width: width,
            height: height,
            sourceWidth: sourceDimensions?.width ?? 0,
            sourceHeight: sourceDimensions?.height ?? 0,
            sourceSignature: signature,
            transient: _graphicsTransientHint(args),
            imageNumber: imageNumberReservation?.number,
            mappedImageId: imageNumberReservation?.imageId,
            previousImageId: imageNumberReservation?.previousImageId,
          );
        } else {
          replaceOldImage(keepData: true);
        }
        if (!manager.hasPendingImage(imageId)) {
          _rollbackGraphicsImageNumberReservation(
            manager,
            imageNumberReservation,
          );
          _respondToGraphics(
            args,
            'ENOSPC: pending image memory limit exceeded',
            imageId: imageId,
          );
          return null;
        }
        final error = _placeStoredImageId(
          manager,
          imageId,
          null,
          args,
          null,
          clears: clears,
        );
        notifyListeners();
        _respondToGraphics(args, error, imageId: imageId);
        return null;
      }

      return _decodeAndPlaceGraphics(
        args,
        payload,
        anchor,
        manager,
        generation,
        clears: clears,
        format: format,
        width: width,
        height: height,
        imageId: imageId,
        signature: signature,
        compressed: compressed,
        inflateMicros: inflateMicros,
        imageNumberReservation: imageNumberReservation,
        fail: fail,
        replaceOldImage: () => replaceOldImage(keepData: false),
      );
    }

    if (!compressed) {
      return continueWithPayload(data, 0);
    }

    FutureOr<void> finishInflated(Uint8List? inflated, int inflateMicros) {
      if (inflated == null) {
        observer?.call(
          payloadBytes: data.length,
          inflateMicros: inflateMicros,
          decodeMicros: 0,
          compressed: true,
          success: false,
          imageId: args['i'],
          action: args['a'],
        );
        fail('EINVAL: invalid compressed data');
        return null;
      }
      return continueWithPayload(inflated, inflateMicros);
    }

    if (preinflation != null) {
      return finishInflated(preinflation.payload, preinflation.micros);
    }

    final maxBytes = _graphicsInflateLimit(args);
    if (maxBytes <= _syncGraphicsInflateThresholdBytes) {
      final inflateStopwatch = observer == null ? null : (Stopwatch()..start());
      final inflated = inflateZlibData(data, maxBytes: maxBytes);
      return finishInflated(
        inflated,
        inflateStopwatch?.elapsedMicroseconds ?? 0,
      );
    }

    // Offload larger zlib inflations to a worker isolate so multi-MB compressed
    // Kitty images do not block the UI thread.
    return () async {
      final inflateStopwatch = observer == null ? null : (Stopwatch()..start());
      final inflated = await compute(
        _inflateZlibInIsolate,
        (data: data, maxBytes: maxBytes),
      );
      await finishInflated(
        inflated,
        inflateStopwatch?.elapsedMicroseconds ?? 0,
      );
    }();
  }

  Future<void> _decodeAndPlaceGraphics(
    Map<String, String> args,
    Uint8List payload,
    CellAnchor? anchor,
    GraphicsManager manager,
    int? generation, {
    required int clears,
    required int format,
    required int width,
    required int height,
    required int? imageId,
    required int signature,
    required bool compressed,
    required int inflateMicros,
    required _GraphicsImageNumberReservation? imageNumberReservation,
    required void Function(String error) fail,
    required void Function() replaceOldImage,
  }) async {
    final observer = terminalGraphicsDecodeObserver;
    final decodeStopwatch = observer == null ? null : (Stopwatch()..start());
    await terminalGraphicsDecodeGate.acquire();
    final decoded = await () async {
      try {
        return await decodeTerminalImageSequence(
          payload,
          format: format,
          width: width,
          height: height,
        );
      } finally {
        terminalGraphicsDecodeGate.release();
      }
    }();
    observer?.call(
      payloadBytes: payload.length,
      inflateMicros: inflateMicros,
      decodeMicros: decodeStopwatch?.elapsedMicroseconds ?? 0,
      compressed: compressed,
      success: decoded != null,
      imageId: args['i'],
      action: args['a'],
      reused: false,
    );

    // Skip placing if the decode failed, the anchored cell is gone, or the
    // screen was cleared while we were decoding (e.g. a MonkeyMux replay clear
    // racing this decode — placing now would leave a duplicate/stale image).
    if (decoded == null) {
      fail('EINVAL: invalid image data');
      return;
    }

    replaceOldImage();
    final storedImageId = imageId == null
        ? manager.storeDecodedImage(
            decoded,
            sourceSignature: signature,
            transient: _graphicsTransientHint(args),
          )
        : manager.storeDecodedImageWithId(
            imageId,
            decoded,
            sourceSignature: signature,
            transient: _graphicsTransientHint(args),
          );
    if (storedImageId <= 0) {
      fail('ENOSPC: image memory limit exceeded');
      return;
    }
    _commitGraphicsImageNumberReservation(
      manager,
      imageNumberReservation,
    );
    _respondToGraphics(
      args,
      _placeStoredImageId(
        manager,
        storedImageId,
        anchor,
        args,
        generation,
        clears: clears,
      ),
      imageId: imageId,
    );
  }

  /// Whether a transmission carries Kitty's transient usage hint (`N=1`).
  static bool _graphicsTransientHint(Map<String, String> args) =>
      ((int.tryParse(args['N'] ?? '') ?? 0) & 1) != 0;

  void _rollbackGraphicsImageNumberReservation(
    GraphicsManager manager,
    _GraphicsImageNumberReservation? reservation,
  ) {
    if (reservation == null) {
      return;
    }
    manager.rollbackImageIdReservation(
      reservation.number,
      reservation.imageId,
      reservation.previousImageId,
    );
  }

  void _commitGraphicsImageNumberReservation(
    GraphicsManager manager,
    _GraphicsImageNumberReservation? reservation,
  ) {
    if (reservation == null) {
      return;
    }
    manager.commitImageIdReservation(
      reservation.number,
      reservation.imageId,
    );
  }

  /// Registers the virtual placement and the cell or relative placement for
  /// an already-stored [storedImageId]. An `I=` number was mapped when its id
  /// was reserved. Shared by the
  /// fresh-decode and the dedup-reuse paths so both honor the same Kitty
  /// display keys and the decode-race anchor/generation check. Returns the
  /// error the display part of the command gets, if any.
  String? _placeStoredImageId(
    GraphicsManager manager,
    int storedImageId,
    CellAnchor? anchor,
    Map<String, String> args,
    int? generation, {
    required int clears,
  }) {
    final parentImageId = int.tryParse(args['P'] ?? '') ?? 0;
    if (_graphicsFlag(args['U'])) {
      if (parentImageId > 0) {
        notifyListeners();
        return 'EINVAL: virtual placement cannot refer to a parent';
      }
      manager.setVirtualPlacement(
        storedImageId,
        cols: int.tryParse(args['c'] ?? '') ?? 0,
        rows: int.tryParse(args['r'] ?? '') ?? 0,
        clientPlacementId: int.tryParse(args['p'] ?? '') ?? 0,
      );
    } else if (parentImageId > 0 && args['a'] == 'T') {
      final error =
          _placeRelativeGraphics(manager, storedImageId, args, clears);
      notifyListeners();
      return error;
    }
    if (anchor != null) {
      if (!anchor.attached || manager.generation != generation) {
        anchor.dispose();
        // The screen was cleared or the anchor cell evicted while this image
        // decoded, so it will never get a placement. Reclaim it now unless it is
        // retained for Unicode-placeholder reuse, rather than leaving it in the
        // cache until the next erase or memory-pressure eviction.
        manager.pruneUnreferencedImages();
        return null;
      }
      _placeImageWithDisplayArgs(manager, storedImageId, anchor, args);
    }
    notifyListeners();
    return null;
  }

  /// Creates a placement from the display-related Kitty graphics keys: cell span
  /// (`c`/`r`), z-index (`z`), source crop (`x`/`y`/`w`/`h`) and in-cell pixel
  /// offset (`X`/`Y`).
  void _placeImageWithDisplayArgs(
    GraphicsManager manager,
    int imageId,
    CellAnchor anchor,
    Map<String, String> args,
  ) {
    manager.placeImage(
      imageId,
      anchor,
      cols: int.tryParse(args['c'] ?? '') ?? 0,
      rows: int.tryParse(args['r'] ?? '') ?? 0,
      z: int.tryParse(args['z'] ?? '') ?? 0,
      clientPlacementId: int.tryParse(args['p'] ?? '') ?? 0,
      srcX: int.tryParse(args['x'] ?? '') ?? 0,
      srcY: int.tryParse(args['y'] ?? '') ?? 0,
      srcWidth: int.tryParse(args['w'] ?? '') ?? 0,
      srcHeight: int.tryParse(args['h'] ?? '') ?? 0,
      xOffset: int.tryParse(args['X'] ?? '') ?? 0,
      yOffset: int.tryParse(args['Y'] ?? '') ?? 0,
    );
  }

  /// Places [imageId] relative to the parent the Kitty keys `P`/`Q` name,
  /// offset by `H`/`V` cells. Returns the protocol error when it is rejected.
  /// [clears] is the manager's [GraphicsManager.clears] when the command
  /// arrived: a clear since then would have taken the placement, so there is
  /// none to make.
  String? _placeRelativeGraphics(
    GraphicsManager manager,
    int imageId,
    Map<String, String> args,
    int clears,
  ) {
    if (manager.clears != clears) return null;
    final result = manager.placeRelativeImage(
      imageId,
      parentImageId: int.tryParse(args['P'] ?? '') ?? 0,
      parentPlacementId: int.tryParse(args['Q'] ?? '') ?? 0,
      horizontalOffset: int.tryParse(args['H'] ?? '') ?? 0,
      verticalOffset: int.tryParse(args['V'] ?? '') ?? 0,
      cols: int.tryParse(args['c'] ?? '') ?? 0,
      rows: int.tryParse(args['r'] ?? '') ?? 0,
      z: int.tryParse(args['z'] ?? '') ?? 0,
      clientPlacementId: int.tryParse(args['p'] ?? '') ?? 0,
      srcX: int.tryParse(args['x'] ?? '') ?? 0,
      srcY: int.tryParse(args['y'] ?? '') ?? 0,
      srcWidth: int.tryParse(args['w'] ?? '') ?? 0,
      srcHeight: int.tryParse(args['h'] ?? '') ?? 0,
      xOffset: int.tryParse(args['X'] ?? '') ?? 0,
      yOffset: int.tryParse(args['Y'] ?? '') ?? 0,
    );
    return switch (result.error) {
      null => null,
      TerminalRelativePlacementError.parentImageNotFound =>
        'ENOPARENT: parent image not found',
      TerminalRelativePlacementError.parentPlacementNotFound =>
        'ENOPARENT: parent placement not found',
      TerminalRelativePlacementError.selfParent =>
        'EINVAL: placement cannot be its own parent',
      TerminalRelativePlacementError.cycle =>
        'ECYCLE: parent chain creates a cycle',
      TerminalRelativePlacementError.tooDeep =>
        'ETOODEEP: parent chain too deep',
    };
  }

  /// Handles a Kitty display command (`a=p`): a cell placement at the cursor,
  /// a virtual placement for Unicode placeholders (`U`), or a placement
  /// relative to a parent (`P`).
  ///
  /// The placement itself waits for earlier commands on the same image, so a
  /// display that follows a retransmission lands after it. The cursor moves
  /// now, before later output, from what is known about the image.
  void _placeStoredGraphics(Map<String, String> args) {
    final manager = _buffer.graphics;
    final virtualPlacement = _graphicsFlag(args['U']);
    final parentImageId = int.tryParse(args['P'] ?? '') ?? 0;
    // Kitty rejects a virtual relative placement before looking at the image.
    if (virtualPlacement && parentImageId > 0) {
      _scheduleGraphicsOperation(
        manager,
        args,
        () => _respondToGraphics(
          args,
          'EINVAL: virtual placement cannot refer to a parent',
        ),
      );
      return;
    }
    // a=p may address the image by number (`I=`) instead of id.
    final imageId = _resolveGraphicsImageId(manager, args);
    if (imageId == null) {
      // Kitty ignores a display command that names no image.
      if ((int.tryParse(args['I'] ?? '') ?? 0) > 0) {
        _respondToGraphics(args, 'ENOENT: image not found');
      }
      return;
    }
    bool imageExists() =>
        manager.imageById(imageId) != null || manager.hasPendingImage(imageId);

    if (virtualPlacement) {
      _scheduleGraphicsOperation(manager, args, () {
        if (!imageExists()) {
          _respondToGraphics(args, 'ENOENT: image not found', imageId: imageId);
          return;
        }
        // The screen and image are the ones the command named, not whatever
        // is current once earlier operations on the image have finished.
        manager.setVirtualPlacement(
          imageId,
          cols: int.tryParse(args['c'] ?? '') ?? 0,
          rows: int.tryParse(args['r'] ?? '') ?? 0,
          clientPlacementId: int.tryParse(args['p'] ?? '') ?? 0,
        );
        notifyListeners();
        _respondToGraphics(args, null, imageId: imageId);
      });
      return;
    }
    if (parentImageId > 0) {
      // The parent can belong to any image, so wait for every queued image
      // operation. A relative placement never moves the cursor.
      final clears = manager.clears;
      _scheduleGraphicsBarrier(manager, () {
        if (!imageExists()) {
          _respondToGraphics(args, 'ENOENT: image not found', imageId: imageId);
          return;
        }
        final error = _placeRelativeGraphics(manager, imageId, args, clears);
        notifyListeners();
        _respondToGraphics(args, error, imageId: imageId);
      });
      return;
    }

    if (!imageExists() && !manager.isImageTransmitting(imageId)) {
      _scheduleGraphicsOperation(
        manager,
        args,
        () => _respondToGraphics(
          args,
          'ENOENT: image not found',
          imageId: imageId,
        ),
      );
      return;
    }
    final anchor = _buffer.currentLine.createAnchor(_buffer.cursorX);
    manager.retainPendingPlacementAnchor(anchor);
    // Respect the no-cursor-movement policy (C=1); otherwise move past the
    // image so subsequent output does not overlap it.
    if (!_graphicsFlag(args['C'], one: true)) {
      _advanceGraphicsCursor(
        _buffer,
        _graphicsDisplaySpan(
          args,
          manager,
          manager.imageGeometry(imageId),
          column: _buffer.cursorX,
        ),
      );
    }
    _scheduleGraphicsOperation(manager, args, () {
      manager.releasePendingPlacementAnchor(anchor);
      if (!imageExists()) {
        anchor.dispose();
        _respondToGraphics(args, 'ENOENT: image not found', imageId: imageId);
        return;
      }
      if (!anchor.attached) {
        _respondToGraphics(args, null, imageId: imageId);
        return;
      }
      _placeImageWithDisplayArgs(manager, imageId, anchor, args);
      notifyListeners();
      _respondToGraphics(args, null, imageId: imageId);
    });
  }

  /// Handles a Kitty graphics delete command (`a=d`). Without this the image a
  /// client placed and then explicitly asked to remove (e.g. Copilot CLI closing
  /// its full-screen image viewer) would linger as a stale overlay behind later
  /// output.
  void _deleteGraphics(
    Map<String, String> args,
    _GraphicsDeletePosition position, {
    int? commandImageId,
  }) {
    final buffer = position.buffer;
    // Kitty `x`/`y` are 1-based cell coordinates in the cursor's (viewport)
    // space; translate the row into the absolute buffer coordinates placements
    // are tracked in.
    final x = int.tryParse(args['x'] ?? '');
    final y = int.tryParse(args['y'] ?? '');

    var what = args['d'] ?? 'a';
    var imageId = commandImageId ?? int.tryParse(args['i'] ?? '');
    // Delete-by-number (d=n/N): resolve the image number to its id and delete by
    // id, preserving the lower/upper free-data semantics.
    if (what == 'n' || what == 'N') {
      final number = int.tryParse(args['I'] ?? '');
      imageId ??=
          number == null ? null : buffer.graphics.imageIdForNumber(number);
      if (imageId == null) {
        return;
      }
      what = what == 'n' ? 'i' : 'I';
    }
    if ((what == 'i' || what == 'I') && imageId == null) {
      return;
    }

    final removed = buffer.graphics.deletePlacements(
      what: what,
      imageId: imageId,
      placementId: int.tryParse(args['p'] ?? ''),
      cursorCol: position.cursorCol,
      cursorRow: position.cursorRow,
      cellCol: x == null ? null : x - 1,
      cellRow: y == null ? null : (y - 1) + position.scrollBack,
      zIndex: int.tryParse(args['z'] ?? ''),
      // `d=r` names an image id range with `x` and `y` instead of a cell.
      rangeStart: x ?? 0,
      rangeEnd: y ?? 0,
      firstVisibleRow: position.scrollBack,
    );
    if (removed) {
      notifyListeners();
    }
  }

  void _setVirtualGraphicsPlacement(Map<String, String> args) {
    var imageId = int.tryParse(args['i'] ?? '');
    if (imageId == null) {
      final imageNumber = int.tryParse(args['I'] ?? '');
      if (imageNumber != null) {
        imageId = _buffer.graphics.imageIdForNumber(imageNumber);
      }
    }
    if (imageId == null) {
      return;
    }
    _buffer.graphics.setVirtualPlacement(
      imageId,
      cols: int.tryParse(args['c'] ?? '') ?? 0,
      rows: int.tryParse(args['r'] ?? '') ?? 0,
      clientPlacementId: int.tryParse(args['p'] ?? '') ?? 0,
    );
  }

  /// The reply a graphics command gets with [kittyGraphicsTransmissionReplies]
  /// off, or null for none: the replies the terminal sent before Kitty's
  /// acknowledgements were added, in the form it sent them. Queries,
  /// animation commands and disabled-graphics errors are answered whether or
  /// not they name an image; a transmission only for its image number or a
  /// storage failure; a placement or delete never.
  String? _multiplexedGraphicsReply(
    Map<String, String> args,
    String? error, {
    int? imageId,
  }) {
    final number = int.tryParse(args['I'] ?? '') ?? 0;
    String reply(List<String> control) =>
        '\x1b_G${control.join(',')};${error ?? 'OK'}\x1b\\';
    final echoed = <String>[
      if (args['i'] case final id? when id.isNotEmpty) 'i=$id',
      if (args['I'] case final n? when n.isNotEmpty) 'I=$n',
    ];
    if (error != null && error.startsWith('ENOTSUP')) {
      return reply(echoed);
    }
    switch (args['a'] ?? 't') {
      case 'q':
      case 'f':
      case 'c':
        return reply(echoed);
      case 'a':
        // Animation control has only ever answered a missing image.
        return error != null && error.startsWith('ENOENT')
            ? reply(echoed)
            : null;
      case 't':
      case 'T':
        if (error == null && number > 0 && imageId != null) {
          return reply(['I=$number', 'i=$imageId']);
        }
        return error != null && error.startsWith('ENOSPC')
            ? reply(echoed)
            : null;
      default:
        return null;
    }
  }

  /// Answers a query (`a=q`): the image is loaded and checked like a real
  /// transmission, then discarded. As in Kitty, a query without an image id
  /// gets no reply, and the reply carries only that id.
  void _respondToGraphicsQuery(Map<String, String> args, Uint8List data) {
    if (!kittyGraphicsTransmissionReplies) {
      // A multiplexer expects one reply for every query, as before.
      _respondToGraphics(args, _graphicsQueryError(args, data));
      return;
    }
    final imageId = int.tryParse(args['i'] ?? '') ?? 0;
    if (imageId <= 0) {
      return;
    }
    _respondToGraphics(
      {'i': '$imageId', if (args['q'] case final quiet?) 'q': quiet},
      _graphicsQueryError(args, data),
    );
  }

  String? _graphicsQueryError(Map<String, String> args, Uint8List data) {
    final error = kittyGraphicsTransmissionError(args);
    if (error != null) {
      return error;
    }
    if (data.isEmpty) {
      return 'EINVAL: missing image data';
    }
    var payload = data;
    if (args['o'] == 'z') {
      final inflated =
          inflateZlibData(data, maxBytes: _graphicsInflateLimit(args));
      if (inflated == null) {
        return 'EINVAL: invalid compressed data';
      }
      payload = inflated;
    }
    return kittyGraphicsPayloadError(
      _graphicsFormat(args),
      payload,
      width: int.tryParse(args['s'] ?? '') ?? 0,
      height: int.tryParse(args['v'] ?? '') ?? 0,
      deep: true,
    );
  }

  /// How far an `o=z` payload may inflate: raw pixels to exactly `s` x `v`
  /// pixels, which is all Kitty accepts, and anything else to the payload cap.
  int _graphicsInflateLimit(Map<String, String> args) {
    final format = _graphicsFormat(args);
    final width = int.tryParse(args['s'] ?? '') ?? 0;
    final height = int.tryParse(args['v'] ?? '') ?? 0;
    if ((format == kittyGraphicsFormatRgb ||
            format == kittyGraphicsFormatRgba) &&
        width > 0 &&
        height > 0) {
      final bytesPerPixel = format == kittyGraphicsFormatRgb ? 3 : 4;
      return min(width * height * bytesPerPixel, _maxGraphicsBytes);
    }
    return _maxGraphicsBytes;
  }

  int _graphicsFormat(Map<String, String> args) =>
      kittyGraphicsFormat(args, allowEncoded: true) ?? kittyGraphicsFormatRgba;

  /// Moves the cursor past an image placed at it, as Kitty does for `C=0`: to
  /// the cell right of the image on its last row, or to the start of the next
  /// row when the image reaches the right edge. Rows past the bottom margin
  /// scroll, so consecutive images never overlap.
  void _advanceGraphicsCursor(Buffer buffer, ({int cols, int rows}) span) {
    final int startX = min(buffer.cursorX, buffer.viewWidth - 1);
    final int targetX = startX + max(0, span.cols);
    final wraps = targetX >= buffer.viewWidth;
    final requestedRows = max(0, span.rows - 1) + (wraps ? 1 : 0);
    // The row count comes from the program and may be huge. Allow enough
    // moves to reach the bottom of the scroll region, then at most one
    // screen of scrolling, which clears everything visible anyway.
    final rowsBeforeScroll = buffer.isInVerticalMargin
        ? max(0, buffer.marginBottom - buffer.cursorY)
        : 0;
    final moves = min(requestedRows, rowsBeforeScroll + buffer.viewHeight);
    for (var i = 0; i < moves; i++) {
      buffer.index();
    }
    buffer.setCursorX(wraps ? 0 : targetX);
  }

  /// The cells an image covers as it is painted, to move the cursor past it:
  /// an explicit `c`/`r` span, the other side following the source aspect
  /// ratio, or its natural pixel size scaled down to fit the row, with the
  /// in-cell offset applied as [terminalImageSpanSize] applies it.
  /// [geometry] is the image's source size and the size its pixels are kept
  /// at, which the painter sizes it in; null when unknown.
  ({int cols, int rows}) _graphicsDisplaySpan(
    Map<String, String> args,
    GraphicsManager manager,
    ({int sourceWidth, int sourceHeight, int width, int height})? geometry, {
    required int column,
  }) {
    final cols = max(0, int.tryParse(args['c'] ?? '') ?? 0);
    final rows = max(0, int.tryParse(args['r'] ?? '') ?? 0);
    if (cols > 0 && rows > 0) {
      return (cols: cols, rows: rows);
    }
    final crop = geometry == null
        ? null
        : _graphicsSourceRect(
            args, geometry.sourceWidth, geometry.sourceHeight);
    if (crop == null) {
      return (cols: cols, rows: max(1, rows));
    }
    // The crop is in source pixels; the painter draws it from the kept ones.
    final source = (
      width: crop.width * geometry!.width / geometry.sourceWidth,
      height: crop.height * geometry.height / geometry.sourceHeight,
    );
    final cellWidth = manager.cellPixelWidth;
    final cellHeight = manager.cellPixelHeight;
    final double xOffset = (int.tryParse(args['X'] ?? '') ?? 0)
        .toDouble()
        .clamp(0.0, max(0.0, cellWidth - 1));
    final double yOffset = (int.tryParse(args['Y'] ?? '') ?? 0)
        .toDouble()
        .clamp(0.0, max(0.0, cellHeight - 1));
    // The cells the image covers as it is painted: the offset moves it
    // inside the first cell, and shrinks an explicit span rather than
    // growing past it.
    final size = terminalImageSpanSize(
      cols: cols,
      rows: rows,
      xOffset: xOffset,
      yOffset: yOffset,
      sourceWidth: source.width,
      sourceHeight: source.height,
      cellWidth: cellWidth,
      cellHeight: cellHeight,
      availableColumns: max(1, buffer.viewWidth - column),
    );
    int cells(double offset, double pixels, double cell) =>
        pixels.isFinite && pixels > 0
            ? max(1, ((offset + pixels) / cell).ceil())
            : 1;
    return (
      cols: cols > 0 ? cols : cells(xOffset, size.width, cellWidth),
      rows: rows > 0 ? rows : cells(yOffset, size.height, cellHeight),
    );
  }

  /// The geometry of an image arriving with [args], from its source size
  /// [dimensions]: it is kept at the size its decode will have.
  ({int sourceWidth, int sourceHeight, int width, int height})?
      _graphicsTransmissionGeometry(
    Map<String, String> args,
    ({int width, int height})? dimensions,
  ) {
    if (dimensions == null) return null;
    final kept = terminalDecodedImageSize(
      dimensions.width,
      dimensions.height,
      format: _graphicsFormat(args),
    );
    return (
      sourceWidth: dimensions.width,
      sourceHeight: dimensions.height,
      width: kept.width,
      height: kept.height,
    );
  }

  /// The source rectangle `x`/`y`/`w`/`h` select within an image of
  /// [width] x [height] pixels, intersected with the image before it is sized,
  /// as Kitty does, so a crop is never stretched to the full image size.
  ({double width, double height})? _graphicsSourceRect(
    Map<String, String> args,
    int width,
    int height,
  ) {
    if (width <= 0 || height <= 0) {
      return null;
    }
    final x = (int.tryParse(args['x'] ?? '') ?? 0).clamp(0, width);
    final y = (int.tryParse(args['y'] ?? '') ?? 0).clamp(0, height);
    final requestedWidth = int.tryParse(args['w'] ?? '') ?? 0;
    final requestedHeight = int.tryParse(args['h'] ?? '') ?? 0;
    final sourceWidth =
        requestedWidth > 0 ? min(requestedWidth, width - x) : width - x;
    final sourceHeight =
        requestedHeight > 0 ? min(requestedHeight, height - y) : height - y;
    if (sourceWidth <= 0 || sourceHeight <= 0) {
      return null;
    }
    return (width: sourceWidth.toDouble(), height: sourceHeight.toDouble());
  }

  /// Whether placing a transmission needs its payload's pixel size, read from
  /// its header, to move the cursor: unless both cell spans are explicit.
  bool _graphicsDisplayNeedsPayloadDimensions(Map<String, String> args) {
    final explicitRows = int.tryParse(args['r'] ?? '') ?? 0;
    final columns = int.tryParse(args['c'] ?? '') ?? 0;
    final rawWidth = int.tryParse(args['s'] ?? '') ?? 0;
    final rawHeight = int.tryParse(args['v'] ?? '') ?? 0;
    return !(explicitRows > 0 && columns > 0) &&
        (rawWidth <= 0 || rawHeight <= 0);
  }

  ({int width, int height})? _graphicsPayloadDimensionsForDisplay(
    Map<String, String> args,
    Uint8List data,
    _GraphicsPreinflation? preinflation,
  ) {
    if (preinflation == null) {
      return _graphicsPayloadDimensions(args, data);
    }
    final payload = preinflation.payload;
    return payload == null
        ? null
        : _graphicsPayloadDimensions(args, payload, payloadIsInflated: true);
  }

  ({int width, int height})? _graphicsPayloadDimensions(
    Map<String, String> args,
    Uint8List data, {
    bool payloadIsInflated = false,
  }) {
    final rawWidth = int.tryParse(args['s'] ?? '') ?? 0;
    final rawHeight = int.tryParse(args['v'] ?? '') ?? 0;
    if (rawWidth > 0 && rawHeight > 0) {
      return (width: rawWidth, height: rawHeight);
    }

    var payload = data;
    if (!payloadIsInflated && args['o'] == 'z') {
      final inflated =
          inflateZlibData(data, maxBytes: _graphicsInflateLimit(args));
      if (inflated == null) {
        return null;
      }
      payload = inflated;
    }
    if (_looksLikePng(payload) && payload.length >= 24) {
      final width = _readGraphicsUint32(payload, 16);
      final height = _readGraphicsUint32(payload, 20);
      return width > 0 && height > 0 ? (width: width, height: height) : null;
    }
    if (payload.length >= 10 &&
        payload[0] == 0x47 &&
        payload[1] == 0x49 &&
        payload[2] == 0x46) {
      final width = payload[6] | (payload[7] << 8);
      final height = payload[8] | (payload[9] << 8);
      return width > 0 && height > 0 ? (width: width, height: height) : null;
    }
    final jpegDimensions = _graphicsJpegDimensions(payload);
    if (jpegDimensions != null) {
      return jpegDimensions;
    }
    return null;
  }

  ({int width, int height})? _graphicsJpegDimensions(Uint8List data) {
    if (data.length < 4 || data[0] != 0xFF || data[1] != 0xD8) {
      return null;
    }
    var offset = 2;
    while (offset + 3 < data.length) {
      while (offset < data.length && data[offset] != 0xFF) {
        offset += 1;
      }
      while (offset < data.length && data[offset] == 0xFF) {
        offset += 1;
      }
      if (offset >= data.length) {
        return null;
      }
      final marker = data[offset++];
      if (marker == 0xD9 || marker == 0xDA) {
        return null;
      }
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8)) {
        continue;
      }
      if (offset + 1 >= data.length) {
        return null;
      }
      final segmentLength = (data[offset] << 8) | data[offset + 1];
      if (segmentLength < 2 || offset + segmentLength > data.length) {
        return null;
      }
      if (_isGraphicsJpegStartOfFrame(marker) && segmentLength >= 7) {
        final height = (data[offset + 3] << 8) | data[offset + 4];
        final width = (data[offset + 5] << 8) | data[offset + 6];
        return width > 0 && height > 0 ? (width: width, height: height) : null;
      }
      offset += segmentLength;
    }
    return null;
  }

  bool _isGraphicsJpegStartOfFrame(int marker) =>
      marker >= 0xC0 &&
      marker <= 0xCF &&
      marker != 0xC4 &&
      marker != 0xC8 &&
      marker != 0xCC;

  int _readGraphicsUint32(Uint8List data, int offset) =>
      (data[offset] << 24) |
      (data[offset + 1] << 16) |
      (data[offset + 2] << 8) |
      data[offset + 3];

  bool _graphicsResponseSuppressed(
    Map<String, String> args, {
    required bool success,
  }) {
    final generation = _graphicsCommandGeneration[args];
    if (generation != null && generation != _programGeneration) {
      return true;
    }
    // Kitty silences OK for any non-zero q and errors for anything above 1.
    final quiet = int.tryParse(args['q'] ?? '') ?? 0;
    return success ? quiet >= 1 : quiet >= 2;
  }

  bool _looksLikePng(Uint8List data) =>
      data.length >= 8 &&
      data[0] == 0x89 &&
      data[1] == 0x50 &&
      data[2] == 0x4E &&
      data[3] == 0x47 &&
      data[4] == 0x0D &&
      data[5] == 0x0A &&
      data[6] == 0x1A &&
      data[7] == 0x0A;

  int? _kittyPlaceholderDiacriticValue(int char) =>
      _kittyPlaceholderDiacriticIndex[char];
}

/// Unicode code point used by Kitty graphics placeholder mode.
const kittyGraphicsPlaceholderCodePoint = 0x10EEEE;

/// Reverse lookup from a placeholder diacritic code point to its row/column
/// index. Placeholder-protocol clients (e.g. Copilot CLI) re-emit their full
/// placeholder grid on essentially every frame, so this O(1) map replaces a
/// linear scan of [_kittyPlaceholderDiacritics] for each placeholder cell.
final Map<int, int> _kittyPlaceholderDiacriticIndex = {
  for (var i = 0; i < _kittyPlaceholderDiacritics.length; i++)
    _kittyPlaceholderDiacritics[i]: i,
};

const _kittyPlaceholderDiacritics = <int>[
  0x0305,
  0x030D,
  0x030E,
  0x0310,
  0x0312,
  0x033D,
  0x033E,
  0x033F,
  0x0346,
  0x034A,
  0x034B,
  0x034C,
  0x0350,
  0x0351,
  0x0352,
  0x0357,
  0x035B,
  0x0363,
  0x0364,
  0x0365,
  0x0366,
  0x0367,
  0x0368,
  0x0369,
  0x036A,
  0x036B,
  0x036C,
  0x036D,
  0x036E,
  0x036F,
  0x0483,
  0x0484,
  0x0485,
  0x0486,
  0x0487,
  0x0592,
  0x0593,
  0x0594,
  0x0595,
  0x0597,
  0x0598,
  0x0599,
  0x059C,
  0x059D,
  0x059E,
  0x059F,
  0x05A0,
  0x05A1,
  0x05A8,
  0x05A9,
  0x05AB,
  0x05AC,
  0x05AF,
  0x05C4,
  0x0610,
  0x0611,
  0x0612,
  0x0613,
  0x0614,
  0x0615,
  0x0616,
  0x0617,
  0x0657,
  0x0658,
  0x0659,
  0x065A,
  0x065B,
  0x065D,
  0x065E,
  0x06D6,
  0x06D7,
  0x06D8,
  0x06D9,
  0x06DA,
  0x06DB,
  0x06DC,
  0x06DF,
  0x06E0,
  0x06E1,
  0x06E2,
  0x06E4,
  0x06E7,
  0x06E8,
  0x06EB,
  0x06EC,
  0x0730,
  0x0732,
  0x0733,
  0x0735,
  0x0736,
  0x073A,
  0x073D,
  0x073F,
  0x0740,
  0x0741,
  0x0743,
  0x0745,
  0x0747,
  0x0749,
  0x074A,
  0x07EB,
  0x07EC,
  0x07ED,
  0x07EE,
  0x07EF,
  0x07F0,
  0x07F1,
  0x07F3,
  0x0816,
  0x0817,
  0x0818,
  0x0819,
  0x081B,
  0x081C,
  0x081D,
  0x081E,
  0x081F,
  0x0820,
  0x0821,
  0x0822,
  0x0823,
  0x0825,
  0x0826,
  0x0827,
  0x0829,
  0x082A,
  0x082B,
  0x082C,
  0x082D,
  0x0951,
  0x0953,
  0x0954,
  0x0F82,
  0x0F83,
  0x0F86,
  0x0F87,
  0x135D,
  0x135E,
  0x135F,
  0x17DD,
  0x193A,
  0x1A17,
  0x1A75,
  0x1A76,
  0x1A77,
  0x1A78,
  0x1A79,
  0x1A7A,
  0x1A7B,
  0x1A7C,
  0x1B6B,
  0x1B6D,
  0x1B6E,
  0x1B6F,
  0x1B70,
  0x1B71,
  0x1B72,
  0x1B73,
  0x1CD0,
  0x1CD1,
  0x1CD2,
  0x1CDA,
  0x1CDB,
  0x1CE0,
  0x1DC0,
  0x1DC1,
  0x1DC3,
  0x1DC4,
  0x1DC5,
  0x1DC6,
  0x1DC7,
  0x1DC8,
  0x1DC9,
  0x1DCB,
  0x1DCC,
  0x1DD1,
  0x1DD2,
  0x1DD3,
  0x1DD4,
  0x1DD5,
  0x1DD6,
  0x1DD7,
  0x1DD8,
  0x1DD9,
  0x1DDA,
  0x1DDB,
  0x1DDC,
  0x1DDD,
  0x1DDE,
  0x1DDF,
  0x1DE0,
  0x1DE1,
  0x1DE2,
  0x1DE3,
  0x1DE4,
  0x1DE5,
  0x1DE6,
  0x1DFE,
  0x20D0,
  0x20D1,
  0x20D4,
  0x20D5,
  0x20D6,
  0x20D7,
  0x20DB,
  0x20DC,
  0x20E1,
  0x20E7,
  0x20E9,
  0x20F0,
  0x2CEF,
  0x2CF0,
  0x2CF1,
  0x2DE0,
  0x2DE1,
  0x2DE2,
  0x2DE3,
  0x2DE4,
  0x2DE5,
  0x2DE6,
  0x2DE7,
  0x2DE8,
  0x2DE9,
  0x2DEA,
  0x2DEB,
  0x2DEC,
  0x2DED,
  0x2DEE,
  0x2DEF,
  0x2DF0,
  0x2DF1,
  0x2DF2,
  0x2DF3,
  0x2DF4,
  0x2DF5,
  0x2DF6,
  0x2DF7,
  0x2DF8,
  0x2DF9,
  0x2DFA,
  0x2DFB,
  0x2DFC,
  0x2DFD,
  0x2DFE,
  0x2DFF,
  0xA66F,
  0xA67C,
  0xA67D,
  0xA6F0,
  0xA6F1,
  0xA8E0,
  0xA8E1,
  0xA8E2,
  0xA8E3,
  0xA8E4,
  0xA8E5,
];

class _PendingKittyPlaceholder {
  _PendingKittyPlaceholder({
    required this.foreground,
    required this.underlineColor,
    required this.anchor,
    required _PendingKittyPlaceholder? previous,
  }) {
    final sameImage = previous != null &&
        previous.foreground == foreground &&
        previous.underlineColor == underlineColor;
    final continuesRow = sameImage &&
        identical(previous.anchor.line, anchor.line) &&
        previous.anchor.x == anchor.x - 1;
    row = continuesRow ? previous.row : 0;
    col = continuesRow ? previous.col + 1 : 0;
    // The MonkeyMux screen model, which must find the same image, carries the
    // high byte over from any earlier cell of the image.
    highByte = sameImage ? previous.highByte : 0;
  }

  final int foreground;
  final int underlineColor;
  final CellAnchor anchor;
  late int row;
  late int col;
  late int highByte;
  var _diacriticCount = 0;
  TerminalImagePlaceholder? _placeholder;

  int get imageIdBitWidth =>
      (foreground & CellColor.typeMask) == CellColor.rgb ? 24 : 8;

  int get imageId {
    final lowBits = foreground & CellColor.valueMask;
    final low = imageIdBitWidth == 8 ? lowBits & 0xFF : lowBits;
    return low | (highByte << 24);
  }

  void bind(TerminalImagePlaceholder placeholder) {
    _placeholder = placeholder;
  }

  void addDiacritic(int value) {
    switch (_diacriticCount) {
      case 0:
        if (value != row) {
          col = 0;
        }
        row = value;
        break;
      case 1:
        col = value;
        break;
      case 2:
        highByte = value;
        break;
    }
    _diacriticCount += 1;
    final placeholder = _placeholder;
    if (placeholder != null) {
      placeholder.updateMetadata(
        imageId: imageId,
        imageIdBitWidth: imageIdBitWidth,
        row: row,
        col: col,
      );
    }
  }
}
