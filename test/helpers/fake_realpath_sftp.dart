import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

/// An SFTP client that only resolves the paths it was given.
final class FakeRealpathSftp extends Fake implements SftpClient {
  /// Creates a client for a host with these paths.
  FakeRealpathSftp({
    required this.existingRealpaths,
    this.danglingLinks = const {},
  });

  /// Each path that exists, and the path it resolves to.
  final Map<String, String> existingRealpaths;

  /// Symlinks whose target does not exist.
  final Set<String> danglingLinks;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (followLink) {
      if (existingRealpaths.containsKey(path)) return SftpFileAttrs();
      // ignore: only_throw_errors
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
    }
    if (existingRealpaths.containsKey(path) || danglingLinks.contains(path)) {
      return SftpFileAttrs();
    }
    // ignore: only_throw_errors
    throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
  }

  @override
  Future<String> absolute(String path) async {
    final target = existingRealpaths[path];
    if (target == null) {
      // ignore: only_throw_errors
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
    }
    return target;
  }
}
