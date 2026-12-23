import 'dart:async';
import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../../domain/services/terminal_wake_lock_service.dart';
import 'display_fold.dart';

/// Play, seek and full-screen controls for the video described by [value].
///
/// It shows one [value]; the parent rebuilds it as playback moves on.
class VideoPlaybackControls extends StatelessWidget {
  /// Creates controls for [value].
  const VideoPlaybackControls({
    required this.value,
    required this.onPlayPause,
    required this.onSeek,
    required this.onToggleFullScreen,
    this.isFullScreen = false,
    this.onSeekStart,
    this.onSeekEnd,
    super.key,
  });

  /// The playback state to show.
  final VideoPlayerValue value;

  /// Called to pause a playing video or play a paused one.
  final VoidCallback onPlayPause;

  /// Called with each position the seek bar is moved to.
  final ValueChanged<Duration> onSeek;

  /// Called to enter full screen, or to leave it when [isFullScreen] is set.
  final VoidCallback onToggleFullScreen;

  /// Whether the controls sit on a full-screen video. They are then drawn in
  /// white, because the page behind them is black in both themes.
  final bool isFullScreen;

  /// Called when a drag of the seek bar begins.
  final VoidCallback? onSeekStart;

  /// Called when a drag of the seek bar ends.
  final VoidCallback? onSeekEnd;

  @override
  Widget build(BuildContext context) {
    final duration = value.duration;
    final position = value.position > duration ? duration : value.position;
    final canSeek = duration.inMilliseconds > 0;
    final foreground = isFullScreen ? Colors.white : null;
    final slider = Slider(
      value: canSeek
          ? position.inMilliseconds.clamp(0, duration.inMilliseconds).toDouble()
          : 0,
      max: canSeek ? duration.inMilliseconds.toDouble() : 1,
      activeColor: foreground,
      inactiveColor: foreground?.withAlpha(77),
      onChangeStart: (_) => onSeekStart?.call(),
      onChangeEnd: (_) => onSeekEnd?.call(),
      onChanged: canSeek
          ? (value) => onSeek(Duration(milliseconds: value.round()))
          : null,
    );

    return DefaultTextStyle.merge(
      style: TextStyle(color: foreground),
      child: Row(
        children: [
          IconButton.filled(
            onPressed: onPlayPause,
            color: Theme.of(context).colorScheme.onPrimary,
            icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
            tooltip: value.isPlaying ? 'Pause' : 'Play',
          ),
          const SizedBox(width: 12),
          Text(_formatVideoDuration(position)),
          // A slider takes all the height it is offered, which on a
          // full-screen video is the whole display.
          Expanded(
            child: SizedBox(height: kMinInteractiveDimension, child: slider),
          ),
          Text(_formatVideoDuration(duration)),
          const SizedBox(width: 4),
          IconButton(
            onPressed: onToggleFullScreen,
            color: foreground,
            icon: Icon(isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen),
            tooltip: isFullScreen ? 'Exit full screen' : 'Full screen',
          ),
        ],
      ),
    );
  }
}

String _formatVideoDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

/// Fills the display with a video that is already loaded in [controller].
///
/// Playback carries on where it was, because the page shares the caller's
/// controller and never disposes it. The system bars hide, a phone turns to
/// landscape for a wide video, and the controls fade out while the video
/// plays. Push it with [FullScreenVideoScreen.open].
class FullScreenVideoScreen extends ConsumerStatefulWidget {
  /// Creates a full-screen page for [controller].
  const FullScreenVideoScreen({required this.controller, super.key});

  /// Opens [controller]'s video full screen. Completes when the user leaves,
  /// or when playback fails, so that the caller can show the error.
  static Future<void> open(
    BuildContext context, {
    required VideoPlayerController controller,
  }) => Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      fullscreenDialog: true,
      pageBuilder: (context, _, _) =>
          FullScreenVideoScreen(controller: controller),
      transitionDuration: _fadeDuration,
      reverseTransitionDuration: _fadeDuration,
      transitionsBuilder: (context, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );

  static const _fadeDuration = Duration(milliseconds: 200);

  /// The initialized controller of the video, owned by the caller.
  final VideoPlayerController controller;

