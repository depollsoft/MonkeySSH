import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/remote_archive_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:path/path.dart' as p;

import '../../helpers/test_fixtures.dart';
import '../../helpers/tooltip_finder.dart';

const _home = '/home/demo';

/// How the path of a file that is still being uploaded beside others starts.
const _staged = '$_home/.monkeyssh-upload-';

/// Flat host tree: files with sizes and folders, plus per-path failures.
class _HostSftp extends Fake implements SftpClient {
  _HostSftp({Map<String, int>? files, Set<String>? directories})
    : files = {...?files},
      directories = {_home, ...?directories};

  final Map<String, int> files;
  final Set<String> directories;
  final links = <String>{};
  final failures = <String, Object>{};
  final removed = <String>[];
  final renamed = <(String, String)>[];

  static Never _missing() =>
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'No such file');

  void _failIfAsked(String path) {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (failures[path] case final failure?) throw failure;
  }

  SftpFileAttrs _attrs(String path) {
    if (path == '/' || path == '/home' || directories.contains(path)) {
      return SftpFileAttrs(
        mode: const SftpFileMode.value(0x41ED),
        userID: path == '/' ? 0 : 1000,
      );
    }
    if (files[path] case final size?) {
      return SftpFileAttrs(
        size: size,
        mode: SftpFileMode.value(links.contains(path) ? 0xA1FF : 0x81A4),
      );
    }
    _missing();
  }

  @override
  Future<String> absolute(String path) async => _home;

  /// Holds `stat` for a path until completed, to play a slow server.
  final statGates = <String, Completer<void>>{};

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    await statGates[path]?.future;
    return _attrs(path);
  }

  @override
  Future<List<SftpName>> listdir(String path) async {
    if (!directories.contains(path)) _missing();
    return [
      for (final entry in {...directories, ...files.keys})
        if (entry.startsWith('$path/') &&
            !entry.substring(path.length + 1).contains('/'))
          SftpName(
            filename: entry.substring(path.length + 1),
            longname: entry,
            attr: _attrs(entry),
          ),
    ];
  }

  final removeGates = <String, Completer<void>>{};
  bool loseLinkReply = false;
  bool keepStagingLinks = false;

  @override
  Future<void> remove(String filename) async {
    if (keepStagingLinks && filename.startsWith(_staged)) {
      return Future<void>.error(
        SftpStatusError(SftpStatusCode.permissionDenied, 'denied'),
      );
    }
    await removeGates[filename]?.future;
    _failIfAsked(filename);
    if (files.remove(filename) == null) _missing();
    removed.add(filename);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    _failIfAsked(oldPath);
    final size = files.remove(oldPath) ?? _missing();
    files[newPath] = size;
    renamed.add((oldPath, newPath));
  }

  @override
  Future<bool> get supportsHardLink async => true;

  @override
  Future<void> hardLink(String source, String target) async {
    if (files.containsKey(target)) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'exists');
    }
    files[target] = files[source] ?? _missing();
    if (loseLinkReply) return Future<void>.error(SftpAbortError('lost'));
  }

  @override
  Future<void> renameNoReplace(String oldPath, String newPath) async {
    if (files.containsKey(newPath)) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'Failure');
    }
    await rename(oldPath, newPath);
  }

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    directories.add(path);
  }

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) async {}

  @override
  Future<void> rmdir(String dirname) async {
    directories.remove(dirname);
  }

  @override
  Future<void> close() async {}
}

/// Records transfers instead of touching SFTP handles.
class _TransferService extends RemoteFileService {
  final downloadFailures = <String, Object>{};
  final downloads = <String>[];
  final downloadTokens = <RemoteFileDownloadCancelToken?>[];
  final uploads = <String>[];
  final completedUploads = <String>[];
  Completer<void>? uploadGate;
  Completer<void>? downloadGate;

  /// Fails the write that follows [uploadGate], as a dropped connection.
  Object? failAfterGate;

  @override
  Future<void> downloadFile({
    required SftpClient sftp,
    required String remotePath,
    required String localPath,
    FutureOr<void> Function(int downloadedBytes)? onProgress,
    int? maxBytes,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    downloads.add(remotePath);
    downloadTokens.add(cancelToken);
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (downloadFailures[remotePath] case final failure?) throw failure;
    await downloadGate?.future;
    cancelToken?.throwIfCancelled();
    File(localPath).writeAsStringSync(remotePath);
    await onProgress?.call(remotePath.length);
  }

  @override
  Future<void> uploadStream({
    required SftpClient sftp,
    required String remotePath,
    required Stream<List<int>> stream,
    bool applyPrivateMode = true,
    bool createOnly = false,
    ({int? owner})? staging,
    SftpFileAttrs? replacing,
    bool expectNew = false,
    void Function()? beforeWrite,
    void Function(Object? error)? onCleanupFailed,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) async {
    uploads.add(remotePath);
    final host = sftp as _HostSftp;
    final created = !host.files.containsKey(remotePath);
    if (created) host.files[remotePath] = 0;
    try {
      beforeWrite?.call();
      await onProgress?.call(1);
      await uploadGate?.future;
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      if (failAfterGate case final failure?) throw failure;
      await onProgress?.call(2);
    } on Object {
      if (created) await host.remove(remotePath);
      rethrow;
    }
    completedUploads.add(remotePath);
  }
}

class _LargeDownloadService extends RemoteFileService {
  _LargeDownloadService(this.sizeBytes);

  final int sizeBytes;

  @override
  Future<void> downloadFile({
    required SftpClient sftp,
    required String remotePath,
    required String localPath,
    FutureOr<void> Function(int downloadedBytes)? onProgress,
    int? maxBytes,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    final file = File(localPath)..writeAsBytesSync([1, 2, 3]);
    file.openSync(mode: FileMode.append)
      ..truncateSync(sizeBytes)
      ..closeSync();
    await onProgress?.call(sizeBytes);
  }
}

class _Picker extends FilePickerPlatform {
  List<PlatformFile> files = [];
  String? directory;
  Uri? directoryUri;
  Completer<void>? pickDirectoryGate;
  bool supportsStreamSave = false;
  final savedNames = <String>[];
  final streamSavedNames = <String>[];
  final streamSavedLengths = <int>[];

  @override
  bool get supportsSaveFileFromStream => supportsStreamSave;

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    savedNames.add(fileName);
    return Uri.parse('content://saved/$fileName');
  }

  @override
  Future<Uri?> saveFileFromStream({
    required String fileName,
    required Stream<Uint8List> data,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    var total = 0;
    await for (final chunk in data) {
      total += chunk.length;
    }
    streamSavedNames.add(fileName);
    streamSavedLengths.add(total);
    return Uri.parse('content://saved/$fileName');
  }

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
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => directory;

  // The platform default builds the URI for `defaultTargetPlatform`, which
  // these tests override, while the app reads it back with the host's path
  // style. A real picker's URI always matches the host.
  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    await pickDirectoryGate?.future;
    if (directoryUri != null) {
      return directoryUri;
    }
    final picked = directory;
    return picked == null ? null : Uri.directory(picked);
  }
}

ProviderContainer _container(
  _HostSftp sftp, {
  required MemorySftpBrowserViewStore store,
  RemoteFileService? files,
  RemoteCommandRunner? runner,
  HostRepository? hosts,
}) {
  final ssh = ClosableMockSshClient();
  when(ssh.sftp).thenAnswer((_) async => sftp);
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
      sftpBrowserViewStoreProvider.overrideWithValue(store),
      if (hosts != null) hostRepositoryProvider.overrideWithValue(hosts),
      if (files != null) remoteFileServiceProvider.overrideWithValue(files),
      if (runner != null)
        remoteCommandRunnerFactoryProvider.overrideWithValue((_) => runner),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// Opens the browser as a pushed route over a home page, so Back and Close
/// have somewhere to go.
Future<void> _pumpBrowserRoute(
  WidgetTester tester,
  ProviderContainer container, {
  bool showCloseButton = false,
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: Text('home page'))),
    ),
  );
  unawaited(
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => SftpScreen(
              hostId: 1,
              connectionId: 7,
              showCloseButton: showCloseButton,
            ),
          ),
        ),
  );
  await tester.pumpAndSettle();
}

