import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart' show SftpError;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_screen_policy.dart';
import 'package:xterm/xterm.dart';

class _FakeImagePickerPlatform extends ImagePickerPlatform {}

final class _StreamOnlyFile extends PlatformFile {
  _StreamOnlyFile(this.stream);

  final Stream<Uint8List> stream;

  @override
  int? lengthSync() => 2;

  @override
  Future<int?> length() async => 2;

  @override
  XFile get xFile => throw StateError('Must stream');

  @override
  String get name => 'stream.txt';

  @override
  Uri get uri => Uri.parse('memory:stream.txt');

  @override
  Future<Uint8List> readAsBytes() => throw StateError('Must stream');

  @override
  Stream<Uint8List> readAsByteStream() => stream;
}

/// Test harness over the public detection entry points: the first path match
/// on a row, resolved through the row's column offsets.
({String text, int startColumn, int endColumn})?
resolveTerminalFilePathSegmentOnRowForPath({
  required String snapshotText,
  required String rowText,
  required int rowStartOffset,
  required List<int> rowColumnOffsets,
  required String path,
}) {
  final normalizedSnapshot = normalizeTerminalFilePathDetectionText(
    snapshotText,
  );
  for (final match in detectTerminalFilePathMatches(normalizedSnapshot)) {
    if (match.path != path) {
      continue;
    }
    final segment = resolveTerminalFilePathSegmentOnRow(
      rowText: rowText,
      rowStartOffset: rowStartOffset,
      rowColumnOffsets: rowColumnOffsets,
      originalToNormalizedOffsets:
          normalizedSnapshot.originalToNormalizedOffsets,
      normalizedPathStart: match.normalizedStart,
      normalizedPathEnd: match.normalizedEnd,
    );
    if (segment != null) {
      return segment;
    }
  }
  return null;
}

/// Test harness: the detected path whose hit-test range contains [offset].
({String path, int start, int end})? detectTerminalFilePathAtTextOffset(
  String text,
  int offset,
) {
  final clampedOffset = offset.clamp(0, text.length);
  for (final detectedPath in detectTerminalFilePathMatches(
    normalizeTerminalFilePathDetectionText(text),
  )) {
    if (clampedOffset >= detectedPath.start &&
        clampedOffset < detectedPath.hitTestEnd) {
      return (
        path: detectedPath.path,
        start: detectedPath.start,
        end: detectedPath.end,
      );
    }
  }
  return null;
}

