// ignore_for_file: public_member_api_docs

import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/terminal_wake_lock_service.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/widgets/full_screen_video.dart';
import 'package:video_player/video_player.dart';

import '../helpers/tooltip_finder.dart';

const _portraitPhone = Size(400, 800);
const _landscapePhone = Size(800, 400);
const _tablet = Size(834, 1194);

class _FakeVideoController extends ValueNotifier<VideoPlayerValue>
    implements VideoPlayerController {
  _FakeVideoController({required this.videoSize, required this.videoDuration})
    : super(const VideoPlayerValue.uninitialized());

  final Size videoSize;
  final Duration videoDuration;
  bool disposed = false;

  @override
  int get playerId => VideoPlayerController.kUninitializedPlayerId;

  @override
  Future<void> initialize() async => value = value.copyWith(
    duration: videoDuration,
    size: videoSize,
    isInitialized: true,
  );

  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);

  @override
  Future<void> seekTo(Duration position) async =>
      value = value.copyWith(position: position);

  void fail() => value = const VideoPlayerValue.erroneous('decoder gone');

  @override
  Future<void> dispose() async {
    disposed = true;
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingWakeLock extends TerminalWakeLockService {
  final active = <int>{};

  @override
  Future<void> setOwnerActive(int ownerId, {required bool active}) async {
    active ? this.active.add(ownerId) : this.active.remove(ownerId);
  }

  @override
  Future<void> dispose() async {}
}

typedef _Harness = ({
  _FakeVideoController controller,
  _RecordingWakeLock wakeLock,
  List<MethodCall> chrome,
});

/// Pumps the SFTP video preview in a window of [size] on a [display].
Future<_Harness> _pumpPreview(
  WidgetTester tester, {
  Size size = _portraitPhone,
  Size display = _portraitPhone,
  Size videoSize = const Size(1920, 1080),
  Duration videoDuration = const Duration(minutes: 2),
  double textScale = 1,
  bool accessibleNavigation = false,
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  tester.view.display.size = display;
  addTearDown(tester.view.display.reset);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  if (accessibleNavigation) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(accessibleNavigation: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  final chrome = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger
    ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations' ||
          call.method == 'SystemChrome.setEnabledSystemUIMode' ||
          call.method == 'SystemChrome.setEnabledSystemUIOverlays') {
        chrome.add(call);
      }
      return null;
    });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );

  final controller = _FakeVideoController(
    videoSize: videoSize,
    videoDuration: videoDuration,
  );
  final wakeLock = _RecordingWakeLock();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [terminalWakeLockServiceProvider.overrideWithValue(wakeLock)],
      child: MaterialApp(
        home: buildRemoteVideoPreviewForTesting(
          fileName: 'demo.mp4',
          remotePath: '/home/demo/demo.mp4',
          localPath: 'build/full-screen-video-test/demo.mp4',
          controllerFactory: (_) => controller,
        ),
      ),
    ),
  );
  await tester.pump();
  return (controller: controller, wakeLock: wakeLock, chrome: chrome);
}

Future<void> _enterFullScreen(WidgetTester tester) async {
  await tester.tap(findTooltip('Full screen'));
  await tester.pumpAndSettle();
  expect(find.byType(FullScreenVideoScreen), findsOneWidget);
}

List<Object?> _orientations(_Harness harness) => [
  for (final call in harness.chrome)
    if (call.method == 'SystemChrome.setPreferredOrientations') call.arguments,
];

const _landscape = [
  'DeviceOrientation.landscapeLeft',
  'DeviceOrientation.landscapeRight',
];

