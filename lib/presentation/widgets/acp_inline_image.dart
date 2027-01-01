import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_late_picture.dart';
import '../models/acp_timeline.dart';
import 'scroll_anchoring_sliver_list.dart';

/// Maximum number of decoded bytes [AcpInlineImage] will accept for inline
/// display before rejecting the input.
///
/// Exposed so attachment/composer controllers can enforce the same ceiling
/// when deciding whether to inline an image or fall back to a resource link.
const int kAcpMaxInlineImageBytes = kAcpAttachmentImageDisplayMaxBytes;

/// Default decode dimension (in pixels) applied to the longer image edge when
/// no explicit decode hint is present, to bound decode memory.
const int kAcpDefaultImageDecodeDimension = 1080;

/// Upper bound applied to the longer target edge, so no decode hint (or
/// intrinsic size) can exceed it.
const int kAcpMaxImageDecodeDimension = 4096;

/// Maximum number of pixels in the *decoded* bitmap. Both target dimensions
/// are scaled down together (preserving aspect ratio) so their product never
/// exceeds this bound.
const int kAcpMaxImageDecodePixels = 4096 * 4096; // ~16.7 MP

/// Maximum intrinsic pixel count accepted from the encoded header. Larger
/// declared dimensions are treated as a decompression bomb and rejected before
/// any decode is attempted.
const int kAcpMaxDecodableSourcePixels = 100 * 1000 * 1000; // 100 MP

/// The title the full-screen viewer shows for [image]: its label, else the
/// file name from its URI, else "Image".
///
/// A literal remote path is split on `/` as written, the same way the image
/// is read, because parsing it as a URI would percent-decode the name and
/// throw on an escape that is not UTF-8.
String acpImageViewerTitle(AcpImageContent image) {
  final label = image.label?.trim();
  if (label != null && label.isNotEmpty) {
    return label;
  }
  final uri = image.uri?.trim();
  if (uri == null || uri.isEmpty || uri.startsWith('data:')) {
    return 'Image';
  }
  String? name;
  if (uri.startsWith('/') ||
      uri.startsWith('~') ||
      RegExp('^[A-Za-z]:/').hasMatch(uri)) {
    name = uri.split('/').lastWhere((s) => s.isNotEmpty, orElse: () => '');
  } else {
    try {
      final segments = Uri.parse(uri).pathSegments;
      name = segments.lastWhere((s) => s.isNotEmpty, orElse: () => '');
    } on FormatException {
      name = null;
    }
  }
  return name == null || name.isEmpty ? 'Image' : name;
}

const int _acpInlineImageCacheBudgetBytes = 32 * 1024 * 1024;
const int _acpInlineDataImageWorkerThresholdChars = 64 * 1024;
const int _acpInlineImageSizeMemoryEntries = 512;

final _acpInlineImageCache = _AcpInlineImageCache();
final _acpInlineImageSizes = _AcpInlineImageSizes();
var _acpInlineDataImageDecodeCount = 0;

/// Clears the bounded inline-image cache, the remembered image sizes and the
/// data decode counter in tests.
@visibleForTesting
void clearAcpInlineImageCache() {
  _acpInlineImageCache.clear();
  _acpInlineImageSizes.clear();
  _acpInlineDataImageDecodeCount = 0;
}

/// Number of immutable data images currently retained by the bounded cache.
@visibleForTesting
int get acpInlineImageCacheEntryCount => _acpInlineImageCache.length;

/// Number of base64 data-image decodes since the cache was last cleared.
@visibleForTesting
int get acpInlineDataImageDecodeCount => _acpInlineDataImageDecodeCount;

Uint8List? _decodeInlineDataImage(String uri) {
  try {
    return Uri.parse(uri).data?.contentAsBytes();
  } on Object {
    return null;
  }
}

String? _imageCacheKey(AcpImageContent image) =>
    image.sourceKind == AcpImageSourceKind.dataUri
    ? image.dataUri ?? image.uri
    : null;

