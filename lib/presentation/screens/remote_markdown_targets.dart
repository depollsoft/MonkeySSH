import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../domain/services/remote_file_service.dart';

/// File extensions the SFTP browser opens in the rendered Markdown view.
const _markdownExtensions = {'.md', '.markdown', '.mdown', '.mkd', '.mkdn'};

/// Link schemes a rendered document may hand to the system.
const _externalLinkSchemes = {'http', 'https', 'mailto', 'tel'};

final _schemePattern = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.\-]*):');

/// Whether [filename] is a Markdown document the SFTP browser renders.
bool isMarkdownFileName(String filename) =>
    _markdownExtensions.contains(path.extension(filename).toLowerCase());

/// Where a link in a rendered Markdown document points.
@immutable
sealed class MarkdownLinkTarget {
  const MarkdownLinkTarget();
}

/// A heading in the same document, such as `#installation`.
final class MarkdownAnchorTarget extends MarkdownLinkTarget {
  /// Creates an in-document anchor target.
  const MarkdownAnchorTarget(this.fragment);

  /// The decoded fragment, without the leading `#`.
  final String fragment;

  @override
  bool operator ==(Object other) =>
      other is MarkdownAnchorTarget && other.fragment == fragment;

  @override
  int get hashCode => fragment.hashCode;

  @override
  String toString() => 'MarkdownAnchorTarget($fragment)';
}

/// A web, mail or phone link the system opens.
final class MarkdownExternalTarget extends MarkdownLinkTarget {
  /// Creates an external link target.
  const MarkdownExternalTarget(this.uri);

  /// The link to open outside the app.
  final Uri uri;

  @override
  bool operator ==(Object other) =>
      other is MarkdownExternalTarget && other.uri == uri;

  @override
  int get hashCode => uri.hashCode;

  @override
  String toString() => 'MarkdownExternalTarget($uri)';
}

/// A file or folder on the host the document was read from.
final class MarkdownRemotePathTarget extends MarkdownLinkTarget {
  /// Creates a remote path target.
  const MarkdownRemotePathTarget(
    this.path, {
    this.fragment,
    this.rootRelative = false,
  });

  /// The normalized absolute remote path.
  final String path;

  /// The decoded fragment, when the link names a heading in that file.
  final String? fragment;

  /// Whether the link started with `/`. On GitHub such a link names a path
  /// from the repository root, so a host path that does not exist is worth
  /// retrying there.
  final bool rootRelative;

  @override
  bool operator ==(Object other) =>
      other is MarkdownRemotePathTarget &&
      other.path == path &&
      other.fragment == fragment &&
      other.rootRelative == rootRelative;

  @override
  int get hashCode => Object.hash(path, fragment, rootRelative);

  @override
  String toString() => 'MarkdownRemotePathTarget($path#$fragment)';
}

/// A link the rendered view refuses to follow, such as `javascript:`.
final class MarkdownUnsupportedTarget extends MarkdownLinkTarget {
  /// Creates an unsupported link target.
  const MarkdownUnsupportedTarget(this.href);

  /// The link as written in the document.
  final String href;

  @override
  bool operator ==(Object other) =>
      other is MarkdownUnsupportedTarget && other.href == href;

  @override
  int get hashCode => href.hashCode;

  @override
  String toString() => 'MarkdownUnsupportedTarget($href)';
}

/// Resolves a link written in the document at [documentPath].
///
/// Relative links resolve against the document's folder, the way a browser
/// resolves them against a page. Links that start with `/` name a path on the
/// host. Queries are dropped because SFTP has no use for them.
MarkdownLinkTarget resolveMarkdownLinkTarget(
  String href, {
  required String documentPath,
}) {
  final trimmed = href.trim();
  if (trimmed.isEmpty) {
    return MarkdownUnsupportedTarget(href);
  }
  if (trimmed.startsWith('#')) {
    return MarkdownAnchorTarget(_decode(trimmed.substring(1)));
  }
  if (trimmed.startsWith('//')) {
    final uri = Uri.tryParse('https:$trimmed');
    return uri == null
        ? MarkdownUnsupportedTarget(href)
        : MarkdownExternalTarget(uri);
  }
  final scheme = _schemePattern.firstMatch(trimmed)?.group(1)?.toLowerCase();
  if (scheme != null) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !_externalLinkSchemes.contains(scheme)) {
      return MarkdownUnsupportedTarget(href);
    }
    return MarkdownExternalTarget(uri);
  }

  final fragmentStart = trimmed.indexOf('#');
  final beforeFragment = fragmentStart < 0
      ? trimmed
      : trimmed.substring(0, fragmentStart);
  final fragment = fragmentStart < 0
      ? null
      : _decode(trimmed.substring(fragmentStart + 1));
  final queryStart = beforeFragment.indexOf('?');
  final rawPath = queryStart < 0
      ? beforeFragment
      : beforeFragment.substring(0, queryStart);
  if (rawPath.isEmpty) {
    return fragment == null || fragment.isEmpty
        ? MarkdownUnsupportedTarget(href)
        : MarkdownAnchorTarget(fragment);
  }
  final decoded = _decode(rawPath);
  return MarkdownRemotePathTarget(
    resolveMarkdownRemotePath(decoded, documentPath: documentPath),
    fragment: fragment == null || fragment.isEmpty ? null : fragment,
    rootRelative: decoded.startsWith('/'),
  );
}

