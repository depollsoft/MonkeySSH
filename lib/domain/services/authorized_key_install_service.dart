/// Installs a saved public key on a remote host over an
/// open SSH session, then proves key-only login works before the host stops
/// using its saved password.
///
/// Nothing here logs key material, usernames, hostnames, or command text.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/known_hosts_repository.dart';
import 'diagnostics_log_service.dart';
import 'host_key_prompt_handler_provider.dart';
import 'remote_file_service.dart' show shellEscapePosix;
import 'ssh_exec_queue.dart';
import 'ssh_identity_cache.dart';
import 'ssh_service.dart';
import 'ssh_wire.dart';
import 'windows_authorized_keys.dart';

/// Marker printed by the install script so login banners cannot confuse the
/// result parser.
const authorizedKeyInstallMarker = 'MONKEYSSH_KEY_INSTALL';

const _installTimeout = Duration(seconds: 20);
const _verifyCommandTimeout = Duration(seconds: 15);

/// Printed by the fixed command run after a key-only login, to prove the key
/// opens a normal shell rather than a forced command.
const keyLoginVerifiedMarker = 'MONKEYSSH_KEY_LOGIN_OK';

/// Most jump hosts followed when comparing a session with a saved host;
/// matches what a connection follows.
const _maxSavedJumpChain = 8;

const _supportedKeyTypes = <String>{
  'ssh-ed25519',
  'ssh-mldsa44-ed25519',
  'ssh-rsa',
  'ssh-dss',
  'ecdsa-sha2-nistp256',
  'ecdsa-sha2-nistp384',
  'ecdsa-sha2-nistp521',
  'sk-ssh-ed25519@openssh.com',
  'sk-ecdsa-sha2-nistp256@openssh.com',
};

final _base64Pattern = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');
final _commentUnsafe = RegExp('[^A-Za-z0-9._@+-]+');
final _edgeDashes = RegExp(r'^-+|-+$');

/// Builds the single `authorized_keys` line for [publicKey].
///
/// The stored public key is `type base64`. The type must be a known OpenSSH
/// key type that matches the algorithm inside the blob, and [comment] is
/// reduced to `[A-Za-z0-9._@+-]` so the line can never carry shell syntax or
/// a second line. Throws [FormatException] for anything else.
String buildAuthorizedKeyLine(String publicKey, {String? comment}) {
  final parts = publicKey.trim().split(RegExp(r'\s+'));
  if (parts.length < 2) {
    throw const FormatException('Not an OpenSSH public key');
  }
  final type = parts[0];
  final blob = parts[1];
  if (!_supportedKeyTypes.contains(type)) {
    throw const FormatException('Unsupported key type');
  }
  if (!_base64Pattern.hasMatch(blob)) {
    throw const FormatException('Public key is not base64');
  }
  final Uint8List bytes;
  try {
    bytes = base64Decode(blob);
  } on FormatException {
    throw const FormatException('Public key is not base64');
  }
  if (bytes.length < 4) {
    throw const FormatException('Public key is too short');
  }
  final length = readSshUint32(bytes, 0);
  if (length <= 0 ||
      4 + length > bytes.length ||
      ascii.decode(bytes.sublist(4, 4 + length), allowInvalid: true) != type) {
    throw const FormatException('Public key type does not match its data');
  }
  if (type == 'ssh-mldsa44-ed25519') {
    // Exactly one SSH string containing ML-DSA-44 and Ed25519 public keys.
    final key = readSshString(bytes, 4 + length);
    if (key == null ||
        key.length != 1312 + 32 ||
        bytes.length != 8 + length + key.length) {
      throw const FormatException('Invalid hybrid public key');
    }
  }
  final safeComment = (comment ?? '')
      .replaceAll(_commentUnsafe, '-')
      .replaceAll(_edgeDashes, '');
  final trimmedComment = safeComment.length > 64
      ? safeComment.substring(0, 64)
      : safeComment;
  return trimmedComment.isEmpty
      ? '$type $blob monkeyssh'
      : '$type $blob $trimmedComment';
}

/// The only command line sent to a POSIX server for an install.
///
/// sshd hands the exec command to the account's login shell, which may be
/// fish or csh and would misread POSIX quoting. So the command line is this
/// fixed string with no user-controlled bytes, and the script (including the
/// key) goes to `/bin/sh` on the channel's stdin.
const authorizedKeyInstallCommand = 'exec /bin/sh -s';

