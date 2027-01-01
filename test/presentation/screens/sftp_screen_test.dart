import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart'
    show SftpFStatPacket, SftpLStatPacket;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/incoming_share_bridge.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/models/incoming_share.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/remote_html_preview.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_viewer_screen.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/widgets/incoming_share.dart';
import 'package:monkeyssh/presentation/widgets/zoomable_image_viewer.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/mocks.dart';
import '../../helpers/one_by_one_sftp_server.dart';
import '../../helpers/preview_webview.dart';
import '../../helpers/sftp_folder_server.dart';
import '../../helpers/slow_sftp_server.dart';
import '../../helpers/test_fixtures.dart';
import '../../helpers/tooltip_finder.dart';
import '../../support/fake_acp_session_manager.dart';

final _onePixelPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/luzp0wAAAABJRU5ErkJggg==',
);

Future<void> _completeSftpClose(Invocation _) async {}

class _LinkLauncher extends UrlLauncherPlatform {
  final opened = <String>[];
  PreferredLaunchMode? mode;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    mode = options.mode;
    opened.add(url);
    return true;
  }
}

class _UnlockedForShare extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;
}

class _MockSftpClient extends Mock implements SftpClient {
  _MockSftpClient() {
    when(close).thenAnswer(_completeSftpClose);
    // Paths are missing unless a test says otherwise.
    when(() => stat(any(), followLink: any(named: 'followLink'))).thenAnswer(
      (_) => Future<SftpFileAttrs>.error(
        SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
      ),
    );
  }
}

class _ControlledDownloadService extends RemoteFileService {
  final started = Completer<void>();
  final completion = Completer<void>();
  RemoteFileDownloadCancelToken? cancelToken;

  @override
  Future<void> downloadFile({
    required SftpClient sftp,
    required String remotePath,
    required String localPath,
    FutureOr<void> Function(int downloadedBytes)? onProgress,
    int? maxBytes,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    this.cancelToken = cancelToken;
    File(localPath).writeAsBytesSync([1, 2, 3]);
    started.complete();
    await completion.future;
  }
}

class _PopObserver extends NavigatorObserver {
  int pops = 0;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pops++;
  }
}

class _SftpFilePicker extends FilePickerPlatform {
  List<PlatformFile> files = [];
  Uri? saveDestination;
  Uint8List? savedBytes;
  Uint8List? streamSavedBytes;
  int streamSaveChunkCount = 0;
  String? savedFileName;
  String? savedMimeType;
  bool supportsStreamSave = false;
  bool failSave = false;
  Completer<void>? streamOpenGate;
  Exception? pickError;
  Exception? saveError;

  @override
  bool get supportsSaveFileFromStream => supportsStreamSave;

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
  }) async {
    if (pickError != null) {
      throw pickError!;
    }
    return files;
  }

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
    savedFileName = fileName;
    savedMimeType = mimeType;
    savedBytes = bytes;
    if (saveError != null) {
      throw saveError!;
    }
    if (failSave) {
      throw const FileSystemException('provider rejected save');
    }
    if (saveDestination?.scheme == 'file') {
      await File.fromUri(saveDestination!).writeAsBytes(bytes);
    }
    return saveDestination;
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
    savedFileName = fileName;
    savedMimeType = mimeType;
    if (saveError != null) {
      throw saveError!;
    }
    if (failSave) {
      throw const FileSystemException('provider rejected save');
    }
    await streamOpenGate?.future;
    if (saveDestination == null) {
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in data) {
      streamSaveChunkCount++;
      builder.add(chunk);
    }
    final collected = builder.takeBytes();
    streamSavedBytes = collected;
    if (saveDestination?.scheme == 'file') {
      await File.fromUri(saveDestination!).writeAsBytes(collected);
    }
    return saveDestination;
  }
}

SshSession _sftpSession(SSHClient client) => SshSession(
  connectionId: 7,
  hostId: 1,
  client: client,
  config: const SshConnectionConfig(
    hostname: 'demo.example.com',
    port: 22,
    username: 'demo',
  ),
);

const _aMoment = Duration(seconds: 1);
const _couldNotCreateFolder =
    'Could not create folder. Check permissions and try again.';

/// Creates a folder through the dialog, up to the button that sends it.
Future<void> _createFolder(WidgetTester tester) async {
  await tester.tap(findTooltip('Add to folder'));
  await tester.pumpAndSettle();
  // An empty folder offers it as well, behind the sheet.
  await tester.tap(find.text('New folder').last);
  await tester.pumpAndSettle();
  await tester.enterText(_dialogTextField, 'new-folder');
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(FilledButton, 'Create'));
  await tester.pumpAndSettle();
}

class _ReconnectingSessions extends TestActiveSessionsNotifier {
  _ReconnectingSessions(SshSession first) : super(sessions: [first]);
  SshSession? replacement;
  bool lost = false;

  @override
  SshSession? getSession(int connectionId) {
    if (connectionId == replacement?.connectionId) return replacement;
    return lost ? null : super.getSession(connectionId);
  }

  void drop() {
    lost = true;
    state = {};
  }

  void reconnected(SshSession next) {
    replacement = next;
    state = {next.connectionId: SshConnectionState.connected};
  }
}

Widget _buildSftpTestApp({
  required SshSession session,
  required Widget child,
  RemoteFileService? remoteFileService,
  MonetizationService? monetizationService,
  NavigatorObserver? observer,
  bool receiveShares = false,
  TestActiveSessionsNotifier? active,
  List<Override> overrides = const [],
}) => ProviderScope(
  overrides: [
    ...overrides,
    sftpBrowserViewStoreProvider.overrideWithValue(
      MemorySftpBrowserViewStore(),
    ),
    if (remoteFileService != null)
      remoteFileServiceProvider.overrideWithValue(remoteFileService),
    activeSessionsProvider.overrideWith(
      () => active ?? TestActiveSessionsNotifier(sessions: [session]),
    ),
    monetizationServiceProvider.overrideWithValue(
      monetizationService ??
          createMockMonetizationService(state: proMonetizationState),
    ),
    monetizationStateProvider.overrideWith(
      (ref) => Stream.value(proMonetizationState),
    ),
  ],
  child: MaterialApp(
    navigatorKey: receiveShares ? appNavigatorKey : null,
    builder: receiveShares
        ? (_, child) => IncomingShareBridge(child: child!)
        : null,
    home: child,
    navigatorObservers: [?observer],
  ),
);

/// The text field inside an open dialog, not the browser's filter field.
final _dialogTextField = find.descendant(
  of: find.byType(AlertDialog),
  matching: find.byType(TextField),
);

SftpFileAttrs _fileAttrs({int? size}) =>
    SftpFileAttrs(size: size, mode: const SftpFileMode.value(1 << 15));

SftpName _fileEntry(String name, {int? size}) => SftpName(
  filename: name,
  longname: name,
  attr: _fileAttrs(size: size),
);

class _SftpSelectionHost extends StatefulWidget {
  const _SftpSelectionHost({
    required this.hostId,
    required this.connectionId,
    required this.constraints,
  });

  final int hostId;
  final int connectionId;
  final RemoteFilePickerConstraints constraints;

  @override
  State<_SftpSelectionHost> createState() => _SftpSelectionHostState();
}

class _SftpSelectionHostState extends State<_SftpSelectionHost> {
  Object? _result = _pendingResult;
  bool _pickerOpen = true;

  @override
  Widget build(BuildContext context) => Navigator(
    pages: [
      MaterialPage<void>(
        key: const ValueKey<String>('selection-base'),
        child: Scaffold(
          body: Center(
            child: Text(switch (_result) {
              _PendingSelectionResult() => 'pending',
              null => 'cancelled',
              final List<RemoteFileSelection> files =>
                files.map((file) => file.remotePath).join('|'),
              final Object other => other.toString(),
            }),
          ),
        ),
      ),
      if (_pickerOpen)
        MaterialPage<void>(
          key: const ValueKey<String>('selection-picker'),
          child: SftpScreen(
            hostId: widget.hostId,
            connectionId: widget.connectionId,
            selectionConstraints: widget.constraints,
            showCloseButton: true,
          ),
        ),
    ],
    // ignore: deprecated_member_use
    onPopPage: (route, result) {
      if (!route.didPop(result)) {
        return false;
      }
      setState(() {
        _pickerOpen = false;
        _result = result;
      });
      return true;
    },
  );
}

class _PublicSftpSelectionHost extends StatefulWidget {
  const _PublicSftpSelectionHost({
    required this.hostId,
    required this.connectionId,
    required this.startDirectory,
  });

  final int hostId;
  final int connectionId;
  final String startDirectory;

  @override
  State<_PublicSftpSelectionHost> createState() =>
      _PublicSftpSelectionHostState();
}

class _PublicSftpSelectionHostState extends State<_PublicSftpSelectionHost> {
  List<RemoteFileSelection>? _result;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Column(
      children: [
        const TextField(key: ValueKey('picker-source-field'), autofocus: true),
        FilledButton(
          onPressed: () async {
            final result = await showRemoteFilePicker(
              context: context,
              hostId: widget.hostId,
              connectionId: widget.connectionId,
              startDirectory: widget.startDirectory,
              constraints: const RemoteFilePickerConstraints(
                allowMultiple: true,
              ),
            );
            if (mounted) {
              setState(() => _result = result);
            }
          },
          child: const Text('Open remote picker'),
        ),
        Text(
          _result?.map((file) => file.remotePath).join('|') ?? 'no selection',
        ),
      ],
    ),
  );
}

class _PendingSelectionResult {
  const _PendingSelectionResult();
}

const _pendingResult = _PendingSelectionResult();

/// A 2x2 PNG that decodes, unlike [_onePixelPngBytes], whose zlib checksum
/// is wrong.
final _decodablePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=',
);

const _markdownReadme = '''
# Project

Read [the guide](docs/guide.md), browse [the docs folder](docs/), see
[the screenshot](docs/shot.png), or try [a missing page](missing.md).

Also [the rooted guide](/docs/guide.md).
''';

SftpFileAttrs _directoryAttrs() =>
    SftpFileAttrs(mode: const SftpFileMode.value(1 << 14));

SftpName _linkEntry(String name) => SftpName(
  filename: name,
  longname: name,
  attr: SftpFileAttrs(mode: const SftpFileMode.value((1 << 15) + (1 << 13))),
);

SftpName _directoryEntry(String name) =>
    SftpName(filename: name, longname: name, attr: _directoryAttrs());

/// A host whose home holds `README.md`, `notes.txt` and a `docs` folder.
class _MarkdownHost {
  _MarkdownHost(this.sftp);

  final _MockSftpClient sftp;

  /// Paths opened for reading, in order.
  final opened = <String>[];

