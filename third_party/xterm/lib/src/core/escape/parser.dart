import 'package:xterm/src/core/cell.dart';
import 'package:xterm/src/core/color.dart';
import 'package:xterm/src/core/escape/handler.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/utils/ascii.dart';
import 'package:xterm/src/utils/byte_consumer.dart';
import 'package:xterm/src/utils/char_code.dart';
import 'package:xterm/src/utils/lookup_table.dart';

/// [EscapeParser] translates control characters and escape sequences into
/// function calls that the terminal can handle.
///
/// Design goals:
///  * Zero object allocation during processing.
///  * No internal state. Same input will always produce same output.
class EscapeParser {
  final EscapeHandler handler;
  final BulkAsciiEscapeHandler? _bulkAsciiHandler;

  EscapeParser(this.handler)
      : _bulkAsciiHandler = handler is BulkAsciiEscapeHandler
            ? handler as BulkAsciiEscapeHandler
            : null;

  final _queue = ByteConsumer();

  /// Hard caps on buffered string-sequence sizes so a malformed or unterminated
  /// OSC, DCS, or APC stream cannot grow unboundedly in memory. Once exceeded,
  /// the parser discards bytes incrementally until the sequence terminates or
  /// aborts.
  static const int _maxOscLength = 4 * 1024 * 1024;
  static const int _maxOscParams = 1024;
  static const int _maxDcsLength = 64 * 1024;
  static const int _maxApcArgsLength = 64 * 1024;
  // One byte past `maxTerminalGraphicsPayloadBytes` (16 MiB) so an oversized
  // Kitty graphics payload stops allocating immediately while still letting
  // `Terminal.graphicsDataChunk` detect `> 16 MiB` and reply `EFBIG`.
  static const int _maxApcPayloadBytes = 16 * 1024 * 1024 + 1;

  _StringSeqState _stringState = _StringSeqState.none;
  bool _stringOverflowed = false;
  int _stringLength = 0;

  // Incremental OSC buffers.
  final _osc = <String>[];
  final _oscParam = StringBuffer();

  // Incremental DCS buffers.
  int _dcsKind = 0;
  final _dcsBody = StringBuffer();

  // Incremental Kitty graphics APC buffers.
  Map<String, String> _apcArgs = <String, String>{};
  final _apcKey = StringBuffer();
  final _apcValue = StringBuffer();
  bool _apcInKey = true;
  List<int> _apcPayload = <int>[];
  int _apcB64Acc = 0;
  int _apcB64Bits = 0;

  void write(String chunk) {
    _queue.unrefConsumedBlocks();
    _queue.add(chunk);
    _process();
  }

  /// Drops a sequence still waiting for the rest of its bytes, so the next
  /// [write] starts in the ground state.
  void reset() {
    _queue.reset();
    _resetStringState();
  }

  void _resetStringState() {
    _stringState = _StringSeqState.none;
    _stringOverflowed = false;
    _stringLength = 0;
    _osc.clear();
    _oscParam.clear();
    _dcsKind = 0;
    _dcsBody.clear();
    _apcArgs = <String, String>{};
    _apcKey.clear();
    _apcValue.clear();
    _apcInKey = true;
    _apcPayload = <int>[];
    _apcB64Acc = 0;
    _apcB64Bits = 0;
  }

  void _process() {
    final bulkHandler = _bulkAsciiHandler;
    while (_queue.isNotEmpty) {
      if (_stringState != _StringSeqState.none) {
        if (!_continueStringSequence()) {
          return;
        }
        continue;
      }
      if (bulkHandler != null &&
          _queue.consumeAsciiRun(bulkHandler.writeAsciiRun)) {
        continue;
      }
      final tokenBegin = _queue.totalConsumed;
      final char = _queue.consume();

      if (char >= 0x20 && char <= 0x7E) {
        handler.writeChar(char);
      } else if (char == Ascii.ESC) {
        final processed = _processEscape();
        if (!processed) {
          _queue.rollback(_queue.totalConsumed - tokenBegin);
          return;
        }
      } else {
        _processChar(char);
      }
    }
  }

  void _processChar(int char) {
    if (char > _sbcHandlers.maxIndex) {
      handler.writeChar(char);
      return;
    }

    final sbcHandler = _sbcHandlers[char];
    if (sbcHandler == null) {
      handler.unkownEscape(char);
      return;
    }

    sbcHandler();
  }

  /// Processes a sequence of characters that starts with an escape character.
  /// Returns [true] if the sequence was processed, [false] if it was not.
  bool _processEscape() {
    if (_queue.isEmpty) return false;

    final escapeChar = _queue.consume();

    // ECMA-48/VT500: ESC re-enters the escape state from anywhere, so `ESC ESC`
    // abandons the first introducer and starts a fresh sequence rather than
    // consuming the second ESC as this sequence's final byte. Roll it back so
    // the main loop dispatches it; without this a stray or duplicated ESC makes
    // the whole following sequence (e.g. `ESC ESC ] 8 ; id=...`) render as
    // literal text.
    if (escapeChar == Ascii.ESC) {
      _queue.rollback();
      return true;
    }

    final escapeHandler = _escHandlers[escapeChar];

    if (escapeHandler == null) {
      handler.unkownEscape(escapeChar);
      return true;
    }

    return escapeHandler();
  }

  /// Consumes the terminator of a string sequence (OSC/DCS/APC/SOS/PM) once its
  /// leading ESC has already been consumed.
  ///
  /// Returns [_SeqParse.complete] for a full ST (`ESC \`), [_SeqParse.incomplete]
  /// when the byte after ESC has not arrived yet, and [_SeqParse.aborted] for
  /// any other byte — in which case the ESC is rolled back so it can start a new
  /// sequence, as ECMA-48 requires.
  _SeqParse _consumeStringTerminator() {
    if (_queue.isEmpty) return _SeqParse.incomplete;
    if (_queue.peek() == Ascii.backslash) {
      _queue.consume();
      return _SeqParse.complete;
    }
    _queue.rollback();
    return _SeqParse.aborted;
  }

  late final _sbcHandlers = FastLookupTable<_SbcHandler>({
    0x07: handler.bell,
    0x08: handler.backspaceReturn,
    0x09: handler.tab,
    0x0a: handler.lineFeed,
    0x0b: handler.lineFeed,
    0x0c: handler.lineFeed,
    0x0d: handler.carriageReturn,
    0x0e: handler.shiftOut,
    0x0f: handler.shiftIn,
  });

  late final _escHandlers = FastLookupTable<_EscHandler>({
    '['.charCode: _escHandleCSI,
    ']'.charCode: _escHandleOSC,
    '7'.charCode: _escHandleSaveCursor,
    '8'.charCode: _escHandleRestoreCursor,
    'D'.charCode: _escHandleIndex,
    'E'.charCode: _escHandleNextLine,
    'H'.charCode: _escHandleTabSet,
    'M'.charCode: _escHandleReverseIndex,
    'P'.charCode: _escHandleDCS, // DCS - XTGETTCAP (others skipped to ST)
    'X'.charCode: _skipPrivacyString, // SOS - ignored
    '^'.charCode: _skipPrivacyString, // PM - ignored
    'c'.charCode: _escHandleFullReset, // RIS - Reset to Initial State
    // '#'.charCode: _unsupportedHandler,
    '('.charCode: _escHandleDesignateCharset0, //  SCS - G0
    ')'.charCode: _escHandleDesignateCharset1, //  SCS - G1
    '_'.charCode: _escHandleAPC, // APC - Kitty graphics protocol
    '*'.charCode: _escHandleDesignateCharset2, //  SCS - G2 (vt220)
    '+'.charCode: _escHandleDesignateCharset3, //  SCS - G3 (vt220)
    '>'.charCode: _escHandleResetAppKeypadMode, // Normal Keypad (DECKPNM)
    '='.charCode: _escHandleSetAppKeypadMode, // Application Keypad (DECKPAM)
  });

