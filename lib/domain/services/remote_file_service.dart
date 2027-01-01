import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

import '../models/auto_connect_command.dart'
    show terminalControlCharacterPattern;
import 'diagnostics_log_service.dart';
import 'shell_quoting.dart';
import 'ssh_error_policy.dart';

export 'shell_quoting.dart' show shellEscapePosix;

final _sftpWindowsDriveRootPattern = RegExp(r'^/?[A-Za-z]:(?:/|$)');
final _windowsDriveSftpPathPattern = RegExp(r'^/?[A-Za-z]:(?:[/\\]|$)');

/// Display path for files pasted directly into a terminal session.
const remoteClipboardUploadDirectoryDisplay = '~/.cache/monkeyssh/uploads';

/// Windows display path for files pasted directly into a terminal session.
const remoteClipboardWindowsUploadDirectoryDisplay =
    r'%USERPROFILE%\.cache\monkeyssh\uploads';

/// Private directory permissions for terminal upload staging directories.
final remoteUploadDirectoryMode = SftpFileMode(
  groupRead: false,
  groupWrite: false,
  groupExecute: false,
  otherRead: false,
  otherWrite: false,
  otherExecute: false,
);

/// The setuid and setgid permission bits.
const _setIdBits = 0xC00;

/// Private file permissions for terminal upload staging files.
final remoteUploadFileMode = SftpFileMode(
  userExecute: false,
  groupRead: false,
  groupWrite: false,
  groupExecute: false,
  otherRead: false,
  otherWrite: false,
  otherExecute: false,
);

/// Permission bits and group that [applyNewRemoteFileAccess] gave a file.
typedef RemoteNewFileAccess = ({int permissions, int? groupID});

/// Gives a file this client just created the permission bits [permissions]
/// of the file it stands in for and, when they let the group do more than
/// everyone else, that file's group [groupID].
///
/// [created] holds the new file's attributes before any content went in. A
/// new file lands in the server's default group, and its owner can only
/// move it to a group they belong to. When it cannot be moved to [groupID],
/// or that group is unknown, its group gets only what everyone else gets,
/// so nobody can open the new file who could not open the original.
Future<RemoteNewFileAccess> applyNewRemoteFileAccess({
  required Future<void> Function(SftpFileAttrs attrs) setStat,
  required SftpFileAttrs? created,
  required int permissions,
  required int? groupID,
}) async {
  var bits = permissions & 0x1FF;
  var group = created?.groupID;
  final groupBits = (bits >> 3) & 7;
  final otherBits = bits & 7;
  if (groupBits & ~otherBits != 0 && (groupID == null || group != groupID)) {
    final owner = created?.userID;
    if (groupID != null && owner != null) {
      try {
        await setStat(SftpFileAttrs(userID: owner, groupID: groupID));
        group = groupID;
      } on SftpStatusError {
        // The owner is not a member of that group.
      }
    }
    if (groupID == null || group != groupID) {
      bits = (bits & ~0x38) | (otherBits << 3);
    }
  }
  await setStat(SftpFileAttrs(mode: SftpFileMode.value(bits)));
  return (permissions: bits, groupID: group);
}

/// Whether a program could have opened a new file between its creation,
/// with [created]'s permissions, and its restriction to [applied], with
/// read or write access [applied] does not give it.
bool _openedWiderThan(SftpFileAttrs? created, RemoteNewFileAccess applied) {
  final initial = created?.mode?.value;
  if (initial == null) return true;
  const readWrite = 6;
  final finalGroup = (applied.permissions >> 3) & 7;
  final finalOther = applied.permissions & 7;
  // Members of a group the file left count as everyone else.
  final sameGroup =
      created?.groupID != null && created?.groupID == applied.groupID;
  final groupAllowed = sameGroup ? finalGroup : finalOther;
  return (((initial >> 3) & 7) & ~groupAllowed & readWrite) != 0 ||
      ((initial & 7) & ~finalOther & readWrite) != 0;
}

Future<SftpFileAttrs?> _statOrNull(SftpClient sftp, String path) async {
  try {
    return await sftp.stat(path, followLink: false);
  } on SftpStatusError {
    return null;
  }
}

const _uploadReplyLimit = Duration(seconds: 30);

/// Runs [operation], whose requests fail once the server has been silent for
/// half a minute. Replies to earlier requests show that it is still at work,
/// so a slow link does not end an upload.
Future<T> withUploadReplyLimit<T>(
  SftpClient sftp,
  Future<T> Function() operation,
) => SftpClient.requestWithTimeout(sftp, _uploadReplyLimit, operation);

/// Verify every directory entry that a path-based SFTP rename traverses.
/// A private scratch folder cannot protect its own name from a writer in
/// its parent. Only root and the staging account may control this chain.
/// With [allowOwnGroup], a group that has no other member may write to it.
Future<int?> _shareParentOwner(
  SftpClient sftp,
  String remotePath, {
  void Function()? checkCancelled,
  bool allowOwnGroup = false,
}) async {
  const refused = RemoteFileRefusedException(
    'Cannot verify a private upload path.',
  );
  if (_collapseSftpPath(remotePath) != remotePath) throw refused;
  final root = _splitSftpWindowsDriveRoot(remotePath)?.root ?? '/';
  var directory = root;
  int? owner;
  final writingGroups = <int?>{};
  final parts = remotePath.substring(root.length).split('/');
  for (var i = 0; i < parts.length; i++) {
    checkCancelled?.call();
    Future<SftpFileAttrs?> lookup() => _statOrNull(sftp, directory);
    final attrs = await (checkCancelled == null
        ? lookup()
        : withUploadReplyLimit(sftp, lookup));
    final mode = attrs?.mode;
    final uid = attrs?.userID;
    if (mode == null ||
        mode.type != SftpFileType.directory ||
        (mode.groupWrite && !allowOwnGroup) ||
        mode.otherWrite ||
        uid == null) {
      throw refused;
    }
    if (mode.groupWrite) writingGroups.add(attrs?.groupID);
    if (uid != 0) {
      if (owner != null && owner != uid) throw refused;
      owner = uid;
    }
    if (i + 1 < parts.length) directory = joinRemotePath(directory, parts[i]);
  }
  if (writingGroups.isNotEmpty) {
    checkCancelled?.call();
    final gid = writingGroups.singleOrNull;
    if (owner == null ||
        gid == null ||
        !await _isAloneInGroup(sftp, uid: owner, gid: gid)) {
      throw refused;
    }
  }
  return owner;
}

