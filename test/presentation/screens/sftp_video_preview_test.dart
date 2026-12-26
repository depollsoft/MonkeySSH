import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/sftp_video_stream.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/widgets/full_screen_video.dart';
import 'package:video_player/video_player.dart';

import '../../helpers/in_memory_sftp.dart';
import '../../helpers/tooltip_finder.dart';

class _Player extends ValueNotifier<VideoPlayerValue>
    implements VideoPlayerController {
  _Player(this.uri, {this.fails = false})
    : super(const VideoPlayerValue.uninitialized());

  final Uri uri;
  final bool fails;
  final seeks = <Duration>[];
  bool disposed = false;
  bool hangsOnDispose = false;
  bool failsToSeek = false;

  /// Holds seeks open while set.
  Completer<void>? holdSeek;

  @override
  int get playerId => VideoPlayerController.kUninitializedPlayerId;

  /// Holds the start of the player while set.
  Completer<void>? holdInitialize;

  @override
  Future<void> initialize() async {
    await holdInitialize?.future;
    if (disposed) return;
    if (fails) throw Exception('codec');
    value = value.copyWith(
      duration: const Duration(minutes: 2),
      size: const Size(1920, 1080),
      isInitialized: true,
    );
  }

  /// Holds the replies to play while set.
  Completer<void>? holdPlay;

  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true);
    await holdPlay?.future;
  }

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    if (failsToSeek) throw PlatformException(code: 'seek');
    await holdSeek?.future;
    if (disposed) return;
    value = value.copyWith(
      position: position,
      isCompleted: position == value.duration,
    );
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    super.dispose();
    if (hangsOnDispose) await Completer<void>().future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The cached video, read when the test says so.
class _LocalFile extends Fake implements File {
  // Created by the test, not by setUp, so that it completes on the fake clock.
  late final bytes = Completer<Uint8List>();

  @override
  String get path => 'build/sftp-video-preview-test/none.mp4';

  @override
  Future<int> length() async => 10;

  @override
  Future<Uint8List> readAsBytes() => bytes.future;

  @override
  Future<File> delete({bool recursive = false}) async => this;
}

class _SavePicker extends FilePickerPlatform {
  int shown = 0;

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
    shown++;
    return null;
  }
}

class _Source implements RemoteVideoSource {
  int port = 1;
  bool serving = true;
  bool closed = false;
  Object? reconnectError;
  final reconnects = <SftpClient>[];
  Completer<void>? holdReconnect;
  Completer<void>? holdRestart;
  int restarts = 0;
  Completer<void>? download;
  RemoteFileDownloadCancelToken? cancelToken;
  void Function(int bytes)? onProgress;

  @override
  final ValueNotifier<Object?> failure = ValueNotifier(null);

  @override
  bool isComplete = false;

  @override
  final _LocalFile localFile = _LocalFile();

  @override
  int get sizeBytes => 2048;

  @override
  Uri get uri => Uri.parse('http://127.0.0.1:$port/token/video.mp4');