  /// `ESC 7` Save Cursor (DECSC)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_a7/
  bool _escHandleSaveCursor() {
    handler.saveCursor();
    return true;
  }

  /// `ESC 8` Restore Cursor (DECRC)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_a8/
  bool _escHandleRestoreCursor() {
    handler.restoreCursor();
    return true;
  }

  /// `ESC D` Index (IND)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_cd/
  bool _escHandleIndex() {
    handler.index();
    return true;
  }

  /// `ESC E` Next Line (NEL)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_ce/
  bool _escHandleNextLine() {
    handler.nextLine();
    return true;
  }

  /// `ESC H` Horizontal Tab Set (HTS)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_ch/
  bool _escHandleTabSet() {
    handler.setTapStop();
    return true;
  }

  /// `ESC M` Reverse Index (RI)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_cm/
  bool _escHandleReverseIndex() {
    handler.reverseIndex();
    return true;
  }

  /// `ESC c` Reset to Initial State (RIS)
  ///
  /// The first half of what `/usr/bin/reset` writes (`rs1`). Dropping it left
  /// `reset` clearing nothing, so a terminal left in a broken state by a
  /// crashed full-screen program stayed broken.
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_cc/
  bool _escHandleFullReset() {
    handler.fullReset();
    return true;
  }

  /// `ESC ( / ) / * / +  <name>` Designate character set (SCS).
  ///
  /// An ESC in the name slot re-enters the escape state instead of being taken
  /// as the charset name, so a stray or duplicated ESC cannot swallow the
  /// introducer of the sequence that follows.
  bool _escHandleDesignateCharset(int g) {
    if (_queue.isEmpty) return false;
    final name = _queue.consume();
    if (name == Ascii.ESC) {
      _queue.rollback();
      return true;
    }
    handler.designateCharset(g, name);
    return true;
  }

  bool _escHandleDesignateCharset0() => _escHandleDesignateCharset(0);

  bool _escHandleDesignateCharset1() => _escHandleDesignateCharset(1);

  /// `ESC * <name>` Designate G2 Character Set (SCS)
  bool _escHandleDesignateCharset2() => _escHandleDesignateCharset(2);

  /// `ESC + <name>` Designate G3 Character Set (SCS)
  bool _escHandleDesignateCharset3() => _escHandleDesignateCharset(3);

  /// `ESC =` Set Application Keypad Mode (DECKPAM)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_x3d_equals/
  bool _escHandleSetAppKeypadMode() {
    handler.setAppKeypadMode(true);
    return true;
  }

  /// `ESC >` Reset Application Keypad Mode (DECKPNM)
  ///
  /// https://terminalguide.namepad.de/seq/a_esc_x3c_greater_than/
  bool _escHandleResetAppKeypadMode() {
    handler.setAppKeypadMode(false);
    return true;
  }

  bool _escHandleCSI() {
    final result = _consumeCsi();
    if (result == _SeqParse.incomplete) return false;
    for (final control in _csiControls) {
      _processChar(control);
    }
    if (result == _SeqParse.aborted) return true;

    if (_csi.finalByte == Ascii.u && _handleKittyKeyboardProtocol()) {
      return true;
    }

    final isPlain = _csi.prefix == null && _csi.intermediate == null;
    final csiHandler =
        isPlain || _hasPrivateForm() ? _csiHandlers[_csi.finalByte] : null;

    if (csiHandler == null) {
      handler.unknownCSI(_csi.finalByte);
    } else {
      csiHandler();
    }

    return true;
  }

  /// Whether the last parsed CSI, which carries a private prefix or an
  /// intermediate byte, may go to the handler of its final byte. Such a form is
  /// a different sequence that only shares that byte, so by default it is
  /// unknown. Run as the plain one, `CSI ? 2 ; 1 ; 0 S` (XTSMGRAPHICS) would
  /// scroll two rows, and `CSI > 4 ; 2 m` (XTMODKEYS), which TUIs send on
  /// startup, would leave all later text underlined.
  bool _hasPrivateForm() {
    switch (_csi.finalByte) {
      // DECRQM, DECSTR, DECRQCRA and XTCHECKSUM. These handlers and the next
      // ones tell the forms apart themselves.
      case Ascii.p:
      case Ascii.y:
        return true;
      // DA2, DA3, DECXCPR and XTVERSION.
      case Ascii.c:
      case Ascii.n:
      case Ascii.q:
        return _csi.intermediate == null;
      // A resize from the host is the only private window operation.
      case Ascii.t:
        return _csi.prefix == Ascii.questionMark &&
            _csi.intermediate == null &&
            _csi.params.firstOrNull == 8;
      // DECSET, DECRST, and DECSED and DECSEL, which erase like ED and EL
      // because no character is ever protected.
      case Ascii.h:
      case Ascii.l:
      case Ascii.J:
      case Ascii.K:
        return _csi.prefix == Ascii.questionMark && _csi.intermediate == null;
      default:
        return false;
    }
  }

  bool _handleKittyKeyboardProtocol() {
    final flags = _csi.params.isEmpty ? 0 : _csi.params[0];
    final mode = _csi.params.length > 1 ? _csi.params[1] : 1;
    switch (_csi.prefix) {
      case Ascii.equal:
        handler.setKittyKeyboardFlags(flags, mode);
        return true;
      case Ascii.greaterThan:
        handler.pushKittyKeyboardFlags(flags);
        return true;
      case Ascii.lessThan:
        handler.popKittyKeyboardFlags(flags == 0 ? 1 : flags);
        return true;
      case Ascii.questionMark:
        handler.sendKittyKeyboardFlags();
        return true;
      default:
        return false;
    }
  }

  /// The last parsed [_Csi]. This is a mutable singletion by design to reduce
  /// object allocations.
  final _csi = _Csi(finalByte: 0, params: []);

  /// C0 controls met inside the last parsed CSI. Like xterm and the MonkeyMux
  /// screen model they execute as if they preceded it, once the sequence is
  /// known to be complete: a sequence split across writes is parsed again
  /// from its start, which would otherwise run them twice.
  final _csiControls = <int>[];

  /// Parse a CSI from the head of the queue. Returns [_SeqParse.incomplete] if
  /// the CSI isn't complete and [_SeqParse.aborted] if ESC, CAN or SUB cut it short.
  /// After a CSI is successfully parsed, [_csi] is updated.
  _SeqParse _consumeCsi() {
    if (_queue.isEmpty) {
      return _SeqParse.incomplete;
    }

    _csi.params.clear();
    _csi.subParams.clear();
    _csiControls.clear();

    // test whether the csi is a `CSI ? Ps ...` or `CSI Ps ...`
    final prefix = _queue.peek();
    if (prefix >= Ascii.lessThan && prefix <= Ascii.questionMark) {
      _csi.prefix = prefix;
      _queue.consume();
    } else {
      _csi.prefix = null;
    }

    _csi.intermediate = null;

    var param = 0;
    var hasParam = false;
    var pendingEmptyParam = false;
    // Sub-parameters of the parameter currently being parsed, populated once a
    // `:` is seen. `null` while the current parameter has no sub-parameters.
    List<int>? sub;
    // Cap the number of (sub-)parameters to avoid unbounded memory growth from
    // malformed sequences such as `CSI 1;1;1;...m`, matching kterm.dart.
    const maxParams = 256;

    void commitParam({bool emptyAsZero = false}) {
      if (sub != null) {
        if (sub!.length < maxParams) sub!.add(param);
      } else if ((hasParam || emptyAsZero) && _csi.params.length < maxParams) {
        _csi.params.add(param);
        _csi.subParams.add(const []);
      }
      param = 0;
      hasParam = false;
      pendingEmptyParam = false;
      sub = null;
    }

    while (true) {
      // The sequence isn't completed, just ignore it.
      if (_queue.isEmpty) {
        return _SeqParse.incomplete;
      }

      final char = _queue.consume();

      // ESC aborts the CSI and starts a new sequence. Without this the ESC
      // falls into the intermediate-byte range below and is silently absorbed,
      // letting a truncated CSI swallow the sequence that follows it.
      if (char == Ascii.ESC) {
        _queue.rollback();
        return _SeqParse.aborted;
      }

      // CAN and SUB cancel the sequence and return to ground state. Unlike
      // ESC, the cancellation byte is consumed rather than reprocessed.
      if (char == Ascii.CAN || char == Ascii.SUB) {
        return _SeqParse.aborted;
      }

      if (char < 0x20) {
        _csiControls.add(char);
        continue;
      }

      if (char == Ascii.semicolon) {
        commitParam(emptyAsZero: true);
        pendingEmptyParam = true;
        continue;
      }

      if (char == Ascii.colon) {
        // The first `:` promotes the accumulated value to the primary parameter
        // and begins collecting sub-parameters; subsequent `:` push the next
        // sub-parameter value.
        if (sub == null) {
          if (_csi.params.length < maxParams) {
            sub = <int>[];
            _csi.params.add(param);
            _csi.subParams.add(sub!);
          }
        } else if (sub!.length < maxParams) {
          sub!.add(param);
        }
        param = 0;
        hasParam = true;
        pendingEmptyParam = false;
        continue;
      }

      if (char >= Ascii.num0 && char <= Ascii.num9) {
        hasParam = true;
        pendingEmptyParam = false;
        // Saturate before integer overflow can turn a count or position negative.
        param = (param * 10 + char - Ascii.num0).clamp(0, 0x7fffffff);
        continue;
      }

      if (char < Ascii.num0) {
        // Intermediate byte (0x20-0x2F). Only the last one is retained; it
        // disambiguates finals such as `p` (DECRQM `$p` vs DECSTR `!p`).
        _csi.intermediate = char;
        continue;
      }

      if (char >= Ascii.atSign && char <= Ascii.tilde) {
        commitParam(emptyAsZero: pendingEmptyParam);

        _csi.finalByte = char;
        return _SeqParse.complete;
      }
    }
  }