// Linux flock and BSD lockf both lock the open file description. Use the
// same regular file across renames and leave it in place. Network filesystems
// may require write access for exclusive locks. Descriptor 9 stays open
// through publication, and the OS releases the lock even after SIGKILL.
// Also embedded inside the manual command's single-quoted /bin/sh script.
const _lockAuthorizedKeys =
    r'lock="$d/.monkeyssh-authorized-keys.lock"; '
    r'if [ -L "$lock" ]; then result write_failed; fi; '
    r'if [ -e "$lock" ]; then [ -f "$lock" ] && [ -w "$lock" ] || result write_failed; fi; '
    r'exec 9>>"$lock"; '
    'if command -v flock >/dev/null 2>&1; then flock -n 9; '
    'elif command -v lockf >/dev/null 2>&1; then lockf -s -t 0 9; '
    'else result no_lock; fi || result busy;';

/// The POSIX script body that appends the key line held in `$key`.
///
/// It only appends: an existing file is never rewritten. `~/.ssh` is created
/// with mode 700 and a new `authorized_keys` with 600 (umask 077); existing
/// group or world write bits are removed, which `sshd` StrictModes requires.
/// A plain line for the same key (type then blob, whatever the comment) is
/// left alone. A copy behind options (`command=`, `from=`, `restrict`,
/// `cert-authority` ...) is reported as `restricted` instead, because sshd
/// would apply those options to MonkeySSH's logins. Comment lines are
/// ignored. No command in it reads stdin, so `sh -s` keeps reading the
/// script.
const authorizedKeyInstallScriptBody =
    'm=$authorizedKeyInstallMarker\n'
    r'''
result() { echo "$m=$1"; exit 0; }
[ -n "$HOME" ] && [ -d "$HOME" ] || result no_home
umask 077
d="$HOME/.ssh"
f="$d/authorized_keys"
if [ ! -d "$d" ]; then
  mkdir -p "$d" && chmod 700 "$d" || result mkdir_failed
fi
'''
    '$_lockAuthorizedKeys\n'
    r"""
t=${key%% *}
b=${key#* }
b=${b%% *}
st=absent
if [ -f "$f" ]; then
  st=$(awk -v t="$t" -v b="$b" '
    { sub(/\r$/, "") }
    /^[[:space:]]*#/ { next }
    {
      for (i = 1; i <= NF; i++) {
        if ($i != b) continue
        if (i == 2 && $1 == t) u = 1; else r = 1
      }
    }
    END { if (r) print "restricted"; else if (u) print "present"; else print "absent" }
  ' "$f") || { echo "$m=read_failed"; exit 0; }
fi
case "$st" in
  present) s=present ;;
  restricted) echo "$m=restricted"; exit 0 ;;
  *)
    if [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then
      echo >> "$f" || { echo "$m=write_failed"; exit 0; }
    fi
    printf '%s\n' "$key" >> "$f" || { echo "$m=write_failed"; exit 0; }
    s=added
    ;;
esac
chmod go-w "$d" "$f" 2>/dev/null
if command -v restorecon >/dev/null 2>&1; then
  restorecon -F "$d" "$f" >/dev/null 2>&1
fi
echo "$m=$s"
exit 0
""";

/// The full script written to stdin for [keyLine].
///
/// Only `/bin/sh` parses it, so POSIX single quoting of the key is reliable.
/// [keyLine] must come from [buildAuthorizedKeyLine].
String buildAuthorizedKeyInstallScript(String keyLine) =>
    'key=${shellEscapePosix(keyLine)}\n$authorizedKeyInstallScriptBody';