/// Resolves [relativeOrAbsolute] against the folder of [documentPath].
///
/// Windows hosts name paths from a drive (`C:/Users` or `/C:/Users`), and
/// `..` stops at the drive root the way it stops at `/`.
String resolveMarkdownRemotePath(
  String relativeOrAbsolute, {
  required String documentPath,
}) {
  if (relativeOrAbsolute.startsWith('/')) {
    // Collapses `.` and `..` only; a file name keeps its spaces and
    // backslashes.
    return joinRemotePath('/', relativeOrAbsolute);
  }
  return joinRemotePath(parentSftpPath(documentPath), relativeOrAbsolute);
}

/// Where an image in a rendered Markdown document is loaded from.
@immutable
sealed class MarkdownImageSource {
  const MarkdownImageSource();

  /// A stable key for caching the loaded bytes.
  String get cacheKey;
}

/// An image read from the host over SFTP.
final class MarkdownRemoteImageSource extends MarkdownImageSource {
  /// Creates a remote image source.
  const MarkdownRemoteImageSource(this.path, {this.rootRelativeFrom});

  /// The normalized absolute remote path.
  final String path;

  /// For a `src` that started with `/`, the document that named it, so a
  /// missing host path can be retried from that document's repository root.
  final String? rootRelativeFrom;

  @override
  String get cacheKey => rootRelativeFrom == null
      ? 'sftp:$path'
      : 'sftp:$path@${_directoryOf(rootRelativeFrom!)}';

  @override
  bool operator ==(Object other) =>
      other is MarkdownRemoteImageSource &&
      other.path == path &&
      other.rootRelativeFrom == rootRelativeFrom;

  @override
  int get hashCode => Object.hash(path, rootRelativeFrom);

  @override
  String toString() => 'MarkdownRemoteImageSource($path)';
}

/// An image fetched from the web.
final class MarkdownWebImageSource extends MarkdownImageSource {
  /// Creates a web image source.
  const MarkdownWebImageSource(this.uri);

  /// The `http` or `https` image address.
  final Uri uri;

  @override
  String get cacheKey => 'web:$uri';

  @override
  bool operator ==(Object other) =>
      other is MarkdownWebImageSource && other.uri == uri;

  @override
  int get hashCode => uri.hashCode;

  @override
  String toString() => 'MarkdownWebImageSource($uri)';
}

/// An image embedded in the document as a `data:` URI.
final class MarkdownDataImageSource extends MarkdownImageSource {
  /// Creates an embedded image source.
  const MarkdownDataImageSource(this.uri);

  /// The `data:` URI.
  final Uri uri;

  @override
  String get cacheKey => 'data:${uri.hashCode}:${uri.toString().length}';

  @override
  bool operator ==(Object other) =>
      other is MarkdownDataImageSource && other.uri == uri;

  @override
  int get hashCode => uri.hashCode;

  @override
  String toString() => 'MarkdownDataImageSource(${uri.data?.mimeType})';
}

/// Resolves an image `src` written in the document at [documentPath], or
/// returns null for sources the view cannot load.
MarkdownImageSource? resolveMarkdownImageSource(
  String src, {
  required String documentPath,
}) {
  final trimmed = src.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  if (trimmed.startsWith('//')) {
    final uri = Uri.tryParse('https:$trimmed');
    return uri == null ? null : MarkdownWebImageSource(uri);
  }
  final scheme = _schemePattern.firstMatch(trimmed)?.group(1)?.toLowerCase();
  if (scheme != null) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return null;
    }
    return switch (scheme) {
      'http' || 'https' => MarkdownWebImageSource(uri),
      'data' when uri.data != null => MarkdownDataImageSource(uri),
      _ => null,
    };
  }
  final queryOrFragment = trimmed.indexOf(RegExp('[?#]'));
  final rawPath = queryOrFragment < 0
      ? trimmed
      : trimmed.substring(0, queryOrFragment);
  if (rawPath.isEmpty) {
    return null;
  }
  final decoded = _decode(rawPath);
  return MarkdownRemoteImageSource(
    resolveMarkdownRemotePath(decoded, documentPath: documentPath),
    rootRelativeFrom: decoded.startsWith('/') ? documentPath : null,
  );
}

String _directoryOf(String remotePath) => parentSftpPath(remotePath);

final _malformedPercentEscape = RegExp('%(?![0-9a-fA-F]{2})');

String _decode(String value) {
  if (!value.contains('%') || _malformedPercentEscape.hasMatch(value)) {
    return value;
  }
  try {
    return Uri.decodeFull(value);
  } on FormatException {
    return value;
  }
}