  late final _csiHandlers = FastLookupTable<_CsiHandler>({
    '`'.codeUnitAt(0): _csiHandleCursorHorizontalAbsolute,
    'a'.codeUnitAt(0): _csiHandleCursorForward,
    'b'.codeUnitAt(0): _csiHandleRepeatPreviousCharacter,
    'c'.codeUnitAt(0): _csiHandleSendDeviceAttributes,
    'd'.codeUnitAt(0): _csiHandleLinePositionAbsolute,
    'e'.codeUnitAt(0): _csiHandleCursorDown,
    'f'.codeUnitAt(0): _csiHandleCursorPosition,
    'g'.codeUnitAt(0): _csiHandelClearTabStop,
    'h'.codeUnitAt(0): _csiHandleMode,
    'l'.codeUnitAt(0): _csiHandleMode,
    'm'.codeUnitAt(0): _csiHandleSgr,
    'n'.codeUnitAt(0): _csiHandleDeviceStatusReport,
    'q'.codeUnitAt(0): _csiHandleRequestTerminalVersion,
    'p'.codeUnitAt(0): _csiHandleRequestMode,
    'r'.codeUnitAt(0): _csiHandleSetMargins,
    's'.codeUnitAt(0): _csiHandleSaveCursor,
    'u'.codeUnitAt(0): _csiHandleRestoreCursor,
    't'.codeUnitAt(0): _csiWindowManipulation,
    'y'.codeUnitAt(0): _csiHandleChecksum,
    'A'.codeUnitAt(0): _csiHandleCursorUp,
    'B'.codeUnitAt(0): _csiHandleCursorDown,
    'C'.codeUnitAt(0): _csiHandleCursorForward,
    'D'.codeUnitAt(0): _csiHandleCursorBackward,
    'E'.codeUnitAt(0): _csiHandleCursorNextLine,
    'F'.codeUnitAt(0): _csiHandleCursorPrecedingLine,
    'G'.codeUnitAt(0): _csiHandleCursorHorizontalAbsolute,
    'H'.codeUnitAt(0): _csiHandleCursorPosition,
    'J'.codeUnitAt(0): _csiHandleEraseDisplay,
    'K'.codeUnitAt(0): _csiHandleEraseLine,
    'L'.codeUnitAt(0): _csiHandleInsertLines,
    'M'.codeUnitAt(0): _csiHandleDeleteLines,
    'P'.codeUnitAt(0): _csiHandleDelete,
    'S'.codeUnitAt(0): _csiHandleScrollUp,
    'T'.codeUnitAt(0): _csiHandleScrollDown,
    'X'.codeUnitAt(0): _csiHandleEraseCharacters,
    'I'.codeUnitAt(0): _csiHandleCursorForwardTab,
    'Z'.codeUnitAt(0): _csiHandleCursorBackwardTab,
    '@'.codeUnitAt(0): _csiHandleInsertBlankCharacters,
  });

  /// `ESC [ s` Save Cursor (SCOSC). Without left and right margins xterm
  /// runs DECSC here, so SCOSC and DECSC share one saved cursor.
  void _csiHandleSaveCursor() {
    handler.saveCursor();
  }

  /// `ESC [ u` Restore Cursor (SCORC), which runs DECRC as in xterm. The Kitty
  /// keyboard requests that share the final byte carry a prefix and are
  /// handled before this.
  void _csiHandleRestoreCursor() {
    handler.restoreCursor();
  }

  /// `ESC [ Ps b` Repeat Previous Character (REP)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sb/
  void _csiHandleRepeatPreviousCharacter() {
    handler.repeatPreviousCharacter(_countParam());
  }

  /// `ESC [ Ps c` Device Attributes (DA)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sc/
  void _csiHandleSendDeviceAttributes() {
    switch (_csi.prefix) {
      case null:
        return handler.sendPrimaryDeviceAttributes();
      case Ascii.greaterThan:
        return handler.sendSecondaryDeviceAttributes();
      case Ascii.equal:
        return handler.sendTertiaryDeviceAttributes();
      default:
        // Only the unprefixed (DA1), `>` (DA2) and `=` (DA3) forms are device
        // attribute requests. Other private prefixes share the `c` final byte
        // and must not be answered: under `TERM=linux`, `tput civis`/`cnorm`
        // append the Linux console cursor-size sequences `CSI ? 1 c` /
        // `CSI ? 0 c` to every hide/show-cursor request, so replying turned
        // each cursor toggle in vim/tmux into a stream of `?62;22c` echoed as
        // literal text.
        handler.unknownCSI(_csi.finalByte);
    }
  }

  /// `ESC [ > q` Request Terminal Name and Version (XTVERSION)
  ///
  /// https://invisible-island.net/xterm/ctlseqs/ctlseqs.html
  void _csiHandleRequestTerminalVersion() {
    // Only the `>` form is XTVERSION. Other `q` finals (DECSCUSR cursor style
    // with a space intermediate, DECSCA with a `"` intermediate) are not
    // handled here.
    if (_csi.prefix == Ascii.greaterThan) {
      handler.sendTerminalVersion();
    }
  }

  /// `ESC [ ! p` Soft Terminal Reset (DECSTR) and `ESC [ Ps $ p` Request Mode
  /// (DECRQM), which share the `p` final byte and are told apart by their
  /// intermediate byte.
  ///
  /// Both DECRQM forms are answered: the ANSI form (no prefix) and the DEC
  /// private form (`CSI ? Ps $ p`). The `$` intermediate distinguishes DECRQM
  /// from the other `p` finals (`CSI ! p` DECSTR, `CSI Ps " p` DECSCL,
  /// `CSI > Ps p` XTSMPOINTER), which fall through to
  /// [EscapeHandler.unknownCSI].
  ///
  /// https://vt100.net/docs/vt510-rm/DECRQM.html
  void _csiHandleRequestMode() {
    // `CSI ! p` is DECSTR, the second half of what `/usr/bin/reset` writes
    // (`rs2`). It takes no parameters and no private prefix.
    if (_csi.intermediate == Ascii.exclamationMark) {
      if (_csi.prefix == null) {
        handler.softReset();
      } else {
        handler.unknownCSI(_csi.finalByte);
      }
      return;
    }

    if (_csi.intermediate != Ascii.dollarSign) {
      handler.unknownCSI(_csi.finalByte);
      return;
    }

    final mode = _csi.params.isEmpty ? 0 : _csi.params[0];
    if (_csi.prefix == null) {
      handler.sendModeReport(mode);
    } else if (_csi.prefix == Ascii.questionMark) {
      handler.sendDecModeReport(mode);
    } else {
      handler.unknownCSI(_csi.finalByte);
    }
  }