void registerTerminalScreenSelectionTests() {
  group('terminal_screen_selection', () {
    test('picked-file failures preserve category and safe messages', () {
      for (final (error, category) in <(Object, String)>[
        (PlatformException(code: 'denied'), 'picker_failed'),
        (const FileSystemException('private path'), 'picked_file_failed'),
        (SftpError('private remote path'), 'picked_remote_upload_failed'),
        (StateError('private details'), 'picked_upload_failed'),
      ]) {
        final failure = pickedFileFailure(error, 'File picker');
        expect(failure.category, category);
        expect(
          failure.message,
          error is SftpError
              ? 'Remote upload failed. Check permissions and try again.'
              : 'File picker failed. Try again.',
        );
      }
    });

    group('tmux window snapshot matching', () {
      const first = TmuxWindow(
        index: 0,
        id: '@1',
        name: 'first',
        isActive: true,
        panePid: 10,
      );
      const second = TmuxWindow(
        index: 1,
        id: '@2',
        name: 'second',
        isActive: false,
      );
      test('reordered snapshots keep identity', () {
        expect(
          shouldRefreshTmuxThemeAfterWindowChange(
            [first, second],
            [second, first],
          ),
          isFalse,
        );
      });
      test('missing IDs match by index and present IDs do not fall back', () {
        const noId = TmuxWindow(index: 0, name: 'first', isActive: true);
        expect(
          shouldRefreshTmuxThemeAfterWindowChange([noId], [noId]),
          isFalse,
        );
        expect(
          shouldRefreshTmuxThemeAfterWindowChange([noId], [first]),
          isTrue,
        );
        expect(
          shouldRefreshTmuxThemeAfterWindowChange([first], [noId]),
          isTrue,
        );
      });
      test('pane identity changes trigger refresh', () {
        expect(
          shouldRefreshTmuxThemeAfterWindowChange(
            [first],
            [first.copyWith(panePid: 11)],
          ),
          isTrue,
        );
      });
      test('a MonkeyMux foreground change keeps the displayed window', () {
        // MonkeyMux reports the foreground process group as the pane PID, so
        // a command exiting changes it without switching windows.
        final commandExited = [
          first.copyWith(panePid: 11, currentCommand: 'zsh'),
          second,
        ];
        expect(
          didDisplayedMuxWindowChange(
            [first, second],
            commandExited,
            backend: RemoteMuxBackend.monkeyMux,
          ),
          isFalse,
        );
        expect(
          didDisplayedMuxWindowChange(
            [first, second],
            commandExited,
            backend: RemoteMuxBackend.tmux,
          ),
          isTrue,
        );
      });
      test('selecting another window changes the displayed window', () {
        for (final backend in RemoteMuxBackend.values) {
          expect(
            didDisplayedMuxWindowChange(
              [first, second],
              [
                first.copyWith(isActive: false),
                second.copyWith(isActive: true),
              ],
              backend: backend,
            ),
            isTrue,
            reason: '$backend',
          );
        }
      });
    });

    group('trimTerminalSelectionText', () {
      test('trims trailing padding on each line only', () {
        expect(
          trimTerminalSelectionText('  ls -la   \nnext line    \n    '),
          '  ls -la\nnext line\n',
        );
      });

      test('preserves interior spaces', () {
        expect(trimTerminalLinePadding('a  b   c   '), 'a  b   c');
      });
    });

    group('trimTerminalLinkCandidate', () {
      test('removes trailing punctuation around terminal links', () {
        expect(
          trimTerminalLinkCandidate('https://example.com/docs).'),
          'https://example.com/docs',
        );
      });

      test('keeps balanced parentheses inside links', () {
        expect(
          trimTerminalLinkCandidate('https://example.com/path(test)'),
          'https://example.com/path(test)',
        );
      });

      test('keeps balanced square and curly brackets at the end of links', () {
        expect(
          trimTerminalLinkCandidate('https://example.com/path[tmux]'),
          'https://example.com/path[tmux]',
        );
        expect(
          trimTerminalLinkCandidate('https://example.com/path{tmux}'),
          'https://example.com/path{tmux}',
        );
      });

      test('removes unmatched trailing square and curly brackets', () {
        expect(
          trimTerminalLinkCandidate('https://example.com/path[tmux]]'),
          'https://example.com/path[tmux]',
        );
        expect(
          trimTerminalLinkCandidate('https://example.com/path{tmux}}'),
          'https://example.com/path{tmux}',
        );
      });
    });

    group('trimTerminalFilePathCandidate', () {
      test('drops stack-trace line and column suffixes', () {
        expect(
          trimTerminalFilePathCandidate('/var/log/app.log:42:7'),
          '/var/log/app.log',
        );
      });

      test('drops trailing punctuation around file paths', () {
        expect(
          trimTerminalFilePathCandidate('/var/log/app.log).'),
          '/var/log/app.log',
        );
      });

      test('drops stack-trace suffixes from relative paths too', () {
        expect(
          trimTerminalFilePathCandidate('../lib/main.dart:42:7'),
          '../lib/main.dart',
        );
      });

      test('drops view line-range suffixes from file paths', () {
        expect(
          trimTerminalFilePathCandidate(
            '~/Code/flutty.worktrees/fix-local-path-link-separators/test/widget/terminal_screen_selection_test.dartL360:430',
          ),
          '~/Code/flutty.worktrees/fix-local-path-link-separators/test/widget/terminal_screen_selection_test.dart',
        );
      });

      test('keeps an L-number that ends a name without an extension', () {
        expect(trimTerminalFilePathCandidate('/data/MODEL12'), '/data/MODEL12');
        expect(trimTerminalFilePathCandidate('/www/HTML5:3'), '/www/HTML5');
      });

      test('only the final line range counts in a long wrapped path', () {
        final stem = '/files/${'L12' * 1024}/${'0' * 4096}';
        expect(trimTerminalFilePathCandidate('$stem.logL12:34'), '$stem.log');
        expect(trimTerminalFilePathCandidate('${stem}L12:34'), '${stem}L12');
        expect(trimTerminalFilePathCandidate('$stem.log)12'), '$stem.log');
        expect(trimTerminalFilePathCandidate('$stem(1)12'), '$stem(1)12');
      });

      test('drops trailing shell operators from file paths', () {
        expect(
          trimTerminalFilePathCandidate(
            '/Users/depoll/Code/flutty.worktrees/fix-main-ci&&',
          ),
          '/Users/depoll/Code/flutty.worktrees/fix-main-ci',
        );
        expect(
          trimTerminalFilePathCandidate('/var/log/app.log||'),
          '/var/log/app.log',
        );
        expect(trimTerminalFilePathCandidate('/tmp/output;'), '/tmp/output');
      });

      test(
        'drops wrapped result-count suffixes after unmatched parentheses',
        () {
          expect(
            trimTerminalFilePathCandidate(
              '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/test/widget/terminal_text_input_handler_test.dart)6',
            ),
            '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/test/widget/terminal_text_input_handler_test.dart',
          );
        },
      );

      test(
        'drops wrapped result-count suffixes from dotless explicit paths',
        () {
          expect(trimTerminalFilePathCandidate('/etc/hosts)6'), '/etc/hosts');
          expect(trimTerminalFilePathCandidate('~/README)6'), '~/README');
        },
      );

      test('normalizes Windows drive separators', () {
        expect(
          trimTerminalFilePathCandidate(r'C:\Users\demo\notes.txt:42'),
          'C:/Users/demo/notes.txt',
        );
      });
    });

    group('resolveTerminalFilePathVerificationCandidates', () {
      test(
        'offers multiple known-extension parses for ambiguous explicit paths',
        () {
          final candidates = resolveTerminalFilePathVerificationCandidates(
            '/srv/app/archive.tar.gzbackup',
          );

          expect(
            candidates,
            containsAllInOrder([
              '/srv/app/archive.tar.gzbackup',
              '/srv/app/archive.tar.gz',
              '/srv/app/archive.tar',
            ]),
          );
        },
      );

      test('leaves ordinary explicit paths unchanged', () {
        expect(
          resolveTerminalFilePathVerificationCandidates(
            '/srv/app/lib/main.dart',
          ),
          ['/srv/app/lib/main.dart'],
        );
        expect(
          resolveTerminalFilePathVerificationCandidates(
            r'C:\Users\demo\notes.txt',
          ),
          ['C:/Users/demo/notes.txt'],
        );
      });

      test(
        'keeps balanced trailing brackets that are part of the filename',
        () {
          expect(
            resolveTerminalFilePathVerificationCandidates(
              '/srv/app/archive(test).dart',
            ),
            ['/srv/app/archive(test).dart'],
          );
        },
      );

      test(
        'normalizes unmatched trailing brackets before candidate generation',
        () {
          expect(
            resolveTerminalFilePathVerificationCandidates(
              '/srv/app/archive.dart)',
            ),
            ['/srv/app/archive.dart'],
          );
        },
      );
    });

    group('resolveTerminalFilePathExistenceCandidates', () {
      test('walks back directory prefixes for an absolute path', () {
        expect(
          resolveTerminalFilePathExistenceCandidates('/srv/app/lib/main.dart'),
          ['/srv/app/lib/main.dart', '/srv/app/lib', '/srv/app', '/srv'],
        );
      });

      test('walks back directory prefixes for a Windows drive path', () {
        expect(
          resolveTerminalFilePathExistenceCandidates(
            r'C:\Users\demo\notes.txt',
          ),
          ['C:/Users/demo/notes.txt', 'C:/Users/demo', 'C:/Users'],
        );
      });

      test('walks back directory prefixes for a relative path', () {
        expect(
          resolveTerminalFilePathExistenceCandidates(
            'lib/presentation/screens/terminal_screen.dart',
          ),
          [
            'lib/presentation/screens/terminal_screen.dart',
            'lib/presentation/screens',
            'lib/presentation',
          ],
        );
      });

      test('stops directory walk-back before the bare home directory', () {
        expect(
          resolveTerminalFilePathExistenceCandidates('~/Code/app/main.dart'),
          ['~/Code/app/main.dart', '~/Code/app', '~/Code'],
        );
      });

      test('orders ambiguous parses and prefixes longest first', () {
        expect(
          resolveTerminalFilePathExistenceCandidates(
            '/srv/app/archive.tar.gzbackup',
          ),
          [
            '/srv/app/archive.tar.gzbackup',
            '/srv/app/archive.tar.gz',
            '/srv/app/archive.tar',
            '/srv/app',
            '/srv',
          ],
        );
      });
    });

    group('hasAmbiguousTerminalFilePathParsing', () {
      test('returns false for ordinary explicit paths with a final known extension', () {
        expect(
          hasAmbiguousTerminalFilePathParsing('/srv/app/lib/main.dart'),
          isFalse,
        );
        expect(hasAmbiguousTerminalFilePathParsing('~/.ssh/config'), isFalse);
        expect(hasAmbiguousTerminalFilePathParsing('/etc/hosts'), isFalse);
      });

      test(
        'returns true when a known extension is followed by extra suffix text',
        () {
          expect(
            hasAmbiguousTerminalFilePathParsing(
              '/srv/app/archive.tar.gzbackup',
            ),
            isTrue,
          );
        },
      );
    });

    group('resolvePickedTerminalUploadFileName', () {
      test('prefers the picker-provided name when present', () {
        final file = AppPlatformFile(name: 'Screenshot.png', size: 0);

        expect(resolvePickedTerminalUploadFileName(file), 'Screenshot.png');
      });

      test('falls back to the local path basename when needed', () {
        final file = AppPlatformFile(
          name: '   ',
          path: '/tmp/copilot/screenshot.png',
          size: 0,
        );

        expect(resolvePickedTerminalUploadFileName(file), 'screenshot.png');
      });

      test('uses a stable generated fallback when no name is available', () {
        final file = AppPlatformFile(name: '', size: 0);

        expect(
          resolvePickedTerminalUploadFileName(file, index: 2),
          'selected-file-3',
        );
      });
    });

    group('resolvePickedTerminalUploadReadStream', () {
      test('streams a pathless file without reading all bytes', () async {
        final file = _StreamOnlyFile(Stream.value(Uint8List.fromList([1, 2])));
        expect(file.path, isNull);
        expect(await resolvePickedTerminalUploadReadStream(file).toList(), [
          [1, 2],
        ]);
      });

      test('propagates a pathless stream error', () async {
        final file = _StreamOnlyFile(
          Stream.error(const FileSystemException('read')),
        );
        await expectLater(
          resolvePickedTerminalUploadReadStream(file).drain<void>(),
          throwsA(isA<FileSystemException>()),
        );
      });

      test('opens a stream from the picked file path when needed', () async {
        final tempDirectory = await Directory.systemTemp.createTemp(
          'terminal-upload-test',
        );
        addTearDown(() => tempDirectory.delete(recursive: true));

        final fileOnDisk = File('${tempDirectory.path}/notes.txt');
        await fileOnDisk.writeAsString('copilot');

        final file = AppPlatformFile(
          name: 'notes.txt',
          path: fileOnDisk.path,
          size: 7,
        );
        final stream = resolvePickedTerminalUploadReadStream(file);

        expect(stream, isNotNull);
        expect(
          await stream.transform(const SystemEncoding().decoder).join(),
          'copilot',
        );
      });
    });

    group('resolveTerminalUploadPickerRequest', () {
      test(
        'allows selecting multiple images or videos for terminal uploads',
        () {
          final request = resolveTerminalUploadPickerRequest(media: true);

          expect(request.dialogTitle, 'Select images or videos to upload');
          expect(request.pickerType, FileType.media);
          expect(request.itemLabelSingular, 'image or video');
          expect(request.itemLabelPlural, 'images or videos');
          expect(request.allowMultiple, isTrue);
          expect(request.failureContext, 'Media picker upload');
        },
      );

      test('allows selecting multiple files for terminal uploads', () {
        final request = resolveTerminalUploadPickerRequest(media: false);

        expect(request.dialogTitle, 'Select files to upload');
        expect(request.pickerType, FileType.any);
        expect(request.itemLabelSingular, 'file');
        expect(request.itemLabelPlural, 'files');
        expect(request.allowMultiple, isTrue);
        expect(request.failureContext, 'File picker upload');
      });
    });

    group('shouldUsePhotoLibraryPickerForTerminalMedia', () {
      test('uses the photo library picker on native mobile platforms', () {
        expect(
          shouldUsePhotoLibraryPickerForTerminalMedia(
            platform: TargetPlatform.android,
            isWeb: false,
          ),
          isTrue,
        );
        expect(
          shouldUsePhotoLibraryPickerForTerminalMedia(
            platform: TargetPlatform.iOS,
            isWeb: false,
          ),
          isTrue,
        );
      });

      test('keeps the file picker on web and desktop platforms', () {
        expect(
          shouldUsePhotoLibraryPickerForTerminalMedia(
            platform: TargetPlatform.android,
            isWeb: true,
          ),
          isFalse,
        );
        expect(
          shouldUsePhotoLibraryPickerForTerminalMedia(
            platform: TargetPlatform.macOS,
            isWeb: false,
          ),
          isFalse,
        );
        expect(
          shouldUsePhotoLibraryPickerForTerminalMedia(
            platform: TargetPlatform.windows,
            isWeb: false,
          ),
          isFalse,
        );
      });
    });

    group('resolveTmuxBarActiveWindowBracketedPasteMode', () {
      test('reads bracketed paste mode from the active mux window', () {
        final windows = [
          const TmuxWindow(
            index: 0,
            name: 'shell',
            isActive: false,
            terminalBracketedPasteMode: true,
          ),
          const TmuxWindow(
            index: 1,
            name: 'composer',
            isActive: true,
            terminalBracketedPasteMode: true,
          ),
        ];

        expect(resolveTmuxBarActiveWindowBracketedPasteMode(windows), isTrue);
      });

      test('leaves unknown mux state unknown', () {
        expect(
          resolveTmuxBarActiveWindowBracketedPasteMode(const [
            TmuxWindow(index: 0, name: 'shell', isActive: true),
          ]),
          isNull,
        );
      });
    });

    group('shouldSendTerminalKittyPasteEvent', () {
      test('a plain shell follows the terminal mode', () {
        for (final mode in [true, false]) {
          expect(
            shouldSendTerminalKittyPasteEvent(
              isMuxActive: false,
              muxBackend: RemoteMuxBackend.tmux,
              terminalKittyPasteEventsMode: mode,
              activeWindowKittyPasteEventsMode: null,
            ),
            mode,
          );
        }
      });

      test('MonkeyMux trusts only the window snapshot', () {
        bool send({required bool terminal, required bool? window}) =>
            shouldSendTerminalKittyPasteEvent(
              isMuxActive: true,
              muxBackend: RemoteMuxBackend.monkeyMux,
              terminalKittyPasteEventsMode: terminal,
              activeWindowKittyPasteEventsMode: window,
            );
        expect(send(terminal: false, window: true), isTrue);
        // Right after a window switch the terminal can still carry the
        // previous window's mode.
        expect(send(terminal: true, window: false), isFalse);
        // An older server does not report the mode.
        expect(send(terminal: true, window: null), isFalse);
      });

      test('tmux never sends paste events', () {
        expect(
          shouldSendTerminalKittyPasteEvent(
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.tmux,
            terminalKittyPasteEventsMode: true,
            activeWindowKittyPasteEventsMode: true,
          ),
          isFalse,
        );
      });
    });

    group('inheritTerminalBracketedPasteModeFromMuxWindow', () {
      test('applies known active mux window bracketed paste mode locally', () {
        final terminal = Terminal();

        expect(terminal.bracketedPasteMode, isFalse);
        expect(
          inheritTerminalBracketedPasteModeFromMuxWindow(
            terminal: terminal,
            activeWindowBracketedPasteMode: true,
          ),
          isTrue,
        );
        expect(terminal.bracketedPasteMode, isTrue);
        expect(
          inheritTerminalBracketedPasteModeFromMuxWindow(
            terminal: terminal,
            activeWindowBracketedPasteMode: false,
          ),
          isTrue,
        );
        expect(terminal.bracketedPasteMode, isFalse);
      });

      test('leaves local mode alone when mux window mode is unknown', () {
        final terminal = Terminal()..setBracketedPasteMode(true);

        expect(
          inheritTerminalBracketedPasteModeFromMuxWindow(
            terminal: terminal,
            activeWindowBracketedPasteMode: null,
          ),
          isFalse,
        );
        expect(terminal.bracketedPasteMode, isTrue);
      });

      test('inherited local mode frames uploaded path segments', () {
        final terminal = Terminal();

        inheritTerminalBracketedPasteModeFromMuxWindow(
          terminal: terminal,
          activeWindowBracketedPasteMode: true,
        );

        expect(
          buildTerminalAttachmentPasteSegments(const [
            '/home/u/.cache/monkeyssh/uploads/a.png',
          ], bracketedPasteMode: terminal.bracketedPasteMode),
          const ['\x1b[200~/home/u/.cache/monkeyssh/uploads/a.png \x1b[201~'],
        );
      });
    });

    group('shouldInjectTerminalAttachmentViaMonkeyMuxControl', () {
      test('uses framed control delivery only for active MonkeyMux pastes', () {
        expect(
          shouldInjectTerminalAttachmentViaMonkeyMuxControl(
            bracketedPasteMode: true,
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.monkeyMux,
            hasSession: true,
            hasSessionName: true,
            supportsBracketedPasteControlInput: true,
          ),
          isTrue,
        );
        expect(
          shouldInjectTerminalAttachmentViaMonkeyMuxControl(
            bracketedPasteMode: true,
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.monkeyMux,
            hasSession: true,
            hasSessionName: true,
            supportsBracketedPasteControlInput: false,
          ),
          isFalse,
        );
        expect(
          shouldInjectTerminalAttachmentViaMonkeyMuxControl(
            bracketedPasteMode: false,
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.monkeyMux,
            hasSession: true,
            hasSessionName: true,
            supportsBracketedPasteControlInput: true,
          ),
          isFalse,
        );
        expect(
          shouldInjectTerminalAttachmentViaMonkeyMuxControl(
            bracketedPasteMode: true,
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.tmux,
            hasSession: true,
            hasSessionName: true,
            supportsBracketedPasteControlInput: true,
          ),
          isFalse,
        );
        expect(
          shouldInjectTerminalAttachmentViaMonkeyMuxControl(
            bracketedPasteMode: true,
            isMuxActive: true,
            muxBackend: RemoteMuxBackend.monkeyMux,
            hasSession: false,
            hasSessionName: false,
            supportsBracketedPasteControlInput: true,
          ),
          isFalse,
        );
      });
    });

    group('deliverTerminalAttachmentPasteSegments', () {
      test('injects once without writing the raw terminal fallback', () async {
        var inputGeneration = 0;
        final injected = <String>[];
        final terminalOutput = <String>[];

        final result = await deliverTerminalAttachmentPasteSegments(
          segments: const ['first'],
          injectViaMonkeyMuxControl:
              shouldInjectTerminalAttachmentViaMonkeyMuxControl(
                bracketedPasteMode: true,
                isMuxActive: true,
                muxBackend: RemoteMuxBackend.monkeyMux,
                hasSession: true,
                hasSessionName: true,
                supportsBracketedPasteControlInput: true,
              ),
          injectInput: (segment) async {
            injected.add(segment);
            return true;
          },
          writeTerminalOutput: terminalOutput.add,
          initialInputGeneration: inputGeneration,
          currentInputGeneration: () => inputGeneration,
          recordDeliveredInput: () => inputGeneration++,
          blockedReason: () => null,
          waitBetweenSegments: () async {},
        );

        expect(injected, const ['first']);
        expect(terminalOutput, isEmpty);
        expect(result.deliveredSegmentCount, 1);
        expect(result.stopReason, isNull);
      });

      test('falls back when control declines before dispatch', () async {
        var inputGeneration = 0;
        final terminalOutput = <String>[];

        final result = await deliverTerminalAttachmentPasteSegments(
          segments: const ['first'],
          injectViaMonkeyMuxControl: true,
          injectInput: (_) async => false,
          writeTerminalOutput: terminalOutput.add,
          initialInputGeneration: inputGeneration,
          currentInputGeneration: () => inputGeneration,
          recordDeliveredInput: () => inputGeneration++,
          blockedReason: () => null,
          waitBetweenSegments: () async {},
        );

        expect(terminalOutput, const ['first']);
        expect(result.deliveredSegmentCount, 1);
        expect(result.stopReason, isNull);
      });

      test('does not retry an indeterminate control failure', () async {
        var inputGeneration = 0;
        final terminalOutput = <String>[];

        await expectLater(
          deliverTerminalAttachmentPasteSegments(
            segments: const ['first'],
            injectViaMonkeyMuxControl: true,
            injectInput: (_) async => throw StateError('acknowledgement lost'),
            writeTerminalOutput: terminalOutput.add,
            initialInputGeneration: inputGeneration,
            currentInputGeneration: () => inputGeneration,
            recordDeliveredInput: () => inputGeneration++,
            blockedReason: () => null,
            waitBetweenSegments: () async {},
          ),
          throwsA(isA<StateError>()),
        );

        expect(terminalOutput, isEmpty);
        expect(inputGeneration, 0);
      });

      test('rechecks input before a declined-control fallback', () async {
        var inputGeneration = 0;
        final terminalOutput = <String>[];

        final result = await deliverTerminalAttachmentPasteSegments(
          segments: const ['first'],
          injectViaMonkeyMuxControl: true,
          injectInput: (_) async {
            inputGeneration++;
            return false;
          },
          writeTerminalOutput: terminalOutput.add,
          initialInputGeneration: inputGeneration,
          currentInputGeneration: () => inputGeneration,
          recordDeliveredInput: () => inputGeneration++,
          blockedReason: () => null,
          waitBetweenSegments: () async {},
        );

        expect(terminalOutput, isEmpty);
        expect(result.deliveredSegmentCount, 0);
        expect(
          result.stopReason,
          TerminalAttachmentPasteStopReason.interveningInput,
        );
      });

      test(
        'stops after input arrives during the first control await',
        () async {
          var inputGeneration = 0;
          var waits = 0;
          final injected = <String>[];
          final terminalOutput = <String>[];

          final result = await deliverTerminalAttachmentPasteSegments(
            segments: const ['first', 'second'],
            injectViaMonkeyMuxControl: true,
            injectInput: (segment) async {
              injected.add(segment);
              inputGeneration++;
              return true;
            },
            writeTerminalOutput: terminalOutput.add,
            initialInputGeneration: inputGeneration,
            currentInputGeneration: () => inputGeneration,
            recordDeliveredInput: () => inputGeneration++,
            blockedReason: () => null,
            waitBetweenSegments: () async => waits++,
          );

          expect(injected, const ['first']);
          expect(terminalOutput, isEmpty);
          expect(waits, 0);
          expect(result.deliveredSegmentCount, 1);
          expect(
            result.stopReason,
            TerminalAttachmentPasteStopReason.interveningInput,
          );
        },
      );
    });

    group('refreshTerminalBracketedPasteModeFromMuxWindows', () {
      test('refreshes a stale disabled mode before terminal paste', () async {
        final output = <String>[];
        final terminal = Terminal(onOutput: output.add);
        final windows = Completer<Iterable<TmuxWindow>>();
        final refresh = refreshTerminalBracketedPasteModeFromMuxWindows(
          terminal: terminal,
          loadWindows: () => windows.future,
        );

        expect(terminal.bracketedPasteMode, isFalse);
        windows.complete(const [
          TmuxWindow(
            index: 0,
            name: 'copilot',
            isActive: true,
            terminalBracketedPasteMode: true,
          ),
        ]);

        expect(await refresh, (
          bracketedPasteMode: true,
          bracketedPasteModeKnown: true,
          activeWindowKey: '#0',
          kittyPasteEventsMode: null,
        ));
        expect(terminal.bracketedPasteMode, isTrue);

        pasteTerminalTextWithBracketedPasteMode(
          terminal: terminal,
          text: 'clipboard text',
          bracketedPasteMode: true,
        );

        expect(output, ['\x1b[200~clipboard text\x1b[201~']);
      });

      test('applies known disabled mode and preserves unknown mode', () async {
        final terminal = Terminal()..setBracketedPasteMode(true);

        expect(
          await refreshTerminalBracketedPasteModeFromMuxWindows(
            terminal: terminal,
            loadWindows: () async => const [
              TmuxWindow(
                index: 0,
                name: 'shell',
                isActive: true,
                terminalBracketedPasteMode: false,
              ),
            ],
          ),
          (
            bracketedPasteMode: false,
            bracketedPasteModeKnown: true,
            activeWindowKey: '#0',
            kittyPasteEventsMode: null,
          ),
        );

        terminal.setBracketedPasteMode(true);
        expect(
          await refreshTerminalBracketedPasteModeFromMuxWindows(
            terminal: terminal,
            loadWindows: () async => const [
              TmuxWindow(index: 0, name: 'legacy', isActive: true),
            ],
          ),
          (
            bracketedPasteMode: true,
            bracketedPasteModeKnown: false,
            activeWindowKey: '#0',
            kittyPasteEventsMode: null,
          ),
        );
      });

      test(
        'reports kitty paste events of the refreshed active window',
        () async {
          final refreshed =
              await refreshTerminalBracketedPasteModeFromMuxWindows(
                terminal: Terminal(),
                loadWindows: () async => const [
                  TmuxWindow(
                    index: 0,
                    name: 'shell',
                    isActive: false,
                    terminalKittyPasteEventsMode: false,
                  ),
                  TmuxWindow(
                    index: 1,
                    name: 'editor',
                    isActive: true,
                    terminalKittyPasteEventsMode: true,
                  ),
                ],
              );
          expect(refreshed.kittyPasteEventsMode, isTrue);
        },
      );

      test('returns the stable id for the refreshed active window', () async {
        final terminal = Terminal();

        expect(
          await refreshTerminalBracketedPasteModeFromMuxWindows(
            terminal: terminal,
            loadWindows: () async => const [
              TmuxWindow(
                index: 4,
                id: '@9',
                name: 'copilot',
                isActive: true,
                terminalBracketedPasteMode: true,
              ),
            ],
          ),
          (
            bracketedPasteMode: true,
            bracketedPasteModeKnown: true,
            activeWindowKey: '@9',
            kittyPasteEventsMode: null,
          ),
        );
      });

      test(
        'can conservatively paste without mutating cached terminal mode',
        () {
          final output = <String>[];
          final terminal = Terminal(onOutput: output.add)
            ..setBracketedPasteMode(true);

          pasteTerminalTextWithBracketedPasteMode(
            terminal: terminal,
            text: 'clipboard text',
            bracketedPasteMode: false,
          );

          expect(output, ['clipboard text']);
          expect(terminal.bracketedPasteMode, isTrue);
        },
      );
    });

    group('terminalAttachmentPasteTargetsCurrentMuxWindow', () {
      test(
        'rejects an optimistic window switch before its snapshot arrives',
        () {
          expect(
            terminalAttachmentPasteTargetsCurrentMuxWindow(
              hasPendingWindowSelection: true,
              pasteWindowKey: '@1',
              currentWindowKey: '@1',
            ),
            isFalse,
          );
        },
      );

      test('accepts the same settled window or an unavailable snapshot', () {
        expect(
          terminalAttachmentPasteTargetsCurrentMuxWindow(
            hasPendingWindowSelection: false,
            pasteWindowKey: '@1',
            currentWindowKey: '@1',
          ),
          isTrue,
        );
        expect(
          terminalAttachmentPasteTargetsCurrentMuxWindow(
            hasPendingWindowSelection: false,
            pasteWindowKey: '@1',
            currentWindowKey: null,
          ),
          isTrue,
        );
      });
    });

    group('shouldRetryTerminalPasteModeSettle', () {
      test('does not retry a failed refresh', () {
        expect(
          shouldRetryTerminalPasteModeSettle(
            refreshAttempted: true,
            refreshSucceeded: false,
            hasActiveWindow: true,
            modeReliable: false,
            targetsCurrentWindow: false,
          ),
          isFalse,
        );
      });

      test('only retries successful snapshots for window settling', () {
        expect(
          shouldRetryTerminalPasteModeSettle(
            refreshAttempted: true,
            refreshSucceeded: true,
            hasActiveWindow: true,
            modeReliable: false,
            targetsCurrentWindow: true,
          ),
          isFalse,
        );
        expect(
          shouldRetryTerminalPasteModeSettle(
            refreshAttempted: true,
            refreshSucceeded: true,
            hasActiveWindow: false,
            modeReliable: false,
            targetsCurrentWindow: true,
          ),
          isTrue,
        );
        expect(
          shouldRetryTerminalPasteModeSettle(
            refreshAttempted: true,
            refreshSucceeded: true,
            hasActiveWindow: true,
            modeReliable: true,
            targetsCurrentWindow: false,
          ),
          isTrue,
        );
        expect(
          shouldRetryTerminalPasteModeSettle(
            refreshAttempted: true,
            refreshSucceeded: true,
            hasActiveWindow: true,
            modeReliable: true,
            targetsCurrentWindow: true,
          ),
          isFalse,
        );
      });
    });

    group('enableAndroidPhotoPickerForTerminalMedia', () {
      test('enables the existing Android image picker implementation', () {
        final imagePicker = ImagePickerAndroid();

        final configuredPicker = enableAndroidPhotoPickerForTerminalMedia(
          imagePicker,
        );

        expect(identical(configuredPicker, imagePicker), isTrue);
        expect(configuredPicker.useAndroidPhotoPicker, isTrue);
      });

      test(
        'replaces fallback implementations with the Android implementation',
        () {
          final configuredPicker = enableAndroidPhotoPickerForTerminalMedia(
            _FakeImagePickerPlatform(),
          );

          expect(configuredPicker, isA<ImagePickerAndroid>());
          expect(configuredPicker.useAndroidPhotoPicker, isTrue);
        },
      );
    });

    group('platformFileFromPickedTerminalMedia', () {
      test('wraps photo-library media for terminal uploads', () async {
        final directory = Directory.systemTemp.createTempSync(
          'terminal-media-picker-',
        );
        addTearDown(() {
          if (directory.existsSync()) {
            directory.deleteSync(recursive: true);
          }
        });
        final mediaFile = File('${directory.path}/photo.jpg')
          ..writeAsBytesSync([1, 2, 3]);

        final file = await platformFileFromPickedTerminalMedia(
          XFile(mediaFile.path),
        );

        expect(file.name, 'photo.jpg');
        expect(file.path, mediaFile.path);
        expect(await file.length(), 3);
      });
    });

    group('detectTerminalFilePaths', () {
      test('returns supported file path ranges in text order', () {
        const text =
            'Open /var/log/app.log:42:7 and lib/main.dart but not feature/sftp-browser';
        final detectedPaths = detectTerminalFilePaths(text);

        expect(detectedPaths.map((path) => path.path).toList(), [
          '/var/log/app.log',
          'lib/main.dart',
        ]);
        expect(detectedPaths.map((path) => path.start).toList(), [
          text.indexOf('/var/log/app.log'),
          text.indexOf('lib/main.dart'),
        ]);
        expect(
          text.substring(detectedPaths.first.start, detectedPaths.first.end),
          '/var/log/app.log',
        );
      });

      test('detects Windows drive-letter paths', () {
        const text = r'Open C:\Users\demo\Documents\notes.txt now';
        final detectedPaths = detectTerminalFilePaths(text);

        expect(detectedPaths.map((path) => path.path), [
          'C:/Users/demo/Documents/notes.txt',
        ]);
        expect(detectedPaths.single.start, text.indexOf(r'C:\Users'));
        expect(
          text.substring(detectedPaths.single.start, detectedPaths.single.end),
          r'C:\Users\demo\Documents\notes.txt',
        );
      });

      test('ignores slash commands while keeping multi-segment and trailing-slash paths', () {
        const text =
            'Run /doit /compact /clear /skill:doit /skill:12 /init /dev /tmp '
            '/v1.0 /v1.0:42 /main.dart /? then open /tmp/ and /tmp/output.log '
            'and /main.dart:42:7 and ~/project and lib/main.dart';
        final detectedPaths = detectTerminalFilePaths(text);

        expect(detectedPaths.map((path) => path.path), [
          '/tmp/',
          '/tmp/output.log',
          '/main.dart',
          '~/project',
          'lib/main.dart',
        ]);
      });

      test('preserves wrapped paths across lines without welding trailing slash commands', () {
        expect(
          detectTerminalFilePaths('❯ /\nlib/main.dart').map((p) => p.path),
          ['lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('│ ❯ / │\n│ lib/main.dart │')
              .map((p) => p.path),
          ['lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('│ ❯ /doit │\n│ /help │').map((p) => p.path),
          isEmpty,
        );
        expect(
          detectTerminalFilePaths('│ /doit │\n│ /help │').map((p) => p.path),
          isEmpty,
        );
        expect(
          detectTerminalFilePaths('│ /doit │\n│ lib/main.dart │')
              .map((p) => p.path),
          ['lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('│ / │\n│ lib/main.dart │')
              .map((p) => p.path),
          ['lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('user@host:~\$ /doit\nlib/main.dart')
              .map((p) => p.path),
          ['~', 'lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('user@host:~\$ /\nlib/main.dart')
              .map((p) => p.path),
          ['~', 'lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('claude ❯ /doit\nlib/main.dart')
              .map((p) => p.path),
          ['lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths('user@host:~\$ cat /Users\n/me/app/main.dart')
              .map((p) => p.path),
          ['~', '/Users/me/app/main.dart'],
        );
        expect(
          detectTerminalFilePaths('Open /\nvar/log/app.log').map((p) => p.path),
          ['/var/log/app.log'],
        );
        expect(
          detectTerminalFilePaths('List /tmp/\n/compact').map((p) => p.path),
          ['/tmp/'],
        );
        expect(
          detectTerminalFilePaths('Open /tmp ▐\n/project/main.dart ▐')
              .map((p) => p.path),
          ['/tmp/project/main.dart'],
        );
        expect(
          detectTerminalFilePaths('Read /var █\n│ /log/app.log')
              .map((p) => p.path),
          ['/var/log/app.log'],
        );
        expect(
          detectTerminalFilePaths('/Users █\n│ /me/app/main.dart')
              .map((p) => p.path),
          ['/Users/me/app/main.dart'],
        );
        expect(
          detectTerminalFilePaths('Read /data █\n│ /MODEL12')
              .map((p) => p.path),
          ['/data/MODEL12'],
        );
        expect(
          detectTerminalFilePaths('Read /Us\ners/me/app/main.dart')
              .map((p) => p.path),
          ['/Users/me/app/main.dart'],
        );
        expect(
          detectTerminalFilePaths('Read /Users\n/me/app/main.dart')
              .map((p) => p.path),
          ['/Users/me/app/main.dart'],
        );
        expect(
          detectTerminalFilePaths('Open /Users/me/lib\n/main.dart')
              .map((p) => p.path),
          ['/Users/me/lib/main.dart'],
        );
        expect(
          detectTerminalFilePaths(
            'Read /Users/me/lib █\n│ /node_mo █\n│ dules/pkg/index.js',
          ).map((p) => p.path),
          ['/Users/me/lib/node_modules/pkg/index.js'],
        );
        expect(
          detectTerminalFilePaths(
            'Read /Users/me/lib █\n│ /node_mo █\n│ dules █\n│ /pkg/index.js │',
          ).map((p) => p.path),
          ['/Users/me/lib/node_modules/pkg/index.js'],
        );
      });

      test('finds what trying a path at every character finds', () {
        const wordStart = '(?<![A-Za-z0-9_.-])';
        final pattern = terminalFilePathPattern.pattern;
        expect(pattern, contains(wordStart));
        final everywhere = RegExp(pattern.replaceAll(wordStart, ''));
        List<(int, int, String)> find(RegExp pattern, String text) => [
          for (final match in pattern.allMatches(text))
            (match.start, match.end, match[0]!),
        ];

        const parts = [
          ...['/', '/', '/', './', '../', '~', '~/', 'C:/', r'D:\', r'\\srv\'],
          ...['lib', 'main.dart', '.git', 'my-file_2', 'v1.2', '..', 'a', '-'],
          ...['0123456789abcdef', 'eyJhbGciOi.J9-x_y', 'https://', '@2x'],
          ...['日本語', '🎉', 'é', ':12:5', '(3,4)', '[id]', 'My Files'],
          ...[
            ' ',
            ' ',
            '"',
            "'",
            ',',
            ':',
            ';',
            r'$',
            '&',
            '<',
            '>',
            '=',
            '\n',
          ],
        ];
        final random = Random(13);
        var found = 0;
        for (var i = 0; i < 20000; i++) {
          final text = [
            for (var j = 0; j <= random.nextInt(12); j++)
              parts[random.nextInt(parts.length)],
          ].join();
          // Also from within a word, or between the halves of an emoji.
          final cut = text.substring(random.nextInt(text.length));
          final matches = find(terminalFilePathPattern, cut);
          expect(matches, find(everywhere, cut), reason: cut);
          found += matches.length;
        }
        expect(found, greaterThan(5000));
      });

      test('reads a long word without a slash once', () {
        // Trying each character of the word as the start of a path takes many
        // seconds and then finds nothing at all.
        final word = 'deadbeef' * 32 * 1024;
        final matches = detectTerminalFilePathMatches(
          normalizeTerminalFilePathDetectionText('$word lib/main.dart'),
        );
        expect(matches.single.path, 'lib/main.dart');
      });
    });

    group('detectTerminalLinkAtTextOffset', () {
      test('detects an https link at the tapped offset', () {
        final detectedLink = detectTerminalLinkAtTextOffset(
          'Visit https://example.com/docs for details.',
          12,
        );

        expect(detectedLink, isNotNull);
        expect(detectedLink!.uri.toString(), 'https://example.com/docs');
      });

      test('normalizes case-insensitive www links to https', () {
        final detectedLink = detectTerminalLinkAtTextOffset(
          'Open WWW.github.com/features/copilot now',
          10,
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://www.github.com/features/copilot',
        );
      });

      test('returns null when the tapped offset is outside a link', () {
        expect(
          detectTerminalLinkAtTextOffset(
            'Visit https://example.com/docs for details.',
            2,
          ),
          isNull,
        );
      });

      test('detects visible tel links at the tapped offset', () {
        final detectedLink = detectTerminalLinkAtTextOffset(
          'Call tel:+15551234567 for help.',
          10,
        );

        expect(detectedLink, isNotNull);
        expect(detectedLink!.uri.toString(), 'tel:+15551234567');
      });

      test('detects file links at the tapped offset', () {
        final detectedLink = detectTerminalLinkAtTextOffset(
          'Open file:///srv/app/main.dart in the browser.',
          12,
        );

        expect(detectedLink, isNotNull);
        expect(detectedLink!.uri.toString(), 'file:///srv/app/main.dart');
      });

      test('reconstructs a URL split across rendered lines', () {
        const text =
            'See PR https://github.com/depoll-personal/LANbu-Han │\n'
            'dy/pull/187 for details';
        final detectedLink = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('https'),
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://github.com/depoll-personal/LANbu-Handy/pull/187',
        );
      });

      test('resolves a tap on a URL continuation line to the full URL', () {
        const text =
            'See PR https://github.com/depoll-personal/LANbu-Han │\n'
            'dy/pull/187 for details';
        final detectedLink = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('dy/pull'),
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://github.com/depoll-personal/LANbu-Handy/pull/187',
        );
      });

      test('reconstructs a URL wrapped past a TUI gutter and scrollbar', () {
        const text =
            'See https://github.com/depoll-personal/LANbu-Han █\n'
            '  dy/pull/187 done                              █';
        final detectedLink = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('https'),
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://github.com/depoll-personal/LANbu-Handy/pull/187',
        );
      });

      test('reconstructs a URL wrapped after a trailing slash (Copilot)', () {
        const text =
            'See PR #590 at https://github.com/ │\n'
            'depollsoft/MonkeySSH/pull/590 done';
        final detectedLink = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('depollsoft'),
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://github.com/depollsoft/MonkeySSH/pull/590',
        );
      });

      test('does not weld prose onto a URL across a plain newline', () {
        // A complete URL ending a line followed by ordinary prose has no
        // gutter/border chrome at the boundary, so the next line must not be
        // welded onto the URL (which would resolve a corrupted destination).
        const text = 'Homepage: https://example.com\nReturns a list of users';

        expect(
          detectTerminalLinkAtTextOffset(
            text,
            text.indexOf('https'),
          )?.uri.toString(),
          'https://example.com',
        );
      });

      test('does not weld a following sentence onto a bare URL line', () {
        const text = 'https://example.com\nDone.';

        expect(
          detectTerminalLinkAtTextOffset(text, 4)?.uri.toString(),
          'https://example.com',
        );
      });

      test('does not merge adjacent bare-URL list items', () {
        const text =
            '- https://github.com/depoll/a/pull/1\n'
            '- https://github.com/depoll/b/pull/2';

        expect(
          detectTerminalLinkAtTextOffset(
            text,
            text.indexOf('github.com/depoll/a'),
          )?.uri.toString(),
          'https://github.com/depoll/a/pull/1',
        );
        expect(
          detectTerminalLinkAtTextOffset(
            text,
            text.indexOf('github.com/depoll/b'),
          )?.uri.toString(),
          'https://github.com/depoll/b/pull/2',
        );
      });

      test('excludes a box border flush against the end of a URL', () {
        // A TUI (e.g. Copilot CLI) char-wraps a URL against its right box border
        // with no separating space, so the border glyph sits immediately after
        // the URL. The border must not be swallowed into the link.
        const text =
            '\u2502https://github.com/depollsoft/MonkeySSH/pull/590\u2502';
        final detectedLink = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('https'),
        );

        expect(detectedLink, isNotNull);
        expect(
          detectedLink!.uri.toString(),
          'https://github.com/depollsoft/MonkeySSH/pull/590',
        );
      });

      test('reconstructs a URL char-wrapped flush against box borders', () {
        // Copilot CLI on a narrow screen char-wraps a URL flush against the box
        // borders on both rendered lines, with no spaces separating the URL
        // fragments from the U+2502 borders.
        const text =
            '\u2502https://github.com/depollsoft/Mon\u2502\n'
            '\u2502keySSH/pull/592 ok\u2502';
        final detectedFirstHalf = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('https'),
        );
        final detectedSecondHalf = detectTerminalLinkAtTextOffset(
          text,
          text.indexOf('keySSH'),
        );

        const expected = 'https://github.com/depollsoft/MonkeySSH/pull/592';
        expect(detectedFirstHalf?.uri.toString(), expected);
        expect(detectedSecondHalf?.uri.toString(), expected);
      });
    });

    group('resolveTerminalFileLinkPath', () {
      for (final (link, path) in <(String, String)>[
        (
          '.github/workflows/deploy-pr-preview.yml#L223',
          '.github/workflows/deploy-pr-preview.yml',
        ),
        ('lib/main.dart#L12-L24', 'lib/main.dart'),
        ('./lib/main.dart:12:3', 'lib/main.dart'),
        ('../src/main.dart?view=source#L12', '../src/main.dart'),
        ('README.md#overview', './README.md'),
        ('README.md:12', './README.md'),
        ('./README.md:12', './README.md'),
        ('main.dart:12:3', './main.dart'),
        ('README.md:12#L12', './README.md'),
        ('.env:12', './.env'),
        ('123.dart:12', './123.dart'),
        ('MSG.HL7', './MSG.HL7'),
        ('file:///data/MSG.HL7', '/data/MSG.HL7'),
        ('lib/report.txt!', 'lib/report.txt!'),
        ('lib/a%3B', './lib/a;'),
        ('lib/main.dart%3A12', 'lib/main.dart:12'),
        ('src#overview', './src'),
        ('/srv/app/main.dart#L12', '/srv/app/main.dart'),
        (
          '/home/test/.cache/monkeyssh/uploads/clipboard-123.png',
          '/home/test/.cache/monkeyssh/uploads/clipboard-123.png',
        ),
        ('~/project/main.dart#L12', '~/project/main.dart'),
        ('lib/my%20file.dart#L12', 'lib/my file.dart'),
        ('lib/my%2520file.dart', 'lib/my%20file.dart'),
        ('lib/hash%23name.dart#L12', 'lib/hash#name.dart'),
        ('file://build-host/srv/app/main.dart#L12', '/srv/app/main.dart'),
        ('file:///srv/app/main.dart:12:3', '/srv/app/main.dart'),
        ('file:///var/log/app.log', '/var/log/app.log'),
        ('file:///srv/my%20app/main.dart', '/srv/my app/main.dart'),
        (r'C:\project\main.dart#L12', 'C:/project/main.dart'),
        ('C:%5Cproject%5Cmain.dart#L12', 'C:/project/main.dart'),
        ('C:%2fproject%2fmain.dart#L12', 'C:/project/main.dart'),
        ('file:///C:%5Cproject%5Cmain.dart', '/C:/project/main.dart'),
      ]) {
        test('resolves $link to a remote path', () {
          expect(resolveTerminalFileLinkPath(link), path);
        });
      }

      for (final link in [
        'https://example.com/main.dart#L12',
        'www.example.com/main.dart',
        'mailto:test@example.com',
        'tel:1234',
        'custom:12',
        'localhost:8080',
        'javascript:alert(1)',
        'data:text/plain,hello',
        'vscode://file/srv/app/main.dart',
        '//other-host/srv/app/main.dart',
        '%2F%2Fother-host/srv/app/main.dart',
        '%5C%5Cother-host%5Cshare%5Cmain.dart',
        '%2F%5Cother-host/share/main.dart',
        '%5C%2Fother-host/share/main.dart',
        'file:%5C%5Cother-host%5Cshare%5Cmain.dart',
        'file://build-host',
        'lib/%FF.dart',
        'file:///tmp/%FF.log',
        '',
        '#L12',
        '?view=source',
        '.',
        '..',
      ]) {
        test('does not treat $link as a remote file link', () {
          expect(resolveTerminalFileLinkPath(link), isNull);
        });
      }
    });

    group('isTerminalFileUri', () {
      test('accepts file URIs with a path', () {
        expect(isTerminalFileUri(Uri.parse('file:///srv/app')), isTrue);
        expect(isTerminalFileUri(Uri.parse('file://host/srv/app')), isTrue);
      });

      test('rejects non-file and pathless file URIs', () {
        expect(isTerminalFileUri(Uri.parse('https://example.com')), isFalse);
        expect(isTerminalFileUri(Uri.parse('file://host')), isFalse);
      });

      test('treats file URIs as resolvable but not launchable', () {
        final uri = Uri.parse('file:///srv/app/main.dart');
        expect(isResolvableTerminalLinkUri(uri), isTrue);
        expect(isLaunchableTerminalUri(uri), isFalse);
      });
    });

    group('detectTerminalFilePathAtTextOffset', () {
      test('detects an absolute remote path at the tapped offset', () {
        final detectedPath = detectTerminalFilePathAtTextOffset(
          'Open /var/log/nginx/access.log in SFTP.',
          12,
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '/var/log/nginx/access.log');
      });

      test('detects tilde-prefixed paths at the tapped offset', () {
        final detectedPath = detectTerminalFilePathAtTextOffset(
          'Open ~/.config/ghostty/config in SFTP.',
          10,
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '~/.config/ghostty/config');
      });

      test('detects absolute paths split across wrapped lines', () {
        const text =
            'Open /srv/app/lib/presentation/screens/\nterminal_screen.dart next.';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('terminal_screen'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/srv/app/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test('detects paths split across indented continuation lines', () {
        const text =
            'Open /srv/app/lib/presentation/\n'
            '    screens/terminal_screen.dart next.';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('screens'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/srv/app/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test(
        'detects relative paths split immediately after a directory slash',
        () {
          const text =
              'Open lib/presentation/\n'
              '    screens/terminal_screen.dart next.';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('screens'),
          );

          expect(detectedPath, isNotNull);
          expect(
            detectedPath!.path,
            'lib/presentation/screens/terminal_screen.dart',
          );
        },
      );

      test('detects tilde-root paths split before the next segment', () {
        const text = 'Open ~/\nCode/flutty next.';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('Code'),
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '~/Code/flutty');
      });

      test(
        'detects absolute paths that resume with a slash after leading context',
        () {
          const text = 'Open /Users/tester\n/project/lib/main.dart next.';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('project/lib'),
          );

          expect(detectedPath, isNotNull);
          expect(detectedPath!.path, '/Users/tester/project/lib/main.dart');
        },
      );

      test('ignores colored guide prefixes in continuation indentation', () {
        const text =
            'Open /srv/app/lib/presentation/\n'
            '│   screens/terminal_screen.dart next.';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('screens'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/srv/app/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test('detects paths split across TUI guide continuation rows', () {
        const text =
            "│ p = Path('/Users/depoll/.copilot/session-state/6745\n"
            "  │ 9a12-f8a8-405a-a838-2fc3a30dadd4/plan.md')";
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('9a12'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/Users/depoll/.copilot/session-state/67459a12-f8a8-405a-a838-2fc3a30dadd4/plan.md',
        );
      });

      test('detects tilde paths split across TUI guide continuation rows', () {
        const text =
            '│ Edit ~/Code/flutty.worktrees/fix-local-path-link-sepa\n'
            '  │ rators/lib/presentation/screens/terminal_screen.dart';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('rators'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty.worktrees/fix-local-path-link-separators/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test(
        'detects tilde paths split across unindented continuation lines',
        () {
          const text =
              'Edit ~/Code/flutty.worktrees/fix-sftp-local-path-link\n'
              's/lib/presentation/screens/terminal_screen.dart';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('terminal_screen'),
          );

          expect(detectedPath, isNotNull);
          expect(
            detectedPath!.path,
            '~/Code/flutty.worktrees/fix-sftp-local-path-links/lib/presentation/screens/terminal_screen.dart',
          );
        },
      );

      test('detects local paths split across three wrapped lines', () {
        const text =
            'Read ~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/\n'
            'presentation/widgets/terminal_text_input_handler.dar\n'
            't';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.lastIndexOf('t'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/presentation/widgets/terminal_text_input_handler.dart',
        );
      });

      test('detects local paths split across three TUI continuation rows', () {
        const text =
            '│ Read ~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/\n'
            '│ presentation/widgets/terminal_text_input_handler.dar\n'
            '│ t';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.lastIndexOf('t'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/presentation/widgets/terminal_text_input_handler.dart',
        );
      });

      test(
        'detects paths split across lines ending with a scrollbar glyph',
        () {
          const text =
              'Read ~/Code/flutty/lib/presentation/screens/   █\n'
              'terminal_screen.dart for the link logic.       █';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('terminal_screen'),
          );

          expect(detectedPath, isNotNull);
          expect(
            detectedPath!.path,
            '~/Code/flutty/lib/presentation/screens/terminal_screen.dart',
          );
        },
      );

      test('detects absolute paths split before a right-edge scrollbar', () {
        const text =
            'Open /srv/app/lib/presentation/                ▐\n'
            'screens/terminal_screen.dart next.            ▐';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('screens'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/srv/app/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test('detects paths split across three scrollbar-padded rows', () {
        const text =
            'Read ~/Code/flutty/lib/                        ▌\n'
            'presentation/widgets/terminal_text_input_handl ▌\n'
            'er.dart for review.                            ▌';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('er.dart'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty/lib/presentation/widgets/terminal_text_input_handler.dart',
        );
      });

      test(
        'detects paths split across mixed scrollbar thumb and track rows',
        () {
          const text =
              'Read /srv/app/lib/presentation/screens/        ░\n'
              'terminal_screen.dart for the link logic.       █';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('terminal_screen'),
          );

          expect(detectedPath, isNotNull);
          expect(
            detectedPath!.path,
            '/srv/app/lib/presentation/screens/terminal_screen.dart',
          );
        },
      );

      test('drops wrapped result counts from grep-style file path matches', () {
        const text =
            '(~/Code/flutty.worktrees/fix-swipe-keyboard-typing/test/\n'
            'widget/terminal_text_input_handler_test.dart)6 lines found';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('terminal_text_input_handler_test.dart'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/test/widget/terminal_text_input_handler_test.dart',
        );
      });

      test('keeps suffix taps inside the hit-test range for stack traces', () {
        const line = 'Error in /srv/app/lib/main.dart:42:7';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          line,
          line.indexOf('42'),
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '/srv/app/lib/main.dart');
        expect(
          line.substring(detectedPath.start, detectedPath.end),
          '/srv/app/lib/main.dart',
        );
      });

      test('ignores plain filenames without any path context', () {
        expect(
          detectTerminalFilePathAtTextOffset('Inspect main.dart next.', 12),
          isNull,
        );
      });

      test('detects dot-relative paths', () {
        final detectedPath = detectTerminalFilePathAtTextOffset(
          'Inspect ../lib/main.dart next.',
          12,
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '../lib/main.dart');
      });

      test('stops before shell operators that follow a wrapped path', () {
        const text =
            'cd /Users/depoll/Code/flutty.worktrees/fix-main-ci&& git status';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('fix-main-ci'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '/Users/depoll/Code/flutty.worktrees/fix-main-ci',
        );
        expect(
          text.substring(detectedPath.start, detectedPath.end),
          '/Users/depoll/Code/flutty.worktrees/fix-main-ci',
        );
      });

      test('drops wrapped view line-range suffixes from detected paths', () {
        const text =
            '~/Code/flutty.worktrees/fix-local-path-link-separators/'
            'lib/presentation/screens/terminal_screen.dartL360:430';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('terminal_screen'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          '~/Code/flutty.worktrees/fix-local-path-link-separators/lib/presentation/screens/terminal_screen.dart',
        );
      });

      test(
        'ignores separate view metadata rows after wrapped worktree paths',
        () {
          const text =
              'Read terminal_screen.dart\n'
              '~/Code/flutty.worktrees/session-resumption-all-provide\n'
              'rs/lib/presentation/screens/terminal_screen.dart\n'
              '└ L330:390 (61 lines read)';
          final detectedPath = detectTerminalFilePathAtTextOffset(
            text,
            text.indexOf('session-resumption'),
          );

          expect(detectedPath, isNotNull);
          expect(
            detectedPath!.path,
            '~/Code/flutty.worktrees/session-resumption-all-providers/lib/presentation/screens/terminal_screen.dart',
          );
          expect(
            detectTerminalFilePathAtTextOffset(text, text.indexOf('L330')),
            isNull,
          );
        },
      );

      test('detects prompt-style explicit paths after ordinary prose rows', () {
        const text =
            'metadata rows no longer get folded into the path\n'
            '~/Code/flutty [⇢main]';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('Code'),
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '~/Code/flutty');
      });

      test('does not merge separate absolute paths on adjacent lines', () {
        const text = '/tmp/foo\n/var/log/app.log';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('/var/log'),
        );

        expect(detectedPath, isNotNull);
        expect(detectedPath!.path, '/var/log/app.log');
      });

      test('does not merge separate relative paths on adjacent lines', () {
        const text =
            'lib/presentation/screens/terminal_screen.dart\n'
            'test/widget/terminal_screen_selection_test.dart';
        final detectedPath = detectTerminalFilePathAtTextOffset(
          text,
          text.indexOf('test/widget'),
        );

        expect(detectedPath, isNotNull);
        expect(
          detectedPath!.path,
          'test/widget/terminal_screen_selection_test.dart',
        );
      });

      test('ignores branch-like slash paths without a file-like basename', () {
        expect(
          detectTerminalFilePathAtTextOffset(
            'Inspect feature/sftp-browser next.',
            12,
          ),
          isNull,
        );
      });

      test('does not weld slash commands across rendered lines', () {
        const commandsText = '❯ /doit\n/help';
        expect(detectTerminalFilePaths(commandsText), isEmpty);

        const commandBeforePath = '❯ /doit\nlib/main.dart';
        expect(
          detectTerminalFilePaths(commandBeforePath).map((path) => path.path),
          ['lib/main.dart'],
        );

        const pathBeforeCommand = 'Read /tmp/output.log\n/compact';
        expect(
          detectTerminalFilePaths(pathBeforeCommand).map((path) => path.path),
          ['/tmp/output.log'],
        );
      });

      test('returns null when the tapped offset is outside the path', () {
        expect(
          detectTerminalFilePathAtTextOffset(
            'Open /var/log/nginx/access.log in SFTP.',
            2,
          ),
          isNull,
        );
      });
    });

    group('resolveTerminalFilePathSegmentOnRow', () {
      test('excludes continuation indentation from the visible segment', () {
        const snapshotText =
            'Open /srv/app/lib/presentation/\n'
            '    screens/terminal_screen.dart next.';
        const rowText = '    screens/terminal_screen.dart next.';
        expect(
          resolveTerminalFilePathSegmentOnRowForPath(
            snapshotText: snapshotText,
            rowText: rowText,
            rowStartOffset: snapshotText.indexOf(rowText),
            rowColumnOffsets: List<int>.generate(rowText.length + 1, (i) => i),
            path: '/srv/app/lib/presentation/screens/terminal_screen.dart',
          ),
          (text: 'screens/terminal_screen.dart', startColumn: 4, endColumn: 31),
        );
      });

      test('excludes TUI guide prefixes from wrapped visible segments', () {
        const snapshotText =
            "│ p = Path('/Users/depoll/.copilot/session-state/6745\n"
            "  │ 9a12-f8a8-405a-a838-2fc3a30dadd4/plan.md')";
        const rowText = '  │ 9a12-f8a8-405a-a838-2fc3a30dadd4/plan.md\')';
        expect(
          resolveTerminalFilePathSegmentOnRowForPath(
            snapshotText: snapshotText,
            rowText: rowText,
            rowStartOffset: snapshotText.indexOf(rowText),
            rowColumnOffsets: List<int>.generate(rowText.length + 1, (i) => i),
            path: '/Users/depoll/.copilot/session-state/67459a12-f8a8-405a-a838-2fc3a30dadd4/plan.md',
          ),
          (
            text: '9a12-f8a8-405a-a838-2fc3a30dadd4/plan.md',
            startColumn: 4,
            endColumn: 43,
          ),
        );
      });

      test('excludes guide prefixes from wrapped tilde path segments', () {
        const snapshotText =
            '│ Edit ~/Code/flutty.worktrees/fix-local-path-link-sepa\n'
            '  │ rators/lib/presentation/screens/terminal_screen.dart';
        const rowText =
            '  │ rators/lib/presentation/screens/terminal_screen.dart';
        expect(
          resolveTerminalFilePathSegmentOnRowForPath(
            snapshotText: snapshotText,
            rowText: rowText,
            rowStartOffset: snapshotText.indexOf(rowText),
            rowColumnOffsets: List<int>.generate(rowText.length + 1, (i) => i),
            path: '~/Code/flutty.worktrees/fix-local-path-link-separators/lib/presentation/screens/terminal_screen.dart',
          ),
          (
            text: 'rators/lib/presentation/screens/terminal_screen.dart',
            startColumn: 4,
            endColumn: 55,
          ),
        );
      });

      test(
        'keeps unindented continuation rows anchored to the first path cell',
        () {
          const snapshotText =
              'Edit ~/Code/flutty.worktrees/fix-sftp-local-path-link\n'
              's/lib/presentation/screens/terminal_screen.dart';
          const rowText = 's/lib/presentation/screens/terminal_screen.dart';
          expect(
            resolveTerminalFilePathSegmentOnRowForPath(
              snapshotText: snapshotText,
              rowText: rowText,
              rowStartOffset: snapshotText.indexOf(rowText),
              rowColumnOffsets: List<int>.generate(
                rowText.length + 1,
                (i) => i,
              ),
              path: '~/Code/flutty.worktrees/fix-sftp-local-path-links/lib/presentation/screens/terminal_screen.dart',
            ),
            (
              text: 's/lib/presentation/screens/terminal_screen.dart',
              startColumn: 0,
              endColumn: 46,
            ),
          );
        },
      );

      test('resolves single-character third-line path continuations', () {
        const snapshotText =
            'Read ~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/\n'
            'presentation/widgets/terminal_text_input_handler.dar\n'
            't';
        const rowText = 't';
        expect(
          resolveTerminalFilePathSegmentOnRowForPath(
            snapshotText: snapshotText,
            rowText: rowText,
            rowStartOffset: snapshotText.lastIndexOf(rowText),
            rowColumnOffsets: List<int>.generate(rowText.length + 1, (i) => i),
            path: '~/Code/flutty.worktrees/fix-swipe-keyboard-typing/lib/presentation/widgets/terminal_text_input_handler.dart',
          ),
          (text: 't', startColumn: 0, endColumn: 0),
        );
      });
    });

    group('normalizeTerminalLinkCandidate', () {
      test('prepends https for uppercase www links', () {
        expect(
          normalizeTerminalLinkCandidate('WWW.example.com/docs'),
          'https://WWW.example.com/docs',
        );
      });
    });

    group('isLaunchableTerminalUri', () {
      test('allows supported external link schemes', () {
        expect(
          isLaunchableTerminalUri(Uri.parse('https://example.com')),
          isTrue,
        );
        expect(
          isLaunchableTerminalUri(Uri.parse('mailto:test@example.com')),
          isTrue,
        );
        expect(isLaunchableTerminalUri(Uri.parse('tel:+15551234567')), isTrue);
      });

      test('rejects unsupported schemes', () {
        expect(
          isLaunchableTerminalUri(Uri.parse('file:///tmp/test.txt')),
          isFalse,
        );
        expect(
          isLaunchableTerminalUri(Uri.parse('intent://example.com')),
          isFalse,
        );
      });
    });

    group('isSupportedTerminalFilePath', () {
      test('allows explicit paths and conservative relative file paths', () {
        expect(isSupportedTerminalFilePath('/var/log/app.log'), isTrue);
        expect(isSupportedTerminalFilePath(r'C:\Users\demo\notes.txt'), isTrue);
        expect(isSupportedTerminalFilePath('C:/Users/demo/notes.txt'), isTrue);
        expect(isSupportedTerminalFilePath('~/.ssh/config'), isTrue);
        expect(isSupportedTerminalFilePath('lib/main.dart'), isTrue);
        expect(isSupportedTerminalFilePath('../lib/main.dart'), isTrue);
        expect(isSupportedTerminalFilePath('feature/sftp-browser'), isFalse);
        expect(isSupportedTerminalFilePath('//example.com/path'), isFalse);
      });
    });

    group('shouldActivateTerminalFilePath', () {
      test('activates unambiguous explicit paths without verification', () {
        expect(
          shouldActivateTerminalFilePath(
            '/var/log/app.log',
            hasVerifiedPath: false,
          ),
          isTrue,
        );
        expect(
          shouldActivateTerminalFilePath(
            '~/.ssh/config',
            hasVerifiedPath: false,
          ),
          isTrue,
        );
        expect(
          shouldActivateTerminalFilePath(
            r'C:\Users\demo\notes.txt',
            hasVerifiedPath: false,
          ),
          isTrue,
        );
      });

      test('only activates ambiguous slash commands after verification', () {
        expect(
          shouldActivateTerminalFilePath('/commands', hasVerifiedPath: false),
          isFalse,
        );
        expect(
          shouldActivateTerminalFilePath('/commands', hasVerifiedPath: true),
          isTrue,
        );
      });

      test('only activates ambiguous explicit paths after verification', () {
        expect(
          hasAmbiguousTerminalFilePathParsing('/srv/app/lib/main.dartlines'),
          isTrue,
        );
        expect(
          shouldActivateTerminalFilePath(
            '/srv/app/lib/main.dartlines',
            hasVerifiedPath: false,
          ),
          isFalse,
        );
        expect(
          shouldActivateTerminalFilePath(
            '/srv/app/lib/main.dartlines',
            hasVerifiedPath: true,
          ),
          isTrue,
        );
      });

      test('only activates conservative relative paths after verification', () {
        expect(
          shouldActivateTerminalFilePath(
            'lib/main.dart',
            hasVerifiedPath: false,
          ),
          isFalse,
        );
        expect(
          shouldActivateTerminalFilePath(
            'lib/main.dart',
            hasVerifiedPath: true,
          ),
          isTrue,
        );
        expect(
          shouldActivateTerminalFilePath(
            '../lib/main.dart',
            hasVerifiedPath: false,
          ),
          isFalse,
        );
        expect(
          shouldActivateTerminalFilePath(
            '../lib/main.dart',
            hasVerifiedPath: true,
          ),
          isTrue,
        );
      });
    });

    group('resolveForgivingTerminalTapOffsets', () {
      test('checks nearby horizontal and adjacent-row cells first', () {
        expect(
          resolveForgivingTerminalTapOffsets(const CellOffset(10, 5)).take(8),
          const [
            CellOffset(10, 5),
            CellOffset(9, 5),
            CellOffset(11, 5),
            CellOffset(8, 5),
            CellOffset(12, 5),
            CellOffset(7, 5),
            CellOffset(13, 5),
            CellOffset(6, 5),
          ],
        );
      });

      test('skips rows that are not on screen', () {
        final offsets = resolveForgivingTerminalTapOffsets(
          const CellOffset(10, 5),
          shownRows: (first: 5, last: 9),
        );
        expect(offsets.first, const CellOffset(10, 5));
        expect(offsets.map((offset) => offset.y).toSet(), {5, 6});
      });
    });

    group('resolveTerminalPathInlineUnderline', () {
      test('returns the requested cell range', () {
        expect(
          resolveTerminalPathInlineUnderline(
            row: 12,
            startColumn: 4,
            endColumn: 18,
            rowCount: 100,
            columnCount: 80,
          ),
          (row: 12, startColumn: 4, endColumn: 18),
        );
      });

      test('clamps columns to the terminal width', () {
        expect(
          resolveTerminalPathInlineUnderline(
            row: 2,
            startColumn: -4,
            endColumn: 100,
            rowCount: 20,
            columnCount: 80,
          ),
          (row: 2, startColumn: 0, endColumn: 79),
        );
      });

      test('returns null for invalid rows or empty terminal width', () {
        expect(
          resolveTerminalPathInlineUnderline(
            row: -1,
            startColumn: 0,
            endColumn: 4,
            rowCount: 20,
            columnCount: 80,
          ),
          isNull,
        );
        expect(
          resolveTerminalPathInlineUnderline(
            row: 20,
            startColumn: 0,
            endColumn: 4,
            rowCount: 20,
            columnCount: 80,
          ),
          isNull,
        );
        expect(
          resolveTerminalPathInlineUnderline(
            row: 0,
            startColumn: 0,
            endColumn: 4,
            rowCount: 20,
            columnCount: 0,
          ),
          isNull,
        );
      });

      test('returns null when the normalized range is empty', () {
        expect(
          resolveTerminalPathInlineUnderline(
            row: 0,
            startColumn: 8,
            endColumn: 4,
            rowCount: 20,
            columnCount: 80,
          ),
          isNull,
        );
      });
    });

    group('isTerminalPathContinuationAcrossLines', () {
      for (final (previous, next, expected) in <(String, String, bool)>[
        (
          'Edit ~/Code/flutty.worktrees/fix-sftp-local-path-link',
          's/lib/presentation/screens/terminal_screen.dart',
          true,
        ),
        ('Read terminal_screen.dart', 'Read sftp_screen.dart', false),
        (
          'Read terminal_screen.dart',
          '~/Code/flutty.worktrees/session-resumption-all-provide',
          false,
        ),
        (
          '~/Code/flutty.worktrees/session-resumption-all-provide',
          '└ L330:390 (61 lines read)',
          false,
        ),
        ('/tmp/foo', '/var/log/app.log', false),
        ('Open lib/presentation/', 'screens/terminal_screen.dart', true),
        ('Open ~/', 'Code/flutty', true),
        ('Open /', 'var/log/app.log', true),
        ('Open /Users/tester', '/project/lib/main.dart', true),
        (
          'lib/presentation/screens/terminal_screen.dart',
          'test/widget/terminal_screen_selection_test.dart',
          false,
        ),
        (
          'metadata rows no longer get folded into the path',
          '~/Code/flutty [⇢main]',
          false,
        ),
        ('❯ /', 'lib/main.dart', false),
        ('│ ❯ / │', '│ lib/main.dart │', false),
        ('│ / │', '│ lib/main.dart │', false),
        ('❯ /doit', '/help', false),
        ('│ ❯ /doit │', '│ /help │', false),
        ('│ /doit │', '│ /help │', false),
        ('│ /doit │', '│ lib/main.dart │', false),
        ('❯ /doit', 'lib/main.dart', false),
        ('❯ /doit', '/tmp/output.log', false),
        (r'user@host:~$ /doit', 'lib/main.dart', false),
        (r'user@host:~$ /', 'lib/main.dart', false),
        (r'user@host:~$ /doit', '/tmp/output.log', false),
        ('claude ❯ /doit', 'lib/main.dart', false),
        ('copilot> /doit', 'lib/main.dart', false),
        ('user@host ~/repo % /doit', 'lib/main.dart', false),
        ('root@host:/# /compact', 'lib/main.dart', false),
        (r'user@host:~$ cat /Users', '/me/app/main.dart', true),
        ('Read /tmp/output.log', '/compact', false),
        ('Read /tmp/', '/compact', false),
        ('List /tmp/', '/compact', false),
        ('Open /tmp ▐', '/project/main.dart ▐', true),
        ('Read /var █', '│ /log/app.log', true),
        ('/Users █', '│ /me/app/main.dart', true),
        ('Read /data █', '│ /MODEL12', true),
        ('/Users/me/lib █', '│ /MODEL12', true),
        ('/Users █', '│ ~/Code/app', false),
        ('Read /Us', 'ers/me/app/main.dart', true),
        ('Read /Users', '/me/app/main.dart', true),
        ('ファイル /Users', '/me/app/main.dart', true),
        ('Open /Users/me/lib', '/main.dart', true),
        ('See https://example.com █', '│ /login', true),
        ('See https://example.com', '/login', false),
        ('See https://example.com', 'Done.', false),
        (
          '│ https://first.example.com/a │',
          '│ https://second.example.com/b │',
          false,
        ),
      ]) {
        test('joins "$previous" to "$next": $expected', () {
          expect(
            isTerminalPathContinuationAcrossLines(
              previousLineText: previous,
              nextLineText: next,
            ),
            expected,
          );
        });
      }
    });

    group('resolveTerminalPathSnapshotRowRange', () {
      test('preserves context across three-row gutter-wrapped paths from every row', () {
        const lines = [
          'Read /Users/me/lib █',
          '│ /node_mo █',
          '│ dules/pkg/index.js',
        ];
        for (var row = 0; row < lines.length; row++) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: lines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => lines[i],
          );
          expect(range.startRow, 0, reason: 'tapped row $row');
          expect(range.endRow, 2, reason: 'tapped row $row');
        }
      });

      test(
        'preserves context across four-row wraps with a slashless middle row',
        () {
          const lines = [
            'Read /Users/me/lib █',
            '│ /node_mo █',
            '│ dules █',
            '│ /pkg/index.js │',
          ];
          for (var row = 0; row < lines.length; row++) {
            final range = resolveTerminalPathSnapshotRowRange(
              lineCount: lines.length,
              row: row,
              isWrappedAt: (_) => false,
              lineTextAt: (i) => lines[i],
            );
            expect(range.startRow, 0, reason: 'tapped row $row');
            expect(range.endRow, 3, reason: 'tapped row $row');
          }
        },
      );

      test(
        'preserves context across multi-row gutter-wrapped URLs from every row',
        () {
          const lines = [
            'See https://example.com █',
            '│ /oauth █',
            '│ /callback │',
          ];
          for (var row = 0; row < lines.length; row++) {
            final range = resolveTerminalPathSnapshotRowRange(
              lineCount: lines.length,
              row: row,
              isWrappedAt: (_) => false,
              lineTextAt: (i) => lines[i],
            );
            expect(range.startRow, 0, reason: 'tapped row $row');
            expect(range.endRow, 2, reason: 'tapped row $row');
          }
          final fullText = lines.join('\n');
          expect(
            detectTerminalLinkAtTextOffset(
              fullText,
              fullText.indexOf('callback'),
            )?.uri.toString(),
            'https://example.com/oauth/callback',
          );
        },
      );

      test(
        'keeps bordered slash commands separate from a following path row',
        () {
          const lines = ['│ /doit │', '│ /help │', '│ lib/main.dart │'];
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: lines.length,
            row: 2,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => lines[i],
          );
          expect(range.startRow, 2);
          expect(range.endRow, 2);
        },
      );

      test('resolves long 16-row gutter-wrapped slashless URLs consistently from every row', () {
        final fragments = List<String>.generate(
          15,
          (index) => 'chunk${index.toString().padLeft(2, '0')}abcdef',
        );
        final lines = <String>[
          '│ https://example.com/oauth?state=seed00 │',
          for (final fragment in fragments) '│ $fragment │',
        ];
        final expectedUrl =
            'https://example.com/oauth?state=seed00${fragments.join()}';

        for (var row = 0; row < lines.length; row++) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: lines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => lines[i],
          );
          expect(range.startRow, 0, reason: 'tapped row $row');
          expect(range.endRow, lines.length - 1, reason: 'tapped row $row');
        }

        final fullText = lines.join('\n');
        expect(
          detectTerminalLinkAtTextOffset(
            fullText,
            fullText.indexOf(fragments.last),
          )?.uri.toString(),
          expectedUrl,
        );
      });

      test('bounds work and keeps anchored spans consistent past the line limit', () {
        final longUrlLines = <String>[
          '│ https://example.com/oauth?state=seed00 │',
          for (var i = 1; i < 140; i++)
            '│ frag${i.toString().padLeft(3, '0')}abcdef │',
        ];
        for (final row in const [0, 64, 127]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: longUrlLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => longUrlLines[i],
          );
          expect(range.startRow, 0, reason: 'row $row');
          expect(range.endRow, 127, reason: 'row $row');
        }
        final pastUrlCap = resolveTerminalPathSnapshotRowRange(
          lineCount: longUrlLines.length,
          row: 128,
          isWrappedAt: (_) => false,
          lineTextAt: (i) => longUrlLines[i],
        );
        expect(pastUrlCap.startRow, 128);
        expect(pastUrlCap.endRow, 128);

        final longPathLines = List<String>.filled(140, '│ /seg/part │');
        for (final row in const [0, 64, 127]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: longPathLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => longPathLines[i],
          );
          expect(range.startRow, 0, reason: 'row $row');
          expect(range.endRow, 127, reason: 'row $row');
        }
        final pastPathCap = resolveTerminalPathSnapshotRowRange(
          lineCount: longPathLines.length,
          row: 128,
          isWrappedAt: (_) => false,
          lineTextAt: (i) => longPathLines[i],
        );
        expect(pastPathCap.startRow, 128);
        expect(pastPathCap.endRow, 128);

        // Mixed-fragment 140-row URL: scheme on row 0, slashless fragments
        // on rows 1..99, and path-like `/seg/part` fragments on rows 100..139.
        // Rows past the original anchor's 128-line cap must stay standalone
        // instead of resetting onto row 100 as an unanchored SFTP path.
        final longMixedUrlLines = <String>[
          '│ https://example.com/oauth?state=seed00 │',
          for (var i = 1; i < 100; i++)
            '│ frag${i.toString().padLeft(3, '0')}abcdef │',
          for (var i = 100; i < 140; i++) '│ /seg/part │',
        ];
        for (final row in const [0, 64, 100, 127]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: longMixedUrlLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => longMixedUrlLines[i],
          );
          expect(range.startRow, 0, reason: 'mixed row $row');
          expect(range.endRow, 127, reason: 'mixed row $row');
        }
        for (final row in const [128, 129, 139]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: longMixedUrlLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => longMixedUrlLines[i],
          );
          expect(range.startRow, row, reason: 'past mixed cap row $row');
          expect(range.endRow, row, reason: 'past mixed cap row $row');
          expect(range.signatureStartRow, 0, reason: 'sig start row $row');
        }

        // Same anchor-cap preservation when `/seg/part` starts at row 128
        // (exact cap boundary) or after a single slashless row (row 2).
        final boundaryMixedUrlLines = <String>[
          '│ https://example.com/oauth?state=seed00 │',
          for (var i = 1; i < 128; i++)
            '│ frag${i.toString().padLeft(3, '0')}abcdef │',
          for (var i = 128; i < 140; i++) '│ /seg/part │',
        ];
        for (final row in const [128, 129, 139]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: boundaryMixedUrlLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => boundaryMixedUrlLines[i],
          );
          expect(range.startRow, row, reason: 'boundary mixed row $row');
          expect(range.endRow, row, reason: 'boundary mixed row $row');
        }

        final shortGapMixedUrlLines = <String>[
          '│ https://example.com/oauth?state=seed00 │',
          '│ frag001abcdef │',
          for (var i = 2; i < 140; i++) '│ /seg/part │',
        ];
        for (final row in const [128, 129, 139]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: shortGapMixedUrlLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => shortGapMixedUrlLines[i],
          );
          expect(range.startRow, row, reason: 'short-gap mixed row $row');
          expect(range.endRow, row, reason: 'short-gap mixed row $row');
        }

        // Unrelated single-token rows before a real wrapped path must still
        // allow that wrapped path to resolve across all of its rows.
        final wordsBeforePathLines = <String>[
          for (var i = 0; i < 200; i++)
            '│ word${i.toString().padLeft(3, '0')}abcdef │',
          '│ /Users/me/lib │',
          '│ /node_mo │',
          '│ dules │',
          '│ /pkg/index.js │',
        ];
        for (final row in const [200, 201, 202, 203]) {
          final range = resolveTerminalPathSnapshotRowRange(
            lineCount: wordsBeforePathLines.length,
            row: row,
            isWrappedAt: (_) => false,
            lineTextAt: (i) => wordsBeforePathLines[i],
          );
          expect(range.startRow, 200, reason: 'real path row $row');
          expect(range.endRow, 203, reason: 'real path row $row');
        }

        var reads = 0;
        final singleTokenLines = List<String>.filled(500, '│ aaaaaaaa │');
        final bounded = resolveTerminalPathSnapshotRowRange(
          lineCount: singleTokenLines.length,
          row: 499,
          isWrappedAt: (_) => false,
          lineTextAt: (i) {
            reads++;
            return singleTokenLines[i];
          },
        );
        expect(bounded.startRow, 499);
        expect(bounded.endRow, 499);
        expect(reads, lessThanOrEqualTo(130));
      });

      test(
        'a scan shared by many rows gives each the range of its own scan',
        () {
          const pieces = [
            'alpha',
            'lib/',
            'lib/main.dart',
            '/srv/app/lib',
            '~/code/',
            '/',
            '/doit',
            'https://example.com/a',
            'dules/pkg',
            'L30:40',
            'Read ',
            'word word',
            '',
            '- item',
            '日本/語.md',
          ];
          final random = Random(5);
          for (var screen = 0; screen < 150; screen++) {
            final lineCount = 1 + random.nextInt(random.nextBool() ? 30 : 300);
            final boxed = random.nextBool();
            final mixed = random.nextBool();
            final wrapChance = random.nextInt(3) / 8;
            final repeated = pieces[random.nextInt(pieces.length)];
            final lines = List.generate(lineCount, (_) {
              final text = mixed || random.nextInt(20) == 0
                  ? pieces[random.nextInt(pieces.length)] +
                        pieces[random.nextInt(pieces.length)]
                  : repeated;
              return boxed ? '│ $text │' : text;
            });
            final wrapped = List.generate(
              lineCount,
              (row) => row > 0 && random.nextDouble() < wrapChance,
            );
            final reads = List.filled(lineCount, 0);
            final scan = TerminalPathRowRangeScan(
              lineCount: lineCount,
              isWrappedAt: (row) => wrapped[row],
              lineTextAt: (row) {
                reads[row]++;
                return lines[row];
              },
            );
            for (var i = 0; i < 25; i++) {
              final row = random.nextInt(lineCount);
              expect(
                scan.resolve(row),
                resolveTerminalPathSnapshotRowRange(
                  lineCount: lineCount,
                  row: row,
                  isWrappedAt: (row) => wrapped[row],
                  lineTextAt: (row) => lines[row],
                ),
                reason: 'screen $screen, row $row',
              );
            }
            expect(reads, everyElement(lessThanOrEqualTo(1)));
          }
        },
      );

      test('records signatureStartRow and signatureEndRow across every inspected wrapped row', () {
        const lines = [
          'Open /Users/me/lib',
          '│                   ',
          '   ',
          'footer',
        ];
        const wrapped = [false, false, true, false];
        final range = resolveTerminalPathSnapshotRowRange(
          lineCount: lines.length,
          row: 0,
          isWrappedAt: (i) => wrapped[i],
          lineTextAt: (i) => lines[i],
        );
        expect(range.startRow, 0);
        expect(range.endRow, 0);
        expect(range.signatureStartRow, 0);
        // Forward probe read soft-wrapped rows 1..2 and checked row 3's
        // isWrapped boundary.
        expect(range.signatureEndRow, 3);

        const backwardLines = ['hello ', 'world', '/main.dart'];
        const backwardWrapped = [false, true, false];
        final backwardRange = resolveTerminalPathSnapshotRowRange(
          lineCount: backwardLines.length,
          row: 2,
          isWrappedAt: (i) => backwardWrapped[i],
          lineTextAt: (i) => backwardLines[i],
        );
        expect(backwardRange.startRow, 2);
        expect(backwardRange.endRow, 2);
        // Backward probe read soft-wrapped rows 0..1.
        expect(backwardRange.signatureStartRow, 0);
        expect(backwardRange.signatureEndRow, 2);
      });
    });

    group('lines wrapped over thousands of rows', () {
      // One line of minified JSON that fills the scrollback.
      const columns = 40;
      const lineCount = 10000;
      final json =
          '{"name":"pkg","path":"lib/src/index.js","v":"1.2.3"},' * 8000;
      String rowText(int row) =>
          json.substring(row * columns, (row + 1) * columns);

      for (final firstShown in [0, 5000, lineCount - 40]) {
        test('reads only the rows around row $firstShown', () {
          final lastShown = firstShown + 39;
          final scan = resolveTerminalScanRange(
            firstRow: firstShown,
            lastRow: lastShown,
            lineCount: lineCount,
          );
          final readRows = <int>{};
          var wrapChecks = 0;
          for (final row in [firstShown, firstShown + 20, lastShown]) {
            final range = resolveTerminalPathSnapshotRowRange(
              firstRow: scan.first,
              lastRow: scan.last,
              lineCount: lineCount,
              row: row,
              isWrappedAt: (i) {
                wrapChecks++;
                return i > 0;
              },
              lineTextAt: (i) {
                readRows.add(i);
                return rowText(i);
              },
            );
            expect((range.startRow, range.endRow), (scan.first, scan.last));
          }
          expect(scan.first, lessThanOrEqualTo(max(0, firstShown - 128)));
          expect(
            scan.last,
            greaterThanOrEqualTo(min(lineCount - 1, lastShown + 128)),
          );
          // 40 shown rows, 128 either side, and up to 64 for the step.
          expect(readRows.length, lessThanOrEqualTo(40 + 2 * (128 + 64)));
          expect(wrapChecks, lessThanOrEqualTo(3 * 2 * (40 + 2 * (128 + 64))));
        });
      }

      test('keeps the rows to read while scrolling a little', () {
        final ranges = {
          for (var row = 5000; row < 5064; row++)
            resolveTerminalScanRange(
              firstRow: row,
              lastRow: row + 39,
              lineCount: lineCount,
            ),
        };
        expect(ranges.length, lessThanOrEqualTo(3));
      });

      List<({String path, int start, int end})> detectInCut(
        String text,
        int start,
        int end,
      ) => [
        for (final match in detectTerminalFilePathMatches(
          normalizeTerminalFilePathDetectionText(text.substring(start, end)),
          cutStart: start > 0,
          cutEnd: end < text.length,
        ))
          (
            path: match.path,
            start: match.start + start,
            end: match.end + start,
          ),
      ];

      test('finds the same paths in a cut text, and never a part of one', () {
        final random = Random(7);
        final text = StringBuffer();
        const separators = [' ', '"', "'", ' - ', ',', ': ', '":"', '=', ';'];
        while (text.length < 12000) {
          final names = [
            for (var i = 0; i <= random.nextInt(5); i++)
              'n${random.nextInt(9999)}',
          ];
          text
            ..write(const ['', '/', './', '~/', 'C:/'][random.nextInt(5)])
            ..write(names.join('/'))
            ..write(random.nextBool() ? '.dart' : '')
            ..write(separators[random.nextInt(separators.length)]);
        }
        final full = text.toString();
        final all = detectInCut(full, 0, full.length);
        expect(all.length, greaterThan(300));
        for (var i = 0; i < 400; i++) {
          final start = random.nextInt(full.length - 4000);
          final end = start + 2500 + random.nextInt(1500);
          final found = detectInCut(full, start, end);
          expect(all.toSet().containsAll(found), isTrue, reason: '$start $end');
          expect(
            found,
            containsAll(
              all.where((m) => m.start > start + 1024 && m.end < end - 1024),
            ),
            reason: '$start $end',
          );
        }
      });

      test('finds no path that touches a cut', () {
        const text = 'open /srv/app/config/main.yaml now';
        final start = text.indexOf('config');
        expect(detectInCut(text, start - 1, text.length), isEmpty);
        expect(detectInCut(text, 0, start), isEmpty);
        expect(detectInCut(text, 0, start + 9), isEmpty);
        expect(
          detectInCut(text, 2, text.length - 1).single.path,
          '/srv/app/config/main.yaml',
        );
      });

      test('finds the same paths in cut text with wide characters', () {
        const names = ['日本語', '写真', 'über', '👩‍💻', '🎉', 'plain', 'e\u0301t'];
        final random = Random(11);
        final text = StringBuffer();
        while (text.length < 9000) {
          text
            ..write(const ['/', '~/', './'][random.nextInt(3)])
            ..write(
              [
                for (var i = 0; i <= random.nextInt(4); i++)
                  names[random.nextInt(names.length)],
              ].join('/'),
            )
            ..write(random.nextBool() ? '.dart ' : ' 🎉 ');
        }
        final full = text.toString();
        final all = detectInCut(full, 0, full.length);
        expect(all.length, greaterThan(200));
        for (var i = 0; i < 100; i++) {
          // Also between the two halves of an emoji.
          final start = random.nextInt(4000);
          final end = start + 3000 + random.nextInt(1500);
          final found = detectInCut(full, start, end);
          expect(all.toSet().containsAll(found), isTrue, reason: '$start $end');
          expect(
            found,
            containsAll(
              all.where((m) => m.start > start + 1024 && m.end < end - 1024),
            ),
            reason: '$start $end',
          );
        }
      });

      test('finds no link that touches a cut', () {
        const url =
            'https://id.example.com/login?next=https://app.example.com/';
        const text = 'open $url now';
        final nested = text.indexOf('https://app');
        String? linkAt(int offset, int start, int end) =>
            resolveTerminalLinkAtTextOffset(
              detectTerminalLinkMatches(
                text.substring(start, end),
                cutStart: start > 0,
                cutEnd: end < text.length,
              ),
              offset - start,
            )?.uri.toString();

        expect(linkAt(nested + 5, 0, text.length), url);
        expect(linkAt(nested + 5, 2, text.length - 1), url);
        // The rest of the link alone reads as another complete one.
        expect(linkAt(nested + 5, nested, text.length), isNull);
        expect(linkAt(nested + 5, nested - 4, text.length), isNull);
        expect(linkAt(nested - 2, 0, nested), isNull);
      });

      test('finds paths and links between other kinds of spaces', () {
        // The patterns end a path and a link at any of these.
        for (final space in ['\u00a0', '\u2003', '\u202f', '\u3000', '\t']) {
          final paths = detectTerminalFilePathMatches(
            normalizeTerminalFilePathDetectionText(
              'left${space}lib/main.dart${space}right',
            ),
            cutStart: true,
            cutEnd: true,
          );
          expect(paths.map((match) => match.path), ['lib/main.dart']);
          final (
            :links,
            originalToNormalizedOffsets: _,
          ) = detectTerminalLinkMatches(
            'left${space}https://example.com/a${space}right',
            cutStart: true,
            cutEnd: true,
          );
          expect(links.single.uri.toString(), 'https://example.com/a');
        }
      });

      test('looks behind a border for the rest of a word', () {
        for (final (text, paths) in [
          ('│ /q/end.dart │', <String>[]),
          ('  | /q/end.dart  █', <String>[]),
          ('│ /q/end.dart /srv/a.txt /p/q │', ['/srv/a.txt']),
        ]) {
          expect(
            detectTerminalFilePathMatches(
              normalizeTerminalFilePathDetectionText(text),
              cutStart: true,
              cutEnd: true,
            ).map((match) => match.path),
            paths,
            reason: text,
          );
        }
      });

      test('a leading border separates a URL at a clipped start', () {
        const url = 'https://example.com/a';
        for (final border in ['\u2502', '\u2588']) {
          final text = '$border$url$border';
          final matches = detectTerminalLinkMatches(text, cutStart: true);
          expect(
            resolveTerminalLinkAtTextOffset(matches, 1)?.uri.toString(),
            url,
          );
          expect(
            resolveTerminalLinkAtTextOffset(
              matches,
              url.length,
            )?.uri.toString(),
            url,
          );
          expect(resolveTerminalLinkAtTextOffset(matches, 0), isNull);
          expect(
            resolveTerminalLinkAtTextOffset(matches, url.length + 1),
            isNull,
          );
        }
      });

      test('an address inside a word behind a leading border is no link', () {
        // What comes before may hold the start of the link, as in a sign-in
        // address that names the page to return to.
        Iterable<String> links(String text) => detectTerminalLinkMatches(
          text,
          cutStart: true,
        ).links.map((link) => link.uri.toString());

        // A link can hold this character itself.
        const joined = 'https://example.com/x|https://example.com/a';
        expect(detectTerminalLinkMatches(joined).links.single.start, 0);
        expect(links(joined.substring(joined.indexOf('|'))), isEmpty);
        expect(links('| https://example.com/a'), ['https://example.com/a']);
        for (final border in ['\u2502 ', '\u2588', '| ', '  ']) {
          for (final word in [
            '&next=https://app.example.com/b',
            '/www.example.com/b',
            '?to=mailto:a@example.com',
          ]) {
            expect(links('$border$word$border'), isEmpty);
            expect(links('$border$word https://example.com/a $border'), [
              'https://example.com/a',
            ]);
          }
        }
      });

      test('finds links between borders and blocks', () {
        for (final border in ['│', '█']) {
          final (
            :links,
            originalToNormalizedOffsets: _,
          ) = detectTerminalLinkMatches(
            'left${border}https://example.com/a${border}right',
            cutStart: true,
            cutEnd: true,
          );
          expect(links.single.uri.toString(), 'https://example.com/a');
        }
      });
    });

    group('a read that stops early', () {
      /// The paths and links in the text around [row], and the cells of each.
      ///
      /// Reads the line in [row] from [firstRow], the lines before it from
      /// [firstContextRow], and nothing after [lastRow], or uses [range].
      ({Set<String> found, int startRow, int endRow, bool isWhole}) read(
        Terminal terminal,
        int row, {
        int firstRow = 0,
        int firstContextRow = 0,
        int? lastRow,
        TerminalPathSnapshotRowRange? range,
      }) {
        final lines = terminal.buffer.lines;
        ({String text, List<int> columnOffsets}) lineSnapshotAt(int i) {
          expect(i, inInclusiveRange(firstContextRow, lastRow ?? i));
          return buildTerminalLineSnapshot(
            lines[i],
            terminal.viewWidth,
            preserveTrailingPadding: false,
          );
        }

        bool isWrappedAt(int i) => lines[i].isWrapped;
        range ??= resolveTerminalPathSnapshotRowRange(
          row: row,
          lineCount: lines.length,
          firstRow: firstRow,
          firstContextRow: firstContextRow,
          lastRow: lastRow,
          isWrappedAt: isWrappedAt,
          lineTextAt: (i) => lineSnapshotAt(i).text,
        );
        final snapshot = buildTerminalPathTapSnapshot(
          startRow: range.startRow,
          endRow: range.endRow,
          cutStart: range.cutStart,
          cutEnd: range.cutEnd,
          isWrappedAt: isWrappedAt,
          lineSnapshotAt: lineSnapshotAt,
        );
        String cell(int offset) {
          final row = snapshot.rowStarts.lastIndexWhere((s) => s <= offset);
          return '${snapshot.startRow + row}:'
              '${offset - snapshot.rowStarts[row]}';
        }

        return (
          startRow: range.startRow,
          endRow: range.endRow,
          isWhole: !range.cutStart && !range.cutEnd,
          found: {
            for (final match in detectTerminalFilePathMatches(
              normalizeTerminalFilePathDetectionText(snapshot.text),
              cutStart: snapshot.cutStart,
              cutEnd: snapshot.cutEnd,
            ))
              '${match.path} ${cell(match.start)} ${cell(match.end - 1)}',
            for (final link in detectTerminalLinkMatches(
              snapshot.text,
              cutStart: snapshot.cutStart,
              cutEnd: snapshot.cutEnd,
            ).links)
              '${link.uri} ${cell(link.start)} ${cell(link.end - 1)}',
          },
        );
      }

      Terminal show(Iterable<String> lines, {required int width}) =>
          Terminal(maxLines: 5000)
            ..resize(width, 10)
            ..write(lines.join('\r\n'));

      test('does not take the rest of a link for a path', () {
        // The link starts at row 63 and is joined up to its 128th line. The
        // rows after that stand alone.
        final terminal = show([
          for (var i = 0; i < 63; i++) '',
          '│ https://example.com/oauth?state=seed00 │',
          for (var i = 1; i < 100; i++)
            '│ frag${i.toString().padLeft(3, '0')}abcdef │',
          for (var i = 100; i < 140; i++) '│ /seg/part │',
        ], width: 60);
        const row = 202;
        final whole = read(terminal, row);
        expect((whole.startRow, whole.endRow), (row, row));
        expect(whole.found, {'/seg/part $row:2 $row:10'});

        // These are the rows that the terminal reads around row 202.
        final scan = resolveTerminalScanRange(
          firstRow: row,
          lastRow: row,
          lineCount: terminal.buffer.height,
        );
        expect(scan.first, 64);
        final context = scan.first - resolveTerminalLineScanRows(60);
        expect(
          read(
            terminal,
            row,
            firstRow: scan.first,
            firstContextRow: max(0, context),
            lastRow: scan.last,
          ).found,
          whole.found,
        );
        // And none of the context before them.
        for (final row in [163, 190, 191, 202]) {
          expect(
            read(terminal, row, firstRow: 64, firstContextRow: 64).found,
            isEmpty,
            reason: 'row $row',
          );
        }
      });

      test('a soft wrap can start the scan on a URL border', () {
        const url = 'https://example.com/a';
        final blocks = '\u2588' * 40;
        final terminal = show(['$blocks\u2502$url\u2502'], width: 40);
        final clipped = read(terminal, 1, firstRow: 1, firstContextRow: 1);
        expect(clipped.isWhole, isFalse);
        expect(clipped.found, contains('$url 1:1 1:${url.length}'));
      });

      test('does not take an address inside a URL in a box for a link', () {
        final terminal = show([
          '│ https://example.com/login?state=seed │',
          for (var i = 10; i < 20; i++) '│ frag${i}abcdef │',
          '│ &next=https://app.example.com/b │',
          '│ ${' ' * 20} │',
        ], width: 60);
        const row = 11;
        final whole = read(terminal, row);
        expect((whole.startRow, whole.endRow), (0, row));
        expect(whole.found.single, startsWith('https://example.com/login?'));
        for (var from = 1; from <= row; from++) {
          expect(
            read(terminal, row, firstRow: from, firstContextRow: from).found,
            isEmpty,
            reason: 'from row $from',
          );
        }
      });

      test('does not take the rest of a path in a wide box for a path', () {
        // Each line of the box is wrapped over four rows.
        const width = 20;
        final terminal = show([
          '│ ${'/root/base'.padRight(70)} │',
          for (var i = 1; i < 79; i++) '│ ${'/p$i/q'.padRight(70)} │',
          '│ ${'/file/end.dart'.padRight(70)} │',
        ], width: width);
        final path = [
          '/root/base',
          for (var i = 1; i < 79; i++) '/p$i/q',
          '/file/end.dart',
        ].join();
        expect(path.length, lessThan(1024));
        expect(terminal.buffer.height, 320);

        const row = 316;
        final whole = read(terminal, row).found;
        expect(whole, {'$path 0:2 316:15'});
        final scan = resolveTerminalScanRange(
          firstRow: 310,
          lastRow: 319,
          lineCount: 320,
        );
        expect(scan.first, greaterThan(64));
        for (final (context, found) in [
          (max(0, scan.first - resolveTerminalLineScanRows(width)), whole),
          (scan.first, isEmpty),
          (4, isEmpty),
          (1, isEmpty),
        ]) {
          expect(
            read(
              terminal,
              row,
              firstRow: scan.first,
              firstContextRow: context,
              lastRow: scan.last,
            ).found,
            found,
            reason: 'from row $context',
          );
        }
      });

      test('keeps a path at the start of a line without spaces', () {
        // The line goes on after what is read, but its first word does not.
        final line = '/srv/app/main.dart;${'c0ffee' * 100}';
        for (final (row, lines) in [
          (0, [line]),
          (1, ['done', line]),
        ]) {
          final terminal = show(lines, width: 20);
          final found = {'/srv/app/main.dart $row:0 $row:17'};
          expect(read(terminal, row).found, found);
          expect(read(terminal, row, lastRow: 9).found, found);
        }
      });

      test('does not decide on a next line that is read in part', () {
        // `ccc/a.b` looks like a path of its own, and the whole line does not.
        final terminal = show(['lib/b.dart', 'ccc/a.b/ddd/eee'], width: 7);
        expect(terminal.buffer.lines[2].getText().trim(), 'ccc/a.b');
        expect(read(terminal, 0).found, isEmpty);
        expect(read(terminal, 0, lastRow: 2).found, isEmpty);
      });

      test('finds nothing that a whole read does not find', () {
        final random = Random(29);
        T pick<T>(List<T> values) => values[random.nextInt(values.length)];
        String times(int count, String Function() part, [String gap = '']) =>
            [for (var i = 0; i < count; i++) part()].join(gap);
        String name() => pick([
          ...['lib', 'src', 'n1', 'a', '..', '日本', '写真.png', 'über'],
          ...['main.dart', 'end.dart', 'x.txt', '.git'],
        ]);
        String path() =>
            pick(['', '', '/', '/', './', '~/', 'C:/']) +
            times(1 + random.nextInt(pick([3, 12])), name, '/') +
            pick(['', '', '', '/', ':12:5', ',']);
        String link() =>
            pick(['https://example.com', 'www.example.com/x?y=/z', 'file://']) +
            times(random.nextInt(8), () => '/${name()}');
        String word() => pick([
          path,
          path,
          link,
          () => 'c0ffee' * random.nextInt(9),
          () => pick(['error', 'in', 'see', '-', r'$', '❯', '日本', '│', '|']),
        ])();
        String long() => pick([
          () => path() + times(random.nextInt(30), () => pick(['/p/q', 'abc'])),
          () => link() + times(random.nextInt(30), () => pick(['/p/q', 'abc'])),
          () =>
              times(random.nextInt(20), word, pick([' ', ' ', ',', ';', '"'])),
        ])();

        /// Text on its own, in a box that may be wider than the screen, or as a
        /// list with one word to a line.
        Iterable<String> block(int width) sync* {
          switch (random.nextInt(3)) {
            case 0:
              yield pick(['', '❯ ', '- ', '│ ']) + long();
            case 1:
              final text = long();
              final inner = pick([6, width - 4, width - 4, 2 * width + 5]);
              final left = pick(['│ ', '│ ', '│', '| ', '']);
              final right = pick([' │', ' │', ' █', '']);
              for (var i = 0; i < text.length; i += inner) {
                final end = min(text.length, i + inner);
                yield '$left${text.substring(i, end).padRight(inner)}$right';
              }
            case 2:
              final left = pick(['', '', '│ ', '  ']);
              final entry = pick([path, () => '/seg/part', () => 'c0ffee']);
              for (var i = random.nextInt(25); i > 0; i--) {
                yield '$left${entry()}';
              }
          }
        }

        var foundWhole = 0;
        var foundEarly = 0;
        for (var i = 0; i < 150; i++) {
          final width = pick([10, 20, 27, 40]);
          final terminal = show([
            for (var j = 0; j < 12; j++) ...block(width),
          ], width: width);
          final lines = terminal.buffer.lines;
          for (var j = 0; j < 4; j++) {
            final middle = random.nextInt(lines.length);
            final firstRow = max(0, middle - random.nextInt(pick([3, 30])));
            final context = max(0, firstRow - random.nextInt(pick([1, 40])));
            final lastRow = min(
              lines.length - 1,
              middle + random.nextInt(pick([3, 30])),
            );
            // As in a refresh, where all shown rows share a scan.
            final scan = TerminalPathRowRangeScan(
              lineCount: lines.length,
              firstRow: firstRow,
              firstContextRow: context,
              lastRow: lastRow,
              isWrappedAt: (row) => lines[row].isWrapped,
              lineTextAt: (row) => buildTerminalLineSnapshot(
                lines[row],
                width,
                preserveTrailingPadding: false,
              ).text,
            );
            for (var k = 0; k < 4; k++) {
              final row = firstRow + random.nextInt(lastRow - firstRow + 1);
              final reason =
                  'screen $i row $row from $context/$firstRow to $lastRow';
              final range = scan.resolve(row);
              final whole = read(terminal, row);
              final early = read(
                terminal,
                row,
                firstContextRow: context,
                lastRow: lastRow,
                range: range,
              );
              expect(
                early.found.difference(whole.found),
                isEmpty,
                reason: reason,
              );
              if (early.isWhole) {
                // This is kept for other limits, too.
                expect(
                  (early.startRow, early.endRow, early.found.length),
                  (whole.startRow, whole.endRow, whole.found.length),
                  reason: reason,
                );
              }
              expect(
                range,
                resolveTerminalPathSnapshotRowRange(
                  row: row,
                  lineCount: lines.length,
                  firstRow: firstRow,
                  firstContextRow: context,
                  lastRow: lastRow,
                  isWrappedAt: scan.isWrappedAt,
                  lineTextAt: scan.lineTextAt,
                ),
                reason: reason,
              );
              foundWhole += whole.found.length;
              foundEarly += early.found.length;
            }
          }
        }
        // Some reads stop within a path or link and some don't.
        expect(foundEarly, greaterThan(500));
        expect(foundWhole, greaterThan(foundEarly * 3 ~/ 2));
      });
    });

    group('TerminalScanCache', () {
      test('drops the oldest entries over its count or size', () {
        final cache = TerminalScanCache<String, int>(maxEntries: 3, maxSize: 10)
          ..add('a', 1, size: 2)
          ..add('b', 2, size: 2)
          ..add('c', 3, size: 2)
          ..add('d', 4, size: 2);
        expect([cache['a'], cache['b'], cache['d']], [null, 2, 4]);
        expect((cache.length, cache.totalSize), (3, 6));

        cache.add('e', 5, size: 7);
        expect([cache['c'], cache['d'], cache['e']], [null, 4, 5]);
        expect((cache.length, cache.totalSize), (2, 9));

        // The newest entry stays even when it is over the limit alone.
        cache.add('f', 6, size: 50);
        expect((cache.length, cache.totalSize, cache['f']), (1, 50, 6));

        cache.add('f', 7, size: 1);
        expect((cache.length, cache.totalSize, cache['f']), (1, 1, 7));

        cache.clear();
        expect((cache.length, cache.totalSize, cache['f']), (0, 0, null));
      });
    });

    group('terminalRowMayContainPath', () {
      BufferLine buildLineWithText(String text) {
        final t = Terminal()..write(text);
        return t.buffer.lines[0];
      }

      test('returns true for a row with an absolute path prefix', () {
        expect(
          terminalRowMayContainPath(
            buildLineWithText('ls /var/log/app.log'),
            80,
          ),
          isTrue,
        );
      });

      test('returns true for a row with a tilde home-relative path', () {
        expect(
          terminalRowMayContainPath(
            buildLineWithText('cat ~/Documents/notes.txt'),
            80,
          ),
          isTrue,
        );
      });

      test('returns true for a row with a Windows drive-letter path', () {
        expect(
          terminalRowMayContainPath(
            buildLineWithText(r'type C:\Users\demo\notes.txt'),
            80,
          ),
          isTrue,
        );
      });

      test('returns true for a row containing only a slash', () {
        expect(
          terminalRowMayContainPath(buildLineWithText('cd /'), 80),
          isTrue,
        );
      });

      test(
        'returns false for a row with plain text and no path characters',
        () {
          expect(
            terminalRowMayContainPath(
              buildLineWithText('echo hello world'),
              80,
            ),
            isFalse,
          );
        },
      );

      test('returns false for an empty (blank) row', () {
        expect(terminalRowMayContainPath(buildLineWithText(''), 80), isFalse);
      });

      test('returns false for a row with only digits and letters', () {
        expect(
          terminalRowMayContainPath(
            buildLineWithText('git status on branch main'),
            80,
          ),
          isFalse,
        );
      });
    });

    group('resolveTerminalPathTouchTargetRect', () {
      test('covers the path text with nearby padding', () {
        expect(
          resolveTerminalPathTouchTargetRect(
            lineTopLeft: const Offset(24, 18),
            lineEndOffset: const Offset(104, 18),
            lineHeight: 20,
            viewportHeight: 300,
          ),
          const Rect.fromLTRB(14, 10, 114, 46),
        );
      });
    });

    group('resolveTerminalPathTouchTargetTap', () {
      test('matches touches on the text and nearby surrounding space', () {
        expect(
          resolveTerminalPathTouchTargetTap(const Offset(18, 30), const [
            (
              path: '/var/log/app.log',
              touchRect: Rect.fromLTRB(14, 10, 114, 46),
            ),
          ]),
          '/var/log/app.log',
        );
      });

      test('ignores touches outside every touch target', () {
        expect(
          resolveTerminalPathTouchTargetTap(const Offset(160, 80), const [
            (
              path: '/var/log/app.log',
              touchRect: Rect.fromLTRB(14, 10, 114, 46),
            ),
          ]),
          isNull,
        );
      });
    });

    group('shouldResolveTerminalTapLinks', () {
      test('allows link taps when the native selection overlay is hidden', () {
        expect(
          shouldResolveTerminalTapLinks(showsNativeSelectionOverlay: false),
          isTrue,
        );
      });

      test(
        'blocks link taps while the native selection overlay is visible',
        () {
          expect(
            shouldResolveTerminalTapLinks(showsNativeSelectionOverlay: true),
            isFalse,
          );
        },
      );
    });

    group('applyTerminalCursorInsertion', () {
      test('appends inserted text at the current cursor offset', () {
        final nextValue = applyTerminalCursorInsertion(
          currentText: 'echo ready &',
          cursorOffset: 12,
          insertedText: ' echo done',
        );

        expect(nextValue, 'echo ready & echo done');
      });

      test('inserts text in the middle of the current terminal input', () {
        final nextValue = applyTerminalCursorInsertion(
          currentText: 'echo done',
          cursorOffset: 5,
          insertedText: 'ready && ',
        );

        expect(nextValue, 'echo ready && done');
      });
    });

    group('applyTerminalInputDelta', () {
      test('applies backspaces before inserting committed text', () {
        expect(
          applyTerminalInputDelta(
            currentText: 'teh ',
            cursorOffset: 4,
            deletedCount: 3,
            appendedText: 'he ',
          ),
          'the ',
        );
      });
    });

    group('terminalCursorMayFollowSensitivePrompt', () {
      test(
        'is false when the cursor row ends in something other than a colon',
        () {
          final terminal = Terminal()
            ..resize(40, 24)
            ..write('Password: hunter2');
          expect(terminalCursorMayFollowSensitivePrompt(terminal), isFalse);
          terminal.write('\r\n\$ ls -la ');
          expect(terminalCursorMayFollowSensitivePrompt(terminal), isFalse);
        },
      );

      test('is true for a trailing ASCII or full-width colon', () {
        final terminal = Terminal()
          ..resize(40, 24)
          ..write('Password:   ');
        expect(terminalCursorMayFollowSensitivePrompt(terminal), isTrue);
        terminal.write('\r\n密码： ');
        expect(terminalCursorMayFollowSensitivePrompt(terminal), isTrue);
      });

      test('defers to the full scan when the cursor row is blank', () {
        final terminal = Terminal()
          ..resize(10, 24)
          ..write('${'x' * 9}:          ');
        expect(terminalCursorMayFollowSensitivePrompt(terminal), isTrue);
        expect(
          terminalSensitivePromptTextBeforeCursor(terminal),
          '${'x' * 9}:',
        );
      });
    });

    group('a password prompt that echoes mask characters', () {
      bool asksForSecret(Terminal terminal) =>
          terminalCursorMayFollowSensitivePrompt(terminal) &&
          terminalTextLooksLikeSensitiveInputPrompt(
            terminalSensitivePromptTextBeforeCursor(terminal),
            stripEscapeSequences: false,
          );

      for (final mask in ['*', '•', '●']) {
        test('stays sensitive while $mask is echoed', () {
          final terminal = Terminal()
            ..resize(20, 24)
            ..write('[sudo] password: ');
          expect(asksForSecret(terminal), isTrue);
          // Far enough to wrap onto the next row.
          for (var typed = 1; typed <= 12; typed++) {
            terminal.write(mask);
            expect(asksForSecret(terminal), isTrue, reason: '$typed typed');
          }
          terminal.write('\r\n');
          expect(asksForSecret(terminal), isFalse);
        });
      }

      test('stays sensitive however much is typed', () {
        final terminal = Terminal()
          ..resize(80, 24)
          ..write('${'x' * 200} password: ');
        expect(asksForSecret(terminal), isTrue);
        terminal.write('*' * 300);
        expect(asksForSecret(terminal), isTrue);
      });

      test('is given up after more masks than a secret has characters', () {
        final terminal = Terminal()
          ..resize(80, 24)
          ..write('Password: ${'*' * 1001}');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), isNull);
        expect(asksForSecret(terminal), isFalse);
      });

      test('is not assumed for other text after the colon', () {
        for (final text in [
          'Password: hunter2',
          'Password: hunter2**',
          'the password: is **',
          'Username: ***',
          '****',
          r'$ ls *',
        ]) {
          final terminal = Terminal()
            ..resize(40, 24)
            ..write(text);
          expect(asksForSecret(terminal), isFalse, reason: text);
        }
      });
    });

    group('terminalSensitivePromptTextBeforeCursor', () {
      test(
        'rejects the entire overlong wrapped prefix, not just its suffix',
        () {
          final terminal = Terminal(maxLines: 10000)
            ..resize(80, 24)
            ..write('${'x' * 100000} Password:');
          expect(terminalSensitivePromptTextBeforeCursor(terminal), isNull);
        },
      );

      test('keeps the 220 UTF-16 boundary and ignores trailing whitespace', () {
        final terminal = Terminal()
          ..resize(20, 24)
          ..write('${'x' * 210} Password:${' ' * 400}');
        expect(
          terminalSensitivePromptTextBeforeCursor(terminal),
          '${'x' * 210} Password:',
        );
        expect(
          terminalTextLooksLikeSensitiveInputPrompt(
            terminalSensitivePromptTextBeforeCursor(terminal),
          ),
          isTrue,
        );
        terminal.write('x');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), isNull);
      });

      test('counts supplementary characters as two UTF-16 code units', () {
        // Move past the final column so the colon is before the reported cursor.
        final terminal = Terminal()
          ..resize(20, 24)
          ..write('${'😀' * 105} Password: ');
        expect(
          terminalSensitivePromptTextBeforeCursor(terminal),
          '${'😀' * 105} Password:',
        );
        terminal.write('x');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), isNull);
      });

      test('stops at the cursor and the start of its wrapped group', () {
        final terminal = Terminal()
          ..resize(10, 24)
          ..write('${'x' * 300}\r\nPassword: ignored')
          ..write('\x1b[1A\x1b[10G');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), 'Password:');
      });

      test('preserves wrapped padding after a wide character at the row edge', () {
        // The wide character wraps past a padding cell at the end of the first
        // row, and the colon wraps onto a third row.
        final terminal = Terminal()
          ..resize(10, 24)
          ..write('123456789界Password: ');
        expect(
          terminalSensitivePromptTextBeforeCursor(terminal),
          '123456789 界Password:',
        );
        terminal.write('\x1b[2A\x1b[10G');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), '123456789');
      });

      test('excludes a wide character when the cursor is inside its cell', () {
        final terminal = Terminal()
          ..resize(10, 24)
          ..write('12界Password:')
          ..write('\x1b[1A\x1b[4G');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), '12');
      });

      test('returns an empty prefix for a blank line', () {
        final terminal = Terminal()
          ..resize(10, 24)
          ..write('   ');
        expect(terminalSensitivePromptTextBeforeCursor(terminal), isEmpty);
      });
    });

    group('resolveTerminalLineSnapshotTextLength', () {
      test('preserves trailing spaces through the cursor offset', () {
        expect(
          resolveTerminalLineSnapshotTextLength(
            text: 'cat     ',
            preserveOffset: 4,
            preserveTrailingPadding: false,
          ),
          4,
        );
      });

      test('keeps full wrapped-row padding when requested', () {
        expect(
          resolveTerminalLineSnapshotTextLength(
            text: 'cat     ',
            preserveOffset: 0,
            preserveTrailingPadding: true,
          ),
          8,
        );
      });
    });
  });
}