/// [keyLine] must come from [buildAuthorizedKeyLine].
/// Stages a replacement alongside the old key, then retires the old entry
/// only on a second call after verified login. Both passes require a plain
/// old entry. Never turn a restricted login into an unrestricted one.
///
/// Read a snapshot twice: first check both identities, then copy complete
/// records, including comments and whitespace. Publish the private file by
/// rename only if the source still matches the snapshot.
String buildAuthorizedKeyReplacementScript(
  String currentPublicKey,
  String keyLine, {
  required bool verified,
}) {
  final old = buildAuthorizedKeyLine(currentPublicKey).split(' ');
  final next = keyLine.split(' ');
  if (listEquals(base64Decode(old[1]), base64Decode(next[1]))) {
    throw const FormatException('The keys are the same');
  }
  return 'm=$authorizedKeyInstallMarker\n'
      'old=${shellEscapePosix("${old[0]} ${old[1]}")}\n'
      'key=${shellEscapePosix(keyLine)}\n'
      'verified=${verified ? 1 : 0}\n'
      r'''
result() { echo "$m=$1"; exit 0; }
[ -n "$HOME" ] && [ -d "$HOME" ] || result no_home
d="$HOME/.ssh"
f="$d/authorized_keys"
[ -d "$d" ] || result cannot_replace
umask 077
'''
      '$_lockAuthorizedKeys\n'
      r"""
[ -f "$f" ] && [ -s "$f" ] && [ ! -L "$f" ] || result cannot_replace
[ -w "$f" ] || result write_failed
export LC_ALL=C
src=
dst=
cleanup() {
  if [ -f "$src" ]; then rm "$src"; fi
  if [ -f "$dst" ]; then rm "$dst"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
src=$(mktemp "$d/.authorized_keys.src.XXXXXXXX") || result write_failed
dst=$(mktemp "$d/.authorized_keys.new.XXXXXXXX") || result write_failed
# Some awk implementations truncate records with embedded NULs. The cmp
# before publication also rejects such a file, rather than rewriting it.
tr -d '\000' < "$f" > "$src" || result read_failed
last=$(tail -c 1 "$src") || result read_failed
awk -v old="$old" -v key="$key" -v verified="$verified" -v last="${#last}" '
  BEGIN { split(old, a); split(key, b) }
  {
    blob = $2
    sub(/\r$/, "", blob)
    current = ($1 == a[1] && blob == a[2])
    target = ($1 == b[1] && blob == b[2])
  }
  NR == FNR {
    lines = NR
    if ($1 ~ /^#/) next
    if (current) found = 1
    if (target) present = 1
    # Ignore comments on plain keys. Refuse to bypass options on either key.
    if ($1 !~ /^(ssh-|ecdsa-|sk-)/) {
      sub(/\r$/, "")
      for (i = 3; i <= NF; i++) {
        if ($i == b[2]) exit 21
        if ($i == a[2]) exit 22
      }
    }
    next
  }
  FNR == 1 {
    if (!found || (verified && !present)) exit 22
    if (!verified && present) exit 23
  }
  current {
    if (verified) next
    if (!inserted++) printf "%s%s\n", key, ($0 ~ /\r$/ ? "\r" : "")
  }
  { printf "%s%s", $0, (FNR == lines && last ? "" : "\n") }
' "$src" "$src" > "$dst"
case $? in
  0) ;;
  21) result restricted ;;
  22) result cannot_replace ;;
  23) result present ;;
  *) result write_failed ;;
esac
[ -s "$dst" ] && [ ! -L "$f" ] && cmp -s "$src" "$f" || result cannot_replace
chmod go-w "$d" && chmod 600 "$dst" && mv -f "$dst" "$f" || result write_failed
if command -v restorecon >/dev/null 2>&1; then
  restorecon -F "$d" "$f" >/dev/null 2>&1
fi
if [ "$verified" = 1 ]; then result replaced; else result added; fi
""";
}

/// A short command a person can paste into a terminal on the server to
/// authorize [keyLine] by hand.
///
/// Acquire the same directory lock in /bin/sh even from fish or csh.
/// It appends only when no line starts with the key
/// type and blob (comment lines start with `#`, so they don't count), and the
/// leading newline keeps the key off a last line that lacks one.
/// [keyLine] must come from [buildAuthorizedKeyLine].
String buildManualAuthorizedKeyCommand(String keyLine) {
  final parts = keyLine.split(' ');
  return "/bin/sh -c 'umask 077; mkdir -p ~/.ssh && cd ~/.ssh && chmod 700 . || exit 1; "
      r'result() { echo "Key install failed ($1)" >&2; exit 1; }; d=.; '
      '$_lockAuthorizedKeys '
      'touch authorized_keys && chmod 600 authorized_keys || exit 1; '
      'grep -q "^${parts[0]} ${parts[1]}" authorized_keys || '
      "printf \"\\n%s\\n\" \"$keyLine\" >> authorized_keys'";
}