  @override
  ConsumerState<FullScreenVideoScreen> createState() =>
      _FullScreenVideoScreenState();
}

class _FullScreenVideoScreenState extends ConsumerState<FullScreenVideoScreen> {
  static const _controlsTimeout = Duration(seconds: 3);

  /// Tablets and unfolded phones have room for a wide video either way up.
  static const _phoneMaxShortestSide = 600.0;

  final _focusNode = FocusNode(debugLabel: 'Full-screen video');
  late final TerminalWakeLockService _wakeLockService;
  late final int _wakeLockOwnerId;
  late bool _playing;
  late FlutterView _view;
  ModalRoute<Object?>? _route;
  Timer? _hideTimer;
  bool? _openedInPortrait;
  var _holdsLandscape = false;
  var _keepControls = false;
  var _controlsVisible = true;
  var _seeking = false;
  var _left = false;

  @override
  void initState() {
    super.initState();
    // Shared with the terminal screens, which may want the display on too.
    _wakeLockService = ref.read(terminalWakeLockServiceProvider);
    _wakeLockOwnerId = _wakeLockService.createOwner();
    _playing = widget.controller.value.isPlaying;
    widget.controller.addListener(_handleVideoValue);
    _syncWakeLock();
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _view = View.of(context);
    _route = ModalRoute.of(context);
    _keepControls =
        MediaQuery.accessibleNavigationOf(context) || _isPropped(context);
    if (_keepControls) _controlsVisible = true;
    _syncOrientation();
    _scheduleHide();
  }

  @override
  void dispose() {
    _leave();
    _hideTimer?.cancel();
    widget.controller.removeListener(_handleVideoValue);
    unawaited(_wakeLockService.releaseOwner(_wakeLockOwnerId));
    _focusNode.dispose();
    super.dispose();
  }

  /// Whether a foldable stands half open like a laptop, with a page to watch
  /// above the fold and a page to touch below it.
  bool _isPropped(BuildContext context) =>
      resolveDisplayFold(MediaQuery.of(context))?.isVertical == false;

  void _syncOrientation() {
    if (_left) return;
    final size = MediaQuery.sizeOf(context);
    final isPhone = size.shortestSide < _phoneMaxShortestSide;
    _openedInPortrait ??= size.height > size.width;
    final wantsLandscape =
        isPhone &&
        widget.controller.value.aspectRatio > 1 &&
        !_isPropped(context);
    if (wantsLandscape == _holdsLandscape) return;
    _holdsLandscape = wantsLandscape;
    if (wantsLandscape) {
      _LandscapeHold.instance.take();
    } else {
      // The phone was unfolded or propped up; it is no longer in the
      // orientation it was opened in.
      _LandscapeHold.instance.release(_view, returnToPortrait: false);
    }
  }