void registerWidgetFullScreenVideoTests() {
  group('full-screen video', () {
    testWidgets('fills the display and carries on with the same playback', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester, size: _landscapePhone);
      final controller = harness.controller;
      await controller.play();
      await controller.seekTo(const Duration(seconds: 42));
      await tester.pump();

      await _enterFullScreen(tester);
      // 16:9 at the full 400 of height, where the preview had app chrome.
      expect(
        tester.getSize(
          find.descendant(
            of: find.byType(FullScreenVideoScreen),
            matching: find.byType(VideoPlayer),
          ),
        ),
        within<Size>(
          distance: 1,
          from: const Size(711, 400),
          distanceFunction: (a, b) =>
              (Offset(a.width, a.height) - Offset(b.width, b.height)).distance,
        ),
      );
      expect(controller.value.isPlaying, isTrue);
      expect(find.text('00:42'), findsOneWidget);
      // The controls run along the bottom edge.
      final exit = tester.getRect(findTooltip('Exit full screen'));
      expect(exit.top, greaterThan(_landscapePhone.height - 64));
      expect(exit.bottom, lessThanOrEqualTo(_landscapePhone.height));

      await tester.tap(findTooltip('Exit full screen'));
      await tester.pumpAndSettle();
      expect(find.byType(FullScreenVideoScreen), findsNothing);
      expect(controller.value.isPlaying, isTrue);
      expect(controller.disposed, isFalse);
      expect(find.text('00:42'), findsOneWidget);
    });

    testWidgets('the preview keeps its controls in view', (tester) async {
      for (final (size, videoSize) in const [
        (_landscapePhone, Size(1920, 1080)),
        (_portraitPhone, Size(1080, 1920)),
      ]) {
        await _pumpPreview(tester, size: size, videoSize: videoSize);
        final video = tester.getSize(find.byType(VideoPlayer));
        expect(video.aspectRatio, closeTo(videoSize.aspectRatio, 0.01));
        expect(
          tester.getRect(findTooltip('Full screen')).bottom,
          lessThanOrEqualTo(size.height),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('hides the system bars and brings them back', (tester) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      expect(
        harness.chrome.first.method,
        'SystemChrome.setEnabledSystemUIMode',
      );
      expect(harness.chrome.first.arguments, 'SystemUiMode.immersiveSticky');

      await tester.binding.handlePopRoute();
      await tester.pump();
      // Before the page has finished closing.
      expect(find.byType(FullScreenVideoScreen), findsOneWidget);
      final restore = harness.chrome.singleWhere(
        (call) => call.method == 'SystemChrome.setEnabledSystemUIOverlays',
      );
      expect(restore.arguments, [
        'SystemUiOverlay.top',
        'SystemUiOverlay.bottom',
      ]);
      await tester.pumpAndSettle();
      expect(find.byType(FullScreenVideoScreen), findsNothing);
    });

    testWidgets('restores the display when the page is torn down', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester);
      await harness.controller.play();
      await _enterFullScreen(tester);
      expect(harness.wakeLock.active, isNotEmpty);

      // The app lock replaces the whole navigator without popping anything.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(harness.wakeLock.active, isEmpty);
      expect(
        harness.chrome.map((call) => call.method),
        contains('SystemChrome.setEnabledSystemUIOverlays'),
      );
      expect(_orientations(harness).last, isEmpty);
    });

    testWidgets('keeps the display on only while the video plays', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      expect(harness.wakeLock.active, isEmpty);

      await tester.tap(findTooltip('Play'));
      await tester.pump();
      expect(harness.wakeLock.active, isNotEmpty);

      await tester.tap(findTooltip('Pause'));
      await tester.pump();
      expect(harness.wakeLock.active, isEmpty);
    });

    testWidgets('turns a phone to landscape for a wide video only', (
      tester,
    ) async {
      final wide = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      expect(_orientations(wide), [_landscape]);
      await tester.tap(findTooltip('Exit full screen'));
      await tester.pumpAndSettle();
      expect(_orientations(wide), [_landscape, <Object?>[]]);

      await tester.pumpWidget(const SizedBox.shrink());
      final tall = await _pumpPreview(
        tester,
        videoSize: const Size(1080, 1920),
      );
      await _enterFullScreen(tester);
      expect(_orientations(tall), isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      // A tablet window can be as narrow as a phone's.
      final tablet = await _pumpPreview(tester, display: _tablet);
      await _enterFullScreen(tester);
      expect(_orientations(tablet), isEmpty);
    });

    testWidgets('unfolding a phone releases landscape', (tester) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      expect(_orientations(harness), [_landscape]);

      // Android may keep the window letterboxed at its folded size.
      tester.view.display.size = _tablet;
      await tester.pumpAndSettle();
      expect(_orientations(harness), [_landscape, <Object?>[]]);
    });

    testWidgets('large text moves the seek bar to its own row', (tester) async {
      const narrow = Size(320, 640);
      for (final textScale in [1.0, 2.0, 3.0]) {
        await _pumpPreview(
          tester,
          size: narrow,
          videoSize: const Size(1080, 1920),
          videoDuration: const Duration(hours: 1, minutes: 30),
          textScale: textScale,
        );
        // An overflow fails the test on its own.
        expect(
          tester.getSize(find.byType(Slider)).width,
          greaterThanOrEqualTo(80),
        );
        expect(
          tester.getRect(findTooltip('Full screen')).bottom,
          lessThanOrEqualTo(narrow.height),
        );
        await _enterFullScreen(tester);
        expect(
          tester.getRect(findTooltip('Exit full screen')).bottom,
          lessThanOrEqualTo(narrow.height),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('iOS returns to portrait before allowing every orientation', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      tester.view.physicalSize = _landscapePhone;
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Exit full screen'));
      await tester.pumpAndSettle();
      expect(_orientations(harness).skip(1), [
        ['DeviceOrientation.portraitUp'],
      ]);

      tester.view.physicalSize = _portraitPhone;
      await tester.pumpAndSettle();
      expect(_orientations(harness).skip(1), [
        ['DeviceOrientation.portraitUp'],
        <Object?>[],
      ]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('controls fade while playing and return on a tap', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      final exit = findTooltip('Exit full screen');

      // The controls of a paused video stay until a tap clears the frame.
      await tester.pump(const Duration(seconds: 10));
      expect(exit, findsOneWidget);
      await tester.tapAt(const Offset(200, 100));
      await tester.pumpAndSettle();
      expect(exit, findsNothing);
      await tester.tapAt(const Offset(200, 100));
      await tester.pumpAndSettle();
      expect(exit, findsOneWidget);

      await tester.tap(findTooltip('Play'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(exit, findsNothing);

      await tester.tapAt(const Offset(200, 100));
      await tester.pumpAndSettle();
      expect(exit, findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(exit, findsNothing);

      // The end of the video brings them back.
      await harness.controller.pause();
      await tester.pumpAndSettle();
      expect(exit, findsOneWidget);
    });

    testWidgets('controls stay while the seek bar is dragged', (tester) async {
      final harness = await _pumpPreview(tester);
      await harness.controller.play();
      await tester.pump();
      await _enterFullScreen(tester);

      final drag = await tester.startGesture(
        tester.getCenter(find.byType(Slider)),
      );
      await drag.moveBy(const Offset(40, 0));
      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(Slider), findsOneWidget);
      expect(harness.controller.value.position, isNot(Duration.zero));

      // Not even a tap with a second finger takes the bar away.
      await tester.tapAt(const Offset(200, 100), pointer: 9);
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsOneWidget);

      await drag.up();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNothing);
    });

    testWidgets('controls stay for screen readers', (tester) async {
      final harness = await _pumpPreview(tester, accessibleNavigation: true);
      await harness.controller.play();
      await tester.pump();
      await _enterFullScreen(tester);
      await tester.pump(const Duration(seconds: 30));
      expect(findTooltip('Exit full screen'), findsOneWidget);

      // Nor does a tap take them away, or an action offer to.
      await tester.tapAt(const Offset(200, 100));
      await tester.pumpAndSettle();
      expect(findTooltip('Exit full screen'), findsOneWidget);
      expect(find.bySemanticsLabel('Hide playback controls'), findsNothing);
    });

    testWidgets('Space plays and pauses, Escape leaves', (tester) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(harness.controller.value.isPlaying, isTrue);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(findTooltip('Exit full screen'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(harness.controller.value.isPlaying, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(FullScreenVideoScreen), findsNothing);
    });

    testWidgets('a playback failure returns to the preview fallback', (
      tester,
    ) async {
      final harness = await _pumpPreview(tester);
      await _enterFullScreen(tester);
      harness.controller.fail();
      await tester.pumpAndSettle();
      expect(find.byType(FullScreenVideoScreen), findsNothing);
      expect(find.text('Could not play video preview'), findsOneWidget);
    });

    testWidgets('a propped-up foldable plays above the fold', (tester) async {
      const fold = Rect.fromLTRB(0, 455.5, 669, 495.5);
      tester.view.displayFeatures = const [
        DisplayFeature(
          bounds: fold,
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ];
      final harness = await _pumpPreview(tester, size: const Size(669, 951));
      await harness.controller.play();
      await tester.pump();
      await _enterFullScreen(tester);
      await tester.pump(const Duration(seconds: 10));

      final page = find.byType(FullScreenVideoScreen);
      final video = tester.getRect(
        find.descendant(of: page, matching: find.byType(VideoPlayer)),
      );
      expect(video.bottom, lessThanOrEqualTo(fold.top));
      // The controls cover nothing there, so they stay.
      expect(
        tester.getRect(findTooltip('Exit full screen')).top,
        greaterThanOrEqualTo(fold.bottom),
      );
    });
  });
}