/// Standard OpenSSH key files. Keep actual remote paths out of diagnostics.
enum AuthorizedKeyFile {
  /// Personal key file on POSIX hosts.
  posix('~/.ssh/authorized_keys'),

  /// Personal key file on Windows.
  windows(r'%USERPROFILE%\.ssh\authorized_keys'),

  /// Windows OpenSSH's shared key file for local administrators.
  administrators(r'%ProgramData%\ssh\administrators_authorized_keys');

  const AuthorizedKeyFile(this.path);

  /// Display path using the host's environment variable syntax.
  final String path;
}

/// What happened to `authorized_keys`.
enum AuthorizedKeyInstallOutcome {
  /// The key line was added.
  added,

  /// A verified replacement has taken the old key’s place.
  replaced,

  /// No safely replaceable matching entry, or the file changed.
  cannotReplace,

  /// Another writer holds the remote authorized_keys lock.
  busy,

  /// No supported lock utility is available on the host.
  lockUnavailable,

  /// The key was already authorized; nothing was written.
  alreadyPresent,

  /// The key is listed only behind options such as `command=`, `from=`,
  /// `restrict` or `cert-authority`, so it isn't a plain login key.
  restrictedCopy,

  /// `$HOME` is unset or missing on the server.
  noHomeDirectory,

  /// `~/.ssh` could not be created.
  directoryNotWritable,

  /// `authorized_keys` could not be updated.
  fileNotWritable,

  /// The server uses a shared administrators file. Nothing was written.
  confirmAdministrators,

  /// Windows OpenSSH uses a custom or changed AuthorizedKeysFile.
  customFile,

  /// The script did not report a result (for example a restricted shell).
  unexpectedOutput,
}

/// Parses the marker line printed by [authorizedKeyInstallScriptBody].
AuthorizedKeyInstallOutcome parseAuthorizedKeyInstallOutput(String output) {
  final match = RegExp(
    '^$authorizedKeyInstallMarker=([a-z_]+)\\s*\$',
    multiLine: true,
  ).allMatches(output).lastOrNull;
  return switch (match?.group(1)) {
    'confirm_administrators' =>
      AuthorizedKeyInstallOutcome.confirmAdministrators,
    'custom_file' => AuthorizedKeyInstallOutcome.customFile,
    'added' => AuthorizedKeyInstallOutcome.added,
    'present' => AuthorizedKeyInstallOutcome.alreadyPresent,
    'busy' => AuthorizedKeyInstallOutcome.busy,
    'no_lock' => AuthorizedKeyInstallOutcome.lockUnavailable,
    'replaced' => AuthorizedKeyInstallOutcome.replaced,
    'cannot_replace' => AuthorizedKeyInstallOutcome.cannotReplace,
    'restricted' => AuthorizedKeyInstallOutcome.restrictedCopy,
    'no_home' => AuthorizedKeyInstallOutcome.noHomeDirectory,
    'mkdir_failed' => AuthorizedKeyInstallOutcome.directoryNotWritable,
    'write_failed' ||
    'read_failed' => AuthorizedKeyInstallOutcome.fileNotWritable,
    _ => AuthorizedKeyInstallOutcome.unexpectedOutput,
  };
}