  /// `ESC [ Ps d` Cursor Vertical Position Absolute (VPA)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sd/
  void _csiHandleLinePositionAbsolute() {
    handler.setCursorY(_countParam() - 1);
  }

  /// `ESC [ Ps ; Ps f` Alias: Set Cursor Position
  ///
  /// https://terminalguide.namepad.de/seq/csi_sf/
  void _csiHandleCursorPosition() {
    final row = _csi.params.isNotEmpty ? _csi.params[0] : 1;
    final col = _csi.params.length > 1 ? _csi.params[1] : 1;
    handler.setCursor(col > 0 ? col - 1 : 0, row > 0 ? row - 1 : 0);
  }

  /// `ESC [ Ps g` Tab Clear (TBC)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sg/
  void _csiHandelClearTabStop() {
    var cmd = 0;

    if (_csi.params.length == 1) {
      cmd = _csi.params[0];
    }

    switch (cmd) {
      case 0:
        return handler.clearTabStopUnderCursor();
      default:
        return handler.clearAllTabStops();
    }
  }

  /// - `ESC [ [ Pm ] h Set Mode (SM)` https://terminalguide.namepad.de/seq/csi_sm/
  /// - `ESC [ ? [ Pm ] h` Set Mode (?) (SM) https://terminalguide.namepad.de/seq/csi_sh__p/
  /// - `ESC [ [ Pm ] l` Reset Mode (RM) https://terminalguide.namepad.de/seq/csi_rm/
  /// - `ESC [ ? [ Pm ] l` Reset Mode (?) (RM) https://terminalguide.namepad.de/seq/csi_sl__p/
  void _csiHandleMode() {
    final isEnabled = _csi.finalByte == Ascii.h;

    final isDecModes = _csi.prefix == Ascii.questionMark;

    if (isDecModes) {
      for (var mode in _csi.params) {
        _setDecMode(mode, isEnabled);
      }
    } else {
      for (var mode in _csi.params) {
        _setMode(mode, isEnabled);
      }
    }
  }

  /// `ESC [ [ Ps ] m` Select Graphic Rendition (SGR)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sm/
  void _csiHandleSgr() {
    final params = _csi.params;

    if (params.isEmpty) {
      return handler.resetCursorStyle();
    }

    // This is a workaround for a bug in the analyzer.
    // ignore: dead_code
    for (var i = 0; i < _csi.params.length; i++) {
      final param = params[i];
      switch (param) {
        case 0:
          handler.resetCursorStyle();
          continue;
        case 1:
          handler.setCursorBold();
          continue;
        case 2:
          handler.setCursorFaint();
          continue;
        case 3:
          handler.setCursorItalic();
          continue;
        case 4:
          {
            final sub = _csi.subParamsOf(i);
            if (sub.isNotEmpty) {
              handler.setCursorUnderlineStyle(_underlineStyleFromParam(sub[0]));
            } else {
              handler.setCursorUnderline();
            }
          }
          continue;
        case 5:
          handler.setCursorBlink();
          continue;
        case 7:
          handler.setCursorInverse();
          continue;
        case 8:
          handler.setCursorInvisible();
          continue;
        case 9:
          handler.setCursorStrikethrough();
          continue;

        case 21:
          // Doubly underlined (matches xterm.js; ECMA-48 also allows "not
          // bold" here, but xterm/xterm.js treat 21 as double underline).
          handler.setCursorUnderlineStyle(UnderlineStyle.double);
          continue;
        case 22:
          // Neither bold nor faint.
          handler.unsetCursorBold();
          handler.unsetCursorFaint();
          continue;
        case 23:
          handler.unsetCursorItalic();
          continue;
        case 24:
          handler.unsetCursorUnderline();
          continue;
        case 25:
          handler.unsetCursorBlink();
          continue;
        case 27:
          handler.unsetCursorInverse();
          continue;
        case 28:
          handler.unsetCursorInvisible();
          continue;
        case 29:
          handler.unsetCursorStrikethrough();
          continue;

        case 53:
          handler.setCursorOverline();
          continue;
        case 55:
          handler.unsetCursorOverline();
          continue;

        case 30:
          handler.setForegroundColor16(NamedColor.black);
          continue;
        case 31:
          handler.setForegroundColor16(NamedColor.red);
          continue;
        case 32:
          handler.setForegroundColor16(NamedColor.green);
          continue;
        case 33:
          handler.setForegroundColor16(NamedColor.yellow);
          continue;
        case 34:
          handler.setForegroundColor16(NamedColor.blue);
          continue;
        case 35:
          handler.setForegroundColor16(NamedColor.magenta);
          continue;
        case 36:
          handler.setForegroundColor16(NamedColor.cyan);
          continue;
        case 37:
          handler.setForegroundColor16(NamedColor.white);
          continue;
        case 38:
          i += _handleSgrColor(38, i);
          continue;
        case 39:
          handler.resetForeground();
          continue;

        case 40:
          handler.setBackgroundColor16(NamedColor.black);
          continue;
        case 41:
          handler.setBackgroundColor16(NamedColor.red);
          continue;
        case 42:
          handler.setBackgroundColor16(NamedColor.green);
          continue;
        case 43:
          handler.setBackgroundColor16(NamedColor.yellow);
          continue;
        case 44:
          handler.setBackgroundColor16(NamedColor.blue);
          continue;
        case 45:
          handler.setBackgroundColor16(NamedColor.magenta);
          continue;
        case 46:
          handler.setBackgroundColor16(NamedColor.cyan);
          continue;
        case 47:
          handler.setBackgroundColor16(NamedColor.white);
          continue;
        case 48:
          i += _handleSgrColor(48, i);
          continue;
        case 49:
          handler.resetBackground();
          continue;

        case 58:
          i += _handleSgrColor(58, i);
          continue;
        case 59:
          handler.resetUnderlineColor();
          continue;

        case 90:
          handler.setForegroundColor16(NamedColor.brightBlack);
          continue;
        case 91:
          handler.setForegroundColor16(NamedColor.brightRed);
          continue;
        case 92:
          handler.setForegroundColor16(NamedColor.brightGreen);
          continue;
        case 93:
          handler.setForegroundColor16(NamedColor.brightYellow);
          continue;
        case 94:
          handler.setForegroundColor16(NamedColor.brightBlue);
          continue;
        case 95:
          handler.setForegroundColor16(NamedColor.brightMagenta);
          continue;
        case 96:
          handler.setForegroundColor16(NamedColor.brightCyan);
          continue;
        case 97:
          handler.setForegroundColor16(NamedColor.brightWhite);
          continue;

        case 100:
          handler.setBackgroundColor16(NamedColor.brightBlack);
          continue;
        case 101:
          handler.setBackgroundColor16(NamedColor.brightRed);
          continue;
        case 102:
          handler.setBackgroundColor16(NamedColor.brightGreen);
          continue;
        case 103:
          handler.setBackgroundColor16(NamedColor.brightYellow);
          continue;
        case 104:
          handler.setBackgroundColor16(NamedColor.brightBlue);
          continue;
        case 105:
          handler.setBackgroundColor16(NamedColor.brightMagenta);
          continue;
        case 106:
          handler.setBackgroundColor16(NamedColor.brightCyan);
          continue;
        case 107:
          handler.setBackgroundColor16(NamedColor.brightWhite);
          continue;

        default:
          handler.unsupportedStyle(param);
          continue;
      }
    }
  }