/// System Back, as the Android back button or the iOS swipe sends it.
Future<void> _systemBack(WidgetTester tester) async {
  await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
  await tester.pumpAndSettle();
}

/// Opens the Add sheet and taps Upload files.
Future<void> _tapUploadFiles(WidgetTester tester) async {
  await tester.tap(findTooltip('Add to folder'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Upload files'));
  await tester.pumpAndSettle();
}

void _usePicker(_Picker picker) {
  final previous = FilePickerPlatform.instance;
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = previous);
}

Future<void> _pumpBrowser(
  WidgetTester tester,
  ProviderContainer container, {
  int hostId = 1,
  TargetPlatform platform = TargetPlatform.android,
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: ThemeData(platform: platform),
        home: SftpScreen(
          key: ValueKey(hostId),
          hostId: hostId,
          connectionId: 7,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

List<String> _listedNames(WidgetTester tester, Iterable<String> candidates) {
  final shown = [
    for (final name in candidates)
      if (find.text(name).evaluate().isNotEmpty)
        (name, tester.getTopLeft(find.text(name).first).dy),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final (name, _) in shown) name];
}

/// Waits until the page has emptied [temp], which it does on the real disk
/// after it has shown the result.
Future<void> _waitForCleanup(WidgetTester tester, Directory temp) =>
    tester.runAsync(() async {
      for (var i = 0; i < 200 && temp.listSync().isNotEmpty; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

Future<void> _selectFiles(WidgetTester tester, List<String> names) async {
  if (findTooltip('Show filter bar').evaluate().isNotEmpty) {
    await _openFilter(tester);
  }
  await tester.tap(findTooltip('Select files'));
  await tester.pumpAndSettle();
  for (final name in names) {
    await tester.tap(find.text(name));
    await tester.pump();
  }
}

Finder _barAction(String label) => find.widgetWithText(TextButton, label);

Future<void> _openFilter(WidgetTester tester) async {
  await tester.tap(findTooltip('Show filter bar'));
  await tester.pump();
}

void main() {
  setUpAll(() {
    registerFallbackValue(Uint8List(0));
  });

  for (final mode in ['monkey_mux', 'tmux', null]) {
    testWidgets('SFTP adds a folder as a $mode project on this host', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hosts = HostRepository(db, SecretEncryptionService.forTesting());
      final id = await hosts.insert(
        HostsCompanion.insert(
          label: 'Studio',
          hostname: 'demo.example.com',
          username: 'demo',
          remoteMuxBackend: Value(mode),
          tmuxSessionName: Value(mode == null ? null : 'mobile-app'),
          tmuxWorkingDirectory: Value(mode == null ? null : '/src'),
          projectDirectories: const Value(
            '[{"name":"api","directory":"/api"}]',
          ),
        ),
      );
      final sftp = _HostSftp(
        directories: {'$_home/Mobile app'},
        files: {'$_home/README.md': 4},
      );
      await _pumpBrowser(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), hosts: hosts),
        hostId: id,
      );
      await tester.longPress(find.text('README.md'));
      await tester.pumpAndSettle();
      expect(find.text('Add as project'), findsNothing);
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      if (mode == 'tmux') {
        final click = await tester.startGesture(
          tester.getCenter(find.text('Mobile app')),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await click.up();
      } else {
        await tester.longPress(find.text('Mobile app'));
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add as project'));
      await tester.pumpAndSettle();
      expect(find.text('$_home/Mobile app'), findsOneWidget);
      final name = find.byKey(const Key('project-workspace'));
      expect(
        tester.widget<TextFormField>(name).controller!.text,
        mode == null ? 'mobile-app' : 'mobile-app-2',
      );
      await tester.enterText(name, 'mobile');
      await tester.tap(find.widgetWithText(FilledButton, 'Add project'));
      await tester.pumpAndSettle();
      final host = (await hosts.getById(id))!;
      expect(host.projects, [
        if (mode != null)
          const HostProject(name: 'mobile-app', directory: '/src'),
        const HostProject(name: 'api', directory: '/api'),
        const HostProject(name: 'mobile', directory: '$_home/Mobile app'),
      ]);
      expect(host.remoteMuxBackend, mode);
      expect(find.text('Mobile app'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('More actions for Mobile app'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add as project'));
      await tester.pumpAndSettle();
      expect(
        find.text('This folder is already a project on this host.'),
        findsOneWidget,
      );
      expect(name, findsNothing);
    });
  }

  testWidgets(
    'SFTP adding the first project promotes the live pre-project mux session',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hosts = HostRepository(db, SecretEncryptionService.forTesting());
      final id = await hosts.insert(
        HostsCompanion.insert(
          label: 'Studio',
          hostname: 'demo.example.com',
          username: 'demo',
          remoteMuxBackend: const Value('monkey_mux'),
          tmuxSessionName: const Value('mobile-app'),
          tmuxWorkingDirectory: const Value('/src'),
        ),
      );
      final host = (await hosts.getById(id))!;
      final sftp = _HostSftp(directories: {'$_home/Mobile app'});
      final ssh = ClosableMockSshClient();
      when(ssh.sftp).thenAnswer((_) async => sftp);
      final session =
          SshSession(
              connectionId: 7,
              hostId: id,
              client: ssh,
              config: const SshConnectionConfig(
                hostname: 'demo.example.com',
                port: 22,
                username: 'demo',
              ),
              connectedHostIdentity: computeOpenHostRestoreIdentity(host),
              canShareWithProjects: true,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'mobile-app';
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
          hostRepositoryProvider.overrideWithValue(hosts),
        ],
      );
      addTearDown(container.dispose);

      await _pumpBrowser(tester, container, hostId: id);
      expect(session.project, isNull);
      await tester.longPress(find.text('Mobile app'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add as project'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Add project'));
      await tester.pumpAndSettle();

      expect(
        session.project,
        const HostProject(name: 'mobile-app', directory: '/src'),
      );
      expect(session.projectBackend, RemoteMuxBackend.monkeyMux);
    },
  );

  testWidgets('filter toggle removes the whole row and reclaims its height', (
    tester,
  ) async {
    final store = MemorySftpBrowserViewStore();
    final sftp = _HostSftp(
      files: {'$_home/notes.txt': 1, '$_home/build.log': 2},
    );
    await _pumpBrowser(tester, _container(sftp, store: store));
    final field = find.byKey(const ValueKey('sftpFilterField'));
    final sort = find.byKey(const ValueKey('sftpSortViewButton'));
    final notes = find.text('notes.txt');
    final listTop = tester.getTopLeft(notes).dy;
    expect(find.byType(SftpBrowserToolbar), findsNothing);

    await _openFilter(tester);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(tester.getRect(field).height, tester.getRect(sort).height);
    expect(tester.getTopLeft(notes).dy, greaterThan(listTop));

    await tester.enterText(field, 'log');
    await tester.pump();
    expect(notes, findsNothing);
    await tester.tap(findTooltip('Hide filter bar'));
    await tester.pumpAndSettle();
    expect(find.byType(SftpBrowserToolbar), findsNothing);
    expect(tester.getTopLeft(notes).dy, listTop);
    expect(store.filters, isEmpty);
  });

  testWidgets('sort, hidden-file and filter settings persist per host', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/.env': 5, '$_home/big.log': 900, '$_home/small.txt': 10},
      directories: {'$_home/src'},
    );
    final store = MemorySftpBrowserViewStore();
    final container = _container(sftp, store: store);
    const names = ['src', '.env', 'big.log', 'small.txt'];
    await _pumpBrowser(tester, container);
    expect(_listedNames(tester, names), names);

    await _openFilter(tester);
    await tester.tap(find.byKey(const ValueKey('sftpSortViewButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Size'));
    await tester.pump();
    await tester.tap(find.text('Largest'));
    await tester.pump();
    await tester.tap(find.text('Size'));
    await tester.pump();
    await tester.tap(find.text('Show hidden files'));
    await tester.pumpAndSettle();

    // Changes apply live without needing a confirmation button.
    expect(_listedNames(tester, names), ['src', 'big.log', 'small.txt']);
    expect(
      store.saved[1],
      const SftpBrowserViewSettings(
        sortField: SftpSortField.size,
        descending: true,
        showHidden: false,
      ),
    );

    await tester.tap(findTooltip('Close'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('sftpFilterField')),
      'BIG',
    );
    await tester.pumpAndSettle();
    expect(_listedNames(tester, names), ['big.log']);

    // Reopening the browser for the same host restores all three.
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpBrowser(tester, container);
    expect(_listedNames(tester, names), ['big.log']);
    expect(find.widgetWithText(TextField, 'BIG'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isFalse,
    );
    await tester.tap(findTooltip('Clear filter'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(_listedNames(tester, names), ['src', 'big.log', 'small.txt']);

    // Another host keeps its own defaults.
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpBrowser(tester, container, hostId: 2);
    expect(_listedNames(tester, names), names);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a filter with no matches offers to clear it', (tester) async {
    final sftp = _HostSftp(files: {'$_home/notes.txt': 1});
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _openFilter(tester);
    await tester.enterText(find.byKey(const ValueKey('sftpFilterField')), 'zz');
    await tester.pumpAndSettle();
    expect(find.text('no matches'), findsOneWidget);
    expect(find.text('0/1'), findsOneWidget);
    await tester.tap(find.text('Clear filter'));
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('filtering for a hidden file offers to reveal hidden files', (
    tester,
  ) async {
    final sftp = _HostSftp(files: {'$_home/.env': 5, '$_home/notes.txt': 10});
    final store = MemorySftpBrowserViewStore()
      ..saved[1] = const SftpBrowserViewSettings(showHidden: false);
    await _pumpBrowser(tester, _container(sftp, store: store));

    await _openFilter(tester);
    await tester.enterText(
      find.byKey(const ValueKey('sftpFilterField')),
      '.env',
    );
    await tester.pumpAndSettle();
    expect(find.text('no matches'), findsOneWidget);
    expect(find.text('Show hidden files'), findsOneWidget);

    await tester.tap(find.text('Show hidden files'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '.env'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    expect(store.saved[1]?.showHidden, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('long-pressing the sort pill flips sort direction', (
    tester,
  ) async {
    final sftp = _HostSftp(files: {'$_home/a.txt': 1, '$_home/z.txt': 2});
    final store = MemorySftpBrowserViewStore();
    await _pumpBrowser(tester, _container(sftp, store: store));
    expect(_listedNames(tester, ['a.txt', 'z.txt']), ['a.txt', 'z.txt']);

    await _openFilter(tester);
    await tester.longPress(find.byKey(const ValueKey('sftpSortViewButton')));
    await tester.pumpAndSettle();
    expect(_listedNames(tester, ['a.txt', 'z.txt']), ['z.txt', 'a.txt']);
    expect(store.saved[1]?.descending, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('several files delete in one action with per-file results', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/b.txt': 2, '$_home/c.txt': 3},
    );
    sftp.failures['$_home/b.txt'] = SftpStatusError(
      SftpStatusCode.permissionDenied,
      'denied',
    );
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt', 'b.txt']);
    expect(find.text('2 files selected'), findsOneWidget);
    await tester.tap(_barAction('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete 2 files'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(sftp.removed, ['$_home/a.txt']);
    expect(find.text('Delete results'), findsOneWidget);
    expect(find.text('Failed: Permission denied'), findsOneWidget);
    expect(find.text('Done'), findsWidgets);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Close'),
      ),
    );
    await tester.pumpAndSettle();
    // The file that failed stays selected for another try.
    expect(find.text('1 file selected'), findsOneWidget);
    expect(find.text('c.txt'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('several files delete at the same time', (tester) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/b.txt': 2, '$_home/c.txt': 3},
    );
    final slow = sftp.removeGates['$_home/a.txt'] = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt', 'b.txt', 'c.txt']);
    await tester.tap(_barAction('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(sftp.removed, ['$_home/b.txt', '$_home/c.txt']);
    expect(find.text('deleting 3 of 3'), findsOneWidget);
    // Cancel cannot take back a file that is being deleted.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    slow.complete();
    await tester.pumpAndSettle();
    expect(sftp.removed, hasLength(3));
    expect(find.text('Deleted 3 files'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Back stops both individual downloads and clears their staging folders',
    (tester) async {
      final log = DiagnosticsLogService(enabled: true);
      DiagnosticsLogService.debugInstance = log;
      addTearDown(() {
        DiagnosticsLogService.debugInstance = null;
        log.dispose();
      });
      final temp = Directory.systemTemp.createTempSync('sftp-leave-');
      addTearDown(() => temp.deleteSync(recursive: true));
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(channel, (_) async => temp.path);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final sftp = _HostSftp(files: {'$_home/a.txt': 1, '$_home/b.txt': 2});
      final transfers = _TransferService();
      final gate = transfers.downloadGate = Completer<void>();
      await _pumpBrowserRoute(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      );
      for (final name in ['a.txt', 'b.txt']) {
        await tester.tap(findTooltip('More actions for $name'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Download'));
        await tester.pumpAndSettle();
      }
      await tester.runAsync(() async {
        for (var i = 0; i < 200 && transfers.downloads.length < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
      });
      expect(
        transfers.downloads,
        unorderedEquals(['$_home/a.txt', '$_home/b.txt']),
      );
      for (final token in transfers.downloadTokens) {
        expect(() => token?.throwIfCancelled(), returnsNormally);
      }
      await _systemBack(tester);
      expect(find.text('home page'), findsOneWidget);
      // A pending read may report a closed handle before checking the token.
      gate.completeError(SftpError('File already closed'));
      await _waitForCleanup(tester, temp);
      expect(temp.listSync(), isEmpty);
      expect(
        log.snapshot().map((entry) => entry.message),
        isNot(contains('download_failed')),
      );
      for (final token in transfers.downloadTokens) {
        expect(
          () => token?.throwIfCancelled(),
          throwsA(isA<RemoteFileDownloadCancelledException>()),
        );
      }
    },
  );

  testWidgets('several files download in one action with per-file results', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('sftp-batch-test-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final saveDirectory = Directory('${temp.path}/saved')..createSync();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => temp.path,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final picker = _Picker()..directory = saveDirectory.path;
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    File('${saveDirectory.path}/a.txt').writeAsStringSync('already here');
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/b.txt': 2, '$_home/c.txt': 3},
    );
    final transfers = _TransferService()
      ..downloadFailures['$_home/b.txt'] = SftpStatusError(
        SftpStatusCode.noSuchFile,
        'gone',
      );
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      platform: TargetPlatform.linux,
    );

    final arrived = transfers.downloadGate = Completer<void>();
    await _selectFiles(tester, ['a.txt', 'b.txt', 'c.txt']);
    await tester.runAsync(() async {
      await tester.tap(_barAction('Download'));
      for (var i = 0; i < 200; i++) {
        await tester.pump();
        // The host gets every request before the first file arrives.
        if (transfers.downloads.length == 3 && !arrived.isCompleted) {
          arrived.complete();
        }
        if (find.text('Download results').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();

    expect(find.text('Download results'), findsOneWidget);
    expect(find.text('Failed: No longer exists'), findsOneWidget);
    final saved = saveDirectory.listSync().map((e) => e.uri.pathSegments.last);
    expect(saved, unorderedEquals(['a.txt', 'a (2).txt', 'c.txt']));
    expect(
      File('${saveDirectory.path}/a.txt').readAsStringSync(),
      'already here',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final lost in [true, false]) {
    testWidgets(
      'upload warning when ${lost ? 'the reply is lost' : 'a hidden name remains'}',
      (tester) async {
        _usePicker(
          _Picker()
            ..files = [
              AppPlatformFile(name: 'a.txt', bytes: Uint8List(2)),
              AppPlatformFile(name: 'b.txt', bytes: Uint8List(2)),
            ],
        );
        final sftp = _HostSftp()
          ..loseLinkReply = lost
          ..keepStagingLinks = !lost;
        await _pumpBrowser(
          tester,
          _container(
            sftp,
            store: MemorySftpBrowserViewStore(),
            files: _TransferService(),
          ),
        );
        await _tapUploadFiles(tester);
        await tester.pumpAndSettle();
        expect(sftp.files.keys, containsAll(['$_home/a.txt', '$_home/b.txt']));
        expect(
          find.textContaining(
            lost
                ? 'Reconnect and check the destination'
                : 'Temporary files may remain',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining('Check the connection and try again'),
          findsNothing,
        );
        if (!lost) {
          expect(find.textContaining('Uploaded 2 files'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('a batch after a lost connection asks for half as much', (
    tester,
  ) async {
    _usePicker(
      _Picker()
        ..files = [
          for (var i = 0; i < 20; i++)
            AppPlatformFile(name: 'file $i.txt', bytes: Uint8List(2)),
        ],
    );
    final transfers = _TransferService()
      ..uploadGate = Completer<void>()
      ..failAfterGate = SftpAbortError('SFTP channel closed');
    await _pumpBrowser(
      tester,
      _container(
        _HostSftp(),
        store: MemorySftpBrowserViewStore(),
        files: transfers,
      ),
    );
    await _tapUploadFiles(tester);
    expect(transfers.uploads, hasLength(16));
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Temporary files may remain'), findsOneWidget);

    transfers
      ..uploads.clear()
      ..uploadGate = Completer<void>()
      ..failAfterGate = null;
    await _tapUploadFiles(tester);
    expect(transfers.uploads, hasLength(8));
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    expect(transfers.completedUploads, hasLength(20));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cancelling an upload removes the partial file', (tester) async {
    final picker = _Picker()
      ..files = [
        AppPlatformFile(
          name: 'first.txt',
          bytes: Uint8List.fromList([1, 2, 3, 4]),
        ),
        AppPlatformFile(
          name: 'second.txt',
          bytes: Uint8List.fromList([2, 3, 4]),
        ),
      ];
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final sftp = _HostSftp(files: {'$_home/other.txt': 0});
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    expect(find.text('uploading 1 of 2'), findsOneWidget);
    expect(findTooltip('Add to folder'), findsNothing);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    // Both were under way, and neither had its own name yet.
    expect(transfers.uploads, hasLength(2));
    expect(transfers.uploads, everyElement(startsWith(_staged)));
    expect(sftp.removed, unorderedEquals(transfers.uploads));
    expect(sftp.files.keys, ['$_home/other.txt']);
    expect(find.text('Upload cancelled'), findsOneWidget);
    expect(findTooltip('Add to folder'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('uploads through a link go one at a time', (tester) async {
    _usePicker(
      _Picker()
        ..files = [
          // The link itself on a host that ignores case.
          AppPlatformFile(name: 'alias.txt', bytes: Uint8List.fromList([1])),
          AppPlatformFile(name: 'target.txt', bytes: Uint8List.fromList([2])),
        ],
    );
    final sftp = _HostSftp(files: {'$_home/Alias.txt': 1})
      ..links.add('$_home/Alias.txt');
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    expect(transfers.uploads, ['$_home/alias.txt']);
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    expect(transfers.completedUploads, [
      '$_home/alias.txt',
      '$_home/target.txt',
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('selected files move into another folder without replacing', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/b.txt': 2, '$_home/docs/b.txt': 9},
      directories: {'$_home/docs'},
    );
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt', 'b.txt']);
    await tester.tap(_barAction('Move'));
    await tester.pumpAndSettle();
    expect(find.text('move 2 files'), findsOneWidget);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await tester.pumpAndSettle();

    expect(sftp.renamed, [('$_home/a.txt', '$_home/docs/a.txt')]);
    expect(sftp.files['$_home/docs/b.txt'], 9);
    expect(sftp.files['$_home/b.txt'], 2);
    expect(
      find.text('Failed: A file with this name is already here'),
      findsOne,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('extract here refuses an archive that escapes its folder', (
    tester,
  ) async {
    final scripts = <String>[];
    Future<RemoteCommandResult> runner(
      String script, {
      required Duration timeout,
      required int maxOutputBytes,
    }) async {
      scripts.add(script);
      final marker = RegExp("m='([^']+)'").firstMatch(script)!.group(1);
      RemoteCommandResult finish(String output) =>
          RemoteCommandResult(exitCode: 0, stdout: '$output\n$marker 0\n');
      if (script.contains('command -v')) return finish('4242');
      if (script.contains('unzip -Z1')) {
        return finish('../../.ssh/authorized_keys');
      }
      if (script.contains('unzip -Z ')) {
        return finish(
          '-rw-r--r--  3.0 unx       10 tx defN 26-Oct-01 12:00 '
          '../../.ssh/authorized_keys',
        );
      }
      return finish('');
    }

    final sftp = _HostSftp(files: {'$_home/evil.zip': 10});
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), runner: runner),
    );

    await tester.longPress(find.text('evil.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Extract here'));
    await tester.pumpAndSettle();

    expect(
      find.text('The archive has entries that would land outside this folder.'),
      findsOneWidget,
    );
    expect(scripts.where((script) => script.contains('unzip -qq')), isEmpty);
    expect(sftp.directories, {_home});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ios sharing gets one unique file per selection', (tester) async {
    final temp = Directory.systemTemp.createTempSync('sftp-share-test-');
    addTearDown(() => temp.deleteSync(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    const share = MethodChannel('dev.fluttercommunity.plus/share');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(pathProvider, (_) async => temp.path);
    final shared = <String>[];
    messenger.setMockMethodCallHandler(share, (call) async {
      final arguments = call.arguments as Map<Object?, Object?>;
      shared.addAll((arguments['paths']! as List<Object?>).cast<String>());
      return 'dev.fluttercommunity.plus/share/success';
    });
    addTearDown(() {
      messenger
        ..setMockMethodCallHandler(pathProvider, null)
        ..setMockMethodCallHandler(share, null);
    });
    final sftp = _HostSftp(
      files: {'$_home/README.md': 1, '$_home/docs/README.md': 2},
      directories: {'$_home/docs'},
    );
    final transfers = _TransferService();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      platform: TargetPlatform.iOS,
    );

    await _selectFiles(tester, ['README.md']);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('README.md'));
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(_barAction('Download'));
      for (var i = 0; i < 200 && shared.isEmpty; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();

    expect(shared, hasLength(2));
    final names = shared.map(p.basename).toSet();
    expect(names, {'README.md', 'README (2).md'});
    final contents = await tester.runAsync(
      () => Future.wait(shared.map((file) => File(file).readAsString())),
    );
    expect(contents!.toSet(), {'$_home/README.md', '$_home/docs/README.md'});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'android multi-file download saves to chosen SAF folder instead of sharing',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('sftp-android-saf-');
      addTearDown(() => temp.deleteSync(recursive: true));
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      const share = MethodChannel('dev.fluttercommunity.plus/share');
      const safExport = MethodChannel('xyz.depollsoft.monkeyssh/saf_export');
      final treeUri = Uri.parse(
        'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
      );
      final picker = _Picker()..directoryUri = treeUri;
      _usePicker(picker);
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(pathProvider, (_) async => temp.path);
      final shareCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(share, (call) async {
        shareCalls.add(call);
        return 'dev.fluttercommunity.plus/share/success';
      });
      String? exportedTreeUri;
      final exportedFiles = <(String name, String content)>[];
      messenger.setMockMethodCallHandler(safExport, (call) async {
        expect(call.method, 'copyFilesToTree');
        final arguments = call.arguments as Map<Object?, Object?>;
        exportedTreeUri = arguments['treeUri'] as String?;
        for (final entry in arguments['files']! as List<Object?>) {
          final map = entry! as Map<Object?, Object?>;
          final sourcePath = map['sourcePath']! as String;
          final fileName = map['fileName']! as String;
          exportedFiles.add((fileName, File(sourcePath).readAsStringSync()));
        }
        return [
          for (var i = 0; i < exportedFiles.length; i++) {'saved': true},
        ];
      });
      addTearDown(() {
        messenger
          ..setMockMethodCallHandler(pathProvider, null)
          ..setMockMethodCallHandler(share, null)
          ..setMockMethodCallHandler(safExport, null);
      });
      final sftp = _HostSftp(
        files: {'$_home/README.md': 1, '$_home/docs/README.md': 2},
        directories: {'$_home/docs'},
      );
      final transfers = _TransferService();
      await _pumpBrowser(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      );

      await _selectFiles(tester, ['README.md']);
      await tester.tap(find.text('docs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('README.md'));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(_barAction('Download'));
        for (var i = 0; i < 200 && exportedFiles.isEmpty; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(shareCalls, isEmpty);
      expect(exportedTreeUri, treeUri.toString());
      expect(exportedFiles.map((entry) => entry.$1).toSet(), {
        'README.md',
        'README (2).md',
      });
      expect(exportedFiles.map((entry) => entry.$2).toSet(), {
        '$_home/README.md',
        '$_home/docs/README.md',
      });
      expect(find.text('Downloaded 2 files'), findsOneWidget);
      // Staging folder is cleaned up once files are written into SAF.
      await _waitForCleanup(tester, temp);
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'android multi-file download cancel skips SAF export and cleans up staging',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('sftp-android-cancel-');
      addTearDown(() => temp.deleteSync(recursive: true));
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      const safExport = MethodChannel('xyz.depollsoft.monkeyssh/saf_export');
      final picker = _Picker(); // directoryUri == null => cancelled
      _usePicker(picker);
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(pathProvider, (_) async => temp.path);
      var safExportCalled = false;
      messenger.setMockMethodCallHandler(safExport, (_) async {
        safExportCalled = true;
        return null;
      });
      addTearDown(() {
        messenger
          ..setMockMethodCallHandler(pathProvider, null)
          ..setMockMethodCallHandler(safExport, null);
      });
      final sftp = _HostSftp(files: {'$_home/a.txt': 1, '$_home/b.txt': 2});
      final transfers = _TransferService();
      await _pumpBrowser(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      );

      await _selectFiles(tester, ['a.txt', 'b.txt']);
      await tester.runAsync(() async {
        await tester.tap(_barAction('Download'));
        for (var i = 0; i < 200; i++) {
          await tester.pump();
          if (temp.listSync().isEmpty && i > 5) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(safExportCalled, isFalse);
      expect(find.text('Downloaded 2 files'), findsNothing);
      expect(
        find.text('Could not save the downloaded files. Try again.'),
        findsNothing,
      );
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('android multi-file download reports SAF export failure', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('sftp-android-fail-');
    addTearDown(() => temp.deleteSync(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    const safExport = MethodChannel('xyz.depollsoft.monkeyssh/saf_export');
    final picker = _Picker()
      ..directoryUri = Uri.parse(
        'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
      );
    _usePicker(picker);
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(pathProvider, (_) async => temp.path)
      ..setMockMethodCallHandler(safExport, (_) async {
        throw PlatformException(code: 'permission_denied');
      });
    addTearDown(() {
      messenger
        ..setMockMethodCallHandler(pathProvider, null)
        ..setMockMethodCallHandler(safExport, null);
    });
    final sftp = _HostSftp(files: {'$_home/a.txt': 1, '$_home/b.txt': 2});
    final transfers = _TransferService();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _selectFiles(tester, ['a.txt', 'b.txt']);
    await tester.runAsync(() async {
      await tester.tap(_barAction('Download'));
      for (var i = 0; i < 200; i++) {
        await tester.pump();
        // The message shows before the staged files are gone.
        if (temp.listSync().isEmpty &&
            find
                .text('Could not save the downloaded files. Try again.')
                .evaluate()
                .isNotEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();

    expect(
      find.text('Could not save the downloaded files. Try again.'),
      findsOneWidget,
    );
    expect(temp.listSync(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'android single-file download streams large files to Files instead of sharing',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('sftp-android-large-');
      addTearDown(() => temp.deleteSync(recursive: true));
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      const share = MethodChannel('dev.fluttercommunity.plus/share');
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(pathProvider, (_) async => temp.path);
      final shareCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(share, (call) async {
        shareCalls.add(call);
        return 'dev.fluttercommunity.plus/share/success';
      });
      addTearDown(() {
        messenger
          ..setMockMethodCallHandler(pathProvider, null)
          ..setMockMethodCallHandler(share, null);
      });
      final picker = _Picker()..supportsStreamSave = true;
      _usePicker(picker);
      const largeSize = maxSftpPreviewBytes + 1;
      final sftp = _HostSftp(files: {'$_home/archive.tar.gz': largeSize});
      final transfers = _LargeDownloadService(largeSize);
      await _pumpBrowser(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      );

      await _selectFiles(tester, ['archive.tar.gz']);
      await tester.runAsync(() async {
        await tester.tap(_barAction('Download'));
        for (var i = 0; i < 200 && picker.streamSavedNames.isEmpty; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(shareCalls, isEmpty);
      expect(picker.savedNames, isEmpty);
      expect(picker.streamSavedNames, ['archive.tar.gz']);
      expect(picker.streamSavedLengths, [largeSize]);
      expect(find.text('Downloaded "archive.tar.gz"'), findsOneWidget);
      await _waitForCleanup(tester, temp);
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'android multi-file download reports partial SAF failures and locks only while saving',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('sftp-android-partial-');
      addTearDown(() => temp.deleteSync(recursive: true));
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      const safExport = MethodChannel('xyz.depollsoft.monkeyssh/saf_export');
      final pickGate = Completer<void>();
      final picker = _Picker()
        ..pickDirectoryGate = pickGate
        ..directoryUri = Uri.parse(
          'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
        );
      _usePicker(picker);
      final safStarted = Completer<void>();
      final safGate = Completer<void>();
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(pathProvider, (_) async => temp.path)
        ..setMockMethodCallHandler(safExport, (call) async {
          if (!safStarted.isCompleted) safStarted.complete();
          await safGate.future;
          return [
            {'saved': true},
            {'saved': false, 'errorCode': 'write_failed'},
          ];
        });
      addTearDown(() {
        messenger
          ..setMockMethodCallHandler(pathProvider, null)
          ..setMockMethodCallHandler(safExport, null);
      });
      final sftp = _HostSftp(
        files: {'$_home/README.md': 1, '$_home/docs/README.md': 2},
        directories: {'$_home/docs'},
      );
      final transfers = _TransferService();
      await _pumpBrowser(
        tester,
        _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
      );

      await _selectFiles(tester, ['README.md']);
      await tester.tap(find.text('docs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('README.md'));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(_barAction('Download'));
        for (var i = 0; i < 40; i++) {
          await tester.pump();
          if (find.text('downloading').evaluate().isEmpty && i > 2) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });

      // While the system folder picker is open, the non-cancellable Saving
      // lock is not held yet, avoiding a deadlock if Android recreates the
      // activity.
      expect(safStarted.isCompleted, isFalse);
      expect(find.text('saving'), findsNothing);

      await tester.runAsync(() async {
        pickGate.complete();
        for (var i = 0; i < 200 && !safStarted.isCompleted; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await tester.pump();
      });
      expect(safStarted.isCompleted, isTrue);

      // Once the picker returns and SAF copies run, the non-cancellable
      // Saving bar locks the browser until writes finish.
      expect(find.text('saving'), findsOneWidget);
      expect(_barAction('Download'), findsNothing);
      expect(_barAction('Delete'), findsNothing);
      expect(find.text('Cancel'), findsNothing);

      await tester.runAsync(() async {
        safGate.complete();
        for (var i = 0; i < 200; i++) {
          await tester.pump();
          if (find.text('Download results').evaluate().isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(find.text('Download results'), findsOneWidget);
      expect(find.text('demo/README.md'), findsOneWidget);
      expect(find.text('docs/README.md'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Done'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Failed: Could not save it on this device'),
        ),
        findsOneWidget,
      );
      await _waitForCleanup(tester, temp);
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('cancelling after the last chunk keeps the finished file', (
    tester,
  ) async {
    final picker = _Picker()
      ..files = [
        AppPlatformFile(name: 'first.txt', bytes: Uint8List.fromList([1, 2])),
        AppPlatformFile(
          name: 'second.txt',
          bytes: Uint8List.fromList([3, 4, 5]),
        ),
      ];
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final sftp = _HostSftp();
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    expect(transfers.uploads, hasLength(2));
    expect(transfers.uploads, everyElement(startsWith(_staged)));
    expect(sftp.removed, unorderedEquals(transfers.uploads));
    expect(transfers.completedUploads, [transfers.uploads.first]);
    expect(sftp.files.keys, ['$_home/first.txt']);
    expect(find.text('Upload cancelled. Uploaded 1 of 2 files.'), findsOne);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failure followed by a cancel still lists every file', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/b.txt': 2, '$_home/c.txt': 3},
    );
    sftp.failures['$_home/a.txt'] = SftpStatusError(
      SftpStatusCode.permissionDenied,
      'denied',
    );
    // A delete already sent may have succeeded even if the reply was lost.
    final gate = Completer<void>();
    sftp.removeGates['$_home/b.txt'] = gate;
    sftp.failures['$_home/b.txt'] = SftpAbortError('SFTP channel closed');
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt', 'b.txt', 'c.txt']);
    await tester.tap(_barAction('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(find.text('Delete results'), findsOneWidget);
    expect(find.text('Failed: Permission denied'), findsOneWidget);
    expect(
      find.text('Failed: Connection lost. It may be deleted already'),
      findsOneWidget,
    );
    expect(find.text('Skipped: Cancelled'), findsNothing);
    expect(sftp.removed, ['$_home/c.txt']);
    expect(find.text('c.txt'), findsOneWidget);
    expect(find.text('Done'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the filter survives a restart for the same folder', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/notes.txt': 1, '$_home/build.log': 2},
      directories: {'/home', '$_home/src'},
    );
    final store = MemorySftpBrowserViewStore();
    await _pumpBrowser(tester, _container(sftp, store: store));
    await _openFilter(tester);
    await tester.enterText(
      find.byKey(const ValueKey('sftpFilterField')),
      'notes',
    );
    await tester.pumpAndSettle();
    expect(store.filters[1], (directory: _home, query: 'notes'));

    // A fresh provider container stands in for an app restart.
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpBrowser(tester, _container(sftp, store: store));
    expect(find.widgetWithText(TextField, 'notes'), findsOneWidget);
    expect(find.text('build.log'), findsNothing);

    // Opening another folder clears it for good.
    await tester.tap(find.text('home'));
    await tester.pumpAndSettle();
    expect(store.filters, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('file actions that change things wait for a running batch', (
    tester,
  ) async {
    final picker = _Picker()
      ..files = [
        AppPlatformFile(
          name: 'upload.txt',
          bytes: Uint8List.fromList([1, 2, 3, 4]),
        ),
      ];
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final sftp = _HostSftp(files: {'$_home/notes.txt': 1});
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.longPress(find.text('notes.txt'));
    await tester.pumpAndSettle();

    for (final label in ['Edit', 'Download', 'Rename', 'Delete']) {
      final tile = tester.widget<ListTile>(
        find.ancestor(of: find.text(label), matching: find.byType(ListTile)),
      );
      expect(tile.enabled, isFalse, reason: label);
    }
    expect(find.text('Select'), findsNothing);
    final info = tester.widget<ListTile>(
      find.ancestor(of: find.text('Info'), matching: find.byType(ListTile)),
    );
    expect(info.enabled, isTrue);

    await tester.tap(find.text('Info'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a slow saved-filter read never undoes a clear', (tester) async {
    final sftp = _HostSftp(
      files: {'$_home/notes.txt': 1, '$_home/build.log': 2},
    );
    final store = MemorySftpBrowserViewStore()
      ..filters[1] = (directory: _home, query: 'notes')
      ..filterReadGate = Completer<void>();
    await _pumpBrowser(tester, _container(sftp, store: store));

    await _openFilter(tester);
    final field = find.byKey(const ValueKey('sftpFilterField'));
    await tester.enterText(field, 'log');
    await tester.pump();
    await tester.enterText(field, '');
    await tester.pump();
    store.filterReadGate!.complete();
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('build.log'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing an empty bar cancels pending filter restoration', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/notes.txt': 1, '$_home/build.log': 2},
    );
    final store = MemorySftpBrowserViewStore()
      ..filters[1] = (directory: _home, query: 'notes')
      ..filterReadGate = Completer<void>();
    await _pumpBrowser(tester, _container(sftp, store: store));
    await _openFilter(tester);
    await tester.tap(findTooltip('Hide filter bar'));
    await tester.pump();
    store.filterReadGate!.complete();
    await tester.pumpAndSettle();

    expect(find.byType(SftpBrowserToolbar), findsNothing);
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('build.log'), findsOneWidget);
    expect(store.filters, isEmpty);
  });

  testWidgets('a filter saved for another folder waits for that folder', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/src/main.dart': 1, '$_home/src/notes.md': 2},
      directories: {'$_home/src'},
    );
    final store = MemorySftpBrowserViewStore()
      ..filters[1] = (directory: '$_home/src', query: 'main');
    await _pumpBrowser(tester, _container(sftp, store: store));

    // Opening at the start folder keeps it.
    expect(store.filters[1], (directory: '$_home/src', query: 'main'));

    await tester.tap(find.text('src'));
    await tester.pumpAndSettle();
    expect(find.text('main.dart'), findsOneWidget);
    expect(find.text('notes.md'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a move with only skips still lists what happened', (
    tester,
  ) async {
    final sftp = _HostSftp(files: {'$_home/a.txt': 1});
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt']);
    await tester.tap(_barAction('Move'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await tester.pumpAndSettle();

    expect(find.text('Move results'), findsOneWidget);
    expect(find.text('Skipped: Already in this folder'), findsOneWidget);
    expect(find.textContaining('failed'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an empty folder scrolls above a bottom panel', (tester) async {
    tester.view
      ..physicalSize = const Size(390, 560)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1},
      directories: {'$_home/empty'},
    );
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt']);
    await tester.tap(_barAction('Move'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('empty'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('empty directory'), findsOneWidget);
    await tester.drag(find.text('empty directory'), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(find.text('New folder'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cancelling a replacement finishes that file, then stops', (
    tester,
  ) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(
            name: 'notes.txt',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
          ),
          AppPlatformFile(
            name: 'second.txt',
            bytes: Uint8List.fromList([5, 6, 7]),
          ),
        ],
    );
    final sftp = _HostSftp(files: {'$_home/notes.txt': 9});
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    expect(find.text('cancelling after this file'), findsOneWidget);
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    // Opening the file already dropped its old contents, so the new ones
    // are written in full rather than cut short.
    expect(transfers.completedUploads, ['$_home/notes.txt']);
    expect(
      transfers.uploads,
      unorderedEquals(['$_home/notes.txt', startsWith(_staged)]),
    );
    expect(sftp.removed, [startsWith(_staged)]);
    expect(sftp.files.keys, ['$_home/notes.txt']);
    expect(find.text('Upload cancelled. Uploaded 1 of 2 files.'), findsOne);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cancel during the existence check uploads nothing', (
    tester,
  ) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(name: 'new.txt', bytes: Uint8List.fromList([1])),
        ],
    );
    final sftp = _HostSftp();
    final gate = Completer<void>();
    sftp.statGates['$_home/new.txt'] = gate;
    final transfers = _TransferService();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(transfers.uploads, isEmpty);
    expect(sftp.files, isNot(contains('$_home/new.txt')));
    expect(find.text('Upload cancelled'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a write error after Cancel still removes the new file', (
    tester,
  ) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(
            name: 'first.txt',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
          ),
        ],
    );
    final sftp = _HostSftp();
    final transfers = _TransferService()
      ..uploadGate = Completer<void>()
      ..failAfterGate = SftpStatusError(SftpStatusCode.failure, 'write');
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    expect(sftp.removed, ['$_home/first.txt']);
    expect(find.text('Upload cancelled'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a replacement that fails after Cancel reports the failure', (
    tester,
  ) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(
            name: 'notes.txt',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
          ),
        ],
    );
    final sftp = _HostSftp(files: {'$_home/notes.txt': 9});
    final transfers = _TransferService()
      ..uploadGate = Completer<void>()
      ..failAfterGate = SftpStatusError(SftpStatusCode.failure, 'write');
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump();
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    // The failure to publish is reported even after Cancel.
    expect(sftp.removed, isEmpty);
    expect(find.text('Upload cancelled'), findsNothing);
    expect(
      find.text('Upload failed. Check the connection and try again.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('leaving the browser cancels its running batch', (tester) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(
            name: 'first.txt',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
          ),
        ],
    );
    final sftp = _HostSftp();
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();

    expect(transfers.completedUploads, isEmpty);
    expect(sftp.removed, ['$_home/first.txt']);
  });

  testWidgets('Back and Close wait for a running batch', (tester) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(name: 'up.txt', bytes: Uint8List.fromList([1, 2])),
        ],
    );
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowserRoute(
      tester,
      _container(
        _HostSftp(),
        store: MemorySftpBrowserViewStore(),
        files: transfers,
      ),
      showCloseButton: true,
    );

    await _tapUploadFiles(tester);
    await _systemBack(tester);
    expect(find.byType(SftpScreen), findsOneWidget);
    expect(
      find.text('Still uploading. Tap Cancel or wait for it to finish.'),
      findsOneWidget,
    );
    await tester.tap(findTooltip('Close file browser'));
    await tester.pumpAndSettle();
    expect(find.byType(SftpScreen), findsOneWidget);

    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    expect(transfers.completedUploads, ['$_home/up.txt']);
    await _systemBack(tester);
    expect(find.byType(SftpScreen), findsNothing);
    expect(find.text('home page'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back opens the previous folder and keeps the selection', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/docs/c.txt': 3},
      directories: {'$_home/docs'},
    );
    await _pumpBrowserRoute(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt']);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('c.txt'));
    await tester.pump();
    expect(find.text('2 files selected'), findsOneWidget);

    await _systemBack(tester);
    expect(find.text('a.txt'), findsOneWidget);
    expect(find.text('2 files selected'), findsOneWidget);

    // At the first folder Back ends selection, and only then leaves.
    await _systemBack(tester);
    expect(find.text('2 files selected'), findsNothing);
    expect(find.byType(SftpScreen), findsOneWidget);
    await _systemBack(tester);
    expect(find.text('home page'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back while moving opens the previous folder', (tester) async {
    final sftp = _HostSftp(
      files: {'$_home/src/a.txt': 1, '$_home/src/b.txt': 2},
      directories: {'$_home/src'},
    );
    await _pumpBrowserRoute(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await tester.tap(find.text('src'));
    await tester.pumpAndSettle();
    await _selectFiles(tester, ['a.txt', 'b.txt']);
    await tester.tap(_barAction('Move'));
    await tester.pumpAndSettle();

    await _systemBack(tester);
    // The bar names what is being moved; the rows are in another folder.
    expect(find.text('move 2 files'), findsOneWidget);
    expect(find.text('a.txt, b.txt'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await tester.pumpAndSettle();

    expect(sftp.renamed, [
      ('$_home/src/a.txt', '$_home/a.txt'),
      ('$_home/src/b.txt', '$_home/b.txt'),
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('one selected file downloads under the batch lock', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('sftp-one-test-');
    addTearDown(() => temp.deleteSync(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => temp.path,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final picker = _Picker();
    _usePicker(picker);
    final sftp = _HostSftp(files: {'$_home/a.txt': 1, '$_home/b.txt': 2});
    final transfers = _TransferService()..downloadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _selectFiles(tester, ['a.txt']);
    await tester.runAsync(() async {
      await tester.tap(_barAction('Download'));
      for (var i = 0; i < 200; i++) {
        await tester.pump();
        if (find.text('downloading').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    // A second tap cannot start another transfer, nor Move or Delete run
    // while it lasts.
    expect(find.text('downloading'), findsOneWidget);
    expect(_barAction('Download'), findsNothing);
    expect(_barAction('Delete'), findsNothing);

    await tester.runAsync(() async {
      transfers.downloadGate!.complete();
      for (var i = 0; i < 200 && picker.savedNames.isEmpty; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(picker.savedNames, ['a.txt']);
    expect(find.text('Downloaded "a.txt"'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('deleting from several folders says so', (tester) async {
    final sftp = _HostSftp(
      files: {'$_home/a.txt': 1, '$_home/docs/b.txt': 2},
      directories: {'$_home/docs'},
    );
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore()),
    );

    await _selectFiles(tester, ['a.txt']);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pump();
    await tester.tap(_barAction('Delete'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Delete 2 selected files from 2 folders? This cannot be undone.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(sftp.removed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('tapping a text file waits for a running batch', (tester) async {
    _usePicker(
      _Picker()
        ..files = [
          AppPlatformFile(name: 'up.txt', bytes: Uint8List.fromList([1, 2])),
        ],
    );
    final sftp = _HostSftp(files: {'$_home/notes.txt': 1});
    final transfers = _TransferService()..uploadGate = Completer<void>();
    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), files: transfers),
    );

    await _tapUploadFiles(tester);
    await tester.tap(find.text('notes.txt'));
    await tester.pumpAndSettle();

    expect(
      find.text('Files open for editing once uploading finishes.'),
      findsOneWidget,
    );
    transfers.uploadGate!.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an extraction marks its result only in the archive folder', (
    tester,
  ) async {
    final sftp = _HostSftp(
      files: {'$_home/site.zip': 10},
      directories: {'$_home/docs', '$_home/docs/site'},
    );
    final extracting = Completer<void>();
    Future<RemoteCommandResult> runner(
      String script, {
      required Duration timeout,
      required int maxOutputBytes,
    }) async {
      final marker = RegExp("m='([^']+)'").firstMatch(script)!.group(1);
      final scratch = RegExp(r'\.monkeyssh-extract-[0-9a-f]+')
          .firstMatch(script)!
          .group(0);
      RemoteCommandResult finish(String output) =>
          RemoteCommandResult(exitCode: 0, stdout: '$output\n$marker 0\n');
      if (script.contains('command -v')) return finish('4242');
      if (script.contains('unzip -Z1')) {
        return finish('site/\nsite/index.html');
      }
      if (script.contains('unzip -Z ')) {
        return finish(
          'drwxr-xr-x  3.0 unx        0 bx stor 26-Oct-01 12:00 site/\n'
          '-rw-r--r--  3.0 unx       10 tx defN 26-Oct-01 12:00 '
          'site/index.html',
        );
      }
      if (script.contains('unzip -qq')) {
        await extracting.future;
        sftp.directories.addAll({
          '$_home/$scratch/out',
          '$_home/$scratch/out/site',
        });
      }
      return finish('');
    }

    await _pumpBrowser(
      tester,
      _container(sftp, store: MemorySftpBrowserViewStore(), runner: runner),
    );
    await tester.longPress(find.text('site.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Extract here'));
    // The extraction's bar animates until it ends, so frames are pumped by
    // hand while it runs.
    await tester.pump(const Duration(milliseconds: 500));

    // While it runs, open a folder holding the same name and filter it out.
    await tester.tap(find.text('docs'));
    await tester.pump(const Duration(milliseconds: 500));
    await _openFilter(tester);
    await tester.enterText(
      find.byKey(const ValueKey('sftpFilterField')),
      'zzz',
    );
    await tester.pump(const Duration(milliseconds: 500));
    extracting.complete();
    await tester.pumpAndSettle();

    expect(find.text('Extracted into "site"'), findsOneWidget);
    expect(find.text('site'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