final class _CachedInlineImage {
  const _CachedInlineImage({
    required this.bytes,
    required this.intrinsicWidth,
    required this.intrinsicHeight,
    required this.retainedBytes,
  });

  final Uint8List bytes;
  final int intrinsicWidth;
  final int intrinsicHeight;
  final int retainedBytes;
}

final class _AcpInlineImageCache {
  final _entries = <String, _CachedInlineImage>{};
  var _retainedBytes = 0;

  int get length => _entries.length;

  _CachedInlineImage? read(String uri) {
    final entry = _entries.remove(uri);
    if (entry != null) _entries[uri] = entry;
    return entry;
  }

  void write(
    String uri,
    Uint8List bytes, {
    required int intrinsicWidth,
    required int intrinsicHeight,
  }) {
    final retainedBytes = uri.length * 2 + bytes.lengthInBytes;
    if (retainedBytes > _acpInlineImageCacheBudgetBytes) return;
    final previous = _entries.remove(uri);
    if (previous != null) _retainedBytes -= previous.retainedBytes;
    final entry = _CachedInlineImage(
      bytes: bytes,
      intrinsicWidth: intrinsicWidth,
      intrinsicHeight: intrinsicHeight,
      retainedBytes: retainedBytes,
    );
    _entries[uri] = entry;
    _retainedBytes += retainedBytes;
    while (_retainedBytes > _acpInlineImageCacheBudgetBytes &&
        _entries.isNotEmpty) {
      final oldestKey = _entries.keys.first;
      _retainedBytes -= _entries.remove(oldestKey)!.retainedBytes;
    }
  }

  void clear() {
    _entries.clear();
    _retainedBytes = 0;
  }

  void remove(String key) {
    final entry = _entries.remove(key);
    if (entry != null) _retainedBytes -= entry.retainedBytes;
  }
}

/// The intrinsic sizes of images that have loaded, so an image that mounts
/// again (scrolled back into a transcript) takes its size before it loads.
///
/// Without it, the image would show a loading placeholder of another height
/// and then resize when its bytes arrive, moving everything after it. File
/// and network images are remembered by URI, in-memory ones by the content
/// object. Data images keep their size in [_AcpInlineImageCache].
final class _AcpInlineImageSizes {
  final _byUri = <String, (int, int)>{};
  var _byContent = Expando<(int, int)>('ACP inline image size');

  (int, int)? read(AcpImageContent image) {
    switch (image.sourceKind) {
      case AcpImageSourceKind.bytes:
        return _byContent[image];
      case AcpImageSourceKind.fileUri:
      case AcpImageSourceKind.networkUri:
        final uri = image.uri;
        if (uri == null) return null;
        final size = _byUri.remove(uri);
        if (size != null) _byUri[uri] = size;
        return size;
      case AcpImageSourceKind.dataUri:
      case AcpImageSourceKind.latePicture:
        return null;
    }
  }

  void write(AcpImageContent image, int width, int height) {
    switch (image.sourceKind) {
      case AcpImageSourceKind.bytes:
        _byContent[image] = (width, height);
      case AcpImageSourceKind.fileUri:
      case AcpImageSourceKind.networkUri:
        final uri = image.uri;
        if (uri == null) return;
        _byUri
          ..remove(uri)
          ..[uri] = (width, height);
        if (_byUri.length > _acpInlineImageSizeMemoryEntries) {
          _byUri.remove(_byUri.keys.first);
        }
      case AcpImageSourceKind.dataUri:
      case AcpImageSourceKind.latePicture:
        break;
    }
  }

  void clear() {
    _byUri.clear();
    _byContent = Expando<(int, int)>('ACP inline image size');
  }
}