  /// Gives the system bars and the orientation back. Runs as the page starts
  /// to close, so the page below is laid out for them by the time it shows,
  /// and again when the page is removed without closing.
  void _leave() {
    if (_left) return;
    _left = true;
    // The state Android and iOS start the app in. Unlike edgeToEdge, Android
    // also accepts this below version 10.
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      ),
    );
    if (_holdsLandscape) {
      _holdsLandscape = false;
      _LandscapeHold.instance.release(
        _view,
        returnToPortrait: _openedInPortrait ?? false,
      );
    }
  }

  void _syncWakeLock() => unawaited(
    _wakeLockService.setOwnerActive(_wakeLockOwnerId, active: _playing),
  );

  void _handleVideoValue() {
    final value = widget.controller.value;
    if (value.hasError) {
      final route = _route;
      if (route != null && route.isActive) {
        Navigator.of(context).removeRoute(route);
      }
      return;
    }
    if (value.isPlaying == _playing) return;
    _playing = value.isPlaying;
    _syncWakeLock();
    _showControls();
  }

  void _togglePlayback() => unawaited(
    widget.controller.value.isPlaying
        ? widget.controller.pause()
        : widget.controller.play(),
  );

  void _exit() => unawaited(Navigator.of(context).maybePop());

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleHide();
  }

  void _hideControls() {
    _hideTimer?.cancel();
    // A control may hold the keyboard focus; take it back before it goes.
    if (_focusNode.hasFocus) _focusNode.requestFocus();
    setState(() => _controlsVisible = false);
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (_controlsVisible && _playing && !_seeking && !_keepControls) {
      _hideTimer = Timer(_controlsTimeout, _hideControls);
    }
  }

  void _setSeeking({required bool seeking}) {
    _seeking = seeking;
    _scheduleHide();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _exit();
      return KeyEventResult.handled;
    }
    _showControls();
    // With a button focused, Space presses that button.
    if (event.logicalKey == LogicalKeyboardKey.space && node.hasPrimaryFocus) {
      _togglePlayback();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final fold = resolveDisplayFold(MediaQuery.of(context));
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _leave();
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Focus(
            focusNode: _focusNode,
            autofocus: true,
            onKeyEvent: _handleKey,
            child: fold != null && !fold.isVertical
                ? DisplayFoldSpread(
                    fold: fold,
                    leading: _buildVideo(),
                    trailing: Center(child: _buildControls()),
                  )
                : _buildVideoWithControls(context),
          ),
        ),
      ),
    );
  }

  Widget _buildVideoWithControls(BuildContext context) => MouseRegion(
    onHover: (_) => _showControls(),
    child: Stack(
      fit: StackFit.expand,
      children: [
        Semantics(
          button: true,
          label: _controlsVisible
              ? 'Hide playback controls'
              : 'Show playback controls',
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _controlsVisible ? _hideControls : _showControls,
            child: _buildVideo(),
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: AnimatedSwitcher(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : FullScreenVideoScreen._fadeDuration,
            // Hidden controls are gone, not transparent, so they do not
            // follow a position that nobody can see.
            child: _controlsVisible
                ? DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black87],
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.only(top: 32),
                      child: _buildControls(),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    ),
  );

  // Edge to edge, like the image viewer; the side insets keep the video clear
  // of a camera and of an iPhone Duo's vertical bar.
  Widget _buildVideo() => SafeArea(
    top: false,
    bottom: false,
    child: Center(
      child: AspectRatio(
        aspectRatio: widget.controller.value.aspectRatio,
        child: VideoPlayer(widget.controller),
      ),
    ),
  );

  Widget _buildControls() => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    // The position moves several times a second; keep that to the controls.
    child: RepaintBoundary(
      child: ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: widget.controller,
        builder: (context, value, _) => VideoPlaybackControls(
          value: value,
          isFullScreen: true,
          onPlayPause: _togglePlayback,
          onSeek: (position) => unawaited(widget.controller.seekTo(position)),
          onSeekStart: () => _setSeeking(seeking: true),
          onSeekEnd: () => _setSeeking(seeking: false),
          onToggleFullScreen: _exit,
        ),
      ),
    ),
  );
}

/// Keeps a phone in landscape while a wide video fills it.
///
/// It outlives the page, because iOS needs a second step after the page has
/// closed.
class _LandscapeHold with WidgetsBindingObserver {
  _LandscapeHold._();

  static final instance = _LandscapeHold._();

  /// The view that is on its way back to portrait.
  FlutterView? _returning;

  void take() {
    _stopWaiting();
    _allow(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  /// Allows every orientation again, turning [view] back to portrait first
  /// when [returnToPortrait] is set.
  void release(FlutterView view, {required bool returnToPortrait}) {
    // Android follows the sensor as soon as every orientation is allowed. iOS
    // stays in landscape until the phone next moves, so ask it for portrait
    // and lift the limit once it has turned.
    if (returnToPortrait &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !_isPortrait(view)) {
      _returning = view;
      WidgetsBinding.instance.addObserver(this);
      _allow(const [DeviceOrientation.portraitUp]);
      return;
    }
    _allow(const []);
  }

  @override
  void didChangeMetrics() {
    final view = _returning;
    if (view == null || !_isPortrait(view)) return;
    _stopWaiting();
    _allow(const []);
  }

  void _stopWaiting() {
    if (_returning == null) return;
    _returning = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  static bool _isPortrait(FlutterView view) =>
      view.physicalSize.height > view.physicalSize.width;

  static void _allow(List<DeviceOrientation> orientations) =>
      unawaited(SystemChrome.setPreferredOrientations(orientations));
}
