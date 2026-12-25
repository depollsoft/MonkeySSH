// ignore_for_file: public_member_api_docs

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

/// Plays a clip of [duration] and [size] by changing its value only. Audio has
/// no size.
class FakeVideoController extends ValueNotifier<VideoPlayerValue>
    implements VideoPlayerController {
  FakeVideoController({
    this.duration = const Duration(seconds: 63),
    this.size = Size.zero,
    this.failInitialize = false,
  }) : super(const VideoPlayerValue.uninitialized());

  final Duration duration;
  final Size size;
  final bool failInitialize;
  int playCount = 0;
  int pauseCount = 0;
  Duration? lastSeek;
  bool disposed = false;

  @override
  int get playerId => VideoPlayerController.kUninitializedPlayerId;

  @override
  Future<void> initialize() async {
    if (failInitialize) {
      throw PlatformException(code: 'VideoError', message: 'unsupported');
    }
    value = value.copyWith(duration: duration, size: size, isInitialized: true);
  }

  @override
  Future<void> play() async {
    playCount++;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    lastSeek = position;
    value = value.copyWith(position: position);
  }

  /// Stops playback with an error.
  void fail() => value = const VideoPlayerValue.erroneous('decoder gone');

  @override
  Future<void> dispose() async {
    disposed = true;
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