/// Resolves an [AcpImageContent] that is not already in memory (e.g. a
/// `file:` or `http(s):` URI) to raw bytes.
///
/// Returning `null` signals that the image could not be resolved. No network
/// or filesystem access is performed by [AcpInlineImage] itself; a resolver
/// must be supplied for non-inline sources.
typedef AcpImageResolver = Future<Uint8List?> Function(AcpImageContent image);

/// Inherited image actions shared by deeply nested ACP content renderers.
class AcpImageActions extends InheritedWidget {
  /// Creates an image action scope.
  const AcpImageActions({
    required super.child,
    super.key,
    this.resolver,
    this.onTap,
  });

  /// Resolver for non-inline image sources.
  final AcpImageResolver? resolver;

  /// Full-screen/open action for tapped images.
  final ValueChanged<AcpImageContent>? onTap;

  /// Returns the nearest image action scope, if any.
  static AcpImageActions? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AcpImageActions>();

  @override
  bool updateShouldNotify(AcpImageActions oldWidget) =>
      resolver != oldWidget.resolver || onTap != oldWidget.onTap;
}

/// Renders an inline image from in-memory bytes, a `data:` URI, or a
/// caller-resolved `file:`/`http(s):` URI, inside a bounded, rounded frame.
///
/// Network and file URIs are only fetched when a [resolver] is provided; there
/// is no implicit network access. Byte payloads larger than [maxBytes] are
/// rejected before decoding. The encoded header's intrinsic dimensions are
/// inspected (via [ui.ImageDescriptor]) before decoding so that *both* target
/// dimensions are bounded — the longer edge to [kAcpMaxImageDecodeDimension]
/// and the total decoded pixels to [kAcpMaxImageDecodePixels] — while
/// preserving aspect ratio. Non-positive decode hints and decompression-bomb
/// dimensions surface as accessible error placeholders. Stale asynchronous
/// completions can never overwrite a newer image (generation guarded).
class AcpInlineImage extends StatefulWidget {
  /// Creates an inline image.
  const AcpInlineImage({
    required this.image,
    super.key,
    this.resolver,
    this.onTap,
    this.maxWidth = 360,
    this.maxHeight = 260,
    this.maxBytes = kAcpMaxInlineImageBytes,
    this.defaultDecodeDimension = kAcpDefaultImageDecodeDimension,
    this.showFrame = true,
    this.placeholder,
  });

  /// The image to render.
  final AcpImageContent image;

  /// Resolves non-inline images to bytes; required for file/network URIs.
  final AcpImageResolver? resolver;

  /// Called when the image is tapped (e.g. to open a full-screen viewer).
  final ValueChanged<AcpImageContent>? onTap;

  /// Maximum rendered width.
  final double maxWidth;

  /// Maximum rendered height.
  final double maxHeight;

  /// Maximum accepted decoded byte length; larger payloads are rejected.
  final int maxBytes;

  /// Longer-edge decode budget applied when [AcpImageContent] carries no hint.
  final int defaultDecodeDimension;

  /// Whether to draw the rounded inline-card border around the image.
  final bool showFrame;

  /// Shown instead of the usual progress and error boxes, for an image too
  /// small to hold them.
  final Widget? placeholder;

  @override
  State<AcpInlineImage> createState() => _AcpInlineImageState();
}

enum _ImageState { waiting, loading, ready, needsResolver, error, tooLarge }

/// The late pictures that are here by now, as images with their data.
final _arrivedImages = Expando<AcpImageContent>('ACP arrived image');

AcpImageContent _arrivedImage(AcpImageContent image, String data) =>
    _arrivedImages[image] ??= AcpImageContent(
      dataUri: data.startsWith('data:')
          ? data
          : 'data:${image.mimeType ?? 'application/octet-stream'}'
                ';base64,$data',
      uri: image.uri,
      mimeType: image.mimeType,
      label: image.label,
      decodeWidth: image.decodeWidth,
      decodeHeight: image.decodeHeight,
    );