/// User-facing text for an install outcome.
String describeAuthorizedKeyInstallOutcome(
  AuthorizedKeyInstallOutcome outcome, {
  AuthorizedKeyFile file = AuthorizedKeyFile.posix,
}) => switch (outcome) {
  AuthorizedKeyInstallOutcome.added => 'Key added to ${file.path}.',
  AuthorizedKeyInstallOutcome.replaced =>
    'Replaced the connection key in ~/.ssh/authorized_keys.',
  AuthorizedKeyInstallOutcome.cannotReplace =>
    'Couldn’t safely replace the connection key. Check for an unrestricted '
        'entry in ~/.ssh/authorized_keys or install without replacing it.',
  AuthorizedKeyInstallOutcome.busy =>
    'Another key install may be running. Try again when it finishes.',
  AuthorizedKeyInstallOutcome.lockUnavailable =>
    'The host needs flock or lockf to update authorized_keys safely.',
  AuthorizedKeyInstallOutcome.alreadyPresent =>
    'The key was already in ${file.path}.',
  AuthorizedKeyInstallOutcome.restrictedCopy =>
    'This key is already in ${file.path} with restrictions (such '
        'as command=, from= or restrict), so it can’t be used for a normal '
        'login. Generate a new key for MonkeySSH instead.',
  AuthorizedKeyInstallOutcome.noHomeDirectory =>
    'The server account has no home directory to hold authorized_keys.',
  AuthorizedKeyInstallOutcome.directoryNotWritable =>
    file == AuthorizedKeyFile.posix
        ? 'Couldn’t create ~/.ssh on the server.'
        : 'Couldn’t open the folder for ${file.path} on the server.',
  AuthorizedKeyInstallOutcome.fileNotWritable =>
    'Couldn’t write ${file.path} on the server.',
  AuthorizedKeyInstallOutcome.confirmAdministrators =>
    'This file authorizes keys for all administrator accounts on this host.',
  AuthorizedKeyInstallOutcome.customFile =>
    'Check the server’s AuthorizedKeysFile setting and add the key by hand.',
  AuthorizedKeyInstallOutcome.unexpectedOutput =>
    'The server didn’t run the install script. Its login shell may be '
        'restricted.',
};

/// Whether [outcome] means the key is now authorized.
bool authorizedKeyInstallSucceeded(AuthorizedKeyInstallOutcome outcome) =>
    outcome == AuthorizedKeyInstallOutcome.added ||
    outcome == AuthorizedKeyInstallOutcome.replaced ||
    outcome == AuthorizedKeyInstallOutcome.alreadyPresent;

/// Result of reconnecting with only the key.
class KeyLoginVerification {
  /// Creates a verification result.
  const KeyLoginVerification({required this.success, this.error});

  /// Whether the server accepted the key with no password.
  final bool success;

  /// User-facing failure text.
  final String? error;
}

/// Opens a connection for verification. Must not prompt for passwords.
typedef KeyLoginConnector = Future<SshConnectionResult> Function(
  SshConnectionConfig config,
);

/// Moves a host from password login to key login.
class AuthorizedKeyInstallService {
  /// Creates the service.
  AuthorizedKeyInstallService({
    required HostRepository hostRepository,
    required KeyLoginConnector connectKeyOnly,
    DiagnosticsLogger? diagnostics,
  }) : _hostRepository = hostRepository,
       _connectKeyOnly = connectKeyOnly,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  final HostRepository _hostRepository;
  final KeyLoginConnector _connectKeyOnly;
  final DiagnosticsLogger _diagnostics;

  /// Appends [key]'s public key over [session]. Only pass [forAdministrators]
  /// after the user has agreed to authorize the key for all administrators.
  Future<AuthorizedKeyInstallOutcome> installKey(
    SshSession session,
    SshKey key, {
    bool forAdministrators = false,
  }) {
    final line = buildAuthorizedKeyLine(key.publicKey, comment: key.name);
    if (session.remoteIsWindows) {
      return _runScript(
        session,
        windowsAuthorizedKeyCommand(forAdministrators: forAdministrators),
        '$line\n',
      );
    }
    return _runScript(
      session,
      authorizedKeyInstallCommand,
      buildAuthorizedKeyInstallScript(line),
    );
  }

  /// Stage the new key without removing access, or finish the replacement
  /// after a successful key-only login and saved host update.
  Future<AuthorizedKeyInstallOutcome> replaceConnectionKey(
    SshSession session,
    SshKey key, {
    required bool verified,
  }) async {
    if (session.remoteIsWindows) {
      return AuthorizedKeyInstallOutcome.cannotReplace;
    }
    final current = session.authenticatedPublicKey;
    if (current == null) return AuthorizedKeyInstallOutcome.cannotReplace;
    return _runScript(
      session,
      authorizedKeyInstallCommand,
      buildAuthorizedKeyReplacementScript(
        current,
        buildAuthorizedKeyLine(key.publicKey, comment: key.name),
        verified: verified,
      ),
    );
  }