  void file(String path, List<int> bytes) {
    final data = Uint8List.fromList(bytes);
    final remote = MockSftpFile();
    when(() => sftp.open(path)).thenAnswer((_) async {
      opened.add(path);
      return remote;
    });
    when(
      () => remote.readBytes(
        length: any(named: 'length'),
        offset: any(named: 'offset'),
      ),
    ).thenAnswer((call) async {
      final offset = call.namedArguments[#offset] as int? ?? 0;
      final length = call.namedArguments[#length] as int? ?? data.length;
      return Uint8List.fromList(data.skip(offset).take(length).toList());
    });
    when(
      () => remote.read(
        length: any(named: 'length'),
        maxPendingRequests: any(named: 'maxPendingRequests'),
      ),
    ).thenAnswer((_) => Stream.value(data));
    when(remote.stat).thenAnswer((_) async => _fileAttrs(size: data.length));
    when(remote.close).thenAnswer((_) async {});
    when(() => sftp.stat(path))
        .thenAnswer((_) async => _fileAttrs(size: data.length));
  }

  void directory(String path, List<SftpName> entries) {
    when(() => sftp.stat(path)).thenAnswer((_) async => _directoryAttrs());
    when(() => sftp.listdir(path)).thenAnswer((_) async => entries);
  }
}

Future<_MarkdownHost> _pumpMarkdownBrowser(
  WidgetTester tester, {
  String readme = _markdownReadme,
  FakeAcpSessionManager? shareManager,
  int extraFiles = 0,
  bool includeHtml = false,
  String html = '<p>Hello</p>',
  int? htmlListingSize,
  bool previewHtmlByDefault = false,
  bool openInEditor = false,
  String? initialPath,
}) async {
  final sshClient = ClosableMockSshClient();
  final host = _MarkdownHost(_MockSftpClient());
  final session = _sftpSession(sshClient);
  addTearDown(session.close);
  // The editor reads the host's font and theme settings.
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  if (previewHtmlByDefault) {
    await SettingsService(db)
        .setBool(SettingKeys.sftpPreviewHtmlByDefault, value: true);
  }
  when(sshClient.sftp).thenAnswer((_) async => host.sftp);
  when(() => host.sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
  final readmeBytes = utf8.encode(readme);
  final htmlBytes = utf8.encode(html);
  host
    ..directory('/home/demo', [
      _directoryEntry('docs'),
      _fileEntry('README.md', size: readmeBytes.length),
      if (includeHtml)
        _fileEntry('index.html', size: htmlListingSize ?? htmlBytes.length),
      _fileEntry('notes.txt', size: 5),
      for (var i = 0; i < extraFiles; i++)
        _fileEntry('z${i.toString().padLeft(2, '0')}.txt'),
    ])
    ..file('/home/demo/README.md', readmeBytes)
    ..file('/home/demo/index.html', htmlBytes)
    ..file('/home/demo/notes.txt', utf8.encode('notes'))
    ..directory('/home/demo/docs', [
      _fileEntry('guide.md', size: 30),
      _fileEntry('shot.png', size: _decodablePngBytes.length),
    ])
    ..file(
      '/home/demo/docs/guide.md',
      utf8.encode('# Guide\n\nSet it up, then [browse this folder](./).\n'),
    )
    ..file('/home/demo/docs/shot.png', _decodablePngBytes);

  await tester.pumpWidget(
    _buildSftpTestApp(
      session: session,
      receiveShares: shareManager != null,
      overrides: [
        databaseProvider.overrideWithValue(db),
        if (shareManager != null) ...[
          authStateProvider.overrideWith(_UnlockedForShare.new),
          acpSessionManagerProvider.overrideWithValue(shareManager),
          allHostsProvider.overrideWith(
            (_) => Stream.value([
              testHost(
                label: 'Build Mac',
                username: 'demo',
                hostname: 'demo.example.com',
              ),
            ]),
          ),
        ],
      ],
      child: SftpScreen(
        hostId: 1,
        connectionId: 7,
        initialPath: initialPath,
        openInEditor: openInEditor,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return host;
}

/// A host on which only the user can write, as the private folder of a share
/// needs it.
class _ShareHost extends InMemorySftpClient {
  _ShareHost() {
    directories.add('/home');
  }

  Iterable<String> get stagingFolders =>
      directories.where((path) => path.contains('.monkeyssh-save-'));

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async =>
      directories.contains(path)
      ? SftpFileAttrs(
          mode: SftpFileMode.value(
            stagingFolders.contains(path) ? 0x41C0 : 0x41ED,
          ),
          userID: 1000,
        )
      : super.stat(path, followLink: followLink);
}

/// Starts to share a file of [size] bytes with [host], with a channel for the
/// file that carries 1 KB a second.
Future<({SlowSftpServer server, int Function() finished})> _shareSlowly(
  WidgetTester tester,
  _ShareHost host, {
  required int size,
}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final disk = DistantSftpClient(host);
  final browser = SlowSftpServer(disk, bytesPerSecond: 1024 * 1024);
  final server = SlowSftpServer(disk, bytesPerSecond: 1024);
  final ssh = ClosableMockSshClient();
  final session = _sftpSession(ssh);
  addTearDown(session.close);
  final channels = [browser.client, server.client];
  when(ssh.sftp).thenAnswer((_) async => channels.removeAt(0));
  var finished = 0;
  await tester.pumpWidget(
    _buildSftpTestApp(
      session: session,
      overrides: [authStateProvider.overrideWith(_UnlockedForShare.new)],
      child: IncomingShareScope(
        item: IncomingShare.decode({
          'name': 'shot.png',
          'bytes': Uint8List(size),
        }),
        destination: const ShareDestination.host(1, upload: true),
        chooseAgain: () {},
        finish: () {
          finished++;
          return true;
        },
        child: const SftpScreen(hostId: 1, connectionId: 7),
      ),
    ),
  );
  await _settleSlowly(tester);
  await tester.tap(find.text('Upload here'));
  await _settleSlowly(tester);
  await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
  return (server: server, finished: () => finished);
}

/// Two seconds in small steps. A progress indicator never settles.
Future<void> _settleSlowly(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Goes on until nothing has come from [server] for [silence]. What it sent
/// before can still be on its way.
Future<void> _untilSilent(
  WidgetTester tester,
  SlowSftpServer server,
  Duration silence,
) async {
  while (clock.now().difference(server.lastReply!) < silence) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Lets a failed write end. That waits for a stream to be cancelled, which
/// takes a turn of the real event loop.
Future<void> _endFailedWrite(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump(const Duration(seconds: 2));
  await tester.pump();
}

/// Opens a browser on [host], over a link that carries 64 KB a second.
Future<SlowSftpServer> _pumpSlowMarkdownBrowser(
  WidgetTester tester,
  InMemorySftpClient host, {
  bool edit = false,
}) async {
  final server = SlowSftpServer(
    DistantSftpClient(host),
    bytesPerSecond: 64 * 1024,
  );
  final ssh = ClosableMockSshClient();
  final session = _sftpSession(ssh);
  addTearDown(session.close);
  when(ssh.sftp).thenAnswer((_) async => server.client);
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  await tester.pumpWidget(
    _buildSftpTestApp(
      session: session,
      overrides: [databaseProvider.overrideWithValue(db)],
      child: const SftpScreen(hostId: 1, connectionId: 7),
    ),
  );
  await _settleSlowly(tester);
  if (edit) {
    await tester.tap(findTooltip('More actions for README.md'));
    await _settleSlowly(tester);
    await tester.tap(find.text('Edit'));
    await _settleSlowly(tester);
    await tester.tap(findTooltip('Preview'));
    await _settleSlowly(tester);
  } else {
    await tester.tap(find.text('README.md'));
    await _settleSlowly(tester);
    expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
  }
  return server;
}

/// A picture that takes up [kilobytes].
List<int> _picture(int kilobytes) => [
  ..._decodablePngBytes,
  ...Uint8List(kilobytes * 1024 - _decodablePngBytes.length),
];

/// Unmounts the browser and lets the database's timers finish.
Future<void> _tearDownMarkdownBrowser(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

Future<void> _openReadme(WidgetTester tester) async {
  await tester.tap(find.text('README.md'));
  await tester.pumpAndSettle();
  expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
}

Future<void> _tapLink(WidgetTester tester, String text) async {
  await tester.tapOnText(find.textRange.ofSubstring(text));
  await tester.pumpAndSettle();
}

Future<_MockSftpClient> _pumpCrashlyticsBrowser(
  WidgetTester tester, {
  List<SftpName>? entries,
  RemoteFileService? remoteFiles,
}) async {
  final ssh = ClosableMockSshClient();
  final sftp = _MockSftpClient();
  final monetization = createMockMonetizationService(
    state: proMonetizationState,
  );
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
  when(() => monetization.currentState).thenReturn(proMonetizationState);
  when(ssh.sftp).thenAnswer((_) async => sftp);
  when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
  when(() => sftp.listdir('/home/demo'))
      .thenAnswer((_) async => entries ?? [_fileEntry('notes.txt')]);
  if (remoteFiles is MockRemoteFileService) {
    when(() => remoteFiles.resolveInitialDirectory(sftp))
        .thenAnswer((_) async => '/home/demo');
  }
  await tester.pumpWidget(
    _buildSftpTestApp(
      session: session,
      monetizationService: monetization,
      remoteFileService: remoteFiles,
      child: const SftpScreen(hostId: 1, connectionId: 7),
    ),
  );
  await tester.pumpAndSettle();
  return sftp;
}

/// Opens Files at [path] from another screen and returns what it closed with.
Future<List<Object?>> _openFilesAt(
  WidgetTester tester,
  _MockSftpClient sftp,
  ValueNotifier<String> path, {
  bool openInEditor = false,
  bool createIfMissing = false,
}) async {
  final sshClient = ClosableMockSshClient();
  final session = _sftpSession(sshClient);
  addTearDown(session.close);
  addTearDown(path.dispose);
  when(sshClient.sftp).thenAnswer((_) async => sftp);
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  final results = <Object?>[];
  await tester.pumpWidget(
    _buildSftpTestApp(
      session: session,
      overrides: [databaseProvider.overrideWithValue(db)],
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () async => results.add(
            await Navigator.of(context).push<Object?>(
              MaterialPageRoute(
                builder: (_) => ValueListenableBuilder(
                  valueListenable: path,
                  builder: (_, path, _) => SftpScreen(
                    hostId: 1,
                    connectionId: 7,
                    initialPath: path,
                    openInEditor: openInEditor,
                    createIfMissing: createIfMissing,
                  ),
                ),
              ),
            ),
          ),
          child: const Text('Open Files'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open Files'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 1));
  return results;
}

Future<void> _expectVideoCacheDeleted(WidgetTester tester, File file) async {
  // Disposal starts asynchronous filesystem work outside the frame clock.
  await tester.runAsync(() async {
    for (var i = 0; i < 100 && file.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
  expect(file.existsSync(), isFalse);
}

void main() {
  setUpAll(() {
    registerFallbackValue(SftpFileOpenMode.read);
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(SftpFileAttrs());
  });

  group('pending editor', () {
    const path = '/home/demo/notes.txt';

    MockSftpFile slowFile(Completer<Uint8List> bytes) {
      final file = MockSftpFile();
      when(file.stat).thenAnswer((_) async => SftpFileAttrs());
      when(() => file.readBytes(length: any(named: 'length')))
          .thenAnswer((_) => bytes.future);
      when(file.close).thenAnswer((_) async {});
      return file;
    }

    final editors = find.byType(RemoteTextEditorScreen, skipOffstage: false);

    testWidgets('tapping again shares the read and opens one editor', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      verifyNever(file.close);
      bytes.complete(utf8.encode('notes'));
      await tester.pumpAndSettle();
      verify(() => host.sftp.open(path)).called(1);
      verify(file.close).called(1);
      expect(editors, findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();
      verify(() => host.sftp.open(path)).called(1);
      expect(editors, findsOneWidget);
    });

    testWidgets('a late Markdown fallback cannot cancel a newer editor', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      final markdown = Completer<Uint8List>();
      final notes = Completer<Uint8List>();
      final readme = slowFile(markdown);
      final file = slowFile(notes);
      when(() => host.sftp.open('/home/demo/README.md'))
          .thenAnswer((_) async => readme);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);

      await tester.tap(find.text('README.md'));
      await tester.pump();
      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      // The README grew beyond the viewer limit since the directory listing.
      markdown.complete(utf8.encode('x' * (1024 * 1024 + 1)));
      await tester.pump();
      verifyNever(file.close);
      notes.complete(utf8.encode('new'));
      await tester.pumpAndSettle();
      verify(() => host.sftp.open('/home/demo/README.md')).called(1);
      expect(
        tester.widget<RemoteTextEditorScreen>(editors).fileName,
        'notes.txt',
      );
    });

    for (final delayLookup in [false, true]) {
      testWidgets('a newer document link wins during a Markdown '
          '${delayLookup ? 'lookup' : 'read'}', (tester) async {
        const guide = '/home/demo/docs/guide.md';
        final host = await _pumpMarkdownBrowser(
          tester,
          readme: '[Guide](docs/guide.md) and [Notes](notes.txt)',
        );
        await _openReadme(tester);
        final lookup = Completer<SftpFileAttrs>();
        final markdown = Completer<Uint8List>();
        final notes = Completer<Uint8List>();
        final page = slowFile(markdown);
        final file = slowFile(notes);
        if (delayLookup) {
          when(() => host.sftp.stat(guide)).thenAnswer((_) => lookup.future);
        }
        when(() => host.sftp.open(guide)).thenAnswer((_) async => page);
        when(() => host.sftp.open(path)).thenAnswer((_) async => file);

        await tester.tapOnText(find.textRange.ofSubstring('Guide'));
        await tester.pump();
        await tester.tapOnText(find.textRange.ofSubstring('Notes'));
        await tester.pump();
        verify(() => host.sftp.open(path)).called(1);
        if (delayLookup) {
          lookup.complete(_fileAttrs(size: 30));
          await tester.pump();
          verifyNever(() => host.sftp.open(guide));
        } else {
          markdown.complete(utf8.encode('x' * (1024 * 1024 + 1)));
          await tester.pump();
          verify(() => host.sftp.open(guide)).called(1);
        }
        verifyNever(file.close);
        notes.complete(utf8.encode('new'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<RemoteTextEditorScreen>(editors).fileName,
          'notes.txt',
        );
      });
    }

    testWidgets('closing the document retires a pending link lookup', (
      tester,
    ) async {
      const guide = '/home/demo/docs/guide.md';
      final host = await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);
      final lookup = Completer<SftpFileAttrs>();
      when(() => host.sftp.stat(guide)).thenAnswer((_) => lookup.future);
      await tester.tapOnText(find.textRange.ofSubstring('the guide'));
      await tester.pump();
      verify(() => host.sftp.stat(guide)).called(1);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(seconds: 1));
      lookup.complete(_fileAttrs(size: 30));
      await tester.pumpAndSettle();
      verifyNever(() => host.sftp.open(guide));
      expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
    });

    testWidgets('an image replaces a pending editor on the same client', (
      tester,
    ) async {
      const picture = '/home/demo/picture.png';
      final host = await _pumpMarkdownBrowser(tester);
      host
        ..directory('/home/demo', [
          _fileEntry('notes.txt'),
          _fileEntry('picture.png'),
        ])
        ..file(picture, _onePixelPngBytes);
      await tester.tap(findTooltip('Refresh'));
      await tester.pumpAndSettle();

      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);
      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('picture.png'));
      await tester.pumpAndSettle();
      verify(file.close).called(1);
      bytes.complete(utf8.encode('late'));
      await tester.pumpAndSettle();

      verifyNever(file.close);
      verify(() => host.sftp.open(picture)).called(1);
      expect(find.text(picture), findsOneWidget);
      expect(editors, findsNothing);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a late read cannot cover a different editor', (tester) async {
      final host = await _pumpMarkdownBrowser(tester, extraFiles: 1);
      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);
      host.file('/home/demo/z00.txt', utf8.encode('new'));

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('z00.txt'));
      await tester.pumpAndSettle();
      verify(file.close).called(1);
      bytes.complete(utf8.encode('old'));
      await tester.pumpAndSettle();

      verifyNever(file.close);
      expect(
        tester.widget<RemoteTextEditorScreen>(editors).fileName,
        'z00.txt',
      );
    });

    testWidgets('leaving the folder closes a late handle without reading', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      final handle = Completer<SftpFile>();
      when(() => host.sftp.open(path)).thenAnswer((_) => handle.future);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('docs'));
      await tester.pumpAndSettle();
      final file = slowFile(Completer<Uint8List>());
      handle.complete(file);
      await tester.pumpAndSettle();

      verify(file.close).called(1);
      verifyNever(file.stat);
      expect(editors, findsNothing);
      expect(find.text('guide.md'), findsOneWidget);
    });

    testWidgets('selecting files cancels the pending edit', (tester) async {
      final host = await _pumpMarkdownBrowser(tester);
      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(findTooltip('Folder options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select files'));
      await tester.pumpAndSettle();
      verify(file.close).called(1);
      bytes.complete(utf8.encode('notes'));
      await tester.pumpAndSettle();
      expect(editors, findsNothing);
    });

    testWidgets('retry works after a failed read', (tester) async {
      final host = await _pumpMarkdownBrowser(tester);
      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      bytes.completeError(Exception('lost connection'));
      await tester.pumpAndSettle();
      verify(file.close).called(1);
      expect(find.textContaining('Could not open file'), findsOneWidget);

      host.file(path, utf8.encode('notes'));
      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();
      expect(editors, findsOneWidget);
    });

    testWidgets('closing Files ends the read before the last bytes arrive', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      final bytes = Completer<Uint8List>();
      final file = slowFile(bytes);
      when(() => host.sftp.open(path)).thenAnswer((_) async => file);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      verify(file.close).called(1);
      bytes.completeError(Exception('closed'));
      await tester.pumpAndSettle();
      verifyNever(file.close);
      expect(tester.takeException(), isNull);
    });
  });

  group('opening a requested path', () {
    late _MockSftpClient sftp;
    late Completer<String> home;

    setUp(() {
      sftp = _MockSftpClient();
      // Created inside the test's fake clock, unlike anything setUp creates.
      when(() => sftp.absolute('.'))
          .thenAnswer((_) => (home = Completer<String>()).future);
      when(() => sftp.listdir(any()))
          .thenAnswer((_) async => [_fileEntry('inside.txt')]);
    });

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    }

    for (final (path, normalized) in [
      ('/repo', '/repo'),
      ('/repo/./src/../', '/repo'),
      (r'C:\Users\demo', 'C:/Users/demo'),
    ]) {
      testWidgets('looks up $path without waiting for home', (tester) async {
        when(() => sftp.stat(normalized))
            .thenAnswer((_) async => _directoryAttrs());
        await _openFilesAt(tester, sftp, ValueNotifier(path));

        // Home first: most servers then answer it even if the path hangs.
        verifyInOrder([() => sftp.absolute('.'), () => sftp.stat(normalized)]);
        verifyNever(() => sftp.listdir(any()));

        home.complete('/home/demo');
        await tester.pumpAndSettle();

        expect(find.text('inside.txt'), findsOneWidget);
        verifyNever(() => sftp.stat(any()));
        verify(() => sftp.listdir(normalized)).called(1);
        await finish(tester);
      });
    }

    testWidgets('waits one round trip before it lists', (tester) async {
      const roundTrip = Duration(milliseconds: 100);
      when(() => sftp.absolute('.'))
          .thenAnswer((_) => Future.delayed(roundTrip, () => '/home/demo'));
      when(() => sftp.stat('/repo'))
          .thenAnswer((_) => Future.delayed(roundTrip, _directoryAttrs));
      await _openFilesAt(tester, sftp, ValueNotifier('/repo'));

      await tester.pump(roundTrip);

      verify(() => sftp.listdir('/repo')).called(1);
      await tester.pumpAndSettle();
      await finish(tester);
    });

    testWidgets('waits for home before it looks up a path under ~', (
      tester,
    ) async {
      when(() => sftp.stat('/home/demo/src'))
          .thenAnswer((_) async => _directoryAttrs());
      await _openFilesAt(tester, sftp, ValueNotifier('~/src'));
      verifyNever(() => sftp.stat(any()));

      home.complete('/home/demo');
      await tester.pumpAndSettle();

      verify(() => sftp.stat('/home/demo/src')).called(1);
      verify(() => sftp.listdir('/home/demo/src')).called(1);
      await finish(tester);
    });

    testWidgets('never looks up /', (tester) async {
      await _openFilesAt(tester, sftp, ValueNotifier('/'));
      home.complete('/home/demo');
      await tester.pumpAndSettle();

      verifyNever(() => sftp.stat(any()));
      verify(() => sftp.listdir('/')).called(1);
      await finish(tester);
    });

    testWidgets('reports only the connection when both lookups fail', (
      tester,
    ) async {
      when(
        () => sftp.stat('/repo'),
      ).thenAnswer((_) => Future<SftpFileAttrs>.error(SSHStateError('closed')));
      final results = await _openFilesAt(tester, sftp, ValueNotifier('/repo'));
      await tester.pump();
      expect(tester.takeException(), isNull);

      home.completeError(SSHStateError('closed'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'SFTP connection failed. Check the connection and try again.',
        ),
        findsOneWidget,
      );
      expect(results, isEmpty);
      verifyNever(() => sftp.listdir(any()));
      await finish(tester);
    });

    testWidgets('closes when the path is missing', (tester) async {
      when(() => sftp.stat('/repo')).thenAnswer(
        (_) => Future<SftpFileAttrs>.error(
          SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
        ),
      );
      final results = await _openFilesAt(tester, sftp, ValueNotifier('/repo'));
      expect(results, isEmpty);

      home.complete('/home/demo');
      await tester.pumpAndSettle();

      expect(results, ['Could not open "/repo" in SFTP: path does not exist']);
      await finish(tester);
    });

    testWidgets('times out the lookup only after home answers', (tester) async {
      when(() => sftp.stat('/repo'))
          .thenAnswer((_) => Completer<SftpFileAttrs>().future);
      final results = await _openFilesAt(tester, sftp, ValueNotifier('/repo'));
      await tester.pump(const Duration(seconds: 6));
      expect(results, isEmpty);

      home.complete('/home/demo');
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(results, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(results, ['Timed out opening "/repo" in SFTP']);
      await finish(tester);
    });

    testWidgets('Retry names a hung path that also held up home', (
      tester,
    ) async {
      // Newer OpenSSH servers send no answer until both requests are done.
      when(() => sftp.stat('/repo'))
          .thenAnswer((_) => Completer<SftpFileAttrs>().future);
      when(sftp.close).thenAnswer((_) async {});
      final results = await _openFilesAt(tester, sftp, ValueNotifier('/repo'));
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Timed out opening the SFTP browser'),
        findsOneWidget,
      );
      verify(sftp.close).called(1);
      verify(() => sftp.stat('/repo')).called(1);

      home = Completer<String>();
      when(() => sftp.absolute('.')).thenAnswer((_) => home.future);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      verifyNever(() => sftp.stat(any()));
      home.complete('/home/demo');
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(results, ['Timed out opening "/repo" in SFTP']);
      await finish(tester);
    });

    testWidgets('looks up a path that replaced the first one', (tester) async {
      when(() => sftp.stat('/old')).thenAnswer(
        (_) => Future<SftpFileAttrs>.error(
          SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
        ),
      );
      when(() => sftp.stat('/new')).thenAnswer((_) async => _directoryAttrs());
      final path = ValueNotifier('/old');
      final results = await _openFilesAt(tester, sftp, path);
      path.value = '/new';
      await tester.pump();

      home.complete('/home/demo');
      await tester.pumpAndSettle();

      expect(results, isEmpty);
      verify(() => sftp.stat('/new')).called(1);
      verify(() => sftp.listdir('/new')).called(1);
      verifyNever(() => sftp.listdir('/old'));
      await finish(tester);
    });

    testWidgets('leaving before home answers reports nothing', (tester) async {
      when(
        () => sftp.stat('/repo'),
      ).thenAnswer((_) => Future<SftpFileAttrs>.error(SSHStateError('closed')));
      await _openFilesAt(tester, sftp, ValueNotifier('/repo'));
      await tester.pumpWidget(const SizedBox.shrink());
      home.complete('/home/demo');
      await tester.pump();

      verifyNever(() => sftp.listdir(any()));
      await finish(tester);
    });

    testWidgets('the editor creates a missing file after one lookup', (
      tester,
    ) async {
      when(() => sftp.stat('/repo/new.txt')).thenAnswer(
        (_) => Future<SftpFileAttrs>.error(
          SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
        ),
      );
      when(() => sftp.stat('/repo')).thenAnswer((_) async => _directoryAttrs());
      await _openFilesAt(
        tester,
        sftp,
        ValueNotifier('/repo/new.txt'),
        openInEditor: true,
        createIfMissing: true,
      );
      verify(() => sftp.stat('/repo/new.txt')).called(1);

      home.complete('/home/demo');
      await tester.pumpAndSettle();

      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      verify(() => sftp.stat('/repo')).called(1);
      verifyNever(() => sftp.stat('/repo/new.txt'));
      await finish(tester);
    });
  });

  group('SFTP path helpers', () {
    testWidgets('video preview errors show metadata and fallback actions', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: buildRemoteVideoPreviewErrorForTesting(
            fileName: 'screen-recording.mp4',
            remotePath: '/home/depoll/screen-recording.mp4',
            localPath: 'build/sftp-video-preview-test/screen-recording.mp4',
            errorMessage: 'Unsupported codec',
            sizeBytes: 42,
            modifiedAt: DateTime.utc(2024, 1, 2, 3, 4, 5),
            mimeType: 'video/mp4',
          ),
        ),
      );

      expect(find.text('Could not play video preview'), findsOneWidget);
      expect(find.text('Unsupported codec'), findsOneWidget);
      expect(
        find.text('/home/depoll/screen-recording.mp4'),
        findsAtLeastNWidgets(1),
      );
      expect(find.text('42 B'), findsOneWidget);
      expect(find.text('video/mp4'), findsOneWidget);
      expect(find.text('Cached copy'), findsOneWidget);
      expect(find.text('Save copy'), findsOneWidget);
      expect(find.text('Open/Share'), findsOneWidget);
    });

    for (final (name, theme) in [
      ('light', FluttyTheme.light),
      ('dark', FluttyTheme.dark),
    ]) {
      testWidgets('video preview labels are readable in the $name theme', (
        tester,
      ) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: buildRemoteVideoPreviewErrorForTesting(
              fileName: 'demo.mp4',
              remotePath: '/home/demo/demo.mp4',
              localPath: 'build/sftp-video-preview-test/demo.mp4',
              errorMessage: 'Unsupported codec',
              sizeBytes: 42,
              modifiedAt: DateTime.utc(2024, 1, 2, 3, 4, 5),
              mimeType: 'video/mp4',
            ),
          ),
        );

        final card = tester
            .widget<Material>(
              find
                  .descendant(
                    of: find.byType(Card),
                    matching: find.byType(Material),
                  )
                  .first,
            )
            .color!;
        for (final label in [
          'Path',
          'Size',
          'Modified',
          'MIME',
          'Cached copy',
        ]) {
          final text = tester.renderObject<RenderParagraph>(find.text(label));
          expect(
            contrastRatio(text.text.style!.color!, card),
            greaterThanOrEqualTo(4.5),
            reason: label,
          );
        }
        expect(
          tester
                  .getRect(find.text('build/sftp-video-preview-test/demo.mp4'))
                  .left -
              tester.getRect(find.text('Cached copy')).right,
          greaterThanOrEqualTo(8),
        );
      });
    }