  @override
  Future<File> complete({
    void Function(int bytes)? onProgress,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    this
      ..onProgress = onProgress
      ..cancelToken = cancelToken;
    await (download = Completer<void>()).future;
    return localFile;
  }

  bool fast = true;
  final waits = <({double from, Duration remaining, Completer<void> ready})>[];
  int stops = 0;

  @override
  bool keepsUp({required double from, required Duration remaining}) => fast;

  @override
  Future<void> loadAhead({required double from, required Duration remaining}) {
    waits.add((from: from, remaining: remaining, ready: Completer()));
    return waits.last.ready.future;
  }

  @override
  void stopLoadingAhead() => stops++;

  @override
  Future<bool> isServing() async => serving;

  @override
  Future<void> restart() async {
    restarts++;
    await holdRestart?.future;
    port++;
    serving = true;
  }

  @override
  Future<void> reconnect(SftpClient sftp) async {
    // ignore: only_throw_errors, a test error.
    if (reconnectError case final error?) throw error;
    reconnects.add(sftp);
    await holdReconnect?.future;
    failure.value = null;
    port++;
  }

  @override
  Future<void> close() async => closed = true;
}

void main() {
  late _Source source;
  late List<_Player> players;
  late List<Object?> opens;
  Object? openError;
  var playerFails = false;
  var downloads = 0;
  Completer<void>? holdClient;
  late List<Object?> clients;
  void Function(_Player player)? onPlayer;

  setUp(() {
    source = _Source();
    players = [];
    opens = [];
    openError = null;
    playerFails = false;
    downloads = 0;
    clients = [];
    holdClient = null;
    onPlayer = null;
  });

  Future<void> pump(WidgetTester tester, {bool pushed = false}) async {
    final navigator = GlobalKey<NavigatorState>();
    final preview = buildRemoteVideoPreviewForTesting(
      fileName: 'demo.mp4',
      remotePath: '/home/demo/demo.mp4',
      openSource: (failure) async {
        opens.add(failure);
        // ignore: only_throw_errors, a test error.
        if (openError case final error?) throw error;
        return source;
      },
      openSftp: (failure) async {
        clients.add(failure);
        await holdClient?.future;
        return InMemorySftpClient();
      },
      onDownload: () => downloads++,
      controllerFactory: (uri) {
        players.add(_Player(uri, fails: playerFails));
        onPlayer?.call(players.last);
        return players.last;
      },
    );
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navigator,
          home: pushed ? const Text('Browser') : preview,
        ),
      ),
    );
    if (pushed) {
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => preview),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump();
    await tester.pump();
  }

  Future<void> play(WidgetTester tester) async {
    if (players.last.value.isPlaying) return;
    await tester.tap(findTooltip('Play'));
    await tester.pump();
  }

  void move(WidgetTester tester, List<AppLifecycleState> states) =>
      states.forEach(tester.binding.handleAppLifecycleStateChanged);

  const leave = [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ];
  const comeBack = [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ];

  for (final phase in ['initialize', 'seek']) {
    for (final leaves in [true, false]) {
      testWidgets('a player held in $phase goes away at once when '
          '${leaves ? 'the page closes' : 'the connection breaks'}', (
        tester,
      ) async {
        final hold = Completer<void>();
        final seeks = phase == 'seek';
        if (!seeks) onPlayer = (player) => player.holdInitialize = hold;
        await pump(tester, pushed: true);
        if (seeks) {
          // Only a video that starts again seeks while it starts.
          players.single.value = players.single.value.copyWith(
            position: const Duration(seconds: 40),
          );
          source.failure.value = const SocketException('gone');
          await tester.pump();
          onPlayer = (player) => player.holdSeek = hold;
          await tester.tap(find.text('Try again'));
          await tester.pump();
          await tester.pump();
          expect(players.last.seeks, [const Duration(seconds: 40)]);
        }
        final player = players.last;
        expect(player.disposed, isFalse);
        if (leaves) {
          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(find.text('Browser'), findsOneWidget);
        } else {
          source.failure.value = const SocketException('gone again');
          await tester.pump();
          expect(find.text('Try again'), findsOneWidget);
        }
        expect(player.disposed, isTrue);
        hold.complete();
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('a lost connection keeps the video and offers to go on', (
    tester,
  ) async {
    await pump(tester);
    final first = players.single;
    expect(first.uri, source.uri);
    await play(tester);
    await first.seekTo(const Duration(seconds: 42));
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump();
    // What had arrived is still playing.
    expect(find.byType(VideoWithBuffering), findsOneWidget);
    expect(first.disposed, isFalse);
    expect(
      find.textContaining('rest of the video cannot load'),
      findsOneWidget,
    );

    // The first try finds no connection either.
    source.reconnectError = const SocketException('Not connected');
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Could not load the video'), findsOneWidget);
    expect(first.disposed, isTrue);

    source.reconnectError = null;
    // Two taps before the next frame ask for one repair.
    await tester.tap(find.text('Try again'));
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(source.reconnects, hasLength(1));
    expect(find.textContaining('rest of the video cannot load'), findsNothing);
    expect(players, hasLength(2));
    expect(players.last.uri, source.uri);
    expect(players.last.value.position, const Duration(seconds: 42));
    expect(players.last.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(source.closed, isTrue);
  });

  testWidgets('full screen closes once the buffered part has played', (
    tester,
  ) async {
    await pump(tester);
    final player = players.single;
    await play(tester);
    await tester.tap(findTooltip('Full screen'));
    await tester.pumpAndSettle();
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(FullScreenVideoScreen), findsOneWidget);
    player.value = player.value.copyWith(isBuffering: true);
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenVideoScreen), findsNothing);
    expect(
      find.textContaining('rest of the video cannot load'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a video that does not open can be tried again', (tester) async {
    final failure = TimeoutException('stat');
    openError = failure;
    await pump(tester);
    expect(find.text('Could not load the video'), findsOneWidget);
    expect(players, isEmpty);
    openError = null;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    // The second try knows why the first failed, to replace a dead client.
    expect(opens, [null, failure]);
    expect(find.byType(VideoWithBuffering), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('returning to the app replaces a server the system closed', (
    tester,
  ) async {
    await pump(tester);
    await players.single.seekTo(const Duration(seconds: 9));
    for (final serving in [true, false]) {
      source.serving = serving;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      expect(players, hasLength(serving ? 1 : 2));
    }
    // Or the player notices first.
    source.serving = false;
    players.last.value = const VideoPlayerValue.erroneous('gone');
    await tester.pumpAndSettle();
    expect(players, hasLength(3));
    expect(find.text('Could not play video preview'), findsNothing);
    expect(players.last.uri.port, 3);
    expect(players.last.value.position, const Duration(seconds: 9));
    expect(players.last.value.isPlaying, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a spinner shows only while playback waits', (tester) async {
    await pump(tester);
    final player = players.single;
    final spinner = find.byType(CircularProgressIndicator);
    player.value = player.value.copyWith(isBuffering: true);
    await tester.pump();
    expect(spinner, findsNothing);
    await play(tester);
    expect(spinner, findsOneWidget);
    player.value = player.value.copyWith(isBuffering: false);
    await tester.pump();
    expect(spinner, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a video that loads again stays paused in the background', (
    tester,
  ) async {
    await pump(tester);
    await play(tester);
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump();
    final started = Completer<void>();
    onPlayer = (player) => player.holdPlay = started;
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump();
    expect(players.last.value.isPlaying, isTrue);
    move(tester, leave);
    await tester.pump();
    started.complete();
    await tester.pump();
    expect(players.last.value.isPlaying, isFalse);
    move(tester, comeBack);
    await tester.pump();
    expect(players.last.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('playing again from the end minds what happens meanwhile', (
    tester,
  ) async {
    await pump(tester);
    final player = players.single;
    await play(tester);
    await player.seekTo(player.value.duration);
    await player.pause();
    await tester.pump();
    player.holdSeek = Completer<void>();
    await play(tester);
    // Loading goes on while the player rewinds.
    player.value = player.value.copyWith(
      buffered: [DurationRange(Duration.zero, const Duration(seconds: 5))],
    );
    move(tester, leave);
    player.holdSeek!.complete();
    await tester.pump();
    expect(player.value.position, Duration.zero);
    expect(player.value.isPlaying, isFalse);
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failed player does not count as paused', (tester) async {
    await pump(tester);
    await play(tester);
    source.failure.value = SftpAbortError('SFTP channel closed');
    players.single.value = const VideoPlayerValue.erroneous('gone');
    await tester.pump();
    move(tester, leave);
    move(tester, comeBack);
    await tester.pump();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(players.last.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final action in ['stays', 'leaves']) {
    testWidgets('saving a video opens one picker if the page $action', (
      tester,
    ) async {
      final picker = _SavePicker();
      final previous = FilePickerPlatform.instance;
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = previous);
      playerFails = true;
      source.isComplete = true;
      await pump(tester, pushed: true);
      expect(tester.takeException(), isNotNull);
      await tester.tap(find.text('Save copy'));
      await tester.tap(find.text('Save copy'));
      source.download?.complete();
      await tester.pump();
      if (action == 'leaves') await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 20));
      source.localFile.bytes.complete(Uint8List(10));
      await tester.pump();
      expect(picker.shown, action == 'leaves' ? 0 : 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('one lost server is replaced once', (tester) async {
    await pump(tester);
    source.serving = false;
    // The player notices as the app comes back.
    players.single.value = const VideoPlayerValue.erroneous('gone');
    move(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pumpAndSettle();
    expect(source.restarts, 1);
    expect(players, hasLength(2));
    expect(players.last.disposed, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('saving without a connection points to Try again', (
    tester,
  ) async {
    playerFails = true;
    await pump(tester);
    expect(tester.takeException(), isNotNull);
    source.isComplete = true;
    await tester.tap(find.text('Save copy'));
    final failure = SftpAbortError('SFTP channel closed');
    source.failure.value = failure;
    source.download!.completeError(failure);
    await tester.pumpAndSettle();
    expect(find.textContaining('Tap Try again, then save'), findsOneWidget);
    expect(clients, isEmpty);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNotNull);
    expect(source.reconnects, hasLength(1));
    expect(find.text('Save copy'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a download that ends behind a prompt leaves the prompt', (
    tester,
  ) async {
    playerFails = true;
    await pump(tester);
    expect(tester.takeException(), isNotNull);
    await tester.tap(find.text('Save copy'));
    await tester.pumpAndSettle();
    final context = tester.element(find.text('Downloading video'));
    Object? answer = 'none';
    unawaited(
      showDialog<String>(
        context: context,
        builder: (_) => const Text('Allow signing?'),
      ).then((value) => answer = value),
    );
    await tester.pumpAndSettle();
    source.download!.completeError(SftpAbortError('closed'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Allow signing?'), findsOneWidget);
    expect(answer, 'none');
    expect(find.text('Downloading video', skipOffstage: false), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final repaired in [false, true]) {
    testWidgets(
      'leaving full screen ${repaired ? 'for a repair' : 'after a failure'} '
      'does not answer a prompt in front of it',
      (tester) async {
        await pump(tester, pushed: true);
        final player = players.single;
        await play(tester);
        await tester.tap(findTooltip('Full screen'));
        await tester.pumpAndSettle();
        var answered = false;
        unawaited(
          showDialog<bool>(
            context: tester.element(find.byType(FullScreenVideoScreen)),
            builder: (_) => const Text('Allow signing?'),
          ).then((_) => answered = true),
        );
        await tester.pumpAndSettle();
        if (repaired) {
          source.serving = false;
          move(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
        } else {
          source.failure.value = SftpAbortError('SFTP channel closed');
          player.value = player.value.copyWith(isBuffering: true);
        }
        await tester.pump();
        await tester.pump();
        // It goes at once, before anything draws a player that is gone.
        expect(
          find.byType(FullScreenVideoScreen, skipOffstage: false),
          findsNothing,
        );
        await tester.pump(const Duration(seconds: 1));
        expect(player.disposed, repaired);
        expect(find.text('Allow signing?'), findsOneWidget);
        expect(answered, isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('a stall after a lost connection can be paused', (tester) async {
    // A phone held upright, with room for the message and the controls.
    tester.view
      ..physicalSize = const Size(400, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester);
    final player = players.single;
    await play(tester);
    // ExoPlayer, waiting for data.
    player
      ..value = player.value.copyWith(isBuffering: true)
      ..value = player.value.copyWith(isPlaying: false);
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(findTooltip('Pause'));
    await tester.pump();
    expect(findTooltip('Play'), findsOneWidget);
    source.failure.value = null;
    move(tester, leave);
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a broken video stops loading', (tester) async {
    await pump(tester);
    players.single.value = const VideoPlayerValue.erroneous('codec');
    await tester.pumpAndSettle();
    expect(find.text('Could not play video preview'), findsOneWidget);
    expect(source.stops, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a host lost while the server restarts can be reached again', (
    tester,
  ) async {
    await pump(tester);
    source
      ..serving = false
      ..holdRestart = Completer<void>();
    move(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pump();
    expect(source.restarts, 1);
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump();
    expect(find.text('Try again'), findsNothing);
    source.holdRestart!.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(source.reconnects, hasLength(1));
    expect(players.last.value.isInitialized, isTrue);
    expect(find.byType(VideoWithBuffering), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a source that failed before the page listens says so', (
    tester,
  ) async {
    source.failure.value = SftpAbortError('SFTP channel closed');
    playerFails = true;
    await pump(tester);
    expect(find.text('Could not load the video'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('returning does not play before the video is where it was', (
    tester,
  ) async {
    await pump(tester);
    await play(tester);
    await players.single.seekTo(const Duration(seconds: 42));
    source.failure.value = SftpAbortError('SFTP channel closed');
    await tester.pump();
    onPlayer = (player) => player.holdSeek = Completer<void>();
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump();
    move(tester, leave);
    move(tester, comeBack);
    await tester.pump();
    expect(players.last.value.isPlaying, isFalse);
    players.last.holdSeek!.complete();
    await tester.pump();
    expect(players.last.value.isPlaying, isTrue);
    expect(players.last.value.position, const Duration(seconds: 42));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('nothing plays behind the message about a broken video', (
    tester,
  ) async {
    await pump(tester);
    final player = players.single;
    await player.seekTo(player.value.duration);
    await tester.pump();
    player.failsToSeek = true;
    await play(tester);
    await tester.pumpAndSettle();
    expect(find.text('Could not play video preview'), findsOneWidget);
    player.failsToSeek = false;
    move(tester, leave);
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('leaving during a repair ends the source at once', (
    tester,
  ) async {
    playerFails = true;
    await pump(tester, pushed: true);
    expect(tester.takeException(), isNotNull);
    source.failure.value = SftpAbortError('SFTP channel closed');
    holdClient = Completer<void>();
    await tester.pump();
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(clients, hasLength(1));
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(source.closed, isTrue);
    holdClient!.complete();
    await tester.pump();
    expect(source.reconnects, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back in the download dialog leaves the video open', (
    tester,
  ) async {
    playerFails = true;
    await pump(tester, pushed: true);
    expect(tester.takeException(), isNotNull);
    await tester.tap(find.text('Save copy'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Downloading video'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 20));
    source.download!.completeError(
      const RemoteFileDownloadCancelledException(),
    );
    await tester.pumpAndSettle();
    expect(find.text('Downloading video'), findsNothing);
    expect(find.text('Could not play video preview'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('full screen closes when the player failed as it opened', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(findTooltip('Full screen'));
    players.single.value = const VideoPlayerValue.erroneous('codec');
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenVideoScreen), findsNothing);
    expect(find.text('Could not play video preview'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  // ExoPlayer stops "playing" while it buffers, and says so on its own.
  testWidgets('waits the same where the player pauses to buffer', (
    tester,
  ) async {
    await pump(tester);
    source.fast = false;
    final player = players.single;
    await play(tester);
    player
      ..value = player.value.copyWith(isBuffering: true)
      ..value = player.value.copyWith(isPlaying: false);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(findTooltip('Pause'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(source.waits, hasLength(1));
    expect(findTooltip('Play'), findsOneWidget);
    player.value = player.value.copyWith(isBuffering: false);
    source.waits.single.ready.complete();
    await tester.pump();
    await tester.pump();
    expect(player.value.isPlaying, isTrue);

    // Pause during a wait means pause.
    player
      ..value = player.value.copyWith(isBuffering: true)
      ..value = player.value.copyWith(isPlaying: false);
    await tester.pump();
    await tester.tap(findTooltip('Pause'));
    await tester.pump(const Duration(seconds: 5));
    expect(source.waits, hasLength(1));
    expect(player.value.isPlaying, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    // Back in the app, a player that was buffering goes on.
    await play(tester);
    player
      ..value = player.value.copyWith(isBuffering: true)
      ..value = player.value.copyWith(isPlaying: false);
    move(tester, leave);
    await tester.pump(const Duration(seconds: 5));
    expect(source.waits, hasLength(1));
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('only a video that played goes on after the background', (
    tester,
  ) async {
    await pump(tester);
    final player = players.single;
    await play(tester);
    move(tester, leave);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isTrue);

    // Paused by hand, then a glance at the notifications.
    await tester.tap(findTooltip('Pause'));
    move(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);

    // Stopped by a phone call.
    await play(tester);
    await player.pause();
    move(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);
    move(tester, leave);
    move(tester, comeBack);
    await tester.pump();
    expect(player.value.isPlaying, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failed seek leaves the controls working', (tester) async {
    await pump(tester);
    final player = players.single..failsToSeek = true;
    final slider = find.byType(Slider);
    await tester.tapAt(tester.getCenter(slider));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(tester.widget<Slider>(slider).value, 0);
    player.failsToSeek = false;
    await tester.tapAt(tester.getCenter(slider));
    await tester.pump();
    expect(player.value.position, greaterThan(Duration.zero));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('a connection slower than the video', () {
    const held = 'Slow connection. Loading more before playing on.';

    Future<_Player> stall(WidgetTester tester) async {
      final player = players.last;
      await player.seekTo(const Duration(seconds: 30));
      await play(tester);
      player.value = player.value.copyWith(isBuffering: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      return player;
    }

    testWidgets('stops once, until the rest can play', (tester) async {
      await pump(tester);
      final player = await stall(tester);
      // Buffering on a fast connection is over soon; leave it alone.
      expect(player.value.isPlaying, isTrue);
      expect(source.waits, isEmpty);

      player.value = player.value.copyWith(isBuffering: false);
      source.fast = false;
      await stall(tester);
      expect(player.value.isPlaying, isFalse);
      expect(find.text(held), findsOneWidget);
      expect(source.waits.single.from, 0.25);
      expect(source.waits.single.remaining, const Duration(seconds: 90));
      player.value = player.value.copyWith(isBuffering: false);
      source.waits.single.ready.complete();
      await tester.pump();
      await tester.pump();
      expect(player.value.isPlaying, isTrue);
      expect(find.text(held), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('plays on at once when asked to', (tester) async {
      await pump(tester);
      source.fast = false;
      final player = await stall(tester);
      await tester.tap(findTooltip('Play'));
      await tester.pump(const Duration(seconds: 5));
      expect(player.value.isPlaying, isTrue);
      expect(find.text(held), findsNothing);
      expect(source.waits, hasLength(1));

      // The wait that was turned down has no say any more.
      await player.pause();
      source.waits.single.ready.complete();
      await tester.pump();
      expect(player.value.isPlaying, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('gives a new place its own time to load', (tester) async {
      await pump(tester);
      source.fast = false;
      final player = players.single;
      await play(tester);
      player.value = player.value.copyWith(isBuffering: true);
      await tester.pump(const Duration(milliseconds: 1400));
      await tester.tapAt(tester.getCenter(find.byType(Slider)));
      await tester.pump(const Duration(milliseconds: 1400));
      expect(source.waits, isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
      expect(source.waits, hasLength(1));
      expect(source.waits.single.from, closeTo(0.5, 0.01));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('does not start to play in the background', (tester) async {
      await pump(tester);
      source.fast = false;
      final player = await stall(tester);
      move(tester, leave);
      // Nor does it load the rest there.
      expect(source.stops, 1);
      source.waits.single.ready.complete();
      await tester.pump(const Duration(seconds: 1));
      expect(player.value.isPlaying, isFalse);
      source.fast = true;
      move(tester, comeBack);
      await tester.pump();
      await tester.pump();
      expect(player.value.isPlaying, isTrue);
      expect(find.text(held), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('plays on after a failure during a hold and a pause', (
      tester,
    ) async {
      await pump(tester);
      source.fast = false;
      await stall(tester);
      final failure = SftpAbortError('SFTP channel closed');
      source.failure.value = failure;
      source.waits.single.ready.completeError(failure);
      await tester.pump();
      move(tester, leave);
      move(tester, comeBack);
      await tester.pump();
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump();
      expect(players, hasLength(2));
      expect(players.last.value.isPlaying, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('does not start to play while the page closes', (tester) async {
      await pump(tester, pushed: true);
      source.fast = false;
      final player = await stall(tester);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 20));
      source.waits.single.ready.complete();
      await tester.pump(const Duration(milliseconds: 20));
      expect(player.disposed, isFalse);
      expect(player.value.isPlaying, isFalse);
      await tester.pumpAndSettle();
      expect(source.closed, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('can close while it seeks', (tester) async {
      await pump(tester);
      source.fast = false;
      final player = await stall(tester)
        ..holdSeek = Completer<void>();
      await tester.tapAt(tester.getCenter(find.byType(Slider)));
      await tester.pumpWidget(const SizedBox.shrink());
      player.holdSeek!.complete();
      await tester.pump();
      expect(player.disposed, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('gives way to a lost connection and to a seek', (tester) async {
      await pump(tester);
      source.fast = false;
      final player = await stall(tester);
      await tester.tapAt(tester.getCenter(find.byType(Slider)));
      await tester.pump();
      expect(source.stops, greaterThan(0));
      expect(player.value.isPlaying, isTrue);
      await tester.pump(const Duration(milliseconds: 1600));
      expect(source.waits, hasLength(2));
      final failure = SftpAbortError('SFTP channel closed');
      source.failure.value = failure;
      source.waits.last.ready.completeError(failure);
      await tester.pump();
      await tester.pump();
      expect(find.text(held), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('a video over the limit offers the download only', (
    tester,
  ) async {
    openError = const RemoteFileDownloadLimitException(200 * 1024 * 1024);
    await pump(tester);
    expect(find.textContaining('too large'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(downloads, 1);
  });

  testWidgets('dragging the seek bar asks for the newest place only', (
    tester,
  ) async {
    await pump(tester);
    final player = players.single..holdSeek = Completer<void>();
    final slider = find.byType(Slider);
    double shown() => tester.widget<Slider>(slider).value;
    final drag = await tester.startGesture(tester.getCenter(slider));
    for (var i = 0; i < 8; i++) {
      await drag.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    // The bar follows the finger although the video has not moved.
    expect(player.seeks, hasLength(1));
    expect(player.value.position, Duration.zero);
    final wanted = shown();
    expect(wanted, greaterThan(player.seeks.single.inMilliseconds));
    // Letting go does not wait for the place the finger passed first.
    await drag.up();
    await tester.pump();
    expect(player.seeks, hasLength(2));
    expect(player.seeks.last.inMilliseconds, wanted.round());
    player.holdSeek!.complete();
    await tester.pump();
    expect(player.value.position, player.seeks.last);
    expect(shown(), wanted.roundToDouble());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('saving fetches the rest of the video, and can be cancelled', (
    tester,
  ) async {
    playerFails = true;
    await pump(tester);
    expect(tester.takeException(), isNotNull);
    expect(find.text('Could not play video preview'), findsOneWidget);
    expect(find.text('Cached copy'), findsNothing);
    await tester.tap(find.text('Save copy'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Downloading video'), findsOneWidget);
    source.onProgress!(2048);
    await tester.pump();
    expect(find.text('2.0 KB of 2.0 KB'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Downloading video'), findsNothing);
    expect(
      source.cancelToken!.throwIfCancelled,
      throwsA(isA<RemoteFileDownloadCancelledException>()),
    );

    await tester.tap(find.text('Save copy'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    source.download!.completeError(SftpAbortError('SFTP channel closed'));
    await tester.pumpAndSettle();
    expect(find.text('Could not export the file. Try again.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(source.closed, isTrue);
  });

  testWidgets('leaving frees the video where the player never closes', (
    tester,
  ) async {
    await pump(tester);
    players.single.hangsOnDispose = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(source.closed, isTrue);
  });
}