  /// Resolves an extended color SGR (`38` foreground, `48` background) whose
  /// arguments begin at top-level parameter [i].
  ///
  /// Supports both the legacy semicolon form (`CSI 38;2;r;g;b m`,
  /// `CSI 38;5;n m`) and the ITU-T T.416 colon sub-parameter form
  /// (`CSI 38:2::r:g:b m`, `CSI 38:5:n m`). Incomplete legacy semicolon forms
  /// are skipped without leaking color-mode bytes into later SGR parameters.
  /// Returns the number of *extra* top-level parameters consumed (always `0`
  /// for the colon form).
  int _handleSgrColor(int code, int i) {
    final params = _csi.params;
    final sub = _csi.subParamsOf(i);

    // Colon (sub-parameter) form: the whole color lives in `sub`.
    if (sub.isNotEmpty) {
      final mode = sub[0];
      if (mode == 2) {
        // sub = [2, r, g, b] or [2, colorSpaceId, r, g, b] (id ignored).
        final off = sub.length >= 5 ? 2 : 1;
        _applySgrColorRgb(
          code,
          _sub(sub, off),
          _sub(sub, off + 1),
          _sub(sub, off + 2),
        );
      } else if (mode == 5) {
        _applySgrColorIndexed(code, _sub(sub, 1));
      }
      return 0;
    }

    // Legacy semicolon form: read the following top-level parameters.
    final mode = i + 1 < params.length ? params[i + 1] : 0;
    if (mode == 2) {
      if (i + 4 >= params.length) {
        return 2;
      }
      final r = i + 2 < params.length ? params[i + 2] : 0;
      final g = i + 3 < params.length ? params[i + 3] : 0;
      final b = i + 4 < params.length ? params[i + 4] : 0;
      _applySgrColorRgb(code, r, g, b);
      return 4;
    } else if (mode == 5) {
      if (i + 2 >= params.length) {
        return 2;
      }
      _applySgrColorIndexed(code, i + 2 < params.length ? params[i + 2] : 0);
      return 2;
    }
    return i + 1 < params.length ? 1 : 0;
  }

  int _sub(List<int> sub, int i) => i < sub.length ? sub[i] : 0;

  /// Maps an SGR `4 : x` sub-parameter to an [UnderlineStyle]. Invalid values
  /// fall back to a single underline, matching xterm.js.
  UnderlineStyle _underlineStyleFromParam(int value) {
    if (value < 0 || value >= UnderlineStyle.values.length) {
      return UnderlineStyle.single;
    }
    return UnderlineStyle.values[value];
  }

  void _applySgrColorRgb(int code, int r, int g, int b) {
    if (code == 38) {
      handler.setForegroundColorRgb(r, g, b);
    } else if (code == 48) {
      handler.setBackgroundColorRgb(r, g, b);
    } else if (code == 58) {
      handler.setUnderlineColorRgb(r, g, b);
    }
  }

  void _applySgrColorIndexed(int code, int index) {
    if (code == 38) {
      handler.setForegroundColor256(index);
    } else if (code == 48) {
      handler.setBackgroundColor256(index);
    } else if (code == 58) {
      handler.setUnderlineColor256(index);
    }
  }

  /// `ESC [ Ps n` Device Status Report [Dispatch] (DSR), plus the DEC forms
  /// `ESC [ ? 6 n` (DECXCPR) and `ESC [ ? 998 n` (visibility query).
  ///
  /// https://terminalguide.namepad.de/seq/csi_sn/
  void _csiHandleDeviceStatusReport() {
    if (_csi.params.isEmpty) return;

    if (_csi.prefix == Ascii.questionMark) {
      switch (_csi.params[0]) {
        case 6:
          return handler.sendExtendedCursorPosition();
        case 998:
          return handler.sendVisibilityReport();
      }
      return;
    }
    if (_csi.prefix != null) return;

    switch (_csi.params[0]) {
      case 5:
        return handler.sendOperatingStatus();
      case 6:
        return handler.sendCursorPosition();
    }
  }

  /// `ESC [ Ps ; Ps r` Set Top and Bottom Margins (DECSTBM)
  ///
  /// https://terminalguide.namepad.de/seq/csi_sr/
  void _csiHandleSetMargins() {
    if (_csi.params.length > 2) return;
    final top = _csi.params.isNotEmpty ? _csi.params[0] : 0;
    final bottom = _csi.params.length == 2 ? _csi.params[1] : 0;
    // A zero or absent bottom means the last row.
    handler.setMargins(top > 0 ? top - 1 : 0, bottom > 0 ? bottom - 1 : null);
  }

  /// `ESC [ Ps t` Window operations [DISPATCH]
  ///
  /// https://terminalguide.namepad.de/seq/csi_st/
  void _csiWindowManipulation() {
    // The sequence needs at least one parameter.
    if (_csi.params.isEmpty) {
      return;
    }
    // Most the commands in this group are either of the scope of this package,
    // or should be disabled for security risks.
    switch (_csi.params.first) {
      // Window handling is currently not in the scope of the package.
      case 1: // Restore Terminal Window (show window if minimized)
      case 2: // Minimize Terminal Window
      case 3: // Set Terminal Window Position
      case 4: // Set Terminal Window Size in Pixels
      case 5: // Raise Terminal Window
      case 6: // Lower Terminal Window
      case 7: // Refresh/Redraw Terminal Window
        return;
      case 8: // Set Terminal Window Size (in characters)
        // This CSI contains 2 more parameters: width and height.
        if (_csi.params.length != 3) {
          return;
        }
        final rows = _csi.params[1];
        final cols = _csi.params[2];
        if (_csi.prefix == Ascii.questionMark) {
          handler.resizeFromHost(cols, rows);
        } else {
          handler.resize(cols, rows);
        }
        return;
      // Window handling is currently no in the scope of the package.
      case 9: // Maximize Terminal Window
      case 10: // Alias: Maximize Terminal Window
      case 11: // Report Terminal Window State
      case 13: // Report Terminal Window Position
      case 14: // Report text area size in pixels (answered by the app layer)
      case 15: // Report screen size in pixels (answered by the app layer)
      case 16: // Report cell size in pixels (answered by the app layer)
        return;
      case 18: // Report Terminal Size (in characters)
        handler.sendSize();
        return;
      // Screen handling is currently no in the scope of the package.
      case 19: // Report Screen Size (in characters)
      // Disabled as these can a security risk.
      case 20: // Get Icon Title
      case 21: // Get Terminal Title
      // Not implemented.
      case 22: // Push Terminal Title
      case 23: // Pop Terminal Title
        return;
      // Unknown CSI.
      default:
        return;
    }
  }

  /// `CSI Pi ; Pg ; Pt ; Pl ; Pb ; Pr * y` Request Checksum of Rectangular
  /// Area (DECRQCRA) and `CSI Ps # y` Select Checksum Extension (XTCHECKSUM).
  /// Like Ghostty, a request with too many parameters is ignored.
  ///
  /// https://invisible-island.net/xterm/ctlseqs/ctlseqs.html
  void _csiHandleChecksum() {
    if (_csi.prefix == null) {
      final params = _csi.params;
      if (_csi.intermediate == '*'.charCode) {
        if (params.length <= 6) handler.sendRectangularAreaChecksum(params);
        return;
      }
      if (_csi.intermediate == '#'.charCode) {
        if (params.length <= 1) {
          handler.setChecksumExtension(params.isEmpty ? 0 : params[0]);
        }
        return;
      }
    }
    handler.unknownCSI(_csi.finalByte);
  }

  /// `ESC [ Ps A` Cursor Up (CUU)
  ///
  /// https://terminalguide.namepad.de/seq/csi_ca/
  void _csiHandleCursorUp() {
    handler.moveCursorY(-_countParam());
  }

  /// `ESC [ Ps B` Cursor Down (CUD) and `ESC [ Ps e` Line Position Relative
  /// (VPR)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cb/
  void _csiHandleCursorDown() {
    handler.moveCursorY(_countParam());
  }