/// Outcome of inspecting the encoded header and computing decode targets.
enum _DecodeOutcome { ok, invalid, bomb }

class _AcpInlineImageState extends State<AcpInlineImage> {
  _ImageState _state = _ImageState.loading;
  Uint8List? _bytes;
  int? _decodeWidth;
  int? _decodeHeight;
  AcpImageContent? _fallback;

  /// The picture of the host that this image listens to, and the image with its
  /// data once that is here.
  AcpLatePicture? _latePicture;
  AcpImageContent? _arrived;

  /// Whether [_latePicture] knows that it is on screen here.
  var _shows = false;
  ScrollPosition? _pictureScroll;
  var _visibilityPending = false;

  AcpImageContent get _image => _arrived ?? widget.image;

  /// The decode size from an earlier load or a late-picture mark, so the
  /// loading placeholder takes the size the image will have.
  (int, int)? _expectedSize;

  // Monotonic guard so stale async completions from a previous image or
  // resolver cannot overwrite the current one.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(AcpInlineImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image != widget.image ||
        oldWidget.resolver != widget.resolver ||
        oldWidget.maxBytes != widget.maxBytes ||
        oldWidget.defaultDecodeDimension != widget.defaultDecodeDimension) {
      _resolve();
    }
  }

  @override
  void dispose() {
    _listenTo(null);
    super.dispose();
  }

  void _listenTo(AcpLatePicture? picture) {
    if (identical(picture, _latePicture)) return;
    _pictureScroll?.removeListener(_checkPictureVisibility);
    _pictureScroll = null;
    _showLatePicture(shows: false);
    _latePicture?.changes.removeListener(_onLatePicture);
    _latePicture = picture?..changes.addListener(_onLatePicture);
  }

  void _watchPictureVisibility() {
    final active =
        _latePicture?.isMissing == true && TickerMode.valuesOf(context).enabled;
    final scroll = active ? Scrollable.maybeOf(context)?.position : null;
    if (scroll != _pictureScroll) {
      _pictureScroll?.removeListener(_checkPictureVisibility);
      _pictureScroll = scroll?..addListener(_checkPictureVisibility);
    }
    if (scroll == null) {
      _showLatePicture(shows: active);
    } else {
      _checkPictureVisibility();
    }
  }

  // A single tool row can contain many pictures. Check each missing picture
  // after layout, including the same small margin that the chat list caches.
  // Scrolling never has to rebuild the image to change which ones are wanted.
  void _checkPictureVisibility() {
    if (_visibilityPending) return;
    _visibilityPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityPending = false;
      if (!mounted || _pictureScroll == null) return;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) {
        _showLatePicture(shows: false);
        return;
      }
      final viewport = RenderAbstractViewport.maybeOf(box);
      _showLatePicture(
        shows:
            viewport == null ||
            viewport.paintBounds
                .inflate(RenderAbstractViewport.defaultCacheExtent)
                .overlaps(
                  MatrixUtils.transformRect(
                    box.getTransformTo(viewport),
                    box.paintBounds,
                  ),
                ),
      );
    });
  }

  void _showLatePicture({required bool shows}) {
    final picture = _latePicture;
    if (picture == null || shows == _shows) return;
    _shows = shows;
    shows ? picture.show() : picture.hide();
  }

  void _onLatePicture() {
    final picture = _latePicture;
    if (!mounted || picture == null) return;
    if (picture.isMissing) {
      _set(picture.isComing ? _ImageState.loading : _ImageState.waiting);
    } else {
      unawaited(_resolve());
    }
  }

  /// Keeps the place of [picture], which is not here.
  Future<void> _awaitLatePicture(AcpLatePicture picture, int generation) async {
    if (picture.isGone) {
      _expectedSize = null;
      _set(_ImageState.error);
      return _tryFallback(generation);
    }
    _set(_ImageState.loading);
    // The chat hears in a moment that it is on screen, and says then whether it
    // can get it.
    scheduleMicrotask(() {
      if (_isCurrent(generation)) _onLatePicture();
    });
  }

  bool _withinLimit(int byteLength) => byteLength <= widget.maxBytes;

  bool _isCurrent(int generation) => mounted && generation == _generation;

  void _set(_ImageState state, {Uint8List? bytes, int? width, int? height}) {
    if (!mounted) {
      return;
    }
    setState(() {
      _state = state;
      _bytes = bytes;
      _decodeWidth = width;
      _decodeHeight = height;
    });
  }

  Future<void> _resolve() async {
    final generation = ++_generation;
    _fallback = _arrived = null;
    final late = widget.image.latePicture;
    _listenTo(late);
    if (late?.data case final data?) {
      _arrived = _arrivedImage(widget.image, data);
    }
    final image = _image;

    // Validate decode hints synchronously: hints must be positive.
    final hintW = image.decodeWidth;
    final hintH = image.decodeHeight;
    if ((hintW != null && hintW <= 0) || (hintH != null && hintH <= 0)) {
      _set(_ImageState.error);
      return;
    }
    // Keep the mark's dimensions while the arriving data URI decodes, too.
    final remembered = _acpInlineImageSizes.read(image);
    final size =
        remembered ??
        switch ((late?.width, late?.height)) {
          (final width?, final height?)
              when width * height <= kAcpMaxDecodableSourcePixels =>
            (width, height),
          _ => null,
        };
    _expectedSize = size == null
        ? null
        : _targetDimensions(size.$1, size.$2, image);
    if (late != null && _arrived == null) {
      return _awaitLatePicture(late, generation);
    }

    final bytes = image.sourceKind == AcpImageSourceKind.bytes
        ? image.bytes
        : null;
    if (remembered != null && bytes != null) {
      // The same in-memory image passed the header checks when it loaded.
      if (!_withinLimit(bytes.lengthInBytes)) {
        _set(_ImageState.tooLarge);
        return;
      }
      final (width, height) = _expectedSize!;
      _set(_ImageState.ready, bytes: bytes, width: width, height: height);
      return;
    }

    final cacheKey = _imageCacheKey(image);
    if (cacheKey != null) {
      final cached = _acpInlineImageCache.read(cacheKey);
      if (cached != null) {
        if (!_withinLimit(cached.bytes.lengthInBytes)) {
          _set(_ImageState.tooLarge);
          return;
        }
        final (width, height) = _targetDimensions(
          cached.intrinsicWidth,
          cached.intrinsicHeight,
          image,
        );
        _set(
          _ImageState.ready,
          bytes: cached.bytes,
          width: width,
          height: height,
        );
        return;
      }
    }

    Uint8List? resolvedBytes;
    switch (image.sourceKind) {
      case AcpImageSourceKind.bytes:
        resolvedBytes = bytes;
      case AcpImageSourceKind.dataUri:
        resolvedBytes = await _decodeDataUriBytes(
          image.dataUri ?? image.uri!,
          generation,
        );
        if (_isCurrent(generation) &&
            resolvedBytes == null &&
            _state == _ImageState.error) {
          await _tryFallback(generation);
        }
      case AcpImageSourceKind.fileUri:
      case AcpImageSourceKind.networkUri:
        resolvedBytes = await _resolveBytes(image, generation);
      case AcpImageSourceKind.latePicture:
        break;
    }
    if (!_isCurrent(generation) || resolvedBytes == null) {
      return;
    }
    if (!_withinLimit(resolvedBytes.length)) {
      _set(_ImageState.tooLarge);
      return;
    }
    await _decodeAndReady(resolvedBytes, image, generation, cacheKey);
  }

  Future<void> _tryFallback(int generation) async {
    final image = _image;
    final uri = image.uri;
    if (_fallback != null ||
        (image.dataUri == null && image.latePicture == null) ||
        uri == null ||
        uri.isEmpty) {
      return;
    }
    final fallback = _fallback = AcpImageContent(
      uri: uri,
      mimeType: image.mimeType,
      label: image.label,
      decodeWidth: image.decodeWidth,
      decodeHeight: image.decodeHeight,
    );
    final bytes = fallback.sourceKind == AcpImageSourceKind.dataUri
        ? await _decodeDataUriBytes(uri, generation)
        : await _resolveBytes(fallback, generation);
    if (!_isCurrent(generation) || bytes == null) return;
    if (!_withinLimit(bytes.length)) {
      _set(_ImageState.tooLarge);
      return;
    }
    // Never cache bytes read from the file under the broken inline payload.
    await _decodeAndReady(bytes, fallback, generation, null);
  }

  Future<Uint8List?> _decodeDataUriBytes(String uri, int generation) async {
    _acpInlineDataImageDecodeCount++;
    try {
      // Count only the payload, including base64 padding, so an image at
      // exactly the byte limit is accepted regardless of its URI header.
      final separator = uri.indexOf(',');
      final encodedLength = uri.length - separator - 1;
      final isBase64 =
          separator >= 0 &&
          uri.substring(0, separator).toLowerCase().endsWith(';base64');
      final padding = uri.endsWith('==') ? 2 : (uri.endsWith('=') ? 1 : 0);
      final estimatedBytes = isBase64
          ? (encodedLength * 3) ~/ 4 - padding
          : encodedLength;
      if (estimatedBytes > widget.maxBytes) {
        _set(_ImageState.tooLarge);
        return null;
      }
      final bytes = uri.length >= _acpInlineDataImageWorkerThresholdChars
          ? await compute(
              _decodeInlineDataImage,
              uri,
              debugLabel: 'decode ACP inline data image',
            )
          : _decodeInlineDataImage(uri);
      if (!_isCurrent(generation)) return null;
      if (bytes == null || bytes.isEmpty) {
        _set(_ImageState.error);
        return null;
      }
      return bytes;
    } on Object {
      if (_isCurrent(generation)) _set(_ImageState.error);
      return null;
    }
  }

  Future<Uint8List?> _resolveBytes(
    AcpImageContent image,
    int generation,
  ) async {
    final resolver = widget.resolver;
    if (resolver == null) {
      _set(_ImageState.needsResolver);
      return null;
    }
    _set(_ImageState.loading);
    try {
      final bytes = await resolver(image);
      if (!_isCurrent(generation)) {
        return null;
      }
      if (bytes == null || bytes.isEmpty) {
        _set(_ImageState.error);
        return null;
      }
      return bytes;
    } on Object {
      if (_isCurrent(generation)) {
        _set(_ImageState.error);
      }
      return null;
    }
  }

  Future<void> _decodeAndReady(
    Uint8List bytes,
    AcpImageContent image,
    int generation,
    String? cacheKey,
  ) async {
    final target = await _computeDecodeTarget(bytes, image);
    if (!_isCurrent(generation)) {
      return;
    }
    switch (target.outcome) {
      case _DecodeOutcome.bomb:
        _set(_ImageState.tooLarge);
      case _DecodeOutcome.invalid:
        _set(_ImageState.error);
        await _tryFallback(generation);
      case _DecodeOutcome.ok:
        _acpInlineImageSizes.write(
          image,
          target.intrinsicWidth,
          target.intrinsicHeight,
        );
        if (cacheKey != null) {
          _acpInlineImageCache.write(
            cacheKey,
            bytes,
            intrinsicWidth: target.intrinsicWidth,
            intrinsicHeight: target.intrinsicHeight,
          );
        }
        _set(
          _ImageState.ready,
          bytes: bytes,
          width: target.width,
          height: target.height,
        );
    }
  }

  Future<
    ({
      _DecodeOutcome outcome,
      int width,
      int height,
      int intrinsicWidth,
      int intrinsicHeight,
    })
  >
  _computeDecodeTarget(Uint8List bytes, AcpImageContent image) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final intrinsicWidth = descriptor.width;
      final intrinsicHeight = descriptor.height;
      if (intrinsicWidth <= 0 || intrinsicHeight <= 0) {
        return (
          outcome: _DecodeOutcome.invalid,
          width: 0,
          height: 0,
          intrinsicWidth: 0,
          intrinsicHeight: 0,
        );
      }
      if (intrinsicWidth * intrinsicHeight > kAcpMaxDecodableSourcePixels) {
        return (
          outcome: _DecodeOutcome.bomb,
          width: 0,
          height: 0,
          intrinsicWidth: 0,
          intrinsicHeight: 0,
        );
      }
      final (width, height) = _targetDimensions(
        intrinsicWidth,
        intrinsicHeight,
        image,
      );
      return (
        outcome: _DecodeOutcome.ok,
        width: width,
        height: height,
        intrinsicWidth: intrinsicWidth,
        intrinsicHeight: intrinsicHeight,
      );
    } on Object {
      return (
        outcome: _DecodeOutcome.invalid,
        width: 0,
        height: 0,
        intrinsicWidth: 0,
        intrinsicHeight: 0,
      );
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  /// Computes bounded decode dimensions that preserve the intrinsic aspect
  /// ratio. The longer edge is capped to the hint-or-default budget (never
  /// exceeding [kAcpMaxImageDecodeDimension]) and the total is further scaled
  /// so it never exceeds [kAcpMaxImageDecodePixels].
  (int, int) _targetDimensions(
    int intrinsicWidth,
    int intrinsicHeight,
    AcpImageContent image,
  ) {
    final hintW = image.decodeWidth;
    final hintH = image.decodeHeight;
    var budget = (hintW == null && hintH == null)
        ? widget.defaultDecodeDimension
        : math.max(hintW ?? 0, hintH ?? 0);
    budget = math.min(budget, kAcpMaxImageDecodeDimension);
    if (budget <= 0) {
      budget = math.min(
        widget.defaultDecodeDimension,
        kAcpMaxImageDecodeDimension,
      );
    }

    final longerEdge = math.max(intrinsicWidth, intrinsicHeight);
    var scale = longerEdge > budget ? budget / longerEdge : 1.0;

    final scaledPixels = (intrinsicWidth * scale) * (intrinsicHeight * scale);
    if (scaledPixels > kAcpMaxImageDecodePixels) {
      scale *= math.sqrt(kAcpMaxImageDecodePixels / scaledPixels);
    }

    final width = math.max(1, (intrinsicWidth * scale).round());
    final height = math.max(1, (intrinsicHeight * scale).round());
    return (width, height);
  }

  String get _label => widget.image.label ?? 'Image';

  @override
  Widget build(BuildContext context) {
    if (_latePicture != null) _watchPictureVisibility();
    if (_state != _ImageState.ready) {
      if (widget.placeholder case final placeholder?) return placeholder;
    }
    final scheme = Theme.of(context).colorScheme;
    final child = switch (_state) {
      _ImageState.ready => _buildImage(scheme),
      _ImageState.waiting => _buildWaiting(scheme),
      _ImageState.loading => _buildPlaceholder(
        scheme,
        label: _label,
        showProgress: true,
      ),
      _ImageState.needsResolver => _buildPlaceholder(
        scheme,
        icon: Icons.image_outlined,
        label: _label,
      ),
      _ImageState.error => _buildPlaceholder(
        scheme,
        icon: Icons.broken_image_outlined,
        label: 'Image failed to load',
        isError: true,
      ),
      _ImageState.tooLarge => _buildPlaceholder(
        scheme,
        icon: Icons.warning_amber_rounded,
        label: 'Image too large to display',
        isError: true,
      ),
    };

    final framed = widget.showFrame
        ? ClipRRect(
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            child: _state == _ImageState.ready
                ? child
                : DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: scheme.outline),
                      borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                    ),
                    child: child,
                  ),
          )
        : child;
    // The box takes the image's size as soon as it is known, from the
    // header, or from an earlier load while the bytes are fetched again. An
    // image widget is empty until its bitmap decodes, so sizing to it would
    // collapse the box for a frame and then grow it.
    final reserved = switch (_state) {
      _ImageState.ready => (_decodeWidth!, _decodeHeight!),
      _ImageState.waiting || _ImageState.loading => _expectedSize,
      _ => null,
    };
    final constrained = reserved == null
        ? ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: widget.maxWidth,
              maxHeight: widget.maxHeight,
            ),
            child: framed,
          )
        : ConstrainedBox(
            // Like the image itself: scaled down to fit, never up.
            constraints: BoxConstraints(
              maxWidth: math.min(widget.maxWidth, reserved.$1.toDouble()),
              maxHeight: math.min(widget.maxHeight, reserved.$2.toDouble()),
            ),
            child: AspectRatio(
              aspectRatio: reserved.$1 / reserved.$2,
              child: framed,
            ),
          );

    final onTap = widget.onTap;
    return ScrollAnchoredBox(
      onPaintOffsetChanged: _pictureScroll == null
          ? null
          : _checkPictureVisibility,
      child: Semantics(
        label: _label,
        image: true,
        button: onTap != null,
        child: onTap == null
            ? constrained
            : InkWell(
                onTap: () => onTap(_fallback ?? widget.image),
                borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                child: constrained,
              ),
      ),
    );
  }

  Widget _buildImage(ColorScheme scheme) {
    final generation = _generation;
    return Image.memory(
      _bytes!,
      // A replacement can be ready before the next frame. Without its own key it
      // would take over the broken image's element, and its error with it.
      key: ObjectKey(_bytes),
      fit: BoxFit.contain,
      cacheWidth: _decodeWidth,
      cacheHeight: _decodeHeight,
      errorBuilder: (context, error, stack) {
        // The header was readable but the bitmap is not. The box is sized for
        // the image, which can be too small for the error row, so leave the
        // ready state and let the error placeholder take its own size.
        _failDecodeAfterFrame(generation);
        return const SizedBox.shrink();
      },
    );
  }

  void _failDecodeAfterFrame(int generation) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isCurrent(generation) && _state == _ImageState.ready) {
        final key = _imageCacheKey(_image);
        if (_fallback == null && key != null) _acpInlineImageCache.remove(key);
        _set(_ImageState.error);
        unawaited(_tryFallback(generation));
      }
    });
  }

  /// The place of an image that is still on the host, which cannot be asked for
  /// it now. It takes the size that the image will have.
  Widget _buildWaiting(ColorScheme scheme) => ColoredBox(
    color: scheme.outlineVariant,
    child: SizedBox(
      width: widget.maxWidth,
      height: 120,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: _buildPlaceholder(
          scheme,
          icon: Icons.image_not_supported_outlined,
          label: 'Image not available',
        ),
      ),
    ),
  );

  Widget _buildPlaceholder(
    ColorScheme scheme, {
    required String label,
    IconData? icon,
    bool showProgress = false,
    bool isError = false,
  }) {
    final foreground = isError ? scheme.error : scheme.onSurfaceVariant;
    if (showProgress) {
      return ColoredBox(
        color: scheme.outlineVariant,
        child: SizedBox(
          width: widget.maxWidth,
          height: 120,
          child: Center(
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: scheme.primary,
              ),
            ),
          ),
        ),
      );
    }
    return ColoredBox(
      color: scheme.outlineVariant,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: FluttyTheme.spacingMd,
          vertical: FluttyTheme.spacingSm,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, color: foreground, size: 20),
              const SizedBox(width: FluttyTheme.spacingSm),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: foreground),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
