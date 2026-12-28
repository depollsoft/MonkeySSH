import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_logic.dart';

class _MockXFile extends Mock implements XFile {}

/// Registers tests from sftp_browser_logic_test.dart.
void registerPresentationScreensSftpBrowserLogicTests() {
  group('sftp_browser_logic', () {
    test('parentRemotePath resolves POSIX parents', () {
      expect(parentRemotePath('/tmp/monkeyssh'), '/tmp');
      expect(parentRemotePath('/tmp'), '/');
      expect(parentRemotePath('/'), '/');
    });

    test('parentRemotePath resolves Windows drive parents', () {
      expect(parentRemotePath('C:/Users/demo'), 'C:/Users');
      expect(parentRemotePath('C:/Users'), 'C:/');
      expect(parentRemotePath('C:/'), 'C:/');
      expect(parentRemotePath('/C:/Users/demo'), '/C:/Users');
      expect(parentRemotePath('/C:/Users'), '/C:/');
      expect(parentRemotePath('/C:/'), '/C:/');
    });

    test('breadcrumbs preserve Windows drive roots', () {
      expect(buildSftpBreadcrumbItems('C:/Users/demo'), [
        (path: 'C:/', label: 'C:/'),
        (path: 'C:/Users', label: 'Users'),
        (path: 'C:/Users/demo', label: 'demo'),
      ]);
      expect(buildSftpBreadcrumbItems('/C:/Users/demo'), [
        (path: '/C:/', label: '/C:/'),
        (path: '/C:/Users', label: 'Users'),
        (path: '/C:/Users/demo', label: 'demo'),
      ]);
    });

    test('pushSftpPathHistory appends new locations without duplicates', () {
      expect(pushSftpPathHistory(const ['/tmp'], '/tmp'), ['/tmp']);
      expect(pushSftpPathHistory(const ['/tmp'], '/tmp/monkeyssh'), [
        '/tmp',
        '/tmp/monkeyssh',
      ]);
    });

    test('popSftpPathHistory keeps at least one history entry', () {
      expect(popSftpPathHistory(const ['/']), ['/']);
      expect(popSftpPathHistory(const ['/', '/tmp', '/tmp/monkeyssh']), [
        '/',
        '/tmp',
      ]);
    });

    test('requested directories open directly without file highlighting', () {
      expect(
        resolveRequestedSftpNavigationTarget('/var/log', isDirectory: true),
        (directoryPath: '/var/log', highlightedFileName: null),
      );
    });

    test('requested files target their parent directory and file row', () {
      expect(
        resolveRequestedSftpNavigationTarget(
          '/var/log/app.log',
          isDirectory: false,
        ),
        (directoryPath: '/var/log', highlightedFileName: 'app.log'),
      );
    });

    test('location shortcuts normalize and de-duplicate paths', () {
      expect(
        resolveSftpLocationShortcuts(
          homeDirectory: '/home/depoll',
          connectionStartDirectory: '/home/depoll/./',
          tmuxPaneDirectory: '/home/depoll/project',
        ),
        ['/home/depoll', '/home/depoll/project'],
      );
    });

    test('location shortcuts keep Windows home directories', () {
      expect(
        resolveSftpLocationShortcuts(
          homeDirectory: r'C:\Users\depoll',
          connectionStartDirectory: 'C:/Users/depoll/./',
          tmuxPaneDirectory: 'C:/Users/depoll/project',
        ),
        ['C:/Users/depoll', 'C:/Users/depoll/project'],
      );
    });

    test('scrolls upward when the highlighted file is above the viewport', () {
      expect(
        resolveSftpHighlightedFileScrollOffset(
          rowTop: 128,
          rowHeight: 64,
          currentOffset: 300,
          viewportExtent: 240,
          maxScrollExtent: 2000,
        ),
        112,
      );
    });

    test(
      'scrolls downward when the highlighted file is below the viewport',
      () {
        expect(
          resolveSftpHighlightedFileScrollOffset(
            rowTop: 768,
            rowHeight: 64,
            currentOffset: 120,
            viewportExtent: 240,
            maxScrollExtent: 2000,
          ),
          608,
        );
      },
    );

    test(
      'keeps the current offset when the highlighted file is already visible',
      () {
        expect(
          resolveSftpHighlightedFileScrollOffset(
            rowTop: 256,
            rowHeight: 64,
            currentOffset: 180,
            viewportExtent: 240,
            maxScrollExtent: 2000,
          ),
          180,
        );
      },
    );

    test('shows the start of a highlighted file taller than the viewport', () {
      expect(
        resolveSftpHighlightedFileScrollOffset(
          rowTop: 1200,
          rowHeight: 120,
          currentOffset: 0,
          viewportExtent: 80,
          maxScrollExtent: 2000,
        ),
        1184,
      );
    });

    test('measures file names by every character beyond ASCII', () {
      String? tallest(List<String> names, {int limit = 250}) =>
          tallestSftpName([
            for (final name in names)
              SftpName(filename: name, longname: '', attr: SftpFileAttrs()),
          ], limit: limit);

      expect(tallest([]), 'Ag-');
      expect(tallest(['plain.txt', 'a b_c']), 'Ag-');
      // ∂ and ∀ are neighbors in Unicode, but few fonts have both.
      expect(tallest(['∂-été.txt', 'plain', '∀-été']), 'Ag-∂-é-∀-');
      // What is shown as one character needs one font.
      expect(
        tallest(['e\u0301', '\u2764\ufe0f.jpg', '1\ufe0f\u20e3']),
        'Ag-e\u0301-\u2764\ufe0f-1\ufe0f\u20e3-',
      );
      expect(tallest(['äöü'], limit: 3), 'Ag-ä-ö-ü-');
      expect(tallest(['äö', 'üß'], limit: 3), isNull);
      expect(tallest(['one\u2028two']), isNull);
    });

    test('detects previewable image file names including svg', () {
      expect(isPreviewableImageFileName('screenshot.png'), isTrue);
      expect(isPreviewableImageFileName('diagram.svg'), isTrue);
      expect(isPreviewableImageFileName('notes.txt'), isFalse);
    });

    test('detects previewable video file names', () {
      expect(isPreviewableVideoFileName('screen-recording.mp4'), isTrue);
      expect(isPreviewableVideoFileName('clip.MOV'), isTrue);
      expect(isPreviewableVideoFileName('capture.m4v'), isTrue);
      expect(isPreviewableVideoFileName('browser.webm'), isTrue);
      expect(isPreviewableVideoFileName('notes.txt'), isFalse);
    });

    test('resolves video MIME candidates from file names', () {
      expect(remoteVideoMimeTypeForFileName('recording.mp4'), 'video/mp4');
      expect(
        remoteVideoMimeTypeForFileName('recording.mov'),
        'video/quicktime',
      );
      expect(remoteVideoMimeTypeForFileName('recording.m4v'), 'video/x-m4v');
      expect(remoteVideoMimeTypeForFileName('recording.webm'), 'video/webm');
      expect(remoteVideoMimeTypeForFileName('notes.txt'), isNull);
    });

    test('infers MIME types from previewable remote file names', () {
      expect(inferRemoteFileMimeType('diagram.svg'), 'image/svg+xml');
      expect(inferRemoteFileMimeType('photo.JPG'), 'image/jpeg');
      expect(inferRemoteFileMimeType('clip.webm'), 'video/webm');
      expect(inferRemoteFileMimeType('notes.txt'), isNull);
    });

    test('toggles remote file selection while preserving selection order', () {
      const alpha = RemoteFileSelection(
        remotePath: '/home/demo/alpha.txt',
        displayName: 'alpha.txt',
      );
      const beta = RemoteFileSelection(
        remotePath: '/home/demo/beta.txt',
        displayName: 'beta.txt',
      );

      expect(
        toggleRemoteFileSelection(
          currentSelection: const [alpha],
          file: beta,
          allowMultiple: true,
        ),
        const [alpha, beta],
      );
      expect(
        toggleRemoteFileSelection(
          currentSelection: const [alpha, beta],
          file: alpha,
          allowMultiple: true,
        ),
        const [beta],
      );
      expect(
        toggleRemoteFileSelection(
          currentSelection: const [alpha],
          file: beta,
          allowMultiple: false,
        ),
        const [beta],
      );
      expect(
        toggleRemoteFileSelection(
          currentSelection: const [beta],
          file: beta,
          allowMultiple: false,
        ),
        isEmpty,
      );
    });

    test(
      'describes disabled remote file selections from filters and limits',
      () {
        const alpha = RemoteFileSelection(
          remotePath: '/home/demo/alpha.txt',
          displayName: 'alpha.txt',
        );
        const beta = RemoteFileSelection(
          remotePath: '/home/demo/beta.txt',
          displayName: 'beta.txt',
        );
        const blocked = RemoteFileSelection(
          remotePath: '/home/demo/blocked.png',
          displayName: 'blocked.png',
        );
        final constraints = RemoteFilePickerConstraints(
          allowMultiple: true,
          maxSelectionCount: 1,
          selectionAvailability: (file) => file.displayName.endsWith('.png')
              ? 'Only text attachments are supported.'
              : null,
        );

        expect(
          resolveRemoteFileSelectionDisabledReason(
            constraints: constraints,
            currentSelection: const [alpha],
            candidate: beta,
          ),
          'You can select up to 1 file.',
        );
        expect(
          resolveRemoteFileSelectionDisabledReason(
            constraints: constraints,
            currentSelection: const [alpha],
            candidate: blocked,
          ),
          'Only text attachments are supported.',
        );
      },
    );

    test('builds selection semantics labels, hints, and touch tooltips', () {
      expect(
        remoteFileSelectionSemanticsLabel(
          isDirectory: true,
          fileName: 'docs',
          isSelected: false,
        ),
        'Open folder docs',
      );
      expect(
        remoteFileSelectionSemanticsHint(isDirectory: true, isSelected: false),
        'Opens this folder.',
      );
      expect(
        remoteFileSelectionSemanticsLabel(
          isDirectory: false,
          fileName: 'notes.txt',
          isSelected: false,
        ),
        'Select remote file notes.txt',
      );
      expect(
        remoteFileSelectionSemanticsHint(isDirectory: false, isSelected: true),
        'Removes this file from the current selection.',
      );
      expect(
        remoteFileSelectionTooltip(
          isDirectory: false,
          fileName: 'notes.txt',
          isSelected: true,
        ),
        'Deselect notes.txt',
      );
      expect(
        remoteFileSelectionTooltip(
          isDirectory: false,
          fileName: 'blocked.png',
          isSelected: false,
          disabledReason: 'Only text attachments are supported.',
        ),
        'blocked.png is unavailable: Only text attachments are supported.',
      );
    });

    test('rejects known oversized video previews', () {
      expect(
        isRemoteVideoPreviewSizeAllowed(maxRemoteVideoPreviewBytes),
        isTrue,
      );
      expect(
        isRemoteVideoPreviewSizeAllowed(maxRemoteVideoPreviewBytes + 1),
        isFalse,
      );

      expect(
        remoteVideoPreviewTooLargeMessage(
          sizeBytes: maxRemoteVideoPreviewBytes + 1,
        ),
        allOf(
          contains('Video is too large to preview here'),
          contains('100.0 MB'),
          contains('Download it instead'),
        ),
      );
    });

    test('detects svg file names', () {
      expect(isSvgFileName('diagram.svg'), isTrue);
      expect(isSvgFileName('diagram.SVG'), isTrue);
      expect(isSvgFileName('diagram.png'), isFalse);
    });

    test('detects video fixtures for placeholder icon coverage', () {
      expect(isPreviewableVideoFileName('demo.mp4'), isTrue);
      expect(isPreviewableVideoFileName('demo.MOV'), isTrue);
      expect(isPreviewableVideoFileName('demo.webm'), isTrue);
      expect(isPreviewableVideoFileName('demo.avi'), isFalse);
      expect(isPreviewableVideoFileName('demo.png'), isFalse);
      expect(
        resolveSftpFileIcon(isDirectory: false, filename: 'demo.mp4'),
        Icons.video_file,
      );
      expect(
        resolveSftpFileIcon(isDirectory: false, filename: 'diagram.svg'),
        Icons.image,
      );
    });

    test('builds shell-safe clipboard text for copied remote paths', () {
      expect(
        buildSftpCopyPathClipboardText(
          directory: '/home/demo/Project Files',
          filename: "today's notes.txt",
        ),
        r"'/home/demo/Project Files/today'\''s notes.txt'",
      );
    });

    test('blocks oversized image previews before reading remote bytes', () {
      expect(
        resolveSftpImagePreviewBlockMessage(byteCount: 10 * 1024 * 1024 + 1),
        'File is too large to preview here (max 10 MB)',
      );
      expect(
        resolveSftpImagePreviewBlockMessage(byteCount: 10 * 1024 * 1024),
        isNull,
      );
    });

    test('accepts text through 10 MB and keeps rendered Markdown bounded', () {
      const limit = 10 * 1024 * 1024;
      expect(resolveSftpTextEditBlockMessage(byteCount: limit), isNull);
      expect(
        resolveSftpTextEditBlockMessage(byteCount: limit + 1),
        'File is too large to edit here (max 10 MB)',
      );
      expect(
        resolveSftpMarkdownViewBlockMessage(byteCount: 1024 * 1024),
        isNull,
      );
      expect(
        resolveSftpMarkdownViewBlockMessage(byteCount: 1024 * 1024 + 1),
        'File is too large to render here (max 1 MB)',
      );
    });

    test('blocks binary and non-UTF-8 text edits', () {
      expect(
        resolveSftpTextEditBlockMessage(
          byteCount: 4,
          loadedBytes: Uint8List.fromList([0x66, 0x6f, 0x00, 0x6f]),
        ),
        'Binary files cannot be edited here',
      );
      expect(
        resolveSftpTextEditBlockMessage(
          byteCount: 5,
          loadedBytes: Uint8List.fromList('hello'.codeUnits),
        ),
        isNull,
      );
      // Latin-1 "café": saving replacement-decoded text would corrupt the é.
      expect(
        resolveSftpTextEditBlockMessage(
          byteCount: 4,
          loadedBytes: Uint8List.fromList([0x63, 0x61, 0x66, 0xe9]),
        ),
        'Only UTF-8 text files can be edited here',
      );
      expect(
        resolveSftpTextEditBlockMessage(
          byteCount: 5,
          loadedBytes: Uint8List.fromList(utf8.encode('café')),
        ),
        isNull,
      );
    });

    test('treats unknown picker lengths as an unknown upload size', () async {
      expect(
        await selectedUploadSizeBytes([
          AppPlatformFile(name: 'a.txt', size: 3),
          AppPlatformFile(name: 'b.txt', size: 4),
        ]),
        7,
      );

      final broken = _MockXFile();
      when(broken.length).thenThrow(const FileSystemException('stat failed'));
      expect(
        await selectedUploadSizeBytes([
          AppPlatformFile(name: 'a.txt', size: 3),
          AppPlatformFile(name: 'unknown.bin', xFile: broken),
        ]),
        isNull,
      );
    });

    test('rejects picker names that can escape the upload directory', () {
      expect(validateSftpUploadFileName('notes.txt'), isNull);
      expect(validateSftpUploadFileName('..'), isNotNull);
      expect(validateSftpUploadFileName('../authorized_keys'), isNotNull);
      expect(validateSftpUploadFileName(r'..\authorized_keys'), isNotNull);
      expect(validateSftpUploadFileName('/tmp/payload'), isNotNull);
      expect(validateSftpUploadFileName('bad\x00name'), isNotNull);
    });

    test('does not echo unsafe upload names in validation feedback', () {
      expect(
        resolveUnsafeSftpUploadNameMessage([
          AppPlatformFile(name: '../authorized_keys', size: 0),
        ]),
        'The selected file has an unsafe name',
      );
      expect(
        resolveUnsafeSftpUploadNameMessage([
          AppPlatformFile(name: '../one', size: 0),
          AppPlatformFile(name: r'..\two', size: 0),
        ]),
        '2 selected files have unsafe names',
      );
    });

    test('validates new folder names before creating directories', () {
      expect(validateSftpDirectoryName(''), 'Folder name is required');
      expect(validateSftpDirectoryName('  '), 'Folder name is required');
      expect(
        validateSftpDirectoryName('nested/folder'),
        'Folder name cannot contain /',
      );
      expect(
        validateSftpDirectoryName('..'),
        'Choose a folder name, not a navigation shortcut',
      );
      expect(validateSftpDirectoryName('release'), isNull);
    });

    test('validates new text file names before creating files', () {
      expect(validateSftpNewFileName(''), 'File name is required');
      expect(validateSftpNewFileName('   '), 'File name is required');
      expect(
        validateSftpNewFileName('.'),
        'Choose a file name, not a navigation shortcut',
      );
      expect(
        validateSftpNewFileName('..'),
        'Choose a file name, not a navigation shortcut',
      );
      expect(
        validateSftpNewFileName('sub/notes.txt'),
        'File name cannot contain path separators',
      );
      expect(
        validateSftpNewFileName(r'sub\notes.txt'),
        'File name cannot contain path separators',
      );
      expect(
        validateSftpNewFileName('bad\x00name.txt'),
        'File name contains an invalid character',
      );
      expect(
        validateSftpNewFileName('a' * 256),
        'File name is too long (max 255 bytes)',
      );
      expect(
        validateSftpNewFileName('é' * 128),
        'File name is too long (max 255 bytes)',
      );
      expect(validateSftpNewFileName('.env'), isNull);
      expect(validateSftpNewFileName('notes.md'), isNull);
      expect(validateSftpNewFileName('deploy-v2.sh'), isNull);
      expect(validateSftpNewFileName('a' * 255), isNull);
    });

    test('applies quick extension presets cleanly', () {
      final emptyMd = applySftpFileExtensionPreset(
        TextEditingValue.empty,
        '.md',
      );
      expect(emptyMd.text, '.md');
      expect(emptyMd.selection, const TextSelection.collapsed(offset: 0));

      final emptyEnv = applySftpFileExtensionPreset(
        TextEditingValue.empty,
        '.env',
      );
      expect(emptyEnv.text, '.env');
      expect(emptyEnv.selection, const TextSelection.collapsed(offset: 4));

      final swappedPlaceholder = applySftpFileExtensionPreset(
        const TextEditingValue(
          text: '.txt',
          selection: TextSelection.collapsed(offset: 0),
        ),
        '.yaml',
      );
      expect(swappedPlaceholder.text, '.yaml');
      expect(
        swappedPlaceholder.selection,
        const TextSelection.collapsed(offset: 0),
      );

      final appended = applySftpFileExtensionPreset(
        const TextEditingValue(text: 'notes'),
        '.md',
      );
      expect(appended.text, 'notes.md');
      expect(appended.selection, const TextSelection.collapsed(offset: 8));

      final swappedExtension = applySftpFileExtensionPreset(
        const TextEditingValue(text: 'notes.txt'),
        '.json',
      );
      expect(swappedExtension.text, 'notes.json');

      final preservedDotSegment = applySftpFileExtensionPreset(
        const TextEditingValue(text: 'docker-compose.prod'),
        '.yaml',
      );
      expect(preservedDotSegment.text, 'docker-compose.prod.yaml');
    });

    test('describes editor capabilities for recognized file types', () {
      expect(
        describeSftpEditorCapabilities('README.md'),
        'Markdown · syntax + preview',
      );
      expect(
        describeSftpEditorCapabilities('deploy.sh'),
        'Shell · syntax highlighting',
      );
      expect(
        describeSftpEditorCapabilities('config.yaml'),
        'YAML · syntax highlighting',
      );
      expect(
        describeSftpEditorCapabilities('Dockerfile'),
        'Dockerfile · syntax highlighting',
      );
      expect(
        describeSftpEditorCapabilities('paper.tex'),
        'LaTeX · syntax highlighting',
      );
      // The highlighter has no grammar for these.
      for (final name in ['notes.txt', 'main.tf', 'main.zig']) {
        expect(describeSftpEditorCapabilities(name), isNull, reason: name);
      }
      expect(describeSftpEditorCapabilities(''), isNull);
    });

    test('bounds stale SFTP operations with a timeout', () async {
      final completer = Completer<String>();

      await expectLater(
        withSftpOperationTimeout(
          completer.future,
          timeout: const Duration(milliseconds: 1),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('resolves directory taps as navigation', () {
      expect(
        resolveSftpFileTapIntent(isDirectory: true, filename: 'Documents'),
        SftpFileTapIntent.navigate,
      );
    });

    test('resolves image taps as preview', () {
      expect(
        resolveSftpFileTapIntent(isDirectory: false, filename: 'diagram.png'),
        SftpFileTapIntent.preview,
      );
    });

    test('resolves video taps as video preview', () {
      expect(
        resolveSftpFileTapIntent(
          isDirectory: false,
          filename: 'screen-recording.mp4',
        ),
        SftpFileTapIntent.previewVideo,
      );
    });

    test('resolves preview kind for row action availability', () {
      expect(
        resolveSftpPreviewKind(isDirectory: true, filename: 'clip.mp4'),
        isNull,
      );
      expect(
        resolveSftpPreviewKind(isDirectory: false, filename: 'diagram.png'),
        SftpPreviewKind.image,
      );
      expect(
        resolveSftpPreviewKind(isDirectory: false, filename: 'clip.webm'),
        SftpPreviewKind.video,
      );
      expect(
        resolveSftpPreviewKind(isDirectory: false, filename: 'notes.txt'),
        isNull,
      );
    });

    test(
      'HTML opens as source, with preview available on WebView platforms',
      () {
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        for (final platform in TargetPlatform.values) {
          debugDefaultTargetPlatformOverride = platform;
          final supported = const {
            TargetPlatform.android,
            TargetPlatform.iOS,
            TargetPlatform.macOS,
          }.contains(platform);
          for (final name in ['page.HTML', 'report.htm']) {
            expect(canPreviewSftpHtml(name), supported);
            expect(
              resolveSftpFileTapIntent(isDirectory: false, filename: name),
              SftpFileTapIntent.edit,
            );
            expect(
              resolveSftpFileTapIntent(isDirectory: true, filename: name),
              SftpFileTapIntent.navigate,
            );
          }
        }
      },
    );

    test('resolves other file taps as edit', () {
      expect(
        resolveSftpFileTapIntent(isDirectory: false, filename: 'notes.txt'),
        SftpFileTapIntent.edit,
      );
    });
  });
}
