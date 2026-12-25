import 'dart:async';
import 'dart:math' as math;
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
class VideoPlaybackControls extends StatefulWidget {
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

  /// Moves the video to a position on the seek bar. While one seek is under
  /// way only the newest of the positions that follow is kept, because each
  /// seek in a video that is still loading asks the host for another part.
  final Future<void> Function(Duration position) onSeek;

  /// Called to enter full screen, or to leave it when [isFullScreen] is set.
  final VoidCallback onToggleFullScreen;

  /// Whether the controls sit on a full-screen video. They are then drawn in
  /// white, because the page behind them is black in both themes.
  final bool isFullScreen;

  /// Called when a drag of the seek bar begins.
  final VoidCallback? onSeekStart;

  /// Called when a drag of the seek bar ends.
  final VoidCallback? onSeekEnd;

  static const _gap = 12.0;
  static const _trailingGap = 4.0;
  static const _buttonsWidth =
      2 * kMinInteractiveDimension + _gap + _trailingGap;

  /// Below this the seek bar is too short to aim at.
  static const _minSeekBarWidth = 80.0;

  /// Whether the times fit beside a usable seek bar in [width]. On a narrow
  /// screen with large text they do not, and the seek bar gets its own row.
  static bool _fitsOneRow(
    BuildContext context,
    double width,
    Duration duration,
  ) {
    final label = _labelSize(context, _formatVideoDuration(duration));
    return width - _buttonsWidth - 2 * label.width >= _minSeekBarWidth;
  }

  static Size _labelSize(
    BuildContext context,
    String label, {
    double maxWidth = double.infinity,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: DefaultTextStyle.of(context).style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: maxWidth);
    final size = painter.size;
    painter.dispose();
    return size;
  }

  /// The most height the controls for a video of [duration] take in [width].
  static double heightFor(
    BuildContext context, {
    required double width,
    required Duration duration,
  }) {
    final label = _formatVideoDuration(duration);
    if (_fitsOneRow(context, width, duration)) {
      return math.max(
        kMinInteractiveDimension,
        _labelSize(context, label).height,
      );
    }
    final times = _labelSize(
      context,
      '$label / $label',
      maxWidth: math.max(0, width - _buttonsWidth),
    );
    return kMinInteractiveDimension +
        math.max(kMinInteractiveDimension, times.height);
  }

  @override
  State<VideoPlaybackControls> createState() => _VideoPlaybackControlsState();
}

class _VideoPlaybackControlsState extends State<VideoPlaybackControls> {
  /// Where the seek bar was moved to, until the video has got there.
  Duration? _target;
  Duration? _next;
  Duration? _last;
  var _seeks = 0;
  var _seeking = false;

  Future<void> _seek(Duration position) async {
    setState(() => _target = position);
    _next = position;
    if (!_seeking) await _seekToNewest();
  }

  /// Where the finger left the seek bar need not wait for a seek to a place it
  /// passed on the way.
  void _finishSeek() {
    if (_next != null) unawaited(_seekToNewest());
  }

