import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';

import '../../helpers/in_memory_sftp.dart';
import '../../helpers/test_fixtures.dart';
import '../../helpers/tooltip_finder.dart';

const _home = '/home/demo';

/// A server that takes [_roundTrip] to answer and can run out of file
/// handles, answer one request at a time, or lose the connection.
class _BusyServer extends InMemorySftpClient {
  static const _roundTrip = Duration(milliseconds: 1);

  int? maxHandles;
  bool oneAtATime = false;

  /// Requests answered before the connection drops.
  int? answersBeforeDrop;

  int openHandles = 0;
  int peakHandles = 0;
  int refusedOpens = 0;
  void Function(String path)? onRefusedOpen;
  Future<void>? _lastReply;

  /// Applies a request, then answers it. A lost connection answers with an
  /// error, whether or not the request was applied.
  Future<T> request<T>(Future<T> Function() apply) async {
    if (oneAtATime) {
      final previous = _lastReply;
      final done = Completer<void>();
      _lastReply = done.future;
      await previous;
      try {
        await Future<void>.delayed(_roundTrip);
        return await apply();
      } finally {
        if (identical(_lastReply, done.future)) _lastReply = null;
        done.complete();
      }
    }
    await Future<void>.delayed(_roundTrip);
    if (answersBeforeDrop case final left?) {
      // ignore: only_throw_errors, dartssh2 models closed channels this way.
      if (left <= 0) throw SftpAbortError('SFTP channel closed');
      answersBeforeDrop = left - 1;
    }
    return apply();
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) =>
      request(() => super.stat(path, followLink: followLink));

  @override
  Future<String> absolute(String path) => request(() => super.absolute(path));

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) =>
      request(() => super.setStat(path, attrs));

  @override
  Future<void> remove(String filename) => request(() => super.remove(filename));

  @override
  Future<void> rename(String oldPath, String newPath) =>
      request(() => super.rename(oldPath, newPath));

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) => request(() async {
    if (maxHandles case final most? when openHandles >= most) {
      refusedOpens++;
      onRefusedOpen?.call(path);
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'Failure');
    }
    final file = await super.open(path, mode: mode);
    peakHandles = max(peakHandles, ++openHandles);
    return _BusyFile(this, file);
  });
}

class _BusyFile extends Fake implements SftpFile {
  _BusyFile(this._server, this._file);

  final _BusyServer _server;
  final SftpFile _file;

  @override
  Future<void> setStat(SftpFileAttrs attrs) =>
      _server.request(() => _file.setStat(attrs));

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) => _server.request(() => _file.writeBytes(data, offset: offset));

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) async* {
    // Two reads, so that a drop can fall between them.
    final bytes = await _server.request(_file.readBytes);
    yield bytes.sublist(0, bytes.length ~/ 2);
    yield await _server.request(
      () => _file.readBytes(offset: bytes.length ~/ 2),
    );
  }

  @override
  Future<void> close() => _server.request(() async {
    _server.openHandles--;
    await _file.close();
  });
}

class _Picker extends FilePickerPlatform {
  _Picker({this.files = const [], this.directory});

  final List<PlatformFile> files;
  final String? directory;

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => files;

  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => Uri.directory(directory!);
}

void _usePicker(_Picker picker) {
  final previous = FilePickerPlatform.instance;
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = previous);
}

AppPlatformFile _localFile(String name, List<int> bytes) =>
    AppPlatformFile(name: name, bytes: Uint8List.fromList(bytes));