  Future<AuthorizedKeyInstallOutcome> _runScript(
    SshSession session,
    String command,
    String input,
  ) async {
    final output = await session.runQueuedExec(() async {
      final exec = await openSshExec(session.execute(command), _installTimeout);
      var finished = false;
      try {
        final stdout = StringBuffer();
        final reading = Future.wait<void>([
          exec.stdout
              .cast<List<int>>()
              .transform(utf8.decoder)
              .forEach(stdout.write),
          exec.stderr.drain<void>(),
        ]);
        exec.stdin.add(Uint8List.fromList(utf8.encode(input)));
        await Future.wait<void>([reading, exec.stdin.close(), exec.done])
            .timeout(_installTimeout);
        finished = true;
        return stdout.toString();
      } finally {
        if (finished) {
          exec.close();
        } else {
          await closeAbandonedSshExec(exec);
        }
      }
    });
    final outcome = parseAuthorizedKeyInstallOutput(output);
    _logOutcome(session, outcome);
    return outcome;
  }

  void _logOutcome(SshSession session, AuthorizedKeyInstallOutcome outcome) =>
      _diagnostics.info(
        'onboarding.key',
        'install_finished',
        fields: {
          'hostId': session.hostId,
          'connectionId': session.connectionId,
          'outcome': outcome.name,
        },
      );

  /// The `user@host:port` endpoints a connection to [host] dials, target
  /// first, following saved jump hosts the way a connection does. Returns
  /// null when the chain is longer than a connection follows.
  Future<List<(String, bool)>?> savedEndpointChain(Host host) async {
    final chain = [
      (
        _endpoint(host.username, host.hostname, host.port),
        host.requirePostQuantum,
      ),
    ];
    final visited = {host.id};
    for (var jumpId = host.jumpHostId; jumpId != null;) {
      if (visited.contains(jumpId)) {
        // A saved loop connects through the first jump host only.
        return chain.take(2).toList();
      }
      if (visited.length > _maxSavedJumpChain) return null;
      final jump = await _hostRepository.getById(jumpId);
      if (jump == null) break;
      chain.add((
        _endpoint(jump.username, jump.hostname, jump.port),
        jump.requirePostQuantum,
      ));
      visited.add(jumpId);
      jumpId = jump.jumpHostId;
    }
    return chain;
  }

  /// Whether [session] is connected to the account [host] is saved with now,
  /// through the same jump hosts. A host edited since the session opened
  /// doesn't match, so the key is never installed into another account.
  Future<bool> sessionMatchesSavedHost(SshSession session, Host host) async {
    final saved = await savedEndpointChain(host);
    if (saved == null) return false;
    final live = <(String, bool)>[];
    SshConnectionConfig? config = session.config;
    while (config != null) {
      live.add((
        _endpoint(config.username, config.hostname, config.port),
        config.requirePostQuantum,
      ));
      config = config.jumpHost;
    }
    return listEquals(saved, live);
  }

  /// The first of [sessions] that [sessionMatchesSavedHost] accepts for
  /// [savedHost], or null when the flow must open a fresh connection.
  Future<SshSession?> reusableSessionFor(
    Host savedHost,
    Iterable<SshSession> sessions,
  ) async {
    for (final session in sessions) {
      if (await sessionMatchesSavedHost(session, savedHost)) return session;
    }
    return null;
  }

  static String _endpoint(String username, String hostname, int port) =>
      '$username@${hostname.toLowerCase()}:$port';