  /// `ESC [ Ps C` Cursor Right (CUF) and `ESC [ Ps a` Character Position
  /// Relative (HPR)
  ///
  /// Cursor Right (CUF)
  void _csiHandleCursorForward() {
    handler.moveCursorX(_countParam());
  }

  /// `ESC [ Ps D` Cursor Left (CUB)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cd/
  void _csiHandleCursorBackward() {
    handler.moveCursorX(-_countParam());
  }

  /// `ESC [ Ps E` Cursor Next Line (CNL)
  ///
  /// https://terminalguide.namepad.de/seq/csi_ce/
  void _csiHandleCursorNextLine() {
    handler.cursorNextLine(_countParam());
  }

  /// `ESC [ Ps F` Cursor Previous Line (CPL)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cf/
  void _csiHandleCursorPrecedingLine() {
    handler.cursorPrecedingLine(_countParam());
  }

  /// `ESC [ Ps G` Cursor Character Absolute (CHA) and ``ESC [ Ps ` ``
  /// Character Position Absolute (HPA)
  void _csiHandleCursorHorizontalAbsolute() {
    handler.setCursorX(_countParam() - 1);
  }

  /// ESC [ Ps J Erase Display [Dispatch] (ED)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cj/
  void _csiHandleEraseDisplay() {
    var cmd = 0;

    if (_csi.params.length == 1) {
      cmd = _csi.params[0];
    }

    switch (cmd) {
      case 0:
        return handler.eraseDisplayBelow();
      case 1:
        return handler.eraseDisplayAbove();
      case 2:
        return handler.eraseDisplay();
      case 3:
        return handler.eraseScrollbackOnly();
    }
  }

  /// `ESC [ Ps K` Erase Line [Dispatch] (EL)
  ///
  /// https://terminalguide.namepad.de/seq/csi_ck/
  void _csiHandleEraseLine() {
    var cmd = 0;

    if (_csi.params.length == 1) {
      cmd = _csi.params[0];
    }

    switch (cmd) {
      case 0:
        return handler.eraseLineRight();
      case 1:
        return handler.eraseLineLeft();
      case 2:
        return handler.eraseLine();
    }
  }

  /// `ESC [ Ps L` Insert Line (IL)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cl/
  void _csiHandleInsertLines() {
    handler.insertLines(_countParam());
  }

  /// ESC [ Ps M Delete Line (DL)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cm/
  void _csiHandleDeleteLines() {
    handler.deleteLines(_countParam());
  }

  /// ESC [ Ps P Delete Character (DCH)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cp/
  void _csiHandleDelete() {
    handler.deleteChars(_countParam());
  }

  /// `ESC [ Ps S` Scroll Up (SU)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cs/
  void _csiHandleScrollUp() {
    handler.scrollUp(_countParam());
  }

  /// `ESC [ Ps T `Scroll Down (SD)
  ///
  /// https://terminalguide.namepad.de/seq/csi_ct_1param/
  void _csiHandleScrollDown() {
    handler.scrollDown(_countParam());
  }

  /// `ESC [ Ps I` Cursor Horizontal Forward Tabulation (CHT)
  ///
  /// Moves the cursor forward [Ps] tab stops (default 1).
  ///
  /// https://terminalguide.namepad.de/seq/csi_ci/
  void _csiHandleCursorForwardTab() {
    handler.cursorForwardTab(_countParam());
  }

  /// `ESC [ Ps Z` Cursor Backward Tabulation (CBT)
  ///
  /// Moves the cursor backward [Ps] tab stops (default 1). nano emits CBT
  /// while redrawing a syntax-highlighted line; ignoring it leaves nano's
  /// cursor model diverged from the buffer and the line renders garbled.
  ///
  /// https://terminalguide.namepad.de/seq/csi_cz/
  void _csiHandleCursorBackwardTab() {
    handler.cursorBackwardTab(_countParam());
  }

  /// The count of a sequence whose absent or zero parameter means one, as in
  /// xterm (`params[0] || 1`). ED, EL, SGR and the like, where zero selects an
  /// operation, read their parameter themselves.
  int _countParam() {
    if (_csi.params.isEmpty) return 1;
    final amount = _csi.params[0];
    return amount > 0 ? amount : 1;
  }

  /// `ESC [ Ps X` Erase Character (ECH)
  ///
  /// https://terminalguide.namepad.de/seq/csi_cx/
  void _csiHandleEraseCharacters() {
    handler.eraseChars(_countParam());
  }

  /// `ESC [ Ps @` Insert Blanks (ICH)
  ///
  /// https://terminalguide.namepad.de/seq/csi_x40_at/
  ///
  /// Inserts amount spaces at current cursor position moving existing cell
  /// contents to the right. The contents of the amount right-most columns in
  /// the scroll region are lost. The cursor position is not changed.
  void _csiHandleInsertBlankCharacters() {
    handler.insertBlankChars(_countParam());
  }

  void _setMode(int mode, bool enabled) {
    switch (mode) {
      case 4:
        return handler.setInsertMode(enabled);
      case 20:
        return handler.setLineFeedMode(enabled);
      default:
        return handler.setUnknownMode(mode, enabled);
    }
  }

  void _setDecMode(int mode, bool enabled) {
    switch (mode) {
      case 1:
        return handler.setCursorKeysMode(enabled);
      case 2:
        return handler.setAnsiMode(enabled);
      case 3:
        return handler.setColumnMode(enabled);
      case 5:
        return handler.setReverseDisplayMode(enabled);
      case 6:
        return handler.setOriginMode(enabled);
      case 7:
        return handler.setAutoWrapMode(enabled);
      case 9:
        return enabled
            ? handler.setMouseMode(MouseMode.clickOnly)
            : handler.setMouseMode(MouseMode.none);
      case 12:
      case 13:
        return handler.setCursorBlinkMode(enabled);
      case 25:
        return handler.setCursorVisibleMode(enabled);
      case 47:
        if (enabled) {
          return handler.useAltBuffer();
        } else {
          return handler.useMainBuffer();
        }
      case 66:
        return handler.setAppKeypadMode(enabled);
      case 1000:
        return enabled
            ? handler.setMouseMode(MouseMode.upDownScroll)
            : handler.setMouseMode(MouseMode.none);
      case 1001:
        return enabled
            ? handler.setMouseMode(MouseMode.upDownScroll)
            : handler.setMouseMode(MouseMode.none);
      case 1002:
        return enabled
            ? handler.setMouseMode(MouseMode.upDownScrollDrag)
            : handler.setMouseMode(MouseMode.none);
      case 1003:
        return enabled
            ? handler.setMouseMode(MouseMode.upDownScrollMove)
            : handler.setMouseMode(MouseMode.none);
      case 1004:
        return handler.setReportFocusMode(enabled);
      case 1005:
        return enabled
            ? handler.setMouseReportMode(MouseReportMode.utf)
            : handler.setMouseReportMode(MouseReportMode.normal);
      case 1006:
        return enabled
            ? handler.setMouseReportMode(MouseReportMode.sgr)
            : handler.setMouseReportMode(MouseReportMode.normal);
      case 1007:
        return handler.setAltBufferMouseScrollMode(enabled);
      case 1015:
        return enabled
            ? handler.setMouseReportMode(MouseReportMode.urxvt)
            : handler.setMouseReportMode(MouseReportMode.normal);
      case 1047:
        if (enabled) {
          handler.useAltBuffer();
        } else {
          handler.clearAltBuffer();
          handler.useMainBuffer();
        }
        return;
      case 1048:
        // Also reported as a mode, so DECRQM can answer for it.
        handler.setUnknownDecMode(mode, enabled);
        if (enabled) {
          return handler.saveCursor();
        } else {
          return handler.restoreCursor();
        }
      case 1049:
        if (enabled) {
          handler.saveCursor();
          handler.clearAltBuffer();
          handler.useAltBuffer();
        } else {
          handler.useMainBuffer();
          handler.restoreCursor();
        }
        return;
      case 2004:
        return handler.setBracketedPasteMode(enabled);
      default:
        return handler.setUnknownDecMode(mode, enabled);
    }
  }