  Future<void> _seekToNewest() async {
    final seek = ++_seeks;
    _seeking = true;
    try {
      while (_next != null && mounted && seek == _seeks) {
        final next = _next!;
        _next = null;
        _last = next;
        await widget.onSeek(next);
      }
    } finally {
      if (seek == _seeks) {
        _seeking = false;
        if (mounted) setState(() => _target = null);
      } else if (!_seeking && mounted) {
        // An older seek ended last and may have moved the video back.
        _next = _last;
        unawaited(_seekToNewest());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final value = widget.value;
    final isFullScreen = widget.isFullScreen;
    final duration = value.duration;
    final wanted = _target ?? value.position;
    final position = wanted > duration ? duration : wanted;
    final canSeek = duration.inMilliseconds > 0;
    final foreground = isFullScreen ? Colors.white : null;
    // A slider takes all the height it is offered, which on a full-screen
    // video is the whole display.
    final slider = SizedBox(
      height: kMinInteractiveDimension,
      child: Slider(
        value: canSeek
            ? position.inMilliseconds
                  .clamp(0, duration.inMilliseconds)
                  .toDouble()
            : 0,
        max: canSeek ? duration.inMilliseconds.toDouble() : 1,
        activeColor: foreground,
        inactiveColor: foreground?.withAlpha(77),
        onChangeStart: (_) => widget.onSeekStart?.call(),
        onChangeEnd: (_) {
          _finishSeek();
          widget.onSeekEnd?.call();
        },
        onChanged: canSeek
            ? (value) => unawaited(_seek(Duration(milliseconds: value.round())))
            : null,
      ),
    );
    final playPause = IconButton.filled(
      onPressed: widget.onPlayPause,
      color: Theme.of(context).colorScheme.onPrimary,
      icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
      tooltip: value.isPlaying ? 'Pause' : 'Play',
    );
    final fullScreen = IconButton(
      onPressed: widget.onToggleFullScreen,
      color: foreground,
      icon: Icon(isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen),
      tooltip: isFullScreen ? 'Exit full screen' : 'Full screen',
    );
    final positionLabel = _formatVideoDuration(position);
    final durationLabel = _formatVideoDuration(duration);

    return DefaultTextStyle.merge(
      style: TextStyle(color: foreground),
      child: LayoutBuilder(
        builder: (context, constraints) =>
            VideoPlaybackControls._fitsOneRow(
              context,
              constraints.maxWidth,
              duration,
            )
            ? Row(
                children: [
                  playPause,
                  const SizedBox(width: VideoPlaybackControls._gap),
                  Text(positionLabel),
                  Expanded(child: slider),
                  Text(durationLabel),
                  const SizedBox(width: VideoPlaybackControls._trailingGap),
                  fullScreen,
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  slider,
                  Row(
                    children: [
                      playPause,
                      const SizedBox(width: VideoPlaybackControls._gap),
                      Expanded(child: Text('$positionLabel / $durationLabel')),
                      const SizedBox(width: VideoPlaybackControls._trailingGap),
                      fullScreen,
                    ],
                  ),
                ],
              ),
      ),
    );
  }
}

/// The video of [controller], with a spinner over it while playback waits for
/// more of a video that is still loading.
class VideoWithBuffering extends StatefulWidget {
  /// Creates the video of [controller].
  const VideoWithBuffering({
    required this.controller,
    this.loading = true,
    this.loadingAhead,
    super.key,
  });

  /// The initialized controller of the video, owned by the caller.
  final VideoPlayerController controller;

  /// Whether more of the video can still arrive.
  final bool loading;

  /// Whether playback was held to load enough for the rest of the video.
  final ValueListenable<bool>? loadingAhead;

  @override
  State<VideoWithBuffering> createState() => _VideoWithBufferingState();
}

class _VideoWithBufferingState extends State<VideoWithBuffering> {
  var _waiting = false;

  static bool _waits(VideoPlayerValue value) =>
      value.isBuffering && value.isPlaying && !value.hasError;

  @override
  void initState() {
    super.initState();
    _waiting = _waits(widget.controller.value);
    widget.controller.addListener(_handleValue);
  }

  @override
  void didUpdateWidget(VideoWithBuffering oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.removeListener(_handleValue);
    widget.controller.addListener(_handleValue);
    _waiting = _waits(widget.controller.value);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleValue);
    super.dispose();
  }

  // The position changes several times a second; the video needs no rebuild.
  void _handleValue() {
    final waiting = _waits(widget.controller.value);
    if (waiting != _waiting) setState(() => _waiting = waiting);
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      VideoPlayer(widget.controller),
      if (widget.loading)
        if (widget.loadingAhead case final loadingAhead?)
          ValueListenableBuilder<bool>(
            valueListenable: loadingAhead,
            builder: (context, ahead, _) => ahead || _waiting
                ? _BufferingIndicator(ahead: ahead)
                : const SizedBox.shrink(),
          )
        else if (_waiting)
          const _BufferingIndicator(ahead: false),
    ],
  );
}