    testWidgets('video preview keeps clear of the iPhone Duo vertical bar', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(466, 678)
        ..devicePixelRatio = 1
        ..padding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: buildRemoteVideoPreviewErrorForTesting(
            fileName: 'screen-recording.mp4',
            remotePath: '/home/depoll/screen-recording.mp4',
            localPath: 'build/sftp-video-preview-test/screen-recording.mp4',
            errorMessage: 'Unsupported codec',
          ),
        ),
      );

      expect(
        tester.getRect(find.text('Could not play video preview')).right,
        lessThanOrEqualTo(466 - 84),
      );
    });

    testWidgets(
      'requested image files open directly and return to a highlighted row',
      (tester) async {
        final sshClient = ClosableMockSshClient();
        final sftp = _MockSftpClient();
        final remoteFile = MockSftpFile();
        final session = _sftpSession(sshClient);
        when(sshClient.sftp).thenAnswer((_) async => sftp);
        when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
        when(() => sftp.stat('/home/demo/picture.png')).thenAnswer(
          (_) async => SftpFileAttrs(
            size: _onePixelPngBytes.length,
            mode: const SftpFileMode.value(1 << 15),
          ),
        );
        when(() => sftp.listdir('/home/demo')).thenAnswer(
          (_) async => [
            SftpName(
              filename: 'picture.png',
              longname: 'picture.png',
              attr: SftpFileAttrs(
                size: _onePixelPngBytes.length,
                mode: const SftpFileMode.value(1 << 15),
              ),
            ),
          ],
        );
        when(() => sftp.open('/home/demo/picture.png'))
            .thenAnswer((_) async => remoteFile);
        when(() => remoteFile.readBytes(length: any(named: 'length')))
            .thenAnswer((_) async => _onePixelPngBytes);
        when(remoteFile.close).thenAnswer((_) async {});

        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            child: const SftpScreen(
              hostId: 1,
              connectionId: 7,
              initialPath: '/home/demo/picture.png',
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('/home/demo/picture.png'), findsOneWidget);

        Navigator.of(tester.element(find.text('/home/demo/picture.png'))).pop();
        await tester.pumpAndSettle();

        final tile = tester.widget<ListTile>(
          find.ancestor(
            of: find.text('picture.png'),
            matching: find.byType(ListTile),
          ),
        );
        expect(tile.tileColor, isNotNull);
        verify(() => sftp.open('/home/demo/picture.png')).called(1);
      },
    );

    testWidgets('closing the browser stops the listing it was waiting for', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final server = SftpFolderServer(sftpFolder(10000));
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      when(sshClient.sftp).thenAnswer((_) async => server.sftp);

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      for (var i = 0; i < 50 && server.readdirs < 10; i++) {
        await tester.pump(SftpFolderServer.roundTrip);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));

      // The whole folder takes more than a hundred.
      expect(server.readdirs, lessThan(50));
      expect(server.closed, hasLength(server.opened));
    });

    testWidgets('cancelling remote file picker returns null', (tester) async {
      final sshClient = ClosableMockSshClient();
      final sftp = _MockSftpClient();
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      when(sshClient.sftp).thenAnswer((_) async => sftp);
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_fileEntry('notes.txt', size: 7)]);

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const _SftpSelectionHost(
            hostId: 1,
            connectionId: 7,
            constraints: RemoteFilePickerConstraints(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(find.text('cancelled'), findsOneWidget);
    });

    testWidgets('a file picker opens linked folders and selects linked files', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final sftp = _MockSftpClient();
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      when(sshClient.sftp).thenAnswer((_) async => sftp);
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_linkEntry('folder')]);
      when(() => sftp.stat('/home/demo/folder'))
          .thenAnswer((_) async => _directoryAttrs());
      when(() => sftp.listdir('/home/demo/folder'))
          .thenAnswer((_) async => [_linkEntry('notes.txt')]);
      when(() => sftp.stat('/home/demo/folder/notes.txt'))
          .thenAnswer((_) async => _fileAttrs());

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const _SftpSelectionHost(
            hostId: 1,
            connectionId: 7,
            constraints: RemoteFilePickerConstraints(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('folder'));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.check_circle), findsNothing);
      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.check_circle), findsOneWidget);
    });

    testWidgets(
      'public remote picker dismisses input, lists workspace files, and returns selection',
      (tester) async {
        final sshClient = ClosableMockSshClient();
        final sftp = _MockSftpClient();
        final session = _sftpSession(sshClient);
        addTearDown(session.close);
        when(sshClient.sftp).thenAnswer((_) async => sftp);
        when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
        when(() => sftp.stat('/repo')).thenAnswer(
          (_) async => SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
        );
        when(() => sftp.listdir('/repo'))
            .thenAnswer((_) async => [_fileEntry('notes.txt', size: 7)]);

        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            child: const _PublicSftpSelectionHost(
              hostId: 1,
              connectionId: 7,
              startDirectory: '/repo',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);

        await tester.tap(find.text('Open remote picker'));
        await tester.pump();
        await tester.pumpAndSettle();

        expect(tester.testTextInput.isVisible, isFalse);
        expect(find.textContaining('Select files'), findsOneWidget);
        verify(() => sftp.listdir('/repo')).called(1);
        expect(find.text('notes.txt'), findsOneWidget);
        await tester.tap(find.text('notes.txt'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Select 1 file'));
        await tester.pumpAndSettle();

        expect(find.text('/repo/notes.txt'), findsOneWidget);
      },
    );

    for (final inaccessible in [false, true]) {
      testWidgets(
        'public picker recovers from a ${inaccessible ? 'denied' : 'missing'} starting directory',
        (tester) async {
          final sshClient = ClosableMockSshClient();
          final sftp = _MockSftpClient();
          final session = _sftpSession(sshClient);
          addTearDown(session.close);
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
          if (inaccessible) {
            when(() => sftp.stat('/repo')).thenAnswer(
              (_) async =>
                  SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
            );
            when(() => sftp.listdir('/repo')).thenThrow(
              SftpStatusError(SftpStatusCode.permissionDenied, 'denied'),
            );
          } else {
            when(() => sftp.stat('/repo')).thenAnswer(
              (_) => Future<SftpFileAttrs>.error(
                SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
              ),
            );
          }
          when(() => sftp.listdir('/')).thenAnswer(
            (_) async => [
              SftpName(
                filename: 'fallback',
                longname: 'fallback',
                attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
              ),
            ],
          );
          when(() => sftp.listdir('/fallback'))
              .thenAnswer((_) async => [_fileEntry('notes.txt', size: 7)]);
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              child: const _PublicSftpSelectionHost(
                hostId: 1,
                connectionId: 7,
                startDirectory: '/repo',
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Open remote picker'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.textContaining('Select files'), findsOneWidget);
          await tester.tap(find.text('fallback'));
          await tester.pumpAndSettle();
          expect(find.text('notes.txt'), findsOneWidget);
          if (inaccessible) {
            await tester.tap(find.text('Cancel'));
            await tester.pumpAndSettle();
            expect(find.text('no selection'), findsOneWidget);
          } else {
            await tester.tap(find.text('notes.txt'));
            await tester.pump();
            await tester.tap(
              find.widgetWithText(FilledButton, 'Select 1 file'),
            );
            await tester.pumpAndSettle();
            expect(find.text('/fallback/notes.txt'), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }

    for (final fails in [false, true]) {
      testWidgets(
        'video cancellation pops once when download ${fails ? 'fails' : 'succeeds'} during exit',
        (tester) async {
          final directory = Directory.systemTemp.createTempSync(
            'sftp-cache-test-',
          );
          addTearDown(() => directory.deleteSync(recursive: true));
          // Only a missing cleanup or message takes this long.
          const hangGuard = Duration(seconds: 20);
          Iterable<File> partialFiles() =>
              directory.listSync(recursive: true).whereType<File>();
          const channel = MethodChannel('plugins.flutter.io/path_provider');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (_) async => directory.path,
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(channel, null),
          );
          final sshClient = ClosableMockSshClient();
          final sftp = _MockSftpClient();
          final session = _sftpSession(sshClient);
          addTearDown(session.close);
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
          when(() => sftp.listdir('/home/demo'))
              .thenAnswer((_) async => [_fileEntry('clip.mp4', size: 3)]);
          // Create completers in the runAsync zone where they are awaited.
          final service = (await tester.runAsync(
            () async => _ControlledDownloadService(),
          ))!;
          final observer = _PopObserver();
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              remoteFileService: service,
              observer: observer,
              child: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) =>
                            const SftpScreen(hostId: 1, connectionId: 7),
                      ),
                    ),
                    child: const Text('Open browser'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open browser'));
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            await tester.tap(find.text('clip.mp4'));
            await service.started.future.timeout(const Duration(seconds: 5));
          });
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text('Loading video preview'), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          expect(observer.pops, 1);
          expect(
            () => service.cancelToken!.throwIfCancelled(),
            throwsA(isA<RemoteFileDownloadCancelledException>()),
          );
          await tester.runAsync(() async {
            if (fails) {
              service.completion.completeError(
                const FileSystemException('write failed'),
              );
            } else {
              service.completion.complete();
            }
            // The cancelled download deletes its partial file on the real
            // disk, before the next frame is pumped.
            final waited = Stopwatch()..start();
            while (partialFiles().isNotEmpty && waited.elapsed < hangGuard) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          });
          await tester.pump();
          expect(observer.pops, 1);
          expect(find.text('Loading video preview'), findsOneWidget);
          await tester.pumpAndSettle();
          expect(find.byType(SftpScreen), findsOneWidget);
          final message = find.text('Video preview cancelled');
          // The last of the real disk work ends at its own pace.
          final waited = Stopwatch()..start();
          while (message.evaluate().isEmpty && waited.elapsed < hangGuard) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump();
          }
          expect(message, findsOneWidget);
          expect(partialFiles(), isEmpty);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('normal mode still previews tapped image files', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final sftp = _MockSftpClient();
      final remoteFile = MockSftpFile();
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      when(sshClient.sftp).thenAnswer((_) async => sftp);
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo')).thenAnswer(
        (_) async => [
          _fileEntry('picture.png', size: _onePixelPngBytes.length),
        ],
      );
      when(() => sftp.open('/home/demo/picture.png'))
          .thenAnswer((_) async => remoteFile);
      when(() => remoteFile.readBytes(length: any(named: 'length')))
          .thenAnswer((_) async => _onePixelPngBytes);
      when(remoteFile.close).thenAnswer((_) async {});

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('picture.png'));
      await tester.pumpAndSettle();

      expect(find.text('/home/demo/picture.png'), findsOneWidget);
      expect(find.byType(ZoomableImageViewer), findsOneWidget);
      verify(() => sftp.open('/home/demo/picture.png')).called(1);
    });

    group('pending image preview', () {
      const picture = '/home/demo/picture.png';
      const other = '/home/demo/other.png';

      MockSftpFile image(Future<Uint8List> bytes) {
        final file = MockSftpFile();
        when(() => file.readBytes(length: any(named: 'length')))
            .thenAnswer((_) => bytes);
        when(file.close).thenAnswer((_) async {});
        return file;
      }

      Future<_MockSftpClient> showFiles(WidgetTester tester) =>
          _pumpCrashlyticsBrowser(
            tester,
            entries: [_fileEntry('picture.png'), _fileEntry('other.png')],
          );

      testWidgets('repeat taps open and show one image', (tester) async {
        final sftp = await showFiles(tester);
        final bytes = Completer<Uint8List>();
        final file = image(bytes.future);
        when(() => sftp.open(picture)).thenAnswer((_) async => file);
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        await tester.tap(find.text('picture.png'));
        bytes.complete(_onePixelPngBytes);
        await tester.pumpAndSettle();
        verify(() => sftp.open(picture)).called(1);
        verify(file.close).called(1);
        expect(find.text(picture, skipOffstage: false), findsOneWidget);
      });

      testWidgets('a different image stays visible after a late read', (
        tester,
      ) async {
        final sftp = await showFiles(tester);
        final bytes = Completer<Uint8List>();
        final old = image(bytes.future);
        final next = image(Future.value(_onePixelPngBytes));
        when(() => sftp.open(picture)).thenAnswer((_) async => old);
        when(() => sftp.open(other)).thenAnswer((_) async => next);
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        await tester.tap(find.text('other.png'));
        await tester.pumpAndSettle();
        verify(old.close).called(1);
        bytes.complete(_onePixelPngBytes);
        await tester.pumpAndSettle();
        verifyNever(old.close);
        expect(find.text(other), findsOneWidget);
        expect(find.text(picture, skipOffstage: false), findsNothing);
      });

      for (final menu in [false, true]) {
        testWidgets(
          'a late image cannot cover text opened by ${menu ? 'menu' : 'tap'}',
          (tester) async {
            final host = await _pumpMarkdownBrowser(tester);
            host.directory('/home/demo', [
              _fileEntry('picture.png'),
              _fileEntry('notes.txt'),
            ]);
            await tester.tap(findTooltip('Refresh'));
            await tester.pumpAndSettle();
            final bytes = Completer<Uint8List>();
            final file = image(bytes.future);
            when(() => host.sftp.open(picture)).thenAnswer((_) async => file);
            await tester.tap(find.text('picture.png'));
            await tester.pump();
            if (menu) {
              await tester.longPress(find.text('notes.txt'));
              await tester.pumpAndSettle();
              verify(file.close).called(1);
              await tester.tap(find.text('Edit'));
            } else {
              await tester.tap(find.text('notes.txt'));
            }
            await tester.pumpAndSettle();
            bytes.complete(_onePixelPngBytes);
            await tester.pumpAndSettle();
            expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
            expect(find.text(picture), findsNothing);
            await _tearDownMarkdownBrowser(tester);
          },
        );
      }

      testWidgets(
        'a link lookup replaces a pending image and yields to a newer tap',
        (tester) async {
          final sftp = await _pumpCrashlyticsBrowser(
            tester,
            entries: [_fileEntry('picture.png'), _linkEntry('other.png')],
          );
          final bytes = Completer<Uint8List>();
          final old = image(bytes.future);
          final next = image(Future.value(_onePixelPngBytes));
          final lookup = Completer<SftpFileAttrs>();
          when(() => sftp.open(picture)).thenAnswer((_) async => old);
          when(() => sftp.stat(other)).thenAnswer((_) => lookup.future);
          await tester.tap(find.text('picture.png'));
          await tester.pump();
          await tester.tap(find.text('other.png'));
          await tester.pump();
          verify(() => sftp.stat(other)).called(1);
          verify(old.close).called(1);
          bytes.complete(_onePixelPngBytes);
          await tester.pumpAndSettle();
          expect(find.text(picture), findsNothing);
          when(() => sftp.open(picture)).thenAnswer((_) async => next);
          await tester.tap(find.text('picture.png'));
          lookup.complete(_fileEntry('other.png').attr);
          await tester.pumpAndSettle();
          verifyNever(() => sftp.open(other));
          expect(find.text(picture), findsOneWidget);
        },
      );

      testWidgets('tapping a linked image during its read reuses it', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(
          tester,
          entries: [_linkEntry('picture.png')],
        );
        final bytes = Completer<Uint8List>();
        final file = image(bytes.future);
        when(() => sftp.stat(picture))
            .thenAnswer((_) async => _fileEntry('picture.png').attr);
        when(() => sftp.open(picture)).thenAnswer((_) async => file);
        await tester.tap(find.text('picture.png'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('picture.png'));
        bytes.complete(_onePixelPngBytes);
        await tester.pumpAndSettle();
        verify(() => sftp.stat(picture)).called(1);
        verify(() => sftp.open(picture)).called(1);
        expect(find.text(picture), findsOneWidget);
      });

      Future<_MockSftpClient> openRoute(
        WidgetTester tester,
        SftpName entry,
      ) async {
        final sftp = _MockSftpClient();
        when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
        when(() => sftp.stat('/home/demo'))
            .thenAnswer((_) async => _directoryAttrs());
        when(() => sftp.listdir('/home/demo')).thenAnswer((_) async => [entry]);
        await _openFilesAt(tester, sftp, ValueNotifier('/home/demo'));
        await tester.pumpAndSettle();
        return sftp;
      }

      testWidgets('Back stops a link lookup from opening an image during pop', (
        tester,
      ) async {
        final sftp = await openRoute(tester, _linkEntry('picture.png'));
        final lookup = Completer<SftpFileAttrs>();
        when(() => sftp.stat(picture)).thenAnswer((_) => lookup.future);
        when(() => sftp.open(picture))
            .thenAnswer((_) async => image(Future.value(_onePixelPngBytes)));
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        verify(() => sftp.stat(picture)).called(1);
        await tester.binding.handlePopRoute();
        lookup.complete(_fileEntry('picture.png').attr);
        await tester.pumpAndSettle();
        verifyNever(() => sftp.open(picture));
        expect(find.text('Open Files'), findsOneWidget);
        expect(find.text(picture), findsNothing);
      });

      testWidgets(
        'starting selection from Folder options stops a pending image',
        (tester) async {
          final sftp = await showFiles(tester);
          final bytes = Completer<Uint8List>();
          final file = image(bytes.future);
          when(() => sftp.open(picture)).thenAnswer((_) async => file);
          await tester.tap(find.text('picture.png'));
          await tester.pump();
          await tester.tap(findTooltip('Folder options'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Select files'));
          await tester.pumpAndSettle();
          verify(file.close).called(1);
          await tester.tap(find.text('other.png'));
          bytes.complete(_onePixelPngBytes);
          await tester.pumpAndSettle();
          expect(find.text('1 file selected'), findsOneWidget);
          expect(find.text(picture), findsNothing);
        },
      );

      testWidgets('Back stops a read before the route finishes closing', (
        tester,
      ) async {
        final sftp = await openRoute(tester, _fileEntry('picture.png'));
        final bytes = Completer<Uint8List>();
        final file = image(bytes.future);
        when(() => sftp.open(picture)).thenAnswer((_) async => file);
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        await tester.binding.handlePopRoute();
        verify(file.close).called(1);
        bytes.complete(_onePixelPngBytes);
        await tester.pumpAndSettle();
        expect(find.text('Open Files'), findsOneWidget);
        expect(find.text(picture), findsNothing);
      });

      testWidgets('leaving stops a read and ignores its failure', (
        tester,
      ) async {
        final sftp = await showFiles(tester);
        final bytes = Completer<Uint8List>();
        final file = image(bytes.future);
        when(() => sftp.open(picture)).thenAnswer((_) async => file);
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        verify(file.close).called(1);
        bytes.completeError(SftpError('File is closed'));
        await tester.pump();
        verifyNever(file.close);
        expect(tester.takeException(), isNull);
      });

      testWidgets(
        'leaving before open returns closes the handle without reading',
        (tester) async {
          final sftp = await showFiles(tester);
          final opening = Completer<SftpFile>();
          final file = image(Future.value(_onePixelPngBytes));
          when(() => sftp.open(picture)).thenAnswer((_) => opening.future);
          await tester.tap(find.text('picture.png'));
          await tester.pump();
          await tester.pumpWidget(const SizedBox.shrink());
          opening.complete(file);
          await tester.pump();
          verify(file.close).called(1);
          verifyNever(() => file.readBytes(length: any(named: 'length')));
        },
      );

      testWidgets('a failed read can be retried', (tester) async {
        final sftp = await showFiles(tester);
        final bytes = Completer<Uint8List>();
        final file = image(bytes.future);
        when(() => sftp.open(picture)).thenAnswer((_) async => file);
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        bytes.completeError(SftpError('Gone'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Preview failed'), findsOneWidget);
        final retry = image(Future.value(_onePixelPngBytes));
        when(() => sftp.open(picture)).thenAnswer((_) async => retry);
        await tester.tap(find.text('picture.png'));
        await tester.pumpAndSettle();
        expect(find.text(picture), findsOneWidget);
      });

      testWidgets('a new SFTP client can reopen the same path', (tester) async {
        final ssh = ClosableMockSshClient();
        final session = _sftpSession(ssh);
        addTearDown(session.close);
        final first = _MockSftpClient();
        final next = _MockSftpClient();
        var opens = 0;
        when(ssh.sftp).thenAnswer((_) async => opens++ == 0 ? first : next);
        for (final sftp in [first, next]) {
          when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
          when(() => sftp.listdir('/home/demo'))
              .thenAnswer((_) async => [_fileEntry('picture.png')]);
        }
        final bytes = Completer<Uint8List>();
        final old = image(bytes.future);
        final retry = image(Future.value(_onePixelPngBytes));
        when(() => first.open(picture)).thenAnswer((_) async => old);
        when(() => next.open(picture)).thenAnswer((_) async => retry);
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            child: const SftpScreen(hostId: 1, connectionId: 7),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('picture.png'));
        await tester.pump();
        when(() => first.listdir('/home/demo'))
            .thenThrow(TimeoutException('listing stalled'));
        await tester.tap(findTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(opens, 2);
        await tester.tap(find.text('picture.png'));
        await tester.pumpAndSettle();
        expect(find.text(picture), findsOneWidget);
        bytes.complete(_onePixelPngBytes);
        await tester.pumpAndSettle();
        expect(find.text(picture, skipOffstage: false), findsOneWidget);
        verify(() => next.open(picture)).called(1);
      });
    });

    testWidgets('normal mode shows 0 B for files with unknown size', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final sftp = _MockSftpClient();
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      when(sshClient.sftp).thenAnswer((_) async => sftp);
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_fileEntry('notes.txt')]);

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('notes.txt'), findsOneWidget);
      expect(find.text('0 B'), findsOneWidget);
      expect(findTooltip('Add to folder'), findsOneWidget);
    });

    testWidgets('handles stale SSH errors while opening the browser', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final session = _sftpSession(sshClient);
      when(sshClient.sftp).thenThrow(SSHStateError('Transport is closed'));
      addTearDown(session.close);

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          'SFTP connection failed. Check the connection and try again.',
        ),
        findsOneWidget,
      );
      // With no SFTP client there is nothing to add or upload with.
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(findTooltip('Add to folder'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final replacementReady in [false, true]) {
      for (final oldOutcome in ['client', 'error', 'timeout']) {
        testWidgets('failed SFTP browser waiter preserves '
            '${replacementReady ? 'cached' : 'pending'} replacement '
            'after late $oldOutcome and Retry', (tester) async {
          final sshClient = ClosableMockSshClient();
          final oldClient = _MockSftpClient();
          final replacement = _MockSftpClient();
          final oldOpen = Completer<SftpClient>();
          final newOpen = Completer<SftpClient>();
          final session = _sftpSession(sshClient);
          addTearDown(session.close);
          var opens = 0;
          when(
            sshClient.sftp,
          ).thenAnswer((_) => opens++ == 0 ? oldOpen.future : newOpen.future);
          when(() => replacement.absolute('.'))
              .thenAnswer((_) async => '/home/demo');
          when(() => replacement.listdir('/home/demo'))
              .thenAnswer((_) async => [_fileEntry('replacement.txt')]);

          // The browser joins another consumer's shared pending open.
          final oldFuture = session.sftp();
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          );
          await tester.pump();
          expect(opens, 1);

          // That consumer times out and starts a replacement while the
          // browser still awaits the old open.
          session.discardSftpOpen(oldFuture);
          final next = session.sftp();
          if (replacementReady) {
            newOpen.complete(replacement);
            await tester.pump();
            expect(await next, same(replacement));
          }

          if (oldOutcome == 'timeout') {
            await tester.pump(const Duration(seconds: 11));
          } else if (oldOutcome == 'error') {
            oldOpen.completeError(SSHStateError('Old channel failed'));
          } else {
            oldOpen.complete(oldClient);
          }
          await tester.pumpAndSettle();

          // Exercise _handleConnectFailure, including its null-client
          // cleanup, rather than stopping at the service's rejected future.
          expect(
            find.text(
              oldOutcome == 'timeout'
                  ? sftpTimeoutMessage('opening the SFTP browser')
                  : 'SFTP connection failed. Check the connection and try again.',
            ),
            findsOneWidget,
          );
          if (!replacementReady) {
            expect(session.sftp(), same(next));
            newOpen.complete(replacement);
            await tester.pump();
          }
          expect(await next, same(replacement));
          if (oldOutcome == 'timeout') {
            oldOpen.complete(oldClient);
            await tester.pump();
          }
          expect(await session.sftp(), same(replacement));
          verifyNever(replacement.close);
          if (oldOutcome != 'error') {
            verify(oldClient.close).called(1);
          }

          await tester.tap(find.text('Retry'));
          await tester.pumpAndSettle();
          expect(find.text('replacement.txt'), findsOneWidget);
          expect(opens, 2);
          verifyNever(replacement.close);
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }

    for (final outcome in ['success', 'failure', 'timeout', 'reconnect']) {
      testWidgets('newer navigation supersedes older $outcome', (tester) async {
        final sshClient = ClosableMockSshClient();
        final sftp = _MockSftpClient();
        final freshSftp = _MockSftpClient();
        final older = Completer<List<SftpName>>();
        final newer = Completer<List<SftpName>>();
        final reconnect = Completer<SftpClient>();
        final session = _sftpSession(sshClient);
        addTearDown(session.close);
        var opens = 0;
        when(sshClient.sftp).thenAnswer(
          (_) => opens++ == 0 ? Future.value(sftp) : reconnect.future,
        );
        when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
        when(() => sftp.listdir('/home/demo'))
            .thenAnswer((_) async => [_fileEntry('initial.txt')]);
        when(() => sftp.listdir('/home')).thenAnswer((_) => older.future);
        when(() => sftp.listdir('/')).thenAnswer((_) => newer.future);
        when(() => freshSftp.listdir('/')).thenAnswer((_) => newer.future);
        when(() => freshSftp.listdir('/home/demo'))
            .thenAnswer((_) async => [_fileEntry('initial.txt')]);
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            child: const SftpScreen(hostId: 1, connectionId: 7),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('home'));
        await tester.pump();
        if (outcome == 'reconnect') {
          older.completeError(SSHStateError('closed'));
          await tester.pump();
        }
        await tester.tap(find.text('/'));
        await tester.pump();
        if (outcome == 'reconnect') {
          reconnect.complete(freshSftp);
          await tester.pump();
        }
        newer.complete([_fileEntry('newer.txt')]);
        await tester.pumpAndSettle();
        if (outcome == 'success') {
          older.complete([_fileEntry('older.txt')]);
        } else if (outcome == 'failure') {
          older.completeError(SSHStateError('stale failure'));
        } else if (outcome == 'timeout') {
          older.completeError(TimeoutException('stale timeout'));
        }
        await tester.pumpAndSettle();
        expect(find.text('newer.txt'), findsOneWidget);
        expect(find.text('older.txt'), findsNothing);
        expect(find.text('home'), findsNothing);
        expect(opens, outcome == 'reconnect' ? 2 : 1);
        verifyNever(() => freshSftp.listdir('/home'));
        await tester.tap(findTooltip('Back'));
        await tester.pumpAndSettle();
        expect(find.text('initial.txt'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('a folder that times out leaves an upload alone', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer(
          pace: const Duration(milliseconds: 500),
        );
        servers.add(server);
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      Object? upload;
      servers.single.forgetsFolders = true;
      unawaited(
        servers.single.client
            .open('/tmp/picture')
            .then((file) => file.writeBytes(Uint8List(2 * 1024 * 1024)))
            .then<void>(
              (_) => upload = true,
              onError: (Object e) => upload = e,
            ),
      );
      await tester.pump();
      await tester.tap(find.text('/'));
      await tester.pump(const Duration(seconds: 11));
      await tester.pump(const Duration(seconds: 11));
      expect(upload, isNull);

      await tester.pump(const Duration(seconds: 30));
      expect(upload, true);
      expect(servers, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a folder opens on a new client once the server is stuck', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer(
          pace: const Duration(milliseconds: 500),
        );
        servers.add(server);
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      Object? upload;
      servers.single.forgetsFolders = true;
      unawaited(
        servers.single.client
            .open('/tmp/picture')
            .then((file) => file.writeBytes(Uint8List(2 * 1024 * 1024)))
            .then<void>(
              (_) => upload = true,
              onError: (Object e) => upload = e,
            ),
      );
      await tester.pump();
      await tester.tap(find.text('/'));
      await tester.pump(const Duration(seconds: 11));
      expect(servers, hasLength(1));
      servers.single.hang();
      await tester.pump(const Duration(seconds: 11));
      final failure = find.text(sftpTimeoutMessage('listing this directory'));
      expect(failure, findsOneWidget);

      // The next attempt does not wait for the stuck server again.
      await tester.tap(find.text('/'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(servers, hasLength(2));
      expect(failure, findsNothing);
      expect(upload, isNull);

      await tester.pump(const Duration(seconds: 20));
      expect(upload, isA<SftpError>());
      expect(servers.last.client.isClosed, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a retry after a stuck first folder opens a new client', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer()..hangsOnFolders = servers.isEmpty;
        servers.add(server);
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 11));
      final failure = find.text(sftpTimeoutMessage('opening the SFTP browser'));
      expect(failure, findsOneWidget);
      expect(servers, hasLength(1));

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(servers, hasLength(2));
      expect(failure, findsNothing);
      expect(find.text('Retry'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 30));
      expect(servers.first.client.isClosed, isTrue);
    });

    for (final action in ['New folder', 'Upload files']) {
      for (final failure in ['', 'open', 'handshake']) {
        testWidgets('$action does not use a client that was given up'
            '${failure.isEmpty ? '' : ', even after a failed $failure'}', (
          tester,
        ) async {
          final previous = FilePickerPlatform.instance;
          FilePickerPlatform.instance = _SftpFilePicker()
            ..files = [AppPlatformFile(name: 'a.txt', bytes: Uint8List(10))];
          addTearDown(() => FilePickerPlatform.instance = previous);
          final sshClient = ClosableMockSshClient();
          final servers = <OneByOneSftpServer>[];
          when(sshClient.sftp).thenAnswer((_) async {
            if (servers.isNotEmpty && failure == 'open') {
              return Future.error(SSHStateError('closed'));
            }
            final server = OneByOneSftpServer()
              ..eofOnInit = servers.isNotEmpty && failure == 'handshake';
            servers.add(server);
            return server.client;
          });
          final session = _sftpSession(sshClient);
          addTearDown(session.close);
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          );
          await tester.pumpAndSettle();

          // The terminal finds out that the server is stuck.
          final stuck = servers.single..hang();
          stuck.client.stat('/tmp').ignore();
          await tester.pump(const Duration(seconds: 5));
          session.discardSftpClient(stuck.client, timedOut: true);
          final before = stuck.requests;

          await tester.tap(findTooltip('Add to folder'));
          await tester.pumpAndSettle();
          // An empty folder offers them as well, behind the sheet.
          await tester.tap(find.text(action).last);
          await tester.pumpAndSettle();
          if (action == 'New folder') {
            await tester.enterText(_dialogTextField, 'new-folder');
            await tester.pumpAndSettle();
            await tester.tap(find.widgetWithText(FilledButton, 'Create'));
            await tester.pumpAndSettle();
          }
          expect(stuck.requests, before);
          expect(stuck.client.isClosed, isFalse);
          final opens = failure.isEmpty;
          if (failure == 'handshake') {
            expect(servers, hasLength(2));
            expect(servers.last.receivedClose, isTrue);
          }
          if (opens) {
            expect(servers, hasLength(2));
            expect(servers.last.written, action == 'New folder' ? 0 : 10);
          }
          expect(
            find.text(switch ((action, opens)) {
              ('New folder', true) => sftpCreatedDirectorySnackBarMessage(
                '/home/new-folder',
              ),
              ('New folder', false) =>
                'Could not create folder. Check permissions and try again.',
              (_, true) => 'Uploaded "a.txt"',
              (_, false) =>
                'Upload failed. Check the connection and try again.',
            }),
            findsOneWidget,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 30));
          expect(stuck.client.isClosed, isTrue);
        });
      }
    }

    testWidgets('New folder tells that the connection is gone', (tester) async {
      final sshClient = ClosableMockSshClient();
      final server = OneByOneSftpServer();
      when(sshClient.sftp).thenAnswer((_) async => server.client);
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      final active = _ReconnectingSessions(session);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          active: active,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      active.lost = true;
      session.discardSftpClient(server.client);
      expect(server.client.isClosed, isFalse);
      final before = server.requests;
      await _createFolder(tester);
      expect(server.requests, before);
      expect(find.text(_couldNotCreateFolder), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 30));
    });

    for (final closes in [true, false]) {
      testWidgets('Refresh tells that the connection is gone, its client '
          '${closes ? 'closed' : 'given up'}', (tester) async {
        final sshClient = ClosableMockSshClient();
        final server = OneByOneSftpServer();
        when(sshClient.sftp).thenAnswer((_) async => server.client);
        final session = _sftpSession(sshClient);
        addTearDown(session.close);
        final active = _ReconnectingSessions(session);
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            active: active,
            child: const SftpScreen(hostId: 1, connectionId: 7),
          ),
        );
        await tester.pumpAndSettle();

        active.lost = true;
        if (closes) {
          server.client.close().ignore();
        } else {
          session.discardSftpClient(server.client);
        }
        final before = server.requests;
        await tester.tap(findTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(
          find.text('Failed to list this directory. Try another folder.'),
          findsOneWidget,
        );
        expect(find.text('Retry'), findsOneWidget);
        expect(server.requests, before);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 30));
      });
    }

    testWidgets('New folder does nothing once Files is left', (tester) async {
      final sshClient = ClosableMockSshClient();
      final first = OneByOneSftpServer();
      final second = OneByOneSftpServer();
      final opened = Completer<SftpClient>();
      var opens = 0;
      when(sshClient.sftp)
          .thenAnswer((_) async => opens++ == 0 ? first.client : opened.future);
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      first.client.close().ignore();
      await _createFolder(tester);
      expect(opens, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      opened.complete(second.client);
      await tester.pumpAndSettle();
      // Only its handshake.
      expect(second.requests, 1);
    });

    testWidgets('New folder does not wait for ever for a new client', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer();
        if (servers.isNotEmpty) server.hang();
        servers.add(server);
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      servers.single.client.close().ignore();
      await _createFolder(tester);
      expect(servers, hasLength(2));
      await tester.pump(const Duration(seconds: 11));
      await tester.pumpAndSettle();
      expect(find.text(_couldNotCreateFolder), findsOneWidget);
      expect(servers.last.client.isGivenUp, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 30));
      expect(servers.last.client.isClosed, isTrue);
    });

    testWidgets('New folder does not use a new client that others gave up', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer();
        if (servers.isNotEmpty) server.hang();
        servers.add(server);
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      servers.single.client.close().ignore();
      await _createFolder(tester);
      await tester.pump(const Duration(seconds: 3));
      session.discardSftpClient(servers.last.client);
      servers.last.resume();
      await tester.pumpAndSettle();
      expect(find.text(_couldNotCreateFolder), findsOneWidget);
      expect(servers.last.client.isClosed, isFalse);
      // Only its handshake.
      expect(servers.last.requests, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 30));
    });

    testWidgets('a home folder that is never found is not waited for', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final server = OneByOneSftpServer(pace: const Duration(milliseconds: 500))
        ..forgetsHome = true
        ..forgetsLookups = true;
      when(sshClient.sftp).thenAnswer((_) async => server.client);
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          // Its path is looked up at the same time.
          child: const SftpScreen(
            hostId: 1,
            connectionId: 7,
            initialPath: '/srv/report.txt',
          ),
        ),
      );
      // Keeps the server at work.
      Object? upload;
      unawaited(
        server.client
            .open('/tmp/picture')
            .then((file) => file.writeBytes(Uint8List(2 * 1024 * 1024)))
            .then<void>(
              (_) => upload = true,
              onError: (Object e) => upload = e,
            ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 11));
      final failure = find.text(sftpTimeoutMessage('opening the SFTP browser'));
      expect(failure, findsOneWidget);
      expect(server.client.isGivenUp, isFalse);
      expect(server.lookups, 1);
      await tester.pump(const Duration(seconds: 60));
      expect(upload, true);

      // Nothing is left over, so the time without requests does not count.
      await tester.pump(const Duration(minutes: 5));
      server.hang();
      server.client.stat('/tmp').ignore();
      await tester.pump(const Duration(milliseconds: 1));
      expect(SftpClient.silenceOf(server.client), lessThan(_aMoment));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Upload does not start twice while a new client opens', (
      tester,
    ) async {
      final previous = FilePickerPlatform.instance;
      FilePickerPlatform.instance = _SftpFilePicker()
        ..files = [AppPlatformFile(name: 'a.txt', bytes: Uint8List(10))];
      addTearDown(() => FilePickerPlatform.instance = previous);
      final sshClient = ClosableMockSshClient();
      final first = OneByOneSftpServer();
      final second = OneByOneSftpServer();
      final opened = Completer<SftpClient>();
      var opens = 0;
      when(sshClient.sftp)
          .thenAnswer((_) async => opens++ == 0 ? first.client : opened.future);
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      first.client.close().ignore();
      for (var i = 0; i < 2; i++) {
        await tester.tap(findTooltip('Add to folder'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Upload files').last);
        await tester.pumpAndSettle();
      }
      expect(second.requests, 1);
      opened.complete(second.client);
      await tester.pumpAndSettle();
      expect(second.written, 10);
      expect(opens, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a folder that finds only closed clients tries one more', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final servers = <OneByOneSftpServer>[];
      when(sshClient.sftp).thenAnswer((_) async {
        final server = OneByOneSftpServer();
        servers.add(server);
        // More than one try would find an open one in the end.
        if (servers.length > 1 && servers.length < 6) {
          server.client.close().ignore();
        }
        return server.client;
      });
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      servers.single.client.close().ignore();
      await tester.tap(findTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(servers, hasLength(2));
      expect(
        find.text('Failed to list this directory. Try another folder.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a folder that fails on an old client leaves the new one alone',
      (tester) async {
        final previous = FilePickerPlatform.instance;
        FilePickerPlatform.instance = _SftpFilePicker()
          ..files = [AppPlatformFile(name: 'a.txt', bytes: Uint8List(10))];
        addTearDown(() => FilePickerPlatform.instance = previous);
        final sshClient = ClosableMockSshClient();
        final servers = <OneByOneSftpServer>[];
        when(sshClient.sftp).thenAnswer((_) async {
          final server = OneByOneSftpServer(pace: const Duration(seconds: 8));
          servers.add(server);
          return server.client;
        });
        final session = _sftpSession(sshClient);
        addTearDown(session.close);
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            child: const SftpScreen(hostId: 1, connectionId: 7),
          ),
        );
        await tester.pumpAndSettle();

        final stuck = servers.single..hang();
        await tester.tap(findTooltip('Refresh'));
        await tester.pump(const Duration(seconds: 5));
        session.discardSftpClient(stuck.client, timedOut: true);
        await tester.tap(findTooltip('Add to folder'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('Upload files').last);
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        // The refresh has timed out while the upload waits for its first answer.
        expect(servers, hasLength(2));
        expect(await session.sftp(), same(servers.last.client));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(servers.last.written, 10);
        expect(servers, hasLength(2));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 30));
        expect(stuck.client.isClosed, isTrue);
      },
    );

    testWidgets('a refresh during a failing reconnect clears the bar', (
      tester,
    ) async {
      final ssh = ClosableMockSshClient();
      final sftp = _MockSftpClient();
      final monetization = createMockMonetizationService(
        state: proMonetizationState,
      );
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
      when(() => monetization.currentState).thenReturn(proMonetizationState);
      var opens = 0;
      final replacementOpened = Completer<SftpClient>();
      when(ssh.sftp).thenAnswer(
        (_) => opens++ == 0 ? Future.value(sftp) : replacementOpened.future,
      );
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_fileEntry('notes.txt')]);
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          monetizationService: monetization,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      when(() => sftp.listdir('/home/demo'))
          .thenThrow(TimeoutException('listing stalled'));
      await tester.tap(findTooltip('Refresh'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      // A second refresh while the replacement client is still opening.
      await tester.tap(findTooltip('Refresh'));
      await tester.pump();
      await tester.pump();

      replacementOpened.completeError(const SocketException('unreachable'));
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final pull in [false, true]) {
      testWidgets(
        pull
            ? 'a failed pull-to-refresh reconnects without adding the bar'
            : 'the refresh bar stays up while a failed refresh reconnects',
        (tester) async {
          final ssh = ClosableMockSshClient();
          final sftp = _MockSftpClient();
          final replacement = _MockSftpClient();
          final monetization = createMockMonetizationService(
            state: proMonetizationState,
          );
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
          when(() => monetization.currentState)
              .thenReturn(proMonetizationState);
          var opens = 0;
          final replacementOpened = Completer<SftpClient>();
          when(ssh.sftp).thenAnswer(
            (_) => opens++ == 0 ? Future.value(sftp) : replacementOpened.future,
          );
          when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
          when(() => sftp.listdir('/home/demo'))
              .thenAnswer((_) async => [_fileEntry('notes.txt')]);
          when(() => replacement.absolute('.'))
              .thenAnswer((_) async => '/home/demo');
          final replacementListing = Completer<List<SftpName>>();
          when(() => replacement.listdir('/home/demo'))
              .thenAnswer((_) => replacementListing.future);
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              monetizationService: monetization,
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('notes.txt'), findsOneWidget);

          when(() => sftp.listdir('/home/demo'))
              .thenThrow(TimeoutException('listing stalled'));
          if (pull) {
            // The callback the pull gesture runs once the indicator arms.
            unawaited(
              tester
                  .widget<RefreshIndicator>(find.byType(RefreshIndicator))
                  .onRefresh(),
            );
            await tester.pump();
            await tester.pump();
          } else {
            await tester.tap(findTooltip('Refresh'));
            await tester.pump();
            await tester.pump();
          }

          // The listing failed and the replacement client is still opening.
          expect(opens, 2);
          expect(find.text('notes.txt'), findsOneWidget);
          expect(
            find.byType(LinearProgressIndicator),
            pull ? findsNothing : findsOneWidget,
          );

          // The replacement client is listing the directory again.
          replacementOpened.complete(replacement);
          await tester.pump();
          await tester.pump();
          expect(
            find.byType(LinearProgressIndicator),
            pull ? findsNothing : findsOneWidget,
          );

          replacementListing.complete([_fileEntry('notes.txt')]);
          await tester.pumpAndSettle();
          expect(find.byType(LinearProgressIndicator), findsNothing);
          expect(find.text('notes.txt'), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('a directory holding only . and .. shows the empty state', (
      tester,
    ) async {
      await _pumpCrashlyticsBrowser(
        tester,
        entries: [
          for (final name in ['.', '..'])
            SftpName(
              filename: name,
              longname: name,
              attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
            ),
        ],
      );

      expect(find.text('empty directory'), findsOneWidget);
      expect(find.text('.'), findsNothing);
      expect(find.text('..'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final code in [
      SftpStatusCode.failure,
      SftpStatusCode.permissionDenied,
      SftpStatusCode.noSuchFile,
    ]) {
      testWidgets('directory delete reports SFTP status $code', (tester) async {
        final sftp = await _pumpCrashlyticsBrowser(
          tester,
          entries: [
            SftpName(
              filename: 'folder',
              longname: 'folder',
              attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
            ),
          ],
        );
        final deletion = Completer<void>();
        when(() => sftp.rmdir('/home/demo/folder'))
            .thenAnswer((_) => deletion.future);
        await tester.longPress(find.text('folder'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await tester.pumpAndSettle();
        expect(find.text('Deleted "folder"'), findsNothing);
        deletion.completeError(SftpStatusError(code, 'delete rejected'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            code == SftpStatusCode.noSuchFile
                ? 'Item no longer exists. Refresh the folder and try again.'
                : 'Could not delete folder. Make sure it is empty and you have permission.',
          ),
          findsOneWidget,
        );
        expect(find.text('folder'), findsOneWidget);
        expect(tester.takeException(), isNull);
        verify(() => sftp.rmdir('/home/demo/folder')).called(1);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets(
      'incoming share reuses the visible split folder and keeps the document open',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1120, 740);
        addTearDown(tester.view.reset);
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        var pending = false;
        messenger.setMockMethodCallHandler(channel, (_) async {
          if (!pending) return null;
          pending = false;
          return {'name': 'checkout.png', 'bytes': Uint8List(3)};
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _pumpMarkdownBrowser(
          tester,
          readme: '# Storefront',
          shareManager: manager,
        );
        await _openReadme(tester);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        pending = true;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Upload file with SFTP…'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Build Mac'));
        await tester.pumpAndSettle();
        final pane = find.byKey(const ValueKey('sftp-siblings'));
        final upload = find.descendant(
          of: pane,
          matching: find.text('Upload here'),
        );
        expect(upload, findsOneWidget);
        await tester.tap(
          find.descendant(of: pane, matching: find.text('docs')),
        );
        await tester.pumpAndSettle();
        await tester.tap(upload);
        await tester.pumpAndSettle();
        expect(find.text('/home/demo/docs/checkout.png'), findsOneWidget);
        expect(
          find.bySemanticsLabel(RegExp(r'demo@demo\.example\.com:22')),
          findsOneWidget,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
        await tester.tap(
          find.descendant(of: pane, matching: findTooltip('Filter files')),
        );
        tester.view.viewInsets = const FakeViewPadding(bottom: 310);
        await tester.pumpAndSettle();
        expect(tester.getBottomRight(upload).dy, lessThanOrEqualTo(430));
        tester.view.resetViewInsets();
        await tester.tap(findTooltip('Back to file browser'));
        await tester.pumpAndSettle();
        expect(find.text('Upload here'), findsOneWidget);
        expect(find.text('guide.md'), findsOneWidget);
        await tester.tap(findTooltip('Discard share'));
        await tester.pumpAndSettle();
        expect(find.text('Upload here'), findsNothing);
        await _tearDownMarkdownBrowser(tester);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'incoming share completion cannot replace a pending folder navigation',
      (tester) async {
        final ssh = ClosableMockSshClient();
        final session = _sftpSession(ssh);
        addTearDown(session.close);
        final sftp = _MockSftpClient();
        final files = MockRemoteFileService();
        final listing = Completer<List<SftpName>>();
        final written = Completer<void>();
        final transfer = _MockSftpClient();
        var channels = 0;
        when(ssh.sftp)
            .thenAnswer((_) async => channels++ == 0 ? sftp : transfer);
        when(() => files.resolveInitialDirectory(sftp))
            .thenAnswer((_) async => '/home/demo');
        when(() => sftp.listdir('/home/demo'))
            .thenAnswer((_) async => [_directoryEntry('docs')]);
        when(() => sftp.listdir('/home/demo/docs'))
            .thenAnswer((_) => listing.future);
        final item = IncomingShare.decode({
          'name': 'shot.png',
          'bytes': Uint8List(3),
        });
        when(
          () => files.createFileBytes(
            sftp: transfer,
            remotePath: '/home/demo/shot.png',
            bytes: item.attachment!.bytes,
            requireStaging: true,
            onCleanup: any(named: 'onCleanup'),
          ),
        ).thenAnswer((_) => written.future);
        var finished = 0;
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            remoteFileService: files,
            child: IncomingShareScope(
              item: item,
              destination: const ShareDestination.host(1, upload: true),
              chooseAgain: () {},
              finish: () {
                finished++;
                return true;
              },
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Upload here'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('docs'));
        await tester.pump();
        verify(() => sftp.listdir('/home/demo/docs')).called(1);
        written.complete();
        await tester.pump();
        listing.complete([_fileEntry('guide.md')]);
        await tester.pumpAndSettle();
        expect(finished, 1);
        verify(() => sftp.listdir('/home/demo')).called(1);
        expect(find.text('guide.md'), findsOneWidget);
      },
    );

    testWidgets(
      'incoming share reconnects a lost SSH socket only on request and never retries the upload',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final client = ClosableMockSshClient();
        final session = _sftpSession(client);
        final next = SshSession(
          connectionId: 8,
          hostId: 1,
          client: client,
          config: session.config,
        );
        addTearDown(session.close);
        addTearDown(next.close);
        final active = _ReconnectingSessions(session);
        final sftp = _MockSftpClient();
        final files = MockRemoteFileService();
        final transfer = _MockSftpClient();
        var channels = 0;
        when(client.sftp)
            .thenAnswer((_) async => channels++ == 1 ? transfer : sftp);
        when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
        when(() => sftp.listdir('/home/demo'))
            .thenAnswer((_) async => [_directoryEntry('work')]);
        when(() => sftp.listdir('/home/demo/work')).thenAnswer((_) async => []);
        when(() => files.resolveInitialDirectory(sftp))
            .thenAnswer((_) async => '/home/demo');
        final item = IncomingShare.decode({
          'name': 'shot.png',
          'bytes': Uint8List(3),
        });
        final write = Completer<void>();
        var opens = 0;
        Future<void> create() => files.createFileBytes(
          sftp: transfer,
          remotePath: '/home/demo/work/shot.png',
          bytes: item.attachment!.bytes,
          requireStaging: true,
          onCleanup: any(named: 'onCleanup'),
        );
        when(create).thenAnswer((_) => write.future);
        await tester.pumpWidget(
          _buildSftpTestApp(
            session: session,
            active: active,
            remoteFileService: files,
            overrides: [authStateProvider.overrideWith(_UnlockedForShare.new)],
            child: IncomingShareScope(
              item: item,
              destination: const ShareDestination.host(1, upload: true),
              shareId: 'warm',
              isCurrent: () => true,
              finish: () => fail('not uploaded'),
              chooseAgain: () {},
              connect:
                  ({
                    required cancellationToken,
                    required forceNew,
                    required useHostThemeOverrides,
                  }) async {
                    opens++;
                    expect(cancellationToken.deferAutomaticForwarding, isTrue);
                    active.reconnected(next);
                    return const SshConnectionResult(
                      success: true,
                      connectionId: 8,
                    );
                  },
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('work'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Upload here'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        active.lost = true;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump(const Duration(minutes: 2, seconds: 1));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(opens, 0);
        await tester.tap(find.widgetWithText(FilledButton, 'Reconnect'));
        await tester.pumpAndSettle();
        expect(opens, 1);
        expect(find.text('Upload here'), findsOneWidget);
        active.drop();
        await tester.pumpAndSettle();
        expect(find.text('Reconnect'), findsOneWidget);
        expect(find.text('Upload here'), findsNothing);
        verify(() => sftp.listdir('/home/demo/work')).called(2);
        verify(create).called(1);
        write.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('incoming share confirms the SFTP path and never overwrites', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const name = 'notes\u202E123\\draft';
      const folder = '/home/demo/$name';
      final ssh = ClosableMockSshClient();
      final session = _sftpSession(ssh);
      addTearDown(session.close);
      final sftp = _MockSftpClient();
      final files = MockRemoteFileService();
      final transfer = _MockSftpClient();
      var channels = 0;
      when(ssh.sftp).thenAnswer((_) async => channels++ == 0 ? sftp : transfer);
      when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => sftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_directoryEntry(name)]);
      when(() => sftp.listdir(folder)).thenAnswer((_) async => []);
      when(() => files.resolveInitialDirectory(sftp))
          .thenAnswer((_) async => '/home/demo');
      final item = IncomingShare.decode({
        'name': 'shot.png',
        'bytes': Uint8List(3),
      });
      Future<void> create() => files.createFileBytes(
        sftp: transfer,
        remotePath: '$folder/shot.png',
        bytes: item.attachment!.bytes,
        requireStaging: true,
        onCleanup: any(named: 'onCleanup'),
      );
      var finished = 0;
      var authorized = true;
      when(create).thenThrow(const RemoteFileAlreadyExistsException());
      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          remoteFileService: files,
          overrides: [authStateProvider.overrideWith(_UnlockedForShare.new)],
          child: IncomingShareScope(
            item: item,
            destination: const ShareDestination.host(1, upload: true),
            chooseAgain: () {},
            isCurrent: () =>
                authorized &&
                tester.binding.lifecycleState == AppLifecycleState.resumed,
            finish: () {
              finished++;
              return true;
            },
            child: const SftpScreen(hostId: 1, connectionId: 7),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      for (final choice in ['Cancel', 'Upload']) {
        await tester.tap(find.text('Upload here'));
        await tester.pumpAndSettle();
        expect(
          find.text(r'/home/demo/notes\u{202E}123\\draft/shot.png'),
          findsOneWidget,
        );
        expect(find.text('$folder/shot.png'), findsNothing);
        verifyNever(create);
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(choice),
          ),
        );
        await tester.pumpAndSettle();
      }
      verify(create).called(1);
      expect(
        find.text(
          'A file with that name already exists. Choose another folder.',
        ),
        findsOneWidget,
      );
      expect(finished, 0);
      for (final (error, message) in [
        (
          const RemoteFileRefusedException('server detail'),
          'Can’t stage this file privately. Choose another folder.',
        ),
        (
          const RemoteFileAlreadyExistsException(),
          'A file with that name already exists. Choose another folder.',
        ),
        (
          Exception('server detail'),
          'Upload failed. Check the connection and try again.',
        ),
      ]) {
        final pending = Completer<void>();
        when(create).thenAnswer((_) => pending.future);
        await tester.tap(find.text('Upload here'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        verify(create).called(1);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        pending.completeError(error);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(find.text(message), findsOneWidget);
        expect(find.textContaining('server detail'), findsNothing);
        expect(find.text('Upload here').hitTestable(), findsOneWidget);
        expect(finished, 0);
        verifyNever(create);
      }
      verify(transfer.close).called(4);
      for (final inactive in [false, true]) {
        final stalled = Completer<void>();
        when(create).thenAnswer((_) => stalled.future);
        await tester.tap(find.text('Upload here'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        if (inactive) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
        }
        await tester.pump(const Duration(minutes: 2, seconds: 1));
        await tester.pumpAndSettle();
        verifyNever(sftp.close);
        verify(transfer.close).called(1);
        verify(create).called(1);
        expect(finished, 0);
        if (inactive) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpAndSettle();
          expect(find.textContaining('Upload timed out'), findsOneWidget);
          // A healthy browser still works. Only the transfer channel closed.
          expect(find.text('Reconnect'), findsNothing);
          authorized = false;
          await tester.tap(find.text('Upload here'));
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          authorized = true;
          verifyNever(create);
        } else {
          expect(find.textContaining('Upload timed out'), findsOneWidget);
        }
        expect(
          find.widgetWithText(FilledButton, 'Upload here').hitTestable(),
          findsOneWidget,
        );
        stalled.complete();
        await tester.pump();
        expect(finished, 0);
      }
      final written = Completer<void>();
      final cleanup = Completer<void>();
      when(create).thenAnswer((invocation) async {
        await written.future;
        final onCleanup =
            invocation.namedArguments[#onCleanup]
                as void Function(Future<void>);
        onCleanup(cleanup.future);
      });
      await tester.tap(find.text('Upload here'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      verify(create).called(1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      when(() => sftp.listdir(any()))
          .thenAnswer((_) async => [_fileEntry('shot.png')]);
      written.complete();
      await tester.pump();
      expect(finished, 1);
      verifyNever(transfer.close);
      cleanup.complete();
      await tester.pump();
      verify(transfer.close).called(1);
      verifyNever(sftp.close);
      expect(find.text('File uploaded'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('shot.png'), findsNWidgets(2));
      verifyNever(create);
    });

    testWidgets('a shared file arrives over a link that needs minutes for it', (
      tester,
    ) async {
      final host = _ShareHost();
      final share = await _shareSlowly(tester, host, size: 180 * 1024);
      await tester.pump(const Duration(seconds: 150));
      expect(share.finished(), 0);
      expect(find.textContaining('Upload timed out'), findsNothing);
      await tester.pump(const Duration(seconds: 40));
      expect(share.finished(), 1);
      expect(host.files['/home/demo/shot.png'], hasLength(180 * 1024));
      expect(host.stagingFolders, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(SftpClient.isClientClosed(share.server.client), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a stalled permission check does not add a second share timeout',
      (tester) async {
        final host = _ShareHost();
        final share = await _shareSlowly(tester, host, size: 1024);
        share.server.forgets = (type) {
          if (type != SftpFStatPacket.packetType) return false;
          share.server.silent = true;
          return true;
        };
        await _settleSlowly(tester);
        expect(share.server.silent, isTrue);
        await _untilSilent(tester, share.server, const Duration(seconds: 119));
        expect(find.textContaining('Upload timed out'), findsNothing);
        await tester.pump(const Duration(seconds: 4));
        await tester.pump();
        expect(find.textContaining('Upload timed out'), findsOneWidget);
        expect(find.text('Upload here').hitTestable(), findsOneWidget);
        expect(share.finished(), 0);
        expect(host.files, isNot(contains('/home/demo/shot.png')));
        await tester.pump(const Duration(minutes: 5));
        expect(SftpClient.isClientClosed(share.server.client), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('a share ends two minutes after the host fell silent', (
      tester,
    ) async {
      final host = _ShareHost();
      final share = await _shareSlowly(tester, host, size: 180 * 1024);
      await tester.pump(const Duration(seconds: 100));
      share.server.silent = true;
      await _untilSilent(tester, share.server, const Duration(seconds: 117));
      await _endFailedWrite(tester);
      expect(find.textContaining('Upload timed out'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      await _endFailedWrite(tester);
      expect(find.textContaining('Upload timed out'), findsOneWidget);
      expect(find.text('Upload here').hitTestable(), findsOneWidget);
      expect(share.finished(), 0);
      expect(host.files, isNot(contains('/home/demo/shot.png')));
      // Nothing can be removed on a host that does not answer.
      await tester.pump(const Duration(minutes: 5));
      expect(SftpClient.isClientClosed(share.server.client), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a late exclusive open is cleaned up after the share times out',
      (tester) async {
        final host = _ShareHost();
        final share = await _shareSlowly(tester, host, size: 1024);
        final outage = Completer<void>();
        share.server.forgets = (type) {
          if (type == SftpLStatPacket.packetType &&
              host.stagingFolders.isNotEmpty) {
            // The directory was verified. Hold OPEN until the UI gives up.
            share.server.outage = outage.future;
          }
          return false;
        };
        await _settleSlowly(tester);
        expect(share.server.outage, isNotNull);
        await _untilSilent(tester, share.server, const Duration(seconds: 123));
        await tester.pump();
        expect(find.textContaining('Upload timed out'), findsOneWidget);
        expect(share.finished(), 0);
        outage.complete();
        await _settleSlowly(tester);
        expect(host.files, isEmpty);
        expect(host.stagingFolders, isEmpty);
        expect(SftpClient.isClientClosed(share.server.client), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('a share that ended in an outage is removed after it', (
      tester,
    ) async {
      final host = _ShareHost();
      final share = await _shareSlowly(tester, host, size: 180 * 1024);
      await tester.pump(const Duration(seconds: 100));
      final outage = Completer<void>();
      share.server.outage = outage.future;
      await _untilSilent(tester, share.server, const Duration(seconds: 121));
      await _endFailedWrite(tester);
      expect(find.textContaining('Upload timed out'), findsOneWidget);
      expect(host.stagingFolders, hasLength(1));
      outage.complete();
      await tester.pump(const Duration(minutes: 2));
      expect(host.stagingFolders, isEmpty);
      expect(host.files, isEmpty);
      expect(SftpClient.isClientClosed(share.server.client), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a share that the host refuses leaves nothing behind', (
      tester,
    ) async {
      final host = _ShareHost()
        ..writeFailure = SftpStatusError(SftpStatusCode.failure, 'disk full');
      final share = await _shareSlowly(tester, host, size: 64 * 1024);
      await tester.pump(const Duration(seconds: 70));
      await _endFailedWrite(tester);
      expect(find.textContaining('Upload failed'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(host.stagingFolders, isEmpty);
      expect(host.files, isEmpty);
      expect(SftpClient.isClientClosed(share.server.client), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('upload picker platform failure returns with feedback', (
      tester,
    ) async {
      final picker = _SftpFilePicker()
        ..pickError = PlatformException(code: 'provider_failed');
      final previous = FilePickerPlatform.instance;
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = previous);
      final sftp = await _pumpCrashlyticsBrowser(tester);
      await tester.tap(findTooltip('Add to folder'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upload files'));
      await tester.pumpAndSettle();
      expect(
        find.text('Could not open the file picker. Try again.'),
        findsOneWidget,
      );
      verifyNever(() => sftp.open(any(), mode: any(named: 'mode')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final failure in <Object>[
      SftpStatusError(SftpStatusCode.permissionDenied, 'denied'),
      SSHStateError('closed'),
      Exception('upload failed'),
      NoSuchMethodError.withInvocation(Object(), Invocation.method(#write, [])),
    ]) {
      for (final hasEarlierSuccess in [false, true]) {
        testWidgets('upload handles ${failure.runtimeType} and stops the batch'
            '${hasEarlierSuccess ? ' after an earlier success' : ''}', (
          tester,
        ) async {
          final picker = _SftpFilePicker()
            ..files = [
              AppPlatformFile(
                name: 'first.txt',
                bytes: Uint8List.fromList([1]),
              ),
              if (hasEarlierSuccess)
                AppPlatformFile(
                  name: 'second.txt',
                  bytes: Uint8List.fromList([2]),
                ),
              // Waits for the file before it, which may have the same name on
              // the host.
              AppPlatformFile(
                name: hasEarlierSuccess ? 'SECOND.txt' : 'FIRST.txt',
                bytes: Uint8List.fromList([3]),
              ),
            ];
          final previous = FilePickerPlatform.instance;
          FilePickerPlatform.instance = picker;
          addTearDown(() => FilePickerPlatform.instance = previous);
          final sftp = await _pumpCrashlyticsBrowser(tester);
          final failedFile = MockSftpFile();
          final failedName = hasEarlierSuccess ? 'second.txt' : 'first.txt';
          final successfulFile = MockSftpFile();
          // Uploads that may run together get their names when complete.
          final isStaged = startsWith('/home/demo/.monkeyssh-upload-');
          when(() => sftp.supportsHardLink).thenAnswer((_) async => true);
          for (final dir in ['/', '/home', '/home/demo']) {
            when(() => sftp.stat(dir, followLink: false)).thenAnswer(
              (_) async => SftpFileAttrs(
                mode: const SftpFileMode.value(0x41ed),
                userID: dir == '/' ? 0 : 1000,
              ),
            );
          }
          Future<SftpFile> open() =>
              sftp.createPrivateFile(any(that: isStaged));
          Future<void> publish(String name) =>
              sftp.hardLink(any(that: isStaged), '/home/demo/$name');
          final files = [if (hasEarlierSuccess) successfulFile, failedFile];
          for (final file in files) {
            when(file.stat).thenAnswer(
              (_) async => SftpFileAttrs(
                mode: const SftpFileMode.value(0x8180),
                userID: 1000,
              ),
            );
          }
          when(open).thenAnswer((_) async => files.removeAt(0));
          if (hasEarlierSuccess) {
            when(
              () => successfulFile.writeBytes(
                any(),
                offset: any(named: 'offset'),
              ),
            ).thenAnswer((_) async {});
            when(successfulFile.close).thenAnswer((_) async {});
            when(() => publish('first.txt')).thenAnswer((_) async {});
          }
          when(() => sftp.remove(any(that: isStaged))).thenAnswer((_) async {});
          when(() => failedFile.writeBytes(any(), offset: any(named: 'offset')))
              .thenAnswer((_) => Future<void>.error(failure));
          final failedClosed = Completer<void>();
          when(failedFile.close)
              .thenAnswer((_) async => failedClosed.complete());
          const leftovers =
              'Temporary files may remain. '
              'Check for hidden names that start with .monkeyssh-.';
          final message = [
            if (hasEarlierSuccess) 'Uploaded 1 of 3 files.',
            'Upload failed. Check the connection and try again.',
            // Without an answer, the hidden copy may still be there.
            if (failure is SSHStateError) leftovers,
          ].join(' ');
          await tester.tap(findTooltip('Add to folder'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Upload files'));
          await tester.pumpAndSettle();
          for (var i = 0; i < 20 && !failedClosed.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pumpAndSettle();
          }
          expect(failedClosed.isCompleted, isTrue);
          expect(
            find.descendant(
              of: find.byType(SnackBar),
              matching: find.text(message),
            ),
            findsOneWidget,
          );
          expect(
            find.text('Uploaded ${picker.files.length} files'),
            findsNothing,
          );
          verify(() => failedFile.writeBytes(any())).called(1);
          verify(failedFile.close).called(1);
          verifyNever(() => publish(failedName));
          verify(open).called(hasEarlierSuccess ? 2 : 1);
          expect(verify(() => sftp.remove(captureAny())).captured, [
            if (hasEarlierSuccess) isStaged,
            isStaged,
          ]);
          verify(failedFile.stat).called(1);
          if (hasEarlierSuccess) {
            verify(successfulFile.stat).called(1);
            verify(() => successfulFile.writeBytes(any())).called(1);
            verify(successfulFile.close).called(1);
            verify(() => publish('first.txt')).called(1);
          }
          verifyNever(() => sftp.setStat(any(), any()));
          verify(() => sftp.listdir('/home/demo'))
              .called(hasEarlierSuccess || failure is SSHStateError ? 2 : 1);
          expect(tester.takeException(), isNull);
          // The messenger can carry the snackbar to the next route.
          final details = tester.widget<SnackBarAction>(
            find.byType(SnackBarAction),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          details.onPressed();
          await tester.pump();
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('copy path platform failure is handled', (tester) async {
      await _pumpCrashlyticsBrowser(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            throw PlatformException(code: 'clipboard_unavailable');
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.longPress(find.text('notes.txt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy as path'));
      await tester.pumpAndSettle();
      expect(find.text('Could not copy the path. Try again.'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final action in ['rename', 'mkdir', 'delete', 'open']) {
      testWidgets('$action handles asynchronous SSH errors', (tester) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        final failure = SSHStateError('transport closed');
        when(() => sftp.stat('/home/demo/renamed.txt', followLink: false))
            .thenAnswer((_) => Future<SftpFileAttrs>.error(failure));
        when(() => sftp.mkdir('/home/demo/new-folder'))
            .thenAnswer((_) => Future<void>.error(failure));
        when(() => sftp.remove('/home/demo/notes.txt'))
            .thenAnswer((_) => Future<void>.error(failure));
        when(() => sftp.open('/home/demo/notes.txt'))
            .thenAnswer((_) => Future<SftpFile>.error(failure));
        if (action == 'mkdir') {
          await tester.tap(findTooltip('Add to folder'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('New folder'));
          await tester.pumpAndSettle();
          await tester.enterText(_dialogTextField, 'new-folder');
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, 'Create'));
        } else if (action == 'open') {
          await tester.tap(find.text('notes.txt'));
        } else {
          await tester.longPress(find.text('notes.txt'));
          await tester.pumpAndSettle();
          await tester.tap(find.text(action == 'rename' ? 'Rename' : 'Delete'));
          await tester.pumpAndSettle();
          if (action == 'rename') {
            await tester.enterText(_dialogTextField, 'renamed.txt');
            await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
          } else {
            await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
          }
        }
        await tester.pumpAndSettle();
        expect(
          find.text(switch (action) {
            'rename' =>
              'Could not rename item. Check permissions and try again.',
            'mkdir' =>
              'Could not create folder. Check permissions and try again.',
            'delete' =>
              'Could not delete item. Check permissions and try again.',
            _ => 'Could not open file. Check permissions and try again.',
          }),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    group('rename', () {
      Future<void> rename(WidgetTester tester, String from, String to) async {
        await tester.longPress(find.text(from));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Rename'));
        await tester.pumpAndSettle();
        await tester.enterText(_dialogTextField, to);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
        await tester.pumpAndSettle();
      }

      testWidgets('never replaces an item that has the new name', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(
          tester,
          entries: [_fileEntry('notes.txt'), _fileEntry('other.txt')],
        );
        when(() => sftp.stat('/home/demo/other.txt', followLink: false))
            .thenAnswer((_) async => _fileAttrs());

        await rename(tester, 'notes.txt', 'other.txt');

        expect(find.text('"other.txt" already exists here'), findsOneWidget);
        verifyNever(() => sftp.rename(any(), any()));
        verifyNever(() => sftp.renameNoReplace(any(), any()));
      });

      testWidgets('uses a free name without risking a replacement', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        when(() => sftp.stat('/home/demo/new.txt', followLink: false))
            .thenThrow(SftpStatusError(SftpStatusCode.noSuchFile, 'none'));
        when(() => sftp.renameNoReplace(any(), any())).thenAnswer((_) async {});

        await rename(tester, 'notes.txt', 'new.txt');

        verify(
          () => sftp.renameNoReplace(
            '/home/demo/notes.txt',
            '/home/demo/new.txt',
          ),
        ).called(1);
        expect(find.text('Renamed to "new.txt"'), findsOneWidget);
      });

      // Renames in [names], refusing a name that is [taken].
      void stubRenames(
        SftpClient sftp,
        Set<String> names, {
        required bool Function(String name) taken,
      }) {
        when(() => sftp.renameNoReplace(any(), any())).thenAnswer((call) async {
          final [from, to] = [
            for (final path in call.positionalArguments)
              (path as String).split('/').last,
          ];
          if (taken(to)) {
            await Future<void>.error(
              SftpStatusError(SftpStatusCode.failure, 'exists'),
            );
          }
          expect(names.remove(from), isTrue);
          names.add(to);
        });
      }

      testWidgets('changes only the case on a host that ignores case', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        final names = {'notes.txt'};
        stubRenames(
          sftp,
          names,
          taken: (name) =>
              names.any((n) => n.toLowerCase() == name.toLowerCase()),
        );

        await rename(tester, 'notes.txt', 'Notes.txt');

        expect(names, {'Notes.txt'});
        expect(find.text('Renamed to "Notes.txt"'), findsOneWidget);
        verifyNever(() => sftp.rename(any(), any()));
      });

      testWidgets('puts the item back when the other case gets taken', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        final names = {'notes.txt'};
        // The folder listing misses it, because it comes and goes.
        stubRenames(sftp, names, taken: (name) => name == 'Notes.txt');

        await rename(tester, 'notes.txt', 'Notes.txt');

        expect(names, {'notes.txt'});
        expect(
          find.text('Could not rename item. Check permissions and try again.'),
          findsOneWidget,
        );
        verifyNever(() => sftp.rename(any(), any()));
      });

      testWidgets('says where the item is when it cannot be put back', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        final names = {'notes.txt'};
        stubRenames(
          sftp,
          names,
          taken: (name) {
            // Someone else creates the new name while the item is aside.
            if (!names.contains('notes.txt')) names.add('Notes.txt');
            return names.any((n) => n.toLowerCase() == name.toLowerCase());
          },
        );
        when(() => sftp.listdir('/home/demo'))
            .thenAnswer((_) async => names.map(_fileEntry).toList());

        await rename(tester, 'notes.txt', 'Notes.txt');

        final aside = names.singleWhere((name) => name != 'Notes.txt');
        // It fits wherever the old name did.
        expect(aside, hasLength(lessThan(20)));
        expect(find.text(aside), findsOneWidget);
        expect(
          find.text(
            'Could not finish renaming "notes.txt". '
            'It is now called "$aside".',
          ),
          findsOneWidget,
        );
        verifyNever(() => sftp.rename(any(), any()));
      });

      testWidgets('keeps a file that has the other case of the name', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);
        // It appeared after the folder was listed.
        when(() => sftp.listdir('/home/demo')).thenAnswer(
          (_) async => [_fileEntry('notes.txt'), _fileEntry('Notes.txt')],
        );

        await rename(tester, 'notes.txt', 'Notes.txt');

        expect(find.text('"Notes.txt" already exists here'), findsOneWidget);
        verifyNever(() => sftp.rename(any(), any()));
        verifyNever(() => sftp.renameNoReplace(any(), any()));
      });

      testWidgets('rejects a path', (tester) async {
        final sftp = await _pumpCrashlyticsBrowser(tester);

        await rename(tester, 'notes.txt', '../notes.txt');

        expect(find.text('Name cannot contain /'), findsOneWidget);
        verifyNever(() => sftp.renameNoReplace(any(), any()));
      });

      test('rejects a backslash only where it separates folders', () {
        const name = r'..\notes.txt';
        expect(
          validateSftpRename(name, directory: '/C:/Users/demo/subdir'),
          r'Name cannot contain \',
        );
        expect(validateSftpRename(name, directory: '/home/demo'), isNull);
        expect(validateSftpRename('new.txt', directory: '/'), isNull);
        expect(validateSftpRename('new.txt', directory: '/C:/'), isNull);
      });
    });

    for (final toFolder in [true, false]) {
      testWidgets('a link to a ${toFolder ? 'folder' : 'file'} opens as one', (
        tester,
      ) async {
        final sftp = await _pumpCrashlyticsBrowser(
          tester,
          entries: [_linkEntry('current')],
        );
        when(
          () => sftp.stat('/home/demo/current'),
        ).thenAnswer((_) async => toFolder ? _directoryAttrs() : _fileAttrs());
        when(() => sftp.listdir('/home/demo/current'))
            .thenAnswer((_) async => [_fileEntry('inside.txt')]);
        when(() => sftp.open('/home/demo/current'))
            .thenAnswer((_) => Future<SftpFile>.error(SSHStateError('gone')));

        await tester.tap(find.text('current'));
        await tester.pumpAndSettle();

        expect(
          find.text('inside.txt'),
          toFolder ? findsOneWidget : findsNothing,
        );
        verify(
          () => toFolder
              ? sftp.listdir('/home/demo/current')
              : sftp.open('/home/demo/current'),
        ).called(1);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('the last of two tapped links opens', (tester) async {
      final sftp = await _pumpCrashlyticsBrowser(
        tester,
        entries: [_linkEntry('first'), _linkEntry('second')],
      );
      final lookups = {
        for (final name in ['first', 'second'])
          name: Completer<SftpFileAttrs>(),
      };
      for (final MapEntry(key: name, value: lookup) in lookups.entries) {
        when(() => sftp.stat('/home/demo/$name'))
            .thenAnswer((_) => lookup.future);
        when(() => sftp.listdir('/home/demo/$name'))
            .thenAnswer((_) async => [_fileEntry('in-$name.txt')]);
        await tester.tap(find.text(name));
      }

      lookups['first']!.complete(_directoryAttrs());
      await tester.pumpAndSettle();
      lookups['second']!.complete(_directoryAttrs());
      await tester.pumpAndSettle();

      expect(find.text('in-second.txt'), findsOneWidget);
      verifyNever(() => sftp.listdir('/home/demo/first'));
    });

    testWidgets('a tapped link does not change the folder under a menu', (
      tester,
    ) async {
      final sftp = await _pumpCrashlyticsBrowser(
        tester,
        entries: [_linkEntry('folder'), _fileEntry('notes.txt')],
      );
      final lookup = Completer<SftpFileAttrs>();
      when(() => sftp.stat('/home/demo/folder'))
          .thenAnswer((_) => lookup.future);

      await tester.tap(find.text('folder'));
      await tester.longPress(find.text('notes.txt'));
      await tester.pumpAndSettle();
      lookup.complete(_directoryAttrs());
      await tester.pumpAndSettle();

      expect(find.text('Rename'), findsOneWidget);
      verifyNever(() => sftp.listdir('/home/demo/folder'));
    });

    testWidgets(
      'video cancellation owns a failed remote close and removes cache',
      (tester) async {
        final directory = Directory.systemTemp.createTempSync(
          'sftp-cancel-test-',
        );
        addTearDown(() => directory.deleteSync(recursive: true));
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (_) async => directory.path,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        final sftp = await _pumpCrashlyticsBrowser(
          tester,
          entries: [_fileEntry('movie.mp4', size: 10)],
        );
        final file = MockSftpFile();
        final signals = (await tester.runAsync(
          () async => (
            reading: Completer<void>(),
            stream: StreamController<Uint8List>(),
          ),
        ))!;
        final reading = signals.reading;
        final stream = signals.stream;
        when(() => sftp.open('/home/demo/movie.mp4'))
            .thenAnswer((_) async => file);
        when(file.read).thenAnswer((_) {
          reading.complete();
          return stream.stream;
        });
        when(file.close).thenAnswer((_) async {
          stream.addError(SSHStateError('read closed'));
          await stream.close();
          // ignore: only_throw_errors, dartssh2 models SSH errors as interfaces.
          throw SSHStateError('close failed');
        });
        await tester.runAsync(() async {
          await tester.tap(find.text('movie.mp4'));
          await reading.future.timeout(const Duration(seconds: 5));
        });
        await tester.pump();
        final cachedFile = directory
            .listSync(recursive: true)
            .whereType<File>()
            .single;
        expect(find.text('Loading video preview'), findsOneWidget);
        // Subscribe before cancellation so cache deletion is the completion
        // signal even when it happens before the dialog's exit animation.
        late Future<FileSystemEvent> deleted;
        await tester.runAsync(() async {
          deleted = cachedFile.parent
              .watch(events: FileSystemEvent.delete)
              .firstWhere((event) => event.path == cachedFile.path)
              .timeout(const Duration(seconds: 5));
          await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
          await deleted;
        });
        await tester.pumpAndSettle();
        expect(find.text('Video preview cancelled'), findsOneWidget);
        expect(find.text('Loading video preview'), findsNothing);
        expect(find.text('movie.mp4'), findsOneWidget);
        expect(directory.listSync(recursive: true).whereType<File>(), isEmpty);
        verify(file.close).called(1);
        expect(stream.hasListener, isFalse);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final failRead in [false, true]) {
      testWidgets(
        'upload keeps its directory and handles stream failure: $failRead',
        (tester) async {
          final sshClient = ClosableMockSshClient();
          final sftp = _MockSftpClient();

          final remoteFiles = MockRemoteFileService();
          final session = _sftpSession(sshClient);
          addTearDown(session.close);
          final picker = _SftpFilePicker();
          final previous = FilePickerPlatform.instance;
          FilePickerPlatform.instance = picker;
          addTearDown(() => FilePickerPlatform.instance = previous);
          final broken = MockXFile();
          when(broken.length).thenAnswer((_) async => 1);
          when(broken.openRead).thenAnswer(
            (_) => Stream.error(const FileSystemException('read failed')),
          );
          // Names that may be one on the host, so that each file waits for the
          // one before it.
          picker.files = [
            AppPlatformFile(name: 'first.txt', bytes: Uint8List.fromList([1])),
            if (failRead)
              AppPlatformFile(name: 'FIRST.txt', xFile: broken)
            else
              AppPlatformFile(
                name: 'FIRST.txt',
                bytes: Uint8List.fromList([2]),
              ),
            if (failRead)
              AppPlatformFile(
                name: 'First.txt',
                bytes: Uint8List.fromList([3]),
              ),
          ];
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
          final published = <String>[];
          when(() => sftp.supportsHardLink).thenAnswer((_) async => true);
          for (final dir in ['/', '/home', '/home/demo']) {
            when(() => sftp.stat(dir, followLink: false)).thenAnswer(
              (_) async => SftpFileAttrs(
                mode: const SftpFileMode.value(0x41ed),
                userID: dir == '/' ? 0 : 1000,
              ),
            );
          }
          when(() => sftp.remove(any())).thenAnswer((_) async {});
          when(() => sftp.hardLink(any(), any()))
              .thenAnswer((invocation) async {
                published.add(invocation.positionalArguments.last as String);
              });
          when(() => sftp.listdir(any()))
              .thenAnswer((_) async => [_fileEntry('notes.txt')]);
          when(() => remoteFiles.resolveInitialDirectory(sftp))
              .thenAnswer((_) async => '/home/demo');
          registerFallbackValue(const Stream<List<int>>.empty());
          final firstUpload = Completer<void>();
          final destinations = <String>[];
          final contents = <List<int>>[];
          when(
            () => remoteFiles.uploadStream(
              sftp: sftp,
              remotePath: any(named: 'remotePath'),
              stream: any(named: 'stream'),
              createOnly: true,
              staging: (owner: 1000),
              beforeWrite: any(named: 'beforeWrite'),
              onCleanupFailed: any(named: 'onCleanupFailed'),
              onProgress: any(named: 'onProgress'),
            ),
          ).thenAnswer((invocation) async {
            destinations.add(invocation.namedArguments[#remotePath] as String);
            contents.add(
              await (invocation.namedArguments[#stream] as Stream<List<int>>)
                  .expand((chunk) => chunk)
                  .toList(),
            );
            if (destinations.length == 1) {
              await firstUpload.future;
            }
          });
          await tester.pumpWidget(
            _buildSftpTestApp(
              session: session,
              remoteFileService: remoteFiles,
              child: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Add to folder'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Upload files'));
          await tester.pump();
          await tester.pump();
          final staged = startsWith('/home/demo/.monkeyssh-upload-');
          expect(destinations, [staged]);
          await tester.tap(find.text('home'));
          await tester.pumpAndSettle();
          firstUpload.complete();
          await tester.pumpAndSettle();
          expect(destinations, [staged, staged]);
          expect(published, [
            '/home/demo/first.txt',
            if (!failRead) '/home/demo/FIRST.txt',
          ]);
          // Navigation lists /home once; batch completion refreshes it again,
          // including when only the first file was uploaded successfully.
          verify(() => sftp.listdir('/home')).called(2);
          expect(
            contents,
            failRead
                ? [
                    [1],
                  ]
                : [
                    [1],
                    [2],
                  ],
          );
          expect(
            find.text(
              failRead
                  ? 'Uploaded 1 of 3 files. '
                        'Upload failed. Check the connection and try again.'
                  : 'Uploaded 2 files',
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('video fallback download keeps its file after navigation', (
      tester,
    ) async {
      final directory = Directory.systemTemp.createTempSync('sftp-fallback-');
      addTearDown(() => directory.deleteSync(recursive: true));
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => directory.path,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final remoteFiles = MockRemoteFileService();
      final sftp = await _pumpCrashlyticsBrowser(
        tester,
        entries: [_fileEntry('demo.mp4', size: 200 * 1024 * 1024)],
        remoteFiles: remoteFiles,
      );
      when(() => sftp.listdir('/home')).thenAnswer((_) async => []);
      final downloads = <String>[];
      when(
        () => remoteFiles.downloadFile(
          sftp: sftp,
          remotePath: any(named: 'remotePath'),
          localPath: any(named: 'localPath'),
        ),
      ).thenAnswer((invocation) async {
        downloads.add(invocation.namedArguments[#remotePath] as String);
        throw const FileSystemException('stop after capture');
      });

      // Oversized videos offer the Download fallback immediately.
      await tester.tap(find.text('demo.mp4'));
      await tester.pump();
      expect(find.text('Download'), findsOneWidget);
      await tester.tap(find.text('home'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 750));
      await tester.tap(find.text('Download'));
      // Staging the export creates a real temporary directory.
      for (var attempt = 0; attempt < 50 && downloads.isEmpty; attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      expect(downloads, ['/home/demo/demo.mp4']);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('reopens SFTP when the directory channel goes stale', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final staleSftp = _MockSftpClient();
      final freshSftp = _MockSftpClient();
      final session = _sftpSession(sshClient);
      var sftpOpenAttempts = 0;
      when(sshClient.sftp).thenAnswer((_) async {
        sftpOpenAttempts++;
        return sftpOpenAttempts == 1 ? staleSftp : freshSftp;
      });
      when(() => staleSftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => staleSftp.listdir('/home/demo'))
          .thenThrow(SSHStateError('Connection closed'));
      when(staleSftp.close).thenAnswer((_) async {});
      when(() => freshSftp.listdir('/home/demo')).thenAnswer(
        (_) async => [
          SftpName(
            filename: 'notes.txt',
            longname: 'notes.txt',
            attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 15)),
          ),
        ],
      );

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('notes.txt'), findsOneWidget);
      expect(sftpOpenAttempts, 2);
      verify(staleSftp.close).called(1);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('hides Upload and New folder while SFTP reopens', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final staleSftp = _MockSftpClient();
      final freshSftp = _MockSftpClient();
      final session = _sftpSession(sshClient);
      addTearDown(session.close);
      final reopening = Completer<SftpClient>();
      var sftpOpenAttempts = 0;
      // Exercise the phone's animated floating Add button during reconnect.
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      when(sshClient.sftp).thenAnswer((_) {
        sftpOpenAttempts++;
        return sftpOpenAttempts == 1
            ? Future.value(staleSftp)
            : reopening.future;
      });
      when(() => staleSftp.absolute('.')).thenAnswer((_) async => '/home/demo');
      when(() => staleSftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_fileEntry('notes.txt')]);
      when(staleSftp.close).thenAnswer((_) async {});
      when(() => freshSftp.listdir('/home/demo'))
          .thenAnswer((_) async => [_fileEntry('notes.txt')]);

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();
      expect(findTooltip('Add to folder'), findsOneWidget);

      // The listing channel goes stale after a frame, as over a network, and
      // the replacement is still opening.
      final listing = Completer<List<SftpName>>();
      when(() => staleSftp.listdir('/home/demo'))
          .thenAnswer((_) => listing.future);
      await tester.tap(findTooltip('Refresh'));
      await tester.pump();
      listing.completeError(SSHStateError('Connection closed'));
      await tester.pump();

      expect(sftpOpenAttempts, 2);
      // The scaffold's own button: the old one may still be animating out.
      Widget? addButton() => tester
          .widget<Scaffold>(
            find.descendant(
              of: find.byType(SftpScreen),
              matching: find.byType(Scaffold),
            ),
          )
          .floatingActionButton;
      expect(addButton(), isNull);

      reopening.complete(freshSftp);
      await tester.pumpAndSettle();
      expect(addButton(), isNotNull);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('opens a Windows remote home directory from SFTP realpath', (
      tester,
    ) async {
      final sshClient = ClosableMockSshClient();
      final sftp = _MockSftpClient();

      final session = SshSession(
        connectionId: 7,
        hostId: 1,
        client: sshClient,
        config: const SshConnectionConfig(
          hostname: 'windows.example.com',
          port: 22,
          username: 'demo',
        ),
      );
      when(sshClient.sftp).thenAnswer((_) async => sftp);
      when(() => sftp.absolute('.')).thenAnswer((_) async => r'C:\Users\demo');
      when(() => sftp.listdir('C:/Users/demo')).thenAnswer(
        (_) async => [
          SftpName(
            filename: 'Documents',
            longname: 'Documents',
            attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 14)),
          ),
          SftpName(
            filename: 'notes.txt',
            longname: 'notes.txt',
            attr: SftpFileAttrs(mode: const SftpFileMode.value(1 << 15)),
          ),
        ],
      );

      await tester.pumpWidget(
        _buildSftpTestApp(
          session: session,
          child: const SftpScreen(hostId: 1, connectionId: 7),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('C:/'), findsOneWidget);
      expect(find.text('Users'), findsOneWidget);
      expect(find.text('demo'), findsOneWidget);
      expect(find.text('Documents'), findsOneWidget);
      expect(find.text('notes.txt'), findsOneWidget);
      verify(() => sftp.listdir('C:/Users/demo')).called(1);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final destination in [
      'file',
      'content',
      'android-path',
      'cancel',
      'failure',
      'picker-platform-failure',
      'share-platform-failure',
      'large-desktop',
      'large-mobile',
      'share-cancel',
    ]) {
      testWidgets('video export preserves bytes and cleans up: $destination', (
        tester,
      ) async {
        final cacheDirectory = Directory.systemTemp.createTempSync(
          'sftp-export-test-',
        );
        addTearDown(() => cacheDirectory.deleteSync(recursive: true));
        final cachedFile = File('${cacheDirectory.path}/cached-preview.mp4')
          ..writeAsBytesSync([1, 2, 3]);
        final large =
            destination.startsWith('large-') ||
            destination == 'share-cancel' ||
            destination == 'share-platform-failure';
        final mobileShare =
            destination == 'large-mobile' ||
            destination == 'share-cancel' ||
            destination == 'share-platform-failure';
        if (large) {
          cachedFile.openSync(mode: FileMode.append)
            ..truncateSync(10 * 1024 * 1024 + 1)
            ..closeSync();
        }
        final exportedFile = File('${cacheDirectory.path}/export.mp4');
        final picker = _SftpFilePicker()
          ..failSave = destination == 'failure'
          ..saveError = destination == 'picker-platform-failure'
              ? PlatformException(code: 'save_failed')
              : null
          ..saveDestination = switch (destination) {
            'content' => Uri.parse('content://documents/primary/export.mp4'),
            'android-path' => Uri.parse('/document/primary:export.mp4'),
            'cancel' => null,
            _ => exportedFile.absolute.uri,
          };
        final previous = FilePickerPlatform.instance;
        FilePickerPlatform.instance = picker;
        addTearDown(() => FilePickerPlatform.instance = previous);
        final shareCalls = <MethodCall>[];
        const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          shareChannel,
          (call) async {
            shareCalls.add(call);
            if (destination == 'share-platform-failure') {
              throw PlatformException(code: 'share_failed');
            }
            return destination == 'share-cancel' ? '' : 'saved';
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            shareChannel,
            null,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              platform: destination == 'large-desktop'
                  ? TargetPlatform.linux
                  : TargetPlatform.android,
            ),
            home: buildRemoteVideoPreviewErrorForTesting(
              fileName: 'cached-preview.mp4',
              remotePath: '/home/depoll/cached-preview.mp4',
              localPath: cachedFile.path,
              errorMessage: 'Unsupported codec',
              sizeBytes: 3,
              mimeType: 'video/mp4',
            ),
          ),
        );
        expect(cachedFile.existsSync(), isTrue);
        final saveButton = tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, 'Save copy'),
        );
        await tester.runAsync(saveButton.onPressed! as Future<void> Function());
        await tester.pumpAndSettle();
        if (mobileShare) {
          expect(picker.savedBytes, isNull);
          expect(shareCalls, hasLength(1));
          expect((shareCalls.single.arguments as Map)['paths'], [
            cachedFile.path,
          ]);
        } else {
          expect(picker.savedBytes, large ? isEmpty : [1, 2, 3]);
          expect(shareCalls, isEmpty);
        }
        if (destination == 'file') {
          expect(exportedFile.readAsBytesSync(), [1, 2, 3]);
        } else if (destination == 'large-desktop') {
          expect(exportedFile.lengthSync(), 10 * 1024 * 1024 + 1);
          expect(exportedFile.readAsBytesSync().take(3), [1, 2, 3]);
        }
        if ([
          'file',
          'content',
          'android-path',
          'large-desktop',
        ].contains(destination)) {
          expect(find.text('Saved "cached-preview.mp4"'), findsOneWidget);
        } else if ([
          'failure',
          'picker-platform-failure',
          'share-platform-failure',
        ].contains(destination)) {
          expect(
            find.text('Could not export the file. Try again.'),
            findsOneWidget,
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        if (destination == 'large-mobile') {
          expect(cachedFile.existsSync(), isTrue);
        } else {
          await _expectVideoCacheDeleted(tester, cachedFile);
        }
        if (destination == 'file') {
          expect(exportedFile.readAsBytesSync(), [1, 2, 3]);
        }
      });
    }

    for (final scenario in ['small', 'large', 'cancel', 'failure']) {
      testWidgets(
        'android streamed save writes to Files instead of share sheet: $scenario',
        (tester) async {
          final cacheDirectory = Directory.systemTemp.createTempSync(
            'sftp-stream-export-test-',
          );
          addTearDown(() => cacheDirectory.deleteSync(recursive: true));
          final cachedFile = File('${cacheDirectory.path}/cached-preview.mp4')
            ..writeAsBytesSync([1, 2, 3]);
          final large = scenario == 'large';
          if (large) {
            cachedFile.openSync(mode: FileMode.append)
              ..truncateSync(10 * 1024 * 1024 + 1)
              ..closeSync();
          }
          final picker = _SftpFilePicker()
            ..supportsStreamSave = true
            ..saveError = scenario == 'failure'
                ? PlatformException(code: 'Error while saving file')
                : null
            ..saveDestination = scenario == 'cancel'
                ? null
                : Uri.parse('content://documents/primary/cached-preview.mp4');
          final previous = FilePickerPlatform.instance;
          FilePickerPlatform.instance = picker;
          addTearDown(() => FilePickerPlatform.instance = previous);
          final shareCalls = <MethodCall>[];
          const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            shareChannel,
            (call) async {
              shareCalls.add(call);
              return 'shared';
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(shareChannel, null),
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: TargetPlatform.android),
              home: buildRemoteVideoPreviewErrorForTesting(
                fileName: 'cached-preview.mp4',
                remotePath: '/home/depoll/cached-preview.mp4',
                localPath: cachedFile.path,
                errorMessage: 'Unsupported codec',
                sizeBytes: large ? 10 * 1024 * 1024 + 1 : 3,
                mimeType: 'video/mp4',
              ),
            ),
          );
          final saveButton = tester.widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Save copy'),
          );
          await tester.runAsync(
            saveButton.onPressed! as Future<void> Function(),
          );
          await tester.pumpAndSettle();

          expect(shareCalls, isEmpty);
          expect(picker.savedBytes, isNull);
          expect(picker.savedFileName, 'cached-preview.mp4');
          expect(picker.savedMimeType, 'video/mp4');
          if (scenario == 'small') {
            expect(picker.streamSavedBytes, [1, 2, 3]);
            expect(picker.streamSaveChunkCount, 1);
            expect(find.text('Saved "cached-preview.mp4"'), findsOneWidget);
          } else if (scenario == 'large') {
            expect(picker.streamSavedBytes?.length, 10 * 1024 * 1024 + 1);
            expect(picker.streamSavedBytes?.take(3), [1, 2, 3]);
            expect(picker.streamSaveChunkCount, greaterThan(1));
            expect(find.text('Saved "cached-preview.mp4"'), findsOneWidget);
          } else if (scenario == 'cancel') {
            expect(picker.streamSavedBytes, isNull);
            expect(find.text('Saved "cached-preview.mp4"'), findsNothing);
          } else {
            expect(
              find.text('Could not export the file. Try again.'),
              findsOneWidget,
            );
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await _expectVideoCacheDeleted(tester, cachedFile);
        },
      );
    }

    testWidgets(
      'android Open/Share button still opens share sheet when stream save is supported',
      (tester) async {
        final cacheDirectory = Directory.systemTemp.createTempSync(
          'sftp-explicit-share-test-',
        );
        addTearDown(() => cacheDirectory.deleteSync(recursive: true));
        final cachedFile = File('${cacheDirectory.path}/cached-preview.mp4')
          ..writeAsBytesSync([1, 2, 3]);
        final picker = _SftpFilePicker()
          ..supportsStreamSave = true
          ..saveDestination = Uri.parse(
            'content://documents/primary/cached-preview.mp4',
          );
        final previous = FilePickerPlatform.instance;
        FilePickerPlatform.instance = picker;
        addTearDown(() => FilePickerPlatform.instance = previous);
        final shareCalls = <MethodCall>[];
        const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          shareChannel,
          (call) async {
            shareCalls.add(call);
            return 'shared';
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            shareChannel,
            null,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: buildRemoteVideoPreviewErrorForTesting(
              fileName: 'cached-preview.mp4',
              remotePath: '/home/depoll/cached-preview.mp4',
              localPath: cachedFile.path,
              errorMessage: 'Unsupported codec',
              sizeBytes: 3,
              mimeType: 'video/mp4',
            ),
          ),
        );
        final shareButton = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Open/Share'),
        );
        await tester.runAsync(() async {
          shareButton.onPressed!();
          for (var i = 0; i < 200 && shareCalls.isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pumpAndSettle();

        expect(shareCalls, hasLength(1));
        expect(picker.streamSavedBytes, isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(cachedFile.existsSync(), isTrue);
      },
    );

    testWidgets(
      'video preview defers cache cleanup until in-flight streamed save finishes',
      (tester) async {
        final cacheDirectory = Directory.systemTemp.createTempSync(
          'sftp-dispose-export-test-',
        );
        addTearDown(() => cacheDirectory.deleteSync(recursive: true));
        final cachedFile = File('${cacheDirectory.path}/cached-preview.mp4')
          ..writeAsBytesSync([9, 8, 7, 6]);
        final streamGate = Completer<void>();
        final picker = _SftpFilePicker()
          ..supportsStreamSave = true
          ..streamOpenGate = streamGate
          ..saveDestination = Uri.parse(
            'content://documents/primary/cached-preview.mp4',
          );
        final previous = FilePickerPlatform.instance;
        FilePickerPlatform.instance = picker;
        addTearDown(() => FilePickerPlatform.instance = previous);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: buildRemoteVideoPreviewErrorForTesting(
              fileName: 'cached-preview.mp4',
              remotePath: '/home/depoll/cached-preview.mp4',
              localPath: cachedFile.path,
              errorMessage: 'Unsupported codec',
              sizeBytes: 4,
              mimeType: 'video/mp4',
            ),
          ),
        );
        final saveButton = tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, 'Save copy'),
        );
        late final Future<void> exportFuture;
        await tester.runAsync(() async {
          exportFuture = (saveButton.onPressed! as Future<void> Function())();
          await Future<void>.delayed(Duration.zero);
        });

        // Dispose the preview screen while the system document picker is open.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(cachedFile.existsSync(), isTrue);

        // Once the picker returns, the stream still reads the cached file and
        // deletes it afterward.
        await tester.runAsync(() async {
          streamGate.complete();
          await exportFuture;
        });
        expect(picker.streamSavedBytes, [9, 8, 7, 6]);
        await _expectVideoCacheDeleted(tester, cachedFile);
      },
    );
  });

  group('SFTP HTML documents', () {
    testWidgets(
      'large HTML file links offer a one-time preview before running scripts',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final host = await _pumpMarkdownBrowser(
            tester,
            includeHtml: true,
            htmlListingSize: 18197054,
            initialPath: '/home/demo/index.html',
          );
          expect(find.textContaining('JavaScript'), findsOneWidget);
          expect(platform.controllers, isEmpty);
          expect(host.opened, isEmpty);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(platform.controllers, isEmpty);

          await tester.tap(find.text('index.html'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Preview HTML'));
          await tester.pumpAndSettle();
          expect(
            platform.controllers.single.requests.single.pathSegments.last,
            'index.html',
          );
          expect(find.text('Preview HTML by default?'), findsOneWidget);
          expect(find.byType(RemoteTextEditorScreen), findsNothing);
          expect(host.opened, isEmpty);
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets('large HTML respects an enabled preview default', (
      tester,
    ) async {
      final platform = PreviewWebView();
      await platform.run(() async {
        final host = await _pumpMarkdownBrowser(
          tester,
          includeHtml: true,
          htmlListingSize: 18197054,
          initialPath: '/home/demo/index.html',
          previewHtmlByDefault: true,
        );
        expect(find.byType(RemoteHtmlPreview), findsOneWidget);
        expect(find.byType(AlertDialog), findsNothing);
        expect(host.opened, isEmpty);
        await _tearDownMarkdownBrowser(tester);
      });
    });

    testWidgets('a stale HTML size still offers preview after a bounded read', (
      tester,
    ) async {
      final platform = PreviewWebView();
      await platform.run(() async {
        final host = await _pumpMarkdownBrowser(
          tester,
          readme: '[Open gallery](index.html#gallery)',
        );
        const path = '/home/demo/index.html';
        host.file(path, Uint8List(maxSftpEditableBytes + 1));
        when(() => host.sftp.stat(path))
            .thenAnswer((_) async => _fileAttrs(size: 5));
        await _openReadme(tester);
        // Markdown's progress indicator runs until the dialog is answered.
        await tester.tapOnText(find.textRange.ofSubstring('Open gallery'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(platform.controllers, isEmpty);
        await tester.tap(find.text('Preview HTML'));
        await tester.pumpAndSettle();
        expect(platform.controllers.single.requests.single.fragment, 'gallery');
        expect(host.opened, ['/home/demo/README.md', path]);
        await _tearDownMarkdownBrowser(tester);
      });
    });

    testWidgets(
      'HTML beyond the preview limit stops before opening a WebView',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final host = await _pumpMarkdownBrowser(
            tester,
            includeHtml: true,
            htmlListingSize: maxSftpHtmlPreviewBytes + 1,
            initialPath: '/home/demo/index.html',
            previewHtmlByDefault: true,
          );
          expect(find.textContaining('too large to preview'), findsOneWidget);
          expect(platform.controllers, isEmpty);
          expect(host.opened, isEmpty);
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets(
      'accepting the preview offer changes later opens but keeps Edit available',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final host = await _pumpMarkdownBrowser(tester, includeHtml: true);
          await tester.tap(find.text('index.html'));
          await tester.pumpAndSettle();
          expect(find.text('Preview HTML by default?'), findsNothing);
          await tester.tap(findTooltip('Preview'));
          await tester.pumpAndSettle();
          expect(find.text('Preview HTML by default?'), findsOneWidget);
          await tester.tap(find.text('Enable for all'));
          await tester.pumpAndSettle();
          expect(find.text('Preview HTML by default?'), findsNothing);
          expect(platform.controllers, hasLength(1));
          final container = ProviderScope.containerOf(
            tester.element(find.byType(SftpScreen, skipOffstage: false)),
          );
          expect(
            await container
                .read(settingsServiceProvider)
                .getBool(SettingKeys.sftpPreviewHtmlByDefault),
            isTrue,
          );
          await tester.tap(findTooltip('Close editor'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('index.html'));
          await tester.pumpAndSettle();
          expect(find.byType(RemoteTextEditorScreen), findsNothing);
          expect(find.byType(RemoteHtmlPreview), findsOneWidget);
          expect(find.text('Preview HTML by default?'), findsNothing);
          expect(platform.controllers, hasLength(2));
          expect(host.opened, ['/home/demo/index.html']);
          await tester.tap(findTooltip('Close'));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('More actions for index.html'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Edit'));
          await tester.pumpAndSettle();
          expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
          expect(platform.controllers, hasLength(2));
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets('dismissing the file menu preview offer keeps source first', (
      tester,
    ) async {
      await PreviewWebView().run(() async {
        await _pumpMarkdownBrowser(tester, includeHtml: true);
        await tester.tap(findTooltip('More actions for index.html'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Preview HTML'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Dismiss offer'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Reload'));
        await tester.pumpAndSettle();
        expect(find.text('Preview HTML by default?'), findsNothing);
        await tester.tap(findTooltip('Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('index.html'));
        await tester.pumpAndSettle();
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        await _tearDownMarkdownBrowser(tester);
      });
    });

    testWidgets(
      'a saved HTML preview default still opens source without a WebView',
      (tester) async {
        await _pumpMarkdownBrowser(
          tester,
          includeHtml: true,
          previewHtmlByDefault: true,
          initialPath: '/home/demo/index.html',
        );
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(findTooltip('Preview'), findsNothing);
        expect(find.byType(RemoteHtmlPreview), findsNothing);
        await _tearDownMarkdownBrowser(tester);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    for (final forceEdit in [false, true]) {
      testWidgets(
        'requested HTML honors the saved default with openInEditor=$forceEdit',
        (tester) async {
          final platform = PreviewWebView();
          await platform.run(() async {
            await _pumpMarkdownBrowser(
              tester,
              includeHtml: true,
              initialPath: '/home/demo/index.html',
              previewHtmlByDefault: true,
              openInEditor: forceEdit,
            );
            expect(
              find.byType(RemoteTextEditorScreen),
              forceEdit ? findsOneWidget : findsNothing,
            );
            expect(
              find.byType(RemoteHtmlPreview),
              forceEdit ? findsNothing : findsOneWidget,
            );
            expect(find.text('Preview HTML by default?'), findsNothing);
            await _tearDownMarkdownBrowser(tester);
          });
        },
      );
    }

    testWidgets(
      'HTML links from Markdown use the saved default and keep the anchor',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final host = await _pumpMarkdownBrowser(
            tester,
            readme: '[Guide](docs/page.HTM#intro)',
            previewHtmlByDefault: true,
          );
          host.file('/home/demo/docs/page.HTM', utf8.encode('<p>Guide</p>'));
          await _openReadme(tester);
          await _tapLink(tester, 'Guide');
          final page = platform.controllers.single.requests.single;
          expect(page.fragment, 'intro');
          expect(
            tester
                .widget<RemoteHtmlPreview>(find.byType(RemoteHtmlPreview))
                .remotePath,
            '/home/demo/docs/page.HTM',
          );
          expect(find.text('Preview HTML by default?'), findsNothing);
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets(
      'Preview HTML supports scripts and editing linked pages in the same site',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final host = await _pumpMarkdownBrowser(tester, includeHtml: true);
          host.file('/home/demo/docs/page.htm', utf8.encode('<p>Page</p>'));
          await tester.tap(findTooltip('More actions for index.html'));
          await tester.pumpAndSettle();
          expect(find.text('Edit'), findsOneWidget);
          await tester.tap(find.text('Preview HTML'));
          await tester.pumpAndSettle();
          expect(find.byType(RemoteHtmlPreview), findsOneWidget);
          final browser = platform.controllers.single;
          final entry = browser.requests.single;
          expect(entry.pathSegments.last, 'index.html');
          expect(browser.mode, JavaScriptMode.unrestricted);
          final next = entry.resolve('docs/page.htm#one');
          for (final url in [
            'file:///tmp/file',
            'content://device/path',
            next.toString(),
          ]) {
            final decision = await browser.delegate.navigate(
              NavigationRequest(url: url, isMainFrame: true),
            );
            expect(
              decision,
              url == next.toString()
                  ? NavigationDecision.navigate
                  : NavigationDecision.prevent,
            );
          }
          await browser.loadRequest(LoadRequestParams(uri: next));
          await tester.pumpAndSettle();
          expect(find.text('page.htm'), findsOneWidget);
          await tester.tap(findTooltip('Edit source'));
          await tester.pumpAndSettle();
          expect(findTooltip('Edit /home/demo/docs/page.htm'), findsOneWidget);
          expect(platform.controllers, hasLength(1));
          await tester.tap(findTooltip('Preview'));
          await tester.pumpAndSettle();
          final draft = platform.controllers.last.requests.single;
          expect(draft.pathSegments.skip(1), ['docs', 'page.htm']);
          await tester.tap(findTooltip('Close editor'));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Back'));
          await tester.pumpAndSettle();
          expect(browser.requests.single, entry);
          await tester.tap(findTooltip('Reload'));
          await tester.pumpAndSettle();
          expect(browser.reloads, 1);
          await tester.tap(findTooltip('Close'));
          await tester.pumpAndSettle();
          expect(browser.requests.last.toString(), 'about:blank');
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets(
      'paged HTML previews the full draft and restores the current page',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          final original =
              '<html>\r\n${'<p>Large document</p>\r\n' * 50000}</html>';
          final host = await _pumpMarkdownBrowser(
            tester,
            includeHtml: true,
            html: original,
          );

          await tester.tap(find.text('index.html'));
          await tester.pumpAndSettle();
          expect(findTooltip('Next page'), findsOneWidget);
          expect(findTooltip('Preview'), findsOneWidget);
          expect(platform.controllers, isEmpty);

          final editor = tester.widget<RemoteTextEditorScreen>(
            find.byType(RemoteTextEditorScreen),
          );
          final first = editor.controller.text;
          editor.controller.text = '<!-- first -->$first';
          await tester.tap(findTooltip('Next page'));
          await tester.pumpAndSettle();
          final second = editor.controller.text;
          editor.controller.text = '<!-- second -->$second';
          await tester.pump();
          await tester.tap(findTooltip('Preview'));
          await tester.pumpAndSettle();

          final preview = tester.widget<RemoteHtmlPreview>(
            find.byType(RemoteHtmlPreview),
          );
          expect(
            preview.draft,
            '<!-- first -->$first<!-- second -->${original.substring(first.length)}',
          );
          expect(host.opened, ['/home/demo/index.html']);

          // A selection-only rebuild must not remount the keyed browser.
          editor.controller.selection = const TextSelection.collapsed(
            offset: 3,
          );
          await tester.pumpAndSettle();
          expect(platform.controllers, hasLength(1));
          await tester.tap(findTooltip('Show source'));
          await tester.pumpAndSettle();
          expect(find.textContaining('Page 2 of'), findsOneWidget);
          expect(editor.controller.text, '<!-- second -->$second');
          expect(editor.controller.selection.extentOffset, 3);

          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets(
      'tapping HTML opens source before previewing an unsaved draft',
      (tester) async {
        final platform = PreviewWebView();
        await platform.run(() async {
          await _pumpMarkdownBrowser(tester, includeHtml: true);
          await tester.tap(find.text('index.html'));
          await tester.pumpAndSettle();
          expect(platform.controllers, isEmpty);
          expect(find.byType(RemoteHtmlPreview), findsNothing);
          final editor = tester.widget<RemoteTextEditorScreen>(
            find.byType(RemoteTextEditorScreen),
          );
          expect(editor.controller.text, '<p>Hello</p>');
          editor.controller.text = '<h1>Draft</h1>';
          await tester.pump();
          await tester.tap(findTooltip('Preview'));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<RemoteHtmlPreview>(find.byType(RemoteHtmlPreview))
                .draft,
            editor.controller.text,
          );
          await tester.tap(findTooltip('Show source'));
          await tester.pumpAndSettle();
          expect(editor.controller.text, '<h1>Draft</h1>');
          expect(
            platform.controllers.single.requests.last.toString(),
            'about:blank',
          );
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets(
      'requested HTML paths show source and external links require a choice',
      (tester) async {
        final previous = UrlLauncherPlatform.instance;
        final launcher = _LinkLauncher();
        UrlLauncherPlatform.instance = launcher;
        addTearDown(() => UrlLauncherPlatform.instance = previous);
        final platform = PreviewWebView();
        await platform.run(() async {
          await _pumpMarkdownBrowser(
            tester,
            includeHtml: true,
            initialPath: '/home/demo/index.html',
          );
          expect(platform.controllers, isEmpty);
          expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
          await tester.tap(findTooltip('Preview'));
          await tester.pumpAndSettle();
          final controller = platform.controllers.single;
          expect(controller.mode, JavaScriptMode.unrestricted);
          const url = 'https://example.org/page?q=one';
          for (final action in ['Cancel', 'Open']) {
            expect(
              await controller.delegate.navigate(
                const NavigationRequest(url: url, isMainFrame: true),
              ),
              NavigationDecision.prevent,
            );
            await tester.pumpAndSettle();
            expect(find.text(url), findsOneWidget);
            expect(launcher.opened, isEmpty);
            // An empty folder offers them as well, behind the sheet.
            await tester.tap(find.text(action).last);
            await tester.pumpAndSettle();
          }
          expect(launcher.opened, [url]);
          expect(launcher.mode, PreferredLaunchMode.externalApplication);
          await _tearDownMarkdownBrowser(tester);
        });
      },
    );

    testWidgets('Markdown links preserve anchors in the HTML browser', (
      tester,
    ) async {
      final platform = PreviewWebView();
      await platform.run(() async {
        await _pumpMarkdownBrowser(
          tester,
          readme: '[Open page](index.html#intro)',
          includeHtml: true,
        );
        await _openReadme(tester);
        await _tapLink(tester, 'Open page');
        expect(platform.controllers, isEmpty);
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        await tester.tap(findTooltip('Preview'));
        await tester.pumpAndSettle();
        expect(platform.controllers.single.requests.single.fragment, 'intro');
        await _tearDownMarkdownBrowser(tester);
      });
    });
  });

  group('SFTP Markdown documents', () {
    setUpAll(() {
      registerFallbackValue(SftpFileOpenMode.read);
      registerFallbackValue(SftpFileAttrs());
    });

    testWidgets(
      'tapping a Markdown file opens it rendered, not in the editor',
      (tester) async {
        final host = await _pumpMarkdownBrowser(tester);

        await _openReadme(tester);

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(find.text('Project'), findsOneWidget);
        expect(find.text('# Project'), findsNothing);
        expect(find.text('~'), findsOneWidget, reason: 'the running head');
        expect(host.opened, ['/home/demo/README.md']);

        await tester.tap(findTooltip('Close'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
        expect(find.text('README.md'), findsOneWidget);
        await _tearDownMarkdownBrowser(tester);
      },
    );

    testWidgets('opens large Markdown as paged source without rendering it', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme: '# Heading\n' * 110000,
      );
      await tester.tap(find.text('README.md'));
      await tester.pumpAndSettle();
      expect(host.opened, ['/home/demo/README.md']);
      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
      expect(findTooltip('Preview'), findsNothing);
      expect(findTooltip('Next page'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('the options sheet offers View for Markdown files only', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);

      await tester.tap(findTooltip('More actions for notes.txt'));
      await tester.pumpAndSettle();
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('View'), findsNothing);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('More actions for README.md'));
      await tester.pumpAndSettle();
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('View'), findsOneWidget);

      await tester.tap(find.text('View'));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
      expect(find.text('Project'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a link to another Markdown file opens it with a Back button', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await _tapLink(tester, 'the guide');

      // The first document stays beneath the second, offstage.
      expect(
        find.byType(RemoteMarkdownViewerScreen, skipOffstage: false),
        findsNWidgets(2),
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('guide.md'),
        ),
        findsOneWidget,
      );
      expect(find.text('Guide'), findsOneWidget);
      expect(find.text('~/docs'), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);
      expect(findTooltip('Close'), findsNothing);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
      expect(find.text('Project'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a link to a folder returns to the browser and lists it', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await _tapLink(tester, 'the docs folder');

      expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
      expect(find.text('guide.md'), findsOneWidget);
      expect(find.text('shot.png'), findsOneWidget);
      expect(find.text('README.md'), findsNothing);
      verify(() => host.sftp.listdir('/home/demo/docs')).called(1);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a folder link from a linked document closes both', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);
      await _tapLink(tester, 'the guide');
      expect(
        find.byType(RemoteMarkdownViewerScreen, skipOffstage: false),
        findsNWidgets(2),
      );

      await _tapLink(tester, 'browse this folder');

      expect(
        find.byType(RemoteMarkdownViewerScreen, skipOffstage: false),
        findsNothing,
      );
      expect(find.text('guide.md'), findsOneWidget);
      expect(find.text('README.md'), findsNothing);
      verify(() => host.sftp.listdir('/home/demo/docs')).called(1);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a folder link in the editor preview keeps the editor open', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);
      await tester.tap(find.widgetWithText(TextButton, 'Edit'));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Preview'));
      await tester.pumpAndSettle();

      await _tapLink(tester, 'the docs folder');

      expect(
        find.text('Close the editor to open "~/docs" in the browser'),
        findsOneWidget,
      );
      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a link to a missing file says nothing is there', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await _tapLink(tester, 'a missing page');

      expect(find.text('Nothing at "missing.md" on this host'), findsOneWidget);
      expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a /-rooted link missing on the host opens from the git root', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      host.directory('/home/demo/.git', const []);
      await _openReadme(tester);

      await _tapLink(tester, 'the rooted guide');

      // The first document stays beneath the second, offstage.
      expect(
        find.byType(RemoteMarkdownViewerScreen, skipOffstage: false),
        findsNWidgets(2),
      );
      expect(find.text('Guide'), findsOneWidget);
      verify(() => host.sftp.stat('/docs/guide.md')).called(1);
      expect(host.opened.last, '/home/demo/docs/guide.md');
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a /-rooted link with no git root says nothing is there', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await _tapLink(tester, 'the rooted guide');

      expect(
        find.text('Nothing at "../../docs/guide.md" on this host'),
        findsOneWidget,
      );
      expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a link to an image previews it like a tap in the browser', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await _tapLink(tester, 'the screenshot');

      expect(find.text('/home/demo/docs/shot.png'), findsOneWidget);
      expect(host.opened.last, '/home/demo/docs/shot.png');
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('images in the document load over SFTP', (tester) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme: '# Project\n\n![The screenshot](docs/shot.png)\n',
      );

      await _openReadme(tester);

      expect(host.opened, ['/home/demo/README.md', '/home/demo/docs/shot.png']);
      expect(find.byType(Image), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('Edit opens the editor with a Markdown preview', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(tester);
      await _openReadme(tester);

      await tester.tap(find.widgetWithText(TextButton, 'Edit'));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      expect(findTooltip('Edit /home/demo/README.md'), findsOneWidget);
      expect(host.opened, ['/home/demo/README.md', '/home/demo/README.md']);

      await tester.tap(findTooltip('Preview'));
      await tester.pumpAndSettle();

      expect(findTooltip('Edit /home/demo/README.md'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(RemoteTextEditorScreen),
          matching: find.text('Project'),
        ),
        findsOneWidget,
      );

      await tester.tap(findTooltip('Close editor'));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteTextEditorScreen), findsNothing);
      expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
      // Nothing was saved, so the viewer did not read the file again.
      expect(host.opened, hasLength(2));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a refresh reads the document\'s images again', (tester) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme: '# Project\n\nFirst paragraph.\n\n![shot](docs/shot.png)\n',
      );
      await _openReadme(tester);
      const shot = '/home/demo/docs/shot.png';
      expect(host.opened.where((path) => path == shot), hasLength(1));

      await tester.fling(
        find.text('First paragraph.'),
        const Offset(0, 400),
        1000,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(host.opened.where((path) => path == shot), hasLength(2));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('closing an editor-only preview forgets its images', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme: '# Project\n\n![shot](docs/shot.png)\n',
      );
      const shot = '/home/demo/docs/shot.png';

      for (var round = 1; round <= 2; round++) {
        await tester.tap(findTooltip('More actions for README.md'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Preview'));
        await tester.pumpAndSettle();
        expect(host.opened.where((path) => path == shot), hasLength(round));

        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
      }
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a stalled image read gives its load slot back', (
      tester,
    ) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme:
            '# Project\n\n'
            '![a](docs/s1.png) ![b](docs/s2.png) '
            '![c](docs/s3.png) ![d](docs/s4.png)\n\n'
            '![shot](docs/shot.png)\n',
      );
      for (var i = 1; i <= 4; i++) {
        when(() => host.sftp.open('/home/demo/docs/s$i.png'))
            .thenAnswer((_) => Completer<SftpFile>().future);
      }
      const shot = '/home/demo/docs/shot.png';

      await _openReadme(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(host.opened, isNot(contains(shot)));

      await tester.pump(const Duration(seconds: 30));
      await tester.pump();
      expect(host.opened, contains(shot));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('images arrive over a link that needs minutes for them', (
      tester,
    ) async {
      final host = InMemorySftpClient();
      for (var i = 1; i <= 5; i++) {
        host.writeFile('/home/demo/s$i.png', _picture(1024));
      }
      host.writeFile(
        '/home/demo/README.md',
        utf8.encode([for (var i = 1; i <= 5; i++) '![s$i](s$i.png)'].join(' ')),
      );
      await _pumpSlowMarkdownBrowser(tester, host);
      await tester.pump(const Duration(seconds: 60));
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
      await tester.pump(const Duration(seconds: 25));
      await tester.pump();
      expect(find.byType(Image), findsNWidgets(5));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('images fail half a minute after the host fell silent', (
      tester,
    ) async {
      final host = InMemorySftpClient();
      for (var i = 1; i <= 4; i++) {
        host.writeFile('/home/demo/s$i.png', _picture(4096));
      }
      host.writeFile(
        '/home/demo/README.md',
        utf8.encode([for (var i = 1; i <= 4; i++) '![s$i](s$i.png)'].join(' ')),
      );
      final server = await _pumpSlowMarkdownBrowser(tester, host);
      await tester.pump(const Duration(seconds: 40));
      server.silent = true;
      await _untilSilent(tester, server, const Duration(seconds: 29));
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.byIcon(Icons.broken_image_outlined), findsNWidgets(4));
      // The host doesn't answer the closing of the files either.
      await tester.pump(const Duration(seconds: 31));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('returning to source stops downloads for the editor preview', (
      tester,
    ) async {
      final host = InMemorySftpClient()
        ..writeFile('/home/demo/a.png', _picture(4096))
        ..writeFile('/home/demo/README.md', utf8.encode('![a](a.png)'));
      final server = await _pumpSlowMarkdownBrowser(tester, host, edit: true);
      await tester.pump(const Duration(seconds: 5));
      expect(server.disk.openFiles, greaterThan(0));
      await tester.tap(findTooltip('Show source'));
      await _settleSlowly(tester);
      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      final before = server.disk.requests;
      await tester.pump(const Duration(minutes: 2));
      expect(server.disk.openFiles, 0);
      expect(server.disk.requests - before, lessThan(20));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('closing a document stops loading its images', (tester) async {
      final host = InMemorySftpClient()
        ..writeFile('/home/demo/a.png', _picture(4096))
        ..writeFile('/home/demo/b.png', _picture(4096))
        ..writeFile(
          '/home/demo/README.md',
          utf8.encode('![a](a.png) ![b](b.png)'),
        );
      final server = await _pumpSlowMarkdownBrowser(tester, host);
      await tester.pump(const Duration(seconds: 5));
      await tester.tap(findTooltip('Close'));
      await _settleSlowly(tester);
      expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
      final before = server.disk.requests;
      await tester.pump(const Duration(minutes: 5));
      expect(server.disk.openFiles, 0);
      // Both files take 128 requests. What was sent for them is still answered.
      expect(server.disk.requests - before, lessThan(40));
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('a document keeps its images when one it links to closes', (
      tester,
    ) async {
      final host = InMemorySftpClient()
        ..writeFile('/home/demo/a.png', _picture(1024))
        ..writeFile('/home/demo/b.png', _picture(4096))
        ..writeFile(
          '/home/demo/README.md',
          utf8.encode('![a](a.png)\n\n[the guide](guide.md)\n'),
        )
        ..writeFile(
          '/home/demo/guide.md',
          utf8.encode('First paragraph.\n\n![a](a.png) ![b](b.png)\n'),
        );
      final server = await _pumpSlowMarkdownBrowser(tester, host);
      await tester.tapOnText(find.textRange.ofSubstring('the guide'));
      for (var i = 0; i < 10; i++) {
        await _settleSlowly(tester);
      }
      expect(find.text('First paragraph.'), findsOneWidget);
      await tester.fling(
        find.text('First paragraph.'),
        const Offset(0, 400),
        1000,
      );
      for (var i = 0; i < 10; i++) {
        await _settleSlowly(tester);
      }
      await tester.tap(find.byType(BackButton));
      await _settleSlowly(tester);
      expect(find.text('First paragraph.'), findsNothing);
      await tester.pump(const Duration(seconds: 60));
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
      expect(server.disk.openFiles, 0);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('an image that waits for a load slot comes for the document '
        'that shows it next', (tester) async {
      final host = await _pumpMarkdownBrowser(
        tester,
        readme:
            '[the guide](docs/guide.md)\n\n'
            '![a](docs/s1.png) ![b](docs/s2.png) '
            '![c](docs/s3.png) ![d](docs/s4.png)\n',
      );
      host.file(
        '/home/demo/docs/guide.md',
        utf8.encode('# Guide\n\n![shot](shot.png)\n'),
      );
      for (var i = 1; i <= 4; i++) {
        when(() => host.sftp.open('/home/demo/docs/s$i.png'))
            .thenAnswer((_) => Completer<SftpFile>().future);
      }
      const shot = '/home/demo/docs/shot.png';

      await _openReadme(tester);
      await _tapLink(tester, 'the guide');
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await _tapLink(tester, 'the guide');
      expect(host.opened, isNot(contains(shot)));

      await tester.pump(const Duration(seconds: 31));
      await tester.pump();
      expect(host.opened, contains(shot));
      expect(find.byType(Image), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('the folder filter searches beyond the browser filter', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1120, 800);
      addTearDown(tester.view.reset);
      await _pumpMarkdownBrowser(tester, readme: '# Overview');
      await tester.tap(findTooltip('Show filter bar'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'README');
      await tester.pumpAndSettle();
      expect(find.text('notes.txt'), findsNothing);
      await tester.tap(find.text('README.md', findRichText: true));
      await tester.pumpAndSettle();
      final pane = find.byKey(const ValueKey('sftp-siblings'));
      await tester.tap(
        find.descendant(of: pane, matching: findTooltip('Filter files')),
      );
      await tester.pumpAndSettle();
      final filter = find.descendant(
        of: pane,
        matching: find.byType(TextField),
      );
      await tester.enterText(filter, 'notes');
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: pane,
          matching: findTooltip('More actions for notes.txt'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: pane,
          matching: findTooltip('More actions for README.md'),
        ),
        findsNothing,
      );
      await tester.tap(findTooltip('Back to file browser'));
      await tester.pumpAndSettle();
      expect(findTooltip('More actions for notes.txt'), findsNothing);
      expect(findTooltip('More actions for README.md'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('the last folder action scrolls above the tablet keyboard', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1120, 640);
      addTearDown(tester.view.reset);
      await _pumpMarkdownBrowser(tester, readme: '# Overview', extraFiles: 20);
      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();
      final pane = find.byKey(const ValueKey('sftp-siblings'));
      await tester.tap(
        find.descendant(of: pane, matching: findTooltip('Filter files')),
      );
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      final list = find.descendant(of: pane, matching: find.byType(ListView));
      await tester.drag(list, const Offset(0, -1800));
      await tester.pumpAndSettle();
      final menu = find.descendant(
        of: pane,
        matching: findTooltip('More actions for z19.txt'),
      );
      expect(tester.getBottomLeft(menu).dy, lessThanOrEqualTo(340));
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets(
      'the folder pane keeps the same draft through resize and only switches after discard',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1120, 800);
        addTearDown(tester.view.reset);
        await _pumpMarkdownBrowser(tester, readme: '# Overview');
        await tester.tap(find.text('notes.txt'));
        await tester.pumpAndSettle();
        final pane = find.byKey(const ValueKey('sftp-siblings'));
        final editor = find.byType(RemoteTextEditorScreen);
        expect(pane, findsOneWidget);
        expect(
          tester.getRect(pane).right,
          lessThanOrEqualTo(tester.getRect(editor).left),
        );
        final controller =
            tester.widget<RemoteTextEditorScreen>(editor).controller
              ..value = const TextEditingValue(
                text: 'draft',
                selection: TextSelection.collapsed(offset: 3),
              );
        await tester.pump();
        tester.view.physicalSize = const Size(390, 780);
        await tester.pumpAndSettle();
        expect(pane, findsNothing);
        expect(find.textContaining('Unsaved'), findsOneWidget);
        tester.view.physicalSize = const Size(1120, 800);
        await tester.pumpAndSettle();
        expect(
          tester.widget<RemoteTextEditorScreen>(editor).controller,
          same(controller),
        );
        expect(controller.text, 'draft');
        expect(controller.selection.baseOffset, 3);
        final next = find.descendant(
          of: pane,
          matching: find.text('README.md'),
        );
        await tester.tap(next);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keep editing'));
        await tester.pumpAndSettle();
        expect(controller.text, 'draft');
        expect(editor, findsOneWidget);
        await tester.tap(next);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
        expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
        expect(pane, findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(pane, findsNothing);
        expect(find.text('notes.txt'), findsOneWidget);
        await _tearDownMarkdownBrowser(tester);
      },
    );

    testWidgets(
      'wide file actions clear the list and folder navigation keeps a draft',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1120, 700);
        addTearDown(tester.view.reset);
        final host = await _pumpMarkdownBrowser(tester, readme: '# Overview');
        final add = findTooltip('Add to folder');
        expect(add.hitTestable(), findsOneWidget);
        expect(
          tester.getBottomLeft(add).dy,
          lessThan(tester.getTopLeft(find.text('docs')).dy),
        );
        await tester.tap(find.text('notes.txt'));
        await tester.pumpAndSettle();
        final editor = find.byType(RemoteTextEditorScreen);
        final controller =
            tester.widget<RemoteTextEditorScreen>(editor).controller
              ..text = 'preserve this draft';
        await tester.pump();
        await tester.tap(find.text('docs'));
        await tester.pumpAndSettle();
        expect(find.text('guide.md'), findsOneWidget);
        expect(
          tester.widget<RemoteTextEditorScreen>(editor).controller,
          same(controller),
        );
        await tester.tap(findTooltip('Refresh folder'));
        await tester.pumpAndSettle();
        verify(() => host.sftp.listdir('/home/demo/docs')).called(2);
        await tester.tap(findTooltip('Parent folder'));
        await tester.pumpAndSettle();
        final options = findTooltip('More actions for README.md');
        expect(options.hitTestable(), findsOneWidget);
        await tester.tap(options);
        await tester.pumpAndSettle();
        expect(find.text('Download'), findsOneWidget);
        expect(find.text('Rename'), findsOneWidget);
        expect(find.text('Delete'), findsOneWidget);
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keep editing'));
        await tester.pumpAndSettle();
        expect(controller.text, 'preserve this draft');
        expect(host.opened, isNot(contains('/home/demo/README.md')));
        await tester.tap(options);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<RemoteTextEditorScreen>(editor).fileName,
          'README.md',
        );
        expect(host.opened.last, '/home/demo/README.md');
        await _tearDownMarkdownBrowser(tester);
      },
    );

    testWidgets('opening a sibling from another folder resolves its own path', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1024, 800);
      addTearDown(tester.view.reset);
      final host = await _pumpMarkdownBrowser(tester, readme: '# Overview');
      await _openReadme(tester);
      verifyNever(() => host.sftp.listdir('/home/demo/docs'));
      await tester.tap(find.text('docs'));
      await tester.pumpAndSettle();
      expect(find.text('Overview'), findsOneWidget);
      await tester.tap(find.text('guide.md'));
      await tester.pumpAndSettle();
      expect(host.opened.last, '/home/demo/docs/guide.md');
      expect(find.byKey(const ValueKey('sftp-siblings')), findsOneWidget);
      await tester.tap(findTooltip('Back to file browser'));
      await tester.pumpAndSettle();
      expect(find.text('guide.md'), findsOneWidget);
      expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets(
      'Edit from Markdown keeps the folder, Back returns to the preview, and a sibling replaces both',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1120, 790);
        addTearDown(tester.view.reset);
        final host = await _pumpMarkdownBrowser(tester, readme: '# Overview');
        await _openReadme(tester);
        final pane = find.byKey(const ValueKey('sftp-siblings'));
        final editor = find.byType(RemoteTextEditorScreen);
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        expect(editor, findsOneWidget);
        expect(pane, findsOneWidget);
        await tester.tap(find.text('docs'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        expect(find.byType(RemoteMarkdownViewerScreen), findsOneWidget);
        expect(find.text('guide.md'), findsOneWidget);
        await tester.tap(findTooltip('Parent folder'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        final controller =
            tester.widget<RemoteTextEditorScreen>(editor).controller
              ..text = 'unsaved draft';
        await tester.pump();
        final next = find.descendant(
          of: pane,
          matching: find.text('notes.txt'),
        );
        await tester.tap(next);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keep editing'));
        await tester.pumpAndSettle();
        expect(controller.text, 'unsaved draft');
        expect(host.opened, isNot(contains('/home/demo/notes.txt')));
        await tester.tap(next);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<RemoteTextEditorScreen>(editor).fileName,
          'notes.txt',
        );
        expect(pane, findsOneWidget);
        await tester.tap(findTooltip('Back to file browser'));
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
        expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
        expect(pane, findsNothing);
        expect(findTooltip('Add to folder'), findsOneWidget);
        await _tearDownMarkdownBrowser(tester);
      },
    );

    testWidgets('opens selection and view options without entering a filter', (
      tester,
    ) async {
      await _pumpMarkdownBrowser(tester);
      await tester.tap(findTooltip('Folder options'));
      await tester.pumpAndSettle();
      expect(find.text('Sort and view'), findsOneWidget);
      await tester.tap(find.text('Select files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();
      expect(find.byType(RemoteTextEditorScreen), findsNothing);
      expect(find.text('1 file selected'), findsOneWidget);
      await _tearDownMarkdownBrowser(tester);
    });

    testWidgets('editing a text file has no Preview toggle', (tester) async {
      await _pumpMarkdownBrowser(tester);

      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      expect(findTooltip('Preview'), findsNothing);
      await _tearDownMarkdownBrowser(tester);
    });
  });
}