  /// Enters incremental OSC parsing (`ESC ] ... BEL/ST`). Returning true keeps
  /// already-consumed bytes out of rollback so split OSCs parse in O(N) time.
  bool _escHandleOSC() {
    _stringState = _StringSeqState.osc;
    _stringOverflowed = false;
    _stringLength = 0;
    _osc.clear();
    _oscParam.clear();
    return true;
  }

  void _dispatchOsc() {
    if (_stringOverflowed || _osc.isEmpty) {
      return;
    }

    // Common OSCs
    if (_osc.length >= 2) {
      final ps = _osc[0];
      final pt = _osc[1];

      switch (ps) {
        case '0':
          handler.setTitle(pt);
          handler.setIconName(pt);
          return;
        case '1':
          handler.setIconName(pt);
          return;
        case '2':
          handler.setTitle(pt);
          return;
      }
    }

    // Private extensions
    handler.unknownOSC(_osc[0], _osc.sublist(1));
  }

  /// `ESC P ... ST` Device Control String (DCS).
  ///
  /// XTGETTCAP (`ESC P + q <hex> ; <hex> ... ST`) and DECRQSS
  /// (`ESC P $ q <Pt> ST`) are parsed incrementally up to [_maxDcsLength]; any
  /// other DCS string (Sixel `q`, ...) is skipped in O(1) memory.
  bool _escHandleDCS() {
    _stringState = _StringSeqState.dcsKind;
    _stringOverflowed = false;
    _stringLength = 0;
    _dcsKind = 0;
    _dcsBody.clear();
    return true;
  }

  /// `ESC _ ... ST` Application Program Command (APC).
  ///
  /// Only the Kitty graphics protocol (`ESC _ G <args> ; <payload> ST`) is
  /// understood; any other APC string is skipped in O(1) memory. Parsed
  /// incrementally so split transmissions never re-decode earlier chunks.
  bool _escHandleAPC() {
    _stringState = _StringSeqState.apcKind;
    _stringOverflowed = false;
    _stringLength = 0;
    _apcArgs = <String, String>{};
    _apcKey.clear();
    _apcValue.clear();
    _apcInKey = true;
    _apcPayload = <int>[];
    _apcB64Acc = 0;
    _apcB64Bits = 0;
    return true;
  }

  void _flushApcArg() {
    if (!_stringOverflowed && _apcKey.isNotEmpty) {
      _apcArgs[_apcKey.toString()] = _apcValue.toString();
    }
    _apcKey.clear();
    _apcValue.clear();
    _apcInKey = true;
  }

  void _dispatchApc() {
    if (_stringOverflowed) {
      handler.graphicsCommandAbort();
      return;
    }
    final args = _apcArgs;
    final payload = _apcPayload;
    _apcArgs = <String, String>{};
    _apcPayload = <int>[];

    handler.graphicsCommandStart(args);
    if (payload.isNotEmpty) {
      handler.graphicsDataChunk(payload);
    }
    if (args['m'] != '1') {
      handler.graphicsCommandEnd();
    }
  }

  /// Continues an active incremental string sequence (OSC, DCS, APC, SOS, PM).
  ///
  /// Returns `true` when the sequence completed or aborted back to ground
  /// state, and `false` when more bytes are needed from the next [write].
  bool _continueStringSequence() {
    switch (_stringState) {
      case _StringSeqState.none:
        return true;
      case _StringSeqState.osc:
        return _continueOsc();
      case _StringSeqState.dcsKind:
        return _continueDcsKind();
      case _StringSeqState.dcsSecond:
        return _continueDcsSecond();
      case _StringSeqState.dcsBody:
        return _continueDcsBody();
      case _StringSeqState.apcKind:
        return _continueApcKind();
      case _StringSeqState.apcArgs:
        return _continueApcArgs();
      case _StringSeqState.apcPayload:
        return _continueApcPayload();
      case _StringSeqState.skipBellOrSt:
        return _continueSkip(bellTerminates: true);
      case _StringSeqState.skipStOnly:
        return _continueSkip(bellTerminates: false);
    }
  }

  bool _continueOsc() {
    while (_queue.isNotEmpty) {
      final char = _queue.consume();

      // CAN and SUB cancel the string; like xterm, a cancelled OSC runs
      // nothing.
      if (char == Ascii.CAN || char == Ascii.SUB) {
        _resetStringState();
        return true;
      }

      // OSC terminates with BEL
      if (char == Ascii.BEL) {
        if (!_stringOverflowed) {
          _osc.add(_oscParam.toString());
        }
        _dispatchOsc();
        _resetStringState();
        return true;
      }

      // OSC terminates with ST (`ESC \`) or aborts on `ESC <other>`.
      if (char == Ascii.ESC) {
        final terminator = _consumeStringTerminator();
        if (terminator == _SeqParse.incomplete) {
          // Only roll back the trailing ESC (1 byte); everything already
          // buffered stays consumed.
          _queue.rollback(1);
          return false;
        }
        if (terminator == _SeqParse.complete) {
          if (!_stringOverflowed) {
            _osc.add(_oscParam.toString());
          }
          _dispatchOsc();
        }
        _resetStringState();
        return true;
      }

      if (_stringOverflowed) {
        continue;
      }

      if (char == Ascii.semicolon) {
        if (_osc.length >= _maxOscParams) {
          _stringOverflowed = true;
          _osc.clear();
          _oscParam.clear();
          continue;
        }
        _osc.add(_oscParam.toString());
        _oscParam.clear();
        _stringLength++;
        continue;
      }

      if (_stringLength >= _maxOscLength) {
        _stringOverflowed = true;
        _osc.clear();
        _oscParam.clear();
        continue;
      }
      _oscParam.writeCharCode(char);
      _stringLength++;
    }
    return false;
  }

  bool _continueDcsKind() {
    if (_queue.isEmpty) return false;
    final kind = _queue.peek();
    if (kind != '+'.charCode && kind != r'$'.charCode) {
      _stringState = _StringSeqState.skipBellOrSt;
      return _continueSkip(bellTerminates: true);
    }
    _queue.consume();
    _dcsKind = kind;
    _stringState = _StringSeqState.dcsSecond;
    return _continueDcsSecond();
  }

  bool _continueDcsSecond() {
    if (_queue.isEmpty) return false;
    if (_queue.peek() != 'q'.charCode) {
      _stringState = _StringSeqState.skipBellOrSt;
      return _continueSkip(bellTerminates: true);
    }
    _queue.consume();
    _stringState = _StringSeqState.dcsBody;
    return _continueDcsBody();
  }

  bool _continueDcsBody() {
    while (_queue.isNotEmpty) {
      final char = _queue.consume();

      if (char == Ascii.CAN || char == Ascii.SUB) {
        _resetStringState();
        return true;
      }

      // DCS terminates with ST (`ESC \`) or aborts on `ESC <other>`.
      if (char == Ascii.ESC) {
        final terminator = _consumeStringTerminator();
        if (terminator == _SeqParse.incomplete) {
          _queue.rollback(1);
          return false;
        }
        if (terminator == _SeqParse.complete && !_stringOverflowed) {
          final kind = _dcsKind;
          final payload = _dcsBody.toString();
          _resetStringState();
          if (kind == '+'.charCode) {
            handler.sendTermcapReport(payload.split(';'));
          } else {
            handler.sendStatusStringReport(payload);
          }
          return true;
        }
        _resetStringState();
        return true;
      }

      // BEL is tolerated as a terminator for robustness.
      if (char == Ascii.BEL) {
        if (!_stringOverflowed) {
          final kind = _dcsKind;
          final payload = _dcsBody.toString();
          _resetStringState();
          if (kind == '+'.charCode) {
            handler.sendTermcapReport(payload.split(';'));
          } else {
            handler.sendStatusStringReport(payload);
          }
          return true;
        }
        _resetStringState();
        return true;
      }

      if (_stringOverflowed) {
        continue;
      }
      if (_stringLength >= _maxDcsLength) {
        _stringOverflowed = true;
        _dcsBody.clear();
        continue;
      }
      _dcsBody.writeCharCode(char);
      _stringLength++;
    }
    return false;
  }