/// Whether the host's own lists show the account [uid], and nobody else, in
/// the group [gid].
///
/// Ubuntu, Debian and others give each user such a group and let it write to
/// new folders. Equal numbers alone would not show it, as an administrator can
/// add others. Anything unclear counts as shared.
Future<bool> _isAloneInGroup(
  SftpClient sftp, {
  required int uid,
  required int gid,
}) async {
  // The group of `nobody`, whom systemd knows without any list.
  if (gid == 65534) return false;
  // Null stands for anything unclear. Systems read odd lines in their own ways:
  // they end a name at a zero byte, skip spaces or cut large numbers short. So
  // each line must have the plain form that leaves no doubt.
  const maxBytes = 256 * 1024;
  const name = r'[A-Za-z0-9_][A-Za-z0-9_.@$-]*';
  const number = r'0|[1-9]\d{0,8}';
  Future<List<RegExpMatch>?> read(String path, String form) async {
    final file = await sftp.open(path);
    try {
      final bytes = await file.readBytes(length: maxBytes);
      // Unlike UTF-8, this takes any bytes. Real names can be in any encoding.
      final text = latin1.decode(bytes);
      if (bytes.length >= maxBytes ||
          !text.endsWith('\n') ||
          text.contains(RegExp(r'[\x00-\x08\x0B-\x1F\x7F]'))) {
        return null;
      }
      final plain = RegExp('^$form\$');
      final lines = [
        for (final line in text.split('\n'))
          if (line.isNotEmpty && !line.startsWith('#')) plain.firstMatch(line),
      ];
      return lines.contains(null) ? null : lines.nonNulls.toList();
    } finally {
      unawaited(file.close().then<void>((_) {}, onError: (_) {}));
    }
  }

  // The source `systemd` can find more members in files, or ask services. These
  // services only know accounts that they made up, or what is checked here.
  const services = {
    '.',
    '..',
    'io.systemd.DropIn',
    'io.systemd.DynamicUser',
    'io.systemd.Machine',
    'io.systemd.Multiplexer',
    'io.systemd.NameServiceSwitch',
    'io.systemd.NamespaceResource',
  };
  Future<List<RegExpMatch>?> find(String path) async =>
      await RemoteFileService.exists(sftp, path) ? null : const [];
  Future<List<RegExpMatch>?> findServices(String path) async {
    try {
      final entries = await sftp.listdir(path);
      return entries.every((entry) => services.contains(entry.filename))
          ? const []
          : null;
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return const [];
      rethrow;
    }
  }

  final List<List<RegExpMatch>?> lists;
  try {
    lists = await SftpClient.withRequestTimeout(
      _uploadReplyLimit,
      () => Future.wait([
        read(
          '/etc/passwd',
          '($name):[^:]*:($number):($number):[^:]*:[^:]*:[^:]*',
        ),
        // With a password in the second field, others could join the group.
        read('/etc/group', '($name):[x*!]*:($number):((?:$name(?:,$name)*)?)'),
        read('/etc/nsswitch.conf', r'([a-z_]+):([\t -~]*)'),
        read('/proc/self/mountinfo', '(?:[^ ]+ ){4}([^ ]+) .+'),
        find('/etc/userdb'),
        find('/run/userdb'),
        find('/run/host/userdb'),
        find('/usr/local/lib/userdb'),
        find('/usr/lib/userdb'),
        findServices('/run/systemd/userdb'),
      ]),
    ).timeout(_uploadReplyLimit);
  } on SftpError {
    return false;
  } on TimeoutException {
    return false;
  }
  if (lists.contains(null)) return false;
  final [accounts, groups, sources, mounts, ...] = lists.nonNulls.toList();
  // Without a mount at `/`, this is only a folder that the server shows as `/`.
  // Its lists can be copies that leave out other members.
  if (!mounts.any((mount) => mount[1] == '/')) return false;
  // A directory service could put others in the group.
  final lookups = sources.where(
    (line) => const {'passwd', 'group', 'initgroups'}.contains(line[1]),
  );
  if (!{for (final line in lookups) line[1]}
          .containsAll(const {'passwd', 'group'}) ||
      !lookups
          .expand((line) => line[2]!.trim().split(RegExp(r'\s+')))
          .every(const {'files', 'systemd'}.contains)) {
    return false;
  }
  final own = {
    for (final account in accounts)
      if (account[2] == '$uid') account[1],
  };
  // A name that is listed twice can also belong to another account.
  for (final account in accounts) {
    if (account[2] != '$uid') own.remove(account[1]);
  }
  final entries = groups.where((group) => group[2] == '$gid');
  final members = {
    for (final account in accounts)
      if (account[3] == '$gid') account[1],
    for (final group in entries)
      for (final member in group[3]!.split(','))
        if (member.isNotEmpty) member,
  };
  return entries.isNotEmpty && members.isNotEmpty && own.containsAll(members);
}

/// Attributes of a file just created through [file] at [path], from the
/// handle when the server supports that.
Future<SftpFileAttrs?> _createdFileAttrs(
  SftpClient sftp,
  SftpFile file,
  String path,
) async {
  try {
    return await file.stat();
  } on SftpStatusError {
    return _statOrNull(sftp, path);
  }
}

/// Remote path syntax to use when building paths.
enum RemotePathStyle {
  /// SFTP/POSIX path syntax using `/` separators.
  sftp,

  /// Windows shell path syntax using `\` separators.
  windows,
}

/// Returns the user-facing terminal upload directory display path.
String remoteClipboardUploadDirectoryDisplayFor({required bool windows}) =>
    windows
    ? remoteClipboardWindowsUploadDirectoryDisplay
    : remoteClipboardUploadDirectoryDisplay;

/// Builds the remote directory for files pasted directly into a terminal.
String buildRemoteClipboardUploadDirectory(
  String homeDirectory, {
  RemotePathStyle style = RemotePathStyle.sftp,
}) => joinRemotePath(homeDirectory, '.cache/monkeyssh/uploads', style: style);

/// Builds the app-owned parent directory for terminal uploads.
String buildRemoteClipboardUploadParentDirectory(
  String homeDirectory, {
  RemotePathStyle style = RemotePathStyle.sftp,
}) => joinRemotePath(homeDirectory, '.cache/monkeyssh', style: style);