class _BufferingIndicator extends StatelessWidget {
  const _BufferingIndicator({required this.ahead});

  final bool ahead;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const RepaintBoundary(
              child: CircularProgressIndicator(
                color: Colors.white,
                semanticsLabel: 'Loading video',
              ),
            ),
            if (ahead) ...[
              const SizedBox(height: 12),
              const DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.all(Radius.circular(8)),
                ),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Text(
                    'Slow connection. Loading more before playing on.',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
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
  const FullScreenVideoScreen({
    required this.controller,
    this.onSeek,
    this.loadingAhead,
    super.key,
  });

  /// Opens [controller]'s video full screen. Completes when the user leaves,
  /// or when playback fails, so that the caller can show the error.
  static Future<void> open(
    BuildContext context, {
    required VideoPlayerController controller,
    Future<void> Function(Duration position)? onSeek,
    ValueListenable<bool>? loadingAhead,
  }) => Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      fullscreenDialog: true,
      pageBuilder: (context, _, _) => FullScreenVideoScreen(
        controller: controller,
        onSeek: onSeek,
        loadingAhead: loadingAhead,
      ),
      transitionDuration: _fadeDuration,
      reverseTransitionDuration: _fadeDuration,
      transitionsBuilder: (context, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );

  static const _fadeDuration = Duration(milliseconds: 200);

  /// The initialized controller of the video, owned by the caller.
  final VideoPlayerController controller;

  /// Moves the video, in place of the controller.
  final Future<void> Function(Duration position)? onSeek;

  /// Shown over the video as in [VideoWithBuffering].
  final ValueListenable<bool>? loadingAhead;

  @override
  ConsumerState<FullScreenVideoScreen> createState() =>
      _FullScreenVideoScreenState();
}

class _FullScreenVideoScreenState extends ConsumerState<FullScreenVideoScreen>
    with WidgetsBindingObserver {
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
  var _propped = false;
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
    WidgetsBinding.instance.addObserver(this);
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
    final size = MediaQuery.sizeOf(context);
    _openedInPortrait ??= size.height > size.width;
    _propped = _foldAcross(context) != null;
    _keepControls = MediaQuery.accessibleNavigationOf(context) || _propped;
    if (_keepControls) _controlsVisible = true;
    _syncOrientation();
    _scheduleHide();
  }

  @override
  void didChangeMetrics() => _syncOrientation();

  @override
  void dispose() {
    _leave();
    _hideTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_handleVideoValue);
    unawaited(_wakeLockService.releaseOwner(_wakeLockOwnerId));
    _focusNode.dispose();
    super.dispose();
  }

  /// The fold of a foldable that stands half open like a laptop, with a page
  /// to watch above the fold and a page to touch below it.
  DisplayFold? _foldAcross(BuildContext context) {
    final fold = resolveDisplayFold(MediaQuery.of(context));
    return fold == null || fold.isVertical ? null : fold;
  }

  void _syncOrientation() {
    if (_left) return;
    // The display, not the window. Android can letterbox an app that holds an
    // orientation, so its window stays small when the phone unfolds, and a
    // tablet's window can be as narrow as a phone's.
    final display = _view.display;
    final isPhone =
        display.size.shortestSide / display.devicePixelRatio <
        _phoneMaxShortestSide;
    final wantsLandscape =
        isPhone && widget.controller.value.aspectRatio > 1 && !_propped;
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

  /// Hides the controls, on a tap even while the video is paused: that is how
  /// to see the whole of a still frame.
  void _hideControls() {
    // A second finger must not take the seek bar from under the first.
    if (_seeking) return;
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
    final fold = _foldAcross(context);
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
            child: fold != null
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
        if (_keepControls)
          _buildVideo()
        else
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
        child: VideoWithBuffering(
          controller: widget.controller,
          loadingAhead: widget.loadingAhead,
        ),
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
          onSeek: widget.onSeek ?? widget.controller.seekTo,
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
