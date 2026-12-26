/// `inflateZlibPlatform` inflates zlib-compressed bytes, returning `null` on
/// invalid data or if the output would exceed `maxBytes`.
library;

export 'package:xterm/src/utils/zlib_inflate_stub.dart'
    if (dart.library.io) 'package:xterm/src/utils/zlib_inflate_io.dart';