String _normalizeSftpPathSeparators(String value) =>
    value.replaceAll(r'\', '/');

({String root, String rest})? _splitSftpWindowsDriveRoot(String remotePath) {
  final match = _sftpWindowsDriveRootPattern.matchAsPrefix(remotePath);
  if (match == null) {
    return null;
  }

  final matchedRoot = remotePath.substring(0, match.end);
  final root = matchedRoot.endsWith('/') ? matchedRoot : '$matchedRoot/';
  return (root: root, rest: remotePath.substring(match.end));
}

List<String> _normalizeSftpPathSegments(String pathSuffix) {
  final segments = <String>[];
  for (final segment in pathSuffix.split('/')) {
    if (segment.isEmpty || segment == '.') {
      continue;
    }
    if (segment == '..') {
      if (segments.isNotEmpty) {
        segments.removeLast();
      }
      continue;
    }
    segments.add(segment);
  }
  return segments;
}

/// Whether [remotePath] is an absolute SFTP path.
bool isSftpAbsolutePath(String remotePath) =>
    normalizeSftpAbsolutePath(remotePath) != null;

/// Returns the root segment for an absolute SFTP path.
String? sftpPathRoot(String remotePath) {
  final normalizedPath = normalizeSftpAbsolutePath(remotePath);
  if (normalizedPath == null) {
    return null;
  }
  if (normalizedPath == '/') {
    return '/';
  }
  return _splitSftpWindowsDriveRoot(normalizedPath)?.root;
}

/// Whether [remotePath] is the root of an SFTP path hierarchy.
bool isSftpPathRoot(String remotePath) {
  final normalizedPath = normalizeSftpAbsolutePath(remotePath);
  if (normalizedPath == null) {
    return false;
  }
  return normalizedPath == sftpPathRoot(normalizedPath);
}

/// Returns the parent directory for an absolute SFTP path.
String parentSftpPath(String remotePath) {
  final normalizedPath = _collapseSftpPath(remotePath);
  if (normalizedPath == null) {
    final parent = path.posix.dirname(_normalizeSftpPathSeparators(remotePath));
    return parent.isEmpty || parent == '.' ? '/' : parent;
  }
  if (normalizedPath == '/') {
    return '/';
  }

  final windowsRoot = _splitSftpWindowsDriveRoot(normalizedPath);
  if (windowsRoot != null) {
    if (normalizedPath == windowsRoot.root) {
      return windowsRoot.root;
    }
    final trimmedPath = normalizedPath.endsWith('/')
        ? normalizedPath.substring(0, normalizedPath.length - 1)
        : normalizedPath;
    final slashIndex = trimmedPath.lastIndexOf('/');
    if (slashIndex < windowsRoot.root.length) {
      return windowsRoot.root;
    }
    return trimmedPath.substring(0, slashIndex);
  }

  final parent = path.posix.dirname(normalizedPath);
  return parent.isEmpty || parent == '.' ? '/' : parent;
}

/// Joins a remote directory and child name into a normalized absolute path.
///
/// The join is lossless for names the server returns: on POSIX paths it keeps
/// surrounding whitespace and literal backslashes, which are valid filename
/// characters. Only Windows drive paths convert `\` to `/`. User-entered
/// paths belong in [resolveRequestedSftpPath] or [normalizeSftpAbsolutePath],
/// which also trim and accept either separator.
String joinRemotePath(
  String directory,
  String name, {
  RemotePathStyle style = RemotePathStyle.sftp,
}) {
  if (style == RemotePathStyle.windows) {
    return _joinWindowsRemotePath(directory, name);
  }

  final base = directory.startsWith('/') || _isWindowsDriveSftpPath(directory)
      ? directory
      : '/$directory';
  return _collapseSftpPath('$base/${name.replaceFirst(RegExp('^/+'), '')}')!;
}

bool _isWindowsDriveSftpPath(String remotePath) =>
    _windowsDriveSftpPathPattern.hasMatch(remotePath);

/// Collapses `.`, `..`, and repeated `/` without trimming. Treats `\` as a
/// separator only in Windows drive paths. Returns null for relative paths.
String? _collapseSftpPath(String remotePath) {
  if (_isWindowsDriveSftpPath(remotePath)) {
    final windowsRoot = _splitSftpWindowsDriveRoot(
      _normalizeSftpPathSeparators(remotePath),
    )!;
    final segments = _normalizeSftpPathSegments(windowsRoot.rest);
    return segments.isEmpty
        ? windowsRoot.root
        : '${windowsRoot.root}${segments.join('/')}';
  }
  if (!remotePath.startsWith('/')) {
    return null;
  }
  final segments = _normalizeSftpPathSegments(remotePath);
  return segments.isEmpty ? '/' : '/${segments.join('/')}';
}

String _joinWindowsRemotePath(String directory, String name) {
  final cleanName = name.replaceFirst(RegExp(r'^[\\/]+'), '');
  final baseDirectory = directory.isEmpty
      ? r'\'
      : sftpPathToWindowsShellPath(directory);
  return path.windows.normalize(path.windows.join(baseDirectory, cleanName));
}

/// Converts a Windows OpenSSH SFTP path into a native Windows shell path.
///
/// OpenSSH SFTP reports drive paths as `/C:/Users/...`; cmd.exe and PowerShell
/// expect `C:\Users\...`.
String sftpPathToWindowsShellPath(String sftpPath) {
  var normalized = sftpPath.trim();
  if (RegExp(r'^/[A-Za-z]:($|/)').hasMatch(normalized)) {
    normalized = normalized.substring(1);
  }
  return normalized.replaceAll('/', r'\');
}

/// Converts an SFTP path into the path syntax expected by the remote shell.
String remoteShellPathForSftpPath(String sftpPath, {required bool windows}) =>
    windows ? sftpPathToWindowsShellPath(sftpPath) : sftpPath;

/// Normalizes an absolute remote path by collapsing `.`, `..`, and extra `/`.
///
/// Meant for user-entered and shell-reported paths: by default it trims
/// whitespace and treats `\` as a separator. When [preservePosixBackslashes] is
/// true, literal `\` characters in POSIX paths (such as `/tmp/report\2026.md`)
/// are preserved while Windows drive and UNC paths still convert separators.
String? normalizeSftpAbsolutePath(
  String? remotePath, {
  bool preservePosixBackslashes = false,
}) {
  final trimmedPath = remotePath?.trim();
  if (trimmedPath == null || trimmedPath.isEmpty) {
    return null;
  }
  final isWindowsStyle =
      _sftpWindowsDriveRootPattern.matchAsPrefix(
            trimmedPath.replaceAll(r'\', '/'),
          ) !=
          null ||
      trimmedPath.startsWith(r'\\');
  final prepared = preservePosixBackslashes && !isWindowsStyle
      ? trimmedPath
      : _normalizeSftpPathSeparators(trimmedPath);
  return _collapseSftpPath(prepared);
}

/// Resolves a requested SFTP path against terminal context.
String? resolveRequestedSftpPath(
  String? requestedPath, {
  String? workingDirectory,
  String? homeDirectory,
  bool preservePosixBackslashes = false,
}) {
  final trimmedPath = requestedPath?.trim();
  if (trimmedPath == null || trimmedPath.isEmpty) {
    return null;
  }

  if (isSftpAbsolutePath(trimmedPath)) {
    return normalizeSftpAbsolutePath(
      trimmedPath,
      preservePosixBackslashes: preservePosixBackslashes,
    );
  }

  if (trimmedPath == '~' || trimmedPath.startsWith('~/')) {
    final normalizedHomeDirectory = normalizeSftpAbsolutePath(
      homeDirectory,
      preservePosixBackslashes: preservePosixBackslashes,
    );
    if (normalizedHomeDirectory == null) {
      return null;
    }
    if (trimmedPath == '~') {
      return normalizedHomeDirectory;
    }
    return normalizeSftpAbsolutePath(
      joinRemotePath(normalizedHomeDirectory, trimmedPath.substring(2)),
      preservePosixBackslashes: preservePosixBackslashes,
    );
  }

  final normalizedWorkingDirectory = normalizeSftpAbsolutePath(
    workingDirectory,
    preservePosixBackslashes: preservePosixBackslashes,
  );
  if (normalizedWorkingDirectory == null) {
    return null;
  }

  return normalizeSftpAbsolutePath(
    joinRemotePath(normalizedWorkingDirectory, trimmedPath),
    preservePosixBackslashes: preservePosixBackslashes,
  );
}

/// Sanitizes a filename for remote uploads.
///
/// Restricts the name to a strict shell-safe allowlist (letters, digits, `.`,
/// `_`, `-`) so the resulting remote path can be pasted into the terminal
/// unquoted. Unquoted paths are required for agent CLIs (e.g. Copilot CLI) to
/// recognise a pasted path as an attachment, and the allowlist keeps the file
/// extension intact so image previews still resolve.
String sanitizeRemoteUploadFileName(String name) {
  final sanitized = path
      .basename(name)
      .trim()
      .replaceAll(RegExp('[^A-Za-z0-9._-]'), '-')
      .replaceAll(RegExp('-+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  // A name made only of dots (`.`, `..`) is a path-traversal token rather than a
  // file, so fall back to a literal name even though it survives the allowlist.
  if (sanitized.isEmpty || RegExp(r'^\.+$').hasMatch(sanitized)) {
    return 'file';
  }
  return sanitized;
}

/// Creates a unique remote filename for clipboard uploads.
String buildClipboardUploadFileName(
  String originalName,
  DateTime timestamp, {
  int sequence = 0,
}) {
  final safeName = sanitizeRemoteUploadFileName(originalName);
  return 'clipboard-${timestamp.toUtc().millisecondsSinceEpoch}-$sequence-$safeName';
}

/// Builds a remote filename for clipboard image uploads.
String buildClipboardImageFileName(DateTime timestamp, {int sequence = 0}) =>
    buildClipboardUploadFileName('image.png', timestamp, sequence: sequence);

/// Formats a byte count into a human-readable file size.
String formatRemoteFileSize(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

/// Whether the byte sample looks like binary content.
bool looksLikeBinaryContent(Uint8List bytes) {
  final sample = bytes.length > 1024 ? bytes.sublist(0, 1024) : bytes;
  return sample.contains(0);
}

/// Escapes a path so it can be pasted directly into a Windows shell.
String shellEscapeWindows(String value) {
  if (value.isEmpty) {
    return '""';
  }
  return '"${value.replaceAll('"', '')}"';
}

/// Bracketed-paste introducer and terminator (`CSI 200~` / `CSI 201~`).
const _bracketedPasteStart = '\x1b[200~';
const _bracketedPasteEnd = '\x1b[201~';

bool _isTerminalSafeAttachmentPath(String path) =>
    !terminalControlCharacterPattern.hasMatch(path);

bool _isUnquotedAttachmentPath(String path, {required bool windows}) {
  final safePathPattern = windows
      ? RegExp(r'^[A-Za-z0-9._/\\:-]+$')
      : RegExp(r'^[A-Za-z0-9._/-]+$');
  return safePathPattern.hasMatch(path);
}

bool _isRawAgentAttachmentPath(String path, {required bool windows}) {
  final safePathPattern = windows
      ? RegExp(r'^[A-Za-z0-9._/\\: -]+$')
      : RegExp(r'^[A-Za-z0-9._/ -]+$');
  return safePathPattern.hasMatch(path);
}

String _shellEscapeAttachmentPath(String path, {required bool windows}) =>
    windows ? shellEscapeWindows(path) : shellEscapePosix(path);

/// Builds the terminal-input segments that reference uploaded [remotePaths]
/// after a paste upload.
///
/// When [bracketedPasteMode] is true, each path containing only normal path
/// characters (including spaces) is returned as its own bracketed-paste segment
/// (`CSI 200~ <path>␠ CSI 201~`). The separating space is part of the pasted
/// payload rather than a keystroke after the terminator: Claude Code discards a
/// whole bracketed paste when a printable byte follows `CSI 201~` in the same
/// stdin read, so `CSI 200~ <path> CSI 201~ ` left only the space in its
/// composer for any path it does not attach asynchronously (videos, plain
/// files). The raw path stays unquoted for paths that are shell-safe, and also
/// for space-containing paths when [preferRawAgentPaths] confirms an agent CLI
/// owns the pane. Other printable paths are shell-escaped inside the framing.
///
/// When bracketed paste is not requested, paths are shell-escaped for the
/// current remote shell and returned as one segment. Paths containing terminal
/// control characters are omitted in either mode because they cannot be safely
/// represented as terminal input.
///
/// Segments must be written straight to the session input sink (e.g.
/// `Terminal.onOutput`), not through `Terminal.paste`, which would strip the
/// bracketed-paste control sequences.
List<String> buildTerminalAttachmentPasteSegments(
  Iterable<String> remotePaths, {
  required bool bracketedPasteMode,
  bool windows = false,
  bool preferRawAgentPaths = false,
}) {
  final paths = remotePaths
      .where(
        (remotePath) =>
            remotePath.isNotEmpty && _isTerminalSafeAttachmentPath(remotePath),
      )
      .toList();
  if (paths.isEmpty) {
    return const [];
  }
  if (!bracketedPasteMode) {
    return [
      '${paths.map((path) => _shellEscapeAttachmentPath(path, windows: windows)).join(' ')} ',
    ];
  }
  return paths.map((remotePath) {
    final useRawPath =
        _isUnquotedAttachmentPath(remotePath, windows: windows) ||
        (preferRawAgentPaths &&
            _isRawAgentAttachmentPath(remotePath, windows: windows));
    final payload = useRawPath
        ? remotePath
        : _shellEscapeAttachmentPath(remotePath, windows: windows);
    return '$_bracketedPasteStart$payload $_bracketedPasteEnd';
  }).toList();
}

/// Counts paths that can be safely represented as terminal attachment input.
int countTerminalAttachmentPastePaths(Iterable<String> remotePaths) =>
    remotePaths
        .where(
          (remotePath) =>
              remotePath.isNotEmpty &&
              _isTerminalSafeAttachmentPath(remotePath),
        )
        .length;

/// Signals cancellation to active remote file downloads.
class RemoteFileDownloadCancelToken {
  final _callbacks = <void Function()>[];
  var _isCancelled = false;

  /// Cancels current and future downloads using this token.
  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    for (final callback in _callbacks) {
      callback();
    }
  }

  /// Throws if cancellation has been requested.
  void throwIfCancelled() {
    if (_isCancelled) throw const RemoteFileDownloadCancelledException();
  }
}

/// A remote file download was cancelled.
class RemoteFileDownloadCancelledException implements Exception {
  /// Creates a cancellation exception.
  const RemoteFileDownloadCancelledException();

  @override
  String toString() => 'Download cancelled';
}

/// A remote write was refused for a reason the user can act on. [message]
/// is user-facing and never contains paths.
class RemoteFileRefusedException implements Exception {
  /// Creates the exception.
  const RemoteFileRefusedException(this.message);

  /// Explanation shown to the user.
  final String message;

  @override
  String toString() => message;
}

/// A private handle did not confirm ownership of its parent directory.
/// No bytes have been sent. Only an exclusive direct create is safe now.
class RemoteStagingOwnerMismatch extends RemoteFileRefusedException {
  /// The empty staging name is unsafe to remove by path.
  const RemoteStagingOwnerMismatch()
    : super('Cannot verify the staging owner.');
}

/// A request may have changed the destination before its reply was lost.
class RemoteUploadUnconfirmed extends RemoteFileRefusedException {
  /// Warn callers before a further upload can replace the file.
  const RemoteUploadUnconfirmed()
    : super('Upload unconfirmed. Check the destination before retrying.');
}

/// A remote exclusive create found an existing entry at the target path.
class RemoteFileAlreadyExistsException implements Exception {
  /// Creates the exception.
  const RemoteFileAlreadyExistsException();

  @override
  String toString() => 'File already exists on the host';
}

/// A download exceeded its configured byte limit.
class RemoteFileDownloadLimitException implements Exception {
  /// Creates an exception with the observed byte count.
  const RemoteFileDownloadLimitException(this.byteCount);

  /// Number of bytes received, including the chunk exceeding the limit.
  final int byteCount;

  @override
  String toString() => 'Download exceeds byte limit';
}

/// Shared helpers for remote file transfers over SFTP.
final remoteFileServiceProvider = Provider<RemoteFileService>(
  (ref) => const RemoteFileService(),
);

/// Shared helpers for remote file transfers over SFTP.
class RemoteFileService {
  /// Creates a new [RemoteFileService].
  const RemoteFileService({
    @visibleForTesting
    int maxInFlightUploadBytes = _defaultMaxInFlightUploadBytes,
    @visibleForTesting Duration cancelDrainTimeout = _defaultCancelDrainTimeout,
  }) : _maxInFlightUploadBytes = maxInFlightUploadBytes,
       _cancelDrainTimeout = cancelDrainTimeout;

  /// Silence allowed on the dedicated channel for an incoming share.
  static const shareTimeout = Duration(minutes: 2);

  final int _maxInFlightUploadBytes;
  final Duration _cancelDrainTimeout;

  /// Resolves the remote home directory for an SFTP session.
  Future<String> resolveInitialDirectory(SftpClient sftp) => sftp.absolute('.');

  /// Ensures the target remote directory exists.
  Future<void> ensureDirectoryExists(
    SftpClient sftp,
    String remotePath, {
    SftpFileMode? mode,
  }) async {
    try {
      final stat = await sftp.stat(remotePath);
      if (!stat.isDirectory) {
        throw FileSystemException(
          'Remote path exists but is not a directory',
          remotePath,
        );
      }
      if (mode != null) {
        await sftp.setStat(remotePath, SftpFileAttrs(mode: mode));
      }
      return;
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.noSuchFile) {
        rethrow;
      }
    }

    final parentPath = parentSftpPath(remotePath);
    if (parentPath != remotePath) {
      await ensureDirectoryExists(sftp, parentPath);
    }
    try {
      await sftp.mkdir(
        remotePath,
        mode == null ? null : SftpFileAttrs(mode: mode),
      );
      if (mode != null) {
        await sftp.setStat(remotePath, SftpFileAttrs(mode: mode));
      }
    } on SftpStatusError catch (error, stackTrace) {
      try {
        final stat = await sftp.stat(remotePath);
        if (stat.isDirectory) {
          if (mode != null) {
            await sftp.setStat(remotePath, SftpFileAttrs(mode: mode));
          }
          return;
        }
      } on SftpStatusError {
        Error.throwWithStackTrace(error, stackTrace);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Ensures the upload folder [directory] and its [parent] exist, both with
  /// [mode] when one is given, before anything is written to them.
  ///
  /// Folders that exist are checked in one round trip and restricted in
  /// another. Anything else takes [ensureDirectoryExists] for each in turn.
  Future<void> ensureUploadDirectories(
    SftpClient sftp, {
    required String parent,
    required String directory,
    SftpFileMode? mode,
  }) async {
    if (await _restrictTogether(sftp, parent, directory, mode)) return;
    await ensureDirectoryExists(sftp, parent, mode: mode);
    await ensureDirectoryExists(sftp, directory, mode: mode);
  }

  /// Restricts [parent] and [directory] together if both are folders, or
  /// returns false when they must be handled in order.
  ///
  /// Whoever else can write to [parent], its owner included, could swap
  /// [directory] between its check and its restriction. [parent] must
  /// therefore be private already: then only its owner (or root) can enter
  /// it, so the check of [directory] succeeds only for a [parent] of our own.
  Future<bool> _restrictTogether(
    SftpClient sftp,
    String parent,
    String directory,
    SftpFileMode? mode,
  ) async {
    try {
      final [parentStat, directoryStat] = await Future.wait([
        sftp.stat(parent),
        sftp.stat(directory),
      ]);
      if (!parentStat.isDirectory || !directoryStat.isDirectory) return false;
      if (mode == null) return true;
      const groupAndOther = 0x3F;
      if (parentStat.mode!.value & groupAndOther != 0) return false;
      await Future.wait([
        sftp.setStat(parent, SftpFileAttrs(mode: mode)),
        sftp.setStat(directory, SftpFileAttrs(mode: mode)),
      ]);
      return true;
    } on SftpStatusError {
      // A folder is missing, was removed in between, or refuses the change.
      return false;
    }
  }

  /// Downloads a remote file to a local path.
  ///
  /// Progress reports bytes written to disk. The caller owns partial-file
  /// cleanup on failure. Completion includes closing both file handles.
  Future<void> downloadFile({
    required SftpClient sftp,
    required String remotePath,
    required String localPath,
    FutureOr<void> Function(int downloadedBytes)? onProgress,
    int? maxBytes,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    final remoteFile = await sftp.open(remotePath);
    Future<void>? closing;
    Future<void> closeRemote() => closing ??= Future.sync(remoteFile.close);
    void cancel() => unawaited(
      closeRemote().then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          DiagnosticsLogService.instance.warning(
            'sftp.transfer',
            'cancel_close_failed',
            fields: {'errorType': error.runtimeType},
          );
        },
      ),
    );
    cancelToken?._callbacks.add(cancel);
    try {
      cancelToken?.throwIfCancelled();
      final localFile = await File(localPath).open(mode: FileMode.write);
      try {
        cancelToken?.throwIfCancelled();
        var downloadedBytes = 0;
        await for (final chunk in remoteFile.read()) {
          cancelToken?.throwIfCancelled();
          final nextBytes = downloadedBytes + chunk.length;
          if (maxBytes != null && nextBytes > maxBytes) {
            throw RemoteFileDownloadLimitException(nextBytes);
          }
          await localFile.writeFrom(chunk);
          downloadedBytes = nextBytes;
          await onProgress?.call(downloadedBytes);
        }
        cancelToken?.throwIfCancelled();
      } finally {
        await localFile.close();
      }
    } finally {
      cancelToken?._callbacks.remove(cancel);
      await closeRemote();
    }
    cancelToken?.throwIfCancelled();
  }

  /// Largest single SFTP write slice issued by [uploadStream].
  ///
  /// Source chunks larger than this are split so the progress callback keeps
  /// ticking during a one-chunk upload such as a pasted clipboard image.
  static const uploadChunkBytes = 1024 * 1024;

  /// Maximum bytes kept simultaneously in flight across pipelined SFTP writes.
  /// Matches the 2 MiB SSH channel window (~64 × 32 KiB SFTP write packets).
  static const _defaultMaxInFlightUploadBytes = 2 * 1024 * 1024;

  /// Maximum concurrent chunk write requests kept in flight.
  static const _maxInFlightUploadChunks = 32;

  /// Maximum grace period to wait for sibling in-flight writes and close to
  /// settle after an upload fails or is cancelled.
  static const _defaultCancelDrainTimeout = Duration(seconds: 1);

  /// Check the directory chain once before staging a batch. A null owner
  /// means every directory belongs to root. An unverified path is refused.
  /// The owner's own group may write to it, if nobody else is in that group.
  static Future<int?> batchStagingOwner(
    SftpClient sftp,
    String destination, {
    required void Function() checkCancelled,
  }) => _shareParentOwner(
    sftp,
    joinRemotePath(destination, '.monkeyssh-upload'),
    checkCancelled: checkCancelled,
    allowOwnGroup: true,
  );

  /// Uploads a stream into a remote file path.
  ///
  /// Keeps up to 2 MiB of SFTP writes continuously pipelined across stream
  /// chunks while reporting cumulative acknowledged bytes to [onProgress] in
  /// offset order. Existing files are replaced only after the staged upload
  /// closes successfully. A single-use stream cannot fall back to truncation.
  ///
  /// [createOnly] requires exclusive creation with private permissions
  /// before the first byte. [staging] is only for private temporary names
  /// under a verified parent. [replacing] binds a batch replacement to its
  /// observed target. A missing or changed target fails without a retry.
  /// [onCleanupFailed] receives the cleanup error, or null when removing a
  /// temporary name would be unsafe because its parent could not be verified.
  ///
  /// [expectNew] saves the check for an existing file by trying to create
  /// [remotePath] first. The result is the same when something is there, but
  /// takes one more request, so set it only for names the app made up.
  Future<void> uploadStream({
    required SftpClient sftp,
    required String remotePath,
    required Stream<List<int>> stream,
    bool applyPrivateMode = true,
    bool createOnly = false,
    ({int? owner})? staging,
    SftpFileAttrs? replacing,
    bool expectNew = false,
    void Function()? beforeWrite,
    void Function(Object? error)? onCleanupFailed,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) => _replaceFile(
    sftp: sftp,
    remotePath: remotePath,
    stream: stream,
    applyPrivateMode: applyPrivateMode,
    onCleanupFailed: onCleanupFailed,
    createOnly: createOnly,
    staging: staging,
    replacing: replacing,
    expectNew: expectNew,
    beforeWrite: beforeWrite,
    onProgress: onProgress,
  );

  /// Writes [stream] to a [file] this upload just created at [path], and
  /// removes it again if that fails.
  Future<void> _writeNewFile(
    SftpClient sftp,
    SftpFile file,
    String path,
    Stream<List<int>> stream,
    FutureOr<void> Function(int uploadedBytes)? onProgress, {
    required bool applyPrivateMode,
    void Function()? beforeWrite,
  }) async {
    // Sent on the handle ahead of the content, so that it costs no round trip
    // of its own. A failed write leaves it unanswered.
    final restricting = applyPrivateMode ? _restrictOpenFile(file) : null;
    restricting?.ignore();
    try {
      await _writeAndClose(
        file,
        stream,
        onProgress,
        beforeWrite: beforeWrite,
        beforeClose: restricting,
      );
      if (restricting != null && !await restricting) {
        await sftp.setStat(path, SftpFileAttrs(mode: remoteUploadFileMode));
      }
    } on Object {
      await _cleanUpQuietly(sftp.remove(path));
      rethrow;
    }
  }

  /// Makes [file] private, or returns false if the server refuses to do that
  /// on an open file.
  Future<bool> _restrictOpenFile(SftpFile file) async {
    try {
      await file.setStat(SftpFileAttrs(mode: remoteUploadFileMode));
      return true;
    } on SftpStatusError {
      return false;
    }
  }

  /// Closes [remoteFile] once [stream] is written and [beforeClose], a request
  /// already sent on it, is answered.
  Future<void> _writeAndClose(
    SftpFile remoteFile,
    Stream<List<int>> stream,
    FutureOr<void> Function(int uploadedBytes)? onProgress, {
    void Function()? beforeWrite,
    Future<void>? beforeClose,
    SftpClient? batch,
  }) async {
    await _writeOrClose(
      remoteFile,
      stream,
      onProgress,
      beforeWrite: beforeWrite,
      beforeClose: beforeClose,
    );
    await (batch == null
        ? remoteFile.close()
        : withUploadReplyLimit(batch, remoteFile.close));
  }

  /// Writes [stream] to [remoteFile] and leaves it open, or closes it if that
  /// or [beforeClose] fails.
  Future<void> _writeOrClose(
    SftpFile remoteFile,
    Stream<List<int>> stream,
    FutureOr<void> Function(int uploadedBytes)? onProgress, {
    void Function()? beforeWrite,
    Future<void>? beforeClose,
  }) async {
    try {
      await _writePipelined(
        remoteFile,
        stream,
        onProgress,
        beforeWrite: beforeWrite,
      );
      await beforeClose;
    } on Object catch (error, stackTrace) {
      try {
        final closeFuture = remoteFile.close();
        unawaited(
          closeFuture.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        );
        await closeFuture.timeout(_cancelDrainTimeout);
      } on Object catch (closeError) {
        // Preserve the transfer failure for the caller if cleanup also fails.
        DiagnosticsLogService.instance.warning(
          'sftp.upload',
          'close_failed',
          fields: {'errorType': closeError.runtimeType},
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Calls [requests] in order without waiting for the replies in between, or
  /// with [inTurn], each only once the one before has succeeded.
  ///
  /// The caller awaits the replies in the order that decides which failure
  /// counts. It may leave the rest: their errors never surface unhandled.
  List<Future<void>> _sendTogether(
    List<Future<void> Function()> requests, {
    required bool inTurn,
  }) {
    final replies = <Future<void>>[];
    for (final request in requests) {
      replies.add(
        (inTurn && replies.isNotEmpty
              ? replies.last.then((_) => request())
              : Future<void>.sync(request))
          ..ignore(),
      );
    }
    return replies;
  }

  Future<void> _writePipelined(
    SftpFile remoteFile,
    Stream<List<int>> stream,
    FutureOr<void> Function(int uploadedBytes)? onProgress, {
    void Function()? beforeWrite,
  }) async {
    final normalized = _normalizeByteStream(stream);
    final pendingSlices = <({int offset, Uint8List bytes})>[];
    final completedBySeq = <int, ({int endOffset, int byteCount})>{};
    final done = Completer<void>();

    var nextOffset = 0;
    var nextSeq = 0;
    var nextProgressSeq = 0;
    var inFlightWrites = 0;
    var outstandingChunks = 0;
    var outstandingBytes = 0;
    var streamDone = false;
    var stopped = false;
    var subscriptionPaused = false;
    var finalizing = false;
    var drainTimedOut = false;
    Object? firstError;
    StackTrace? firstStackTrace;
    var progressChain = Future<void>.value();
    Future<void>? cancelFuture;
    Timer? drainTimer;
    late final StreamSubscription<Uint8List> subscription;

    void syncSubscription() {
      final shouldPause =
          stopped ||
          pendingSlices.isNotEmpty ||
          outstandingChunks >= _maxInFlightUploadChunks ||
          outstandingBytes >= _maxInFlightUploadBytes;
      if (shouldPause == subscriptionPaused) return;
      subscriptionPaused = shouldPause;
      if (shouldPause) {
        subscription.pause();
      } else {
        subscription.resume();
      }
    }

    void maybeFinish() {
      if (finalizing || done.isCompleted) return;
      if (!stopped && (!streamDone || pendingSlices.isNotEmpty)) return;
      if (inFlightWrites > 0 && !drainTimedOut) return;
      finalizing = true;
      drainTimer?.cancel();
      drainTimer = null;
      unawaited(
        Future<void>(() async {
          await progressChain;
          if (cancelFuture != null) {
            await cancelFuture;
          }
          if (done.isCompleted) return;
          if (firstError != null) {
            done.completeError(firstError!, firstStackTrace);
          } else {
            done.complete();
          }
        }),
      );
    }

    void recordError(Object error, StackTrace stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
      if (!stopped) {
        stopped = true;
        pendingSlices.clear();
        completedBySeq.clear();
        syncSubscription();
        cancelFuture ??= subscription.cancel().then<void>(
          (_) {},
          onError: (Object cancelError, StackTrace cancelStackTrace) {
            firstError ??= cancelError;
            firstStackTrace ??= cancelStackTrace;
          },
        );
        if (inFlightWrites > 0) {
          drainTimer ??= Timer(_cancelDrainTimeout, () {
            drainTimer = null;
            drainTimedOut = true;
            maybeFinish();
          });
        }
      }
      maybeFinish();
    }

    late void Function() dispatchPending;

    void drainProgress() {
      var released = false;
      while (!stopped && completedBySeq.containsKey(nextProgressSeq)) {
        final entry = completedBySeq.remove(nextProgressSeq++)!;
        if (onProgress == null) {
          outstandingChunks -= 1;
          outstandingBytes -= entry.byteCount;
          released = true;
        } else {
          progressChain = progressChain
              .then((_) async {
                if (stopped) return;
                await onProgress(entry.endOffset);
                outstandingChunks -= 1;
                outstandingBytes -= entry.byteCount;
                if (!stopped) {
                  dispatchPending();
                }
              })
              .catchError(recordError);
        }
      }
      if (released && !stopped) {
        dispatchPending();
      }
    }

    dispatchPending = () {
      while (!stopped &&
          pendingSlices.isNotEmpty &&
          outstandingChunks < _maxInFlightUploadChunks &&
          (outstandingChunks == 0 ||
              outstandingBytes + pendingSlices.first.bytes.length <=
                  _maxInFlightUploadBytes)) {
        final slice = pendingSlices.removeAt(0);
        final seq = nextSeq++;
        final byteCount = slice.bytes.length;
        final endOffset = slice.offset + byteCount;
        inFlightWrites += 1;
        outstandingChunks += 1;
        outstandingBytes += byteCount;
        syncSubscription();

        Future<void>.sync(() {
          // The remote file may have opened after the caller lost approval.
          beforeWrite?.call();
          return remoteFile.writeBytes(slice.bytes, offset: slice.offset);
        }).then<void>(
          (_) {
            inFlightWrites -= 1;
            if (!stopped) {
              completedBySeq[seq] = (
                endOffset: endOffset,
                byteCount: byteCount,
              );
              drainProgress();
            }
            syncSubscription();
            maybeFinish();
          },
          onError: (Object error, StackTrace stackTrace) {
            inFlightWrites -= 1;
            recordError(error, stackTrace);
          },
        );
      }
      syncSubscription();
      maybeFinish();
    };

    subscription = normalized.listen(
      (chunk) {
        if (stopped) return;
        var chunkOffset = 0;
        do {
          final end = min(chunkOffset + uploadChunkBytes, chunk.length);
          final slice = chunkOffset == 0 && end == chunk.length
              ? chunk
              : Uint8List.sublistView(chunk, chunkOffset, end);
          pendingSlices.add((offset: nextOffset, bytes: slice));
          nextOffset += slice.length;
          chunkOffset = end;
        } while (chunkOffset < chunk.length);
        dispatchPending();
      },
      onError: recordError,
      onDone: () {
        streamDone = true;
        maybeFinish();
      },
      cancelOnError: true,
    );

    await done.future;
  }

  /// Replaces the contents of [remotePath] without truncating it first.
  ///
  /// The bytes go to a copy in a private scratch directory beside the
  /// destination; the copy is closed, given the original owner and mode, and
  /// renamed over the destination. A failure before the rename leaves the
  /// original untouched. A final symlink is resolved so the link keeps
  /// pointing at the edited file. Without `posix-rename`, servers refuse to
  /// rename over a file, so the original is first moved aside and restored if
  /// the second rename fails. When the directory denies new entries, the
  /// scratch directory cannot be made private, or the original owner cannot
  /// be reproduced, this falls back to writing in place, as editors do.
  ///
  /// When [remotePath] does not exist, the new file gets [newFileMode] (the
  /// server default when null) and, when that mode gives the group more than
  /// everyone else, the group [newFileGroupID], before it is renamed into
  /// place (see [applyNewRemoteFileAccess]). Written in place, a new file
  /// with [newFileMode] is refused when the server created it with wider
  /// access, since a program that opened it before it was restricted could
  /// still read what follows. A folder at [remotePath] is refused.
  /// [beforeReplace] runs just before the rename or in-place write, and
  /// again before the original is moved aside on servers without
  /// posix-rename; it may throw to abandon the save with the original
  /// untouched. A refused metadata update is checked before retrying it
  /// and the target is checked again before publishing or writing in place.
  Future<void> replaceFileBytes({
    required SftpClient sftp,
    required String remotePath,
    required Uint8List bytes,
    SftpFileMode? newFileMode,
    int? newFileGroupID,
    Future<void> Function()? beforeReplace,
  }) => _replaceFile(
    sftp: sftp,
    remotePath: remotePath,
    stream: Stream.value(bytes),
    editorBytes: bytes,
    newFileMode: newFileMode,
    newFileGroupID: newFileGroupID,
    beforeReplace: beforeReplace,
  );

  Future<void> _replaceFile({
    required SftpClient sftp,
    required String remotePath,
    required Stream<List<int>> stream,
    Uint8List? editorBytes,
    SftpFileMode? newFileMode,
    int? newFileGroupID,
    Future<void> Function()? beforeReplace,
    bool applyPrivateMode = false,
    bool createOnly = false,
    ({int? owner})? staging,
    SftpFileAttrs? replacing,
    bool expectNew = false,
    void Function()? beforeWrite,
    void Function(Object? error)? onCleanupFailed,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) async {
    Future<SftpFile> createFile(String path) => sftp.open(
      path,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive,
    );
    Future<void> writeNewFile(SftpFile file, String path) => _writeNewFile(
      sftp,
      file,
      path,
      stream,
      onProgress,
      applyPrivateMode: applyPrivateMode,
      beforeWrite: beforeWrite,
    );
    if (createOnly) {
      final SftpFile file;
      try {
        file = await withUploadReplyLimit(
          sftp,
          () => sftp.createPrivateFile(remotePath),
        );
      } on SftpStatusError {
        if (staging == null) {
          final bool taken;
          try {
            taken = await withUploadReplyLimit(
              sftp,
              () => exists(sftp, remotePath),
            );
          } on Object {
            throw const RemoteUploadUnconfirmed();
          }
          if (taken) {
            throw const RemoteFileRefusedException(
              'A file with this name is already here. Check the destination before retrying.',
            );
          }
        }
        rethrow;
      } on Object {
        if (staging == null) throw const RemoteUploadUnconfirmed();
        rethrow;
      }
      // With only root-owned ancestors the path is already protected.
      // Otherwise use the empty handle as the ownership probe. Do not
      // unlink it until the handle proves the whole path is trustworthy.
      var verifiedParent = staging != null && staging.owner == null;
      try {
        try {
          // A server may ignore the requested mode. Do not write any
          // content to a file that another user could already have open.
          final attrs = await withUploadReplyLimit(sftp, file.stat);
          if (staging != null && !verifiedParent) {
            if (attrs.userID != staging.owner) {
              throw const RemoteStagingOwnerMismatch();
            }
            verifiedParent = true;
          }
          final mode = attrs.mode;
          if (mode == null ||
              mode.type != SftpFileType.regularFile ||
              (mode.value & 0xFFF) != remoteUploadFileMode.value) {
            throw const RemoteFileRefusedException(
              'Could not create a private file.',
            );
          }
        } on Object {
          await _batchCleanup(file.close);
          rethrow;
        }
        await _writeAndClose(
          file,
          stream,
          onProgress,
          beforeWrite: beforeWrite,
          batch: sftp,
        );
      } on Object {
        // SFTP cannot conditionally unlink by handle. Only our private
        // staging name can be discarded. A direct destination could now
        // belong to another writer, even if the original handle is open.
        if (staging == null) {
          throw const RemoteUploadUnconfirmed();
        }
        if (verifiedParent) {
          await _batchCleanup(() => sftp.remove(remotePath), onCleanupFailed);
        } else {
          onCleanupFailed?.call(null);
        }
        rethrow;
      }
      return;
    }
    const changed = RemoteFileRefusedException('The file here has changed');
    bool matches(SftpFileAttrs expected, SftpFileAttrs? current) =>
        current != null &&
        expected.size != null &&
        expected.modifyTime != null &&
        expected.size == current.size &&
        expected.modifyTime == current.modifyTime &&
        expected.mode?.value == current.mode?.value &&
        expected.userID == current.userID &&
        expected.groupID == current.groupID;
    if (expectNew) {
      SftpFile? file;
      try {
        file = await createFile(remotePath);
      } on SftpStatusError {
        // Servers report an existing entry as a generic failure, so find out
        // below what is there and what error to give.
      }
      if (file != null) return writeNewFile(file, remotePath);
    }
    var target = remotePath;
    SftpFileAttrs? original;
    try {
      final linkStat = await sftp.stat(remotePath, followLink: false);
      if (replacing != null && !matches(replacing, linkStat)) throw changed;
      if (linkStat.isSymbolicLink) {
        target = await sftp.absolute(remotePath);
        final resolvedStat = await sftp.stat(target, followLink: false);
        if (resolvedStat.isSymbolicLink) {
          throw FileSystemException('Cannot resolve symbolic link', remotePath);
        }
        original = resolvedStat;
      } else {
        original = linkStat;
      }
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.noSuchFile) rethrow;
    }
    if (original?.isDirectory ?? false) {
      throw const RemoteFileRefusedException(
        'The path is now a folder on the host.',
      );
    }
    if (replacing != null &&
        (original?.size == null ||
            original!.size! < 0 ||
            original.modifyTime == null)) {
      throw changed;
    }
    final isNewFile = original == null;
    if (isNewFile && editorBytes == null) {
      // Exclusive creation protects a file that appears after the stat.
      return writeNewFile(await createFile(target), target);
    }
    Future<void> writeInPlace() async {
      if (editorBytes == null) {
        throw const RemoteFileRefusedException(
          'This host cannot safely replace the file.',
        );
      }
      await beforeReplace?.call();
      if (isNewFile && newFileMode != null) {
        // A new file is created exclusively and restricted on its handle
        // before any content lands in it. Restricting it does not close a
        // handle another program opened in between, so a file the server
        // created with wider access than the one it replaces is refused.
        final file = await sftp.open(
          target,
          mode:
              SftpFileOpenMode.write |
              SftpFileOpenMode.create |
              SftpFileOpenMode.exclusive,
        );
        try {
          final created = await _createdFileAttrs(sftp, file, target);
          final applied = await applyNewRemoteFileAccess(
            setStat: file.setStat,
            created: created,
            permissions: newFileMode.value,
            groupID: newFileGroupID,
          );
          if (_openedWiderThan(created, applied)) {
            throw const RemoteFileRefusedException(
              'New files on this host start with wider access than this '
              'file had.',
            );
          }
        } on Object {
          await _cleanUpQuietly(file.close());
          await _cleanUpQuietly(sftp.remove(target));
          rethrow;
        }
        return _writeAndClose(file, Stream.value(editorBytes), null);
      }
      final file = await sftp.open(
        target,
        mode:
            SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate,
      );
      await _writeAndClose(file, Stream.value(editorBytes), null);
    }

    // The copy is made inside a fresh 0700 directory, so no other user can
    // open it whatever mode the server gives new files. Short names of its
    // own keep long basenames within the server's name limit.
    final scratch =
        '${target.substring(0, target.lastIndexOf('/') + 1)}.monkeyssh-save-'
        '${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    final private = SftpFileAttrs(mode: remoteUploadDirectoryMode);
    try {
      await sftp.mkdir(scratch, private);
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.permissionDenied &&
          error.code != SftpStatusCode.opUnsupported) {
        rethrow;
      }
      return writeInPlace();
    }
    final temporaryPath = '$scratch/new';
    var temporaryExists = false;
    var replaced = false;
    try {
      try {
        // A server may ignore mkdir's mode. The directory is still empty, so
        // making it private now leaves nothing to race.
        await sftp.setStat(scratch, private);
      } on SftpStatusError {
        return await writeInPlace();
      }
      final temporaryFile = await sftp.open(
        temporaryPath,
        mode:
            SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.exclusive,
      );
      temporaryExists = true;
      await _writeOrClose(
        temporaryFile,
        stream,
        onProgress,
        beforeWrite: beforeWrite,
      );
      if (original != null) {
        final mode = applyPrivateMode ? remoteUploadFileMode : original.mode;
        final access = [
          if (original.userID != null && original.groupID != null)
            SftpFileAttrs(userID: original.userID, groupID: original.groupID),
          if (mode != null) SftpFileAttrs(mode: mode),
        ];
        // The rename waits for all of these, so they share a round trip. A
        // change of owner clears setuid and setgid. A server that answers out
        // of order could then drop them, so those files go one at a time.
        final inTurn = (mode?.value ?? 0) & _setIdBits != 0;
        // Editors and non-batch uploads share this path. Keep their
        // existing save semantics when a slow host is still responding.
        Future<void> closeOrSet(Future<void> Function() request) =>
            replacing == null ? request() : withUploadReplyLimit(sftp, request);
        final replies = _sendTogether([
          () => closeOrSet(temporaryFile.close),
          for (final attrs in access)
            () => closeOrSet(() => sftp.setStat(temporaryPath, attrs)),
        ], inTurn: inTurn);
        // A failed close can mean a full disk, where writing in place would
        // destroy the original, so it counts before a refused owner or mode.
        await replies.first;
        final refused = <SftpFileAttrs>[];
        for (var i = 0; i < access.length; i++) {
          try {
            await replies[i + 1];
          } on SftpStatusError {
            if (inTurn) return await writeInPlace();
            refused.add(access[i]);
          }
        }
        if (refused.isNotEmpty) {
          // Some servers refuse to change an open file. Retry only those
          // updates after close, before considering an in-place write.
          await beforeReplace?.call();
          try {
            for (final attrs in refused) {
              await sftp.setStat(temporaryPath, attrs);
            }
          } on SftpStatusError {
            return await writeInPlace();
          }
        }
      } else {
        await temporaryFile.close();
        if (newFileMode != null) {
          try {
            await applyNewRemoteFileAccess(
              setStat: (attrs) => sftp.setStat(temporaryPath, attrs),
              created: await _statOrNull(sftp, temporaryPath),
              permissions: newFileMode.value,
              groupID: newFileGroupID,
            );
          } on SftpStatusError {
            return await writeInPlace();
          }
        }
      }
      // Send this only after the staged copy is ready. A server can process
      // a concurrent stat early even when it delivers the reply last.
      await beforeReplace?.call();
      if (replacing != null) {
        // A link can be retargeted to a same-length path in the same
        // second. Matching lstat data alone does not identify its target.
        if (replacing.isSymbolicLink &&
            (!matches(replacing, await _statOrNull(sftp, remotePath)) ||
                await sftp.absolute(remotePath) != target)) {
          throw changed;
        }
        if (!matches(original!, await _statOrNull(sftp, target))) throw changed;
      }
      try {
        if (replacing != null) {
          try {
            await withUploadReplyLimit(
              sftp,
              () => sftp.rename(temporaryPath, target),
            );
          } on SftpStatusError {
            rethrow;
          } on Object {
            throw const RemoteUploadUnconfirmed();
          }
        } else {
          await sftp.rename(temporaryPath, target);
        }
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.failure || replacing != null) rethrow;
        // Without posix-rename the target's name must be free first. The
        // refused rename was another round trip, so check again before
        // moving anything aside.
        await beforeReplace?.call();
        if (original == null) rethrow;
        final asidePath = '$scratch/orig';
        await sftp.rename(target, asidePath);
        try {
          await sftp.rename(temporaryPath, target);
        } on Object {
          await sftp.rename(asidePath, target);
          rethrow;
        }
        await _cleanUpQuietly(sftp.remove(asidePath));
      }
      temporaryExists = false;
      replaced = true;
    } finally {
      if (replacing != null) {
        if (temporaryExists) {
          await _batchCleanup(() => sftp.remove(temporaryPath));
        }
        await _batchCleanup(() => sftp.rmdir(scratch), onCleanupFailed);
      } else {
        if (temporaryExists) await _cleanUpQuietly(sftp.remove(temporaryPath));
        // Fails, keeping the original, if restoring it after a failed rename
        // also failed.
        final cleanup = _cleanUpQuietly(
          Future<void>.sync(() => sftp.rmdir(scratch)),
          published: replaced,
        );
        // The save is done, and an empty folder is not worth another round trip.
        // A client closed in this same turn never sends the removal, so callers
        // that close theirs at once would leave the folder behind.
        if (replaced) {
          unawaited(cleanup);
        } else {
          await cleanup;
        }
      }
    }
  }

  /// Creates a new file at [remotePath] with [bytes] only if no entry exists
  /// there yet.
  ///
  /// Content is staged inside a private (0700) scratch directory with
  /// [newFileMode] (defaulting to [remoteUploadFileMode]) applied before any
  /// bytes are written, then published via [SftpClient.renameNoReplace]
  /// (`SSH_FXP_RENAME`), which refuses existing destinations without creating
  /// or deleting a placeholder at [remotePath]. When the directory denies
  /// scratch creation or scratch/staged `setStat`, this falls back to an
  /// exclusive in-place create (`O_CREAT | O_EXCL`) after verifying the server
  /// did not open the file with wider permissions than [newFileMode]. Throws
  /// [RemoteFileAlreadyExistsException] when an entry already exists.
  /// With [requireStaging], never leave an in-place partial file on failure.
  /// With [onCleanup], the result does not wait for the removal of the staging
  /// directory. A dedicated channel has to outlive the result until the future
  /// it is called with completes.
  Future<void> createFileBytes({
    required SftpClient sftp,
    required String remotePath,
    required Uint8List bytes,
    SftpFileMode? newFileMode,
    int? newFileGroupID,
    bool requireStaging = false,
    void Function(Future<void> cleanup)? onCleanup,
  }) async {
    final parentOwner = requireStaging
        ? await _shareParentOwner(sftp, remotePath)
        : null;
    final targetMode = newFileMode ?? remoteUploadFileMode;
    if (await exists(sftp, remotePath)) {
      throw const RemoteFileAlreadyExistsException();
    }

    Future<void> writeInPlace() async {
      if (requireStaging) {
        throw const RemoteFileRefusedException(
          'This folder does not support private staging.',
        );
      }
      final SftpFile file;
      try {
        file = await sftp.open(
          remotePath,
          mode:
              SftpFileOpenMode.write |
              SftpFileOpenMode.create |
              SftpFileOpenMode.exclusive,
        );
      } on SftpStatusError catch (error) {
        // SFTP v3 reports an existing name (file, directory, or symlink) as a
        // generic failure.
        if (error.code == SftpStatusCode.failure &&
            await exists(sftp, remotePath)) {
          throw const RemoteFileAlreadyExistsException();
        }
        rethrow;
      }
      try {
        final created = await _createdFileAttrs(sftp, file, remotePath);
        final targetBits = targetMode.value & 0x1FF;
        final createdMode = created?.mode?.value;
        final alreadyOwnerOnlyTarget =
            (targetBits & 0x3F) == 0 &&
            createdMode != null &&
            (createdMode & 0x1FF) == targetBits;
        final applied = alreadyOwnerOnlyTarget
            ? (permissions: targetBits, groupID: created?.groupID)
            : await applyNewRemoteFileAccess(
                setStat: file.setStat,
                created: created,
                permissions: targetMode.value,
                groupID: newFileGroupID,
              );
        if (_openedWiderThan(created, applied)) {
          throw const RemoteFileRefusedException(
            'New files on this host start with wider access than allowed.',
          );
        }
      } on Object {
        await _cleanUpQuietly(file.close());
        rethrow;
      }
      return _writeAndClose(file, Stream<List<int>>.value(bytes), null);
    }

    final scratch =
        '${remotePath.substring(0, remotePath.lastIndexOf('/') + 1)}'
        '.monkeyssh-save-'
        '${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    final private = SftpFileAttrs(mode: remoteUploadDirectoryMode);
    try {
      await sftp.mkdir(scratch, private);
    } on SftpStatusError catch (error) {
      if (error.code != SftpStatusCode.permissionDenied &&
          error.code != SftpStatusCode.opUnsupported) {
        rethrow;
      }
      return writeInPlace();
    }

    final temporaryPath = '$scratch/new';
    var temporaryExists = false;
    var published = false;
    Future<SftpFile>? lateOpen;
    int? stagingOwner;
    try {
      if (requireStaging) {
        // Do not chmod a path that may have been substituted. Verify the
        // actual result of mkdir without following links.
        final directory = await _statOrNull(sftp, scratch);
        final mode = directory?.mode;
        stagingOwner = directory?.userID;
        if (stagingOwner == null ||
            (parentOwner != null && parentOwner != stagingOwner) ||
            mode == null ||
            mode.type != SftpFileType.directory ||
            (mode.value & 0x1FF) != remoteUploadDirectoryMode.value) {
          throw const RemoteFileRefusedException(
            'Could not verify private staging directory permissions.',
          );
        }
      } else {
        try {
          await sftp.setStat(scratch, private);
        } on SftpStatusError {
          return await writeInPlace();
        }
      }
      Future<SftpFile> openStaged() => sftp.open(
        temporaryPath,
        mode:
            SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.exclusive,
      );
      final SftpFile temporaryFile;
      if (requireStaging && onCleanup != null) {
        // No other requests are outstanding on this dedicated channel.
        // Give cleanup one more interval to receive proof of creation.
        // A timed-out OPEN alone never authorizes removing a file.
        final opening = SftpClient.requestWithTimeout(
          sftp,
          shareTimeout * 2,
          openStaged,
        );
        try {
          temporaryFile = await opening.timeout(shareTimeout);
        } on TimeoutException {
          lateOpen = opening;
          rethrow;
        }
      } else {
        temporaryFile = await openStaged();
      }
      temporaryExists = true;
      var temporaryFileOpen = true;
      try {
        try {
          await applyNewRemoteFileAccess(
            setStat: temporaryFile.setStat,
            created: await _createdFileAttrs(
              sftp,
              temporaryFile,
              temporaryPath,
            ),
            permissions: targetMode.value,
            groupID: newFileGroupID,
          );
        } on SftpStatusError {
          temporaryFileOpen = false;
          await _batchCleanup(temporaryFile.close);
          return await writeInPlace();
        }
        if (requireStaging) {
          final staged = await _createdFileAttrs(
            sftp,
            temporaryFile,
            temporaryPath,
          );
          final mode = staged?.mode;
          if (staged?.userID != stagingOwner ||
              mode == null ||
              mode.type != SftpFileType.regularFile ||
              (mode.value & 0xFFF) != remoteUploadFileMode.value) {
            throw const RemoteFileRefusedException(
              'Could not verify private upload permissions.',
            );
          }
        }
        temporaryFileOpen = false;
        await _writeAndClose(
          temporaryFile,
          Stream<List<int>>.value(bytes),
          null,
        );
      } finally {
        if (temporaryFileOpen) {
          await _batchCleanup(temporaryFile.close);
        }
      }

      try {
        await sftp.renameNoReplace(temporaryPath, remotePath);
      } on SftpStatusError catch (error) {
        // SFTP v3 SSH_FXP_RENAME reports an existing destination as failure.
        if (error.code == SftpStatusCode.failure &&
            await exists(sftp, remotePath)) {
          throw const RemoteFileAlreadyExistsException();
        }
        rethrow;
      }
      temporaryExists = false;
      published = true;
    } finally {
      Future<void> removeStaging() async {
        if (lateOpen case final opening?) {
          try {
            final file = await opening;
            temporaryExists = true;
            await _batchCleanup(file.close);
          } on Object {
            // Creation was never confirmed. Only try the empty directory.
          }
        }
        if (temporaryExists) await _cleanUpQuietly(sftp.remove(temporaryPath));
        await _cleanUpQuietly(sftp.rmdir(scratch));
      }

      if (requireStaging && published) {
        // The no-replace rename has committed the share. A stalled or
        // failed removal of the empty directory cannot undo that receipt.
        final cleanup = _cleanUpQuietly(
          Future<void>.sync(() => sftp.rmdir(scratch))
              .timeout(_cancelDrainTimeout),
          published: true,
        );
        onCleanup?.call(cleanup);
      } else {
        final cleanup = removeStaging();
        if (onCleanup == null) {
          await cleanup;
        } else {
          onCleanup(cleanup);
        }
      }
    }
  }

  // Closing or removing a failed upload must not replace its original
  // error. Cleanup after a successful publication cannot undo it either.
  Future<void> _batchCleanup(
    Future<void> Function() action, [
    void Function(Object error)? onFailed,
  ]) => _cleanUpQuietly(
    Future<void>.sync(action).timeout(_cancelDrainTimeout),
    published: true,
    onFailed: onFailed,
  );

  Future<void> _cleanUpQuietly(
    Future<void> removal, {
    bool published = false,
    void Function(Object error)? onFailed,
  }) async {
    try {
      await removal;
    } on Object catch (error) {
      onFailed?.call(error);
      if (!published &&
          error is! Exception &&
          !isExpectedSshOperationError(error)) {
        rethrow;
      }
      DiagnosticsLogService.instance.warning(
        'sftp.upload',
        'cleanup_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Whether [remotePath] exists on the host without following symlinks.
  static Future<bool> exists(SftpClient sftp, String remotePath) async {
    try {
      await sftp.stat(remotePath, followLink: false);
      return true;
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
  }

  /// Uploads raw bytes into a remote file path.
  Future<void> uploadBytes({
    required SftpClient sftp,
    required String remotePath,
    required Uint8List bytes,
    bool applyPrivateMode = true,
    bool expectNew = false,
    void Function()? beforeWrite,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) => uploadStream(
    beforeWrite: beforeWrite,
    sftp: sftp,
    remotePath: remotePath,
    stream: Stream<List<int>>.value(bytes),
    applyPrivateMode: applyPrivateMode,
    expectNew: expectNew,
    onProgress: onProgress,
  );

  Stream<Uint8List> _normalizeByteStream(Stream<List<int>> stream) => stream
      .map((chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
}