  /// Opens a new connection to [savedHost] as it is saved now, with only
  /// [key] and no password, through [session]'s jump hosts. The login must
  /// also run a fixed `echo` in a pty and print [keyLoginVerifiedMarker],
  /// which a key limited by `command=`, `restrict` or `no-pty` can't do.
  Future<KeyLoginVerification> verifyKeyOnlyLogin(
    SshSession session,
    SshKey key, {
    required Host savedHost,
  }) async {
    final expectedKey = base64Decode(
      buildAuthorizedKeyLine(key.publicKey).split(' ')[1],
    );
    final base = session.config;
    final config = SshConnectionConfig(
      hostname: savedHost.hostname,
      port: savedHost.port,
      username: savedHost.username,
      requirePostQuantum: savedHost.requirePostQuantum,
      privateKey: key.privateKey,
      passphrase: key.passphrase,
      jumpHost: base.jumpHost,
      keepAliveInterval: base.keepAliveInterval,
      connectionTimeout: base.connectionTimeout,
    );
    SshConnectionResult result;
    try {
      result = await _connectKeyOnly(config);
    } on Exception catch (error) {
      _diagnostics.warning(
        'onboarding.key',
        'verify_failed',
        fields: {'hostId': session.hostId, 'errorType': error.runtimeType},
      );
      return const KeyLoginVerification(
        success: false,
        error: 'The key-only connection failed to start.',
      );
    }
    final client = result.client;
    // A successful transport alone could also be a passwordless server
    // or another identity in an imported private key file.
    final authenticated =
        result.success &&
        client != null &&
        listEquals(client.authenticatedPublicKey, expectedKey);
    var shellWorks = false;
    if (authenticated) {
      try {
        // With a pty, as terminal sessions use, so a key limited by
        // `restrict` or `no-pty` (which still allows plain exec) fails.
        final output = await client
            .run('echo $keyLoginVerifiedMarker', runInPty: true, stderr: false)
            .timeout(_verifyCommandTimeout);
        var text = utf8.decode(output, allowMalformed: true);
        if (session.remoteIsWindows) {
          // ConPTY can prefix the first line with a window title and cursor
          // controls. Still require the marker to occupy a line by itself.
          text = text.replaceAll(
            RegExp(
              r'\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~])',
            ),
            '',
          );
        }
        shellWorks = const LineSplitter()
            .convert(text)
            .any((line) => line.trim() == keyLoginVerifiedMarker);
      } on Object catch (error) {
        _diagnostics.debug(
          'onboarding.key',
          'verify_command_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    }
    try {
      await result.closeAll();
    } on Object catch (error) {
      _diagnostics.debug(
        'onboarding.key',
        'verify_close_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    final success = authenticated && shellWorks;
    _diagnostics.info(
      'onboarding.key',
      'verify_finished',
      fields: {
        'hostId': session.hostId,
        'authenticated': authenticated,
        'success': success,
        'usesJumpHost': base.jumpHost != null,
      },
    );
    if (success) return const KeyLoginVerification(success: true);
    if (authenticated) {
      return const KeyLoginVerification(
        success: false,
        error:
            'The server accepted the key but didn’t give it a normal shell. '
            'A forced command or other restriction may apply to it.',
      );
    }
    return KeyLoginVerification(
      success: false,
      error: result.error ?? 'Key login failed.',
    );
  }

  /// Commit only the login that was verified. An intervening edit or sync
  /// must leave the current settings, password and remote key intact.
  Future<bool> switchHostToKey(
    SshSession session,
    Host verified,
    SshKey key, {
    bool removePassword = false,
  }) async {
    final saved = await _hostRepository.switchVerifiedLoginKey(
      verified,
      key,
      matchesSession: () => sessionMatchesSavedHost(session, verified),
      removePassword: removePassword,
    );
    if (saved) _logSwitch(verified.id, removePassword: removePassword);
    return saved;
  }

  void _logSwitch(int hostId, {required bool removePassword}) {
    _diagnostics.info(
      'onboarding.key',
      'host_switched',
      fields: {'hostId': hostId, 'passwordRemoved': removePassword},
    );
  }
}

/// The [SshService] used for key-only verification.
///
/// It is built without an interactive password handler, so when the server
/// rejects the key the connection fails instead of asking for (and
/// succeeding with) the password.
final keyOnlyVerifierSshServiceProvider = Provider<SshService>(
  (ref) => SshService(
    knownHostsRepository: ref.watch(knownHostsRepositoryProvider),
    hostKeyPromptHandler: ref.watch(hostKeyPromptHandlerProvider),
    identityCache: ref.watch(sshIdentityCacheProvider),
  ),
);

/// Provider for [AuthorizedKeyInstallService].
final authorizedKeyInstallServiceProvider =
    Provider<AuthorizedKeyInstallService>(
      (ref) => AuthorizedKeyInstallService(
        hostRepository: ref.watch(hostRepositoryProvider),
        connectKeyOnly: ref.watch(keyOnlyVerifierSshServiceProvider).connect,
      ),
    );