Future<void> _pumpBrowser(WidgetTester tester, _BusyServer server) async {
  // Tall enough to show every file.
  tester.view
    ..physicalSize = const Size(800, 3000)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final ssh = ClosableMockSshClient();
  when(ssh.sftp).thenAnswer((_) async => server);
  final session = SshSession(
    connectionId: 7,
    hostId: 1,
    client: ssh,
    config: const SshConnectionConfig(
      hostname: 'demo.example.com',
      port: 22,
      username: 'demo',
    ),
  );
  addTearDown(session.close);
  final container = ProviderContainer(
    overrides: [
      activeSessionsProvider.overrideWith(
        () => TestActiveSessionsNotifier(sessions: [session]),
      ),
      monetizationServiceProvider.overrideWithValue(
        createMockMonetizationService(),
      ),
      monetizationStateProvider.overrideWith(
        (ref) => Stream.value(freeMonetizationState),
      ),
      sftpBrowserViewStoreProvider.overrideWithValue(
        MemorySftpBrowserViewStore(),
      ),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        home: const SftpScreen(hostId: 1, connectionId: 7),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Lets the running batch, and the folder reload after it, end. Waiting for
/// the server schedules no frames, which is all that pumpAndSettle looks at.
Future<void> _finishBatch(WidgetTester tester) async {
  for (var i = 0; i < 100; i++) {
    // A cancelled stream answers with a future outside the test's clock.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
    final running = find
        .widgetWithText(OutlinedButton, 'Cancel')
        .evaluate()
        .isNotEmpty;
    // The first pumps still close the sheet that started the batch.
    if (!running && i > 4) break;
  }
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pumpAndSettle();
}

/// Opens the Add sheet, taps Upload files and lets [milliseconds]
/// pass, or waits for the end.
Future<void> _upload(WidgetTester tester, {int? milliseconds}) async {
  await tester.tap(findTooltip('Add to folder'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Upload files'));
  if (milliseconds == null) {
    await tester.pump();
    await _finishBatch(tester);
    return;
  }
  for (var i = 0; i < milliseconds; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

Future<void> _selectFiles(WidgetTester tester, Iterable<String> names) async {
  await tester.tap(findTooltip('Show filter bar'));
  await tester.pump();
  await tester.tap(findTooltip('Select files'));
  await tester.pumpAndSettle();
  for (final name in names) {
    await tester.tap(find.text(name));
    await tester.pump();
  }
}

/// Downloads the selection into a new folder and returns that folder.
Future<Directory> _download(WidgetTester tester) async {
  final temp = Directory.systemTemp.createTempSync('sftp-batch-transfers-');
  addTearDown(() => temp.deleteSync(recursive: true));
  final staging = Directory('${temp.path}/staging')..createSync();
  final saved = Directory('${temp.path}/saved')..createSync();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = tester.binding.defaultBinaryMessenger
    ..setMockMethodCallHandler(channel, (_) async => staging.path);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  _usePicker(_Picker(directory: saved.path));
  await tester.runAsync(() async {
    await tester.tap(find.widgetWithText(TextButton, 'Download'));
    for (var i = 0; i < 500; i++) {
      await tester.pump();
      if (find.text('Download results').evaluate().isNotEmpty ||
          find.byType(SnackBar).evaluate().isNotEmpty) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
  await tester.pumpAndSettle();
  return saved;
}

List<String> _namesIn(Directory directory) =>
    [for (final entry in directory.listSync()) entry.uri.pathSegments.last]
      ..sort();

/// Registers tests of whole batches against a server that takes its time.
void registerPresentationScreensSftpBatchTransfersTests() {
  group('sftp_batch_transfers', () {
    final many = [for (var i = 10; i < 50; i++) 'f$i.txt'];
    List<int> bytesOf(String name) => name.codeUnits;

    void expectUploaded(_BusyServer server) {
      expect(server.openHandles, 0);
      for (final name in many) {
        expect(server.files['$_home/$name'], bytesOf(name), reason: name);
      }
      expect(find.text('Uploaded ${many.length} files'), findsOneWidget);
    }

    testWidgets('uploads many files at once', (tester) async {
      final server = _BusyServer();
      _usePicker(
        _Picker(files: [for (final n in many) _localFile(n, bytesOf(n))]),
      );
      await _pumpBrowser(tester, server);
      await _upload(tester);
      expectUploaded(server);
      expect(server.peakHandles, inInclusiveRange(2, 16));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final (kind, prepare) in <(String, void Function(_BusyServer))>[
      ('has three file handles', (server) => server.maxHandles = 3),
      ('answers one request at a time', (server) => server.oneAtATime = true),
    ]) {
      testWidgets('uploads, downloads and deletes on a server that $kind', (
        tester,
      ) async {
        final server = _BusyServer();
        prepare(server);
        _usePicker(
          _Picker(files: [for (final n in many) _localFile(n, bytesOf(n))]),
        );
        await _pumpBrowser(tester, server);
        await _upload(tester);
        expectUploaded(server);

        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        await _selectFiles(tester, many);
        final saved = await _download(tester);
        expect(find.text('Downloaded ${many.length} files'), findsOneWidget);
        expect(_namesIn(saved), many);
        for (final name in many) {
          expect(File('${saved.path}/$name').readAsBytesSync(), bytesOf(name));
        }

        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, 'Delete'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await tester.pump();
        await _finishBatch(tester);
        expect(server.files, isEmpty);
        expect(server.openHandles, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('picked files with one name replace each other in order', (
      tester,
    ) async {
      final server = _BusyServer();
      _usePicker(
        _Picker(
          files: [
            _localFile('first.txt', [0]),
            _localFile('same.txt', [1]),
            _localFile('same.txt', [2, 2]),
            _localFile('same.txt', [3]),
          ],
        ),
      );
      await _pumpBrowser(tester, server);
      await _upload(tester);
      expect(server.files['$_home/same.txt'], [3]);
      expect(find.text('Uploaded 4 files'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final (posixRename, linkLast) in [
      (true, true),
      (true, false),
      (false, true),
      (false, false),
    ]) {
      testWidgets('a link and the file it leads to are written in order, '
          'posix-rename: $posixRename, link last: $linkLast', (tester) async {
        final server = _BusyServer()
          ..posixRename = posixRename
          ..links['$_home/link.txt'] = '$_home/real.txt'
          ..writeFile('$_home/real.txt', [9]);
        _usePicker(
          _Picker(
            files: [
              _localFile('first.txt', [0]),
              if (linkLast) _localFile('real.txt', [1]),
              _localFile('link.txt', [2]),
              if (!linkLast) _localFile('real.txt', [1]),
              _localFile('other.txt', [3]),
            ],
          ),
        );
        await _pumpBrowser(tester, server);
        await _upload(tester);
        expect(find.text('Uploaded 4 files'), findsOneWidget);
        expect(server.files['$_home/real.txt'], [if (linkLast) 2 else 1]);
        expect(server.links['$_home/link.txt'], '$_home/real.txt');
        expect(
          [
            ...server.files.keys,
            ...server.directories,
          ].where((path) => path.contains('.monkeyssh')),
          isEmpty,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('a refused replacement is not tried again on a changed file', (
      tester,
    ) async {
      final server = _BusyServer()
        ..maxHandles = 1
        ..writeFile('$_home/a.txt', [0])
        ..writeFile('$_home/b.txt', [0])
        ..writeFile('$_home/c.txt', [0]);
      // Another program changes c.txt after its first try was refused.
      server.onRefusedOpen = (path) =>
          server.writeFile('$_home/c.txt', [7, 7], modifyTime: server.now + 5);
      _usePicker(
        _Picker(
          files: [
            _localFile('a.txt', [1]),
            _localFile('b.txt', [2, 2, 2]),
            _localFile('c.txt', [3, 3, 3]),
          ],
        ),
      );
      await _pumpBrowser(tester, server);
      await _upload(tester);
      expect(server.refusedOpens, 1);
      expect(server.files['$_home/a.txt'], [1]);
      expect(server.files['$_home/b.txt'], [2, 2, 2]);
      expect(server.files['$_home/c.txt'], [7, 7]);
      expect(
        find.text(
          'Uploaded 2 of 3 files. '
          'Upload failed. Check the connection and try again.',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Cancel tells the truth about every upload in flight', (
      tester,
    ) async {
      // Stop at many different moments of the batch.
      for (var at = 1; at < 40; at += 3) {
        final server = _BusyServer();
        for (final name in many.skip(20)) {
          server.writeFile('$_home/$name', [0]);
        }
        _usePicker(
          _Picker(files: [for (final n in many) _localFile(n, bytesOf(n))]),
        );
        await _pumpBrowser(tester, server);
        await _upload(tester, milliseconds: at);
        final cancel = find.widgetWithText(OutlinedButton, 'Cancel');
        final running = cancel.evaluate().isNotEmpty;
        if (running) await tester.tap(cancel);
        await _finishBatch(tester);

        final uploaded = many
            .where(
              (name) => listEquals(server.files['$_home/$name'], bytesOf(name)),
            )
            .length;
        // Nothing half-written stays, and no replaced file is lost.
        for (final (index, name) in many.indexed) {
          final now = server.files['$_home/$name'];
          expect(
            listEquals(now, bytesOf(name)) ||
                (index < 20 ? now == null : listEquals(now, [0])),
            isTrue,
            reason: '$name at $at ms: $now',
          );
        }
        expect(
          find.text(
            uploaded == 0
                ? 'Upload cancelled'
                : uploaded == many.length
                ? 'Uploaded 40 files'
                : 'Upload cancelled. Uploaded $uploaded of 40 files.',
          ),
          findsOneWidget,
          reason: 'at $at ms',
        );
        expect(server.openHandles, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('a dropped connection never calls a partial upload done', (
      tester,
    ) async {
      var everDone = 0;
      for (var answers = 3; answers < 150; answers += 7) {
        final server = _BusyServer();
        for (final name in many.skip(20)) {
          server.writeFile('$_home/$name', [0]);
        }
        _usePicker(
          _Picker(files: [for (final n in many) _localFile(n, bytesOf(n))]),
        );
        await _pumpBrowser(tester, server);
        server.answersBeforeDrop = answers;
        await _upload(tester);
        final details = tester.widget<SnackBarAction>(
          find.byType(SnackBarAction).first,
        );
        details.onPressed();
        await tester.pumpAndSettle();
        var done = 0;
        for (final (index, name) in many.indexed) {
          final now = server.files['$_home/$name'];
          if (find.bySemanticsLabel('$name, Done').evaluate().isNotEmpty) {
            done++;
            expect(now, bytesOf(name), reason: '$name after $answers');
          } else if (index >= 20) {
            // Replaced files keep their old or their new content.
            expect(
              listEquals(now, [0]) || listEquals(now, bytesOf(name)),
              isTrue,
              reason: '$name after $answers: $now',
            );
          }
        }
        expect(done, lessThan(many.length));
        everDone += done;
        await tester.pumpWidget(const SizedBox.shrink());
      }
      expect(everDone, isPositive);
    });

    testWidgets('a dropped connection saves no partial download', (
      tester,
    ) async {
      final server = _BusyServer();
      for (final name in many) {
        server.writeFile('$_home/$name', bytesOf(name));
      }
      await _pumpBrowser(tester, server);
      await _selectFiles(tester, many);
      server.answersBeforeDrop = 100;
      final saved = await _download(tester);
      final names = _namesIn(saved);
      expect(names, isNotEmpty);
      expect(names.length, lessThan(many.length));
      for (final name in names) {
        expect(File('${saved.path}/$name').readAsBytesSync(), bytesOf(name));
        expect(find.bySemanticsLabel('$name, Done'), findsOneWidget);
      }
      expect(
        find.bySemanticsLabel(RegExp(', Done')).evaluate().length,
        names.length,
      );
      expect(
        find.bySemanticsLabel(RegExp('Failed: Connection lost')),
        findsNWidgets(many.length - names.length),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