  bool _continueApcKind() {
    if (_queue.isEmpty) return false;
    if (_queue.peek() != 'G'.charCode) {
      _stringState = _StringSeqState.skipBellOrSt;
      return _continueSkip(bellTerminates: true);
    }
    _queue.consume(); // consume 'G'
    _stringState = _StringSeqState.apcArgs;
    return _continueApcArgs();
  }

  bool _continueApcArgs() {
    while (_queue.isNotEmpty) {
      final char = _queue.consume();

      if (_cancelsGraphicsCommand(char)) {
        _resetStringState();
        handler.graphicsCommandAbort();
        return true;
      }
      if (char == Ascii.semicolon) {
        _flushApcArg();
        _stringState = _StringSeqState.apcPayload;
        return _continueApcPayload();
      }
      if (char == Ascii.ESC) {
        final terminator = _consumeStringTerminator();
        if (terminator == _SeqParse.incomplete) {
          _queue.rollback(1);
          return false;
        }
        if (terminator == _SeqParse.complete) {
          _flushApcArg();
          _dispatchApc();
        } else {
          handler.graphicsCommandAbort();
        }
        _resetStringState();
        return true;
      }
      if (char == Ascii.BEL) {
        _flushApcArg();
        _dispatchApc();
        _resetStringState();
        return true;
      }
      if (char == 0x2c) {
        // ,
        _flushApcArg();
        continue;
      }
      if (char == 0x3d) {
        // =
        _apcInKey = false;
        continue;
      }
      if (_stringOverflowed) {
        continue;
      }
      if (_stringLength >= _maxApcArgsLength) {
        _stringOverflowed = true;
        _apcArgs.clear();
        _apcKey.clear();
        _apcValue.clear();
        continue;
      }
      (_apcInKey ? _apcKey : _apcValue).writeCharCode(char);
      _stringLength++;
    }
    return false;
  }

  bool _continueApcPayload() {
    final out = _apcPayload;
    var accumulator = _apcB64Acc;
    var bits = _apcB64Bits;
    var overflowed = _stringOverflowed;

    while (_queue.isNotEmpty) {
      final char = _queue.consume();

      if (char == Ascii.ESC) {
        final terminator = _consumeStringTerminator();
        if (terminator == _SeqParse.incomplete) {
          _apcB64Acc = accumulator;
          _apcB64Bits = bits;
          _stringOverflowed = overflowed;
          _queue.rollback(1);
          return false;
        }
        _apcB64Acc = accumulator;
        _apcB64Bits = bits;
        _stringOverflowed = overflowed;
        if (terminator == _SeqParse.complete) {
          _dispatchApc();
        } else {
          handler.graphicsCommandAbort();
        }
        _resetStringState();
        return true;
      }
      if (char == Ascii.BEL) {
        _apcB64Acc = accumulator;
        _apcB64Bits = bits;
        _stringOverflowed = overflowed;
        _dispatchApc();
        _resetStringState();
        return true;
      }
      if (_cancelsGraphicsCommand(char)) {
        _resetStringState();
        handler.graphicsCommandAbort();
        return true;
      }

      if (overflowed || out.length >= _maxApcPayloadBytes) {
        continue;
      }

      final value = char >= 0 && char < 128 ? _base64DecodeTable[char] : -1;
      if (value < 0) continue; // whitespace, padding or non-base64 byte
      accumulator = (accumulator << 6) | value;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        out.add((accumulator >> bits) & 0xff);
        accumulator = bits == 0 ? 0 : accumulator & ((1 << bits) - 1);
      }
    }

    _apcB64Acc = accumulator;
    _apcB64Bits = bits;
    _stringOverflowed = overflowed;
    return false;
  }

  bool _continueSkip({required bool bellTerminates}) {
    while (_queue.isNotEmpty) {
      final char = _queue.consume();
      if (char == Ascii.CAN || char == Ascii.SUB) {
        _resetStringState();
        return true;
      }
      if (char == Ascii.ESC) {
        final terminator = _consumeStringTerminator();
        if (terminator == _SeqParse.incomplete) {
          _queue.rollback(1);
          return false;
        }
        // Aborted counts as handled: the rolled-back ESC starts a new sequence.
        _resetStringState();
        return true;
      }
      if (char == Ascii.BEL && bellTerminates) {
        _resetStringState();
        return true;
      }
    }
    return false;
  }

  /// Whether [char] cuts a Kitty graphics APC short. CAN and SUB cancel it and
  /// a C1 control aborts it; either way ECMA-48 has the string discarded, and
  /// xterm and Ghostty run nothing for it.
  static bool _cancelsGraphicsCommand(int char) =>
      char == Ascii.CAN || char == Ascii.SUB || (char >= 0x80 && char <= 0x9f);

  /// Skips an SOS or PM string. BEL doesn't end these in xterm, which keeps
  /// it for OSC, so the payload stays hidden up to ST as in the MonkeyMux
  /// screen model.
  bool _skipPrivacyString() {
    _stringState = _StringSeqState.skipStOnly;
    return true;
  }
}

/// Active incremental string-sequence state of [EscapeParser].
enum _StringSeqState {
  none,
  osc,
  dcsKind,
  dcsSecond,
  dcsBody,
  apcKind,
  apcArgs,
  apcPayload,
  skipBellOrSt,
  skipStOnly,
}

/// Maps an ASCII byte to its 6-bit base64 value, or -1 when the byte is not a
/// base64 digit (whitespace, padding `=`, or any other character). Indexed by
/// code unit (0-127) so [_parseGraphicsPayload] can decode the payload inline
/// without allocating intermediate strings.
final List<int> _base64DecodeTable = _buildBase64DecodeTable();

List<int> _buildBase64DecodeTable() {
  final table = List<int>.filled(128, -1);
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  for (var i = 0; i < alphabet.length; i++) {
    table[alphabet.codeUnitAt(i)] = i;
  }
  return table;
}

/// Outcome of parsing a sequence whose end is only known once its terminator
/// arrives.
///
/// [aborted] means an ESC appeared where the terminator was expected, or a CAN
/// or SUB cancelled the sequence. ECMA-48 treats that ESC as the start of a new
/// sequence, so the consumer rolls it back; either way it discards whatever it
/// had gathered.
enum _SeqParse { complete, incomplete, aborted }

class _Csi {
  _Csi({
    required this.params,
    required this.finalByte,
    // required this.intermediates,
  });

  int? prefix;

  /// The last intermediate byte (range `0x20`-`0x2F`) seen before the final
  /// byte, or `null` when the sequence had no intermediate. It tells sequences
  /// with the same final byte apart: `CSI Ps $ p` (DECRQM) versus `CSI ! p`
  /// (DECSTR).
  int? intermediate;

  List<int> params;

  /// Colon-separated sub-parameters (ITU-T T.416 / ISO 8613-6), aligned by
  /// index with [params]. `subParams[i]` holds the values that followed
  /// `params[i]` after a `:`, or an empty list when that parameter had none.
  ///
  /// For example `CSI 38:2::1:2:3 m` yields `params = [38]` and
  /// `subParams = [[2, 0, 1, 2, 3]]`.
  final List<List<int>> subParams = [];

  int finalByte;
  // final List<int> intermediates;

  /// The sub-parameters that followed `params[index]`, or an empty list when
  /// none were present.
  List<int> subParamsOf(int index) {
    return index < subParams.length ? subParams[index] : const [];
  }

  @override
  String toString() {
    return params.join(';') + String.fromCharCode(finalByte);
  }
}

/// Function that handles a sequence of characters that starts with an escape.
/// Returns [true] if the sequence was processed, [false] if it was not.
typedef _EscHandler = bool Function();

typedef _SbcHandler = void Function();

typedef _CsiHandler = void Function();
